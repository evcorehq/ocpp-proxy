defmodule OCPPJ.ActionsTest do
  use ExUnit.Case, async: true

  alias OCPPJ.Actions

  test "knows the actions of every version" do
    for action <- [
          "RemoteStartTransaction",
          "SignedUpdateFirmware",
          "TransactionEvent",
          "NotifyPeriodicEventStream"
        ] do
      assert Actions.known?(action)
    end

    refute Actions.known?("Hello")
    refute Actions.known?(nil)
  end

  test "names each action once" do
    assert Actions.all() == Enum.uniq(Actions.all())
  end
end
