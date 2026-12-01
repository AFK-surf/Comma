defmodule BridgeForTeams.TeamWorkspaceAdminMembersTest do
  use BridgeForTeams.DataCase, async: false

  alias BridgeForTeams.{
    Accounts,
    Memberships,
    Orgs,
    TeamWorkspaceAdminMembers,
    TeamWorkspaceBridge
  }

  alias BridgeForTeams.Schema.{AuditLog, OrgMemberCommaBinding, OrgMembership}

  # Records the Comma-side suspensions that settle after commit.
  defmodule StubComma do
    @behaviour BridgeForTeams.Ports.CommaTeamWorkspace

    def start_link, do: Agent.start_link(fn -> %{suspensions: [], next: 1} end, name: __MODULE__)
    def suspensions, do: Agent.get(__MODULE__, &Enum.reverse(&1.suspensions))

    @impl true
    def provision_member_workspace(params) do
      Agent.get_and_update(__MODULE__, fn state ->
        ws_id = "ws_invited_#{state.next}"

        ws = %{
          "id" => ws_id,
          "kind" => "team",
          "org_id" => params.org_id,
          "owner_user_id" => params.comma_user_id,
          "billing_account_id" => BillingCore.TeamWorkspacePools.member_billing_account_id(ws_id)
        }

        {{:ok, ws}, %{state | next: state.next + 1}}
      end)
    end

    @impl true
    def suspend_member_workspace(params) do
      Agent.update(__MODULE__, &%{&1 | suspensions: [params | &1.suspensions]})
    end
  end

  setup do
    {:ok, _} = StubComma.start_link()
    prev = SystemsRuntime.get_env(:bridge_for_teams_core, :comma_team_workspace_adapter)

    prev_limit =
      SystemsRuntime.get_env(:bridge_for_teams_core, :team_workspace_admin_invite_limit)

    SystemsRuntime.put_env(:bridge_for_teams_core, :comma_team_workspace_adapter, StubComma)

    on_exit(fn ->
      restore_env(:comma_team_workspace_adapter, prev)
      restore_env(:team_workspace_admin_invite_limit, prev_limit)
    end)

    {:ok, org} = Orgs.create_org(%{name: "Acme", slug: "acme-#{uniq()}"})

    owner = member!(org, "owner", "cu_owner_#{uniq()}")
    admin = member!(org, "admin", "cu_admin_#{uniq()}")
    member = member!(org, "member", "cu_member_#{uniq()}")

    %{org: org, owner: owner, admin: admin, member: member}
  end

  defp restore_env(key, nil), do: SystemsRuntime.delete_env(:bridge_for_teams_core, key)
  defp restore_env(key, value), do: SystemsRuntime.put_env(:bridge_for_teams_core, key, value)

  defp uniq, do: SystemsRuntime.Proc.unique_integer([:positive])

  # An org member with an active Team Workspace binding.
  defp member!(org, role, comma_user_id) do
    {:ok, user} = Accounts.create_user(%{email: "#{role}-#{uniq()}@acme.test", name: role})
    {:ok, _} = Memberships.put_org_member(org.id, user.id, role)

    binding =
      %OrgMemberCommaBinding{}
      |> OrgMemberCommaBinding.changeset(%{
        org_id: org.id,
        user_id: user.id,
        comma_email: "#{comma_user_id}@comma.test",
        comma_user_id: comma_user_id,
        team_workspace_id: "ws_#{comma_user_id}",
        binding_version: 1,
        status: "active"
      })
      |> Repo.insert!()

    %{user: user, binding: binding, principal: principal(comma_user_id)}
  end

  defp principal(comma_user_id, source \\ "comma_client") do
    %{
      comma_user_id: comma_user_id,
      kind: "registered",
      email: "#{comma_user_id}@comma.test",
      email_verified: true,
      status: "active",
      source: source,
      name: comma_user_id
    }
  end

  defp as_agent(%{principal: p}), do: %{p | source: "comma_agent"}
  defp ref(org), do: %{org_id: org.id}

  defp audits(org, action) do
    Repo.all(from(a in AuditLog, where: a.org_id == ^org.id and a.action == ^action))
  end

  defp binding(org, user_id),
    do: Repo.get_by!(OrgMemberCommaBinding, org_id: org.id, user_id: user_id)

  defp role(org, user_id), do: Repo.get_by!(OrgMembership, org_id: org.id, user_id: user_id).role

  test "an owner invites in one step; the cap applies when the workspace activates", ctx do
    %{org: org, owner: owner} = ctx
    email = "new-#{uniq()}@acme.test"

    params = %{
      "email" => " #{String.upcase(email)} ",
      "role" => "admin",
      "cap_credits" => 7_000_000
    }

    assert {:ok, %{"outcome" => "invited", "member" => member}} =
             TeamWorkspaceAdminMembers.invite_member(owner.principal, ref(org), params)

    assert member["email"] == email
    assert member["role"] == "admin"
    assert member["team_workspace"]["status"] == "pending_signup"
    assert member["team_workspace"]["comma_email"] == email
    assert member["team_workspace"]["initial_cap_credits"] == 7_000_000
    new_id = member["bft_user_id"]
    assert role(org, new_id) == "admin"

    for action <- ~w(org_member.granted org_member.comma_bound) do
      assert [row] = audits(org, action)
      assert row.actor_user_id == owner.user.id
      assert row.metadata["source"] == "comma_client"
      assert row.metadata["comma_user_id"] == owner.principal.comma_user_id
      assert row.metadata["workspace_id"] == owner.binding.team_workspace_id
    end

    # A retry of the same invite changes nothing.
    assert {:ok, %{"outcome" => "unchanged"}} =
             TeamWorkspaceAdminMembers.invite_member(owner.principal, ref(org), params)

    assert {:error, :already_member} =
             TeamWorkspaceAdminMembers.invite_member(
               owner.principal,
               ref(org),
               Map.put(params, "role", "member")
             )

    assert {:error, :already_bound} =
             TeamWorkspaceAdminMembers.invite_member(
               owner.principal,
               ref(org),
               Map.put(params, "comma_email", "other-#{uniq()}@acme.test")
             )

    # The person signs up in Comma and accepts: the cap chosen at invite applies.
    assert {:ok, [_claimed]} = TeamWorkspaceBridge.claim_pending_bindings("cu_new", email)
    pending = binding(org, new_id)

    assert {:ok, %{binding: %{status: "active"}}} =
             TeamWorkspaceBridge.accept_member_binding(%{
               comma_user_id: "cu_new",
               binding_id: pending.id,
               binding_version: pending.binding_version
             })

    assert {:ok, snapshot} = BillingCore.TeamWorkspacePools.get_org_usage_snapshot(org.id)

    assert %{cap_credits: 7_000_000, cap_is_custom: true} =
             snapshot.members_by_bft_user_id[new_id]

    # An Agent changes the active cap; the FIFO settles it after commit.
    assert {:ok, %{"sync" => "converged", "member" => %{"team_workspace" => tw}}} =
             TeamWorkspaceAdminMembers.update_member_cap(as_agent(owner), ref(org), new_id, %{
               "cap_credits" => 9_000_000
             })

    assert tw["cap_credits"] == 9_000_000
    assert [cap_audit] = audits(org, "org_member.credit_cap_updated")
    assert cap_audit.metadata["source"] == "comma_agent"
    assert cap_audit.metadata["cap_credits"] == 9_000_000

    assert {:ok, %{"sync" => "converged", "member" => %{"team_workspace" => reset}}} =
             TeamWorkspaceAdminMembers.update_member_cap(owner.principal, ref(org), new_id, %{
               "reset_to_default" => true
             })

    assert reset["cap_is_custom"] == false
  end

  test "an invite needs a seat, a valid email, and a grantable role", ctx do
    %{org: org, owner: owner, admin: admin} = ctx

    assert {:error, :invalid_email} =
             TeamWorkspaceAdminMembers.invite_member(owner.principal, ref(org), %{"email" => "x"})

    assert {:error, :invalid_role} =
             TeamWorkspaceAdminMembers.invite_member(owner.principal, ref(org), %{
               "email" => "boss-#{uniq()}@acme.test",
               "role" => "owner"
             })

    assert {:error, :owner_required} =
             TeamWorkspaceAdminMembers.invite_member(as_agent(admin), ref(org), %{
               "email" => "peer-#{uniq()}@acme.test",
               "role" => "admin"
             })

    assert [denied] = audits(org, "org_member.granted")
    assert denied.result == "denied"
    assert denied.metadata["source"] == "comma_agent"

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      "UPDATE billing_accounts SET teams_subscription_required = true WHERE id = $1",
      [org.billing_account_id]
    )

    email = "late-#{uniq()}@acme.test"

    assert {:error, :teams_subscription_required} =
             TeamWorkspaceAdminMembers.invite_member(admin.principal, ref(org), %{
               "email" => email
             })

    # Nothing of the refused invite stays.
    assert {:error, :not_found} = Accounts.get_user_by_email(email)
  end

  test "invites are rate limited per caller and fail closed", ctx do
    %{org: org, admin: admin} = ctx

    SystemsRuntime.put_env(:bridge_for_teams_core, :team_workspace_admin_invite_limit,
      burst: 1,
      per_seconds: 86_400
    )

    invite = fn ->
      TeamWorkspaceAdminMembers.invite_member(admin.principal, ref(org), %{
        "email" => "n-#{uniq()}@acme.test"
      })
    end

    assert {:ok, _} = invite.()
    assert {:error, :rate_limited} = invite.()

    # An unusable limiter refuses instead of letting writes through.
    SystemsRuntime.put_env(:bridge_for_teams_core, :team_workspace_admin_invite_limit, burst: 0)
    assert {:error, :rate_limiter_unavailable} = invite.()
  end

  test "an admin manages only members; an owner manages everyone", ctx do
    %{org: org, owner: owner, admin: admin, member: member} = ctx
    {:ok, other_admin} = Accounts.create_user(%{email: "a2-#{uniq()}@acme.test"})
    {:ok, _} = Memberships.put_org_member(org.id, other_admin.id, "admin")

    assert {:error, :owner_required} =
             TeamWorkspaceAdminMembers.update_member_role(
               admin.principal,
               ref(org),
               owner.user.id,
               "member"
             )

    assert {:error, :owner_required} =
             TeamWorkspaceAdminMembers.update_member_role(
               admin.principal,
               ref(org),
               member.user.id,
               "admin"
             )

    assert {:error, :owner_required} =
             TeamWorkspaceAdminMembers.remove_member(admin.principal, ref(org), other_admin.id)

    assert {:error, :owner_required} =
             TeamWorkspaceAdminMembers.unbind_member_workspace(
               admin.principal,
               ref(org),
               owner.user.id
             )

    assert length(audits(org, "org_member.role_changed")) == 2
    assert Enum.all?(audits(org, "org_member.role_changed"), &(&1.result == "denied"))
    assert role(org, owner.user.id) == "owner"
    assert role(org, other_admin.id) == "admin"

    # A member reaches none of the writes.
    for write <- [
          fn p ->
            TeamWorkspaceAdminMembers.invite_member(p, ref(org), %{"email" => "m@x.test"})
          end,
          fn p ->
            TeamWorkspaceAdminMembers.update_member_role(p, ref(org), admin.user.id, "member")
          end,
          fn p ->
            TeamWorkspaceAdminMembers.update_member_cap(p, ref(org), admin.user.id, %{
              "cap_credits" => 1
            })
          end,
          fn p ->
            TeamWorkspaceAdminMembers.unbind_member_workspace(p, ref(org), admin.user.id)
          end,
          fn p -> TeamWorkspaceAdminMembers.remove_member(p, ref(org), admin.user.id) end
        ] do
      assert {:error, :insufficient_role} = write.(member.principal)
    end

    # The owner promotes and demotes admins.
    assert {:ok, %{"member" => %{"role" => "member"}}} =
             TeamWorkspaceAdminMembers.update_member_role(
               owner.principal,
               ref(org),
               other_admin.id,
               "member"
             )

    assert [ok] = Enum.filter(audits(org, "org_member.role_changed"), &(&1.result == "ok"))
    assert ok.metadata["source"] == "comma_client"
    assert ok.metadata["new_role"] == "member"
  end

  test "the last owner stays until ownership is transferred", ctx do
    %{org: org, owner: owner, member: member} = ctx

    assert {:error, :last_owner} =
             TeamWorkspaceAdminMembers.update_member_role(
               owner.principal,
               ref(org),
               owner.user.id,
               "admin"
             )

    assert {:error, :cannot_target_self} =
             TeamWorkspaceAdminMembers.remove_member(owner.principal, ref(org), owner.user.id)

    assert {:ok, %{"member" => %{"role" => "owner"}}} =
             TeamWorkspaceAdminMembers.update_member_role(
               owner.principal,
               ref(org),
               member.user.id,
               "owner"
             )

    assert {:ok, %{"member" => %{"role" => "member"}}} =
             TeamWorkspaceAdminMembers.update_member_role(
               owner.principal,
               ref(org),
               owner.user.id,
               "member"
             )

    # The demotion refuses the very next write.
    assert {:error, :insufficient_role} =
             TeamWorkspaceAdminMembers.invite_member(owner.principal, ref(org), %{
               "email" => "x-#{uniq()}@acme.test"
             })

    assert {:error, :last_owner} =
             TeamWorkspaceAdminMembers.update_member_role(
               member.principal,
               ref(org),
               member.user.id,
               "admin"
             )
  end

  test "unbind keeps the membership; remove suspends the workspace too", ctx do
    %{org: org, admin: admin, member: member} = ctx

    assert {:ok, %{"sync" => "converged", "member" => %{"team_workspace" => tw}}} =
             TeamWorkspaceAdminMembers.unbind_member_workspace(
               as_agent(admin),
               ref(org),
               member.user.id
             )

    assert tw["status"] == "unbound"
    assert tw["binding_version"] == 2
    assert role(org, member.user.id) == "member"
    assert [%{binding_version: 2}] = StubComma.suspensions()
    assert [unbound] = audits(org, "org_member.comma_unbound")
    assert unbound.metadata["source"] == "comma_agent"

    # Again: no new revocation.
    assert {:ok, %{"member" => %{"team_workspace" => %{"binding_version" => 2}}}} =
             TeamWorkspaceAdminMembers.unbind_member_workspace(
               admin.principal,
               ref(org),
               member.user.id
             )

    # A pending invitation keeps its cap on the binding until activation.
    assert {:ok, %{"outcome" => "invited"}} =
             TeamWorkspaceAdminMembers.invite_member(admin.principal, ref(org), %{
               "email" => member.user.email
             })

    assert {:ok, %{"member" => %{"team_workspace" => %{"initial_cap_credits" => 5}}}} =
             TeamWorkspaceAdminMembers.update_member_cap(
               admin.principal,
               ref(org),
               member.user.id,
               %{
                 "cap_credits" => 5
               }
             )

    Repo.update_all(from(b in OrgMemberCommaBinding, where: b.user_id == ^member.user.id),
      set: [status: "provisioning"]
    )

    assert {:error, :binding_provisioning} =
             TeamWorkspaceAdminMembers.update_member_cap(
               admin.principal,
               ref(org),
               member.user.id,
               %{
                 "cap_credits" => 6
               }
             )

    assert {:error, :cannot_target_self} =
             TeamWorkspaceAdminMembers.unbind_member_workspace(
               admin.principal,
               ref(org),
               admin.user.id
             )

    assert {:ok, %{"sync" => "converged", "removed" => %{"bft_user_id" => removed_id}}} =
             TeamWorkspaceAdminMembers.remove_member(admin.principal, ref(org), member.user.id)

    assert removed_id == member.user.id
    assert Repo.get_by(OrgMembership, org_id: org.id, user_id: member.user.id) == nil
    assert binding(org, member.user.id).status == "suspended"
    assert [removed] = audits(org, "org_member.removed")
    assert removed.metadata["source"] == "comma_client"

    assert {:error, :member_not_found} =
             TeamWorkspaceAdminMembers.remove_member(admin.principal, ref(org), member.user.id)
  end
end
