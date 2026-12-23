defmodule SalixAgent.VoiceCuaModelTest do
  use SystemsClock.Case, async: false

  alias SalixAgent.{
    AccountPool,
    LlmResolver,
    ModelChoice,
    PlatformRouter,
    RoundConfig,
    SubscriptionStore,
    VoiceCuaModel
  }

  alias SalixStore.S3

  defmodule DenyTerraPorts do
    @moduledoc false
    @behaviour SalixAgent.AgentManagement.Ports

    def project_id(_), do: {:error, :target_not_found}

    def internal_worker(_s, m, c),
      do: SalixAgent.AgentManagement.Ports.default_internal_worker(m, c)

    def user_context(_), do: {:ok, SalixAgent.AgentManagement.Ports.no_user_context()}
    def session_model(s, c), do: SalixAgent.AgentManagement.Ports.default_session_model(s, c)
    def task_worker(s), do: SalixAgent.TaskAgent.ensure(s)

    def model_filter(_scope),
      do: {:ok, fn models -> Enum.reject(models, &(&1["id"] == "gpt-6.1-terra")) end}
  end

  defmodule HighOnlyTerraPorts do
    @moduledoc false
    @behaviour SalixAgent.AgentManagement.Ports

    def project_id(_), do: {:error, :target_not_found}

    def internal_worker(_s, m, c),
      do: SalixAgent.AgentManagement.Ports.default_internal_worker(m, c)

    def user_context(_), do: {:ok, SalixAgent.AgentManagement.Ports.no_user_context()}
    def session_model(s, c), do: SalixAgent.AgentManagement.Ports.default_session_model(s, c)
    def task_worker(s), do: SalixAgent.TaskAgent.ensure(s)

    def model_filter(_scope) do
      {:ok,
       fn models ->
         Enum.map(models, fn m ->
           if m["id"] == "gpt-6.1-terra", do: Map.put(m, "efforts", ["high"]), else: m
         end)
       end}
    end
  end

  defmodule PinnedProfileOnlyPorts do
    @moduledoc false
    @behaviour SalixAgent.AgentManagement.Ports

    def project_id(_), do: {:error, :target_not_found}

    def internal_worker(_s, m, c),
      do: SalixAgent.AgentManagement.Ports.default_internal_worker(m, c)

    def user_context(_), do: {:ok, SalixAgent.AgentManagement.Ports.no_user_context()}
    def session_model(s, c), do: SalixAgent.AgentManagement.Ports.default_session_model(s, c)
    def task_worker(s), do: SalixAgent.TaskAgent.ensure(s)

    def model_filter(_scope) do
      {:ok,
       fn models ->
         Enum.map(models, fn m ->
           if m["id"] == "gpt-6.1-terra" do
             Map.merge(m, %{
               "efforts" => ["low"],
               "requires_allow_paid" => false,
               "choices" => [
                 %{
                   "kind" => "catalog",
                   "model" => "gpt-6.1-terra",
                   "reasoning_effort" => "low",
                   "allow_paid" => false,
                   "profile_id" => "prof_a"
                 }
               ]
             })
           else
             m
           end
         end)
       end}
    end
  end

  defmodule SplitPaidEffortPorts do
    @moduledoc false
    @behaviour SalixAgent.AgentManagement.Ports

    def project_id(_), do: {:error, :target_not_found}

    def internal_worker(_s, m, c),
      do: SalixAgent.AgentManagement.Ports.default_internal_worker(m, c)

    def user_context(_), do: {:ok, SalixAgent.AgentManagement.Ports.no_user_context()}
    def session_model(s, c), do: SalixAgent.AgentManagement.Ports.default_session_model(s, c)
    def task_worker(s), do: SalixAgent.TaskAgent.ensure(s)

    def model_filter(_scope) do
      {:ok,
       fn models ->
         Enum.map(models, fn m ->
           if m["id"] == "gpt-6.1-terra" do
             Map.merge(m, %{
               "efforts" => ["low", "high"],
               "requires_allow_paid" => false,
               "choices" => [
                 %{
                   "kind" => "catalog",
                   "model" => "gpt-6.1-terra",
                   "reasoning_effort" => "low",
                   "allow_paid" => true
                 },
                 %{
                   "kind" => "catalog",
                   "model" => "gpt-6.1-terra",
                   "reasoning_effort" => "high",
                   "allow_paid" => false
                 }
               ]
             })
           else
             m
           end
         end)
       end}
    end
  end

  setup do
    previous_ports = SystemsRuntime.fetch_env(:salix_agent, :agent_management_ports)
    if SystemsRuntime.Proc.whereis(S3.Fake), do: S3.Fake.reset(), else: start_supervised!(S3.Fake)

    platform = AccountPool.platform_tenant()
    agent_id = SalixAgent.TestSupport.new_agent_id()
    agent = SalixAgent.TestSupport.create_control_agent!(agent_id, %{role: "router"})
    tenant = agent["tenant_id"]
    group = agent["group_id"]

    clear_accounts(platform)
    clear_accounts(tenant)

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      clear_accounts(platform)
      clear_accounts(tenant)
      PlatformRouter.delete(tenant)

      case previous_ports do
        {:ok, mod} -> SystemsRuntime.put_env(:salix_agent, :agent_management_ports, mod)
        :error -> SystemsRuntime.delete_env(:salix_agent, :agent_management_ports)
      end
    end)

    {:ok,
     platform: platform,
     tenant: tenant,
     group: group,
     router_record: agent,
     scope: %{tenant_id: tenant, group_id: group}}
  end

  test "prefers platform gpt-6.1-terra low when platform key serves it", %{
    platform: platform,
    scope: scope
  } do
    {:ok, _} = add_api_key(platform, "openai", "sk-platform-terra-0123456789")

    assert %{
             "kind" => "platform",
             "tier" => "worker",
             "model" => "gpt-6.1-terra",
             "reasoning_effort" => "low"
           } = VoiceCuaModel.resolve_choice(scope, "worker")

    assert %{
             "kind" => "platform",
             "tier" => "router",
             "model" => "gpt-6.1-terra",
             "reasoning_effort" => "low"
           } = VoiceCuaModel.resolve_choice(scope, "router")
  end

  test "falls back to tenant subscription catalog choice when platform key is absent", %{
    tenant: tenant,
    scope: scope
  } do
    add_codex_subscription(tenant)

    assert %{
             "kind" => "catalog",
             "model" => "gpt-6.1-terra",
             "reasoning_effort" => "low",
             "allow_paid" => false
           } = VoiceCuaModel.resolve_choice(scope, "worker")
  end

  test "returns nil gracefully when neither platform nor tenant can serve gpt-6.1-terra", %{
    tenant: tenant,
    scope: scope
  } do
    assert VoiceCuaModel.resolve_choice(scope, "worker") == nil
    assert VoiceCuaModel.resolve_choice(scope, "router") == nil

    # A logged-out (status=login) subscription is not dispatchable and must fall back.
    add_codex_subscription(tenant, "login")
    assert VoiceCuaModel.resolve_choice(scope, "worker") == nil
    assert VoiceCuaModel.resolve_choice(scope, "router") == nil
  end

  test "preserves platform_route? and record/deduct settlement on PlatformRouter turns", %{
    platform: platform,
    tenant: tenant,
    router_record: router_record
  } do
    {:ok, _} = add_api_key(platform, "openai", "sk-platform-terra-0123456789")

    cua_ctx = %{
      trusted_origins: [
        %{"provider" => "voice", "provider_context" => %{"voice_cua_mode" => true}}
      ]
    }

    for billing <- ["record", "deduct"] do
      {:ok, _} =
        PlatformRouter.put(tenant, %{
          "model" => "gpt-6.1-terra",
          "reasoning_effort" => "high",
          "billing" => billing
        })

      marked_terra = PlatformRouter.choice(tenant)
      {:ok, terra_llm} = ModelChoice.resolve_llm(marked_terra, tenant)
      assert AccountPool.platform_route?(terra_llm)
      assert terra_llm["reasoning_effort"] == "high"

      adjusted = LlmResolver.apply_voice_cua_model(terra_llm, router_record, cua_ctx)
      assert AccountPool.platform_route?(adjusted)
      assert adjusted["catalog_model"] == "gpt-6.1-terra"
      assert adjusted["reasoning_effort"] == "low"
      assert adjusted["platform"] == true

      {:ok, _} =
        PlatformRouter.put(tenant, %{
          "model" => "gpt-6.1-sol",
          "reasoning_effort" => "medium",
          "billing" => billing
        })

      marked_sol = PlatformRouter.choice(tenant)
      {:ok, sol_llm} = ModelChoice.resolve_llm(marked_sol, tenant)
      assert AccountPool.platform_route?(sol_llm)

      # A heavier platform-routed model gives way to gpt-6.1-terra low on a QCC turn, on the same route.
      # Limits that are not gpt-6.1-terra's stand for those of the model it replaces.
      sol_llm =
        Map.merge(sol_llm, %{
          "handover" => %{"enabled" => true},
          "context_tokens" => 400_000,
          "max_tokens" => 4_000,
          "supports_images" => false
        })

      switched = LlmResolver.apply_voice_cua_model(sol_llm, router_record, cua_ctx)
      {:ok, terra} = SalixAgent.Models.get("gpt-6.1-terra")
      assert switched["context_tokens"] == terra["context_tokens"]
      assert switched["max_tokens"] == min(terra["max_tokens"], 128_000)
      assert switched["supports_images"] == (terra["images"] == true)
      assert AccountPool.platform_route?(switched)
      assert switched["catalog_model"] == "gpt-6.1-terra"
      assert switched["reasoning_effort"] == "low"
      assert switched["platform_override_from"] == "gpt-6.1-sol"
      assert switched["catalog_tenant"] == sol_llm["catalog_tenant"]
      assert switched["handover"] == %{"enabled" => true}

      # Dispatched, a platform key serves gpt-6.1-terra, settled as the Tenant's record says.
      test = self()
      admitted = Map.put(switched, "platform_admit", fn -> :ok end)

      assert {:ok, meta} =
               AccountPool.dispatch(admitted, fn opts ->
                 send(test, {:sent_model, opts["model"]})
                 {:ok, %{}}
               end)

      assert_received {:sent_model, "gpt-6.1-terra"}
      assert meta["funding"] == %{"scope" => "platform", "billing" => billing}

      assert %{credential_scope: "platform", settlement: ^billing} =
               SalixAgent.LLMMetering.served_by(%{}, meta)

      # Where policy forbids gpt-6.1-terra, the platform route stays as it was.
      ports = SystemsRuntime.fetch_env(:salix_agent, :agent_management_ports)
      SystemsRuntime.put_env(:salix_agent, :agent_management_ports, DenyTerraPorts)
      assert LlmResolver.apply_voice_cua_model(sol_llm, router_record, cua_ctx) == sol_llm

      case ports do
        {:ok, mod} -> SystemsRuntime.put_env(:salix_agent, :agent_management_ports, mod)
        :error -> SystemsRuntime.delete_env(:salix_agent, :agent_management_ports)
      end

      # The record no longer names the model it stood in for: no platform key serves, nor settles.
      {:ok, _} =
        PlatformRouter.put(tenant, %{
          "model" => "gpt-6-sol",
          "reasoning_effort" => "medium",
          "billing" => billing
        })

      refute match?(
               {:ok, %{"funding" => %{"scope" => "platform"}}},
               AccountPool.dispatch(admitted, fn _opts -> {:ok, %{}} end)
             )
    end
  end

  test "apply_voice_cua_model respects explicit session model on build_round_config context", %{
    platform: platform,
    router_record: router_record
  } do
    {:ok, _} = add_api_key(platform, "openai", "sk-platform-terra-0123456789")
    baseline = %{"model" => "gpt-6-sol", "reasoning_effort" => "medium"}

    explicit_ctx = %{
      model: %{"kind" => "catalog", "model" => "gpt-6-sol"},
      trusted_origins: [
        %{"provider" => "voice", "provider_context" => %{"voice_cua_mode" => true}}
      ]
    }

    assert LlmResolver.apply_voice_cua_model(baseline, router_record, explicit_ctx) == baseline
  end

  test "honors organization allowed_models policy and effort restrictions", %{
    platform: platform,
    tenant: tenant,
    scope: scope
  } do
    {:ok, _} = add_api_key(platform, "openai", "sk-platform-terra-0123456789")
    add_codex_subscription(tenant)

    SystemsRuntime.put_env(:salix_agent, :agent_management_ports, DenyTerraPorts)
    assert VoiceCuaModel.resolve_choice(scope, "worker") == nil
    assert VoiceCuaModel.resolve_choice(scope, "router") == nil

    SystemsRuntime.put_env(:salix_agent, :agent_management_ports, HighOnlyTerraPorts)
    assert VoiceCuaModel.resolve_choice(scope, "worker") == nil

    # Choices pinned to a specific profile_id must not authorize unpinned subscription or platform key.
    SystemsRuntime.put_env(:salix_agent, :agent_management_ports, PinnedProfileOnlyPorts)
    assert VoiceCuaModel.resolve_choice(scope, "worker") == nil
    assert VoiceCuaModel.resolve_choice(scope, "router") == nil

    # Paid-only low + unpaid high must not be aggregated into an unpaid low authorization.
    SystemsRuntime.put_env(:salix_agent, :agent_management_ports, SplitPaidEffortPorts)
    assert VoiceCuaModel.resolve_choice(scope, "worker") == nil
    assert VoiceCuaModel.resolve_choice(scope, "router") == nil
  end

  test "router single-turn override uses gpt-6.1-terra low only on voice_cua_mode turns without mutating snapshot",
       %{platform: platform, tenant: tenant, group: group, router_record: router_record} do
    {:ok, _} = add_api_key(platform, "openai", "sk-platform-terra-0123456789")

    worker_record = Map.put(router_record, "role", "worker")

    baseline_llm = %{
      "model" => "gpt-6-sol",
      "reasoning_effort" => "medium",
      "handover" => %{"enabled" => true}
    }

    cua_ctx = %{
      trusted_origins: [
        %{
          "provider" => "voice",
          "provider_context" => %{"voice_cua_mode" => true}
        }
      ]
    }

    plain_voice_ctx = %{
      trusted_origins: [
        %{
          "provider" => "voice",
          "provider_context" => %{"voice_carrier" => "websocket"}
        }
      ]
    }

    chat_ctx = %{
      trusted_origins: [
        %{"provider" => "internal", "provider_context" => %{"voice_cua_mode" => true}}
      ]
    }

    # Positive: Router + voice_cua_mode overrides for this turn and preserves handover.
    overridden = LlmResolver.apply_voice_cua_model(baseline_llm, router_record, cua_ctx)
    assert overridden["model"] == "gpt-6.1-terra"
    assert overridden["reasoning_effort"] == "low"
    assert overridden["catalog_model"] == "gpt-6.1-terra"
    assert overridden["platform"] == true
    assert overridden["platform_only"] == true
    assert overridden["credential_scope"] == "platform"
    refute Map.has_key?(overridden, "protocol")
    assert overridden["handover"] == %{"enabled" => true}

    # Isolation: normal voice call, non-voice origin (even with forged flag), and worker role stay unchanged.
    assert LlmResolver.apply_voice_cua_model(baseline_llm, router_record, plain_voice_ctx) ==
             baseline_llm

    assert LlmResolver.apply_voice_cua_model(baseline_llm, router_record, chat_ctx) ==
             baseline_llm

    assert LlmResolver.apply_voice_cua_model(baseline_llm, worker_record, cua_ctx) == baseline_llm

    # Snapshot materialization keeps snapshot.llm_opts untouched for subsequent non-CUA turns.
    snapshot = %{
      provider_record: router_record,
      role: "router",
      runtime_config: %{tenant_id: tenant, group_id: group},
      llm_opts: baseline_llm,
      session_config: %{platform: "voice"}
    }

    assert {:ok, %{llm_opts: turn1}} =
             RoundConfig.materialize_round_snapshot(router_record["agent_id"], snapshot, cua_ctx)

    assert turn1["model"] == "gpt-6.1-terra"
    assert turn1["reasoning_effort"] == "low"
    assert snapshot.llm_opts == baseline_llm

    assert {:ok, %{llm_opts: turn2}} =
             RoundConfig.materialize_round_snapshot(
               router_record["agent_id"],
               snapshot,
               plain_voice_ctx
             )

    assert turn2 == baseline_llm

    # Fallback when org policy disallows gpt-6.1-terra.
    SystemsRuntime.put_env(:salix_agent, :agent_management_ports, DenyTerraPorts)

    assert {:ok, %{llm_opts: fallback_turn}} =
             RoundConfig.materialize_round_snapshot(router_record["agent_id"], snapshot, cua_ctx)

    assert fallback_turn == baseline_llm
  end

  defp clear_accounts(tenant_id) do
    SubscriptionStore.query("DELETE FROM subscription_accounts WHERE tenant_id=$1", [tenant_id])
  end

  defp add_api_key(tenant, source, api_key) do
    AccountPool.create(tenant, %{
      "credential_kind" => "provider_api_key",
      "source" => source,
      "api_key" => api_key
    })
  end

  defp add_codex_subscription(tenant, status \\ "ok") do
    id = SubscriptionStore.id()
    {:ok, cipher} = SubscriptionStore.seal(tenant, id, %{"access_token" => "sub-token"})

    {:ok, record} =
      SubscriptionStore.create(tenant, %{
        "id" => id,
        "credential" => "subscription",
        "source" => "codex",
        "email" => "lin@example.com",
        "disabled" => false,
        "status" => status,
        "credentials" => cipher,
        "prepared" => true,
        "expires_at" => DateTime.to_iso8601(DateTime.add(SystemsClock.utc_now(), 3600))
      })

    record
  end
end
