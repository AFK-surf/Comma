defmodule SalixAgent.Models do
  @moduledoc """
  The model catalog: which models exist, and how each source asks for them.

  A model has three names. Its catalog id says which model it is, whichever
  source serves it. Each source has a request id for it: `gpt-5.5` is
  `gpt-5.5` at OpenAI and `openai/gpt-5.5` at OpenRouter. Its display name is
  for people, and its family names the line it belongs to across versions
  (Opus 4.8 and Opus 5 are both `Opus`). A source is what a Profile connects to: an API-key provider or a
  subscription plan.

  The catalog is platform data. `scripts/generate-model-catalog.mjs` reads the
  committed models.dev snapshot with Cue-owned source mappings and subscription limits.
  A model with context price tiers has a `context_threshold_tokens` field for
  the first price break. The full list of price tiers remains in `price_tiers`.
  The catalog holds no tenant data and no credentials.
  """

  @path Path.expand("../../priv/model_catalog.json", __DIR__)
  @external_resource @path
  @catalog @path |> File.read!() |> Jason.decode!()
  @generated_from @catalog["generated_from"]
  @sources @catalog["sources"]
  @list @catalog["models"]
  @by_id Map.new(@list, &{&1["id"], &1})
  anthropic_efforts =
    for model <- @list,
        model["vendor"] == "anthropic",
        id = model["id"],
        routes = Map.values(model["routes"]) ++ Map.values(model["listed_routes"] || %{}),
        aliases = for(%{"protocol" => "anthropic", "model" => request} <- routes, do: request),
        alias_id <- [id, String.replace(id, ".", "-") | aliases],
        into: %{} do
      {alias_id, model["efforts"]}
    end

  @anthropic_efforts anthropic_efforts

  # A fixed Cloudflare tier can request Vertex directly. Use Google's request
  # id for that alias, keeping the catalog's outbound gateway route unchanged.
  @vertex_aliases for %{"vendor" => "google", "routes" => routes, "id" => id} <- @list,
                      %{
                        "google" => %{"model" => "gemini-" <> _ = request},
                        "cloudflare-ai-gateway" => _
                      } <- [routes],
                      into: %{},
                      do: {"google-vertex-ai/google/" <> request, id}

  @doc false
  def vertex_aliases, do: @vertex_aliases

  # `{source, downcased request id} => catalog id`. Two catalog models that
  # share a request id at one source would make a route ambiguous: the
  # catalog fails to compile.
  aliases =
    Map.new(@vertex_aliases, fn {request, id} ->
      {{"cloudflare-ai-gateway", String.downcase(request)}, id}
    end)

  route_ids =
    for model <- @list,
        {source, %{"model" => request}} <-
          Map.to_list(model["routes"]) ++ Map.to_list(model["listed_routes"] || %{}),
        # Historical production GLM-5.2 routes use the Fireworks request ID.
        reduce:
          Map.merge(aliases, %{
            {"openai", "accounts/fireworks/models/glm-5p2"} => "glm-5-2",
            {"fireworks", "accounts/fireworks/models/glm-5p2"} => "glm-5-2"
          }) do
      acc ->
        key = {source, String.downcase(request)}
        id = model["id"]

        case acc do
          %{^key => other} when other != id ->
            raise "model catalog route #{inspect(key)} names #{other} and #{id}"

          _ ->
            Map.put(acc, key, id)
        end
    end

  @route_ids route_ids

  # Billing provider names (`SalixAgent.LLMProvider.normalize_provider/1`)
  # that differ from catalog source ids.
  @provider_sources %{
    "gemini" => ["gemini", "google"],
    "kimi" => ["kimi", "moonshotai", "moonshotai-cn", "kimi-code"],
    "glm" => ["glm", "zai", "zai-coding-cn"]
  }
  @recent_months 3

  @doc "The price and model data the catalog was generated from."
  def generated_from, do: @generated_from

  @doc "Sources by id: `%{\"name\" => ..., \"kind\" => \"api_key\" | \"subscription\"}`."
  def sources, do: @sources

  def source(id) when is_binary(id), do: Map.fetch(@sources, id)
  def source(_), do: :error

  @doc "Catalog models in maker order, each with its `id`."
  def list, do: @list

  @doc "How many months a model stays listed in model pickers."
  def recent_months, do: @recent_months

  @doc "Whether `model` was released within the last #{@recent_months} months of `as_of`."
  def recent?(model, as_of \\ SystemsClock.utc_now()) do
    cutoff = Date.shift(as_date(as_of), month: -@recent_months)
    released_on_or_after?(model, cutoff)
  end

  @doc "Whether a discovered model can appear in pickers given its optional release date."
  def discovery_listed?(info, as_of) do
    case discovery_date(info["release_date"]) do
      nil -> true
      date -> recent?(%{"release_date" => date}, as_of)
    end
  end

  @doc "The canonical release date a discovery listing may supply."
  def discovery_date(date) when is_binary(date) and byte_size(date) == 10 do
    case Date.from_iso8601(date) do
      {:ok, parsed} -> if Date.to_iso8601(parsed) == date, do: date
      _ -> nil
    end
  end

  def discovery_date(_date), do: nil

  @doc """
  Catalog models offered in model pickers: those released within the last
  #{@recent_months} months of `as_of`. Older models stay in `list/0` and
  `get/1` so stored choices, routes and pricing keep working.
  """
  def listed(as_of \\ SystemsClock.utc_now()) do
    cutoff = Date.shift(as_date(as_of), month: -@recent_months)
    Enum.filter(@list, &released_on_or_after?(&1, cutoff))
  end

  @doc "Filter `models` to those within the active #{@recent_months}-month window of `as_of`."
  def filter_recent(models, as_of \\ SystemsClock.utc_now()) when is_list(models) do
    cutoff = Date.shift(as_date(as_of), month: -@recent_months)
    Enum.filter(models, &released_on_or_after?(&1, cutoff))
  end

  @doc """
  Annotate `models` (defaulting to the full catalog) with `"listed"` (`true`
  within the active #{@recent_months}-month window, `false` otherwise) so
  clients keep the full catalog for names, routes and existing selections while
  hiding older models from pickers.
  """
  def with_listed(models \\ @list, as_of \\ SystemsClock.utc_now()) when is_list(models) do
    cutoff = Date.shift(as_date(as_of), month: -@recent_months)
    Enum.map(models, &Map.put(&1, "listed", released_on_or_after?(&1, cutoff)))
  end

  defp released_on_or_after?(%{"release_date" => date}, cutoff) when is_binary(date) do
    case Date.from_iso8601(date) do
      {:ok, released} -> Date.compare(released, cutoff) != :lt
      _ -> false
    end
  end

  defp released_on_or_after?(_model, _cutoff), do: false

  defp as_date(%Date{} = date), do: date
  defp as_date(%DateTime{} = dt), do: DateTime.to_date(dt)
  defp as_date(%NaiveDateTime{} = dt), do: NaiveDateTime.to_date(dt)

  def get(id) when is_binary(id), do: Map.fetch(@by_id, id)

  def get(_), do: :error

  @doc "The effort a stored model choice can still use."
  def stored_effort(%{"vendor" => "anthropic", "efforts" => []}, effort)
      when effort in ["low", "medium", "high"],
      do: nil

  def stored_effort(_model, effort), do: effort

  @doc "The declared effort levels for a model on the Anthropic streaming route."
  def anthropic_stream_efforts(model, profile \\ nil)

  def anthropic_stream_efforts(model, %{"source" => "custom"} = profile),
    do: get_in(profile, ["model_info", model, "efforts"]) || []

  def anthropic_stream_efforts(model, profile) when is_binary(model) do
    case anthropic_catalog_efforts(model) do
      {:ok, efforts} -> efforts
      :error -> claude_listing_efforts(model, profile)
    end
  end

  def anthropic_stream_efforts(_model, _profile), do: []

  defp anthropic_catalog_efforts(model) do
    case Map.fetch(@anthropic_efforts, model) do
      {:ok, _} = found ->
        found

      :error ->
        model = model |> SalixAgent.Profiles.model_key() |> String.replace(".", "-")
        Map.fetch(@anthropic_efforts, model)
    end
  end

  defp claude_listing_efforts(
         model,
         %{"credential" => "subscription", "source" => "claude"} = profile
       ),
       do: get_in(profile, ["model_info", model, "efforts"]) || []

  defp claude_listing_efforts(_model, _profile), do: []

  @doc "Carry the selected Anthropic route's effort levels to the request encoder."
  def put_anthropic_stream_efforts(opts, model, profile \\ nil)

  def put_anthropic_stream_efforts(%{"protocol" => "anthropic"} = opts, model, profile),
    do: Map.put(opts, "anthropic_stream_efforts", anthropic_stream_efforts(model, profile))

  def put_anthropic_stream_efforts(opts, _model, _profile), do: opts

  @doc """
  The request id and wire protocol a source uses for a catalog model. A plan's
  route that only an account listing the model serves (`listed_routes`) comes
  back marked `"listed_only" => true`.
  """
  def route(model_id, source_id) do
    with {:ok, model} <- get(model_id) do
      case model do
        %{"routes" => %{^source_id => route}} -> {:ok, route}
        %{"listed_routes" => %{^source_id => route}} -> {:ok, Map.put(route, "listed_only", true)}
        _ -> :error
      end
    else
      _ -> :error
    end
  end

  @doc """
  The catalog id of the model that `provider` serves for `request_model`,
  the id an outbound request names (`~deepseek/deepseek-flash-latest` at
  `openrouter` is `deepseek-flash`). Without a matching route, a request
  that names a catalog id itself maps to it when that model's vendor is the
  provider. `:error` otherwise.
  """
  @spec catalog_id(term(), term()) :: {:ok, String.t()} | :error
  def catalog_id(provider, request_model)
      when is_binary(provider) and is_binary(request_model) do
    provider = provider |> String.trim() |> String.downcase()
    request = String.trim(request_model)
    sources = Map.get(@provider_sources, provider, [provider])

    Enum.find_value(sources, fn source ->
      case Map.fetch(@route_ids, {source, String.downcase(request)}) do
        {:ok, id} -> {:ok, id}
        :error -> nil
      end
    end) ||
      case Map.fetch(@by_id, request) do
        {:ok, %{"vendor" => vendor}} -> if vendor in sources, do: {:ok, request}, else: :error
        :error -> :error
      end
  end

  def catalog_id(_provider, _request_model), do: :error

  @doc """
  Whether a hosted model policy (`BillingCore.HostedModels`) allows the
  catalog model `id`: an `unrestricted` policy allows every model; an
  allowlist allows the ids in `models` and the catalog models whose
  `(vendor, family)` is in `families`, matched exactly.
  """
  @spec policy_allows?(map(), String.t()) :: boolean()
  def policy_allows?(%{"mode" => "unrestricted"}, _id), do: true

  def policy_allows?(%{"mode" => "allowlist"} = policy, id) when is_binary(id) do
    id in (policy["models"] || []) or
      case get(id) do
        {:ok, %{"vendor" => vendor, "family" => family}} ->
          %{"vendor" => vendor, "family" => family} in (policy["families"] || [])

        _ ->
          false
      end
  end

  def policy_allows?(_policy, _id), do: false

  @doc """
  The catalog ids an allowlist policy names: its `models` that are in the
  catalog and every catalog model of its `families`, in catalog order.
  `:all` for an unrestricted policy.
  """
  @spec policy_model_ids(map()) :: [String.t()] | :all
  def policy_model_ids(%{"mode" => "unrestricted"}), do: :all

  def policy_model_ids(policy) when is_map(policy) do
    for model <- @list, policy_allows?(policy, model["id"]), do: model["id"]
  end

  @doc "Catalog models that at least one of the given sources serves."
  def served_by(source_ids) do
    wanted = MapSet.new(source_ids)

    Enum.filter(list(), fn model ->
      Enum.any?(Map.keys(model["routes"]), &MapSet.member?(wanted, &1))
    end)
  end
end
