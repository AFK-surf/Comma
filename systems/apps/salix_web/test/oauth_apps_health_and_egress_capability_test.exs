defmodule SalixWeb.OAuthAppsHealthAndEgressCapabilityTest do
  use ExUnit.Case, async: false

  alias Salix.Control.{Groups, OAuthApps, OAuthBindings}
  alias SalixStore.OAuth.LarkSuite.{AppScopes, OrgPolicy, ScopeCatalog}

  defmodule FakeWorkspaces do
    def get_by_group(group_id) do
      if group_id == :persistent_term.get({__MODULE__, :team_group_id}, nil) do
        {:ok, %{"kind" => "team", "org_id" => "org-health-1"}}
      else
        {:error, :not_found}
      end
    end
  end

  defmodule CountingCftBridge do
    def member_im_policy(_org_id) do
      if counter = :persistent_term.get({__MODULE__, :counter}, nil) do
        :atomics.add(counter, 1, 1)
      end

      case :persistent_term.get({__MODULE__, :mode}, :ok) do
        {:ok, policy} -> {:ok, policy}
        :unavailable -> {:error, :bft_subsystem_unavailable}
      end
    end
  end

  setup do
    prev_s3 = SystemsRuntime.get_env(:salix_store, :s3_backend)
    prev_ws = SystemsRuntime.get_env(:salix_agent, :workspaces_mod)
    prev_cft = SystemsRuntime.get_env(:comma_core, :cft_bridge_mod)
    prev_scopes_fn = SystemsRuntime.get_env(:salix_store, :lark_app_scopes_fn)

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    start_supervised!(SalixStore.S3.Fake)
    :ok = SalixStore.S3.Fake.reset()
    AppScopes.create_cache()
    AppScopes.reset_cache()

    SystemsRuntime.put_env(:salix_agent, :workspaces_mod, FakeWorkspaces)
    SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, CountingCftBridge)

    counter = :atomics.new(1, [])
    :persistent_term.put({CountingCftBridge, :counter}, counter)

    :persistent_term.put(
      {CountingCftBridge, :mode},
      {:ok,
       %{
         require_directory_email_match: false,
         personal_im_attribution_suffix: false,
         disabled_personal_im_capabilities: []
       }}
    )

    on_exit(fn ->
      AppScopes.reset_cache()
      :persistent_term.erase({FakeWorkspaces, :team_group_id})
      :persistent_term.erase({CountingCftBridge, :counter})
      :persistent_term.erase({CountingCftBridge, :mode})

      for {app, key, prev} <- [
            {:salix_store, :s3_backend, prev_s3},
            {:salix_agent, :workspaces_mod, prev_ws},
            {:comma_core, :cft_bridge_mod, prev_cft},
            {:salix_store, :lark_app_scopes_fn, prev_scopes_fn}
          ] do
        if is_nil(prev),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, prev)
      end
    end)

    %{counter: counter}
  end

  test "OAuthApps.health_check/3 never falls back to deployment default and redacts secrets on error" do
    tenant_id = "ten-" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))
    secret_val = "super_secret_should_never_leak_9876"

    # Even if a deployment default exists, health_check uses get_own/2 only!
    {:ok, _} =
      OAuthApps.put_default("feishu", %{
        "client_id" => "cli_default_only",
        "client_secret" => "sec_default_only"
      })

    SystemsRuntime.put_env(:salix_store, :lark_app_scopes_fn, fn _provider, _app ->
      flunk("must not make outbound HTTP when tenant own app is not configured")
    end)

    assert {:ok,
            %{"configured" => false, "probe_status" => "not_configured", "provider" => "feishu"}} =
             OAuthApps.health_check(tenant_id, "feishu")

    # Configure tenant's own app
    {:ok, _} =
      OAuthApps.put(tenant_id, "feishu", %{
        "client_id" => "cli_tenant_own",
        "client_secret" => secret_val
      })

    SystemsRuntime.put_env(:salix_store, :lark_app_scopes_fn, fn "feishu", app ->
      assert app["client_id"] == "cli_tenant_own"

      {:ok,
       %{user: ScopeCatalog.desired_default_user_scopes(), tenant: ["contact:user.id:readonly"]}}
    end)

    assert {:ok,
            %{
              "configured" => true,
              "probe_status" => "ok",
              "all_ok" => false,
              "missing_batch_import_json" => json
            }} =
             OAuthApps.health_check(tenant_id, "feishu", disabled_capabilities: ["docs_write"])

    assert is_binary(json)
    refute json =~ secret_val

    # Probe error must never leak client_secret
    SystemsRuntime.put_env(:salix_store, :lark_app_scopes_fn, fn "feishu", _app ->
      {:error, {:tenant_token_request, secret_val}}
    end)

    assert {:ok,
            %{
              "configured" => true,
              "probe_status" => "error",
              "error_code" => "tenant_token_request_failed"
            } = err_report} =
             OAuthApps.health_check(tenant_id, "feishu", refresh: true)

    refute Jason.encode!(err_report) =~ secret_val
  end

  test "OrgPolicy.path_capability/2 classifies :core user_info, doc_wiki/docs-api reads, and unknown paths" do
    assert OrgPolicy.path_capability("GET", "/open-apis/authen/v1/user_info") == :core

    assert OrgPolicy.path_capability("POST", "/open-apis/search/v2/doc_wiki/search") ==
             "docs_read"

    assert OrgPolicy.path_capability("GET", "/open-apis/suite/docs-api/meta") == "docs_read"
    assert OrgPolicy.path_capability("GET", "/open-apis/unknown/v1/secret") == nil
  end

  test "MCPCredentials.resolve/1 fails closed for <provider>-member when org disables any capability or policy is unavailable" do
    alias Salix.Bindings.MCPCredentials

    {:ok, %{"tenant_id" => tenant_id}} = Salix.Control.Tenants.create(%{"name" => "MCP Tenant"})
    {:ok, group} = Groups.create(%{"name" => "MCP Team Group"}, tenant_id)
    group_id = group["group_id"]
    :persistent_term.put({FakeWorkspaces, :team_group_id}, group_id)

    for provider <- ["feishu", "lark"] do
      conn_id =
        "conn-mcp-#{provider}-" <>
          Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

      :ok =
        SalixStore.OAuth.put(conn_id, %{
          "connection_id" => conn_id,
          "tenant" => tenant_id,
          "provider" => provider,
          "access_token" => "u-mcp-ro-token",
          "status" => "active",
          "scopes" => ["docx:document:readonly"],
          "expires_at" => SystemsClock.system_time(:millisecond) + 3_600_000
        })

      {:ok, binding, _prev} =
        OAuthBindings.put(tenant_id, group_id, provider, "#{provider}-member", conn_id)

      mcp_binding = %{
        "tenant_id" => tenant_id,
        "group_id" => group_id,
        "oauth_binding_refs" => %{
          "TOKEN" => %{
            "binding_id" => binding["binding_id"],
            "provider" => provider,
            "credential" => "access_token"
          }
        }
      }

      # Disabled capability -> external MCP resolve/1 refused fail-closed, resolve_internal/1 still allowed
      :persistent_term.put(
        {CountingCftBridge, :mode},
        {:ok,
         %{
           require_directory_email_match: false,
           personal_im_attribution_suffix: false,
           disabled_personal_im_capabilities: ["docs_write"]
         }}
      )

      assert {:error, {:missing_oauth, msg}} = MCPCredentials.resolve(mcp_binding)
      assert msg =~ "organization policy disables personal IM capabilities"
      assert {:ok, %{"TOKEN" => "u-mcp-ro-token"}} = MCPCredentials.resolve_internal(mcp_binding)

      # Policy unavailable -> external MCP resolve/1 refused fail-closed
      :persistent_term.put({CountingCftBridge, :mode}, :unavailable)
      assert {:error, {:missing_oauth, msg2}} = MCPCredentials.resolve(mcp_binding)
      assert msg2 =~ "unavailable"
    end
  end

  test "MCPCredentials.resolve/1 refuses IM-send-scoped tokens in team WS except official Slack MCP" do
    alias Salix.Bindings.MCPCredentials

    {:ok, %{"tenant_id" => tenant_id}} =
      Salix.Control.Tenants.create(%{"name" => "MCP Team Send"})

    {:ok, group} = Groups.create(%{"name" => "MCP Team Send Group"}, tenant_id)
    group_id = group["group_id"]
    :persistent_term.put({FakeWorkspaces, :team_group_id}, group_id)

    :persistent_term.put(
      {CountingCftBridge, :mode},
      {:ok,
       %{
         require_directory_email_match: false,
         personal_im_attribution_suffix: false,
         disabled_personal_im_capabilities: []
       }}
    )

    for {provider, alias_name, scopes, raw_token} <- [
          {"feishu", "feishu-member", ["im:message.send_as_user"], "u-team-send-f"},
          {"lark", "lark-member", ["im:message"], "u-team-send-l"},
          {"slack", "slack", ["channels:read", "chat:write"], "xoxp-team-send-s"}
        ] do
      conn_id =
        "conn-team-mcp-send-#{provider}-" <>
          Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

      :ok =
        SalixStore.OAuth.put(conn_id, %{
          "connection_id" => conn_id,
          "tenant" => tenant_id,
          "provider" => provider,
          "access_token" => raw_token,
          "slack_user_token" => raw_token,
          "status" => "active",
          "scopes" => scopes,
          "expires_at" => SystemsClock.system_time(:millisecond) + 3_600_000
        })

      {:ok, binding, _prev} =
        OAuthBindings.put(tenant_id, group_id, provider, alias_name, conn_id)

      custom_binding = %{
        "tenant_id" => tenant_id,
        "group_id" => group_id,
        "mcp_id" => "mcp1_custom_server",
        "target_ref" => "remote:custom",
        "placement" => "server",
        "oauth_binding_refs" => %{
          "TOKEN" => %{
            "binding_id" => binding["binding_id"],
            "provider" => provider,
            "credential" => "access_token"
          }
        }
      }

      assert {:error, {:missing_oauth, msg}} = MCPCredentials.resolve(custom_binding)
      assert msg =~ "cannot be injected into"
      assert {:ok, %{"TOKEN" => ^raw_token}} = MCPCredentials.resolve_internal(custom_binding)

      if provider == "slack" do
        official_slack_binding =
          Map.merge(custom_binding, %{
            "mcp_id" => "mcp1_0000000000000000008",
            "target_ref" => "remote:slack",
            "placement" => "server"
          })

        assert {:ok, %{"TOKEN" => ^raw_token}} = MCPCredentials.resolve(official_slack_binding)
      end
    end

    # require_directory_email_match: true is also enforced for feishu-member MCP injection.
    :persistent_term.put(
      {CountingCftBridge, :mode},
      {:ok,
       %{
         require_directory_email_match: true,
         personal_im_attribution_suffix: false,
         disabled_personal_im_capabilities: []
       }}
    )

    unverified_id =
      "conn-mcp-unver-" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

    :ok =
      SalixStore.OAuth.put(unverified_id, %{
        "connection_id" => unverified_id,
        "tenant" => tenant_id,
        "provider" => "feishu",
        "access_token" => "u-unver",
        "status" => "active",
        "verification_method" => "browser_oauth",
        "scopes" => ["docx:document:readonly"],
        "expires_at" => SystemsClock.system_time(:millisecond) + 3_600_000
      })

    {:ok, unver_binding, _prev} =
      OAuthBindings.put(tenant_id, group_id, "feishu", "feishu-member", unverified_id)

    assert {:error, {:missing_oauth, dir_msg}} =
             MCPCredentials.resolve(%{
               "tenant_id" => tenant_id,
               "group_id" => group_id,
               "mcp_id" => "mcp1_custom_server",
               "target_ref" => "remote:custom",
               "placement" => "server",
               "oauth_binding_refs" => %{
                 "TOKEN" => %{
                   "binding_id" => unver_binding["binding_id"],
                   "provider" => "feishu",
                   "credential" => "access_token"
                 }
               }
             })

    assert dir_msg =~ "directory-email-verified"
  end

  test "OAuthCredentials.resolve_for_call/3 enforces live require_directory_email_match: true (refuses browser_oauth, allows device_directory_email)" do
    {:ok, %{"tenant_id" => tenant_id}} =
      Salix.Control.Tenants.create(%{"name" => "Test Tenant DirMatch"})

    {:ok, group} = Groups.create(%{"name" => "Team Group DirMatch"}, tenant_id)
    group_id = group["group_id"]
    :persistent_term.put({FakeWorkspaces, :team_group_id}, group_id)

    agent =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        "role" => "worker"
      })

    owner = SalixAgent.Principal.encode!({:comma_user, "usr_dir_match"})

    ctx = %{
      agent_id: agent["agent_id"],
      acting:
        {:person,
         %{
           "provider" => "internal",
           "principal_ref" => %{"kind" => "comma_user", "subject_id" => "usr_dir_match"}
         }, nil}
    }

    :persistent_term.put(
      {CountingCftBridge, :mode},
      {:ok,
       %{
         require_directory_email_match: true,
         personal_im_attribution_suffix: false,
         disabled_personal_im_capabilities: []
       }}
    )

    # OrgPolicy.check_member_connection/2 must fail closed on nil connection record.
    assert {:error, :directory_email_verification_required} =
             OrgPolicy.check_member_connection(group_id, nil)

    for provider <- ["feishu", "lark"] do
      unverified_conn =
        "conn-unverified-#{provider}-" <>
          Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

      :ok =
        SalixStore.OAuth.put(unverified_conn, %{
          "connection_id" => unverified_conn,
          "tenant" => tenant_id,
          "provider" => provider,
          "access_token" => "u-unverified-token",
          "owner" => owner,
          "verification_method" => "browser_oauth",
          "status" => "active"
        })

      {:ok, _b1, _} =
        OAuthBindings.put(tenant_id, group_id, provider, "#{provider}-member", unverified_conn)

      entries = [
        %{
          "env_var" => "TOKEN",
          "provider" => provider,
          "alias" => "#{provider}-member",
          "value" => "access_token"
        }
      ]

      assert {:error, msg} =
               SalixAgent.OAuthCredentials.resolve_for_call(ctx, agent["agent_id"], entries)

      assert msg =~ "directory-email-verified"

      verified_conn =
        "conn-verified-#{provider}-" <>
          Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

      :ok =
        SalixStore.OAuth.put(verified_conn, %{
          "connection_id" => verified_conn,
          "tenant" => tenant_id,
          "provider" => provider,
          "access_token" => "u-verified-token",
          "owner" => owner,
          "verification_method" => "device_directory_email",
          "status" => "active"
        })

      {:ok, _b2, _} =
        OAuthBindings.put(tenant_id, group_id, provider, "#{provider}-member", verified_conn)

      assert {:ok, %{"TOKEN" => "u-verified-token"}} =
               SalixAgent.OAuthCredentials.resolve_for_call(ctx, agent["agent_id"], entries)
    end
  end

  defmodule PersonalWorkspaceStub do
    def get_by_group(gid) do
      if gid == :persistent_term.get({__MODULE__, :personal_group_id}, nil),
        do: {:ok, %{"kind" => "standard", "status" => "active"}},
        else: {:error, :not_found}
    end

    def sole_owner_user_id(gid) do
      if gid == :persistent_term.get({__MODULE__, :personal_group_id}, nil),
        do: {:ok, "usr_personal_owner"},
        else: {:error, :not_found}
    end
  end

  test "MCPCredentials.resolve/1 allows IM write tokens in personal WS" do
    alias Salix.Bindings.MCPCredentials

    {:ok, %{"tenant_id" => tenant_id}} =
      Salix.Control.Tenants.create(%{"name" => "Personal MCP Tenant"})

    {:ok, group} = Groups.create(%{"name" => "Personal MCP Group"}, tenant_id)
    group_id = group["group_id"]

    SystemsRuntime.put_env(:salix_agent, :workspaces_mod, PersonalWorkspaceStub)
    :persistent_term.put({PersonalWorkspaceStub, :personal_group_id}, group_id)
    on_exit(fn -> :persistent_term.erase({PersonalWorkspaceStub, :personal_group_id}) end)

    for {provider, alias_name, scopes, raw_token} <- [
          {"feishu", "feishu-member", ["im:message", "im:message.send_as_user"], "u-pers-f"},
          {"lark", "lark-member", ["im:message", "im:message.send_as_user"], "u-pers-l"},
          {"slack", "slack", ["channels:read", "chat:write"], "xoxp-pers-s"}
        ] do
      conn_id =
        "conn-pers-mcp-#{provider}-" <>
          Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

      :ok =
        SalixStore.OAuth.put(conn_id, %{
          "connection_id" => conn_id,
          "tenant" => tenant_id,
          "provider" => provider,
          "access_token" => raw_token,
          "slack_user_token" => raw_token,
          "status" => "active",
          "scopes" => scopes,
          "expires_at" => SystemsClock.system_time(:millisecond) + 3_600_000
        })

      {:ok, binding, _prev} =
        OAuthBindings.put(tenant_id, group_id, provider, alias_name, conn_id)

      mcp_binding = %{
        "tenant_id" => tenant_id,
        "group_id" => group_id,
        "mcp_id" => "mcp1_custom_server",
        "target_ref" => "remote:custom",
        "placement" => "server",
        "oauth_binding_refs" => %{
          "TOKEN" => %{
            "binding_id" => binding["binding_id"],
            "provider" => provider,
            "credential" => "access_token"
          }
        }
      }

      assert {:ok, %{"TOKEN" => ^raw_token}} = MCPCredentials.resolve(mcp_binding)
    end
  end
end
