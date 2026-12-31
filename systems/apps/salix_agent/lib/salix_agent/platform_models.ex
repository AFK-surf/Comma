defmodule SalixAgent.PlatformModels do
  @moduledoc """
  The platform model: the one model members can choose besides their own
  Profiles' (Comma shows it as "Comma"). Members see only its name. The
  platform decides what serves it, per tier, and pays for it; its calls are
  metered against the member's credits.

  A tier names one internal model: a platform Profile
  (`SalixAgent.AccountPool.platform_tenant/0`), the model id that Profile is
  asked for, the protocol when the Profile speaks several, a reasoning effort,
  and the limits and inputs the runtime needs (`context_tokens`,
  `max_tokens`, `images`). A `transcription` tier may also name a
  `fallback_model` at the same Profile for audio its model declines
  (`SalixLlm.Transcribe`). The Agent tiers are `router` and `worker`; an
  Agent that follows the platform default takes its role's tier, and a Task
  can choose `worker`. The platform's own work has tiers of its own: `summary`
  (meeting summaries) and `transcription` (meeting audio).

  The `worker` tier runs its configured model, or, while the platform route
  table (`routing`) is on, the model that table returns for the Task
  (`SalixIM.TaskModelSelection`). The table has the shape of a Group route
  table (`mode: routes`). Each entry names a catalog model id as
  `%{"kind" => "platform", "tier" => "worker", "model" => id}`; the first
  enabled platform API key in serving order (higher `priority` first, then
  by id) that serves it runs it (`SalixAgent.AccountPool.platform_key/1`). Its learning evidence is the
  platform's own (`Salix.TaskRoutingLearning`) and compares models by their
  catalog price. A routed choice can include a supported `reasoning_effort`.
  An omitted effort uses the provider default, not the fixed tier's effort.

  Storage: `ctl/system/platform_models.json`, one platform record, written
  with a conditional put.
  """

  alias SalixAgent.{AccountPool, Models}
  alias SalixAgent.SubscriptionStore, as: Store
  alias SalixStore.{Keys, S3, StationRuntime}

  @agent_tiers ~w(router worker)
  @tiers @agent_tiers ++ ~w(summary transcription)
  @entry_fields ~w(profile_id model protocol reasoning_effort context_tokens max_tokens images fallback_model)
  @default_name "Comma"

  def tiers, do: @tiers

  @doc "The tiers an Agent or a Task can run."
  def agent_tiers, do: @agent_tiers

  @doc """
  The platform route table, or nil when none is stored. Its `enabled` switch
  and entries decide whether it applies (`SalixAgent.TaskRouting.effective/1`).
  """
  @spec routing() :: map() | nil
  def routing do
    case get() do
      {:ok, %{"routing" => %{} = policy}} -> policy
      _ -> nil
    end
  end

  @doc """
  Replace the platform route table, only while the stored one is still
  `expected` (the table the editor read). The caller validates its shape as a
  route table (`SalixIM.TaskModelSelection.validate/1`); here each entry must
  name a model of the `worker` tier (`routed_model?/1`) and the table may name
  no Profile.
  """
  @spec put_routing(map() | nil, map() | nil) :: {:ok, map() | nil} | {:error, term()}
  def put_routing(expected, policy) do
    with :ok <- validate_routing(policy),
         {:ok, current, etag} <- read(),
         true <- current["routing"] == expected || {:error, :conflict},
         {:ok, settings} <- write(Map.put(current, "routing", policy), etag) do
      {:ok, settings["routing"]}
    end
  end

  @doc "Whether `choice` is a model the platform route table returns for the `worker` tier."
  def routed_model?(%{"kind" => "platform", "tier" => "worker", "model" => model} = choice),
    do:
      Map.keys(choice) -- ~w(kind tier model reasoning_effort) == [] and text?(model) and
        optional(choice["reasoning_effort"], &(text?(&1) and byte_size(&1) <= 32))

  def routed_model?(_choice), do: false

  @doc "Whether `choice` is a platform-served catalog model for an Agent tier."
  @spec platform_model_choice?(term()) :: boolean()
  def platform_model_choice?(%{"kind" => "platform", "tier" => tier, "model" => model} = choice)
      when tier in @agent_tiers do
    Map.keys(choice) -- ~w(kind tier model reasoning_effort) == [] and text?(model) and
      optional(choice["reasoning_effort"], &(text?(&1) and byte_size(&1) <= 32))
  end

  def platform_model_choice?(_choice), do: false

  defp validate_routing(nil), do: :ok

  defp validate_routing(%{"mode" => "routes", "entries" => entries} = policy)
       when is_list(entries) do
    if not Map.has_key?(policy, "profile_id") and Enum.all?(entries, &routed_model?(&1["model"])),
      do: :ok,
      else: {:error, :invalid_platform_routing}
  end

  defp validate_routing(_policy), do: {:error, :invalid_platform_routing}

  @doc "The LLM options of a tier, or `{:error, :platform_model_unconfigured}`."
  @spec llm(String.t()) :: {:ok, map()} | {:error, term()}
  def llm(tier) when tier in @tiers do
    if configured?(tier) do
      with {:ok, record} <- record(tier),
           {:ok, llm} when is_map(llm) or is_list(llm) <-
             SalixAgent.ModelChoice.llm_config(record) do
        llm = Map.new(llm, fn {key, value} -> {to_string(key), value} end)

        case get() do
          {:ok, %{"tiers" => %{^tier => %{"fallback_model" => model}}}} when is_binary(model) ->
            {:ok, Map.put(llm, "fallback_model", model)}

          _ ->
            {:ok, llm}
        end
      end
    else
      {:error, :platform_model_unconfigured}
    end
  end

  @doc "The settings: `%{\"name\" => ..., \"tiers\" => %{tier => entry}}`."
  @spec get() :: {:ok, map()} | {:error, term()}
  def get do
    SalixStore.ReadScope.fetch({:platform_models}, fn ->
      case read() do
        {:ok, settings, _etag} -> {:ok, settings}
        error -> error
      end
    end)
  end

  @doc "The members' name for the platform model."
  def name do
    case get() do
      {:ok, %{"name" => name}} when is_binary(name) and name != "" -> name
      _ -> @default_name
    end
  end

  @doc "Whether a tier names an internal model."
  def configured?(tier) do
    match?({:ok, %{"tiers" => %{^tier => %{}}}}, get())
  end

  @doc """
  Replace the name and tiers; the route table stays. Each tier is an entry or
  `nil` to clear it; an entry needs a platform Profile and a model id.
  """
  @spec put(map()) :: {:ok, map()} | {:error, term()}
  def put(settings), do: put(settings, nil)

  @doc "Replace the name and tiers only if the settings still match the expected snapshot."
  def put(%{} = settings, expected) do
    with {:ok, tiers} <- validate_tiers(settings["tiers"] || %{}),
         {:ok, current, etag} <- read(),
         true <- (is_nil(expected) or current == expected) || {:error, :conflict} do
      next =
        current
        |> Map.take(["routing"])
        |> Map.put("tiers", tiers)
        |> then(fn s ->
          case settings["name"] do
            name when is_binary(name) and name != "" and byte_size(name) <= 100 ->
              Map.put(s, "name", name)

            _ ->
              s
          end
        end)

      write(next, etag)
    end
  end

  def put(_settings, _expected), do: {:error, :invalid_platform_models}

  defp write(next, etag) do
    next = Map.reject(next, fn {_key, value} -> is_nil(value) end)
    body = Jason.encode!(next)

    result =
      if etag,
        do: S3.put(Keys.ctl_system_platform_models(), body, if_match: etag),
        else: S3.put(Keys.ctl_system_platform_models(), body, if_none_match: "*")

    case result do
      {:ok, _} -> {:ok, next}
      {:error, :precondition_failed} -> {:error, :conflict}
      {:error, _} = error -> error
    end
  end

  @doc """
  The model record a tier stands for, as `SalixAgent.ModelChoice.record/2`
  answers one: the internal model at its platform Profile's endpoint, with
  that Profile's key. It has no `tenant_id`, so its calls are platform-funded.
  Members never receive it; `SalixAgent.ModelChoice.public_json/1` shows only
  the platform model's name.
  """
  @spec record(String.t()) :: {:ok, map()} | {:error, term()}
  def record(tier) when is_binary(tier) do
    with true <- tier in @tiers || {:error, :invalid_model_configuration},
         {:ok, %{"tiers" => %{^tier => entry}} = settings} <- get() do
      tier_record(tier, entry, settings["name"] || @default_name)
    else
      {:ok, _settings} -> {:error, :platform_model_unconfigured}
      {:error, _} = error -> error
    end
  end

  def record(_tier), do: {:error, :invalid_model_configuration}

  @doc "Resolve a proposed transcription tier with the same configuration as the runtime."
  def transcription_config(entry) do
    with {:ok, record} <- tier_record("transcription", entry, @default_name) do
      SalixAgent.ModelChoice.llm_config(record)
    end
  end

  defp tier_record(tier, entry, name) do
    platform = AccountPool.platform_tenant()

    with {:ok, record} <- Store.get(platform, entry["profile_id"]),
         false <- record["disabled"] == true,
         {:ok, protocol, endpoint} <- endpoint(record, entry["protocol"]),
         {:ok, credentials} <- Store.open(platform, record["id"], record["credentials"]) do
      {:ok,
       %{
         "name" => name,
         "model" => entry["model"],
         "platform_tier" => tier,
         "provider" => if(record["source"] != "custom", do: record["source"]),
         "provider_config" =>
           %{
             "base_url" => endpoint,
             "protocol" => protocol,
             "reasoning_effort" => entry["reasoning_effort"]
           }
           |> Map.merge(auth(record, protocol, credentials["api_key"]))
           |> put_headers(SalixAgent.ProviderAdapters.headers(record["source"]))
           |> Models.put_anthropic_stream_efforts(entry["model"], record)
           |> Map.reject(fn {_key, value} -> is_nil(value) end),
         "max_tokens" => entry["max_tokens"] || 32_000,
         "context_tokens" => entry["context_tokens"] || 0,
         "supports_images" => entry["images"] == true
       }}
    else
      true -> {:error, :platform_model_unavailable}
      {:error, :not_found} -> {:error, :platform_model_unavailable}
      {:error, _} = error -> error
      _ -> {:error, :platform_model_unavailable}
    end
  end

  @doc """
  The `worker` tier's record and runtime for the profile lent to a Workload's
  station. The platform proxy (`SalixWeb.StationLLM`) serves Responses for Codex.
  """
  @spec station_tier() :: {:ok, map()} | {:error, term()}
  def station_tier do
    with {:ok, template} <- record("worker"),
         protocol = get_in(template, ["provider_config", "protocol"]),
         runtime when is_binary(runtime) <- StationRuntime.platform_runtime(protocol) do
      {:ok, Map.put(template, "station_runtime", runtime)}
    else
      {:error, _} = error -> error
      _ -> {:error, :platform_model_not_responses}
    end
  end

  @doc """
  The model record of a platform-served catalog model (either chosen for a
  Team Workspace or returned by the platform route table for the `worker`
  tier). It resolves to a `platform_only` catalog route dispatched through
  `SalixAgent.AccountPool.dispatch_catalog/4` so credentials are unsealed only
  at dispatch time, multiple platform keys fail over before output, and the
  `platform_admit` gate runs with no tenant fallback. Like `record/1`, it has
  no `tenant_id`, so members see only the platform model's name.
  """
  @spec routed_record(String.t(), String.t() | nil, String.t()) ::
          {:ok, map()} | {:error, term()}
  def routed_record(model, effort \\ nil, tier \\ "worker")

  def routed_record(model, effort, tier) when is_binary(model) and tier in @agent_tiers do
    platform = AccountPool.platform_tenant()

    with {:ok, info} <- model_info(platform, model),
         effort = Models.stored_effort(info, effort),
         true <-
           (is_nil(effort) or effort in (info["efforts"] || [])) ||
             {:error, :invalid_model_configuration},
         {:ok, key, request, _protocol} <- AccountPool.platform_key(model) do
      {:ok,
       %{
         "name" => name(),
         "model" => request,
         "platform_tier" => tier,
         "platform_model" => model,
         "provider" => if(key["source"] != "custom", do: key["source"]),
         "provider_config" =>
           %{
             "catalog_model" => model,
             "platform" => true,
             "platform_only" => true,
             "reasoning_effort" => effort
           }
           |> Map.reject(fn {_, value} -> is_nil(value) end),
         "max_tokens" => min(info["max_tokens"] || 32_000, 128_000),
         "context_tokens" => info["context_tokens"] || 0,
         "supports_images" => info["images"] == true
       }}
    else
      {:error, _} = error -> error
      _ -> {:error, :platform_model_unavailable}
    end
  end

  def routed_record(_model, _effort, _tier), do: {:error, :invalid_model_configuration}

  @doc """
  What the platform knows of a model its keys may serve: the catalog entry,
  else the platform Custom endpoint's, shaped like a catalog entry.
  """
  @spec model_info(String.t()) :: {:ok, map()} | {:error, term()}
  def model_info(model) when is_binary(model),
    do: model_info(AccountPool.platform_tenant(), model)

  def model_info(_model), do: {:error, :platform_model_unavailable}

  defp model_info(platform, model) do
    case SalixAgent.Models.get(model) do
      {:ok, info} ->
        {:ok, info}

      _ ->
        with {:error, _} <- AccountPool.custom_model(platform, model),
             do: {:error, :platform_model_unavailable}
    end
  end

  defp put_headers(config, headers) when headers == %{}, do: config
  defp put_headers(config, headers), do: Map.put(config, "default_headers", headers)

  defp endpoint(%{"endpoints" => endpoints}, protocol) when is_map(endpoints) do
    protocol = protocol || endpoints |> Map.keys() |> Enum.sort() |> List.first()

    case endpoints[protocol] do
      url when is_binary(url) and url != "" -> {:ok, protocol, url}
      _ -> {:error, :platform_model_unavailable}
    end
  end

  defp endpoint(_record, _protocol), do: {:error, :platform_model_unavailable}

  # As a member's own key: Anthropic with a bearer scheme takes a token.
  defp auth(record, "anthropic", key) when is_binary(key) and key != "" do
    if record["auth"] == "bearer", do: %{"auth_token" => key}, else: %{"api_key" => key}
  end

  defp auth(_record, _protocol, key) when is_binary(key) and key != "", do: %{"api_key" => key}
  defp auth(_record, _protocol, _key), do: %{}

  defp validate_tiers(tiers) when is_map(tiers) do
    Enum.reduce_while(tiers, {:ok, %{}}, fn {tier, entry}, {:ok, acc} ->
      cond do
        tier not in @tiers ->
          {:halt, {:error, :invalid_platform_models}}

        is_nil(entry) ->
          {:cont, {:ok, acc}}

        is_map(entry) ->
          case validate_entry(entry) do
            {:ok, entry} -> {:cont, {:ok, Map.put(acc, tier, entry)}}
            error -> {:halt, error}
          end

        true ->
          {:halt, {:error, :invalid_platform_models}}
      end
    end)
  end

  defp validate_tiers(_), do: {:error, :invalid_platform_models}

  defp validate_entry(entry) do
    entry = Map.take(entry, @entry_fields)

    valid =
      text?(entry["profile_id"]) and text?(entry["model"]) and
        optional(entry["protocol"], &(&1 in ~w(responses chat_completions anthropic))) and
        optional(entry["reasoning_effort"], &text?/1) and
        optional(entry["context_tokens"], &positive?/1) and
        optional(entry["max_tokens"], &positive?/1) and
        optional(entry["images"], &is_boolean/1) and
        optional(entry["fallback_model"], &text?/1)

    if valid,
      do: {:ok, Map.reject(entry, fn {_key, value} -> is_nil(value) end)},
      else: {:error, :invalid_platform_models}
  end

  defp text?(value), do: is_binary(value) and value != "" and byte_size(value) <= 200
  defp positive?(value), do: is_integer(value) and value > 0 and value <= 10_000_000
  defp optional(nil, _check), do: true
  defp optional(value, check), do: check.(value)

  defp read do
    case S3.get(Keys.ctl_system_platform_models()) do
      {:ok, %{body: body, etag: etag}} ->
        case Jason.decode(body) do
          {:ok, map} when is_map(map) -> {:ok, Map.take(map, ~w(name tiers routing)), etag}
          _ -> {:error, :invalid_platform_models}
        end

      {:error, :not_found} ->
        {:ok, %{}, nil}

      {:error, _} = error ->
        error
    end
  end
end
