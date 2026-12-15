defmodule SalixAgent.VoiceCuaModel do
  @moduledoc "Default `gpt-6.1-terra` (`low`) model resolution for QCC `voice_cua_mode` turns and computer-use Tasks."

  alias SalixAgent.AgentManagement.Ports
  alias SalixAgent.{AccountPool, AgentModel, ModelChoice, Models, PlatformModels}

  @model_id "gpt-6.1-terra"
  @reasoning_effort "low"

  def model_id, do: @model_id
  def reasoning_effort, do: @reasoning_effort

  @spec resolve_choice(map(), String.t()) :: map() | nil
  def resolve_choice(scope, tier \\ "worker")

  def resolve_choice(%{tenant_id: tenant_id, group_id: group_id} = scope, tier)
      when is_binary(tenant_id) and is_binary(group_id) and tier in ["worker", "router"] do
    with {:ok, model} <- Models.get(@model_id),
         true <- @reasoning_effort in List.wrap(model["efforts"]) do
      platform_choice(scope, model, tenant_id, tier) ||
        tenant_catalog_choice(scope, model, tenant_id)
    else
      _ -> nil
    end
  end

  def resolve_choice(_scope, _tier), do: nil

  @spec resolve_router_llm(map()) :: {:ok, map()} | :fallback
  def resolve_router_llm(
        %{"role" => "router", "tenant_id" => tenant_id, "group_id" => group_id} = record
      ) do
    with %{} = choice <- resolve_choice(%{tenant_id: tenant_id, group_id: group_id}, "router"),
         {:ok, llm} <- ModelChoice.resolve_llm(choice, tenant_id),
         true <- is_map(llm) do
      {:ok, AgentModel.with_handover(llm, record)}
    else
      _ -> :fallback
    end
  end

  def resolve_router_llm(_record), do: :fallback

  @doc """
  Whether a Router on the platform Router route may run a QCC turn as `gpt-6.1-terra` (`low`) on that same route,
  keeping its `record` or `deduct` settlement: the model takes `low`, the organization's policy allows it served by
  the platform, and a platform key serves it.
  """
  @spec platform_router_override_allowed?(map()) :: boolean()
  def platform_router_override_allowed?(%{"tenant_id" => tenant_id, "group_id" => group_id})
      when is_binary(tenant_id) and is_binary(group_id) do
    with {:ok, model} <- Models.get(@model_id),
         true <- @reasoning_effort in List.wrap(model["efforts"]),
         true <-
           allowed_by_policy?(%{tenant_id: tenant_id, group_id: group_id}, model, "platform"),
         {:ok, _key, _request, _protocol} <- AccountPool.platform_key(@model_id) do
      true
    else
      _ -> false
    end
  end

  def platform_router_override_allowed?(_record), do: false

  defp allowed_by_policy?(scope, model, served_by) do
    with {:ok, filter} when is_function(filter, 1) <- Ports.model_filter(scope),
         [%{"id" => @model_id} = allowed | _] <-
           filter.([Map.put(model, "served_by", served_by)]) do
      case allowed["choices"] do
        choices when is_list(choices) ->
          Enum.any?(choices, &choice_allows_qcc?/1)

        _ ->
          @reasoning_effort in List.wrap(allowed["efforts"]) and
            not (served_by == "subscription" and allowed["requires_allow_paid"] == true)
      end
    else
      _ -> false
    end
  end

  defp choice_allows_qcc?(%{} = choice) do
    choice["profile_id"] in [nil, ""] and
      choice["reasoning_effort"] in [nil, "", @reasoning_effort] and
      choice["allow_paid"] != true
  end

  defp choice_allows_qcc?(_choice), do: false

  defp platform_choice(scope, model, tenant_id, tier) do
    if tier in PlatformModels.agent_tiers() and allowed_by_policy?(scope, model, "platform") do
      choice = %{
        "kind" => "platform",
        "tier" => tier,
        "model" => @model_id,
        "reasoning_effort" => @reasoning_effort
      }

      with {:ok, chosen} <- ModelChoice.choose(choice, tenant_id, platform_models: true),
           do: chosen,
           else: (_ -> nil)
    end
  end

  defp tenant_catalog_choice(scope, model, tenant_id) do
    if allowed_by_policy?(scope, model, "subscription") and
         AccountPool.dispatchable_catalog?(tenant_id, @model_id, false) do
      choice = %{
        "kind" => "catalog",
        "model" => @model_id,
        "reasoning_effort" => @reasoning_effort
      }

      with {:ok, chosen} <- ModelChoice.choose(choice, tenant_id, served: true),
           do: chosen,
           else: (_ -> nil)
    end
  end
end
