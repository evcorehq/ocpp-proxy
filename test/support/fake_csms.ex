defmodule OcppProxy.Test.FakeCsms do
  @moduledoc """
  A CSMS on a real socket that does what a test tells it.

  It sends these messages to the process that starts it, where `tag` is the
  option `:tag` (`:csms` by default):

  - `{tag, :connected, conn, %{path: path, headers: headers}}`
  - `{tag, :text, conn, text}`
  - `{tag, :closed, conn, reason}`

  `conn` is the process of one connection. `push/2`, `close/3` and `drop/1`
  act on it.
  """

  @behaviour WebSock

  @doc """
  Starts the CSMS below the test supervisor.

  Options:

  - `:tag`: see the module documentation;
  - `:status`: refuses every connection with this HTTP status;
  - `:subprotocol`: the one that it picks, or `nil` for none. By default it
    picks the first one offered;
  - `:compress`: turns compression on;
  - `:greeting`: a list of texts that it sends as soon as it accepts;
  - `:reply`: a function that gets a text and returns a list of answers;
  - `:tls`: the result of `Certificates.create/2`;
  - `:port`: a fixed port, to start again where another one stopped.
  """
  def start(opts \\ []) do
    {tls, opts} = Keyword.pop(opts, :tls)
    {port, opts} = Keyword.pop(opts, :port, 0)
    config = Map.merge(%{tag: :csms, test: self()}, Map.new(opts))
    id = make_ref()

    transport =
      if tls, do: [scheme: :https, certfile: tls.cert, keyfile: tls.key], else: [scheme: :http]

    options = [
      plug: {__MODULE__.Endpoint, config},
      port: port,
      ip: :loopback,
      startup_log: false,
      websocket_options: [max_inflate_ratio: 1_100]
    ]

    spec = Supervisor.child_spec({Bandit, transport ++ options}, id: id)
    server = ExUnit.Callbacks.start_supervised!(spec)
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

    scheme = if tls, do: "wss", else: "ws"
    %{id: id, port: port, url: "#{scheme}://localhost:#{port}/ocpp"}
  end

  @doc "Stops the CSMS and all its connections."
  def stop(csms), do: ExUnit.Callbacks.stop_supervised!(csms.id)

  def push(conn, text) do
    send(conn, {:push, text})
    :ok
  end

  def close(conn, code, reason \\ "") do
    send(conn, {:close, code, reason})
    :ok
  end

  @doc "Ends the connection without a close frame, as a lost network does."
  def drop(conn), do: Process.exit(conn, :kill)

  @impl WebSock
  def init(config) do
    send(config.test, {config.tag, :connected, self(), config.request})
    push = config |> Map.get(:greeting, []) |> Enum.map(&{:text, &1})
    {:push, push, config}
  end

  @impl WebSock
  def handle_in({text, opcode: :text}, config) do
    send(config.test, {config.tag, :text, self(), text})

    case config do
      %{reply: reply} -> {:push, Enum.map(reply.(text), &{:text, &1}), config}
      _config -> {:ok, config}
    end
  end

  @impl WebSock
  def handle_info({:push, text}, config), do: {:push, {:text, text}, config}

  def handle_info({:close, code, reason}, config) do
    {:stop, :normal, {code, reason}, config}
  end

  @impl WebSock
  def terminate(reason, config), do: send(config.test, {config.tag, :closed, self(), reason})

  defmodule Endpoint do
    @moduledoc false

    @behaviour Plug

    alias OcppProxy.Test.FakeCsms
    alias Plug.Conn

    @impl Plug
    def init(config), do: config

    @impl Plug
    def call(conn, %{status: status}), do: Conn.send_resp(conn, status, "")

    def call(conn, config) do
      offered =
        conn
        |> Conn.get_req_header("sec-websocket-protocol")
        |> Enum.flat_map(&Conn.Utils.list/1)

      conn =
        case Map.get(config, :subprotocol, List.first(offered)) do
          nil -> conn
          name -> Conn.put_resp_header(conn, "sec-websocket-protocol", name)
        end

      request = %{path: conn.request_path, headers: conn.req_headers}

      opts = [compress: Map.get(config, :compress, false), timeout: :infinity]
      WebSockAdapter.upgrade(conn, FakeCsms, Map.put(config, :request, request), opts)
    end
  end
end
