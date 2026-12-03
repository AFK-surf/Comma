defmodule BillingCommerce.CycleSchedulerTest do
  use SystemsClock.Case, async: false

  alias BillingCommerce.{CycleScheduler, PackageCatalog, Subscriptions}

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(BillingCore.Repo)
    Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, {:shared, self()})
    :ok
  end

  test "drains multiple due cycle batches immediately without waiting for interval_ms" do
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)

    parent = self()
    batches = start_supervised!({Agent, fn -> [50, 50, 12] end})

    run_cycles = fn %{limit: 50} ->
      count =
        Agent.get_and_update(batches, fn
          [h | t] -> {h, t}
          [] -> {0, []}
        end)

      send(parent, {:cycle_batch, count})

      cycles =
        if count == 0 do
          []
        else
          Enum.map(1..count, fn idx ->
            %{
              cycle: %{id: "c_#{idx}", status: "issued"},
              grant: %{id: "g_#{idx}"},
              idempotent: false
            }
          end)
        end

      {:ok, %{processed: count, cycles: cycles}}
    end

    {:ok, pid} =
      start_supervised(
        {CycleScheduler,
         name: nil,
         interval_ms: 60_000,
         limit: 50,
         run_cycles: run_cycles,
         run_team_pools: fn _ -> {:ok, %{processed: 0, issued: 0, failed: 0}} end,
         next_cycle_at: fn _ -> {:ok, nil} end}
      )

    # All three batches drain at t=0 without advancing past interval_ms.
    for _ <- 1..4 do
      SystemsClock.advance(0)
      _ = :sys.get_state(pid)
    end

    assert_received {:cycle_batch, 50}
    assert_received {:cycle_batch, 50}
    assert_received {:cycle_batch, 12}
    refute_received {:cycle_batch, _}

    # Still sleeping until interval_ms elapses.
    SystemsClock.advance(59_999)
    _ = :sys.get_state(pid)
    refute_received {:cycle_batch, _}

    SystemsClock.advance(1)
    _ = :sys.get_state(pid)
    assert_received {:cycle_batch, 0}
    assert Process.alive?(pid)
  end

  test "does not spin immediately when an entire real due cycle batch fails" do
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)

    assert {:ok, _} =
             PackageCatalog.create_package(%{
               code: "comma_sched_fail",
               surface: "comma",
               name: "comma_sched_fail"
             })

    assert {:ok, _} =
             PackageCatalog.create_package_version(%{
               package_code: "comma_sched_fail",
               version: "2026-06",
               surface: "comma",
               kind: "subscription",
               billing_period: "month",
               grant_credits: 1_000,
               grant_period: "current_period",
               currency: "usd",
               amount_minor: 2_000,
               usage_policy: %{},
               effective_at: ~U[2026-06-01 00:00:00Z],
               status: "active"
             })

    now = SystemsClock.utc_now() |> DateTime.truncate(:second)
    past_start = DateTime.add(now, -3_600, :second)
    future_end = DateTime.add(now, 86_400, :second)

    # Create two due cycles whose billing accounts are inactive so Subscriptions.run_due_cycles/1
    # returns real failure wrapper entries (%{cycle: %{status: "failed"}, grant: nil, error: reason}).
    for idx <- 1..2 do
      account_id = "example-ba-wsp_sched_fail_#{idx}"

      assert {:ok, _} =
               Subscriptions.create_subscription(%{
                 billing_account_id: account_id,
                 surface: "comma",
                 product_owner_type: "workspace",
                 product_owner_id: "wsp_sched_fail_#{idx}",
                 package_code: "comma_sched_fail",
                 package_version: "2026-06",
                 source_type: "stripe_subscription",
                 source_id: "sub_sched_fail_#{idx}",
                 source_event_id: "evt_sched_fail_#{idx}",
                 idempotency_key: "sub:sched_fail_#{idx}",
                 source_metadata: %{"source" => "test"},
                 periods: [
                   %{
                     cycle_key: "2026-12",
                     valid_from: past_start,
                     expires_at: future_end
                   }
                 ]
               })

      Ecto.Adapters.SQL.query!(
        BillingCore.Repo,
        "UPDATE billing_accounts SET surface = 'bridge' WHERE id = $1",
        [account_id]
      )
    end

    {:ok, pid} =
      start_supervised(
        {CycleScheduler,
         name: nil,
         interval_ms: 60_000,
         limit: 2,
         run_team_pools: fn _ -> {:ok, %{processed: 0, issued: 0, failed: 0}} end}
      )

    SystemsClock.advance(0)
    _ = :sys.get_state(pid)

    assert total_cycle_attempts(["example-ba-wsp_sched_fail_1", "example-ba-wsp_sched_fail_2"]) ==
             2

    # Must back off for interval_ms instead of spinning at 0ms.
    SystemsClock.advance(59_999)
    _ = :sys.get_state(pid)

    assert total_cycle_attempts(["example-ba-wsp_sched_fail_1", "example-ba-wsp_sched_fail_2"]) ==
             2

    SystemsClock.advance(1)
    _ = :sys.get_state(pid)

    assert total_cycle_attempts(["example-ba-wsp_sched_fail_1", "example-ba-wsp_sched_fail_2"]) ==
             4
  end

  test "caps consecutive immediate drain batches and backs off to interval_ms" do
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)

    parent = self()
    calls = start_supervised!({Agent, fn -> 0 end})

    run_cycles = fn %{limit: 2} ->
      n = Agent.get_and_update(calls, fn c -> {c + 1, c + 1} end)
      send(parent, {:cap_batch, n})

      cycles =
        Enum.map(1..2, fn idx ->
          %{cycle: %{id: "c_#{n}_#{idx}", status: "issued"}, grant: %{id: "g"}, idempotent: false}
        end)

      {:ok, %{processed: 2, cycles: cycles}}
    end

    {:ok, pid} =
      start_supervised(
        {CycleScheduler,
         name: nil,
         interval_ms: 60_000,
         limit: 2,
         max_drain_batches: 3,
         run_cycles: run_cycles,
         run_team_pools: fn _ -> {:ok, %{processed: 0, issued: 0, failed: 0}} end,
         next_cycle_at: fn _ -> {:ok, nil} end}
      )

    for _ <- 1..5 do
      SystemsClock.advance(0)
      _ = :sys.get_state(pid)
    end

    assert_received {:cap_batch, 1}
    assert_received {:cap_batch, 2}
    assert_received {:cap_batch, 3}
    refute_received {:cap_batch, 4}

    SystemsClock.advance(59_999)
    _ = :sys.get_state(pid)
    refute_received {:cap_batch, 4}

    SystemsClock.advance(1)
    _ = :sys.get_state(pid)
    assert_received {:cap_batch, 4}
  end

  test "drains multiple due team workspace pool allocation batches immediately and backs off when none issued" do
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)

    parent = self()
    batches = start_supervised!({Agent, fn -> [{10, 10}, {10, 0}] end})

    run_team_pools = fn %{limit: 10} ->
      {processed, issued} =
        Agent.get_and_update(batches, fn
          [h | t] -> {h, t}
          [] -> {{0, 0}, []}
        end)

      send(parent, {:team_batch, processed, issued})
      {:ok, %{processed: processed, issued: issued, failed: 0}}
    end

    {:ok, pid} =
      start_supervised(
        {CycleScheduler,
         name: nil,
         interval_ms: 60_000,
         limit: 10,
         run_cycles: fn _ -> {:ok, %{processed: 0, cycles: []}} end,
         run_team_pools: run_team_pools,
         next_cycle_at: fn _ -> {:ok, nil} end}
      )

    for _ <- 1..4 do
      SystemsClock.advance(0)
      _ = :sys.get_state(pid)
    end

    # First batch issued 10 -> immediate drain. Second batch had processed=10, issued=0 (e.g. :not_due) -> back off.
    assert_received {:team_batch, 10, 10}
    assert_received {:team_batch, 10, 0}
    refute_received {:team_batch, _, _}

    SystemsClock.advance(59_999)
    _ = :sys.get_state(pid)
    refute_received {:team_batch, _, _}

    SystemsClock.advance(1)
    _ = :sys.get_state(pid)
    assert_received {:team_batch, 0, 0}
  end

  test "wakes at the next pending cycle period_start instead of sleeping full interval_ms" do
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)

    parent = self()
    base = SystemsClock.utc_now()
    boundary = DateTime.add(base, 50, :millisecond)
    tick = start_supervised!({Agent, fn -> 0 end})

    run_cycles = fn _ ->
      n = Agent.get_and_update(tick, fn c -> {c + 1, c + 1} end)
      send(parent, {:tick, n})
      {:ok, %{processed: 0, cycles: []}}
    end

    next_cycle_at = fn %{after: _after_at} ->
      case Agent.get(tick, & &1) do
        1 -> {:ok, boundary}
        _ -> {:ok, nil}
      end
    end

    {:ok, pid} =
      start_supervised(
        {CycleScheduler,
         name: nil,
         interval_ms: 60_000,
         limit: 50,
         run_cycles: run_cycles,
         run_team_pools: fn _ -> {:ok, %{processed: 0, issued: 0, failed: 0}} end,
         next_cycle_at: next_cycle_at}
      )

    SystemsClock.advance(0)
    _ = :sys.get_state(pid)
    assert_received {:tick, 1}

    # Not yet at boundary (49ms < 50ms).
    SystemsClock.advance(49)
    _ = :sys.get_state(pid)
    refute_received {:tick, 2}

    # Boundary reached at 50ms instead of waiting 60_000ms.
    SystemsClock.advance(1)
    _ = :sys.get_state(pid)
    assert_received {:tick, 2}

    # With no further pending cycles, falls back to full interval_ms.
    SystemsClock.advance(59_999)
    _ = :sys.get_state(pid)
    refute_received {:tick, 3}

    SystemsClock.advance(1)
    _ = :sys.get_state(pid)
    assert_received {:tick, 3}
  end

  test "Subscriptions.next_pending_cycle_at/1 returns the earliest future pending period_start" do
    assert {:ok, _} =
             PackageCatalog.create_package(%{
               code: "comma_sched_test",
               surface: "comma",
               name: "comma_sched_test"
             })

    assert {:ok, _} =
             PackageCatalog.create_package_version(%{
               package_code: "comma_sched_test",
               version: "2026-06",
               surface: "comma",
               kind: "subscription",
               billing_period: "month",
               grant_credits: 1_000,
               grant_period: "current_period",
               currency: "usd",
               amount_minor: 2_000,
               usage_policy: %{},
               effective_at: ~U[2026-06-01 00:00:00Z],
               status: "active"
             })

    assert {:ok, _} =
             Subscriptions.create_subscription(%{
               billing_account_id: "example-ba-wsp_sched_1",
               surface: "comma",
               product_owner_type: "workspace",
               product_owner_id: "wsp_sched_1",
               package_code: "comma_sched_test",
               package_version: "2026-06",
               source_type: "stripe_subscription",
               source_id: "sub_sched_1",
               source_event_id: "evt_sched_1",
               idempotency_key: "sub:sched_1",
               source_metadata: %{"source" => "test"},
               periods: [
                 %{
                   cycle_key: "2026-11",
                   valid_from: ~U[2026-11-01 00:00:00Z],
                   expires_at: ~U[2026-12-01 00:00:00Z]
                 },
                 %{
                   cycle_key: "2026-12",
                   valid_from: ~U[2026-12-01 00:00:00Z],
                   expires_at: ~U[2027-01-01 00:00:00Z]
                 }
               ]
             })

    # Issues the November cycle; December remains pending.
    assert {:ok, %{processed: 1}} =
             Subscriptions.run_due_cycles(%{at: ~U[2026-11-15 00:00:00Z], limit: 10})

    assert {:ok, ~U[2026-12-01 00:00:00.000000Z]} =
             Subscriptions.next_pending_cycle_at(%{after: ~U[2026-11-30 23:59:30Z]})

    assert {:ok, nil} =
             Subscriptions.next_pending_cycle_at(%{after: ~U[2026-12-01 00:00:00Z]})
  end

  defp total_cycle_attempts(account_ids) do
    %{rows: [[total]]} =
      Ecto.Adapters.SQL.query!(
        BillingCore.Repo,
        "SELECT COALESCE(SUM(attempts), 0) FROM billing_subscription_cycles WHERE billing_account_id = ANY($1)",
        [account_ids]
      )

    if is_struct(total, Decimal), do: Decimal.to_integer(total), else: total
  end
end
