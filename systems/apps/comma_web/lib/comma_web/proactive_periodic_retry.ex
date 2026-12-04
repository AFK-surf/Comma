defmodule CommaWeb.ProactivePeriodicRetry do
  @moduledoc """
  Shared Oban failure disposition and backoff policy for periodic proactive
  background workers (`MemberPortrait`, `MemberGlossary`, `OpenThreads`,
  `ProactiveWebRadar`).
  """

  alias CommaWeb.ProactiveCheck
  alias SalixAgent.BillingAvailability

  @permanent_provider_reasons ~w(
    http_401
    http_402
    http_403
    http_404
    provider_quota_exhausted
    subscription_authentication_required
    quota_exhausted
  )

  @permanent_source_reasons [
    :member_identity_unavailable,
    :member_identity_or_source_unavailable,
    :member_source_identity_mismatch,
    :member_source_unsupported,
    :missing_oauth,
    :reauthorization_required
  ]

  @reconnect_codes ~w(
    missing_scope
    invalid_auth
    not_authed
    token_revoked
    token_expired
    account_inactive
  )

  @reconnect_credential_errors [
    "requires reauthorization",
    "is revoked",
    "is missing required scopes"
  ]

  @doc """
  Spaced backoff for transient periodic worker retries so a brief upstream
  outage recovers within one job before exhausting attempts into `:discarded`.
  """
  @spec backoff(Oban.Job.t()) :: pos_integer()
  def backoff(%Oban.Job{attempt: attempt}) when is_integer(attempt) do
    case attempt do
      n when n <= 1 -> 15 * 60
      2 -> 2 * 60 * 60
      _ -> 3 * 60 * 60
    end
  end

  def backoff(_job), do: 15 * 60

  @doc """
  Maps a periodic worker error to an Oban return value:

  - Explicit billing denials, permanent account/provider errors, and (when
    `cancel_source_errors: true`) permanent source/OAuth identity errors cancel
    the job so Oban uniqueness suppresses repeat runs for the current window.
  - Temporary account-level provider unavailability snoozes up to `max_snoozes`
    attempts before cancelling so a multi-day outage cannot accumulate zombie
    jobs across windows.
  - Other transient errors stay `{:error, reason}` for Oban backoff retries.
  """
  @spec disposition(term(), Oban.Job.t(), keyword()) ::
          :ok | {:cancel, term()} | {:snooze, pos_integer()} | {:error, term()}
  def disposition(reason, %Oban.Job{} = job, opts \\ []) do
    max_snoozes = Keyword.get(opts, :max_snoozes, 3)
    cancel_source_errors? = Keyword.get(opts, :cancel_source_errors, false)
    attempt = if is_integer(job.attempt) and job.attempt > 0, do: job.attempt, else: 1

    cond do
      cancel_source_errors? and reason == :member_source_changed ->
        :ok

      billing_denied?(reason) ->
        {:cancel, reason}

      permanent_provider_error?(reason) ->
        {:cancel, reason}

      match?({:provider_unavailable, _, _}, reason) ->
        {:provider_unavailable, _provider_reason, retry_after_ms} = reason

        if attempt <= max_snoozes do
          {:snooze, ProactiveCheck.provider_snooze_seconds(retry_after_ms)}
        else
          {:cancel, reason}
        end

      cancel_source_errors? and permanent_source_error?(reason) ->
        {:cancel, reason}

      true ->
        {:error, reason}
    end
  end

  @doc false
  def billing_denied?(:insufficient_credits), do: true

  def billing_denied?({:billing_unavailable, decision}) when is_map(decision),
    do: BillingAvailability.denied?({:billing_unavailable, decision})

  def billing_denied?({:billing_unavailable, code}) when is_binary(code),
    do: BillingAvailability.denied?({:billing_unavailable, %{reason: code}})

  def billing_denied?({:provider_unavailable, code, _retry_after_ms}) when is_binary(code),
    do: BillingAvailability.denied?({:billing_unavailable, %{reason: code}})

  def billing_denied?(_reason), do: false

  defp permanent_provider_error?({:provider_unavailable, reason, nil})
       when reason in @permanent_provider_reasons,
       do: true

  defp permanent_provider_error?({:model_error, "permanent_provider_error"}), do: true
  defp permanent_provider_error?(_reason), do: false

  defp permanent_source_error?(reason) when reason in @permanent_source_reasons, do: true

  defp permanent_source_error?({:member_provider_error, code}) when code in @reconnect_codes,
    do: true

  defp permanent_source_error?({kind, 401})
       when kind in [:member_provider_http, :oauth_provider_http],
       do: true

  defp permanent_source_error?({:missing_oauth, reason}) when is_binary(reason),
    do: permanent_source_error?(reason)

  defp permanent_source_error?(reason) when is_binary(reason),
    do: String.contains?(reason, @reconnect_credential_errors)

  defp permanent_source_error?(_reason), do: false
end
