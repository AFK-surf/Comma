defmodule Comma.BillingTest do
  use SystemsClock.Case, async: false
  use SystemsClock.Test, scope: ["Elixir.BillingCore"]

  alias BillingCore.{Accounts, Credits, Repo}
  alias BillingCore.Entitlements.Policy
  alias Comma.Billing
  alias Ecto.Adapters.SQL

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)
    :ok
  end

  test "personal summary separates resource balances and retains spent active grants" do
    account = account!()
    other_account = account!()
    now = ~U[2026-12-28 00:00:00Z]
    yesterday = DateTime.add(now, -1, :day)
    tomorrow = DateTime.add(now, 1, :day)
    later = DateTime.add(now, 2, :day)

    permanent = grant!(account, yesterday, nil)
    spent = grant!(account, now, tomorrow)
    revoked = grant!(account, yesterday, tomorrow)
    grant!(account, yesterday, now)
    grant!(account, tomorrow, later)
    grant!(other_account, yesterday, tomorrow)

    non_llm = put_in(Policy.default(), ["usage_credits", "resource_kinds"], ["vm"])
    grant!(account, yesterday, later, non_llm)
    grant!(account, yesterday, tomorrow, non_llm)
    grant!(account, yesterday, nil, non_llm)

    SQL.query!(Repo, "UPDATE credit_grants SET remaining_credits = 0 WHERE id = $1", [spent])
    SQL.query!(Repo, "UPDATE credit_grants SET status = 'revoked' WHERE id = $1", [revoked])

    assert %{
             current_credits: 10,
             non_llm_credits: 30,
             non_llm_credits_expires_at: non_llm_expiry,
             active_subscription: nil,
             active_grants: [
               %{id: ^spent, remaining_credits: 0, expires_at: spent_expiry},
               %{id: ^permanent, remaining_credits: 10, expires_at: nil}
             ]
           } =
             Billing.personal_summary(account, fn _ -> flunk("unexpected plan lookup") end, now)

    assert DateTime.compare(non_llm_expiry, tomorrow) == :eq
    assert DateTime.compare(spent_expiry, tomorrow) == :eq
    assert Billing.active_subscription(account, now) == {:error, :not_found}
  end

  defp account! do
    id = "billing-summary-" <> SystemsRuntime.Proc.uuid()

    :ok =
      Accounts.ensure_account(%{
        repo: Repo,
        billing_account_id: id,
        surface: "comma",
        product_owner_type: "workspace",
        product_owner_id: id
      })

    id
  end

  defp grant!(account, valid_from, expires_at, policy \\ Policy.default()) do
    key = SystemsRuntime.Proc.uuid()

    {:ok, %{id: id}} =
      Credits.issue_grant(%{
        repo: Repo,
        billing_account_id: account,
        credits: 10,
        valid_from: valid_from,
        expires_at: expires_at,
        source_type: "manual_adjustment",
        source_id: key,
        source_event_id: key,
        idempotency_key: key,
        policy_snapshot: policy
      })

    id
  end
end
