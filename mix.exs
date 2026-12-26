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
        plt_local_path: "_build/plts",
        plt_core_path: "_build/plts",
        plt_add_apps: [:ex_unit, :mix],
        flags: [:error_handling, :unmatched_returns, :extra_return, :missing_return]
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
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:stream_data, "~> 1.4", only: :test}
    ]
  end
end
