defmodule CommaWeb.StandingMemoryAdapter do
  @moduledoc """
  `SalixAgent.StandingMemoryPort` implementation wired by `CommaWeb.Application`.

  Determines sole-owner Standing Memory eligibility for `(tenant_id, group_id)`:
    * Personal Workspace & active 1:1 Team Workspace with a sole owner and
      non-privacy Group: `eligible?: true`, enabled by default (D2=A), honoring
      both workspace-level and organization-level kill switches.
    * Multi-owner CFT Swarms, `privacy` Groups, suspended/unbound/deleted Team
      Workspaces, or any lookup error: `eligible?: false` (fail-closed).
    * Implements `eligibility_with_memory/3` so `StandingMemoryContext` reads
      the `condensed_workspaces` row at most once per turn.
  """

  @behaviour SalixAgent.StandingMemoryPort

  alias Comma.Data.Workspace
  alias Comma.{ProactiveText, Repo, StandingMemory, Workspaces}
  alias CommaWeb.MemberPortrait
  alias Salix.Control.Groups
  alias SalixAgent.{AgentWorkspace, OwnerOrigin, Principal, StandingMemoryPort}
  alias SalixIM.{ConversationIds, Conversations, GroupDirectory}
  alias SalixStore.CondensedWorkspaces
  alias SystemsRuntime.Proc
  require SystemsClock

  @loop_focus_max_bytes 1_200
  @loop_focus_line_bytes 260
  @loop_focus_max_items 8
  @loop_home_updates_max_bytes 900
  @loop_home_update_item_bytes 240
  @loop_home_legacy_window_ms 48 * 60 * 60 * 1000
  @loop_home_page_limit 20
  @loop_home_max_pages 3
  @en_topic_stopwords MapSet.new(~w(
    a an and app are as at alert alerts about bot by check checker checking
    daily digest feed follow following for from get hourly in into is it loop
    loops mention mentions monitor monitoring new news notification
    notifications notify of on or over poll polling redacted remind reminder
    reminders report reports run status store summary sync task tasks that
    the this to track tracker tracking update updates via watch watcher
    watching weekly with
  ))
  @zh_topic_noise_re ~r/(?:提及|监控|监测|监听|提醒|追踪|跟踪|巡检|检查|关注|动态|更新|推送|通知|播报|汇总|摘要|日报|周报|月报|任务|状态|消息|告警|相关|反馈|评论|讨论|帖子|视频|新闻|情报|订阅|轮询|每日|每周|定时|自动|最新|进展|情况|变化)/u
  @http_url_re ~r{https?://[^\s"'<>|]+}iu
  @strip_ref_re ~r{https?://[^\s"'<>|]+|repo:\S+}iu
  @private_token_re ~r/\S+@\S+|file:\/\/\S+|~\/[^\s"'<>|]+|[A-Za-z]:\\[^\s"'<>|]+/iu
  @local_abs_path_re ~r/(?<![\/A-Za-z0-9])\/(?:[^\s\/"'<>|]+\/)+[^\s\/"'<>|]+/u

  @impl true
  def eligibility(tenant_id, group_id)
      when is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" do
    case resolve_workspace(tenant_id, group_id) do
      {:ok, :privacy} ->
        {:ok, StandingMemoryPort.ineligible(privacy_group?: true)}

      {:ok, owner_user_id, workspace} ->
        case StandingMemory.effective_toggle_checked(workspace) do
          {:ok, {enabled?, org_disabled?}} ->
            {:ok,
             %{
               eligible?: true,
               sole_owner_user_id: owner_user_id,
               privacy_group?: false,
               enabled?: enabled?,
               org_disabled?: org_disabled?,
               binding_version: StandingMemory.effective_binding_version(workspace),
               workspace_kind: workspace.kind
             }}

          {:error, :standing_memory_unavailable} ->
            {:error, :standing_memory_unavailable}
        end

      :ineligible ->
        {:ok, StandingMemoryPort.ineligible()}

      {:error, :standing_memory_unavailable} ->
        {:error, :standing_memory_unavailable}
    end
  rescue
    _ -> {:error, :standing_memory_unavailable}
  catch
    :exit, _ -> {:error, :standing_memory_unavailable}
  end

  def eligibility(_tenant_id, _group_id), do: {:ok, StandingMemoryPort.ineligible()}

  @impl true
  def eligibility_with_memory(tenant_id, group_id, agent_id)
      when is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" and
             is_binary(agent_id) and agent_id != "" do
    case resolve_workspace(tenant_id, group_id) do
      {:ok, :privacy} ->
        {:ok, StandingMemoryPort.ineligible(privacy_group?: true), nil}

      {:ok, owner_user_id, workspace} ->
        with {:ok, memory} <- CondensedWorkspaces.get_standing_memory(group_id, agent_id),
             ws_enabled? = Map.get(memory, :workspace_enabled?, true),
             {:ok, {enabled?, org_disabled?}} <-
               StandingMemory.effective_toggle_checked(workspace, ws_enabled?) do
          {:ok,
           %{
             eligible?: true,
             sole_owner_user_id: owner_user_id,
             privacy_group?: false,
             enabled?: enabled?,
             org_disabled?: org_disabled?,
             binding_version: StandingMemory.effective_binding_version(workspace),
             workspace_kind: workspace.kind
           }, memory}
        else
          {:error, _reason} ->
            {:error, :standing_memory_unavailable}
        end

      :ineligible ->
        {:ok, StandingMemoryPort.ineligible(), nil}

      {:error, :standing_memory_unavailable} ->
        {:error, :standing_memory_unavailable}
    end
  rescue
    _ -> {:error, :standing_memory_unavailable}
  catch
    :exit, _ -> {:error, :standing_memory_unavailable}
  end

  def eligibility_with_memory(_tenant_id, _group_id, _agent_id),
    do: {:ok, StandingMemoryPort.ineligible(), nil}

  @impl true
  def personal_provider_user_owner?(group_id, connect_id, subject_id, owner_user_id) do
    CommaWeb.PersonalIMSendAdapter.personal_provider_user_owner?(
      group_id,
      connect_id,
      subject_id,
      owner_user_id
    )
  end

  @impl true
  def loop_living_context(tenant_id, group_id, opts, budget_ms)
      when is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" and
             is_map(opts) and is_integer(budget_ms) and budget_ms > 0 do
    task_id = opts[:task_conversation_id] || opts["task_conversation_id"]
    loop_name = opts[:loop_name] || opts["loop_name"]
    loop_creator = opts[:loop_creator] || opts["loop_creator"]
    since_seq = opts[:since_home_seq] || opts["since_home_seq"]
    prior_runs = opts[:prior_runs] || opts["prior_runs"] || 0
    loop_created_at = opts[:loop_created_at] || opts["loop_created_at"]
    terms = topic_terms(loop_name)

    with true <- is_binary(task_id) and task_id != "",
         true <- SystemsRuntime.get_env(:salix_agent, :standing_memory_enabled, true) == true,
         {:ok, owner, %Workspace{kind: "standard", salix_router_agent_id: router_agent_id} = ws}
         when is_binary(router_agent_id) and router_agent_id != "" <-
           resolve_focus_workspace(tenant_id, group_id),
         {:ok, {true, false}} <- StandingMemory.effective_toggle_checked(ws),
         expected = Principal.encode!({:comma_user, owner}),
         {:ok, task_conv} <- Conversations.get_group_conversation_record(group_id, task_id),
         true <- loop_task_owner_authorized?(task_conv, group_id, expected, loop_creator),
         {:ok, home_id} <- resolve_home_id(group_id) do
      {focus_status, focus_lines} =
        case read_portrait_entries(router_agent_id, budget_ms) do
          {:ok, entries} ->
            {:ok, select_focus_lines(entries, terms)}

          _ ->
            {:unavailable, []}
        end

      focus_fp =
        if focus_lines != [] do
          :crypto.hash(:sha256, Enum.join(focus_lines, "\n"))
          |> Base.encode16(case: :lower)
          |> binary_part(0, 16)
        else
          nil
        end

      {home_updates, home_seq} =
        read_owner_home_updates(group_id, home_id, owner, since_seq, prior_runs, loop_created_at)

      {:ok,
       %{
         focus_status: focus_status,
         focus_lines: focus_lines,
         focus_fp: focus_fp,
         home_updates: home_updates,
         home_seq: home_seq
       }}
    else
      _ -> {:ok, nil}
    end
  rescue
    _ -> :unavailable
  catch
    _, _ -> :unavailable
  end

  def loop_living_context(_, _, _, _), do: :unavailable

  @doc "Reads only the first complete portrait section from a workspace or memory note."
  def closed_portrait_statements(%{"router_agent_id" => agent_id})
      when is_binary(agent_id) and agent_id != "" do
    case AgentWorkspace.read(agent_id, MemberPortrait.path()) do
      {:ok, note} when is_binary(note) -> closed_portrait_statements(note)
      _ -> []
    end
  end

  # statements/1 also returns hand-written lines. Pass only a complete portrait
  # section, even when a private note uses the same prefix as a generated line.
  def closed_portrait_statements(note) when is_binary(note),
    do: MemberPortrait.active_closed_section_statements(note)

  def closed_portrait_statements(_source), do: []

  def discovery_anchors(ws) when is_map(ws) do
    tid = ws["salix_tenant_id"]
    gid = ws["default_group_id"] || ws["salix_group_id"]

    with true <- ws["kind"] in [nil, "standard"] and is_binary(tid) and is_binary(gid),
         true <- SystemsRuntime.get_env(:salix_agent, :standing_memory_enabled, true) == true,
         {:ok, owner, %Workspace{kind: "standard"} = rec} <- resolve_focus_workspace(tid, gid),
         {:ok, {true, false}} <- StandingMemory.effective_toggle_checked(rec) do
      parsed = ws |> closed_portrait_statements() |> MemberPortrait.entries()
      exp = Principal.encode!({:comma_user, owner})
      excl = MemberPortrait.closed_exclusion_subjects(parsed)
      p_anchors = MemberPortrait.closed_discovery_anchors(parsed)

      for(
        a <- p_anchors,
        terms = Enum.reject(a.terms, &contains_private_path_or_email?/1),
        terms != [],
        do: Map.merge(a, %{terms: terms, context: anchor_context(a.text)})
      ) ++ active_loop_anchors(gid, exp, excl)
    else
      _ -> []
    end
  rescue
    _ -> []
  end

  def discovery_anchors(_), do: []
  def has_discovery_anchors?(ws), do: discovery_anchors(ws) != []

  @doc false
  def decode_percent(s, n \\ 2)

  def decode_percent(s, n) when is_binary(s) and n > 0 do
    d =
      Regex.replace(
        ~r/(?:%[0-9A-Fa-f]{2})+/,
        s,
        &if(String.valid?(u = URI.decode(&1)), do: u, else: &1)
      )

    if d == s, do: s, else: decode_percent(d, n - 1)
  end

  def decode_percent(s, _), do: s

  @doc false
  def contains_private_path_or_email?(text) when is_binary(text),
    do: private_text?(text) or private_text?(decode_percent(text))

  defp private_text?(s),
    do:
      Regex.match?(@private_token_re, s) or
        Regex.match?(@local_abs_path_re, String.replace(s, @http_url_re, " "))

  defp active_loop_anchors(gid, exp, excl) do
    with {:ok, loops} <- SalixStore.Loops.list_for_owners([], gid, live_only: true, limit: 32) do
      for %{"status" => "active", "creator" => ^exp, "name" => name} = l <- loops,
          l["proactive"] != true and loop_owner_ok?(l, gid, exp),
          is_binary(name) and not contains_private_path_or_email?(name),
          clean when is_binary(clean) <- [
            name |> decode_percent() |> String.replace(@strip_ref_re, " ") |> context_line(160)
          ],
          terms = balance_terms(topic_terms(clean), excl),
          terms != [],
          do: %{kind: "loop", terms: terms, context: anchor_context(clean)}
    else
      _ -> []
    end
  end

  defp balance_terms(terms, excl) do
    valid = Enum.filter(terms, &MemberPortrait.public_anchor_term?(&1, excl))
    {c, l} = Enum.split_with(valid, &Regex.match?(~r/\p{Han}/u, &1))
    (Enum.take(c, 2) ++ Enum.take(l, 2) ++ Enum.drop(c, 2) ++ Enum.drop(l, 2)) |> Enum.take(4)
  end

  defp anchor_context(text) do
    text
    |> to_string()
    |> decode_percent()
    |> String.replace(@strip_ref_re, " ")
    |> String.replace(@private_token_re, " ")
    |> String.replace(@local_abs_path_re, " ")
    |> context_line(140)
  end

  defp loop_owner_ok?(%{"task_conversation_id" => tid, "creator" => c}, gid, exp)
       when is_binary(tid) and tid != "" do
    case Conversations.get_group_conversation_record(gid, tid) do
      {:ok, conv} -> loop_task_owner_authorized?(conv, gid, exp, c)
      _ -> false
    end
  end

  defp loop_owner_ok?(_, _, _), do: true

  defp loop_task_owner_authorized?(task_conv, group_id, expected, loop_creator)
       when is_map(task_conv) and is_binary(loop_creator) and loop_creator != "" do
    refs = task_conv["source_refs"] || %{}

    task_conv["group_id"] in [nil, group_id] and
      refs["ifc_requester"] == expected and
      loop_creator == expected
  end

  defp loop_task_owner_authorized?(_, _, _, _), do: false

  defp resolve_home_id(group_id) do
    with {:ok, record} <- GroupDirectory.get_group(group_id),
         {:ok, home_id} when is_binary(home_id) and home_id != "" <-
           ConversationIds.group_router(record) do
      {:ok, home_id}
    else
      _ -> :error
    end
  end

  defp read_owner_home_updates(group_id, home_id, owner, since_seq, prior_runs, loop_created_at) do
    if is_integer(since_seq) and since_seq >= 0 do
      read_home_pages_forward(group_id, home_id, owner, since_seq, @loop_home_max_pages, [])
    else
      case Conversations.list_group_conversation_messages(group_id, home_id, tail: 10, limit: 10) do
        {:ok, msgs} when is_list(msgs) ->
          next_seq = max_message_seq(msgs, 0)

          updates =
            if is_integer(prior_runs) and prior_runs > 0 do
              cutoff =
                if is_integer(loop_created_at) and loop_created_at > 0,
                  do: loop_created_at,
                  else: SystemsClock.system_time(:millisecond) - @loop_home_legacy_window_ms

              extract_owner_home_updates(msgs, owner, home_id, cutoff)
            else
              []
            end

          {updates, next_seq}

        _ ->
          {[], nil}
      end
    end
  end

  defp read_home_pages_forward(_group_id, home_id, owner, cursor, 0, acc_msgs) do
    msgs = acc_msgs |> Enum.reverse() |> List.flatten()
    {extract_owner_home_updates(msgs, owner, home_id, nil), cursor}
  end

  defp read_home_pages_forward(group_id, home_id, owner, cursor, pages_left, acc_msgs) do
    case Conversations.list_group_conversation_message_page(group_id, home_id,
           after_seq: cursor,
           limit: @loop_home_page_limit
         ) do
      {:ok, %{"messages" => [_ | _] = msgs}} ->
        page_max = max_message_seq(msgs, cursor)

        if length(msgs) >= @loop_home_page_limit and page_max > cursor and pages_left > 1 do
          read_home_pages_forward(
            group_id,
            home_id,
            owner,
            page_max,
            pages_left - 1,
            [msgs | acc_msgs]
          )
        else
          all_msgs = [msgs | acc_msgs] |> Enum.reverse() |> List.flatten()
          {extract_owner_home_updates(all_msgs, owner, home_id, nil), page_max}
        end

      {:ok, %{"messages" => []}} ->
        if acc_msgs != [] do
          all_msgs = acc_msgs |> Enum.reverse() |> List.flatten()
          {extract_owner_home_updates(all_msgs, owner, home_id, nil), cursor}
        else
          {[], cursor}
        end

      {:error, {:range_gap, %{"head_seq" => head_seq}}}
      when is_integer(head_seq) and head_seq > 1 and head_seq - 1 > cursor ->
        read_home_pages_forward(
          group_id,
          home_id,
          owner,
          head_seq - 1,
          pages_left,
          acc_msgs
        )

      _ ->
        if acc_msgs != [] do
          all_msgs = acc_msgs |> Enum.reverse() |> List.flatten()
          {extract_owner_home_updates(all_msgs, owner, home_id, nil), cursor}
        else
          {[], cursor}
        end
    end
  end

  defp max_message_seq(msgs, fallback) do
    msgs
    |> Enum.reduce(fallback || 0, fn msg, acc ->
      case msg["seq"] do
        seq when is_integer(seq) and seq > acc -> seq
        _ -> acc
      end
    end)
  end

  defp extract_owner_home_updates(msgs, owner, home_id, min_created_at) do
    msgs
    |> Enum.filter(&direct_owner_home_message?(&1, owner, home_id, min_created_at))
    |> Enum.map(fn msg ->
      msg["content"]
      |> OwnerOrigin.sanitize_owner_text()
      |> context_line(@loop_home_update_item_bytes)
    end)
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.reverse()
    |> Enum.reduce_while({[], @loop_home_updates_max_bytes}, fn line, {acc, budget} ->
      size = byte_size(line) + 2

      if size > budget do
        {:halt, {acc, budget}}
      else
        {:cont, {[line | acc], budget - size}}
      end
    end)
    |> elem(0)
  end

  defp direct_owner_home_message?(
         %{"kind" => "message", "actor_type" => "user"} = msg,
         owner,
         home_id,
         min_created_at
       ) do
    sender_id = msg["user_id"] || msg["actor_id"]
    msg_type = get_in(msg, ["metadata", "message_type"])
    restricted? = get_in(msg, ["metadata", "restricted_session"]) == true
    origin = OwnerOrigin.record_origin(msg)

    origin_ok? =
      if is_map(origin),
        do: OwnerOrigin.direct_owner_origin?(origin, owner, home_id),
        else: msg["owner_comma_interaction_v1"] == true

    created_ok? =
      cond do
        is_nil(min_created_at) -> true
        is_integer(msg["created_at"]) -> msg["created_at"] >= min_created_at
        true -> true
      end

    sender_id == owner and
      origin_ok? and
      not restricted? and
      msg_type in [nil, "text", "quick_chat"] and
      created_ok? and
      not card_dismiss_only_message?(msg["content"])
  end

  defp direct_owner_home_message?(_, _, _, _), do: false

  defp card_dismiss_only_message?(content) when is_list(content) do
    Enum.any?(content, fn
      %{"type" => "question_answer", "skipped" => true} = ab ->
        not is_binary(ab["other"]) or String.trim(ab["other"]) == ""

      _ ->
        false
    end)
  end

  defp card_dismiss_only_message?(_), do: false

  defp read_portrait_entries(agent_id, budget_ms) do
    reply = Proc.alias()

    try do
      {:ok, _} =
        SystemsRuntime.Task.start(fn ->
          result = portrait_entries(agent_id)
          Proc.send(reply, {reply, result})
        end)

      SystemsClock.vreceive do
        {^reply, result} -> result
      after
        budget_ms -> :unavailable
      end
    after
      Proc.unalias(reply)
    end
  end

  defp portrait_entries(agent_id) do
    case AgentWorkspace.read(agent_id, MemberPortrait.path()) do
      {:ok, note} -> {:ok, note |> closed_portrait_statements() |> MemberPortrait.entries()}
      {:error, :not_found} -> {:ok, []}
      _ -> :unavailable
    end
  rescue
    _ -> :unavailable
  catch
    _, _ -> :unavailable
  end

  defp select_focus_lines(entries, terms) do
    entries
    |> Enum.sort_by(fn entry ->
      exclusion_rank = if(entry["kind"] == "exclusion", do: 1, else: 0)
      topic_rank = if(entry_matches_topic?(entry, terms), do: 0, else: 1)
      watch_rank = if(List.wrap(entry["watch"]) != [], do: 0, else: 1)
      {exclusion_rank, topic_rank, watch_rank}
    end)
    |> Stream.map(&focus_line/1)
    |> Stream.reject(&is_nil/1)
    |> Enum.reduce_while({[], @loop_focus_max_bytes, 0}, fn line, {acc, budget, count} ->
      size = byte_size(line) + if(acc == [], do: 2, else: 3)

      if size > budget do
        {:cont, {acc, budget, count}}
      else
        next_count = count + 1
        next_acc = [line | acc]
        next_budget = budget - size

        if next_count >= @loop_focus_max_items,
          do: {:halt, {next_acc, next_budget, next_count}},
          else: {:cont, {next_acc, next_budget, next_count}}
      end
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  defp focus_line(%{"kind" => kind, "text" => text, "watch" => watch, "seen" => %Date{}}) do
    line = Enum.join([kind <> ":" | watch] ++ [text], " ")

    if MemberPortrait.safe_reflection_label?(line),
      do: context_line(line, @loop_focus_line_bytes)
  end

  defp focus_line(_), do: nil

  defp topic_terms(loop_name) when is_binary(loop_name) do
    normalized = String.trim(loop_name)

    latin =
      Regex.scan(~r/[A-Za-z0-9]+(?:[-_][A-Za-z0-9]+)*/u, normalized)
      |> List.flatten()
      |> Enum.filter(&meaningful_latin_topic_token?(String.downcase(&1)))

    cjk =
      Regex.scan(~r/\p{Han}+/u, normalized)
      |> List.flatten()
      |> Enum.flat_map(&String.split(&1, @zh_topic_noise_re, trim: true))
      |> Enum.map(fn seg ->
        if String.length(seg) > 2, do: String.trim_trailing(seg, "的"), else: seg
      end)
      |> Enum.filter(&(String.length(&1) >= 2))

    (cjk ++ latin) |> Enum.uniq_by(&String.downcase/1)
  end

  defp topic_terms(_), do: []

  defp meaningful_latin_topic_token?(tok) do
    parts = String.split(tok, ~r/[-_]+/, trim: true)

    String.length(tok) >= 2 and
      not Regex.match?(~r/^\d+(?:[-_]\d+)*$/, tok) and
      not MapSet.member?(@en_topic_stopwords, tok) and
      Enum.any?(parts, fn part ->
        String.length(part) >= 2 and
          not Regex.match?(~r/^\d+$/, part) and
          not MapSet.member?(@en_topic_stopwords, part)
      end)
  end

  defp entry_matches_topic?(_entry, []), do: false

  defp entry_matches_topic?(entry, terms) when is_map(entry) do
    haystack = ([entry["text"] || ""] ++ List.wrap(entry["watch"])) |> Enum.join(" ")
    down = String.downcase(haystack)
    Enum.any?(terms, &ProactiveText.term_in_text?(&1, haystack, down))
  end

  defp context_line(text, limit) when is_binary(text) do
    line = text |> String.replace(~r/[\s\p{Cc}\p{Cf}]+/u, " ") |> String.trim()

    unless line == "" or SalixIM.MailInteraction.sensitive_subject?(line) or
             SalixStore.CredentialRedaction.contains_credential?(line) or
             SalixStore.StatementList.contains_credential?(line) or
             Regex.match?(
               ~r/\b(?:otp|passcode|verification code|sign[- ]?in code|password|secret|api[-_ ]?key)\b|验证码|一次性密码|\d{6,}/iu,
               line
             ) do
      line
      |> String.replace(~r{https?://\S+|\S+@\S+}iu, "[redacted]")
      |> String.replace(["<", ">"], " ")
      |> ProactiveText.slice_utf8(limit)
      |> ProactiveText.blank_to_nil()
    end
  end

  defp context_line(_, _), do: nil

  defp resolve_focus_workspace(tenant_id, group_id) do
    case Groups.get(group_id) do
      {:ok, %{"project_kind" => "privacy"}} ->
        {:ok, :privacy}

      {:ok, _group} ->
        with {:ok, owner_user_id} <- Workspaces.sole_owner_user_id(group_id),
             %Workspace{
               salix_tenant_id: ^tenant_id,
               status: "active",
               kind: "standard"
             } = workspace <- Repo.get_by(Workspace, salix_group_id: group_id) do
          {:ok, owner_user_id, workspace}
        else
          _ -> :ineligible
        end

      _ ->
        {:error, :standing_memory_unavailable}
    end
  end

  defp resolve_workspace(tenant_id, group_id) do
    case Groups.get(group_id) do
      {:ok, %{"project_kind" => "privacy"}} ->
        {:ok, :privacy}

      {:error, reason} when reason not in [:not_found, :invalid_group_id] ->
        {:error, :standing_memory_unavailable}

      _ ->
        with {:ok, owner_user_id} <- Workspaces.sole_owner_user_id(group_id),
             %Workspace{
               salix_tenant_id: ^tenant_id,
               status: "active",
               kind: kind
             } = workspace
             when kind in ["standard", "team"] <-
               Repo.get_by(Workspace, salix_group_id: group_id) do
          {:ok, owner_user_id, workspace}
        else
          _ -> :ineligible
        end
    end
  end
end
