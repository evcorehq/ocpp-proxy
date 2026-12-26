defmodule OcppProxy.Application do
  @moduledoc false

  use Application

  alias OcppProxy.Settings

  # The exit code for a wrong command line or a wrong setting.
  @exit_usage 2

  @impl Application
  def start(_type, _args) do
    children =
      if Application.fetch_env!(:ocpp_proxy, :start_services) do
        children(settings!())
      else
        []
      end

    Supervisor.start_link(children, strategy: :one_for_one, name: OcppProxy.Supervisor)
  end

  defp children(%Settings{}), do: []

  defp settings! do
    case Settings.load(System.get_env()) do
      {:ok, settings} ->
        Logger.configure(level: settings.log_level)
        settings

      {:error, errors} ->
        IO.puts(:stderr, ["ocpp-proxy cannot start:\n", Enum.map(errors, &"- #{&1}\n")])
        System.halt(@exit_usage)
    end
  end
end
