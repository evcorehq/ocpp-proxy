defmodule OcppProxy.OwnAnswerTest do
  use ExUnit.Case, async: true

  alias OcppProxy.OwnAnswer

  defp answer(family, action, payload \\ %{}, context \\ %{}) do
    defaults = %{
      family: family,
      accept_card?: true,
      transaction_id: 1_000_000_001,
      interval: 60,
      time: ~U[2026-12-27 00:00:00.123456Z]
    }

    text = OwnAnswer.text("7", action, payload, Map.merge(defaults, context))

    case JSON.decode!(text) do
      [3, "7", answer] -> answer
      [4, "7", code, _description, %{}] -> code
    end
  end

  test "accepts a boot and gives the time" do
    assert answer(:v16, "BootNotification") == %{
             "status" => "Accepted",
             "interval" => 60,
             "currentTime" => "2026-12-27T00:00:00.123Z"
           }

    assert answer(:v2, "Heartbeat") == %{"currentTime" => "2026-12-27T00:00:00.123Z"}
  end

  test "decides about a card" do
    assert answer(:v16, "Authorize") == %{"idTagInfo" => %{"status" => "Accepted"}}
    refused = %{accept_card?: false}
    assert answer(:v16, "Authorize", %{}, refused) == %{"idTagInfo" => %{"status" => "Invalid"}}
    assert answer(:v2, "Authorize", %{}, refused) == %{"idTokenInfo" => %{"status" => "Unknown"}}

    assert answer(:v16, "StartTransaction", %{}, refused) == %{
             "transactionId" => 1_000_000_001,
             "idTagInfo" => %{"status" => "Invalid"}
           }
  end

  test "confirms a transaction of OCPP 2.x, with the state of a card that is in it" do
    assert answer(:v2, "TransactionEvent") == %{}
    accepted = %{"idTokenInfo" => %{"status" => "Accepted"}}
    assert answer(:v2, "TransactionEvent", %{"idToken" => %{}}) == accepted
  end

  test "confirms a report and refuses what needs a CSMS" do
    assert answer(:v16, "StatusNotification") == %{}
    assert answer(:v2, "NotifyEvent") == %{}
    assert answer(:v2, "SignCertificate") == %{"status" => "Rejected"}
    assert answer(:v2, "Get15118EVCertificate") == %{"status" => "Failed", "exiResponse" => ""}
    assert answer(:v2, "VatNumberValidation") == "InternalError"
    assert answer(:v16, "Reset") == "NotImplemented"
    assert answer(:v16, "Hello") == "NotImplemented"
  end
end
