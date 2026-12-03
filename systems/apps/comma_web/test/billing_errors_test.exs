defmodule CommaWeb.BillingErrorsTest do
  use ExUnit.Case, async: true

  alias CommaWeb.BillingErrors

  test "a 402 body names the Team pool or cap that refused the call" do
    assert {402,
            %{
              error: "billing_unavailable",
              reason: "insufficient_credits",
              exhaustion_scope: "team_pool_exhausted"
            }} =
             BillingErrors.billing_response(%{
               reason: "insufficient_credits",
               exhaustion_scope: :team_pool_exhausted
             })

    assert {402, body} =
             BillingErrors.billing_response(%{
               reason: "insufficient_credits",
               exhaustion_scope: nil
             })

    assert body == %{error: "billing_unavailable", reason: "insufficient_credits"}

    assert {402, %{reason: "billing_unavailable"} = body} =
             BillingErrors.billing_response(%{reason: "other", exhaustion_scope: :unknown_scope})

    refute Map.has_key?(body, :exhaustion_scope)
  end

  test "a Task routing refusal keeps its exhaustion scope" do
    assert {402,
            %{
              error: "billing_unavailable",
              reason: "insufficient_credits",
              exhaustion_scope: "org_spend_cap_exceeded"
            }} =
             BillingErrors.task_model_selection_response(
               "billing_unavailable (insufficient_credits, org_spend_cap_exceeded): Check the decision billing account before retrying."
             )

    assert {402, %{error: "billing_unavailable", reason: "account_inactive"} = body} =
             BillingErrors.task_model_selection_response(
               "billing_unavailable (account_inactive): Check the decision billing account before retrying."
             )

    refute Map.has_key?(body, :exhaustion_scope)
  end
end
