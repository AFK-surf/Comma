defmodule SalixWeb.OAuthFlowTest do
  @moduledoc """
  End-to-end OAuth flow (willow `internal/api/oauth.go` parity): web-origin
  authorize → provider callback (consume → exchange → connection → binding →
  terminal auth-state outcome → completion page / 303), replay + expiry +
  mismatch failure paths, alias re-authorization orphan cleanup, binding
  deletion revocation, and provider-app secret hygiene. The provider is a
  real Bandit listener wired in through the `:oauth_endpoint_overrides` seam;
  storage is the Fake S3 backend.
  """
  use SystemsClock.Case, async: false

  alias SalixStore.OAuth.AuthState
  alias SalixWeb.OAuthFlow

  defmodule MockProvider do
    @moduledoc """
    Minimal OAuth provider: any POST answers the token exchange with the
    currently-configured access token, any GET answers the account-metadata
    fetch, anything else 204s (revocation). Requests are recorded.
    """
    @behaviour Plug
    import Plug.Conn

    def state_child_spec do
      %{
        id: __MODULE__,
        start:
          {Agent, :start_link,
           [fn -> %{token: "gh-access", requests: []} end, [name: __MODULE__]]}
      }
    end

    def set_access_token(token), do: Agent.update(__MODULE__, &Map.put(&1, :token, token))

    def requests, do: Agent.get(__MODULE__, &Enum.reverse(&1.requests))

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, _opts) do
      Agent.update(
        __MODULE__,
        &Map.update!(&1, :requests, fn reqs ->
          [%{method: conn.method, path: conn.request_path} | reqs]
        end)
      )

      case {conn.method, conn.request_path} do
        {"POST", "/slack/oauth.v2.access"} ->
          token = Agent.get(__MODULE__, & &1.token)

          json(conn, %{
            "ok" => true,
            "team" => %{"id" => "T1", "name" => "Team"},
            "authed_user" => %{"id" => "U1", "access_token" => token, "scope" => "users:read"}
          })

        {"POST", "/slack/auth.revoke"} ->
          json(conn, %{"ok" => true, "revoked" => true})

        {"POST", _} ->
          token = Agent.get(__MODULE__, & &1.token)

          json(conn, %{
            "access_token" => token,
            "token_type" => "bearer",
            "scope" => "repo"
          })

        {"GET", _} ->
          json(conn, %{"id" => 12_345, "login" => "octocat", "name" => "Octo Cat"})

        _ ->
          send_resp(conn, 204, "")
      end
    end

    defp json(conn, body) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(body))
    end
  end

  setup do
    prev_backend = SystemsRuntime.get_env(:salix_store, :s3_backend)
    prev_overrides = SystemsRuntime.get_env(:salix_store, :oauth_endpoint_overrides)
    prev_api_token = SystemsRuntime.get_env(:salix_web, :api_token)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    SystemsRuntime.put_env(:salix_web, :api_token, "test-token")
    start_supervised!(SalixStore.S3.Fake)

    start_supervised!(MockProvider.state_child_spec())

    mock_base = SalixIM.TestSupport.BanditServer.serve_plug!(MockProvider)

    SystemsRuntime.put_env(:salix_store, :oauth_endpoint_overrides, %{
      "github" => %{
        "authorize_url" => mock_base <> "/login/oauth/authorize",
        "token_url" => mock_base <> "/login/oauth/access_token",
        "api_url" => mock_base,
        "revoke_url" => mock_base <> "/revoke"
      },
      "slack" => %{
        "authorize_url" => mock_base <> "/slack/authorize",
        "token_url" => mock_base <> "/slack/oauth.v2.access",
        "revoke_url" => mock_base <> "/slack/auth.revoke"
      }
    })

    on_exit(fn ->
      SystemsRuntime.put_env(:salix_store, :s3_backend, prev_backend)

      # put_env(key, nil) stores a literal nil that shadows get_env defaults.
      if prev_overrides do
        SystemsRuntime.put_env(:salix_store, :oauth_endpoint_overrides, prev_overrides)
      else
        SystemsRuntime.delete_env(:salix_store, :oauth_endpoint_overrides)
      end

      if prev_api_token do
        SystemsRuntime.put_env(:salix_web, :api_token, prev_api_token)
      else
        SystemsRuntime.delete_env(:salix_web, :api_token)
      end
    end)

    tenant_resp = req(:post, "/v1/admin/tenants", json: %{name: "OAuth Tenant"})
    tenant_id = tenant_resp.body["tenant_id"]

    key_resp = req(:post, "/v1/admin/tenants/#{tenant_id}/api-keys", json: %{name: "test"})
    tenant_key = key_resp.body["key"]

    Process.put(:test_tenant_id, tenant_id)
    Process.put(:test_tenant_key, tenant_key)

    create_resp = treq(:post, "/v1/runtime/agent-groups", json: %{name: "OAuth"})
    group_id = create_resp.body["group_id"]

    {:ok, _} =
      Salix.Control.OAuthApps.put(tenant_id, "github", %{
        "client_id" => "gh-client",
        "client_secret" => "gh-secret"
      })

    {:ok, _} =
      Salix.Control.OAuthApps.put(tenant_id, "slack", %{
        "client_id" => "slack-client",
        "client_secret" => "slack-secret"
      })

    {:ok, group: group_id, mock_base: mock_base, tenant_id: tenant_id}
  end

  defp tenant_id, do: Process.get(:test_tenant_id)
  defp tenant_key, do: Process.get(:test_tenant_key)

  defp req(method, path, opts \\ []) do
    req_as("test-token", method, path, opts)
  end

  # Tenant-scoped request: authorizes with the tenant API key (created in setup).
  defp treq(method, path, opts \\ []) do
    req_as(tenant_key(), method, path, opts)
  end

  defp req_as(token, method, path, opts) do
    headers = [{"authorization", "Bearer " <> token}]

    SalixWeb.TestSupport.EndpointClient.request!(
      method,
      path,
      [headers: headers, redirect: false] ++ opts
    )
  end

  defp base, do: SalixWeb.Application.base_url()

  defp authorize(group, params \\ %{"alias" => "work", "scopes" => ["repo"]}) do
    {:ok, %{"authorization_url" => url, "state" => state}} =
      OAuthFlow.start_authorization(tenant_id(), group, "github", params)

    {url, state}
  end

  defp callback(provider, query) do
    req(:get, "/v1/oauth/#{provider}/callback?" <> URI.encode_query(query))
  end

  test "authorize → callback: connection, binding, completed auth state, page",
       %{group: group, mock_base: mock_base} do
    {url, state} = authorize(group)

    # The authorize URL targets the (overridden) provider endpoint and
    # carries the tenant app + CSRF state.
    assert String.starts_with?(url, mock_base)
    query = URI.decode_query(URI.parse(url).query || "")
    assert query["client_id"] == "gh-client"
    assert query["state"] == state

    # Pending until the callback fires; no binding visible yet.
    assert {:ok, %{"status" => "pending", "origin" => "web"}} = AuthState.get(state)
    assert Salix.Control.OAuthBindings.list(group) == []

    resp = callback("github", %{"state" => state, "code" => "test-code"})
    assert resp.status == 200
    assert resp.headers["cache-control"] == ["no-store"]
    assert resp.body =~ "Successfully connected to GitHub"

    # Terminal outcome the agent-side completion tool polls for.
    {:ok, auth} = AuthState.get(state)
    assert auth["status"] == "completed"
    assert is_binary(auth["binding_id"])
    assert is_binary(auth["connection_id"])
    assert auth["provider_account_name"] == "octocat"

    # Binding joined with public connection metadata — never token values.
    assert [binding] = Salix.Control.OAuthBindings.list(group)
    assert binding["binding_id"] == auth["binding_id"]
    assert binding["provider"] == "github"
    assert binding["alias"] == "work"
    assert binding["provider_account_name"] == "octocat"
    assert binding["status"] == "active"
    refute Map.has_key?(binding, "access_token")
    refute Map.has_key?(binding, "refresh_token")

    # The stored connection record carries the exchanged tokens.
    {:ok, conn_rec} = SalixStore.OAuth.get(binding["connection_id"])
    assert conn_rec["access_token"] == "gh-access"
    assert conn_rec["status"] == "active"
    assert conn_rec["provider"] == "github"
    assert conn_rec["tenant"] == tenant_id()
    assert is_list(conn_rec["scopes"]) and conn_rec["scopes"] != []

    # PATCH rename: willow's response shape, alias cannot be blanked.
    patched =
      treq(
        :patch,
        "/v1/runtime/agent-groups/#{group}/oauth-connections/#{binding["binding_id"]}",
        json: %{alias: "renamed"}
      )

    assert patched.body == %{
             "binding_id" => binding["binding_id"],
             "alias" => "renamed",
             "provider" => "github"
           }

    assert treq(
             :patch,
             "/v1/runtime/agent-groups/#{group}/oauth-connections/#{binding["binding_id"]}",
             json: %{alias: "  "}
           ).status == 400
  end

  test "connecting an account ends an Agent's request for it, however the person connected it",
       %{group: group} do
    agent =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id(), group, %{
        "role" => "router",
        "runtime_config" => %{"kind" => "internal"}
      })

    request = fn alias_name ->
      {:ok, request} =
        SalixAgent.CapabilityRequests.create_capability_request(%{
          "source_agent_id" => agent["agent_id"],
          "source_session_id" => SalixStore.Ids.new_session_id(),
          "tool_call_id" => "call-" <> alias_name,
          "request_type" => "oauth_authorization",
          "group_id" => group,
          "tenant_id" => tenant_id(),
          "request_payload" => %{
            "oauth_authorization" => %{
              "provider" => "github",
              "alias" => alias_name,
              "state" => "agent-flow-" <> alias_name,
              "reason" => "An app keeps its code in GitHub."
            }
          }
        })

      request
    end

    asked = request.("work")
    other_account = request.("personal")

    # The person connects the same account elsewhere (the Plugins page's web flow, not the Agent's).
    {_url, state} = authorize(group)
    assert callback("github", %{"state" => state, "code" => "test-code"}).status == 200

    stored = fn r ->
      {:ok, record} =
        SalixAgent.CapabilityRequests.get(group, r["request_id"], tenant_id())

      record
    end

    assert %{
             "status" => "completed",
             "response_payload" => %{
               "status" => "connected",
               "provider_account_name" => "octocat"
             }
           } = stored.(asked)

    assert stored.(other_account)["status"] == "pending"
  end

  test "only trusted product context survives OAuth as member provenance", %{group: group} do
    member = %{"user_id" => "comma-user", "workspace_id" => "comma-workspace"}

    # Public request parameters cannot claim an authenticated product user.
    assert {:ok, untrusted} =
             OAuthFlow.start_authorization(tenant_id(), group, "github", %{
               "alias" => "untrusted",
               "comma_member" => member
             })

    assert callback("github", %{"state" => untrusted["state"], "code" => "code"}).status == 200
    {:ok, completed} = AuthState.get(untrusted["state"])
    {:ok, connection} = SalixStore.OAuth.get(completed["connection_id"])
    assert connection["comma_member"] == nil

    assert {:ok, trusted} =
             OAuthFlow.start_authorization(tenant_id(), group, "github", %{"alias" => "trusted"},
               comma_member: member
             )

    # Callback parameters must not replace the server-stored subject.
    assert callback("github", %{
             "state" => trusted["state"],
             "code" => "code",
             "comma_member" => "attacker"
           }).status == 200

    {:ok, completed} = AuthState.get(trusted["state"])
    {:ok, connection} = SalixStore.OAuth.get(completed["connection_id"])
    assert connection["comma_member"] == member
    refute Map.has_key?(hd(Salix.Control.OAuthBindings.list(group)), "comma_member")
  end

  test "re-authorizing an existing comma_member alias preserves provenance only for the same Comma user",
       %{group: group} do
    member = %{"user_id" => "comma-user", "workspace_id" => "comma-workspace"}

    assert {:ok, initial} =
             OAuthFlow.start_authorization(tenant_id(), group, "github", %{"alias" => "github"},
               comma_member: member
             )

    assert callback("github", %{"state" => initial["state"], "code" => "init"}).status == 200

    # Same Comma user reconnecting via shared agent OAuth (owner: nil, authorized_by: comma_user|...)
    # keeps their comma_member Routine provenance intact.
    assert {:ok, same_user} =
             OAuthFlow.start_authorization(tenant_id(), group, "github", %{"alias" => "github"},
               authorized_by: "comma_user|comma-user"
             )

    assert callback("github", %{"state" => same_user["state"], "code" => "same"}).status == 200
    {:ok, same_state} = AuthState.get(same_user["state"])
    {:ok, same_conn} = SalixStore.OAuth.get(same_state["connection_id"])
    assert same_conn["comma_member"] == member
    assert same_conn["owner"] == nil

    # A different alias authorized by the same user never inherits provenance from the github alias.
    assert {:ok, other_alias} =
             OAuthFlow.start_authorization(tenant_id(), group, "github", %{"alias" => "other"},
               authorized_by: "comma_user|comma-user"
             )

    assert callback("github", %{"state" => other_alias["state"], "code" => "alias"}).status == 200
    {:ok, other_alias_state} = AuthState.get(other_alias["state"])
    {:ok, other_alias_conn} = SalixStore.OAuth.get(other_alias_state["connection_id"])
    assert other_alias_conn["comma_member"] == nil

    # A different user re-authorizing the same alias fails closed and clears comma_member.
    assert {:ok, other_user} =
             OAuthFlow.start_authorization(tenant_id(), group, "github", %{"alias" => "github"},
               authorized_by: "comma_user|other-user"
             )

    assert callback("github", %{"state" => other_user["state"], "code" => "other"}).status == 200
    {:ok, other_state} = AuthState.get(other_user["state"])
    {:ok, other_conn} = SalixStore.OAuth.get(other_state["connection_id"])
    assert other_conn["comma_member"] == nil

    # Re-establish provenance, then verify an unattributed reconnect also clears comma_member.
    assert {:ok, restore} =
             OAuthFlow.start_authorization(tenant_id(), group, "github", %{"alias" => "github"},
               comma_member: member
             )

    assert callback("github", %{"state" => restore["state"], "code" => "restore"}).status == 200

    assert {:ok, unattributed} =
             OAuthFlow.start_authorization(tenant_id(), group, "github", %{"alias" => "github"})

    assert callback("github", %{"state" => unattributed["state"], "code" => "anon"}).status == 200
    {:ok, unattr_state} = AuthState.get(unattributed["state"])
    {:ok, unattr_conn} = SalixStore.OAuth.get(unattr_state["connection_id"])
    assert unattr_conn["comma_member"] == nil
  end

  test "a BFT member grant has no Group binding and only its owner deletes it", %{group: group} do
    owner = %{"org_id" => "org-1", "member_id" => "member-1", "user_id" => "user-1"}

    assert {:ok, started} =
             OAuthFlow.start_authorization(tenant_id(), group, "github", %{"alias" => "brief"},
               bft_member: owner
             )

    assert callback("github", %{"state" => started["state"], "code" => "code"}).status == 200
    {:ok, completed} = AuthState.get(started["state"])
    assert completed["binding_id"] == nil
    {:ok, connection} = SalixStore.OAuth.get(completed["connection_id"])
    assert connection["bft_member"] == owner
    assert Salix.Control.OAuthBindings.list(group) == []

    other = %{owner | "member_id" => "member-2"}

    assert OAuthFlow.delete_member_connection(tenant_id(), completed["connection_id"], other) ==
             {:error, :not_found}

    assert {:ok, _still_there} = SalixStore.OAuth.get(completed["connection_id"])

    assert OAuthFlow.delete_member_connection(tenant_id(), completed["connection_id"], owner) ==
             :ok

    assert {:error, :not_found} = SalixStore.OAuth.get(completed["connection_id"])
  end

  test "callback replay loses: the state is consumed atomically", %{group: group} do
    {_url, state} = authorize(group)

    assert callback("github", %{"state" => state, "code" => "test-code"}).status == 200

    replay = callback("github", %{"state" => state, "code" => "test-code"})
    assert replay.status == 400
    assert replay.body =~ "authorization session expired"

    # The first outcome is untouched.
    assert {:ok, %{"status" => "completed"}} = AuthState.get(state)
  end

  test "failure paths: missing state, missing code, mismatch, expiry", %{group: group} do
    missing = req(:get, "/v1/oauth/github/callback")
    assert missing.status == 400
    assert missing.body =~ "missing state"

    {_url, no_code} = authorize(group, %{"alias" => "no-code"})
    resp = callback("github", %{"state" => no_code})
    assert resp.status == 400
    assert resp.body =~ "missing code"
    assert {:ok, %{"status" => "failed"}} = AuthState.get(no_code)

    # Provider mismatch: a github state arriving on the google callback.
    {_url, mismatched} = authorize(group, %{"alias" => "mismatch"})
    resp = callback("google", %{"state" => mismatched, "code" => "test-code"})
    assert resp.status == 400
    assert resp.body =~ "provider mismatch"

    assert {:ok, %{"status" => "failed", "error" => "provider mismatch"}} =
             AuthState.get(mismatched)

    # Expired state: the callback reports the session expired and the record
    # flips to a terminal status.
    now = SystemsClock.system_time(:millisecond)
    stale_state = "expired-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    :ok =
      AuthState.create(%{
        "state" => stale_state,
        "tenant" => tenant_id(),
        "group_id" => group,
        "provider" => "github",
        "alias" => "stale",
        "scopes" => [],
        "code_verifier" => "v",
        "redirect_uri" => base() <> "/v1/oauth/github/callback",
        "origin" => "web",
        "expires_at" => now - 1000,
        "created_at" => now - 700_000
      })

    resp = callback("github", %{"state" => stale_state, "code" => "test-code"})
    assert resp.status == 400
    assert resp.body =~ "authorization session expired"
    assert {:ok, %{"status" => "expired"}} = AuthState.get(stale_state)

    # No binding materialized from any failure path.
    assert Salix.Control.OAuthBindings.list(group) == []
  end

  test "re-authorizing an alias repoints the binding and cleans up the orphan",
       %{group: group} do
    MockProvider.set_access_token("tok-a")
    {_url, first} = authorize(group, %{"alias" => "work"})
    assert callback("github", %{"state" => first, "code" => "c1"}).status == 200

    [binding] = Salix.Control.OAuthBindings.list(group)
    first_conn = binding["connection_id"]
    assert {:ok, %{"access_token" => "tok-a"}} = SalixStore.OAuth.get(first_conn)

    # Different token material → the orphaned connection is deleted.
    MockProvider.set_access_token("tok-b")
    {_url, second} = authorize(group, %{"alias" => "work"})
    assert callback("github", %{"state" => second, "code" => "c2"}).status == 200

    assert [rebound] = Salix.Control.OAuthBindings.list(group)
    assert rebound["binding_id"] == binding["binding_id"]
    assert rebound["connection_id"] != first_conn
    assert {:ok, %{"access_token" => "tok-b"}} = SalixStore.OAuth.get(rebound["connection_id"])
    assert SalixStore.OAuth.get(first_conn) == {:error, :not_found}
  end

  test "deleting the last binding removes the connection", %{group: group} do
    {_url, state} = authorize(group, %{"alias" => "work"})
    assert callback("github", %{"state" => state, "code" => "c"}).status == 200

    [binding] = Salix.Control.OAuthBindings.list(group)
    connection_id = binding["connection_id"]
    assert {:ok, _} = SalixStore.OAuth.get(connection_id)

    deleted =
      treq(
        :delete,
        "/v1/runtime/agent-groups/#{group}/oauth-connections/#{binding["binding_id"]}"
      )

    assert deleted.body["status"] == "deleted"
    assert Salix.Control.OAuthBindings.list(group) == []
    assert SalixStore.OAuth.get(connection_id) == {:error, :not_found}

    # Idempotence at the HTTP layer: the binding is gone → tenant-scoped 404.
    assert treq(
             :delete,
             "/v1/runtime/agent-groups/#{group}/oauth-connections/#{binding["binding_id"]}"
           ).status ==
             404
  end

  test "deleting one of two Slack grants that share a token leaves the token alive",
       %{group: group} do
    # Slack gives one user the same token on every grant of the app.
    MockProvider.set_access_token("xoxp-shared")

    for alias_name <- ["work", "personal"] do
      {:ok, %{"state" => state}} =
        OAuthFlow.start_authorization(tenant_id(), group, "slack", %{
          "alias" => alias_name,
          "scopes" => ["users:read"]
        })

      assert callback("slack", %{"state" => state, "code" => alias_name}).status == 200
    end

    bindings = Map.new(Salix.Control.OAuthBindings.list(group), &{&1["alias"], &1})
    delete = &treq(:delete, "/v1/runtime/agent-groups/#{group}/oauth-connections/#{&1}")
    revokes = fn -> Enum.count(MockProvider.requests(), &(&1.path == "/slack/auth.revoke")) end

    assert delete.(bindings["work"]["binding_id"]).body["status"] == "deleted"
    assert revokes.() == 0
    assert {:ok, _} = SalixStore.OAuth.get(bindings["personal"]["connection_id"])

    # The last holder's deletion revokes it.
    assert delete.(bindings["personal"]["binding_id"]).body["status"] == "deleted"
    assert revokes.() == 1
  end

  test "provider app reads never echo the stored secret" do
    put =
      treq(:put, "/v1/runtime/oauth/provider-apps/github", json: %{client_id: "gh-client"})

    assert put.status == 200
    assert put.body["client_secret_configured"] == true
    refute Map.has_key?(put.body, "client_secret")

    listed =
      Enum.find(
        treq(:get, "/v1/runtime/oauth/provider-apps").body,
        &(&1["provider"] == "github")
      )

    assert listed["client_id"] == "gh-client"
    assert listed["client_secret_configured"] == true
    refute Map.has_key?(listed, "client_secret")

    # The flow-side read returns the full credentials (pointer-merge kept the
    # secret through the client_id-only PUT above).
    assert {:ok, %{"client_id" => "gh-client", "client_secret" => "gh-secret"}} =
             Salix.Control.OAuthApps.get(tenant_id(), "github")
  end

  test "start_authorization rejects untrusted external redirect_after origins", %{group: group} do
    for bad <- ["https://evil.example/phish", "//evil.example/phish", "javascript:alert(1)"] do
      assert {:error, {:bad_request, "redirect_after must use a configured Comma web origin"}} =
               OAuthFlow.start_authorization(tenant_id(), group, "github", %{
                 "alias" => "work",
                 "redirect_after" => bad
               })
    end

    assert {:ok, %{"state" => state1}} =
             OAuthFlow.start_authorization(tenant_id(), group, "github", %{
               "alias" => "work",
               "redirect_after" => "http://localhost:4102/settings"
             })

    assert {:ok, %{"redirect_after" => "http://localhost:4102/settings"}} = AuthState.get(state1)

    assert {:ok, %{"state" => state2}} =
             OAuthFlow.start_authorization(tenant_id(), group, "github", %{
               "alias" => "work2",
               "redirect_after" => "/settings"
             })

    assert {:ok, %{"redirect_after" => "/settings"}} = AuthState.get(state2)
  end

  test "handle_callback falls back to completion page if stored redirect_after is disallowed", %{
    group: group
  } do
    now = SystemsClock.system_time(:millisecond)
    state = "tampered-redirect-state"

    :ok =
      AuthState.create(%{
        "state" => state,
        "tenant" => tenant_id(),
        "group_id" => group,
        "provider" => "github",
        "alias" => "work",
        "scopes" => ["repo"],
        "code_verifier" => "verifier",
        "redirect_uri" => "http://127.0.0.1/v1/oauth/github/callback",
        "redirect_after" => "https://evil.example/phish",
        "origin" => "web",
        "status" => "pending",
        "expires_at" => now + 600_000,
        "created_at" => now
      })

    assert {:page, 200, html} =
             OAuthFlow.handle_callback("github", %{"state" => state, "code" => "ok-code"})

    assert is_binary(html)
  end
end
