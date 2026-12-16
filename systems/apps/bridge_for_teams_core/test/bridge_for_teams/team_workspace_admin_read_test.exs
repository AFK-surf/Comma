defmodule BridgeForTeams.TeamWorkspaceAdminReadTest do
  use BridgeForTeams.DataCase, async: false

  alias BillingCore.{Credits, TeamWorkspacePools}
  alias BridgeForTeams.{Accounts, Memberships, Orgs, TeamWorkspaceAdminRead, TeamWorkspaceBridge}
  alias BridgeForTeams.Schema.{Department, Organization, OrgMemberCommaBinding, OrgSsoConnection}

  @secret "sso-secret-never-leaves-cft"
  @png <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82>>

  setup do
    org = org!("acme")
    owner = member!(org, "owner", "owner")
    admin = member!(org, "admin", "admin")
    member = member!(org, "member", "member")

    %{
      org: org,
      owner: owner,
      admin: admin,
      member: member,
      bindings: %{
        owner: bind!(org, owner, "cu_owner", "ws_owner"),
        admin: bind!(org, admin, "cu_admin", "ws_admin"),
        member: bind!(org, member, "cu_member", "ws_member")
      }
    }
  end

  defp uniq, do: SystemsRuntime.Proc.unique_integer([:positive])

  defp org!(name, opts \\ []) do
    {:ok, org} = Orgs.create_org(%{name: name, slug: "#{name}-#{uniq()}"}, opts)
    org
  end

  defp member!(org, name, role) do
    {:ok, user} = Accounts.create_user(%{email: "#{name}-#{uniq()}@acme.test", name: name})
    {:ok, _} = Memberships.put_org_member(org.id, user.id, role)
    user
  end

  defp bind!(org, user, comma_user_id, workspace_id, status \\ "active") do
    %OrgMemberCommaBinding{}
    |> OrgMemberCommaBinding.changeset(%{
      org_id: org.id,
      user_id: user.id,
      comma_email: "#{comma_user_id}@comma.test",
      comma_user_id: comma_user_id,
      team_workspace_id: workspace_id,
      binding_version: 1,
      status: status
    })
    |> Repo.insert!()
  end

  defp principal(comma_user_id, overrides \\ %{}) do
    Map.merge(
      %{
        comma_user_id: comma_user_id,
        kind: "registered",
        email: "#{comma_user_id}@comma.test",
        email_verified: true,
        status: "active",
        source: "comma_client",
        name: comma_user_id
      },
      overrides
    )
  end

  defp overview!(comma_user_id, workspace_id) do
    {:ok, overview} =
      TeamWorkspaceAdminRead.org_overview(principal(comma_user_id), %{workspace_id: workspace_id})

    overview
  end

  defp members(comma_user_id, workspace_id, params) do
    TeamWorkspaceAdminRead.list_org_members(
      principal(comma_user_id),
      %{workspace_id: workspace_id},
      params
    )
  end

  defp sso!(org) do
    %OrgSsoConnection{}
    |> OrgSsoConnection.changeset(%{
      org_id: org.id,
      provider: "generic_oidc",
      issuer: "https://idp.acme.test",
      client_id: "acme-client",
      client_secret: @secret,
      allowed_domains: ["acme.test"]
    })
    |> Repo.insert!()
  end

  defp set_icon!(org, icon) do
    from(o in Organization, where: o.id == ^org.id) |> Repo.update_all(set: [icon: icon])
  end

  defp make_managed!(org, seats) do
    now = SystemsClock.utc_now()
    account = org.billing_account_id
    sub_id = "sub_#{uniq()}"
    cycle_id = "cycle_#{uniq()}"

    billing_sql!(
      "UPDATE billing_accounts SET teams_subscription_required = true WHERE id = $1",
      [account]
    )

    billing_sql!(
      """
      INSERT INTO billing_packages (code, surface, name, status, inserted_at, updated_at)
      VALUES ('bridge_teams_seat_quarterly', 'bridge', 'Teams', 'active', now(), now())
      ON CONFLICT (code) DO NOTHING
      """,
      []
    )

    billing_sql!(
      """
      INSERT INTO billing_package_versions (
        id, package_code, version, surface, kind, billing_period, grant_credits,
        grant_period, currency, amount_minor, usage_policy, effective_at, status, inserted_at
      ) VALUES (
        'pkgv_bridge_teams_2026_11', 'bridge_teams_seat_quarterly', '2026-11', 'bridge',
        'subscription', 'quarter', 0, 'current_period', 'usd', 24000, '{}'::jsonb,
        '2026-01-01 00:00:00Z'::timestamptz, 'active', now()
      )
      ON CONFLICT (package_code, version) DO NOTHING
      """,
      []
    )

    billing_sql!(
      """
      INSERT INTO billing_subscriptions (
        id, billing_account_id, surface, product_owner_type, product_owner_id,
        package_code, package_version, source_type, source_id, source_event_id,
        idempotency_key, source_metadata, status, inserted_at, updated_at
      ) VALUES ($1, $2, 'bridge', 'organization', $3, 'bridge_teams_seat_quarterly', '2026-11',
        'stripe_subscription', $1, $1, $1, '{}'::jsonb, 'active', now(), now())
      """,
      [sub_id, account, org.id]
    )

    billing_sql!(
      """
      INSERT INTO billing_subscription_cycles (
        id, subscription_id, billing_account_id, package_code, package_version,
        cycle_key, period_start, period_end, grant_idempotency_key,
        source_event_id, grant_source_type, source_metadata, status, inserted_at, updated_at
      ) VALUES ($1, $2, $3, 'bridge_teams_seat_quarterly', '2026-11', $1, $4, $5, $1, $1,
        'subscription_cycle', $6::jsonb, 'issued', now(), now())
      """,
      [
        cycle_id,
        sub_id,
        account,
        DateTime.add(now, -3_600, :second),
        DateTime.add(now, 86_400, :second),
        %{"payment_sources" => %{"pay_1" => %{"state" => "paid", "teams_seats" => seats}}}
      ]
    )
  end

  defp billing_sql!(sql, params), do: Ecto.Adapters.SQL.query!(BillingCore.Repo, sql, params)

  # A pool with `pool_credits` in the current window, and caps and usage for
  # the given `{user, binding, cap, used}` rows.
  defp pool!(org, pool_credits, rows) do
    now = SystemsClock.utc_now()
    starts = DateTime.add(now, -86_400, :second)
    ends = DateTime.add(now, 86_400, :second)
    {:ok, pool} = TeamWorkspacePools.ensure_pool(org.id, org.billing_account_id)
    window_id = "tpw_#{uniq()}"

    billing_sql!(
      """
      INSERT INTO team_workspace_pool_windows (
        id, org_id, pool_billing_account_id, window_index, period_start, period_end, inserted_at
      ) VALUES ($1, $2, $3, 0, $4, $5, now())
      """,
      [window_id, org.id, pool.pool_billing_account_id, starts, ends]
    )

    key = "grant_#{uniq()}"

    {:ok, _grant} =
      Credits.issue_grant(%{
        repo: BillingCore.Repo,
        billing_account_id: pool.pool_billing_account_id,
        credits: pool_credits,
        valid_from: starts,
        expires_at: ends,
        source_type: "team_workspace_pool",
        source_id: key,
        source_event_id: key,
        idempotency_key: "test:" <> key,
        metadata: %{}
      })

    for {user, binding, cap, used} <- rows do
      member_ba = TeamWorkspacePools.member_billing_account_id(binding.team_workspace_id)

      {:ok, _cap} =
        TeamWorkspacePools.upsert_member_cap(%{
          member_billing_account_id: member_ba,
          pool_billing_account_id: pool.pool_billing_account_id,
          org_id: org.id,
          bft_user_id: user.id,
          comma_user_id: binding.comma_user_id,
          workspace_id: binding.team_workspace_id,
          binding_id: binding.id,
          binding_version: binding.binding_version,
          cap_credits: cap,
          actor_user_id: user.id,
          at: now
        })

      billing_sql!(
        """
        INSERT INTO team_workspace_member_usage_windows (
          org_id, bft_user_id, window_id, member_billing_account_id,
          period_start, period_end, used_credits, pool_debited_credits
        ) VALUES ($1, $2, $3, $4, $5, $6, $7, $7)
        """,
        [org.id, user.id, window_id, member_ba, starts, ends, used]
      )
    end

    pool
  end

  describe "overview" do
    test "owner, admin, and member each see what their live role allows", ctx do
      sso!(ctx.org)
      set_icon!(ctx.org, "data:image/png;base64," <> Base.encode64(@png))
      Repo.insert!(%Department{org_id: ctx.org.id, name: "Eng"})

      owner = overview!("cu_owner", "ws_owner")

      assert %{
               "my_role" => "owner",
               "member_count" => 3,
               "owner_count" => 1,
               "admin_count" => 1,
               "has_icon" => true,
               "billing_tier" => "unmanaged",
               "seat_limit" => nil
             } = owner["general"]

      assert is_binary(owner["general"]["icon_etag"])

      assert owner["permissions"]["capabilities"] == %{
               "can_update_org" => true,
               "can_manage_members" => true,
               "can_invite" => true,
               "can_manage_seats" => false,
               "can_topup" => true,
               "can_manage_models" => true,
               "can_leave_org" => false,
               "is_sole_owner" => true
             }

      assert owner["permissions"]["department_count"] == 1
      assert owner["permissions"]["search_grant_count"] == 0
      assert %{"allowed_models" => []} = owner["permissions"]["model_policy"]

      assert %{
               "sso_enabled" => true,
               "provider" => "generic_oidc",
               "allowed_domains" => ["acme.test"],
               "client_secret_configured" => true
             } = owner["security"]

      # Neither the SSO secret nor the inline icon ever reaches the overview.
      encoded = Jason.encode!(owner)
      refute encoded =~ @secret
      refute encoded =~ "data:image"

      admin = overview!("cu_admin", "ws_admin")
      assert admin["permissions"]["capabilities"]["can_leave_org"] == true
      assert admin["permissions"]["capabilities"]["is_sole_owner"] == false
      assert Map.has_key?(admin["security"], "provider")

      member = overview!("cu_member", "ws_member")

      assert member["permissions"]["capabilities"] == %{
               "can_update_org" => false,
               "can_manage_members" => false,
               "can_invite" => false,
               "can_manage_seats" => false,
               "can_topup" => false,
               "can_manage_models" => false,
               "can_leave_org" => true,
               "is_sole_owner" => false
             }

      assert member["permissions"]["model_policy"] == nil
      assert member["permissions"]["department_count"] == nil
      assert member["security"] == %{"sso_enabled" => true}

      # A second owner makes the first one no longer the sole owner.
      {:ok, _} = Memberships.put_org_member(ctx.org.id, ctx.admin.id, "owner")

      assert overview!("cu_owner", "ws_owner")["permissions"]["capabilities"]["is_sole_owner"] ==
               false
    end

    test "a prepaid balance is active without a seat window", %{org: org} do
      assert {:ok, %{id: grant_id, billing_account_id: pool_id}} =
               BillingCommerce.TeamWorkspacePool.issue_prepaid_topup_grant(%{
                 org_id: org.id,
                 credits: 250,
                 idempotency_key: "example_topup"
               })

      billing_sql!(
        "UPDATE credit_grants SET status = 'revoked' WHERE billing_account_id = $1 AND source_type = 'default_entitlement'",
        [org.billing_account_id]
      )

      assert {:ok,
              %{
                pool_billing_account_id: ^pool_id,
                current_credits: 250,
                prepaid_credits: 250,
                expiring_credits: 0,
                cft_shares_pool: true,
                active_grants: [%{id: ^grant_id, expires_at: nil}]
              }} = BridgeForTeams.Billing.org_billing_summary(org.id)

      assert %{"status" => "active", "remaining_credits" => 250, "period_start" => nil} =
               overview!("cu_owner", "ws_owner")["usage"]["pool"]
    end

    test "only owners and admins see the expiring and prepaid parts of the pool balance", %{
      org: org
    } do
      pool!(org, 500, [])

      assert {:ok, _} =
               BillingCommerce.TeamWorkspacePool.issue_prepaid_topup_grant(%{
                 org_id: org.id,
                 credits: 250,
                 idempotency_key: "prepaid_balance_breakdown"
               })

      for user <- ["owner", "admin"] do
        assert %{
                 "remaining_credits" => remaining,
                 "expiring_credits" => expiring,
                 "prepaid_credits" => prepaid
               } = overview!("cu_#{user}", "ws_#{user}")["usage"]["pool"]

        assert expiring === 500
        assert prepaid === 250
        assert expiring + prepaid === remaining
      end

      member_pool = overview!("cu_member", "ws_member")["usage"]["pool"]
      assert member_pool["status"] == "active"
      refute Map.has_key?(member_pool, "expiring_credits")
      refute Map.has_key?(member_pool, "prepaid_credits")
    end

    test "seats reconcile directory members, bindings, and the billing tier", ctx do
      unmanaged = overview!("cu_owner", "ws_owner")

      assert unmanaged["seats"] == %{
               "seat_consumption_rule" => "org_membership",
               "purchased_seats" => nil,
               "directory_member_count" => 3,
               "occupied_seats" => 3,
               "remaining_seats" => nil,
               "pending_target" => nil,
               "pending_operation_key" => nil,
               "seat_limit" => nil,
               "over_purchased_seats" => false,
               "active_bindings_count" => 3,
               "pending_bindings_count" => 0
             }

      assert unmanaged["permissions"]["capabilities"]["can_manage_seats"] == false

      make_managed!(ctx.org, 2)
      managed = overview!("cu_owner", "ws_owner")
      assert managed["general"]["billing_tier"] == "managed"
      assert managed["general"]["seat_limit"] == 2

      assert %{
               "purchased_seats" => 2,
               "occupied_seats" => 3,
               "remaining_seats" => 0,
               "over_purchased_seats" => true
             } = managed["seats"]

      self_serve = org!("solo", billing_tier: :self_serve)
      solo_owner = member!(self_serve, "solo-owner", "owner")
      invitee = member!(self_serve, "solo-invitee", "member")
      bind!(self_serve, solo_owner, "cu_solo", "ws_solo")
      bind!(self_serve, invitee, "cu_invitee", "ws_invitee", "pending_acceptance")

      solo = overview!("cu_solo", "ws_solo")
      assert solo["general"]["billing_tier"] == "self_serve"
      assert solo["permissions"]["capabilities"]["can_invite"] == true
      assert solo["permissions"]["capabilities"]["can_topup"] == true
      assert solo["permissions"]["capabilities"]["can_manage_seats"] == false

      assert %{
               "purchased_seats" => 0,
               "remaining_seats" => nil,
               "directory_member_count" => 2,
               "active_bindings_count" => 1,
               "pending_bindings_count" => 1
             } = solo["seats"]
    end

    test "usage tells a full member cap from an empty company pool", ctx do
      pool!(ctx.org, 1_000, [
        {ctx.member, ctx.bindings.member, 100, 100},
        {ctx.admin, ctx.bindings.admin, 500, 10}
      ])

      member = overview!("cu_member", "ws_member")["usage"]
      assert member["exhaustion_state"] == "member_cap_exhausted"
      assert member["payer_label_kind"] == "company_pool"
      assert %{"cap_credits" => 100, "monthly_used_credits" => 100} = member["me"]
      # A member does not see the company pool balance.
      assert member["pool"]["status"] == "active"
      refute Map.has_key?(member["pool"], "remaining_credits")

      admin = overview!("cu_admin", "ws_admin")["usage"]
      assert admin["exhaustion_state"] == "none"
      assert %{"granted_credits" => 1_000, "used_credits" => 110} = admin["pool"]

      billing_sql!(
        "UPDATE credit_grants SET remaining_credits = 0 WHERE billing_account_id = $1",
        [TeamWorkspacePools.pool_billing_account_id(ctx.org.id)]
      )

      drained = overview!("cu_admin", "ws_admin")["usage"]
      assert drained["exhaustion_state"] == "team_pool_exhausted"
      assert drained["pool"]["status"] == "exhausted"
    end
  end

  describe "members" do
    test "pages, searches, and shows bindings by role", ctx do
      for i <- 1..3, do: member!(ctx.org, "zz-extra-#{i}", "member")

      assert {:ok, page} = members("cu_owner", "ws_owner", %{"limit" => "2"})
      assert page["view"] == "admin"
      assert page["total"] == 6
      assert page["next_offset"] == 2

      assert [%{"role" => "owner", "is_self" => true}, %{"role" => "admin"} = admin_row] =
               page["members"]

      assert %{"binding_status" => "active", "team_workspace_id" => "ws_admin"} =
               admin_row["binding"]

      assert {:ok, last} = members("cu_owner", "ws_owner", %{"limit" => 2, "offset" => 4})
      assert length(last["members"]) == 2
      assert last["next_offset"] == nil

      pool!(ctx.org, 1_000, [{ctx.member, ctx.bindings.member, 300, 40}])
      assert {:ok, directory} = members("cu_member", "ws_member", %{"limit" => 100})
      assert directory["view"] == "directory"

      {[me], others} = Enum.split_with(directory["members"], & &1["is_self"])
      assert %{"binding_id" => _, "team_workspace_id" => "ws_member"} = me["binding"]
      assert %{"cap_credits" => 300, "monthly_used_credits" => 40} = me["usage"]

      for row <- others do
        assert Map.keys(row) |> Enum.sort() ==
                 ~w(bft_user_id email is_self joined_at name role)
      end

      assert {:ok, %{"total" => 1, "members" => [%{"name" => "admin"}]}} =
               members("cu_member", "ws_member", %{"query" => "ADMIN"})

      # LIKE wildcards in the query match literally.
      assert {:ok, %{"total" => 0}} = members("cu_member", "ws_member", %{"query" => "%"})

      for bad <- [%{"limit" => "101"}, %{"limit" => "0"}, %{"offset" => "x"}] do
        assert {:error, :invalid_page} = members("cu_owner", "ws_owner", bad)
      end
    end
  end

  test "icon returns the bytes and 404s without one", ctx do
    assert {:error, :not_found} =
             TeamWorkspaceAdminRead.org_icon(principal("cu_member"), %{workspace_id: "ws_member"})

    set_icon!(ctx.org, "data:image/png;base64," <> Base.encode64(@png))

    assert {:ok, %{"content_type" => "image/png", "data" => @png, "etag" => etag}} =
             TeamWorkspaceBridge.get_team_admin_icon(
               principal("cu_member"),
               %{workspace_id: "ws_member"},
               %{}
             )

    general = overview!("cu_owner", "ws_owner")["general"]
    assert general["icon_etag"] == etag
    # The same key Comma projects as `org_icon_hash`.
    assert etag == "\"" <> general["icon_hash"] <> "\""

    assert general["icon_hash"] ==
             BridgeForTeams.TeamWorkspaceProjection.icon_hash(
               "data:image/png;base64," <> Base.encode64(@png)
             )
  end

  test "unbound, foreign, guest, and suspended callers read nothing", ctx do
    other = org!("globex")
    outsider = member!(other, "outsider", "owner")
    bind!(other, outsider, "cu_outsider", "ws_outsider")
    ref = %{org_id: ctx.org.id, workspace_id: "ws_owner"}

    assert {:error, :not_bound} =
             TeamWorkspaceBridge.get_team_admin_overview(principal("cu_outsider"), ref, %{})

    assert {:error, :not_bound} =
             TeamWorkspaceBridge.list_team_admin_members(
               principal("cu_outsider"),
               %{org_id: ctx.org.id},
               %{},
               %{}
             )

    assert {:error, :guest_not_allowed} =
             TeamWorkspaceAdminRead.org_overview(principal("cu_owner", %{kind: "guest"}), ref)

    from(b in OrgMemberCommaBinding, where: b.id == ^ctx.bindings.member.id)
    |> Repo.update_all(set: [status: "suspended"])

    assert {:error, :not_bound} =
             TeamWorkspaceAdminRead.org_icon(principal("cu_member"), %{workspace_id: "ws_member"})
  end
end
