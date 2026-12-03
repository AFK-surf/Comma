defmodule SalixIM.TaskParentReplyTarget do
  @moduledoc """
  Resolves which parent-conversation Message a Task's update or answer replies to.

  Resolution order for a waking Task Message delivering to `target_conversation_id`:

  1. Explicit Task reply thread (`reply_to_message_id`, then `thread_root_message_id`
     when it differs from the waking Message): if the prompt carries
     `metadata.task_request_origin`, use it only when its `conversation_id` matches
     `target_conversation_id`. A Loop/Schedule wake suppresses fallback (`nil`), and
     any other direct in-Task prompt stops climbing.
  2. Standalone Worker reply without `reply_to_message_id` (such as a Coding Sandbox
     or station Worker post): walk bounded history backwards from
     `metadata.answered_through_seq` (skipping when `0`) or from `seq - 1` to the
     most recent prompt boundary (`user`/`provider_user`, `task_request`,
     `task_request_origin`, `seq == 1`, or a Loop/Schedule wake) and apply the same
     origin and Loop/Schedule suppression rules.
  3. Fallback to the Task's creation origin `source_refs.parent_message_id` when
     `source_refs.parent_conversation_id == target_conversation_id`.

  Every resolved candidate is verified against `target_conversation_id` so missing,
  unbackfilled, or `station_task_question` targets fail open to `nil` for both
  Router sends and delivery context hints.

  Reads use `SalixIM.Conversations` directly and never call back into
  `ConversationActor`.
  """

  alias SalixIM.Conversations
  alias SalixStore.Ids

  @history_scan_limit 50

  @spec resolve_for_message(String.t(), map(), String.t(), String.t() | nil) :: String.t() | nil
  def resolve_for_message(
        group_id,
        %{"kind" => "agent_task", "conversation_id" => task_id} = task_conversation,
        target_conversation_id,
        waking_message_id
      )
      when is_binary(group_id) and is_binary(task_id) and is_binary(target_conversation_id) do
    source_refs = task_conversation["source_refs"]

    waking =
      if is_binary(waking_message_id) and waking_message_id != "" do
        case Conversations.get_group_conversation_message(group_id, task_id, waking_message_id) do
          {:ok, %{} = message} ->
            %{
              message_id: message["message_id"],
              reply_to_message_id: message["reply_to_message_id"],
              thread_root_message_id: message["thread_root_message_id"],
              seq: message["seq"],
              metadata: message["metadata"],
              agent_input: message["agent_input"]
            }

          _other ->
            nil
        end
      end

    resolve_with_waking(group_id, task_id, target_conversation_id, waking, source_refs)
  end

  def resolve_for_message(_group_id, _task_conversation, _target_conversation_id, _waking_id),
    do: nil

  @spec resolve_for_delivery(map()) :: String.t() | nil
  def resolve_for_delivery(
        %{
          "conversation_kind" => "agent_task",
          "conversation_id" => task_id,
          "agent_group_id" => group_id,
          "conversation_source_refs" => %{} = source_refs
        } = rec
      )
      when is_binary(group_id) and is_binary(task_id) do
    case non_empty(source_refs["parent_conversation_id"]) do
      nil ->
        nil

      parent_conversation_id ->
        waking = %{
          message_id: rec["message_id"],
          reply_to_message_id: rec["reply_to_message_id"],
          thread_root_message_id: rec["thread_root_message_id"],
          seq: rec["message_seq"],
          metadata: rec["message_metadata"],
          agent_input: nil
        }

        resolve_with_waking(group_id, task_id, parent_conversation_id, waking, source_refs)
    end
  end

  def resolve_for_delivery(_rec), do: nil

  defp resolve_with_waking(group_id, task_id, target_conversation_id, waking, source_refs) do
    candidate =
      case resolve_waking_origin(group_id, task_id, waking) do
        {:origin, ^target_conversation_id, message_id} ->
          message_id

        {:origin, _other_conversation_id, _message_id} ->
          nil

        :suppress ->
          nil

        :no_origin ->
          parent_message_fallback(source_refs, target_conversation_id)
      end

    validate_safe_parent_target(group_id, target_conversation_id, candidate)
  end

  defp resolve_waking_origin(_group_id, _task_id, nil), do: :no_origin

  defp resolve_waking_origin(group_id, task_id, waking) do
    if waking_is_loop_or_schedule?(waking) do
      :suppress
    else
      message_id = non_empty(waking.message_id)
      reply_to_id = non_empty(waking.reply_to_message_id)

      thread_root_id =
        case non_empty(waking.thread_root_message_id) do
          ^message_id -> nil
          ^reply_to_id -> nil
          other -> other
        end

      if reply_to_id != nil or thread_root_id != nil do
        resolve_from_reply_chain(group_id, task_id, reply_to_id, thread_root_id)
      else
        resolve_from_history(group_id, task_id, waking)
      end
    end
  end

  defp resolve_from_reply_chain(group_id, task_id, reply_to_id, thread_root_id) do
    case inspect_target_message(group_id, task_id, reply_to_id) do
      {:origin, _, _} = origin ->
        origin

      :suppress ->
        :suppress

      :stop ->
        :no_origin

      :continue ->
        case inspect_target_message(group_id, task_id, thread_root_id) do
          {:origin, _, _} = origin -> origin
          :suppress -> :suppress
          _other -> :no_origin
        end
    end
  end

  defp inspect_target_message(_group_id, _task_id, nil), do: :continue

  defp inspect_target_message(group_id, task_id, target_id) do
    case Conversations.get_group_conversation_message(group_id, task_id, target_id) do
      {:ok, %{} = message} ->
        metadata = message["metadata"] || %{}

        case extract_origin(metadata) do
          {:origin, _, _} = origin ->
            origin

          :none ->
            cond do
              loop_or_schedule_wake?(message, metadata) -> :suppress
              prompt_message?(message) -> :stop
              true -> :continue
            end
        end

      _other ->
        :continue
    end
  end

  defp resolve_from_history(group_id, task_id, waking) do
    answered_through_seq = get_in(waking.metadata || %{}, ["answered_through_seq"])

    cond do
      answered_through_seq == 0 ->
        :no_origin

      is_integer(answered_through_seq) and answered_through_seq > 0 ->
        case list_messages_up_to(group_id, task_id, answered_through_seq) do
          {:ok, %{"messages" => messages}} when is_list(messages) ->
            messages
            |> Enum.filter(&(is_integer(&1["seq"]) and &1["seq"] <= answered_through_seq))
            |> latest_prompt_origin()

          _other ->
            :no_origin
        end

      is_integer(waking.seq) and waking.seq > 1 ->
        case Conversations.list_group_conversation_message_page(
               group_id,
               task_id,
               before: waking.seq,
               limit: @history_scan_limit
             ) do
          {:ok, %{"messages" => messages}} when is_list(messages) ->
            messages
            |> Enum.filter(&(is_integer(&1["seq"]) and &1["seq"] < waking.seq))
            |> latest_prompt_origin()

          _other ->
            :no_origin
        end

      true ->
        :no_origin
    end
  end

  defp latest_prompt_origin(messages) do
    messages
    |> Enum.sort_by(& &1["seq"], :desc)
    |> Enum.find(&prompt_message?/1)
    |> case do
      %{} = prompt ->
        metadata = prompt["metadata"] || %{}

        case extract_origin(metadata) do
          {:origin, _, _} = origin ->
            origin

          :none ->
            if loop_or_schedule_wake?(prompt, metadata), do: :suppress, else: :no_origin
        end

      nil ->
        :no_origin
    end
  end

  defp prompt_message?(%{} = message) do
    metadata = message["metadata"] || %{}

    message["actor_type"] in ["user", "provider_user"] or
      metadata["task_request"] == true or
      match?({:origin, _, _}, extract_origin(metadata)) or
      message["seq"] == 1 or
      loop_or_schedule_wake?(message, metadata)
  end

  defp list_messages_up_to(group_id, task_id, max_seq) do
    case Conversations.list_group_conversation_message_page(
           group_id,
           task_id,
           before: max_seq + 1,
           limit: @history_scan_limit
         ) do
      {:error, :not_found} ->
        Conversations.list_group_conversation_message_page(
          group_id,
          task_id,
          limit: @history_scan_limit
        )

      other ->
        other
    end
  end

  defp waking_is_loop_or_schedule?(waking) do
    metadata = waking.metadata || %{}

    loop_or_schedule_metadata?(metadata) or
      get_in(waking.agent_input || %{}, ["trusted_origin", "provider"]) == "loop"
  end

  defp loop_or_schedule_wake?(message, metadata) do
    loop_or_schedule_metadata?(metadata) or
      get_in(message, ["agent_input", "trusted_origin", "provider"]) == "loop"
  end

  defp loop_or_schedule_metadata?(%{} = metadata) do
    metadata["message_type"] == "task_loop_wake" or is_map(metadata["task_schedule"])
  end

  defp loop_or_schedule_metadata?(_metadata), do: false

  defp extract_origin(%{"task_request_origin" => %{} = origin}) do
    case {non_empty(origin["conversation_id"]), non_empty(origin["message_id"])} do
      {conversation_id, message_id}
      when is_binary(conversation_id) and is_binary(message_id) ->
        {:origin, conversation_id, message_id}

      _other ->
        :none
    end
  end

  defp extract_origin(_metadata), do: :none

  defp parent_message_fallback(%{} = source_refs, target_conversation_id) do
    if non_empty(source_refs["parent_conversation_id"]) == target_conversation_id do
      non_empty(source_refs["parent_message_id"])
    else
      nil
    end
  end

  defp parent_message_fallback(_source_refs, _target_conversation_id), do: nil

  defp validate_safe_parent_target(_group_id, _target_conversation_id, nil), do: nil

  defp validate_safe_parent_target(group_id, target_conversation_id, target_id) do
    with true <- Ids.valid_message_id?(target_id),
         {:ok, %{} = target_message} <-
           Conversations.get_group_conversation_message(
             group_id,
             target_conversation_id,
             target_id
           ),
         true <- safe_parent_target?(target_message) do
      target_id
    else
      _other -> nil
    end
  end

  defp safe_parent_target?(%{} = message) do
    (is_binary(message["thread_root_message_id"]) or is_nil(message["reply_to_message_id"])) and
      is_nil(get_in(message, ["metadata", "station_task_question"]))
  end

  defp non_empty(value) when is_binary(value) do
    trimmed = String.trim(value)
    if trimmed == "", do: nil, else: trimmed
  end

  defp non_empty(_value), do: nil
end
