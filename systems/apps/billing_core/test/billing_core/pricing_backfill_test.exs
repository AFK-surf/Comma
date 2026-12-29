defmodule BillingCore.Metering.PricingBackfillTest do
  use SystemsClock.Case, async: false

  alias BillingCore.{Accounts, Credits, Repo, RepoCharges, Time}
  alias BillingCore.Metering.PricingBackfill

  @now ~U[2026-06-17 00:00:00Z]
  @start ~U[2026-06-17 12:00:00Z]
  @sweep_at ~U[2026-06-18 00:00:00Z]
  @account "pricing-backfill-test"
  @token_sku "pricing-backfill-test-tokens"
  @sandbox_sku "pricing-backfill-test-sandbox"
  @large_sku "pricing-backfill-test-sandbox-large"
  @grant_pending "pool_window_grant_pending"

  setup_all do
    unless SystemsRuntime.Proc.whereis(Repo), do: start_supervised!(Repo)
    Ecto.Migrator.run(Repo, :up, all: true)
    Ecto.Adapters.SQL.Sandbox.mode(Repo, :manual)
    :ok
  end

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    :ok = Accounts.ensure_account(event("setup"))
    :ok
  end

  test "replays a pool-grant-pending charge and leaves the ingest waiver terminal" do
    unpriced = event("usage_unpriced", quantity: 2)

    assert {:ok, %{status: "waived_missing_pricing", charged_credits: 0}} =
             RepoCharges.charge_meter_event(unpriced)

    grant = issue_grant(50)
    insert_price("llm", "openai", @token_sku, "token", @now, 10, "v1")

    seed_pending(event("usage_grant_pending", quantity: 2, pending_reason: @grant_pending))

    assert %{charged_count: 1, pending_count: 0, failed_count: 0} =
             sweep(@sweep_at)

    assert [["usage_grant_pending", 20]] = ledger()
    assert remaining(grant) == 30
    assert [] = pending("usage_grant_pending")

    assert {:ok, %{status: "waived_missing_pricing", charged_credits: 0, idempotent: true}} =
             RepoCharges.charge_meter_event(unpriced)

    assert [["usage_grant_pending", 20]] = ledger()
  end

  test "waives legacy non-grant pending usage without charging when pricing exists" do
    grant = issue_grant(50)
    insert_price("llm", "openai", @token_sku, "token", @now, 10, "v1")
    original = event("usage_old")
    seed_pending(original)

    assert %{waived_count: 1, waived_missing_count: 1, charged_count: 0} =
             sweep(@sweep_at)

    assert [["waived_missing_pricing", @token_sku, at, _snapshot]] = pending("usage_old")
    assert DateTime.compare(at, @now) == :eq

    assert {:ok, %{status: "waived_missing_pricing", charged_credits: 0, idempotent: true}} =
             RepoCharges.charge_meter_event(original)

    assert remaining(grant) == 50
    assert [] = ledger()
  end

  test "clips pending L4ES usage at the first price and uses the price at usage end" do
    grant = issue_grant(10_000)

    for {key, started, ended} <- [
          {"before", ~U[2026-06-17 10:00:00Z], ~U[2026-06-17 11:00:00Z]},
          {"across", ~U[2026-06-17 11:50:00Z], ~U[2026-06-17 12:20:00Z]},
          {"subsecond", ~U[2026-06-17 11:59:59.001Z], ~U[2026-06-17 12:00:02.000Z]},
          {"after", ~U[2026-06-17 12:20:00Z], ~U[2026-06-17 12:30:00Z]}
        ] do
      seed_pending(
        sandbox_event(key,
          pending_reason: @grant_pending,
          quantity: div(DateTime.diff(ended, started, :millisecond), 1_000),
          interval_start_ms: DateTime.to_unix(started, :millisecond),
          metered_at: ended
        )
      )
    end

    insert_price("vm", "l4es", @sandbox_sku, "second", @start, 1, "v1")
    insert_price("vm", "l4es", @sandbox_sku, "second", ~U[2026-06-17 12:10:00Z], 2, "v2")

    now = ~U[2026-06-17 13:00:00Z]

    assert %{
             charged_count: 3,
             waived_count: 1,
             pending_count: 0,
             failed_count: 0
           } =
             sweep(now)

    assert [["across", 2_400], ["after", 1_200], ["subsecond", 2]] = ledger()
    assert remaining(grant) == 6_398

    assert [["waived_pre_pricing", @sandbox_sku, before_at, _snapshot]] =
             pending("before")

    assert DateTime.compare(before_at, ~U[2026-06-17 11:00:00Z]) == :eq

    for key <- ["across", "after", "subsecond"], do: assert(pending(key) == [])

    assert %{charged_count: 0, waived_count: 0, pending_count: 0, selected_count: 0} = sweep(now)

    assert {:ok, %{status: "waived_pre_pricing", charged_credits: 0, idempotent: true}} =
             RepoCharges.charge_meter_event(
               sandbox_event("before", quantity: 5, metered_at: ~U[2026-06-17 12:00:05Z])
             )

    assert [["across", 2_400], ["after", 1_200], ["subsecond", 2]] = ledger()
  end

  test "a live retry of a waived missing-pricing event preserves the original L4ES facts" do
    metered_at = ~U[2026-06-17 11:59:59Z]

    original =
      sandbox_event("sandbox-usage",
        quantity: 59,
        interval_start_ms: DateTime.to_unix(~U[2026-06-17 11:59:00Z], :millisecond),
        metered_at: metered_at
      )

    assert {:ok, %{status: "waived_missing_pricing", charged_credits: 0}} =
             RepoCharges.charge_meter_event(original)

    assert [["waived_missing_pricing", @sandbox_sku, original_at, %{"quantity" => 59}]] =
             stored = pending("sandbox-usage")

    assert DateTime.compare(original_at, metered_at) == :eq

    insert_price("vm", "l4es", @sandbox_sku, "second", @start, 1, "v1")
    insert_price("vm", "l4es", @large_sku, "second", @now, 10, "v1")

    retry =
      Map.merge(original, %{
        sku: @large_sku,
        quantity: 61,
        interval_end_ms: DateTime.to_unix(~U[2026-06-17 12:00:01Z], :millisecond)
      })

    assert {:ok, %{status: "waived_missing_pricing", charged_credits: 0, idempotent: true}} =
             RepoCharges.charge_meter_event(retry)

    assert pending("sandbox-usage") == stored
    assert [] = ledger()
  end

  test "an expired L4ES source key stays expired after pricing starts" do
    original = sandbox_event("expired-sandbox", quantity: 60)
    seed_pending(original, "expired_unpriced")
    expires_at = Time.add_one_month(@now)
    insert_price("vm", "l4es", @sandbox_sku, "second", expires_at, 1, "v1")
    after_pricing = DateTime.add(expires_at, 2, :second)
    stored = pending("expired-sandbox")

    assert %{charged_count: 0, selected_count: 0} = sweep(after_pricing)

    assert {:ok, %{status: "expired_unpriced", charged_credits: 0, idempotent: true}} =
             RepoCharges.charge_meter_event(%{original | metered_at: after_pricing})

    assert [["expired_unpriced", @sandbox_sku, expired_at, _snapshot]] = stored
    assert DateTime.compare(expired_at, @now) == :eq
    assert pending("expired-sandbox") == stored
    assert [] = ledger()
  end

  defp event(source_key, attrs \\ []) do
    Map.merge(
      %{
        repo: Repo,
        billing_account_id: @account,
        source_key: source_key,
        resource_kind: "llm",
        provider: "openai",
        sku: @token_sku,
        component: :runtime,
        meter_unit: :token,
        quantity: 1,
        metered_at: @now,
        surface: "comma",
        product_owner_type: "workspace",
        product_owner_id: @account,
        typed_sink: false
      },
      Map.new(attrs)
    )
  end

  defp sandbox_event(source_key, attrs) do
    event(
      source_key,
      [resource_kind: "vm", provider: "l4es", sku: @sandbox_sku, meter_unit: :second] ++ attrs
    )
  end

  defp seed_pending(event, status \\ "pending") do
    rows(
      """
      INSERT INTO pending_meter_charges
        (id, billing_account_id, source_key, resource_kind, provider, sku, meter_snapshot,
         status, metered_at, expires_at)
      VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10)
      """,
      [
        "#{@account}:#{event.source_key}",
        @account,
        event.source_key,
        event.resource_kind,
        event.provider,
        event.sku,
        PricingBackfill.meter_snapshot(event),
        status,
        event.metered_at,
        Time.add_one_month(event.metered_at)
      ]
    )
  end

  defp insert_price(kind, provider, sku, unit, effective_at, rate, version) do
    rows(
      """
      INSERT INTO meter_pricing_catalog
        (id, resource_kind, provider, sku, component, meter_unit, effective_at,
         usd_micros_per_unit, version)
      VALUES ($1, $2, $3, $4, 'runtime', $5, $6, $7, $8)
      """,
      ["#{sku}:#{version}", kind, provider, sku, unit, effective_at, Decimal.new(rate), version]
    )
  end

  defp issue_grant(credits) do
    {:ok, %{id: id}} =
      Credits.issue_grant(%{
        repo: Repo,
        billing_account_id: @account,
        idempotency_key: "backfill-grant",
        source_type: "manual_contract",
        credits: credits,
        valid_from: @now,
        expires_at: ~U[2026-07-17 00:00:00Z]
      })

    id
  end

  defp remaining(id) do
    [[remaining]] = rows("SELECT remaining_credits FROM credit_grants WHERE id = $1", [id])
    remaining
  end

  defp sweep(at), do: PricingBackfill.run(%{repo: Repo, now: at, typed_sink: false})

  defp pending(key) do
    rows(
      """
      SELECT status, sku, metered_at, meter_snapshot FROM pending_meter_charges
      WHERE billing_account_id = $1 AND source_key = $2
      """,
      [@account, key]
    )
  end

  defp ledger do
    rows(
      "SELECT source_key, charged_credits FROM credit_ledger WHERE billing_account_id = $1 ORDER BY source_key",
      [@account]
    )
  end

  defp rows(sql, params), do: Ecto.Adapters.SQL.query!(Repo, sql, params).rows
end
