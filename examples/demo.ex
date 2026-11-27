defmodule AvmWifiSetup.Demo do
  @moduledoc """
  Demo entrypoint used when flashing this library to an ESP32.

  `mix.exs` points the AtomVM start module at this module, and
  `elixirc_paths/1` only includes `examples/` for `:dev` and `:test` builds, so
  this module is not shipped to consumers of the library.
  """

  @doc """
  Starts WiFi provisioning and blocks until connected.
  """
  def start() do
    # this start function will block until wifi is configured + connected
    # can launch http servers or other network services right after.
    {:ok, {ip, _, _}} = AvmWifiSetup.start()

    :io.format("Wifi Connected with Ip: ~p!~nDo Stuff Here...~n", [ip])

    :ok
  end
end
