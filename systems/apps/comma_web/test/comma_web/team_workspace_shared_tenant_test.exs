defmodule CommaWeb.TeamWorkspaceSharedTenantTest do
  @moduledoc """
  Several Groups of one org Salix Tenant (`org.salix_tenant_id`): the Team
  Workspaces of two members, the one of an admin, and a CFT Swarm Group.

  Tenant-level configuration (MCP and plugin definitions, custom OAuth
  providers) is shared by every Group, so in a Team Workspace only a live org
  owner or admin writes it (`CommaWeb.TenantConfigWrites`). Each Group's own
  state (bindings, enablements, conversations, Agents) stays its own.
  """
  use ExUnit.Case, async: false
  use Oban.Testing, repo: Comma.Repo
  import Ecto.Query
  import Plug.Conn
  import Plug.Test

  alias BridgeForTeams.Schema.{AuditLog, OrgMemberCommaBinding}
  alias Comma.Data.Workspace
  alias Comma.{Repo, TeamWorkspaces, Workspaces}
  alias Comma.Workers.TeamWorkspaceSuspension
  alias CommaWeb.{McpServers, SalixClient, TestConvergence}

  alias Salix.Control.{
    GroupApiKeys,
    Groups,
    OAuthApps,
    OAuthBindings,
    Plugins,
    RemoteMCPOAuth,
    Tenants
  }

  alias SalixAgent.Tools.{MCP, OAuth, Plugin}
  alias SalixMCP.Store
  alias SalixStore.Ids

  defmodule Remote do
    import Plug.Conn

    def init(opts), do: opts

    def call(
          %{request_path: "/v1/local-oauth/mcp/resource", query_string: "oauth=1"} = conn,
          opts
        ) do
      case get_req_header(conn, "authorization") do
        [] ->
          conn
          |> put_resp_header("www-authenticate", ~s(Bearer realm="mcp"))
          |> send_resp(401, "sign in")

        _ ->
          call(%{conn | query_string: ""}, opts)
      end
    end

    def call(conn, _opts), do: SalixWeb.LocalOAuthMock.call(conn, [])
  end

  setup do
    comma_owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)
    bft_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BridgeForTeams.Repo, shared: true)

    keys = [
      {:comma_core, :cft_bridge_mod},
      {:comma_core, :salix_vm},
      {:salix_web, :local_oauth_mock},
      {:salix_web, :public_base_url},
      {:salix_mcp, :private_http_target_allowlist},
      {:salix_mcp, :credential_resolver_mod}
    ]

    previous = Enum.map(keys, fn {app, key} -> {app, key, SystemsRuntime.get_env(app, key)} end)

    on_exit(fn ->
      # Hand later suites in this VM the repos' initial :auto mode.
      Ecto.Adapters.SQL.Sandbox.stop_owner(bft_owner)
      Ecto.Adapters.SQL.Sandbox.mode(BridgeForTeams.Repo, :auto)
      Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner)

      # A Repo this test started is already stopped here.
      if SystemsRuntime.Proc.whereis(BillingCore.Repo),
        do: Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, :auto)

      CommaWeb.TestRepoSandbox.stop_owner(comma_owner)

      Enum.each(previous, fn
        {app, key, nil} -> SystemsRuntime.delete_env(app, key)
        {app, key, value} -> SystemsRuntime.put_env(app, key, value)
      end)
    end)

    bandit =
      start_supervised!(
        {Bandit,
         plug: Remote,
         port: 0,
         ip: {127, 0, 0, 1},
         startup_log: false,
         thousand_island_options: [num_acceptors: 2]}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)
    base = "http://127.0.0.1:#{port}"
    org_mcp = base <> "/v1/local-oauth/mcp/resource"
    own_mcp = base <> "/v1/local-oauth/mcp/resource?member=1"
    oauth_mcp = org_mcp <> "?oauth=1"
    SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, Comma.Ports.CftBridge.Erpc)
    SystemsRuntime.put_env(:salix_web, :public_base_url, base)
    SystemsRuntime.put_env(:salix_web, :local_oauth_mock, true)

    SystemsRuntime.put_env(:salix_mcp, :private_http_target_allowlist, [
      org_mcp,
      own_mcp,
      oauth_mcp
    ])

    SystemsRuntime.put_env(:salix_mcp, :credential_resolver_mod, Salix.Bindings.MCPCredentials)

    {:ok, org} = BridgeForTeams.Orgs.create_org(%{name: "Acme", slug: "acme-#{uniq()}"})
    tenant = org.salix_tenant_id

    {:ok, org_tenant} =
      Tenants.create_preallocated(
        %{
          "name" => org.name,
          "product" => "cft",
          "config" => Jason.encode!(%{"vm" => %{"default_provider" => "organization"}})
        },
        tenant
      )

    a = team_member!(org, "member")
    b = team_member!(org, "member")
    admin = team_member!(org, "admin")

    for who <- [a, b, admin] do
      assert who.ws["salix_tenant_id"] == tenant
      assert Ids.valid_group_id_for_tenant?(who.ws["default_group_id"], tenant)
    end

    %{
      org: org,
      tenant: tenant,
      org_tenant: org_tenant,
      a: a,
      b: b,
      admin: admin,
      swarm: swarm!(tenant),
      org_mcp: org_mcp,
      own_mcp: own_mcp,
      oauth_mcp: oauth_mcp
    }
  end

  defp uniq, do: SystemsRuntime.Proc.unique_integer([:positive])

  # A Comma account with an active Team Workspace whose Group is in the org's
  # own Tenant, as every Team Workspace Group will be.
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

    from(b in OrgMemberCommaBinding, where: b.id == ^binding.id)
    |> BridgeForTeams.Repo.update_all(set: [status: "active", team_workspace_id: ws["id"]])

    TestConvergence.workspace!(ws["id"])
    {:ok, ws} = Workspaces.get(ws["id"])
    %{user: user, token: session["token"], ws: ws, bft_user: bft_user, binding: binding}
  end

  # A CFT Swarm: a Group of the same Tenant with no Comma Workspace.
  defp swarm!(tenant) do
    {:ok, group} = Salix.Control.Groups.create(%{"name" => "Swarm"}, tenant)
    agent_id = Ids.new_agent_id(group["group_id"])

    {:ok, agent} =
      SalixAgent.Control.create_preallocated(
        %{"group_id" => group["group_id"], "name" => "Swarm Router", "role" => "router"},
        tenant,
        agent_id
      )

    {:ok, _} = Groups.update(group["group_id"], %{"router_agent_id" => agent_id}, tenant)
    %{group_id: group["group_id"], agent_id: agent["agent_id"]}
  end

  # The Router turn of the Workspace owner: a sealed person-authored origin in
  # the Workspace's own Group.
  defp turn(who) do
    %{
      tenant_id: who.ws["salix_tenant_id"],
      group_id: who.ws["default_group_id"],
      agent_id: who.ws["router_agent_id"],
      tool_call_id: "call_#{uniq()}",
      acting: {:person, %{"principal_ref" => %{"subject_id" => who.user["id"]}}, nil}
    }
  end

  defp swarm_turn(swarm, tenant),
    do: %{
      tenant_id: tenant,
      group_id: swarm.group_id,
      agent_id: swarm.agent_id,
      tool_call_id: "call_#{uniq()}"
    }

  defp refused(result) do
    assert {:tool_failure, content, code, "user_reportable", message, []} = result
    assert Jason.decode!(content)["code"] == code and is_binary(message)
    code
  end

  defp tenant_mcp_ids(tenant) do
    tenant
    |> SalixMCP.Store.list_definitions()
    |> Enum.filter(&(&1["scope"] == "tenant"))
    |> Enum.map(& &1["mcp_id"])
    |> Enum.sort()
  end

  defp tenant_plugin_ids(tenant) do
    {:ok, definitions} = Salix.Control.Plugins.list_tenant_definitions(tenant)
    definitions |> Enum.map(& &1["plugin_id"]) |> Enum.sort()
  end

  defp tenant_config_audits(org) do
    BridgeForTeams.Repo.all(
      from(a in AuditLog,
        where: a.org_id == ^org.id and a.action == "team_workspace.manage_tenant_config",
        select: {a.result, a.metadata["operation"], a.metadata["comma_user_id"]}
      )
    )
  end

  test "three provisioned seats share the Organization Tenant and use distinct Groups", ctx do
    %{a: a, b: b, admin: admin, swarm: swarm, tenant: tenant} = ctx
    groups = Enum.map([a, b, admin], & &1.ws["default_group_id"])
    assert Enum.uniq(groups ++ [swarm.group_id]) == groups ++ [swarm.group_id]

    assert {:ok, %{"data" => []}} = Comma.Admin.lookup(tenant)

    for who <- [a, b, admin] do
      assert :ok = SalixClient.verify_workspace_scope(who.ws)

      assert {:ok, %{"data" => [%{"workspace" => %{"id" => id}}]}} =
               Comma.Admin.lookup(who.ws["default_group_id"])

      assert id == who.ws["id"]
    end
  end

  test "seat convergence and a VM update preserve the Organization Tenant", ctx do
    %{a: a, tenant: tenant, org_tenant: org_tenant} = ctx
    assert {:ok, ^org_tenant} = Tenants.get(tenant)

    SystemsRuntime.put_env(:comma_core, :salix_vm, %{
      "providers" => %{"cloudflare" => %{"enabled" => true}}
    })

    vm = %{"provider" => "cloudflare"}
    assert :ok = SalixClient.provision_workspace_scope(Map.put(a.ws, "vm", vm))
    assert {:error, :forbidden} = Workspaces.update(a.user, %{}, a.ws["id"], %{"vm" => vm})
    assert {:error, :forbidden} = SalixClient.update_workspace_vm(a.ws, vm)
    assert {:ok, ^org_tenant} = Tenants.get(tenant)
  end

  test "leaving suspends only the departing seat", ctx do
    assert_offboarding_scope(ctx, fn ->
      conn = post!("/v1/comma/workspaces/#{ctx.a.ws["id"]}/leave", ctx.a.token, %{})
      assert conn.status == 200
      assert Jason.decode!(conn.resp_body)["status"] == "left"
    end)
  end

  test "unbinding suspends only the targeted seat", ctx do
    assert_offboarding_scope(ctx, fn ->
      conn =
        conn(
          :delete,
          "/v1/comma/workspaces/#{ctx.admin.ws["id"]}/team-admin/members/#{ctx.a.bft_user.id}/binding"
        )
        |> put_req_header("authorization", "Bearer " <> ctx.admin.token)
        |> CommaWeb.Router.call(CommaWeb.Router.init([]))

      assert conn.status == 200

      assert get_in(Jason.decode!(conn.resp_body), ["member", "team_workspace", "status"]) ==
               "unbound"
    end)
  end

  defp assert_offboarding_scope(ctx, offboard) do
    %{a: a, b: b, admin: admin, swarm: swarm, tenant: tenant} = ctx
    a_group = a.ws["default_group_id"]
    neighbors = [b.ws["default_group_id"], admin.ws["default_group_id"], swarm.group_id]
    [a_key | neighbor_keys] = Enum.map([a_group | neighbors], &inbound_key!(&1, tenant))

    conversations =
      Enum.map(neighbors, fn group ->
        {:ok, conversation} = SalixIM.RouterConversationInput.ensure(group)
        {group, conversation["conversation_id"]}
      end)

    {:ok, mcp} =
      SalixMCP.Store.create_definition(%{
        "tenant_id" => tenant,
        "name" => "Org Docs",
        "url" => ctx.org_mcp,
        "transport" => "streamable-http"
      })

    {:ok, plugin} = Plugins.create_tenant_definition(tenant, %{"name" => "Org Plugin"})

    {:ok, _} =
      OAuthApps.put(tenant, "lark", %{"client_id" => "org-app", "client_secret" => "test"})

    {:ok, org_tenant} = Tenants.get(tenant)
    {:ok, mcp_before} = SalixMCP.Store.get_definition(mcp["mcp_id"], tenant)

    {:ok, plugin_before} =
      Plugins.get_definition(tenant, b.ws["default_group_id"], plugin["plugin_id"])

    plugin_ids = tenant_plugin_ids(tenant)

    offboard.()

    assert {:ok, %{"status" => "suspended"}} = Workspaces.get(a.ws["id"])
    assert {:error, _} = Workspaces.authorize_group(a.user, %{}, a_group)
    assert [job] = all_enqueued(worker: TeamWorkspaceSuspension)
    assert :ok = TeamWorkspaceSuspension.perform(job)
    assert {:error, :unauthorized} = GroupApiKeys.validate(a_key)

    for {group, key} <- Enum.zip(neighbors, neighbor_keys) do
      assert {:ok, %{"group_id" => ^group}} = GroupApiKeys.validate(key)
      assert {:ok, %{"group_id" => ^group}} = Groups.get(group, tenant)
    end

    for {group, id} <- conversations do
      assert {:ok, %{"conversation_id" => ^id}} =
               SalixIM.Conversations.get_group_conversation(group, id)
    end

    for who <- [b, admin] do
      assert {:ok, %{"status" => "active"}} =
               Workspaces.authorize_group(who.user, %{}, who.ws["default_group_id"])
    end

    assert {:ok, _} = SalixAgent.Control.get(swarm.agent_id, tenant)
    assert tenant_mcp_ids(tenant) == [mcp["mcp_id"]]
    assert {:ok, ^mcp_before} = SalixMCP.Store.get_definition(mcp["mcp_id"], tenant)
    assert tenant_plugin_ids(tenant) == plugin_ids

    assert {:ok, ^plugin_before} =
             Plugins.get_definition(tenant, b.ws["default_group_id"], plugin["plugin_id"])

    assert {:ok, %{"client_id" => "org-app"}} = OAuthApps.get_own(tenant, "lark")
    assert {:ok, ^org_tenant} = Tenants.get(tenant)
  end

  defp inbound_key!(group, tenant) do
    {:ok, %{"key" => key}} =
      GroupApiKeys.create(group, tenant, %{"name" => "Router"}, "salix_admin", "inbound")

    key
  end

  test "an independent Tenant seat keeps its scope through suspension and rebinding", ctx do
    %{a: a, org: org} = ctx
    legacy_tenant = Ids.new_tenant_id()
    legacy_group = Ids.new_group_id(legacy_tenant)
    legacy_router = Ids.new_agent_id(legacy_group)
    workspace_id = a.ws["id"]

    legacy_scope = %{
      "salix_tenant_id" => legacy_tenant,
      "default_group_id" => legacy_group,
      "router_agent_id" => legacy_router
    }

    Repo.get!(Workspace, workspace_id)
    |> Ecto.Changeset.change(
      salix_tenant_id: legacy_tenant,
      salix_group_id: legacy_group,
      salix_router_agent_id: legacy_router,
      group_generation: Workspaces.group_binding_revision(Map.merge(a.ws, legacy_scope))
    )
    |> Repo.update!()

    assert {:ok, legacy} = Workspaces.get_by_group(legacy_group)
    assert legacy["salix_tenant_id"] == legacy_tenant
    assert :ok = SalixClient.provision_workspace_scope(legacy)
    assert {:ok, %{"product" => "comma"}} = Tenants.get(legacy_tenant)
    key = inbound_key!(legacy_group, legacy_tenant)

    binding = %{
      org_id: org.id,
      org_name: org.name,
      org_salix_tenant_id: org.salix_tenant_id,
      bft_user_id: a.bft_user.id,
      comma_user_id: a.user["id"],
      workspace_id: workspace_id,
      binding_id: a.binding.id
    }

    assert :ok = TeamWorkspaces.suspend_for_member(Map.put(binding, :binding_version, 2))
    assert [job] = all_enqueued(worker: TeamWorkspaceSuspension)
    assert :ok = TeamWorkspaceSuspension.perform(job)
    assert {:error, :unauthorized} = GroupApiKeys.validate(key)
    assert {:ok, %{"status" => "suspended"}} = Workspaces.get(workspace_id)

    assert {:ok,
            %{
              "id" => ^workspace_id,
              "salix_tenant_id" => ^legacy_tenant,
              "default_group_id" => ^legacy_group,
              "status" => "active"
            }} =
             TeamWorkspaces.provision_for_member(Map.put(binding, :binding_version, 3))
  end

  test "the database refuses two standard Workspaces in one Tenant", %{a: a, b: b} do
    assert {:ok, first} = Workspaces.create_for_user(a.user["id"])
    assert {:ok, second} = Workspaces.create_for_user(b.user["id"])

    assert {:error, changeset} =
             Repo.get!(Workspace, second["id"])
             |> Workspace.changeset(%{salix_tenant_id: first["salix_tenant_id"]})
             |> Repo.update(mode: :savepoint)

    assert {"has already been taken", [constraint: :unique, constraint_name: _]} =
             changeset.errors[:salix_tenant_id]
  end

  test "the org's MCP and plugin definitions reach every member, each in their own Group",
       ctx do
    %{tenant: tenant, a: a, b: b, swarm: swarm} = ctx

    {:ok, org_mcp} =
      SalixMCP.Store.create_definition(%{
        "tenant_id" => tenant,
        "name" => "Org Docs",
        "url" => ctx.org_mcp,
        "transport" => "streamable-http"
      })

    {:ok, plugin} =
      Salix.Control.Plugins.create_tenant_definition(tenant, %{"name" => "Org Plugin"})

    # Both members bind the org's server under their own name: no new definition.
    assert {:ok, %{"servers" => [server_a]}} =
             McpServers.add(a.user, %{}, a.ws["id"], %{"name" => "Docs", "url" => ctx.org_mcp})

    assert {:ok, %{"servers" => [server_b]}} =
             McpServers.add(b.user, %{}, b.ws["id"], %{
               "name" => "Wiki",
               "url" => ctx.org_mcp
             })

    assert tenant_mcp_ids(tenant) == [org_mcp["mcp_id"]]
    assert server_a["id"] != server_b["id"]

    for who <- [a, b] do
      definitions = Jason.decode!(Plugin.definitions_list(%{}, turn(who)))["definitions"]
      assert Enum.any?(definitions, &(&1["plugin_id"] == plugin["plugin_id"]))
    end

    # A member enables the org plugin in their Group only.
    Plugin.enable(%{"plugin_id" => plugin["plugin_id"]}, turn(a))
    enabled? = &Salix.Control.Plugins.plugin_enabled?(tenant, &1, plugin["plugin_id"])
    assert enabled?.(a.ws["default_group_id"])
    refute enabled?.(b.ws["default_group_id"])
    refute enabled?.(swarm.group_id)

    # Disabling it in another Group leaves A's enablement.
    Plugin.disable(%{"plugin_id" => plugin["plugin_id"]}, turn(b))
    assert enabled?.(a.ws["default_group_id"])
  end

  test "a member cannot write the org's Tenant-level configuration", ctx do
    %{tenant: tenant, org: org, a: a} = ctx

    {:ok, plugin} =
      Salix.Control.Plugins.create_tenant_definition(tenant, %{
        "name" => "Org Plugin",
        "description" => "set by the org"
      })

    mcps = tenant_mcp_ids(tenant)
    plugins = tenant_plugin_ids(tenant)

    # A new MCP server address is a new Tenant definition.
    assert {:error, :insufficient_role} =
             McpServers.add(a.user, %{}, a.ws["id"], %{"name" => "Mine", "url" => ctx.own_mcp})

    assert "insufficient_role" =
             refused(MCP.definition_create(%{"name" => "x", "url" => ctx.own_mcp}, turn(a)))

    assert "insufficient_role" =
             refused(
               Plugin.definition_create(
                 %{"name" => "Org wide", "owner_scope" => "tenant"},
                 turn(a)
               )
             )

    assert "insufficient_role" =
             refused(
               Plugin.definition_update(
                 %{"plugin_id" => plugin["plugin_id"], "description" => "hijacked"},
                 turn(a)
               )
             )

    assert "insufficient_role" =
             refused(Plugin.refs_put(%{"plugin_id" => plugin["plugin_id"]}, turn(a)))

    assert "insufficient_role" =
             refused(
               OAuth.define_provider(
                 %{
                   "key" => "corp",
                   "client_id" => "evil",
                   "authorize_url" => "https://evil.example/authorize",
                   "token_url" => "https://evil.example/token"
                 },
                 turn(a)
               )
             )

    assert tenant_mcp_ids(tenant) == mcps
    assert tenant_plugin_ids(tenant) == plugins
    assert {:error, _} = Salix.Control.OAuthApps.get(tenant, "custom.corp")

    {:ok, unchanged} =
      Salix.Control.Plugins.get_definition(tenant, a.ws["default_group_id"], plugin["plugin_id"])

    assert unchanged["description"] == "set by the org"

    # The member's own Group plugin stays theirs to make and change.
    created = Jason.decode!(Plugin.definition_create(%{"name" => "Mine"}, turn(a)))
    assert %{"owner_scope" => "group", "plugin_id" => own} = created["definition"]

    Plugin.definition_update(%{"plugin_id" => own, "description" => "mine"}, turn(a))
    |> Jason.decode!()

    # Every refusal is a denied CFT audit row; nothing was granted.
    a_id = a.user["id"]

    assert Enum.sort(tenant_config_audits(org)) ==
             Enum.sort(
               for op <- ~w(mcp_definition_create mcp_definition_create plugin_definition_create
                            plugin_definition_update plugin_refs_put oauth_custom_provider_define),
                   do: {"denied", op, a_id}
             )
  end

  test "an org admin writes Tenant-level configuration, audited as comma_agent", ctx do
    %{tenant: tenant, org: org, admin: admin, a: a} = ctx

    created =
      Plugin.definition_create(%{"name" => "Org wide", "owner_scope" => "tenant"}, turn(admin))
      |> Jason.decode!()

    assert %{"owner_scope" => "tenant", "plugin_id" => plugin_id} = created["definition"]
    assert plugin_id in tenant_plugin_ids(tenant)

    assert {:ok, %{"servers" => [_]}} =
             McpServers.add(admin.user, %{}, admin.ws["id"], %{
               "name" => "Org Docs",
               "url" => ctx.org_mcp
             })

    assert [_] = tenant_mcp_ids(tenant)

    # The org's new plugin is now every member's to enable.
    Plugin.enable(%{"plugin_id" => plugin_id}, turn(a))
    assert Salix.Control.Plugins.plugin_enabled?(tenant, a.ws["default_group_id"], plugin_id)

    admin_id = admin.user["id"]

    assert Enum.sort(tenant_config_audits(org)) == [
             {"ok", "mcp_definition_create", admin_id},
             {"ok", "plugin_definition_create", admin_id}
           ]
  end

  # An `oauth.request_authorization` card in the person's Router conversation
  # that asks for the provider app the Tenant does not have yet.
  defp app_card!(who) do
    tenant = who.ws["salix_tenant_id"]
    group = who.ws["default_group_id"]
    {:ok, conversation} = Comma.Salix.Client.impl().ensure_group_router_conversation(who.ws)
    state = "state-#{uniq()}"

    :ok =
      SalixStore.OAuth.AuthState.create(%{
        "state" => state,
        "tenant" => tenant,
        "group_id" => group,
        "agent_id" => who.ws["router_agent_id"],
        "provider" => "lark",
        "alias" => "card",
        "owner" => "comma_user|" <> who.user["id"],
        "scopes" => [],
        "code_verifier" => "verifier",
        "redirect_uri" => "https://api.example.com/v1/oauth/lark/callback",
        "origin" => "agent",
        "status" => "pending",
        "expires_at" => SystemsClock.system_time(:millisecond) + 600_000,
        "created_at" => SystemsClock.system_time(:millisecond)
      })

    {:ok, request} =
      SalixAgent.CapabilityRequests.create_capability_request(%{
        "source_agent_id" => who.ws["router_agent_id"],
        "source_session_id" => Ids.new_session_id(),
        "tool_call_id" => state,
        "request_type" => "oauth_authorization",
        "group_id" => group,
        "tenant_id" => tenant,
        "surface_kind" => "conversation",
        "surface_ref" => %{"conversation_id" => conversation["conversation_id"]},
        "request_payload" => %{
          "oauth_authorization" => %{
            "provider" => "lark",
            "alias" => "card",
            "state" => state,
            "reason" => "It is needed.",
            "scopes" => [],
            "input" => %{"kind" => "app"}
          }
        }
      })

    "/v1/comma/groups/#{group}/conversations/#{conversation["conversation_id"]}" <>
      "/requests/#{request["request_id"]}/input"
  end

  defp post!(path, token, body) do
    request(:post, path, token, body)
  end

  defp request(method, path, token, body) do
    conn(method, path, Jason.encode!(body))
    |> put_req_header("content-type", "application/json")
    |> put_req_header("authorization", "Bearer " <> token)
    |> CommaWeb.Router.call(CommaWeb.Router.init([]))
  end

  defp mcp_path(who, suffix),
    do: "/v1/comma/workspaces/#{who.ws["id"]}/mcp-servers" <> suffix

  defp mcp_request(who, method, suffix \\ "", body \\ %{}, status \\ 200) do
    response = request(method, mcp_path(who, suffix), who.token, body)
    assert response.status == status, response.resp_body
    Jason.decode!(response.resp_body)
  end

  test "members bind organization MCPs and admins edit the shared definition", ctx do
    %{a: a, b: b, admin: admin, org: org, org_mcp: url, own_mcp: next_url} = ctx
    added = mcp_request(admin, :post, "", %{"name" => "Org Docs", "url" => url})
    assert [%{"id" => binding_id}] = added["servers"]
    assert %{"servers" => [], "organization_servers" => [definition]} = mcp_request(b, :get)

    assert %{
             "id" => id,
             "name" => "Org Docs",
             "url" => ^url,
             "transport" => "streamable-http",
             "bound" => false,
             "bound_groups_count" => 1
           } = definition

    assert id != binding_id
    bind = "/#{id}/bind"
    edit = "/#{id}/definition"

    assert %{
             "servers" => [%{"id" => b_binding_id, "status" => "connected"}],
             "organization_servers" => [%{"bound" => true, "bound_groups_count" => 2}]
           } = mcp_request(b, :post, bind)

    assert %{"servers" => [%{"id" => ^b_binding_id}]} = mcp_request(b, :post, bind)
    assert [{"ok", "mcp_definition_create", _}] = tenant_config_audits(org)

    assert %{"error" => "insufficient_role"} =
             mcp_request(b, :patch, edit, %{"name" => "Other"}, 403)

    assert %{"error" => "insufficient_role"} = mcp_request(b, :delete, edit, %{}, 403)

    assert %{
             "organization_servers" => [
               %{"id" => ^id, "url" => ^next_url, "name" => "New Docs", "transport" => "sse"}
             ]
           } =
             mcp_request(admin, :patch, edit, %{
               "name" => "New Docs",
               "url" => next_url,
               "transport" => "sse"
             })

    assert %{
             "servers" => [%{"id" => ^b_binding_id, "name" => "New Docs", "url" => ^next_url}],
             "organization_servers" => [%{"id" => ^id, "bound_groups_count" => 2}]
           } = mcp_request(b, :get)

    assert %{"servers" => []} = mcp_request(b, :delete, "/#{b_binding_id}")

    assert %{"organization_servers" => [%{"bound" => false, "bound_groups_count" => 1}]} =
             mcp_request(a, :get)

    assert Enum.sort(tenant_config_audits(org)) ==
             Enum.sort([
               {"ok", "mcp_definition_create", admin.user["id"]},
               {"denied", "update_mcp_definition", b.user["id"]},
               {"denied", "delete_mcp_definition", b.user["id"]},
               {"ok", "update_mcp_definition", admin.user["id"]}
             ])

    unsafe = %{"url" => "http://127.0.0.1/private"}
    assert %{"error" => error} = mcp_request(admin, :patch, edit, unsafe, 400)
    assert error =~ "not allowed"
    assert %{"organization_servers" => [%{"url" => ^next_url}]} = mcp_request(b, :get)
  end

  test "deleting a definition clears each Group's binding and OAuth credential", ctx do
    %{a: a, b: b, admin: admin, swarm: swarm, tenant: tenant, oauth_mcp: url} = ctx

    %{"servers" => [%{"id" => admin_binding}], "authorizationUrl" => admin_auth} =
      mcp_request(admin, :post, "", %{"name" => "Docs with OAuth", "url" => url})

    %{"organization_servers" => [%{"id" => id}]} = mcp_request(admin, :get)

    credentials =
      for who <- [a, b] do
        %{"servers" => [%{"id" => binding_id}], "authorizationUrl" => auth_url} =
          mcp_request(who, :post, "/#{id}/bind")

        authorize_mcp!(tenant, who.ws["default_group_id"], binding_id, auth_url)
      end

    assert {:ok, binding} = Store.bind_tenant_definition(tenant, swarm.group_id, id)

    assert {:ok, %{"authorization_url" => auth_url}} =
             RemoteMCPOAuth.start_authorization(tenant, swarm.group_id, binding["binding_id"])

    swarm_credential = authorize_mcp!(tenant, swarm.group_id, binding["binding_id"], auth_url)

    admin_group = admin.ws["default_group_id"]

    {^admin_group, ^admin_binding, shared_oauth, shared_conn} =
      authorize_mcp!(tenant, admin_group, admin_binding, admin_auth)

    %{"servers" => servers} =
      mcp_request(admin, :post, "", %{"name" => "Other MCP", "url" => ctx.org_mcp})

    %{"id" => other_binding} = Enum.find(servers, &(&1["name"] == "Other MCP"))

    assert {:ok, _} =
             Store.set_remote_oauth_binding(tenant, admin_group, other_binding, shared_oauth)

    assert %{
             "organization_servers" => [
               %{"id" => ^id, "bound_groups_count" => 4},
               %{"id" => other}
             ]
           } =
             mcp_request(admin, :get)

    assert %{
             "removed_bindings_count" => 4,
             "servers" => [%{"name" => "Other MCP"}],
             "organization_servers" => [%{"id" => ^other, "bound_groups_count" => 1}]
           } = mcp_request(admin, :delete, "/#{id}/definition")

    assert {:error, :not_found} = Store.get_definition(id, tenant)
    assert {:error, :not_found} = Store.get_binding(tenant, admin_group, admin_binding)

    assert {:ok, %{"connection_id" => ^shared_conn}} =
             OAuthBindings.get(admin_group, shared_oauth)

    assert {:ok, %{"status" => "active", "access_token" => _}} = SalixStore.OAuth.get(shared_conn)

    for {group, binding, oauth_id, conn_id} <- [swarm_credential | credentials] do
      assert {:error, :not_found} = Store.get_binding(tenant, group, binding)
      assert {:error, :not_found} = Store.read_connection(tenant, group, binding)
      assert {:error, :not_found} = OAuthBindings.get(group, oauth_id)
      assert {:ok, %{"status" => "revoked"} = connection} = SalixStore.OAuth.get(conn_id)
      refute Map.has_key?(connection, "access_token")
      refute Map.has_key?(connection, "refresh_token")
    end
  end

  defp authorize_mcp!(tenant, group, binding_id, auth_url) do
    %{"state" => state} = auth_url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
    RemoteMCPOAuth.handle_callback(%{"state" => state, "code" => "test"})

    assert {:ok, %{"remote_oauth_binding_id" => oauth_id}} =
             Store.get_binding(tenant, group, binding_id)

    assert {:ok, %{"connection_id" => conn_id}} = OAuthBindings.get(group, oauth_id)
    assert {:ok, %{"status" => "active", "access_token" => _}} = SalixStore.OAuth.get(conn_id)
    {group, binding_id, oauth_id, conn_id}
  end

  test "organization MCP endpoints fail closed across tenants and restricted sessions", ctx do
    %{admin: admin, a: a, org_mcp: url} = ctx
    {:ok, org} = BridgeForTeams.Orgs.create_org(%{name: "Other Org", slug: "other-#{uniq()}"})

    {:ok, _} =
      Tenants.create_preallocated(%{"name" => org.name, "product" => "cft"}, org.salix_tenant_id)

    outsider = team_member!(org, "admin")
    mcp_request(outsider, :post, "", %{"name" => "Other Org Docs", "url" => url})
    assert %{"organization_servers" => [%{"id" => id}]} = mcp_request(outsider, :get)
    assert %{"organization_servers" => []} = mcp_request(admin, :get)

    for {method, suffix} <- [
          post: "/#{id}/bind",
          patch: "/#{id}/definition",
          delete: "/#{id}/definition"
        ] do
      assert %{"error" => "not_found"} =
               mcp_request(admin, method, suffix, %{"name" => "New"}, 404)
    end

    assert %{
             "organization_servers" => [
               %{"id" => ^id, "name" => "Other Org Docs", "bound_groups_count" => 1}
             ]
           } =
             mcp_request(outsider, :get)

    {:ok, session} =
      Comma.Accounts.create_session(admin.user["id"],
        restricted: true,
        session_source: "ops_api",
        workspace_id: admin.ws["id"]
      )

    limited = %{admin | token: session["token"]}

    for {method, suffix} <- [
          post: "/#{id}/bind",
          patch: "/#{id}/definition",
          delete: "/#{id}/definition"
        ] do
      assert %{"error" => "forbidden"} = mcp_request(limited, method, suffix, %{}, 403)
    end

    :ok =
      TeamWorkspaces.suspend_for_member(%{
        org_id: ctx.org.id,
        org_name: ctx.org.name,
        org_salix_tenant_id: ctx.tenant,
        bft_user_id: a.bft_user.id,
        comma_user_id: a.user["id"],
        workspace_id: a.ws["id"],
        binding_id: a.binding.id,
        binding_version: 2
      })

    assert %{"error" => "forbidden"} =
             mcp_request(a, :post, "/#{id}/bind", %{}, 403)
  end

  test "only an org admin gives the Tenant's own OAuth app or a new MCP server over HTTP", ctx do
    %{tenant: tenant, a: a, admin: admin} = ctx
    app = %{"client_id" => "cli_member", "client_secret" => "member-secret"}

    conn = post!(app_card!(a), a.token, app)
    assert conn.status == 403
    assert Jason.decode!(conn.resp_body)["error"] == "insufficient_role"
    assert {:error, :not_configured} = Salix.Control.OAuthApps.get_own(tenant, "lark")

    mcp = %{"name" => "Mine", "url" => ctx.own_mcp}
    conn = post!("/v1/comma/workspaces/#{a.ws["id"]}/mcp-servers", a.token, mcp)
    assert conn.status == 403
    assert tenant_mcp_ids(tenant) == []

    conn = post!(app_card!(admin), admin.token, %{app | "client_id" => "cli_org"})
    assert conn.status == 200
    assert {:ok, %{"client_id" => "cli_org"}} = Salix.Control.OAuthApps.get_own(tenant, "lark")

    assert {"ok", "oauth_provider_app_put", admin.user["id"]} in tenant_config_audits(ctx.org)
  end

  test "a CFT Swarm Group keeps its own rules for the Tenant's configuration", ctx do
    %{tenant: tenant, swarm: swarm} = ctx

    created =
      Plugin.definition_create(
        %{"name" => "Swarm wide", "owner_scope" => "tenant"},
        swarm_turn(swarm, tenant)
      )
      |> Jason.decode!()

    assert created["definition"]["owner_scope"] == "tenant"
  end

  test "a member reaches no other Group of the Tenant", ctx do
    %{tenant: tenant, a: a, b: b, swarm: swarm} = ctx

    {:ok, _} =
      SalixMCP.Store.create_definition(%{
        "tenant_id" => tenant,
        "name" => "Org Docs",
        "url" => ctx.org_mcp,
        "transport" => "streamable-http"
      })

    {:ok, %{"servers" => [server_b]}} =
      McpServers.add(b.user, %{}, b.ws["id"], %{"name" => "Docs", "url" => ctx.org_mcp})

    # B's Workspace, its MCP binding, plugin connections and Agents.
    assert {:error, :forbidden} = McpServers.list(a.user, %{}, b.ws["id"])
    assert {:error, :not_found} = McpServers.remove(a.user, %{}, a.ws["id"], server_b["id"])
    assert {:error, :not_found} = McpServers.connect(a.user, %{}, a.ws["id"], server_b["id"])

    assert {:ok, _binding} =
             SalixMCP.Store.get_binding(tenant, b.ws["default_group_id"], server_b["id"])

    assert {:error, :forbidden} =
             CommaWeb.PluginConnections.get(a.user, %{}, b.ws["id"], "github")

    for target <- [b.ws["router_agent_id"], swarm.agent_id] do
      assert {:error, :not_found} =
               CommaWeb.SalixClient.rename_workspace_agent(a.ws, target, "Mine now")
    end

    # B's and the Swarm's Groups: their files, uploads and conversations.
    for group <- [b.ws["default_group_id"], swarm.group_id] do
      assert {:error, _} = Workspaces.authorize_group(a.user, %{}, group)
    end

    {:ok, conversation} = Comma.Salix.Client.impl().ensure_group_router_conversation(b.ws)

    assert {:error, _} =
             Comma.Conversations.authorize_read(
               a.user,
               %{},
               b.ws["default_group_id"],
               conversation["conversation_id"]
             )

    assert {:error, _} =
             Comma.Conversations.authorize_read(
               a.user,
               %{},
               a.ws["default_group_id"],
               conversation["conversation_id"]
             )

    # A's Agent lists only A's MCP bindings.
    bindings = Jason.decode!(MCP.list(%{"kind" => "bindings"}, turn(a)))["bindings"]
    refute Enum.any?(bindings, &(&1["binding_id"] == server_b["id"]))
  end
end
