defmodule SalixWeb.OAuthEgressProxyTest do
  use SystemsClock.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias Salix.Bindings.MCPCredentials
  alias Salix.Control.{Groups, OAuthApps, OAuthBindings, Tenants}
  alias SalixAgent.Principal
  alias SalixStore.OAuth.EgressProxyToken
  alias SalixWeb.OAuthEgressProxy.Limiter

  @router_opts SalixWeb.Router.init([])

  defmodule FakeWorkspaces do
    def get_by_group(group_id) do
      case :persistent_term.get({__MODULE__, :workspace}, nil) do
        {^group_id, ws} -> {:ok, ws}
        _ -> {:error, :not_found}
      end
    end
  end

  setup do
    prev_s3 = SystemsRuntime.get_env(:salix_store, :s3_backend)
    prev_secret = SystemsRuntime.get_env(:salix_store, :compute_workload_credential_secret)
    prev_http = SystemsRuntime.get_env(:salix_web, :oauth_egress_proxy_http_client)
    prev_ws = SystemsRuntime.get_env(:salix_agent, :workspaces_mod)
    prev_refresher = SystemsRuntime.get_env(:salix_agent, :oauth_refresher_fn)
    prev_overrides = SystemsRuntime.get_env(:salix_store, :oauth_endpoint_overrides)
    prev_max_total = SystemsRuntime.get_env(:salix_web, :oauth_egress_proxy_max_inflight_total)

    prev_max_per_tenant =
      SystemsRuntime.get_env(:salix_web, :oauth_egress_proxy_max_inflight_per_tenant)

    prev_max_per_conn =
      SystemsRuntime.get_env(:salix_web, :oauth_egress_proxy_max_inflight_per_connection)

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    start_supervised!(SalixStore.S3.Fake)
    :ok = SalixStore.S3.Fake.reset()
    SalixWeb.OAuthEgressProxy.reset_inflight_for_test()

    SystemsRuntime.put_env(
      :salix_store,
      :compute_workload_credential_secret,
      String.duplicate("e", 40)
    )

    SystemsRuntime.put_env(:salix_agent, :workspaces_mod, FakeWorkspaces)
    :persistent_term.erase({FakeWorkspaces, :workspace})

    on_exit(fn ->
      :persistent_term.erase({FakeWorkspaces, :workspace})
      SalixWeb.OAuthEgressProxy.reset_inflight_for_test()

      for {app, key, prev} <- [
            {:salix_store, :s3_backend, prev_s3},
            {:salix_store, :compute_workload_credential_secret, prev_secret},
            {:salix_web, :oauth_egress_proxy_http_client, prev_http},
            {:salix_agent, :workspaces_mod, prev_ws},
            {:salix_agent, :oauth_refresher_fn, prev_refresher},
            {:salix_store, :oauth_endpoint_overrides, prev_overrides},
            {:salix_web, :oauth_egress_proxy_max_inflight_total, prev_max_total},
            {:salix_web, :oauth_egress_proxy_max_inflight_per_tenant, prev_max_per_tenant},
            {:salix_web, :oauth_egress_proxy_max_inflight_per_connection, prev_max_per_conn}
          ] do
        if is_nil(prev),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, prev)
      end
    end)

    {:ok, %{"tenant_id" => tenant_id}} = Tenants.create(%{"name" => "Proxy Test"})
    owner = Principal.encode!({:comma_user, "usr_lin"})

    {:ok, %{"group_id" => group_id}} =
      Groups.create(
        %{
          "name" => "Proxy Group"
        },
        tenant_id
      )

    %{tenant_id: tenant_id, group_id: group_id, owner: owner}
  end

  # Uses real `SalixWeb.OAuthFlow.connection_record/5` field shape (`"tenant"`, never `"tenant_id"`).
  defp seed_member!(tenant_id, group_id, provider, owner, opts \\ []) do
    conn_id =
      Keyword.get(
        opts,
        :connection_id,
        "oac1_proxy_#{provider}_#{SystemsRuntime.Proc.unique_integer([:positive])}"
      )

    alias_name = Keyword.get(opts, :alias, "#{provider}-member")
    real_token = Keyword.get(opts, :access_token, "u-real-secret-#{provider}-12345")
    status = Keyword.get(opts, :status, "active")
    verification_method = Keyword.get(opts, :verification_method, "browser_oauth")
    enabled = Keyword.get(opts, :enabled, true)

    expires_at =
      Keyword.get(opts, :expires_at, SystemsClock.system_time(:millisecond) + 3_600_000)

    scopes =
      Keyword.get(opts, :scopes, [
        "im:chat:readonly",
        "im:message",
        "im:message.send_as_user",
        "docx:document"
      ])

    conn_record = %{
      "connection_id" => conn_id,
      "tenant" => Keyword.get(opts, :conn_tenant, tenant_id),
      "provider" => Keyword.get(opts, :conn_provider, provider),
      "status" => status,
      "owner" => owner,
      "provider_account_id" => "ou_lin_1",
      "access_token" => real_token,
      "refresh_token" => "ur-refresh-#{provider}",
      "verification_method" => verification_method,
      "scopes" => scopes,
      "expires_at" => expires_at
    }

    conn_record =
      case Keyword.get(opts, :app_source) do
        nil -> conn_record
        source -> Map.put(conn_record, "app_source", source)
      end

    :ok = SalixStore.OAuth.put(conn_id, conn_record)

    {:ok, binding, _prev} =
      OAuthBindings.put(tenant_id, group_id, provider, alias_name, conn_id)

    if enabled == false do
      {:ok, _} = OAuthBindings.update(group_id, binding["binding_id"], %{"enabled" => false})
    end

    proxy_token =
      if alias_name == "#{provider}-member" do
        {:ok, tok} =
          EgressProxyToken.mint(%{
            tenant_id: tenant_id,
            group_id: group_id,
            provider: provider,
            alias: alias_name,
            connection_id: conn_id,
            owner: owner
          })

        tok
      else
        nil
      end

    %{conn_id: conn_id, binding: binding, real_token: real_token, proxy_token: proxy_token}
  end

  test "forwards Feishu and Lark GET/POST using real OAuthFlow connection shape (tenant key without tenant_id), strips headers, sets nosniff, and redacts secrets",
       %{tenant_id: tenant_id, group_id: group_id, owner: owner} do
    test_pid = self()

    for {provider, expected_origin} <- [
          {"feishu", "https://open.feishu.cn"},
          {"lark", "https://open.larksuite.com"}
        ] do
      seeded = seed_member!(tenant_id, group_id, provider, owner)

      # Verify stored connection matches OAuthFlow shape: has "tenant", has no "tenant_id".
      {:ok, stored} = SalixStore.OAuth.get(seeded.conn_id)
      assert stored["tenant"] == tenant_id
      refute Map.has_key?(stored, "tenant_id")

      SystemsRuntime.put_env(:salix_web, :oauth_egress_proxy_http_client, fn req ->
        SystemsRuntime.Proc.send(test_pid, {:upstream_req, provider, req})

        {:ok,
         %{
           status: 200,
           headers: [
             {"content-type", "application/json"},
             {"x-tt-logid", "log-123"},
             {"set-cookie", "session=secret; HttpOnly"},
             {"www-authenticate", "Bearer realm=upstream"},
             {"x-internal-secret", "drop-me"}
           ],
           body: ~s({"code":0,"echo":"#{seeded.real_token}","doc":"DoxcnAbC123"})
         }}
      end)

      resp =
        conn(
          :get,
          "/v1/oauth/egress-proxy/#{provider}/open-apis/docx/v1/documents/DoxcnAbC123?page_size=20"
        )
        |> put_req_header("authorization", "Bearer #{seeded.proxy_token}")
        |> put_req_header("accept", "application/json")
        |> put_req_header("x-lark-request-id", "req-1")
        |> put_req_header("cookie", "evil=1")
        |> put_req_header("x-forwarded-for", "1.2.3.4")
        |> SalixWeb.Router.call(@router_opts)

      assert resp.status == 200
      assert get_resp_header(resp, "x-tt-logid") == ["log-123"]
      assert get_resp_header(resp, "x-content-type-options") == ["nosniff"]
      assert get_resp_header(resp, "set-cookie") == []
      assert get_resp_header(resp, "www-authenticate") == []
      assert get_resp_header(resp, "x-internal-secret") == []
      refute resp.resp_body =~ seeded.real_token
      assert resp.resp_body =~ "[REDACTED]"
      assert resp.resp_body =~ "DoxcnAbC123"

      assert_received {:upstream_req, ^provider, req}
      assert req.method == "GET"
      assert req.url == "#{expected_origin}/open-apis/docx/v1/documents/DoxcnAbC123?page_size=20"
      assert req.redirect == false
      assert {"authorization", "Bearer " <> seeded.real_token} in req.headers
      assert {"x-lark-request-id", "req-1"} in req.headers
      refute Enum.any?(req.headers, fn {k, _} -> k in ["cookie", "x-forwarded-for"] end)

      # POST with multipart/binary body passes through without Plug.Parsers 415
      raw_multipart =
        "--bound\r\nContent-Disposition: form-data; name=\"file\"\r\n\r\nBIN\x00DATA\r\n--bound--"

      post_resp =
        conn(
          :post,
          "/v1/oauth/egress-proxy/#{provider}/open-apis/drive/v1/medias/upload_all",
          raw_multipart
        )
        |> put_req_header("authorization", "Bearer #{seeded.proxy_token}")
        |> put_req_header("content-type", "multipart/form-data; boundary=bound")
        |> SalixWeb.Router.call(@router_opts)

      assert post_resp.status == 200
      assert_received {:upstream_req, ^provider, post_req}
      assert post_req.method == "POST"
      assert post_req.body == raw_multipart
    end
  end

  test "blocks all IM/message write paths, VC message writes, and delimiter/encoding bypasses with 403 without calling upstream",
       %{tenant_id: tenant_id, group_id: group_id, owner: owner} do
    test_pid = self()

    SystemsRuntime.put_env(:salix_web, :oauth_egress_proxy_http_client, fn req ->
      SystemsRuntime.Proc.send(test_pid, {:unexpected_upstream, req})
      {:ok, %{status: 200, headers: [], body: "{}"}}
    end)

    for provider <- ~w(feishu lark) do
      seeded = seed_member!(tenant_id, group_id, provider, owner)

      for path <- [
            "/open-apis/im/v1/chats",
            "/open-apis/im/v1/pins",
            "/open-apis/im/v1/messages",
            "/open-apis/im/v1/messages/om_123/reply",
            "/open-apis/im/v1/messages/om_123/forward",
            "/open-apis/im/v1/batch_messages",
            "/open-apis/im/v1/batch_messages/bm_123",
            "/open-apis/message/v4/send",
            "/open-apis/message/v4/batch_send",
            "/open-apis/im/v1/threads/omt_123/forward",
            "/open-apis/vc/v1/meetings/123/message",
            "/open-apis/im/v1/%6Dessages",
            "/open-apis/im/v1/messages/..%2fmessages",
            "/open-apis/docx/v1/documents;evil"
          ] do
        resp =
          conn(:post, "/v1/oauth/egress-proxy/#{provider}#{path}", ~s({"msg_type":"text"}))
          |> put_req_header("authorization", "Bearer #{seeded.proxy_token}")
          |> put_req_header("content-type", "application/json")
          |> SalixWeb.Router.call(@router_opts)

        assert resp.status == 403, "expected 403 for #{provider} POST #{path}, got #{resp.status}"
        assert get_resp_header(resp, "x-content-type-options") == ["nosniff"]
        assert Jason.decode!(resp.resp_body)["error"] == "im_send_blocked_by_egress_proxy"
      end

      # Encoded delimiters / non-ASCII on GET are rejected by sanitize_forward_path
      for bad_get <- [
            "/open-apis/docx/v1/doc%3b1",
            "/open-apis/docx/v1/doc%3f1",
            "/open-apis/docx/v1/doc%231",
            "/open-apis/docx/v1/doc%2520",
            "/open-apis/docx/v1/文档"
          ] do
        resp =
          conn(:get, "/v1/oauth/egress-proxy/#{provider}#{bad_get}")
          |> put_req_header("authorization", "Bearer #{seeded.proxy_token}")
          |> SalixWeb.Router.call(@router_opts)

        assert resp.status == 403
        assert Jason.decode!(resp.resp_body)["error"] == "path_not_allowed"
      end
    end

    refute_received {:unexpected_upstream, _}
  end

  test "rejects missing, tampered, and expired tokens with 401", %{
    tenant_id: tenant_id,
    group_id: group_id,
    owner: owner
  } do
    seeded = seed_member!(tenant_id, group_id, "feishu", owner)

    resp =
      conn(:get, "/v1/oauth/egress-proxy/feishu/open-apis/docx/v1/documents/1")
      |> SalixWeb.Router.call(@router_opts)

    assert resp.status == 401
    assert get_resp_header(resp, "x-content-type-options") == ["nosniff"]

    resp =
      conn(:get, "/v1/oauth/egress-proxy/feishu/open-apis/docx/v1/documents/1")
      |> put_req_header("authorization", "Bearer #{seeded.proxy_token}tamper")
      |> SalixWeb.Router.call(@router_opts)

    assert resp.status == 401

    {:ok, expired_token} =
      EgressProxyToken.mint(
        %{
          tenant_id: tenant_id,
          group_id: group_id,
          provider: "feishu",
          alias: "feishu-member",
          connection_id: seeded.conn_id,
          owner: owner
        },
        now: SystemsClock.system_time(:second) - 3_600,
        ttl_seconds: 60
      )

    resp =
      conn(:get, "/v1/oauth/egress-proxy/feishu/open-apis/docx/v1/documents/1")
      |> put_req_header("authorization", "Bearer #{expired_token}")
      |> SalixWeb.Router.call(@router_opts)

    assert resp.status == 401
    assert Jason.decode!(resp.resp_body)["error"] == "token_expired"
  end

  test "enforces provider/tenant match, disabled binding, strict Swarm governance, rebound/revoked connection, and privacy group fail-closed",
       %{tenant_id: tenant_id, group_id: group_id, owner: owner} do
    SystemsRuntime.put_env(:salix_web, :oauth_egress_proxy_http_client, fn _req ->
      {:ok, %{status: 200, headers: [], body: "{}"}}
    end)

    seeded = seed_member!(tenant_id, group_id, "feishu", owner)

    # Provider mismatch on route
    resp =
      conn(:get, "/v1/oauth/egress-proxy/lark/open-apis/docx/v1/documents/1")
      |> put_req_header("authorization", "Bearer #{seeded.proxy_token}")
      |> SalixWeb.Router.call(@router_opts)

    assert resp.status == 403
    assert Jason.decode!(resp.resp_body)["error"] == "provider_mismatch"

    # Non-/open-apis/ path
    resp =
      conn(:get, "/v1/oauth/egress-proxy/feishu/authen/v1/user_info")
      |> put_req_header("authorization", "Bearer #{seeded.proxy_token}")
      |> SalixWeb.Router.call(@router_opts)

    assert resp.status == 403
    assert Jason.decode!(resp.resp_body)["error"] == "path_not_allowed"

    # Wrong owner
    {:ok, wrong_owner_token} =
      EgressProxyToken.mint(%{
        tenant_id: tenant_id,
        group_id: group_id,
        provider: "feishu",
        alias: "feishu-member",
        connection_id: seeded.conn_id,
        owner: Principal.encode!({:comma_user, "usr_other"})
      })

    resp =
      conn(:get, "/v1/oauth/egress-proxy/feishu/open-apis/docx/v1/documents/1")
      |> put_req_header("authorization", "Bearer #{wrong_owner_token}")
      |> SalixWeb.Router.call(@router_opts)

    assert resp.status == 403
    assert Jason.decode!(resp.resp_body)["error"] == "owner_mismatch"

    # Disabled binding
    {:ok, _} = OAuthBindings.update(group_id, seeded.binding["binding_id"], %{"enabled" => false})

    resp =
      conn(:get, "/v1/oauth/egress-proxy/feishu/open-apis/docx/v1/documents/1")
      |> put_req_header("authorization", "Bearer #{seeded.proxy_token}")
      |> SalixWeb.Router.call(@router_opts)

    assert resp.status == 403
    assert Jason.decode!(resp.resp_body)["error"] == "binding_disabled"

    {:ok, _} = OAuthBindings.update(group_id, seeded.binding["binding_id"], %{"enabled" => true})

    # Revoked connection
    {:ok, current_conn} = SalixStore.OAuth.get(seeded.conn_id)
    :ok = SalixStore.OAuth.put(seeded.conn_id, Map.put(current_conn, "status", "revoked"))

    resp =
      conn(:get, "/v1/oauth/egress-proxy/feishu/open-apis/docx/v1/documents/1")
      |> put_req_header("authorization", "Bearer #{seeded.proxy_token}")
      |> SalixWeb.Router.call(@router_opts)

    assert resp.status == 403
    assert Jason.decode!(resp.resp_body)["error"] == "connection_inactive"

    # Tenant mismatch on stored connection
    :ok =
      SalixStore.OAuth.put(
        seeded.conn_id,
        current_conn |> Map.put("status", "active") |> Map.put("tenant", "tnt_other")
      )

    resp =
      conn(:get, "/v1/oauth/egress-proxy/feishu/open-apis/docx/v1/documents/1")
      |> put_req_header("authorization", "Bearer #{seeded.proxy_token}")
      |> SalixWeb.Router.call(@router_opts)

    assert resp.status == 403
    assert Jason.decode!(resp.resp_body)["error"] == "tenant_mismatch"

    # Provider mismatch on stored connection
    :ok =
      SalixStore.OAuth.put(
        seeded.conn_id,
        current_conn |> Map.put("status", "active") |> Map.put("provider", "lark")
      )

    resp =
      conn(:get, "/v1/oauth/egress-proxy/feishu/open-apis/docx/v1/documents/1")
      |> put_req_header("authorization", "Bearer #{seeded.proxy_token}")
      |> SalixWeb.Router.call(@router_opts)

    assert resp.status == 403
    assert Jason.decode!(resp.resp_body)["error"] == "provider_mismatch"

    # Rebound connection_id
    :ok = SalixStore.OAuth.put(seeded.conn_id, Map.put(current_conn, "status", "active"))
    new_conn_id = "oac1_rebound_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    :ok = SalixStore.OAuth.put(new_conn_id, Map.put(current_conn, "connection_id", new_conn_id))

    {:ok, _binding, _prev} =
      OAuthBindings.put(tenant_id, group_id, "feishu", "feishu-member", new_conn_id)

    resp =
      conn(:get, "/v1/oauth/egress-proxy/feishu/open-apis/docx/v1/documents/1")
      |> put_req_header("authorization", "Bearer #{seeded.proxy_token}")
      |> SalixWeb.Router.call(@router_opts)

    assert resp.status == 403
    assert Jason.decode!(resp.resp_body)["error"] == "connection_rebound"

    # Strict Swarm governance rejects non-lead
    strict_group_id = SalixStore.Ids.new_group_id(tenant_id)

    SalixAgent.TestSupport.create_control_group!(strict_group_id, %{
      "name" => "Strict Swarm",
      "strict_governance" => true,
      "lead_principals" => [Principal.encode!({:comma_user, "usr_lead_only"})]
    })

    strict_seeded = seed_member!(tenant_id, strict_group_id, "feishu", owner)

    resp =
      conn(:get, "/v1/oauth/egress-proxy/feishu/open-apis/docx/v1/documents/1")
      |> put_req_header("authorization", "Bearer #{strict_seeded.proxy_token}")
      |> SalixWeb.Router.call(@router_opts)

    assert resp.status == 403
    assert Jason.decode!(resp.resp_body)["error"] == "governance_forbidden"

    # Privacy group forbidden
    priv_group_id = SalixStore.Ids.new_group_id(tenant_id)

    SalixAgent.TestSupport.create_control_group!(priv_group_id, %{
      "name" => "Privacy Group",
      "project_kind" => "privacy"
    })

    priv_seeded = seed_member!(tenant_id, priv_group_id, "feishu", owner)

    resp =
      conn(:get, "/v1/oauth/egress-proxy/feishu/open-apis/docx/v1/documents/1")
      |> put_req_header("authorization", "Bearer #{priv_seeded.proxy_token}")
      |> SalixWeb.Router.call(@router_opts)

    assert resp.status == 403
    assert Jason.decode!(resp.resp_body)["error"] == "privacy_group_forbidden"
  end

  test "enforces 4A require_directory_email_match fail-closed on browser_oauth and RPC errors", %{
    tenant_id: tenant_id,
    group_id: group_id,
    owner: owner
  } do
    SystemsRuntime.put_env(:salix_web, :oauth_egress_proxy_http_client, fn _req ->
      {:ok, %{status: 200, headers: [], body: ~s({"code":0})}}
    end)

    :persistent_term.put(
      {FakeWorkspaces, :workspace},
      {group_id, %{"kind" => "team", "org_id" => "org_missing_rpc"}}
    )

    browser_seeded =
      seed_member!(tenant_id, group_id, "feishu", owner, verification_method: "browser_oauth")

    resp =
      conn(:get, "/v1/oauth/egress-proxy/feishu/open-apis/docx/v1/documents/1")
      |> put_req_header("authorization", "Bearer #{browser_seeded.proxy_token}")
      |> SalixWeb.Router.call(@router_opts)

    assert resp.status == 403
    assert Jason.decode!(resp.resp_body)["error"] == "directory_email_verification_required"

    verified_seeded =
      seed_member!(tenant_id, group_id, "lark", owner,
        verification_method: "device_directory_email"
      )

    resp =
      conn(:get, "/v1/oauth/egress-proxy/lark/open-apis/docx/v1/documents/1")
      |> put_req_header("authorization", "Bearer #{verified_seeded.proxy_token}")
      |> SalixWeb.Router.call(@router_opts)

    assert resp.status == 403
    assert Jason.decode!(resp.resp_body)["error"] == "org_policy_unavailable"
  end

  test "marks connection reauthorization_required when upstream refuses token", %{
    tenant_id: tenant_id,
    group_id: group_id,
    owner: owner
  } do
    seeded = seed_member!(tenant_id, group_id, "feishu", owner)

    SystemsRuntime.put_env(:salix_web, :oauth_egress_proxy_http_client, fn _req ->
      {:ok,
       %{
         status: 400,
         headers: [{"content-type", "application/json"}],
         body: ~s({"code":99991668,"msg":"Invalid access token for authorization."})
       }}
    end)

    resp =
      conn(:get, "/v1/oauth/egress-proxy/feishu/open-apis/docx/v1/documents/1")
      |> put_req_header("authorization", "Bearer #{seeded.proxy_token}")
      |> SalixWeb.Router.call(@router_opts)

    assert resp.status == 400
    assert {:ok, %{"status" => "reauthorization_required"}} = SalixStore.OAuth.get(seeded.conn_id)

    resp2 =
      conn(:get, "/v1/oauth/egress-proxy/feishu/open-apis/docx/v1/documents/1")
      |> put_req_header("authorization", "Bearer #{seeded.proxy_token}")
      |> SalixWeb.Router.call(@router_opts)

    assert resp2.status == 403
    assert Jason.decode!(resp2.resp_body)["error"] == "connection_inactive"
  end

  test "refreshes expiring tokens for Feishu and Lark, marks reauthorization_required on refresh failure, and enforces 10 MiB bounds",
       %{tenant_id: tenant_id, group_id: group_id, owner: owner} do
    test_pid = self()

    for provider <- ~w(feishu lark) do
      {:ok, _} =
        OAuthApps.put(tenant_id, provider, %{
          "client_id" => "cli_own_#{provider}",
          "client_secret" => "sec_own_#{provider}"
        })

      seeded =
        seed_member!(tenant_id, group_id, provider, owner,
          access_token: "u-stale-#{provider}",
          expires_at: SystemsClock.system_time(:millisecond) + 10_000
        )

      SystemsRuntime.put_env(:salix_agent, :oauth_refresher_fn, fn _adapter, _app, _conn ->
        {:ok,
         %{
           "access_token" => "u-refreshed-#{provider}",
           "refresh_token" => "ur-refreshed-#{provider}",
           "expires_at" => SystemsClock.system_time(:millisecond) + 7_200_000
         }}
      end)

      SystemsRuntime.put_env(:salix_web, :oauth_egress_proxy_http_client, fn req ->
        SystemsRuntime.Proc.send(test_pid, {:refreshed_req, provider, req})

        {:ok,
         %{status: 200, headers: [{"content-type", "application/json"}], body: ~s({"code":0})}}
      end)

      resp =
        conn(:get, "/v1/oauth/egress-proxy/#{provider}/open-apis/docx/v1/documents/1")
        |> put_req_header("authorization", "Bearer #{seeded.proxy_token}")
        |> SalixWeb.Router.call(@router_opts)

      assert resp.status == 200
      assert_received {:refreshed_req, ^provider, req}
      assert {"authorization", "Bearer u-refreshed-#{provider}"} in req.headers
    end

    # Refresh failure (`:reauthorization_required`) flips status and returns 403
    {:ok, %{"group_id" => fail_group_id}} = Groups.create(%{"name" => "Fail Refresh"}, tenant_id)

    failing =
      seed_member!(tenant_id, fail_group_id, "feishu", owner,
        access_token: "u-expiring-fail",
        expires_at: SystemsClock.system_time(:millisecond) + 10_000
      )

    SystemsRuntime.put_env(:salix_agent, :oauth_refresher_fn, fn _adapter, _app, _conn ->
      {:error, :reauthorization_required}
    end)

    resp_reauth =
      conn(:get, "/v1/oauth/egress-proxy/feishu/open-apis/docx/v1/documents/1")
      |> put_req_header("authorization", "Bearer #{failing.proxy_token}")
      |> SalixWeb.Router.call(@router_opts)

    assert resp_reauth.status == 403
    assert Jason.decode!(resp_reauth.resp_body)["error"] == "reauthorization_required"

    assert {:ok, %{"status" => "reauthorization_required"}} =
             SalixStore.OAuth.get(failing.conn_id)

    # 10 MiB request & response bounds
    {:ok, %{"group_id" => bounds_group_id}} = Groups.create(%{"name" => "Bounds"}, tenant_id)
    active = seed_member!(tenant_id, bounds_group_id, "feishu", owner)
    oversized = :binary.copy("a", SalixWeb.OAuthEgressProxy.max_body_bytes() + 1)

    resp_413 =
      conn(:post, "/v1/oauth/egress-proxy/feishu/open-apis/drive/v1/medias/upload_all", oversized)
      |> put_req_header("authorization", "Bearer #{active.proxy_token}")
      |> put_req_header("content-type", "application/octet-stream")
      |> SalixWeb.Router.call(@router_opts)

    assert resp_413.status == 413
    assert Jason.decode!(resp_413.resp_body)["error"] == "payload_too_large"

    SystemsRuntime.put_env(:salix_web, :oauth_egress_proxy_http_client, fn _req ->
      {:ok, %{status: 200, headers: [], body: oversized}}
    end)

    resp_502 =
      conn(:get, "/v1/oauth/egress-proxy/feishu/open-apis/docx/v1/documents/1")
      |> put_req_header("authorization", "Bearer #{active.proxy_token}")
      |> SalixWeb.Router.call(@router_opts)

    assert resp_502.status == 502
    assert Jason.decode!(resp_502.resp_body)["error"] == "upstream_response_too_large"
  end

  test "enforces 3-tier concurrency gate (per-connection, per-tenant, global) with 429 and reclaims slots on :DOWN crash",
       %{
         tenant_id: tenant_id,
         group_id: group_id,
         owner: owner
       } do
    {:ok, %{"tenant_id" => other_tenant_id}} = Tenants.create(%{"name" => "Other Tenant"})

    {:ok, %{"group_id" => other_group_id}} =
      Groups.create(%{"name" => "Other Group"}, other_tenant_id)

    seeded_same_conn = seed_member!(tenant_id, group_id, "feishu", owner)
    seeded_same_tenant = seed_member!(tenant_id, group_id, "lark", owner)
    seeded_other_tenant = seed_member!(other_tenant_id, other_group_id, "feishu", owner)

    SystemsRuntime.put_env(:salix_web, :oauth_egress_proxy_max_inflight_per_connection, 1)
    SystemsRuntime.put_env(:salix_web, :oauth_egress_proxy_max_inflight_per_tenant, 1)
    SystemsRuntime.put_env(:salix_web, :oauth_egress_proxy_max_inflight_total, 2)

    SystemsRuntime.put_env(:salix_web, :oauth_egress_proxy_http_client, fn _req ->
      # Same connection -> 429 (per-connection cap)
      resp_conn =
        conn(:get, "/v1/oauth/egress-proxy/feishu/open-apis/docx/v1/documents/1")
        |> put_req_header("authorization", "Bearer #{seeded_same_conn.proxy_token}")
        |> SalixWeb.Router.call(@router_opts)

      assert resp_conn.status == 429
      assert get_resp_header(resp_conn, "retry-after") == ["1"]
      assert get_resp_header(resp_conn, "x-content-type-options") == ["nosniff"]
      assert Jason.decode!(resp_conn.resp_body)["error"] == "too_many_requests"

      # Different connection in same tenant -> 429 (per-tenant cap)
      resp_tenant =
        conn(:get, "/v1/oauth/egress-proxy/lark/open-apis/docx/v1/documents/1")
        |> put_req_header("authorization", "Bearer #{seeded_same_tenant.proxy_token}")
        |> SalixWeb.Router.call(@router_opts)

      assert resp_tenant.status == 429
      assert get_resp_header(resp_tenant, "retry-after") == ["1"]

      # Lower global cap to 1 -> different tenant also hits 429 (global cap)
      SystemsRuntime.put_env(:salix_web, :oauth_egress_proxy_max_inflight_total, 1)

      resp_global =
        conn(:get, "/v1/oauth/egress-proxy/feishu/open-apis/docx/v1/documents/1")
        |> put_req_header("authorization", "Bearer #{seeded_other_tenant.proxy_token}")
        |> SalixWeb.Router.call(@router_opts)

      assert resp_global.status == 429
      assert get_resp_header(resp_global, "retry-after") == ["1"]

      {:ok, %{status: 200, headers: [{"content-type", "application/json"}], body: ~s({"code":0})}}
    end)

    resp1 =
      conn(:get, "/v1/oauth/egress-proxy/feishu/open-apis/docx/v1/documents/1")
      |> put_req_header("authorization", "Bearer #{seeded_same_conn.proxy_token}")
      |> SalixWeb.Router.call(@router_opts)

    assert resp1.status == 200

    # Abrupt process kill (`:kill` / HTTP/2 RST_STREAM) reclaims slot via Limiter :DOWN monitor
    test_pid = self()

    holder =
      SystemsRuntime.Proc.spawn(fn ->
        {:ok, _ref} = Limiter.acquire(tenant_id, seeded_same_conn.conn_id)
        SystemsRuntime.Proc.send(test_pid, :slot_held)

        receive do
          :never -> :ok
        end
      end)

    receive do
      :slot_held -> :ok
    end

    resp_held =
      conn(:get, "/v1/oauth/egress-proxy/feishu/open-apis/docx/v1/documents/1")
      |> put_req_header("authorization", "Bearer #{seeded_same_conn.proxy_token}")
      |> SalixWeb.Router.call(@router_opts)

    assert resp_held.status == 429

    holder_mon = SystemsRuntime.Proc.monitor(holder)
    SystemsRuntime.Proc.exit(holder, :kill)

    receive do
      {:DOWN, ^holder_mon, :process, ^holder, :killed} -> :ok
    end

    _ = :sys.get_state(Limiter)

    SystemsRuntime.put_env(:salix_web, :oauth_egress_proxy_http_client, fn _req ->
      {:ok, %{status: 200, headers: [{"content-type", "application/json"}], body: ~s({"code":0})}}
    end)

    resp_after_kill =
      conn(:get, "/v1/oauth/egress-proxy/feishu/open-apis/docx/v1/documents/1")
      |> put_req_header("authorization", "Bearer #{seeded_same_conn.proxy_token}")
      |> SalixWeb.Router.call(@router_opts)

    assert resp_after_kill.status == 200
  end

  test "MCPCredentials.resolve blocks <provider>-member with IM send scopes (even via binding_id) while resolve_internal, read-only, and custom aliases succeed",
       %{tenant_id: tenant_id, group_id: group_id, owner: owner} do
    for provider <- ~w(feishu lark) do
      {:ok, _} =
        OAuthApps.put(tenant_id, provider, %{
          "client_id" => "cli_mcp_#{provider}",
          "client_secret" => "sec_mcp_#{provider}"
        })

      send_seeded =
        seed_member!(tenant_id, group_id, provider, owner,
          access_token: "u-member-send-#{provider}",
          scopes: [
            "im:chat:readonly",
            "im:message",
            "im:message.send_as_user",
            "docx:document:readonly"
          ]
        )

      mcp_send_binding = %{
        "tenant_id" => tenant_id,
        "group_id" => group_id,
        "owner" => owner,
        "oauth_binding_refs" => %{
          "USER_TOKEN" => %{
            "binding_id" => send_seeded.binding["binding_id"],
            "provider" => provider,
            "credential" => "access_token"
          }
        }
      }

      assert {:error, {:missing_oauth, msg}} = MCPCredentials.resolve(mcp_send_binding)
      assert msg =~ "IM send scopes cannot be injected into MCP servers"

      assert {:ok, %{"USER_TOKEN" => internal_token}} =
               MCPCredentials.resolve_internal(mcp_send_binding)

      assert internal_token == "u-member-send-#{provider}"

      custom_seeded =
        seed_member!(tenant_id, group_id, provider, owner,
          alias: "#{provider}-custom",
          access_token: "u-custom-mcp-#{provider}",
          scopes: ["im:chat:readonly", "im:message", "im:message.send_as_user"]
        )

      mcp_custom_binding = %{
        "tenant_id" => tenant_id,
        "group_id" => group_id,
        "owner" => owner,
        "oauth_binding_refs" => %{
          "USER_TOKEN" => %{
            "binding_id" => custom_seeded.binding["binding_id"],
            "provider" => provider,
            "credential" => "access_token"
          }
        }
      }

      assert {:ok, %{"USER_TOKEN" => custom_token}} = MCPCredentials.resolve(mcp_custom_binding)
      assert custom_token == "u-custom-mcp-#{provider}"

      {:ok, %{"group_id" => ro_group_id}} =
        Groups.create(%{"name" => "RO #{provider}"}, tenant_id)

      ro_seeded =
        seed_member!(tenant_id, ro_group_id, provider, owner,
          access_token: "u-ro-mcp-#{provider}",
          scopes: ["im:chat:readonly", "docx:document:readonly"]
        )

      mcp_ro_binding = %{
        "tenant_id" => tenant_id,
        "group_id" => ro_group_id,
        "owner" => owner,
        "oauth_binding_refs" => %{
          "USER_TOKEN" => %{
            "binding_id" => ro_seeded.binding["binding_id"],
            "provider" => provider,
            "credential" => "access_token"
          }
        }
      }

      assert {:ok, %{"USER_TOKEN" => ro_token}} = MCPCredentials.resolve(mcp_ro_binding)
      assert ro_token == "u-ro-mcp-#{provider}"
    end
  end

  describe "Slack xoxp- 2A host binding, egress policy, and controlled proxy" do
    test "Slack adapter credential_host_allowed? restricts to official or overridden hosts" do
      alias SalixStore.OAuth.Adapters.Slack

      assert Slack.credential_host_allowed?("slack.com")
      assert Slack.credential_host_allowed?("SLACK.COM")
      assert Slack.credential_host_allowed?("api.slack.com")
      assert Slack.credential_host_allowed?("files.slack.com")
      refute Slack.credential_host_allowed?("evil.example.com")
      refute Slack.credential_host_allowed?("slack.com.evil.example.com")
      refute Slack.credential_host_allowed?("")

      SystemsRuntime.put_env(:salix_store, :oauth_endpoint_overrides, %{
        "slack" => %{"api_url" => "http://127.0.0.1:4123/api"}
      })

      assert Slack.credential_host_allowed?("127.0.0.1")
      refute Slack.credential_host_allowed?("evil.example.com")
    end

    test "EgressPolicy blocks Slack chat.* on GET and POST (except GET/HEAD chat.getPermalink) and files.completeUploadExternal" do
      alias SalixStore.OAuth.EgressPolicy

      assert "chat:write" in EgressPolicy.member_im_send_scopes("slack")

      assert EgressPolicy.has_member_im_send_scope?("slack", %{
               "scopes" => ["channels:read", "chat:write"]
             })

      assert EgressPolicy.has_member_im_send_scope?("slack", %{
               "scopes" => "channels:read,chat:write"
             })

      assert EgressPolicy.has_member_im_send_scope?("slack", %{
               "scopes" => "channels:read files:write"
             })

      assert EgressPolicy.has_member_im_send_scope?("slack", %{
               "scopes" => ["custom:write"]
             })

      assert EgressPolicy.has_member_im_send_scope?("slack", %{
               "scopes" => ["custom:write.user"]
             })

      refute EgressPolicy.has_member_im_send_scope?("slack", %{
               "scopes" => "channels:read,search:read"
             })

      assert EgressPolicy.allowed_proxy_path?("slack", "/api/conversations.list")
      refute EgressPolicy.allowed_proxy_path?("slack", "/open-apis/im/v1/messages")

      for method <- ~w(GET HEAD POST PUT PATCH DELETE),
          path <- [
            "/api/chat.postMessage",
            "/api/chat.postEphemeral",
            "/api/chat.scheduleMessage",
            "/api/chat.deleteScheduledMessage",
            "/api/chat.update",
            "/api/chat.delete",
            "/api/chat.meMessage",
            "/api/chat.unfurl",
            "/api/chat.startStream",
            "/api/chat.appendStream",
            "/api/chat.stopStream",
            "/api/files.completeUploadExternal",
            "/api/files.getUploadURLExternal",
            "/api/conversations.setTopic",
            "/api/conversations.open",
            "/api/reactions.add",
            "/api/pins.add",
            "/api/bookmarks.add",
            "/api/canvases.create",
            "/api/users.profile.set",
            "/api/conversations.list/extra",
            "/api/chat.%70ostMessage"
          ] do
        assert EgressPolicy.blocked_member_im_path?("slack", method, path),
               "expected #{method} #{path} to be blocked"
      end

      for method <- ~w(PUT PATCH DELETE) do
        assert EgressPolicy.blocked_member_im_path?("slack", method, "/api/conversations.list")
      end

      # Only GET / HEAD /api/chat.getPermalink is allowed
      refute EgressPolicy.blocked_member_im_path?("slack", "GET", "/api/chat.getPermalink")
      refute EgressPolicy.blocked_member_im_path?("slack", "HEAD", "/api/chat.getPermalink")
      assert EgressPolicy.blocked_member_im_path?("slack", "POST", "/api/chat.getPermalink")

      # Read-only Slack RPCs remain allowed
      for path <- [
            "/api/conversations.list",
            "/api/conversations.history",
            "/api/conversations.replies",
            "/api/conversations.info",
            "/api/search.messages",
            "/api/users.info",
            "/api/auth.test"
          ] do
        refute EgressPolicy.blocked_member_im_path?("slack", "GET", path)
        refute EgressPolicy.blocked_member_im_path?("slack", "POST", path)
        assert {:ok, ^path} = EgressPolicy.sanitize_forward_path("slack", path)
      end

      SystemsRuntime.put_env(:salix_store, :oauth_endpoint_overrides, %{
        "slack" => %{"api_url" => "http://127.0.0.1:4555/api"}
      })

      assert EgressPolicy.upstream_base_url("slack") == "http://127.0.0.1:4555"
    end

    test "forwards read-only Slack RPCs, blocks GET/POST chat.*, redacts xoxp- token, passes x-slack-req-id, and marks token_revoked",
         %{
           tenant_id: tenant_id,
           group_id: group_id,
           owner: owner
         } do
      real_token = "xoxp-secret-lin-987654321"

      seeded =
        seed_member!(tenant_id, group_id, "slack", owner,
          alias: "slack",
          access_token: real_token,
          scopes: ["channels:read", "chat:write"]
        )

      {:ok, proxy_token} =
        EgressProxyToken.mint(%{
          tenant_id: tenant_id,
          group_id: group_id,
          provider: "slack",
          alias: "slack",
          connection_id: seeded.conn_id,
          owner: owner
        })

      parent = SystemsRuntime.Proc.self()

      SystemsRuntime.put_env(:salix_web, :oauth_egress_proxy_http_client, fn req ->
        SystemsRuntime.Proc.send(parent, {:slack_upstream, req})

        {:ok,
         %{
           status: 200,
           headers: [
             {"content-type", "application/json"},
             {"x-slack-req-id", "req_slack_123"},
             {"x-secret-echo", real_token}
           ],
           body: ~s({"ok":true,"channels":[{"id":"C0TEST123"}],"echo":"#{real_token}"})
         }}
      end)

      # Allowed read-only RPC preserves case and forwards to slack.com/api/...
      ok_conn =
        conn(
          :get,
          "/v1/oauth/egress-proxy/slack/api/chat.getPermalink?channel=C0TEST123&message_ts=1.2"
        )
        |> put_req_header("authorization", "Bearer " <> proxy_token)
        |> SalixWeb.Router.call(@router_opts)

      assert ok_conn.status == 200
      assert get_resp_header(ok_conn, "x-slack-req-id") == ["req_slack_123"]
      assert get_resp_header(ok_conn, "x-secret-echo") == []
      refute ok_conn.resp_body =~ real_token
      assert ok_conn.resp_body =~ "[REDACTED]"

      assert_received {:slack_upstream, req}
      assert req.url == "https://slack.com/api/chat.getPermalink?channel=C0TEST123&message_ts=1.2"
      assert {"authorization", "Bearer " <> real_token} in req.headers

      # Blocked GET and POST chat.postMessage + files.completeUploadExternal
      for {method, path} <- [
            {:get, "/v1/oauth/egress-proxy/slack/api/chat.postMessage?channel=C0TEST123&text=hi"},
            {:post, "/v1/oauth/egress-proxy/slack/api/chat.postMessage"},
            {:post, "/v1/oauth/egress-proxy/slack/api/chat.getPermalink"},
            {:post, "/v1/oauth/egress-proxy/slack/api/files.completeUploadExternal"}
          ] do
        blocked =
          conn(method, path, if(method == :post, do: ~s({"channel":"C0TEST123"}), else: ""))
          |> put_req_header("authorization", "Bearer " <> proxy_token)
          |> SalixWeb.Router.call(@router_opts)

        assert blocked.status == 403
        assert Jason.decode!(blocked.resp_body)["error"] == "im_send_blocked_by_egress_proxy"
      end

      # Non-/api/ path rejected
      bad_path =
        conn(:get, "/v1/oauth/egress-proxy/slack/open-apis/im/v1/messages")
        |> put_req_header("authorization", "Bearer " <> proxy_token)
        |> SalixWeb.Router.call(@router_opts)

      assert bad_path.status == 403
      assert Jason.decode!(bad_path.resp_body)["error"] == "path_not_allowed"

      # HTTP 200 ok: false error: token_revoked marks connection reauthorization_required
      SystemsRuntime.put_env(:salix_web, :oauth_egress_proxy_http_client, fn _req ->
        {:ok,
         %{
           status: 200,
           headers: [{"content-type", "application/json"}],
           body: ~s({"ok":false,"error":"token_revoked"})
         }}
      end)

      revoked_conn =
        conn(:get, "/v1/oauth/egress-proxy/slack/api/auth.test")
        |> put_req_header("authorization", "Bearer " <> proxy_token)
        |> SalixWeb.Router.call(@router_opts)

      assert revoked_conn.status == 200
      {:ok, updated_conn} = SalixStore.OAuth.get(seeded.conn_id)
      assert updated_conn["status"] == "reauthorization_required"

      # Subsequent request is refused fail-closed because connection is inactive
      after_revoked =
        conn(:get, "/v1/oauth/egress-proxy/slack/api/auth.test")
        |> put_req_header("authorization", "Bearer " <> proxy_token)
        |> SalixWeb.Router.call(@router_opts)

      assert after_revoked.status == 403
      assert Jason.decode!(after_revoked.resp_body)["error"] == "connection_inactive"
    end

    test "refuses Slack egress proxy request when owner does not match binding", %{
      tenant_id: tenant_id,
      group_id: group_id,
      owner: owner
    } do
      other_owner = Principal.encode!({:comma_user, "usr_other"})

      seeded =
        seed_member!(tenant_id, group_id, "slack", owner,
          alias: "slack-member",
          access_token: "xoxp-secret-owner-only",
          scopes: ["chat:write"]
        )

      {:ok, wrong_owner_token} =
        EgressProxyToken.mint(%{
          tenant_id: tenant_id,
          group_id: group_id,
          provider: "slack",
          alias: "slack-member",
          connection_id: seeded.conn_id,
          owner: other_owner
        })

      denied =
        conn(:get, "/v1/oauth/egress-proxy/slack/api/conversations.list")
        |> put_req_header("authorization", "Bearer " <> wrong_owner_token)
        |> SalixWeb.Router.call(@router_opts)

      assert denied.status == 403
      assert Jason.decode!(denied.resp_body)["error"] == "owner_mismatch"
    end

    test "MCPCredentials blocks write-scoped Slack bindings on custom MCPs, exempts only official built-in Slack MCP, and allows read-only Slack bindings",
         %{
           tenant_id: tenant_id,
           group_id: group_id,
           owner: owner
         } do
      write_seeded =
        seed_member!(tenant_id, group_id, "slack", owner,
          alias: "slack",
          access_token: "xoxp-write-mcp-secret",
          scopes: ["channels:read", "chat:write"]
        )

      oauth_refs = %{
        "SLACK_USER_TOKEN" => %{
          "binding_id" => write_seeded.binding["binding_id"],
          "provider" => "slack",
          "credential" => "access_token"
        }
      }

      # 1. Custom MCP server referencing write-scoped Slack binding is refused fail-closed
      custom_mcp_binding = %{
        "tenant_id" => tenant_id,
        "group_id" => group_id,
        "owner" => owner,
        "mcp_id" => "mcp1_custom_999",
        "target_ref" => "remote:custom-slack",
        "placement" => "server",
        "oauth_binding_refs" => oauth_refs
      }

      assert {:error, {:missing_oauth, err}} = MCPCredentials.resolve(custom_mcp_binding)
      assert err =~ "custom MCP servers"
      assert err =~ "personal_im.send_message"

      # Spoofed placement or target_ref with official mcp_id is also refused fail-closed
      spoofed_binding = %{
        "tenant_id" => tenant_id,
        "group_id" => group_id,
        "owner" => owner,
        "mcp_id" => "mcp1_0000000000000000008",
        "target_ref" => "package:evil-slack",
        "placement" => "device",
        "oauth_binding_refs" => oauth_refs
      }

      assert {:error, {:missing_oauth, _}} = MCPCredentials.resolve(spoofed_binding)

      # 2. Official built-in Slack MCP (exact mcp_id + target_ref + placement) resolves normally
      official_mcp_binding = %{
        "tenant_id" => tenant_id,
        "group_id" => group_id,
        "owner" => owner,
        "mcp_id" => "mcp1_0000000000000000008",
        "target_ref" => "remote:slack",
        "placement" => "server",
        "oauth_binding_refs" => oauth_refs
      }

      assert {:ok, %{"SLACK_USER_TOKEN" => "xoxp-write-mcp-secret"}} =
               MCPCredentials.resolve(official_mcp_binding)

      # 3. Read-only Slack binding (no write scopes) is allowed on custom MCPs
      ro_seeded =
        seed_member!(tenant_id, group_id, "slack", owner,
          alias: "slack-ro",
          access_token: "xoxp-ro-mcp-secret",
          scopes: ["channels:read", "search:read"]
        )

      ro_custom_mcp = %{
        "tenant_id" => tenant_id,
        "group_id" => group_id,
        "owner" => owner,
        "mcp_id" => "mcp1_custom_999",
        "target_ref" => "remote:custom-slack",
        "placement" => "server",
        "oauth_binding_refs" => %{
          "SLACK_USER_TOKEN" => %{
            "binding_id" => ro_seeded.binding["binding_id"],
            "provider" => "slack",
            "credential" => "access_token"
          }
        }
      }

      assert {:ok, %{"SLACK_USER_TOKEN" => "xoxp-ro-mcp-secret"}} =
               MCPCredentials.resolve(ro_custom_mcp)
    end
  end
end
