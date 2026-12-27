defmodule OcppProxy.HubSimulationTest do
  @moduledoc """
  A station that charges cars while the CSMSs come and go at random.

  Whatever happens, the main CSMS ends up with every start and every stop, in
  order, and with the ids that belong together.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias OCPPJ.Envelope
  alias OcppProxy.{Hub, System}

  property "the main CSMS gets every transaction, and the station gets every answer" do
    check all(events <- list_of(event(), min_length: 20, max_length: 150), max_runs: 2_000) do
      world = events |> Enum.reduce(world(), &step/2) |> finish()

      # What the station reported is what the main CSMS knows.
      assert world.open_call == nil
      assert Enum.uniq(for({:start, meter} <- world.main_log, do: meter)) == world.started
      assert Enum.uniq(for({:stop, meter} <- world.main_log, do: meter)) == world.stopped

      # Each stop belongs to the start with the same number.
      assert Enum.all?(world.main_log, &(&1 != :wrong_transaction))
      assert Hub.control(world.hub) == "main"
    end
  end

  defp event do
    frequency([
      {6, constant(:station)},
      {6, constant({:answer, "main"})},
      {4, constant({:answer, "support"})},
      {4, constant(:check)},
      {2, constant({:close, "main"})},
      {2, constant({:open, "main"})},
      {1, constant({:close, "support"})},
      {1, constant({:open, "support"})},
      {1, constant(:command)}
    ])
  end

  defp world do
    systems = [%System{name: "support", url: "ws://b", commands: :all, takeover: true}]

    takeover = %{
      answer_wait: 5_000,
      failures: 3,
      healthy_time: 30_000,
      accept_card?: fn _card -> true end
    }

    %{
      hub: Hub.new([subprotocol: "ocpp1.6", systems: systems, takeover: takeover], 0),
      now: 0,
      number: 0,
      open: %{"main" => true, "support" => false},
      # The requests that each CSMS has not answered yet.
      inbox: %{"main" => [], "support" => []},
      # The ids that each CSMS gave, with the number of the charge.
      ids: %{"main" => %{}, "support" => %{}},
      main_log: [],
      # The station: its open request, and the charge that runs.
      open_call: nil,
      charge: nil,
      started: [],
      stopped: []
    }
  end

  defp step(:check, world) do
    now = world.now + 10_000
    run(%{world | now: now}, Hub.check(world.hub, now))
  end

  defp step({:open, name}, world) do
    if world.open[name] do
      world
    else
      run(put_in(world.open[name], true), Hub.opened(world.hub, name, world.now))
    end
  end

  defp step({:close, name}, world) do
    if world.open[name] do
      world = put_in(world.open[name], false)
      run(put_in(world.inbox[name], []), Hub.closed(world.hub, name, world.now))
    else
      world
    end
  end

  # The station has one open request, and starts and stops in turns.
  defp step(:station, %{open_call: nil} = world) do
    id = "s#{world.number}"

    {call, world} =
      case world.charge do
        nil ->
          payload = %{"connectorId" => 1, "idTag" => "A", "meterStart" => world.number}
          {["StartTransaction", payload], %{world | started: world.started ++ [world.number]}}

        {transaction_id, number} ->
          payload = %{"transactionId" => transaction_id, "meterStop" => number}
          {["StopTransaction", payload], %{world | stopped: world.stopped ++ [number]}}
      end

    text = JSON.encode!([2, id | call])
    world = %{world | open_call: {id, call}, number: world.number + 1}
    run(world, Hub.from_station(world.hub, text, Envelope.parse(text), world.now))
  end

  defp step(:station, world), do: world

  defp step(:command, world) do
    text = ~s([2,"c","ClearCache",{}])
    run(world, Hub.from_system(world.hub, "support", text, Envelope.parse(text), world.now))
  end

  defp step({:answer, name}, world) do
    case world.inbox[name] do
      [] ->
        world

      [{id, action, payload} | rest] ->
        world = put_in(world.inbox[name], rest)
        {answer, world} = csms(name, action, payload, world)
        text = JSON.encode!([3, id, answer])
        run(world, Hub.from_system(world.hub, name, text, Envelope.parse(text), world.now))
    end
  end

  # A CSMS counts its transactions from 1, so the ids of two CSMSs overlap.
  defp csms(name, "StartTransaction", %{"meterStart" => number}, world) do
    transaction_id = map_size(world.ids[name]) + 1
    world = put_in(world.ids[name][transaction_id], number)
    {%{"transactionId" => transaction_id}, log(world, name, {:start, number})}
  end

  defp csms(name, "StopTransaction", payload, world) do
    if world.ids[name][payload["transactionId"]] == payload["meterStop"],
      do: {%{}, log(world, name, {:stop, payload["meterStop"]})},
      else: {%{}, log(world, "main", :wrong_transaction)}
  end

  defp csms(_name, _action, _payload, world), do: {%{}, world}

  defp log(world, "main", entry), do: %{world | main_log: world.main_log ++ [entry]}
  defp log(world, _name, _entry), do: world

  defp run(world, {effects, hub}), do: Enum.reduce(effects, %{world | hub: hub}, &effect/2)

  defp effect({:to_system, name, _from, text}, world) do
    assert world.open[name], "a message for a closed connection"

    case Envelope.parse(text) do
      {:ok, %{type: :call} = call} ->
        entry = {call.id, call.action, call.payload}
        update_in(world.inbox[name], &(&1 ++ [entry]))

      _answer ->
        world
    end
  end

  defp effect({:to_station, _from, text}, world) do
    {:ok, envelope} = Envelope.parse(text)

    case {envelope, world.open_call} do
      {%{type: :call_result, id: id, payload: payload}, {id, ["StartTransaction", start]}} ->
        charge = {payload["transactionId"], start["meterStart"]}
        %{world | open_call: nil, charge: charge}

      {%{type: :call_result, id: id}, {id, _call}} ->
        %{world | open_call: nil, charge: nil}

      {%{type: :call}, _open_call} ->
        world

      _other ->
        flunk("the station gets an answer without a question: #{text}")
    end
  end

  defp effect(_effect, world), do: world

  # Everything comes back and gets the time that it needs.
  defp finish(world) do
    ending = [{:answer, "main"}, {:answer, "support"}, :check]
    events = [{:open, "main"}, {:open, "support"} | List.duplicate(ending, 200)]
    events |> List.flatten() |> Enum.reduce(world, &step/2)
  end
end
