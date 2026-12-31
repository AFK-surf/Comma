defmodule SalixWeb.LarkSuiteOAuthNegotiationTest do
  use SystemsClock.Case, async: false

  alias Salix.Bindings.IMUserAccounts
  alias Salix.Control.{OAuthApps, OAuthBindings}
  alias SalixStore.Ids
  alias SalixStore.OAuth.LarkSuite.{AppScopes, ScopeCatalog}
  alias SalixWeb.OAuthFlow

  defmodule TaskRequesterStub do
    def oauth_requester(%{task_requester: person}) when is_binary(person), do: {:ok, person}
    def oauth_requester(_ctx), do: :none
  end

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    prev_backend = SystemsRuntime.get_env(:salix_store, :s3_backend)
    prev_scopes_fn = SystemsRuntime.get_env(:salix_store, :lark_app_scopes_fn)
    prev_overrides = SystemsRuntime.get_env(:salix_store, :oauth_endpoint_overrides)
    prev_req_mod = SystemsRuntime.get_env(:salix_agent, :task_oauth_requester_mod)

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    start_supervised!(SalixStore.S3.Fake)
    :ok = SalixStore.S3.Fake.reset()
    AppScopes.create_cache()
    AppScopes.reset_cache()

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      AppScopes.reset_cache()

      for {app, key, prev} <- [
            {:salix_store, :s3_backend, prev_backend},
            {:salix_store, :lark_app_scopes_fn, prev_scopes_fn},
            {:salix_store, :oauth_endpoint_overrides, prev_overrides},
            {:salix_agent, :task_oauth_requester_mod, prev_req_mod}
          ] do
        if is_nil(prev),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, prev)
      end
    end)

    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    SalixAgent.TestSupport.create_control_group!(group_id)

    router =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        role: "router",
        group_id: group_id
      })

    SalixAgent.TestSupport.create_control_group!(group_id, %{
      "router_agent_id" => router["agent_id"]
    })

    for provider <- ~w(feishu lark) do
      {:ok, _} =
        OAuthApps.put(tenant_id, provider, %{
          "client_id" => "cli_#{provider}",
          "client_secret" => "sec_#{provider}"
        })
    end

    %{tenant_id: tenant_id, group_id: group_id, router_id: router["agent_id"]}
  end

  for provider <- ~w(feishu lark) do
    @provider provider

    test "#{provider}: start_authorization enforces allowlist and live app-scope negotiation",
         %{tenant_id: tenant_id, group_id: group_id} do
      provider = @provider

      assert {:error, {:bad_request, msg}} =
               OAuthFlow.start_authorization(tenant_id, group_id, provider, %{
                 "alias" => "#{provider}-lin",
                 "scopes" => ["im:message:send_as_bot"]
               })

      assert msg =~ "im:message:send_as_bot"

      # Live app lacks user im:message: requesting im:message fails closed with precondition_failed.
      SystemsRuntime.put_env(:salix_store, :lark_app_scopes_fn, fn ^provider, _app ->
        {:ok, ScopeCatalog.baseline_user_scopes() -- ["offline_access"]}
      end)

      assert {:error, {:precondition_failed, pre_msg}} =
               OAuthFlow.start_authorization(tenant_id, group_id, provider, %{
                 "alias" => "#{provider}-lin",
                 "scopes" => ["im:message"]
               })

      assert pre_msg =~ "im:message"

      # Live app has im:message.send_as_user but lacks im:message:
      # requesting capabilities: ["im_speak"] must fail closed with precondition_failed.
      assert {:error, {:precondition_failed, cap_msg}} =
               OAuthFlow.start_authorization(tenant_id, group_id, provider, %{
                 "alias" => "#{provider}-lin",
                 "capabilities" => ["im_speak"]
               })

      assert cap_msg =~ "im:message"

      # Default sign-in negotiates down to baseline without im:message.
      assert {:ok, %{"authorization_url" => url}} =
               OAuthFlow.start_authorization(tenant_id, group_id, provider, %{
                 "alias" => "#{provider}-lin"
               })

      scopes = URI.decode_query(URI.parse(url).query)["scope"] |> String.split(" ")
      refute "im:message" in scopes
      assert "docx:document:readonly" in scopes
    end

    test "#{provider}: begin_member_device retries with frozen baseline on device_refused when expanded",
         %{tenant_id: tenant_id} do
      provider = @provider
      {:ok, attempts} = Agent.start_link(fn -> [] end)

      plug = fn conn, _opts ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        form = URI.decode_query(raw)
        requested = String.split(form["scope"] || "", " ", trim: true)
        Agent.update(attempts, &(&1 ++ [requested]))

        body =
          if "im:message" in requested do
            %{"error" => "invalid_scope"}
          else
            %{
              "device_code" => "dc-retry-ok",
              "verification_uri_complete" => "https://accounts.example/verify?code=ok",
              "interval" => 5,
              "expires_in" => 240
            }
          end

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Jason.encode!(body))
      end

      server =
        start_supervised!(
          {Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0},
          id: :"dev_bandit_#{provider}"
        )

      {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

      SystemsRuntime.put_env(:salix_store, :oauth_endpoint_overrides, %{
        provider => %{"device_authorization_url" => "http://127.0.0.1:#{port}/device"}
      })

      # AppScopes reports im:message enabled, but device endpoint refuses it -> auto retry with baseline.
      SystemsRuntime.put_env(:salix_store, :lark_app_scopes_fn, fn ^provider, _app ->
        {:ok, ScopeCatalog.desired_member_scopes()}
      end)

      assert {:ok, begun} =
               OAuthFlow.begin_member_device(
                 tenant_id,
                 provider,
                 ScopeCatalog.desired_member_scopes(),
                 %{"kind" => "tenant_oauth_app"}
               )

      assert begun.device_code == "dc-retry-ok"
      assert begun.requested_scopes == ScopeCatalog.member_baseline_scopes()
      assert begun.app_unavailable_scopes == []
      [first, second] = Agent.get(attempts, & &1)
      assert "im:message" in first
      refute "im:message" in second
    end

    test "#{provider}: device flow carries app_unavailable_scopes from begin to poll across cold ETS",
         %{tenant_id: tenant_id, group_id: group_id} do
      provider = @provider
      omitted = "calendar:calendar:readonly"
      app_enabled = ScopeCatalog.member_baseline_scopes() -- [omitted]
      connect_id = "#{provider}-owner-dev"

      {:ok, _} =
        SalixStore.CasRecord.create(
          SalixStore.Keys.ctl_im_connect(group_id, connect_id),
          %{
            "tenant_id" => tenant_id,
            "group_id" => group_id,
            "connect_id" => connect_id,
            "provider" => provider,
            "status" => "connected",
            "owner_only" => true,
            "owner_open_id" => "ou_lin_dev",
            "app_id" => "cli_#{provider}",
            "app_secret" => "sec_#{provider}"
          }
        )

      app_source = %{
        "kind" => "lark_im_connect",
        "group_id" => group_id,
        "connect_id" => connect_id
      }

      plug = fn conn, _opts ->
        body =
          case conn.request_path do
            "/device" ->
              %{
                "device_code" => "dc-cold-ets",
                "user_code" => "USER-1",
                "verification_uri_complete" => "https://example.com/verify",
                "expires_in" => 300,
                "interval" => 5
              }

            "/token" ->
              %{
                "code" => 0,
                "access_token" => "u-dev-tok",
                "refresh_token" => "u-dev-ref",
                "expires_in" => 7200,
                "scope" => Enum.join(app_enabled, " ")
              }

            "/user_info" ->
              %{"code" => 0, "data" => %{"open_id" => "ou_lin_dev", "name" => "Lin"}}
          end

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Jason.encode!(body))
      end

      server =
        start_supervised!(
          {Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0},
          id: :"dev_cold_ets_bandit_#{provider}"
        )

      {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
      base = "http://127.0.0.1:#{port}"

      SystemsRuntime.put_env(:salix_store, :oauth_endpoint_overrides, %{
        provider => %{
          "device_authorization_url" => base <> "/device",
          "device_token_url" => base <> "/token",
          "api_url" => base <> "/user_info"
        }
      })

      SystemsRuntime.put_env(:salix_store, :lark_app_scopes_fn, fn ^provider, _app ->
        {:ok, MapSet.new(app_enabled)}
      end)

      assert {:ok, begun} =
               OAuthFlow.begin_member_device(
                 tenant_id,
                 provider,
                 ScopeCatalog.desired_member_scopes(),
                 app_source,
                 group_id: group_id
               )

      assert begun.app_unavailable_scopes == [omitted]
      assert begun.app_client_id == "cli_#{provider}"

      # Simulate polling on another node with cold ETS and no outbound scope probe.
      AppScopes.reset_cache()

      SystemsRuntime.put_env(:salix_store, :lark_app_scopes_fn, fn _provider, _app ->
        raise "poll_member_device must not probe app scopes over HTTP"
      end)

      assert {:ok, %{"connection_id" => conn_id}} =
               OAuthFlow.poll_member_device(
                 tenant_id,
                 group_id,
                 provider,
                 begun.device_code,
                 app_source,
                 %{"user_id" => "usr_lin", "workspace_id" => "ws_lin"},
                 "#{provider}-member",
                 requested_scopes: begun.requested_scopes,
                 app_unavailable_scopes: begun.app_unavailable_scopes,
                 app_client_id: begun.app_client_id
               )

      assert {:ok, conn_rec} = SalixStore.OAuth.get(conn_id)
      assert conn_rec["app_unavailable_scopes"] == [omitted]
      assert conn_rec["app_client_id"] == begun.app_client_id
    end

    test "#{provider}: incremental reauthorization preserves existing granted scopes for same owner",
         %{tenant_id: tenant_id, group_id: group_id} do
      provider = @provider
      owner = SalixAgent.Principal.encode!({:comma_user, "usr_lin"})
      alias_name = "#{provider}-lin"

      plug = fn conn, _opts ->
        body =
          case conn.request_path do
            "/token" ->
              %{
                "code" => 0,
                "access_token" => "u-tok-new",
                "refresh_token" => "u-ref-new",
                "expires_in" => 7200,
                "scope" => "im:message im:message.send_as_user offline_access"
              }

            "/user_info" ->
              %{
                "code" => 0,
                "data" => %{"open_id" => "ou_lin", "name" => "Lin"}
              }
          end

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Jason.encode!(body))
      end

      server =
        start_supervised!(
          {Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0},
          id: :"inc_bandit_#{provider}"
        )

      {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

      SystemsRuntime.put_env(:salix_store, :oauth_endpoint_overrides, %{
        provider => %{
          "token_url" => "http://127.0.0.1:#{port}/token",
          "api_url" => "http://127.0.0.1:#{port}/user_info"
        }
      })

      # Seed an existing active connection with baseline read scopes.
      prev_conn_id = "conn-prev-#{provider}"

      :ok =
        SalixStore.OAuth.put(prev_conn_id, %{
          "connection_id" => prev_conn_id,
          "tenant" => tenant_id,
          "provider" => provider,
          "owner" => owner,
          "provider_account_id" => "ou_lin",
          "access_token" => "u-tok-old",
          "scopes" => ["docx:document:readonly", "vc:note:read", "offline_access"],
          "status" => "active"
        })

      {:ok, _b, _} = OAuthBindings.put(tenant_id, group_id, provider, alias_name, prev_conn_id)

      SystemsRuntime.put_env(:salix_store, :lark_app_scopes_fn, fn ^provider, _app ->
        {:ok, ScopeCatalog.desired_default_user_scopes() -- ["offline_access"]}
      end)

      assert {:ok, %{"state" => state}} =
               OAuthFlow.start_authorization(
                 tenant_id,
                 group_id,
                 provider,
                 %{"alias" => alias_name, "capabilities" => ["im_speak"]},
                 owner: owner
               )

      assert {:page, 200, _html} =
               OAuthFlow.handle_callback(provider, %{"state" => state, "code" => "ok-code"})

      {:ok, binding} = OAuthBindings.get_by_alias(group_id, provider, alias_name)
      {:ok, conn} = SalixStore.OAuth.get(binding["connection_id"])
      assert "docx:document:readonly" in conn["scopes"]
      assert "vc:note:read" in conn["scopes"]
      assert "im:message" in conn["scopes"]
      assert "im:message.send_as_user" in conn["scopes"]

      # Switching to a different Feishu/Lark open_id under the same alias must NOT
      # inherit the previous account's scopes.
      diff_account_plug = fn conn, _opts ->
        body =
          case conn.request_path do
            "/token" ->
              %{
                "code" => 0,
                "access_token" => "u-tok-other",
                "refresh_token" => "u-ref-other",
                "expires_in" => 7200,
                "scope" => "im:message.send_as_user offline_access"
              }

            "/user_info" ->
              %{"code" => 0, "data" => %{"open_id" => "ou_different_person", "name" => "Other"}}
          end

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Jason.encode!(body))
      end

      diff_srv =
        start_supervised!(
          {Bandit, plug: diff_account_plug, ip: {127, 0, 0, 1}, port: 0},
          id: :"diff_acct_#{provider}"
        )

      {:ok, {_ip, diff_port}} = ThousandIsland.listener_info(diff_srv)

      SystemsRuntime.put_env(:salix_store, :oauth_endpoint_overrides, %{
        provider => %{
          "token_url" => "http://127.0.0.1:#{diff_port}/token",
          "api_url" => "http://127.0.0.1:#{diff_port}/user_info"
        }
      })

      assert {:ok, %{"state" => state2}} =
               OAuthFlow.start_authorization(
                 tenant_id,
                 group_id,
                 provider,
                 %{"alias" => alias_name, "scopes" => ["im:message.send_as_user"]},
                 owner: owner
               )

      assert {:page, 200, _html} =
               OAuthFlow.handle_callback(provider, %{"state" => state2, "code" => "code-2"})

      {:ok, b2} = OAuthBindings.get_by_alias(group_id, provider, alias_name)
      {:ok, c2} = SalixStore.OAuth.get(b2["connection_id"])
      assert c2["scopes"] == ["im:message.send_as_user", "offline_access"]
      refute "docx:document:readonly" in c2["scopes"]

      # Switching app_source (from nil to tenant_oauth_app) for the same open_id must NOT
      # inherit scopes from the previous app's connection.
      prev_app_conn = "conn-app-prev-#{provider}"

      :ok =
        SalixStore.OAuth.put(prev_app_conn, %{
          "connection_id" => prev_app_conn,
          "tenant" => tenant_id,
          "provider" => provider,
          "owner" => owner,
          "app_source" => nil,
          "provider_account_id" => "ou_different_person",
          "access_token" => "u-tok-prev-app",
          "scopes" => ["docx:document:readonly", "offline_access"],
          "status" => "active"
        })

      {:ok, _b, _} = OAuthBindings.put(tenant_id, group_id, provider, alias_name, prev_app_conn)

      assert {:ok, %{"state" => state3}} =
               OAuthFlow.start_authorization(
                 tenant_id,
                 group_id,
                 provider,
                 %{"alias" => alias_name, "scopes" => ["im:message.send_as_user"]},
                 owner: owner,
                 comma_member: %{"user_id" => "usr_lin", "workspace_id" => "ws_1"},
                 app_source: %{"kind" => "tenant_oauth_app"}
               )

      assert {:page, 200, _html} =
               OAuthFlow.handle_callback(provider, %{"state" => state3, "code" => "code-3"})

      {:ok, b3} = OAuthBindings.get_by_alias(group_id, provider, alias_name)
      {:ok, c3} = SalixStore.OAuth.get(b3["connection_id"])
      assert c3["scopes"] == ["im:message.send_as_user", "offline_access"]
      refute "docx:document:readonly" in c3["scopes"]
    end

    test "#{provider}: submit_app negotiates user scopes against the submitted app",
         %{group_id: group_id} do
      provider = @provider
      fresh_tenant = SalixAgent.TestSupport.new_tenant_id()

      # Legacy submitted app without im:message -> default mode downgrades to baseline.
      state_legacy = "st-submit-legacy-#{provider}"

      :ok =
        SalixStore.OAuth.AuthState.create(%{
          "state" => state_legacy,
          "tenant" => fresh_tenant,
          "group_id" => group_id,
          "provider" => provider,
          "alias" => "#{provider}-lin",
          "scopes" => ScopeCatalog.desired_default_user_scopes(),
          "negotiation_mode" => "default",
          "requested_capabilities" => [],
          "code_verifier" => "verifier-1",
          "redirect_uri" => "https://api.example.com/v1/oauth/#{provider}/callback",
          "origin" => "agent",
          "status" => "pending"
        })

      SystemsRuntime.put_env(:salix_store, :lark_app_scopes_fn, fn ^provider, _app ->
        {:ok, ScopeCatalog.baseline_user_scopes() -- ["offline_access"]}
      end)

      assert {:ok, legacy_url} =
               OAuthFlow.submit_app(state_legacy, "cli_sub_legacy_#{provider}", "sec_1")

      legacy_scopes = URI.decode_query(URI.parse(legacy_url).query)["scope"] |> String.split(" ")
      refute "im:message" in legacy_scopes
      {:ok, updated_auth} = SalixStore.OAuth.AuthState.get(state_legacy)
      refute "im:message" in updated_auth["scopes"]

      # Upgraded submitted app with im:message -> includes im:message.
      fresh_tenant2 = SalixAgent.TestSupport.new_tenant_id()
      state_upgraded = "st-submit-upgraded-#{provider}"

      :ok =
        SalixStore.OAuth.AuthState.create(%{
          "state" => state_upgraded,
          "tenant" => fresh_tenant2,
          "group_id" => group_id,
          "provider" => provider,
          "alias" => "#{provider}-lin",
          "scopes" => ScopeCatalog.desired_default_user_scopes(),
          "negotiation_mode" => "default",
          "requested_capabilities" => [],
          "code_verifier" => "verifier-2",
          "redirect_uri" => "https://api.example.com/v1/oauth/#{provider}/callback",
          "origin" => "agent",
          "status" => "pending"
        })

      AppScopes.reset_cache()

      SystemsRuntime.put_env(:salix_store, :lark_app_scopes_fn, fn ^provider, _app ->
        {:ok, ScopeCatalog.desired_default_user_scopes() -- ["offline_access"]}
      end)

      assert {:ok, upgraded_url} =
               OAuthFlow.submit_app(state_upgraded, "cli_sub_up_#{provider}", "sec_2")

      upgraded_scopes =
        URI.decode_query(URI.parse(upgraded_url).query)["scope"] |> String.split(" ")

      assert "im:message" in upgraded_scopes
    end

    test "#{provider}: solo agent_task Worker acting_for resolves owner's personal account while others/collab fail closed",
         %{tenant_id: tenant_id, group_id: group_id, router_id: router_id} do
      provider = @provider
      owner = SalixAgent.Principal.encode!({:comma_user, "usr_lin"})
      other = SalixAgent.Principal.encode!({:comma_user, "usr_other"})
      conn_id = "conn-worker-#{provider}"

      :ok =
        SalixStore.OAuth.put(conn_id, %{
          "connection_id" => conn_id,
          "provider" => provider,
          "access_token" => "tok-worker-#{provider}",
          "expires_at" => SystemsClock.system_time(:millisecond) + 86_400_000,
          "owner" => owner,
          "provider_account_id" => "ou_lin",
          "provider_account_name" => "Lin"
        })

      {:ok, _binding, _prev} =
        OAuthBindings.put(tenant_id, group_id, provider, "#{provider}-lin", conn_id)

      SystemsRuntime.put_env(:salix_agent, :task_oauth_requester_mod, TaskRequesterStub)

      # Solo agent_task Worker has no trusted_origin but resolves owner via tool_context.
      own_worker_acting = %{
        "group_id" => group_id,
        "connect_id" => "imc_1",
        "trusted_origin" => nil,
        "tool_context" => %{task_requester: owner}
      }

      assert {:ok, [%{"alias" => alias_name}]} =
               IMUserAccounts.list(provider, group_id, own_worker_acting)

      assert alias_name == "#{provider}-lin"

      assert {:ok, token} =
               IMUserAccounts.access_token(
                 provider,
                 "TOKEN",
                 router_id,
                 "#{provider}-lin",
                 own_worker_acting
               )

      assert token == "tok-worker-#{provider}"

      # Different requester or collab/triage (returns :none) stays fail-closed.
      for bad_ctx <- [%{task_requester: other}, %{task_requester: nil}] do
        acting = %{
          "group_id" => group_id,
          "connect_id" => "imc_1",
          "trusted_origin" => nil,
          "tool_context" => bad_ctx
        }

        assert {:ok, []} = IMUserAccounts.list(provider, group_id, acting)

        assert {:error, :not_found} =
                 IMUserAccounts.access_token(
                   provider,
                   "TOKEN",
                   router_id,
                   "#{provider}-lin",
                   acting
                 )
      end
    end

    test "#{provider}: OAuthFlow records verification_method and renders bound account on callback page",
         %{tenant_id: tenant_id, group_id: group_id} do
      provider = @provider
      owner = SalixAgent.Principal.encode!({:comma_user, "usr_lin"})
      comma_member = %{"user_id" => "usr_lin", "workspace_id" => "ws_team_1"}

      plug = fn conn, _opts ->
        {:ok, _raw, conn} = Plug.Conn.read_body(conn)

        body =
          case conn.request_path do
            "/oauth/v2/token" ->
              %{
                "code" => 0,
                "access_token" => "at-browser-#{provider}",
                "refresh_token" => "rt-browser-#{provider}",
                "expires_in" => 7200,
                "scope" => "offline_access docx:document:readonly"
              }

            "/open-apis/authen/v1/user_info" ->
              %{
                "code" => 0,
                "data" => %{"open_id" => "ou_lin_browser", "name" => "Lin <Admin>"}
              }

            "/oauth/v3/token" ->
              %{
                "access_token" => "at-dev-#{provider}",
                "refresh_token" => "rt-dev-#{provider}",
                "expires_in" => 7200,
                "scope" => "offline_access docx:document:readonly"
              }

            "/open-apis/auth/v3/tenant_access_token/internal" ->
              %{"code" => 0, "tenant_access_token" => "t-org-app", "expire" => 7200}

            "/open-apis/contact/v3/users/batch_get_id" ->
              %{
                "code" => 0,
                "data" => %{
                  "user_list" => [
                    %{"email" => "lin@example.com", "user_id" => "ou_lin_browser"}
                  ]
                }
              }

            _ ->
              %{"code" => 0, "data" => %{}}
          end

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Jason.encode!(body))
      end

      server =
        start_supervised!(
          {Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0},
          id: :"cb_bandit_#{provider}"
        )

      {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
      base = "http://127.0.0.1:#{port}"

      prev_feishu_base = SystemsRuntime.get_env(:salix_im, :feishu_api_base_url)
      prev_lark_base = SystemsRuntime.get_env(:salix_im, :lark_api_base_url)
      prev_dev_opts = SystemsRuntime.get_env(:salix_store, :lark_device_http_options)

      SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, base <> "/open-apis")
      SystemsRuntime.put_env(:salix_im, :lark_api_base_url, base <> "/open-apis")
      SystemsRuntime.put_env(:salix_store, :lark_device_http_options, plug: plug)

      SystemsRuntime.put_env(:salix_store, :oauth_endpoint_overrides, %{
        provider => %{
          "token_url" => base <> "/oauth/v2/token",
          "api_url" => base <> "/open-apis/authen/v1/user_info"
        }
      })

      SystemsRuntime.put_env(:salix_store, :lark_app_scopes_fn, fn ^provider, _app ->
        {:ok, ScopeCatalog.member_baseline_scopes()}
      end)

      try do
        # 1) Browser OAuth flow: records verification_method = "browser_oauth" and shows account + workspace_name (not tenant_id) on callback page.
        assert {:ok, %{"state" => state}} =
                 OAuthFlow.start_authorization(
                   tenant_id,
                   group_id,
                   provider,
                   %{"alias" => "#{provider}-member"},
                   app_source: %{"kind" => "tenant_oauth_app"},
                   comma_member: comma_member,
                   workspace_name: "Lin's <Team> Workspace",
                   owner: owner,
                   authorized_by: owner
                 )

        assert {:page, 200, html} =
                 OAuthFlow.handle_callback(provider, %{"state" => state, "code" => "code-1"})

        expected_label = if provider == "lark", do: "Lark", else: "Feishu"
        assert html =~ "Successfully connected to #{expected_label}"
        assert html =~ "Lin &lt;Admin&gt;"
        assert html =~ "ou_lin_browser"
        assert html =~ "#{provider}-member"
        assert html =~ "Lin&#39;s &lt;Team&gt; Workspace"
        refute html =~ tenant_id

        {:ok, binding} = OAuthBindings.get_by_alias(group_id, provider, "#{provider}-member")
        {:ok, conn_rec} = SalixStore.OAuth.get(binding["connection_id"])
        assert conn_rec["verification_method"] == "browser_oauth"
        assert IMUserAccounts.member_connect?(provider, group_id)

        # 2) Device directory email flow: records verification_method = "device_directory_email".
        assert {:ok, %{"connection_id" => dev_conn_id}} =
                 OAuthFlow.poll_member_device(
                   tenant_id,
                   group_id,
                   provider,
                   "dc-verify-1",
                   %{"kind" => "tenant_oauth_app", "member_email" => "lin@example.com"},
                   comma_member,
                   "#{provider}-member"
                 )

        {:ok, dev_rec} = SalixStore.OAuth.get(dev_conn_id)
        assert dev_rec["verification_method"] == "device_directory_email"

        # 2b) Plugins browser OAuth fallback (comma_member present) must NOT overwrite an
        # existing `device_directory_email`-verified connection with a different open_id.
        assert {:ok, %{"state" => overwrite_state}} =
                 OAuthFlow.start_authorization(
                   tenant_id,
                   group_id,
                   provider,
                   %{"alias" => "#{provider}-member"},
                   app_source: %{"kind" => "tenant_oauth_app"},
                   comma_member: comma_member,
                   workspace_name: "Lin's Team Workspace",
                   owner: owner,
                   authorized_by: owner
                 )

        # Fake server returns `ou_lin_browser` whereas dev_rec holds `ou_lin_dir` (if different)
        # or test with a distinct existing open_id on dev_rec:
        :ok =
          SalixStore.OAuth.put(
            dev_conn_id,
            Map.put(dev_rec, "provider_account_id", "ou_lin_dir_verified")
          )

        assert {:page, 400, err_html} =
                 OAuthFlow.handle_callback(provider, %{
                   "state" => overwrite_state,
                   "code" => "code-overwrite"
                 })

        assert err_html =~ "disconnect the existing account first"

        # Restore dev_rec for subsequent checks
        :ok = SalixStore.OAuth.put(dev_conn_id, dev_rec)

        # 3) Chat incremental OAuth with wrong open_id (forwarded link to ou_bob) must be rejected
        # without overwriting or revoking ou_lin_browser's verified connection.
        bob_state = "st-bob-#{provider}-#{SystemsRuntime.Proc.unique_integer([:positive])}"
        now = SystemsClock.system_time(:millisecond)

        :ok =
          SalixStore.OAuth.AuthState.create(%{
            "state" => bob_state,
            "tenant" => tenant_id,
            "group_id" => group_id,
            "provider" => provider,
            "alias" => "#{provider}-member",
            "owner" => owner,
            "authorized_by" => owner,
            "expected_open_id" => "ou_other_expected",
            "app_source" => %{"kind" => "tenant_oauth_app"},
            "scopes" => ["offline_access", "docx:document:readonly"],
            "code_verifier" => "v-1",
            "redirect_uri" => "https://api.example.com/v1/oauth/#{provider}/callback",
            "origin" => "agent",
            "status" => "pending",
            "expires_at" => now + 600_000,
            "created_at" => now
          })

        assert {:page, 400, err_html} =
                 OAuthFlow.handle_callback(provider, %{"state" => bob_state, "code" => "code-bob"})

        assert err_html =~ "does not match the verified member account"

        {:ok, intact_binding} =
          OAuthBindings.get_by_alias(group_id, provider, "#{provider}-member")

        assert intact_binding["connection_id"] == dev_conn_id
        {:ok, intact_rec} = SalixStore.OAuth.get(dev_conn_id)
        assert intact_rec["verification_method"] == "device_directory_email"
        assert intact_rec["comma_member"] == comma_member

        # 4) Same-open_id chat incremental OAuth succeeds and preserves comma_member + device_directory_email.
        same_state = "st-same-#{provider}-#{SystemsRuntime.Proc.unique_integer([:positive])}"

        :ok =
          SalixStore.OAuth.AuthState.create(%{
            "state" => same_state,
            "tenant" => tenant_id,
            "group_id" => group_id,
            "provider" => provider,
            "alias" => "#{provider}-member",
            "owner" => owner,
            "authorized_by" => owner,
            "expected_open_id" => "ou_lin_browser",
            "app_source" => %{"kind" => "tenant_oauth_app"},
            "scopes" => ["offline_access", "docx:document:readonly"],
            "code_verifier" => "v-2",
            "redirect_uri" => "https://api.example.com/v1/oauth/#{provider}/callback",
            "origin" => "agent",
            "status" => "pending",
            "expires_at" => now + 600_000,
            "created_at" => now
          })

        assert {:page, 200, _ok_html} =
                 OAuthFlow.handle_callback(provider, %{"state" => same_state, "code" => "code-ok"})

        {:ok, upgraded_binding} =
          OAuthBindings.get_by_alias(group_id, provider, "#{provider}-member")

        {:ok, upgraded_rec} = SalixStore.OAuth.get(upgraded_binding["connection_id"])
        assert upgraded_rec["comma_member"] == comma_member
        assert upgraded_rec["verification_method"] == "device_directory_email"

        # 5) A tenant_oauth_app grant without comma_member does NOT satisfy member_connect?/2.
        unverified_conn = "conn-unverified-#{provider}"

        :ok =
          SalixStore.OAuth.put(unverified_conn, %{
            "connection_id" => unverified_conn,
            "tenant" => tenant_id,
            "provider" => provider,
            "owner" => owner,
            "app_source" => %{"kind" => "tenant_oauth_app"},
            "access_token" => "tok-unverified",
            "status" => "active"
          })

        {:ok, _, _} =
          OAuthBindings.put(tenant_id, group_id, provider, "#{provider}-member", unverified_conn)

        refute IMUserAccounts.member_connect?(provider, group_id)
      after
        if prev_feishu_base,
          do: SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, prev_feishu_base),
          else: SystemsRuntime.delete_env(:salix_im, :feishu_api_base_url)

        if prev_lark_base,
          do: SystemsRuntime.put_env(:salix_im, :lark_api_base_url, prev_lark_base),
          else: SystemsRuntime.delete_env(:salix_im, :lark_api_base_url)

        if prev_dev_opts,
          do: SystemsRuntime.put_env(:salix_store, :lark_device_http_options, prev_dev_opts),
          else: SystemsRuntime.delete_env(:salix_store, :lark_device_http_options)
      end
    end
  end
end
