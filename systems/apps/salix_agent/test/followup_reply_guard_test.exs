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

  test "Slack upload_file is held when a same-thread follow-up is queued, while read-only get_channel_history is not" do
    slack_origin = fn source ->
      %{
        "provider" => "slack",
        "source_actor_type" => "provider_user",
        "source_message_id" => source,
        "provider_context" => %{
          "connect_id" => "sl-1",
          "channel_id" => "C1",
          "thread_ts" => "10.000",
          "message_ts" => "10.000"
        }
      }
    end

    session =
      InternalSession.open(%State{agent_id: "agent", session_id: "session", next_message_id: 1})
      |> InternalSession.apply_events([
        %{
          "type" => "delivery",
          "from_queue" => true,
          "message_id" => 1,
          "role" => "user",
          "source_message_id" => "s1",
          "content" => "first",
          "trusted_origin" => slack_origin.("s1")
        },
        %{
          "type" => "queue_append",
          "kind" => "user_message",
          "dedupe_key" => "s2",
          "payload" => %{"content" => "second", "trusted_origin" => slack_origin.("s2")}
        }
      ])

    upload =
      {:assistant, "",
       [
         %{
           id: "u1",
           name: "call",
           args: %{
             "tool" => "im_api.slack.upload_file",
             "params" => %{
               "connect_id" => "sl-1",
               "channel" => "C1",
               "thread_ts" => "10.000",
               "path" => "/report.pdf"
             }
           }
         }
       ]}

    read_history =
      {:assistant, "",
       [
         %{
           id: "r1",
           name: "call",
           args: %{
             "tool" => "im_api.slack.get_channel_history",
             "params" => %{"connect_id" => "sl-1", "channel" => "C1", "limit" => 10}
           }
         }
       ]}

    assert held?(upload, session)
    refute held?(read_history, session)
  end
end
