defmodule OcppProxy.Session do
  @moduledoc """
  One connected station and its connections to the main CSMS and the other
  systems. `OcppProxy.Hub` holds the rules. The session holds the connections,
  the clock and the store.

  The session connects to the main CSMS first. After that one accepts, the
  socket of the station attaches itself and the session connects to the other
  systems. When the main CSMS cannot be reached, the session starts without it
  if the main CSMS accepted the station before.

  Without the takeover rules, a lost connection to the main CSMS ends the
  connection of the station (OCPP 2.0.1 Part 4 section 6.3).

  The socket gets these messages:

  - `{:to_station, text}`: a message to send;
  - `{:close_station, code, reason}`: the order to close.
  """

  use GenServer, restart: :temporary

  alias OCPPJ.Envelope

  alias OcppProxy.{
    CrashReport,
    Hub,
    Keeper,
    MessageLog,
    Metrics,
    Sessions,
    Store,
    TimeLimit,
    Upstream
  }

  require Logger

  @main "main"
  @first_retry 1_000
  @last_retry 10_000
  @check_interval 10_000
  # A station waits for these answers of the store.
  @store_timeout 2_000

  @type takeover :: %{
          check_interval: pos_integer(),
          answer_wait: pos_integer(),
          failures: pos_integer(),
          healthy_time: non_neg_integer(),
          cards: :remembered | :accept | :refuse,
          card_hours: pos_integer()
        }

  @type facts :: %{
          identity: String.t(),
          subprotocols: [String.t()],
          authorization: String.t() | nil,
          station: pid(),
          main: %{url: String.t(), ca_file: Path.t() | nil},
          systems: [OcppProxy.System.t()],
          takeover: takeover() | nil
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

  @doc "The state of the session, for the operator."
  @spec status(pid()) :: map() | nil
  def status(session) do
    GenServer.call(session, :status, 1_000)
  catch
    :exit, _reason -> nil
  end

  @spec start_link(facts()) :: GenServer.on_start()
  def start_link(facts), do: GenServer.start_link(__MODULE__, facts)

  @impl GenServer
  def init(facts) do
    Process.flag(:trap_exit, true)
    Process.monitor(facts.station)

    state = %{
      id: Ecto.UUID.generate(),
      identity: URI.decode(facts.identity),
      facts: facts,
      # The number of messages so far, which orders them in the log.
      sequence: 0,
      # The connections by system, and how often each one failed in a row.
      upstreams: %{},
      retries: %{},
      # The rules, from the moment that the station is accepted.
      hub: nil,
      subprotocol: nil,
      keeper: nil,
      # The answer to the station, and who waits for it.
      answer: nil,
      caller: nil,
      # The process that takes messages for the station. Until it is there,
      # the messages wait in the outbox, the newest one first.
      socket: nil,
      outbox: [],
      # The station must go: nothing else happens any more.
      closing?: false
    }

    {:ok, connect(@main, state)}
  end

  @impl GenServer
  def handle_call(:wait_until_open, from, %{answer: nil} = state) do
    {:noreply, %{state | caller: from}}
  end

  def handle_call(:wait_until_open, _from, state), do: reply(state)
  def handle_call(:status, _from, %{hub: nil} = state), do: {:reply, nil, state}

  def handle_call(:status, _from, state) do
    status =
      Map.merge(%{identity: state.identity, version: state.subprotocol}, Hub.status(state.hub))

    {:reply, status, state}
  end

  @impl GenServer
  def handle_cast({:attach, socket}, state) do
    state.outbox |> Enum.reverse() |> Enum.each(&send(socket, &1))
    continue(%{state | socket: socket, outbox: []})
  end

  def handle_cast(_message, %{closing?: true} = state), do: {:noreply, state}

  def handle_cast({:from_station, text}, state) do
    envelope = Envelope.parse(text)
    Metrics.message("station", envelope)
    continue(hub(state, &Hub.from_station(&1, text, envelope, &2)))
  end

  @impl GenServer
  def handle_info(
        {:DOWN, _ref, :process, station, _reason},
        %{facts: %{station: station}} = state
      ) do
    {:stop, :normal, close_upstreams(state)}
  end

  def handle_info(_message, %{closing?: true} = state), do: {:noreply, state}

  def handle_info({:upstream, upstream, event}, state) do
    case name_of(upstream, state) do
      nil ->
        {:noreply, state}

      name ->
        if elem(event, 0) != :text, do: Metrics.csms_connection(name, elem(event, 0))
        handle_upstream(name, event, state)
    end
  end

  def handle_info({:replaced, _rank}, state) do
    continue(close_station(1000, "replaced by a newer connection", state))
  end

  def handle_info(:check, state) do
    schedule_check(state)
    state = if Hub.known?(state.hub), do: state, else: load_again(state)
    continue(if state.closing?, do: state, else: hub(state, &Hub.check/2))
  end

  def handle_info({:connect, name}, state), do: {:noreply, connect(name, state)}

  def handle_info({:EXIT, _pid, :normal}, state), do: {:noreply, state}

  def handle_info({:EXIT, pid, reason}, state) do
    case name_of(pid, state) do
      nil -> {:stop, reason, state}
      name -> handle_upstream(name, {:closed, 1006, reason}, state)
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  # The login of the station must not get into a crash report.
  @impl GenServer
  def format_status(status), do: CrashReport.hide(status)

  # After the order to close, a socket can wait a minute for a station that is
  # not there any more. The session does not wait with it: its connections would
  # compete with those of the next session.
  defp continue(%{closing?: true, socket: socket} = state) when socket != nil,
    do: {:stop, :normal, state}

  defp continue(state), do: {:noreply, state}

  ## The connections

  defp connect(name, state) do
    {:ok, upstream} = Upstream.start_link([owner: self()] ++ address(name, state))
    put_in(state.upstreams[name], upstream)
  end

  defp address(@main, %{facts: facts} = state) do
    [
      url: facts.main.url,
      ca_file: facts.main.ca_file,
      identity: facts.identity,
      # After the first time the version is fixed.
      subprotocols: if(state.subprotocol, do: [state.subprotocol], else: facts.subprotocols),
      authorization: facts.authorization
    ] ++ ping_interval(facts)
  end

  defp address(name, %{facts: facts} = state) do
    system = Enum.find(facts.systems, &(&1.name == name))

    [
      url: system.url,
      ca_file: system.ca_file,
      identity: facts.identity,
      subprotocols: [state.subprotocol],
      # The password of the station is only for the main CSMS.
      authorization: login(state.identity, system.password)
    ] ++ ping_interval(facts)
  end

  defp login(_identity, nil), do: nil
  defp login(identity, password), do: "Basic " <> Base.encode64("#{identity}:#{password}")

  defp ping_interval(%{takeover: nil}), do: []
  defp ping_interval(%{takeover: takeover}), do: [ping_interval: takeover.check_interval]

  defp name_of(upstream, state) do
    Enum.find_value(state.upstreams, fn {name, pid} -> if pid == upstream, do: name end)
  end

  # The first answer of the main CSMS decides about the station.
  defp handle_upstream(@main, event, %{answer: nil} = state) do
    case event do
      {:open, subprotocol} ->
        accept(subprotocol, true, state)

      {:refused, status} when status < 500 ->
        answer(event, state)

      _no_answer ->
        start_without_main(event, forget(@main, state))
    end
  end

  defp handle_upstream(name, {:text, text}, state) do
    envelope = Envelope.parse(text)
    Metrics.message(name, envelope)
    continue(hub(state, &Hub.from_system(&1, name, text, envelope, &2)))
  end

  defp handle_upstream(name, {:open, _subprotocol}, state) do
    state = %{state | retries: Map.delete(state.retries, name)}
    continue(hub(state, &Hub.opened(&1, name, &2)))
  end

  defp handle_upstream(@main, {:closed, code, reason}, %{facts: %{takeover: nil}} = state) do
    reason = if is_binary(reason), do: reason, else: ""
    continue(close_station(code, reason, state))
  end

  # The main CSMS does not know the station any more. That is an answer, not an
  # outage.
  defp handle_upstream(@main, {:refused, status}, state) when status < 500 do
    continue(close_station(1008, "refused by the CSMS", state))
  end

  defp handle_upstream(name, _failure, state) do
    state = retry(name, forget(name, state))
    continue(hub(state, &Hub.closed(&1, name, &2)))
  end

  defp forget(name, state), do: %{state | upstreams: Map.delete(state.upstreams, name)}

  defp retry(name, state) do
    failures = Map.get(state.retries, name, 0)
    last = if state.facts.takeover, do: state.facts.takeover.check_interval, else: @last_retry
    time = min(@first_retry * Integer.pow(2, min(failures, 10)), last)
    Process.send_after(self(), {:connect, name}, time)
    put_in(state.retries[name], failures + 1)
  end

  ## The start

  defp accept(subprotocol, main_open?, state) do
    facts = state.facts
    stateful? = facts.takeover != nil or facts.systems != []
    known = if stateful?, do: load(state.identity), else: {:ok, %{}}

    # Without the main CSMS the station needs a proxy that knows its charges.
    if known == :unknown and not main_open?,
      do: answer({:unreachable, :store}, state),
      else: accept(subprotocol, main_open?, known, stateful?, state)
  end

  defp accept(subprotocol, main_open?, loaded, stateful?, state) do
    _rank = Sessions.take_over(state.identity)
    facts = state.facts
    known = if loaded == :unknown, do: %{}, else: elem(loaded, 1)

    hub =
      Hub.new(
        [
          subprotocol: subprotocol,
          systems: facts.systems,
          takeover: hub_rules(facts.takeover),
          main_open?: main_open?,
          known?: loaded != :unknown,
          kept: Map.get(known, :kept, []),
          transactions: Map.get(known, :transactions, [])
        ],
        now()
      )

    state = %{state | hub: hub, subprotocol: subprotocol}
    state = if stateful?, do: %{state | keeper: start_keeper(state)}, else: state

    if facts.takeover != nil and main_open? and subprotocol != nil do
      Keeper.save(state.keeper, {:station, subprotocol, facts.authorization})
    end

    state =
      hub
      |> Hub.status()
      |> Map.fetch!(:systems)
      |> Enum.map(& &1.name)
      |> List.delete(@main)
      |> Enum.reduce(state, &connect/2)

    schedule_check(state)
    # Kept messages from before go out now.
    state = if main_open? and stateful?, do: hub(state, &Hub.opened(&1, @main, &2)), else: state
    answer({:open, subprotocol}, state)
  end

  defp start_keeper(state) do
    {:ok, keeper} = Keeper.start_link(state.identity)
    keeper
  end

  # The relay works without a database, so a missing one only leaves a trace.
  defp load(identity) do
    case TimeLimit.run(fn -> Store.load(identity) end, @store_timeout) do
      {:ok, known} ->
        {:ok, known}

      {:error, problem} ->
        Logger.warning("could not load what the store knows about #{identity}: #{text(problem)}")
        :unknown
    end
  end

  defp load_again(state) do
    case load(state.identity) do
      {:ok, known} -> hub(state, fn hub, _now -> Hub.restore(hub, known) end)
      :unknown -> state
    end
  end

  defp text(problem) when is_exception(problem), do: Exception.message(problem)
  defp text(problem), do: inspect(problem)

  defp hub_rules(nil), do: nil

  defp hub_rules(takeover) do
    takeover
    |> Map.take([:answer_wait, :failures, :healthy_time])
    |> Map.put(:accept_card?, &accept_card?(&1, takeover))
  end

  defp accept_card?(_card, %{cards: :accept}), do: true
  defp accept_card?(_card, %{cards: :refuse}), do: false

  defp accept_card?(card, %{card_hours: hours}) do
    TimeLimit.run(fn -> Store.card_accepted?(card, hours) end, @store_timeout) == {:ok, true}
  end

  defp start_without_main(failure, %{facts: %{takeover: nil}} = state), do: answer(failure, state)

  defp start_without_main(failure, %{facts: facts} = state) do
    admit = fn ->
      Store.admit_station(state.identity, facts.subprotocols, facts.authorization)
    end

    case TimeLimit.run(admit, @store_timeout) do
      {:ok, {:ok, subprotocol}} ->
        Logger.warning("#{state.identity} connects while the main CSMS is not available")
        accept(subprotocol, false, retry(@main, state))

      {:ok, :refused} ->
        answer({:refused, 401}, state)

      _unknown ->
        answer(failure, state)
    end
  end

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

  # A session without an accepted station has nothing more to do.
  defp reply(%{answer: {:open, _subprotocol} = answer} = state), do: {:reply, answer, state}

  defp reply(%{answer: {:closed, _code, reason}} = state),
    do: {:stop, :normal, {:unreachable, reason}, state}

  defp reply(%{answer: answer} = state), do: {:stop, :normal, answer, state}

  ## The rules

  defp hub(state, event) do
    {effects, hub} = event.(state.hub, now())
    run(effects, %{state | hub: hub})
  end

  defp run([], state), do: state

  defp run([effect | rest], state) do
    case effect(effect, state) do
      {:halt, state} -> state
      state -> run(rest, state)
    end
  end

  defp effect({:to_station, from, text}, state) do
    record(from, "station", text, to_station({:to_station, text}, state))
  end

  defp effect({:to_system, name, from, text}, state) do
    Upstream.send_text(state.upstreams[name], text)
    record(from, name, text, state)
  end

  defp effect({:kept_back, from, text}, state), do: record(from, "proxy", text, state)

  # A message that the proxy cannot store stays with the station. The station
  # sends it again on its next connection.
  defp effect({:keep, item}, state) do
    case Keeper.keep(state.keeper, item) do
      :ok ->
        state

      :error ->
        Logger.error("#{state.identity}: no main CSMS and no database, so the station must wait")
        {:halt, close_station(1011, "the CSMS is not available", state)}
    end
  end

  defp effect({:close_station, code, reason}, state) do
    {:halt, close_station(code, reason, state)}
  end

  defp effect({:save, change}, state) do
    Keeper.save(state.keeper, change)
    state
  end

  defp effect({:answered, name, action, time}, state) do
    Metrics.answered(name, action, time)
    state
  end

  defp effect({:control, name}, state) do
    Metrics.control(name)
    Logger.warning("#{state.identity}: #{name} is in control")

    if name == @main or Store.ready?(),
      do: state,
      else: {:halt, close_station(1011, "the CSMS is not available", state)}
  end

  defp schedule_check(%{facts: %{takeover: takeover}}) do
    interval = if takeover, do: takeover.check_interval, else: @check_interval
    Process.send_after(self(), :check, interval)
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp record(sender, receiver, text, state) do
    sequence = state.sequence + 1

    MessageLog.record(%{
      session_id: state.id,
      sequence: sequence,
      station_identity: state.identity,
      sender: sender,
      receiver: receiver,
      subprotocol: state.subprotocol,
      frame: text,
      recorded_at: DateTime.utc_now()
    })

    %{state | sequence: sequence}
  end

  defp close_station(code, reason, state) do
    state = to_station({:close_station, code, reason}, close_upstreams(state))
    %{state | closing?: true}
  end

  defp close_upstreams(state) do
    for {_name, upstream} <- state.upstreams, do: Upstream.close(upstream, 1000, "")
    %{state | upstreams: %{}}
  end

  defp to_station(message, %{socket: nil} = state) do
    %{state | outbox: [message | state.outbox]}
  end

  defp to_station(message, state) do
    send(state.socket, message)
    state
  end
end
