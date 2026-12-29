defmodule SalixAgent.BillingAvailability do
  @moduledoc "Financial refusal results shared by paid runtime operations."

  @denials ~w(insufficient_credits account_inactive missing_account sandbox_restricted
              keepalive_requires_metered_billing model_not_in_plan hosted_model_policy_conflict
              pricing_unavailable)

  def error(decision, opts \\ [])

  def error({:billing_unavailable, decision}, opts), do: error(decision, opts)

  def error(decision, opts) when is_map(decision) do
    reason = Map.get(decision, :reason) || Map.get(decision, "reason") || "fee_control_error"
    guest? = Keyword.get(opts, :guest?, false)

    exhaustion_scope =
      normalize_scope(
        Map.get(decision, :exhaustion_scope) || Map.get(decision, "exhaustion_scope")
      )

    billing_account_id = billing_account_id_from_decision(decision)
    settlement = settlement_condition(decision)

    workspace_id =
      Map.get(decision, :workspace_id) || Map.get(decision, "workspace_id") ||
        workspace_id_from_billing_account(billing_account_id)

    funding =
      %{}
      |> put_optional("exhaustion_scope", exhaustion_scope)
      |> put_optional("workspace_id", workspace_id)
      |> put_optional("billing_account_id", billing_account_id)
      |> put_optional("settlement", settlement)

    %{
      "error_class" => "billing_unavailable",
      "reason" => reason,
      "retryable" => reason not in @denials,
      "message" => message(reason, guest?, exhaustion_scope)
    }
    |> put_optional("exhaustion_scope", exhaustion_scope)
    |> put_optional("workspace_id", workspace_id)
    |> then(&if(funding == %{}, do: &1, else: Map.put(&1, "funding", funding)))
  end

  def denied?({:error, reason}), do: denied?(reason)

  def denied?({:billing_unavailable, decision}) when is_map(decision),
    do: (Map.get(decision, :reason) || Map.get(decision, "reason")) in @denials

  def denied?(%{"error_class" => "billing_unavailable", "reason" => reason}),
    do: reason in @denials

  def denied?(_), do: false

  defp normalize_scope(scope) when is_atom(scope) and not is_nil(scope),
    do: Atom.to_string(scope)

  defp normalize_scope(scope) when is_binary(scope) and scope != "", do: scope
  defp normalize_scope(_), do: nil

  defp billing_account_id_from_decision(decision) do
    row_ctx = Map.get(decision, :row_context) || Map.get(decision, "row_context")

    case Map.get(decision, :billing_account_id) || Map.get(decision, "billing_account_id") ||
           (is_map(row_ctx) && Map.get(row_ctx, "billing_account_id")) do
      ba_id when is_binary(ba_id) and ba_id != "" -> ba_id
      _ -> nil
    end
  end

  defp workspace_id_from_billing_account("ba_team_ws_" <> ws_id) when ws_id != "", do: ws_id
  defp workspace_id_from_billing_account(_ba_id), do: nil

  defp settlement_condition(decision) do
    case Map.fetch(decision, :settlement) do
      {:ok, value} ->
        normalize_settlement(value)

      :error ->
        case Map.fetch(decision, "settlement") do
          {:ok, value} -> normalize_settlement(value)
          :error -> nil
        end
    end
  end

  defp normalize_settlement(value) when value in ["deduct", "record"], do: value
  defp normalize_settlement(value) when value in [:deduct, :record], do: Atom.to_string(value)
  defp normalize_settlement(value) when value in [nil, "default", :default], do: "default"
  defp normalize_settlement(_value), do: nil

  defp put_optional(map, _key, nil), do: map
  defp put_optional(map, _key, ""), do: map
  defp put_optional(map, key, value), do: Map.put(map, key, value)

  defp message("insufficient_credits", true, _scope),
    do: "You've reached the preview limit — create a free Comma account to keep chatting."

  defp message("insufficient_credits", _guest?, "org_spend_cap_exceeded"),
    do: "Organization spend limit reached. Contact your organization admin."

  defp message("insufficient_credits", _guest?, "team_member_cap"),
    do:
      "Monthly team workspace credit limit reached. Contact your organization admin to increase your limit."

  defp message("insufficient_credits", _guest?, scope)
       when scope in ["team_pool", "team_pool_exhausted"],
       do:
         "Organization team workspace credit pool is exhausted. Contact your organization admin."

  defp message("insufficient_credits", _guest?, _scope),
    do: "Not enough credits. Add credits and try again."

  defp message("account_inactive", true, _scope),
    do: "Preview is temporarily unavailable — create a free Comma account to continue."

  defp message("account_inactive", _guest?, _scope), do: "This billing account is unavailable."

  defp message("missing_account", true, _scope),
    do: "Preview is temporarily unavailable — create a free Comma account to continue."

  defp message("missing_account", _guest?, _scope), do: "This operation has no billing account."

  defp message("sandbox_restricted", _guest?, _scope),
    do: "Managed sandboxes are not available for this account. Run the Task on your own station."

  defp message("model_not_in_plan", _guest?, _scope),
    do: "This model is not included in your plan. Choose a model your plan includes."

  defp message("hosted_model_policy_conflict", _guest?, _scope),
    do: "Your subscriptions include different models. Cancel the older plan, or contact support."

  defp message("keepalive_requires_metered_billing", _guest?, _scope),
    do:
      "A sandbox kept running must be charged to the organization's credits. Contact your organization admin."

  defp message("pricing_unavailable", true, _scope),
    do:
      "This model route is currently unavailable for billing. Choose another model or contact support."

  defp message("pricing_unavailable", _guest?, _scope),
    do:
      "This model route is currently unavailable for billing. Choose another model or contact support."

  defp message(_, true, _scope), do: "Temporarily unavailable. Try again in a moment."
  defp message(_, _guest?, _scope), do: "Billing is temporarily unavailable. Try again later."
end
