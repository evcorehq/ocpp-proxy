defmodule OcppProxy.Keeper do
  @moduledoc """
  Writes the changes of one station to the store, in their order.

  `save/2` returns at once, so a slow database does not slow the messages. When
  the database is away, the changes wait and the keeper tries again.
  `keep/2` returns after the message is stored.
  """

  use GenServer

  alias OcppProxy.{CrashReport, Store}

  require Logger

  @keep_timeout 3_000
  @retry_time 1_000

  @spec start_link(String.t()) :: GenServer.on_start()
  def start_link(identity), do: GenServer.start_link(__MODULE__, identity)

  @doc "Stores a change, now or later."
  @spec save(pid(), tuple()) :: :ok
  def save(keeper, change), do: GenServer.cast(keeper, {:save, change})

  @doc "Stores a message for the main CSMS and waits until it is there."
  @spec keep(pid(), OcppProxy.Hub.item()) :: :ok | :error
  def keep(keeper, item) do
    GenServer.call(keeper, {:keep, item}, @keep_timeout)
  catch
    :exit, _reason -> :error
  end

  @impl GenServer
  def init(identity) do
    Process.flag(:trap_exit, true)
    # The changes that wait for the database, the oldest one first.
    {:ok, %{identity: identity, waiting: :queue.new()}}
  end

  @impl GenServer
  def handle_cast({:save, change}, state) do
    if :queue.is_empty(state.waiting), do: Process.send_after(self(), :write, 0)
    {:noreply, %{state | waiting: :queue.in(change, state.waiting)}}
  end

  @impl GenServer
  def handle_call({:keep, item}, _from, state) do
    # The message has no link to the changes that wait, so it goes first.
    case attempt(fn -> Store.keep(state.identity, item) end) do
      :ok -> {:reply, :ok, state}
      _failure -> {:reply, :error, state}
    end
  end

  @impl GenServer
  def handle_info(:write, state) do
    case write(state) do
      {:done, state} ->
        {:noreply, state}

      {:retry, state} ->
        Process.send_after(self(), :write, @retry_time)
        {:noreply, state}
    end
  end

  def handle_info({:EXIT, _session, reason}, state), do: {:stop, reason, state}
  def handle_info(_message, state), do: {:noreply, state}

  # The login of the station must not get into a crash report.
  @impl GenServer
  def format_status(status), do: CrashReport.hide(status)

  @impl GenServer
  def terminate(_reason, state), do: write(state)

  defp write(state) do
    with {{:value, change}, rest} <- :queue.out(state.waiting),
         # A change that the database refuses is lost: it would fail each time.
         outcome when outcome != :unavailable <-
           attempt(fn -> Store.save(state.identity, change) end) do
      write(%{state | waiting: rest})
    else
      {:empty, _queue} -> {:done, state}
      :unavailable -> {:retry, state}
    end
  end

  defp attempt(fun) do
    fun.()
  rescue
    _error in DBConnection.ConnectionError -> :unavailable
    error in Postgrex.Error -> if bad_data?(error), do: refused(error), else: :unavailable
    error -> refused(error)
  catch
    :exit, _reason -> :unavailable
  end

  # PostgreSQL error classes 22 (bad data) and 23 (broken constraint). Any other
  # one can pass, such as a missing table before the first migration ran.
  defp bad_data?(%{postgres: %{pg_code: <<class::binary-size(2), _rest::binary>>}}),
    do: class in ["22", "23"]

  defp bad_data?(_error), do: false

  defp refused(error) do
    Logger.error("the store refused a change: #{Exception.message(error)}")
    :bad
  end
end
