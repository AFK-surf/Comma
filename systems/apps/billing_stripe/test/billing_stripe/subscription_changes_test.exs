defmodule BillingStripe.SubscriptionChangesTest do
  require SystemsRuntime.Proc

  use SystemsClock.Case, async: false
  alias BillingStripe.SubscriptionChanges

  setup tags do
    sandbox = tags[:sandbox] != false
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(BillingCore.Repo, sandbox: sandbox)
    old = SystemsRuntime.get_env(:billing_stripe, :stripe_api)

    on_exit(fn -> SystemsRuntime.put_env(:billing_stripe, :stripe_api, old) end)
    SystemsRuntime.put_env(:billing_stripe, :stripe_api, BillingStripe.TestAPI)

    start_supervised!(%{
      id: BillingStripe.TestAPI.Recorder,
      start: {Agent, :start_link, [fn -> [] end, [name: BillingStripe.TestAPI.Recorder]]}
    })

    catalog = Comma.Billing.PricingV1.catalog()
    lookup_keys = catalog.versions |> Enum.map(& &1.provider_lookup_key) |> Enum.uniq()
    unless sandbox, do: register_price_cleanup(lookup_keys)

    {:ok, %{provider_prices: prices}} = BillingStripe.sync_prices(catalog)

    for price <- prices do
      {:ok, _} =
        BillingCommerce.put_provider_price(put_in(price, [:metadata, "comma_purchasable"], true))
    end

    SystemsRuntime.put_env(:billing_stripe, :stripe_api, __MODULE__.API)

    start_supervised!(%{
      id: __MODULE__.State,
      start:
        {Agent, :start_link,
         [
           fn ->
             %{calls: [], update_requests: 0, results: %{}, payment: :paid, invoices: %{}}
           end,
           [name: __MODULE__.State]
         ]}
    })

    :ok
  end

  test "the new personal plan rejects fresh changes from all legacy subscription tiers" do
    personal = "comma_personal_monthly_v2"
    keys = Comma.Billing.PricingV1.purchasable_keys()

    assert personal in keys

    attrs = subscription("month", "comma_value_v1")

    for version <- Comma.Billing.PricingV1.catalog().versions,
        version.kind == "subscription" and version.provider_lookup_key not in keys do
      set_price(plan(version.provider_lookup_key).provider_price_id)
      command = %{command(attrs, personal, version.provider_lookup_key) | purchasable_keys: keys}

      assert {:error, :plan_not_purchasable} = SubscriptionChanges.preview(command)
      assert {:error, :plan_not_purchasable} = SubscriptionChanges.change(command)
    end

    set_price(plan(personal).provider_price_id)

    for version <- Comma.Billing.PricingV1.catalog().versions,
        version.provider_lookup_key not in keys do
      command = %{
        command(attrs, version.provider_lookup_key, version.provider_lookup_key)
        | purchasable_keys: keys
      }

      assert {:error, :plan_not_purchasable} = SubscriptionChanges.preview(command)
      assert {:error, :plan_not_purchasable} = SubscriptionChanges.change(command)
    end

    assert state().calls == []
  end

  test "legacy monthly tiers can preview and upgrade into an on-sale target, never back to retired tiers" do
    changeable = Comma.Billing.PricingV1.changeable_keys()
    on_sale = ["comma_max_v1"]

    attrs = subscription("month", "comma_value_v1")

    attrs =
      Enum.reduce(~w(comma_value_v1 comma_pro_v1 comma_personal_monthly_v1), attrs, fn legacy,
                                                                                       acc ->
        set_price(plan(legacy).provider_price_id)
        baseline_updates = length(updates())

        command =
          command(acc, "comma_max_v1", "upgrade_from_#{legacy}")
          |> Map.merge(%{purchasable_keys: on_sale, changeable_keys: changeable})

        assert {:ok, %{effect: "upgrade", amount_minor: 20_000}} =
                 SubscriptionChanges.preview(command)

        assert {:ok, %{effect: "upgraded"}} = SubscriptionChanges.change(command)
        assert current_price() == plan("comma_max_v1").provider_price_id

        [{:update, "sub_change", params, _opts} | _] = updates()
        assert length(updates()) == baseline_updates + 1
        assert params["billing_cycle_anchor"] == "now"
        assert params["proration_behavior"] == "none"

        %{acc | period_end: current_period_end()}
      end)

    # Even with changeable_keys injected, switching back to any retired target is rejected.
    calls_before = length(state().calls)

    for source <- ["comma_max_v1", "comma_value_v1"],
        retired <- ~w(comma_value_v1 comma_pro_v1 comma_pro_plus_v1 comma_personal_monthly_v1) do
      set_price(plan(source).provider_price_id)

      command =
        command(attrs, retired, "reject_#{source}_to_#{retired}")
        |> Map.merge(%{purchasable_keys: on_sale, changeable_keys: changeable})

      assert {:error, :plan_not_purchasable} = SubscriptionChanges.preview(command)
      assert {:error, :plan_not_purchasable} = SubscriptionChanges.change(command)
    end

    assert length(state().calls) == calls_before
  end

  test "legacy personal v1 schedules change to personal v2 and re-selecting v1 cancels it, while annual tiers remain rejected" do
    purchasable = Comma.Billing.PricingV1.purchasable_keys()
    changeable = Comma.Billing.PricingV1.changeable_keys()
    attrs = subscription("month", "comma_personal_monthly_v1")

    to_v2 =
      command(attrs, "comma_personal_monthly_v2", "personal_v1_to_v2")
      |> Map.merge(%{purchasable_keys: purchasable, changeable_keys: changeable})

    assert {:ok, %{effect: "downgrade", amount_minor: 0}} =
             SubscriptionChanges.preview(to_v2)

    assert {:ok, %{effect: "downgrade_scheduled", effective_at: ends}} =
             SubscriptionChanges.change(to_v2)

    assert ends == attrs.period_end
    assert current_price() == plan("comma_personal_monthly_v1").provider_price_id
    assert future_price() == plan("comma_personal_monthly_v2").provider_price_id

    keep_v1 =
      command(attrs, "comma_personal_monthly_v1", "personal_v1_keep")
      |> Map.merge(%{purchasable_keys: purchasable, changeable_keys: changeable})

    assert {:ok, %{effect: "keep_current", amount_minor: 0}} =
             SubscriptionChanges.preview(keep_v1)

    assert {:ok, %{effect: "kept_current"}} = SubscriptionChanges.change(keep_v1)
    assert current()["schedule"] == nil

    calls_before_annual = length(state().calls)

    for version <- Comma.Billing.PricingV1.catalog().versions,
        version.kind == "subscription" and version.billing_period == "year" do
      set_price(plan(version.provider_lookup_key).provider_price_id)

      annual =
        command(attrs, "comma_personal_monthly_v2", "annual_#{version.provider_lookup_key}")
        |> Map.merge(%{purchasable_keys: purchasable, changeable_keys: changeable})

      assert {:error, :plan_not_purchasable} = SubscriptionChanges.preview(annual)
      assert {:error, :plan_not_purchasable} = SubscriptionChanges.change(annual)
    end

    assert length(state().calls) == calls_before_annual
  end

  test "an accepted downgrade recovers after sales stop and its schedule can be released" do
    attrs = subscription("month", "comma_pro_v1")
    Agent.update(__MODULE__.State, &Map.put(&1, :fail_schedule_update, true))
    command = command(attrs, "comma_value_v1", "before_cutover")

    assert {:error, :timeout} = SubscriptionChanges.change(command)

    keys = Comma.Billing.PricingV1.purchasable_keys()
    accepted = %{command | purchasable_keys: keys}
    assert {:ok, %{effect: "downgrade"}} = SubscriptionChanges.preview(accepted)
    assert {:ok, %{effect: "downgrade_scheduled"}} = SubscriptionChanges.change(accepted)

    assert future_price() == plan("comma_value_v1").provider_price_id
    assert Enum.count(state().calls, &(elem(&1, 0) == :create_schedule)) == 1

    cancel = %{command(attrs, "comma_pro_v1", "keep_current") | purchasable_keys: keys}
    assert {:ok, %{effect: "keep_current"}} = SubscriptionChanges.preview(cancel)
    assert {:ok, %{effect: "kept_current"}} = SubscriptionChanges.change(cancel)
    assert current()["schedule"] == nil
  end

  test "with both prices on sale, one downgrade target is replaced, current selection clears it, and higher selection upgrades" do
    attrs = subscription("month", "comma_max_v1")
    assert {:ok, %{effect: "downgrade_scheduled"}} = change(attrs, "comma_value_v1")
    assert future_price() == plan("comma_value_v1").provider_price_id
    assert {:ok, _} = change(attrs, "comma_pro_v1")
    assert future_price() == plan("comma_pro_v1").provider_price_id
    assert current_price() == plan("comma_max_v1").provider_price_id
    assert {:ok, %{effect: "kept_current"}} = change(attrs, "comma_max_v1")
    assert current()["schedule"] == nil
    set_price(plan("comma_pro_v1").provider_price_id)
    assert {:ok, _} = change(attrs, "comma_value_v1")
    assert {:ok, %{effect: "upgraded"}} = change(attrs, "comma_max_v1")
    assert current()["schedule"] == nil
    assert current_price() == plan("comma_max_v1").provider_price_id
  end

  test "yearly downgrade starts at next yearly renewal and rejects monthly changes" do
    attrs = subscription("year", "comma_pro_annual_v1")
    assert {:ok, %{effective_at: ends}} = change(attrs, "comma_value_annual_v1")
    assert ends == attrs.period_end

    assert List.last(current()["schedule"]["phases"])["duration"] == %{
             "interval" => "year",
             "interval_count" => 1
           }

    assert current_price() == plan("comma_pro_annual_v1").provider_price_id

    assert {:error, :subscription_billing_period_change_unavailable} =
             change(attrs, "comma_value_v1")
  end

  test "failed upgrade cancels old downgrade and resumes only its original payment" do
    attrs = subscription("month", "comma_pro_v1")
    assert {:ok, _} = change(attrs, "comma_value_v1")
    Agent.update(__MODULE__.State, &Map.put(&1, :payment, :pending))
    command = command(attrs, "comma_max_v1", "failed_upgrade")
    assert {:ok, %{effect: "payment_required"}} = SubscriptionChanges.change(command)
    assert current_price() == plan("comma_pro_v1").provider_price_id
    assert current()["schedule"] == nil
    assert {:ok, %{effect: "payment_required"}} = SubscriptionChanges.change(command)
    assert state().update_requests == 1
    assert {:error, :subscription_payment_pending} = change(attrs, "comma_value_v1")
  end

  test "payment succeeded but response lost recovers exact invoice without a second charge" do
    attrs = subscription("month", "comma_value_v1")
    Agent.update(__MODULE__.State, &Map.put(&1, :lose_response, true))
    command = command(attrs, "comma_pro_v1", "lost_response")
    assert {:error, :timeout} = SubscriptionChanges.change(command)
    after_cutover = %{command | purchasable_keys: Comma.Billing.PricingV1.purchasable_keys()}
    assert current_period_end() != attrs.period_end
    assert {:ok, %{effect: "upgraded"}} = SubscriptionChanges.change(after_cutover)
    assert state().update_requests == 1
  end

  test "same request resumes an attached schedule after its target update failed" do
    attrs = subscription("month", "comma_pro_v1")
    Agent.update(__MODULE__.State, &Map.put(&1, :fail_schedule_update, true))
    command = command(attrs, "comma_value_v1", "interrupted_downgrade")
    assert {:error, :timeout} = SubscriptionChanges.change(command)
    assert current()["schedule"]["metadata"] == %{}

    mistaken_target = %{
      command
      | provider_price_id: plan("comma_personal_monthly_v2").provider_price_id
    }

    assert {:error, :subscription_quote_changed} = SubscriptionChanges.change(mistaken_target)
    assert current()["schedule"]["metadata"] == %{}

    assert {:error, :subscription_quote_changed} =
             SubscriptionChanges.change(%{command | idempotency_key: "after_reload"})

    assert future_price() == plan("comma_value_v1").provider_price_id
    assert Enum.count(state().calls, &(elem(&1, 0) == :create_schedule)) == 1

    assert {:ok, %{effect: "downgrade_scheduled"}} =
             SubscriptionChanges.change(%{command | idempotency_key: "new_confirmation"})
  end

  @tag sandbox: false
  test "a stale downgrade recovery cannot overwrite a newer operation after waiting for its owner lock" do
    repo = BillingCore.Repo

    try do
      attrs = subscription("month", "comma_pro_v1")
      Agent.update(__MODULE__.State, &Map.put(&1, :fail_schedule_update, true))

      assert {:error, :timeout} =
               SubscriptionChanges.change(command(attrs, "comma_value_v1", "old_downgrade"))

      owner = SystemsRuntime.Proc.self()

      {:ok, task} =
        repo.transaction(fn ->
          Ecto.Adapters.SQL.query!(
            repo,
            "SELECT id FROM billing_accounts WHERE id='ba_change' FOR UPDATE"
          )

          task =
            SystemsRuntime.Task.async(fn ->
              Ecto.Adapters.SQL.Sandbox.unboxed_run(repo, fn ->
                [[pid]] = Ecto.Adapters.SQL.query!(repo, "SELECT pg_backend_pid()").rows
                SystemsRuntime.Proc.send(owner, {:backend, pid})
                SubscriptionChanges.reconcile("sub_change", current())
              end)
            end)

          pid =
            SystemsRuntime.Proc.receive do
              {:backend, pid} -> pid
            end

          assert wait_for_owner_lock(repo, pid, 100)

          Ecto.Adapters.SQL.query!(
            repo,
            "UPDATE billing_subscriptions SET source_metadata=jsonb_set(source_metadata, '{change_operation,key}', '\"new_downgrade\"') WHERE source_id='sub_change'"
          )

          task
        end)

      assert {:error, :subscription_quote_changed} = SystemsRuntime.Task.await(task, :infinity)

      [[%{"change_operation" => %{"key" => "new_downgrade"}}]] =
        Ecto.Adapters.SQL.query!(
          repo,
          "SELECT source_metadata FROM billing_subscriptions WHERE source_id='sub_change'"
        ).rows

      refute Enum.any?(state().calls, &(elem(&1, 0) == :schedule))
    after
      for table <-
            ~w(credit_grant_events credit_grants billing_subscription_cycles billing_subscriptions credit_balances billing_accounts) do
        column = if table == "billing_accounts", do: "id", else: "billing_account_id"
        Ecto.Adapters.SQL.query!(repo, "DELETE FROM #{table} WHERE #{column}='ba_change'")
      end
    end
  end

  defp wait_for_owner_lock(_repo, _pid, 0), do: false

  defp wait_for_owner_lock(repo, pid, attempts) do
    case Ecto.Adapters.SQL.query!(
           repo,
           "SELECT wait_event_type FROM pg_stat_activity WHERE pid=$1",
           [pid]
         ).rows do
      [["Lock"]] ->
        true

      _ ->
        SystemsRuntime.Proc.receive do
        after
          20 -> :ok
        end

        wait_for_owner_lock(repo, pid, attempts - 1)
    end
  end

  test "new charges require an active subscription and recorded paid tier, but pending recovery continues" do
    attrs = subscription("month", "comma_value_v1")

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      "UPDATE billing_subscription_cycles SET source_metadata = '{}' WHERE billing_account_id = 'ba_change'"
    )

    assert {:error, :stripe_prior_payment_not_recorded} = change(attrs, "comma_pro_v1")
    assert state().update_requests == 0
    set_price(plan("comma_value_v1").provider_price_id)
    Agent.update(__MODULE__.State, &put_in(&1, [:subscription, "status"], "past_due"))
    assert {:error, :subscription_payment_pending} = change(attrs, "comma_pro_v1")

    Agent.update(
      __MODULE__.State,
      &(&1 |> put_in([:subscription, "status"], "active") |> Map.put(:payment, :pending))
    )

    command = command(attrs, "comma_pro_v1", "recover_due")
    assert {:ok, %{effect: "payment_required"}} = SubscriptionChanges.change(command)
    Agent.update(__MODULE__.State, &put_in(&1, [:subscription, "status"], "past_due"))
    assert {:ok, %{effect: "payment_required"}} = SubscriptionChanges.change(command)
    assert state().update_requests == 1
  end

  test "changed billing period invalidates confirmation and keep current cannot restore cancelled renewal" do
    attrs = subscription("month", "comma_pro_v1")

    Agent.update(__MODULE__.State, fn s ->
      put_in(
        s,
        [:subscription, "items", "data", Access.at(0), "current_period_end"],
        attrs.period_end + 3600
      )
    end)

    assert {:error, :subscription_quote_changed} = change(attrs, "comma_value_v1")
    attrs = %{attrs | period_end: attrs.period_end + 3600}
    assert {:ok, _} = change(attrs, "comma_value_v1")

    assert {:ok, %{effect: "cancellation_scheduled"}} =
             SubscriptionChanges.cancel(Map.put(attrs, :idempotency_key, "cancel"))

    assert {:ok, %{effect: "kept_current"}} = change(attrs, "comma_pro_v1")
    assert current()["schedule"]["end_behavior"] == "cancel"
  end

  test "a monthly upgrade quotes and charges the full new price and restarts the cycle" do
    attrs = subscription("month", "comma_value_v1")
    command = command(attrs, "comma_pro_v1", "reset")

    assert {:ok, %{effect: "upgrade", amount_minor: 6_000}} = SubscriptionChanges.preview(command)
    assert {:ok, %{effect: "upgraded"}} = SubscriptionChanges.change(command)

    assert [{:update, "sub_change", params, _opts}] = updates()
    assert params["billing_cycle_anchor"] == "now"
    assert params["proration_behavior"] == "none"
    refute Map.has_key?(params, "proration_date")
  end

  test "a higher price with fewer credits is an upgrade, and the reverse is a downgrade" do
    attrs = subscription("month", "comma_personal_monthly_v1")
    pro = command(attrs, "comma_pro_v1", "to_pro")

    assert plan("comma_pro_v1").grant_credits < plan("comma_personal_monthly_v1").grant_credits
    assert {:ok, %{effect: "upgrade"}} = SubscriptionChanges.preview(pro)
    assert {:ok, %{effect: "upgraded"}} = SubscriptionChanges.change(pro)

    set_price(plan("comma_pro_v1").provider_price_id)
    attrs = %{attrs | period_end: current_period_end()}
    personal = command(attrs, "comma_personal_monthly_v1", "to_personal")
    assert {:ok, %{effect: "downgrade"}} = SubscriptionChanges.preview(personal)
    assert {:ok, %{effect: "downgrade_scheduled"}} = SubscriptionChanges.change(personal)
  end

  test "annual and flexible billing mode subscriptions cannot upgrade" do
    attrs = subscription("month", "comma_value_v1")

    Agent.update(
      __MODULE__.State,
      &put_in(&1, [:subscription, "billing_mode"], %{"type" => "flexible"})
    )

    flexible = command(attrs, "comma_pro_v1", "flexible")

    assert {:error, :subscription_upgrade_billing_mode_unsupported} =
             SubscriptionChanges.preview(flexible)

    assert {:error, :subscription_upgrade_billing_mode_unsupported} =
             SubscriptionChanges.change(flexible)

    set_price(plan("comma_value_annual_v1").provider_price_id)
    annual = command(attrs, "comma_pro_annual_v1", "annual")
    assert {:error, :subscription_upgrade_unavailable} = SubscriptionChanges.preview(annual)
    assert {:error, :subscription_upgrade_unavailable} = SubscriptionChanges.change(annual)
    assert state().update_requests == 0
  end

  test "a target price that this operation did not apply never charges again" do
    attrs = subscription("month", "comma_value_v1")
    # The provider rejects the first attempt, so the operation stays open.
    Agent.update(__MODULE__.State, &Map.put(&1, :fail_update, true))
    command = command(attrs, "comma_pro_v1", "foreign_price")
    assert {:error, :timeout} = SubscriptionChanges.change(command)

    # Another actor moves the subscription to the same price in the same period.
    set_price(plan("comma_pro_v1").provider_price_id)

    assert {:error, :subscription_quote_changed} = SubscriptionChanges.change(command)
    assert {:ok, _} = SubscriptionChanges.reconcile("sub_change", current())
    assert state().update_requests == 1
  end

  defp updates, do: Enum.filter(state().calls, &(elem(&1, 0) == :update))

  defp current_period_end,
    do: get_in(current(), ["items", "data", Access.at(0), "current_period_end"])

  def price_amount(price) do
    {:ok, plan} =
      BillingCommerce.get_provider_plan(%{
        surface: "comma",
        provider: "stripe",
        provider_price_id: price
      })

    plan.amount_minor
  end

  defp register_price_cleanup(lookup_keys) do
    existing_rows =
      Ecto.Adapters.SQL.query!(
        BillingCore.Repo,
        "SELECT id, provider_lookup_key, metadata FROM billing_provider_prices WHERE provider = 'stripe' AND provider_lookup_key = ANY($1::text[])",
        [lookup_keys]
      ).rows

    existing_keys = MapSet.new(existing_rows, fn [_id, key, _metadata] -> key end)
    owned_keys = Enum.reject(lookup_keys, &MapSet.member?(existing_keys, &1))

    if owned_keys != [] or existing_rows != [] do
      on_exit(fn ->
        Ecto.Adapters.SQL.Sandbox.unboxed_run(BillingCore.Repo, fn ->
          if owned_keys != [] do
            Ecto.Adapters.SQL.query!(
              BillingCore.Repo,
              "DELETE FROM billing_provider_prices WHERE provider = 'stripe' AND provider_lookup_key = ANY($1::text[])",
              [owned_keys]
            )
          end

          for [id, _key, metadata] <- existing_rows do
            Ecto.Adapters.SQL.query!(
              BillingCore.Repo,
              "UPDATE billing_provider_prices SET metadata = $1::jsonb WHERE id = $2 AND metadata IS DISTINCT FROM $1::jsonb",
              [metadata, id]
            )
          end
        end)
      end)
    end
  end

  defp subscription(period, key) do
    plan = plan(key)
    now = SystemsClock.utc_now()
    starts = DateTime.new!(Date.new!(now.year, now.month, 1), ~T[00:00:00], "Etc/UTC")
    ends = DateTime.shift(starts, month: if(period == "month", do: 1, else: 12))

    {:ok, _} =
      BillingCommerce.Subscriptions.create_subscription(%{
        billing_account_id: "ba_change",
        surface: "comma",
        product_owner_type: "workspace",
        product_owner_id: "wsp_change",
        package_code: plan.package_code,
        package_version: plan.package_version,
        source_type: "stripe_subscription",
        source_id: "sub_change",
        source_event_id: "in_initial",
        idempotency_key: "sub_change",
        periods: [%{cycle_key: "initial", valid_from: starts, expires_at: ends}]
      })

    sub = %{
      "id" => "sub_change",
      "customer" => "cus_change",
      "status" => "active",
      "metadata" => %{"surface" => "comma"},
      "schedule" => nil,
      "items" => %{
        "data" => [
          %{
            "id" => "si_change",
            "price" => plan.provider_price_id,
            "current_period_start" => DateTime.to_unix(starts),
            "current_period_end" => DateTime.to_unix(ends)
          }
        ]
      }
    }

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      "UPDATE billing_subscription_cycles SET source_metadata = $1 WHERE billing_account_id = 'ba_change'",
      [
        %{
          "payment_sources" => %{
            "in_initial" => %{
              "target_tier" => plan.grant_credits,
              "payment_intent_id" => "pi_initial"
            }
          }
        }
      ]
    )

    Agent.update(__MODULE__.State, &Map.put(&1, :subscription, sub))

    %{
      billing_account_id: "ba_change",
      subscription_id: "sub_change",
      customer_id: "cus_change",
      period_end: DateTime.to_unix(ends)
    }
  end

  defp plan(key) do
    {:ok, plan} =
      BillingCommerce.get_provider_plan(%{
        surface: "comma",
        provider: "stripe",
        provider_lookup_key: key
      })

    plan
  end

  defp command(attrs, key, request),
    do:
      Map.merge(attrs, %{
        provider_price_id: plan(key).provider_price_id,
        # These generic change tests also cover the pre-cutover sale policy.
        purchasable_keys:
          Enum.map(Comma.Billing.PricingV1.catalog().versions, & &1.provider_lookup_key),
        current_price_id: current_price(),
        proration_date: SystemsClock.system_time(:second),
        idempotency_key: request,
        success_url: "https://comma.test/return"
      })

  defp change(attrs, key),
    do:
      SubscriptionChanges.change(
        command(attrs, key, "change_#{SystemsRuntime.Proc.unique_integer([:positive])}")
      )

  defp state, do: Agent.get(__MODULE__.State, & &1)
  defp current, do: state().subscription
  defp current_price, do: get_in(current(), ["items", "data", Access.at(0), "price"])

  defp set_price(price) do
    {:ok, tier} =
      BillingCommerce.get_provider_plan(%{
        surface: "comma",
        provider: "stripe",
        provider_price_id: price
      })

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      "UPDATE billing_subscription_cycles SET source_metadata = $1 WHERE billing_account_id = 'ba_change'",
      [
        %{
          "payment_sources" => %{
            "in_current" => %{
              "target_tier" => tier.grant_credits,
              "payment_intent_id" => "pi_current"
            }
          }
        }
      ]
    )

    Agent.update(__MODULE__.State, fn s ->
      put_in(s, [:subscription, "items", "data", Access.at(0), "price"], price)
    end)
  end

  defp future_price,
    do:
      current()["schedule"]["phases"]
      |> List.last()
      |> Map.fetch!("items")
      |> hd()
      |> Map.fetch!("price")

  defmodule API do
    def retrieve_subscription(_, _, _),
      do: {:ok, Agent.get(BillingStripe.SubscriptionChangesTest.State, & &1.subscription)}

    # Stripe bills the full new price for a reset without proration.
    def preview_invoice(params, _) do
      %{items: [%{price: price}]} = details = params.subscription_details
      amount = BillingStripe.SubscriptionChangesTest.price_amount(price)
      reset? = details[:billing_cycle_anchor] == "now" and details.proration_behavior == "none"
      {:ok, %{"amount_due" => if(reset?, do: amount, else: 200), "currency" => "usd"}}
    end

    def create_subscription_schedule(_, opts) do
      mutate(:create_schedule, "sched_change", %{}, opts, fn s ->
        item = hd(s.subscription["items"]["data"])

        phase = %{
          "start_date" => item["current_period_start"],
          "end_date" => item["current_period_end"],
          "items" => [%{"price" => item["price"], "quantity" => 1}]
        }

        schedule = %{
          "id" => "sched_change",
          "metadata" => %{},
          "current_phase" => Map.take(phase, ["start_date", "end_date"]),
          "phases" => [phase],
          "end_behavior" => "release"
        }

        {schedule, put_in(s, [:subscription, "schedule"], schedule)}
      end)
    end

    def update_subscription_schedule(id, params, opts) do
      fail =
        Agent.get_and_update(BillingStripe.SubscriptionChangesTest.State, fn s ->
          {s[:fail_schedule_update], Map.delete(s, :fail_schedule_update)}
        end)

      if fail do
        {:error, :timeout}
      else
        mutate(:schedule, id, params, opts, fn s ->
          schedule = Map.merge(s.subscription["schedule"], stringify(params))
          {schedule, put_in(s, [:subscription, "schedule"], schedule)}
        end)
      end
    end

    def release_subscription_schedule(id, params, opts),
      do:
        mutate(:release, id, params, opts, fn s ->
          {%{"id" => id, "status" => "released"}, put_in(s, [:subscription, "schedule"], nil)}
        end)

    def update_subscription(id, params, opts) do
      fail =
        Agent.get_and_update(BillingStripe.SubscriptionChangesTest.State, fn s ->
          # Count every request, before the idempotency cache can answer it.
          {s[:fail_update],
           s |> Map.delete(:fail_update) |> Map.update!(:update_requests, &(&1 + 1))}
        end)

      if fail, do: {:error, :timeout}, else: apply_update(id, params, opts)
    end

    defp apply_update(id, params, opts) do
      result =
        mutate(:update, id, params, opts, fn s ->
          invoice_id = "in_" <> opts[:idempotency_key]
          paid = s.payment == :paid

          current =
            s.subscription
            |> Map.put("latest_invoice", invoice_id)
            |> Map.put(
              "pending_update",
              if(paid, do: nil, else: %{"expires_at" => SystemsClock.system_time(:second) + 3600})
            )

          current =
            if paid and params["items"],
              do:
                put_in(
                  current,
                  ["items", "data", Access.at(0), "price"],
                  hd(params["items"])["price"]
                ),
              else: current

          current =
            if paid and params["billing_cycle_anchor"] == "now" do
              now = SystemsClock.utc_now()

              update_in(current, ["items", "data", Access.at(0)], fn item ->
                Map.merge(item, %{
                  "current_period_start" => DateTime.to_unix(now),
                  "current_period_end" => DateTime.to_unix(DateTime.shift(now, month: 1)) + 1
                })
              end)
            else
              current
            end

          invoice = %{
            "id" => invoice_id,
            "status" => if(paid, do: "paid", else: "open"),
            "billing_reason" => "subscription_update",
            "metadata" => params["metadata"] || %{},
            "hosted_invoice_url" => "https://invoice.test/pay"
          }

          {current,
           s
           |> Map.put(:subscription, current)
           |> Map.update!(:invoices, &Map.put(&1, invoice_id, invoice))}
        end)

      Agent.get_and_update(BillingStripe.SubscriptionChangesTest.State, fn s ->
        if s[:lose_response],
          do: {{:error, :timeout}, Map.delete(s, :lose_response)},
          else: {result, s}
      end)
    end

    def retrieve_invoice(id, _, _),
      do: {:ok, Agent.get(BillingStripe.SubscriptionChangesTest.State, & &1.invoices[id])}

    defp mutate(name, id, params, opts, fun) do
      Agent.get_and_update(BillingStripe.SubscriptionChangesTest.State, fn s ->
        key = {name, opts[:idempotency_key]}

        case s.results[key] do
          nil ->
            {value, s} = fun.(s)

            {{:ok, value},
             %{
               s
               | results: Map.put(s.results, key, value),
                 calls: [{name, id, params, opts} | s.calls]
             }}

          value ->
            {{:ok, value}, s}
        end
      end)
    end

    defp stringify(value), do: value |> Jason.encode!() |> Jason.decode!()
  end
end
