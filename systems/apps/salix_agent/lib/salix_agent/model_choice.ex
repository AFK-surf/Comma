defmodule SalixAgent.ModelChoice do
  @moduledoc """
  A model choice stored as a value.

  An Agent record (`model`) and an internal Session (its state field `model`)
  hold the same value. A Session's choice replaces its Agent's for that Session
  only. An Agent without a choice follows the platform model of its role
  (`SalixAgent.AgentModel`).

  Three kinds exist:

    * `catalog`: a catalog or Profile-listed model id, an optional reasoning
      effort, whether pay-per-use Profiles may serve it, and an optional pinned
      Profile. It names no endpoint or credential; each request picks a Profile
      (`SalixAgent.AccountPool`).
    * `runtime`: a model and effort that a station runtime (Codex, Claude Code,
      or station-local ACP runtimes) runs with its own login
      (`SalixAgent.StationBinding`).
    * `platform`: the platform model of a tier (`SalixAgent.PlatformModels`),
      which members see only by name. The platform decides what serves it
      and pays for it. A `worker` choice may also name the `model` the
      platform route table returned for its Task.

  A catalog choice may carry the platform Router mark `"platform" => true`
  (`SalixAgent.PlatformRouter`): platform API keys serve it first, then the
  Tenant's subscriptions, and its API keys only when the platform admin's
  option allows pay-per-use (the choice then also carries `"allow_paid" =>
  true`). `choose/2` never answers it, so no Tenant write path
  stores it; only the platform admin's save does.

  `record/2` answers the model record a choice stands for: its name, model id,
  provider, `provider_config`, limits and image input. That record is never
  stored. `llm_config/1`, `media/2` and `public_json/1` read it.
  """

  alias SalixAgent.{AccountPool, LLMProvider, Models, PlatformModels}

  @catalog_keys ~w(kind model reasoning_effort allow_paid profile_id)
  @runtime_keys ~w(kind provider model reasoning_effort)
  @platform_model_keys ~w(kind tier model reasoning_effort)
  @station_only_providers ~w(agy grok devin hermes kiro dsh pi cursor copilot)
  @runtime_providers ~w(codex claude agy grok devin hermes kiro dsh pi cursor copilot)
  # The thinking levels station-local runtimes accept.
  @station_runtime_efforts ~w(none minimal low medium high xhigh max)
  @grok_efforts ~w(low medium high xhigh max)
  @dsh_efforts ~w(low medium high max)

  @doc """
  Check a requested choice against the tenant and answer the value to store.

  A catalog request is `%{"kind" => "catalog", "model" => id}` with optional
  `reasoning_effort`, `allow_paid` and `profile_id`, as `agent.create_worker`
  takes it. A runtime request is `%{"kind" => "runtime", "provider" => "codex"
  | "claude" | "agy" | "grok" | "devin" | "hermes" | "kiro" | "dsh" | "pi" |
  "cursor" | "copilot", "model" => id}` with an optional `reasoning_effort`. A
  platform request is `%{"kind" => "platform", "tier" => tier}` for an Agent
  tier.

  With `platform_models: true`, a platform request may also name a specific
  catalog model served by platform API keys (`%{"kind" => "platform", "tier" =>
  tier, "model" => id}` with optional `reasoning_effort`). Only CFT org-owned
  paths pass this option; member write paths leave it off so members cannot
  bind Agents to arbitrary platform-funded models.

  With `served: true`, a catalog choice that pins no Profile is stored only
  when an enabled Profile of the Tenant can serve it as asked
  (`SalixAgent.AccountPool.choice_served/3`): otherwise every round it runs
  would stop as `model_unavailable`. The answer is then `{:error,
  :model_not_served}`, or `{:error, :pay_per_use_required}` when only API
  keys serve it and `allow_paid` is not true. A caller asks for that check
  only where the Tenant's own Profiles will run the choice: not for a Team
  Workspace, whose catalog choices run on platform keys, a Router a platform
  Router mark replaces, or a migration or seed.
  """
  @spec choose(term(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def choose(choice, tenant_id, opts \\ [])

  def choose(%{"kind" => "catalog", "model" => model_id} = choice, tenant_id, opts)
      when is_binary(model_id) do
    effort = choice["reasoning_effort"]
    profile_id = choice["profile_id"]

    with true <- Enum.all?(Map.keys(choice), &(&1 in @catalog_keys)),
         true <- model_id != "" and byte_size(model_id) <= 256,
         true <- optional_text?(effort),
         true <- optional_text?(profile_id),
         true <- Map.get(choice, "allow_paid", false) in [true, false],
         {:ok, _model, allow_paid} <-
           check_catalog(model_id, effort, choice["allow_paid"] == true, tenant_id, profile_id),
         :ok <- check_served(model_id, allow_paid, tenant_id, profile_id, opts) do
      {:ok,
       compact(%{
         "kind" => "catalog",
         "model" => model_id,
         "reasoning_effort" => effort,
         "allow_paid" => allow_paid,
         "profile_id" => profile_id
       })}
    else
      {:error, _reason} = error -> error
      _invalid -> {:error, :invalid_model_configuration}
    end
  end

  def choose(
        %{"kind" => "runtime", "provider" => provider, "model" => model_id} = choice,
        tenant_id,
        opts
      )
      when provider in @runtime_providers and is_binary(model_id) do
    effort = choice["reasoning_effort"]

    with true <- Enum.all?(Map.keys(choice), &(&1 in @runtime_keys)),
         true <- optional_text?(effort),
         {:ok, _record} <-
           runtime_record(provider, model_id, effort, tenant_id, opts[:account_id]) do
      {:ok,
       compact(%{
         "kind" => "runtime",
         "provider" => provider,
         "model" => model_id,
         "reasoning_effort" => effort
       })}
    else
      {:error, _reason} = error -> error
      _invalid -> {:error, :invalid_model_configuration}
    end
  end

  def choose(%{"kind" => "platform", "tier" => tier} = choice, _tenant_id, _opts)
      when map_size(choice) == 2 do
    if tier in PlatformModels.agent_tiers(),
      do: {:ok, %{"kind" => "platform", "tier" => tier}},
      else: {:error, :invalid_model_configuration}
  end

  def choose(
        %{"kind" => "platform", "tier" => tier, "model" => model_id} = choice,
        _tenant_id,
        opts
      )
      when is_binary(tier) and is_binary(model_id) do
    effort = choice["reasoning_effort"]

    with true <- Keyword.get(opts, :platform_models, false) == true,
         true <- tier in PlatformModels.agent_tiers(),
         true <- Enum.all?(Map.keys(choice), &(&1 in @platform_model_keys)),
         true <- optional_text?(effort),
         {:ok, model} <- SalixAgent.Models.get(model_id),
         true <- is_nil(effort) or effort in (model["efforts"] || []),
         {:ok, _key, _request, _protocol} <- SalixAgent.AccountPool.platform_key(model_id) do
      {:ok,
       compact(%{
         "kind" => "platform",
         "tier" => tier,
         "model" => model_id,
         "reasoning_effort" => effort
       })}
    else
      _invalid -> {:error, :invalid_model_configuration}
    end
  end

  def choose(_choice, _tenant_id, _opts), do: {:error, :invalid_model_configuration}

  @doc "Whether `value` is a catalog choice with the platform Router mark."
  @spec platform?(term()) :: boolean()
  def platform?(%{"kind" => "catalog", "model" => model, "platform" => true})
      when is_binary(model),
      do: true

  def platform?(_value), do: false

  @doc "Whether `value` has the shape of a stored choice."
  @spec value?(term()) :: boolean()
  def value?(%{"kind" => "catalog", "model" => model}) when is_binary(model), do: true

  def value?(%{"kind" => "runtime", "provider" => provider, "model" => model})
      when provider in @runtime_providers and is_binary(model),
      do: true

  def value?(%{"kind" => "platform", "tier" => tier}) when is_binary(tier), do: true

  def value?(_value), do: false

  @doc "The model record a stored choice stands for, owned by `tenant_id`."
  @spec record(map(), String.t() | nil) :: {:ok, map()} | {:error, term()}
  def record(%{"kind" => "catalog", "model" => model_id} = value, tenant_id) do
    platform? = platform?(value)

    with :ok <- validate_tenant(tenant_id),
         {:ok, model} <- stored_model(model_id, tenant_id, platform?, value["profile_id"]) do
      effort = Models.stored_effort(model, value["reasoning_effort"])

      allow_paid =
        case value["allow_paid"] do
          true -> true
          nil -> model["custom_only"] == true and not platform?
          _ -> false
        end

      {:ok,
       %{
         "name" => Enum.join([model["name"], effort || "default"], " · "),
         "model" => model_id,
         "model_display_name" => model["name"],
         "model_vendor" => model["vendor"],
         "provider" => model["vendor"],
         "provider_config" =>
           %{
             "catalog_model" => model_id,
             "allow_paid" => allow_paid,
             "profile_id" => value["profile_id"],
             "reasoning_effort" => effort
           }
           |> then(&if(platform?, do: Map.put(&1, "platform", true), else: &1)),
         "max_tokens" => min(model["max_tokens"] || 32_000, 128_000),
         "context_tokens" => model["context_tokens"] || 0,
         "supports_images" => model["images"] == true,
         "tenant_id" => tenant_id
       }}
    end
  end

  def record(%{"kind" => "runtime"} = value, tenant_id) do
    provider = value["provider"]
    model_id = value["model"]
    effort = value["reasoning_effort"]

    case runtime_record(provider, model_id, effort, tenant_id) do
      :unlisted_runtime_model ->
        # Keep a stored choice readable when its subscription no longer lists it.
        view = runtime_view_record(provider, model_id, model_id, %{}, effort, tenant_id)
        {:ok, Map.put(view, "read_only", true)}

      result ->
        result
    end
  end

  # A platform-served catalog model for an Agent tier (chosen by the org or
  # returned by the platform route table for the `worker` tier).
  def record(%{"kind" => "platform", "model" => model} = value, _tenant_id) do
    if PlatformModels.platform_model_choice?(value),
      do: PlatformModels.routed_record(model, value["reasoning_effort"], value["tier"]),
      else: {:error, :invalid_model_configuration}
  end

  def record(%{"kind" => "platform", "tier" => tier}, _tenant_id),
    do: PlatformModels.record(tier)

  def record(_value, _tenant_id), do: {:error, :invalid_model_configuration}

  @doc "The LLM options of a stored choice, in the form `SalixAgent.LlmResolver` answers."
  @spec resolve_llm(map(), String.t() | nil) :: {:ok, term()} | {:error, term()}
  def resolve_llm(value, tenant_id) do
    with {:ok, record} <- record(value, tenant_id),
         {:ok, llm} <- llm_config(record) do
      {:ok, llm || []}
    else
      {:error, reason} -> {:error, {:model_choice, reason}}
    end
  end

  @doc """
  The LLM options a model record resolves to: its `provider_config` with the
  model, limits and provider, and the credentials of the Profile that serves
  it (`SalixAgent.AccountPool.resolve_config/2`).
  """
  @spec llm_config(map()) :: {:ok, map() | list()} | {:error, term()}
  def llm_config(%{"read_only" => true}), do: {:error, :invalid_model_configuration}

  def llm_config(record) when is_map(record) do
    model = LLMProvider.canonical_model(record["model"])
    provider = provider(record)

    config =
      (record["provider_config"] || %{})
      |> default_openai_protocol(provider, model)

    headers = config["default_headers"] || %{}

    llm =
      config
      |> Map.put("model", model)
      |> Map.put("max_tokens", record["max_tokens"])
      |> Map.put("provider", provider)
      |> Map.put("supports_images", record["supports_images"] == true)

    llm = if headers == %{}, do: llm, else: Map.put(llm, "default_headers", headers)

    llm =
      case record["context_tokens"] do
        n when is_integer(n) and n > 0 -> Map.put(llm, "context_tokens", n)
        _ -> llm
      end

    SalixAgent.AccountPool.resolve_config(credential_scope(llm, record), record["tenant_id"])
  end

  @doc """
  The media settings of a stored choice: the platform's media settings
  (`SalixAgent.MediaSettings`), with image input following the chosen model.
  A catalog choice that the Tenant's own Codex subscription serves generates
  images with `gpt-image-2` through that subscription pool instead
  (`SalixAgent.AccountPool.codex_serves?/2`).
  """
  @spec media(map(), String.t() | nil) :: {:ok, map()} | {:error, term()}
  def media(value, tenant_id) do
    with {:ok, record} <- record(value, tenant_id),
         {:ok, settings} <- SalixAgent.MediaSettings.get() do
      codex_serves? = SalixAgent.AccountPool.codex_serves?(tenant_id, value)

      image_config =
        if codex_serves?,
          do: codex_image_config(tenant_id),
          else: settings["image_config"] || %{}

      # Platform image_ops_config never overrides a Tenant's own Codex image pool.
      image_ops_config =
        if codex_serves?,
          do: %{},
          else: platform_image_ops_config(settings["image_ops_config"])

      {:ok,
       %{
         "image_config" => image_config,
         "image_ops_config" => image_ops_config,
         "video_config" => settings["video_config"] || %{},
         "supports_images" => record["supports_images"] == true,
         "vision_describer_config" => settings["vision_describer_config"] || %{},
         "analyze_config" => credential_scope(settings["analyze_config"] || %{}, %{})
       }}
    end
  end

  defp platform_image_ops_config(%{} = ops) do
    Enum.reduce(ops, %{}, fn
      {op, cfg}, acc when is_map(cfg) ->
        sanitized = Map.drop(cfg, ["credential_scope", "account_pool_tenant"])
        if map_size(sanitized) > 0, do: Map.put(acc, op, sanitized), else: acc

      _, acc ->
        acc
    end)
  end

  defp platform_image_ops_config(_), do: %{}

  # The Tenant's Codex subscription pool owns this route: the pool tenant
  # comes from the Agent's Tenant, never from user-supplied fields.
  defp codex_image_config(tenant_id) do
    %{
      "provider" => "openai",
      "model" => "gpt-image-2",
      "provider_config" => %{"account_pool" => "codex"},
      "credential_scope" => "tenant",
      "account_pool_tenant" => tenant_id
    }
  end

  @doc "The credential-free view (`public_json/1`) of a stored choice."
  @spec public(map(), String.t() | nil) :: {:ok, map()} | {:error, term()}
  def public(value, tenant_id) do
    with {:ok, record} <- record(value, tenant_id), do: {:ok, public_json(record)}
  end

  @doc """
  The credential-free view of a model record. Members see the platform model
  only by its name: not the model that serves it, its provider or its limits.
  """
  @spec public_json(map()) :: map()
  def public_json(%{"platform_tier" => tier} = record) do
    %{
      "scope" => "platform",
      "name" => record["name"],
      "model" => record["name"],
      "provider" => "comma",
      "platform_tier" => tier,
      "model_display_name" => record["name"],
      "model_vendor" => "comma",
      "model_icon" => "comma"
    }
  end

  def public_json(record) do
    config = record["provider_config"] || %{}

    %{
      "scope" => if(record["tenant_id"], do: "tenant", else: "global"),
      "name" => record["name"],
      "model" => record["model"],
      "provider" => provider(record),
      "max_tokens" => record["max_tokens"] || 65_536,
      "context_tokens" => record["context_tokens"] || 0,
      "reasoning_effort" => config["reasoning_effort"]
    }
    |> Map.merge(SalixAgent.ModelPresentation.public(record))
    |> Map.merge(catalog_view(config))
    |> Map.merge(runtime_view(config))
  end

  defp catalog_view(%{"catalog_model" => model} = config) do
    view = %{
      "catalog_model" => model,
      "allow_paid" => config["allow_paid"] == true,
      "profile_id" => config["profile_id"]
    }

    if config["platform"] == true, do: Map.put(view, "platform_provided", true), else: view
  end

  defp catalog_view(_config), do: %{}

  defp runtime_view(%{"runtime_model" => model, "runtime_provider" => provider}),
    do: %{"runtime_model" => model, "runtime_provider" => provider}

  defp runtime_view(_config), do: %{}

  # Check that the catalog or a tenant Profile lists the model and effort and that a pinned Profile
  # serves it. Answers the model and the effective `allow_paid`.
  defp check_catalog(model_id, effort, allow_paid, tenant_id, profile_id) do
    with :ok <- validate_tenant(tenant_id),
         {:ok, model} <- catalog_or_custom(model_id, tenant_id, profile_id),
         true <- is_nil(effort) or effort in model["efforts"],
         true <-
           is_nil(profile_id) or
             SalixAgent.AccountPool.profile_serves?(tenant_id, profile_id, model_id) do
      # A key pin or a model exclusive to Custom endpoints requires pay-per-use.
      allow_paid =
        allow_paid or model["custom_only"] == true or
          (is_binary(profile_id) and SalixAgent.AccountPool.key_profile?(tenant_id, profile_id))

      {:ok, model, allow_paid}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_model_configuration}
    end
  end

  # A pinned Profile was checked to serve the model (`check_catalog/5`).
  defp check_served(model_id, allow_paid, tenant_id, nil, opts) do
    if Keyword.get(opts, :served, false),
      do: SalixAgent.AccountPool.choice_served(tenant_id, model_id, allow_paid),
      else: :ok
  end

  defp check_served(_model_id, _allow_paid, _tenant_id, _profile_id, _opts), do: :ok

  # Keep stored choices readable after the Profile that listed the model is removed.
  # A marked choice names a model the platform's keys serve: the catalog's,
  # else the platform Custom endpoint's (`PlatformModels.model_info/1`), else
  # one the Tenant's own Custom endpoint lists.
  defp stored_model(model_id, tenant_id, true, profile_id) do
    with {:error, _} <- PlatformModels.model_info(model_id),
         do: stored_model(model_id, tenant_id, false, profile_id)
  end

  defp stored_model(model_id, tenant_id, false, profile_id) do
    case catalog_or_custom(model_id, tenant_id, profile_id) do
      {:ok, model} ->
        {:ok, model}

      {:error, :invalid_model_configuration} when model_id != "" ->
        {:ok, %{"id" => model_id, "name" => model_id, "vendor" => nil, "efforts" => []}}

      error ->
        error
    end
  end

  defp catalog_or_custom(model_id, tenant_id, profile_id) do
    case SalixAgent.Models.get(model_id) do
      {:ok, model} -> {:ok, model}
      _ -> AccountPool.custom_model(tenant_id, model_id, profile_id)
    end
  end

  defp runtime_record(provider, model_id, effort, tenant_id, account_id \\ nil)

  # Station-local runtimes run what the computer's own CLI offers: ids the catalog
  # may not list. The station refuses a model its CLI does not offer; the catalog
  # only names the model where it knows it.
  defp runtime_record(provider, model_id, effort, tenant_id, _account_id)
       when provider in @station_only_providers and is_binary(model_id) and
              byte_size(model_id) in 1..256 do
    with :ok <- validate_tenant(tenant_id),
         true <- is_nil(effort) or effort in station_runtime_efforts(provider) do
      model =
        case SalixAgent.Models.get(model_id) do
          {:ok, model} -> model
          :error -> %{}
        end

      {:ok, runtime_view_record(provider, model_id, model_id, model, effort, tenant_id)}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_model_configuration}
    end
  end

  defp runtime_record(provider, model_id, effort, tenant_id, account_id)
       when provider in ["codex", "claude"] and is_binary(model_id) and
              byte_size(model_id) in 1..256 do
    with :ok <- validate_tenant(tenant_id),
         {:ok, model, request} <- runtime_model(tenant_id, provider, model_id, account_id),
         true <- is_nil(effort) or effort in (model["efforts"] || []) do
      {:ok, runtime_view_record(provider, model_id, request, model, effort, tenant_id)}
    else
      {:error, _} = error -> error
      :unlisted_runtime_model -> :unlisted_runtime_model
      _ -> {:error, :invalid_model_configuration}
    end
  end

  defp runtime_record(_provider, _model_id, _effort, _tenant_id, _account_id),
    do: {:error, :invalid_model_configuration}

  defp runtime_model(tenant_id, provider, model_id, account_id) do
    case SalixAgent.Models.get(model_id) do
      {:ok, model} ->
        with {:ok, request} <- runtime_request_model(provider, model),
             do: {:ok, model, request}

      :error ->
        case AccountPool.plan_listed_model(tenant_id, provider, model_id, account_id) do
          {:ok, model} -> {:ok, model, model_id}
          :error -> :unlisted_runtime_model
        end
    end
  end

  defp runtime_view_record(provider, model_id, request, model, effort, tenant_id) do
    name = model["name"] || model_id
    vendor = model["vendor"] || default_vendor(provider)

    %{
      "name" => Enum.join([name, effort || "default"], " · "),
      "model" => request,
      "model_display_name" => name,
      "model_vendor" => vendor,
      "provider" => vendor,
      "provider_config" => %{
        "runtime_provider" => provider,
        "runtime_model" => model_id,
        "reasoning_effort" => effort
      },
      "max_tokens" => min(model["max_tokens"] || 32_000, 128_000),
      "context_tokens" => model["context_tokens"] || 0,
      "supports_images" => model["images"] == true,
      "tenant_id" => tenant_id
    }
  end

  # Codex and Claude Code run only models their own subscription serves; send
  # the id that source uses.
  defp runtime_request_model(source, model) do
    case SalixAgent.Models.route(model["id"], source) do
      {:ok, %{"model" => request}} when is_binary(request) -> {:ok, request}
      _ -> :error
    end
  end

  defp validate_tenant(tenant_id) do
    if SalixStore.Ids.valid_tenant_id?(tenant_id),
      do: :ok,
      else: {:error, {:bad_request, "valid tenant_id is required"}}
  end

  defp provider(record) do
    config = record["provider_config"] || %{}

    LLMProvider.normalize_provider(record["provider"]) ||
      LLMProvider.provider(Map.merge(config, %{"model" => record["model"]})) ||
      ""
  end

  defp credential_scope(config, _record) when map_size(config) == 0, do: config

  defp credential_scope(config, record),
    do:
      Map.put(config, "credential_scope", if(record["tenant_id"], do: "tenant", else: "platform"))

  # GPT-5.6 and GPT-6 support Chat Completions, but OpenAI recommends
  # Responses for reasoning, tool-calling, and multi-turn workflows. Default
  # only when the record did not choose a protocol.
  defp default_openai_protocol(config, "openai", model)
       when model in ["gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.6-luna"],
       do: Map.put_new(config, "protocol", "responses")

  defp default_openai_protocol(config, "openai", "gpt-6-" <> _),
    do: Map.put_new(config, "protocol", "responses")

  defp default_openai_protocol(config, "openai", "gpt-6." <> _),
    do: Map.put_new(config, "protocol", "responses")

  defp default_openai_protocol(config, _provider, _model), do: config

  defp optional_text?(nil), do: true
  defp optional_text?(value), do: is_binary(value) and value != ""

  defp station_runtime_efforts("grok"), do: @grok_efforts
  defp station_runtime_efforts("dsh"), do: @dsh_efforts
  defp station_runtime_efforts(_provider), do: @station_runtime_efforts

  defp default_vendor("codex"), do: "openai"
  defp default_vendor("claude"), do: "anthropic"
  defp default_vendor("agy"), do: "google"
  defp default_vendor("grok"), do: "xai"
  defp default_vendor("devin"), do: "cognition"
  defp default_vendor("hermes"), do: "hermes"
  defp default_vendor("kiro"), do: "kiro"
  defp default_vendor("dsh"), do: "deepseek"
  defp default_vendor("pi"), do: "pi"
  defp default_vendor("cursor"), do: "cursor"
  defp default_vendor("copilot"), do: "github"

  defp compact(map), do: Map.reject(map, fn {_key, value} -> is_nil(value) end)
end
