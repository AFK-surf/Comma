defmodule Comma.PersonalIMTest do
  use SystemsClock.Case, async: false

  alias Comma.Data.{Workspace, WorkspaceMembership}
  alias Comma.{Accounts, PersonalIM, Repo}

  defmodule FakeBridge do
    def member_im_policy(org_id) do
      case :persistent_term.get({__MODULE__, :policies}, %{}) |> Map.get(org_id) do
        nil ->
          {:ok, %{require_directory_email_match: false, personal_im_attribution_suffix: false}}

        {:error, _} = err ->
          err

        policy ->
          {:ok, policy}
      end
    end
  end

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Comma.Repo, shared: true)
    prev_bridge = SystemsRuntime.get_env(:comma_core, :cft_bridge_mod)
    SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, FakeBridge)
    :persistent_term.put({FakeBridge, :policies}, %{})

    on_exit(fn ->
      :persistent_term.erase({FakeBridge, :policies})

      if prev_bridge,
        do: SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, prev_bridge),
        else: SystemsRuntime.delete_env(:comma_core, :cft_bridge_mod)

      Ecto.Adapters.SQL.Sandbox.stop_owner(owner)
    end)

    :ok
  end

  defp unique(prefix),
    do: "#{prefix}_#{SystemsRuntime.Proc.unique_integer([:positive])}"

  defp create_workspace(kind \\ "standard", org_id \\ nil) do
    {:ok, user} = Accounts.create_user(%{"email" => "#{unique("lin")}@example.com"})
    {:ok, session} = Accounts.create_session(user["id"])

    ws_id = unique("ws")
    tenant_id = unique("ten")
    group_id = "grp1_" <> unique("g")

    attrs = %{
      id: ws_id,
      owner_user_id: user["id"],
      salix_tenant_id: tenant_id,
      salix_group_id: group_id,
      group_generation: "gen1",
      salix_router_agent_id: unique("agt"),
      billing_owner_id: user["id"],
      kind: kind,
      org_id: org_id,
      name: "Lin Workspace",
      status: "active"
    }

    {:ok, ws} = %Workspace{} |> Workspace.changeset(attrs) |> Repo.insert()

    {:ok, _m} =
      %WorkspaceMembership{}
      |> WorkspaceMembership.changeset(%{
        workspace_id: ws.id,
        user_id: user["id"],
        role: "owner",
        status: "active"
      })
      |> Repo.insert()

    {user, session, ws}
  end

  test "attribution_text/1 returns localized suffix text" do
    assert PersonalIM.attribution_text("en") == "Sent via Comma"
    assert PersonalIM.attribution_text("zh_Hans") == "经 Comma 发送"

    for lang <- ["other", "en-US", nil],
        do: assert(PersonalIM.attribution_text(lang) == "Sent via Comma")
  end

  test "fetch_org_policy/2 returns org policy for team workspaces and fails closed on RPC errors" do
    org_id = SystemsRuntime.Proc.uuid()
    {_user, _session, team_ws} = create_workspace("team", org_id)

    assert {:ok,
            %{
              require_directory_email_match: false,
              personal_im_attribution_suffix: false
            }} = PersonalIM.fetch_org_policy(team_ws.kind, team_ws.org_id)

    :persistent_term.put({FakeBridge, :policies}, %{
      org_id => %{require_directory_email_match: true, personal_im_attribution_suffix: true}
    })

    assert {:ok,
            %{
              require_directory_email_match: true,
              personal_im_attribution_suffix: true
            }} = PersonalIM.fetch_org_policy(team_ws.kind, team_ws.org_id)

    for err <- [{:error, :bft_subsystem_unavailable}, {:error, :timeout}] do
      :persistent_term.put({FakeBridge, :policies}, %{org_id => err})

      assert {:error, :org_policy_unavailable} =
               PersonalIM.fetch_org_policy(team_ws.kind, team_ws.org_id)
    end

    assert {:error, :org_policy_unavailable} = PersonalIM.fetch_org_policy("team", nil)

    for kind <- ["standard", "guest"] do
      {_u, _s, ws} = create_workspace(kind)

      assert {:ok,
              %{
                require_directory_email_match: false,
                personal_im_attribution_suffix: false
              }} = PersonalIM.fetch_org_policy(ws.kind, ws.org_id)
    end
  end

  test "authorize_sole_owner/3 permits only sole active owner across team and personal workspaces" do
    for kind <- ["team", "standard", "guest"] do
      org_id = if kind == "team", do: SystemsRuntime.Proc.uuid(), else: nil
      {user, session, ws} = create_workspace(kind, org_id)

      {other_user, other_session, _other_ws} =
        create_workspace("team", SystemsRuntime.Proc.uuid())

      assert {:ok, %Workspace{id: ws_id}} =
               PersonalIM.authorize_sole_owner(user, session, ws.salix_group_id)

      assert ws_id == ws.id

      assert {:error, _} =
               PersonalIM.authorize_sole_owner(other_user, other_session, ws.salix_group_id)

      {:ok, _m2} =
        %WorkspaceMembership{}
        |> WorkspaceMembership.changeset(%{
          workspace_id: ws.id,
          user_id: other_user["id"],
          role: "member",
          status: "active"
        })
        |> Repo.insert()

      assert {:error, :forbidden} =
               PersonalIM.authorize_sole_owner(user, session, ws.salix_group_id)
    end
  end
end
