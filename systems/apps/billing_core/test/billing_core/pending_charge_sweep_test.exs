defmodule BillingCore.Metering.PendingChargeSweepTest do
  use SystemsClock.Case, async: false

  import ExUnit.CaptureLog
  import SystemsClock.Assertions, only: [settle_receive: 1]

  alias BillingCore.Metering.PricingBackfill

  @repo BillingCore.Repo

  # SQL runner that tallies billing_accounts ensure_account checks/upserts so we
  # can assert the sweep ensures an account at most once per (sweep, account)
  # instead of per charge, and skips DO UPDATE on the read-only fast path.
  defmodule CountingSQL do
    def query!(repo, sql, params, opts \\ []) do
      if String.contains?(sql, "FROM billing_accounts a") do
        :ets.update_counter(:sweep_account_upserts, :checks, 1, {:checks, 0})
      end

      if String.contains?(sql, "INSERT INTO billing_accounts") do
        :ets.update_counter(:sweep_account_upserts, :upserts, 1, {:upserts, 0})
      end

      Ecto.Adapters.SQL.query!(repo, sql, params, opts)
    end
  end

  # SQL runner that, the first time this sweep checks an account (after it
  # has claimed its rows and before it replays them), runs a second sweep as
  # another replica would, and records how many rows that sweep selected.
  defmodule ConcurrentSweepSQL do
    def query!(repo, sql, params, opts \\ []) do
      if String.contains?(sql, "FROM billing_accounts a") and
           :ets.insert_new(:concurrent_sweep, {:started, true}) do
        %{selected_count: selected} =
          PricingBackfill.run(%{
            repo: repo,
            now: :ets.lookup_element(:concurrent_sweep, :now, 2),
            limit: 100
          })

        :ets.insert(:concurrent_sweep, {:selected, selected})
      end

      Ecto.Adapters.SQL.query!(repo, sql, params, opts)
    end
  end

  # Typed analytics sink of ResourceMetering, which these tests do not read.
  defmodule NullSink do
    def insert(rows), do: {:ok, length(rows)}
  end

  defmodule CaptureSink do
    def insert(rows) do
      SystemsRuntime.Proc.send(SystemsRuntime.Proc.self(), {:charge_rows, rows})
      {:ok, length(rows)}
    end
  end

  def capture_org_alert(payload) do
    test_pid = SystemsRuntime.fetch_env!(:billing_core, :sweep_alert_test_pid)
    SystemsRuntime.Proc.send(test_pid, {:org_billing_alert, payload})
  end

  setup_all do
    # Supervised by ExUnit, the Repo stops before the next module starts. A
    # linked Repo stopped asynchronously after the module, while the next
    # module could already have found it running.
    unless SystemsRuntime.Proc.whereis(@repo), do: start_supervised!(@repo)

    Ecto.Migrator.run(@repo, :up, all: true)
    Ecto.Adapters.SQL.Sandbox.mode(@repo, :manual)
    :ok
  end

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(@repo)
    # ResourceMetering's shadow fee control queries from its own task.
    Ecto.Adapters.SQL.Sandbox.mode(@repo, {:shared, self()})
  end

  test "SQL catalog and pending replay charge retained usage once with the correct context tier" do
    account_id = ensure_account("example-ba-september-replay")

    e = %{
      billing_account_id: account_id,
      source_key: "september-replay",
      surface: "comma",
      product_owner_type: "workspace",
      product_owner_id: account_id,
      resource_kind: "llm",
      provider: "openai",
      sku: "gpt-6-luna",
      metered_at: ~U[2026-09-28 12:00:00Z],
      typed_sink: false,
      meter_components: [
        %{component: "input", quantity: 272_001, meter_unit: "token"},
        %{component: "output", quantity: 100, meter_unit: "token"}
      ]
    }

    # Seed the saved pending fact as the pre-fix engine did when its price was absent.

    BillingCore.Repo.query!(
      "INSERT INTO pending_meter_charges (id,billing_account_id,source_key,resource_kind,provider,sku,meter_snapshot,status,metered_at,expires_at) VALUES ($1,$2,$3,$4,$5,$6,$7,'pending',$8,$9)",
      [
        "september-replay",
        e.billing_account_id,
        e.source_key,
        e.resource_kind,
        e.provider,
        e.sku,
        Jason.encode!(e),
        e.metered_at,
        DateTime.add(e.metered_at, 86400)
      ]
    )

    assert %{charged_count: 1, failed_count: 0} =
             PricingBackfill.run(%{now: e.metered_at, limit: 1})

    assert [[54_475]] =
             BillingCore.Repo.query!(
               "SELECT calculated_credits FROM credit_ledger WHERE billing_account_id=$1 AND source_key=$2",
               [e.billing_account_id, e.source_key]
             ).rows

    assert %{charged_count: 0} = PricingBackfill.run(%{now: e.metered_at, limit: 1})
    assert {:ok, _} = BillingCore.RepoCharges.charge_meter_event(e)

    assert [[1]] =
             BillingCore.Repo.query!(
               "SELECT count(*) FROM credit_ledger WHERE billing_account_id=$1 AND source_key=$2",
               [e.billing_account_id, e.source_key]
             ).rows
  end

  test "a failed (unpriced) charge is backed off, not deleted" do
    account_id = ensure_account("example-ba-backoff")
    seed_pending(account_id, "usage_backoff")

    now = ~U[2026-07-09 12:00:00Z]
    summary = PricingBackfill.run(%{repo: @repo, now: now, limit: 100})

    assert summary.selected_count == 1
    assert summary.charged_count == 0
    assert summary.backed_off_count == 1
    assert summary.failed_count == 0

    row = pending_row(account_id, "usage_backoff")
    assert row.status == "pending"
    assert row.attempts == 1
    assert seconds_between(now, row.next_attempt_at) == 60
  end

  test "backoff grows exponentially across successive sweeps" do
    account_id = ensure_account("example-ba-progression")
    seed_pending(account_id, "usage_progression")

    now1 = ~U[2026-07-09 12:00:00Z]
    PricingBackfill.run(%{repo: @repo, now: now1, limit: 100})
    assert %{attempts: 1, next_attempt_at: t1} = pending_row(account_id, "usage_progression")
    assert seconds_between(now1, t1) == 60

    # Advance past the first backoff so the row is due again.
    now2 = DateTime.add(now1, 120, :second)
    PricingBackfill.run(%{repo: @repo, now: now2, limit: 100})
    assert %{attempts: 2, next_attempt_at: t2} = pending_row(account_id, "usage_progression")
    assert seconds_between(now2, t2) == 300

    now3 = DateTime.add(now2, 600, :second)
    PricingBackfill.run(%{repo: @repo, now: now3, limit: 100})
    assert %{attempts: 3, next_attempt_at: t3} = pending_row(account_id, "usage_progression")
    assert seconds_between(now3, t3) == 1800
  end

  test "a charge whose next_attempt_at is in the future is not selected" do
    account_id = ensure_account("example-ba-due-only")
    seed_pending(account_id, "usage_future", attempts: 1, next_attempt_after_seconds: 3600)

    now = ~U[2026-07-09 12:00:00Z]
    summary = PricingBackfill.run(%{repo: @repo, now: now, limit: 100})

    assert summary.selected_count == 0

    # Untouched by the sweep.
    assert %{attempts: 1} = pending_row(account_id, "usage_future")
  end

  test "a credit top-up requeues that account's backed-off charges" do
    account_id = ensure_account("example-ba-topup")
    other_id = ensure_account("example-ba-topup-other")
    now = database_now()
    seed_pending(account_id, "usage_topup", metered_at: now)
    seed_pending(other_id, "usage_other", metered_at: now)

    PricingBackfill.run(%{repo: @repo, now: now, limit: 100})

    assert %{attempts: 1, next_attempt_at: backed_off} = pending_row(account_id, "usage_topup")

    assert %{attempts: 1, next_attempt_at: other_backed_off} =
             pending_row(other_id, "usage_other")

    assert not is_nil(backed_off)

    before_top_up = database_now()

    {:ok, %{idempotent: false}} =
      BillingCore.Credits.issue_grant(%{
        repo: @repo,
        billing_account_id: account_id,
        idempotency_key: "topup-1",
        source_type: "manual_topup",
        credits: 5_000_000,
        valid_from: now,
        expires_at: DateTime.add(now, 30 * 24 * 3600, :second),
        policy_snapshot: %{}
      })

    requeued = pending_row(account_id, "usage_topup")
    after_top_up = database_now()

    assert requeued.attempts == 0
    assert not is_nil(requeued.next_attempt_at)
    assert DateTime.compare(requeued.next_attempt_at, before_top_up) in [:eq, :gt]
    assert DateTime.compare(requeued.next_attempt_at, after_top_up) in [:eq, :lt]
    assert DateTime.compare(requeued.next_attempt_at, backed_off) == :lt

    # Other accounts must be untouched.
    assert %{attempts: 1, next_attempt_at: ^other_backed_off} =
             pending_row(other_id, "usage_other")
  end

  test "ensure_account is hoisted: one read-only check per account and zero upserts on existing accounts" do
    account_id = ensure_account("example-ba-hoist")
    seed_pending(account_id, "usage_hoist_1")
    seed_pending(account_id, "usage_hoist_2")
    seed_pending(account_id, "usage_hoist_3")

    :ets.new(:sweep_account_upserts, [:named_table, :public, :set])

    now = ~U[2026-07-09 12:00:00Z]

    summary =
      PricingBackfill.run(%{repo: @repo, sql_runner: CountingSQL, now: now, limit: 100})

    assert summary.selected_count == 3

    [{:checks, checks}] = :ets.lookup(:sweep_account_upserts, :checks)
    assert checks == 1
    assert [] == :ets.lookup(:sweep_account_upserts, :upserts)
  end

  test "rows one replica's sweep claimed are not replayed by another replica's sweep" do
    account_id = ensure_account("example-ba-concurrent")
    seed_pending(account_id, "usage_concurrent_1")
    seed_pending(account_id, "usage_concurrent_2")

    now = ~U[2026-07-09 12:00:00Z]
    :ets.new(:concurrent_sweep, [:named_table, :public, :set])
    :ets.insert(:concurrent_sweep, {:now, now})

    summary =
      PricingBackfill.run(%{repo: @repo, sql_runner: ConcurrentSweepSQL, now: now, limit: 100})

    assert summary.selected_count == 2
    assert :ets.lookup_element(:concurrent_sweep, :selected, 2) == 0

    for source_key <- ["usage_concurrent_1", "usage_concurrent_2"] do
      row = pending_row(account_id, source_key)
      assert row.attempts == 1
      assert seconds_between(now, row.next_attempt_at) == 60
    end
  end

  test "a row whose replay raises is backed off without stopping the sweep" do
    account_id = ensure_account("example-ba-poison")

    seed_pending(account_id, "usage_poison",
      snapshot: %{"meter_components" => [%{"component" => 1, "quantity" => 1}]}
    )

    seed_pending(account_id, "usage_after_poison")

    now = ~U[2026-07-09 12:00:00Z]
    summary = PricingBackfill.run(%{repo: @repo, now: now, limit: 100})

    assert summary.selected_count == 2
    assert summary.backed_off_count == 1
    assert summary.failed_count == 1
    assert [{"exception:" <> _exception, 1}] = Map.to_list(summary.failed_reasons)
    assert %{attempts: 1, status: "pending"} = pending_row(account_id, "usage_poison")
    assert %{attempts: 1, status: "pending"} = pending_row(account_id, "usage_after_poison")
  end

  test "a sweep summary names the missing price and the failure of the rows it backs off" do
    account_id = ensure_account("example-ba-reasons")
    seed_pending(account_id, "usage_unpriced_1")
    seed_pending(account_id, "usage_unpriced_2")
    other_id = ensure_account("example-ba-reasons-other")
    seed_pending(other_id, "usage_wrong_surface", snapshot: %{"surface" => "bridge"})

    summary =
      PricingBackfill.run(%{repo: @repo, now: ~U[2026-07-09 12:00:00Z], limit: 100})

    assert summary.selected_count == 3
    assert summary.unpriced == %{"unpriced_provider/unpriced_sku" => 2}
    assert summary.failed_reasons == %{"billing_account_surface_mismatch" => 1}
  end

  test "an L4ES SKU's first price waives earlier usage and charges only the time after it" do
    account_id = ensure_account("example-ba-charging-start")
    start = ~U[2026-07-09 12:00:00Z]
    sku = "sandbox-charging-start"

    for {id, kind, provider, sku, component, unit, effective_at} <- [
          {"charging-start-v1", "vm", "l4es", sku, "runtime", "second", start},
          {"charging-start-v2", "vm", "l4es", sku, "runtime", "second", ~U[2026-07-09 12:10:00Z]},
          {"charging-start-storage", "storage", "l4es", "storage-charging-start", "byte_second",
           "byte_second", start},
          # Another provider's first price: earlier usage stays pending, as before.
          {"charging-start-other", "vm", "other-cloud", sku, "runtime", "second", start}
        ] do
      Ecto.Adapters.SQL.query!(
        @repo,
        """
        INSERT INTO meter_pricing_catalog (
          id, resource_kind, provider, sku, component, meter_unit,
          usd_micros_per_unit, effective_at, version
        ) VALUES ($1, $2, $3, $4, $5, $6, 1, $7, $1)
        """,
        [id, kind, provider, sku, component, unit, effective_at]
      )
    end

    runtime = %{"component" => "runtime", "meter_unit" => "second"}

    for {key, ended, opts} <- [
          # Ended before the charging start.
          {"before", ~U[2026-07-09 11:00:00Z],
           interval(~U[2026-07-09 10:00:00Z], 3_600, runtime)},
          # Ended before it too; retried live below before the sweep.
          {"retried", ~U[2026-07-09 11:59:59Z], interval(~U[2026-07-09 11:59:00Z], 59, runtime)},
          # 1,800 s across it, priced by v2 at its end: the 1,200 s after it.
          {"across", ~U[2026-07-09 12:20:00Z],
           interval(~U[2026-07-09 11:50:00Z], 1_800, runtime)},
          # 2.999 s metered as 2 s, with no unit of its own: the price's second
          # meter charges the 2 whole seconds after it.
          {"subsecond", ~U[2026-07-09 12:00:02.000Z],
           interval(~U[2026-07-09 11:59:59.001Z], 2, %{
             "component" => "runtime",
             "meter_unit" => nil
           })},
          # 2 us across it: no whole second after it, and no division by zero.
          {"microsecond", ~U[2026-07-09 12:00:00.000001Z],
           Map.merge(runtime, %{
             "quantity" => 1,
             "interval_start" => "2026-07-09T11:59:59.999999Z"
           })},
          # A 60 s storage sample of 2 bytes, centred on it: half its 120 byte-seconds.
          {"storage", ~U[2026-07-09 12:00:30Z],
           %{
             "resource_kind" => "storage",
             "sku" => "storage-charging-start",
             "component" => "byte_second",
             "meter_unit" => "byte_second",
             "quantity" => 120,
             "sample_window_seconds" => 60
           }},
          {"other", ~U[2026-07-09 11:00:00Z],
           interval(~U[2026-07-09 10:00:00Z], 3_600, Map.put(runtime, "provider", "other-cloud"))}
        ] do
      seed_pending(account_id, key,
        metered_at: ended,
        resource_kind: opts["resource_kind"] || "vm",
        provider: opts["provider"] || "l4es",
        sku: opts["sku"] || sku,
        snapshot: opts
      )
    end

    live = %{
      billing_account_id: account_id,
      surface: "comma",
      product_owner_type: "workspace",
      product_owner_id: account_id,
      typed_sink: false,
      resource_kind: "vm",
      provider: "l4es",
      sku: sku,
      component: :runtime,
      meter_unit: :second
    }

    # Retried live, before the sweep, with a later end: charged on the facts
    # first saved, so waived.
    assert {:ok, %{status: "waived_pre_pricing", charged_credits: 0}} =
             BillingCore.RepoCharges.charge_meter_event(
               Map.merge(live, %{
                 source_key: "retried",
                 quantity: 65,
                 interval_start_ms: DateTime.to_unix(~U[2026-07-09 11:59:00Z], :millisecond),
                 metered_at: ~U[2026-07-09 12:00:05Z]
               })
             )

    now = ~U[2026-07-09 13:00:00Z]

    assert %{
             selected_count: 6,
             charged_count: 3,
             waived_count: 2,
             backed_off_count: 1,
             unpriced: %{"other-cloud/sandbox-charging-start" => 1}
           } = PricingBackfill.run(%{repo: @repo, now: now, limit: 100})

    assert %{"across" => 1_200, "subsecond" => 2, "storage" => 60} = ledger(account_id)

    for key <- ["before", "retried", "microsecond"] do
      assert %{status: "waived_pre_pricing", attempts: 0} = pending_row(account_id, key)
    end

    assert %{status: "pending", attempts: 1} = pending_row(account_id, "other")

    # Final: a later sweep selects nothing, and a live retry after the sweep
    # stays waived.
    assert %{selected_count: 0} = PricingBackfill.run(%{repo: @repo, now: now, limit: 100})

    assert {:ok, %{status: "waived_pre_pricing", charged_credits: 0, idempotent: true}} =
             BillingCore.RepoCharges.charge_meter_event(
               Map.merge(live, %{source_key: "before", quantity: 60, metered_at: now})
             )

    # Metered live before the start, then retried with the same source key after it.
    assert {:ok, %{status: "waived_pre_pricing", charged_credits: 0, idempotent: false}} =
             BillingCore.RepoCharges.charge_meter_event(
               Map.merge(live, %{
                 source_key: "live-retry",
                 quantity: 60,
                 metered_at: ~U[2026-07-09 11:59:59Z]
               })
             )

    assert {:ok, %{status: "waived_pre_pricing", charged_credits: 0, idempotent: true}} =
             BillingCore.RepoCharges.charge_meter_event(
               Map.merge(live, %{
                 source_key: "live-retry",
                 quantity: 65,
                 metered_at: ~U[2026-07-09 12:00:05Z]
               })
             )

    # ResourceMetering's own interval fields bound the usage.
    vm = fn key, attrs ->
      assert {:ok, _charge} =
               BillingCore.ResourceMetering.meter_vm_interval(
                 Map.merge(
                   %{
                     repo: @repo,
                     typed_sink: NullSink,
                     billing_account_id: account_id,
                     surface: "comma",
                     product_owner_type: "workspace",
                     product_owner_id: account_id,
                     source_key: key,
                     provider: "l4es",
                     sku: sku,
                     metered_at: ~U[2026-07-09 12:00:05Z]
                   },
                   attrs
                 )
               )
    end

    vm.("vm-started-ended", %{
      quantity: 605,
      started_at: ~U[2026-07-09 11:50:00Z],
      ended_at: ~U[2026-07-09 12:00:05Z]
    })

    vm.("vm-ended-early", %{
      quantity: 65,
      interval_start_ms: DateTime.to_unix(~U[2026-07-09 11:59:00Z], :millisecond),
      interval_end_ms: DateTime.to_unix(~U[2026-07-09 11:59:59Z], :millisecond)
    })

    ledger = ledger(account_id)
    assert ledger["vm-started-ended"] == 5

    for key <- ["before", "retried", "microsecond", "live-retry", "vm-ended-early"] do
      refute Map.has_key?(ledger, key)
    end
  end

  test "fresh missing-pricing ingest logs without PII and emits ingest telemetry, while retry and replay do not" do
    events = :ets.new(:missing_pricing_ingest_events, [:duplicate_bag, :public])
    handler_id = "repo-charges-missing-#{SystemsRuntime.Proc.unique_integer([:positive])}"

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

    account_id = ensure_account("example-ba-missing-ingest")
    source_key = "src_missing_ingest_secret_key"

    event = %{
      repo: @repo,
      billing_account_id: account_id,
      source_key: source_key,
      surface: "comma",
      product_owner_type: "workspace",
      product_owner_id: account_id,
      resource_kind: "llm",
      provider: "unpriced_provider",
      sku: "unpriced_model_x",
      quantity: 100,
      metered_at: ~U[2026-07-09 12:00:00Z]
    }

    ingest_log =
      capture_log(fn ->
        assert {:pending, _} = BillingCore.RepoCharges.charge_meter_event(event)
      end)

    assert ingest_log =~
             ~s(billing meter event missing pricing provider="unpriced_provider" sku="unpriced_model_x" resource_kind="llm")

    refute ingest_log =~ account_id
    refute ingest_log =~ source_key

    assert [{%{count: 1}, %{surface: "comma", phase: "ingest"}}] = :ets.tab2list(events)

    :ets.delete_all_objects(events)

    retry_log =
      capture_log(fn ->
        assert {:pending, _} = BillingCore.RepoCharges.charge_meter_event(event)

        assert %{
                 selected_count: 1,
                 backed_off_count: 1,
                 unpriced: %{"unpriced_provider/unpriced_model_x" => 1}
               } =
                 PricingBackfill.run(%{repo: @repo, now: ~U[2026-07-09 12:00:00Z], limit: 10})
      end)

    refute retry_log =~ "billing meter event missing pricing"
    assert :ets.tab2list(events) == []
  end

  test "a single unpriced row warns through PendingChargeWorker on attempt 5 across real backoff" do
    account_id = ensure_account("example-ba-solo-unpriced-warn")
    metered_at = ~U[2026-07-09 12:00:00Z]

    assert {:pending, _} =
             BillingCore.RepoCharges.charge_meter_event(%{
               repo: @repo,
               billing_account_id: account_id,
               source_key: "solo-unpriced-backoff",
               surface: "comma",
               product_owner_type: "workspace",
               product_owner_id: account_id,
               entrypoint: "agent",
               tenant_id: "example-tenant",
               group_id: "example-group",
               actor_type: "system",
               resource_kind: "llm",
               provider: "unpriced_provider",
               sku: "unpriced_solo_backoff",
               metered_at: metered_at,
               meter_components: [%{component: :input, meter_unit: :token, quantity: 100}]
             })

    # Real schedule: attempt 1 at +0s (next +60s), 2 at +60s (next +300s),
    # 3 at +360s (next +1800s), 4 at +2160s (next +7200s), 5 at +9360s.
    offsets = [0, 30, 60, 120, 360, 600, 2160, 3000, 9360, 30960]
    calls = :counters.new(1, [])

    run = fn opts ->
      idx = :counters.get(calls, 1)
      :counters.add(calls, 1, 1)
      offset = Enum.fetch!(offsets, idx)

      PricingBackfill.run(%{
        repo: @repo,
        now: DateTime.add(metered_at, offset, :second),
        limit: opts[:limit]
      })
    end

    log =
      capture_log(fn ->
        {:ok, state} =
          BillingCore.Metering.PendingChargeWorker.init(
            enabled: false,
            run: run,
            stuck_sweep_threshold: 5,
            interval_ms: :timer.hours(1)
          )

        Enum.reduce(offsets, state, fn _offset, acc_state ->
          {:noreply, next_state} =
            BillingCore.Metering.PendingChargeWorker.handle_info(:run, acc_state)

          next_state
        end)
      end)

    assert %{attempts: 6} = pending_row(account_id, "solo-unpriced-backoff")

    assert length(Regex.scan(~r/billing pending charges remain unpriced/, log)) == 1

    assert log =~
             ~s(billing pending charges remain unpriced sweeps=1 unpriced=1 selected=1 charged=0 pending=1 backed_off=1 failed=0 top_unpriced="unpriced_provider/unpriced_solo_backoff"/1 max_unpriced_attempts=5)
  end

  test "missing_pricing clears a stale pool_window_grant_pending reason from snapshot and return" do
    account_id = ensure_account("example-ba-stale-grant-reason")
    source_key = "stale-grant-reason"
    metered_at = ~U[2026-07-09 12:00:00Z]

    stale_snapshot = %{
      "billing_account_id" => account_id,
      "source_key" => source_key,
      "surface" => "comma",
      "product_owner_type" => "workspace",
      "product_owner_id" => account_id,
      "entrypoint" => "agent",
      "tenant_id" => "example-tenant",
      "group_id" => "example-group",
      "actor_type" => "system",
      "resource_kind" => "llm",
      "provider" => "unpriced_provider",
      "sku" => "unpriced_stale_grant",
      "metered_at" => DateTime.to_iso8601(metered_at),
      "meter_components" => [%{"component" => "input", "meter_unit" => "token", "quantity" => 50}],
      "pending_reason" => "pool_window_grant_pending"
    }

    Ecto.Adapters.SQL.query!(
      @repo,
      """
      INSERT INTO pending_meter_charges (
        id, billing_account_id, source_key, resource_kind, provider, sku,
        meter_snapshot, status, metered_at, expires_at, inserted_at
      ) VALUES ($1, $2, $3, 'llm', 'unpriced_provider', 'unpriced_stale_grant',
                $4, 'pending', $5, $6, now())
      """,
      [
        "pmc_stale_grant_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        account_id,
        source_key,
        stale_snapshot,
        metered_at,
        DateTime.add(metered_at, 365 * 86_400, :second)
      ]
    )

    assert %{
             selected_count: 1,
             backed_off_count: 1,
             unpriced: %{"unpriced_provider/unpriced_stale_grant" => 1},
             max_unpriced_attempts: 1,
             pending: [next_pending]
           } = PricingBackfill.run(%{repo: @repo, now: metered_at, limit: 100})

    refute Map.has_key?(next_pending, :pending_reason)

    assert [[snapshot_json, expires_at]] =
             Ecto.Adapters.SQL.query!(
               @repo,
               "SELECT meter_snapshot, expires_at FROM pending_meter_charges WHERE billing_account_id = $1 AND source_key = $2",
               [account_id, source_key]
             ).rows

    snapshot =
      if is_binary(snapshot_json), do: Jason.decode!(snapshot_json), else: snapshot_json

    refute Map.has_key?(snapshot, "pending_reason")
    assert DateTime.diff(expires_at, metered_at, :day) <= 32
  end

  test "an expired L4ES source key stays expired after pricing starts" do
    account_id = ensure_account("example-ba-expired-l4es")
    source_key = "expired-sandbox"
    sku = "sandbox-expired-retry"
    metered_at = ~U[2026-07-01 00:00:00Z]

    event = %{
      repo: @repo,
      billing_account_id: account_id,
      source_key: source_key,
      surface: "comma",
      product_owner_type: "workspace",
      product_owner_id: account_id,
      entrypoint: "sandbox",
      tenant_id: "example-tenant",
      group_id: "example-group",
      actor_type: "system",
      resource_kind: "vm",
      provider: "l4es",
      sku: sku,
      quantity: 60,
      metered_at: metered_at
    }

    assert {:pending, _} = BillingCore.RepoCharges.charge_meter_event(event)
    start = DateTime.add(metered_at, 31, :day)
    later = DateTime.add(start, 1, :second)
    assert %{expired_count: 1} = PricingBackfill.run(%{repo: @repo, now: later})
    seed_sandbox_price(sku, start)

    assert {:ok,
            %{
              status: "expired_unpriced",
              charged_credits: 0,
              balance_after: nil,
              idempotent: true
            }} =
             BillingCore.RepoCharges.charge_meter_event(
               %{event | metered_at: later}
               |> Map.put(:typed_sink, CaptureSink)
             )

    assert %{status: "expired_unpriced", attempts: 0} = pending_row(account_id, source_key)
    assert ledger(account_id) == %{}
    refute_received {:charge_rows, _}
  end

  test "waiving pre-pricing usage accepts a runtime sink tuple" do
    account_id = ensure_account("example-ba-waiver-runtime")
    sku = "sandbox-waiver-runtime"
    start = ~U[2026-07-09 12:00:00Z]
    seed_sandbox_price(sku, start)
    source_key = "waiver-runtime"

    event = %{
      repo: @repo,
      billing_account_id: account_id,
      source_key: source_key,
      surface: "comma",
      product_owner_type: "workspace",
      product_owner_id: account_id,
      resource_kind: "vm",
      provider: "l4es",
      sku: sku,
      metered_at: DateTime.add(start, -1, :second),
      quantity: 1,
      typed_sink: {CaptureSink, []}
    }

    assert {:ok, %{status: "waived_pre_pricing", charged_credits: 0, idempotent: false}} =
             BillingCore.RepoCharges.charge_meter_event(event)

    assert {:ok, %{status: "waived_pre_pricing", charged_credits: 0, idempotent: true}} =
             BillingCore.RepoCharges.charge_meter_event(
               Map.take(event, [:repo, :billing_account_id, :source_key])
             )

    assert %{status: "waived_pre_pricing"} = pending_row(account_id, source_key)
    assert ledger(account_id) == %{}
    refute_received {:charge_rows, _}
  end

  test "live settlement, analytics, and budget alerts use the same saved L4ES usage facts" do
    org_id = "example-org-live-meter-facts"
    account_id = "ba_teams_" <> org_id
    supervisor = start_supervised!(SystemsRuntime.TaskSupervisor)
    SystemsRuntime.Test.put_env(:billing_core, :sweep_alert_test_pid, self())

    SystemsRuntime.Test.put_env(
      :billing_core,
      :org_billing_alert_callback,
      {supervisor, __MODULE__, :capture_org_alert}
    )

    start = ~U[2026-07-09 23:59:50Z]
    metered_at = ~U[2026-07-09 23:59:52.000000Z]

    SystemsClock.manual(epoch: ~U[2026-07-10 00:00:05Z], scope: ["Elixir.BillingCore"])
    on_exit(&SystemsClock.reset/0)

    event = %{
      repo: @repo,
      billing_account_id: account_id,
      surface: "bridge",
      product_owner_type: "organization",
      product_owner_id: org_id,
      entrypoint: "sandbox",
      tenant_id: "example-tenant",
      group_id: "example-group",
      actor_type: "system",
      typed_sink: false,
      resource_kind: "vm",
      provider: "l4es",
      sku: "sandbox-live-meter-facts",
      source_key: "live-charged",
      quantity: 2,
      component: nil,
      meter_components: [%{component: "runtime", quantity: 2, meter_unit: nil}],
      interval_start_ms: DateTime.to_unix(~U[2026-07-09 23:59:49.001Z], :millisecond),
      metered_at: metered_at
    }

    pre_price = %{
      event
      | source_key: "live-waived",
        metered_at: ~U[2026-07-09 23:59:49Z],
        meter_components: [%{component: "runtime", quantity: 1, meter_unit: "second"}]
    }

    assert {:pending, _} = BillingCore.RepoCharges.charge_meter_event(event)
    assert {:pending, _} = BillingCore.RepoCharges.charge_meter_event(pre_price)

    assert {:ok, _pool} =
             BillingCore.TeamWorkspacePools.ensure_pool(org_id, account_id, repo: @repo)

    seed_sandbox_price(event.sku, start)
    seed_sandbox_price("sandbox-other-size", ~U[2026-07-09 00:00:00Z])

    later = ~U[2026-07-10 00:00:05Z]

    assert {:ok, %{status: "waived_pre_pricing", sku: sku, charged_credits: 0}} =
             BillingCore.RepoCharges.charge_meter_event(
               Map.merge(pre_price, %{
                 sku: "sandbox-other-size",
                 metered_at: later,
                 interval_end_ms: DateTime.to_unix(later, :millisecond)
               })
             )

    assert sku == event.sku

    assert {:ok, %{charged_credits: 2}} =
             BillingCore.RepoCharges.charge_meter_event(%{
               repo: @repo,
               billing_account_id: account_id,
               source_key: event.source_key,
               provider: "other-cloud",
               sku: "sandbox-other-size",
               metered_at: later,
               quantity: 99,
               typed_sink: CaptureSink
             })

    assert %{rows: [[^metered_at, ^sku, 2]]} =
             Ecto.Adapters.SQL.query!(
               @repo,
               """
               SELECT inserted_at, sku, charged_credits FROM credit_ledger
               WHERE billing_account_id = $1
               """,
               [account_id]
             )

    assert_received {:charge_rows,
                     [
                       %{
                         "event_date" => "2026-07-09",
                         "metered_at" => "2026-07-09T23:59:52.000000Z",
                         "provider" => "l4es",
                         "sku" => ^sku,
                         "quantity" => 2,
                         "charged_credits" => 2
                       }
                     ]}

    settle_receive({:org_billing_alert, %{org_id: ^org_id, metered_at: ^metered_at}})
  end

  defp seed_sandbox_price(sku, effective_at) do
    Ecto.Adapters.SQL.query!(
      @repo,
      """
      INSERT INTO meter_pricing_catalog (
        id, resource_kind, provider, sku, component, meter_unit,
        usd_micros_per_unit, effective_at, version
      ) VALUES ($1, 'vm', 'l4es', $1, 'runtime', 'second', 1, $2, $1)
      """,
      [sku, effective_at]
    )
  end

  defp ledger(account_id) do
    Ecto.Adapters.SQL.query!(
      @repo,
      "SELECT source_key, calculated_credits FROM credit_ledger WHERE billing_account_id = $1",
      [account_id]
    ).rows
    |> Map.new(fn [key, credits] -> {key, credits} end)
  end

  defp interval(started, quantity, snapshot) do
    Map.merge(snapshot, %{
      "quantity" => quantity,
      "interval_start_ms" => DateTime.to_unix(started, :millisecond)
    })
  end

  defp ensure_account(account_id) do
    :ok =
      BillingCore.Accounts.ensure_account(%{
        repo: @repo,
        billing_account_id: account_id,
        surface: "comma",
        required_surface: "comma",
        product_owner_type: "workspace",
        product_owner_id: account_id
      })

    account_id
  end

  # Inserts a pending charge with no matching pricing catalog row so the sweep
  # keeps it pending (missing_pricing) and applies backoff.
  defp seed_pending(account_id, source_key, opts \\ []) do
    id = "pending_" <> Base.encode16(SystemsRuntime.Proc.random_bytes(8), case: :lower)
    metered_at = Keyword.get(opts, :metered_at, ~U[2026-07-01 00:00:00Z])
    expires_at = BillingCore.Time.add_one_month(metered_at)
    attempts = Keyword.get(opts, :attempts, 0)

    next_attempt_at =
      case opts[:next_attempt_after_seconds] do
        nil -> nil
        secs -> DateTime.add(~U[2026-07-09 12:00:00Z], secs, :second)
      end

    snapshot = %{
      "billing_account_id" => account_id,
      "source_key" => source_key,
      "resource_kind" => Keyword.get(opts, :resource_kind, "llm"),
      "provider" => Keyword.get(opts, :provider, "unpriced_provider"),
      "sku" => Keyword.get(opts, :sku, "unpriced_sku"),
      "component" => "runtime",
      "meter_unit" => "token",
      "quantity" => 10,
      "surface" => "comma",
      "product_owner_type" => "workspace",
      "product_owner_id" => account_id,
      "metered_at" => DateTime.to_iso8601(metered_at)
    }

    snapshot = Map.merge(snapshot, Keyword.get(opts, :snapshot, %{}))

    Ecto.Adapters.SQL.query!(
      @repo,
      """
      INSERT INTO pending_meter_charges (
        id, billing_account_id, source_key, resource_kind, provider, sku,
        meter_snapshot, status, metered_at, expires_at, inserted_at,
        attempts, next_attempt_at
      ) VALUES ($1, $2, $3, $9, $10, $11, $4,
                'pending', $5, $6, now(), $7, $8)
      """,
      [
        id,
        account_id,
        source_key,
        Jason.encode!(snapshot),
        metered_at,
        expires_at,
        attempts,
        next_attempt_at,
        snapshot["resource_kind"],
        snapshot["provider"],
        snapshot["sku"]
      ]
    )

    id
  end

  defp pending_row(account_id, source_key) do
    %{rows: [[status, attempts, next_attempt_at]]} =
      Ecto.Adapters.SQL.query!(
        @repo,
        """
        SELECT status, attempts, next_attempt_at
        FROM pending_meter_charges
        WHERE billing_account_id = $1 AND source_key = $2
        """,
        [account_id, source_key]
      )

    %{status: status, attempts: attempts, next_attempt_at: next_attempt_at}
  end

  defp database_now do
    %{rows: [[now]]} = Ecto.Adapters.SQL.query!(@repo, "SELECT now()", [])
    now
  end

  defp seconds_between(from, to) do
    DateTime.diff(to, from, :second)
  end
end
