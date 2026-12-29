defmodule BillingCore.GptLive12PricingTest do
  use SystemsClock.Case, async: false

  use SystemsClock.Test, scope: ["Elixir.SalixStore", "Elixir.BillingCore"]

  Code.require_file(
    "../../priv/repo/migrations/20261218170000_seed_gpt_live_12_prices.exs",
    __DIR__
  )

  alias BillingCore.{Repo, RepoCharges}
  alias BillingCore.Repo.Migrations.SeedGptLive12Prices, as: Seed

  setup do
    unless SystemsRuntime.Proc.whereis(Repo), do: start_supervised!(Repo)
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)
  end

  test "gpt-live-1.2 charges active audio at $0.05/min with zero carrier cost for direct transports" do
    for carrier <- ~w(signal websocket) do
      event = event(carrier)

      assert {:ok,
              %{id: id, status: "grace", charged_credits: 100_000, pricing_components: priced}} =
               RepoCharges.charge_meter_event(event)

      assert [
               %{component: "model_seconds", quantity: 120, calculated_credits: model_credits},
               %{component: "carrier_seconds", quantity: 125, calculated_credits: carrier_credits}
             ] = priced

      assert_in_delta model_credits, 100_000, 0.000001
      assert carrier_credits == 0

      assert {:ok, %{id: ^id, status: "grace", charged_credits: 100_000, idempotent: true}} =
               RepoCharges.charge_meter_event(event)
    end

    event = event("unknown-telephony")

    assert {:ok, %{status: "waived_missing_pricing", charged_credits: 0}} =
             RepoCharges.charge_meter_event(event)

    assert {:ok, %{status: "waived_missing_pricing", charged_credits: 0, idempotent: true}} =
             RepoCharges.charge_meter_event(event)
  end

  test "replaying the gpt-live-1.2 seed migration is idempotent" do
    before = catalog()
    assert length(before) == 3
    assert %{num_rows: 0} = Repo.query!(Seed.insert_sql())
    assert catalog() == before
  end

  defp event(carrier) do
    uniq = SystemsRuntime.Proc.unique_integer([:positive])

    %{
      repo: Repo,
      billing_account_id: "acct_live12_#{uniq}",
      source_key: "voice:live12:#{uniq}",
      resource_kind: "voice",
      provider: "openai",
      sku: "gpt-live-1.2",
      metered_at: ~U[2026-12-18 12:00:00Z],
      surface: "comma",
      product_owner_type: "workspace",
      product_owner_id: "ws_live12_#{uniq}",
      carrier: carrier,
      typed_sink: false,
      meter_components: [
        %{component: "model_seconds", meter_unit: "second", quantity: 120},
        %{component: "carrier_seconds", meter_unit: "second", quantity: 125}
      ]
    }
  end

  defp catalog do
    Repo.query!("""
    SELECT id, component, effective_at, expires_at, usd_micros_per_unit, meter_unit
    FROM meter_pricing_catalog
    WHERE resource_kind = 'voice' AND provider = 'openai' AND sku = 'gpt-live-1.2'
    ORDER BY id
    """).rows
  end
end
