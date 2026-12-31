defmodule BillingStripe.UpgradeResetTest do
  use SystemsClock.Case, async: false

  alias BillingStripe.{SubscriptionChanges, Webhooks}

  defmodule TimeoutAPI do
    @moduledoc false
    # Every subscription write times out. Everything else is the shared fake.
    for {name, arity} <- BillingStripe.TestAPI.__info__(:functions),
        name not in [:behaviour_info] do
      args = Macro.generate_arguments(arity, __MODULE__)
      defdelegate unquote(name)(unquote_splicing(args)), to: BillingStripe.TestAPI
    end

    def update_subscription(_id, _params, _opts), do: timeout(:update_subscription)
    def create_subscription_schedule(_params, _opts), do: timeout(:create_schedule)

    defp timeout(name) do
      Agent.update(BillingStripe.TestAPI.Recorder, &[{name} | &1])
      {:error, :timeout}
    end
  end

  @personal "comma_personal_monthly_v1"
  @personal_credits 80_000_000
  @max "comma_max_v1"
  @max_credits 500_000_000
  @provider_state [
    :test_payment_intents,
    :test_charges,
    :test_disputes,
    :test_subscriptions,
    :test_invoices
  ]

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(BillingCore.Repo)
    SystemsRuntime.put_env(:billing_stripe, :stripe_api, BillingStripe.TestAPI)
    clear = fn -> Enum.each(@provider_state, &SystemsRuntime.delete_env(:billing_stripe, &1)) end
    clear.()
    on_exit(clear)

    start_supervised!(%{
      id: BillingStripe.TestAPI.Recorder,
      start: {Agent, :start_link, [fn -> [] end, [name: BillingStripe.TestAPI.Recorder]]}
    })

    assert {:ok, _} = BillingStripe.sync_prices(Comma.Billing.PricingV1.catalog())
    :ok
  end

  test "an upgrade in the same calendar month replaces the old credits with the new plan's" do
    account = "ba_same_month"
    starts = ~U[2026-12-01 00:00:00Z]
    at = ~U[2026-12-10 08:30:00Z]
    pay(account, "in_old", @personal, starts, month_after(starts))
    spend("in_old", 30_000_000)
    pay_upgrade(account, "in_new", @max, at)

    assert [
             %{invoices: ["in_old"], starts: ^starts, ends: ^at, key: old_key},
             %{invoices: ["in_new"], starts: ^at, ends: new_end, key: new_key}
           ] = cycles(account)

    assert new_end == month_after(at)
    assert old_key != new_key

    assert grants(account) == %{
             "in_old" => {0, "revoked"},
             "in_new" => {@max_credits, "active"}
           }

    assert spendable(account, DateTime.add(at, 1, :hour)) == @max_credits
  end

  test "an upgrade revokes an old grant that has no credits left" do
    account = "ba_spent"
    starts = ~U[2026-12-01 00:00:00Z]
    pay(account, "in_old", @personal, starts, month_after(starts))
    spend("in_old", @personal_credits)
    assert grants(account)["in_old"] == {0, "active"}

    pay_upgrade(account, "in_new", @max, ~U[2026-12-10 08:30:00Z])

    assert grants(account)["in_old"] == {0, "revoked"}
  end

  test "an upgrade in the next calendar month ends the old cycle and later invoices skip it" do
    account = "ba_next_month"
    starts = ~U[2026-12-20 00:00:00Z]
    at = ~U[2027-01-05 00:00:00Z]
    renews = month_after(at)
    pay(account, "in_old", @personal, starts, month_after(starts))
    pay_upgrade(account, "in_new", @max, at)
    pay(account, "in_renewal", @max, renews, month_after(renews))

    assert [
             %{invoices: ["in_old"], ends: ^at},
             %{invoices: ["in_new"], starts: ^at, ends: ^renews},
             %{invoices: ["in_renewal"], starts: ^renews}
           ] = cycles(account)

    assert grants(account) == %{
             "in_old" => {0, "revoked"},
             "in_new" => {@max_credits, "active"},
             "in_renewal" => {@max_credits, "active"}
           }

    assert spendable(account, DateTime.add(at, 1, :hour)) == @max_credits
  end

  test "a second upgrade in the same month replaces the first one" do
    account = "ba_twice"
    starts = ~U[2026-12-01 00:00:00Z]
    second = ~U[2026-12-20 00:00:00Z]
    pay(account, "in_old", @personal, starts, month_after(starts))
    first_upgrade = pay_upgrade(account, "in_pro", "comma_pro_v1", ~U[2026-12-10 00:00:00Z])
    pay_upgrade(account, "in_max", @max, second)
    before = snapshot(account)

    assert grants(account) == %{
             "in_old" => {0, "revoked"},
             "in_pro" => {0, "revoked"},
             "in_max" => {@max_credits, "active"}
           }

    assert {:ok, _} = deliver("evt_in_pro_again", "invoice.paid", first_upgrade)
    assert snapshot(account) == before
  end

  test "repeated events for the upgrade or the replaced payment change nothing" do
    account = "ba_replay"
    starts = ~U[2026-12-01 00:00:00Z]
    old = pay(account, "in_old", @personal, starts, month_after(starts))

    # Fewer credits than the old plan: the old invoice must not top up the new cycle.
    new = pay_upgrade(account, "in_new", "comma_pro_v1", ~U[2026-12-10 08:30:00Z])
    spend("in_new", 1_000_000)
    before = snapshot(account)

    assert grants(account) == %{
             "in_old" => {0, "revoked"},
             "in_new" => {59_000_000, "active"}
           }

    assert {:ok, %{idempotent: true}} = deliver("evt_in_new", "invoice.paid", new)
    assert snapshot(account) == before
    assert {:ok, %{idempotent: false}} = deliver("evt_in_new_again", "invoice.paid", new)
    assert snapshot(account) == before
    assert {:ok, %{idempotent: false}} = deliver("evt_in_old_again", "invoice.paid", old)
    assert snapshot(account) == before
  end

  test "an upgrade in the second that the old cycle started leaves one spendable grant" do
    account = "ba_same_second"
    at = ~U[2026-12-10 08:30:00Z]
    old = pay(account, "in_old", "comma_value_v1", at, month_after(at))
    first = pay_upgrade(account, "in_pro", "comma_pro_v1", at)

    assert grants(account) == %{
             "in_old" => {0, "revoked"},
             "in_pro" => {60_000_000, "active"}
           }

    second = pay_upgrade(account, "in_max", @max, at)

    assert grants(account) == %{
             "in_old" => {0, "revoked"},
             "in_pro" => {0, "revoked"},
             "in_max" => {@max_credits, "active"}
           }

    assert spendable(account, DateTime.add(at, 1, :hour)) == @max_credits
    before = snapshot(account)

    for invoice <- [old, first, second] do
      assert {:ok, %{idempotent: false}} =
               deliver("evt_#{invoice["id"]}_again", "invoice.paid", invoice)

      assert snapshot(account) == before
    end
  end

  test "a webhook clears an upgrade whose price another actor already applied" do
    account = "ba_stale_upgrade"
    {starts, ends, now} = open_change(account, @max)
    assert requests(:update_subscription) == 1
    assert operation(account)["kind"] == "upgrade"

    put_subscription(account, @max, now, month_after(now), "in_foreign")
    foreign = invoice(account, "in_foreign", @max, now, month_after(now), "subscription_update")
    put_provider(:test_invoices, "in_foreign", foreign)
    deliver_paid(foreign)

    assert operation(account) == nil
    assert requests(:update_subscription) == 1

    assert grants(account) == %{
             "in_old" => {0, "revoked"},
             "in_foreign" => {@max_credits, "active"}
           }

    assert spendable(account, now) == @max_credits
    before = snapshot(account)
    assert {:ok, _} = deliver("evt_in_foreign_again", "invoice.paid", foreign)
    assert snapshot(account) == before

    assert {:error, :subscription_quote_changed} =
             SubscriptionChanges.change(command(account, @max, ends, starts))

    assert requests(:update_subscription) == 1
  end

  test "a webhook clears a downgrade whose subscription another actor changed" do
    account = "ba_stale_downgrade"
    {starts, ends, _now} = open_change(account, "comma_value_v1")
    assert operation(account)["kind"] == "downgrade"
    put_subscription(account, @max, starts, ends, nil)

    assert {:ok, _} =
             deliver("evt_stale_downgrade", "customer.subscription.updated", %{
               "id" => "sub_" <> account
             })

    assert operation(account) == nil
    assert requests(:create_schedule) == 1
  end

  test "a webhook keeps an upgrade whose result is still unknown" do
    account = "ba_unknown_upgrade"
    open_change(account, @max)
    event = %{"id" => "sub_" <> account}

    assert {:error, :timeout} = deliver("evt_unknown", "customer.subscription.updated", event)
    assert operation(account)["kind"] == "upgrade"
  end

  test "a refund or a won dispute of the replaced payment changes no credits" do
    now = SystemsClock.utc_now() |> DateTime.truncate(:second)
    starts = DateTime.add(now, -10, :day)
    at = DateTime.add(now, -1, :day)

    refunded = "ba_refund_old"
    pay(refunded, "in_refund_old", @personal, starts, DateTime.add(now, 20, :day))
    pay_upgrade(refunded, "in_refund_new", @max, at)

    charge = %{
      "id" => "ch_old",
      "payment_intent" => "pi_in_refund_old",
      "amount" => 990,
      "amount_refunded" => 990
    }

    put_provider(:test_charges, "ch_old", charge)

    assert {:ok, %{result: %{grants: [%{applied_credits: 0}]}}} =
             deliver("evt_refund_old", "charge.refunded", charge)

    assert grants(refunded) == %{
             "in_refund_old" => {0, "revoked"},
             "in_refund_new" => {@max_credits, "active"}
           }

    # The dispute opens before the upgrade and is won after it.
    disputed = "ba_dispute_old"
    pay(disputed, "in_dispute_old", @personal, starts, DateTime.add(now, 20, :day))
    dispute = %{"id" => "dp_old", "payment_intent" => "pi_in_dispute_old"}
    settle(dispute, "under_review", "charge.dispute.created")
    pay_upgrade(disputed, "in_dispute_new", @max, at)
    settle(dispute, "won", "charge.dispute.closed")

    assert {0, _status} = grants(disputed)["in_dispute_old"]
    assert grants(disputed)["in_dispute_new"] == {@max_credits, "active"}
    assert map_size(grants(disputed)) == 2
    assert spendable(disputed, now) == @max_credits
  end

  test "an upgrade keeps credit packs bought during the old cycle" do
    account = "ba_pack"
    starts = ~U[2026-12-01 00:00:00Z]
    at = ~U[2026-12-10 08:30:00Z]
    pay(account, "in_old", @personal, starts, month_after(starts))
    plan = plan("comma_addon_4m_v1")
    put_payment("pi_pack", plan.amount_minor, ~U[2026-12-05 00:00:00Z])

    session = %{
      "id" => "cs_pack",
      "mode" => "payment",
      "payment_status" => "paid",
      "payment_intent" => "pi_pack",
      "metadata" => metadata(account, plan)
    }

    assert {:ok, _} = deliver("evt_pack", "checkout.session.completed", session)
    pay_upgrade(account, "in_new", @max, at)

    assert spendable(account, DateTime.add(at, 1, :hour)) == @max_credits + 4_000_000
  end

  defp pay(account, id, key, starts, ends),
    do: deliver_paid(invoice(account, id, key, starts, ends, "subscription_cycle"))

  defp pay_upgrade(account, id, key, at),
    do: deliver_paid(invoice(account, id, key, at, month_after(at), "subscription_update"))

  defp deliver_paid(invoice) do
    assert {:ok, _} = deliver("evt_" <> invoice["id"], "invoice.paid", invoice)
    invoice
  end

  defp settle(dispute, status, type) do
    dispute = Map.put(dispute, "status", status)
    put_provider(:test_disputes, dispute["id"], dispute)
    assert {:ok, _} = deliver("evt_dispute_" <> status, type, dispute)
  end

  # Pays for the Pro plan, then asks for a change that Stripe does not answer.
  defp open_change(account, target) do
    SystemsRuntime.put_env(:billing_stripe, :stripe_api, TimeoutAPI)
    now = SystemsClock.utc_now() |> DateTime.truncate(:second)
    starts = DateTime.add(now, -10, :day)
    ends = DateTime.add(now, 20, :day)
    pay(account, "in_old", "comma_pro_v1", starts, ends)
    put_subscription(account, "comma_pro_v1", starts, ends, nil)

    assert {:error, :timeout} = SubscriptionChanges.change(command(account, target, ends, now))
    {starts, ends, now}
  end

  defp command(account, target, ends, at) do
    keys = Enum.map(Comma.Billing.PricingV1.catalog().versions, & &1.provider_lookup_key)

    for key <- [target, "comma_pro_v1"] do
      plan = plan(key)
      metadata = Map.put(plan.provider_metadata, "comma_purchasable", true)

      query!(
        "UPDATE billing_provider_prices SET metadata = $2 WHERE provider = 'stripe' AND provider_lookup_key = $1",
        [key, metadata]
      )
    end

    %{
      billing_account_id: account,
      subscription_id: "sub_" <> account,
      customer_id: "cus_" <> account,
      idempotency_key: "change_" <> account,
      provider_price_id: plan(target).provider_price_id,
      current_price_id: plan("comma_pro_v1").provider_price_id,
      purchasable_keys: keys,
      period_end: DateTime.to_unix(ends),
      proration_date: DateTime.to_unix(at),
      success_url: "https://comma.test/return"
    }
  end

  defp put_subscription(account, key, starts, ends, latest_invoice) do
    put_provider(:test_subscriptions, "sub_" <> account, %{
      "id" => "sub_" <> account,
      "customer" => "cus_" <> account,
      "status" => "active",
      "metadata" => metadata(account, plan(key)),
      "schedule" => nil,
      "latest_invoice" => latest_invoice,
      "items" => %{
        "data" => [
          %{
            "id" => "si_" <> account,
            "price" => plan(key).provider_price_id,
            "current_period_start" => DateTime.to_unix(starts),
            "current_period_end" => DateTime.to_unix(ends)
          }
        ]
      }
    })
  end

  defp operation(account) do
    [[metadata]] =
      query!("SELECT source_metadata FROM billing_subscriptions WHERE billing_account_id = $1", [
        account
      ])

    metadata["change_operation"]
  end

  defp requests(name),
    do: Agent.get(BillingStripe.TestAPI.Recorder, &Enum.count(&1, fn call -> call == {name} end))

  defp month_after(at), do: DateTime.shift(at, month: 1)

  defp plan(key) do
    {:ok, plan} =
      BillingCommerce.get_provider_plan(%{
        surface: "comma",
        provider: "stripe",
        provider_lookup_key: key
      })

    plan
  end

  defp invoice(account, id, key, starts, ends, reason) do
    plan = plan(key)
    put_payment("pi_" <> id, plan.amount_minor, starts)

    %{
      "id" => id,
      "billing_reason" => reason,
      "subscription" => "sub_" <> account,
      "amount_paid" => plan.amount_minor,
      "payment_intent" => "pi_" <> id,
      "status_transitions" => %{"paid_at" => DateTime.to_unix(starts)},
      "metadata" => metadata(account, plan),
      "lines" => %{
        "has_more" => false,
        "data" => [
          %{
            "amount" => plan.amount_minor,
            "price" => %{"id" => plan.provider_price_id},
            "period" => %{"start" => DateTime.to_unix(starts), "end" => DateTime.to_unix(ends)}
          }
        ]
      }
    }
  end

  defp metadata(account, plan) do
    %{
      "billing_account_id" => account,
      "surface" => "comma",
      "product_owner_type" => "workspace",
      "product_owner_id" => "wsp_" <> account,
      "package_code" => plan.package_code,
      "package_version" => plan.package_version
    }
  end

  defp put_payment(id, amount, at) do
    put_provider(:test_payment_intents, id, %{
      "id" => id,
      "status" => "succeeded",
      "amount_received" => amount,
      "latest_charge" => %{"paid" => true, "created" => DateTime.to_unix(at)},
      "metadata" => %{}
    })
  end

  defp put_provider(key, id, value) do
    current = SystemsRuntime.get_env(:billing_stripe, key, %{})
    SystemsRuntime.put_env(:billing_stripe, key, Map.put(current, id, value))
  end

  defp deliver(id, type, object) do
    event = %{
      "id" => id,
      "type" => type,
      "created" => DateTime.to_unix(~U[2026-12-05 00:00:00Z]),
      "data" => %{"object" => object}
    }

    Webhooks.handle_webhook(Jason.encode!(event), "upgrade_reset", [])
  end

  defp query!(sql, params), do: Ecto.Adapters.SQL.query!(BillingCore.Repo, sql, params).rows

  defp spend(invoice, credits) do
    query!(
      "UPDATE credit_grants SET remaining_credits = remaining_credits - $2 WHERE metadata->>'stripe_invoice_id' = $1",
      [invoice, credits]
    )
  end

  defp grants(account) do
    for [invoice, remaining, status] <-
          query!(
            "SELECT metadata->>'stripe_invoice_id', remaining_credits, status FROM credit_grants WHERE billing_account_id = $1",
            [account]
          ),
        into: %{},
        do: {invoice, {remaining, status}}
  end

  defp cycles(account) do
    for [key, starts, ends, metadata] <-
          query!(
            "SELECT cycle_key, period_start, period_end, source_metadata FROM billing_subscription_cycles WHERE billing_account_id = $1 ORDER BY period_start, cycle_key, id",
            [account]
          ) do
      %{
        key: key,
        starts: DateTime.truncate(starts, :second),
        ends: DateTime.truncate(ends, :second),
        invoices: Map.keys(metadata["payment_sources"])
      }
    end
  end

  defp snapshot(account) do
    {cycles(account), grants(account),
     query!(
       "SELECT id, event_type, credits_delta FROM credit_grant_events WHERE billing_account_id = $1 ORDER BY id",
       [account]
     )}
  end

  # The same grant window that charging uses.
  defp spendable(account, at) do
    [[credits]] =
      query!(
        "SELECT COALESCE(SUM(remaining_credits), 0)::bigint FROM credit_grants WHERE billing_account_id = $1 AND status = 'active' AND valid_from <= $2 AND expires_at > $2",
        [account, at]
      )

    credits
  end
end
