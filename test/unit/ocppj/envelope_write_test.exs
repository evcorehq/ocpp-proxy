defmodule OCPPJ.EnvelopeWriteTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias OCPPJ.Envelope

  test "replaces the id and nothing else" do
    text = ~s( [ 2 ,"a\\"b", "Reset", {"type":"Hard", "n": 1.50}])
    assert Envelope.replace_id(text, "x1") == ~s( [ 2 ,"x1", "Reset", {"type":"Hard", "n": 1.50}])
  end

  property "a replaced id reads back, whatever the ids hold" do
    check all(old <- string(:printable), new <- string(:printable), value <- string(:printable)) do
      text = JSON.encode!([3, old, %{"value" => value}])
      assert {:ok, envelope} = text |> Envelope.replace_id(new) |> Envelope.parse()
      assert envelope.id == new
      assert envelope.payload == %{"value" => value}
    end
  end

  test "writes answers" do
    assert Envelope.result("7", %{}) == ~s([3,"7",{}])

    assert Envelope.error("7", "SecurityError", "not allowed") ==
             ~s([4,"7","SecurityError","not allowed",{}])

    assert Envelope.call("7", "Heartbeat", %{}) == ~s([2,"7","Heartbeat",{}])
  end
end
