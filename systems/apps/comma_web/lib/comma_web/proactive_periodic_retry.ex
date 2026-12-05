defmodule CommaWeb.ProactivePeriodicRetry do
  @moduledoc """
  Shared Oban failure disposition and backoff policy for periodic proactive
  background workers (`MemberPortrait`, `MemberGlossary`, `OpenThreads`,
  `ProactiveWebRadar`).
  """

  alias CommaWeb.{ProactiveCheck, ProactiveSourceError}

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

      ProactiveSourceError.permanent_provider_error?(reason) ->
        {:cancel, reason}

      match?({:provider_unavailable, _, _}, reason) ->
        {:provider_unavailable, _provider_reason, retry_after_ms} = reason

        if attempt <= max_snoozes do
          {:snooze, ProactiveCheck.provider_snooze_seconds(retry_after_ms)}
        else
          {:cancel, reason}
        end

      cancel_source_errors? and ProactiveSourceError.permanent_source_error?(reason) ->
        {:cancel, reason}

      true ->
        {:error, reason}
    end
  end

  @doc false
  defdelegate billing_denied?(reason), to: ProactiveSourceError
end
