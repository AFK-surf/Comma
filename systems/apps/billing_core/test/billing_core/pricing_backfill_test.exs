defmodule BillingCore.Metering.PricingBackfillTest do
  use SystemsClock.Case, async: true

  alias BillingCore.{Charges, State}
  alias BillingCore.Metering.PricingBackfill

  @now ~U[2026-06-17 00:00:00Z]
  @start ~U[2026-06-17 12:00:00Z]

  test "run/1 charges active pending meter charges once pricing exists" do
    state = State.new(grants: [grant("acct_1", 50)])

    assert {:pending, _pending, state} =
             Charges.charge_meter_event(%{
               state: state,
               billing_account_id: "acct_1",
               source_key: "usage_1",
               provider: "openai",
               sku: "tokens",
               quantity: 2.0,
               metered_at: @now
             })

    state = %{
      state
      | pricing_catalog: [%{provider: "openai", sku: "tokens", credits_per_unit: 10}]
    }

    assert {:ok, summary, state} =
             PricingBackfill.run(%{state: state, now: ~U[2026-06-18 00:00:00Z]})

    assert summary.charged_count == 1
    assert summary.pending_count == 0
    assert summary.expired_count == 0
    assert [%{remaining_credits: 30}] = state.grants
    assert state.pending_meter_charges == %{}
  end

  test "run/1 expires pending meter charges after their expiry" do
    state =
      State.new(
        pending_meter_charges: %{
          {"acct_1", "usage_old"} => %{
            billing_account_id: "acct_1",
            source_key: "usage_old",
            provider: "openai",
            sku: "tokens",
            quantity: 1,
            metered_at: @now,
            expires_at: ~U[2026-07-18 00:00:00Z]
          }
        }
      )

    assert {:ok, summary, state} =
             PricingBackfill.run(%{state: state, now: ~U[2026-07-19 00:00:00Z]})

    assert summary.expired_count == 1
    assert summary.charged_count == 0

    assert %{
             {"acct_1", "usage_old"} => %{
               status: :expired_unpriced,
               pricing_status: :expired_unpriced
             }
           } = state.pending_meter_charges

    assert [%{source_key: "usage_old", status: :expired_unpriced}] = summary.expired
  end

  test "run/1 charges a SKU only for usage after its first price's effective_at" do
    pending =
      for {key, started, ended, extra} <- [
            # Ended before the charging start: waived, however often it is replayed.
            {"before", ~U[2026-06-17 10:00:00Z], ~U[2026-06-17 11:00:00Z], %{}},
            # Crosses it, priced by the second price at its end: 1,200 of 1,800 s.
            {"across", ~U[2026-06-17 11:50:00Z], ~U[2026-06-17 12:20:00Z], %{}},
            # Whole seconds after it, not the quantity rounded twice.
            {"subsecond", ~U[2026-06-17 11:59:59.001Z], ~U[2026-06-17 12:00:02.000Z],
             %{meter_unit: "second"}},
            {"after", ~U[2026-06-17 12:20:00Z], ~U[2026-06-17 12:30:00Z], %{}}
          ],
          into: %{} do
        {{"acct_1", key},
         Map.merge(
           %{
             billing_account_id: "acct_1",
             source_key: key,
             provider: "l4es",
             sku: "sandbox-small",
             quantity: div(DateTime.diff(ended, started, :millisecond), 1_000),
             interval_start_ms: DateTime.to_unix(started, :millisecond),
             metered_at: ended,
             expires_at: ~U[2026-07-17 00:00:00Z]
           },
           extra
         )}
      end

    state =
      State.new(
        grants: [grant("acct_1", 10_000)],
        pending_meter_charges: pending,
        pricing_catalog: [
          %{provider: "l4es", sku: "sandbox-small", credits_per_unit: 1, effective_at: @start},
          %{
            provider: "l4es",
            sku: "sandbox-small",
            credits_per_unit: 1,
            effective_at: ~U[2026-06-17 12:10:00Z],
            version: "v2"
          }
        ]
      )

    now = ~U[2026-06-17 13:00:00Z]
    assert {:ok, summary, state} = PricingBackfill.run(%{state: state, now: now})

    assert %{charged_count: 3, waived_count: 1, pending_count: 0, expired_count: 0} = summary
    assert [%{source_key: "before", status: :waived_pre_pricing}] = summary.waived

    assert %{"across" => 1_200, "subsecond" => 2, "after" => 600} =
             Map.new(summary.charged, &{&1.source_key, &1.charged_credits})

    assert [%{remaining_credits: 8_198}] = state.grants

    assert %{{"acct_1", "before"} => %{status: :waived_pre_pricing}} =
             state.pending_meter_charges

    # The waiver is final: a later sweep neither charges nor retries it, and
    # metering the same source key again after the start charges nothing.
    assert {:ok, %{charged_count: 0, waived_count: 0, pending_count: 0}, ^state} =
             PricingBackfill.run(%{state: state, now: now})

    assert {:ok, %{status: :waived_pre_pricing, idempotent: true}, _state} =
             Charges.charge_meter_event(%{
               state: state,
               billing_account_id: "acct_1",
               source_key: "before",
               provider: "l4es",
               sku: "sandbox-small",
               quantity: 5,
               metered_at: ~U[2026-06-17 12:00:05Z]
             })
  end

  test "a live retry cannot change the SKU or extend the saved interval" do
    event = %{
      state: State.new(),
      billing_account_id: "acct_1",
      source_key: "sandbox-usage",
      provider: "l4es",
      sku: "sandbox-small",
      quantity: 59,
      meter_unit: "second",
      interval_start_ms: DateTime.to_unix(~U[2026-06-17 11:59:00Z], :millisecond),
      metered_at: ~U[2026-06-17 11:59:59Z]
    }

    assert {:pending, _pending, state} = Charges.charge_meter_event(event)

    state = %{
      state
      | pricing_catalog: [
          %{provider: "l4es", sku: "sandbox-small", credits_per_unit: 1, effective_at: @start},
          %{provider: "l4es", sku: "sandbox-large", credits_per_unit: 10, effective_at: @now}
        ]
    }

    retry = %{
      state: state,
      sku: "sandbox-large",
      quantity: 60,
      interval_end_ms: DateTime.to_unix(~U[2026-06-17 12:00:01Z], :millisecond)
    }

    assert {:ok,
            %{
              status: :waived_pre_pricing,
              sku: "sandbox-small",
              quantity: 59,
              metered_at: ~U[2026-06-17 11:59:59Z]
            }, state} = Charges.charge_meter_event(Map.merge(event, retry))

    assert state.credit_ledger == []
  end

  test "an expired L4ES source key stays expired after pricing starts" do
    event = %{
      state: State.new(),
      billing_account_id: "acct_1",
      source_key: "expired-sandbox",
      provider: "l4es",
      sku: "sandbox-small",
      quantity: 60,
      metered_at: @now
    }

    assert {:pending, _pending, state} = Charges.charge_meter_event(event)
    expires_at = DateTime.add(@now, 31, :day)

    assert {:ok, %{expired_count: 1}, state} =
             PricingBackfill.run(%{state: state, now: DateTime.add(expires_at, 1, :second)})

    state = %{
      state
      | pricing_catalog: [
          %{provider: "l4es", sku: "sandbox-small", credits_per_unit: 1, effective_at: expires_at}
        ]
    }

    assert {:ok,
            %{
              status: :expired_unpriced,
              pricing_status: :expired_unpriced,
              calculated_credits: 0,
              charged_credits: 0,
              idempotent: true
            }, ^state} =
             Charges.charge_meter_event(%{
               event
               | state: state,
                 metered_at: DateTime.add(expires_at, 2, :second)
             })
  end

  defp grant(account_id, credits) do
    %{
      id: "grant_#{account_id}",
      billing_account_id: account_id,
      remaining_credits: credits,
      expires_at: ~U[2026-06-18 00:00:00Z]
    }
  end
end
