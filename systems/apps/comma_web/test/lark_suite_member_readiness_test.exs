defmodule CommaWeb.LarkSuiteMemberReadinessTest do
  use SystemsClock.Case, async: false

  alias CommaWeb.PluginConnections
  alias Salix.Control.{OAuthApps, OAuthBindings}
  alias SalixStore.Ids
  alias SalixStore.OAuth.LarkSuite.{AppScopes, ScopeCatalog}
  alias SalixWeb.OAuthFlow

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Comma.Repo)
    Ecto.Adapters.SQL.Sandbox.mode(Comma.Repo, {:shared, self()})
    SalixAgent.TestSupport.stop_all_agents()
    prev_backend = SystemsRuntime.get_env(:salix_store, :s3_backend)
    prev_scopes_fn = SystemsRuntime.get_env(:salix_store, :lark_app_scopes_fn)

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    start_supervised!(SalixStore.S3.Fake)
    :ok = SalixStore.S3.Fake.reset()
    AppScopes.create_cache()
    AppScopes.reset_cache()

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      AppScopes.reset_cache()

      if is_nil(prev_backend),
        do: SystemsRuntime.delete_env(:salix_store, :s3_backend),
        else: SystemsRuntime.put_env(:salix_store, :s3_backend, prev_backend)

      if is_nil(prev_scopes_fn),
        do: SystemsRuntime.delete_env(:salix_store, :lark_app_scopes_fn),
        else: SystemsRuntime.put_env(:salix_store, :lark_app_scopes_fn, prev_scopes_fn)
    end)

    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    user_id = "usr_lin_member"
    workspace_id = "ws_lin_member"

    SalixAgent.TestSupport.create_control_group!(group_id)

    for provider <- ~w(feishu lark) do
      {:ok, _} =
        OAuthApps.put(tenant_id, provider, %{
          "client_id" => "cli_member_#{provider}",
          "client_secret" => "sec_member_#{provider}"
        })
    end

    workspace = %{
      "id" => workspace_id,
      "name" => "Lin Workspace",
      "owner_user_id" => user_id,
      "salix_tenant_id" => tenant_id,
      "default_group_id" => group_id
    }

    %{workspace: workspace, user_id: user_id, tenant_id: tenant_id, group_id: group_id}
  end

  defp seed_member_connection!(ctx, provider, scopes, extra \\ %{}) do
    conn_id = "conn-member-#{provider}-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    owner = SalixAgent.Principal.encode!({:comma_user, ctx.user_id})

    :ok =
      SalixStore.OAuth.put(
        conn_id,
        Map.merge(
          %{
            "connection_id" => conn_id,
            "tenant" => ctx.tenant_id,
            "provider" => provider,
            "owner" => owner,
            "comma_member" => %{"workspace_id" => ctx.workspace["id"], "user_id" => ctx.user_id},
            "app_source" => %{"kind" => "tenant_oauth_app"},
            "access_token" => "tok-member-#{provider}",
            "provider_account_id" => "ou_lin_#{provider}",
            "provider_account_name" => "Lin",
            "verification_method" => "browser_oauth",
            "scopes" => scopes,
            "status" => "active",
            "metadata" => %{
              "metadata" => %{
                "open_id" => "ou_lin_#{provider}",
                "tenant_key" => "tk_org_#{provider}",
                "name" => "Lin"
              }
            }
          },
          extra
        )
      )

    {:ok, _binding, _prev} =
      OAuthBindings.put(ctx.tenant_id, ctx.group_id, provider, "#{provider}-member", conn_id)
  end

  for provider <- ~w(feishu lark) do
    @provider provider

    test "#{provider}: member_sign_in_state is local-only and keeps baseline grants ready without external HTTP",
         ctx do
      provider = @provider
      baseline = ScopeCatalog.member_baseline_scopes()
      seed_member_connection!(ctx, provider, baseline)

      # Even if a live probe would raise, member_sign_in_state must never call it.
      SystemsRuntime.put_env(:salix_store, :lark_app_scopes_fn, fn _provider, _app ->
        raise "member_sign_in_state must not make external HTTP calls"
      end)

      assert PluginConnections.member_sign_in_state(ctx.workspace, ctx.user_id, provider) ==
               "ready"

      # Personal source projection exposes owner account identity locally with zero outbound HTTP.
      [source] = PluginConnections.member_sign_in_source(ctx.workspace, ctx.user_id, provider)
      assert source["state"] == "ready"

      assert source["account"] == %{
               "name" => "Lin",
               "openId" => "ou_lin_#{provider}",
               "verificationMethod" => "browser_oauth",
               "workspaceName" => "Lin Workspace"
             }

      # Empty string on connection falls back cleanly to non-blank binding fields.
      seed_member_connection!(ctx, provider, baseline, %{
        "provider_account_name" => "",
        "provider_account_id" => ""
      })

      [fallback_source] =
        PluginConnections.member_sign_in_source(ctx.workspace, ctx.user_id, provider)

      assert fallback_source["account"]["workspaceName"] == "Lin Workspace"
      assert fallback_source["account"]["verificationMethod"] == "browser_oauth"

      assert [] ==
               PluginConnections.member_sign_in_source(
                 ctx.workspace,
                 "usr_someone_else",
                 provider
               )
    end

    test "#{provider}: browser OAuth member fallback negotiates im:message on upgraded apps and caps to baseline on legacy apps",
         ctx do
      provider = @provider
      owner = SalixAgent.Principal.encode!({:comma_user, ctx.user_id})

      # Upgraded app: includes im:message.
      SystemsRuntime.put_env(:salix_store, :lark_app_scopes_fn, fn ^provider, _app ->
        {:ok, ScopeCatalog.desired_member_scopes()}
      end)

      assert {:ok, %{"authorization_url" => upgraded_url}} =
               OAuthFlow.start_authorization(
                 ctx.tenant_id,
                 ctx.group_id,
                 provider,
                 %{
                   "alias" => "#{provider}-member",
                   "scopes" => SalixIM.Provider.Lark.Registration.desired_member_scopes(provider)
                 },
                 app_source: %{"kind" => "tenant_oauth_app"},
                 comma_member: %{"user_id" => ctx.user_id, "workspace_id" => ctx.workspace["id"]},
                 owner: owner,
                 authorized_by: owner,
                 baseline: ScopeCatalog.member_baseline_scopes(),
                 fallback_mode: :baseline_cap
               )

      upgraded_scopes =
        URI.decode_query(URI.parse(upgraded_url).query)["scope"] |> String.split(" ")

      assert "im:message" in upgraded_scopes

      # Legacy app / unreachable probe: safely caps to frozen member_baseline_scopes (zero 20027).
      AppScopes.reset_cache()

      SystemsRuntime.put_env(:salix_store, :lark_app_scopes_fn, fn ^provider, _app ->
        {:error, :unreachable}
      end)

      assert {:ok, %{"authorization_url" => legacy_url}} =
               OAuthFlow.start_authorization(
                 ctx.tenant_id,
                 ctx.group_id,
                 provider,
                 %{
                   "alias" => "#{provider}-member",
                   "scopes" => SalixIM.Provider.Lark.Registration.desired_member_scopes(provider)
                 },
                 app_source: %{"kind" => "tenant_oauth_app"},
                 comma_member: %{"user_id" => ctx.user_id, "workspace_id" => ctx.workspace["id"]},
                 owner: owner,
                 authorized_by: owner,
                 baseline: ScopeCatalog.member_baseline_scopes(),
                 fallback_mode: :baseline_cap
               )

      legacy_scopes = URI.decode_query(URI.parse(legacy_url).query)["scope"] |> String.split(" ")
      refute "im:message" in legacy_scopes
      assert "docx:document:readonly" in legacy_scopes
    end
  end

  test "app-unavailable baseline scopes stay ready across auth-code, device flow (cold ETS), and incremental auth without outbound HTTP",
       ctx do
    owner = SalixAgent.Principal.encode!({:comma_user, ctx.user_id})
    omitted_scope = "calendar:calendar:readonly"
    app_enabled = ScopeCatalog.member_baseline_scopes() -- [omitted_scope]

    for provider <- ~w(feishu lark) do
      AppScopes.reset_cache()

      # 1. Auth-code negotiation records ONLY baseline gaps (never non-baseline desired scopes like im:message).
      SystemsRuntime.put_env(:salix_store, :lark_app_scopes_fn, fn ^provider, _app ->
        {:ok, MapSet.new(app_enabled)}
      end)

      assert {:ok, %{"state" => auth_state_id}} =
               OAuthFlow.start_authorization(
                 ctx.tenant_id,
                 ctx.group_id,
                 provider,
                 %{
                   "alias" => "#{provider}-member",
                   "scopes" => SalixIM.Provider.Lark.Registration.desired_member_scopes(provider)
                 },
                 app_source: %{"kind" => "tenant_oauth_app"},
                 comma_member: %{"user_id" => ctx.user_id, "workspace_id" => ctx.workspace["id"]},
                 owner: owner,
                 authorized_by: owner,
                 baseline: ScopeCatalog.member_baseline_scopes(),
                 fallback_mode: :baseline_cap
               )

      assert {:ok, state_rec} = SalixStore.OAuth.AuthState.get(auth_state_id)
      assert state_rec["app_unavailable_scopes"] == [omitted_scope]
      assert state_rec["app_client_id"] == "cli_member_#{provider}"

      # 2. Readiness stays strictly local (zero HTTP, zero ETS dependency): cold ETS + raising probe still returns "ready".
      AppScopes.reset_cache()

      SystemsRuntime.put_env(:salix_store, :lark_app_scopes_fn, fn _provider, _app ->
        raise "member readiness check must never probe app scopes over HTTP"
      end)

      seed_member_connection!(ctx, provider, app_enabled, %{
        "app_unavailable_scopes" => state_rec["app_unavailable_scopes"],
        "app_client_id" => state_rec["app_client_id"]
      })

      assert PluginConnections.member_sign_in_state(ctx.workspace, ctx.user_id, provider) ==
               "ready"

      # 3. A connection that fell back without live app-scope confirmation (empty app_unavailable_scopes)
      #    still prompts reauthorization when a baseline scope is missing.
      seed_member_connection!(ctx, provider, app_enabled)

      assert PluginConnections.member_sign_in_state(ctx.workspace, ctx.user_id, provider) ==
               "needs_reauthorization"
    end
  end
end
