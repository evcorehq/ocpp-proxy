defmodule OcppProxy.ActionsTest do
  use ExUnit.Case, async: true

  alias OcppProxy.Actions

  test "replaces a transaction id and nothing else" do
    text = ~s([2,"1","MeterValues",{"connectorId":1,"transactionId" : 12,"meterValue":[]}])

    assert Actions.replace_transaction_id(text, 99) ==
             ~s([2,"1","MeterValues",{"connectorId":1,"transactionId" : 99,"meterValue":[]}])
  end

  test "leaves the same words inside a text alone" do
    text = JSON.encode!([2, "1", "StopTransaction", %{"idTag" => ~s("transactionId":5)}])
    assert Actions.replace_transaction_id(text, 99) == text
  end

  test "finds the transaction id where OCPP 1.6 has one" do
    assert Actions.transaction_id(:v16, "MeterValues", %{"transactionId" => 5}) == 5
    assert Actions.transaction_id(:v16, "MeterValues", %{}) == nil

    assert Actions.transaction_id(:v16, "SetChargingProfile", %{
             "csChargingProfiles" => %{"transactionId" => 5}
           }) == 5

    assert Actions.transaction_id(:v2, "RequestStopTransaction", %{"transactionId" => "a"}) == nil
  end

  test "keeps the transaction messages and the security events" do
    assert Actions.keep?(:v16, "StopTransaction", %{})
    assert Actions.keep?(:v16, "MeterValues", %{"transactionId" => 1})
    refute Actions.keep?(:v16, "MeterValues", %{})
    refute Actions.keep?(:v16, "Heartbeat", %{})
    assert Actions.keep?(:v2, "TransactionEvent", %{})
    assert Actions.keep?(:v2, "SecurityEventNotification", %{})
  end

  test "names a card" do
    assert Actions.card(:v16, %{"idTag" => "AbC"}) == "abc"
    token = %{"idToken" => %{"idToken" => "AbC", "type" => "ISO14443"}}
    assert Actions.card(:v2, token) == "ISO14443:abc"
    assert Actions.card(:v2, %{}) == nil
  end

  test "reads what the CSMS says about a card" do
    info = fn fields -> %{"idTagInfo" => fields} end
    assert Actions.verdict(:v16, info.(%{"status" => "Accepted"})) == {:accepted, nil}

    expiry = "2026-12-31T00:00:00Z"
    accepted = info.(%{"status" => "Accepted", "expiryDate" => expiry})
    assert Actions.verdict(:v16, accepted) == {:accepted, ~U[2026-12-31 00:00:00Z]}

    assert Actions.verdict(:v16, info.(%{"status" => "Blocked"})) == :refused
    assert Actions.verdict(:v16, info.(%{"status" => "ConcurrentTx"})) == nil
    assert Actions.verdict(:v16, %{}) == nil

    token = %{"idTokenInfo" => %{"status" => "Accepted", "cacheExpiryDateTime" => "soon"}}
    assert Actions.verdict(:v2, token) == :refused
  end
end
