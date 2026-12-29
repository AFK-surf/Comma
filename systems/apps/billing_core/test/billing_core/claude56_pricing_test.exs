defmodule BillingCore.Claude56PricingTest do
  use SystemsClock.Case, async: false

  use SystemsClock.Test, scope: ["Elixir.SalixStore", "Elixir.BillingCore"]

  alias BillingCore.{Repo, RepoCharges}

  @opus_routes [
    {"anthropic", "claude-opus-5-6"},
    {"cloudflare-ai-gateway", "claude-opus-5-6"},
    {"openrouter", "anthropic/claude-opus-5.6"},
    {"vercel-ai-gateway", "anthropic/claude-opus-5.6"},
    {"opencode", "claude-opus-5-6"},
    {"azure-openai", "claude-opus-5-6"}
  ]

  @sonnet_routes [
    {"anthropic", "claude-sonnet-5-6"},
    {"cloudflare-ai-gateway", "claude-sonnet-5-6"},
    {"openrouter", "anthropic/claude-sonnet-5.6"},
    {"vercel-ai-gateway", "anthropic/claude-sonnet-5.6"},
    {"opencode", "claude-sonnet-5-6"},
    {"azure-openai", "claude-sonnet-5-6"}
  ]

  setup do
    unless SystemsRuntime.Proc.whereis(Repo), do: start_supervised!(Repo)
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)
  end

  test "Claude Opus 5.6 and Sonnet 5.6 share identical prices across all six paid platform routes including cache_write_1h" do
    for routes <- [@opus_routes, @sonnet_routes] do
      [{base_provider, base_sku} | rest] = routes
      expected = prices(base_provider, base_sku)

      assert length(expected) == 5
      assert Enum.any?(expected, &(elem(&1, 0) == "cache_write_1h"))

      for {provider, sku} <- rest do
        assert prices(provider, sku) == expected, "#{provider}:#{sku}"
      end
    end
  end

  test "Claude 5.6 settles across all six paid platform routes including opencode and azure-openai" do
    at = ~U[2026-12-21 00:00:00Z]

    for {routes, credits, rates} <- [
          {@opus_routes, 37_200, [4, 20, 0.2, 5, 8]},
          {@sonnet_routes, 18_600, [2, 10, 0.1, 2.5, 4]}
        ],
        {provider, sku} <- routes do
      components = ~w(input output cache_read cache_write cache_write_1h)
      event = event(provider, sku, at, components, 1_000)

      assert {:ok,
              %{id: id, status: "grace", charged_credits: ^credits, pricing_components: priced}} =
               RepoCharges.charge_meter_event(event)

      assert Enum.map(priced, &{&1.component, &1.quantity, &1.usd_micros_per_unit}) ==
               Enum.map(Enum.zip(components, rates), fn {component, rate} ->
                 {component, 1_000, rate}
               end)

      assert {:ok, %{id: ^id, status: "grace", charged_credits: ^credits, idempotent: true}} =
               RepoCharges.charge_meter_event(event)
    end

    event = event("opencode", "claude-opus-5-6", ~U[2026-12-20 23:59:59Z], ["input"], 1)

    assert {:ok, %{status: "waived_missing_pricing", charged_credits: 0}} =
             RepoCharges.charge_meter_event(event)

    assert {:ok, %{status: "waived_missing_pricing", charged_credits: 0, idempotent: true}} =
             RepoCharges.charge_meter_event(event)
  end

  defp event(provider, sku, at, components, quantity) do
    uniq = SystemsRuntime.Proc.unique_integer([:positive])

    %{
      repo: Repo,
      billing_account_id: "acct_claude56_#{uniq}",
      source_key: "claude56:#{uniq}",
      resource_kind: "llm",
      provider: provider,
      sku: sku,
      metered_at: at,
      surface: "comma",
      product_owner_type: "workspace",
      product_owner_id: "ws_claude56_#{uniq}",
      typed_sink: false,
      meter_components:
        Enum.map(components, &%{component: &1, quantity: quantity, meter_unit: "token"})
    }
  end

  defp prices(provider, sku) do
    Repo.query!(
      """
      SELECT component, usd_micros_per_unit::text, effective_at, expires_at
      FROM meter_pricing_catalog
      WHERE resource_kind = 'llm' AND provider = $1 AND sku = $2
      ORDER BY component, effective_at
      """,
      [provider, sku]
    ).rows
    |> Enum.map(&List.to_tuple/1)
  end
end
