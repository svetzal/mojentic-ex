defmodule Mojentic.LLM.Tools.TimeLimit do
  @moduledoc false
  # Runs work that can take very long, such as a match with a pattern from a model, in a
  # process that can be stopped. Several runs can share one limit: each gives back the time
  # that is left for the next.
  #
  # The worker is linked, so it stops when the caller is stopped. When a run returns, the
  # worker is gone, and the mailbox and links of the caller are as they were.

  alias Mojentic.Clock

  @doc """
  Runs a function and gives its result with the time that is left. Raises, exits or throws
  in the caller when the function does.
  """
  @spec run(timeout(), (-> result)) :: {:ok, result, timeout()} | {:error, :timeout}
        when result: term()
  def run(limit, fun) do
    started = Clock.monotonic_ms()
    caller = self()
    reply = make_ref()

    {worker, monitor} =
      Process.spawn(fn -> send(caller, {reply, attempt(fun)}) end, [:link, :monitor])

    outcome =
      receive do
        {^reply, outcome} -> outcome
        {:DOWN, ^monitor, :process, ^worker, reason} -> {:stopped, reason}
      after
        limit -> :timeout
      end

    clean_up(worker, monitor, reply)
    finish(outcome, time_left(limit, Clock.monotonic_ms() - started))
  end

  defp attempt(fun) do
    {:ok, fun.()}
  catch
    kind, reason -> {:raised, kind, reason, __STACKTRACE__}
  end

  # A fresh monitor also reports a worker that is gone already.
  defp clean_up(worker, monitor, reply) do
    Process.unlink(worker)
    Process.exit(worker, :kill)
    Process.demonitor(monitor, [:flush])
    gone = Process.monitor(worker)

    receive do
      {:DOWN, ^gone, :process, ^worker, _reason} -> :ok
    end

    # The worker sends nothing after this point. A caller that traps exits can have its exit.
    receive do
      {:EXIT, ^worker, _reason} -> :ok
    after
      0 -> :ok
    end

    receive do
      {^reply, _late_outcome} -> :ok
    after
      0 -> :ok
    end
  end

  defp time_left(:infinity, _elapsed), do: :infinity
  defp time_left(limit, elapsed), do: limit - elapsed

  defp finish({:raised, kind, reason, stacktrace}, _left),
    do: :erlang.raise(kind, reason, stacktrace)

  defp finish({:stopped, reason}, _left), do: exit(reason)
  defp finish(:timeout, _left), do: {:error, :timeout}
  defp finish({:ok, _result}, left) when left < 0, do: {:error, :timeout}
  defp finish({:ok, result}, left), do: {:ok, result, left}
end
