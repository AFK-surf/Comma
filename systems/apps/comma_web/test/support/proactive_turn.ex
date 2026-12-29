defmodule CommaWeb.ProactiveTurn do
  @moduledoc false
  alias SalixIM.RouterConversationInput

  def owner(ctx, owner, text, reply \\ nil) do
    {:ok, conv} = RouterConversationInput.ensure(ctx.group_id)
    content = if is_list(text), do: text, else: [%{"type" => "text", "text" => text}]
    attrs = %{"user_id" => owner, "content" => content}
    attrs = if reply, do: Map.put(attrs, "reply_to_message_id", reply), else: attrs

    {:ok, %{"message_id" => id}} =
      RouterConversationInput.append_user_message(ctx.group_id, attrs,
        comma_owner_interaction: true
      )

    {:ok, source} =
      SalixIM.ConversationSourceIdentity.encode(
        conv["conversation_id"],
        id,
        conv["router_participant_id"]
      )

    origin = %{
      "provider" => "internal",
      "source_actor_type" => "user",
      "agent_group_id" => ctx.group_id,
      "conversation_id" => conv["conversation_id"],
      "message_id" => id,
      "source_message_id" => source,
      "principal_ref" => %{"subject_id" => owner}
    }

    Map.merge(ctx, %{
      acting: {:person, origin, source},
      trusted_origins: [origin],
      source_message_ids: [source]
    })
  end

  def handoff(ctx, key) do
    {:ok, home} = RouterConversationInput.ensure(ctx.group_id)

    {:ok, messages} =
      SalixIM.Conversations.list_group_conversation_messages(
        ctx.group_id,
        home["conversation_id"]
      )

    message =
      Enum.find(
        Enum.reverse(messages),
        &(get_in(&1, ["metadata", "mail_source"]) == key and
            get_in(&1, ["metadata", "event_type"]) == "mail.present")
      )

    Map.put(ctx, :trusted_origins, [message["agent_input"][:trusted_origin]])
  end
end
