# AvmWifiSetup

WiFi provisioning library for **AtomVM/ESP32** — starts a captive portal in AP mode to collect and persist WiFi station credentials in NVS.

## How it works

`AvmWifiSetup.start/1` inspects the credentials saved in NVS:

- **Saved SSID** — the device joins that network as a station (STA) and blocks until it has an IP address (or the retry budget is exhausted).
- **No saved SSID** — an open or WPA2 access point is started with a captive portal (DNS + HTTP) where the user enters credentials. Once saved, the device reboots and reconnects in STA mode.

## Usage

```elixir
# Simplest usage — blocks until connected
{:ok, {ip, _netmask, _gateway}} = AvmWifiSetup.start()

# Custom portal network and PubSub channel
AvmWifiSetup.start(
  ap: [ssid: "MySetup", psk: "secret123"],
  pubsub: :my_pubsub
)

# Open portal AP (no password)
AvmWifiSetup.start(ap: [psk: nil])

# Never block the caller
{:ok, pid} = AvmWifiSetup.start(async: true, force_ap: true)

# Always launch the portal, even when credentials are saved
AvmWifiSetup.start(force_ap: true)
```

### Inspecting and clearing credentials

```elixir
AvmWifiSetup.configured?()          # => true when an SSID is stored
AvmWifiSetup.config()               # => [ssid: "Home WiFi", psk: "secret123"]
AvmWifiSetup.reset()                # erase credentials, portal on next boot
```

## PubSub events

Status events are published via `avm_pubsub` so your application can react to WiFi lifecycle changes without polling.

**Topic:** `[:avm_wifi_setup, :wifi_status]`
**Default channel:** `:pubsub` (override with the `:pubsub` option, or disable with `pubsub: nil`)

When `:pubsub` is an atom, the channel is started automatically if it is not already running; you do not need to start `:avm_pubsub` before calling `start/1`.

| Message | When |
|---|---|
| `:connecting` | Saved credentials found; attempting STA connection |
| `:ap_mode` | No saved credentials; launching captive portal AP |
| `{:ap_mode, ssid}` | AP network interface is up and serving the portal |
| `{:connected, {ip, gateway}}` | STA connected and received an IP address |
| `:disconnected` | STA lost connection |
| `{:sta_retry, attempt, reason}` | STA connection attempt failed; will retry |
| `:sta_exhausted` | STA retry budget exhausted; wiping creds, returning an error, or falling back to AP mode |
| `{:credentials_saved, ssid}` | User submitted the captive portal form; reboot pending |
| `{:client_connected, mac}` | A device connected to the AP |
| `{:client_disconnected, mac}` | A device disconnected from the AP |

### Subscribing

```elixir
:avm_pubsub.sub(:pubsub, [:avm_wifi_setup, :wifi_status])

receive do
  {:pubsub, [:avm_wifi_setup, :wifi_status], {:connected, {ip, _gateway}}} ->
    :io.format("Connected! IP: ~p~n", [ip])

  {:pubsub, [:avm_wifi_setup, :wifi_status], {:sta_retry, attempt, reason}} ->
    :io.format("Retry ~p: ~p~n", [attempt, reason])

  {:pubsub, [:avm_wifi_setup, :wifi_status], :sta_exhausted} ->
    IO.puts("Giving up on STA connection")
end
```

## Options

| Option | Default | Description |
|---|---|---|
| `:ap` | `[ssid: "AtomVM AP", psk: "atomvm123"]` | AP mode SSID and PSK |
| `:force_ap` | `false` | Skip STA mode and always launch the captive portal |
| `:async` | `false` | Spawn the worker and return `{:ok, pid}` immediately |
| `:pubsub` | `:pubsub` | `avm_pubsub` channel atom for status events (`nil` disables publishing) |
| `:sntp_host` | `"time-d-b.nist.gov"` | SNTP time-sync server hostname (`nil` to disable) |
| `:dhcp_hostname` | `nil` | Optional DHCP hostname reported in STA mode |
| `:sta_retry` | see below | STA reconnection retry config |

### `:ap` options

| Key | Default | Description |
|---|---|---|
| `:ssid` | `"AtomVM AP"` | Portal network name |
| `:psk` | `"atomvm123"` | Portal password; `nil` or `""` creates an open AP |
| `:ap_started` | `nil` | Zero-arity callback invoked once the portal is serving |

### `:sta_retry` options

| Key | Default | Description |
|---|---|---|
| `:max_duration_ms` | `600_000` | Total retry window before giving up |
| `:backoff_base_ms` | `5_000` | Initial retry delay (doubles each attempt) |
| `:backoff_cap_ms` | `30_000` | Maximum per-retry delay |
| `:on_exhausted` | `:wipe_and_reboot` | `:wipe_and_reboot`, `:return_error`, or `:ap_mode` |

### Open networks

Portal submissions with a blank password and `put/3` calls with `psk: nil` or `psk: ""` are stored as open networks; the STA connection is then configured without a `:psk`.

## Installation

If [available in Hex](https://hex.pm/docs/publish), the package can be installed by adding `avm_wifi_setup` to your list of dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:avm_wifi_setup, "~> 0.1.0"}
  ]
end
```

Documentation can be generated with [ExDoc](https://github.com/elixir-lang/ex_doc)
and published on [HexDocs](https://hexdocs.pm). Once published, the docs can
be found at <https://hexdocs.pm/avm_wifi_setup>.

## Testing

The pure helpers (`AvmWifiSetup.Config`, `AvmWifiSetup.DNS.spoof_dns_response/2`, and the `AvmWifiSetup.CaptiveHTTP` parsing/validation helpers) are covered by host unit tests that inject mock `:esp`, `:network` and `:avm_pubsub` modules:

```sh
mix test
```

Real WiFi behaviour (AP/STA transitions, captive portal, NVS persistence) still requires an ESP32; flash the demo entrypoint in `examples/demo.ex` for on-device testing.

## Flashing

```sh
mix atomvm.esp32.flash --port /dev/tty.usbserial-014863E5
```

The flash task builds `examples/demo.ex` (`AvmWifiSetup.Demo`) as the AtomVM start module.
