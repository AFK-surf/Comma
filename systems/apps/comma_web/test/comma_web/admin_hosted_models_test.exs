defmodule CommaWeb.AdminHostedModelsTest do
  @moduledoc """
  Comma Admin hosted model policies end to end: the HTTP routes, the audited
  receipted command, `BillingCore.HostedModels`, the platform keys and the
  price catalog, and the CFT port for an Organization override.
  """
  use SystemsClock.Case, async: false
  import Ecto.Query
  import Plug.Conn
  import Plug.Test

  alias BridgeForTeams.Orgs
  alias Comma.Admin.AuditEvent
  alias SalixAgent.{AccountPool, SubscriptionStore}

  @opts CommaWeb.Router.init([])
  @ops_token "test-token"
  @admin_origin "http://127.0.0.1:4175"
  # Inside the seeded DeepSeek Flash price window.
  @now ~U[2026-12-16 10:00:00Z]
  @path "/v1/comma/admin/billing/hosted-models"
  @key "package:comma_personal"

  setup do
    SystemsClock.manual(epoch: @now)
    comma_owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)
    bft_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BridgeForTeams.Repo, shared: true)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    platform = AccountPool.platform_tenant()
    clear_platform_keys(platform)

    keys = [{:comma_core, :cft_bridge_mod}, {:comma_web, :api_token}]
    previous = Enum.map(keys, fn {app, key} -> {app, key, SystemsRuntime.get_env(app, key)} end)

    on_exit(fn ->
      clear_platform_keys(platform)
      Ecto.Adapters.SQL.Sandbox.stop_owner(bft_owner)
      Ecto.Adapters.SQL.Sandbox.mode(BridgeForTeams.Repo, :auto)
      Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner)
      CommaWeb.TestRepoSandbox.stop_owner(comma_owner)

      for {app, key, value} <- previous do
        if is_nil(value),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, value)
      end

      SystemsClock.reset()
    end)

    SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, Comma.Ports.CftBridge.Erpc)
    SystemsRuntime.put_env(:comma_web, :api_token, @ops_token)

    {:ok, _} =
      AccountPool.create(platform, %{
        "credential_kind" => "provider_api_key",
        "source" => "deepseek",
        "api_key" => "sk-platform-deepseek-0123456789"
      })

    %{
      admin: session!("operator-#{n()}@comma.surf"),
      member: session!("member-#{n()}@example.com"),
      platform: platform
    }
  end

  test "plan policies: reads, refused saves name what to fix, CAS, receipt, audit",
       %{admin: admin, member: member, platform: platform} do
    overview = get!(admin, @path)

    assert Enum.map(overview["policies"], & &1["key"]) ==
             ~w(package:comma_personal class:team_workspace class:personal_free class:cft)

    assert overview["preset"]["default_model"] == "deepseek-flash"

    assert %{"platform_served" => true} =
             Enum.find(overview["catalog"], &(&1["id"] == "deepseek-flash"))

    # The deployment bearer reads, but does not write.
    assert ops(:get, @path, nil, 200)["policies"]
    personal = Enum.find(overview["policies"], &(&1["key"] == @key))
    revision = personal["revision"]
    preset = overview["preset"]

    body = fn policy, key ->
      %{
        "key" => @key,
        "policy" => policy,
        "expected_revision" => revision,
        "reason" => "Plan launch",
        "idempotency_key" => key,
        "confirmation" => "update-hosted-models:#{@key}"
      }
    end

    assert %{"error" => "forbidden"} = put!(member, @path, body.(preset, "hm-member-1"), 403)
    assert %{"error" => "forbidden"} = ops(:put, @path, body.(preset, "hm-ops-1"), 403)

    # A preview lists the preset's ids, only deepseek-flash served and priced.
    preview = post!(admin, @path <> "/preview", %{"policy" => preset}, 200)
    assert preview["served"] == ["deepseek-flash"]
    assert preview["errors"] == []

    assert %{
             "routes" => [
               %{"provider" => "deepseek", "sku" => "deepseek-flash", "missing_components" => []}
             ]
           } =
             Enum.find(preview["models"], &(&1["id"] == "deepseek-flash"))

    # Unknown ids, a default no platform key serves, and an unpriced route are refused.
    assert %{"error" => "unknown_hosted_models", "details" => %{"models" => ["no-such-model"]}} =
             put!(
               admin,
               @path,
               body.(%{preset | "models" => ["no-such-model" | preset["models"]]}, "hm-bad-1"),
               422
             )

    assert %{
             "error" => "default_model_not_served",
             "details" => %{"served" => ["deepseek-flash"]}
           } =
             put!(
               admin,
               @path,
               body.(%{preset | "default_model" => "deepseek-v4.1-flash"}, "hm-bad-2"),
               422
             )

    assert %{"error" => "invalid_hosted_model_policy"} =
             put!(admin, @path, body.(%{preset | "models" => []}, "hm-bad-3"), 422)

    {:ok, openrouter} =
      AccountPool.create(platform, %{
        "credential_kind" => "provider_api_key",
        "source" => "openrouter",
        "api_key" => "sk-or-platform-0123456789"
      })

    assert %{"error" => "hosted_model_pricing_missing", "details" => %{"routes" => routes}} =
             put!(admin, @path, body.(preset, "hm-bad-4"), 422)

    assert Enum.any?(
             routes,
             &match?(%{"provider" => "openrouter", "model" => "deepseek-flash"}, &1)
           )

    SubscriptionStore.query("DELETE FROM subscription_accounts WHERE id=$1", [openrouter["id"]])

    # A valid save writes the row and names the command.
    saved = put!(admin, @path, body.(preset, "hm-save-1"), 200)
    assert saved["policy"] == preset
    assert saved["revision"] > revision
    assert is_binary(saved["updated_by_command_id"])

    # The same key answers its first result again; a stale revision is a conflict.
    assert put!(admin, @path, body.(preset, "hm-save-1"), 200) == saved

    assert %{"error" => "revision_conflict"} =
             put!(admin, @path, body.(%{"mode" => "unrestricted"}, "hm-stale-1"), 409)

    assert {:ok, %{revision: current}} = BillingCore.HostedModels.get(@key)
    assert current == saved["revision"]

    event =
      Comma.Repo.one!(from(e in AuditEvent, where: e.idempotency_key == "hm-save-1"))

    assert {event.action, event.target_type, event.target_id, event.outcome} ==
             {"update_model_selection_policy", "billing_policy", @key, "succeeded"}

    assert event.id == saved["updated_by_command_id"]

    refused =
      Comma.Repo.all(
        from(e in AuditEvent,
          where: e.outcome == "rejected" and e.action == "update_model_selection_policy"
        )
      )

    assert Enum.any?(refused, &(&1.error_code == "hosted_model_pricing_missing"))
  end

  test "a route without a cache_read price is refused, naming what it lacks",
       %{admin: admin, platform: platform} do
    # A second platform key serves deepseek-flash through OpenRouter, whose
    # billing key has input and output prices but no cache_read price.
    {:ok, _} =
      AccountPool.create(platform, %{
        "credential_kind" => "provider_api_key",
        "source" => "openrouter",
        "api_key" => "sk-or-platform-0123456789"
      })

    {:ok, [_ | _] = routes} = AccountPool.platform_routes("deepseek-flash")
    openrouter_route = Enum.find(routes, &(&1["source"] == "openrouter"))

    # Bare input and output; cache_read only by context tier, which this
    # untiered route never looks up.
    for component <- ~w(input output cache_read:short_context cache_read:long_context) do
      price!(openrouter_route["provider"], openrouter_route["sku"], component)
    end

    preset = BillingCore.HostedModels.default_dsf_4_1_policy()
    preview = post!(admin, @path <> "/preview", %{"policy" => preset}, 200)

    assert [%{"code" => "hosted_model_pricing_missing", "routes" => missing}] = preview["errors"]

    assert %{"model" => "deepseek-flash", "missing_components" => ["cache_read"]} =
             Enum.find(missing, &(&1["sku"] == openrouter_route["sku"]))

    # The direct route has every component it needs.
    refute Enum.any?(missing, &(&1["provider"] == "deepseek"))

    {:ok, %{revision: revision}} = BillingCore.HostedModels.get(@key)

    assert %{"error" => "hosted_model_pricing_missing"} =
             put!(
               admin,
               @path,
               %{
                 "key" => @key,
                 "policy" => preset,
                 "expected_revision" => revision,
                 "reason" => "Plan launch",
                 "idempotency_key" => "hm-cache-1",
                 "confirmation" => "update-hosted-models:#{@key}"
               },
               422
             )
  end

  test "a route priced by context tier needs both tiers; a bare price does not stand in",
       %{admin: admin, platform: platform} do
    # Before the seeded GPT-6.1 Sol prices take effect.
    SystemsClock.reset()
    SystemsClock.manual(epoch: ~U[2026-09-25 10:00:00Z])

    {:ok, _} =
      AccountPool.create(platform, %{
        "credential_kind" => "provider_api_key",
        "source" => "openai",
        "api_key" => "sk-platform-openai-0123456789"
      })

    {:ok, [route | _]} = AccountPool.platform_routes("gpt-6.1-sol")
    assert {route["provider"], route["sku"]} == {"openai", "gpt-6.1-sol"}
    assert BillingCore.Pricing.context_tiered?("openai", "gpt-6.1-sol")

    policy = %{
      "mode" => "allowlist",
      "models" => ["gpt-6.1-sol"],
      "default_model" => "gpt-6.1-sol"
    }

    components = ~w(input output cache_read cache_write)

    for component <- components,
        name <- [component, component <> ":short_context"],
        do: price!("openai", "gpt-6.1-sol", name, ~U[2026-09-28 00:00:00Z])

    # Bare and short prices, no long ones: an overlong prompt would go unpriced.
    assert [%{"code" => "hosted_model_pricing_missing", "routes" => [missing]}] =
             post!(admin, @path <> "/preview", %{"policy" => policy}, 200)["errors"]

    assert missing["missing_components"] == components

    {:ok, %{revision: revision}} = BillingCore.HostedModels.get(@key)

    body = fn idem ->
      %{
        "key" => @key,
        "policy" => policy,
        "expected_revision" => revision,
        "reason" => "Sol plan",
        "idempotency_key" => idem,
        "confirmation" => "update-hosted-models:#{@key}"
      }
    end

    assert %{"error" => "hosted_model_pricing_missing"} =
             put!(admin, @path, body.("hm-tier-1"), 422)

    for component <- components,
        do:
          price!("openai", "gpt-6.1-sol", component <> ":long_context", ~U[2026-09-28 00:00:00Z])

    assert post!(admin, @path <> "/preview", %{"policy" => policy}, 200)["errors"] == []

    assert %{"policy" => %{"default_model" => "gpt-6.1-sol"}} =
             put!(admin, @path, body.("hm-tier-2"), 200)
  end

  test "an Organization override: set, read, remove, and an old revision after recreation",
       %{admin: admin} do
    {:ok, org} = Orgs.create_org(%{name: "Override Org", slug: "override-#{n()}"})
    path = "/v1/comma/admin/organizations/#{org.id}/hosted-models"
    key = "account:ba_teams_#{org.id}"

    read = get!(admin, path)
    assert read["override"] == nil
    assert read["key"] == key
    assert read["default"]["key"] == "class:cft"
    assert read["effective"]["key"] == "class:cft"

    write = fn expected, idem ->
      %{
        "policy" => BillingCore.HostedModels.default_dsf_4_1_policy(),
        "expected_revision" => expected,
        "reason" => "Pilot",
        "idempotency_key" => idem,
        "confirmation" => "update-org-hosted-models:#{org.id}"
      }
    end

    remove = fn expected, idem ->
      %{
        "expected_revision" => expected,
        "reason" => "Pilot ends",
        "idempotency_key" => idem,
        "confirmation" => "delete-org-hosted-models:#{org.id}"
      }
    end

    first = put!(admin, path, write.(nil, "org-hm-1"), 200)
    assert first["key"] == key

    read = get!(admin, path)
    assert read["override"]["revision"] == first["revision"]
    assert read["effective"]["key"] == key
    assert read["effective"]["policy"]["default_model"] == "deepseek-flash"

    assert %{"deleted" => true} =
             delete!(admin, path, remove.(first["revision"], "org-hm-2"), 200)

    second = put!(admin, path, write.(nil, "org-hm-3"), 200)
    assert second["revision"] > first["revision"]

    # The revision of the removed row never matches the recreated one.
    assert %{"error" => "revision_conflict"} =
             delete!(admin, path, remove.(first["revision"], "org-hm-4"), 409)

    assert %{"error" => "not_found"} =
             get!(
               admin,
               "/v1/comma/admin/organizations/#{SystemsRuntime.Proc.uuid()}/hosted-models",
               404
             )
  end

  test "Claude 5.6 preview and allowlist save succeed with all six paid platform keys configured",
       %{admin: admin, platform: platform} do
    # Advance past the 2026-12-21 Claude 5.6 pricing effective_at window.
    SystemsClock.advance(8 * 86_400_000)
    clear_platform_keys(platform)

    for attrs <- [
          %{
            "credential_kind" => "provider_api_key",
            "source" => "anthropic",
            "api_key" => "sk-ant-platform-0123456789"
          },
          %{
            "credential_kind" => "provider_api_key",
            "source" => "openrouter",
            "api_key" => "sk-or-platform-0123456789"
          },
          %{
            "credential_kind" => "provider_api_key",
            "source" => "vercel-ai-gateway",
            "api_key" => "sk-vercel-platform-0123456789"
          },
          %{
            "credential_kind" => "provider_api_key",
            "source" => "cloudflare-ai-gateway",
            "api_key" => "sk-cf-platform-0123456789",
            "base_url" => "https://gateway.ai.cloudflare.com/v1/acct/gw/anthropic",
            "protocol" => "anthropic"
          },
          %{
            "credential_kind" => "provider_api_key",
            "source" => "opencode",
            "api_key" => "sk-opencode-platform-0123456789"
          },
          %{
            "credential_kind" => "provider_api_key",
            "source" => "azure-openai",
            "api_key" => "sk-azure-platform-0123456789",
            "base_url" => "https://example.openai.azure.com/openai/v1",
            "protocol" => "chat_completions"
          }
        ] do
      assert {:ok, _} = AccountPool.create(platform, attrs)
    end

    policy = %{
      "mode" => "allowlist",
      "models" => ["claude-opus-5-6", "claude-sonnet-5-6"],
      "families" => [],
      "default_model" => "claude-opus-5-6"
    }

    preview = post!(admin, @path <> "/preview", %{"policy" => policy}, 200)
    assert preview["errors"] == []
    assert Enum.sort(preview["served"]) == ["claude-opus-5-6", "claude-sonnet-5-6"]

    for model_id <- ["claude-opus-5-6", "claude-sonnet-5-6"] do
      model_entry = Enum.find(preview["models"], &(&1["id"] == model_id))
      routes = model_entry["routes"]

      assert Enum.sort(Enum.map(routes, & &1["provider"])) ==
               ~w(anthropic azure-openai cloudflare-ai-gateway opencode openrouter vercel-ai-gateway)

      assert Enum.all?(routes, &(&1["missing_components"] == []))
    end

    overview = get!(admin, @path)
    personal = Enum.find(overview["policies"], &(&1["key"] == @key))

    saved =
      put!(
        admin,
        @path,
        %{
          "key" => @key,
          "policy" => policy,
          "expected_revision" => personal["revision"],
          "reason" => "Enable Claude 5.6",
          "idempotency_key" => "hm-claude-56-save-1",
          "confirmation" => "update-hosted-models:#{@key}"
        },
        200
      )

    assert saved["policy"] == policy
  end

  defp price!(provider, sku, component, expires_at \\ nil) do
    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO meter_pricing_catalog
        (id, resource_kind, provider, sku, component, meter_unit, usd_micros_per_unit,
         credits_per_usd, effective_at, expires_at, version)
      VALUES ($1, 'llm', $2, $3, $4, 'token', 1000, 1000000, '2026-09-01 00:00:00Z', $5, 'hosted-test')
      """,
      ["hosted-test:#{provider}:#{sku}:#{component}", provider, sku, component, expires_at]
    )
  end

  defp clear_platform_keys(platform) do
    SubscriptionStore.query("DELETE FROM subscription_accounts WHERE tenant_id=$1", [platform])
  end

  defp n, do: SystemsRuntime.Proc.unique_integer([:positive])

  defp session!(email) do
    {:ok, user} = Comma.Accounts.create_user(%{"email" => email})
    {:ok, session} = Comma.Accounts.create_session(user["id"], [])
    %{email: user["email"], token: session["token"], session_id: session["id"]}
  end

  defp cookie(conn, %{token: token, session_id: session_id}) do
    conn
    |> put_req_header("cookie", "#{CommaWeb.SessionCookie.cookie_name()}=#{token}")
    |> put_req_header("origin", @admin_origin)
    |> put_req_header("x-comma-session-transport", "cookie")
    |> put_req_header("x-comma-session-lifecycle-version", "1")
    |> put_req_header("x-comma-expected-auth-session-id", session_id)
  end

  defp get!(session, path, status \\ 200),
    do: conn(:get, path) |> cookie(session) |> call() |> json(status)

  defp put!(session, path, body, status), do: send!(:put, session, path, body, status)
  defp post!(session, path, body, status), do: send!(:post, session, path, body, status)
  defp delete!(session, path, body, status), do: send!(:delete, session, path, body, status)

  defp send!(method, session, path, body, status) do
    conn(method, path, Jason.encode!(body))
    |> put_req_header("content-type", "application/json")
    |> cookie(session)
    |> call()
    |> json(status)
  end

  defp ops(method, path, body, status) do
    conn(method, path, if(body, do: Jason.encode!(body), else: nil))
    |> put_req_header("content-type", "application/json")
    |> put_req_header("authorization", "Bearer #{@ops_token}")
    |> call()
    |> json(status)
  end

  defp call(conn), do: CommaWeb.Router.call(conn, @opts)

  defp json(conn, status) do
    assert conn.status == status, conn.resp_body
    Jason.decode!(conn.resp_body)
  end
end
