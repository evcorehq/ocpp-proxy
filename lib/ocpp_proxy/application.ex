defmodule OcppProxy.Application do
  @moduledoc false

  use Application

  require Logger

  alias OcppProxy.{Admin, Listener, MessageLog, Metrics, Repo, Sessions, Settings}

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

    Supervisor.start_link(children, strategy: :rest_for_one, name: OcppProxy.Supervisor)
  end

  # The listener for the stations comes last, so a station connects only when all the rest runs.
  defp children(%Settings{} = settings) do
    Logger.info("stations connect to #{format(settings.listen_address)}")

    [
      Metrics,
      {Repo, Settings.database_options(settings)},
      {MessageLog, retention_days: settings.log_retention_days, card_hours: settings.card_hours},
      Sessions,
      {Admin, address: settings.admin_address},
      {Listener,
       address: settings.listen_address,
       tls: tls(settings),
       systems: settings.systems,
       takeover: Settings.takeover_rules(settings),
       main: %{url: settings.main_url, ca_file: settings.main_ca_file}}
    ]
  end

  defp tls(%Settings{tls_cert_file: nil}), do: nil

  defp tls(%Settings{tls_cert_file: cert_file, tls_key_file: key_file}) do
    %{cert_file: cert_file, key_file: key_file}
  end

  defp format({:any, port}), do: ":#{port}"
  defp format({ip, port}), do: "#{:inet.ntoa(ip)}:#{port}"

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
