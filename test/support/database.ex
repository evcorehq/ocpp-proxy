defmodule OcppProxy.Test.Database do
  @moduledoc "PostgreSQL 16 in Docker, with a new database for each test."

  alias Testcontainers.PostgresContainer

  @image "postgres:16"

  @doc "Starts the server once for a test module. Call it from `setup_all`."
  def start_server do
    {:ok, _pid} = start_testcontainers()
    config = PostgresContainer.new() |> PostgresContainer.with_image(@image)
    {:ok, container} = Testcontainers.start_container(config)
    ExUnit.Callbacks.on_exit(fn -> Testcontainers.stop_container(container.container_id) end)
    %{container: container, options: PostgresContainer.connection_parameters(container)}
  end

  @doc "Creates an empty database and returns its URL."
  def create(server) do
    name = "test_#{System.unique_integer([:positive])}"
    {:ok, conn} = Postgrex.start_link(server.options)
    Postgrex.query!(conn, "CREATE DATABASE #{name}", [])
    GenServer.stop(conn)
    options = server.options
    user = "#{options[:username]}:#{options[:password]}"
    "postgres://#{user}@#{options[:hostname]}:#{options[:port]}/#{name}"
  end

  defp start_testcontainers do
    case Testcontainers.start() do
      {:error, {:already_started, pid}} -> {:ok, pid}
      other -> other
    end
  end
end
