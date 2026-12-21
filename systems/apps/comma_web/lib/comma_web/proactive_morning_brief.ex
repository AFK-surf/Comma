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

    1. Overnight deferred / unacted Home matters (last 24h)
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

  alias Comma.{Accounts, MemberSourceItems, OpenThreads, ProviderDisplay, Repo}
  alias Comma.Data.{MemberSourceItem, OpenThread, RecommendationProfile}

  alias CommaWeb.{
    HomeMail,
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
  @max_brief_only 4
  @max_text_chars 900
  @max_url_bytes 512
  @lookback_ms 24 * 3_600_000
  @non_decision_pools ~w(code agent_code signal prep)
  @thread_recent_days 14
  @asked_min_age_s 12 * 3_600
  @llm_timeout_ms 15_000
  @llm_max_tokens 700

  @raw_slack_id_re ~r/(?<![A-Za-z0-9_])(?:<[#@][CGDWU][A-Z0-9]{7,}(?:\|[^>]+)?>|[#@][CGDWU][A-Z0-9]{7,}|[CDGWU](?=[A-Z0-9]*\d)[A-Z0-9]{7,})(?![A-Za-z0-9_])/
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
                allowed_urls = collect_allowed_urls(sections)
                used_source_ids = collect_used_source_ids(sections)
                zh? = zh_locale?(locale)

                case render_deterministic(sections, local_date_iso, zh?) do
                  :empty ->
                    {:ok, :empty}

                  {:ok, deterministic_text} ->
                    text =
                      choose_brief_text(
                        fresh_ws,
                        fresh_profile,
                        sections,
                        deterministic_text,
                        allowed_urls,
                        locale,
                        now,
                        opts
                      )

                    with :ok <- verify_brief_text(text, allowed_urls) do
                      post_home_brief(
                        user,
                        ctx,
                        home,
                        pg_scope,
                        fresh_profile,
                        run,
                        sections,
                        used_source_ids,
                        text,
                        client_request_id,
                        ctx_request_id,
                        req_identity,
                        local_date_iso,
                        timezone,
                        locale,
                        opts
                      )
                    end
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
    since_ms = now_ms - @lookback_ms
    local_today = DateTime.to_date(local_now)
    enabled_ids = MapSet.new(MemberSourceItems.enabled_source_ids(profile))

    pending_decisions =
      gather_pending_decisions(profile, conversation, enabled_ids, since_ms)

    pending_urls =
      pending_decisions
      |> Enum.map(&canonical_dedupe_url(&1["url"]))
      |> Enum.filter(&is_binary/1)
      |> MapSet.new()

    meetings =
      gather_today_meetings(profile, enabled_ids, now_ms, local_now, local_today, timezone)

    open_threads =
      gather_open_threads(
        profile,
        conversation,
        enabled_ids,
        now,
        since_ms,
        local_today,
        pending_urls
      )

    brief_only_items = gather_brief_only_items(profile, conversation, enabled_ids, since_ms)

    %{
      pending_decisions: pending_decisions,
      meetings: meetings,
      open_threads: open_threads,
      brief_only_items: brief_only_items
    }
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
    deferred =
      profile.id
      |> MemberSourceItems.recent_deferred_items(since_ms, 12)
      |> Enum.reduce([], fn %MemberSourceItem{} = row, acc ->
        att = if is_map(row.attention), do: row.attention, else: %{}

        if MapSet.member?(enabled_ids, row.source_id) and valid_https_url?(row.url) and
             not ProactiveTrust.untrusted?(row) and
             not non_decision_matter?(att["pool"], att["decision"], att["assessment"]) and
             not otp_or_code_item?(row) and
             not MailInteraction.tr_dismissed_recently?(
               conversation,
               profile.user_id,
               row.url,
               since_ms
             ) do
          facts = if is_map(row.facts), do: row.facts, else: %{}
          title = row.title |> ProviderDisplay.humanize_text(facts) |> clean_plain_text(90)
          reason = clean_plain_text(att["reason"] || row.excerpt, 100)

          [
            %{
              "kind" => "deferred",
              "source_id" => row.source_id,
              "title" => if(title != "", do: title, else: row.app || row.toolkit),
              "url" => row.url,
              "summary" => reason,
              "app" => if(row.app != "", do: row.app, else: row.toolkit),
              "at" => att["at"] || 0
            }
            | acc
          ]
        else
          acc
        end
      end)
      |> Enum.reverse()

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
          not non_decision_matter?(entry["pool"], nil, entry["assessment"]) and
          get_in(entry, ["assessment", "junk"]) != true and
          not otp_text_match?(entry["subject"]) and
          not mail_otp_subject?(entry["source_url"], entry["subject"]) and
          not otp_text_match?(get_in(entry, ["decision", "reason"])) and
          is_integer(entry["changed_at"]) and
          entry["changed_at"] >= since_ms and
          valid_https_url?(entry["source_url"]) and
          not MailInteraction.tr_dismissed_recently?(
            conversation,
            profile.user_id,
            entry["source_url"],
            since_ms
          ) and
          not MailInteraction.tr_dismissed_recently?(
            conversation,
            profile.user_id,
            entry["thread_id"],
            since_ms
          )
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

    (deferred ++ active_home)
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

  defp gather_open_threads(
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

    profile.id
    |> OpenThreads.list(now)
    |> Enum.filter(fn %OpenThread{} = t ->
      MapSet.member?(enabled_ids, t.source_id) and
        t.status == "open" and
        not open_thread_otp?(t) and
        not (is_binary(t.url) and MapSet.member?(seen_urls, canonical_dedupe_url(t.url))) and
        not (is_binary(t.url) and
               MailInteraction.tr_dismissed_recently?(
                 conversation,
                 profile.user_id,
                 t.url,
                 since_ms
               )) and
        actionable_open_thread?(t, now, recent_cutoff, due_horizon)
    end)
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
    |> Enum.take(@max_open_threads)
    |> Enum.map(fn %OpenThread{} = t ->
      %{
        "id" => t.id,
        "source_id" => t.source_id,
        "kind" => t.kind,
        "summary" => clean_plain_text(t.summary, 100),
        "counterpart" => clean_plain_text(t.counterpart, 48),
        "due_on" => t.due_on && Date.to_iso8601(t.due_on),
        "url" => if(valid_https_url?(t.url), do: t.url, else: nil)
      }
      |> Enum.reject(fn {_k, v} -> is_nil(v) or v == "" end)
      |> Map.new()
    end)
    |> Enum.filter(&is_binary(&1["summary"]))
  end

  defp open_thread_otp?(%OpenThread{} = t) do
    text = "#{t.summary || ""}\n#{t.counterpart || ""}\n#{t.quote || ""}"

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

  defp gather_brief_only_items(profile, conversation, enabled_ids, since_ms) do
    profile.id
    |> MemberSourceItems.recent_brief_only_items(since_ms, @max_brief_only + 6)
    |> Enum.reduce([], fn %MemberSourceItem{} = row, acc ->
      if MapSet.member?(enabled_ids, row.source_id) and valid_https_url?(row.url) and
           not ProactiveTrust.untrusted?(row) and
           not otp_or_code_item?(row) and
           not MailInteraction.tr_dismissed_recently?(
             conversation,
             profile.user_id,
             row.url,
             since_ms
           ) do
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

  defp choose_brief_text(
         workspace,
         profile,
         sections,
         deterministic_text,
         allowed_urls,
         locale,
         now,
         opts
       ) do
    use_llm? = Keyword.get(opts, :use_llm, true) == true
    billing_blocked? = ProactiveCheck.billing_cooldown_active?(profile.id, now)

    if not use_llm? or billing_blocked? do
      deterministic_text
    else
      messages = brief_polish_messages(sections, locale, profile.timezone, now)

      llm_result =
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
                @llm_timeout_ms
              )
            else
              _ -> {:error, :model_unavailable}
            end
        end

      case llm_result do
        {:ok, %{"message" => msg}} when is_binary(msg) ->
          trimmed = String.trim(msg)

          if verify_brief_text(trimmed, allowed_urls) == :ok and
               substantive_polish?(trimmed, allowed_urls) do
            trimmed
          else
            deterministic_text
          end

        _ ->
          deterministic_text
      end
    end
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
         text,
         client_request_id,
         ctx_request_id,
         req_identity,
         local_date_iso,
         timezone,
         locale,
         opts
       ) do
    case still_deliverable?(user, ctx.group_id, profile, used_source_ids, opts) do
      :ok ->
        bounded_ctx =
          build_stored_router_context(run, sections, local_date_iso, timezone, locale)

        used_list = used_source_ids |> MapSet.to_list() |> Enum.sort()

        case ConversationServer.append_group_conversation_agent_message(
               ctx.group_id,
               home,
               ctx.agent_id,
               %{
                 "content" => [%{"type" => "text", "text" => text}],
                 "client_request_id" => client_request_id,
                 "delivery_filter" => %{"participant_ids" => []},
                 "metadata" => %{
                   "proactive_direct" => true,
                   "proactive_morning_brief" => true,
                   "proactive_owner" => profile.user_id,
                   "proactive_brief_date" => local_date_iso,
                   "proactive_used_source_ids" => used_list,
                   "proactive_router_context" => bounded_ctx
                 }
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
                   opts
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

  defp build_stored_router_context(run, sections, local_date_iso, timezone, locale) do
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
  end

  defp strip_source_ids(items) when is_list(items),
    do: Enum.map(items, &Map.delete(&1, "source_id"))

  defp ensure_router_context(pg_scope, group_id, home, profile, home_msg, ctx_request_id, opts) do
    msg_id = home_msg["message_id"]

    if router_context_committed?(pg_scope, ctx_request_id, msg_id) do
      :ok
    else
      stored = get_in(home_msg, ["metadata", "proactive_router_context"]) || %{}
      text = extract_message_text(home_msg)

      router_ctx = %{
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

  defp non_decision_matter?(pool, decision, assessment) do
    pool in @non_decision_pools or
      decision == "signal" or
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

    system = """
    Output language: #{lang}. Write the entire brief in #{lang}.
    Synthesize the supplied personal morning brief sections into ONE concise, crisp Home message (strictly <= #{@max_text_chars} characters).
    Include only non-empty sections. Keep every fact grounded in the input, use ONLY exact URLs from the input as Markdown links [short label](url), never invent URLs or commitments, and never output raw Slack IDs.
    Return ONLY JSON: {"message": "<markdown text>"}.
    """

    payload = %{
      "outputLanguage" => if(zh_locale?(locale), do: "zh-CN", else: "en"),
      "currentTime" => DateTime.to_iso8601(now),
      "timezone" => timezone || "Etc/UTC",
      "pendingDecisions" => strip_source_ids(sections.pending_decisions),
      "meetingsToday" => strip_source_ids(sections.meetings),
      "openThreads" => strip_source_ids(sections.open_threads),
      "rolledIntoBrief" => strip_source_ids(sections.brief_only_items)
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

  defp pick_https_url(urls), do: Enum.find(urls, &valid_https_url?/1)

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
