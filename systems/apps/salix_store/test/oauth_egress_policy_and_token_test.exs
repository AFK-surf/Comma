defmodule SalixStore.OAuthEgressPolicyAndTokenTest do
  use SystemsClock.Case, async: false

  alias SalixStore.OAuth.{EgressPolicy, EgressProxyToken}

  setup do
    prev_secret = SystemsRuntime.get_env(:salix_store, :compute_workload_credential_secret)
    prev_overrides = SystemsRuntime.get_env(:salix_store, :oauth_endpoint_overrides)

    SystemsRuntime.put_env(
      :salix_store,
      :compute_workload_credential_secret,
      String.duplicate("p", 40)
    )

    on_exit(fn ->
      if is_nil(prev_secret),
        do: SystemsRuntime.delete_env(:salix_store, :compute_workload_credential_secret),
        else:
          SystemsRuntime.put_env(:salix_store, :compute_workload_credential_secret, prev_secret)

      if is_nil(prev_overrides),
        do: SystemsRuntime.delete_env(:salix_store, :oauth_endpoint_overrides),
        else: SystemsRuntime.put_env(:salix_store, :oauth_endpoint_overrides, prev_overrides)
    end)

    :ok
  end

  describe "EgressPolicy scopes and upstream origins" do
    test "classifies IM send scopes symmetrically for feishu and lark" do
      for provider <- ~w(feishu lark) do
        assert EgressPolicy.member_im_send_scopes(provider) == [
                 "im:message",
                 "im:message.send_as_user"
               ]

        assert EgressPolicy.has_member_im_send_scope?(provider, %{
                 "scopes" => ["docx:document:readonly", "im:message"]
               })

        assert EgressPolicy.has_member_im_send_scope?(provider, %{
                 "scopes" => "im:chat:readonly im:message.send_as_user"
               })

        refute EgressPolicy.has_member_im_send_scope?(provider, %{
                 "scopes" => ["im:chat:readonly", "docx:document:readonly"]
               })

        refute EgressPolicy.has_member_im_send_scope?(provider, %{"scopes" => nil})
      end

      assert "chat:write" in EgressPolicy.member_im_send_scopes("slack")
      assert "files:write" in EgressPolicy.member_im_send_scopes("slack")
      assert "canvases:write" in EgressPolicy.member_im_send_scopes("slack")
      assert "post" in EgressPolicy.member_im_send_scopes("slack")
      assert "client" in EgressPolicy.member_im_send_scopes("slack")

      assert EgressPolicy.has_member_im_send_scope?("slack", %{"scopes" => ["chat:write"]})
      assert EgressPolicy.has_member_im_send_scope?("slack", %{"scopes" => ["post"]})
      assert EgressPolicy.has_member_im_send_scope?("slack", %{"scopes" => "identify,client"})

      assert EgressPolicy.has_member_im_send_scope?("slack", %{
               "scopes" => "channels:read,files:write"
             })

      assert EgressPolicy.has_member_im_send_scope?("slack", %{
               "scopes" => ["future_feature:write"]
             })

      assert EgressPolicy.has_member_im_send_scope?("slack", %{
               "scopes" => ["future:write.public"]
             })

      refute EgressPolicy.has_member_im_send_scope?("slack", %{
               "scopes" => ["channels:read", "channels:history"]
             })

      assert EgressPolicy.member_im_send_scopes("discord") == []

      refute EgressPolicy.has_member_im_send_scope?("discord", %{
               "scopes" => ["im:message"]
             })
    end

    test "upstream_base_url uses official hosts and honors api_url override normalized to origin" do
      SystemsRuntime.delete_env(:salix_store, :oauth_endpoint_overrides)
      assert EgressPolicy.upstream_base_url("feishu") == "https://open.feishu.cn"
      assert EgressPolicy.upstream_base_url("lark") == "https://open.larksuite.com"
      assert EgressPolicy.upstream_base_url("github") == nil

      SystemsRuntime.put_env(:salix_store, :oauth_endpoint_overrides, %{
        "feishu" => %{"api_url" => "http://127.0.0.1:4567/open-apis/authen/v1/user_info"},
        "lark" => %{"api_url" => "http://127.0.0.1:4568"}
      })

      assert EgressPolicy.upstream_base_url("feishu") == "http://127.0.0.1:4567"
      assert EgressPolicy.upstream_base_url("lark") == "http://127.0.0.1:4568"
    end
  end

  describe "EgressPolicy path normalization and IM blocking" do
    test "normalizes percent-encoding, case, repeated slashes, and dot segments" do
      assert {:ok, "/open-apis/im/v1/messages"} =
               EgressPolicy.decode_and_normalize_path("/OPEN-APIS//im/v1/%6Dessages/")

      assert {:ok, "/open-apis/im/v1/messages"} =
               EgressPolicy.decode_and_normalize_path("/open-apis/docx/..%2fim/v1/%256dessages")

      assert :invalid = EgressPolicy.decode_and_normalize_path("/open-apis/im/v1/%ZZ")
      assert :invalid = EgressPolicy.decode_and_normalize_path("/open-apis/im/v1/messages\0")
      assert :invalid = EgressPolicy.decode_and_normalize_path("/open-apis/im/v1/messages%00")
      assert :invalid = EgressPolicy.decode_and_normalize_path("/open-apis/im/v1/messages%0a")
      assert :invalid = EgressPolicy.decode_and_normalize_path("/open-apis/im/v1/%2525252525256d")
    end

    test "allowed_proxy_path? accepts only valid /open-apis/ paths" do
      for provider <- ~w(feishu lark) do
        assert EgressPolicy.allowed_proxy_path?(provider, "/open-apis/docx/v1/documents/DoxcnAbC")
        refute EgressPolicy.allowed_proxy_path?(provider, "/authen/v1/user_info")
        refute EgressPolicy.allowed_proxy_path?(provider, "/open-apis/../admin/secret")
        refute EgressPolicy.allowed_proxy_path?(provider, "/open-apis/docx/%ZZ")
        refute EgressPolicy.allowed_proxy_path?(provider, "/open-apis/docx/doc%00")
      end

      refute EgressPolicy.allowed_proxy_path?("github", "/open-apis/docx/v1/documents/1")
    end

    test "blocked_member_im_path? blocks non-GET/HEAD IM send paths and fails closed on invalid paths" do
      blocked_paths = [
        "/open-apis/im",
        "/open-apis/im/v1/chats",
        "/open-apis/im/v1/pins",
        "/open-apis/im/v1/messages",
        "/open-apis/im/v1/messages/om_123/reply",
        "/open-apis/im/v1/messages/om_123/forward",
        "/open-apis/im/v1/batch_messages",
        "/open-apis/im/v1/batch_messages/bm_123",
        "/open-apis/message",
        "/open-apis/message/v4/send",
        "/open-apis/message/v4/batch_send",
        "/open-apis/im/v1/threads",
        "/open-apis/im/v1/threads/omt_123/forward",
        "/open-apis/vc/v1/meetings/123/message",
        "/open-apis/docx/v1/documents;evil",
        "/open-apis/docx/v1/documents?evil=1",
        "/open-apis/docx/v1/documents#frag",
        "/open-apis/im/v1/%6Dessages",
        "/open-apis/im/v1/messages/..%2fmessages",
        "/open-apis/im/v1/%ZZ",
        "/open-apis/im/v1/messages%00"
      ]

      for provider <- ~w(feishu lark) do
        for path <- blocked_paths do
          assert EgressPolicy.blocked_member_im_path?(provider, "POST", path),
                 "expected POST #{path} to be blocked for #{provider}"

          assert EgressPolicy.blocked_member_im_path?(provider, "PUT", path)
          assert EgressPolicy.blocked_member_im_path?(provider, "DELETE", path)
        end

        refute EgressPolicy.blocked_member_im_path?(provider, "GET", "/open-apis/im/v1/messages")
        refute EgressPolicy.blocked_member_im_path?(provider, "HEAD", "/open-apis/im/v1/messages")

        refute EgressPolicy.blocked_member_im_path?(
                 provider,
                 "POST",
                 "/open-apis/docx/v1/documents"
               )

        refute EgressPolicy.blocked_member_im_path?(
                 provider,
                 "POST",
                 "/open-apis/search/v2/message"
               )

        refute EgressPolicy.blocked_member_im_path?(
                 provider,
                 "POST",
                 "/open-apis/bitable/v1/apps/app1/tables/tbl1/records"
               )

        refute EgressPolicy.blocked_member_im_path?(
                 provider,
                 "PUT",
                 "/open-apis/sheets/v2/spreadsheets/sht1/values"
               )
      end
    end

    test "sanitize_forward_path preserves case-sensitive resource ids and rejects traversal, delimiters, and non-ASCII" do
      assert {:ok, "/open-apis/docx/v1/documents/DoxcnAbC123"} =
               EgressPolicy.sanitize_forward_path(
                 "feishu",
                 "/open-apis/docx/v1/documents/DoxcnAbC123"
               )

      for bad <- [
            "/open-apis/docx/../im/v1/chats",
            "/open-apis/docx/%2e%2e/im/v1/chats",
            "/open-apis/docx/v1/doc;param",
            "/open-apis/docx/v1/doc?q=1",
            "/open-apis/docx/v1/doc#frag",
            "/open-apis/docx/v1/doc%3bparam",
            "/open-apis/docx/v1/doc%3Fq=1",
            "/open-apis/docx/v1/doc%23frag",
            "/open-apis/docx/v1/doc%2520",
            "/open-apis/docx/v1/文档"
          ] do
        assert {:error, :invalid_path} = EgressPolicy.sanitize_forward_path("feishu", bad)
        assert {:error, :invalid_path} = EgressPolicy.sanitize_forward_path("lark", bad)
      end
    end
  end

  describe "EgressProxyToken mint/verify" do
    test "round-trips valid feishu and lark member tokens and rejects tamper/expiry" do
      now = 1_800_000_000

      for provider <- ~w(feishu lark) do
        claims = %{
          tenant_id: "tnt_1",
          group_id: "grp_1",
          provider: provider,
          alias: "#{provider}-member",
          connection_id: "oac1_1",
          owner: "comma_user:usr_lin"
        }

        assert {:ok, token} = EgressProxyToken.mint(claims, now: now, jti: "jti-fixed-1")
        assert String.starts_with?(token, "cpx1.")

        assert {:ok, verified} = EgressProxyToken.verify(token, now: now + 899)
        assert verified["v"] == 1
        assert verified["jti"] == "jti-fixed-1"
        assert verified["tenant_id"] == "tnt_1"
        assert verified["group_id"] == "grp_1"
        assert verified["provider"] == provider
        assert verified["alias"] == "#{provider}-member"
        assert verified["connection_id"] == "oac1_1"
        assert verified["owner"] == "comma_user:usr_lin"
        assert verified["exp"] == now + 900

        # Expired at exp == now
        assert {:error, :expired} = EgressProxyToken.verify(token, now: now + 900)

        # Tampered MAC
        [prefix, payload_part, mac_part] = String.split(token, ".")
        bad_mac = if String.starts_with?(mac_part, "A"), do: "B", else: "A"
        tampered_mac = "#{prefix}.#{payload_part}.#{bad_mac}#{String.slice(mac_part, 1..-1//1)}"
        assert {:error, :invalid_token} = EgressProxyToken.verify(tampered_mac, now: now)

        # Tampered payload
        tampered_payload =
          "#{prefix}.#{Base.url_encode64(Jason.encode!(Map.put(verified, "owner", "other")), padding: false)}.#{mac_part}"

        assert {:error, :invalid_token} = EgressProxyToken.verify(tampered_payload, now: now)
      end
    end

    test "rejects invalid claims, invalid ttl, wrong alias, and missing secret" do
      base = %{
        tenant_id: "tnt_1",
        group_id: "grp_1",
        provider: "feishu",
        alias: "feishu-member",
        connection_id: "oac1_1",
        owner: "comma_user:usr_lin"
      }

      assert {:error, :unsupported_provider} =
               EgressProxyToken.mint(%{base | provider: "discord", alias: "discord-member"})

      assert {:ok, slack_token} =
               EgressProxyToken.mint(%{base | provider: "slack", alias: "slack-custom"})

      assert {:ok, %{"provider" => "slack", "alias" => "slack-custom"}} =
               EgressProxyToken.verify(slack_token)

      assert {:error, :invalid_alias} =
               EgressProxyToken.mint(%{base | alias: "feishu-custom"})

      assert {:error, :missing_claim} =
               EgressProxyToken.mint(%{base | alias: ""})

      assert {:error, :missing_claim} =
               EgressProxyToken.mint(%{base | owner: ""})

      assert {:error, :invalid_ttl} = EgressProxyToken.mint(base, ttl_seconds: 10)
      assert {:error, :invalid_ttl} = EgressProxyToken.mint(base, ttl_seconds: 7_200)

      SystemsRuntime.delete_env(:salix_store, :compute_workload_credential_secret)
      assert {:error, :credential_sealer_unavailable} = EgressProxyToken.mint(base)
    end
  end
end
