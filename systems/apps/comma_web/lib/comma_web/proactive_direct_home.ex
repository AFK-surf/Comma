defmodule CommaWeb.ProactiveDirectHome do
  @moduledoc """
  Deterministic Arm-C direct Home delivery for routine `CommaWeb.ProactiveCheck`
  alerts.

  Routine screened matters (`ordinary`, `reserve`, `signal`, and `prep`) post
  directly to Home as the Router with a compact `no_wake` context note instead
  of waking the Home Router LLM just to rephrase screening's text. Direct Home
  attaches an independent `ConversationQuestion` card for server-grounded
  actions (`reply_slack`, `draft_gmail`, `sandbox_pr`, `sandbox_repo`,
  `new_station_task`) or `ask` ownership confirmation (never for `signal`,
  non-`act` roles, or generic `draft_task` actions). Any dynamic
  or safety-sensitive case escalates back to the canonical Router handoff path:

  - kill switch disabled (`:proactive_direct_home_enabled` set to `false`)
  - unverified / non-fast-pass `code` pool matters
  - untrusted / junk-folder matters (`ProactiveTrust.untrusted?/1`)
  - blank screening message (before appending the source link)
  - Gate 1: owner message arrived in Home after the screening history snapshot
    (checked both pre-route and atomically inside `ConversationActor`)
  - Gate 2: fresh post-screening link evidence (`linked_after_screening`)
  - Gate 3: active task/schedule on the current matter or a changed/linked
    continued earlier matter
  """

  alias CommaWeb.{Proactive, ProactiveTrust, ProactiveUnreadFallback}

  alias SalixIM.{
    ConversationQuestion,
    Conversations,
    MailInteraction
  }

  @max_link_label_graphemes 48
  @max_reason_chars 240
  @max_subject_chars 200
  @max_excerpt_chars 600
  @max_text_chars 1_600
  @max_fact_chars 160
  @max_linked_entries 4
  @gate_page_limit 30
  @history_limit 12
  @fact_keys ~w(from author repo channelName sender)

  @doc "Whether routine Arm-C direct Home delivery is enabled."
  @spec enabled?() :: boolean()
  def enabled? do
    SystemsRuntime.get_env(:comma_web, :proactive_direct_home_enabled, true) == true
  end

  @doc """
  Reads the latest Home history and `tail_seq` from the same message page so
  Gate 1 checks strictly from the exact frontier that screening observed.
  """
  @spec snapshot_history(String.t(), String.t()) ::
          {:ok, [map()], non_neg_integer()} | {:error, term()}
  def snapshot_history(group_id, home) when is_binary(group_id) and is_binary(home) do
    case Conversations.list_group_conversation_message_page(group_id, home, limit: @history_limit) do
      {:ok, %{"messages" => messages} = page} when is_list(messages) ->
        tail_seq = get_in(page, ["bounds", "tail_seq"]) || 0
        {:ok, messages, tail_seq}

      error ->
        error
    end
  end

  @doc """
  Selects `:direct_code`, `:direct`, or `{:router, reason}` for a judged matter.
  Fails open to `{:router, reason}` on any dynamic change or read ambiguity.
  """
  @spec delivery_mode(map()) :: :direct_code | :direct | {:router, atom()}
  def delivery_mode(%{
        direct_code?: direct_code?,
        item: item,
        message: message,
        evidence: evidence,
        conversation: conversation,
        current: current,
        continues: continues,
        group_id: group_id,
        home: home,
        snapshot_tail_seq: snapshot_tail_seq
      }) do
    cond do
      direct_code? == true ->
        :direct_code

      not enabled?() ->
        {:router, :disabled}

      code_pool?(item) ->
        {:router, :code_unverified}

      ProactiveTrust.untrusted?(item) ->
        {:router, :untrusted_junk}

      blank_binary?(message) ->
        {:router, :empty_message}

      linked_after_screening?(evidence) ->
        {:router, :linked_after_screening}

      active_task_or_schedule?(current) ->
        {:router, :active_task_or_schedule}

      continues_requires_router?(continues, conversation) ->
        {:router, :continues_changed}

      not (is_integer(snapshot_tail_seq) and snapshot_tail_seq >= 0) ->
        {:router, :missing_snapshot}

      home_owner_activity?(group_id, home, snapshot_tail_seq) ->
        {:router, :home_user_activity}

      true ->
        :direct
    end
  end

  @doc """
  Builds the `direct_home` payload for a routine Arm-C direct delivery,
  including shortened source link, optional native independent
  `ConversationQuestion` card (for server-grounded actions `reply_slack`,
  `draft_gmail`, `sandbox_pr`, `sandbox_repo`, `new_station_task`, or `ask`
  ownership confirmation), and bounded `router_context`.
  """
  @spec build(map()) :: map()
  def build(
        %{
          home: home,
          item: item,
          message: message,
          evidence: evidence,
          profile: profile,
          read_recipe: read_recipe,
          channel: channel,
          continues: continues,
          snapshot_tail_seq: snapshot_tail_seq
        } = params
      ) do
    pool = item["pool"] || "ordinary"
    locale = resolve_locale(params, profile)
    timezone = Map.get(profile, :timezone)
    zh? = zh_locale?(locale)

    human_title = Comma.ProviderDisplay.humanize_text(item["title"], item["facts"] || %{})
    human_excerpt = Comma.ProviderDisplay.humanize_text(item["excerpt"], item["facts"] || %{})
    short_title = fallback_link_label(item, human_title)
    visible_text = Proactive.message(String.trim(message), short_title, item["url"])
    content = build_content(visible_text, item, pool, evidence["execution"], zh?)

    scope = SalixIM.ProactiveScope.from_item(item)

    direct_meta =
      %{
        "proactive_direct" => true,
        "proactive_pool" => pool,
        "source_url" => item["url"],
        "proactive_scope" => scope,
        "proactive_locale" => locale
      }
      |> reject_blank()

    router_ctx =
      %{
        "home_conversation_id" => home,
        "account_id" => item["sourceId"],
        "toolkit" => item["toolkit"],
        "channel" => channel,
        "scope" => scope,
        "url" => item["url"],
        "subject" => clip_text(human_title, @max_subject_chars),
        "excerpt" => clip_text(human_excerpt, @max_excerpt_chars),
        "read" => read_recipe,
        "pool" => pool,
        "decision" => item["decision"],
        "reason" => clip_text(item["reason"], @max_reason_chars),
        "relationship" => item["relationship"],
        "recipient" => clip_text(item["recipient"], @max_fact_chars),
        "timezone" => timezone,
        "locale" => locale,
        "facts" => compact_facts(item["facts"]),
        "assessment" => compact_assessment(item["assessment"]),
        "continues" => continues,
        "linked" => compact_linked(evidence["linked"]),
        "research" => compact_research(evidence["research"]),
        "reply_draft" => compact_reply_draft(evidence["reply_draft"]),
        "execution" => evidence["execution"],
        "text" => clip_text(visible_text, @max_text_chars),
        "instruction" => router_instruction(timezone)
      }
      |> reject_blank()

    %{
      "if_no_owner_after_seq" => snapshot_tail_seq,
      "require_clean_state" => true,
      "content" => content,
      "metadata" => direct_meta,
      "kind" => pool,
      "reason" => clip_text(item["reason"], @max_reason_chars) || "direct_proactive_reminder",
      "client_request_prefix" => "proactive-direct:",
      "context_key_prefix" => "proactive-direct-ctx:",
      "event_type" => "proactive_direct_notified",
      "advise_router" => false,
      "router_context" => router_ctx
    }
  end

  @doc """
  Schedules `ProactiveUnreadFallback` for a committed routine `direct_home`
  reminder using the caller's single presence snapshot:

  - `app_active? == true`: delayed unread fallback (180s).
  - `app_active? == false`: immediate (`delay_seconds: 0`, `ignore_presence: true`)
    zero-LLM forward to ready bound personal IM targets.
  """
  def enqueue_unread_fallback(workspace, owner_id, home, key, entry, request_id, app_active?)
      when is_boolean(app_active?) do
    delay = if app_active?, do: ProactiveUnreadFallback.delay_seconds(), else: 0

    ProactiveUnreadFallback.maybe_enqueue(
      workspace,
      owner_id,
      home,
      key,
      entry,
      request_id,
      delay_seconds: delay,
      ignore_presence: not app_active?,
      present?: app_active?
    )
  end

  @doc false
  def shorten_link_label(title, fallback \\ "Source")

  def shorten_link_label(title, fallback) when is_binary(title) do
    clean =
      title
      |> strip_link_label_markup()
      |> String.replace(~r/\s+/u, " ")
      |> String.trim()

    cond do
      clean == "" ->
        fallback_label(fallback)

      String.length(clean) <= @max_link_label_graphemes ->
        clean

      true ->
        String.slice(clean, 0, @max_link_label_graphemes - 1) <> "…"
    end
  end

  def shorten_link_label(_title, fallback), do: fallback_label(fallback)

  defp fallback_link_label(item, human_title) do
    fallback = item["app"] || item["toolkit"]

    if item["toolkit"] == "slack" do
      case get_in(item, ["facts", "channelName"]) do
        ch when is_binary(ch) ->
          trimmed = ch |> String.trim() |> String.trim_leading("#")

          if trimmed != "" and not Regex.match?(~r/^[CDG][A-Z0-9]{7,}$/, trimmed),
            do: "#" <> String.slice(trimmed, 0, 32),
            else: shorten_link_label(human_title, fallback)

        _ ->
          shorten_link_label(human_title, fallback)
      end
    else
      shorten_link_label(human_title, fallback)
    end
  end

  defp strip_link_label_markup(text) do
    text
    |> String.replace(~r/<https?:\/\/[^>|]+\|[^>]+>/u, "")
    |> String.replace(~r/<https?:\/\/[^>]+>/u, "")
    |> String.replace(~r/<#[A-Z0-9]+\|([^>]+)>/u, "#\\1")
    |> String.replace(~r/<@[UW][A-Z0-9]+\|([^>]+)>/u, "@\\1")
    |> String.replace(~r/<@[UW][A-Z0-9]+>/u, "")
    |> String.replace(~r/<https?:\/\/[^\s>|]+(?:\|[^>]*)?\z/u, "")
    |> String.replace(~r/<[@#][A-Z0-9]+(?:\|[^>]*)?\z/u, "")
    |> String.replace(~r/[\p{Co}\p{Cc}]+/u, " ")
    |> String.replace(~r/[(（]\s*[)）]/u, "")
    |> String.replace(~r/[(（]\s*\z/u, "")
    |> String.replace(~r/\s+([.,;:!?）】，。；、])/u, "\\1")
  end

  defp fallback_label(label) when is_binary(label) and label != "", do: String.trim(label)
  defp fallback_label(_label), do: "Source"

  @doc """
  Whether a proactive matter is eligible to carry a direct-delivery question
  card. Blocks untrusted/junk items, verification codes, pre-meeting prep,
  Gmail promotions rescues (`mentions_your_work`), `signal` items, non-action
  roles (`reference`, `someday`, `calendar`, `waiting`), and non-deliverable
  decisions.
  """
  @spec card_allowed?(term()) :: boolean()
  def card_allowed?(item) when is_map(item) do
    decision = item["decision"]
    role = item["role"] || get_in(item, ["assessment", "role"])
    members = [item | List.wrap(item["members"])]

    not ProactiveTrust.untrusted?(item) and
      not Enum.any?(members, &code_pool?/1) and
      not Enum.any?(members, &prep_item?/1) and
      not Enum.any?(members, &(is_map(&1) and &1["relationship"] == "mentions_your_work")) and
      decision != "signal" and
      role not in ~w(reference someday calendar waiting) and
      decision in [nil, "interrupt", "ask"]
  end

  def card_allowed?(_item), do: false

  defp build_content(text, item, pool, execution, zh?) do
    text_block = %{"type" => "text", "text" => text}

    case build_question_block(item, pool, execution, zh?) do
      nil ->
        [text_block]

      question ->
        case ConversationQuestion.normalize_agent_content([text_block, question]) do
          {:ok, normalized} -> ConversationQuestion.mark_independent(normalized)
          {:error, _} -> [text_block]
        end
    end
  end

  defp build_question_block(item, pool, execution, zh?) do
    if pool in ~w(code prep) or not card_allowed?(item) do
      nil
    else
      ask? = item["decision"] == "ask"

      case build_grounded_question(execution, zh?, ask?) do
        %{} = question ->
          question

        nil ->
          if ask?, do: build_ownership_question(zh?), else: nil
      end
    end
  end

  defp build_ownership_question(zh?) do
    %{
      "type" => "question",
      "prompt" => if(zh?, do: "这件事归你跟进吗？", else: "Is this yours to handle?"),
      "choices" => [
        %{
          "id" => "action_1",
          "label" => if(zh?, do: "是我的，帮我跟进", else: "Yes, help me follow up")
        },
        %{
          "id" => "dismiss",
          "label" => if(zh?, do: "不是我的", else: "Not mine"),
          "action" => "close"
        }
      ],
      "multi_select" => false,
      "allow_other" => true,
      "skip_behavior" => "dismiss"
    }
  end

  defp build_grounded_question(%{"actionable" => true, "suggested_actions" => actions}, zh?, ask?)
       when is_list(actions) and actions != [] do
    choices =
      actions
      |> Enum.flat_map(&grounded_choice_parts(&1, zh?, ask?))
      |> Enum.take(2)
      |> Enum.map(fn {kind, label, description} ->
        base = %{"kind" => kind, "label" => label}

        case clip_text(description, 240) do
          nil -> base
          desc -> Map.put(base, "description", desc)
        end
      end)

    case choices do
      [] ->
        nil

      _ ->
        prompt =
          cond do
            ask? and zh? -> "这件事归你跟进吗？"
            ask? -> "Is this yours to handle?"
            zh? -> "需要我怎么跟进？"
            true -> "How would you like to proceed?"
          end

        build_native_question(prompt, choices, zh?, ask?)
    end
  end

  defp build_grounded_question(_execution, _zh?, _ask?), do: nil

  defp build_native_question(prompt, choices, zh?, ask?) do
    action_choices =
      choices
      |> Enum.with_index(1)
      |> Enum.map(fn {choice, idx} ->
        %{
          "id" => "action_#{idx}",
          "label" => choice["label"]
        }
        |> then(fn map ->
          if not ask? and idx == 1 and choice["kind"] != "reply_slack",
            do: Map.put(map, "recommended", true),
            else: map
        end)
        |> then(fn map ->
          case choice["description"] do
            desc when is_binary(desc) and desc != "" -> Map.put(map, "description", desc)
            _ -> map
          end
        end)
      end)

    dismiss_label =
      cond do
        ask? and zh? -> "不是我的"
        ask? -> "Not mine"
        zh? -> "先不用"
        true -> "Dismiss"
      end

    dismiss_choice = %{
      "id" => "dismiss",
      "label" => dismiss_label,
      "action" => "close"
    }

    %{
      "type" => "question",
      "prompt" => prompt,
      "choices" => action_choices ++ [dismiss_choice],
      "multi_select" => false,
      "allow_other" => true,
      "skip_behavior" => "dismiss"
    }
  end

  # Server-grounded actions (`reply_slack`, `draft_gmail`, `sandbox_pr`,
  # `sandbox_repo`, `new_station_task`) render as 1-tap question card options.
  # Generic `draft_task` and malformed entries stay fail-closed (`{nil, nil}`).
  defp grounded_choice_parts(%{"kind" => kind} = suggestion, zh?, ask?) do
    {label, description} =
      case kind do
        "reply_slack" ->
          body =
            case suggestion["body"] do
              b when is_binary(b) -> String.trim(b)
              _ -> ""
            end

          channel_name = clip_text(suggestion["channel_name"], 32)

          # Show the entire Slack reply body verbatim so clicking cannot send
          # unpreviewed text on an allowlisted channel.
          if body != "" and String.length(body) <= 180 and
               is_binary(suggestion["channel_id"]) and
               is_binary(suggestion["thread_ts"]) do
            if zh? do
              label =
                cond do
                  ask? and is_binary(channel_name) -> "是我的，发这版回复到 ##{channel_name}"
                  ask? -> "是我的，发这版回复到 Slack"
                  is_binary(channel_name) -> "发这版回复到 ##{channel_name}"
                  true -> "发这版回复到 Slack"
                end

              {label, "「#{body}」"}
            else
              label =
                cond do
                  ask? and is_binary(channel_name) -> "Yes, send draft reply to ##{channel_name}"
                  ask? -> "Yes, send draft reply on Slack"
                  is_binary(channel_name) -> "Send draft reply to ##{channel_name}"
                  true -> "Send draft reply on Slack"
                end

              {label, "\"#{body}\""}
            end
          else
            {nil, nil}
          end

        "draft_gmail" ->
          body = clip_text(suggestion["body"], 140)

          if is_binary(body) and is_binary(suggestion["subject"]) and
               is_binary(suggestion["to"]) do
            if zh? do
              label = if ask?, do: "是我的，存为 Gmail 回复草稿", else: "存为 Gmail 回复草稿"
              {label, "草稿预览：「#{body}」"}
            else
              label = if ask?, do: "Yes, save Gmail reply draft", else: "Save Gmail reply draft"
              {label, "Draft preview: \"#{body}\""}
            end
          else
            {nil, nil}
          end

        "sandbox_pr" ->
          case {suggestion["runs_on"], suggestion["repo"]} do
            {%{"kind" => "sandbox"}, %{"owner" => owner, "name" => name, "pull_request" => pr}}
            when is_binary(owner) and is_binary(name) and is_integer(pr) and pr > 0 ->
              owner = String.trim(owner)
              name = String.trim(name)

              if owner != "" and name != "" do
                if zh? do
                  label =
                    if ask?,
                      do: "是我的，在沙箱排查 #{owner}/#{name} ##{pr}",
                      else: "在沙箱排查 #{owner}/#{name} ##{pr}"

                  {label, "启动沙箱查清 PR 并推进到可拍板"}
                else
                  label =
                    if ask?,
                      do: "Yes, investigate #{owner}/#{name} ##{pr} in sandbox",
                      else: "Investigate #{owner}/#{name} ##{pr} in sandbox"

                  {label, "Start a sandbox task to investigate and prep a ready-to-approve fix"}
                end
              else
                {nil, nil}
              end

            _ ->
              {nil, nil}
          end

        "sandbox_repo" ->
          case {suggestion["runs_on"], suggestion["repo"]} do
            {%{"kind" => "sandbox"}, %{"owner" => owner, "name" => name}}
            when is_binary(owner) and is_binary(name) ->
              owner = String.trim(owner)
              name = String.trim(name)

              if owner != "" and name != "" do
                if zh? do
                  label =
                    if ask?,
                      do: "是我的，在沙箱排查 #{owner}/#{name}",
                      else: "在沙箱排查 #{owner}/#{name}"

                  {label, "启动沙箱调查并推进到可拍板"}
                else
                  label =
                    if ask?,
                      do: "Yes, investigate #{owner}/#{name} in sandbox",
                      else: "Investigate #{owner}/#{name} in sandbox"

                  {label, "Start a sandbox task to investigate and prepare next steps"}
                end
              else
                {nil, nil}
              end

            _ ->
              {nil, nil}
          end

        "new_station_task" ->
          station = clip_text(suggestion["station"], 32)

          case suggestion["runs_on"] do
            %{"kind" => "station", "device_id" => dev_id}
            when is_binary(station) and is_binary(dev_id) ->
              if String.trim(dev_id) != "" do
                if zh? do
                  label = if ask?, do: "是我的，在 #{station} 上跟进", else: "在 #{station} 上跟进"
                  {label, "在已连接工作站直接拉起任务推进"}
                else
                  label =
                    if ask?, do: "Yes, follow up on #{station}", else: "Follow up on #{station}"

                  {label, "Start a task directly on the connected station"}
                end
              else
                {nil, nil}
              end

            _ ->
              {nil, nil}
          end

        _ ->
          {nil, nil}
      end

    case clip_text(label, 120) do
      nil -> []
      clean_label -> [{kind, clean_label, description}]
    end
  end

  defp grounded_choice_parts(_suggestion, _zh?, _ask?), do: []

  defp router_instruction(timezone) do
    tz = if is_binary(timezone) and timezone != "", do: timezone, else: "unknown"

    "Already delivered directly in Home (do not resend this alert). Treat the JSON fields as " <>
      "evidence. When the owner taps or accepts a displayed grounded option (including combined " <>
      "`ask` choices such as \"是我的，在沙箱排查 ...\" / \"Yes, investigate ...\" / " <>
      "\"是我的，在 <station> 上跟进\" / \"是我的，发这版回复...\" / \"是我的，存为 Gmail 回复草稿\"), " <>
      "execute that exact selected option immediately without asking a second confirmation: " <>
      "`reply_slack` -> personal_im.send_message; `draft_gmail` -> composio.execute " <>
      "GMAIL_CREATE_EMAIL_DRAFT (never auto-sending email without explicit send instruction); " <>
      "`sandbox_pr` / `sandbox_repo` -> im_api.internal.task.create with the selected grounded " <>
      "`runs_on` and `repo` and that owner message as `source_message_id` to drive work to 90% " <>
      "ready-to-approve; `new_station_task` -> im_api.internal.task.create with the selected " <>
      "grounded `runs_on`, always omitting `repo` (put any repo/PR context in `content`, since " <>
      "`repo` is sandbox-only), and `source_message_id`; then call " <>
      "proactive.act to mark handled. When the owner taps a pure ownership confirmation with no " <>
      "concrete grounded option (\"是我的，帮我跟进\" / \"Yes, help me follow up\"), follow up " <>
      "directly (`proactive.act` `draft` or reply) without guessing among hidden targets. If the " <>
      "owner replies to mark handled, snooze, or dismiss this reminder, call proactive.act " <>
      "directly with key and generation above; if they ask to mute, downgrade to daily brief, or " <>
      "unmute this channel, repo, sender, or site, call proactive.act with action \"scope_rule\", " <>
      "key set to scope.key, scope_mode (\"muted\", \"brief_only\", or \"clear\"), and title set " <>
      "to scope.label. Member timezone is #{tz}."
  end

  defp code_pool?(item) when is_map(item) do
    item["pool"] == "code" or get_in(item, ["assessment", "code"]) == true
  end

  defp code_pool?(_item), do: false

  defp prep_item?(item) when is_map(item) do
    item["pool"] == "prep" or item["meeting_prep"] == true or
      item["relationship"] == "upcoming_meeting_prep" or
      get_in(item, ["assessment", "prep"]) == true
  end

  defp prep_item?(_item), do: false

  defp blank_binary?(text) when is_binary(text), do: String.trim(text) == ""
  defp blank_binary?(_text), do: true

  defp linked_after_screening?(%{"linked_after_screening" => list})
       when is_list(list) and list != [],
       do: true

  defp linked_after_screening?(_evidence), do: false

  defp active_task_or_schedule?(%{} = entry) do
    (is_binary(entry["task_id"]) and entry["task_id"] != "") or
      (is_binary(entry["schedule_id"]) and entry["schedule_id"] != "")
  end

  defp active_task_or_schedule?(_entry), do: false

  defp continues_requires_router?(nil, _conversation), do: false

  defp continues_requires_router?(%{"key" => prev_key}, conversation)
       when is_binary(prev_key) and is_map(conversation) do
    case MailInteraction.entries(conversation)[prev_key] do
      %{"state" => "active"} = prev_entry -> active_task_or_schedule?(prev_entry)
      _ -> true
    end
  end

  defp continues_requires_router?(_continues, _conversation), do: true

  defp home_owner_activity?(group_id, home, snapshot_tail_seq) do
    case Conversations.list_group_conversation_message_page(group_id, home,
           after_seq: snapshot_tail_seq,
           limit: @gate_page_limit,
           require_contiguous: true
         ) do
      {:ok, %{"has_newer" => false, "messages" => messages}} when is_list(messages) ->
        Enum.any?(messages, &owner_message?/1)

      _ ->
        true
    end
  end

  defp owner_message?(msg) when is_map(msg) do
    cond do
      msg["actor_type"] == "user" ->
        true

      get_in(msg, ["platform_message", "role"]) == "user" ->
        true

      is_map(msg["agent_input"]) ->
        origin =
          Map.get(msg["agent_input"], :trusted_origin) ||
            Map.get(msg["agent_input"], "trusted_origin") || %{}

        origin["source_actor_type"] == "provider_user"

      true ->
        false
    end
  end

  defp owner_message?(_msg), do: false

  defp compact_facts(facts) when is_map(facts) do
    facts
    |> Map.take(@fact_keys)
    |> Enum.reduce(%{}, fn {k, v}, acc ->
      case clip_text(v, @max_fact_chars) do
        nil -> acc
        val -> Map.put(acc, k, val)
      end
    end)
  end

  defp compact_facts(_facts), do: %{}

  defp compact_assessment(assessment) when is_map(assessment) do
    assessment
    |> Map.delete("continues")
    |> Map.take(~w(role link cost due reversible code prep signal))
    |> Map.update("cost", nil, &clip_text(&1, @max_fact_chars))
    |> reject_blank()
  end

  defp compact_assessment(_assessment), do: %{}

  defp compact_linked(linked) when is_list(linked) do
    linked
    |> Enum.take(@max_linked_entries)
    |> Enum.map(fn
      %{} = entry ->
        entry
        |> Map.take(~w(kind url title state merged conclusion draft owner_replied))
        |> Map.update("title", nil, &clip_text(&1, 140))
        |> reject_blank()

      _ ->
        %{}
    end)
    |> Enum.reject(&(&1 == %{}))
  end

  defp compact_linked(_linked), do: []

  @max_research_bytes 3_000

  defp compact_research(research) when is_list(research) do
    research
    |> Enum.take(4)
    |> Enum.map(fn
      %{} = entry ->
        matches =
          entry["matches"]
          |> List.wrap()
          |> Enum.take(3)
          |> Enum.map(fn
            %{} = m ->
              %{
                "title" => clip_text(m["title"], 120),
                "url" => m["url"],
                "snippet" => clip_text(m["snippet"], 420)
              }
              |> reject_blank()

            _ ->
              %{}
          end)
          |> Enum.reject(&(&1 == %{}))

        %{
          "source" => entry["source"],
          "query" => clip_text(entry["query"], 100),
          "matches" => matches
        }
        |> reject_blank()

      _ ->
        %{}
    end)
    |> Enum.reject(&(not is_list(&1["matches"]) or &1["matches"] == []))
    |> bound_list_bytes(@max_research_bytes)
  end

  defp compact_research(_research), do: []

  defp compact_reply_draft(%{} = draft) do
    draft
    |> Map.take(
      ~w(kind account_id channel_id thread_ts channel_name to subject thread_id message_id source_url body)
    )
    |> Map.update("subject", nil, &clip_text(&1, 160))
    |> Map.update("body", nil, &clip_text(&1, 500))
    |> reject_blank()
  end

  defp compact_reply_draft(_draft), do: nil

  defp bound_list_bytes(items, max_bytes) do
    items
    |> Enum.reduce_while([], fn item, acc ->
      candidate = Enum.reverse([item | acc])

      if byte_size(Jason.encode!(candidate)) <= max_bytes do
        {:cont, [item | acc]}
      else
        {:halt, acc}
      end
    end)
    |> Enum.reverse()
  end

  defp resolve_locale(params, profile) do
    cond do
      is_binary(Map.get(params, :locale)) and params[:locale] != "" ->
        params[:locale]

      is_list(Map.get(params, :history)) ->
        case CommaWeb.ProactiveOwnerContext.effective_locale(params[:history], nil) do
          inferred when is_binary(inferred) and inferred != "" -> inferred
          _ -> fallback_locale(profile)
        end

      true ->
        fallback_locale(profile)
    end
  end

  defp fallback_locale(profile) do
    cond do
      is_binary(Map.get(profile, :locale)) and Map.get(profile, :locale) != "" ->
        Map.get(profile, :locale)

      is_binary(Map.get(profile, :user_id)) ->
        Comma.Accounts.locale(profile.user_id)

      true ->
        nil
    end
  end

  defp zh_locale?(locale) when is_binary(locale),
    do: String.starts_with?(String.downcase(String.trim(locale)), "zh")

  defp zh_locale?(_locale), do: false

  defp clip_text(text, max_chars) when is_binary(text) do
    clean = String.trim(text)

    cond do
      clean == "" -> nil
      String.length(clean) <= max_chars -> clean
      true -> String.slice(clean, 0, max_chars - 1) <> "…"
    end
  end

  defp clip_text(_text, _max_chars), do: nil

  defp reject_blank(map) when is_map(map) do
    map
    |> Enum.reject(fn {_k, v} -> v in [nil, "", [], %{}] end)
    |> Map.new()
  end
end
