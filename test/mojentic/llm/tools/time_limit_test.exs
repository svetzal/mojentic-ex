defmodule Mojentic.LLM.Tools.TimeLimitTest do
  use ExUnit.Case, async: true

  alias Mojentic.LLM.Tools.TimeLimit

  # Failure bound for the delivery of messages.
  @bound 2_000

  # A worker that never finishes, so that no result can race the limit.
  defp block_forever(observer) do
    send(observer, {:worker, self()})

    receive do
      :never -> :ok
    end
  end

  defp assert_undisturbed(fun) do
    send(self(), :earlier_message)
    before = Process.info(self(), [:messages, :links, :monitors])
    result = fun.()
    assert Process.info(self(), [:messages, :links, :monitors]) == before
    result
  end

  for trap_exit <- [false, true] do
    describe "with trap_exit #{trap_exit}" do
      setup do
        Process.flag(:trap_exit, unquote(trap_exit))
        :ok
      end

      test "gives the result and leaves nothing behind" do
        assert {:ok, {:found, worker}, :infinity} =
                 assert_undisturbed(fn ->
                   TimeLimit.run(:infinity, fn -> {:found, self()} end)
                 end)

        assert worker != self()
        refute Process.alive?(worker)
      end

      test "stops work that passes the limit and leaves nothing behind" do
        workers = :ets.new(:workers, [:public])

        assert {:error, :timeout} =
                 assert_undisturbed(fn ->
                   TimeLimit.run(0, fn ->
                     :ets.insert(workers, {:worker, self()})
                     block_forever(self())
                   end)
                 end)

        for {:worker, worker} <- :ets.tab2list(workers), do: refute(Process.alive?(worker))
      end

      test "raises in the caller and leaves nothing behind" do
        assert_undisturbed(fn ->
          assert_raise ArgumentError, "bad", fn ->
            TimeLimit.run(:infinity, fn -> raise ArgumentError, "bad" end)
          end

          assert catch_throw(TimeLimit.run(:infinity, fn -> throw(:ball) end)) == :ball
          assert catch_exit(TimeLimit.run(:infinity, fn -> exit(:gone) end)) == :gone
        end)
      end
    end
  end

  test "exits in a caller that traps exits when the worker is stopped from outside" do
    Process.flag(:trap_exit, true)

    assert_undisturbed(fn ->
      assert catch_exit(TimeLimit.run(:infinity, fn -> Process.exit(self(), :kill) end)) ==
               :killed
    end)
  end

  test "stops the worker when the caller is stopped" do
    test_process = self()
    caller = spawn(fn -> TimeLimit.run(:infinity, fn -> block_forever(test_process) end) end)

    assert_receive {:worker, worker}, @bound
    monitor = Process.monitor(worker)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}, @bound
  end
end
