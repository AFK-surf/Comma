defmodule BridgeForTeams.ProactiveReflection do
  @moduledoc """
  System-level proactive reflection for active `"standard"` Agent Swarms.

  `BridgeForTeams.PresetReflectionLoops` installs one persistent 2-hour Task
  Loop (`"2h"`) per eligible Swarm. Each wake re-checks enabled state, billing,
  recent non-reflection activity, due `follow_up` items, and prior wake
  settlement before delivering a bounded digest prompt; the first wake after
  01:00 UTC each day includes the daily step-back reflection block. Quiet runs
  leave the Task active.
  """

  require Logger

  import Ecto.Query

  alias BridgeForTeams.Repo
  alias BridgeForTeams.Salix.Client
  alias BridgeForTeams.Schema.{Organization, Project}

  @default_batch 10
  @recent_conversations_limit 25
  @ten_minutes_ms 600_000
  @two_hours_seconds 7_200
  @two_hours_ms @two_hours_seconds * 1_000
  @one_day_seconds 86_400
  @one_day_ms @one_day_seconds * 1_000
  @seven_days_ms 7 * @one_day_ms
  @daily_start_hour_utc 1
  @wake_digest_max_bytes 2_048
  @wake_digest_follow_ups_max_bytes 950
  @wake_digest_moved_max_bytes 750
  @wake_digest_max_conversations 8
  @wake_digest_max_follow_ups 8

  @doc false
  def batch(opts, evaluate) do
    now = Keyword.get_lazy(opts, :now, &SystemsClock.utc_now/0)
    batch_size = Keyword.get(opts, :batch_size, @default_batch)
    after_project_id = Keyword.get(opts, :after_project_id)
    context_store = Keyword.get(opts, :context_store, default_context_store())

    rows = list_eligible_projects(batch_size, after_project_id)

    next_cursor =
      if length(rows) < batch_size do
        nil
      else
        {last_project, _org} = List.last(rows)
        last_project.id
      end

    results =
      Enum.map(rows, fn {project, org} ->
        {project.id, safe_evaluate_swarm(project, org, now, context_store, evaluate)}
      end)

    started =
      Enum.reduce(results, 0, fn {_pid, outcomes}, acc ->
        acc + Enum.count(outcomes, &match?({:started, _cadence, _slot_key}, &1))
      end)

    {:ok,
     %{
       checked: length(rows),
       started: started,
       next_cursor: next_cursor,
       results: results
     }}
  end

  defp safe_evaluate_swarm(project, org, now, context_store, evaluate) do
    evaluate.(project, org, now, context_store)
  rescue
    exception ->
      Logger.warning(
        "bridge_for_teams.proactive_reflection.swarm_failed #{Exception.message(exception)}"
      )

      [{:error, :swarm_failed}]
  catch
    kind, reason ->
      Logger.warning(
        "bridge_for_teams.proactive_reflection.swarm_crashed kind=#{inspect(kind)} reason=#{inspect(reason)}"
      )

      [{:error, :swarm_failed}]
  end

  defp list_eligible_projects(batch_size, after_project_id) do
    base = eligible_projects(batch_size)

    query =
      if is_binary(after_project_id) and after_project_id != "" do
        from([p, o] in base, where: p.id > ^after_project_id)
      else
        base
      end

    Repo.all(query)
  end

  @doc "Whether `project` in `org` is eligible for built-in proactive reflection Loops."
  @spec eligible_project?(Project.t(), Organization.t()) :: boolean()
  def eligible_project?(%Project{} = project, %Organization{} = org) do
    org.status == "active" and
      project.kind == "standard" and
      project.status == "active" and
      is_nil(project.archived_at) and
      is_binary(project.salix_group_id) and
      project.salix_group_id != ""
  end

  defp eligible_projects(batch_size) do
    from(p in Project,
      join: o in Organization,
      on: o.id == p.org_id,
      where:
        o.status == "active" and
          p.kind == "standard" and
          p.status == "active" and
          is_nil(p.archived_at) and
          not is_nil(p.salix_group_id) and
          p.salix_group_id != "",
      order_by: [asc: p.id],
      limit: ^batch_size,
      select: {p, o}
    )
  end

  @doc false
  def preset_prompt(group_id, cadence, now, wake_ctx \\ %{})

  def preset_prompt(group_id, "2h", %DateTime{} = now, wake_ctx) when is_map(wake_ctx) do
    with {project, org} <-
           Repo.one(from([p, _] in eligible_projects(1), where: p.salix_group_id == ^group_id)),
         :ok <- check_billing(org),
         {:ok, conversations} <- fetch_recent_conversations(group_id) do
      ms = DateTime.to_unix(now, :millisecond)
      last_wake_ms = wake_ctx_ms(wake_ctx, :last_wake_at_ms)
      since = clamp_since_ms(last_wake_ms, ms)
      first_of_day? = first_of_day_wake?(now, last_wake_ms)
      context_store = default_context_store()

      ctx = %{
        project: project,
        conversations: conversations,
        loop_cache: %{},
        context_store: context_store
      }

      {has_activity?, _ctx} = has_non_reflection_activity?(ctx, since, ms)

      trigger_result =
        fetch_trigger_follow_ups(
          project.id,
          now,
          since,
          first_of_day? or has_activity?,
          context_store
        )

      case trigger_result do
        {:error, _reason} when not has_activity? ->
          {:skip, :context_store_error}

        {:ok, []} when not has_activity? ->
          {:skip, :idle}

        other ->
          follow_ups =
            case other do
              {:ok, entries} -> entries
              {:error, _reason} -> []
            end

          start = iso_second(DateTime.from_unix!(since, :millisecond))
          bound_workspace? = has_monoid_workspace?(project)
          cmft_runtime? = cmft_execution?(project)

          digest =
            render_wake_digest(conversations, follow_ups, wake_ctx, %{
              now: now,
              now_ms: ms,
              since_ms: since
            })

          {:deliver,
           build_unified_prompt(start, digest, first_of_day?, bound_workspace?, cmft_runtime?)}
      end
    else
      nil -> {:skip, :inactive}
      {:skip, :billing_blocked} -> {:skip, :unentitled}
      _ -> {:skip, :gate_error}
    end
  end

  def preset_prompt(_group_id, _cadence, _now, _wake_ctx), do: {:skip, :unsupported_cadence}

  defp wake_ctx_ms(wake_ctx, key) do
    case Map.get(wake_ctx, key, Map.get(wake_ctx, Atom.to_string(key))) do
      ms when is_integer(ms) -> ms
      _ -> nil
    end
  end

  defp clamp_since_ms(ms, now_ms) when is_integer(ms) do
    ms
    |> max(now_ms - @seven_days_ms)
    |> min(now_ms - @ten_minutes_ms)
  end

  defp clamp_since_ms(_nil, now_ms), do: now_ms - @two_hours_ms

  @doc false
  def first_of_day_wake?(%DateTime{hour: hour}, _last_wake_ms)
      when hour < @daily_start_hour_utc,
      do: false

  def first_of_day_wake?(%DateTime{} = now, last_wake_ms) do
    day_start_ms =
      now
      |> DateTime.to_date()
      |> DateTime.new!(Time.new!(@daily_start_hour_utc, 0, 0), "Etc/UTC")
      |> DateTime.to_unix(:millisecond)

    not is_integer(last_wake_ms) or last_wake_ms < day_start_ms
  end

  defp fetch_trigger_follow_ups(project_id, now, since_ms, include_overdue?, store) do
    due_opts = [
      kinds: ["follow_up"],
      knowledge_scopes: ~w(project),
      due_before: now,
      limit: @wake_digest_max_follow_ups
    ]

    window = Keyword.put(due_opts, :due_after, DateTime.from_unix!(since_ms, :millisecond))

    case query_active_context(project_id, window, store) do
      {:ok, []} when include_overdue? ->
        query_active_context(project_id, due_opts, store)

      {:ok, [_ | _] = entries} ->
        {:ok, append_follow_ups(entries, project_id, due_opts, store)}

      other ->
        other
    end
  end

  defp append_follow_ups(entries, project_id, opts, store) do
    if length(entries) >= @wake_digest_max_follow_ups do
      entries
    else
      case query_active_context(project_id, opts, store) do
        {:ok, extras} ->
          (entries ++ extras)
          |> Enum.uniq_by(&follow_up_entry_id/1)
          |> Enum.take(@wake_digest_max_follow_ups)

        {:error, _reason} ->
          entries
      end
    end
  end

  defp query_active_context(project_id, opts, context_store) do
    case context_store.list_active_context(project_id, opts) do
      {:ok, entries} when is_list(entries) ->
        valid =
          Enum.filter(entries, fn
            entry when is_map(entry) ->
              true

            other ->
              Logger.debug(
                "bridge_for_teams.proactive_reflection.invalid_follow_up #{inspect(other)}"
              )

              false
          end)

        if entries != [] and valid == [] do
          Logger.warning(
            "bridge_for_teams.proactive_reflection.follow_ups_failed :invalid_entries"
          )

          {:error, :invalid_entries}
        else
          {:ok, valid}
        end

      {:error, reason} ->
        Logger.warning(
          "bridge_for_teams.proactive_reflection.follow_ups_failed #{inspect(reason)}"
        )

        {:error, reason}

      other ->
        Logger.warning(
          "bridge_for_teams.proactive_reflection.follow_ups_failed #{inspect(other)}"
        )

        {:error, {:unexpected_result, other}}
    end
  rescue
    exception ->
      Logger.warning(
        "bridge_for_teams.proactive_reflection.follow_ups_failed #{Exception.message(exception)}"
      )

      {:error, {:exception, exception}}
  catch
    :exit, reason ->
      Logger.warning(
        "bridge_for_teams.proactive_reflection.follow_ups_failed exit=#{inspect(reason)}"
      )

      {:error, {:exit, reason}}
  end

  defp follow_up_entry_id(entry) when is_map(entry) do
    scalar_text(Map.get(entry, :entry_id) || Map.get(entry, "entry_id"))
  end

  defp follow_up_entry_id(_), do: ""

  @doc false
  def render_wake_digest(conversations, follow_ups, wake_ctx, %{
        now_ms: now_ms,
        since_ms: since_ms
      }) do
    since_iso = iso_second(DateTime.from_unix!(since_ms, :millisecond))

    router_lines =
      case find_router_conversation(conversations) do
        nil ->
          []

        conv ->
          id = conv["conversation_id"] || ""
          updated = format_opt_iso(conversation_updated_ms(conv))
          safe_digest_lines(["Router conversation: #{id} (updated #{updated})"])
      end

    moved_all =
      conversations
      |> Enum.filter(fn conv ->
        in_window?(conv, since_ms, now_ms) and
          not reflection_conversation?(conv) and
          not scheduled_conversation?(conv)
      end)
      |> Enum.sort_by(&(conversation_updated_ms(&1) || 0), :desc)

    moved_entries =
      moved_all
      |> Enum.take(@wake_digest_max_conversations)
      |> Enum.flat_map(fn conv ->
        id = conv["conversation_id"] || ""
        kind = conv["kind"] || "unknown"
        status = conv["status"] || "active"
        updated = format_opt_iso(conversation_updated_ms(conv))
        title = conv["title"] |> to_string() |> single_line(60)
        safe_digest_lines(["- #{id} | #{kind} | #{status} | #{updated} | #{title}"])
      end)

    extra_moved = max(length(moved_all) - @wake_digest_max_conversations, 0)

    moved_lines =
      if moved_entries == [] do
        []
      else
        tail = if extra_moved > 0, do: ["(+#{extra_moved} more)"], else: []

        ["Moved conversations since #{since_iso} (up to #{@wake_digest_max_conversations}):"] ++
          moved_entries ++ tail
      end

    follow_up_entries =
      follow_ups
      |> Enum.filter(fn
        entry when is_map(entry) ->
          true

        other ->
          Logger.debug(
            "bridge_for_teams.proactive_reflection.invalid_follow_up #{inspect(other)}"
          )

          false
      end)
      |> Enum.take(@wake_digest_max_follow_ups)
      |> Enum.flat_map(fn entry ->
        id = follow_up_entry_id(entry)
        next_ms = to_ms(Map.get(entry, :next_check_at) || Map.get(entry, "next_check_at"))

        if is_integer(next_ms) and next_ms > now_ms do
          []
        else
          next_iso = format_opt_iso(next_ms)

          payload =
            case Map.get(entry, :payload) || Map.get(entry, "payload") do
              %{} = map -> map
              _ -> %{}
            end

          basis = scalar_text(Map.get(payload, "follow_up_basis"), "agent_owned")
          subject = payload |> Map.get("subject") |> scalar_text() |> single_line(80)
          safe_digest_lines(["- [DUE] #{id} | next=#{next_iso} | basis=#{basis} | #{subject}"])
        end
      end)

    follow_up_lines =
      if follow_up_entries == [] do
        []
      else
        ["Follow-ups due now (up to #{@wake_digest_max_follow_ups}):"] ++
          follow_up_entries
      end

    handoff_lines =
      case Map.get(wake_ctx, :last_handoff, Map.get(wake_ctx, "last_handoff")) do
        %{} = handoff ->
          preview =
            (Map.get(handoff, :preview) || Map.get(handoff, "preview") || "")
            |> to_string()
            |> single_line(200)

          if preview == "" do
            []
          else
            at_iso = format_opt_iso(Map.get(handoff, :at_ms) || Map.get(handoff, "at_ms"))
            safe_digest_lines(["Last reflection handoff: #{at_iso} | #{preview}"])
          end

        _ ->
          []
      end

    header_lines = router_lines ++ handoff_lines
    full_lines = header_lines ++ follow_up_lines ++ moved_lines

    if digest_lines_bytes(full_lines) <= @wake_digest_max_bytes do
      fit_digest_bytes(full_lines, @wake_digest_max_bytes)
    else
      header_bytes = digest_lines_bytes(header_lines)

      # Reserve 2 bytes for up to two section-joining newlines so sections fit within @wake_digest_max_bytes.
      remaining = max(@wake_digest_max_bytes - header_bytes - 2, 0)

      {follow_up_cap, moved_cap} =
        case {follow_up_lines, moved_lines} do
          {[], _} ->
            {0, remaining}

          {_, []} ->
            {remaining, 0}

          _ ->
            fu = min(@wake_digest_follow_ups_max_bytes, div(remaining * 55, 100))
            {fu, min(@wake_digest_moved_max_bytes, max(remaining - fu, 0))}
        end

      bounded_follow_ups = fit_section_lines(follow_up_lines, follow_up_cap)
      bounded_moved = fit_section_lines(moved_lines, moved_cap)

      (header_lines ++ bounded_follow_ups ++ bounded_moved)
      |> fit_digest_bytes(@wake_digest_max_bytes)
    end
  end

  defp find_router_conversation(conversations) do
    conversations
    |> Enum.filter(&(&1["kind"] == "user_chat" and is_binary(&1["conversation_id"])))
    |> Enum.max_by(&(conversation_updated_ms(&1) || 0), fn -> nil end)
  end

  defp safe_digest_lines(lines) do
    Enum.flat_map(lines, fn line ->
      redacted = SalixStore.CredentialRedaction.withhold_bearer_credentials(line)

      if redacted != line or SalixStore.CredentialRedaction.contains_credential?(line) do
        []
      else
        [line]
      end
    end)
  end

  defp digest_lines_bytes([]), do: 0
  defp digest_lines_bytes(lines), do: lines |> Enum.join("\n") |> byte_size()

  defp fit_section_lines([], _max_bytes), do: []
  defp fit_section_lines(_lines, max_bytes) when max_bytes <= 0, do: []

  defp fit_section_lines(lines, max_bytes) do
    case fit_digest_bytes(lines, max_bytes) do
      "" -> []
      text -> String.split(text, "\n")
    end
  end

  defp fit_digest_bytes([], _max_bytes), do: "(no pointers)"

  defp fit_digest_bytes(lines, max_bytes) do
    suffix = "\n...(truncated)"
    suffix_bytes = byte_size(suffix)

    {kept, truncated?} =
      Enum.reduce_while(lines, {[], false}, fn line, {acc, _trunc?} ->
        candidate = Enum.reverse([line | acc]) |> Enum.join("\n")

        if byte_size(candidate) <= max_bytes do
          {:cont, {[line | acc], false}}
        else
          {:halt, {acc, true}}
        end
      end)

    if not truncated? do
      kept |> Enum.reverse() |> Enum.join("\n")
    else
      trimmed = drop_until_fits(kept, max_bytes - suffix_bytes)
      body = trimmed |> Enum.reverse() |> Enum.join("\n")
      marker = "...(truncated)"

      cond do
        body != "" -> body <> suffix
        max_bytes >= byte_size(marker) -> marker
        true -> ""
      end
    end
  end

  defp drop_until_fits([], _limit), do: []

  defp drop_until_fits(rev_lines, limit) do
    text = rev_lines |> Enum.reverse() |> Enum.join("\n")
    if byte_size(text) <= limit, do: rev_lines, else: drop_until_fits(tl(rev_lines), limit)
  end

  defp single_line(str, max_chars) do
    str
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
    |> String.slice(0, max_chars)
  end

  defp scalar_text(value, default \\ "")
  defp scalar_text(value, _default) when is_binary(value), do: value

  defp scalar_text(value, _default) when is_integer(value) or is_float(value),
    do: to_string(value)

  defp scalar_text(value, _default) when is_atom(value) and value not in [nil, false, true],
    do: Atom.to_string(value)

  defp scalar_text(value, _default) when is_boolean(value), do: to_string(value)
  defp scalar_text(_other, default), do: default

  defp format_opt_iso(ms) when is_integer(ms) do
    case DateTime.from_unix(ms, :millisecond) do
      {:ok, dt} -> iso_second(dt)
      {:error, _} -> "unknown"
    end
  end

  defp format_opt_iso(_), do: "unknown"

  def check_billing(%Organization{billing_account_id: account_id}) do
    case BillingCore.TeamsAccess.check(account_id) do
      {:ok, _entitlement} -> :ok
      {:error, :billing_unavailable} -> {:skip, :billing_unavailable}
      _other -> {:skip, :billing_blocked}
    end
  end

  def fetch_router_agent_id(group_id) do
    case Client.impl().get_group(group_id) do
      {:ok, %{"router_agent_id" => router_id}}
      when is_binary(router_id) and router_id != "" ->
        {:ok, router_id}

      _other ->
        {:skip, :missing_router}
    end
  end

  defp fetch_recent_conversations(group_id) do
    case Client.impl().list_group_conversations(group_id, limit: @recent_conversations_limit) do
      {:ok, %{"data" => conversations}} when is_list(conversations) ->
        {:ok, conversations}

      _other ->
        {:skip, :conversations_unavailable}
    end
  end

  defp has_non_reflection_activity?(ctx, since_ms, now_ms) do
    candidates =
      Enum.filter(ctx.conversations, fn conv ->
        in_window?(conv, since_ms, now_ms) and
          not reflection_conversation?(conv) and
          not scheduled_conversation?(conv)
      end)

    cond do
      candidates == [] ->
        {false, ctx}

      Enum.any?(candidates, &(not agent_task_conversation?(&1))) ->
        {true, ctx}

      true ->
        task_ids =
          candidates
          |> Enum.map(& &1["conversation_id"])
          |> Enum.filter(&(is_binary(&1) and &1 != ""))
          |> Enum.uniq()

        ctx = prefetch_task_loops(ctx, task_ids)

        has_non_loop? =
          Enum.any?(task_ids, fn conv_id ->
            not Map.get(ctx.loop_cache, conv_id, true)
          end)

        {has_non_loop?, ctx}
    end
  end

  defp in_window?(conv, since_ms, now_ms) do
    case conversation_updated_ms(conv) do
      ms when is_integer(ms) -> ms >= since_ms and ms <= now_ms
      _ -> false
    end
  end

  defp agent_task_conversation?(%{"kind" => "agent_task", "conversation_id" => conv_id})
       when is_binary(conv_id) and conv_id != "",
       do: true

  defp agent_task_conversation?(_conv), do: false

  defp prefetch_task_loops(ctx, task_ids) do
    missing_ids = Enum.reject(task_ids, &Map.has_key?(ctx.loop_cache, &1))

    if missing_ids == [] do
      ctx
    else
      entries =
        case Client.call_optional(:get_task_loops, [ctx.project.salix_group_id, missing_ids]) do
          {:ok, loops} when is_map(loops) ->
            Map.new(missing_ids, fn id -> {id, not is_nil(Map.get(loops, id))} end)

          # Fail closed: treat any batch read error as a Loop so a read failure
          # never wakes an idle Swarm.
          _other ->
            Map.new(missing_ids, fn id -> {id, true} end)
        end

      %{ctx | loop_cache: Map.merge(ctx.loop_cache, entries)}
    end
  end

  defp scheduled_conversation?(%{"schedule" => %{"schedule_id" => id}})
       when is_binary(id) and id != "",
       do: true

  defp scheduled_conversation?(_conv), do: false

  defp reflection_conversation?(%{"metadata" => %{"proactive_reflection" => meta}})
       when is_map(meta) and map_size(meta) > 0,
       do: true

  defp reflection_conversation?(_conv), do: false

  defp conversation_updated_ms(conv) do
    to_ms(conv["updated_at"] || conv["created_at"])
  end

  defp has_monoid_workspace?(%Project{
         execution_mode: "cmft",
         cmft_workspace_device_id: device_id
       })
       when is_binary(device_id),
       do: String.trim(device_id) != ""

  defp has_monoid_workspace?(_project), do: false

  defp cmft_execution?(%Project{execution_mode: "cmft"}), do: true
  defp cmft_execution?(_project), do: false

  defp quiet_exit_sentence(true) do
    "If nothing genuinely needs attention, call `loop.quiet` as the final step without calling `im_api.internal.send_message` so the Router stays undisturbed."
  end

  defp quiet_exit_sentence(false) do
    "If nothing genuinely needs attention, call `end_turn(outcome: \"done\", no_reply: true)` without posting a Task message so the Router stays undisturbed."
  end

  defp build_unified_prompt(
         slot_start_iso,
         digest,
         first_of_day?,
         bound_workspace?,
         cmft_runtime?
       ) do
    workspace_critique =
      if bound_workspace? do
        " When evaluating high-leverage changes, goal drift, or blind spots on this bound Monoid workspace, dynamically use the workspace's native sub-chat capability to pull 1-2 different enabled models for independent critique (follow learned model and review rules in unified memory, and archive temporary helper sub-chats when done) as well as any workspace-mounted MCP capabilities useful for verification or artifacts."
      else
        ""
      end

    daily_block =
      if first_of_day? do
        "\n\nFirst reflection of the day: step back across the past week to review short- and long-term goals, places where the team went in circles, or where outcomes overturned earlier assumptions." <>
          workspace_critique
      else
        ""
      end

    """
    Quiet reflection window (since #{slot_start_iso}). Nobody is waiting on you; the whole team's work is your mission.

    The pointers below are starting clues, not a checklist—follow any thread that looks incomplete or inconsistent (`im_api.internal.read_conversation`, `im_api.internal.search_conversations`, `knowledge.search`):
    #{digest}

    Look for gaps between two things nobody has looked at together: a promise met with silence, a recent human correction contradicting an active task or old habit, recurring friction, or conflicting facts across channels.#{daily_block}

    Act proportionally to what you verify:
    - When you can resolve or advance something real right now, push unclaimed gaps to a 90%-ready verified deliverable—an applicable patch or finished file when code or an artifact can be prepared in an authorized environment, attached as a file in the `im_api.internal.send_message` handoff to the Router rather than left on a private session-only path, never stopping at diagnosis or asking permission to start (delegating execution when no external approval is required) and send the Router one concise handoff (`im_api.internal.send_message`) with the smallest decision needed; skip duplicate work if a teammate already claimed or answered in the same thread unless new risk or contradictory evidence needs a brief update. Preserve who actually said or relayed each fact rather than flattening a teammate's relay into a direct customer quote. For verified multi-item alert/status briefings, comparisons, or long deliverables, hand off structured verified facts (rather than a pre-formatted plain-text wall) so the Router can deliver via a channel-native `view` or connected publishing tool; use a native interactive decision card (combinable with a native view) for blocking human choices instead of passive text questions, and keep routine notices in plain text.
    - For a proven, repeatable procedure, check `/.runtime/skills/index.md` for a matching Swarm skill. Read it with `fs.read_file`. If editable, use `fs.edit_file` at the same path to keep one concise procedure in the skill body (keep YAML frontmatter `description` as a brief topic trigger without inlining specific rule values into the index). Re-read and merge after a conflict. Use `skill.create` only if no skill matches. Never duplicate a read-only skill. Keep repeatable procedures once in the Swarm skill rather than duplicating them into `knowledge.*`, and keep changing owners, non-procedural facts or decisions, and time-bound `follow_up`s in unified memory (`knowledge.*`).
    - Manage unified memory directly when `knowledge.*` write tools are available (verify every tool receipt before claiming an update; on `stale_ignored`, re-search and retry; if unavailable or refused, do not claim it was saved): record new open items as `follow_up` with a concrete check time, page through `knowledge.search(due_only: true)` using `next_cursor`, and check each original source. Call `knowledge.resolve` directly for completed or cancelled items, and `knowledge.record(supersedes_entry_id: ...)` for new external evidence that updates facts or the next check time. Use `knowledge.defer` only for due items waiting on external progress where the original source shows no progress; if a due item is this Swarm's own deferred action or undelivered artifact waiting for a window to open (such as a `basis=agent_owned` patch or follow-up action) and there is no new blocker, advance and deliver it (handing off to the Router for outbound delivery) and update or resolve the entry instead of mechanically deferring it.
    - When an active `decision` in unified memory is actually a one-off status update, temporary note, or superseded rule rather than a lasting team norm, demote it directly to `project_fact` via `knowledge.record` (with `supersedes_entry_id`) or resolve it via `knowledge.resolve` so lasting decisions stay visible.
    - Only call `im_api.internal.send_message` to the Router when you need outbound team speech, a human approval/decision card, an exact-time Schedule or focused monitoring Loop Task (and retire it once done), or delivery of a prepared patch/artifact—do not wake the Router solely to relay routine `knowledge.*` housekeeping you already completed.
    - #{quiet_exit_sentence(cmft_runtime?)}
    """
    |> String.trim()
  end

  defp iso_second(%DateTime{} = dt), do: dt |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  defp to_ms(ms) when is_integer(ms), do: ms
  defp to_ms(%DateTime{} = dt), do: DateTime.to_unix(dt, :millisecond)

  defp to_ms(value) when is_binary(value) do
    case DateTime.from_iso8601(String.trim(value)) do
      {:ok, dt, _offset} -> DateTime.to_unix(dt, :millisecond)
      _ -> nil
    end
  end

  defp to_ms(_other), do: nil

  defp default_context_store do
    :bridge_for_teams_core
    |> SystemsRuntime.get_env(__MODULE__, [])
    |> Keyword.get(:context_store, SalixStore.TriageProductRuntime)
  end
end
