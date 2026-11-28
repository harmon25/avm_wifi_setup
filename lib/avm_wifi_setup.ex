defmodule AvmWifiSetup do
  @moduledoc """
  WiFi provisioning for AtomVM/ESP32.

  `start/1` decides between station (STA) and access-point (AP) mode based on
  the credentials persisted in NVS:

    * If an SSID has been saved (or `force_ap: false` with saved credentials),
      the device connects to that network as a station and blocks until it has
      an IP address.
    * Otherwise it brings up an open or WPA2 access point running a captive
      portal (DNS + HTTP), where the user can enter new credentials. Once
      saved, the device reboots and reconnects in STA mode.

  ## Status events (PubSub)

  Status is published over `avm_pubsub` on the topic
  `[:avm_wifi_setup, :wifi_status]`. Use `:avm_pubsub.sub/2` to subscribe:

      :avm_pubsub.sub(:pubsub, [:avm_wifi_setup, :wifi_status])

  Events:

    * `:connecting` — saved credentials found; attempting a STA connection
    * `:ap_mode` — no saved credentials; launching the captive portal AP
    * `{:ap_mode, ssid}` — AP interface is up and serving the portal
    * `{:connected, {ip, gateway}}` — STA connected and got an IP address
    * `:disconnected` — STA lost its connection (reconnect is attempted)
    * `{:sta_retry, attempt, reason}` — STA attempt `attempt` failed
    * `:sta_exhausted` — STA retry budget exhausted
    * `{:credentials_saved, ssid}` — portal form submitted; reboot pending
    * `{:client_connected, mac}` — a device joined the AP
    * `{:client_disconnected, mac}` — a device left the AP

  ## Options

    * `:ap` — AP configuration keyword list:
      * `:ssid` — portal network name (default: `"AtomVM AP"`)
      * `:psk` — portal password (default: `"atomvm123"`); `nil` or `""`
        creates an open AP
      * `:ap_started` — zero-arity callback invoked once the AP is serving
    * `:sntp_host` — SNTP time-sync server hostname
      (default: `"time-d-b.nist.gov"`, `nil` to disable time sync)
    * `:dhcp_hostname` — optional DHCP hostname reported in STA mode
    * `:pubsub` — atom name of the `avm_pubsub` channel used for status events
      (default: `:pubsub`, `nil` to disable publishing). When set to an atom the
      channel is started if it is not already running.
    * `:sta_retry` — STA retry configuration keyword list:
      * `:max_duration_ms` — total time to keep retrying (default: `600_000`)
      * `:backoff_base_ms` — first retry delay, doubling per attempt
        (default: `5_000`)
      * `:backoff_cap_ms` — maximum per-retry delay (default: `30_000`)
      * `:on_exhausted` — `:wipe_and_reboot` (default), `:return_error`, or
        `:ap_mode` to fall back to the captive portal
    * `:force_ap` — skip STA mode and always launch the captive portal
      (default: `false`)
    * `:async` — when `true`, spawn the setup worker and return `{:ok, pid}`
      immediately instead of blocking (default: `false`)
    * `:esp_mod` — module used for NVS/restart operations (default: `:esp`)
    * `:network_mod` — module used for WiFi operations (default: `:network`)
    * `:pubsub_mod` — module used for PubSub operations (default: `:avm_pubsub`)

  ## Examples

      # Block until connected (default AP config if no saved credentials)
      {:ok, {ip, _netmask, _gateway}} = AvmWifiSetup.start()

      # Custom portal network and pubsub channel
      AvmWifiSetup.start(
        ap: [ssid: "MySetup", psk: "secret123"],
        pubsub: :my_pubsub
      )

      # Never block the caller
      {:ok, pid} = AvmWifiSetup.start(async: true, force_ap: true)
  """

  alias AvmWifiSetup.{Ap, Config}

  @doc """
  Starts WiFi provisioning as described in the module documentation.

  Returns:

    * `{:ok, {ip, netmask, gateway}}` when synchronously connected in STA mode
    * `{:ok, pid}` when `async: true`
    * `{:error, :sta_exhausted}` when STA retries are exhausted and
      `sta_retry: [on_exhausted: :return_error]` is configured
    * `{:error, :invalid_ap_psk}` when the configured AP PSK is not `nil`, `""`,
      or 8..63 bytes long
  """
  def start(opts \\ []) do
    opts = opts || []

    ap_opts = Keyword.get(opts, :ap, []) || []
    psk = Keyword.get(ap_opts, :psk)

    with :ok <- validate_ap_psk(psk) do
      ensure_pubsub(Keyword.get(opts, :pubsub, :pubsub), Ap.pubsub_mod(opts))

      if Keyword.get(opts, :async, false) do
        {:ok, spawn(fn -> Ap.start(opts) end)}
      else
        Ap.start(opts)
      end
    end
  end

  @doc """
  Erases the persisted WiFi credentials and returns to the captive portal on
  the next boot.

  Accepts the same `:esp_mod` injection option as `AvmWifiSetup.Config.reset/1`.
  """
  def reset(opts \\ []), do: Config.reset(opts)

  @doc """
  Returns `true` if an SSID has been persisted (open networks included).
  """
  def configured?(opts \\ []), do: Config.configured?(opts)

  @doc """
  Returns the persisted credentials as `[ssid: ssid, psk: psk]`.
  """
  def config(opts \\ []), do: Config.get(opts)

  @doc false
  def ensure_pubsub(channel, pubsub_mod), do: Ap.ensure_pubsub(channel, pubsub_mod)

  defp validate_ap_psk(nil), do: :ok
  defp validate_ap_psk(""), do: :ok

  defp validate_ap_psk(psk) when is_binary(psk) do
    if :erlang.byte_size(psk) in 8..63 do
      :ok
    else
      {:error, :invalid_ap_psk}
    end
  end

  defp validate_ap_psk(_psk), do: {:error, :invalid_ap_psk}
end
