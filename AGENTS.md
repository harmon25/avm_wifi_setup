# avm_wifi_setup

WiFi provisioning library for **AtomVM/ESP32**. Starts a captive portal in AP mode to collect and persist WiFi credentials via NVS.

## Commands

| Command | Purpose |
|---|---|
| `mix compile` | Compile the library |
| `mix format` | Format all source |
| `mix atomvm.check` | Check application code for unsupported AtomVM instructions |
| `mix test` | Host unit tests (no ESP32 required; uses mock `:esp`/`:network`/`:avm_pubsub` modules) |
| `mix atomvm.esp32.flash --port /dev/tty.usbserial-<X>` | Flash firmware to ESP32 |

## Architecture

- `lib/avm_wifi_setup.ex` — public API (`AvmWifiSetup.start/1`, `reset/0`, `configured?/0`, `config/0`); default AP: SSID `"AtomVM AP"`, PSK `"atomvm123"`
- `lib/avm_wifi_setup/ap.ex` — AP or STA startup; STA path used when saved credentials exist; retry loop, reconnect manager and scan store
- `lib/avm_wifi_setup/captive_http.ex` — HTTP server on port 80; serves form at `/`, saves credentials at `POST /save`, reboots via `:esp.restart()`
- `lib/avm_wifi_setup/dns.ex` — naive DNS responder on port 53; answers all queries with the ESP IP `192.168.4.1` (captive portal trick)
- `lib/avm_wifi_setup/config.ex` — NVS-backed credential persistence via `:esp.nvs_*`
- `examples/demo.ex` — entrypoint for flashing (`AvmWifiSetup.Demo`, referenced in `mix.exs` `atomvm: [start: AvmWifiSetup.Demo]`); compiled only for `:dev`/`:test`
- `test/avm_wifi_setup_test.exs` — host unit tests covering config, DNS packet building, captive portal helpers and AP/STA control flow

## NVS namespace

Credentials live in the NVS namespace `:avm_wifi_setup`. It is 14 characters, which stays under the ESP-IDF limit of 15 characters for namespace names.

## AtomVM NIF/FFI modules

`:network`, `:esp` and `:avm_pubsub` are AtomVM ERLANGFFI modules available only on-device, so host builds cannot resolve them. The modules that call them declare `@compile {:no_warn_undefined, [:avm_pubsub, :esp, :network]}` (the equivalent of the old `xref: [exclude: ...]` in `mix.exs`, which has been removed). Do not treat warnings about these modules as errors.

## Testing quirks

- Host tests inject mocks via the `:esp_mod`, `:network_mod` and `:pubsub_mod` options; they are fast, deterministic and hardware-free
- Real WiFi behaviour (AP/STA transitions, captive portal, NVS persistence) still requires an ESP32
- `test/` has no integration tests for the live HTTP server, DNS socket loop or real NVS

## Build artifacts

`.avm` files (`priv.avm`, `avm_wifi_setup.avm`, `deps.avm`) are gitignored build outputs.

## GitHub dependencies

- `exatomvm` — dev-only, git dep (`AtomVM/ExAtomVM`)
- `atomvm_httpd` — git dep (`harmon25/atomvm_httpd`)
