defmodule AvmWifiSetup.Ap do
  @moduledoc """
  Brings up either station (STA) mode from saved credentials or an access point
  (AP) running a captive portal.

  Status is published on the PubSub topic `[:avm_wifi_setup, :wifi_status]` (see
  `AvmWifiSetup` for the full event list).

  ## Testing / dependency injection

  `:network`, `:esp` and `:avm_pubsub` are resolved through the public
  `network_mod/1`, `esp_mod/1` and `pubsub_mod/1` helpers so host unit tests can
  inject mocks via the `:network_mod`, `:esp_mod` and `:pubsub_mod` options.
  """

  @compile {:no_warn_undefined, [:avm_pubsub, :esp, :network]}

  alias AvmWifiSetup.{CaptiveHTTP, Config, DNS}

  @topic [:avm_wifi_setup, :wifi_status]

  @default_ap_config [ssid: "AtomVM AP", psk: "atomvm123"]

  @default_sta_retry [
    max_duration_ms: 600_000,
    backoff_base_ms: 5_000,
    backoff_cap_ms: 30_000,
    on_exhausted: :wipe_and_reboot
  ]

  @connect_timeout_ms 15_000
  @wipe_delay_ms 5_000

  @doc """
  Starts WiFi provisioning. Blocks in AP mode, or until connected / exhausted in
  STA mode.
  """
  def start(opts \\ []) do
    # Give the radio and NVS a moment to settle before touching the network.
    Process.sleep(100)

    opts = opts || []
    force_ap = Keyword.get(opts, :force_ap, false)
    nvs_config = Config.get(opts)
    channel = Keyword.get(opts, :pubsub, :pubsub)
    pubsub = pubsub_mod(opts)

    if not force_ap and nvs_config[:ssid] != "" do
      publish(channel, :connecting, pubsub)
      start_sta(nvs_config, opts)
    else
      publish(channel, :ap_mode, pubsub)
      launch_ap_mode(ap_opts(opts), opts)
    end
  end

  @doc """
  Builds the default AP configuration.
  """
  def default_ap_config, do: @default_ap_config

  @doc """
  PubSub topic used for WiFi status events.
  """
  def topic, do: @topic

  @doc false
  def network_mod(opts), do: Keyword.get(opts, :network_mod, :network)

  @doc false
  def esp_mod(opts), do: Keyword.get(opts, :esp_mod, :esp)

  @doc false
  def pubsub_mod(opts), do: Keyword.get(opts, :pubsub_mod, :avm_pubsub)

  @doc """
  Ensures the PubSub channel is running.

  `nil` channels are a no-op. When an atom channel is given, the process is
  looked up locally and started through `pubsub_mod` only if it is missing.
  """
  def ensure_pubsub(nil, _pubsub_mod), do: :ok

  def ensure_pubsub(channel, pubsub_mod) when is_atom(channel) do
    case Process.whereis(channel) do
      nil ->
        case pubsub_mod.start(channel) do
          {:ok, _pid} -> :ok
          :ok -> :ok
          {:error, {:already_started, _pid}} -> :ok
          other -> other
        end

      _pid ->
        :ok
    end
  end

  def ensure_pubsub(_channel, _pubsub_mod), do: :ok

  @doc """
  Publishes a WiFi status message, starting the PubSub channel if needed.

  `nil` channels are a no-op, which makes it safe to disable status events.
  """
  def publish(nil, _msg, _pubsub_mod), do: :ok

  def publish(channel, msg, pubsub_mod) do
    _ = ensure_pubsub(channel, pubsub_mod)
    pubsub_mod.pub(channel, @topic, msg)
    :ok
  end

  ## STA mode

  defp start_sta(nvs_config, opts) do
    retry = Keyword.merge(@default_sta_retry, Keyword.get(opts, :sta_retry, []) || [])
    manager = spawn_manager(opts)
    config = create_sta_config(nvs_config, opts, manager)
    started_at = :erlang.monotonic_time(:millisecond)

    retry_loop(config, manager, started_at, retry, opts, 0)
  end

  defp retry_loop(config, manager, started_at, retry, opts, attempt) do
    max_ms = retry[:max_duration_ms]

    if elapsed_ms(started_at) >= max_ms do
      exhaust(manager, retry[:on_exhausted], opts)
    else
      case start_network_and_wait(config, manager, opts, started_at, max_ms) do
        {:ok, ip_info} ->
          {:ok, ip_info}

        {:error, {:already_started, _pid}} ->
          :io.format("AvmWifiSetup: WiFi already started, stopping and retrying~n")
          :erlang.apply(network_mod(opts), :stop, [])
          capped_sleep(1_000, started_at, max_ms)
          retry_loop(config, manager, started_at, retry, opts, attempt)

        {:error, reason} ->
          backoff = backoff_ms(attempt, retry[:backoff_base_ms], retry[:backoff_cap_ms])
          channel = Keyword.get(opts, :pubsub, :pubsub)

          :io.format("AvmWifiSetup: attempt ~p failed (~p), retry in ~pms~n", [
            attempt + 1,
            reason,
            backoff
          ])

          publish(channel, {:sta_retry, attempt + 1, reason}, pubsub_mod(opts))

          :erlang.apply(network_mod(opts), :stop, [])
          capped_sleep(backoff, started_at, max_ms)
          retry_loop(config, manager, started_at, retry, opts, attempt + 1)
      end
    end
  end

  defp exhaust(manager, on_exhausted, opts) do
    channel = Keyword.get(opts, :pubsub, :pubsub)

    :io.format("AvmWifiSetup: STA retry budget exhausted~n")
    publish(channel, :sta_exhausted, pubsub_mod(opts))

    case on_exhausted do
      :return_error ->
        send(manager, :stop)
        Process.sleep(100)
        {:error, :sta_exhausted}

      :wipe_and_reboot ->
        IO.puts("AvmWifiSetup: clearing credentials and rebooting")
        send(manager, :stop)
        Config.reset(opts)
        Process.sleep(Keyword.get(opts, :wipe_delay_ms, @wipe_delay_ms))
        :erlang.apply(esp_mod(opts), :restart, [])

      :ap_mode ->
        send(manager, :stop)
        Process.sleep(100)
        :erlang.apply(network_mod(opts), :stop, [])
        publish(channel, :ap_mode, pubsub_mod(opts))
        launch_ap_mode(ap_opts(opts), opts)
    end
  end

  defp start_network_and_wait(config, manager, opts, started_at, max_ms) do
    ref = :erlang.make_ref()
    send(manager, {:wait, self(), ref})

    # Never wait past the retry budget: a single connect attempt must not
    # overshoot `max_duration_ms` when the caller configured a short window.
    timeout =
      min(
        Keyword.get(opts, :connect_timeout_ms, @connect_timeout_ms),
        max(1, max_ms - elapsed_ms(started_at))
      )

    case network_mod(opts).start(config) do
      {:ok, _pid} ->
        receive do
          {^ref, {:ok, ip_info}} ->
            {:ok, ip_info}
        after
          timeout ->
            # Stop the manager from delivering a late result to this process;
            # otherwise every timed-out attempt would leak a message here.
            send(manager, {:clear_waiter, ref})
            flush_ref(ref)
            {:error, :timeout}
        end

      error ->
        send(manager, {:clear_waiter, ref})
        error
    end
  end

  defp flush_ref(ref) do
    receive do
      {^ref, _result} -> flush_ref(ref)
    after
      0 -> :ok
    end
  end

  defp create_sta_config(nvs_config, opts, manager) do
    ssid = nvs_config[:ssid]
    sntp_host = Keyword.get(opts, :sntp_host, "time-d-b.nist.gov")

    sta_config =
      [
        ssid: ssid,
        connected: fn ->
          :io.format("AvmWifiSetup: connected to ~s~n", [ssid])
        end,
        got_ip: fn {ip, netmask, gateway} ->
          :io.format("AvmWifiSetup: got ~p from ~p~n", [ip, gateway])
          send(manager, {:got_ip, ip, netmask, gateway})
        end,
        disconnected: fn ->
          :io.format("AvmWifiSetup: disconnected~n")
          send(manager, :disconnected)
        end
      ] ++
        psk_config(nvs_config[:psk]) ++ dhcp_hostname_config(Keyword.get(opts, :dhcp_hostname))

    if sntp_host do
      [sta: sta_config, sntp: sntp_config(sntp_host)]
    else
      [sta: sta_config]
    end
  end

  defp psk_config(psk) when psk in [nil, ""], do: []
  defp psk_config(psk), do: [psk: psk]

  defp dhcp_hostname_config(nil), do: []
  defp dhcp_hostname_config(hostname), do: [dhcp_hostname: hostname]

  defp sntp_config(host) do
    [
      host: host,
      synchronized: fn {tv_sec, tv_usec} ->
        :io.format("Synchronized time with SNTP server. tv_sec=~p tv_usec=~p~n", [
          tv_sec,
          tv_usec
        ])
      end
    ]
  end

  ## STA manager
  #
  # Owns the `got_ip` / `disconnected` state so late callbacks do not leak
  # messages into the caller's mailbox after `start/1` has returned. Before the
  # first successful connection the retry loop stays in charge; afterwards the
  # manager drives reconnection itself.

  defp spawn_manager(opts) do
    spawn(fn ->
      manager_loop(%{waiter: nil, connected_once: false, reconnect: nil}, opts)
    end)
  end

  defp manager_loop(state, opts) do
    network = network_mod(opts)
    channel = Keyword.get(opts, :pubsub, :pubsub)
    pubsub = pubsub_mod(opts)

    receive do
      {:wait, pid, ref} ->
        manager_loop(%{state | waiter: {pid, ref}}, opts)

      {:clear_waiter, ref} ->
        manager_loop(%{state | waiter: clear_waiter(state.waiter, ref)}, opts)

      {:got_ip, ip, netmask, gateway} ->
        if is_pid(state.reconnect), do: send(state.reconnect, :stop)

        publish(channel, {:connected, {ip, gateway}}, pubsub)

        waiter =
          case state.waiter do
            {pid, ref} ->
              send(pid, {ref, {:ok, {ip, netmask, gateway}}})
              nil

            nil ->
              nil
          end

        manager_loop(%{state | waiter: waiter, connected_once: true, reconnect: nil}, opts)

      :disconnected ->
        publish(channel, :disconnected, pubsub)

        reconnect =
          cond do
            not state.connected_once -> state.reconnect
            is_pid(state.reconnect) and Process.alive?(state.reconnect) -> state.reconnect
            true -> spawn(fn -> reconnect_loop(network, opts, 0) end)
          end

        manager_loop(%{state | reconnect: reconnect}, opts)

      :stop ->
        if is_pid(state.reconnect), do: send(state.reconnect, :stop)
        :ok
    end
  end

  defp clear_waiter({_pid, ref}, ref), do: nil
  defp clear_waiter(waiter, _ref), do: waiter

  defp reconnect_loop(network, opts, attempt) do
    retry = Keyword.merge(@default_sta_retry, Keyword.get(opts, :sta_retry, []) || [])
    backoff = backoff_ms(attempt, retry[:backoff_base_ms], retry[:backoff_cap_ms])

    receive do
      :stop ->
        :ok
    after
      backoff ->
        :io.format("AvmWifiSetup: reconnecting to WiFi (attempt ~p)~n", [attempt + 1])

        case :erlang.apply(network, :sta_connect, []) do
          {:error, reason} ->
            :io.format("AvmWifiSetup: reconnect failed (~p)~n", [reason])
            reconnect_loop(network, opts, attempt + 1)

          _ok_or_initiated ->
            # Wait for `got_ip`, which makes the manager send `:stop`.
            reconnect_loop(network, opts, attempt + 1)
        end
    end
  end

  ## AP mode

  defp ap_opts(opts), do: Keyword.merge(@default_ap_config, Keyword.get(opts, :ap, []) || [])

  defp launch_ap_mode(ap_opts, opts) do
    ap_pid = self()
    config = create_ap_config(ap_opts, opts, ap_pid)

    case network_mod(opts).start(config) do
      {:ok, _pid} ->
        IO.puts("AvmWifiSetup: AP started - serving captive portal")
        Process.sleep(:infinity)

      {:error, {:already_started, _pid}} ->
        IO.puts("AvmWifiSetup: AP already running, blocking")
        Process.sleep(:infinity)

      error ->
        :io.format("AvmWifiSetup: failed to start AP: ~p~n", [error])
        error
    end
  end

  defp create_ap_config(ap_opts, opts, ap_pid) do
    ssid = ap_opts[:ssid]
    channel = Keyword.get(opts, :pubsub, :pubsub)
    pubsub = pubsub_mod(opts)
    user_ap_started = Keyword.get(ap_opts, :ap_started) || Keyword.get(opts, :ap_started)

    ap_config =
      [ssid: ssid] ++
        psk_config(ap_opts[:psk]) ++
        [
          ap_started: fn ->
            publish(channel, {:ap_mode, ssid}, pubsub)
            :io.format("AvmWifiSetup: AP ~s serving captive portal~n", [ssid])

            start_portal(ap_pid, opts, channel)

            if is_function(user_ap_started, 0), do: user_ap_started.(), else: :ok
          end,
          sta_connected: fn mac ->
            :io.format("AvmWifiSetup: client connected ~p~n", [mac])
            publish(channel, {:client_connected, mac}, pubsub)
          end,
          sta_ip_assigned: fn ip ->
            :io.format("AvmWifiSetup: client assigned ~p~n", [ip])
          end,
          sta_disconnected: fn mac ->
            :io.format("AvmWifiSetup: client disconnected ~p~n", [mac])
            publish(channel, {:client_disconnected, mac}, pubsub)
          end
        ]

    [ap: ap_config, sta: [:managed]]
  end

  # Start DNS, the scan store and the portal immediately; the WiFi scan runs
  # asynchronously and updates the store when it completes.
  defp start_portal(ap_pid, opts, channel) do
    # DNS must not be linked to the process running the :network ap_started
    # callback (a DNS crash would take the network server down with it).
    # Link it to the AP owner instead, which lives as long as AP mode does.
    spawn(fn ->
      :erlang.link(ap_pid)
      DNS.start()
    end)

    network = network_mod(opts)
    scan_fun = fn -> perform_scan(network) end
    scan_store = spawn(fn -> scan_store_loop(%{status: :scanning, networks: []}, scan_fun) end)

    portal_opts = Keyword.put(opts, :pubsub_mod, pubsub_mod(opts))
    CaptiveHTTP.start(scan_store, channel, 80, portal_opts)

    spawn(fn -> send(scan_store, {:set, scan_fun.()}) end)

    scan_store
  end

  defp scan_store_loop(state, scan_fun) do
    receive do
      {:get, from, ref} ->
        send(from, {ref, state})
        scan_store_loop(state, scan_fun)

      :rescan ->
        store = self()
        spawn(fn -> send(store, {:set, scan_fun.()}) end)
        scan_store_loop(%{state | status: :scanning}, scan_fun)

      {:set, networks} ->
        scan_store_loop(%{status: :ready, networks: networks}, scan_fun)

      :stop ->
        :ok
    end
  end

  defp perform_scan(network) do
    :io.format("AvmWifiSetup: scanning...~n")

    case network.wifi_scan([{:results, 10}, {:dwell, 300}]) do
      {:ok, {num, nets}} ->
        :io.format("AvmWifiSetup: got ~p nets~n", [num])
        sort_and_dedupe(filter_ssids(nets))

      _other ->
        IO.puts("AvmWifiSetup: scan fail")
        []
    end
  end

  defp filter_ssids(networks) do
    :lists.filter(fn net -> Map.get(net, :ssid, "") != "" end, networks)
  end

  # Sort by RSSI (strongest first) and keep the first entry for each SSID.
  defp sort_and_dedupe(networks) do
    sorted =
      :lists.sort(
        fn a, b -> Map.get(a, :rssi, -100) >= Map.get(b, :rssi, -100) end,
        networks
      )

    deduped =
      :lists.foldl(
        fn net, acc ->
          ssid = Map.get(net, :ssid)

          case :lists.any(fn n -> Map.get(n, :ssid) == ssid end, acc) do
            true -> acc
            false -> [net | acc]
          end
        end,
        [],
        sorted
      )

    :lists.reverse(deduped)
  end

  ## Timing helpers

  defp elapsed_ms(started_at), do: :erlang.monotonic_time(:millisecond) - started_at

  defp capped_sleep(ms, started_at, max_ms) do
    remaining = max_ms - elapsed_ms(started_at)
    Process.sleep(min(ms, max(0, remaining)))
  end

  defp backoff_ms(attempt, base, cap), do: backoff_ms(attempt, base, cap, base)

  defp backoff_ms(0, _base, _cap, acc), do: acc
  defp backoff_ms(_attempt, _base, cap, acc) when acc >= cap, do: cap

  defp backoff_ms(attempt, base, cap, acc),
    do: backoff_ms(attempt - 1, base, cap, min(acc * 2, cap))
end
