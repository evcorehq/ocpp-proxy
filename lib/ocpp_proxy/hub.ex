defmodule OcppProxy.Hub do
  @moduledoc """
  The rules between one station and its systems: who gets a message, who may
  send a command, who is in control, and which id belongs to whom.

  The hub does no input or output. Each function takes the hub, an event and
  the time in milliseconds, and returns a list of effects and the new hub. The
  caller runs the effects in their order:

  - `{:to_station, from, text}`: send a message to the station;
  - `{:to_system, name, from, text}`: send a message to a system;
  - `{:kept_back, from, text}`: a message that goes no further, for the log;
  - `{:keep, item}`: store a message for the main CSMS. When this fails, close
    the connection of the station and run none of the effects after it, so the
    station keeps the message itself;
  - `{:save, change}`: store a change, now or later;
  - `{:close_station, code, reason}`: close the connection of the station and
    run none of the effects after it;
  - `{:answered, name, action, milliseconds}`: a system answered the station;
  - `{:control, name}`: another system is in control now.

  A system has one open request at a time, and so has the station (OCPP-J 1.6
  section 4.1.1). The rest waits in queues.
  """

  alias OCPPJ.Envelope
  alias OcppProxy.{Actions, OwnAnswer}

  @main "main"
  @proxy "proxy"

  # How many copies wait for a system that is slow or away. The oldest goes first.
  @max_queue 1_000
  # A command that waits longer is stale: its sender gave up.
  @command_time 30_000
  # An answer that takes longer does not come any more.
  @answer_time 30_000
  # How often the main CSMS may refuse a kept message.
  @max_attempts 3
  @max_late_commands 20
  # How many transactions the hub remembers for their ids.
  @max_transactions 100
  @default_interval 300

  # The ids that the proxy gives transactions in OCPP 1.6. They start high, far
  # from the ids that a CSMS counts up.
  @first_own_id 1_000_000_000
  @last_own_id 2_147_483_647

  @type name :: String.t()
  @type envelope :: {:ok, Envelope.t()} | {:error, atom()}
  @type item :: %{
          id: String.t(),
          action: String.t(),
          payload: map(),
          text: binary(),
          key: String.t() | nil,
          attempts: non_neg_integer()
        }
  @type transaction :: %{
          key: String.t(),
          start_ids: [String.t()],
          station_id: integer() | nil,
          ids: %{optional(name()) => integer()},
          # The payload of the start, which tells a repeated start from a new one.
          payload: map() | nil
        }
  @type takeover :: %{
          answer_wait: pos_integer(),
          failures: pos_integer(),
          healthy_time: non_neg_integer(),
          accept_card?: (String.t() | nil -> boolean())
        }
  @type effect ::
          {:to_station, name(), binary()}
          | {:to_system, name(), name(), binary()}
          | {:kept_back, name(), binary()}
          | {:keep, item()}
          | {:save, tuple()}
          | {:close_station, 1000..4999, String.t()}
          | {:answered, name(), String.t(), non_neg_integer()}
          | {:control, name()}

  @opaque t :: %__MODULE__{}

  defstruct family: nil,
            # The names in the order of takeover, the main CSMS first.
            names: [],
            systems: %{},
            control: @main,
            takeover: nil,
            # The request of the station that waits for its answer.
            station_call: nil,
            # What the standbys answered to a copy of that request.
            early_answers: %{},
            # Whether the hub has what the proxy stored before.
            known?: true,
            # The commands that the station works on, by the id that it knows.
            open_commands: %{},
            # Commands that the station did not answer in time, the newest first.
            # A late answer still finds its sender.
            late_commands: [],
            # The commands that wait for the station.
            commands: [],
            # The newest one first.
            transactions: [],
            # Which system asked for the report with this request id.
            requesters: %{},
            # What the station said last about its boot and its connectors
            # while the main CSMS was away.
            missed: %{},
            interval: @default_interval,
            effects: []

  @doc """
  A hub for a station that just connected.

  - `:subprotocol`: the version that the station speaks;
  - `:systems`: the other systems (`OcppProxy.System`);
  - `:takeover`: the rules of a takeover, or `nil` for none;
  - `:main_open?`: whether the main CSMS accepted the connection;
  - `:kept` and `:transactions`: what the proxy stored before;
  - `:known?`: `false` when the store did not answer. See `restore/2`.
  """
  @spec new(keyword(), integer()) :: t()
  def new(opts, now) do
    family = Actions.family(Keyword.fetch!(opts, :subprotocol))
    main = system(%{name: @main, commands: :all, takeover: false})
    # The proxy cannot read the ids and the answers of an unknown version.
    others = if family, do: Keyword.get(opts, :systems, []), else: []
    takeover = if family, do: Keyword.get(opts, :takeover)
    main_open? = Keyword.get(opts, :main_open?, true)
    kept = Keyword.get(opts, :kept, [])

    main = %{
      main
      | open?: main_open?,
        healthy_since: if(main_open?, do: now),
        failures: if(main_open? or takeover == nil, do: 0, else: takeover.failures),
        queue: kept
    }

    %__MODULE__{
      family: family,
      names: [@main | Enum.map(others, & &1.name)],
      systems: Map.new([main | Enum.map(others, &system/1)], &{&1.name, &1}),
      takeover: takeover,
      control: if(takeover == nil or (main_open? and kept == []), do: @main, else: @proxy),
      known?: Keyword.get(opts, :known?, true),
      transactions: Keyword.get(opts, :transactions, [])
    }
  end

  defp system(system) do
    %{
      name: system.name,
      commands: system.commands,
      takeover: system.takeover,
      open?: false,
      failures: 0,
      healthy_since: nil,
      # The request that waits for the answer of this system.
      pending: nil,
      # Since when the system owes an answer, also after the request changed.
      silent_since: nil,
      # The requests that wait for their turn, the oldest one first.
      queue: []
    }
  end

  @doc "Who is in control: the name of a system, or `proxy`."
  @spec control(t()) :: name()
  def control(hub), do: hub.control

  @doc "The state in words, for the operator."
  @spec status(t()) :: map()
  def status(hub) do
    %{
      control: hub.control,
      systems:
        for name <- hub.names do
          system = hub.systems[name]

          %{
            name: name,
            connected: system.open?,
            failures: system.failures,
            waiting: length(system.queue) + if(system.pending, do: 1, else: 0)
          }
        end
    }
  end

  @doc "Whether the hub has what the proxy stored before."
  @spec known?(t()) :: boolean()
  def known?(hub), do: hub.known?

  @doc """
  Takes what the store knows, when it did not answer at the start. Kept messages
  come before everything else, so with one of those the station must start again.
  """
  @spec restore(t(), %{transactions: [transaction()], kept: [item()]}) :: {[effect()], t()}
  def restore(hub, %{transactions: transactions, kept: kept}) do
    main = hub.systems[@main]
    here = Enum.map(List.wrap(main.pending) ++ main.queue, & &1.key)

    if Enum.all?(kept, &(&1.key in here)) do
      all = Enum.uniq_by(hub.transactions ++ transactions, & &1.key)
      done(%{hub | known?: true, transactions: Enum.take(all, @max_transactions)})
    else
      hub |> close_station() |> done()
    end
  end

  defp close_station(hub), do: effect(hub, {:close_station, 1011, "the CSMS is not available"})

  ## Events

  @doc "A system accepted the connection."
  @spec opened(t(), name(), integer()) :: {[effect()], t()}
  def opened(hub, name, now) do
    hub = update_system(hub, name, &%{&1 | open?: true, pending: nil, silent_since: nil})

    cond do
      name != @main -> hub |> ask_again(name) |> pump(name, now) |> done()
      hub.control == @main -> hub |> ask_main(now) |> pump(@main, now) |> done()
      true -> hub |> tell_missed() |> pump(@main, now) |> done()
    end
  end

  @doc "The connection of a system ended."
  @spec closed(t(), name(), integer()) :: {[effect()], t()}
  def closed(hub, name, now) do
    hub
    |> update_system(name, fn system ->
      %{retry_pending(system) | open?: false, healthy_since: nil, silent_since: nil}
    end)
    |> drop_commands_of(name)
    |> send_commands(now)
    |> done()
  end

  @doc "A message from the station."
  @spec from_station(t(), binary(), envelope(), integer()) :: {[effect()], t()}
  def from_station(hub, text, {:ok, %Envelope{type: :call} = call}, now) do
    item = item(call, text)

    case requester(hub, call) do
      nil -> hub |> station_call(item, now) |> done()
      name -> hub |> report(name, item, now) |> done()
    end
  end

  def from_station(hub, text, {:ok, %Envelope{type: type, id: id}}, now)
      when type in [:call_result, :call_error] do
    hub |> command_answer(id, text, now) |> done()
  end

  def from_station(hub, text, {:ok, %Envelope{type: :send}}, _now) do
    hub.names |> Enum.reduce(hub, &forward(&2, &1, text)) |> done()
  end

  # An error about an answer, or a text that is no OCPP message: only for the
  # system that talks to the station.
  def from_station(hub, text, _envelope, _now) do
    if hub.control == @proxy,
      do: hub |> effect({:kept_back, "station", text}) |> done(),
      else: hub |> forward(hub.control, text) |> done()
  end

  @doc "A message from a system."
  @spec from_system(t(), name(), binary(), envelope(), integer()) :: {[effect()], t()}
  def from_system(hub, name, text, {:ok, %Envelope{type: :call} = call}, now) do
    hub |> command(name, item(call, text), now) |> done()
  end

  def from_system(hub, name, text, {:ok, %Envelope{type: type} = answer}, now)
      when type in [:call_result, :call_error] do
    hub = update_system(hub, name, &%{&1 | silent_since: nil, failures: 0})

    hub =
      if name == @main and hub.control == @main and not kept?(hub.systems[@main].pending),
        do: main_answer(hub, text, answer, now),
        else: system_answer(hub, name, text, answer, now)

    # A late answer to an older request: the last one is still open.
    hub
    |> update_system(name, fn system ->
      %{system | silent_since: system.silent_since || (system.pending && system.pending.at)}
    end)
    |> done()
  end

  def from_system(hub, @main, text, _envelope, _now) do
    hub |> effect({:to_station, @main, text}) |> done()
  end

  def from_system(hub, name, text, _envelope, _now) do
    hub |> effect({:kept_back, name, text}) |> done()
  end

  @doc "The regular check: health, takeover, return of control and stale requests."
  @spec check(t(), integer()) :: {[effect()], t()}
  def check(hub, now) do
    hub
    |> drop_stale(now)
    |> each_system(&health(&1, &2, now))
    |> choose_control(now)
    |> probe(now)
    |> then(fn hub -> Enum.reduce(hub.names, hub, &pump(&2, &1, now)) end)
    |> send_commands(now)
    |> done()
  end

  ## Requests of the station

  defp station_call(hub, item, now) do
    # Without the store, nobody knows which transaction this id of the proxy
    # belongs to. The station keeps the message and sends it again.
    if not hub.known? and own_unknown_id?(hub, item),
      do: close_station(hub),
      else: take_station_call(hub, item, now)
  end

  defp own_unknown_id?(hub, item) do
    id = Actions.transaction_id(hub.family, item.action, item.payload)

    is_integer(id) and id >= @first_own_id and find_transaction(hub, & &1.station_id, id) == nil
  end

  defp take_station_call(hub, item, now) do
    hub = %{hub | station_call: Map.put(item, :at, now), early_answers: %{}}
    hub = note_start(hub, item)
    hub = if hub.control == @main, do: ask_main(hub, now), else: keep_for_main(hub, item, now)

    hub =
      hub.names
      |> List.delete(@main)
      |> Enum.filter(&(Actions.copied?(item.action) or &1 == hub.control))
      |> Enum.reduce(hub, fn name, hub -> hub |> enqueue(name, item) |> pump(name, now) end)

    if hub.control == @proxy, do: answer_station(hub), else: hub
  end

  # In the normal case a request goes to the main CSMS as it arrived, at once.
  # While the connection is away, or a kept message is on its way, the request
  # waits in `station_call`.
  defp ask_main(%{station_call: nil} = hub, _now), do: hub

  defp ask_main(hub, now) do
    main = hub.systems[@main]

    if main.open? and not kept?(main.pending) do
      item = hub.station_call

      # An id that the hub does not know belongs to a transaction from before.
      text =
        case text_for(hub, @main, item) do
          {:ok, text} -> text
          :unknown -> item.text
        end

      hub
      |> put_pending(@main, Map.put(item, :at, now))
      |> effect({:to_system, @main, "station", text})
    else
      hub
    end
  end

  # The standby in control must answer the open request of the station. It may
  # have its copy, or it lost its connection before it answered.
  defp ask_again(%{control: name, station_call: call} = hub, name) when call != nil do
    case hub.early_answers do
      %{^name => text} ->
        hub |> answer_from(name, text) |> close_station_call(call.id)

      _none ->
        if waiting?(hub.systems[name], call.id),
          do: hub,
          else: enqueue(hub, name, Map.delete(call, :at))
    end
  end

  defp ask_again(hub, _name), do: hub

  defp waiting?(system, id) do
    Enum.any?(List.wrap(system.pending) ++ system.queue, &(&1.id == id))
  end

  defp keep_for_main(hub, item, now) do
    main = hub.systems[@main]

    cond do
      Actions.keep?(hub.family, item.action, item.payload) ->
        # A station that got no answer sends the message again.
        if Enum.any?(main.queue, &same?(&1, item)) or same?(main.pending, item) or
             started?(hub, item) do
          hub
        else
          item = %{item | key: Ecto.UUID.generate()}
          hub |> effect({:keep, item}) |> enqueue(@main, item) |> pump(@main, now)
        end

      main.open? and Actions.copied?(item.action) ->
        hub |> enqueue(@main, item) |> pump(@main, now)

      true ->
        remember_missed(hub, item)
    end
  end

  # The main CSMS has the start already.
  defp started?(hub, %{action: "StartTransaction"} = item) do
    index = start_index(hub, item)
    index != nil and Map.has_key?(Enum.at(hub.transactions, index).ids, @main)
  end

  defp started?(_hub, _item), do: false

  defp kept?(pending), do: pending != nil and pending.key != nil

  defp same?(nil, _item), do: false
  defp same?(kept, item), do: kept.action == item.action and kept.payload == item.payload

  defp remember_missed(hub, %{action: "BootNotification"} = item) do
    # A boot starts everything again, so older states have no meaning.
    %{hub | missed: %{boot: item}}
  end

  defp remember_missed(hub, %{action: "StatusNotification", payload: payload} = item) do
    put_in(hub.missed[{payload["evseId"], payload["connectorId"]}], item)
  end

  defp remember_missed(hub, _item), do: hub

  defp tell_missed(hub) do
    {boot, states} = Map.pop(hub.missed, :boot)
    states = states |> Enum.sort() |> Enum.map(fn {_connector, item} -> item end)

    update_system(%{hub | missed: %{}}, @main, fn main ->
      %{main | queue: List.wrap(boot) ++ main.queue ++ states}
    end)
  end

  # The proxy answers by itself.
  defp answer_station(%{station_call: nil} = hub), do: hub

  defp answer_station(%{station_call: call} = hub) do
    card = Actions.card(hub.family, call.payload)

    text =
      OwnAnswer.text(call.id, call.action, call.payload, %{
        family: hub.family,
        accept_card?: card != nil and hub.takeover.accept_card?.(card),
        transaction_id: station_id(hub, call),
        interval: hub.interval,
        time: DateTime.utc_now()
      })

    hub
    |> effect({:kept_back, "station", call.text})
    |> effect({:to_station, @proxy, text})
    |> Map.put(:station_call, nil)
  end

  # A standby that does not know the transaction cannot answer.
  defp answer_instead_of(%{control: name, station_call: %{id: id}} = hub, name, %{id: id})
       when name != @main,
       do: answer_station(hub)

  defp answer_instead_of(hub, _name, _item), do: hub

  ## Reports that a system asked for

  defp requester(hub, %{action: action, payload: %{"requestId" => id}}) do
    if Actions.report?(action), do: hub.requesters[id]
  end

  defp requester(_hub, _call), do: nil

  defp report(hub, name, item, now) do
    hub
    |> enqueue(name, item)
    |> pump(name, now)
    |> effect({:to_station, @proxy, Envelope.result(item.id, %{})})
  end

  ## Answers of the systems

  defp main_answer(hub, text, answer, now) do
    main = hub.systems[@main]
    pending = if main.pending && main.pending.id == answer.id, do: main.pending

    hub = if pending, do: learn(hub, @main, pending, answer), else: hub
    hub = if pending, do: answered(hub, @main, pending, now), else: hub

    hub
    |> close_station_call(answer.id)
    |> effect({:to_station, @main, text})
  end

  defp system_answer(hub, name, text, answer, now) do
    case take(hub.systems[name], answer.id) do
      {nil, _system} ->
        effect(hub, {:kept_back, name, text})

      {item, system} ->
        hub = put_in(hub.systems[name], system)
        hub = hub |> learn(name, item, answer) |> answered(name, item, now)

        hub
        |> pass_answer(name, item, text)
        |> settle(name, item, answer)
        |> ask_main_next(name, now)
        |> pump(name, now)
    end
  end

  # Only the answer of the system in control reaches the station.
  defp pass_answer(%{station_call: %{id: id}} = hub, name, %{id: id, key: nil}, text) do
    if hub.control == name,
      do: hub |> answer_from(name, text) |> close_station_call(id),
      else: put_in(hub.early_answers[name], text) |> effect({:kept_back, name, text})
  end

  defp pass_answer(hub, name, _item, text), do: effect(hub, {:kept_back, name, text})

  # A request of the station goes before the next kept message.
  defp ask_main_next(%{control: @main} = hub, @main, now) do
    if hub.systems[@main].pending, do: hub, else: ask_main(hub, now)
  end

  defp ask_main_next(hub, _name, _now), do: hub

  # The answer to the open request, or a late answer to one that waits again.
  defp take(%{pending: %{id: id} = item} = system, id), do: {item, %{system | pending: nil}}

  defp take(system, id) do
    item = Enum.find(system.queue, &(&1.id == id and Map.has_key?(&1, :at)))
    {item, %{system | queue: List.delete(system.queue, item)}}
  end

  defp answer_from(hub, name, text) do
    text =
      case station_id(hub, hub.station_call) do
        nil -> text
        id -> Actions.replace_transaction_id(text, id)
      end

    effect(hub, {:to_station, name, text})
  end

  defp close_station_call(%{station_call: %{id: id}} = hub, id), do: %{hub | station_call: nil}
  defp close_station_call(hub, _id), do: hub

  # A message that the proxy keeps leaves the store after the main CSMS took it.
  defp settle(hub, @main, %{key: key}, %{type: :call_result}) when key != nil do
    effect(hub, {:save, {:delivered, key}})
  end

  defp settle(hub, @main, %{key: key} = item, answer) when key != nil do
    if item.attempts + 1 >= @max_attempts do
      give_up(hub, item, "#{answer.error_code}: #{answer.error_description}")
    else
      # The next check sends it again. Its place in the order stays.
      item = item |> Map.delete(:at) |> Map.update!(:attempts, &(&1 + 1)) |> Map.put(:hold?, true)
      update_system(hub, @main, &%{&1 | queue: [item | &1.queue]})
    end
  end

  defp settle(hub, _name, _item, _answer), do: hub

  defp give_up(hub, %{key: nil}, _reason), do: hub
  defp give_up(hub, item, reason), do: effect(hub, {:save, {:not_reconciled, item.key, reason}})

  defp answered(hub, name, item, now) do
    hub
    |> update_system(
      name,
      &%{&1 | pending: nil, failures: 0, healthy_since: &1.healthy_since || now}
    )
    |> effect({:answered, name, item.action, now - item.at})
  end

  # The hub reads three things in an answer: the id of a transaction, the state
  # of a card and the interval of the heartbeats.
  defp learn(hub, name, item, %{type: :call_result, payload: payload}) do
    hub
    |> learn_transaction(name, item, payload)
    |> learn_card(name, item, payload)
    |> learn_interval(name, item, payload)
  end

  defp learn(hub, _name, _item, _answer), do: hub

  defp learn_transaction(
         %{family: :v16} = hub,
         name,
         %{action: "StartTransaction"} = item,
         %{"transactionId" => id}
       )
       when is_integer(id) do
    update_transaction(hub, item, fn transaction ->
      transaction = put_in(transaction.ids[name], id)
      # The station gets the id of the main CSMS, so it can do without the proxy.
      if name == hub.control and name == @main,
        do: %{transaction | station_id: id},
        else: transaction
    end)
  end

  defp learn_transaction(hub, _name, _item, _payload), do: hub

  defp learn_card(hub, @main, item, payload) do
    card = Actions.card(hub.family, item.payload)
    verdict = Actions.verdict(hub.family, payload)

    if hub.takeover && card && verdict,
      do: effect(hub, {:save, {:card, card, verdict}}),
      else: hub
  end

  defp learn_card(hub, _name, _item, _payload), do: hub

  defp learn_interval(hub, @main, %{action: "BootNotification"}, %{"interval" => interval})
       when is_integer(interval) and interval > 0,
       do: %{hub | interval: interval}

  defp learn_interval(hub, _name, _item, _payload), do: hub

  ## Transactions of OCPP 1.6

  defp note_start(%{family: :v16} = hub, %{action: "StartTransaction"} = item) do
    started =
      Enum.find(hub.transactions, fn transaction ->
        # The station sends the start again when it got no answer.
        hub.control != @main and transaction.payload == item.payload
      end)

    transaction =
      if started do
        %{started | start_ids: [item.id | started.start_ids]}
      else
        %{
          key: Ecto.UUID.generate(),
          start_ids: [item.id],
          station_id: if(hub.control != @main, do: own_id()),
          ids: %{},
          payload: item.payload
        }
      end

    transactions = [transaction | List.delete(hub.transactions, started)]

    save_transaction(
      %{hub | transactions: Enum.take(transactions, @max_transactions)},
      transaction
    )
  end

  defp note_start(hub, _item), do: hub

  defp own_id, do: Enum.random(@first_own_id..@last_own_id)

  # A station may use its message ids again after a restart, so the payload
  # decides between two starts with the same id.
  defp start_index(hub, start) do
    Enum.find_index(hub.transactions, fn transaction ->
      start.id in transaction.start_ids and transaction.payload == start.payload
    end)
  end

  defp update_transaction(hub, start, change) do
    case start_index(hub, start) do
      nil ->
        hub

      index ->
        transaction = change.(Enum.at(hub.transactions, index))
        transactions = List.replace_at(hub.transactions, index, transaction)
        save_transaction(%{hub | transactions: transactions}, transaction)
    end
  end

  # Without other systems and without takeover every id is the same everywhere.
  defp save_transaction(%{names: [@main], takeover: nil} = hub, _transaction), do: hub

  defp save_transaction(hub, transaction) do
    effect(hub, {:save, {:transaction, transaction}})
  end

  # The id that the proxy gave the station for a start, when it gave one.
  defp station_id(hub, %{action: "StartTransaction"} = start) do
    index = start_index(hub, start)
    index && Enum.at(hub.transactions, index).station_id
  end

  defp station_id(_hub, _call), do: nil

  # The text of a request with the transaction id that the system knows.
  defp text_for(hub, name, item) do
    case Actions.transaction_id(hub.family, item.action, item.payload) do
      nil -> {:ok, item.text}
      id -> text_with_id(hub, name, item, id)
    end
  end

  defp text_with_id(hub, name, item, id) do
    case find_transaction(hub, & &1.station_id, id) do
      # The transaction began before the proxy was there: the main CSMS gave
      # the station this id.
      nil when name == @main and id < @first_own_id -> {:ok, item.text}
      transaction -> translate(item.text, id, transaction, & &1.ids[name])
    end
  end

  # The text of a command with the transaction id that the station knows.
  defp text_from(hub, name, item) do
    case Actions.transaction_id(hub.family, item.action, item.payload) do
      nil -> {:ok, item.text}
      id -> translate(item.text, id, find_transaction(hub, & &1.ids[name], id), & &1.station_id)
    end
  end

  defp find_transaction(hub, read, id), do: Enum.find(hub.transactions, &(read.(&1) == id))

  defp translate(_text, _id, nil, _read), do: :unknown

  defp translate(text, id, transaction, read) do
    case read.(transaction) do
      nil -> :unknown
      ^id -> {:ok, text}
      other -> {:ok, Actions.replace_transaction_id(text, other)}
    end
  end

  ## The queue of a system

  defp item(call, text) do
    %{
      id: call.id,
      action: call.action,
      payload: call.payload,
      text: text,
      key: nil,
      attempts: 0
    }
  end

  defp enqueue(hub, name, item) do
    update_system(hub, name, fn system ->
      queue = system.queue ++ [item]

      if name != @main and length(queue) > @max_queue,
        do: %{system | queue: tl(queue)},
        else: %{system | queue: queue}
    end)
  end

  # Sends the next request when the system is free.
  defp pump(%{control: @main, station_call: %{}} = hub, @main, _now), do: hub

  defp pump(hub, name, now) do
    case hub.systems[name] do
      %{open?: true, pending: nil, queue: [%{hold?: true} | _rest]} ->
        hub

      %{open?: true, pending: nil, queue: [item | rest]} ->
        hub = put_in(hub.systems[name].queue, rest)
        send_request(hub, name, item, text_for(hub, name, item), now)

      _system ->
        hub
    end
  end

  defp send_request(hub, name, item, {:ok, text}, now) do
    from = if item[:probe?], do: @proxy, else: "station"

    hub
    |> put_pending(name, Map.put(item, :at, now))
    |> effect({:to_system, name, from, text})
  end

  defp send_request(hub, name, item, :unknown, now) do
    hub
    |> give_up(item, "the CSMS gave no id for this transaction")
    |> answer_instead_of(name, item)
    |> pump(name, now)
  end

  defp put_pending(hub, name, item) do
    update_system(hub, name, &%{&1 | pending: item, silent_since: &1.silent_since || item.at})
  end

  # What the proxy must deliver waits at the front again.
  defp retry_pending(%{pending: %{key: key} = item} = system) when key != nil do
    %{system | pending: nil, queue: [item | system.queue]}
  end

  defp retry_pending(system), do: %{system | pending: nil, silent_since: nil}

  ## Commands of the systems

  defp command(hub, name, item, now) do
    system = hub.systems[name]

    cond do
      not allowed?(system, item.action) ->
        refuse(hub, name, item, Envelope.error(item.id, "SecurityError", "not allowed"))

      text_from(hub, name, item) == :unknown and name != @main ->
        refuse(hub, name, item, Envelope.result(item.id, %{"status" => "Rejected"}))

      true ->
        command = item |> Map.put(:from, name) |> Map.put(:at, now)
        {first, rest} = Enum.split_with(hub.commands, &(name != @main or &1.from == @main))
        send_commands(%{hub | commands: first ++ [command | rest]}, now)
    end
  end

  defp allowed?(%{commands: :all}, _action), do: true
  defp allowed?(%{commands: commands}, action), do: action in commands

  defp refuse(hub, name, item, answer) do
    hub |> effect({:kept_back, name, item.text}) |> effect({:to_system, name, @proxy, answer})
  end

  defp send_commands(%{commands: []} = hub, _now), do: hub

  defp send_commands(%{commands: [command | rest]} = hub, now) do
    if free_for?(hub, command.from),
      do: %{hub | commands: rest} |> send_command(command, now) |> send_commands(now),
      else: hub
  end

  # The main CSMS keeps the turns of its own commands, as without the proxy.
  defp free_for?(hub, @main) do
    Enum.all?(hub.open_commands, fn {_id, command} -> command.from == @main end)
  end

  defp free_for?(hub, _name), do: hub.open_commands == %{}

  defp send_command(hub, %{from: name} = command, now) do
    # OCPP 2.0.1 Part 4 section 6.4: ids of different senders never collide.
    id = if name == @main, do: command.id, else: Ecto.UUID.generate()

    text =
      case text_from(hub, name, command) do
        {:ok, text} -> text
        :unknown -> command.text
      end

    text = if id == command.id, do: text, else: Envelope.replace_id(text, id)

    %{hub | open_commands: Map.put(hub.open_commands, id, %{command | at: now})}
    |> note_requester(name, command.payload)
    |> effect({:to_station, name, text})
  end

  defp note_requester(hub, @main, %{"requestId" => id}) do
    %{hub | requesters: Map.delete(hub.requesters, id)}
  end

  defp note_requester(hub, name, %{"requestId" => id}) do
    %{hub | requesters: Map.put(hub.requesters, id, name)}
  end

  defp note_requester(hub, _name, _payload), do: hub

  defp command_answer(hub, id, text, now) do
    case Map.pop(hub.open_commands, id) do
      {nil, _commands} ->
        late_answer(hub, List.keyfind(hub.late_commands, id, 0), text)

      {command, commands} ->
        %{hub | open_commands: commands} |> give_answer(command, id, text) |> send_commands(now)
    end
  end

  defp late_answer(hub, nil, text), do: forward(hub, @main, text)

  defp late_answer(hub, {id, command} = late, text) do
    hub = %{hub | late_commands: List.delete(hub.late_commands, late)}
    give_answer(hub, command, id, text)
  end

  defp give_answer(hub, %{id: id} = command, id, text), do: forward(hub, command.from, text)

  defp give_answer(hub, command, _id, text) do
    forward(hub, command.from, Envelope.replace_id(text, command.id))
  end

  defp drop_commands_of(hub, name) do
    %{
      hub
      | commands: Enum.reject(hub.commands, &(&1.from == name)),
        # The station still works on its open command, so the turn stays taken.
        # The answer goes nowhere.
        requesters: Map.reject(hub.requesters, fn {_id, requester} -> requester == name end)
    }
  end

  # A message without an answer.
  defp forward(hub, name, text) do
    if hub.systems[name].open?,
      do: effect(hub, {:to_system, name, "station", text}),
      else: effect(hub, {:kept_back, "station", text})
  end

  ## The regular check

  defp drop_stale(hub, now) do
    stale? = fn command -> now - command.at > @command_time end

    {late, open} = Enum.split_with(hub.open_commands, fn {_id, command} -> stale?.(command) end)

    hub = %{
      hub
      | commands: Enum.reject(hub.commands, stale?),
        open_commands: Map.new(open),
        late_commands: Enum.take(late ++ hub.late_commands, @max_late_commands)
    }

    hub
    |> each_system(&retry_stale(&1, &2, now))
    |> answer_unasked()
  end

  # The standby in control did not answer in time, and nothing asks it again.
  defp answer_unasked(%{control: name, station_call: %{id: id}} = hub)
       when name not in [@main, @proxy] do
    system = hub.systems[name]
    if system.open? and not waiting?(system, id), do: answer_station(hub), else: hub
  end

  defp answer_unasked(hub), do: hub

  defp retry_stale(hub, name, now) do
    system = hub.systems[name]
    pending = system.pending
    # The direct request to the main CSMS has the time limit of the station.
    direct? = name == @main and hub.control == @main and not kept?(pending)
    stale? = pending != nil and now - pending.at > @answer_time and not direct?

    retried = if stale?, do: retry_pending(system), else: system
    # Another system that skipped one copy can still be healthy. The main CSMS
    # and the system in control must answer.
    forgive? = name not in [@main, hub.control]
    silent_since = if forgive?, do: retried.silent_since, else: system.silent_since
    queue = Enum.map(retried.queue, &Map.delete(&1, :hold?))
    put_in(hub.systems[name], %{retried | silent_since: silent_since, queue: queue})
  end

  defp health(%{takeover: nil} = hub, _name, _now), do: hub

  defp health(hub, name, now) do
    update_system(hub, name, fn system ->
      late? = system.silent_since != nil and now - system.silent_since > hub.takeover.answer_wait

      if system.open? and not late?,
        do: %{system | failures: 0, healthy_since: system.healthy_since || now},
        else: %{system | failures: system.failures + 1, healthy_since: nil}
    end)
  end

  defp choose_control(%{takeover: nil} = hub, _now), do: hub

  defp choose_control(%{control: @main} = hub, now) do
    if down?(hub, @main), do: hand_over(hub, standby(hub), now), else: hub
  end

  defp choose_control(hub, now) do
    cond do
      # The station gets the answer to its request first.
      hub.station_call == nil and main_ready?(hub, now) ->
        effect(%{hub | control: @main, missed: %{}}, {:control, @main})

      hub.control == @proxy or down?(hub, hub.control) ->
        change_standby(hub, standby(hub), now)

      true ->
        hub
    end
  end

  defp change_standby(%{control: name} = hub, name, _now), do: hub
  defp change_standby(hub, name, now), do: hand_over(hub, name, now)

  defp down?(hub, name), do: hub.systems[name].failures >= hub.takeover.failures

  # The first healthy standby, or the proxy itself.
  defp standby(hub) do
    Enum.find(hub.names, @proxy, fn name ->
      system = hub.systems[name]
      system.takeover and system.open? and system.failures == 0
    end)
  end

  defp main_ready?(hub, now) do
    main = hub.systems[@main]

    main.open? and main.healthy_since != nil and main.queue == [] and main.pending == nil and
      now - main.healthy_since >= hub.takeover.healthy_time
  end

  defp hand_over(hub, name, now) do
    from_main? = hub.control == @main
    hub = effect(%{hub | control: name}, {:control, name})
    # The request that the main CSMS did not answer becomes a kept message.
    hub = if from_main?, do: update_system(hub, @main, &%{&1 | pending: nil}), else: hub
    call = hub.station_call

    cond do
      call == nil ->
        hub

      name == @proxy ->
        hub |> take_call(call, from_main?, now) |> answer_station()

      true ->
        hub |> take_call(call, from_main?, now) |> ask_again(name) |> pump(name, now)
    end
  end

  defp take_call(hub, _call, false, _now), do: hub

  defp take_call(hub, call, true, now) do
    hub =
      if hub.family == :v16 and call.action == "StartTransaction",
        do: update_transaction(hub, call, &%{&1 | station_id: &1.station_id || own_id()}),
        else: hub

    keep_for_main(hub, call, now)
  end

  # Before control returns, the main CSMS must answer real requests, not only
  # keep its connection open.
  defp probe(%{takeover: nil} = hub, _now), do: hub

  defp probe(hub, _now) do
    main = hub.systems[@main]

    if hub.control != @main and main.open? and main.pending == nil and main.queue == [] do
      id = Ecto.UUID.generate()

      enqueue(hub, @main, %{
        id: id,
        action: "Heartbeat",
        payload: %{},
        text: Envelope.call(id, "Heartbeat", %{}),
        key: nil,
        attempts: 0,
        probe?: true
      })
    else
      hub
    end
  end

  ## Helpers

  defp each_system(hub, change), do: Enum.reduce(hub.names, hub, &change.(&2, &1))

  defp update_system(hub, name, change), do: update_in(hub.systems[name], change)

  defp effect(hub, effect), do: %{hub | effects: [effect | hub.effects]}

  defp done(hub), do: {Enum.reverse(hub.effects), %{hub | effects: []}}
end
