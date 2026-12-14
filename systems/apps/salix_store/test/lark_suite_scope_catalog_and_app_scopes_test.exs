defmodule SalixStore.OAuth.LarkSuiteScopeCatalogAndAppScopesTest do
  use SystemsClock.Case, async: false

  alias SalixStore.OAuth.Adapters.{Feishu, Lark}
  alias SalixStore.OAuth.LarkSuite.{AppScopes, ScopeCatalog}

  setup do
    AppScopes.create_cache()
    AppScopes.reset_cache()
    prev_fn = SystemsRuntime.get_env(:salix_store, :lark_app_scopes_fn)
    prev_overrides = SystemsRuntime.get_env(:salix_store, :oauth_endpoint_overrides)

    on_exit(fn ->
      AppScopes.reset_cache()

      if prev_fn,
        do: SystemsRuntime.put_env(:salix_store, :lark_app_scopes_fn, prev_fn),
        else: SystemsRuntime.delete_env(:salix_store, :lark_app_scopes_fn)

      if prev_overrides,
        do: SystemsRuntime.put_env(:salix_store, :oauth_endpoint_overrides, prev_overrides),
        else: SystemsRuntime.delete_env(:salix_store, :oauth_endpoint_overrides)
    end)

    :ok
  end

  describe "ScopeCatalog allowlist gate and derived views" do
    test "frozen baseline excludes im:message while desired default and member sets include it" do
      baseline = ScopeCatalog.baseline_user_scopes()
      assert length(baseline) == 138
      refute "im:message" in baseline
      assert "im:message.send_as_user" in baseline
      assert "offline_access" in baseline

      assert "im:message" in ScopeCatalog.desired_default_user_scopes()
      refute "im:message" in ScopeCatalog.member_baseline_scopes()
      assert "im:message" in ScopeCatalog.desired_member_scopes()

      assert Feishu.default_scopes() == baseline
      assert Lark.default_scopes() == baseline
    end

    test "normalizes retired replacement and rejects app-only, retired without replacement, and unknown scopes" do
      assert {:ok, ["im:message:readonly", "im:message"]} =
               ScopeCatalog.normalize_user_scopes([
                 "im:message.history:readonly",
                 "im:message"
               ])

      for app_only <- ~w(
            im:message:send
            im:message:send_as_bot
            im:message.group_msg
            im:chat:create
            application:application:self_manage
            cardkit:card:write
            tenant:tenant:readonly
          ) do
        assert ScopeCatalog.tenant_only?(app_only)
        refute ScopeCatalog.user_grantable?(app_only)

        assert {:error, {:invalid_user_scopes, details}} =
                 ScopeCatalog.normalize_user_scopes([app_only])

        assert app_only in details.app_only
      end

      assert {:error, {:invalid_user_scopes, details}} =
               ScopeCatalog.normalize_user_scopes(["im:message:send"])

      assert "im_speak" in details.suggestions

      assert {:error, {:invalid_user_scopes, retired_details}} =
               ScopeCatalog.normalize_user_scopes([
                 "im:chat.member:readonly",
                 "im:resource:upload"
               ])

      assert Enum.sort(retired_details.retired) == [
               "im:chat.member:readonly",
               "im:resource:upload"
             ]

      assert {:error, {:invalid_user_scopes, unknown_details}} =
               ScopeCatalog.normalize_user_scopes(["not:a:real:scope"])

      assert unknown_details.unknown == ["not:a:real:scope"]
    end

    test "adapters reject app-only and unknown scopes symmetrically on Feishu and Lark" do
      app = %{"client_id" => "cid", "client_secret" => "csec"}

      for adapter <- [Feishu, Lark],
          bad_scope <- ["im:message:send", "im:message:send_as_bot", "bogus:scope:read"] do
        assert {:error, message} =
                 adapter.authorization_url(app, %{
                   "redirect_uri" => "https://example.com/cb",
                   "state" => "st",
                   "code_challenge" => "ch",
                   "scopes" => [bad_scope]
                 })

        assert message =~ bad_scope
      end
    end

    test "credential_host_allowed? restricts Feishu and Lark to official or overridden API hosts" do
      assert Feishu.credential_host_allowed?("open.feishu.cn")
      assert Feishu.credential_host_allowed?("OPEN.FEISHU.CN")
      refute Feishu.credential_host_allowed?("open.larksuite.com")
      refute Feishu.credential_host_allowed?("evil.example.com")

      assert Lark.credential_host_allowed?("open.larksuite.com")
      refute Lark.credential_host_allowed?("open.feishu.cn")
      refute Lark.credential_host_allowed?("evil.example.com")

      SystemsRuntime.put_env(:salix_store, :oauth_endpoint_overrides, %{
        "feishu" => %{"api_url" => "http://127.0.0.1:4001/open-apis/authen/v1/user_info"},
        "lark" => %{"api_host" => "lark.local.test"}
      })

      assert Feishu.credential_host_allowed?("127.0.0.1")
      assert Lark.credential_host_allowed?("lark.local.test")
      refute Feishu.credential_host_allowed?("evil.example.com")
      refute Lark.credential_host_allowed?("evil.example.com")
    end
  end

  describe "AppScopes live negotiation and zero-20027 fallback" do
    for provider <- ~w(feishu lark) do
      @provider provider

      test "#{provider}: legacy app without user im:message negotiates to baseline without im:message" do
        provider = @provider
        app = %{"client_id" => "cli_legacy_#{provider}", "client_secret" => "sec"}
        legacy_scopes = ScopeCatalog.baseline_user_scopes() -- ["offline_access"]

        SystemsRuntime.put_env(:salix_store, :lark_app_scopes_fn, fn ^provider, _app ->
          {:ok, legacy_scopes}
        end)

        assert {:ok, result} =
                 AppScopes.negotiate_user_scopes(
                   provider,
                   app,
                   ScopeCatalog.desired_default_user_scopes()
                 )

        assert result.source == :live
        assert result.effective == ScopeCatalog.baseline_user_scopes()
        refute "im:message" in result.effective
        assert result.missing == ["im:message"]
      end

      test "#{provider}: upgraded app with user im:message includes im:message automatically" do
        provider = @provider
        app = %{"client_id" => "cli_upgraded_#{provider}", "client_secret" => "sec"}
        upgraded_scopes = ScopeCatalog.desired_default_user_scopes() -- ["offline_access"]

        SystemsRuntime.put_env(:salix_store, :lark_app_scopes_fn, fn ^provider, _app ->
          {:ok, upgraded_scopes}
        end)

        assert {:ok, result} =
                 AppScopes.negotiate_user_scopes(
                   provider,
                   app,
                   ScopeCatalog.desired_default_user_scopes()
                 )

        assert result.source == :live
        assert "im:message" in result.effective
        assert result.missing == []
      end

      test "#{provider}: unreachable or empty user-scope response falls back safely to frozen baseline" do
        provider = @provider
        app = %{"client_id" => "cli_offline_#{provider}", "client_secret" => "sec"}

        SystemsRuntime.put_env(:salix_store, :lark_app_scopes_fn, fn ^provider, _app ->
          {:error, :timeout}
        end)

        assert {:ok, result} =
                 AppScopes.negotiate_user_scopes(
                   provider,
                   app,
                   ScopeCatalog.desired_default_user_scopes()
                 )

        assert result.source == :fallback_baseline
        assert result.effective == ScopeCatalog.baseline_user_scopes()
        refute "im:message" in result.effective

        # Empty user-scope list (e.g. only tenant scopes returned) also falls back safely.
        SystemsRuntime.put_env(:salix_store, :lark_app_scopes_fn, fn ^provider, _app ->
          {:ok, []}
        end)

        assert {:ok, empty_result} =
                 AppScopes.negotiate_user_scopes(
                   provider,
                   app,
                   ScopeCatalog.desired_default_user_scopes()
                 )

        assert empty_result.source == :fallback_baseline
        refute "im:message" in empty_result.effective
      end

      test "#{provider}: ETS cache hits until invalidated" do
        provider = @provider
        app = %{"client_id" => "cli_cached_#{provider}", "client_secret" => "sec"}
        {:ok, counter} = Agent.start_link(fn -> 0 end)

        SystemsRuntime.put_env(:salix_store, :lark_app_scopes_fn, fn ^provider, _app ->
          count = Agent.get_and_update(counter, fn n -> {n + 1, n + 1} end)

          scopes =
            if count == 1,
              do: ["im:message:readonly"],
              else: ["im:message:readonly", "im:message"]

          {:ok, scopes}
        end)

        assert {:ok, first} = AppScopes.fetch_user_scopes(provider, app)
        assert MapSet.equal?(first, MapSet.new(["im:message:readonly"]))

        assert {:ok, second} = AppScopes.fetch_user_scopes(provider, app)
        assert MapSet.equal?(second, MapSet.new(["im:message:readonly"]))
        assert Agent.get(counter, & &1) == 1

        AppScopes.invalidate(provider, app["client_id"])
        assert {:ok, third} = AppScopes.fetch_user_scopes(provider, app)
        assert MapSet.member?(third, "im:message")
        assert Agent.get(counter, & &1) == 2

        # Rotating client_secret immediately misses the old cache entry.
        rotated = Map.put(app, "client_secret", "sec_rotated")
        assert {:ok, _fourth} = AppScopes.fetch_user_scopes(provider, rotated)
        assert Agent.get(counter, & &1) == 3
      end

      test "#{provider}: real HTTP fetch filters user+granted scopes and negative-caches failures" do
        provider = @provider
        {:ok, state} = Agent.start_link(fn -> %{mode: :ok, hits: 0} end)

        plug = fn conn, _opts ->
          mode =
            Agent.get_and_update(state, fn s ->
              {s.mode, %{s | hits: s.hits + 1}}
            end)

          case {conn.request_path, mode} do
            {"/open-apis/auth/v3/tenant_access_token/internal", :ok} ->
              conn
              |> Plug.Conn.put_resp_content_type("application/json")
              |> Plug.Conn.send_resp(
                200,
                Jason.encode!(%{"code" => 0, "tenant_access_token" => "t-live-token"})
              )

            {"/open-apis/application/v6/scopes", :ok} ->
              conn
              |> Plug.Conn.put_resp_content_type("application/json")
              |> Plug.Conn.send_resp(
                200,
                Jason.encode!(%{
                  "code" => 0,
                  "data" => %{
                    "scopes" => [
                      %{
                        "scope_name" => "im:message",
                        "scope_type" => "user",
                        "grant_status" => 1
                      },
                      %{
                        "scope_name" => "im:message.send_as_user",
                        "scope_type" => "user",
                        "grant_status" => 1
                      },
                      %{
                        "scope_name" => "docx:document:readonly",
                        "scope_type" => "user",
                        "grant_status" => 2
                      },
                      %{
                        "scope_name" => "im:message:send_as_bot",
                        "scope_type" => "tenant",
                        "grant_status" => 1
                      }
                    ]
                  }
                })
              )

            _ ->
              conn
              |> Plug.Conn.put_resp_content_type("application/json")
              |> Plug.Conn.send_resp(500, Jason.encode!(%{"code" => 99_999}))
          end
        end

        server =
          start_supervised!(
            {Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0},
            id: :"app_scopes_http_#{provider}"
          )

        {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
        SystemsRuntime.delete_env(:salix_store, :lark_app_scopes_fn)

        SystemsRuntime.put_env(:salix_store, :oauth_endpoint_overrides, %{
          provider => %{
            "tenant_token_url" =>
              "http://127.0.0.1:#{port}/open-apis/auth/v3/tenant_access_token/internal",
            "app_scopes_url" => "http://127.0.0.1:#{port}/open-apis/application/v6/scopes"
          }
        })

        app = %{"client_id" => "cli_http_#{provider}", "client_secret" => "sec_http"}
        assert {:ok, scopes} = AppScopes.fetch_user_scopes(provider, app)
        assert MapSet.equal?(scopes, MapSet.new(["im:message", "im:message.send_as_user"]))
        assert Agent.get(state, & &1.hits) == 2

        # Negative cache: invalidate, switch server to fail, call twice -> only 1 HTTP hit.
        AppScopes.invalidate(provider, app["client_id"])
        Agent.update(state, fn _ -> %{mode: :fail, hits: 0} end)

        assert {:error, _} = AppScopes.fetch_user_scopes(provider, app)
        assert {:error, _} = AppScopes.fetch_user_scopes(provider, app)
        assert Agent.get(state, & &1.hits) == 1
      end
    end
  end
end
