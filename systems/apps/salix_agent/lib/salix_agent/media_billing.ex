defmodule SalixAgent.MediaBilling do
  @moduledoc false

  alias SalixAgent.LLMMetering

  def acquire(ctx, config, kind, component, unit, quantity, timeout_ms) do
    if tenant_funded?(config) do
      {:ok, :exempt}
    else
      with {:ok, billing} <-
             LLMMetering.resolve_billing_context(ctx.agent_id, ctx[:billing_context], config),
           call when is_binary(call) and call != "" <- ctx[:tool_call_id],
           session when is_binary(session) and session != "" <- ctx[:session_id],
           module when is_atom(module) and not is_nil(module) <- adapter() do
        module.acquire(%{
          billing_account_id: billing["billing_account_id"],
          idempotency_key: Jason.encode!([ctx.agent_id, session, call]),
          resource_kind: kind,
          provider: config["provider"] || "legacy",
          sku: config["model"] || "",
          catalog_model:
            config["catalog_id"] || config["catalog_model"] ||
              get_in(config, ["provider_config", "catalog_model"]),
          component: component,
          meter_unit: unit,
          quantity: quantity,
          timeout_ms: timeout_ms
        })
      else
        {:error, _} = error -> error
        _ -> {:error, :media_billing_context_missing}
      end
    end
  end

  def submitted(:exempt, _provider_id), do: :ok
  def submitted(job, provider_id), do: adapter().mark_submitted(job, provider_id)

  def settle(:exempt, _quantity), do: :ok
  def settle(job, quantity), do: adapter().settle(job, quantity)

  def fail(:exempt), do: :ok
  def fail(job), do: adapter().fail(job)

  defp adapter, do: SystemsRuntime.get_env(:salix_agent, :media_billing_mod)

  def tenant_funded?(config) do
    LLMMetering.tenant_funded_route?(config) or
      match?(
        %{"provider_config" => %{"account_pool" => "codex"}, "account_pool_tenant" => tenant}
        when is_binary(tenant) and tenant != "",
        config
      )
  end
end
