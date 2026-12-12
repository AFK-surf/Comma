defmodule SalixAgent.PlatformModelsTest do
  @moduledoc """
  The platform model: an Agent that follows the platform default runs its
  role's internal model at a platform Profile, at the platform's cost, and
  members see only the platform model's name.
  """
  use SystemsClock.Case, async: false

  alias SalixAgent.{AccountPool, AgentModel, ModelChoice, PlatformModels, Sandboxes}
  alias SalixAgent.SubscriptionStore, as: Store

  setup do
    start_supervised!(SalixStore.S3.Fake)
    platform = AccountPool.platform_tenant()

    on_exit(fn ->
      Store.query("DELETE FROM subscription_accounts WHERE tenant_id=$1", [platform])
    end)

    {:ok, profile} =
      AccountPool.create(platform, %{
        "credential_kind" => "provider_api_key",
        "source" => "custom",
        "api_key" => "sk-platform-0123456789",
        "base_url" => "https://gateway.example.test/v1",
        "protocol" => "responses",
        "models" => ["gpt-6-sol"]
      })

    {:ok, tenant: SalixAgent.TestSupport.new_tenant_id(), profile: profile}
  end

  defp configure(profile) do
    {:ok, _} =
      PlatformModels.put(%{
        "tiers" => %{
          "worker" => %{
            "profile_id" => profile["id"],
            "model" => "gpt-6-sol",
            "reasoning_effort" => "high",
            "context_tokens" => 200_000,
            "max_tokens" => 65_536,
            "images" => true
          }
        }
      })
  end

  test "only the platform worker behind a Responses endpoint lends a Codex runtime", c do
    assert {:ok, []} = Sandboxes.runtimes(c.tenant)

    {:ok, chat_profile} =
      AccountPool.create(AccountPool.platform_tenant(), %{
        "credential_kind" => "provider_api_key",
        "source" => "custom",
        "api_key" => "sk-platform-chat-0123456789",
        "base_url" => "https://chat.example.test/v1",
        "protocol" => "chat_completions",
        "models" => ["gpt-6-sol"]
      })

    configure(chat_profile)
    assert {:error, :platform_model_not_responses} = PlatformModels.station_tier()
    assert {:ok, []} = Sandboxes.runtimes(c.tenant)

    configure(c.profile)
    assert {:ok, %{"station_runtime" => "codex"}} = PlatformModels.station_tier()
    assert {:ok, ["codex"]} = Sandboxes.runtimes(c.tenant, "missing-account")
  end

  test "a following Worker runs its tier's internal model at the platform's cost", c do
    configure(c.profile)
    worker = %{"role" => "worker", "tenant_id" => c.tenant}

    assert {:ok, %{"kind" => "platform", "tier" => "worker"} = ref, :platform_default} =
             AgentModel.choice(worker)

    assert {:ok, llm} = ModelChoice.resolve_llm(ref, c.tenant)
    llm = Map.new(llm, fn {key, value} -> {to_string(key), value} end)
    assert llm["base_url"] == "https://gateway.example.test/v1"
    assert llm["api_key"] == "sk-platform-0123456789"
    assert llm["model"] == "gpt-6-sol"
    assert llm["credential_scope"] == "platform"
    assert llm["reasoning_effort"] == "high"
    assert llm["context_tokens"] == 200_000
    assert llm["supports_images"] == true

    # Members see the name only.
    assert {:ok, public} = ModelChoice.public(ref, c.tenant)
    assert public["name"] == "Comma"
    assert public["provider"] == "comma"
    refute inspect(public) =~ "gpt-6-sol"
    refute inspect(public) =~ "gateway.example.test"

    # The Router tier is not configured: a following Router has no model.
    assert {:error, :platform_model_unconfigured} =
             AgentModel.choice(%{"role" => "router"})
  end

  test "a member can choose the platform model of a tier, and nothing else of it", c do
    assert {:ok, %{"kind" => "platform", "tier" => "worker"}} =
             ModelChoice.choose(%{"kind" => "platform", "tier" => "worker"}, c.tenant)

    assert {:error, _} = ModelChoice.choose(%{"kind" => "platform", "tier" => "max"}, c.tenant)

    # Without platform_models: true, member write paths cannot pick a specific
    # platform-funded catalog model.
    for tier <- ["worker", "router"] do
      assert {:error, :invalid_model_configuration} =
               ModelChoice.choose(
                 %{"kind" => "platform", "tier" => tier, "model" => "gpt-6-sol"},
                 c.tenant
               )
    end

    # Unconfigured or disabled, the tier serves nothing.
    assert {:error, :platform_model_unconfigured} = PlatformModels.record("worker")
    configure(c.profile)

    {:ok, _} =
      AccountPool.update(AccountPool.platform_tenant(), c.profile["id"], %{
        "disabled" => true,
        "version" => c.profile["version"]
      })

    assert {:error, :platform_model_unavailable} = PlatformModels.record("worker")
  end

  test "platform_models: true accepts platform-served catalog models and resolves them as platform-funded",
       c do
    for tier <- ["worker", "router"] do
      choice = %{"kind" => "platform", "tier" => tier, "model" => "gpt-6-sol"}
      assert {:ok, ^choice} = ModelChoice.choose(choice, c.tenant, platform_models: true)

      assert {:ok, llm} = ModelChoice.resolve_llm(choice, c.tenant)
      llm = Map.new(llm, fn {key, value} -> {to_string(key), value} end)
      assert llm["model"] == "gpt-6-sol"
      assert llm["credential_scope"] == "platform"
      refute SalixAgent.LLMMetering.tenant_funded_route?(llm)
    end

    # Unserved models, invalid tiers, and extra keys are refused even with platform_models: true.
    assert {:error, _} =
             ModelChoice.choose(
               %{"kind" => "platform", "tier" => "worker", "model" => "gpt-unknown"},
               c.tenant,
               platform_models: true
             )

    assert {:error, _} =
             ModelChoice.choose(
               %{"kind" => "platform", "tier" => "max", "model" => "gpt-6-sol"},
               c.tenant,
               platform_models: true
             )

    assert {:error, _} =
             ModelChoice.choose(
               %{
                 "kind" => "platform",
                 "tier" => "worker",
                 "model" => "gpt-6-sol",
                 "profile_id" => "foreign"
               },
               c.tenant,
               platform_models: true
             )
  end

  test "AgentControl rejects platform-specific models by default and allows them with platform_models: true",
       c do
    group_id = SalixStore.Ids.new_group_id(c.tenant)
    agent_id = SalixStore.Ids.new_agent_id(group_id)
    choice = %{"kind" => "platform", "tier" => "router", "model" => "gpt-6-sol"}

    assert {:error, {:bad_request, "invalid model"}} =
             SalixAgent.Control.create(
               %{"group_id" => group_id, "role" => "router", "model" => choice},
               c.tenant
             )

    assert {:error, {:bad_request, "invalid model"}} =
             SalixAgent.Control.create_owned_preallocated(
               %{"group_id" => group_id, "role" => "router", "model" => choice},
               c.tenant,
               agent_id
             )

    assert {:ok, _created} =
             SalixAgent.Control.create_owned_preallocated(
               %{"group_id" => group_id, "role" => "router", "model" => choice},
               c.tenant,
               agent_id,
               platform_models: true
             )

    assert {:error, {:bad_request, "invalid model"}} =
             SalixAgent.Control.configure(agent_id, %{"model" => choice}, c.tenant)

    assert {:ok, updated} =
             SalixAgent.Control.configure(
               agent_id,
               %{"model" => choice},
               c.tenant,
               platform_models: true
             )

    assert updated["model"] == choice
  end

  test "an LMHub tier carries the deployment's user agent; members cannot use LMHub", c do
    previous = SystemsRuntime.get_env(:salix_agent, :lmhub_user_agent)
    SystemsRuntime.put_env(:salix_agent, :lmhub_user_agent, "bridge-unbox-test/1.0.0")

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:salix_agent, :lmhub_user_agent, previous),
        else: SystemsRuntime.delete_env(:salix_agent, :lmhub_user_agent)
    end)

    attrs = %{
      "credential_kind" => "provider_api_key",
      "source" => "lmhub",
      "api_key" => "sk-lmhub-0123456789",
      "base_url" => "http://lmhub.lmhub.svc.cluster.local/v1",
      "protocol" => "anthropic"
    }

    assert {:error, :invalid_input} = AccountPool.create(c.tenant, attrs)
    assert {:ok, lmhub} = AccountPool.create(AccountPool.platform_tenant(), attrs)

    {:ok, _} =
      PlatformModels.put(%{
        "tiers" => %{"router" => %{"profile_id" => lmhub["id"], "model" => "claude-opus-4.6"}}
      })

    assert {:ok, record} = PlatformModels.record("router")
    config = record["provider_config"]
    assert config["default_headers"] == %{"user-agent" => "bridge-unbox-test/1.0.0"}
    assert config["protocol"] == "anthropic"
    assert config["base_url"] =~ "lmhub.lmhub.svc.cluster.local"
  end

  test "the transcription tier names a model for declined audio at the same Profile", c do
    {:ok, _} =
      PlatformModels.put(%{
        "tiers" => %{
          "transcription" => %{
            "profile_id" => c.profile["id"],
            "model" => "gemini-3.7-flash",
            "fallback_model" => "gemini-3.6-flash"
          }
        }
      })

    assert {:ok, llm} = PlatformModels.llm("transcription")
    assert llm["model"] == "gemini-3.7-flash"
    assert llm["fallback_model"] == "gemini-3.6-flash"
    assert llm["base_url"] == "https://gateway.example.test/v1"
  end

  test "an entry needs a platform Profile and a model id" do
    assert {:error, :invalid_platform_models} =
             PlatformModels.put(%{"tiers" => %{"worker" => %{"model" => "gpt-6-sol"}}})

    assert {:error, :invalid_platform_models} =
             PlatformModels.put(%{"tiers" => %{"max" => %{"profile_id" => "p", "model" => "m"}}})
  end

  test "a model the platform route table returns runs at a platform key, seen only by name", c do
    routed = %{"kind" => "platform", "tier" => "worker", "model" => "gpt-6-sol"}

    assert {:ok, llm} = ModelChoice.resolve_llm(routed, c.tenant)
    llm = Map.new(llm, fn {key, value} -> {to_string(key), value} end)
    assert llm["base_url"] == "https://gateway.example.test/v1"
    assert llm["api_key"] == "sk-platform-0123456789"
    assert llm["model"] == "gpt-6-sol"
    assert llm["credential_scope"] == "platform"

    assert {:ok, public} = ModelChoice.public(routed, c.tenant)
    assert public["name"] == "Comma"
    assert public["provider"] == "comma"
    refute inspect(public) =~ "gpt-6-sol"

    # No platform key serves it: the Task's model is unavailable.
    assert {:error, :platform_model_unavailable} =
             PlatformModels.routed_record("gpt-unknown")
  end

  test "routed effort survives storage and reaches the provider without inheriting the tier", c do
    configure(c.profile)

    for effort <- ["low", "medium", nil] do
      choice = %{
        "kind" => "platform",
        "tier" => "worker",
        "model" => "gpt-6-sol",
        "reasoning_effort" => effort
      }

      policy = %{
        "mode" => "routes",
        "schema_version" => 2,
        "revision" => "effort",
        "entries" => [%{"key" => "code", "description" => "Write code", "model" => choice}]
      }

      assert {:ok, _} = PlatformModels.put_routing(PlatformModels.routing(), policy)
      assert %{"entries" => [%{"model" => stored}]} = PlatformModels.routing()
      assert {:ok, llm} = ModelChoice.resolve_llm(stored, c.tenant)
      llm = Map.new(llm, fn {key, value} -> {to_string(key), value} end)
      assert llm["model"] == "gpt-6-sol"
      assert llm["reasoning_effort"] == effort
      assert llm["credential_scope"] == "platform"
    end

    choice = %{"kind" => "platform", "tier" => "worker", "model" => "gpt-6-sol"}

    for invalid <- [
          Map.put(choice, "profile_id", "foreign"),
          Map.put(choice, "reasoning_effort", "unsupported")
        ] do
      assert {:error, {:model_choice, :invalid_model_configuration}} =
               ModelChoice.resolve_llm(invalid, c.tenant)
    end
  end

  test "a platform-routed Claude choice still resolves after losing its inferred effort", c do
    assert {:ok, _} =
             AccountPool.create(AccountPool.platform_tenant(), %{
               "credential_kind" => "provider_api_key",
               "source" => "anthropic",
               "api_key" => "sk-platform-anthropic-test"
             })

    for model <- ["claude-haiku-4-5", "claude-sonnet-4-5", "claude-sonnet-5-5"] do
      choice = %{
        "kind" => "platform",
        "tier" => "worker",
        "model" => model,
        "reasoning_effort" => "low"
      }

      assert {:ok, llm} = ModelChoice.resolve_llm(choice, c.tenant)
      assert llm["model"] == model
      assert llm["protocol"] == "anthropic"
      assert llm["reasoning_effort"] == if(model == "claude-sonnet-5-5", do: "low")
    end

    assert {:error, :invalid_model_configuration} =
             PlatformModels.routed_record("claude-haiku-4-5", "turbo")
  end

  test "the platform route table names models of the worker tier only", c do
    entry_model = fn model ->
      %{"key" => "hard", "description" => "Hard tasks", "model" => model}
    end

    table = fn model ->
      %{
        "mode" => "routes",
        "schema_version" => 2,
        "revision" => "r1",
        "entries" => [entry_model.(model)]
      }
    end

    routed = %{"kind" => "platform", "tier" => "worker", "model" => "gpt-6-sol"}
    worker = %{"profile_id" => c.profile["id"], "model" => "gpt-6-sol"}
    {:ok, _} = PlatformModels.put(%{"tiers" => %{"worker" => worker}})

    # A member's own model, a bare tier, another tier or a pinned Profile has
    # no place in the platform's table.
    for model <- [
          %{"kind" => "catalog", "model" => "gpt-6-sol"},
          %{"kind" => "platform", "tier" => "worker"},
          %{"kind" => "platform", "tier" => "router", "model" => "gpt-6-sol"}
        ] do
      assert {:error, :invalid_platform_routing} = PlatformModels.put_routing(nil, table.(model))
    end

    assert {:error, :invalid_platform_routing} =
             PlatformModels.put_routing(nil, Map.put(table.(routed), "profile_id", "p"))

    assert {:ok, saved} = PlatformModels.put_routing(nil, table.(routed))
    assert PlatformModels.routing() == saved

    # A stale editor does not overwrite the table.
    assert {:error, :conflict} = PlatformModels.put_routing(nil, table.(routed))

    # Saving the tiers keeps the table.
    {:ok, _} = PlatformModels.put(%{"name" => "Comma", "tiers" => %{"worker" => worker}})
    assert PlatformModels.routing() == saved
  end

  test "the serving snapshot shows what each platform key serves and in which order, as dispatch does",
       c do
    platform = AccountPool.platform_tenant()

    create = fn attrs ->
      {:ok, profile} =
        AccountPool.create(platform, Map.put(attrs, "credential_kind", "provider_api_key"))

      profile
    end

    openrouter =
      create.(%{"source" => "openrouter", "api_key" => "sk-or-v1-snapshot-secret-0000"})

    cloudflare =
      create.(%{
        "source" => "cloudflare-ai-gateway",
        "api_key" => "cf-snapshot-secret-0000000000",
        "base_url" => "https://gateway.ai.cloudflare.com/v1/acct/gw/compat",
        "protocol" => "chat_completions",
        "priority" => 5
      })

    lmhub =
      create.(%{
        "source" => "lmhub",
        "api_key" => "sk-lmhub-snapshot-secret-0000",
        "base_url" => "http://lmhub.lmhub.svc.cluster.local/v1",
        "protocol" => "anthropic"
      })

    {:ok, cloudflare} =
      AccountPool.update(platform, cloudflare["id"], %{
        "disabled_models" => ["gemini-3.1-pro-preview", "retired-model"],
        "version" => cloudflare["version"]
      })

    {:ok, _} =
      PlatformModels.put(%{
        "tiers" => %{"router" => %{"profile_id" => lmhub["id"], "model" => "claude-opus-4.6"}}
      })

    routed = fn model -> %{"kind" => "platform", "tier" => "worker", "model" => model} end

    {:ok, _} =
      PlatformModels.put_routing(nil, %{
        "mode" => "routes",
        "schema_version" => 2,
        "revision" => "r1",
        "entries" => [
          %{
            "key" => "code",
            "description" => "Code",
            "model" => routed.("gemini-3.1-pro-preview")
          },
          %{"key" => "x", "description" => "Gone", "model" => routed.("no-key-serves-this")}
        ]
      })

    {:ok, settings} = PlatformModels.get()
    assert {:ok, snapshot} = AccountPool.platform_snapshot(settings)
    refute snapshot["truncated"]

    # Serving order: priority first (Cloudflare 5), then by id at equal priority.
    profiles = Map.new(snapshot["profiles"], &{&1["id"], &1})
    assert hd(snapshot["profiles"])["id"] == cloudflare["id"]
    {:ok, keys} = Store.usable_api_keys(platform)
    assert Enum.map(snapshot["profiles"], & &1["id"]) == Enum.map(keys, & &1["id"])

    # Each Profile serves what `profile_models/1` says of its stored record, and
    # offers its turned-off models too, so they can come back on.
    for {id, profile} <- profiles do
      {:ok, record} = Store.get(platform, id)
      assert profile["served_models"] == AccountPool.profile_models(record)

      assert profile["served_models"] ==
               for(m <- profile["offered_models"], not m["disabled"], do: m["id"])
    end

    # OpenRouter speaks two protocols; the Cloudflare key only the one its
    # endpoint speaks; LMHub no catalog model; the Custom endpoint its own ids.
    catalog = SalixAgent.Models.list()

    routes = fn source ->
      for m <- catalog, r = m["routes"][source], r != nil, do: {m["id"], r}
    end

    assert length(profiles[openrouter["id"]]["offered_models"]) == length(routes.("openrouter"))
    assert profiles[openrouter["id"]]["protocols"] == ["anthropic", "chat_completions"]

    cf_offered = profiles[cloudflare["id"]]["offered_models"]

    assert Enum.map(cf_offered, & &1["id"]) ==
             for(
               {id, %{"protocol" => "chat_completions"}} <- routes.("cloudflare-ai-gateway"),
               do: id
             )

    assert Enum.find(cf_offered, &(&1["id"] == "gemini-3.1-pro-preview"))["disabled"]

    assert profiles[cloudflare["id"]]["disabled_models"] == [
             "gemini-3.1-pro-preview",
             "retired-model"
           ]

    assert profiles[lmhub["id"]]["offered_models"] == []

    assert profiles[lmhub["id"]]["tier_pins"] == [
             %{"tier" => "router", "model" => "claude-opus-4.6"}
           ]

    assert profiles[c.profile["id"]]["served_models"] == ["gpt-6-sol"]

    # Per model, the first serving Profile is the one the route table runs it
    # on, and the rest follow in serving order.
    rows = Map.new(snapshot["models"], &{&1["id"], &1})

    for {id, row} <- rows, row["primary"] do
      assert {:ok, record, request, protocol} = AccountPool.platform_key(id)

      assert {row["primary"]["profile_id"], row["primary"]["request_model"]} ==
               {record["id"], request}

      assert row["primary"]["protocol"] == protocol
    end

    # Cloudflare (priority 5) turned the routed model off: OpenRouter serves it.
    pro = rows["gemini-3.1-pro-preview"]
    assert pro["in_route_table"]
    assert pro["primary"]["profile_id"] == openrouter["id"]
    assert pro["fallbacks"] == []
    assert [%{"profile_id" => cf_id, "state" => "model_disabled"}] = pro["off"]
    assert cf_id == cloudflare["id"]

    flash = rows["gemini-3.5-flash"]
    assert Enum.map(flash["serving"], & &1["profile_id"]) == [cloudflare["id"], openrouter["id"]]

    # A route table model no key serves still shows, as unserved.
    assert %{"unserved" => true, "in_route_table" => true, "primary" => nil} =
             rows["no-key-serves-this"]

    # A disabled Profile is off for every model it offers.
    {:ok, _} =
      AccountPool.update(platform, openrouter["id"], %{
        "disabled" => true,
        "version" => openrouter["version"]
      })

    {:ok, snapshot} = AccountPool.platform_snapshot(settings)
    pro = Enum.find(snapshot["models"], &(&1["id"] == "gemini-3.1-pro-preview"))
    assert pro["unserved"]
    assert Enum.map(pro["off"], & &1["state"]) == ["model_disabled", "profile_disabled"]

    assert {:error, :platform_model_unavailable} =
             AccountPool.platform_key("gemini-3.1-pro-preview")

    # No key or sealed credential leaves.
    text = inspect(snapshot)
    refute text =~ "secret"
    refute text =~ "sk-platform-0123456789"
    refute text =~ "credentials"
  end
end
