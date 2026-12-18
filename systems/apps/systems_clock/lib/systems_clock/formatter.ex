defmodule SystemsClock.Formatter do
  @moduledoc """
  ExUnit formatter that prints `SystemsClock.report/0` for each failed test
  that ran on a manual clock: the clock's moves and where each process in
  scope waited. It also prints each finished test file's duration as
  `beam-test-file apps/APP/test/FILE SECONDS`, which
  `scripts/ci/beam_test_shard.exs --timings` reads. Run it beside the CLI
  formatter:

      mix test --formatter ExUnit.CLIFormatter --formatter SystemsClock.Formatter

  ExUnit runs `async: false` modules one at a time, so a synchronous module's
  duration is its wall time from start to finish. That includes `setup_all`,
  `on_exit` callbacks and other teardown, which test times leave out. When
  that time is at least 5 seconds more than the sum of its tests' times, the
  formatter also prints `beam-module-overhead`. Asynchronous modules overlap,
  so their duration stays the sum of their tests' times. Files with at least
  30 seconds also report their three longest tests.
  """
  use GenServer

  @overhead_report_micros 5_000_000
  @slow_file_micros 30_000_000

  @impl true
  def init(opts) do
    if :ets.whereis(__MODULE__) == :undefined do
      :ets.new(__MODULE__, [:named_table, :public, :set])
    end

    # ast-grep-ignore: ex-harness-real-clock -- CI file wall time for beam_test_shard; no test result reads it
    clock = Keyword.get(opts, :clock, fn -> System.monotonic_time(:microsecond) end)
    {:ok, %{clock: clock, started: %{}}}
  end

  @impl true
  def handle_cast({:test_finished, %ExUnit.Test{state: {:failed, _}} = test}, state) do
    case SystemsClock.report() do
      nil -> :ok
      report -> IO.puts("\n#{inspect(test.module)} #{test.name}\n#{report}\n")
    end

    :ets.delete(__MODULE__, :report)
    {:noreply, state}
  end

  def handle_cast({:test_finished, _test}, state) do
    :ets.delete(__MODULE__, :report)
    {:noreply, state}
  end

  def handle_cast({:module_started, %ExUnit.TestModule{name: name}}, state) do
    {:noreply, put_in(state.started[name], state.clock.())}
  end

  def handle_cast({:module_finished, %ExUnit.TestModule{name: name} = module}, state) do
    {started, started_by_module} = Map.pop(state.started, name)
    report_file(module, started && state.clock.() - started)
    {:noreply, %{state | started: started_by_module}}
  end

  def handle_cast(_event, state), do: {:noreply, state}

  defp report_file(%ExUnit.TestModule{file: file, tests: tests}, wall_micros) do
    case Regex.run(~r{(apps/[^/]+/test/.+_test\.exs)$}, file || "") do
      [_, path] ->
        test_micros = tests |> Enum.map(&(&1.time || 0)) |> Enum.sum()

        micros =
          if wall_micros && synchronous?(tests),
            do: max(wall_micros, test_micros),
            else: test_micros

        IO.puts("beam-test-file #{path} #{seconds(micros)}")

        if micros - test_micros >= @overhead_report_micros do
          IO.puts(
            "beam-module-overhead #{path} #{seconds(micros - test_micros)}s " <>
              "(tests=#{seconds(test_micros)}s)"
          )
        end

        if micros >= @slow_file_micros, do: report_slow_tests(path, tests)

      nil ->
        :ok
    end
  end

  # ExUnit tags each test it runs with its module's `:async` option. A module
  # with no test that ran had no `setup_all` either.
  defp synchronous?(tests), do: Enum.any?(tests, &(&1.tags[:async] == false))

  defp report_slow_tests(path, tests) do
    tests
    |> Enum.filter(&((&1.time || 0) > 0))
    |> Enum.sort_by(& &1.time, :desc)
    |> Enum.take(3)
    |> Enum.each(fn test ->
      seconds = Float.round(test.time / 1_000_000, 3)
      IO.puts("beam-slow-test #{path} #{seconds}s #{inspect(test.name)}")
    end)
  end

  defp seconds(micros), do: Float.round(micros / 1_000_000, 1)
end
