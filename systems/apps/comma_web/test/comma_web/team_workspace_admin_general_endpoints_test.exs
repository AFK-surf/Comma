defmodule CommaWeb.TeamWorkspaceAdminGeneralEndpointsTest do
  @moduledoc """
  The Team Workspace settings write routes end to end: the Comma router, the
  `:erpc` CFT adapter (local on the unified test node), the live CFT
  membership, binding, and role rows, and the projection back into the
  Workspace.
  """
  use ExUnit.Case, async: false
  import Ecto.Query
  import Plug.Test
  import Plug.Conn

  alias BridgeForTeams.Salix.Reconciler
  alias BridgeForTeams.Schema.{AuditLog, Organization, OrgMemberCommaBinding}
  alias Comma.Data.Workspace
  alias Comma.{Repo, TeamWorkspaces, Workspaces}
  alias CommaWeb.Router

  @icon "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="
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

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.stop_owner(bft_owner)
      # Stopping the owner leaves the Repo in :manual mode. The later CommaWeb
      # suites use BridgeForTeams.Repo in the Sandbox's initial :auto mode.
      Ecto.Adapters.SQL.Sandbox.mode(BridgeForTeams.Repo, :auto)
      Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner)
      CommaWeb.TestRepoSandbox.stop_owner(comma_owner)

      if prev_bridge,
        do: SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, prev_bridge),
        else: SystemsRuntime.delete_env(:comma_core, :cft_bridge_mod)
    end)

    SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, Comma.Ports.CftBridge.Erpc)

    {:ok, org} = BridgeForTeams.Orgs.create_org(%{name: "Acme", slug: "acme-#{uniq()}"})

    owner = team_member!(org, "owner")
    admin = team_member!(org, "admin")
    member = team_member!(org, "member")
    %{org: org, owner: owner, admin: admin, member: member}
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
    %{user: user, token: session["token"], ws: ws, bft_user: bft_user}
  end

  defp patch!(who, page, body) do
    conn(:patch, "/v1/comma/workspaces/#{who.ws["id"]}/team-admin/#{page}", Jason.encode!(body))
    |> put_req_header("content-type", "application/json")
    |> put_req_header("authorization", "Bearer " <> who.token)
    |> Router.call(Router.init([]))
  end

  defp reply(conn), do: {conn.status, Jason.decode!(conn.resp_body)}

  defp org(ctx), do: BridgeForTeams.Repo.get!(Organization, ctx.org.id)

  test "an owner changes the profile and every member's Workspace gets it", ctx do
    slug = "acme-team-#{uniq()}"

    assert {200, body} =
             patch!(ctx.owner, "general", %{
               "name" => "Acme Team",
               "slug" => slug,
               "icon" => @icon,
               "default_locale" => "zh_Hans"
             })
             |> reply()

    assert %{
             "name" => "Acme Team",
             "slug" => ^slug,
             "default_locale" => "zh_Hans",
             "has_icon" => true,
             "team_projection_version" => 1
           } = body

    # The projection settles before PATCH returns, so every member's Workspace is already current.
    assert {:ok, 0} = Reconciler.settle_aggregate("team_workspace_projection", ctx.org.id)

    for who <- [ctx.owner, ctx.member] do
      row = Repo.get!(Workspace, who.ws["id"])

      assert {row.name, row.org_slug, row.org_icon_hash, row.org_projection_version} ==
               {"Acme Team", slug, body["icon_hash"], 1}
    end

    [audit] =
      BridgeForTeams.Repo.all(
        from(a in AuditLog,
          where: a.org_id == ^ctx.org.id and a.action == "org.settings.updated"
        )
      )

    assert audit.metadata["source"] == "comma_client"
    assert audit.metadata["comma_user_id"] == ctx.owner.user["id"]

    # An admin clears the icon.
    assert {200, %{"has_icon" => false}} =
             patch!(ctx.admin, "general", %{"icon" => nil}) |> reply()
  end

  test "refused profile values map to 409 and 422 and change nothing", ctx do
    {:ok, other} = BridgeForTeams.Orgs.create_org(%{name: "Globex", slug: "globex-#{uniq()}"})

    assert {409, %{"error" => "slug_taken", "fields" => %{"slug" => [_ | _]}}} =
             patch!(ctx.owner, "general", %{"slug" => other.slug}) |> reply()

    for {body, code} <- [
          {%{"slug" => "settings"}, "reserved_slug"},
          {%{"slug" => "-bad-"}, "invalid_slug"},
          {%{"name" => " "}, "invalid_name"},
          {%{"icon" => "data:text/html;base64,PHA+"}, "invalid_icon"},
          {%{"name" => "Acme", "status" => "disabled"}, "unsupported_field"},
          {%{"billing_account_id" => "ba_mine"}, "unsupported_field"},
          {%{"salix_tenant_id" => "tenant_x"}, "unsupported_field"}
        ] do
      assert {422, %{"error" => ^code}} = patch!(ctx.owner, "general", body) |> reply(),
             inspect(body)
    end

    stored = org(ctx)
    assert {stored.name, stored.slug, stored.status} == {"Acme", ctx.org.slug, "active"}
    assert stored.billing_account_id == ctx.org.billing_account_id
    assert stored.team_projection_version == 0
  end

  test "an admin sets the model policy; a refused choice is a 422", ctx do
    assert {200, %{"allowed_models" => [@opus], "default_task_model" => @opus}} =
             patch!(ctx.admin, "models", %{
               "allowed_models" => [@opus],
               "default_task_model" => @opus
             })
             |> reply()

    assert org(ctx).team_projection_version == 1

    assert {422, %{"error" => "default_model_not_allowed"}} =
             patch!(ctx.admin, "models", %{
               "allowed_models" => [Map.put(@opus, "model", "claude-haiku-4-5")]
             })
             |> reply()

    assert {422, %{"error" => "invalid_model_settings"}} =
             patch!(ctx.owner, "models", %{"allowed_models" => [%{"model" => 42}]}) |> reply()

    assert org(ctx).allowed_models == [@opus]
  end

  test "a member, a demoted admin, a personal Workspace, and an unreachable CFT fail closed",
       ctx do
    for page <- ~w(general models) do
      body = if page == "general", do: %{"name" => "Mine"}, else: %{"allowed_models" => []}
      assert {403, %{"error" => "insufficient_role"}} = patch!(ctx.member, page, body) |> reply()
    end

    denied =
      BridgeForTeams.Repo.all(
        from(a in AuditLog,
          where:
            a.org_id == ^ctx.org.id and a.result == "denied" and
              a.action in ["team_workspace.update_org", "team_workspace.manage_models"]
        )
      )

    assert length(denied) == 2

    {:ok, _} =
      BridgeForTeams.Memberships.put_org_member(ctx.org.id, ctx.admin.bft_user.id, "member")

    assert {403, %{"error" => "insufficient_role"}} =
             patch!(ctx.admin, "general", %{"name" => "Still admin"}) |> reply()

    {:ok, boot} = Comma.WorkspaceBootstrap.ensure_default(ctx.owner.user["id"])
    personal = put_in(ctx.owner, [:ws, "id"], boot["workspace"]["id"])

    from(w in Workspace, where: w.id == ^personal.ws["id"])
    |> Repo.update_all(set: [status: "active"])

    assert {403, %{"error" => "not_team_workspace"}} =
             patch!(personal, "general", %{"name" => "Personal"}) |> reply()

    # Another member's Team Workspace is not the caller's.
    foreign = %{ctx.member | token: ctx.owner.token}
    assert patch!(foreign, "general", %{"name" => "Foreign"}).status in [403, 404]

    for adapter <- [nil, OlderBridge], page <- ~w(general models) do
      if adapter,
        do: SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, adapter),
        else: SystemsRuntime.delete_env(:comma_core, :cft_bridge_mod)

      assert {503, %{"error" => "bft_subsystem_unavailable"}} =
               patch!(ctx.owner, page, %{"name" => "Down"}) |> reply()
    end

    assert org(ctx).name == "Acme"
  end
end
