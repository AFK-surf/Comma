defmodule CommaWeb.ProactiveCheck do
  @moduledoc """
  The proactive consumer of the member source item pool. It reads items that
  arrived or changed, groups them into matters, reads each matter's current
  state, and screens each matter once: the screening is the only place that
  decides whether a matter interrupts the owner. A matter it decides to
  interrupt goes to the Router in the Home conversation, which writes and
  sends the reminder.

  The pool owns what arrived. The Home Conversation owns reminder state and
  the automatic message budget. This consumer records its outcome on each
  item it judged.
  """
  use Oban.Worker,
    queue: :comma_external,
    max_attempts: 3,
    unique: [period: :infinity, fields: [:worker, :args], states: :incomplete]

  require Logger
  import Ecto.Query, only: [from: 2]
  alias Comma.{MemberSourceItems, Repo}
  alias Comma.Data.{MemberSourceItem, MemberSourceState, RecommendationProfile}

  alias CommaWeb.{
    HomeMail,
    ProactiveAttentionSource,
    ProactiveDirectHome,
    ProactiveMatters,
    ProactiveNotebook,
    ProactiveOtpFastPath,
    ProactiveOwnerContext,
    ProactiveRoutine,
    ProactiveSourceError,
    ProactiveTrust,
    ProactiveUnreadFallback
  }

  alias CommaWeb.RecommendationRenderer
  alias CommaWeb.RecommendationRuntime
  alias SalixIM.{ConversationServer, Conversations, MailInteraction}

  # One check reads at most this many pending items; later items wait for
  # the next run.
  @judged_limit 24
  # Each matter is screened in its own model call, a few at once: one call
  # that reasons over a whole batch outlasts the timeout.
  @screen_concurrency 8
  @judge_timeout_ms 45_000
  # Link and full-mail reads before the screening, for the newest matters.
  @evidence_limit 16
  # One check hands over at most this many matters, earliest due first.
  @handoffs_per_check 3
  # Bounded live re-check of GitHub/Slack links right before routing a matter.
  @recheck_timeout_ms 4_000
  @history_bytes 2_400
  @history_window_ms 6 * 60 * 60 * 1000
  # Items a failed judgment returned wait at most this long behind new
  # arrivals once their backoff passed.
  @retry_after_ms 60 * 60 * 1000
  @failure_backoff_ms 15 * 60 * 1000
  @failure_backoff_max_ms 6 * 60 * 60 * 1000
  @provider_snooze_min_s 15 * 60
  @provider_snooze_default_s 60 * 60
  @provider_snooze_max_s 6 * 60 * 60
  @max_provider_snoozes 6
  # Stepped cooldown after consecutive billing-denied cancels (`:insufficient_credits`
  # or denied billing status): 2h -> 6h -> 20h. The cap stays strictly below
  # Comma.Oban's 86_400s Pruner max_age (4h margin) so the latest cancelled job
  # carrying `meta["billing_streak"]` survives until the next probe.
  # Provider/model failure cancels or discards keep a flat 2h cooldown.
  @billing_cooldown_short_s 2 * 60 * 60
  @billing_cooldown_medium_s 6 * 60 * 60
  @billing_cooldown_long_s 20 * 60 * 60
  @billing_cooldown_lookback_s 24 * 60 * 60
  @billing_cooldown_scan_limit 50
  @billing_streak_cap 100
  @provider_cancel_cooldown_s 2 * 60 * 60
  # The judgment sees the owner's latest Home matters, so a later notice about
  # the same matter is judged with what happened to the earlier one.
  @matters_limit 20
  @matters_days 60

  # The level the Home value and the notebook keep for each decision.
  @urgency %{
    "interrupt" => "high",
    "ask" => "ask",
    "signal" => "normal",
    "briefing" => "normal",
    "resolved" => "low"
  }

  # A matter handed over recently is not handed over again for the same
  # evidence: a later copy needs a higher level, a nearer due time or newly
  # reserve-eligible cost. A handled matter stays handled for longer.
  @repeat_ms 24 * 60 * 60 * 1000
  @handled_repeat_ms 7 * 24 * 60 * 60 * 1000
  @cross_mailbox_dedup_ms 10 * 60 * 1000
  @prep_min_lead_ms 5 * 60 * 1000
  @wakeup_safety_margin_ms 2_000
  @wakeup_min_delay_ms 5_000
  @execution_lock_ttl_ms 195_000
  @execution_snooze_s 5
  @levels_by_rank ~w(low normal ask high critical)
  @started_calendar_veto_reason "Calendar event has already started."
  @routine_calendar_reminder_veto_reason "Automated calendar reminder email; pre-meeting prep handles upcoming meetings."
  @slack_veto_reasons %{
    other_users: "Watched-channel Slack message addressed to other user(s).",
    other_thread: "Watched-channel Slack thread reply belongs to other participant(s).",
    unaddressed_group:
      "Watched-channel Slack message does not address this member and shows no urgent owner obligation."
  }

  def enqueue(profile_id, opts \\ []) when is_binary(profile_id) and is_list(opts) do
    bypass_billing? = Keyword.get(opts, :bypass_billing_cooldown, false) == true

    cond do
      not bypass_billing? and billing_cooldown_active?(profile_id) ->
        {:ok, :billing_cooldown}

      provider_cooldown_active?(profile_id) ->
        {:ok, :provider_cooldown}

      true ->
        %{"profile_id" => profile_id} |> new() |> then(&Oban.insert(Comma.Oban, &1))
    end
  end

  @doc false
  def billing_cooldown_active?(profile_id, now \\ SystemsClock.utc_now())
      when is_binary(profile_id),
      do: billing_cooldown_remaining_s(profile_id, now) > 0

  @doc false
  def billing_cooldown_remaining_s(profile_id, now \\ SystemsClock.utc_now())
      when is_binary(profile_id) and is_struct(now, DateTime) do
    case billing_cooldown_state(profile_id, now) do
      %{remaining_s: remaining_s} -> remaining_s
      :none -> 0
    end
  end

  @doc false
  def billing_cooldown_state(profile_id, now \\ SystemsClock.utc_now())
      when is_binary(profile_id) and is_struct(now, DateTime) do
    cutoff = DateTime.add(now, -@billing_cooldown_lookback_s, :second)
    cutoff_ms = DateTime.to_unix(cutoff, :millisecond)

    rows =
      from(j in Oban.Job,
        where:
          j.worker in ["CommaWeb.ProactiveCheck", "CommaWeb.MemberPortrait"] and
            fragment("? @> ?", j.args, ^%{"profile_id" => profile_id}) and
            ((j.state == "cancelled" and not is_nil(j.cancelled_at) and j.cancelled_at >= ^cutoff and
                fragment("cardinality(?) > 0", j.errors)) or
               (j.state == "executing" and
                  fragment(
                    "(CASE WHEN (?->>'billing_denied_at_ms') ~ '^[0-9]{1,15}$' THEN (?->>'billing_denied_at_ms')::bigint ELSE 0 END) >= ? AND ((?->>'billing_denied_attempt') IS NULL OR (CASE WHEN (?->>'billing_denied_attempt') ~ '^[0-9]{1,9}$' THEN (?->>'billing_denied_attempt')::int ELSE -1 END) = ?)",
                    j.meta,
                    j.meta,
                    ^cutoff_ms,
                    j.meta,
                    j.meta,
                    j.meta,
                    j.attempt
                  )) or
               (j.state == "completed" and not is_nil(j.completed_at) and
                  j.completed_at >= ^cutoff and
                  ((j.worker == "CommaWeb.ProactiveCheck" and
                      fragment(
                        "coalesce(?->>'billing_cooldown_skipped', 'false') != 'true'",
                        j.meta
                      )) or
                     (j.worker == "CommaWeb.MemberPortrait" and j.attempt > 0 and
                        fragment(
                          "coalesce(?->>'billing_verified', 'false') = 'true' AND (CASE WHEN (?->>'billing_verified_attempt') ~ '^[0-9]{1,9}$' THEN (?->>'billing_verified_attempt')::int ELSE -1 END) = ?",
                          j.meta,
                          j.meta,
                          j.meta,
                          j.attempt
                        ))))),
        order_by: [
          desc:
            fragment(
              "CASE WHEN ? = 'cancelled' THEN ? WHEN ? = 'executing' THEN to_timestamp(((?->>'billing_denied_at_ms')::bigint) / 1000.0) ELSE ? END",
              j.state,
              j.cancelled_at,
              j.state,
              j.meta,
              j.completed_at
            ),
          desc: j.id
        ],
        limit: @billing_cooldown_scan_limit,
        select: {j.id, j.attempt, j.state, j.cancelled_at, j.errors, j.meta}
      )
      |> Repo.all()

    case Enum.reduce_while(rows, nil, fn
           {_id, _attempt, "completed", _ca, _errors, _meta}, acc ->
             {:halt, acc}

           {id, attempt, "executing", _ca, _errors, meta}, acc ->
             case meta_billing_denied_at(meta) do
               %DateTime{} = denied_at ->
                 {:cont,
                  accumulate_billing_cancel(
                    acc,
                    id,
                    attempt,
                    denied_at,
                    meta_billing_streak(meta)
                  )}

               nil ->
                 {:cont, acc}
             end

           {id, attempt, "cancelled", cancelled_at, errors, meta}, acc ->
             if ProactiveSourceError.billing_cancel_errors?(errors) do
               {:cont,
                accumulate_billing_cancel(
                  acc,
                  id,
                  attempt,
                  cancelled_at,
                  meta_billing_streak(meta)
                )}
             else
               {:cont, acc}
             end
         end) do
      nil ->
        :none

      {denial_id, latest_at, count, max_meta} ->
        streak = max(count, max_meta)
        duration_s = billing_cooldown_duration_s(streak)
        expires_at = DateTime.add(latest_at, duration_s, :second)
        remaining_us = DateTime.diff(expires_at, now, :microsecond)
        remaining_s = if remaining_us > 0, do: div(remaining_us + 999_999, 1_000_000), else: 0
        %{streak: streak, remaining_s: remaining_s, denial_id: denial_id}
    end
  end

  defp accumulate_billing_cancel(nil, id, attempt, at, meta_streak),
    do: {"#{id}:#{attempt}", at, 1, meta_streak}

  defp accumulate_billing_cancel(
         {denial_id, latest_at, count, max_meta},
         _id,
         _attempt,
         _at,
         meta_streak
       ),
       do: {denial_id, latest_at, count + 1, max(max_meta, meta_streak)}

  defp meta_billing_denied_at(%{"billing_denied_at_ms" => ms})
       when is_integer(ms) and ms >= 0 do
    case DateTime.from_unix(ms, :millisecond) do
      {:ok, dt} -> dt
      _ -> nil
    end
  end

  defp meta_billing_denied_at(_meta), do: nil

  defp meta_billing_streak(%{"billing_streak" => n}) when is_integer(n) and n > 0, do: n
  defp meta_billing_streak(_meta), do: 0

  defp billing_cooldown_duration_s(streak) when is_integer(streak) and streak >= 3,
    do: @billing_cooldown_long_s

  defp billing_cooldown_duration_s(2), do: @billing_cooldown_medium_s
  defp billing_cooldown_duration_s(_streak), do: @billing_cooldown_short_s

  @doc false
  def billing_recovered?(workspace) when is_map(workspace),
    do: tenant_funded_router?(workspace) or platform_billing_recovered?(workspace)

  def billing_recovered?(_workspace), do: false

  defp tenant_funded_router?(workspace) do
    with agent_id when is_binary(agent_id) and agent_id != "" <- workspace["router_agent_id"],
         tenant_id when is_binary(tenant_id) and tenant_id != "" <- workspace["salix_tenant_id"],
         {:ok, model} <- RecommendationRuntime.model(agent_id),
         {:ok, llm_opts} <- SalixAgent.ModelChoice.resolve_llm(model, tenant_id) do
      SalixAgent.LLMMetering.tenant_funded_route?(llm_opts)
    else
      _ -> false
    end
  rescue
    _ -> false
  end

  defp platform_billing_recovered?(workspace) do
    with group_id when is_binary(group_id) and group_id != "" <- workspace["default_group_id"],
         tenant_id when is_binary(tenant_id) and tenant_id != "" <- workspace["salix_tenant_id"],
         {:ok, group} <- SalixAgent.GroupContext.get(group_id, tenant_id),
         %{} = billing <- group["billing_owner"],
         account_id when is_binary(account_id) and account_id != "" <-
           billing["billing_account_id"] || billing[:billing_account_id] do
      match?(
        {:ok, %{allowed?: true}},
        SalixAgent.LLMMetering.before_llm_call(%{
          billing_account_id: account_id,
          billing_context: billing,
          entrypoint: "proactive_billing_recheck",
          actor_type: "system",
          model_purpose: :billing_probe,
          provider: "runtime",
          sku: "llm",
          estimated_credits: 1,
          salix_agent_id: workspace["router_agent_id"],
          session_id: workspace["id"]
        })
      )
    else
      _ -> false
    end
  rescue
    _ -> false
  end

  @doc false
  def provider_cooldown_active?(profile_id, now \\ SystemsClock.utc_now())
      when is_binary(profile_id) do
    cutoff = DateTime.add(now, -@provider_cancel_cooldown_s, :second)

    from(j in Oban.Job,
      where:
        j.worker == "CommaWeb.ProactiveCheck" and
          fragment("? @> ?", j.args, ^%{"profile_id" => profile_id}) and
          ((j.state == "cancelled" and j.cancelled_at >= ^cutoff) or
             (j.state == "discarded" and j.discarded_at >= ^cutoff)),
      select: j.errors
    )
    |> Repo.all()
    |> Enum.any?(&ProactiveSourceError.provider_cancel_errors?/1)
  end

  @impl Oban.Worker
  def timeout(_job), do: 180_000

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt, max_attempts: max_attempts, meta: meta} = job) do
    lock_snoozes = lock_snooze_count(meta)

    if lock_snoozes > 0 do
      Oban.Worker.backoff(%{
        job
        | attempt: max(attempt - lock_snoozes, 1),
          max_attempts: max(max_attempts - lock_snoozes, 1)
      })
    else
      Oban.Worker.backoff(job)
    end
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"profile_id" => profile_id}, attempt: attempt} = job) do
    Logger.metadata(profile_id: profile_id)

    case claim_profile_execution(job, profile_id) do
      :busy ->
        Logger.info("proactive_check contended_snooze snooze_s=#{@execution_snooze_s}")
        {:snooze, @execution_snooze_s}

      :claim_lost ->
        Logger.warning("proactive_check execution_claim_lost job_id=#{inspect(job.id)}")
        {:cancel, :execution_claim_lost}

      {:error, reason} ->
        Logger.warning(
          "proactive_check execution_claim_failed reason=#{inspect(reason, limit: 3)}"
        )

        {:error, reason}

      {:ok, claim_token, lock_snoozes} ->
        effective_attempt = effective_attempt(attempt, lock_snoozes)

        try do
          perform_claimed(job, profile_id, effective_attempt)
        after
          release_profile_execution(job.id, job.attempt, claim_token)
        end
    end
  end

  defp perform_claimed(job, profile_id, attempt) do
    with %RecommendationProfile{} = profile <- Repo.get(RecommendationProfile, profile_id),
         {:ok, %{"status" => "active"} = user} <- Comma.Accounts.get_user(profile.user_id),
         {:ok, workspace} <-
           Comma.Workspaces.authorize_capability(
             user,
             %{},
             profile.workspace_id,
             :personal_recommendations
           ),
         true <- workspace["owner_user_id"] == profile.user_id,
         {:ok, workspace, ctx, home} <-
           HomeMail.context(user, %{}, workspace["default_group_id"]) do
      # Every line of this job names whose check it is.
      Logger.metadata(
        user_id: profile.user_id,
        workspace_id: profile.workspace_id,
        group_id: ctx.group_id
      )

      cooling_down? = billing_cooldown_active?(profile.id)
      recovered? = cooling_down? and billing_recovered?(workspace)

      if cooling_down? and not recovered? do
        mark_job_skipped(job, :billing_cooldown)
      else
        case consume(workspace, ctx, home, profile) do
          {:ok, outcome} ->
            if is_map(job.meta) and
                 (job.meta["billing_cooldown_skipped"] == true or
                    not is_nil(job.meta["billing_denied_at_ms"]) or
                    not is_nil(job.meta["billing_denied_attempt"])) do
              _ =
                put_job_meta(job, %{
                  "billing_cooldown_skipped" => false,
                  "billing_denied_at_ms" => nil,
                  "billing_denied_attempt" => nil
                })
            end

            if outcome != :off do
              schedule_wakeup(
                profile.id,
                SystemsClock.system_time(:millisecond),
                bypass_billing_cooldown: recovered?
              )

              maybe_enqueue_followup(profile.id,
                check_prep?: outcome == :routed,
                bypass_billing_cooldown: recovered?
              )
            end

            Logger.info(
              "proactive_check outcome=#{outcome} locale=#{Comma.Accounts.locale(profile.user_id)}"
            )

            :ok

          {:error, :mail_operation_pending} = error ->
            schedule_wakeup(
              profile.id,
              SystemsClock.system_time(:millisecond),
              bypass_billing_cooldown: recovered?
            )

            Logger.warning("proactive_check failed reason=:mail_operation_pending")
            job_error_disposition(:mail_operation_pending, attempt, error)

          {:error, reason} = error ->
            Logger.warning("proactive_check failed reason=#{inspect(reason, limit: 3)}")

            case job_error_disposition(reason, attempt, error) do
              {:cancel, cancel_reason} = disposition ->
                if ProactiveSourceError.billing_denied?(cancel_reason) do
                  record_billing_cancel_streak(job, profile.id)
                end

                disposition

              disposition ->
                disposition
            end
        end
      end
    else
      # A removed profile or an owner who left the workspace has nothing to tell.
      # Confirm the skipped meta flag on permanent non-runs (and propagate unexpected
      # errors for retry) so an unexecuted check never writes an unmarked `completed`
      # row that resets a billing cooldown streak.
      other when other in [nil, false] ->
        mark_job_skipped(job, :precheck_ineligible)

      {:ok, %{"status" => _status}} ->
        mark_job_skipped(job, :precheck_ineligible)

      {:error, reason}
      when reason in [
             :forbidden,
             :not_found,
             :unauthorized,
             :workspace_unavailable,
             :workspace_provisioning_failed
           ] ->
        mark_job_skipped(job, :precheck_ineligible)

      {:error, _reason} = error ->
        error

      _ ->
        mark_job_skipped(job, :precheck_ineligible)
    end
  end

  defp mark_job_skipped(job, reason) do
    case put_job_meta(job, %{"billing_cooldown_skipped" => true}) do
      :ok ->
        if reason == :billing_cooldown do
          Logger.info("proactive_check skipped reason=billing_cooldown")
        end

        :ok

      {:error, meta_reason} ->
        Logger.warning("proactive_check skip_meta_failed reason=#{inspect(meta_reason)}")
        {:error, meta_reason}
    end
  end

  # Serializes concurrent `ProactiveCheck` runs for the same profile across pods
  # (for example, a regular ingest job and a `wakeup: true` job firing together)
  # without holding a DB connection open across LLM calls.
  @doc false
  def claim_profile_execution(
        %Oban.Job{id: job_id, state: state, attempt: attempt, meta: meta},
        profile_id
      )
      when is_binary(profile_id) do
    persisted_executing? = state == "executing"

    if persisted_executing? and (not is_integer(job_id) or not is_integer(attempt)) do
      :claim_lost
    else
      now_ms = SystemsClock.system_time(:millisecond)
      lock_until_ms = now_ms + @execution_lock_ttl_ms
      legacy_cutoff = DateTime.from_unix!(now_ms - @execution_lock_ttl_ms, :millisecond)

      case Repo.transaction(fn ->
             Ecto.Adapters.SQL.query!(
               Repo,
               "SELECT pg_advisory_xact_lock(hashtextextended($1, 0))",
               ["proactive_check:" <> profile_id]
             )

             base_query =
               from(j in Oban.Job,
                 where:
                   j.queue == "comma_external" and
                     j.worker == "CommaWeb.ProactiveCheck" and
                     j.state == "executing" and
                     fragment("?->>'profile_id' = ?", j.args, ^profile_id) and
                     (fragment(
                        "(CASE WHEN (?->>'proactive_lock_until_ms') ~ '^[0-9]+$' THEN (?->>'proactive_lock_until_ms')::bigint ELSE 0 END) > ?",
                        j.meta,
                        j.meta,
                        ^now_ms
                      ) or
                        (fragment("(?->>'proactive_lock_until_ms') IS NULL", j.meta) and
                           not is_nil(j.attempted_at) and
                           j.attempted_at >= ^legacy_cutoff)),
                 limit: 1
               )

             held_query =
               if is_integer(job_id),
                 do: from(j in base_query, where: j.id != ^job_id),
                 else: base_query

             if Repo.exists?(held_query) do
               if persisted_executing? do
                 # Mark this executing row explicitly non-holding (`0`) inside the
                 # advisory-lock transaction before snoozing so a peer fetched in the
                 # same batch does not mistake it for a legacy pod and mutually snooze.
                 {updated, _} =
                   from(j in Oban.Job,
                     where: j.id == ^job_id and j.state == "executing" and j.attempt == ^attempt,
                     update: [
                       set: [
                         meta:
                           fragment(
                             "jsonb_set(coalesce(?, '{}'::jsonb) || ?::jsonb, '{proactive_lock_snoozes}', to_jsonb((CASE WHEN (?->>'proactive_lock_snoozes') ~ '^[0-9]+$' THEN (?->>'proactive_lock_snoozes')::int ELSE 0 END) + 1), true)",
                             j.meta,
                             ^%{"proactive_lock_until_ms" => 0, "proactive_lock_token" => nil},
                             j.meta,
                             j.meta
                           )
                       ]
                     ]
                   )
                   |> Repo.update_all([])

                 if updated == 1, do: :busy, else: :claim_lost
               else
                 :busy
               end
             else
               if persisted_executing? do
                 claim_token = "#{job_id}:#{attempt}:#{now_ms}"

                 case from(j in Oban.Job,
                        where:
                          j.id == ^job_id and j.state == "executing" and j.attempt == ^attempt,
                        select:
                          fragment(
                            "CASE WHEN (?->>'proactive_lock_snoozes') ~ '^[0-9]+$' THEN (?->>'proactive_lock_snoozes')::int ELSE 0 END",
                            j.meta,
                            j.meta
                          ),
                        update: [
                          set: [
                            meta:
                              fragment(
                                "coalesce(?, '{}'::jsonb) || ?::jsonb",
                                j.meta,
                                ^%{
                                  "proactive_lock_until_ms" => lock_until_ms,
                                  "proactive_lock_token" => claim_token,
                                  "billing_denied_at_ms" => nil,
                                  "billing_denied_attempt" => nil
                                }
                              )
                          ]
                        ]
                      )
                      |> Repo.update_all([]) do
                   {1, [lock_snoozes]} -> {:ok, claim_token, lock_snoozes}
                   _ -> :claim_lost
                 end
               else
                 {:ok, nil, lock_snooze_count(meta)}
               end
             end
           end) do
        {:ok, result} -> result
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc false
  def release_profile_execution(job_id, attempt, claim_token)
      when is_integer(job_id) and is_integer(attempt) and is_binary(claim_token) do
    from(j in Oban.Job,
      where:
        j.id == ^job_id and j.attempt == ^attempt and
          fragment("?->>'proactive_lock_token' = ?", j.meta, ^claim_token),
      update: [
        set: [
          meta:
            fragment(
              "coalesce(?, '{}'::jsonb) || ?::jsonb",
              j.meta,
              ^%{"proactive_lock_until_ms" => 0, "proactive_lock_token" => nil}
            )
        ]
      ]
    )
    |> Repo.update_all([])

    :ok
  rescue
    _ -> :ok
  end

  def release_profile_execution(_job_id, _attempt, _claim_token), do: :ok

  defp lock_snooze_count(%{"proactive_lock_snoozes" => count})
       when is_integer(count) and count > 0,
       do: count

  defp lock_snooze_count(_meta), do: 0

  @doc false
  def record_billing_cancel_streak(job, profile_id) do
    now = SystemsClock.utc_now()
    now_ms = DateTime.to_unix(now, :millisecond)

    prev_streak =
      case billing_cooldown_state(profile_id, now) do
        %{streak: streak} -> streak
        :none -> 0
      end

    attrs =
      %{
        "billing_streak" => min(prev_streak + 1, @billing_streak_cap),
        "billing_denied_at_ms" => now_ms
      }
      |> then(fn map ->
        case job do
          %Oban.Job{attempt: attempt} when is_integer(attempt) and attempt > 0 ->
            Map.put(map, "billing_denied_attempt", attempt)

          _ ->
            map
        end
      end)

    case put_job_meta(job, attrs) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("proactive_check billing_streak_meta_failed reason=#{inspect(reason)}")
        :ok
    end
  end

  @doc false
  def put_job_meta(%Oban.Job{id: job_id, state: "executing", attempt: attempt}, attrs)
      when is_integer(job_id) and is_integer(attempt) and is_map(attrs) do
    case from(j in Oban.Job,
           where: j.id == ^job_id and j.state == "executing" and j.attempt == ^attempt,
           update: [set: [meta: fragment("coalesce(?, '{}'::jsonb) || ?::jsonb", j.meta, ^attrs)]]
         )
         |> Repo.update_all([]) do
      {1, _} -> :ok
      _ -> {:error, :meta_update_failed}
    end
  rescue
    _ -> {:error, :meta_update_failed}
  end

  def put_job_meta(_job, _attrs), do: :ok

  @doc false
  def effective_attempt(attempt, lock_snoozes) do
    base = if is_integer(attempt) and attempt > 0, do: attempt, else: 1
    snoozes = if is_integer(lock_snoozes) and lock_snoozes > 0, do: lock_snoozes, else: 0
    max(base - snoozes, 1)
  end

  @doc false
  def schedule_wakeup(
        profile_id,
        now_ms \\ SystemsClock.system_time(:millisecond),
        opts \\ []
      )
      when is_binary(profile_id) and is_integer(now_ms) and is_list(opts) do
    bypass_billing? = Keyword.get(opts, :bypass_billing_cooldown, false) == true
    now = DateTime.from_unix!(now_ms, :millisecond)

    if not bypass_billing? and billing_cooldown_active?(profile_id, now) do
      :ok
    else
      case MemberSourceItems.next_wakeup_at(profile_id, now_ms) do
        wakeup_ms when is_integer(wakeup_ms) ->
          scheduled_ms = max(wakeup_ms + @wakeup_safety_margin_ms, now_ms + @wakeup_min_delay_ms)
          scheduled_at = DateTime.from_unix!(scheduled_ms, :millisecond)
          args = %{"profile_id" => profile_id, "wakeup" => true}

          args
          |> new(
            scheduled_at: scheduled_at,
            unique: [
              period: :infinity,
              fields: [:worker, :args],
              states: [:available, :scheduled]
            ]
          )
          |> then(&Oban.insert(Comma.Oban, &1))

          # Only pull an existing scheduled wakeup earlier; never push an earlier
          # (e.g. contention-snoozed or already-due meeting-prep) wakeup later.
          from(j in Oban.Job,
            where:
              j.queue == "comma_external" and
                j.worker == "CommaWeb.ProactiveCheck" and
                j.state == "scheduled" and
                j.args == ^args and
                j.scheduled_at > ^scheduled_at,
            update: [set: [scheduled_at: ^scheduled_at]]
          )
          |> Repo.update_all([])

          :ok

        nil ->
          :ok
      end
    end
  rescue
    _ -> :ok
  end

  @doc false
  def maybe_enqueue_followup(profile_id, opts \\ []) when is_binary(profile_id) do
    check_prep? = Keyword.get(opts, :check_prep?, false)
    bypass_billing? = Keyword.get(opts, :bypass_billing_cooldown, false) == true

    if (bypass_billing? or not billing_cooldown_active?(profile_id)) and
         not provider_cooldown_active?(profile_id) and
         (MemberSourceItems.ready_followup_pending?(profile_id) or
            (check_prep? and CommaWeb.ProactiveMeetingPrep.due?(profile_id))) do
      %{"profile_id" => profile_id}
      |> new(
        schedule_in: 1,
        unique: [
          period: :infinity,
          fields: [:worker, :args],
          states: [:available, :scheduled]
        ]
      )
      |> then(&Oban.insert(Comma.Oban, &1))
    end

    :ok
  rescue
    _ -> :ok
  end

  @doc """
  Judges the profile's pending items once. Returns `{:ok, outcome}` with
  outcome `:idle`, `:quiet`, `:deferred`, `:routed`, `:withdrawn` or `:off`, or
  an error that leaves the items pending for the next run.
  """
  def consume(workspace, ctx, home, profile) do
    owner = profile.user_id

    with {:ok, conversation} <- Conversations.get_group_conversation_record(ctx.group_id, home) do
      watched = watched_keys(ctx, owner)

      pending_views =
        profile.id
        |> MemberSourceItems.pending(@judged_limit)
        |> Enum.map(&view/1)

      cond do
        not MailInteraction.enabled?(conversation, owner) ->
          # The owner turned automatic messages off. Do not replay reserved
          # direct_home commands or enqueue IM fallbacks; keep pending entries
          # intact for explicit HomeMail recovery and settle remaining items off.
          routed = MailInteraction.entries(conversation)

          non_pending =
            Enum.reject(pending_views, fn item ->
              {_key, expected_obs, entry} = resolve_existing_entry(routed, item, owner)

              match?(
                %{
                  "owner_id" => ^owner,
                  "message_id" => ^expected_obs,
                  "pending" => %{"command" => %{"action" => "present", "direct_home" => %{}}}
                },
                entry
              )
            end)

          {earlier, fresh} =
            Enum.split_with(non_pending, &already_routed?(routed, watched, &1))

          {dismissed, fresh} = Enum.split_with(fresh, &view_dismissed?(profile, &1))

          settle(earlier, "routed_earlier")
          settle(dismissed, "dismissed")
          now = SystemsClock.system_time(:millisecond)
          fresh = batch(fresh, now)
          if fresh != [], do: settle(fresh, "off")
          {:ok, :off}

        true ->
          {recovered_pending, failed_recoveries, remaining_views, conversation} =
            recover_pending_direct_home(workspace, ctx, home, owner, conversation, pending_views)

          routed = MailInteraction.entries(conversation)

          {earlier, fresh} =
            Enum.split_with(remaining_views, &already_routed?(routed, watched, &1))

          # The owner dismissed these from Routine and does not want to hear about them.
          {dismissed, fresh} = Enum.split_with(fresh, &view_dismissed?(profile, &1))

          failed_earlier_fallbacks =
            settle_routed_earlier(workspace, home, owner, routed, earlier)

          settle(dismissed, "dismissed")
          # The Home Conversation records each spend on this clock.
          now = SystemsClock.system_time(:millisecond)
          fresh = batch(fresh, now)

          {started_cal, fresh} =
            Enum.split_with(fresh, &ProactiveAttentionSource.started_calendar_event?(&1, now))

          if started_cal != [] do
            settle(started_cal, "quiet", "normal", %{"role" => "calendar"},
              decision: "briefing",
              reason: @started_calendar_veto_reason
            )
          end

          raw_prep = CommaWeb.ProactiveMeetingPrep.candidates(profile.id, now)

          {fresh, prep_items, covered_by_prep} =
            reconcile_fresh_and_prep(fresh, raw_prep)

          if covered_by_prep != [] do
            settle(covered_by_prep, "quiet", "normal", %{"role" => "calendar"},
              decision: "briefing",
              reason: "Covered by upcoming meeting prep"
            )
          end

          {recovered_prep, failed_prep_recoveries, prep_items, conversation} =
            recover_pending_direct_home(workspace, ctx, home, owner, conversation, prep_items)

          routed_after_prep = MailInteraction.entries(conversation)

          {earlier_prep, prep_items} =
            Enum.split_with(prep_items, &already_routed?(routed_after_prep, watched, &1))

          failed_prep_fallbacks =
            settle_routed_earlier(workspace, home, owner, routed_after_prep, earlier_prep)

          all_recovered = recovered_pending ++ recovered_prep

          all_recovery_errors =
            failed_recoveries ++
              failed_earlier_fallbacks ++ failed_prep_recoveries ++ failed_prep_fallbacks

          consume_result =
            cond do
              fresh == [] and prep_items == [] ->
                {:ok, :idle}

              true ->
                # A mail's attachments are read before its first judgment: the text
                # often only points to them ("details in the attached file").
                fresh = Enum.map(fresh, &with_attachments(ctx, &1))

                matters =
                  (fresh
                   |> CommaWeb.ProactiveMatters.group()
                   |> SalixStore.ProactiveKernel.coalesce_bursts()) ++ prep_items

                {remaining, fast_outcomes, conversation, otp_routed} =
                  route_otp_fast_pass(
                    workspace,
                    ctx,
                    home,
                    profile,
                    conversation,
                    matters,
                    now
                  )

                remaining_handoffs = max(@handoffs_per_check - otp_routed, 0)

                case Enum.find(fast_outcomes, &fatal_dispose_error?/1) do
                  nil when remaining == [] or remaining_handoffs == 0 ->
                    finalize_dispose_outcomes(fast_outcomes, [])

                  nil ->
                    case screen_and_route(
                           workspace,
                           ctx,
                           home,
                           profile,
                           conversation,
                           remaining,
                           now,
                           remaining_handoffs
                         ) do
                      {:ok, rest_outcome} ->
                        if Enum.any?(
                             fast_outcomes,
                             &match?({:error, :mail_operation_pending}, &1)
                           ) do
                          {:error, :mail_operation_pending}
                        else
                          {:ok, merge_outcomes(summary(fast_outcomes, []), rest_outcome)}
                        end

                      error ->
                        error
                    end

                  error ->
                    error
                end
            end

          finalize_consume_result(consume_result, all_recovered, all_recovery_errors)
      end
    end
  end

  defp finalize_consume_result({:error, _} = error, _recovered, _recovery_errors), do: error

  defp finalize_consume_result({:ok, _outcome}, _recovered, [first_error | _rest]),
    do: {:error, {:direct_home_recovery_failed, first_error}}

  defp finalize_consume_result({:ok, outcome}, [_ | _], []),
    do: {:ok, merge_outcomes(:routed, outcome)}

  defp finalize_consume_result(result, [], []), do: result

  defp recover_pending_direct_home(_workspace, _ctx, _home, _owner, conversation, []),
    do: {[], [], [], conversation}

  defp recover_pending_direct_home(workspace, ctx, home, owner, conversation, views) do
    routed = MailInteraction.entries(conversation)

    {recovered_rev, failed_rev, remaining_rev, any_committed?} =
      Enum.reduce(views, {[], [], [], false}, fn item, {rec, failed, rem, changed?} ->
        {key, expected_obs, entry} = resolve_existing_entry(routed, item, owner)

        case entry do
          %{
            "owner_id" => ^owner,
            "message_id" => ^expected_obs,
            "pending" => %{"command" => %{"action" => "present", "direct_home" => %{}} = cmd}
          } ->
            case ConversationServer.mail_interaction(ctx.group_id, home, owner, ctx.agent_id, cmd) do
              {:ok, committed} ->
                dedup_req_id =
                  case committed["home_message_id"] do
                    id when is_binary(id) and id != "" -> "direct:" <> id
                    _ -> cmd["request_id"]
                  end

                fallback_res =
                  if is_binary(dedup_req_id) and dedup_req_id != "" do
                    ProactiveDirectHome.enqueue_unread_fallback(
                      workspace,
                      owner,
                      home,
                      key,
                      committed,
                      dedup_req_id,
                      Comma.Accounts.present?(owner)
                    )
                  else
                    :skipped
                  end

                case fallback_res do
                  {:error, reason} ->
                    Logger.warning(
                      "proactive_check pending_direct_fallback_enqueue_failed key=#{key} reason=#{inspect(reason)}"
                    )

                    {rec, [{key, {:unread_fallback_enqueue_failed, reason}} | failed], rem, true}

                  _ ->
                    settle([item], "routed", committed["urgency"], committed["assessment"],
                      pool: committed["pool"],
                      decision: get_in(committed, ["decision", "decision"]),
                      reason: get_in(committed, ["decision", "reason"])
                    )

                    {[item | rec], failed, rem, true}
                end

              {:error, reason} ->
                Logger.warning(
                  "proactive_check pending_direct_replay_failed key=#{key} reason=#{inspect(reason)}"
                )

                {rec, [{key, reason} | failed], rem, changed?}

              other ->
                Logger.warning(
                  "proactive_check pending_direct_replay_failed key=#{key} reason=#{inspect(other)}"
                )

                {rec, [{key, other} | failed], rem, changed?}
            end

          _ ->
            {rec, failed, [item | rem], changed?}
        end
      end)

    refreshed_conv =
      if any_committed? do
        case Conversations.get_group_conversation_record(ctx.group_id, home) do
          {:ok, %{} = refreshed} -> refreshed
          _ -> conversation
        end
      else
        conversation
      end

    {
      Enum.reverse(recovered_rev),
      Enum.reverse(failed_rev),
      Enum.reverse(remaining_rev),
      refreshed_conv
    }
  end

  defp settle_routed_earlier(_workspace, _home, _owner, _routed, []), do: []

  defp settle_routed_earlier(workspace, home, owner, routed, earlier) do
    {to_settle_rev, failed_rev} =
      Enum.reduce(earlier, {[], []}, fn item, {ok_acc, err_acc} ->
        case ensure_routed_earlier_fallback(workspace, home, owner, routed, item) do
          :ok ->
            {[item | ok_acc], err_acc}

          {:error, key, reason} ->
            {ok_acc, [{key, {:unread_fallback_enqueue_failed, reason}} | err_acc]}
        end
      end)

    settle_if_pending(Enum.reverse(to_settle_rev), "routed_earlier")
    Enum.reverse(failed_rev)
  end

  defp ensure_routed_earlier_fallback(workspace, home, owner, routed, item) do
    {key, expected_obs, entry} = resolve_existing_entry(routed, item, owner)

    case entry do
      %{
        "owner_id" => ^owner,
        "message_id" => ^expected_obs,
        "home_message_id" => home_msg_id
      }
      when is_binary(home_msg_id) and home_msg_id != "" ->
        case ProactiveDirectHome.enqueue_unread_fallback(
               workspace,
               owner,
               home,
               key,
               entry,
               "direct:" <> home_msg_id,
               Comma.Accounts.present?(owner)
             ) do
          {:error, reason} ->
            Logger.warning(
              "proactive_check routed_earlier_fallback_enqueue_failed key=#{key} reason=#{inspect(reason)}"
            )

            {:error, key, reason}

          _ ->
            :ok
        end

      _ ->
        :ok
    end
  end

  defp route_otp_fast_pass(workspace, ctx, home, profile, conversation, matters, now) do
    decide_port = fn args, entrypoint, deadline ->
      SalixAgent.Decide.system_call(args, ctx,
        entrypoint: entrypoint,
        admission_deadline: deadline
      )
    end

    {fast_hits, escalates} =
      CommaWeb.ProactiveCheck.Pipeline.run_otp_fast_pass(
        matters,
        %{locale: Comma.Accounts.locale(profile.user_id)},
        %{clock: %{now_ms: now}, decide: decide_port, otp_concurrency: 4}
      )

    if fast_hits == [] do
      {matters, [], conversation, 0}
    else
      {outcomes_rev, final_conv, routed_count, overflow} =
        dispatch_otp_hits(
          fast_hits,
          workspace,
          ctx,
          home,
          profile,
          conversation,
          now,
          [],
          0
        )

      remaining = Enum.map(overflow, &elem(&1, 0)) ++ escalates
      {remaining, Enum.reverse(outcomes_rev), final_conv, routed_count}
    end
  end

  defp dispatch_otp_hits(
         [],
         _workspace,
         _ctx,
         _home,
         _profile,
         conv,
         _now,
         acc,
         routed_count
       ),
       do: {acc, conv, routed_count, []}

  defp dispatch_otp_hits(
         hits,
         _workspace,
         _ctx,
         _home,
         _profile,
         conv,
         _now,
         acc,
         routed_count
       )
       when routed_count >= @handoffs_per_check,
       do: {acc, conv, routed_count, hits}

  defp dispatch_otp_hits(
         [{_matter, {:fast_pass, item, message}} | rest],
         workspace,
         ctx,
         home,
         profile,
         conv,
         now,
         acc,
         routed_count
       ) do
    result = dispose(workspace, ctx, home, profile, conv, item, message, now, :free)

    Logger.info("proactive_check otp_fastpass outcome=#{inspect(elem(result, 1))}")

    {next_conv, next_routed} =
      case result do
        {:ok, :routed} ->
          refreshed =
            case ctx do
              %{group_id: group_id} when is_binary(group_id) ->
                case Conversations.get_group_conversation_record(group_id, home) do
                  {:ok, %{} = refreshed_conv} -> refreshed_conv
                  _ -> conv
                end

              _ ->
                conv
            end

          {refreshed, routed_count + 1}

        _ ->
          {conv, routed_count}
      end

    next_acc = [result | acc]

    if fatal_dispose_error?(result) do
      {next_acc, next_conv, next_routed, rest}
    else
      dispatch_otp_hits(
        rest,
        workspace,
        ctx,
        home,
        profile,
        next_conv,
        now,
        next_acc,
        next_routed
      )
    end
  end

  defp fatal_dispose_error?({:error, reason}), do: reason != :mail_operation_pending
  defp fatal_dispose_error?(_), do: false

  defp finalize_dispose_outcomes(outcomes, screened) do
    case Enum.find(outcomes, &fatal_dispose_error?/1) do
      nil ->
        case Enum.find(outcomes, &match?({:error, :mail_operation_pending}, &1)) do
          nil -> {:ok, summary(outcomes, screened)}
          pending -> pending
        end

      fatal ->
        fatal
    end
  end

  defp merge_outcomes(a, b) do
    cond do
      :routed in [a, b] -> :routed
      :off in [a, b] -> :off
      :deferred in [a, b] -> :deferred
      :withdrawn in [a, b] -> :withdrawn
      :quiet in [a, b] -> :quiet
      true -> :idle
    end
  end

  defp screen_and_route(
         workspace,
         ctx,
         home,
         profile,
         conversation,
         matters,
         now,
         handoff_limit
       ) do
    at = DateTime.from_unix!(now, :millisecond)

    with {:ok, model} <- RecommendationRuntime.model(workspace["router_agent_id"]),
         {:ok, history, snapshot_tail_seq} <-
           ProactiveDirectHome.snapshot_history(ctx.group_id, home) do
      owner_ctx = ProactiveOwnerContext.load(workspace, ctx, home, profile, conversation, at)
      abort = :atomics.new(1, signed: false)

      pipeline_ctx =
        owner_ctx
        |> ProactiveOwnerContext.to_pipeline_ctx(history)
        |> Map.put(
          :scope_rules,
          MailInteraction.active_scope_rules(conversation, profile.user_id, now)
        )

      ports = %{
        clock: %{now_ms: now, at: at},
        decide: fn args, entrypoint, deadline ->
          SalixAgent.Decide.system_call(args, ctx,
            entrypoint: entrypoint,
            admission_deadline: deadline
          )
        end,
        sources: %{
          with_evidence: &with_evidence(workspace, ctx, profile, &1),
          research_env: fn matter ->
            CommaWeb.ProactiveResearch.from_runtime(
              workspace,
              ctx,
              profile,
              matter["url"],
              owner_ctx.research_snapshot
            )
          end
        },
        llm: fn round_input, opts ->
          RecommendationRenderer.attention(
            workspace,
            model,
            profile,
            round_input,
            @judge_timeout_ms,
            opts
          )
        end,
        evidence_limit: @evidence_limit,
        screen_concurrency: @screen_concurrency,
        screen_timeout_ms: @judge_timeout_ms * 2 + 18_000,
        abort_ref: abort,
        abort_on_error?: &abort_batch_error?/1
      }

      {screened, _meta} =
        CommaWeb.ProactiveCheck.Pipeline.screen_batch(matters, pipeline_ctx, ports)

      route_screened(workspace, ctx, home, profile, conversation, screened, now, handoff_limit,
        snapshot_tail_seq: snapshot_tail_seq,
        model: model,
        owner_ctx: owner_ctx,
        now_at: at
      )
    end
  end

  # When the matter's newest item arrived, for the evidence reads.
  defp arrived(%{"arrivedAt" => %DateTime{} = at}), do: DateTime.to_unix(at, :microsecond)
  defp arrived(_matter), do: 0

  @evidence_promoted_relationships ~w(
    replied_in_your_thread
    posted_where_your_work_is
    notified_you
    mentions_your_work
  )

  @doc false
  def select_evidence_ids(matters, limit \\ @evidence_limit) do
    matters
    |> Enum.sort_by(fn matter -> {evidence_priority(matter), -arrived(matter)} end)
    |> Enum.take(limit)
    |> MapSet.new(& &1["id"])
  end

  defp evidence_priority(matter) do
    rel = matter["relationship"]

    if rel in @evidence_promoted_relationships,
      do: 0,
      else: MemberSourceItems.relationship_priority(rel)
  end

  # The matter's current state before the screening: the full text of a mail
  # whose excerpt was cut off, and its links (`linked`).
  defp with_evidence(workspace, ctx, profile, matter) do
    matter =
      case full_mail(ctx, matter) do
        {:ok, read} -> read
        :error -> matter
      end

    # An empty read is kept: the screening saw that no link said anything.
    Map.put(
      matter,
      "linked",
      CommaWeb.ProactiveEvidence.linked(
        workspace,
        profile.user_id,
        profile.sources,
        matter
      )
    )
  end

  @doc """
  Matches an incoming proactive `matter` against the owner's deterministic
  per-scope mute / brief-only rules (`scope_rules`), returning
  `{:matched, mode, scope_key, label}` or `:none`. Never suppresses login or
  verification code candidates or `upcoming_meeting_prep` items.
  """
  def matched_scope_rule(matter, scope_rules, now_ms)
      when is_map(matter) and is_map(scope_rules) and map_size(scope_rules) > 0 do
    items =
      [matter | Enum.filter(List.wrap(matter["members"]), &is_map/1)]

    if Enum.any?(items, &scope_rule_exempt?(&1, now_ms)) do
      :none
    else
      case SalixIM.ProactiveScope.key_from_item(matter) do
        primary_key when is_binary(primary_key) ->
          case Map.get(scope_rules, primary_key) do
            %{"mode" => primary_mode} = primary_rule
            when primary_mode in ~w(muted brief_only) ->
              member_rules =
                Enum.map(items, fn item ->
                  case SalixIM.ProactiveScope.key_from_item(item) do
                    key when is_binary(key) -> Map.get(scope_rules, key)
                    _ -> nil
                  end
                end)

              if Enum.all?(
                   member_rules,
                   &match?(%{"mode" => m} when m in ~w(muted brief_only), &1)
                 ) do
                modes = member_rules |> Enum.map(& &1["mode"]) |> Enum.uniq()

                effective_mode =
                  case modes do
                    [single] -> single
                    _ -> "mixed"
                  end

                {:matched, effective_mode, primary_key, primary_rule["label"] || primary_key}
              else
                :none
              end

            _ ->
              :none
          end

        _ ->
          :none
      end
    end
  end

  def matched_scope_rule(_matter, _scope_rules, _now_ms), do: :none

  defp scope_rule_exempt?(item, now_ms) do
    item["pool"] == "code" or
      item["meeting_prep"] == true or
      item["relationship"] == "upcoming_meeting_prep" or
      (is_integer(now_ms) and
         CommaWeb.ProactiveOtpFastPath.candidate_code(item, now_ms) != :none)
  end

  @doc """
  Attaches server-verified watched portrait term matches (`matchedPortraitTerms`)
  from the item's title, excerpt, context and unfurled `linked` pages.
  """
  def attach_portrait_terms(matter, terms) when is_map(matter) and is_list(terms) do
    case matched_portrait_terms(matter, terms) do
      [] -> matter
      hits -> Map.put(matter, "matchedPortraitTerms", hits)
    end
  end

  def attach_portrait_terms(matter, _terms), do: matter

  @doc false
  def matched_portrait_terms(_matter, []), do: []

  def matched_portrait_terms(matter, terms) when is_map(matter) and is_list(terms) do
    linked_texts =
      Enum.flat_map(List.wrap(matter["linked"]), fn
        %{"kind" => "slack_thread"} = entry ->
          slack_messages = [entry["root"]] ++ List.wrap(entry["latest"])
          for %{"text" => text} <- slack_messages, is_binary(text), do: text

        %{"kind" => "slack_channel_after"} ->
          # Messages posted later in the same channel belong to other threads/topics
          # and must not confer watched-term hits onto an earlier message.
          []

        %{} = entry ->
          for field <- [entry["title"], entry["text"]], is_binary(field), do: field

        _ ->
          []
      end)

    haystack =
      ([matter["title"], matter["excerpt"], get_in(matter, ["context", "text"])] ++ linked_texts)
      |> Enum.filter(&is_binary/1)
      |> Enum.join("\n")

    if haystack == "" do
      []
    else
      down = String.downcase(haystack)

      terms
      |> Enum.filter(&Comma.ProactiveText.term_in_text?(&1, haystack, down))
      |> Enum.uniq()
    end
  end

  def matched_portrait_terms(_matter, _terms), do: []

  @doc false
  def attach_research(item, [], []), do: item

  def attach_research(item, local, findings) do
    all =
      if(local == [], do: [], else: [%{"source" => "local_context", "matches" => local}]) ++
        findings

    Map.put(item, "research", all)
  end

  @code_hint_re ~r/\b(verification code|verify code|passcode|otp|one[- ]time|login code|security code|sign[- ]in code|two[- ]factor|2fa|authentication code)\b|验证码|动态码|登录码/iu

  @doc false
  def bypass_jev_pregate?(matter) do
    cond do
      matter["meeting_prep"] == true ->
        true

      prior_wakeup?(matter) ->
        true

      junk_matter?(matter) and match?([_ | _], matter["matchedPortraitTerms"]) ->
        true

      true ->
        {direct_human?, code_hint?, incomplete?} = matter_bypass_flags(matter)
        direct_human? or incomplete? or code_hint?
    end
  end

  defp prior_wakeup?(matter) do
    is_map(matter["priorAttention"]) or
      match?(%{"due_at" => due_at} when is_integer(due_at), record_attention(matter)) or
      match?(
        %{"outcome" => outcome} when outcome in ["deferred", "waiting"],
        record_attention(matter)
      )
  end

  defp record_attention(%{"record" => %MemberSourceItem{attention: %{} = att}}), do: att
  defp record_attention(_matter), do: nil

  defp matter_bypass_flags(matter) do
    members = matter["members"] || [matter]

    direct_human? =
      Enum.any?(members, fn m ->
        rel = m["relationship"] || get_in(m, ["facts", "memberRelation"])
        rel in ["mentioned_you", "direct_message_to_you"]
      end)

    incomplete? =
      get_in(matter, ["context", "truncated"]) == true or
        get_in(matter, ["context", "attachments"]) == "unread"

    code_hint? =
      Enum.any?(members, fn m ->
        text =
          Enum.join(
            [m["title"] || "", m["excerpt"] || "", get_in(m, ["context", "text"]) || ""],
            "\n"
          )

        Regex.match?(@code_hint_re, text)
      end)

    {direct_human?, code_hint?, incomplete?}
  end

  @doc false
  def active_worker_anchors(group_id) when is_binary(group_id) do
    group_id
    |> SalixStore.StationTaskIndex.list_for_members()
    |> Enum.take(200)
    |> Enum.filter(&(&1.status == "in_progress"))
    |> Enum.reduce(MapSet.new(), fn row, acc ->
      anchors =
        SalixStore.ProactiveKernel.strong_keys(%{
          "title" => row.title,
          "excerpt" => row.note,
          "url" => row.url
        })

      MapSet.union(acc, anchors)
    end)
  rescue
    _ -> MapSet.new()
  end

  def active_worker_anchors(_group_id), do: MapSet.new()

  @doc false
  def absorbed_by_worker?(matter, worker_anchors) do
    if MapSet.size(worker_anchors) == 0 do
      false
    else
      {direct_human?, code_hint?, incomplete?} = matter_bypass_flags(matter)
      members = matter["members"] || [matter]

      item_anchors =
        Enum.reduce([matter | members], MapSet.new(), fn item, acc ->
          MapSet.union(acc, SalixStore.ProactiveKernel.strong_keys(item))
        end)

      SalixStore.ProactiveKernel.absorb_by_worker?(
        direct_human?,
        code_hint?,
        incomplete?,
        item_anchors,
        worker_anchors
      )
    end
  end

  @recent_consent_lookback_seconds 30 * 60
  @recent_consent_pre_commit_seconds 5 * 60

  @composio_oauth_broker_re ~r/\bcomposio\b/iu
  @oauth_grant_notice_re ~r/\b(was granted access|granted access|now has access|given access|connected to your|authorized)\b|已获得.{0,24}访问权限|授予.{0,24}访问权限|获得了.{0,24}访问权/iu
  @non_oauth_security_event_re ~r/\b(password (?:was )?changed|new sign-in|2-step verification|two-step verification|recovery email (?:was )?changed|phone number (?:was )?changed)\b|更改了密码|修改了密码|新设备登录/iu
  @email_in_text_re ~r/\b([A-Z0-9._%+\-]+@[A-Z0-9.\-]+\.[A-Z]{2,})\b/iu

  @provider_alert_domains [
    {:google, ~w(accounts.google.com google.com)},
    {:microsoft, ~w(accountprotection.microsoft.com microsoft.com)},
    {:slack, ~w(slack.com)},
    {:github, ~w(github.com)},
    {:linear, ~w(linear.app)}
  ]

  @provider_toolkits %{
    google: ~w(gmail googlecalendar googledrive),
    microsoft: ~w(outlook),
    slack: ~w(slack),
    github: ~w(github),
    linear: ~w(linear)
  }

  @doc false
  def recent_member_consents(workspace_id, user_id, %DateTime{} = at)
      when is_binary(workspace_id) and is_binary(user_id) do
    since = DateTime.add(at, -@recent_consent_lookback_seconds, :second)
    Comma.MemberSourceConsents.recent_receipts(workspace_id, user_id, since)
  rescue
    _ -> []
  end

  def recent_member_consents(_workspace_id, _user_id, _at), do: []

  @doc false
  def attach_recent_connections(identity, recent_consents) when is_list(recent_consents) do
    connections =
      recent_consents
      |> Enum.filter(fn c ->
        is_binary(c["toolkit"]) and is_binary(c["account"]) and String.trim(c["account"]) != ""
      end)
      |> Enum.map(fn c ->
        %{
          "toolkit" => c["toolkit"],
          "account" => c["account"],
          "via" => "Composio",
          "connectedAt" => c["connectedAt"]
        }
        |> Enum.reject(fn {_k, v} -> is_nil(v) end)
        |> Map.new()
      end)

    cond do
      connections == [] -> identity
      is_map(identity) -> Map.put(identity, "recentConnections", connections)
      true -> %{"recentConnections" => connections}
    end
  end

  def attach_recent_connections(identity, _recent_consents), do: identity

  @doc false
  def self_induced_oauth_alert?(matter, recent_consents, %DateTime{} = now)
      when is_map(matter) and is_list(recent_consents) and recent_consents != [] do
    if matter["toolkit"] in ~w(gmail outlook) do
      members = matter["members"] || [matter]

      text =
        [matter | members]
        |> Enum.flat_map(fn item ->
          [item["title"] || "", item["excerpt"] || "", get_in(item, ["context", "text"]) || ""]
        end)
        |> Enum.uniq()
        |> Enum.join("\n")

      with true <- Regex.match?(@composio_oauth_broker_re, text),
           true <- Regex.match?(@oauth_grant_notice_re, text),
           false <- Regex.match?(@non_oauth_security_event_re, text),
           {:ok, provider, sender_emails} <- alert_provider_and_senders(matter, members, text),
           target_emails when target_emails != [] <-
             alert_target_emails(matter, members, text, sender_emails),
           toolkits when is_list(toolkits) <- Map.get(@provider_toolkits, provider) do
        event_at = alert_event_at(matter, now)

        Enum.any?(recent_consents, fn consent ->
          consent_matches_alert?(consent, toolkits, target_emails, event_at)
        end)
      else
        _ -> false
      end
    else
      false
    end
  end

  def self_induced_oauth_alert?(_matter, _recent_consents, _now), do: false

  defp alert_provider_and_senders(matter, members, text) do
    sender_values =
      [matter | members]
      |> Enum.flat_map(fn item ->
        facts = item["facts"] || %{}
        [facts["from"], facts["sender"]]
      end)
      |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))

    sender_emails =
      sender_values
      |> Enum.flat_map(&extract_emails/1)
      |> Enum.uniq()

    cond do
      sender_emails != [] ->
        case Enum.find_value(sender_emails, &provider_for_sender_email/1) do
          nil -> :untrusted_sender
          provider -> {:ok, provider, sender_emails}
        end

      true ->
        case provider_for_text(text) do
          nil -> :unknown_provider
          provider -> {:ok, provider, []}
        end
    end
  end

  defp provider_for_sender_email(email) when is_binary(email) do
    case String.split(email, "@", parts: 2) do
      [_local, domain] ->
        Enum.find_value(@provider_alert_domains, fn {provider, domains} ->
          if Enum.any?(domains, &(domain == &1 or String.ends_with?(domain, "." <> &1))),
            do: provider
        end)

      _ ->
        nil
    end
  end

  defp provider_for_text(text) do
    cond do
      Regex.match?(~r/\bgoogle account\b|google\s*(账号|账户)/iu, text) -> :google
      Regex.match?(~r/\bmicrosoft account\b|microsoft\s*(账号|账户)/iu, text) -> :microsoft
      true -> nil
    end
  end

  defp alert_target_emails(matter, members, text, sender_emails) do
    sender_set = MapSet.new(sender_emails)

    explicit =
      text
      |> extract_emails()
      |> Enum.reject(&MapSet.member?(sender_set, &1))
      |> Enum.uniq()

    if explicit != [] do
      explicit
    else
      [matter | members]
      |> Enum.map(&get_in(&1, ["facts", "mailbox"]))
      |> Enum.filter(&is_binary/1)
      |> Enum.map(&String.downcase(String.trim(&1)))
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()
    end
  end

  defp extract_emails(text) when is_binary(text) do
    @email_in_text_re
    |> Regex.scan(text)
    |> Enum.map(fn [_, email] -> String.downcase(email) end)
    |> Enum.uniq()
  end

  defp alert_event_at(matter, fallback_now) do
    ts = get_in(matter, ["facts", "messageTimestamp"])

    with true <- is_binary(ts),
         {:ok, dt, _offset} <- DateTime.from_iso8601(ts) do
      dt
    else
      _ ->
        case matter["arrivedAt"] do
          %DateTime{} = arrived -> arrived
          _ -> fallback_now
        end
    end
  end

  defp consent_matches_alert?(consent, toolkits, target_emails, event_at) when is_map(consent) do
    with toolkit when is_binary(toolkit) <- consent["toolkit"],
         true <- toolkit in toolkits,
         account when is_binary(account) <- consent["account"],
         norm_account = String.downcase(String.trim(account)),
         true <- norm_account != "" and norm_account in target_emails,
         %DateTime{} = consent_at <- consent_timestamp(consent) do
      diff = DateTime.diff(event_at, consent_at, :second)
      diff >= -@recent_consent_pre_commit_seconds and diff <= @recent_consent_lookback_seconds
    else
      _ -> false
    end
  end

  defp consent_matches_alert?(_consent, _toolkits, _target_emails, _event_at), do: false

  defp consent_timestamp(%{"updated_at" => %DateTime{} = dt}), do: dt

  defp consent_timestamp(%{"connectedAt" => iso}) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _offset} -> dt
      _ -> nil
    end
  end

  defp consent_timestamp(_), do: nil

  @doc false
  def pregate_request(matter, statements, notebook \\ nil, standing_memory \\ []) do
    excerpt = pregate_excerpt(matter)

    state =
      %{
        "title" => slice_utf8(matter["title"] || "", 200),
        "excerpt" => slice_utf8(excerpt, 1_200),
        "toolkit" => slice_utf8(matter["toolkit"] || "", 40),
        "relationship" => slice_utf8(matter["relationship"] || "", 80),
        "url" => slice_utf8(matter["url"] || "", 300),
        "linked" => pregate_linked(matter["linked"]),
        "portrait" => pregate_portrait(matter, statements),
        "notebook" => pregate_notebook(notebook),
        "standingMemory" => pregate_standing_memory(standing_memory)
      }
      |> Map.reject(fn {_k, v} -> v in [nil, "", []] end)

    %{
      "state" => state,
      "questions" => %{
        "gate" => %{
          "type" => "choice",
          "instructions" =>
            "Classify whether this arrival is unambiguously passive noise unrelated to the user's portrait, notebook, or standing memory that needs no Home interruption, or whether it must escalate to the full attention model. Escalate for any login or verification code, direct human request, security/billing/account/order/verification notice, deadline, personal obligation, anything touching a product, project, personal interest, or open item in portrait, notebook, or standing memory, or any uncertainty.",
          "criteria" => %{
            "quiet" =>
              "Passive noise or generic promotions unrelated to the user's duties, interests, portrait, notebook, or standing memory that needs no action or Home notice",
            "escalate" =>
              "May need action, reply, code, or account/billing/verification attention; relates to a duty, interest, preference, or open item in portrait, notebook, or standing memory; or is uncertain"
          }
        }
      }
    }
  end

  defp pregate_excerpt(matter) do
    excerpt = matter["excerpt"] || ""
    body = get_in(matter, ["context", "text"]) || ""

    cond do
      body != "" and body != excerpt and excerpt != "" -> excerpt <> "\n" <> body
      body != "" -> body
      true -> excerpt
    end
  end

  defp pregate_linked(linked) when is_list(linked) do
    linked
    |> Enum.take(3)
    |> Enum.map(fn
      %{"kind" => "web_page"} = entry ->
        %{
          "kind" => "web_page",
          "url" => slice_utf8(entry["url"] || "", 160),
          "title" => slice_utf8(entry["title"] || "", 120),
          "excerpt" => slice_utf8(entry["text"] || "", 240)
        }
        |> Map.reject(fn {_k, v} -> v in [nil, ""] end)

      entry ->
        entry
        |> Map.take(~w(kind state conclusion draft owner_replied))
        |> Map.reject(fn {_k, v} -> is_nil(v) end)
    end)
  end

  defp pregate_linked(_other), do: []

  defp pregate_portrait(matter, statements) do
    CommaWeb.MemberPortrait.select_for_pregate(statements || [], matter)
  end

  defp pregate_notebook(notebook) when is_binary(notebook) and notebook != "" do
    skip_headings = [
      "## Latest briefing",
      "## 最新简报",
      "## Did not interrupt you",
      "## 没打扰你的",
      "## Recently done",
      "## 最近完成",
      "## What I know about you",
      "## 我对你的了解",
      "## Comma 对你的了解"
    ]

    notebook
    |> String.split(~r/\n(?=## )/)
    |> Enum.reject(fn section ->
      heading = section |> String.split("\n", parts: 2) |> hd() |> String.trim()
      String.starts_with?(heading, skip_headings)
    end)
    |> Enum.flat_map(fn section ->
      section
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.filter(&String.starts_with?(&1, "- "))
      |> Enum.reject(&String.starts_with?(&1, ["- About you · ", "- 关于你 · "]))
      |> Enum.take(3)
    end)
    |> Enum.take(10)
    |> Enum.map(&(&1 |> String.replace_prefix("- ", "") |> Comma.ProactiveText.slice_utf8(140)))
  end

  defp pregate_notebook(_other), do: []

  defp pregate_standing_memory(entries) when is_list(entries) do
    entries
    |> Enum.flat_map(fn
      %{"text" => text} = entry when is_binary(text) ->
        trimmed = String.trim(text)

        if trimmed == "" do
          []
        else
          kind =
            if is_binary(entry["kind"]) and entry["kind"] != "",
              do: entry["kind"],
              else: "preference"

          prefix = if entry["pinned"] == true, do: "[pinned #{kind}] ", else: "[#{kind}] "
          [Comma.ProactiveText.slice_utf8(prefix <> trimmed, 140)]
        end

      _ ->
        []
    end)
    |> Enum.take(8)
    |> Enum.reduce_while({[], 0}, fn line, {acc, bytes} ->
      next_bytes = bytes + byte_size(line) + 4

      if next_bytes <= 800 do
        {:cont, {[line | acc], next_bytes}}
      else
        {:halt, {acc, bytes}}
      end
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  defp pregate_standing_memory(_other), do: []

  defp slice_utf8(text, max_bytes), do: Comma.ProactiveText.slice_utf8(text, max_bytes)

  # Settles each screened matter by its decision and hands over up to
  # `handoff_limit` (sharing #{@handoffs_per_check} per check with OTP
  # fast-pass) `interrupt`, `ask`, or `signal` matters, ordered by pool
  # priority, earliest due time, then oldest arrival. Matters beyond the limit
  # stay pending for the follow-up check. A single-item `:mail_operation_pending`
  # conflict retries later without blocking healthy sibling matters.
  @doc false
  def route_screened(
        workspace,
        ctx,
        home,
        profile,
        conversation,
        screened,
        now,
        handoff_limit \\ @handoffs_per_check,
        opts \\ []
      ) do
    any_provider_succeeded? = Enum.any?(screened, &provider_succeeded?/1)
    fatal = select_batch_fatal(screened, any_provider_succeeded?)

    cond do
      fatal != nil ->
        fatal

      not any_provider_succeeded? and batch_permanent_provider_outage?(screened) ->
        {:error, {:provider_unavailable, "permanent_provider_error", nil}}

      screened != [] and
          Enum.all?(screened, &match?({_matter, {:error, :dependency_saturated}}, &1)) ->
        {:error, :dependency_saturated}

      true ->
        handoffs =
          Enum.flat_map(screened, fn {matter, result} ->
            settle_screened(ctx, home, profile, conversation, matter, result, now)
          end)

        # Refresh Home conversation after settling batch items so same-batch
        # `resolved` -> `handled`/`close_advice` transitions are visible to Gate 3.
        conversation =
          case ctx do
            %{group_id: group_id} when is_binary(group_id) ->
              case Conversations.get_group_conversation_record(group_id, home) do
                {:ok, %{} = refreshed} -> refreshed
                _ -> conversation
              end

            _ ->
              conversation
          end

        now_dt = DateTime.from_unix!(now, :millisecond)

        {deduped_handoffs, duplicate_handoffs} =
          handoffs
          |> Enum.sort_by(fn {item, _message} ->
            {handoff_pool_rank(pool_for(item, now_dt)), handoff_deadline_ms(item), arrived(item)}
          end)
          |> dedupe_cross_mailbox_handoffs()

        Enum.each(duplicate_handoffs, fn {dup_item, kept_key} ->
          settle_if_pending([dup_item], "duplicate", dup_item["urgency"], dup_item["assessment"],
            of: kept_key
          )
        end)

        meeting_busy =
          if deduped_handoffs == [],
            do: :free,
            else:
              SalixStore.ProactiveKernel.active_meeting_end_ms(calendar_events(profile.id), now)

        {outcomes_rev, _latest_conv, _routed_count} =
          Enum.reduce_while(deduped_handoffs, {[], conversation, 0}, fn {item, message},
                                                                        {acc, conv, routed_count} ->
            result =
              dispose(
                workspace,
                ctx,
                home,
                profile,
                conv,
                item,
                message,
                now,
                meeting_busy,
                opts
              )

            Logger.info(
              "proactive_check disposed decision=#{item["decision"]} role=#{item["role"]} " <>
                "outcome=#{inspect(elem(result, 1))}"
            )

            {next_conv, next_routed} =
              case result do
                {:ok, :routed} ->
                  refreshed_conv =
                    case ctx do
                      %{group_id: group_id} when is_binary(group_id) ->
                        case Conversations.get_group_conversation_record(group_id, home) do
                          {:ok, %{} = refreshed} -> refreshed
                          _ -> conv
                        end

                      _ ->
                        conv
                    end

                  {refreshed_conv, routed_count + 1}

                _ ->
                  {conv, routed_count}
              end

            next_acc = [result | acc]

            cond do
              fatal_dispose_error?(result) ->
                {:halt, {next_acc, next_conv, next_routed}}

              next_routed >= handoff_limit ->
                {:halt, {next_acc, next_conv, next_routed}}

              true ->
                {:cont, {next_acc, next_conv, next_routed}}
            end
          end)

        outcomes = Enum.reverse(outcomes_rev)
        finalize_dispose_outcomes(outcomes, screened)
    end
  end

  defp calendar_events(profile_id) do
    for %{collected: true, items: items} <- MemberSourceItems.current(profile_id),
        item <- items,
        event = ProactiveAttentionSource.calendar_event(item),
        do: event
  end

  @handoff_pool_ranks %{
    "code" => 0,
    "reserve" => 1,
    "prep" => 2,
    "ordinary" => 3,
    "signal" => 4
  }

  defp handoff_pool_rank(pool), do: Map.get(@handoff_pool_ranks, pool, 3)

  defp handoff_deadline_ms(item), do: due_ms(item) || item["prep_start_ms"] || :infinity

  @github_url_scan_re ~r/https:\/\/[^\s<>()\[\]"'）】，。；、]+/iu
  @github_resource_path_re ~r/^\/([A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+)\/(pull|issues|actions\/runs)\/(\d+)(?:\/|$)/i

  @doc false
  def dedupe_cross_mailbox_handoffs(handoffs) when is_list(handoffs) do
    {kept_rev, dup_rev, _seen_mails, _seen_gh} =
      Enum.reduce(handoffs, {[], [], [], %{}}, fn {item, _message} = entry,
                                                  {kept, dups, seen_mails, seen_gh} ->
        gh_key = single_github_resource_key(item)
        item_src = {item["toolkit"], item["sourceId"]}

        gh_dup_key =
          if is_binary(gh_key) do
            case Map.get(seen_gh, gh_key) do
              {kept_src, kept_key} when kept_src != item_src -> kept_key
              _ -> nil
            end
          end

        cond do
          is_binary(gh_dup_key) ->
            {kept, [{item, gh_dup_key} | dups], seen_mails, seen_gh}

          true ->
            case cross_mailbox_signature(item) do
              nil ->
                next_gh = register_github_key(seen_gh, gh_key, {item_src, item_key(item)})
                {[entry | kept], dups, seen_mails, next_gh}

              {source_id, untrusted?, subject, ts_ms, sender, body_sig} ->
                match =
                  Enum.find(seen_mails, fn {kept_source, kept_untrusted?, kept_subject, kept_ts,
                                            kept_sender, kept_body, _kept_key} ->
                    same_partition? = kept_untrusted? == untrusted?

                    same_window? =
                      same_partition? and kept_subject == subject and
                        abs(kept_ts - ts_ms) <= @cross_mailbox_dedup_ms

                    cross_mailbox? = kept_source != source_id and same_window?

                    same_mailbox_burst? =
                      kept_source == source_id and same_window? and
                        is_binary(sender) and sender != "" and kept_sender == sender and
                        is_binary(body_sig) and body_sig != "" and kept_body == body_sig

                    cross_mailbox? or same_mailbox_burst?
                  end)

                case match do
                  {_kept_source, _ku, _kept_subject, _kept_ts, _ks, _kb, kept_key} ->
                    {kept, [{item, kept_key} | dups], seen_mails, seen_gh}

                  nil ->
                    k = item_key(item)
                    next_gh = register_github_key(seen_gh, gh_key, {item_src, k})

                    {[entry | kept], dups,
                     [{source_id, untrusted?, subject, ts_ms, sender, body_sig, k} | seen_mails],
                     next_gh}
                end
            end
        end
      end)

    {Enum.reverse(kept_rev), Enum.reverse(dup_rev)}
  end

  defp register_github_key(seen_gh, key, entry) when is_binary(key),
    do: Map.put_new(seen_gh, key, entry)

  defp register_github_key(seen_gh, _key, _entry), do: seen_gh

  # Only trusted, non-synthetic, non-code items with one unambiguous canonical
  # GitHub PR/issue/actions-run resource participate in cross-source dedup.
  defp single_github_resource_key(item) when is_map(item) do
    if synthetic?(item) or code?(item) or ProactiveTrust.untrusted?(item) do
      nil
    else
      case canonical_github_url_key(item["url"]) do
        key when is_binary(key) ->
          key

        nil ->
          keys =
            [item["title"], item["excerpt"]]
            |> Enum.filter(&is_binary/1)
            |> Enum.flat_map(&scan_canonical_github_keys/1)
            |> Enum.uniq()

          case keys do
            [only_key] -> only_key
            _ -> nil
          end
      end
    end
  end

  defp single_github_resource_key(_item), do: nil

  defp scan_canonical_github_keys(text) do
    Regex.scan(@github_url_scan_re, text)
    |> Enum.map(&hd/1)
    |> Enum.map(&Comma.ProactiveText.strip_trailing_url_punct/1)
    |> Enum.map(&canonical_github_url_key/1)
    |> Enum.reject(&is_nil/1)
  end

  defp canonical_github_url_key(url) when is_binary(url) do
    case URI.parse(String.trim(url)) do
      %URI{scheme: "https", host: host, path: path}
      when is_binary(host) and is_binary(path) ->
        if String.downcase(host) == "github.com" do
          case Regex.run(@github_resource_path_re, path) do
            [_, repo, kind, id] ->
              "gh:#{String.downcase(repo)}/#{String.downcase(kind)}/#{id}"

            _ ->
              nil
          end
        end

      _ ->
        nil
    end
  end

  defp canonical_github_url_key(_), do: nil

  defp cross_mailbox_signature(%{"toolkit" => toolkit} = item)
       when toolkit in ~w(gmail outlook) do
    if synthetic?(item) or code?(item) do
      nil
    else
      subject = normalize_mail_subject(item["title"])
      source_id = item["sourceId"]
      ts_ms = mail_dedup_ms(item)

      if is_binary(source_id) and source_id != "" and String.length(subject) >= 8 and
           is_integer(ts_ms) do
        untrusted? = ProactiveTrust.untrusted?(item)

        sender =
          (get_in(item, ["facts", "sender"]) || get_in(item, ["facts", "from"]) || "")
          |> to_string()
          |> String.downcase()
          |> String.trim()

        body_sig = independent_mail_body_signature(item, subject)

        {source_id, untrusted?, subject, ts_ms, sender, body_sig}
      end
    end
  end

  defp cross_mailbox_signature(_item), do: nil

  @mail_meta_header_re ~r/^(?:sender|to|subject):\s*/i
  @mail_complete_body_label_re ~r/^(?:messageText|body):\s*/
  @mail_preview_body_label_re ~r/^(?:bodyPreview|snippet):\s*/

  # Same-mailbox bursts require complete, independent substantive body text
  # beyond leading projected headers (`sender`/`to`/`subject`) and the subject
  # itself: truncated bodies, unread attachments, preview-only contexts, and
  # header-only contexts never collapse, and body lines like `Date:` stay intact.
  defp independent_mail_body_signature(item, subject) do
    ctx = if is_map(item["context"]), do: item["context"], else: %{}
    ctx_text = ctx["text"]
    norm_title = normalize_mail_text(item["title"] || "")

    cond do
      ctx["truncated"] == true or ctx["attachments"] == "unread" or ctx["scope"] == "snippet" ->
        nil

      is_binary(ctx_text) and String.trim(ctx_text) != "" ->
        remaining =
          ctx_text
          |> String.split(~r/\r?\n/)
          |> Enum.drop_while(&Regex.match?(@mail_meta_header_re, String.trim_leading(&1)))

        case remaining do
          [] ->
            nil

          [first | rest] ->
            first_trimmed = String.trim_leading(first)

            if ctx["scope"] == "record_excerpt" and
                 Regex.match?(@mail_preview_body_label_re, first_trimmed) do
              nil
            else
              first_clean = Regex.replace(@mail_complete_body_label_re, first_trimmed, "")

              body =
                [first_clean | rest]
                |> Enum.join(" ")
                |> normalize_mail_text()

              if body != "" and body != subject and body != norm_title, do: body
            end
        end

      is_binary(item["excerpt"]) ->
        norm_excerpt = normalize_mail_text(item["excerpt"])

        if norm_excerpt != "" and norm_excerpt != subject and norm_excerpt != norm_title do
          norm_excerpt
        end

      true ->
        nil
    end
  end

  defp normalize_mail_text(text) when is_binary(text) do
    text
    |> String.downcase()
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
  end

  defp normalize_mail_subject(title) when is_binary(title) do
    title
    |> String.trim()
    |> strip_mail_subject_prefixes()
    |> String.downcase()
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
  end

  defp normalize_mail_subject(_other), do: ""

  defp strip_mail_subject_prefixes(text) do
    stripped = Regex.replace(~r/^(?:(?:re|fwd?|回复|转发)\s*[:：]\s*)+/iu, text, "")
    if stripped == text, do: text, else: strip_mail_subject_prefixes(String.trim(stripped))
  end

  defp mail_dedup_ms(item) do
    case ProactiveAttentionSource.age_from(item) do
      %DateTime{} = dt ->
        DateTime.to_unix(dt, :millisecond)

      _ ->
        case item["arrivedAt"] do
          %DateTime{} = dt -> DateTime.to_unix(dt, :millisecond)
          _ -> nil
        end
    end
  end

  # One screened matter: settled now, or a handoff to dispose.
  defp settle_screened(ctx, home, profile, conversation, matter, result, now) do
    case result do
      {:ok, {:handoff, item, message}} ->
        Logger.info("proactive_attention decision=#{item["decision"]} routed=true")
        [{item, message}]

      {:ok, {tag, decision, assessment}} when tag in [:settle, :settle_local] ->
        Logger.info("proactive_attention decision=#{decision} routed=false")

        veto = assessment["veto"]
        if is_binary(veto), do: Logger.info("proactive_attention_veto reason=#{veto}")

        outcome =
          if decision == "resolved", do: "resolved", else: outcome(assessment["role"])

        if decision == "resolved" do
          settle([matter], outcome, @urgency[decision], Map.delete(assessment, "reason"),
            decision: decision,
            reason: assessment["reason"],
            due_at: due_wake_for(matter, assessment, now, Map.get(profile, :timezone))
          )

          if not synthetic?(matter) do
            reconcile_resolved_interaction(
              ctx,
              home,
              profile,
              conversation,
              matter,
              assessment,
              now
            )

            resolve_opts =
              if is_binary(matter["sourceId"]) and matter["sourceId"] != "",
                do: [
                  now: DateTime.from_unix!(now * 1_000, :microsecond),
                  source_id: matter["sourceId"]
                ],
                else: [now: DateTime.from_unix!(now * 1_000, :microsecond)]

            _ = Comma.OpenThreads.resolve_by_url(profile.id, matter["url"], resolve_opts)
          end
        else
          if assessment["scope_rule_mixed"] == true do
            settle_mixed_scope_matter(conversation, profile, matter, decision, assessment, now)
          else
            {_updated, settled_ids} =
              settle_if_pending_with_ids(
                [matter],
                outcome,
                @urgency[decision],
                Map.delete(assessment, "reason"),
                decision: decision,
                reason: assessment["reason"],
                due_at: due_wake_for(matter, assessment, now, Map.get(profile, :timezone))
              )

            if primary_record_settled?(matter, settled_ids) do
              maybe_record_assigned_obligation(profile, matter, assessment, now)
            end
          end
        end

        []

      {:ok, :unclear} ->
        # The evidence could not tell, so nothing settles. The matter is
        # screened again, a bounded number of times.
        retry([matter])
        []

      {:error, reason} when reason in [:invalid_attention_decision, :invalid_briefing_content] ->
        # An unusable answer decides nothing: the items keep waiting and are
        # screened again, a bounded number of times, instead of discarding other
        # matters in the batch.
        retry([matter])
        []

      {:error, :dependency_saturated} ->
        # Leave saturated items pending untouched while other matters settle.
        Logger.warning(
          "proactive_check judgment_saturated items=#{length(ProactiveMatters.items([matter]))}"
        )

        []

      {:error, :batch_aborted} ->
        []

      {:error, {:provider_unavailable, provider_reason, _retry_after_ms}}
      when provider_reason in ["http_403", "http_404"] ->
        # Reached only when peer matters in the same batch succeeded, indicating
        # a content/item-specific 403/404 rather than an account-wide outage.
        Logger.warning(
          "proactive_check judgment_failed reason=#{provider_reason} " <>
            "items=#{length(ProactiveMatters.items([matter]))}"
        )

        failed([matter], {:model_error, "permanent_provider_error"})
        []

      {:error, reason} ->
        # The model could not finish (a timeout or an item-level permanent
        # provider error). The items stay pending with the failure counted and
        # are screened again after a backoff (`batch/2`).
        Logger.warning(
          "proactive_check judgment_failed reason=#{inspect(reason, limit: 3)} " <>
            "items=#{length(ProactiveMatters.items([matter]))}"
        )

        failed([matter], reason)
        []
    end
  end

  @doc false
  def settle_mixed_scope_matter(conversation, profile, matter, decision, _assessment, now) do
    scope_rules = MailInteraction.active_scope_rules(conversation, profile.user_id, now)

    ProactiveMatters.items([matter])
    |> Enum.each(fn member ->
      scope_key = SalixIM.ProactiveScope.key_from_item(member)
      rule = if is_binary(scope_key), do: Map.get(scope_rules, scope_key), else: nil
      standalone = Map.delete(member, "members")

      case rule do
        %{"mode" => "brief_only"} = r ->
          label = r["label"] || scope_key

          member_assessment = %{
            "role" => "reference",
            "link" => "subscribed",
            "cost" => "",
            "due" => nil,
            "reversible" => true,
            "repeats" => false,
            "code" => false,
            "quietReason" => "scope_brief_only",
            "scope_brief_only" => true,
            "scope_key" => scope_key,
            "scope_label" => label
          }

          settle_if_pending_with_ids(
            [standalone],
            outcome("reference"),
            @urgency[decision],
            member_assessment,
            decision: decision,
            reason: "Downgraded to daily brief by owner scope rule (#{label})",
            due_at: nil
          )

        %{"mode" => "muted"} = r ->
          label = r["label"] || scope_key

          member_assessment = %{
            "role" => "reference",
            "link" => "subscribed",
            "cost" => "",
            "due" => nil,
            "reversible" => true,
            "repeats" => false,
            "code" => false,
            "quietReason" => "scope_muted",
            "scope_muted" => true,
            "scope_key" => scope_key,
            "scope_label" => label
          }

          settle_if_pending_with_ids(
            [standalone],
            outcome("reference"),
            @urgency[decision],
            member_assessment,
            decision: decision,
            reason: "Muted by owner scope rule (#{label})",
            due_at: nil
          )

        _ ->
          :ok
      end
    end)
  end

  defp reconcile_resolved_interaction(
         %{group_id: group_id, agent_id: agent_id},
         home,
         %RecommendationProfile{user_id: owner} = profile,
         conversation,
         matter,
         assessment,
         now_ms
       )
       when is_binary(group_id) and is_binary(agent_id) and is_binary(home) and is_binary(owner) and
              is_map(conversation) do
    fresh_conversation =
      case Conversations.get_group_conversation_record(group_id, home) do
        {:ok, %{} = conv} -> conv
        _ -> conversation
      end

    entries = MailInteraction.entries(fresh_conversation)

    candidate_keys =
      [
        if(is_binary(matter["sourceId"]), do: item_key(matter)),
        get_in(assessment, ["continues", "key"])
      ]
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()

    resolution =
      %{
        "kind" => "resolved",
        "title" => clip_resolution_text(matter["title"], 160),
        "url" => matter["url"],
        "summary" =>
          clip_resolution_text(
            assessment["reason"] || matter["excerpt"] || matter["title"],
            300
          )
      }
      |> Enum.reject(fn {_k, v} -> v in [nil, ""] end)
      |> Map.new()

    quiet_until_ms =
      quiet_hours_until_ms(Map.get(profile, :timezone), %{}, "ordinary", now_ms)

    Enum.each(candidate_keys, fn key ->
      case entries[key] do
        %{
          "owner_id" => ^owner,
          "state" => "active",
          "automatic" => true,
          "generation" => generation
        } = entry
        when is_integer(generation) ->
          if is_nil(entry["task_id"]) and is_nil(entry["schedule_id"]) do
            obs =
              :crypto.hash(
                :sha256,
                "#{key}:#{generation}:#{matter["sourceVersion"] || matter["id"]}"
              )
              |> Base.encode16(case: :lower)
              |> binary_part(0, 24)

            case advised_owner_text(group_id, home, agent_id, key, entry) do
              {:ok, prior_advice} ->
                if owner_replied_in_evidence?(matter) do
                  _ =
                    ConversationServer.mail_interaction(group_id, home, owner, agent_id, %{
                      "action" => "handled",
                      "key" => key,
                      "generation" => generation,
                      "request_id" => "resolved_owner_replied:" <> obs,
                      "resolution" => Map.put(resolution, "owner_replied", true)
                    })
                else
                  closure_text = closure_summary(matter, assessment, entry)

                  if is_integer(quiet_until_ms) do
                    # Overnight closure: close MailInteraction atomically right now
                    # (cancelling unread IM fallback and preventing stale follow-ups)
                    # and deliver the pre-rendered closure note at 09:00 local with
                    # zero LLM re-screening.
                    case ConversationServer.mail_interaction(group_id, home, owner, agent_id, %{
                           "action" => "handled",
                           "key" => key,
                           "generation" => generation,
                           "request_id" => "close_advice_quiet:" <> obs,
                           "resolution" => Map.put(resolution, "advice_closed", true)
                         }) do
                      {:ok, _} ->
                        _ =
                          CommaWeb.ProactiveDeferredDelivery.enqueue_close_advice(
                            %{
                              "workspace_id" => profile.workspace_id,
                              "group_id" => group_id,
                              "home_id" => home,
                              "owner_id" => owner,
                              "router_agent_id" => agent_id,
                              "key" => key,
                              "obs" => obs,
                              "subject" => entry["subject"] || matter["title"] || "",
                              "url" => matter["url"] || entry["source_url"],
                              "closure_text" => closure_text,
                              "prior_advice" => clip_resolution_text(prior_advice, 400),
                              "resolution" => resolution
                            },
                            quiet_until_ms
                          )

                        Logger.info(
                          "proactive_check closed_advice_deferred key=#{key} generation=#{generation} deliver_at=#{quiet_until_ms}"
                        )

                      _ ->
                        :ok
                    end
                  else
                    close_cmd = %{
                      "action" => "close_advice",
                      "key" => key,
                      "generation" => generation,
                      "request_id" => "close_advice:" <> obs,
                      "text" => closure_text,
                      "prior_advice" => clip_resolution_text(prior_advice, 400),
                      "resolution" => resolution
                    }

                    case ConversationServer.mail_interaction(
                           group_id,
                           home,
                           owner,
                           agent_id,
                           close_cmd
                         ) do
                      {:ok, _} ->
                        Logger.info(
                          "proactive_check closed_advice key=#{key} generation=#{generation}"
                        )

                      {:error, :proactive_disabled} ->
                        _ =
                          ConversationServer.mail_interaction(group_id, home, owner, agent_id, %{
                            "action" => "handled",
                            "key" => key,
                            "generation" => generation,
                            "request_id" => "resolved:" <> obs,
                            "resolution" => resolution
                          })

                      _ ->
                        :ok
                    end
                  end
                end

              :not_advised ->
                _ =
                  ConversationServer.mail_interaction(group_id, home, owner, agent_id, %{
                    "action" => "handled",
                    "key" => key,
                    "generation" => generation,
                    "request_id" => "resolved:" <> obs,
                    "resolution" => resolution
                  })
            end
          end

        _ ->
          :ok
      end
    end)

    :ok
  rescue
    _ -> :ok
  end

  defp reconcile_resolved_interaction(
         _ctx,
         _home,
         _profile,
         _conversation,
         _matter,
         _assessment,
         _now_ms
       ),
       do: :ok

  defp advised_owner_text(group_id, home, agent_id, key, entry) do
    if get_in(entry, ["decision", "decision"]) == "notify" do
      cond do
        is_binary(entry["home_message_id"]) and entry["home_message_id"] != "" ->
          {:ok,
           lookup_home_message_text(group_id, home, entry["home_message_id"]) ||
             entry["subject"] || ""}

        is_integer(entry["presented_seq"]) and entry["presented_seq"] > 0 ->
          case Conversations.list_group_conversation_message_page(group_id, home,
                 after: entry["presented_seq"],
                 limit: 30
               ) do
            {:ok, %{"messages" => messages}} when is_list(messages) ->
              after_presented =
                Enum.filter(
                  messages,
                  &(is_integer(&1["seq"]) and &1["seq"] > entry["presented_seq"])
                )

              case ProactiveUnreadFallback.find_reminder_message(after_presented, agent_id, key) do
                {:ok, _seq, text} -> {:ok, text}
                :not_found -> :not_advised
              end

            _ ->
              :not_advised
          end

        true ->
          :not_advised
      end
    else
      :not_advised
    end
  end

  defp lookup_home_message_text(group_id, home, message_id) do
    case Conversations.get_group_conversation_message(group_id, home, message_id) do
      {:ok, %{"content" => blocks}} when is_list(blocks) ->
        blocks
        |> Enum.reject(&SalixIM.ConversationQuestion.fallback?/1)
        |> Enum.flat_map(fn
          %{"type" => "text", "text" => text} when is_binary(text) -> [String.trim(text)]
          _ -> []
        end)
        |> Enum.reject(&(&1 == ""))
        |> Enum.join("\n\n")
        |> case do
          "" -> nil
          text -> text
        end

      _ ->
        nil
    end
  end

  defp owner_replied_in_evidence?(matter) when is_map(matter) do
    matter
    |> Map.get("linked")
    |> List.wrap()
    |> Enum.any?(fn
      %{"kind" => "slack_channel_after"} -> false
      %{"owner_replied" => true} -> true
      %{"ownerReplied" => true} -> true
      _ -> false
    end)
  end

  defp owner_replied_in_evidence?(_matter), do: false

  defp closure_summary(matter, assessment, entry) do
    summary =
      [assessment["reason"], matter["title"], matter["excerpt"], entry["subject"]]
      |> Enum.find(&(is_binary(&1) and String.trim(&1) != ""))
      |> Kernel.||("Previously advised matter is now resolved.")
      |> String.trim()

    clip_resolution_text(summary, 1_000)
  end

  defp clip_resolution_text(text, max) when is_binary(text) do
    trimmed = String.trim(text)

    if String.length(trimmed) > max,
      do: String.slice(trimmed, 0, max - 1) <> "…",
      else: trimmed
  end

  defp clip_resolution_text(_other, _max), do: nil

  defp summary(outcomes, screened) do
    results = Enum.map(outcomes, &elem(&1, 1))

    cond do
      :routed in results -> :routed
      :off in results -> :off
      :deferred in results -> :deferred
      Enum.any?(screened, &match?({_, {:error, _}}, &1)) -> :deferred
      :withdrawn in results -> :withdrawn
      true -> :quiet
    end
  end

  defp due_ms(item) do
    with due when is_binary(due) <- get_in(item, ["assessment", "due"]),
         {:ok, at, _offset} <- DateTime.from_iso8601(due),
         do: DateTime.to_unix(at, :millisecond),
         else: (_ -> nil)
  end

  defp failed_judgment?(:model_timed_out), do: true
  defp failed_judgment?({:model_error, "permanent_provider_error"}), do: true
  defp failed_judgment?(_reason), do: false

  defp batch_fatal_error?(reason) do
    not failed_judgment?(reason) and
      reason not in [
        :invalid_attention_decision,
        :invalid_briefing_content,
        :dependency_saturated,
        :batch_aborted
      ]
  end

  defp provider_succeeded?({_matter, {:ok, {:handoff, _item, _message}}}), do: true
  defp provider_succeeded?({_matter, {:ok, {:settle, _decision, _assessment}}}), do: true
  defp provider_succeeded?({_matter, {:ok, :unclear}}), do: true
  defp provider_succeeded?(_entry), do: false

  # Order-independent batch fatal selection so concurrent async_stream errors
  # map deterministically to Oban recovery actions:
  #   1. Billing denial (cancel)
  #   2. Account-level provider unavailability (snooze, longest clamped backoff first)
  #   3. Other batch-fatal errors (fast Oban retry)
  defp select_batch_fatal(screened, any_provider_succeeded?) do
    screened
    |> Enum.flat_map(fn
      {_matter, {:error, reason} = error} ->
        case batch_fatal_rank(reason, any_provider_succeeded?) do
          nil -> []
          rank -> [{rank, error}]
        end

      _ ->
        []
    end)
    |> Enum.min_by(&elem(&1, 0), fn -> nil end)
    |> case do
      {_rank, error} -> error
      nil -> nil
    end
  end

  defp batch_fatal_rank(reason, any_provider_succeeded?) do
    cond do
      not batch_fatal_error?(reason) ->
        nil

      item_or_account_provider_error?(reason) and any_provider_succeeded? ->
        nil

      ProactiveSourceError.billing_denied?(reason) ->
        rank = if reason == :insufficient_credits, do: 0, else: 1
        {1, rank, inspect(reason)}

      match?({:billing_unavailable, _}, reason) ->
        {3, 0, inspect(reason)}

      match?({:provider_unavailable, _, _}, reason) ->
        {:provider_unavailable, provider_reason, retry_after_ms} = reason
        {2, -provider_snooze_seconds(retry_after_ms), inspect(provider_reason)}

      true ->
        {3, 1, inspect(reason)}
    end
  end

  defp item_or_account_provider_error?({:provider_unavailable, reason, _retry_after_ms})
       when reason in ["http_403", "http_404"],
       do: true

  defp item_or_account_provider_error?(_reason), do: false

  defp batch_permanent_provider_outage?(screened) do
    llm_results =
      Enum.reject(screened, fn
        {_m, {:ok, {:settle_local, _, _}}} -> true
        {_m, {:error, :batch_aborted}} -> true
        _ -> false
      end)

    length(llm_results) >= 2 and
      Enum.all?(
        llm_results,
        &match?({_m, {:error, {:model_error, "permanent_provider_error"}}}, &1)
      )
  end

  defp abort_batch_error?({:error, :insufficient_credits}), do: true
  defp abort_batch_error?({:error, {:billing_unavailable, _}}), do: true

  defp abort_batch_error?({:error, {:model_error, reason}})
       when reason in ["retryable_provider_error", "transport_error"],
       do: true

  defp abort_batch_error?({:error, {:provider_unavailable, reason, _}}),
    do: reason not in ["http_403", "http_404"]

  defp abort_batch_error?(_result), do: false

  @doc false
  def transient_outage_snooze_seconds(attempt) when is_integer(attempt) and attempt >= 1 do
    step = min(attempt - 1, 6)
    min(@provider_snooze_min_s * Integer.pow(2, step), @provider_snooze_max_s)
  end

  def transient_outage_snooze_seconds(_attempt), do: @provider_snooze_min_s

  @doc false
  def provider_snooze_seconds(retry_after_ms)
      when is_integer(retry_after_ms) and retry_after_ms > 0 do
    retry_after_ms
    |> div(1000)
    |> max(@provider_snooze_min_s)
    |> min(@provider_snooze_max_s)
  end

  def provider_snooze_seconds(_retry_after_ms), do: @provider_snooze_default_s

  @doc false
  def job_error_disposition(reason, attempt, fallback_error \\ nil) do
    attempt = if is_integer(attempt) and attempt > 0, do: attempt, else: 1
    error = fallback_error || {:error, reason}

    cond do
      ProactiveSourceError.billing_denied?(reason) ->
        {:cancel, reason}

      ProactiveSourceError.permanent_provider_error?(reason) ->
        {:cancel, reason}

      match?({:provider_unavailable, _, _}, reason) ->
        {:provider_unavailable, _provider_reason, retry_after_ms} = reason

        if attempt <= @max_provider_snoozes,
          do: {:snooze, provider_snooze_seconds(retry_after_ms)},
          else: {:cancel, reason}

      match?(
        {:model_error, model_reason}
        when model_reason in ["retryable_provider_error", "transport_error"],
        reason
      ) ->
        if attempt <= @max_provider_snoozes,
          do: {:snooze, transient_outage_snooze_seconds(attempt)},
          else: {:cancel, reason}

      true ->
        error
    end
  end

  @doc false
  def next_failure_attention(attention, reason, single_item?, now) do
    attention = attention || %{}
    next_failures = (attention["failures"] || 0) + 1

    isolated? =
      single_item? and
        (next_failures >= 2 or reason == {:model_error, "permanent_provider_error"})

    %{
      "outcome" => "retry",
      "attempts" => attention["attempts"] || 0,
      "failures" => next_failures,
      "isolated" => isolated?,
      "at" => now
    }
  end

  # A failed screening of these items. A single item that hits an item-level
  # permanent provider error or fails repeatedly (`failures >= 2`) is marked
  # `isolated`: the model cannot answer it, and it keeps being retried at its
  # backoff, visible in the owner's notebook.
  defp failed(items, reason) do
    now = SystemsClock.system_time(:millisecond)

    {synth, records} =
      items
      |> ProactiveMatters.items()
      |> Enum.split_with(&synthetic?/1)

    defer_synthetic_retry(synth, now)

    single_item? = length(records) == 1

    Enum.each(records, fn item ->
      MemberSourceItems.settle_if_pending(
        [item["record"]],
        next_failure_attention(item["record"].attention, reason, single_item?, now)
      )
    end)
  end

  @prep_retry_backoff_ms 180_000

  defp defer_synthetic_retry(items, now_ms) do
    Enum.each(items, fn
      %{"meeting_prep" => true} = item ->
        next_at = now_ms + @prep_retry_backoff_ms
        prep_cutoff = prep_window_cutoff(item)

        if is_integer(prep_cutoff) and next_at > prep_cutoff do
          CommaWeb.ProactiveMeetingPrep.mark_checked(item, now_ms)
        else
          CommaWeb.ProactiveMeetingPrep.mark_deferred(item, next_at, now_ms)
        end

      _other ->
        :ok
    end)
  end

  defp synthetic?(item), do: item["meeting_prep"] == true

  defp signal_only?(item),
    do: synthetic?(item) or ProactiveAttentionSource.promotion_rescue?(item)

  defp failures(view), do: get_in(view, ["record", Access.key(:attention), "failures"]) || 0

  # How long items wait after their latest failed judgment: 15 minutes,
  # doubling with each failure, at most 6 hours.
  defp failure_backoff(failures),
    do: min(@failure_backoff_ms * Integer.pow(2, max(failures - 1, 0)), @failure_backoff_max_ms)

  # The items one check judges. Items a failed judgment returned are judged
  # apart from new arrivals, so an item the model cannot answer does not hold
  # back the rest: new arrivals and woken items every time; the returned
  # items once their backoff passed and nothing new waits, or they waited an
  # hour longer, fewest failures first, in a batch that halves with each
  # failure, so an item that keeps failing ends up judged alone.
  @doc false
  def batch(views, now) do
    at = &(get_in(&1, ["record", Access.key(:attention), "at"]) || 0)

    {new, retried} = Enum.split_with(views, &(failures(&1) == 0))
    ready = Enum.filter(retried, &(at.(&1) + failure_backoff(failures(&1)) <= now))

    overdue =
      Enum.any?(ready, &(at.(&1) + failure_backoff(failures(&1)) + @retry_after_ms <= now))

    retry_slice =
      if ready != [] and (new == [] or overdue) do
        ready = Enum.sort_by(ready, &failures/1)
        least = failures(hd(ready))
        Enum.take(ready, max(div(length(ready), Integer.pow(2, least)), 1))
      else
        []
      end

    fresh_slots = max(@judged_limit - length(retry_slice), 0)
    Enum.take(new, fresh_slots) ++ retry_slice
  end

  @quiet_start_hour 22
  @quiet_end_hour 9
  @quiet_pierce_due_ms 2 * 3_600_000
  @quiet_pierce_irreversible_due_ms 6 * 3_600_000

  # What happens to a matter the screening decided to hand over: a handoff
  # only when it is routable, not a copy of one handed over, and both its
  # handoff and its notification could be spent now. Otherwise it settles
  # with why and when it can be judged again.
  defp dispose(
         workspace,
         ctx,
         home,
         profile,
         conversation,
         item,
         message,
         now_ms,
         meeting_busy,
         opts \\ []
       ) do
    owner = profile.user_id
    now = DateTime.from_unix!(now_ms, :millisecond)
    key = item_key(item)

    pool = pool_for(item, now)
    item = Map.put(item, "pool", pool)

    busy_until_ms =
      if pool == "prep" do
        nil
      else
        SalixStore.ProactiveKernel.effective_busy_until(
          pool_atom(pool),
          case meeting_busy do
            {:busy, until_ms} -> until_ms
            _ -> nil
          end
        )
      end

    timezone = Map.get(profile, :timezone)
    routed_entries = MailInteraction.entries(conversation)

    cond do
      not routable?(item) ->
        # Someone else has the next move, or it only informs the owner. A
        # matter with a due time is looked at again as it comes near.
        {_updated, settled_ids} =
          settle_if_pending_with_ids(
            [item],
            outcome(item["role"]),
            item["urgency"],
            item["assessment"],
            due_at: due_wake_for(item, item["assessment"], now_ms, timezone)
          )

        if primary_record_settled?(item, settled_ids) do
          maybe_record_assigned_obligation(profile, item, item["assessment"], now_ms)
        end

        {:ok, :quiet}

      already_routed?(routed_entries, MapSet.new(), item) ->
        case ensure_routed_earlier_fallback(workspace, home, owner, routed_entries, item) do
          :ok ->
            settle_if_pending([item], "routed_earlier")
            {:ok, :quiet}

          {:error, _key, reason} ->
            {:error, {:unread_fallback_enqueue_failed, reason}}
        end

      repeat = repeated(conversation, owner, key, item, now_ms) ->
        settle_if_pending([item], "duplicate", item["urgency"], item["assessment"], of: repeat)
        {:ok, :quiet}

      pool == "code" and ProactiveOtpFastPath.freshness(item, now_ms) == :expired ->
        settle_if_pending([item], "quiet", item["urgency"], item["assessment"],
          pool: pool,
          decision: item["decision"],
          reason: "Verification code expired (> 10 minutes old)"
        )

        {:ok, :quiet}

      is_integer(quiet_until_ms = quiet_hours_until_ms(timezone, item, pool, now_ms)) ->
        defer_and_record_obligation(
          profile,
          item,
          pool,
          "quiet_hours",
          quiet_until_ms,
          busy_until_ms,
          now_ms,
          timezone
        )

      is_integer(busy_until_ms) ->
        defer_and_record_obligation(
          profile,
          item,
          pool,
          "in_meeting",
          now_ms,
          busy_until_ms,
          now_ms,
          timezone
        )

      true ->
        result =
          route_judged(
            workspace,
            ctx,
            home,
            profile,
            conversation,
            item,
            message,
            now_ms,
            opts
          )

        if result == {:ok, :routed} do
          maybe_record_assigned_obligation(profile, item, item["assessment"], now_ms)
        end

        result
    end
  end

  defp defer_and_record_obligation(
         profile,
         item,
         pool,
         reason,
         opens_at,
         busy_until_ms,
         now_ms,
         timezone
       ) do
    case defer_handoff_with_primary(item, pool, reason, opens_at, busy_until_ms, now_ms, timezone) do
      {:ok, :deferred, primary_settled?} ->
        if primary_settled? do
          maybe_record_assigned_obligation(profile, item, item["assessment"], now_ms)
        end

        {:ok, :deferred}

      {:ok, :withdrawn} ->
        {:ok, :withdrawn}
    end
  end

  defp defer_handoff_with_primary(item, pool, reason, opens_at, busy_until_ms, now_ms, timezone) do
    next_at =
      if reason == "quiet_hours" do
        item_due_ms = due_ms(item)

        pierce_at =
          if is_integer(item_due_ms) and item_due_ms - @quiet_pierce_due_ms > now_ms,
            do: item_due_ms - @quiet_pierce_due_ms,
            else: opens_at

        base = min(opens_at, pierce_at)
        if is_integer(busy_until_ms) and busy_until_ms > base, do: busy_until_ms, else: base
      else
        %{next_at: scheduled} =
          SalixStore.ProactiveKernel.schedule_deferral(
            %{
              opens_at: opens_at,
              busy_until_ms: busy_until_ms,
              role: item["role"],
              due_ms: due_ms(item),
              reserve_window_at:
                MailInteraction.reserve_window_at(item["assessment"] || %{}, now_ms)
            },
            now_ms
          )

        scheduled
      end

    Logger.info(
      "proactive_check deferred urgency=#{item["urgency"]} pool=#{pool} " <>
        "reason=#{reason} next_at=#{next_at}"
    )

    {updated, settled_ids} =
      settle_if_pending_with_ids([item], "deferred", item["urgency"], item["assessment"],
        reason: reason,
        next_at: next_at,
        # Keep the matter's own due time as a separate wake alongside `next_at`.
        due_at: due_wake_for(item, item["assessment"], now_ms, timezone),
        pool: pool
      )

    if updated == 0 do
      Logger.info("proactive_check defer_skipped_settled pool=#{pool} reason=#{reason}")
      {:ok, :withdrawn}
    else
      {:ok, :deferred, primary_record_settled?(item, settled_ids)}
    end
  end

  defp route_judged(
         workspace,
         ctx,
         home,
         profile,
         conversation,
         item,
         message,
         now_ms,
         opts
       ) do
    # The judgment read the item before a model call. It is routed only if it
    # still waits unchanged: revocation, a source turned off or a newer
    # collection may have withdrawn it meanwhile.
    # Provider reads happen before the item rows are locked.
    # The links the screening read travel as `linked`, and GitHub/Slack links
    # are re-checked once right before handoff so mid-screening merges or
    # replies attach only changed/new entries as `linked_after_screening`.
    # A matter whose links were not read before the screening is read now as
    # `linked_after_screening`, evidence the screening did not have, for which
    # the Router may withhold the matter.
    direct_code? = direct_code_eligible?(item, message, now_ms)

    evidence =
      cond do
        direct_code? ->
          %{}

        Map.has_key?(item, "linked") ->
          recheck_linked(workspace, profile, item)

        true ->
          %{
            "linked_after_screening" =>
              CommaWeb.ProactiveEvidence.linked(
                workspace,
                profile.user_id,
                profile.sources,
                item
              )
          }
      end

    evidence =
      if not direct_code? and is_list(item["research"]) and item["research"] != [],
        do: Map.put(evidence, "research", item["research"]),
        else: evidence

    evidence =
      if direct_code? do
        evidence
      else
        case CommaWeb.ProactiveExecution.resolve(
               workspace,
               ctx.group_id,
               profile.user_id,
               item,
               evidence
             ) do
          %{} = execution -> Map.put(evidence, "execution", execution)
          nil -> evidence
        end
      end

    app_active? = if(direct_code?, do: false, else: Comma.Accounts.present?(profile.user_id))

    evidence =
      if direct_code? do
        evidence
      else
        Map.put(evidence, "delivery", %{
          "app_active" => app_active?,
          "personal_targets" =>
            CommaWeb.ProactiveDelivery.personal_targets(workspace, profile.user_id),
          "notebook" => CommaWeb.ProactiveNotebook.locate(workspace, profile.user_id)
        })
      end

    entries = MailInteraction.entries(conversation)
    {key, _obs, current} = resolve_route_entry(entries, item, profile.user_id)
    item_continues = continues(item, key)
    snapshot_tail_seq = Keyword.get(opts, :snapshot_tail_seq)

    delivery_mode =
      ProactiveDirectHome.delivery_mode(%{
        direct_code?: direct_code?,
        item: item,
        message: message,
        evidence: evidence,
        conversation: conversation,
        current: current,
        continues: item_continues,
        group_id: ctx.group_id,
        home: home,
        snapshot_tail_seq: snapshot_tail_seq
      })

    {message, evidence} =
      if delivery_mode == :direct do
        CommaWeb.ProactiveBriefing.enrich(
          workspace,
          ctx,
          profile,
          item,
          message,
          evidence,
          Keyword.put(opts, :direct_code?, direct_code?)
        )
      else
        {message, evidence}
      end

    route_opts = [
      delivery_mode: delivery_mode,
      profile: profile,
      snapshot_tail_seq: snapshot_tail_seq
    ]

    _ = CommaWeb.ProactiveUnreadFallback.ensure_read_baseline(workspace)

    routed =
      case item do
        %{"meeting_prep" => true, "record" => %MemberSourceItem{} = record} ->
          MemberSourceItems.while_current(record, fn ->
            route(ctx, home, profile.user_id, conversation, item, message, evidence, route_opts)
          end)

        %{"meeting_prep" => true} ->
          route(ctx, home, profile.user_id, conversation, item, message, evidence, route_opts)

        _ ->
          MemberSourceItems.while_pending(item["record"], fn ->
            route(ctx, home, profile.user_id, conversation, item, message, evidence, route_opts)
          end)
      end

    case routed do
      {:ok, %{mode: mode, entry: committed, key: routed_key, request_id: routed_request_id}} ->
        fallback_result =
          if mode == :direct do
            ProactiveDirectHome.enqueue_unread_fallback(
              workspace,
              profile.user_id,
              home,
              routed_key,
              committed,
              routed_request_id,
              app_active?
            )
          else
            :skipped
          end

        case fallback_result do
          {:error, reason} ->
            Logger.warning(
              "proactive_check direct_unread_fallback_enqueue_failed pool=#{item["pool"]} reason=#{inspect(reason)}"
            )

            {:error, {:unread_fallback_enqueue_failed, reason}}

          _ ->
            settle([item], "routed", item["urgency"], item["assessment"],
              pool: item["pool"],
              decision: item["decision"],
              reason: item["reason"]
            )

            {:ok, :routed}
        end

      {:ok, _} ->
        settle([item], "routed", item["urgency"], item["assessment"],
          pool: item["pool"],
          decision: item["decision"],
          reason: item["reason"]
        )

        {:ok, :routed}

      {:error, :withdrawn} ->
        # Nothing is sent. The other judged items wait for the next check.
        {:ok, :withdrawn}

      {:error, :proactive_disabled} ->
        settle([item], "off")
        {:ok, :off}

      {:error, reason} when reason in [:mail_source_handled, :mail_source_changed] ->
        settle_if_pending([item], "quiet", item["urgency"], item["assessment"],
          decision: item["decision"],
          reason: "mail_source_race:" <> Atom.to_string(reason)
        )

        {:ok, :quiet}

      {:error, _} = error ->
        error
    end
  end

  @doc """
  True when `matter` (or any grouped member inside it) is untrusted under
  `CommaWeb.ProactiveTrust`.
  """
  def junk_matter?(matter), do: ProactiveTrust.untrusted?(matter)

  @doc """
  Whether a judged item may reach the Router:
  - Obligation items (`interrupt` / `ask`): the owner must act, or may be the
    person someone waits on (`ask`), with a link beyond `subscribed`/`none`.
  - High-signal insight items (`signal`): grounded directly to the owner via a
    non-trivial `link` beyond `subscribed`/`none` (uniform for inbox and
    untrusted mail; bare literal keyword hits alone never bypass `link`).
  """
  def routable?(%{"decision" => "signal"} = item) do
    link = get_in(item, ["assessment", "link"])
    is_binary(link) and link not in ~w(subscribed none)
  end

  def routable?(item) do
    # What ties the item to the owner: watching or being copied is not
    # responsibility. An answer without a link keeps the earlier behavior.
    linked = get_in(item, ["assessment", "link"]) not in ~w(subscribed none)

    linked and item["role"] == "act"
  end

  # Maps pool strings for active-meeting deferral: `:code` and `:reserve`
  # pierce active meetings; `"signal"` maps to `:ordinary` so active meetings defer it.
  defp pool_atom("code"), do: :code
  defp pool_atom("reserve"), do: :reserve
  defp pool_atom(_ordinary), do: :ordinary

  @doc false
  def pool_for(item, now \\ SystemsClock.utc_now()) do
    cond do
      code?(item) -> "code"
      prep?(item) -> "prep"
      signal?(item) -> "signal"
      reserve_eligible?(item, now) -> "reserve"
      true -> "ordinary"
    end
  end

  defp code?(item), do: get_in(item, ["assessment", "code"]) == true
  defp prep?(item), do: get_in(item, ["assessment", "prep"]) == true
  defp signal?(item), do: get_in(item, ["assessment", "signal"]) == true

  defp direct_code_eligible?(item, message, now_ms) do
    item["pool"] == "code" and
      code?(item) and
      item["decision"] == "interrupt" and
      not junk_matter?(item) and
      not synthetic?(item) and
      ProactiveOtpFastPath.freshness(item, now_ms) == :fresh and
      is_binary(message) and String.trim(message) != ""
  end

  defp outcome("waiting"), do: "waiting"
  defp outcome(_role), do: "quiet"

  @doc """
  Whether a judged matter may spend the reserve pools
  (`SalixIM.MailInteraction.reserve_eligible?/2`): the owner must act and a
  cost lands inside the action window, or cannot be undone and names no time.
  The Home Conversation checks it again when it spends.
  """
  def reserve_eligible?(item, now \\ SystemsClock.utc_now())

  def reserve_eligible?(%{"meeting_prep" => true}, _now), do: false

  def reserve_eligible?(item, now) do
    not junk_matter?(item) and
      not ProactiveAttentionSource.promotion_rescue?(item) and
      not ProactiveAttentionSource.started_calendar_event?(item, now) and
      MailInteraction.reserve_eligible?(
        Map.put(item["assessment"] || %{}, "role", item["role"]),
        DateTime.to_unix(now, :millisecond)
      )
  end

  @doc """
  The single source of truth for local night quiet hours (`22:00–09:00` local).
  Returns the epoch millisecond (`09:00` local) until which delivery must wait,
  or `nil` when delivery is allowed now.

  A timezone that is not local (nil, empty, `UTC` and its aliases) is never quiet.
  Only fresh non-junk verification codes (`pool == "code"`, age <= 10 min),
  non-junk/non-signal obligations due within 2 hours, and non-junk irreversible
  reserve emergencies pierce night quiet hours. Home notifications and desktop
  T/R delivery (`CommaWeb.ProactiveTr`) both use it.
  """
  def quiet_hours_until_ms(timezone, item, pool, now_ms) when is_integer(now_ms) do
    cond do
      not local_quiet_timezone?(timezone) ->
        nil

      pool == "code" and not junk_matter?(item) and
          ProactiveOtpFastPath.freshness(item, now_ms) == :fresh ->
        nil

      quiet_hours_pierce?(item, pool, now_ms) ->
        nil

      true ->
        next_quiet_hours_end_ms(timezone, now_ms)
    end
  end

  def quiet_hours_until_ms(_timezone, _item, _pool, _now_ms), do: nil

  @doc """
  Convenience wrapper for proactive producers that hold `(workspace_id, owner_id)`
  and look up the owner's runtime profile timezone before checking
  `quiet_hours_until_ms/4`.
  """
  def owner_quiet_hours_until_ms(
        workspace_id,
        owner_id,
        item \\ %{},
        pool \\ "ordinary",
        now_ms \\ SystemsClock.system_time(:millisecond)
      )

  def owner_quiet_hours_until_ms(workspace_id, owner_id, item, pool, now_ms)
      when is_binary(workspace_id) and is_binary(owner_id) and is_integer(now_ms) do
    case Comma.Recommendations.get_runtime_profile(workspace_id, owner_id) do
      {:ok, %{timezone: timezone}} -> quiet_hours_until_ms(timezone, item, pool, now_ms)
      _ -> nil
    end
  rescue
    _ -> nil
  end

  def owner_quiet_hours_until_ms(_workspace_id, _owner_id, _item, _pool, _now_ms), do: nil

  @doc """
  The other end of the night quiet rule of `quiet_hours_until_ms/4`: the
  epoch millisecond night quiet next starts (22:00 local) in the owner's
  `timezone` at `now_ms`; `now_ms` itself when it is already quiet; nil when
  the timezone is not local (it is never quiet). For an unpierced item,
  `quiet_hours_until_ms/4` is nil before this instant and an integer from it.
  A desktop T/R delivery carries it as its deadline (`CommaWeb.ProactiveTr`).
  """
  def quiet_hours_from_ms(timezone, now_ms) when is_integer(now_ms) do
    cond do
      not local_quiet_timezone?(timezone) -> nil
      is_integer(next_quiet_hours_end_ms(timezone, now_ms)) -> now_ms
      true -> next_quiet_hours_start_ms(timezone, now_ms)
    end
  end

  def quiet_hours_from_ms(_timezone, _now_ms), do: nil

  # Today's 22:00 local, with the DST handling of `next_quiet_hours_end_ms/2`.
  defp next_quiet_hours_start_ms(timezone, ts_ms) do
    with {:ok, utc} <- DateTime.from_unix(ts_ms, :millisecond),
         {:ok, local} <- DateTime.shift_zone(utc, timezone),
         start_local when not is_nil(start_local) <-
           (case DateTime.new(
                   DateTime.to_date(local),
                   Time.new!(@quiet_start_hour, 0, 0),
                   timezone
                 ) do
              {:ok, dt} -> dt
              {:ambiguous, dt, _} -> dt
              {:gap, _before, after_dt} -> after_dt
              _ -> nil
            end),
         {:ok, start_utc} <- DateTime.shift_zone(start_local, "Etc/UTC"),
         start_ms when start_ms > ts_ms <- DateTime.to_unix(start_utc, :millisecond) do
      start_ms
    else
      _ -> nil
    end
  end

  defp local_quiet_timezone?(tz) when is_binary(tz) do
    trimmed = String.trim(tz)
    trimmed != "" and trimmed not in ~w(UTC Etc/UTC Etc/GMT GMT)
  end

  defp local_quiet_timezone?(_), do: false

  defp quiet_hours_pierce?(item, pool, now_ms) when is_map(item) do
    if junk_matter?(item) or pool in ~w(signal prep) do
      false
    else
      assessment = item["assessment"] || %{}
      item_due_ms = due_ms(item)

      imminent_due? =
        is_integer(item_due_ms) and
          item_due_ms <= now_ms + @quiet_pierce_due_ms and
          item_due_ms >= now_ms - @quiet_pierce_due_ms

      irreversible_emergency? =
        pool == "reserve" and
          assessment["reversible"] == false and
          (is_nil(item_due_ms) or item_due_ms <= now_ms + @quiet_pierce_irreversible_due_ms)

      imminent_due? or irreversible_emergency?
    end
  end

  defp quiet_hours_pierce?(_, _, _), do: false

  defp next_quiet_hours_end_ms(timezone, ts_ms) when is_binary(timezone) and is_integer(ts_ms) do
    with {:ok, utc} <- DateTime.from_unix(ts_ms, :millisecond),
         {:ok, local} <- DateTime.shift_zone(utc, timezone),
         true <- local.hour >= @quiet_start_hour or local.hour < @quiet_end_hour do
      wake_date =
        if local.hour >= @quiet_start_hour,
          do: Date.add(DateTime.to_date(local), 1),
          else: DateTime.to_date(local)

      wake_local =
        case DateTime.new(wake_date, Time.new!(@quiet_end_hour, 0, 0), timezone) do
          {:ok, dt} -> dt
          {:ambiguous, dt, _} -> dt
          {:gap, _before, after_dt} -> after_dt
          _ -> nil
        end

      with %DateTime{} <- wake_local,
           {:ok, wake_utc} <- DateTime.shift_zone(wake_local, "Etc/UTC"),
           wake_ms when wake_ms > ts_ms <- DateTime.to_unix(wake_utc, :millisecond) do
        wake_ms
      else
        _ -> nil
      end
    else
      _ -> nil
    end
  end

  @doc false
  def due_wake_for(matter, assessment, now_ms, timezone \\ nil) do
    if ProactiveAttentionSource.confirmed_calendar_matter?(matter) and
         ((assessment || %{})["role"] == "calendar" or
            ProactiveAttentionSource.started_calendar_event?(matter, now_ms)) do
      nil
    else
      due_wake(assessment, now_ms, timezone)
    end
  end

  # When a matter with a due time is judged again: staged lead-time wakes so
  # multi-day `role: "act"` obligations wake 3 days ahead, 24h ahead, 6h ahead
  # (or 7d for irreversible via reserve_window_at), and finally at the due time.
  # Non-act roles (e.g. calendar) keep the reserve-window + due-time schedule.
  defp due_wake(assessment, now_ms, timezone) do
    with {:ok, due, _offset} <- DateTime.from_iso8601((assessment || %{})["due"] || ""),
         due_ms when due_ms > now_ms <- DateTime.to_unix(due, :millisecond) do
      act? = (assessment || %{})["role"] == "act"

      candidates =
        [
          MailInteraction.reserve_window_at(assessment, now_ms),
          if(act? and due_ms - now_ms > 3 * 86_400_000, do: due_ms - 3 * 86_400_000),
          if(act? and due_ms - now_ms > 30 * 3_600_000, do: due_ms - 86_400_000),
          if(act? and due_ms - now_ms > 6 * 3_600_000, do: due_ms - 6 * 3_600_000),
          due_ms
        ]
        |> Enum.filter(&(is_integer(&1) and &1 > now_ms))

      case Enum.min(candidates, fn -> nil end) do
        wake_ms when is_integer(wake_ms) ->
          align_wake_out_of_quiet_hours(wake_ms, due_ms, timezone)

        nil ->
          nil
      end
    else
      _ -> nil
    end
  end

  defp align_wake_out_of_quiet_hours(wake_ms, due_ms, timezone) do
    if local_quiet_timezone?(timezone) and due_ms - wake_ms > @quiet_pierce_due_ms do
      case next_quiet_hours_end_ms(timezone, wake_ms) do
        morning_ms when is_integer(morning_ms) ->
          min(morning_ms, due_ms - @quiet_pierce_due_ms)

        _ ->
          wake_ms
      end
    else
      wake_ms
    end
  end

  @assigned_obligation_min_lead_ms 24 * 3_600_000

  defp maybe_record_assigned_obligation(
         %RecommendationProfile{id: profile_id} = profile,
         matter,
         assessment,
         now_ms
       )
       when is_binary(profile_id) and is_map(matter) and is_map(assessment) do
    role = assessment["role"] || matter["role"]
    link = assessment["link"] || matter["link"]
    due_iso = assessment["due"]

    with true <- not synthetic?(matter),
         true <- not junk_matter?(matter),
         true <- not ProactiveAttentionSource.confirmed_calendar_matter?(matter),
         true <- role == "act" and link not in ~w(subscribed none),
         true <- is_binary(due_iso) and due_iso != "",
         {:ok, due_dt, _offset} <- DateTime.from_iso8601(due_iso),
         true <-
           DateTime.to_unix(due_dt, :millisecond) - now_ms >= @assigned_obligation_min_lead_ms,
         source_id when is_binary(source_id) and source_id != "" <- matter["sourceId"],
         url when is_binary(url) and url != "" <- matter["url"] do
      tz = profile.timezone || "Etc/UTC"

      due_on =
        case DateTime.shift_zone(due_dt, tz) do
          {:ok, local_dt} -> DateTime.to_date(local_dt)
          _ -> DateTime.to_date(due_dt)
        end

      facts = matter["facts"] || %{}
      title = Comma.ProviderDisplay.humanize_text(matter["title"] || "", facts) |> String.trim()
      cost = (assessment["cost"] || "") |> String.trim()

      summary =
        cond do
          title != "" and cost != "" and byte_size(title) < 90 and
              not String.contains?(
                String.downcase(title),
                String.downcase(String.slice(cost, 0, 24))
              ) ->
            String.slice("#{title} (#{cost})", 0, 200)

          title != "" ->
            String.slice(title, 0, 200)

          cost != "" ->
            String.slice(cost, 0, 200)

          true ->
            "Action required"
        end

      quote_text =
        matter["excerpt"]
        |> Kernel.||("")
        |> Comma.ProviderDisplay.humanize_text(facts)
        |> String.replace(~r/\s+/u, " ")
        |> String.trim()
        |> String.slice(0, 240)

      counterpart =
        case facts["sender"] do
          s when is_binary(s) and s != "" -> String.slice(String.trim(s), 0, 80)
          _ -> nil
        end

      thread_key = obligation_thread_key(matter)

      now_usec = DateTime.from_unix!(now_ms * 1_000, :microsecond)

      _ =
        Comma.OpenThreads.upsert_assigned(
          profile_id,
          %{
            source_id: source_id,
            toolkit: matter["toolkit"] || "mail",
            thread_key: thread_key,
            summary: summary,
            quote: quote_text,
            counterpart: counterpart,
            url: url,
            due_on: due_on,
            evidence_at: now_usec
          },
          now: now_usec
        )

      :ok
    else
      _ -> :ok
    end
  rescue
    _ -> :ok
  end

  defp maybe_record_assigned_obligation(_profile, _matter, _assessment, _now_ms), do: :ok

  defp obligation_thread_key(matter) do
    case SalixStore.ProactiveKernel.strong_keys(matter) |> Enum.sort() do
      [key | _] ->
        String.slice(key, 0, 180)

      [] ->
        toolkit = matter["toolkit"] || "item"
        hash = :crypto.hash(:sha256, matter["url"] || "") |> Base.encode16(case: :lower)
        "#{toolkit}:#{binary_part(hash, 0, 24)}"
    end
  end

  # The Home matter this one only repeats. Either the judgment says so
  # (`repeats`: a copy, a resend, another alert of the same failure, with no
  # new cost, deadline, person waiting or change of state), or a non-code
  # arrival shares the exact same key as an active, unacted automatic Home
  # notification (`state: "active"`, `decision: "notify"`, no pending command,
  # task, or schedule). Within a day (a week once handled), the matching key or
  # earlier handled/quiet `continues` matter absorbs it, unless the new
  # judgment rates it higher, gives an earlier due time or makes it
  # reserve-eligible. A later step after the owner handled or quieted it (that
  # is not a copy) reaches the Router with the earlier matter (`continues`).
  defp repeated(conversation, owner, key, item, now) do
    entries = MailInteraction.entries(conversation)
    earlier = get_in(item, ["assessment", "continues", "key"])
    code? = item["pool"] == "code" or get_in(item, ["assessment", "code"]) == true

    [{key, :same}, {earlier, :continues}]
    |> Enum.filter(fn {matter_key, _} -> is_binary(matter_key) end)
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.find_value(fn {matter_key, relation} ->
      value = entries[matter_key]

      same_active_unacted? =
        relation == :same and
          not code? and
          is_map(value) and
          value["state"] == "active" and
          value["automatic"] == true and
          get_in(value, ["decision", "decision"]) == "notify" and
          is_nil(value["pending"]) and
          is_nil(value["task_id"]) and
          is_nil(value["schedule_id"])

      with true <- get_in(item, ["assessment", "repeats"]) == true or same_active_unacted?,
           %{"owner_id" => ^owner, "urgency" => urgency} when is_binary(urgency) <- value,
           changed when is_integer(changed) <- value["changed_at"],
           true <-
             now - changed <
               if(value["state"] == "handled", do: @handled_repeat_ms, else: @repeat_ms),
           true <- relation == :same or value["state"] in ~w(handled quiet),
           false <- escalates?(item, value) do
        matter_key
      else
        _ -> nil
      end
    end)
  end

  defp escalates?(item, value) do
    rank(item["urgency"]) > rank(value["urgency"]) or
      (item["pool"] == "reserve" and value["pool"] != "reserve") or
      earlier?(get_in(item, ["assessment", "due"]), get_in(value, ["assessment", "due"]))
  end

  defp rank(level), do: Enum.find_index(@levels_by_rank, &(&1 == level)) || -1

  defp earlier?(due, previous) do
    with {:ok, due, _} <- DateTime.from_iso8601(due || ""),
         previous <- DateTime.from_iso8601(previous || "") do
      case previous do
        {:ok, previous, _} -> DateTime.compare(due, previous) == :lt
        _ -> true
      end
    else
      _ -> false
    end
  end

  defp with_attachments(ctx, %{"context" => %{"attachments" => "unread"}} = item) do
    case full_mail(ctx, item) do
      {:ok, read} -> read
      :error -> item
    end
  end

  defp with_attachments(_ctx, item), do: item

  # The full text of a mail item whose pooled excerpt was cut off or whose
  # attachments were not read, read once through the owner's consented mail
  # account, with the text of its small text attachments. Other items or a
  # failed read leave the item as it is.
  defp full_mail(ctx, %{"toolkit" => toolkit, "messageId" => id, "context" => context} = item)
       when is_binary(id) and is_map(context) do
    with true <- ProactiveAttentionSource.full_mail?(toolkit),
         true <- context["truncated"] == true or context["attachments"] == "unread",
         {:ok, mail} <-
           CommaWeb.ProactiveMail.read(
             %{"message_id" => id, "connection_id" => item["sourceId"]},
             ctx
           ) do
      merge_full_mail(item, mail)
    else
      _ -> :error
    end
  end

  defp full_mail(_ctx, _item), do: :error

  @doc false
  def merge_full_mail(%{"messageId" => id, "context" => context} = item, %{} = mail)
      when is_binary(id) and is_map(context) do
    with %{"body" => body} = message when is_binary(body) <-
           Enum.find(mail["messages"] || [], &(&1["message_id"] == id)),
         parts =
           [String.trim(body) | attachment_texts(mail["attachments"])]
           |> Enum.reject(&(&1 == "")),
         true <- parts != [] do
      body_text =
        parts
        |> Enum.join("\n")
        |> String.replace(~r/\s+/u, " ")

      header_prefix = preserve_mail_headers(context["text"], get_in(item, ["facts", "sender"]))
      text = if header_prefix == "", do: body_text, else: header_prefix <> "\n" <> body_text

      truncated? =
        message["truncated"] == true or
          Enum.any?(List.wrap(mail["attachments"]), &(&1["truncated"] == true))

      read =
        context
        |> Map.put("scope", "full_message")
        |> Map.put("text", text)
        |> Map.put("truncated", truncated?)

      # An attachment list that could not be read stays unread for the judgment.
      read =
        if context["attachments"],
          do:
            Map.put(
              read,
              "attachments",
              if(mail["attachments_read"], do: "read", else: "unread")
            ),
          else: read

      {:ok, Map.put(item, "context", read)}
    else
      _ -> :error
    end
  end

  def merge_full_mail(_item, _mail), do: :error

  defp preserve_mail_headers(prior_text, fallback_sender) do
    lines =
      if is_binary(prior_text) do
        prior_text
        |> String.split(~r/\r?\n/, trim: true)
        |> Enum.take_while(&Regex.match?(~r/^\s*(?:sender|from|to|subject)\s*:/iu, &1))
      else
        []
      end

    has_sender? = Enum.any?(lines, &Regex.match?(~r/^\s*(?:sender|from)\s*:/iu, &1))

    lines =
      if not has_sender? and is_binary(fallback_sender) and String.trim(fallback_sender) != "" do
        ["sender: #{String.trim(fallback_sender)}" | lines]
      else
        lines
      end

    Enum.join(lines, "\n")
  end

  # Each attachment by name; a file that was not read says so.
  defp attachment_texts(attachments) do
    for %{"name" => name} = file <- List.wrap(attachments) do
      case file["text"] do
        text when is_binary(text) ->
          "attachment #{name}" <>
            if(file["truncated"], do: " (cut off)", else: "") <> ":\n" <> text

        _ ->
          "attachment #{name} (#{file["content_type"]}, #{file["size"]} bytes): not read"
      end
    end
  end

  # The assessment belongs to the judged matter only; the other items settle
  # with the level it set. `opts` adds when the item is judged again
  # (`next_at` for a budget, `due_at` for its due time), why it waits
  # (`reason`), the pool it may spend (`pool`) and
  # the matter it repeats (`of`).
  defp settle(items, outcome, urgency \\ nil, assessment \\ nil, opts \\ []) do
    do_settle(items, outcome, urgency, assessment, opts, &MemberSourceItems.settle/2)
    :ok
  end

  defp settle_if_pending(items, outcome, urgency \\ nil, assessment \\ nil, opts \\ []) do
    {updated, _ids} = settle_if_pending_with_ids(items, outcome, urgency, assessment, opts)
    updated
  end

  defp settle_if_pending_with_ids(items, outcome, urgency, assessment, opts) do
    do_settle(
      items,
      outcome,
      urgency,
      assessment,
      opts,
      &MemberSourceItems.settle_if_pending_ids/2
    )
  end

  defp primary_record_settled?(%{"record" => %MemberSourceItem{id: id}}, settled_ids),
    do: MapSet.member?(settled_ids, id)

  defp primary_record_settled?(item, _settled_ids), do: synthetic?(item)

  defp do_settle(items, outcome, urgency, assessment, opts, writer) do
    now_ms = SystemsClock.system_time(:millisecond)
    {synth, pool_items} = Enum.split_with(items, &synthetic?/1)

    Enum.each(synth, fn
      %{"meeting_prep" => true} = item ->
        if outcome == "deferred" do
          next_at = opts[:next_at] || now_ms + 300_000
          prep_cutoff = prep_window_cutoff(item)

          if is_integer(prep_cutoff) and next_at > prep_cutoff do
            CommaWeb.ProactiveMeetingPrep.mark_checked(item, now_ms)
          else
            CommaWeb.ProactiveMeetingPrep.mark_deferred(item, next_at, now_ms)
          end
        else
          CommaWeb.ProactiveMeetingPrep.mark_checked(item, now_ms)
        end

      _other ->
        :ok
    end)

    {pool_updated, settled_ids} =
      if pool_items != [] do
        attention =
          %{"outcome" => outcome, "at" => now_ms}
          |> then(&if(urgency, do: Map.put(&1, "urgency", urgency), else: &1))
          |> then(
            &if(role = (assessment || %{})["role"], do: Map.put(&1, "role", role), else: &1)
          )
          |> Map.merge(
            opts
            |> Enum.reject(fn {_key, value} -> is_nil(value) end)
            |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)
          )

        {judged, others} =
          case assessment do
            %{"id" => id} -> Enum.split_with(pool_items, &(&1["id"] == id))
            %{"cost" => _} -> {pool_items, []}
            _ -> {[], pool_items}
          end

        Enum.reduce(
          [
            {judged, Map.put(attention, "assessment", Map.drop(assessment || %{}, ~w(id role)))},
            {others, attention}
          ],
          {0, MapSet.new()},
          fn {matters, att}, {count_acc, id_acc} ->
            case writer.(Enum.map(ProactiveMatters.items(matters), & &1["record"]), att) do
              ids when is_list(ids) ->
                {count_acc + length(ids), MapSet.union(id_acc, MapSet.new(ids))}

              count when is_integer(count) ->
                {count_acc + count, id_acc}

              _ ->
                {count_acc, id_acc}
            end
          end
        )
      else
        {0, MapSet.new()}
      end

    {pool_updated + length(synth), settled_ids}
  end

  defp prep_window_cutoff(%{"prep_start_ms" => start_ms}) when is_integer(start_ms),
    do: start_ms - @prep_min_lead_ms

  defp prep_window_cutoff(_item), do: nil

  defp retry(items) do
    now = SystemsClock.system_time(:millisecond)

    {synth, records} =
      items
      |> ProactiveMatters.items()
      |> Enum.split_with(&synthetic?/1)

    defer_synthetic_retry(synth, now)

    Enum.each(records, fn item ->
      next_att = next_retry_attention(item["record"].attention, now)

      if next_att["outcome"] == "invalid" do
        Logger.warning(
          "proactive_check settled_invalid item_id=#{item["record"].id} toolkit=#{item["toolkit"]}"
        )
      end

      MemberSourceItems.settle_if_pending([item["record"]], next_att)
    end)
  end

  @doc false
  def next_retry_attention(attention, now) do
    prev = attention || %{}
    attempts = (prev["attempts"] || 0) + 1

    base =
      if attempts >= MemberSourceItems.judge_attempts(),
        do: %{"outcome" => "invalid", "at" => now},
        else: %{"outcome" => "retry", "attempts" => attempts, "at" => now}

    prev
    |> Map.take(~w(failures isolated))
    |> Map.merge(base)
  end

  @doc "The consumer's view of one pooled item, with a candidate ID for the model."
  def view(%MemberSourceItem{} = record) do
    facts =
      case record.facts do
        %{} = map ->
          if get_in(record.attention || %{}, ["assessment", "junk"]) == true and
               map["trust"] != "untrusted",
             do: Map.put(map, "trust", "untrusted"),
             else: map

        other ->
          if get_in(record.attention || %{}, ["assessment", "junk"]) == true,
            do: %{"trust" => "untrusted"},
            else: other
      end

    %{
      "record" => record,
      "sourceVersion" => record.fingerprint,
      "id" => "i#{record.id}",
      "sourceId" => record.source_id,
      "app" => record.app,
      "title" => record.title,
      "url" => record.url,
      "excerpt" => record.excerpt,
      "context" => record.context,
      "promptContext" => record.prompt_context,
      "relationship" => record.relationship,
      "recipient" => record.recipient,
      "facts" => facts,
      "toolkit" => record.toolkit,
      "threadId" => record.provider_ids["threadId"],
      "messageId" => record.provider_ids["messageId"],
      "arrivedAt" => record.first_seen_at
    }
    |> then(fn map ->
      case prior_attention_view(record.attention) do
        nil -> map
        prior -> Map.put(map, "priorAttention", prior)
      end
    end)
  end

  defp view_dismissed?(profile, view) do
    urls =
      (List.wrap(view["url"]) ++ Comma.MemberSourceItems.item_urls(view["record"]))
      |> Enum.uniq()

    Comma.Recommendations.dismissed_any?(
      profile,
      view["sourceId"],
      urls,
      Comma.Recommendations.handled_item_version_ms(view["record"])
    )
  end

  defp prior_attention_view(%{} = att) do
    outcome = att["outcome"]
    due_at = att["due_at"]
    next_at = att["next_at"]

    wake_reason =
      cond do
        is_integer(due_at) and outcome in ["quiet", "deferred", "waiting"] -> "due_wakeup"
        is_integer(next_at) and outcome in ["deferred", "waiting"] -> "budget_recheck"
        true -> nil
      end

    if is_binary(wake_reason) do
      %{
        "wakeReason" => wake_reason,
        "previousOutcome" => outcome,
        "due" => get_in(att, ["assessment", "due"]),
        "reason" => att["reason"]
      }
      |> Enum.reject(fn {_k, v} -> v in [nil, ""] end)
      |> Map.new()
    end
  end

  defp prior_attention_view(_), do: nil

  @doc false
  def reconcile_fresh_and_prep(fresh, []), do: {fresh, [], []}
  def reconcile_fresh_and_prep([], prep_items), do: {[], prep_items, []}

  def reconcile_fresh_and_prep(fresh, prep_items) do
    prep_ids =
      for %{"record" => %MemberSourceItem{id: id}} <- prep_items,
          is_binary(id),
          into: MapSet.new(),
          do: id

    {covered_by_prep, kept_fresh} =
      Enum.split_with(fresh, fn
        %{"record" => %MemberSourceItem{id: id}} = item ->
          MapSet.member?(prep_ids, id) and
            ProactiveAttentionSource.confirmed_calendar_matter?(item)

        _ ->
          false
      end)

    kept_fresh_ids =
      for %{"record" => %MemberSourceItem{id: id}} <- kept_fresh,
          is_binary(id),
          into: MapSet.new(),
          do: id

    kept_prep =
      Enum.reject(prep_items, fn
        %{"record" => %MemberSourceItem{id: id}} -> MapSet.member?(kept_fresh_ids, id)
        _ -> false
      end)

    {kept_fresh, kept_prep, covered_by_prep}
  end

  @doc false
  def already_routed?(routed, watched, item) do
    ref = reference(item)
    key = MailInteraction.key(item["sourceId"], ref["source_ref"])
    {_matched_key, observation, entry} = resolve_existing_entry(routed, item, nil)

    watched? =
      MapSet.member?(watched, key) or
        (String.starts_with?(ref["source_ref"], "slack:") and
           MapSet.member?(
             watched,
             MailInteraction.key(
               item["sourceId"],
               ProactiveRoutine.legacy_slack_source_ref(item["sourceId"], item["url"])
             )
           ))

    # The owner's active watch follows this matter and wakes the Router itself.
    watched? or
      (is_map(entry) and entry["message_id"] == observation and is_nil(entry["pending"]))
  end

  defp resolve_existing_entry(routed, item, owner) do
    ref = reference(item)
    obs = ref["observation_id"]
    key = MailInteraction.key(item["sourceId"], ref["source_ref"])
    obs_candidates = Enum.uniq([obs | prior_fingerprints(item)])
    entry = routed[key]

    cond do
      exact_entry_match?(entry, item, obs_candidates, obs, owner) ->
        {key, entry["message_id"], entry}

      legacy_match = find_legacy_slack_entry(routed, ref, item, obs_candidates, owner) ->
        legacy_match

      is_map(entry) ->
        {key, obs, entry}

      true ->
        {key, obs, nil}
    end
  end

  defp exact_entry_match?(
         %{"message_id" => mid} = entry,
         item,
         obs_candidates,
         current_obs,
         owner
       )
       when is_binary(mid) do
    owner_ok? = is_nil(owner) or entry["owner_id"] == owner
    account_ok? = is_nil(entry["account_id"]) or entry["account_id"] == item["sourceId"]

    url_ok? =
      mid == current_obs or is_nil(entry["source_url"]) or entry["source_url"] == item["url"]

    owner_ok? and account_ok? and url_ok? and mid in obs_candidates
  end

  defp exact_entry_match?(_entry, _item, _obs_candidates, _current_obs, _owner), do: false

  defp find_legacy_slack_entry(routed, ref, item, obs_candidates, owner) do
    source_id = item["sourceId"]
    item_url = item["url"]

    if String.starts_with?(ref["source_ref"], "slack:") and is_binary(source_id) and
         is_binary(item_url) do
      legacy_key =
        MailInteraction.key(
          source_id,
          ProactiveRoutine.legacy_slack_source_ref(source_id, item_url)
        )

      case routed[legacy_key] do
        %{"account_id" => ^source_id, "source_url" => ^item_url, "message_id" => mid} = legacy
        when is_binary(mid) ->
          owner_ok? = is_nil(owner) or legacy["owner_id"] == owner

          if owner_ok? and mid in obs_candidates do
            {legacy_key, mid, legacy}
          end

        _ ->
          nil
      end
    end
  end

  defp resolve_route_entry(routed, item, owner) do
    {key, obs, entry} = resolve_existing_entry(routed, item, owner)
    {key, obs, entry}
  end

  defp resolve_route_reference(routed, item, owner) do
    ref = reference(item)
    {key, obs, entry} = resolve_existing_entry(routed, item, owner)

    resolved_ref =
      if is_map(entry) do
        ref
        |> then(fn r ->
          if is_binary(entry["thread_id"]) and entry["thread_id"] != r["source_ref"],
            do: Map.put(r, "source_ref", entry["thread_id"]),
            else: r
        end)
        |> Map.put("observation_id", obs)
      else
        ref
      end

    {resolved_ref, key, entry}
  end

  defp prior_fingerprints(%{"record" => %MemberSourceItem{provider_ids: %{"_prior_fps" => fps}}})
       when is_list(fps),
       do: Enum.filter(fps, &is_binary/1)

  defp prior_fingerprints(_item), do: []

  # Matter keys of the owner's active watches (at most 17 rows per agent).
  defp watched_keys(ctx, owner) do
    case SalixStore.Loops.proactive_monitors(ctx.agent_id) do
      {:ok, rows} ->
        for %{
              "status" => "active",
              "config" => %{"comma_proactive" => %{"user_id" => ^owner}} = config
            } <-
              rows,
            is_binary(config["source_ref"]),
            into: MapSet.new(),
            do:
              MailInteraction.key(
                CommaWeb.Proactive.source_account(config["source"] || %{}),
                config["source_ref"]
              )

      _ ->
        MapSet.new()
    end
  end

  defp reference(%{"meeting_prep" => true} = item) do
    ref =
      "meeting_prep:" <>
        Base.encode16(
          :crypto.hash(
            :sha256,
            "#{item["sourceId"]}:#{item["url"]}:#{item["prep_start_ms"]}"
          ),
          case: :lower
        )

    %{
      "source_ref" => ref,
      "observation_id" => item["sourceVersion"] || "prep:#{item["prep_start_ms"]}",
      "live_read" => nil,
      "read" => %{"tool" => "recommendation.read", "arguments" => %{}}
    }
  end

  defp reference(item),
    do:
      ProactiveRoutine.reference(
        item["sourceId"],
        item["url"],
        item["promptContext"],
        item["threadId"],
        item["messageId"],
        item["sourceVersion"],
        item["toolkit"]
      )

  defp item_key(item) do
    ref = reference(item)
    MailInteraction.key(item["sourceId"], ref["source_ref"])
  end

  @doc """
  The owner's latest Home matters, as the notebook shows them: at most
  #{@matters_limit} changed within #{@matters_days} days, newest first, each
  with a run-local ID for the judgment's `continues` answer.
  """
  def matters(conversation, owner, now \\ SystemsClock.utc_now()) do
    since = DateTime.to_unix(now, :millisecond) - @matters_days * 86_400_000

    conversation
    |> MailInteraction.entries()
    |> Enum.filter(fn {_key, value} ->
      value["owner_id"] == owner and is_integer(value["changed_at"]) and
        value["changed_at"] >= since and
        not (value["account_id"] == "routine" and value["thread_id"] == "briefing")
    end)
    |> Enum.sort_by(fn {_key, value} -> -value["changed_at"] end)
    |> Enum.take(@matters_limit)
    |> Enum.with_index(1)
    |> Enum.map(fn {{key, value}, index} ->
      %{
        "id" => "m#{index}",
        "key" => key,
        "subject" => value["subject"],
        "state" => value["state"],
        "urgency" => value["urgency"],
        "decision" => get_in(value, ["decision", "decision"]),
        "reason" => get_in(value, ["decision", "reason"]),
        "changedAt" =>
          value["changed_at"] |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601(),
        "cost" => get_in(value, ["assessment", "cost"]),
        "due" => get_in(value, ["assessment", "due"]),
        "continues" => get_in(value, ["continues", "subject"]),
        "resolution" => value["resolution"]
      }
      |> Map.reject(fn {_key, value} -> value in [nil, ""] end)
    end)
  end

  @doc """
  The judgment input: the items as the model sees them, the latest Home
  messages, the Condensed Workspace, portrait first, and the owner's notebook
  (`CommaWeb.ProactiveNotebook.context/3`). The proactive replay judges the
  same input.
  """
  def attention_input(
        items,
        home_messages,
        statements \\ [],
        now \\ SystemsClock.utc_now(),
        matters \\ [],
        notebook \\ nil,
        member_identity \\ nil,
        standing_memory \\ []
      ),
      do:
        %{
          "candidates" => Enum.map(items, &model_view(&1, now, member_identity)),
          "conversation" => history(home_messages, now, items),
          "memberIdentity" => member_identity,
          "member" => CommaWeb.MemberPortrait.view(statements),
          "standingMemory" => standing_memory,
          "matters" => Enum.map(matters, &model_matter/1),
          "notebook" => notebook_for_items(notebook, items)
        }
        |> Map.reject(fn {key, value} ->
          key in ~w(memberIdentity member standingMemory matters notebook) and
            value in [[], %{}, nil, ""]
        end)

  @doc false
  def notebook_for_items(notebook, items) when is_binary(notebook) and is_list(items) do
    cleaned = ProactiveNotebook.strip_briefing(notebook)

    if meeting_prep_only?(items),
      do: ProactiveNotebook.strip_open_threads(cleaned),
      else: cleaned
  end

  def notebook_for_items(notebook, _items), do: ProactiveNotebook.strip_briefing(notebook)

  defp meeting_prep_only?(items) when is_list(items),
    do: items != [] and Enum.all?(items, &(is_map(&1) and &1["meeting_prep"] == true))

  defp meeting_prep_only?(_items), do: false

  @doc """
  The checked screening of one matter: `{:ok, :unclear}`,
  `{:ok, {:investigate, queries}}` (only on round 1 when `allow_investigate: true`),
  `{:ok, {:settle, decision, assessment}}` for `briefing` and `resolved`, or
  `{:ok, {:handoff, item, message}}` for an `interrupt`, `ask` or `signal`
  matter the Router may receive. An answer about another candidate, with an
  unknown decision, or a handoff without a usable message is
  `{:error, :invalid_attention_decision}`. The server enforces only narrow
  routing guards: signal-only triggers (`meeting_prep`, Gmail
  `mentions_your_work`) cannot escalate above `signal`; already-started
  confirmed calendar events and automated routine calendar reminder emails
  settle as `briefing` (`role: "calendar"`); and watched-channel Slack bystander messages (`slackAudience` in `other_users`,
  `other_thread`, `unaddressed_group`) cannot claim `link: "named"` or escalate
  bystander chatter to `interrupt`/`ask`. Any other `interrupt`, `ask` or
  `signal` matter that is not routable settles as `briefing`.
  """
  def decide(answer, matter, now \\ SystemsClock.utc_now(), matters \\ [], opts \\ [])

  def decide(
        %{"id" => id, "decision" => "investigate"} = answer,
        %{"id" => id} = matter,
        _now,
        _matters,
        opts
      ) do
    if Keyword.get(opts, :allow_investigate, false) == true do
      allow_web_read = CommaWeb.ProactiveEvidence.unfurl_allowed_matter?(matter)
      allowed_sources = ProactiveTrust.allowed_research_sources(matter)

      case CommaWeb.ProactiveResearch.normalize_queries(answer["queries"],
             allowed_sources: allowed_sources,
             allow_web_read: allow_web_read
           ) do
        [_ | _] = queries -> {:ok, {:investigate, queries}}
        [] -> {:ok, :unclear}
      end
    else
      {:ok, :unclear}
    end
  end

  def decide(
        %{"id" => id, "decision" => decision} = answer,
        %{"id" => id} = matter,
        now,
        matters,
        opts
      )
      when is_binary(decision) do
    # An answer without a role keeps the earlier behavior: the owner must act.
    role =
      if answer["role"] in RecommendationRenderer.attention_roles(),
        do: answer["role"],
        else: "act"

    reason =
      if is_binary(answer["reason"]), do: String.slice(String.trim(answer["reason"]), 0, 400)

    quiet_reason =
      if decision == "briefing" and
           answer["quietReason"] in RecommendationRenderer.attention_quiet_reasons(),
         do: answer["quietReason"],
         else: nil

    signal_only? = signal_only?(matter)

    assessment =
      answer
      |> assessment(matters, matter, now, Keyword.get(opts, :timezone))
      |> Map.put("role", role)
      |> then(&if(signal_only? or decision == "signal", do: Map.put(&1, "code", false), else: &1))
      |> then(&if(decision == "signal", do: Map.put(&1, "signal", true), else: &1))
      |> then(
        &if(synthetic?(matter) and decision == "signal", do: Map.put(&1, "prep", true), else: &1)
      )
      |> then(&if(junk_matter?(matter), do: Map.put(&1, "junk", true), else: &1))
      |> then(
        &if(answer["link"] in RecommendationRenderer.attention_links(),
          do: Map.put(&1, "link", answer["link"]),
          else: &1
        )
      )
      |> then(&if(quiet_reason, do: Map.put(&1, "quiet_reason", quiet_reason), else: &1))
      |> then(&if(reason, do: Map.put(&1, "reason", reason), else: &1))

    message = String.trim(if is_binary(answer["message"]), do: answer["message"], else: "")

    item =
      matter
      |> Map.put("urgency", @urgency[decision])
      |> Map.put("role", role)
      |> Map.put("decision", decision)
      |> Map.put("reason", reason)
      |> Map.put("assessment", Map.delete(assessment, "reason"))

    cond do
      decision == "unclear" ->
        {:ok, :unclear}

      decision not in RecommendationRenderer.attention_decisions() ->
        {:error, :invalid_attention_decision}

      # Synthetic triggers (`meeting_prep`) and Gmail Promotions
      # rescues (`mentions_your_work`) may never spend ordinary, reserve, or
      # code pools: only `signal` is routable.
      signal_only? and decision in ~w(interrupt ask) ->
        vetoed =
          assessment
          |> Map.put("model_decision", decision)
          |> Map.put("veto", "signal_only")

        {:ok, {:settle, "briefing", vetoed}}

      # A confirmed calendar pool item whose meeting start time has already
      # passed is never an interrupt/ask/signal: pre-meeting prep owns the before-start
      # window, and mid-meeting human follow-ups arrive through Slack or mail.
      decision in ~w(interrupt ask signal) and
          ProactiveAttentionSource.started_calendar_event?(matter, now) ->
        vetoed =
          assessment
          |> Map.put("role", "calendar")
          |> Map.put("reason", @started_calendar_veto_reason)
          |> Map.put("model_decision", decision)
          |> Map.put("veto", "started_calendar")

        {:ok, {:settle, "briefing", vetoed}}

      # Routine automated calendar reminder emails (e.g. Google Calendar
      # "Notification:" start-time alarms) never escalate to interrupt/ask/signal;
      # pre-meeting prep owns the before-start window while invitations,
      # reschedules, and cancellations remain unrestricted.
      decision in ~w(interrupt ask signal) and
          ProactiveAttentionSource.routine_calendar_reminder_mail?(matter) ->
        vetoed =
          assessment
          |> Map.put("role", "calendar")
          |> Map.put("reason", @routine_calendar_reminder_veto_reason)
          |> Map.put("model_decision", decision)
          |> Map.put("veto", "routine_calendar_reminder_mail")

        {:ok, {:settle, "briefing", vetoed}}

      # Watched-channel Slack bystander guard: enforces Slack protocol audience
      # invariants (`other_users`, `other_thread`, `unaddressed_group`) in one place.
      (veto = slack_bystander_veto(matter, decision, answer, assessment, opts)) != nil ->
        {:ok, {:settle, "briefing", veto}}

      decision in ~w(interrupt ask signal) and routable?(item) ->
        cleaned =
          message
          |> sanitize_message_links(matter, matters, opts)
          |> Comma.ProviderDisplay.replace_raw_ids(matter)

        if cleaned == "" or String.length(cleaned) > 900,
          do: {:error, :invalid_attention_decision},
          else: {:ok, {:handoff, item, cleaned}}

      decision in ~w(interrupt ask signal) ->
        vetoed =
          assessment
          |> Map.put("model_decision", decision)
          |> Map.put("veto", "unroutable")

        {:ok, {:settle, "briefing", vetoed}}

      decision == "briefing" and Map.has_key?(answer, "quietReason") and
          invalid_act_briefing?(matter, role, assessment, quiet_reason, now) ->
        logged_quiet_reason =
          if quiet_reason in [nil | ~w(portrait_muted ordinary_ci repeat tracked_future_due)],
            do: quiet_reason,
            else: :invalid

        Logger.warning(
          "proactive_check invalid_act_briefing id=#{id} link=#{assessment["link"]} " <>
            "quiet_reason=#{inspect(logged_quiet_reason)} due=#{inspect(assessment["due"])}"
        )

        {:error, :invalid_attention_decision}

      true ->
        {:ok, {:settle, decision, assessment}}
    end
  end

  def decide(_answer, _matter, _now, _matters, _opts), do: {:error, :invalid_attention_decision}

  defp invalid_act_briefing?(matter, "act", assessment, quiet_reason, now) do
    owned_link? = assessment["link"] not in ~w(subscribed none)

    exempt? =
      signal_only?(matter) or
        assessment["repeats"] == true or
        ProactiveAttentionSource.started_calendar_event?(matter, now) or
        ProactiveAttentionSource.routine_calendar_reminder_mail?(matter)

    valid_quiet_reason? =
      case quiet_reason do
        r when r in ~w(portrait_muted ordinary_ci repeat) -> true
        "tracked_future_due" -> is_binary(assessment["due"]) and assessment["due"] != ""
        _ -> false
      end

    owned_link? and not exempt? and not valid_quiet_reason?
  end

  defp invalid_act_briefing?(_matter, _role, _assessment, _quiet_reason, _now), do: false

  defp slack_bystander_veto(matter, decision, answer, assessment, opts)
       when decision in ~w(interrupt ask) do
    audience =
      ProactiveAttentionSource.slack_audience(matter, Keyword.get(opts, :member_identity))

    link = answer["link"]

    grounded_portrait_duty? =
      link == "portrait" and match?([_ | _], matter["matchedPortraitTerms"])

    urgent_portrait_duty? =
      grounded_portrait_duty? and
        (assessment["reversible"] == false or not is_nil(assessment["due"]))

    veto? =
      case audience do
        :other_users ->
          link == "named" or
            (link != "conversation" and is_nil(assessment["continues"]) and
               assessment["reversible"] != false and is_nil(assessment["due"]))

        :other_thread ->
          link == "named" or
            (link != "conversation" and is_nil(assessment["continues"]) and
               not urgent_portrait_duty?)

        :unaddressed_group ->
          link == "named" or
            (link != "conversation" and not grounded_portrait_duty? and
               assessment["reversible"] != false and is_nil(assessment["due"]))

        _ ->
          false
      end

    if veto? do
      assessment
      |> Map.put("role", "reference")
      |> Map.put("link", "subscribed")
      |> Map.put("reason", Map.fetch!(@slack_veto_reasons, audience))
      |> Map.put("model_decision", decision)
      |> Map.put("veto", Atom.to_string(audience))
    end
  end

  defp slack_bystander_veto(matter, "signal", %{"link" => "named"}, assessment, opts) do
    audience =
      ProactiveAttentionSource.slack_audience(matter, Keyword.get(opts, :member_identity))

    if audience in [:other_users, :other_thread, :unaddressed_group] do
      assessment
      |> Map.put("role", "reference")
      |> Map.put("link", "subscribed")
      |> Map.put("reason", Map.fetch!(@slack_veto_reasons, audience))
      |> Map.put("model_decision", "signal")
      |> Map.put("veto", Atom.to_string(audience))
    end
  end

  defp slack_bystander_veto(_matter, _decision, _answer, _assessment, _opts), do: nil

  defp model_matter(matter) when is_map(matter) do
    matter
    |> Map.delete("key")
    |> then(fn map ->
      case map["resolution"] do
        %{} = res ->
          compact =
            %{
              "title" => res["title"],
              "summary" => res["summary"]
            }
            |> Enum.reject(fn {_k, v} -> v in [nil, ""] end)
            |> Map.new()
            |> then(fn c ->
              if SalixIM.MailInteraction.dismissed_resolution?(res),
                do: Map.put(c, "dismissed", true),
                else: c
            end)

          if compact == %{},
            do: Map.delete(map, "resolution"),
            else: Map.put(map, "resolution", compact)

        _ ->
          map
      end
    end)
  end

  @sanitize_link_re ~r/\[([^\[\]]+)\]\(((?:[^()\s]+|\([^()\s]*\))+)(?:\s+"[^"]*")?\)|<((?:https?|javascript|data):[^>\s]+)>|(https?:\/\/(?:[^\s<>\]\)\("'）】，。；、|]+|\([^\s<>\]\)\("'）】，。；、|]*\))+)/iu

  @doc """
  Strips inline Markdown links `[label](url)`, autolinks `<url>`, and bare
  `http(s)://` URLs whose target is not an `https://` URL verified in the
  candidate's structured evidence (preserving Markdown link `label`).
  Junk-folder bodies never contribute verified URLs; only the matter's own URL
  and verified structured `linked`/`related`/`relatedContext`/`research`/notebook
  URLs qualify.
  """
  def sanitize_message_links(message, matter, matters \\ [], opts \\ [])
      when is_binary(message) do
    allowed = verified_urls(matter, matters, opts)
    marker = unique_strip_marker(message)

    replaced =
      Regex.replace(
        @sanitize_link_re,
        message,
        fn full, md_label, md_target, auto_target, bare_url ->
          cond do
            md_target != "" ->
              if String.starts_with?(md_target, "https://") and MapSet.member?(allowed, md_target),
                do: full,
                else: md_label

            auto_target != "" ->
              if String.starts_with?(auto_target, "https://") and
                   MapSet.member?(allowed, auto_target),
                 do: full,
                 else: marker

            bare_url != "" ->
              clean = Comma.ProactiveText.strip_trailing_url_punct(bare_url)
              punct = String.replace_prefix(bare_url, clean, "")

              if String.starts_with?(clean, "https://") and MapSet.member?(allowed, clean),
                do: full,
                else: marker <> punct

            true ->
              full
          end
        end
      )

    replaced
    |> cleanup_stripped_url_remnants(marker)
    |> String.replace(~r/[ \t]{2,}/, " ")
    |> String.replace(~r/ ([.,;:!?）】，。；、])/u, "\\1")
    |> String.trim()
  end

  defp unique_strip_marker(message) do
    Stream.iterate("__COMMA_STRIPPED_URL__", &(&1 <> "_"))
    |> Enum.find(&(not String.contains?(message, &1)))
  end

  defp cleanup_stripped_url_remnants(text, marker) do
    if String.contains?(text, marker) do
      escaped = Regex.escape(marker)

      text
      |> String.replace(~r/[(（]\s*#{escaped}\s*[)）]/u, "")
      |> String.replace(~r/[,，;；]\s*#{escaped}\s*([)）])/u, "\\1")
      |> String.replace(~r/([(（])\s*#{escaped}\s*[,，;；]\s*/u, "\\1")
      |> String.replace(marker, "")
    else
      text
    end
  end

  defp verified_urls(matter, matters, opts) do
    if junk_matter?(matter) do
      # Untrusted junk-folder matters may only link to the provider's own mailbox
      # permalinks; body, linked, notebook, and research URLs are never verified.
      [matter | List.wrap(matter["members"])]
      |> Enum.filter(&is_map/1)
      |> Enum.flat_map(fn entry ->
        entry
        |> Map.take(~w(url source_url htmlLink webUrl permalink))
        |> collect_url_fields()
      end)
      |> MapSet.new()
    else
      structured =
        collect_url_fields(matter) ++
          collect_url_fields(matters) ++
          collect_url_fields(Keyword.get(opts, :related_context, [])) ++
          collect_url_fields(Keyword.get(opts, :research, []))

      notebook_urls =
        case notebook_for_items(Keyword.get(opts, :notebook), [matter]) do
          text when is_binary(text) -> Comma.ProactiveText.scan_https_urls(text)
          _ -> []
        end

      inline =
        if is_map(matter) do
          [matter["excerpt"], get_in(matter, ["context", "text"])]
          |> Enum.filter(&is_binary/1)
          |> Enum.flat_map(&Comma.ProactiveText.scan_https_urls/1)
        else
          []
        end

      MapSet.new(structured ++ notebook_urls ++ inline)
    end
  end

  defp collect_url_fields(map) when is_map(map) do
    direct =
      for key <- ~w(url source_url htmlLink webUrl permalink),
          val = map[key],
          is_binary(val) and String.starts_with?(val, "https://"),
          do: val

    nested =
      for key <- ~w(linked related research relatedContext matches members),
          val = map[key],
          not is_nil(val),
          url <- collect_url_fields(val),
          do: url

    direct ++ nested
  end

  defp collect_url_fields(list) when is_list(list),
    do: Enum.flat_map(list, &collect_url_fields/1)

  defp collect_url_fields(_other), do: []

  # What the answer says happens if the owner does nothing, kept with the
  # item's attention so a quiet judgment can be explained.
  defp assessment(answer, matters, matter, now, timezone) do
    # The earlier Home matter this item continues, as the owner saw it.
    continues =
      case Enum.find(matters, &(&1["id"] == answer["continues"])) do
        %{} = m ->
          Map.take(m, ~w(key subject urgency decision reason changedAt))

        nil ->
          nil
      end

    code? = answer["code"] == true

    due =
      case parse_due(answer["due"], timezone) do
        nil ->
          nil

        parsed ->
          if not code? and synthetic_clock_due?(parsed, now, matter), do: nil, else: parsed
      end

    %{
      "cost" => if(is_binary(answer["cost"]), do: String.trim(answer["cost"]), else: ""),
      "due" => due,
      "reversible" => answer["reversible"] != false,
      "repeats" => answer["repeats"] == true,
      "code" => code?
    }
    |> then(&if(continues, do: Map.put(&1, "continues", continues), else: &1))
  end

  defp synthetic_clock_due?(due_iso, %DateTime{} = now, matter) when is_binary(due_iso) do
    case DateTime.from_iso8601(due_iso) do
      {:ok, due_dt, _offset} ->
        refs =
          [now, ProactiveAttentionSource.age_from(matter), parse_matter_arrived_at(matter)]
          |> Enum.filter(&match?(%DateTime{}, &1))

        Enum.any?(refs, &matches_clock?(due_dt, &1))

      _ ->
        false
    end
  end

  defp synthetic_clock_due?(_due_iso, _now, _matter), do: false

  defp parse_matter_arrived_at(%{"arrivedAt" => %DateTime{} = dt}), do: dt

  defp parse_matter_arrived_at(%{"arrivedAt" => iso}) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _offset} -> dt
      _ -> nil
    end
  end

  defp parse_matter_arrived_at(_), do: nil

  defp matches_clock?(%DateTime{} = due, %DateTime{} = ref) do
    diff = abs(DateTime.diff(due, ref, :second))
    diff <= 5 and (due.second != 0 or elem(due.microsecond, 0) != 0 or diff == 0)
  end

  @doc false
  def parse_due(due, timezone \\ "Etc/UTC")

  def parse_due(due, timezone) when is_binary(due) do
    trimmed = String.trim(due)

    case DateTime.from_iso8601(trimmed) do
      {:ok, at, _offset} ->
        DateTime.to_iso8601(at)

      {:error, _} ->
        case Date.from_iso8601(trimmed) do
          {:ok, date} ->
            tz = if is_binary(timezone) and timezone != "", do: timezone, else: "Etc/UTC"

            local =
              case DateTime.new(date, ~T[18:00:00], tz) do
                {:ok, dt} -> dt
                {:ambiguous, dt, _} -> dt
                {:gap, _before, after_dt} -> after_dt
                _ -> DateTime.new!(date, ~T[18:00:00], "Etc/UTC")
              end

            local
            |> DateTime.shift_zone!("Etc/UTC")
            |> DateTime.to_iso8601()

          {:error, _} ->
            nil
        end
    end
  end

  def parse_due(_, _timezone), do: nil

  # Mail age starts at provider receipt. Collection can find an expired code
  # for the first time. An unknown receipt time does not make the mail fresh.
  defp model_view(item, now, member_identity) do
    at = ProactiveAttentionSource.age_from(item)
    facts = item["facts"] || %{}

    display_facts =
      if is_map(facts), do: Map.drop(facts, ~w(userNames channelNames botUserIds)), else: facts

    mentioned_others =
      ProactiveAttentionSource.mentioned_other_users(item, facts, member_identity)

    slack_audience =
      case ProactiveAttentionSource.slack_audience(item, member_identity) do
        audience when audience in [:other_users, :other_thread, :unaddressed_group] ->
          Atom.to_string(audience)

        _ ->
          nil
      end

    recipient_name = ProactiveAttentionSource.recipient_display_name(item, facts, member_identity)

    context =
      case item["context"] do
        %{"text" => text} = ctx when is_binary(text) ->
          Map.put(ctx, "text", Comma.ProviderDisplay.humanize_text(text, facts))

        other ->
          other
      end

    %{
      "minutesAgo" =>
        if(match?(%DateTime{}, at),
          do: max(DateTime.diff(now, at, :minute), 0)
        ),
      "id" => item["id"],
      "app" => item["app"],
      "title" => Comma.ProviderDisplay.humanize_text(item["title"], facts),
      "excerpt" => Comma.ProviderDisplay.humanize_text(item["excerpt"], facts),
      "relationship" => item["relationship"],
      "recipient" => item["recipient"],
      "recipientName" => recipient_name,
      "mentionedOthers" => mentioned_others,
      "slackAudience" => slack_audience,
      "context" => context,
      "facts" => display_facts,
      "burstCount" => item["burst_count"],
      "related" => item["related"],
      "linked" => item["linked"],
      "matchedPortraitTerms" => item["matchedPortraitTerms"],
      "priorAttention" => item["priorAttention"]
    }
    |> Enum.reject(fn {_key, value} -> value in [nil, "", %{}, []] end)
    |> Map.new()
  end

  @doc false
  def member_identity(%RecommendationProfile{} = profile) do
    user_result =
      try do
        case Comma.Accounts.get_user(profile.user_id) do
          {:ok, %{} = u} -> {:ok, u}
          _ -> {:ok, %{}}
        end
      rescue
        _ -> :error
      end

    states_result =
      try do
        {:ok,
         from(s in MemberSourceState,
           where: s.profile_id == ^profile.id,
           select: {s.toolkit, s.subject}
         )
         |> Repo.all()}
      rescue
        _ -> :error
      end

    case {user_result, states_result} do
      {{:ok, user}, {:ok, states}} ->
        accounts =
          states
          |> Enum.flat_map(&ProactiveAttentionSource.member_account/1)
          |> Enum.uniq()

        identity =
          %{
            "name" => Comma.ProactiveText.blank_to_nil(user["name"]),
            "email" => Comma.ProactiveText.blank_to_nil(user["email"]),
            "accounts" => accounts
          }
          |> Enum.reject(fn {_key, value} -> value in [nil, "", []] end)
          |> Map.new()

        if map_size(identity) > 0, do: identity, else: nil

      _ ->
        nil
    end
  end

  def member_identity(_profile), do: nil

  # The latest visible messages within the recency window, newest kept first
  # when the budget runs out. Meeting-prep candidates exclude Comma's own
  # earlier agent messages so prior reminders cannot self-echo as fresh facts.
  defp history(messages, now, items) do
    allowed_actors = if meeting_prep_only?(items), do: ~w(user), else: ~w(user agent)
    now_ms = DateTime.to_unix(now, :millisecond)

    messages
    |> Enum.filter(&(&1["kind"] == "message" and &1["actor_type"] in allowed_actors))
    |> Enum.reverse()
    |> Enum.reduce({[], @history_bytes}, fn message, {rows, budget} ->
      age_ms = message_age_ms(message, now_ms)

      text =
        message["content"]
        |> List.wrap()
        |> Enum.filter(&(&1["type"] == "text"))
        |> Enum.map_join("\n", & &1["text"])
        |> String.slice(0, 400)

      stale? = is_integer(age_ms) and age_ms > @history_window_ms

      if stale? or byte_size(text) > budget or text == "" do
        {rows, budget}
      else
        row =
          %{
            "from" => if(message["actor_type"] == "user", do: "member", else: "comma"),
            "text" => text
          }
          |> then(fn map ->
            if is_integer(age_ms),
              do: Map.put(map, "minutesAgo", max(div(age_ms, 60_000), 0)),
              else: map
          end)

        {[row | rows], budget - byte_size(text)}
      end
    end)
    |> elem(0)
  end

  defp message_age_ms(%{"created_at" => at}, now_ms) when is_integer(at), do: now_ms - at

  defp message_age_ms(%{"created_at" => at}, now_ms) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _offset} -> now_ms - DateTime.to_unix(dt, :millisecond)
      _ -> nil
    end
  end

  defp message_age_ms(_message, _now_ms), do: nil

  defp recheck_linked(workspace, profile, item) do
    previous = item["linked"]

    fresh =
      if CommaWeb.ProactiveEvidence.has_provider_targets?(profile.sources, item) do
        run_bounded_recheck(
          fn deadline ->
            CommaWeb.ProactiveEvidence.linked(
              workspace,
              profile.user_id,
              profile.sources,
              item,
              web: false,
              allow_mirror: false,
              retry: false,
              strict_channel_after: true,
              deadline: deadline
            )
          end,
          @recheck_timeout_ms
        )
      else
        []
      end

    case CommaWeb.ProactiveEvidence.changed_entries(previous, fresh) do
      [] -> %{"linked" => previous}
      changed -> %{"linked" => previous, "linked_after_screening" => changed}
    end
  end

  @doc false
  def run_bounded_recheck(fun, timeout_ms)
      when is_function(fun, 1) and is_integer(timeout_ms) and timeout_ms > 0 do
    case SystemsRuntime.Proc.whereis(CommaWeb.ProactiveEvidence.Tasks) do
      nil ->
        []

      _pid ->
        deadline = CommaWeb.RecommendationMemberRead.deadline(timeout_ms)

        task =
          SystemsRuntime.TaskSupervisor.async_nolink(CommaWeb.ProactiveEvidence.Tasks, fn ->
            fun.(deadline)
          end)

        case SystemsClock.yield(task, timeout_ms) || SystemsRuntime.Task.ignore(task) do
          {:ok, result} when is_list(result) -> result
          _ -> []
        end
    end
  end

  defp route(ctx, home, owner, conversation, item, message, evidence, opts) do
    entries = MailInteraction.entries(conversation)
    {ref, key, current} = resolve_route_reference(entries, item, owner)
    text = CommaWeb.Proactive.message(message, item["title"], item["url"])
    read_recipe = ref["live_read"] || ref["read"]
    item_continues = continues(item, key)

    request_id =
      "check:" <>
        Base.encode16(:crypto.hash(:sha256, key <> ref["observation_id"]), case: :lower)

    channel =
      case Comma.ProviderDisplay.channel_label(
             item["toolkit"],
             get_in(item, ["facts", "channelName"])
           ) do
        ch when is_binary(ch) -> ch
        _ -> nil
      end

    delivery_mode =
      Keyword.get_lazy(opts, :delivery_mode, fn ->
        if Keyword.get(opts, :direct_code?, false), do: :direct_code, else: {:router, :default}
      end)

    base_command =
      %{
        "action" => "present",
        "automatic" => true,
        "urgency" => item["urgency"],
        # The screening's decision: the Router delivers it, and withholds it
        # only for evidence the screening did not have.
        "decision" => item["decision"],
        "reason" => item["reason"],
        # The pool the handoff and the Router's notification may spend: the
        # reserve only for a reserve-eligible matter.
        "pool" => item["pool"],
        # What happens if the owner does nothing: cost, due time, reversibility.
        "assessment" => Map.delete(item["assessment"] || %{}, "continues"),
        # The earlier matter this one continues: the Router sees its decision,
        # and the notebook shows them together.
        "continues" => item_continues,
        # How the item reached the owner, such as through the junk folder.
        "relationship" => item["relationship"],
        "key" => key,
        "request_id" => request_id,
        "generation" => if(is_map(current), do: current["generation"]),
        "account_id" => item["sourceId"],
        "thread_id" => ref["source_ref"],
        "message_id" => ref["observation_id"],
        "subject" => item["title"],
        "source_url" => item["url"],
        "read" => read_recipe,
        "text" => text,
        # What the matter's links said when it was screened, plus any changed or
        # newly read GitHub/Slack entries from the pre-handoff re-check (or the
        # full read for a matter whose links were not read before screening).
        "linked" => evidence["linked"],
        "linked_after_screening" => evidence["linked_after_screening"],
        "research" => evidence["research"],
        "execution" => evidence["execution"],
        "delivery" => evidence["delivery"]
      }
      |> then(fn map ->
        if is_binary(channel), do: Map.put(map, "channel", channel), else: map
      end)

    command =
      case delivery_mode do
        :direct_code ->
          direct_meta =
            %{
              "proactive_direct" => true,
              "proactive_pool" => "code",
              "source_url" => item["url"]
            }
            |> Enum.reject(fn {_k, v} -> v in [nil, ""] end)
            |> Map.new()

          router_ctx =
            %{
              "account_id" => item["sourceId"],
              "toolkit" => item["toolkit"],
              "url" => item["url"],
              "read" => read_recipe,
              "pool" => "code",
              "text" => text
            }
            |> Enum.reject(fn {_k, v} -> v in [nil, ""] end)
            |> Map.new()

          Map.put(base_command, "direct_home", %{
            "content" => [%{"type" => "text", "text" => text}],
            "metadata" => direct_meta,
            "kind" => "code",
            "reason" => "direct_verification_code",
            "client_request_prefix" => "proactive-code:",
            "context_key_prefix" => "proactive-code-ctx:",
            "event_type" => "proactive_code_notified",
            "advise_router" => false,
            "router_context" => router_ctx
          })

        :direct ->
          profile = Keyword.get(opts, :profile, %{})
          snapshot_tail_seq = Keyword.get(opts, :snapshot_tail_seq)

          Map.put(
            base_command,
            "direct_home",
            ProactiveDirectHome.build(%{
              home: home,
              item: item,
              message: message,
              evidence: evidence,
              profile: profile,
              locale: Comma.Accounts.locale(owner),
              read_recipe: read_recipe,
              channel: channel,
              continues: item_continues,
              snapshot_tail_seq: snapshot_tail_seq
            })
          )

        {:router, reason} ->
          Logger.info(
            "proactive_check route_mode=router reason=#{reason} pool=#{item["pool"] || "ordinary"}"
          )

          base_command
      end

    with {:ok, command} <- HomeMail.retire_completed_task(command, ctx, home) do
      case ConversationServer.mail_interaction(ctx.group_id, home, owner, ctx.agent_id, command) do
        {:ok, committed} ->
          mode = if delivery_mode in [:direct, :direct_code], do: delivery_mode, else: :router
          {:ok, %{entry: committed, mode: mode, key: key, request_id: request_id}}

        {:error, reason}
        when reason in [
               :direct_home_owner_activity,
               :direct_home_precondition_failed,
               :direct_home_invalid_content
             ] and delivery_mode == :direct ->
          Logger.info(
            "proactive_check direct_home_escalated reason=#{reason} pool=#{item["pool"] || "ordinary"}"
          )

          router_command = Map.delete(command, "direct_home")

          case ConversationServer.mail_interaction(
                 ctx.group_id,
                 home,
                 owner,
                 ctx.agent_id,
                 router_command
               ) do
            {:ok, committed} ->
              {:ok, %{entry: committed, mode: :router, key: key, request_id: request_id}}

            error ->
              error
          end

        error ->
          error
      end
    end
  end

  # The earlier matter the judgment linked, unless it is this matter itself.
  defp continues(item, key) do
    case get_in(item, ["assessment", "continues"]) do
      %{"key" => earlier} = matter when earlier != key -> matter
      _ -> nil
    end
  end
end
