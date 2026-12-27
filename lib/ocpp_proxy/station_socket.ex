defmodule OcppProxy.StationSocket do
  @moduledoc "The WebSocket frames of one station. It hands each message to the session."

  @behaviour WebSock

  alias OcppProxy.{CloseCode, Session}

  # So many messages wait only when the station sends much faster than OCPP
  # allows: one request at a time.
  @max_waiting 1_000

  # A station without any sign of life after two pings is lost.
  @missed_pings 2

  @impl WebSock
  def init(state) do
    Process.monitor(state.session)
    Session.attach(state.session, self())
    schedule_ping(state)
    {:ok, Map.put(state, :unanswered_pings, 0)}
  end

  @impl WebSock
  def handle_in({text, opcode: :text}, state) when byte_size(text) <= state.max_message_size do
    Session.from_station(state.session, text)

    if waiting(state.session) > @max_waiting,
      do: {:stop, :normal, {1008, "too many messages"}, state},
      else: {:ok, %{state | unanswered_pings: 0}}
  end

  def handle_in({_text, opcode: :text}, state) do
    {:stop, :normal, {1009, "message too big"}, state}
  end

  # OCPP-J uses text frames only.
  def handle_in({_data, opcode: :binary}, state) do
    {:stop, :normal, {1003, "text frames only"}, state}
  end

  @impl WebSock
  def handle_control(_frame, state), do: {:ok, %{state | unanswered_pings: 0}}

  @impl WebSock
  def handle_info({:to_station, text}, state), do: {:push, {:text, text}, state}

  def handle_info({:close_station, code, reason}, state) do
    {:stop, :normal, {CloseCode.sendable(code), reason}, state}
  end

  def handle_info(:ping, %{unanswered_pings: @missed_pings} = state) do
    {:stop, :normal, {1001, "no answer to pings"}, state}
  end

  def handle_info(:ping, state) do
    schedule_ping(state)
    {:push, {:ping, ""}, %{state | unanswered_pings: state.unanswered_pings + 1}}
  end

  def handle_info({:DOWN, _ref, :process, session, _reason}, %{session: session} = state) do
    {:stop, :normal, {1011, "internal error"}, state}
  end

  def handle_info(_message, state), do: {:ok, state}

  defp waiting(session) do
    case Process.info(session, :message_queue_len) do
      {:message_queue_len, length} -> length
      nil -> 0
    end
  end

  defp schedule_ping(state), do: Process.send_after(self(), :ping, state.ping_interval)
end
