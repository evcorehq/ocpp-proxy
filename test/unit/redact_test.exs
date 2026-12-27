defmodule OcppProxy.MessageLog.RedactTest do
  use ExUnit.Case, async: true

  alias OCPPJ.Envelope
  alias OcppProxy.MessageLog.Redact

  defp redact(message) do
    text = JSON.encode!(message)
    text |> Redact.frame(Envelope.parse(text)) |> JSON.decode!()
  end

  test "leaves a message without a secret as it is, byte for byte" do
    text = ~s([2, "1","ChangeConfiguration",{"key":"HeartbeatInterval" ,"value":"60"}])
    assert Redact.frame(text, Envelope.parse(text)) == text
  end

  # OCPP 1.6 Security Whitepaper, key AuthorizationKey.
  test "hides the password in ChangeConfiguration and GetConfiguration" do
    for key <- ["AuthorizationKey", "authorizationkey"] do
      assert [2, "1", _action, %{"value" => "***"}] =
               redact([2, "1", "ChangeConfiguration", %{key: key, value: "secret"}])

      assert [3, "1", %{"configurationKey" => [%{"value" => "***"}, %{"value" => "60"}]}] =
               redact([
                 3,
                 "1",
                 %{configurationKey: [%{key: key, value: "s"}, %{key: "Other", value: "60"}]}
               ])
    end
  end

  # OCPP 2.0.1 Part 2, variable BasicAuthPassword of SecurityCtrlr.
  test "hides the password in SetVariables" do
    data = %{
      attributeValue: "secret",
      component: %{name: "SecurityCtrlr"},
      variable: %{name: "BasicAuthPassword"}
    }

    assert [2, "1", _action, %{"setVariableData" => [%{"attributeValue" => "***"}]}] =
             redact([2, "1", "SetVariables", %{setVariableData: [data]}])
  end

  # OCPP 2.0.1 and 2.1, SetNetworkProfile.
  test "hides the passwords of a network profile" do
    profile = %{
      basicAuthPassword: "a",
      apn: %{apn: "internet", apnPassword: "b"},
      vpn: %{user: "u", password: "c", key: "d"}
    }

    assert [2, "1", _action, %{"connectionData" => result}] =
             redact([2, "1", "SetNetworkProfile", %{connectionData: profile}])

    assert result == %{
             "basicAuthPassword" => "***",
             "apn" => %{"apn" => "internet", "apnPassword" => "***"},
             "vpn" => %{"user" => "u", "password" => "***", "key" => "***"}
           }
  end

  test "hides the password in a URL" do
    assert [2, "1", _action, %{"location" => "ftp://user:***@host/path"}] =
             redact([2, "1", "GetDiagnostics", %{location: "ftp://user:secret@host/path"}])
  end

  test "hides a broken message that names a password" do
    text = ~s([2,"1","ChangeConfiguration",{"key":"AuthorizationKey","value":"secret")
    assert Redact.frame(text, Envelope.parse(text)) == "***"
    assert Redact.frame("not JSON", Envelope.parse("not JSON")) == "not JSON"
  end
end
