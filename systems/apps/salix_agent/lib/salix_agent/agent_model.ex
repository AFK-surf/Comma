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

  alias SalixAgent.{Control, HostedModelPolicy, ModelChoice, PlatformModels}
  alias SalixAgent.AgentManagement.Ports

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
  models, and the platform's `image_config` and
  `video_config` are removed. Without an analyze model, titles and
  suggestions use the Agent's own governed model (`SalixAgent.AnalyzeLLM`).
  Image generation on the Tenant's own Codex subscription stays.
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
    |> Map.update("image_config", %{}, &tenant_media_only/1)
    |> Map.put("video_config", %{})
  end

  # A platform model config the allowance allows, else none.
  defp allowed_config(config, policy) when is_map(config) and map_size(config) > 0 do
    if config["credential_scope"] == "tenant" or HostedModelPolicy.allows_config?(policy, config),
      do: config,
      else: %{}
  end

  defp allowed_config(_config, _policy), do: %{}

  # The Tenant's own Codex subscription pool pays for its image generation.
  defp tenant_media_only(%{"credential_scope" => "tenant"} = config), do: config
  defp tenant_media_only(_config), do: %{}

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
