defmodule OcppProxy.Sessions do
  @moduledoc """
  The supervisor of the station sessions, with a registry to find the session
  of a station by its identity.
  """

  use Supervisor

  alias OcppProxy.Session

  @registry OcppProxy.SessionRegistry
  @sessions OcppProxy.SessionSupervisor

  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(_opts), do: Supervisor.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Starts a session. It runs on its own: when it crashes, no other session notices."
  @spec start_session(Supervisor.child_spec() | {module(), term()}) ::
          DynamicSupervisor.on_start_child()
  def start_session(spec), do: DynamicSupervisor.start_child(@sessions, spec)

  @doc """
  Registers the calling session for a station and tells the older sessions of
  the same station that they are replaced.

  Each session gets a rank, and only a lower rank gives way. So one session
  stays when two connections of a station arrive at the same time.
  """
  @spec take_over(String.t()) :: rank :: integer()
  def take_over(identity) do
    rank = System.unique_integer([:monotonic])
    {:ok, _registry} = Registry.register(@registry, identity, rank)

    for {session, older} <- Registry.lookup(@registry, identity), older < rank do
      send(session, {:replaced, rank})
    end

    rank
  end

  @doc "The number of stations with a session."
  @spec count() :: non_neg_integer()
  def count, do: Registry.count(@registry)

  @doc "The state of every station with a session, ordered by identity."
  @spec statuses() :: [map()]
  def statuses do
    @registry
    |> Registry.select([{{:_, :"$1", :_}, [], [:"$1"]}])
    |> Enum.map(&Session.status/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.sort_by(& &1.identity)
  end

  @impl Supervisor
  def init(nil) do
    children = [
      {Registry, keys: :duplicate, name: @registry, partitions: 1},
      {DynamicSupervisor, name: @sessions, strategy: :one_for_one}
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end
end
