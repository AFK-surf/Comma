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
        pending_count: 0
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
        pending_count: 3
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

  test "the no-progress warning says how many rows failed and the commonest failure" do
    run = fn _opts ->
      %{
        selected_count: 4,
        charged_count: 0,
        backed_off_count: 3,
        failed_count: 1,
        pending_count: 4,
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
               ~s( top_failed="billing_account_surface_mismatch"/1)
  end

  test "partial progress emits zero missing-pricing telemetry and no stuck warning" do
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
        selected_count: 3,
        charged_count: 1,
        backed_off_count: 2,
        failed_count: 0,
        pending_count: 2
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
