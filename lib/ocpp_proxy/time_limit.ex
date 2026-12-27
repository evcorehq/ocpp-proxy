defmodule OcppProxy.TimeLimit do
  @moduledoc """
  Runs a function with a hard time limit.

  The timeout of a database query counts from the moment that the database
  answers its cancel request. With a frozen database that takes over 20
  seconds, too long for a station that waits.
  """

  @doc "Returns the result, or `{:error, reason}` when the function fails or takes too long."
  @spec run((-> result), pos_integer()) :: {:ok, result} | {:error, term()} when result: var
  def run(fun, time) do
    caller = self()
    answer = make_ref()
    {pid, ref} = spawn_monitor(fn -> send(caller, {answer, outcome(fun)}) end)

    receive do
      {^answer, outcome} ->
        Process.demonitor(ref, [:flush])
        outcome

      {:DOWN, ^ref, :process, ^pid, reason} ->
        {:error, reason}
    after
      time ->
        Process.demonitor(ref, [:flush])
        Process.exit(pid, :kill)
        forget(answer)
        {:error, :timeout}
    end
  end

  defp outcome(fun) do
    {:ok, fun.()}
  rescue
    error -> {:error, error}
  end

  # The answer can arrive at the last moment.
  defp forget(answer) do
    receive do
      {^answer, _outcome} -> :ok
    after
      0 -> :ok
    end
  end
end
