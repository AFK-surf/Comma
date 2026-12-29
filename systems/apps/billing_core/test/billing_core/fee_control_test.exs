defmodule BillingCore.FeeControlTest do
  use SystemsClock.Case, async: true

  alias BillingCore.FeeControl

  test "every check reads the balance again" do
    request = fn balance ->
      %{
        billing_account_id: "acct_1",
        resource_kind: :llm,
        action: :start,
        provider: "openai",
        sku: "gpt-x",
        estimated_credits: 1,
        query_fun: fn -> %{balance_snapshot: balance, account_status: "active"} end
      }
    end

    assert {:ok, %{allowed?: true, balance_snapshot: 5}} = FeeControl.authorize(request.(5))

    assert {:ok, %{allowed?: false, balance_snapshot: 0, reason: "insufficient_credits"}} =
             FeeControl.authorize(request.(0))
  end

  test "a typed request without a mode blocks an account without credits" do
    assert {:ok, decision} =
             %BillingCore.FeeControl.Request{
               billing_account_id: "acct_1",
               resource_kind: :llm,
               action: :start,
               estimated_credits: 1
             }
             |> Map.from_struct()
             |> Map.put(:query_fun, fn -> %{balance_snapshot: 0, account_status: "active"} end)
             |> FeeControl.authorize()

    refute decision.allowed?
    assert decision.would_block
    assert decision.mode == :enforce
    assert decision.reason == "insufficient_credits"
  end

  test "enforce mode blocks instead of trusting a snapshot when no query source exists" do
    assert {:ok, decision} =
             FeeControl.authorize(%{
               billing_account_id: "acct_no_repo",
               resource_kind: :llm,
               action: :start,
               provider: "runtime",
               sku: "llm",
               mode: :enforce,
               estimated_credits: 1,
               balance_snapshot: 100
             })

    refute decision.allowed?
    assert decision.reason == "missing_account"
    assert decision.balance_snapshot == 0
    refute decision.query_performed
  end

  test "decision carries explicit settlement mode when provided" do
    {:ok, default_decision} =
      FeeControl.authorize(%{
        billing_account_id: "acct_settle",
        resource_kind: :llm,
        action: :start,
        mode: :enforce,
        estimated_credits: 1,
        query_fun: fn ->
          %{
            balance_snapshot: 0,
            account_status: "active",
            entitlement_mode: :unlimited_metered
          }
        end
      })

    assert default_decision.allowed?
    assert default_decision.settlement == nil

    {:ok, deduct_decision} =
      FeeControl.authorize(%{
        billing_account_id: "acct_settle",
        resource_kind: :llm,
        action: :start,
        mode: :enforce,
        estimated_credits: 1,
        settlement: "deduct",
        query_fun: fn ->
          %{
            balance_snapshot: 0,
            account_status: "active",
            entitlement_mode: :unlimited_metered
          }
        end
      })

    refute deduct_decision.allowed?
    assert deduct_decision.reason == "insufficient_credits"
    assert deduct_decision.settlement == "deduct"
  end
end
