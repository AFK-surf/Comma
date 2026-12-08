defmodule SalixAgent.Tools.ScheduleReceipt do
  @moduledoc """
  The confirmation a person gets after a Router creates a schedule for them.

  The platform, not the model, writes it from the stored schedule: its title,
  its next fire time in the asker's time where known (`text/4`), and whether
  it repeats. So a
  person can tell a reminder that exists from one the Router only described:
  no confirmation, no schedule. In production a Router told people their
  reminders were set or changed when no schedule backed them.

  Like the Task card (`SalixAgent.Tools.TaskCard`), the confirmation answers
  the message of the person the activation acts for, through the same
  authorization and provider path as an explicit provider call, and only for
  a person who wrote in Feishu, Lark or Slack in this Group. It follows the
  Task card's rules on whose request it is: a schedule the Router makes for
  its own follow-up (`own_work`), and a Slack person already answered before
  a schedule firing, Loop or Worker report woke the round
  (`TaskCard.person_superseded?/1`), get none. Any other source (a schedule
  firing, a Loop, a Worker report, the Comma app) gets none: `"not_sent"`.

  The send runs as a nested call whose egress fact is not kept, so it does
  not count as the Router's answer: the person's pending reply stays open.
  The send is bounded by the create call's remaining time; a failed send
  leaves the schedule as it is (`"failed"`).
  """

  require SystemsRuntime.Proc

  @max_title_chars 80
  @max_send_ms 10_000

  @doc """
  Sends the confirmation of `schedule` and returns its receipt for the tool
  result: `%{"status" => "sent" | "not_sent" | "failed"}`.
  """
  def publish(schedule, ctx, params, fire_times)
      when is_map(schedule) and is_map(ctx) and is_list(fire_times) do
    origin = SalixStore.ActingPerson.origin(ctx)

    with false <- SalixAgent.Tools.TaskCard.own_work?(params),
         false <- SalixAgent.Tools.TaskCard.person_superseded?(ctx),
         %{} = call <- call(origin, ctx, text(schedule, origin, fire_times, params)) do
      send_with_budget(call, ctx)
    else
      _ -> %{"status" => "not_sent"}
    end
  end

  @doc "The title a schedule keeps: one line, at most #{@max_title_chars} characters."
  def title(value) when is_binary(value) do
    value |> String.replace(~r/\s+/u, " ") |> String.trim() |> String.slice(0, @max_title_chars)
  end

  def title(_value), do: ""

  @doc """
  The confirmation text. `fire_times` are the next fire time and, for a
  recurring schedule, the one after it, in Unix ms: two dated times with
  their weekdays show the cadence without reading cron.

  The times are in the schedule's timezone, else the asker's device
  timezone, else the UTC offset of the `run_at` the Router wrote in `args`
  (`2026-12-09T10:00:00+08:00` shows as 10:00 UTC+8), else UTC. A stored
  one-shot schedule keeps only the instant, and a Feishu, Lark or Slack
  asker has no device timezone, so without that offset a reminder the
  Router set for 10:00 their time reads 02:00 UTC.
  """
  def text(schedule, origin, fire_times, args \\ %{}) do
    title = title(schedule["name"])
    zh? = chinese?(title) or chinese?(origin_text(origin))
    zone = zone(schedule, origin, args)
    tz = zone_label(zone)
    lang = if zh?, do: :zh, else: :en
    times = fire_times |> Enum.filter(&is_integer/1) |> Enum.map(&local_time(&1, zone, lang))

    case lang do
      :zh ->
        head = if title == "", do: "⏰ 定时已建好", else: "⏰ 定时已建好：" <> title
        head <> "\n" <> when_zh(schedule, times) <> "（#{tz}）"

      :en ->
        head = if title == "", do: "⏰ Schedule set", else: "⏰ Schedule set: " <> title
        head <> "\n" <> when_en(schedule, times) <> " (#{tz})"
    end
  end

  defp when_zh(%{"run_at" => run_at}, [next | _]) when is_integer(run_at),
    do: "时间：#{next}，只这一次"

  defp when_zh(%{"interval_minutes" => m}, [next | _]) when is_integer(m),
    do: "下次：#{next}，之后每 #{m} 分钟一次"

  defp when_zh(_schedule, [next, following | _]), do: "下次：#{next}，再下次：#{following}"
  defp when_zh(_schedule, [next]), do: "下次：#{next}，之后按同一周期重复"
  defp when_zh(_schedule, []), do: "时间：?"

  defp when_en(%{"run_at" => run_at}, [next | _]) when is_integer(run_at),
    do: "At: #{next}, once only"

  defp when_en(%{"interval_minutes" => m}, [next | _]) when is_integer(m),
    do: "Next: #{next}, then every #{m} min"

  defp when_en(_schedule, [next, following | _]), do: "Next: #{next}, then #{following}"
  defp when_en(_schedule, [next]), do: "Next: #{next}, then repeats on the same cadence"
  defp when_en(_schedule, []), do: "At: ?"

  # An IANA zone name, or the UTC offset in seconds of the Router's `run_at`.
  defp zone(schedule, origin, args) do
    Enum.find(
      [schedule["timezone"], is_map(origin) && origin["source_timezone"]],
      &(is_binary(&1) and &1 != "" and match?({:ok, _}, DateTime.now(&1)))
    ) || run_at_offset(schedule, args) || "UTC"
  end

  defp run_at_offset(%{"run_at" => run_at}, %{} = args) when is_integer(run_at) do
    with value when is_binary(value) <- args["run_at"] || args[:run_at],
         {:ok, _at, offset} when offset != 0 <- DateTime.from_iso8601(String.trim(value)) do
      offset
    else
      _ -> nil
    end
  end

  defp run_at_offset(_schedule, _args), do: nil

  defp zone_label(zone) when is_binary(zone), do: zone

  defp zone_label(offset) when is_integer(offset) do
    sign = if offset < 0, do: "-", else: "+"
    hours = div(abs(offset), 3_600)
    minutes = div(rem(abs(offset), 3_600), 60)
    minutes = if minutes == 0, do: "", else: ":" <> String.pad_leading("#{minutes}", 2, "0")
    "UTC#{sign}#{hours}#{minutes}"
  end

  @weekdays_zh ~w(周一 周二 周三 周四 周五 周六 周日)
  @weekdays_en ~w(Mon Tue Wed Thu Fri Sat Sun)

  defp local_time(ms, zone, lang) do
    with {:ok, utc} <- DateTime.from_unix(ms, :millisecond),
         {:ok, local} <- shift(utc, zone) do
      names = if lang == :zh, do: @weekdays_zh, else: @weekdays_en
      day = Enum.at(names, Date.day_of_week(local) - 1)
      Calendar.strftime(local, "%Y-%m-%d ") <> day <> Calendar.strftime(local, " %H:%M")
    else
      _ -> "?"
    end
  end

  defp shift(utc, zone) when is_binary(zone), do: DateTime.shift_zone(utc, zone)

  defp shift(utc, offset) when is_integer(offset),
    do: {:ok, utc |> DateTime.to_naive() |> NaiveDateTime.add(offset, :second)}

  defp chinese?(text) when is_binary(text), do: Regex.match?(~r/\p{Han}/u, text)
  defp chinese?(_text), do: false

  defp origin_text(%{"source_text" => text}) when is_binary(text), do: text
  defp origin_text(_origin), do: nil

  # Only a person who wrote in this Group, as the activation's acting person,
  # gets the confirmation, under their own message.
  defp call(%{"provider" => provider} = origin, ctx, text)
       when provider in ["feishu", "lark", "slack"] do
    target = origin["provider_context"] || %{}

    if origin["source_actor_type"] == "provider_user" and
         origin["agent_group_id"] == ctx[:group_id] and
         is_binary(origin["source_message_id"]) and
         origin["source_message_id"] == SalixStore.ActingPerson.source_message_id(ctx) and
         target["app_authored"] != true and present?(target["connect_id"]) do
      provider_call(provider, target, text, ctx)
    end
  end

  defp call(_origin, _ctx, _text), do: nil

  defp provider_call("lark", target, text, ctx) do
    with reply_to when is_binary(reply_to) <- reply_to(target),
         true <- present?(target["chat_id"]) do
      dispatch(ctx, "im_api.lark.send_message", %{
        "connect_id" => target["connect_id"],
        "chat_id" => target["chat_id"],
        "reply_to" => reply_to,
        "text" => text
      })
    else
      _ -> nil
    end
  end

  defp provider_call("feishu", target, text, ctx) do
    group? = target["chat_type"] != "p2p"

    with reply_to when is_binary(reply_to) <- reply_to(target),
         true <- present?(target["chat_id"]) do
      dispatch(ctx, "im_api.feishu.reply_text", %{
        "connect_id" => target["connect_id"],
        "chat_id" => target["chat_id"],
        "chat_type" => if(group?, do: "group", else: "p2p"),
        "message_id" => reply_to,
        "reply_in_thread" => group?,
        "text" => text
      })
    else
      _ -> nil
    end
  end

  defp provider_call("slack", target, text, ctx) do
    channel = target["channel_id"]
    thread = target["thread_ts"] || target["message_ts"]

    if present?(channel) and present?(thread) do
      dispatch(ctx, "im_api.slack.reply_message", %{
        "connect_id" => target["connect_id"],
        "channel" => channel,
        "thread_ts" => thread,
        "text" => text
      })
    end
  end

  defp reply_to(target),
    do: Enum.find([target["root_message_id"], target["message_id"]], &present?/1)

  defp dispatch(ctx, name, args),
    do: %{id: to_string(ctx[:tool_call_id]) <> ":schedule-receipt", name: name, args: args}

  # Keep time to return the created schedule before the create call's
  # deadline; bound the whole send, authorization included.
  defp send_with_budget(call, ctx) do
    remaining =
      min(
        @max_send_ms,
        (ctx[:tool_deadline_ms] || SystemsClock.monotonic_time(:millisecond) + @max_send_ms) -
          SystemsClock.monotonic_time(:millisecond) - 1_000
      )

    if remaining > 0 do
      previous = SystemsRuntime.Proc.trap_exit(true)
      task = SystemsRuntime.Task.async(fn -> deliver(call, ctx) end)

      try do
        case SystemsClock.yield(task, remaining) ||
               SystemsRuntime.Task.shutdown(task, :brutal_kill) do
          {:ok, receipt} -> receipt
          _ -> %{"status" => "failed"}
        end
      after
        SystemsRuntime.Proc.receive do
          {:EXIT, pid, _} when pid == task.pid -> :ok
        after
          0 -> :ok
        end

        SystemsRuntime.Proc.trap_exit(previous)
      end
    else
      %{"status" => "failed"}
    end
  end

  defp deliver(call, ctx) do
    case SalixAgent.SessionToolDispatch.execute(
           [call],
           ctx
           |> Map.delete(:calls_prepared)
           |> Map.delete(:defer_tool_observations)
           |> Map.put(:llm_tool_envelope, false)
         ) do
      [%{error: true}] -> %{"status" => "failed"}
      [%{}] -> %{"status" => "sent"}
      _ -> %{"status" => "failed"}
    end
  rescue
    _ -> %{"status" => "failed"}
  catch
    :exit, _ -> %{"status" => "failed"}
  end

  defp present?(value), do: is_binary(value) and value != ""
end
