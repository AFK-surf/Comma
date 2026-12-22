defmodule SalixAgent.Tools.Proactive do
  @moduledoc "Comma-owned attention state. Reads and decisions use existing tools."

  def defs do
    read = %{
      "type" => "object",
      "properties" => %{
        "tool" => %{
          "type" => "string",
          "description" =>
            "composio.execute, im_api.internal.read_conversation, im_api.(feishu|lark).(get_chat_history|get_thread_replies|get_message), recommendation.read, web.search, web.read_pages, or one plugin MCP read: mcp.slack.*, mcp.github.*, mcp.linear.* or mcp.notion.*",
          "pattern" =>
            "^(composio\\.execute|im_api\\.internal\\.read_conversation|im_api\\.(feishu|lark)\\.(get_chat_history|get_thread_replies|get_message)|recommendation\\.read|web\\.(search|read_pages)|mcp\\.(slack|github|linear|notion)\\.[A-Za-z0-9_-]+)$"
        },
        "arguments" => %{"type" => "object"},
        "event_argument" => string(),
        "event_field" => string()
      },
      "required" => ["tool", "arguments"],
      "additionalProperties" => false
    }

    [
      tool(
        "state",
        "Read reminder states, bounded watches, Routine source readiness by provider (`routine_sources`: connected, alias_mismatch with found_aliases, missing, reconnect, or disabled), the automatic message switch, app_active (can the user see Home replies now?), personal_targets (exact reply tool and arguments for reminders when app_active is false) and the notebook Drive path if available. proactive_health reports ok, unknown or stalled with the billing or model issue and start time. Reuse exact keys/generations and linked Task creation receipts. Read source facts through existing Composio or conversation tools; no provider read or write occurs here.",
        %{},
        [],
        :state,
        "read"
      ),
      tool(
        "watch",
        "Follow one matter the user asked about (a pull request, issue, thread, public notice, application, or page) or set a bounded implicit daily public web watch (`implicit: true`) for a concrete, high-stakes open decision the user is actively weighing in chat (e.g. housing lottery/supplement notice, visa, exam, school admission, tax/insurance deadline) with the bundled proactive Loop. Slack, GitHub, Linear and Notion reads use the connected plugin MCP tool (mcp.slack.*, mcp.github.*, mcp.linear.*, mcp.notion.*) with a poll interval. Feishu and Lark reads use bounded `im_api.(feishu|lark).(get_chat_history|get_thread_replies|get_message)` with `connect_id` set to `feishu-member` or `lark-member` and a poll interval. Confirm the follow only after success. Comma already checks connected sources for new arrivals; do not watch them again.\n\nDiscover read schemas with existing tools. Supply a stable key, source_ref, exact read recipe with a pinned account (or internal conversation), and either a provider trigger or a bounded poll interval of 1 minute to 24 hours. Plugin MCP, managed Feishu/Lark, internal and Routine reads have no provider trigger. Implicit watches (`implicit: true`) accept only PII-free public web reads (`web.search` or official-host `web.read_pages`), require `poll_interval_ms: 86400000` (daily), auto-expire via `ends_at_ms` (default 30 days, max 90 days) and `max_runs` (default 6, max 10), are capped at 5 active per owner, and obey the automatic proactive switch and night quiet hours. Optional related read binds a field from the primary result for a thread/context read. This is enrollment, not another Task or permission to write to a source.",
        %{
          "key" => %{
            "type" => "string",
            "minLength" => 1,
            "maxLength" => 80,
            "pattern" => "^[a-z0-9_-]{1,80}$",
            "description" =>
              "Stable lowercase slug using only a-z, 0-9, _ or - (no colons or spaces)."
          },
          "intent" => string(),
          "source_ref" => string(),
          "source" => read,
          "related" => read,
          "implicit" => %{"type" => "boolean"},
          "ends_at_ms" => %{"type" => "integer"},
          "max_runs" => %{"type" => "integer", "minimum" => 1, "maximum" => 20},
          "poll_interval_ms" => %{
            "type" => "integer",
            "minimum" => 60_000,
            "maximum" => 86_400_000
          },
          "trigger" => %{
            "type" => "object",
            "properties" => %{"slug" => string(), "config" => %{"type" => "object"}},
            "required" => ["slug"],
            "additionalProperties" => false
          }
        },
        ~w(key intent source_ref source),
        :watch,
        "write"
      ),
      tool(
        "act",
        "Update proactive matter and reminder state: track, remind, notify, quiet, snooze, draft, handled, link_task, resume, source, scope_rule or quiet_window. Send replies through normal authorized reply tools, never through this state tool.\n\nUse track to record a freshly read source and observation without sending any message. Use remind with source_ref, observation_id, title, exact read recipe and future run_at to create an explicit reminder at a time the user chose. After a background handoff, record your decision on its key before replying: notify records that you alerted the user about the matter, quiet records why you stay quiet (when evidence screening did not have shows the matter is already resolved or answered), and snooze with a reason rechecks the matter at run_at. Apply the user's reply to the same canonical reminder across App/Telegram/WeChat: draft starts the offered work in a Task, snooze reminds later, handled ends it, and link_task or resume repair state. Supply its key from state, handoff evidence, or watch key; snooze takes future Unix milliseconds run_at. Use source to inspect its fresh source. Use scope_rule with key (`slack_channel:<id>`, `feishu_chat:<oc_...>`, `lark_chat:<oc_...>`, `github_repo:<owner/repo>`, `mail_sender:<email>`, or `site_host:<host>`) and scope_mode (`muted`, `brief_only`, or `clear`) when the owner asks to mute, downgrade to daily brief, or unmute a channel, group chat, repository, sender, or site (inspect active keys via reminder context `scope` or proactive.state `sources`/`scope_rules`). Use quiet_window with quiet_until_at (ISO-8601 or Unix ms, max 7 days), optional quiet_from_at (ISO-8601 or Unix ms, for future windows), optional reason, or clear: true when the owner announces leave, travel, or focus time. A new window replaces the ones it overlaps and keeps the others. To end or move one of several, read quiet_windows from proactive.state and clear exactly that one with its quiet_from_at and quiet_until_at; clear without them removes every window. If an unquoted reply has several possible subjects, ask which one: omitting key only resolves a single active reminder. Handled does not close an external issue or complete a Task. Confirm only after success.",
        %{
          "action" => %{
            "type" => "string",
            "enum" =>
              ~w(track remind notify quiet handled snooze draft link_task resume source scope_rule quiet_window)
          },
          "scope_mode" => %{
            "type" => "string",
            "enum" => ~w(muted brief_only clear)
          },
          "quiet_until_at" => %{
            "oneOf" => [
              %{"type" => "integer"},
              %{"type" => "string", "minLength" => 1, "maxLength" => 64}
            ],
            "description" =>
              "ISO-8601 timestamp or Unix milliseconds when the temporary quiet window ends (max 7 days)."
          },
          "quiet_from_at" => %{
            "oneOf" => [
              %{"type" => "integer"},
              %{"type" => "string", "minLength" => 1, "maxLength" => 64}
            ],
            "description" =>
              "Optional ISO-8601 timestamp or Unix milliseconds when the temporary quiet window starts (defaults to now; may be in the future)."
          },
          "clear" => %{
            "type" => "boolean",
            "description" =>
              "Set true with action=quiet_window to clear the window that quiet_from_at and quiet_until_at name exactly, or every active or scheduled one when both are omitted."
          },
          "source_ref" => string(),
          "observation_id" => string(),
          "title" => string(),
          "url" => %{"type" => "string", "maxLength" => 65_536},
          "read" => read,
          "key" => string(),
          "generation" => %{"type" => "integer", "minimum" => 1},
          "run_at" => %{"type" => "integer"},
          "task_id" => string(),
          "reason" => string()
        },
        ~w(action),
        :act,
        "write"
      ),
      tool(
        "thread",
        "Correct one thread the user may have left open, as proactive.state lists it in open_threads and the notebook shows it: resolved when the user says it is done, dismissed when it is not theirs or not worth following (it does not come back), open to list it again. Use its exact id. Confirm only after success.",
        %{
          "id" => string(),
          "status" => %{"type" => "string", "enum" => ~w(open resolved dismissed)}
        },
        ~w(id status),
        :thread,
        "write"
      )
    ]
  end

  def state(args, ctx), do: call(:state, args, ctx)
  def watch(args, ctx), do: call(:watch, args, ctx)
  def act(args, ctx), do: call(:act, bind_request_id(args, ctx), ctx)
  def thread(args, ctx), do: call(:thread, args, ctx)

  # The runtime's tool_call_id is the idempotency key (as in `Tools.Compute`):
  # a crash-replay of the same tool call stays idempotent, and a new call never
  # collides with a handoff's or an earlier command's request_id. The model
  # never supplies request_id. A retried decision on the same observation is
  # deduplicated by the matter itself (`SalixIM.MailInteraction`).
  defp bind_request_id(args, ctx) when is_map(args) and is_map(ctx) do
    case Map.get(ctx, :tool_call_id) || Map.get(ctx, "tool_call_id") do
      tool_call_id when is_binary(tool_call_id) and tool_call_id != "" ->
        request_id =
          "proactive:" <>
            (:crypto.hash(:sha256, tool_call_id) |> Base.url_encode64(padding: false))

        Map.put(args, "request_id", request_id)

      _ ->
        raise "proactive.act requires tool_call_id"
    end
  end

  defp bind_request_id(_args, _ctx), do: raise("proactive.act requires tool_call_id")

  defp call(operation, args, ctx) do
    module = SystemsRuntime.get_env(:salix_agent, :proactive_adapter)
    if is_nil(module), do: raise("Comma proactive controls are unavailable")

    case apply(module, operation, [args, ctx]) do
      {:ok, result} ->
        Jason.encode!(result)

      {:error, reason} ->
        raise "Proactive #{operation} failed: #{inspect(reason)}" <> hint(reason)
    end
  end

  # The Router must tell the owner why a follow is not active and what fixes it.
  defp hint(:consented_source_required),
    do:
      ". The user has not connected this source through its Comma plugin, or the pinned account is not theirs. An account from composio.request_connection cannot be watched; ask the user to connect the plugin in Plugins."

  defp hint(:proactive_source_required),
    do:
      ". This read cannot be watched. Use a plugin MCP read (mcp.slack.*, mcp.github.*, mcp.linear.*, mcp.notion.*), a bounded managed Feishu/Lark read (im_api.feishu.* / im_api.lark.* with connect_id feishu-member / lark-member), a supported Composio read, web.search, web.read_pages, an internal conversation or recommendation.read."

  defp hint(:proactive_trigger_unavailable),
    do: ". This source has no provider trigger here; use poll_interval_ms instead."

  defp hint(:comma_home_router_required),
    do: ". Only the user's Home Router session can enroll a watch."

  defp hint(:invalid_proactive_watch),
    do:
      ". Check key (a-z, 0-9, _ or -), source_ref, intent, and either poll_interval_ms (60000-86400000) or a trigger."

  defp hint(:implicit_watch_limit_reached),
    do:
      ". The user already has 5 active automatic follow-up watches. Retire an obsolete one with loop.delete before adding another."

  defp hint(:invalid_implicit_watch),
    do:
      ". Implicit watches accept only PII-free public web reads (web.search or non-repost official web.read_pages), require poll_interval_ms 86400000 (daily), no trigger, ends_at_ms within 90 days, and max_runs 1..10."

  defp hint(:station_task_use_send_message),
    do:
      ". This matter is already a station chat (Monoid / still.fail). Do not create a Draft Task; send the user's answer into its conversation_id with im_api.internal.send_message and mark the matter handled with proactive.act."

  defp hint(:invalid_proactive_scope),
    do:
      ". Use a valid canonical scope key (`slack_channel:<id>`, `feishu_chat:<oc_...>`, `lark_chat:<oc_...>`, `github_repo:<owner/repo>`, `mail_sender:<email>`, or `site_host:<host>`) from the reminder's `scope` or `proactive.state`, and scope_mode `muted`, `brief_only`, or `clear`."

  defp hint(:invalid_proactive_quiet_window),
    do:
      ". Supply quiet_until_at as a future ISO-8601 timestamp or Unix ms (at most 7 days after quiet_from_at/now), or clear: true, with both or neither of quiet_from_at and quiet_until_at."

  defp hint(:proactive_quiet_window_capacity),
    do:
      ". The user already has 8 active or scheduled quiet windows. Set one that covers several of them, or clear them first."

  defp hint(:proactive_quiet_window_not_found),
    do:
      ". No active or scheduled quiet window has that quiet_from_at and quiet_until_at. Copy both from quiet_windows in proactive.state."

  defp hint(:proactive_quiet_window_ambiguous),
    do:
      ". Several quiet windows start and end within those seconds. Copy from_ms and until_ms of the one to clear, in Unix milliseconds, from quiet_windows in proactive.state."

  defp hint(_reason), do: ""

  defp string, do: %{"type" => "string", "minLength" => 1, "maxLength" => 1000}

  defp tool(name, description, properties, required, function, safety),
    do:
      {"proactive." <> name, description,
       %{
         "type" => "object",
         "properties" => properties,
         "required" => required,
         "additionalProperties" => false
       }, Function.capture(__MODULE__, function, 2), 30, [safety: safety]}
end
