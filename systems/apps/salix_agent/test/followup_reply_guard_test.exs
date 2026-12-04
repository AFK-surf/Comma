defmodule SalixAgent.FollowupReplyGuardTest do
  use SystemsClock.Case, async: true

  alias SalixAgent.{FollowupReplyGuard, InternalSession}
  alias SalixAgent.InternalSession.State

  defp feishu(source, chat) do
    %{
      "provider" => "feishu",
      "source_actor_type" => "provider_user",
      "source_message_id" => source,
      "provider_context" => %{
        "connect_id" => "c",
        "chat_id" => chat,
        "chat_type" => "p2p",
        "message_id" => source
      }
    }
  end

  defp delivery(id, source, chat) do
    %{
      "type" => "delivery",
      "from_queue" => true,
      "message_id" => id,
      "role" => "user",
      "source_message_id" => source,
      "content" => source,
      "trusted_origin" => feishu(source, chat)
    }
  end

  defp queued(source, chat) do
    %{
      "type" => "queue_append",
      "kind" => "user_message",
      "dedupe_key" => source,
      "payload" => %{"content" => source, "trusted_origin" => feishu(source, chat)}
    }
  end

  defp reply(message_id) do
    {:assistant, "",
     [
       %{
         id: "reply",
         name: "call",
         args: %{
           "tool" => "im_api.feishu.reply_text",
           "params" => %{"connect_id" => "c", "message_id" => message_id, "text" => "answer"}
         }
       }
     ]}
  end

  defp held?(response, session) do
    {:assistant, _, [call]} = FollowupReplyGuard.guard(response, session, "router")
    call[:guidance_reason] == FollowupReplyGuard.reason()
  end

  test "a Feishu reply to a person whose follow-up is queued is held; another person's is not" do
    session =
      InternalSession.open(%State{agent_id: "agent", session_id: "session", next_message_id: 1})
      |> InternalSession.apply_events([
        delivery(1, "a1", "oc_a"),
        delivery(2, "b1", "oc_b"),
        queued("a2", "oc_a")
      ])

    # Feishu's reply names only the message it answers, never the chat.
    assert held?(reply("a1"), session)
    refute held?(reply("b1"), session)
  end
end
