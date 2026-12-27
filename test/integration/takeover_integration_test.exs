defmodule OcppProxy.TakeoverIntegrationTest do
  use ExUnit.Case, async: false

  alias OcppProxy.{Keeper, Listener, MessageLog, Repo, Store, System}
  alias OcppProxy.Test.{Database, FakeCsms, FakeStation}

  @moduletag capture_log: true

  @rules %{
    check_interval: 100,
    answer_wait: 300,
    failures: 3,
    healthy_time: 400,
    cards: :remembered,
    card_hours: 24
  }

  setup_all do
    %{server: Database.start_server()}
  end

  setup %{server: server} do
    start_supervised!({Repo, url: Database.create(server)}, restart: :temporary)
    start_supervised!(MessageLog)
    wait_until(fn -> table?() end)
    :ok
  end

  defp table? do
    match?({:ok, _result}, Repo.query("SELECT 1 FROM ocpp_proxy_kept_messages", []))
  end

  defp wait_until(fun, tries \\ 100) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("it does not happen")
      true -> Process.sleep(50) && wait_until(fun, tries - 1)
    end
  end

  # A CSMS that answers like a real one and counts its transactions.
  defp csms(tag, opts \\ []) do
    counter = :atomics.new(1, [])
    :atomics.put(counter, 1, Keyword.get(opts, :first, 1) - 1)
    test = self()

    reply = fn text ->
      case JSON.decode!(text) do
        [2, id, action, payload] ->
          send(test, {tag, action, payload})
          [JSON.encode!([3, id, answer(action, payload, counter)])]

        _answer ->
          []
      end
    end

    FakeCsms.start([tag: :"#{tag}_raw", reply: reply] ++ Keyword.take(opts, [:port]))
  end

  defp answer("StartTransaction", _payload, counter) do
    id = :atomics.add_get(counter, 1, 1)
    %{"transactionId" => id, "idTagInfo" => %{"status" => "Accepted"}}
  end

  defp answer("Authorize", %{"idTag" => "BAD"}, _counter) do
    %{"idTagInfo" => %{"status" => "Blocked"}}
  end

  defp answer("Authorize", _payload, _counter), do: %{"idTagInfo" => %{"status" => "Accepted"}}
  defp answer(_action, _payload, _counter), do: %{}

  defp proxy(main, systems \\ []) do
    options = [
      main: %{url: main.url, ca_file: nil},
      systems: systems,
      takeover: @rules,
      address: {{127, 0, 0, 1}, 0}
    ]

    Listener.port(start_supervised!({Listener, options}, id: make_ref()))
  end

  defp station(port, opts \\ []) do
    station = FakeStation.start([port: port, path: "/ocpp/CP1"] ++ opts)
    assert_receive {:station, ^station, {:open, _headers}}
    station
  end

  defp ask(station, action, payload) do
    id = "#{Elixir.System.unique_integer([:positive])}"
    FakeStation.send_text(station, JSON.encode!([2, id, action, payload]))
    assert_receive {:station, ^station, {:text, "[3," <> _rest = text}}, 5_000
    [3, ^id, answer] = JSON.decode!(text)
    answer
  end

  defp control(name) do
    wait_until(fn -> match?([%{control: ^name}], OcppProxy.Sessions.statuses()) end)
  end

  @start %{"connectorId" => 1, "idTag" => "CARD", "meterStart" => 0, "timestamp" => "t"}

  test "a charge during an outage reaches the main CSMS afterwards" do
    main = csms(:main, first: 41)
    station = station(proxy(main))

    assert %{"idTagInfo" => %{"status" => "Accepted"}} =
             ask(station, "Authorize", %{"idTag" => "CARD"})

    assert_receive {:main, "Authorize", _payload}

    FakeCsms.stop(main)
    # The first question waits until the proxy takes control.
    assert %{"currentTime" => _time} = ask(station, "Heartbeat", %{})
    control("proxy")

    assert %{"idTagInfo" => %{"status" => "Accepted"}} =
             ask(station, "Authorize", %{"idTag" => "card"})

    assert %{"idTagInfo" => %{"status" => "Invalid"}} =
             ask(station, "Authorize", %{"idTag" => "NEW"})

    assert %{"transactionId" => id} = ask(station, "StartTransaction", @start)
    ask(station, "MeterValues", %{"connectorId" => 1, "transactionId" => id, "meterValue" => []})
    ask(station, "StopTransaction", %{"transactionId" => id, "meterStop" => 9})
    assert %{waiting: 3, not_reconciled: []} = Store.backlog(10)

    csms(:main, port: main.port, first: 41)
    assert_receive {:main, "StartTransaction", @start}, 3_000
    assert_receive {:main, "MeterValues", %{"transactionId" => 41}}
    assert_receive {:main, "StopTransaction", %{"transactionId" => 41, "meterStop" => 9}}
    control("main")
    wait_until(fn -> Store.backlog(10).waiting == 0 end)
  end

  test "the standby takes over, ends the charge, and gives control back" do
    main = csms(:main, first: 41)
    support = csms(:support, first: 5)

    systems = [
      %System{
        name: "support",
        url: support.url,
        commands: ["RemoteStopTransaction"],
        takeover: true
      }
    ]

    station = station(proxy(main, systems))
    assert %{"transactionId" => 41} = ask(station, "StartTransaction", @start)
    assert_receive {:support_raw, :connected, support_conn, _request}
    assert_receive {:support, "StartTransaction", _payload}

    FakeCsms.stop(main)
    control("support")

    FakeCsms.push(support_conn, ~s([2,"c1","RemoteStopTransaction",{"transactionId":5}]))
    assert_receive {:station, ^station, {:text, ~s([2,) <> _rest = command}}
    assert [2, id, "RemoteStopTransaction", %{"transactionId" => 41}] = JSON.decode!(command)
    FakeStation.send_text(station, ~s([3,"#{id}",{"status":"Accepted"}]))
    assert_receive {:support_raw, :text, _conn, ~s([3,"c1",{"status":"Accepted"}])}

    ask(station, "StopTransaction", %{"transactionId" => 41, "meterStop" => 9})
    assert_receive {:support, "StopTransaction", %{"transactionId" => 5}}

    csms(:main, port: main.port, first: 42)
    assert_receive {:main, "StopTransaction", %{"transactionId" => 41}}, 3_000
    control("main")
  end

  test "a station connects during an outage when the main CSMS accepted it before" do
    main = csms(:main)
    port = proxy(main)
    login = [authorization: "Basic Q1AxOnB3"]
    first = station(port, login)
    ask(first, "Heartbeat", %{})
    wait_until(fn -> Repo.query!("SELECT 1 FROM ocpp_proxy_stations").num_rows == 1 end)
    FakeStation.drop(first)
    FakeCsms.stop(main)

    second = station(port, login)

    assert %{"status" => "Accepted"} =
             ask(second, "BootNotification", %{"chargePointVendor" => "v"})

    assert %{"transactionId" => id} = ask(second, "StartTransaction", @start)
    FakeStation.drop(second)

    # The proxy still knows the charge after the station connects again.
    third = station(port, login)
    ask(third, "StopTransaction", %{"transactionId" => id, "meterStop" => 9})

    for wrong <- [[authorization: "Basic other"], [], [path: "/ocpp/CP2"]] do
      station = FakeStation.start([port: port, path: "/ocpp/CP1"] ++ wrong)
      status = if wrong[:path], do: 503, else: 401
      assert_receive {:station, ^station, {:refused, ^status}}
    end

    csms(:main, port: main.port, first: 7)
    assert_receive {:main, "StartTransaction", @start}, 3_000
    assert_receive {:main, "StopTransaction", %{"transactionId" => 7}}
  end

  test "without a database the station keeps its messages itself", %{server: server} do
    main = csms(:main)
    station = station(proxy(main))
    ask(station, "Heartbeat", %{})
    id = server.container.container_id
    {_output, 0} = Elixir.System.cmd("docker", ["pause", id])
    on_exit(fn -> Elixir.System.cmd("docker", ["unpause", id]) end)

    FakeCsms.stop(main)
    assert_receive {:station, ^station, {:closed, 1011}}, 10_000
    {_output, 0} = Elixir.System.cmd("docker", ["unpause", id])
  end

  test "a charge of an outage ends in the main CSMS, although the store was away", context do
    main = csms(:main)
    port = proxy(main)
    first = station(port)
    ask(first, "Heartbeat", %{})
    ask(first, "Authorize", %{"idTag" => "CARD"})
    wait_until(fn -> Repo.query!("SELECT 1 FROM ocpp_proxy_stations").num_rows == 1 end)
    FakeCsms.stop(main)
    control("proxy")
    assert %{"transactionId" => id} = ask(first, "StartTransaction", @start)
    csms(:main, port: main.port, first: 7)
    assert_receive {:main, "StartTransaction", @start}, 5_000

    wait_until(fn ->
      Repo.query!("SELECT 1 FROM ocpp_proxy_transactions WHERE system_ids ? 'main'").num_rows == 1
    end)

    FakeStation.drop(first)

    container = context.server.container.container_id
    {_output, 0} = Elixir.System.cmd("docker", ["pause", container])
    on_exit(fn -> Elixir.System.cmd("docker", ["unpause", container]) end)
    # The proxy waits two seconds for the store.
    second = FakeStation.start(port: port, path: "/ocpp/CP1")
    assert_receive {:station, ^second, {:open, _headers}}, 5_000
    stop = ~s([2,"e1","StopTransaction",{"transactionId":#{id},"meterStop":9}])
    FakeStation.send_text(second, stop)
    assert_receive {:station, ^second, {:closed, 1011}}, 5_000
    refute_received {:main, "StopTransaction", _payload}
    {_output, 0} = Elixir.System.cmd("docker", ["unpause", container])

    third = station(port)
    wait_until(fn -> match?([_one], OcppProxy.Sessions.statuses()) end)
    ask(third, "StopTransaction", %{"transactionId" => id, "meterStop" => 9})
    assert_receive {:main, "StopTransaction", %{"transactionId" => 7}}, 5_000
  end

  test "a refused message is listed" do
    key = Ecto.UUID.generate()
    text = ~s([2,"s1","StartTransaction",{"idTag":"A"}])
    item = %{id: "s1", action: "StartTransaction", payload: %{"idTag" => "A"}, text: text}
    :ok = Store.keep("CP1", Map.merge(item, %{key: key, attempts: 0}))
    assert %{kept: [%{key: ^key, text: ^text, action: "StartTransaction"}]} = Store.load("CP1")

    :ok = Store.save("CP1", {:not_reconciled, key, "InternalError: no"})
    assert Store.load("CP1").kept == []
    conn = OcppProxy.Admin.call(Plug.Test.conn(:get, "/not-reconciled"), [])

    assert %{"waiting" => 0, "notReconciled" => [%{"station" => "CP1", "message" => ^text}]} =
             JSON.decode!(conn.resp_body)
  end

  test "a change that cannot be stored does not stop the ones after it" do
    keeper = start_supervised!({Keeper, "CP1"})
    bad = %{key: "no uuid", start_ids: [], station_id: 1, ids: %{}, payload: @start}
    :ok = Keeper.save(keeper, {:transaction, bad})

    :ok =
      Keeper.save(keeper, {:transaction, %{bad | key: Ecto.UUID.generate(), ids: %{"main" => 1}}})

    wait_until(fn ->
      match?(%{transactions: [%{ids: %{"main" => 1}, payload: @start}]}, Store.load("CP1"))
    end)
  end

  test "a login is stored as a salted hash" do
    :ok = Store.accept_station("CP1", "ocpp1.6", "Basic c2VjcmV0")
    [[salt, hash]] = Repo.query!("SELECT login_salt, login_hash FROM ocpp_proxy_stations").rows
    assert byte_size(salt) == 16
    refute hash =~ "c2VjcmV0"
    assert Store.admit_station("CP1", ["ocpp1.6"], "Basic c2VjcmV0") == {:ok, "ocpp1.6"}
    assert Store.admit_station("CP1", ["ocpp2.0.1"], "Basic c2VjcmV0") == :refused
    assert Store.admit_station("CP1", ["ocpp1.6"], nil) == :refused
    assert Store.admit_station("CP2", ["ocpp1.6"], nil) == :unknown
  end

  test "a card is remembered until it expires, gets old or is refused" do
    :ok = Store.put_card("a", {:accepted, nil})
    :ok = Store.put_card("b", {:accepted, DateTime.add(DateTime.utc_now(), -1)})
    :ok = Store.put_card("c", {:accepted, DateTime.add(DateTime.utc_now(), 60)})

    assert Enum.map(["a", "b", "c", "d"], &Store.card_accepted?(&1, 24)) == [
             true,
             false,
             true,
             false
           ]

    Repo.query!(
      "UPDATE ocpp_proxy_cards SET accepted_at = now() - interval '25 hours' WHERE card = 'a'"
    )

    refute Store.card_accepted?("a", 24)
    :ok = Store.put_card("c", :refused)
    refute Store.card_accepted?("c", 24)
    :ok = Store.delete_expired(24, 90)
    assert Repo.query!("SELECT card FROM ocpp_proxy_cards").rows == [["b"]]
  end
end
