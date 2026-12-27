defmodule OcppProxy.Store do
  @moduledoc """
  What the proxy must know after a restart and during an outage: the stations
  that the main CSMS accepted, the cards that it accepted, the ids of the
  transactions, and the messages that it did not get yet.

  Every function raises when the database is not there.
  """

  import Ecto.Query

  alias OCPPJ.Envelope
  alias OcppProxy.{Hub, Repo, TimeLimit}

  @timeout 2_000

  # RFC 8018. A station password is a random text (OCPP 2.0.1 A00.FR.205), so
  # the number of rounds can stay low.
  @hash_rounds 10_000
  @hash_size 32
  @salt_size 16

  # The hub remembers this many transactions of a station.
  @transactions 100

  @stations "ocpp_proxy_stations"
  @cards "ocpp_proxy_cards"
  @transactions_table "ocpp_proxy_transactions"
  @kept "ocpp_proxy_kept_messages"

  ## Stations

  @doc "Remembers that the main CSMS accepted a station with this login."
  @spec accept_station(String.t(), String.t(), String.t() | nil) :: :ok
  def accept_station(identity, subprotocol, authorization) do
    salt = :crypto.strong_rand_bytes(@salt_size)

    row = %{
      identity: identity,
      subprotocol: subprotocol,
      login_salt: salt,
      login_hash: hash(authorization, salt),
      accepted_at: DateTime.utc_now()
    }

    insert(@stations, row,
      on_conflict: {:replace, [:subprotocol, :login_salt, :login_hash, :accepted_at]},
      conflict_target: [:identity]
    )
  end

  @doc """
  Decides about a station while the main CSMS is away: it gets the subprotocol
  that the main CSMS picked last time, when the login is the same.
  """
  @spec admit_station(String.t(), [String.t()], String.t() | nil) ::
          {:ok, String.t()} | :refused | :unknown
  def admit_station(identity, subprotocols, authorization) do
    query =
      from s in @stations,
        where: s.identity == ^identity,
        select: {s.subprotocol, s.login_salt, s.login_hash}

    case Repo.one(query, timeout: @timeout) do
      nil ->
        :unknown

      {subprotocol, salt, hash} ->
        if subprotocol in subprotocols and :crypto.hash_equals(hash, hash(authorization, salt)),
          do: {:ok, subprotocol},
          else: :refused
    end
  end

  defp hash(authorization, salt) do
    # "No login" is different from every login, also from an empty one.
    login = if authorization, do: "login " <> authorization, else: "none"
    :crypto.pbkdf2_hmac(:sha256, login, salt, @hash_rounds, @hash_size)
  end

  ## Cards

  @doc "Remembers a card that the main CSMS accepted, or forgets one that it refused."
  @spec put_card(String.t(), {:accepted, DateTime.t() | nil} | :refused) :: :ok
  def put_card(card, {:accepted, expires_at}) do
    row = %{card: card, expires_at: expires_at, accepted_at: DateTime.utc_now()}

    insert(@cards, row,
      on_conflict: {:replace, [:expires_at, :accepted_at]},
      conflict_target: [:card]
    )
  end

  def put_card(card, :refused) do
    Repo.delete_all(from(c in @cards, where: c.card == ^card), timeout: @timeout)
    :ok
  end

  @doc "Tells whether the main CSMS accepted a card in the last `hours`."
  @spec card_accepted?(String.t(), pos_integer()) :: boolean()
  def card_accepted?(card, hours) do
    now = DateTime.utc_now()
    since = DateTime.add(now, -hours, :hour)

    query =
      from c in @cards,
        where: c.card == ^card and c.accepted_at > ^since,
        where: is_nil(c.expires_at) or c.expires_at > ^now

    Repo.exists?(query, timeout: @timeout)
  end

  ## Transactions and kept messages

  @doc "What the hub of a station needs from before: its transactions and its kept messages."
  @spec load(String.t()) :: %{transactions: [Hub.transaction()], kept: [Hub.item()]}
  def load(identity) do
    transactions =
      from t in @transactions_table,
        where: t.station_identity == ^identity,
        order_by: [desc: t.updated_at],
        limit: @transactions,
        select: %{
          key: type(t.key, Ecto.UUID),
          start_ids: t.start_ids,
          station_id: t.station_id,
          ids: t.system_ids,
          payload: t.start_payload
        }

    kept =
      from k in @kept,
        where: k.station_identity == ^identity and is_nil(k.problem),
        order_by: k.position,
        select: %{key: type(k.key, Ecto.UUID), text: k.frame}

    %{
      transactions: Repo.all(transactions, timeout: @timeout),
      kept: kept |> Repo.all(timeout: @timeout) |> Enum.map(&item/1)
    }
  end

  defp item(%{key: key, text: text}) do
    {:ok, call} = Envelope.parse(text)
    %{id: call.id, action: call.action, payload: call.payload, text: text, key: key, attempts: 0}
  end

  @doc "Stores a message for the main CSMS."
  @spec keep(String.t(), Hub.item()) :: :ok
  def keep(identity, item) do
    row = %{
      key: Ecto.UUID.dump!(item.key),
      station_identity: identity,
      action: item.action,
      frame: item.text,
      kept_at: DateTime.utc_now()
    }

    insert(@kept, row, on_conflict: :nothing)
  end

  @doc "Stores a change that the hub asks for (`{:save, change}`)."
  @spec save(String.t(), tuple()) :: :ok
  def save(_identity, {:delivered, key}) do
    Repo.delete_all(kept(key), timeout: @timeout)
    :ok
  end

  def save(_identity, {:not_reconciled, key, problem}) do
    Repo.update_all(kept(key), [set: [problem: problem]], timeout: @timeout)
    :ok
  end

  def save(_identity, {:card, card, verdict}), do: put_card(card, verdict)

  def save(identity, {:transaction, transaction}) do
    row = %{
      key: Ecto.UUID.dump!(transaction.key),
      station_identity: identity,
      start_ids: transaction.start_ids,
      station_id: transaction.station_id,
      system_ids: transaction.ids,
      start_payload: transaction.payload,
      updated_at: DateTime.utc_now()
    }

    insert(@transactions_table, row,
      on_conflict: {:replace, [:start_ids, :station_id, :system_ids, :updated_at]},
      conflict_target: [:key]
    )
  end

  def save(identity, {:station, subprotocol, authorization}) do
    accept_station(identity, subprotocol, authorization)
  end

  defp kept(key), do: from(k in @kept, where: k.key == type(^key, Ecto.UUID))

  @doc "The messages that the main CSMS did not take: those that wait and those that it refused."
  @spec backlog(pos_integer()) :: %{waiting: non_neg_integer(), not_reconciled: [map()]}
  def backlog(limit) do
    refused =
      from k in @kept,
        where: not is_nil(k.problem),
        order_by: [desc: k.position],
        limit: ^limit,
        select: %{
          station: k.station_identity,
          action: k.action,
          message: k.frame,
          problem: k.problem,
          keptAt: type(k.kept_at, :utc_datetime_usec)
        }

    %{
      waiting: Repo.aggregate(from(k in @kept, where: is_nil(k.problem)), :count),
      not_reconciled: Repo.all(refused, timeout: @timeout)
    }
  end

  @doc """
  Deletes what nobody needs any more: cards after `card_hours`, and ids of
  transactions after `days`. Kept messages stay until the main CSMS has them.
  """
  @spec delete_expired(pos_integer(), pos_integer()) :: :ok
  def delete_expired(card_hours, days) do
    now = DateTime.utc_now()
    old_cards = DateTime.add(now, -card_hours, :hour)
    old_transactions = DateTime.add(now, -days, :day)
    Repo.delete_all(from(c in @cards, where: c.accepted_at < ^old_cards))
    Repo.delete_all(from(t in @transactions_table, where: t.updated_at < ^old_transactions))
    :ok
  end

  @doc "Tells whether the database answers."
  @spec ready?() :: boolean()
  def ready? do
    match?({:ok, {:ok, _result}}, TimeLimit.run(fn -> Repo.query("SELECT 1", []) end, @timeout))
  end

  defp insert(table, row, opts) do
    {_count, _rows} = Repo.insert_all(table, [row], [timeout: @timeout] ++ opts)
    :ok
  end
end
