defmodule AvmWifiSetup.MixProject do
  use Mix.Project

  def project do
    [
      app: :avm_wifi_setup,
      version: "0.1.0",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      description: description(),
      package: package(),
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps(),
      atomvm: [
        start: AvmWifiSetup.Demo,
        flash_offset: 0x250000
      ]
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger]
    ]
  end

  # Only compile the demo entrypoint for local dev/test builds. Consumers that
  # pull this library in as a Hex/git dependency build with MIX_ENV=prod and
  # therefore only get `lib/`.
  defp elixirc_paths(:dev), do: ["lib", "examples"]
  defp elixirc_paths(:test), do: ["lib", "examples"]
  defp elixirc_paths(_), do: ["lib"]

  defp description do
    "WiFi provisioning for AtomVM/ESP32: collects and persists station " <>
      "credentials through a captive-portal AP."
  end

  defp package do
    [
      files: ~w(lib .formatter.exs mix.exs README.md)
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:exatomvm, github: "AtomVM/ExAtomVM", runtime: false, only: :dev},
      {:atomvm_httpd, github: "harmon25/atomvm_httpd", branch: "main"}
    ]
  end
end
