defmodule OcppProxy.StationPlug do
  @moduledoc """
  The HTTP handshake with a station.

  The CSMS answers first: the proxy accepts the station only after the main
  CSMS did, with the same subprotocol, and passes a refusal on.
  """

  @behaviour Plug

  import Plug.Conn

  alias OcppProxy.{Session, StationSocket}
  alias Plug.Conn.Utils

  @doc "The largest message that a station may send, in bytes."
  @spec max_message_size() :: pos_integer()
  def max_message_size, do: 1_048_576

  # A compressed message that grows too much ends its connection.
  @max_heap_words 8_000_000

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, opts) do
    identity = conn.request_path |> String.split("/") |> List.last()

    cond do
      not websocket?(conn) ->
        conn |> put_resp_header("upgrade", "websocket") |> send_resp(426, "")

      not valid_identity?(identity) ->
        send_resp(conn, 404, "")

      true ->
        connect(conn, identity, opts)
    end
  end

  defp valid_identity?(identity) do
    identity != "" and not String.match?(identity, ~r/%(?![0-9A-Fa-f]{2})/) and
      String.valid?(URI.decode(identity))
  end

  defp websocket?(conn), do: WebSockAdapter.UpgradeValidation.validate_upgrade(conn) == :ok

  defp connect(conn, identity, opts) do
    facts = %{
      identity: identity,
      subprotocols: subprotocols(conn),
      authorization: conn |> get_req_header("authorization") |> List.first(),
      station: self(),
      main: Keyword.fetch!(opts, :main),
      systems: Keyword.get(opts, :systems, []),
      takeover: Keyword.get(opts, :takeover)
    }

    case Session.start(facts) do
      {:ok, session, subprotocol} -> upgrade(conn, session, subprotocol, opts)
      {:refused, status} when status in 400..599 -> send_resp(conn, status, "")
      {:refused, _status} -> send_resp(conn, 502, "")
      {:unreachable, _reason} -> send_resp(conn, 503, "")
    end
  end

  defp subprotocols(conn) do
    conn |> get_req_header("sec-websocket-protocol") |> Enum.flat_map(&Utils.list/1)
  end

  defp upgrade(conn, session, subprotocol, opts) do
    conn =
      if subprotocol, do: put_resp_header(conn, "sec-websocket-protocol", subprotocol), else: conn

    state = %{
      session: session,
      max_message_size: max_message_size(),
      ping_interval: Keyword.get(opts, :ping_interval, 30_000)
    }

    WebSockAdapter.upgrade(conn, StationSocket, state,
      # OCPP-J 2.0.1 section 3.3 and 2.1 section 3.4: a Local Controller
      # supports compression.
      compress: true,
      # The pings of StationSocket find a lost station. A station that has
      # nothing to say stays connected.
      timeout: :infinity,
      # A frame that is not compressed has the size of the message plus a header.
      max_frame_size: max_message_size() + 16,
      max_heap_size: %{size: @max_heap_words, include_shared_binaries: true}
    )
  end
end
