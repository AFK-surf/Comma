defmodule BridgeForTeams.SelfServeBillingTierTest do
  use BridgeForTeams.DataCase, async: false

  alias BillingCommerce.TeamWorkspacePool
  alias BillingCore.{FeeControl, TeamsAccess, TeamWorkspacePools}
  alias BillingCore.FeeControl.Request
  alias BridgeForTeams.{Accounts, Memberships, Orgs}

  test "a self-serve Organization starts at zero and cannot spend CFT platform credits" do
    {:ok, self_serve} =
      Orgs.create_org(%{name: "Self Serve", slug: "self-serve-#{uniq()}"},
        billing_tier: :self_serve
      )

    {:ok, unmanaged} = Orgs.create_org(%{name: "Invited", slug: "invited-#{uniq()}"})

    assert self_serve.billing_account_id == "ba_teams_" <> self_serve.id

    assert self_serve.billing_account_id ==
             TeamWorkspacePools.org_billing_account_id(self_serve.id)

    assert account_tier(self_serve.billing_account_id) == [
             false,
             true,
             "organization",
             self_serve.id
           ]

    assert grant_count(self_serve.billing_account_id) == 0

    assert {:ok, :self_serve} = TeamsAccess.check(self_serve.billing_account_id)
    assert {:ok, :unmanaged} = TeamsAccess.check(unmanaged.billing_account_id)

    # The same request that `BridgeForTeams.Agents` sends before a platform-paid Swarm turn.
    denied = cft_platform_fee(self_serve)
    assert denied.allowed? == false
    assert denied.reason == "insufficient_credits"
    assert denied.balance_snapshot == 0

    allowed = cft_platform_fee(unmanaged)
    assert allowed.allowed? == true
    assert allowed.reason == "allowed_unlimited"

    # Directory admission does not need seats: admins can still add members.
    {:ok, user} = Accounts.create_user(%{email: "member-#{uniq()}@example.com"})
    assert {:ok, _membership} = Memberships.put_org_member(self_serve.id, user.id, "member")
  end

  test "a self-serve Team Workspace fails closed until an operator opens a manual pool" do
    {:ok, org} =
      Orgs.create_org(%{name: "Pool Org", slug: "pool-org-#{uniq()}"}, billing_tier: :self_serve)

    now = SystemsClock.utc_now() |> DateTime.truncate(:second)
    member_ba = TeamWorkspacePools.member_billing_account_id("ws_self_serve_#{uniq()}")

    assert {:ok, pool} = TeamWorkspacePools.ensure_pool(org.id, org.billing_account_id)
    assert pool.org_billing_account_id == org.billing_account_id

    assert {:ok, _cap} =
             TeamWorkspacePools.upsert_member_cap(%{
               member_billing_account_id: member_ba,
               pool_billing_account_id: pool.pool_billing_account_id,
               org_id: org.id,
               bft_user_id: "bft_self_serve_u1",
               comma_user_id: "usr_self_serve_u1",
               workspace_id: String.replace_prefix(member_ba, "ba_team_ws_", ""),
               binding_id: "bind_self_serve_u1",
               binding_version: 1,
               cap_credits: nil,
               actor_user_id: "admin_1",
               at: now
             })

    # Paid-seat backfill does not fund an unpaid self-serve Organization.
    assert {:ok, %{orgs_processed: 0, cycles_processed: 0}} =
             TeamWorkspacePool.backfill_active_orgs(%{org_id: org.id, at: now})

    exhausted = team_workspace_fee(member_ba, now)
    assert exhausted.allowed? == false
    assert exhausted.reason == "insufficient_credits"
    assert exhausted.exhaustion_scope == :team_pool_exhausted

    assert {:ok, %{status: "active"}} =
             TeamWorkspacePool.grant_manual_pool(%{
               org_id: org.id,
               credits: 500_000_000,
               valid_from: DateTime.add(now, -60, :second),
               expires_at: DateTime.shift(now, month: 1),
               manual_ref: "self_serve_pilot_#{org.id}",
               at: now
             })

    funded = team_workspace_fee(member_ba, now)
    assert funded.allowed? == true
    assert funded.exhaustion_scope == nil

    # The Organization's CFT account stays unfunded: the pool is a separate account.
    assert cft_platform_fee(org).allowed? == false
  end

  test "the self-serve and managed tiers are exclusive" do
    {:ok, org} =
      Orgs.create_org(%{name: "Exclusive", slug: "exclusive-#{uniq()}"},
        billing_tier: :self_serve
      )

    assert_raise Postgrex.Error, ~r/billing_accounts_teams_tier_single/, fn ->
      Ecto.Adapters.SQL.query!(
        BillingCore.Repo,
        "UPDATE billing_accounts SET teams_subscription_required = true WHERE id = $1",
        [org.billing_account_id]
      )
    end

    managed_id = SystemsRuntime.Proc.uuid()

    managed = %{
      billing_account_id: "ba_teams_" <> managed_id,
      surface: "bridge",
      product_owner_type: "organization",
      product_owner_id: managed_id
    }

    :ok = BillingCore.Accounts.ensure_account(managed)

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      "UPDATE billing_accounts SET teams_subscription_required = true WHERE id = $1",
      [managed.billing_account_id]
    )

    assert {:error, :teams_billing_tier_conflict} =
             BillingCore.Accounts.ensure_teams_self_serve_account(managed)

    assert {:error, :teams_subscription_required} =
             TeamsAccess.check(managed.billing_account_id)

    assert {:error, :invalid_self_serve_billing_account} =
             Orgs.create_org(
               %{name: "Bad", slug: "bad-#{uniq()}", billing_account_id: "bridge-ba-other"},
               billing_tier: :self_serve
             )

    assert {:error, :invalid_billing_tier} =
             Orgs.create_org(%{name: "Bad", slug: "bad-#{uniq()}"}, billing_tier: :free)
  end

  defp cft_platform_fee(org) do
    {:ok, decision} =
      FeeControl.authorize(%Request{
        billing_account_id: org.billing_account_id,
        provider: "runtime",
        sku: "llm",
        resource_kind: :llm,
        action: :start,
        mode: :enforce,
        estimated_credits: 1,
        balance_snapshot: 0
      })

    decision
  end

  defp team_workspace_fee(member_ba, now) do
    {:ok, decision} =
      FeeControl.authorize(%{
        repo: BillingCore.Repo,
        billing_account_id: member_ba,
        resource_kind: :llm,
        action: :start,
        estimated_credits: 1,
        checked_at: now
      })

    decision
  end

  defp account_tier(account_id) do
    %{rows: [row]} =
      Ecto.Adapters.SQL.query!(
        BillingCore.Repo,
        """
        SELECT teams_subscription_required, teams_self_serve, product_owner_type, product_owner_id
        FROM billing_accounts WHERE id = $1
        """,
        [account_id]
      )

    row
  end

  defp grant_count(account_id) do
    %{rows: [[count]]} =
      Ecto.Adapters.SQL.query!(
        BillingCore.Repo,
        "SELECT count(*) FROM credit_grants WHERE billing_account_id = $1",
        [account_id]
      )

    count
  end

  defp uniq, do: SystemsRuntime.Proc.unique_integer([:positive])
end
