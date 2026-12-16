defmodule CommaWeb.BillingErrors do
  @moduledoc """
  Shared HTTP status and JSON body mapping for billing denials and
  `{:task_model_selection_failed, message}` across Comma HTTP endpoints.
  """

  alias Salix.Bindings.AgentConversations

  @known_reasons ~w(insufficient_credits account_inactive missing_account sandbox_restricted
                     model_not_in_plan hosted_model_policy_conflict)

  @doc "Allowlisted billing denial reason extracted from a FeeControl decision or reason string."
  @spec billing_reason(term()) :: String.t()
  def billing_reason(%{reason: reason}) when reason in @known_reasons, do: reason
  def billing_reason(%{"reason" => reason}) when reason in @known_reasons, do: reason
  def billing_reason(reason) when reason in @known_reasons, do: reason
  def billing_reason(_decision), do: "billing_unavailable"

  @known_scopes ~w(team_pool_exhausted team_member_cap org_spend_cap_exceeded)

  @doc """
  Allowlisted pool or cap that refused the call (`FeeControl.Decision`
  `exhaustion_scope`), or nil when the decision names none.
  """
  @spec exhaustion_scope(term()) :: String.t() | nil
  def exhaustion_scope(%{} = decision) do
    scope = Map.get(decision, :exhaustion_scope) || Map.get(decision, "exhaustion_scope")
    scope = if is_atom(scope) and not is_nil(scope), do: Atom.to_string(scope), else: scope
    if scope in @known_scopes, do: scope
  end

  def exhaustion_scope(_decision), do: nil

  @doc """
  HTTP status and JSON body for `{:billing_unavailable, decision}`. The body
  adds `exhaustion_scope` when the decision names the Team pool or cap that
  refused it.
  """
  @spec billing_response(term()) :: {402, map()}
  def billing_response(decision) do
    {402, billing_body(billing_reason(decision), exhaustion_scope(decision))}
  end

  @doc "HTTP status and JSON body for `{:task_model_selection_failed, message}`."
  @spec task_model_selection_response(term()) :: {400 | 402 | 429 | 503, map()}
  def task_model_selection_response(message) do
    case AgentConversations.classify_selection_error(message) do
      {:billing_unavailable, reason} ->
        {402, billing_body(billing_reason(reason), nil)}

      {:billing_unavailable, reason, scope} ->
        {402, billing_body(billing_reason(reason), exhaustion_scope(%{exhaustion_scope: scope}))}

      :rate_limited ->
        {429, %{error: "rate_limited"}}

      {:bad_request, reason} ->
        {400, %{error: "task_model_selection_failed", reason: reason}}

      :unavailable ->
        {503, %{error: "task_model_selection_failed"}}
    end
  end

  defp billing_body(reason, nil), do: %{error: "billing_unavailable", reason: reason}

  defp billing_body(reason, scope),
    do: %{error: "billing_unavailable", reason: reason, exhaustion_scope: scope}
end
