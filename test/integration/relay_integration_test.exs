defmodule OcppProxy.RelayIntegrationTest do
  use ExUnit.Case, async: false

  alias OcppProxy.{Listener, MessageLog, Repo}
  alias OcppProxy.Test.{Database, FakeCsms, FakeStation}

  @moduletag capture_log: true

  setup_all do
    %{server: Database.start_server()}
  end

  setup %{server: server} do
    start_supervised!({Repo, url: Database.create(server)}, restart: :temporary)
    start_supervised!(MessageLog)
    csms = FakeCsms.start()

    listener =
      start_supervised!(
        {Listener, main: %{url: csms.url, ca_file: nil}, address: {{127, 0, 0, 1}, 0}}
      )

    station = FakeStation.start(port: Listener.port(listener), path: "/ocpp/CP%201")
    assert_receive {:csms, :connected, conn, _request}
    assert_receive {:station, ^station, {:open, _headers}}
    %{station: station, conn: conn}
  end

  defp exchange(%{station: station, conn: conn}, numbers) do
    for number <- numbers do
      request = ~s([2,"#{number}","Heartbeat",{}])
      answer = ~s([3,"#{number}",{}])
      FakeStation.send_text(station, request)
      assert_receive {:csms, :text, ^conn, ^request}
      FakeCsms.push(conn, answer)
      assert_receive {:station, ^station, {:text, ^answer}}
    end
  end

  test "every message of a session is stored once and in order", context do
    exchange(context, 1..100)
    :ok = stop_supervised(MessageLog)

    rows =
      Repo.query!("""
      SELECT sequence, station_identity, sender, receiver, subprotocol, frame
      FROM ocpp_proxy_messages ORDER BY sequence
      """).rows

    assert length(rows) == 200
    assert Enum.map(rows, &hd/1) == Enum.to_list(1..200)

    assert Enum.take(rows, 2) == [
             [1, "CP 1", "station", "main", "ocpp1.6", ~s([2,"1","Heartbeat",{}])],
             [2, "CP 1", "main", "station", "ocpp1.6", ~s([3,"1",{}])]
           ]
  end

  test "the proxy is ready", _context do
    conn = OcppProxy.Admin.call(Plug.Test.conn(:get, "/ready"), [])
    assert {conn.status, conn.resp_body} == {200, "ok\n"}
  end

  test "messages still pass when the database is down", context do
    %{server: %{container: %{container_id: id}}} = context
    {_output, 0} = System.cmd("docker", ["pause", id])
    exchange(context, 1..500)
    assert MessageLog.stats() == %{waiting: 1000, dropped: 0}
    {_output, 0} = System.cmd("docker", ["unpause", id])
  end
end
