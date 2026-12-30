defmodule BillingCore.PriceCatalogMigrationTest do
  use SystemsClock.Case, async: false
  use SystemsClock.Test, scope: ["Elixir.SalixStore", "Elixir.BillingCore"]

  alias BillingCore.{PriceCatalog, Pricing, Repo}

  # Historical keys that map to the same logical model. The nil group stays
  # on its old key until it has a model in the product catalog.
  @routes [
    {"claude-haiku-5-5",
     [
       {"anthropic", "anthropic/claude-haiku-5.5"},
       {"anthropic", "claude-haiku-5-5"},
       {"anthropic", "claude-haiku-5.5"},
       {"cloudflare-ai-gateway", "claude-haiku-5-5"}
     ]},
    {"claude-opus-5-5",
     [
       {"anthropic", "anthropic/claude-opus-5.5"},
       {"anthropic", "claude-opus-5-5"},
       {"anthropic", "claude-opus-5.5"},
       {"cloudflare-ai-gateway", "claude-opus-5-5"}
     ]},
    {"claude-sonnet-5-5",
     [
       {"anthropic", "anthropic/claude-sonnet-5.5"},
       {"anthropic", "claude-sonnet-5-5"},
       {"anthropic", "claude-sonnet-5.5"},
       {"cloudflare-ai-gateway", "claude-sonnet-5-5"}
     ]},
    {"claude-fable-5",
     [{"anthropic", "claude-fable-5"}, {"cloudflare-ai-gateway", "claude-fable-5"}]},
    {"claude-fable-5-1",
     [{"anthropic", "claude-fable-5-1"}, {"cloudflare-ai-gateway", "claude-fable-5-1"}]},
    {"claude-fable-5-2",
     [{"anthropic", "claude-fable-5-2"}, {"cloudflare-ai-gateway", "claude-fable-5-2"}]},
    {"claude-haiku-4-5",
     [{"anthropic", "claude-haiku-4-5"}, {"cloudflare-ai-gateway", "claude-haiku-4-5"}]},
    {"claude-mythos-5", [{"anthropic", "claude-mythos-5"}]},
    {"claude-opus-4-5",
     [{"anthropic", "claude-opus-4-5"}, {"cloudflare-ai-gateway", "claude-opus-4-5"}]},
    {"claude-opus-4-6",
     [{"anthropic", "claude-opus-4-6"}, {"cloudflare-ai-gateway", "claude-opus-4-6"}]},
    {"claude-opus-4-7",
     [{"anthropic", "claude-opus-4-7"}, {"cloudflare-ai-gateway", "claude-opus-4-7"}]},
    {"claude-opus-4-8",
     [{"anthropic", "claude-opus-4-8"}, {"cloudflare-ai-gateway", "claude-opus-4-8"}]},
    {"claude-opus-5",
     [{"anthropic", "claude-opus-5"}, {"cloudflare-ai-gateway", "claude-opus-5"}]},
    {"claude-opus-5-6",
     [
       {"anthropic", "claude-opus-5-6"},
       {"azure-openai", "claude-opus-5-6"},
       {"cloudflare-ai-gateway", "claude-opus-5-6"},
       {"opencode", "claude-opus-5-6"},
       {"openrouter", "anthropic/claude-opus-5.6"},
       {"vercel-ai-gateway", "anthropic/claude-opus-5.6"}
     ]},
    {"claude-sonnet-4-5",
     [{"anthropic", "claude-sonnet-4-5"}, {"cloudflare-ai-gateway", "claude-sonnet-4-5"}]},
    {"claude-sonnet-4-6",
     [
       {"anthropic", "claude-sonnet-4-6"},
       {"anthropic", "claude-sonnet-4.6"},
       {"cloudflare-ai-gateway", "claude-sonnet-4-6"}
     ]},
    {"claude-sonnet-5",
     [{"anthropic", "claude-sonnet-5"}, {"cloudflare-ai-gateway", "claude-sonnet-5"}]},
    {"claude-sonnet-5-6",
     [
       {"anthropic", "claude-sonnet-5-6"},
       {"azure-openai", "claude-sonnet-5-6"},
       {"cloudflare-ai-gateway", "claude-sonnet-5-6"},
       {"opencode", "claude-sonnet-5-6"},
       {"openrouter", "anthropic/claude-sonnet-5.6"},
       {"vercel-ai-gateway", "anthropic/claude-sonnet-5.6"}
     ]},
    {"gpt-6.2-astra",
     [
       {"azure-openai", "gpt-6.2-astra"},
       {"cloudflare-ai-gateway", "gpt-6.2-astra"},
       {"openai", "gpt-6.2-astra"},
       {"openai", "openai/gpt-6.2-astra"},
       {"opencode", "gpt-6.2-astra"},
       {"openrouter", "openai/gpt-6.2-astra"},
       {"vercel-ai-gateway", "openai/gpt-6.2-astra"}
     ]},
    {"gpt-6.2-sol",
     [
       {"azure-openai", "gpt-6.2-sol"},
       {"cloudflare-ai-gateway", "gpt-6.2-sol"},
       {"openai", "gpt-6.2-sol"},
       {"openai", "openai/gpt-6.2-sol"},
       {"opencode", "gpt-6.2-sol"},
       {"openrouter", "openai/gpt-6.2-sol"},
       {"vercel-ai-gateway", "openai/gpt-6.2-sol"}
     ]},
    {"gemini-4-argon",
     [{"cloudflare-ai-gateway", "google-ai-studio/gemini-4-argon"}, {"gemini", "gemini-4-argon"}]},
    {"gemini-4-carbon",
     [
       {"cloudflare-ai-gateway", "google-ai-studio/gemini-4-carbon"},
       {"gemini", "gemini-4-carbon"}
     ]},
    {"gemini-4-hydrogen",
     [
       {"cloudflare-ai-gateway", "google-ai-studio/gemini-4-hydrogen"},
       {"gemini", "gemini-4-hydrogen"}
     ]},
    {"gemini-4-neon",
     [{"cloudflare-ai-gateway", "google-ai-studio/gemini-4-neon"}, {"gemini", "gemini-4-neon"}]},
    {"gpt-6.3-astra",
     [
       {"cloudflare-ai-gateway", "gpt-6.3-astra"},
       {"openai", "gpt-6.3-astra"},
       {"openai", "openai/gpt-6.3-astra"},
       {"opencode", "gpt-6.3-astra"},
       {"openrouter", "openai/gpt-6.3-astra"},
       {"vercel-ai-gateway", "openai/gpt-6.3-astra"}
     ]},
    {"deepseek-chat", [{"deepseek", "deepseek-chat"}]},
    {"deepseek-flash", [{"deepseek", "deepseek-flash"}]},
    {"glm-5-2",
     [
       {"fireworks", "accounts/fireworks/models/glm-5p2"},
       {"glm", "glm-5.2"},
       {"openai", "accounts/fireworks/models/glm-5p2"},
       {"zai", "glm-5.2"}
     ]},
    {"gemini-2.5-flash", [{"gemini", "gemini-2.5-flash"}, {"google", "gemini-2.5-flash"}]},
    {"gemini-2.5-flash-lite",
     [{"gemini", "gemini-2.5-flash-lite"}, {"google", "gemini-2.5-flash-lite"}]},
    {"gemini-2.5-pro", [{"gemini", "gemini-2.5-pro"}, {"google", "gemini-2.5-pro"}]},
    {"gemini-3-flash-preview", [{"gemini", "gemini-3-flash-preview"}]},
    {"gemini-3.1-flash-lite",
     [{"gemini", "gemini-3.1-flash-lite"}, {"google", "gemini-3.1-flash-lite"}]},
    {"gemini-3.7-flash", [{"gemini", "gemini-3.7-flash"}, {"gemini", "google/gemini-3.7-flash"}]},
    {"gemini-3.8-flash", [{"gemini", "gemini-3.8-flash"}, {"gemini", "google/gemini-3.8-flash"}]},
    {"glm-4.5", [{"glm", "glm-4.5"}, {"zai", "glm-4.5"}]},
    {"glm-4.5-air", [{"glm", "glm-4.5-air"}, {"zai", "glm-4.5-air"}]},
    {"glm-4.6", [{"glm", "glm-4.6"}, {"zai", "glm-4.6"}]},
    {"glm-4.7", [{"glm", "glm-4.7"}, {"zai", "glm-4.7"}]},
    {"glm-4.7-flashx", [{"glm", "glm-4.7-flashx"}, {"zai", "glm-4.7-flashx"}]},
    {"glm-5", [{"glm", "glm-5"}, {"zai", "glm-5"}]},
    {"glm-5-turbo", [{"glm", "glm-5-turbo"}, {"zai", "glm-5-turbo"}]},
    {"glm-5.1", [{"glm", "glm-5.1"}, {"zai", "glm-5.1"}]},
    {"kimi-k2.5", [{"kimi", "kimi-k2.5"}, {"moonshot", "kimi-k2.5"}]},
    {"kimi-k2.6", [{"kimi", "kimi-k2.6"}, {"moonshot", "kimi-k2.6"}]},
    {"kimi-k2.7-code", [{"kimi", "kimi-k2.7-code"}, {"moonshot", "kimi-k2.7-code"}]},
    {"kimi-k2.7-code-highspeed",
     [{"kimi", "kimi-k2.7-code-highspeed"}, {"moonshot", "kimi-k2.7-code-highspeed"}]},
    {"gpt-5-mini", [{"openai", "gpt-5-mini"}]},
    {"gpt-5-nano", [{"openai", "gpt-5-nano"}]},
    {"gpt-5.1", [{"openai", "gpt-5.1"}]},
    {"gpt-5.2", [{"openai", "gpt-5.2"}]},
    {"gpt-5.4", [{"openai", "gpt-5.4"}]},
    {"gpt-5.4-mini", [{"openai", "gpt-5.4-mini"}]},
    {"gpt-5.4-nano", [{"openai", "gpt-5.4-nano"}]},
    {"gpt-5.4-pro", [{"openai", "gpt-5.4-pro"}]},
    {"gpt-5.5", [{"openai", "gpt-5.5"}]},
    {"gpt-5.5-pro", [{"openai", "gpt-5.5-pro"}]},
    {"gpt-5.6-luna", [{"openai", "gpt-5.6-luna"}]},
    {"gpt-5.6-sol", [{"openai", "gpt-5.6-sol"}]},
    {"gpt-5.6-terra", [{"openai", "gpt-5.6-terra"}]},
    {"gpt-6-astra", [{"openai", "gpt-6-astra"}, {"openai", "openai/gpt-6-astra"}]},
    {"gpt-6-luna", [{"openai", "gpt-6-luna"}, {"openai", "openai/gpt-6-luna"}]},
    {"gpt-6-sol", [{"openai", "gpt-6-sol"}, {"openai", "openai/gpt-6-sol"}]},
    {"gpt-6.1-sol", [{"openai", "gpt-6.1-sol"}, {"openai", "openai/gpt-6.1-sol"}]},
    {"gpt-6.1-terra", [{"openai", "gpt-6.1-terra"}, {"openai", "openai/gpt-6.1-terra"}]},
    {"deepseek-v4.1-flash", [{"openrouter", "deepseek/deepseek-v4.1-flash"}]},
    {"deepseek-v4-1-flash-1017", [{"openrouter", "deepseek/deepseek-v4.1-flash-1017"}]},
    {"deepseek-v4.1-flash-1214", [{"openrouter", "deepseek/deepseek-v4.1-flash-1214"}]},
    {"grok-4.6", [{"x-ai", "grok-4.6"}, {"x-ai", "x-ai/grok-4.6"}]},
    {"grok-4.7", [{"x-ai", "grok-4.7"}, {"x-ai", "x-ai/grok-4.7"}]},
    {"gemini-helium", [{"cloudflare-ai-gateway", "google-ai-studio/gemini-4-helium"}]},
    {nil,
     [
       {"anthropic", "claude-haiku-4-5-20251001"},
       {"cloudflare", "clef"},
       {"cloudflare", "clef-flash"},
       {"deepseek", "deepseek-reasoner"},
       {"glm", "glm-4-32b-0414-128k"},
       {"glm", "glm-4.5-airx"},
       {"glm", "glm-4.5-x"},
       {"kimi", "moonshot-v1-128k"},
       {"kimi", "moonshot-v1-32k"},
       {"kimi", "moonshot-v1-8k"},
       {"moonshot", "moonshot-v1-128k"},
       {"moonshot", "moonshot-v1-32k"},
       {"moonshot", "moonshot-v1-8k"},
       {"typesafe", "jev-1.13"},
       {"typesafe", "jev-1.13.0"},
       {"typesafe", "jev-1.16"},
       {"typesafe", "jev-1.16.0"},
       {"typesafe", "typesafe/jev-1.13"},
       {"typesafe", "typesafe/jev-1.16"},
       {"typesafe", "typesafe/jev-1.16.0"},
       {"zai", "glm-4-32b-0414-128k"},
       {"zai", "glm-4.5-airx"},
       {"zai", "glm-4.5-x"}
     ]}
  ]

  @router_seed_at ~U[2026-12-28 13:00:00.000000Z]
  @glm_model "glm-5-2"

  setup_all do
    unless SystemsRuntime.Proc.whereis(Repo), do: start_supervised!(Repo)
    Ecto.Migrator.run(Repo, :up, all: true)
    Ecto.Adapters.SQL.Sandbox.mode(Repo, :manual)
    :ok
  end

  test "both Helium gateway routes pass admission with the public token prices" do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    assert :ok = PriceCatalog.project(Repo)

    for sku <- ~w(google-ai-studio/gemini-4-helium google-vertex-ai/google/gemini-helium) do
      assert {"catalog", "gemini-helium", "google"} =
               Pricing.llm_identity("gemini-helium", "cloudflare-ai-gateway", sku)

      assert :ok =
               BillingCore.LLMMetering.check_route_pricing(%{
                 provider: "cloudflare-ai-gateway",
                 sku: sku,
                 catalog_id: "gemini-helium",
                 at: ~U[2026-12-30 00:00:00Z],
                 repo: Repo,
                 cache: false
               })
    end
  end

  test "public LLM prices preserve migrated rates, token components and effective windows" do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    before = prices_by_route()
    assert :ok = PriceCatalog.project(Repo)
    after_projection = prices_by_route()

    {public, legacy} =
      Map.split_with(after_projection, fn {{provider, _sku}, _} ->
        provider == "catalog"
      end)

    assert legacy == before

    expected_routes = @routes |> Enum.flat_map(&elem(&1, 1)) |> MapSet.new()
    assert MapSet.new(Map.keys(legacy)) == expected_routes

    expected_models =
      for {id, _} <- @routes, is_binary(id), into: MapSet.new(), do: {"catalog", id}

    assert MapSet.new(Map.keys(public)) == expected_models

    for {id, routes} <- @routes do
      if id do
        published = Map.fetch!(public, {"catalog", id})

        migrated =
          for route <- routes,
              row <- Map.fetch!(legacy, route),
              into: MapSet.new(),
              do: migrated_window(route, id, row)

        migrated = MapSet.delete(migrated, :superseded_glm_cache_read)

        assert MapSet.new(published, &window/1) == migrated, id

        for at <- [~U[2026-12-30 12:00:00Z], ~U[2027-01-02 12:00:00Z]], route <- routes do
          old_rates = legacy |> Map.fetch!(route) |> active_rates(at)
          new_rates = active_rates(published, at)
          assert new_rates == expected_active_rates(route, id, old_rates), inspect({route, at})
        end
      else
        for {provider, sku} <- routes do
          assert Pricing.llm_identity(nil, provider, sku) == {provider, sku, provider}
        end
      end
    end
  end

  defp prices_by_route do
    Repo.query!("""
    SELECT provider, sku, component, meter_unit, trim_scale(usd_micros_per_unit)::text,
           credits_per_usd, effective_at, expires_at, version
    FROM meter_pricing_catalog
    WHERE resource_kind = 'llm'
    ORDER BY effective_at, version, provider, sku, component, meter_unit, id
    """).rows
    |> Enum.group_by(fn [provider, sku | _] -> {provider, sku} end, &Enum.drop(&1, 2))
  end

  defp migrated_window({provider, _}, @glm_model, ["cache_read" | _])
       when provider in ["glm", "zai"],
       do: :superseded_glm_cache_read

  defp migrated_window(_route, _id, [component, unit, amount, multiplier, from, until, version]) do
    {component, unit, amount, multiplier, effective_at(from, version), until}
  end

  defp window([component, unit, amount, multiplier, from, until, _version]),
    do: {component, unit, amount, multiplier, from, until}

  defp active_rates(rows, at) do
    for [component, unit, amount, multiplier, from, until, version] <- rows,
        DateTime.compare(effective_at(from, version), at) != :gt,
        is_nil(until) or DateTime.before?(at, until),
        into: %{} do
      {component, {amount, unit, multiplier}}
    end
  end

  # The Router migration seeds with CURRENT_TIMESTAMP. Its migration version
  # supplies the stable cutover for comparison in databases created later.
  defp effective_at(_from, "router-2026-12-28"), do: @router_seed_at
  defp effective_at(from, _version), do: from

  defp expected_active_rates({provider, _}, @glm_model, rates) when provider in ["glm", "zai"] do
    assert rates["cache_read"] == {"0.26", "token", 1_000_000}
    %{rates | "cache_read" => {"0.14", "token", 1_000_000}}
  end

  defp expected_active_rates({provider, _}, @glm_model, rates)
       when provider in ["fireworks", "openai"] do
    refute Map.has_key?(rates, "cache_write")
    Map.put(rates, "cache_write", {"1.4", "token", 1_000_000})
  end

  defp expected_active_rates(_route, _id, rates), do: rates
end
