defmodule SalixWeb.PlatformRouterProxyBillingTest do
  @moduledoc """
  `SalixWeb.LLMProxy` on a platform Router's route (`SalixAgent.PlatformRouter`)
  and on other routes: the fee check fails closed, a `deduct` route asks it
  again before a platform key serves, and the meter record follows what served
  the call. A Req adapter answers in place of the network and counts each
  provider call.
  """
  use SystemsClock.Case, async: false

  alias SalixAgent.{AccountPool, ModelChoice, PlatformRouter}
  alias SalixWeb.LLMProxy

  @model "gpt-5.5"
  @owner %{
    "billing_account_id" => "ba_platform_router_test",
    "surface" => "bridge",
    "product_owner_type" => "organization",
    "product_owner_id" => "org_platform_router_test",
    "charge_policy" => "platform_paid"
  }

  defmodule Metering do
    @moduledoc false
    @behaviour SalixAgent.LLMMetering

    # `:before` answers the check before dispatch, `:deduct` the check
    # before a platform key of a `deduct` route. `:raise` raises.
    @impl true
    def before_llm_call(fact) do
      notify({:meter_before, fact})
      key = if fact[:settlement] == "deduct", do: :deduct, else: :before

      case SystemsRuntime.PersistentTerm.get({__MODULE__, key}, :ok) do
        :raise -> raise "fee control down"
        result -> result
      end
    end

    @impl true
    def after_llm_call(fact) do
      notify({:meter_after, fact})
      :ok
    end

    def notify(message) do
      case SystemsRuntime.PersistentTerm.get({__MODULE__, :test}, nil) do
        nil -> :ok
        pid -> SystemsRuntime.Proc.send(pid, message)
      end
    end
  end

  setup do
    previous =
      for {app, key} <- [{:salix_agent, :llm_metering_mod}, {:req, :default_options}],
          do: {app, key, SystemsRuntime.fetch_env(app, key)}

    platform = AccountPool.platform_tenant()
    {:ok, tenant} = Salix.Control.Tenants.create(%{"name" => "Platform Router billing"})
    tenant = tenant["tenant_id"]

    on_exit(fn ->
      SalixAgent.SubscriptionStore.query(
        "DELETE FROM subscription_accounts WHERE tenant_id = ANY($1)",
        [[platform, tenant]]
      )

      PlatformRouter.delete(tenant)

      for term <- [:before, :deduct, :test, :calls],
          do: SystemsRuntime.PersistentTerm.erase({Metering, term})

      for {app, key, value} <- previous do
        case value do
          {:ok, value} -> SystemsRuntime.put_env(app, key, value)
          :error -> SystemsRuntime.delete_env(app, key)
        end
      end
    end)

    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, Metering)
    SystemsRuntime.PersistentTerm.put({Metering, :test}, SystemsRuntime.Proc.self())
    {:ok, calls} = Agent.start_link(fn -> [] end)
    SystemsRuntime.PersistentTerm.put({Metering, :calls}, calls)
    Req.default_options(adapter: &provider/1, retry: false)

    {:ok, _} = key(platform, "openrouter", "sk-or-v1-platform-billing-0000")
    {:ok, tenant: tenant}
  end

  describe "LLMProxy" do
    test "deduct: the platform key serves and spends the pool", %{tenant: tenant} do
      agent = platform_router!(tenant, "deduct")

      assert {:ok, resp} = LLMProxy.complete(agent, marked_route(tenant), request())
      refute Map.has_key?(resp, "funding")
      assert provider_calls() == ["openrouter.ai"]

      assert_received {:meter_after,
                       %{status: "ok", settlement: "deduct", credential_scope: "platform"}}
    end

    test "deduct: an empty pool is a billing refusal and no provider is called", %{
      tenant: tenant
    } do
      agent = platform_router!(tenant, "deduct")
      refuse_deduct()

      assert {:error, {:billing_unavailable, error}} =
               LLMProxy.complete(agent, marked_route(tenant), request())

      assert error["reason"] == "insufficient_credits"
      assert provider_calls() == []
    end

    test "record: the call meters a 0-charge record", %{tenant: tenant} do
      agent = platform_router!(tenant, "record")

      assert {:ok, _resp} = LLMProxy.complete(agent, marked_route(tenant), request())

      assert_received {:meter_after,
                       %{status: "ok", settlement: "record", credential_scope: "platform"}}
    end

    test "a fallback to the tenant's own key does not spend the pool", %{tenant: tenant} do
      {:ok, _} = key(tenant, "openai", "sk-proj-tenant-billing-0123456789")
      agent = platform_router!(tenant, "deduct", allow_paid: true)
      refuse_deduct()

      assert {:ok, _resp} =
               LLMProxy.complete(agent, marked_route(tenant, allow_paid: true), request())

      assert provider_calls() == ["api.openai.com"]
      assert_received {:meter_after, %{status: "ok"} = fact}
      refute Map.has_key?(fact, :settlement)
    end

    test "a failed fee check is a distinct error and no provider is called", %{tenant: tenant} do
      agent = platform_router!(tenant, "deduct")
      SystemsRuntime.PersistentTerm.put({Metering, :before}, :raise)

      assert {:error, {:billing_check_unavailable, _reason}} =
               LLMProxy.complete(agent, marked_route(tenant), request())

      assert provider_calls() == []
      refute_received {:meter_after, _}
    end

    test "a platform-paid call without a billing owner is refused before the fee check", %{
      tenant: tenant
    } do
      agent = platform_router!(tenant, "record", owner: nil)

      assert {:error, :billing_owner_missing} =
               LLMProxy.complete(agent, marked_route(tenant), request())

      assert {:error, :billing_owner_missing} =
               LLMProxy.complete(agent, platform_llm(), request())

      assert provider_calls() == []
      refute_received {:meter_before, _}
    end

    test "a call on the tenant's own key goes on when the fee check fails", %{tenant: tenant} do
      {:ok, _} = key(tenant, "openai", "sk-proj-tenant-billing-0123456789")
      agent = agent!(tenant, "worker", nil)
      SystemsRuntime.PersistentTerm.put({Metering, :before}, :raise)

      {:ok, route} =
        AccountPool.resolve_config(
          %{"catalog_model" => @model, "allow_paid" => true, "credential_scope" => "tenant"},
          tenant
        )

      assert {:ok, _resp} = LLMProxy.complete(agent, route, request())
      assert provider_calls() == ["api.openai.com"]
    end

    test "the decision's authorized_at and binding_version reach the meter record", %{
      tenant: tenant
    } do
      agent = agent!(tenant, "worker", @owner)

      SystemsRuntime.PersistentTerm.put(
        {Metering, :before},
        {:ok, %{allowed?: true, authorized_at: 1_765_000_000_000, binding_version: 7}}
      )

      assert {:ok, _resp} = LLMProxy.complete(agent, platform_llm(), request())

      assert_received {:meter_after,
                       %{status: "ok", authorized_at: 1_765_000_000_000, binding_version: 7}}
    end
  end

  # ---- fixtures ----

  defp key(tenant, source, api_key) do
    AccountPool.create(tenant, %{
      "credential_kind" => "provider_api_key",
      "source" => source,
      "api_key" => api_key
    })
  end

  defp agent!(tenant, role, owner) do
    attrs = %{"name" => "Billing #{role}"}
    attrs = if owner, do: Map.put(attrs, "billing_owner", owner), else: attrs
    {:ok, group} = Salix.Control.Groups.create(attrs, tenant)

    {:ok, agent} =
      SalixAgent.Control.create(%{"group_id" => group["group_id"], "role" => role}, tenant)

    if role == "router" do
      {:ok, _} =
        Salix.Control.Groups.update(group["group_id"], %{"router_agent_id" => agent["agent_id"]})
    end

    agent["agent_id"]
  end

  # A Router that holds the platform Router's marked choice.
  defp platform_router!(tenant, billing, opts \\ []) do
    {:ok, _} =
      PlatformRouter.put(tenant, %{
        "model" => @model,
        "billing" => billing,
        "allow_paid" => Keyword.get(opts, :allow_paid, false)
      })

    agent = agent!(tenant, "router", Keyword.get(opts, :owner, @owner))
    {:ok, _} = PlatformRouter.apply(tenant)
    {:ok, llm} = SalixAgent.AgentModel.resolve_llm_for_agent(agent)
    assert AccountPool.platform_route?(llm)
    agent
  end

  defp marked_route(tenant, opts \\ []) do
    choice = %{"kind" => "catalog", "model" => @model, "platform" => true}
    choice = if opts[:allow_paid], do: Map.put(choice, "allow_paid", true), else: choice
    {:ok, record} = ModelChoice.record(choice, tenant)
    {:ok, route} = ModelChoice.llm_config(record)
    route
  end

  defp platform_llm do
    %{
      "base_url" => "https://platform-llm.example.test/v1",
      "api_key" => "sk-platform-direct",
      "model" => "platform-model",
      "credential_scope" => "platform"
    }
  end

  defp request, do: %{"messages" => [%{"role" => "user", "content" => "hi"}]}

  defp refuse_deduct do
    SystemsRuntime.PersistentTerm.put(
      {Metering, :deduct},
      {:error, {:billing_unavailable, %{allowed?: false, reason: "insufficient_credits"}}}
    )
  end

  defp provider_calls do
    {Metering, :calls}
    |> SystemsRuntime.PersistentTerm.get()
    |> Agent.get(&Enum.reverse/1)
  end

  # Answers a completion with usage and a stream without usage.
  defp provider(request) do
    {Metering, :calls}
    |> SystemsRuntime.PersistentTerm.get()
    |> Agent.update(&[request.url.host | &1])

    if is_function(request.into, 2) do
      chunk =
        "data: " <>
          Jason.encode!(%{"choices" => [%{"index" => 0, "delta" => %{"content" => "hi"}}]}) <>
          "\n\ndata: [DONE]\n\n"

      response =
        Req.Response.new(
          status: 200,
          body: "",
          headers: %{"content-type" => ["text/event-stream"]}
        )

      {_, acc} = request.into.({:data, chunk}, {request, response})
      acc
    else
      body =
        if request.url.path =~ "responses" do
          %{
            "id" => "resp-proxy",
            "output" => [
              %{"type" => "message", "content" => [%{"type" => "output_text", "text" => "hi"}]}
            ],
            "usage" => %{"input_tokens" => 2, "output_tokens" => 1, "total_tokens" => 3}
          }
        else
          %{
            "id" => "resp-proxy",
            "object" => "chat.completion",
            "choices" => [
              %{
                "index" => 0,
                "message" => %{"role" => "assistant", "content" => "hi"},
                "finish_reason" => "stop"
              }
            ],
            "usage" => %{"prompt_tokens" => 2, "completion_tokens" => 1, "total_tokens" => 3}
          }
        end

      {request, Req.Response.new(status: 200, body: body)}
    end
  end
end
