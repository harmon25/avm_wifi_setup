defmodule AvmWifiSetup.DNS do
  @moduledoc """
  Minimal DNS responder used by the captive portal.

  Every A query is answered with the ESP's AP address (`192.168.4.1` by
  default), which makes phones and laptops believe they are online and
  immediately open the captive portal. Non-A queries (AAAA, HTTPS, ...) are
  answered with an empty answer section instead of being dropped, so clients do
  not stall waiting for a reply.

  `spoof_dns_response/2` is pure and can be unit tested on the host.
  """

  @ip {192, 168, 4, 1}
  @default_port 53

  @doc """
  Starts the UDP DNS responder on `port`, answering with `ip`. Blocks.
  """
  def start(port \\ @default_port, ip \\ @ip) do
    case :gen_udp.open(port, [:binary, active: true, ip: {0, 0, 0, 0}]) do
      {:ok, socket} ->
        loop(socket, ip)

      {:error, reason} ->
        :io.format("AvmWifiSetup.DNS: failed to open port ~p (~p)~n", [port, reason])
        {:error, reason}
    end
  end

  @doc """
  Starts the responder linked to the caller. Returns `{:ok, pid}`.
  """
  def start_link(port \\ @default_port, ip \\ @ip) do
    pid = spawn_link(fn -> start(port, ip) end)
    {:ok, pid}
  end

  @doc """
  Stops a responder started with `start_link/2`.
  """
  def stop(pid) when is_pid(pid) do
    send(pid, {:stop, self()})

    receive do
      :ok -> :ok
    after
      1_000 -> :ok
    end
  end

  defp loop(socket, ip) do
    receive do
      {:udp, _socket, peer_ip, peer_port, packet} ->
        case spoof_dns_response(packet, ip) do
          {:ok, response} -> :gen_udp.send(socket, peer_ip, peer_port, response)
          :ignore -> :ok
        end

        loop(socket, ip)

      {:stop, from} ->
        :gen_udp.close(socket)
        send(from, :ok)
        :ok
    end
  end

  @doc """
  Builds a spoofed DNS response for `query`, pointing A records at `ip`.

  Returns `{:ok, response}` or `:ignore` when the packet is not a well-formed
  standard query we can safely answer.
  """
  def spoof_dns_response(query, ip) when is_binary(query) and byte_size(query) >= 12 do
    <<id::binary-size(2), flags::binary-size(2), qdcount::16, _ancount::16, _nscount::16,
      _arcount::16, rest::binary>> = query

    case flags do
      # QR bit must be 0 (a query, not a response).
      <<0::1, _::15>> ->
        parse_question(id, qdcount, rest, ip)

      _response ->
        :ignore
    end
  end

  def spoof_dns_response(_query, _ip), do: :ignore

  defp parse_question(_id, qdcount, _rest, _ip) when qdcount < 1, do: :ignore

  defp parse_question(id, _qdcount, rest, ip) do
    case qname_end(rest, 0) do
      {:ok, qname_len} ->
        question_len = qname_len + 4

        if byte_size(rest) >= question_len do
          question = :binary.part(rest, 0, question_len)
          tail = :binary.part(rest, qname_len, 4)
          <<qtype::16, qclass::16>> = tail
          build_response(id, question, qtype, qclass, ip)
        else
          :ignore
        end

      :error ->
        :ignore
    end
  end

  # Walks the QNAME labels and returns the offset just past the terminating
  # zero byte. Bounds are checked at each step; compression pointers (>= 192)
  # are accepted but never followed, so we cannot loop forever.
  defp qname_end(binary, pos) do
    size = byte_size(binary)

    if pos >= size do
      :error
    else
      case :binary.at(binary, pos) do
        0 ->
          {:ok, pos + 1}

        len when len in 1..63 ->
          next = pos + 1 + len

          if next <= size do
            qname_end(binary, next)
          else
            :error
          end

        len when len >= 192 ->
          if pos + 2 <= size, do: {:ok, pos + 2}, else: :error

        _other ->
          :error
      end
    end
  end

  defp build_response(id, question, 1, 1, {a, b, c, d}) do
    answer =
      <<0xC0, 0x0C, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x3C, 0x00, 0x04, a, b, c, d>>

    {:ok, header(id, 1) <> question <> answer}
  end

  defp build_response(id, question, _qtype, _qclass, _ip) do
    {:ok, header(id, 0) <> question}
  end

  # ID + flags (QR=1, AA=1, RD=1, RA=1) + QDCOUNT=1 + ANCOUNT + NSCOUNT=0 +
  # ARCOUNT=0. Zeroing the additional section drops any EDNS0 OPT record, which
  # would otherwise corrupt the reply.
  defp header(id, ancount) do
    id <> <<0x81, 0x80>> <> <<0, 1>> <> <<0, ancount>> <> <<0, 0>> <> <<0, 0>>
  end
end
