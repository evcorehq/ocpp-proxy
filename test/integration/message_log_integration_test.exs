defmodule OcppProxy.MessageLogIntegrationTest do
  use ExUnit.Case, async: false

  alias OcppProxy.{MessageLog, Repo}
  alias OcppProxy.Test.Database

  @moduletag capture_log: true

  setup_all do
    %{server: Database.start_server()}
  end

  setup %{server: server} do
    %{url: Database.create(server)}
  end

  defp start(url, opts \\ []) do
    start_supervised!({Repo, url: url}, restart: :temporary)
    start_supervised!({MessageLog, opts})
  end

  defp entry(sequence, fields \\ []) do
    Map.merge(
      %{
        session_id: "6c3a4d6e-8f8c-4a55-9d1c-0d3f5f1c2b3a",
        sequence: sequence,
        station_identity: "CP1",
        sender: "station",
        receiver: "main",
        subprotocol: "ocpp1.6",
        frame: ~s([2,"#{sequence}","Heartbeat",{}]),
        recorded_at: DateTime.utc_now()
      },
      Map.new(fields)
    )
  end

  # Waits until the log wrote or dropped every entry.
  defp settle(deadline \\ 5000) do
    cond do
      MessageLog.stats().waiting == 0 -> :ok
      deadline <= 0 -> flunk("the log still has entries: #{inspect(MessageLog.stats())}")
      true -> Process.sleep(20) && settle(deadline - 20)
    end
  end

  defp rows(columns) do
    Repo.query!("SELECT #{columns} FROM ocpp_proxy_messages ORDER BY session_id, sequence").rows
  end

  test "stores every message once and in order", %{url: url} do
    start(url)
    for sequence <- 1..1200, do: assert(MessageLog.record(entry(sequence)) == :ok)
    # The writer may repeat a batch after a lost connection.
    MessageLog.record(entry(7))
    settle()
    assert rows("sequence") == Enum.map(1..1200, &[&1])
  end

  test "stores what the envelope says", %{url: url} do
    start(url)
    MessageLog.record(entry(1, sender: "main", receiver: "station"))
    MessageLog.record(entry(2, frame: ~s([3,"abc",{}])))
    settle()

    assert rows(
             "station_identity, sender, receiver, subprotocol, parsed, type, message_id, action"
           ) ==
             [
               ["CP1", "main", "station", "ocpp1.6", true, "call", "1", "Heartbeat"],
               ["CP1", "station", "main", "ocpp1.6", true, "call_result", "abc", nil]
             ]
  end

  test "stores a message that is not OCPP-J", %{url: url} do
    start(url)
    MessageLog.record(entry(1, frame: "hello"))
    settle()
    assert rows("frame, parsed, type") == [["hello", false, nil]]
  end

  test "stores no password", %{url: url} do
    start(url)
    frame = ~s([2,"1","ChangeConfiguration",{"key":"AuthorizationKey","value":"secret"}])
    MessageLog.record(entry(1, frame: frame))
    settle()
    assert [[stored]] = rows("frame")
    refute stored =~ "secret"
    assert stored =~ "***"
  end

  # PostgreSQL refuses the character NUL in a text.
  test "one bad message does not stop the others", %{url: url} do
    start(url)
    MessageLog.record(entry(1))
    MessageLog.record(entry(2, frame: "\0", station_identity: "CP\0"))
    MessageLog.record(entry(3, frame: ~s([2,"\\u0000","\\u0000",{}])))
    MessageLog.record(entry(4, session_id: "not a UUID"))
    MessageLog.record(entry(5))
    settle()
    assert rows("sequence") == [[1], [2], [3], [5]]
    assert MessageLog.stats().dropped == 1
  end

  test "keeps the messages while the database is down", %{url: url, server: server} do
    start(url)
    MessageLog.record(entry(1))
    settle()

    {:ok, _output} = docker(["pause", server.container.container_id])
    for sequence <- 2..1000, do: MessageLog.record(entry(sequence))
    assert MessageLog.stats().waiting > 0
    {:ok, _output} = docker(["unpause", server.container.container_id])

    settle(20_000)
    assert length(rows("sequence")) == 1000
    assert MessageLog.stats().dropped == 0
  end

  test "starts without a database, and drops what does not fit" do
    start("postgres://u:p@localhost:1/none", max_waiting: 10)
    for sequence <- 1..25, do: assert(MessageLog.record(entry(sequence)) == :ok)
    assert MessageLog.stats() == %{waiting: 10, dropped: 15}
  end

  test "drops what is too big to wait for the database" do
    size = byte_size(entry(1).frame)
    start("postgres://u:p@localhost:1/none", max_waiting_bytes: 3 * size)
    for sequence <- 1..5, do: MessageLog.record(entry(sequence))
    assert MessageLog.stats() == %{waiting: 3, dropped: 2}
  end

  test "writes what waits when it stops", %{url: url} do
    start(url)
    for sequence <- 1..10, do: MessageLog.record(entry(sequence))
    :ok = stop_supervised(MessageLog)
    assert length(rows("sequence")) == 10
  end

  test "deletes the messages older than the retention time", %{url: url} do
    start(url, retention_days: 30)
    old = DateTime.add(DateTime.utc_now(), -31, :day)
    MessageLog.record(entry(1, recorded_at: old))
    MessageLog.record(entry(2))
    settle()
    assert MessageLog.delete_expired() == 1
    assert rows("sequence") == [[2]]
  end

  test "runs its migrations again without harm", %{url: url} do
    start(url)
    MessageLog.record(entry(1))
    settle()
    :ok = stop_supervised(MessageLog)
    start_supervised!(MessageLog)
    MessageLog.record(entry(2))
    settle()
    assert length(rows("sequence")) == 2
  end

  defp docker(args) do
    case System.cmd("docker", args, stderr_to_stdout: true) do
      {output, 0} -> {:ok, output}
      {output, _status} -> {:error, output}
    end
  end
end
