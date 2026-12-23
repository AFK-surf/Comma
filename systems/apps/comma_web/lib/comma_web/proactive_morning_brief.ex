defmodule CommaWeb.ProactiveMorningBrief do
  @moduledoc """
  Daily unified personal morning brief pushed directly to Home (pure backend V1).

  Reuses each owner's existing daily `RecommendationSchedule` run
  (`run.trigger == "schedule"`, default 08:00 local) with zero new cron jobs,
  zero new database tables, and zero new switches. When a scheduled Routine run
  publishes, `RecommendationRuntime` fail-open enqueues this Oban worker pinned
  to that local calendar date so transient delivery or `router_context` errors
  retry cleanly without re-running Routine. Aggregates four existing local
  sources (zero extra provider API calls):

    1. Unacted Home matters (last 24h). Deferred matters are not listed, here or as
       open threads: they reach the owner through normal delivery when the hold ends
    2. Today's remaining non-solo meetings (`MemberSourceItems.current_calendar_items/5`,
       bounded strictly to the owner's local calendar date)
    3. Actionable `Comma.OpenThreads` (overdue / due soon / recent promises,
       blockers, assignments, or unanswered asks, excluding verification codes)
    4. Past-24h `scope_brief_only` downgraded items (from 2nd-dismiss scope rules)

  When all four sections are empty, stays strictly silent. Otherwise delivers
  ONE idempotent `<= 900`-character Home-only brief (no Telegram/iMessage
  unread fallback) per local calendar date, persisting full structured items in
  `no_wake` `router_context` so replying in Home continues seamlessly.
  """

  use Oban.Worker,
    queue: :comma_external,
    max_attempts: 3,
    unique: [
      period: 86_400,
      fields: [:worker, :args],
      keys: [:profile_id, :local_date],
      states: [
        :available,
        :scheduled,
        :executing,
        :retryable,
        :suspended,
        :completed,
        :cancelled,
        :discarded
      ]
    ]

  require Logger

  import Ecto.Query, only: [from: 2]

  alias Comma.{Accounts, MemberSourceItems, OpenThreads, ProviderDisplay, Repo}
  alias Comma.Data.{MemberSourceItem, OpenThread, RecommendationProfile}

  alias CommaWeb.{
    HomeMail,
    MemberPortrait,
    Proactive,
    ProactiveCheck,
    ProactiveNotebook,
    ProactiveOtpFastPath,
    ProactiveTrust,
    RecommendationRenderer,
    RecommendationRuntime
  }

  alias SalixAgent.ModelChoice
  alias SalixStore.ProactiveKernel

  alias SalixIM.{
    ConversationPGStore,
    ConversationServer,
    Conversations,
    MailInteraction,
    RouterConversationInput
  }

  @max_pending_decisions 3
  @max_meetings 5
  @max_open_threads 3
  @max_review_open_threads 12
  @max_brief_only 4
  @max_recent_activity 20
  @max_text_chars 900
  @max_url_bytes 512
  @lookback_ms 24 * 3_600_000
  @recent_activity_lookback_ms 72 * 3_600_000
  @recent_handled_lookback_ms 48 * 3_600_000
  @non_decision_pools ~w(code agent_code signal prep)
  @thread_recent_days 14
  @asked_min_age_s 12 * 3_600
  @llm_timeout_ms 15_000
  @llm_max_tokens 900

  @raw_slack_id_re ~r/(?<![A-Za-z0-9_])(?:<[#@][CGDWU][A-Z0-9]{7,}(?:\|[^>]+)?>|[#@][CGDWU][A-Z0-9]{7,}|[CDGWU](?=[A-Z0-9]*\d)[A-Z0-9]{7,})(?![A-Za-z0-9_])/
  @reflection_bucket_token_re ~r/^scope:[0-9a-f]{16}$/
  @reflection_lookback_days 30
  @comma_marker_re ~r/\{comma:[^}]*(?:\}|$)/iu
  @markdown_link_re ~r/\[([^\]]*)\]\(([^)]+)\)/u
  @url_re ~r/https?:\/\/[^\s<>()\[\]"'）】，。；、]+/iu
  @otp_cue_re ~r/(?:\b(?:verification\s+code|verify\s+code|login\s+code|sign[- ]?in\s+code|security\s+code|authentication\s+code|one[- ]?time\s+(?:code|passcode|password)|passcode|2fa|mfa|otp)\b|验证码|校验码|动态码|登录码|安全码|一次性密码)/iu
  @otp_subject_re ~r/(?:\b(?:verification\s+code|verify\s+code|login\s+code|sign[- ]?in\s+code|security\s+code|authentication\s+code|one[- ]?time\s+(?:code|passcode|password)|passcode|(?:your|login|sign[- ]?in|verification|security|one[- ]?time)\s+otp)\b|验证码|校验码|动态码|登录码|安全码|一次性密码)/iu
  @otp_token_re ~r/(?<![0-9A-Za-z])(?:\d{4,8}|\d{3}[-\s]\d{3}|\d{2}[-\s]\d{2}[-\s]\d{2})(?![0-9A-Za-z])/
  @mail_url_host_re ~r/^(?:mail\.google\.com|outlook\.(?:live|office|office365)\.com|outlook\.cloud\.microsoft)$/i

  @doc """
  Fail-open enqueue entrypoint invoked from `RecommendationRuntime.generate/1`
  after a scheduled Routine run publishes. Never raises or fails Routine
  publication.
  """
  def maybe_enqueue(%RecommendationProfile{} = profile, run, locale, opts \\ []) do
    if Map.get(run, :trigger) == "schedule" do
      now = Keyword.get_lazy(opts, :now, &SystemsClock.utc_now/0)
      timezone = normalize_timezone(profile.timezone)
      local_date_iso = now |> shift_to_zone(timezone) |> DateTime.to_date() |> Date.to_iso8601()

      args = %{
        "profile_id" => profile.id,
        "local_date" => local_date_iso,
        "run_id" => Map.get(run, :id),
        "locale" => locale
      }

      case args |> new() |> then(&Oban.insert(Comma.Oban, &1)) do
        {:ok, job} ->
          {:ok, job}

        {:error, reason} ->
          Logger.warning(
            "proactive_morning_brief enqueue failed run_id=#{Map.get(run, :id)} reason=#{inspect(reason, limit: 3)}"
          )

          {:error, reason}
      end
    else
      {:ok, :not_scheduled}
    end
  rescue
    e ->
      Logger.warning(
        "proactive_morning_brief enqueue rescued run_id=#{Map.get(run, :id)} error=#{Exception.message(e)}"
      )

      {:error, :rescued}
  end

  @impl Oban.Worker
  def timeout(_job), do: 45_000

  @impl Oban.Worker
  def backoff(_job), do: 60

  @impl Oban.Worker
  def perform(%Oban.Job{} = job), do: perform_job(job, [])

  @doc false
  def perform_job(
        %Oban.Job{args: %{"profile_id" => profile_id, "local_date" => local_date_iso} = args} =
          job,
        opts \\ []
      )
      when is_binary(profile_id) and is_binary(local_date_iso) do
    Logger.metadata(profile_id: profile_id, local_date: local_date_iso)

    with %RecommendationProfile{} = profile <- Repo.get(RecommendationProfile, profile_id),
         {:ok, %{"status" => "active"} = user} <- Accounts.get_user(profile.user_id),
         {:ok, workspace} <- Comma.Workspaces.authorize(user, %{}, profile.workspace_id) do
      run = %{id: args["run_id"], trigger: "schedule"}
      locale = args["locale"] || Accounts.locale(profile.user_id)

      case deliver(
             workspace,
             profile,
             run,
             locale,
             opts
             |> Keyword.put(:local_date, local_date_iso)
             |> Keyword.put(:include_defer_ctx, true)
           ) do
        {:ok, {:deferred, until_ms, defer_ctx}} when is_integer(until_ms) ->
          now_ms =
            opts
            |> Keyword.get_lazy(:now, &SystemsClock.utc_now/0)
            |> DateTime.to_unix(:millisecond)

          Logger.info(
            "proactive_morning_brief run_id=#{args["run_id"]} outcome={:deferred, #{until_ms}}"
          )

          ProactiveCheck.QuietHours.snooze_job(job, until_ms, now_ms, fn ->
            case Conversations.get_group_conversation_record(
                   defer_ctx.group_id,
                   defer_ctx.home_id
                 ) do
              {:ok, fresh_conv} ->
                case MailInteraction.quiet_window(fresh_conv, defer_ctx.owner_id, now_ms) do
                  %{} = latest_qw ->
                    case quiet_window_brief_outcome(
                           latest_qw,
                           defer_ctx.local_date_iso,
                           defer_ctx.timezone
                         ) do
                      {:ok, {:deferred, latest_until_ms}} -> latest_until_ms
                      {:ok, :skipped} -> :skip
                    end

                  nil ->
                    nil
                end

              {:error, reason} ->
                {:error, reason}
            end
          end)

        {:ok, outcome} ->
          Logger.info(
            "proactive_morning_brief run_id=#{args["run_id"]} outcome=#{inspect(outcome)}"
          )

          :ok

        {:error, reason} ->
          Logger.warning(
            "proactive_morning_brief failed run_id=#{args["run_id"]} reason=#{inspect(reason, limit: 3)}"
          )

          {:error, reason}
      end
    else
      other ->
        case classify_precondition_error(other) do
          {:ok, :skipped} -> :ok
          {:error, reason} -> {:error, reason}
        end
    end
  end

  @doc """
  Fail-open synchronous entrypoint for direct scheduled delivery.
  """
  def maybe_deliver(
        workspace,
        %RecommendationProfile{} = profile,
        run,
        _snapshot,
        locale,
        opts \\ []
      ) do
    if Map.get(run, :trigger) == "schedule" do
      case deliver(workspace, profile, run, locale, opts) do
        {:ok, outcome} ->
          Logger.info(
            "proactive_morning_brief run_id=#{Map.get(run, :id)} outcome=#{inspect(outcome)}"
          )

          {:ok, outcome}

        {:error, reason} ->
          Logger.warning(
            "proactive_morning_brief failed run_id=#{Map.get(run, :id)} reason=#{inspect(reason, limit: 3)}"
          )

          {:error, reason}
      end
    else
      {:ok, :not_scheduled}
    end
  rescue
    e ->
      Logger.warning(
        "proactive_morning_brief rescued run_id=#{Map.get(run, :id)} error=#{Exception.message(e)}"
      )

      {:error, :rescued}
  end

  @doc """
  Aggregates local morning-brief sections and delivers at most one Home-only
  brief per local calendar date.
  Options:
    * `:now` — override UTC `DateTime`
    * `:local_date` — pinned `"YYYY-MM-DD"` date string from the enqueued Oban job
    * `:llm_fn` — optional test override `(messages, opts) -> {:ok, map()} | {:error, term()}`
    * `:ctx_fn` — optional test override `(group_id, req_id, payload, meta) -> {:ok, map()} | {:error, term()}`
    * `:use_llm` — whether to run optional LLM polish (default `true`; deterministic fallback on error/invalid URL)
  """
  def deliver(workspace, %RecommendationProfile{} = profile, run, locale, opts \\ [])
      when is_map(workspace) do
    now = Keyword.get_lazy(opts, :now, &SystemsClock.utc_now/0)
    now_ms = DateTime.to_unix(now, :millisecond)
    automatic_fn = Keyword.get(opts, :automatic_fn, &Proactive.automatic?/2)

    with %RecommendationProfile{} = fresh_profile <- Repo.get(RecommendationProfile, profile.id),
         true <- workspace["owner_user_id"] == fresh_profile.user_id,
         group when is_binary(group) and group != "" <- workspace["default_group_id"],
         {:ok, true} <- automatic_fn.(group, fresh_profile.user_id),
         {:ok, %{"status" => "active"} = user} <- Accounts.get_user(fresh_profile.user_id),
         {:ok, fresh_ws, ctx, home} <- HomeMail.context(user, %{}, group),
         true <- fresh_ws["owner_user_id"] == fresh_profile.user_id,
         true <- ProactiveNotebook.private?(fresh_ws, fresh_profile.user_id),
         {:ok, conversation} <- Conversations.get_group_conversation_record(group, home) do
      timezone = normalize_timezone(fresh_profile.timezone)

      history =
        case CommaWeb.ProactiveDirectHome.snapshot_history(group, home) do
          {:ok, messages, _tail_seq} -> messages
          _ -> []
        end

      locale = CommaWeb.ProactiveOwnerContext.resolve_home_locale(group, home, history, locale)
      local_now = shift_to_zone(now, timezone)
      current_local_date_iso = local_now |> DateTime.to_date() |> Date.to_iso8601()
      pinned_date_iso = Keyword.get(opts, :local_date)

      local_date_iso =
        if is_binary(pinned_date_iso) and pinned_date_iso != "",
          do: pinned_date_iso,
          else: current_local_date_iso

      client_request_id = "proactive-morning-brief:" <> local_date_iso
      ctx_request_id = "proactive-morning-brief-ctx:" <> local_date_iso
      req_identity = "client_request:" <> client_request_id
      pg_scope = ConversationPGStore.new(group, home)

      case check_existing_delivery(
             user,
             pg_scope,
             group,
             home,
             fresh_profile,
             local_date_iso,
             req_identity,
             ctx_request_id,
             opts
           ) do
        :proceed ->
          cond do
            local_date_iso != current_local_date_iso ->
              {:ok, :stale_date}

            is_map(qw = MailInteraction.quiet_window(conversation, fresh_profile.user_id, now_ms)) ->
              wrap_brief_defer_outcome(
                quiet_window_brief_outcome(qw, local_date_iso, timezone),
                %{
                  group_id: group,
                  home_id: home,
                  owner_id: fresh_profile.user_id,
                  local_date_iso: local_date_iso,
                  timezone: timezone
                },
                opts
              )

            true ->
              sections =
                gather_sections(fresh_profile, conversation, now, now_ms, local_now, timezone)

              if empty_sections?(sections) do
                {:ok, :empty}
              else
                zh? = zh_locale?(locale)

                case review_and_choose_brief(
                       user,
                       ctx,
                       home,
                       pg_scope,
                       fresh_ws,
                       fresh_profile,
                       sections,
                       history,
                       local_now,
                       local_date_iso,
                       timezone,
                       locale,
                       zh?,
                       now,
                       now_ms,
                       opts
                     ) do
                  {:ok, :empty} ->
                    {:ok, :empty}

                  {:ok, base_text, text, post_sections, allowed_urls, used_source_ids, reflection,
                   reflection_source_ids} ->
                    with :ok <- verify_brief_text(text, allowed_urls) do
                      post_home_brief(
                        user,
                        ctx,
                        home,
                        pg_scope,
                        fresh_profile,
                        run,
                        post_sections,
                        used_source_ids,
                        base_text,
                        text,
                        reflection,
                        reflection_source_ids,
                        client_request_id,
                        ctx_request_id,
                        req_identity,
                        local_date_iso,
                        timezone,
                        locale,
                        opts
                      )
                    end

                  other ->
                    other
                end
              end
          end

        other ->
          other
      end
    else
      other -> classify_precondition_error(other)
    end
  end

  defp check_existing_delivery(
         user,
         pg_scope,
         group,
         home,
         profile,
         local_date_iso,
         req_identity,
         ctx_request_id,
         opts
       ) do
    case ConversationPGStore.identity_by_request_identity(pg_scope, req_identity) do
      {:ok, %{"seq" => seq, "tombstone" => true}} when is_integer(seq) ->
        {:ok, :already_delivered}

      {:ok, %{"seq" => seq}} when is_integer(seq) ->
        repair_committed_delivery(
          user,
          pg_scope,
          group,
          home,
          profile,
          local_date_iso,
          req_identity,
          ctx_request_id,
          opts
        )

      {:ok, %{"seq" => nil}} ->
        {:error, :delivery_reservation_pending}

      {:error, :not_found} ->
        :proceed

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp repair_committed_delivery(
         user,
         pg_scope,
         group,
         home,
         profile,
         local_date_iso,
         req_identity,
         ctx_request_id,
         opts
       ) do
    case ConversationPGStore.identity_by_request_identity(pg_scope, req_identity) do
      {:ok, %{"seq" => seq, "tombstone" => true}} when is_integer(seq) ->
        {:ok, :already_delivered}

      {:ok, %{"seq" => seq}} when is_integer(seq) ->
        case ConversationPGStore.message_by_request_identity(pg_scope, req_identity) do
          {:ok,
           %{
             "seq" => ^seq,
             "metadata" =>
               %{
                 "proactive_morning_brief" => true,
                 "proactive_owner" => owner_id,
                 "proactive_brief_date" => ^local_date_iso
               } = meta
           } = home_msg}
          when owner_id == profile.user_id ->
            case meta["proactive_used_source_ids"] do
              ids when is_list(ids) and ids != [] ->
                if Enum.all?(ids, &is_binary/1) do
                  case still_deliverable?(
                         user,
                         group,
                         profile,
                         MapSet.new(ids),
                         Keyword.put(opts, :check_quiet_window?, false)
                       ) do
                    :ok ->
                      case ensure_router_context(
                             pg_scope,
                             group,
                             home,
                             profile,
                             home_msg,
                             ctx_request_id,
                             opts
                           ) do
                        :ok -> {:ok, :already_delivered}
                        {:error, reason} -> {:error, {:router_context_failed, reason}}
                      end

                    :skip ->
                      {:ok, :skipped}

                    {:error, reason} ->
                      {:error, reason}
                  end
                else
                  {:ok, :skipped}
                end

              _ ->
                {:ok, :skipped}
            end

          {:error, :not_found} ->
            {:ok, :already_delivered}

          {:ok, _other} ->
            {:error, :idempotency_conflict}

          {:error, reason} ->
            {:error, reason}
        end

      {:ok, %{"seq" => nil}} ->
        {:error, :delivery_reservation_pending}

      {:error, :not_found} ->
        {:error, :delivery_state_unknown}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc false
  def gather_sections(profile, conversation, now, now_ms, local_now, timezone) do
    enabled_ids = MapSet.new(MemberSourceItems.enabled_source_ids(profile))

    projected =
      project_brief_sections(profile, conversation, enabled_ids, now, now_ms, local_now, timezone)

    recent_activity = gather_recent_activity(profile, conversation, enabled_ids, now, now_ms)
    Map.put(projected, :recent_activity, recent_activity)
  end

  defp project_brief_sections(
         profile,
         conversation,
         enabled_ids,
         now,
         now_ms,
         local_now,
         timezone,
         opts \\ []
       ) do
    since_ms = now_ms - @lookback_ms
    local_today = DateTime.to_date(local_now)
    exclude_thread_ids = Keyword.get(opts, :exclude_thread_ids, MapSet.new())

    pending_decisions =
      gather_pending_decisions(profile, conversation, enabled_ids, since_ms)

    meetings =
      gather_today_meetings(profile, enabled_ids, now_ms, local_now, local_today, timezone)

    seen_after_meetings = canonical_url_set(pending_decisions ++ meetings)

    all_threads = OpenThreads.list(profile.id, now)

    resolved_thread_evidence =
      Enum.reduce(all_threads, %{}, fn
        %OpenThread{
          status: "resolved",
          source_id: sid,
          url: url,
          evidence_at: %DateTime{} = ev_at
        },
        acc
        when is_binary(sid) and is_binary(url) ->
          if MapSet.member?(enabled_ids, sid) do
            key = {sid, canonical_dedupe_url(url)}

            Map.update(acc, key, ev_at, fn prev ->
              if DateTime.compare(ev_at, prev) == :gt, do: ev_at, else: prev
            end)
          else
            acc
          end

        _, acc ->
          acc
      end)

    review_open_threads =
      gather_open_threads(
        all_threads,
        profile,
        conversation,
        enabled_ids,
        now,
        since_ms,
        local_today,
        seen_after_meetings
      )
      |> Enum.reject(&MapSet.member?(exclude_thread_ids, &1["id"]))

    open_threads =
      review_open_threads
      |> Enum.take(@max_open_threads)
      |> strip_internal_keys()

    brief_only_items =
      gather_brief_only_items(
        profile,
        conversation,
        enabled_ids,
        since_ms,
        resolved_thread_evidence
      )

    %{
      pending_decisions: pending_decisions,
      meetings: meetings,
      open_threads: open_threads,
      review_open_threads: review_open_threads,
      brief_only_items: brief_only_items
    }
  end

  defp canonical_url_set(items) do
    items
    |> Enum.map(&canonical_dedupe_url(&1["url"]))
    |> Enum.filter(&is_binary/1)
    |> MapSet.new()
  end

  defp empty_sections?(%{
         pending_decisions: [],
         meetings: [],
         open_threads: [],
         brief_only_items: []
       }),
       do: true

  defp empty_sections?(_), do: false

  defp gather_pending_decisions(profile, conversation, enabled_ids, since_ms) do
    dismissed_tr_keys =
      MailInteraction.tr_dismissed_canonical_keys(conversation, profile.user_id, since_ms)

    active_home =
      conversation
      |> MailInteraction.entries()
      |> Map.values()
      |> Enum.filter(fn entry ->
        account_id = entry["account_id"]

        entry["owner_id"] == profile.user_id and
          entry["automatic"] == true and
          entry["state"] == "active" and
          is_binary(account_id) and
          MapSet.member?(enabled_ids, account_id) and
          not non_decision_matter?(entry["pool"], entry["assessment"]) and
          get_in(entry, ["assessment", "junk"]) != true and
          not otp_text_match?(entry["subject"]) and
          not mail_otp_subject?(entry["source_url"], entry["subject"]) and
          not otp_text_match?(get_in(entry, ["decision", "reason"])) and
          is_integer(entry["changed_at"]) and
          entry["changed_at"] >= since_ms and
          safe_brief_url?(entry["source_url"]) and
          not ProactiveKernel.canonical_identity_match?(dismissed_tr_keys, entry)
      end)
      |> Enum.sort_by(& &1["changed_at"], :desc)
      |> Enum.map(fn entry ->
        title = clean_plain_text(entry["subject"], 90)
        reason = clean_plain_text(get_in(entry, ["decision", "reason"]), 100)

        %{
          "kind" => "home_active",
          "source_id" => entry["account_id"],
          "title" => if(title != "", do: title, else: "Follow-up"),
          "url" => entry["source_url"],
          "summary" => reason,
          "channel" => clean_plain_text(entry["channel"], 40),
          "at" => entry["changed_at"]
        }
      end)

    active_home
    |> Enum.uniq_by(& &1["url"])
    |> Enum.take(@max_pending_decisions)
  end

  defp gather_today_meetings(profile, enabled_ids, now_ms, local_now, local_today, timezone) do
    case remaining_today_ms(local_now, timezone, now_ms) do
      horizon_ms when is_integer(horizon_ms) and horizon_ms > 0 ->
        profile.id
        |> MemberSourceItems.current_calendar_items(
          ~w(googlecalendar outlook),
          now_ms,
          horizon_ms,
          @max_meetings + 6
        )
        |> Enum.reduce([], fn %MemberSourceItem{} = row, acc ->
          facts = if is_map(row.facts), do: row.facts, else: %{}

          with true <- MapSet.member?(enabled_ids, row.source_id),
               false <- ProactiveTrust.untrusted?(row),
               false <- otp_or_code_item?(row),
               {:ok, start_ms} <- ProactiveKernel.calendar_start_ms(facts),
               local_start =
                 start_ms |> DateTime.from_unix!(:millisecond) |> shift_to_zone(timezone),
               true <- DateTime.to_date(local_start) == local_today do
            start_hhmm = Calendar.strftime(local_start, "%H:%M")
            title = row.title |> ProviderDisplay.humanize_text(facts) |> clean_plain_text(80)
            attendees = clean_plain_text(facts["attendeesSummary"], 60)
            url = pick_https_url([facts["meetingUrl"], row.url])

            entry =
              %{
                "source_id" => row.source_id,
                "time" => start_hhmm,
                "title" => if(title != "", do: title, else: "Meeting"),
                "attendees" => if(attendees != "", do: attendees, else: nil),
                "attendee_count" => facts["attendeeCount"],
                "url" => url
              }
              |> Enum.reject(fn {_k, v} -> is_nil(v) or v == "" end)
              |> Map.new()

            [entry | acc]
          else
            _ -> acc
          end
        end)
        |> Enum.reverse()
        |> Enum.take(@max_meetings)

      _ ->
        []
    end
  end

  # A deferred obligation also leaves an open thread, which would repeat the
  # matter before its own delivery.
  defp reject_deferred(threads, profile, now) do
    source_ids = threads |> Enum.map(& &1.source_id) |> Enum.uniq()
    now_ms = DateTime.to_unix(now, :millisecond)

    deferred =
      for row <- MemberSourceItems.recoverable_deferred_items(profile.id, source_ids, now_ms),
          url <- [row.url | List.wrap((row.provider_ids || %{})["_prior_urls"])],
          target = canonical_dedupe_url(url),
          target != "",
          into: MapSet.new(),
          do: {row.source_id, target}

    Enum.reject(threads, &MapSet.member?(deferred, {&1.source_id, canonical_dedupe_url(&1.url)}))
  end

  defp gather_open_threads(
         all_threads,
         profile,
         conversation,
         enabled_ids,
         now,
         since_ms,
         local_today,
         seen_urls
       ) do
    recent_cutoff = DateTime.add(now, -@thread_recent_days * 86_400, :second)
    due_horizon = Date.add(local_today, 1)

    dismissed_tr_keys =
      MailInteraction.tr_dismissed_canonical_keys(conversation, profile.user_id, since_ms)

    dismissed_mail_urls =
      tr_dismissed_mail_urls(conversation, profile.user_id, since_ms)

    candidates =
      Enum.filter(all_threads, fn %OpenThread{} = t ->
        MapSet.member?(enabled_ids, t.source_id) and
          t.status == "open" and
          not open_thread_otp?(t) and
          not (is_binary(t.url) and MapSet.member?(seen_urls, canonical_dedupe_url(t.url))) and
          actionable_open_thread?(t, now, recent_cutoff, due_horizon)
      end)

    pids_by_key = open_thread_provider_ids_by_key(profile.id, candidates, dismissed_tr_keys)

    candidates
    |> Enum.reject(
      &open_thread_dismissed_on_desktop?(&1, dismissed_tr_keys, dismissed_mail_urls, pids_by_key)
    )
    |> reject_deferred(profile, now)
    |> Enum.sort_by(fn %OpenThread{} = t ->
      due_bucket =
        cond do
          is_struct(t.due_on, Date) and Date.compare(t.due_on, local_today) == :lt -> 0
          is_struct(t.due_on, Date) and Date.compare(t.due_on, due_horizon) != :gt -> 1
          t.kind in ~w(blocked promised assigned) -> 2
          true -> 3
        end

      due_sort = if is_struct(t.due_on, Date), do: Date.to_iso8601(t.due_on), else: "9999-99-99"

      ev_desc =
        if is_struct(t.evidence_at, DateTime),
          do: -DateTime.to_unix(t.evidence_at, :second),
          else: 0

      {due_bucket, due_sort, ev_desc}
    end)
    |> Enum.take(@max_review_open_threads)
    |> Enum.map(fn %OpenThread{} = t ->
      %{
        "id" => t.id,
        "source_id" => t.source_id,
        "kind" => t.kind,
        "summary" => clean_plain_text(t.summary, 100),
        "counterpart" => clean_plain_text(t.counterpart, 48),
        "due_on" => t.due_on && Date.to_iso8601(t.due_on),
        "url" => if(safe_brief_url?(t.url), do: t.url, else: nil),
        "evidence_at" => t.evidence_at && DateTime.to_iso8601(t.evidence_at),
        "_evidence_at_dt" => t.evidence_at,
        "_changed_at_dt" => t.changed_at,
        "_uncorrected" => is_nil(t.corrected_at)
      }
      |> Enum.reject(fn {_k, v} -> is_nil(v) or v == "" end)
      |> Map.new()
    end)
    |> Enum.filter(&is_binary(&1["summary"]))
  end

  defp open_thread_provider_ids_by_key(profile_id, threads, dismissed_tr_keys) do
    if MapSet.size(dismissed_tr_keys) == 0 or threads == [] do
      %{}
    else
      pairs =
        for %OpenThread{source_id: sid, url: url} <- threads,
            is_binary(sid) and sid != "" and is_binary(url) and url != "",
            do: {sid, open_thread_item_key(url)}

      case pairs do
        [] ->
          %{}

        _ ->
          source_ids = pairs |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
          item_keys = pairs |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

          from(i in MemberSourceItem,
            where:
              i.profile_id == ^profile_id and
                i.toolkit in ["gmail", "outlook"] and
                i.source_id in ^source_ids and
                i.item_key in ^item_keys,
            select: {i.source_id, i.item_key, i.url, i.toolkit, i.provider_ids}
          )
          |> Repo.all()
          |> Enum.reduce(%{}, fn {sid, key, url, toolkit, pids}, acc ->
            msg_id = is_map(pids) && pids["messageId"]

            if is_binary(url) and is_binary(msg_id) and String.trim(msg_id) != "" do
              Map.put(acc, {sid, key, url}, {toolkit, Map.take(pids, ~w(threadId messageId))})
            else
              acc
            end
          end)
      end
    end
  end

  defp open_thread_item_key(url) when is_binary(url) do
    :crypto.hash(:sha256, url) |> Base.encode16(case: :lower)
  end

  defp tr_dismissed_mail_urls(conversation, owner_id, since_ms) do
    for {_key, entry} <- MailInteraction.tr_entries(conversation),
        entry["owner_id"] == owner_id,
        entry["state"] == "handled",
        entry["resolution"] == "dismissed",
        dismissed_at = entry["dismissed_at"] || entry["changed_at"],
        is_integer(dismissed_at) and dismissed_at >= since_ms,
        anchor = get_in(entry, ["tr", "anchor"]),
        is_binary(anchor) and String.starts_with?(anchor, ["outlook:", "gmail:"]),
        url = entry["source_url"],
        is_binary(url),
        norm = canonical_dedupe_url(url),
        norm != "",
        into: MapSet.new(),
        do: norm
  end

  defp open_thread_dismissed_on_desktop?(
         %OpenThread{} = t,
         dismissed_tr_keys,
         dismissed_mail_urls,
         pids_by_key
       ) do
    if MapSet.size(dismissed_tr_keys) == 0 and MapSet.size(dismissed_mail_urls) == 0 do
      false
    else
      matched =
        if is_binary(t.source_id) and is_binary(t.url) and t.url != "" do
          Map.get(pids_by_key, {t.source_id, open_thread_item_key(t.url), t.url})
        end

      case matched do
        {toolkit, pids} ->
          subject = %{"toolkit" => toolkit, "url" => t.url, "provider_ids" => pids}
          ProactiveKernel.canonical_identity_match?(dismissed_tr_keys, subject)

        nil ->
          ProactiveKernel.canonical_identity_match?(dismissed_tr_keys, t) or
            gmail_url_dismissed_message?(t.url, dismissed_tr_keys) or
            (is_binary(t.url) and
               MapSet.member?(dismissed_mail_urls, canonical_dedupe_url(t.url)))
      end
    end
  end

  defp gmail_url_dismissed_message?(url, dismissed_tr_keys) when is_binary(url) do
    case ProactiveKernel.anchor(url) do
      {:ok, %{"type" => "gmail", "mail_id" => id}} when is_binary(id) ->
        MapSet.member?(dismissed_tr_keys, "gmail:message:" <> id)

      _ ->
        false
    end
  end

  defp gmail_url_dismissed_message?(_url, _dismissed_tr_keys), do: false

  defp open_thread_otp?(%OpenThread{} = t) do
    text = "#{t.summary || ""}\n#{t.counterpart || ""}\n#{t.quote || ""}"

    url_has_otp_param?(t.url) or
      otp_text_match?(text) or
      mail_otp_subject?(t.url, t.summary) or
      ProactiveOtpFastPath.extract_unique_code(%{
        "title" => t.summary || "",
        "excerpt" => "#{t.counterpart || ""}\n#{t.quote || ""}"
      }) != :none
  end

  defp actionable_open_thread?(%OpenThread{} = t, now, recent_cutoff, due_horizon) do
    has_soon_due? =
      is_struct(t.due_on, Date) and Date.compare(t.due_on, due_horizon) != :gt

    recent_evidence? =
      is_struct(t.evidence_at, DateTime) and DateTime.compare(t.evidence_at, recent_cutoff) != :lt

    cond do
      has_soon_due? ->
        true

      t.kind in ~w(promised blocked assigned) and recent_evidence? ->
        true

      t.kind == "asked" and recent_evidence? ->
        DateTime.diff(now, t.evidence_at, :second) >= @asked_min_age_s

      true ->
        false
    end
  end

  defp gather_brief_only_items(
         profile,
         conversation,
         enabled_ids,
         since_ms,
         resolved_thread_evidence
       ) do
    dismissed_tr_keys =
      MailInteraction.tr_dismissed_canonical_keys(conversation, profile.user_id, since_ms)

    profile.id
    |> MemberSourceItems.recent_brief_only_items(since_ms, @max_brief_only + 6)
    |> Enum.reduce([], fn %MemberSourceItem{} = row, acc ->
      covered_by_resolved? =
        case Map.get(resolved_thread_evidence, {row.source_id, canonical_dedupe_url(row.url)}) do
          %DateTime{} = resolved_ev_at ->
            row_at = item_activity_at(row) || row.changed_at
            is_struct(row_at, DateTime) and DateTime.compare(row_at, resolved_ev_at) != :gt

          _ ->
            false
        end

      if MapSet.member?(enabled_ids, row.source_id) and safe_brief_url?(row.url) and
           not covered_by_resolved? and
           not ProactiveTrust.untrusted?(row) and
           not otp_or_code_item?(row) and
           not ProactiveKernel.canonical_identity_match?(dismissed_tr_keys, row) do
        facts = if is_map(row.facts), do: row.facts, else: %{}
        title = row.title |> ProviderDisplay.humanize_text(facts) |> clean_plain_text(80)
        scope_label = clean_plain_text(get_in(row.attention, ["assessment", "scope_label"]), 48)

        [
          %{
            "source_id" => row.source_id,
            "title" => if(title != "", do: title, else: row.app || row.toolkit),
            "url" => row.url,
            "scope_label" => if(scope_label != "", do: scope_label, else: nil),
            "app" => if(row.app != "", do: row.app, else: row.toolkit)
          }
          |> Enum.reject(fn {_k, v} -> is_nil(v) or v == "" end)
          |> Map.new()
          | acc
        ]
      else
        acc
      end
    end)
    |> Enum.reverse()
    |> Enum.take(@max_brief_only)
  end

  defp gather_recent_activity(profile, conversation, enabled_ids, now, now_ms) do
    since_dt = DateTime.add(now, -div(@recent_activity_lookback_ms, 1000), :second)
    since_handled_ms = now_ms - @recent_handled_lookback_ms

    pool_activity =
      profile.id
      |> MemberSourceItems.recent_activity_items(since_dt,
        limit: @max_recent_activity * 2,
        enabled_source_ids: MapSet.to_list(enabled_ids)
      )
      |> Enum.reduce([], fn %MemberSourceItem{} = row, acc ->
        outcome = get_in(row.attention || %{}, ["outcome"])
        facts = if is_map(row.facts), do: row.facts, else: %{}

        with false <- row.baseline,
             true <- MapSet.member?(enabled_ids, row.source_id),
             false <- outcome in ~w(deferred retry dismissed),
             false <- facts["kind"] == "event",
             false <- draft_activity_item?(facts),
             true <- valid_https_url?(row.url),
             false <- ProactiveTrust.untrusted?(row),
             false <- otp_or_code_item?(row),
             %DateTime{} = at_dt <- item_activity_at(row),
             true <- DateTime.compare(at_dt, since_dt) != :lt,
             true <- DateTime.compare(at_dt, now) != :gt,
             title = row.title |> ProviderDisplay.humanize_text(facts) |> clean_plain_text(90),
             summary = recent_item_summary(row, facts),
             false <- projected_activity_otp?(row.url, title, summary) do
          outcome = outcome || "seen"

          entry =
            %{
              "toolkit" => row.toolkit || row.app || "item",
              "title" => if(title != "", do: title, else: row.app || row.toolkit || "Activity"),
              "url" => row.url,
              "summary" => if(summary != "", do: summary, else: nil),
              "outcome" => outcome,
              "at" => DateTime.to_iso8601(at_dt),
              "_at_dt" => at_dt,
              "_at_ms" => DateTime.to_unix(at_dt, :millisecond),
              "_source_id" => row.source_id,
              "_item_id" => row.id,
              "_fingerprint" => row.fingerprint
            }
            |> Enum.reject(fn {_k, v} -> is_nil(v) or v == "" end)
            |> Map.new()

          [entry | acc]
        else
          _ -> acc
        end
      end)

    home_handled =
      conversation
      |> MailInteraction.entries()
      |> Enum.reduce([], fn {home_key, entry}, acc ->
        account_id = entry["account_id"]
        url = entry["source_url"] || get_in(entry, ["resolution", "url"])
        changed_at = entry["changed_at"]

        title =
          clean_plain_text(entry["subject"] || get_in(entry, ["resolution", "title"]), 90)

        summary =
          clean_plain_text(
            get_in(entry, ["resolution", "summary"]) || get_in(entry, ["decision", "reason"]),
            140
          )

        if entry["owner_id"] == profile.user_id and
             is_nil(entry["pending"]) and
             entry["state"] == "handled" and
             not home_entry_dismissed?(entry) and
             is_binary(account_id) and
             MapSet.member?(enabled_ids, account_id) and
             get_in(entry, ["assessment", "junk"]) != true and
             not non_decision_matter?(entry["pool"], entry["assessment"]) and
             is_integer(changed_at) and changed_at >= since_handled_ms and
             changed_at <= now_ms and
             valid_https_url?(url) and
             not projected_activity_otp?(url, title, summary) do
          at_dt = DateTime.from_unix!(changed_at, :millisecond)

          item =
            %{
              "toolkit" => "home",
              "title" => if(title != "", do: title, else: "Handled item"),
              "url" => url,
              "summary" => if(summary != "", do: summary, else: nil),
              "outcome" => "handled",
              "at" => DateTime.to_iso8601(at_dt),
              "_at_dt" => at_dt,
              "_at_ms" => changed_at,
              "_source_id" => account_id,
              "_home_key" => home_key,
              "_home_obs" => entry["message_id"],
              "_home_generation" => entry["generation"]
            }
            |> Enum.reject(fn {_k, v} -> is_nil(v) or v == "" end)
            |> Map.new()

          [item | acc]
        else
          acc
        end
      end)

    (home_handled ++ pool_activity)
    |> Enum.sort_by(fn item ->
      {-(item["_at_ms"] || 0), if(item["outcome"] == "handled", do: 0, else: 1)}
    end)
    |> Enum.uniq_by(& &1["url"])
    |> Enum.take(@max_recent_activity)
  end

  defp draft_activity_item?(facts) when is_map(facts) do
    facts["draft"] == true or
      facts["isDraft"] == true or
      facts["state"] == "draft" or
      facts["status"] == "draft"
  end

  defp home_entry_dismissed?(entry) when is_map(entry) do
    res = entry["resolution"]

    entry["state"] == "dismissed" or
      res == "dismissed" or
      (is_map(res) and
         (res["dismissed"] == true or
            res["kind"] in ~w(dismissed card_dismissed) or
            res["action"] == "dismiss"))
  end

  defp home_entry_dismissed?(_entry), do: false

  defp projected_activity_otp?(url, title, summary) do
    combined = "#{title || ""}\n#{summary || ""}"

    url_has_otp_param?(url) or
      otp_text_match?(combined) or
      mail_otp_subject?(url, title) or
      ProactiveOtpFastPath.extract_unique_code(%{
        "title" => title || "",
        "excerpt" => summary || ""
      }) != :none
  end

  defp safe_brief_url?(url), do: valid_https_url?(url) and not url_has_otp_param?(url)

  defp url_has_otp_param?(url) when is_binary(url) do
    %URI{query: query, path: path, fragment: fragment} = URI.parse(url)

    {frag_path, frag_query} = split_fragment_parts(fragment)

    query_has_otp?(query) or
      path_has_otp?(path) or
      query_has_otp?(frag_query) or
      path_has_otp?(frag_path)
  end

  defp url_has_otp_param?(_url), do: false

  defp split_fragment_parts(fragment) when is_binary(fragment) and fragment != "" do
    case String.split(fragment, "?", parts: 2) do
      [fp, fq] ->
        {fp, fq}

      [only] ->
        if String.contains?(only, "="), do: {nil, only}, else: {only, nil}
    end
  end

  defp split_fragment_parts(_), do: {nil, nil}

  defp query_has_otp?(query) when is_binary(query) and query != "" do
    URI.decode_query(query)
    |> Enum.any?(fn {k, v} ->
      Regex.match?(
        ~r/(?:^|[_\-.])(otp|code|token|pin|passcode|verify_code|verification_code|auth_code|one_time_code)(?:$|[_\-.])/i,
        k
      ) or otp_text_match?(v)
    end)
  end

  defp query_has_otp?(_), do: false

  defp path_has_otp?(path) when is_binary(path) and path != "" do
    Regex.match?(
      ~r/(?:^|\/)(otp|passcode|verify[-_]?code|verification[-_]?code|auth[-_]?code)(?:\/|$)/i,
      path
    )
  end

  defp path_has_otp?(_), do: false

  defp item_activity_at(%MemberSourceItem{toolkit: toolkit})
       when toolkit in ["googlecalendar", "outlookcalendar", "calendar"],
       do: nil

  defp item_activity_at(%MemberSourceItem{facts: %{"kind" => "event"}}), do: nil

  defp item_activity_at(%MemberSourceItem{facts: facts}) when is_map(facts) do
    raw =
      facts["messageTimestamp"] || facts["occurredAt"] || facts["updated_at"] ||
        facts["updatedAt"]

    case raw do
      iso when is_binary(iso) and iso != "" ->
        case DateTime.from_iso8601(iso) do
          {:ok, dt, _offset} -> DateTime.shift_zone!(dt, "Etc/UTC")
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp item_activity_at(_item), do: nil

  defp recent_item_summary(%MemberSourceItem{} = row, facts) do
    excerpt = row.excerpt |> ProviderDisplay.humanize_text(facts) |> clean_plain_text(120)

    fact_bits =
      [
        facts["state"] || facts["status"],
        facts["sender"] || facts["author"],
        facts["channelName"]
      ]
      |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
      |> Enum.map(&clean_plain_text(&1, 40))
      |> Enum.reject(&(&1 == ""))
      |> Enum.join(" · ")

    cond do
      excerpt != "" and fact_bits != "" -> clean_plain_text("#{fact_bits}: #{excerpt}", 150)
      excerpt != "" -> excerpt
      true -> fact_bits
    end
  end

  defp review_and_choose_brief(
         user,
         ctx,
         home,
         pg_scope,
         workspace,
         profile,
         sections,
         history,
         local_now,
         local_date_iso,
         timezone,
         locale,
         zh?,
         now,
         now_ms,
         opts
       ) do
    use_llm? = Keyword.get(opts, :use_llm, true) == true

    billing_blocked? =
      ProactiveCheck.billing_cooldown_active?(profile.id, now) and
        not ProactiveCheck.billing_recovered?(workspace)

    llm_result =
      if use_llm? and not billing_blocked? do
        messages = brief_polish_messages(sections, locale, profile.timezone, now)

        case Keyword.get(opts, :llm_fn) do
          fun when is_function(fun, 2) ->
            fun.(messages, max_tokens: @llm_max_tokens, timeout_ms: @llm_timeout_ms)

          _ ->
            with {:ok, model} <- RecommendationRuntime.model(workspace["router_agent_id"]),
                 true <- ModelChoice.value?(model) do
              RecommendationRenderer.run_json_judgment(
                workspace,
                model,
                messages,
                @llm_max_tokens,
                @llm_timeout_ms,
                "morning_brief"
              )
            else
              _ -> {:error, :model_unavailable}
            end
        end
      else
        {:ok, :skipped}
      end

    {llm_msg, raw_closes} =
      case llm_result do
        {:ok, %{"message" => msg} = resp} when is_binary(msg) ->
          {String.trim(msg), List.wrap(resp["closes"])}

        _ ->
          {nil, []}
      end

    review_threads = Map.get(sections, :review_open_threads, sections.open_threads)
    recent_activity = Map.get(sections, :recent_activity, [])

    {validated_closures, closure_source_ids} =
      validate_closes(raw_closes, review_threads, recent_activity, now)

    with {:ok, resolved_ids} when is_list(resolved_ids) <-
           apply_verified_closures(
             user,
             ctx,
             home,
             profile,
             validated_closures,
             closure_source_ids,
             local_date_iso,
             timezone,
             now,
             opts
           ),
         {:ok, %{} = fresh_conv} <- fetch_fresh_conversation(ctx.group_id, home, opts) do
      resolved_set = MapSet.new(resolved_ids)

      # Re-read all four brief sections through the single shared projection
      # after closures (and any concurrent Home/DB mutations during `llm_fn`)
      # so prose, allowed URLs, router_context, and used_source_ids derive from
      # one unified final exposed set.
      fresh_profile = Repo.get(RecommendationProfile, profile.id) || profile
      fresh_enabled_ids = MapSet.new(MemberSourceItems.enabled_source_ids(fresh_profile))

      post_sections =
        project_brief_sections(
          fresh_profile,
          fresh_conv,
          fresh_enabled_ids,
          now,
          now_ms,
          local_now,
          timezone,
          exclude_thread_ids: resolved_set
        )
        |> Map.take([:pending_decisions, :meetings, :open_threads, :brief_only_items])

      before_visible_sections =
        Map.take(sections, [:pending_decisions, :meetings, :open_threads, :brief_only_items])

      sections_unchanged? = before_visible_sections == post_sections

      has_extra_review_context? =
        length(review_threads) > length(sections.open_threads) or recent_activity != []

      if empty_sections?(post_sections) do
        prior_source_ids = collect_used_source_ids(sections)

        if Enum.all?(prior_source_ids, &MapSet.member?(fresh_enabled_ids, &1)) do
          {:ok, :empty}
        else
          {:ok, :skipped}
        end
      else
        allowed_urls = collect_allowed_urls(post_sections)
        used_source_ids = collect_used_source_ids(post_sections)

        case render_deterministic(post_sections, local_date_iso, zh?) do
          :empty ->
            {:ok, :empty}

          {:ok, deterministic_text} ->
            base_text =
              if raw_closes == [] and not has_extra_review_context? and sections_unchanged? and
                   is_binary(llm_msg) and
                   verify_brief_text(llm_msg, allowed_urls) == :ok and
                   substantive_polish?(llm_msg, allowed_urls) do
                llm_msg
              else
                deterministic_text
              end

            {final_text, reflection, reflection_source_ids} =
              maybe_append_reflection_checkin(
                base_text,
                allowed_urls,
                pg_scope,
                fresh_conv,
                fresh_profile,
                fresh_enabled_ids,
                history,
                local_now,
                now_ms,
                zh?,
                opts
              )

            {:ok, base_text, final_text, post_sections, allowed_urls, used_source_ids, reflection,
             reflection_source_ids}
        end
      end
    end
  end

  defp maybe_append_reflection_checkin(
         base_text,
         allowed_urls,
         pg_scope,
         fresh_conv,
         fresh_profile,
         fresh_enabled_ids,
         history,
         local_now,
         now_ms,
         zh?,
         opts
       ) do
    today_date = DateTime.to_date(local_now)

    with {:ok, recent_briefs} <-
           fetch_recent_reflection_briefs(pg_scope, fresh_profile.user_id, today_date, opts),
         {:ok, reply_window} <-
           fetch_reflection_reply_window(
             pg_scope,
             fresh_conv,
             fresh_profile.user_id,
             now_ms,
             opts
           ) do
      pool_items =
        fresh_profile.id
        |> MemberSourceItems.current()
        |> Enum.filter(&MapSet.member?(fresh_enabled_ids, &1.state.source_id))
        |> Enum.flat_map(&(&1.items || []))

      case MemberPortrait.borderline_noise_candidates(
             fresh_conv,
             fresh_profile.user_id,
             pool_items,
             history,
             now_ms,
             enabled_source_ids: fresh_enabled_ids,
             recent_reflection_messages: recent_briefs,
             extra_home_messages: reply_window.messages,
             covered_home_ids: reply_window.covered_target_ids
           ) do
        [%{bucket: bucket, label: raw_label, unengaged: unengaged, source_ids: source_ids}] ->
          sources_ok? =
            source_ids != [] and Enum.all?(source_ids, &MapSet.member?(fresh_enabled_ids, &1))

          raw_label_str = if is_binary(raw_label), do: String.trim(raw_label), else: ""
          raw_bucket_str = if is_binary(bucket), do: String.trim(bucket), else: ""
          label = clean_plain_text(raw_label_str, 48)

          bucket_safe? = Regex.match?(@reflection_bucket_token_re, raw_bucket_str)

          label_safe? =
            MemberPortrait.safe_reflection_label?(raw_label_str) and
              MemberPortrait.safe_reflection_label?(label)

          if sources_ok? and bucket_safe? and label_safe? do
            line =
              if zh? do
                "顺带一问：过去两周来自 #{label} 的 #{unengaged} 条常规提醒你都没点开，以后这类自动更新要帮你收进早报吗？"
              else
                "Quick check: you skipped all #{unengaged} routine alerts from #{label} in the last two weeks — want me to roll similar automated updates into your morning brief?"
              end

            candidate_text = base_text <> "\n\n" <> line

            if String.length(candidate_text) <= @max_text_chars and
                 verify_brief_text(candidate_text, allowed_urls) == :ok do
              {
                candidate_text,
                %{"bucket" => raw_bucket_str, "label" => label, "unengaged" => unengaged},
                MapSet.new(source_ids)
              }
            else
              {base_text, nil, MapSet.new()}
            end
          else
            {base_text, nil, MapSet.new()}
          end

        _ ->
          {base_text, nil, MapSet.new()}
      end
    else
      _ ->
        {base_text, nil, MapSet.new()}
    end
  end

  defp fetch_reflection_reply_window(pg_scope, fresh_conv, owner_id, now_ms, opts) do
    cutoff = now_ms - 14 * 86_400_000

    target_ids =
      fresh_conv
      |> MailInteraction.entries()
      |> Enum.flat_map(fn {_k, entry} ->
        delivered_at =
          if is_map(entry),
            do: get_in(entry, ["decision", "decided_at"]) || entry["changed_at"]

        home_id = is_map(entry) && entry["home_message_id"]

        if is_map(entry) and entry["owner_id"] == owner_id and
             entry["automatic"] == true and is_nil(entry["pending"]) and
             get_in(entry, ["decision", "decision"]) == "notify" and
             is_integer(delivered_at) and delivered_at >= cutoff and delivered_at <= now_ms and
             is_binary(home_id) and String.trim(home_id) != "" do
          [String.trim(home_id)]
        else
          []
        end
      end)
      |> Enum.uniq()

    if target_ids == [] do
      {:ok, %{messages: [], covered_target_ids: MapSet.new()}}
    else
      reply_window_fn =
        Keyword.get(opts, :reply_window_fn, &ConversationPGStore.reply_window_for_targets/2)

      case reply_window_fn.(pg_scope, target_ids) do
        {:ok, %{messages: msgs, covered_target_ids: %MapSet{} = covered}} when is_list(msgs) ->
          {:ok, %{messages: msgs, covered_target_ids: covered}}

        _ ->
          :error
      end
    end
  rescue
    _ -> :error
  end

  defp fetch_recent_reflection_briefs(pg_scope, owner_id, %Date{} = today_date, opts) do
    request_identities =
      Enum.map(0..@reflection_lookback_days, fn offset ->
        "client_request:proactive-morning-brief:" <>
          Date.to_iso8601(Date.add(today_date, -offset))
      end)

    recent_briefs_fn =
      Keyword.get(opts, :recent_briefs_fn, &ConversationPGStore.messages_by_request_identities/2)

    case recent_briefs_fn.(pg_scope, request_identities) do
      {:ok, msgs} when is_list(msgs) ->
        verified =
          Enum.filter(msgs, fn
            %{"actor_type" => "agent", "metadata" => %{} = meta} ->
              meta["proactive_morning_brief"] == true and
                meta["proactive_owner"] == owner_id and
                recent_brief_date_in_window?(meta["proactive_brief_date"], today_date)

            _ ->
              false
          end)

        {:ok, verified}

      _ ->
        :error
    end
  rescue
    _ -> :error
  end

  defp recent_brief_date_in_window?(date_iso, %Date{} = today_date) when is_binary(date_iso) do
    case Date.from_iso8601(date_iso) do
      {:ok, brief_date} ->
        diff = Date.diff(today_date, brief_date)
        diff >= 0 and diff <= @reflection_lookback_days

      _ ->
        false
    end
  end

  defp recent_brief_date_in_window?(_, _), do: false

  defp fetch_fresh_conversation(group_id, home, opts) do
    conv_fn = Keyword.get(opts, :conversation_fn, &Conversations.get_group_conversation_record/2)

    case conv_fn.(group_id, home) do
      {:ok, %{} = conv} -> {:ok, conv}
      {:error, reason} -> {:error, reason}
      other -> {:error, {:home_conversation_unavailable, other}}
    end
  end

  defp validate_closes([], _review_threads, _recent_activity, _now), do: {[], MapSet.new()}

  defp validate_closes(raw_closes, review_threads, recent_activity, %DateTime{} = now) do
    threads_by_id =
      Map.new(review_threads, fn t -> {t["id"], t} end)

    activity_by_url =
      Map.new(recent_activity, fn a -> {a["url"], a} end)

    {closures_rev, source_ids} =
      Enum.reduce(raw_closes, {[], MapSet.new()}, fn item, {acc, sids} ->
        with %{"id" => id, "evidence_url" => url} when is_binary(id) and is_binary(url) <- item,
             %{
               "_uncorrected" => true,
               "_evidence_at_dt" => %DateTime{} = thread_dt,
               "_changed_at_dt" => %DateTime{} = thread_changed_dt
             } = thread <-
               Map.get(threads_by_id, id),
             %{"_at_dt" => %DateTime{} = act_dt} = act <- Map.get(activity_by_url, url),
             true <- DateTime.compare(act_dt, now) != :gt,
             cmp when cmp in [:eq, :gt] <- DateTime.compare(act_dt, thread_dt),
             true <-
               not self_reference_url?(thread["url"], url) or
                 cmp == :gt or act["outcome"] in ~w(resolved handled) do
          next_sids =
            [thread["source_id"], act["_source_id"]]
            |> Enum.filter(&(is_binary(&1) and &1 != ""))
            |> Enum.reduce(sids, &MapSet.put(&2, &1))

          closure = %{
            id: id,
            evidence_at: act_dt,
            expected_thread_evidence_at: thread_dt,
            expected_thread_changed_at: thread_changed_dt,
            evidence_source_id: act["_source_id"],
            evidence_item_id: act["_item_id"],
            evidence_fingerprint: act["_fingerprint"],
            home_key: act["_home_key"],
            home_obs: act["_home_obs"],
            home_generation: act["_home_generation"]
          }

          {[closure | acc], next_sids}
        else
          _ -> {acc, sids}
        end
      end)

    {Enum.reverse(closures_rev) |> Enum.uniq_by(& &1.id), source_ids}
  end

  defp self_reference_url?(thread_url, activity_url)
       when is_binary(thread_url) and is_binary(activity_url) do
    canonical_dedupe_url(thread_url) == canonical_dedupe_url(activity_url)
  end

  defp self_reference_url?(_thread_url, _activity_url), do: false

  defp apply_verified_closures(
         _user,
         _ctx,
         _home,
         _profile,
         [],
         _source_ids,
         _local_date_iso,
         _timezone,
         _now,
         _opts
       ),
       do: {:ok, []}

  defp apply_verified_closures(
         user,
         ctx,
         home,
         profile,
         closures,
         source_ids,
         local_date_iso,
         timezone,
         now,
         opts
       ) do
    case still_deliverable?(user, ctx.group_id, profile, source_ids, opts) do
      :ok ->
        verified_closures = reverify_home_closures(ctx, home, profile, closures)

        if verified_closures == [] do
          {:ok, []}
        else
          case OpenThreads.resolve_by_ids(profile.id, verified_closures, now: now) do
            {:ok, resolved_ids} when is_list(resolved_ids) -> {:ok, resolved_ids}
            _ -> {:ok, []}
          end
        end

      {:quiet_window, qw} ->
        wrap_brief_defer_outcome(
          quiet_window_brief_outcome(qw, local_date_iso, timezone),
          %{
            group_id: ctx.group_id,
            home_id: home,
            owner_id: profile.user_id,
            local_date_iso: local_date_iso,
            timezone: timezone
          },
          opts
        )

      :skip ->
        {:ok, :skipped}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp reverify_home_closures(ctx, home, profile, closures) do
    if Enum.any?(closures, &is_binary(Map.get(&1, :home_key))) do
      fresh_profile = Repo.get(RecommendationProfile, profile.id) || profile
      fresh_enabled_ids = MapSet.new(MemberSourceItems.enabled_source_ids(fresh_profile))

      fresh_entries =
        case Conversations.get_group_conversation_record(ctx.group_id, home) do
          {:ok, %{} = conv} -> MailInteraction.entries(conv)
          _ -> %{}
        end

      Enum.filter(closures, fn
        %{home_key: key, home_obs: obs, home_generation: gen} when is_binary(key) ->
          case Map.get(fresh_entries, key) do
            %{} = entry ->
              entry["owner_id"] == profile.user_id and
                is_nil(entry["pending"]) and
                entry["state"] == "handled" and
                not home_entry_dismissed?(entry) and
                entry["message_id"] == obs and
                entry["generation"] == gen and
                is_binary(entry["account_id"]) and
                MapSet.member?(fresh_enabled_ids, entry["account_id"])

            _ ->
              false
          end

        _other ->
          true
      end)
    else
      closures
    end
  end

  defp strip_internal_keys(items) when is_list(items) do
    Enum.map(items, fn item ->
      Map.reject(item, fn {k, _v} -> is_binary(k) and String.starts_with?(k, "_") end)
    end)
  end

  defp substantive_polish?(text, allowed_urls) do
    has_verified_link? =
      MapSet.size(allowed_urls) > 0 and
        Regex.scan(@markdown_link_re, text)
        |> Enum.any?(fn [_full, _label, target] -> MapSet.member?(allowed_urls, target) end)

    non_heading_lines =
      text
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(fn line ->
        line == "" or Regex.match?(~r/^\*\*[^*]+\*\*$/, line)
      end)

    if MapSet.size(allowed_urls) > 0 do
      has_verified_link?
    else
      length(non_heading_lines) >= 2 or
        Enum.any?(non_heading_lines, &(String.length(&1) >= 24))
    end
  end

  defp post_home_brief(
         user,
         ctx,
         home,
         pg_scope,
         profile,
         run,
         sections,
         used_source_ids,
         base_text,
         text,
         reflection,
         reflection_source_ids,
         client_request_id,
         ctx_request_id,
         req_identity,
         local_date_iso,
         timezone,
         locale,
         opts
       ) do
    combined_source_ids = MapSet.union(used_source_ids, reflection_source_ids)

    deliverable_check =
      case still_deliverable?(user, ctx.group_id, profile, combined_source_ids, opts) do
        :ok ->
          {:ok, text, reflection, combined_source_ids}

        :skip when is_map(reflection) and map_size(reflection) > 0 ->
          case still_deliverable?(user, ctx.group_id, profile, used_source_ids, opts) do
            :ok -> {:ok, base_text, nil, used_source_ids}
            other -> other
          end

        other ->
          other
      end

    case deliverable_check do
      {:ok, effective_text, effective_reflection, effective_source_ids} ->
        bounded_ctx =
          build_stored_router_context(
            run,
            sections,
            effective_reflection,
            local_date_iso,
            timezone,
            locale
          )

        used_list = effective_source_ids |> MapSet.to_list() |> Enum.sort()

        metadata =
          %{
            "proactive_direct" => true,
            "proactive_morning_brief" => true,
            "proactive_owner" => profile.user_id,
            "proactive_brief_date" => local_date_iso,
            "proactive_used_source_ids" => used_list,
            "proactive_router_context" => bounded_ctx
          }
          |> then(fn meta ->
            case effective_reflection do
              %{"bucket" => bucket} when is_binary(bucket) and bucket != "" ->
                Map.put(meta, "proactive_reflection_bucket", bucket)

              _ ->
                meta
            end
          end)

        case ConversationServer.append_group_conversation_agent_message(
               ctx.group_id,
               home,
               ctx.agent_id,
               %{
                 "content" => [%{"type" => "text", "text" => effective_text}],
                 "client_request_id" => client_request_id,
                 "delivery_filter" => %{"participant_ids" => []},
                 "metadata" => metadata
               }
             ) do
          {:ok, home_msg} ->
            case ensure_router_context(
                   pg_scope,
                   ctx.group_id,
                   home,
                   profile,
                   home_msg,
                   ctx_request_id,
                   opts,
                   bounded_ctx,
                   effective_text
                 ) do
              :ok -> {:ok, :delivered}
              {:error, reason} -> {:error, {:router_context_failed, reason}}
            end

          {:error, :idempotency_conflict} ->
            repair_committed_delivery(
              user,
              pg_scope,
              ctx.group_id,
              home,
              profile,
              local_date_iso,
              req_identity,
              ctx_request_id,
              opts
            )

          {:error, {:conflict, _}} ->
            repair_committed_delivery(
              user,
              pg_scope,
              ctx.group_id,
              home,
              profile,
              local_date_iso,
              req_identity,
              ctx_request_id,
              opts
            )

          {:error, reason} ->
            {:error, reason}
        end

      {:quiet_window, qw} ->
        wrap_brief_defer_outcome(
          quiet_window_brief_outcome(qw, local_date_iso, timezone),
          %{
            group_id: ctx.group_id,
            home_id: home,
            owner_id: profile.user_id,
            local_date_iso: local_date_iso,
            timezone: timezone
          },
          opts
        )

      :skip ->
        {:ok, :skipped}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp build_stored_router_context(run, sections, reflection, local_date_iso, timezone, locale) do
    %{
      "local_date" => local_date_iso,
      "timezone" => timezone,
      "locale" => locale,
      "routine_run_id" => Map.get(run, :id),
      "pending_decisions" => strip_source_ids(sections.pending_decisions),
      "meetings" => strip_source_ids(sections.meetings),
      "open_threads" => strip_source_ids(sections.open_threads),
      "brief_only_items" => strip_source_ids(sections.brief_only_items)
    }
    |> then(fn map ->
      if is_map(reflection),
        do: Map.put(map, "reflection_checkin", reflection),
        else: map
    end)
  end

  defp strip_source_ids(items) when is_list(items),
    do: Enum.map(items, &Map.delete(&1, "source_id"))

  defp ensure_router_context(
         pg_scope,
         group_id,
         home,
         profile,
         home_msg,
         ctx_request_id,
         opts,
         bounded_ctx \\ nil,
         rendered_text \\ nil
       ) do
    msg_id = home_msg["message_id"]

    if router_context_committed?(pg_scope, ctx_request_id, msg_id) do
      :ok
    else
      stored =
        if is_map(bounded_ctx) and map_size(bounded_ctx) > 0,
          do: bounded_ctx,
          else: get_in(home_msg, ["metadata", "proactive_router_context"]) || %{}

      text =
        if is_binary(rendered_text) and rendered_text != "",
          do: rendered_text,
          else: extract_message_text(home_msg)

      router_ctx =
        %{
          "event" => "proactive_morning_brief_posted",
          "home_conversation_id" => home,
          "msg_id" => msg_id,
          "local_date" =>
            stored["local_date"] || get_in(home_msg, ["metadata", "proactive_brief_date"]),
          "timezone" => stored["timezone"] || profile.timezone,
          "locale" => stored["locale"],
          "routine_run_id" => stored["routine_run_id"],
          "pending_decisions" => List.wrap(stored["pending_decisions"]),
          "meetings" => List.wrap(stored["meetings"]),
          "open_threads" => List.wrap(stored["open_threads"]),
          "brief_only_items" => List.wrap(stored["brief_only_items"]),
          "text" => text,
          "instruction" =>
            "Today's unified morning brief is already posted in Home. If the owner follows up on any item, meeting, or open thread above, act directly with these verified URLs and details without re-printing the brief."
        }
        |> then(fn map ->
          if is_map(stored["reflection_checkin"]),
            do: Map.put(map, "reflection_checkin", stored["reflection_checkin"]),
            else: map
        end)

      ctx_fn = Keyword.get(opts, :ctx_fn, &RouterConversationInput.append_provider_input/4)

      case ctx_fn.(
             group_id,
             ctx_request_id,
             %{
               content: Jason.encode!(router_ctx),
               name: "Comma",
               role: "user",
               no_wake: true
             },
             %{
               "provider" => "comma",
               "event_type" => "proactive_morning_brief_posted",
               "context_only" => true,
               "proactive_owner" => profile.user_id,
               "home_message_id" => msg_id
             }
           ) do
        {:ok, _} ->
          :ok

        {:error, :idempotency_conflict} ->
          if router_context_committed?(pg_scope, ctx_request_id, msg_id),
            do: :ok,
            else: {:error, :router_context_conflict}

        {:error, {:conflict, _}} ->
          if router_context_committed?(pg_scope, ctx_request_id, msg_id),
            do: :ok,
            else: {:error, :router_context_conflict}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp router_context_committed?(pg_scope, _ctx_request_id, home_msg_id) do
    case ConversationPGStore.recent_hot_messages(pg_scope, 50) do
      {:ok, msgs} ->
        Enum.any?(msgs, fn m ->
          is_integer(m["seq"]) and
            get_in(m, ["metadata", "event_type"]) == "proactive_morning_brief_posted" and
            get_in(m, ["metadata", "home_message_id"]) == home_msg_id
        end)

      _ ->
        false
    end
  end

  defp extract_message_text(%{"content" => blocks}) when is_list(blocks) do
    case Enum.find(blocks, &(is_map(&1) and &1["type"] == "text")) do
      %{"text" => text} when is_binary(text) -> text
      _ -> ""
    end
  end

  defp extract_message_text(_), do: ""

  defp still_deliverable?(user, group_id, profile, used_source_ids, opts) do
    automatic_fn = Keyword.get(opts, :automatic_fn, &Proactive.automatic?/2)
    check_quiet_window? = Keyword.get(opts, :check_quiet_window?, true) == true

    now_ms =
      opts
      |> Keyword.get_lazy(:now, &SystemsClock.utc_now/0)
      |> DateTime.to_unix(:millisecond)

    with {:ok, true} <- automatic_fn.(group_id, profile.user_id),
         %RecommendationProfile{} = latest_profile <- Repo.get(RecommendationProfile, profile.id),
         enabled_set = MapSet.new(MemberSourceItems.enabled_source_ids(latest_profile)),
         true <- MapSet.subset?(used_source_ids, enabled_set),
         {:ok, latest_ws, _ctx, latest_home} <- HomeMail.context(user, %{}, group_id),
         true <- latest_ws["owner_user_id"] == profile.user_id,
         true <- ProactiveNotebook.private?(latest_ws, profile.user_id),
         {:ok, latest_conv} <- Conversations.get_group_conversation_record(group_id, latest_home) do
      case check_quiet_window? &&
             MailInteraction.quiet_window(latest_conv, profile.user_id, now_ms) do
        %{} = qw -> {:quiet_window, qw}
        _ -> :ok
      end
    else
      other ->
        case classify_precondition_error(other) do
          {:ok, :skipped} -> :skip
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp quiet_window_brief_outcome(%{"until_ms" => until_ms}, local_date_iso, timezone)
       when is_integer(until_ms) do
    until_date_iso =
      until_ms
      |> DateTime.from_unix!(:millisecond)
      |> shift_to_zone(timezone)
      |> DateTime.to_date()
      |> Date.to_iso8601()

    if until_date_iso == local_date_iso do
      {:ok, {:deferred, until_ms}}
    else
      {:ok, :skipped}
    end
  end

  defp quiet_window_brief_outcome(_, _local_date_iso, _timezone), do: {:ok, :skipped}

  defp wrap_brief_defer_outcome({:ok, {:deferred, until_ms}}, defer_ctx, opts) do
    if Keyword.get(opts, :include_defer_ctx, false) == true do
      {:ok, {:deferred, until_ms, defer_ctx}}
    else
      {:ok, {:deferred, until_ms}}
    end
  end

  defp wrap_brief_defer_outcome(other, _defer_ctx, _opts), do: other

  defp classify_precondition_error({:error, reason})
       when reason not in [:not_found, :forbidden, :unauthorized, :invalid_workspace],
       do: {:error, reason}

  defp classify_precondition_error(_), do: {:ok, :skipped}

  defp non_decision_matter?(pool, assessment) do
    pool in @non_decision_pools or
      (is_map(assessment) and
         (assessment["code"] == true or
            assessment["signal"] == true or
            assessment["prep"] == true))
  end

  @doc false
  def render_deterministic(sections, local_date_iso, zh?) do
    header =
      if zh?,
        do: "**今日晨报（#{local_date_iso}）**",
        else: "**Morning brief (#{local_date_iso})**"

    section_blocks =
      [
        build_pending_section(sections.pending_decisions, zh?),
        build_meetings_section(sections.meetings, zh?),
        build_threads_section(sections.open_threads, zh?),
        build_brief_only_section(sections.brief_only_items, zh?)
      ]
      |> Enum.reject(&is_nil/1)

    footer =
      if zh?,
        do: "直接告诉我先推进哪一项，我可以直接帮你起草或跟进。",
        else: "Tell me which item to tackle first and I can draft or follow up."

    blocks =
      Enum.map(section_blocks, fn {heading, lines} -> Enum.join([heading | lines], "\n") end)

    full = Enum.join([header | blocks] ++ [footer], "\n\n")

    rendered =
      cond do
        section_blocks == [] ->
          ""

        String.length(full) <= @max_text_chars ->
          full

        true ->
          no_footer = Enum.join([header | blocks], "\n\n")

          if String.length(no_footer) <= @max_text_chars do
            no_footer
          else
            render_balanced_sections(header, section_blocks, @max_text_chars)
          end
      end

    if Regex.match?(~r/^- /m, rendered), do: {:ok, rendered}, else: :empty
  end

  defp render_balanced_sections(header, section_blocks, max_chars) do
    initial = Enum.map(section_blocks, fn {heading, lines} -> {heading, [], lines} end)
    format_balanced(header, do_balance_pass(header, initial, max_chars))
  end

  defp do_balance_pass(header, state, max_chars) do
    {next_state, added?} = balance_one_round(header, [], state, false, max_chars)

    if added? and Enum.any?(next_state, fn {_heading, _kept, rem} -> rem != [] end) do
      do_balance_pass(header, next_state, max_chars)
    else
      next_state
    end
  end

  defp balance_one_round(_header, done_rev, [], added?, _max_chars) do
    {Enum.reverse(done_rev), added?}
  end

  defp balance_one_round(
         header,
         done_rev,
         [{_heading, _kept, []} = sec | tail],
         added?,
         max_chars
       ) do
    balance_one_round(header, [sec | done_rev], tail, added?, max_chars)
  end

  defp balance_one_round(
         header,
         done_rev,
         [{heading, kept, [line | rem]} | tail],
         added?,
         max_chars
       ) do
    candidate_sec = {heading, kept ++ [line], rem}
    candidate_all = Enum.reverse([candidate_sec | done_rev]) ++ tail

    if String.length(format_balanced(header, candidate_all)) <= max_chars do
      balance_one_round(header, [candidate_sec | done_rev], tail, true, max_chars)
    else
      balance_one_round(header, [{heading, kept, []} | done_rev], tail, added?, max_chars)
    end
  end

  defp format_balanced(header, state) do
    blocks =
      for {heading, kept, _rem} <- state, kept != [] do
        Enum.join([heading | kept], "\n")
      end

    case blocks do
      [] -> ""
      _ -> Enum.join([header | blocks], "\n\n")
    end
  end

  defp build_pending_section([], _zh?), do: nil

  defp build_pending_section(items, zh?) do
    heading = if zh?, do: "待拍板：", else: "Needs decision:"

    lines =
      Enum.map(items, fn item ->
        link = format_link(item["title"], item["url"])

        summary =
          if is_binary(item["summary"]) and item["summary"] != "",
            do: " — #{truncate_summary(item["summary"], 70)}",
            else: ""

        "- #{link}#{summary}"
      end)

    {heading, lines}
  end

  defp build_meetings_section([], _zh?), do: nil

  defp build_meetings_section(meetings, zh?) do
    heading = if zh?, do: "今日会议：", else: "Today's meetings:"

    lines =
      Enum.map(meetings, fn m ->
        time_prefix = if is_binary(m["time"]), do: "#{m["time"]} ", else: ""
        title_part = format_link(m["title"], m["url"])
        who = if is_binary(m["attendees"]), do: "（#{m["attendees"]}）", else: ""
        "- #{time_prefix}#{title_part}#{who}"
      end)

    {heading, lines}
  end

  defp build_threads_section([], _zh?), do: nil

  defp build_threads_section(threads, zh?) do
    heading = if zh?, do: "未收尾承诺 / 跟进：", else: "Open commitments & follow-ups:"

    lines =
      Enum.map(threads, fn t ->
        due_part = if is_binary(t["due_on"]), do: " [#{t["due_on"]}]", else: ""
        who_part = if is_binary(t["counterpart"]), do: "（#{t["counterpart"]}）", else: ""
        body = format_link(t["summary"], t["url"])
        "- #{body}#{who_part}#{due_part}"
      end)

    {heading, lines}
  end

  defp build_brief_only_section([], _zh?), do: nil

  defp build_brief_only_section(items, zh?) do
    heading = if zh?, do: "降频汇总（过去 24h）：", else: "Rolled into brief (past 24h):"

    lines =
      Enum.map(items, fn item ->
        scope_prefix =
          if is_binary(item["scope_label"]), do: "[#{item["scope_label"]}] ", else: ""

        "- #{scope_prefix}#{format_link(item["title"], item["url"])}"
      end)

    {heading, lines}
  end

  @doc false
  def verify_brief_text(text, allowed_urls) when is_binary(text) do
    non_url_text =
      text
      |> then(&Regex.replace(@markdown_link_re, &1, "\\1"))
      |> then(&Regex.replace(@markdown_link_re, &1, "\\1"))
      |> then(&Regex.replace(@url_re, &1, ""))

    cond do
      String.trim(text) == "" ->
        {:error, :empty_brief}

      String.length(text) > @max_text_chars ->
        {:error, :brief_too_long}

      Regex.match?(@comma_marker_re, text) or Regex.match?(@raw_slack_id_re, non_url_text) ->
        {:error, :invalid_brief_text}

      not urls_verified?(text, allowed_urls) ->
        {:error, :unverified_brief_url}

      true ->
        :ok
    end
  end

  defp urls_verified?(text, allowed_urls) do
    md_ok? =
      Regex.scan(@markdown_link_re, text)
      |> Enum.all?(fn [_full, label, target] ->
        MapSet.member?(allowed_urls, target) and
          Regex.scan(@url_re, label)
          |> Enum.all?(fn [u] -> MapSet.member?(allowed_urls, u) end)
      end)

    bare_ok? =
      text
      |> then(&Regex.replace(@markdown_link_re, &1, "\\1"))
      |> then(&Regex.replace(@markdown_link_re, &1, "\\1"))
      |> then(&Regex.scan(@url_re, &1))
      |> Enum.all?(fn [u] -> MapSet.member?(allowed_urls, u) end)

    md_ok? and bare_ok?
  end

  defp brief_polish_messages(sections, locale, timezone, now) do
    lang = if zh_locale?(locale), do: "Simplified Chinese", else: "English"
    review_threads = Map.get(sections, :review_open_threads, sections.open_threads)
    recent_activity = Map.get(sections, :recent_activity, [])

    system = """
    Output language: #{lang}. Write the entire brief in #{lang}.
    You are reviewing the owner's full daily ledger (`pendingDecisions`, `meetingsToday`, `openThreads`, `rolledIntoBrief`) alongside recent local cross-source activity (`recentActivity`).
    First, check whether any entry in `openThreads` is clearly completed, answered, merged, or closed by a newer concrete item in `recentActivity`. Only close an open thread when `recentActivity` provides direct, grounded proof at or after the thread's `evidence_at`; include each closure in `"closes"` with its exact `id`, short grounded `reason`, and exact `evidence_url` copied verbatim from `recentActivity`. Do NOT close speculative or unverified threads.
    Then synthesize the remaining non-empty sections (omitting any thread you listed in `"closes"`) into ONE concise, crisp Home message (strictly <= #{@max_text_chars} characters). Keep at most #{@max_open_threads} top remaining open threads in the message. If closing threads leaves all four sections empty, return `"message": ""`.
    Keep every fact grounded in the input, use ONLY exact URLs from the remaining sections as Markdown links [short label](url), never invent URLs or commitments, and never output raw Slack IDs.
    Return ONLY JSON: {"message": "<markdown text>", "closes": [{"id": "<open_thread_id>", "reason": "<short grounded reason>", "evidence_url": "<exact url from recentActivity>"}]}.
    """

    payload = %{
      "outputLanguage" => if(zh_locale?(locale), do: "zh-CN", else: "en"),
      "currentTime" => DateTime.to_iso8601(now),
      "timezone" => timezone || "Etc/UTC",
      "pendingDecisions" => strip_source_ids(sections.pending_decisions),
      "meetingsToday" => strip_source_ids(sections.meetings),
      "openThreads" => review_threads |> strip_internal_keys() |> strip_source_ids(),
      "rolledIntoBrief" => strip_source_ids(sections.brief_only_items),
      "recentActivity" => recent_activity |> strip_internal_keys() |> strip_source_ids()
    }

    [
      %{role: "system", content: system},
      %{role: "user", content: Jason.encode!(payload)}
    ]
  end

  defp collect_allowed_urls(sections) do
    [
      sections.pending_decisions,
      sections.meetings,
      sections.open_threads,
      sections.brief_only_items
    ]
    |> List.flatten()
    |> Enum.map(& &1["url"])
    |> Enum.filter(&valid_https_url?/1)
    |> MapSet.new()
  end

  defp collect_used_source_ids(sections) do
    [
      sections.pending_decisions,
      sections.meetings,
      sections.open_threads,
      sections.brief_only_items
    ]
    |> List.flatten()
    |> Enum.map(& &1["source_id"])
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> MapSet.new()
  end

  @doc false
  def remaining_today_ms(local_now, timezone, now_ms) do
    next_day = Date.add(DateTime.to_date(local_now), 1)

    end_local =
      case DateTime.new(next_day, ~T[00:00:00], timezone) do
        {:ok, dt} -> dt
        {:ambiguous, dt, _} -> dt
        {:gap, _before, after_dt} -> after_dt
        _ -> nil
      end

    with %DateTime{} <- end_local,
         {:ok, end_utc} <- DateTime.shift_zone(end_local, "Etc/UTC") do
      diff = DateTime.to_unix(end_utc, :millisecond) - now_ms
      min(max(diff, 0), 24 * 3_600_000)
    else
      _ -> 16 * 3_600_000
    end
  end

  defp format_link(title, url) when is_binary(url) and url != "" do
    label = shorten_link_label(title)
    "[#{label}](#{url})"
  end

  defp format_link(title, _url), do: shorten_link_label(title)

  defp shorten_link_label(title) do
    clean =
      (title || "")
      |> String.replace(~r/[\[\]\(\)\n\r]+/u, " ")
      |> String.replace(~r/\s+/u, " ")
      |> String.trim()

    base = if clean == "", do: "Item", else: clean

    if String.length(base) > 42,
      do: String.slice(base, 0, 41) <> "…",
      else: base
  end

  defp pick_https_url(urls), do: Enum.find(urls, &safe_brief_url?/1)

  defp valid_https_url?(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: "https", host: host} when is_binary(host) and host != "" ->
        byte_size(url) <= @max_url_bytes and
          not String.contains?(url, [" ", "\n", "\r", ")", "]"])

      _ ->
        false
    end
  end

  defp valid_https_url?(_), do: false

  defp row_to_map(%MemberSourceItem{} = row) do
    %{
      "id" => row.id,
      "sourceId" => row.source_id,
      "toolkit" => row.toolkit,
      "app" => row.app,
      "url" => row.url,
      "title" => row.title,
      "excerpt" => row.excerpt,
      "context" => row.context,
      "relationship" => row.relationship,
      "facts" => row.facts || %{},
      "arrivedAt" => row.changed_at && DateTime.to_iso8601(row.changed_at)
    }
  end

  defp otp_or_code_item?(%MemberSourceItem{} = row) do
    context_text = get_in(row.context || %{}, ["text"]) || ""
    text = "#{row.title || ""}\n#{row.excerpt || ""}\n#{String.slice(context_text, 0, 1_200)}"

    get_in(row.attention || %{}, ["assessment", "code"]) == true or
      ProactiveOtpFastPath.extract_unique_code(row_to_map(row)) != :none or
      otp_text_match?(text) or
      (row.toolkit in ~w(gmail outlook) and is_binary(row.title) and
         Regex.match?(@otp_subject_re, row.title))
  end

  defp mail_otp_subject?(url, subject) when is_binary(subject) and subject != "" do
    mail_url?(url) and Regex.match?(@otp_subject_re, subject)
  end

  defp mail_otp_subject?(_, _), do: false

  defp mail_url?(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: host} when is_binary(host) -> Regex.match?(@mail_url_host_re, host)
      _ -> false
    end
  end

  defp mail_url?(_), do: false

  defp canonical_dedupe_url(url) when is_binary(url) do
    case ProviderDisplay.parse_slack_permalink(url, require_slack_host: true) do
      {:ok, %{channel: channel, message_ts: msg_ts}}
      when is_binary(channel) and is_binary(msg_ts) ->
        "slack:#{channel}:#{msg_ts}"

      _ ->
        String.trim(url)
    end
  end

  defp canonical_dedupe_url(_), do: nil

  defp otp_text_match?(text) when is_binary(text) and text != "" do
    Regex.match?(@otp_cue_re, text) and Regex.match?(@otp_token_re, text)
  end

  defp otp_text_match?(_), do: false

  defp truncate_summary(text, max) when is_binary(text) do
    trimmed = String.trim(text)

    if String.length(trimmed) <= max do
      trimmed
    else
      cut = String.slice(trimmed, 0, max)

      clean_cut =
        if String.match?(cut, ~r/[A-Za-z0-9]$/u) do
          case Regex.run(~r/^(.*)\s+\S+$/u, cut) do
            [_, prefix] when byte_size(prefix) >= div(max, 2) -> String.trim_trailing(prefix)
            _ -> String.trim_trailing(cut)
          end
        else
          String.trim_trailing(cut)
        end

      clean_cut <> "…"
    end
  end

  defp clean_plain_text(nil, _max), do: ""

  defp clean_plain_text(text, max) when is_binary(text) do
    text
    |> String.replace(~r/<https?:\/\/[^|>\s]+\|([^>]+)>/iu, "\\1")
    |> String.replace(~r/<https?:\/\/[^>]+>/iu, "")
    |> String.replace(~r/<#[CG][A-Z0-9]+\|([^>]+)>/u, "#\\1")
    |> String.replace(~r/<@[UW][A-Z0-9]+\|([^>]+)>/u, "@\\1")
    |> String.replace(~r/\p{Co}+/u, "")
    |> then(&Regex.replace(@markdown_link_re, &1, "\\1"))
    |> then(&Regex.replace(@markdown_link_re, &1, "\\1"))
    |> then(&Regex.replace(@url_re, &1, ""))
    |> then(&Regex.replace(@comma_marker_re, &1, ""))
    |> then(&Regex.replace(@raw_slack_id_re, &1, ""))
    |> String.replace(~r/[\x00-\x1F\x7F]+/u, " ")
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
    |> String.slice(0, max)
  end

  defp clean_plain_text(_, _), do: ""

  defp normalize_timezone(tz) when is_binary(tz) and tz != "" do
    case DateTime.shift_zone(DateTime.from_unix!(0), tz) do
      {:ok, _} -> tz
      _ -> "Etc/UTC"
    end
  end

  defp normalize_timezone(_), do: "Etc/UTC"

  defp shift_to_zone(%DateTime{} = dt, tz) do
    case DateTime.shift_zone(dt, tz) do
      {:ok, shifted} -> shifted
      _ -> dt
    end
  end

  defp zh_locale?(locale) when is_binary(locale),
    do: String.starts_with?(String.downcase(String.trim(locale)), "zh")

  defp zh_locale?(_), do: false
end
