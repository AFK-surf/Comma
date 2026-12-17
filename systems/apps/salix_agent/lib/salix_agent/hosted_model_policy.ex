defmodule SalixAgent.HostedModelPolicy do
  @moduledoc """
  The hosted model allowance of a billing account as the runtime uses it to
  choose models (docs/billing-models.md#hosted-model-allowance).

  The product answers the policy through the port
  `config :salix_agent, :hosted_model_policy_mod`, a module with
  `policy/1` (`Comma.Billing.HostedModels`). Without a port, or for a call
  without a billing account, every model is allowed.

  The policy only limits what platform credentials serve: the platform model
  of a tier, a platform-served catalog model (`kind: "platform"` with a
  `model`), and a choice with the platform Router mark. A choice that the
  Tenant's own Profiles serve (BYOK, BYOA, BYOS) and a station's runtime
  model pass unchanged. The admission gate
  (`BillingCore.LLMMetering.before_llm_call/1`) refuses what this module
  does not replace.

  A platform choice that the policy does not allow runs the policy's
  `default_model` on platform keys, or the first allowed model a platform key
  serves. Nothing falls back to an unrestricted model.
  """

  alias SalixAgent.{AccountPool, Models, PlatformModels}
  alias SalixAgent.SubscriptionStore, as: Store

  @callback policy(String.t()) :: {:ok, map()} | {:error, term()}

  @unrestricted %{"mode" => "unrestricted"}

  @doc "The unrestricted policy."
  def unrestricted, do: @unrestricted

  @doc """
  The policy of `account_id`. `{:ok, unrestricted}` without an account or
  without a port; `{:error, reason}` when the port cannot decide it.
  """
  @spec for_account(term()) :: {:ok, map()} | {:error, term()}
  def for_account(account_id) when is_binary(account_id) do
    case {String.trim(account_id), impl()} do
      {"", _impl} ->
        {:ok, @unrestricted}

      {_id, nil} ->
        {:ok, @unrestricted}

      {id, impl} ->
        case impl.policy(id) do
          {:ok, %{"mode" => _} = policy} -> {:ok, policy}
          {:error, _reason} = error -> error
          _other -> {:error, :hosted_model_policy_unavailable}
        end
    end
  rescue
    _exception -> {:error, :hosted_model_policy_unavailable}
  catch
    :exit, _reason -> {:error, :hosted_model_policy_unavailable}
  end

  def for_account(_account_id), do: {:ok, @unrestricted}

  @doc "The billing account a Group record's billing owner names, or nil."
  @spec group_account(term()) :: String.t() | nil
  def group_account(%{"billing_owner" => %{"billing_account_id" => id}})
      when is_binary(id) and id != "",
      do: id

  def group_account(_group), do: nil

  @doc "The policy of a Group record's billing owner (`for_account/1`)."
  @spec for_group(term()) :: {:ok, map()} | {:error, term()}
  def for_group(group), do: for_account(group_account(group))

  @doc "The policy of the billing owner of Group `group_id` of `tenant_id`."
  @spec for_scope(map()) :: {:ok, map()} | {:error, term()}
  def for_scope(%{tenant_id: tenant_id, group_id: group_id})
      when is_binary(tenant_id) and is_binary(group_id) do
    if impl() == nil do
      {:ok, @unrestricted}
    else
      case SalixAgent.GroupContext.get(group_id, tenant_id) do
        {:ok, group} -> for_group(group)
        {:error, :not_found} -> {:ok, @unrestricted}
        {:error, _reason} -> {:error, :hosted_model_policy_unavailable}
      end
    end
  rescue
    _exception -> {:error, :hosted_model_policy_unavailable}
  catch
    :exit, _reason -> {:error, :hosted_model_policy_unavailable}
  end

  def for_scope(_scope), do: {:ok, @unrestricted}

  @doc "The policy of the billing owner of `agent_id`'s Group (`for_scope/1`)."
  @spec for_agent(term()) :: {:ok, map()} | {:error, term()}
  def for_agent(agent_id) when is_binary(agent_id) do
    group_id = SalixStore.Ids.group_id_from_agent!(agent_id)
    for_scope(%{tenant_id: SalixStore.Ids.tenant_id_from_group!(group_id), group_id: group_id})
  rescue
    _exception -> {:ok, @unrestricted}
  end

  def for_agent(_agent_id), do: {:ok, @unrestricted}

  @doc "Whether the policy limits the models platform credentials serve."
  @spec restricted?(term()) :: boolean()
  def restricted?(%{"mode" => "unrestricted"}), do: false
  def restricted?(%{"mode" => _}), do: true
  def restricted?(_policy), do: false

  @doc "Whether the policy allows the catalog model `id` on platform credentials."
  @spec allows?(map(), term()) :: boolean()
  def allows?(policy, id) when is_binary(id), do: Models.policy_allows?(policy, id)
  def allows?(%{"mode" => "unrestricted"}, _id), do: true
  def allows?(_policy, _id), do: false

  @doc """
  Whether the policy allows a route that names `request_model` at
  `provider` (`SalixAgent.Models.catalog_id/2`). A route without a catalog
  id is allowed only by an unrestricted policy.
  """
  @spec allows_route?(map(), term(), term()) :: boolean()
  def allows_route?(policy, provider, request_model) do
    if restricted?(policy) do
      case Models.catalog_id(provider, request_model) do
        {:ok, id} -> allows?(policy, id)
        :error -> false
      end
    else
      true
    end
  end

  @doc """
  The catalog model the platform tier `tier` runs, from its platform Profile
  source and its model id. `:error` when the tier is not configured or its
  model has no catalog id.
  """
  @spec tier_model(String.t()) :: {:ok, String.t()} | :error
  def tier_model(tier) do
    case read_tier_model(tier) do
      {:ok, id} -> {:ok, id}
      _ -> :error
    end
  end

  # As `tier_model/1`, with `{:error, reason}` when a read did not answer.
  defp read_tier_model(tier) when is_binary(tier) do
    with {:ok, %{"tiers" => %{^tier => %{"model" => model} = entry}}} <- PlatformModels.get(),
         {:ok, record} <- Store.get(AccountPool.platform_tenant(), entry["profile_id"]),
         {:ok, id} <- Models.catalog_id(record["source"] || "", model) do
      {:ok, id}
    else
      {:error, :not_found} -> :error
      {:error, _} = error -> error
      _ -> :error
    end
  end

  defp read_tier_model(_tier), do: :error

  @doc """
  The catalog model a choice runs on platform credentials: `{:ok, id}`;
  `:error` when it is a platform choice whose model is unknown;
  `:not_platform` for a choice that the Tenant's own credentials or a
  station serve. With `platform_catalog: true` (a Team Workspace) a plain
  catalog choice also runs on platform keys.
  """
  @spec platform_model(term(), keyword()) :: {:ok, String.t()} | :error | :not_platform
  def platform_model(choice, opts \\ [])

  def platform_model(%{"kind" => "platform", "model" => model}, _opts) when is_binary(model),
    do: {:ok, model}

  def platform_model(%{"kind" => "platform", "tier" => tier}, _opts), do: tier_model(tier)

  def platform_model(%{"kind" => "catalog", "model" => model, "platform" => true}, _opts)
      when is_binary(model),
      do: {:ok, model}

  def platform_model(%{"kind" => "catalog", "model" => model} = choice, opts)
      when is_binary(model) do
    if Keyword.get(opts, :platform_catalog, false) == true and is_nil(choice["profile_id"]),
      do: {:ok, model},
      else: :not_platform
  end

  def platform_model(_choice, _opts), do: :not_platform

  @doc """
  Whether the policy allows a choice: a choice not served by platform
  credentials always, a platform choice when its model is allowed.
  """
  @spec allows_choice?(map(), term(), keyword()) :: boolean()
  def allows_choice?(policy, choice, opts \\ []) do
    if restricted?(policy) do
      case platform_model(choice, opts) do
        :not_platform -> true
        {:ok, id} -> allows?(policy, id)
        :error -> false
      end
    else
      true
    end
  end

  @doc """
  The allowed catalog models that a platform key serves now, the policy's
  `default_model` first, then catalog order.
  """
  @spec served_models(map()) :: [String.t()]
  def served_models(%{"mode" => "unrestricted"}), do: []

  def served_models(policy) do
    ids =
      case Models.policy_model_ids(policy) do
        ids when is_list(ids) -> ids
        _all -> []
      end

    default = policy["default_model"]
    ordered = if default in ids, do: [default | List.delete(ids, default)], else: ids
    Enum.filter(ordered, &platform_served?/1)
  end

  defp platform_served?(id), do: match?({:ok, _, _, _}, AccountPool.platform_key(id))

  @doc """
  The platform choice an Agent of `role` runs in place of one the policy
  does not allow: the first of `served_models/1`, or
  `{:error, :hosted_model_unavailable}`.
  """
  @spec default_choice(map(), term()) :: {:ok, map()} | {:error, :hosted_model_unavailable}
  def default_choice(policy, role) do
    case served_models(policy) do
      [id | _] -> {:ok, %{"kind" => "platform", "tier" => tier(role), "model" => id}}
      [] -> {:error, :hosted_model_unavailable}
    end
  end

  defp tier("router"), do: "router"
  defp tier(_role), do: "worker"

  @doc """
  The choice to run under the policy. A nil choice stands for the platform
  model of the role. A choice the policy allows stays as it is; a platform
  choice it does not allow becomes `default_choice/2`. `opts`:
  `role`, and `platform_catalog` (see `platform_model/2`).
  """
  @spec govern(map(), map() | nil, keyword()) :: {:ok, map() | nil} | {:error, term()}
  def govern(policy, choice, opts \\ []) do
    role = Keyword.get(opts, :role)

    cond do
      not restricted?(policy) ->
        {:ok, choice}

      is_nil(choice) ->
        tier_choice = %{"kind" => "platform", "tier" => tier(role)}

        if allows_choice?(policy, tier_choice, opts),
          do: {:ok, nil},
          else: default_choice(policy, role)

      allows_choice?(policy, choice, opts) ->
        {:ok, choice}

      true ->
        with {:ok, default} <- default_choice(policy, role),
             do: {:ok, keep_effort(default, choice)}
    end
  end

  @doc """
  `govern/3`, reading the policy through `fetch` only when the choice may run
  on platform credentials: a choice the Tenant's own Profiles or a station
  serve is answered without a read, so an account whose allowance cannot be
  read keeps running its own Profiles.
  """
  @spec govern_with((-> {:ok, map()} | {:error, term()}), map() | nil, keyword()) ::
          {:ok, map() | nil} | {:error, term()}
  def govern_with(fetch, choice, opts \\ []) when is_function(fetch, 0) do
    if not is_nil(choice) and platform_model(choice, opts) == :not_platform do
      {:ok, choice}
    else
      with {:ok, policy} <- fetch.(), do: govern(policy, choice, opts)
    end
  end

  # An effort the replacement model offers carries over.
  defp keep_effort(default, %{"reasoning_effort" => effort}) when is_binary(effort) do
    case Models.get(default["model"]) do
      {:ok, %{"efforts" => efforts}} when is_list(efforts) ->
        if effort in efforts, do: Map.put(default, "reasoning_effort", effort), else: default

      _ ->
        default
    end
  end

  defp keep_effort(default, _choice), do: default

  @doc """
  A model filter (`SalixAgent.AgentManagement.Ports.model_filter/1`) that
  drops the models only platform credentials serve (`served_by:
  "platform"`) and the policy does not allow. Others pass to `next`. With
  `platform_catalog: true` (a Team Workspace, whose catalog choices run on
  platform keys) it drops every model the policy does not allow.
  """
  @spec model_filter(map(), ([map()] -> [map()]), keyword()) :: ([map()] -> [map()])
  def model_filter(policy, next \\ &Function.identity/1, opts \\ []) do
    platform_catalog? = Keyword.get(opts, :platform_catalog, false) == true

    if restricted?(policy) do
      fn models ->
        models
        |> Enum.filter(fn model ->
          (model["served_by"] != "platform" and not platform_catalog?) or
            allows?(policy, model["id"])
        end)
        |> next.()
      end
    else
      next
    end
  end

  @doc """
  `model_filter/3` for a policy read that may have failed: an unreadable
  allowance drops every model only platform credentials serve, and keeps the
  rest, so the Tenant's own models stay listed.
  """
  @spec model_filter_result({:ok, map()} | {:error, term()}, ([map()] -> [map()]), keyword()) ::
          ([map()] -> [map()])
  def model_filter_result(result, next \\ &Function.identity/1, opts \\ [])

  def model_filter_result({:ok, policy}, next, opts), do: model_filter(policy, next, opts)

  def model_filter_result({:error, _reason}, next, opts) do
    model_filter(
      %{"mode" => "allowlist", "models" => [], "families" => [], "default_model" => ""},
      next,
      opts
    )
  end

  @doc """
  Whether the policy allows the platform `worker` model that Salix lends a
  station for Codex (`SalixAgent.PlatformModels.station_tier/0`).
  """
  @spec station_tier_allowed?(map()) :: boolean()
  def station_tier_allowed?(policy), do: station_tier_allowed(policy) == {:ok, true}

  @doc """
  As `station_tier_allowed?/1`, but `{:error, reason}` when a read that
  decides it (the platform models or the tier's Profile) did not answer.
  """
  @spec station_tier_allowed(map()) :: {:ok, boolean()} | {:error, term()}
  def station_tier_allowed(policy) do
    if restricted?(policy) do
      case read_tier_model("worker") do
        {:ok, id} -> {:ok, allows?(policy, id)}
        :error -> {:ok, false}
        {:error, _} = error -> error
      end
    else
      {:ok, true}
    end
  end

  @doc """
  Whether the policy allows an LLM configuration that platform credentials
  serve (an `analyze_config` or a tier's LLM options): its provider, or the
  provider its endpoint names, and its model.
  """
  @spec allows_config?(map(), term()) :: boolean()
  def allows_config?(policy, config) when is_map(config) do
    if restricted?(policy) do
      provider =
        SalixAgent.LLMProvider.provider(%{
          provider: config["provider"] || config[:provider],
          base_url:
            config["base_url"] || config[:base_url] || config["endpoint"] || config[:endpoint],
          model: config["model"] || config[:model]
        })

      allows_route?(policy, provider, config["model"] || config[:model])
    else
      true
    end
  end

  def allows_config?(policy, _config), do: not restricted?(policy)

  defp impl do
    case SystemsRuntime.get_env(:salix_agent, :hosted_model_policy_mod) do
      module when is_atom(module) and not is_nil(module) -> module
      _ -> nil
    end
  end
end
