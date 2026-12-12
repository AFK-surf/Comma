defmodule SalixIM.TaskMessageText do
  @moduledoc false

  alias SalixIM.{Conversations, ConversationSourceIdentity, Provider, TaskParentReplyTarget}
  alias SalixIM.Provider.Feishu.MeetingActivationAuthorization
  alias SalixStore.Ids

  @refusal "Use task_message_text only for a complete Worker message in this Task's current delivery to its original Comma chat."

  def expand(_scope, _destination, params) when not is_map_key(params, "task_message_text"),
    do: {:ok, params["content"], nil, %{}}

  def expand(
        %{group_id: group_id, agent_id: router_id, agent: %{"role" => "router"}},
        %{"kind" => "user_chat", "conversation_id" => home_id},
        %{"task_message_text" => %{"message_id" => message_id, "insert_at" => position} = ref} =
          params
      )
      when map_size(ref) == 2 and is_integer(position) do
    context = Provider.current_tool_context()
    blocks = Map.get(params, "content", [])

    with true <- Ids.valid_message_id?(message_id),
         true <- is_list(blocks) and position in 0..length(blocks),
         true <- Enum.all?(blocks, &reply_block?/1),
         %{
           "origin" =>
             %{
               "provider" => "internal",
               "agent_group_id" => ^group_id,
               "conversation_kind" => "agent_task",
               "source_actor_type" => "agent",
               "message_id" => ^message_id,
               "source_message_id" => source_id,
               "conversation_id" => task_id,
               "participant_id" => delegator_id,
               "source_participant_id" => worker_id
             } = origin,
           "text" => text
         } <- context["task_text_input"],
         {:ok, %{participant_id: ^delegator_id, message_id: ^message_id}} <-
           ConversationSourceIdentity.decode(source_id, task_id),
         {:ok,
          %{"kind" => "agent_task", "source_refs" => %{"parent_conversation_id" => ^home_id}} =
            task} <- Conversations.get_group_conversation(group_id, task_id),
         {:ok, %{"state" => "active", "role_label" => "delegator", "agent_id" => ^router_id}} <-
           Conversations.get_group_conversation_participant(group_id, task_id, delegator_id),
         {:ok, %{"state" => "active", "role_label" => "worker", "agent_id" => worker_agent_id}} <-
           Conversations.get_group_conversation_participant(group_id, task_id, worker_id),
         {:ok,
          %{
            "kind" => "message",
            "actor_type" => "agent",
            "agent_id" => ^worker_agent_id,
            "participant_id" => ^worker_id,
            "content" => content
          }} <-
           Conversations.get_group_conversation_message(group_id, task_id, message_id),
         {:ok, ^text} <- plain_text(content),
         parent_message_id when is_binary(parent_message_id) <-
           TaskParentReplyTarget.resolve_for_message(group_id, task, home_id, message_id),
         true <- Map.get(params, "reply_to_message_id", parent_message_id) == parent_message_id,
         {:ok, provenance} <-
           MeetingActivationAuthorization.provenance_for_tool_context(group_id, %{
             "source_message_ids" => [source_id],
             "trusted_origins" => [origin]
           }) do
      content = List.insert_at(blocks, position, %{"type" => "text", "text" => text})
      {:ok, content, {"reply_to_message_id", parent_message_id}, provenance}
    else
      _ -> {:error, @refusal}
    end
  end

  def expand(_scope, _destination, _params), do: {:error, @refusal}

  defp reply_block?(%{"type" => "text", "text" => text}), do: is_binary(text)

  defp reply_block?(%{
         "type" => "conversation_ref",
         "kind" => "agent_task",
         "presentation" => "inline"
       }),
       do: true

  defp reply_block?(_block), do: false

  def plain_text(blocks) when is_list(blocks) do
    if Enum.all?(blocks, &text_block?/1) do
      case Enum.map_join(blocks, "\n", & &1["text"]) |> String.trim() do
        "" -> :error
        text -> {:ok, text}
      end
    else
      :error
    end
  end

  def plain_text(_content), do: :error

  defp text_block?(%{"type" => "text", "text" => text} = block),
    do: is_binary(text) and map_size(block) == 2

  defp text_block?(_block), do: false
end
