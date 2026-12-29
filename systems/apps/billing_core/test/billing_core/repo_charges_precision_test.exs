defmodule BillingCore.RepoChargesPrecisionTest do
  use SystemsClock.Case, async: false
  use SystemsClock.Test, scope: ["Elixir.SalixStore", "Elixir.BillingCore"]

  alias BillingCore.{Accounts, Credits, Repo, RepoCharges}
  alias Ecto.Adapters.SQL

  @start ~U[2026-06-17 00:00:00.000000Z]
  @now ~U[2026-06-17 01:00:00.000000Z]

  setup do
    unless SystemsRuntime.Proc.whereis(Repo), do: start_supervised!(Repo)
    owner = SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> SQL.Sandbox.stop_owner(owner) end)
    :ok
  end

  test "one event and ten tenths settle the same amount, even with a late event" do
    bulk = account!("bulk")
    split = account!("split")
    price!(bulk, "runtime", "0.1")

    assert %{calculated_credits: 1, charged_credits: 1} = charge!(bulk, "bulk", 10)

    for index <- 1..9 do
      assert %{calculated_credits: 0, charged_credits: 0} = charge!(split, "part-#{index}", 1)
    end

    assert_remainder(split, "0.9")
    late = Map.put(split, :metered_at, DateTime.add(@now, -1, :second))
    assert %{calculated_credits: 0, charged_credits: 1} = charge!(late, "late", 1)
    assert_remainder(bulk, "0")
    assert_remainder(split, "0")
    assert grant_balance(bulk) == 19
    assert grant_balance(split) == 19
  end

  test "combined components floor once and the ledger contains JSON numbers" do
    event = account!("components")
    price!(event, "input", "0.6")
    price!(event, "output", "0.6")

    fact =
      Map.merge(event, %{
        source_key: "two-components",
        meter_components: [
          %{component: :input, meter_unit: :unit, quantity: 1},
          %{component: :output, meter_unit: :unit, quantity: 1}
        ]
      })

    assert {:ok, %{calculated_credits: 1, charged_credits: 1, pricing_components: components}} =
             RepoCharges.charge_meter_event(fact)

    assert Enum.map(components, & &1.calculated_credits) == [0.6, 0.6]

    assert SQL.query!(
             Repo,
             """
             SELECT jsonb_typeof(pricing_components),
                    jsonb_typeof(pricing_components->0->'usd_micros_per_unit'),
                    jsonb_typeof(pricing_components->0->'quantity'),
                    (pricing_components->0->>'calculated_credits')::numeric,
                    calculated_credits, charged_credits
             FROM credit_ledger WHERE billing_account_id = $1 AND source_key = $2
             """,
             [event.billing_account_id, fact.source_key]
           ).rows == [["array", "number", "number", Decimal.new("0.6"), 1, 1]]

    assert_remainder(event, "0.2")
  end

  test "existing remainder is exact and isolated by SKU and replay" do
    first = account!("legacy")
    other = %{first | sku: "other-sku"}
    price!(first, "runtime", "0.1")
    price!(other, "runtime", "0.1")

    SQL.query!(
      Repo,
      """
      INSERT INTO meter_rounding_remainders
        (billing_account_id, resource_kind, provider, sku, remainder_credits)
      VALUES ($1, $2, $3, $4, $5)
      """,
      identity(first) ++ [Decimal.new("0.9")]
    )

    assert %{charged_credits: 0} = charge!(other, "other", 1)
    assert %{charged_credits: 1, id: id} = charge!(first, "carry", 1)
    assert %{charged_credits: 1, id: ^id, idempotent: true} = charge!(first, "carry", 10)
    assert_remainder(first, "0")
    assert_remainder(other, "0.1")
    assert grant_balance(first) == 19
  end

  test "settlement retains the integer above the float precision boundary and its tail" do
    event = account!("big", 9_007_199_254_741_010)
    price!(event, "runtime", "1.00000000000000000000000000001")

    assert %{calculated_credits: 9_007_199_254_740_993, charged_credits: 9_007_199_254_740_993} =
             charge!(event, "big", 9_007_199_254_740_993)

    assert_remainder(event, "0.00000000000009007199254740993")
    assert grant_balance(event) == 17
  end

  test "finite PostgreSQL numeric values outside the float exponent range settle exactly" do
    event = account!("tiny")
    price!(event, "runtime", "1e-7000")

    assert %{calculated_credits: 0, charged_credits: 0} = charge!(event, "tiny", 1)
    assert_remainder(event, "1e-7000")
  end

  test "first-price clipping adds repeating fractions before testing the credit boundary" do
    event = account!("clip", 20, "l4es")
    effective = DateTime.add(@start, 2, :microsecond)
    ended = DateTime.add(@start, 3, :microsecond)
    price!(event, "input", "1", effective)
    price!(event, "output", "1", effective)

    components = [
      %{component: :input, meter_unit: :unit, quantity: Decimal.new("0.5")},
      %{component: :output, meter_unit: :unit, quantity: Decimal.new("2.5")}
    ]

    event = Map.merge(event, %{interval_start: @start, meter_components: components})

    assert {:ok, %{status: "waived_pre_pricing", charged_credits: 0}} =
             RepoCharges.charge_meter_event(
               Map.merge(event, %{source_key: "before", interval_end: effective})
             )

    assert {:ok, %{calculated_credits: 1, charged_credits: 1}} =
             RepoCharges.charge_meter_event(
               Map.merge(event, %{source_key: "crosses", interval_end: ended})
             )

    assert_remainder(event, "0")
    assert grant_balance(event) == 19
  end

  test "invalid quantities and bigint overflow leave grants, remainder and ledger untouched" do
    event = account!("rollback")
    price!(event, "runtime", "1.1")

    for quantity <- [-1, Decimal.new("NaN"), Decimal.new("Inf"), 9_223_372_036_854_775_807] do
      assert_raise ArgumentError, fn -> charge!(event, "invalid", quantity) end
    end

    assert grant_balance(event) == 20

    assert SQL.query!(Repo, "SELECT id FROM credit_ledger WHERE billing_account_id = $1", [
             event.billing_account_id
           ]).rows == []

    assert %{charged_credits: 1, idempotent: false} = charge!(event, "invalid", 1)
    assert_remainder(event, "0.1")
  end

  defp account!(suffix, credits \\ 20, provider \\ "decimal-test") do
    account_id = "acct_precision_" <> suffix

    event = %{
      repo: Repo,
      billing_account_id: account_id,
      resource_kind: "compute",
      provider: provider,
      sku: "decimal-sku",
      metered_at: @now,
      meter_unit: :unit,
      surface: "comma",
      product_owner_type: "workspace",
      product_owner_id: "ws_precision_" <> suffix,
      typed_sink: false
    }

    assert :ok = Accounts.ensure_account(event)

    assert {:ok, _} =
             Credits.issue_grant(%{
               repo: Repo,
               billing_account_id: account_id,
               credits: credits,
               valid_from: @start,
               idempotency_key: "precision-grant",
               source_type: "test"
             })

    event
  end

  defp price!(event, component, rate, effective_at \\ @start) do
    SQL.query!(
      Repo,
      """
      INSERT INTO meter_pricing_catalog
        (id, resource_kind, provider, sku, component, meter_unit,
         usd_micros_per_unit, effective_at, version)
      VALUES ($1, $2, $3, $4, $5, 'unit', $6, $7, 'test')
      """,
      [Enum.join([event.provider, event.sku, component], ":")] ++
        tl(identity(event)) ++ [component, Decimal.new(rate, max_exponent: 16_383), effective_at]
    )
  end

  defp charge!(event, key, quantity) do
    assert {:ok, charge} =
             RepoCharges.charge_meter_event(
               Map.merge(event, %{source_key: key, quantity: quantity})
             )

    charge
  end

  defp grant_balance(event) do
    [[balance]] =
      SQL.query!(
        Repo,
        "SELECT remaining_credits FROM credit_grants WHERE billing_account_id = $1",
        [
          event.billing_account_id
        ]
      ).rows

    balance
  end

  defp assert_remainder(event, expected) do
    assert [[remainder]] =
             SQL.query!(
               Repo,
               """
               SELECT remainder_credits FROM meter_rounding_remainders
               WHERE billing_account_id = $1 AND resource_kind = $2 AND provider = $3 AND sku = $4
               """,
               identity(event)
             ).rows

    assert Decimal.equal?(remainder, Decimal.new(expected, max_exponent: 16_383))
    assert Decimal.compare(remainder, 0) in [:eq, :gt]
    assert Decimal.compare(remainder, 1) == :lt
  end

  defp identity(event),
    do: [event.billing_account_id, event.resource_kind, event.provider, event.sku]
end
