defmodule CommaWeb.TeamWorkspaceAdminEndpointsTest do
  @moduledoc """
  The Team Workspace settings read routes end to end: the Comma router, the
  `:erpc` CFT adapter (local on the unified test node), and the live CFT
  membership, binding, and role rows.
  """
  use ExUnit.Case, async: false
  import Ecto.Query
  import Plug.Test
  import Plug.Conn

  alias BridgeForTeams.Schema.{Organization, OrgMemberCommaBinding}
  alias Comma.Data.Workspace
  alias Comma.{Repo, TeamWorkspaces, Workspaces}
  alias CommaWeb.Router

  @png <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82>>

  defmodule OlderBridge do
    def authorize_org_action(_principal, _ref, _cap, _opts), do: {:ok, %{}}
  end

  setup do
    comma_owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)
    bft_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BridgeForTeams.Repo, shared: true)
    prev_bridge = SystemsRuntime.get_env(:comma_core, :cft_bridge_mod)

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.stop_owner(bft_owner)
      # Other comma_web tests use BridgeForTeams.Repo without a sandbox owner.
      Ecto.Adapters.SQL.Sandbox.mode(BridgeForTeams.Repo, :auto)
      Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner)
      CommaWeb.TestRepoSandbox.stop_owner(comma_owner)

      if prev_bridge,
        do: SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, prev_bridge),
        else: SystemsRuntime.delete_env(:comma_core, :cft_bridge_mod)
    end)

    SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, Comma.Ports.CftBridge.Erpc)

    {:ok, org} =
      BridgeForTeams.Orgs.create_org(%{name: "Acme", slug: "acme-#{uniq()}"})

    owner = team_member!(org, "owner")
    member = team_member!(org, "member")
    %{org: org, owner: owner, member: member}
  end

  defp uniq, do: SystemsRuntime.Proc.unique_integer([:positive])

  # A Comma account with an active Team Workspace, bound in CFT with `role`.
  defp team_member!(org, role) do
    {:ok, user} = Comma.Accounts.create_user(%{"email" => "#{role}-#{uniq()}@comma.test"})
    {:ok, session} = Comma.Accounts.create_session(user["id"], [])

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
    %{user: user, token: session["token"], ws: ws, bft_user: bft_user, binding: binding}
  end

  defp get!(path, token, headers \\ []) do
    conn =
      Enum.reduce(headers, conn(:get, path), fn {k, v}, c -> put_req_header(c, k, v) end)
      |> put_req_header("authorization", "Bearer " <> token)

    Router.call(conn, Router.init([]))
  end

  defp json(conn), do: Jason.decode!(conn.resp_body)

  defp admin_path(ws, page), do: "/v1/comma/workspaces/#{ws["id"]}/team-admin/#{page}"

  test "the overview answers by the live CFT role with this Workspace's catalog", ctx do
    conn = get!(admin_path(ctx.owner.ws, "overview"), ctx.owner.token)
    assert conn.status == 200
    body = json(conn)

    assert body["workspace_id"] == ctx.owner.ws["id"]
    assert body["general"]["org_id"] == ctx.org.id
    assert body["general"]["my_role"] == "owner"
    assert body["general"]["member_count"] == 2
    assert body["permissions"]["capabilities"]["is_sole_owner"] == true
    assert body["seats"]["active_bindings_count"] == 2
    assert Map.has_key?(body["security"], "provider")

    for section <- ~w(plugins skills mcp), do: assert(is_boolean(body[section]["available"]))

    member = get!(admin_path(ctx.member.ws, "overview"), ctx.member.token) |> json()
    assert member["general"]["my_role"] == "member"
    assert member["permissions"]["model_policy"] == nil
    assert member["security"] == %{"sso_enabled" => false}

    # A demotion in CFT shows on the very next read.
    {:ok, _} =
      BridgeForTeams.Memberships.put_org_member(ctx.org.id, ctx.member.bft_user.id, "admin")

    promoted = get!(admin_path(ctx.member.ws, "overview"), ctx.member.token) |> json()
    assert promoted["general"]["my_role"] == "admin"
    assert Map.has_key?(promoted["security"], "provider")
  end

  test "members page by role and rejects a bad page", ctx do
    conn = get!(admin_path(ctx.owner.ws, "members") <> "?limit=1", ctx.owner.token)
    assert conn.status == 200
    page = json(conn)
    assert page["view"] == "admin"
    assert page["total"] == 2
    assert page["next_offset"] == 1
    assert [%{"role" => "owner", "binding" => %{"binding_status" => "active"}}] = page["members"]

    directory = get!(admin_path(ctx.member.ws, "members"), ctx.member.token) |> json()
    assert directory["view"] == "directory"
    owner_row = Enum.find(directory["members"], &(&1["role"] == "owner"))
    refute Map.has_key?(owner_row, "binding")

    bad = get!(admin_path(ctx.owner.ws, "members") <> "?limit=500", ctx.owner.token)
    assert {bad.status, json(bad)} == {400, %{"error" => "invalid_page"}}
  end

  test "icon serves bytes with an ETag, 304 on a match, and 404 without one", ctx do
    missing = get!(admin_path(ctx.member.ws, "icon"), ctx.member.token)
    assert {missing.status, json(missing)} == {404, %{"error" => "not_found"}}

    from(o in Organization, where: o.id == ^ctx.org.id)
    |> BridgeForTeams.Repo.update_all(
      set: [icon: "data:image/png;base64," <> Base.encode64(@png)]
    )

    conn = get!(admin_path(ctx.member.ws, "icon"), ctx.member.token)
    assert conn.status == 200
    assert conn.resp_body == @png
    assert get_resp_header(conn, "content-type") == ["image/png"]
    [etag] = get_resp_header(conn, "etag")

    overview = get!(admin_path(ctx.member.ws, "overview"), ctx.member.token) |> json()
    assert overview["general"]["icon_etag"] == etag

    cached = get!(admin_path(ctx.member.ws, "icon"), ctx.member.token, [{"if-none-match", etag}])
    assert {cached.status, cached.resp_body} == {304, ""}
  end

  test "personal, foreign, unbound, and unreachable-CFT requests fail closed", ctx do
    {:ok, boot} = Comma.WorkspaceBootstrap.ensure_default(ctx.owner.user["id"])
    personal_id = boot["workspace"]["id"]
    from(w in Workspace, where: w.id == ^personal_id) |> Repo.update_all(set: [status: "active"])

    personal = get!("/v1/comma/workspaces/#{personal_id}/team-admin/overview", ctx.owner.token)
    assert {personal.status, json(personal)} == {403, %{"error" => "not_team_workspace"}}

    # Another member's Team Workspace is not the caller's.
    foreign = get!(admin_path(ctx.member.ws, "members"), ctx.owner.token)
    assert foreign.status in [403, 404]

    # Revoked in CFT: the Comma Workspace is still active, CFT refuses.
    from(b in OrgMemberCommaBinding, where: b.id == ^ctx.member.binding.id)
    |> BridgeForTeams.Repo.update_all(set: [status: "suspended"])

    unbound = get!(admin_path(ctx.member.ws, "overview"), ctx.member.token)
    assert {unbound.status, json(unbound)} == {403, %{"error" => "not_bound"}}

    for adapter <- [nil, OlderBridge] do
      if adapter,
        do: SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, adapter),
        else: SystemsRuntime.delete_env(:comma_core, :cft_bridge_mod)

      for page <- ~w(overview members icon) do
        conn = get!(admin_path(ctx.owner.ws, page), ctx.owner.token)
        assert {conn.status, json(conn)} == {503, %{"error" => "bft_subsystem_unavailable"}}
      end
    end
  end
end
