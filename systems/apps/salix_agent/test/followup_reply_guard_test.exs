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

  defp user_chat_origin(source, conversation_id, sender_id, thread_root_id) do
    %{
      "provider" => "internal",
      "conversation_kind" => "user_chat",
      "conversation_id" => conversation_id,
      "source_actor_type" => "user",
      "source_participant_id" => sender_id,
      "source_message_id" => source,
      "message_id" => source,
      "thread_root_message_id" => thread_root_id
    }
  end

  defp internal_reply(conversation_id, reply_to_message_id) do
    {:assistant, "",
     [
       %{
         id: "internal_reply",
         name: "call",
         args: %{
           "tool" => "im_api.internal.send_message",
           "params" => %{
             "connect_id" => "internal",
             "conversation_id" => conversation_id,
             "reply_to_message_id" => reply_to_message_id,
             "content" => [%{"type" => "text", "text" => "answer"}]
           }
         }
       }
     ]}
  end

  test "rapid consecutive standalone user_chat messages from the same sender hold the first reply" do
    session =
      InternalSession.open(%State{agent_id: "agent", session_id: "session", next_message_id: 1})
      |> InternalSession.apply_events([
        %{
          "type" => "delivery",
          "from_queue" => true,
          "message_id" => 1,
          "role" => "user",
          "source_message_id" => "msg_1",
          "content" => "为什么一开始你说暂时不想",
          "trusted_origin" => user_chat_origin("msg_1", "cnv_home", "prt_alice", "msg_1")
        },
        %{
          "type" => "queue_append",
          "kind" => "user_message",
          "dedupe_key" => "msg_2",
          "payload" => %{
            "content" => "不行",
            "trusted_origin" => user_chat_origin("msg_2", "cnv_home", "prt_alice", "msg_2")
          }
        }
      ])

    assert held?(internal_reply("cnv_home", "msg_1"), session)
  end

  test "standalone user_chat message from another sender does not hold the first sender's reply, while same-thread reply does" do
    different_sender_session =
      InternalSession.open(%State{agent_id: "agent", session_id: "session", next_message_id: 1})
      |> InternalSession.apply_events([
        %{
          "type" => "delivery",
          "from_queue" => true,
          "message_id" => 1,
          "role" => "user",
          "source_message_id" => "msg_1",
          "content" => "first",
          "trusted_origin" => user_chat_origin("msg_1", "cnv_group", "prt_alice", "msg_1")
        },
        %{
          "type" => "queue_append",
          "kind" => "user_message",
          "dedupe_key" => "msg_2",
          "payload" => %{
            "content" => "unrelated",
            "trusted_origin" => user_chat_origin("msg_2", "cnv_group", "prt_bob", "msg_2")
          }
        }
      ])

    refute held?(internal_reply("cnv_group", "msg_1"), different_sender_session)

    same_thread_session =
      InternalSession.open(%State{agent_id: "agent", session_id: "session", next_message_id: 1})
      |> InternalSession.apply_events([
        %{
          "type" => "delivery",
          "from_queue" => true,
          "message_id" => 1,
          "role" => "user",
          "source_message_id" => "msg_1",
          "content" => "first",
          "trusted_origin" => user_chat_origin("msg_1", "cnv_group", "prt_alice", "msg_1")
        },
        %{
          "type" => "queue_append",
          "kind" => "user_message",
          "dedupe_key" => "msg_2",
          "payload" => %{
            "content" => "same thread",
            "trusted_origin" => user_chat_origin("msg_2", "cnv_group", "prt_bob", "msg_1")
          }
        }
      ])

    assert held?(internal_reply("cnv_group", "msg_1"), same_thread_session)
  end

  test "user_chat message from the same sender in another conversation does not hold the first conversation's reply" do
    session =
      InternalSession.open(%State{agent_id: "agent", session_id: "session", next_message_id: 1})
      |> InternalSession.apply_events([
        %{
          "type" => "delivery",
          "from_queue" => true,
          "message_id" => 1,
          "role" => "user",
          "source_message_id" => "msg_1",
          "content" => "first",
          "trusted_origin" => user_chat_origin("msg_1", "cnv_one", "prt_alice", "msg_1")
        },
        %{
          "type" => "queue_append",
          "kind" => "user_message",
          "dedupe_key" => "msg_2",
          "payload" => %{
            "content" => "other chat",
            "trusted_origin" => user_chat_origin("msg_2", "cnv_two", "prt_alice", "msg_2")
          }
        }
      ])

    refute held?(internal_reply("cnv_one", "msg_1"), session)
  end

  defp task_create(source_message_id) do
    params =
      if is_binary(source_message_id),
        do: %{"title" => "Follow up", "source_message_id" => source_message_id},
        else: %{"title" => "Follow up"}

    {:assistant, "",
     [
       %{
         id: "task_create",
         name: "call",
         args: %{"tool" => "im_api.internal.task.create", "params" => params}
       }
     ]}
  end

  defp end_turn_done do
    {:assistant, "", [%{id: "done", name: "end_turn", args: %{"outcome" => "done"}}]}
  end

  test "multi-user user_chat holds only the sender with a queued follow-up and allows the other sender's reply and task" do
    session =
      InternalSession.open(%State{agent_id: "agent", session_id: "session", next_message_id: 1})
      |> InternalSession.apply_events([
        %{
          "type" => "delivery",
          "from_queue" => true,
          "message_id" => 1,
          "role" => "user",
          "source_message_id" => "msg_1",
          "content" => "为什么一开始你说暂时不想",
          "trusted_origin" => user_chat_origin("msg_1", "cnv_group", "prt_alice", "msg_1")
        },
        %{
          "type" => "delivery",
          "from_queue" => true,
          "message_id" => 2,
          "role" => "user",
          "source_message_id" => "msg_2",
          "content" => "bob question",
          "trusted_origin" => user_chat_origin("msg_2", "cnv_group", "prt_bob", "msg_2")
        },
        %{
          "type" => "queue_append",
          "kind" => "user_message",
          "dedupe_key" => "msg_3",
          "payload" => %{
            "content" => "不行",
            "trusted_origin" => user_chat_origin("msg_3", "cnv_group", "prt_alice", "msg_3")
          }
        }
      ])

    # Alice's reply and Task are held even though Bob's message arrived after Alice's.
    assert held?(internal_reply("cnv_group", "msg_1"), session)
    assert held?(task_create("msg_1"), session)
    assert held?(end_turn_done(), session)

    # Bob's reply and Task are NOT blocked by Alice's queued follow-up.
    refute held?(internal_reply("cnv_group", "msg_2"), session)
    refute held?(task_create("msg_2"), session)
  end

  test "same sender replying in two different existing sub-threads is not held across threads" do
    session =
      InternalSession.open(%State{agent_id: "agent", session_id: "session", next_message_id: 1})
      |> InternalSession.apply_events([
        %{
          "type" => "delivery",
          "from_queue" => true,
          "message_id" => 1,
          "role" => "user",
          "source_message_id" => "msg_a2",
          "content" => "update in thread A",
          "trusted_origin" => user_chat_origin("msg_a2", "cnv_home", "prt_alice", "root_a")
        },
        %{
          "type" => "queue_append",
          "kind" => "user_message",
          "dedupe_key" => "msg_b2",
          "payload" => %{
            "content" => "update in thread B",
            "trusted_origin" => user_chat_origin("msg_b2", "cnv_home", "prt_alice", "root_b")
          }
        }
      ])

    refute held?(internal_reply("cnv_home", "msg_a2"), session)
    refute held?(end_turn_done(), session)
  end
end
