defmodule CommaWeb.ProactiveCheck.Screening do
  @moduledoc """
  Evidence selection, scope-rule matching, portrait-term tagging, worker-anchor
  absorption, self-induced OAuth alert suppression, pre-gate request building,
  attention model input construction, and `decide/5` judgment guards for
  `CommaWeb.ProactiveCheck`.
  """

  import Ecto.Query, only: [from: 2]

  alias Comma.{MemberSourceItems, Repo}
  alias Comma.Data.{MemberSourceItem, MemberSourceState, RecommendationProfile}

  alias CommaWeb.{
    ProactiveAttentionSource,
    ProactiveMoment,
    ProactiveNotebook,
    ProactiveOtpFastPath,
    ProactiveTrust,
    RecommendationRenderer
  }

  alias CommaWeb.ProactiveCheck.QuietHours
  alias SalixIM.MailInteraction

  # Link and full-mail reads before the screening, for the newest matters.
  @evidence_limit 16
  @history_bytes 2_400
  @history_window_ms 6 * 60 * 60 * 1000
  # The judgment sees the owner's latest Home matters, so a later notice about
  # the same matter is judged with what happened to the earlier one.
  @matters_limit 20
  @matters_days 60

  @started_calendar_veto_reason "Calendar event has already started."
  @routine_calendar_reminder_veto_reason "Automated calendar reminder email; pre-meeting prep handles upcoming meetings."
  @expired_code_veto_reason "Verification code has expired (older than 10 minutes)."
  @slack_veto_reasons %{
    other_users: "Watched-channel Slack message addressed to other user(s).",
    other_thread: "Watched-channel Slack thread reply belongs to other participant(s).",
    unaddressed_group:
      "Watched-channel Slack message does not address this member and shows no urgent owner obligation."
  }

  @evidence_promoted_relationships ~w(
    replied_in_your_thread
    posted_where_your_work_is
    notified_you
    mentions_your_work
  )

  @code_hint_re ~r/\b(verification code|verify code|passcode|otp|one[- ]time|login code|security code|sign[- ]in code|two[- ]factor|2fa|authentication code)\b|验证码|动态码|登录码/iu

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
    {:feishu, ~w(feishu.cn)},
    {:lark, ~w(larksuite.com)},
    {:github, ~w(github.com)},
    {:linear, ~w(linear.app)}
  ]

  @provider_toolkits %{
    google: ~w(gmail googlecalendar googledrive),
    microsoft: ~w(outlook),
    slack: ~w(slack),
    feishu: ~w(feishu),
    lark: ~w(lark),
    github: ~w(github),
    linear: ~w(linear)
  }

  # Only an even number of preceding backslashes can introduce a Markdown link.
  @sanitize_link_re ~r/(?<!\\)(?:\\\\)*\K\[([^\[\]]+)\]\(((?:[^()\s]+|\([^()\s]*\))+)(?:\s+"[^"]*")?\)|<((?:https?|javascript|data):[^>\s]+)>|(https?:\/\/(?:[^\s<>\]\)\("）】，。；、！？：》|]+|\([^\s<>\]\)\("）】，。；、！？：》|]*\))+)/iu

  # When the matter's newest item arrived, for the evidence reads and handoff ordering.
  @doc false
  def arrived(%{"arrivedAt" => %DateTime{} = at}), do: DateTime.to_unix(at, :microsecond)
  def arrived(_matter), do: 0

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
    item["pool"] in ~w(code prep) or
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

  @doc false
  def bypass_jev_pregate?(matter) do
    cond do
      matter["meeting_prep"] == true ->
        true

      ProactiveAttentionSource.native_moment_calendar_event?(matter) ->
        true

      prior_wakeup?(matter) ->
        true

      QuietHours.junk_matter?(matter) and match?([_ | _], matter["matchedPortraitTerms"]) ->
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
        "relationship" =>
          slice_utf8(screening_relationship(matter, mail_addressing(matter)) || "", 80),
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
        "decision" => %{
          "type" => "choice",
          "instructions" => "Choose the proactive attention decision for the owner's Home feed.",
          "criteria" => %{
            "interrupt" =>
              "Verified action where waiting 2–4 hours blocks someone, increases loss or misses a deadline or code",
            "ask" => "Someone is blocked now and the owner may be responsible",
            "signal" =>
              "Verified update for the daily brief that can wait, or time-sensitive meeting prep",
            "briefing" =>
              "Stay silent with no Home notification (including passive-repo routine CI/PRs by others or channel status updates needing no owner action)",
            "resolved" =>
              "The asked matter itself was already answered, resolved, recovered, or closed in thread context (not merely an unrelated merge or update)",
            "unclear" =>
              "Complex cross-source reasoning, date arithmetic, a verified human moment for the owner (personal celebration, high-stakes good-news relief, upcoming flight/OOO transition, owner-trusted loved-one milestone, or portrait-matched rare delight), or uncertainty requiring full LLM screening"
          }
        }
      }
    }
  end

  @pregate_silent_threshold_bp 8_000
  @pregate_interrupt_ceiling_bp 500
  @pregate_decision_keys ~w(interrupt ask signal briefing resolved unclear)
  @pregate_silent_choices ~w(briefing resolved)

  @doc false
  def evaluate_pregate_answer(%{
        "answers" => %{"decision" => %{"choice" => choice, "probabilities_bp" => dp}}
      })
      when choice in @pregate_silent_choices and is_map(dp) do
    with true <- Enum.all?(@pregate_decision_keys, &valid_bp_key?(dp, &1)),
         briefing_bp = Map.fetch!(dp, "briefing"),
         resolved_bp = Map.fetch!(dp, "resolved"),
         interrupt_bp = Map.fetch!(dp, "interrupt"),
         silent_bp = briefing_bp + resolved_bp,
         true <- silent_bp >= @pregate_silent_threshold_bp and silent_bp <= 10_000,
         true <- interrupt_bp < @pregate_interrupt_ceiling_bp do
      {:quiet, choice}
    else
      _ -> :escalate_to_llm
    end
  end

  def evaluate_pregate_answer(_answer), do: :escalate_to_llm

  defp valid_bp_key?(dp, key) do
    case Map.fetch(dp, key) do
      {:ok, value} -> valid_bp?(value)
      :error -> false
    end
  end

  defp valid_bp?(value), do: is_integer(value) and value >= 0 and value <= 10_000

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
    |> Enum.sort_by(fn {key, value} -> {-value["changed_at"], key} end)
    |> Enum.take(@matters_limit)
    |> Enum.with_index(1)
    |> Enum.map(fn {{key, value}, index} ->
      source_url = value["source_url"] || get_in(value, ["resolution", "url"])
      prior_advice_eligible? = not excluded_prior_advice_entry?(value)

      prior_advice =
        if prior_advice_eligible? do
          case value["advised_text"] do
            text when is_binary(text) ->
              trimmed = String.trim(text)
              if trimmed != "", do: slice_utf8(trimmed, 300)

            _ ->
              nil
          end
        end

      raw_entry =
        if prior_advice_eligible? do
          Map.take(
            value,
            ~w(decision home_message_id presented_seq subject advised_text pool assessment pending)
          )
        end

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
        "resolution" => value["resolution"],
        "sourceUrl" => source_url,
        "priorAdvice" => prior_advice,
        "_prior_advice_eligible" => prior_advice_eligible?,
        "_entry" => if(is_map(raw_entry) and raw_entry != %{}, do: raw_entry)
      }
      |> Map.reject(fn {_key, value} -> value in [nil, ""] end)
    end)
  end

  defp excluded_prior_advice_entry?(entry) when is_map(entry) do
    decision_val =
      case entry["decision"] do
        %{"decision" => d} -> d
        d when is_binary(d) -> d
        _ -> nil
      end

    assessment = if is_map(entry["assessment"]), do: entry["assessment"], else: %{}

    not is_nil(entry["pending"]) or
      entry["pool"] == "code" or
      decision_val in ["code", "agent_code"] or
      assessment["code"] == true or
      assessment["code_expiry_guard"] == true
  end

  defp excluded_prior_advice_entry?(_entry), do: false

  @doc false
  def matched_prior_advice(matters, items, opts \\ [])
      when is_list(matters) and is_list(items) and is_list(opts) do
    lookup_fn = Keyword.get(opts, :lookup_fn)
    local_context = Keyword.get(opts, :local_context, [])
    notebook = Keyword.get(opts, :notebook)

    {item_keys, item_urls} = prior_advice_match_sets(items, local_context, notebook)

    Enum.reduce(matters, [], fn matter, acc ->
      if is_map(matter) and matter["decision"] == "notify" and
           matter["_prior_advice_eligible"] != false and
           not excluded_prior_advice_entry?(matter) and
           not excluded_prior_advice_entry?(matter["_entry"] || %{}) and
           matter_matches_object?(matter, item_keys, item_urls) do
        case resolve_prior_advice(matter, lookup_fn) do
          advice when is_binary(advice) and advice != "" ->
            entry =
              %{
                "matterId" => matter["id"],
                "priorAdvice" => slice_utf8(advice, 300),
                "changedAt" => matter["changedAt"]
              }
              |> Map.reject(fn {_k, v} -> v in [nil, ""] end)

            [entry | acc]

          _ ->
            acc
        end
      else
        acc
      end
    end)
    |> Enum.reverse()
  end

  defp resolve_prior_advice(matter, lookup_fn) do
    explicit =
      case matter["priorAdvice"] do
        text when is_binary(text) -> String.trim(text)
        _ -> nil
      end

    stored =
      case get_in(matter, ["_entry", "advised_text"]) do
        text when is_binary(text) -> String.trim(text)
        _ -> nil
      end

    from_lookup =
      if (is_nil(explicit) or explicit == "") and (is_nil(stored) or stored == "") and
           is_function(lookup_fn, 1) do
        case lookup_fn.(matter) do
          {:ok, text} when is_binary(text) -> String.trim(text)
          _ -> nil
        end
      else
        nil
      end

    [explicit, stored, from_lookup]
    |> Enum.find(&(is_binary(&1) and String.trim(&1) != ""))
    |> case do
      text when is_binary(text) -> String.trim(text)
      _ -> nil
    end
  end

  defp prior_advice_match_sets(items, local_context, notebook) do
    {keys, urls} =
      Enum.reduce(items, {MapSet.new(), MapSet.new()}, fn item, {keys, urls} ->
        if is_map(item) do
          next_keys =
            if is_binary(item["sourceId"]) and item["sourceId"] != "" do
              MapSet.put(keys, CommaWeb.ProactiveCheck.Closure.item_key(item))
            else
              keys
            end

          inline_urls =
            [item["excerpt"], get_in(item, ["context", "text"])]
            |> Enum.filter(&is_binary/1)
            |> Enum.flat_map(&Comma.ProactiveText.scan_https_urls/1)

          item_urls = collect_url_fields(item) ++ inline_urls
          next_urls = Enum.reduce(item_urls, urls, &MapSet.put(&2, &1))

          {next_keys, next_urls}
        else
          {keys, urls}
        end
      end)

    local_urls =
      local_context
      |> List.wrap()
      |> Enum.flat_map(fn
        %{} = entry ->
          structured =
            [entry["url"], entry["source_url"], entry["permalink"]]
            |> Enum.filter(&(is_binary(&1) and String.starts_with?(&1, "https://")))

          excerpt_urls =
            [entry["excerpt"], entry["snippet"], entry["text"]]
            |> Enum.filter(&is_binary/1)
            |> Enum.flat_map(&Comma.ProactiveText.scan_https_urls/1)

          structured ++ excerpt_urls

        _ ->
          []
      end)

    open_thread_urls =
      notebook
      |> ProactiveNotebook.open_threads_section()
      |> Comma.ProactiveText.scan_https_urls()

    all_urls =
      Enum.reduce(local_urls ++ open_thread_urls, urls, &MapSet.put(&2, &1))

    {keys, all_urls}
  end

  defp matter_matches_object?(matter, item_keys, item_urls) do
    key_match? = is_binary(matter["key"]) and MapSet.member?(item_keys, matter["key"])

    url_match? =
      [matter["sourceUrl"], matter["source_url"], get_in(matter, ["resolution", "url"])]
      |> Enum.any?(fn u -> is_binary(u) and MapSet.member?(item_urls, u) end)

    key_match? or url_match?
  end

  @doc false
  def with_card_feedback(item, feedback) when is_map(feedback) and map_size(feedback) > 0 do
    with source when is_binary(source) and source != "" <- item["sourceId"],
         ref = CommaWeb.ProactiveCheck.Closure.reference(item),
         %{} = receipt <- feedback[MailInteraction.key(source, ref["source_ref"])] do
      url_matches? =
        is_binary(receipt["url_digest"]) and
          receipt["url_digest"] == MailInteraction.card_url_digest(item["url"])

      card = %{
        "action" => receipt["action"],
        "at" => receipt["at"],
        "sameObservation" =>
          CommaWeb.ProactiveCheck.Delivery.same_observation?(
            item,
            ref["observation_id"],
            receipt["observation"],
            url_matches?
          ),
        "appliesTo" => "repeat_only"
      }

      Map.put(item, "priorAttention", Map.put(item["priorAttention"] || %{}, "homeCard", card))
    else
      _ -> item
    end
  end

  def with_card_feedback(item, _feedback), do: item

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
        standing_memory \\ [],
        desktop_focus \\ []
      ) do
    effective_notebook = notebook_for_items(notebook, items)
    matched_prior = matched_prior_advice(matters, items, notebook: effective_notebook)

    %{
      "candidates" => Enum.map(items, &model_view(&1, now, member_identity)),
      "conversation" => history(home_messages, now, items),
      "memberIdentity" => member_identity,
      "member" => CommaWeb.MemberPortrait.view(statements),
      "standingMemory" => standing_memory,
      "desktopFocus" => desktop_focus,
      "matters" => Enum.map(matters, &model_matter/1),
      "matchedPriorAdvice" => matched_prior,
      "notebook" => effective_notebook
    }
    |> Map.reject(fn {key, value} ->
      key in ~w(memberIdentity member standingMemory desktopFocus matters matchedPriorAdvice notebook) and
        value in [[], %{}, nil, ""]
    end)
  end

  @doc false
  def notebook_for_items(notebook, _items), do: ProactiveNotebook.strip_briefing(notebook)

  defp meeting_prep_only?(items) when is_list(items),
    do: items != [] and Enum.all?(items, &(is_map(&1) and &1["meeting_prep"] == true))

  defp meeting_prep_only?(_items), do: false

  @doc """
  Validate one answer and its audience. Only immediate actions and meeting
  prep reach handoff. Other grounded signals settle for daily review.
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
    timezone = Keyword.get(opts, :timezone)
    signal_only? = QuietHours.signal_only?(matter)

    moment_kind =
      case ProactiveMoment.resolve_eligible(answer, matter, opts) do
        {:ok, kind} -> kind
        :none -> nil
      end

    # An answer without a role keeps the earlier behavior: the owner must act.
    # Valid human moments are never actionable obligations (`act`).
    role =
      cond do
        is_binary(moment_kind) ->
          if ProactiveAttentionSource.confirmed_calendar_matter?(matter),
            do: "calendar",
            else: "reference"

        answer["role"] in RecommendationRenderer.attention_roles() ->
          answer["role"]

        true ->
          "act"
      end

    reason =
      if is_binary(answer["reason"]), do: String.slice(String.trim(answer["reason"]), 0, 400)

    quiet_reason =
      if decision == "briefing" and
           answer["quietReason"] in RecommendationRenderer.attention_quiet_reasons(),
         do: answer["quietReason"],
         else: nil

    code_cleared_on_signal? = (signal_only? or decision == "signal") and answer["code"] == true

    moment_timing =
      if is_binary(moment_kind) do
        ProactiveMoment.classify_timing(moment_kind, matter, answer, now, timezone)
      else
        :none
      end

    assessment =
      answer
      |> assessment(matters, matter, now, timezone)
      |> Map.put("role", role)
      |> then(&if(signal_only? or decision == "signal", do: Map.put(&1, "code", false), else: &1))
      |> then(&if(code_cleared_on_signal?, do: Map.put(&1, "code_expiry_guard", true), else: &1))
      |> then(&if(decision == "signal", do: Map.put(&1, "signal", true), else: &1))
      |> then(
        &if(QuietHours.synthetic?(matter) and decision == "signal",
          do: Map.put(&1, "prep", true),
          else: &1
        )
      )
      |> then(&if(QuietHours.junk_matter?(matter), do: Map.put(&1, "junk", true), else: &1))
      |> then(
        &if(answer["link"] in RecommendationRenderer.attention_links(),
          do: Map.put(&1, "link", answer["link"]),
          else: &1
        )
      )
      |> ProactiveMoment.apply_assessment(moment_kind, moment_timing, answer)
      |> then(&if(quiet_reason, do: Map.put(&1, "quiet_reason", quiet_reason), else: &1))
      |> then(&if(reason, do: Map.put(&1, "reason", reason), else: &1))

    message = String.trim(if is_binary(answer["message"]), do: answer["message"], else: "")

    # Server owns human-moment timing windows end-to-end: when an unmuted,
    # non-repeat human moment is inside its active window (`{:now, ...}`),
    # promote `briefing` -> `interrupt` so the model never has to guess server
    # lead windows (such as evening-before pull for early-morning flights or
    # 2-day loved-one heads-ups). Every moment routes to Home Router, so
    # falling back to `reason`/`title` when `message` was omitted only feeds
    # the internal handoff summary, never raw user-facing copy.
    promoted_fallback_message =
      cond do
        message != "" ->
          message

        is_binary(reason) and reason != "" ->
          reason

        is_binary(matter["title"]) and String.trim(matter["title"]) != "" ->
          String.trim(matter["title"])

        true ->
          ""
      end

    moment_promoted? =
      match?({:now, _, _}, moment_timing) and
        decision == "briefing" and
        answer["repeats"] != true and
        is_nil(quiet_reason) and
        promoted_fallback_message != ""

    model_decision = decision
    decision = if(moment_promoted?, do: "interrupt", else: decision)
    handoff_message = if(moment_promoted?, do: promoted_fallback_message, else: message)

    item =
      matter
      |> Map.put("urgency", QuietHours.urgency(decision))
      |> Map.put("role", role)
      |> Map.put("decision", decision)
      |> Map.put("reason", reason)
      |> Map.put("assessment", Map.delete(assessment, "reason"))

    cond do
      decision == "unclear" ->
        {:ok, :unclear}

      decision not in RecommendationRenderer.attention_decisions() ->
        {:error, :invalid_attention_decision}

      # Synthetic triggers (`meeting_prep`) and Gmail Promotions rescues
      # (`mentions_your_work`) may never spend obligation or reserve pools:
      # only `signal` is routable (except verified portrait-matched `delight`
      # human moments, which stay non-act and non-reserve).
      signal_only? and decision in ~w(interrupt ask) and moment_kind != "delight" ->
        vetoed =
          assessment
          |> Map.put("model_decision", model_decision)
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
          |> Map.put("model_decision", model_decision)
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
          |> Map.put("model_decision", model_decision)
          |> Map.put("veto", "routine_calendar_reminder_mail")

        {:ok, {:settle, "briefing", vetoed}}

      # Future human moments stay quiet until their scheduled lead/morning
      # wakeup (`ProactiveMoment.due_wake_for/3`). Even if the model emitted
      # `interrupt`, never fire early.
      match?({:future, _date, _at_ms}, moment_timing) ->
        future_assessment =
          assessment
          |> Map.put("quiet_reason", "tracked_future_due")
          |> then(fn map ->
            if model_decision in ~w(interrupt ask signal),
              do:
                map
                |> Map.put("model_decision", model_decision)
                |> Map.put("veto", "future_moment"),
              else: map
          end)

        {:ok, {:settle, "briefing", future_assessment}}

      # Past or stale human moments never interrupt or schedule a wakeup.
      moment_timing == :stale and decision in ~w(interrupt ask signal) ->
        stale_assessment =
          assessment
          |> Map.put("model_decision", model_decision)
          |> Map.put("veto", "stale_moment")

        {:ok, {:settle, "briefing", stale_assessment}}

      # Expired verification codes (> 10 minutes past known receipt time, e.g.
      # delayed behind a provider outage or slow multi-pass screening) settle
      # quietly instead of interrupting across all routable decisions (including
      # signal before code normalization).
      decision in ~w(interrupt ask signal) and answer["code"] == true and
          ProactiveOtpFastPath.freshness(matter, code_freshness_now_ms(now, opts)) == :expired ->
        vetoed =
          assessment
          |> Map.put("code", true)
          |> Map.put("reason", @expired_code_veto_reason)
          |> Map.put("model_decision", model_decision)
          |> Map.put("veto", "expired_code")

        {:ok, {:settle, "briefing", vetoed}}

      # Watched-channel Slack bystander guard: enforces Slack protocol audience
      # invariants (`other_users`, `other_thread`, `unaddressed_group`) in one place.
      (veto = slack_bystander_veto(matter, decision, answer, assessment, opts)) != nil ->
        {:ok, {:settle, "briefing", veto}}

      (decision == "signal" and QuietHours.grounded_signal?(item)) or
          (decision in ~w(interrupt ask) and QuietHours.routable?(item)) ->
        cleaned =
          handoff_message
          |> sanitize_message_links(matter, matters, opts)
          |> Comma.ProviderDisplay.replace_raw_ids(matter)

        cond do
          cleaned == "" or String.length(cleaned) > 900 ->
            {:error, :invalid_attention_decision}

          QuietHours.routable?(item) ->
            {:ok, {:handoff, display_item(item), cleaned}}

          true ->
            {:ok,
             {:settle, "signal",
              Map.merge(assessment, %{"message" => cleaned, "url" => matter["url"]})}}
        end

      decision in ~w(interrupt ask signal) ->
        vetoed =
          assessment
          |> Map.put("model_decision", model_decision)
          |> Map.put("veto", "unroutable")

        {:ok, {:settle, "briefing", vetoed}}

      true ->
        {:ok, {:settle, decision, assessment}}
    end
  end

  def decide(_answer, _matter, _now, _matters, _opts), do: {:error, :invalid_attention_decision}

  defp display_item(%{"linked" => linked} = item),
    do: %{item | "linked" => CommaWeb.ProactiveEvidence.display(linked)}

  defp display_item(item), do: item

  defp code_freshness_now_ms(now, opts) do
    base_ms = DateTime.to_unix(now, :millisecond)

    case Keyword.get(opts, :live_now_ms) do
      ms when is_integer(ms) -> max(base_ms, ms)
      _ -> base_ms
    end
  end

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
          link in ~w(named assigned) or
            (link != "conversation" and is_nil(assessment["continues"]) and
               assessment["reversible"] != false and is_nil(assessment["due"]))

        :other_thread ->
          link in ~w(named assigned) or
            (link != "conversation" and is_nil(assessment["continues"]) and
               not urgent_portrait_duty?)

        :unaddressed_group ->
          link in ~w(named assigned) or
            (link != "conversation" and not grounded_portrait_duty? and
               assessment["reversible"] != false and is_nil(assessment["due"]))

        _ ->
          false
      end

    if veto? do
      assessment
      |> Map.delete("due")
      |> Map.put("role", "reference")
      |> Map.put("link", "subscribed")
      |> Map.put("reason", Map.fetch!(@slack_veto_reasons, audience))
      |> Map.put("model_decision", decision)
      |> Map.put("veto", Atom.to_string(audience))
    end
  end

  defp slack_bystander_veto(matter, "signal", %{"link" => link}, assessment, opts)
       when link in ~w(named assigned) do
    audience =
      ProactiveAttentionSource.slack_audience(matter, Keyword.get(opts, :member_identity))

    if audience in [:other_users, :other_thread, :unaddressed_group] do
      assessment
      |> Map.delete("due")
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
    |> Map.reject(fn {k, _v} ->
      k in ~w(key priorAdvice sourceRef) or (is_binary(k) and String.starts_with?(k, "_"))
    end)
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

  @doc """
  Strips inline Markdown links `[label](url)`, autolinks `<url>`, and bare
  `http(s)://` URLs whose target is not an `https://` URL verified in the
  candidate's evidence. The same checks apply to URLs in a Markdown label.
  Junk-folder bodies never contribute verified URLs; only the matter's own URL
  and verified structured `linked`/`related`/`relatedContext`/`research`/notebook
  URLs qualify.
  """
  def sanitize_message_links(message, matter, matters \\ [], opts \\ [])
      when is_binary(message) do
    allowed = verified_urls(matter, matters, opts)
    marker = unique_strip_marker(message)

    verified? = fn url -> MapSet.member?(allowed, url) and CommaWeb.Proactive.source_url?(url) end

    message
    |> filter_links(verified?, marker)
    |> cleanup_stripped_url_remnants(marker)
    |> String.replace(~r/[ \t]{2,}/, " ")
    |> String.replace(~r/ ([.,;:!?）】，。；、])/u, "\\1")
    |> String.trim()
  catch
    :unsafe_link_label -> ""
  end

  defp filter_links(message, verified?, marker) do
    Regex.replace(
      @sanitize_link_re,
      message,
      fn full, md_label, md_target, auto_target, bare_url ->
        cond do
          md_target != "" ->
            label = filter_links(md_label, verified?, marker)

            cond do
              not verified?.(md_target) -> label
              label == md_label -> full
              # A misleading label on a trusted link invalidates the message and its draft.
              true -> throw(:unsafe_link_label)
            end

          auto_target != "" ->
            if verified?.(auto_target),
              do: full,
              else: marker

          bare_url != "" ->
            clean = Comma.ProactiveText.strip_trailing_url_punct(bare_url)
            punct = String.replace_prefix(bare_url, clean, "")

            if verified?.(clean),
              do: full,
              else: marker <> punct

          true ->
            full
        end
      end
    )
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
    if QuietHours.junk_matter?(matter) do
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
      case QuietHours.parse_due(answer["due"], timezone) do
        nil ->
          nil

        parsed ->
          if not code? and QuietHours.synthetic_clock_due?(parsed, now, matter),
            do: nil,
            else: parsed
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

  @group_via_sender_re ~r/\bvia\b.+<[^>]+>/iu
  @shared_group_mailbox_re ~r/(?:^|[\s<,"])(?:developer|developers|dev|devs|alerts?|ops|sre|infra|eng|engineering|team|all|group|list|monitoring|oncall)@/iu
  @leading_mail_meta_re ~r/^\s*(sender|from|to|subject)\s*:\s*(.*)$/iu

  @doc false
  def mail_addressing(%{"toolkit" => toolkit} = item) when toolkit in ~w(gmail outlook) do
    facts = if is_map(item["facts"]), do: item["facts"], else: %{}

    if outlook_calendar_item?(item, facts) do
      nil
    else
      to_header = extract_non_direct_to_header(item, facts)
      sender = String.trim(to_string(facts["sender"] || facts["from"] || ""))

      cond do
        to_header != "" ->
          "group_or_shared"

        Regex.match?(@group_via_sender_re, sender) ->
          "group_or_shared"

        Regex.match?(@shared_group_mailbox_re, sender) ->
          "group_or_shared"

        true ->
          nil
      end
    end
  end

  def mail_addressing(_item), do: nil

  defp outlook_calendar_item?(%{"toolkit" => "outlook"} = item, facts) do
    item["app"] == "Outlook Calendar" or
      (is_map(facts) and Map.has_key?(facts, "start") and Map.has_key?(facts, "end"))
  end

  defp outlook_calendar_item?(_item, _facts), do: false

  defp extract_non_direct_to_header(item, facts) do
    case String.trim(to_string(facts["to"] || "")) do
      "" ->
        extract_leading_context_to(get_in(item, ["context", "text"]))

      direct ->
        direct
    end
  end

  defp extract_leading_context_to(text) when is_binary(text) do
    text
    |> String.split(~r/\r?\n/)
    |> Enum.reduce_while("", fn line, acc ->
      case Regex.run(@leading_mail_meta_re, line) do
        [_, key, val] ->
          if String.downcase(key) == "to" and String.trim(val) != "",
            do: {:halt, String.trim(val)},
            else: {:cont, acc}

        _ ->
          {:halt, acc}
      end
    end)
  end

  defp extract_leading_context_to(_), do: ""

  defp screening_relationship(
         %{"toolkit" => "gmail", "relationship" => "awaiting_your_reply"},
         "group_or_shared"
       ),
       do: "group_or_shared_inbox"

  defp screening_relationship(
         %{"toolkit" => "gmail", "relationship" => "awaiting_your_reply"},
         _addr
       ),
       do: "in_your_inbox"

  defp screening_relationship(
         %{"toolkit" => "outlook", "relationship" => "your_recent_inbox_and_upcoming_events"},
         "group_or_shared"
       ),
       do: "group_or_shared_inbox"

  defp screening_relationship(item, _addr), do: item["relationship"]

  # Mail age starts at provider receipt. Collection can find an expired code
  # for the first time. An unknown receipt time does not make the mail fresh.
  defp model_view(item, now, member_identity) do
    at = ProactiveAttentionSource.age_from(item)
    facts = item["facts"] || %{}
    addr = mail_addressing(item)

    display_facts =
      if is_map(facts),
        do: Map.drop(facts, ~w(userNames channelNames botUserIds attendees)),
        else: facts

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
      "relationship" => screening_relationship(item, addr),
      "mailAddressing" => addr,
      "recipient" => item["recipient"],
      "recipientName" => recipient_name,
      "mentionedOthers" => mentioned_others,
      "slackAudience" => slack_audience,
      "context" => context,
      "facts" => display_facts,
      "burstCount" => item["burst_count"],
      "related" => item["related"],
      "linked" => CommaWeb.ProactiveEvidence.display(item["linked"]),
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
        sent_at = message_sent_at(message)

        row =
          %{
            "from" => if(message["actor_type"] == "user", do: "member", else: "comma"),
            "text" => text
          }
          |> then(fn map ->
            if is_binary(sent_at),
              do: Map.put(map, "sentAt", sent_at),
              else: map
          end)

        {[row | rows], budget - byte_size(text)}
      end
    end)
    |> elem(0)
  end

  defp message_sent_at(%{"created_at" => at}) when is_integer(at) do
    case DateTime.from_unix(at, :millisecond) do
      {:ok, dt} -> dt |> DateTime.truncate(:second) |> DateTime.to_iso8601()
      _ -> nil
    end
  end

  defp message_sent_at(%{"created_at" => at}) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _offset} -> dt |> DateTime.truncate(:second) |> DateTime.to_iso8601()
      _ -> nil
    end
  end

  defp message_sent_at(_message), do: nil

  defp message_age_ms(%{"created_at" => at}, now_ms) when is_integer(at), do: now_ms - at

  defp message_age_ms(%{"created_at" => at}, now_ms) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _offset} -> now_ms - DateTime.to_unix(dt, :millisecond)
      _ -> nil
    end
  end

  defp message_age_ms(_message, _now_ms), do: nil
end
