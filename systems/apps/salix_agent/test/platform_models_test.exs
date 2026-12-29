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
      SalixStore.S3.delete(SalixStore.Keys.ctl_system_platform_models())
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

    SalixAgent.TestSupport.create_control_group!(group_id, %{
      "tenant_id" => c.tenant,
      "name" => "Platform models group"
    })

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
    assert llm["base_url"] == "catalog://"
    assert llm["catalog_tenant"] == AccountPool.platform_tenant()
    assert llm["catalog_model"] == "gpt-6-sol"
    assert llm["model"] == "gpt-6-sol"
    assert llm["platform"] == true
    assert llm["platform_only"] == true
    assert llm["credential_scope"] == "platform"
    refute Map.has_key?(llm, "protocol")
    refute Map.has_key?(llm, "api_key")
    refute Map.has_key?(llm, "auth_token")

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
      assert llm["base_url"] == "catalog://"
      assert llm["catalog_model"] == model
      assert llm["model"] == model
      assert llm["platform"] == true
      assert llm["platform_only"] == true
      assert llm["credential_scope"] == "platform"
      refute Map.has_key?(llm, "protocol")
      refute Map.has_key?(llm, "api_key")
      refute Map.has_key?(llm, "auth_token")
      assert llm["reasoning_effort"] == if(model == "claude-sonnet-5-5", do: "low")
    end

    assert {:error, :invalid_model_configuration} =
             PlatformModels.routed_record("claude-haiku-4-5", "turbo")
  end

  test "cross-provider platform failover updates metering provider and request SKU to the serving route",
       c do
    platform = AccountPool.platform_tenant()

    {:ok, openrouter} =
      AccountPool.create(platform, %{
        "credential_kind" => "provider_api_key",
        "source" => "openrouter",
        "api_key" => "sk-or-v1-platform-primary",
        "priority" => 10
      })

    {:ok, anthropic} =
      AccountPool.create(platform, %{
        "credential_kind" => "provider_api_key",
        "source" => "anthropic",
        "api_key" => "sk-ant-platform-secondary",
        "priority" => 1
      })

    choice = %{"kind" => "platform", "tier" => "worker", "model" => "claude-sonnet-5-5"}
    assert {:ok, llm} = ModelChoice.resolve_llm(choice, c.tenant)
    assert llm["provider"] == "openrouter"
    preview_model = llm["model"]

    assert {:ok, routes} = AccountPool.platform_routes("claude-sonnet-5-5")
    or_route = Enum.find(routes, &(&1["key_id"] == openrouter["id"]))
    ant_route = Enum.find(routes, &(&1["key_id"] == anthropic["id"]))
    assert or_route["provider"] == "openrouter"
    assert ant_route["provider"] == "anthropic"
    assert or_route["sku"] != ant_route["sku"]

    admit = fn _billing -> :ok end

    # Primary OpenRouter returns 503; secondary Anthropic answers.
    call_ant = fn opts ->
      if opts["provider"] == "openrouter",
        do: {:error, %{"status" => 503, "retryable" => true, "message" => "upstream down"}},
        else:
          {:final, "ok",
           %{"model" => "claude-sonnet-5-5-20261201", "usage" => %{"input_tokens" => 10}}}
    end

    assert {:final, "ok", meta} =
             AccountPool.dispatch(Map.put(llm, "platform_admit", admit), call_ant)

    assert meta["served_route"] == %{
             "catalog_id" => choice["model"],
             "provider" => "anthropic",
             "model" => ant_route["sku"],
             "protocol" => ant_route["protocol"]
           }

    refute Map.has_key?(meta["funding"], "provider")
    refute Map.has_key?(meta["funding"], "model")
    refute Map.has_key?(meta["funding"], "account_id")

    preview_fact = %{
      provider: "openrouter",
      model: preview_model,
      sku: preview_model,
      protocol: or_route["protocol"],
      tenant_account_pool: true
    }

    served_fact = SalixAgent.LLMMetering.served_by(preview_fact, meta)
    assert served_fact.provider == "anthropic"
    assert served_fact.model == ant_route["sku"]
    assert served_fact.sku == ant_route["sku"]
    assert served_fact.protocol == ant_route["protocol"]
    assert served_fact.credential_scope == "platform"
    assert served_fact.tenant_account_pool == false

    dispatched_fact = SalixAgent.LLM.dispatch_meter_result(preview_fact, {:final, "ok", meta}, 15)
    assert dispatched_fact.provider == "anthropic"
    assert dispatched_fact.model == ant_route["sku"]
    assert dispatched_fact.provider_model == "claude-sonnet-5-5-20261201"

    # Reverse direction: primary Anthropic returns 503; secondary OpenRouter answers.
    Store.query("DELETE FROM subscription_accounts WHERE tenant_id=$1 AND id IN ($2, $3)", [
      platform,
      openrouter["id"],
      anthropic["id"]
    ])

    {:ok, _openrouter} =
      AccountPool.create(platform, %{
        "credential_kind" => "provider_api_key",
        "source" => "openrouter",
        "api_key" => "sk-or-v1-platform-secondary",
        "priority" => 1
      })

    {:ok, _anthropic} =
      AccountPool.create(platform, %{
        "credential_kind" => "provider_api_key",
        "source" => "anthropic",
        "api_key" => "sk-ant-platform-primary",
        "priority" => 10
      })

    assert {:ok, rev_llm} = ModelChoice.resolve_llm(choice, c.tenant)
    assert rev_llm["provider"] == "anthropic"

    call_or = fn opts ->
      if opts["provider"] == "anthropic",
        do: {:error, %{"status" => 503, "retryable" => true, "message" => "upstream down"}},
        else: {:ok, %{"model" => "anthropic/claude-sonnet-5.5"}}
    end

    assert {:ok, rev_meta} =
             AccountPool.dispatch(Map.put(rev_llm, "platform_admit", admit), call_or)

    assert rev_meta["served_route"]["provider"] == "openrouter"
    assert rev_meta["served_route"]["model"] == or_route["sku"]

    rev_fact =
      SalixAgent.LLMMetering.served_by(
        %{provider: "anthropic", model: rev_llm["model"], protocol: ant_route["protocol"]},
        rev_meta
      )

    assert rev_fact.provider == "openrouter"
    assert rev_fact.model == or_route["sku"]

    # Non-failover error from the secondary key still records the route that answered.
    call_err = fn opts ->
      if opts["provider"] == "anthropic",
        do: {:error, %{"status" => 503, "retryable" => true}},
        else: {:error, %{"status" => 400, "message" => "bad request"}}
    end

    err_result = AccountPool.dispatch(Map.put(rev_llm, "platform_admit", admit), call_err)
    assert {:error, %{"status" => 400, "served_route" => err_route}} = err_result
    assert err_route["provider"] == "openrouter"
    assert err_route["model"] == or_route["sku"]

    err_fact =
      SalixAgent.LLM.dispatch_meter_result(
        %{
          provider: "anthropic",
          model: rev_llm["model"],
          sku: rev_llm["model"],
          protocol: ant_route["protocol"]
        },
        err_result,
        20
      )

    assert err_fact.provider == "openrouter"
    assert err_fact.model == or_route["sku"]
    assert err_fact.sku == or_route["sku"]
    assert err_fact.protocol == or_route["protocol"]
    assert err_fact.llm_error["status"] == 400

    # decide_error tuples preserve served_route alongside usage without leaking raw response.
    decide_fact =
      SalixAgent.LLM.dispatch_meter_result(
        %{provider: "anthropic", model: rev_llm["model"], protocol: "anthropic"},
        {:error,
         %{
           "served_route" => err_route,
           decide_error: :invalid_json,
           usage: %{"input_tokens" => 5}
         }},
        12
      )

    assert decide_fact.provider == "openrouter"
    assert decide_fact.model == or_route["sku"]
    assert decide_fact.usage == %{"input_tokens" => 5}
    assert decide_fact.llm_error == %{"code" => "invalid_json"}

    # Exhausted failover still preserves served_route on the returned error.
    exhausted_err =
      AccountPool.dispatch(
        Map.put(rev_llm, "platform_admit", admit),
        fn _opts -> {:error, %{"status" => 503, "retryable" => true}} end
      )

    assert {:error, %{"status" => 503, "served_route" => exhausted_route}} = exhausted_err
    assert exhausted_route["provider"] == "anthropic"

    # Cross-protocol failover with missing usage reads the served protocol, not the preview protocol.
    cross_proto_fact =
      SalixAgent.LLM.dispatch_meter_result(
        %{provider: "anthropic", model: "claude-sonnet-5-5", protocol: "anthropic"},
        {:ok,
         %{
           "served_route" => %{
             "provider" => "openai",
             "model" => "gpt-6-sol",
             "protocol" => "responses"
           }
         }},
        10
      )

    assert cross_proto_fact.protocol == "responses"
    assert cross_proto_fact.usage == %{"usage_reported" => false}

    # Uninferrable custom endpoint reports "unknown" instead of retaining the preview primary provider.
    {:ok, _custom} =
      AccountPool.create(platform, %{
        "credential_kind" => "provider_api_key",
        "source" => "custom",
        "api_key" => "sk-custom-0123456789",
        "base_url" => "https://proxy.example.test/v1",
        "protocol" => "responses",
        "models" => ["custom-sonnet"]
      })

    custom_llm = %{
      "model" => "custom-sonnet",
      "catalog_model" => "custom-sonnet",
      "catalog_tenant" => platform,
      "base_url" => "catalog://",
      "provider" => "openrouter",
      "credential_scope" => "platform",
      "platform" => true,
      "platform_only" => true,
      "platform_admit" => admit
    }

    assert {:ok, custom_meta} =
             AccountPool.dispatch(custom_llm, fn _opts -> {:ok, %{"ok" => true}} end)

    custom_fact =
      SalixAgent.LLMMetering.served_by(
        %{provider: "openrouter", model: "anthropic/claude-sonnet-5.5", protocol: "anthropic"},
        custom_meta
      )

    assert custom_fact.provider == "unknown"
    assert custom_fact.model == "custom-sonnet"
    assert custom_fact.protocol == "responses"
  end

  test "routed platform catalog routes defer unsealing, fail over across platform keys, require platform_admit, and never fall back to tenant profiles",
       c do
    platform = AccountPool.platform_tenant()

    # Tenant owns both a subscription and an API key that must never be touched.
    SalixAgent.TestSupport.subscription!(c.tenant, "claude")

    {:ok, _} =
      AccountPool.create(c.tenant, %{
        "credential_kind" => "provider_api_key",
        "source" => "anthropic",
        "api_key" => "sk-tenant-must-never-be-used"
      })

    {:ok, _primary} =
      AccountPool.create(platform, %{
        "credential_kind" => "provider_api_key",
        "source" => "anthropic",
        "api_key" => "sk-platform-primary",
        "priority" => 10
      })

    {:ok, _secondary} =
      AccountPool.create(platform, %{
        "credential_kind" => "provider_api_key",
        "source" => "anthropic",
        "api_key" => "sk-platform-secondary",
        "priority" => 1
      })

    choice = %{"kind" => "platform", "tier" => "worker", "model" => "claude-sonnet-5-5"}
    assert {:ok, llm} = ModelChoice.resolve_llm(choice, c.tenant)
    assert AccountPool.platform_route?(llm)
    assert AccountPool.platform_only_route?(llm)
    assert AccountPool.platform_record_route_allowed?(llm)

    # Missing platform_admit fails closed with 503 and zero tenant fallback.
    never_call = fn _ -> flunk("must not dispatch without platform_admit") end

    assert {:error,
            %{
              "status" => 503,
              "body" => "no enabled profile serves claude-sonnet-5-5",
              "provider" => "catalog"
            }} = AccountPool.dispatch(llm, never_call)

    # Conflicting atom/string platform_only fails platform_record_route_allowed?/1 closed.
    conflicting =
      llm
      |> Map.put("platform_record_only", true)
      |> Map.to_list()
      |> then(&[{:platform_only, false} | &1])

    refute AccountPool.platform_record_route_allowed?(conflicting)

    # Normal platform_only calls admit.(nil) (entitlement-driven), strips platform_only,
    # unseals Anthropic protocol at dispatch, and fails over from primary to secondary.
    seen = Agent.start_link(fn -> [] end) |> elem(1)
    on_exit(fn -> if Process.alive?(seen), do: Agent.stop(seen) end)

    decision = %{billing_exemption: "free_router_model"}

    admit = fn billing ->
      Agent.update(seen, &[{:admit, billing} | &1])
      {:ok, decision}
    end

    call = fn opts ->
      Agent.update(seen, &[{:call, opts["api_key"], opts["protocol"], opts} | &1])

      if opts["api_key"] == "sk-platform-primary",
        do: {:error, %{"status" => 503, "retryable" => true, "message" => "boom"}},
        else: {:ok, %{"ok" => true}}
    end

    assert {:ok, %{"funding" => %{"scope" => "platform"} = funding} = meta} =
             AccountPool.dispatch(Map.put(llm, "platform_admit", admit), call)

    refute Map.has_key?(funding, "billing")
    assert funding["admission_decision"] == decision

    served_fact = SalixAgent.LLMMetering.served_by(%{}, meta)
    assert served_fact.credential_scope == "platform"
    assert served_fact.tenant_account_pool == false
    assert served_fact.billing_exemption == "free_router_model"
    refute Map.has_key?(served_fact, :settlement)

    events = Enum.reverse(Agent.get(seen, & &1))

    assert [
             {:admit, nil},
             {:call, "sk-platform-primary", "anthropic", first_opts},
             {:call, "sk-platform-secondary", "anthropic", second_opts}
           ] = events

    refute Map.has_key?(first_opts, "platform_only")
    refute Map.has_key?(second_opts, "platform_only")

    # platform_record_only: true pins billing to "record" without tenant fallback.
    Agent.update(seen, fn _ -> [] end)
    record_only = Map.put(llm, "platform_record_only", true)

    assert {:error,
            %{"error_class" => "billing_unavailable", "reason" => "platform_record_unavailable"}} =
             AccountPool.dispatch(record_only, never_call)

    assert {:ok, %{"funding" => %{"scope" => "platform", "billing" => "record"}} = rec_meta} =
             AccountPool.dispatch(
               Map.put(record_only, "platform_admit", admit),
               fn _opts -> {:ok, %{}} end
             )

    rec_fact =
      SalixAgent.LLMMetering.served_by(%{billing_exemption: "free_router_model"}, rec_meta)

    assert rec_fact.settlement == "record"
    refute Map.has_key?(rec_fact, :billing_exemption)

    assert [{:admit, "record"}] = Agent.get(seen, & &1)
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
