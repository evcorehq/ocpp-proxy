defmodule OcppProxy.MessageLog do
  @moduledoc """
  Stores a copy of every message in PostgreSQL.

  `record/1` returns at once and never fails, so a slow database does not slow
  the relay. One process writes the messages in batches. While the database is
  down the messages wait, up to a number and a size. Above the limit the log drops them and
  counts the loss.

  Options: `:retention_days`, `:max_waiting`, `:max_waiting_bytes` and
  `:card_hours`, the time that the store remembers a card.
  """

  use GenServer

  import Ecto.Query, only: [from: 2]

  alias OcppProxy.MessageLog.Entry
  alias OcppProxy.{Migrations, Repo, Store}

  require Logger

  @batch_size 500
  @batch_time 200
  @max_waiting 50_000
  @max_waiting_bytes 256 * 1024 * 1024
  @retry_time 1_000
  @cleanup_time :timer.hours(1)
  @cleanup_batch 10_000
  @write_timeout 5_000

  @counters __MODULE__.Counters
  # The places in the counters.
  @waiting 1
  @dropped 2
  @bytes 3

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Puts a message in the log."
  @spec record(Entry.t()) :: :ok
  def record(entry) do
    case :persistent_term.get(@counters, nil) do
      nil ->
        :ok

      %{ref: ref, max_waiting: max_waiting, max_bytes: max_bytes} ->
        size = byte_size(entry.frame)
        waiting = :atomics.add_get(ref, @waiting, 1)
        bytes = :atomics.add_get(ref, @bytes, size)

        if waiting <= max_waiting and bytes <= max_bytes do
          GenServer.cast(__MODULE__, {:record, entry})
        else
          leave(ref, 1, size)
          :atomics.add(ref, @dropped, 1)
        end
    end
  end

  defp leave(ref, count, bytes) do
    :atomics.sub(ref, @waiting, count)
    :atomics.sub(ref, @bytes, bytes)
  end

  @doc "How many messages wait for the database, and how many were lost."
  @spec stats() :: %{waiting: non_neg_integer(), dropped: non_neg_integer()}
  def stats do
    case :persistent_term.get(@counters, nil) do
      nil -> %{waiting: 0, dropped: 0}
      %{ref: ref} -> %{waiting: :atomics.get(ref, @waiting), dropped: :atomics.get(ref, @dropped)}
    end
  end

  @doc "Deletes the messages older than the retention time and returns their number."
  @spec delete_expired() :: non_neg_integer()
  def delete_expired, do: GenServer.call(__MODULE__, :delete_expired, :infinity)

  @impl GenServer
  def init(opts) do
    Process.flag(:trap_exit, true)
    counters = :atomics.new(3, signed: true)

    :persistent_term.put(@counters, %{
      ref: counters,
      max_waiting: Keyword.get(opts, :max_waiting, @max_waiting),
      max_bytes: Keyword.get(opts, :max_waiting_bytes, @max_waiting_bytes)
    })

    state = %{
      counters: counters,
      retention_days: Keyword.get(opts, :retention_days, 90),
      card_hours: Keyword.get(opts, :card_hours, 24),
      ready?: false,
      # The newest entry comes first.
      batch: [],
      size: 0,
      # The timer of the next write, while a batch waits.
      timer: nil
    }

    send(self(), :prepare)
    {:ok, state}
  end

  @impl GenServer
  def handle_cast({:record, entry}, state) do
    state = %{state | batch: [entry | state.batch], size: state.size + 1}

    cond do
      not state.ready? -> {:noreply, state}
      state.size == @batch_size -> {:noreply, write(state)}
      true -> {:noreply, schedule(state, @batch_time)}
    end
  end

  @impl GenServer
  def handle_call(:delete_expired, _from, state) do
    {:reply, delete_older_than(state.retention_days), state}
  end

  @impl GenServer
  def handle_info(:prepare, state) do
    :ok = Migrations.run()
    send(self(), :cleanup)
    {:noreply, write(%{state | ready?: true})}
  rescue
    error ->
      Logger.warning("the message log waits for the database: #{Exception.message(error)}")
      Process.send_after(self(), :prepare, @retry_time)
      {:noreply, state}
  end

  def handle_info(:write, state), do: {:noreply, write(%{state | timer: nil})}

  def handle_info(:cleanup, state) do
    Process.send_after(self(), :cleanup, @cleanup_time)
    _deleted = delete_older_than(state.retention_days)
    :ok = Store.delete_expired(state.card_hours, state.retention_days)
    {:noreply, state}
  rescue
    error ->
      Logger.warning("could not delete old messages: #{Exception.message(error)}")
      {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, state) do
    if state.ready?, do: write(state)
    :ok
  end

  defp schedule(%{timer: nil} = state, time) do
    %{state | timer: Process.send_after(self(), :write, time)}
  end

  defp schedule(state, _time), do: state

  defp write(%{size: 0} = state), do: state

  defp write(state) do
    state.batch |> Enum.reverse() |> Enum.chunk_every(@batch_size) |> write_chunks(state)
  end

  defp write_chunks([], state), do: %{state | batch: [], size: 0}

  defp write_chunks([entries | rest] = chunks, state) do
    case insert(entries) do
      :ok ->
        leave(
          state.counters,
          length(entries),
          entries |> Enum.map(&byte_size(&1.frame)) |> Enum.sum()
        )

        write_chunks(rest, state)

      {:retry, error} ->
        Logger.warning("could not store messages, will try again: #{Exception.message(error)}")
        left = List.flatten(chunks)
        state = %{state | batch: Enum.reverse(left), size: length(left)}
        schedule(state, @retry_time)
    end
  end

  # A batch fails as a whole. When the database is there, one entry must be bad,
  # so the entries go in one by one and only the bad one is lost.
  defp insert(entries) do
    entries |> Enum.map(&Entry.row/1) |> insert_rows()
    :ok
  rescue
    error in DBConnection.ConnectionError -> {:retry, error}
    error in Postgrex.Error -> if refused?(error), do: insert_each(entries), else: {:retry, error}
    _error -> insert_each(entries)
  end

  # PostgreSQL error classes 22 (bad data) and 23 (broken constraint).
  defp refused?(%Postgrex.Error{postgres: %{pg_code: <<class::binary-size(2), _rest::binary>>}}),
    do: class in ["22", "23"]

  defp refused?(_error), do: false

  defp insert_each(entries) do
    Enum.reduce_while(entries, :ok, fn entry, :ok ->
      try do
        insert_rows([Entry.row(entry)])
        {:cont, :ok}
      rescue
        error in DBConnection.ConnectionError ->
          {:halt, {:retry, error}}

        error ->
          Logger.error("a message does not fit in the log: #{inspect(error.__struct__)}")
          :atomics.add(:persistent_term.get(@counters).ref, @dropped, 1)
          {:cont, :ok}
      end
    end)
  end

  # An entry that is already there stays: a lost connection can hide that the
  # batch before was stored.
  defp insert_rows(rows) do
    Repo.insert_all(Entry, rows,
      on_conflict: :nothing,
      conflict_target: [:session_id, :sequence],
      timeout: @write_timeout
    )
  end

  defp delete_older_than(days) do
    delete_before(DateTime.add(DateTime.utc_now(), -days, :day), 0)
  end

  # Small steps keep the locks short.
  defp delete_before(time, total) do
    expired = from(e in Entry, where: e.recorded_at < ^time, limit: @cleanup_batch, select: e.id)

    case Repo.delete_all(from(e in Entry, where: e.id in subquery(expired))) do
      {@cleanup_batch, _result} -> delete_before(time, total + @cleanup_batch)
      {count, _result} -> total + count
    end
  end
end
