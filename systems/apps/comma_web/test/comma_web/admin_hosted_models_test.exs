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
  @now ~U[2026-12-29 10:00:00Z]
  @path "/v1/comma/admin/billing/hosted-models"
  @key "package:comma_personal"

  setup context do
    SystemsClock.manual(epoch: Map.get(context, :epoch, @now))
    comma_owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)
    bft_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BridgeForTeams.Repo, shared: true)

    %{"entries" => entries} = manifest = JSON.decode!(BillingCore.PriceCatalog.contents!())

    models =
      ~w(deepseek-flash deepseek-v4.1-flash deepseek-v4-1-flash-1017 deepseek-v4.1-flash-1214 gpt-6.1-terra gpt-6.2-sol gpt-6.2-astra gpt-6.3-astra claude-opus-5-6 claude-sonnet-5-6)

    entries =
      Enum.filter(entries, fn row ->
        row["sku"] in models and
          (row["sku"] != "deepseek-flash" or
             (row["effective_at"] <= "2026-12-29T10:00:00Z" and
                row["expires_at"] > "2026-12-29T10:00:00Z"))
      end)

    assert :ok =
             BillingCore.PriceCatalog.project(
               BillingCore.Repo,
               JSON.encode!(%{manifest | "entries" => entries})
             )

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
             ~w(package:comma_personal package:comma_plus package:comma_pro package:comma_ultra
                class:team_workspace class:personal_free class:cft)

    assert %{"key" => "package:comma_plus", "policy" => nil, "revision" => nil} in overview[
             "policies"
           ]

    for %{"key" => key, "policy" => policy, "revision" => revision} <- overview["policies"] do
      case BillingCore.HostedModels.get(key) do
        {:ok, row} -> assert {policy, revision} == {row.policy, row.revision}
        {:error, :not_found} -> assert {policy, revision} == {nil, nil}
      end
    end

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

    assert {:ok, _} =
             AccountPool.create(platform, %{
               "credential_kind" => "provider_api_key",
               "source" => "openrouter",
               "api_key" => "sk-or-platform-0123456789",
               "route_overrides" => %{
                 "deepseek-flash" => %{
                   "request" => "custom/DeepSeek-Deployment",
                   "protocol" => "chat_completions"
                 }
               }
             })

    preview = post!(admin, @path <> "/preview", %{"policy" => preset}, 200)
    assert preview["errors"] == []
    flash = Enum.find(preview["models"], &(&1["id"] == "deepseek-flash"))

    assert Enum.any?(
             flash["routes"],
             &match?(
               %{
                 "provider" => "openrouter",
                 "sku" => "custom/deepseek-deployment",
                 "missing_components" => []
               },
               &1
             )
           )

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

    assert Enum.any?(refused, &(&1.error_code == "unknown_hosted_models"))
  end

  test "a route without a cache_read price is refused, naming what it lacks",
       %{admin: admin, platform: platform} do
    SystemsClock.reset()
    SystemsClock.manual(epoch: ~U[2026-09-07 10:00:00Z])

    # The logical model has input and output prices but no cache_read price.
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
      price!("catalog", "deepseek-flash", component)
    end

    preset = %{
      "mode" => "allowlist",
      "models" => ["deepseek-flash"],
      "default_model" => "deepseek-flash"
    }

    preview = post!(admin, @path <> "/preview", %{"policy" => preset}, 200)

    assert [%{"code" => "hosted_model_pricing_missing", "routes" => missing}] = preview["errors"]

    assert %{"model" => "deepseek-flash", "missing_components" => ["cache_read"]} =
             Enum.find(missing, &(&1["sku"] == openrouter_route["sku"]))

    assert Enum.sort(Enum.map(missing, & &1["provider"])) == ~w(deepseek openrouter)
    assert Enum.all?(missing, &(&1["missing_components"] == ["cache_read"]))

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
    assert BillingCore.Pricing.context_tiered?("catalog", "gpt-6.1-sol")

    policy = %{
      "mode" => "allowlist",
      "models" => ["gpt-6.1-sol"],
      "default_model" => "gpt-6.1-sol"
    }

    components = ~w(input output cache_read cache_write)

    for component <- components,
        name <- [component, component <> ":short_context"],
        do: price!("catalog", "gpt-6.1-sol", name, ~U[2026-09-28 00:00:00Z])

    # Bare and short prices, no long ones: an overlong prompt would go unpriced.
    assert [%{"code" => "hosted_model_pricing_missing", "routes" => [missing]}] =
             post!(admin, @path <> "/preview", %{"policy" => policy}, 200)["errors"]

    assert missing["missing_components"] == Enum.map(components, &(&1 <> ":long_context"))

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
          price!("catalog", "gpt-6.1-sol", component <> ":long_context", ~U[2026-09-28 00:00:00Z])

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

  test "both Anthropic routes require an explicit logical cache_write_1h price",
       %{admin: admin, platform: platform} do
    # Use a window before Claude 5.6 prices take effect so only our test rows apply.
    SystemsClock.reset()
    SystemsClock.manual(epoch: ~U[2026-12-16 10:00:00Z])
    clear_platform_keys(platform)

    {:ok, _} =
      AccountPool.create(platform, %{
        "credential_kind" => "provider_api_key",
        "source" => "anthropic",
        "api_key" => "sk-ant-platform-0123456789"
      })

    {:ok, _} =
      AccountPool.create(platform, %{
        "credential_kind" => "provider_api_key",
        "source" => "openrouter",
        "api_key" => "sk-or-platform-0123456789"
      })

    # Seed logical prices without cache_write_1h.
    for comp <- ~w(input output cache_read cache_write) do
      price!("catalog", "claude-opus-5-6", comp, ~U[2026-12-20 00:00:00Z])
    end

    claude_policy = %{
      "mode" => "allowlist",
      "models" => ["claude-opus-5-6"],
      "families" => [],
      "default_model" => "claude-opus-5-6"
    }

    preview = post!(admin, @path <> "/preview", %{"policy" => claude_policy}, 200)
    assert [%{"code" => "hosted_model_pricing_missing", "routes" => missing}] = preview["errors"]

    # Both routes report the missing logical price.
    assert Enum.sort(Enum.map(missing, & &1["provider"])) == ~w(anthropic openrouter)
    assert Enum.all?(missing, &(&1["missing_components"] == ["cache_write_1h"]))

    # One additional component covers both routes.
    price!("catalog", "claude-opus-5-6", "cache_write_1h", ~U[2026-12-20 00:00:00Z])

    preview_ok = post!(admin, @path <> "/preview", %{"policy" => claude_policy}, 200)
    assert preview_ok["errors"] == []

    SystemsClock.advance(13 * 86_400_000)

    # The OpenRouter route can also use the published Terra price.
    terra_policy = %{
      "mode" => "allowlist",
      "models" => ["gpt-6.1-terra"],
      "families" => [],
      "default_model" => "gpt-6.1-terra"
    }

    terra_preview = post!(admin, @path <> "/preview", %{"policy" => terra_policy}, 200)
    assert terra_preview["errors"] == []
    assert terra_preview["served"] == ["gpt-6.1-terra"]
  end

  test "GPT-6.2 Sol, GPT-6.2 Astra, and GPT-6.3 Astra preview and allowlist save succeed with all paid platform keys configured",
       %{admin: admin, platform: platform} do
    clear_platform_keys(platform)

    for attrs <- [
          %{
            "credential_kind" => "provider_api_key",
            "source" => "openai",
            "api_key" => "sk-platform-openai-0123456789"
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
            "base_url" => "https://gateway.ai.cloudflare.com/v1/acct/gw/openai",
            "protocol" => "responses"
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
            "protocol" => "responses"
          }
        ] do
      assert {:ok, _} = AccountPool.create(platform, attrs)
    end

    policy = %{
      "mode" => "allowlist",
      "models" => ["gpt-6.2-sol", "gpt-6.2-astra", "gpt-6.3-astra"],
      "families" => [],
      "default_model" => "gpt-6.2-sol"
    }

    preview = post!(admin, @path <> "/preview", %{"policy" => policy}, 200)
    assert preview["errors"] == []
    assert Enum.sort(preview["served"]) == ["gpt-6.2-astra", "gpt-6.2-sol", "gpt-6.3-astra"]

    for {model_id, expected_providers} <- [
          {"gpt-6.2-sol",
           ~w(azure-openai cloudflare-ai-gateway openai opencode openrouter vercel-ai-gateway)},
          {"gpt-6.2-astra",
           ~w(azure-openai cloudflare-ai-gateway openai opencode openrouter vercel-ai-gateway)},
          {"gpt-6.3-astra",
           ~w(cloudflare-ai-gateway openai opencode openrouter vercel-ai-gateway)}
        ] do
      model_entry = Enum.find(preview["models"], &(&1["id"] == model_id))
      routes = model_entry["routes"]

      assert Enum.sort(Enum.map(routes, & &1["provider"])) == expected_providers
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
          "reason" => "Enable GPT-6.2 and GPT-6.3",
          "idempotency_key" => "hm-gpt62-gpt63-save-1",
          "confirmation" => "update-hosted-models:#{@key}"
        },
        200
      )

    assert saved["policy"] == policy
  end

  @tag epoch: ~U[2027-01-02 00:00:00Z]
  test "package multiplier writes validate commercial terms and replay the audited revision", %{
    admin: admin
  } do
    catalog = Comma.Billing.PricingV1.catalog()
    assert {:ok, _} = BillingCommerce.sync_local_pricing_catalog(catalog)

    path = "/v1/comma/admin/billing/package-multipliers"
    code = "comma_personal"
    version = "2026-12-29-monthly"
    assert %{"data" => rows} = get!(admin, path)
    assert Enum.any?(rows, &(&1["package_code"] == "comma_credits" and not &1["editable"]))

    attrs = fn code, version, multiplier ->
      %{
        "package_code" => code,
        "version" => version,
        "credit_multipliers_override" => multiplier,
        "expected_revision" => 0,
        "reason" => "Test current multiplier",
        "confirmation" => "update-package-multipliers:#{code}:#{version}",
        "idempotency_key" => "multiplier-#{n()}"
      }
    end

    for {package, target, override, reason} <- [
          {code, version, %{"llm:*" => 0.3}, "invalid_multiplier_value"},
          {"comma_credits", "2027-01-10", %{"llm:*" => 0.5}, "one_time_package"},
          {code, version, %{"audio:*" => 0.5}, "invalid_multiplier_wildcard"},
          {code, version, %{"vm:cpu" => 0.5}, "protected_resource_multiplier"},
          {code, version, %{"storage:bytes" => 0.5}, "protected_resource_multiplier"},
          {code, "2026-12-monthly", %{"llm:*" => 0.5}, "historical_package_version"}
        ] do
      assert %{"error" => ^reason} = put!(admin, path, attrs.(package, target, override), 422)
    end

    body = attrs.(code, version, %{"llm:*" => 0.5})

    assert %{"override_revision" => 1, "credit_multipliers_override" => %{"llm:*" => "0.5"}} =
             saved = put!(admin, path, body, 200)

    assert saved == put!(admin, path, body, 200)
    assert %{"error" => "revision_conflict"} = put!(admin, path, attrs.(code, version, %{}), 409)
    assert {:ok, _} = BillingCommerce.sync_local_pricing_catalog(catalog)
  end

  defmodule SaleStripeAPI do
    def update_price(id, params, opts) do
      send(self(), {:stripe_price_update, id, params, opts})

      case opts[:api_key] do
        "sk_test_sale_failure" ->
          {:error,
           %Stripe.Error{
             source: :stripe,
             code: :invalid_request_error,
             message: "Invalid price",
             extra: %{http_status: 400}
           }}

        "sk_test_sale_cached_500" ->
          if String.ends_with?(opts[:headers]["Idempotency-Key"], ":2") do
            {:ok, %{id: id}}
          else
            {:error,
             %Stripe.Error{
               source: :stripe,
               code: :api_error,
               message: "Internal error",
               extra: %{http_status: 500}
             }}
          end

        "sk_test_sale_timeout" ->
          {:error, :timeout}

        "sk_test_sale_blocked" ->
          refute Comma.Repo.in_transaction?()
          refute BillingCore.Repo.in_transaction?()
          owner = SystemsRuntime.get_env(:billing_stripe, :sale_test_owner)
          send(owner, {:sale_started, self(), id, params})

          receive do
            :finish_sale -> {:ok, %{id: id}}
          end

        "sk_test_sale" ->
          {:ok, %{id: id}}
      end
    end
  end

  @tag epoch: ~U[2027-01-11 00:00:00Z]
  test "package sale status updates Stripe and the storefront and replays its receipt", %{
    admin: admin
  } do
    pricing = Comma.Billing.PricingV1
    assert {:ok, _} = BillingCommerce.sync_local_pricing_catalog(pricing.catalog())
    configure_sale_stripe("sk_test_sale")

    rows = Enum.map(pricing.purchasable_keys(), &pricing.version_for_key/1)
    monthly = Enum.find(rows, &(&1.kind == "subscription"))
    teams_catalog = BridgeForTeams.TeamWorkspaceSeats.catalog()
    assert {:ok, _} = BillingCommerce.sync_local_pricing_catalog(teams_catalog)
    teams = Enum.find(teams_catalog.versions, &(&1.version == "2027-01-monthly"))
    assert teams.package_code == "bridge_team_workspace_seat"

    permanent = Enum.find(rows, &(&1.kind == "one_time"))
    path = "/v1/comma/admin/billing/package-multipliers"
    storefront = fn -> conn(:get, "/v1/comma/billing/plans") |> call() |> json(200) end

    for version <- [monthly, permanent, teams] do
      key = version.provider_lookup_key
      price_id = seed_sale_price(version)
      code = version.package_code
      number = version.version
      amount = version.amount_minor
      credits = version.grant_credits

      assert %{
               "stripe_synced" => true,
               "provider_price_id" => ^price_id,
               "purchasable" => false,
               "purchasable_editable" => true,
               "amount_minor" => ^amount,
               "grant_credits" => ^credits
             } =
               Enum.find(get!(admin, path)["data"], fn row ->
                 row["package_code"] == code and row["version"] == number
               end)

      refute Enum.any?(storefront.()["data"], &(&1["plan_key"] == key))

      enable = sale_attrs(version, true)

      assert %{"purchasable" => true, "provider_price_id" => ^price_id} =
               saved = put!(admin, path <> "/purchasable", enable, 200)

      assert_received {:stripe_price_update, ^price_id,
                       %{metadata: %{"comma_purchasable" => "true"}} = patch, opts}

      assert patch == %{metadata: %{"comma_purchasable" => "true"}}
      assert "comma:price:" <> _ = opts[:headers]["Idempotency-Key"]
      assert opts[:connect_timeout] == 3_000
      assert opts[:recv_timeout] == 8_000

      assert [%{metadata: %{"comma_purchasable" => true, "keep" => "local"}}] =
               BillingCommerce.ProviderPrices.list_stripe_prices([key])

      assert saved in get!(admin, path)["data"]

      assert Enum.any?(storefront.()["data"], &(&1["plan_key"] == key)) ==
               (version.surface == "comma")

      assert put!(admin, path <> "/purchasable", enable, 200) == saved
      refute_received {:stripe_price_update, _, _, _}

      assert %{"purchasable" => false} =
               put!(admin, path <> "/purchasable", sale_attrs(version, false), 200)

      assert_received {:stripe_price_update, ^price_id,
                       %{metadata: %{"comma_purchasable" => "false"}}, _opts}

      assert [%{metadata: %{"comma_purchasable" => false, "keep" => "local"}}] =
               BillingCommerce.ProviderPrices.list_stripe_prices([key])

      refute Enum.any?(storefront.()["data"], &(&1["plan_key"] == key))
    end
  end

  @tag epoch: ~U[2027-01-11 00:00:00Z]
  test "package sale rejects invalid commands and leaves the catalog intact on Stripe failure", %{
    admin: admin,
    member: member
  } do
    pricing = Comma.Billing.PricingV1
    assert {:ok, _} = BillingCommerce.sync_local_pricing_catalog(pricing.catalog())
    version = pricing.version_for_key(hd(pricing.purchasable_keys()))
    plans_path = "/v1/comma/admin/billing/package-multipliers"
    path = plans_path <> "/purchasable"
    configure_sale_stripe("sk_test_sale")

    assert %{
             "stripe_synced" => false,
             "provider_price_id" => nil,
             "purchasable" => false,
             "purchasable_editable" => false
           } =
             Enum.find(get!(admin, plans_path)["data"], fn row ->
               row["package_code"] == version.package_code and row["version"] == version.version
             end)

    assert %{"error" => "provider_price_not_synced"} =
             put!(admin, path, sale_attrs(version, true), 422)

    price_id = seed_sale_price(version)
    assert %{"error" => "forbidden"} = put!(member, path, sale_attrs(version, true), 403)

    assert %{"error" => "invalid_admin_confirmation"} =
             put!(admin, path, Map.put(sale_attrs(version, true), "confirmation", "wrong"), 400)

    SystemsRuntime.delete_env(:billing_stripe, :secret_key)

    assert %{"error" => "stripe_not_configured"} =
             put!(admin, path, sale_attrs(version, true), 503)

    refute_received {:stripe_price_update, _, _, _}
    SystemsRuntime.put_env(:billing_stripe, :secret_key, "sk_test_sale_failure")

    rejected = sale_attrs(version, true)

    assert %{"error" => "stripe_price_update_failed"} = put!(admin, path, rejected, 503)
    assert_received {:stripe_price_update, ^price_id, _, _}

    assert %{"error" => "admin_command_already_failed"} = put!(admin, path, rejected, 409)
    refute_received {:stripe_price_update, _, _, _}

    assert [%{metadata: %{"comma_purchasable" => false, "keep" => "local"}}] =
             BillingCommerce.ProviderPrices.list_stripe_prices([version.provider_lookup_key])
  end

  @tag epoch: ~U[2027-01-11 00:00:00Z]
  test "opposite sale commands cannot overtake an in-flight Stripe update", %{admin: admin} do
    pricing = Comma.Billing.PricingV1
    assert {:ok, _} = BillingCommerce.sync_local_pricing_catalog(pricing.catalog())
    version = pricing.version_for_key(hd(pricing.purchasable_keys()))
    price_id = seed_sale_price(version)
    path = "/v1/comma/admin/billing/package-multipliers/purchasable"
    disable = sale_attrs(version, false)

    configure_sale_stripe("sk_test_sale_blocked")
    SystemsRuntime.put_env(:billing_stripe, :sale_test_owner, self())

    enabling =
      SystemsRuntime.Task.async(fn -> put!(admin, path, sale_attrs(version, true), 200) end)

    remote =
      receive do
        {:sale_started, pid, ^price_id, %{metadata: %{"comma_purchasable" => "true"}}} -> pid
      end

    assert %{"error" => "admin_command_in_progress"} = put!(admin, path, disable, 409)

    assert %AuditEvent{outcome: "failed", error_code: "admin_command_in_progress"} =
             sale_event!(disable)

    refute_received {:stripe_price_update, _, _, _}
    send(remote, :finish_sale)
    assert %{"purchasable" => true} = SystemsRuntime.Task.await(enabling, :infinity)

    SystemsRuntime.put_env(:billing_stripe, :secret_key, "sk_test_sale")
    assert %{"error" => "admin_command_already_failed"} = put!(admin, path, disable, 409)
    assert %{"purchasable" => false} = put!(admin, path, sale_attrs(version, false), 200)

    assert_received {:stripe_price_update, ^price_id,
                     %{metadata: %{"comma_purchasable" => "false"}}, _}

    assert [%{metadata: %{"comma_purchasable" => false}}] =
             BillingCommerce.ProviderPrices.list_stripe_prices([version.provider_lookup_key])
  end

  @tag epoch: ~U[2027-01-11 00:00:00Z]
  test "a cached Stripe 500 is retried with a new attempt key", %{admin: admin} do
    pricing = Comma.Billing.PricingV1
    assert {:ok, _} = BillingCommerce.sync_local_pricing_catalog(pricing.catalog())
    version = pricing.version_for_key(hd(pricing.purchasable_keys()))
    price_id = seed_sale_price(version)
    path = "/v1/comma/admin/billing/package-multipliers/purchasable"
    enable = sale_attrs(version, true)
    configure_sale_stripe("sk_test_sale_cached_500")

    assert %{"error" => "stripe_price_update_uncertain"} = put!(admin, path, enable, 503)
    assert_received {:stripe_price_update, ^price_id, patch, opts}
    command_id = sale_event!(enable).id
    assert opts[:headers]["Idempotency-Key"] == "comma:price:#{command_id}:1"

    assert %{"purchasable" => true} = put!(admin, path, enable, 200)
    assert_received {:stripe_price_update, ^price_id, ^patch, retry}
    assert retry[:headers]["Idempotency-Key"] == "comma:price:#{command_id}:2"

    assert %AuditEvent{outcome: "succeeded", evidence: %{"package_sale" => %{"attempt" => 2}}} =
             sale_event!(enable)

    assert %{"purchasable" => true} = put!(admin, path, enable, 200)
    refute_received {:stripe_price_update, _, _, _}
  end

  @tag epoch: ~U[2027-01-11 00:00:00Z]
  test "a new key takes over a timed-out sale at the cooldown boundary", %{admin: admin} do
    pricing = Comma.Billing.PricingV1
    assert {:ok, _} = BillingCommerce.sync_local_pricing_catalog(pricing.catalog())
    version = pricing.version_for_key(hd(pricing.purchasable_keys()))
    price_id = seed_sale_price(version)
    path = "/v1/comma/admin/billing/package-multipliers/purchasable"
    enable = sale_attrs(version, true)
    configure_sale_stripe("sk_test_sale_timeout")

    assert %{"error" => "stripe_price_update_timed_out"} = put!(admin, path, enable, 504)
    assert_received {:stripe_price_update, ^price_id, _, _}

    SystemsClock.advance(119_999)
    blocked = sale_attrs(version, false)
    assert %{"error" => "admin_command_in_progress"} = put!(admin, path, blocked, 409)

    assert %AuditEvent{outcome: "failed", error_code: "admin_command_in_progress"} =
             sale_event!(blocked)

    refute_received {:stripe_price_update, _, _, _}

    SystemsClock.advance(1)
    SystemsRuntime.put_env(:billing_stripe, :secret_key, "sk_test_sale")
    assert %{"purchasable" => false} = put!(admin, path, sale_attrs(version, false), 200)

    assert_received {:stripe_price_update, ^price_id,
                     %{metadata: %{"comma_purchasable" => "false"}}, _}

    assert %AuditEvent{outcome: "failed", error_code: "stripe_price_update_timed_out"} =
             sale_event!(enable)

    assert %{"error" => "admin_command_already_failed"} = put!(admin, path, enable, 409)
  end

  @tag epoch: ~U[2027-01-11 00:00:00Z]
  test "takeover fences a worker that did not settle before its lease expired", %{admin: admin} do
    pricing = Comma.Billing.PricingV1
    assert {:ok, _} = BillingCommerce.sync_local_pricing_catalog(pricing.catalog())
    version = pricing.version_for_key(hd(pricing.purchasable_keys()))
    price_id = seed_sale_price(version)
    path = "/v1/comma/admin/billing/package-multipliers/purchasable"
    enable = sale_attrs(version, true)
    configure_sale_stripe("sk_test_sale_blocked")
    SystemsRuntime.put_env(:billing_stripe, :sale_test_owner, self())

    enabling = SystemsRuntime.Task.async(fn -> put!(admin, path, enable, 409) end)

    remote =
      receive do
        {:sale_started, pid, ^price_id, %{metadata: %{"comma_purchasable" => "true"}}} -> pid
      end

    assert %AuditEvent{outcome: "started", lease_expires_at: expiry} = sale_event!(enable)
    SystemsClock.advance(DateTime.diff(expiry, SystemsClock.utc_now(), :millisecond))

    SystemsRuntime.put_env(:billing_stripe, :secret_key, "sk_test_sale")
    assert %{"purchasable" => false} = put!(admin, path, sale_attrs(version, false), 200)

    assert %AuditEvent{outcome: "failed", error_code: "admin_command_superseded"} =
             sale_event!(enable)

    send(remote, :finish_sale)

    assert %{"error" => "admin_command_in_progress"} =
             SystemsRuntime.Task.await(enabling, :infinity)

    assert [%{metadata: %{"comma_purchasable" => false}}] =
             BillingCommerce.ProviderPrices.list_stripe_prices([version.provider_lookup_key])
  end

  defp sale_event!(%{"idempotency_key" => key}) do
    Comma.Repo.one!(from(event in AuditEvent, where: event.idempotency_key == ^key))
  end

  defp configure_sale_stripe(key) do
    for {name, value} <- [secret_key: key, stripe_api: SaleStripeAPI] do
      previous = SystemsRuntime.get_env(:billing_stripe, name)
      SystemsRuntime.put_env(:billing_stripe, name, value)

      on_exit(fn ->
        if is_nil(previous),
          do: SystemsRuntime.delete_env(:billing_stripe, name),
          else: SystemsRuntime.put_env(:billing_stripe, name, previous)
      end)
    end
  end

  defp seed_sale_price(version) do
    id = "price_sale_#{n()}"

    assert {:ok, _} =
             BillingCommerce.put_provider_price(%{
               package_code: version.package_code,
               package_version: version.version,
               provider: "stripe",
               provider_lookup_key: version.provider_lookup_key,
               provider_price_id: id,
               amount_minor: version.amount_minor,
               currency: version.currency,
               metadata: %{"comma_purchasable" => false, "keep" => "local"}
             })

    id
  end

  defp sale_attrs(version, value) do
    %{
      "package_code" => version.package_code,
      "version" => version.version,
      "purchasable" => value,
      "reason" => "Test package sale state",
      "idempotency_key" => "package-sale-#{n()}",
      "confirmation" => "update-package-purchasable:#{version.package_code}:#{version.version}"
    }
  end

  test "provider route overrides resolve in order and a pinned Profile cannot be disabled or deleted",
       %{admin: admin} do
    path = "/v1/comma/admin/models"
    providers = path <> "/providers"

    body = fn attrs, confirmation ->
      Map.merge(attrs, %{
        "reason" => "Test platform model control",
        "idempotency_key" => "platform-model-#{n()}",
        "confirmation" => confirmation
      })
    end

    created =
      post!(
        admin,
        providers,
        body.(
          %{
            "source" => "deepseek",
            "priority" => 49,
            "api_key" => "sk-test-provider-key"
          },
          "create-provider:platform"
        ),
        200
      )

    id = created["id"]
    refute Map.has_key?(created, "credentials")

    override = %{
      "deepseek-flash" => %{"request" => "test-route", "protocol" => "chat_completions"}
    }

    changed =
      send!(
        :patch,
        admin,
        providers <> "/" <> id,
        body.(
          %{
            "version" => created["version"],
            "route_overrides" => override
          },
          "update-provider:#{id}"
        ),
        200
      )

    assert changed["route_overrides"] == override
    assert get!(admin, providers <> "/" <> id)["route_overrides"] == override

    {:ok, model} = SalixAgent.Models.get("deepseek-flash")

    for component <-
          BillingCore.PricingCoverage.required_components("catalog", "deepseek-flash", model) do
      price!("catalog", "deepseek-flash", component)
    end

    assert %{
             "admitted" => true,
             "credit_multiplier" => "1",
             "prices" => prices,
             "provider_chain" => [%{"key_id" => ^id, "request_model" => "test-route"} | _]
           } =
             post!(
               admin,
               path <> "/preview",
               %{
                 "plan_code" => "free",
                 "logical_model_id" => "deepseek-flash"
               },
               200
             )

    assert [%{"provider" => "catalog", "sku" => "deepseek-flash"} | _] = prices

    assert %{"tiers" => %{"router" => %{"profile_id" => ^id}}} =
             defaults =
             put!(
               admin,
               path <> "/platform-defaults",
               body.(
                 %{
                   "tiers" => %{"router" => %{"profile_id" => id, "model" => "deepseek-flash"}}
                 },
                 "update-platform-defaults:platform"
               ),
               200
             )

    assert defaults == get!(admin, path <> "/platform-defaults")

    for edit <- [%{"disabled" => true}, %{"disabled_models" => ["deepseek-flash"]}] do
      assert %{"error" => "model_in_use"} =
               send!(
                 :patch,
                 admin,
                 providers <> "/" <> id,
                 body.(Map.put(edit, "version", changed["version"]), "update-provider:#{id}"),
                 409
               )
    end

    assert %{"error" => "model_in_use"} =
             delete!(
               admin,
               providers <> "/" <> id,
               body.(%{"version" => changed["version"]}, "delete-provider:#{id}"),
               409
             )
  end

  test "an unprotected Profile delete returns and replays its receipt", %{
    admin: admin,
    platform: platform
  } do
    assert {:ok, %{"id" => id, "version" => version}} =
             AccountPool.create(platform, %{
               "credential_kind" => "provider_api_key",
               "source" => "deepseek",
               "api_key" => "sk-delete-test-provider"
             })

    path = "/v1/comma/admin/models/providers/" <> id

    body = %{
      "version" => version,
      "reason" => "Remove unused Profile",
      "idempotency_key" => "delete-test-profile",
      "confirmation" => "delete-provider:#{id}"
    }

    assert %{"id" => ^id, "deleted" => true} = result = delete!(admin, path, body, 200)
    assert %{"error" => "not_found"} = get!(admin, path, 404)
    assert result == delete!(admin, path, body, 200)
  end

  test "model preview excludes an unpriced route for an unrestricted plan", %{
    admin: admin,
    platform: platform
  } do
    model = "gpt-daybreak-blue-latest"

    assert {:ok, %{"id" => id}} =
             AccountPool.create(platform, %{
               "credential_kind" => "provider_api_key",
               "source" => "deepseek",
               "api_key" => "sk-preview-test-provider",
               "route_overrides" => %{
                 model => %{
                   "request" => "unpriced-preview-test",
                   "protocol" => "chat_completions"
                 }
               }
             })

    assert {:ok, [%{"key_id" => ^id}]} = AccountPool.platform_routes(model)

    assert %{"allowed" => true, "admitted" => false, "provider_chain" => []} =
             post!(
               admin,
               "/v1/comma/admin/models/preview",
               %{
                 "plan_code" => "free",
                 "logical_model_id" => model
               },
               200
             )
  end

  test "platform defaults return the read shape and reject invalid voice IDs", %{admin: admin} do
    path = "/v1/comma/admin/models/platform-defaults"

    write = fn attrs, status ->
      put!(
        admin,
        path,
        Map.merge(attrs, %{
          "reason" => "Update platform test defaults",
          "idempotency_key" => "platform-defaults-#{n()}",
          "confirmation" => "update-platform-defaults:platform"
        }),
        status
      )
    end

    for voice <- ["   ", String.duplicate("x", 257)] do
      assert %{"error" => "invalid_platform_models"} =
               write.(%{"media_defaults" => %{"voice" => voice}}, 422)
    end

    assert %{"media_defaults" => %{"voice" => "test-live-voice"}} =
             defaults = write.(%{"media_defaults" => %{"voice" => "test-live-voice"}}, 200)

    assert defaults == get!(admin, path)

    free = defaults["free_router_models"]

    assert %{"free_router_models" => %{"revision" => revision}} =
             defaults = write.(%{"free_router_models" => free}, 200)

    assert revision == free["revision"] + 1
    assert defaults == get!(admin, path)
  end

  test "platform defaults require active media prices for model updates and transcription",
       %{admin: admin, platform: platform} do
    previous = SystemsRuntime.get_env(:salix_agent, :media_billing_mod)
    SystemsRuntime.put_env(:salix_agent, :media_billing_mod, Comma.Billing.AgentMedia)

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:salix_agent, :media_billing_mod, previous),
        else: SystemsRuntime.delete_env(:salix_agent, :media_billing_mod)
    end)

    path = "/v1/comma/admin/models/platform-defaults"

    save = fn attrs, status ->
      put!(
        admin,
        path,
        Map.merge(attrs, %{
          "reason" => "Update media test defaults",
          "idempotency_key" => "media-test-defaults-#{n()}",
          "confirmation" => "update-platform-defaults:platform"
        }),
        status
      )
    end

    platform_image = %{
      "provider" => "openai_images",
      "model" => "legacy-unpriced-image",
      "provider_config" => %{"base_url" => "https://example.com"}
    }

    assert {:ok, _} = SalixAgent.MediaSettings.put(%{"image_config" => platform_image})

    assert %{"error" => "missing_pricing"} =
             save.(%{"media_defaults" => %{"image" => "unpriced-image"}}, 422)

    assert {:ok, %{"image_config" => ^platform_image}} = SalixAgent.MediaSettings.get()

    assert %{"media_defaults" => %{"3d" => "unpriced-3d"}} =
             save.(%{"media_defaults" => %{"3d" => "unpriced-3d"}}, 200)

    {:ok, profile} =
      AccountPool.create(platform, %{
        "credential_kind" => "provider_api_key",
        "source" => "openrouter",
        "api_key" => "sk-or-v1-media-test-0123456789"
      })

    entry = %{"profile_id" => profile["id"], "model" => "media-test-audio"}

    for data <- [
          %{"tiers" => %{"transcription" => entry}},
          %{"media_defaults" => %{"audio" => entry}}
        ] do
      assert %{"error" => "missing_pricing"} = save.(data, 422)
      refute SalixAgent.PlatformModels.configured?("transcription")
    end

    image_prices =
      for component <- ~w(image:low image:medium image:high),
          do: {"image", "openai", "media-test-image", component, "image"}

    for {kind, provider, sku, component, unit} <-
          image_prices ++ [{"audio", "openrouter", "media-test-audio", "model_seconds", "second"}] do
      Ecto.Adapters.SQL.query!(
        BillingCore.Repo,
        """
        INSERT INTO meter_pricing_catalog
          (id, resource_kind, provider, sku, component, meter_unit, usd_micros_per_unit,
           credits_per_usd, effective_at, version)
        VALUES ($3 || ':' || $4, $1, $2, $3, $4, $5, 1000, 1000000, '2026-09-01 00:00:00Z', 'media-test')
        """,
        [kind, provider, sku, component, unit]
      )
    end

    assert %{"media_defaults" => %{"image" => "media-test-image"}} =
             save.(%{"media_defaults" => %{"image" => "media-test-image"}}, 200)

    assert {:ok,
            %{
              "image_config" => %{
                "provider" => "openai_images",
                "provider_config" => %{"base_url" => "https://example.com"}
              }
            }} =
             SalixAgent.MediaSettings.get()

    assert %{"tiers" => %{"transcription" => ^entry}} =
             save.(%{"tiers" => %{"transcription" => entry}}, 200)

    assert %{"media_defaults" => %{"audio" => nil}} =
             save.(%{"tiers" => %{"transcription" => nil}}, 200)

    assert %{"media_defaults" => %{"audio" => ^entry}} =
             save.(%{"media_defaults" => %{"audio" => entry}}, 200)

    assert %{"media_defaults" => %{"audio" => nil}} =
             save.(%{"media_defaults" => %{"audio" => nil}}, 200)

    assert %{"media_defaults" => %{"image" => nil}} =
             save.(%{"media_defaults" => %{"image" => nil}}, 200)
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
