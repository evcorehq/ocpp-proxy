defmodule OcppProxy.Metrics do
  @moduledoc """
  The metrics of the proxy, in the Prometheus format.

  No label holds the identity of a station: thousands of label values slow
  Prometheus down, and the message log answers questions about one station.
  """

  use Supervisor

  import Telemetry.Metrics

  alias OCPPJ.{Actions, Envelope}
  alias OcppProxy.{MessageLog, Sessions}
  alias TelemetryMetricsPrometheus.Core

  @prefix :ocpp_proxy

  # The library keeps every measurement until somebody asks for the metrics.
  @collect_time :timer.minutes(1)

  @doc "Starts the metrics. `:collect_time` is the time between two collections."
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__.Supervisor)

  @impl Supervisor
  def init(opts) do
    collect_time = Keyword.get(opts, :collect_time, @collect_time)

    children = [
      {Core, metrics: metrics(), name: __MODULE__},
      {Task, fn -> collect(collect_time) end}
    ]

    Supervisor.init(children, strategy: :one_for_all)
  end

  # Without this, the memory grows as long as no Prometheus asks.
  @spec collect(pos_integer()) :: no_return()
  defp collect(time) do
    Process.sleep(time)
    _text = scrape()
    collect(time)
  end

  @doc "The metrics as text, for Prometheus."
  @spec scrape() :: String.t()
  def scrape do
    log = MessageLog.stats()

    :telemetry.execute(
      [@prefix, :state],
      %{stations: Sessions.count(), log_waiting: log.waiting, log_dropped: log.dropped},
      %{}
    )

    Core.scrape(__MODULE__)
  end

  @doc "Counts a message. `envelope` is the result of `OCPPJ.Envelope.parse/1`."
  @spec message(String.t(), {:ok, Envelope.t()} | {:error, atom()}) :: :ok
  def message(sender, envelope) do
    {type, action} =
      case envelope do
        {:ok, %Envelope{type: type, action: action}} -> {type, action_label(action)}
        {:error, _reason} -> {:invalid, ""}
      end

    :telemetry.execute([@prefix, :messages], %{count: 1}, %{
      sender: sender,
      type: type,
      action: action
    })
  end

  @doc "Counts what happens to a connection to a CSMS."
  @spec csms_connection(String.t(), :open | :refused | :unreachable | :closed) :: :ok
  def csms_connection(csms, event) do
    :telemetry.execute([@prefix, :csms_connections], %{count: 1}, %{csms: csms, event: event})
  end

  @doc "Measures how long a system took to answer a station, in milliseconds."
  @spec answered(String.t(), String.t(), non_neg_integer()) :: :ok
  def answered(csms, action, time) do
    :telemetry.execute([@prefix, :answers], %{seconds: time / 1_000}, %{
      csms: csms,
      action: action_label(action)
    })
  end

  @doc "Counts that a system, or the proxy itself, took control of a station."
  @spec control(String.t()) :: :ok
  def control(name) do
    :telemetry.execute([@prefix, :control], %{count: 1}, %{to: name})
  end

  defp metrics do
    [
      last_value("ocpp_proxy.stations",
        event_name: [@prefix, :state],
        measurement: :stations,
        description: "Stations connected now"
      ),
      last_value("ocpp_proxy.log.waiting",
        event_name: [@prefix, :state],
        measurement: :log_waiting,
        description: "Messages that wait for the database"
      ),
      last_value("ocpp_proxy.log.dropped",
        event_name: [@prefix, :state],
        measurement: :log_dropped,
        description: "Messages that the log lost since the start"
      ),
      counter("ocpp_proxy.messages.total",
        event_name: [@prefix, :messages],
        tags: [:sender, :type, :action],
        description: "Messages by sender, type and action"
      ),
      counter("ocpp_proxy.csms_connections.total",
        event_name: [@prefix, :csms_connections],
        tags: [:csms, :event],
        description: "Connections to a CSMS that opened, closed or failed"
      ),
      distribution("ocpp_proxy.answer.seconds",
        event_name: [@prefix, :answers],
        measurement: :seconds,
        tags: [:csms, :action],
        reporter_options: [buckets: [0.01, 0.05, 0.1, 0.5, 1, 5, 10, 30]],
        description: "The time a CSMS takes to answer a station"
      ),
      counter("ocpp_proxy.control_changes.total",
        event_name: [@prefix, :control],
        tags: [:to],
        description: "How often a system took control of a station"
      )
    ]
  end

  # A station can send any text as the action. Only the names of the
  # specification become a label.
  defp action_label(nil), do: ""
  defp action_label(action), do: if(Actions.known?(action), do: action, else: "other")
end
