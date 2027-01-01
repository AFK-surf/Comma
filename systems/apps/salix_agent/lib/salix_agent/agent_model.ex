defmodule SalixAgent.AgentModel do
  @moduledoc """
  The model an Agent runs.

  An Agent with a model choice (`model`, `SalixAgent.ModelChoice`) runs it.
  An Agent without one follows the platform model of its role
  (`SalixAgent.PlatformModels`): a Router the `router` tier, a Worker the
  `worker` tier, and a meeting Agent the `summary` tier. A role whose tier is
  not configured has no model, and such an Agent cannot run until the
  platform configures it.

  This is the only place that turns an Agent record into a model. Callers do
  not read `model` and resolve it themselves, because a following Agent has
  no choice.
  """

  alias SalixAgent.{Control, HostedModelPolicy, ModelChoice, PlatformModels, TaskModel}
  alias SalixAgent.AgentManagement.Ports
  alias SalixStore.{CasRecord, Ids, Keys}

  @typedoc """
  `:pinned` for the Agent's own choice, `:platform_default` when it follows
  its role, `:org_policy` when the product's model policy replaced either
  (`SalixAgent.AgentManagement.Ports.govern_model/3`).
  """
  @type source :: :pinned | :platform_default | :org_policy

  @role_tiers %{"router" => "router", "worker" => "worker", "meeting" => "summary"}

  @doc """
  The model choice of an Agent record and where it came from, under the
  product's model policy of the Agent's Group
  (`SalixAgent.AgentManagement.Ports.govern_model/3`).
  """
  @spec choice(map()) :: {:ok, map(), source()} | {:error, term()}
  def choice(rec) when is_map(rec) do
    governed_choice(rec, :selection)
  end

  @doc """
  The execution-time model choice of an Agent record under the product's model
  policy (`SalixAgent.AgentManagement.Ports.govern_model/3` with
  `purpose: :execution`), applying credential routing such as Team Workspace
  platform credentials.
  """
  @spec execution_choice(map()) :: {:ok, map(), source()} | {:error, term()}
  def execution_choice(rec) when is_map(rec) do
    governed_choice(rec, :execution)
  end

  defp governed_choice(rec, purpose) do
    with {:ok, choice, source} <- own_choice(rec),
         do: govern(rec, choice, source, purpose)
  end

  defp own_choice(rec) do
    if ModelChoice.value?(rec["model"]),
      do: {:ok, rec["model"], :pinned},
      else: platform_default(rec["role"])
  end

  defp govern(rec, choice, source, purpose) do
    context = %{role: rec["role"], source: source, purpose: purpose}

    case Ports.govern_model(scope(rec), choice, context) do
      {:ok, ^choice} ->
        {:ok, choice, source}

      {:ok, nil} ->
        with {:ok, platform, _} <- platform_default(rec["role"]), do: {:ok, platform, :org_policy}

      {:ok, governed} ->
        {:ok, governed, :org_policy}

      {:error, _reason} = error ->
        error
    end
  end

  @doc """
  A Session's own model choice under the product's model policy of the
  Agent's Group (`SalixAgent.AgentManagement.Ports.govern_model/3`): the
  choice to run, which may be the platform model of the Agent's role.
  """
  @spec session_choice(map(), map()) :: {:ok, map()} | {:error, term()}
  def session_choice(model, rec) when is_map(model) and is_map(rec) do
    context = %{role: rec["role"], source: :session, purpose: :execution}

    case Ports.govern_model(scope(rec), model, context) do
      {:ok, nil} -> with {:ok, platform, _} <- platform_default(rec["role"]), do: {:ok, platform}
      {:ok, governed} -> {:ok, governed}
      {:error, _reason} = error -> error
    end
  end

  defp scope(rec), do: %{tenant_id: rec["tenant_id"], group_id: rec["group_id"]}

  @doc """
  The platform model a role follows, or `{:error, :platform_model_unconfigured}`
  while its tier is not configured.
  """
  @spec platform_default(term()) :: {:ok, map(), :platform_default} | {:error, term()}
  def platform_default(role) do
    case @role_tiers[role] do
      nil ->
        {:error, :agent_model_unresolved}

      tier ->
        if PlatformModels.configured?(tier),
          do: {:ok, %{"kind" => "platform", "tier" => tier}, :platform_default},
          else: {:error, :platform_model_unconfigured}
    end
  end

  @doc "The model record of an Agent record (`SalixAgent.ModelChoice.record/2`) and its source."
  @spec resolve(map()) :: {:ok, map(), source()} | {:error, term()}
  def resolve(rec) when is_map(rec) do
    with {:ok, choice, source} <- choice(rec),
         {:ok, record} <- ModelChoice.record(choice, rec["tenant_id"]) do
      {:ok, record, source}
    end
  end

  @doc "The credential-free view of an Agent record's model and its source."
  @spec resolve_public(map()) :: {:ok, map(), source()} | {:error, term()}
  def resolve_public(rec) do
    with {:ok, record, source} <- resolve(rec),
         do: {:ok, ModelChoice.public_json(record), source}
  end

  @doc "The model record of an Agent record, or `%{}` when it does not resolve."
  @spec snapshot(map()) :: map()
  def snapshot(rec) do
    case resolve(rec) do
      {:ok, record, _source} -> record
      _ -> %{}
    end
  end

  @doc """
  The effective model choice for a Worker Session without an explicit
  `session_model`, governed by the product's model policy
  (`SalixAgent.AgentManagement.Ports.govern_model/3`).

  Strictly scoped to `role == "worker"` — Routers and Meeting Agents never
  read `default_task_model`.

  Priority:
    1. Group `default_task_model` (`SalixAgent.TaskModel.of_group/1`),
       including explicit `@platform` built-in model so it outranks any stale
       legacy `rec["model"]` left on `group["task_agent_id"]`.
    2. Non-default custom Worker's own `rec["model"]` (when the Group has no
       `default_task_model` and `agent_id != group["task_agent_id"]`).
    3. Product / organization default Task model
       (`SalixAgent.AgentManagement.Ports.default_task_model/1`). On
       `:execution`, a read `{:error, reason}` fails closed rather than
       silently running the wrong model; only `{:ok, nil}` falls through.
    4. `TaskAgent`'s own `rec["model"]` fallback, else the platform `worker`
       default (`%{"kind" => "platform", "tier" => "worker"}`).
  """
  @spec worker_session_choice(map(), :execution | :selection) ::
          {:ok, map(), source()} | {:error, term()}
  def worker_session_choice(rec, purpose \\ :execution)

  def worker_session_choice(%{"role" => "worker"} = rec, purpose)
      when purpose in [:execution, :selection] do
    with {:ok, group} <- read_worker_group(rec["group_id"], purpose) do
      worker_session_choice_for_group(rec, group, purpose)
    end
  end

  def worker_session_choice(rec, purpose)
      when is_map(rec) and purpose in [:execution, :selection] do
    governed_choice(rec, purpose)
  end

  @doc false
  @spec worker_session_choice_for_group(map(), map(), :execution | :selection) ::
          {:ok, map(), source()} | {:error, term()}
  def worker_session_choice_for_group(rec, group, purpose \\ :execution)

  def worker_session_choice_for_group(%{"role" => "worker"} = rec, group, purpose)
      when is_map(group) and purpose in [:execution, :selection] do
    with {:ok, choice, source} <- raw_worker_session_choice(rec, group, purpose),
         do: govern(rec, choice, source, purpose)
  end

  def worker_session_choice_for_group(rec, _group, purpose)
      when is_map(rec) and purpose in [:execution, :selection] do
    governed_choice(rec, purpose)
  end

  defp raw_worker_session_choice(rec, group, purpose) do
    group_default = TaskModel.of_group(group)

    task_agent? =
      is_binary(group["task_agent_id"]) and group["task_agent_id"] == rec["agent_id"]

    worker_model = if ModelChoice.value?(rec["model"]), do: rec["model"]

    cond do
      not is_nil(group_default) ->
        {:ok, group_default, :pinned}

      not task_agent? and not is_nil(worker_model) ->
        {:ok, worker_model, :pinned}

      true ->
        case product_default_task_model(rec, purpose) do
          {:ok, %{} = choice} ->
            {:ok, choice, :pinned}

          {:ok, nil} ->
            if worker_model,
              do: {:ok, worker_model, :pinned},
              else: platform_default("worker")

          {:error, _reason} = error ->
            error
        end
    end
  end

  defp read_worker_group(group_id, purpose) when is_binary(group_id) and group_id != "" do
    if Ids.valid_group_id?(group_id) do
      case CasRecord.get(Keys.ctl_group(group_id)) do
        {:ok, group} when is_map(group) -> {:ok, group}
        {:error, :not_found} -> {:ok, %{}}
        {:error, _reason} when purpose == :selection -> {:ok, %{}}
        {:error, _reason} = error -> error
      end
    else
      {:ok, %{}}
    end
  end

  defp read_worker_group(_group_id, _purpose), do: {:ok, %{}}

  defp product_default_task_model(rec, purpose) do
    scope = scope(rec)

    if is_binary(scope.tenant_id) and scope.tenant_id != "" and
         is_binary(scope.group_id) and scope.group_id != "" do
      case Ports.default_task_model(scope) do
        {:ok, nil} ->
          {:ok, nil}

        {:ok, choice} ->
          if TaskModel.valid_default?(choice),
            do: {:ok, choice},
            else: {:ok, nil}

        {:error, _reason} when purpose == :selection ->
          {:ok, nil}

        {:error, _reason} = error ->
          error
      end
    else
      {:ok, nil}
    end
  end

  @doc """
  The live LLM options for a Worker Session without an explicit `session_model`,
  resolving `default_task_model` dynamically at runtime with handover defaults.
  Non-worker roles delegate to `resolve_llm/1`.
  """
  @spec resolve_worker_session_llm(map()) :: {:ok, term()} | {:error, term()}
  def resolve_worker_session_llm(%{"role" => "worker"} = rec) do
    with {:ok, choice, _source} <- worker_session_choice(rec, :execution),
         {:ok, llm} <- ModelChoice.resolve_llm(choice, rec["tenant_id"]),
         do: {:ok, with_handover(llm, rec)}
  end

  def resolve_worker_session_llm(rec) when is_map(rec), do: resolve_llm(rec)

  @doc """
  The live LLM options of an Agent record, with the record's own handover
  defaults (`with_handover/2`).
  """
  @spec resolve_llm(map()) :: {:ok, term()} | {:error, term()}
  def resolve_llm(rec) when is_map(rec) do
    with {:ok, choice, _source} <- governed_choice(rec, :execution),
         {:ok, llm} <- ModelChoice.resolve_llm(choice, rec["tenant_id"]),
         do: {:ok, with_handover(llm, rec)}
  end

  @doc """
  LLM options with the Agent record's own handover defaults (its `"handover"`
  map, read by `SalixAgent.Handover`). Options that are not a map, or a record
  without such a map, stay as they are.
  """
  @spec with_handover(term(), map()) :: term()
  def with_handover(llm, rec) when is_map(llm) and is_map(rec) do
    llm =
      case rec do
        %{"handover" => %{} = settings} -> Map.put(llm, "handover", settings)
        _ -> llm
      end

    if rec["role"] == "worker" and
         not Map.has_key?(llm, "prompt_cache_ttl") and
         not Map.has_key?(llm, :prompt_cache_ttl) do
      key =
        if map_size(llm) > 0 and Enum.all?(Map.keys(llm), &is_atom/1),
          do: :prompt_cache_ttl,
          else: "prompt_cache_ttl"

      Map.put(llm, key, "5m")
    else
      llm
    end
  end

  def with_handover(llm, _rec), do: llm

  @doc """
  The live LLM options of an Agent. Choice and platform model edits apply on
  the next activation. A missing Agent record answers `{:ok, nil}`.
  """
  @spec resolve_llm_for_agent(String.t()) :: {:ok, term()} | {:error, term()}
  def resolve_llm_for_agent(agent_id) do
    case Control.get_record(agent_id) do
      {:ok, rec} -> resolve_llm(rec)
      {:error, :not_found} -> {:ok, nil}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  The media settings of an Agent (`SalixAgent.ModelChoice.media/2`) for the
  model it runs under the product's policy; `{:ok, nil}` without a record.

  Under a restricted hosted model allowance (`SalixAgent.HostedModelPolicy`)
  of the Agent's Group, the platform's `analyze_config` and
  `vision_describer_config` stay only when the allowance allows their
  models, and platform image and video configurations must be in the allowlist. Without an analyze model, titles and
  suggestions use the Agent's own governed model (`SalixAgent.AnalyzeLLM`).
  Generation on Tenant credentials stays available.
  """
  @spec resolve_media_for_agent(String.t()) :: {:ok, map() | nil} | {:error, term()}
  def resolve_media_for_agent(agent_id) do
    with {:ok, rec} <- Control.get_record(agent_id),
         {:ok, choice, _source} <- governed_choice(rec, :execution),
         {:ok, media} <- ModelChoice.media(choice, rec["tenant_id"]) do
      hosted_media(media, rec)
    else
      {:error, :not_found} -> {:ok, nil}
      {:error, _reason} = error -> error
    end
  end

  defp hosted_media(media, rec) do
    case HostedModelPolicy.for_scope(scope(rec)) do
      {:ok, policy} ->
        if HostedModelPolicy.restricted?(policy),
          do: {:ok, restrict_media(media, policy)},
          else: {:ok, media}

      {:error, _reason} = error ->
        error
    end
  end

  defp restrict_media(media, policy) do
    media
    |> Map.update("analyze_config", %{}, &allowed_config(&1, policy))
    |> Map.update("vision_describer_config", %{}, &allowed_config(&1, policy))
    |> Map.update("image_config", %{}, &allowed_config(&1, policy))
    |> Map.put("image_ops_config", %{})
    |> Map.update("video_config", %{}, &allowed_config(&1, policy))
  end

  # A platform model config the allowance allows, else none.
  defp allowed_config(config, policy) when is_map(config) and map_size(config) > 0 do
    if config["credential_scope"] == "tenant" or HostedModelPolicy.allows_config?(policy, config),
      do: config,
      else: %{}
  end

  defp allowed_config(_config, _policy), do: %{}

  @doc "A label for following the platform model of `role`, naming that model."
  @spec default_label(term()) :: String.t()
  def default_label(role) do
    case platform_public(role) do
      {:ok, public} ->
        "Default (#{public["model_display_name"] || SalixAgent.ModelPresentation.name(public)})"

      _ ->
        "Default (unavailable)"
    end
  end

  @doc "The icon of the platform model `role` follows, or nil."
  @spec default_icon(term()) :: String.t() | nil
  def default_icon(role) do
    case platform_public(role) do
      {:ok, public} -> public["model_icon"]
      _ -> nil
    end
  end

  @doc "The credential-free view of the platform model `role` follows."
  @spec platform_public(term()) :: {:ok, map()} | {:error, term()}
  def platform_public(role) do
    with {:ok, choice, _source} <- platform_default(role),
         {:ok, record} <- ModelChoice.record(choice, nil),
         do: {:ok, ModelChoice.public_json(record)}
  end
end
