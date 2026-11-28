defmodule AvmWifiSetup.TestState do
  @moduledoc false
  # Shared ETS state for the mock modules. The table is owned by the test
  # process (created in `setup`) and `:public` so spawned processes
  # (retry loop, managers) can read and write it.

  @table :avm_wifi_test_state

  def table, do: @table

  def init do
    case :ets.whereis(@table) do
      :undefined -> :ets.new(@table, [:named_table, :public, :set])
      _tid -> :ets.delete_all_objects(@table)
    end

    :ets.insert(@table, {:call_counter, 0})
    :ok
  end

  def put(key, value), do: :ets.insert(@table, {key, value})

  def get(key, default \\ nil) do
    case :ets.lookup(@table, key) do
      [{^key, value}] -> value
      [] -> default
    end
  end

  def record(term) do
    n = :ets.update_counter(@table, :call_counter, {2, 1})
    :ets.insert(@table, {{:call, n}, term})
    :ok
  end

  def calls do
    @table
    |> :ets.match_object({{:call, :_}, :_})
    |> Enum.sort_by(fn {{:call, n}, _term} -> n end)
    |> Enum.map(fn {_key, term} -> term end)
  end
end

defmodule AvmWifiSetup.Test.Esp do
  @moduledoc false
  # Mock for the AtomVM `:esp` NIF module (NVS + restart).
  alias AvmWifiSetup.TestState

  def nvs_get_binary(namespace, key, default) do
    case :ets.lookup(TestState.table(), {:nvs, namespace, key}) do
      [{_key, value}] -> value
      [] -> default
    end
  end

  def nvs_put_binary(namespace, key, value) do
    :ets.insert(TestState.table(), {{:nvs, namespace, key}, value})
    TestState.record({:nvs_put, namespace, key, value})
    :ok
  end

  def nvs_erase_all(namespace) do
    :ets.match_delete(TestState.table(), {{:nvs, namespace, :_}, :_})
    TestState.record({:nvs_erase_all, namespace})
    :ok
  end

  def restart do
    TestState.record(:esp_restart)
    :ok
  end
end

defmodule AvmWifiSetup.Test.Network do
  @moduledoc false
  # Mock for the AtomVM `:network` NIF module. `start/1` behaviour is
  # scripted through `TestState` so tests can model connect timeouts,
  # successes and failures.
  alias AvmWifiSetup.TestState

  def start(config) do
    TestState.put(:last_network_start_config, config)

    case Keyword.get(config, :ap) do
      nil -> start_sta(Keyword.get(config, :sta))
      ap_config -> start_ap(ap_config)
    end
  end

  def stop do
    TestState.record(:network_stop)
    :ok
  end

  def sta_connect do
    TestState.record(:sta_connect)

    with config when is_list(config) <- TestState.get(:last_network_start_config),
         sta when is_list(sta) <- Keyword.get(config, :sta),
         ip_info when not is_nil(ip_info) <- TestState.get(:sta_connect_ip) do
      sta[:got_ip].(ip_info)
    else
      _other -> :ok
    end

    :ok
  end

  def wifi_scan(_opts) do
    TestState.record(:wifi_scan)
    {:ok, {0, []}}
  end

  defp start_sta(sta) do
    case TestState.get(:sta_start_script, :silent) do
      {:error, reason} ->
        {:error, reason}

      {:got_ip, ip_info} ->
        sta[:got_ip].(ip_info)
        {:ok, self()}

      :silent ->
        {:ok, self()}
    end
  end

  defp start_ap(ap_config) do
    TestState.put(:last_ap_config, ap_config)

    if is_function(Keyword.get(ap_config, :ap_started), 0) do
      ap_config[:ap_started].()
    end

    {:ok, self()}
  end
end

defmodule AvmWifiSetup.Test.PubSub do
  @moduledoc false
  # Mock for the AtomVM `:avm_pubsub` module. `start/1` registers a real
  # process under the channel name so `Process.whereis/1` checks in the
  # library behave like they do on device; `pub/3` forwards to the test pid.
  alias AvmWifiSetup.TestState

  def start(channel) do
    TestState.record({:pubsub_start, channel})
    Agent.start(fn -> :ok end, name: channel)
  end

  def pub(channel, topic, msg) do
    case TestState.get(:forwarder) do
      pid when is_pid(pid) -> send(pid, {:pubsub, channel, topic, msg})
      _other -> :ok
    end

    :ok
  end
end

defmodule AvmWifiSetup.TestHelpers do
  @moduledoc false
  alias AvmWifiSetup.{Config, Test.Esp, Test.Network, Test.PubSub, TestState}

  def unique_channel do
    :"avm_wifi_test_pubsub_#{System.unique_integer([:positive])}"
  end

  def stop_channel(channel) do
    case Process.whereis(channel) do
      pid when is_pid(pid) ->
        try do
          Agent.stop(pid)
        catch
          _, _ -> :ok
        end

      _other ->
        :ok
    end
  end

  def save_credentials(ssid, psk) do
    {:ok, _} = Config.put(ssid, psk, esp_mod: Esp)
    :ok
  end

  def options(channel, extra \\ []) do
    base = [
      esp_mod: Esp,
      network_mod: Network,
      pubsub_mod: PubSub,
      pubsub: channel,
      sntp_host: nil,
      sta_retry: [backoff_base_ms: 10, backoff_cap_ms: 10]
    ]

    Keyword.merge(base, extra)
  end

  def flush_pubsub do
    receive do
      {:pubsub, _, _, _} -> flush_pubsub()
    after
      0 -> :ok
    end
  end

  def scan_store(owner, status, networks) do
    spawn(fn -> scan_store_loop(owner, status, networks) end)
  end

  defp scan_store_loop(owner, status, networks) do
    receive do
      {:get, from, ref} ->
        send(from, {ref, %{status: status, networks: networks}})
        scan_store_loop(owner, status, networks)

      other ->
        send(owner, {:scan_store_received, other})
        scan_store_loop(owner, status, networks)
    end
  end

  @doc false
  def state(opts \\ []) do
    %{
      path_suffix: Keyword.get(opts, :path_suffix, []),
      scan_results: Keyword.get(opts, :scan_results, []),
      pubsub_channel: Keyword.get(opts, :pubsub_channel),
      pubsub_mod: PubSub,
      esp_mod: Esp,
      restart: Keyword.get(opts, :restart, false),
      restart_delay_ms: Keyword.get(opts, :restart_delay_ms, 0)
    }
  end

  def request(method, path_suffix, body \\ nil) do
    %{method: method, path_suffix: path_suffix, body: body, headers: %{}}
  end

  def sample_networks do
    [
      %{ssid: "OpenNet", rssi: -45, authmode: :open},
      %{ssid: "Sec<ure>", rssi: -70, authmode: :wpa2}
    ]
  end
end

defmodule AvmWifiSetup.ConfigTest do
  use ExUnit.Case, async: false

  alias AvmWifiSetup.{Config, Test.Esp, TestState}

  setup do
    TestState.init()
    :ok
  end

  test "namespace is :avm_wifi_setup and fits the 15-char ESP-IDF limit" do
    namespace = Config.namespace()
    assert namespace == :avm_wifi_setup
    assert byte_size(Atom.to_string(namespace)) <= 15
  end

  test "get/1 returns empty credentials when nothing is stored" do
    assert Config.get(esp_mod: Esp) == [ssid: "", psk: ""]
    refute Config.configured?(esp_mod: Esp)
  end

  test "put/3 persists WPA2 credentials and configured?/1 sees them" do
    assert {:ok, [ssid: "Home", psk: "secret123"]} = Config.put("Home", "secret123", esp_mod: Esp)
    assert Config.get(esp_mod: Esp) == [ssid: "Home", psk: "secret123"]
    assert Config.configured?(esp_mod: Esp)
    assert {:nvs_put, :avm_wifi_setup, :ssid, "Home"} in TestState.calls()
  end

  test "put/3 stores open networks for nil and empty psk" do
    assert {:ok, [ssid: "Open", psk: ""]} = Config.put("Open", nil, esp_mod: Esp)
    assert Config.get(esp_mod: Esp) == [ssid: "Open", psk: ""]
    assert Config.configured?(esp_mod: Esp)

    assert {:ok, [ssid: "Open2", psk: ""]} = Config.put("Open2", "", esp_mod: Esp)
    assert Config.get(esp_mod: Esp) == [ssid: "Open2", psk: ""]
    assert {:nvs_put, :avm_wifi_setup, :psk, ""} in TestState.calls()
  end

  test "configured?/1 ignores the psk and only looks at the ssid" do
    assert {:ok, _} = Config.put("", "secret123", esp_mod: Esp)
    refute Config.configured?(esp_mod: Esp)
  end

  test "reset/1 erases the persisted credentials" do
    {:ok, _} = Config.put("Home", "secret123", esp_mod: Esp)
    assert :ok = Config.reset(esp_mod: Esp)
    refute Config.configured?(esp_mod: Esp)
    assert Config.get(esp_mod: Esp) == [ssid: "", psk: ""]
    assert {:nvs_erase_all, :avm_wifi_setup} in TestState.calls()
  end
end

defmodule AvmWifiSetup.DNSTest do
  use ExUnit.Case, async: false

  alias AvmWifiSetup.DNS

  @spoof_ip {192, 168, 4, 1}

  defp qname(name) do
    labels = :binary.split(name, ".", [:global])

    body =
      Enum.reduce(labels, [], fn label, acc ->
        [acc, <<byte_size(label)>>, label]
      end)

    IO.iodata_to_binary([body, <<0>>])
  end

  defp query(name, type, opts \\ []) do
    flags = Keyword.get(opts, :flags, <<0, 0>>)
    extra = Keyword.get(opts, :extra, <<>>)
    arcount = Keyword.get(opts, :arcount, 0)

    <<0x12, 0x34>> <>
      flags <>
      <<0, 1>> <>
      <<0, 0>> <> <<0, 0>> <> <<arcount::16>> <> qname(name) <> <<type::16, 1::16>> <> extra
  end

  defp parse_header(response) do
    <<id::binary-size(2), f1, f2, qdcount::16, ancount::16, nscount::16, arcount::16,
      rest::binary>> = response

    %{id: id, f1: f1, f2: f2, qd: qdcount, an: ancount, ns: nscount, ar: arcount, rest: rest}
  end

  test "answers a standard A query with the spoofed address" do
    packet = query("example.com", 1)
    assert {:ok, response} = DNS.spoof_dns_response(packet, @spoof_ip)

    header = parse_header(response)
    assert header.id == <<0x12, 0x34>>
    # QR bit set (response).
    assert Bitwise.band(header.f1, 0x80) == 0x80
    assert header.qd == 1
    assert header.an == 1
    assert header.ns == 0
    assert header.ar == 0

    question_len = byte_size(qname("example.com")) + 4
    assert binary_part(header.rest, 0, byte_size(qname("example.com"))) == qname("example.com")

    answer = binary_part(header.rest, question_len, byte_size(header.rest) - question_len)
    assert byte_size(answer) == 16
    assert binary_part(answer, 0, 2) == <<0xC0, 0x0C>>
    assert binary_part(response, byte_size(response) - 4, 4) == <<192, 168, 4, 1>>
  end

  test "strips EDNS0 OPT additional records and zeroes ARCOUNT" do
    # Root name + type 41 (OPT) + class 4096 + ttl 0 + rdlen 0.
    opt = <<0, 0, 41, 16, 0, 0, 0, 0, 0, 0, 0>>
    packet = query("example.com", 1, extra: opt, arcount: 1)

    assert {:ok, response} = DNS.spoof_dns_response(packet, @spoof_ip)
    header = parse_header(response)

    assert header.an == 1
    assert header.ar == 0

    question_len = byte_size(qname("example.com")) + 4
    assert byte_size(header.rest) == question_len + 16
    assert binary_part(header.rest, question_len, 2) == <<0xC0, 0x0C>>
    refute binary_part(header.rest, question_len, byte_size(header.rest) - question_len) == opt
  end

  test "AAAA (28) queries get an empty answer section" do
    assert {:ok, response} = DNS.spoof_dns_response(query("example.com", 28), @spoof_ip)
    header = parse_header(response)

    assert header.qd == 1
    assert header.an == 0
    assert header.ar == 0
    assert header.rest == qname("example.com") <> <<28::16, 1::16>>
  end

  test "HTTPS/SVCB (65) queries get an empty answer section" do
    assert {:ok, response} = DNS.spoof_dns_response(query("example.com", 65), @spoof_ip)
    header = parse_header(response)

    assert header.an == 0
    assert header.rest == qname("example.com") <> <<65::16, 1::16>>
  end

  test "ignores packets that are already responses (QR=1)" do
    assert :ignore =
             DNS.spoof_dns_response(query("example.com", 1, flags: <<0x81, 0x80>>), @spoof_ip)
  end

  test "ignores queries with qdcount = 0" do
    packet = <<0x12, 0x34, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0>>
    assert :ignore = DNS.spoof_dns_response(packet, @spoof_ip)
  end

  test "ignores packets shorter than a DNS header" do
    assert :ignore = DNS.spoof_dns_response(<<1, 2, 3>>, @spoof_ip)
  end

  test "ignores truncated QNAMEs" do
    packet = <<0x12, 0x34, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 5, "abc">>
    assert :ignore = DNS.spoof_dns_response(packet, @spoof_ip)
  end

  test "ignores invalid label lengths (64..191)" do
    for length <- [64, 191] do
      packet =
        <<0x12, 0x34, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, length, 1, 2, 3, 4, 5, 6, 0, 0, 1, 0, 1>>

      assert :ignore = DNS.spoof_dns_response(packet, @spoof_ip)
    end
  end

  test "live UDP responder answers queries on an ephemeral port and stops cleanly" do
    assert {:ok, port} = free_udp_port()

    {:ok, pid} = DNS.start_link(port, @spoof_ip)
    {:ok, socket} = :gen_udp.open(0, [:binary, active: false])

    packet = query("captive.example", 1)
    assert {:ok, response} = udp_query(socket, port, packet, 20)
    assert binary_part(response, byte_size(response) - 4, 4) == <<192, 168, 4, 1>>

    assert :ok = DNS.stop(pid)
    :gen_udp.close(socket)
  end

  defp free_udp_port do
    case :gen_udp.open(0, [:binary, ip: {127, 0, 0, 1}]) do
      {:ok, socket} ->
        {:ok, port} = :inet.port(socket)
        :gen_udp.close(socket)
        {:ok, port}

      _other ->
        :error
    end
  end

  defp udp_query(_socket, _port, _packet, 0), do: :timeout

  defp udp_query(socket, port, packet, retries) do
    :ok = :gen_udp.send(socket, {127, 0, 0, 1}, port, packet)

    case :gen_udp.recv(socket, 0, 100) do
      {:ok, {_ip, _port, response}} -> {:ok, response}
      {:error, :timeout} -> udp_query(socket, port, packet, retries - 1)
    end
  end
end

defmodule AvmWifiSetup.CaptiveHTTPTest do
  use ExUnit.Case, async: false

  alias AvmWifiSetup.CaptiveHTTP
  alias AvmWifiSetup.Test.Esp
  alias AvmWifiSetup.TestHelpers
  alias AvmWifiSetup.TestState

  setup do
    TestState.init()
    TestState.put(:forwarder, self())

    channel = TestHelpers.unique_channel()
    {:ok, channel_pid} = AvmWifiSetup.Test.PubSub.start(channel)

    on_exit(fn -> TestHelpers.stop_channel(channel) end)

    {:ok, channel: channel, channel_pid: channel_pid}
  end

  describe "parse_form_body/1" do
    test "decodes ssid and psk pairs" do
      assert CaptiveHTTP.parse_form_body("ssid=My+Net&psk=p%40ss") ==
               %{ssid: "My Net", psk: "p@ss"}
    end

    test "tolerates missing fields and unknown keys" do
      assert CaptiveHTTP.parse_form_body("ssid=OnlyName") == %{ssid: "OnlyName"}
      assert CaptiveHTTP.parse_form_body("foo=bar") == %{}
      assert CaptiveHTTP.parse_form_body("") == %{}
    end

    test "returns an empty map for non-binary bodies" do
      assert CaptiveHTTP.parse_form_body(nil) == %{}
      assert CaptiveHTTP.parse_form_body([1, 2]) == %{}
    end
  end

  describe "url_decode/1" do
    test "converts + to space and decodes %XX escapes" do
      assert CaptiveHTTP.url_decode("a+b") == "a b"
      assert CaptiveHTTP.url_decode("a%20b") == "a b"
      assert CaptiveHTTP.url_decode("caf%C3%A9") == "café"
    end

    test "preserves malformed escapes literally" do
      assert CaptiveHTTP.url_decode("%2%20") == "%2 "
      assert CaptiveHTTP.url_decode("%%20") == "% "
      assert CaptiveHTTP.url_decode("%ZZ") == "%ZZ"
      assert CaptiveHTTP.url_decode("100%") == "100%"
    end
  end

  describe "escape_html/1" do
    test "escapes the HTML-significant characters" do
      assert CaptiveHTTP.escape_html("a&b<c>d\"e") == "a&amp;b&lt;c&gt;d&quot;e"
    end

    test "returns an empty string for non-binaries" do
      assert CaptiveHTTP.escape_html(nil) == ""
      assert CaptiveHTTP.escape_html(123) == ""
    end
  end

  describe "validate_credentials/2" do
    test "requires a non-empty SSID" do
      assert CaptiveHTTP.validate_credentials("", "") == {:error, :missing_ssid}
    end

    test "rejects SSIDs longer than 32 bytes" do
      assert CaptiveHTTP.validate_credentials(String.duplicate("a", 33), "") ==
               {:error, :ssid_too_long}

      assert CaptiveHTTP.validate_credentials(String.duplicate("a", 32), "") == :ok
    end

    test "accepts open networks with a blank PSK" do
      assert CaptiveHTTP.validate_credentials("Open", "") == :ok
    end

    test "rejects PSKs of 1..7 bytes" do
      for length <- 1..7 do
        assert CaptiveHTTP.validate_credentials("Net", String.duplicate("p", length)) ==
                 {:error, :invalid_psk}
      end
    end

    test "accepts PSKs of 8..64 bytes" do
      assert CaptiveHTTP.validate_credentials("Net", "12345678") == :ok
      assert CaptiveHTTP.validate_credentials("Net", String.duplicate("p", 64)) == :ok

      assert CaptiveHTTP.validate_credentials("Net", String.duplicate("p", 65)) ==
               {:error, :invalid_psk}
    end

    test "rejects non-binary input" do
      assert CaptiveHTTP.validate_credentials(nil, "") == {:error, :invalid_credentials}
    end
  end

  describe "handle_http_req/2 GET" do
    test "serves the setup page with RSSI, open hint and escaped SSIDs" do
      state = TestHelpers.state(scan_results: TestHelpers.sample_networks())

      assert {:close, %{"Content-Type" => "text/html"}, html} =
               CaptiveHTTP.handle_http_req(TestHelpers.request(:get, []), state)

      assert html =~ "WiFi Setup"
      assert html =~ "(open)"
      assert html =~ "(-45 dBm)"
      assert html =~ "(-70 dBm)"
      assert html =~ "Sec&lt;ure&gt;"
      refute html =~ "Sec<ure>"
    end

    test "the password field is not required" do
      state = TestHelpers.state(scan_results: [])

      {:close, _headers, html} =
        CaptiveHTTP.handle_http_req(TestHelpers.request(:get, []), state)

      assert html =~ ~r/name="psk"/
      refute html =~ ~r/name="psk"[^>]*required/
      assert html =~ ~r/name="ssid"[^>]*required/
    end

    test "captive probe paths serve the setup page" do
      state = TestHelpers.state(scan_results: TestHelpers.sample_networks())

      for path <- [["generate_204"], ["hotspot-detect.html"]] do
        assert {:close, %{"Content-Type" => "text/html"}, html} =
                 CaptiveHTTP.handle_http_req(TestHelpers.request(:get, path), state)

        assert html =~ "WiFi Setup"
        assert html =~ "OpenNet"
      end
    end

    test "shows the scanning note for a scan store that is still scanning" do
      pid = TestHelpers.scan_store(self(), :scanning, [])
      state = TestHelpers.state(scan_results: pid)

      {:close, _headers, html} =
        CaptiveHTTP.handle_http_req(TestHelpers.request(:get, []), state)

      assert html =~ "Scanning for nearby networks"
    end

    test "renders networks from a ready scan store" do
      pid = TestHelpers.scan_store(self(), :ready, TestHelpers.sample_networks())
      state = TestHelpers.state(scan_results: pid)

      {:close, _headers, html} =
        CaptiveHTTP.handle_http_req(TestHelpers.request(:get, []), state)

      assert html =~ "OpenNet"
      assert html =~ "(open)"
      refute html =~ "Scanning for nearby networks..."
    end

    test "returns not_found for /favicon.ico" do
      state = TestHelpers.state()

      assert {:error, :not_found} =
               CaptiveHTTP.handle_http_req(TestHelpers.request(:get, ["favicon.ico"]), state)
    end
  end

  describe "handle_http_req/2 rescan" do
    test "GET /rescan asks the scan store to rescan and returns a refreshing page" do
      pid = TestHelpers.scan_store(self(), :ready, [])
      state = TestHelpers.state(scan_results: pid)

      assert {:close, %{"Content-Type" => "text/html"}, html} =
               CaptiveHTTP.handle_http_req(TestHelpers.request(:get, ["rescan"]), state)

      assert html =~ "http-equiv=\"refresh\""
      assert html =~ "3;url=/"
      assert_receive {:scan_store_received, :rescan}, 1_000
    end

    test "POST /rescan behaves like GET /rescan" do
      pid = TestHelpers.scan_store(self(), :ready, [])
      state = TestHelpers.state(scan_results: pid)

      assert {:close, %{"Content-Type" => "text/html"}, html} =
               CaptiveHTTP.handle_http_req(TestHelpers.request(:post, ["rescan"]), state)

      assert html =~ "3;url=/"
      assert_receive {:scan_store_received, :rescan}, 1_000
    end

    test "rescan with a plain list of networks is a no-op" do
      state = TestHelpers.state(scan_results: [])

      assert {:close, _headers, html} =
               CaptiveHTTP.handle_http_req(TestHelpers.request(:get, ["rescan"]), state)

      assert html =~ "3;url=/"
    end
  end

  describe "handle_http_req/2 POST /save" do
    test "rejects invalid credentials without touching NVS" do
      state = TestHelpers.state()

      assert {:close, %{"Content-Type" => "text/html"}, html} =
               CaptiveHTTP.handle_http_req(
                 TestHelpers.request(:post, ["save"], "ssid=&psk=whatever"),
                 state
               )

      assert html =~ "Invalid credentials"
      refute Enum.any?(TestState.calls(), &match?({:nvs_put, _, _, _}, &1))
    end

    test "rejects a too-short WPA2 password without touching NVS" do
      state = TestHelpers.state()

      assert {:close, _headers, html} =
               CaptiveHTTP.handle_http_req(
                 TestHelpers.request(:post, ["save"], "ssid=Net&psk=short"),
                 state
               )

      assert html =~ "8 to 64 characters"
      refute Enum.any?(TestState.calls(), &match?({:nvs_put, _, _, _}, &1))
    end

    test "persists valid WPA2 credentials and publishes the event", %{channel: channel} do
      state = TestHelpers.state(pubsub_channel: channel)

      assert {:close, %{"Content-Type" => "text/html"}, html} =
               CaptiveHTTP.handle_http_req(
                 TestHelpers.request(:post, ["save"], "ssid=Home+Net&psk=secret123"),
                 state
               )

      assert html =~ "Saved"
      assert html =~ "Home Net"
      assert {:nvs_put, :avm_wifi_setup, :ssid, "Home Net"} in TestState.calls()
      assert {:nvs_put, :avm_wifi_setup, :psk, "secret123"} in TestState.calls()

      assert_received {:pubsub, ^channel, [:avm_wifi_setup, :wifi_status],
                       {:credentials_saved, "Home Net"}}
    end

    test "persists open networks with an empty PSK", %{channel: channel} do
      state = TestHelpers.state(pubsub_channel: channel)

      assert {:close, _headers, html} =
               CaptiveHTTP.handle_http_req(
                 TestHelpers.request(:post, ["save"], "ssid=Open+WiFi&psk="),
                 state
               )

      assert html =~ "Saved"
      assert {:nvs_put, :avm_wifi_setup, :psk, ""} in TestState.calls()
      assert_received {:pubsub, ^channel, _topic, {:credentials_saved, "Open WiFi"}}
    end

    test "does not publish when the pubsub channel is missing" do
      state = TestHelpers.state(pubsub_channel: :definitely_not_running_channel)

      assert {:close, _headers, html} =
               CaptiveHTTP.handle_http_req(
                 TestHelpers.request(:post, ["save"], "ssid=Home&psk=secret123"),
                 state
               )

      assert html =~ "Saved"
      refute_received {:pubsub, _, _, _}
    end

    test "does not call esp.restart when restart is disabled" do
      state = TestHelpers.state(restart: false)

      {:close, _headers, html} =
        CaptiveHTTP.handle_http_req(
          TestHelpers.request(:post, ["save"], "ssid=Home&psk=secret123"),
          state
        )

      assert html =~ "Saved"
      refute :esp_restart in TestState.calls()
      assert Esp.nvs_get_binary(:avm_wifi_setup, :ssid, "") == "Home"
    end
  end
end

defmodule AvmWifiSetupTest do
  use ExUnit.Case, async: false

  alias AvmWifiSetup.{Config, Test.Esp, TestHelpers, TestState}

  setup do
    TestState.init()
    TestState.put(:forwarder, self())

    channel = TestHelpers.unique_channel()
    on_exit(fn -> TestHelpers.stop_channel(channel) end)

    {:ok, channel: channel}
  end

  describe "start/1 AP PSK validation" do
    test "rejects PSKs shorter than 8 bytes" do
      assert {:error, :invalid_ap_psk} =
               AvmWifiSetup.start(
                 force_ap: true,
                 ap: [psk: "short12"],
                 pubsub: nil,
                 esp_mod: Esp
               )
    end

    test "rejects PSKs longer than 63 bytes" do
      assert {:error, :invalid_ap_psk} =
               AvmWifiSetup.start(
                 force_ap: true,
                 ap: [psk: String.duplicate("a", 64)],
                 pubsub: nil,
                 esp_mod: Esp
               )
    end

    test "rejects non-binary PSKs" do
      assert {:error, :invalid_ap_psk} =
               AvmWifiSetup.start(force_ap: true, ap: [psk: 1234], pubsub: nil, esp_mod: Esp)
    end

    test "accepts open APs (nil and empty PSK) and 8..63-byte PSKs", %{channel: channel} do
      for psk <- [nil, "", "12345678", String.duplicate("a", 63)] do
        assert {:ok, pid} =
                 AvmWifiSetup.start(
                   async: true,
                   force_ap: true,
                   ap: [psk: psk],
                   pubsub: channel,
                   esp_mod: Esp,
                   network_mod: AvmWifiSetup.Test.Network,
                   pubsub_mod: AvmWifiSetup.Test.PubSub
                 )

        assert is_pid(pid)
        Process.exit(pid, :kill)
      end
    end
  end

  describe "credential helpers" do
    test "configured?/1, config/1 and reset/1 delegate to persisted NVS" do
      refute AvmWifiSetup.configured?(esp_mod: Esp)
      assert AvmWifiSetup.config(esp_mod: Esp) == [ssid: "", psk: ""]

      {:ok, _} = Config.put("Home", "secret123", esp_mod: Esp)
      assert AvmWifiSetup.configured?(esp_mod: Esp)
      assert AvmWifiSetup.config(esp_mod: Esp) == [ssid: "Home", psk: "secret123"]

      assert :ok = AvmWifiSetup.reset(esp_mod: Esp)
      refute AvmWifiSetup.configured?(esp_mod: Esp)
    end
  end

  describe "STA mode" do
    test "connects, auto-starts PubSub and publishes :connecting/connected", %{channel: channel} do
      TestHelpers.save_credentials("HomeNet", "secret12345")

      TestState.put(
        :sta_start_script,
        {:got_ip, {{192, 168, 1, 50}, {255, 255, 255, 0}, {192, 168, 1, 1}}}
      )

      refute Process.whereis(channel)

      assert {:ok, {{192, 168, 1, 50}, {255, 255, 255, 0}, {192, 168, 1, 1}}} =
               AvmWifiSetup.start(TestHelpers.options(channel, dhcp_hostname: "mynode"))

      assert is_pid(Process.whereis(channel))
      assert_received {:pubsub, ^channel, [:avm_wifi_setup, :wifi_status], :connecting}

      assert_received {:pubsub, ^channel, [:avm_wifi_setup, :wifi_status],
                       {:connected, {{192, 168, 1, 50}, {192, 168, 1, 1}}}}

      config = TestState.get(:last_network_start_config)
      sta = config[:sta]
      assert sta[:ssid] == "HomeNet"
      assert sta[:psk] == "secret12345"
      assert sta[:dhcp_hostname] == "mynode"
    end

    test "omits :psk for open networks", %{channel: channel} do
      TestHelpers.save_credentials("Cafe", "")

      TestState.put(
        :sta_start_script,
        {:got_ip, {{10, 0, 0, 7}, {255, 255, 255, 0}, {10, 0, 0, 1}}}
      )

      assert {:ok, _ip_info} = AvmWifiSetup.start(TestHelpers.options(channel))

      config = TestState.get(:last_network_start_config)
      refute Keyword.has_key?(config[:sta], :psk)
      assert config[:sta][:ssid] == "Cafe"
      refute Keyword.has_key?(config[:sta], :dhcp_hostname)
    end

    test "pubsub: nil disables publishing but still connects", %{channel: _channel} do
      TestHelpers.save_credentials("HomeNet", "secret12345")

      TestState.put(
        :sta_start_script,
        {:got_ip, {{192, 168, 1, 50}, {255, 255, 255, 0}, {192, 168, 1, 1}}}
      )

      assert {:ok, _ip_info} = AvmWifiSetup.start(TestHelpers.options(nil))

      refute_received {:pubsub, _, _, _}
    end

    test "post-boot disconnects reconnect without leaking messages to the caller", %{
      channel: channel
    } do
      TestHelpers.save_credentials("HomeNet", "secret12345")

      TestState.put(
        :sta_start_script,
        {:got_ip, {{192, 168, 1, 50}, {255, 255, 255, 0}, {192, 168, 1, 1}}}
      )

      TestState.put(
        :sta_connect_ip,
        {{192, 168, 1, 51}, {255, 255, 255, 0}, {192, 168, 1, 1}}
      )

      assert {:ok, _ip_info} = AvmWifiSetup.start(TestHelpers.options(channel))
      TestHelpers.flush_pubsub()

      config = TestState.get(:last_network_start_config)
      config[:sta][:disconnected].()

      assert_receive {:pubsub, ^channel, _topic, :disconnected}, 2_000

      assert_receive {:pubsub, ^channel, _topic,
                      {:connected, {{192, 168, 1, 51}, {192, 168, 1, 1}}}},
                     2_000

      assert :sta_connect in TestState.calls()

      # The reconnect is driven by the internal manager: nothing else should
      # land in the caller's mailbox.
      refute_receive {:pubsub, ^channel, _topic, _msg}, 100
      refute_receive {_ref, _payload}, 100
    end
  end

  describe "STA retry exhaustion" do
    test "return_error respects the monotonic budget on connect timeouts", %{channel: channel} do
      TestHelpers.save_credentials("HomeNet", "secret12345")
      TestState.put(:sta_start_script, :silent)

      started_at = System.monotonic_time(:millisecond)

      assert {:error, :sta_exhausted} =
               AvmWifiSetup.start(
                 TestHelpers.options(channel,
                   connect_timeout_ms: 5_000,
                   sta_retry: [
                     max_duration_ms: 100,
                     backoff_base_ms: 10,
                     backoff_cap_ms: 10,
                     on_exhausted: :return_error
                   ]
                 )
               )

      elapsed = System.monotonic_time(:millisecond) - started_at
      # A single 5s connect wait must never be allowed to overshoot the budget.
      assert elapsed < 2_000

      assert_received {:pubsub, ^channel, _topic, {:sta_retry, _attempt, :timeout}}
      assert_received {:pubsub, ^channel, _topic, :sta_exhausted}

      # The retry loop stopped the half-open station connection.
      assert :network_stop in TestState.calls()
    end

    test "connect_timeout_ms caps each individual attempt", %{channel: channel} do
      TestHelpers.save_credentials("HomeNet", "secret12345")
      TestState.put(:sta_start_script, :silent)

      assert {:error, :sta_exhausted} =
               AvmWifiSetup.start(
                 TestHelpers.options(channel,
                   connect_timeout_ms: 20,
                   sta_retry: [
                     max_duration_ms: 400,
                     backoff_base_ms: 5,
                     backoff_cap_ms: 5,
                     on_exhausted: :return_error
                   ]
                 )
               )

      # Several 20ms attempts fit in the 400ms budget; the default 15s wait
      # would have allowed only one.
      assert_received {:pubsub, ^channel, _topic, {:sta_retry, 2, :timeout}}
      assert_received {:pubsub, ^channel, _topic, :sta_exhausted}
    end

    test "wipe_and_reboot clears NVS and restarts the device", %{channel: channel} do
      TestHelpers.save_credentials("HomeNet", "secret12345")

      assert :ok =
               AvmWifiSetup.start(
                 TestHelpers.options(channel,
                   wipe_delay_ms: 5,
                   sta_retry: [max_duration_ms: 0, on_exhausted: :wipe_and_reboot]
                 )
               )

      calls = TestState.calls()
      assert {:nvs_erase_all, :avm_wifi_setup} in calls
      assert :esp_restart in calls
      refute AvmWifiSetup.configured?(esp_mod: Esp)
      assert_received {:pubsub, ^channel, _topic, :sta_exhausted}
    end

    test "ap_mode stops STA and enters AP mode", %{channel: channel} do
      TestHelpers.save_credentials("HomeNet", "secret12345")

      task =
        Task.async(fn ->
          AvmWifiSetup.start(
            TestHelpers.options(channel,
              sta_retry: [max_duration_ms: 0, on_exhausted: :ap_mode]
            )
          )
        end)

      assert_receive {:pubsub, ^channel, _topic, :sta_exhausted}, 2_000
      assert_receive {:pubsub, ^channel, _topic, :ap_mode}, 2_000
      assert_receive {:pubsub, ^channel, _topic, {:ap_mode, "AtomVM AP"}}, 2_000

      assert :network_stop in TestState.calls()

      Task.shutdown(task, :brutal_kill)
    end
  end

  describe "async mode" do
    test "async: true + force_ap returns a pid with PubSub already running", %{channel: channel} do
      assert {:ok, pid} =
               AvmWifiSetup.start(TestHelpers.options(channel, async: true, force_ap: true))

      assert is_pid(pid)
      refute pid == self()
      assert is_pid(Process.whereis(channel))
      assert_receive {:pubsub, ^channel, _topic, :ap_mode}, 2_000

      assert_receive {:pubsub, ^channel, _topic, {:ap_mode, "AtomVM AP"}}, 2_000

      Process.exit(pid, :kill)
    end

    test "force_ap ignores saved credentials", %{channel: channel} do
      TestHelpers.save_credentials("HomeNet", "secret12345")

      assert {:ok, pid} =
               AvmWifiSetup.start(TestHelpers.options(channel, async: true, force_ap: true))

      assert_receive {:pubsub, ^channel, _topic, :ap_mode}, 2_000
      assert_receive {:pubsub, ^channel, _topic, {:ap_mode, _ssid}}, 2_000

      # STA credentials were never used.
      refute_received {:pubsub, ^channel, _topic, :connecting}

      Process.exit(pid, :kill)
    end
  end
end
