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
  import Ecto.Query, only: [from: 2, dynamic: 2]
  alias Comma.{MemberSourceItems, Repo}
  alias Comma.Data.RecommendationProfile

  alias CommaWeb.{
    HomeMail,
    ProactiveAttentionSource,
    ProactiveDirectHome,
    ProactiveModel,
    ProactiveMorningBrief,
    ProactiveOtpFastPath,
    ProactiveOwnerContext,
    ProactiveSourceError
  }

  alias CommaWeb.ProactiveCheck.{Closure, Cooldowns, Delivery, QuietHours, Screening}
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
  @job_timeout_ms 180_000
  # What the job keeps after the screening to settle and hand over its result.
  @settle_reserve_ms 30_000
  # Link and full-mail reads before the screening, for the newest matters.
  @evidence_limit 16
  # One check hands over at most this many matters, earliest due first.
  @handoffs_per_check 3
  @wakeup_safety_margin_ms 2_000
  @wakeup_min_delay_ms 5_000
  @execution_snooze_s 5
  @started_calendar_veto_reason "Calendar event has already started."
  @otp_fresh_lookback_s 15 * 60
  @max_otp_only_followups 4

  def enqueue(profile_id, opts \\ []) when is_binary(profile_id) and is_list(opts) do
    bypass_billing? = Keyword.get(opts, :bypass_billing_cooldown, false) == true
    bypass_provider? = Keyword.get(opts, :bypass_provider_cooldown, false) == true
    now = SystemsClock.utc_now()
    now_ms = DateTime.to_unix(now, :millisecond)

    cond do
      not bypass_billing? and billing_cooldown_active?(profile_id, now) ->
        {:ok, :billing_cooldown}

      not bypass_provider? ->
        case provider_cooldown_state(profile_id, now) do
          :none ->
            resume_or_enqueue_normal(profile_id, now, now_ms)

          %{} = state ->
            cond do
              Cooldowns.provider_recovered_for_profile?(profile_id, state) ->
                resume_or_enqueue_normal(profile_id, now, now_ms)

              has_pending_otp_candidate?(profile_id, now, now_ms) ->
                enqueue_otp_only(profile_id)

              true ->
                {:ok, :provider_cooldown}
            end
        end

      true ->
        resume_or_enqueue_normal(profile_id, now, now_ms)
    end
  end

  @doc false
  def enqueue_due_threads(profile, bypass_billing?) do
    now = SystemsClock.utc_now()

    if is_nil(
         quiet_hours_until_ms(
           profile.timezone,
           %{},
           "ordinary",
           DateTime.to_unix(now, :millisecond)
         )
       ) and
         (bypass_billing? or not billing_cooldown_active?(profile.id, now)) and
         not provider_cooldown_active?(profile.id, now) do
      %{"profile_id" => profile.id, "due_threads" => true}
      |> new(priority: 3)
      |> then(&Oban.insert(Comma.Oban, &1))
    end
  end

  defp resume_or_enqueue_normal(profile_id, now, now_ms) do
    case Cooldowns.resume_provider_snoozed_normal(profile_id, now, now) do
      {:ok, resumed} ->
        {:ok, resumed}

      :none ->
        case %{"profile_id" => profile_id} |> new() |> then(&Oban.insert(Comma.Oban, &1)) do
          {:ok, %Oban.Job{conflict?: true} = existing} ->
            if Cooldowns.future_scheduled_normal_job?(profile_id, now) and
                 has_pending_otp_candidate?(profile_id, now, now_ms) do
              enqueue_otp_only(profile_id)
            else
              {:ok, existing}
            end

          other ->
            other
        end
    end
  end

  defp enqueue_otp_only(profile_id, extra_opts \\ []) do
    %{"profile_id" => profile_id, "otp_only" => true}
    |> new(extra_opts)
    |> then(&Oban.insert(Comma.Oban, &1))
  end

  defp has_pending_otp_candidate?(profile_id, now, now_ms) do
    since = DateTime.add(now, -@otp_fresh_lookback_s, :second)

    profile_id
    |> MemberSourceItems.pending_fresh_mail(since, @judged_limit)
    |> Enum.any?(fn item ->
      ProactiveOtpFastPath.candidate_code(view(item, now_ms), now_ms) != :none
    end)
  end

  @doc false
  def resolve_screening_model(workspace, primary_model, exclude_models \\ [])
      when is_map(workspace) and is_map(primary_model) and is_list(exclude_models) do
    ProactiveModel.resolve_preflight(workspace, primary_model, exclude_models: exclude_models)
  end

  @doc false
  defdelegate billing_cooldown_active?(profile_id, now \\ SystemsClock.utc_now()), to: Cooldowns
  @doc false
  defdelegate billing_cooldown_remaining_s(profile_id, now \\ SystemsClock.utc_now()),
    to: Cooldowns

  @doc false
  defdelegate billing_cooldown_state(profile_id, now \\ SystemsClock.utc_now()), to: Cooldowns
  @doc false
  defdelegate billing_recovered?(workspace), to: Cooldowns
  @doc false
  defdelegate provider_cooldown_active?(profile_id, now \\ SystemsClock.utc_now()), to: Cooldowns
  @doc false
  defdelegate provider_cooldown_state(profile_id, now \\ SystemsClock.utc_now()), to: Cooldowns
  @doc false
  defdelegate provider_recovered?(workspace, state), to: Cooldowns
  @doc false
  defdelegate record_billing_cancel_streak(job, profile_id), to: Cooldowns
  @doc false
  defdelegate put_job_meta(job, attrs), to: Cooldowns
  @doc false
  defdelegate effective_attempt(attempt, lock_snoozes), to: Cooldowns
  @doc false
  defdelegate transient_outage_snooze_seconds(attempt), to: Cooldowns
  @doc false
  defdelegate provider_snooze_seconds(retry_after_ms), to: Cooldowns
  @doc false
  defdelegate job_error_disposition(reason, attempt, fallback_error \\ nil), to: Cooldowns
  @doc false
  defdelegate next_failure_attention(attention, reason, single_item?, now), to: Cooldowns
  @doc false
  defdelegate next_retry_attention(attention, now), to: Cooldowns
  @doc false
  defdelegate claim_profile_execution(job, profile_id), to: Cooldowns
  @doc false
  defdelegate release_profile_execution(job_id, attempt, claim_token), to: Cooldowns

  @doc "See `CommaWeb.ProactiveCheck.QuietHours.junk_matter?/1`."
  defdelegate junk_matter?(matter), to: QuietHours

  @doc "See `CommaWeb.ProactiveCheck.QuietHours.routable?/1`."
  defdelegate routable?(item), to: QuietHours

  @doc false
  defdelegate pool_for(item, now \\ SystemsClock.utc_now()), to: QuietHours

  @doc "See `CommaWeb.ProactiveCheck.QuietHours.reserve_eligible?/2`."
  defdelegate reserve_eligible?(item, now \\ SystemsClock.utc_now()), to: QuietHours

  @doc "See `CommaWeb.ProactiveCheck.QuietHours.quiet_hours_until_ms/5`."
  defdelegate quiet_hours_until_ms(timezone, item, pool, now_ms, opts \\ []), to: QuietHours

  @doc "See `CommaWeb.ProactiveCheck.QuietHours.owner_quiet_hours_until_ms/6`."
  defdelegate owner_quiet_hours_until_ms(
                workspace_id,
                owner_id,
                item \\ %{},
                pool \\ "ordinary",
                now_ms \\ SystemsClock.system_time(:millisecond),
                opts \\ []
              ),
              to: QuietHours

  @doc "See `CommaWeb.ProactiveCheck.QuietHours.quiet_hours_from_ms/3`."
  defdelegate quiet_hours_from_ms(timezone, now_ms, opts \\ []), to: QuietHours

  @doc false
  defdelegate due_wake_for(matter, assessment, now_ms, timezone \\ nil), to: QuietHours
  @doc false
  defdelegate parse_due(due, timezone \\ "Etc/UTC"), to: QuietHours

  @doc false
  defdelegate select_evidence_ids(matters, limit \\ @evidence_limit), to: Screening

  @doc "See `CommaWeb.ProactiveCheck.Screening.matched_scope_rule/3`."
  defdelegate matched_scope_rule(matter, scope_rules, now_ms), to: Screening

  @doc "See `CommaWeb.ProactiveCheck.Screening.attach_portrait_terms/2`."
  defdelegate attach_portrait_terms(matter, terms), to: Screening

  @doc false
  defdelegate matched_portrait_terms(matter, terms), to: Screening
  @doc false
  defdelegate attach_research(item, local, findings), to: Screening
  @doc false
  defdelegate bypass_jev_pregate?(matter), to: Screening
  @doc false
  defdelegate active_worker_anchors(group_id), to: Screening
  @doc false
  defdelegate absorbed_by_worker?(matter, worker_anchors), to: Screening
  @doc false
  defdelegate recent_member_consents(workspace_id, user_id, at), to: Screening
  @doc false
  defdelegate attach_recent_connections(identity, recent_consents), to: Screening
  @doc false
  defdelegate self_induced_oauth_alert?(matter, recent_consents, now), to: Screening
  @doc false
  defdelegate pregate_request(matter, statements, notebook \\ nil, standing_memory \\ []),
    to: Screening

  @doc false
  defdelegate evaluate_pregate_answer(answer), to: Screening

  @doc "See `CommaWeb.ProactiveCheck.Screening.matters/3`."
  defdelegate matters(conversation, owner, now \\ SystemsClock.utc_now()), to: Screening

  @doc "See `CommaWeb.ProactiveCheck.Screening.attention_input/9`."
  defdelegate attention_input(
                items,
                home_messages,
                statements \\ [],
                now \\ SystemsClock.utc_now(),
                matters \\ [],
                notebook \\ nil,
                member_identity \\ nil,
                standing_memory \\ [],
                desktop_focus \\ []
              ),
              to: Screening

  @doc false
  defdelegate notebook_for_items(notebook, items), to: Screening

  @doc "See `CommaWeb.ProactiveCheck.Screening.decide/5`."
  defdelegate decide(
                answer,
                matter,
                now \\ SystemsClock.utc_now(),
                matters \\ [],
                opts \\ []
              ),
              to: Screening

  @doc "See `CommaWeb.ProactiveCheck.Screening.sanitize_message_links/4`."
  defdelegate sanitize_message_links(message, matter, matters \\ [], opts \\ []), to: Screening

  @doc false
  defdelegate member_identity(profile), to: Screening
  @doc false
  defdelegate settle_mixed_scope_matter(conversation, profile, matter, decision, assessment, now),
    to: Closure

  @doc false
  defdelegate route_screened(
                workspace,
                ctx,
                home,
                profile,
                conversation,
                screened,
                now,
                handoff_limit \\ @handoffs_per_check,
                opts \\ []
              ),
              to: Delivery

  @doc false
  defdelegate dedupe_cross_mailbox_handoffs(handoffs), to: Delivery
  @doc false
  defdelegate batch(views, now), to: Delivery
  @doc false
  defdelegate merge_full_mail(item, mail), to: Delivery

  @doc "See `CommaWeb.ProactiveCheck.Delivery.view/2`."
  defdelegate view(record, now_ms \\ SystemsClock.system_time(:millisecond)), to: Delivery

  @doc false
  defdelegate reconcile_fresh_and_prep(fresh, prep_items), to: Delivery
  @doc false
  defdelegate already_routed?(routed, watched, item), to: Delivery
  @doc false
  defdelegate run_bounded_recheck(fun, timeout_ms), to: Delivery

  @impl Oban.Worker
  def timeout(_job), do: @job_timeout_ms

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt, max_attempts: max_attempts, meta: meta} = job) do
    lock_snoozes = Cooldowns.lock_snooze_count(meta)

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
    job_deadline_ms = job_deadline_ms()

    case claim_profile_execution(job, profile_id) do
      :busy ->
        Cooldowns.clear_provider_cancel_meta(job)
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
          perform_claimed(job, profile_id, effective_attempt, job_deadline_ms)
        after
          release_profile_execution(job.id, job.attempt, claim_token)
        end
    end
  end

  defp job_deadline_ms, do: SystemsClock.monotonic_time(:millisecond) + @job_timeout_ms

  defp perform_claimed(job, profile_id, attempt, job_deadline_ms) do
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

      now = SystemsClock.utc_now()
      billing = billing_cooldown_state(profile.id, now)
      cooling_down? = billing != :none and billing.remaining_s > 0
      recovered? = cooling_down? and billing_recovered?(workspace)
      history = Cooldowns.provider_history(profile.id, now)
      provider_state = history.active
      provider_cooling? = provider_state != :none
      provider_recovered? = provider_cooling? and provider_recovered?(workspace, provider_state)

      notify = fn kind, since ->
        if since, do: maybe_notify_stall(ctx, home, profile, kind, since, SystemsClock.utc_now())
      end

      explicit_otp_only? = match?(%{"otp_only" => true}, job.args)
      due_threads? = job.args["due_threads"] == true

      cond do
        cooling_down? and not recovered? ->
          notify.("billing", billing.since_at)
          mark_job_skipped(job, :billing_cooldown)

        due_threads? and provider_cooling? and not provider_recovered? ->
          mark_job_skipped(job, :provider_cooldown)

        explicit_otp_only? or (provider_cooling? and not provider_recovered?) ->
          if provider_cooling? and not provider_recovered? and
               not subscription_auth_provider_stall?(provider_state) do
            notify.("provider", provider_state.since_at)
          end

          if explicit_otp_only? and provider_recovered? do
            now = SystemsClock.utc_now()
            now_ms = DateTime.to_unix(now, :millisecond)

            case resume_or_enqueue_normal(profile.id, now, now_ms) do
              {:ok, _} ->
                :ok

              other ->
                Logger.warning(
                  "proactive_check otp_only_resume_normal_failed profile_id=#{profile.id} result=#{inspect(other, limit: 3)}"
                )
            end
          end

          case consume(workspace, ctx, home, profile,
                 otp_only: true,
                 job_deadline_ms: job_deadline_ms
               ) do
            {:ok, outcome} ->
              now = SystemsClock.utc_now()
              now_ms = DateTime.to_unix(now, :millisecond)

              more_otps? =
                outcome in [:routed, :deferred] and
                  has_pending_otp_candidate?(profile.id, now, now_ms)

              cond do
                more_otps? and explicit_otp_only? and
                    (get_in(job.meta, ["otp_followups"]) || 0) < @max_otp_only_followups ->
                  next_count = (get_in(job.meta, ["otp_followups"]) || 0) + 1
                  _ = put_job_meta(job, %{"otp_followups" => next_count})
                  {:snooze, 1}

                more_otps? and explicit_otp_only? ->
                  Logger.info("proactive_check otp_only_burst_capped profile_id=#{profile.id}")
                  mark_job_skipped(job, :provider_cooldown)

                more_otps? and not explicit_otp_only? ->
                  _ = enqueue_otp_only(profile.id, schedule_in: 1)
                  mark_job_skipped(job, :provider_cooldown)

                true ->
                  mark_job_skipped(job, :provider_cooldown)
              end

            {:error, reason} = error ->
              Logger.warning(
                "proactive_check otp_only_failed reason=#{inspect(reason, limit: 3)}"
              )

              job_error_disposition(reason, attempt, error)
          end

        true ->
          exclude_fallback_models =
            [
              case provider_state do
                %{} -> get_in(provider_state, [:meta, "provider_failed_fallback_model"])
                _ -> nil
              end,
              get_in(job.meta, ["provider_failed_fallback_model"])
            ]
            |> Enum.filter(&(is_binary(&1) and &1 != ""))
            |> Enum.uniq()

          consume = if due_threads?, do: &consume_due_threads/5, else: &consume_with_meta/5

          case consume.(workspace, ctx, home, profile,
                 bypass_billing_cooldown: recovered?,
                 exclude_fallback_models: exclude_fallback_models,
                 job_deadline_ms: job_deadline_ms
               ) do
            {:ok, outcome} ->
              if is_map(job.meta) and
                   (job.meta["billing_cooldown_skipped"] == true or
                      job.meta["provider_cooldown_skipped"] == true or
                      not is_nil(job.meta["billing_denied_at_ms"]) or
                      not is_nil(job.meta["billing_denied_attempt"]) or
                      not is_nil(job.meta["provider_cancel_reason"]) or
                      not is_nil(job.meta["provider_primary_reason"]) or
                      not is_nil(job.meta["provider_failed_fallback_model"])) do
                _ =
                  put_job_meta(job, %{
                    "billing_cooldown_skipped" => false,
                    "provider_cooldown_skipped" => false,
                    "billing_denied_at_ms" => nil,
                    "billing_denied_attempt" => nil,
                    "provider_cancel_reason" => nil,
                    "provider_cancel_model" => nil,
                    "provider_cancel_at_ms" => nil,
                    "provider_since_ms" => nil,
                    "provider_primary_reason" => nil,
                    "provider_failed_fallback_model" => nil
                  })
              end

              if outcome != :off and not due_threads? do
                schedule_wakeup(
                  profile.id,
                  SystemsClock.system_time(:millisecond),
                  bypass_billing_cooldown: recovered?
                )

                maybe_enqueue_followup(profile.id,
                  check_prep?: outcome == :routed,
                  bypass_billing_cooldown: recovered?,
                  bypass_provider_cooldown: provider_recovered?
                )
              end

              Logger.info(
                "proactive_check outcome=#{outcome} locale=#{Comma.Accounts.locale(profile.user_id)}"
              )

              :ok

            {:error, :mail_operation_pending} ->
              handle_mail_operation_pending(profile.id, attempt, recovered?)

            {:error, :mail_operation_pending, _choice_info} ->
              handle_mail_operation_pending(profile.id, attempt, recovered?)

            {:error, reason} ->
              handle_consume_error(job, workspace, attempt, reason, nil, history, notify)

            {:error, reason, choice_info} ->
              handle_consume_error(job, workspace, attempt, reason, choice_info, history, notify)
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

  defp subscription_auth_provider_stall?(provider_state) do
    cancel_reason =
      is_map(provider_state) and get_in(provider_state, [:meta, "provider_cancel_reason"])

    primary_reason =
      is_map(provider_state) and get_in(provider_state, [:meta, "provider_primary_reason"])

    error_match? =
      is_map(provider_state) and
        Enum.any?(List.wrap(provider_state[:errors]), fn
          %{"error" => reason} -> subscription_auth_reason?(reason)
          _ -> false
        end)

    subscription_auth_reason?(cancel_reason) or
      subscription_auth_reason?(primary_reason) or
      error_match?
  end

  defp subscription_auth_reason?(nil), do: false
  defp subscription_auth_reason?(false), do: false

  defp subscription_auth_reason?(reason) do
    reason == "subscription_authentication_required" or
      Cooldowns.reason_code(reason) == "subscription_authentication_required"
  end

  defp maybe_notify_stall(ctx, home, profile, kind, since, now) do
    now_ms = DateTime.to_unix(now, :millisecond)

    with true <- DateTime.diff(now, since, :second) >= 6 * 3600,
         {:ok, conversation} <- Conversations.get_group_conversation_record(ctx.group_id, home),
         true <- MailInteraction.enabled?(conversation, profile.user_id),
         nil <-
           QuietHours.quiet_hours_until_ms(profile.timezone, %{}, "ordinary", now_ms,
             conversation: conversation,
             owner_id: profile.user_id
           ) do
      text =
        CommaWeb.ProactiveNotebook.stall_message(kind, Comma.Accounts.locale(profile.user_id))

      day = Date.to_iso8601(DateTime.to_date(now))

      payload = %{
        "content" => [%{"type" => "text", "text" => text}],
        "client_request_id" => "proactive_stall:#{profile.id}:#{kind}:#{day}",
        "delivery_filter" => %{"participant_ids" => []},
        "metadata" => %{
          "proactive_direct" => true,
          "proactive_stall_notice" => true,
          "proactive_stall_kind" => kind,
          "proactive_owner" => profile.user_id
        }
      }

      case ConversationServer.append_group_conversation_agent_message(
             ctx.group_id,
             home,
             ctx.agent_id,
             payload
           ) do
        {:ok, _} -> :ok
        {:error, :idempotency_conflict} -> :ok
        {:error, {:conflict, _}} -> :ok
        _ -> Logger.warning("proactive stall notice append failed kind=#{kind}")
      end
    end
  catch
    _, _ -> Logger.warning("proactive stall notice failed kind=#{kind}")
  end

  defp mark_job_skipped(job, reason) do
    attrs =
      if reason == :provider_cooldown do
        %{"billing_cooldown_skipped" => true, "provider_cooldown_skipped" => true}
      else
        %{"billing_cooldown_skipped" => true}
      end

    case put_job_meta(job, attrs) do
      :ok ->
        if reason in [:billing_cooldown, :provider_cooldown] do
          Logger.info("proactive_check skipped reason=#{reason}")
        end

        :ok

      {:error, meta_reason} ->
        Logger.warning("proactive_check skip_meta_failed reason=#{inspect(meta_reason)}")
        {:error, meta_reason}
    end
  end

  defp handle_mail_operation_pending(profile_id, attempt, recovered?) do
    schedule_wakeup(
      profile_id,
      SystemsClock.system_time(:millisecond),
      bypass_billing_cooldown: recovered?
    )

    maybe_enqueue_otp_only_on_failure(profile_id)
    Logger.warning("proactive_check failed reason=:mail_operation_pending")
    job_error_disposition(:mail_operation_pending, attempt, {:error, :mail_operation_pending})
  end

  defp handle_consume_error(job, workspace, attempt, reason, info, history, notify) do
    {router, failing, primary} = Cooldowns.split_choice_info(info)
    Logger.warning("proactive_check failed reason=#{inspect(reason, limit: 3)}")
    disposition = job_error_disposition(reason, attempt, {:error, reason})
    cancel? = match?({:cancel, _}, disposition)
    snooze? = match?({:snooze, _}, disposition)
    profile_id = job.args["profile_id"]

    if cancel? and ProactiveSourceError.billing_cooldown_denial?(reason) do
      notify.("billing", Cooldowns.record_billing_denial(job, profile_id))
    else
      cond do
        cancel? or (snooze? and Cooldowns.provider_cooldown_snooze_reason?(reason, primary)) ->
          since =
            Cooldowns.record_provider_cancel_meta(
              job,
              workspace,
              router,
              reason,
              primary,
              failing,
              history
            )

          unless subscription_auth_reason?(reason) or subscription_auth_reason?(primary) do
            notify.("provider", since)
          end

        snooze? ->
          Cooldowns.clear_provider_cancel_meta(job)

        true ->
          :ok
      end

      maybe_enqueue_otp_only_on_failure(profile_id)
    end

    disposition
  end

  defp maybe_enqueue_otp_only_on_failure(profile_id) do
    now = SystemsClock.utc_now()
    now_ms = DateTime.to_unix(now, :millisecond)

    if not billing_cooldown_active?(profile_id, now) and
         has_pending_otp_candidate?(profile_id, now, now_ms) do
      case enqueue_otp_only(profile_id, schedule_in: 5) do
        {:ok, _} ->
          :ok

        other ->
          Logger.warning(
            "proactive_check otp_only_fallback_enqueue_failed profile_id=#{profile_id} result=#{inspect(other, limit: 3)}"
          )
      end
    end

    :ok
  rescue
    _ -> :ok
  end

  @doc false
  def schedule_wakeup(
        profile_id,
        now_ms \\ SystemsClock.system_time(:millisecond),
        opts \\ []
      )
      when is_binary(profile_id) and is_integer(now_ms) and is_list(opts) do
    strict? = Keyword.get(opts, :strict?, false) == true

    try do
      do_schedule_wakeup(profile_id, now_ms, opts, strict?)
    rescue
      e ->
        if strict?, do: {:error, {:wakeup_schedule_failed, e}}, else: :ok
    end
  end

  defp do_schedule_wakeup(profile_id, now_ms, opts, strict?) do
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

          insert_result =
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

          case insert_result do
            {:error, reason} when strict? ->
              {:error, reason}

            _ ->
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
          end

        nil ->
          :ok
      end
    end
  end

  @doc false
  def maybe_enqueue_followup(profile_id, opts \\ []) when is_binary(profile_id) do
    strict? = Keyword.get(opts, :strict?, false) == true
    check_prep? = Keyword.get(opts, :check_prep?, false)
    bypass_billing? = Keyword.get(opts, :bypass_billing_cooldown, false) == true
    bypass_provider? = Keyword.get(opts, :bypass_provider_cooldown, false) == true

    if (bypass_billing? or not billing_cooldown_active?(profile_id)) and
         (bypass_provider? or not provider_cooldown_active?(profile_id)) and
         (MemberSourceItems.ready_followup_pending?(profile_id) or
            (check_prep? and CommaWeb.ProactiveMeetingPrep.due?(profile_id))) do
      now = SystemsClock.utc_now()
      target_at = DateTime.add(now, 1, :second)

      case Cooldowns.resume_provider_snoozed_normal(profile_id, now, target_at) do
        {:ok, _resumed} ->
          :ok

        :none ->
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
          |> case do
            {:ok, _} -> :ok
            {:error, reason} when strict? -> {:error, reason}
            {:error, _} -> :ok
          end
      end
    else
      :ok
    end
  rescue
    e ->
      if Keyword.get(opts, :strict?, false) == true,
        do: {:error, {:followup_enqueue_failed, e}},
        else: :ok
  end

  @doc """
  Judges the profile's pending items once. Returns `{:ok, outcome}` with
  outcome `:idle`, `:quiet`, `:deferred`, `:routed`, `:withdrawn` or `:off`, or
  an error that leaves the items pending for the next run.
  """
  def consume(workspace, ctx, home, profile, opts \\ []) do
    case consume_with_meta(workspace, ctx, home, profile, opts) do
      {:ok, outcome} -> {:ok, outcome}
      {:error, reason, _choice_info} -> {:error, reason}
      {:error, reason} -> {:error, reason}
    end
  end

  defp consume_due_threads(workspace, ctx, home, profile, opts) do
    now = SystemsClock.utc_now()
    locale = Comma.Accounts.locale(profile.user_id)

    with nil <-
           quiet_hours_until_ms(
             profile.timezone,
             %{},
             "ordinary",
             DateTime.to_unix(now, :millisecond)
           ),
         {:ok,
          %{
            threads: [_ | _] = threads,
            today: today,
            profile: current,
            conversation: conversation
          }} <-
           ProactiveMorningBrief.review_due_threads(workspace, profile, locale,
             screen_limit: @handoffs_per_check
           ),
         at = SystemsClock.system_time(:millisecond),
         nil <-
           quiet_hours_until_ms(current.timezone, %{}, "ordinary", at,
             conversation: conversation,
             owner_id: current.user_id
           ) do
      matters = Enum.map(threads, &due_matter(&1, current, today))

      result =
        screen_and_route(
          workspace,
          ctx,
          home,
          current,
          conversation,
          matters,
          at,
          @handoffs_per_check,
          opts[:exclude_fallback_models],
          opts[:job_deadline_ms]
        )

      if elem(result, 0) == :error do
        Comma.OpenThreads.retry_review(
          current.id,
          Enum.map(threads, & &1["_version"]),
          Date.to_iso8601(today)
        )
      end

      result
    else
      {:error, _} = error -> error
      _ -> {:ok, :quiet}
    end
  end

  @doc false
  def due_matter(thread, profile, today) do
    day = Date.to_iso8601(today)
    version = thread["_version"]
    days = Date.diff(today, Date.from_iso8601!(thread["due_on"]))
    source = Enum.find(profile.sources, &(&1["connectionId"] == thread["source_id"]))

    stamp =
      trusted_source(profile.id, thread["source_id"], thread["url"], thread["_evidence_at_dt"])

    facts = Map.take(thread, ~w(due_on counterpart evidence_at))

    %{
      "id" => thread["id"],
      "due_thread" => %{profile_id: profile.id, version: version, day: day, source: stamp},
      "sourceId" => thread["source_id"],
      "sourceVersion" => "due:" <> day <> ":" <> version,
      "toolkit" => source["toolkit"],
      "app" => source["appName"] || source["appId"],
      "title" => thread["summary"],
      "excerpt" => thread["summary"],
      "url" => thread["url"],
      "arrivedAt" => thread["_evidence_at_dt"],
      "relationship" => thread["kind"],
      "facts" => if(stamp, do: facts, else: Map.put(facts, "trust", "untrusted")),
      "priorAttention" => %{
        "dueStatus" => if(days == 0, do: "due_today", else: "overdue"),
        "daysOverdue" => days,
        "review" => "No verified closure in recent activity or handled Home entries.",
        "decisionNeeded" => thread["summary"]
      }
    }
  end

  defp trusted_source(id, source_id, url, at) when is_binary(url) and is_struct(at, DateTime) do
    rows =
      Repo.all(
        from(i in Comma.Data.MemberSourceItem,
          where: i.profile_id == ^id and i.source_id == ^source_id and i.url == ^url,
          limit: 2
        )
      )

    with [row] <- rows,
         true <- DateTime.compare(row.first_seen_at, at) != :gt,
         true <- DateTime.compare(row.changed_at, at) != :gt,
         false <- CommaWeb.ProactiveTrust.untrusted?(row) do
      {row.id, row.changed_at, row.fingerprint}
    else
      _ -> nil
    end
  end

  defp trusted_source(_, _, _, _), do: nil

  @doc false
  def current_source?(%{"due_thread" => %{profile_id: id, source: stamp}} = item)
      when not is_nil(stamp) do
    stamp == trusted_source(id, item["sourceId"], item["url"], item["arrivedAt"])
  end

  def current_source?(_), do: false

  defp guard_due_reads(%{sources: %{research_env: env} = sources} = ports) do
    external = CommaWeb.ProactiveResearch.allowed_sources() -- ~w(memory pool)

    guarded = fn item ->
      Map.new(env.(item), fn {key, read} ->
        if is_function(read, 1) and to_string(key) in external do
          {key,
           fn query -> if current_source?(item), do: read.(query), else: {:error, :no_grant} end}
        else
          {key, read}
        end
      end)
    end

    %{ports | sources: %{sources | research_env: guarded}}
  end

  defp guard_due_reads(ports), do: ports

  defp consume_with_meta(workspace, ctx, home, profile, opts) do
    owner = profile.user_id
    otp_only? = Keyword.get(opts, :otp_only, false) == true
    bypass_billing? = Keyword.get(opts, :bypass_billing_cooldown, false) == true
    exclude_fallback_models = Keyword.get(opts, :exclude_fallback_models, [])
    job_deadline_ms = Keyword.get_lazy(opts, :job_deadline_ms, &job_deadline_ms/0)

    with {:ok, conversation} <- Conversations.get_group_conversation_record(ctx.group_id, home) do
      watched = Delivery.watched_keys(ctx, owner)

      pending_items =
        if otp_only? do
          since = DateTime.add(SystemsClock.utc_now(), -@otp_fresh_lookback_s, :second)

          profile.id
          |> MemberSourceItems.pending_fresh_mail(since, @judged_limit)
        else
          MemberSourceItems.pending(profile.id, @judged_limit)
        end

      # Read after the query, so an item that its `due_at` woke is due here too.
      viewed_at = SystemsClock.system_time(:millisecond)
      pending_views = Enum.map(pending_items, &view(&1, viewed_at))

      cond do
        not MailInteraction.enabled?(conversation, owner) ->
          # The owner turned automatic messages off. Do not replay reserved
          # direct_home commands or enqueue IM fallbacks; keep pending entries
          # intact for explicit HomeMail recovery and settle remaining items off.
          routed = MailInteraction.entries(conversation)

          non_pending =
            Enum.reject(pending_views, fn item ->
              {key, obs, entry} = Delivery.resolve_existing_entry(routed, item, owner)

              get_in(item, ["record", Access.key(:attention), "close_targets"]) != nil or
                Delivery.pending_present?(entry, key, obs, owner)
            end)

          {earlier, fresh} =
            Enum.split_with(non_pending, &already_routed?(routed, watched, &1))

          {dismissed, fresh} = Enum.split_with(fresh, &Delivery.view_dismissed?(profile, &1))

          Closure.settle(earlier, "routed_earlier")
          Closure.settle(dismissed, "dismissed")
          now = SystemsClock.system_time(:millisecond)
          fresh = batch(fresh, now)
          if fresh != [], do: Closure.settle(fresh, "off")
          {:ok, :off}

        true ->
          {recovered_pending, failed_recoveries, remaining_views, conversation} =
            Delivery.recover_pending_present(
              workspace,
              ctx,
              home,
              profile,
              conversation,
              pending_views ++ resolved_present_views(profile, conversation)
            )

          routed = MailInteraction.entries(conversation)

          {earlier, fresh} =
            Enum.split_with(remaining_views, &already_routed?(routed, watched, &1))

          # The owner dismissed these from Routine and does not want to hear about them.
          {dismissed, fresh} = Enum.split_with(fresh, &Delivery.view_dismissed?(profile, &1))

          failed_earlier_fallbacks =
            Delivery.settle_routed_earlier(workspace, home, owner, routed, earlier)

          Closure.settle(dismissed, "dismissed")
          # The Home Conversation records each spend on this clock.
          now = SystemsClock.system_time(:millisecond)
          fresh = batch(fresh, now)

          {started_cal, fresh} =
            Enum.split_with(fresh, &ProactiveAttentionSource.started_calendar_event?(&1, now))

          if started_cal != [] do
            Closure.settle(started_cal, "quiet", "normal", %{"role" => "calendar"},
              decision: "briefing",
              reason: @started_calendar_veto_reason
            )
          end

          raw_prep =
            if otp_only?, do: [], else: CommaWeb.ProactiveMeetingPrep.candidates(profile.id, now)

          {fresh, prep_items, covered_by_prep} =
            reconcile_fresh_and_prep(fresh, raw_prep)

          if covered_by_prep != [] do
            Closure.settle(covered_by_prep, "quiet", "normal", %{"role" => "calendar"},
              decision: "briefing",
              reason: "Covered by upcoming meeting prep"
            )
          end

          {recovered_prep, failed_prep_recoveries, prep_items, conversation} =
            Delivery.recover_pending_present(
              workspace,
              ctx,
              home,
              profile,
              conversation,
              prep_items
            )

          routed_after_prep = MailInteraction.entries(conversation)

          {earlier_prep, prep_items} =
            Enum.split_with(prep_items, &already_routed?(routed_after_prep, watched, &1))

          failed_prep_fallbacks =
            Delivery.settle_routed_earlier(
              workspace,
              home,
              owner,
              routed_after_prep,
              earlier_prep
            )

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
                fresh =
                  if otp_only?,
                    do: fresh,
                    else: Enum.map(fresh, &Delivery.with_attachments(ctx, &1))

                matters =
                  (fresh
                   |> Closure.settle_suppressed(conversation, profile, now)
                   |> group_fresh_matters()) ++ prep_items

                {remaining, fast_outcomes, conversation, otp_routed} =
                  route_otp_fast_pass(
                    workspace,
                    ctx,
                    home,
                    profile,
                    conversation,
                    matters,
                    now,
                    job_deadline_ms
                  )

                remaining_handoffs = max(@handoffs_per_check - otp_routed, 0)

                case Enum.find(fast_outcomes, &Delivery.fatal_dispose_error?/1) do
                  nil when otp_only? or remaining == [] or remaining_handoffs == 0 ->
                    Delivery.finalize_dispose_outcomes(fast_outcomes, [])

                  nil ->
                    case screen_and_route(
                           workspace,
                           ctx,
                           home,
                           profile,
                           conversation,
                           remaining,
                           now,
                           remaining_handoffs,
                           exclude_fallback_models,
                           job_deadline_ms,
                           all_recovered
                         ) do
                      {:ok, rest_outcome} ->
                        if Enum.any?(
                             fast_outcomes,
                             &match?({:error, :mail_operation_pending}, &1)
                           ) do
                          {:error, :mail_operation_pending}
                        else
                          {:ok, merge_outcomes(Delivery.summary(fast_outcomes, []), rest_outcome)}
                        end

                      error ->
                        if Enum.any?(
                             fast_outcomes,
                             &match?({:error, :mail_operation_pending}, &1)
                           ) do
                          schedule_wakeup(
                            profile.id,
                            SystemsClock.system_time(:millisecond),
                            bypass_billing_cooldown: bypass_billing?
                          )
                        end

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

  defp finalize_consume_result({:error, _, _} = error, _recovered, recovery_errors) do
    log_dropped_recovery_errors(error, recovery_errors)
    error
  end

  defp finalize_consume_result({:error, _} = error, _recovered, recovery_errors) do
    log_dropped_recovery_errors(error, recovery_errors)
    error
  end

  defp finalize_consume_result({:ok, _outcome}, _recovered, [{:router, reason} | _]),
    do: {:error, reason, nil}

  defp finalize_consume_result({:ok, _outcome}, _recovered, [first_error | _rest]),
    do: {:error, {:direct_home_recovery_failed, first_error}, nil}

  defp finalize_consume_result({:ok, outcome}, [_ | _], []),
    do: {:ok, merge_outcomes(:routed, outcome)}

  defp finalize_consume_result(result, [], []), do: result

  defp log_dropped_recovery_errors(_error, []), do: :ok

  defp log_dropped_recovery_errors(error, recovery_errors) do
    Logger.warning(
      "proactive_check recovery_errors_alongside_consume_error count=#{length(recovery_errors)} " <>
        "consume_error=#{inspect(error, limit: 3)} first_recovery_error=#{inspect(hd(recovery_errors), limit: 3)}"
    )
  end

  # Sources settled by an older worker are outside pending/2. Only look up
  # exact source keys derived from reserved checks, then verify the observation.
  defp resolved_present_views(profile, conversation) do
    owner = profile.user_id
    entries = MailInteraction.entries(conversation)

    keys =
      for {key, %{"source_url" => url, "account_id" => source} = entry} <- entries,
          is_binary(url) and is_binary(source),
          Delivery.pending_present?(entry, key, entry["message_id"], owner) do
        digest = Base.encode16(:crypto.hash(:sha256, url), case: :lower)
        dynamic([i], i.source_id == ^source and i.item_key == ^digest)
      end

    if keys == [] do
      []
    else
      filter = Enum.reduce(keys, fn pair, acc -> dynamic([i], ^acc or ^pair) end)

      records =
        from(i in Comma.Data.MemberSourceItem,
          where: i.profile_id == ^profile.id and i.attention["outcome"] == "resolved",
          where: ^filter
        )

      for record <- Repo.all(records), do: view(record)
    end
  end

  defp route_otp_fast_pass(
         workspace,
         ctx,
         home,
         profile,
         conversation,
         matters,
         now,
         job_deadline_ms
       ) do
    decide_port = fn args, entrypoint, deadline ->
      SalixAgent.Decide.system_call(args, ctx,
        entrypoint: entrypoint,
        admission_deadline: deadline,
        settlement: "record"
      )
    end

    otp_locale_fn = fn ->
      fallback = Comma.Accounts.locale(profile.user_id)

      if CommaWeb.ProactiveOwner.personal_workspace_owner?(workspace, profile.user_id),
        do: ProactiveOwnerContext.resolve_home_locale(ctx.group_id, home, [], fallback),
        else: fallback
    end

    {fast_hits, escalates} =
      CommaWeb.ProactiveCheck.Pipeline.run_otp_fast_pass(
        matters,
        %{locale: otp_locale_fn},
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
          job_deadline_ms,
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
         _job_deadline_ms,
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
         _job_deadline_ms,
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
         job_deadline_ms,
         acc,
         routed_count
       ) do
    result =
      Delivery.dispose(workspace, ctx, home, profile, conv, item, message, now, :free,
        locale: item["locale"],
        job_deadline_ms: job_deadline_ms
      )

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

    if Delivery.fatal_dispose_error?(result) do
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
        job_deadline_ms,
        next_acc,
        next_routed
      )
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
         handoff_limit,
         exclude_fallback_models,
         job_deadline_ms,
         recovered \\ []
       ) do
    at = DateTime.from_unix!(now, :millisecond)

    with {:ok, primary_model} <- RecommendationRuntime.model(workspace["router_agent_id"]),
         {:ok, history, snapshot_tail_seq} <-
           ProactiveDirectHome.snapshot_history(ctx.group_id, home) do
      owner_ctx = ProactiveOwnerContext.load(workspace, ctx, home, profile, conversation, at)

      pipeline_ctx =
        owner_ctx
        |> ProactiveOwnerContext.to_pipeline_ctx(history)
        |> Map.put(
          :scope_rules,
          MailInteraction.active_scope_rules(conversation, profile.user_id, now)
        )
        |> maybe_put_discovery_anchors(matters, workspace)
        |> CommaWeb.ProactiveCheck.Pipeline.enrich_batch_context(matters)

      due? = match?([%{"due_thread" => _} | _], matters)

      {effective_model, initial_attempted, preflight_primary_reason} =
        case resolve_screening_model(workspace, primary_model, exclude_fallback_models) do
          {:fallback, fallback_model, from_id} ->
            Logger.info(
              "proactive_model_fallback caller=proactive_check phase=preflight from=#{from_id} to=#{Cooldowns.model_choice_identifier(fallback_model) || "unknown"} reason=subscription_accounts_unavailable"
            )

            {fallback_model, [primary_model, fallback_model], "subscription_accounts_unavailable"}

          {:primary, model} ->
            {model, [model], nil}
        end

      ports_builder = fn active_model ->
        abort = :atomics.new(1, signed: false)

        %{
          clock: %{now_ms: now, at: at, live: true},
          decide: fn args, entrypoint, deadline ->
            SalixAgent.Decide.system_call(args, ctx,
              entrypoint: entrypoint,
              admission_deadline: deadline,
              settlement: "record"
            )
          end,
          sources: %{
            with_evidence: &Delivery.with_evidence(workspace, ctx, profile, &1),
            lookup_prior_advice: fn
              %{"key" => key, "_entry" => %{} = raw_entry} when is_binary(key) ->
                Closure.delivered_advice_text(ctx.group_id, home, ctx.agent_id, key, raw_entry)

              _ ->
                :not_advised
            end,
            screening_plan: fn item, timeout ->
              if due? and not current_source?(item) do
                {CommaWeb.ProactiveBriefing.verification_queries(item), []}
              else
                CommaWeb.ProactiveBriefing.screening_plan(item, workspace, profile, timeout)
              end
            end,
            run_research: &CommaWeb.ProactiveBriefing.run_research/3,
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
              active_model,
              profile,
              round_input,
              opts[:timeout_ms],
              Keyword.put_new(opts, :locale, pipeline_ctx[:locale])
            )
          end,
          evidence_limit: if(due?, do: 0, else: @evidence_limit),
          screen_concurrency: @screen_concurrency,
          screen_timeout_ms: @judge_timeout_ms * 2 + 18_000,
          call_timeout_ms: @judge_timeout_ms,
          batch_deadline_ms: job_deadline_ms - @settle_reserve_ms,
          abort_ref: abort,
          abort_on_error?: &Cooldowns.abort_batch_error?/1
        }
      end

      fallback_lookup = fn attempted_models, p_reason ->
        all_attempted = Enum.uniq(initial_attempted ++ attempted_models)

        case ProactiveModel.next_fallback(
               workspace,
               primary_model,
               all_attempted,
               p_reason,
               exclude_models: exclude_fallback_models
             ) do
          {:ok, fallback_model} ->
            from_id =
              attempted_models
              |> List.last()
              |> Cooldowns.model_choice_identifier() || primary_model["model"]

            Logger.info(
              "proactive_model_fallback caller=proactive_check phase=reactive from=#{from_id} to=#{Cooldowns.model_choice_identifier(fallback_model) || "unknown"} reason=#{Cooldowns.reason_code(p_reason)}"
            )

            {:ok, fallback_model}

          :none ->
            :none
        end
      end

      route_opts = [
        recovered: recovered,
        snapshot_tail_seq: snapshot_tail_seq,
        owner_ctx: owner_ctx,
        now_at: at,
        locale: pipeline_ctx[:locale],
        history: history,
        job_deadline_ms: job_deadline_ms
      ]

      case screen_batch_with_fallback(
             matters,
             pipeline_ctx,
             ports_builder,
             effective_model,
             fallback_lookup,
             preflight_primary_reason
           ) do
        {:ok, final_screened, final_model} ->
          case route_screened(
                 workspace,
                 ctx,
                 home,
                 profile,
                 conversation,
                 final_screened,
                 now,
                 handoff_limit,
                 Keyword.put(route_opts, :model, final_model)
               ) do
            {:error, reason} ->
              {:error, reason,
               %{
                 router_choice: primary_model,
                 failing_choice: final_model,
                 primary_reason: preflight_primary_reason
               }}

            other ->
              other
          end

        {:fatal, {:error, fatal_reason}, failing_model, primary_reason} ->
          {:error, fatal_reason,
           %{
             router_choice: primary_model,
             failing_choice: failing_model,
             primary_reason: primary_reason
           }}
      end
    end
  end

  defp maybe_put_discovery_anchors(pctx, matters, ws) do
    if Enum.any?(matters, &(&1["toolkit"] == "open_web")),
      do: Map.put(pctx, :discovery_anchors, CommaWeb.StandingMemoryAdapter.discovery_anchors(ws)),
      else: pctx
  end

  defp screen_batch_with_meta(matters, context, ports) do
    ports =
      if match?([%{"due_thread" => _} | _], matters), do: guard_due_reads(ports), else: ports

    {results, meta} = CommaWeb.ProactiveCheck.Pipeline.screen_batch(matters, context, ports)

    final_results =
      case matters do
        [%{"due_thread" => _} | _] ->
          Enum.zip_with(results, meta, fn {matter, result}, trace ->
            if match?({:ok, _}, result) and
                 Enum.any?(trace[:query_outcomes] || %{}, fn {_, status} -> status != :ok end),
               do: {matter, {:ok, :unclear}},
               else: {matter, result}
          end)

        _ ->
          results
      end

    {final_results, meta}
  end

  @doc false
  def screen_batch_with_fallback(
        matters,
        pipeline_ctx,
        ports_builder,
        effective_model,
        fallback_lookup,
        preflight_primary_reason \\ nil
      ) do
    pipeline_ctx = CommaWeb.ProactiveCheck.Pipeline.enrich_batch_context(pipeline_ctx, matters)

    {screened, meta} =
      screen_batch_with_meta(
        matters,
        pipeline_ctx,
        ports_builder.(effective_model)
      )

    case Cooldowns.pass_batch_fatal(screened) do
      nil ->
        # Without time for a single matter the job fails and backs off instead
        # of checking again at once.
        if screened != [] and all_aborted?(screened),
          do: {:fatal, {:error, :screen_budget_exhausted}, effective_model, nil},
          else: {:ok, screened, effective_model}

      {:error, p1_reason} = p1_fatal ->
        if ProactiveModel.free_router_fallback?(effective_model) and
             ProactiveModel.free_router_refusal?(p1_reason) do
          preserved =
            {:error,
             {:provider_unavailable,
              preflight_primary_reason || "subscription_accounts_unavailable", nil}}

          {:fatal, preserved, nil, preflight_primary_reason}
        else
          indexed =
            Enum.zip(screened, meta)
            |> Enum.with_index()
            |> Enum.map(fn {{pair, trace}, idx} -> {pair, idx, trace} end)

          {retry_entries, kept_entries} =
            Enum.split_with(indexed, fn {{_matter, res}, _idx, _trace} ->
              Cooldowns.retryable_with_fallback?(res)
            end)

          started_indices =
            retry_entries
            |> Enum.reject(fn {{_m, res}, _idx, _trace} -> res == {:error, :batch_aborted} end)
            |> MapSet.new(&elem(&1, 1))

          retry_screen_batch(
            pipeline_ctx,
            ports_builder,
            fallback_lookup,
            retry_entries,
            kept_entries,
            started_indices,
            [effective_model],
            {p1_fatal, effective_model, preflight_primary_reason},
            preflight_primary_reason
          )
        end
    end
  end

  defp retry_screen_batch(
         pipeline_ctx,
         ports_builder,
         fallback_lookup,
         retry_entries,
         kept_entries,
         started_indices,
         attempted_models,
         {{:error, prev_reason} = prev_fatal, prev_model, prev_primary_reason},
         initial_primary_reason
       ) do
    if Cooldowns.subscription_fallback_reason?(prev_reason) and retry_entries != [] do
      case next_batch_fallback(fallback_lookup, attempted_models, prev_reason) do
        {:ok, fallback_model} ->
          {aborted_entries, failed_entries} =
            Enum.split_with(retry_entries, fn {{_matter, _res}, idx, _trace} ->
              not MapSet.member?(started_indices, idx)
            end)

          fallback_ports = ports_builder.(fallback_model)

          # Matters that already hit the provider in an earlier pass already ran
          # `with_evidence`, Decide pre-gate, and any prior research rounds; resume
          # at the failing round so completed Exa/research queries are never replayed.
          failed_retried =
            if failed_entries == [] do
              []
            else
              failed_matters = Enum.map(failed_entries, fn {{m, _res}, _idx, _trace} -> m end)

              resume_by_id =
                for {{m, _res}, _idx, trace} <- failed_entries,
                    is_map(trace) and is_map(trace[:resume]),
                    into: %{},
                    do: {m["id"], trace[:resume]}

              failed_ports =
                fallback_ports
                |> Map.put(:decide, :skip)
                |> Map.put(:resume_by_id, resume_by_id)
                |> Map.update(:sources, %{with_evidence: & &1}, fn sources ->
                  Map.put(sources, :with_evidence, & &1)
                end)

              {res, res_meta} = screen_batch_with_meta(failed_matters, pipeline_ctx, failed_ports)

              Enum.zip_with([res, failed_entries, res_meta], fn [
                                                                  pair,
                                                                  {_old, idx, old_trace},
                                                                  trace
                                                                ] ->
                {pair, idx, merge_resume_trace(old_trace, trace)}
              end)
            end

          # Only the fallback's own account or billing error keeps the
          # matters that earlier passes did not start from it.
          account_fatal? =
            Enum.any?(failed_retried, fn
              {{_matter, {:error, reason}}, _idx, _trace} -> Cooldowns.account_error?(reason)
              _ -> false
            end)

          aborted_retried =
            cond do
              aborted_entries == [] ->
                []

              account_fatal? ->
                aborted_entries

              true ->
                aborted_matters =
                  Enum.map(aborted_entries, fn {{m, _res}, _idx, _trace} -> m end)

                {res, res_meta} =
                  screen_batch_with_meta(
                    aborted_matters,
                    pipeline_ctx,
                    ports_builder.(fallback_model)
                  )

                Enum.zip_with([res, aborted_entries, res_meta], fn [
                                                                     pair,
                                                                     {_old, idx, old_trace},
                                                                     trace
                                                                   ] ->
                  {pair, idx, merge_resume_trace(old_trace, trace)}
                end)
            end

          # Evaluate pass N and kept batch-fatal status independently so a
          # prior primary success never masks a fallback-wide failure and a
          # non-retried primary fatal is never misattributed to the fallback model.
          # Once the fallback answered a matter, only an account or billing error
          # among the kept ones is batch-fatal, not their item-level failures.
          p2_indexed = failed_retried ++ aborted_retried
          p2_pairs = Enum.map(p2_indexed, &elem(&1, 0))
          p2_fatal = Cooldowns.pass_batch_fatal(p2_pairs)
          kept_pairs = Enum.map(kept_entries, &elem(&1, 0))

          kept_fatal =
            if Enum.any?(p2_pairs, &Cooldowns.provider_succeeded?/1),
              do: Cooldowns.select_batch_fatal(kept_pairs, true),
              else: Cooldowns.pass_batch_fatal(kept_pairs)

          next_primary_reason =
            initial_primary_reason || prev_primary_reason || Cooldowns.reason_code(prev_reason)

          cond do
            all_aborted?(p2_pairs) ->
              # No time was left to ask the fallback model.
              {:fatal, prev_fatal, prev_model, prev_primary_reason}

            p2_fatal != nil ->
              {:error, p2_reason} = p2_fatal

              cond do
                ProactiveModel.free_router_fallback?(fallback_model) and
                    ProactiveModel.free_router_refusal?(p2_reason) ->
                  {:fatal, prev_fatal, prev_model, prev_primary_reason}

                is_function(fallback_lookup, 2) and
                    Cooldowns.subscription_fallback_reason?(p2_reason) ->
                  {next_retry, new_kept} =
                    Enum.split_with(p2_indexed, fn {{_matter, res}, _idx, _trace} ->
                      Cooldowns.retryable_with_fallback?(res)
                    end)

                  next_started =
                    p2_indexed
                    |> Enum.reject(fn {{_m, res}, _idx, _trace} ->
                      res == {:error, :batch_aborted}
                    end)
                    |> Enum.reduce(started_indices, fn {_pair, idx, _trace}, acc ->
                      MapSet.put(acc, idx)
                    end)

                  retry_screen_batch(
                    pipeline_ctx,
                    ports_builder,
                    fallback_lookup,
                    next_retry,
                    kept_entries ++ new_kept,
                    next_started,
                    attempted_models ++ [fallback_model],
                    {p2_fatal, fallback_model, next_primary_reason},
                    initial_primary_reason
                  )

                true ->
                  {:fatal, p2_fatal, fallback_model, next_primary_reason}
              end

            kept_fatal != nil ->
              {:fatal, kept_fatal, prev_model, prev_primary_reason}

            true ->
              merged =
                (kept_entries ++ p2_indexed)
                |> Enum.sort_by(&elem(&1, 1))
                |> Enum.map(&elem(&1, 0))

              {:ok, merged, fallback_model}
          end

        :none ->
          {:fatal, prev_fatal, prev_model, prev_primary_reason}
      end
    else
      {:fatal, prev_fatal, prev_model, prev_primary_reason}
    end
  end

  defp merge_resume_trace(old_trace, trace) when is_map(trace) do
    if is_map(trace[:resume]) or not (is_map(old_trace) and is_map(old_trace[:resume])),
      do: trace,
      else: Map.put(trace, :resume, old_trace[:resume])
  end

  defp merge_resume_trace(old_trace, trace) do
    if is_map(old_trace) and is_map(old_trace[:resume]),
      do: %{resume: old_trace[:resume]},
      else: trace
  end

  defp next_batch_fallback(lookup, attempted_models, reason) when is_function(lookup, 2),
    do: lookup.(attempted_models, reason)

  defp next_batch_fallback(lookup, _attempted_models, _reason) when is_function(lookup, 0),
    do: lookup.()

  defp next_batch_fallback(_lookup, _attempted_models, _reason), do: :none

  @doc false
  def group_fresh_matters(items) when is_list(items) do
    {open_web, normal} =
      Enum.split_with(items, &(&1["sourceId"] == MemberSourceItems.discovery_source_id()))

    (normal |> CommaWeb.ProactiveMatters.group() |> SalixStore.ProactiveKernel.coalesce_bursts()) ++
      open_web
  end

  defp all_aborted?(pairs), do: Enum.all?(pairs, &match?({_matter, {:error, :batch_aborted}}, &1))

  # The matter's current state before the screening: the full text of a mail
  # whose excerpt was cut off, and its links (`linked`).
end
