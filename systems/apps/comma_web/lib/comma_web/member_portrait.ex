defmodule CommaWeb.MemberPortrait do
  @moduledoc """
  The member's portrait: what Comma knows about who the owner is, what they
  take care of, and the recurring personal interests they follow, so proactive
  judgments can tell which work and personal opportunities belong to them.

  The portrait lives in the owner's Router memory, `/memory/semantic/user.md`,
  the file for facts about the user, inside a section that Comma manages
  between `<!-- comma:portrait -->` markers: one dated line per entry, at most
  6,144 bytes of rendered entry lines (excluding markers; up to 55 entries). The
  rest of the file stays as the Router or the owner wrote it. The Router reads
  and corrects the section with its memory tools; the owner asks it to. The
  proactive check reads the whole file (up to 9,216 bytes).

  The Router model writes the portrait from the owner's own Slack/Feishu/Lark
  messages of the last 30 days (each with the thread it answered when available),
  their own sent Gmail/Outlook emails of the last 30 days (`sentMail`),
  collaborative meetings already in the calendar pool (`calendar`), their own
  work in other sources, bounded non-junk personal mail signals
  (`personalSignals`), Router memory notes, recent tasks, the owner's own
  substantive Home messages, the rest of the file and the previous portrait, at
  most once a day. Each entry must cite evidence from that input or be a
  previous entry copied unchanged; an `ongoing` entry not confirmed for 14 days
  and any other non-permanent entry not confirmed for 60 days expires, except
  an exclusion, a preference, or an interest (capped at 10 interest entries).
  Only a Workspace whose owner is its only member gets a portrait.
  """
  use Oban.Worker,
    queue: :comma_external,
    max_attempts: 3,
    unique: [
      period: 86_400,
      fields: [:worker, :args],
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
  alias Comma.Data.RecommendationProfile
  alias Comma.Repo

  alias CommaWeb.{
    HomeMail,
    ProactiveCheck,
    ProactiveOwnerContext,
    ProactivePeriodicRetry,
    ProactiveSourceError,
    RecommendationComposioMemberSource,
    RecommendationOAuthSource,
    RecommendationRenderer
  }

  alias CommaWeb.RecommendationRuntime
  alias SalixIM.{Conversations, MailInteraction}
  alias SalixAgent.{AgentActor, AgentWorkspace, StorageAuthorization}

  @own_limit 60
  @own_bytes 24_000
  @active_channels_limit 8
  @max_dm_messages_per_channel 16
  @slack_channel_name_re ~r/^[a-z0-9][a-z0-9._-]{0,79}$/
  @own_work_limit 30
  @own_work_relations ~w(authored_by_you assigned_to_you review_requested_from_you assigned_or_mentioned_you edited_by_you involves_or_edited_by_you)
  @memory_episode_limit 7
  @memory_episode_days 14
  @memory_bytes 6_000
  @tasks_limit 30
  @tasks_bytes 4_000
  @tasks_days 30
  @personal_signal_limit 15
  @personal_signal_bytes 3_000
  @sent_mail_limit 25
  @sent_mail_bytes 4_000
  @calendar_signal_limit 15
  @calendar_signal_bytes 2_400
  @feedback_signal_limit 12
  @feedback_signal_bytes 2_400
  @desktop_feedback_limit 10
  @desktop_feedback_bytes 2_000
  @desktop_feedback_positive_statuses ~w(accepted_task draft_steered)
  @desktop_feedback_negative_statuses ~w(dismissed)
  @desktop_feedback_statuses @desktop_feedback_positive_statuses ++
                               @desktop_feedback_negative_statuses
  @delivery_engagement_limit 12
  @delivery_engagement_bytes 2_000
  @engagement_window_ms 14 * 24 * 60 * 60 * 1000
  @reflection_cooldown_ms 30 * 24 * 60 * 60 * 1000
  @ignored_automatic_ms 48 * 60 * 60 * 1000
  @feedback_repeat_min 2
  @ignored_repeat_min 3
  @high_freq_zero_engagement_min 4
  @borderline_noise_min 3
  @soft_protected_links ~w(assigned authored review_requested account)
  @feedback_noise_threshold_bp 7_000
  @feedback_jev_limit 4
  @raw_slack_id_re ~r/(?<![A-Za-z0-9_])(?:<[#@][CGDWU][A-Z0-9]{7,}(?:\|[^>]+)?>|[#@][CGDWU][A-Z0-9]{7,}|[CDGWU](?=[A-Z0-9]*\d)[A-Z0-9]{7,})(?![A-Za-z0-9_])/
  @raw_feishu_id_re ~r/(?<![A-Za-z0-9_])(?:oc|ou|om|omt)_[A-Za-z0-9_-]{4,}(?![A-Za-z0-9_])/i
  @slack_dm_url_re ~r{/archives/D[A-Z0-9]+(?:/|\?|$)}i
  @url_re ~r/https?:\/\/\S+/iu
  @comma_marker_re ~r/\{comma:[^}]*(?:\}|$)/iu
  # Not the Router's notifications: Task and station stops, and desktop T/R
  # proposals (whose dismissal is no feedback on the Router).
  @agent_feedback_accounts ~w(task station_task proactive_root)
  @webmail_hosts MapSet.new(~w(
    mail.google.com outlook.live.com outlook.office.com outlook.office365.com mail.yahoo.com
  ))
  @sender_email_re ~r/[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}/u
  @home_history_limit 24
  @home_history_bytes 2_400
  @home_owner_types [nil, "text", "quick_chat"]
  @max_entries RecommendationRenderer.portrait_max_entries()
  @max_alias_entries 2
  @max_interest_entries 10
  @max_watch_targets 4
  @personal_signal_noise_re ~r/(\[ALERT|\[RESOLVED|\[P[0-3]\]|Run failed:)/iu
  @entry_chars 240
  @portrait_bytes 6_144
  @view_bytes 9_216
  @timeout_ms 90_000
  @prefixes ["About you · ", "关于你 · "]
  @path "/memory/semantic/user.md"
  @start_marker "<!-- comma:portrait: Comma keeps this section from your own messages; tell your Router to change it -->"
  @end_marker "<!-- /comma:portrait -->"
  @expire_days 60
  @ongoing_expire_days 14
  @labels %{
    "alias" => ["名字与账号", "alias"],
    "duty" => ["职责", "duty"],
    "ongoing" => ["进行中", "ongoing"],
    "place" => ["常在", "place"],
    "preference" => ["偏好", "preference"],
    "interest" => ["兴趣", "interest"],
    "exclusion" => ["不归你", "exclusion"]
  }
  @label_to_kind for(
                   {kind, labels} <- @labels,
                   label <- labels,
                   into: %{},
                   do: {String.downcase(label), kind}
                 )
  @leading_label_re ~r/\A(名字与账号|alias|职责|duty|进行中|ongoing|常在|place|偏好|preference|兴趣|interest|不归你|exclusion)\s*[:：]\s*/iu

  @doc "Queues the day's portrait refresh; later calls the same day join it."
  def enqueue(%RecommendationProfile{} = profile, opts \\ []) when is_list(opts) do
    bypass_billing? = Keyword.get(opts, :bypass_billing_cooldown, false) == true

    if not bypass_billing? and ProactiveCheck.billing_cooldown_active?(profile.id) do
      {:ok, :billing_cooldown}
    else
      %{"profile_id" => profile.id} |> new() |> then(&Oban.insert(Comma.Oban, &1))
    end
  end

  @impl Oban.Worker
  def timeout(_job), do: 150_000

  @impl Oban.Worker
  def backoff(job), do: ProactivePeriodicRetry.backoff(job)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"profile_id" => profile_id}} = job) do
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
         true <- CommaWeb.ProactiveOwner.single_owner_workspace?(workspace, profile.user_id),
         {:ok, workspace, ctx, home} <-
           HomeMail.context(user, %{}, workspace["default_group_id"]) do
      cooling_down? = ProactiveCheck.billing_cooldown_active?(profile.id)
      recovered? = cooling_down? and ProactiveCheck.billing_recovered?(workspace)

      if cooling_down? and not recovered? do
        Logger.info("member_portrait skipped reason=billing_cooldown")
        :ok
      else
        case refresh(workspace, ctx, home, profile) do
          {:ok, count, verified?} ->
            if verified? do
              attrs =
                %{
                  "billing_verified" => true,
                  "billing_denied_at_ms" => nil,
                  "billing_denied_attempt" => nil
                }
                |> then(fn map ->
                  case job do
                    %Oban.Job{attempt: attempt} when is_integer(attempt) and attempt > 0 ->
                      Map.put(map, "billing_verified_attempt", attempt)

                    _ ->
                      map
                  end
                end)

              case ProactiveCheck.put_job_meta(job, attrs) do
                :ok ->
                  :ok

                {:error, meta_reason} ->
                  Logger.warning(
                    "member_portrait billing_verified_meta_failed reason=#{inspect(meta_reason)}"
                  )
              end
            end

            Logger.info("member_portrait refreshed entries=#{count}")
            :ok

          {:error, reason} ->
            Logger.warning("member_portrait failed reason=#{inspect(reason, limit: 3)}")

            case ProactivePeriodicRetry.disposition(reason, job) do
              {:cancel, cancel_reason} = disposition ->
                if ProactiveSourceError.billing_cooldown_denial?(cancel_reason) do
                  ProactiveCheck.record_billing_cancel_streak(job, profile.id)
                end

                disposition

              disposition ->
                disposition
            end
        end
      end
    else
      _ -> :ok
    end
  end

  defp refresh(workspace, ctx, home, profile) do
    agent = workspace["router_agent_id"]
    has_external_sources? = Comma.MemberSourceItems.enabled_source_ids(profile) != []

    with {:ok, note} <- read_note(agent),
         {:ok, billing} <- billing(workspace),
         :ok <-
           if(has_external_sources?,
             do: authorize_storage_write(agent, @path, billing),
             else: :ok
           ),
         {:ok, own, handle} <- own_messages(workspace, profile),
         {:ok, history} <-
           Conversations.list_group_conversation_messages(ctx.group_id, home,
             tail: @home_history_limit,
             limit: @home_history_limit
           ),
         history_with_questions =
           preload_missing_questions(ctx.group_id, home, history) ++ history,
         pool_items =
           profile.id
           |> Comma.MemberSourceItems.current()
           |> Enum.flat_map(&(&1.items || [])),
         now_ms = SystemsClock.system_time(:millisecond),
         %{
           conversation: home_conversation,
           entries: mail_interactions,
           interaction_receipts: interaction_receipts
         } =
           home_mail_interactions(ctx.group_id, home, profile.user_id, now_ms),
         engagement_opts =
           portrait_reply_lookup_opts(
             ctx.group_id,
             home,
             profile.user_id,
             mail_interactions,
             now_ms
           ),
         verified_feedback =
           feedback_signals(
             profile,
             pool_items,
             mail_interactions,
             history_with_questions,
             now_ms,
             Keyword.merge(engagement_opts,
               interaction_receipts: interaction_receipts,
               conversation: home_conversation
             )
           )
           |> filter_feedback_signals_with_jev(ctx),
         engagement =
           delivery_engagement(
             profile,
             pool_items,
             mail_interactions,
             interaction_receipts,
             history_with_questions,
             now_ms,
             engagement_opts
           ),
         extra = %{
           "memory" => memory_notes(agent),
           "tasks" => recent_tasks(ctx.group_id, profile.user_id, workspace),
           "personalSignals" => personal_signals_from_items(pool_items),
           "calendar" => calendar_signals_from_items(pool_items),
           "sentMail" => sent_mail(workspace, profile),
           "deliveryEngagement" => engagement,
           "feedbackSignals" => verified_feedback,
           "desktopFeedback" => desktop_feedback(workspace, profile, home_conversation, now_ms)
         },
         input =
           input(
             own,
             history_with_questions,
             statements(note),
             handle,
             own_work_from_items(pool_items),
             extra
           ) do
      if not has_evidence?(input) do
        {:ok, 0, false}
      else
        with :ok <-
               if(has_external_sources?,
                 do: :ok,
                 else: authorize_storage_write(agent, @path, billing)
               ),
             {:ok, model} <- RecommendationRuntime.model(agent),
             {:ok, answer} <-
               RecommendationRenderer.portrait(workspace, model, profile, input, @timeout_ms),
             {:ok, entries} <- build(answer, input) do
          content = render_note(note, entries, Comma.Accounts.locale(profile.user_id))

          if content == note do
            {:ok, length(entries), true}
          else
            with {:ok, event} <- AgentWorkspace.prepare_write(agent, @path, content),
                 {:ok, _} <-
                   AgentActor.commit_workspace_operation(
                     agent,
                     "comma:portrait:" <>
                       Date.to_iso8601(SystemsClock.utc_now() |> DateTime.to_date()),
                     %{"entries" => length(entries)},
                     [event],
                     billing_context: billing,
                     actor_type: "system"
                   ) do
              {:ok, length(entries), true}
            end
          end
        end
      end
    end
  end

  @portrait_evidence_keys ~w(
    ownMessages activeChannels sentMail calendar ownWork personalSignals feedbackSignals
    desktopFeedback memory tasks conversation facts previous
  )

  @doc false
  def has_evidence?(input) when is_map(input) do
    Enum.any?(@portrait_evidence_keys, fn key ->
      case Map.get(input, key) do
        [_ | _] -> true
        %{} = map -> map_size(map) > 0
        _ -> false
      end
    end)
  end

  def has_evidence?(_input), do: false

  defp authorize_storage_write(agent, path, billing) do
    StorageAuthorization.authorize_write(%{
      agent_id: agent,
      events: [%{"type" => "vfs_write", "path" => path}],
      billing_context: billing,
      entrypoint: "storage_write",
      actor_type: "system"
    })
  end

  defp billing(workspace) do
    with {:ok, group} <-
           SalixAgent.GroupContext.get(
             workspace["default_group_id"],
             workspace["salix_tenant_id"]
           ),
         do: {:ok, group["billing_owner"] || %{}}
  end

  @doc "The owner's Router memory file the portrait lives in."
  def path, do: @path

  # The file's current body; a missing file is empty.
  defp read_note(agent) when is_binary(agent) do
    case AgentWorkspace.read(agent, @path) do
      {:ok, body} -> {:ok, body}
      {:error, :not_found} -> {:ok, ""}
      {:error, _} = error -> error
    end
  end

  defp read_note(_agent), do: {:error, :router_unavailable}

  @missing_question_limit 8

  @doc false
  def preload_missing_questions(group_id, home, history) when is_list(history) do
    present_ids =
      for %{"actor_type" => "agent"} = msg <- history,
          id = msg["message_id"] || msg["id"],
          is_binary(id) and id != "",
          into: MapSet.new(),
          do: id

    history
    |> Enum.reverse()
    |> Enum.flat_map(fn msg ->
      if substantive_member_home_message?(msg) do
        case SalixIM.ConversationQuestion.answer_block(msg["content"]) do
          %{} = ab ->
            qid =
              ab["question_message_id"] ||
                msg["reply_to_message_id"] ||
                get_in(msg, ["metadata", "reply_to_message_id"])

            if is_binary(qid) and qid != "" and not MapSet.member?(present_ids, qid),
              do: [qid],
              else: []

          _ ->
            []
        end
      else
        []
      end
    end)
    |> Enum.uniq()
    |> Enum.take(@missing_question_limit)
    |> Enum.flat_map(fn qid ->
      case Conversations.get_group_conversation_message(group_id, home, qid) do
        {:ok, %{"actor_type" => "agent"} = qmsg} ->
          if is_map(SalixIM.ConversationQuestion.question_block(qmsg["content"])),
            do: [qmsg],
            else: []

        _ ->
          []
      end
    end)
  end

  def preload_missing_questions(_group_id, _home, _history), do: []

  defp home_mail_interactions(group_id, home, owner_id, now_ms) do
    case Conversations.get_group_conversation_record(group_id, home) do
      {:ok, conversation} when is_binary(owner_id) and owner_id != "" ->
        entries =
          conversation
          |> MailInteraction.entries()
          |> Map.filter(fn {_k, v} -> is_map(v) and v["owner_id"] == owner_id end)

        %{
          conversation: conversation,
          entries: entries,
          interaction_receipts:
            MailInteraction.interaction_receipts(conversation, owner_id, now_ms),
          scope_rules: MailInteraction.scope_rules(conversation, owner_id)
        }

      _ ->
        %{conversation: nil, entries: %{}, interaction_receipts: [], scope_rules: %{}}
    end
  end

  @doc false
  def desktop_feedback(workspace, profile, conversation, now_ms, opts \\ [])

  def desktop_feedback(workspace, profile, conversation, now_ms, opts)
      when is_map(workspace) and is_map(profile) and is_map(conversation) and
             is_integer(now_ms) and is_list(opts) do
    at = DateTime.from_unix!(now_ms, :millisecond)

    focus_opts =
      opts
      |> Keyword.put(:statuses, @desktop_feedback_statuses)
      |> Keyword.put(
        :max_items,
        clamp_desktop_feedback_bound(opts, :max_items, @desktop_feedback_limit)
      )
      |> Keyword.put(
        :max_bytes,
        clamp_desktop_feedback_bound(opts, :max_bytes, @desktop_feedback_bytes)
      )

    workspace
    |> ProactiveOwnerContext.desktop_focus(profile.user_id, conversation, profile, at, focus_opts)
    |> filter_desktop_feedback()
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end

  def desktop_feedback(_workspace, _profile, _conversation, _now_ms, _opts), do: []

  defp clamp_desktop_feedback_bound(opts, key, default) do
    case Keyword.get(opts, key) do
      n when is_integer(n) and n > 0 -> min(n, default)
      _ -> default
    end
  end

  defp filter_desktop_feedback(items) do
    items
    |> List.wrap()
    |> Enum.filter(&(is_map(&1) and &1["status"] in @desktop_feedback_statuses))
    |> Enum.take(@desktop_feedback_limit)
    |> bound_entries(@desktop_feedback_bytes)
  end

  @doc """
  The owner's own work among the current pool items of their other sources:
  pull requests they wrote or review, issues assigned to them and pages they
  edit. It costs no provider read.
  """
  def own_work(%RecommendationProfile{id: id}) do
    id
    |> Comma.MemberSourceItems.current()
    |> Enum.flat_map(&(&1.items || []))
    |> own_work_from_items()
  end

  defp own_work_from_items(items) when is_list(items) do
    for item <- items,
        item.relationship in @own_work_relations,
        do: %{
          "app" => item.app,
          "title" => String.slice(item.title || "", 0, 200),
          "url" => item.url,
          "relationship" => item.relationship
        }
  end

  @doc """
  Recent non-junk personal mail items from Gmail or Outlook already in the pool,
  excluding Outlook calendar events, items previously flagged `code: true`, and
  items matching best-effort noise filters for automated CI/alerts, login/2FA/
  reset-code cues, and financial/medical notices across the full pooled title
  and body/excerpt before snippet truncation. Ordered by provider receipt
  timestamp descending (falling back to pool `first_seen_at`), with zero extra
  provider reads.
  """
  def personal_signals(%RecommendationProfile{id: id}) do
    id
    |> Comma.MemberSourceItems.current()
    |> Enum.flat_map(&(&1.items || []))
    |> personal_signals_from_items()
  end

  @doc false
  def personal_signals_from_items(items) when is_list(items) do
    for item <- items,
        personal_mail_item?(item),
        raw_title = item.title || "",
        title = clean_text(raw_title, 160),
        title != "",
        raw_body = personal_signal_raw_body(item),
        not Enum.any?(
          [raw_title, raw_body],
          &(Regex.match?(@personal_signal_noise_re, &1) or MailInteraction.sensitive_subject?(&1))
        ) do
      snippet = personal_signal_snippet(item, title)

      app =
        if is_binary(item.app) and String.trim(item.app) != "",
          do: item.app,
          else: item.toolkit

      {personal_signal_sort_key(item),
       %{
         "app" => app,
         "title" => title,
         "excerpt" => snippet,
         "url" => item.url
       }
       |> Map.reject(fn {_k, v} -> v in [nil, ""] end)}
    end
    |> Enum.sort_by(&elem(&1, 0), :desc)
    |> Enum.map(&elem(&1, 1))
    |> Enum.uniq_by(&{&1["url"], &1["title"]})
    |> Enum.take(@personal_signal_limit)
    |> bound_entries(@personal_signal_bytes)
  end

  defp personal_signal_raw_body(item) do
    context_text =
      case item.context do
        %{"text" => text} when is_binary(text) -> text
        _ -> ""
      end

    excerpt_text = if is_binary(item.excerpt), do: item.excerpt, else: ""

    [context_text, excerpt_text]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n")
  end

  @doc false
  def calendar_signals_from_items(items) when is_list(items) do
    for item <- items,
        calendar_signal_item?(item),
        raw_title = item.title || "",
        title = clean_text(raw_title, 160),
        title != "" do
      facts = if is_map(item.facts), do: item.facts, else: %{}
      attendee_count = facts["attendeeCount"]
      collaborative = if is_integer(attendee_count) and attendee_count > 0, do: 1, else: 0

      app =
        if is_binary(item.app) and String.trim(item.app) != "",
          do: item.app,
          else: item.toolkit

      entry =
        %{
          "app" => app,
          "title" => title,
          "start" => format_calendar_start(facts["start"]),
          "attendees" => clean_text(facts["attendeesSummary"], 160),
          "attendeeCount" => attendee_count,
          "url" => item.url
        }
        |> Map.reject(fn {_k, v} -> v in [nil, ""] end)

      {{collaborative, calendar_sort_key(item, facts)}, String.downcase(title), entry}
    end
    |> Enum.sort_by(&elem(&1, 0), :desc)
    |> Enum.uniq_by(&elem(&1, 1))
    |> Enum.map(&elem(&1, 2))
    |> Enum.take(@calendar_signal_limit)
    |> bound_entries(@calendar_signal_bytes)
  end

  defp calendar_signal_item?(item) do
    item.toolkit == "googlecalendar" or
      (item.toolkit in ~w(outlook feishu lark) and calendar_event?(item))
  end

  defp calendar_event?(item) do
    facts = if is_map(item.facts), do: item.facts, else: %{}
    provider_ids = if is_map(item.provider_ids), do: item.provider_ids, else: %{}

    Map.has_key?(facts, "start") or Map.has_key?(facts, "attendeeCount") or
      Map.has_key?(provider_ids, "eventId")
  end

  defp format_calendar_start(%{"dateTime" => dt}) when is_binary(dt), do: String.slice(dt, 0, 32)
  defp format_calendar_start(%{"date" => d}) when is_binary(d), do: String.slice(d, 0, 16)
  defp format_calendar_start(dt) when is_binary(dt), do: String.slice(dt, 0, 32)
  defp format_calendar_start(_other), do: nil

  defp calendar_sort_key(item, facts) do
    start_us =
      case format_calendar_start(facts["start"]) do
        s when is_binary(s) ->
          case DateTime.from_iso8601(s) do
            {:ok, dt, _} -> DateTime.to_unix(dt, :microsecond)
            _ -> nil
          end

        _ ->
          nil
      end

    seen_us =
      case item.first_seen_at do
        %DateTime{} = dt -> DateTime.to_unix(dt, :microsecond)
        _ -> 0
      end

    start_us || seen_us
  end

  defp personal_mail_item?(item) do
    code_marked? = get_in(item.attention || %{}, ["assessment", "code"]) == true

    item.toolkit in ~w(gmail outlook) and
      item.relationship != "in_your_mail_folder" and
      not CommaWeb.ProactiveTrust.untrusted?(item) and
      not calendar_event?(item) and
      not code_marked?
  end

  defp personal_signal_snippet(item, title) do
    context_text =
      case item.context do
        %{"text" => text} when is_binary(text) -> clean_text(text, 160)
        _ -> ""
      end

    cond do
      context_text != "" ->
        context_text

      is_binary(item.excerpt) ->
        fallback = clean_text(item.excerpt, 160)
        if fallback == title, do: "", else: fallback

      true ->
        ""
    end
  end

  defp personal_signal_sort_key(item) do
    raw_ts = is_map(item.facts) && item.facts["messageTimestamp"]

    receipt_us =
      case raw_ts do
        ts when is_binary(ts) ->
          case DateTime.from_iso8601(ts) do
            {:ok, dt, _offset} -> DateTime.to_unix(dt, :microsecond)
            _ -> nil
          end

        _ ->
          nil
      end

    seen_us =
      case item.first_seen_at do
        %DateTime{} = dt -> DateTime.to_unix(dt, :microsecond)
        _ -> 0
      end

    receipt_us || seen_us
  end

  # Reads the owner's own Slack, Feishu, and Lark messages when enabled sources
  # are readable. Failed or disconnected grants degrade cleanly instead of
  # aborting portrait refreshes from other sources.
  defp own_messages(workspace, profile) do
    sources =
      (profile.sources || [])
      |> Enum.filter(&(&1["enabled"] == true and &1["appId"] in ~w(slack feishu lark)))
      |> Enum.sort_by(&if(&1["appId"] == "slack", do: 0, else: 1))

    resolve_own_messages(sources, fn
      %{"appId" => "slack"} = source ->
        RecommendationOAuthSource.own_slack_messages(workspace, profile.user_id, source)

      %{"appId" => app} = source when app in ~w(feishu lark) ->
        RecommendationOAuthSource.own_lark_messages(workspace, profile.user_id, source)
    end)
  end

  @doc false
  def resolve_own_messages(sources, read_fun)
      when is_list(sources) and is_function(read_fun, 1) do
    {messages, handle} =
      Enum.reduce(sources, {[], nil}, fn source, {acc_msgs, acc_handle} ->
        case read_fun.(source) do
          {:ok, own, subject} when is_list(own) ->
            next_handle =
              acc_handle || (is_map(subject) && subject["handle"]) || nil

            {acc_msgs ++ own, next_handle}

          {:error, reason} ->
            Logger.warning(
              "member_portrait own_messages skipped app=#{inspect(source["appId"])} reason=#{inspect(reason, limit: 3)}"
            )

            {acc_msgs, acc_handle}

          other ->
            Logger.warning(
              "member_portrait own_messages skipped app=#{inspect(source["appId"])} reason=#{inspect(other, limit: 3)}"
            )

            {acc_msgs, acc_handle}
        end
      end)

    sorted =
      messages
      |> Enum.with_index()
      |> Enum.sort_by(fn {msg, idx} -> {own_message_ts(msg), -idx} end, :desc)
      |> Enum.map(&elem(&1, 0))
      |> Enum.uniq_by(fn msg -> {msg["permalink"], msg["ts"], msg["text"]} end)

    {:ok, sorted, handle}
  end

  defp own_message_ts(%{"ts" => ts}) when is_binary(ts) do
    case Float.parse(ts) do
      {secs, ""} ->
        trunc(secs * 1_000_000)

      _ ->
        case DateTime.from_iso8601(ts) do
          {:ok, dt, _} -> DateTime.to_unix(dt, :microsecond)
          _ -> 0
        end
    end
  end

  defp own_message_ts(_msg), do: 0

  # Reads bounded metadata of the owner's own sent Gmail/Outlook mail from the
  # last 30 days. Failures degrade cleanly without aborting portrait refresh.
  defp sent_mail(workspace, profile) do
    sources =
      for %{"enabled" => true, "kind" => "composio", "toolkit" => toolkit} = source <-
            profile.sources || [],
          toolkit in ~w(gmail outlook),
          do: source

    now = SystemsClock.utc_now()

    resolve_sent_mail(
      sources,
      &RecommendationComposioMemberSource.own_sent_mail(workspace, profile.user_id, &1, now)
    )
  end

  @doc false
  def resolve_sent_mail(sources, read_fun)
      when is_list(sources) and is_function(read_fun, 1) do
    sources
    |> Enum.flat_map(fn source ->
      case read_fun.(source) do
        {:ok, items, _subject} when is_list(items) ->
          items

        {:error, reason} ->
          Logger.warning(
            "member_portrait sent_mail skipped toolkit=#{inspect(source["toolkit"])} reason=#{inspect(reason, limit: 3)}"
          )

          []

        other ->
          Logger.warning(
            "member_portrait sent_mail skipped toolkit=#{inspect(source["toolkit"])} reason=#{inspect(other, limit: 3)}"
          )

          []
      end
    end)
    |> filter_sent_mail()
  end

  @doc false
  def filter_sent_mail(items) when is_list(items) do
    items
    |> Enum.filter(&is_map/1)
    |> Enum.reject(fn item ->
      subject = item["subject"] || ""
      snippet = item["snippet"] || ""

      (subject == "" and snippet == "") or
        MailInteraction.sensitive_subject?(subject) or MailInteraction.sensitive_subject?(snippet)
    end)
    |> Enum.sort_by(&sent_mail_sort_key/1, :desc)
    |> Enum.uniq_by(&{&1["url"], &1["subject"], &1["to"]})
    |> Enum.take(@sent_mail_limit)
    |> bound_entries(@sent_mail_bytes)
  end

  defp sent_mail_sort_key(%{"sentAt" => ts}) when is_binary(ts) do
    case DateTime.from_iso8601(ts) do
      {:ok, dt, _} -> DateTime.to_unix(dt, :microsecond)
      _ -> 0
    end
  end

  defp sent_mail_sort_key(_item), do: 0

  # Bounded read of the Router's non-scoped semantic notes (`people.md`,
  # `glossary.md`) and newest daily episodes so the portrait captures active
  # products, projects, and rules even when Slack is not connected. Semantic
  # files read first with a reserved share so episodes never starve them.
  @semantic_memory_bytes 2_200

  defp memory_notes(agent, today \\ DateTime.to_date(SystemsClock.utc_now()))
       when is_binary(agent) do
    semantic_paths = ["/memory/semantic/people.md", "/memory/semantic/glossary.md"]

    episode_paths =
      agent
      |> AgentWorkspace.list("/memory/episodes/")
      |> Enum.filter(
        &CommaWeb.ProactiveResearch.fresh_episode_path?(&1, today, @memory_episode_days)
      )
      |> Enum.sort(:desc)
      |> Enum.take(@memory_episode_limit)

    {semantic_entries, semantic_left} =
      read_memory_budget(agent, semantic_paths, @semantic_memory_bytes, 1_100)

    episode_budget = @memory_bytes - (@semantic_memory_bytes - semantic_left)

    {episode_entries, _left} =
      read_memory_budget(agent, episode_paths, max(episode_budget, 0), 1_400)

    semantic_entries ++ episode_entries
  rescue
    _ -> []
  end

  defp read_memory_budget(agent, paths, max_bytes, per_file_bytes) do
    {kept, left} =
      Enum.reduce_while(paths, {[], max_bytes}, fn path, {acc, budget} ->
        if budget <= 128 or String.starts_with?(path, "/memory/scoped/") do
          {:halt, {acc, budget}}
        else
          case AgentWorkspace.read(agent, path) do
            {:ok, body} when is_binary(body) and body != "" ->
              if String.valid?(body) do
                text = String.trim(body)
                trimmed = slice_utf8(text, min(budget, per_file_bytes))

                if trimmed == "" do
                  {:cont, {acc, budget}}
                else
                  entry = %{"path" => path, "text" => trimmed}
                  used = byte_size(trimmed) + byte_size(path) + 32

                  if budget - used <= 128,
                    do: {:halt, {[entry | acc], 0}},
                    else: {:cont, {[entry | acc], budget - used}}
                end
              else
                {:cont, {acc, budget}}
              end

            _ ->
              {:cont, {acc, budget}}
          end
        end
      end)

    {Enum.reverse(kept), left}
  end

  # Bounded titles and brief notes of the owner's recent Comma Tasks and
  # connected station chats, using existing indexes with zero external API calls.
  @doc false
  def recent_tasks(group_id, owner_id, workspace) do
    since = SystemsClock.system_time(:millisecond) - @tasks_days * 86_400_000
    personal? = CommaWeb.ProactiveOwner.personal_workspace_owner?(workspace, owner_id)

    comma_tasks =
      case Conversations.list_group_conversations(group_id,
             kind: "agent_task",
             active_since: since,
             limit: 20
           ) do
        {:ok, %{"data" => rows}} when is_list(rows) ->
          for row <- rows,
              row["owner_user_id"] == owner_id or (personal? and is_nil(row["owner_user_id"])),
              title = clean_text(row["title"], 140),
              title != "" do
            %{
              "source" => "comma_task",
              "title" => title,
              "status" => row["status"]
            }
            |> Map.reject(fn {_k, v} -> v in [nil, ""] end)
          end

        _ ->
          []
      end

    station_rows =
      case CommaWeb.ProactiveOwner.owner_station_rows_result(group_id, owner_id, 20, workspace) do
        {:ok, rows} ->
          rows

        {:error, reason} ->
          Logger.warning(
            "member_portrait_station_rows_failed group_id=#{group_id} owner_id=#{owner_id} reason=#{inspect(reason)}"
          )

          []
      end

    station_tasks =
      station_rows
      |> Enum.flat_map(fn row ->
        title = clean_text(row.title, 140)
        note = clean_text(row.note, 180)

        if title == "" do
          []
        else
          [
            %{
              "source" => "station_task",
              "title" => title,
              "status" => row.status,
              "note" => note
            }
            |> Map.reject(fn {_k, v} -> v in [nil, ""] end)
          ]
        end
      end)

    (comma_tasks ++ station_tasks)
    |> Enum.uniq_by(&{&1["source"], &1["title"]})
    |> Enum.take(@tasks_limit)
    |> bound_entries(@tasks_bytes)
  rescue
    e ->
      Logger.warning(
        "member_portrait_recent_tasks_failed group_id=#{group_id} owner_id=#{owner_id} error=#{inspect(e.__struct__)}"
      )

      []
  end

  defp clean_text(text, max_chars) when is_binary(text) do
    text |> String.replace(~r/\s+/u, " ") |> String.trim() |> String.slice(0, max_chars)
  end

  defp clean_text(_other, _max_chars), do: ""

  defp bound_entries(entries, max_bytes) do
    entries
    |> Enum.reduce_while({[], max_bytes}, fn entry, {kept, budget} ->
      size = byte_size(Jason.encode!(entry))

      if size > budget,
        do: {:halt, {kept, budget}},
        else: {:cont, {[entry | kept], budget - size}}
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  defp slice_utf8(text, max_bytes), do: Comma.ProactiveText.slice_utf8(text, max_bytes)

  defp active_channels(own_messages) when is_list(own_messages) do
    own_messages
    |> Enum.reduce(%{}, fn
      %{"channel" => ch} = msg, acc when is_binary(ch) ->
        name = ch |> String.trim() |> String.trim_leading("#")

        if msg["source"] == "slack" and eligible_message?(msg) and
             Regex.match?(@slack_channel_name_re, name) do
          ts = own_message_ts(msg)

          Map.update(acc, name, {1, ts}, fn {count, max_ts} ->
            {count + 1, max(max_ts, ts)}
          end)
        else
          acc
        end

      _msg, acc ->
        acc
    end)
    |> Enum.sort_by(fn {name, {count, max_ts}} -> {-count, -max_ts, name} end)
    |> Enum.take(@active_channels_limit)
    |> Enum.map(fn {name, {count, _max_ts}} -> %{"channel" => "#" <> name, "count" => count} end)
  end

  defp active_channels(_own_messages), do: []

  defp direct_own_message?(%{"direct" => true}), do: true

  defp direct_own_message?(%{"channel" => ch}) when is_binary(ch) do
    ch |> String.trim() |> String.trim_leading("#") |> String.starts_with?("mpdm-")
  end

  defp direct_own_message?(_msg), do: false

  defp select_own_messages(own_messages, limit) when is_list(own_messages) and limit > 0 do
    indexed = Enum.with_index(own_messages)

    {kept_rev, overflow_rev, _dm_counts} =
      Enum.reduce(indexed, {[], [], %{}}, fn {msg, idx}, {kept, overflow, dm_counts} ->
        if direct_own_message?(msg) do
          ch_key = msg["channel"] || :direct
          seen_in_ch = Map.get(dm_counts, ch_key, 0)

          if seen_in_ch < @max_dm_messages_per_channel do
            {[{msg, idx} | kept], overflow, Map.put(dm_counts, ch_key, seen_in_ch + 1)}
          else
            {kept, [{msg, idx} | overflow], dm_counts}
          end
        else
          {[{msg, idx} | kept], overflow, dm_counts}
        end
      end)

    primary = kept_rev |> Enum.reverse() |> Enum.take(limit)
    remaining = limit - length(primary)

    backfill =
      if remaining > 0 do
        overflow_rev |> Enum.reverse() |> Enum.take(remaining)
      else
        []
      end

    (primary ++ backfill)
    |> Enum.sort_by(&elem(&1, 1))
    |> Enum.map(&elem(&1, 0))
  end

  defp select_own_messages(_own_messages, _limit), do: []

  @doc """
  The portrait input: the owner's own messages across Slack/Feishu/Lark (newest
  first, bounded), their own sent Gmail/Outlook mail (`sentMail`), pooled
  calendar meetings (`calendar`), their own work in other sources, recent
  filtered personal mail signals (`personalSignals`), recent Router memory notes
  and episodes (`memory`), recent Comma Tasks and connected station chats
  (`tasks`), the owner's own substantive Home messages (excluding agent
  reminders and skipped/dismissed question-card replies), the memory file's
  other lines (`facts`) and its portrait lines (`previous`), and the owner's
  handle.
  """
  def input(own_messages, home_messages, statements, handle, own_work \\ [], extra \\ %{}) do
    active_channels = active_channels(own_messages)

    # Check ambiguity before any size limit can remove the second message.
    {_, rejected} = message_evidence(own_messages)

    own =
      own_messages
      |> select_own_messages(@own_limit)
      |> Enum.map(fn msg ->
        cond do
          MapSet.member?(rejected, msg["permalink"]) ->
            Map.take(msg, ~w(source channel ts direct permalink))

          is_binary(msg["thread"]) and sensitive_content?(msg["thread"]) ->
            Map.delete(msg, "thread")

          true ->
            msg
        end
      end)
      |> Enum.reduce_while({[], @own_bytes}, fn message, {kept, budget} ->
        size = byte_size(Jason.encode!(message))

        if size > budget,
          do: {:halt, {kept, budget}},
          else: {:cont, {[message | kept], budget - size}}
      end)
      |> elem(0)
      |> Enum.reverse()

    {previous, facts} = Enum.split_with(statements || [], &portrait?/1)

    memory =
      extra
      |> Map.get("memory", [])
      |> List.wrap()
      |> Enum.filter(&is_map/1)
      |> bound_entries(@memory_bytes)

    tasks =
      extra
      |> Map.get("tasks", [])
      |> List.wrap()
      |> Enum.filter(&is_map/1)
      |> Enum.take(@tasks_limit)
      |> bound_entries(@tasks_bytes)

    personal =
      extra
      |> Map.get("personalSignals", [])
      |> List.wrap()
      |> Enum.filter(&is_map/1)
      |> Enum.take(@personal_signal_limit)
      |> bound_entries(@personal_signal_bytes)

    sent =
      extra
      |> Map.get("sentMail", [])
      |> List.wrap()
      |> Enum.filter(&is_map/1)
      |> Enum.take(@sent_mail_limit)
      |> bound_entries(@sent_mail_bytes)

    calendar =
      extra
      |> Map.get("calendar", [])
      |> List.wrap()
      |> Enum.filter(&is_map/1)
      |> Enum.take(@calendar_signal_limit)
      |> bound_entries(@calendar_signal_bytes)

    feedback =
      extra
      |> Map.get("feedbackSignals", [])
      |> List.wrap()
      |> Enum.filter(&is_map/1)
      |> Enum.take(@feedback_signal_limit)
      |> bound_entries(@feedback_signal_bytes)

    desktop_feedback =
      extra
      |> Map.get("desktopFeedback", [])
      |> filter_desktop_feedback()

    engagement = bound_delivery_engagement(Map.get(extra, "deliveryEngagement"))

    %{
      "member" => handle,
      "ownMessages" => own,
      "activeChannels" => active_channels,
      "sentMail" => sent,
      "calendar" => calendar,
      "ownWork" => Enum.take(own_work, @own_work_limit),
      "personalSignals" => personal,
      "feedbackSignals" => feedback,
      "desktopFeedback" => desktop_feedback,
      "deliveryEngagement" => engagement,
      "memory" => memory,
      "tasks" => tasks,
      "conversation" => member_home_conversation(home_messages),
      "facts" => Enum.map(facts, & &1["text"]),
      "previous" =>
        previous
        |> entries()
        |> Enum.filter(&portrait_line/1)
        |> Enum.map(&Map.take(&1, ~w(kind text seen watch source)))
    }
    |> Map.reject(fn {_key, value} -> value in [nil, [], %{}] end)
  end

  defp bound_delivery_engagement(%{} = engagement) when map_size(engagement) > 0 do
    buckets =
      engagement
      |> Map.get("buckets", [])
      |> List.wrap()
      |> Enum.filter(&is_map/1)
      |> Enum.take(@delivery_engagement_limit)
      |> bound_entries(@delivery_engagement_bytes)

    otp =
      case Map.get(engagement, "otp") do
        %{"sent" => sent, "copied" => copied}
        when is_integer(sent) and sent > 0 and is_integer(copied) and copied >= 0 ->
          %{"sent" => sent, "copied" => copied}

        _ ->
          nil
      end

    %{}
    |> then(&if(buckets != [], do: Map.put(&1, "buckets", buckets), else: &1))
    |> then(&if(is_map(otp), do: Map.put(&1, "otp", otp), else: &1))
  end

  defp bound_delivery_engagement(_other), do: %{}

  @doc """
  Computes 14-day automatic notification delivery and strong-engagement counts
  from local Home state (zero extra DB queries or provider reads).

  Verification codes (`pool == "code"` or `assessment["code"] == true`) are
  tracked separately under `"otp" => %{"sent" => n, "copied" => m}` and never
  enter regular noise buckets. Regular automatic notifications aggregate by
  `feedback_bucket/2` with `sent`, `engaged`, `dismissed`, and `unengaged`
  (`>= 48h` active without any strong positive interaction, excluding hard-
  protected items).
  """
  def delivery_engagement(
        profile,
        pool_items,
        mail_interactions,
        interaction_receipts,
        home_messages,
        now_ms,
        opts \\ []
      )

  def delivery_engagement(
        profile,
        pool_items,
        mail_interactions,
        interaction_receipts,
        home_messages,
        now_ms,
        opts
      )
      when is_list(pool_items) and is_map(mail_interactions) and is_list(interaction_receipts) and
             is_list(home_messages) and is_integer(now_ms) and is_list(opts) do
    owner_id = profile_owner_id(profile)
    scoped_interactions = scope_interactions_for_owner(mail_interactions, owner_id)
    pool_by_url = pool_items_by_url(pool_items)
    cutoff = now_ms - @engagement_window_ms

    replied_home_ids =
      home_messages
      |> effective_home_messages(opts)
      |> owner_replied_home_ids(owner_id)

    covered_home_ids = Keyword.get(opts, :covered_home_ids)
    receipt_index = index_interaction_receipts(interaction_receipts, cutoff)

    {bucket_acc, otp_sent, otp_copied} =
      Enum.reduce(scoped_interactions, {%{}, 0, 0}, fn {_entry_key, entry},
                                                       {acc, o_sent, o_cop} ->
        delivered_at = delivered_at_ms(entry)

        cond do
          not confirmed_automatic_delivery?(entry, cutoff, now_ms) ->
            {acc, o_sent, o_cop}

          otp_interaction?(entry) ->
            copied? = otp_engaged?(entry, receipt_index)
            {acc, o_sent + 1, o_cop + if(copied?, do: 1, else: 0)}

          feedback_eligible_interaction?(entry) ->
            case feedback_bucket(entry, pool_by_url) do
              bucket when is_binary(bucket) and bucket != "" ->
                dismissed? = dismissed_interaction?(entry)

                engaged? =
                  regular_interaction_engaged?(
                    entry,
                    dismissed?,
                    receipt_index,
                    replied_home_ids
                  )

                unengaged_48h? =
                  has_home_message_id?(entry) and
                    covered_home_message?(entry["home_message_id"], covered_home_ids) and
                    not hard_protected_interaction?(entry) and
                    entry["state"] == "active" and
                    now_ms - delivered_at >= @ignored_automatic_ms and
                    not engaged?

                channel = format_feedback_channel(entry["channel"])

                next_acc =
                  Map.update(
                    acc,
                    bucket,
                    %{
                      bucket: bucket,
                      channel: channel,
                      sent: 1,
                      engaged: if(engaged?, do: 1, else: 0),
                      dismissed: if(dismissed?, do: 1, else: 0),
                      unengaged: if(unengaged_48h?, do: 1, else: 0),
                      newest: delivered_at
                    },
                    fn prev ->
                      %{
                        prev
                        | channel: prev.channel || channel,
                          sent: prev.sent + 1,
                          engaged: prev.engaged + if(engaged?, do: 1, else: 0),
                          dismissed: prev.dismissed + if(dismissed?, do: 1, else: 0),
                          unengaged: prev.unengaged + if(unengaged_48h?, do: 1, else: 0),
                          newest: max(prev.newest, delivered_at)
                      }
                    end
                  )

                {next_acc, o_sent, o_cop}

              _ ->
                {acc, o_sent, o_cop}
            end

          true ->
            {acc, o_sent, o_cop}
        end
      end)

    buckets =
      bucket_acc
      |> Map.values()
      |> Enum.sort_by(fn row -> {-row.unengaged, -row.sent, -row.newest, row.bucket} end)
      |> Enum.map(fn row ->
        %{
          "bucket" => row.bucket,
          "channel" => row.channel,
          "sent" => row.sent,
          "engaged" => row.engaged,
          "dismissed" => row.dismissed,
          "unengaged" => row.unengaged
        }
        |> Map.reject(fn {_k, v} -> is_nil(v) or v == "" end)
      end)
      |> Enum.take(@delivery_engagement_limit)
      |> bound_entries(@delivery_engagement_bytes)

    %{}
    |> then(&if(buckets != [], do: Map.put(&1, "buckets", buckets), else: &1))
    |> then(
      &if(otp_sent > 0,
        do: Map.put(&1, "otp", %{"sent" => otp_sent, "copied" => otp_copied}),
        else: &1
      )
    )
  end

  def delivery_engagement(
        _profile,
        _pool_items,
        _mail_interactions,
        _interaction_receipts,
        _home_messages,
        _now_ms,
        _opts
      ),
      do: %{}

  @doc """
  Returns at most one uncovered borderline noise bucket from the past 14 days
  for a lightweight morning-brief check-in: `sent >= 3`, `unengaged >= 3`,
  `engaged == 0`, excluding OTP, hard-protected human/DM/named/irreversible/due
  items, buckets already covered by `scope_rules` (or active prompt cooldown),
  and buckets already asked in a Home morning brief within the last 30 days.
  """
  def borderline_noise_candidates(
        conversation,
        owner_id,
        pool_items,
        home_messages,
        now_ms,
        opts \\ []
      )

  def borderline_noise_candidates(
        conversation,
        owner_id,
        pool_items,
        home_messages,
        now_ms,
        opts
      )
      when is_map(conversation) and is_binary(owner_id) and owner_id != "" and
             is_list(pool_items) and is_list(home_messages) and is_integer(now_ms) and
             is_list(opts) do
    enabled_set =
      case Keyword.get(opts, :enabled_source_ids) do
        %MapSet{} = set -> set
        ids when is_list(ids) -> MapSet.new(ids)
        _ -> nil
      end

    recent_reflection_messages =
      opts
      |> Keyword.get(:recent_reflection_messages, [])
      |> List.wrap()

    scoped_interactions =
      conversation
      |> MailInteraction.entries()
      |> scope_interactions_for_owner(owner_id)

    receipts = MailInteraction.interaction_receipts(conversation, owner_id, now_ms)
    scope_rules = MailInteraction.scope_rules(conversation, owner_id)

    recently_asked =
      recently_reflected_buckets(recent_reflection_messages ++ home_messages, owner_id, now_ms)

    pool_by_url = pool_items_by_url(pool_items)
    cutoff = now_ms - @engagement_window_ms

    replied_home_ids =
      home_messages
      |> effective_home_messages(opts)
      |> owner_replied_home_ids(owner_id)

    covered_home_ids = Keyword.get(opts, :covered_home_ids)
    receipt_index = index_interaction_receipts(receipts, cutoff)

    scoped_interactions
    |> Enum.reduce(%{}, fn {_entry_key, entry}, acc ->
      delivered_at = delivered_at_ms(entry)
      source_id = is_map(entry) && entry["account_id"]

      source_allowed? =
        is_nil(enabled_set) or (is_binary(source_id) and MapSet.member?(enabled_set, source_id))

      if confirmed_automatic_delivery?(entry, cutoff, now_ms) and
           source_allowed? and
           not otp_interaction?(entry) do
        bucket = feedback_bucket(entry, pool_by_url)
        scope_key = canonical_entry_scope_key(entry, pool_by_url)

        if is_binary(bucket) and bucket != "" do
          group_key = {source_id, scope_key || bucket}

          hard_protected? =
            hard_protected_interaction?(entry) or
              MailInteraction.sensitive_subject?(entry["subject"])

          dismissed? = dismissed_interaction?(entry)

          engaged? =
            regular_interaction_engaged?(
              entry,
              dismissed?,
              receipt_index,
              replied_home_ids
            )

          unengaged_48h? =
            has_home_message_id?(entry) and
              covered_home_message?(entry["home_message_id"], covered_home_ids) and
              not hard_protected? and
              entry["state"] == "active" and
              now_ms - delivered_at >= @ignored_automatic_ms and
              not engaged?

          raw_label =
            get_in(entry, ["scope", "label"]) ||
              format_feedback_channel(entry["channel"]) ||
              raw_bucket_label(bucket)

          Map.update(
            acc,
            group_key,
            %{
              bucket: bucket,
              scope_key: scope_key,
              raw_label: raw_label,
              sent: 1,
              engaged: if(engaged?, do: 1, else: 0),
              unengaged: if(unengaged_48h?, do: 1, else: 0),
              newest: delivered_at,
              hard_protected?: hard_protected?,
              source_ids:
                if(is_binary(source_id) and source_id != "",
                  do: MapSet.new([source_id]),
                  else: MapSet.new()
                )
            },
            fn prev ->
              %{
                prev
                | sent: prev.sent + 1,
                  engaged: prev.engaged + if(engaged?, do: 1, else: 0),
                  unengaged: prev.unengaged + if(unengaged_48h?, do: 1, else: 0),
                  newest: max(prev.newest, delivered_at),
                  hard_protected?: prev.hard_protected? or hard_protected?,
                  raw_label: prev.raw_label || raw_label,
                  source_ids:
                    if(is_binary(source_id) and source_id != "",
                      do: MapSet.put(prev.source_ids, source_id),
                      else: prev.source_ids
                    )
              }
            end
          )
        else
          acc
        end
      else
        acc
      end
    end)
    |> Map.values()
    |> Enum.flat_map(fn row ->
      canonical_key = row.scope_key || row.bucket
      dedupe_token = reflection_dedupe_token(canonical_key)
      label = clean_reflection_label(row.raw_label)

      if not row.hard_protected? and
           row.sent >= @borderline_noise_min and
           row.unengaged >= @borderline_noise_min and
           row.engaged == 0 and
           is_binary(label) and
           not covered_by_scope_rules?(row.bucket, row.scope_key, scope_rules, now_ms) and
           not MapSet.member?(recently_asked, dedupe_token) and
           not MapSet.member?(recently_asked, String.downcase(canonical_key)) and
           not MapSet.member?(recently_asked, String.downcase(row.bucket)) do
        [
          %{
            bucket: dedupe_token,
            label: label,
            sent: row.sent,
            unengaged: row.unengaged,
            newest: row.newest,
            source_ids: row.source_ids |> MapSet.to_list() |> Enum.sort()
          }
        ]
      else
        []
      end
    end)
    |> Enum.sort_by(fn row -> {-row.unengaged, -row.sent, -row.newest, row.bucket} end)
    |> Enum.take(1)
    |> Enum.map(&Map.delete(&1, :newest))
  end

  def borderline_noise_candidates(
        _conversation,
        _owner_id,
        _pool_items,
        _home_messages,
        _now_ms,
        _opts
      ),
      do: []

  @doc """
  Bounded negative feedback patterns derived from local state (zero provider
  reads): explicit Routine dismissals matching current pool items, explicitly
  dismissed Home proactive question cards, recurring (`>= 2`) Router `quiet`
  overrides, and recurring long-ignored (`>= 48h`) automatic reminders
  (excluding OTP, irreversible, dated-deadline, `named`, and direct human items;
  requiring high-frequency zero-engagement `unengaged >= 4` and `engaged == 0`
  for `authored`/`assigned`/`review_requested`/`account` buckets, and bucketing
  webmail by resolved sender rather than host). May ground `exclusion` or
  `preference` portrait entries only.
  """
  def feedback_signals(profile, pool_items, mail_interactions, home_messages, now_ms, opts \\ [])

  def feedback_signals(profile, pool_items, mail_interactions, home_messages, now_ms, opts)
      when is_list(pool_items) and is_map(mail_interactions) and is_list(home_messages) and
             is_integer(now_ms) and is_list(opts) do
    owner_id = profile_owner_id(profile)
    scoped_interactions = scope_interactions_for_owner(mail_interactions, owner_id)
    interaction_receipts = Keyword.get(opts, :interaction_receipts, [])

    dismissed = dismissed_pool_signals(profile, pool_items)
    receipts = MailInteraction.card_feedback(opts[:conversation], owner_id, now_ms)

    dismissed_cards =
      dismissed_card_signals(owner_id, scoped_interactions, home_messages, receipts)

    recurring =
      recurring_interaction_signals(
        scoped_interactions,
        pool_items,
        home_messages,
        interaction_receipts,
        owner_id,
        now_ms,
        opts
      )

    (dismissed ++ dismissed_cards ++ recurring)
    |> Enum.uniq()
    |> Enum.take(@feedback_signal_limit)
    |> bound_entries(@feedback_signal_bytes)
  end

  def feedback_signals(_profile, _pool_items, _mail_interactions, _home_messages, _now_ms, _opts),
    do: []

  @doc false
  def feedback_noise_threshold_bp, do: @feedback_noise_threshold_bp

  @doc false
  def feedback_noise_request(signal) when is_map(signal) do
    %{
      "state" => Map.take(signal, ~w(signal bucket channel count sent engaged samples)),
      "questions" => %{
        "category" => %{
          "type" => "choice",
          "instructions" =>
            "These automatic notifications from one recurring source/channel were repeatedly left unanswered in Comma Home. Silence in Comma Home does not by itself mean the source is unwanted—users frequently handle real work directly in GitHub, Slack, or email. Classify as automated_noise ONLY when the samples themselves are unmistakably low-value automated/marketing/social churn safe to offer muting into preferences; otherwise classify as legitimate_or_protected.",
          "criteria" => %{
            "automated_noise" =>
              "Recurring automated bot summaries, shared-group/distribution-list monitoring alerts (such as [ALERT]/[P0-P3]/Google Cloud Alerting/CI run-failed notices not owned by this member), green deploy pings, marketing newsletters, retail promotions, bulk ticket-bot churn, or casual social/lunch channels",
            "legitimate_or_protected" =>
              "Direct human messages/DMs, colleague PR/work requests, personal account security/login/fraud alerts, personal billing/domain/suspension warnings, travel/medical/tax/school/real-estate obligations, or anything uncertain"
          }
        }
      }
    }
  end

  @doc false
  def filter_feedback_signals_with_jev(signals, ctx) when is_list(signals) and is_map(ctx) do
    # Router `quiet` overrides reflect post-screening staleness/dedup rather than
    # user dislike (the user never saw the alert) and must never feed back into
    # permanent portrait exclusions.
    signals = Enum.reject(signals, &(&1["signal"] == "router_quiet"))

    {needs_jev, explicit} =
      Enum.split_with(signals, &(&1["signal"] == "ignored_automatic"))

    verified =
      needs_jev
      |> Enum.take(@feedback_jev_limit)
      |> Enum.filter(&jev_confirms_automated_noise?(&1, ctx))

    explicit ++ verified
  end

  def filter_feedback_signals_with_jev(signals, _ctx) when is_list(signals) do
    Enum.reject(signals, &(&1["signal"] in ~w(ignored_automatic router_quiet)))
  end

  defp jev_confirms_automated_noise?(signal, ctx) do
    deadline = SystemsClock.monotonic_time(:millisecond) + 2_500

    case SalixAgent.Decide.system_call(feedback_noise_request(signal), ctx,
           entrypoint: "portrait_feedback_gate",
           admission_deadline: deadline,
           settlement: "record"
         ) do
      {:ok, answer} ->
        noise_bp =
          get_in(answer, ["answers", "category", "probabilities_bp", "automated_noise"]) || 0

        is_integer(noise_bp) and noise_bp >= @feedback_noise_threshold_bp

      {:error, _reason} ->
        false
    end
  end

  defp dismissed_pool_signals(%RecommendationProfile{} = profile, pool_items) do
    for item <- pool_items,
        is_binary(item.source_id) and is_binary(item.url),
        Comma.Recommendations.dismissed_as_negative?(profile, item.source_id, item.url),
        raw_title = item.title || "",
        title = clean_text(raw_title, 120),
        title != "",
        not MailInteraction.sensitive_subject?(raw_title) do
      app =
        if is_binary(item.app) and String.trim(item.app) != "",
          do: item.app,
          else: item.toolkit

      channel =
        item.facts
        |> then(&if(is_map(&1), do: &1["channelName"], else: nil))
        |> format_feedback_channel()

      %{
        "signal" => "dismissed",
        "app" => app,
        "title" => title,
        "channel" => channel,
        "relationship" => item.relationship,
        "url" => item.url
      }
      |> Map.reject(fn {_k, v} -> v in [nil, ""] end)
    end
    |> Enum.take(6)
  end

  defp dismissed_pool_signals(_profile, _pool_items), do: []

  defp dismissed_card_signals(nil, _mail_interactions, _home_messages, _receipts), do: []

  defp dismissed_card_signals(owner_id, mail_interactions, home_messages, receipts)
       when is_binary(owner_id) and owner_id != "" do
    retained = Enum.flat_map(receipts, &dismissed_card_signal_entry/1)

    persisted =
      mail_interactions
      |> Map.drop(Enum.map(receipts, & &1["key"]))
      |> Map.values()
      |> Enum.filter(fn entry ->
        entry["owner_id"] == owner_id and
          feedback_eligible_interaction?(entry) and
          entry["state"] == "handled" and
          MailInteraction.dismissed_resolution?(entry["resolution"])
      end)
      |> Enum.sort_by(&(&1["changed_at"] || 0), :desc)
      |> Enum.flat_map(&dismissed_card_signal_entry/1)

    by_home_id =
      for entry <- Map.values(mail_interactions),
          entry["owner_id"] == owner_id,
          feedback_eligible_interaction?(entry),
          is_binary(entry["home_message_id"]) and entry["home_message_id"] != "",
          into: %{},
          do: {entry["home_message_id"], entry}

    from_transcript =
      if map_size(by_home_id) == 0 do
        []
      else
        question_meta = question_meta_by_msg_id(home_messages)

        Enum.flat_map(home_messages, fn msg ->
          if trusted_owner_home_answer?(msg, owner_id) and
               dismissed_card_reply?(msg, question_meta) do
            answer = SalixIM.ConversationQuestion.answer_block(msg["content"])

            target_id =
              (is_map(answer) and answer["question_message_id"]) ||
                msg["reply_to_message_id"] ||
                get_in(msg, ["metadata", "reply_to_message_id"])

            case by_home_id[target_id] do
              %{} = entry -> dismissed_card_signal_entry(entry)
              _ -> []
            end
          else
            []
          end
        end)
      end

    (retained ++ persisted ++ from_transcript)
    |> Enum.uniq_by(&{&1["url"], &1["subject"]})
    |> Enum.take(4)
  end

  defp trusted_owner_home_answer?(msg, owner_id) do
    substantive_member_home_message?(msg) and
      msg["owner_comma_interaction_v1"] == true and
      is_binary(msg["user_id"]) and msg["user_id"] == owner_id and
      get_in(msg, ["metadata", "restricted_session"]) != true
  end

  defp dismissed_card_signal_entry(entry) do
    with false <- MailInteraction.sensitive_subject?(entry["subject"]),
         subject when subject != "" <- clean_text(entry["subject"], 120) do
      [
        %{
          "signal" => "dismissed_card",
          "subject" => subject,
          "channel" => format_feedback_channel(entry["channel"]),
          "url" => entry["source_url"]
        }
        |> Map.reject(fn {_k, v} -> v in [nil, ""] end)
      ]
    else
      _ -> []
    end
  end

  defp recurring_interaction_signals(
         mail_interactions,
         pool_items,
         home_messages,
         interaction_receipts,
         owner_id,
         now_ms,
         opts
       ) do
    pool_by_url = pool_items_by_url(pool_items)
    cutoff = now_ms - @engagement_window_ms

    replied_home_ids =
      home_messages
      |> effective_home_messages(opts)
      |> owner_replied_home_ids(owner_id)

    covered_home_ids = Keyword.get(opts, :covered_home_ids)
    receipt_index = index_interaction_receipts(interaction_receipts, cutoff)

    bucket_engagement =
      Enum.reduce(mail_interactions, %{}, fn {_entry_key, entry}, acc ->
        if feedback_eligible_interaction?(entry) and
             confirmed_automatic_delivery?(entry, cutoff, now_ms) do
          case feedback_bucket(entry, pool_by_url) do
            bucket when is_binary(bucket) and bucket != "" ->
              dismissed? = dismissed_interaction?(entry)

              engaged? =
                regular_interaction_engaged?(
                  entry,
                  dismissed?,
                  receipt_index,
                  replied_home_ids
                )

              Map.update(
                acc,
                bucket,
                %{sent: 1, engaged: if(engaged?, do: 1, else: 0)},
                fn prev ->
                  %{
                    sent: prev.sent + 1,
                    engaged: prev.engaged + if(engaged?, do: 1, else: 0)
                  }
                end
              )

            _ ->
              acc
          end
        else
          acc
        end
      end)

    mail_interactions
    |> Enum.flat_map(fn {_entry_key, entry} ->
      with true <- feedback_eligible_interaction?(entry),
           signal when is_binary(signal) <-
             classify_negative_interaction(
               entry,
               receipt_index,
               replied_home_ids,
               now_ms,
               cutoff,
               covered_home_ids
             ),
           false <- MailInteraction.sensitive_subject?(entry["subject"]),
           subject when subject != "" <- clean_text(entry["subject"], 100),
           bucket when is_binary(bucket) and bucket != "" <- feedback_bucket(entry, pool_by_url) do
        link = get_in(entry, ["assessment", "link"])

        [
          %{
            signal: signal,
            bucket: bucket,
            channel: format_feedback_channel(entry["channel"]),
            subject: subject,
            at: delivered_at_ms(entry) || entry["changed_at"] || 0,
            soft_protected?: link in @soft_protected_links
          }
        ]
      else
        _ -> []
      end
    end)
    |> Enum.group_by(fn row -> {row.signal, row.bucket} end)
    |> Enum.flat_map(fn {{signal, bucket}, rows} ->
      if signal == "ignored_automatic" do
        stats = Map.get(bucket_engagement, bucket, %{sent: length(rows), engaged: 0})
        allow_soft? = stats.engaged == 0 and length(rows) >= @high_freq_zero_engagement_min
        eligible_rows = if allow_soft?, do: rows, else: Enum.reject(rows, & &1.soft_protected?)
        min_needed = if allow_soft?, do: @high_freq_zero_engagement_min, else: @ignored_repeat_min

        if length(eligible_rows) >= min_needed,
          do: [{{signal, bucket}, eligible_rows}],
          else: []
      else
        if length(rows) >= @feedback_repeat_min,
          do: [{{signal, bucket}, rows}],
          else: []
      end
    end)
    |> Enum.sort_by(
      fn {_key, rows} ->
        newest = rows |> Enum.map(& &1.at) |> Enum.max(fn -> 0 end)
        {length(rows), newest}
      end,
      :desc
    )
    |> Enum.map(fn {{signal, bucket}, rows} ->
      channel = Enum.find_value(rows, & &1.channel)

      samples =
        rows
        |> Enum.sort_by(& &1.at, :desc)
        |> Enum.map(& &1.subject)
        |> Enum.uniq()
        |> Enum.take(3)

      base = %{
        "signal" => signal,
        "bucket" => bucket,
        "channel" => channel,
        "count" => length(rows),
        "samples" => samples
      }

      base =
        if signal == "ignored_automatic" do
          stats = Map.get(bucket_engagement, bucket, %{sent: length(rows), engaged: 0})

          base
          |> Map.put("sent", stats.sent)
          |> Map.put("engaged", stats.engaged)
        else
          base
        end

      Map.reject(base, fn {_k, v} -> v in [nil, "", []] end)
    end)
  end

  defp delivered_at_ms(entry) when is_map(entry) do
    get_in(entry, ["decision", "decided_at"]) || entry["changed_at"]
  end

  defp delivered_at_ms(_entry), do: nil

  defp profile_owner_id(%RecommendationProfile{user_id: uid})
       when is_binary(uid) and uid != "",
       do: uid

  defp profile_owner_id(_profile), do: nil

  defp scope_interactions_for_owner(mail_interactions, owner_id)
       when is_binary(owner_id) and owner_id != "" do
    Map.filter(mail_interactions, fn {_k, v} -> is_map(v) and v["owner_id"] == owner_id end)
  end

  defp scope_interactions_for_owner(mail_interactions, _owner_id), do: mail_interactions

  defp pool_items_by_url(pool_items) do
    Enum.reduce(pool_items, %{}, fn item, acc ->
      if is_binary(item.url) and item.url != "" do
        acc
        |> Map.put({item.source_id, item.url}, item)
        |> Map.put_new(item.url, item)
      else
        acc
      end
    end)
  end

  defp lookup_pool_item(pool_by_url, entry) do
    url = entry["source_url"]
    source_id = entry["account_id"]

    cond do
      not is_binary(url) or url == "" ->
        nil

      is_binary(source_id) and source_id != "" ->
        Map.get(pool_by_url, {source_id, url})

      true ->
        Map.get(pool_by_url, url)
    end
  end

  defp confirmed_automatic_delivery?(entry, cutoff, now_ms) when is_map(entry) do
    delivered_at = delivered_at_ms(entry)

    entry["automatic"] == true and
      is_nil(entry["pending"]) and
      entry["account_id"] not in @agent_feedback_accounts and
      entry["state"] != "quiet" and
      get_in(entry, ["decision", "decision"]) == "notify" and
      is_integer(delivered_at) and delivered_at >= cutoff and delivered_at <= now_ms
  end

  defp confirmed_automatic_delivery?(_entry, _cutoff, _now_ms), do: false

  defp has_home_message_id?(entry) when is_map(entry) do
    is_binary(entry["home_message_id"]) and String.trim(entry["home_message_id"]) != ""
  end

  defp covered_home_message?(_home_id, nil), do: true

  defp covered_home_message?(home_id, %MapSet{} = covered_home_ids) when is_binary(home_id) do
    MapSet.member?(covered_home_ids, String.trim(home_id))
  end

  defp covered_home_message?(_home_id, _covered_home_ids), do: false

  defp effective_home_messages(home_messages, opts) do
    extra = opts |> Keyword.get(:extra_home_messages, []) |> List.wrap()

    if extra == [] do
      home_messages
    else
      (home_messages ++ extra)
      |> Enum.uniq_by(fn
        %{} = msg -> msg["message_id"] || msg["id"] || make_ref()
        other -> other
      end)
    end
  end

  defp portrait_reply_lookup_opts(group_id, home, owner_id, mail_interactions, now_ms) do
    cutoff = now_ms - @engagement_window_ms

    target_ids =
      mail_interactions
      |> scope_interactions_for_owner(owner_id)
      |> Enum.flat_map(fn {_k, entry} ->
        if confirmed_automatic_delivery?(entry, cutoff, now_ms) and has_home_message_id?(entry) do
          [String.trim(entry["home_message_id"])]
        else
          []
        end
      end)
      |> Enum.uniq()

    if target_ids == [] do
      [covered_home_ids: MapSet.new()]
    else
      pg_scope = SalixIM.ConversationPGStore.new(group_id, home)

      case SalixIM.ConversationPGStore.reply_window_for_targets(pg_scope, target_ids) do
        {:ok, %{messages: messages, covered_target_ids: %MapSet{} = covered_ids}} ->
          [extra_home_messages: messages, covered_home_ids: covered_ids]

        _ ->
          [covered_home_ids: MapSet.new()]
      end
    end
  rescue
    _ ->
      [covered_home_ids: MapSet.new()]
  end

  defp otp_interaction?(entry) when is_map(entry) do
    entry["pool"] == "code" or get_in(entry, ["assessment", "code"]) == true
  end

  defp dismissed_interaction?(entry) when is_map(entry) do
    entry["state"] == "handled" and MailInteraction.dismissed_resolution?(entry["resolution"])
  end

  defp index_interaction_receipts(receipts, cutoff) when is_list(receipts) do
    Enum.reduce(
      receipts,
      %{copied: %{}, link_opened: %{}},
      fn
        %{"action" => action, "message_id" => msg_id, "first_at" => first_at} = receipt, acc
        when is_binary(msg_id) and msg_id != "" and is_integer(first_at) and first_at >= cutoff ->
          pool = receipt["pool"]

          case action do
            "copied" ->
              Map.update!(acc, :copied, &put_receipt_pool(&1, msg_id, pool))

            "link_opened" ->
              Map.update!(acc, :link_opened, &put_receipt_pool(&1, msg_id, pool))

            _ ->
              acc
          end

        _other, acc ->
          acc
      end
    )
  end

  defp put_receipt_pool(map, msg_id, pool) do
    norm_pool = if is_binary(pool) and String.trim(pool) != "", do: String.trim(pool), else: nil
    Map.update(map, msg_id, MapSet.new([norm_pool]), &MapSet.put(&1, norm_pool))
  end

  defp receipt_matches_message?(receipt_map, home_id, entry_pool)
       when is_binary(home_id) and home_id != "" do
    case Map.get(receipt_map, home_id) do
      %MapSet{} = pools ->
        MapSet.member?(pools, nil) or
          is_nil(entry_pool) or
          entry_pool == "" or
          MapSet.member?(pools, entry_pool)

      _ ->
        false
    end
  end

  defp receipt_matches_message?(_receipt_map, _home_id, _entry_pool), do: false

  defp owner_replied_home_ids(home_messages, owner_id) when is_list(home_messages) do
    question_meta = question_meta_by_msg_id(home_messages)

    Enum.reduce(home_messages, MapSet.new(), fn msg, acc ->
      owner_ok? =
        if is_binary(owner_id) and owner_id != "" do
          msg["user_id"] == owner_id
        else
          true
        end

      if substantive_member_home_message?(msg) and owner_ok? and
           not non_substantive_card_reply?(msg, question_meta) do
        answer = SalixIM.ConversationQuestion.answer_block(msg["content"])

        target_id =
          (is_map(answer) and answer["question_message_id"]) ||
            msg["reply_to_message_id"] ||
            get_in(msg, ["metadata", "reply_to_message_id"])

        if is_binary(target_id) and target_id != "",
          do: MapSet.put(acc, target_id),
          else: acc
      else
        acc
      end
    end)
  end

  defp otp_engaged?(entry, receipt_index) do
    home_id = entry["home_message_id"]
    pool = entry["pool"] || "code"
    receipt_matches_message?(receipt_index.copied, home_id, pool)
  end

  defp regular_interaction_engaged?(entry, dismissed?, receipt_index, replied_home_ids) do
    home_id = entry["home_message_id"]

    (entry["state"] == "handled" and not dismissed?) or
      not is_nil(entry["task_id"]) or
      not is_nil(entry["schedule_id"]) or
      (is_binary(home_id) and home_id != "" and
         (MapSet.member?(replied_home_ids, home_id) or
            receipt_matches_message?(receipt_index.link_opened, home_id, entry["pool"])))
  end

  defp hard_protected_interaction?(entry) when is_map(entry) do
    assessment = entry["assessment"] || %{}
    has_due? = is_binary(assessment["due"]) and String.trim(assessment["due"]) != ""
    url = entry["source_url"]

    otp_interaction?(entry) or
      assessment["reversible"] == false or
      assessment["link"] == "named" or
      has_due? or
      entry["direct_message"] == true or
      direct_human_channel?(entry["channel"]) or
      (is_binary(url) and Regex.match?(@slack_dm_url_re, url))
  end

  defp canonical_entry_scope_key(entry, pool_by_url) do
    key = SalixIM.ProactiveScope.key_from_entry(entry) || entry_scope_key(entry, pool_by_url)
    if SalixIM.ProactiveScope.valid_key?(key), do: key, else: nil
  end

  defp entry_scope_key(entry, pool_by_url) do
    pool_item = lookup_pool_item(pool_by_url, entry)

    facts =
      if pool_item && is_map(pool_item.facts),
        do: pool_item.facts,
        else: %{}

    facts =
      if is_binary(entry["channel"]) and entry["channel"] != "" and is_nil(facts["channelName"]),
        do: Map.put(facts, "channelName", entry["channel"]),
        else: facts

    facts =
      if is_binary(entry["sender"]) and entry["sender"] != "" and is_nil(facts["from"]),
        do: Map.put(facts, "from", entry["sender"]),
        else: facts

    SalixIM.ProactiveScope.key_from_item(%{
      "url" => entry["source_url"],
      "facts" => facts,
      "toolkit" => pool_item && pool_item.toolkit
    })
  end

  defp covered_by_scope_rules?(bucket, scope_key, scope_rules, now_ms) when is_map(scope_rules) do
    active_rules =
      Enum.filter(scope_rules, fn {_key, rule} ->
        is_map(rule) and
          (rule["mode"] in ~w(muted brief_only keep) or
             (is_integer(rule["prompted_until_ms"]) and rule["prompted_until_ms"] > now_ms))
      end)

    covered_keys = MapSet.new(active_rules, fn {key, _rule} -> String.downcase(key) end)

    if is_binary(scope_key) and scope_key != "" do
      MapSet.member?(covered_keys, String.downcase(scope_key))
    else
      covered_labels =
        for {_key, rule} <- active_rules,
            label = rule["label"],
            is_binary(label) and String.trim(label) != "",
            into: MapSet.new() do
          label |> String.trim() |> String.downcase()
        end

      direct_key =
        case bucket do
          "repo:" <> repo -> "github_repo:" <> String.downcase(repo)
          "sender:" <> email -> "mail_sender:" <> String.downcase(email)
          "#" <> _ -> nil
          host -> "site_host:" <> String.downcase(host)
        end

      down_bucket = String.downcase(bucket)

      (is_binary(direct_key) and MapSet.member?(covered_keys, direct_key)) or
        MapSet.member?(covered_labels, down_bucket) or
        (String.starts_with?(down_bucket, "#") and
           MapSet.member?(covered_labels, String.trim_leading(down_bucket, "#")))
    end
  end

  defp recently_reflected_buckets(home_messages, owner_id, now_ms) when is_list(home_messages) do
    cutoff = now_ms - @reflection_cooldown_ms

    Enum.reduce(home_messages, MapSet.new(), fn msg, acc ->
      meta = is_map(msg) && msg["metadata"]
      msg_owner = is_map(meta) && meta["proactive_owner"]

      owner_ok? =
        is_nil(owner_id) or is_nil(msg_owner) or msg_owner == owner_id

      if is_map(msg) and msg["actor_type"] == "agent" and
           is_map(meta) and meta["proactive_morning_brief"] == true and owner_ok? do
        ts_ms = home_message_timestamp_ms(msg, meta, now_ms)

        if is_nil(ts_ms) or ts_ms >= cutoff do
          [
            meta["proactive_reflection_bucket"],
            get_in(meta, ["proactive_router_context", "reflection_checkin", "bucket"])
          ]
          |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
          |> Enum.reduce(acc, fn b, set ->
            MapSet.put(set, b |> String.trim() |> String.downcase())
          end)
        else
          acc
        end
      else
        acc
      end
    end)
  end

  defp home_message_timestamp_ms(msg, meta, now_ms) do
    parse_ts(msg["created_at"], now_ms) ||
      parse_ts(msg["inserted_at"], now_ms) ||
      parse_brief_date_ms(is_map(meta) && meta["proactive_brief_date"])
  end

  defp parse_ts(ts, now_ms) when is_integer(ts) and ts > 0 do
    if ts < 10_000_000_000 and now_ms >= 100_000_000_000, do: ts * 1000, else: ts
  end

  defp parse_ts(ts, _now_ms) when is_binary(ts) do
    case DateTime.from_iso8601(ts) do
      {:ok, dt, _} -> DateTime.to_unix(dt, :millisecond)
      _ -> nil
    end
  end

  defp parse_ts(_ts, _now_ms), do: nil

  defp parse_brief_date_ms(date_str) when is_binary(date_str) do
    case Date.from_iso8601(date_str) do
      {:ok, date} ->
        DateTime.new!(date, ~T[00:00:00], "Etc/UTC") |> DateTime.to_unix(:millisecond)

      _ ->
        nil
    end
  end

  defp parse_brief_date_ms(_other), do: nil

  defp raw_bucket_label("repo:" <> repo), do: repo
  defp raw_bucket_label("sender:" <> email), do: email
  defp raw_bucket_label(other), do: other

  @doc false
  def reflection_dedupe_token(canonical_key) when is_binary(canonical_key) do
    digest =
      canonical_key
      |> String.trim()
      |> String.downcase()
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)
      |> binary_part(0, 16)

    "scope:" <> digest
  end

  @doc false
  def safe_reflection_label?(raw) when is_binary(raw) do
    trimmed = String.trim(raw)

    trimmed != "" and
      not Regex.match?(@comma_marker_re, trimmed) and
      not Regex.match?(@raw_slack_id_re, trimmed) and
      not Regex.match?(@raw_feishu_id_re, trimmed) and
      not Regex.match?(@url_re, trimmed) and
      not sensitive_message?(trimmed)
  end

  def safe_reflection_label?(_other), do: false

  defp sensitive_message?(trimmed) do
    MailInteraction.sensitive_subject?(trimmed) or
      Regex.match?(
        ~r/(?:\b(?:password|secret|api[-_ ]?key|verify\s+code|sign[- ]?in\s+code|one[- ]?time\s+(?:code|passcode|password)|mfa)\b|一次性密码)/iu,
        trimmed
      )
  end

  defp clean_reflection_label(raw_label) when is_binary(raw_label) do
    if safe_reflection_label?(raw_label) do
      cleaned =
        raw_label
        |> String.replace(~r/[\x00-\x1F\x7F]+/u, " ")
        |> String.replace(~r/\s+/u, " ")
        |> String.trim()
        |> String.slice(0, 48)

      if cleaned != "" and safe_reflection_label?(cleaned), do: cleaned, else: nil
    else
      nil
    end
  end

  defp clean_reflection_label(_raw_label), do: nil

  defp feedback_eligible_interaction?(entry) when is_map(entry) do
    assessment = entry["assessment"] || %{}

    entry["automatic"] == true and
      is_nil(entry["pending"]) and
      entry["account_id"] not in @agent_feedback_accounts and
      not otp_interaction?(entry) and
      assessment["reversible"] != false
  end

  defp feedback_eligible_interaction?(_entry), do: false

  defp classify_negative_interaction(
         %{"state" => "quiet"} = entry,
         _receipt_index,
         _replied_home_ids,
         _now_ms,
         _cutoff,
         _covered_home_ids
       ) do
    if is_nil(entry["pending"]), do: "router_quiet"
  end

  defp classify_negative_interaction(
         %{
           "state" => "active",
           "decision" => %{"decision" => "notify"}
         } = entry,
         receipt_index,
         replied_home_ids,
         now_ms,
         cutoff,
         covered_home_ids
       ) do
    delivered_at = delivered_at_ms(entry)

    if is_nil(entry["pending"]) and
         has_home_message_id?(entry) and
         covered_home_message?(entry["home_message_id"], covered_home_ids) and
         is_integer(delivered_at) and delivered_at >= cutoff and delivered_at <= now_ms and
         now_ms - delivered_at >= @ignored_automatic_ms do
      engaged? =
        regular_interaction_engaged?(entry, false, receipt_index, replied_home_ids)

      if not engaged? and not hard_protected_interaction?(entry),
        do: "ignored_automatic"
    end
  end

  defp classify_negative_interaction(
         _entry,
         _receipt_index,
         _replied_home_ids,
         _now_ms,
         _cutoff,
         _covered_home_ids
       ),
       do: nil

  defp direct_human_channel?(channel) when is_binary(channel) do
    down = channel |> String.trim() |> String.downcase()
    String.starts_with?(down, ["dm ", "dm:", "direct message", "私聊"])
  end

  defp direct_human_channel?(_channel), do: false

  defp feedback_bucket(entry, pool_by_url) do
    case format_feedback_channel(entry["channel"]) do
      ch when is_binary(ch) and ch != "" ->
        ch

      _ ->
        case URI.parse(entry["source_url"] || "") do
          %URI{host: "github.com", path: path} when is_binary(path) ->
            case String.split(path, "/", trim: true) do
              [owner, repo | _] -> "repo:#{owner}/#{repo}"
              _ -> "github.com"
            end

          %URI{host: host} when is_binary(host) and host != "" ->
            down_host = String.downcase(host)

            if MapSet.member?(@webmail_hosts, down_host) do
              resolve_webmail_sender_bucket(entry, pool_by_url)
            else
              down_host
            end

          _ ->
            nil
        end
    end
  end

  defp resolve_webmail_sender_bucket(entry, pool_by_url) do
    case SalixIM.ProactiveScope.key_from_entry(entry) do
      "mail_sender:" <> email when email != "" ->
        "sender:" <> String.downcase(email)

      _ ->
        pool_item = lookup_pool_item(pool_by_url, entry)

        raw_sender =
          [
            entry["sender"],
            pool_item && is_map(pool_item.facts) &&
              (pool_item.facts["from"] || pool_item.facts["sender"]),
            pool_item && is_map(pool_item.quote) && pool_item.quote["author"]
          ]
          |> Enum.find(&(is_binary(&1) and String.trim(&1) != ""))

        case raw_sender do
          text when is_binary(text) ->
            case Regex.run(@sender_email_re, text) do
              [email] -> "sender:" <> String.downcase(email)
              _ -> nil
            end

          _ ->
            nil
        end
    end
  end

  defp format_feedback_channel(channel) when is_binary(channel) do
    trimmed = String.trim(channel)

    cond do
      trimmed == "" -> nil
      String.starts_with?(trimmed, "#") -> trimmed
      Regex.match?(~r/^[a-z0-9][a-z0-9._-]{0,79}$/, trimmed) -> "#" <> trimmed
      true -> String.slice(trimmed, 0, 80)
    end
  end

  defp format_feedback_channel(_channel), do: nil

  # Only the member's own substantive Home messages may ground portrait entries.
  # Proactive notifications and agent replies (`actor_type: "agent"`) are
  # excluded so a false-positive reminder cannot echo into `/memory/semantic/user.md`
  # and reinforce itself on future checks.
  defp member_home_conversation(messages) when is_list(messages) do
    question_meta = question_meta_by_msg_id(messages)

    messages
    |> Enum.filter(&substantive_member_home_message?/1)
    |> Enum.reverse()
    |> Enum.reduce({[], @home_history_bytes}, fn message, {rows, budget} ->
      text = home_message_text(message)

      if text == "" or non_substantive_card_reply?(message, question_meta) or
           byte_size(text) > budget,
         do: {rows, budget},
         else: {[%{"from" => "member", "text" => text} | rows], budget - byte_size(text)}
    end)
    |> elem(0)
  end

  defp member_home_conversation(_messages), do: []

  defp substantive_member_home_message?(%{"kind" => "message", "actor_type" => "user"} = message) do
    get_in(message, ["metadata", "message_type"]) in @home_owner_types
  end

  defp substantive_member_home_message?(_message), do: false

  defp home_message_text(%{"content" => content}) when is_list(content) do
    content
    |> Enum.filter(&(is_map(&1) and &1["type"] == "text" and is_binary(&1["text"])))
    |> Enum.map_join("\n", & &1["text"])
    |> String.trim()
    |> String.slice(0, 400)
  end

  defp home_message_text(_message), do: ""

  defp question_meta_by_msg_id(messages) when is_list(messages) do
    for %{"actor_type" => "agent"} = msg <- messages,
        msg_id = msg["message_id"] || msg["id"],
        is_binary(msg_id) and msg_id != "",
        %{"type" => "question"} = question <-
          [SalixIM.ConversationQuestion.question_block(msg["content"])],
        into: %{} do
      close_ids =
        for %{"id" => id, "action" => "close"} <- List.wrap(question["choices"]),
            is_binary(id) and id != "",
            into: MapSet.new(),
            do: id

      {msg_id, %{close_ids: close_ids, skip_behavior: question["skip_behavior"] || "decide"}}
    end
  end

  defp question_meta_by_msg_id(_messages), do: %{}

  defp non_substantive_card_reply?(%{"content" => content} = message, question_meta) do
    dismissed_card_reply?(message, question_meta) or
      content
      |> List.wrap()
      |> Enum.any?(fn
        %{"type" => "question_answer", "skipped" => true} = ab ->
          blank_optional_text?(ab["other"])

        _ ->
          false
      end)
  end

  defp non_substantive_card_reply?(_message, _question_meta), do: false

  defp blank_optional_text?(nil), do: true
  defp blank_optional_text?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank_optional_text?(_value), do: false

  defp dismissed_card_reply?(%{"content" => content} = message, question_meta) do
    content
    |> List.wrap()
    |> Enum.any?(fn
      %{"type" => "question_answer"} = ab ->
        other_blank? = blank_optional_text?(ab["other"])

        qid =
          ab["question_message_id"] ||
            message["reply_to_message_id"] ||
            get_in(message, ["metadata", "reply_to_message_id"])

        meta = if is_binary(qid), do: Map.get(question_meta, qid)

        cond do
          not other_blank? ->
            false

          ab["skipped"] == true ->
            is_map(meta) and meta.skip_behavior == "dismiss"

          is_list(ab["choice_ids"]) and ab["choice_ids"] != [] and is_map(meta) ->
            Enum.all?(ab["choice_ids"], &MapSet.member?(meta.close_ids, &1))

          true ->
            false
        end

      _ ->
        false
    end)
  end

  defp dismissed_card_reply?(_message, _question_meta), do: false

  @doc """
  The entries of a model answer that have a known kind and at least one
  valid evidence from the input: active first-party evidence (`ownMessages`,
  `sentMail`, `calendar`, `ownWork`, `memory`, `"home"`, `"facts"`, `"memory"`,
  `"tasks"`, `"sentMail"`, `"calendar"`) dates any entry `today`; passive inbox
  evidence (`personalSignals`) may ground `interest` entries only; `"previous"`
  on an unchanged previous entry keeps its confirmation date. Entries not
  confirmed for #{@expire_days} days expire, except `exclusion`, `preference`,
  and `interest`. Returns `{:error, :invalid_portrait}` for invalid shapes.
  """
  def build(answer, input, today \\ SystemsClock.utc_now() |> DateTime.to_date())

  @reserved_marker_re ~r/<!--\s*\/?comma:portrait(?::[^>]*)?\s*-->|<!--|-->/u

  def build(%{"entries" => entries}, input, today) when is_list(entries) do
    if Enum.all?(entries, &valid_raw_entry?/1) do
      build_entries(entries, input, today)
    else
      {:error, :invalid_portrait}
    end
  end

  def build(_answer, _input, _today), do: {:error, :invalid_portrait}

  defp valid_raw_entry?(
         %{"kind" => kind, "text" => text, "evidence" => [_ | _] = evidence} = entry
       )
       when is_binary(kind) and is_binary(text) do
    normalize_entry_text(text) != "" and
      kind in RecommendationRenderer.portrait_kinds() and
      Enum.all?(evidence, &(is_binary(&1) and String.trim(&1) != "")) and
      case Map.fetch(entry, "watch") do
        :error -> true
        {:ok, nil} -> true
        {:ok, watch} -> is_list(watch) and Enum.all?(watch, &is_binary/1)
      end
  end

  defp valid_raw_entry?(_entry), do: false

  defp normalize_entry_text(text) when is_binary(text) do
    text
    |> String.replace(@reserved_marker_re, " ")
    |> String.replace(~r/\s+/u, " ")
    |> strip_leading_kind_labels()
    |> String.slice(0, @entry_chars)
    |> String.trim()
  end

  defp build_entries(entries, input, today) do
    seen = previous_seen_map(input["previous"] || [])
    prev_watches = previous_watch_map(input["previous"] || [])
    {own, rejected} = message_evidence(input["ownMessages"] || [])
    input = Map.put(input, "ownMessages", Map.values(own))

    # Two threads can contain the same question. A text-only copy cannot select between them.
    previous_sources =
      (input["previous"] || [])
      |> Enum.filter(&match?(%{"kind" => "ongoing"}, &1))
      |> Enum.group_by(& &1["text"], & &1["source"])

    evidence_texts = evidence_text_map(input)
    active_base_corpus = active_corpus(input)

    desktop_feedback_items =
      input["desktopFeedback"]
      |> List.wrap()
      |> Enum.filter(&(is_map(&1) and &1["status"] in @desktop_feedback_statuses))

    positive_desktop_feedback =
      Enum.filter(desktop_feedback_items, &(&1["status"] in @desktop_feedback_positive_statuses))

    negative_desktop_feedback =
      Enum.filter(desktop_feedback_items, &(&1["status"] in @desktop_feedback_negative_statuses))

    active_allowed =
      MapSet.new(
        Enum.map(input["ownMessages"] || [], & &1["permalink"]) ++
          Enum.map(input["activeChannels"] || [], & &1["channel"]) ++
          Enum.map(input["sentMail"] || [], & &1["url"]) ++
          Enum.map(input["calendar"] || [], & &1["url"]) ++
          Enum.map(input["ownWork"] || [], & &1["url"]) ++
          Enum.map(input["memory"] || [], & &1["path"]) ++
          Enum.map(positive_desktop_feedback, & &1["url"]) ++
          for(
            {key, evidence} <- [
              {"activeChannels", "activeChannels"},
              {"conversation", "home"},
              {"facts", "facts"},
              {"memory", "memory"},
              {"tasks", "tasks"},
              {"sentMail", "sentMail"},
              {"calendar", "calendar"}
            ],
            input[key] not in [nil, []],
            do: evidence
          )
      )
      |> MapSet.delete(nil)
      |> MapSet.delete("")

    passive_allowed =
      MapSet.new(
        Enum.map(input["personalSignals"] || [], & &1["url"]) ++
          if(input["personalSignals"] not in [nil, []], do: ["personalSignals"], else: [])
      )
      |> MapSet.delete(nil)

    feedback_allowed =
      MapSet.new(
        Enum.map(input["feedbackSignals"] || [], & &1["url"]) ++
          if(input["feedbackSignals"] not in [nil, []], do: ["feedbackSignals"], else: []) ++
          Enum.map(negative_desktop_feedback, & &1["url"]) ++
          if(negative_desktop_feedback != [], do: ["desktopFeedback"], else: [])
      )
      |> MapSet.delete(nil)
      |> MapSet.delete("")

    interest_allowed = MapSet.union(active_allowed, passive_allowed)
    guard_allowed = MapSet.union(active_allowed, feedback_allowed)
    feedback_signals = List.wrap(input["feedbackSignals"])
    feedback_bucket_idents = feedback_signal_bucket_idents(feedback_signals)

    {:ok,
     Enum.flat_map(entries, fn
       %{"kind" => kind, "text" => text, "evidence" => evidence} = entry
       when is_binary(text) and text != "" and is_list(evidence) ->
         if "deliveryEngagement" in evidence or Enum.any?(evidence, &MapSet.member?(rejected, &1)) or
              sensitive_content?(text) do
           []
         else
           {text, source} = entry_text(kind, text, evidence, own)

           allowed =
             case kind do
               "interest" -> interest_allowed
               kind when kind in ~w(exclusion preference) -> guard_allowed
               _ -> active_allowed
             end

           prev_seen = Map.get(seen, {kind, text})
           date = entry_date(evidence, allowed, prev_seen, today)

           source =
             case {kind, evidence, previous_sources[text]} do
               {"ongoing", ["previous"], [url]} -> url
               _ -> source
             end

           raw_watch = if is_list(entry["watch"]), do: entry["watch"], else: []

           watch_corpus =
             watch_corpus_for_entry(
               kind,
               if(source && evidence != ["previous"], do: [source], else: evidence),
               allowed,
               evidence_texts,
               active_base_corpus,
               prev_seen != nil,
               Map.get(prev_watches, {kind, text}, [])
             )

           exact_feedback_idents =
             if kind in ~w(exclusion preference) and "feedbackSignals" in evidence,
               do: feedback_bucket_idents,
               else: MapSet.new()

           # A unique chat-level reference supplies work topics only. Do not save the
           # model's assertion or let the entire message return as a watch term.
           chat_bodies =
             for ref <- evidence,
                 %{"source" => app, "text" => body} <- [own[ref]],
                 app in ~w(feishu lark),
                 do: String.downcase(String.trim(body))

           {text, filtered_watch} =
             case {kind, chat_bodies} do
               {_, []} ->
                 {text, watch(raw_watch, watch_corpus, kind, exact_feedback_idents)}

               {"duty", [body]} ->
                 topics =
                   raw_watch
                   |> watch(watch_corpus <> "\n" <> body, kind, exact_feedback_idents)
                   |> Enum.reject(&(String.downcase(&1) == "term:" <> body))

                 {Enum.join(topics, ", "), topics}

               _ ->
                 {"", []}
             end

           guard_ok? =
             if kind in ~w(exclusion preference) and "feedbackSignals" in evidence and
                  MapSet.size(feedback_bucket_idents) > 0 do
               normalized_raw_watches =
                 Enum.filter(raw_watch, &(is_binary(&1) and String.trim(&1) != ""))

               watches_ok? = normalized_raw_watches == [] or filtered_watch != []

               channels_ok? =
                 text
                 |> mentioned_channels()
                 |> Enum.all?(
                   &feedback_channel_authorized?(&1, exact_feedback_idents, watch_corpus)
                 )

               watches_ok? and channels_ok?
             else
               true
             end

           if guard_ok? and text != "" and kind in RecommendationRenderer.portrait_kinds() and
                date != nil and fresh_entry?(kind, date, today),
              do: [
                %{
                  "kind" => kind,
                  "text" => text,
                  "seen" => date,
                  "source" => source,
                  "watch" => filtered_watch
                }
                |> Map.reject(fn {_key, value} -> value in [nil, []] end)
              ],
              else: []
         end

       _ ->
         []
     end)
     |> dedup_and_prioritize()}
  end

  defp sensitive_numbers?(text) do
    Regex.match?(
      ~r/(?<!\d)(?:\d[ -]?){12,18}\d(?!\d)|(?:\bexp(?:ires?|iry|iration)?(?: date)?|有效期)\s*[:：]?\s*\d{1,2}\s*[\/.-]\s*\d{2,4}/iu,
      text
    )
  end

  defp credential?(text) do
    SalixStore.CredentialRedaction.contains_credential?(text) or
      SalixStore.StatementList.contains_credential?(text)
  end

  defp sensitive_content?(text) do
    sensitive_message?(text) or sensitive_numbers?(text) or credential?(text) or
      (Regex.match?(~r/(?<!\d)\d{6,8}(?!\d)/u, text) and
         Regex.match?(~r/\b(?:verify|verification)\b/iu, text)) or
      match?({:ok, _}, CommaWeb.ProactiveOtpFastPath.extract_unique_code(%{"title" => text}))
  end

  defp eligible_message?(msg) do
    msg["source"] in ~w(slack feishu lark) and msg["public"] == true and
      msg["direct"] == false and not direct_own_message?(msg) and
      is_binary(msg["text"]) and not sensitive_content?(msg["text"])
  end

  # Use the same source set for every entry kind, every cited watch and the active corpus.
  defp message_evidence(messages) when is_list(messages) do
    messages
    |> Enum.group_by(& &1["permalink"])
    |> Enum.reduce({%{}, MapSet.new()}, fn {url, matches}, {accepted, rejected} ->
      with [msg] <- matches,
           true <- is_binary(url) and url != "",
           true <- eligible_message?(msg) do
        {Map.put(accepted, url, msg), rejected}
      else
        _ -> {accepted, MapSet.put(rejected, url)}
      end
    end)
  end

  defp message_evidence(_), do: {%{}, MapSet.new()}

  defp public_slack?(msg),
    do: msg["source"] == "slack" and msg["public"] == true and msg["direct"] == false

  # The model selects a message. Only its complete, safe body can supply the quote.
  defp entry_text("ongoing", text, evidence, own) do
    case Enum.filter(evidence, &Map.has_key?(own, &1)) do
      [] ->
        {normalize_entry_text(text), nil}

      [url] ->
        body = own[url]["text"]
        quote = "“#{body}”"

        if public_slack?(own[url]) and byte_size(url) <= 512 and
             Regex.match?(~r{\Ahttps://[^\s<>]+\z}u, url) and
             safe_reflection_label?(body) and normalize_entry_text(body) == body and
             String.length(quote) <= @entry_chars do
          {quote, url}
        else
          {"", nil}
        end

      _ ->
        {"", nil}
    end
  end

  defp entry_text(_, text, _, _), do: {normalize_entry_text(text), nil}

  defp structured_feedback_signal?(f) when is_map(f) do
    f["signal"] in ~w(ignored_automatic router_quiet) or
      (is_binary(f["bucket"]) and String.trim(f["bucket"]) != "")
  end

  defp structured_feedback_signal?(_f), do: false

  defp feedback_signal_bucket_idents(signals) when is_list(signals) do
    Enum.reduce(signals, MapSet.new(), fn signal, acc ->
      raw_terms =
        if structured_feedback_signal?(signal) do
          [signal["bucket"], signal["channel"]]
          |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
          |> Enum.flat_map(fn term ->
            down = term |> String.trim() |> String.downcase()

            case down do
              "repo:" <> rest when rest != "" -> [down, rest]
              "sender:" <> rest when rest != "" -> [down, rest]
              _ -> [down]
            end
          end)
        else
          []
        end

      Enum.reduce(raw_terms, acc, &MapSet.put(&2, &1))
    end)
  end

  @explicit_channel_mention_re ~r/(?<![A-Za-z0-9_#-])#[a-z0-9][a-z0-9._-]*(?![A-Za-z0-9_#-])/iu

  defp mentioned_channels(text) when is_binary(text) do
    @explicit_channel_mention_re
    |> Regex.scan(text)
    |> Enum.map(fn [ch] -> ch end)
  end

  defp feedback_channel_authorized?(raw_ch, exact_idents, corpus) do
    down = String.downcase(raw_ch)
    trimmed = String.trim_trailing(down, ".")
    candidates = if trimmed != down and trimmed != "#", do: [down, trimmed], else: [down]

    Enum.any?(candidates, fn cand ->
      MapSet.member?(exact_idents, cand) or channel_in_corpus?(cand, corpus)
    end)
  end

  defp channel_in_corpus?(cand, corpus)
       when is_binary(cand) and cand != "" and is_binary(corpus) and corpus != "" do
    Regex.match?(
      ~r/(?<![a-z0-9_#-])#{Regex.escape(cand)}(?![a-z0-9_-]|\.[a-z0-9_-])/u,
      corpus
    )
  end

  defp channel_in_corpus?(_cand, _corpus), do: false

  defp repo_in_corpus?(down_repo, corpus)
       when is_binary(down_repo) and down_repo != "" and is_binary(corpus) and corpus != "" do
    Regex.match?(
      ~r/(?<![a-z0-9_.-])#{Regex.escape(down_repo)}(?![a-z0-9_-]|\.[a-z0-9_-])/u,
      corpus
    )
  end

  defp repo_in_corpus?(_down_repo, _corpus), do: false

  defp fresh_entry?(kind, _date, _today) when kind in ~w(exclusion preference interest), do: true
  defp fresh_entry?("ongoing", date, today), do: Date.diff(today, date) <= @ongoing_expire_days
  defp fresh_entry?(_kind, date, today), do: Date.diff(today, date) <= @expire_days

  defp previous_seen_map(previous) when is_list(previous) do
    Enum.reduce(previous, %{}, fn
      %{"kind" => kind, "text" => text, "seen" => seen}, acc
      when is_binary(kind) and is_binary(text) ->
        Map.put(acc, {kind, strip_leading_kind_labels(text)}, parse_seen_date(seen))

      %{"text" => text, "seen" => seen}, acc when is_binary(text) ->
        case extract_kind_and_rest(String.trim_leading(text)) do
          {kind, rest} ->
            Map.put(acc, {kind, strip_leading_kind_labels(rest)}, parse_seen_date(seen))

          nil ->
            acc
        end

      _, acc ->
        acc
    end)
  end

  defp parse_seen_date(%Date{} = date), do: date

  defp parse_seen_date(date) when is_binary(date) do
    case Date.from_iso8601(date) do
      {:ok, parsed} -> parsed
      _ -> nil
    end
  end

  defp parse_seen_date(_other), do: nil

  defp dedup_and_prioritize(entries) do
    deduped =
      entries
      |> Enum.reduce({%{}, []}, fn entry, {by_key, order} ->
        key = {entry["kind"], String.downcase(entry["text"]), entry["source"]}

        case Map.fetch(by_key, key) do
          :error ->
            {Map.put(by_key, key, entry), [key | order]}

          {:ok, existing} ->
            merged_watch =
              (List.wrap(existing["watch"]) ++ List.wrap(entry["watch"]))
              |> Enum.uniq_by(&String.downcase/1)
              |> Enum.take(@max_watch_targets)

            seen =
              if Date.compare(entry["seen"], existing["seen"]) == :gt,
                do: entry["seen"],
                else: existing["seen"]

            updated =
              existing
              |> Map.put("seen", seen)
              |> then(&if(merged_watch == [], do: &1, else: Map.put(&1, "watch", merged_watch)))

            {Map.put(by_key, key, updated), order}
        end
      end)
      |> then(fn {by_key, rev_order} ->
        rev_order |> Enum.reverse() |> Enum.map(&Map.fetch!(by_key, &1))
      end)

    indexed = Enum.with_index(deduped)

    {guards, rest} =
      Enum.split_with(indexed, fn {e, _} -> e["kind"] in ~w(exclusion preference) end)

    {aliases, rest} = Enum.split_with(rest, fn {e, _} -> e["kind"] == "alias" end)
    {duties, rest} = Enum.split_with(rest, fn {e, _} -> e["kind"] == "duty" end)
    {ongoing, rest} = Enum.split_with(rest, fn {e, _} -> e["kind"] == "ongoing" end)
    {interests, places} = Enum.split_with(rest, fn {e, _} -> e["kind"] == "interest" end)

    capped_interests = interests |> sort_newest_first() |> Enum.take(@max_interest_entries)
    {primary_aliases, extra_aliases} = Enum.split(sort_newest_first(aliases), @max_alias_entries)

    {top_ongoing, extra_ongoing} =
      ongoing
      |> Enum.sort_by(fn {_e, idx} -> idx end)
      |> Enum.split(5)

    {primary_duties, extra_duties} = Enum.split(sort_newest_first(duties), 7)
    primary_work = top_ongoing ++ primary_duties
    extra_work = extra_ongoing ++ extra_duties

    {primary_interests, extra_interests} = Enum.split(capped_interests, 3)

    (sort_newest_first(guards) ++
       primary_aliases ++
       primary_work ++
       primary_interests ++
       sort_newest_first(places) ++ extra_work ++ extra_interests ++ extra_aliases)
    |> Enum.take(@max_entries)
    |> Enum.map(&elem(&1, 0))
  end

  defp sort_newest_first(indexed_entries) do
    Enum.sort_by(
      indexed_entries,
      fn {e, idx} -> {seen_sort_key(e["seen"]), -idx} end,
      :desc
    )
  end

  defp seen_sort_key(%Date{} = date), do: Date.to_iso8601(date)
  defp seen_sort_key(date) when is_binary(date), do: date
  defp seen_sort_key(_other), do: "0000-00-00"

  defp previous_watch_map(previous) when is_list(previous) do
    Enum.reduce(previous, %{}, fn
      %{"kind" => kind, "text" => text} = entry, acc when is_binary(kind) and is_binary(text) ->
        watches = List.wrap(entry["watch"]) |> Enum.filter(&is_binary/1)
        Map.put(acc, {kind, strip_leading_kind_labels(text)}, watches)

      %{"text" => text} = entry, acc when is_binary(text) ->
        case extract_kind_and_rest(String.trim_leading(text)) do
          {kind, rest} ->
            watches = List.wrap(entry["watch"]) |> Enum.filter(&is_binary/1)
            Map.put(acc, {kind, strip_leading_kind_labels(rest)}, watches)

          nil ->
            acc
        end

      _, acc ->
        acc
    end)
  end

  defp previous_watch_map(_other), do: %{}

  # Maps each allowed evidence reference (permalink, URL, path, or section tag)
  # to its own lowercased text so `watch:` targets must appear in the exact
  # evidence cited by that entry rather than anywhere in the global input.
  defp evidence_text_map(input) do
    add = fn acc, key, parts ->
      if is_binary(key) and key != "" do
        text =
          parts
          |> List.flatten()
          |> Enum.filter(&is_binary/1)
          |> Enum.join("\n")
          |> String.downcase()

        Map.update(acc, key, text, &(&1 <> "\n" <> text))
      else
        acc
      end
    end

    feedback_parts = fn entry ->
      [entry["bucket"], entry["channel"], entry["title"], entry["subject"]] ++
        List.wrap(entry["samples"])
    end

    %{}
    |> then(fn acc ->
      Enum.reduce(input["ownMessages"] || [], acc, fn msg, map ->
        add.(map, msg["permalink"], own_message_parts(msg))
      end)
    end)
    |> then(fn acc ->
      Enum.reduce(input["activeChannels"] || [], acc, fn ch, map ->
        add.(map, ch["channel"], [ch["channel"]])
      end)
    end)
    |> then(fn acc ->
      Enum.reduce(input["sentMail"] || [], acc, fn m, map ->
        add.(map, m["url"], [m["subject"], m["snippet"], m["to"]])
      end)
    end)
    |> then(fn acc ->
      Enum.reduce(input["calendar"] || [], acc, fn c, map ->
        add.(map, c["url"], [c["title"], c["attendees"]])
      end)
    end)
    |> then(fn acc ->
      Enum.reduce(input["ownWork"] || [], acc, fn w, map ->
        add.(map, w["url"], [w["title"], w["url"]])
      end)
    end)
    |> then(fn acc ->
      Enum.reduce(input["memory"] || [], acc, fn m, map ->
        add.(map, m["path"], [m["path"], m["text"]])
      end)
    end)
    |> then(fn acc ->
      Enum.reduce(input["personalSignals"] || [], acc, fn p, map ->
        add.(map, p["url"], [p["title"], p["excerpt"]])
      end)
    end)
    |> then(fn acc ->
      input["feedbackSignals"]
      |> List.wrap()
      |> Enum.reject(&structured_feedback_signal?/1)
      |> Enum.reduce(acc, fn f, map ->
        add.(map, f["url"], feedback_parts.(f))
      end)
    end)
    |> then(fn acc ->
      input["desktopFeedback"]
      |> List.wrap()
      |> Enum.filter(&(is_map(&1) and &1["status"] in @desktop_feedback_positive_statuses))
      |> Enum.reduce(acc, fn d, map ->
        add.(map, d["url"], [d["title"], d["url"], d["toolkit"]])
      end)
    end)
    |> then(fn acc ->
      input["desktopFeedback"]
      |> List.wrap()
      |> Enum.filter(&(is_map(&1) and &1["status"] in @desktop_feedback_negative_statuses))
      |> Enum.reduce(acc, fn d, map ->
        if is_binary(d["url"]) and d["url"] != "" do
          text =
            [d["title"], d["url"], d["toolkit"]]
            |> Enum.filter(&is_binary/1)
            |> Enum.join("\n")
            |> String.downcase()

          Map.update(map, {:desktop_dismissed, d["url"]}, text, &(&1 <> "\n" <> text))
        else
          map
        end
      end)
    end)
    |> then(
      &add.(
        &1,
        "activeChannels",
        Enum.map(input["activeChannels"] || [], fn c -> c["channel"] end)
      )
    )
    |> then(&add.(&1, "home", Enum.map(input["conversation"] || [], fn m -> m["text"] end)))
    |> then(&add.(&1, "facts", input["facts"] || []))
    |> then(
      &add.(
        &1,
        "memory",
        Enum.flat_map(input["memory"] || [], fn m -> [m["path"], m["text"]] end)
      )
    )
    |> then(
      &add.(&1, "tasks", Enum.flat_map(input["tasks"] || [], fn t -> [t["title"], t["note"]] end))
    )
    |> then(
      &add.(
        &1,
        "sentMail",
        Enum.flat_map(input["sentMail"] || [], fn m -> [m["subject"], m["snippet"], m["to"]] end)
      )
    )
    |> then(
      &add.(
        &1,
        "calendar",
        Enum.flat_map(input["calendar"] || [], fn c -> [c["title"], c["attendees"]] end)
      )
    )
    |> then(
      &add.(
        &1,
        "personalSignals",
        Enum.flat_map(input["personalSignals"] || [], fn p -> [p["title"], p["excerpt"]] end)
      )
    )
    |> then(fn acc ->
      add.(
        acc,
        "feedbackSignals",
        input["feedbackSignals"]
        |> List.wrap()
        |> Enum.reject(&structured_feedback_signal?/1)
        |> Enum.flat_map(feedback_parts)
      )
    end)
    |> then(fn acc ->
      add.(
        acc,
        "desktopFeedback",
        input["desktopFeedback"]
        |> List.wrap()
        |> Enum.filter(&(is_map(&1) and &1["status"] in @desktop_feedback_negative_statuses))
        |> Enum.flat_map(&[&1["title"], &1["url"], &1["toolkit"]])
      )
    end)
  end

  # First-party active corpus (excludes passive `personalSignals`,
  # `feedbackSignals`, dismissed `desktopFeedback`, and unrelated `previous`
  # watches) used for active work entries (`duty`, `ongoing`, `place`, `alias`).
  defp active_corpus(input) do
    [
      Enum.flat_map(input["ownMessages"] || [], fn msg ->
        if public_slack?(msg), do: own_message_parts(msg), else: []
      end),
      Enum.map(input["activeChannels"] || [], & &1["channel"]),
      Enum.flat_map(input["sentMail"] || [], &[&1["subject"], &1["snippet"], &1["to"]]),
      Enum.flat_map(input["calendar"] || [], &[&1["title"], &1["attendees"]]),
      Enum.flat_map(input["ownWork"] || [], &[&1["title"], &1["url"]]),
      Enum.flat_map(
        Enum.filter(
          List.wrap(input["desktopFeedback"]),
          &(is_map(&1) and &1["status"] in @desktop_feedback_positive_statuses)
        ),
        &[&1["title"], &1["url"], &1["toolkit"]]
      ),
      Enum.flat_map(input["memory"] || [], &[&1["path"], &1["text"]]),
      Enum.flat_map(input["tasks"] || [], &[&1["title"], &1["note"]]),
      Enum.map(input["conversation"] || [], & &1["text"]),
      input["facts"] || []
    ]
    |> List.flatten()
    |> Enum.filter(&is_binary/1)
    |> Enum.join("\n")
    |> String.downcase()
  end

  defp own_message_parts(msg) do
    channel =
      case {msg["source"], msg["channel"]} do
        {source, ch} when source in [nil, "slack"] and is_binary(ch) and ch != "" ->
          "#" <> ch

        {_, ch} when is_binary(ch) and ch != "" ->
          ch

        _ ->
          nil
      end

    [msg["text"], channel]
  end

  # Only a matching entry can carry its previous watch targets forward.
  # A parent post never contributes terms to either corpus.
  defp watch_corpus_for_entry(
         kind,
         evidence,
         allowed,
         evidence_texts,
         active_base_corpus,
         matched_previous?,
         prev_watches
       ) do
    prev_parts =
      if matched_previous? and "previous" in evidence do
        Enum.map(prev_watches, &String.downcase/1)
      else
        []
      end

    if kind in ~w(exclusion preference interest ongoing) do
      cited_parts =
        for ref <- evidence,
            is_binary(ref),
            MapSet.member?(allowed, ref),
            text <-
              if(kind in ~w(exclusion preference),
                do: [
                  Map.get(evidence_texts, ref),
                  Map.get(evidence_texts, {:desktop_dismissed, ref})
                ],
                else: [Map.get(evidence_texts, ref)]
              ),
            is_binary(text),
            do: text

      Enum.join(cited_parts ++ prev_parts, "\n")
    else
      Enum.join([active_base_corpus | prev_parts], "\n")
    end
  end

  @generic_terms MapSet.new(~w(
    app web api test work team bug fix docs doc email mail slack github
    update release build issue project product meeting review report news
    digest weekly daily status check alert notification chat task tasks
    client server backend frontend ios macos android windows linux
    sale sales deal deals promo promos offer offers discount shop store
    game games music movie movies book books travel ticket tickets
    折扣 促销 优惠 特价 特卖 史低 满减 优惠券 购物 商店 商城
    游戏 漫画 音乐 电影 图书 书籍 旅行 旅游 机票 门票 酒店
    订阅 会员 通知 提醒 邮件 公告 新闻 周报 日报 更新 发布 活动
  ))

  # At most four targets an entry: "#channel", "repo:owner/name", and a
  # distinctive proper name "term:<name>", each named by the input.
  # `interest` entries persist `term:` targets only (never `#channel`/`repo:`).
  defp watch(targets, corpus, kind, exact_idents) do
    targets
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.trim/1)
    |> Enum.flat_map(fn target ->
      case target do
        "#" <> name when kind != "interest" ->
          down = String.downcase(name)
          cand = "#" <> down

          if Regex.match?(~r/^[a-z0-9][a-z0-9._-]{0,79}$/, down) and
               (MapSet.member?(exact_idents, cand) or channel_in_corpus?(cand, corpus)),
             do: [cand],
             else: []

        "repo:" <> repo when kind != "interest" ->
          down_repo = String.downcase(repo)

          if Regex.match?(~r/^[\w.-]+\/[\w.-]+$/, repo) and
               (MapSet.member?(exact_idents, "repo:" <> down_repo) or
                  repo_in_corpus?(down_repo, corpus)),
             do: ["repo:" <> repo],
             else: []

        "term:" <> raw_name ->
          name = String.trim(raw_name)
          down = String.downcase(name)

          if valid_term?(name, down) and Comma.ProactiveText.term_in_text?(name, corpus, corpus),
            do: ["term:" <> name],
            else: []

        _ ->
          []
      end
    end)
    |> Enum.uniq_by(&String.downcase/1)
    |> Enum.take(@max_watch_targets)
  end

  @file_extension_term_re ~r/\.(?:md|markdown|txt|json|jsonl|ya?ml|toml|xml|csv|tsv|pdf|docx?|xlsx?|pptx?|png|jpe?g|gif|webp|svg|exs?|tsx?|jsx?|mjs|cjs|py|rs|go|rb|java|kt|swift|c|h|cpp|hpp|cs|sh|sql|html?|css|scss|log|lock|zip|tar|gz)$/i
  @numeric_only_term_re ~r/^[\d._\-\s]+$/

  defp valid_term?(name, down) do
    len = String.length(name)
    has_han? = Regex.match?(~r/\p{Han}/u, name)

    (len >= 3 or (has_han? and len >= 2)) and len <= 48 and
      Regex.match?(~r/^[\p{L}\p{N}][\p{L}\p{N} ._-]{0,47}$/u, name) and
      not Regex.match?(@file_extension_term_re, name) and
      not Regex.match?(@numeric_only_term_re, name) and
      not MapSet.member?(@generic_terms, down)
  end

  @doc """
  Parses stored portrait statements once into structured entries
  `%{"kind" => kind, "text" => text, "seen" => %Date{} | nil, "watch" => [...], "raw" => raw}`.
  """
  def entries(statements) when is_list(statements) do
    statements
    |> Enum.filter(&portrait?/1)
    |> Enum.map(&parse_entry/1)
    |> Enum.reject(&is_nil/1)
  end

  def entries(_statements), do: []

  @doc """
  Selects up to 12 portrait lines for the Decide pre-gate in priority order
  without re-parsing localized Markdown strings or re-scanning candidate text:
  exclusions/preferences first, then channel or precomputed `matchedPortraitTerms`
  matches, then up to 8 newest duties/ongoing work, then up to 3 interests, then
  remaining facts.
  """
  def select_for_pregate(statements, matter)
      when is_list(statements) and is_map(matter) do
    parsed =
      statements
      |> entries()
      |> Enum.reject(&(&1["kind"] == "alias" or is_nil(portrait_line(&1))))

    facts =
      for stmt <- statements,
          not portrait?(stmt),
          text = stmt["text"],
          is_binary(text),
          do: text

    channel =
      case get_in(matter, ["facts", "channelName"]) do
        name when is_binary(name) and name != "" ->
          name |> String.trim() |> String.trim_leading("#") |> String.downcase()

        _ ->
          nil
      end

    matched_terms =
      matter
      |> Map.get("matchedPortraitTerms")
      |> List.wrap()
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> MapSet.new(&String.downcase/1)

    groups =
      parsed
      |> Enum.with_index()
      |> Enum.group_by(fn {entry, _} ->
        cond do
          entry["kind"] in ~w(exclusion preference) -> :guard
          pregate_entry_matches?(entry, channel, matched_terms) -> :matched
          entry["kind"] == "duty" -> :duty
          entry["kind"] == "ongoing" -> :ongoing
          entry["kind"] == "interest" -> :interest
          true -> :rest
        end
      end)

    sorted_ongoing = groups[:ongoing] |> List.wrap() |> Enum.sort_by(&elem(&1, 1))
    {top_ongoing, extra_ongoing} = Enum.split(sorted_ongoing, 5)
    sorted_duties = sort_newest_first(groups[:duty] || [])
    {primary_duties, extra_duties} = Enum.split(sorted_duties, max(0, 8 - length(top_ongoing)))
    primary_work = top_ongoing ++ primary_duties
    extra_work = extra_ongoing ++ extra_duties

    {primary_interests, extra_interests} =
      Enum.split(sort_newest_first(groups[:interest] || []), 3)

    ordered_portrait =
      (sort_newest_first(groups[:guard] || []) ++
         sort_newest_first(groups[:matched] || []) ++
         primary_work ++
         primary_interests ++
         extra_work ++
         sort_newest_first(groups[:rest] || []) ++
         extra_interests)
      |> Enum.map(fn {e, _} -> portrait_line(e) end)

    (ordered_portrait ++ facts)
    |> Enum.take(12)
    |> Enum.map(&slice_utf8(&1, 280))
  end

  def select_for_pregate(_statements, _matter), do: []

  defp pregate_entry_matches?(entry, channel, matched_terms) do
    Enum.any?(entry["watch"] || [], fn
      "#" <> raw when is_binary(channel) ->
        String.downcase(String.trim(raw)) == channel

      "term:" <> raw ->
        MapSet.size(matched_terms) > 0 and
          MapSet.member?(matched_terms, String.downcase(String.trim(raw)))

      _ ->
        false
    end)
  end

  @max_work_terms 50
  @max_interest_terms 10

  @doc """
  What the collection reads for the owner, from the portrait lines: Slack
  channels (at most 8), GitHub repositories (at most 8), primary terms
  (`work_terms`, deduplicated and bounded at #{@max_work_terms}, for Slack
  watched-channel ranking), and combined terms (`terms`, all `work_terms`
  followed by `interest:` terms without displacing `work_terms`, for Gmail
  promotions rescue and `ProactiveCheck` term matching). `interest:` entries
  never contribute `#channel` or `repo:` targets, and a target an exclusion
  names is left out.
  """
  def targets(statements) do
    parsed = entries(statements)
    excluded = excluded_targets(parsed)
    work_watched = work_watched_targets(parsed, excluded)

    work_terms =
      for("term:" <> name <- work_watched, do: name)
      |> Enum.uniq_by(&String.downcase/1)
      |> Enum.take(@max_work_terms)

    interest_terms =
      for %{"kind" => "interest"} = e <- parsed,
          "term:" <> raw_name <- e["watch"] || [],
          name = String.trim(raw_name),
          name != "",
          not MapSet.member?(excluded, String.downcase("term:" <> name)),
          uniq: true do
        name
      end
      |> Enum.uniq_by(&String.downcase/1)
      |> Enum.take(@max_interest_terms)

    combined_terms =
      (work_terms ++ interest_terms)
      |> Enum.uniq_by(&String.downcase/1)

    %{
      "channels" => for("#" <> name <- work_watched, do: name) |> Enum.take(8),
      "repos" => for("repo:" <> repo <- work_watched, do: repo) |> Enum.take(8),
      "work_terms" => work_terms,
      "interest_terms" => interest_terms,
      "terms" => combined_terms
    }
  end

  defp work_watched_targets(parsed, excluded) do
    for %{"kind" => kind} = e <- parsed,
        kind not in ~w(exclusion preference interest),
        t <- e["watch"] || [],
        norm = normalize_watch_target(t),
        norm != nil,
        not MapSet.member?(excluded, String.downcase(norm)),
        uniq: true,
        do: norm
  end

  defp excluded_targets(parsed_entries) do
    for %{"kind" => "exclusion"} = e <- parsed_entries,
        t <- e["watch"] || [],
        norm = normalize_watch_target(t),
        norm != nil,
        into: MapSet.new(),
        do: String.downcase(norm)
  end

  defp normalize_watch_target("term:" <> raw_name) do
    name = String.trim(raw_name)
    if name == "", do: nil, else: "term:" <> name
  end

  defp normalize_watch_target(target) when is_binary(target) do
    trimmed = String.trim(target)
    if trimmed == "", do: nil, else: trimmed
  end

  defp normalize_watch_target(_other), do: nil

  @doc """
  A collection's source with the owner's targets for its app. Slack receives
  work terms only; Gmail receives work terms and interest terms (packed within
  the Gmail promotions query budget without a 5-term cap).
  """
  def with_targets(%{"appId" => app} = source, targets, _now)
      when app in ~w(slack github gmail) do
    if targets_for(app, targets) != %{},
      do: Map.put(source, "memberTargets", targets_for(app, targets)),
      else: source
  end

  def with_targets(source, _targets, _now), do: source

  defp targets_for("slack", targets) do
    case targets["channels"] || [] do
      [] ->
        %{}

      channels ->
        work_terms = Map.get(targets, "work_terms", targets["terms"] || [])

        %{"channels" => channels, "terms" => work_terms}
        |> Map.reject(fn {_k, v} -> v == [] end)
    end
  end

  defp targets_for("github", targets),
    do: targets |> Map.take(~w(repos)) |> Map.reject(fn {_k, v} -> v == [] end)

  defp targets_for("gmail", targets),
    do:
      targets
      |> Map.take(~w(terms work_terms interest_terms))
      |> Map.reject(fn {_k, v} -> v == [] end)

  # New evidence dates an entry today; a previous entry copied unchanged keeps
  # the date it was last confirmed.
  defp entry_date(evidence, allowed, previous_date, today) do
    cond do
      Enum.any?(evidence, &MapSet.member?(allowed, &1)) -> today
      "previous" in evidence and is_struct(previous_date, Date) -> previous_date
      true -> nil
    end
  end

  # A source and watch targets can follow the date. The model supplies neither the source suffix nor the date.
  defp parse_entry(%{"text" => raw}) when is_binary(raw) do
    body = unprefixed(raw)

    {rest_text, seen, source, watch} =
      case Regex.run(
             ~r|^(.*) · (\d{4}-\d{2}-\d{2})(?: · source: (https://\S+))?(?: · watch: (.*))?$|u,
             body
           ) do
        [_, rest, date | parts] ->
          {rest, parse_seen_date(date), Comma.ProactiveText.blank_to_nil(List.first(parts)),
           parts |> Enum.at(1, "") |> String.split(", ", trim: true)}

        _ ->
          {body, nil, nil, []}
      end

    trimmed = rest_text |> String.trim_leading() |> unprefixed() |> String.trim_leading()

    case extract_kind_and_rest(trimmed) do
      {kind, rest} ->
        %{
          "kind" => kind,
          "text" => strip_leading_kind_labels(rest),
          "seen" => seen,
          "watch" => watch,
          "raw" => raw
        }
        |> then(&if(source, do: Map.put(&1, "source", source), else: &1))

      nil ->
        nil
    end
  end

  defp parse_entry(_statement), do: nil

  defp strip_leading_kind_labels(text) when is_binary(text) do
    trimmed = text |> String.trim_leading() |> unprefixed() |> String.trim_leading()

    case extract_kind_and_rest(trimmed) do
      {_kind, rest} -> strip_leading_kind_labels(rest)
      nil -> trimmed
    end
  end

  defp extract_kind_and_rest(body) when is_binary(body) do
    case Regex.run(@leading_label_re, body, return: :index) do
      [{0, full_len}, {label_start, label_len}] ->
        label = body |> binary_part(label_start, label_len) |> String.downcase()
        rest = binary_part(body, full_len, byte_size(body) - full_len)
        {Map.fetch!(@label_to_kind, label), rest}

      _ ->
        nil
    end
  end

  @doc """
  The file body with its portrait section replaced by `entries`, in their
  order, until #{@portrait_bytes} bytes of rendered entry lines (excluding
  markers). Text outside the section stays; a body without the section gets it
  at the end.
  """
  def render_note(note, entries, locale) do
    lines =
      entries
      |> Enum.map(fn entry ->
        source_suffix = if entry["source"], do: " · source: " <> entry["source"], else: ""

        watch_suffix =
          case Enum.map(entry["watch"] || [], &sanitize_marker_text/1)
               |> Enum.reject(&(&1 == "")) do
            [] -> ""
            targets -> " · watch: " <> Enum.join(targets, ", ")
          end

        "- " <>
          prefix(locale) <>
          label(entry["kind"], locale) <>
          ": " <>
          sanitize_marker_text(entry["text"]) <>
          " · " <>
          Date.to_iso8601(entry["seen"]) <>
          source_suffix <> watch_suffix
      end)
      |> Enum.reduce_while({[], @portrait_bytes}, fn line, {kept, budget} ->
        size = byte_size(line) + 1

        if size > budget,
          do: {:halt, {kept, budget}},
          else: {:cont, {[line | kept], budget - size}}
      end)
      |> elem(0)
      |> Enum.reverse()

    section = Enum.join([@start_marker | lines] ++ [@end_marker], "\n")
    {before, _old, rest} = split(note || "")

    [String.trim_trailing(before), section, String.trim_leading(rest)]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n\n")
    |> Kernel.<>("\n")
  end

  @doc "Keeps hand-written memory outside the generated portrait before indexing."
  def research_text(@path, note) do
    {before, _portrait, rest} = split(note)
    if rest == "", do: before, else: before <> "\n" <> research_text(@path, rest)
  end

  def research_text(_path, note), do: note

  # Match only complete marker lines. A truncated write owns only its entry lines.
  @header ~r/^<!-- comma:portrait(?::[^>\r\n]*)? -->\r?$/m
  @footer ~r/^<!-- \/comma:portrait -->\r?$/m
  defp split(note) do
    case String.split(note, @header, parts: 2) do
      [before, tail] ->
        case String.split(tail, @footer, parts: 2) do
          [section, rest] ->
            {before, section, rest}

          [section] ->
            {entries, rest} =
              section
              |> String.split("\n")
              |> Enum.split_while(
                &(&1 == "" or String.starts_with?(&1, ["- About you · ", "- 关于你 · "]))
              )

            {before, Enum.join(entries, "\n"), Enum.join(rest, "\n")}
        end

      [before] ->
        {before, "", ""}
    end
  end

  defp sanitize_marker_text(text) when is_binary(text) do
    text
    |> String.replace(@reserved_marker_re, " ")
    |> String.replace(~r/[\r\n]+/u, " ")
    |> String.trim()
  end

  defp prefix("zh-CN"), do: "关于你 · "
  defp prefix(_locale), do: "About you · "

  defp label(kind, "zh-CN"), do: hd(@labels[kind])
  defp label(kind, _locale), do: kind

  defp portrait?(%{"text" => text}) when is_binary(text),
    do: Enum.any?(@prefixes, &String.starts_with?(text, &1))

  defp portrait?(_statement), do: false

  defp unprefixed(text), do: Enum.reduce(@prefixes, text, &String.replace_prefix(&2, &1, ""))

  @doc """
  The lines of the owner's Router memory file as statements: the portrait
  section's lines first, then the file's other non-empty lines. Takes the file
  body, or a Workspace whose Router's file is read.
  """
  def statements(%{"router_agent_id" => agent}) do
    case read_note(agent) do
      {:ok, note} -> statements(note)
      _ -> []
    end
  end

  def statements(note) when is_binary(note) do
    {before, section, rest} = split(note)

    lines = fn text ->
      text
      |> String.split("\n")
      |> Enum.map(&(&1 |> String.trim() |> String.replace_prefix("- ", "")))
      |> Enum.reject(&(&1 == "" or String.starts_with?(&1, ["<!--", "#"])))
    end

    Enum.map(lines.(section) ++ lines.(before <> "\n" <> rest), &%{"text" => &1})
  end

  def statements(_other), do: []

  defp portrait_line(%{"kind" => "ongoing", "watch" => watches} = entry) do
    cond do
      entry["source"] -> entry["raw"]
      watches != [] -> "Topic only · " <> Enum.join(watches, ", ")
      true -> nil
    end
  end

  defp portrait_line(entry), do: entry["raw"]

  defp statement_line(stmt) do
    case parse_entry(stmt) do
      nil -> stmt["text"]
      entry -> portrait_line(entry)
    end
  end

  @doc """
  What the attention judgment reads of the owner's memory file: the statement
  texts, portrait first, bounded to #{@view_bytes} bytes.
  """
  def view(statements) do
    {portrait, facts} = Enum.split_with(statements || [], &portrait?/1)

    (Enum.map(portrait, &statement_line/1) ++ Enum.map(facts, & &1["text"]))
    |> Enum.filter(&is_binary/1)
    |> Enum.reduce_while({[], @view_bytes}, fn text, {kept, budget} ->
      size = byte_size(text)

      if size > budget,
        do: {:halt, {kept, budget}},
        else: {:cont, {[text | kept], budget - size}}
    end)
    |> elem(0)
    |> Enum.reverse()
  end
end
