defmodule BridgeForTeams.OrgAutoTopupWorker do
  @moduledoc "Checks a shared pool after settlement and reconciles one in-flight Stripe payment."

  require Logger

  alias BillingCommerce.{PackageCatalog, Subscriptions}
  alias BillingCore.{TeamsAccess, TeamWorkspacePools}
  alias BillingStripe.Payments
  alias BridgeForTeams.{Orgs, OrgTopup}
  alias Ecto.Adapters.SQL

  @task_supervisor BillingCommerce.AutoTopupTaskSupervisor
  @credits_per_cent 10_000
  @retry_after_seconds 300
  # Stripe can delete v1 idempotency keys after 24 hours.
  @max_retry_age_seconds 23 * 60 * 60
  @job_fields """
  id, org_id, idempotency_key, pool_billing_account_id, amount_credits, amount_cents,
  currency, stripe_customer_id, stripe_payment_method_id, stripe_payment_intent_id, status,
  stripe_request_started_at, pack_version
  """

  def notify(org_id, ledger_id) do
    SystemsRuntime.TaskSupervisor.start_child(@task_supervisor, fn ->
      case run(org_id, ledger_id) do
        {:error, _} -> Logger.warning("Organization auto top-up could not complete")
        _ -> :ok
      end
    end)
  end

  def run(org_id, ledger_id), do: check(org_id, "teams:auto-topup:" <> ledger_id)

  @doc """
  Checks the pool once after an admin saves enabled settings, so a pool that is
  already below its threshold is topped up without waiting for the next debit.
  `trigger_id` names the saved settings change. The in-flight index and the live
  balance check let concurrent saves start at most one charge. Returns the job
  this check created, or `nil` when it created none.
  """
  def run_after_settings(org_id, trigger_id) do
    key = "teams:auto-topup:settings:" <> trigger_id

    case check(org_id, key) do
      {:error, _} -> Logger.warning("Organization auto top-up could not complete")
      _ -> :ok
    end

    job_by_key(org_id, key)
  end

  def personal_settings(account_id) do
    case SQL.query!(
           repo(),
           """
           SELECT enabled, threshold_credits, pack_version, monthly_cap_credits, payment_method_id
           FROM billing_auto_topup_settings WHERE billing_account_id = $1
           """,
           [account_id]
         ).rows do
      [[enabled, threshold, pack, cap, method]] ->
        %{
          enabled: enabled,
          threshold_credits: threshold,
          pack_version: pack,
          monthly_cap_credits: cap,
          payment_method_id: method
        }

      [] ->
        %{enabled: false}
    end
  end

  def update_personal_settings(account_id, %{enabled: false}) do
    SQL.query!(
      repo(),
      "UPDATE billing_auto_topup_settings SET enabled = false WHERE billing_account_id = $1",
      [account_id]
    )

    {:ok, personal_settings(account_id)}
  end

  def update_personal_settings(account_id, %{
        enabled: true,
        threshold_credits: threshold,
        pack_version: pack,
        monthly_cap_credits: cap
      })
      when is_integer(threshold) and threshold >= 0 and threshold <= 9_223_372_036_854_775_807 and
             is_integer(cap) and cap > 0 and cap <= 9_223_372_036_854_775_807 and is_binary(pack) do
    with {:ok, version} <-
           PackageCatalog.get_package_version(%{package_code: "comma_credits", version: pack}),
         %{kind: "one_time", grant_period: "permanent", grant_credits: credits}
         when credits <= cap <- version,
         :ok <- PackageCatalog.ensure_issuable(version, SystemsClock.utc_now()),
         {:ok, customer} <- personal_customer(account_id),
         {:ok, %{method: method}} when is_binary(method) <-
           OrgTopup.current_default_card(customer) do
      token = SystemsRuntime.Proc.uuid()

      SQL.query!(
        repo(),
        """
        INSERT INTO billing_auto_topup_settings
          (billing_account_id, enabled, threshold_credits, pack_version,
           monthly_cap_credits, payment_method_id, version_token)
        VALUES ($1, true, $2, $3, $4, $5, $6)
        ON CONFLICT (billing_account_id) DO UPDATE
        SET enabled = true, threshold_credits = EXCLUDED.threshold_credits,
            pack_version = EXCLUDED.pack_version, monthly_cap_credits = EXCLUDED.monthly_cap_credits,
            payment_method_id = EXCLUDED.payment_method_id, version_token = EXCLUDED.version_token
        """,
        [account_id, threshold, pack, cap, method, token]
      )

      if threshold > 0, do: notify_after_personal_settings(account_id, token)
      {:ok, personal_settings(account_id)}
    else
      {:ok, %{method: nil}} -> {:error, :default_payment_method_missing}
      {:error, _} = error -> error
      _ -> {:error, :invalid_auto_topup_settings}
    end
  end

  def update_personal_settings(_, _), do: {:error, :invalid_auto_topup_settings}

  defp notify_after_personal_settings(account_id, token) do
    case notify_personal(account_id, "settings:" <> token) do
      {:error, _} -> Logger.warning("Personal auto top-up could not start after saving settings")
      _ -> :ok
    end
  rescue
    _ -> Logger.warning("Personal auto top-up could not start after saving settings")
  catch
    :exit, _ -> Logger.warning("Personal auto top-up could not start after saving settings")
  end

  def notify_personal(account_id, trigger_id) do
    enabled =
      SQL.query!(
        repo(),
        "SELECT 1 FROM billing_auto_topup_settings WHERE billing_account_id = $1 AND enabled",
        [account_id]
      ).num_rows == 1

    if enabled do
      SystemsRuntime.TaskSupervisor.start_child(@task_supervisor, fn ->
        case run_personal(account_id, trigger_id) do
          {:error, _} -> Logger.warning("Personal auto top-up could not complete")
          _ -> :ok
        end
      end)
    end
  end

  def run_personal(account_id, trigger_id) do
    key = "comma:auto-topup:" <> account_id <> ":" <> trigger_id

    with {:ok, job} <- claim_personal(account_id, key) do
      resume_unsettled(nil, job)
    else
      :not_claimed -> :ok
    end
  end

  defp personal_customer(account_id) do
    case SQL.query!(
           repo(),
           """
           SELECT c.provider_customer_id FROM billing_accounts a
           JOIN billing_provider_customers c ON c.billing_account_id = a.id
           WHERE a.id = $1 AND a.surface = 'comma' AND a.product_owner_type = 'workspace'
             AND a.status = 'active' AND c.provider = 'stripe' AND c.provider_context = 'default'
             AND c.status = 'active'
           """,
           [account_id]
         ).rows do
      [[customer]] -> {:ok, customer}
      [] -> {:error, :stripe_customer_not_found}
    end
  end

  defp claim_personal(account_id, key) do
    id = "pat_" <> SystemsRuntime.Proc.uuid()
    now = SystemsClock.utc_now()

    case SQL.query!(
           repo(),
           """
           INSERT INTO org_auto_topup_jobs
             (id, pool_billing_account_id, idempotency_key, pack_version, amount_credits, amount_cents,
              status, stripe_customer_id, stripe_payment_method_id, inserted_at, updated_at)
           SELECT $2, s.billing_account_id, $3, s.pack_version, v.grant_credits, v.amount_minor,
                  'processing', c.provider_customer_id, s.payment_method_id, $4, $4
           FROM billing_auto_topup_settings s
           JOIN billing_package_versions v ON v.package_code = 'comma_credits' AND v.version = s.pack_version
           JOIN billing_accounts a ON a.id = s.billing_account_id
           JOIN billing_provider_customers c ON c.billing_account_id = a.id
             AND c.provider = 'stripe' AND c.provider_context = 'default' AND c.status = 'active'
           WHERE a.id = $1 AND a.surface = 'comma' AND a.product_owner_type = 'workspace'
             AND a.status = 'active' AND s.enabled
             AND (
               SELECT COALESCE(SUM(GREATEST(g.remaining_credits - g.held_credits, 0)), 0)
               FROM credit_grants g
               WHERE g.billing_account_id = a.id AND g.status = 'active' AND g.valid_from <= $4
                 AND (g.expires_at IS NULL OR g.expires_at > $4)
             ) < s.threshold_credits
             AND v.kind = 'one_time' AND v.grant_period = 'permanent' AND v.currency = 'usd'
             AND v.status = 'active' AND v.effective_at <= $4
             AND (v.expires_at IS NULL OR v.expires_at > $4)
           ON CONFLICT DO NOTHING
           RETURNING
           """ <> @job_fields,
           [account_id, id, key, now]
         ).rows do
      [row] -> {:ok, job(row)}
      [] -> :not_claimed
    end
  end

  defp check(org_id, key) do
    with {:ok, job} <- claim(org_id, key),
         {:ok, org} <- Orgs.get_org(org_id),
         :ok <- check_live_settings(org, job) do
      pay(org, job)
    else
      {:skip, job, reason} -> skip(job, reason)
      :not_claimed -> :ok
      {:error, _} = error -> error
    end
  end

  @doc "Reconcile one aged processing job per cycle scheduler tick."
  def recover do
    supervisor = @task_supervisor

    if SystemsRuntime.Proc.whereis(supervisor) do
      SystemsRuntime.TaskSupervisor.start_child(supervisor, &recover_one/0)
    end
  end

  @doc false
  def recover_one do
    with {:ok, job} <- claim_recovery() do
      recover_job(job)
    else
      :not_claimed -> :ok
    end
  end

  defp recover_job(%{org_id: nil} = job), do: resume(nil, job)

  defp recover_job(job) do
    with {:ok, org} <- Orgs.get_org(job.org_id), do: resume(org, job)
  end

  defp claim_recovery do
    now = SystemsClock.utc_now()
    stale = DateTime.add(now, -@retry_after_seconds, :second)
    earliest_retry = DateTime.add(now, -@max_retry_age_seconds, :second)

    case SQL.query!(
           repo(),
           """
           UPDATE org_auto_topup_jobs SET updated_at = $1
           WHERE id = (
             SELECT j.id FROM org_auto_topup_jobs j
             LEFT JOIN team_workspace_pools p ON p.org_id = j.org_id
             LEFT JOIN billing_accounts a ON a.id = p.org_billing_account_id
             WHERE j.status = 'processing' AND j.updated_at <= $2
               AND (j.stripe_payment_intent_id IS NOT NULL OR j.stripe_request_started_at IS NULL
                    OR j.stripe_request_started_at >= $3)
               AND (j.org_id IS NULL OR a.id IS NOT NULL)
               AND NOT (
                 COALESCE(a.teams_self_serve, false) AND #{TeamsAccess.self_serve_seat_price_sql()}
                 AND j.stripe_request_started_at IS NOT NULL
                 AND j.stripe_payment_intent_id IS NULL
                 AND j.failure_code IS NOT DISTINCT FROM 'stripe_outcome_unknown'
               )
             ORDER BY j.updated_at, j.id LIMIT 1 FOR UPDATE OF j SKIP LOCKED
           )
           RETURNING
           """ <> @job_fields,
           [now, stale, earliest_retry]
         ).rows do
      [row] -> {:ok, job(row)}
      [] -> :not_claimed
    end
  end

  defp resume(org, %{pi: pi} = job) when is_binary(pi) do
    with {:ok, intent} <- OrgTopup.stripe(:retrieve_payment_intent, [pi, %{}]) do
      apply_intent_result(org, job, intent)
    end
  end

  defp resume(nil, job), do: resume_unsettled(nil, job)

  defp resume(org, job) do
    case TeamsAccess.self_serve_seat_price_synced?(org.billing_account_id) do
      {:ok, true} when is_nil(job.started_at) -> skip_unsent_self_serve(job)
      {:ok, true} -> unknown_outcome(job)
      {:ok, false} -> resume_unsettled(org, job)
      error -> error
    end
  end

  defp resume_unsettled(org, job) do
    case check_live_settings(org, job) do
      :ok -> pay(org, job)
      {:skip, _, reason} when is_nil(job.started_at) -> skip(job, reason)
      {:skip, _, _} -> unknown_outcome(job)
    end
  end

  @public_fields """
  id, amount_credits, amount_cents, currency, status, failure_code,
  triggered_balance_credits, inserted_at, updated_at
  """

  def recent(org_id) do
    SQL.query!(
      repo(),
      "SELECT " <>
        @public_fields <>
        " FROM org_auto_topup_jobs WHERE org_id = $1 ORDER BY inserted_at DESC, id DESC LIMIT 20",
      [org_id]
    ).rows
    |> Enum.map(&public_job/1)
  end

  defp job_by_key(org_id, key) do
    SQL.query!(
      repo(),
      "SELECT " <>
        @public_fields <> " FROM org_auto_topup_jobs WHERE org_id = $1 AND idempotency_key = $2",
      [org_id, key]
    ).rows
    |> Enum.map(&public_job/1)
    |> List.first()
  end

  defp public_job([id, credits, cents, currency, status, code, balance, inserted_at, updated_at]),
    do: %{
      id: id,
      amount_credits: credits,
      amount_cents: cents,
      currency: currency,
      status: status,
      failure_code: code,
      triggered_balance_credits: balance,
      inserted_at: inserted_at,
      updated_at: updated_at
    }

  defp claim(org_id, key) do
    id = "oat_" <> SystemsRuntime.Proc.uuid()
    now = SystemsClock.utc_now()

    case SQL.query!(
           repo(),
           """
           INSERT INTO org_auto_topup_jobs
             (id, org_id, pool_billing_account_id, idempotency_key, amount_credits, amount_cents,
              status, stripe_customer_id, stripe_payment_method_id, inserted_at, updated_at)
           SELECT $2, p.org_id, p.pool_billing_account_id, $3, p.auto_topup_amount_credits,
                  p.auto_topup_amount_credits / $4::bigint, 'processing', c.provider_customer_id,
                  p.stripe_default_payment_method_id, $5, $5
           FROM team_workspace_pools p
           JOIN billing_provider_customers c ON c.billing_account_id = p.org_billing_account_id
             AND c.provider = 'stripe' AND c.provider_context = 'default' AND c.status = 'active'
           JOIN billing_accounts a ON a.id = p.org_billing_account_id
           JOIN credit_balances b ON b.billing_account_id = p.pool_billing_account_id
           WHERE p.org_id = $1 AND NOT (a.teams_self_serve AND #{TeamsAccess.self_serve_seat_price_sql()})
             AND p.auto_topup_enabled AND p.stripe_default_payment_method_id IS NOT NULL
             AND p.auto_topup_amount_credits >= $4 AND b.balance_credits < p.auto_topup_threshold_credits
           ON CONFLICT DO NOTHING
           RETURNING
           """ <> @job_fields,
           [org_id, id, key, @credits_per_cent, now]
         ).rows do
      [row] -> {:ok, job(row)}
      [] -> :not_claimed
    end
  end

  defp check_live_settings(nil, job) do
    now = SystemsClock.utc_now()
    start = DateTime.new!(Date.new!(now.year, now.month, 1), ~T[00:00:00])
    next = DateTime.shift(start, month: 1)

    case SQL.query!(
           repo(),
           """
           SELECT s.enabled, s.payment_method_id, s.pack_version, s.threshold_credits,
                  s.monthly_cap_credits,
                  (SELECT COALESCE(SUM(amount_credits), 0)::bigint FROM org_auto_topup_jobs
                   WHERE org_id IS NULL AND pool_billing_account_id = s.billing_account_id
                     AND status = 'succeeded' AND updated_at >= $2 AND updated_at < $3)
           FROM billing_auto_topup_settings s WHERE s.billing_account_id = $1
           """,
           [job.pool_id, start, next]
         ).rows do
      [[true, method, pack, threshold, cap, spent]]
      when method == job.method and pack == job.pack_version ->
        balance = TeamWorkspacePools.pool_balance_at(repo(), SQL, job.pool_id, now)

        SQL.query!(
          repo(),
          "UPDATE org_auto_topup_jobs SET triggered_balance_credits = $2 WHERE id = $1",
          [job.id, balance]
        )

        cond do
          balance >= threshold ->
            {:skip, job, "balance_above_threshold"}

          spent + job.credits > cap ->
            {:skip, job, "monthly_cap_reached"}

          personal_customer(job.pool_id) != {:ok, job.customer} ->
            {:skip, job, "settings_changed"}

          true ->
            :ok
        end

      _ ->
        {:skip, job, "settings_changed"}
    end
  end

  defp check_live_settings(org, job) do
    now = SystemsClock.utc_now()
    balance = TeamWorkspacePools.pool_balance_at(repo(), SQL, job.pool_id, now)
    start = DateTime.new!(Date.new!(now.year, now.month, 1), ~T[00:00:00])
    next = DateTime.shift(start, month: 1)

    [[enabled, method, threshold, amount, cap, spent, customer]] =
      SQL.query!(
        repo(),
        """
        SELECT p.auto_topup_enabled, p.stripe_default_payment_method_id,
               p.auto_topup_threshold_credits, p.auto_topup_amount_credits,
               p.auto_topup_monthly_cap_credits,
               (SELECT COALESCE(SUM(amount_credits), 0)::bigint FROM org_auto_topup_jobs
                WHERE org_id = p.org_id AND status = 'succeeded' AND updated_at >= $2 AND updated_at < $3),
               c.provider_customer_id
        FROM team_workspace_pools p
        LEFT JOIN billing_provider_customers c ON c.billing_account_id = $4
          AND c.provider = 'stripe' AND c.provider_context = 'default' AND c.status = 'active'
        WHERE p.org_id = $1
        """,
        [org.id, start, next, org.billing_account_id]
      ).rows

    SQL.query!(
      repo(),
      "UPDATE org_auto_topup_jobs SET triggered_balance_credits = $2 WHERE id = $1",
      [job.id, balance]
    )

    cond do
      not enabled or method != job.method or amount != job.credits or customer != job.customer ->
        {:skip, job, "settings_changed"}

      is_nil(threshold) or balance >= threshold ->
        {:skip, job, "balance_above_threshold"}

      is_nil(cap) or spent + job.credits > cap ->
        {:skip, job, "monthly_cap_reached"}

      true ->
        :ok
    end
  end

  defp pay(nil, job), do: check_card_and_pay(nil, job)

  defp pay(org, job) do
    case TeamsAccess.self_serve_seat_price_synced?(org.billing_account_id) do
      {:ok, true} when is_nil(job.started_at) -> skip_unsent_self_serve(job)
      {:ok, true} -> unknown_outcome(job)
      {:ok, false} -> check_card_and_pay(org, job)
      error -> error
    end
  end

  defp check_card_and_pay(org, job) do
    case OrgTopup.current_default_card(job.customer) do
      {:ok, %{method: method}} when method == job.method ->
        if start_request(job), do: request_payment(org, job), else: :ok

      {:ok, _} when is_nil(job.started_at) ->
        fail_and_notify(org, job, nil, "payment_method_changed")

      {:ok, _} ->
        unknown_outcome(job)

      {:error, _} = error ->
        error
    end
  end

  defp start_request(%{org_id: nil} = job) do
    now = SystemsClock.utc_now()
    earliest_retry = DateTime.add(now, -@max_retry_age_seconds, :second)

    SQL.query!(
      repo(),
      """
      UPDATE org_auto_topup_jobs j
      SET stripe_request_started_at = COALESCE(j.stripe_request_started_at, $2), updated_at = $2
      FROM billing_auto_topup_settings s
      JOIN billing_accounts a ON a.id = s.billing_account_id AND a.status = 'active'
      JOIN billing_provider_customers c ON c.billing_account_id = a.id
        AND c.provider = 'stripe' AND c.provider_context = 'default' AND c.status = 'active'
      WHERE j.id = $1 AND j.org_id IS NULL AND j.status = 'processing'
        AND j.stripe_payment_intent_id IS NULL
        AND (j.stripe_request_started_at IS NULL OR j.stripe_request_started_at >= $3)
        AND s.billing_account_id = j.pool_billing_account_id AND s.enabled
        AND s.payment_method_id = j.stripe_payment_method_id AND s.pack_version = j.pack_version
        AND c.provider_customer_id = j.stripe_customer_id
      """,
      [job.id, now, earliest_retry]
    ).num_rows == 1
  end

  defp start_request(job) do
    now = SystemsClock.utc_now()
    earliest_retry = DateTime.add(now, -@max_retry_age_seconds, :second)

    SQL.query!(
      repo(),
      """
      UPDATE org_auto_topup_jobs j
      SET stripe_request_started_at = COALESCE(j.stripe_request_started_at, $2), updated_at = $2
      FROM team_workspace_pools p
      JOIN billing_accounts a ON a.id = p.org_billing_account_id
      WHERE j.id = $1 AND NOT (a.teams_self_serve AND #{TeamsAccess.self_serve_seat_price_sql()}) AND j.status = 'processing' AND j.stripe_payment_intent_id IS NULL
        AND (j.stripe_request_started_at IS NULL OR j.stripe_request_started_at >= $3)
        AND p.org_id = j.org_id AND p.auto_topup_enabled
        AND p.stripe_default_payment_method_id = j.stripe_payment_method_id
        AND p.auto_topup_amount_credits = j.amount_credits
      """,
      [job.id, now, earliest_retry]
    ).num_rows == 1
  end

  defp request_payment(org, job) do
    metadata = org |> payment_metadata(job) |> Map.put("auto_topup_job_id", job.id)

    params = %{
      amount: job.cents,
      currency: job.currency,
      customer: job.customer,
      payment_method: job.method,
      payment_method_types: ["card"],
      off_session: true,
      confirm: true,
      metadata: metadata
    }

    case OrgTopup.stripe(:create_payment_intent, [params], idempotency_key: job.key) do
      {:ok, intent} ->
        apply_intent_result(org, job, intent)

      {:error, %{source: :stripe, code: :card_error, extra: extra}} ->
        code = normalize_failure(extra[:card_code])
        pi = get_in(extra, [:raw_error, "payment_intent", "id"])
        fail_and_notify(org, job, pi, code)

      {:error, reason}
      when reason in [:card_declined, :authentication_required, :stripe_not_configured] ->
        fail_and_notify(org, job, nil, normalize_failure(reason))

      {:error, _reason} ->
        unknown_outcome(job)
    end
  end

  defp payment_metadata(nil, job) do
    %{"surface" => "comma", "kind" => "personal_auto_topup", "billing_account_id" => job.pool_id}
  end

  defp payment_metadata(org, _job), do: OrgTopup.metadata(org, "org_auto_topup")

  defp apply_intent_result(org, job, %{"id" => pi, "status" => "succeeded"}) do
    record_intent(job, pi)

    with {:ok, payment} <- Payments.intent(pi),
         {:ok, _} <- succeed(org, job, payment, nil) do
      :ok
    end
  end

  defp apply_intent_result(_org, job, %{"id" => pi, "status" => "processing"}),
    do: record_intent(job, pi)

  defp apply_intent_result(org, job, %{"id" => pi, "status" => status} = intent)
       when status in ~w(requires_payment_method requires_action canceled),
       do: fail_and_notify(org, job, pi, failure_code(intent))

  defp apply_intent_result(_org, job, _intent), do: unknown_outcome(job)

  defp unknown_outcome(job) do
    # A timeout can happen after Stripe accepts the charge. Keep the reservation
    # while a webhook or a retry of the same Stripe request settles the outcome.
    SQL.query!(
      repo(),
      "UPDATE org_auto_topup_jobs SET failure_code = 'stripe_outcome_unknown' WHERE id = $1 AND status = 'processing'",
      [job.id]
    )

    {:error, :stripe_outcome_unknown}
  end

  def prepare_event(org, type, intent, event_id) do
    job_id = get_in(intent, ["metadata", "auto_topup_job_id"])

    case SQL.query!(
           repo(),
           "SELECT " <> @job_fields <> " FROM org_auto_topup_jobs WHERE id = $1 AND org_id = $2",
           [job_id, org.id]
         ).rows do
      [row] -> prepare_job_event(org, job(row), type, intent, event_id)
      [] -> {:error, :org_auto_topup_job_missing}
    end
  end

  def prepare_personal_event(type, intent, event_id) do
    with %{"auto_topup_job_id" => id, "billing_account_id" => account_id}
         when is_binary(id) and is_binary(account_id) <- intent["metadata"],
         [row] <-
           SQL.query!(
             repo(),
             "SELECT " <>
               @job_fields <>
               " FROM org_auto_topup_jobs WHERE id = $1 AND pool_billing_account_id = $2 AND org_id IS NULL",
             [id, account_id]
           ).rows do
      prepare_job_event(nil, job(row), type, intent, event_id)
    else
      _ -> {:error, :personal_auto_topup_job_missing}
    end
  end

  defp prepare_job_event(org, job, type, intent, event_id) do
    case intent do
      %{"id" => pi, "customer" => customer, "amount" => cents, "currency" => currency}
      when is_binary(pi) and customer == job.customer and cents == job.cents and
             currency == job.currency ->
        case type do
          "payment_intent.succeeded" ->
            with {:ok, payment} <- Payments.intent(pi) do
              {:ok, fn -> succeed(org, job, payment, event_id) end}
            end

          "payment_intent.payment_failed" ->
            {:ok, fn -> fail(org, job, pi, failure_code(intent)) end}
        end

      _ ->
        {:error, :org_auto_topup_payment_mismatch}
    end
  end

  defp succeed(
         org,
         job,
         %{amount: cents, currency: currency, customer_id: customer} = payment,
         event_id
       )
       when cents == job.cents and currency == job.currency and customer == job.customer do
    pi = payment.payment_intent_id

    transaction(fn ->
      current = lock_job(job.id)

      cond do
        current.status == "succeeded" and current.pi == pi ->
          {:ok, %{idempotent: true}}

        current.status == "skipped" or (current.pi && current.pi != pi) ->
          {:error, :org_auto_topup_payment_mismatch}

        true ->
          with {:ok, grant} <-
                 issue(org, job, payment, event_id) do
            finish(job, "succeeded", pi, nil)
            {:ok, grant}
          end
      end
    end)
  end

  defp succeed(_org, _job, _payment, _event_id), do: {:error, :org_auto_topup_payment_mismatch}

  defp issue(nil, job, payment, event_id) do
    case SQL.query!(
           repo(),
           "SELECT product_owner_id FROM billing_accounts WHERE id = $1 AND surface = 'comma' AND product_owner_type = 'workspace'",
           [job.pool_id]
         ).rows do
      [[owner_id]] ->
        pi = payment.payment_intent_id

        with {:ok, result} <-
               Subscriptions.issue_one_time_purchase(%{
                 billing_account_id: job.pool_id,
                 surface: "comma",
                 product_owner_type: "workspace",
                 product_owner_id: owner_id,
                 package_code: "comma_credits",
                 package_version: job.pack_version,
                 source_type: "top_up",
                 source_id: job.id,
                 source_event_id: event_id || pi,
                 idempotency_key: job.key,
                 provider_payment_intent_id: pi,
                 valid_from: payment.paid_at
               }),
             :ok <- Payments.compensate_initial(payment, event_id || pi) do
          {:ok, result}
        end

      [] ->
        {:error, :personal_auto_topup_account_missing}
    end
  end

  defp issue(org, job, payment, event_id),
    do:
      OrgTopup.issue(org, "automatic", payment.payment_intent_id, job.credits, payment, event_id)

  defp fail_and_notify(org, job, pi, code) do
    case fail(org, job, pi, code) do
      {:ok, %{after_commit_dispatch: dispatch}} -> after_commit(dispatch)
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  defp fail(org, job, pi, code) do
    transaction(fn ->
      current = lock_job(job.id)

      if current.status in ["pending", "processing"] and (is_nil(current.pi) or current.pi == pi) do
        finish(job, "failed", pi, code)

        pause_after_failure(org, job, code)
      else
        {:ok, %{ignored: true}}
      end
    end)
  end

  defp pause_after_failure(nil, job, _code) do
    SQL.query!(
      repo(),
      """
      UPDATE billing_auto_topup_settings SET enabled = false
      WHERE billing_account_id = $1 AND payment_method_id = $2 AND pack_version = $3
      """,
      [job.pool_id, job.method, job.pack_version]
    )

    {:ok, %{}}
  end

  defp pause_after_failure(org, _job, code) do
    SQL.query!(
      repo(),
      """
      UPDATE team_workspace_pools SET auto_topup_enabled = false,
        auto_topup_paused_reason = $2, auto_topup_paused_at = $3, updated_at = $3
      WHERE org_id = $1
      """,
      [org.id, code, SystemsClock.utc_now()]
    )

    {:ok, %{after_commit_dispatch: %{kind: :org_auto_topup_failed, org_id: org.id, code: code}}}
  end

  def after_commit(dispatch) do
    case SystemsRuntime.get_env(:bridge_for_teams_core, :org_auto_topup_failure_hook) do
      nil -> :ok
      {module, function} -> apply(module, function, [dispatch.org_id, dispatch.code])
      hook -> hook.notify(dispatch.org_id, dispatch.code)
    end
  rescue
    _ -> Logger.warning("Organization auto top-up failure alert failed")
  catch
    _, _ -> Logger.warning("Organization auto top-up failure alert failed")
  end

  defp skip_unsent_self_serve(job) do
    SQL.query!(
      repo(),
      """
      UPDATE org_auto_topup_jobs
      SET status = 'skipped', failure_code = 'teams_self_serve_account', updated_at = $2
      WHERE id = $1 AND status = 'processing' AND stripe_request_started_at IS NULL
        AND stripe_payment_intent_id IS NULL
      """,
      [job.id, SystemsClock.utc_now()]
    )

    :ok
  end

  defp skip(job, reason) do
    finish(job, "skipped", nil, reason)
    :ok
  end

  defp record_intent(job, pi) do
    SQL.query!(
      repo(),
      """
      UPDATE org_auto_topup_jobs SET stripe_payment_intent_id = $2, updated_at = $3
      WHERE id = $1 AND status = 'processing' AND stripe_payment_intent_id IS NULL
      """,
      [job.id, pi, SystemsClock.utc_now()]
    )

    :ok
  end

  defp finish(job, status, pi, code) do
    SQL.query!(
      repo(),
      """
      UPDATE org_auto_topup_jobs SET status = $2,
        stripe_payment_intent_id = COALESCE($3, stripe_payment_intent_id),
        failure_code = $4, failure_message = $5, updated_at = $6
      WHERE id = $1
      """,
      [job.id, status, pi, code, failure_message(code), SystemsClock.utc_now()]
    )
  end

  defp lock_job(id) do
    [row] =
      SQL.query!(
        repo(),
        "SELECT " <> @job_fields <> " FROM org_auto_topup_jobs WHERE id = $1 FOR UPDATE",
        [id]
      ).rows

    job(row)
  end

  defp job([
         id,
         org_id,
         key,
         pool_id,
         credits,
         cents,
         currency,
         customer,
         method,
         pi,
         status,
         started_at,
         pack_version
       ]) do
    %{
      id: id,
      org_id: org_id,
      key: key,
      pool_id: pool_id,
      credits: credits,
      cents: cents,
      currency: currency,
      customer: customer,
      method: method,
      pi: pi,
      status: status,
      started_at: started_at,
      pack_version: pack_version
    }
  end

  defp failure_code(intent) do
    case intent do
      %{"status" => "requires_action"} -> "authentication_required"
      _ -> normalize_failure(get_in(intent, ["last_payment_error", "code"]))
    end
  end

  defp normalize_failure(code) when is_atom(code), do: normalize_failure(Atom.to_string(code))

  defp normalize_failure(code)
       when code in ~w(authentication_required card_declined expired_card stripe_not_configured),
       do: code

  defp normalize_failure(_), do: "payment_failed"

  defp failure_message("authentication_required"), do: "The card requires authentication."
  defp failure_message("card_declined"), do: "The card was declined."
  defp failure_message("expired_card"), do: "The card has expired."
  defp failure_message("payment_method_changed"), do: "The default payment method changed."
  defp failure_message("payment_failed"), do: "Stripe could not charge the card."
  defp failure_message(_), do: nil

  defp transaction(fun) do
    repo = repo()

    case repo.transaction(fn ->
           case fun.() do
             {:ok, value} -> value
             {:error, reason} -> repo.rollback(reason)
           end
         end) do
      {:ok, result} -> {:ok, result}
      {:error, _} = error -> error
    end
  end

  defp repo, do: SystemsRuntime.fetch_env!(:billing_commerce, :repo)
end
