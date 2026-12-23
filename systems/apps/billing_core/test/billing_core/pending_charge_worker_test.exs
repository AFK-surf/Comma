defmodule BillingCore.Metering.PendingChargeWorkerTest do
  use SystemsClock.Case, async: false

  use SystemsClock.Test, scope: ["Elixir.SalixStore", "Elixir.BillingCore"]
  import ExUnit.CaptureLog

  alias BillingCore.Metering.PendingChargeWorker

  test "a restarted worker resumes the persisted workset through run_once" do
    test_pid = SystemsRuntime.Proc.self()

    run = fn opts ->
      SystemsRuntime.Proc.send(test_pid, {:sweep, opts[:limit]})

      %{
        selected_count: 1,
        charged_count: 1,
        backed_off_count: 0,
        failed_count: 0,
        pending_count: 0,
        expired_count: 0
      }
    end

    first_name = unique_name()

    first =
      start_supervised!(
        Supervisor.child_spec(
          {PendingChargeWorker, name: first_name, run: run, limit: 7},
          id: first_name
        )
      )

    SystemsRuntime.Proc.send(first, :run)
    settle_receive({:sweep, 7})
    GenServer.stop(first)

    second_name = unique_name()

    second =
      start_supervised!(
        Supervisor.child_spec(
          {PendingChargeWorker, name: second_name, run: run, limit: 7},
          id: second_name
        )
      )

    SystemsRuntime.Proc.send(second, :run)
    settle_receive({:sweep, 7})
  end

  test "logs one finite warning per configured no-progress window" do
    run = fn _opts ->
      %{
        selected_count: 3,
        charged_count: 0,
        backed_off_count: 3,
        failed_count: 0,
        pending_count: 3,
        expired_count: 0
      }
    end

    worker =
      start_supervised!(
        {PendingChargeWorker,
         name: unique_name(), run: run, stuck_sweep_threshold: 2, interval_ms: :timer.hours(1)}
      )

    log =
      capture_log(fn ->
        SystemsRuntime.Proc.send(worker, :run)
        settle_refute_receive(:never, 25)
        SystemsRuntime.Proc.send(worker, :run)
        settle_refute_receive(:never, 25)
        SystemsRuntime.Proc.send(worker, :run)
        settle_refute_receive(:never, 25)
      end)

    assert length(Regex.scan(~r/backlog made no progress/, log)) == 1
  end

  test "the no-progress warning says how many rows lack a price or failed, and the commonest of each" do
    run = fn _opts ->
      %{
        selected_count: 4,
        charged_count: 0,
        backed_off_count: 3,
        failed_count: 1,
        pending_count: 4,
        expired_count: 0,
        unpriced: %{"anthropic/claude-x" => 2, "openai/gpt-y" => 1},
        failed_reasons: %{"billing_account_surface_mismatch" => 1}
      }
    end

    worker =
      start_supervised!(
        {PendingChargeWorker,
         name: unique_name(), run: run, stuck_sweep_threshold: 1, interval_ms: :timer.hours(1)}
      )

    log =
      capture_log(fn ->
        SystemsRuntime.Proc.send(worker, :run)
        settle_refute_receive(:never, 25)
      end)

    assert log =~
             ~s(backlog made no progress sweeps=1 selected=4 pending=4 backed_off=3 failed=1) <>
               ~s( top_unpriced="anthropic/claude-x"/2) <>
               ~s( top_failed="billing_account_surface_mismatch"/1)
  end

  test "warns and emits replay missing-pricing telemetry when unpriced rows persist despite partial progress" do
    events = :ets.new(:missing_pricing_worker_events, [:duplicate_bag, :public])
    handler_id = "worker-missing-pricing-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler_id,
        [:billing, :pricing, :missing],
        fn _event, measurements, metadata, _config ->
          :ets.insert(events, {measurements, metadata})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    run = fn _opts ->
      %{
        selected_count: 3,
        charged_count: 1,
        backed_off_count: 2,
        failed_count: 0,
        pending_count: 2,
        expired_count: 0,
        unpriced: %{"anthropic/claude-x" => 2}
      }
    end

    worker =
      start_supervised!(
        {PendingChargeWorker,
         name: unique_name(), run: run, stuck_sweep_threshold: 2, interval_ms: :timer.hours(1)}
      )

    log =
      capture_log(fn ->
        SystemsRuntime.Proc.send(worker, :run)
        settle_refute_receive(:never, 25)
        SystemsRuntime.Proc.send(worker, :run)
        settle_refute_receive(:never, 25)
      end)

    refute log =~ "backlog made no progress"

    assert log =~
             ~s(billing pending charges remain unpriced sweeps=2 unpriced=2 selected=3 charged=1 pending=2 backed_off=2 failed=0 top_unpriced="anthropic/claude-x"/2)

    recorded = :ets.tab2list(events)
    assert length(recorded) == 4

    assert Enum.all?(recorded, fn {measurements, metadata} ->
             measurements == %{count: 1} and metadata.surface == "system" and
               metadata.phase == "replay"
           end)
  end

  test "no-progress warning suppresses duplicate unpriced warning while still emitting replay telemetry" do
    events = :ets.new(:missing_pricing_worker_noprog, [:duplicate_bag, :public])
    handler_id = "worker-missing-noprog-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler_id,
        [:billing, :pricing, :missing],
        fn _event, measurements, metadata, _config ->
          :ets.insert(events, {measurements, metadata})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    run = fn _opts ->
      %{
        selected_count: 2,
        charged_count: 0,
        backed_off_count: 2,
        failed_count: 0,
        pending_count: 2,
        expired_count: 0,
        unpriced: %{"openai/gpt-z" => 2}
      }
    end

    worker =
      start_supervised!(
        {PendingChargeWorker,
         name: unique_name(), run: run, stuck_sweep_threshold: 1, interval_ms: :timer.hours(1)}
      )

    log =
      capture_log(fn ->
        SystemsRuntime.Proc.send(worker, :run)
        settle_refute_receive(:never, 25)
      end)

    assert log =~ "backlog made no progress"
    refute log =~ "billing pending charges remain unpriced"
    assert length(:ets.tab2list(events)) == 2
  end

  test "warns when a single unpriced row crosses the attempt threshold across empty backoff sweeps" do
    calls = :counters.new(1, [])

    summaries = [
      %{
        selected_count: 1,
        charged_count: 0,
        backed_off_count: 1,
        failed_count: 0,
        pending_count: 1,
        expired_count: 0,
        unpriced: %{"anthropic/claude-solo" => 1},
        max_unpriced_attempts: 4
      },
      %{
        selected_count: 0,
        charged_count: 0,
        backed_off_count: 0,
        failed_count: 0,
        pending_count: 0,
        expired_count: 0,
        unpriced: %{},
        max_unpriced_attempts: 0
      },
      %{
        selected_count: 1,
        charged_count: 0,
        backed_off_count: 1,
        failed_count: 0,
        pending_count: 1,
        expired_count: 0,
        unpriced: %{"anthropic/claude-solo" => 1},
        max_unpriced_attempts: 5
      }
    ]

    run = fn _opts ->
      idx = :counters.get(calls, 1)
      :counters.add(calls, 1, 1)
      Enum.at(summaries, idx)
    end

    worker =
      start_supervised!(
        {PendingChargeWorker,
         name: unique_name(), run: run, stuck_sweep_threshold: 5, interval_ms: :timer.hours(1)}
      )

    log =
      capture_log(fn ->
        for _ <- 1..3 do
          SystemsRuntime.Proc.send(worker, :run)
          settle_refute_receive(:never, 25)
        end
      end)

    assert log =~
             ~s(billing pending charges remain unpriced sweeps=1 unpriced=1 selected=1 charged=0 pending=1 backed_off=1 failed=0 top_unpriced="anthropic/claude-solo"/1 max_unpriced_attempts=5)
  end

  test "grant-pending summary with empty unpriced emits zero missing-pricing telemetry and no unpriced warning" do
    events = :ets.new(:grant_pending_worker_events, [:duplicate_bag, :public])
    handler_id = "worker-grant-pending-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler_id,
        [:billing, :pricing, :missing],
        fn _event, measurements, metadata, _config ->
          :ets.insert(events, {measurements, metadata})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    run = fn _opts ->
      %{
        selected_count: 1,
        charged_count: 0,
        backed_off_count: 1,
        failed_count: 0,
        pending_count: 1,
        expired_count: 0,
        unpriced: %{},
        max_unpriced_attempts: 0
      }
    end

    worker =
      start_supervised!(
        {PendingChargeWorker,
         name: unique_name(), run: run, stuck_sweep_threshold: 2, interval_ms: :timer.hours(1)}
      )

    log =
      capture_log(fn ->
        SystemsRuntime.Proc.send(worker, :run)
        settle_refute_receive(:never, 25)
      end)

    refute log =~ "billing pending charges remain unpriced"
    assert :ets.tab2list(events) == []
  end

  test "disabled worker emits a bounded startup warning and never sweeps" do
    test_pid = SystemsRuntime.Proc.self()

    log =
      capture_log(fn ->
        _worker =
          start_supervised!(
            {PendingChargeWorker,
             name: unique_name(),
             enabled: false,
             run: fn _ -> SystemsRuntime.Proc.send(test_pid, :swept) end}
          )

        settle_refute_receive(:swept, 25)
      end)

    assert log =~ "billing pending charge worker disabled"
  end

  defp unique_name,
    do: String.to_atom("pending_charge_worker_#{SystemsRuntime.Proc.unique_integer([:positive])}")
end
