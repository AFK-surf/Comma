defmodule BillingCore.DeepSeekFlash2027PricingTest do
  use SystemsClock.Case, async: false

  use SystemsClock.Test, scope: ["Elixir.SalixStore", "Elixir.BillingCore"]

  Code.require_file(
    "../../priv/repo/migrations/20261217000001_seed_deepseek_flash_2027_prices.exs",
    __DIR__
  )

  alias BillingCore.{Pricing, Repo}
  alias BillingCore.Repo.Migrations.SeedDeepSeekFlash2027Prices, as: Seed

  @year_start ~U[2027-01-01 00:00:00Z]
  @year_end ~U[2028-01-01 00:00:00Z]
  @rates %{
    "input" => {"0.30", "0.15"},
    "output" => {"1.20", "0.60"},
    "cache_read" => {"0.006", "0.003"}
  }
  @holiday_days %{
    1 => 1..3,
    2 => 5..13,
    4 => 3..5,
    5 => 1..5,
    6 => [9],
    9 => [15],
    10 => 1..7
  }

  setup do
    unless SystemsRuntime.Proc.whereis(Repo), do: start_supervised!(Repo)
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)
  end

  test "all three components resolve across the year boundary and the first peak day" do
    catalog = catalog()

    for {at, peak?} <- [
          {~U[2026-12-31 23:59:59Z], false},
          {@year_start, false},
          {~U[2027-01-04 01:00:00Z], true},
          {~U[2027-01-04 04:00:00Z], false},
          {~U[2027-01-04 06:00:00Z], true},
          {~U[2027-01-04 10:00:00Z], false}
        ],
        {component, {peak, off_peak}} <- @rates do
      lookup = %{
        resource_kind: "llm",
        provider: "deepseek",
        sku: "deepseek-flash",
        component: component,
        meter_unit: "token"
      }

      assert [only] =
               Enum.filter(catalog, fn row ->
                 row.component == component and
                   DateTime.compare(row.effective_at, at) != :gt and
                   DateTime.compare(at, row.expires_at) == :lt
               end)

      assert {:ok, %{id: id, usd_micros_per_unit: amount}} =
               Pricing.resolve_component(catalog, "pricing-test", lookup, at)

      assert id == only.id
      assert Decimal.equal?(amount, if(peak?, do: peak, else: off_peak))
    end
  end

  test "each second in 2027 belongs to exactly one correctly priced interval per component" do
    rows_by_component = Enum.group_by(catalog(), & &1.component)
    assert Enum.sort(Map.keys(rows_by_component)) == Enum.sort(Map.keys(@rates))

    for {component, {peak, off_peak}} <- @rates do
      [previous | current] = Map.fetch!(rows_by_component, component)
      assert DateTime.compare(previous.expires_at, @year_start) == :eq

      # Matching consecutive half-open boundaries proves coverage at every instant.
      last =
        Enum.reduce(current, @year_start, fn row, expected_start ->
          assert DateTime.compare(row.effective_at, expected_start) == :eq
          span = DateTime.diff(row.expires_at, row.effective_at, :microsecond)
          assert span > 0
          assert rem(span, 3_600_000_000) == 0

          # All endpoints are hour-aligned. The published rate is constant within an hour.
          for hour <- 0..(div(span, 3_600_000_000) - 1) do
            at = DateTime.add(row.effective_at, hour * 3600)
            holiday? = at.day in Map.get(@holiday_days, at.month, [])

            peak? =
              Date.day_of_week(DateTime.to_date(at)) <= 5 and at.hour in [1, 2, 3, 6, 7, 8, 9] and
                not holiday?

            assert Decimal.equal?(row.usd_micros_per_unit, if(peak?, do: peak, else: off_peak)),
                   "incorrect #{component} rate at #{at}"
          end

          row.expires_at
        end)

      assert DateTime.compare(last, @year_end) == :eq
    end
  end

  test "replaying the migration leaves the seeded prices intact" do
    before = catalog()
    assert Enum.any?(before, &(DateTime.compare(&1.effective_at, @year_start) == :eq))
    assert %{num_rows: 0} = Repo.query!(Seed.insert_sql())
    assert catalog() == before
  end

  defp catalog do
    rows =
      Repo.query!(
        """
        SELECT id, component, effective_at, expires_at, usd_micros_per_unit, meter_unit
        FROM meter_pricing_catalog
        WHERE resource_kind = 'llm' AND provider = 'deepseek' AND sku = 'deepseek-flash'
          AND (expires_at IS NULL OR expires_at > $1) AND effective_at < $2
        ORDER BY effective_at, id
        """,
        [DateTime.add(@year_start, -1, :second), @year_end]
      ).rows

    for [id, component, effective_at, expires_at, amount, unit] <- rows do
      %{
        id: id,
        resource_kind: "llm",
        provider: "deepseek",
        sku: "deepseek-flash",
        component: component,
        meter_unit: unit,
        effective_at: effective_at,
        expires_at: expires_at,
        usd_micros_per_unit: amount
      }
    end
  end
end
