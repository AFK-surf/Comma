defmodule Comma.Billing.RouterModels do
  @moduledoc "Comma-owned policy for free Router main-model calls."

  alias Comma.{Repo, Data.Workspace}

  @limit 100

  def get do
    case Ecto.Adapters.SQL.query(
           Repo,
           "SELECT models, revision FROM comma_billing_policy WHERE id = 1",
           [],
           timeout: 5_000
         ) do
      {:ok, %{rows: [[models, revision]]}} -> {:ok, %{models: models, revision: revision}}
      {:ok, _} -> {:error, :billing_policy_missing}
      {:error, _} -> {:error, :billing_policy_unavailable}
    end
  end

  def update(attrs) do
    with {:ok, models} <- normalize_models(attrs["models"]),
         revision when is_integer(revision) and revision >= 0 <- attrs["revision"] do
      Repo.transaction(fn ->
        %{rows: [[previous, current]]} =
          Ecto.Adapters.SQL.query!(
            Repo,
            "SELECT models, revision FROM comma_billing_policy WHERE id = 1 FOR UPDATE",
            []
          )

        if revision != current, do: Repo.rollback(:billing_policy_conflict)

        Ecto.Adapters.SQL.query!(
          Repo,
          "UPDATE comma_billing_policy SET models = $1, revision = revision + 1 WHERE id = 1",
          [models]
        )

        if command_id = attrs["admin_command_id"] do
          Ecto.Adapters.SQL.query!(
            Repo,
            "UPDATE comma_admin_audit_events SET evidence = $2 WHERE id = $1::uuid",
            [Ecto.UUID.dump!(command_id), %{"before" => previous, "after" => models}]
          )
        end

        %{models: models, revision: current + 1}
      end)
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_billing_policy}
    end
  end

  def normalize_models(models) when is_list(models) and length(models) <= @limit do
    if Enum.all?(models, fn
         %{"catalog_id" => id} -> match?({:ok, _}, SalixAgent.Models.get(id))
         %{"provider" => provider, "sku" => sku} -> bounded?(provider) and bounded?(sku)
         _ -> false
       end) do
      normalized =
        Enum.map(models, fn
          %{"catalog_id" => id} ->
            %{"catalog_id" => id}

          %{"provider" => provider, "sku" => sku} ->
            {provider, sku} = BillingCore.LLMMetering.model_key(provider, sku)
            %{"provider" => provider, "sku" => sku}
        end)

      {:ok,
       normalized |> Enum.uniq() |> Enum.sort_by(&{&1["catalog_id"], &1["provider"], &1["sku"]})}
    else
      {:error, :invalid_billing_policy}
    end
  end

  def normalize_models(_), do: {:error, :invalid_billing_policy}

  def free_call?(%{model_purpose: model_purpose, surface: "comma"} = fact)
      when model_purpose in [:agent_main, :proactive, :monoid_link_bot] do
    workspace_id = fact[:product_owner_id]
    agent_id = fact[:salix_agent_id]

    if fact[:product_owner_type] == "workspace" and is_binary(workspace_id) and
         is_binary(agent_id) do
      workspace = Repo.get(Workspace, workspace_id)

      case workspace do
        %Workspace{status: "active"} ->
          if workspace.salix_router_agent_id == agent_id and
               workspace.salix_tenant_id == fact[:tenant_id] and
               workspace.billing_owner_id == fact[:billing_account_id] and
               not metered_im_guest_workspace?(workspace) do
            listed?(fact[:catalog_id], fact.provider, fact.sku)
          else
            {:ok, false}
          end

        _ ->
          {:ok, false}
      end
    else
      {:ok, false}
    end
  end

  def free_call?(_), do: {:ok, false}

  def free_conversation?(workspace, conversation) do
    agent_id = get_in(conversation, ["internal", "billing_context", "salix_agent_id"])

    if is_binary(agent_id) and agent_id == workspace["router_agent_id"] and
         not metered_im_guest_workspace?(workspace) do
      with {:ok, %{models: [_ | _] = models}} <- get(),
           {:ok, config} when is_map(config) <-
             SalixAgent.AgentModel.resolve_llm_for_agent(agent_id) do
        {:ok,
         matches?(
           models,
           config["catalog_model"],
           SalixAgent.LLMProvider.provider(config),
           config["model"]
         )}
      else
        {:ok, %{models: []}} -> {:ok, false}
        {:ok, nil} -> {:ok, false}
        {:error, _} = error -> error
        _ -> {:ok, false}
      end
    else
      {:ok, false}
    end
  end

  @doc """
  Checks whether an already-resolved LLM config for `workspace`'s router agent
  is listed in `comma_billing_policy` with no explicit `settlement` override.
  """
  def free_model_config?(workspace, config) when is_map(workspace) and is_map(config) do
    settlement = config["settlement"] || config[:settlement]

    if settlement in ["record", "deduct"] or metered_im_guest_workspace?(workspace) do
      {:ok, false}
    else
      case get() do
        {:ok, %{models: [_ | _] = models}} ->
          {:ok,
           matches?(
             models,
             config["catalog_model"] || config[:catalog_model],
             SalixAgent.LLMProvider.provider(config),
             config["model"] || config[:model]
           )}

        {:ok, %{models: []}} ->
          {:ok, false}

        {:error, _} = error ->
          error
      end
    end
  end

  def free_model_config?(_workspace, _config), do: {:ok, false}

  defp listed?(catalog_id, provider, sku) do
    with {:ok, policy} <- get(), do: {:ok, matches?(policy.models, catalog_id, provider, sku)}
  end

  defp matches?(models, catalog_id, provider, sku) do
    {provider, sku} = BillingCore.LLMMetering.model_key(provider, sku)
    catalog_id = catalog_id || Comma.Billing.HostedModels.catalog_model(provider, sku)

    Enum.any?(models, fn
      %{"catalog_id" => id} ->
        id == catalog_id

      %{"provider" => ^provider, "sku" => ^sku} ->
        true

      %{"provider" => previous_provider, "sku" => previous_sku} when is_binary(catalog_id) ->
        Comma.Billing.HostedModels.catalog_model(previous_provider, previous_sku) == catalog_id

      _ ->
        false
    end)
  end

  defp metered_im_guest_workspace?(%Workspace{kind: "guest", id: workspace_id}),
    do: Comma.IMGuest.metered_guest_workspace?(workspace_id)

  defp metered_im_guest_workspace?(%{"kind" => "guest", "id" => workspace_id}),
    do: Comma.IMGuest.metered_guest_workspace?(workspace_id)

  defp metered_im_guest_workspace?(_workspace), do: false

  defp bounded?(value),
    do: is_binary(value) and byte_size(value) <= 200 and String.trim(value) != ""
end
