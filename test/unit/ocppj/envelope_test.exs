defmodule OCPPJ.EnvelopeTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias OCPPJ.Envelope

  # OCPP-J 1.6 section 4.2.1.
  test "reads a CALL" do
    text =
      ~s([2,"19223201","BootNotification",) <>
        ~s({"chargePointVendor":"VendorX","chargePointModel":"SingleSocketCharger"}])

    assert Envelope.parse(text) ==
             {:ok,
              %Envelope{
                type: :call,
                id: "19223201",
                action: "BootNotification",
                payload: %{
                  "chargePointVendor" => "VendorX",
                  "chargePointModel" => "SingleSocketCharger"
                }
              }}
  end

  # OCPP-J 1.6 section 4.2.2.
  test "takes an empty list or null as the empty payload of an answer" do
    for empty <- ["[]", "null", "{}"] do
      assert {:ok, %{type: :call_result, payload: payload}} = Envelope.parse(~s([3,"1",#{empty}]))
      assert payload == %{}
      error = ~s([4,"1","InternalError","",#{empty}])
      assert {:ok, %{type: :call_error, payload: ^payload}} = Envelope.parse(error)
    end
  end

  test "reads a CALLRESULT" do
    text = ~s([3,"19223201",{"status":"Accepted","interval":300}])

    assert Envelope.parse(text) ==
             {:ok,
              %Envelope{
                type: :call_result,
                id: "19223201",
                payload: %{"status" => "Accepted", "interval" => 300}
              }}
  end

  # OCPP-J 1.6 section 4.2.3, and OCPP-J 2.1 (Part 4) for CALLRESULTERROR.
  test "reads a CALLERROR and a CALLRESULTERROR" do
    for {number, type} <- [{4, :call_error}, {5, :call_result_error}] do
      text = ~s([#{number},"162376037","NotSupported","SetDisplayMessage",{"a":1}])

      assert Envelope.parse(text) ==
               {:ok,
                %Envelope{
                  type: type,
                  id: "162376037",
                  error_code: "NotSupported",
                  error_description: "SetDisplayMessage",
                  payload: %{"a" => 1}
                }}
    end
  end

  # OCPP-J 2.1 (Part 4), message type SEND.
  test "reads a SEND" do
    assert {:ok, %Envelope{type: :send, id: "7", action: "NotifyPeriodicEventStream"}} =
             Envelope.parse(~s([6,"7","NotifyPeriodicEventStream",{"id":1}]))
  end

  test "names the problem of a bad message" do
    for {text, reason} <- [
          {"", :not_json},
          {"hello", :not_json},
          {<<0xFF, 0xFE>>, :not_json},
          {~s([2,"1","Heartbeat",{}), :not_json},
          {"{}", :not_an_array},
          {"3", :not_an_array},
          {"[]", :not_an_envelope},
          {~s([2,"1","Heartbeat"]), :not_an_envelope},
          {~s([2,"1","Heartbeat",{},{}]), :not_an_envelope},
          {~s([3,"1",["a"]]), :not_an_envelope},
          {~s([2,"1",7,{}]), :not_an_envelope},
          {~s([4,"1","InternalError",{}]), :not_an_envelope},
          {~s([2,1,"Heartbeat",{}]), :not_an_envelope},
          {~s([1,"1","Heartbeat",{}]), :unknown_type},
          {~s([9,"1"]), :unknown_type},
          {~s(["2","1","Heartbeat",{}]), :unknown_type}
        ] do
      assert {text, Envelope.parse(text)} == {text, {:error, reason}}
    end
  end

  property "never raises, for any binary" do
    check all(text <- binary()) do
      assert {tag, _value} = Envelope.parse(text)
      assert tag in [:ok, :error]
    end
  end

  property "never raises, for any JSON array" do
    json =
      tree(one_of([integer(), boolean(), constant(nil), string(:printable)]), fn child ->
        one_of([list_of(child, max_length: 6), map_of(string(:ascii), child, max_length: 3)])
      end)

    check all(type <- integer(0..7), rest <- list_of(json, max_length: 5)) do
      assert {tag, _value} = Envelope.parse(JSON.encode!([type | rest]))
      assert tag in [:ok, :error]
    end
  end
end
