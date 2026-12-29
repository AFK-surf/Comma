defmodule BillingCore.Metering.PendingChargeSweepTest do
  use SystemsClock.Case, async: false

  import ExUnit.CaptureLog
  import SystemsClock.Assertions, only: [settle_receive: 1]

  require SystemsRuntime.Proc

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

    # Seed a pool_window_grant_pending fact to verify replay charges retained usage once at the right tier.

    BillingCore.Repo.query!(
      "INSERT INTO pending_meter_charges (id,billing_account_id,source_key,resource_kind,provider,sku,meter_snapshot,status,metered_at,expires_at) VALUES ($1,$2,$3,$4,$5,$6,$7,'pending',$8,$9)",
      [
        "september-replay",
        e.billing_account_id,
        e.source_key,
        e.resource_kind,
        e.provider,
        e.sku,
        Jason.encode!(Map.put(e, :pending_reason, "pool_window_grant_pending")),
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

  test "a failed grant-pending charge is backed off, not deleted" do
    account_id = ensure_account("example-ba-backoff")
    seed_grant_pending_retryable(account_id, "usage_backoff")

    now = ~U[2026-07-09 12:00:00Z]
    summary = PricingBackfill.run(%{repo: @repo, now: now, limit: 100})

    assert summary.selected_count == 1
    assert summary.charged_count == 0
    assert summary.failed_count == 1

    row = pending_row(account_id, "usage_backoff")
    assert row.status == "pending"
    assert row.attempts == 1
    assert seconds_between(now, row.next_attempt_at) == 60
  end

  test "backoff grows exponentially across successive sweeps" do
    account_id = ensure_account("example-ba-progression")
    seed_grant_pending_retryable(account_id, "usage_progression")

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

    seed_grant_pending_retryable(account_id, "usage_future",
      attempts: 1,
      next_attempt_after_seconds: 3600
    )

    now = ~U[2026-07-09 12:00:00Z]
    summary = PricingBackfill.run(%{repo: @repo, now: now, limit: 100})

    assert summary.selected_count == 0

    # Untouched by the sweep.
    assert %{attempts: 1} = pending_row(account_id, "usage_future")
  end

  test "a credit top-up requeues only that account's pool_window_grant_pending charges" do
    account_id = ensure_account("example-ba-topup")
    other_id = ensure_account("example-ba-topup-other")
    now = database_now()
    seed_grant_pending_retryable(account_id, "usage_topup", metered_at: now)
    seed_grant_pending_retryable(other_id, "usage_other", metered_at: now)

    # A legacy non-grant pending row on the same account must NOT be requeued by top-up.
    seed_pending(account_id, "usage_legacy_unpriced",
      metered_at: now,
      attempts: 3,
      next_attempt_after_seconds: 3600
    )

    PricingBackfill.run(%{repo: @repo, now: now, limit: 100})

    assert %{attempts: 1, next_attempt_at: backed_off} = pending_row(account_id, "usage_topup")

    assert %{attempts: 1, next_attempt_at: other_backed_off} =
             pending_row(other_id, "usage_other")

    assert %{status: "waived_missing_pricing"} = pending_row(account_id, "usage_legacy_unpriced")

    # Seed another legacy non-grant pending row right before top-up to verify Credits.issue_grant ignores it.
    seed_pending(account_id, "usage_legacy_unpriced_2",
      metered_at: now,
      attempts: 2,
      next_attempt_after_seconds: 3600
    )

    assert %{attempts: 2, next_attempt_at: legacy_next} =
             pending_row(account_id, "usage_legacy_unpriced_2")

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

    # Legacy non-grant row on the same account must be untouched by issue_grant.
    assert %{attempts: 2, next_attempt_at: ^legacy_next} =
             pending_row(account_id, "usage_legacy_unpriced_2")

    # Other accounts must be untouched.
    assert %{attempts: 1, next_attempt_at: ^other_backed_off} =
             pending_row(other_id, "usage_other")
  end

  test "ensure_account is hoisted: one read-only check per account and zero upserts on existing accounts" do
    account_id = ensure_account("example-ba-hoist")
    seed_grant_pending_retryable(account_id, "usage_hoist_1")
    seed_grant_pending_retryable(account_id, "usage_hoist_2")
    seed_grant_pending_retryable(account_id, "usage_hoist_3")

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
    seed_grant_pending_retryable(account_id, "usage_concurrent_1")
    seed_grant_pending_retryable(account_id, "usage_concurrent_2")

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

    seed_grant_pending(account_id, "usage_poison",
      snapshot: %{"meter_components" => [%{"component" => 1, "quantity" => 1}]}
    )

    seed_grant_pending_retryable(account_id, "usage_after_poison")

    now = ~U[2026-07-09 12:00:00Z]
    summary = PricingBackfill.run(%{repo: @repo, now: now, limit: 100})

    assert summary.selected_count == 2
    assert summary.failed_count == 2
    assert Map.has_key?(summary.failed_reasons, "billing_account_surface_mismatch")
    assert %{attempts: 1, status: "pending"} = pending_row(account_id, "usage_poison")
    assert %{attempts: 1, status: "pending"} = pending_row(account_id, "usage_after_poison")
  end

  test "a sweep summary names the failure reasons and waives unpriced rows" do
    account_id = ensure_account("example-ba-reasons")
    seed_pending(account_id, "usage_unpriced_1")
    seed_pending(account_id, "usage_unpriced_2")
    other_id = ensure_account("example-ba-reasons-other")
    seed_grant_pending_retryable(other_id, "usage_wrong_surface")

    summary =
      PricingBackfill.run(%{repo: @repo, now: ~U[2026-07-09 12:00:00Z], limit: 100})

    assert summary.selected_count == 1
    assert summary.waived_count == 2
    assert summary.waived_missing_count == 2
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
      seed_grant_pending(account_id, key,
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
             waived_count: 3,
             waived_missing_count: 1,
             backed_off_count: 0
           } = PricingBackfill.run(%{repo: @repo, now: now, limit: 100})

    assert %{"across" => 1_200, "subsecond" => 2, "storage" => 60} = ledger(account_id)

    for key <- ["before", "retried", "microsecond"] do
      assert %{status: "waived_pre_pricing", attempts: 0} = pending_row(account_id, key)
    end

    assert %{status: "waived_missing_pricing", attempts: 0} = pending_row(account_id, "other")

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
        assert {:ok, %{status: "waived_missing_pricing", charged_credits: 0, idempotent: false}} =
                 BillingCore.RepoCharges.charge_meter_event(event)
      end)

    assert ingest_log =~
             ~s[billing meter event missing pricing (waived) provider="unpriced_provider" sku="unpriced_model_x" resource_kind="llm"]

    refute ingest_log =~ account_id
    refute ingest_log =~ source_key

    assert [{%{count: 1}, %{surface: "comma", phase: "ingest"}}] = :ets.tab2list(events)
    assert %{status: "waived_missing_pricing"} = pending_row(account_id, source_key)
    assert ledger(account_id) == %{}

    :ets.delete_all_objects(events)

    retry_log =
      capture_log(fn ->
        assert {:ok, %{status: "waived_missing_pricing", charged_credits: 0, idempotent: true}} =
                 BillingCore.RepoCharges.charge_meter_event(event)

        assert %{
                 selected_count: 0,
                 waived_count: 0,
                 backed_off_count: 0
               } =
                 PricingBackfill.run(%{repo: @repo, now: ~U[2026-07-09 12:00:00Z], limit: 10})
      end)

    refute retry_log =~ "billing meter event missing pricing"
    assert :ets.tab2list(events) == []
  end

  test "unpriced ingest is immediately waived and PendingChargeWorker sweeps zero backlog" do
    account_id = ensure_account("example-ba-solo-unpriced-warn")
    metered_at = ~U[2026-07-09 12:00:00Z]

    assert {:ok, %{status: "waived_missing_pricing", charged_credits: 0, idempotent: false}} =
             BillingCore.RepoCharges.charge_meter_event(%{
               repo: @repo,
               billing_account_id: account_id,
               source_key: "solo-unpriced-waived",
               surface: "comma",
               product_owner_type: "workspace",
               product_owner_id: account_id,
               entrypoint: "agent",
               tenant_id: "example-tenant",
               group_id: "example-group",
               actor_type: "system",
               resource_kind: "llm",
               provider: "unpriced_provider",
               sku: "unpriced_solo_waived",
               metered_at: metered_at,
               meter_components: [%{component: :input, meter_unit: :token, quantity: 100}]
             })

    assert %{status: "waived_missing_pricing", attempts: 0} =
             pending_row(account_id, "solo-unpriced-waived")

    run = fn opts ->
      PricingBackfill.run(%{repo: @repo, now: metered_at, limit: opts[:limit]})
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

        {:noreply, next_state} =
          BillingCore.Metering.PendingChargeWorker.handle_info(:run, state)

        assert next_state.stuck_sweeps == 0
      end)

    refute log =~ "billing pending charges remain unpriced"
    refute log =~ "backlog made no progress"
  end

  test "missing_pricing waives a stale pool_window_grant_pending row and clears pending_reason" do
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
             waived_count: 1,
             waived_missing_count: 1,
             backed_off_count: 0,
             pending_count: 0
           } = PricingBackfill.run(%{repo: @repo, now: metered_at, limit: 100})

    assert %{status: "waived_missing_pricing", attempts: 0} = pending_row(account_id, source_key)
    assert ledger(account_id) == %{}

    assert [[snapshot_json]] =
             Ecto.Adapters.SQL.query!(
               @repo,
               "SELECT meter_snapshot FROM pending_meter_charges WHERE billing_account_id = $1 AND source_key = $2",
               [account_id, source_key]
             ).rows

    snapshot =
      if is_binary(snapshot_json), do: Jason.decode!(snapshot_json), else: snapshot_json

    refute Map.has_key?(snapshot, "pending_reason")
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

    Ecto.Adapters.SQL.query!(
      @repo,
      """
      INSERT INTO pending_meter_charges (
        id, billing_account_id, source_key, resource_kind, provider, sku,
        meter_snapshot, status, metered_at, expires_at, inserted_at
      ) VALUES ($1, $2, $3, 'vm', 'l4es', $4, $5::text::jsonb, 'expired_unpriced', $6, $7, now())
      """,
      [
        "pmc_expired_l4es_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        account_id,
        source_key,
        sku,
        Jason.encode!(PricingBackfill.meter_snapshot(event)),
        metered_at,
        DateTime.add(metered_at, 31, :day)
      ]
    )

    start = DateTime.add(metered_at, 31, :day)
    later = DateTime.add(start, 1, :second)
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

    assert {:ok, _pool} =
             BillingCore.TeamWorkspacePools.ensure_pool(org_id, account_id, repo: @repo)

    :ok =
      BillingCore.Accounts.ensure_account(%{
        repo: @repo,
        billing_account_id: account_id,
        surface: "bridge",
        required_surface: "bridge",
        product_owner_type: "organization",
        product_owner_id: org_id
      })

    for pending_ev <- [event, pre_price] do
      Ecto.Adapters.SQL.query!(
        @repo,
        """
        INSERT INTO pending_meter_charges (
          id, billing_account_id, source_key, resource_kind, provider, sku,
          meter_snapshot, status, metered_at, expires_at, inserted_at
        ) VALUES ($1, $2, $3, 'vm', 'l4es', $4, $5::text::jsonb, 'pending', $6, $7, now())
        """,
        [
          "pmc_l4es_#{SystemsRuntime.Proc.unique_integer([:positive])}",
          account_id,
          pending_ev.source_key,
          pending_ev.sku,
          Jason.encode!(
            PricingBackfill.meter_snapshot(
              Map.put(pending_ev, :pending_reason, "pool_window_grant_pending")
            )
          ),
          pending_ev.metered_at,
          DateTime.add(pending_ev.metered_at, 365 * 86_400, :second)
        ]
      )
    end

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

    assert [[waived_snapshot_json]] =
             Ecto.Adapters.SQL.query!(
               @repo,
               "SELECT meter_snapshot FROM pending_meter_charges WHERE billing_account_id = $1 AND source_key = $2",
               [account_id, pre_price.source_key]
             ).rows

    waived_snapshot =
      if is_binary(waived_snapshot_json),
        do: Jason.decode!(waived_snapshot_json),
        else: waived_snapshot_json

    refute Map.has_key?(waived_snapshot, "pending_reason")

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

  test "regression: team workspace member $5 cap is never breached by retroactive pricing on missing-pricing calls" do
    events = :ets.new(:cap_regression_missing_events, [:duplicate_bag, :public])
    handler_id = "cap-regression-missing-#{SystemsRuntime.Proc.unique_integer([:positive])}"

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

    uniq = SystemsRuntime.Proc.unique_integer([:positive])
    org_id = "org_cap_reg_#{uniq}"
    ws_id = "ws_cap_reg_#{uniq}"
    bft_user_id = "bft_cap_reg_#{uniq}"
    comma_user_id = "usr_cap_reg_#{uniq}"
    org_ba = "ba_teams_#{org_id}"
    pool_ba = "ba_team_pool_#{org_id}"
    member_ba = "ba_team_ws_#{ws_id}"
    w_start = ~U[2026-12-01 00:00:00Z]
    w_end = ~U[2027-01-01 00:00:00Z]
    metered_at = ~U[2026-12-10 12:00:00Z]

    assert {:ok, _pool} =
             BillingCore.TeamWorkspacePools.ensure_pool(org_id, org_ba, repo: @repo)

    window_id = "tpw_cap_reg_#{uniq}"

    Ecto.Adapters.SQL.query!(
      @repo,
      """
      INSERT INTO team_workspace_pool_windows (
        id, org_id, pool_billing_account_id, window_index, period_start, period_end, inserted_at
      ) VALUES ($1, $2, $3, 0, $4, $5, now())
      """,
      [window_id, org_id, pool_ba, w_start, w_end]
    )

    {:ok, _grant} =
      BillingCore.Credits.issue_grant(%{
        repo: @repo,
        billing_account_id: pool_ba,
        credits: 50_000_000,
        valid_from: w_start,
        expires_at: w_end,
        source_type: "team_workspace_pool",
        source_id: "grant_cap_reg_#{uniq}",
        source_event_id: "grant_cap_reg_#{uniq}",
        idempotency_key: "test:grant_cap_reg_#{uniq}",
        metadata: %{"team_workspace_pool_test" => true}
      })

    # Member monthly cap = $5 (5,000,000 credits)
    assert {:ok, _cap} =
             BillingCore.TeamWorkspacePools.upsert_member_cap(%{
               repo: @repo,
               org_id: org_id,
               bft_user_id: bft_user_id,
               comma_user_id: comma_user_id,
               workspace_id: ws_id,
               member_billing_account_id: member_ba,
               pool_billing_account_id: pool_ba,
               binding_id: "bind_cap_reg_#{uniq}",
               binding_version: 1,
               cap_credits: 5_000_000,
               actor_user_id: "admin_1",
               at: w_start
             })

    # Seed priced model and consume $3.64 (3,640,000 credits)
    priced_sku = "priced-model-#{uniq}"

    Ecto.Adapters.SQL.query!(
      @repo,
      """
      INSERT INTO meter_pricing_catalog (
        id, resource_kind, provider, sku, component, meter_unit,
        usd_micros_per_unit, effective_at, version
      ) VALUES ($1, 'llm', 'openai', $2, 'input', 'token', 1, $3, 'v1')
      """,
      ["price_#{priced_sku}", priced_sku, w_start]
    )

    assert {:ok, %{charged_credits: 3_640_000}} =
             BillingCore.RepoCharges.charge_meter_event(%{
               repo: @repo,
               billing_account_id: member_ba,
               source_key: "priced_call_#{uniq}",
               resource_kind: "llm",
               provider: "openai",
               sku: priced_sku,
               metered_at: metered_at,
               authorized_at: metered_at,
               binding_version: 1,
               surface: "comma",
               product_owner_type: "workspace",
               product_owner_id: ws_id,
               typed_sink: false,
               meter_components: [%{component: :input, meter_unit: :token, quantity: 3_640_000}]
             })

    # Now make 10 calls to an unpriced model totaling $29.26 (29,260,000 credits at retroactive rate)
    unpriced_sku = "unpriced-frontier-#{uniq}"

    unpriced_events =
      for i <- 1..10 do
        %{
          repo: @repo,
          billing_account_id: member_ba,
          source_key: "unpriced_call_#{uniq}_#{i}",
          resource_kind: "llm",
          provider: "deepseek",
          sku: unpriced_sku,
          metered_at: DateTime.add(metered_at, i, :second),
          authorized_at: metered_at,
          binding_version: 1,
          surface: "comma",
          product_owner_type: "workspace",
          product_owner_id: ws_id,
          typed_sink: false,
          meter_components: [%{component: :input, meter_unit: :token, quantity: 2_926_000}]
        }
      end

    for ev <- unpriced_events do
      assert {:ok, %{status: "waived_missing_pricing", charged_credits: 0, idempotent: false}} =
               BillingCore.RepoCharges.charge_meter_event(ev)

      assert %{status: "waived_missing_pricing"} = pending_row(member_ba, ev.source_key)
    end

    assert length(:ets.tab2list(events)) == 10

    assert Enum.all?(:ets.tab2list(events), fn {m, meta} ->
             m == %{count: 1} and meta.surface == "comma" and meta.phase == "ingest"
           end)

    # Insert retroactive pricing with effective_at BEFORE metered_at
    Ecto.Adapters.SQL.query!(
      @repo,
      """
      INSERT INTO meter_pricing_catalog (
        id, resource_kind, provider, sku, component, meter_unit,
        usd_micros_per_unit, effective_at, version
      ) VALUES ($1, 'llm', 'deepseek', $2, 'input', 'token', 1, $3, 'v1')
      """,
      ["price_#{unpriced_sku}", unpriced_sku, w_start]
    )

    # Run PricingBackfill + retry same source_key -> zero retroactive charges!
    assert %{charged_count: 0, selected_count: 0, waived_count: 0} =
             PricingBackfill.run(%{
               repo: @repo,
               now: DateTime.add(metered_at, 60, :second),
               limit: 100
             })

    :ets.delete_all_objects(events)

    assert {:ok, %{status: "waived_missing_pricing", charged_credits: 0, idempotent: true}} =
             BillingCore.RepoCharges.charge_meter_event(hd(unpriced_events))

    assert :ets.tab2list(events) == []

    # Member usage stays at $3.64 (3,640,000), never breaching the $5 (5,000,000) cap.
    assert [[3_640_000]] =
             Ecto.Adapters.SQL.query!(
               @repo,
               """
               SELECT used_credits FROM team_workspace_member_usage_windows
               WHERE org_id = $1 AND bft_user_id = $2 AND window_id = $3
               """,
               [org_id, bft_user_id, window_id]
             ).rows

    priced_key = "priced_call_#{uniq}"
    assert %{^priced_key => 3_640_000} = ledger(member_ba)
    assert map_size(ledger(member_ba)) == 1
  end

  test "regression: legacy non-grant pending rows are waived to waived_missing_pricing even when retroactive pricing exists" do
    uniq = SystemsRuntime.Proc.unique_integer([:positive])
    account_id = ensure_account("example-ba-legacy-sweep-#{uniq}")
    sku = "legacy-priced-#{uniq}"
    now = ~U[2026-12-10 12:00:00Z]

    # Retroactive pricing exists before metered_at
    Ecto.Adapters.SQL.query!(
      @repo,
      """
      INSERT INTO meter_pricing_catalog (
        id, resource_kind, provider, sku, component, meter_unit,
        usd_micros_per_unit, effective_at, version
      ) VALUES ($1, 'llm', 'deepseek', $2, 'input', 'token', 1, $3, 'v1')
      """,
      ["price_#{sku}", sku, ~U[2026-01-01 00:00:00Z]]
    )

    # Seed one unexpired and one expired legacy pending row (NOT pool_window_grant_pending)
    seed_pending(account_id, "legacy_unexpired_#{uniq}",
      metered_at: ~U[2026-12-09 12:00:00Z],
      provider: "deepseek",
      sku: sku,
      snapshot: %{
        "meter_components" => [
          %{"component" => "input", "meter_unit" => "token", "quantity" => 10_000}
        ]
      }
    )

    seed_pending(account_id, "legacy_expired_#{uniq}",
      metered_at: ~U[2026-06-01 12:00:00Z],
      provider: "deepseek",
      sku: sku,
      snapshot: %{
        "meter_components" => [
          %{"component" => "input", "meter_unit" => "token", "quantity" => 20_000}
        ]
      }
    )

    summary = PricingBackfill.run(%{repo: @repo, now: now, limit: 100})
    assert summary.charged_count == 0
    assert summary.selected_count == 0
    assert summary.waived_count == 2
    assert summary.waived_missing_count == 2

    assert %{status: "waived_missing_pricing"} =
             pending_row(account_id, "legacy_unexpired_#{uniq}")

    assert %{status: "waived_missing_pricing"} = pending_row(account_id, "legacy_expired_#{uniq}")
    assert ledger(account_id) == %{}

    # PendingChargeWorker treats waived progress as healthy (stuck_sweeps stays 0)
    {:ok, state} =
      BillingCore.Metering.PendingChargeWorker.init(
        enabled: false,
        run: fn _opts -> summary end,
        stuck_sweep_threshold: 1,
        interval_ms: :timer.hours(1)
      )

    {:noreply, next_state} = BillingCore.Metering.PendingChargeWorker.handle_info(:run, state)
    assert next_state.stuck_sweeps == 0
  end

  test "regression: pool_window_grant_pending row is preserved and settled once grant lands" do
    uniq = SystemsRuntime.Proc.unique_integer([:positive])
    org_id = "org_grant_keep_#{uniq}"
    org_ba = "ba_teams_#{org_id}"
    pool_ba = "ba_team_pool_#{org_id}"
    ws_id = "ws_grant_keep_#{uniq}"
    member_ba = "ba_team_ws_#{ws_id}"
    w_start = ~U[2026-12-01 00:00:00Z]
    w_end = ~U[2027-01-01 00:00:00Z]
    metered_at = ~U[2026-12-10 12:00:00Z]

    assert {:ok, _pool} =
             BillingCore.TeamWorkspacePools.ensure_pool(org_id, org_ba, repo: @repo)

    window_id = "tpw_grant_keep_#{uniq}"

    Ecto.Adapters.SQL.query!(
      @repo,
      """
      INSERT INTO team_workspace_pool_windows (
        id, org_id, pool_billing_account_id, window_index, period_start, period_end, inserted_at
      ) VALUES ($1, $2, $3, 0, $4, $5, now())
      """,
      [window_id, org_id, pool_ba, w_start, w_end]
    )

    # Create a planned allocation on this window so the charge enters pool_window_grant_pending
    alloc_id = "tpa_keep_#{uniq}"

    Ecto.Adapters.SQL.query!(
      @repo,
      """
      INSERT INTO team_workspace_pool_allocations (
        id, org_id, pool_billing_account_id, window_id, provider, payment_key,
        target_seats, delta_credits, status, inserted_at, updated_at
      ) VALUES ($1, $2, $3, $4, 'stripe', $5, 10, 10000000, 'planned', now(), now())
      """,
      [alloc_id, org_id, pool_ba, window_id, "pi_keep_#{uniq}"]
    )

    assert {:ok, _cap} =
             BillingCore.TeamWorkspacePools.upsert_member_cap(%{
               repo: @repo,
               org_id: org_id,
               bft_user_id: "bft_keep_#{uniq}",
               comma_user_id: "usr_keep_#{uniq}",
               workspace_id: ws_id,
               member_billing_account_id: member_ba,
               pool_billing_account_id: pool_ba,
               binding_id: "bind_keep_#{uniq}",
               binding_version: 1,
               cap_credits: 5_000_000,
               actor_user_id: "admin_1",
               at: w_start
             })

    sku = "grant-keep-sku-#{uniq}"

    Ecto.Adapters.SQL.query!(
      @repo,
      """
      INSERT INTO meter_pricing_catalog (
        id, resource_kind, provider, sku, component, meter_unit,
        usd_micros_per_unit, effective_at, version
      ) VALUES ($1, 'llm', 'openai', $2, 'input', 'token', 1, $3, 'v1')
      """,
      ["price_#{sku}", sku, w_start]
    )

    source_key = "grant_pending_call_#{uniq}"

    assert {:pending, %{status: "pending", pending_reason: "pool_window_grant_pending"}} =
             BillingCore.RepoCharges.charge_meter_event(%{
               repo: @repo,
               billing_account_id: member_ba,
               source_key: source_key,
               resource_kind: "llm",
               provider: "openai",
               sku: sku,
               metered_at: metered_at,
               authorized_at: metered_at,
               binding_version: 1,
               surface: "comma",
               product_owner_type: "workspace",
               product_owner_id: ws_id,
               typed_sink: false,
               meter_components: [%{component: :input, meter_unit: :token, quantity: 25_000}]
             })

    # Sweep while allocation is still pending -> NOT waived, stays pending & backed off
    assert %{selected_count: 1, charged_count: 0, waived_count: 0, pending_count: 1} =
             PricingBackfill.run(%{repo: @repo, now: metered_at, limit: 100})

    assert %{status: "pending", attempts: 1} = pending_row(member_ba, source_key)

    # Mark allocation active + issue pool grant -> sweep settles and charges!
    Ecto.Adapters.SQL.query!(
      @repo,
      "UPDATE team_workspace_pool_allocations SET status = 'active' WHERE id = $1",
      [alloc_id]
    )

    {:ok, _grant} =
      BillingCore.Credits.issue_grant(%{
        repo: @repo,
        billing_account_id: pool_ba,
        credits: 10_000_000,
        valid_from: w_start,
        expires_at: w_end,
        source_type: "team_workspace_pool",
        source_id: "grant_keep_#{uniq}",
        source_event_id: "grant_keep_#{uniq}",
        idempotency_key: "test:grant_keep_#{uniq}",
        metadata: %{"team_workspace_pool_test" => true}
      })

    assert %{selected_count: 1, charged_count: 1, waived_count: 0, pending_count: 0} =
             PricingBackfill.run(%{
               repo: @repo,
               now: DateTime.add(metered_at, 120, :second),
               limit: 100
             })

    assert %{^source_key => 25_000} = ledger(member_ba)
  end

  test "regression: live retry on same source_key waives legacy non-grant pending and keeps expired_unpriced zero-credit for all providers" do
    uniq = SystemsRuntime.Proc.unique_integer([:positive])
    account_id = ensure_account("example-ba-live-retry-legacy-#{uniq}")
    now = ~U[2026-12-10 12:00:00Z]

    {:ok, _grant} =
      BillingCore.Credits.issue_grant(%{
        repo: @repo,
        billing_account_id: account_id,
        idempotency_key: "grant-live-retry-#{uniq}",
        source_type: "manual_topup",
        credits: 1_000_000,
        valid_from: ~U[2026-01-01 00:00:00Z],
        expires_at: ~U[2027-01-01 00:00:00Z],
        policy_snapshot: %{}
      })

    # Seed pricing for both non-fenced LLM and fenced L4ES
    l4es_sku = "sandbox-live-retry-#{uniq}"
    seed_sandbox_price(l4es_sku, ~U[2026-01-01 00:00:00Z])

    llm_sku = "anthropic/claude-opus-5.5"

    Ecto.Adapters.SQL.query!(
      @repo,
      """
      INSERT INTO meter_pricing_catalog (
        id, resource_kind, provider, sku, component, meter_unit,
        usd_micros_per_unit, effective_at, version
      ) VALUES ($1, 'llm', 'openrouter', $2, 'input', 'token', 10, $3, 'v1')
      ON CONFLICT DO NOTHING
      """,
      ["price_or_opus_#{uniq}", llm_sku, ~U[2026-01-01 00:00:00Z]]
    )

    # 1. Legacy non-grant pending for non-fenced LLM (openrouter)
    llm_key = "legacy_llm_retry_#{uniq}"

    seed_pending(account_id, llm_key,
      metered_at: now,
      resource_kind: "llm",
      provider: "openrouter",
      sku: llm_sku,
      snapshot: %{
        "meter_components" => [
          %{"component" => "input", "meter_unit" => "token", "quantity" => 10_000}
        ]
      }
    )

    # 2. Legacy non-grant pending for fenced provider (l4es)
    l4es_key = "legacy_l4es_retry_#{uniq}"

    seed_pending(account_id, l4es_key,
      metered_at: now,
      resource_kind: "vm",
      provider: "l4es",
      sku: l4es_sku,
      snapshot: %{"component" => "runtime", "meter_unit" => "second", "quantity" => 600}
    )

    # 3. expired_unpriced for non-fenced LLM (openrouter)
    expired_key = "expired_llm_retry_#{uniq}"

    Ecto.Adapters.SQL.query!(
      @repo,
      """
      INSERT INTO pending_meter_charges (
        id, billing_account_id, source_key, resource_kind, provider, sku,
        meter_snapshot, status, metered_at, expires_at, inserted_at
      ) VALUES ($1, $2, $3, 'llm', 'openrouter', $4, $5::text::jsonb, 'expired_unpriced', $6, $7, now())
      """,
      [
        "pmc_exp_llm_#{uniq}",
        account_id,
        expired_key,
        llm_sku,
        Jason.encode!(%{
          "billing_account_id" => account_id,
          "source_key" => expired_key,
          "resource_kind" => "llm",
          "provider" => "openrouter",
          "sku" => llm_sku
        }),
        now,
        DateTime.add(now, 31, :day)
      ]
    )

    # Live retries WITHOUT running PricingBackfill.run: all must settle at 0 credits!
    assert {:ok, %{status: "waived_missing_pricing", charged_credits: 0, idempotent: true}} =
             BillingCore.RepoCharges.charge_meter_event(%{
               repo: @repo,
               billing_account_id: account_id,
               source_key: llm_key,
               surface: "comma",
               product_owner_type: "workspace",
               product_owner_id: account_id,
               resource_kind: "llm",
               provider: "openrouter",
               sku: llm_sku,
               metered_at: now,
               typed_sink: false,
               meter_components: [%{component: :input, meter_unit: :token, quantity: 10_000}]
             })

    assert {:ok, %{status: "waived_missing_pricing", charged_credits: 0, idempotent: true}} =
             BillingCore.RepoCharges.charge_meter_event(%{
               repo: @repo,
               billing_account_id: account_id,
               source_key: l4es_key,
               surface: "comma",
               product_owner_type: "workspace",
               product_owner_id: account_id,
               resource_kind: "vm",
               provider: "l4es",
               sku: l4es_sku,
               component: :runtime,
               meter_unit: :second,
               quantity: 600,
               metered_at: now,
               typed_sink: false
             })

    assert {:ok, %{status: "expired_unpriced", charged_credits: 0, idempotent: true}} =
             BillingCore.RepoCharges.charge_meter_event(%{
               repo: @repo,
               billing_account_id: account_id,
               source_key: expired_key,
               surface: "comma",
               product_owner_type: "workspace",
               product_owner_id: account_id,
               resource_kind: "llm",
               provider: "openrouter",
               sku: llm_sku,
               metered_at: now,
               typed_sink: false,
               meter_components: [%{component: :input, meter_unit: :token, quantity: 10_000}]
             })

    assert %{status: "waived_missing_pricing"} = pending_row(account_id, llm_key)
    assert %{status: "waived_missing_pricing"} = pending_row(account_id, l4es_key)
    assert %{status: "expired_unpriced"} = pending_row(account_id, expired_key)
    assert ledger(account_id) == %{}

    assert [[1_000_000]] =
             Ecto.Adapters.SQL.query!(
               @repo,
               "SELECT remaining_credits FROM credit_grants WHERE billing_account_id = $1",
               [account_id]
             ).rows
  end

  test "regression: pool_window_grant_pending_sql classifies all 5 meter_snapshot jsonb shapes accurately" do
    uniq = SystemsRuntime.Proc.unique_integer([:positive])
    account_id = ensure_account("example-ba-jsonb-shapes-#{uniq}")
    now = ~U[2026-12-10 12:00:00Z]
    expires_at = DateTime.add(now, 30, :day)

    insert_raw = fn source_key, jsonb_sql, param ->
      Ecto.Adapters.SQL.query!(
        @repo,
        """
        INSERT INTO pending_meter_charges (
          id, billing_account_id, source_key, resource_kind, provider, sku,
          meter_snapshot, status, metered_at, expires_at, inserted_at
        ) VALUES ($1, $2, $3, 'llm', 'openai', 'gpt-test', #{jsonb_sql}, 'pending', $5, $6, now())
        """,
        ["pmc_shape_#{source_key}", account_id, source_key, param, now, expires_at]
      )
    end

    # 1. JSONB object with top-level pending_reason -> recognized as grant pending (surface mismatch keeps it pending)
    key_obj = "shape_obj_#{uniq}"

    insert_raw.(
      key_obj,
      "$4::jsonb",
      %{
        "billing_account_id" => account_id,
        "source_key" => key_obj,
        "surface" => "bridge",
        "product_owner_type" => "workspace",
        "product_owner_id" => account_id,
        "resource_kind" => "llm",
        "provider" => "openai",
        "sku" => "gpt-test",
        "metered_at" => DateTime.to_iso8601(now),
        "pending_reason" => "pool_window_grant_pending"
      }
    )

    # 2. JSONB string with spaces around colon -> recognized as grant pending
    key_str_space = "shape_str_space_#{uniq}"

    str_space_payload =
      ~s({"billing_account_id": "#{account_id}", "source_key": "#{key_str_space}", "surface": "bridge", "product_owner_type": "workspace", "product_owner_id": "#{account_id}", "resource_kind": "llm", "provider": "openai", "sku": "gpt-test", "metered_at": "#{DateTime.to_iso8601(now)}", "pending_reason": "pool_window_grant_pending"})

    insert_raw.(key_str_space, "to_jsonb($4::text)", str_space_payload)

    # 3. Nested owner_snapshot.pending_reason -> NOT recognized (waived)
    key_nested = "shape_nested_#{uniq}"

    insert_raw.(
      key_nested,
      "$4::jsonb",
      %{
        "billing_account_id" => account_id,
        "source_key" => key_nested,
        "owner_snapshot" => %{"pending_reason" => "pool_window_grant_pending"}
      }
    )

    # 4. Underscore substitution in JSONB string -> NOT recognized (waived)
    key_underscore = "shape_underscore_#{uniq}"

    insert_raw.(
      key_underscore,
      "to_jsonb($4::text)",
      ~s({"pending_reason":"poolXwindowXgrantXpending"})
    )

    # 5. Malformed JSON string -> does NOT error and NOT recognized (waived)
    key_broken = "shape_broken_#{uniq}"
    insert_raw.(key_broken, "to_jsonb($4::text)", "{broken")

    summary = PricingBackfill.run(%{repo: @repo, now: now, limit: 100})

    assert summary.selected_count == 2
    assert summary.waived_missing_count == 3

    assert %{status: "pending", attempts: 1} = pending_row(account_id, key_obj)
    assert %{status: "pending", attempts: 1} = pending_row(account_id, key_str_space)
    assert %{status: "waived_missing_pricing"} = pending_row(account_id, key_nested)
    assert %{status: "waived_missing_pricing"} = pending_row(account_id, key_underscore)
    assert %{status: "waived_missing_pricing"} = pending_row(account_id, key_broken)
  end

  test "regression: Credits.issue_grant skips locked pending_meter_charges rows without AB-BA deadlock" do
    uniq = SystemsRuntime.Proc.unique_integer([:positive])
    account_id = "example-ba-skip-locked-#{uniq}"
    locked_key = "grant_locked_#{uniq}"
    unlocked_key = "grant_unlocked_#{uniq}"
    now = ~U[2026-12-10 12:00:00Z]
    parent = SystemsRuntime.Proc.self()

    Ecto.Adapters.SQL.Sandbox.checkin(@repo)
    Ecto.Adapters.SQL.Sandbox.mode(@repo, :auto)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.mode(@repo, :manual) end)

    try do
      ensure_account(account_id)

      seed_grant_pending(account_id, locked_key,
        metered_at: now,
        attempts: 2,
        next_attempt_after_seconds: 3600
      )

      seed_grant_pending(account_id, unlocked_key,
        metered_at: now,
        attempts: 2,
        next_attempt_after_seconds: 3600
      )

      tx_a =
        Task.async(fn ->
          @repo.transaction(fn ->
            Ecto.Adapters.SQL.query!(
              @repo,
              """
              SELECT id
              FROM pending_meter_charges
              WHERE billing_account_id = $1 AND source_key = $2
              FOR UPDATE
              """,
              [account_id, locked_key]
            )

            SystemsRuntime.Proc.send(parent, :tx_a_locked_pending)

            SystemsRuntime.Proc.receive do
              :tx_b_done -> :ok
            end

            Ecto.Adapters.SQL.query!(
              @repo,
              "SELECT id FROM billing_accounts WHERE id = $1 FOR NO KEY UPDATE",
              [account_id]
            )

            :ok
          end)
        end)

      try do
        SystemsRuntime.Proc.receive do
          :tx_a_locked_pending -> :ok
        end

        assert {:ok, {:ok, %{idempotent: false}}} =
                 @repo.transaction(fn ->
                   Ecto.Adapters.SQL.query!(
                     @repo,
                     "SELECT id FROM billing_accounts WHERE id = $1 FOR UPDATE",
                     [account_id]
                   )

                   BillingCore.Credits.issue_grant(%{
                     repo: @repo,
                     billing_account_id: account_id,
                     idempotency_key: "topup-skip-locked-#{uniq}",
                     source_type: "manual_topup",
                     credits: 5_000_000,
                     valid_from: now,
                     expires_at: DateTime.add(now, 30 * 24 * 3600, :second),
                     policy_snapshot: %{}
                   })
                 end)

        SystemsRuntime.Proc.send(tx_a.pid, :tx_b_done)
        assert {:ok, :ok} = Task.await(tx_a, :infinity)
      after
        Task.shutdown(tx_a, :brutal_kill)
      end

      # Locked row was skipped (no deadlock), unlocked row was requeued.
      assert %{attempts: 2} = pending_row(account_id, locked_key)
      assert %{attempts: 0} = pending_row(account_id, unlocked_key)
    after
      Ecto.Adapters.SQL.query!(
        @repo,
        "DELETE FROM credit_grant_events WHERE billing_account_id = $1",
        [account_id]
      )

      Ecto.Adapters.SQL.query!(
        @repo,
        "DELETE FROM credit_grants WHERE billing_account_id = $1",
        [account_id]
      )

      Ecto.Adapters.SQL.query!(
        @repo,
        "DELETE FROM credit_balances WHERE billing_account_id = $1",
        [account_id]
      )

      Ecto.Adapters.SQL.query!(
        @repo,
        "DELETE FROM pending_meter_charges WHERE billing_account_id = $1",
        [account_id]
      )

      Ecto.Adapters.SQL.query!(
        @repo,
        "DELETE FROM billing_accounts WHERE id = $1",
        [account_id]
      )

      Ecto.Adapters.SQL.Sandbox.mode(@repo, :manual)
    end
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

  # Inserts a pool_window_grant_pending charge.
  defp seed_grant_pending(account_id, source_key, opts) do
    snapshot =
      Map.merge(
        %{"pending_reason" => "pool_window_grant_pending"},
        Keyword.get(opts, :snapshot, %{})
      )

    seed_pending(account_id, source_key, Keyword.put(opts, :snapshot, snapshot))
  end

  # Inserts a pool_window_grant_pending charge with a mismatched surface so
  # replay fails with a retryable error and applies backoff.
  defp seed_grant_pending_retryable(account_id, source_key, opts \\ []) do
    snapshot =
      Map.merge(
        %{
          "pending_reason" => "pool_window_grant_pending",
          "surface" => "bridge"
        },
        Keyword.get(opts, :snapshot, %{})
      )

    seed_pending(account_id, source_key, Keyword.put(opts, :snapshot, snapshot))
  end

  # Inserts a legacy non-grant pending charge.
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
