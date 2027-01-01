defmodule SalixAgent.LLMMeteringTest do
  use SystemsClock.Case, async: false

  use SalixAgent.TestSupport.Settle

  defmodule Impl do
    @behaviour SalixAgent.LLM

    @impl true
    def complete(_messages, _tools, %{return_error: true}) do
      SalixAgent.LLM.Error.transport("mock", :timeout)
    end

    def complete(_messages, _tools, %{missing_usage: true}), do: {:final, "ok"}

    def complete(_messages, _tools, %{"provider_quota" => true}) do
      SalixAgent.LLM.Error.http("openai_chat", 429, %{
        "error" => %{
          "code" => "insufficient_quota",
          "message" => "You exceeded your current quota"
        }
      })
    end

    def complete(_messages, _tools, %{"rejected_key" => true}) do
      SalixAgent.LLM.Error.http("anthropic", 401, %{
        "type" => "error",
        "error" => %{"type" => "authentication_error", "message" => "invalid x-api-key"}
      })
    end

    def complete(_messages, _tools, %{"gateway_credits" => true}) do
      SalixAgent.LLM.Error.http("anthropic", 402, %{
        "name" => "AiGatewayError",
        "internalCode" => 2021,
        "message" => "Insufficient wholesale credits."
      })
    end

    def complete(_messages, _tools, %{"model_gone" => true}) do
      SalixAgent.LLM.Error.http("gemini", 404, %{
        "error" => %{"code" => 404, "status" => "NOT_FOUND", "message" => "model not found"}
      })
    end

    def complete(_messages, _tools, %{"bad_request" => true}) do
      SalixAgent.LLM.Error.http("openai", 400, %{
        "error" => %{"type" => "invalid_request_error", "message" => "bad input"}
      })
    end

    def complete(_messages, _tools, _opts) do
      {:final, "ok", %{"usage" => %{"prompt_tokens" => 3}, "model" => "m"}}
    end

    @impl true
    def complete(_messages, _tools), do: {:final, "ok"}
  end

  defmodule MeteringFake do
    @behaviour SalixAgent.LLMMetering

    @impl true
    def before_llm_call(fact) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_agent, :metering_test_pid),
        {:meter_before, fact}
      )

      case SystemsRuntime.get_env(:salix_agent, :metering_test_before_fun) do
        fun when is_function(fun, 1) -> fun.(fact)
        _ -> :ok
      end
    end

    @impl true
    def after_llm_call(fact) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_agent, :metering_test_pid),
        {:meter_after, fact}
      )

      :ok
    end

    @impl true
    def admit_model(fact) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_agent, :metering_test_pid),
        {:meter_admit_model, fact}
      )

      SystemsRuntime.get_env(:salix_agent, :metering_test_admit_result, :ok)
    end
  end

  defmodule ModelLog do
    @moduledoc false
    def log(%{meta: %{event: "llm_model_not_found"} = meta}, %{config: %{owner: owner}}),
      do: SystemsRuntime.Proc.send(owner, {:model_not_found, Map.take(meta, [:model, :funding])})

    def log(_event, _config), do: :ok
  end

  defmodule RaisingMetering do
    @behaviour SalixAgent.LLMMetering

    @impl true
    def before_llm_call(_fact), do: raise("metering down")

    @impl true
    def after_llm_call(_fact), do: exit(:metering_down)
  end

  setup do
    prev_llm = SystemsRuntime.get_env(:salix_agent, :llm)
    prev_metering = SystemsRuntime.get_env(:salix_agent, :llm_metering_mod)
    prev_pid = SystemsRuntime.get_env(:salix_agent, :metering_test_pid)

    SystemsRuntime.put_env(:salix_agent, :llm, Impl)
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, MeteringFake)
    SystemsRuntime.put_env(:salix_agent, :metering_test_pid, SystemsRuntime.Proc.self())

    on_exit(fn ->
      restore(:llm, prev_llm)
      restore(:llm_metering_mod, prev_metering)
      restore(:metering_test_pid, prev_pid)
    end)
  end

  test "successful Responses without usage remains successful and meters missing usage" do
    assert {:final, "ok"} =
             SalixAgent.LLM.complete([], [], %{protocol: "responses", missing_usage: true})

    settle_receive({:meter_after, %{status: "ok", usage: %{"usage_reported" => false}}})
  end

  @tag :byok
  test "dispatch carries resolved credential scope into admission and usage" do
    assert {:final, "ok", _} =
             SalixAgent.LLM.complete([], [], %{
               "model" => "gpt-x",
               "credential_scope" => "tenant"
             })

    settle_receive({:meter_before, %{credential_scope: "tenant"}})
    settle_receive({:meter_after, %{credential_scope: "tenant", usage: %{"prompt_tokens" => 3}}})
  end

  @tag :byok
  test "an exhausted provider account the member funds stops as a billing failure" do
    # Round dispatches with metering disabled and without a billing context:
    # the tenant-scoped route alone identifies the member's own key.
    opts = %{"model" => "gpt-x", "provider_quota" => true, "credential_scope" => "tenant"}

    for opts <- [opts, Map.put(opts, "metering_disabled", true)] do
      assert {:error,
              %{
                "error_class" => "billing_unavailable",
                "reason" => "provider_quota_exhausted",
                "retryable" => false,
                "status" => 429
              }} = SalixAgent.LLM.complete([], [], opts)
    end
  end

  # Staging 2026-10-02: once the AI Gateway's prepaid credits ran out, every
  # platform-funded Anthropic call got this 402. The Worker showed a connection
  # failure that asked for another send, which could not succeed. OpenAI's
  # `429 insufficient_quota` reports the same exhausted account.
  test "an exhausted platform provider account stops as an unavailable model" do
    for scope <- [nil, "platform"],
        {failure, status} <- [{"gateway_credits", 402}, {"provider_quota", 429}] do
      assert {:error,
              %{
                "error_class" => "billing_unavailable",
                "reason" => "model_unavailable",
                "retryable" => false,
                "status" => ^status
              }} =
               SalixAgent.LLM.complete([], [], %{
                 "model" => "claude-x",
                 failure => true,
                 "credential_scope" => scope,
                 "metering_disabled" => true
               })
    end
  end

  # Production 2026-11-12: the platform's Claude API account ran out of
  # credits and every member on the Comma model stopped, with no alert. Each
  # refusal of a platform-funded account is now counted for the
  # `platform_model_account_failed` alert; a member's own account is not.
  test "a refused platform provider account is counted for the operator alert" do
    owner = SystemsRuntime.Proc.self()
    id = {__MODULE__, SystemsRuntime.Proc.make_ref()}

    :ok =
      SystemsRuntime.Telemetry.attach(
        id,
        [:salix, :llm, :platform_account_failure],
        fn _event, _measurements, metadata, _ ->
          if SystemsRuntime.Proc.self() == owner,
            do: SystemsRuntime.Proc.send(owner, {:platform_account_failure, metadata})
        end,
        nil
      )

    on_exit(fn -> SystemsRuntime.Telemetry.detach(id) end)

    base = %{"model" => "claude-x", "metering_disabled" => true}

    assert {:error, %{"reason" => "model_unavailable"}} =
             SalixAgent.LLM.complete([], [], Map.put(base, "gateway_credits", true))

    assert_received {:platform_account_failure,
                     %{provider: "anthropic", reason: "quota_exhausted"}}

    assert {:error, %{"status" => 401}} =
             SalixAgent.LLM.complete([], [], Map.put(base, "rejected_key", true))

    assert_received {:platform_account_failure,
                     %{provider: "anthropic", reason: "credentials_rejected"}}

    assert {:error, %{"reason" => "provider_quota_exhausted"}} =
             SalixAgent.LLM.complete(
               [],
               [],
               base |> Map.put("gateway_credits", true) |> Map.put("credential_scope", "tenant")
             )

    assert {:error, _} = SalixAgent.LLM.complete([], [], Map.put(base, :return_error, true))

    refute_received {:platform_account_failure, _}
  end

  # Production 2026-12-01..07: the Gemini subscription route answered 404 for
  # 5,873 calls of six tenants and no alert fired. A "model not found" answer
  # on a route whose model list the product owns is now logged for the
  # `llm_model_not_found` alert; a model or endpoint a member set up is not.
  test "a model the provider no longer serves is logged for the operator alert" do
    :ok =
      :logger.add_handler(:model_not_found_test, ModelLog, %{
        config: %{owner: SystemsRuntime.Proc.self()}
      })

    on_exit(fn -> :logger.remove_handler(:model_not_found_test) end)

    gone = %{"model_gone" => true, "metering_disabled" => true}

    assert {:error, %{"status" => 404}} =
             SalixAgent.LLM.complete([], [], Map.put(gone, "model", "gemini-2.5-flash"))

    assert_received {:model_not_found, %{model: "gemini-2.5-flash", funding: "platform"}}

    # A member's key with its own endpoint is theirs to fix, and a request
    # error says nothing about the model. Catalog routes:
    # `SalixAgent.CatalogRoundE2ETest`.
    own_key = Map.merge(gone, %{"model" => "gpt-5.5", "credential_scope" => "tenant"})
    assert {:error, %{"status" => 404}} = SalixAgent.LLM.complete([], [], own_key)

    assert {:error, %{"status" => 400}} =
             SalixAgent.LLM.complete([], [], %{
               "model" => "gpt-5.5",
               "bad_request" => true,
               "metering_disabled" => true
             })

    refute_received {:model_not_found, _}
  end

  test "generic LLM dispatch meters non-Round call sites" do
    assert {:final, "ok", _meta} =
             SalixAgent.LLM.complete([], [], %{
               model: "gpt-5.5",
               entrypoint: "js_analyze",
               actor_type: "system"
             })

    settle_receive(
      {:meter_before,
       %{
         entrypoint: "js_analyze",
         actor_type: "system",
         model: "gpt-5.5",
         provider: "openai",
         app_revision: app_revision
       }}
    )

    assert is_binary(app_revision)
    assert app_revision != ""

    settle_receive(
      {:meter_after,
       %{
         status: "ok",
         usage: %{"prompt_tokens" => 3},
         provider_model: "m",
         provider: "openai",
         app_revision: ^app_revision
       }}
    )
  end

  test "only the configured tenant route marks subscription usage exempt" do
    tenant = SalixStore.Ids.new_tenant_id()

    {:ok, config} =
      SalixAgent.AccountPool.resolve_config(
        %{"account_pool" => "codex", "model" => "gpt-5"},
        tenant
      )

    id = SalixAgent.SubscriptionStore.id()

    {:ok, encrypted} =
      SalixAgent.SubscriptionStore.seal(tenant, id, %{"access_token" => "synthetic"})

    {:ok, _} =
      SalixAgent.SubscriptionStore.create(tenant, %{
        "id" => id,
        "credential" => "subscription",
        "source" => "codex",
        "disabled" => false,
        "status" => "ok",
        "prepared" => true,
        "credentials" => encrypted
      })

    assert {:final, "ok", _} = SalixAgent.LLM.complete([], [], config)
    settle_receive({:meter_before, %{tenant_account_pool: true}})
    settle_receive({:meter_after, %{tenant_account_pool: true, usage: %{"prompt_tokens" => 3}}})

    assert {:final, "ok", _} =
             SalixAgent.LLM.complete([], [], Map.put(config, "base_url", "https://other.invalid"))

    settle_receive({:meter_before, %{tenant_account_pool: false}})
  end

  test "generic LLM dispatch meters structured provider errors as errors" do
    assert {:error, meta} =
             SalixAgent.LLM.complete([], [], %{
               return_error: true,
               model: "gpt-5.5",
               entrypoint: "js_analyze"
             })

    assert meta["category"] == "transport_error"

    settle_receive({:meter_before, %{entrypoint: "js_analyze", model: "gpt-5.5"}})

    settle_receive(
      {:meter_after,
       %{
         status: "error",
         response_kind: :error,
         usage: %{},
         llm_error: %{"category" => "transport_error", "provider" => "mock"}
       }}
    )
  end

  test "generic LLM dispatch emits a distinct request id for each metered call" do
    assert {:final, "ok", _meta} = SalixAgent.LLM.complete([], [], %{model: "gpt-5.5"})
    assert {:final, "ok", _meta} = SalixAgent.LLM.complete([], [], %{model: "gpt-5.5"})

    settle_receive({:meter_before, %{request_id: first_request_id}})
    settle_receive({:meter_after, %{request_id: ^first_request_id}})
    settle_receive({:meter_before, %{request_id: second_request_id}})
    settle_receive({:meter_after, %{request_id: ^second_request_id}})
    assert is_binary(first_request_id)
    assert is_binary(second_request_id)
    assert first_request_id != second_request_id
  end

  test "Round can disable generic dispatch metering to avoid duplicate facts" do
    assert {:final, "ok", _meta} = SalixAgent.LLM.complete([], [], %{metering_disabled: true})
    refute_received {:meter_before, _}
    refute_received {:meter_after, _}
  end

  test "before-call metering failures block provider dispatch" do
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, RaisingMetering)

    assert {:error, {:billing_unavailable, decision}} =
             SalixAgent.LLM.complete([], [], %{model: "m"})

    refute decision.allowed?
    assert decision.reason == "fee_control_error"
  end

  test "platform_record_only skips attaching deduct platform_admit on deduct platform Router" do
    alias SalixAgent.{AccountPool, ModelChoice, PlatformRouter}
    alias SalixAgent.SubscriptionStore, as: Store

    tenant = SalixStore.Ids.new_tenant_id()
    platform = AccountPool.platform_tenant()

    on_exit(fn ->
      Store.query("DELETE FROM subscription_accounts WHERE tenant_id=$1", [platform])
      PlatformRouter.delete(tenant)
    end)

    {:ok, _} =
      AccountPool.create(platform, %{
        "credential_kind" => "provider_api_key",
        "source" => "openrouter",
        "api_key" => "sk-or-v1-platform-meter-0000"
      })

    {:ok, _} = PlatformRouter.put(tenant, %{"model" => "gpt-5.6-sol", "billing" => "deduct"})

    {:ok, record} =
      ModelChoice.record(
        %{"kind" => "catalog", "model" => "gpt-5.6-sol", "platform" => true},
        tenant
      )

    {:ok, base_route} = ModelChoice.llm_config(record)

    restricted =
      base_route
      |> Map.put("settlement", "record")
      |> Map.put("platform_record_only", true)

    assert {:error,
            %{
              "error_class" => "billing_unavailable",
              "reason" => "platform_deduct_route",
              "retryable" => false
            }} = SalixAgent.LLM.complete([], [], restricted)

    settle_receive({:meter_before, %{settlement: "record"}})
    settle_receive({:meter_after, %{status: "error", settlement: "record"}})
    refute_received {:meter_before, %{settlement: "deduct"}}

    # Direct callback check: platform_record_only_admit_fun runs admit_model for "record" and rejects "deduct".
    admit_fun = SalixAgent.LLM.platform_record_only_admit_fun(%{model: "gpt-5.6-sol"})
    assert {:error, %{reason: "platform_deduct_route", retryable: false}} = admit_fun.("deduct")
    refute_received {:meter_before, %{settlement: "deduct"}}
    assert :ok = admit_fun.("record")
    assert_received {:meter_admit_model, %{settlement: "record"}}

    # On a record platform Router, LLM.complete attaches the record hosted-model allowance check and honors refusals.
    {:ok, _} = PlatformRouter.put(tenant, %{"model" => "gpt-5.6-sol", "billing" => "record"})
    assert {:final, "ok", _} = SalixAgent.LLM.complete([], [], restricted)
    settle_receive({:meter_before, %{settlement: "record"}})
    settle_receive({:meter_admit_model, %{settlement: "record"}})
    settle_receive({:meter_after, %{status: "ok", settlement: "record"}})

    prev_admit = SystemsRuntime.get_env(:salix_agent, :metering_test_admit_result)
    on_exit(fn -> restore(:metering_test_admit_result, prev_admit) end)

    SystemsRuntime.put_env(
      :salix_agent,
      :metering_test_admit_result,
      {:error, {:billing_unavailable, %{reason: "model_not_in_plan"}}}
    )

    assert {:error, %{"error_class" => "billing_unavailable", "reason" => "model_not_in_plan"}} =
             SalixAgent.LLM.complete([], [], restricted)

    settle_receive({:meter_before, %{settlement: "record"}})
    settle_receive({:meter_admit_model, %{settlement: "record"}})
    settle_receive({:meter_after, %{status: "error", settlement: "record"}})

    # Control: without platform_record_only on deduct, the second deduct platform_admit call runs.
    {:ok, _} = PlatformRouter.put(tenant, %{"model" => "gpt-5.6-sol", "billing" => "deduct"})
    unrestricted = Map.put(base_route, "settlement", "record")
    assert {:final, "ok", _} = SalixAgent.LLM.complete([], [], unrestricted)
    settle_receive({:meter_before, %{settlement: "record"}})
    settle_receive({:meter_before, %{settlement: "deduct"}})
    settle_receive({:meter_after, %{status: "ok", settlement: "deduct"}})
  end

  test "require_free_router_exemption enforces free_router_model on direct routes and rejects placeholder :ok, non-exempt allow, explicit settlement, and metering_disabled" do
    prev_before = SystemsRuntime.get_env(:salix_agent, :metering_test_before_fun)
    on_exit(fn -> restore(:metering_test_before_fun, prev_before) end)

    direct = %{"model" => "deepseek-flash", "require_free_router_exemption" => true}

    # Bare :ok (missing billing owner / noop) MUST fail closed with 0 provider calls.
    SystemsRuntime.put_env(:salix_agent, :metering_test_before_fun, fn _fact -> :ok end)

    assert {:error,
            {:billing_unavailable, %{allowed?: false, reason: "free_router_exemption_required"}}} =
             SalixAgent.LLM.complete([], [], direct)

    settle_receive({:meter_before, %{model: "deepseek-flash"}})
    refute_received {:meter_after, _}

    # Allowed without billing_exemption: "free_router_model" (paid credits available) MUST fail closed.
    SystemsRuntime.put_env(:salix_agent, :metering_test_before_fun, fn _fact ->
      {:ok, %{allowed?: true}}
    end)

    assert {:error,
            {:billing_unavailable, %{allowed?: false, reason: "free_router_exemption_required"}}} =
             SalixAgent.LLM.complete([], [], direct)

    settle_receive({:meter_before, %{model: "deepseek-flash"}})
    refute_received {:meter_after, _}

    # Explicit settlement ("deduct" or "record"), platform_record_only, or metering_disabled MUST fail closed before before_llm_call.
    for extra <- [
          %{"settlement" => "deduct"},
          %{"settlement" => "record"},
          %{"platform_record_only" => true},
          %{"metering_disabled" => true}
        ] do
      assert {:error,
              {:billing_unavailable, %{allowed?: false, reason: "free_router_exemption_required"}}} =
               SalixAgent.LLM.complete([], [], Map.merge(direct, extra))

      refute_received {:meter_before, _}
      refute_received {:meter_after, _}
    end

    # Only {:ok, %{allowed?: true, billing_exemption: "free_router_model"}} succeeds.
    SystemsRuntime.put_env(:salix_agent, :metering_test_before_fun, fn _fact ->
      {:ok, %{allowed?: true, billing_exemption: "free_router_model"}}
    end)

    assert {:final, "ok", _} = SalixAgent.LLM.complete([], [], direct)
    settle_receive({:meter_before, %{model: "deepseek-flash"}})
    settle_receive({:meter_after, %{status: "ok", billing_exemption: "free_router_model"}})
  end

  test "require_free_router_exemption enforces free_router_model in platform_only admit gate without premature rejection before the gate" do
    alias SalixAgent.{AccountPool, ModelChoice, PlatformRouter}
    alias SalixAgent.SubscriptionStore, as: Store

    platform = AccountPool.platform_tenant()
    tenant = SalixStore.Ids.new_tenant_id()
    prev_before = SystemsRuntime.get_env(:salix_agent, :metering_test_before_fun)

    on_exit(fn ->
      Store.query("DELETE FROM subscription_accounts WHERE tenant_id=$1", [platform])
      PlatformRouter.delete(tenant)
      restore(:metering_test_before_fun, prev_before)
    end)

    {:ok, _} =
      AccountPool.create(platform, %{
        "credential_kind" => "provider_api_key",
        "source" => "openrouter",
        "api_key" => "sk-or-v1-platform-free-gate-0000"
      })

    {:ok, record} =
      ModelChoice.record(
        %{"kind" => "platform", "tier" => "router", "model" => "deepseek-v4.1-flash"},
        tenant
      )

    {:ok, base_route} = ModelChoice.llm_config(record)
    assert AccountPool.platform_only_route?(base_route)

    locked = Map.put(base_route, "require_free_router_exemption", true)

    # Outer returns placeholder :ok, gate returns free_router_model -> NOT rejected before gate, succeeds!
    SystemsRuntime.put_env(:salix_agent, :metering_test_before_fun, fn fact ->
      if is_binary(fact[:source_key]) and String.ends_with?(fact[:source_key], ":platform") do
        {:ok, %{allowed?: true, billing_exemption: "free_router_model"}}
      else
        :ok
      end
    end)

    assert {:final, "ok", _} = SalixAgent.LLM.complete([], [], locked)
    settle_receive({:meter_before, %{platform_route: true}})
    settle_receive({:meter_before, %{source_key: _}})
    settle_receive({:meter_after, %{status: "ok", billing_exemption: "free_router_model"}})

    # Gate returns bare :ok or non-exempt {:ok, %{allowed?: true}} -> fails closed with 0 provider calls!
    for gate_res <- [:ok, {:ok, %{allowed?: true}}] do
      SystemsRuntime.put_env(:salix_agent, :metering_test_before_fun, fn fact ->
        if is_binary(fact[:source_key]) and String.ends_with?(fact[:source_key], ":platform") do
          gate_res
        else
          {:ok, %{allowed?: true, billing_exemption: "free_router_model"}}
        end
      end)

      assert {:error,
              %{
                "error_class" => "billing_unavailable",
                "reason" => "free_router_exemption_required"
              }} = SalixAgent.LLM.complete([], [], locked)

      settle_receive({:meter_before, %{platform_route: true}})
      settle_receive({:meter_before, %{source_key: _}})
      settle_receive({:meter_after, %{status: "error"}})
    end

    # Direct callback check: rejects "record" and "deduct" even when passed explicitly.
    admit =
      SalixAgent.LLM.free_router_only_admit_fun(%{
        model: "deepseek-v4.1-flash",
        billing_context: %{}
      })

    assert {:error, %{allowed?: false, reason: "free_router_exemption_required"}} =
             admit.("record")

    assert {:error, %{allowed?: false, reason: "free_router_exemption_required"}} =
             admit.("deduct")

    # Non-platform_only PlatformRouter route rejects require_free_router_exemption immediately.
    {:ok, _} =
      PlatformRouter.put(tenant, %{"model" => "deepseek-v4.1-flash", "billing" => "record"})

    {:ok, pr_record} =
      ModelChoice.record(
        %{"kind" => "catalog", "model" => "deepseek-v4.1-flash", "platform" => true},
        tenant
      )

    {:ok, pr_route} = ModelChoice.llm_config(pr_record)

    assert {:error,
            {:billing_unavailable, %{allowed?: false, reason: "free_router_exemption_required"}}} =
             SalixAgent.LLM.complete(
               [],
               [],
               Map.put(pr_route, "require_free_router_exemption", true)
             )
  end

  test "LLM.Error.account_provider_error distinguishes subscription rate limits, cooling, and refresh failures from tenant API key and platform errors" do
    {:ok, "subscription_rate_limited", 120_000} =
      SalixAgent.LLM.Error.account_provider_error(%{
        "status" => 429,
        "retry_after_ms" => 120_000,
        "funding" => %{"source" => "claude"}
      })

    {:ok, "rate_limited", 120_000} =
      SalixAgent.LLM.Error.account_provider_error(%{
        "status" => 429,
        "retry_after_ms" => 120_000,
        "funding" => %{"source" => "anthropic", "profile_id" => "key_1"}
      })

    # Identical 503 bodies across subscription pool, tenant API key, and platform funding paths:
    # ONLY subscription pool funding classifies as subscription cooling / refresh failure.
    for {body, retry_after_ms, expected_sub_reason} <- [
          {"subscription accounts unavailable", 120_000, "subscription_accounts_cooling"},
          {"subscription accounts unavailable", nil, "subscription_accounts_unavailable"},
          {"subscription refresh temporarily unavailable", 5_000,
           "subscription_refresh_unavailable"}
        ] do
      base =
        %{"status" => 503, "body" => body}
        |> then(
          &if(is_nil(retry_after_ms), do: &1, else: Map.put(&1, "retry_after_ms", retry_after_ms))
        )

      assert {:ok, ^expected_sub_reason, ^retry_after_ms} =
               SalixAgent.LLM.Error.account_provider_error(
                 Map.put(base, "funding", %{"source" => "claude"})
               )

      for non_subscription_funding <- [
            %{"source" => "anthropic", "profile_id" => "key_1"},
            %{"source" => "claude", "profile_id" => "key_pinned"},
            %{"source" => "openai", "profile_id" => "key_2"},
            %{"source" => "platform"},
            %{"scope" => "platform"},
            :api_key,
            :platform
          ] do
        assert :none ==
                 SalixAgent.LLM.Error.account_provider_error(
                   Map.put(base, "funding", non_subscription_funding)
                 )
      end
    end
  end

  defp restore(key, nil), do: SystemsRuntime.delete_env(:salix_agent, key)
  defp restore(key, value), do: SystemsRuntime.put_env(:salix_agent, key, value)
end
