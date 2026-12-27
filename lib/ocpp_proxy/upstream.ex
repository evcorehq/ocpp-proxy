defmodule OcppProxy.Upstream do
  @moduledoc """
  The WebSocket connection from the proxy to one CSMS, for one station.

  The process that starts it is its owner and gets these messages, where
  `upstream` is the pid of the connection:

  - `{:upstream, upstream, {:open, subprotocol | nil}}`: the CSMS accepted;
  - `{:upstream, upstream, {:refused, http_status}}`: the CSMS refused;
  - `{:upstream, upstream, {:unreachable, reason}}`: there was no answer;
  - `{:upstream, upstream, {:text, text}}`: a message from the CSMS;
  - `{:upstream, upstream, {:closed, code, reason}}`: the connection ended.

  After `:refused`, `:unreachable` and `:closed` the process ends. It does not
  connect again. When the owner ends, the connection closes.
  """

  use GenServer, restart: :temporary

  alias Mint.WebSocket
  alias Mint.WebSocket.PerMessageDeflate
  alias OcppProxy.{CloseCode, CrashReport}

  @connect_timeout 10_000
  @ping_interval 30_000
  # A connection without any sign of life after two pings is lost.
  @missed_pings 2
  @close_timeout 2_000

  @type option ::
          {:owner, pid()}
          | {:url, String.t()}
          | {:identity, String.t()}
          | {:subprotocols, [String.t()]}
          | {:authorization, String.t() | nil}
          | {:ca_file, Path.t() | nil}
          | {:connect_timeout, pos_integer()}
          | {:ping_interval, pos_integer()}

  @doc """
  Starts to connect. `:identity` is the last segment of the path as the station
  sent it, still percent-encoded (OCPP-J 1.6 section 3.1.1).
  """
  @spec start_link([option()]) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, Map.new(opts))

  @doc "Sends one message to the CSMS, unchanged."
  @spec send_text(pid(), binary()) :: :ok
  def send_text(upstream, text), do: GenServer.cast(upstream, {:send, text})

  @doc "Closes the connection. The owner gets no message about it."
  @spec close(pid(), non_neg_integer(), binary()) :: :ok
  def close(upstream, code, reason), do: GenServer.cast(upstream, {:close, code, reason})

  @impl GenServer
  def init(opts) do
    Process.flag(:trap_exit, true)

    state = %{
      opts: opts,
      owner: opts.owner,
      phase: :handshake,
      conn: nil,
      ref: nil,
      websocket: nil,
      status: nil,
      headers: [],
      unanswered_pings: 0
    }

    {:ok, state, {:continue, :connect}}
  end

  # The login of the station must not get into a crash report.
  @impl GenServer
  def format_status(status), do: CrashReport.hide(status)

  @impl GenServer
  def handle_continue(:connect, %{opts: opts} = state) do
    timeout = Map.get(opts, :connect_timeout, @connect_timeout)
    deadline = System.monotonic_time(:millisecond) + timeout
    uri = URI.parse(opts.url)

    with {:ok, conn} <- connect(uri, opts, timeout),
         {:ok, conn, ref} <- upgrade(uri, conn, opts) do
      Process.send_after(self(), :handshake_timeout, deadline, abs: true)
      {:noreply, %{state | conn: conn, ref: ref}}
    else
      {:error, error} -> unreachable(error, state)
      {:error, conn, error} -> unreachable(error, %{state | conn: conn})
    end
  end

  @impl GenServer
  def handle_cast({:send, text}, %{phase: :open} = state), do: push({:text, text}, state)

  def handle_cast({:close, code, reason}, %{phase: :open} = state) do
    Process.send_after(self(), :close_timeout, @close_timeout)
    push({:close, CloseCode.sendable(code), reason}, %{state | phase: :closing})
  end

  def handle_cast({:close, _code, _reason}, %{phase: :handshake} = state) do
    {:stop, :normal, state}
  end

  def handle_cast(_message, state), do: {:noreply, state}

  @impl GenServer
  def handle_info(:handshake_timeout, %{phase: :handshake} = state) do
    unreachable(:timeout, state)
  end

  def handle_info(:handshake_timeout, state), do: {:noreply, state}
  def handle_info(:close_timeout, state), do: {:stop, :normal, state}

  def handle_info(:ping, %{phase: :open, unanswered_pings: @missed_pings} = state) do
    closed(1006, :ping_timeout, state)
  end

  def handle_info(:ping, %{phase: :open} = state) do
    schedule_ping(state)
    push({:ping, ""}, %{state | unanswered_pings: state.unanswered_pings + 1})
  end

  def handle_info(:ping, state), do: {:noreply, state}

  def handle_info({:EXIT, owner, _reason}, %{owner: owner} = state) do
    handle_cast({:close, 1001, ""}, state)
  end

  def handle_info(message, state) do
    case WebSocket.stream(state.conn, message) do
      {:ok, conn, responses} -> handle_responses(responses, %{state | conn: conn})
      {:error, conn, error, _responses} -> lost(error, %{state | conn: conn})
      :unknown -> {:noreply, state}
    end
  end

  @impl GenServer
  def terminate(_reason, %{conn: nil}), do: :ok

  def terminate(_reason, %{conn: conn}) do
    {:ok, _conn} = Mint.HTTP.close(conn)
    :ok
  end

  defp connect(uri, opts, timeout) do
    {scheme, transport_opts} =
      case uri.scheme do
        "ws" -> {:http, []}
        "wss" -> {:https, tls_opts(Map.get(opts, :ca_file))}
      end

    Mint.HTTP.connect(scheme, uri.host, uri.port || default_port(scheme),
      protocols: [:http1],
      transport_opts: [timeout: timeout] ++ transport_opts
    )
  end

  # OCPP 1.6 Security Whitepaper and OCPP 2.0.1 Part 2 section A.1.3 (security
  # profile 2): TLS 1.2 or later. Mint checks the chain and the host name.
  defp tls_opts(ca_file) do
    cas = if ca_file, do: [cacertfile: ca_file], else: [cacerts: :public_key.cacerts_get()]
    [versions: [:"tlsv1.3", :"tlsv1.2"], verify: :verify_peer, log_level: :none] ++ cas
  end

  defp default_port(:http), do: 80
  defp default_port(:https), do: 443

  defp upgrade(uri, conn, opts) do
    scheme = if uri.scheme == "wss", do: :wss, else: :ws
    path = String.trim_trailing(uri.path || "", "/") <> "/" <> opts.identity

    subprotocols =
      case opts.subprotocols do
        [] -> []
        names -> [{"sec-websocket-protocol", Enum.join(names, ", ")}]
      end

    authorization =
      case Map.get(opts, :authorization) do
        nil -> []
        value -> [{"authorization", value}]
      end

    WebSocket.upgrade(scheme, conn, path, subprotocols ++ authorization,
      extensions: [PerMessageDeflate]
    )
  end

  defp handle_responses([], state), do: {:noreply, state}

  defp handle_responses([response | rest], state) do
    case handle_response(response, state) do
      {:noreply, state} -> handle_responses(rest, state)
      {:stop, _reason, _state} = stop -> stop
    end
  end

  defp handle_response({:status, ref, status}, %{ref: ref} = state) do
    {:noreply, %{state | status: status}}
  end

  # The first messages of the CSMS can arrive in the same packet as the
  # headers. They come before the end of the response, so do not wait for it.
  defp handle_response({:headers, ref, headers}, %{ref: ref, phase: :handshake} = state) do
    if state.status == 101 do
      open(%{state | headers: headers})
    else
      tell({:refused, state.status}, state)
      {:stop, :normal, state}
    end
  end

  defp handle_response({:data, ref, data}, %{ref: ref, websocket: websocket} = state)
       when websocket != nil do
    case WebSocket.decode(websocket, data) do
      {:ok, websocket, frames} ->
        handle_frames(frames, %{state | websocket: websocket, unanswered_pings: 0})

      {:error, websocket, error} ->
        lost(error, %{state | websocket: websocket})
    end
  end

  defp handle_response(_response, state), do: {:noreply, state}

  defp open(state) do
    subprotocol = subprotocol(state.headers)

    if subprotocol == nil or subprotocol in state.opts.subprotocols do
      open(subprotocol, state)
    else
      unreachable(:bad_subprotocol, state)
    end
  end

  defp open(subprotocol, state) do
    case WebSocket.new(state.conn, state.ref, state.status, state.headers) do
      {:ok, conn, websocket} ->
        state = %{state | conn: conn, websocket: websocket, phase: :open}
        schedule_ping(state)
        tell({:open, subprotocol}, state)
        {:noreply, state}

      {:error, conn, error} ->
        unreachable(error, %{state | conn: conn})
    end
  end

  defp subprotocol(headers) do
    Enum.find_value(headers, fn {name, value} ->
      if String.downcase(name) == "sec-websocket-protocol", do: String.trim(value)
    end)
  end

  defp handle_frames([], state), do: {:noreply, state}

  defp handle_frames([frame | rest], state) do
    case handle_frame(frame, state) do
      {:noreply, state} -> handle_frames(rest, state)
      {:stop, _reason, _state} = stop -> stop
    end
  end

  defp handle_frame({:text, text}, %{phase: :open} = state) do
    tell({:text, text}, state)
    {:noreply, state}
  end

  defp handle_frame({:ping, data}, state), do: push({:pong, data}, state)
  defp handle_frame({:close, _code, _reason}, %{phase: :closing} = state), do: stop(state)

  defp handle_frame({:close, code, reason}, state) do
    # RFC 6455 section 5.5.1: answer a close frame with a close frame.
    send_last({:close, CloseCode.sendable(code), ""}, state)
    closed(code || 1005, reason || "", state)
  end

  # OCPP-J uses text frames only.
  defp handle_frame({:binary, _data}, %{phase: :open} = state) do
    send_last({:close, 1003, ""}, state)
    closed(1003, :binary_message, state)
  end

  defp handle_frame({:error, error}, state), do: lost(error, state)
  defp handle_frame(_frame, state), do: {:noreply, state}

  defp push(frame, state) do
    case WebSocket.encode(state.websocket, frame) do
      {:ok, websocket, data} -> transmit(data, %{state | websocket: websocket})
      {:error, websocket, error} -> lost(error, %{state | websocket: websocket})
    end
  end

  defp transmit(data, state) do
    case WebSocket.stream_request_body(state.conn, state.ref, data) do
      {:ok, conn} -> {:noreply, %{state | conn: conn}}
      {:error, conn, error} -> lost(error, %{state | conn: conn})
    end
  end

  # The connection ends anyway, so an error changes nothing.
  defp send_last(frame, state) do
    case WebSocket.encode(state.websocket, frame) do
      {:ok, _websocket, data} ->
        _result = WebSocket.stream_request_body(state.conn, state.ref, data)
        :ok

      {:error, _websocket, _error} ->
        :ok
    end
  end

  defp lost(error, %{phase: :handshake} = state), do: unreachable(error, state)
  defp lost(_error, %{phase: :closing} = state), do: stop(state)
  defp lost(error, state), do: closed(1006, reason(error), state)

  defp unreachable(error, state) do
    tell({:unreachable, reason(error)}, state)
    stop(state)
  end

  defp closed(code, reason, state) do
    tell({:closed, code, reason}, state)
    stop(state)
  end

  defp stop(state), do: {:stop, :normal, state}

  defp tell(event, state), do: send(state.owner, {:upstream, self(), event})

  defp reason(%Mint.TransportError{reason: reason}), do: reason
  defp reason(error), do: error

  defp schedule_ping(state) do
    Process.send_after(self(), :ping, Map.get(state.opts, :ping_interval, @ping_interval))
  end
end
