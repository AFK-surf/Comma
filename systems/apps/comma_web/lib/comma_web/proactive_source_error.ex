defmodule CommaWeb.ProactiveSourceError do
  @moduledoc """
  Single canonical classification for proactive external source failures,
  account/model provider errors, and billing denials.

  Shared by source collection (`RecommendationSourceCollector`), OAuth grant
  resolution (`RecommendationOAuthSource`), periodic worker retry policy
  (`ProactivePeriodicRetry`), and proactive screening (`ProactiveCheck`).
  """

  alias SalixAgent.BillingAvailability

  @identity_reasons [
    :member_identity_required,
    :member_identity_unavailable,
    :member_identity_or_source_unavailable,
    :member_source_identity_mismatch,
    :member_source_changed
  ]

  @permanent_source_reasons [
    :member_identity_required,
    :member_identity_unavailable,
    :member_identity_or_source_unavailable,
    :member_source_identity_mismatch,
    :member_source_unsupported,
    :missing_oauth,
    :reauthorization_required
  ]

  # Slack, then Feishu/Lark: missing scope or invalid/expired/revoked grant.
  @reconnect_codes ~w(
    missing_scope
    invalid_auth
    not_authed
    token_revoked
    token_expired
    account_inactive
    99991679
    99991672
    99991663
    99991668
    99991677
  )

  # `Salix.Bindings.MCPCredentials` reports an unusable grant as text.
  @reconnect_credential_errors [
    "requires reauthorization",
    "is revoked",
    "is missing required scopes"
  ]

  @permanent_provider_reasons ~w(
    http_401
    http_402
    http_403
    http_404
    provider_quota_exhausted
    subscription_quota_exhausted
    platform_model_unavailable
    subscription_authentication_required
    quota_exhausted
  )

  @billing_cooldown_reasons ~w(
    insufficient_credits
    account_inactive
    missing_account
    sandbox_restricted
    keepalive_requires_metered_billing
  )

  @provider_cancel_tokens ~w(
    model_not_in_plan
    hosted_model_policy_conflict
    pricing_unavailable
    permanent_provider_error
    provider_unavailable
    transport_error
    retryable_provider_error
    http_401
    http_402
    http_403
    http_404
    provider_quota_exhausted
    subscription_quota_exhausted
    subscription_accounts_cooling
    subscription_refresh_unavailable
    subscription_rate_limited
    platform_model_unavailable
    subscription_authentication_required
    quota_exhausted
  )

  @source_cancel_tokens [
                          "member_identity_required",
                          "member_identity_unavailable",
                          "member_identity_or_source_unavailable",
                          "member_source_identity_mismatch",
                          "member_source_unsupported",
                          "missing_oauth",
                          "reauthorization_required"
                        ] ++ @reconnect_codes ++ @reconnect_credential_errors

  @doc "Classifies a source collection error into `\"identity\"`, `\"reconnect\"`, or `\"read\"`."
  @spec failure_class(term()) :: String.t()
  def failure_class(reason) when reason in @identity_reasons, do: "identity"

  def failure_class(reason) do
    if reconnect_error?(reason), do: "reconnect", else: "read"
  end

  @doc "Whether a credential resolution message indicates the member must reconnect OAuth."
  @spec reconnect_credential_error?(term()) :: boolean()
  def reconnect_credential_error?(reason) when is_binary(reason),
    do: String.contains?(reason, @reconnect_credential_errors)

  def reconnect_credential_error?(_reason), do: false

  @doc "Whether a source error requires member reconnection in Plugins."
  @spec reconnect_error?(term()) :: boolean()
  def reconnect_error?(reason)
      when reason in [
             :reauthorization_required,
             :invalid_credentials,
             :permission_denied,
             :unauthorized,
             :forbidden
           ],
      do: true

  def reconnect_error?({:member_provider_error, code}) when code in @reconnect_codes, do: true

  def reconnect_error?({kind, status})
      when kind in [:member_provider_http, :oauth_provider_http, :http] and
             status in [401, 403],
      do: true

  def reconnect_error?({:missing_oauth, reason}) when is_binary(reason),
    do: reconnect_credential_error?(reason)

  def reconnect_error?(reason) when is_binary(reason), do: reconnect_credential_error?(reason)
  def reconnect_error?(_reason), do: false

  @doc "Whether a source or OAuth identity error is permanent until the member fixes the connection."
  @spec permanent_source_error?(term()) :: boolean()
  def permanent_source_error?(reason) when reason in @permanent_source_reasons, do: true
  def permanent_source_error?(reason), do: reconnect_error?(reason)

  @doc "Whether an error is an explicit billing denial (zero credits, inactive account, etc.)."
  @spec billing_denied?(term()) :: boolean()
  def billing_denied?(:insufficient_credits), do: true

  def billing_denied?({:billing_unavailable, decision}) when is_map(decision),
    do: BillingAvailability.denied?({:billing_unavailable, decision})

  def billing_denied?({:billing_unavailable, code}) when is_binary(code),
    do: BillingAvailability.denied?({:billing_unavailable, %{reason: code}})

  def billing_denied?({:provider_unavailable, code, _retry_after_ms}) when is_binary(code),
    do: BillingAvailability.denied?({:billing_unavailable, %{reason: code}})

  def billing_denied?(_reason), do: false

  @doc "Whether a billing refusal should start or extend the funding cooldown."
  def billing_cooldown_denial?(:insufficient_credits), do: true

  def billing_cooldown_denial?({:billing_unavailable, decision}) when is_map(decision),
    do:
      billing_cooldown_denial?(
        {:billing_unavailable, Map.get(decision, :reason) || Map.get(decision, "reason")}
      )

  def billing_cooldown_denial?({:billing_unavailable, code}),
    do: code in @billing_cooldown_reasons

  def billing_cooldown_denial?({:provider_unavailable, code, _retry_after_ms}),
    do: code in @billing_cooldown_reasons

  def billing_cooldown_denial?(_reason), do: false

  @doc "Whether an Oban job's recorded `errors` list reflects a funding denial."
  @spec billing_cancel_errors?(term()) :: boolean()
  def billing_cancel_errors?(errors), do: error_list_matches?(errors, @billing_cooldown_reasons)

  @doc "Whether an Oban job's recorded `errors` list reflects a non-billing provider failure."
  @spec provider_cancel_errors?(term()) :: boolean()
  def provider_cancel_errors?(errors),
    do:
      not billing_cancel_errors?(errors) and error_list_matches?(errors, @provider_cancel_tokens)

  @doc "Whether an Oban job's recorded `errors` list reflects a permanent source or OAuth error."
  @spec source_cancel_errors?(term()) :: boolean()
  def source_cancel_errors?(errors),
    do: not billing_cancel_errors?(errors) and error_list_matches?(errors, @source_cancel_tokens)

  defp error_list_matches?(errors, tokens) when is_list(errors) do
    Enum.any?(errors, fn
      %{"error" => message} when is_binary(message) ->
        Enum.any?(tokens, &String.contains?(message, &1))

      %{error: message} when is_binary(message) ->
        Enum.any?(tokens, &String.contains?(message, &1))

      _ ->
        false
    end)
  end

  defp error_list_matches?(_errors, _tokens), do: false

  @doc "Whether an account/model provider error is permanent and should cancel without burning retries."
  @spec permanent_provider_error?(term()) :: boolean()
  def permanent_provider_error?({:provider_unavailable, reason, nil})
      when reason in @permanent_provider_reasons,
      do: true

  def permanent_provider_error?({:model_error, "permanent_provider_error"}), do: true
  def permanent_provider_error?(_reason), do: false
end
