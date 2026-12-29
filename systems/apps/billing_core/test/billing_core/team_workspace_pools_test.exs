defmodule BillingCore.TeamWorkspacePoolsTest do
  use SystemsClock.Case, async: false

  alias BillingCore.{
    Accounts,
    Credits,
    FeeControl,
    LLMMetering,
    RepoCharges,
    ResourceMetering,
    TeamWorkspacePools
  }

  defmodule FreePolicy do
    def free_call?(%{sku: "free-router-model"}), do: {:ok, true}
    def free_call?(_), do: {:ok, false}
  end

  defmodule NoopSink do
    def insert(_rows), do: {:ok, 1}
  end

  # A `sql_runner` that implements only `query!/3` and finds nothing.
  defmodule ThreeArgSQL do
    def query!(_repo, _statement, _params), do: %{rows: []}
  end

  # Reports the options of each query to the test process.
  defmodule OptsSQL do
    def query!(_repo, statement, _params, opts) do
      send(self(), {:query_opts, statement, opts})
      %{rows: []}
    end
  end

  setup_all do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    Ecto.Migrator.run(BillingCore.Repo, :up, all: true)
    Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, :manual)
    :ok
  end

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(BillingCore.Repo)
    Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, {:shared, self()})
    seed_test_pricing!()
    :ok
  end

  test "resolve_org_billing_account_id/2 runs on a three-argument sql_runner and passes :timeout to both queries" do
    assert {:ok, "ba_teams_org_sql"} =
             TeamWorkspacePools.resolve_org_billing_account_id("org_sql",
               repo: :unused,
               sql_runner: ThreeArgSQL
             )

    assert {:ok, "ba_teams_org_sql"} =
             TeamWorkspacePools.resolve_org_billing_account_id("org_sql",
               repo: :unused,
               sql_runner: OptsSQL,
               timeout: 1_000
             )

    assert_received {:query_opts, "SELECT id FROM billing_accounts" <> _, [timeout: 1_000]}

    assert_received {:query_opts, "SELECT org_billing_account_id FROM team_workspace_pools" <> _,
                     [timeout: 1_000]}
  end

  test "Accounts.ensure_account/1 read-only fast path skips DO UPDATE when consistent and initializes missing balance" do
    account_id = "ba_fastpath_test_1"

    attrs = %{
      repo: BillingCore.Repo,
      billing_account_id: account_id,
      surface: "comma",
      required_surface: "comma",
      product_owner_type: "workspace",
      product_owner_id: "wsp_fastpath_1",
      enforce_product_owner_identity: true
    }

    assert :ok = Accounts.ensure_account(attrs)

    old_ts = ~U[2026-01-01 00:00:00Z]

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      "UPDATE billing_accounts SET updated_at = $2 WHERE id = $1",
      [account_id, old_ts]
    )

    # Second call with identical fields must take read-only fast path (no DO UPDATE).
    assert :ok = Accounts.ensure_account(attrs)

    [[updated_at]] =
      Ecto.Adapters.SQL.query!(
        BillingCore.Repo,
        "SELECT updated_at FROM billing_accounts WHERE id = $1",
        [account_id]
      ).rows

    assert DateTime.compare(updated_at, old_ts) == :eq

    # Missing credit_balances row is still initialized without touching billing_accounts.
    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      "DELETE FROM credit_balances WHERE billing_account_id = $1",
      [account_id]
    )

    assert :ok = Accounts.ensure_account(attrs)

    assert [[0]] =
             Ecto.Adapters.SQL.query!(
               BillingCore.Repo,
               "SELECT balance_credits FROM credit_balances WHERE billing_account_id = $1",
               [account_id]
             ).rows

    [[updated_at_after]] =
      Ecto.Adapters.SQL.query!(
        BillingCore.Repo,
        "SELECT updated_at FROM billing_accounts WHERE id = $1",
        [account_id]
      ).rows

    assert DateTime.compare(updated_at_after, old_ts) == :eq
  end

  test "ensure_pool, upsert_member_cap, update_member_cap, suspend_member_cap, and early revoke watermark" do
    org_id = "org_pool_cap_1"
    org_ba = "ba_teams_" <> org_id
    pool_ba = "ba_team_pool_" <> org_id
    ws_id = "wsp_team_cap_1"
    member_ba = "ba_team_ws_" <> ws_id
    now = ~U[2026-11-01 10:00:00Z]

    assert {:ok, pool} = TeamWorkspacePools.ensure_pool(org_id, org_ba, repo: BillingCore.Repo)
    assert pool.pool_billing_account_id == pool_ba
    assert pool.default_member_cap_credits == 80_000_000
    assert pool.credits_per_seat == 80_000_000

    # Early revoke arriving BEFORE first provision persists a watermark.
    assert :ok =
             TeamWorkspacePools.suspend_member_cap(%{
               repo: BillingCore.Repo,
               org_id: org_id,
               bft_user_id: "bft_early_revoked",
               workspace_id: "wsp_early_1",
               binding_id: "bind_early",
               binding_version: 3,
               at: now
             })

    # Stale or same-version provision is rejected by the watermark.
    assert {:error, :stale_binding_version} =
             TeamWorkspacePools.upsert_member_cap(%{
               repo: BillingCore.Repo,
               member_billing_account_id: "ba_team_ws_wsp_early_1",
               pool_billing_account_id: pool_ba,
               org_id: org_id,
               bft_user_id: "bft_early_revoked",
               comma_user_id: "usr_early_1",
               workspace_id: "wsp_early_1",
               binding_id: "bind_early",
               binding_version: 2,
               cap_credits: nil,
               actor_user_id: "admin_1",
               at: now
             })

    assert {:error, :stale_binding_version} =
             TeamWorkspacePools.upsert_member_cap(%{
               repo: BillingCore.Repo,
               member_billing_account_id: "ba_team_ws_wsp_early_1",
               pool_billing_account_id: pool_ba,
               org_id: org_id,
               bft_user_id: "bft_early_revoked",
               comma_user_id: "usr_early_1",
               workspace_id: "wsp_early_1",
               binding_id: "bind_early",
               binding_version: 3,
               cap_credits: nil,
               actor_user_id: "admin_1",
               at: now
             })

    # Higher version succeeds.
    assert {:ok, cap_revived} =
             TeamWorkspacePools.upsert_member_cap(%{
               repo: BillingCore.Repo,
               member_billing_account_id: "ba_team_ws_wsp_early_1",
               pool_billing_account_id: pool_ba,
               org_id: org_id,
               bft_user_id: "bft_early_revoked",
               comma_user_id: "usr_early_1",
               workspace_id: "wsp_early_1",
               binding_id: "bind_early_v4",
               binding_version: 4,
               cap_credits: nil,
               actor_user_id: "admin_1",
               at: now
             })

    assert cap_revived.status == "active"
    assert cap_revived.cap_credits == 80_000_000
    assert cap_revived.cap_is_custom == false

    # Standard member cap upsert + same-version idempotent replay vs mismatched replay.
    base_attrs = %{
      repo: BillingCore.Repo,
      member_billing_account_id: member_ba,
      pool_billing_account_id: pool_ba,
      org_id: org_id,
      bft_user_id: "bft_u1",
      comma_user_id: "usr_1",
      workspace_id: ws_id,
      binding_id: "bind_1",
      binding_version: 1,
      cap_credits: nil,
      actor_user_id: "admin_1",
      at: now
    }

    assert {:ok, cap1} = TeamWorkspacePools.upsert_member_cap(base_attrs)
    assert cap1.cap_credits == 80_000_000

    # Same-version identical replay succeeds.
    assert {:ok, _} = TeamWorkspacePools.upsert_member_cap(base_attrs)

    # Same-version replay with different binding_id is rejected.
    assert {:error, :stale_binding_version} =
             TeamWorkspacePools.upsert_member_cap(Map.put(base_attrs, :binding_id, "bind_other"))

    # Update cap to custom value, 0, invalid negative, and reset to default.
    assert {:ok, updated} =
             TeamWorkspacePools.update_member_cap(org_id, "bft_u1",
               repo: BillingCore.Repo,
               cap_credits: 120_000_000,
               actor_user_id: "admin_2"
             )

    assert updated.cap_credits == 120_000_000
    assert updated.cap_is_custom == true

    assert {:ok, zeroed} =
             TeamWorkspacePools.update_member_cap(org_id, "bft_u1",
               repo: BillingCore.Repo,
               cap_credits: 0,
               actor_user_id: "admin_2"
             )

    assert zeroed.cap_credits == 0

    assert {:error, :invalid_cap} =
             TeamWorkspacePools.update_member_cap(org_id, "bft_u1",
               repo: BillingCore.Repo,
               cap_credits: -1
             )

    assert {:ok, reset} =
             TeamWorkspacePools.update_member_cap(org_id, "bft_u1",
               repo: BillingCore.Repo,
               reset_to_default: true,
               actor_user_id: "admin_2"
             )

    assert reset.cap_credits == 80_000_000
    assert reset.cap_is_custom == false

    assert {:error, :not_found} =
             TeamWorkspacePools.update_member_cap(org_id, "bft_nonexistent",
               repo: BillingCore.Repo,
               cap_credits: 10_000_000
             )
  end

  test "FeeControl fail-closed missing cap, exhaustion_scope priority, exemptions, and 64-bit bigint balances" do
    org_id = "org_fee_1"
    pool_ba = "ba_team_pool_" <> org_id
    w_start = ~U[2026-11-01 00:00:00Z]
    w_end = ~U[2026-12-01 00:00:00Z]
    now = ~U[2026-11-10 12:00:00Z]

    # 1. Missing cap row on ba_team_ws_* fails closed even if billing_account exists.
    unregistered_ws = "ba_team_ws_unregistered_1"

    assert :ok =
             Accounts.ensure_account(%{
               repo: BillingCore.Repo,
               billing_account_id: unregistered_ws,
               surface: "comma",
               required_surface: "comma",
               product_owner_type: "workspace",
               product_owner_id: "unregistered_1",
               enforce_product_owner_identity: true
             })

    assert {:ok, missing_dec} =
             FeeControl.authorize(%{
               repo: BillingCore.Repo,
               billing_account_id: unregistered_ws,
               resource_kind: :llm,
               action: :start,
               estimated_credits: 1,
               checked_at: now
             })

    assert missing_dec.allowed? == false
    assert missing_dec.reason == "missing_account"

    assert {:error, :team_workspace_member_cap_missing} =
             RepoCharges.charge_meter_event(%{
               repo: BillingCore.Repo,
               billing_account_id: unregistered_ws,
               source_key: "src_missing_cap",
               resource_kind: "llm",
               provider: "test_provider",
               sku: "test_sku",
               metered_at: now,
               meter_components: [%{component: :input, meter_unit: :token, quantity: 100}]
             })

    # 2. Setup 100-seat pool = 8,000,000,000 credits (> Int32.max = 2,147,483,647).
    assert {:ok, _} =
             TeamWorkspacePools.ensure_pool(org_id, "ba_teams_" <> org_id, repo: BillingCore.Repo)

    _win_id = insert_window!(org_id, pool_ba, w_start, w_end)
    insert_pool_grant!(pool_ba, 8_000_000_000, w_start, w_end, "grant_100_seats")

    member_ba = "ba_team_ws_ws_fee_1"

    assert {:ok, _} =
             TeamWorkspacePools.upsert_member_cap(%{
               repo: BillingCore.Repo,
               member_billing_account_id: member_ba,
               pool_billing_account_id: pool_ba,
               org_id: org_id,
               bft_user_id: "bft_fee_u1",
               comma_user_id: "usr_fee_1",
               workspace_id: "ws_fee_1",
               binding_id: "bind_fee_1",
               binding_version: 1,
               cap_credits: 500,
               actor_user_id: "admin_1",
               at: now
             })

    assert {:ok, summary} =
             TeamWorkspacePools.get_member_summary(member_ba, now, repo: BillingCore.Repo)

    assert summary.pool_remaining_credits == 8_000_000_000
    assert summary.effective_remaining_credits == 500

    assert {:ok, snap} =
             TeamWorkspacePools.get_org_usage_snapshot(org_id, now, repo: BillingCore.Repo)

    assert snap.pool.remaining_credits == 8_000_000_000
    assert snap.members_by_bft_user_id["bft_fee_u1"].cap_credits == 500

    # Allowed decision carries authorized_at and binding_version.
    assert {:ok, ok_dec} =
             FeeControl.authorize(%{
               repo: BillingCore.Repo,
               billing_account_id: member_ba,
               resource_kind: :llm,
               action: :start,
               estimated_credits: 100,
               checked_at: now
             })

    assert ok_dec.allowed? == true
    assert ok_dec.authorized_at == now
    assert ok_dec.binding_version == 1
    assert ok_dec.exhaustion_scope == nil

    # Exhaust member cap (pool still has 8B): exhaustion_scope == :team_member_cap.
    assert {:ok, cap_dec} =
             FeeControl.authorize(%{
               repo: BillingCore.Repo,
               billing_account_id: member_ba,
               resource_kind: :llm,
               action: :start,
               estimated_credits: 600,
               checked_at: now
             })

    assert cap_dec.allowed? == false
    assert cap_dec.reason == "insufficient_credits"
    assert cap_dec.exhaustion_scope == :team_member_cap

    # settlement: "record" is exempted even when over cap.
    assert {:ok, record_dec} =
             FeeControl.authorize(%{
               repo: BillingCore.Repo,
               billing_account_id: member_ba,
               resource_kind: :llm,
               action: :start,
               estimated_credits: 600,
               settlement: "record",
               checked_at: now
             })

    assert record_dec.allowed? == true
    assert record_dec.reason == "allowed_unlimited"
    assert record_dec.exhaustion_scope == nil

    # Drain pool to 0: when BOTH pool and member cap are exhausted, pool takes priority!
    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      "UPDATE credit_grants SET remaining_credits = 0 WHERE billing_account_id = $1",
      [pool_ba]
    )

    assert {:ok, pool_dec} =
             FeeControl.authorize(%{
               repo: BillingCore.Repo,
               billing_account_id: member_ba,
               resource_kind: :llm,
               action: :start,
               estimated_credits: 600,
               checked_at: now
             })

    assert pool_dec.allowed? == false
    assert pool_dec.reason == "insufficient_credits"
    assert pool_dec.exhaustion_scope == :team_pool_exhausted

    # Free router model exemption still passes when balance is 0.
    prev_policy = SystemsRuntime.get_env(:billing_core, :llm_billing_policy)
    SystemsRuntime.put_env(:billing_core, :llm_billing_policy, FreePolicy)

    on_exit(fn ->
      if prev_policy,
        do: SystemsRuntime.put_env(:billing_core, :llm_billing_policy, prev_policy),
        else: SystemsRuntime.delete_env(:billing_core, :llm_billing_policy)
    end)

    assert {:ok, free_dec} =
             LLMMetering.before_llm_call(%{
               repo: BillingCore.Repo,
               billing_account_id: member_ba,
               provider: "test_provider",
               sku: "free-router-model",
               checked_at: now
             })

    assert free_dec.allowed? == true
    assert free_dec.billing_exemption == "free_router_model"

    # BYOK (tenant_account_pool: true) bypasses before_llm_call and charge.
    assert :ok =
             LLMMetering.before_llm_call(%{
               repo: BillingCore.Repo,
               billing_account_id: member_ba,
               provider: "test_provider",
               sku: "test_sku",
               tenant_account_pool: true
             })
  end

  test "RepoCharges tail settlement, idempotency, pre-suspension in-flight, planned window pending, and late Month-1 bill projection" do
    org_id = "org_charge_1"
    pool_ba = "ba_team_pool_" <> org_id
    now = SystemsClock.utc_now() |> DateTime.truncate(:second)
    m2_start = DateTime.add(now, -5 * 86_400, :second)
    m2_end = DateTime.add(now, 25 * 86_400, :second)
    m1_start = DateTime.add(m2_start, -30 * 86_400, :second)
    m1_end = m2_start

    assert {:ok, _} =
             TeamWorkspacePools.ensure_pool(org_id, "ba_teams_" <> org_id, repo: BillingCore.Repo)

    w1_id = insert_window!(org_id, pool_ba, m1_start, m1_end)
    w2_id = insert_window!(org_id, pool_ba, m2_start, m2_end)

    # Month 1 grant: 1000 credits. Month 2 grant: 5000 credits.
    insert_pool_grant!(pool_ba, 1000, m1_start, m1_end, "grant_m1")
    insert_pool_grant!(pool_ba, 5000, m2_start, m2_end, "grant_m2")

    member_ba = "ba_team_ws_ws_charge_1"

    assert {:ok, _} =
             TeamWorkspacePools.upsert_member_cap(%{
               repo: BillingCore.Repo,
               member_billing_account_id: member_ba,
               pool_billing_account_id: pool_ba,
               org_id: org_id,
               bft_user_id: "bft_ch_u1",
               comma_user_id: "usr_ch_1",
               workspace_id: "ws_charge_1",
               binding_id: "bind_ch_1",
               binding_version: 1,
               cap_credits: 400,
               actor_user_id: "admin_1",
               at: m1_start
             })

    # 1. Member cap tail: cap is 400, charge is 600 (pool has 1000).
    # Org pool bears the full 600 (grace = 0), member_used_after = 600, next authorize blocked.
    t_m1 = DateTime.add(m1_start, 10 * 86_400, :second)

    assert {:ok, charge1} =
             RepoCharges.charge_meter_event(%{
               repo: BillingCore.Repo,
               billing_account_id: member_ba,
               source_key: "src_tail_1",
               resource_kind: "llm",
               provider: "test_provider",
               sku: "test_sku",
               metered_at: t_m1,
               meter_components: [%{component: :input, meter_unit: :token, quantity: 600}]
             })

    assert charge1.charged_credits == 600
    assert charge1.pool_debit == 600
    assert charge1.grace_credits == 0
    assert charge1.status == "charged"
    assert charge1.member_used_after == 600
    assert charge1.pool_window_id == w1_id
    assert charge1.idempotent == false

    # Idempotent replay does not double-debit.
    assert {:ok, replay1} =
             RepoCharges.charge_meter_event(%{
               repo: BillingCore.Repo,
               billing_account_id: member_ba,
               source_key: "src_tail_1",
               resource_kind: "llm",
               provider: "test_provider",
               sku: "test_sku",
               metered_at: t_m1,
               meter_components: [%{component: :input, meter_unit: :token, quantity: 600}]
             })

    assert replay1.idempotent == true

    # Next FeeControl.authorize immediately blocks with :team_member_cap.
    assert {:ok, cap_blocked} =
             FeeControl.authorize(%{
               repo: BillingCore.Repo,
               billing_account_id: member_ba,
               resource_kind: :llm,
               action: :start,
               estimated_credits: 1,
               checked_at: t_m1
             })

    assert cap_blocked.allowed? == false
    assert cap_blocked.exhaustion_scope == :team_member_cap

    # 2. Late Month-1 bill arriving during Month-2 (`now` is in Month-2):
    # Debits Month-1 remaining 400 (leaving 200 in grace since Month-1 only had 400 left),
    # records in Month-1 usage window, and credit_balances[pool_ba] stays 5000 (Month-2 live balance)!
    assert {:ok, late_m1} =
             RepoCharges.charge_meter_event(%{
               repo: BillingCore.Repo,
               billing_account_id: member_ba,
               source_key: "src_late_m1",
               resource_kind: "llm",
               provider: "test_provider",
               sku: "test_sku",
               metered_at: DateTime.add(m1_end, -10, :second),
               meter_components: [%{component: :input, meter_unit: :token, quantity: 600}]
             })

    assert late_m1.pool_window_id == w1_id
    assert late_m1.pool_debit == 400
    assert late_m1.grace_credits == 200
    assert late_m1.status == "grace"
    assert late_m1.balance_after == 5000

    assert [[5000]] =
             Ecto.Adapters.SQL.query!(
               BillingCore.Repo,
               "SELECT balance_credits FROM credit_balances WHERE billing_account_id = $1",
               [pool_ba]
             ).rows

    # 3. Pre-suspension in-flight settlement:
    # 10:00 authorized (binding_version: 1) -> 10:01 suspended (binding_version: 2) -> 10:02 completed.
    t_auth = DateTime.add(now, -120, :second)
    t_susp = DateTime.add(now, -60, :second)
    t_done = now

    assert :ok =
             TeamWorkspacePools.suspend_member_cap(%{
               repo: BillingCore.Repo,
               org_id: org_id,
               bft_user_id: "bft_ch_u1",
               workspace_id: "ws_charge_1",
               binding_id: "bind_ch_1",
               binding_version: 2,
               at: t_susp
             })

    # New FeeControl.authorize is immediately blocked.
    assert {:ok, susp_dec} =
             FeeControl.authorize(%{
               repo: BillingCore.Repo,
               billing_account_id: member_ba,
               resource_kind: :llm,
               action: :start,
               estimated_credits: 1,
               checked_at: t_done
             })

    assert susp_dec.allowed? == false
    assert susp_dec.reason == "account_inactive"

    # Unverified post-suspension charge is rejected.
    assert {:error, :team_workspace_member_suspended} =
             RepoCharges.charge_meter_event(%{
               repo: BillingCore.Repo,
               billing_account_id: member_ba,
               source_key: "src_unverified_post_susp",
               resource_kind: "llm",
               provider: "test_provider",
               sku: "test_sku",
               metered_at: t_done,
               meter_components: [%{component: :input, meter_unit: :token, quantity: 50}]
             })

    # Pre-suspension authorized call settles ONCE via ResourceMetering / RepoCharges.
    assert {:ok, inflight} =
             ResourceMetering.meter_vm_interval(%{
               repo: BillingCore.Repo,
               typed_sink: NoopSink,
               billing_account_id: member_ba,
               source_key: "src_inflight_1000",
               provider: "test_vm_provider",
               sku: "test_vm_sku",
               quantity: 100,
               metered_at: t_done,
               authorized_at: t_auth,
               binding_version: 1
             })

    assert inflight.charged_credits == 100
    assert inflight.pool_debit == 100
    assert inflight.pool_window_id == w2_id
    assert inflight.status == "charged"

    # 4. Due window with `planned` allocation queues into pending_meter_charges
    # (never falls into `grace`, never drops or head-of-line blocks LLMUsageSink).
    m3_start = m2_end
    m3_end = DateTime.add(m3_start, 30 * 86_400, :second)
    w3_id = insert_window!(org_id, pool_ba, m3_start, m3_end)

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO team_workspace_pool_allocations (
        id, org_id, pool_billing_account_id, window_id, provider, payment_key,
        target_seats, delta_credits, status, inserted_at, updated_at
      ) VALUES ('tpa_planned_m3', $1, $2, $3, 'stripe', 'pi_m3', 100, 8000000000, 'planned', now(), now())
      """,
      [org_id, pool_ba, w3_id]
    )

    # Re-activate member on v3 to test m3 charge.
    assert {:ok, _} =
             TeamWorkspacePools.upsert_member_cap(%{
               repo: BillingCore.Repo,
               member_billing_account_id: member_ba,
               pool_billing_account_id: pool_ba,
               org_id: org_id,
               bft_user_id: "bft_ch_u1",
               comma_user_id: "usr_ch_1",
               workspace_id: "ws_charge_1",
               binding_id: "bind_ch_3",
               binding_version: 3,
               cap_credits: 1000,
               actor_user_id: "admin_1",
               at: m3_start
             })

    assert {:pending, %{status: "pending", source_key: "src_m3_planned"}} =
             RepoCharges.charge_meter_event(%{
               repo: BillingCore.Repo,
               billing_account_id: member_ba,
               source_key: "src_m3_planned",
               resource_kind: "llm",
               provider: "test_provider",
               sku: "test_sku",
               metered_at: DateTime.add(m3_start, 10, :second),
               meter_components: [%{component: :input, meter_unit: :token, quantity: 50}]
             })

    # Verify pending_meter_charges uses dedicated reason in meter_snapshot and extended TTL (> 180 days).
    assert [[snapshot_json, pending_expires_at]] =
             Ecto.Adapters.SQL.query!(
               BillingCore.Repo,
               "SELECT meter_snapshot, expires_at FROM pending_meter_charges WHERE billing_account_id = $1 AND source_key = $2",
               [member_ba, "src_m3_planned"]
             ).rows

    snapshot =
      if is_binary(snapshot_json), do: Jason.decode!(snapshot_json), else: snapshot_json

    assert snapshot["pending_reason"] == "pool_window_grant_pending"
    assert DateTime.diff(pending_expires_at, m3_start, :day) >= 180

    # Replaying while the Month-3 grant is still pending must not classify it as unpriced.
    assert %{
             charged_count: 0,
             pending_count: 1,
             backed_off_count: 1,
             failed_count: 0
           } =
             BillingCore.Metering.PricingBackfill.run(%{
               repo: BillingCore.Repo,
               now: DateTime.add(m3_start, 20, :second)
             })

    # Activate Month-3 allocation and issue its grant, then replay past the 60s backoff.
    w3_grant = insert_pool_grant!(pool_ba, 8_000_000_000, m3_start, m3_end, "grant_ch_m3")

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      "UPDATE team_workspace_pool_allocations SET status = 'active', grant_id = $1 WHERE id = 'tpa_planned_m3'",
      [w3_grant.id]
    )

    assert %{charged_count: 1, pending_count: 0, failed_count: 0} =
             BillingCore.Metering.PricingBackfill.run(%{
               repo: BillingCore.Repo,
               now: DateTime.add(m3_start, 120, :second)
             })

    assert [[50]] =
             Ecto.Adapters.SQL.query!(
               BillingCore.Repo,
               "SELECT charged_credits FROM credit_ledger WHERE billing_account_id = $1 AND source_key = $2",
               [member_ba, "src_m3_planned"]
             ).rows

    assert [[7_999_999_950]] =
             Ecto.Adapters.SQL.query!(
               BillingCore.Repo,
               "SELECT remaining_credits FROM credit_grants WHERE id = $1",
               [w3_grant.id]
             ).rows

    # 5. Sub-microdollar charged_credits == 0 preserves credit_balances[pool_ba] (recomputed at live now = w2).
    assert {:ok, sub_micro} =
             RepoCharges.charge_meter_event(%{
               repo: BillingCore.Repo,
               billing_account_id: member_ba,
               source_key: "src_sub_micro_0",
               resource_kind: "llm",
               provider: "test_provider",
               sku: "test_sku",
               metered_at: t_done,
               meter_components: [%{component: :input, meter_unit: :token, quantity: 0}]
             })

    assert sub_micro.charged_credits == 0
    assert sub_micro.balance_after == 4900

    assert [[4900]] =
             Ecto.Adapters.SQL.query!(
               BillingCore.Repo,
               "SELECT balance_credits FROM credit_balances WHERE billing_account_id = $1",
               [pool_ba]
             ).rows

    # 6. Default %FeeControl.Request{} struct forces enforce mode for ba_team_ws_* accounts.
    assert {:ok, default_req_dec} =
             FeeControl.authorize(%BillingCore.FeeControl.Request{
               billing_account_id: "ba_team_ws_missing_cap_ws",
               resource_kind: :llm,
               action: :start,
               estimated_credits: 1
             })

    assert default_req_dec.allowed? == false
    assert default_req_dec.authorized_at == nil

    # 7. PricingBackfill.run drops terminal team_workspace_member_suspended pending charges instead of retrying.
    assert :ok =
             TeamWorkspacePools.suspend_member_cap(%{
               repo: BillingCore.Repo,
               org_id: org_id,
               bft_user_id: "bft_ch_u1",
               workspace_id: "ws_charge_1",
               binding_id: "bind_ch_3",
               binding_version: 4,
               at: DateTime.add(m3_start, 30, :second)
             })

    susp_snapshot =
      Jason.encode!(%{
        "billing_account_id" => member_ba,
        "source_key" => "src_susp_drop_1",
        "resource_kind" => "llm",
        "provider" => "test_provider",
        "sku" => "test_sku",
        "metered_at" => DateTime.to_iso8601(DateTime.add(m3_start, 40, :second)),
        "meter_components" => [
          %{"component" => "input", "meter_unit" => "token", "quantity" => 10}
        ],
        "pending_reason" => "pool_window_grant_pending"
      })

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO pending_meter_charges (
        id, billing_account_id, source_key, resource_kind, provider, sku,
        meter_snapshot, status, metered_at, expires_at, inserted_at
      ) VALUES (
        'pmc_susp_drop_1', $1, 'src_susp_drop_1', 'llm', 'test_provider', 'test_sku',
        $2, 'pending', $3, $4, now()
      )
      """,
      [
        member_ba,
        susp_snapshot,
        DateTime.add(m3_start, 40, :second),
        DateTime.add(m3_start, 86_400, :second)
      ]
    )

    assert %{pending_count: 0, failed_count: 0} =
             BillingCore.Metering.PricingBackfill.run(%{
               repo: BillingCore.Repo,
               now: DateTime.add(m3_start, 50, :second)
             })

    assert [[0]] =
             Ecto.Adapters.SQL.query!(
               BillingCore.Repo,
               "SELECT COUNT(*) FROM pending_meter_charges WHERE id = 'pmc_susp_drop_1'"
             ).rows

    # Re-activate on v5 for windowless grace check below.
    assert {:ok, _} =
             TeamWorkspacePools.upsert_member_cap(%{
               repo: BillingCore.Repo,
               member_billing_account_id: member_ba,
               pool_billing_account_id: pool_ba,
               org_id: org_id,
               bft_user_id: "bft_ch_u1",
               comma_user_id: "usr_ch_1",
               workspace_id: "ws_charge_1",
               binding_id: "bind_ch_5",
               binding_version: 5,
               cap_credits: 1000,
               actor_user_id: "admin_1",
               at: DateTime.add(m3_start, 60, :second)
             })

    # 8. Truly windowless timestamp falls back to grace with pool_window_id = nil.
    assert {:ok, no_win_charge} =
             RepoCharges.charge_meter_event(%{
               repo: BillingCore.Repo,
               billing_account_id: member_ba,
               source_key: "src_no_window",
               resource_kind: "llm",
               provider: "test_provider",
               sku: "test_sku",
               metered_at: DateTime.add(m3_end, 10 * 86_400, :second),
               meter_components: [%{component: :input, meter_unit: :token, quantity: 50}]
             })

    assert no_win_charge.status == "grace"
    assert no_win_charge.grace_credits == 50
    assert no_win_charge.pool_window_id == nil
  end

  test "LLMUsageSink does not head-of-line block on suspended team member and record settlement does not copy pool balance to member" do
    org_id = "org_sink_1"
    pool_ba = "ba_team_pool_" <> org_id
    now = SystemsClock.utc_now() |> DateTime.truncate(:second)
    w_start = DateTime.add(now, -3600, :second)
    w_end = DateTime.add(now, 30 * 86_400, :second)

    assert {:ok, _} =
             TeamWorkspacePools.ensure_pool(org_id, "ba_teams_" <> org_id, repo: BillingCore.Repo)

    _win_id = insert_window!(org_id, pool_ba, w_start, w_end)
    insert_pool_grant!(pool_ba, 50_000, w_start, w_end, "grant_sink_1")

    member_ba = "ba_team_ws_ws_sink_1"

    assert {:ok, _} =
             TeamWorkspacePools.upsert_member_cap(%{
               repo: BillingCore.Repo,
               member_billing_account_id: member_ba,
               pool_billing_account_id: pool_ba,
               org_id: org_id,
               bft_user_id: "bft_sink_u1",
               comma_user_id: "usr_sink_1",
               workspace_id: "ws_sink_1",
               binding_id: "bind_sink_1",
               binding_version: 1,
               cap_credits: 10_000,
               actor_user_id: "admin_1",
               at: w_start
             })

    # Admin lowers cap to 2_000; same-version replay must NOT overwrite it back to 10_000.
    assert {:ok, %{cap_credits: 2_000}} =
             TeamWorkspacePools.update_member_cap(org_id, "bft_sink_u1",
               repo: BillingCore.Repo,
               cap_credits: 2_000,
               actor_user_id: "admin_1"
             )

    assert {:ok, %{cap_credits: 2_000}} =
             TeamWorkspacePools.upsert_member_cap(%{
               repo: BillingCore.Repo,
               member_billing_account_id: member_ba,
               pool_billing_account_id: pool_ba,
               org_id: org_id,
               bft_user_id: "bft_sink_u1",
               comma_user_id: "usr_sink_1",
               workspace_id: "ws_sink_1",
               binding_id: "bind_sink_1",
               binding_version: 1,
               cap_credits: 10_000,
               actor_user_id: "admin_1",
               at: w_start
             })

    # Suspend the member.
    assert :ok =
             TeamWorkspacePools.suspend_member_cap(%{
               repo: BillingCore.Repo,
               org_id: org_id,
               bft_user_id: "bft_sink_u1",
               workspace_id: "ws_sink_1",
               binding_id: "bind_sink_1",
               binding_version: 2,
               at: now
             })

    # settlement: "record" still succeeds on suspended member and never writes pool balance to credit_balances[member_ba].
    assert {:ok, rec} =
             RepoCharges.charge_meter_event(%{
               repo: BillingCore.Repo,
               billing_account_id: member_ba,
               source_key: "src_record_suspended",
               group_id: "group-record-workspace",
               resource_kind: "llm",
               provider: "test_provider",
               sku: "test_sku",
               metered_at: now,
               settlement: "record",
               meter_components: [%{component: :input, meter_unit: :token, quantity: 100}]
             })

    assert rec.charged_credits == 0
    assert rec.status == "unlimited_metered"

    assert [[^org_id, "group-record-workspace", "bft_sink_u1"]] =
             ledger_attribution(member_ba, "src_record_suspended")

    assert [[0]] =
             Ecto.Adapters.SQL.query!(
               BillingCore.Repo,
               "SELECT balance_credits FROM credit_balances WHERE billing_account_id = $1",
               [member_ba]
             ).rows

    # Setup a separate personal account in the same batch.
    personal_ba = "ba_personal_sink_1"

    assert :ok =
             Accounts.ensure_account(%{
               repo: BillingCore.Repo,
               billing_account_id: personal_ba,
               surface: "comma",
               required_surface: "comma",
               product_owner_type: "workspace",
               product_owner_id: "ws_personal_sink_1",
               enforce_product_owner_identity: true
             })

    insert_pool_grant!(personal_ba, 10_000, w_start, w_end, "grant_personal_sink_1")

    entries = [
      %{
        row: %{},
        fact: %{
          repo: BillingCore.Repo,
          typed_sink: NoopSink,
          billing_account_id: member_ba,
          source_key: "src_sink_suspended_poison",
          provider: "test_provider",
          sku: "test_sku",
          metered_at: now,
          usage: %{"prompt_tokens" => 50}
        }
      },
      %{
        row: %{},
        fact: %{
          repo: BillingCore.Repo,
          typed_sink: NoopSink,
          billing_account_id: personal_ba,
          surface: "comma",
          product_owner_type: "workspace",
          product_owner_id: "ws_personal_sink_1",
          source_key: "src_sink_personal_ok",
          provider: "test_provider",
          sku: "test_sku",
          metered_at: now,
          usage: %{"prompt_tokens" => 75}
        }
      }
    ]

    assert {:ok, 2} = BillingCore.Metering.LLMUsageSink.insert(entries)

    assert [[75]] =
             Ecto.Adapters.SQL.query!(
               BillingCore.Repo,
               "SELECT charged_credits FROM credit_ledger WHERE billing_account_id = $1 AND source_key = $2",
               [personal_ba, "src_sink_personal_ok"]
             ).rows
  end

  test "concurrent two-connection watermark race and rebind vs RepoCharges have zero 40P01 deadlocks" do
    # Switch to :auto mode so two Tasks execute on distinct real Postgres connections.
    Ecto.Adapters.SQL.Sandbox.checkin(BillingCore.Repo)
    Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, :auto)

    org_id = "org_conc_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))
    pool_ba = "ba_team_pool_" <> org_id
    ws_race = "ws_conc_race_" <> org_id
    ws1 = "ws_conc_1_" <> org_id
    ws2 = "ws_conc_2_" <> org_id
    m_race = "ba_team_ws_" <> ws_race
    m1 = "ba_team_ws_" <> ws1
    m2 = "ba_team_ws_" <> ws2
    now = SystemsClock.utc_now() |> DateTime.truncate(:second)
    w_start = DateTime.add(now, -3600, :second)
    w_end = DateTime.add(now, 30 * 86_400, :second)

    on_exit(fn ->
      cleanup_test_pricing!()
      Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, :manual)
    end)

    seed_test_pricing!()

    assert {:ok, _} =
             TeamWorkspacePools.ensure_pool(org_id, "ba_teams_" <> org_id, repo: BillingCore.Repo)

    _win_id = insert_window!(org_id, pool_ba, w_start, w_end)
    insert_pool_grant!(pool_ba, 100_000, w_start, w_end, "grant_conc_" <> org_id)

    # 1. First-time watermark race: suspend(v2) vs provision(v1) on two connections (isolated ws_race/m_race).
    bft_race_user = "bft_race_u1"

    t_susp =
      Task.async(fn ->
        TeamWorkspacePools.suspend_member_cap(%{
          repo: BillingCore.Repo,
          org_id: org_id,
          bft_user_id: bft_race_user,
          workspace_id: ws_race,
          binding_id: "bind_race",
          binding_version: 2,
          at: now
        })
      end)

    t_prov =
      Task.async(fn ->
        TeamWorkspacePools.upsert_member_cap(%{
          repo: BillingCore.Repo,
          member_billing_account_id: m_race,
          pool_billing_account_id: pool_ba,
          org_id: org_id,
          bft_user_id: bft_race_user,
          comma_user_id: "usr_race_1",
          workspace_id: ws_race,
          binding_id: "bind_race",
          binding_version: 1,
          cap_credits: 5_000,
          actor_user_id: "admin_1",
          at: now
        })
      end)

    res_susp = Task.await(t_susp, :infinity)
    res_prov = Task.await(t_prov, :infinity)
    assert res_susp == :ok
    assert match?({:error, :stale_binding_version}, res_prov) or match?({:ok, _}, res_prov)

    # Final durable watermark MUST be v2 (suspend), NEVER overwritten by v1!
    assert [[2, "suspend"]] =
             Ecto.Adapters.SQL.query!(
               BillingCore.Repo,
               "SELECT last_version, last_op FROM team_workspace_binding_watermarks WHERE org_id = $1 AND bft_user_id = $2",
               [org_id, bft_race_user]
             ).rows

    # 2. Rebind ws1 -> ws2 concurrent with RepoCharges(ws1): zero 40P01 deadlocks (isolated ws1/ws2).
    bft_rebind_user = "bft_rebind_u1"

    assert {:ok, _} =
             TeamWorkspacePools.upsert_member_cap(%{
               repo: BillingCore.Repo,
               member_billing_account_id: m1,
               pool_billing_account_id: pool_ba,
               org_id: org_id,
               bft_user_id: bft_rebind_user,
               comma_user_id: "usr_rebind_1",
               workspace_id: ws1,
               binding_id: "bind_rb_1",
               binding_version: 1,
               cap_credits: 10_000,
               actor_user_id: "admin_1",
               at: w_start
             })

    t_rebind =
      Task.async(fn ->
        TeamWorkspacePools.upsert_member_cap(%{
          repo: BillingCore.Repo,
          member_billing_account_id: m2,
          pool_billing_account_id: pool_ba,
          org_id: org_id,
          bft_user_id: bft_rebind_user,
          comma_user_id: "usr_rebind_2",
          workspace_id: ws2,
          binding_id: "bind_rb_2",
          binding_version: 2,
          cap_credits: 10_000,
          actor_user_id: "admin_1",
          at: now
        })
      end)

    t_charge =
      Task.async(fn ->
        RepoCharges.charge_meter_event(%{
          repo: BillingCore.Repo,
          billing_account_id: m1,
          source_key: "src_conc_charge_" <> org_id,
          resource_kind: "llm",
          provider: "test_provider",
          sku: "test_sku",
          metered_at: now,
          authorized_at: w_start,
          binding_version: 1,
          meter_components: [%{component: :input, meter_unit: :token, quantity: 100}]
        })
      end)

    assert {:ok, %{workspace_id: ^ws2, status: "active"}} = Task.await(t_rebind, :infinity)
    assert {:ok, %{charged_credits: 100}} = Task.await(t_charge, :infinity)
  end

  test "upsert_member_cap rolls back watermark atomically when member_cap_owner_mismatch fails inside sandbox tx" do
    org_id = "org_rb_atomic_1"
    pool_ba = "ba_team_pool_" <> org_id
    now = SystemsClock.utc_now() |> DateTime.truncate(:second)

    assert {:ok, _} =
             TeamWorkspacePools.ensure_pool(org_id, "ba_teams_" <> org_id, repo: BillingCore.Repo)

    # First bind ws_shared to user A.
    assert {:ok, _} =
             TeamWorkspacePools.upsert_member_cap(%{
               repo: BillingCore.Repo,
               member_billing_account_id: "ba_team_ws_ws_shared_rb",
               pool_billing_account_id: pool_ba,
               org_id: org_id,
               bft_user_id: "bft_owner_a",
               comma_user_id: "usr_owner_a",
               workspace_id: "ws_shared_rb",
               binding_id: "bind_owner_a",
               binding_version: 1,
               cap_credits: 1_000,
               actor_user_id: "admin_1",
               at: now
             })

    # Attempting to hijack ws_shared_rb for user B must fail AND roll back user B's watermark!
    assert {:error, :member_cap_owner_mismatch} =
             TeamWorkspacePools.upsert_member_cap(%{
               repo: BillingCore.Repo,
               member_billing_account_id: "ba_team_ws_ws_shared_rb",
               pool_billing_account_id: pool_ba,
               org_id: org_id,
               bft_user_id: "bft_owner_b",
               comma_user_id: "usr_owner_b",
               workspace_id: "ws_shared_rb",
               binding_id: "bind_owner_b",
               binding_version: 1,
               cap_credits: 1_000,
               actor_user_id: "admin_1",
               at: now
             })

    assert [] =
             Ecto.Adapters.SQL.query!(
               BillingCore.Repo,
               "SELECT last_version FROM team_workspace_binding_watermarks WHERE org_id = $1 AND bft_user_id = 'bft_owner_b'",
               [org_id]
             ).rows

    # Explicit outer Repo.transaction rolls back the enclosing transaction on error (Ecto nested tx semantics).
    assert {:error, :member_cap_owner_mismatch} =
             BillingCore.Repo.transaction(fn ->
               case TeamWorkspacePools.upsert_member_cap(%{
                      repo: BillingCore.Repo,
                      member_billing_account_id: "ba_team_ws_ws_shared_rb",
                      pool_billing_account_id: pool_ba,
                      org_id: org_id,
                      bft_user_id: "bft_owner_c",
                      comma_user_id: "usr_owner_c",
                      workspace_id: "ws_shared_rb",
                      binding_id: "bind_owner_c",
                      binding_version: 1,
                      cap_credits: 1_000,
                      actor_user_id: "admin_1",
                      at: now
                    }) do
                 {:error, reason} -> BillingCore.Repo.rollback(reason)
                 ok -> ok
               end
             end)

    assert [] =
             Ecto.Adapters.SQL.query!(
               BillingCore.Repo,
               "SELECT last_version FROM team_workspace_binding_watermarks WHERE org_id = $1 AND bft_user_id = 'bft_owner_c'",
               [org_id]
             ).rows
  end

  test "PricingBackfill preserves pool_window_grant_pending beyond 30d, settles cross-rebind v1->v2->v3->v4 authorized bill, and VoiceMetering.authorize_with_decision exposes decision" do
    org_id = "org_r4_backfill_1"
    pool_ba = "ba_team_pool_" <> org_id
    member_ba = "ba_team_ws_ws_r4_1"
    now = SystemsClock.utc_now() |> DateTime.truncate(:second)
    w_start = DateTime.add(now, -60 * 86_400, :second)
    w_end = DateTime.add(now, 30 * 86_400, :second)

    seed_test_pricing!()

    assert {:ok, _} =
             TeamWorkspacePools.ensure_pool(org_id, "ba_teams_" <> org_id, repo: BillingCore.Repo)

    _win_id = insert_window!(org_id, pool_ba, w_start, w_end)
    insert_pool_grant!(pool_ba, 50_000, w_start, w_end, "grant_r4_bf_1")

    # 1. Provision v1 and authorize via VoiceMetering.authorize_with_decision/1 + VoiceMetering.authorize/1.
    t_v1 = DateTime.add(now, -50 * 86_400, :second)

    assert {:ok, _} =
             TeamWorkspacePools.upsert_member_cap(%{
               repo: BillingCore.Repo,
               member_billing_account_id: member_ba,
               pool_billing_account_id: pool_ba,
               org_id: org_id,
               bft_user_id: "bft_r4_u1",
               comma_user_id: "usr_r4_1",
               workspace_id: "ws_r4_1",
               binding_id: "bind_r4_1",
               binding_version: 1,
               cap_credits: 5_000,
               actor_user_id: "admin_1",
               at: t_v1
             })

    voice_attrs = %{
      repo: BillingCore.Repo,
      group_id: "grp_r4_1",
      sku: "unpriced-r4-voice",
      owner_snapshot: %{
        "billing_account_id" => member_ba,
        "surface" => "comma",
        "product_owner_type" => "workspace",
        "product_owner_id" => "ws_r4_1"
      }
    }

    assert {:ok, %BillingCore.FeeControl.Decision{allowed?: true, binding_version: 1} = dec} =
             BillingCore.VoiceMetering.authorize_with_decision(voice_attrs)

    assert %DateTime{} = dec.authorized_at
    assert :ok = BillingCore.VoiceMetering.authorize(voice_attrs)

    # 2. Suspend v2 -> Rebind v3 (same ws) -> Suspend v4.
    t_v2 = DateTime.add(t_v1, 3600, :second)
    t_v3 = DateTime.add(t_v2, 3600, :second)
    t_v4 = DateTime.add(t_v3, 3600, :second)

    assert :ok =
             TeamWorkspacePools.suspend_member_cap(%{
               repo: BillingCore.Repo,
               org_id: org_id,
               bft_user_id: "bft_r4_u1",
               workspace_id: "ws_r4_1",
               binding_id: "bind_r4_1",
               binding_version: 2,
               at: t_v2
             })

    assert {:ok, _} =
             TeamWorkspacePools.upsert_member_cap(%{
               repo: BillingCore.Repo,
               member_billing_account_id: member_ba,
               pool_billing_account_id: pool_ba,
               org_id: org_id,
               bft_user_id: "bft_r4_u1",
               comma_user_id: "usr_r4_1",
               workspace_id: "ws_r4_1",
               binding_id: "bind_r4_3",
               binding_version: 3,
               cap_credits: 5_000,
               actor_user_id: "admin_1",
               at: t_v3
             })

    assert :ok =
             TeamWorkspacePools.suspend_member_cap(%{
               repo: BillingCore.Repo,
               org_id: org_id,
               bft_user_id: "bft_r4_u1",
               workspace_id: "ws_r4_1",
               binding_id: "bind_r4_3",
               binding_version: 4,
               at: t_v4
             })

    # 3. Insert a pool_window_grant_pending bill from v1 (authorized_at = t_v1, binding_version = 1)
    # stored as a JSONB object, and run PricingBackfill on DAY 366 (past 365 days!) ->
    # MUST NEVER be marked expired_unpriced AND MUST settle across v1->v2->v3->v4!
    v1_snapshot = %{
      "billing_account_id" => member_ba,
      "source_key" => "src_r4_v1_cross_rebind",
      "resource_kind" => "llm",
      "provider" => "test_provider",
      "sku" => "test_sku",
      "metered_at" => DateTime.to_iso8601(DateTime.add(t_v1, 60, :second)),
      "authorized_at" => DateTime.to_iso8601(DateTime.add(t_v1, 30, :second)),
      "binding_version" => 1,
      "meter_components" => [
        %{"component" => "input", "meter_unit" => "token", "quantity" => 120}
      ],
      "pending_reason" => "pool_window_grant_pending"
    }

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO pending_meter_charges (
        id, billing_account_id, source_key, resource_kind, provider, sku,
        meter_snapshot, status, metered_at, expires_at, inserted_at
      ) VALUES (
        'pmc_r4_v1_rebind', $1, 'src_r4_v1_cross_rebind', 'llm', 'test_provider', 'test_sku',
        $2, 'pending', $3, $4, now()
      )
      """,
      [
        member_ba,
        v1_snapshot,
        DateTime.add(t_v1, 60, :second),
        DateTime.add(t_v1, 30 * 86_400, :second)
      ]
    )

    day_366 = DateTime.add(t_v1, 366 * 86_400, :second)

    assert %{charged_count: 1, pending_count: 0, failed_count: 0} =
             BillingCore.Metering.PricingBackfill.run(%{repo: BillingCore.Repo, now: day_366})

    assert [[120]] =
             Ecto.Adapters.SQL.query!(
               BillingCore.Repo,
               "SELECT charged_credits FROM credit_ledger WHERE billing_account_id = $1 AND source_key = 'src_r4_v1_cross_rebind'",
               [member_ba]
             ).rows

    # 4. Exact version_history interval enforcement:
    # (a) Un-provisioned version v2 MUST be rejected!
    assert {:error, :team_workspace_member_suspended} =
             RepoCharges.charge_meter_event(%{
               repo: BillingCore.Repo,
               billing_account_id: member_ba,
               source_key: "src_r5_unprovisioned_v2",
               resource_kind: "llm",
               provider: "test_provider",
               sku: "test_sku",
               metered_at: DateTime.add(t_v2, 10, :second),
               authorized_at: t_v2,
               binding_version: 2,
               meter_components: [%{component: :input, meter_unit: :token, quantity: 10}]
             })

    # (b) v1 authorized_at AFTER v1's suspension timestamp (t_v3 > t_v2) MUST be rejected!
    assert {:error, :team_workspace_member_suspended} =
             RepoCharges.charge_meter_event(%{
               repo: BillingCore.Repo,
               billing_account_id: member_ba,
               source_key: "src_r5_forged_v1_post_susp",
               resource_kind: "llm",
               provider: "test_provider",
               sku: "test_sku",
               metered_at: DateTime.add(t_v3, 10, :second),
               authorized_at: t_v3,
               binding_version: 1,
               meter_components: [%{component: :input, meter_unit: :token, quantity: 10}]
             })

    # 5. Real VoiceMetering.authorize_with_decision/1 -> VoiceMetering.charge/1 end-to-end team settlement!
    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO meter_pricing_catalog (
        id, resource_kind, provider, sku, component, meter_unit,
        usd_micros_per_unit, version, effective_at, inserted_at
      ) VALUES
        ('price_voice_r5', 'voice', 'test_voice_p', 'test_voice_s', 'model_seconds', 'second', 10, 1, '2025-01-01T00:00:00Z', now())
      ON CONFLICT DO NOTHING
      """
    )

    assert {:ok, _} =
             TeamWorkspacePools.upsert_member_cap(%{
               repo: BillingCore.Repo,
               member_billing_account_id: member_ba,
               pool_billing_account_id: pool_ba,
               org_id: org_id,
               bft_user_id: "bft_r4_u1",
               comma_user_id: "usr_r4_1",
               workspace_id: "ws_r4_1",
               binding_id: "bind_r5_voice",
               binding_version: 5,
               cap_credits: 5_000,
               actor_user_id: "admin_1",
               at: DateTime.add(now, -60, :second)
             })

    assert {:ok, voice_dec} = BillingCore.VoiceMetering.authorize_with_decision(voice_attrs)
    assert voice_dec.allowed? == true
    assert voice_dec.binding_version == 5
    assert %DateTime{} = voice_dec.authorized_at

    # Suspend member v6 while voice call is in-flight -> end-of-call VoiceMetering.charge/1 settles cleanly!
    assert :ok =
             TeamWorkspacePools.suspend_member_cap(%{
               repo: BillingCore.Repo,
               org_id: org_id,
               bft_user_id: "bft_r4_u1",
               workspace_id: "ws_r4_1",
               binding_id: "bind_r5_voice",
               binding_version: 6,
               at: DateTime.add(now, 10, :second)
             })

    assert {:ok, voice_charge} =
             BillingCore.VoiceMetering.charge(%{
               repo: BillingCore.Repo,
               typed_sink: NoopSink,
               group_id: "grp_r4_1",
               owner_snapshot: voice_attrs.owner_snapshot,
               source_key: "voice:signal:call_r5_1",
               provider: "test_voice_p",
               sku: "test_voice_s",
               metered_at: DateTime.add(now, 15, :second),
               authorized_at: voice_dec.authorized_at,
               binding_version: voice_dec.binding_version,
               components: [%{component: :model_seconds, meter_unit: :second, quantity: 30}]
             })

    assert voice_charge.charged_credits == 300
    assert voice_charge.pool_debit == 300
    assert voice_charge.status == "charged"

    # 6. Real RepoCharges pending write stores JSONB object and survives Day-366 PricingBackfill replay!
    m_future_start = DateTime.add(w_end, 1, :second)
    m_future_end = DateTime.add(m_future_start, 30 * 86_400, :second)
    w_fut_id = insert_window!(org_id, pool_ba, m_future_start, m_future_end)

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO team_workspace_pool_allocations (
        id, org_id, pool_billing_account_id, window_id, provider, payment_key,
        target_seats, delta_credits, status, inserted_at, updated_at
      ) VALUES ('tpa_r6_d366', $1, $2, $3, 'stripe', 'pi_r6_d366', 10, 800000000, 'planned', now(), now())
      """,
      [org_id, pool_ba, w_fut_id]
    )

    assert {:ok, _} =
             TeamWorkspacePools.upsert_member_cap(%{
               repo: BillingCore.Repo,
               member_billing_account_id: member_ba,
               pool_billing_account_id: pool_ba,
               org_id: org_id,
               bft_user_id: "bft_r4_u1",
               comma_user_id: "usr_r4_1",
               workspace_id: "ws_r4_1",
               binding_id: "bind_r6_d366",
               binding_version: 7,
               cap_credits: 5_000,
               actor_user_id: "admin_1",
               at: m_future_start
             })

    assert {:pending, %{status: "pending", source_key: "src_r6_real_d366"}} =
             RepoCharges.charge_meter_event(%{
               repo: BillingCore.Repo,
               billing_account_id: member_ba,
               source_key: "src_r6_real_d366",
               resource_kind: "llm",
               provider: "test_provider",
               sku: "test_sku",
               metered_at: DateTime.add(m_future_start, 10, :second),
               meter_components: [%{component: :input, meter_unit: :token, quantity: 40}]
             })

    assert [["object"]] =
             Ecto.Adapters.SQL.query!(
               BillingCore.Repo,
               "SELECT jsonb_typeof(meter_snapshot) FROM pending_meter_charges WHERE billing_account_id = $1 AND source_key = 'src_r6_real_d366'",
               [member_ba]
             ).rows

    fut_grant =
      insert_pool_grant!(pool_ba, 800_000_000, m_future_start, m_future_end, "grant_r6_d366")

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      "UPDATE team_workspace_pool_allocations SET status = 'active', grant_id = $1 WHERE id = 'tpa_r6_d366'",
      [fut_grant.id]
    )

    assert %{charged_count: 1, pending_count: 0} =
             BillingCore.Metering.PricingBackfill.run(%{
               repo: BillingCore.Repo,
               now: DateTime.add(m_future_start, 366 * 86_400, :second)
             })
  end

  test "two-connection FeeControl FOR SHARE vs suspend_member_cap FOR UPDATE linearizes authorized_at <= version_history.suspended_at" do
    Ecto.Adapters.SQL.Sandbox.checkin(BillingCore.Repo)
    Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, :auto)

    on_exit(fn ->
      cleanup_test_pricing!()
      Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, :manual)
    end)

    org_id = "org_lin_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))
    pool_ba = "ba_team_pool_" <> org_id
    ws_id = "ws_lin_" <> org_id
    member_ba = "ba_team_ws_" <> ws_id
    now = SystemsClock.utc_now() |> DateTime.truncate(:second)
    w_start = DateTime.add(now, -3600, :second)
    w_end = DateTime.add(now, 30 * 86_400, :second)

    seed_test_pricing!()

    assert {:ok, _} =
             TeamWorkspacePools.ensure_pool(org_id, "ba_teams_" <> org_id, repo: BillingCore.Repo)

    _win_id = insert_window!(org_id, pool_ba, w_start, w_end)
    insert_pool_grant!(pool_ba, 100_000, w_start, w_end, "grant_lin_" <> org_id)

    assert {:ok, _} =
             TeamWorkspacePools.upsert_member_cap(%{
               repo: BillingCore.Repo,
               member_billing_account_id: member_ba,
               pool_billing_account_id: pool_ba,
               org_id: org_id,
               bft_user_id: "bft_lin_u1",
               comma_user_id: "usr_lin_1",
               workspace_id: ws_id,
               binding_id: "bind_lin_1",
               binding_version: 1,
               cap_credits: 10_000,
               actor_user_id: "admin_1",
               at: w_start
             })

    parent = self()

    # Conn 1 holds FOR SHARE on member cap, lets Conn 2 enter suspend_member_cap (blocking on FOR UPDATE),
    # executes FeeControl.authorize (succeeds under FOR SHARE), then releases so suspend seals with seal_at >= authorized_at.
    t_holder =
      Task.async(fn ->
        BillingCore.Repo.transaction(fn ->
          Ecto.Adapters.SQL.query!(
            BillingCore.Repo,
            "SELECT member_billing_account_id FROM team_workspace_member_caps WHERE member_billing_account_id = $1 FOR SHARE",
            [member_ba]
          )

          send(parent, :share_locked)

          receive do
            :release_share -> :ok
          end
        end)
      end)

    receive do
      :share_locked -> :ok
    end

    t_suspend =
      Task.async(fn ->
        TeamWorkspacePools.suspend_member_cap(%{
          repo: BillingCore.Repo,
          org_id: org_id,
          bft_user_id: "bft_lin_u1",
          workspace_id: ws_id,
          binding_id: "bind_lin_1",
          binding_version: 2
        })
      end)

    # FeeControl.authorize acquires FOR SHARE concurrently (non-blocking) and gets authorized_at while active!
    assert {:ok, %{allowed?: true, binding_version: 1, authorized_at: %DateTime{} = auth_at}} =
             FeeControl.authorize(%{
               repo: BillingCore.Repo,
               billing_account_id: member_ba,
               resource_kind: :llm,
               action: :start,
               estimated_credits: 1
             })

    send(t_holder.pid, :release_share)
    assert {:ok, :ok} = Task.await(t_holder, :infinity)
    assert :ok = Task.await(t_suspend, :infinity)

    # Delayed settlement using the admitted decision MUST succeed exactly once!
    settle_event = %{
      repo: BillingCore.Repo,
      billing_account_id: member_ba,
      source_key: "src_lin_settle_" <> org_id,
      resource_kind: "llm",
      provider: "test_provider",
      sku: "test_sku",
      metered_at: SystemsClock.utc_now(),
      authorized_at: auth_at,
      binding_version: 1,
      meter_components: [%{component: :input, meter_unit: :token, quantity: 50}]
    }

    assert {:ok, %{charged_credits: 50, idempotent: false}} =
             RepoCharges.charge_meter_event(settle_event)

    assert {:ok, %{charged_credits: 50, idempotent: true}} =
             RepoCharges.charge_meter_event(settle_event)

    # 2. In-place version bump (v1 -> v3 on SAME ws_bump) uses post-lock `seal_at` for v1's history end:
    # Conn 1 holds FOR SHARE while Conn 2 blocks on FOR UPDATE for v3 bump; FeeControl issues v1 decision;
    # Conn 1 releases, v3 seals v1 with seal_at >= auth_at; after v4 suspend, v1 decision settles cleanly!
    ws_bump = "ws_lin_bump_" <> org_id
    m_bump = "ba_team_ws_" <> ws_bump

    assert {:ok, _} =
             TeamWorkspacePools.upsert_member_cap(%{
               repo: BillingCore.Repo,
               member_billing_account_id: m_bump,
               pool_billing_account_id: pool_ba,
               org_id: org_id,
               bft_user_id: "bft_lin_bump_u1",
               comma_user_id: "usr_lin_bump_1",
               workspace_id: ws_bump,
               binding_id: "bind_bump_1",
               binding_version: 1,
               cap_credits: 10_000,
               actor_user_id: "admin_1",
               at: w_start
             })

    t_holder2 =
      Task.async(fn ->
        BillingCore.Repo.transaction(fn ->
          Ecto.Adapters.SQL.query!(
            BillingCore.Repo,
            "SELECT member_billing_account_id FROM team_workspace_member_caps WHERE member_billing_account_id = $1 FOR SHARE",
            [m_bump]
          )

          send(parent, :share_locked_bump)

          receive do
            :release_share_bump -> :ok
          end
        end)
      end)

    receive do
      :share_locked_bump -> :ok
    end

    t_bump =
      Task.async(fn ->
        TeamWorkspacePools.upsert_member_cap(%{
          repo: BillingCore.Repo,
          member_billing_account_id: m_bump,
          pool_billing_account_id: pool_ba,
          org_id: org_id,
          bft_user_id: "bft_lin_bump_u1",
          comma_user_id: "usr_lin_bump_1",
          workspace_id: ws_bump,
          binding_id: "bind_bump_3",
          binding_version: 3,
          cap_credits: 10_000,
          actor_user_id: "admin_1"
        })
      end)

    assert {:ok, %{allowed?: true, binding_version: 1, authorized_at: %DateTime{} = bump_auth_at}} =
             FeeControl.authorize(%{
               repo: BillingCore.Repo,
               billing_account_id: m_bump,
               resource_kind: :llm,
               action: :start,
               estimated_credits: 1
             })

    send(t_holder2.pid, :release_share_bump)
    assert {:ok, :ok} = Task.await(t_holder2, :infinity)
    assert {:ok, %{binding_version: 3, status: "active"}} = Task.await(t_bump, :infinity)

    # Verify v1's sealed suspended_at in version_history is >= bump_auth_at!
    [[vhist]] =
      Ecto.Adapters.SQL.query!(
        BillingCore.Repo,
        "SELECT version_history FROM team_workspace_member_caps WHERE member_billing_account_id = $1",
        [m_bump]
      ).rows

    v1_entry = Enum.find(vhist, &(&1["version"] == 1))
    {:ok, v1_sealed_at, _} = DateTime.from_iso8601(v1_entry["suspended_at"])
    assert DateTime.compare(v1_sealed_at, bump_auth_at) != :lt

    # Suspend v4 and verify the original v1 decision settles cleanly!
    assert :ok =
             TeamWorkspacePools.suspend_member_cap(%{
               repo: BillingCore.Repo,
               org_id: org_id,
               bft_user_id: "bft_lin_bump_u1",
               workspace_id: ws_bump,
               binding_id: "bind_bump_3",
               binding_version: 4
             })

    assert {:ok, %{charged_credits: 60, idempotent: false}} =
             RepoCharges.charge_meter_event(%{
               repo: BillingCore.Repo,
               billing_account_id: m_bump,
               source_key: "src_lin_bump_settle_" <> org_id,
               resource_kind: "llm",
               provider: "test_provider",
               sku: "test_sku",
               metered_at: SystemsClock.utc_now(),
               authorized_at: bump_auth_at,
               binding_version: 1,
               meter_components: [%{component: :input, meter_unit: :token, quantity: 60}]
             })
  end

  test "CFT org account without bridge_platform_unlimited shares ba_team_pool_<org> with Team Workspaces while legacy unlimited org stays isolated until revoked" do
    now = SystemsClock.utc_now() |> DateTime.truncate(:second)
    w_start = DateTime.add(now, -3600, :second)
    w_end = DateTime.add(now, 30 * 86_400, :second)
    seed_test_pricing!()

    # 1. New paid CFT org: ba_teams_<org> (surface: bridge, teams_self_serve: false, NO unlimited grant)
    org_id =
      "org_shared_cft_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

    org_ba = "ba_teams_" <> org_id
    pool_ba = "ba_team_pool_" <> org_id
    ws_id = "ws_shared_cft_" <> org_id
    member_ba = "ba_team_ws_" <> ws_id

    :ok =
      BillingCore.Accounts.ensure_account(%{
        repo: BillingCore.Repo,
        billing_account_id: org_ba,
        surface: "bridge",
        product_owner_type: "organization",
        product_owner_id: org_id
      })

    assert {:ok, _} = TeamWorkspacePools.ensure_pool(org_id, org_ba, repo: BillingCore.Repo)
    _win_id = insert_window!(org_id, pool_ba, w_start, w_end)
    insert_pool_grant!(pool_ba, 1_000, w_start, w_end, "grant_shared_cft_" <> org_id)

    assert {:ok, _} =
             TeamWorkspacePools.upsert_member_cap(%{
               repo: BillingCore.Repo,
               member_billing_account_id: member_ba,
               pool_billing_account_id: pool_ba,
               org_id: org_id,
               bft_user_id: "bft_shared_u1",
               comma_user_id: "usr_shared_1",
               workspace_id: ws_id,
               binding_id: "bind_shared_1",
               binding_version: 1,
               cap_credits: 400,
               actor_user_id: "admin_1",
               at: w_start
             })

    # FeeControl authorizes CFT org account against the shared pool balance (no per-member cap).
    assert {:ok, cft_ok} =
             FeeControl.authorize(%{
               repo: BillingCore.Repo,
               billing_account_id: org_ba,
               resource_kind: :llm,
               action: :start,
               estimated_credits: 700,
               checked_at: now
             })

    assert cft_ok.allowed? == true
    assert cft_ok.entitlement_mode == :metered
    assert cft_ok.balance_snapshot == 1_000
    assert cft_ok.exhaustion_scope == nil

    # CFT charges 600 credits directly from ba_team_pool_<org> (exceeds member cap 400, within pool 1000).
    cft_event = %{
      repo: BillingCore.Repo,
      billing_account_id: org_ba,
      surface: "bridge",
      product_owner_type: "organization",
      product_owner_id: org_id,
      group_id: "group-swarm",
      bft_user_id: "bft_shared_u1",
      source_key: "src_cft_shared_1_" <> org_id,
      resource_kind: "llm",
      provider: "test_provider",
      sku: "test_sku",
      metered_at: now,
      meter_components: [%{component: :input, meter_unit: :token, quantity: 600}]
    }

    assert {:ok, %{charged_credits: 600, pool_debit: 600, balance_after: 400, idempotent: false}} =
             RepoCharges.charge_meter_event(cft_event)

    # Idempotent replay does not double-debit the shared pool.
    assert {:ok, %{charged_credits: 600, balance_after: 400, idempotent: true}} =
             RepoCharges.charge_meter_event(cft_event)

    # Team Workspace member then charges 250 from the same pool -> 150 remaining.
    assert {:ok, %{charged_credits: 250, pool_debit: 250, balance_after: 150, idempotent: false}} =
             RepoCharges.charge_meter_event(%{
               repo: BillingCore.Repo,
               billing_account_id: member_ba,
               group_id: "group-workspace",
               source_key: "src_ws_shared_1_" <> org_id,
               resource_kind: "llm",
               provider: "test_provider",
               sku: "test_sku",
               metered_at: now,
               meter_components: [%{component: :input, meter_unit: :token, quantity: 250}]
             })

    assert [[^org_id, "group-swarm", "bft_shared_u1"]] =
             ledger_attribution(org_ba, cft_event.source_key)

    assert [[^org_id, "group-workspace", "bft_shared_u1"]] =
             ledger_attribution(member_ba, "src_ws_shared_1_" <> org_id)

    # Snapshot accounts for both member (250) and CFT (600) usage against the shared pool.
    assert {:ok, %{pool: snap_pool, members_by_bft_user_id: snap_members}} =
             TeamWorkspacePools.get_org_usage_snapshot(org_id, now, repo: BillingCore.Repo)

    assert snap_pool.granted_credits == 1_000
    assert snap_pool.remaining_credits == 150
    assert snap_pool.used_credits == 850
    assert snap_pool.cft_used_credits == 600
    assert snap_pool.cft_shares_pool == true
    assert snap_members["bft_shared_u1"].used_credits == 250

    assert {:ok, member_summary} =
             TeamWorkspacePools.get_member_summary(member_ba, now, repo: BillingCore.Repo)

    assert member_summary.cft_shares_pool == true
    assert member_summary.pool_remaining_credits == 150
    assert member_summary.effective_remaining_credits == 150

    # When CFT asks for more than remaining pool (150), FeeControl denies with :team_pool_exhausted.
    assert {:ok, cft_denied} =
             FeeControl.authorize(%{
               repo: BillingCore.Repo,
               billing_account_id: org_ba,
               resource_kind: :llm,
               action: :start,
               estimated_credits: 200,
               checked_at: now
             })

    assert cft_denied.allowed? == false
    assert cft_denied.reason == "insufficient_credits"
    assert cft_denied.exhaustion_scope == :team_pool_exhausted
    assert cft_denied.balance_snapshot == 150

    # 2. Legacy CFT org WITH bridge_platform_unlimited stays untouched until manually revoked.
    legacy_org =
      "org_legacy_cft_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

    legacy_ba = "ba_teams_" <> legacy_org
    legacy_pool_ba = "ba_team_pool_" <> legacy_org

    :ok =
      BillingCore.Accounts.ensure_account(%{
        repo: BillingCore.Repo,
        billing_account_id: legacy_ba,
        surface: "bridge",
        product_owner_type: "organization",
        product_owner_id: legacy_org
      })

    assert {:ok, _} =
             TeamWorkspacePools.ensure_pool(legacy_org, legacy_ba, repo: BillingCore.Repo)

    _legacy_win = insert_window!(legacy_org, legacy_pool_ba, w_start, w_end)
    insert_pool_grant!(legacy_pool_ba, 1_000, w_start, w_end, "grant_legacy_cft_" <> legacy_org)

    {:ok, unlimited_grant} =
      Credits.issue_grant(%{
        repo: BillingCore.Repo,
        billing_account_id: legacy_ba,
        credits: 0,
        valid_from: w_start,
        expires_at: DateTime.add(w_end, 365 * 86_400, :second),
        source_type: "default_entitlement",
        source_id: "bridge_platform_unlimited",
        source_event_id: "legacy_unlimited_" <> legacy_org,
        idempotency_key: "test:legacy_unlimited:" <> legacy_org,
        policy_snapshot: %{"usage_credits" => %{"mode" => "unlimited_metered"}}
      })

    assert {:ok, legacy_dec} =
             FeeControl.authorize(%{
               repo: BillingCore.Repo,
               billing_account_id: legacy_ba,
               resource_kind: :llm,
               action: :start,
               estimated_credits: 5_000,
               checked_at: now
             })

    assert legacy_dec.allowed? == true
    assert legacy_dec.reason == "allowed_unlimited"
    assert legacy_dec.entitlement_mode == :unlimited_metered

    assert {:ok, %{status: "unlimited_metered", charged_credits: 0}} =
             RepoCharges.charge_meter_event(%{
               repo: BillingCore.Repo,
               billing_account_id: legacy_ba,
               surface: "bridge",
               product_owner_type: "organization",
               product_owner_id: legacy_org,
               group_id: "group-legacy",
               source_key: "src_legacy_cft_1_" <> legacy_org,
               resource_kind: "llm",
               provider: "test_provider",
               sku: "test_sku",
               metered_at: now,
               meter_components: [%{component: :input, meter_unit: :token, quantity: 300}]
             })

    assert [[^legacy_org, "group-legacy", nil]] =
             ledger_attribution(legacy_ba, "src_legacy_cft_1_" <> legacy_org)

    # Legacy pool stays untouched and reports cft_shares_pool == false.
    assert {:ok, %{pool: legacy_snap}} =
             TeamWorkspacePools.get_org_usage_snapshot(legacy_org, now, repo: BillingCore.Repo)

    assert legacy_snap.remaining_credits == 1_000
    assert legacy_snap.used_credits == 0
    assert legacy_snap.cft_used_credits == 0
    assert legacy_snap.cft_shares_pool == false

    # Manually revoking bridge_platform_unlimited switches the legacy org onto the shared pool.
    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      "UPDATE credit_grants SET status = 'revoked', updated_at = now() WHERE id = $1",
      [unlimited_grant.id]
    )

    assert {:ok, %{pool: switched_snap}} =
             TeamWorkspacePools.get_org_usage_snapshot(legacy_org, now, repo: BillingCore.Repo)

    assert switched_snap.cft_shares_pool == true

    assert {:ok, %{charged_credits: 300, pool_debit: 300, balance_after: 700}} =
             RepoCharges.charge_meter_event(%{
               repo: BillingCore.Repo,
               billing_account_id: legacy_ba,
               surface: "bridge",
               product_owner_type: "organization",
               product_owner_id: legacy_org,
               source_key: "src_legacy_cft_2_" <> legacy_org,
               resource_kind: "llm",
               provider: "test_provider",
               sku: "test_sku",
               metered_at: now,
               meter_components: [%{component: :input, meter_unit: :token, quantity: 300}]
             })
  end

  test "personal charges do not retain organization attribution" do
    account = "ba_personal_usage_audit"

    assert {:ok, _} =
             RepoCharges.charge_meter_event(%{
               billing_account_id: account,
               source_key: "personal-usage",
               resource_kind: "llm",
               provider: "test_provider",
               sku: "test_sku",
               surface: "comma",
               product_owner_type: "workspace",
               product_owner_id: "personal-workspace",
               group_id: "group-personal",
               metered_at: SystemsClock.utc_now(),
               meter_components: [%{component: :input, meter_unit: :token, quantity: 3}]
             })

    assert [[nil, nil, nil]] = ledger_attribution(account, "personal-usage")
  end

  test "a self-serve CFT Swarm and Team Workspace spend prepaid credits with isolated personal billing" do
    repo = BillingCore.Repo
    at = ~U[2026-12-31 23:59:59Z]
    next_month = ~U[2027-01-01 00:00:00Z]
    org_id = "org_payg"
    org_ba = TeamWorkspacePools.org_billing_account_id(org_id)
    pool_ba = TeamWorkspacePools.pool_billing_account_id(org_id)
    member_ba = TeamWorkspacePools.member_billing_account_id("ws_payg")
    personal_ws = "ws_personal_payg"
    personal_ba = "ba_comma_" <> personal_ws

    assert :ok =
             Accounts.ensure_teams_self_serve_account(%{
               repo: repo,
               billing_account_id: org_ba,
               surface: "bridge",
               product_owner_type: "organization",
               product_owner_id: org_id
             })

    cap = %{
      repo: repo,
      member_billing_account_id: member_ba,
      pool_billing_account_id: pool_ba,
      org_id: org_id,
      bft_user_id: "payg_member",
      comma_user_id: "payg_user",
      workspace_id: "ws_payg",
      binding_id: "payg_binding",
      binding_version: 1,
      cap_credits: 100,
      at: at
    }

    assert {:ok, _} = TeamWorkspacePools.upsert_member_cap(cap)

    prepaid = insert_pool_grant!(pool_ba, 1_000, ~U[2026-01-01 00:00:00Z], nil, "prepaid")

    personal_owner = %{
      surface: "comma",
      product_owner_type: "workspace",
      product_owner_id: personal_ws
    }

    assert :ok =
             Accounts.ensure_account(
               Map.merge(personal_owner, %{repo: repo, billing_account_id: personal_ba})
             )

    personal = insert_pool_grant!(personal_ba, 20, ~U[2026-01-01 00:00:00Z], nil, "personal")

    authorize = fn account_id, credits, checked_at ->
      {:ok, decision} =
        FeeControl.authorize(%{
          repo: repo,
          billing_account_id: account_id,
          resource_kind: :llm,
          action: :start,
          estimated_credits: credits,
          checked_at: checked_at
        })

      decision
    end

    charge = fn account_id, source_key, credits, metered_at, owner ->
      RepoCharges.charge_meter_event(
        Map.merge(owner, %{
          repo: repo,
          billing_account_id: account_id,
          source_key: source_key,
          resource_kind: "llm",
          provider: "test_provider",
          sku: "test_sku",
          metered_at: metered_at,
          meter_components: [%{component: :input, meter_unit: :token, quantity: credits}]
        })
      )
    end

    assert %{allowed?: true, balance_snapshot: 1_000} = authorize.(org_ba, 200, at)
    assert %{allowed?: true, balance_snapshot: 100} = authorize.(member_ba, 100, at)
    assert %{allowed?: false, balance_snapshot: 20} = authorize.(personal_ba, 21, at)

    assert {:ok, %{grant_debits: [%{grant_id: personal_grant_id, credits: 10}]}} =
             charge.(personal_ba, "same-source", 10, at, personal_owner)

    assert personal_grant_id == personal.id

    assert {:ok, %{pool_debit: 60, pool_window_id: nil}} =
             charge.(member_ba, "same-source", 60, at, %{group_id: "group_team_workspace"})

    org_owner = %{
      surface: "bridge",
      product_owner_type: "organization",
      product_owner_id: org_id,
      group_id: "group_cft_swarm"
    }

    assert {:ok, %{pool_debit: 200, pool_window_id: nil, balance_after: 740}} =
             charge.(org_ba, "swarm", 200, at, org_owner)

    assert [
             [^personal_ba, nil, nil, nil],
             [^member_ba, ^org_id, "group_team_workspace", "payg_member"],
             [^org_ba, ^org_id, "group_cft_swarm", nil]
           ] =
             repo.query!(
               """
               SELECT billing_account_id, org_id, group_id, bft_user_id
               FROM credit_ledger
               WHERE billing_account_id = ANY($1::text[])
               """,
               [[personal_ba, member_ba, org_ba]]
             ).rows
             |> Enum.sort()

    assert %{allowed?: false, exhaustion_scope: :team_member_cap, balance_snapshot: 40} =
             authorize.(member_ba, 41, at)

    # The member cap gates admission only: without a seat window the pool
    # still pays the whole in-flight tail past the cap (no grace).
    assert {:ok, %{pool_debit: 50, charged_credits: 50, grace_credits: 0, balance_after: 690}} =
             charge.(member_ba, "in-flight-tail", 50, at, %{})

    assert %{allowed?: true, balance_snapshot: 10} = authorize.(personal_ba, 10, at)

    assert {:ok,
            %{
              pool: %{
                window_id: nil,
                cft_shares_pool: true,
                cft_used_credits: 200,
                remaining_credits: 690,
                expiring_credits: 0,
                prepaid_credits: 690,
                active_grants: [%{"id" => prepaid_id}]
              },
              members_by_bft_user_id: %{
                "payg_member" => %{used_credits: 110, effective_remaining_credits: 0}
              }
            }} = TeamWorkspacePools.get_org_usage_snapshot(org_id, at, repo: repo)

    assert prepaid_id == prepaid.id

    assert {:ok, %{used_credits: 110, pool_remaining_credits: 690, cft_shares_pool: true}} =
             TeamWorkspacePools.get_member_summary(member_ba, at, repo: repo)

    rebound_ba = TeamWorkspacePools.member_billing_account_id("ws_payg_rebound")

    assert {:ok, _} =
             TeamWorkspacePools.upsert_member_cap(%{
               cap
               | member_billing_account_id: rebound_ba,
                 workspace_id: "ws_payg_rebound",
                 binding_version: 2
             })

    assert %{allowed?: false, exhaustion_scope: :team_member_cap} = authorize.(rebound_ba, 1, at)
    assert %{allowed?: true, balance_snapshot: 100} = authorize.(rebound_ba, 100, next_month)

    expires_at = ~U[2027-02-01 00:00:00Z]
    window_id = insert_window!(org_id, pool_ba, next_month, expires_at)
    expiring = insert_pool_grant!(pool_ba, 80, next_month, expires_at, "monthly")

    assert {:ok, %{pool_window_id: ^window_id, grace_credits: 0, grant_debits: debits}} =
             charge.(org_ba, "fifo-spillover", 100, next_month, org_owner)

    assert debits == [%{grant_id: expiring.id, credits: 80}, %{grant_id: prepaid.id, credits: 20}]
    assert %{allowed?: true, balance_snapshot: 100} = authorize.(rebound_ba, 100, next_month)

    assert {:ok, %{pool: %{remaining_credits: 670, used_credits: 100, cft_used_credits: 100}}} =
             TeamWorkspacePools.get_org_usage_snapshot(org_id, next_month, repo: repo)
  end

  test "charges spend prepaid grants with the same priority in valid_from order" do
    repo = BillingCore.Repo
    org_id = "org_prepaid_fifo"
    org_ba = TeamWorkspacePools.org_billing_account_id(org_id)

    owner = %{
      repo: repo,
      billing_account_id: org_ba,
      surface: "bridge",
      product_owner_type: "organization",
      product_owner_id: org_id
    }

    assert :ok = Accounts.ensure_teams_self_serve_account(owner)
    assert {:ok, pool} = TeamWorkspacePools.ensure_pool(org_id, org_ba, repo: repo)

    for {id, valid_from} <- [
          {"grant_zzz", ~U[2026-12-01 00:00:00Z]},
          {"grant_aaa", ~U[2026-12-02 00:00:00Z]}
        ] do
      assert {:ok, _} =
               Credits.issue_grant(%{
                 repo: repo,
                 id: id,
                 billing_account_id: pool.pool_billing_account_id,
                 credits: 100,
                 valid_from: valid_from,
                 expires_at: nil,
                 priority: 0,
                 source_type: "team_workspace_pool",
                 source_id: id,
                 source_event_id: id,
                 idempotency_key: id
               })
    end

    assert {:ok, %{grant_debits: [%{grant_id: "grant_zzz", credits: 35}]}} =
             RepoCharges.charge_meter_event(
               Map.merge(owner, %{
                 source_key: "prepaid-fifo",
                 resource_kind: "llm",
                 provider: "test_provider",
                 sku: "test_sku",
                 metered_at: ~U[2026-12-03 00:00:00Z],
                 meter_components: [%{component: :input, meter_unit: :token, quantity: 35}]
               })
             )
  end

  test "Team Workspace and CFT admission apply the shared grant multiplier to pool and cap credits" do
    repo = BillingCore.Repo
    at = ~U[2026-12-30 00:00:00Z]
    org_id = "org_discount_power"
    org_ba = "bridge-ba-org-discount-power"
    workspace = "ws_discount_power"
    member_ba = TeamWorkspacePools.member_billing_account_id(workspace)
    pool_ba = TeamWorkspacePools.pool_billing_account_id(org_id)

    assert :ok =
             Accounts.ensure_account(%{
               repo: repo,
               billing_account_id: org_ba,
               surface: "bridge",
               product_owner_type: "organization",
               product_owner_id: org_id
             })

    assert {:ok, _} = TeamWorkspacePools.ensure_pool(org_id, org_ba, repo: repo)

    set_cap = fn cap ->
      TeamWorkspacePools.upsert_member_cap(%{
        repo: repo,
        member_billing_account_id: member_ba,
        pool_billing_account_id: pool_ba,
        org_id: org_id,
        bft_user_id: "member",
        comma_user_id: "comma-member",
        workspace_id: workspace,
        binding_id: "member-binding",
        binding_version: 1,
        cap_credits: cap,
        at: at
      })
    end

    assert {:ok, _} = set_cap.(2_000)

    assert {:ok, _} =
             Credits.issue_grant(%{
               repo: repo,
               billing_account_id: pool_ba,
               credits: 800,
               valid_from: DateTime.add(at, -60),
               source_type: "team_workspace_pool",
               source_id: "discount-power",
               source_event_id: "discount-power",
               idempotency_key: "discount-power",
               policy_snapshot: %{
                 "usage_credits" => %{"credit_multipliers" => %{"llm:discount-model" => "0.8"}}
               }
             })

    authorize = fn account, estimate ->
      FeeControl.authorize(%{
        repo: repo,
        billing_account_id: account,
        resource_kind: :llm,
        sku: "discount-model",
        estimated_credits: estimate,
        checked_at: at
      })
    end

    for account <- [member_ba, org_ba] do
      assert {:ok, %{allowed?: true, balance_snapshot: 800}} = authorize.(account, 1_000)

      assert {:ok, %{allowed?: false, exhaustion_scope: :team_pool_exhausted}} =
               authorize.(account, 1_001)
    end

    assert {:ok, _} =
             TeamWorkspacePools.update_member_cap(org_id, "member",
               repo: repo,
               cap_credits: 80,
               at: at
             )

    assert {:ok, %{allowed?: true, balance_snapshot: 80}} = authorize.(member_ba, 100)

    assert {:ok, %{allowed?: false, exhaustion_scope: :team_member_cap}} =
             authorize.(member_ba, 101)

    repo.query!(
      "UPDATE team_workspace_pools SET daily_spend_cap_credits = 80 WHERE org_id = $1",
      [org_id]
    )

    assert {:ok, %{allowed?: true}} = authorize.(org_ba, 100)

    assert {:ok,
            %{
              allowed?: false,
              exhaustion_scope: :org_spend_cap_exceeded,
              cap_remaining_credits: 80
            }} =
             authorize.(org_ba, 101)
  end

  test "organization caps share UTC windows across the Team Workspace and its CFT Swarm" do
    repo = BillingCore.Repo
    at = ~U[2026-12-30 23:59:59Z]
    tomorrow = ~U[2026-12-31 00:00:00Z]
    next_month = ~U[2027-01-01 00:00:00Z]
    org_id = "org_spend_cap"
    org_ba = "bridge-ba-org-spend-cap"
    workspace = "ws_org_spend_cap"
    member_ba = TeamWorkspacePools.member_billing_account_id(workspace)
    pool_ba = TeamWorkspacePools.pool_billing_account_id(org_id)

    assert :ok =
             Accounts.ensure_account(%{
               repo: repo,
               billing_account_id: org_ba,
               surface: "bridge",
               product_owner_type: "organization",
               product_owner_id: org_id
             })

    assert {:ok, _} = TeamWorkspacePools.ensure_pool(org_id, org_ba, repo: repo)

    assert {:ok, _} =
             TeamWorkspacePools.upsert_member_cap(%{
               repo: repo,
               member_billing_account_id: member_ba,
               pool_billing_account_id: pool_ba,
               org_id: org_id,
               bft_user_id: "lin",
               comma_user_id: "lin-comma",
               workspace_id: workspace,
               binding_id: "lin-binding",
               binding_version: 1,
               cap_credits: 5_000,
               at: at
             })

    insert_pool_grant!(pool_ba, 5_000, ~U[2026-12-01 00:00:00Z], nil, "spend-cap-prepaid")

    authorize = fn account_id, estimate, now ->
      {:ok, decision} =
        FeeControl.authorize(%{
          repo: repo,
          billing_account_id: account_id,
          resource_kind: :llm,
          action: :start,
          estimated_credits: estimate,
          checked_at: now
        })

      decision
    end

    for {id, amount} <- [{member_ba, 60}, {org_ba, 10}] do
      assert {:ok, %{charged_credits: ^amount}} =
               RepoCharges.charge_meter_event(%{
                 repo: repo,
                 billing_account_id: id,
                 surface: "bridge",
                 product_owner_type: "organization",
                 product_owner_id: org_id,
                 source_key: "org-spend-cap-charge",
                 resource_kind: "llm",
                 provider: "test_provider",
                 sku: "test_sku",
                 metered_at: at,
                 meter_components: [%{component: :input, meter_unit: :token, quantity: amount}]
               })
    end

    # The Swarm's historical row predates ledger attribution.
    repo.query!(
      """
      INSERT INTO credit_ledger (
        id, billing_account_id, source_key, resource_kind, provider, sku,
        pricing_components, calculated_credits, charged_credits, grace_credits,
        balance_after, status, inserted_at
      ) VALUES (
        'org-cap-historical', $1, 'org-cap-historical', 'llm', 'test_provider', 'test_sku',
        '{}', 10, 10, 0, 0, 'charged', $2
      )
      """,
      [org_ba, at]
    )

    assert %{allowed?: true} = authorize.(org_ba, 500, at)
    assert %{allowed?: true} = authorize.(member_ba, 500, at)

    assert {:ok, _} =
             BillingCore.OrgBillingControls.update(org_id, %{
               "daily_spend_cap_credits" => 100,
               "monthly_spend_cap_credits" => 150
             })

    assert %{daily_used_credits: 80, monthly_used_credits: 80} =
             TeamWorkspacePools.org_period_spend(repo, org_id, at)

    for account <- [org_ba, member_ba] do
      assert %{allowed?: true} = authorize.(account, 20, at)

      assert %{
               allowed?: false,
               exhaustion_scope: :org_spend_cap_exceeded,
               cap_period: :daily,
               cap_remaining_credits: 20
             } = authorize.(account, 21, at)

      assert %{allowed?: true} = authorize.(account, 70, tomorrow)

      assert %{
               allowed?: false,
               exhaustion_scope: :org_spend_cap_exceeded,
               cap_period: :monthly,
               cap_remaining_credits: 70
             } = authorize.(account, 71, tomorrow)

      assert %{allowed?: true} = authorize.(account, 100, next_month)
    end

    assert {:ok, _} =
             BillingCore.OrgBillingControls.update(org_id, %{"daily_spend_cap_credits" => 80})

    # A used-up cap stops paid calls but not a confirmed free (0-credit) call.
    # Old behavior: `remaining == 0` refused the free call too.
    for account <- [org_ba, member_ba] do
      assert %{allowed?: true, exhaustion_scope: nil} = authorize.(account, 0, at)

      assert %{
               allowed?: false,
               exhaustion_scope: :org_spend_cap_exceeded,
               cap_period: :daily,
               cap_remaining_credits: 0
             } = authorize.(account, 1, at)
    end

    # LLMMetering prices an unpriced paid call at 1 credit, so it cannot pass
    # a used-up cap as free. It checks the cap now, so use up today's cap.
    repo.query!(
      """
      INSERT INTO credit_ledger (
        id, billing_account_id, source_key, resource_kind, provider, sku,
        pricing_components, calculated_credits, charged_credits, grace_credits,
        balance_after, status, inserted_at
      ) VALUES (
        'org-cap-today', $1, 'org-cap-today', 'llm', 'test_provider', 'test_sku',
        '{}', 80, 80, 0, 0, 'charged', $2
      )
      """,
      [org_ba, SystemsClock.utc_now()]
    )

    assert {:error, {:billing_unavailable, %{exhaustion_scope: :org_spend_cap_exceeded}}} =
             LLMMetering.before_llm_call(%{
               repo: repo,
               billing_account_id: org_ba,
               provider: "openrouter",
               model: "openrouter/paid-model"
             })

    # A suspended member stays refused even for a free call.
    assert :ok =
             TeamWorkspacePools.suspend_member_cap(%{
               repo: repo,
               org_id: org_id,
               bft_user_id: "lin",
               workspace_id: workspace,
               binding_id: "lin-binding",
               binding_version: 2,
               at: at
             })

    assert %{allowed?: false, reason: "account_inactive"} = authorize.(member_ba, 0, at)

    assert :ok =
             LLMMetering.before_llm_call(%{
               repo: repo,
               billing_account_id: org_ba,
               tenant_account_pool: true,
               provider: "openrouter",
               estimated_credits: 10_000
             })
  end

  defp ledger_attribution(account, source_key) do
    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      SELECT org_id, group_id, bft_user_id
      FROM credit_ledger WHERE billing_account_id = $1 AND source_key = $2
      """,
      [account, source_key]
    ).rows
  end

  test "an empty org pool whose month grant is planned but not yet given is not decided; a member cap is" do
    now = SystemsClock.utc_now() |> DateTime.truncate(:second)
    # The month turned 30 s ago: the old grant expired and the new one waits for the scheduler.
    m1_start = DateTime.add(now, -30 * 86_400 - 30, :second)
    m2_start = DateTime.add(now, -30, :second)
    m2_end = DateTime.add(m2_start, 30 * 86_400, :second)
    org_id = "org_turn_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))
    org_ba = "ba_teams_" <> org_id
    pool_ba = "ba_team_pool_" <> org_id
    member_ba = "ba_team_ws_ws_turn_" <> org_id

    :ok =
      Accounts.ensure_account(%{
        repo: BillingCore.Repo,
        billing_account_id: org_ba,
        surface: "bridge",
        product_owner_type: "organization",
        product_owner_id: org_id
      })

    assert {:ok, _} = TeamWorkspacePools.ensure_pool(org_id, org_ba, repo: BillingCore.Repo)
    _w1 = insert_window!(org_id, pool_ba, m1_start, m2_start)
    insert_pool_grant!(pool_ba, 1_000, m1_start, m2_start, "grant_turn_m1_" <> org_id)
    w2 = insert_window!(org_id, pool_ba, m2_start, m2_end)

    assert {:ok, _} =
             TeamWorkspacePools.upsert_member_cap(%{
               repo: BillingCore.Repo,
               member_billing_account_id: member_ba,
               pool_billing_account_id: pool_ba,
               org_id: org_id,
               bft_user_id: "bft_turn_u1",
               comma_user_id: "usr_turn_1",
               workspace_id: "ws_turn_" <> org_id,
               binding_id: "bind_turn_1",
               binding_version: 1,
               cap_credits: 400,
               actor_user_id: "admin_1",
               at: m1_start
             })

    authorize = fn account ->
      {:ok, decision} =
        FeeControl.authorize(%{
          repo: BillingCore.Repo,
          billing_account_id: account,
          resource_kind: :vm,
          action: :start,
          estimated_credits: 1,
          checked_at: now
        })

      decision
    end

    # Without a planned grant an empty pool is refused, decided.
    for account <- [org_ba, member_ba] do
      assert %{allowed?: false, reason: "insufficient_credits", grant_pending: false} =
               authorize.(account)
    end

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO team_workspace_pool_allocations (
        id, org_id, pool_billing_account_id, window_id, provider, payment_key,
        target_seats, delta_credits, status, inserted_at, updated_at
      ) VALUES ($1, $2, $3, $4, 'manual', $5, 10, 1000, 'planned', now(), now())
      """,
      ["tpa_turn_" <> org_id, org_id, pool_ba, w2, "manual_turn_" <> org_id]
    )

    # A member whose own cap is used up waits for nothing.
    assert {:ok, _} =
             TeamWorkspacePools.upsert_member_cap(%{
               repo: BillingCore.Repo,
               member_billing_account_id: member_ba,
               pool_billing_account_id: pool_ba,
               org_id: org_id,
               bft_user_id: "bft_turn_u1",
               comma_user_id: "usr_turn_1",
               workspace_id: "ws_turn_" <> org_id,
               binding_id: "bind_turn_1",
               binding_version: 2,
               cap_credits: 0,
               actor_user_id: "admin_1",
               at: now
             })

    assert %{allowed?: false, grant_pending: false, exhaustion_scope: :team_member_cap} =
             authorize.(member_ba)

    assert {:ok, _} =
             TeamWorkspacePools.upsert_member_cap(%{
               repo: BillingCore.Repo,
               member_billing_account_id: member_ba,
               pool_billing_account_id: pool_ba,
               org_id: org_id,
               bft_user_id: "bft_turn_u1",
               comma_user_id: "usr_turn_1",
               workspace_id: "ws_turn_" <> org_id,
               binding_id: "bind_turn_1",
               binding_version: 3,
               cap_credits: 400,
               actor_user_id: "admin_1",
               at: now
             })

    # Other callers still read a refusal; the grant waits.
    for account <- [org_ba, member_ba] do
      assert %{
               allowed?: false,
               reason: "insufficient_credits",
               exhaustion_scope: :team_pool_exhausted,
               grant_pending: true
             } = authorize.(account)
    end

    # Once granted, the pool pays again.
    insert_pool_grant!(pool_ba, 1_000, m2_start, m2_end, "grant_turn_m2_" <> org_id)

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      "UPDATE team_workspace_pool_allocations SET status = 'active' WHERE id = $1",
      ["tpa_turn_" <> org_id]
    )

    for account <- [org_ba, member_ba] do
      assert %{allowed?: true, grant_pending: false} = authorize.(account)
    end

    # A member's own cap is decided whatever the pool waits for.
    assert {:ok, _} =
             TeamWorkspacePools.upsert_member_cap(%{
               repo: BillingCore.Repo,
               member_billing_account_id: member_ba,
               pool_billing_account_id: pool_ba,
               org_id: org_id,
               bft_user_id: "bft_turn_u1",
               comma_user_id: "usr_turn_1",
               workspace_id: "ws_turn_" <> org_id,
               binding_id: "bind_turn_1",
               binding_version: 4,
               cap_credits: 0,
               actor_user_id: "admin_1",
               at: now
             })

    assert %{allowed?: false, exhaustion_scope: :team_member_cap, grant_pending: false} =
             authorize.(member_ba)
  end

  defmodule GrantBetweenReads do
    @moduledoc """
    The SQL runner of a fee check during which the month grant lands: just
    before the check reads whether a grant is planned, the scheduler gives it.
    """
    def query!(repo, sql, params) do
      grant = SystemsRuntime.get_env(:billing_core, :test_grant_between_reads)

      if String.contains?(sql, "a.status = 'planned'") and is_function(grant, 0) do
        SystemsRuntime.delete_env(:billing_core, :test_grant_between_reads)
        grant.()
      end

      Ecto.Adapters.SQL.query!(repo, sql, params)
    end
  end

  test "a month grant given between the balance read and the planned read is paid from, not refused" do
    now = SystemsClock.utc_now() |> DateTime.truncate(:second)
    start = DateTime.add(now, -30, :second)
    finish = DateTime.add(start, 30 * 86_400, :second)
    org_id = "org_race_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))
    org_ba = "ba_teams_" <> org_id
    pool_ba = "ba_team_pool_" <> org_id

    :ok =
      Accounts.ensure_account(%{
        repo: BillingCore.Repo,
        billing_account_id: org_ba,
        surface: "bridge",
        product_owner_type: "organization",
        product_owner_id: org_id
      })

    assert {:ok, _} = TeamWorkspacePools.ensure_pool(org_id, org_ba, repo: BillingCore.Repo)
    window = insert_window!(org_id, pool_ba, start, finish)

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO team_workspace_pool_allocations (
        id, org_id, pool_billing_account_id, window_id, provider, payment_key,
        target_seats, delta_credits, status, inserted_at, updated_at
      ) VALUES ($1, $2, $3, $4, 'manual', $1, 10, 1000, 'planned', now(), now())
      """,
      ["tpa_race_" <> org_id, org_id, pool_ba, window]
    )

    SystemsRuntime.put_env(:billing_core, :test_grant_between_reads, fn ->
      insert_pool_grant!(pool_ba, 1_000, start, finish, "grant_race_" <> org_id)

      Ecto.Adapters.SQL.query!(
        BillingCore.Repo,
        "UPDATE team_workspace_pool_allocations SET status = 'active' WHERE id = $1",
        ["tpa_race_" <> org_id]
      )
    end)

    on_exit(fn -> SystemsRuntime.delete_env(:billing_core, :test_grant_between_reads) end)

    assert {:ok, %{allowed?: true, grant_pending: false, balance_snapshot: 1_000}} =
             FeeControl.authorize(%{
               repo: BillingCore.Repo,
               sql_runner: GrantBetweenReads,
               billing_account_id: org_ba,
               resource_kind: :vm,
               action: :start,
               estimated_credits: 1,
               checked_at: now
             })
  end

  defp seed_test_pricing! do
    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO meter_pricing_catalog (
        id, resource_kind, provider, sku, component, meter_unit,
        usd_micros_per_unit, version, effective_at, inserted_at
      ) VALUES
        ('price_test_llm', 'llm', 'test_provider', 'test_sku', 'input', 'token', 1, 1, '2026-01-01T00:00:00Z', now()),
        ('price_test_vm', 'vm', 'test_vm_provider', 'test_vm_sku', 'runtime', 'second', 1, 1, '2026-01-01T00:00:00Z', now())
      ON CONFLICT DO NOTHING
      """
    )
  end

  defp cleanup_test_pricing! do
    BillingCore.Repo.transaction(fn ->
      Ecto.Adapters.SQL.query!(BillingCore.Repo, "SET LOCAL session_replication_role = 'replica'")

      Ecto.Adapters.SQL.query!(
        BillingCore.Repo,
        "DELETE FROM meter_pricing_catalog WHERE id IN ('price_test_llm', 'price_test_vm')"
      )
    end)
  end

  defp insert_window!(org_id, pool_ba, p_start, p_end) do
    win_id = "tpw_test_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO team_workspace_pool_windows (
        id, org_id, pool_billing_account_id, window_index, period_start, period_end, inserted_at
      ) VALUES ($1, $2, $3, 0, $4, $5, now())
      """,
      [win_id, org_id, pool_ba, p_start, p_end]
    )

    win_id
  end

  defp insert_pool_grant!(pool_ba, credits, valid_from, expires_at, key) do
    {:ok, grant} =
      Credits.issue_grant(%{
        repo: BillingCore.Repo,
        billing_account_id: pool_ba,
        credits: credits,
        valid_from: valid_from,
        expires_at: expires_at,
        source_type: "team_workspace_pool",
        source_id: key,
        source_event_id: key,
        idempotency_key: "test:" <> key,
        metadata: %{"team_workspace_pool_test" => true}
      })

    grant
  end
end
