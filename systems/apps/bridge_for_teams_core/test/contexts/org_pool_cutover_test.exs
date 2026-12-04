defmodule BridgeForTeams.OrgPoolCutoverTest do
  use BridgeForTeams.DataCase, async: false

  alias BillingCommerce.TeamWorkspacePool
  alias BillingCore.{Credits, TeamWorkspacePools}
  alias BridgeForTeams.{Billing, OrgPoolCutover, Orgs}
  alias Mix.Tasks.Cue.OrgPoolCutover, as: CutoverTask

  test "defaults to read-only inventory with balances and reports both exclusion lists" do
    org = legacy_org("acme")
    excluded_slug = legacy_org("acme-slug")
    excluded_id = legacy_org("acme-id")
    {:ok, _grant} = top_up(org, 80, "fixture")
    {:ok, pool} = TeamWorkspacePools.ensure_pool(org.id, org.billing_account_id)
    {:ok, _grant} = grant(pool.pool_billing_account_id, 35, 3600, "seat-credits")

    {selection, opts} =
      CutoverTask.parse!([
        "--exclude-slugs",
        excluded_slug.slug,
        "--exclude-org-ids",
        excluded_id.id
      ])

    assert {:ok, %{mode: :dry_run, counts: %{eligible: 1, skipped: 2}, results: results}} =
             OrgPoolCutover.run(selection, opts)

    assert %{status: :eligible, before: %{pool: %{prepaid_credits: 80, expiring_credits: 35}}} =
             Enum.find(results, &(&1.org_id == org.id))

    for excluded <- [excluded_slug, excluded_id] do
      assert %{status: :skipped, reason: :excluded, before: %{pool: nil}} =
               Enum.find(results, &(&1.org_id == excluded.id))

      assert %{status: :skipped, reason: :excluded} =
               apply_to(excluded, exclude_org_ids: [excluded.id], seed_prepaid_credits: 10)
    end

    for legacy <- [org, excluded_slug, excluded_id] do
      assert {:ok, %{entitlement_mode: "unlimited_metered"}} =
               Billing.org_billing_summary(legacy.id)
    end
  end

  test "requires a nonempty bulk exclusion list or an explicit organization before apply" do
    for args <- [
          ["--apply"],
          ["--apply", "--all-eligible", "--exclude-slugs", ", "],
          ["--apply", "--dry-run", "--slug", "acme"],
          ["--apply", "--slug", "acme", "--all-eligible"],
          ["--seed-prepaid-credits", "30"],
          ["--apply", "--slug", "acme", "--seed-prepaid-credits", "0"]
        ] do
      assert_raise Mix.Error, fn -> CutoverTask.parse!(args) end
    end
  end

  test "marks unsupported billing account identities as skipped in the inventory" do
    org = legacy_org("acme", account: "custom-org-billing-account")

    assert {:ok, %{results: [%{status: :skipped, reason: :unsupported_billing_account}]}} =
             OrgPoolCutover.run({:slug, org.slug}, mode: :dry_run)
  end

  test "leaves the legacy grant in effect when the pool has no current balance" do
    org = legacy_org("acme")
    id = org.id

    assert %{status: :skipped, reason: :zero_balance, before: %{pool: nil}} = apply_to(org)

    assert [] =
             BillingCore.Repo.query!(
               "SELECT org_id FROM team_workspace_pools WHERE org_id = $1",
               [id]
             ).rows

    {:ok, pool} = TeamWorkspacePools.ensure_pool(id, org.billing_account_id)
    {:ok, _grant} = grant(pool.pool_billing_account_id, 100, -1, "expired")

    assert %{status: :skipped, reason: :zero_balance, before: %{pool: %{expiring_credits: 0}}} =
             apply_to(org)

    assert {:ok, %{entitlement_mode: "unlimited_metered"}} = Billing.org_billing_summary(id)

    assert %{status: :switched, after: %{current_credits: 0, cft_shares_pool: true}} =
             apply_to(org, allow_zero_balance: true)
  end

  test "aligns an old pool to its actual legacy account and cuts over with existing credits" do
    org = legacy_org("acme")
    org_account = org.billing_account_id
    assert "bridge-ba-" <> _ = org_account

    assert {:ok, pool} =
             TeamWorkspacePools.ensure_pool(
               org.id,
               TeamWorkspacePools.org_billing_account_id(org.id)
             )

    {:ok, _grant} = top_up(org, 100, "existing")

    # An older issuer recorded the pool on the `ba_teams_<org>` placeholder.
    BillingCore.Repo.query!(
      "UPDATE team_workspace_pools SET org_billing_account_id = $2 WHERE org_id = $1",
      [org.id, TeamWorkspacePools.org_billing_account_id(org.id)]
    )

    assert %{
             status: :switched,
             before: %{entitlement_mode: "unlimited_metered", pool: %{prepaid_credits: 100}},
             after: %{entitlement_mode: "metered", cft_shares_pool: true, current_credits: 100},
             revoked_grant_ids: [legacy_grant_id]
           } = apply_to(org)

    assert {:ok, %{active_grants: [%{remaining_credits: 100}], billing_account_id: ^org_account}} =
             Billing.org_billing_summary(org.id)

    assert [[^org_account]] =
             BillingCore.Repo.query!(
               "SELECT org_billing_account_id FROM team_workspace_pools WHERE pool_billing_account_id = $1",
               [pool.pool_billing_account_id]
             ).rows

    assert [["revoked"]] =
             BillingCore.Repo.query!("SELECT status FROM credit_grants WHERE id = $1", [
               legacy_grant_id
             ]).rows
  end

  test "seeds a canonical account once and skips after successful verification" do
    org_id = "00000000-0000-4000-8000-000000000099"

    org =
      legacy_org("acme", id: org_id, account: TeamWorkspacePools.org_billing_account_id(org_id))

    key = "cutover:#{org_id}"
    {:ok, %{id: prepaid_grant_id}} = top_up(org, 70, key)

    assert %{
             status: :switched,
             seed: %{id: ^prepaid_grant_id, idempotent: true},
             after: %{cft_shares_pool: true, prepaid_credits: 70}
           } = apply_to(org, seed_prepaid_credits: 80)

    assert %{status: :skipped, reason: :no_active_legacy_grant} =
             apply_to(org, seed_prepaid_credits: 80)

    assert {:ok, %{entitlement_mode: "metered", active_grants: [%{id: ^prepaid_grant_id}]}} =
             Billing.org_billing_summary(org_id)
  end

  test "applies a first transition seed to a legacy account" do
    org = legacy_org("acme")

    assert %{status: :switched, seed: %{idempotent: false}, after: %{prepaid_credits: 100}} =
             apply_to(org, seed_prepaid_credits: 100)
  end

  test "preserves a separate unlimited contract and the legacy grant" do
    org = legacy_org("acme")
    at = SystemsClock.utc_now()

    {:ok, _grant} =
      Credits.issue_grant(%{
        repo: BillingCore.Repo,
        billing_account_id: org.billing_account_id,
        credits: 0,
        policy_snapshot: %{"usage_credits" => %{"mode" => "unlimited_metered"}},
        idempotency_key: "unlimited-contract",
        source_type: "manual_contract",
        source_id: "unlimited-contract",
        valid_from: DateTime.add(at, -60),
        expires_at: DateTime.add(at, 3600),
        now: at
      })

    assert %{status: :skipped, reason: :other_unlimited_grant} =
             apply_to(org, seed_prepaid_credits: 10)

    assert {:ok, %{entitlement_mode: "unlimited_metered", active_grants: [_, _]}} =
             Billing.org_billing_summary(org.id)
  end

  defp legacy_org(prefix, opts \\ []) do
    slug = "#{prefix}-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    attrs = %{name: "Acme", slug: slug, billing_account_id: opts[:account]}
    {:ok, org} = Orgs.create_org(attrs, Keyword.take(opts, [:id]))
    org
  end

  defp apply_to(org, opts \\ []) do
    {:ok, %{results: [result]}} = OrgPoolCutover.run({:org_id, org.id}, [mode: :apply] ++ opts)
    result
  end

  defp top_up(org, credits, key) do
    TeamWorkspacePool.issue_prepaid_topup_grant(%{
      org_id: org.id,
      credits: credits,
      idempotency_key: key
    })
  end

  defp grant(account, credits, expires_in, key) do
    at = SystemsClock.utc_now()

    Credits.issue_grant(%{
      repo: BillingCore.Repo,
      billing_account_id: account,
      credits: credits,
      idempotency_key: key,
      source_type: "test",
      source_id: key,
      valid_from: DateTime.add(at, -60),
      expires_at: DateTime.add(at, expires_in),
      now: at
    })
  end
end
