defmodule BillingCore.Jev116PricingTest do
  use SystemsClock.Case, async: false

  use SystemsClock.Test, scope: ["Elixir.SalixStore", "Elixir.BillingCore"]

  Code.require_file(
    "../../priv/repo/migrations/20261220000001_seed_jev_1_16_prices.exs",
    __DIR__
  )

  alias BillingCore.{Accounts, Credits, LLMMetering, Repo}
  alias BillingCore.Repo.Migrations.SeedJev116Prices, as: Seed

  setup do
    unless SystemsRuntime.Proc.whereis(Repo), do: start_supervised!(Repo)
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)
  end

  test "jev-1.16 metering charges the introductory input rate until 2027 and output tokens stay free" do
    for model <- ["jev-1.16", "jev-1.16.0", "typesafe/jev-1.16", "typesafe/jev-1.16.0"],
        {at, expected} <- [
          {~U[2026-12-16 00:00:00Z], 21_000},
          {~U[2026-12-31 23:59:59Z], 21_000},
          {~U[2027-01-01 00:00:00Z], 42_000}
        ] do
      fact = fact(model, at)
      assert :ok = Accounts.ensure_account(fact)

      assert {:ok, %{id: grant_id}} =
               Credits.issue_grant(%{
                 repo: Repo,
                 billing_account_id: fact.billing_account_id,
                 credits: 100_000,
                 valid_from: ~U[2026-12-16 00:00:00Z],
                 expires_at: ~U[2027-02-01 00:00:00Z],
                 source_type: "test",
                 source_id: fact.source_key,
                 source_event_id: fact.source_key,
                 idempotency_key: fact.source_key
               })

      balance = 100_000 - expected

      assert {:ok,
              %{
                id: ledger_id,
                status: "charged",
                charged_credits: ^expected,
                balance_after: ^balance,
                pricing_components: [
                  %{component: :input, quantity: 1_000_000, calculated_credits: input_credits},
                  %{component: :output, quantity: 100_000, calculated_credits: output_credits}
                ]
              }} = deliver(fact)

      assert input_credits == expected
      assert output_credits == 0

      assert {:ok,
              %{
                id: ^ledger_id,
                status: "charged",
                charged_credits: ^expected,
                balance_after: ^balance,
                idempotent: true
              }} = deliver(fact)

      assert [[^balance]] =
               Repo.query!("SELECT remaining_credits FROM credit_grants WHERE id = $1", [
                 grant_id
               ]).rows
    end

    fact = fact("jev-1.16.0", ~U[2026-12-15 23:59:59Z])

    assert {:ok, %{status: "waived_missing_pricing", charged_credits: 0}} = deliver(fact)

    assert {:ok, %{status: "waived_missing_pricing", charged_credits: 0, idempotent: true}} =
             deliver(fact)
  end

  test "replaying the jev-1.16 seed migration is idempotent" do
    before = catalog()
    assert length(before) == 16
    assert %{num_rows: 0} = Repo.query!(Seed.insert_sql())
    assert catalog() == before
  end

  defp fact(model, at) do
    uniq = SystemsRuntime.Proc.unique_integer([:positive])

    %{
      repo: Repo,
      typed_sink: false,
      billing_account_id: "acct_jev_#{uniq}",
      source_key: "jev:#{uniq}",
      surface: "comma",
      product_owner_type: "workspace",
      product_owner_id: "ws_jev_#{uniq}",
      provider: "typesafe",
      model: model,
      metered_at: at,
      usage: %{"prompt_tokens" => 1_000_000, "completion_tokens" => 100_000}
    }
  end

  defp deliver(fact), do: LLMMetering.deliver(LLMMetering.usage_row(fact), fact)

  defp catalog do
    Repo.query!("""
    SELECT id, component, effective_at, expires_at, usd_micros_per_unit, meter_unit
    FROM meter_pricing_catalog
    WHERE resource_kind = 'llm' AND provider = 'typesafe' AND sku LIKE '%jev-1.16%'
    ORDER BY id
    """).rows
  end
end
