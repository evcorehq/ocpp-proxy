defmodule OcppProxy.HubTest do
  use ExUnit.Case, async: true

  alias OCPPJ.Envelope
  alias OcppProxy.{Hub, System}

  @takeover %{answer_wait: 5_000, failures: 3, healthy_time: 300_000}
  @check 10_000

  # The state of a test: the hub, the time and the effects of the last event.
  defp hub(opts \\ []) do
    {cards, opts} = Keyword.pop(opts, :cards, [])
    {takeover?, opts} = Keyword.pop(opts, :takeover?, true)
    takeover = if takeover?, do: Map.put(@takeover, :accept_card?, &(&1 in cards))

    systems = [
      %System{
        name: "support",
        url: "ws://b",
        commands: ["RemoteStopTransaction"],
        takeover: true
      },
      %System{name: "viewer", url: "ws://c"}
    ]

    defaults = [subprotocol: "ocpp1.6", systems: systems, takeover: takeover]
    %{hub: Hub.new(Keyword.merge(defaults, opts), 0), now: 0, effects: []}
  end

  defp event(test, fun), do: run(test, fun.(test.hub, test.now))
  defp run(test, {effects, hub}), do: %{test | hub: hub, effects: effects}

  defp open(test, name), do: event(test, &Hub.opened(&1, name, &2))
  defp close(test, name), do: event(test, &Hub.closed(&1, name, &2))

  defp station(test, text) do
    event(test, &Hub.from_station(&1, text, Envelope.parse(text), &2))
  end

  defp system(test, name, text) do
    event(test, &Hub.from_system(&1, name, text, Envelope.parse(text), &2))
  end

  # Lets time pass, with a check every ten seconds. Keeps all the effects.
  defp wait(test, 0), do: %{test | effects: []}

  defp wait(test, checks) do
    test = event(%{test | now: test.now + @check}, &Hub.check/2)
    next = wait(test, checks - 1)
    %{next | effects: test.effects ++ next.effects}
  end

  defp sent(test, to) do
    Enum.flat_map(test.effects, fn
      {:to_station, _from, text} when to == "station" -> [text]
      {:to_system, ^to, _from, text} -> [text]
      _other -> []
    end)
  end

  defp decode([text]), do: JSON.decode!(text)

  defp saved(test, kind) do
    for {:save, change} <- test.effects, elem(change, 0) == kind, do: change
  end

  defp kept(test), do: for({:keep, item} <- test.effects, do: item)

  # The main CSMS goes away and the hub notices.
  defp outage(test) do
    test = test |> close("main") |> wait(3)
    assert Hub.control(test.hub) != "main"
    test
  end

  @heartbeat ~s([2,"h1","Heartbeat",{}])
  @start ~s([2,"s1","StartTransaction",{"connectorId":1,"idTag":"CARD","meterStart":0,"timestamp":"t"}])

  describe "a request of the station" do
    test "goes unchanged to the main CSMS and as a copy to the others" do
      test = hub() |> open("support") |> station(@heartbeat)
      assert sent(test, "main") == [@heartbeat]
      assert sent(test, "support") == [@heartbeat]
      assert sent(test, "viewer") == []
      assert sent(open(test, "viewer"), "viewer") == [@heartbeat]
    end

    test "gets only the answer of the main CSMS" do
      test = hub() |> open("support") |> station(@heartbeat)
      copy = system(test, "support", ~s([3,"h1",{"currentTime":"b"}]))
      assert sent(copy, "station") == []

      answer = ~s([3,"h1",{"currentTime":"a"}])
      assert sent(system(copy, "main", answer), "station") == [answer]
    end

    test "about a card goes only to the system in control" do
      authorize = ~s([2,"a1","Authorize",{"idTag":"CARD"}])
      test = hub() |> open("support") |> station(authorize)
      assert sent(test, "main") == [authorize]
      assert sent(test, "support") == []
    end

    test "waits for its turn at each other system" do
      test = hub() |> open("support") |> station(@heartbeat)
      second = ~s([2,"h2","Heartbeat",{}])
      test = test |> system("main", ~s([3,"h1",{}])) |> station(second)
      assert sent(test, "main") == [second]
      assert sent(test, "support") == []

      assert sent(system(test, "support", ~s([4,"h1","InternalError","",{}])), "support") == [
               second
             ]
    end

    test "that a system never answers does not block the next ones" do
      test = hub() |> open("viewer") |> station(@heartbeat) |> system("main", ~s([3,"h1",{}]))
      second = ~s([2,"h2","Heartbeat",{}])
      test = test |> station(second) |> system("main", ~s([3,"h2",{}])) |> wait(4)
      assert sent(test, "viewer") == [second]
    end

    test "passes when the proxy cannot read it" do
      assert sent(station(hub(), "hello"), "main") == ["hello"]
      assert sent(system(hub(), "main", "hello"), "station") == ["hello"]
    end
  end

  describe "a command" do
    @stop ~s([2,"c1","RemoteStopTransaction",{"transactionId":7}])

    test "of the main CSMS passes unchanged, and so does its answer" do
      command = ~s([2,"c1","Reset",{"type":"Hard"}])
      test = system(hub(), "main", command)
      assert sent(test, "station") == [command]
      assert sent(station(test, ~s([3,"c1",{}])), "main") == [~s([3,"c1",{}])]
    end

    test "that is not on the list of a system gets a SecurityError" do
      test = hub() |> open("viewer") |> system("viewer", ~s([2,"c1","Reset",{"type":"Hard"}]))
      assert sent(test, "station") == []
      assert [4, "c1", "SecurityError", _text, %{}] = test |> sent("viewer") |> decode()
    end

    test "of another system gets its own id, and only that system gets the answer" do
      test = hub(transactions: [transaction(7, %{"support" => 7})]) |> open("support")
      test = system(test, "support", @stop)

      assert [2, id, "RemoteStopTransaction", %{"transactionId" => 7}] =
               test |> sent("station") |> decode()

      assert id != "c1"

      test = station(test, ~s([3,"#{id}",{"status":"Accepted"}]))
      assert sent(test, "support") == [~s([3,"c1",{"status":"Accepted"}])]
      assert sent(test, "main") == []
    end

    test "waits while the station works on another one, and the main CSMS goes first" do
      test = hub(transactions: [transaction(7, %{"support" => 7})]) |> open("support")
      test = system(test, "support", @stop)
      [2, id, _action, _payload] = test |> sent("station") |> decode()

      other = system(test, "support", String.replace(@stop, "c1", "c2"))
      main = system(other, "main", ~s([2,"m1","ClearCache",{}]))
      assert sent(other, "station") ++ sent(main, "station") == []

      assert sent(station(main, ~s([3,"#{id}",{}])), "station") == [~s([2,"m1","ClearCache",{}])]
    end

    test "that waited too long is dropped, and a late answer still finds its sender" do
      test = hub(transactions: [transaction(7, %{"support" => 7})]) |> open("support")
      test = system(test, "support", @stop)
      [2, id, _action, _payload] = test |> sent("station") |> decode()
      test = system(test, "support", String.replace(@stop, "c1", "c2"))
      test = wait(test, 4)
      assert sent(test, "station") == []

      assert sent(station(test, ~s([3,"#{id}",{}])), "support") == [~s([3,"c1",{}])]
    end

    test "for a report sends the report to the system that asked" do
      systems = [%System{name: "support", url: "ws://b", commands: :all}]
      test = hub(subprotocol: "ocpp2.0.1", systems: systems) |> open("support")
      base = ~s([2,"c1","GetBaseReport",{"requestId":4,"reportBase":"FullInventory"}])
      test = system(test, "support", base)
      [2, id, _action, _payload] = test |> sent("station") |> decode()
      test = station(test, ~s([3,"#{id}",{"status":"Accepted"}]))

      report = ~s([2,"r1","NotifyReport",{"requestId":4,"seqNo":0,"generatedAt":"t"}])
      test = station(test, report)
      assert sent(test, "support") == [report]
      assert sent(test, "main") == []
      assert sent(test, "station") == [~s([3,"r1",{}])]

      # The main CSMS asks with the same number later.
      test = system(test, "main", String.replace(base, "c1", "m1"))
      test = station(test, ~s([3,"m1",{"status":"Accepted"}]))
      assert sent(station(test, report), "main") == [report]
    end
  end

  defp transaction(station_id, ids) do
    %{key: "k#{station_id}", start_ids: [], station_id: station_id, ids: ids, payload: nil}
  end

  describe "the transaction id of OCPP 1.6" do
    setup do
      test = hub() |> open("support") |> station(@start)

      test =
        system(
          test,
          "support",
          ~s([3,"s1",{"transactionId":5,"idTagInfo":{"status":"Accepted"}}])
        )

      %{
        run:
          system(
            test,
            "main",
            ~s([3,"s1",{"transactionId":31,"idTagInfo":{"status":"Accepted"}}])
          )
      }
    end

    test "is the one of the main CSMS for the station", %{run: test} do
      assert [3, "s1", %{"transactionId" => 31}] = test |> sent("station") |> decode()
    end

    test "is the own one for every system", %{run: test} do
      test = station(test, ~s([2,"e1","StopTransaction",{"transactionId":31,"meterStop":9}]))

      assert sent(test, "main") == [
               ~s([2,"e1","StopTransaction",{"transactionId":31,"meterStop":9}])
             ]

      assert sent(test, "support") == [
               ~s([2,"e1","StopTransaction",{"transactionId":5,"meterStop":9}])
             ]
    end

    test "is translated in a command", %{run: test} do
      test = system(test, "support", ~s([2,"c1","RemoteStopTransaction",{"transactionId":5}]))
      assert [2, _id, _action, %{"transactionId" => 31}] = test |> sent("station") |> decode()
    end

    test "that is unknown gets Rejected", %{run: test} do
      test = system(test, "support", ~s([2,"c1","RemoteStopTransaction",{"transactionId":31}]))
      assert sent(test, "station") == []
      assert sent(test, "support") == [~s([3,"c1",{"status":"Rejected"}])]
    end

    test "that a system never gave stays away from that system", %{run: test} do
      test = open(test, "viewer")
      test = system(test, "viewer", ~s([4,"s1","InternalError","",{}]))
      test = station(test, ~s([2,"e1","StopTransaction",{"transactionId":31}]))
      assert sent(test, "viewer") == []
    end
  end

  describe "an outage" do
    test "starts after three failed checks" do
      test = hub() |> open("support") |> close("main") |> wait(2)
      assert Hub.control(test.hub) == "main"
      test = wait(test, 1)
      assert Hub.control(test.hub) == "support"
      assert {:control, "support"} in test.effects
    end

    test "starts when the main CSMS is connected but does not answer" do
      test = hub() |> station(@heartbeat) |> wait(3)
      assert Hub.control(test.hub) == "proxy"
      assert [3, "h1", %{"currentTime" => _time}] = test |> sent("station") |> decode()
    end

    test "does not start when the connection comes back in time" do
      test = hub() |> close("main") |> station(@heartbeat) |> wait(2)
      assert sent(test, "station") == []
      test = open(test, "main")
      assert sent(test, "main") == [@heartbeat]
      test = system(test, "main", ~s([3,"h1",{}]))
      assert Hub.control(wait(test, 1).hub) == "main"
    end

    test "without the takeover rules leaves the main CSMS in control" do
      test = hub(takeover?: false) |> open("support") |> close("main") |> wait(10)
      assert Hub.control(test.hub) == "main"
    end

    test "lets the standby answer, also about cards" do
      test =
        hub() |> open("support") |> outage() |> station(~s([2,"a1","Authorize",{"idTag":"NEW"}]))

      assert sent(test, "station") == []
      answer = ~s([3,"a1",{"idTagInfo":{"status":"Accepted"}}])
      assert sent(system(test, "support", answer), "station") == [answer]
    end

    test "hands the open request of the station to the standby once" do
      test = hub() |> open("support") |> close("main") |> station(@start)
      assert sent(test, "support") == [@start]
      # The standby answered its copy before it was in control.
      test =
        system(
          test,
          "support",
          ~s([3,"s1",{"transactionId":5,"idTagInfo":{"status":"Accepted"}}])
        )

      # It is not asked again: a CSMS may not answer the same message twice.
      test = wait(test, 3)
      assert sent(test, "support") == []
      assert [%{text: @start}] = kept(test)

      assert [3, "s1", %{"idTagInfo" => %{"status" => "Accepted"}, "transactionId" => id}] =
               test |> sent("station") |> decode()

      assert id >= 1_000_000_000
    end

    test "moves from one standby to the proxy" do
      test =
        hub() |> open("support") |> outage() |> station(@heartbeat) |> close("support") |> wait(3)

      assert Hub.control(test.hub) == "proxy"
      assert [3, "h1", _payload] = test |> sent("station") |> decode()
      assert Hub.control(wait(open(test, "support"), 1).hub) == "support"
    end

    test "accepts a remembered card and refuses an unknown one" do
      test = hub(cards: ["card"]) |> outage()

      status = fn tag ->
        test = station(test, ~s([2,"a1","Authorize",{"idTag":"#{tag}"}]))
        [3, "a1", %{"idTagInfo" => %{"status" => status}}] = test |> sent("station") |> decode()
        status
      end

      assert status.("CARD") == "Accepted"
      assert status.("OTHER") == "Invalid"
    end

    test "still lets the standby end a charge" do
      test = hub(transactions: [transaction(31, %{"main" => 31, "support" => 5})])
      test = test |> open("support") |> outage()
      test = system(test, "support", ~s([2,"c1","RemoteStopTransaction",{"transactionId":5}]))
      assert [2, _id, _action, %{"transactionId" => 31}] = test |> sent("station") |> decode()

      stop = ~s([2,"e1","StopTransaction",{"transactionId":31,"meterStop":9}])
      test = station(test, stop)
      assert [%{text: ^stop}] = kept(test)
      assert sent(test, "support") == [String.replace(stop, "31", "5")]
    end

    test "stores a transaction message before the station gets its answer" do
      test = hub(cards: ["card"]) |> outage() |> station(@start)
      keep = Enum.find_index(test.effects, &match?({:keep, _item}, &1))
      answer = Enum.find_index(test.effects, &match?({:to_station, _from, _text}, &1))
      assert keep < answer
    end

    test "keeps a repeated message once" do
      test = hub(cards: ["card"]) |> outage() |> station(@start)
      [3, _id, %{"transactionId" => id}] = test |> sent("station") |> decode()
      test = station(test, String.replace(@start, "s1", "s2"))
      assert kept(test) == []
      assert [3, "s2", %{"transactionId" => ^id}] = test |> sent("station") |> decode()

      # The answer of the main CSMS to the first one still counts.
      test = open(test, "main")
      assert sent(test, "main") == [@start]
      test = system(test, "main", ~s([3,"s1",{"transactionId":32}]))
      assert [{:transaction, %{ids: %{"main" => 32}}}] = saved(test, :transaction)
    end
  end

  describe "the return of the main CSMS" do
    setup do
      test = hub(cards: ["card"]) |> outage()
      boot = ~s([2,"b1","BootNotification",{"chargePointVendor":"v","chargePointModel":"m"}])
      state = &~s([2,"#{&1}","StatusNotification",{"connectorId":1,"status":"#{&2}"}])
      test = test |> station(boot) |> station(state.("n1", "Available"))
      test = test |> station(state.("n2", "Charging")) |> station(@start)
      [3, "s1", %{"transactionId" => id}] = test |> sent("station") |> decode()
      stop = ~s([2,"e1","StopTransaction",{"transactionId":#{id},"meterStop":9}])
      %{run: station(test, stop), id: id, boot: boot, state: state.("n2", "Charging")}
    end

    test "gives it the boot, the messages in order, and the last state", context do
      test = open(context.run, "main")
      assert sent(test, "main") == [context.boot]
      test = system(test, "main", ~s([3,"b1",{"status":"Accepted","interval":60}]))
      assert sent(test, "main") == [@start]

      test =
        system(test, "main", ~s([3,"s1",{"transactionId":32,"idTagInfo":{"status":"Accepted"}}]))

      assert [{:delivered, _key}] = saved(test, :delivered)
      assert [2, "e1", _action, %{"transactionId" => 32}] = test |> sent("main") |> decode()
      test = system(test, "main", ~s([3,"e1",{}]))
      assert [{:delivered, _key}] = saved(test, :delivered)
      assert sent(test, "main") == [context.state]
      assert sent(test, "station") == []
    end

    test "sends a message again when the connection ends before the answer", context do
      test = context.run |> open("main") |> system("main", ~s([3,"b1",{}]))
      assert sent(test, "main") == [@start]
      test = test |> close("main") |> open("main")
      assert sent(test, "main") == [@start]
    end

    test "gives up after three refusals and lists the message", context do
      test = context.run |> open("main") |> system("main", ~s([3,"b1",{}]))
      refusal = ~s([4,"s1","InternalError","no",{}])
      test = system(test, "main", refusal)
      assert sent(test, "main") == []
      test = test |> wait(1) |> system("main", refusal) |> wait(1)
      assert sent(test, "main") == [@start]
      test = system(test, "main", refusal)

      # Without an id for the start, the stop cannot be told either.
      assert [{:not_reconciled, _start, "InternalError: no"}, {:not_reconciled, _stop, text}] =
               saved(test, :not_reconciled)

      assert text =~ "no id"
      assert sent(test, "main") == [context.state]
    end

    test "gives control back after the healthy time, with real answers", context do
      test = context.run |> open("main") |> answer_all("main")
      test = wait_and_answer(test, 29)
      assert Hub.control(test.hub) == "proxy"
      test = wait_and_answer(test, 2)
      assert Hub.control(test.hub) == "main"
    end

    test "starts the healthy time again after a failure", context do
      test = context.run |> open("main") |> answer_all("main") |> wait_and_answer(20)
      test = test |> close("main") |> wait(1) |> open("main") |> wait_and_answer(29)
      assert Hub.control(test.hub) == "proxy"
      assert Hub.control(wait_and_answer(test, 3).hub) == "main"
    end

    test "translates the id of a charge that goes on", context do
      test = hub(cards: ["card"]) |> outage() |> station(@start)
      [3, "s1", %{"transactionId" => id}] = test |> sent("station") |> decode()
      test = test |> open("main") |> answer_all("main") |> wait_and_answer(32)
      assert Hub.control(test.hub) == "main"

      test = station(test, ~s([2,"e1","StopTransaction",{"transactionId":#{id}}]))
      assert sent(test, "main") == [~s([2,"e1","StopTransaction",{"transactionId":32}])]
      test = system(test, "main", ~s([2,"c1","RemoteStopTransaction",{"transactionId":32}]))

      assert sent(test, "station") == [
               ~s([2,"c1","RemoteStopTransaction",{"transactionId":#{id}}])
             ]

      refute context.id == id
    end
  end

  describe "ids of transactions that the hub cannot match" do
    @old_stop ~s([2,"e1","StopTransaction",{"transactionId":10,"meterStop":9}])

    test "from before the proxy go unchanged to the main CSMS after an outage" do
      test = hub() |> outage() |> station(@old_stop) |> open("main")
      assert sent(test, "main") == [@old_stop]
      assert saved(test, :not_reconciled) == []
    end

    test "that the proxy gave stay with the station until the store answers" do
      stop = String.replace(@old_stop, "10", "1000000005")
      test = hub(known?: false) |> station(stop)
      assert [{:close_station, 1011, _reason}] = test.effects

      transaction = transaction(1_000_000_005, %{"main" => 3})
      known = %{transactions: [transaction], kept: []}
      test = event(hub(known?: false), fn hub, _now -> Hub.restore(hub, known) end)
      assert test.effects == []
      assert Hub.known?(test.hub)

      assert [~s([2,"e1","StopTransaction",{"transactionId":3,"meterStop":9}])] =
               test |> station(stop) |> sent("main")
    end

    test "make the station connect again when kept messages turn up late" do
      item = %{id: "s1", action: "StartTransaction", payload: %{}, text: @start, key: "k"}
      known = %{transactions: [], kept: [Map.put(item, :attempts, 0)]}
      test = event(hub(known?: false), fn hub, _now -> Hub.restore(hub, known) end)
      assert [{:close_station, 1011, _reason}] = test.effects
    end
  end

  describe "a repeated start" do
    test "after a reconnection belongs to the first one" do
      test = hub(cards: ["card"]) |> outage() |> station(@start)
      [item] = kept(test)
      [{:transaction, transaction}] = saved(test, :transaction)

      # The answer was lost with the connection, so the station asks again.
      test =
        hub(
          cards: ["card"],
          main_open?: false,
          kept: [item],
          transactions: [transaction]
        )

      test = station(test, String.replace(@start, "s1", "x9"))
      assert kept(test) == []
      [3, "x9", %{"transactionId" => id}] = test |> sent("station") |> decode()
      assert id == transaction.station_id

      test = station(test, ~s([2,"e1","StopTransaction",{"transactionId":#{id}}]))
      test = test |> open("main") |> system("main", ~s([3,"s1",{"transactionId":32}]))
      assert sent(test, "main") == [~s([2,"e1","StopTransaction",{"transactionId":32}])]
    end

    test "that the main CSMS has already is not kept again" do
      payload = JSON.decode!(@start) |> List.last()
      known = %{transaction(1_000_000_005, %{"main" => 32}) | payload: payload}
      test = hub(cards: ["card"], main_open?: false, transactions: [known])
      test = station(test, @start)
      assert kept(test) == []
      assert [3, "s1", %{"transactionId" => 1_000_000_005}] = test |> sent("station") |> decode()
    end

    test "is not mixed up with another start that has the same message id" do
      second = String.replace(@start, ~s("meterStart":0), ~s("meterStart":7))
      test = hub(cards: ["card"]) |> outage() |> station(@start)
      [3, "s1", %{"transactionId" => first_id}] = test |> sent("station") |> decode()
      test = station(test, ~s([2,"e1","StopTransaction",{"transactionId":#{first_id}}]))
      test = test |> station(second) |> open("main")
      assert sent(test, "main") == [@start]
      test = system(test, "main", ~s([3,"s1",{"transactionId":32}]))
      assert sent(test, "main") == [~s([2,"e1","StopTransaction",{"transactionId":32}])]
    end
  end

  test "a main CSMS that hangs loses control although the station keeps asking" do
    test = hub() |> open("support")

    test =
      Enum.reduce(1..4, test, fn number, test ->
        test |> station(~s([2,"h#{number}","Heartbeat",{}])) |> wait(2)
      end)

    assert Hub.control(test.hub) == "support"
  end

  test "a late answer of the main CSMS shows that it works" do
    test = hub() |> open("support") |> station(@heartbeat) |> wait(2)
    test = test |> station(~s([2,"h2","Heartbeat",{}])) |> system("main", ~s([3,"h1",{}]))
    assert Hub.control(wait(test, 1).hub) == "main"
  end

  test "without the takeover rules kept messages still reach the main CSMS once" do
    item = %{
      id: "s1",
      action: "StopTransaction",
      payload: %{"transactionId" => 3},
      text: @old_stop |> String.replace("e1", "s1"),
      key: "k",
      attempts: 0
    }

    test = hub(takeover?: false, kept: [item]) |> open("main")
    assert sent(test, "main") == [item.text]

    # A request of the station waits for its turn.
    test = station(test, @heartbeat)
    assert sent(test, "main") == []
    test = system(test, "main", ~s([3,"s1",{}]))
    assert saved(test, :delivered) == [{:delivered, "k"}]
    assert sent(test, "station") == []
    assert sent(test, "main") == [@heartbeat]
    test = system(test, "main", ~s([3,"h1",{}]))
    assert sent(test, "station") == [~s([3,"h1",{}])]
  end

  test "a station with kept messages starts without the main CSMS in control" do
    item = %{
      id: "s1",
      action: "StartTransaction",
      payload: %{},
      text: @start,
      key: "k",
      attempts: 0
    }

    test = hub(kept: [item])
    assert Hub.control(test.hub) == "proxy"
    assert sent(open(test, "main"), "main") == [@start]
  end

  test "a transaction of OCPP 2.x keeps its id and its messages" do
    test = hub(subprotocol: "ocpp2.0.1", cards: ["Central:card"]) |> outage()

    event =
      ~s([2,"t1","TransactionEvent",{"eventType":"Started","transactionInfo":{"transactionId":"T1"},"idToken":{"idToken":"CARD","type":"Central"}}])

    test = station(test, event)
    assert [%{text: ^event}] = kept(test)
    assert sent(test, "station") == [~s([3,"t1",{"idTokenInfo":{"status":"Accepted"}}])]
    assert sent(open(test, "main"), "main") == [event]
  end

  test "an unknown version is a plain bridge" do
    test = hub(subprotocol: "ocpp3.0") |> close("main") |> wait(5)
    assert Hub.control(test.hub) == "main"
    assert %{systems: [%{name: "main"}]} = Hub.status(test.hub)
  end

  defp wait_and_answer(test, 0), do: test

  defp wait_and_answer(test, checks) do
    test |> wait(1) |> answer_all("main") |> wait_and_answer(checks - 1)
  end

  # A CSMS that accepts everything.
  defp answer_all(test, name) do
    case sent(test, name) do
      [] ->
        test

      texts ->
        Enum.reduce(texts, test, fn text, test ->
          {:ok, %{id: id}} = Envelope.parse(text)
          payload = ~s({"transactionId":32,"status":"Accepted"})
          test |> system(name, ~s([3,"#{id}",#{payload}])) |> answer_all(name)
        end)
    end
  end
end
