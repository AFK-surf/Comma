defmodule SalixAnalytics.TypedSinkWorkerTest do
  require SystemsRuntime.Proc

  use SystemsClock.Case, async: false
  use SystemsClock.Test, scope: ["Elixir.SalixStore", "Elixir.SalixAnalytics"]
  alias SalixAnalytics.TypedSinkWorker

  defmodule BlockedSink do
    def insert(rows) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.Proc.whereis(:typed_sink_test_owner),
        {:writing, SystemsRuntime.Proc.self(), rows}
      )

      SystemsRuntime.Proc.receive do
        :release -> {:ok, length(rows)}
        :fail -> {:error, :offline}
      end
    end
  end

  defmodule PartialSink do
    def insert(rows) do
      agent = SystemsRuntime.Proc.whereis(:partial_sink_state)

      Agent.get_and_update(agent, fn state ->
        seen = state.seen ++ [Enum.map(rows, & &1.id)]

        {ok_count, failed_indices_rev, succeeded_rev, next_failures} =
          rows
          |> Enum.with_index()
          |> Enum.reduce(
            {0, [], [], state.failures},
            fn {row, idx}, {ok, failed, succeeded_acc, failures} ->
              case Map.get(failures, row.id, 0) do
                n when n == :always ->
                  {ok, [idx | failed], succeeded_acc, failures}

                n when is_integer(n) and n > 0 ->
                  {ok, [idx | failed], succeeded_acc, Map.put(failures, row.id, n - 1)}

                _ ->
                  {ok + 1, failed, [row.id | succeeded_acc], failures}
              end
            end
          )

        result =
          case Enum.reverse(failed_indices_rev) do
            [] -> {:ok, ok_count}
            failed -> {:partial, ok_count, failed}
          end

        succeeded = Map.get(state, :succeeded, []) ++ Enum.reverse(succeeded_rev)
        {result, Map.merge(state, %{seen: seen, failures: next_failures, succeeded: succeeded})}
      end)
    end
  end

  defmodule InvalidPartialSink do
    def insert(_rows) do
      Agent.get(SystemsRuntime.Proc.whereis(:invalid_partial_result), & &1)
    end
  end

  defmodule ShutdownSink do
    def insert(rows) do
      case Agent.get(SystemsRuntime.Proc.whereis(:shutdown_sink_mode), & &1) do
        :ok -> {:ok, length(rows)}
        :fail -> {:error, :offline}
      end
    end
  end

  setup context do
    Process.register(SystemsRuntime.Proc.self(), :typed_sink_test_owner)

    worker =
      start_supervised!(
        Supervisor.child_spec(
          {TypedSinkWorker,
           name: :bounded_sink_test, sink: BlockedSink, max_buffer: 3, batch_size: 2, flush_ms: 5},
          shutdown: if(context[:short_shutdown], do: 50, else: 500)
        )
      )

    on_exit(fn ->
      if pid = SystemsRuntime.Proc.whereis(:bounded_sink_test),
        do: SystemsRuntime.Proc.exit(pid, :kill)
    end)

    %{worker: worker}
  end

  test "slow ClickHouse does not block admission, and concurrent producers stay bounded", %{
    worker: worker
  } do
    assert :ok = TypedSinkWorker.enqueue([%{id: 0}], server: :bounded_sink_test)
    settle_receive({:writing, ^worker, [%{id: 0}]})

    tasks =
      for id <- 1..40 do
        SystemsRuntime.Task.async(fn ->
          TypedSinkWorker.enqueue([%{id: id}], server: :bounded_sink_test)
        end)
      end

    results = Enum.map(tasks, &settled_await/1)
    assert Enum.count(results, &(&1 == :ok)) == 2
    assert Enum.count(results, &(&1 == {:error, :queue_full})) == 38
    assert :ets.info(:bounded_sink_test, :size) == 7
    assert {:message_queue_len, 0} = Process.info(worker, :message_queue_len)

    SystemsRuntime.Proc.send(worker, :release)
    settle_receive({:writing, ^worker, rows})
    assert length(rows) == 2
    SystemsRuntime.Proc.send(worker, :release)
  end

  test "worker failure loses only the disposable buffer and replacement accepts rows", %{
    worker: worker
  } do
    assert :ok = TypedSinkWorker.enqueue([%{id: 1}], server: :bounded_sink_test)
    settle_receive({:writing, ^worker, _})
    ref = SystemsRuntime.Proc.monitor(worker)
    SystemsRuntime.Proc.exit(worker, :kill)
    settle_receive({:DOWN, ^ref, :process, ^worker, :killed})
    stop_supervised!(:bounded_sink_test)

    assert {:error, :unavailable} =
             TypedSinkWorker.enqueue([%{id: 2}], server: :bounded_sink_test)

    replacement =
      start_supervised!(
        {TypedSinkWorker, name: :bounded_sink_test, sink: BlockedSink, flush_ms: 5}
      )

    assert :ok = TypedSinkWorker.enqueue([%{id: 3}], server: :bounded_sink_test)
    settle_receive({:writing, ^replacement, [%{id: 3}]})
    SystemsRuntime.Proc.send(replacement, :release)
  end

  test "graceful shutdown drains all batches and rejects new rows", %{worker: worker} do
    assert :ok = TypedSinkWorker.enqueue([%{id: 1}], server: :bounded_sink_test)
    settle_receive({:writing, ^worker, [%{id: 1}]})
    assert :ok = TypedSinkWorker.enqueue([%{id: 2}, %{id: 3}], server: :bounded_sink_test)
    stopper = SystemsRuntime.Task.async(fn -> GenServer.stop(worker, :normal, 2_000) end)
    SystemsRuntime.Proc.send(worker, :release)
    settle_receive({:writing, ^worker, rows})
    assert Enum.map(rows, & &1.id) == [2, 3]

    assert {:error, :unavailable} =
             TypedSinkWorker.enqueue([%{id: 4}], server: :bounded_sink_test)

    SystemsRuntime.Proc.send(worker, :release)
    assert settled_await(stopper) == :ok
  end

  @tag :short_shutdown
  test "a blocked dependency cannot exceed the supervisor shutdown budget", %{worker: worker} do
    assert :ok = TypedSinkWorker.enqueue([%{id: 1}], server: :bounded_sink_test)
    settle_receive({:writing, ^worker, _})
    ref = SystemsRuntime.Proc.monitor(worker)
    stop_supervised!(:bounded_sink_test)
    settle_receive({:DOWN, ^ref, :process, ^worker, :killed})

    assert {:error, :unavailable} =
             TypedSinkWorker.enqueue([%{id: 2}], server: :bounded_sink_test)
  end

  test "slow telemetry handlers stay off the admission path", %{worker: worker} do
    owner = SystemsRuntime.Proc.self()
    handler = {__MODULE__, SystemsRuntime.Proc.make_ref()}

    # Block only this test's worker. The application's own TypedSinkWorker
    # emits the same event, and blocking it would stall every later caller.
    SystemsRuntime.Telemetry.attach(
      handler,
      [:salix, :reporting, :queue],
      fn _, _, _, _ ->
        if SystemsRuntime.Proc.self() == worker do
          SystemsRuntime.Proc.send(owner, {:handler, SystemsRuntime.Proc.self()})
          SystemsRuntime.Proc.receive(do: (:continue -> :ok))
        end
      end,
      nil
    )

    on_exit(fn -> SystemsRuntime.Telemetry.detach(handler) end)
    settle_receive({:handler, ^worker})

    task =
      SystemsRuntime.Task.async(fn ->
        TypedSinkWorker.enqueue([%{id: 1}], server: :bounded_sink_test)
      end)

    assert settled_await(task) == :ok
    SystemsRuntime.Telemetry.detach(handler)
    SystemsRuntime.Proc.send(worker, :continue)
    settle_receive({:writing, ^worker, _})
    SystemsRuntime.Proc.send(worker, :release)
  end

  test "partial failures clear succeeded rows immediately and retry only failed entries until recovery" do
    {:ok, state_pid} = Agent.start_link(fn -> %{seen: [], failures: %{2 => 1}} end)
    Process.register(state_pid, :partial_sink_state)

    worker =
      start_supervised!(
        {TypedSinkWorker,
         name: :partial_recovery_worker,
         sink: PartialSink,
         retry_on_error: true,
         max_retries: 3,
         batch_size: 10,
         flush_ms: 60_000}
      )

    assert :ok =
             TypedSinkWorker.enqueue([%{id: 1}, %{id: 2}, %{id: 3}],
               server: :partial_recovery_worker
             )

    assert {:partial, 2, [1]} = TypedSinkWorker.flush(worker)
    assert Agent.get(state_pid, & &1.seen) == [[1, 2, 3]]

    # Only the failed row remains and recovers on the next flush; 1 and 3 are never replayed.
    assert {:ok, 1} = TypedSinkWorker.flush(worker)
    assert Agent.get(state_pid, & &1.seen) == [[1, 2, 3], [2]]
    assert :ok = TypedSinkWorker.flush(worker)
  end

  test "permanently failing entries are dropped after max_retries and unblock subsequent rows" do
    {:ok, state_pid} = Agent.start_link(fn -> %{seen: [], failures: %{2 => :always}} end)
    Process.register(state_pid, :partial_sink_state)

    owner = SystemsRuntime.Proc.self()
    handler = {__MODULE__, :max_retries_drop, SystemsRuntime.Proc.make_ref()}

    SystemsRuntime.Telemetry.attach(
      handler,
      [:salix, :reporting, :drop],
      fn _, measurements, metadata, _ ->
        if metadata.sink == "llm_usage" do
          SystemsRuntime.Proc.send(owner, {:dropped, measurements.value})
        end
      end,
      nil
    )

    on_exit(fn -> SystemsRuntime.Telemetry.detach(handler) end)

    worker =
      start_supervised!(
        {TypedSinkWorker,
         name: :partial_max_retries_worker,
         sink: PartialSink,
         sink_name: "llm_usage",
         retry_on_error: true,
         max_retries: 3,
         max_buffer: 3,
         batch_size: 10,
         flush_ms: 60_000}
      )

    assert :ok =
             TypedSinkWorker.enqueue([%{id: 1}, %{id: 2}, %{id: 3}],
               server: :partial_max_retries_worker
             )

    # Attempt 1: 1 and 3 succeed and are cleared; 2 stays.
    assert {:partial, 2, [1]} = TypedSinkWorker.flush(worker)
    # Attempt 2: only 2 is retried.
    assert {:partial, 0, [0]} = TypedSinkWorker.flush(worker)
    # Attempt 3: 2 hits max_retries=3 and is dropped.
    assert {:partial, 0, [0]} = TypedSinkWorker.flush(worker)
    assert_received {:dropped, 1}

    # Queue is now empty and accepts new rows cleanly.
    assert :ok = TypedSinkWorker.enqueue([%{id: 4}], server: :partial_max_retries_worker)
    assert {:ok, 1} = TypedSinkWorker.flush(worker)
    assert Agent.get(state_pid, & &1.seen) == [[1, 2, 3], [2], [2], [4]]
  end

  test "invalid partial results fail closed and retain all entries without silent deletion" do
    result_agent = start_supervised!({Agent, fn -> {:partial, 0, [99]} end})
    Process.register(result_agent, :invalid_partial_result)

    worker =
      start_supervised!(
        {TypedSinkWorker,
         name: :invalid_partial_worker,
         sink: InvalidPartialSink,
         retry_on_error: true,
         max_retries: :infinity,
         batch_size: 10,
         flush_ms: 60_000}
      )

    rows = [%{id: 1}, %{id: 2}, %{id: 3}]
    assert :ok = TypedSinkWorker.enqueue(rows, server: :invalid_partial_worker)

    for invalid_result <- [
          {:partial, 0, [99]},
          {:partial, 2, []},
          {:partial, 1, [0, 0]}
        ] do
      Agent.update(result_agent, fn _ -> invalid_result end)
      assert ^invalid_result = TypedSinkWorker.flush(worker)

      retained =
        :ets.tab2list(:invalid_partial_worker)
        |> Enum.filter(&(tuple_size(&1) == 3))
        |> Enum.map(&elem(&1, 2).id)
        |> Enum.sort()

      assert retained == [1, 2, 3]
    end
  end

  test "graceful shutdown emits no drop telemetry when drained and exact count when entries remain" do
    mode_agent = start_supervised!({Agent, fn -> :ok end})
    Process.register(mode_agent, :shutdown_sink_mode)

    owner = SystemsRuntime.Proc.self()
    handler = {__MODULE__, :shutdown_drop_handler, SystemsRuntime.Proc.make_ref()}

    SystemsRuntime.Telemetry.attach(
      handler,
      [:salix, :reporting, :drop],
      fn _, measurements, metadata, _ ->
        if metadata.sink == "llm_usage" do
          SystemsRuntime.Proc.send(owner, {:shutdown_dropped, measurements.value})
        end
      end,
      nil
    )

    on_exit(fn -> SystemsRuntime.Telemetry.detach(handler) end)

    # Case 1: drain succeeds on shutdown -> no :drop telemetry.
    ok_worker =
      start_supervised!(
        Supervisor.child_spec(
          {TypedSinkWorker,
           name: :shutdown_drain_ok_worker,
           sink: ShutdownSink,
           sink_name: "llm_usage",
           retry_on_error: true,
           max_retries: 5,
           batch_size: 10,
           flush_ms: 60_000},
          id: :shutdown_drain_ok_worker
        )
      )

    assert :ok =
             TypedSinkWorker.enqueue([%{id: 1}, %{id: 2}], server: :shutdown_drain_ok_worker)

    assert :ok = GenServer.stop(ok_worker, :normal, 2_000)
    refute_received {:shutdown_dropped, _}

    # Case 2: drain fails on shutdown with retry_on_error: true -> emits exact remaining count.
    Agent.update(mode_agent, fn _ -> :fail end)

    fail_worker =
      start_supervised!(
        Supervisor.child_spec(
          {TypedSinkWorker,
           name: :shutdown_drain_fail_worker,
           sink: ShutdownSink,
           sink_name: "llm_usage",
           retry_on_error: true,
           max_retries: 5,
           batch_size: 10,
           flush_ms: 60_000},
          id: :shutdown_drain_fail_worker
        )
      )

    assert :ok =
             TypedSinkWorker.enqueue([%{id: 1}, %{id: 2}, %{id: 3}],
               server: :shutdown_drain_fail_worker
             )

    assert :ok = GenServer.stop(fail_worker, :normal, 2_000)
    assert_received {:shutdown_dropped, 3}
  end

  test "cross-batch retry rotation delivers healthy entries behind failing batch without starvation" do
    state_pid =
      start_supervised!(
        {Agent, fn -> %{seen: [], succeeded: [], failures: %{a1: :always, a2: :always}} end}
      )

    Process.register(state_pid, :partial_sink_state)

    worker =
      start_supervised!(
        {TypedSinkWorker,
         name: :fair_rotation_worker,
         sink: PartialSink,
         retry_on_error: true,
         max_retries: :infinity,
         batch_size: 2,
         max_buffer: 5,
         flush_ms: 60_000}
      )

    assert :ok =
             TypedSinkWorker.enqueue([%{id: :a1}, %{id: :a2}, %{id: :b3}],
               server: :fair_rotation_worker
             )

    # Flush 1: tries [a1, a2], both fail and rotate behind untried b3.
    assert {:partial, 0, [0, 1]} = TypedSinkWorker.flush(worker)
    assert Agent.get(state_pid, & &1.succeeded) == []

    # Flush 2: b3 is prioritized ahead of failed entries, succeeds once, and leaves ETS.
    assert {:partial, 1, [1]} = TypedSinkWorker.flush(worker)
    assert Agent.get(state_pid, & &1.succeeded) == [:b3]

    retained_before_recovery =
      :ets.tab2list(:fair_rotation_worker)
      |> Enum.filter(&(tuple_size(&1) == 3))
      |> Enum.map(&elem(&1, 2).id)
      |> Enum.sort()

    assert retained_before_recovery == [:a1, :a2]

    # Flush 3: while a1/a2 still fail, b3 is never replayed.
    assert {:partial, 0, [0, 1]} = TypedSinkWorker.flush(worker)
    assert Agent.get(state_pid, & &1.succeeded) == [:b3]

    # Recover a1 and a2: both succeed once and b3 is never replayed.
    Agent.update(state_pid, fn s -> %{s | failures: %{}} end)
    assert {:ok, 2} = TypedSinkWorker.flush(worker)
    assert :ets.tab2list(:fair_rotation_worker) |> Enum.count(&(tuple_size(&1) == 3)) == 0
    assert Agent.get(state_pid, & &1.succeeded) == [:b3, :a2, :a1]
    assert Agent.get(state_pid, & &1.seen) == [[:a1, :a2], [:b3, :a1], [:a2, :a1], [:a2, :a1]]
  end

  test "failing entries rotate strictly round-robin and newly enqueued entries flush within bounded FIFO turns" do
    state_pid =
      start_supervised!(
        {Agent,
         fn ->
           %{seen: [], succeeded: [], failures: %{1 => :always, 2 => :always, 3 => :always}}
         end}
      )

    Process.register(state_pid, :partial_sink_state)

    worker =
      start_supervised!(
        {TypedSinkWorker,
         name: :strict_round_robin_worker,
         sink: PartialSink,
         retry_on_error: true,
         max_retries: :infinity,
         batch_size: 2,
         max_buffer: 6,
         flush_ms: 60_000}
      )

    assert :ok =
             TypedSinkWorker.enqueue([%{id: 1}, %{id: 2}, %{id: 3}],
               server: :strict_round_robin_worker
             )

    assert {:partial, 0, [0, 1]} = TypedSinkWorker.flush(worker)
    assert {:partial, 0, [0, 1]} = TypedSinkWorker.flush(worker)
    assert {:partial, 0, [0, 1]} = TypedSinkWorker.flush(worker)
    assert Agent.get(state_pid, & &1.seen) == [[1, 2], [3, 1], [2, 3]]

    # Enqueue healthy entry 4 mid-rotation: unified FIFO serves [1, 2] then [3, 4], clearing 4 in bounded turns.
    assert :ok = TypedSinkWorker.enqueue([%{id: 4}], server: :strict_round_robin_worker)
    assert {:partial, 0, [0, 1]} = TypedSinkWorker.flush(worker)
    assert {:partial, 1, [0]} = TypedSinkWorker.flush(worker)
    assert Agent.get(state_pid, & &1.seen) == [[1, 2], [3, 1], [2, 3], [1, 2], [3, 4]]
    assert Agent.get(state_pid, & &1.succeeded) == [4]

    retained =
      :ets.tab2list(:strict_round_robin_worker)
      |> Enum.filter(&(tuple_size(&1) == 3))
      |> Enum.map(&elem(&1, 2).id)
      |> Enum.sort()

    assert retained == [1, 2, 3]
  end

  test "continuous fresh batches never starve a retried entry (batch_size 2 and batch_size 1)" do
    # Case 1: batch_size: 2, max_buffer: 5 — a1 fails once then recovers while full fresh batches keep arriving.
    state_pid =
      start_supervised!(
        {Agent, fn -> %{seen: [], succeeded: [], failures: %{a1: 1}} end},
        id: :reverse_starvation_state_b2
      )

    Process.register(state_pid, :partial_sink_state)

    worker_b2 =
      start_supervised!(
        {TypedSinkWorker,
         name: :reverse_starvation_b2_worker,
         sink: PartialSink,
         retry_on_error: true,
         max_retries: :infinity,
         batch_size: 2,
         max_buffer: 5,
         flush_ms: 60_000},
        id: :reverse_starvation_b2_worker
      )

    assert :ok =
             TypedSinkWorker.enqueue([%{id: :a1}, %{id: :b2}, %{id: :b3}],
               server: :reverse_starvation_b2_worker
             )

    # Flush 1: [a1, b2] -> a1 fails and re-enters queue tail; b2 succeeds.
    assert {:partial, 1, [0]} = TypedSinkWorker.flush(worker_b2)
    assert Agent.get(state_pid, & &1.succeeded) == [:b2]

    # Full fresh batch [b4, b5] arrives before flush 2; a1 still flushes on turn 2 with b3.
    assert :ok =
             TypedSinkWorker.enqueue([%{id: :b4}, %{id: :b5}],
               server: :reverse_starvation_b2_worker
             )

    assert {:ok, 2} = TypedSinkWorker.flush(worker_b2)
    assert Agent.get(state_pid, & &1.succeeded) == [:b2, :b3, :a1]

    # Another full fresh batch [b6, b7] arrives; remaining entries drain cleanly once each.
    assert :ok =
             TypedSinkWorker.enqueue([%{id: :b6}, %{id: :b7}],
               server: :reverse_starvation_b2_worker
             )

    assert {:ok, 2} = TypedSinkWorker.flush(worker_b2)
    assert {:ok, 2} = TypedSinkWorker.flush(worker_b2)
    assert :ets.tab2list(:reverse_starvation_b2_worker) |> Enum.count(&(tuple_size(&1) == 3)) == 0
    assert Agent.get(state_pid, & &1.succeeded) == [:b2, :b3, :a1, :b4, :b5, :b6, :b7]

    # Case 2: batch_size: 1, max_buffer: 5 — continuous fresh 1-row arrivals never starve a1.
    Agent.update(state_pid, fn _ -> %{seen: [], succeeded: [], failures: %{a1: 1}} end)

    worker_b1 =
      start_supervised!(
        {TypedSinkWorker,
         name: :reverse_starvation_b1_worker,
         sink: PartialSink,
         retry_on_error: true,
         max_retries: :infinity,
         batch_size: 1,
         max_buffer: 5,
         flush_ms: 60_000},
        id: :reverse_starvation_b1_worker
      )

    assert :ok =
             TypedSinkWorker.enqueue([%{id: :a1}, %{id: :b2}],
               server: :reverse_starvation_b1_worker
             )

    # Flush 1: [a1] fails and moves behind b2.
    assert {:partial, 0, [0]} = TypedSinkWorker.flush(worker_b1)

    # Fresh b3 arrives; flush 2 serves [b2].
    assert :ok = TypedSinkWorker.enqueue([%{id: :b3}], server: :reverse_starvation_b1_worker)
    assert {:ok, 1} = TypedSinkWorker.flush(worker_b1)

    # Fresh b4 arrives; flush 3 serves [a1] despite continuous arrivals.
    assert :ok = TypedSinkWorker.enqueue([%{id: :b4}], server: :reverse_starvation_b1_worker)
    assert {:ok, 1} = TypedSinkWorker.flush(worker_b1)
    assert Agent.get(state_pid, & &1.succeeded) == [:b2, :a1]

    # Remaining b3 and b4 drain once each.
    assert {:ok, 1} = TypedSinkWorker.flush(worker_b1)
    assert {:ok, 1} = TypedSinkWorker.flush(worker_b1)
    assert :ets.tab2list(:reverse_starvation_b1_worker) |> Enum.count(&(tuple_size(&1) == 3)) == 0
    assert Agent.get(state_pid, & &1.succeeded) == [:b2, :a1, :b3, :b4]
  end

  test "timer flush does not back off while untried entries remain and backs off once only failed entries remain" do
    stop_supervised!(:bounded_sink_test)

    state_pid =
      start_supervised!(
        {Agent, fn -> %{seen: [], succeeded: [], failures: %{a1: :always, a2: :always}} end}
      )

    Process.register(state_pid, :partial_sink_state)

    _worker =
      start_supervised!(
        {TypedSinkWorker,
         name: :untried_no_backoff_worker,
         sink: PartialSink,
         retry_on_error: true,
         max_retries: :infinity,
         batch_size: 2,
         max_buffer: 5,
         flush_ms: 50}
      )

    assert :ok =
             TypedSinkWorker.enqueue([%{id: :a1}, %{id: :a2}, %{id: :b3}],
               server: :untried_no_backoff_worker
             )

    # First timer at 50ms tries [a1, a2] and fails; b3 is still untried so next flush stays at 50ms.
    SystemsClock.run_for(50)
    assert Agent.get(state_pid, & &1.seen) == [[:a1, :a2]]
    assert Agent.get(state_pid, & &1.succeeded) == []

    # Second timer at +50ms (t=100ms) drains b3 without waiting 1_000ms.
    SystemsClock.run_for(50)
    assert Agent.get(state_pid, & &1.seen) == [[:a1, :a2], [:b3, :a1]]
    assert Agent.get(state_pid, & &1.succeeded) == [:b3]

    # Only failed entries [a2, a1] remain: timer backs off to 1_000ms.
    SystemsClock.run_for(900)
    assert Agent.get(state_pid, & &1.seen) == [[:a1, :a2], [:b3, :a1]]

    # At +1_000ms total since t=100ms (t=1_100ms), retry flush fires.
    SystemsClock.run_for(100)
    assert Agent.get(state_pid, & &1.seen) == [[:a1, :a2], [:b3, :a1], [:a2, :a1]]
  end
end
