defmodule SalixAgent.Tools.TaskCard do
  require SystemsRuntime.Proc

  @moduledoc false

  # The current turn source is the activation's last person, even after the
  # Router answered that person and a schedule, a loop or a Worker report woke
  # a later round. A Router that waits keeps one activation open, so a Task
  # created for that later input would otherwise take the person's thread for
  # its card and its reply source. A person still waiting for a reply keeps
  # the Task, whatever arrived after them, unless the Router says the Task is
  # its own work: a duty or initiative of its own that no source asked for,
  # which nothing in the activation can tell apart from the person's request.
  #
  # Without a current person, a Task that the server gave a
  # `task_reply_source` (returned by `internal.task.create`, never taken from
  # the model's arguments) still gets its card in that thread, for example a
  # Task the Router splits off when a Worker reports. The card joins the
  # thread's existing card (`SalixIM.TaskCardProjection.rollup_anchor/3`).
  def after_create(result, ctx, params \\ %{}) do
    cond do
      own_work?(params) ->
        no_card(result, "own_work")

      person_superseded?(ctx) ->
        reply_source_card(result, ctx) || no_card(result, "person_superseded")

      true ->
        publish_card(result, ctx, SalixStore.ActingPerson.origin(ctx))
    end
  end

  defp no_card(result, reason) do
    if result["created"] == true do
      Map.put(result, "task_card", %{
        "status" => "not_applicable",
        "reason" => reason,
        "next_action" => "No Task card is published or required for this Task's source."
      })
    else
      result
    end
  end

  defp not_auto_published(result, reason) do
    if result["created"] == true do
      Map.put(result, "task_card", %{
        "status" => "not_auto_published",
        "reason" => reason,
        "next_action" =>
          "No automatic Task card was published for this source. Only call a provider's post_task_card if this Task serves a pending external Slack thread with known coordinates that requires one."
      })
    else
      result
    end
  end

  defp manual_required(result, reason, next_action) do
    if result["created"] == true do
      Map.put(result, "task_card", %{
        "status" => "manual_required",
        "reason" => reason,
        "next_action" => next_action
      })
    else
      result
    end
  end

  # The card call for the server-written reply source of the created Task,
  # or nil when it has none.
  defp reply_source_card(%{"created" => true} = result, ctx) do
    case reply_source_call(result["task_reply_source"], result["conversation_id"], ctx) do
      nil -> nil
      call -> Map.put(result, "task_card", publish_with_budget(call, ctx))
    end
  end

  defp reply_source_card(_result, _ctx), do: nil

  defp reply_source_call(%{"provider" => "slack"} = source, conversation_id, ctx) do
    if present?(source["connect_id"]) and present?(source["channel"]) and
         present?(source["thread_ts"]) and present?(conversation_id) do
      %{
        id: to_string(ctx[:tool_call_id]) <> ":task-card",
        name: "im_api.slack.post_task_card",
        args: %{
          "connect_id" => source["connect_id"],
          "conversation_id" => conversation_id,
          "channel" => source["channel"],
          "thread_ts" => source["thread_ts"]
        }
      }
    end
  end

  defp reply_source_call(%{"provider" => provider} = source, conversation_id, ctx)
       when provider in ["feishu", "lark"] do
    reply_to = Enum.find([source["root_message_id"], source["message_id"]], &present?/1)

    if present?(source["connect_id"]) and present?(source["chat_id"]) and present?(reply_to) and
         present?(conversation_id) do
      %{
        id: to_string(ctx[:tool_call_id]) <> ":task-card",
        name: "im_api.#{provider}.post_task_card",
        args: %{
          "connect_id" => source["connect_id"],
          "conversation_id" => conversation_id,
          "chat_id" => source["chat_id"],
          "message_id" => reply_to,
          "chat_type" => if(source["chat_type"] == "p2p", do: "p2p", else: "group")
        }
      }
    end
  end

  defp reply_source_call(_source, _conversation_id, _ctx), do: nil

  @doc false
  def own_work?(params) when is_map(params),
    do: Map.get(params, "own_work", Map.get(params, :own_work)) == true

  def own_work?(_params), do: false

  @doc false
  def person_superseded?(ctx) do
    case SalixStore.ActingPerson.origin(ctx) do
      %{"source_message_id" => source} = origin when is_binary(source) ->
        not no_person?(origin) and answered?(origin, ctx[:pending_reply_targets]) and
          ctx
          |> later_sources(source)
          |> Enum.any?(&(not person_source?(&1, ctx)))

      _origin ->
        false
    end
  end

  # Only Slack keeps reply targets. A Slack person is answered once no reply
  # target for the thread is pending. Without that state a person stays current.
  defp answered?(%{"provider" => "slack"} = origin, targets) when is_list(targets) do
    context = origin["provider_context"] || %{}
    thread = slack_thread_ts(context)

    not Enum.any?(targets, fn target ->
      target["kind"] != "task_card" and target["connect_id"] == context["connect_id"] and
        target["channel"] == context["channel_id"] and target["thread_ts"] == thread
    end)
  end

  defp answered?(_origin, _targets), do: false

  defp later_sources(ctx, source) do
    (ctx[:source_message_ids] || [])
    |> Enum.drop_while(&(&1 != source))
    |> Enum.drop(1)
  end

  defp person_source?(source, ctx) do
    Enum.any?(
      ctx[:trusted_origins] || [],
      &(is_map(&1) and &1["source_message_id"] == source and not no_person?(&1))
    )
  end

  # Use the same authorization, archive, timeout and provider delivery path as
  # an explicit provider tool call. Only an admitted human source supplies
  # the destination. A worker result cannot publish a new Task surface.
  defp publish_card(result, ctx, %{"provider" => "telegram"} = origin) do
    target = origin["provider_context"] || %{}

    if result["created"] == true and origin["source_actor_type"] == "provider_user" and
         origin["agent_group_id"] == ctx[:group_id] and
         origin["source_message_id"] == SalixStore.ActingPerson.source_message_id(ctx) and
         target["chat_type"] == "private" and target["app_authored"] != true do
      call = %{
        id: to_string(ctx[:tool_call_id]) <> ":task-topic",
        name: "im_api.telegram.open_task_topic",
        args: %{
          "connect_id" => target["connect_id"],
          "conversation_id" => result["conversation_id"],
          "chat_id" => target["chat_id"]
        }
      }

      receipt = publish_with_budget(call, ctx)

      receipt =
        if receipt["status"] == "failed",
          do:
            Map.put(
              receipt,
              "next_action",
              "The Task exists. Check open_task_topic for this conversation_id only; never recreate the Task. An uncertain topic creation requires operator recovery."
            ),
          else: receipt

      result
      |> Map.put("task_topic", receipt)
      |> no_card("telegram_uses_task_topic")
    else
      not_auto_published(result, "telegram_topic_not_applicable")
    end
  end

  defp publish_card(result, ctx, %{"provider" => "qq"} = origin) do
    target = origin["provider_context"] || %{}

    if result["created"] == true and origin["source_actor_type"] == "provider_user" and
         is_nil(origin["triage_delegation"]) and origin["agent_group_id"] == ctx[:group_id] and
         present?(origin["source_message_id"]) and
         origin["source_message_id"] == SalixStore.ActingPerson.source_message_id(ctx) and
         target["app_authored"] != true and present?(target["connect_id"]) and
         present?(target["chat_id"]) do
      call = %{
        id: to_string(ctx[:tool_call_id]) <> ":task-card",
        name: "im_api.qq.post_task_card",
        args: %{
          "connect_id" => target["connect_id"],
          "conversation_id" => result["conversation_id"],
          "chat_id" => target["chat_id"]
        }
      }

      Map.put(result, "task_card", publish_with_budget(call, ctx))
    else
      skipped_provider_card(result, origin, target, ctx, [target["chat_id"]])
    end
  end

  defp publish_card(result, ctx, %{"provider" => "feishu"} = origin) do
    target = origin["provider_context"] || %{}
    chat_type = if target["chat_type"] == "p2p", do: "p2p", else: "group"

    reply_to =
      Enum.find([target["root_message_id"], target["message_id"]], &(is_binary(&1) and &1 != ""))

    if result["created"] == true and origin["source_actor_type"] == "provider_user" and
         is_nil(origin["triage_delegation"]) and origin["agent_group_id"] == ctx[:group_id] and
         is_binary(origin["source_message_id"]) and
         origin["source_message_id"] == SalixStore.ActingPerson.source_message_id(ctx) and
         target["app_authored"] != true and present?(target["connect_id"]) and
         present?(target["chat_id"]) and is_binary(reply_to) do
      call = %{
        id: to_string(ctx[:tool_call_id]) <> ":task-card",
        name: "im_api.feishu.post_task_card",
        args: %{
          "connect_id" => target["connect_id"],
          "conversation_id" => result["conversation_id"],
          "chat_id" => target["chat_id"],
          "message_id" => reply_to,
          "chat_type" => chat_type
        }
      }

      Map.put(result, "task_card", publish_with_budget(call, ctx))
    else
      skipped_provider_card(result, origin, target, ctx, [target["chat_id"], reply_to])
    end
  end

  # A Task a person asked for in Lark gets its card under that message, or
  # under the root message of its thread.
  defp publish_card(result, ctx, %{"provider" => "lark"} = origin) do
    target = origin["provider_context"] || %{}
    chat_type = if target["chat_type"] == "p2p", do: "p2p", else: "group"

    reply_to =
      Enum.find([target["root_message_id"], target["message_id"]], &(is_binary(&1) and &1 != ""))

    if result["created"] == true and origin["source_actor_type"] == "provider_user" and
         is_nil(origin["triage_delegation"]) and origin["agent_group_id"] == ctx[:group_id] and
         is_binary(origin["source_message_id"]) and
         origin["source_message_id"] == SalixStore.ActingPerson.source_message_id(ctx) and
         target["app_authored"] != true and present?(target["connect_id"]) and
         present?(target["chat_id"]) and is_binary(reply_to) do
      call = %{
        id: to_string(ctx[:tool_call_id]) <> ":task-card",
        name: "im_api.lark.post_task_card",
        args: %{
          "connect_id" => target["connect_id"],
          "conversation_id" => result["conversation_id"],
          "chat_id" => target["chat_id"],
          "message_id" => reply_to,
          "chat_type" => chat_type
        }
      }

      Map.put(result, "task_card", publish_with_budget(call, ctx))
    else
      skipped_provider_card(result, origin, target, ctx, [target["chat_id"], reply_to])
    end
  end

  defp publish_card(result, ctx, _origin) do
    case SalixStore.ActingPerson.origin(ctx) do
      %{"provider" => "slack"} = origin ->
        after_slack_create(result, origin, ctx)

      origin ->
        cond do
          not no_person?(origin) ->
            if origin["provider"] == "internal",
              do: not_auto_published(result, "internal_person_source"),
              else: not_auto_published(result, "unsupported_provider")

          card = reply_source_card(result, ctx) ->
            card

          true ->
            no_card(result, "no_person_source")
        end
    end
  end

  # The current turn source is the activation's last unanswered person when
  # one is present. A Worker report or a schedule means no person is present.
  # A person keeps the existing card rule.
  defp no_person?(nil), do: true

  defp no_person?(%{"source_actor_type" => type}) when type in ["user", "provider_user"],
    do: false

  defp no_person?(%{} = origin), do: Map.get(origin, "provider") in [nil, "internal"]

  defp after_slack_create(result, origin, ctx) do
    cond do
      result["created"] != true ->
        result

      not is_nil(origin["triage_delegation"]) ->
        no_card(result, "triage_delegation")

      origin["agent_group_id"] != ctx[:group_id] or not present?(origin["source_message_id"]) or
          origin["source_message_id"] != SalixStore.ActingPerson.source_message_id(ctx) ->
        manual_required(
          result,
          "unverified_source",
          "The Task exists, but automatic Slack card publication could not verify the source context. Only call im_api.slack.post_task_card with this conversation_id if this Task serves a pending Slack thread."
        )

      not is_map(origin["provider_context"]) ->
        manual_required(
          result,
          "missing_provider_context",
          "The Task exists, but automatic Slack card publication is missing source provider context. Only call im_api.slack.post_task_card with this conversation_id if this Task serves a pending Slack thread."
        )

      origin["source_actor_type"] != "provider_user" or
          origin["provider_context"]["app_authored"] == true ->
        no_card(result, "non_human_source")

      true ->
        publish_slack_card(result, origin["provider_context"], ctx)
    end
  end

  defp publish_slack_card(result, target, ctx) do
    connect = target["connect_id"]
    channel = target["channel_id"]
    thread = slack_thread_ts(target)

    cond do
      not present?(connect) ->
        manual_required(
          result,
          "missing_connect",
          "The Task exists, but automatic Slack card publication is missing a connect_id. Only call im_api.slack.post_task_card with this conversation_id if this Task serves a pending Slack thread."
        )

      not present?(channel) or not present?(thread) ->
        next_action =
          if target["event_type"] == "slash_command" and present?(channel) and
               not present?(thread) do
            "The Task exists, but this Slack source has no thread coordinates for automatic card publication. First post a channel message, then call im_api.slack.post_task_card with its returned ts as thread_ts and this conversation_id."
          else
            "The Task exists, but this Slack source is missing channel or thread coordinates for automatic card publication. Call im_api.slack.post_task_card with this conversation_id only if this Task serves a pending Slack thread with known coordinates."
          end

        manual_required(result, "missing_slack_thread_coordinates", next_action)

      true ->
        call = %{
          id: to_string(ctx[:tool_call_id]) <> ":task-card",
          name: "im_api.slack.post_task_card",
          # The card projects the created Task, not unrelated session history.
          # Keep the create call's dependencies, including private ones.
          args: %{
            "connect_id" => connect,
            "conversation_id" => result["conversation_id"],
            "channel" => channel,
            "thread_ts" => thread
          }
        }

        Map.put(result, "task_card", publish_with_budget(call, ctx))
    end
  end

  defp skipped_provider_card(result, origin, target, ctx, required_coords) do
    cond do
      not is_nil(origin["triage_delegation"]) ->
        no_card(result, "triage_delegation")

      origin["source_actor_type"] != "provider_user" or target["app_authored"] == true ->
        no_card(result, "non_human_source")

      origin["agent_group_id"] != ctx[:group_id] or not present?(origin["source_message_id"]) or
          origin["source_message_id"] != SalixStore.ActingPerson.source_message_id(ctx) ->
        not_auto_published(result, "unverified_source")

      not present?(target["connect_id"]) ->
        not_auto_published(result, "missing_connect")

      not Enum.all?(required_coords, &present?/1) ->
        not_auto_published(result, "missing_source_coordinates")

      true ->
        not_auto_published(result, "unsupported_provider")
    end
  end

  # Reserve time to return the committed Task receipt before the parent tool
  # deadline. Bound the whole child dispatch, including authorization.
  defp publish_with_budget(call, ctx) do
    remaining =
      (ctx[:tool_deadline_ms] || SystemsClock.monotonic_time(:millisecond)) -
        SystemsClock.monotonic_time(:millisecond) - 1_000

    if remaining > 0 do
      previous = SystemsRuntime.Proc.trap_exit(true)
      task = SystemsRuntime.Task.async(fn -> publish(call, ctx) end)

      try do
        case SystemsClock.yield(task, remaining) ||
               SystemsRuntime.Task.shutdown(task, :brutal_kill) do
          {:ok, receipt} -> receipt
          _ -> failed_delivery()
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
      failed_delivery()
    end
  end

  defp slack_thread_ts(target),
    do: nonblank(target["thread_ts"]) || nonblank(target["message_ts"])

  defp present?(value), do: nonblank(value) != nil

  defp nonblank(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      text -> text
    end
  end

  defp nonblank(_value), do: nil

  defp failed_delivery do
    %{
      "status" => "failed",
      "reason" => "delivery_budget_exhausted",
      "error" => "Task card delivery did not complete within the remaining create budget",
      "next_action" => "The Task exists. Retry only post_task_card with its conversation_id."
    }
  end

  defp publish(call, ctx) do
    case SalixAgent.SessionToolDispatch.execute(
           [call],
           ctx
           |> Map.delete(:calls_prepared)
           |> Map.delete(:defer_tool_observations)
           |> Map.put(:llm_tool_envelope, false)
         ) do
      [%{content: content} = receipt] ->
        case Jason.decode(content) do
          {:ok, %{"status" => "ready", "message_thread_id" => _} = details} ->
            details

          {:ok, %{"delivery_status" => status} = details}
          when status in ["queued", "delivered"] ->
            details
            |> Map.put("status", status)
            |> Map.put("target", call.args)

          _ ->
            %{
              "status" => "failed",
              "reason" => "provider_delivery_failed",
              "error" => receipt[:error_class] || content,
              "next_action" =>
                "The Task exists. Retry only post_task_card with its conversation_id."
            }
        end
    end
  rescue
    error ->
      %{
        "status" => "failed",
        "reason" => "delivery_exception",
        "error" => Exception.message(error),
        "next_action" => "The Task exists. Retry only post_task_card with its conversation_id."
      }
  catch
    :exit, _ ->
      %{
        "status" => "failed",
        "reason" => "delivery_interrupted",
        "error" => "Task card delivery interrupted",
        "next_action" => "The Task exists. Retry only post_task_card with its conversation_id."
      }
  end
end
