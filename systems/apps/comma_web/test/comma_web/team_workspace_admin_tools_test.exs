defmodule CommaWeb.TeamWorkspaceAdminToolsTest do
  @moduledoc """
  The `team_workspace.*` Router tools end to end: the Salix tool module, the
  Comma adapter (`CommaWeb.TeamWorkspaceAdminTools`), the `:erpc` CFT adapter
  (local on the unified test node), and the live CFT membership, binding,
  role, and audit rows.
  """
  use ExUnit.Case, async: false
  import Ecto.Query

  alias BridgeForTeams.Schema.{AuditLog, Organization, OrgMemberCommaBinding, OrgMembership}
  alias Comma.Data.Workspace
  alias Comma.{Repo, TeamWorkspaces, Workspaces}
  alias SalixAgent.Tools.TeamWorkspaceAdmin, as: Tools

  @opus %{"kind" => "catalog", "model" => "claude-opus-4-8", "allow_paid" => false}

  defmodule OlderBridge do
    def authorize_org_action(_principal, _ref, _cap, _opts), do: {:ok, %{}}
  end

  setup do
    comma_owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)
    bft_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BridgeForTeams.Repo, shared: true)
    prev_bridge = SystemsRuntime.get_env(:comma_core, :cft_bridge_mod)
    prev_adapter = SystemsRuntime.get_env(:salix_agent, :team_workspace_admin_adapter_mod)

    prev_limit =
      SystemsRuntime.get_env(:bridge_for_teams_core, :team_workspace_admin_invite_limit)

    on_exit(fn ->
      # Hand later suites in this VM the repos' initial :auto mode.
      Ecto.Adapters.SQL.Sandbox.stop_owner(bft_owner)
      Ecto.Adapters.SQL.Sandbox.mode(BridgeForTeams.Repo, :auto)
      Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner)

      # A Repo this test started is already stopped here.
      if SystemsRuntime.Proc.whereis(BillingCore.Repo),
        do: Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, :auto)

      CommaWeb.TestRepoSandbox.stop_owner(comma_owner)

      restore_env(:comma_core, :cft_bridge_mod, prev_bridge)
      restore_env(:salix_agent, :team_workspace_admin_adapter_mod, prev_adapter)
      restore_env(:bridge_for_teams_core, :team_workspace_admin_invite_limit, prev_limit)
    end)

    SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, Comma.Ports.CftBridge.Erpc)

    SystemsRuntime.put_env(
      :salix_agent,
      :team_workspace_admin_adapter_mod,
      CommaWeb.TeamWorkspaceAdminTools
    )

    {:ok, org} = BridgeForTeams.Orgs.create_org(%{name: "Acme", slug: "acme-#{uniq()}"})

    %{
      org: org,
      owner: team_member!(org, "owner"),
      admin: team_member!(org, "admin"),
      member: team_member!(org, "member")
    }
  end

  defp restore_env(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore_env(app, key, value), do: SystemsRuntime.put_env(app, key, value)

  defp uniq, do: SystemsRuntime.Proc.unique_integer([:positive])

  # A Comma account with an active Team Workspace, bound in CFT with `role`.
  defp team_member!(org, role) do
    {:ok, user} = Comma.Accounts.create_user(%{"email" => "#{role}-#{uniq()}@comma.test"})

    {:ok, bft_user} =
      BridgeForTeams.Accounts.create_user(%{email: "#{role}-#{uniq()}@acme.test", name: role})

    {:ok, _} = BridgeForTeams.Memberships.put_org_member(org.id, bft_user.id, role)

    binding =
      %OrgMemberCommaBinding{}
      |> OrgMemberCommaBinding.changeset(%{
        org_id: org.id,
        user_id: bft_user.id,
        comma_email: user["email"],
        comma_user_id: user["id"],
        binding_version: 1,
        status: "provisioning"
      })
      |> BridgeForTeams.Repo.insert!()

    {:ok, ws} =
      TeamWorkspaces.provision_for_member(%{
        org_id: org.id,
        org_name: org.name,
        org_salix_tenant_id: org.salix_tenant_id,
        bft_user_id: bft_user.id,
        comma_user_id: user["id"],
        binding_id: binding.id,
        binding_version: 1
      })

    from(w in Workspace, where: w.id == ^ws["id"]) |> Repo.update_all(set: [status: "active"])

    from(b in OrgMemberCommaBinding, where: b.id == ^binding.id)
    |> BridgeForTeams.Repo.update_all(set: [status: "active", team_workspace_id: ws["id"]])

    {:ok, ws} = Workspaces.get(ws["id"])
    %{user: user, ws: ws, bft_user: bft_user}
  end

  # The Router turn of the Workspace owner: a sealed person-authored origin in
  # the Workspace's own Group.
  defp turn(who, call_id \\ nil) do
    %{
      group_id: who.ws["default_group_id"],
      tool_call_id: call_id || "call_#{uniq()}",
      acting: {:person, %{"principal_ref" => %{"subject_id" => who.user["id"]}}, nil}
    }
  end

  defp ok!(content) when is_binary(content), do: Jason.decode!(content)

  defp refused({:tool_failure, content, code, "user_reportable", message, []}) do
    body = Jason.decode!(content)
    assert body["code"] == code
    assert body["message"] == message and is_binary(message)
    code
  end

  defp bft_role(org, user_id),
    do: BridgeForTeams.Repo.get_by!(OrgMembership, org_id: org.id, user_id: user_id).role

  defp agent_audit(org) do
    BridgeForTeams.Repo.all(
      from(a in AuditLog,
        where: a.org_id == ^org.id and not is_nil(a.metadata["source"]),
        select: {a.action, a.result, a.metadata["source"], a.request_id}
      )
    )
  end

  test "an owner's Router reads and manages the org; every write is audited as comma_agent",
       ctx do
    %{org: org, owner: owner, member: member} = ctx

    overview = Tools.overview(%{}, turn(owner)) |> ok!()
    assert overview["general"]["org_id"] == org.id
    assert overview["general"]["my_role"] == "owner"
    assert is_map(overview["seats"]) and is_map(overview["usage"])

    page = Tools.list_members(%{"limit" => 10}, turn(owner)) |> ok!()
    assert page["view"] == "admin"
    assert length(page["members"]) == 3

    admins = Tools.list_members(%{"role" => "admin"}, turn(owner)) |> ok!()
    assert [%{"bft_user_id" => admin_id}] = admins["members"]
    assert admin_id == ctx.admin.bft_user.id

    # Arguments never pick the org, the caller, or the audit source.
    {:ok, other_org} = BridgeForTeams.Orgs.create_org(%{name: "Other", slug: "other-#{uniq()}"})
    email = "new-#{uniq()}@acme.test"

    invited =
      Tools.invite_member(
        %{
          "email" => email,
          "role" => "admin",
          "cap_credits" => 3_000_000,
          "org_id" => other_org.id,
          "user_id" => member.user["id"],
          "source" => "comma_client"
        },
        turn(owner, "call_invite")
      )
      |> ok!()

    new_id = invited["member"]["bft_user_id"]
    assert invited["member"]["team_workspace"]["status"] == "pending_signup"
    assert bft_role(org, new_id) == "admin"

    assert BridgeForTeams.Repo.all(from(m in OrgMembership, where: m.org_id == ^other_org.id)) ==
             []

    pending = Tools.list_members(%{"binding_status" => "pending_signup"}, turn(owner)) |> ok!()
    assert Enum.map(pending["members"], & &1["bft_user_id"]) == [new_id]

    Tools.update_member_role(%{"bft_user_id" => new_id, "role" => "member"}, turn(owner)) |> ok!()
    assert bft_role(org, new_id) == "member"

    capped = Tools.update_member_cap(%{"bft_user_id" => new_id, "cap_credits" => 1}, turn(owner))
    assert ok!(capped)["member"]["team_workspace"]["initial_cap_credits"] == 1

    Tools.update_member_cap(%{"bft_user_id" => new_id, "reset_to_default" => true}, turn(owner))
    |> ok!()

    unbound = Tools.unbind_member(%{"bft_user_id" => member.bft_user.id}, turn(owner)) |> ok!()
    assert unbound["member"]["team_workspace"]["status"] == "unbound"
    assert bft_role(org, member.bft_user.id) == "member"
    assert {:ok, %{"status" => "suspended"}} = Workspaces.get(member.ws["id"])

    removed = Tools.remove_member(%{"bft_user_id" => new_id}, turn(owner)) |> ok!()
    assert removed["removed"]["bft_user_id"] == new_id

    slug = "acme-team-#{uniq()}"

    general =
      Tools.update_general(
        %{"name" => "Acme Team", "slug" => slug, "status" => "disabled"},
        turn(owner)
      )
      |> ok!()

    assert {general["name"], general["slug"]} == {"Acme Team", slug}
    assert BridgeForTeams.Repo.get!(Organization, org.id).status == "active"

    models =
      Tools.update_models(
        %{"allowed_models" => [@opus], "default_task_model" => @opus},
        turn(owner)
      )
      |> ok!()

    assert models["allowed_models"] == [@opus]

    writes =
      agent_audit(org)
      |> Enum.filter(fn {action, _result, _source, _request} ->
        String.starts_with?(action, "org_member.") or
          action in ["team_workspace.update_org", "team_workspace.manage_models"]
      end)

    assert length(writes) >= 7
    assert Enum.all?(agent_audit(org), fn {_, _, source, _} -> source == "comma_agent" end)
    assert Enum.any?(writes, fn {_, _, _, request_id} -> request_id == "call_invite" end)
    assert agent_audit(other_org) == []
  end

  test "refusals come back as structured codes the Router can explain", ctx do
    %{org: org, owner: owner, admin: admin, member: member} = ctx

    assert refused(Tools.invite_member(%{"email" => "x@acme.test"}, turn(member))) ==
             "insufficient_role"

    assert refused(Tools.update_general(%{"name" => "Mine"}, turn(member))) == "insufficient_role"

    assert refused(Tools.list_members(%{"binding_status" => "active"}, turn(member))) ==
             "insufficient_role"

    # A member still reads the directory, without binding details.
    assert ok!(Tools.list_members(%{}, turn(member)))["view"] == "directory"

    assert refused(
             Tools.update_member_role(
               %{"bft_user_id" => owner.bft_user.id, "role" => "member"},
               turn(admin)
             )
           ) == "owner_required"

    assert refused(
             Tools.update_member_role(
               %{"bft_user_id" => owner.bft_user.id, "role" => "admin"},
               turn(owner)
             )
           ) == "last_owner"

    assert refused(Tools.remove_member(%{"bft_user_id" => admin.bft_user.id}, turn(admin))) ==
             "cannot_target_self"

    assert refused(Tools.remove_member(%{}, turn(owner))) == "invalid_params"

    {:ok, taken} = BridgeForTeams.Orgs.create_org(%{name: "Taken", slug: "taken-#{uniq()}"})

    assert {:tool_failure, content, "slug_taken", "user_reportable", _, []} =
             Tools.update_general(%{"slug" => taken.slug}, turn(owner))

    assert %{"fields" => %{"slug" => [_ | _]}} = Jason.decode!(content)

    SystemsRuntime.put_env(:bridge_for_teams_core, :team_workspace_admin_invite_limit,
      burst: 1,
      per_seconds: 86_400
    )

    Tools.invite_member(%{"email" => "a-#{uniq()}@acme.test"}, turn(admin)) |> ok!()

    assert refused(Tools.invite_member(%{"email" => "b-#{uniq()}@acme.test"}, turn(admin))) ==
             "rate_limited"

    # A demotion in CFT refuses the very next call.
    {:ok, _} = BridgeForTeams.Memberships.put_org_member(org.id, admin.bft_user.id, "member")

    assert refused(Tools.unbind_member(%{"bft_user_id" => member.bft_user.id}, turn(admin))) ==
             "insufficient_role"

    assert {:ok, %{"status" => "active"}} = Workspaces.get(member.ws["id"])
  end

  test "only a live org owner's Router reads every Agent Swarm's usage and models", ctx do
    %{org: org, owner: owner, admin: admin, member: member} = ctx

    {:ok, cxo} =
      BridgeForTeams.Projects.create_project(org.id, %{name: "Board", slug: "board"},
        kind: "cxo",
        creator_user_id: owner.bft_user.id
      )

    usage = Tools.swarm_usage(%{"limit" => 10}, turn(owner)) |> ok!()
    assert [%{"swarm_id" => swarm_id, "kind" => "cxo"}] = usage["swarms"]
    assert swarm_id == cxo.id

    for who <- [admin, member] do
      assert refused(Tools.swarm_usage(%{}, turn(who))) == "org_owner_required"

      assert refused(Tools.swarm_models(%{"swarm_id" => cxo.id}, turn(who))) ==
               "org_owner_required"

      for write <- [&Tools.set_swarm_task_model/2, &Tools.set_swarm_agent_model/2] do
        assert refused(write.(%{"swarm_id" => cxo.id, "model" => @opus}, turn(who))) ==
                 "org_owner_required"
      end
    end

    # A demotion in CFT refuses the very next call: keep another owner first.
    {:ok, _} = BridgeForTeams.Memberships.put_org_member(org.id, admin.bft_user.id, "owner")
    {:ok, _} = BridgeForTeams.Memberships.put_org_member(org.id, owner.bft_user.id, "admin")
    assert refused(Tools.swarm_usage(%{}, turn(owner))) == "org_owner_required"
  end

  test "outside the owner's active Team Workspace, or without CFT, every tool fails closed",
       ctx do
    %{owner: owner, member: member} = ctx

    calls = [
      &Tools.overview(%{}, &1),
      &Tools.list_members(%{}, &1),
      &Tools.remove_member(%{"bft_user_id" => member.bft_user.id}, &1),
      &Tools.update_general(%{"name" => "Down"}, &1)
    ]

    # The owner's personal Workspace.
    {:ok, boot} = Comma.WorkspaceBootstrap.ensure_default(owner.user["id"])

    from(w in Workspace, where: w.id == ^boot["workspace"]["id"])
    |> Repo.update_all(set: [status: "active"])

    {:ok, personal} = Workspaces.get(boot["workspace"]["id"])
    personal_turn = turn(%{owner | ws: personal})

    for call <- calls, do: assert(refused(call.(personal_turn)) == "not_team_workspace")

    # Another person's Team Workspace Group, and an origin that no person sealed.
    foreign_turn = %{turn(owner) | group_id: member.ws["default_group_id"]}

    unsealed_turn = %{
      turn(owner)
      | acting:
          {:person,
           %{
             "provider" => "internal",
             "participant_id" => owner.user["id"],
             "source_actor_type" => "agent"
           }, nil}
    }

    for call <- calls,
        t <- [foreign_turn, unsealed_turn],
        do: assert(refused(call.(t)) == "forbidden")

    # A suspended Team Workspace.
    from(w in Workspace, where: w.id == ^member.ws["id"])
    |> Repo.update_all(set: [status: "suspended"])

    assert refused(Tools.overview(%{}, turn(member))) == "team_workspace_inactive"

    # CFT unreachable, or an older CFT without the callbacks, or no adapter.
    for bridge <- [nil, OlderBridge], call <- calls do
      restore_env(:comma_core, :cft_bridge_mod, bridge)
      assert refused(call.(turn(owner))) == "bft_subsystem_unavailable"
    end

    SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, Comma.Ports.CftBridge.Erpc)
    SystemsRuntime.delete_env(:salix_agent, :team_workspace_admin_adapter_mod)
    assert refused(Tools.overview(%{}, turn(owner))) == "bft_subsystem_unavailable"

    assert BridgeForTeams.Repo.get_by!(OrgMembership,
             org_id: ctx.org.id,
             user_id: member.bft_user.id
           )
  end
end
