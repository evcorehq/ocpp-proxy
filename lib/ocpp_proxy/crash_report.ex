defmodule OcppProxy.CrashReport do
  @moduledoc """
  Keeps passwords out of the log. The state and the messages of some processes
  hold the login of a station, and Erlang prints both when a process crashes.
  """

  @doc "For the callback `format_status/1` of a `GenServer`."
  @spec hide(:gen_server.format_status()) :: :gen_server.format_status()
  def hide(status) do
    Map.new(status, fn
      {part, _value} when part in [:state, :message] -> {part, :hidden}
      {:log, _events} -> {:log, []}
      other -> other
    end)
  end
end
