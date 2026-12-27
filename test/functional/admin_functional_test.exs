defmodule OcppProxy.AdminFunctionalTest do
  use ExUnit.Case, async: false

  alias OcppProxy.{Admin, Listener, Metrics}
  alias OcppProxy.Test.{FakeCsms, FakeStation}

  @moduletag capture_log: true

  setup_all do
    {:ok, _apps} = Application.ensure_all_started(:inets)
    :ok
  end

  setup do
    start_supervised!({Metrics, collect_time: 50})
    admin = start_supervised!({Admin, address: {{127, 0, 0, 1}, 0}})
    %{admin: Listener.port(admin)}
  end

  defp get(port, path) do
    {:ok, {{_version, status, _text}, _headers, body}} =
      :httpc.request(:get, {~c"http://localhost:#{port}#{path}", []}, [], body_format: :binary)

    {status, body}
  end

  test "is healthy while it runs", %{admin: admin} do
    assert get(admin, "/health") == {200, "ok\n"}
  end

  test "is not ready without a database", %{admin: admin} do
    assert get(admin, "/ready") == {503, "the database does not answer\n"}
  end

  test "lists the stations, and says that the database is missing", %{admin: admin} do
    assert {200, body} = get(admin, "/stations")
    assert %{"stations" => stations} = JSON.decode!(body)
    assert is_list(stations)
    assert {503, _body} = get(admin, "/not-reconciled")
  end

  # The library keeps each measurement until somebody asks for the metrics.
  test "the measurements do not pile up when nobody asks", %{admin: admin} do
    for _count <- 1..100, do: Metrics.answered("main", "Heartbeat", 5)
    table = TelemetryMetricsPrometheus.Core.Registry.config(Metrics).dist_table_id
    Process.sleep(200)
    assert :ets.info(table, :size) == 0
    assert {200, text} = get(admin, "/metrics")
    assert text =~ ~r/ocpp_proxy_answer_seconds_count{.*Heartbeat.*} 100/
  end

  test "knows no other page", %{admin: admin} do
    assert {404, _body} = get(admin, "/ocpp/CP1")
  end

  test "counts messages, stations and refusals, and names no station", %{admin: admin} do
    csms = FakeCsms.start()
    listener = start_supervised!({Listener, main: main(csms), address: {{127, 0, 0, 1}, 0}})
    station = FakeStation.start(port: Listener.port(listener), path: "/ocpp/SECRET-CP-7")
    assert_receive {:csms, :connected, conn, _request}
    assert_receive {:station, ^station, {:open, _headers}}

    FakeStation.send_text(station, ~s([2,"1","Heartbeat",{}]))
    FakeStation.send_text(station, ~s([2,"2","SECRET-CP-7",{}]))
    FakeStation.send_text(station, "hello")
    for _text <- 1..3, do: assert_receive({:csms, :text, ^conn, _text})
    FakeCsms.push(conn, ~s([3,"1",{}]))
    assert_receive {:station, ^station, {:text, _text}}

    refusing = FakeCsms.start(status: 401)
    options = [main: main(refusing), address: {{127, 0, 0, 1}, 0}]
    other = start_supervised!({Listener, options}, id: :other)
    refused = FakeStation.start(port: Listener.port(other), path: "/ocpp/CP8")
    assert_receive {:station, ^refused, {:refused, 401}}

    {200, metrics} = get(admin, "/metrics")
    lines = String.split(metrics, "\n")

    for line <- [
          ~s(ocpp_proxy_messages_total{action="Heartbeat",sender="station",type="call"} 1),
          ~s(ocpp_proxy_messages_total{action="other",sender="station",type="call"} 1),
          ~s(ocpp_proxy_messages_total{action="",sender="station",type="invalid"} 1),
          ~s(ocpp_proxy_messages_total{action="",sender="main",type="call_result"} 1),
          ~s(ocpp_proxy_csms_connections_total{csms="main",event="open"} 1),
          ~s(ocpp_proxy_csms_connections_total{csms="main",event="refused"} 1)
        ] do
      assert line in lines, "no line #{line} in\n#{metrics}"
    end

    assert metrics =~ ~r/^ocpp_proxy_stations [1-9]/m
    assert metrics =~ ~r/^ocpp_proxy_log_waiting \d+$/m
    assert metrics =~ ~r/^ocpp_proxy_log_dropped \d+$/m
    refute metrics =~ "SECRET"
  end

  defp main(csms), do: %{url: csms.url, ca_file: nil}
end
