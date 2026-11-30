defmodule BillingStripe.TeamWorkspacePoolOwnershipTest do
  use SystemsClock.Case, async: false

  alias BillingCommerce.{PackageCatalog, PaidCycles, PaymentRights}
  alias BillingCore.Accounts
  alias BillingStripe.Ownership

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(BillingCore.Repo)

    {:ok, _} =
      PackageCatalog.create_package(%{
        code: "teams_seat_qtr",
        surface: "bridge",
        name: "Bridge Teams Quarterly"
      })

    {:ok, _} =
      PackageCatalog.create_package_version(%{
        package_code: "teams_seat_qtr",
        version: "v1",
        surface: "bridge",
        kind: "subscription",
        billing_period: "quarter",
        grant_credits: 0,
        grant_period: "current_period",
        currency: "usd",
        amount_minor: 24_000,
        usage_policy: %{},
        effective_at: ~U[2026-01-01 00:00:00Z],
        status: "active"
      })

    :ok
  end

  test "team workspace pool credit_grants do not pollute CFT Stripe Ownership resolution or PaymentRights" do
    org_id = "org_stripe_own_1"
    org_ba = "ba_teams_" <> org_id
    pool_ba = "ba_team_pool_" <> org_id
    now = SystemsClock.utc_now() |> DateTime.truncate(:second)
    q_start = DateTime.add(now, -3600, :second)
    q_end = DateTime.shift(q_start, month: 3)

    assert :ok =
             Accounts.ensure_account(%{
               repo: BillingCore.Repo,
               billing_account_id: org_ba,
               surface: "bridge",
               required_surface: "bridge",
               product_owner_type: "organization",
               product_owner_id: org_id,
               enforce_product_owner_identity: true
             })

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      "UPDATE billing_accounts SET teams_subscription_required = true WHERE id = $1",
      [org_ba]
    )

    sub_id = "sub_stripe_own_1"
    cycle_id = "cyc_stripe_own_1"
    pi_id = "pi_teams_own_1"

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO billing_subscriptions (
        id, billing_account_id, surface, product_owner_type, product_owner_id,
        package_code, package_version, source_type, source_id, source_event_id,
        idempotency_key, source_metadata, status, inserted_at, updated_at
      ) VALUES ($1, $2, 'bridge', 'organization', $3, 'teams_seat_qtr', 'v1', 'stripe_subscription', 'sub_stripe_ext_1', 'evt_sub_own_1', 'idem_sub_own_1', '{}'::jsonb, 'active', now(), now())
      """,
      [sub_id, org_ba, org_id]
    )

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO billing_subscription_cycles (
        id, subscription_id, billing_account_id, package_code, package_version,
        cycle_key, period_start, period_end, grant_idempotency_key,
        source_event_id, grant_source_type, source_metadata, status, inserted_at, updated_at
      ) VALUES ($1, $2, $3, 'teams_seat_qtr', 'v1', 'ck_own_1', $4, $5, 'gik_own_1', 'evt_cyc_own_1', 'subscription_cycle', '{}'::jsonb, 'pending', now(), now())
      """,
      [cycle_id, sub_id, org_ba, q_start, q_end]
    )

    assert {:ok, _} =
             PaidCycles.record_invoice(
               %{id: sub_id, billing_account_id: org_ba},
               %{package_code: "teams_seat_qtr", version: "v1", grant_credits: 0},
               "in_teams_own_1",
               %{
                 provider: "stripe",
                 payment_intent_id: pi_id,
                 valid_from: q_start,
                 expires_at: q_end,
                 fully_refunded: false,
                 disputes: %{},
                 teams_seats: 100
               },
               q_start
             )

    # Confirm pool grant was created on ba_team_pool_<org_id> (surface: "comma_team_pool").
    assert [[1]] =
             Ecto.Adapters.SQL.query!(
               BillingCore.Repo,
               "SELECT COUNT(*) FROM credit_grants WHERE billing_account_id = $1 AND status = 'active'",
               [pool_ba]
             ).rows

    # Stripe Ownership resolution for a subsequent webhook on the same subscription/PI
    # must still resolve cleanly to :bridge (never :stripe_event_owner_conflict!).
    event = %{
      "type" => "charge.refunded",
      "data" => %{
        "object" => %{
          "payment_intent" => pi_id,
          "subscription" => "sub_stripe_ext_1",
          "metadata" => %{"surface" => "bridge"}
        }
      }
    }

    assert {:ok, :bridge} = Ownership.resolve(event)

    # PaymentRights.apply must also resolve cleanly without :stripe_payment_owner_conflict
    # and revoke the pool allocations.
    assert {:ok, %{cycles: 1}} =
             PaymentRights.apply(pi_id, "evt_own_ref_1", fn ->
               {:ok, %{type: :refund, full: true, amount: 24_000}}
             end)

    assert [[0]] =
             Ecto.Adapters.SQL.query!(
               BillingCore.Repo,
               "SELECT COUNT(*) FROM credit_grants WHERE billing_account_id = $1 AND status = 'active'",
               [pool_ba]
             ).rows
  end
end
