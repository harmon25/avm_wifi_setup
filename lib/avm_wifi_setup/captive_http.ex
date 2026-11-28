defmodule AvmWifiSetup.CaptiveHTTP do
  @moduledoc """
  Minimal captive portal web server for entering WiFi credentials.

  Designed for severe RAM constraints (ESP32-C3 / AtomVM): pages are built as
  iolists and converted to a single binary exactly once, and no `String.*`
  helpers are used.

  The handler accepts either a plain list of scanned networks or a `scan_store`
  pid (as started by `AvmWifiSetup.Ap`). When given a pid, the store is queried
  with a message pass and a timeout so a slow scan can never block a response.

  ## Testable helpers

  `parse_form_body/1`, `url_decode/1`, `escape_html/1` and
  `validate_credentials/2` are pure and can be exercised on the host.
  """

  @compile {:no_warn_undefined, [:avm_pubsub, :esp]}

  alias AvmWifiSetup.Config

  @topic [:avm_wifi_setup, :wifi_status]
  @scan_timeout_ms 1_000

  @doc """
  Starts the HTTP server.

  `scan_results` may be a list of network maps or a scan-store pid.
  `opts` accepts `:esp_mod`, `:pubsub_mod`, `:restart` (default `true`) and
  `:restart_delay_ms` (default `5000`).
  """
  def start(scan_results, pubsub_channel, port \\ 80, opts \\ []) do
    handler_config = %{
      scan_results: scan_results,
      pubsub_channel: pubsub_channel,
      pubsub_mod: Keyword.get(opts, :pubsub_mod, :avm_pubsub),
      esp_mod: Keyword.get(opts, :esp_mod, :esp),
      restart: Keyword.get(opts, :restart, true),
      restart_delay_ms: Keyword.get(opts, :restart_delay_ms, 5_000)
    }

    config = [{[], %{handler: __MODULE__, handler_config: handler_config}}]

    :io.format("AvmWifiSetup: starting httpd on port ~p~n", [port])

    case AtomvmHttpd.start(port, config) do
      {:ok, pid} ->
        {:ok, pid}

      {:error, _reason} = err ->
        :io.format("AvmWifiSetup: httpd failed: ~p~n", [err])
        err

      other ->
        :io.format("AvmWifiSetup: httpd failed: ~p~n", [other])
        {:error, other}
    end
  end

  @doc false
  def init_handler(path_suffix, config) when is_map(config) do
    {:ok,
     %{
       path_suffix: path_suffix,
       scan_results: Map.get(config, :scan_results, []),
       pubsub_channel: Map.get(config, :pubsub_channel, :pubsub),
       pubsub_mod: Map.get(config, :pubsub_mod, :avm_pubsub),
       esp_mod: Map.get(config, :esp_mod, :esp),
       restart: Map.get(config, :restart, true),
       restart_delay_ms: Map.get(config, :restart_delay_ms, 5_000)
     }}
  end

  def init_handler(path_suffix, _config) do
    {:ok,
     %{
       path_suffix: path_suffix,
       scan_results: [],
       pubsub_channel: :pubsub,
       pubsub_mod: :avm_pubsub,
       esp_mod: :esp,
       restart: true,
       restart_delay_ms: 5_000
     }}
  end

  @doc false
  def handle_http_req(req, state) do
    method = Map.get(req, :method)
    path = request_path(req, state)

    case {method, path} do
      {:get, ["favicon.ico"]} ->
        {:error, :not_found}

      {method, ["rescan"]} when method in [:get, :post] ->
        rescan_response(state)

      {:get, _path} ->
        {:close, %{"Content-Type" => "text/html"}, setup_page(state)}

      {:post, ["save"]} ->
        save_response(req, state)

      {:post, []} ->
        save_response(req, state)

      _other ->
        {:error, :not_found}
    end
  end

  ## Request handling helpers

  defp request_path(req, state) do
    case Map.get(req, :path_suffix) do
      nil -> Map.get(req, :path, Map.get(state, :path_suffix, []))
      path -> path
    end
  end

  defp setup_page(state) do
    {status, networks} = scan_data(state)
    options = option_lines(networks, [])

    scanning_note =
      case status do
        :scanning -> "<p><em>Scanning for nearby networks...</em></p>"
        _ready -> ""
      end

    body = [
      "<h1>WiFi Setup</h1>",
      scanning_note,
      "<form method=\"POST\" action=\"/save\">",
      "<label>Network</label>",
      "<select onchange=\"document.getElementById('s').value=this.value=='__custom__'?'':this.value\">",
      "<option value=\"\">-- Select --</option>",
      options,
      "<option value=\"__custom__\">Custom...</option>",
      "</select>",
      "<label>SSID</label>",
      "<input id=\"s\" name=\"ssid\" type=\"text\" required placeholder=\"SSID\">",
      "<label>Password</label>",
      "<input name=\"psk\" type=\"password\" placeholder=\"Password (leave blank if open)\">",
      "<button>Connect</button>",
      "</form>",
      "<p><a href=\"/rescan\">Refresh Networks</a></p>"
    ]

    html_page(body)
  end

  defp rescan_response(state) do
    case Map.get(state, :scan_results) do
      pid when is_pid(pid) -> send(pid, :rescan)
      _list -> :ok
    end

    body = [
      "<h1>WiFi Setup</h1>",
      "<p>Scanning for nearby networks...</p>",
      "<p>This page will refresh automatically.</p>",
      "<p><a href=\"/\">Back</a></p>"
    ]

    {:close, %{"Content-Type" => "text/html"},
     html_page(["<meta http-equiv=\"refresh\" content=\"3;url=/\">"], body)}
  end

  defp save_response(req, state) do
    body = Map.get(req, :body) || ""
    params = parse_form_body(body)
    ssid = Map.get(params, :ssid, "")
    psk = Map.get(params, :psk, "")

    case validate_credentials(ssid, psk) do
      :ok ->
        persist(ssid, psk, state)

      {:error, reason} ->
        error_page(validation_message(reason))
    end
  end

  defp persist(ssid, psk, state) do
    case Config.put(ssid, psk, esp_mod: Map.get(state, :esp_mod, :esp)) do
      {:ok, config} ->
        saved_ssid = Keyword.get(config, :ssid, ssid)

        publish(state, {:credentials_saved, saved_ssid})
        maybe_restart(state)

        body = [
          "<h2>Saved</h2>",
          "<p>Connecting to ",
          escape_html(saved_ssid),
          "...</p>",
          "<p>The device will restart shortly.</p>"
        ]

        {:close, %{"Content-Type" => "text/html"}, html_page(body)}

      {:error, _reason} ->
        error_page("Could not save the credentials. Please try again.")
    end
  end

  defp error_page(message) do
    body = [
      "<h2>Invalid credentials</h2>",
      "<p>",
      escape_html(message),
      "</p>",
      "<p><a href=\"/\">Try again</a></p>"
    ]

    {:close, %{"Content-Type" => "text/html"}, html_page(body)}
  end

  defp validation_message(:missing_ssid), do: "Please enter a network name (SSID)."
  defp validation_message(:ssid_too_long), do: "The network name must be 32 bytes or fewer."

  defp validation_message(:invalid_psk),
    do: "The password must be blank (open network) or 8 to 64 characters long."

  defp validation_message(_reason), do: "Please check the network name and password."

  defp scan_data(state) do
    case Map.get(state, :scan_results) do
      pid when is_pid(pid) -> query_scan_store(pid)
      networks when is_list(networks) -> {:ready, networks}
      _other -> {:ready, []}
    end
  end

  defp query_scan_store(pid) do
    ref = :erlang.make_ref()
    send(pid, {:get, self(), ref})

    receive do
      {^ref, %{status: status, networks: networks}} -> {status, networks}
      {^ref, networks} when is_list(networks) -> {:ready, networks}
    after
      @scan_timeout_ms -> {:scanning, []}
    end
  end

  defp option_lines([], acc), do: :lists.reverse(acc)

  defp option_lines([net | rest], acc) do
    ssid = escape_html(Map.get(net, :ssid, ""))
    rssi = Map.get(net, :rssi, 0)
    open = if Map.get(net, :authmode) == :open, do: " (open)", else: ""

    option = [
      "<option value=\"",
      ssid,
      "\">",
      ssid,
      open,
      " (",
      :erlang.integer_to_binary(rssi),
      " dBm)</option>"
    ]

    option_lines(rest, [option | acc])
  end

  ## PubSub / restart

  defp publish(state, msg) do
    channel = Map.get(state, :pubsub_channel, :pubsub)
    pubsub_mod = Map.get(state, :pubsub_mod, :avm_pubsub)

    if is_atom(channel) and channel != nil and Process.whereis(channel) != nil do
      pubsub_mod.pub(channel, @topic, msg)
    else
      :ok
    end

    :ok
  end

  defp maybe_restart(state) do
    if Map.get(state, :restart, true) do
      esp = Map.get(state, :esp_mod, :esp)
      delay = Map.get(state, :restart_delay_ms, 5_000)

      spawn(fn ->
        Process.sleep(delay)
        :erlang.apply(esp, :restart, [])
      end)
    end

    :ok
  end

  ## Pure helpers (host-testable)

  @doc """
  Parses an `application/x-www-form-urlencoded` body into a map with `:ssid`
  and `:psk` keys.
  """
  def parse_form_body(body) when is_binary(body) do
    :lists.foldl(
      fn
        "ssid=" <> value, acc -> Map.put(acc, :ssid, url_decode(value))
        "psk=" <> value, acc -> Map.put(acc, :psk, url_decode(value))
        _other, acc -> acc
      end,
      %{},
      :binary.split(body, "&", [:global])
    )
  end

  def parse_form_body(_body), do: %{}

  @doc """
  Decodes a form value: `+` becomes a space and `%XX` sequences are decoded.

  Malformed percent sequences are preserved literally so bad user input cannot
  crash the portal.
  """
  def url_decode(binary) when is_binary(binary) do
    binary
    |> plus_to_space([])
    |> percent_decode([])
  end

  defp plus_to_space(<<>>, acc), do: :erlang.iolist_to_binary(:lists.reverse(acc))
  defp plus_to_space(<<"+", rest::binary>>, acc), do: plus_to_space(rest, [" " | acc])
  defp plus_to_space(<<byte, rest::binary>>, acc), do: plus_to_space(rest, [byte | acc])

  defp percent_decode(<<>>, acc), do: :erlang.iolist_to_binary(:lists.reverse(acc))

  defp percent_decode(<<"%", h1, h2, rest::binary>>, acc) do
    case hex_byte(h1, h2) do
      {:ok, byte} ->
        percent_decode(rest, [byte | acc])

      :error ->
        # Not a valid escape: keep the "%" and retry from h1/h2 so inputs like
        # "%2%20" or "%%20" still decode the valid "%20" that follows.
        percent_decode(<<h1, h2, rest::binary>>, ["%" | acc])
    end
  end

  defp percent_decode(<<byte, rest::binary>>, acc), do: percent_decode(rest, [byte | acc])

  defp hex_byte(h1, h2) do
    case {hex_digit(h1), hex_digit(h2)} do
      {{:ok, a}, {:ok, b}} -> {:ok, a * 16 + b}
      _other -> :error
    end
  end

  defp hex_digit(c) when c >= ?0 and c <= ?9, do: {:ok, c - ?0}
  defp hex_digit(c) when c >= ?a and c <= ?f, do: {:ok, c - ?a + 10}
  defp hex_digit(c) when c >= ?A and c <= ?F, do: {:ok, c - ?A + 10}
  defp hex_digit(_c), do: :error

  @doc """
  Escapes text for safe inclusion in HTML.
  """
  def escape_html(binary) when is_binary(binary), do: escape_html(binary, [])

  def escape_html(_other), do: ""

  defp escape_html(<<>>, acc), do: :erlang.iolist_to_binary(:lists.reverse(acc))
  defp escape_html(<<"&", rest::binary>>, acc), do: escape_html(rest, ["&amp;" | acc])
  defp escape_html(<<"<", rest::binary>>, acc), do: escape_html(rest, ["&lt;" | acc])
  defp escape_html(<<">", rest::binary>>, acc), do: escape_html(rest, ["&gt;" | acc])
  defp escape_html(<<"\"", rest::binary>>, acc), do: escape_html(rest, ["&quot;" | acc])
  defp escape_html(<<byte, rest::binary>>, acc), do: escape_html(rest, [byte | acc])
  defp escape_html(_other, _acc), do: ""

  @doc """
  Validates credentials submitted by the portal.

  An empty PSK means an open network; otherwise WPA2 requires 8..64 bytes
  (64 allows a raw hex PSK).
  """
  def validate_credentials(ssid, psk) when is_binary(ssid) and is_binary(psk) do
    cond do
      ssid == "" -> {:error, :missing_ssid}
      :erlang.byte_size(ssid) > 32 -> {:error, :ssid_too_long}
      psk == "" -> :ok
      :erlang.byte_size(psk) in 8..64 -> :ok
      true -> {:error, :invalid_psk}
    end
  end

  def validate_credentials(_ssid, _psk), do: {:error, :invalid_credentials}

  ## Page rendering

  defp html_page(body), do: html_page([], body)

  defp html_page(head_extra, body) do
    :erlang.iolist_to_binary([
      "<!DOCTYPE html><html><head><meta charset=\"UTF-8\">",
      "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">",
      "<title>WiFi</title><style>",
      "body{font-family:sans-serif;margin:0;padding:16px;background:#f0f0f0}",
      ".card{background:#fff;padding:20px;border-radius:8px;",
      "box-shadow:0 2px 8px rgba(0,0,0,0.1);width:100%;max-width:320px;margin:auto}",
      "h1,h2{margin:0 0 12px;font-size:20px;text-align:center}",
      "label{display:block;margin:8px 0 4px;font-size:14px;font-weight:bold}",
      "input,select,button{width:100%;padding:10px;border:1px solid #ccc;",
      "border-radius:4px;box-sizing:border-box;font-size:16px;margin-bottom:8px}",
      "button{background:#2563eb;color:#fff;border:none;cursor:pointer}",
      "</style>",
      head_extra,
      "</head><body><div class=\"card\">",
      body,
      "</div></body></html>"
    ])
  end
end
