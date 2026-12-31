defmodule SalixIM.ControlCommand.Schedules do
  @moduledoc """
  Fail-closed, read-only summary of a Group's Schedules and Background Loops
  for the `schedules` control command (`SalixIM.ControlCommand`).

  Queries the full Swarm (every active agent in the group plus Task-bound
  Schedules and Loops) via `SalixIM.Ports.GroupSchedules`, applies the same
  fail-closed visibility boundary as `BridgeForTeams.WorkVisibility`, and emits
  only sanitized public fields (public label, cadence, status, next UTC trigger
  time). Prompt bodies, raw event descriptions, and private or unknown-origin
  items are never expanded in chat.
  """

  require Logger

  alias SalixIM.{Conversations, GroupDirectory, Locale}
  alias SalixIM.Ports.{GroupSchedules, Organizations}
  alias SalixStore.Ids

  @max_shown 25
  @max_name_chars 60
  @inactive_statuses ["ended", "archived"]
  @inactive_pause_reasons ["archive", "widget_archived"]
  @control_char_regex ~r/[\p{Cc}\p{Cf}]/u
  @unsafe_uri_regex ~r/(?:[a-z][a-z0-9+\-.]*:\/\/|www\.|mailto:)/i
  @unsafe_domain_regex ~r/(?<![a-z0-9])(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,}(?::\d{2,5})?(?:\/[^\s]*)?(?![a-z0-9-])/iu
  @unsafe_target_regex ~r/(?:[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}|<[@#!][^>]*>|#[a-z0-9_-]{2,})/i
  @dashboard_schedules_path_regex ~r/\A\/orgs\/[^\/]+\/projects\/[^\/]+\/schedules\z/
  @deliver_to_skip_keys MapSet.new(["provider", "kind", "type", "chat_type", "mode"])
  @deliver_to_target_keys MapSet.new([
                            "chat_id",
                            "connect_id",
                            "channel",
                            "channel_id",
                            "thread_ts",
                            "conversation_id",
                            "user_id",
                            "open_id",
                            "target",
                            "webhook",
                            "url",
                            "email",
                            "to",
                            "address",
                            "recipient",
                            "destination"
                          ])

  @doc """
  Render the chat-safe summary of public Schedules and Background Loops for
  `group_id`.
  """
  @spec render(String.t(), String.t() | nil, keyword()) :: String.t()
  def render(group_id, router_agent_id \\ nil, opts \\ []) when is_binary(group_id) do
    zh? = Locale.zh?(opts[:locale])
    dashboard_url = safe_dashboard_url(group_id)

    case GroupDirectory.list_group_agents(group_id) do
      {:ok, agents} ->
        agent_ids = collect_agent_ids(agents, router_agent_id)
        active_agent_ids = MapSet.new(agent_ids)
        heartbeat_ids = collect_heartbeat_ids(agents)

        schedules_res = GroupSchedules.list_schedules(agent_ids, group_id)
        loops_res = GroupSchedules.list_loops(agent_ids, group_id)

        format_results(
          group_id,
          schedules_res,
          loops_res,
          heartbeat_ids,
          active_agent_ids,
          dashboard_url,
          zh?
        )

      {:error, reason} ->
        Logger.warning(
          "salix control command schedules agent list failed group_id=#{group_id} reason=#{inspect(reason)}"
        )

        msg =
          if zh?,
            do: "暂时无法获取定时任务列表。",
            else: "Schedules are unavailable right now."

        append_dashboard(msg, dashboard_url, zh?)
    end
  end

  defp collect_agent_ids(agents, router_agent_id) do
    ids =
      agents
      |> Enum.map(& &1["agent_id"])
      |> Enum.filter(&(is_binary(&1) and &1 != ""))

    if is_binary(router_agent_id) and router_agent_id != "",
      do: Enum.uniq([router_agent_id | ids]),
      else: Enum.uniq(ids)
  end

  defp collect_heartbeat_ids(agents) do
    agents
    |> Enum.map(& &1["heartbeat_schedule_id"])
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> MapSet.new()
  end

  defp format_results(
         _group_id,
         {:error, s_reason},
         {:error, l_reason},
         _hb_ids,
         _active_agent_ids,
         dashboard_url,
         zh?
       ) do
    Logger.warning(
      "salix control command schedules unavailable schedules=#{inspect(s_reason)} loops=#{inspect(l_reason)}"
    )

    msg =
      if zh?,
        do: "暂时无法获取定时任务列表。",
        else: "Schedules are unavailable right now."

    append_dashboard(msg, dashboard_url, zh?)
  end

  defp format_results(
         group_id,
         schedules_res,
         loops_res,
         heartbeat_ids,
         active_agent_ids,
         dashboard_url,
         zh?
       ) do
    {pub_schedules, priv_schedules, schedules_warning} =
      case schedules_res do
        {:ok, list} when is_list(list) ->
          {pub, priv} = classify_schedules(list, heartbeat_ids, active_agent_ids, zh?)
          {pub, priv, nil}

        {:error, reason} ->
          Logger.warning("salix control command schedules read failed: #{inspect(reason)}")

          {[], 0, if(zh?, do: "暂时无法读取定时任务。", else: "Schedules could not be read right now.")}
      end

    {pub_loops, priv_loops, loops_warning} =
      case loops_res do
        {:ok, list} when is_list(list) ->
          {pub, priv} = classify_loops(list, active_agent_ids, zh?)
          {pub, priv, nil}

        {:error, reason} ->
          Logger.warning("salix control command loops read failed: #{inspect(reason)}")

          {[], 0,
           if(zh?,
             do: "暂时无法读取后台循环。",
             else: "Background Loops could not be read right now."
           )}
      end

    private_count = priv_schedules + priv_loops
    sorted = (pub_schedules ++ pub_loops) |> Enum.sort_by(&sort_key/1)
    shown = Enum.take(sorted, @max_shown)
    overflow = length(sorted) - length(shown)

    task_titles = load_task_titles(group_id, shown)

    body_lines =
      cond do
        shown != [] ->
          header =
            cond do
              schedules_warning != nil and zh? -> "后台循环（公开 #{length(sorted)} 项）"
              schedules_warning != nil -> "Background Loops (#{length(sorted)} public)"
              loops_warning != nil and zh? -> "定时任务（公开 #{length(sorted)} 项）"
              loops_warning != nil -> "Schedules (#{length(sorted)} public)"
              zh? -> "定时任务与后台循环（公开 #{length(sorted)} 项）"
              true -> "Schedules & Loops (#{length(sorted)} public)"
            end

          items = Enum.map(shown, &format_item(&1, task_titles, zh?))

          more =
            cond do
              overflow > 0 and zh? -> ["（控制台还有 +#{overflow} 项）"]
              overflow > 0 -> ["(+#{overflow} more in dashboard)"]
              true -> []
            end

          [header | items] ++ more

        schedules_warning != nil ->
          cond do
            private_count > 0 and zh? -> ["未找到公开的后台循环。"]
            private_count > 0 -> ["No public background loops found."]
            zh? -> ["当前没有运行中的公开后台循环。"]
            true -> ["No active public background loops found."]
          end

        loops_warning != nil ->
          cond do
            private_count > 0 and zh? -> ["未找到公开的定时任务。"]
            private_count > 0 -> ["No public schedules found."]
            zh? -> ["当前没有运行中的公开定时任务。"]
            true -> ["No active public schedules found."]
          end

        private_count > 0 ->
          if zh?,
            do: ["当前分组没有公开的定时任务或后台循环。"],
            else: ["No public schedules or loops in this Swarm."]

        true ->
          if zh?,
            do: ["当前分组没有运行中的定时任务或后台循环。"],
            else: ["No active schedules or loops in this Swarm."]
      end

    warning_lines = Enum.reject([schedules_warning, loops_warning], &is_nil/1)

    private_lines =
      if private_count > 0 do
        if zh? do
          hidden_label =
            cond do
              schedules_warning != nil -> "后台循环"
              loops_warning != nil -> "定时任务"
              true -> "定时任务/后台循环"
            end

          ["已隐藏 #{private_count} 项私密#{hidden_label} — 请在控制台的定时任务页面查看你自己的项目。"]
        else
          hidden_label =
            cond do
              schedules_warning != nil -> plural(private_count, "loop", "loops")
              loops_warning != nil -> plural(private_count, "schedule", "schedules")
              true -> plural(private_count, "schedule/loop", "schedules/loops")
            end

          [
            "#{private_count} private #{hidden_label} hidden — " <>
              "open Schedules in the dashboard to view yours."
          ]
        end
      else
        []
      end

    (body_lines ++ warning_lines ++ private_lines)
    |> Enum.join("\n")
    |> append_dashboard(dashboard_url, zh?)
  end

  # ---- fail-closed classification ----

  defp classify_schedules(schedules, heartbeat_ids, active_agent_ids, zh?) do
    Enum.reduce(schedules, {[], 0}, fn schedule, {public, private_count} ->
      cond do
        not is_map(schedule) ->
          {public, private_count}

        heartbeat_schedule?(schedule, heartbeat_ids) ->
          {public, private_count}

        inactive_schedule?(schedule) ->
          {public, private_count}

        archived_agent_schedule?(schedule, active_agent_ids) ->
          {public, private_count}

        public_schedule?(schedule) ->
          {[normalize_schedule(schedule, zh?) | public], private_count}

        true ->
          {public, private_count + 1}
      end
    end)
  end

  defp heartbeat_schedule?(schedule, heartbeat_ids) do
    schedule["kind"] == "heartbeat" or
      (is_binary(schedule["id"]) and MapSet.member?(heartbeat_ids, schedule["id"]))
  end

  defp inactive_schedule?(schedule) do
    schedule["status"] in @inactive_statuses or schedule["paused_by"] in @inactive_pause_reasons
  end

  defp archived_agent_schedule?(schedule, active_agent_ids) do
    schedule_target_type(schedule) != "task" and
      present?(schedule["agent_id"]) and
      not MapSet.member?(active_agent_ids, schedule["agent_id"])
  end

  defp schedule_target_type(schedule) do
    cond do
      is_binary(schedule["target_type"]) and schedule["target_type"] != "" ->
        schedule["target_type"]

      is_binary(schedule["receiver"]) and schedule["receiver"] != "" ->
        schedule["receiver"]

      present?(schedule["agent_id"]) ->
        "agent"

      true ->
        nil
    end
  end

  defp public_schedule?(schedule) do
    case schedule_target_type(schedule) do
      "task" ->
        true

      "agent" ->
        cond do
          is_map(schedule["meeting_preparation"]) -> true
          not present?(schedule["session_id"]) -> true
          true -> match?(%{"private" => false}, schedule["origin_chat"])
        end

      _other ->
        false
    end
  end

  defp classify_loops(loops, active_agent_ids, zh?) do
    Enum.reduce(loops, {[], 0}, fn loop, {public, private_count} ->
      cond do
        not is_map(loop) ->
          {public, private_count}

        inactive_loop?(loop) ->
          {public, private_count}

        archived_agent_loop?(loop, active_agent_ids) ->
          {public, private_count}

        public_loop?(loop) ->
          {[normalize_loop(loop, zh?) | public], private_count}

        true ->
          {public, private_count + 1}
      end
    end)
  end

  defp inactive_loop?(loop) do
    loop["status"] in @inactive_statuses or loop["paused_by"] in @inactive_pause_reasons
  end

  defp archived_agent_loop?(loop, active_agent_ids) do
    if present?(loop["agent_id"]) do
      not MapSet.member?(active_agent_ids, loop["agent_id"])
    else
      not present?(loop["task_conversation_id"])
    end
  end

  defp loop_kind(loop) do
    cond do
      present?(loop["task_conversation_id"]) -> "task"
      loop["proactive"] == true -> "proactive"
      is_binary(loop["kind"]) and loop["kind"] != "" -> loop["kind"]
      true -> nil
    end
  end

  defp public_loop?(loop) do
    case loop_kind(loop) do
      "task" -> true
      kind when kind in ["agent", "chat"] -> match?(%{"private" => false}, loop["origin_chat"])
      _other -> false
    end
  end

  # ---- normalization & sorting ----

  defp normalize_schedule(schedule, zh?) do
    status = normalize_status(schedule["status"], "active")

    next_ms =
      if status == "active" and is_integer(schedule["next_fire_at"]),
        do: schedule["next_fire_at"]

    %{
      kind: :schedule,
      source: schedule_target_type(schedule) || "unknown",
      id: to_str(schedule["id"]),
      task_id: schedule_task_id(schedule),
      raw_name: schedule["name"],
      deliver_to_values: extract_deliver_to_values(schedule["deliver_to"]),
      cadence: schedule_cadence(schedule, zh?),
      status: status,
      next_ms: next_ms
    }
  end

  defp normalize_loop(loop, zh?) do
    status = normalize_status(loop["status"], "active")
    next_ms = if status == "active" and is_integer(loop["next_run_at"]), do: loop["next_run_at"]

    %{
      kind: :loop,
      source: loop_kind(loop) || "unknown",
      id: to_str(loop["loop_id"] || loop["id"]),
      task_id: nonblank(loop["task_conversation_id"]),
      raw_name: loop["name"],
      deliver_to_values: extract_deliver_to_values(loop["deliver_to"]),
      cadence: loop_cadence(loop, zh?),
      status: status,
      next_ms: next_ms
    }
  end

  defp extract_deliver_to_values(value) do
    case do_extract_deliver_to_values(value, []) do
      :unsafe_target -> :unsafe_target
      list -> Enum.uniq(list)
    end
  end

  defp do_extract_deliver_to_values(_value, :unsafe_target), do: :unsafe_target

  defp do_extract_deliver_to_values(map, acc) when is_map(map) do
    public_target? = Map.get(map, "private") == false or Map.get(map, :private) == false

    Enum.reduce_while(map, acc, fn {k, v}, inner_acc ->
      key = deliver_to_key(k)

      next =
        cond do
          MapSet.member?(@deliver_to_skip_keys, key) ->
            inner_acc

          key == "chat_name" ->
            if public_target?,
              do: inner_acc,
              else: collect_target_strings(v, inner_acc)

          MapSet.member?(@deliver_to_target_keys, key) ->
            collect_target_strings(v, inner_acc)

          is_map(v) or is_list(v) ->
            do_extract_deliver_to_values(v, inner_acc)

          true ->
            inner_acc
        end

      case next do
        :unsafe_target -> {:halt, :unsafe_target}
        other -> {:cont, other}
      end
    end)
  end

  defp do_extract_deliver_to_values(list, acc) when is_list(list) do
    Enum.reduce_while(list, acc, fn v, inner_acc ->
      case do_extract_deliver_to_values(v, inner_acc) do
        :unsafe_target -> {:halt, :unsafe_target}
        other -> {:cont, other}
      end
    end)
  end

  defp do_extract_deliver_to_values(val, acc) when is_binary(val),
    do: collect_target_strings(val, acc)

  defp do_extract_deliver_to_values(_other, acc), do: acc

  defp collect_target_strings(_val, :unsafe_target), do: :unsafe_target

  defp collect_target_strings(val, acc) when is_binary(val) do
    if Regex.match?(@control_char_regex, val) do
      :unsafe_target
    else
      case val |> String.trim() |> normalize_label_spaces() do
        "" -> acc
        normalized -> [String.downcase(normalized) | acc]
      end
    end
  end

  defp collect_target_strings(list, acc) when is_list(list) do
    Enum.reduce_while(list, acc, fn v, inner_acc ->
      case collect_target_strings(v, inner_acc) do
        :unsafe_target -> {:halt, :unsafe_target}
        other -> {:cont, other}
      end
    end)
  end

  defp collect_target_strings(map, acc) when is_map(map) do
    Enum.reduce_while(map, acc, fn {k, v}, inner_acc ->
      next =
        if MapSet.member?(@deliver_to_skip_keys, deliver_to_key(k)),
          do: inner_acc,
          else: collect_target_strings(v, inner_acc)

      case next do
        :unsafe_target -> {:halt, :unsafe_target}
        other -> {:cont, other}
      end
    end)
  end

  defp collect_target_strings(_other, acc), do: acc

  defp deliver_to_key(k) when is_binary(k), do: String.downcase(k)
  defp deliver_to_key(k) when is_atom(k), do: k |> Atom.to_string() |> String.downcase()
  defp deliver_to_key(_k), do: ""

  defp schedule_task_id(%{"payload" => %{"conversation_id" => id}}) when is_binary(id),
    do: nonblank(id)

  defp schedule_task_id(%{"conversation_id" => id}) when is_binary(id),
    do: nonblank(id)

  defp schedule_task_id(_schedule), do: nil

  defp sort_key(%{next_ms: next_ms, id: id}) when is_integer(next_ms), do: {0, next_ms, id}
  defp sort_key(%{id: id}), do: {1, 0, id}

  # ---- bounded Task title lookup ----

  defp load_task_titles(group_id, shown) do
    task_ids =
      shown
      |> Enum.map(& &1.task_id)
      |> Enum.filter(&(is_binary(&1) and Ids.valid_conversation_id?(&1)))
      |> Enum.uniq()

    if task_ids == [] do
      %{}
    else
      case Conversations.get_group_conversation_records(group_id, task_ids) do
        {:ok, records} when is_map(records) ->
          Map.new(records, fn {id, record} -> {id, nonblank(record["title"])} end)

        {:error, reason} ->
          Logger.warning(
            "salix control command schedules task title lookup failed group_id=#{group_id} reason=#{inspect(reason)}"
          )

          %{}
      end
    end
  end

  # ---- formatting (4 safe fields only: public label, cadence, status, next UTC) ----

  defp format_item(item, task_titles, zh?) do
    name = item_name(item, task_titles, zh?)

    next_part =
      case format_utc(item.next_ms) do
        nil -> ""
        utc -> if(zh?, do: " · 下次 ", else: " · next ") <> utc
      end

    "• #{name} — #{item.cadence} · #{status_label(item.status, zh?)}#{next_part}"
  end

  defp status_label("active", true), do: "运行中"
  defp status_label("paused", true), do: "已暂停"
  defp status_label("pending", true), do: "待启动"
  defp status_label("failed", true), do: "失败"
  defp status_label(_status, true), do: "状态未知"
  defp status_label(status, false) when status in ~w(active paused pending failed), do: status
  defp status_label(_status, false), do: "unknown"

  defp item_name(%{kind: :loop, deliver_to_values: :unsafe_target}, _task_titles, zh?),
    do: if(zh?, do: "后台循环", else: "Background loop")

  defp item_name(%{kind: :schedule, deliver_to_values: :unsafe_target}, _task_titles, zh?),
    do: if(zh?, do: "定时任务", else: "Scheduled task")

  defp item_name(
         %{kind: :loop, raw_name: raw_name, task_id: task_id, deliver_to_values: forbidden},
         task_titles,
         zh?
       ) do
    safe_public_label(raw_name, forbidden) ||
      safe_public_label(task_titles[task_id], forbidden) ||
      if(zh?, do: "后台循环", else: "Background loop")
  end

  defp item_name(
         %{
           kind: :schedule,
           source: "task",
           task_id: task_id,
           raw_name: raw_name,
           deliver_to_values: forbidden
         },
         task_titles,
         zh?
       ) do
    safe_public_label(task_titles[task_id], forbidden) ||
      safe_public_label(raw_name, forbidden) ||
      if(zh?, do: "定时任务", else: "Scheduled task")
  end

  defp item_name(
         %{kind: :schedule, raw_name: raw_name, deliver_to_values: forbidden},
         _task_titles,
         zh?
       ) do
    safe_public_label(raw_name, forbidden) || if(zh?, do: "定时任务", else: "Scheduled task")
  end

  defp safe_public_label(value, forbidden_values) when is_binary(value) do
    if Regex.match?(@control_char_regex, value) do
      nil
    else
      trimmed = String.trim(value)

      if trimmed == "" do
        nil
      else
        normalized = normalize_label_spaces(trimmed)
        downcased = String.downcase(normalized)

        cond do
          Regex.match?(@unsafe_uri_regex, normalized) ->
            nil

          Regex.match?(@unsafe_domain_regex, normalized) ->
            nil

          Regex.match?(@unsafe_target_regex, normalized) ->
            nil

          Enum.any?(forbidden_values, &String.contains?(downcased, &1)) ->
            nil

          true ->
            if String.length(normalized) > @max_name_chars,
              do: String.slice(normalized, 0, @max_name_chars - 1) <> "…",
              else: normalized
        end
      end
    end
  end

  defp safe_public_label(_value, _forbidden_values), do: nil

  defp normalize_label_spaces(value) when is_binary(value) do
    String.replace(value, ~r/\s+/u, " ")
  end

  defp schedule_cadence(%{"interval_minutes" => mins}, zh?) when is_integer(mins) and mins > 0,
    do: format_interval(mins, zh?)

  defp schedule_cadence(%{"cron" => expr} = schedule, _zh?) when is_binary(expr) and expr != "" do
    tz = nonblank(schedule["timezone"]) || "UTC"
    "#{String.trim(expr)} (#{tz})"
  end

  defp schedule_cadence(%{"run_at" => run_at}, zh?) when is_integer(run_at),
    do: if(zh?, do: "单次", else: "Once")

  defp schedule_cadence(_schedule, zh?), do: if(zh?, do: "定时任务", else: "Scheduled")

  defp loop_cadence(%{"trigger" => %{"every_minutes" => mins}}, zh?)
       when is_integer(mins) and mins > 0,
       do: format_interval(mins, zh?)

  defp loop_cadence(%{"trigger" => %{"cron" => expr} = trigger}, _zh?)
       when is_binary(expr) and expr != "" do
    tz = nonblank(trigger["timezone"]) || "UTC"
    "#{String.trim(expr)} (#{tz})"
  end

  defp loop_cadence(%{"trigger" => %{"events" => ev}}, zh?) when is_binary(ev) and ev != "",
    do: if(zh?, do: "事件触发", else: "Event-triggered")

  defp loop_cadence(%{"product_event" => ev}, zh?) when is_binary(ev) and ev != "",
    do: if(zh?, do: "事件触发", else: "Event-triggered")

  defp loop_cadence(_loop, zh?), do: if(zh?, do: "后台循环", else: "Background loop")

  defp format_interval(mins, zh?) when rem(mins, 1440) == 0 do
    days = div(mins, 1440)
    if zh?, do: "每 #{days} 天", else: "Every #{days} #{plural(days, "day", "days")}"
  end

  defp format_interval(mins, zh?) when rem(mins, 60) == 0 do
    hours = div(mins, 60)
    if zh?, do: "每 #{hours} 小时", else: "Every #{hours} #{plural(hours, "hour", "hours")}"
  end

  defp format_interval(mins, zh?) do
    if zh?, do: "每 #{mins} 分钟", else: "Every #{mins} #{plural(mins, "minute", "minutes")}"
  end

  defp format_utc(ms) when is_integer(ms) do
    case DateTime.from_unix(ms, :millisecond) do
      {:ok, dt} -> Calendar.strftime(dt, "%Y-%m-%d %H:%M UTC")
      {:error, _} -> nil
    end
  end

  defp format_utc(_ms), do: nil

  defp normalize_status(status, default) when is_binary(status) do
    case String.trim(status) do
      "" -> default
      trimmed -> String.downcase(trimmed)
    end
  end

  defp normalize_status(_status, default), do: default

  # ---- fault-isolated dashboard URL ----

  defp safe_dashboard_url(group_id) do
    case Organizations.schedules_url(group_id) do
      url when is_binary(url) ->
        if valid_dashboard_url?(url), do: String.trim(url), else: nil

      _ ->
        nil
    end
  rescue
    error ->
      Logger.warning(
        "salix control command schedules_url failed group_id=#{group_id} error=#{Exception.message(error)}"
      )

      nil
  catch
    kind, reason ->
      Logger.warning(
        "salix control command schedules_url exited group_id=#{group_id} reason=#{inspect({kind, reason})}"
      )

      nil
  end

  defp valid_dashboard_url?(url) when is_binary(url) do
    case url |> String.trim() |> URI.parse() do
      %URI{
        scheme: scheme,
        host: host,
        path: path,
        query: nil,
        fragment: nil,
        userinfo: nil
      }
      when scheme in ["http", "https"] and is_binary(host) and host != "" and is_binary(path) ->
        Regex.match?(@dashboard_schedules_path_regex, path)

      _ ->
        false
    end
  end

  defp append_dashboard(text, url, zh?) when is_binary(url) do
    case String.trim(url) do
      "" -> text
      trimmed -> text <> if(zh?, do: "\n控制台：", else: "\nDashboard: ") <> trimmed
    end
  end

  defp append_dashboard(text, _url, _zh?), do: text

  defp plural(1, singular, _plural), do: singular
  defp plural(_count, _singular, plural), do: plural

  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(_value), do: false

  defp nonblank(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp nonblank(_value), do: nil

  defp to_str(value) when is_binary(value), do: value
  defp to_str(_value), do: ""
end
