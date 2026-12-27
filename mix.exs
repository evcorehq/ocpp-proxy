defmodule OcppProxy.MixProject do
  use Mix.Project

  def project do
    [
      app: :ocpp_proxy,
      version: "0.1.0-dev",
      elixir: "~> 1.20",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps(),
      dialyzer: [
        ignore_warnings: ".dialyzer_ignore.exs",
        list_unused_filters: true,
        plt_local_path: "_build/plts",
        plt_core_path: "_build/plts",
        plt_add_apps: [:ex_unit, :mix],
        flags: [:error_handling, :extra_return, :missing_return]
      ],
      test_coverage: [
        summary: [threshold: 70],
        ignore_modules: [~r/^OcppProxy\.Test\./]
      ]
    ]
  end

  def application do
    [
      extra_applications: [:logger],
      mod: {OcppProxy.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  defp deps do
    [
      {:bandit, "~> 1.16"},
      {:ecto_sql, "~> 3.15"},
      {:mint_web_socket, "~> 1.0"},
      {:plug, "~> 1.21"},
      {:postgrex, "~> 0.23"},
      {:telemetry, "~> 1.4"},
      {:telemetry_metrics, "~> 1.2"},
      {:telemetry_metrics_prometheus_core, "~> 1.2"},
      {:websock_adapter, "~> 0.7"},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:stream_data, "~> 1.4", only: :test},
      {:testcontainers, "~> 2.5", only: :test}
    ]
  end
end
