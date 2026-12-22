defmodule Mojentic.LLM.Tools.FileSearchTimeTest do
  # Serial, because the clock of the library is replaced.
  use ExUnit.Case, async: false

  alias Mojentic.LLM.Tools.FilesystemGateway
  alias Mojentic.LLM.Tools.FindFilesByGlobTool
  alias Mojentic.LLM.Tools.FindFilesContainingTool
  alias Mojentic.LLM.Tools.FindLinesMatchingTool
  alias Mojentic.LLM.Tools.ParallelToolRunner
  alias Mojentic.LLM.Tools.SerialToolRunner
  alias Mojentic.LLM.Tools.ToolCallExecution

  # Each reading moves the time by one hour, so each part of a search takes one hour.
  defmodule HourlyClock do
    @behaviour Mojentic.Clock

    @hour 3_600_000

    def hours(count), do: count * @hour

    @impl true
    def monotonic_ms,
      do: :atomics.add_get(Application.fetch_env!(:mojentic, :hourly_clock), 1, @hour)

    @impl true
    def os_time_ms, do: 0

    @impl true
    def utc_now, do: ~U[2026-01-01 00:00:00Z]

    @impl true
    def sleep(_milliseconds), do: :ok
  end

  setup do
    base_path = Path.join(System.tmp_dir!(), "mojentic_time_test_#{:rand.uniform(1_000_000)}")
    File.mkdir_p!(Path.join(base_path, "sub"))
    for name <- ["a.txt", "b.txt", "sub/c.txt"], do: File.write!(Path.join(base_path, name), "x")

    previous = Application.fetch_env!(:mojentic, :internal_clock)
    Application.put_env(:mojentic, :hourly_clock, :atomics.new(1, []))
    Application.put_env(:mojentic, :internal_clock, HourlyClock)

    on_exit(fn ->
      Application.put_env(:mojentic, :internal_clock, previous)
      Application.delete_env(:mojentic, :hourly_clock)
      File.rm_rf!(base_path)
    end)

    # The real timer of such a limit cannot end during a test.
    gateway = fn hours ->
      {:ok, fs} =
        FilesystemGateway.new(base_path, match_timeout_ms: HourlyClock.hours(hours))

      fs
    end

    %{gateway: gateway}
  end

  defp message(hours),
    do: "The pattern matching took longer than the limit of #{HourlyClock.hours(hours)} ms"

  test "a search of files adds the time of the pattern and of every file", %{gateway: gateway} do
    assert {:ok, files} = FilesystemGateway.find_files_containing(gateway.(4), ".", "x")
    assert Enum.sort(files) == ["a.txt", "b.txt", "sub/c.txt"]

    assert FilesystemGateway.find_files_containing(gateway.(3), ".", "x") ==
             {:error, message(3)}
  end

  test "a search of lines adds the time of the pattern and of the lines", %{gateway: gateway} do
    assert {:ok, [_]} = FilesystemGateway.find_lines_matching(gateway.(2), ".", "a.txt", "x")

    assert FilesystemGateway.find_lines_matching(gateway.(1), ".", "a.txt", "x") ==
             {:error, message(1)}
  end

  test "a glob search adds the time of the pattern and of every directory", %{gateway: gateway} do
    assert {:ok, [_, _, _]} = FilesystemGateway.find_files_by_glob(gateway.(3), ".", "**/*.txt")

    assert FilesystemGateway.find_files_by_glob(gateway.(2), ".", "**/*.txt") ==
             {:error, message(2)}
  end

  test "the tools give the error to the model, in both runners", %{gateway: gateway} do
    fs = gateway.(1)

    tools =
      Enum.map(
        [FindFilesByGlobTool, FindFilesContainingTool, FindLinesMatchingTool],
        & &1.new(fs)
      )

    calls = [
      ToolCallExecution.new("1", "find_files_by_glob", %{"path" => ".", "pattern" => "*"}),
      ToolCallExecution.new("2", "find_files_containing", %{"path" => ".", "pattern" => "x"}),
      ToolCallExecution.new("3", "find_lines_matching", %{"path" => "a.txt", "pattern" => "x"})
    ]

    for runner <- [SerialToolRunner, ParallelToolRunner] do
      outcomes = runner.run_batch(calls, tools)
      assert Enum.map(outcomes, & &1.id) == ["1", "2", "3"]

      for outcome <- outcomes do
        refute outcome.ok?
        assert String.ends_with?(outcome.error, message(1))
      end
    end
  end
end
