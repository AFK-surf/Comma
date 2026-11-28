defmodule BillingCore.Gemini4PricingTest do
  use SystemsClock.Case, async: true

  Code.require_file(
    "../../priv/repo/migrations/20261128000101_seed_gemini_4_pricing.exs",
    __DIR__
  )

  alias BillingCore.{Charges, State}
  alias BillingCore.Repo.Migrations.SeedGemini4Pricing, as: Seed

  @usage [input: 1_000, cache_read: 1_000, output: 100]

  test "Google and Cloudflare AI Gateway Gemini 4 calls charge Google's list price" do
    at = ~U[2026-11-28 00:00:00Z]

    for {model, credits} <- [
          {"gemini-4-argon", 3_100},
          {"gemini-4-carbon", 3_100},
          {"gemini-4-hydrogen", 2_325},
          {"gemini-4-neon", 4_650}
        ],
        {provider, sku} <- [
          {"gemini", model},
          {"cloudflare-ai-gateway", "google-ai-studio/" <> model}
        ] do
      assert {:ok, %{charged_credits: ^credits}, _} = charge(event(provider, sku, at, @usage))
    end
  end

  test "Argon and Carbon move to the standard price on 2026-12-01" do
    for model <- ~w(gemini-4-argon gemini-4-carbon) do
      assert {:ok, %{charged_credits: 3_100}, _} =
               charge(event("gemini", model, ~U[2026-11-30 23:59:59Z], @usage))

      assert {:ok, %{charged_credits: 6_200}, _} =
               charge(event("gemini", model, ~U[2026-12-01 00:00:00Z], @usage))
    end

    assert {:ok, %{charged_credits: 2_325}, _} =
             charge(event("gemini", "gemini-4-hydrogen", ~U[2027-01-01 00:00:00Z], @usage))
  end

  test "a call before the model's launch has no price" do
    assert {:pending, _, _} =
             charge(event("gemini", "gemini-4-hydrogen", ~U[2026-11-11 23:59:59Z], input: 1))
  end

  defp charge(event),
    do:
      Charges.charge_meter_event(
        Map.put(event, :state, State.new(pricing_catalog: Seed.prices()))
      )

  defp event(provider, sku, at, usage) do
    %{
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
    }
  end
end
