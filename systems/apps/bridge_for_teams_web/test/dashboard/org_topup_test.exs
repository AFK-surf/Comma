defmodule BridgeForTeamsWeb.Dashboard.OrgTopupTest do
  use BridgeForTeamsWeb.DashboardCase, async: false

  import SystemsClock.Assertions, only: [settle_receive: 1]

  alias BillingCore.{Credits, TeamWorkspacePools}
  alias BillingStripe.Events
  alias BridgeForTeams.{Memberships, Observability, OrgAutoTopupWorker, OrgTopup}
  alias Ecto.Adapters.SQL

  defmodule StripeSandbox do
    import ExUnit.Assertions

    def create_customer(_params, _opts), do: {:ok, %{"id" => "cus_org_topup"}}

    def create_checkout_session(params, _opts) do
      record(:checkout, params)
      purpose = if params.mode == :setup, do: "setup", else: "topup"
      {:ok, %{"id" => "cs_#{purpose}", "url" => "https://checkout.stripe.test/#{purpose}"}}
    end

    def create_setup_intent(params, _opts) do
      record(:setup, params)
      {:ok, %{"client_secret" => "seti_org_secret_test"}}
    end

    def retrieve_payment_method("pm_org", %{}, _opts) do
      outside_transaction()

      {:ok,
       %{
         "type" => "card",
         "customer" => "cus_org_topup",
         "card" => %{"brand" => "visa", "last4" => "4242"}
       }}
    end

    def update_customer(customer, params, _opts) do
      outside_transaction()
      record(:customer_update, {customer, params})
      set(:default_card, params.invoice_settings.default_payment_method)
      {:ok, %{"id" => customer}}
    end

    def retrieve_customer(customer, %{expand: ["invoice_settings.default_payment_method"]}, _opts) do
      outside_transaction()

      card =
        case fetch(:default_card) do
          nil ->
            nil

          id ->
            %{
              "id" => id,
              "type" => "card",
              "customer" => customer,
              "card" => %{"brand" => "visa", "last4" => "4242"}
            }
        end

      {:ok, %{"invoice_settings" => %{"default_payment_method" => card}}}
    end

    def retrieve_payment_intent(pi, _params, _opts) do
      outside_transaction()
      {:ok, fetch({:intent, pi})}
    end

    def retrieve_charge(id, _params, _opts) do
      outside_transaction()
      {:ok, fetch({:charge, id})}
    end

    def retrieve_dispute(id, _params, _opts) do
      outside_transaction()
      {:ok, fetch({:dispute, id})}
    end

    def create_payment_intent(params, opts) do
      outside_transaction()
      record(:payment, {params, opts[:idempotency_key]})
      fun = fetch(:pay)
      fun.(params)
    end

    def construct_webhook_event(raw, "test-signature", "whsec_topup", _tolerance, _opts),
      do: Jason.decode(raw)

    def notify(org_id, "ledger_" <> _ = ledger_id),
      do: record(:charge_notification, {org_id, ledger_id, BillingCore.Repo.in_transaction?()})

    def notify(org_id, code), do: record(:failure, {org_id, code})

    def set(key, value), do: Agent.update(__MODULE__, &Map.put(&1, key, value))
    def fetch(key), do: Agent.get(__MODULE__, &Map.get(&1, key))
    def calls(key), do: Agent.get(__MODULE__, &Enum.reverse(Map.get(&1, key, [])))

    defp record(key, value),
      do: Agent.update(__MODULE__, &Map.update(&1, key, [value], fn old -> [value | old] end))

    defp outside_transaction(), do: refute(BillingCore.Repo.in_transaction?())
  end

  setup :register_and_log_in_user

  setup do
    # Use a named process so the fake can record calls from worker tasks.
    start_supervised!(%{
      id: :named_stripe_fake,
      start: {Agent, :start_link, [fn -> %{} end, [name: StripeSandbox]]}
    })

    for {app, key, value} <- [
          {:billing_stripe, :stripe_api, StripeSandbox},
          {:billing_stripe, :webhook_secret, "whsec_topup"},
          {:bridge_for_teams_core, :org_auto_topup_failure_hook, StripeSandbox}
        ] do
      previous = SystemsRuntime.get_env(app, key)
      SystemsRuntime.put_env(app, key, value)
      on_exit(fn -> SystemsRuntime.put_env(app, key, previous) end)
    end

    :ok
  end

  test "billing actions authorize only an owner or admin of the requested organization",
       %{conn: owner_conn, org: org} do
    admin = user_fixture()
    member = user_fixture()
    outsider = user_fixture()
    assert {:ok, _} = Memberships.put_org_member(org.id, admin.id, "admin")
    assert {:ok, _} = Memberships.put_org_member(org.id, member.id, "member")
    assert {:ok, _} = Memberships.put_org_member(org_fixture().id, outsider.id, "owner")

    for {method, action, body} <- [
          {:get, "overview", %{}},
          {:post, "topup-checkout", %{"amount_cents" => 500}},
          {:post, "setup-intent", %{}},
          {:post, "setup-checkout", %{}},
          {:patch, "auto-topup", %{"enabled" => false}}
        ] do
      path = billing_path(org, action)
      assert response(dispatch(owner_conn, @endpoint, method, path, body), 200)

      assert response(
               dispatch(log_in_user(build_conn(), admin), @endpoint, method, path, body),
               200
             )

      assert response(
               dispatch(log_in_user(build_conn(), member), @endpoint, method, path, body),
               404
             )

      assert response(
               dispatch(log_in_user(build_conn(), outsider), @endpoint, method, path, body),
               404
             )
    end
  end

  test "dynamic Checkout settles once across paid webhook variants and saves the opted-in card",
       %{conn: conn, org: org} do
    path = billing_path(org, "topup-checkout")

    assert conn |> post(path, %{"amount_cents" => 499}) |> response(422)
    assert [] == StripeSandbox.calls(:checkout)

    assert %{"data" => %{"id" => "cs_topup"}} =
             conn
             |> post(path, %{"amount_cents" => 750, "save_card" => true})
             |> json_response(200)

    assert [
             %{
               line_items: [%{price_data: %{currency: "usd", unit_amount: 750}, quantity: 1}],
               payment_intent_data: %{setup_future_usage: "off_session"},
               metadata: metadata,
               success_url: success_url,
               cancel_url: cancel_url
             }
           ] =
             StripeSandbox.calls(:checkout)

    assert %{"org_id" => org_id, "credits" => "7500000", "kind" => "org_prepaid_topup"} = metadata
    assert org_id == org.id
    assert String.ends_with?(success_url, "/orgs/#{org.slug}/settings/billing?topup=success")
    assert String.ends_with?(cancel_url, "/orgs/#{org.slug}/settings/billing?topup=cancel")

    pi = "pi_manual"
    StripeSandbox.set({:intent, pi}, paid_intent(pi, 750, "off_session"))

    session = %{
      "id" => "cs_topup",
      "mode" => "payment",
      "currency" => "usd",
      "amount_total" => 750,
      "customer" => "cus_org_topup",
      "payment_intent" => pi,
      "metadata" => metadata
    }

    assert {:ok, %{result: %{ignored: true}}} =
             deliver(
               event(
                 "evt_unpaid",
                 "checkout.session.completed",
                 Map.put(session, "payment_status", "unpaid")
               )
             )

    assert {:ok, %{idempotent: false}} =
             deliver(
               event(
                 "evt_paid",
                 "checkout.session.async_payment_succeeded",
                 Map.put(session, "payment_status", "paid")
               )
             )

    paid =
      event(
        "evt_paid_again",
        "checkout.session.completed",
        Map.put(session, "payment_status", "paid")
      )

    assert {:ok, %{result: %{idempotent: true}}} = deliver(paid)
    assert {:ok, %{idempotent: true}} = deliver(paid)
    assert [[7_500_000, nil, "active"]] = grant_rows(org, pi)

    assert {:ok,
            %{
              remaining_credits: 7_500_000,
              prepaid_credits: 7_500_000,
              expiring_credits: 0,
              payment_method: %{has_payment_method: true, brand: "visa", last4: "4242"}
            }} =
             OrgTopup.get_billing_overview(org)
  end

  test "hosted setup returns a card URL and records the card only on SetupIntent success",
       %{conn: conn, org: org} do
    assert %{
             "ok" => true,
             "data" => %{"id" => "cs_setup", "url" => "https://checkout.stripe.test/setup"}
           } =
             conn |> post(billing_path(org, "setup-checkout"), %{}) |> json_response(200)

    assert [
             %{
               mode: :setup,
               payment_method_types: ["card"],
               setup_intent_data: %{metadata: metadata},
               success_url: success_url,
               cancel_url: cancel_url
             } = params
           ] = StripeSandbox.calls(:checkout)

    refute Map.has_key?(params, :line_items)
    assert %{"kind" => "org_card_setup", "surface" => "bridge", "org_id" => org_id} = metadata
    assert org_id == org.id
    assert metadata["billing_account_id"] == org.billing_account_id
    assert String.ends_with?(success_url, "/orgs/#{org.slug}/settings/billing?card=success")
    assert String.ends_with?(cancel_url, "/orgs/#{org.slug}/settings/billing?card=cancel")

    completed =
      event("evt_setup_checkout", "checkout.session.completed", %{
        "id" => "cs_setup",
        "mode" => "setup",
        "customer" => "cus_org_topup",
        "setup_intent" => "seti_org",
        "metadata" => metadata
      })

    assert {:ok, %{result: %{ignored: true}}} = deliver(completed)
    assert StripeSandbox.calls(:customer_update) == []

    setup = put_in(setup_event(org), ["data", "object", "metadata"], metadata)
    assert {:ok, _} = deliver(setup)

    assert {:ok, %{payment_method: %{has_payment_method: true}}} =
             OrgTopup.get_billing_overview(org)
  end

  test "SetupIntent returns its client secret and the webhook sets the customer default",
       %{conn: conn, org: org, user: user} do
    response = post(conn, billing_path(org, "setup-intent"), %{})
    assert ["no-store"] == get_resp_header(response, "cache-control")

    assert %{"data" => %{"client_secret" => "seti_org_secret_test"}} =
             json_response(response, 200)

    assert [%{usage: "off_session", payment_method_types: ["card"]}] = StripeSandbox.calls(:setup)

    assert {:error, :payment_method_required} = OrgTopup.update_auto_topup(org, settings(), user)
    assert {:ok, %{idempotent: false}} = deliver(setup_event(org))
    assert {:ok, %{idempotent: true}} = deliver(setup_event(org))

    assert [{"cus_org_topup", %{invoice_settings: %{default_payment_method: "pm_org"}}}] =
             StripeSandbox.calls(:customer_update)

    put_balance(org, 2_000_000)

    assert {:ok, %{enabled: true, triggered_topup: nil}} =
             OrgTopup.update_auto_topup(org, settings(), user)

    assert [] == StripeSandbox.calls(:payment)

    assert [%{actor_user_id: actor}] =
             Observability.list_audit_logs(org.id, action: "billing_auto_topup.updated")

    assert actor == user.id
  end

  test "saving enabled settings below the threshold charges the saved card once",
       %{conn: conn, org: org, user: user} do
    assert {:ok, _} = OrgTopup.create_setup_intent(org)
    assert {:ok, _} = deliver(setup_event(org))
    put_balance(org, 0)

    StripeSandbox.set(:pay, fn params ->
      assert params.amount == 500 and params.off_session and params.confirm
      # A second save while the charge is in flight starts no other charge.
      other = Task.async(fn -> OrgTopup.update_auto_topup(org, settings(), user) end)
      assert {:ok, %{enabled: true, triggered_topup: nil}} = Task.await(other, :infinity)
      StripeSandbox.set({:intent, "pi_settings"}, paid_intent("pi_settings", 500))
      {:ok, %{"id" => "pi_settings", "status" => "succeeded"}}
    end)

    assert %{
             "data" => %{
               "enabled" => true,
               "triggered_topup" => %{"status" => "succeeded", "amount_credits" => 5_000_000}
             }
           } = conn |> patch(billing_path(org, "auto-topup"), settings()) |> json_response(200)

    assert [{_, "teams:auto-topup:settings:" <> _}] = StripeSandbox.calls(:payment)
    assert [[5_000_000, nil, "active"]] = grant_rows(org, "pi_settings")

    # The balance is now above the threshold: a later save starts no job.
    assert {:ok, %{triggered_topup: nil}} = OrgTopup.update_auto_topup(org, settings(), user)
    assert length(StripeSandbox.calls(:payment)) == 1
    assert [%{status: "succeeded"}] = OrgAutoTopupWorker.recent(org.id)
  end

  test "a removed portal default cannot charge the former card", %{org: org, user: user} do
    enable(org, user)
    StripeSandbox.set(:default_card, nil)

    assert :ok = OrgAutoTopupWorker.run(org.id, "before-portal-webhook")
    assert [] == StripeSandbox.calls(:payment)

    assert [%{status: "failed", failure_code: "payment_method_changed"}] =
             OrgAutoTopupWorker.recent(org.id)

    portal_update =
      event("evt_portal", "customer.updated", %{"id" => "cus_org_topup"})
      |> Map.update!("created", &(&1 + 1))
      |> put_in(["data", "previous_attributes"], %{
        "invoice_settings" => %{"default_payment_method" => "pm_org"}
      })

    assert {:ok, %{result: %{card_updated: true}}} = deliver(portal_update)

    assert {:ok, %{payment_method: %{has_payment_method: false}, auto_topup: %{enabled: false}}} =
             OrgTopup.get_billing_overview(org)
  end

  test "an in-flight job blocks a second trigger and a webhook cannot double-issue the grant",
       %{org: org, user: user} do
    enable(org, user)
    pi = "pi_auto"

    StripeSandbox.set(:pay, fn params ->
      assert params.off_session and params.confirm
      assert params.payment_method == "pm_org"
      assert params.amount == 500

      other = Task.async(fn -> OrgAutoTopupWorker.run(org.id, "other-charge") end)
      assert :ok = Task.await(other, :infinity)

      StripeSandbox.set({:intent, pi}, paid_intent(pi, 500))
      {:ok, %{"id" => pi, "status" => "succeeded"}}
    end)

    assert :ok = OrgAutoTopupWorker.run(org.id, "first-charge")

    assert [{%{metadata: metadata}, "teams:auto-topup:first-charge"}] =
             StripeSandbox.calls(:payment)

    intent = %{
      "id" => pi,
      "customer" => "cus_org_topup",
      "amount" => 500,
      "currency" => "usd",
      "metadata" => metadata
    }

    assert {:ok, %{result: %{idempotent: true}}} =
             deliver(event("evt_auto_success", "payment_intent.succeeded", intent))

    assert [[5_000_000, nil, "active"]] = grant_rows(org, pi)
    assert [%{status: "succeeded", amount_credits: 5_000_000}] = OrgAutoTopupWorker.recent(org.id)
  end

  test "live balance above threshold or used monthly cap skips without charging",
       %{org: org, user: user} do
    enable(org, user)
    # The charge trigger sees an old balance projection. The worker reads grants.
    issue(org, "above-threshold", 2_000_000)
    put_balance(org, 0)

    assert :ok = OrgAutoTopupWorker.run(org.id, "stale-ledger")

    assert [%{status: "skipped", failure_code: "balance_above_threshold"}] =
             OrgAutoTopupWorker.recent(org.id)

    StripeSandbox.set(:pay, fn _ ->
      StripeSandbox.set({:intent, "pi_cap"}, paid_intent("pi_cap", 500))
      {:ok, %{"id" => "pi_cap", "status" => "succeeded"}}
    end)

    # Raising the threshold above the live balance charges at once.
    assert {:ok, %{triggered_topup: %{status: "succeeded"}}} =
             OrgTopup.update_auto_topup(org, %{"threshold_credits" => 3_000_000}, user)

    assert {:ok, %{triggered_topup: %{status: "skipped", failure_code: "monthly_cap_reached"}}} =
             OrgTopup.update_auto_topup(org, %{"threshold_credits" => 8_000_000}, user)

    assert length(StripeSandbox.calls(:payment)) == 1
  end

  test "a Stripe card error pauses the worker and notifies once", %{org: org, user: user} do
    enable(org, user)

    StripeSandbox.set(:pay, fn _ ->
      {:error,
       %{source: :stripe, code: :card_error, extra: %{card_code: :authentication_required}}}
    end)

    assert :ok = OrgAutoTopupWorker.run(org.id, "requires-3ds")
    assert :ok = OrgAutoTopupWorker.run(org.id, "next-charge")
    assert [{org_id, "authentication_required"}] = StripeSandbox.calls(:failure)
    assert org_id == org.id
    assert length(StripeSandbox.calls(:payment)) == 1

    assert {:ok,
            %{
              auto_topup: %{
                enabled: false,
                paused_reason: "authentication_required",
                paused_at: %DateTime{}
              }
            }} = OrgTopup.get_billing_overview(org)

    StripeSandbox.set(:pay, fn _ ->
      StripeSandbox.set({:intent, "pi_resumed"}, paid_intent("pi_resumed", 500))
      {:ok, %{"id" => "pi_resumed", "status" => "succeeded"}}
    end)

    # Resuming below the threshold charges the card at once.
    assert {:ok, %{enabled: true, paused_reason: nil, triggered_topup: %{status: "succeeded"}}} =
             OrgTopup.update_auto_topup(org, %{"enabled" => true}, user)
  end

  test "a card-declined webhook pauses and closes an in-flight payment", %{org: org, user: user} do
    enable(org, user)
    StripeSandbox.set(:pay, fn _ -> {:ok, %{"id" => "pi_declined", "status" => "processing"}} end)
    assert :ok = OrgAutoTopupWorker.run(org.id, "will-decline")
    assert [{%{metadata: metadata}, _}] = StripeSandbox.calls(:payment)

    failure =
      event("evt_declined", "payment_intent.payment_failed", %{
        "id" => "pi_declined",
        "customer" => "cus_org_topup",
        "amount" => 500,
        "currency" => "usd",
        "metadata" => metadata,
        "last_payment_error" => %{"code" => "card_declined"}
      })

    assert {:ok, %{idempotent: false}} = deliver(failure)
    assert {:ok, %{idempotent: true}} = deliver(failure)

    assert [%{status: "failed", failure_code: "card_declined"}] =
             OrgAutoTopupWorker.recent(org.id)

    assert [{org_id, "card_declined"}] = StripeSandbox.calls(:failure)
    assert org_id == org.id
    assert [] == grant_rows(org, "pi_declined")
  end

  test "personal auto top-up uses spendable grants and recovers a charge once" do
    account = "ba_personal_auto_topup"
    customer = "cus_personal_topup"
    pi = "pi_personal_recovered"
    now = ~U[2026-12-29 12:00:00Z]
    :ok = SystemsClock.manual(epoch: now)
    on_exit(&SystemsClock.reset/0)

    assert {:ok, _} =
             BillingCommerce.bind_provider_customer(%{
               billing_account_id: account,
               surface: "comma",
               product_owner_type: "workspace",
               product_owner_id: "wsp_personal_topup",
               provider: "stripe",
               provider_customer_id: customer
             })

    assert {:ok, _} =
             BillingCommerce.sync_local_pricing_catalog(Comma.Billing.PricingV1.catalog())

    issued_at = DateTime.add(now, -7_200)

    assert {:ok, _} =
             Credits.issue_grant(%{
               billing_account_id: account,
               credits: 100,
               valid_from: issued_at,
               expires_at: DateTime.add(now, -3_600),
               now: issued_at,
               source_type: "test",
               source_id: "expired-personal-credit",
               idempotency_key: "expired-personal-credit"
             })

    assert {:ok, held_grant} =
             Credits.issue_grant(%{
               billing_account_id: account,
               credits: 100,
               valid_from: now,
               expires_at: DateTime.add(now, 3_600),
               now: now,
               source_type: "test",
               source_id: "reserved-personal-credit",
               idempotency_key: "reserved-personal-credit"
             })

    assert %{num_rows: 1} =
             SQL.query!(
               BillingCore.Repo,
               "UPDATE credit_grants SET held_credits = 100 WHERE id = $1",
               [held_grant.id]
             )

    assert %{num_rows: 1} =
             SQL.query!(
               BillingCore.Repo,
               "UPDATE credit_balances SET balance_credits = 100 WHERE billing_account_id = $1",
               [account]
             )

    test = SystemsRuntime.Proc.self()

    StripeSandbox.set(:pay, fn _ ->
      SystemsRuntime.Proc.send(test, {:topup_started, SystemsRuntime.Proc.self()})
      {:error, :timeout}
    end)

    StripeSandbox.set(:default_card, "pm_org")

    assert OrgAutoTopupWorker.personal_settings(account) == %{enabled: false}

    assert {:ok, %{enabled: true, payment_method_id: "pm_org"}} =
             OrgAutoTopupWorker.update_personal_settings(account, %{
               enabled: true,
               threshold_credits: 1,
               pack_version: "2027-01-10",
               monthly_cap_credits: 10_000_000
             })

    settle_receive({:topup_started, task})
    ref = SystemsRuntime.Proc.monitor(task)
    settle_receive({:DOWN, ^ref, :process, ^task, _reason})

    assert :ok = OrgAutoTopupWorker.run_personal(account, "ledger_2")
    assert [original] = StripeSandbox.calls(:payment)

    stale = DateTime.add(now, -360)

    assert %{num_rows: 1} =
             SQL.query!(
               BillingCore.Repo,
               """
               UPDATE org_auto_topup_jobs SET updated_at = $2, stripe_request_started_at = $2
               WHERE org_id IS NULL AND pool_billing_account_id = $1 AND status = 'processing'
               """,
               [account, stale]
             )

    StripeSandbox.set({:intent, pi}, Map.put(paid_intent(pi, 1_000), "customer", customer))
    StripeSandbox.set(:pay, fn _ -> {:ok, %{"id" => pi, "status" => "succeeded"}} end)

    assert :ok = OrgAutoTopupWorker.recover_one()
    assert :ok = OrgAutoTopupWorker.run_personal(account, "ledger_2")
    assert [^original, ^original] = StripeSandbox.calls(:payment)

    assert %{rows: [[10_000_000, nil, nil, policy]]} =
             SQL.query!(
               BillingCore.Repo,
               """
               SELECT g.remaining_credits, p.period_end, g.expires_at, g.policy_snapshot
               FROM billing_one_time_purchases p JOIN credit_grants g ON g.id = p.credit_grant_id
               WHERE p.billing_account_id = $1 AND p.provider_payment_intent_id = $2
               """,
               [account, pi]
             )

    assert Decimal.equal?(
             BillingCore.Entitlements.Policy.credit_multiplier(policy, "llm", "other"),
             1
           )

    assert {:ok, %{enabled: false}} =
             OrgAutoTopupWorker.update_personal_settings(account, %{enabled: false})
  end

  test "an unknown Stripe outcome retries the same request within the provider key window",
       %{org: org, user: user} do
    enable(org, user)
    StripeSandbox.set(:pay, fn _ -> {:error, :timeout} end)
    assert {:error, :stripe_outcome_unknown} = OrgAutoTopupWorker.run(org.id, "timeout-charge")

    assert [%{status: "processing", failure_code: "stripe_outcome_unknown"}] =
             OrgAutoTopupWorker.recent(org.id)

    assert :ok = OrgAutoTopupWorker.run(org.id, "unrelated-charge")
    assert [original] = StripeSandbox.calls(:payment)

    past = DateTime.add(SystemsClock.utc_now(), -360, :second)

    SQL.query!(
      BillingCore.Repo,
      "UPDATE org_auto_topup_jobs SET updated_at = $2, stripe_request_started_at = $2 WHERE org_id = $1",
      [org.id, past]
    )

    StripeSandbox.set(:pay, fn _ ->
      StripeSandbox.set({:intent, "pi_recovered"}, paid_intent("pi_recovered", 500))
      {:ok, %{"id" => "pi_recovered", "status" => "succeeded"}}
    end)

    assert :ok = OrgAutoTopupWorker.recover_one()
    assert [^original, ^original] = StripeSandbox.calls(:payment)
    assert [[5_000_000, nil, "active"]] = grant_rows(org, "pi_recovered")
  end

  test "self-serve price synchronization stops recovering unsent and unknown top-up jobs",
       %{org: org, user: user} do
    SQL.query!(
      BillingCore.Repo,
      "UPDATE billing_accounts SET teams_self_serve = true, teams_subscription_required = false WHERE id = $1",
      [org.billing_account_id]
    )

    enable(org, user)
    StripeSandbox.set(:pay, fn _ -> {:error, :timeout} end)
    assert {:error, :stripe_outcome_unknown} = OrgAutoTopupWorker.run(org.id, "unknown")
    assert [_] = StripeSandbox.calls(:payment)

    {package, version, lookup} = BillingCore.TeamsAccess.self_serve_seat_product()

    assert {:ok, _} =
             BillingCommerce.sync_local_pricing_catalog(
               BridgeForTeams.TeamWorkspaceSeats.catalog()
             )

    assert {:ok, _} =
             BillingCommerce.put_provider_price(%{
               package_code: package,
               package_version: version,
               provider_lookup_key: lookup,
               provider: "stripe",
               provider_price_id: "price_self_serve",
               currency: "usd",
               amount_minor: 8_000
             })

    past = DateTime.add(SystemsClock.utc_now(), -360, :second)

    SQL.query!(
      BillingCore.Repo,
      "UPDATE org_auto_topup_jobs SET updated_at = $2 WHERE org_id = $1",
      [org.id, past]
    )

    assert :ok = OrgAutoTopupWorker.recover_one()

    assert [%{status: "processing", failure_code: "stripe_outcome_unknown"}] =
             OrgAutoTopupWorker.recent(org.id)

    SQL.query!(
      BillingCore.Repo,
      "UPDATE org_auto_topup_jobs SET stripe_request_started_at = NULL, failure_code = NULL, updated_at = $2 WHERE org_id = $1",
      [org.id, past]
    )

    assert :ok = OrgAutoTopupWorker.recover_one()

    assert [%{status: "skipped", failure_code: "teams_self_serve_account"}] =
             OrgAutoTopupWorker.recent(org.id)

    assert :ok = OrgAutoTopupWorker.run(org.id, "next-charge")
    assert [_] = StripeSandbox.calls(:payment)
  end

  test "a real CFT pool debit dispatches once after the transaction commits" do
    {:ok, org} =
      BridgeForTeams.Orgs.create_org(
        %{name: "Self-serve test", slug: "self-serve-test"},
        billing_tier: :self_serve
      )

    issue(org, "charge-callback-grant", 1_000_000)
    previous = SystemsRuntime.get_env(:billing_core, :org_auto_topup_callback)
    SystemsRuntime.put_env(:billing_core, :org_auto_topup_callback, StripeSandbox)
    on_exit(fn -> SystemsRuntime.put_env(:billing_core, :org_auto_topup_callback, previous) end)
    now = SystemsClock.utc_now()

    SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO meter_pricing_catalog (
        id, resource_kind, provider, sku, component, meter_unit,
        usd_micros_per_unit, version, effective_at, inserted_at
      ) VALUES ('org-topup-test-price', 'llm', 'test', 'org-topup', 'input', 'token', 1, 1, $1, $1)
      """,
      [now]
    )

    event = %{
      billing_account_id: org.billing_account_id,
      surface: "bridge",
      product_owner_type: "organization",
      product_owner_id: org.id,
      source_key: "debit",
      resource_kind: "llm",
      provider: "test",
      sku: "org-topup",
      metered_at: now,
      meter_components: [%{component: :input, meter_unit: :token, quantity: 20}],
      typed_sink: false
    }

    assert {:ok, %{id: id, pool_debit: 20, idempotent: false}} =
             BillingCore.RepoCharges.charge_meter_event(event)

    assert {:ok, %{id: ^id, idempotent: true}} = BillingCore.RepoCharges.charge_meter_event(event)
    assert [{org_id, ^id, false}] = StripeSandbox.calls(:charge_notification)
    assert org_id == org.id
  end

  test "a refund delivered before Checkout cannot leave spendable prepaid credits", %{org: org} do
    assert {:ok, _} =
             OrgTopup.create_topup_checkout(
               org,
               %{"amount_cents" => 500},
               "https://test.example.com"
             )

    assert [%{metadata: metadata}] = StripeSandbox.calls(:checkout)

    pi = "pi_refund_first"

    charge = %{
      "id" => "ch_refund_first",
      "payment_intent" => pi,
      "customer" => "cus_org_topup",
      "metadata" => metadata,
      "amount" => 500,
      "amount_refunded" => 500
    }

    StripeSandbox.set({:charge, charge["id"]}, charge)
    refund = event("evt_refund_first", "charge.refunded", charge)
    assert {:error, :stripe_payment_not_recorded} = deliver(refund)

    payment = paid_intent(pi, 500)

    payment =
      update_in(
        payment,
        ["latest_charge"],
        &Map.merge(&1, %{"refunded" => true, "amount_refunded" => 500})
      )

    StripeSandbox.set({:intent, pi}, payment)

    session = %{
      "id" => "cs_topup",
      "mode" => "payment",
      "payment_status" => "paid",
      "currency" => "usd",
      "amount_total" => 500,
      "customer" => "cus_org_topup",
      "payment_intent" => pi,
      "metadata" => metadata
    }

    assert {:ok, _} =
             deliver(event("evt_topup_after_refund", "checkout.session.completed", session))

    assert [[0, nil, "revoked"]] = grant_rows(org, pi)
    assert {:ok, _} = deliver(refund)
    assert {:ok, %{remaining_credits: 0}} = OrgTopup.get_billing_overview(org)
  end

  test "refund and dispute events affect only the unspent credits of their payment",
       %{org: org} do
    {:ok, _} = OrgTopup.create_setup_intent(org)
    refund_pi = "pi_refund"
    dispute_pi = "pi_dispute"
    refund = issue(org, refund_pi, 5_000_000)
    issue(org, dispute_pi, 5_000_000)
    refund_id = refund.id
    pool = TeamWorkspacePools.pool_billing_account_id(org.id)

    assert {:ok, _} =
             Credits.reduce_grant(%{
               repo: BillingCore.Repo,
               billing_account_id: pool,
               credit_grant_id: refund_id,
               credits: 1_000_000,
               idempotency_key: "spent"
             })

    StripeSandbox.set({:charge, "ch_refund"}, %{"amount" => 500, "amount_refunded" => 500})
    charge = %{"id" => "ch_refund", "payment_intent" => refund_pi, "customer" => "cus_org_topup"}

    assert {:ok, %{grants: [%{applied_credits: 4_000_000}]}} =
             Events.process(event("evt_refund", "charge.refunded", charge))

    assert [[0, nil, "revoked"]] = grant_rows(org, refund_pi)
    assert [[5_000_000, nil, "active"]] = grant_rows(org, dispute_pi)

    dispute = %{"id" => "dp_topup", "payment_intent" => dispute_pi, "customer" => "cus_org_topup"}
    StripeSandbox.set({:dispute, "dp_topup"}, %{"id" => "dp_topup", "status" => "needs_response"})
    assert {:ok, _} = Events.process(event("evt_dispute", "charge.dispute.created", dispute))
    assert [[5_000_000, nil, "suspended"]] = grant_rows(org, dispute_pi)

    StripeSandbox.set({:dispute, "dp_topup"}, %{"id" => "dp_topup", "status" => "won"})
    assert {:ok, _} = Events.process(event("evt_dispute_close", "charge.dispute.closed", dispute))
    assert [[5_000_000, nil, "active"]] = grant_rows(org, dispute_pi)
  end

  defp enable(org, user) do
    assert {:ok, _} = OrgTopup.create_setup_intent(org)
    assert {:ok, _} = deliver(setup_event(org))
    # Start above the threshold so saving does not charge; each test drops the balance.
    put_balance(org, 2_000_000)

    assert {:ok, %{enabled: true, triggered_topup: nil}} =
             OrgTopup.update_auto_topup(org, settings(), user)

    put_balance(org, 0)
  end

  defp settings,
    do: %{
      "enabled" => true,
      "threshold_credits" => 1_000_000,
      "amount_credits" => 5_000_000,
      "monthly_cap_credits" => 5_000_000
    }

  defp put_balance(org, amount) do
    SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO credit_balances (billing_account_id, balance_credits, updated_at) VALUES ($1, $2, now())
      ON CONFLICT (billing_account_id) DO UPDATE SET balance_credits = EXCLUDED.balance_credits
      """,
      [TeamWorkspacePools.pool_billing_account_id(org.id), amount]
    )
  end

  defp issue(org, pi, credits) do
    assert {:ok, grant} =
             BillingCommerce.TeamWorkspacePool.issue_prepaid_topup_grant(%{
               org_id: org.id,
               credits: credits,
               idempotency_key: pi,
               metadata: %{"stripe_payment_intent_id" => pi, "topup_kind" => "manual"}
             })

    grant
  end

  defp grant_rows(org, pi) do
    SQL.query!(
      BillingCore.Repo,
      """
      SELECT remaining_credits, expires_at, status FROM credit_grants
      WHERE billing_account_id = $1 AND metadata->>'stripe_payment_intent_id' = $2
      """,
      [TeamWorkspacePools.pool_billing_account_id(org.id), pi]
    ).rows
  end

  defp setup_event(org) do
    event("evt_setup", "setup_intent.succeeded", %{
      "id" => "seti_org",
      "status" => "succeeded",
      "usage" => "off_session",
      "customer" => "cus_org_topup",
      "payment_method" => "pm_org",
      "metadata" => OrgTopup.metadata(org, "org_card_setup")
    })
  end

  defp paid_intent(pi, cents, usage \\ nil) do
    %{
      "id" => pi,
      "status" => "succeeded",
      "amount_received" => cents,
      "currency" => "usd",
      "customer" => "cus_org_topup",
      "payment_method" => "pm_org",
      "setup_future_usage" => usage,
      "latest_charge" => %{"paid" => true, "created" => DateTime.to_unix(SystemsClock.utc_now())}
    }
  end

  defp event(id, type, object),
    do: %{
      "id" => id,
      "type" => type,
      "created" => DateTime.to_unix(SystemsClock.utc_now()),
      "data" => %{"object" => object}
    }

  defp deliver(event), do: BillingStripe.handle_webhook(Jason.encode!(event), "test-signature")
  defp billing_path(org, endpoint), do: "/dashboard/api/v1/orgs/#{org.slug}/billing/#{endpoint}"
end
