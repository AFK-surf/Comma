defmodule BillingCommerce.TeamWorkspacePoolTest do
  use SystemsClock.Case, async: false

  alias BillingCommerce.{
    ManualGrantCommands,
    ManualGrants,
    PackageCatalog,
    PaidCycles,
    PaymentRights,
    RedeemCodeCommands,
    TeamWorkspacePool
  }

  alias BillingCommerce.TeamWorkspacePool.MonthlyWindows
  alias BillingCore.{Accounts, Credits, MediaJobs, TeamWorkspacePools}

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(BillingCore.Repo)
    seed_teams_package!()
    :ok
  end

  test "a prepaid top-up provisions a windowless pool and payment rights revoke only unspent credits" do
    repo = BillingCore.Repo

    Ecto.Adapters.SQL.query!(
      repo,
      """
      INSERT INTO meter_pricing_catalog (
        id, resource_kind, provider, sku, component, meter_unit,
        usd_micros_per_unit, version, effective_at, inserted_at
      ) VALUES ('price_topup_test', 'llm', 'test', 'topup', 'input', 'token', 1, 1,
                '2026-01-01T00:00:00Z', now())
      """,
      []
    )

    for {suffix, action} <- [
          {"refund", %{type: :refund, full: true}},
          {"dispute", %{type: :dispute, id: "dp_example", status: "lost"}}
        ] do
      org_id = "org_prepaid_" <> suffix
      org_account = TeamWorkspacePools.org_billing_account_id(org_id)
      pool_id = TeamWorkspacePools.pool_billing_account_id(org_id)
      attrs = %{repo: repo, org_id: org_id, credits: 100, idempotency_key: "example_payment"}

      assert :ok =
               Accounts.ensure_teams_self_serve_account(%{
                 repo: repo,
                 billing_account_id: org_account,
                 surface: "bridge",
                 product_owner_type: "organization",
                 product_owner_id: org_id
               })

      assert {:ok,
              %{
                id: grant_id,
                billing_account_id: ^pool_id,
                remaining_credits: 100,
                idempotent: false
              }} =
               TeamWorkspacePool.issue_prepaid_topup_grant(attrs)

      assert {:ok, %{id: ^grant_id, remaining_credits: 100, idempotent: true}} =
               TeamWorkspacePool.issue_prepaid_topup_grant(attrs)

      assert {:ok, %{pool_window_id: nil, pool_debit: 60, grant_debits: [%{grant_id: ^grant_id}]}} =
               BillingCore.RepoCharges.charge_meter_event(%{
                 repo: repo,
                 billing_account_id: org_account,
                 surface: "bridge",
                 product_owner_type: "organization",
                 product_owner_id: org_id,
                 resource_kind: "llm",
                 provider: "test",
                 sku: "topup",
                 source_key: "example_charge",
                 metered_at: SystemsClock.utc_now(),
                 meter_components: [%{component: :input, meter_unit: :token, quantity: 60}]
               })

      assert {:ok, %{id: other_grant}} =
               TeamWorkspacePool.issue_prepaid_topup_grant(%{
                 attrs
                 | idempotency_key: "unrelated_payment",
                   credits: 25
               })

      compensation = %{
        repo: repo,
        billing_account_id: pool_id,
        credit_grant_id: grant_id,
        payment_action: action,
        source_event_id: "example_" <> suffix
      }

      assert {:ok, %{applied_credits: 40, unapplied_credits: 60, remaining_credits: 0}} =
               Credits.payment_rights(compensation)

      assert {:ok, %{applied_credits: 0, idempotent: true}} = Credits.payment_rights(compensation)

      assert {:ok, %{id: ^grant_id, remaining_credits: 0, status: "revoked", idempotent: true}} =
               TeamWorkspacePool.issue_prepaid_topup_grant(attrs)

      assert {:ok,
              %{
                pool: %{
                  window_id: nil,
                  remaining_credits: 25,
                  active_grants: [%{"id" => ^other_grant, "expires_at" => nil}]
                }
              }} = TeamWorkspacePools.get_org_usage_snapshot(org_id, SystemsClock.utc_now())

      assert %{rows: [[25]]} =
               Ecto.Adapters.SQL.query!(
                 repo,
                 "SELECT balance_credits FROM credit_balances WHERE billing_account_id = $1",
                 [pool_id]
               )
    end
  end

  test "MonthlyWindows.slice/2 handles leap day, 31st clamping, and truncated end with zero gaps" do
    # 2028 is a leap year: Jan 31 -> Feb 29 -> Mar 31 -> Apr 30.
    leap = MonthlyWindows.slice(~U[2028-01-31 00:00:00Z], ~U[2028-04-30 00:00:00Z])

    assert Enum.map(leap, &{&1.window_index, &1.period_start, &1.period_end}) == [
             {0, ~U[2028-01-31 00:00:00Z], ~U[2028-02-29 00:00:00Z]},
             {1, ~U[2028-02-29 00:00:00Z], ~U[2028-03-31 00:00:00Z]},
             {2, ~U[2028-03-31 00:00:00Z], ~U[2028-04-30 00:00:00Z]}
           ]

    # Non-leap year with truncated final window.
    trunc = MonthlyWindows.slice(~U[2026-01-31 00:00:00Z], ~U[2026-04-15 12:00:00Z])

    assert Enum.map(trunc, &{&1.window_index, &1.period_start, &1.period_end}) == [
             {0, ~U[2026-01-31 00:00:00Z], ~U[2026-02-28 00:00:00Z]},
             {1, ~U[2026-02-28 00:00:00Z], ~U[2026-03-31 00:00:00Z]},
             {2, ~U[2026-03-31 00:00:00Z], ~U[2026-04-15 12:00:00Z]}
           ]

    # Stripe 30th-anchor quarter [2026-04-30, 2026-07-31) merges 1-day tail into 3rd window (exact 3 windows).
    q_apr30 = MonthlyWindows.slice(~U[2026-04-30 00:00:00Z], ~U[2026-07-31 00:00:00Z])

    assert Enum.map(q_apr30, &{&1.window_index, &1.period_start, &1.period_end}) == [
             {0, ~U[2026-04-30 00:00:00Z], ~U[2026-05-30 00:00:00Z]},
             {1, ~U[2026-05-30 00:00:00Z], ~U[2026-06-30 00:00:00Z]},
             {2, ~U[2026-06-30 00:00:00Z], ~U[2026-07-31 00:00:00Z]}
           ]
  end

  test "PaidCycles issues only due window grant (valid_from = window.period_start), scheduler sweeps Month 2, and metadata has zero payment collision keys" do
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)

    org_id = "org_qtr_1"
    org_ba = "ba_teams_" <> org_id
    pool_ba = "ba_team_pool_" <> org_id
    now = SystemsClock.utc_now() |> DateTime.truncate(:second)
    q_start = DateTime.add(now, -300, :second)
    q_end = DateTime.shift(q_start, month: 3)

    {sub, _cycle_id} = seed_teams_subscription!(org_id, org_ba, q_start, q_end)

    assert {:ok, %{cycle_count: 1}} =
             PaidCycles.record_invoice(
               sub,
               %{package_code: "teams_seat_qtr", version: "v1", grant_credits: 0},
               "in_qtr_1",
               %{
                 provider: "stripe",
                 payment_intent_id: "pi_qtr_1",
                 valid_from: q_start,
                 expires_at: q_end,
                 fully_refunded: false,
                 disputes: %{},
                 teams_seats: 100
               },
               now
             )

    allocs = list_allocations(org_id)
    assert length(allocs) == 3

    [a1, a2, a3] = allocs
    assert a1.status == "active"
    assert is_binary(a1.grant_id)
    assert a1.delta_credits == 8_000_000_000

    assert a2.status == "planned"
    assert is_nil(a2.grant_id)
    assert a2.delta_credits == 8_000_000_000

    assert a3.status == "planned"
    assert is_nil(a3.grant_id)
    assert a3.delta_credits == 8_000_000_000

    w1_end = DateTime.shift(q_start, month: 1)

    # Verify grant valid_from == window.period_start (not now!) and zero collision keys in metadata.
    [[valid_from, expires_at, metadata]] =
      Ecto.Adapters.SQL.query!(
        BillingCore.Repo,
        "SELECT valid_from, expires_at, metadata FROM credit_grants WHERE id = $1",
        [a1.grant_id]
      ).rows

    assert DateTime.compare(valid_from, q_start) == :eq
    assert DateTime.compare(expires_at, w1_end) == :eq
    refute Map.has_key?(metadata, "stripe_payment_intent_id")
    refute Map.has_key?(metadata, "provider_payment_id")

    # Passing a future `at` BEFORE server clock advances must NOT release Month 2 early.
    t_m2 = DateTime.add(w1_end, 30, :second)

    assert {:ok, %{processed: 0, issued: 0}} =
             TeamWorkspacePool.run_due_team_pool_allocations(%{at: t_m2})

    assert [%{status: "active"}, %{status: "planned"}, %{status: "planned"}] =
             list_allocations(org_id)

    # Advance server clock to Month 2 boundary -> dedicated scheduler sweep materializes Window 2 grant.
    SystemsClock.advance(DateTime.diff(t_m2, now, :millisecond))

    assert {:ok, %{processed: 1, issued: 1}} =
             TeamWorkspacePool.run_due_team_pool_allocations(%{at: t_m2})

    [_, a2_after, a3_after] = list_allocations(org_id)
    assert a2_after.status == "active"
    assert is_binary(a2_after.grant_id)
    assert a3_after.status == "planned"

    [[m2_valid_from]] =
      Ecto.Adapters.SQL.query!(
        BillingCore.Repo,
        "SELECT valid_from FROM credit_grants WHERE id = $1",
        [a2_after.grant_id]
      ).rows

    assert DateTime.compare(m2_valid_from, w1_end) == :eq

    # Verify pool balance projection at t_m2 is 8B (Window 2 active at t_m2).
    assert [[8_000_000_000]] =
             Ecto.Adapters.SQL.query!(
               BillingCore.Repo,
               "SELECT balance_credits FROM credit_balances WHERE billing_account_id = $1",
               [pool_ba]
             ).rows
  end

  test "order-independent seat-delta proration and high-seat-first then base then full refund preserves base entitlement" do
    now = SystemsClock.utc_now() |> DateTime.truncate(:second)
    q_start = DateTime.add(now, -15 * 86_400, :second)
    q_mid = now
    q_end = DateTime.shift(q_start, month: 3)

    # Org A: Base (100 seats) arrives first, then Upgrade (150 seats) at mid-Month-1.
    org_a = "org_order_a"
    {sub_a, _} = seed_teams_subscription!(org_a, "ba_teams_" <> org_a, q_start, q_end)

    assert {:ok, _} =
             PaidCycles.record_invoice(
               sub_a,
               %{package_code: "teams_seat_qtr", version: "v1", grant_credits: 0},
               "in_a_base",
               %{
                 provider: "stripe",
                 payment_intent_id: "pi_a_base",
                 valid_from: q_start,
                 expires_at: q_end,
                 fully_refunded: false,
                 disputes: %{},
                 teams_seats: 100
               },
               q_mid
             )

    assert {:ok, _} =
             PaidCycles.record_invoice(
               sub_a,
               %{package_code: "teams_seat_qtr", version: "v1", grant_credits: 0},
               "in_a_upg",
               %{
                 provider: "stripe",
                 payment_intent_id: "pi_a_upg",
                 valid_from: q_mid,
                 expires_at: q_end,
                 fully_refunded: false,
                 disputes: %{},
                 teams_seats: 150
               },
               q_mid
             )

    # Org B: Upgrade (150 seats) arrives FIRST, then Base (100 seats) arrives SECOND.
    org_b = "org_order_b"
    {sub_b, _} = seed_teams_subscription!(org_b, "ba_teams_" <> org_b, q_start, q_end)

    assert {:ok, _} =
             PaidCycles.record_invoice(
               sub_b,
               %{package_code: "teams_seat_qtr", version: "v1", grant_credits: 0},
               "in_b_upg",
               %{
                 provider: "stripe",
                 payment_intent_id: "pi_b_upg",
                 valid_from: q_mid,
                 expires_at: q_end,
                 fully_refunded: false,
                 disputes: %{},
                 teams_seats: 150
               },
               q_mid
             )

    assert {:ok, _} =
             PaidCycles.record_invoice(
               sub_b,
               %{package_code: "teams_seat_qtr", version: "v1", grant_credits: 0},
               "in_b_base",
               %{
                 provider: "stripe",
                 payment_intent_id: "pi_b_base",
                 valid_from: q_start,
                 expires_at: q_end,
                 fully_refunded: false,
                 disputes: %{},
                 teams_seats: 100
               },
               q_mid
             )

    # Window totals must be IDENTICAL regardless of arrival order!
    totals_a = window_totals(org_a)
    totals_b = window_totals(org_b)
    assert totals_a == totals_b

    # Now fully refund the high-seat payment on Org B: base 100-seat entitlement must survive on ALL 3 windows (including Window 1 where grant_id != nil!).
    assert {:ok, _} =
             PaymentRights.apply("pi_b_upg", "evt_ref_b_upg", fn ->
               {:ok, %{type: :refund, full: true, amount: 10_000}}
             end)

    [w1_total, w2_total, w3_total] = window_totals(org_b)
    assert w1_total == 8_000_000_000
    assert w2_total == 8_000_000_000
    assert w3_total == 8_000_000_000

    # Base-first -> Upgrade -> Refund Base: Upgrade's 150-seat entitlement must survive!
    assert {:ok, _} =
             PaymentRights.apply("pi_a_base", "evt_ref_a_base", fn ->
               {:ok, %{type: :refund, full: true, amount: 24_000}}
             end)

    [_a_w1, a_w2, a_w3] = window_totals(org_a)
    assert a_w2 == 12_000_000_000
    assert a_w3 == 12_000_000_000
  end

  test "overlapping windows (manual+signup, M2Square reversal+repurchase, Stripe refund+resubscribe), manual/paid isolation, exhausted dispute restore, and production M2Square shape" do
    # Pin a non-clamping date so shifting `q2_start = q_start + 2d` by 3 months
    # always leaves a full 2-day tail gap (e.g. Nov 29 + 3 months clamps to Feb 28).
    SystemsClock.manual(epoch: ~U[2026-06-15 12:00:00Z])
    on_exit(&SystemsClock.reset/0)

    now = SystemsClock.utc_now() |> DateTime.truncate(:second)
    q_start = DateTime.add(now, -5 * 86_400, :second)
    q_end = DateTime.shift(q_start, month: 3)

    # 1. Manual window + initial paid signup partially overlapping, plus same payment_key isolation.
    org_ov1 = "org_overlap_manual_1"
    {sub_ov1, _} = seed_teams_subscription!(org_ov1, "ba_teams_" <> org_ov1, q_start, q_end)

    assert {:ok, _} =
             TeamWorkspacePool.grant_manual_pool(%{
               org_id: org_ov1,
               credits: 500_000_000,
               valid_from: DateTime.add(q_start, -10 * 86_400, :second),
               expires_at: DateTime.add(q_start, 10 * 86_400, :second),
               manual_ref: "shared_key_1",
               at: now
             })

    # Paid signup overlapping manual window must succeed without MatchError and without manual offsetting paid!
    assert {:ok, _} =
             PaidCycles.record_invoice(
               sub_ov1,
               %{package_code: "teams_seat_qtr", version: "v1", grant_credits: 0},
               "in_ov1_1",
               %{
                 provider: "stripe",
                 payment_intent_id: "shared_key_1",
                 valid_from: q_start,
                 expires_at: q_end,
                 fully_refunded: false,
                 disputes: %{},
                 teams_seats: 100
               },
               now
             )

    # Assert paid allocations across overlapped + gap windows strictly equal exact 3-month entitlement (24B).
    ov1_paid_sum =
      list_allocations(org_ov1)
      |> Enum.filter(&(&1.provider == "stripe" and &1.payment_key == "shared_key_1"))
      |> Enum.map(& &1.delta_credits)
      |> Enum.sum()

    assert ov1_paid_sum == 3 * 8_000_000_000

    # Refunding Stripe payment "shared_key_1" must NOT revoke the manual allocation with the same payment_key!
    assert {:ok, _} =
             PaymentRights.apply("shared_key_1", "evt_ref_shared_1", fn ->
               {:ok, %{type: :refund, full: true, amount: 24_000}}
             end)

    assert [[1]] =
             Ecto.Adapters.SQL.query!(
               BillingCore.Repo,
               "SELECT COUNT(*) FROM team_workspace_pool_allocations WHERE org_id = $1 AND provider = 'manual' AND status = 'active'",
               [org_ov1]
             ).rows

    # 2. Production-shape M2Square (NO `provider` key, `payment_intent_id: "m2square:<mch>"`) + reversal + overlapping repurchase.
    org_m2_prod = "org_m2_prod_1"
    org_m2_ba = "ba_teams_" <> org_m2_prod

    {sub_m2_1, cyc_m2_1} =
      seed_teams_subscription!(org_m2_prod, org_m2_ba, q_start, q_end, "m2square_term")

    m2_key_1 = "m2square:mch_prod_001"

    assert {:ok, _} =
             PaidCycles.record_invoice(
               sub_m2_1,
               %{package_code: "teams_seat_qtr", version: "v1", grant_credits: 0},
               m2_key_1,
               %{
                 payment_intent_id: m2_key_1,
                 valid_from: q_start,
                 expires_at: q_end,
                 fully_refunded: false,
                 disputes: %{},
                 teams_seats: 30
               },
               now
             )

    assert :ok =
             PaidCycles.revoke_payment_source!(BillingCore.Repo, org_m2_ba, cyc_m2_1, m2_key_1)

    assert Enum.all?(list_allocations(org_m2_prod), &(&1.status == "revoked"))

    # Repurchase shifted by 2 days overlaps old windows and succeeds.
    q2_start = DateTime.add(q_start, 2 * 86_400, :second)
    q2_end = DateTime.shift(q2_start, month: 3)

    {sub_m2_2, _} =
      seed_teams_subscription!(org_m2_prod, org_m2_ba, q2_start, q2_end, "m2square_term", "2")

    m2_key_2 = "m2square:mch_prod_002"

    assert {:ok, _} =
             PaidCycles.record_invoice(
               sub_m2_2,
               %{package_code: "teams_seat_qtr", version: "v1", grant_credits: 0},
               m2_key_2,
               %{
                 payment_intent_id: m2_key_2,
                 valid_from: q2_start,
                 expires_at: q2_end,
                 fully_refunded: false,
                 disputes: %{},
                 teams_seats: 30
               },
               now
             )

    # 3. Stripe refund + overlapping re-subscribe succeeds.
    org_sr = "org_stripe_resub_1"
    org_sr_ba = "ba_teams_" <> org_sr
    {sub_sr_1, _} = seed_teams_subscription!(org_sr, org_sr_ba, q_start, q_end)

    assert {:ok, _} =
             PaidCycles.record_invoice(
               sub_sr_1,
               %{package_code: "teams_seat_qtr", version: "v1", grant_credits: 0},
               "in_sr_1",
               %{
                 provider: "stripe",
                 payment_intent_id: "pi_sr_1",
                 valid_from: q_start,
                 expires_at: q_end,
                 fully_refunded: false,
                 disputes: %{},
                 teams_seats: 100
               },
               now
             )

    assert {:ok, _} =
             PaymentRights.apply("pi_sr_1", "evt_sr_ref_1", fn ->
               {:ok, %{type: :refund, full: true, amount: 24_000}}
             end)

    {sub_sr_2, _} =
      seed_teams_subscription!(org_sr, org_sr_ba, q2_start, q2_end, "stripe_subscription", "2")

    assert {:ok, _} =
             PaidCycles.record_invoice(
               sub_sr_2,
               %{package_code: "teams_seat_qtr", version: "v1", grant_credits: 0},
               "in_sr_2",
               %{
                 provider: "stripe",
                 payment_intent_id: "pi_sr_2",
                 valid_from: q2_start,
                 expires_at: q2_end,
                 fully_refunded: false,
                 disputes: %{},
                 teams_seats: 100
               },
               now
             )

    # Verify pi_sr_2 across reused + 2-day tail gap window strictly conserves 3-month entitlement (no 3.94x over-grant!).
    sr2_allocs =
      list_allocations(org_sr)
      |> Enum.filter(&(&1.payment_key == "pi_sr_2"))

    assert length(sr2_allocs) == 4
    [sr2_w1, sr2_w2, sr2_w3, sr2_tail] = sr2_allocs
    assert sr2_w1.status == "active"
    assert sr2_w2.delta_credits > 7_500_000_000
    assert sr2_w3.delta_credits > 7_500_000_000
    # 2-day tail gap window must be ~2/30 of a month (~516M-571M), NEVER a full 8B month!
    assert sr2_tail.delta_credits < 1_000_000_000
    assert sr2_tail.delta_credits > 400_000_000

    sr2_sum = Enum.sum(Enum.map(sr2_allocs, & &1.delta_credits))

    # Telescoping service-month proration guarantees EXACT zero-error conservation (24B).
    assert sr2_sum == 3 * 8_000_000_000

    assert [[sr2_bal]] =
             Ecto.Adapters.SQL.query!(
               BillingCore.Repo,
               "SELECT balance_credits FROM credit_balances WHERE billing_account_id = $1",
               ["ba_team_pool_" <> org_sr]
             ).rows

    assert sr2_bal == sr2_w1.delta_credits

    # 4. Exhausted (remaining == 0) unexpired grant dispute-won restores `active` and snapshot keeps non-zero used_credits.
    org_ex = "org_exhaust_disp_1"
    org_ex_ba = "ba_teams_" <> org_ex
    pool_ex_ba = "ba_team_pool_" <> org_ex
    {sub_ex, _} = seed_teams_subscription!(org_ex, org_ex_ba, q_start, q_end)

    assert {:ok, _} =
             PaidCycles.record_invoice(
               sub_ex,
               %{package_code: "teams_seat_qtr", version: "v1", grant_credits: 0},
               "in_ex_1",
               %{
                 provider: "stripe",
                 payment_intent_id: "pi_ex_1",
                 valid_from: q_start,
                 expires_at: q_end,
                 fully_refunded: false,
                 disputes: %{},
                 teams_seats: 100
               },
               now
             )

    [ex_a1 | _] = list_allocations(org_ex)

    # Exhaust grant remaining_credits to 0 and record member usage in the active window.
    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      "UPDATE credit_grants SET remaining_credits = 0 WHERE id = $1",
      [ex_a1.grant_id]
    )

    [[ex_w1_id, ex_w1_s, ex_w1_e]] =
      Ecto.Adapters.SQL.query!(
        BillingCore.Repo,
        "SELECT id, period_start, period_end FROM team_workspace_pool_windows WHERE org_id = $1 ORDER BY period_start ASC LIMIT 1",
        [org_ex]
      ).rows

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO team_workspace_member_usage_windows (
        org_id, bft_user_id, window_id, member_billing_account_id,
        period_start, period_end, used_credits, pool_debited_credits, updated_at
      ) VALUES ($1, 'bft_ex_u1', $2, 'ba_team_ws_ws_ex_1', $3, $4, 8000000000, 8000000000, now())
      """,
      [org_ex, ex_w1_id, ex_w1_s, ex_w1_e]
    )

    assert {:ok, _} =
             PaymentRights.apply("pi_ex_1", "evt_ex_dp_open", fn ->
               {:ok, %{type: :dispute, id: "dp_ex_1", status: "under_review"}}
             end)

    assert {:ok, _} =
             PaymentRights.apply("pi_ex_1", "evt_ex_dp_won", fn ->
               {:ok, %{type: :dispute, id: "dp_ex_1", status: "won"}}
             end)

    assert [["active"]] =
             Ecto.Adapters.SQL.query!(
               BillingCore.Repo,
               "SELECT status FROM credit_grants WHERE id = $1 AND billing_account_id = $2",
               [ex_a1.grant_id, pool_ex_ba]
             ).rows

    assert {:ok, %{pool: %{used_credits: 8_000_000_000}}} =
             TeamWorkspacePools.get_org_usage_snapshot(org_ex, now, repo: BillingCore.Repo)
  end

  test "multi-dispute aggregation, terminal revoked immunity to late won, and M2Square revoke_payment_source!" do
    org_id = "org_disp_1"
    org_ba = "ba_teams_" <> org_id
    now = SystemsClock.utc_now() |> DateTime.truncate(:second)
    q_start = DateTime.add(now, -3600, :second)
    q_end = DateTime.shift(q_start, month: 3)

    {sub, _} = seed_teams_subscription!(org_id, org_ba, q_start, q_end)

    assert {:ok, _} =
             PaidCycles.record_invoice(
               sub,
               %{package_code: "teams_seat_qtr", version: "v1", grant_credits: 0},
               "in_disp_1",
               %{
                 provider: "stripe",
                 payment_intent_id: "pi_disp_1",
                 valid_from: q_start,
                 expires_at: q_end,
                 fully_refunded: false,
                 disputes: %{},
                 teams_seats: 100
               },
               q_start
             )

    # Partial refund preserves credits.
    assert {:ok, _} =
             PaymentRights.apply("pi_disp_1", "evt_part_1", fn ->
               {:ok, %{type: :refund, full: false, amount: 500}}
             end)

    assert [%{status: "active"}, %{status: "planned"}, %{status: "planned"}] =
             list_allocations(org_id)

    # Open two disputes: dp_1 and dp_2 -> suspended.
    assert {:ok, _} =
             PaymentRights.apply("pi_disp_1", "evt_dp1_open", fn ->
               {:ok, %{type: :dispute, id: "dp_1", status: "needs_response"}}
             end)

    assert {:ok, _} =
             PaymentRights.apply("pi_disp_1", "evt_dp2_open", fn ->
               {:ok, %{type: :dispute, id: "dp_2", status: "under_review"}}
             end)

    assert Enum.all?(list_allocations(org_id), &(&1.status == "suspended"))

    # Win dp_1 only -> STILL suspended because dp_2 is open!
    assert {:ok, _} =
             PaymentRights.apply("pi_disp_1", "evt_dp1_won", fn ->
               {:ok, %{type: :dispute, id: "dp_1", status: "won"}}
             end)

    assert Enum.all?(list_allocations(org_id), &(&1.status == "suspended"))

    # Win dp_2 -> all disputes won -> Window 1 restored to active, Window 2 & 3 back to planned!
    assert {:ok, _} =
             PaymentRights.apply("pi_disp_1", "evt_dp2_won", fn ->
               {:ok, %{type: :dispute, id: "dp_2", status: "won"}}
             end)

    assert [%{status: "active"}, %{status: "planned"}, %{status: "planned"}] =
             list_allocations(org_id)

    # Full refund enters terminal `revoked`; late `won` dispute CANNOT revive it.
    assert {:ok, _} =
             PaymentRights.apply("pi_disp_1", "evt_full_ref", fn ->
               {:ok, %{type: :refund, full: true, amount: 24_000}}
             end)

    assert Enum.all?(list_allocations(org_id), &(&1.status == "revoked"))

    assert {:ok, _} =
             PaymentRights.apply("pi_disp_1", "evt_late_won", fn ->
               {:ok, %{type: :dispute, id: "dp_3", status: "won"}}
             end)

    assert Enum.all?(list_allocations(org_id), &(&1.status == "revoked"))

    # M2Square order issuance & revoke_payment_source!
    org_m2 = "org_m2_1"
    org_m2_ba = "ba_teams_" <> org_m2

    {sub_m2, cycle_m2} =
      seed_teams_subscription!(org_m2, org_m2_ba, q_start, q_end, "m2square_term")

    m2_key = "m2square:mch_order_001"

    assert {:ok, _} =
             PaidCycles.record_invoice(
               sub_m2,
               %{package_code: "teams_seat_qtr", version: "v1", grant_credits: 0},
               m2_key,
               %{
                 provider: "m2square",
                 payment_id: m2_key,
                 valid_from: q_start,
                 expires_at: q_end,
                 fully_refunded: false,
                 disputes: %{},
                 teams_seats: 36
               },
               q_start
             )

    [m2_a1, m2_a2, m2_a3] = list_allocations(org_m2)
    assert m2_a1.provider == "m2square"
    assert m2_a1.payment_key == m2_key
    assert m2_a1.status == "active"
    assert m2_a1.delta_credits == 36 * 80_000_000
    assert m2_a2.status == "planned"
    assert m2_a3.status == "planned"

    assert :ok = PaidCycles.revoke_payment_source!(BillingCore.Repo, org_m2_ba, cycle_m2, m2_key)
    assert Enum.all?(list_allocations(org_m2), &(&1.status == "revoked"))
  end

  test "bidirectional dispute open and dispute won conserve seat entitlement in both 150->100 and 100->150 orders" do
    now = SystemsClock.utc_now() |> DateTime.truncate(:second)
    q_start = DateTime.add(now, -5 * 86_400, :second)
    q_end = DateTime.shift(q_start, month: 3)

    # Case A: 150 seats arrives FIRST, then 100 seats base arrives SECOND.
    org_a = "org_bidir_150_100"
    pool_a = "ba_team_pool_" <> org_a
    {sub_a, _} = seed_teams_subscription!(org_a, "ba_teams_" <> org_a, q_start, q_end)

    assert {:ok, _} =
             PaidCycles.record_invoice(
               sub_a,
               %{package_code: "teams_seat_qtr", version: "v1", grant_credits: 0},
               "in_bd_a_150",
               %{
                 provider: "stripe",
                 payment_intent_id: "pi_bd_a_150",
                 valid_from: q_start,
                 expires_at: q_end,
                 fully_refunded: false,
                 disputes: %{},
                 teams_seats: 150
               },
               now
             )

    assert {:ok, _} =
             PaidCycles.record_invoice(
               sub_a,
               %{package_code: "teams_seat_qtr", version: "v1", grant_credits: 0},
               "in_bd_a_100",
               %{
                 provider: "stripe",
                 payment_intent_id: "pi_bd_a_100",
                 valid_from: q_start,
                 expires_at: q_end,
                 fully_refunded: false,
                 disputes: %{},
                 teams_seats: 100
               },
               now
             )

    assert [[12_000_000_000]] =
             Ecto.Adapters.SQL.query!(
               BillingCore.Repo,
               "SELECT balance_credits FROM credit_balances WHERE billing_account_id = $1",
               [pool_a]
             ).rows

    # 150-seat payment enters dispute -> base 100-seat entitlement (8B) MUST remain live!
    assert {:ok, _} =
             PaymentRights.apply("pi_bd_a_150", "evt_bd_a_dp_open", fn ->
               {:ok, %{type: :dispute, id: "dp_bd_a", status: "under_review"}}
             end)

    assert [[8_000_000_000]] =
             Ecto.Adapters.SQL.query!(
               BillingCore.Repo,
               "SELECT balance_credits FROM credit_balances WHERE billing_account_id = $1",
               [pool_a]
             ).rows

    # 150-seat payment wins dispute -> restored pool MUST be capped to 150 seats (12B), NEVER 250 seats (20B)!
    assert {:ok, _} =
             PaymentRights.apply("pi_bd_a_150", "evt_bd_a_dp_won", fn ->
               {:ok, %{type: :dispute, id: "dp_bd_a", status: "won"}}
             end)

    assert [[12_000_000_000]] =
             Ecto.Adapters.SQL.query!(
               BillingCore.Repo,
               "SELECT balance_credits FROM credit_balances WHERE billing_account_id = $1",
               [pool_a]
             ).rows

    assert [12_000_000_000, 12_000_000_000, 12_000_000_000] = window_totals(org_a)

    # Case B: 100 seats base arrives FIRST, then 150 seats upgrade arrives SECOND.
    org_b = "org_bidir_100_150"
    pool_b = "ba_team_pool_" <> org_b
    {sub_b, _} = seed_teams_subscription!(org_b, "ba_teams_" <> org_b, q_start, q_end)

    assert {:ok, _} =
             PaidCycles.record_invoice(
               sub_b,
               %{package_code: "teams_seat_qtr", version: "v1", grant_credits: 0},
               "in_bd_b_100",
               %{
                 provider: "stripe",
                 payment_intent_id: "pi_bd_b_100",
                 valid_from: q_start,
                 expires_at: q_end,
                 fully_refunded: false,
                 disputes: %{},
                 teams_seats: 100
               },
               now
             )

    assert {:ok, _} =
             PaidCycles.record_invoice(
               sub_b,
               %{package_code: "teams_seat_qtr", version: "v1", grant_credits: 0},
               "in_bd_b_150",
               %{
                 provider: "stripe",
                 payment_intent_id: "pi_bd_b_150",
                 valid_from: q_start,
                 expires_at: q_end,
                 fully_refunded: false,
                 disputes: %{},
                 teams_seats: 150
               },
               now
             )

    assert {:ok, _} =
             PaymentRights.apply("pi_bd_b_150", "evt_bd_b_dp_open", fn ->
               {:ok, %{type: :dispute, id: "dp_bd_b", status: "under_review"}}
             end)

    assert [[8_000_000_000]] =
             Ecto.Adapters.SQL.query!(
               BillingCore.Repo,
               "SELECT balance_credits FROM credit_balances WHERE billing_account_id = $1",
               [pool_b]
             ).rows

    assert {:ok, _} =
             PaymentRights.apply("pi_bd_b_150", "evt_bd_b_dp_won", fn ->
               {:ok, %{type: :dispute, id: "dp_bd_b", status: "won"}}
             end)

    assert [[12_000_000_000]] =
             Ecto.Adapters.SQL.query!(
               BillingCore.Repo,
               "SELECT balance_credits FROM credit_balances WHERE billing_account_id = $1",
               [pool_b]
             ).rows

    assert [12_000_000_000, 12_000_000_000, 12_000_000_000] = window_totals(org_b)
  end

  describe "a media job that holds credits of a disputed payment" do
    # 150 seats are entitled to 12B and the 100 seats below them to 8B. The job
    # holds 10B of the 150-seat grant when the dispute opens.
    @held 10_000_000_000

    for {finish, used} <- [cancel: 0, partial: 4_000_000_000, full: @held] do
      test "#{finish} after the dispute is won keeps the pool within 150 seats" do
        %{org: org, pool: pool, job: job, dispute: dispute} = held_job!("won_#{unquote(finish)}")

        dispute.("under_review")
        assert spendable(pool) == 0
        dispute.("won")
        assert spendable(pool) == 2_000_000_000

        finish_job!(job, unquote(used))
        assert spendable(pool) == 12_000_000_000 - unquote(used)
        assert hd(window_totals(org)) == 12_000_000_000
      end

      test "#{finish} during the dispute keeps the pool within 100, then 150 seats" do
        %{org: org, pool: pool, job: job, dispute: dispute} = held_job!("open_#{unquote(finish)}")

        dispute.("under_review")
        finish_job!(job, unquote(used))
        assert spendable(pool) == max(8_000_000_000 - unquote(used), 0)

        dispute.("won")
        assert spendable(pool) == 12_000_000_000 - unquote(used)
        assert hd(window_totals(org)) == 12_000_000_000
      end

      test "#{finish} after the dispute is lost keeps the pool within 100 seats" do
        %{pool: pool, job: job, dispute: dispute} = held_job!("lost_#{unquote(finish)}")

        dispute.("under_review")
        dispute.("lost")
        assert spendable(pool) == 0

        finish_job!(job, unquote(used))
        assert spendable(pool) == max(8_000_000_000 - unquote(used), 0)
      end
    end

    test "credits that could not be trimmed under the hold are trimmed when it ends" do
      %{org: org, pool: pool, job: job, dispute: dispute} = held_job!("late_trim")

      dispute.("under_review")

      Ecto.Adapters.SQL.query!(
        BillingCore.Repo,
        "UPDATE team_workspace_pools SET credits_per_seat = credits_per_seat / 2 WHERE org_id = $1",
        [org]
      )

      dispute.("won")
      assert spendable(pool) == 0

      finish_job!(job, 0)
      assert spendable(pool) == 6_000_000_000
      assert hd(window_totals(org)) == 6_000_000_000
    end
  end

  test "scheduler revokes planned allocations whose cycle was replaced and isolates per-allocation failures across orgs" do
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)

    now = SystemsClock.utc_now() |> DateTime.truncate(:second)
    q_start = DateTime.add(now, -300, :second)
    q_end = DateTime.shift(q_start, month: 3)
    w1_end = DateTime.shift(q_start, month: 1)

    # Org 1: cycle is marked replaced before Month 2 becomes due -> Month 2 & 3 must be revoked, never issued.
    org_rep = "org_replaced_cyc_1"
    {sub_rep, cyc_rep} = seed_teams_subscription!(org_rep, "ba_teams_" <> org_rep, q_start, q_end)

    assert {:ok, _} =
             PaidCycles.record_invoice(
               sub_rep,
               %{package_code: "teams_seat_qtr", version: "v1", grant_credits: 0},
               "in_rep_1",
               %{
                 provider: "stripe",
                 payment_intent_id: "pi_rep_1",
                 valid_from: q_start,
                 expires_at: q_end,
                 fully_refunded: false,
                 disputes: %{},
                 teams_seats: 50
               },
               now
             )

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      "UPDATE billing_subscription_cycles SET status = 'replaced' WHERE id = $1",
      [cyc_rep]
    )

    # Org 2: healthy org whose Month 2 allocation should still issue even if Org 3 fails.
    org_ok = "org_sched_ok_1"
    {sub_ok, _} = seed_teams_subscription!(org_ok, "ba_teams_" <> org_ok, q_start, q_end)

    assert {:ok, _} =
             PaidCycles.record_invoice(
               sub_ok,
               %{package_code: "teams_seat_qtr", version: "v1", grant_credits: 0},
               "in_sched_ok_1",
               %{
                 provider: "stripe",
                 payment_intent_id: "pi_sched_ok_1",
                 valid_from: q_start,
                 expires_at: q_end,
                 fully_refunded: false,
                 disputes: %{},
                 teams_seats: 20
               },
               now
             )

    # Advance server clock into Month 2.
    t_m2 = DateTime.add(w1_end, 60, :second)
    SystemsClock.advance(DateTime.diff(t_m2, now, :millisecond))

    assert {:ok, %{issued: issued_count, failed: 0}} =
             TeamWorkspacePool.run_due_team_pool_allocations(%{at: t_m2})

    assert issued_count >= 1

    # Replaced cycle's Month 2 allocation MUST be revoked with nil grant_id.
    [_, rep_a2, _] = list_allocations(org_rep)
    assert rep_a2.status == "revoked"
    assert is_nil(rep_a2.grant_id)

    # Healthy org's Month 2 allocation MUST be active with a grant_id.
    [_, ok_a2, _] = list_allocations(org_ok)
    assert ok_a2.status == "active"
    assert is_binary(ok_a2.grant_id)
  end

  test "exact 0-error conservation for Jan1->Apr1 refund + Jan3->Apr3 repurchase and 3-month manual window reuse" do
    # 1. Fixed dates: Jan 1..Apr 1 (100 seats) full refund -> Jan 3..Apr 3 (100 seats) repurchase.
    org_exact = "org_exact_jan_1"
    org_exact_ba = "ba_teams_" <> org_exact
    jan1 = ~U[2026-01-01 00:00:00Z]
    apr1 = ~U[2026-04-01 00:00:00Z]
    jan3 = ~U[2026-01-03 00:00:00Z]
    apr3 = ~U[2026-04-03 00:00:00Z]

    {sub_1, _} = seed_teams_subscription!(org_exact, org_exact_ba, jan1, apr1)

    assert {:ok, _} =
             PaidCycles.record_invoice(
               sub_1,
               %{package_code: "teams_seat_qtr", version: "v1", grant_credits: 0},
               "in_jan_1",
               %{
                 provider: "stripe",
                 payment_intent_id: "pi_jan_1",
                 valid_from: jan1,
                 expires_at: apr1,
                 fully_refunded: false,
                 disputes: %{},
                 teams_seats: 100
               },
               jan1
             )

    assert {:ok, _} =
             PaymentRights.apply("pi_jan_1", "evt_jan_ref_1", fn ->
               {:ok, %{type: :refund, full: true, amount: 24_000}}
             end)

    {sub_2, _} =
      seed_teams_subscription!(org_exact, org_exact_ba, jan3, apr3, "stripe_subscription", "2")

    assert {:ok, _} =
             PaidCycles.record_invoice(
               sub_2,
               %{package_code: "teams_seat_qtr", version: "v1", grant_credits: 0},
               "in_jan_2",
               %{
                 provider: "stripe",
                 payment_intent_id: "pi_jan_2",
                 valid_from: jan3,
                 expires_at: apr3,
                 fully_refunded: false,
                 disputes: %{},
                 teams_seats: 100
               },
               jan3
             )

    jan2_allocs =
      list_allocations(org_exact)
      |> Enum.filter(&(&1.payment_key == "pi_jan_2"))

    assert length(jan2_allocs) == 4
    assert Enum.sum(Enum.map(jan2_allocs, & &1.delta_credits)) == 24_000_000_000

    # 2. 3-month manual window [m1_start, m3_end) is sliced into 3 monthly windows, reused by 3-month paid cycle:
    # at m1_start only Month 1 paid (8B) is issued (Months 2 & 3 planned); advancing to m2_start sweeps Month 2 (8B)
    # and resets member usage on Month 2's new window_id; 3-month paid total == exact 24B!
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)

    m1_start = SystemsClock.utc_now() |> DateTime.truncate(:second)
    m2_start = DateTime.shift(m1_start, month: 1)
    m3_end = DateTime.shift(m1_start, month: 3)

    org_man3 = "org_manual_3mo_1"
    org_man3_ba = "ba_teams_" <> org_man3
    pool_man3_ba = "ba_team_pool_" <> org_man3
    {sub_m3, _} = seed_teams_subscription!(org_man3, org_man3_ba, m1_start, m3_end)

    assert {:ok, %{credits: 1_000_000_000, allocations: man3_slices}} =
             TeamWorkspacePool.grant_manual_pool(%{
               org_id: org_man3,
               credits: 1_000_000_000,
               valid_from: m1_start,
               expires_at: m3_end,
               manual_ref: "man_3mo_1",
               at: m1_start
             })

    assert length(man3_slices) == 3
    assert [%{status: "active"}, %{status: "planned"}, %{status: "planned"}] = man3_slices

    assert {:ok, _} =
             PaidCycles.record_invoice(
               sub_m3,
               %{package_code: "teams_seat_qtr", version: "v1", grant_credits: 0},
               "in_man3_1",
               %{
                 provider: "stripe",
                 payment_intent_id: "pi_man3_1",
                 valid_from: m1_start,
                 expires_at: m3_end,
                 fully_refunded: false,
                 disputes: %{},
                 teams_seats: 100
               },
               m1_start
             )

    paid_man3_allocs =
      list_allocations(org_man3)
      |> Enum.filter(&(&1.payment_key == "pi_man3_1"))

    assert [
             %{status: "active", delta_credits: 8_000_000_000},
             %{status: "planned", grant_id: nil, delta_credits: 8_000_000_000},
             %{status: "planned", grant_id: nil, delta_credits: 8_000_000_000}
           ] = paid_man3_allocs

    assert Enum.sum(Enum.map(paid_man3_allocs, & &1.delta_credits)) == 24_000_000_000

    # Seed pricing & member to verify per-month usage reset on Month 2 window_id.
    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO meter_pricing_catalog (
        id, resource_kind, provider, sku, component, meter_unit,
        usd_micros_per_unit, version, effective_at, inserted_at
      ) VALUES
        ('price_man3_llm', 'llm', 'test_p', 'test_s', 'input', 'token', 1, 1, '2025-01-01T00:00:00Z', now())
      ON CONFLICT DO NOTHING
      """
    )

    member_man3 = "ba_team_ws_ws_man3_1"

    assert {:ok, _} =
             TeamWorkspacePools.upsert_member_cap(%{
               repo: BillingCore.Repo,
               member_billing_account_id: member_man3,
               pool_billing_account_id: pool_man3_ba,
               org_id: org_man3,
               bft_user_id: "bft_man3_u1",
               comma_user_id: "usr_man3_1",
               workspace_id: "ws_man3_1",
               binding_id: "bind_man3_1",
               binding_version: 1,
               cap_credits: 1_000,
               actor_user_id: "admin_1",
               at: m1_start
             })

    assert {:ok, m1_ch} =
             BillingCore.RepoCharges.charge_meter_event(%{
               repo: BillingCore.Repo,
               billing_account_id: member_man3,
               source_key: "src_man3_m1",
               resource_kind: "llm",
               provider: "test_p",
               sku: "test_s",
               metered_at: DateTime.add(m1_start, 3600, :second),
               meter_components: [%{component: :input, meter_unit: :token, quantity: 500}]
             })

    assert m1_ch.member_used_after == 500

    # Advance clock to m2_start + 60s -> Month 2 paid (8B) and manual slices issue; member usage resets on Month 2 window!
    m2_plus = DateTime.add(m2_start, 60, :second)
    SystemsClock.advance(DateTime.diff(m2_plus, m1_start, :millisecond))

    assert {:ok, %{issued: issued_m2, failed: 0}} =
             TeamWorkspacePool.run_due_team_pool_allocations(%{at: m2_plus})

    assert issued_m2 >= 2

    [_, paid_m2_after, paid_m3_after] =
      list_allocations(org_man3) |> Enum.filter(&(&1.payment_key == "pi_man3_1"))

    assert paid_m2_after.status == "active"
    assert is_binary(paid_m2_after.grant_id)
    assert paid_m3_after.status == "planned"

    assert {:ok, m2_ch} =
             BillingCore.RepoCharges.charge_meter_event(%{
               repo: BillingCore.Repo,
               billing_account_id: member_man3,
               source_key: "src_man3_m2",
               resource_kind: "llm",
               provider: "test_p",
               sku: "test_s",
               metered_at: m2_plus,
               meter_components: [%{component: :input, meter_unit: :token, quantity: 500}]
             })

    assert m2_ch.pool_window_id != m1_ch.pool_window_id
    assert m2_ch.member_used_after == 500
  end

  test "consumed-aware dispute suspension and restoration conserve consumed + active_remaining <= window_target (10B and 3B real RepoCharges)" do
    now = SystemsClock.utc_now() |> DateTime.truncate(:second)
    q_start = DateTime.add(now, -5 * 86_400, :second)
    q_end = DateTime.shift(q_start, month: 3)

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO meter_pricing_catalog (
        id, resource_kind, provider, sku, component, meter_unit,
        usd_micros_per_unit, version, effective_at, inserted_at
      ) VALUES
        ('price_cons_llm', 'llm', 'cons_p', 'cons_s', 'input', 'token', 1000000, 1, '2025-01-01T00:00:00Z', now())
      ON CONFLICT DO NOTHING
      """
    )

    # Case 1: 150 seats (12B) + 100 seats (8B), real consumption = 10B (remaining = 2B).
    org_c1 = "org_cons_10b"
    pool_c1 = "ba_team_pool_" <> org_c1
    {sub_c1, _} = seed_teams_subscription!(org_c1, "ba_teams_" <> org_c1, q_start, q_end)

    assert {:ok, _} =
             PaidCycles.record_invoice(
               sub_c1,
               %{package_code: "teams_seat_qtr", version: "v1", grant_credits: 0},
               "in_c1_150",
               %{
                 provider: "stripe",
                 payment_intent_id: "pi_c1_150",
                 valid_from: q_start,
                 expires_at: q_end,
                 fully_refunded: false,
                 disputes: %{},
                 teams_seats: 150
               },
               now
             )

    assert {:ok, _} =
             PaidCycles.record_invoice(
               sub_c1,
               %{package_code: "teams_seat_qtr", version: "v1", grant_credits: 0},
               "in_c1_100",
               %{
                 provider: "stripe",
                 payment_intent_id: "pi_c1_100",
                 valid_from: q_start,
                 expires_at: q_end,
                 fully_refunded: false,
                 disputes: %{},
                 teams_seats: 100
               },
               now
             )

    m_c1 = "ba_team_ws_ws_cons_c1"

    assert {:ok, _} =
             TeamWorkspacePools.upsert_member_cap(%{
               repo: BillingCore.Repo,
               member_billing_account_id: m_c1,
               pool_billing_account_id: pool_c1,
               org_id: org_c1,
               bft_user_id: "bft_cons_c1",
               comma_user_id: "usr_cons_c1",
               workspace_id: "ws_cons_c1",
               binding_id: "bind_cons_c1",
               binding_version: 1,
               cap_credits: 20_000_000_000,
               actor_user_id: "admin_1",
               at: q_start
             })

    # Real RepoCharges debit of 10B (10_000 units * 1_000_000 micros/unit).
    assert {:ok, %{pool_debit: 10_000_000_000, balance_after: 2_000_000_000}} =
             BillingCore.RepoCharges.charge_meter_event(%{
               repo: BillingCore.Repo,
               billing_account_id: m_c1,
               source_key: "src_cons_10b",
               resource_kind: "llm",
               provider: "cons_p",
               sku: "cons_s",
               metered_at: now,
               meter_components: [%{component: :input, meter_unit: :token, quantity: 10_000}]
             })

    # 150-seat enters dispute -> 10B already consumed > 8B base target -> 0 top-up!
    assert {:ok, _} =
             PaymentRights.apply("pi_c1_150", "evt_c1_dp_open", fn ->
               {:ok, %{type: :dispute, id: "dp_c1", status: "under_review"}}
             end)

    assert [[0]] =
             Ecto.Adapters.SQL.query!(
               BillingCore.Repo,
               "SELECT balance_credits FROM credit_balances WHERE billing_account_id = $1",
               [pool_c1]
             ).rows

    # 150-seat wins dispute -> restored remaining == exact 2B (10B consumed + 2B remaining == 12B)!
    assert {:ok, _} =
             PaymentRights.apply("pi_c1_150", "evt_c1_dp_won", fn ->
               {:ok, %{type: :dispute, id: "dp_c1", status: "won"}}
             end)

    assert [[2_000_000_000]] =
             Ecto.Adapters.SQL.query!(
               BillingCore.Repo,
               "SELECT balance_credits FROM credit_balances WHERE billing_account_id = $1",
               [pool_c1]
             ).rows

    # Case 2: 150 seats (12B) + 100 seats (8B), real consumption = 3B (remaining = 9B).
    org_c2 = "org_cons_3b"
    pool_c2 = "ba_team_pool_" <> org_c2
    {sub_c2, _} = seed_teams_subscription!(org_c2, "ba_teams_" <> org_c2, q_start, q_end)

    assert {:ok, _} =
             PaidCycles.record_invoice(
               sub_c2,
               %{package_code: "teams_seat_qtr", version: "v1", grant_credits: 0},
               "in_c2_150",
               %{
                 provider: "stripe",
                 payment_intent_id: "pi_c2_150",
                 valid_from: q_start,
                 expires_at: q_end,
                 fully_refunded: false,
                 disputes: %{},
                 teams_seats: 150
               },
               now
             )

    assert {:ok, _} =
             PaidCycles.record_invoice(
               sub_c2,
               %{package_code: "teams_seat_qtr", version: "v1", grant_credits: 0},
               "in_c2_100",
               %{
                 provider: "stripe",
                 payment_intent_id: "pi_c2_100",
                 valid_from: q_start,
                 expires_at: q_end,
                 fully_refunded: false,
                 disputes: %{},
                 teams_seats: 100
               },
               now
             )

    m_c2 = "ba_team_ws_ws_cons_c2"

    assert {:ok, _} =
             TeamWorkspacePools.upsert_member_cap(%{
               repo: BillingCore.Repo,
               member_billing_account_id: m_c2,
               pool_billing_account_id: pool_c2,
               org_id: org_c2,
               bft_user_id: "bft_cons_c2",
               comma_user_id: "usr_cons_c2",
               workspace_id: "ws_cons_c2",
               binding_id: "bind_cons_c2",
               binding_version: 1,
               cap_credits: 20_000_000_000,
               actor_user_id: "admin_1",
               at: q_start
             })

    # Real RepoCharges debit of 3B.
    assert {:ok, %{pool_debit: 3_000_000_000, balance_after: 9_000_000_000}} =
             BillingCore.RepoCharges.charge_meter_event(%{
               repo: BillingCore.Repo,
               billing_account_id: m_c2,
               source_key: "src_cons_3b",
               resource_kind: "llm",
               provider: "cons_p",
               sku: "cons_s",
               metered_at: now,
               meter_components: [%{component: :input, meter_unit: :token, quantity: 3_000}]
             })

    # 150-seat enters dispute -> 100-seat tops up by 8B - 3B = 5B (consumed 3B + remaining 5B == 8B)!
    assert {:ok, _} =
             PaymentRights.apply("pi_c2_150", "evt_c2_dp_open", fn ->
               {:ok, %{type: :dispute, id: "dp_c2", status: "under_review"}}
             end)

    assert [[5_000_000_000]] =
             Ecto.Adapters.SQL.query!(
               BillingCore.Repo,
               "SELECT balance_credits FROM credit_balances WHERE billing_account_id = $1",
               [pool_c2]
             ).rows

    # 150-seat wins dispute -> trimmed from 9B to 4B -> total active remaining == 5B + 4B = 9B (3B + 9B == 12B)!
    assert {:ok, _} =
             PaymentRights.apply("pi_c2_150", "evt_c2_dp_won", fn ->
               {:ok, %{type: :dispute, id: "dp_c2", status: "won"}}
             end)

    assert [[9_000_000_000]] =
             Ecto.Adapters.SQL.query!(
               BillingCore.Repo,
               "SELECT balance_credits FROM credit_balances WHERE billing_account_id = $1",
               [pool_c2]
             ).rows

    # Case 3 (Astra P1-1): 150 seats (12B) arrives first -> real 10B consumed -> 150 opens dispute ->
    # 100-seat base arrives LATE -> MUST NOT grant 8B (balance stays 0); when 150 wins -> balance == 2B!
    org_c3 = "org_cons_late_base"
    pool_c3 = "ba_team_pool_" <> org_c3
    {sub_c3, _} = seed_teams_subscription!(org_c3, "ba_teams_" <> org_c3, q_start, q_end)

    assert {:ok, _} =
             PaidCycles.record_invoice(
               sub_c3,
               %{package_code: "teams_seat_qtr", version: "v1", grant_credits: 0},
               "in_c3_150",
               %{
                 provider: "stripe",
                 payment_intent_id: "pi_c3_150",
                 valid_from: q_start,
                 expires_at: q_end,
                 fully_refunded: false,
                 disputes: %{},
                 teams_seats: 150
               },
               now
             )

    m_c3 = "ba_team_ws_ws_cons_c3"

    assert {:ok, _} =
             TeamWorkspacePools.upsert_member_cap(%{
               repo: BillingCore.Repo,
               member_billing_account_id: m_c3,
               pool_billing_account_id: pool_c3,
               org_id: org_c3,
               bft_user_id: "bft_cons_c3",
               comma_user_id: "usr_cons_c3",
               workspace_id: "ws_cons_c3",
               binding_id: "bind_cons_c3",
               binding_version: 1,
               cap_credits: 20_000_000_000,
               actor_user_id: "admin_1",
               at: q_start
             })

    assert {:ok, %{pool_debit: 10_000_000_000, balance_after: 2_000_000_000}} =
             BillingCore.RepoCharges.charge_meter_event(%{
               repo: BillingCore.Repo,
               billing_account_id: m_c3,
               source_key: "src_cons_c3_10b",
               resource_kind: "llm",
               provider: "cons_p",
               sku: "cons_s",
               metered_at: now,
               meter_components: [%{component: :input, meter_unit: :token, quantity: 10_000}]
             })

    assert {:ok, _} =
             PaymentRights.apply("pi_c3_150", "evt_c3_dp_open", fn ->
               {:ok, %{type: :dispute, id: "dp_c3", status: "under_review"}}
             end)

    # 100-seat base arrives LATE while 150 is disputed -> 10B already consumed > 8B -> balance MUST stay 0!
    assert {:ok, _} =
             PaidCycles.record_invoice(
               sub_c3,
               %{package_code: "teams_seat_qtr", version: "v1", grant_credits: 0},
               "in_c3_100_late",
               %{
                 provider: "stripe",
                 payment_intent_id: "pi_c3_100_late",
                 valid_from: q_start,
                 expires_at: q_end,
                 fully_refunded: false,
                 disputes: %{},
                 teams_seats: 100
               },
               now
             )

    assert [[0]] =
             Ecto.Adapters.SQL.query!(
               BillingCore.Repo,
               "SELECT balance_credits FROM credit_balances WHERE billing_account_id = $1",
               [pool_c3]
             ).rows

    # 150-seat wins dispute -> restored remaining == exact 2B!
    assert {:ok, _} =
             PaymentRights.apply("pi_c3_150", "evt_c3_dp_won", fn ->
               {:ok, %{type: :dispute, id: "dp_c3", status: "won"}}
             end)

    assert [[2_000_000_000]] =
             Ecto.Adapters.SQL.query!(
               BillingCore.Repo,
               "SELECT balance_credits FROM credit_balances WHERE billing_account_id = $1",
               [pool_c3]
             ).rows
  end

  test "staggered manual window never activates future paid cycle early, multi-month manual grant is atomic on slice overlap, and sub-second manual window is rejected" do
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)

    # 1. Sub-second manual window rejected with :invalid_window.
    base_now = SystemsClock.utc_now() |> DateTime.truncate(:second)

    assert {:error, :invalid_window} =
             TeamWorkspacePool.grant_manual_pool(%{
               org_id: "org_subsec_1",
               credits: 1_000,
               valid_from: base_now,
               expires_at: DateTime.add(base_now, 500, :millisecond),
               manual_ref: "subsec_1"
             })

    # 2. Staggered manual window [base_now, base_now+1mo): at +5d record future paid cycle [+20d, +20d+3mo).
    # Until +19d only manual credits are active; at +20d scheduler materializes paid grant with valid_from = +20d!
    org_stag = "org_staggered_1"
    org_stag_ba = "ba_teams_" <> org_stag
    pool_stag_ba = "ba_team_pool_" <> org_stag
    m1_end = DateTime.shift(base_now, month: 1)

    assert {:ok, %{status: "active"}} =
             TeamWorkspacePool.grant_manual_pool(%{
               org_id: org_stag,
               credits: 500_000_000,
               valid_from: base_now,
               expires_at: m1_end,
               manual_ref: "man_stag_1",
               at: base_now
             })

    t_day5 = DateTime.add(base_now, 5 * 86_400, :second)
    SystemsClock.advance(DateTime.diff(t_day5, base_now, :millisecond))

    paid_start = DateTime.add(base_now, 20 * 86_400, :second)
    paid_end = DateTime.shift(paid_start, month: 3)
    {sub_stag, _} = seed_teams_subscription!(org_stag, org_stag_ba, paid_start, paid_end)

    assert {:ok, _} =
             PaidCycles.record_invoice(
               sub_stag,
               %{package_code: "teams_seat_qtr", version: "v1", grant_credits: 0},
               "in_stag_1",
               %{
                 provider: "stripe",
                 payment_intent_id: "pi_stag_1",
                 valid_from: paid_start,
                 expires_at: paid_end,
                 fully_refunded: false,
                 disputes: %{},
                 teams_seats: 100
               },
               t_day5
             )

    # At day 19 (1 day before paid_start):
    # (a) paid allocation MUST still be planned; only 500M manual balance is active!
    # (b) dispute open + won on pi_stag_1 on day 19 MUST still keep it `planned` (never release early!)
    # (c) real RepoCharges debit on day 19 MUST charge directly against the 500M manual grant (not pending!)
    t_day19 = DateTime.add(base_now, 19 * 86_400, :second)
    SystemsClock.advance(DateTime.diff(t_day19, t_day5, :millisecond))

    assert {:ok, %{issued: 0}} =
             TeamWorkspacePool.run_due_team_pool_allocations(%{at: t_day19})

    assert {:ok, _} =
             PaymentRights.apply("pi_stag_1", "evt_stag_dp_open", fn ->
               {:ok, %{type: :dispute, id: "dp_stag_1", status: "under_review"}}
             end)

    assert {:ok, _} =
             PaymentRights.apply("pi_stag_1", "evt_stag_dp_won", fn ->
               {:ok, %{type: :dispute, id: "dp_stag_1", status: "won"}}
             end)

    [paid_a1 | _] = list_allocations(org_stag) |> Enum.filter(&(&1.payment_key == "pi_stag_1"))
    assert paid_a1.status == "planned"
    assert is_nil(paid_a1.grant_id)

    assert [[500_000_000]] =
             Ecto.Adapters.SQL.query!(
               BillingCore.Repo,
               "SELECT balance_credits FROM credit_balances WHERE billing_account_id = $1",
               [pool_stag_ba]
             ).rows

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO meter_pricing_catalog (
        id, resource_kind, provider, sku, component, meter_unit,
        usd_micros_per_unit, version, effective_at, inserted_at
      ) VALUES
        ('price_stag_llm', 'llm', 'stag_p', 'stag_s', 'input', 'token', 1, 1, '2025-01-01T00:00:00Z', now())
      ON CONFLICT DO NOTHING
      """
    )

    m_stag = "ba_team_ws_ws_stag_1"

    assert {:ok, _} =
             TeamWorkspacePools.upsert_member_cap(%{
               repo: BillingCore.Repo,
               member_billing_account_id: m_stag,
               pool_billing_account_id: pool_stag_ba,
               org_id: org_stag,
               bft_user_id: "bft_stag_u1",
               comma_user_id: "usr_stag_1",
               workspace_id: "ws_stag_1",
               binding_id: "bind_stag_1",
               binding_version: 1,
               cap_credits: 10_000_000,
               actor_user_id: "admin_1",
               at: base_now
             })

    assert {:ok, %{status: "charged", pool_debit: 1_000, balance_after: 499_999_000}} =
             BillingCore.RepoCharges.charge_meter_event(%{
               repo: BillingCore.Repo,
               billing_account_id: m_stag,
               source_key: "src_stag_day19",
               resource_kind: "llm",
               provider: "stag_p",
               sku: "stag_s",
               metered_at: t_day19,
               meter_components: [%{component: :input, meter_unit: :token, quantity: 1_000}]
             })

    # At day 20 + 60s: scheduler materializes paid grant with valid_from == paid_start!
    t_day20 = DateTime.add(paid_start, 60, :second)
    SystemsClock.advance(DateTime.diff(t_day20, t_day19, :millisecond))

    assert {:ok, %{issued: 1, failed: 0}} =
             TeamWorkspacePool.run_due_team_pool_allocations(%{at: t_day20})

    [paid_a1_after | _] =
      list_allocations(org_stag) |> Enum.filter(&(&1.payment_key == "pi_stag_1"))

    assert paid_a1_after.status == "active"
    assert is_binary(paid_a1_after.grant_id)

    [[g_vf]] =
      Ecto.Adapters.SQL.query!(
        BillingCore.Repo,
        "SELECT valid_from FROM credit_grants WHERE id = $1",
        [paid_a1_after.grant_id]
      ).rows

    assert DateTime.compare(g_vf, paid_start) == :eq

    assert [[bal_day20]] =
             Ecto.Adapters.SQL.query!(
               BillingCore.Repo,
               "SELECT balance_credits FROM credit_balances WHERE billing_account_id = $1",
               [pool_stag_ba]
             ).rows

    assert bal_day20 == 499_999_000 + paid_a1_after.delta_credits

    # 3. Multi-month grant_manual_pool with Month-2 partial overlap leaves ZERO Month-1 residue
    # purely from precheck (no outer manual rollback needed)!
    org_atom = "org_manual_atomic_1"
    pool_atom = "ba_team_pool_" <> org_atom
    a_start = t_day20
    a_m2_conflict_start = DateTime.add(DateTime.shift(a_start, month: 1), 5 * 86_400, :second)
    a_m2_conflict_end = DateTime.add(a_m2_conflict_start, 20 * 86_400, :second)

    assert {:ok, _} =
             TeamWorkspacePool.grant_manual_pool(%{
               org_id: org_atom,
               credits: 100_000_000,
               valid_from: a_m2_conflict_start,
               expires_at: a_m2_conflict_end,
               manual_ref: "man_atom_existing",
               at: a_start
             })

    assert {:error, :overlapping_pool_window} =
             TeamWorkspacePool.grant_manual_pool(%{
               org_id: org_atom,
               credits: 300_000_000,
               valid_from: a_start,
               expires_at: DateTime.shift(a_start, month: 3),
               manual_ref: "man_atom_conflict",
               at: a_start
             })

    # Only the original window exists — ZERO Month-1 window/grant leaked from the failed multi-month call!
    assert [[1]] =
             Ecto.Adapters.SQL.query!(
               BillingCore.Repo,
               "SELECT COUNT(*) FROM team_workspace_pool_windows WHERE org_id = $1",
               [org_atom]
             ).rows

    atom_bal_rows =
      Ecto.Adapters.SQL.query!(
        BillingCore.Repo,
        "SELECT COALESCE(balance_credits, 0) FROM credit_balances WHERE billing_account_id = $1",
        [pool_atom]
      ).rows

    assert atom_bal_rows in [[], [[0]]]
  end

  test "mid-cycle seat-upgrade payment with future coverage_start (cycle starts day 0, payment starts day 20) obeys 3-way effective_start across RepoCharges, scheduler, and dispute restore" do
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)

    base_now = SystemsClock.utc_now() |> DateTime.truncate(:second)
    m1_end = DateTime.shift(base_now, month: 1)
    q_end = DateTime.shift(base_now, month: 3)

    org_id = "org_cov_split_1"
    org_ba = "ba_teams_" <> org_id
    pool_ba = "ba_team_pool_" <> org_id

    # Manual grant active on [base_now, base_now+1mo) for 500M.
    assert {:ok, %{status: "active"}} =
             TeamWorkspacePool.grant_manual_pool(%{
               org_id: org_id,
               credits: 500_000_000,
               valid_from: base_now,
               expires_at: m1_end,
               manual_ref: "man_cov_split_1",
               at: base_now
             })

    # Cycle itself starts on day 0 (base_now..q_end), while the seat-upgrade payment arrives on day 5
    # with coverage_start = day 20!
    {sub_id, _} = seed_teams_subscription!(org_id, org_ba, base_now, q_end)

    t_day5 = DateTime.add(base_now, 5 * 86_400, :second)
    SystemsClock.advance(DateTime.diff(t_day5, base_now, :millisecond))

    cov_start_day20 = DateTime.add(base_now, 20 * 86_400, :second)

    assert {:ok, _} =
             PaidCycles.record_invoice(
               sub_id,
               %{package_code: "teams_seat_qtr", version: "v1", grant_credits: 0},
               "in_cov_upg_day20",
               %{
                 provider: "stripe",
                 payment_intent_id: "pi_cov_upg_day20",
                 valid_from: cov_start_day20,
                 expires_at: q_end,
                 fully_refunded: false,
                 disputes: %{},
                 teams_seats: 50
               },
               t_day5
             )

    # Advance to Day 19 (1 day before payment coverage_start, even though cycle.period_start == day 0!).
    t_day19 = DateTime.add(base_now, 19 * 86_400, :second)
    SystemsClock.advance(DateTime.diff(t_day19, t_day5, :millisecond))

    # 1. Day 19: scheduler MUST issue 0 (payment coverage_start is still day 20!).
    assert {:ok, %{issued: 0}} =
             TeamWorkspacePool.run_due_team_pool_allocations(%{at: t_day19})

    # 2. Day 19: dispute open + won on pi_cov_upg_day20 MUST still keep it `planned`!
    assert {:ok, _} =
             PaymentRights.apply("pi_cov_upg_day20", "evt_cov_dp_open", fn ->
               {:ok, %{type: :dispute, id: "dp_cov_1", status: "under_review"}}
             end)

    assert {:ok, _} =
             PaymentRights.apply("pi_cov_upg_day20", "evt_cov_dp_won", fn ->
               {:ok, %{type: :dispute, id: "dp_cov_1", status: "won"}}
             end)

    [upg_a1 | _] =
      list_allocations(org_id) |> Enum.filter(&(&1.payment_key == "pi_cov_upg_day20"))

    assert upg_a1.status == "planned"
    assert is_nil(upg_a1.grant_id)

    # 3. Day 19: real RepoCharges debit MUST charge directly against the 500M manual balance (NOT pending!).
    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO meter_pricing_catalog (
        id, resource_kind, provider, sku, component, meter_unit,
        usd_micros_per_unit, version, effective_at, inserted_at
      ) VALUES
        ('price_cov_llm', 'llm', 'cov_p', 'cov_s', 'input', 'token', 1, 1, '2025-01-01T00:00:00Z', now())
      ON CONFLICT DO NOTHING
      """
    )

    m_cov = "ba_team_ws_ws_cov_split_1"

    assert {:ok, _} =
             TeamWorkspacePools.upsert_member_cap(%{
               repo: BillingCore.Repo,
               member_billing_account_id: m_cov,
               pool_billing_account_id: pool_ba,
               org_id: org_id,
               bft_user_id: "bft_cov_u1",
               comma_user_id: "usr_cov_1",
               workspace_id: "ws_cov_split_1",
               binding_id: "bind_cov_1",
               binding_version: 1,
               cap_credits: 10_000_000,
               actor_user_id: "admin_1",
               at: base_now
             })

    assert {:ok, %{status: "charged", pool_debit: 2_000, balance_after: 499_998_000}} =
             BillingCore.RepoCharges.charge_meter_event(%{
               repo: BillingCore.Repo,
               billing_account_id: m_cov,
               source_key: "src_cov_day19",
               resource_kind: "llm",
               provider: "cov_p",
               sku: "cov_s",
               metered_at: t_day19,
               meter_components: [%{component: :input, meter_unit: :token, quantity: 2_000}]
             })

    # 4. Day 20 + 60s: scheduler materializes grant with valid_from == cov_start_day20!
    t_day20 = DateTime.add(cov_start_day20, 60, :second)
    SystemsClock.advance(DateTime.diff(t_day20, t_day19, :millisecond))

    assert {:ok, %{issued: 1, failed: 0}} =
             TeamWorkspacePool.run_due_team_pool_allocations(%{at: t_day20})

    [upg_a1_after | _] =
      list_allocations(org_id) |> Enum.filter(&(&1.payment_key == "pi_cov_upg_day20"))

    assert upg_a1_after.status == "active"
    assert is_binary(upg_a1_after.grant_id)

    [[g_vf]] =
      Ecto.Adapters.SQL.query!(
        BillingCore.Repo,
        "SELECT valid_from FROM credit_grants WHERE id = $1",
        [upg_a1_after.grant_id]
      ).rows

    assert DateTime.compare(g_vf, cov_start_day20) == :eq
  end

  test "dual-dispute: 150-first + 100-second -> both disputed -> 100 wins first gets 8B -> 150 wins second caps at 12B" do
    now = SystemsClock.utc_now() |> DateTime.truncate(:second)
    q_start = DateTime.add(now, -5 * 86_400, :second)
    q_end = DateTime.shift(q_start, month: 3)

    org_dd = "org_dual_disp_1"
    pool_dd = "ba_team_pool_" <> org_dd
    {sub_dd, _} = seed_teams_subscription!(org_dd, "ba_teams_" <> org_dd, q_start, q_end)

    # 150 seats arrives first (12B), then 100 seats arrives second (delta 0).
    assert {:ok, _} =
             PaidCycles.record_invoice(
               sub_dd,
               %{package_code: "teams_seat_qtr", version: "v1", grant_credits: 0},
               "in_dd_150",
               %{
                 provider: "stripe",
                 payment_intent_id: "pi_dd_150",
                 valid_from: q_start,
                 expires_at: q_end,
                 fully_refunded: false,
                 disputes: %{},
                 teams_seats: 150
               },
               now
             )

    assert {:ok, _} =
             PaidCycles.record_invoice(
               sub_dd,
               %{package_code: "teams_seat_qtr", version: "v1", grant_credits: 0},
               "in_dd_100",
               %{
                 provider: "stripe",
                 payment_intent_id: "pi_dd_100",
                 valid_from: q_start,
                 expires_at: q_end,
                 fully_refunded: false,
                 disputes: %{},
                 teams_seats: 100
               },
               now
             )

    # Both payments enter dispute -> pool balance drops to 0.
    assert {:ok, _} =
             PaymentRights.apply("pi_dd_100", "evt_dd_100_open", fn ->
               {:ok, %{type: :dispute, id: "dp_dd_100", status: "under_review"}}
             end)

    assert {:ok, _} =
             PaymentRights.apply("pi_dd_150", "evt_dd_150_open", fn ->
               {:ok, %{type: :dispute, id: "dp_dd_150", status: "under_review"}}
             end)

    assert [[0]] =
             Ecto.Adapters.SQL.query!(
               BillingCore.Repo,
               "SELECT balance_credits FROM credit_balances WHERE billing_account_id = $1",
               [pool_dd]
             ).rows

    # 100-seat base wins FIRST -> MUST immediately top up and issue 8B grant (never stuck at 0)!
    assert {:ok, _} =
             PaymentRights.apply("pi_dd_100", "evt_dd_100_won", fn ->
               {:ok, %{type: :dispute, id: "dp_dd_100", status: "won"}}
             end)

    assert [[8_000_000_000]] =
             Ecto.Adapters.SQL.query!(
               BillingCore.Repo,
               "SELECT balance_credits FROM credit_balances WHERE billing_account_id = $1",
               [pool_dd]
             ).rows

    # 150-seat payment wins SECOND -> MUST restore capped to 12B total (8B + 4B, never 20B)!
    assert {:ok, _} =
             PaymentRights.apply("pi_dd_150", "evt_dd_150_won", fn ->
               {:ok, %{type: :dispute, id: "dp_dd_150", status: "won"}}
             end)

    assert [[12_000_000_000]] =
             Ecto.Adapters.SQL.query!(
               BillingCore.Repo,
               "SELECT balance_credits FROM credit_balances WHERE billing_account_id = $1",
               [pool_dd]
             ).rows

    assert [12_000_000_000, 12_000_000_000, 12_000_000_000] = window_totals(org_dd)
  end

  test "replaced cycle skipped by PaidCycles.issue/Subscriptions.run_due_cycles, stale planned pruned before new cycle, grant_manual_pool respects server clock, and limit=1 failure isolation" do
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)

    now = SystemsClock.utc_now() |> DateTime.truncate(:second)
    q_start = DateTime.add(now, -300, :second)
    q_end = DateTime.shift(q_start, month: 3)
    w1_end = DateTime.shift(q_start, month: 1)

    # 1. grant_manual_pool with future valid_from + future `at` MUST remain `planned` (server clock enforced).
    org_man_fut = "org_man_future_1"
    fut_start = DateTime.add(now, 10 * 86_400, :second)
    fut_end = DateTime.add(now, 40 * 86_400, :second)

    assert {:ok, %{status: "planned", grant_id: nil}} =
             TeamWorkspacePool.grant_manual_pool(%{
               org_id: org_man_fut,
               credits: 500_000_000,
               valid_from: fut_start,
               expires_at: fut_end,
               manual_ref: "man_fut_1",
               at: DateTime.add(fut_start, 3600, :second)
             })

    # 2. PaidCycles.issue/1 returns {:ok, {:skipped, :replaced}} and stale planned does not occupy new cycle's quota.
    org_rep2 = "org_rep_stale_1"
    org_rep2_ba = "ba_teams_" <> org_rep2
    {sub_r1, cyc_r1} = seed_teams_subscription!(org_rep2, org_rep2_ba, q_start, q_end)

    assert {:ok, _} =
             PaidCycles.record_invoice(
               sub_r1,
               %{package_code: "teams_seat_qtr", version: "v1", grant_credits: 0},
               "in_r1",
               %{
                 provider: "stripe",
                 payment_intent_id: "pi_r1",
                 valid_from: q_start,
                 expires_at: q_end,
                 fully_refunded: false,
                 disputes: %{},
                 teams_seats: 100
               },
               now
             )

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      "UPDATE billing_subscription_cycles SET status = 'replaced' WHERE id = $1",
      [cyc_r1]
    )

    assert {:ok, {:skipped, :replaced}} =
             PaidCycles.issue(%{
               id: cyc_r1,
               billing_account_id: org_rep2_ba,
               subscription_id: sub_r1.id,
               valid_from: q_start,
               expires_at: q_end
             })

    # New paid cycle on the same windows MUST prune replaced cycle's stale Month-2/3 planned rows and receive full 8B each!
    {sub_r2, _} =
      seed_teams_subscription!(org_rep2, org_rep2_ba, q_start, q_end, "stripe_subscription", "2")

    assert {:ok, _} =
             PaidCycles.record_invoice(
               sub_r2,
               %{package_code: "teams_seat_qtr", version: "v1", grant_credits: 0},
               "in_r2",
               %{
                 provider: "stripe",
                 payment_intent_id: "pi_r2",
                 valid_from: q_start,
                 expires_at: q_end,
                 fully_refunded: false,
                 disputes: %{},
                 teams_seats: 100
               },
               now
             )

    r2_allocs = list_allocations(org_rep2) |> Enum.filter(&(&1.payment_key == "pi_r2"))
    assert [_, %{delta_credits: 8_000_000_000}, %{delta_credits: 8_000_000_000}] = r2_allocs

    # 3. Real failure isolation with limit: 1: failing Org A moves behind healthy Org B instead of HOL-blocking!
    org_fail = "org_hol_fail_1"
    org_good = "org_hol_good_1"
    {sub_f, _} = seed_teams_subscription!(org_fail, "ba_teams_" <> org_fail, q_start, q_end)
    {sub_g, _} = seed_teams_subscription!(org_good, "ba_teams_" <> org_good, q_start, q_end)

    assert {:ok, _} =
             PaidCycles.record_invoice(
               sub_f,
               %{package_code: "teams_seat_qtr", version: "v1", grant_credits: 0},
               "in_hol_f",
               %{
                 provider: "stripe",
                 payment_intent_id: "pi_hol_f",
                 valid_from: q_start,
                 expires_at: q_end,
                 fully_refunded: false,
                 disputes: %{},
                 teams_seats: 10
               },
               now
             )

    assert {:ok, _} =
             PaidCycles.record_invoice(
               sub_g,
               %{package_code: "teams_seat_qtr", version: "v1", grant_credits: 0},
               "in_hol_g",
               %{
                 provider: "stripe",
                 payment_intent_id: "pi_hol_g",
                 valid_from: q_start,
                 expires_at: q_end,
                 fully_refunded: false,
                 disputes: %{},
                 teams_seats: 10
               },
               now
             )

    # Force Org Fail's Month 2 allocation to sort first and fail on credit_grants insert via a sandbox-scoped trigger.
    [_, fail_a2, _] = list_allocations(org_fail)
    [_, good_a2, _] = list_allocations(org_good)

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      "UPDATE team_workspace_pool_allocations SET updated_at = $2 WHERE id = $1",
      [fail_a2.id, DateTime.add(now, -7200, :second)]
    )

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      "UPDATE team_workspace_pool_allocations SET updated_at = $2 WHERE id = $1",
      [good_a2.id, DateTime.add(now, -3600, :second)]
    )

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      CREATE OR REPLACE FUNCTION pg_temp.fail_org_hol_grant() RETURNS trigger AS $$
      BEGIN
        IF NEW.billing_account_id = 'ba_team_pool_org_hol_fail_1' THEN
          RAISE EXCEPTION 'simulated_org_hol_failure';
        END IF;
        RETURN NEW;
      END;
      $$ LANGUAGE plpgsql;
      """
    )

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      "CREATE TRIGGER trg_fail_org_hol BEFORE INSERT ON credit_grants FOR EACH ROW EXECUTE FUNCTION pg_temp.fail_org_hol_grant();"
    )

    t_m2 = DateTime.add(w1_end, 60, :second)
    SystemsClock.advance(DateTime.diff(t_m2, now, :millisecond))

    # First limit: 1 sweep hits failing Org A -> failed: 1, bumps Org A behind Org B!
    # The failure raises a stuck-allocation warning.
    {result, log} =
      ExUnit.CaptureLog.with_log(fn ->
        TeamWorkspacePool.run_due_team_pool_allocations(%{at: t_m2, limit: 1})
      end)

    assert {:ok, %{failed: 1, issued: 0}} = result
    assert log =~ "planned allocation stuck"
    assert log =~ "failed=1"
    assert [_, due_str] = Regex.run(~r/due_planned=(\d+)/, log)
    due = String.to_integer(due_str)
    assert due >= 2

    # Second limit: 1 sweep MUST pick healthy Org B and issue its Month-2 grant!
    # Org A stays due; past the stale threshold the warning names it.
    {result, log} =
      ExUnit.CaptureLog.with_log(fn ->
        TeamWorkspacePool.run_due_team_pool_allocations(%{
          at: t_m2,
          limit: 1,
          stale_after_seconds: 0
        })
      end)

    assert {:ok, %{failed: 0, issued: 1}} = result
    assert log =~ "planned allocation stuck org_id="
    assert log =~ "window_id="
    assert log =~ "due_planned=#{due - 1} failed=0"

    [_, good_a2_after, _] = list_allocations(org_good)
    assert good_a2_after.status == "active"
    assert is_binary(good_a2_after.grant_id)
  end

  test "backfill_active_orgs, grant_manual_pool overlap rejection, and redeem/manual grant guards" do
    # 1. Backfill an existing paid org whose cycle was recorded before pool rollout.
    org_bf = "org_backfill_1"
    org_bf_ba = "ba_teams_" <> org_bf
    now = SystemsClock.utc_now() |> DateTime.truncate(:second)
    q_start = DateTime.add(now, -10 * 86_400, :second)
    q_end = DateTime.shift(q_start, month: 3)

    {_sub, cycle_id} = seed_teams_subscription!(org_bf, org_bf_ba, q_start, q_end)

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      UPDATE billing_subscription_cycles
      SET status = 'issued',
          source_metadata = $2
      WHERE id = $1
      """,
      [
        cycle_id,
        %{
          "payment_sources" => %{
            "in_bf_1" => %{
              "state" => "paid",
              "teams_seats" => 50,
              "credits" => 0,
              "payment_intent_id" => "pi_bf_1",
              "coverage_start" => DateTime.to_iso8601(q_start),
              "coverage_end" => DateTime.to_iso8601(q_end)
            }
          }
        }
      ]
    )

    assert {:ok, %{orgs_processed: 1, cycles_processed: 1}} =
             TeamWorkspacePool.backfill_active_orgs(%{org_id: org_bf, at: now})

    assert [
             %{status: "active", delta_credits: 4_000_000_000},
             %{status: "planned"},
             %{status: "planned"}
           ] =
             list_allocations(org_bf)

    # Idempotent second run.
    assert {:ok, %{orgs_processed: 1, cycles_processed: 1}} =
             TeamWorkspacePool.backfill_active_orgs(%{org_id: org_bf, at: now})

    assert length(list_allocations(org_bf)) == 3

    # 2. Unmanaged org has no pool by default; explicit grant_manual_pool works and rejects overlap.
    org_unmanaged = "org_unmanaged_1"

    assert {:ok, %{pool: %{exists: false, remaining_credits: 0}}} =
             TeamWorkspacePools.get_org_usage_snapshot(org_unmanaged, now, repo: BillingCore.Repo)

    assert {:ok, manual_res} =
             TeamWorkspacePool.grant_manual_pool(%{
               org_id: org_unmanaged,
               credits: 500_000_000,
               valid_from: q_start,
               expires_at: DateTime.shift(q_start, month: 1),
               manual_ref: "manual_ref_1",
               at: now
             })

    assert manual_res.status == "active"
    assert is_binary(manual_res.grant_id)

    # Overlapping window is rejected.
    assert {:error, :overlapping_pool_window} =
             TeamWorkspacePool.grant_manual_pool(%{
               org_id: org_unmanaged,
               credits: 100_000_000,
               valid_from: DateTime.add(q_start, 15 * 86_400, :second),
               expires_at: DateTime.add(q_start, 45 * 86_400, :second),
               manual_ref: "manual_ref_overlap",
               at: now
             })

    # 3. RedeemCodeCommands and ManualGrantCommands / ManualGrants reject ba_team_ws_* and ba_team_pool_*.
    for forbidden_ba <- ["ba_team_ws_wsp1", "ba_team_pool_org1"] do
      assert {:error, :team_workspace_billing_forbidden} =
               RedeemCodeCommands.prepare_human_apply(
                 %{
                   "id" => "code_1",
                   "billing_account_id" => forbidden_ba,
                   "product_owner_type" => "workspace",
                   "product_owner_id" => "wsp1",
                   "confirmation" => "apply-redeem-code:#{forbidden_ba}",
                   "idempotency_key" => "idem_1",
                   "reason" => "test"
                 },
                 %{"id" => "admin_1"},
                 %{idempotency_key: "idem_1", reason: "test"}
               )

      assert {:error, :team_workspace_billing_forbidden} =
               RedeemCodeCommands.legacy_apply(%{
                 id: "code_1",
                 billing_account_id: forbidden_ba,
                 surface: "comma",
                 product_owner_type: "workspace",
                 product_owner_id: "wsp1",
                 operator: %{id: "op_1"}
               })

      assert {:error, :team_workspace_billing_forbidden} =
               ManualGrantCommands.prepare_human_issue(
                 %{
                   "package_code" => "pkg_1",
                   "package_version" => "v1",
                   "expires_at" => "2026-12-01T00:00:00Z",
                   "confirmation" => "c",
                   "idempotency_key" => "idem_2",
                   "reason" => "test"
                 },
                 %{"id" => "admin_1"},
                 %{idempotency_key: "idem_2", reason: "test"},
                 %{workspace_id: "wsp1", billing_account_id: forbidden_ba}
               )

      assert {:error, :team_workspace_billing_forbidden} =
               BillingCommerce.RedeemCodes.apply_code(%RedeemCodeCommands.Apply{
                 selector: {:id, "code_1"},
                 billing_account_id: forbidden_ba,
                 surface: "comma",
                 product_owner_type: "workspace",
                 product_owner_id: "wsp1",
                 idempotency_key: "idem_direct_1",
                 operator_json: ~s({"id":"op_1"}),
                 at: :now,
                 metadata_json: "{}"
               })

      assert {:error, :team_workspace_billing_forbidden} =
               ManualGrants.issue_manual_grant(%{
                 billing_account_id: forbidden_ba,
                 source_type: "manual_contract",
                 idempotency_key: "idem_3",
                 surface: "comma",
                 product_owner_type: "workspace",
                 product_owner_id: "wsp1"
               })
    end
  end

  test "monthly manual grants: legacy bridge-ba alignment, exact calendar months, due issuance, replay, funding guards, void, and window list" do
    SystemsClock.manual(epoch: ~U[2027-01-15 10:00:00Z])
    on_exit(&SystemsClock.reset/0)
    repo = BillingCore.Repo
    sql = Ecto.Adapters.SQL

    # A legacy org owns `bridge-ba-*`, and an older issuer recorded its pool on
    # the derived `ba_teams_<org>` placeholder.
    org_id = "org_monthly_legacy"
    legacy_ba = "bridge-ba-monthly-legacy"
    pool_id = TeamWorkspacePools.pool_billing_account_id(org_id)

    assert :ok =
             Accounts.ensure_account(%{
               repo: repo,
               billing_account_id: legacy_ba,
               surface: "bridge",
               product_owner_type: "organization",
               product_owner_id: org_id
             })

    {:ok, _} = TeamWorkspacePools.ensure_pool(org_id, legacy_ba, repo: repo)

    sql.query!(
      repo,
      "UPDATE team_workspace_pools SET org_billing_account_id = $2 WHERE org_id = $1",
      [org_id, TeamWorkspacePools.org_billing_account_id(org_id)]
    )

    assert :not_shared = TeamWorkspacePools.find_shared_org_pool(repo, sql, legacy_ba)

    attrs = %{
      org_id: org_id,
      seats: 100,
      start_month: "2027-01",
      months: 12,
      manual_ref_prefix: "comma_admin:cmd_1"
    }

    assert {:ok, granted} = TeamWorkspacePool.grant_monthly_manual_pool(attrs)
    assert %{idempotent: false, org_billing_account_id: ^legacy_ba} = granted
    assert granted.credits_per_month == 8_000_000_000

    assert {:ok, %{org_id: ^org_id, pool_billing_account_id: ^pool_id}} =
             TeamWorkspacePools.find_shared_org_pool(repo, sql, legacy_ba)

    # Every calendar month gets the full amount, 28-day February included.
    assert Enum.map(granted.allocations, &{&1.month, &1.credits, &1.status}) ==
             [{"2027-01", 8_000_000_000, "active"}] ++
               for(
                 m <- 2..12,
                 do: {"2027-#{String.pad_leading("#{m}", 2, "0")}", 8_000_000_000, "planned"}
               )

    [jan, feb | _] = granted.allocations
    assert jan.period_start == ~U[2027-01-01 00:00:00Z]
    assert feb.period_start == ~U[2027-02-01 00:00:00Z]
    assert feb.period_end == ~U[2027-03-01 00:00:00Z]
    assert List.last(granted.allocations).period_end == ~U[2028-01-01 00:00:00Z]
    assert is_binary(jan.grant_id)
    assert Enum.all?(tl(granted.allocations), &is_nil(&1.grant_id))

    assert TeamWorkspacePools.pool_balance_at(repo, sql, pool_id, SystemsClock.utc_now()) ==
             8_000_000_000

    # Replays: same arguments return the original; other seats conflict.
    assert {:ok, %{idempotent: true, allocations: replayed}} =
             TeamWorkspacePool.grant_monthly_manual_pool(attrs)

    assert Enum.map(replayed, & &1.allocation_id) ==
             Enum.map(granted.allocations, & &1.allocation_id)

    snapshot = fn ->
      sql.query!(
        repo,
        """
        SELECT (SELECT COUNT(*) FROM team_workspace_pool_windows WHERE org_id = $1),
               (SELECT COUNT(*) FROM team_workspace_pool_allocations WHERE org_id = $1),
               (SELECT COUNT(*) FROM credit_grants WHERE billing_account_id = $2)
        """,
        [org_id, pool_id]
      ).rows
    end

    before = snapshot.()

    assert {:error, :idempotency_conflict} =
             TeamWorkspacePool.grant_monthly_manual_pool(%{attrs | seats: 101})

    assert {:error, :idempotency_conflict} =
             TeamWorkspacePool.grant_monthly_manual_pool(%{attrs | months: 11})

    # Another prefix for a funded month, or a month in the past, changes nothing.
    assert {:error, :month_already_funded} =
             TeamWorkspacePool.grant_monthly_manual_pool(%{
               attrs
               | manual_ref_prefix: "comma_admin:cmd_2",
                 start_month: "2027-12",
                 months: 2
             })

    assert {:error, :start_month_in_past} =
             TeamWorkspacePool.grant_monthly_manual_pool(%{
               attrs
               | manual_ref_prefix: "comma_admin:cmd_3",
                 start_month: "2026-12",
                 months: 1
             })

    assert snapshot.() == before

    # February is issued exactly when it is due.
    assert {:ok, %{issued: 0}} = TeamWorkspacePool.run_due_team_pool_allocations(%{})

    SystemsClock.advance(
      DateTime.diff(~U[2027-02-01 00:00:00Z], SystemsClock.utc_now(), :millisecond)
    )

    assert {:ok, %{issued: 1, failed: 0}} = TeamWorkspacePool.run_due_team_pool_allocations(%{})

    assert %{rows: [[8_000_000_000, valid_from, expires_at]]} =
             sql.query!(
               repo,
               """
               SELECT g.original_credits, g.valid_from, g.expires_at
               FROM team_workspace_pool_allocations a JOIN credit_grants g ON g.id = a.grant_id
               WHERE a.id = $1
               """,
               [feb.allocation_id]
             )

    assert DateTime.compare(valid_from, ~U[2027-02-01 00:00:00Z]) == :eq
    assert DateTime.compare(expires_at, ~U[2027-03-01 00:00:00Z]) == :eq

    # Voiding keeps the issued months and is replayable.
    void = %{org_id: org_id, manual_ref_prefix: "comma_admin:cmd_1"}
    assert {:ok, voided} = TeamWorkspacePool.void_planned_manual_allocations(void)
    assert voided.newly_voided == 10
    assert Enum.map(voided.preserved_active, & &1.month) == ["2027-01", "2027-02"]

    assert Enum.map(voided.voided, & &1.month) ==
             for(m <- 3..12, do: "2027-#{String.pad_leading("#{m}", 2, "0")}")

    assert {:ok, %{newly_voided: 0} = replay} =
             TeamWorkspacePool.void_planned_manual_allocations(void)

    assert {replay.voided, replay.preserved_active} == {voided.voided, voided.preserved_active}

    assert {:ok, %{unknown_allocation_ids: ["tpa_other"], voided: [], preserved_active: [_]}} =
             TeamWorkspacePool.void_planned_manual_allocations(%{
               org_id: org_id,
               allocation_ids: [jan.allocation_id, "tpa_other"]
             })

    # January expired at the month boundary; February stays whole.
    assert TeamWorkspacePools.pool_balance_at(repo, sql, pool_id, SystemsClock.utc_now()) ==
             8_000_000_000

    # A voided month can be funded again under a new prefix.
    assert {:ok, %{allocations: [%{month: "2027-03", status: "planned"}]}} =
             TeamWorkspacePool.grant_monthly_manual_pool(%{
               attrs
               | manual_ref_prefix: "comma_admin:cmd_4",
                 start_month: "2027-03",
                 months: 1
             })

    assert {:ok, %{org_billing_account_id: ^legacy_ba, windows: windows}} =
             TeamWorkspacePools.list_org_pool_windows(org_id, repo: repo)

    assert length(windows) == 12
    assert windows == Enum.sort_by(windows, &DateTime.to_unix(&1.period_start))

    assert [
             %{payment_key: "comma_admin:cmd_1:2027-03", status: "revoked", grant_id: nil},
             %{payment_key: "comma_admin:cmd_4:2027-03", status: "planned", target_seats: 100}
           ] = Enum.at(windows, 2).allocations

    assert [
             %{
               payment_key: "comma_admin:cmd_1:2027-01",
               target_seats: 100,
               metadata: %{"pool_provider" => "manual"},
               delta_credits: 8_000_000_000
             }
           ] = hd(windows).allocations
  end

  test "monthly manual grants reject orgs with paid Teams seats and a foreign org account; manual_ref replays must match" do
    SystemsClock.manual(epoch: ~U[2027-01-15 10:00:00Z])
    on_exit(&SystemsClock.reset/0)
    now = SystemsClock.utc_now()

    org_id = "org_monthly_paid"
    org_ba = "ba_teams_" <> org_id
    {sub, _} = seed_teams_subscription!(org_id, org_ba, now, DateTime.shift(now, month: 3))

    assert {:ok, _} =
             PaidCycles.record_invoice(
               sub,
               %{package_code: "teams_seat_qtr", version: "v1", grant_credits: 0},
               "in_monthly_paid",
               %{
                 provider: "stripe",
                 payment_intent_id: "pi_monthly_paid",
                 valid_from: now,
                 expires_at: DateTime.shift(now, month: 3),
                 fully_refunded: false,
                 disputes: %{},
                 teams_seats: 5
               },
               now
             )

    attrs = %{org_id: org_id, seats: 5, start_month: "2027-02", months: 1, manual_ref_prefix: "p"}

    assert {:error, :org_has_paid_coverage} = TeamWorkspacePool.grant_monthly_manual_pool(attrs)

    assert {:error, :org_billing_account_mismatch} =
             TeamWorkspacePool.grant_monthly_manual_pool(
               Map.merge(attrs, %{org_id: "org_other", org_billing_account_id: org_ba})
             )

    manual = %{
      org_id: "org_manual_replay",
      credits: 1_000,
      valid_from: ~U[2027-02-01 00:00:00Z],
      expires_at: ~U[2027-03-01 00:00:00Z],
      manual_ref: "manual_replay"
    }

    assert {:ok, %{idempotent: false, allocation_id: alloc_id}} =
             TeamWorkspacePool.grant_manual_pool(manual)

    assert {:ok, %{idempotent: true, allocation_id: ^alloc_id}} =
             TeamWorkspacePool.grant_manual_pool(manual)

    assert {:error, :idempotency_conflict} =
             TeamWorkspacePool.grant_manual_pool(%{manual | credits: 2_000})
  end

  test "monthly and single manual grants never stack on one month, prefix voids touch only monthly grants, and due months stay" do
    SystemsClock.manual(epoch: ~U[2027-01-15 10:00:00Z])
    on_exit(&SystemsClock.reset/0)
    repo = BillingCore.Repo
    march = %{valid_from: ~U[2027-03-01 00:00:00Z], expires_at: ~U[2027-04-01 00:00:00Z]}
    monthly = %{seats: 1, start_month: "2027-02", months: 3, manual_ref_prefix: "contract"}

    # Single grant first, then monthly; and monthly first, then single.
    single_first = "org_stack_single_first"

    assert {:ok, _} =
             TeamWorkspacePool.grant_manual_pool(
               Map.merge(march, %{org_id: single_first, credits: 1_000, manual_ref: "deal"})
             )

    assert {:error, :month_already_funded} =
             TeamWorkspacePool.grant_monthly_manual_pool(Map.put(monthly, :org_id, single_first))

    monthly_first = "org_stack_monthly_first"

    assert {:ok, _} =
             TeamWorkspacePool.grant_monthly_manual_pool(Map.put(monthly, :org_id, monthly_first))

    assert {:error, :month_already_funded} =
             TeamWorkspacePool.grant_manual_pool(
               Map.merge(march, %{org_id: monthly_first, credits: 1_000, manual_ref: "deal"})
             )

    assert window_totals(single_first) == [1_000]
    assert window_totals(monthly_first) == [80_000_000, 80_000_000, 80_000_000]

    # Single grants whose keys look like the monthly keys of prefix "contract".
    for {ref, from} <- [
          {"contract:renewal", ~U[2028-01-01 00:00:00Z]},
          {"contract:2028-02", ~U[2028-02-01 00:00:00Z]}
        ] do
      assert {:ok, %{status: "planned"}} =
               TeamWorkspacePool.grant_manual_pool(%{
                 org_id: monthly_first,
                 credits: 500,
                 valid_from: from,
                 expires_at: DateTime.shift(from, month: 1),
                 manual_ref: ref
               })
    end

    # February is due but not yet swept at its first second: it stays.
    SystemsClock.advance(
      DateTime.diff(~U[2027-02-01 00:00:00Z], SystemsClock.utc_now(), :millisecond)
    )

    assert {:ok, voided} =
             TeamWorkspacePool.void_planned_manual_allocations(%{
               org_id: monthly_first,
               manual_ref_prefix: "contract"
             })

    assert Enum.map(voided.voided, & &1.month) == ["2027-03", "2027-04"]
    assert [%{month: "2027-02", status: "planned"}] = voided.preserved_active

    assert [
             %{payment_key: "contract:2027-02", status: "planned"},
             %{payment_key: "contract:2027-03", status: "revoked"},
             %{payment_key: "contract:2027-04", status: "revoked"},
             %{payment_key: "contract:renewal", status: "planned"},
             %{payment_key: "contract:2028-02", status: "planned"}
           ] = list_allocations(monthly_first)

    assert {:ok, %{issued: 1}} = TeamWorkspacePool.run_due_team_pool_allocations(%{})

    # A due slice with nothing to issue is settled, not left `planned`.
    assert {:ok, %{allocations: [%{status: "active", grant_id: nil, credits: 0}, _]}} =
             TeamWorkspacePool.grant_manual_pool(%{
               org_id: "org_zero_slice",
               credits: 1,
               valid_from: ~U[2027-01-01 00:00:00Z],
               expires_at: ~U[2027-03-01 00:00:00Z],
               manual_ref: "tiny"
             })
  end

  test "monthly grants create an unknown legacy org account, heal placeholder pools, and refuse bad inputs" do
    SystemsClock.manual(epoch: ~U[2027-01-15 10:00:00Z])
    on_exit(&SystemsClock.reset/0)
    repo = BillingCore.Repo
    sql = Ecto.Adapters.SQL
    attrs = %{seats: 2, start_month: "2027-01", months: 1, manual_ref_prefix: "fresh"}

    # Billing does not know the legacy account yet.
    fresh = "org_fresh_legacy"

    assert {:ok, %{org_billing_account_id: "bridge-ba-fresh", allocations: [%{status: "active"}]}} =
             TeamWorkspacePool.grant_monthly_manual_pool(
               Map.merge(attrs, %{org_id: fresh, org_billing_account_id: "bridge-ba-fresh"})
             )

    assert {:ok, %{org_id: ^fresh}} =
             TeamWorkspacePools.find_shared_org_pool(repo, sql, "bridge-ba-fresh")

    assert {:error, :org_billing_account_mismatch} =
             TeamWorkspacePool.grant_monthly_manual_pool(
               Map.merge(attrs, %{org_id: "org_thief", org_billing_account_id: "bridge-ba-fresh"})
             )

    # A pool that an older issuer recorded on the placeholder heals on the
    # next member binding.
    healed = "org_heal_placeholder"
    placeholder = TeamWorkspacePools.org_billing_account_id(healed)
    {:ok, _} = TeamWorkspacePools.ensure_pool(healed, placeholder, repo: repo)

    assert :ok =
             Accounts.ensure_account(%{
               repo: repo,
               billing_account_id: "bridge-ba-heal",
               surface: "bridge",
               product_owner_type: "organization",
               product_owner_id: healed
             })

    assert TeamWorkspacePools.pool_org_billing_account_id(repo, healed) == placeholder

    assert {:ok, _} =
             TeamWorkspacePools.upsert_member_cap(%{
               repo: repo,
               member_billing_account_id: "ba_team_ws_wsp_heal",
               pool_billing_account_id: TeamWorkspacePools.pool_billing_account_id(healed),
               org_id: healed,
               bft_user_id: "bft_heal",
               comma_user_id: "usr_heal",
               workspace_id: "wsp_heal",
               binding_id: "bnd_heal",
               binding_version: 1
             })

    assert TeamWorkspacePools.pool_org_billing_account_id(repo, healed) == "bridge-ba-heal"

    # Managed org with a Stripe subscription but no paid cycle yet.
    stripe_org = "org_stripe_unpaid"

    seed_teams_subscription!(
      stripe_org,
      "ba_teams_" <> stripe_org,
      ~U[2027-01-01 00:00:00Z],
      ~U[2027-04-01 00:00:00Z]
    )

    assert {:error, :org_has_paid_coverage} =
             TeamWorkspacePool.grant_monthly_manual_pool(Map.put(attrs, :org_id, stripe_org))

    assert {:error, :start_month_too_far} =
             TeamWorkspacePool.grant_monthly_manual_pool(
               Map.merge(attrs, %{org_id: "org_far", start_month: "2029-02"})
             )

    assert {:ok, _} =
             TeamWorkspacePool.grant_monthly_manual_pool(
               Map.merge(attrs, %{org_id: "org_far", start_month: "2029-01"})
             )

    sql.query!(repo, "UPDATE team_workspace_pools SET credits_per_seat = 0 WHERE org_id = $1", [
      "org_far"
    ])

    assert {:error, :invalid_credits_per_seat} =
             TeamWorkspacePool.grant_monthly_manual_pool(
               Map.merge(attrs, %{org_id: "org_far", manual_ref_prefix: "zero"})
             )
  end

  test "a legacy bridge-ba org's paid Teams cycle funds its pool and a full refund revokes it" do
    SystemsClock.manual(epoch: ~U[2027-01-15 10:00:00Z])
    on_exit(&SystemsClock.reset/0)
    now = SystemsClock.utc_now()
    org_id = "org_legacy_paid"
    legacy_ba = "bridge-ba-legacy-paid"
    pool_ba = TeamWorkspacePools.pool_billing_account_id(org_id)
    q_end = DateTime.shift(now, month: 3)
    {sub, _} = seed_teams_subscription!(org_id, legacy_ba, now, q_end)

    assert {:ok, _} =
             PaidCycles.record_invoice(
               sub,
               %{package_code: "teams_seat_qtr", version: "v1", grant_credits: 0},
               "in_legacy_paid",
               %{
                 provider: "stripe",
                 payment_intent_id: "pi_legacy_paid",
                 valid_from: now,
                 expires_at: q_end,
                 fully_refunded: false,
                 disputes: %{},
                 teams_seats: 3
               },
               now
             )

    assert TeamWorkspacePools.pool_org_billing_account_id(BillingCore.Repo, org_id) == legacy_ba
    assert window_totals(org_id) == [240_000_000, 240_000_000, 240_000_000]

    assert TeamWorkspacePools.pool_balance_at(BillingCore.Repo, Ecto.Adapters.SQL, pool_ba, now) ==
             240_000_000

    assert {:ok, _} =
             PaymentRights.apply("pi_legacy_paid", "evt_legacy_refund", fn ->
               {:ok, %{type: :refund, full: true, amount: 24_000}}
             end)

    assert window_totals(org_id) == [0, 0, 0]

    assert TeamWorkspacePools.pool_balance_at(BillingCore.Repo, Ecto.Adapters.SQL, pool_ba, now) ==
             0
  end

  test "an explicit placeholder org account takes no owner slot, and monthly replay keeps its stored credits" do
    SystemsClock.manual(epoch: ~U[2027-01-15 10:00:00Z])
    on_exit(&SystemsClock.reset/0)
    repo = BillingCore.Repo
    sql = Ecto.Adapters.SQL
    org_id = "org_placeholder_first"
    placeholder = TeamWorkspacePools.org_billing_account_id(org_id)
    legacy_ba = "bridge-ba-" <> org_id

    first = %{
      org_id: org_id,
      org_billing_account_id: placeholder,
      credits: 1_000,
      valid_from: ~U[2027-01-01 00:00:00Z],
      expires_at: ~U[2027-02-01 00:00:00Z],
      manual_ref: "first"
    }

    assert {:ok, %{org_billing_account_id: ^placeholder, allocation_id: first_alloc}} =
             TeamWorkspacePool.grant_manual_pool(first)

    assert TeamWorkspacePools.owned_org_billing_account_ids(repo, org_id) == []

    assert {:ok, %{org_billing_account_id: ^legacy_ba}} =
             TeamWorkspacePool.grant_monthly_manual_pool(%{
               org_id: org_id,
               org_billing_account_id: legacy_ba,
               seats: 1,
               start_month: "2027-02",
               months: 1,
               manual_ref_prefix: "monthly"
             })

    assert TeamWorkspacePools.owned_org_billing_account_ids(repo, org_id) == [legacy_ba]
    assert TeamWorkspacePools.pool_org_billing_account_id(repo, org_id) == legacy_ba

    # A later `credits_per_seat` change does not alter what a replay matches.
    sql.query!(
      repo,
      "UPDATE team_workspace_pools SET credits_per_seat = 40000000 WHERE org_id = $1",
      [org_id]
    )

    replay = %{
      org_id: org_id,
      seats: 1,
      start_month: "2027-02",
      months: 1,
      manual_ref_prefix: "monthly"
    }

    assert {:ok, %{idempotent: true, credits_per_month: 80_000_000}} =
             TeamWorkspacePool.grant_monthly_manual_pool(replay)

    assert {:error, :idempotency_conflict} =
             TeamWorkspacePool.grant_monthly_manual_pool(%{replay | seats: 2})

    # The first grant, replayed with its explicit placeholder after alignment.
    assert {:ok, %{idempotent: true, allocation_id: ^first_alloc}} =
             TeamWorkspacePool.grant_manual_pool(first)

    # A rate of 0 refuses new monthly grants but not a replay.
    sql.query!(repo, "UPDATE team_workspace_pools SET credits_per_seat = 0 WHERE org_id = $1", [
      org_id
    ])

    assert {:ok, %{idempotent: true, credits_per_month: 80_000_000}} =
             TeamWorkspacePool.grant_monthly_manual_pool(replay)

    assert {:error, :invalid_credits_per_seat} =
             TeamWorkspacePool.grant_monthly_manual_pool(%{replay | manual_ref_prefix: "other"})
  end

  defp seed_teams_package! do
    {:ok, _} =
      PackageCatalog.create_package(%{
        code: "teams_seat_qtr",
        surface: "bridge",
        name: "Bridge Teams Quarterly"
      })

    {:ok, _} =
      PackageCatalog.create_package_version(%{
        package_code: "teams_seat_qtr",
        version: "v1",
        surface: "bridge",
        kind: "subscription",
        billing_period: "quarter",
        grant_credits: 0,
        grant_period: "current_period",
        currency: "usd",
        amount_minor: 24_000,
        usage_policy: %{},
        effective_at: ~U[2026-01-01 00:00:00Z],
        status: "active"
      })
  end

  defp seed_teams_subscription!(
         org_id,
         org_ba,
         period_start,
         period_end,
         source_type \\ "stripe_subscription",
         suffix \\ "1"
       ) do
    assert :ok =
             Accounts.ensure_account(%{
               repo: BillingCore.Repo,
               billing_account_id: org_ba,
               surface: "bridge",
               required_surface: "bridge",
               product_owner_type: "organization",
               product_owner_id: org_id,
               enforce_product_owner_identity: true
             })

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      "UPDATE billing_accounts SET teams_subscription_required = true WHERE id = $1",
      [org_ba]
    )

    sub_id = "sub_test_" <> org_id <> "_" <> suffix
    cycle_id = "cyc_test_" <> org_id <> "_" <> suffix

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO billing_subscriptions (
        id, billing_account_id, surface, product_owner_type, product_owner_id,
        package_code, package_version, source_type, source_id, source_event_id,
        idempotency_key, source_metadata, status, inserted_at, updated_at
      ) VALUES ($1, $2, 'bridge', 'organization', $3, 'teams_seat_qtr', 'v1', $4, $5, $6, $7, '{}'::jsonb, 'active', now(), now())
      """,
      [
        sub_id,
        org_ba,
        org_id,
        source_type,
        "src_" <> org_id <> "_" <> suffix,
        "evt_" <> org_id <> "_" <> suffix,
        "idem_" <> org_id <> "_" <> suffix
      ]
    )

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO billing_subscription_cycles (
        id, subscription_id, billing_account_id, package_code, package_version,
        cycle_key, period_start, period_end, grant_idempotency_key,
        source_event_id, grant_source_type, source_metadata, status, inserted_at, updated_at
      ) VALUES ($1, $2, $3, 'teams_seat_qtr', 'v1', $4, $5, $6, $7, $8, 'subscription_cycle', '{}'::jsonb, 'pending', now(), now())
      """,
      [
        cycle_id,
        sub_id,
        org_ba,
        "ck_" <> org_id <> "_" <> suffix,
        period_start,
        period_end,
        "gik_" <> org_id <> "_" <> suffix,
        "evt_cyc_" <> org_id <> "_" <> suffix
      ]
    )

    {%{id: sub_id, billing_account_id: org_ba}, cycle_id}
  end

  defp list_allocations(org_id) do
    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      SELECT a.id, a.provider, a.payment_key, a.grant_id, a.delta_credits, a.status
      FROM team_workspace_pool_allocations a
      JOIN team_workspace_pool_windows w ON w.id = a.window_id
      WHERE a.org_id = $1
      ORDER BY w.period_start ASC, a.id ASC
      """,
      [org_id]
    ).rows
    |> Enum.map(fn [id, provider, payment_key, grant_id, delta_credits, status] ->
      %{
        id: id,
        provider: provider,
        payment_key: payment_key,
        grant_id: grant_id,
        delta_credits: delta_credits,
        status: status
      }
    end)
  end

  defp held_job!(name) do
    now = SystemsClock.utc_now() |> DateTime.truncate(:second)
    q_start = DateTime.add(now, -5 * 86_400, :second)
    q_end = DateTime.shift(q_start, month: 3)
    org = "org_held_" <> name
    account = "ba_teams_" <> org
    pool = "ba_team_pool_" <> org
    {sub, _} = seed_teams_subscription!(org, account, q_start, q_end)

    for seats <- [150, 100] do
      assert {:ok, _} =
               PaidCycles.record_invoice(
                 sub,
                 %{package_code: "teams_seat_qtr", version: "v1", grant_credits: 0},
                 "in_#{name}_#{seats}",
                 %{
                   provider: "stripe",
                   payment_intent_id: "pi_#{name}_#{seats}",
                   valid_from: q_start,
                   expires_at: q_end,
                   fully_refunded: false,
                   disputes: %{},
                   teams_seats: seats
                 },
                 now
               )
    end

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO meter_pricing_catalog (
        id, resource_kind, provider, sku, component, meter_unit,
        usd_micros_per_unit, version, effective_at, inserted_at
      ) VALUES ('price_held_media', 'media', 'media-test', 'video', 'output', 'unit', 1, 1,
                '2026-01-01T00:00:00Z', now())
      """,
      []
    )

    assert {:ok, %{payer_billing_account_id: ^pool} = job} =
             MediaJobs.acquire(%{
               repo: BillingCore.Repo,
               billing_account_id: account,
               idempotency_key: name,
               resource_kind: "media",
               provider: "media-test",
               sku: "video",
               list_credits: 10_000_000_000,
               deadline_at: DateTime.add(now, 1, :day)
             })

    dispute = fn status ->
      assert {:ok, _} =
               PaymentRights.apply("pi_#{name}_150", "evt_#{name}_#{status}", fn ->
                 {:ok, %{type: :dispute, id: "dp_#{name}", status: status}}
               end)
    end

    %{org: org, pool: pool, job: job, dispute: dispute}
  end

  defp finish_job!(job, 0),
    do: assert({:ok, %{status: "failed"}} = MediaJobs.cancel(job.id, %{repo: BillingCore.Repo}))

  defp finish_job!(job, used) do
    assert {:ok, %{status: "succeeded", settled_credits: ^used}} =
             MediaJobs.settle(job.id, %{
               repo: BillingCore.Repo,
               surface: "bridge",
               typed_sink: false,
               meter_components: [%{component: :output, meter_unit: :unit, quantity: used}]
             })
  end

  # What the pool's grants can pay now, which its projected balance must equal.
  defp spendable(pool) do
    [[balance]] =
      Ecto.Adapters.SQL.query!(
        BillingCore.Repo,
        "SELECT balance_credits FROM credit_balances WHERE billing_account_id = $1",
        [pool]
      ).rows

    assert balance ==
             TeamWorkspacePools.pool_balance_at(
               BillingCore.Repo,
               Ecto.Adapters.SQL,
               pool,
               SystemsClock.utc_now()
             )

    balance
  end

  defp window_totals(org_id) do
    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      SELECT COALESCE(SUM(a.delta_credits) FILTER (WHERE a.status IN ('planned', 'active', 'suspended')), 0)::bigint
      FROM team_workspace_pool_windows w
      LEFT JOIN team_workspace_pool_allocations a ON a.window_id = w.id
      WHERE w.org_id = $1
      GROUP BY w.id, w.period_start
      ORDER BY w.period_start ASC
      """,
      [org_id]
    ).rows
    |> Enum.map(fn [total] ->
      case total do
        %Decimal{} = d -> Decimal.to_integer(d)
        i -> i
      end
    end)
  end
end
