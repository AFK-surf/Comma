defmodule BillingCore.PricingTest do
  use SystemsClock.Case, async: true

  alias BillingCore.Pricing

  @now ~U[2026-06-17 00:00:00Z]

  test "resolve/5 chooses account-specific pricing over defaults" do
    catalog = [
      %{
        provider: "openai",
        sku: "tokens",
        credits_per_unit: 10,
        effective_at: ~U[2026-01-01 00:00:00Z]
      },
      %{
        billing_account_id: "acct_1",
        provider: "openai",
        sku: "tokens",
        credits_per_unit: 7,
        effective_at: ~U[2026-01-01 00:00:00Z]
      }
    ]

    assert {:ok, price} = Pricing.resolve(catalog, "acct_1", "openai", "tokens", @now)
    assert price.credits_per_unit == 7
  end

  test "resolve/5 returns missing pricing when no effective catalog row matches" do
    catalog = [
      %{
        provider: "openai",
        sku: "tokens",
        credits_per_unit: 10,
        effective_at: ~U[2026-07-01 00:00:00Z]
      }
    ]

    assert {:error, :missing_pricing} =
             Pricing.resolve(catalog, "acct_1", "openai", "tokens", @now)
  end

  test "first-price clipping preserves microseconds and the legacy integer contract" do
    started = ~U[2026-06-17 00:00:00.000000Z]
    effective = DateTime.add(started, 1_000_001, :microsecond)
    ended = DateTime.add(started, 2_500_002, :microsecond)
    event = %{provider: "l4es", interval_start: started, interval_end: ended}
    price = {:ok, %{effective_at: effective}}

    assert {:ok, 1} = Pricing.billable(price, event, 3, :second, fn -> effective end)

    assert {:ok, seconds} =
             Pricing.billable(price, event, Decimal.new("3.0"), :second, fn -> effective end)

    assert Decimal.equal?(seconds, Decimal.new("1.500001"))

    assert {:ok, 1} = Pricing.billable(price, event, 3, :unit, fn -> effective end)

    assert {:ok, float_seconds} =
             Pricing.billable(price, event, 3.0, :second, fn -> effective end)

    assert Decimal.equal?(float_seconds, Decimal.new("1.500001"))

    # 3.0 * 1_500_001 / 2_500_002, the part of the interval after the first price.
    assert {:ok, float_units} = Pricing.billable(price, event, 3.0, :unit, fn -> effective end)
    assert Decimal.equal?(Decimal.round(float_units, 8), Decimal.new("1.79999976"))

    assert :before_pricing =
             Pricing.billable(
               :missing_pricing,
               %{event | interval_end: effective},
               3,
               :second,
               fn ->
                 effective
               end
             )
  end

  test "repeating ratios keep a fixed scale and terminating ratios keep their exact value" do
    third = Pricing.ratio_decimal(Decimal.new(1), 3)
    assert third.exp == -40

    smaller_third = Pricing.ratio_decimal(third, 3)
    assert smaller_third.exp == -40

    assert Decimal.equal?(
             smaller_third,
             Decimal.new("0.1111111111111111111111111111111111111111", max_digits: 40)
           )

    exact = Pricing.ratio_decimal(Decimal.new("1e-50"), 2)
    assert Decimal.equal?(exact, Decimal.new("5e-51"))
  end

  test "context thresholds compare fractional Decimal quantities exactly" do
    component = %{resource_kind: "llm", provider: "openai", sku: "gpt-6.2-sol", component: :input}
    input = Map.put(component, :quantity, 272_000)

    for {extra, tier} <- [
          {"0", "short_context"},
          {"0.00000000000000000000000000001", "long_context"}
        ] do
      event = %{
        meter_components: [input, %{component: :cache_read, quantity: Decimal.new(extra)}]
      }

      assert Pricing.lookup_component(event, input).component == "input:" <> tier
    end
  end
end
