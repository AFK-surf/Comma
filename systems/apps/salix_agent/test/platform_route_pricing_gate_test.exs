defmodule SalixAgent.PlatformRoutePricingGateTest do
  use SystemsClock.Case, async: false

  alias SalixAgent.{AccountPool, BillingAvailability, LLMMetering, ModelChoice, PlatformRouter}
  alias SalixAgent.SubscriptionStore, as: Store

  defmodule PricingCheckMetering do
    @behaviour SalixAgent.LLMMetering

    @impl true
    def before_llm_call(_fact), do: :ok

    @impl true
    def after_llm_call(_fact), do: :ok

    @impl true
    def check_route_pricing(route) do
      case SystemsRuntime.get_env(:salix_agent, :test_route_pricing_fun) do
        fun when is_function(fun, 1) -> fun.(route)
        _ -> :ok
      end
    end
  end

  setup do
    tenant = SalixStore.Ids.new_tenant_id()
    platform = AccountPool.platform_tenant()
    prev_mod = SystemsRuntime.get_env(:salix_agent, :llm_metering_mod)
    prev_fun = SystemsRuntime.get_env(:salix_agent, :test_route_pricing_fun)

    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, PricingCheckMetering)

    on_exit(fn ->
      Store.query("DELETE FROM subscription_accounts WHERE tenant_id=$1", [platform])
      PlatformRouter.delete(tenant)
      restore(:llm_metering_mod, prev_mod)
      restore(:test_route_pricing_fun, prev_fun)
    end)

    {:ok, tenant: tenant, platform: platform}
  end

  describe "BillingAvailability pricing reasons" do
    test "pricing_unavailable is a non-retryable denial without top-up wording" do
      error = BillingAvailability.error(%{reason: "pricing_unavailable"})
      assert error["error_class"] == "billing_unavailable"
      assert error["reason"] == "pricing_unavailable"
      assert error["retryable"] == false
      assert BillingAvailability.denied?(error)
      assert BillingAvailability.denied?({:billing_unavailable, %{reason: "pricing_unavailable"}})
      refute String.downcase(error["message"]) =~ "credit"
      refute String.downcase(error["message"]) =~ "add credits"

      guest_error = BillingAvailability.error(%{reason: "pricing_unavailable"}, guest?: true)
      assert guest_error["retryable"] == false
      refute String.downcase(guest_error["message"]) =~ "credit"
    end

    test "pricing_lookup_unavailable is retryable and not a hard denial" do
      error = BillingAvailability.error(%{reason: "pricing_lookup_unavailable"})
      assert error["error_class"] == "billing_unavailable"
      assert error["reason"] == "pricing_lookup_unavailable"
      assert error["retryable"] == true
      refute BillingAvailability.denied?(error)

      refute BillingAvailability.denied?(
               {:billing_unavailable, %{reason: "pricing_lookup_unavailable"}}
             )
    end
  end

  describe "AccountPool platform_attempts pricing filter" do
    test "skips higher-priority unpriced platform key and serves via lower-priority priced key",
         %{tenant: tenant, platform: platform} do
      # OpenAI higher priority (100), OpenRouter lower priority (10).
      {:ok, _} = key(platform, "openai", "sk-proj-unpriced-00000001", %{"priority" => 100})
      {:ok, _} = key(platform, "openrouter", "sk-or-v1-priced-00000001", %{"priority" => 10})

      SystemsRuntime.put_env(:salix_agent, :test_route_pricing_fun, fn
        %{provider: "openai"} ->
          {:error,
           {:billing_unavailable,
            %{reason: "pricing_unavailable", missing_components: ["input", "output"]}}}

        %{provider: "openrouter"} ->
          :ok
      end)

      route = platform_only_route(tenant, "gpt-5.6-sol")
      called_urls = :ets.new(:called_urls, [:bag, :public])

      assert {:ok, opts} =
               AccountPool.dispatch(route, fn attempt_opts ->
                 :ets.insert(called_urls, {attempt_opts["base_url"]})
                 {:ok, attempt_opts}
               end)

      assert opts["base_url"] == "https://openrouter.ai/api/v1"
      assert :ets.tab2list(called_urls) == [{"https://openrouter.ai/api/v1"}]
      :ets.delete(called_urls)
    end

    test "fails closed before any HTTP call when all platform keys are unpriced (platform_only)",
         %{tenant: tenant, platform: platform} do
      {:ok, _} = key(platform, "openai", "sk-proj-unpriced-00000002", %{"priority" => 100})

      SystemsRuntime.put_env(:salix_agent, :test_route_pricing_fun, fn _route ->
        {:error,
         {:billing_unavailable,
          %{reason: "pricing_unavailable", missing_components: ["input", "output"]}}}
      end)

      route = platform_only_route(tenant, "gpt-5.6-sol")

      assert {:error, error} =
               AccountPool.dispatch(route, fn _ ->
                 flunk("unpriced platform key must never be called")
               end)

      assert error["error_class"] == "billing_unavailable"
      assert error["reason"] == "pricing_unavailable"
      assert error["retryable"] == false
      assert BillingAvailability.denied?(error)
    end

    test "falls back to tenant profile when all platform keys are unpriced on PlatformRouter",
         %{tenant: tenant, platform: platform} do
      {:ok, _} = key(platform, "openai", "sk-proj-unpriced-00000003", %{"priority" => 100})
      {:ok, _} = key(tenant, "openrouter", "sk-or-v1-tenant-00000003")

      assert {:ok, _} =
               PlatformRouter.put(tenant, %{
                 "model" => "gpt-5.6-sol",
                 "billing" => "deduct",
                 "allow_paid" => true
               })

      SystemsRuntime.put_env(:salix_agent, :test_route_pricing_fun, fn _route ->
        {:error, {:billing_unavailable, %{reason: "pricing_unavailable"}}}
      end)

      route = marked_route(tenant, "gpt-5.6-sol")

      assert {:ok, opts} = AccountPool.dispatch(route, &{:ok, &1})
      assert opts["base_url"] == "https://openrouter.ai/api/v1"
      assert opts["funding"] == %{"scope" => "tenant", "billing" => "deduct"}
    end

    test "skips pricing filter for billing: record", %{tenant: tenant, platform: platform} do
      {:ok, _} = key(platform, "openai", "sk-proj-exempt-00000004")

      SystemsRuntime.put_env(:salix_agent, :test_route_pricing_fun, fn _route ->
        flunk("pricing check should be skipped for billing: record")
      end)

      assert {:ok, _} =
               PlatformRouter.put(tenant, %{"model" => "gpt-5.6-sol", "billing" => "record"})

      assert {:ok, opts} = AccountPool.dispatch(marked_route(tenant, "gpt-5.6-sol"), &{:ok, &1})
      assert opts["funding"] == %{"scope" => "platform", "billing" => "record"}
    end

    test "ignores caller-supplied platform_pricing_exempt option and still fails closed",
         %{tenant: tenant, platform: platform} do
      {:ok, _} = key(platform, "openai", "sk-proj-no-bypass-00000004")

      SystemsRuntime.put_env(:salix_agent, :test_route_pricing_fun, fn _route ->
        {:error,
         {:billing_unavailable,
          %{reason: "pricing_unavailable", missing_components: ["input", "output"]}}}
      end)

      for key_name <- [:platform_pricing_exempt, "platform_pricing_exempt"] do
        route =
          platform_only_route(tenant, "gpt-5.6-sol")
          |> Map.put(key_name, true)

        assert {:error, error} =
                 AccountPool.dispatch(route, fn _ ->
                   flunk("caller-supplied platform_pricing_exempt must not bypass pricing gate")
                 end)

        assert error["error_class"] == "billing_unavailable"
        assert error["reason"] == "pricing_unavailable"
        assert error["retryable"] == false
        assert BillingAvailability.denied?(error)
      end
    end

    test "transient pricing lookup failure returns retryable: true and denied?: false",
         %{tenant: tenant, platform: platform} do
      {:ok, _} = key(platform, "openai", "sk-proj-lookup-err-00000005")

      SystemsRuntime.put_env(:salix_agent, :test_route_pricing_fun, fn _route ->
        {:error, {:billing_unavailable, %{reason: "pricing_lookup_unavailable"}}}
      end)

      route = platform_only_route(tenant, "gpt-5.6-sol")

      assert {:error, error} =
               AccountPool.dispatch(route, fn _ ->
                 flunk("platform key must not be called when pricing lookup is unavailable")
               end)

      assert error["error_class"] == "billing_unavailable"
      assert error["reason"] == "pricing_lookup_unavailable"
      assert error["retryable"] == true
      refute BillingAvailability.denied?(error)
    end

    test "skips pricing filter with 0 checks when platform_admit returns free_router_model",
         %{tenant: tenant, platform: platform} do
      {:ok, _} = key(platform, "openai", "sk-proj-free-admit-00000006")

      calls = :counters.new(1, [])

      SystemsRuntime.put_env(:salix_agent, :test_route_pricing_fun, fn _route ->
        :counters.add(calls, 1, 1)
        {:error, {:billing_unavailable, %{reason: "pricing_unavailable"}}}
      end)

      route =
        platform_only_route(tenant, "gpt-5.6-sol")
        |> Map.put("platform_admit", fn _billing ->
          {:ok, %{allowed?: true, billing_exemption: "free_router_model"}}
        end)

      assert {:ok, opts} = AccountPool.dispatch(route, &{:ok, &1})
      assert opts["base_url"] == "https://api.openai.com/v1"
      refute Map.has_key?(opts, :route_identity)
      refute Map.has_key?(opts, "route_identity")
      assert :counters.get(calls, 1) == 0
    end

    test "skips pricing filter with 0 checks when platform_admit returns allowed_unlimited",
         %{tenant: tenant, platform: platform} do
      {:ok, _} = key(platform, "openai", "sk-proj-unlim-admit-00000007")

      calls = :counters.new(1, [])

      SystemsRuntime.put_env(:salix_agent, :test_route_pricing_fun, fn _route ->
        :counters.add(calls, 1, 1)
        {:error, {:billing_unavailable, %{reason: "pricing_unavailable"}}}
      end)

      route =
        platform_only_route(tenant, "gpt-5.6-sol")
        |> Map.put("platform_admit", fn _billing ->
          {:ok, %{allowed?: true, reason: "allowed_unlimited"}}
        end)

      assert {:ok, opts} = AccountPool.dispatch(route, &{:ok, &1})
      assert opts["base_url"] == "https://api.openai.com/v1"
      assert :counters.get(calls, 1) == 0
    end

    test "returns insufficient_credits with 0 pricing checks when platform_admit refuses",
         %{tenant: tenant, platform: platform} do
      {:ok, _} = key(platform, "openai", "sk-proj-insuff-admit-00000008")

      calls = :counters.new(1, [])

      SystemsRuntime.put_env(:salix_agent, :test_route_pricing_fun, fn _route ->
        :counters.add(calls, 1, 1)
        {:error, {:billing_unavailable, %{reason: "pricing_unavailable"}}}
      end)

      route =
        platform_only_route(tenant, "gpt-5.6-sol")
        |> Map.put("platform_admit", fn _billing ->
          {:error, %{reason: "insufficient_credits"}}
        end)

      assert {:error, error} =
               AccountPool.dispatch(route, fn _ ->
                 flunk("refused platform key must never be called")
               end)

      assert error["error_class"] == "billing_unavailable"
      assert error["reason"] == "insufficient_credits"
      assert error["retryable"] == false
      assert :counters.get(calls, 1) == 0
    end

    test "LLMMetering.check_platform_route_pricing returns :ok when impl does not export callback" do
      SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, SalixAgent.LLMMetering.Noop)
      assert :ok == LLMMetering.check_platform_route_pricing(%{provider: "openai", sku: "x"})
    end
  end

  defp key(tenant, source, api_key, extra \\ %{}) do
    AccountPool.create(
      tenant,
      Map.merge(
        %{"credential_kind" => "provider_api_key", "source" => source, "api_key" => api_key},
        extra
      )
    )
  end

  defp marked_route(tenant, model) do
    {:ok, record} =
      ModelChoice.record(%{"kind" => "catalog", "model" => model, "platform" => true}, tenant)

    {:ok, config} = ModelChoice.llm_config(record)
    Map.put(config, "platform_admit", fn _billing -> :ok end)
  end

  defp platform_only_route(tenant, model) do
    marked_route(tenant, model)
    |> Map.put("platform_only", true)
  end

  defp restore(key, nil), do: SystemsRuntime.delete_env(:salix_agent, key)
  defp restore(key, value), do: SystemsRuntime.put_env(:salix_agent, key, value)
end
