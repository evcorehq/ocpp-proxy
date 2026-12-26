defmodule OcppProxy.CloseCodeTest do
  use ExUnit.Case, async: true

  alias OcppProxy.CloseCode

  # RFC 6455 section 7.4.
  test "passes every code that may travel in a frame" do
    for code <- [1000, 1001, 1003, 1008, 1011, 3000, 4999] do
      assert CloseCode.sendable(code) == code
    end
  end

  test "replaces the codes that may not" do
    assert CloseCode.sendable(1006) == 1001

    for code <- [nil, 0, 999, 1004, 1005, 1015, 2999, 5000],
        do: assert(CloseCode.sendable(code) == 1000)
  end
end
