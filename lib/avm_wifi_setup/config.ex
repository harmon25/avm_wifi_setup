defmodule AvmWifiSetup.Config do
  @moduledoc """
  Persisted WiFi station credentials backed by ESP-IDF NVS.

  Credentials are stored in the NVS namespace `:avm_wifi_setup` (14 bytes, which
  keeps us under the ESP-IDF limit of 15 characters for namespace names).

  Every function accepts an options keyword list. The only option currently
  understood is `:esp_mod`, which allows host-side unit tests to inject a mock
  implementation of the `:esp` module (defaults to `:esp`).

  Open networks are represented by an empty `:psk` (`""`). Callers should treat
  a blank `:ssid` as "not configured".
  """

  @namespace :avm_wifi_setup
  @default_esp_mod :esp

  @compile {:no_warn_undefined, [:esp]}

  @type credentials :: [ssid: binary(), psk: binary()]

  @doc """
  Erases all persisted credentials from the NVS namespace.

  Returns whatever `:esp.nvs_erase_all/1` returns (`:ok` on device).
  """
  @spec reset(keyword()) :: term()
  def reset(opts \\ []) do
    esp_mod(opts).nvs_erase_all(@namespace)
  end

  @doc """
  Reads the persisted credentials.

  Returns a keyword list `[ssid: ssid, psk: psk]`; missing values default to
  `""` (which covers both "never configured" and open networks).
  """
  @spec get(keyword()) :: credentials()
  def get(opts \\ []) do
    esp = esp_mod(opts)

    [
      ssid: esp.nvs_get_binary(@namespace, :ssid, ""),
      psk: esp.nvs_get_binary(@namespace, :psk, "")
    ]
  end

  @doc """
  Persists credentials to NVS.

  A `nil` PSK is coerced to `""` so open networks can be stored without a
  password. Returns `{:ok, credentials}` on success.
  """
  @spec put(binary(), binary() | nil, keyword()) :: {:ok, credentials()} | {:error, term()}
  def put(ssid, psk, opts \\ []) do
    esp = esp_mod(opts)
    psk = normalize_psk(psk)

    with :ok <- esp.nvs_put_binary(@namespace, :ssid, ssid),
         :ok <- esp.nvs_put_binary(@namespace, :psk, psk) do
      {:ok, [ssid: ssid, psk: psk]}
    end
  end

  @doc """
  Returns `true` when an SSID has been persisted.

  A blank SSID means the device has not been provisioned yet; an empty PSK is
  still considered configured (open network).
  """
  @spec configured?(keyword()) :: boolean()
  def configured?(opts \\ []) do
    get(opts)[:ssid] != ""
  end

  @doc false
  def namespace, do: @namespace

  @doc false
  def esp_mod(opts), do: Keyword.get(opts, :esp_mod, @default_esp_mod)

  defp normalize_psk(nil), do: ""
  defp normalize_psk(psk) when is_binary(psk), do: psk
end
