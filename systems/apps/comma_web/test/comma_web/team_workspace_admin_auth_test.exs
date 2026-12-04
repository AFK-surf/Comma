defmodule CommaWeb.TeamWorkspaceAdminAuthTest do
  use ExUnit.Case, async: false
  import Ecto.Query

  alias Comma.Data.Workspace
  alias Comma.{Repo, TeamWorkspaces, Workspaces}
  alias CommaWeb.TeamWorkspaceAdminAuth

  # Implements only the admin-auth callbacks; the router never reaches it.
  defmodule FakeAdminBridge do
    def set_handler(fun), do: Process.put({__MODULE__, :handler}, fun)
    defp call(op, args), do: Process.get({__MODULE__, :handler}).(op, args)

    def authorize_org_action(principal, org_ref, capability, opts),
      do: call(:authorize_org_action, {principal, org_ref, capability, opts})
  end

  defmodule OlderBridge do
    def list_pending_invitations(_comma_user_id), do: {:ok, []}
  end

  setup do
    comma_owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)
    prev_bridge = SystemsRuntime.get_env(:comma_core, :cft_bridge_mod)

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner)

      if SystemsRuntime.Proc.whereis(BillingCore.Repo),
        do: Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, :auto)

      CommaWeb.TestRepoSandbox.stop_owner(comma_owner)

      if prev_bridge,
        do: SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, prev_bridge),
        else: SystemsRuntime.delete_env(:comma_core, :cft_bridge_mod)
    end)

    SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, FakeAdminBridge)
    FakeAdminBridge.set_handler(fn op, _args -> flunk("bridge must not be called: #{op}") end)

    {user, session} = user!("alice")
    org_id = SystemsRuntime.Proc.uuid()
    team_ws = team_workspace!(user, org_id, "bft_alice")

    %{user: user, session: session, org_id: org_id, team_ws: team_ws}
  end

  defp unique(prefix), do: "#{prefix}_#{SystemsRuntime.Proc.unique_integer([:positive])}"

  defp user!(prefix) do
    {:ok, user} = Comma.Accounts.create_user(%{"email" => "#{unique(prefix)}@comma.test"})
    {:ok, session} = Comma.Accounts.create_session(user["id"], [])
    {user, session}
  end

  defp team_workspace!(user, org_id, bft_user_id) do
    {:ok, ws} =
      TeamWorkspaces.provision_for_member(%{
        org_id: org_id,
        org_name: "Acme",
        org_salix_tenant_id: SalixStore.Ids.new_tenant_id(),
        bft_user_id: bft_user_id,
        comma_user_id: user["id"],
        binding_id: "bnd_#{bft_user_id}",
        binding_version: 1
      })

    from(w in Workspace, where: w.id == ^ws["id"]) |> Repo.update_all(set: [status: "active"])
    {:ok, active} = Workspaces.get(ws["id"])
    active
  end

  defp set_user!(user, fields) do
    from(u in Comma.Accounts.User, where: u.id == ^user["id"]) |> Repo.update_all(set: fields)
  end

  defp agent_ctx(user, ws) do
    %{
      group_id: ws["default_group_id"],
      acting: {:person, %{"principal_ref" => %{"subject_id" => user["id"]}}, nil}
    }
  end

  test "an app request sends a server-built registered principal and the Workspace's org",
       %{user: user, session: session, org_id: org_id, team_ws: ws} do
    user_id = user["id"]
    ws_id = ws["id"]

    FakeAdminBridge.set_handler(fn :authorize_org_action, {principal, ref, cap, opts} ->
      assert %{
               comma_user_id: ^user_id,
               kind: "registered",
               email_verified: true,
               status: "active",
               source: "comma_client"
             } = principal

      assert principal.email == user["email"]
      assert ref == %{org_id: org_id, workspace_id: ws_id}
      assert cap == :manage_members
      assert opts == %{request_id: "req-1"}
      {:ok, %{role: "admin", source: principal.source}}
    end)

    assert {:ok, %{role: "admin", source: "comma_client"}} =
             TeamWorkspaceAdminAuth.authorize_client(user, session, ws_id, :manage_members,
               request_id: "req-1"
             )
  end

  test "an agent call is labeled comma_agent and needs the sealed owner",
       %{user: user, team_ws: ws} do
    FakeAdminBridge.set_handler(fn :authorize_org_action, {principal, _ref, :read_org, _opts} ->
      {:ok, %{source: principal.source}}
    end)

    assert {:ok, %{source: "comma_agent"}} =
             TeamWorkspaceAdminAuth.authorize_agent(agent_ctx(user, ws), :read_org)

    {mallory, _session} = user!("mallory")

    assert {:error, :forbidden} =
             TeamWorkspaceAdminAuth.authorize_agent(agent_ctx(mallory, ws), :read_org)

    unsealed = %{
      group_id: ws["default_group_id"],
      acting: {:person, %{"provider" => "slack", "participant_id" => user["id"]}, nil}
    }

    assert {:error, :forbidden} = TeamWorkspaceAdminAuth.authorize_agent(unsealed, :read_org)
  end

  test "guest, inactive, and personal-workspace callers never reach CFT",
       %{user: user, session: session, team_ws: ws} do
    {:ok, boot} = Comma.WorkspaceBootstrap.ensure_default(user["id"])
    personal_id = boot["workspace"]["id"]
    from(w in Workspace, where: w.id == ^personal_id) |> Repo.update_all(set: [status: "active"])

    assert {:error, :not_team_workspace} =
             TeamWorkspaceAdminAuth.authorize_client(user, session, personal_id, :read_org)

    from(w in Workspace, where: w.id == ^ws["id"]) |> Repo.update_all(set: [status: "suspended"])

    assert {:error, reason} =
             TeamWorkspaceAdminAuth.authorize_client(user, session, ws["id"], :read_org)

    assert {403, _} = TeamWorkspaceAdminAuth.http_error(reason)

    set_user!(user, kind: "guest", email: "#{unique("g")}@guest.comma.invalid")

    assert {:error, :guest_not_allowed} =
             TeamWorkspaceAdminAuth.authorize_client(user, session, ws["id"], :read_org)

    assert {:error, :guest_not_allowed} =
             TeamWorkspaceAdminAuth.authorize_agent(agent_ctx(user, ws), :read_org)

    set_user!(user, kind: "registered", email: user["email"], status: "disabled")

    assert {:error, :inactive_account} =
             TeamWorkspaceAdminAuth.authorize_agent(agent_ctx(user, ws), :read_org)
  end

  test "CFT refusals and outages map to 403, 404, and 503",
       %{user: user, session: session, team_ws: ws} do
    FakeAdminBridge.set_handler(fn :authorize_org_action, _args ->
      {:error, :insufficient_role}
    end)

    assert {:error, :insufficient_role} =
             TeamWorkspaceAdminAuth.authorize_client(user, session, ws["id"], :update_org)

    assert TeamWorkspaceAdminAuth.http_error(:insufficient_role) == {403, :insufficient_role}
    assert TeamWorkspaceAdminAuth.http_error(:not_bound) == {403, :not_bound}
    assert TeamWorkspaceAdminAuth.http_error(:not_found) == {404, :not_found}
    assert TeamWorkspaceAdminAuth.http_error({:weird, 1}) == {403, :forbidden}

    assert {:error, :not_found} =
             TeamWorkspaceAdminAuth.authorize_client(user, session, "ws_missing", :read_org)

    for adapter <- [nil, OlderBridge] do
      if adapter,
        do: SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, adapter),
        else: SystemsRuntime.delete_env(:comma_core, :cft_bridge_mod)

      assert {:error, :bft_subsystem_unavailable} =
               TeamWorkspaceAdminAuth.authorize_client(user, session, ws["id"], :read_org)
    end

    assert TeamWorkspaceAdminAuth.http_error(:bft_subsystem_unavailable) ==
             {503, :bft_subsystem_unavailable}
  end

  test "the :erpc adapter fails closed when no CFT node is reachable" do
    # The unified test node runs BridgeForTeams.Repo. Hide its name for the
    # call so the adapter sees neither a local CFT nor a visible peer.
    repo = SystemsRuntime.Proc.whereis(BridgeForTeams.Repo)
    assert is_pid(repo)
    assert Node.list(:visible) == []

    principal = %{comma_user_id: "cu_1", source: "comma_client"}

    results =
      try do
        Process.unregister(BridgeForTeams.Repo)

        [
          Comma.Ports.CftBridge.Erpc.authorize_org_action(
            principal,
            %{workspace_id: "ws_1"},
            :read_org,
            %{}
          ),
          Comma.Ports.CftBridge.Erpc.find_or_create_bft_user_for_comma_user(principal)
        ]
      after
        Process.register(repo, BridgeForTeams.Repo)
      end

    assert results == List.duplicate({:error, :bft_subsystem_unavailable}, 2)
  end
end
