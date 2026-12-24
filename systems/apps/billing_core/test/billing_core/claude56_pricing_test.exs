defmodule BillingCore.Claude56PricingTest do
  use SystemsClock.Case, async: false

  use SystemsClock.Test, scope: ["Elixir.SalixStore", "Elixir.BillingCore"]

  alias BillingCore.{Charges, State}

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
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)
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

    usage = [
      input: 1_000,
      output: 1_000,
      cache_read: 1_000,
      cache_write: 1_000,
      cache_write_1h: 1_000
    ]

    state = State.new(pricing_catalog: catalog())

    for {routes, credits} <- [{@opus_routes, 37_200}, {@sonnet_routes, 18_600}],
        {provider, sku} <- routes do
      assert {:ok, %{charged_credits: ^credits}, _} =
               Charges.charge_meter_event(%{
                 state: state,
                 billing_account_id: "pricing-test",
                 source_key: "usage",
                 resource_kind: "llm",
                 provider: provider,
                 sku: sku,
                 metered_at: at,
                 quantity: 0,
                 typed_sink: false,
                 meter_components:
                   Enum.map(usage, fn {c, n} ->
                     %{component: to_string(c), quantity: n, meter_unit: "token"}
                   end)
               })
    end

    assert {:pending, _, _} =
             Charges.charge_meter_event(%{
               state: state,
               billing_account_id: "pricing-test",
               source_key: "usage",
               resource_kind: "llm",
               provider: "opencode",
               sku: "claude-opus-5-6",
               metered_at: ~U[2026-12-20 23:59:59Z],
               quantity: 0,
               typed_sink: false,
               meter_components: [%{component: "input", quantity: 1, meter_unit: "token"}]
             })
  end

  defp prices(provider, sku) do
    BillingCore.Repo.query!(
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

  defp catalog do
    for {provider, sku} <- @opus_routes ++ @sonnet_routes,
        {component, amount, effective_at, expires_at} <- prices(provider, sku) do
      %{
        resource_kind: "llm",
        provider: provider,
        sku: sku,
        component: component,
        meter_unit: "token",
        usd_micros_per_unit: amount |> Float.parse() |> elem(0),
        effective_at: effective_at,
        expires_at: expires_at
      }
    end
  end
end
