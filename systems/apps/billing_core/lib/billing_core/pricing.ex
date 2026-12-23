defmodule BillingCore.Pricing do
  @moduledoc """
  Resolves meter pricing from an in-memory catalog.

  Catalog entries are maps with at least `:provider`, `:sku`, and
  `:usd_micros_per_unit`. Optional `:resource_kind`, `:component`,
  `:meter_unit`, `:billing_account_id`, `:effective_at`, and `:expires_at`
  fields constrain selection. Account-specific prices outrank default prices,
  then the newest effective price wins.

  For L4ES usage, the earliest `:effective_at` of a component is when its
  charging starts (`billable/5`): usage that ends at or before it is never
  charged, and an interval that crosses it is charged for its part after it.
  """

  alias BillingCore.Time

  @type resolve_result :: {:ok, map()} | {:error, :missing_pricing}

  @pass_through_gateways ~w(openrouter cloudflare-ai-gateway vercel-ai-gateway)

  @doc """
  Ordered `{provider, sku}` lookup candidates for a usage identity.

  Exact `{provider, sku}` is always tried first so gateway- or alias-specific
  catalog prices take precedence. When no exact row matches, pass-through
  gateways (`openrouter`, `cloudflare-ai-gateway`, `vercel-ai-gateway`) fall
  back to the upstream vendor's canonical catalog identity, excluding
  Cloudflare Workers AI (`workers-ai/...`), OpenRouter auto-router aliases
  (`~...`), and modifier-suffixed SKUs (`...:free`, `...:nitro`, etc.).
  """
  @spec catalog_identities(term(), term()) :: [{term(), term()}]
  def catalog_identities(provider, sku) when is_binary(provider) and is_binary(sku) do
    ([{provider, sku}] ++ fallback_identities(provider, sku))
    |> Enum.uniq()
  end

  def catalog_identities(provider, sku), do: [{provider, sku}]

  @doc """
  Ordered `{provider, sku, component}` candidates for a component lookup.

  For pass-through gateways, checks the gateway's exact tiered component first
  and its untiered (flat) component second before falling back to the upstream
  vendor's canonical identity, so a flat gateway-specific price always outranks
  a tiered upstream vendor price on both short- and long-context requests.
  """
  @spec component_candidates(map()) :: [{term(), term(), term()}]
  def component_candidates(component) when is_map(component) do
    provider = Map.fetch!(component, :provider)
    sku = Map.fetch!(component, :sku)
    name = Map.get(component, :component) || Map.get(component, :name)

    flat_name =
      if pass_through_gateway?(provider) and is_binary(name) and
           String.ends_with?(name, [":short_context", ":long_context"]) do
        name |> String.split(":", parts: 2) |> hd()
      else
        nil
      end

    catalog_identities(provider, sku)
    |> Enum.flat_map(fn
      {^provider, ^sku} when not is_nil(flat_name) ->
        [{provider, sku, name}, {provider, sku, flat_name}]

      {cand_provider, cand_sku} ->
        [{cand_provider, cand_sku, name}]
    end)
    |> Enum.uniq()
  end

  defp pass_through_gateway?(provider) when is_binary(provider) do
    (provider |> String.trim() |> String.downcase()) in @pass_through_gateways
  end

  defp pass_through_gateway?(_), do: false

  @spec resolve([map()], String.t(), String.t(), String.t(), DateTime.t()) :: resolve_result()
  def resolve(catalog, billing_account_id, provider, sku, metered_at)
      when is_list(catalog) and is_binary(billing_account_id) do
    Enum.find_value(
      catalog_identities(provider, sku),
      {:error, :missing_pricing},
      fn {cand_provider, cand_sku} ->
        catalog
        |> Enum.filter(
          &matches?(&1, billing_account_id, cand_provider, cand_sku, nil, nil, nil, metered_at)
        )
        |> Enum.sort_by(&sort_key(&1, billing_account_id), :desc)
        |> List.first()
        |> case do
          nil -> nil
          price -> {:ok, normalize(price)}
        end
      end
    )
  end

  def resolve_component(catalog, billing_account_id, component, metered_at) do
    resource_kind = Map.get(component, :resource_kind)
    meter_unit = Map.get(component, :meter_unit)

    Enum.find_value(
      component_candidates(component),
      {:error, :missing_pricing},
      fn {cand_provider, cand_sku, cand_name} ->
        catalog
        |> Enum.filter(
          &matches?(
            &1,
            billing_account_id,
            cand_provider,
            cand_sku,
            resource_kind,
            cand_name,
            meter_unit,
            metered_at
          )
        )
        |> Enum.sort_by(&sort_key(&1, billing_account_id), :desc)
        |> List.first()
        |> case do
          nil -> nil
          price -> {:ok, normalize(price)}
        end
      end
    )
  end

  @doc "Select the catalog component from the original usage facts, including pending replays."
  def lookup_component(event, component) do
    kind = to_string(component[:resource_kind])
    name = to_string(component[:component] || component[:name])
    threshold = context_threshold(component)

    cond do
      kind == "llm" and is_integer(threshold) and
        name in ~w(input output cache_read cache_write cache_write_1h) and
        is_list(event[:meter_components]) and event.meter_components != [] ->
        prompt_tokens =
          event
          |> Map.get(:meter_components, [])
          |> Enum.filter(
            &(to_string(&1[:component] || &1[:name]) in ~w(input cache_read cache_write cache_write_1h))
          )
          |> Enum.reduce(0, &(&1.quantity + &2))

        tier = if prompt_tokens > threshold, do: "long_context", else: "short_context"
        Map.put(component, :component, name <> ":" <> tier)

      kind == "voice" and name == "carrier_seconds" ->
        Map.put(component, :component, name <> ":" <> to_string(event[:carrier]))

      true ->
        component
    end
  end

  @doc """
  Whether metering prices the LLM token components of `(provider, sku)` by
  context tier (`component:short_context` and `component:long_context`,
  `lookup_component/2`) rather than as the bare component.
  """
  @spec context_tiered?(String.t(), String.t()) :: boolean()
  def context_tiered?(provider, sku),
    do: is_integer(context_threshold(%{provider: provider, sku: sku}))

  @openai_long_context_skus for base <-
                                  ~w(gpt-6-sol gpt-6-astra gpt-6-luna gpt-6.1-sol gpt-6.1-terra),
                                name <- [base, "openai/" <> base],
                                do: name

  @xai_long_context_skus for base <- ~w(grok-4.6 grok-4.7),
                             name <- [base, "x-ai/" <> base],
                             do: name

  @anthropic_long_context_skus ~w(claude-haiku-5-5 claude-haiku-5.5 anthropic/claude-haiku-5.5)

  defp context_threshold(%{provider: provider, sku: sku}) do
    Enum.find_value(catalog_identities(provider, sku), fn {cand_provider, cand_sku} ->
      canonical_context_threshold(cand_provider, cand_sku)
    end)
  end

  defp context_threshold(_), do: nil

  defp canonical_context_threshold("openai", sku) when sku in @openai_long_context_skus,
    do: 272_000

  defp canonical_context_threshold("x-ai", sku) when sku in @xai_long_context_skus,
    do: 200_000

  defp canonical_context_threshold("anthropic", sku) when sku in @anthropic_long_context_skus,
    do: 100_000

  defp canonical_context_threshold(_provider, _sku), do: nil

  # Providers whose usage is charged only from a component's first price
  # (`billable/5`): the coding sandboxes' L4ES time, free until then. Usage of
  # other providers with no price stays pending, for a later backdated price.
  @fenced_providers ["l4es"]

  @doc "Whether the usage's provider is charged only from its first price."
  def fenced?(event), do: to_string(event[:provider]) in @fenced_providers

  @doc """
  When the usage ended: its interval end (`interval_end_ms`, `interval_end` or
  `ended_at`), else `metered_at`.
  """
  def usage_end(event) do
    datetime(event[:interval_end_ms] || event[:interval_end] || event[:ended_at]) ||
      datetime(event[:metered_at])
  end

  @doc "The time a usage is priced at: its end for a fenced provider, else `metered_at`."
  def priced_at(event), do: if(fenced?(event), do: usage_end(event), else: event.metered_at)

  @doc """
  The part of a usage fact's quantity that is charged.

  For a fenced provider (`fenced?/1`), a component's charging start is the
  earliest `:effective_at` of its catalog prices (`charging_start/3`). Usage
  that ends (`usage_end/1`) at or before it is `:before_pricing`: never
  charged (an instant fact at the start itself is charged). A fact whose
  interval starts before it (`interval_start_ms`, `interval_start`,
  `started_at`, or `sample_window_seconds` before its end) is charged only for
  its part after it: whole seconds of that part for a `second` meter (the
  fact's unit, else its price's), else the quantity pro rata. A part with
  nothing left to charge is `:before_pricing` too. Otherwise a fact keeps its
  whole quantity, or stays `:missing_pricing` without a price.

  `resolved` is the price at `priced_at/1` (`{:ok, price}`) or none.
  `charging_start` is asked only when the fact can reach before it.
  """
  @spec billable(term(), map(), number() | nil, term(), (-> DateTime.t() | nil)) ::
          {:ok, number() | nil} | :before_pricing | :missing_pricing
  def billable(resolved, event, quantity, meter_unit, charging_start) do
    if fenced?(event) do
      fenced_billable(resolved, event, quantity, meter_unit, charging_start)
    else
      case resolved do
        {:ok, _price} -> {:ok, quantity}
        _missing -> :missing_pricing
      end
    end
  end

  defp fenced_billable(resolved, event, quantity, meter_unit, charging_start) do
    ended = usage_end(event)
    started = interval_start(event, ended)

    case resolved do
      {:ok, price} ->
        effective_at = datetime(price[:effective_at])

        if not is_nil(effective_at) and not is_nil(started) and
             Time.after?(effective_at, started) do
          unit = meter_unit || price[:meter_unit]
          clip(charging_start.(), started, ended, quantity, unit)
        else
          {:ok, quantity}
        end

      _missing ->
        start = charging_start.()
        if start && not Time.after?(ended, start), do: :before_pricing, else: :missing_pricing
    end
  end

  @doc """
  The earliest `:effective_at` of the catalog prices of a component, or nil
  when it has none or one that is always effective.
  """
  def charging_start(catalog, billing_account_id, component) do
    resource_kind = Map.get(component, :resource_kind)
    meter_unit = Map.get(component, :meter_unit)

    starts =
      component_candidates(component)
      |> Enum.flat_map(fn {cand_provider, cand_sku, cand_name} ->
        catalog
        |> Enum.filter(
          &identity_matches?(
            &1,
            billing_account_id,
            cand_provider,
            cand_sku,
            resource_kind,
            cand_name,
            meter_unit
          )
        )
        |> Enum.map(&datetime(&1[:effective_at]))
      end)

    if starts == [] or nil in starts, do: nil, else: Enum.min(starts, DateTime)
  end

  defp clip(nil, _started, _ended, quantity, _meter_unit), do: {:ok, quantity}

  defp clip(start, started, ended, quantity, meter_unit) do
    cond do
      not Time.after?(start, started) or not is_number(quantity) ->
        {:ok, quantity}

      true ->
        after_us = DateTime.diff(ended, start, :microsecond)
        span_us = DateTime.diff(ended, started, :microsecond)

        billed =
          cond do
            to_string(meter_unit) == "second" and is_integer(quantity) ->
              min(quantity, div(after_us, 1_000_000))

            to_string(meter_unit) == "second" ->
              min(quantity, after_us / 1_000_000)

            is_integer(quantity) ->
              div(quantity * after_us, span_us)

            true ->
              quantity * after_us / span_us
          end

        if billed > 0, do: {:ok, billed}, else: :before_pricing
    end
  end

  defp interval_start(event, ended) do
    case datetime(event[:interval_start_ms] || event[:interval_start] || event[:started_at]) do
      nil ->
        case event[:sample_window_seconds] do
          window when is_number(window) and window > 0 ->
            DateTime.add(ended, -round(window * 1_000_000), :microsecond)

          _ ->
            nil
        end

      started ->
        started
    end
  end

  defp datetime(%DateTime{} = value), do: value

  defp datetime(value) when is_integer(value) do
    case DateTime.from_unix(value, :millisecond) do
      {:ok, parsed} -> parsed
      _ -> nil
    end
  end

  defp datetime(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, parsed, _offset} -> parsed
      _ -> nil
    end
  end

  defp datetime(_value), do: nil

  defp matches?(price, account_id, provider, sku, resource_kind, component, meter_unit, at) do
    identity_matches?(price, account_id, provider, sku, resource_kind, component, meter_unit) and
      Time.before_or_equal?(Map.get(price, :effective_at), at) and
      (is_nil(price[:expires_at]) or DateTime.compare(at, price.expires_at) == :lt)
  end

  defp identity_matches?(price, account_id, provider, sku, resource_kind, component, meter_unit) do
    account_matches? = Map.get(price, :billing_account_id) in [nil, account_id]

    resource_matches? =
      is_nil(resource_kind) or Map.get(price, :resource_kind) in [nil, resource_kind]

    component_matches? = is_nil(component) or Map.get(price, :component) in [nil, component]
    unit_matches? = is_nil(meter_unit) or Map.get(price, :meter_unit) in [nil, meter_unit]

    account_matches? and resource_matches? and component_matches? and unit_matches? and
      Map.fetch!(price, :provider) == provider and Map.fetch!(price, :sku) == sku
  end

  defp sort_key(price, account_id) do
    account_rank = if Map.get(price, :billing_account_id) == account_id, do: 1, else: 0
    effective_us = price |> Map.get(:effective_at) |> to_unix()

    {account_rank, effective_us}
  end

  defp normalize(price) do
    price
    |> Map.put_new(:currency, "USD")
    |> Map.put_new(:credits_per_usd, 1_000_000)
    |> Map.put_new(:components, [])
  end

  defp to_unix(nil), do: 0
  defp to_unix(%DateTime{} = value), do: DateTime.to_unix(value, :microsecond)

  defp fallback_identities(provider, sku) do
    p = provider |> String.trim() |> String.downcase()
    s = sku |> String.trim() |> String.downcase()

    cond do
      p == "" or s == "" ->
        []

      p in @pass_through_gateways ->
        gateway_fallback_identities(p, s)

      p == "xai" ->
        [{"x-ai", s}, {"x-ai", "x-ai/" <> s}]

      p in ["moonshotai", "moonshot"] ->
        [{"kimi", s}]

      p in ["google", "google-ai", "google_ai"] ->
        [{"gemini", s}]

      p in ["zai", "z.ai", "bigmodel"] ->
        [{"glm", s}]

      p == "anthropic" ->
        anthropic_sku_candidates(s)

      true ->
        []
    end
  end

  defp gateway_fallback_identities(gateway, sku) do
    cond do
      String.starts_with?(sku, "workers-ai/") ->
        []

      String.starts_with?(sku, "~") ->
        []

      String.contains?(sku, ":") ->
        []

      String.contains?(sku, "/") ->
        case String.split(sku, "/", parts: 2) do
          ["openai", model] when model != "" ->
            [{"openai", model}, {"openai", "openai/" <> model}]

          ["anthropic", model] when model != "" ->
            anthropic_sku_candidates(model) ++ [{"anthropic", "anthropic/" <> model}]

          [prefix, model] when prefix in ["google", "google-ai-studio"] and model != "" ->
            [{"gemini", model}, {"gemini", "google/" <> model}]

          [prefix, model] when prefix in ["x-ai", "xai", "spacexai"] and model != "" ->
            [{"x-ai", model}, {"x-ai", "x-ai/" <> model}]

          ["deepseek", model] when model != "" ->
            [{"deepseek", model}]

          ["moonshotai", model] when model != "" ->
            [{"kimi", model}]

          [prefix, model] when prefix in ["z-ai", "zai"] and model != "" ->
            [{"glm", model}]

          ["typesafe", model] when model != "" ->
            [{"typesafe", model}, {"typesafe", "typesafe/" <> model}]

          _ ->
            []
        end

      gateway == "cloudflare-ai-gateway" ->
        bare_gateway_candidates(sku)

      true ->
        []
    end
  end

  defp bare_gateway_candidates(sku) do
    cond do
      String.starts_with?(sku, "claude-") ->
        anthropic_sku_candidates(sku)

      String.starts_with?(sku, ["gpt-", "o1", "o3", "o4", "o5"]) ->
        [{"openai", sku}]

      String.starts_with?(sku, "gemini-") ->
        [{"gemini", sku}]

      String.starts_with?(sku, "grok-") ->
        [{"x-ai", sku}]

      String.starts_with?(sku, "deepseek-") ->
        [{"deepseek", sku}]

      String.starts_with?(sku, ["kimi-", "moonshot-"]) ->
        [{"kimi", sku}]

      String.starts_with?(sku, "glm-") ->
        [{"glm", sku}]

      true ->
        []
    end
  end

  defp anthropic_sku_candidates(sku) do
    bare =
      case String.split(sku, "/", parts: 2) do
        ["anthropic", model] when model != "" -> model
        _ -> sku
      end

    dashed = Regex.replace(~r/(?<=\d)\.(?=\d)/, bare, "-")
    Enum.uniq([{"anthropic", dashed}, {"anthropic", bare}])
  end
end
