defmodule BillingCore.Jev116PricingTest do
  use SystemsClock.Case, async: false

  use SystemsClock.Test, scope: ["Elixir.SalixStore", "Elixir.BillingCore"]

  Code.require_file(
    "../../priv/repo/migrations/20261220000001_seed_jev_1_16_prices.exs",
    __DIR__
  )

  alias BillingCore.{LLMMetering, Repo, State}
  alias BillingCore.Repo.Migrations.SeedJev116Prices, as: Seed

  setup do
    unless SystemsRuntime.Proc.whereis(Repo), do: start_supervised!(Repo)
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)
  end

  defmodule Sink do
    def insert(rows), do: {:ok, length(rows)}
  end

  test "jev-1.16 metering charges the introductory input rate until 2027 and output tokens stay free" do
    for model <- ["jev-1.16", "jev-1.16.0", "typesafe/jev-1.16", "typesafe/jev-1.16.0"],
        {at, expected} <- [
          {~U[2026-12-16 00:00:00Z], 21_000},
          {~U[2026-12-31 23:59:59Z], 21_000},
          {~U[2027-01-01 00:00:00Z], 42_000}
        ] do
      assert {:ok, %{charged_credits: ^expected}, _} = deliver(model, at)
    end

    assert {:pending, _, _} = deliver("jev-1.16.0", ~U[2026-12-15 23:59:59Z])
  end

  test "replaying the jev-1.16 seed migration is idempotent" do
    before = catalog()
    assert length(before) == 16
    assert %{num_rows: 0} = Repo.query!(Seed.insert_sql())
    assert catalog() == before
  end

  defp deliver(model, at) do
    fact = %{
      state:
        State.new(
          pricing_catalog: Seed.prices(),
          grants: [
            %{
              id: "grant_jev",
              billing_account_id: "pricing-test",
              remaining_credits: 100_000,
              expires_at: ~U[2027-02-01 00:00:00Z]
            }
          ]
        ),
      typed_sink: Sink,
      billing_account_id: "pricing-test",
      source_key: "jev:#{model}:#{DateTime.to_unix(at)}",
      provider: "typesafe",
      model: model,
      metered_at: at,
      usage: %{"prompt_tokens" => 1_000_000, "completion_tokens" => 100_000}
    }

    LLMMetering.deliver(LLMMetering.usage_row(fact), fact)
  end

  defp catalog do
    Repo.query!("""
    SELECT id, component, effective_at, expires_at, usd_micros_per_unit, meter_unit
    FROM meter_pricing_catalog
    WHERE resource_kind = 'llm' AND provider = 'typesafe' AND sku LIKE '%jev-1.16%'
    ORDER BY id
    """).rows
  end
end
