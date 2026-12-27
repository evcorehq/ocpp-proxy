defmodule OcppProxy.Admin do
  @moduledoc """
  The pages for the operator, on their own address:

  - `GET /health`: the program runs;
  - `GET /ready`: the program runs and the database answers;
  - `GET /metrics`: the metrics for Prometheus.

  Option: `:address`, the IP address and the port.
  """

  @behaviour Plug

  import Plug.Conn

  alias OcppProxy.{Metrics, Repo}

  @database_timeout 2_000

  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    {ip, port} = Keyword.fetch!(opts, :address)
    options = [plug: __MODULE__, scheme: :http, ip: ip, port: port, startup_log: false]
    Supervisor.child_spec({Bandit, options}, id: __MODULE__)
  end

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(%{method: "GET", path_info: ["health"]} = conn, _opts), do: text(conn, 200, "ok\n")

  def call(%{method: "GET", path_info: ["ready"]} = conn, _opts) do
    if database?(),
      do: text(conn, 200, "ok\n"),
      else: text(conn, 503, "the database does not answer\n")
  end

  def call(%{method: "GET", path_info: ["metrics"]} = conn, _opts) do
    text(conn, 200, Metrics.scrape())
  end

  def call(conn, _opts), do: text(conn, 404, "not found\n")

  defp text(conn, status, body) do
    conn |> put_resp_content_type("text/plain") |> send_resp(status, body)
  end

  defp database? do
    match?({:ok, _result}, Repo.query("SELECT 1", [], timeout: @database_timeout))
  rescue
    # The connection is not there at all.
    _error -> false
  catch
    :exit, _reason -> false
  end
end
