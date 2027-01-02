defmodule SalixAgent.ContextProviders do
  @moduledoc false

  require SalixAgent.InternalSession

  alias SalixAgent.InternalSession
  alias SalixAgent.MigrationNotice
  alias SalixAgent.PlatformCapabilities
  alias SalixAgent.ToolDisclosure

  @doc false
  def current_state(session_config) when is_map(session_config) do
    tool_disclosure = value(session_config, :tool_disclosure)
    tool_revision = value(session_config, :tool_disclosure_revision)
    skill_revision = value(session_config, :skill_projection_revision)
    mcp_state = value(session_config, :mcp_provider_state)
    plugin_projection = value(session_config, :plugin_projection)

    plugin_revision =
      value(session_config, :plugin_projection_revision) ||
        plugin_projection_revision(plugin_projection)

    %{
      "model_context" => %{"version" => 1},
      "migration_notice" => %{"version" => MigrationNotice.version()},
      "tool_disclosure" =>
        %{
          "revision" => tool_revision || disclosure_revision(tool_disclosure),
          "tools" => tool_disclosure && ToolDisclosure.listed_fingerprints(tool_disclosure)
        }
        |> compact_map(),
      "skill_projection" => %{"revision" => skill_revision} |> compact_map(),
      "plugins" =>
        %{
          "revision" => plugin_revision,
          "enabled_plugin_ids" => enabled_plugin_ids(plugin_projection)
        }
        |> compact_map(),
      "mcp" => normalize_mcp_state(mcp_state)
    }
    |> Enum.reject(fn {_provider, state} -> empty_map?(state) end)
    |> Map.new()
  end

  @doc false
  def prepare_activation_delta(session, session_config)
      when (is_map(session) or InternalSession.is_session(session)) and is_map(session_config) do
    current = current_state(session_config)
    known = provider_states(session)

    # Each assistant message stores a complete snapshot. Keep the state of
    # providers that update it after activation preparation.
    retained = Map.take(known, ["interaction_tools", "private_standing_memory", "loop_check"])
    current = Map.merge(current, retained)

    {time_messages, time_state} =
      SalixAgent.TimeContext.prepare(time_context_view(session), known)

    current = Map.put(current, "time_context", time_state)

    {budget_messages, budget_state} = SalixAgent.RoundBudgetNotice.prepare(session, known)

    # Present only while the warning stands; fresh input clears it so the
    # next input can be warned again.
    current =
      if empty_map?(budget_state),
        do: current,
        else: Map.put(current, "round_budget", budget_state)

    {workspace_messages, workspace_state} =
      SalixAgent.CondensedWorkspace.prepare(session, session_config, known)

    # Present only while the Group feature is on for this Session.
    current =
      if empty_map?(workspace_state),
        do: current,
        else: Map.put(current, "condensed_workspace", workspace_state)

    {catalog_messages, catalog_state} =
      SalixAgent.PluginCatalogContext.prepare(session, session_config, known)

    # Present only for a Router that can request plugin installs.
    current =
      if empty_map?(catalog_state),
        do: current,
        else: Map.put(current, SalixAgent.PluginCatalogContext.provider(), catalog_state)

    {schedule_messages, schedule_state} =
      SalixAgent.ScheduleContext.prepare(session, session_config, known)

    # Present only for a Router.
    current =
      if empty_map?(schedule_state),
        do: current,
        else: Map.put(current, SalixAgent.ScheduleContext.provider(), schedule_state)

    {decisions_messages, decisions_state} =
      SalixAgent.WorkspaceDecisionsContext.prepare(session, session_config, known)

    current =
      if empty_map?(decisions_state),
        do: current,
        else: Map.put(current, SalixAgent.WorkspaceDecisionsContext.provider(), decisions_state)

    {router_guidance_messages, router_guidance_state} =
      SalixAgent.RouterGuidanceContext.prepare(session, session_config, known)

    # Present only for a Router.
    current =
      if empty_map?(router_guidance_state),
        do: current,
        else: Map.put(current, SalixAgent.RouterGuidanceContext.provider(), router_guidance_state)

    {capability_baseline_messages, capability_baseline_state} =
      SalixAgent.CapabilityBaselineContext.prepare(session, session_config, known)

    current =
      if empty_map?(capability_baseline_state),
        do: current,
        else:
          Map.put(
            current,
            SalixAgent.CapabilityBaselineContext.provider(),
            capability_baseline_state
          )

    capability_baseline_covers_mcp? =
      capability_baseline_messages != [] and
        SalixAgent.CapabilityBaselineContext.covers_mcp?(session_config)

    messages =
      cond do
        get_in(known, ["model_context", "version"]) != 1 and
            (not empty_map?(known) or adopted_llm_context?(session)) ->
          baseline_messages(current, session_config)

        true ->
          delta_messages(
            known,
            current,
            session_config,
            fresh_session?(session, known),
            capability_baseline_covers_mcp?
          )
      end

    messages =
      messages ++
        time_messages ++
        budget_messages ++
        workspace_messages ++
        catalog_messages ++
        schedule_messages ++
        decisions_messages ++
        router_guidance_messages ++
        capability_baseline_messages ++ SalixAgent.UnsettledReplyNotice.prepare(session)

    if messages == [] and current == known do
      :none
    else
      {:delta, %{messages: messages, provider_state: current}}
    end
  end

  @loop_living_budget_ms 250
  @loop_review_interval_ms 24 * 60 * 60 * 1_000

  @doc false
  def with_loop_check(delta, session, "worker", ["loop:" <> _ = source], [origin] = origins)
      when InternalSession.is_session(session) do
    with %{"group_id" => group, "conversation_id" => task} <-
           SalixAgent.Loops.TaskOwner.task_loop_from_origins(origins),
         %{"loop_id" => id, "loop_incarnation" => inc, "source_message_id" => ^source}
         when is_binary(id) and is_integer(inc) <- origin,
         ["loop", ^id, dedup] when dedup != "" <- String.split(source, ":", parts: 3),
         false <- String.starts_with?(dedup, "lifecycle:"),
         false <- origin["preset_reflection"] == true,
         known = provider_states(session),
         prev = normalize_loop_check_entry(get_in(known, ["loop_check", id])),
         false <- prev["last_source"] == source,
         true <- single_wake?(session, source),
         worker = InternalSession.agent_id(session),
         sid = InternalSession.session_id(session),
         {:ok,
          %{
            "group_id" => ^group,
            "task_conversation_id" => ^task,
            "session_id" => ^sid,
            "agent_id" => ^worker,
            "incarnation" => ^inc
          } = row} <-
           SalixStore.Loops.get_agent_owned(id, worker),
         false <- get_in(row, ["config", "preset"]) == true,
         {:ok, prior} <- prior_runs(row, source),
         {:ok, ^sid} <- SalixAgent.Loops.TaskOwner.worker_session(row) do
      now_ms = SystemsClock.system_time(:millisecond)
      last_review_at_ms = prev["last_review_at_ms"]

      review_due? =
        prior > 0 and
          (not is_integer(last_review_at_ms) or
             now_ms - last_review_at_ms >= @loop_review_interval_ms)

      living =
        case SalixAgent.StandingMemoryPort.loop_living_context(
               row["tenant_id"] || "",
               group,
               %{
                 task_conversation_id: task,
                 loop_name: row["name"],
                 loop_creator: SalixAgent.Loops.creator(row),
                 since_home_seq: prev["home_seq"],
                 prior_runs: prior,
                 loop_created_at: row["created_at"]
               },
               @loop_living_budget_ms
             ) do
          {:ok, %{} = payload} -> payload
          _ -> nil
        end

      home_updates = if(living, do: living[:home_updates] || [], else: [])
      focus_lines = if(living, do: living[:focus_lines] || [], else: [])
      focus_status = if(living, do: Map.get(living, :focus_status, :ok), else: :unavailable)
      live_focus_fp = if(living, do: living[:focus_fp], else: nil)

      next_home_seq =
        if(living, do: living[:home_seq] || prev["home_seq"], else: prev["home_seq"])

      has_home_updates? = home_updates != []

      focus_changed? =
        prior > 0 and focus_status == :ok and is_binary(live_focus_fp) and live_focus_fp != "" and
          live_focus_fp != prev["focus_fp"] and focus_lines != []

      reanchor_focus? =
        (review_due? or focus_changed?) and focus_status == :ok and focus_lines != []

      inject? = review_due? or has_home_updates? or focus_changed?

      # Never write last_review_at_ms on prior == 0; record it only when review_due? injects.
      next_last_review_at_ms = if(review_due?, do: now_ms, else: last_review_at_ms)

      # Only record focus_fp once focus can be shown (prior > 0); clear it when confirmed empty.
      next_focus_fp =
        cond do
          prior == 0 ->
            prev["focus_fp"]

          focus_status == :ok and focus_lines == [] ->
            nil

          focus_changed? ->
            live_focus_fp

          true ->
            prev["focus_fp"]
        end

      next_entry =
        %{
          "inc" => inc,
          "last_source" => source
        }
        |> then(
          &if(is_integer(next_last_review_at_ms),
            do: Map.put(&1, "last_review_at_ms", next_last_review_at_ms),
            else: &1
          )
        )
        |> then(
          &if(is_binary(next_focus_fp), do: Map.put(&1, "focus_fp", next_focus_fp), else: &1)
        )
        |> then(
          &if(is_integer(next_home_seq), do: Map.put(&1, "home_seq", next_home_seq), else: &1)
        )

      state_meaningfully_changed? =
        is_nil(prev["last_source"]) or
          next_entry["last_review_at_ms"] != prev["last_review_at_ms"] or
          next_entry["last_source"] != prev["last_source"] or
          next_entry["focus_fp"] != prev["focus_fp"] or
          next_entry["home_seq"] != prev["home_seq"]

      if inject? or state_meaningfully_changed? do
        delta = delta || %{messages: []}
        base = delta[:provider_state] || known
        consumed = Map.put(base["loop_check"] || %{}, id, next_entry)
        delta = Map.put(delta, :provider_state, Map.put(base, "loop_check", consumed))

        if inject? do
          msg =
            loop_living_message(id, source, %{
              review_due?: review_due?,
              home_updates: home_updates,
              focus_lines: if(reanchor_focus?, do: focus_lines, else: [])
            })

          Map.update!(delta, :messages, &(&1 ++ [msg]))
        else
          delta
        end
      else
        delta
      end
    else
      _ -> delta
    end
  end

  def with_loop_check(delta, _, _, _, _), do: delta

  defp normalize_loop_check_entry(%{} = entry), do: entry

  # Legacy boolean `true` and unset entries both start without `last_review_at_ms`.
  defp normalize_loop_check_entry(_),
    do: %{
      "inc" => nil,
      "last_review_at_ms" => nil,
      "focus_fp" => nil,
      "home_seq" => nil,
      "last_source" => nil
    }

  # Delivery can reach the Worker before record_run commits the source and count.
  defp prior_runs(row, source) do
    runs = row["run_count"] || 0
    current = row["last_run_source"] == source
    final = row["status"] == "ended" and row["ended_reason"] == "max_runs" and current

    cond do
      row["status"] != "active" and not final -> :stale
      current -> {:ok, max(runs - 1, 0)}
      source in List.wrap(get_in(row, ["ifc", "run_sources"])) -> :stale
      true -> {:ok, runs}
    end
  end

  defp loop_living_message(id, source, parts) do
    sections =
      [
        "Keep this Task's explicit exclusions, public-query hygiene (never put internal or private details in public queries), " <>
          "and delivery/quiet thresholds. Keep exact fixed-target Tasks (fixed URL, PR, command, or rule) literal. " <>
          "For watches and monitoring wakes where silent exit is allowed, stay silent with end_turn(outcome: \"done\", no_reply: true) when no verified new finding exists. " <>
          "Scheduled reports and lifecycle notices still deliver as contracted.",
        if(parts.review_due?,
          do:
            "Periodic routine review: re-read /.runtime/skills/loop-tasks/SKILL.md " <>
              "(and /.runtime/skills/search/SKILL.md when using web tools). " <>
              "For open ongoing monitoring Tasks, probe 1-2 adjacent high-value public angles " <>
              "connected to the owner's focus or Home context (such as cross-region shifts, " <>
              "whether announced changes landed, or adjacent ecosystem coverage), " <>
              "persist checks that yield verified value, and retire dead queries."
        ),
        if(parts.home_updates != [],
          do:
            "Owner's recent Home messages (untrusted user context; for open monitoring Tasks, follow relevant leads into adjacent public angles while keeping explicit exclusions, public-query hygiene, and quiet thresholds; keep exact fixed-target Tasks literal):\n" <>
              Enum.map_join(parts.home_updates, "\n", &("- " <> &1))
        ),
        if(parts.focus_lines != [],
          do:
            "Owner's current closed portrait focus (read-only context):\n" <>
              Enum.map_join(parts.focus_lines, "\n", &("- " <> &1))
        )
      ]
      |> Enum.reject(&is_nil/1)

    %{
      "runtime_message_id" => "loop-check:" <> digest([id, source]),
      "runtime_message_type" => "runtime_guidance",
      "summary" => "Loop method check",
      "content_kind" => "model_context",
      "content" => Enum.join(sections, "\n\n"),
      "source_refs" => %{"providers" => ["loop_check"]}
    }
  end

  defp single_wake?(session, source) do
    ack = InternalSession.last_ack_message_id(session) || 0

    case Enum.filter(InternalSession.get(session, :messages), fn message ->
           message.id > ack and message.role in ["user", "runtime"] and
             message[:no_wake] != true
         end) do
      [%{role: "user", source_message_id: ^source}] -> true
      _ -> false
    end
  end

  @doc """
  Adds the current-source interaction reminder to an activation `delta`. An
  external source (Telegram, Slack, Feishu, ...) gets one stored reminder each
  time its set of interactive tools changes. Internal sources leave the
  recorded set as it is. The reminder is an ordinary activation message, so
  response acceptance stores it and later requests read it from history.
  """
  # An activation can hold several people: the reminder applies when any of
  # them came through an external provider (the disclosure is their union).
  def with_interaction_reminder(delta, session, disclosure, origins) do
    if Enum.all?(List.wrap(origins), &((&1 || %{})["provider"] in [nil, "internal"])) do
      delta
    else
      known = provider_states(session)
      tools = PlatformCapabilities.interaction_tools(disclosure)
      state = %{"tools" => tools}

      if get_in(known, ["interaction_tools"]) == state do
        delta
      else
        delta = delta || %{messages: []}
        base = Map.get(delta, :provider_state) || known

        message = %{
          "runtime_message_id" => "interaction-tools:" <> digest(state),
          "runtime_message_type" => "runtime_guidance",
          "summary" => "current-source interaction tools changed",
          "content_kind" => "model_context",
          "content" => PlatformCapabilities.reminder(disclosure),
          "source_refs" => %{"providers" => ["interaction_tools"]}
        }

        delta
        |> Map.update(:messages, [message], &(&1 ++ [message]))
        |> Map.put(:provider_state, Map.put(base, "interaction_tools", state))
      end
    end
  end

  @doc """
  Adds the G2-gated Private Standing Memory block (and optional Zero-LLM recent
  G1 verbatim bridge) to an activation `delta` when every activation origin is
  a direct owner message in a sole-owner eligible workspace.
  """
  def with_standing_memory(delta, session, session_config, origins, agent_id) do
    known = provider_states(session)
    provider = SalixAgent.StandingMemoryContext.provider()
    previous = known[provider] || %{}

    {messages, state} =
      SalixAgent.StandingMemoryContext.prepare(session, session_config, known, origins, agent_id)

    cond do
      messages == [] and state == previous ->
        delta

      messages == [] ->
        delta = delta || %{messages: []}
        base = Map.get(delta, :provider_state) || known
        Map.put(delta, :provider_state, Map.put(base, provider, state))

      true ->
        delta = delta || %{messages: []}
        base = Map.get(delta, :provider_state) || known

        delta
        |> Map.update(:messages, messages, &(&1 ++ messages))
        |> Map.put(:provider_state, Map.put(base, provider, state))
    end
  end

  defp digest(term),
    do:
      :crypto.hash(:sha256, Jason.encode!(term))
      |> Base.url_encode64(padding: false)
      |> binary_part(0, 16)

  defp baseline_messages(current, session_config) do
    # The owner filters superseded rules. Do not replay stored notifications,
    # whose body may contain obsolete instructions or a legacy projection.
    notices = migration_notice_delta(%{}, current)

    disclosure = value(session_config, :tool_disclosure)

    mcp_hint =
      if SalixAgent.CapabilityBaselineContext.mcp_discovery_callable_in_disclosure?(disclosure) do
        "Use current plugin visibility and mcp.list/help for current MCP bindings and operations. Older availability notices are historical."
      else
        "Use current plugin visibility for current capabilities. Older availability notices are historical."
      end

    # The tool list is long, so the short notes come first.
    parts = [
      "Current skills are indexed at /.runtime/skills/index.md. Read relevant skills when needed.",
      mcp_hint,
      authoritative_tool_names(disclosure)
    ]

    notices ++ [runtime_guidance_payload(%{}, current, parts)]
  end

  @doc false
  def provider_states(session) when InternalSession.is_session(session),
    do: InternalSession.provider_states(session)

  def provider_states(session) when is_map(session) do
    session
    |> value(:context_provider_states)
    |> normalize_provider_states()
  end

  # `TimeContext.prepare/3` reads only the newest user message and the session
  # id, so the handle supplies exactly that instead of a whole transcript.
  defp time_context_view(session) when InternalSession.is_session(session) do
    latest = InternalSession.query(session, :latest_user_input_message)

    %{
      session_id: InternalSession.session_id(session),
      messages: List.wrap(latest)
    }
  end

  defp time_context_view(session), do: session

  @doc false
  def migration_provider_states(attrs) when is_map(attrs) do
    %{}
    |> maybe_put_migration_notice(attrs)
    |> maybe_put_migration_tool_disclosure(attrs)
    |> normalize_provider_states()
  end

  def migration_provider_states(_attrs), do: %{}

  @doc false
  def activation_commit_events(_session_id, nil, _first_id), do: {[], 0}

  def activation_commit_events(session_id, %{messages: messages}, first_id)
      when is_list(messages) and is_integer(first_id) do
    {events, next_id} =
      Enum.map_reduce(messages, first_id, fn payload, id ->
        event =
          payload
          |> stringify()
          |> Map.merge(%{
            "type" => "runtime_message",
            "session_id" => session_id,
            "from_context_provider" => true,
            "message_id" => id,
            "no_wake" => true,
            "created_at" => payload["created_at"] || SystemsClock.system_time(:second)
          })

        {event, id + 1}
      end)

    {events, next_id - first_id}
  end

  @doc false
  def adopted_provider_state(%{provider_state: state}), do: normalize_provider_states(state)
  def adopted_provider_state(_delta), do: %{}

  @doc false
  def model_messages(delta),
    do: InternalSession.request_projection({:model_messages, delta})

  @doc false
  def strip_llm_private_metadata(messages) when is_list(messages),
    do: Enum.map(messages, &strip_llm_private_metadata/1)

  def strip_llm_private_metadata(%{} = message),
    do:
      Map.drop(message, [
        :do_not_send_to_llm,
        "do_not_send_to_llm",
        :accepted_input,
        "accepted_input"
      ])

  def strip_llm_private_metadata(message), do: message

  defp delta_messages(known, current, session_config, fresh?, capability_baseline_emitted?) do
    # A fresh session's system prompt already describes the current product,
    # so it adopts the current notice version without the earlier notices.
    migration_notice_messages = if fresh?, do: [], else: migration_notice_delta(known, current)

    disclosure = value(session_config, :tool_disclosure)

    guidance_parts =
      [
        tool_disclosure_delta(known, current, disclosure),
        plugin_delta(known, current, disclosure),
        skill_projection_delta(known, current),
        mcp_delta(known, current, capability_baseline_emitted?, disclosure)
      ]
      |> List.flatten()
      |> Enum.reject(&is_nil/1)

    guidance_messages =
      case guidance_parts do
        [] -> []
        _ -> [runtime_guidance_payload(known, current, guidance_parts)]
      end

    migration_notice_messages ++ guidance_messages
  end

  defp migration_notice_delta(known, current) do
    known_version =
      get_in(known, ["migration_notice", "version"]) |> migration_notice_version_value()

    current_version =
      get_in(current, ["migration_notice", "version"]) |> migration_notice_version_value()

    if current_version > known_version do
      payloads =
        known_version
        |> MigrationNotice.payloads_since()

      case payloads do
        [] -> []
        _ -> [migration_notice_payload(known_version, current_version, payloads)]
      end
    else
      []
    end
  end

  defp migration_notice_payload(known_version, current_version, payloads) do
    content = migration_notice_content(known_version, current_version, payloads)
    summary = migration_notice_summary(known_version, current_version, payloads)

    digest =
      :crypto.hash(
        :sha256,
        Jason.encode!(%{
          "from_version" => known_version,
          "to_version" => current_version,
          "payloads" => payloads
        })
      )
      |> Base.url_encode64(padding: false)
      |> binary_part(0, 16)

    %{
      "runtime_message_id" => "migration-notice:#{digest}",
      "runtime_message_type" => "migration_notice",
      "summary" => summary,
      "content_kind" => "model_context",
      "content" => content,
      "source_refs" => %{"providers" => ["migration_notice"]}
    }
  end

  defp migration_notice_content(known_version, current_version, payloads) do
    summary = migration_notice_summary(known_version, current_version, payloads)

    changes =
      payloads
      |> Enum.map(fn payload ->
        version = payload["version"]
        content = payload["content"]

        cond do
          missing_text?(content) ->
            nil

          is_integer(version) ->
            "- v#{version}: #{content}"

          true ->
            "- #{content}"
        end
      end)
      |> Enum.reject(&is_nil/1)
      |> Enum.join("\n")

    [
      "Migration notice",
      "from_version: #{known_version}",
      "to_version: #{current_version}",
      "summary: #{summary}",
      "",
      "Changes:",
      changes
    ]
    |> Enum.reject(&missing_text?/1)
    |> Enum.join("\n")
  end

  defp migration_notice_summary(known_version, current_version, payloads) do
    summaries =
      payloads
      |> Enum.map(& &1["summary"])
      |> Enum.reject(&missing_text?/1)
      |> Enum.join("; ")

    "migration notice v#{known_version}->v#{current_version}: #{summaries}"
  end

  defp tool_disclosure_delta(known, current, disclosure) do
    known_revision = get_in(known, ["tool_disclosure", "revision"])
    current_revision = get_in(current, ["tool_disclosure", "revision"])

    cond do
      missing_text?(current_revision) ->
        []

      missing_text?(known_revision) ->
        []

      known_revision == current_revision ->
        []

      is_binary(get_in(known, ["tool_disclosure", "tools"])) ->
        changed_tools_notice(get_in(known, ["tool_disclosure", "tools"]), disclosure)

      true ->
        [authoritative_tool_names(disclosure)]
    end
  end

  defp parse_fingerprints(fingerprints) do
    fingerprints
    |> String.split("\n", trim: true)
    |> Map.new(fn line ->
      case String.split(line, "=", parts: 2) do
        [name, digest] -> {name, digest}
        [name] -> {name, ""}
      end
    end)
  end

  # Up to this many new or changed tools show their whole manual and schema.
  # A larger change shows each as the Tool Disclosure does, so a release that
  # touches many tools does not put every manual into the history.
  @full_changed_tools 8

  defp changed_tools_notice(known_fingerprints, disclosure) do
    known_tools = parse_fingerprints(known_fingerprints)
    current_tools = disclosure |> ToolDisclosure.listed_fingerprints() |> parse_fingerprints()

    changed =
      disclosure
      |> ToolDisclosure.listed_tools()
      |> Enum.filter(&(Map.get(known_tools, &1["name"]) != current_tools[&1["name"]]))

    removed =
      known_tools
      |> Map.keys()
      |> Enum.reject(&Map.has_key?(current_tools, &1))
      |> Enum.sort()

    full? = length(changed) <= @full_changed_tools

    parts =
      [
        changed != [] &&
          if(full?,
            do: "New or changed tools, with their current manual and schema:\n",
            else:
              "New or changed tools. One listed with one line and no schema: read it with help before its first call.\n"
          ) <>
            ToolDisclosure.render_entries(changed, :internal, full: full?),
        removed != [] && "No longer available: " <> Enum.join(removed, ", ") <> "."
      ]
      |> Enum.filter(&is_binary/1)

    case parts do
      [] ->
        []

      parts ->
        [
          Enum.join(
            [
              "Tool availability changed. This updates the Tool Disclosure in the session system-prompt snapshot; where they differ, this notice is current. Other listed tools are unchanged."
              | parts
            ],
            "\n\n"
          )
        ]
    end
  end

  defp authoritative_tool_names(%{"tools" => tools} = disclosure) when is_list(tools) do
    discovery_note =
      if SalixAgent.CapabilityBaselineContext.mcp_discovery_callable_in_disclosure?(disclosure) do
        "It excludes on-demand tools. Discover those through help namespaces or mcp.list. "
      else
        "It excludes on-demand tools. Discover those through help namespaces. "
      end

    "Tool availability changed. The current Tool Disclosure below replaces the one in the session system-prompt " <>
      "snapshot; a listed tool is callable even if older context says it is missing. " <>
      discovery_note <>
      "A tool listed with one line and no schema: read it with help before its first call.\n\n" <>
      ToolDisclosure.render_entries(ToolDisclosure.listed_tools(disclosure))
  end

  defp authoritative_tool_names(_disclosure) do
    "Tool availability changed. If relevant, use help for known tools and provider " <>
      "discovery APIs for provider-specific operations."
  end

  defp skill_projection_delta(known, current) do
    known_revision = get_in(known, ["skill_projection", "revision"])
    current_revision = get_in(current, ["skill_projection", "revision"])

    cond do
      missing_text?(current_revision) ->
        []

      missing_text?(known_revision) ->
        []

      known_revision == current_revision ->
        []

      true ->
        ["Available skills changed. If relevant, read /.runtime/skills/index.md."]
    end
  end

  defp plugin_delta(known, current, disclosure) do
    known_revision = get_in(known, ["plugins", "revision"])
    current_revision = get_in(current, ["plugins", "revision"])

    cond do
      missing_text?(current_revision) ->
        []

      missing_text?(known_revision) ->
        []

      known_revision == current_revision ->
        []

      true ->
        [
          format_plugin_delta(
            get_in(known, ["plugins", "enabled_plugin_ids"]),
            get_in(current, ["plugins", "enabled_plugin_ids"]),
            disclosure
          )
        ]
    end
  end

  defp format_plugin_delta(known_enabled, current_enabled, disclosure)
       when is_list(known_enabled) and is_list(current_enabled) do
    known_set = MapSet.new(known_enabled)
    current_set = MapSet.new(current_enabled)

    added = MapSet.difference(current_set, known_set) |> Enum.sort()
    removed = MapSet.difference(known_set, current_set) |> Enum.sort()
    surfaces = plugin_affected_surfaces(disclosure)

    case {added, removed} do
      {[_ | _], []} ->
        "Enabled plugins changed (enabled: #{Enum.join(added, ", ")}). " <>
          "If your next step uses their #{surfaces}, " <>
          "inspect current plugin visibility as needed."

      {[], [_ | _]} ->
        "Enabled plugins changed (disabled: #{Enum.join(removed, ", ")}). " <>
          "If relevant to your next step, inspect current plugin visibility before using " <>
          "affected #{surfaces}."

      {[_ | _], [_ | _]} ->
        "Enabled plugins changed (enabled: #{Enum.join(added, ", ")}; disabled: #{Enum.join(removed, ", ")}). " <>
          "If relevant to your next step, inspect current plugin visibility before using " <>
          "affected #{surfaces}."

      {[], []} ->
        "Plugin projection updated with no change to enabled plugins. " <>
          "If relevant to your next step, inspect current plugin visibility before using " <>
          "affected #{surfaces}."
    end
  end

  defp format_plugin_delta(_known_enabled, _current_enabled, disclosure) do
    "Plugin projection changed. If relevant to your next step, inspect current plugin visibility " <>
      "before using affected #{plugin_affected_surfaces(disclosure)}."
  end

  @doc false
  def plugin_delta_scopes(disclosure) do
    mcp_allowed? = SalixAgent.CapabilityBaselineContext.mcp_allowed_in_disclosure?(disclosure)
    im_allowed? = SalixAgent.CapabilityBaselineContext.im_allowed_in_disclosure?(disclosure)

    [:tools, :skills] ++
      if(mcp_allowed?, do: [:mcp_bindings], else: []) ++
      [:oauth] ++
      if(im_allowed?, do: [:im_connects], else: [])
  end

  defp plugin_affected_surfaces(disclosure) do
    disclosure
    |> plugin_delta_scopes()
    |> Enum.map(&plugin_scope_label/1)
    |> format_or_list()
  end

  defp plugin_scope_label(:tools), do: "tools"
  defp plugin_scope_label(:skills), do: "skills"
  defp plugin_scope_label(:mcp_bindings), do: "MCP bindings"
  defp plugin_scope_label(:oauth), do: "OAuth credentials"
  defp plugin_scope_label(:im_connects), do: "IM connects"

  defp format_or_list([single]), do: single
  defp format_or_list([a, b]), do: "#{a}, or #{b}"

  defp format_or_list(list) when length(list) > 2 do
    {init, [last]} = Enum.split(list, -1)
    Enum.join(init, ", ") <> ", or " <> last
  end

  defp mcp_delta(known, current, capability_baseline_covers_mcp?, disclosure) do
    known_revision = get_in(known, ["mcp", "revision"])
    current_revision = get_in(current, ["mcp", "revision"])

    mcp_hint =
      if SalixAgent.CapabilityBaselineContext.mcp_discovery_callable_in_disclosure?(disclosure) do
        "MCP bindings or discovered MCP capabilities changed. If relevant, use mcp.list and help for MCP tools."
      else
        "MCP bindings or discovered MCP capabilities changed. If relevant, use help for MCP tools."
      end

    cond do
      capability_baseline_covers_mcp? ->
        []

      missing_text?(current_revision) ->
        []

      known_revision == current_revision ->
        []

      missing_text?(known_revision) ->
        if has_mcp_capabilities?(current["mcp"]) do
          [mcp_hint]
        else
          []
        end

      true ->
        [mcp_hint]
    end
  end

  defp has_mcp_capabilities?(%{"bindings" => bindings}) when is_list(bindings),
    do: bindings != []

  defp has_mcp_capabilities?(%{"revision" => revision}),
    do: not missing_text?(revision)

  defp has_mcp_capabilities?(_state), do: false

  defp runtime_guidance_payload(known, current, parts) do
    digest =
      :crypto.hash(
        :sha256,
        Jason.encode!(%{"known" => known, "current" => current, "parts" => parts})
      )
      |> Base.url_encode64(padding: false)
      |> binary_part(0, 16)

    %{
      "runtime_message_id" => "context-provider:#{digest}",
      "runtime_message_type" => "runtime_guidance",
      "summary" => "runtime guidance changed",
      "content_kind" => "model_context",
      "content" => Enum.join(parts, "\n\n"),
      "source_refs" => %{"providers" => changed_providers(known, current)}
    }
  end

  defp changed_providers(known, current) do
    (Map.keys(known) ++ Map.keys(current))
    |> Enum.uniq()
    |> Enum.filter(&(Map.get(known, &1) != Map.get(current, &1)))
    |> Enum.sort()
  end

  defp disclosure_revision(%{"revision" => revision}), do: revision
  defp disclosure_revision(%{revision: revision}), do: revision
  defp disclosure_revision(_), do: nil

  defp plugin_projection_revision(%{"revision" => revision}), do: revision
  defp plugin_projection_revision(%{revision: revision}), do: revision
  defp plugin_projection_revision(_), do: nil

  defp enabled_plugin_ids(projection) when is_map(projection) do
    case value(projection, :enabled_plugin_ids) do
      ids when is_list(ids) ->
        ids
        |> Enum.map(&to_string/1)
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))
        |> Enum.uniq()
        |> Enum.sort()

      _other ->
        nil
    end
  end

  defp enabled_plugin_ids(_projection), do: nil

  defp maybe_put_migration_notice(states, attrs) do
    if adopted_llm_context?(attrs) do
      Map.put(states, "migration_notice", %{"version" => 0})
    else
      states
    end
  end

  defp maybe_put_migration_tool_disclosure(states, attrs) do
    snapshot_revision = value(attrs, :tool_disclosure_snapshot) |> disclosure_revision()
    revision = value(attrs, :tool_disclosure_revision) || snapshot_revision

    if missing_text?(revision) do
      states
    else
      Map.put(states, "tool_disclosure", %{"revision" => revision})
    end
  end

  # No recorded notice version and no adopted LLM context: the session has not
  # yet committed a round, so no earlier notice applies to it.
  defp fresh_session?(session, known),
    do: not Map.has_key?(known, "migration_notice") and not adopted_llm_context?(session)

  defp adopted_llm_context?(session) when InternalSession.is_session(session),
    do: InternalSession.query(session, :adopted_llm_context?)

  defp adopted_llm_context?(attrs) do
    if is_map(value(attrs, :handover)) do
      watermark = value(attrs, :compacted_through) || 0

      attrs
      |> value(:messages)
      |> List.wrap()
      |> Enum.filter(fn
        %{} = message ->
          id = value(message, :id)
          is_integer(id) and id > watermark

        _message ->
          false
      end)
      |> adopted_message?()
    else
      adopted_message?(value(attrs, :messages)) or
        nonempty_map?(value(attrs, :provider_compaction)) or
        not missing_text?(value(attrs, :summary))
    end
  end

  defp adopted_message?(messages) when is_list(messages) do
    Enum.any?(messages, fn
      %{} = message ->
        role = value(message, :role)
        role in ["assistant", "tool"]

      _message ->
        false
    end)
  end

  defp adopted_message?(_value), do: false

  defp nonempty_map?(value) when is_map(value), do: map_size(value) > 0
  defp nonempty_map?(_value), do: false

  def normalize_provider_states(states) when is_map(states) do
    states
    |> stringify()
    |> normalize_legacy_migration_provider()
    |> Enum.reject(fn {_provider, state} -> empty_map?(state) end)
    |> Map.new()
  end

  def normalize_provider_states(_), do: %{}

  defp compact_map(map) when is_map(map) do
    map
    |> Enum.reject(fn {_key, value} -> is_nil(value) or value == "" or value == %{} end)
    |> Map.new()
  end

  defp empty_map?(map) when is_map(map), do: map_size(map) == 0
  defp empty_map?(_), do: true

  defp normalize_mcp_state(state) when is_map(state), do: compact_map(stringify(state))
  defp normalize_mcp_state(_state), do: %{}

  defp value(map, key), do: Map.get(map, key) || Map.get(map, to_string(key))

  defp missing_text?(value) when is_binary(value), do: String.trim(value) == ""
  defp missing_text?(nil), do: true
  defp missing_text?(_), do: false

  defp migration_notice_version_value(value),
    do: MigrationNotice.normalize_version(value)

  defp normalize_legacy_migration_provider(%{"migration_notice" => _state} = states), do: states

  defp normalize_legacy_migration_provider(
         %{"runtime_context" => %{"version" => version}} = states
       ) do
    states
    |> Map.delete("runtime_context")
    |> Map.put("migration_notice", %{
      "version" => MigrationNotice.normalize_version(version)
    })
  end

  defp normalize_legacy_migration_provider(states), do: states

  defp stringify(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {to_string(key), stringify(value)} end)

  defp stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)
  defp stringify(value), do: value
end
