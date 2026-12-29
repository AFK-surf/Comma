defmodule BillingCore.PricingCoverage do
  @moduledoc """
  Pricing coverage checks for LLM and media routes.

  Reuses `BillingCore.Pricing.catalog_identities/2`,
  `BillingCore.Pricing.component_candidates/1`, and
  `BillingCore.Pricing.context_tiered?/2` so pre-flight checks (admin hosted
  model validation, runtime guards, and CI contract tests) match settlement in
  `BillingCore.RepoCharges` 1:1.

  Platform admission invariant for Anthropic/Claude routes (including routes
  hosted on `openrouter`, `cloudflare-ai-gateway`, `vercel-ai-gateway`,
  `opencode`, and `azure-openai`): whenever `cache_write` is required, or when
  `model_meta` omits explicit `price` / `components` metadata, `cache_write_1h`
  is required as well because Salix marks Claude prompts for one-hour cache
  writes (`BillingCore.LLMMetering`).
  """

  alias BillingCore.Pricing
  alias BillingCore.PricingCoverage.Cache

  @token_components ~w(input output cache_read cache_write cache_write_1h)
  @context_tiers ~w(short_context long_context)
  @query_timeout 1_000
  @default_cache_ttl_ms 60_000
  @negative_cache_ttl_ms 5_000

  @type coverage_result :: %{
          priced_components: [String.t()],
          missing_components: [String.t()],
          required_components: [String.t()],
          complete?: boolean()
        }

  @doc """
  The LLM token components required to settle `(provider, sku)` without
  `:missing_pricing`.

  Always requires `"input"` and `"output"`, adds any token components declared
  in `model_meta` (`"price"` / `:price` map keys or `"components"` /
  `:components` list), requires `"cache_write_1h"` for Anthropic/Claude routes
  whenever `"cache_write"` is required or `model_meta` omits explicit
  `price` / `components` metadata, and expands every bare token component into
  `":short_context"` and `":long_context"` when
  `BillingCore.Pricing.context_tiered?/2` is true.
  """
  @spec required_components(String.t(), String.t(), map()) :: [String.t()]
  def required_components(provider, sku, model_meta \\ %{})
      when is_binary(provider) and is_binary(sku) and is_map(model_meta) do
    declared = declared_components(model_meta)
    base = order_components(~w(input output) ++ declared)

    with_1h =
      if needs_cache_write_1h?(provider, sku, model_meta, base) do
        order_components(base ++ ["cache_write_1h"])
      else
        base
      end

    expand_context_tiers(provider, sku, with_1h)
  end

  @doc """
  Check whether `(provider, sku)` has active LLM token pricing covering all
  required components at `opts[:at]` (default `SystemsClock.utc_now()`).

  Options:
    * `:at` - `DateTime.t()` at which prices must be effective.
    * `:repo` - Ecto repo (defaults to `BillingCore.Repo`).
    * `:sql_runner` - SQL runner module (defaults to `Ecto.Adapters.SQL`).
    * `:billing_account_id` - optional account id (defaults to `nil`, used when
      `:catalog` is supplied; `meter_pricing_catalog` stores global catalog rows).
    * `:catalog` - optional in-memory pricing catalog list (bypasses SQL;
      accepts atom or string values for `:resource_kind`, `:provider`, `:sku`,
      `:component`, and `:meter_unit`).
    * `:model_meta` - optional model metadata map (e.g. `SalixAgent.Models`
      entry) passed to `required_components/3`.
    * `:required_components` - optional explicit list of required component
      names; bare token components are still expanded through
      `BillingCore.Pricing.context_tiered?/2` when true.
  """
  @spec check_llm_route(String.t(), String.t(), keyword()) ::
          {:ok, coverage_result()} | {:error, :pricing_lookup_unavailable}
  def check_llm_route(provider, sku, opts \\ [])
      when is_binary(provider) and is_binary(sku) and is_list(opts) do
    at = Keyword.get(opts, :at) || SystemsClock.utc_now()
    model_meta = Keyword.get(opts, :model_meta) || %{}

    required =
      case Keyword.get(opts, :required_components) do
        list when is_list(list) ->
          list
          |> Enum.map(&to_string/1)
          |> Enum.reject(&(&1 == ""))
          |> then(&expand_context_tiers(provider, sku, &1))

        nil ->
          required_components(provider, sku, model_meta)
      end

    universe = resolvable_universe(provider, sku, required)

    case Keyword.fetch(opts, :catalog) do
      {:ok, catalog} when is_list(catalog) ->
        account_id = Keyword.get(opts, :billing_account_id) || ""
        check_in_memory(catalog, account_id, provider, sku, at, required, universe)

      :error ->
        with {:ok, available_rows} <- fetch_active_rows(provider, sku, at, required, opts) do
          priced =
            universe
            |> Enum.filter(&component_covered?(available_rows, provider, sku, &1))
            |> Enum.sort()

          missing =
            Enum.reject(required, &component_covered?(available_rows, provider, sku, &1))

          {:ok,
           %{
             priced_components: priced,
             missing_components: missing,
             required_components: required,
             complete?: missing == []
           }}
        end
    end
  end

  @doc """
  Check active prices for an image, video, audio, or 3D route.

  Pass the meter's required `{component, meter_unit}` pairs as
  `:required_components`. The time, repo, and in-memory catalog options work
  as in `check_llm_route/3`. Coverage verifies presence, not the price amount.
  """
  @spec check_media_route(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, coverage_result()} | {:error, :pricing_lookup_unavailable}
  def check_media_route(kind, provider, sku, opts)
      when kind in ~w(image video audio 3d) and is_binary(provider) and is_binary(sku) do
    [_ | _] = required = opts |> Keyword.fetch!(:required_components) |> Enum.uniq()
    at = opts[:at] || SystemsClock.utc_now()

    lookups =
      Enum.map(required, fn {component, meter_unit} ->
        %{
          resource_kind: kind,
          provider: provider,
          sku: sku,
          component: component,
          meter_unit: meter_unit
        }
      end)

    with {:ok, priced} <- priced_media_components(lookups, at, opts) do
      missing = lookups -- priced

      {:ok,
       %{
         priced_components: priced |> Enum.map(& &1.component) |> Enum.uniq() |> Enum.sort(),
         missing_components: missing |> Enum.map(& &1.component) |> Enum.uniq(),
         required_components: lookups |> Enum.map(& &1.component) |> Enum.uniq(),
         complete?: missing == []
       }}
    end
  end

  defp priced_media_components(lookups, at, opts) do
    case Keyword.fetch(opts, :catalog) do
      {:ok, catalog} ->
        account_id = opts[:billing_account_id] || ""

        {:ok,
         Enum.filter(
           lookups,
           &match?({:ok, _}, Pricing.resolve_component(catalog, account_id, &1, at))
         )}

      :error ->
        statement = """
        SELECT provider, sku, component, meter_unit
        FROM meter_pricing_catalog
        WHERE resource_kind = $1
          AND (provider, sku) IN (SELECT * FROM unnest($2::text[], $3::text[]))
          AND (component, meter_unit) IN (SELECT * FROM unnest($4::text[], $5::text[]))
          AND effective_at <= $6
          AND (expires_at IS NULL OR expires_at > $6)
        """

        [route | _] = lookups

        {providers, skus} =
          route.provider |> Pricing.catalog_identities(route.sku) |> Enum.unzip()

        components = Enum.map(lookups, & &1.component)
        units = Enum.map(lookups, & &1.meter_unit)

        case query(opts, statement, [route.resource_kind, providers, skus, components, units, at]) do
          {:ok, rows} ->
            active = MapSet.new(rows)

            priced =
              Enum.filter(lookups, fn lookup ->
                Enum.any?(Pricing.component_candidates(lookup), fn {p, s, c} ->
                  MapSet.member?(active, [p, s, c, lookup.meter_unit])
                end)
              end)

            {:ok, priced}

          {:error, _reason} ->
            {:error, :pricing_lookup_unavailable}
        end
    end
  end

  defp check_in_memory(catalog, account_id, provider, sku, at, required, universe) do
    covered? = fn component ->
      lookup = %{
        resource_kind: "llm",
        provider: provider,
        sku: sku,
        component: component,
        meter_unit: "token"
      }

      match?({:ok, _}, Pricing.resolve_component(catalog, account_id, lookup, at))
    end

    priced = universe |> Enum.filter(covered?) |> Enum.sort()
    missing = Enum.reject(required, covered?)

    {:ok,
     %{
       priced_components: priced,
       missing_components: missing,
       required_components: required,
       complete?: missing == []
     }}
  end

  defp fetch_active_rows(provider, sku, at, required, opts) do
    identities = Pricing.catalog_identities(provider, sku)
    repo = opts[:repo] || SystemsRuntime.get_env(:billing_core, :repo, BillingCore.Repo)
    ttl_ms = effective_cache_ttl_ms(opts)
    cache_key = {repo, identities}

    if ttl_ms > 0 do
      case cached_active_rows(cache_key) do
        {:ok, rows} ->
          {:ok, rows}

        :miss ->
          case query_active_rows(identities, at, opts) do
            {:ok, rows, earliest_expiry} ->
              entry_ttl_ms =
                cache_entry_ttl_ms(ttl_ms, rows, earliest_expiry, at, provider, sku, required)

              if entry_ttl_ms > 0 do
                Cache.put(cache_key, {rows, earliest_expiry}, entry_ttl_ms)
              end

              {:ok, rows}

            {:error, :pricing_lookup_unavailable} = error ->
              error
          end
      end
    else
      with {:ok, rows, _earliest_expiry} <- query_active_rows(identities, at, opts) do
        {:ok, rows}
      end
    end
  end

  defp cached_active_rows(cache_key) do
    case Cache.get(cache_key) do
      {:ok, {rows, earliest_expiry}} ->
        if is_nil(earliest_expiry) or
             DateTime.compare(SystemsClock.utc_now(), earliest_expiry) == :lt do
          {:ok, rows}
        else
          Cache.delete(cache_key)
          :miss
        end

      :miss ->
        :miss
    end
  end

  defp cache_entry_ttl_ms(ttl_ms, rows, earliest_expiry, at, provider, sku, required) do
    incomplete? =
      MapSet.size(rows) == 0 or
        Enum.any?(required, &(not component_covered?(rows, provider, sku, &1)))

    base_ttl_ms = if incomplete?, do: min(ttl_ms, @negative_cache_ttl_ms), else: ttl_ms

    case earliest_expiry do
      nil ->
        base_ttl_ms

      %DateTime{} = exp ->
        now_after = SystemsClock.utc_now()

        remaining_ms =
          min(
            DateTime.diff(exp, at, :millisecond),
            DateTime.diff(exp, now_after, :millisecond)
          )

        min(base_ttl_ms, remaining_ms)
    end
  end

  defp query_active_rows(identities, at, opts) do
    providers = Enum.map(identities, &elem(&1, 0))
    skus = Enum.map(identities, &elem(&1, 1))

    statement = """
    SELECT provider, sku, component,
           CASE WHEN BOOL_OR(expires_at IS NULL) THEN NULL ELSE MAX(expires_at) END AS component_expires_at
    FROM meter_pricing_catalog
    WHERE resource_kind = 'llm'
      AND meter_unit = 'token'
      AND (provider, sku) IN (SELECT * FROM unnest($1::text[], $2::text[]))
      AND effective_at <= $3
      AND (expires_at IS NULL OR expires_at > $3)
    GROUP BY provider, sku, component
    """

    case query(opts, statement, [providers, skus, at]) do
      {:ok, rows} ->
        row_set = MapSet.new(rows, fn [p, s, c, _exp] -> {p, s, c} end)

        earliest_expiry =
          rows
          |> Enum.map(fn [_p, _s, _c, exp] -> exp end)
          |> Enum.reject(&is_nil/1)
          |> Enum.min(DateTime, fn -> nil end)

        {:ok, row_set, earliest_expiry}

      {:error, _reason} ->
        {:error, :pricing_lookup_unavailable}
    end
  end

  defp effective_cache_ttl_ms(opts) do
    cond do
      Keyword.get(opts, :cache) == false ->
        0

      not is_nil(Keyword.get(opts, :at)) ->
        0

      not is_nil(Keyword.get(opts, :sql_runner)) ->
        0

      true ->
        case Keyword.get(opts, :cache_ttl_ms) do
          ttl when is_integer(ttl) ->
            ttl

          _ ->
            SystemsRuntime.get_env(
              :billing_core,
              :pricing_coverage_cache_ttl_ms,
              @default_cache_ttl_ms
            )
        end
    end
  end

  defp component_covered?(available_rows, provider, sku, component) do
    %{provider: provider, sku: sku, component: component}
    |> Pricing.component_candidates()
    |> Enum.any?(&MapSet.member?(available_rows, &1))
  end

  defp expand_context_tiers(provider, sku, components) do
    if Pricing.context_tiered?(provider, sku) do
      components
      |> Enum.flat_map(fn component ->
        if component in @token_components do
          Enum.map(@context_tiers, &(component <> ":" <> &1))
        else
          [component]
        end
      end)
      |> Enum.uniq()
    else
      Enum.uniq(components)
    end
  end

  defp resolvable_universe(provider, sku, required) do
    base =
      if Pricing.context_tiered?(provider, sku) do
        for component <- @token_components, tier <- @context_tiers, do: component <> ":" <> tier
      else
        @token_components
      end

    Enum.uniq(base ++ required)
  end

  defp declared_components(model_meta) do
    price_keys =
      case Map.get(model_meta, "price") || Map.get(model_meta, :price) do
        price when is_map(price) ->
          price
          |> Map.keys()
          |> Enum.map(&to_string/1)
          |> Enum.filter(&(&1 in @token_components))

        _ ->
          []
      end

    explicit =
      case Map.get(model_meta, "components") || Map.get(model_meta, :components) do
        list when is_list(list) ->
          list
          |> Enum.map(&to_string/1)
          |> Enum.reject(&(&1 == ""))

        _ ->
          []
      end

    price_keys ++ explicit
  end

  defp has_explicit_component_spec?(model_meta) do
    is_map(Map.get(model_meta, "price") || Map.get(model_meta, :price)) or
      is_list(Map.get(model_meta, "components") || Map.get(model_meta, :components))
  end

  defp order_components(components) do
    set = MapSet.new(components)
    canonical = Enum.filter(@token_components, &MapSet.member?(set, &1))
    extras = components |> Enum.reject(&(&1 in @token_components)) |> Enum.uniq()
    canonical ++ extras
  end

  defp needs_cache_write_1h?(provider, sku, model_meta, components) do
    if anthropic_route?(provider, sku, model_meta) do
      has_cache_write? =
        Enum.any?(components, fn
          "cache_write" -> true
          "cache_write:" <> _ -> true
          _ -> false
        end)

      has_cache_write? or not has_explicit_component_spec?(model_meta)
    else
      false
    end
  end

  defp anthropic_route?(provider, sku, model_meta) do
    identity_anthropic? =
      Pricing.catalog_identities(provider, sku)
      |> Enum.any?(fn {cand_provider, _cand_sku} ->
        normalize_text(cand_provider) == "anthropic"
      end)

    vendor_anthropic? =
      normalize_text(Map.get(model_meta, "vendor") || Map.get(model_meta, :vendor)) == "anthropic"

    claude_sku? = String.starts_with?(normalize_text(sku), "claude-")

    identity_anthropic? or vendor_anthropic? or claude_sku?
  end

  defp normalize_text(value) when is_binary(value),
    do: value |> String.trim() |> String.downcase()

  defp normalize_text(value) when is_atom(value) and not is_nil(value),
    do: value |> Atom.to_string() |> normalize_text()

  defp normalize_text(_), do: ""

  defp query(opts, statement, params) do
    repo = opts[:repo] || SystemsRuntime.get_env(:billing_core, :repo, BillingCore.Repo)
    sql = opts[:sql_runner] || Ecto.Adapters.SQL

    case sql.query!(repo, statement, params, timeout: @query_timeout) do
      %{rows: rows} when is_list(rows) -> {:ok, rows}
      other -> {:error, {:unexpected_result, other}}
    end
  rescue
    exception -> {:error, {exception.__struct__, Exception.message(exception)}}
  catch
    kind, reason -> {:error, {kind, reason}}
  end
end
