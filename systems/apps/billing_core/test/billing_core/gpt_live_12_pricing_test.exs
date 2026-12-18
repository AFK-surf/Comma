defmodule BillingCore.GptLive12PricingTest do
  use SystemsClock.Case, async: false

  use SystemsClock.Test, scope: ["Elixir.SalixStore", "Elixir.BillingCore"]

  Code.require_file(
    "../../priv/repo/migrations/20261218170000_seed_gpt_live_12_prices.exs",
    __DIR__
  )

  alias BillingCore.{Charges, Repo, State}
  alias BillingCore.Repo.Migrations.SeedGptLive12Prices, as: Seed

  setup do
    unless SystemsRuntime.Proc.whereis(Repo), do: start_supervised!(Repo)
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)
  end

  test "gpt-live-1.2 charges active audio at $0.05/min with zero carrier cost for direct transports" do
    event = %{
      billing_account_id: "pricing-test",
      source_key: "voice:live12:1",
      resource_kind: "voice",
      provider: "openai",
      sku: "gpt-live-1.2",
      metered_at: ~U[2026-12-18 12:00:00Z],
      quantity: 0,
      typed_sink: false,
      meter_components: [
        %{component: "model_seconds", meter_unit: "second", quantity: 120},
        %{component: "carrier_seconds", meter_unit: "second", quantity: 125}
      ]
    }

    for carrier <- ~w(signal websocket) do
      assert {:ok, %{charged_credits: 100_000}, _} =
               Charges.charge_meter_event(
                 event
                 |> Map.put(:carrier, carrier)
                 |> Map.put(:state, State.new(pricing_catalog: Seed.prices()))
               )
    end

    assert {:pending, _, _} =
             Charges.charge_meter_event(
               event
               |> Map.put(:carrier, "unknown-telephony")
               |> Map.put(:state, State.new(pricing_catalog: Seed.prices()))
             )
  end

  test "replaying the gpt-live-1.2 seed migration is idempotent" do
    before = catalog()
    assert length(before) == 3
    assert %{num_rows: 0} = Repo.query!(Seed.insert_sql())
    assert catalog() == before
  end

  defp catalog do
    Repo.query!(
      """
      SELECT id, component, effective_at, expires_at, usd_micros_per_unit, meter_unit
      FROM meter_pricing_catalog
      WHERE resource_kind = 'voice' AND provider = 'openai' AND sku = 'gpt-live-1.2'
      ORDER BY id
      """
    ).rows
  end
end
