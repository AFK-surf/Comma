defmodule CommaWeb.ProactivePeriodicRetryTest do
  use ExUnit.Case, async: true

  alias CommaWeb.ProactivePeriodicRetry

  defp job(attempt), do: %Oban.Job{attempt: attempt}

  test "backoff spaces transient retries across hours before discard" do
    assert ProactivePeriodicRetry.backoff(job(1)) == 15 * 60
    assert ProactivePeriodicRetry.backoff(job(2)) == 2 * 60 * 60
    assert ProactivePeriodicRetry.backoff(job(3)) == 3 * 60 * 60
    assert ProactivePeriodicRetry.backoff(%Oban.Job{attempt: nil}) == 15 * 60
  end

  test "cancels explicit billing denials including map-form provider_unavailable" do
    for reason <- [
          :insufficient_credits,
          {:billing_unavailable, %{reason: "insufficient_credits"}},
          {:billing_unavailable, "account_inactive"},
          {:provider_unavailable, "insufficient_credits", nil},
          {:provider_unavailable, "account_inactive", 120_000}
        ] do
      assert {:cancel, ^reason} = ProactivePeriodicRetry.disposition(reason, job(1))
    end

    # Transient billing infrastructure error stays retryable.
    infra = {:billing_unavailable, %{reason: "fee_control_error"}}
    assert {:error, ^infra} = ProactivePeriodicRetry.disposition(infra, job(1))
  end

  test "cancels permanent account/model provider errors without burning retries" do
    for reason <- [
          {:provider_unavailable, "http_401", nil},
          {:provider_unavailable, "http_402", nil},
          {:provider_unavailable, "http_403", nil},
          {:provider_unavailable, "http_404", nil},
          {:provider_unavailable, "provider_quota_exhausted", nil},
          {:provider_unavailable, "subscription_authentication_required", nil},
          {:provider_unavailable, "quota_exhausted", nil},
          {:model_error, "permanent_provider_error"}
        ] do
      assert {:cancel, ^reason} = ProactivePeriodicRetry.disposition(reason, job(1))
    end
  end

  test "snoozes temporary provider unavailability up to max_snoozes then cancels" do
    rate_limited = {:provider_unavailable, "rate_limited", 2_700_000}
    assert {:snooze, 2_700} = ProactivePeriodicRetry.disposition(rate_limited, job(1))
    assert {:snooze, 2_700} = ProactivePeriodicRetry.disposition(rate_limited, job(3))
    assert {:cancel, ^rate_limited} = ProactivePeriodicRetry.disposition(rate_limited, job(4))

    cooling = {:provider_unavailable, "subscription_accounts_unavailable", nil}
    assert {:snooze, 3_600} = ProactivePeriodicRetry.disposition(cooling, job(1), max_snoozes: 2)
    assert {:snooze, 3_600} = ProactivePeriodicRetry.disposition(cooling, job(2), max_snoozes: 2)

    assert {:cancel, ^cooling} =
             ProactivePeriodicRetry.disposition(cooling, job(3), max_snoozes: 2)

    quota_reset = {:provider_unavailable, "quota_exhausted", 900_000}
    assert {:snooze, 900} = ProactivePeriodicRetry.disposition(quota_reset, job(1))
  end

  test "cancels permanent source/OAuth identity errors when cancel_source_errors is enabled" do
    assert :ok =
             ProactivePeriodicRetry.disposition(:member_source_changed, job(1),
               cancel_source_errors: true
             )

    for reason <- [
          :member_identity_unavailable,
          :member_identity_or_source_unavailable,
          :member_source_identity_mismatch,
          :member_source_unsupported,
          :missing_oauth,
          :reauthorization_required,
          {:missing_oauth, "OAuth connection requires reauthorization"},
          {:member_provider_error, "missing_scope"},
          {:member_provider_error, "token_revoked"},
          {:oauth_provider_http, 401},
          {:member_provider_http, 401},
          "OAuth grant is revoked"
        ] do
      assert {:cancel, ^reason} =
               ProactivePeriodicRetry.disposition(reason, job(1), cancel_source_errors: true)
    end

    # Transient source or model failures retain Oban retries.
    for reason <- [
          :oauth_provider_unavailable,
          :member_read_deadline,
          {:model_error, "retryable_provider_error"},
          {:model_error, "transport_error"}
        ] do
      assert {:error, ^reason} =
               ProactivePeriodicRetry.disposition(reason, job(1), cancel_source_errors: true)
    end
  end
end
