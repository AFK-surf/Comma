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
    ProactiveMatters,
    ProactiveNotebook,
    ProactiveResolution,
    ProactiveRoutine,
    ProactiveSourceError,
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
  # Cooldown after a billing-denied cancel (`:insufficient_credits` or denied
  # billing status) or a provider/model failure cancel/discard so 15-minute
  # polls and webhooks do not re-enqueue doomed checks 96+ times a day while
  # still recovering automatically after top-ups or provider recovery.
  @billing_denied_cooldown_s 2 * 60 * 60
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
  @code_max_age_ms 10 * 60 * 1000
  @code_future_skew_ms 60 * 1000
  @prep_min_lead_ms 5 * 60 * 1000
  @wakeup_safety_margin_ms 2_000
  @wakeup_min_delay_ms 5_000
  @levels_by_rank ~w(low normal ask high critical)
  @started_calendar_veto_reason "Calendar event has already started."
  @routine_calendar_reminder_veto_reason "Automated calendar reminder email; pre-meeting prep handles upcoming meetings."
  @slack_veto_reasons %{
    other_users: "Watched-channel Slack message addressed to other user(s).",
    other_thread: "Watched-channel Slack thread reply belongs to other participant(s).",
    unaddressed_group:
      "Watched-channel Slack message does not address this member and shows no urgent owner obligation."
  }

  def enqueue(profile_id) when is_binary(profile_id) do
    cond do
      billing_cooldown_active?(profile_id) ->
        {:ok, :billing_cooldown}

      provider_cooldown_active?(profile_id) ->
        {:ok, :provider_cooldown}

      true ->
        %{"profile_id" => profile_id} |> new() |> then(&Oban.insert(Comma.Oban, &1))
    end
  end

  @doc false
  def billing_cooldown_active?(profile_id, now \\ SystemsClock.utc_now())
      when is_binary(profile_id) do
    cutoff = DateTime.add(now, -@billing_denied_cooldown_s, :second)

    from(j in Oban.Job,
      where:
        j.state == "cancelled" and
          j.cancelled_at >= ^cutoff and
          j.worker == "CommaWeb.ProactiveCheck" and
          fragment("? @> ?", j.args, ^%{"profile_id" => profile_id}),
      select: j.errors
    )
    |> Repo.all()
    |> Enum.any?(&ProactiveSourceError.billing_cancel_errors?/1)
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
  def perform(%Oban.Job{args: %{"profile_id" => profile_id}, attempt: attempt}) do
    Logger.metadata(profile_id: profile_id)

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

      case consume(workspace, ctx, home, profile) do
        {:ok, outcome} ->
          if outcome != :off do
            schedule_wakeup(profile.id)
            maybe_enqueue_followup(profile.id)
          end

          Logger.info(
            "proactive_check outcome=#{outcome} locale=#{Comma.Accounts.locale(profile.user_id)}"
          )

          :ok

        {:error, reason} = error ->
          Logger.warning("proactive_check failed reason=#{inspect(reason, limit: 3)}")
          job_error_disposition(reason, attempt, error)
      end
    else
      # A removed profile or an owner who left the workspace has nothing to tell.
      _ -> :ok
    end
  end

  @doc false
  def schedule_wakeup(profile_id, now_ms \\ SystemsClock.system_time(:millisecond))
      when is_binary(profile_id) and is_integer(now_ms) do
    case MemberSourceItems.next_wakeup_at(profile_id, now_ms) do
      wakeup_ms when is_integer(wakeup_ms) ->
        scheduled_ms = max(wakeup_ms + @wakeup_safety_margin_ms, now_ms + @wakeup_min_delay_ms)

        %{"profile_id" => profile_id, "wakeup" => true}
        |> new(
          scheduled_at: DateTime.from_unix!(scheduled_ms, :millisecond),
          unique: [
            period: :infinity,
            fields: [:worker, :args],
            states: [:available, :scheduled]
          ],
          replace: [scheduled: [:scheduled_at]]
        )
        |> then(&Oban.insert(Comma.Oban, &1))

        :ok

      nil ->
        :ok
    end
  rescue
    _ -> :ok
  end

  @doc false
  def maybe_enqueue_followup(profile_id) when is_binary(profile_id) do
    if not billing_cooldown_active?(profile_id) and
         not provider_cooldown_active?(profile_id) and
         MemberSourceItems.unscreened_pending?(profile_id) do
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
      routed = MailInteraction.entries(conversation)

      watched = watched_keys(ctx, owner)

      {earlier, fresh} =
        profile.id
        |> MemberSourceItems.pending(@judged_limit)
        |> Enum.map(&view/1)
        |> Enum.split_with(&already_routed?(routed, watched, &1))

      # The owner dismissed these from Routine and does not want to hear about them.
      {dismissed, fresh} =
        Enum.split_with(
          fresh,
          &Comma.Recommendations.dismissed?(
            profile,
            &1["sourceId"],
            &1["url"],
            Comma.Recommendations.handled_item_version_ms(&1["record"])
          )
        )

      settle(earlier, "routed_earlier")
      settle(dismissed, "dismissed")
      # The Home Conversation records each spend on this clock.
      now = SystemsClock.system_time(:millisecond)
      fresh = batch(fresh, now)

      cond do
        not MailInteraction.enabled?(conversation, owner) ->
          # The owner turned automatic messages off. Nothing is judged or sent.
          if fresh != [], do: settle(fresh, "off")
          {:ok, :off}

        true ->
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

          {prep_items, prep_deferred?} = gate_prep_budget(conversation, owner, prep_items, now)

          cond do
            fresh == [] and prep_items == [] and prep_deferred? ->
              {:ok, :deferred}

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

              {remaining, fast_outcomes, conversation} =
                route_otp_fast_pass(
                  workspace,
                  ctx,
                  home,
                  profile,
                  conversation,
                  matters,
                  now
                )

              case Enum.find(fast_outcomes, &(elem(&1, 0) != :ok)) do
                nil when remaining == [] ->
                  {:ok, summary(fast_outcomes, [])}

                nil ->
                  case screen_and_route(
                         workspace,
                         ctx,
                         home,
                         profile,
                         conversation,
                         remaining,
                         now
                       ) do
                    {:ok, rest_outcome} ->
                      {:ok, merge_outcomes(summary(fast_outcomes, []), rest_outcome)}

                    error ->
                      error
                  end

                error ->
                  error
              end
          end
      end
    end
  end

  defp route_otp_fast_pass(workspace, ctx, home, profile, conversation, matters, now) do
    annotated =
      Enum.map(matters, fn matter ->
        {matter, CommaWeb.ProactiveOtpFastPath.candidate_code(matter, now)}
      end)

    if Enum.all?(annotated, &(elem(&1, 1) == :none)) do
      {matters, [], conversation}
    else
      locale = Comma.Accounts.locale(profile.user_id)

      classified =
        annotated
        |> SystemsClock.async_stream(
          fn
            {matter, {:ok, code}} ->
              {matter,
               CommaWeb.ProactiveOtpFastPath.classify_and_build(ctx, matter, code, locale)}

            {matter, :none} ->
              {matter, :escalate}
          end,
          max_concurrency: 4,
          timeout: 3_000,
          on_timeout: :kill_task,
          ordered: true
        )
        |> Enum.zip(matters)
        |> Enum.map(fn
          {{:ok, result}, _matter} -> result
          {{:exit, _reason}, matter} -> {matter, :escalate}
        end)

      {fast_hits, escalates} =
        Enum.split_with(classified, fn
          {_matter, {:fast_pass, _, _}} -> true
          _ -> false
        end)

      {to_deliver, overflow} = Enum.split(fast_hits, @handoffs_per_check)

      {outcomes, final_conv} =
        Enum.map_reduce(to_deliver, conversation, fn {_matter, {:fast_pass, item, message}},
                                                     conv ->
          result =
            dispose(workspace, ctx, home, profile, conv, item, message, now, :free)

          Logger.info("proactive_check otp_fastpass outcome=#{inspect(elem(result, 1))}")

          next_conv =
            case {result, ctx} do
              {{:ok, :routed}, %{group_id: group_id}} when is_binary(group_id) ->
                case Conversations.get_group_conversation_record(group_id, home) do
                  {:ok, %{} = refreshed} -> refreshed
                  _ -> conv
                end

              _ ->
                conv
            end

          {result, next_conv}
        end)

      remaining =
        Enum.map(overflow, &elem(&1, 0)) ++ Enum.map(escalates, &elem(&1, 0))

      {remaining, outcomes, final_conv}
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

  defp screen_and_route(workspace, ctx, home, profile, conversation, matters, now) do
    at = DateTime.from_unix!(now, :millisecond)

    with {:ok, model} <- RecommendationRuntime.model(workspace["router_agent_id"]),
         {:ok, history} <-
           Conversations.list_group_conversation_messages(ctx.group_id, home,
             tail: 12,
             limit: 12
           ) do
      known = matters(conversation, profile.user_id, at)
      statements = CommaWeb.MemberPortrait.statements(workspace)
      portrait_terms = CommaWeb.MemberPortrait.targets(statements)["terms"] || []

      notebook =
        ProactiveNotebook.context(workspace, profile.user_id, ctx.agent_id, %{
          ctx: ctx,
          home: home,
          conversation: conversation,
          profile: profile,
          portrait: statements
        })

      worker_anchors = active_worker_anchors(ctx.group_id)
      research_snapshot = CommaWeb.ProactiveResearch.snapshot(workspace, ctx, profile, at)
      identity = member_identity(profile)

      read = select_evidence_ids(matters, @evidence_limit)

      abort = :atomics.new(1, signed: false)

      screened =
        matters
        |> SystemsClock.async_stream(
          fn matter ->
            if :atomics.get(abort, 1) == 1 do
              {matter, {:error, :batch_aborted}}
            else
              matter =
                if MapSet.member?(read, matter["id"]),
                  do: with_evidence(workspace, ctx, profile, matter),
                  else: matter

              matter = attach_portrait_terms(matter, portrait_terms)

              if absorbed_by_worker?(matter, worker_anchors) do
                {matter,
                 {:ok,
                  {:settle_local, "briefing",
                   %{
                     "role" => "waiting",
                     "link" => "assigned",
                     "cost" => "",
                     "due" => nil,
                     "reversible" => true,
                     "repeats" => false,
                     "code" => false,
                     "reason" => "Handled by active station Task"
                   }}}}
              else
                case jev_pregate(ctx, matter, statements, notebook) do
                  {:quiet, assessment} ->
                    {matter, {:ok, {:settle_local, "briefing", assessment}}}

                  {:escalate_to_llm, weak_signal_bp} ->
                    input =
                      attention_input(
                        [matter],
                        history,
                        statements,
                        at,
                        known,
                        notebook,
                        identity
                      )

                    result =
                      screen(
                        workspace,
                        ctx,
                        model,
                        profile,
                        input,
                        matter,
                        at,
                        known,
                        research_snapshot,
                        notebook,
                        identity
                      )

                    if abort_batch_error?(result), do: :atomics.put(abort, 1, 1)

                    matter =
                      if is_integer(weak_signal_bp),
                        do: Map.put(matter, "weak_signal_bp", weak_signal_bp),
                        else: matter

                    {matter, result}
                end
              end
            end
          end,
          max_concurrency: @screen_concurrency,
          timeout: @judge_timeout_ms * 2 + 18_000,
          on_timeout: :kill_task,
          ordered: true
        )
        |> Enum.zip(matters)
        |> Enum.map(fn
          {{:ok, result}, _matter} -> result
          {{:exit, _reason}, matter} -> {matter, {:error, :model_timed_out}}
        end)

      route_screened(workspace, ctx, home, profile, conversation, screened, now)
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

  defp screen(
         workspace,
         ctx,
         model,
         profile,
         input,
         matter,
         now,
         known,
         research_snapshot,
         notebook,
         identity
       ) do
    allow_investigate? = matter["relationship"] != "in_your_junk_folder"
    effective_notebook = notebook_for_items(notebook, [matter])

    env =
      CommaWeb.ProactiveResearch.from_runtime(
        workspace,
        ctx,
        profile,
        matter["url"],
        research_snapshot
      )

    local =
      if allow_investigate?,
        do: CommaWeb.ProactiveResearch.local_context(matter, env),
        else: []

    input = if local == [], do: input, else: Map.put(input, "relatedContext", local)

    deadline_ms =
      SystemsClock.monotonic_time(:millisecond) + CommaWeb.ProactiveResearch.total_timeout_ms()

    investigate_screen(
      workspace,
      model,
      profile,
      input,
      matter,
      now,
      known,
      env,
      local,
      effective_notebook,
      identity,
      allow_investigate?,
      1,
      CommaWeb.ProactiveResearch.max_rounds(),
      deadline_ms,
      MapSet.new(),
      []
    )
  end

  defp investigate_screen(
         workspace,
         model,
         profile,
         input,
         matter,
         now,
         known,
         env,
         local,
         effective_notebook,
         identity,
         allow_investigate?,
         round,
         max_rounds,
         deadline_ms,
         seen_queries,
         all_findings
       ) do
    can_investigate? =
      allow_investigate? and round < max_rounds and
        deadline_ms - SystemsClock.monotonic_time(:millisecond) > 2_000

    round_input =
      input
      |> then(&if(all_findings == [], do: &1, else: Map.put(&1, "research", all_findings)))
      |> then(fn map ->
        if round > 1,
          do:
            map
            |> Map.put("investigationRound", round)
            |> Map.put("maxInvestigationRounds", max_rounds),
          else: map
      end)

    with {:ok, answer} <-
           RecommendationRenderer.attention(
             workspace,
             model,
             profile,
             round_input,
             @judge_timeout_ms,
             allow_investigate: can_investigate?
           ),
         {:ok, decision} <-
           decide(answer, matter, now, known,
             allow_investigate: can_investigate?,
             related_context: local,
             research: all_findings,
             notebook: effective_notebook,
             member_identity: identity
           ) do
      case decision do
        {:investigate, queries} ->
          fresh_queries =
            Enum.reject(queries, fn q ->
              MapSet.member?(seen_queries, {q["source"], String.downcase(q["query"])})
            end)

          remaining_ms = deadline_ms - SystemsClock.monotonic_time(:millisecond)

          if fresh_queries == [] or remaining_ms <= 1_000 do
            investigate_screen(
              workspace,
              model,
              profile,
              input,
              matter,
              now,
              known,
              env,
              local,
              effective_notebook,
              identity,
              false,
              max_rounds,
              max_rounds,
              deadline_ms,
              seen_queries,
              all_findings
            )
          else
            findings =
              CommaWeb.ProactiveResearch.run(fresh_queries, env,
                allow_web_read: CommaWeb.ProactiveEvidence.unfurl_allowed_item?(matter),
                timeout_ms: min(10_000, remaining_ms)
              )

            next_seen =
              Enum.reduce(fresh_queries, seen_queries, fn q, acc ->
                MapSet.put(acc, {q["source"], String.downcase(q["query"])})
              end)

            merged_findings = CommaWeb.ProactiveResearch.merge_findings(all_findings, findings)

            investigate_screen(
              workspace,
              model,
              profile,
              input,
              matter,
              now,
              known,
              env,
              local,
              effective_notebook,
              identity,
              allow_investigate?,
              round + 1,
              max_rounds,
              deadline_ms,
              next_seen,
              merged_findings
            )
          end

        {:handoff, item, message} ->
          attached_local = if item["decision"] == "signal", do: local, else: []
          {:ok, {:handoff, attach_research(item, attached_local, all_findings), message}}

        other ->
          {:ok, other}
      end
    end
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

  defp attach_research(item, [], []), do: item

  defp attach_research(item, local, findings) do
    all =
      if(local == [], do: [], else: [%{"source" => "local_context", "matches" => local}]) ++
        findings

    Map.put(item, "research", all)
  end

  @code_hint_re ~r/\b(verification code|verify code|passcode|otp|one[- ]time|login code|security code|sign[- ]in code|two[- ]factor|2fa|authentication code)\b|验证码|动态码|登录码/iu

  # Calibrated System-1 pre-gate (`SalixAgent.Decide` / Jev). Direct human
  # mentions or DMs, truncated or unread-attachment items, and verification/login
  # code candidates bypass directly to the full LLM screen. Any Decide error or
  # sub-threshold probability (< 9000 bp) also escalates to the full LLM screen.
  # The same Decide call also collects a calibrated `weak_signal_bp` score with
  # zero extra round trips for non-interrupting cross-source Notebook summaries.
  defp jev_pregate(ctx, matter, statements, notebook) do
    if bypass_jev_pregate?(matter) do
      {:escalate_to_llm, nil}
    else
      args = pregate_request(matter, statements, notebook)
      deadline = SystemsClock.monotonic_time(:millisecond) + 3_000

      case SalixAgent.Decide.system_call(args, ctx,
             entrypoint: "proactive_pregate",
             admission_deadline: deadline
           ) do
        {:ok, answer} ->
          choice = get_in(answer, ["answers", "gate", "choice"])
          prob_bp = get_in(answer, ["answers", "gate", "probabilities_bp", choice]) || 0
          weak_signal_bp = extract_weak_signal_bp(answer)

          case SalixStore.ProactiveKernel.gate_jev_decision(%{
                 choice: choice,
                 probability_bp: prob_bp
               }) do
            :quiet ->
              assessment =
                %{
                  "role" => "reference",
                  "link" => "subscribed",
                  "cost" => "",
                  "due" => nil,
                  "reversible" => true,
                  "repeats" => false,
                  "code" => false,
                  "reason" => "Pre-gated by high-confidence Decide screen"
                }
                |> then(fn map ->
                  if is_integer(weak_signal_bp),
                    do: Map.put(map, "weak_signal_bp", weak_signal_bp),
                    else: map
                end)

              {:quiet, assessment}

            :escalate_to_llm ->
              {:escalate_to_llm, weak_signal_bp}
          end

        {:error, _reason} ->
          {:escalate_to_llm, nil}
      end
    end
  end

  defp extract_weak_signal_bp(answer) when is_map(answer) do
    case get_in(answer, ["answers", "weak_signal", "probability_bp"]) do
      bp when is_integer(bp) and bp in 0..10_000 -> bp
      _ -> nil
    end
  end

  defp extract_weak_signal_bp(_answer), do: nil

  defp bypass_jev_pregate?(matter) do
    if matter["meeting_prep"] == true do
      true
    else
      {direct_human?, code_hint?, incomplete?} = matter_bypass_flags(matter)
      direct_human? or incomplete? or code_hint?
    end
  end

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

  defp active_worker_anchors(group_id) when is_binary(group_id) do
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

  defp active_worker_anchors(_group_id), do: MapSet.new()

  defp absorbed_by_worker?(matter, worker_anchors) do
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

  @doc false
  def pregate_request(matter, statements, notebook \\ nil) do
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
        "notebook" => pregate_notebook(notebook)
      }
      |> Map.reject(fn {_k, v} -> v in [nil, "", []] end)

    %{
      "state" => state,
      "questions" => %{
        "gate" => %{
          "type" => "choice",
          "instructions" =>
            "Classify whether this arrival is unambiguously passive noise unrelated to the user's portrait or notebook that can wait for the daily briefing, or whether it must escalate to the full attention model. Escalate for any login or verification code, direct human request, security/billing/account notice, deadline, personal obligation, anything touching a product, project, personal interest, or open item in portrait or notebook, or any uncertainty.",
          "criteria" => %{
            "quiet" =>
              "Passive noise or generic promotions unrelated to the user's duties, interests, portrait, or notebook that needs nothing before the daily briefing",
            "escalate" =>
              "May need action, reply, code, or account/billing attention; relates to a duty, interest, or open item in portrait or notebook; or is uncertain"
          }
        },
        "weak_signal" => %{
          "type" => "noul",
          "instructions" =>
            "Does this item contain a subtle emerging risk, creeping problem, customer hesitation, schedule slippage, breaking dependency/policy change, or meaningful non-routine cue tied to the user's duties or ongoing matters — even if it does not require an immediate interrupt on its own? Return FALSE for routine green deploys, zero-incident digests, dependency bump bots, generic marketing/retail promotions, casual social banter, and unaddressed noise unrelated to the user.",
          "criteria" => %{
            "true" =>
              "Subtle emerging risk, drift, customer friction, policy/deadline cue, or meaningful non-routine pattern relevant to the user's responsibilities or ongoing matters",
            "false" =>
              "Routine automated status/green digest, bot chatter, generic promotion/newsletter, casual banter, or passive noise with no emerging risk or action implication"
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
    CommaWeb.MemberPortrait.select_for_pregate(
      statements || [],
      matter,
      &matched_portrait_terms(matter, &1)
    )
  end

  defp pregate_notebook(notebook) when is_binary(notebook) and notebook != "" do
    notebook
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.filter(&String.starts_with?(&1, "- "))
    |> Enum.reject(&String.starts_with?(&1, ["- About you · ", "- 关于你 · "]))
    |> Enum.take(8)
    |> Enum.map(&(&1 |> String.replace_prefix("- ", "") |> Comma.ProactiveText.slice_utf8(140)))
  end

  defp pregate_notebook(_other), do: []

  defp slice_utf8(text, max_bytes), do: Comma.ProactiveText.slice_utf8(text, max_bytes)

  # Settles each screened matter by its decision and hands over at most
  # #{@handoffs_per_check} `interrupt` or `ask` matters, earliest due first.
  # The others the screening would hand over stay pending for the next check.
  # A failure the model could not finish counts on its matter alone; any
  # other error (billing) leaves every item pending.
  @doc false
  def route_screened(workspace, ctx, home, profile, conversation, screened, now) do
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

        {deduped_handoffs, duplicate_handoffs} =
          handoffs
          |> Enum.sort_by(fn {item, _message} ->
            {handoff_deadline_ms(item), arrived(item)}
          end)
          |> dedupe_cross_mailbox_handoffs()

        Enum.each(duplicate_handoffs, fn {dup_item, kept_key} ->
          settle([dup_item], "duplicate", dup_item["urgency"], dup_item["assessment"],
            of: kept_key
          )
        end)

        {now_batch, _later} = Enum.split(deduped_handoffs, @handoffs_per_check)

        meeting_busy =
          if now_batch == [],
            do: :free,
            else:
              SalixStore.ProactiveKernel.active_meeting_end_ms(calendar_events(profile.id), now)

        {outcomes, _latest_conv} =
          Enum.map_reduce(now_batch, conversation, fn {item, message}, conv ->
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
                meeting_busy
              )

            Logger.info(
              "proactive_check disposed decision=#{item["decision"]} role=#{item["role"]} " <>
                "outcome=#{inspect(elem(result, 1))}"
            )

            next_conv =
              case {result, ctx} do
                {{:ok, :routed}, %{group_id: group_id}} when is_binary(group_id) ->
                  case Conversations.get_group_conversation_record(group_id, home) do
                    {:ok, %{} = refreshed} -> refreshed
                    _ -> conv
                  end

                _ ->
                  conv
              end

            {result, next_conv}
          end)

        case Enum.find(outcomes, &(elem(&1, 0) != :ok)) do
          nil -> {:ok, summary(outcomes, screened)}
          error -> error
        end
    end
  end

  defp calendar_events(profile_id) do
    for %{collected: true, items: items} <- MemberSourceItems.current(profile_id),
        item <- items,
        event = ProactiveAttentionSource.calendar_event(item),
        do: event
  end

  defp handoff_deadline_ms(item), do: due_ms(item) || item["prep_start_ms"] || :infinity

  defp gate_prep_budget(_conversation, _owner, [], _now_ms), do: {[], false}

  defp gate_prep_budget(conversation, owner, prep_items, now_ms) do
    handoff = MailInteraction.prep_budget(conversation, owner, :handoff, now_ms)
    notify = MailInteraction.handoff_notification_budget(conversation, owner, :prep, now_ms)

    case {handoff, notify} do
      {{:open, _}, {:open, _}} ->
        {prep_items, false}

      _ ->
        opens =
          case {handoff, notify} do
            {{:closed, a}, {:closed, b}} -> max(a, b)
            {{:closed, a}, _} -> a
            {_, {:closed, b}} -> b
          end

        Enum.each(prep_items, fn item ->
          settle([item], "deferred", "normal", %{"role" => "reference", "prep" => true},
            reason: "prep_budget",
            next_at: opens,
            pool: "prep"
          )
        end)

        {[], true}
    end
  end

  @doc false
  def dedupe_cross_mailbox_handoffs(handoffs) when is_list(handoffs) do
    {kept_rev, dup_rev, _seen} =
      Enum.reduce(handoffs, {[], [], []}, fn {item, _message} = entry, {kept, dups, seen_mails} ->
        case cross_mailbox_signature(item) do
          nil ->
            {[entry | kept], dups, seen_mails}

          {source_id, subject, ts_ms} ->
            match =
              Enum.find(seen_mails, fn {kept_source, kept_subject, kept_ts, _kept_key} ->
                kept_source != source_id and kept_subject == subject and
                  abs(kept_ts - ts_ms) <= @cross_mailbox_dedup_ms
              end)

            case match do
              {_kept_source, _kept_subject, _kept_ts, kept_key} ->
                {kept, [{item, kept_key} | dups], seen_mails}

              nil ->
                {[entry | kept], dups, [{source_id, subject, ts_ms, item_key(item)} | seen_mails]}
            end
        end
      end)

    {Enum.reverse(kept_rev), Enum.reverse(dup_rev)}
  end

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
        {source_id, subject, ts_ms}
      end
    end
  end

  defp cross_mailbox_signature(_item), do: nil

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

        {veto, assessment} = Map.pop(assessment, "veto")
        {weak_signal_from_assessment, assessment} = Map.pop(assessment, "weak_signal_bp")
        if is_binary(veto), do: Logger.info("proactive_attention_veto reason=#{veto}")

        outcome =
          if decision == "resolved", do: "resolved", else: outcome(assessment["role"])

        settle([matter], outcome, @urgency[decision], Map.delete(assessment, "reason"),
          decision: decision,
          reason: assessment["reason"],
          due_at: due_wake_for(matter, assessment, now),
          weak_signal_bp: matter["weak_signal_bp"] || weak_signal_from_assessment
        )

        if decision == "resolved" and not synthetic?(matter) and
             veto != "superseded_by_newer_resolution" do
          reconcile_resolved_interaction(
            ctx,
            home,
            profile.user_id,
            conversation,
            matter,
            assessment
          )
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

  defp reconcile_resolved_interaction(
         %{group_id: group_id, agent_id: agent_id},
         home,
         owner,
         conversation,
         matter,
         assessment
       )
       when is_binary(group_id) and is_binary(agent_id) and is_binary(home) and is_binary(owner) and
              is_map(conversation) do
    fresh_conversation =
      case Conversations.get_group_conversation_record(group_id, home) do
        {:ok, %{} = conv} -> conv
        _ -> conversation
      end

    entries = MailInteraction.entries(fresh_conversation)
    failure? = ProactiveResolution.failure_signal?(matter)

    resolution_target =
      if failure?,
        do: nil,
        else: ProactiveResolution.extract_resolution_target(matter, assessment)

    candidate_keys =
      ([
         if(is_binary(matter["sourceId"]), do: item_key(matter)),
         get_in(assessment, ["continues", "key"])
       ] ++ ProactiveResolution.older_active_keys(entries, owner, resolution_target))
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
          ),
        "target" => resolution_target
      }
      |> Enum.reject(fn {_k, v} -> v in [nil, ""] end)
      |> Map.new()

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
                closure_text = closure_summary(matter, assessment, entry)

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

  defp reconcile_resolved_interaction(_ctx, _home, _owner, _conversation, _matter, _assessment),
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
    case Conversations.list_group_conversation_messages(group_id, home, tail: 30, limit: 30) do
      {:ok, messages} when is_list(messages) ->
        case Enum.find(messages, &(&1["id"] == message_id or &1["message_id"] == message_id)) do
          %{"content" => blocks} when is_list(blocks) ->
            blocks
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

      _ ->
        nil
    end
  end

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

    attention
    |> Map.take(~w(rechecks))
    |> Map.merge(%{
      "outcome" => "retry",
      "attempts" => attention["attempts"] || 0,
      "failures" => next_failures,
      "isolated" => isolated?,
      "at" => now
    })
  end

  # A failed screening of these items. A single item that hits an item-level
  # permanent provider error or fails repeatedly (`failures >= 2`) is marked
  # `isolated`: the model cannot answer it, and it keeps being retried at its
  # backoff, visible in the owner's notebook.
  defp failed(items, reason) do
    now = SystemsClock.system_time(:millisecond)

    records =
      items
      |> ProactiveMatters.items()
      |> Enum.reject(&synthetic?/1)

    single_item? = length(records) == 1

    Enum.each(records, fn item ->
      MemberSourceItems.settle(
        [item["record"]],
        next_failure_attention(item["record"].attention, reason, single_item?, now)
      )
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
         meeting_busy
       ) do
    owner = profile.user_id
    now = DateTime.from_unix!(now_ms, :millisecond)
    key = item_key(item)

    pool =
      cond do
        code?(item) -> "code"
        prep?(item) -> "prep"
        signal?(item) -> "signal"
        reserve_eligible?(item, now) -> "reserve"
        true -> "ordinary"
      end

    reserve = pool == "reserve"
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

    cond do
      not routable?(item) ->
        # Someone else has the next move, or it only informs the owner. A
        # matter with a due time is looked at again as it comes near.
        settle([item], outcome(item["role"]), item["urgency"], item["assessment"],
          due_at: due_wake_for(item, item["assessment"], now_ms)
        )

        {:ok, :quiet}

      repeat = repeated(conversation, owner, key, item, now_ms) ->
        settle([item], "duplicate", item["urgency"], item["assessment"], of: repeat)
        {:ok, :quiet}

      pool == "code" and code_freshness(item, now_ms) == :expired ->
        settle([item], "quiet", item["urgency"], item["assessment"],
          pool: pool,
          decision: item["decision"],
          reason: "Verification code expired (> 10 minutes old)"
        )

        {:ok, :quiet}

      true ->
        handoff =
          case pool do
            "code" -> MailInteraction.code_budget(conversation, owner, :handoff, now_ms)
            "prep" -> MailInteraction.prep_budget(conversation, owner, :handoff, now_ms)
            "signal" -> MailInteraction.signal_budget(conversation, owner, :handoff, now_ms)
            _ -> MailInteraction.automatic_budget(conversation, owner, now_ms, reserve)
          end

        notify =
          MailInteraction.handoff_notification_budget(conversation, owner, pool, now_ms, key)

        case {handoff, notify, busy_until_ms} do
          {{:open, _}, {:open, _}, nil} ->
            route_judged(
              workspace,
              ctx,
              home,
              profile,
              conversation,
              item,
              message,
              now_ms,
              busy_until_ms
            )

          {{:open, _}, {:open, _}, busy_ms} when is_integer(busy_ms) ->
            defer_handoff(item, pool, "in_meeting", now_ms, busy_ms, now_ms)

          _ ->
            # The Router could not notify about it now, so a handoff would only
            # spend its cost. The matter waits with the reason and the time the
            # closed pool opens, or sooner when its due time comes into the
            # action window.
            {budget_reason, opens} =
              case {handoff, notify} do
                {{:closed, at}, {:closed, other}} -> {"budgets", max(at, other)}
                {{:closed, at}, _} -> {"handoff_budget", at}
                {_, {:closed, at}} -> {"notification_budget", at}
              end

            reason =
              if is_integer(busy_until_ms) and busy_until_ms > opens,
                do: "in_meeting",
                else: budget_reason

            defer_handoff(item, pool, reason, opens, busy_until_ms, now_ms)
        end
    end
  end

  defp defer_handoff(item, pool, reason, opens_at, busy_until_ms, now_ms) do
    %{next_at: next_at} =
      SalixStore.ProactiveKernel.schedule_deferral(
        %{
          opens_at: opens_at,
          busy_until_ms: busy_until_ms,
          role: item["role"],
          due_ms: due_ms(item),
          reserve_window_at: MailInteraction.reserve_window_at(item["assessment"] || %{}, now_ms)
        },
        now_ms
      )

    Logger.info(
      "proactive_check deferred urgency=#{item["urgency"]} pool=#{pool} " <>
        "reason=#{reason} next_at=#{next_at}"
    )

    settle([item], "deferred", item["urgency"], item["assessment"],
      reason: reason,
      next_at: next_at,
      # The matter's own time is a separate wake, kept also after the
      # budget rechecks run out.
      due_at: due_wake_for(item, item["assessment"], now_ms),
      rechecks: rechecks(item),
      pool: pool
    )

    {:ok, :deferred}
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
         busy_until_ms
       ) do
    # The judgment read the item before a model call. It is routed only if it
    # still waits unchanged: revocation, a source turned off or a newer
    # collection may have withdrawn it meanwhile.
    # Provider reads happen before the item rows are locked.
    # The links the screening read travel as `linked`. A matter whose links
    # were not read before the screening is read now; that read is evidence
    # the screening did not have (`linked_after_screening`), and the Router
    # may withhold the matter for it.
    direct_code? = direct_code_eligible?(item, message, now_ms)

    evidence =
      cond do
        direct_code? ->
          %{}

        Map.has_key?(item, "linked") ->
          %{"linked" => item["linked"]}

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

    evidence =
      if direct_code? do
        evidence
      else
        Map.put(evidence, "delivery", %{
          "app_active" => Comma.Accounts.present?(profile.user_id),
          "personal_targets" =>
            CommaWeb.ProactiveDelivery.personal_targets(workspace, profile.user_id),
          "notebook" => CommaWeb.ProactiveNotebook.locate(workspace, profile.user_id)
        })
      end

    _ = CommaWeb.ProactiveUnreadFallback.ensure_read_baseline(workspace)

    routed =
      case item do
        %{"meeting_prep" => true, "record" => %MemberSourceItem{} = record} ->
          MemberSourceItems.while_current(record, fn ->
            route(ctx, home, profile.user_id, conversation, item, message, evidence)
          end)

        %{"meeting_prep" => true} ->
          route(ctx, home, profile.user_id, conversation, item, message, evidence)

        _ ->
          MemberSourceItems.while_pending(item["record"], fn ->
            route(ctx, home, profile.user_id, conversation, item, message, evidence,
              direct_code?: direct_code?
            )
          end)
      end

    case routed do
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

      {:error, reason}
      when reason in [:proactive_budget_exhausted, :proactive_notification_budget_exhausted] ->
        # Another check spent the last handoff or holds an in-flight notification
        # slot meanwhile: settle as deferred so the item waits for the budget to
        # reopen instead of burning a doomed handoff.
        pool = item["pool"] || "ordinary"

        {budget_kind, defer_reason} =
          if reason == :proactive_budget_exhausted,
            do: {:handoff, "handoff_budget"},
            else: {:notification, "notification_budget"}

        opens_at =
          budget_reopen_after_race(
            ctx,
            home,
            profile.user_id,
            pool,
            budget_kind,
            item_key(item),
            now_ms
          )

        defer_handoff(item, pool, defer_reason, opens_at, busy_until_ms, now_ms)

      {:error, :proactive_disabled} ->
        settle([item], "off")
        {:ok, :off}

      {:error, reason} when reason in [:mail_source_handled, :mail_source_changed] ->
        settle([item], "quiet")
        {:ok, :quiet}

      {:error, _} = error ->
        error
    end
  end

  defp budget_reopen_after_race(ctx, home, owner, pool, budget_kind, key, now_ms) do
    fallback = now_ms + 30 * 60 * 1000

    with {:ok, fresh_conv} <- Conversations.get_group_conversation_record(ctx.group_id, home) do
      status =
        case {budget_kind, pool} do
          {:notification, _} ->
            MailInteraction.handoff_notification_budget(fresh_conv, owner, pool, now_ms, key)

          {:handoff, "code"} ->
            MailInteraction.code_budget(fresh_conv, owner, :handoff, now_ms)

          {:handoff, "prep"} ->
            MailInteraction.prep_budget(fresh_conv, owner, :handoff, now_ms)

          {:handoff, "signal"} ->
            MailInteraction.signal_budget(fresh_conv, owner, :handoff, now_ms)

          {:handoff, "reserve"} ->
            MailInteraction.automatic_budget(fresh_conv, owner, now_ms, true)

          {:handoff, _} ->
            MailInteraction.automatic_budget(fresh_conv, owner, now_ms, false)
        end

      case status do
        {:closed, at} when is_integer(at) and at > now_ms -> at
        _ -> fallback
      end
    else
      _ -> fallback
    end
  end

  # How often the item has waited for its `next_at` already, this time included.
  defp rechecks(%{"record" => %MemberSourceItem{attention: %{"rechecks" => count}}})
       when is_integer(count) and count >= 0,
       do: count + 1

  defp rechecks(_item), do: 1

  @doc """
  Whether a judged item may reach the Router:
  - Obligation items (`interrupt` / `ask`): the owner must act, or may be the
    person someone waits on (`ask`), with a link beyond `subscribed`/`none`.
  - High-signal insight items (`signal`): grounded directly to the owner
    (`link` not in `subscribed`/`none` or a server-verified literal portrait
    term hit in `matchedPortraitTerms`) and never from unverified junk mail.
  """
  def routable?(%{"decision" => "signal"} = item) do
    link = get_in(item, ["assessment", "link"])
    linked = is_binary(link) and link not in ~w(subscribed none)
    term_grounded = match?([_ | _], item["matchedPortraitTerms"])
    (linked or term_grounded) and item["relationship"] != "in_your_junk_folder"
  end

  def routable?(item) do
    # What ties the item to the owner: watching or being copied is not
    # responsibility. An answer without a link keeps the earlier behavior.
    linked = get_in(item, ["assessment", "link"]) not in ~w(subscribed none)

    linked and
      (item["role"] == "act" or
         (item["urgency"] == "ask" and item["role"] not in ~w(waiting reference)))
  end

  # A login or verification code spends its own pool
  # (`SalixIM.MailInteraction.code_budget/4`), not the ordinary pools or the
  # reserve. A `signal` maps to `:ordinary` here so active meetings still defer it.
  defp pool_atom("code"), do: :code
  defp pool_atom("reserve"), do: :reserve
  defp pool_atom(_ordinary), do: :ordinary

  defp code?(item), do: get_in(item, ["assessment", "code"]) == true
  defp prep?(item), do: get_in(item, ["assessment", "prep"]) == true
  defp signal?(item), do: get_in(item, ["assessment", "signal"]) == true

  defp direct_code_eligible?(item, message, now_ms) do
    item["pool"] == "code" and
      code?(item) and
      item["decision"] == "interrupt" and
      item["relationship"] != "in_your_junk_folder" and
      not synthetic?(item) and
      code_freshness(item, now_ms) == :fresh and
      is_binary(message) and String.trim(message) != ""
  end

  defp code_freshness(item, now_ms) when is_integer(now_ms) do
    case ProactiveAttentionSource.age_from(item) do
      %DateTime{} = at ->
        age_ms = now_ms - DateTime.to_unix(at, :millisecond)

        cond do
          age_ms > @code_max_age_ms -> :expired
          age_ms < -@code_future_skew_ms -> :unknown
          true -> :fresh
        end

      _ ->
        :unknown
    end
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
    not ProactiveAttentionSource.promotion_rescue?(item) and
      not ProactiveAttentionSource.started_calendar_event?(item, now) and
      MailInteraction.reserve_eligible?(
        Map.put(item["assessment"] || %{}, "role", item["role"]),
        DateTime.to_unix(now, :millisecond)
      )
  end

  @doc false
  def due_wake_for(matter, assessment, now_ms) do
    if ProactiveAttentionSource.confirmed_calendar_matter?(matter) and
         ((assessment || %{})["role"] == "calendar" or
            ProactiveAttentionSource.started_calendar_event?(matter, now_ms)) do
      nil
    else
      due_wake(assessment, now_ms)
    end
  end

  # When a matter with a due time is judged again: as it enters the reserve
  # window, then at the due time itself, whichever is still ahead. Each
  # judgment sets the next one, so a due time wakes a matter at most twice.
  # Any role: a meeting next week or a review someone else is doing may need
  # the owner as it comes near.
  defp due_wake(assessment, now_ms) do
    with nil <- MailInteraction.reserve_window_at(assessment, now_ms),
         {:ok, due, _offset} <- DateTime.from_iso8601((assessment || %{})["due"] || ""),
         at when at > now_ms <- DateTime.to_unix(due, :millisecond) do
      at
    else
      at when is_integer(at) -> at
      _ -> nil
    end
  end

  # The Home matter this one only repeats. The judgment must say so
  # (`repeats`: a copy, a resend, another alert of the same failure, with no
  # new cost, deadline, person waiting or change of state); the server can
  # tell a copy from a new event in the same thread or chain only through
  # that answer. Then a matter of the same key that changed within a day (a
  # week once handled), or the earlier matter it continues in another thread
  # once the Router stayed quiet about it or it was handled, absorbs it,
  # unless the new judgment rates it higher, gives an earlier due time or
  # makes it reserve-eligible. A later step that is not a copy reaches the
  # Router with the earlier matter, its decision and reason (`continues`),
  # and the Router weighs what the owner already said.
  defp repeated(conversation, owner, key, item, now) do
    entries = MailInteraction.entries(conversation)
    earlier = get_in(item, ["assessment", "continues", "key"])

    [{key, :same}, {earlier, :continues}]
    |> Enum.filter(fn {matter_key, _} -> is_binary(matter_key) end)
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.find_value(fn {matter_key, relation} ->
      value = entries[matter_key]

      with true <- get_in(item, ["assessment", "repeats"]) == true,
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
      text =
        parts
        |> Enum.join("\n")
        |> String.replace(~r/\s+/u, " ")

      truncated? =
        message["truncated"] == true or
          Enum.any?(List.wrap(mail["attachments"]), &(&1["truncated"] == true))

      read = %{"scope" => "full_message", "text" => text, "truncated" => truncated?}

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

    if pool_items != [] do
      attention =
        %{"outcome" => outcome, "at" => now_ms}
        |> then(&if(urgency, do: Map.put(&1, "urgency", urgency), else: &1))
        |> then(&if(role = (assessment || %{})["role"], do: Map.put(&1, "role", role), else: &1))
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

      for {matters, attention} <- [
            {judged, Map.put(attention, "assessment", Map.drop(assessment || %{}, ~w(id role)))},
            {others, attention}
          ],
          do:
            MemberSourceItems.settle(
              Enum.map(ProactiveMatters.items(matters), & &1["record"]),
              attention
            )
    end

    :ok
  end

  defp prep_window_cutoff(%{"prep_start_ms" => start_ms}) when is_integer(start_ms),
    do: start_ms - @prep_min_lead_ms

  defp prep_window_cutoff(_item), do: nil

  defp retry(items) do
    now = SystemsClock.system_time(:millisecond)

    items
    |> ProactiveMatters.items()
    |> Enum.reject(&synthetic?/1)
    |> Enum.each(fn item ->
      MemberSourceItems.settle(
        [item["record"]],
        next_retry_attention(item["record"].attention, now)
      )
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
    |> Map.take(~w(failures isolated rechecks))
    |> Map.merge(base)
  end

  @doc "The consumer's view of one pooled item, with a candidate ID for the model."
  def view(%MemberSourceItem{} = record) do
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
      "facts" => record.facts,
      "toolkit" => record.toolkit,
      "threadId" => record.provider_ids["threadId"],
      "messageId" => record.provider_ids["messageId"],
      "arrivedAt" => record.first_seen_at
    }
  end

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

  defp already_routed?(routed, watched, item) do
    ref = reference(item)
    key = MailInteraction.key(item["sourceId"], ref["source_ref"])

    # The owner's active watch follows this matter and wakes the Router itself.
    observation = ref["observation_id"]

    MapSet.member?(watched, key) or
      match?(%{"message_id" => ^observation}, routed[key])
  end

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
        member_identity \\ nil
      ),
      do:
        %{
          "candidates" => Enum.map(items, &model_view(&1, now, member_identity)),
          "conversation" => history(home_messages, now, items),
          "memberIdentity" => member_identity,
          "member" => CommaWeb.MemberPortrait.view(statements),
          "matters" => Enum.map(matters, &model_matter/1),
          "notebook" => notebook_for_items(notebook, items)
        }
        |> Map.reject(fn {key, value} ->
          key in ~w(memberIdentity member matters notebook) and value in [[], %{}, nil, ""]
        end)

  defp notebook_for_items(notebook, items) when is_binary(notebook) and is_list(items) do
    if meeting_prep_only?(items),
      do: ProactiveNotebook.strip_open_threads(notebook),
      else: notebook
  end

  defp notebook_for_items(notebook, _items), do: notebook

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
      allow_web_read = CommaWeb.ProactiveEvidence.unfurl_allowed_item?(matter)

      case CommaWeb.ProactiveResearch.normalize_queries(answer["queries"],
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

    signal_only? = signal_only?(matter)

    assessment =
      answer
      |> assessment(matters, matter, now)
      |> Map.put("role", role)
      |> then(&if(signal_only? or decision == "signal", do: Map.put(&1, "code", false), else: &1))
      |> then(&if(decision == "signal", do: Map.put(&1, "signal", true), else: &1))
      |> then(
        &if(synthetic?(matter) and decision == "signal", do: Map.put(&1, "prep", true), else: &1)
      )
      |> then(
        &if(answer["link"] in RecommendationRenderer.attention_links(),
          do: Map.put(&1, "link", answer["link"]),
          else: &1
        )
      )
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
        {:ok, {:settle, "briefing", assessment}}

      # A confirmed calendar pool item whose meeting start time has already
      # passed is never an interrupt/ask/signal: pre-meeting prep owns the before-start
      # window, and mid-meeting human follow-ups arrive through Slack or mail.
      decision in ~w(interrupt ask signal) and
          ProactiveAttentionSource.started_calendar_event?(matter, now) ->
        vetoed =
          assessment
          |> Map.put("role", "calendar")
          |> Map.put("reason", @started_calendar_veto_reason)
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
          |> Map.put("veto", "routine_calendar_reminder_mail")

        {:ok, {:settle, "briefing", vetoed}}

      # Watched-channel Slack bystander guard: enforces Slack protocol audience
      # invariants (`other_users`, `other_thread`, `unaddressed_group`) in one place.
      (veto = slack_bystander_veto(matter, decision, answer, assessment, opts)) != nil ->
        {:ok, {:settle, "briefing", veto}}

      # Monotonic business-target guard: a late failure for an older build/release
      # never reopens a Home matter already closed by a newer version on the same track.
      (veto = superseded_resolution_veto(matter, decision, assessment, matters)) != nil ->
        {:ok, {:settle, "resolved", veto}}

      decision in ~w(interrupt ask signal) and routable?(item) ->
        cleaned =
          message
          |> sanitize_message_links(matter, matters, opts)
          |> Comma.ProviderDisplay.replace_raw_ids(matter)

        if cleaned == "" or byte_size(cleaned) > 2_400,
          do: {:error, :invalid_attention_decision},
          else: {:ok, {:handoff, item, cleaned}}

      decision in ~w(interrupt ask signal) ->
        {:ok, {:settle, "briefing", assessment}}

      true ->
        {:ok, {:settle, decision, assessment}}
    end
  end

  def decide(_answer, _matter, _now, _matters, _opts), do: {:error, :invalid_attention_decision}

  defp slack_bystander_veto(matter, decision, answer, assessment, opts)
       when decision in ~w(interrupt ask) do
    audience =
      ProactiveAttentionSource.slack_audience(matter, Keyword.get(opts, :member_identity))

    link = answer["link"]

    urgent_portrait_duty? =
      link == "portrait" and match?([_ | _], matter["matchedPortraitTerms"]) and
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
            (link != "conversation" and assessment["reversible"] != false and
               is_nil(assessment["due"]))

        _ ->
          false
      end

    if veto? do
      assessment
      |> Map.put("role", "reference")
      |> Map.put("link", "watch")
      |> Map.put("reason", Map.fetch!(@slack_veto_reasons, audience))
      |> Map.put("veto", Atom.to_string(audience))
    end
  end

  defp slack_bystander_veto(matter, "signal", %{"link" => "named"}, assessment, opts) do
    audience =
      ProactiveAttentionSource.slack_audience(matter, Keyword.get(opts, :member_identity))

    if audience in [:other_users, :other_thread, :unaddressed_group] do
      assessment
      |> Map.put("role", "reference")
      |> Map.put("link", "watch")
      |> Map.put("reason", Map.fetch!(@slack_veto_reasons, audience))
      |> Map.put("veto", Atom.to_string(audience))
    end
  end

  defp slack_bystander_veto(_matter, _decision, _answer, _assessment, _opts), do: nil

  defp superseded_resolution_veto(matter, decision, assessment, matters)
       when decision in ~w(interrupt ask signal) and is_list(matters) and matters != [] do
    continues_key = get_in(assessment, ["continues", "key"])

    case ProactiveResolution.superseded_by_closed_matter?(matter, matters, continues_key) do
      {:superseded, closed} ->
        label =
          get_in(closed, ["resolution", "target", "label"]) ||
            get_in(closed, ["resolution", "title"]) ||
            closed["subject"] || "newer release"

        assessment
        |> Map.put("veto", "superseded_by_newer_resolution")
        |> Map.put("reason", "Superseded by already-resolved #{label}.")
        |> Map.put(
          "continues",
          Map.take(closed, ~w(key subject urgency decision reason changedAt))
        )

      false ->
        nil
    end
  end

  defp superseded_resolution_veto(_matter, _decision, _assessment, _matters), do: nil

  defp model_matter(matter) when is_map(matter) do
    matter
    |> Map.delete("key")
    |> then(fn map ->
      case map["resolution"] do
        %{} = res ->
          compact =
            %{
              "title" => res["title"],
              "summary" => res["summary"],
              "target" => get_in(res, ["target", "label"])
            }
            |> Enum.reject(fn {_k, v} -> v in [nil, ""] end)
            |> Map.new()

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
               else: ""

          bare_url != "" ->
            clean = Comma.ProactiveText.strip_trailing_url_punct(bare_url)
            punct = String.replace_prefix(bare_url, clean, "")

            if String.starts_with?(clean, "https://") and MapSet.member?(allowed, clean),
              do: full,
              else: punct

          true ->
            full
        end
      end
    )
    |> String.replace(~r/[ \t]{2,}/, " ")
    |> String.replace(~r/ ([.,;:!?）】，。；、])/u, "\\1")
    |> String.trim()
  end

  defp verified_urls(matter, matters, opts) do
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
      if is_map(matter) and matter["relationship"] != "in_your_junk_folder" do
        [matter["excerpt"], get_in(matter, ["context", "text"])]
        |> Enum.filter(&is_binary/1)
        |> Enum.flat_map(&Comma.ProactiveText.scan_https_urls/1)
      else
        []
      end

    MapSet.new(structured ++ notebook_urls ++ inline)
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
  defp assessment(answer, matters, matter, now) do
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
      case parse_due(answer["due"]) do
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

  defp parse_due(due) when is_binary(due) do
    trimmed = String.trim(due)

    case DateTime.from_iso8601(trimmed) do
      {:ok, at, _offset} ->
        DateTime.to_iso8601(at)

      {:error, _} ->
        case Date.from_iso8601(trimmed) do
          {:ok, date} ->
            date
            |> DateTime.new!(~T[23:59:59], "Etc/UTC")
            |> DateTime.to_iso8601()

          {:error, _} ->
            nil
        end
    end
  end

  defp parse_due(_), do: nil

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
      "matchedPortraitTerms" => item["matchedPortraitTerms"]
    }
    |> Enum.reject(fn {_key, value} -> value in [nil, "", %{}, []] end)
    |> Map.new()
  end

  defp member_identity(%RecommendationProfile{} = profile) do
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

  defp member_identity(_profile), do: nil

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

  defp route(ctx, home, owner, conversation, item, message, evidence, opts \\ []) do
    ref = reference(item)
    key = MailInteraction.key(item["sourceId"], ref["source_ref"])
    current = MailInteraction.entries(conversation)[key]
    text = CommaWeb.Proactive.message(message, item["title"], item["url"])
    read_recipe = ref["live_read"] || ref["read"]

    command =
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
        "continues" => continues(item, key),
        # How the item reached the owner, such as through the junk folder.
        "relationship" => item["relationship"],
        "key" => key,
        "request_id" =>
          "check:" <>
            Base.encode16(:crypto.hash(:sha256, key <> ref["observation_id"]), case: :lower),
        "generation" => if(is_map(current), do: current["generation"]),
        "account_id" => item["sourceId"],
        "thread_id" => ref["source_ref"],
        "message_id" => ref["observation_id"],
        "subject" => item["title"],
        "source_url" => item["url"],
        "read" => read_recipe,
        "text" => text,
        # What the matter's links said when it was screened, or, for a matter
        # whose links the screening did not read, when it was handed over.
        "linked" => evidence["linked"],
        "linked_after_screening" => evidence["linked_after_screening"],
        "research" => evidence["research"],
        "execution" => evidence["execution"],
        "delivery" => evidence["delivery"]
      }
      |> then(fn map ->
        case Comma.ProviderDisplay.channel_label(
               item["toolkit"],
               get_in(item, ["facts", "channelName"])
             ) do
          channel when is_binary(channel) -> Map.put(map, "channel", channel)
          _ -> map
        end
      end)
      |> then(fn map ->
        if Keyword.get(opts, :direct_code?, false) do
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

          Map.put(map, "direct_home", %{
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
        else
          map
        end
      end)

    with {:ok, command} <- HomeMail.retire_completed_task(command, ctx, home) do
      ConversationServer.mail_interaction(ctx.group_id, home, owner, ctx.agent_id, command)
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
