defmodule SystemsClock.FormatterTest do
  # Not async: the formatter's table is shared with the formatter of this run.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias SystemsClock.Formatter

  @file_path "/repo/systems/apps/demo/test/demo_test.exs"
  # The pattern `scripts/ci/beam_test_shard.exs --timings` reads.
  @shard_line ~r/beam-test-file (apps\/\S+_test\.exs) ([\d.]+)\s*$/

  setup do
    Process.put(:now_us, 0)
    {:ok, state} = Formatter.init(clock: fn -> Process.get(:now_us) end)
    %{state: state}
  end

  test "a synchronous module reports its wall time, setup_all and teardown included", %{
    state: state
  } do
    output = run_module(state, async: false, test_seconds: [2, 3], wall_seconds: 12)

    assert shard_seconds(output) == 12.0
    assert output =~ "beam-module-overhead apps/demo/test/demo_test.exs 7.0s (tests=5.0s)"
  end

  test "a synchronous module under 5 seconds of overhead reports no overhead line", %{
    state: state
  } do
    output = run_module(state, async: false, test_seconds: [2, 3], wall_seconds: 9)

    assert shard_seconds(output) == 9.0
    refute output =~ "beam-module-overhead"
  end

  test "an asynchronous module reports the sum of its test times", %{state: state} do
    output = run_module(state, async: true, test_seconds: [2, 3], wall_seconds: 60)

    assert shard_seconds(output) == 5.0
    refute output =~ "beam-module-overhead"
  end

  test "test times are the floor when the wall time is shorter or unknown", %{state: state} do
    assert state
           |> run_module(async: false, test_seconds: [2, 3], wall_seconds: 1)
           |> shard_seconds() == 5.0

    module = test_module(async: false, test_seconds: [4])

    output =
      capture_io(fn -> Formatter.handle_cast({:module_finished, module}, state) end)

    assert shard_seconds(output) == 4.0
  end

  test "a slow synchronous file reports its slowest tests", %{state: state} do
    output = run_module(state, async: false, test_seconds: [1, 2], wall_seconds: 40)

    assert shard_seconds(output) == 40.0
    assert output =~ "beam-slow-test apps/demo/test/demo_test.exs 2.0s :t1"
  end

  test "a finished test clears the saved clock report, and a new formatter keeps the table", %{
    state: state
  } do
    :ets.insert(Formatter, {:report, :stale})
    test = %ExUnit.Test{name: :t, module: __MODULE__, state: nil, time: 0, tags: %{}}

    assert capture_io(fn -> Formatter.handle_cast({:test_finished, test}, state) end) == ""
    assert :ets.lookup(Formatter, :report) == []
    assert {:ok, _state} = Formatter.init([])
    assert :ets.whereis(Formatter) != :undefined
  end

  defp run_module(state, opts) do
    module = test_module(opts)

    capture_io(fn ->
      {:noreply, state} = Formatter.handle_cast({:module_started, module}, state)
      Process.put(:now_us, opts[:wall_seconds] * 1_000_000)
      {:noreply, state} = Formatter.handle_cast({:module_finished, module}, state)
      assert state.started == %{}
    end)
  end

  defp test_module(opts) do
    tests =
      opts[:test_seconds]
      |> Enum.with_index()
      |> Enum.map(fn {seconds, index} ->
        %ExUnit.Test{
          name: :"t#{index}",
          module: Demo,
          state: nil,
          time: seconds * 1_000_000,
          tags: %{async: opts[:async]}
        }
      end)

    %ExUnit.TestModule{name: Demo, file: @file_path, tests: tests}
  end

  defp shard_seconds(output) do
    [line] = output |> String.split("\n") |> Enum.filter(&(&1 =~ "beam-test-file"))
    [_, "apps/demo/test/demo_test.exs", seconds] = Regex.run(@shard_line, line)
    String.to_float(seconds)
  end
end
