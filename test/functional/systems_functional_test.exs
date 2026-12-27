defmodule OcppProxy.SystemsFunctionalTest do
  use ExUnit.Case, async: true

  alias OcppProxy.{Listener, Session, System}
  alias OcppProxy.Test.{FakeCsms, FakeStation}

  @moduletag capture_log: true

  # A station with a main CSMS and the system "support". No takeover, so no database.
  defp start(system, opts \\ []) do
    main = FakeCsms.start(tag: :main)
    support = FakeCsms.start([tag: :support] ++ opts)
    system = struct!(%System{name: "support", url: support.url}, system)

    listener =
      start_supervised!(
        {Listener,
         main: %{url: main.url, ca_file: nil}, systems: [system], address: {{127, 0, 0, 1}, 0}}
      )

    identity = "%20#{Elixir.System.unique_integer([:positive])}"
    path = "/ocpp/CP" <> identity
    port = Listener.port(listener)
    station = FakeStation.start(port: port, path: path, authorization: "Basic c2VjcmV0")
    assert_receive {:main, :connected, main_conn, _request}
    assert_receive {:station, ^station, {:open, _headers}}
    [{session, _rank}] = Registry.lookup(OcppProxy.SessionRegistry, URI.decode("CP" <> identity))

    %{
      station: station,
      main: main_conn,
      path: path,
      port: port,
      support: support,
      session: session
    }
  end

  defp start_with_support(system \\ []) do
    test = start(system)
    assert_receive {:support, :connected, conn, request}
    # The session can use the connection after the first message on it.
    FakeCsms.push(conn, ~s([2,"c0","Unknown",{}]))
    assert_receive {:support, :text, ^conn, ~s([4,"c0") <> _rest}
    Map.merge(test, %{support_conn: conn, request: request, support: test.support})
  end

  test "the other system gets the same identity and version, and no password" do
    test = start_with_support()
    assert test.request.path == test.path
    headers = Map.new(test.request.headers)
    assert headers["sec-websocket-protocol"] == "ocpp1.6"
    refute is_map_key(headers, "authorization")
  end

  test "the other system can have its own password" do
    test = start_with_support(password: "pw")
    "Basic " <> login = Map.new(test.request.headers)["authorization"]
    "/ocpp/" <> identity = URI.decode(test.path)
    assert Base.decode64!(login) == identity <> ":pw"
  end

  test "both systems get the messages, and the station one answer" do
    %{station: station, main: main, support_conn: support} = start_with_support()
    text = ~s([2,"1","Heartbeat",{}])
    FakeStation.send_text(station, text)
    assert_receive {:main, :text, ^main, ^text}
    assert_receive {:support, :text, ^support, ^text}

    FakeCsms.push(support, ~s([3,"1",{"currentTime":"support"}]))
    FakeCsms.push(main, ~s([3,"1",{"currentTime":"main"}]))
    assert_receive {:station, ^station, {:text, ~s([3,"1",{"currentTime":"main"}])}}
    refute_receive {:station, ^station, {:text, _text}}, 50
  end

  test "a command that is allowed reaches the station, and another one does not" do
    %{station: station, support_conn: support} = start_with_support(commands: ["Reset"])
    FakeCsms.push(support, ~s([2,"c1","ClearCache",{}]))
    assert_receive {:support, :text, ^support, ~s([4,"c1","SecurityError") <> _rest}

    FakeCsms.push(support, ~s([2,"c2","Reset",{"type":"Soft"}]))
    assert_receive {:station, ^station, {:text, command}}
    assert [2, id, "Reset", %{"type" => "Soft"}] = JSON.decode!(command)
    FakeStation.send_text(station, ~s([3,"#{id}",{"status":"Accepted"}]))
    assert_receive {:support, :text, ^support, ~s([3,"c2",{"status":"Accepted"}])}
    refute_receive {:main, :text, _conn, _text}, 50
  end

  test "a system that refuses the station changes nothing for the station" do
    %{station: station, main: main} = start([], status: 401)
    FakeStation.send_text(station, ~s([2,"1","Heartbeat",{}]))
    assert_receive {:main, :text, ^main, _text}
  end

  test "the proxy connects to a lost system again" do
    test = start_with_support()
    FakeCsms.drop(test.support_conn)
    assert_receive {:support, :connected, _conn, _request}, 3_000
    refute_received {:station, _station, {:closed, _code}}
  end

  test "the connections end with the station" do
    %{station: station, support_conn: support, main: main} = start_with_support()
    FakeStation.drop(station)
    assert_receive {:support, :closed, ^support, _reason}
    assert_receive {:main, :closed, ^main, _reason}
  end

  test "the status names the systems" do
    %{path: "/ocpp/" <> identity} = start_with_support()
    [{session, _rank}] = Registry.lookup(OcppProxy.SessionRegistry, URI.decode(identity))
    status = Session.status(session)
    assert %{control: "main", version: "ocpp1.6", systems: [main, support]} = status
    assert %{name: "main", connected: true} = main
    assert %{name: "support", connected: true, waiting: 0} = support
  end

  test "a replaced connection leaves the CSMS at once, also when the station is gone" do
    test = start_with_support()
    # The network of the station is gone: it answers nothing, not even a close.
    :sys.suspend(test.station)
    port = test.port
    second = FakeStation.start(port: port, path: test.path)
    assert_receive {:station, ^second, {:open, _headers}}
    assert_receive {:main, :closed, main_conn, _reason}
    assert main_conn == test.main
    assert_receive {:support, :closed, support_conn, _reason}
    assert support_conn == test.support_conn

    # Only the new connection stays, and nobody connects a third time.
    assert_receive {:main, :connected, _conn, _request}
    refute_receive {:main, :connected, _conn, _request}, 1_500
  end

  test "a station that sends without end is closed" do
    %{station: station, session: session} = start([])
    :sys.suspend(session)
    for _count <- 1..1_100, do: FakeStation.send_text(station, ~s([2,"1","Heartbeat",{}]))
    assert_receive {:station, ^station, {:closed, 1008}}, 5_000
  end

  test "a crash report shows no password" do
    test = start(password: "topsecret")

    for process <- [test.session | linked(test.session)] do
      refute inspect(:sys.get_status(process), limit: :infinity) =~ ~r/c2VjcmV0|topsecret/
    end
  end

  defp linked(process) do
    {:links, links} = Process.info(process, :links)
    # The supervisor of the sessions is linked too.
    links -- [Process.whereis(OcppProxy.SessionSupervisor)]
  end
end
