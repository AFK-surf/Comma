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

  test "ProactiveSourceError unifies Slack and Feishu/Lark reconnect codes, OAuth revocation messages, and ProactiveCheck job dispositions" do
    alias CommaWeb.{ProactiveCheck, ProactiveSourceError}

    # All 5 Feishu/Lark reconnect codes classify as "reconnect" AND cancel permanent source workers.
    for code <- ~w(99991679 99991672 99991663 99991668 99991677) do
      err = {:member_provider_error, code}
      assert ProactiveSourceError.failure_class(err) == "reconnect"
      assert ProactiveSourceError.permanent_source_error?(err)

      assert {:cancel, ^err} =
               ProactivePeriodicRetry.disposition(err, job(1), cancel_source_errors: true)
    end

    # All three OAuth credential failure messages map to reconnect consistently.
    for msg <- [
          "OAuth connection requires reauthorization",
          "OAuth connection is revoked",
          "OAuth connection is missing required scopes"
        ] do
      assert ProactiveSourceError.reconnect_credential_error?(msg)
      assert ProactiveSourceError.failure_class({:missing_oauth, msg}) == "reconnect"
      assert ProactiveSourceError.permanent_source_error?({:missing_oauth, msg})
    end

    # ProactiveCheck.job_error_disposition handles map-form billing denials, permanent LLM errors,
    # and bounded snoozes cleanly without infinite snooze loops.
    for denied <- [
          :insufficient_credits,
          {:billing_unavailable, %{reason: "insufficient_credits"}},
          {:billing_unavailable, "account_inactive"},
          {:provider_unavailable, "account_inactive", 60_000}
        ] do
      assert {:cancel, ^denied} = ProactiveCheck.job_error_disposition(denied, 1)
    end

    for perm <- [
          {:provider_unavailable, "http_401", nil},
          {:provider_unavailable, "quota_exhausted", nil},
          {:provider_unavailable, "subscription_authentication_required", nil}
        ] do
      assert {:cancel, ^perm} = ProactiveCheck.job_error_disposition(perm, 1)
    end

    rate_limited = {:provider_unavailable, "rate_limited", 1_800_000}
    assert {:snooze, 1_800} = ProactiveCheck.job_error_disposition(rate_limited, 1)
    assert {:snooze, 1_800} = ProactiveCheck.job_error_disposition(rate_limited, 6)
    assert {:cancel, ^rate_limited} = ProactiveCheck.job_error_disposition(rate_limited, 7)

    transient = {:model_error, "transport_error"}
    assert {:snooze, _} = ProactiveCheck.job_error_disposition(transient, 1)
    assert {:cancel, ^transient} = ProactiveCheck.job_error_disposition(transient, 7)

    # Cancel error classifiers separate billing denials, provider failures, and source errors,
    # and never treat empty/manual cancel error lists as failures.
    refute ProactiveSourceError.billing_cancel_errors?([])
    refute ProactiveSourceError.provider_cancel_errors?([])
    refute ProactiveSourceError.source_cancel_errors?([])

    billing_err = [
      %{
        "error" =>
          "** (Oban.PerformError) failed with {:cancel, {:provider_unavailable, \"insufficient_credits\", nil}}"
      }
    ]

    assert ProactiveSourceError.billing_cancel_errors?(billing_err)
    refute ProactiveSourceError.provider_cancel_errors?(billing_err)
    refute ProactiveSourceError.source_cancel_errors?(billing_err)

    provider_err = [
      %{
        "error" =>
          "** (Oban.PerformError) failed with {:cancel, {:model_error, \"permanent_provider_error\"}}"
      }
    ]

    assert ProactiveSourceError.provider_cancel_errors?(provider_err)
    refute ProactiveSourceError.billing_cancel_errors?(provider_err)

    transport_err = [
      %{
        "error" =>
          "** (Oban.PerformError) failed with {:error, {:model_error, \"transport_error\"}}"
      }
    ]

    assert ProactiveSourceError.provider_cancel_errors?(transport_err)

    source_err = [
      %{
        "error" =>
          "** (Oban.PerformError) failed with {:cancel, {:member_provider_error, \"missing_scope\"}}"
      }
    ]

    assert ProactiveSourceError.source_cancel_errors?(source_err)
    refute ProactiveSourceError.billing_cancel_errors?(source_err)
    refute ProactiveSourceError.provider_cancel_errors?(source_err)

    # billing_cancel_errors? accepts billing denials and rejects manual/non-billing cancels.
    assert ProactiveSourceError.billing_cancel_errors?([
             %{"error" => "... failed with {:cancel, :insufficient_credits}"}
           ])

    assert ProactiveSourceError.billing_cancel_errors?([
             %{"error" => "... {:billing_unavailable, %{reason: \"account_inactive\"}}"}
           ])

    refute ProactiveSourceError.billing_cancel_errors?([])

    refute ProactiveSourceError.billing_cancel_errors?([
             %{"error" => "... failed with {:cancel, {:provider_unavailable, \"http_401\", nil}}"}
           ])

    for code <- ["model_not_in_plan", "hosted_model_policy_conflict", "pricing_unavailable"] do
      reason = {:billing_unavailable, %{reason: code}}
      errors = [%{"error" => "failed with #{inspect({:cancel, reason})}"}]

      assert ProactiveSourceError.billing_denied?(reason)
      refute ProactiveSourceError.billing_cooldown_denial?(reason)
      refute ProactiveSourceError.billing_cancel_errors?(errors)
      assert ProactiveSourceError.provider_cancel_errors?(errors)
    end
  end

  test "only a funding refusal in a fee control decision starts billing cooldown" do
    exhausted = %BillingCore.FeeControl.Decision{reason: "insufficient_credits"}
    restricted = %BillingCore.FeeControl.Decision{reason: "model_not_in_plan"}

    assert CommaWeb.ProactiveSourceError.billing_cooldown_denial?(
             {:billing_unavailable, exhausted}
           )

    refute CommaWeb.ProactiveSourceError.billing_cooldown_denial?(
             {:billing_unavailable, restricted}
           )
  end
end
