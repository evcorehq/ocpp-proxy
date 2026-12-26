defmodule OcppProxy.Test.FakeStation do
  @moduledoc """
  A station on a real socket that does what a test tells it.

  It sends these messages to the process that starts it:

  - `{:station, station, {:open, headers}}`
  - `{:station, station, {:refused, http_status}}`
  - `{:station, station, {:text, text}}`
  - `{:station, station, {:closed, code}}`, with 1006 for a lost connection
  """

  use GenServer, restart: :temporary

  alias Mint.WebSocket

  @doc """
  Connects. Options: `:port`, `:path`, `:subprotocols`, `:authorization`,
  `:tls` (TLS options, for `wss`), `:compress` and `:silent`, which leaves
  pings without an answer.
  """
  def start(opts) do
    {:ok, station} = GenServer.start(__MODULE__, Map.new([test: self()] ++ opts))
    ExUnit.Callbacks.on_exit(fn -> Process.exit(station, :kill) end)
    station
  end

  def send_text(station, text), do: send_frame(station, {:text, text})
  def send_frame(station, frame), do: GenServer.cast(station, {:frame, frame})
  def drop(station), do: Process.exit(station, :kill)

  @impl GenServer
  def init(opts), do: {:ok, %{opts: opts, websocket: nil, status: nil}, {:continue, :connect}}

  @impl GenServer
  def handle_continue(:connect, %{opts: opts} = state) do
    {http, ws} = if opts[:tls], do: {:https, :wss}, else: {:http, :ws}
    transport = Map.get(opts, :tls) || []

    subprotocols =
      case Map.get(opts, :subprotocols, ["ocpp1.6"]) do
        [] -> []
        names -> [{"sec-websocket-protocol", Enum.join(names, ", ")}]
      end

    login = if opts[:authorization], do: [{"authorization", opts.authorization}], else: []
    extensions = if opts[:compress], do: [WebSocket.PerMessageDeflate], else: []

    with {:ok, conn} <-
           Mint.HTTP.connect(http, "localhost", opts.port,
             protocols: [:http1],
             transport_opts: transport
           ),
         {:ok, conn, ref} <-
           WebSocket.upgrade(ws, conn, opts.path, subprotocols ++ login, extensions: extensions) do
      {:noreply, Map.merge(state, %{conn: conn, ref: ref})}
    else
      {:error, error} -> stop({:failed, error}, state)
    end
  end

  @impl GenServer
  def handle_cast({:frame, frame}, state) do
    {:ok, websocket, data} = WebSocket.encode(state.websocket, frame)

    case WebSocket.stream_request_body(state.conn, state.ref, data) do
      {:ok, conn} -> {:noreply, %{state | conn: conn, websocket: websocket}}
      {:error, conn, _error} -> {:noreply, %{state | conn: conn, websocket: websocket}}
    end
  end

  @impl GenServer
  def handle_info(message, state) do
    case WebSocket.stream(state.conn, message) do
      {:ok, conn, responses} -> handle(responses, %{state | conn: conn})
      {:error, _conn, _error, _responses} -> stop({:closed, 1006}, state)
      :unknown -> {:noreply, state}
    end
  end

  defp handle([], state), do: {:noreply, state}

  defp handle([{:status, _ref, status} | rest], state),
    do: handle(rest, %{state | status: status})

  defp handle([{:headers, _ref, headers} | rest], %{status: 101} = state) do
    {:ok, conn, websocket} = WebSocket.new(state.conn, state.ref, 101, headers)
    tell({:open, Map.new(headers)}, state)
    handle(rest, %{state | conn: conn, websocket: websocket})
  end

  defp handle([{:headers, _ref, _headers} | _rest], state) do
    stop({:refused, state.status}, state)
  end

  defp handle([{:data, _ref, data} | rest], state) do
    {:ok, websocket, frames} = WebSocket.decode(state.websocket, data)

    case Enum.reduce_while(frames, %{state | websocket: websocket}, &frame/2) do
      {:stop, _reason, _state} = stop -> stop
      state -> handle(rest, state)
    end
  end

  defp handle([_response | rest], state), do: handle(rest, state)

  defp frame({:text, text}, state) do
    tell({:text, text}, state)
    {:cont, state}
  end

  defp frame({:ping, _data}, %{opts: %{silent: true}} = state), do: {:cont, state}

  defp frame({:ping, data}, state) do
    {:noreply, state} = handle_cast({:frame, {:pong, data}}, state)
    {:cont, state}
  end

  defp frame({:close, code, _reason}, state), do: {:halt, stop({:closed, code || 1005}, state)}
  defp frame(_frame, state), do: {:cont, state}

  defp stop(event, state) do
    tell(event, state)
    {:stop, :normal, state}
  end

  defp tell(event, state), do: send(state.opts.test, {:station, self(), event})
end
