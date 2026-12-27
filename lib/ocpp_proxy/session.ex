defmodule OcppProxy.Session do
  @moduledoc """
  One connected station and its connection to the main CSMS.

  The session connects to the CSMS first. After the CSMS accepts, the socket of
  the station attaches itself, and from then on messages pass unchanged in both
  directions. When one side closes, the session closes the other side (OCPP
  2.0.1 Part 4 section 6.3).

  The socket gets these messages:

  - `{:to_station, text}`: a message to send;
  - `{:close_station, code, reason}`: the order to close.
  """

  use GenServer, restart: :temporary

  alias OCPPJ.Envelope
  alias OcppProxy.{MessageLog, Metrics, Sessions, Upstream}

  @type facts :: %{
          identity: String.t(),
          subprotocols: [String.t()],
          authorization: String.t() | nil,
          station: pid(),
          main: %{url: String.t(), ca_file: Path.t() | nil}
        }

  @doc """
  Starts a session and waits for the answer of the CSMS. `facts.station` is the
  process of the station's connection: the session ends with it.
  """
  @spec start(facts()) ::
          {:ok, pid(), subprotocol :: String.t() | nil}
          | {:refused, http_status :: pos_integer()}
          | {:unreachable, term()}
  def start(facts) do
    {:ok, session} = Sessions.start_session({__MODULE__, facts})

    # The connection to the CSMS has its own time limit.
    case GenServer.call(session, :wait_until_open, :infinity) do
      {:open, subprotocol} -> {:ok, session, subprotocol}
      other -> other
    end
  catch
    :exit, reason -> {:unreachable, reason}
  end

  @doc "Tells the session which process takes the messages for the station."
  @spec attach(pid(), pid()) :: :ok
  def attach(session, socket), do: GenServer.cast(session, {:attach, socket})

  @doc "Hands over a message from the station."
  @spec from_station(pid(), binary()) :: :ok
  def from_station(session, text), do: GenServer.cast(session, {:from_station, text})

  @spec start_link(facts()) :: GenServer.on_start()
  def start_link(facts), do: GenServer.start_link(__MODULE__, facts)

  @impl GenServer
  def init(facts) do
    Process.flag(:trap_exit, true)
    Process.monitor(facts.station)

    {:ok, upstream} =
      Upstream.start_link(
        owner: self(),
        url: facts.main.url,
        ca_file: facts.main.ca_file,
        identity: facts.identity,
        subprotocols: facts.subprotocols,
        authorization: facts.authorization
      )

    {:ok,
     %{
       id: Ecto.UUID.generate(),
       identity: URI.decode(facts.identity),
       # The number of messages so far, which orders them in the log.
       sequence: 0,
       station: facts.station,
       upstream: upstream,
       # The answer of the CSMS, and who waits for it.
       answer: nil,
       caller: nil,
       # The process that takes messages for the station. Until it is there,
       # the messages wait in the outbox, the newest one first.
       socket: nil,
       outbox: []
     }}
  end

  @impl GenServer
  def handle_call(:wait_until_open, from, %{answer: nil} = state) do
    {:noreply, %{state | caller: from}}
  end

  def handle_call(:wait_until_open, _from, state), do: reply(state)

  @impl GenServer
  def handle_cast({:attach, socket}, state) do
    state.outbox |> Enum.reverse() |> Enum.each(&send(socket, &1))
    {:noreply, %{state | socket: socket, outbox: []}}
  end

  def handle_cast({:from_station, text}, state) do
    Upstream.send_text(state.upstream, text)
    {:noreply, record("station", "main", text, state)}
  end

  @impl GenServer
  def handle_info({:upstream, upstream, event}, %{upstream: upstream} = state) do
    if elem(event, 0) != :text, do: Metrics.csms_connection("main", elem(event, 0))
    handle_upstream(event, state)
  end

  def handle_info({:replaced, _rank}, state) do
    {:noreply, to_station({:close_station, 1000, "replaced by a newer connection"}, state)}
  end

  def handle_info({:DOWN, _ref, :process, station, _reason}, %{station: station} = state) do
    Upstream.close(state.upstream, 1000, "")
    {:stop, :normal, state}
  end

  def handle_info({:EXIT, upstream, :normal}, %{upstream: upstream} = state) do
    {:noreply, state}
  end

  def handle_info({:EXIT, upstream, reason}, %{upstream: upstream} = state) do
    handle_upstream({:closed, 1006, reason}, state)
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp handle_upstream({:open, _subprotocol} = answer, state) do
    _rank = Sessions.take_over(state.identity)
    answer(answer, state)
  end

  defp handle_upstream({:text, text}, state) do
    state = to_station({:to_station, text}, state)
    {:noreply, record("main", "station", text, state)}
  end

  defp handle_upstream({:closed, code, reason}, %{answer: {:open, _subprotocol}} = state) do
    reason = if is_binary(reason), do: reason, else: ""
    {:noreply, to_station({:close_station, code, reason}, state)}
  end

  defp handle_upstream({:closed, _code, reason}, state) do
    answer({:unreachable, reason}, state)
  end

  defp handle_upstream(refusal, state), do: answer(refusal, state)

  defp answer(answer, %{caller: nil} = state), do: {:noreply, %{state | answer: answer}}

  defp answer(answer, state) do
    case reply(%{state | answer: answer}) do
      {:reply, answer, state} ->
        GenServer.reply(state.caller, answer)
        {:noreply, state}

      {:stop, reason, answer, state} ->
        GenServer.reply(state.caller, answer)
        {:stop, reason, state}
    end
  end

  # A session that the CSMS did not accept has nothing more to do.
  defp reply(%{answer: {:open, _subprotocol} = answer} = state), do: {:reply, answer, state}
  defp reply(%{answer: answer} = state), do: {:stop, :normal, answer, state}

  defp record(sender, receiver, text, state) do
    Metrics.message(sender, Envelope.parse(text))
    sequence = state.sequence + 1
    {:open, subprotocol} = state.answer

    MessageLog.record(%{
      session_id: state.id,
      sequence: sequence,
      station_identity: state.identity,
      sender: sender,
      receiver: receiver,
      subprotocol: subprotocol,
      frame: text,
      recorded_at: DateTime.utc_now()
    })

    %{state | sequence: sequence}
  end

  defp to_station(message, %{socket: nil} = state) do
    %{state | outbox: [message | state.outbox]}
  end

  defp to_station(message, state) do
    send(state.socket, message)
    state
  end
end
