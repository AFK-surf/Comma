defmodule BridgeForTeamsWeb.DashboardAPIMembersTest do
  @moduledoc """
  The Members API behind the React Members page: listing, invites, role
  changes and removal, the owner-only owner role, the last-owner guard, the
  denied-write audit, and CSRF protection for writes.
  """
  use BridgeForTeamsWeb.DashboardCase, async: false

  alias BillingCore.TeamWorkspacePools

  alias BridgeForTeams.{
    Accounts,
    Memberships,
    Observability,
    TeamWorkspaceBindings,
    TeamWorkspaceBridge
  }

  defmodule StubCommaWorkspace do
    use Agent
    @behaviour BridgeForTeams.Ports.CommaTeamWorkspace

    def start_link(_),
      do: Agent.start_link(fn -> %{suspensions: [], next: 1} end, name: __MODULE__)

    def suspensions, do: Agent.get(__MODULE__, &Enum.reverse(&1.suspensions))

    @impl true
    def provision_member_workspace(params) do
      Agent.get_and_update(__MODULE__, fn s ->
        ws_id = "ws_dash_#{s.next}"
        ba_id = TeamWorkspacePools.member_billing_account_id(ws_id)

        {{:ok, %{"id" => ws_id, "billing_account_id" => ba_id, "org_id" => params.org_id}},
         %{s | next: s.next + 1}}
      end)
    end

    @impl true
    def suspend_member_workspace(params) do
      Agent.update(__MODULE__, &%{&1 | suspensions: [params | &1.suspensions]})
      :ok
    end
  end

  setup :register_and_log_in_user

  describe "GET /dashboard/api/v1/orgs/:org/members" do
    test "lists members and the caller's permissions", %{conn: conn, org: org, user: owner} do
      member = user_fixture(email: "member@example.com", name: "Mia")
      {:ok, _} = Memberships.put_org_member(org.id, member.id, "member")

      data = conn |> get(members_path(org)) |> json_response(200) |> Map.fetch!("data")

      assert data["viewer"] == %{
               "user_id" => owner.id,
               "role" => "owner",
               "can_manage" => true,
               "can_grant_owner" => true
             }

      assert [
               %{"user_id" => owner_id, "role" => "owner", "email" => owner_email},
               %{"user_id" => member_id, "role" => "member", "name" => "Mia", "sso" => false}
             ] = data["members"]

      assert {owner_id, owner_email, member_id} == {owner.id, owner.email, member.id}
      assert {:ok, _, _} = DateTime.from_iso8601(hd(data["members"])["joined_at"])
    end

    test "a member may list but cannot manage", %{org: org} do
      member = add_member(org, "member")

      data =
        build_conn()
        |> log_in_user(member)
        |> get(members_path(org))
        |> json_response(200)
        |> Map.fetch!("data")

      assert data["viewer"]["can_manage"] == false
      assert data["viewer"]["can_grant_owner"] == false
      assert length(data["members"]) == 2
    end

    test "says whether the org's members have Team Workspaces, to admins and members alike",
         %{conn: conn, org: org} do
      member_conn = build_conn() |> log_in_user(add_member(org, "member"))

      enabled? = fn conn ->
        conn
        |> get(members_path(org))
        |> json_response(200)
        |> get_in(["data", "team_workspace_pool", "team_workspaces_enabled"])
      end

      # An org with no pool, no seats and no binding: only the flag decides.
      SystemsRuntime.Test.put_env(:comma_core, :team_workspaces_enabled, false)
      SystemsRuntime.Test.put_env(:comma_core, :team_workspaces_org_ids, [])
      assert {enabled?.(conn), enabled?.(member_conn)} == {false, false}

      SystemsRuntime.Test.put_env(:comma_core, :team_workspaces_org_ids, [org.id])
      assert {enabled?.(conn), enabled?.(member_conn)} == {true, true}

      SystemsRuntime.Test.put_env(:comma_core, :team_workspaces_org_ids, ["org_other"])
      SystemsRuntime.Test.put_env(:comma_core, :team_workspaces_enabled, true)
      assert {enabled?.(conn), enabled?.(member_conn)} == {true, true}
    end

    test "answers 404 to a non-member", %{org: org} do
      outsider = user_fixture()

      assert %{"error" => %{"code" => "org_not_found"}} =
               build_conn()
               |> log_in_user(outsider)
               |> get(members_path(org))
               |> json_response(404)
    end
  end

  describe "POST /dashboard/api/v1/orgs/:org/members" do
    test "invites a new user and records the audit", %{conn: conn, org: org, user: owner} do
      data =
        conn
        |> post(members_path(org), %{"email" => " New@Example.com ", "role" => "admin"})
        |> json_response(200)
        |> Map.fetch!("data")

      {:ok, invitee} = Accounts.get_user_by_email("new@example.com")
      assert {:ok, "admin"} = Memberships.org_role(org.id, invitee.id)
      assert Enum.any?(data["members"], &(&1["user_id"] == invitee.id and &1["role"] == "admin"))

      assert [audit] = Observability.list_audit_logs(org.id, action: "org_member.granted")
      assert audit.actor_user_id == owner.id
      assert audit.resource_id == invitee.id
      assert audit.redacted_diff["role"] == %{"from" => nil, "to" => "admin"}
    end

    test "does not change an existing member's role", %{conn: conn, org: org} do
      member = add_member(org, "member")

      assert %{"error" => %{"code" => "already_member"}} =
               conn
               |> post(members_path(org), %{"email" => member.email, "role" => "admin"})
               |> json_response(409)

      assert {:ok, "member"} = Memberships.org_role(org.id, member.id)
    end

    test "only an owner may invite an owner", %{org: org} do
      admin_conn = org |> add_member("admin") |> then(&log_in_user(build_conn(), &1))

      assert %{"error" => %{"code" => "owner_required"}} =
               admin_conn
               |> post(members_path(org), %{"email" => "boss@example.com", "role" => "owner"})
               |> json_response(403)

      assert {:error, :not_found} = Accounts.get_user_by_email("boss@example.com")

      assert %{"data" => _} =
               admin_conn
               |> post(members_path(org), %{"email" => "helper@example.com", "role" => "admin"})
               |> json_response(200)
    end
  end

  describe "PATCH /dashboard/api/v1/orgs/:org/members/:user_id" do
    test "changes a role and records the audit", %{conn: conn, org: org, user: owner} do
      member = add_member(org, "member")

      data =
        conn
        |> patch(member_path(org, member), %{"role" => "admin"})
        |> json_response(200)
        |> Map.fetch!("data")

      assert {:ok, "admin"} = Memberships.org_role(org.id, member.id)
      assert Enum.any?(data["members"], &(&1["user_id"] == member.id and &1["role"] == "admin"))

      assert [audit] = Observability.list_audit_logs(org.id, action: "org_member.role_changed")
      assert audit.actor_user_id == owner.id
      assert audit.redacted_diff["role"] == %{"from" => "member", "to" => "admin"}
    end

    test "refuses to demote the last owner", %{conn: conn, org: org, user: owner} do
      assert %{"error" => %{"code" => "last_owner"}} =
               conn |> patch(member_path(org, owner), %{"role" => "admin"}) |> json_response(409)

      assert {:ok, "owner"} = Memberships.org_role(org.id, owner.id)

      second_owner = add_member(org, "owner")

      assert %{"data" => _} =
               conn |> patch(member_path(org, owner), %{"role" => "admin"}) |> json_response(200)

      assert {:ok, "admin"} = Memberships.org_role(org.id, owner.id)
      assert {:ok, "owner"} = Memberships.org_role(org.id, second_owner.id)
    end

    test "an admin can neither grant nor revoke the owner role", %{org: org, user: owner} do
      admin = add_member(org, "admin")
      member = add_member(org, "member")
      _second_owner = add_member(org, "owner")
      admin_conn = log_in_user(build_conn(), admin)

      assert %{"error" => %{"code" => "owner_required"}} =
               admin_conn
               |> patch(member_path(org, member), %{"role" => "owner"})
               |> json_response(403)

      assert %{"error" => %{"code" => "owner_required"}} =
               admin_conn
               |> patch(member_path(org, admin), %{"role" => "owner"})
               |> json_response(403)

      assert %{"error" => %{"code" => "owner_required"}} =
               admin_conn
               |> patch(member_path(org, owner), %{"role" => "member"})
               |> json_response(403)

      assert {:ok, "member"} = Memberships.org_role(org.id, member.id)
      assert {:ok, "admin"} = Memberships.org_role(org.id, admin.id)
      assert {:ok, "owner"} = Memberships.org_role(org.id, owner.id)

      assert %{"data" => _} =
               admin_conn
               |> patch(member_path(org, member), %{"role" => "admin"})
               |> json_response(200)
    end
  end

  describe "DELETE /dashboard/api/v1/orgs/:org/members/:user_id" do
    test "removes a member", %{conn: conn, org: org, user: owner} do
      member = add_member(org, "member")

      data = conn |> delete(member_path(org, member)) |> json_response(200) |> Map.fetch!("data")

      assert {:error, :not_found} = Memberships.org_role(org.id, member.id)
      assert Enum.map(data["members"], & &1["user_id"]) == [owner.id]

      assert %{"error" => %{"code" => "member_not_found"}} =
               conn |> delete(member_path(org, member)) |> json_response(404)
    end

    test "refuses to remove the last owner", %{conn: conn, org: org, user: owner} do
      assert %{"error" => %{"code" => "last_owner"}} =
               conn |> delete(member_path(org, owner)) |> json_response(409)

      assert {:ok, "owner"} = Memberships.org_role(org.id, owner.id)
    end

    test "an admin cannot remove an owner", %{org: org, user: owner} do
      _second_owner = add_member(org, "owner")
      admin = add_member(org, "admin")

      assert %{"error" => %{"code" => "owner_required"}} =
               build_conn()
               |> log_in_user(admin)
               |> delete(member_path(org, owner))
               |> json_response(403)

      assert {:ok, "owner"} = Memberships.org_role(org.id, owner.id)
    end
  end

  test "a member's writes are refused and audited as denied", %{org: org, user: owner} do
    member = add_member(org, "member")
    target = add_member(org, "member")
    member_conn = log_in_user(build_conn(), member)

    assert %{"error" => %{"code" => "forbidden"}} =
             member_conn
             |> post(members_path(org), %{"email" => "forged@example.com", "role" => "admin"})
             |> json_response(403)

    assert %{"error" => %{"code" => "forbidden"}} =
             member_conn
             |> patch(member_path(org, target), %{"role" => "admin"})
             |> json_response(403)

    assert %{"error" => %{"code" => "forbidden"}} =
             member_conn |> delete(member_path(org, owner)) |> json_response(403)

    assert {:error, :not_found} = Accounts.get_user_by_email("forged@example.com")
    assert {:ok, "member"} = Memberships.org_role(org.id, target.id)
    assert {:ok, "owner"} = Memberships.org_role(org.id, owner.id)

    assert [invite] =
             Observability.list_audit_logs(org.id, action: "org_member.granted", result: "denied")

    assert invite.actor_user_id == member.id
    assert is_nil(invite.resource_id)
    assert invite.reason_class == "forbidden"
    assert invite.metadata["surface"] == "members"
    assert invite.metadata["attempted_role"] == "admin"
    refute inspect(invite.metadata) =~ "forged@example.com"

    assert [role_change] =
             Observability.list_audit_logs(org.id,
               action: "org_member.role_changed",
               result: "denied"
             )

    assert role_change.resource_id == target.id
    assert role_change.metadata["attempted_role"] == "admin"

    assert [removal] =
             Observability.list_audit_logs(org.id, action: "org_member.removed", result: "denied")

    assert removal.resource_id == owner.id
    assert removal.reason_class == "forbidden"
  end

  describe "CSRF" do
    test "writes need the page's CSRF token in the x-csrf-token header", %{conn: conn, org: org} do
      member = add_member(org, "member")
      {conn, token} = csrf_session(conn, org)

      assert_error_sent(403, fn ->
        conn |> enforce_csrf() |> post(members_path(org), %{"email" => "a@example.com"})
      end)

      assert_error_sent(403, fn ->
        conn
        |> enforce_csrf()
        |> put_req_header("x-csrf-token", "forged")
        |> patch(member_path(org, member), %{"role" => "admin"})
      end)

      assert_error_sent(403, fn ->
        conn |> enforce_csrf() |> delete(member_path(org, member))
      end)

      assert {:error, :not_found} = Accounts.get_user_by_email("a@example.com")
      assert {:ok, "member"} = Memberships.org_role(org.id, member.id)

      with_token = fn -> conn |> enforce_csrf() |> put_req_header("x-csrf-token", token) end

      assert %{"ok" => true} =
               with_token.()
               |> post(members_path(org), %{"email" => "a@example.com"})
               |> json_response(200)

      assert %{"ok" => true} =
               with_token.()
               |> patch(member_path(org, member), %{"role" => "admin"})
               |> json_response(200)

      assert %{"ok" => true} =
               with_token.() |> delete(member_path(org, member)) |> json_response(200)
    end
  end

  describe "Team Comma Workspace binding, credit cap, redaction, and member removal cascade" do
    setup do
      start_supervised!({StubCommaWorkspace, []})
      old = SystemsRuntime.get_env(:bridge_for_teams_core, :comma_team_workspace_adapter)

      SystemsRuntime.put_env(
        :bridge_for_teams_core,
        :comma_team_workspace_adapter,
        StubCommaWorkspace
      )

      on_exit(fn ->
        if is_nil(old),
          do: SystemsRuntime.delete_env(:bridge_for_teams_core, :comma_team_workspace_adapter),
          else: SystemsRuntime.put_env(:bridge_for_teams_core, :comma_team_workspace_adapter, old)
      end)

      :ok
    end

    test "binds, enforces unique email and int64 cap, redacts non-admins, unbinds, and cascades on removal",
         %{conn: conn, org: org, user: owner} do
      alice = add_member(org, "member")
      bob = add_member(org, "member")

      # Admin binds Alice — HTTP ignores any client-supplied comma_user_id (must start at pending_signup)
      assert %{"data" => data} =
               conn
               |> put(comma_binding_path(org, alice), %{
                 "comma_email" => "alice-ws@example.com",
                 "comma_user_id" => "forged_client_id"
               })
               |> json_response(200)

      assert data["sync_status"] == "converged"
      assert data["team_workspace_pool"]["cft_billed_separately"] == true
      assert data["team_workspace_pool"]["bound_member_count"] == 1
      assert is_boolean(data["team_workspace_pool"]["over_purchased_seats"])

      assert [bind_audit] =
               Observability.list_audit_logs(org.id, action: "org_member.comma_bound")

      assert bind_audit.actor_user_id == owner.id
      assert bind_audit.resource_id == alice.id

      {:ok, alice_binding} = TeamWorkspaceBindings.get_binding(org.id, alice.id)
      assert alice_binding.status == "pending_signup"
      assert alice_binding.comma_user_id == nil

      # Duplicate comma_email for another member in the same org returns 409
      assert %{"error" => %{"code" => "comma_account_already_bound"}} =
               conn
               |> put(comma_binding_path(org, bob), %{"comma_email" => "ALICE-WS@example.com"})
               |> json_response(409)

      # Updating credit cap before binding is active returns 404
      assert %{"error" => %{"code" => "cap_not_found"}} =
               conn
               |> patch(credit_cap_path(org, alice), %{"cap_credits" => 50_000_000})
               |> json_response(404)

      # Claim and accept Alice in Comma
      assert {:ok, [_]} =
               TeamWorkspaceBridge.claim_pending_bindings("cu_dash_alice", "alice-ws@example.com")

      {:ok, %{workspace: alice_ws}} =
        TeamWorkspaceBridge.accept_member_binding(%{
          comma_user_id: "cu_dash_alice",
          binding_id: alice_binding.id,
          binding_version: 1
        })

      assert %{"ok" => true} =
               conn
               |> put(comma_binding_path(org, bob), %{"comma_email" => "bob-ws@example.com"})
               |> json_response(200)

      assert {:ok, [_]} =
               TeamWorkspaceBridge.claim_pending_bindings("cu_dash_bob", "bob-ws@example.com")

      {:ok, bob_binding} = TeamWorkspaceBindings.get_binding(org.id, bob.id)

      {:ok, %{workspace: bob_ws}} =
        TeamWorkspaceBridge.accept_member_binding(%{
          comma_user_id: "cu_dash_bob",
          binding_id: bob_binding.id,
          binding_version: 1
        })

      # Update Alice's cap via cap_credits, cap_usd, and reset_to_default
      assert %{"data" => cap_data} =
               conn
               |> patch(credit_cap_path(org, alice), %{"cap_credits" => 120_000_000})
               |> json_response(200)

      alice_row = Enum.find(cap_data["members"], &(&1["user_id"] == alice.id))
      assert alice_row["team_workspace"]["cap_credits"] == 120_000_000
      assert alice_row["team_workspace"]["cap_is_custom"] == true

      assert %{"data" => usd_data} =
               conn
               |> patch(credit_cap_path(org, alice), %{"cap_usd" => 50})
               |> json_response(200)

      alice_row_usd = Enum.find(usd_data["members"], &(&1["user_id"] == alice.id))
      assert alice_row_usd["team_workspace"]["cap_credits"] == 50_000_000

      assert %{"data" => reset_data} =
               conn
               |> patch(credit_cap_path(org, alice), %{"reset_to_default" => true})
               |> json_response(200)

      alice_row_reset = Enum.find(reset_data["members"], &(&1["user_id"] == alice.id))
      assert alice_row_reset["team_workspace"]["cap_credits"] == 80_000_000
      assert alice_row_reset["team_workspace"]["cap_is_custom"] == false

      assert %{"error" => %{"code" => "invalid_cap"}} =
               conn
               |> patch(credit_cap_path(org, alice), %{"cap_credits" => -1})
               |> json_response(422)

      assert %{"error" => %{"code" => "invalid_cap"}} =
               conn
               |> patch(credit_cap_path(org, alice), %{
                 "cap_credits" => 9_223_372_036_854_775_808
               })
               |> json_response(422)

      assert length(
               Observability.list_audit_logs(org.id, action: "org_member.credit_cap_updated")
             ) == 3

      # Redaction (Contract A): Alice (non-admin) sees her own team_workspace, and nil for Bob
      alice_conn = log_in_user(build_conn(), alice)

      alice_view =
        alice_conn |> get(members_path(org)) |> json_response(200) |> Map.fetch!("data")

      alice_self = Enum.find(alice_view["members"], &(&1["user_id"] == alice.id))
      bob_as_alice = Enum.find(alice_view["members"], &(&1["user_id"] == bob.id))
      assert alice_self["team_workspace"]["cap_credits"] == 80_000_000
      assert alice_self["team_workspace"]["used_credits"] == 0
      assert bob_as_alice["team_workspace"] == nil

      assert %{"error" => %{"code" => "forbidden"}} =
               alice_conn
               |> patch(credit_cap_path(org, bob), %{"cap_usd" => 10})
               |> json_response(403)

      # Explicit unbind for Alice: returns sync_status and hides old email/workspace/credits
      assert %{"ok" => true, "data" => unbind_data} =
               conn |> delete(comma_binding_path(org, alice)) |> json_response(200)

      assert unbind_data["sync_status"] == "converged"
      alice_unbound = Enum.find(unbind_data["members"], &(&1["user_id"] == alice.id))
      assert alice_unbound["team_workspace"]["status"] == "unbound"
      refute Map.has_key?(alice_unbound["team_workspace"], "comma_email")
      refute Map.has_key?(alice_unbound["team_workspace"], "team_workspace_id")
      refute Map.has_key?(alice_unbound["team_workspace"], "cap_credits")

      assert {:ok, %{status: "suspended"}} =
               TeamWorkspacePools.get_member_summary(alice_ws["billing_account_id"])

      assert [_unbind_audit] =
               Observability.list_audit_logs(org.id, action: "org_member.comma_unbound")

      # Removing Bob cascades crash-recoverable revocation to BillingCore + Comma
      assert %{"ok" => true} = conn |> delete(member_path(org, bob)) |> json_response(200)

      assert {:ok, %{status: "suspended"}} =
               TeamWorkspacePools.get_member_summary(bob_ws["billing_account_id"])

      assert Enum.any?(StubCommaWorkspace.suspensions(), &(&1.workspace_id == bob_ws["id"]))
    end

    test "resends and withdraws a pending invitation: admins only, with cooldown, inviter shown",
         %{conn: conn, org: org, user: owner} do
      alice = add_member(org, "member")
      member_conn = log_in_user(build_conn(), add_member(org, "member"))

      assert %{"data" => data} =
               conn
               |> put(comma_binding_path(org, alice), %{"comma_email" => "alice-ws@example.com"})
               |> json_response(200)

      ws = Enum.find(data["members"], &(&1["user_id"] == alice.id))["team_workspace"]
      assert ws["status"] == "pending_signup"
      assert ws["invited_by_email"] == owner.email
      assert is_binary(ws["invited_at"])

      assert %{"error" => %{"code" => "forbidden"}} =
               member_conn |> post(invite_resend_path(org, alice)) |> json_response(403)

      assert %{"error" => %{"code" => "forbidden"}} =
               member_conn |> delete(invite_path(org, alice)) |> json_response(403)

      assert [denied] =
               Observability.list_audit_logs(org.id,
                 action: "org_member.comma_invite_resent",
                 result: "denied"
               )

      assert denied.resource_id == alice.id

      assert %{"error" => %{"code" => "invite_cooldown"}} =
               conn |> post(invite_resend_path(org, alice)) |> json_response(429)

      assert %{"data" => data} = conn |> delete(invite_path(org, alice)) |> json_response(200)
      assert data["sync_status"] in ["converged", "pending_sync"]
      ws = Enum.find(data["members"], &(&1["user_id"] == alice.id))["team_workspace"]
      assert ws["status"] == "unbound"
      assert ws["binding_version"] == 2

      assert %{"error" => %{"code" => "invite_not_pending"}} =
               conn |> post(invite_resend_path(org, alice)) |> json_response(409)

      assert %{"error" => %{"code" => "invite_not_pending"}} =
               conn |> delete(invite_path(org, alice)) |> json_response(409)
    end
  end

  defp add_member(org, role) do
    user = user_fixture()
    {:ok, _} = Memberships.put_org_member(org.id, user.id, role)
    user
  end

  defp members_path(org), do: ~p"/dashboard/api/v1/orgs/#{org.slug}/members"

  defp member_path(org, user), do: ~p"/dashboard/api/v1/orgs/#{org.slug}/members/#{user.id}"

  defp comma_binding_path(org, user),
    do: ~p"/dashboard/api/v1/orgs/#{org.slug}/members/#{user.id}/comma-binding"

  defp invite_path(org, user), do: comma_binding_path(org, user) <> "/invite"

  defp invite_resend_path(org, user), do: invite_path(org, user) <> "/resend"

  defp credit_cap_path(org, user),
    do: ~p"/dashboard/api/v1/orgs/#{org.slug}/members/#{user.id}/credit-cap"

  # Load the SPA page the way a browser does: it stores the CSRF secret in the
  # session cookie and hands the token to the page.
  defp csrf_session(conn, org) do
    conn = get(conn, ~p"/orgs/#{org.slug}/members")

    [_, token] =
      Regex.run(~r/<meta name="csrf-token" content="([^"]+)"/, html_response(conn, 200))

    {recycle(conn), token}
  end

  # `Phoenix.ConnTest` skips CSRF checks by default; the real browser does not.
  defp enforce_csrf(conn), do: put_private(conn, :plug_skip_csrf_protection, false)
end
