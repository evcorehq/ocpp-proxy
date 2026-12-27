defmodule OcppProxy.TimeLimitTest do
  use ExUnit.Case, async: true

  alias OcppProxy.TimeLimit

  test "returns the result or the failure" do
    assert TimeLimit.run(fn -> 7 end, 1_000) == {:ok, 7}
    assert TimeLimit.run(fn -> raise "no" end, 1_000) == {:error, %RuntimeError{message: "no"}}
    assert TimeLimit.run(fn -> exit(:gone) end, 1_000) == {:error, :gone}
  end

  test "ends a function that takes too long and leaves no message" do
    test = self()

    assert TimeLimit.run(
             fn ->
               send(test, {:worker, self()})
               Process.sleep(:infinity)
             end,
             50
           ) == {:error, :timeout}

    assert_received {:worker, worker}
    refute Process.alive?(worker)
    refute_receive _any, 20
  end
end
