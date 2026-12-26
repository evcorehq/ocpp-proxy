defmodule OcppProxy.CloseCode do
  @moduledoc """
  WebSocket close codes. RFC 6455 section 7.4.1 reserves some codes for local
  use, so the proxy cannot pass them on in a close frame.
  """

  @doc """
  The code to send when the other side ended with `code`. A lost connection
  (1006) becomes 1001 (going away) and a close without a code becomes 1000.
  """
  @spec sendable(non_neg_integer() | nil) :: 1000..4999
  def sendable(code) when code in [1000, 1001, 1002, 1003] or code in 1007..1014, do: code
  def sendable(code) when code in 3000..4999, do: code
  def sendable(1006), do: 1001
  def sendable(_code), do: 1000
end
