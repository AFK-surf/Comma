defmodule CommaWeb.TeamWorkspaceLeaveTest do
  @moduledoc """
  "Leave workspace" end to end: `POST /v1/comma/workspaces/:id/leave` through
  the real `:erpc` port into CFT, which removes the org membership, suspends
  the binding, and suspends the Comma Workspace through the real Comma
  adapter. Nothing in the chain is stubbed.
  """
  use ExUnit.Case, async: false
  use Oban.Testing, repo: Comma.Repo
  import Ecto.Query
  import Plug.Test
  import Plug.Conn

  alias BridgeForTeams.{Accounts, Memberships, Orgs, TeamWorkspaceBindings}
  alias BridgeForTeams.Schema.{AuditLog, OrgMemberCommaBinding}
  alias Comma.Data.Workspace
  alias Comma.{Repo, TeamWorkspaces, Workspaces}
  alias CommaWeb.Router
  alias Salix.Control.{GroupApiKeys, Groups, Tenants}

  setup do
    comma_owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)
    bft_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BridgeForTeams.Repo, shared: true)
    prev_bridge = SystemsRuntime.get_env(:comma_core, :cft_bridge_mod)

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.stop_owner(bft_owner)
      # The other CommaWeb suites use BridgeForTeams.Repo in the Sandbox's :auto mode.
      Ecto.Adapters.SQL.Sandbox.mode(BridgeForTeams.Repo, :auto)
      Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner)
      CommaWeb.TestRepoSandbox.stop_owner(comma_owner)

      if prev_bridge,
        do: SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, prev_bridge),
        else: SystemsRuntime.delete_env(:comma_core, :cft_bridge_mod)
    end)

    SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, Comma.Ports.CftBridge.Erpc)

    {:ok, org} = Orgs.create_org(%{name: "Acme", slug: unique("acme")})
    %{org: org}
  end

  defp unique(prefix), do: "#{prefix}-#{SystemsRuntime.Proc.unique_integer([:positive])}"

  # A Comma account with an active Team Workspace, bound to a BFT member with `role`.
  defp seat!(org, role) do
    {:ok, user} = Comma.Accounts.create_user(%{"email" => "#{unique("seat")}@comma.test"})
    {:ok, session} = Comma.Accounts.create_session(user["id"], [])
    {:ok, bft_user} = Accounts.create_user(%{email: user["email"]})
    {:ok, _} = Memberships.put_org_member(org.id, bft_user.id, role)

    binding =
      %OrgMemberCommaBinding{}
      |> OrgMemberCommaBinding.changeset(%{
        org_id: org.id,
        user_id: bft_user.id,
        comma_email: user["email"],
        comma_user_id: user["id"],
        binding_version: 1,
        status: "active"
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

    binding
    |> Ecto.Changeset.change(team_workspace_id: ws["id"])
    |> BridgeForTeams.Repo.update!()

    {:ok, ws} = Workspaces.get(ws["id"])
    %{user: user, session: session, token: session["token"], bft_user: bft_user, ws: ws}
  end

  defp leave(seat, workspace_id \\ nil) do
    conn =
      conn(:post, "/v1/comma/workspaces/#{workspace_id || seat.ws["id"]}/leave", "")
      |> put_req_header("authorization", "Bearer " <> seat.token)
      |> put_req_header("content-type", "application/json")
      |> Router.call(Router.init([]))

    {conn.status, Jason.decode!(conn.resp_body)}
  end

  defp cft_binding(seat),
    do: BridgeForTeams.Repo.get_by!(OrgMemberCommaBinding, user_id: seat.bft_user.id)

  defp ws_status(seat), do: Repo.get!(Workspace, seat.ws["id"]).status

  test "a member leaves: CFT membership gone, binding and Workspace suspended, keys revoked, audited",
       %{org: org} do
    _owner = seat!(org, "owner")
    member = seat!(org, "member")

    # The seat's Group holds an inbound key that the suspension must revoke.
    {:ok, tenant} = Tenants.create(%{"name" => "Seat"})
    {:ok, group} = Groups.create(%{"name" => "Seat"}, tenant["tenant_id"])

    from(w in Workspace, where: w.id == ^member.ws["id"])
    |> Repo.update_all(
      set: [salix_tenant_id: tenant["tenant_id"], salix_group_id: group["group_id"]]
    )

    {:ok, %{"key" => key}} =
      GroupApiKeys.create(
        group["group_id"],
        tenant["tenant_id"],
        %{"name" => "k"},
        "comma_user:" <> member.user["id"],
        "inbound"
      )

    assert {200, body} = leave(member)

    assert body == %{
             "status" => "left",
             "org_id" => org.id,
             "workspace_id" => member.ws["id"],
             "binding_version" => 2,
             "sync" => "converged"
           }

    assert {:error, :not_found} = Memberships.org_role(org.id, member.bft_user.id)
    assert %{status: "suspended", binding_version: 2} = cft_binding(member)
    assert ws_status(member) == "suspended"

    [job] = all_enqueued(worker: Comma.Workers.TeamWorkspaceSuspension)
    assert job.args["workspace_id"] == member.ws["id"]
    assert job.args["binding_version"] == 2
    assert :ok = Comma.Workers.TeamWorkspaceSuspension.perform(job)
    assert {:error, _} = GroupApiKeys.validate(key)

    [audit] =
      BridgeForTeams.Repo.all(
        from(a in AuditLog, where: a.org_id == ^org.id and a.action == "org_member.removed")
      )

    assert audit.actor_user_id == member.bft_user.id
    assert audit.resource_id == member.bft_user.id

    assert %{
             "source" => "comma_client",
             "comma_user_id" => comma_user_id,
             "workspace_id" => workspace_id,
             "self_leave" => "true"
           } = audit.metadata

    assert comma_user_id == member.user["id"]
    assert workspace_id == member.ws["id"]
    assert audit.metadata["binding_id"] == cft_binding(member).id

    # The Workspace is closed to the account at once, and a repeat is refused.
    assert {:error, _} = Workspaces.authorize(member.user, member.session, member.ws["id"])
    assert {403, %{"error" => _}} = leave(member)
  end

  test "the only owner is refused until another owner exists, then leaves", %{org: org} do
    owner = seat!(org, "owner")
    member = seat!(org, "member")

    assert {409, %{"error" => "sole_owner_must_transfer"}} = leave(owner)
    assert {:ok, "owner"} = Memberships.org_role(org.id, owner.bft_user.id)
    assert %{status: "active", binding_version: 1} = cft_binding(owner)
    assert ws_status(owner) == "active"

    {:ok, _} = Memberships.put_org_member(org.id, member.bft_user.id, "owner")

    assert {200, %{"status" => "left"}} = leave(owner)
    assert {:error, :not_found} = Memberships.org_role(org.id, owner.bft_user.id)
    assert ws_status(owner) == "suspended"
    assert Memberships.count_org_owners(org.id) == 1
  end

  test "a re-invite after leaving reactivates the same Workspace", %{org: org} do
    _owner = seat!(org, "owner")
    member = seat!(org, "admin")

    assert {200, _} = leave(member)
    assert ws_status(member) == "suspended"

    {:ok, _} = Memberships.put_org_member(org.id, member.bft_user.id, "member")

    {:ok, rebound, _} =
      TeamWorkspaceBindings.bind_member(org, member.bft_user.id, member.user["email"],
        comma_user_id: member.user["id"]
      )

    assert {:ok, ws} =
             TeamWorkspaces.accept_invitation(
               member.user["id"],
               rebound.id,
               rebound.binding_version
             )

    assert ws["id"] == member.ws["id"]
    assert ws_status(member) in ~w(active provisioning)
    assert %{status: "active", team_workspace_id: ws_id} = cft_binding(member)
    assert ws_id == member.ws["id"]
  end

  test "a personal or another account's Workspace, or no CFT, fails closed", %{org: org} do
    _owner = seat!(org, "owner")
    member = seat!(org, "member")
    other = seat!(org, "member")

    {:ok, boot} = Comma.WorkspaceBootstrap.ensure_default(member.user["id"])
    personal_id = boot["workspace"]["id"]
    from(w in Workspace, where: w.id == ^personal_id) |> Repo.update_all(set: [status: "active"])

    assert {403, %{"error" => "not_team_workspace"}} = leave(member, personal_id)
    assert {status, _} = leave(member, other.ws["id"])
    assert status in [403, 404]

    SystemsRuntime.delete_env(:comma_core, :cft_bridge_mod)
    assert {503, %{"error" => "bft_subsystem_unavailable"}} = leave(member)

    for seat <- [member, other] do
      assert {:ok, "member"} = Memberships.org_role(org.id, seat.bft_user.id)
      assert ws_status(seat) == "active"
    end
  end
end
