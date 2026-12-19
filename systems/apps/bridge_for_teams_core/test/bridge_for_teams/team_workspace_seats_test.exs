defmodule BridgeForTeams.TeamWorkspaceSeatsTest do
  use BridgeForTeams.DataCase, async: false

  import ExUnit.CaptureLog

  alias BillingCommerce.PaymentRights
  alias BillingCore.{TeamsAccess, TeamWorkspacePools}

  alias BridgeForTeams.{
    Accounts,
    Memberships,
    Orgs,
    OrgTopup,
    PaidSignup,
    TeamWorkspaceBindings,
    TeamWorkspaceBridge,
    TeamWorkspaceSeats
  }

  alias BridgeForTeams.Schema.{Organization, OrgMemberCommaBinding, OrgMembership}

  defmodule StripeStub do
    import ExUnit.Assertions

    def start_link(_), do: Agent.start_link(fn -> %{} end, name: __MODULE__)
    def child_spec(opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}

    def store(key, value), do: Agent.update(__MODULE__, &Map.put(&1, key, value))
    def fetch(key), do: Agent.get(__MODULE__, &Map.get(&1, key))
    def updates, do: Enum.reverse(fetch(:updates) || [])

    def create_customer(_params, _opts), do: {:ok, %{"id" => "cus_team_seats"}}

    def create_checkout_session(params, _opts) do
      refute BillingCore.Repo.in_transaction?()
      refute BridgeForTeams.Repo.in_transaction?()
      store(:checkout, params)
      {:ok, %{"id" => "cs_team_seats", "url" => "https://checkout.stripe.test/team-seats"}}
    end

    def retrieve_subscription("sub_team_seats", _params, _opts) do
      if fetch(:read_timeout), do: {:error, :timeout}, else: {:ok, fetch(:subscription)}
    end

    def retrieve_invoice(id, _params, _opts), do: {:ok, fetch({:invoice, id})}
    def retrieve_payment_intent(id, _params, _opts), do: {:ok, fetch({:intent, id})}

    def list_invoices(%{subscription: "sub_team_seats", customer: "cus_team_seats"}, _opts) do
      refute BillingCore.Repo.in_transaction?()

      invoices =
        Agent.get(__MODULE__, fn state ->
          for {{:invoice, _id}, invoice} <- state, do: invoice
        end)

      {:ok, %{"data" => invoices, "has_more" => fetch(:invoice_list_truncated) == true}}
    end

    def preview_invoice(%{subscription_details: change}, _opts) do
      refute BillingCore.Repo.in_transaction?()
      [%{quantity: target}] = change.items
      current = fetch(:subscription)
      [item] = current["items"]["data"]
      base = item["quantity"]
      start = change.proration_date
      end_at = item["current_period_end"]
      duration = end_at - item["current_period_start"]
      cents = fn seats -> div(seats * 8_000 * (end_at - start), duration) end

      lines = [
        line(target, cents.(target), start, end_at, true),
        line(base, -cents.(base), start, end_at, true)
      ]

      store(:proration_lines, lines)

      amount_due =
        case fetch(:amount_due_override) do
          nil -> max(Enum.sum_by(lines, & &1["amount"]), 0)
          amount -> amount
        end

      {:ok, %{"amount_due" => amount_due, "lines" => %{"data" => lines, "has_more" => false}}}
    end

    def update_subscription("sub_team_seats", params, opts) do
      refute BillingCore.Repo.in_transaction?()
      refute BridgeForTeams.Repo.in_transaction?()
      [%{id: "si_team_seats", quantity: target}] = params.items

      if params.proration_behavior == "always_invoice" and fetch(:interrupt_before_billing) do
        throw(:interrupted_before_stripe_request)
      end

      store(:updates, [
        {target, params.proration_behavior, opts[:idempotency_key]} | Enum.reverse(updates())
      ])

      sub = fetch(:subscription)

      cond do
        params.proration_behavior == "none" and fetch(:timeout_before_quantity) == target ->
          store(:timeout_before_quantity, nil)
          {:error, :timeout}

        params.proration_behavior != "always_invoice" ->
          updated = set_quantity(sub, target)
          store(:subscription, updated)

          if fetch(:timeout_after_quantity) == target do
            store(:timeout_after_quantity, nil)
            {:error, :timeout}
          else
            {:ok, updated}
          end

        fetch(:reject_payment) ->
          {:error, %{source: :stripe, code: :invalid_request_error}}

        true ->
          generation = (fetch(:invoice_generation) || 0) + 1
          id = "in_increase_#{generation}"
          store(:invoice_generation, generation)

          store({:invoice, id}, %{
            "id" => id,
            "subscription" => sub["id"],
            "customer" => sub["customer"],
            "status" => "open",
            "currency" => "usd",
            "billing_reason" => "subscription_update",
            "lines" => %{"data" => fetch(:proration_lines), "has_more" => false}
          })

          updated =
            if fetch(:hold_payment) do
              Map.put(sub, "pending_update", %{"expires_at" => 1})
            else
              set_quantity(sub, target)
            end
            |> Map.put("latest_invoice", id)

          store(:subscription, updated)

          if fetch(:timeout_after_billing), do: {:error, :timeout}, else: {:ok, updated}
      end
    end

    def set_quantity(sub, quantity) do
      put_in(sub, ["items", "data", Access.at(0), "quantity"], quantity)
    end

    def line(quantity, amount, starts, ends, proration) do
      %{
        "quantity" => quantity,
        "amount" => amount,
        "price" => "price_team_seats",
        "subscription_item" => "si_team_seats",
        "proration" => proration,
        "period" => %{"start" => starts, "end" => ends}
      }
    end
  end

  setup do
    start_supervised!({StripeStub, []})
    previous = SystemsRuntime.get_env(:billing_stripe, :stripe_api)
    previous_key = SystemsRuntime.get_env(:billing_stripe, :secret_key)
    SystemsRuntime.put_env(:billing_stripe, :stripe_api, StripeStub)
    SystemsRuntime.put_env(:billing_stripe, :secret_key, "sk_test_team_seats")

    on_exit(fn ->
      SystemsRuntime.put_env(:billing_stripe, :stripe_api, previous)
      SystemsRuntime.put_env(:billing_stripe, :secret_key, previous_key)
    end)

    suffix = SystemsRuntime.Proc.unique_integer([:positive])

    {:ok, org} =
      Orgs.create_org(%{name: "Example Team", slug: "example-team-#{suffix}"},
        billing_tier: :self_serve
      )

    owner = user!("owner-#{suffix}")
    assert {:ok, _} = Memberships.put_org_member(org.id, owner.id, "owner")

    %{org: org, owner: owner}
  end

  test "mapping enables the gate and disables top-up together", %{org: org, owner: owner} do
    user = user!("pre-sale")
    assert {:ok, :unlimited} = TeamsAccess.self_serve_seat_limit(org.billing_account_id)
    assert {:ok, %{topup_available: true}} = OrgTopup.get_billing_overview(org)
    assert {:ok, _} = Memberships.put_org_member(org.id, user.id, "member")

    sync_mapping()
    assert {:ok, 0} = TeamsAccess.self_serve_seat_limit(org.billing_account_id)

    assert {:error, {:team_seat_limit_reached, %{seat_limit: 0, occupied_seats: 2}}} =
             Memberships.put_org_member(org.id, user!("no-more").id, "member")

    assert {:error, :teams_self_serve_account} =
             OrgTopup.create_topup_checkout(
               org,
               %{"amount_cents" => 500},
               "https://bridge.example"
             )

    assert {:error, :teams_self_serve_account} =
             OrgTopup.update_auto_topup(org, %{"enabled" => true}, owner)

    assert {:ok, %{topup_available: false}} = OrgTopup.get_billing_overview(org)
    assert {:ok, :self_serve} = TeamsAccess.check(org.billing_account_id)
    assert Memberships.count_org_members(org.id) == 2
  end

  test "ten concurrent organization writes compete for the last seat on separate connections" do
    sync_mapping()
    sandbox = Ecto.Adapters.SQL.Sandbox
    suffix = SystemsRuntime.Proc.unique_integer([:positive])

    sandbox.unboxed_run(Repo, fn ->
      org_id = SystemsRuntime.Proc.uuid()
      account_id = TeamWorkspacePools.org_billing_account_id(org_id)

      # Only the membership writes need committed rows on separate connections.
      org =
        %Organization{}
        |> Organization.changeset(%{
          name: "Concurrent invites",
          slug: "seat-race-#{suffix}",
          billing_account_id: account_id,
          salix_tenant_id: "seat-race-#{suffix}"
        })
        |> Ecto.Changeset.put_change(:id, org_id)
        |> Repo.insert!()

      assert :ok =
               BillingCore.Accounts.ensure_teams_self_serve_account(%{
                 billing_account_id: account_id,
                 surface: "bridge",
                 product_owner_type: "organization",
                 product_owner_id: org.id
               })

      users = Enum.map(0..11, &user!("seat-race-#{suffix}-#{&1}"))
      [owner | guests] = users

      on_exit(fn ->
        sandbox.unboxed_run(Repo, fn ->
          Repo.delete!(org)
          for user <- users, do: Repo.delete!(user)
        end)
      end)

      # Self-serve organizations create the owner before the member admission gate.
      %OrgMembership{}
      |> OrgMembership.changeset(%{
        org_id: org.id,
        user_id: owner.id,
        role: "owner"
      })
      |> Repo.insert!()

      start_subscription(org, owner, 1)
      [blocked | guests] = guests

      assert {:error, {:team_seat_limit_reached, %{seat_limit: 1, occupied_seats: 1}}} =
               Memberships.put_org_member(org.id, blocked.id, "member")

      assert {:ok, _} = change(org, owner, 2)
      settle_increase()

      tasks =
        Enum.map(guests, fn user ->
          SystemsRuntime.Task.async(fn ->
            sandbox.unboxed_run(Repo, fn ->
              Memberships.put_org_member(org.id, user.id, "member")
            end)
          end)
        end)

      results = SystemsRuntime.Task.await_many(tasks, :infinity)

      assert [{:ok, membership}] = Enum.filter(results, &match?({:ok, _}, &1))
      assert Enum.count(results, &match?({:error, {:team_seat_limit_reached, _}}, &1)) == 9

      assert :ok = Memberships.remove_org_member(org.id, membership.user_id)
      assert {:ok, _} = Memberships.put_org_member(org.id, blocked.id, "member")
    end)
  end

  test "SSO provisioning uses the same directory limit and rolls back user creation", %{
    org: org,
    owner: owner
  } do
    conn = %BridgeForTeams.Schema.OrgSsoConnection{
      org_id: org.id,
      issuer: "https://idp.example.com",
      default_role: "member"
    }

    claims = %{
      "sub" => "sso-member-sub",
      "email" => "sso-member@example.com",
      "email_verified" => true
    }

    sync_mapping()
    start_subscription(org, owner, 1)

    assert {:error, {:team_seat_limit_reached, _}} =
             BridgeForTeams.Auth.provision_from_claims(conn, claims)

    assert {:error, :not_found} = Accounts.get_user_by_email(claims["email"])

    assert {:ok, _} = change(org, owner, 2)
    settle_increase()

    assert {:ok, %BridgeForTeams.Schema.User{id: user_id}} =
             BridgeForTeams.Auth.provision_from_claims(conn, claims)

    assert {:ok, "member"} = Memberships.org_role(org.id, user_id)
  end

  test "checkout and reductions enforce the directory floor, including pending invitations", %{
    org: org,
    owner: owner
  } do
    invitee = user!("legacy-invite")
    assert {:ok, _} = Memberships.put_org_member(org.id, invitee.id, "member")
    sync_mapping()

    assert {:error, {:team_seat_limit_reached, %{seat_limit: 1, occupied_seats: 2}}} =
             TeamWorkspaceSeats.dashboard_checkout(
               org,
               owner,
               %{"quantity" => 1},
               "https://bridge.example"
             )

    refute StripeStub.fetch(:checkout)
    start_subscription(org, owner, 2)

    assert {:error, {:team_seat_limit_reached, %{seat_limit: 1, occupied_seats: 2}}} =
             change(org, owner, 1)

    assert StripeStub.updates() == []
  end

  test "at zero seats only the owner can activate, and an over-limit org keeps its pending bindings",
       %{org: org, owner: owner} do
    other = user!("pending")
    assert {:ok, _} = Memberships.put_org_member(org.id, other.id, "member")

    {:ok, binding, _} =
      TeamWorkspaceBindings.bind_member(org, other.id, other.email, comma_user_id: "usr_pending")

    sync_mapping()

    assert {:error, {:team_seat_limit_reached, _}} =
             TeamWorkspaceBindings.resend_binding_invite(org, other.id)

    assert {:error, {:team_seat_limit_reached, _}} =
             TeamWorkspaceBindings.bind_member(org, other.id, "new-address@example.com")

    assert {:error, {:team_seat_limit_reached, _}} =
             TeamWorkspaceBridge.accept_member_binding(%{
               binding_id: binding.id,
               binding_version: binding.binding_version,
               comma_user_id: "usr_pending"
             })

    assert Repo.get!(OrgMemberCommaBinding, binding.id).status == "pending_acceptance"
    assert :ok = Memberships.remove_org_member(org.id, other.id)
    assert :ok = TeamWorkspaceSeats.check_capacity(org, :activate)
    assert Memberships.count_org_members(org.id) == 1
    assert owner.id != other.id
  end

  test "one to three buys only the remaining two seat shares and refunds remove the base",
       %{org: org, owner: owner} do
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)
    sync_mapping()
    start_subscription(org, owner, 1)
    assert {:ok, 1} = TeamsAccess.self_serve_seat_limit(org.billing_account_id)
    assert pool_credits(org) == 80_000_000

    assert {:ok, %{pending: true}} =
             change(org, owner, 3)

    assert {:error, :team_seat_change_pending} =
             change(org, owner, 2)

    assert {:ok, 1} = TeamsAccess.self_serve_seat_limit(org.billing_account_id)

    settle_increase()
    assert {:ok, 3} = TeamsAccess.self_serve_seat_limit(org.billing_account_id)
    assert pool_credits(org) == 160_000_000

    assert {:ok, _} =
             PaymentRights.apply("pi_base", "evt_base_dispute", fn ->
               {:ok, %{type: :dispute, id: "dp_base", status: "needs_response"}}
             end)

    assert {:ok, 2} = TeamsAccess.self_serve_seat_limit(org.billing_account_id)
    assert pool_credits(org) == 80_000_000
    assert {:error, :team_seat_dispute_pending} = change(org, owner, 3)

    assert {:ok, _} =
             PaymentRights.apply("pi_base", "evt_base_won", fn ->
               {:ok, %{type: :dispute, id: "dp_base", status: "won"}}
             end)

    assert {:ok, 3} = TeamsAccess.self_serve_seat_limit(org.billing_account_id)
    assert pool_credits(org) == 160_000_000

    assert {:ok, _} =
             PaymentRights.apply("pi_base", "evt_base_refund", fn ->
               {:ok, %{type: :refund, full: true, amount: 8_000}}
             end)

    settle_increase()
    assert {:ok, 2} = TeamsAccess.self_serve_seat_limit(org.billing_account_id)
    assert pool_credits(org) == 80_000_000
    assert {:ok, %{licensed_seats: 2}} = TeamsAccess.coverage(org.billing_account_id)
    assert {:ok, summary} = TeamsAccess.batch_admin_summary([org.billing_account_id])
    assert summary[org.billing_account_id].licensed_seats == 2

    assert {:ok, %{pending: true}} = change(org, owner, 3)
    assert Enum.sum_by(StripeStub.fetch(:proration_lines), & &1["amount"]) == 4_000
    settle_increase()
    assert {:ok, 3} = TeamsAccess.self_serve_seat_limit(org.billing_account_id)
    assert pool_credits(org) == 120_000_000
  end

  test "a target below renewal still buys the missing seat after a base refund",
       %{org: org, owner: owner} do
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)
    sync_mapping()
    start_subscription(org, owner, 2)
    assert {:ok, %{pending: true}} = change(org, owner, 4)
    settle_increase()

    for name <- ~w(first second third) do
      assert {:ok, _} = Memberships.put_org_member(org.id, user!(name).id, "member")
    end

    assert {:ok, _} =
             PaymentRights.apply("pi_base", "evt_refund_two_seats", fn ->
               {:ok, %{type: :refund, full: true, amount: 16_000}}
             end)

    assert {:ok, 2} = TeamsAccess.self_serve_seat_limit(org.billing_account_id)

    assert {:error, {:team_seat_limit_reached, %{seat_limit: 3, occupied_seats: 4}}} =
             change(org, owner, 3)

    assert {:ok, third} = Accounts.get_user_by_email("third@example.com")
    assert :ok = Memberships.remove_org_member(org.id, third.id)
    assert {:ok, %{pending: true}} = change(org, owner, 3)
    assert {:ok, 2} = TeamsAccess.self_serve_seat_limit(org.billing_account_id)
    assert Enum.sum_by(StripeStub.fetch(:proration_lines), & &1["amount"]) == 4_000

    assert [{4, "always_invoice", _}, {2, "none", _}, {3, "always_invoice", _}] =
             StripeStub.updates()

    settle_increase()
    assert {:ok, 3} = TeamsAccess.self_serve_seat_limit(org.billing_account_id)

    assert get_in(StripeStub.fetch(:subscription), ["items", "data", Access.at(0), "quantity"]) ==
             3

    renew_subscription(3)

    assert {:ok, %{limit: 3, purchased: 3}} =
             TeamsAccess.self_serve_seat_state(org.billing_account_id)
  end

  test "three to one then two updates renewal only, and cancellation preserves the paid window",
       %{org: org, owner: owner} do
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)
    sync_mapping()
    start_subscription(org, owner, 3)

    assert {:ok, %{pending: false}} =
             change(org, owner, 1)

    assert {:ok, 1} = TeamsAccess.self_serve_seat_limit(org.billing_account_id)

    assert {:ok, %{pending: false}} =
             change(org, owner, 2)

    assert {:ok, 2} = TeamsAccess.self_serve_seat_limit(org.billing_account_id)
    assert [{1, "none", _}, {2, "none", _}] = StripeStub.updates()
    assert pool_credits(org) == 240_000_000

    sub = StripeStub.fetch(:subscription) |> Map.put("status", "canceled")
    StripeStub.store(:subscription, sub)
    assert {:ok, _} = PaidSignup.process(event("customer.subscription.deleted", sub))
    SystemsClock.advance(:timer.hours(24 * 16))
    assert {:ok, 0} = TeamsAccess.self_serve_seat_limit(org.billing_account_id)
    assert Memberships.count_org_members(org.id) == 1
  end

  test "an increase above the paid quantity charges from the paid base after a decrease",
       %{org: org, owner: owner} do
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)
    sync_mapping()
    start_subscription(org, owner, 3)
    assert {:ok, _} = change(org, owner, 1)
    assert {:ok, 1} = TeamsAccess.self_serve_seat_limit(org.billing_account_id)

    assert {:ok, %{pending: true}} =
             change(org, owner, 4)

    assert [{1, "none", _}, {3, "none", _}, {4, "always_invoice", _}] = StripeStub.updates()
    assert Enum.sum_by(StripeStub.fetch(:proration_lines), & &1["amount"]) == 4_000
    assert {:ok, 1} = TeamsAccess.self_serve_seat_limit(org.billing_account_id)
    settle_increase()
    assert {:ok, 4} = TeamsAccess.self_serve_seat_limit(org.billing_account_id)
    assert pool_credits(org) == 280_000_000
  end

  test "rejected payment restores the preceding renewal quantity and the key replays failure",
       %{org: org, owner: owner} do
    sync_mapping()
    start_subscription(org, owner, 3)
    assert {:ok, _} = change(org, owner, 1)
    StripeStub.store(:reject_payment, true)

    assert {:error, :team_seat_change_rejected} = change(org, owner, 4, "reject-payment")

    assert [{1, "none", _}, {3, "none", _}, {4, "always_invoice", _}, {1, "none", _}] =
             StripeStub.updates()

    assert {:error, :team_seat_change_rejected} = change(org, owner, 4, "reject-payment")
    assert length(StripeStub.updates()) == 4

    assert {:ok, %{limit: 1, pending_operation_key: nil}} =
             TeamsAccess.self_serve_seat_state(org.billing_account_id)
  end

  test "a timeout after the temporary write restores renewal without sending a charge",
       %{org: org, owner: owner} do
    sync_mapping()
    start_subscription(org, owner, 3)
    assert {:ok, _} = change(org, owner, 1)
    StripeStub.store(:timeout_after_quantity, 3)

    assert {:error, {:team_seat_change_unknown, %{operation_key: "baseline-timeout"}}} =
             change(org, owner, 4, "baseline-timeout")

    assert {:ok, %{limit: 1, pending_operation_key: "baseline-timeout"}} =
             TeamsAccess.self_serve_seat_state(org.billing_account_id)

    assert {:error, :team_seat_change_rejected} = change(org, owner, 4, "baseline-timeout")
    assert {:error, :team_seat_change_rejected} = change(org, owner, 4, "baseline-timeout")
    assert [{1, "none", _}, {3, "none", _}, {1, "none", _}] = StripeStub.updates()

    assert {:ok, %{limit: 1, pending_operation_key: nil}} =
             TeamsAccess.self_serve_seat_state(org.billing_account_id)
  end

  test "the same billing cycle can restore a rejected change more than 23 hours later",
       %{org: org, owner: owner} do
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)
    sync_mapping()
    start_subscription(org, owner, 3)
    assert {:ok, _} = change(org, owner, 1)
    StripeStub.store(:reject_payment, true)
    StripeStub.store(:timeout_before_quantity, 1)

    assert {:error, {:team_seat_change_unknown, %{operation_key: "restore-timeout"}}} =
             change(org, owner, 4, "restore-timeout")

    SystemsClock.advance(:timer.hours(24))
    assert {:error, :team_seat_change_rejected} = change(org, owner, 4, "restore-timeout")

    assert [
             {1, "none", _},
             {3, "none", _},
             {4, "always_invoice", _},
             {1, "none", rollback},
             {1, "none", rollback}
           ] = StripeStub.updates()

    assert {:ok, %{limit: 1, pending_operation_key: nil}} =
             TeamsAccess.self_serve_seat_state(org.billing_account_id)
  end

  test "a subscription update recovers an abandoned baseline before renewal",
       %{org: org, owner: owner} do
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)
    sync_mapping()
    start_subscription(org, owner, 3)
    assert {:ok, _} = change(org, owner, 1)
    StripeStub.store(:timeout_after_quantity, 3)

    assert {:error, {:team_seat_change_unknown, _}} =
             change(org, owner, 4, "baseline-webhook")

    updated = event("customer.subscription.updated", StripeStub.fetch(:subscription))
    SystemsClock.advance(:timer.minutes(5))

    assert {:ok, _} = PaidSignup.process(updated)
    assert {:ok, _} = PaidSignup.process(updated)
    assert [%{"quantity" => 1}] = StripeStub.fetch(:subscription)["items"]["data"]
    assert [{1, "none", _}, {3, "none", _}, {1, "none", _}] = StripeStub.updates()

    assert {:ok, %{limit: 1, pending_operation_key: nil}} =
             TeamsAccess.self_serve_seat_state(org.billing_account_id)
  end

  test "renewal at the abandoned baseline records the overcharge and releases the operation",
       %{org: org, owner: owner} do
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)
    sync_mapping()
    start_subscription(org, owner, 3)
    assert {:ok, _} = change(org, owner, 1)
    StripeStub.store(:timeout_after_quantity, 3)

    assert {:error, {:team_seat_change_unknown, _}} =
             change(org, owner, 4, "baseline-renewed")

    assert capture_log(fn -> renew_subscription(3) end) =~ "team_seat_renewal_quantity_mismatch"

    assert %{
             "reconciliation" => %{
               "status" => "needs_review",
               "confirmed_renewal_quantity" => 1,
               "temporary_quantity" => 3,
               "actual_renewal_quantity" => 3,
               "invoice_id" => "in_renewal",
               "seat_difference" => 2,
               "amount_difference_cents" => 16_000,
               "currency" => "usd"
             }
           } = change_receipt(org, "baseline-renewed")

    assert {:error, :team_seat_period_changed} = change(org, owner, 4, "baseline-renewed")
    assert {:error, :team_seat_period_changed} = change(org, owner, 4, "baseline-renewed")
    assert [{1, "none", _}, {3, "none", _}] = StripeStub.updates()

    assert {:ok, %{limit: 3, pending_operation_key: nil}} =
             TeamsAccess.self_serve_seat_state(org.billing_account_id)

    assert {:ok, %{pending: false, quantity: 2}} = change(org, owner, 2, "after-renewal")
  end

  test "subscription update recovers an invoicing operation interrupted before sending",
       %{org: org, owner: owner} do
    interrupt_unsent_increase(org, owner)
    updated = event("customer.subscription.updated", StripeStub.fetch(:subscription))
    SystemsClock.advance(:timer.minutes(5))

    assert {:ok, _} = PaidSignup.process(updated)
    assert {:ok, _} = PaidSignup.process(updated)
    assert [%{"quantity" => 1}] = StripeStub.fetch(:subscription)["items"]["data"]
    assert [{1, "none", _}, {3, "none", _}, {1, "none", _}] = StripeStub.updates()

    assert {:ok, %{limit: 1, pending_operation_key: nil}} =
             TeamsAccess.self_serve_seat_state(org.billing_account_id)
  end

  test "a new key can recover an unsent invoicing operation before renewal",
       %{org: org, owner: owner} do
    interrupt_unsent_increase(org, owner)
    assert {:error, :team_seat_change_pending} = change(org, owner, 2, "recover-unsent")
    SystemsClock.advance(:timer.minutes(5))

    assert {:ok, %{pending: false, quantity: 2}} = change(org, owner, 2, "recover-unsent")
    assert {:error, :team_seat_change_rejected} = change(org, owner, 4, "unsent-charge")

    assert [{1, "none", _}, {3, "none", _}, {1, "none", _}, {2, "none", _}] =
             StripeStub.updates()
  end

  test "renewal at the temporary quantity reconciles an unsent invoicing operation",
       %{org: org, owner: owner} do
    interrupt_unsent_increase(org, owner)

    assert capture_log(fn -> renew_subscription(3) end) =~ "team_seat_renewal_quantity_mismatch"

    assert %{
             "failure" => "team_seat_period_changed",
             "reconciliation" => %{
               "status" => "needs_review",
               "confirmed_renewal_quantity" => 1,
               "temporary_quantity" => 3,
               "actual_renewal_quantity" => 3,
               "invoice_id" => "in_renewal",
               "seat_difference" => 2,
               "amount_difference_cents" => 16_000
             }
           } = change_receipt(org, "unsent-charge")

    assert {:ok, %{limit: 3, pending_operation_key: nil}} =
             TeamsAccess.self_serve_seat_state(org.billing_account_id)

    assert [{1, "none", _}, {3, "none", _}] = StripeStub.updates()
    assert {:ok, %{pending: false, quantity: 2}} = change(org, owner, 2, "after-unsent")
  end

  test "a pending charge whose invoice expires closes after renewal without restoring the old quantity",
       %{org: org, owner: owner} do
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)
    sync_mapping()
    start_subscription(org, owner, 3)
    assert {:ok, _} = change(org, owner, 1)
    StripeStub.store(:hold_payment, true)
    assert {:ok, %{pending: true}} = change(org, owner, 4, "expired-at-renewal")
    expired = expire_invoice()
    renew_subscription(3)
    assert {:ok, _} = PaidSignup.process(expired)
    assert {:error, :team_seat_change_rejected} = change(org, owner, 4, "expired-at-renewal")
    assert [{1, "none", _}, {3, "none", _}, {4, "always_invoice", _}] = StripeStub.updates()

    assert {:ok, %{limit: 3, pending_operation_key: nil}} =
             TeamsAccess.self_serve_seat_state(org.billing_account_id)
  end

  test "an expired update restores renewal once and a late old expiration cannot close a newer operation",
       %{org: org, owner: owner} do
    sync_mapping()
    start_subscription(org, owner, 3)
    assert {:ok, _} = change(org, owner, 1)
    StripeStub.store(:hold_payment, true)
    assert {:ok, %{pending: true}} = change(org, owner, 4, "first-expiration")

    expired = expire_invoice()
    assert {:ok, _} = PaidSignup.process(expired)
    assert {:ok, _} = PaidSignup.process(expired)
    assert StripeStub.fetch(:subscription)["items"]["data"] |> hd() |> Map.fetch!("quantity") == 1

    assert {:ok, %{pending: true}} = change(org, owner, 4, "second-expiration")
    assert {:ok, _} = PaidSignup.process(expired)

    assert {:ok, %{limit: 1, pending_operation_key: "second-expiration"}} =
             TeamsAccess.self_serve_seat_state(org.billing_account_id)

    assert length(Enum.filter(StripeStub.updates(), &match?({1, "none", _}, &1))) == 2
  end

  test "an eleven cent proration stops before changing Stripe or locking future changes",
       %{org: org, owner: owner} do
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)
    sync_mapping()
    start_subscription(org, owner, 1)
    SystemsClock.advance((15 * 86_400 - 3_600) * 1_000)

    assert {:error, :team_seat_change_too_small} = change(org, owner, 2)
    assert StripeStub.updates() == []

    assert {:ok, %{pending_operation_key: nil}} =
             TeamsAccess.self_serve_seat_state(org.billing_account_id)
  end

  test "close to renewal a change cannot raise the temporary baseline",
       %{org: org, owner: owner} do
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)
    sync_mapping()
    start_subscription(org, owner, 3)
    assert {:ok, _} = change(org, owner, 1)
    SystemsClock.advance((15 * 86_400 - 12 * 3_600) * 1_000)

    assert {:error, :team_seat_period_changed} = change(org, owner, 4)
    assert [{1, "none", _}] = StripeStub.updates()

    assert {:ok, %{limit: 1, pending_operation_key: nil}} =
             TeamsAccess.self_serve_seat_state(org.billing_account_id)
  end

  test "resuming the operation can settle a paid invoice before webhook delivery",
       %{org: org, owner: owner} do
    sync_mapping()
    start_subscription(org, owner, 1)
    assert {:ok, %{pending: true}} = change(org, owner, 2, "recover-invoice")

    sub = StripeStub.fetch(:subscription)
    "in_" <> suffix = sub["latest_invoice"]
    lines = StripeStub.fetch({:invoice, sub["latest_invoice"]})["lines"]["data"]
    paid_invoice = invoice(suffix, "subscription_update", lines)

    assert {:ok, %{pending: false, quantity: 2}} = change(org, owner, 2, "recover-invoice")
    assert {:ok, _} = PaidSignup.process(event("invoice.paid", paid_invoice))
    assert {:ok, 2} = TeamsAccess.self_serve_seat_limit(org.billing_account_id)
    assert [{2, "always_invoice", _}] = StripeStub.updates()
  end

  test "late paid proration resolves an unassociated change after renewal",
       %{org: org, owner: owner} do
    paid_invoice = lose_paid_increase_response(org, owner)
    renew_subscription(4)

    assert {:ok, _} = PaidSignup.process(event("invoice.paid", paid_invoice))
    assert {:ok, _} = PaidSignup.process(event("invoice.paid", paid_invoice))
    assert {:ok, %{quantity: 4, pending: false}} = change(org, owner, 4, "lost-charge")
    assert {:ok, %{quantity: 3, pending: false}} = change(org, owner, 3, "after-late-charge")
    assert %{"invoice_id" => "in_increase_1"} = change_receipt(org, "lost-charge")
    assert pool_credits(org) == 320_000_000

    assert [{1, "none", _}, {3, "none", _}, {4, "always_invoice", _}, {3, "none", _}] =
             StripeStub.updates()
  end

  test "either operation key recovers the unique old payment before webhook delivery",
       %{org: org, owner: owner} do
    paid_invoice = lose_paid_increase_response(org, owner)
    renew_subscription(4)

    assert {:ok, %{quantity: 3, pending: false}} = change(org, owner, 3, "fresh-key")
    assert {:ok, %{quantity: 4, pending: false}} = change(org, owner, 4, "lost-charge")
    assert {:ok, _} = PaidSignup.process(event("invoice.paid", paid_invoice))
  end

  test "the original key first recovers an old payment with provider clock skew",
       %{org: org, owner: owner} do
    paid_invoice = lose_paid_increase_response(org, owner)
    cycle_id = change_operation(org)["cycle_id"]
    skewed = Map.update!(paid_invoice, "created", &(&1 - 30))
    StripeStub.store({:invoice, paid_invoice["id"]}, skewed)
    renew_subscription(4)

    assert {:ok, %{quantity: 4, pending: false}} = change(org, owner, 4, "lost-charge")

    assert %{"invoice_id" => "in_increase_1", "renewal_invoice_id" => "in_renewal"} =
             change_receipt(org, "lost-charge")

    assert %{
             "team_seat_invoice_quantities" => %{"in_increase_1" => 1},
             "payment_sources" => %{"in_increase_1" => %{"teams_seats" => 4}}
           } = cycle_metadata(cycle_id)

    assert {:ok, _} = PaidSignup.process(event("invoice.paid", skewed))
    assert [{1, "none", _}, {3, "none", _}, {4, "always_invoice", _}] = StripeStub.updates()
  end

  test "a truncated invoice page cannot settle the old charge",
       %{org: org, owner: owner} do
    paid_invoice = lose_paid_increase_response(org, owner)
    cycle_id = change_operation(org)["cycle_id"]
    renew_subscription(4)
    StripeStub.store(:invoice_list_truncated, true)

    assert capture_log(fn ->
             assert {:error, :team_seat_change_not_confirmed} =
                      PaidSignup.process(event("invoice.paid", paid_invoice))
           end) =~ "team_seat_old_charge_unresolved"

    assert_unsettled_charge(org, "lost-charge", cycle_id)
  end

  test "a complete match and a candidate with truncated lines cannot settle the old charge",
       %{org: org, owner: owner} do
    paid_invoice = lose_paid_increase_response(org, owner)
    cycle_id = change_operation(org)["cycle_id"]
    renew_subscription(4)
    partial = paid_invoice |> Map.put("id", "in_partial") |> put_in(["lines", "has_more"], true)
    StripeStub.store({:invoice, partial["id"]}, partial)

    assert {:error, :team_seat_change_not_confirmed} =
             PaidSignup.process(event("invoice.paid", paid_invoice))

    assert_unsettled_charge(org, "lost-charge", cycle_id)
  end

  test "a sole candidate with truncated lines does not prove an unpaid temporary renewal",
       %{org: org, owner: owner} do
    interrupt_unsent_increase(org, owner)
    cycle_id = change_operation(org)["cycle_id"]
    partial = invoice("partial", "subscription_update", StripeStub.fetch(:proration_lines))
    StripeStub.store({:invoice, partial["id"]}, put_in(partial, ["lines", "has_more"], true))

    renew_subscription(3)

    assert {:error, {:team_seat_change_unknown, %{operation_key: "unsent-charge"}}} =
             change(org, owner, 4, "unsent-charge")

    assert_unsettled_charge(org, "unsent-charge", cycle_id, "in_partial")

    assert {:ok, %{limit: 1, purchased: 3}} =
             TeamsAccess.self_serve_seat_state(org.billing_account_id)
  end

  test "unrelated or ambiguous old invoices cannot settle the lost charge",
       %{org: org, owner: owner} do
    paid_invoice = lose_paid_increase_response(org, owner)
    renew_subscription(4)
    [debit, credit] = paid_invoice["lines"]["data"]

    bad_invoices = [
      put_in(paid_invoice, ["lines", "data"], [Map.update!(debit, "amount", &(&1 + 100)), credit]),
      put_in(paid_invoice, ["lines", "data"], [debit, Map.put(credit, "price", "price_other")]),
      put_in(paid_invoice, ["lines", "data"], [
        debit,
        Map.put(credit, "subscription_item", "si_other")
      ]),
      Map.put(paid_invoice, "subscription", "sub_other"),
      Map.put(paid_invoice, "customer", "cus_other"),
      Map.put(paid_invoice, "created", paid_invoice["created"] - 600),
      Map.put(paid_invoice, "billing_reason", "manual")
    ]

    for wrong <- bad_invoices do
      StripeStub.store({:invoice, paid_invoice["id"]}, wrong)
      assert {:error, _} = PaidSignup.process(event("invoice.paid", paid_invoice))
      assert change_receipt(org, "lost-charge") == nil
    end

    StripeStub.store({:invoice, paid_invoice["id"]}, paid_invoice)
    duplicate = Map.put(paid_invoice, "id", "in_duplicate")
    StripeStub.store({:invoice, duplicate["id"]}, duplicate)
    assert {:error, _} = PaidSignup.process(event("invoice.paid", paid_invoice))
    assert change_receipt(org, "lost-charge") == nil
  end

  test "Stripe balance offsets cannot turn a seat increase into a zero collection",
       %{org: org, owner: owner} do
    sync_mapping()
    start_subscription(org, owner, 1)
    StripeStub.store(:amount_due_override, 0)

    assert {:error, :team_seat_change_too_small} = change(org, owner, 3)
    assert StripeStub.updates() == []

    assert {:ok, %{pending_operation_key: nil}} =
             TeamsAccess.self_serve_seat_state(org.billing_account_id)
  end

  test "a late zero cash invoice restores the previous quantity and grants no credits",
       %{org: org, owner: owner} do
    sync_mapping()
    start_subscription(org, owner, 3)
    assert {:ok, _} = change(org, owner, 1)
    assert {:ok, %{pending: true}} = change(org, owner, 4, "zero-cash-invoice")

    sub = StripeStub.fetch(:subscription)
    id = sub["latest_invoice"]

    invoice =
      StripeStub.fetch({:invoice, id}) |> Map.merge(%{"status" => "paid", "amount_paid" => 0})

    StripeStub.store({:invoice, id}, invoice)
    assert {:ok, _} = PaidSignup.process(event("invoice.paid", invoice))
    assert {:error, :team_seat_change_too_small} = change(org, owner, 4, "zero-cash-invoice")
    assert {:ok, 1} = TeamsAccess.self_serve_seat_limit(org.billing_account_id)
    assert pool_credits(org) == 240_000_000
  end

  test "a reserved key resumes after a read timeout and an older completed key never overwrites a later change",
       %{org: org, owner: owner} do
    sync_mapping()
    start_subscription(org, owner, 3)
    StripeStub.store(:read_timeout, true)

    assert {:error, {:team_seat_change_unknown, %{operation_key: "operation-a"}}} =
             change(org, owner, 1, "operation-a")

    assert {:ok, %{pending_operation_key: "operation-a"}} =
             TeamsAccess.self_serve_seat_state(org.billing_account_id)

    StripeStub.store(:read_timeout, false)
    assert {:ok, %{quantity: 1, pending: false}} = change(org, owner, 1, "operation-a")
    assert {:ok, %{quantity: 2, pending: false}} = change(org, owner, 2, "operation-b")
    assert {:ok, %{quantity: 1, pending: false}} = change(org, owner, 1, "operation-a")
    assert {:error, :team_seat_operation_key_conflict} = change(org, owner, 3, "operation-a")
    assert [{1, "none", _}, {2, "none", _}] = StripeStub.updates()
    assert {:ok, 2} = TeamsAccess.self_serve_seat_limit(org.billing_account_id)
  end

  test "the next paid cycle uses the decreased quantity and retires an unsent old-cycle reservation",
       %{org: org, owner: owner} do
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)
    sync_mapping()
    start_subscription(org, owner, 3)
    assert {:ok, _} = change(org, owner, 1)

    StripeStub.store(:read_timeout, true)
    assert {:error, {:team_seat_change_unknown, _}} = change(org, owner, 2, "old-cycle")
    StripeStub.store(:read_timeout, false)
    renew_subscription(1)
    assert {:error, :team_seat_period_changed} = change(org, owner, 2, "old-cycle")

    assert {:ok, %{limit: 1, purchased: 1, pending_operation_key: nil}} =
             TeamsAccess.self_serve_seat_state(org.billing_account_id)

    assert pool_credits(org) == 80_000_000
    assert [{1, "none", _}] = StripeStub.updates()
  end

  test "a current manual seat allocation is the fallback and a paid self-serve org cannot receive one",
       %{org: org, owner: owner} do
    sync_mapping()

    {:ok, other} =
      Orgs.create_org(%{name: "Manual team", slug: "manual-seat-team"}, billing_tier: :self_serve)

    attrs = %{
      org_id: other.id,
      seats: 2,
      start_month: Calendar.strftime(SystemsClock.utc_now(), "%Y-%m"),
      months: 1,
      manual_ref_prefix: "test-seat-grant"
    }

    assert {:ok, _} = BillingCommerce.TeamWorkspacePool.grant_monthly_manual_pool(attrs)
    assert {:ok, 2} = TeamsAccess.self_serve_seat_limit(other.billing_account_id)

    start_subscription(org, owner, 1)

    assert {:error, :org_has_paid_coverage} =
             BillingCommerce.TeamWorkspacePool.grant_monthly_manual_pool(%{
               attrs
               | org_id: org.id
             })
  end

  defp interrupt_unsent_increase(org, owner) do
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)
    sync_mapping()
    start_subscription(org, owner, 3)
    assert {:ok, _} = change(org, owner, 1)
    StripeStub.store(:interrupt_before_billing, true)

    assert catch_throw(change(org, owner, 4, "unsent-charge")) ==
             :interrupted_before_stripe_request

    assert %{"phase" => "invoicing", "prior_invoice_id" => "in_base"} = change_operation(org)
    refute Map.has_key?(change_operation(org), "invoice_id")
    assert [{1, "none", _}, {3, "none", _}] = StripeStub.updates()
  end

  defp assert_unsettled_charge(org, key, cycle_id, invoice_id \\ "in_increase_1") do
    assert change_receipt(org, key) == nil
    assert %{"phase" => "invoicing", "operation_key" => ^key} = change_operation(org)
    refute Map.has_key?(cycle_metadata(cycle_id)["payment_sources"], invoice_id)
  end

  defp change_operation(org) do
    %{rows: [[operation]]} =
      Ecto.Adapters.SQL.query!(
        BillingCore.Repo,
        "SELECT source_metadata->'change_operation' FROM billing_subscriptions WHERE billing_account_id = $1",
        [org.billing_account_id]
      )

    operation
  end

  defp cycle_metadata(id) do
    %{rows: [[metadata]]} =
      Ecto.Adapters.SQL.query!(
        BillingCore.Repo,
        "SELECT source_metadata FROM billing_subscription_cycles WHERE id = $1",
        [id]
      )

    metadata
  end

  defp lose_paid_increase_response(org, owner) do
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)
    sync_mapping()
    start_subscription(org, owner, 3)
    assert {:ok, _} = change(org, owner, 1)
    StripeStub.store(:timeout_after_billing, true)

    assert {:error, {:team_seat_change_unknown, %{operation_key: "lost-charge"}}} =
             change(org, owner, 4, "lost-charge")

    lines = StripeStub.fetch({:invoice, "in_increase_1"})["lines"]["data"]
    invoice("increase_1", "subscription_update", lines)
  end

  defp change_receipt(org, key) do
    %{rows: [[receipt]]} =
      Ecto.Adapters.SQL.query!(
        BillingCore.Repo,
        """
        SELECT source_metadata->'seat_change_receipts'->$2
        FROM billing_subscriptions WHERE billing_account_id = $1
        """,
        [org.billing_account_id, key]
      )

    receipt
  end

  defp expire_invoice do
    sub = StripeStub.fetch(:subscription) |> Map.put("pending_update", nil)
    id = sub["latest_invoice"]
    StripeStub.store(:subscription, sub)
    StripeStub.store({:invoice, id}, Map.put(StripeStub.fetch({:invoice, id}), "status", "void"))
    event("customer.subscription.pending_update_expired", sub)
  end

  defp renew_subscription(quantity) do
    sub = StripeStub.fetch(:subscription)
    [item] = sub["items"]["data"]
    starts = item["current_period_end"]
    ends = starts + 30 * 86_400
    advance = starts - SystemsClock.system_time(:second)
    SystemsClock.advance(advance * 1_000)

    renewed =
      item |> Map.put("current_period_start", starts) |> Map.put("current_period_end", ends)

    sub = put_in(sub, ["items", "data"], [renewed]) |> Map.put("latest_invoice", "in_renewal")
    StripeStub.store(:subscription, sub)

    invoice =
      invoice("renewal", "subscription_cycle", [
        StripeStub.line(quantity, quantity * 8_000, starts, ends, false)
      ])

    assert {:ok, _} = PaidSignup.process(event("invoice.paid", invoice))
  end

  defp sync_mapping do
    assert {:ok, _} = BillingCommerce.sync_local_pricing_catalog(TeamWorkspaceSeats.catalog())
    {package, version, lookup} = TeamsAccess.self_serve_seat_product()

    assert {:ok, _} =
             BillingCommerce.put_provider_price(%{
               package_code: package,
               package_version: version,
               provider_lookup_key: lookup,
               provider: "stripe",
               provider_price_id: "price_team_seats",
               amount_minor: 8_000,
               currency: "usd"
             })
  end

  defp user!(name) do
    assert {:ok, user} = Accounts.create_user(%{email: name <> "@example.com"})
    user
  end

  defp start_subscription(org, owner, quantity) do
    assert {:ok, _} =
             TeamWorkspaceSeats.dashboard_checkout(
               org,
               owner,
               %{"quantity" => quantity},
               "https://bridge.example"
             )

    now = SystemsClock.system_time(:second)
    starts = now - 15 * 86_400
    ends = now + 15 * 86_400
    metadata = StripeStub.fetch(:checkout).subscription_data.metadata

    sub = %{
      "id" => "sub_team_seats",
      "status" => "active",
      "latest_invoice" => "in_base",
      "customer" => "cus_team_seats",
      "metadata" => metadata,
      "items" => %{
        "data" => [
          %{
            "id" => "si_team_seats",
            "quantity" => quantity,
            "price" => %{"id" => "price_team_seats"},
            "current_period_start" => starts,
            "current_period_end" => ends
          }
        ]
      }
    }

    StripeStub.store(:subscription, sub)

    invoice =
      invoice("base", "subscription_create", [
        StripeStub.line(quantity, quantity * 8_000, starts, ends, false)
      ])

    assert {:ok, _} = PaidSignup.process(event("invoice.paid", invoice))
  end

  defp settle_increase do
    sub = StripeStub.fetch(:subscription)
    "in_" <> suffix = sub["latest_invoice"]
    existing = StripeStub.fetch({:invoice, sub["latest_invoice"]})
    invoice = invoice(suffix, "subscription_update", existing["lines"]["data"])
    assert {:ok, _} = PaidSignup.process(event("invoice.paid", invoice))
  end

  defp change(org, owner, quantity, key \\ nil) do
    key = key || "seat-change-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    TeamWorkspaceSeats.dashboard_change(org, owner, %{
      "quantity" => quantity,
      "operation_key" => key
    })
  end

  defp invoice(suffix, reason, lines) do
    now = SystemsClock.system_time(:second)
    amount = Enum.sum_by(lines, & &1["amount"])
    pi = "pi_" <> suffix

    invoice = %{
      "id" => "in_" <> suffix,
      "currency" => "usd",
      "customer" => "cus_team_seats",
      "status" => "paid",
      "amount_paid" => amount,
      "payment_intent" => pi,
      "billing_reason" => reason,
      "subscription" => "sub_team_seats",
      "total_excluding_tax" => amount,
      "created" => now,
      "status_transitions" => %{"paid_at" => now},
      "lines" => %{"data" => lines, "has_more" => false}
    }

    StripeStub.store({:invoice, invoice["id"]}, invoice)

    StripeStub.store({:intent, pi}, %{
      "id" => pi,
      "customer" => "cus_team_seats",
      "status" => "succeeded",
      "currency" => "usd",
      "amount_received" => amount,
      "latest_charge" => %{"paid" => true, "created" => now}
    })

    invoice
  end

  defp event(type, object),
    do: %{"type" => type, "id" => "evt_" <> object["id"], "data" => %{"object" => object}}

  defp pool_credits(org) do
    TeamWorkspacePools.pool_balance_at(
      BillingCore.Repo,
      Ecto.Adapters.SQL,
      TeamWorkspacePools.pool_billing_account_id(org.id),
      SystemsClock.utc_now()
    )
  end
end
