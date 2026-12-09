defmodule SalixIM.ReplyPreviewTest do
  use SystemsClock.Case, async: false

  alias SalixIM.{ConversationInput, ConversationServer, Conversations, ReplyPreview}
  alias SalixStore.Ids

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    SalixIM.TestSupport.Fleet.stop_all!()

    previous_s3 = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    start_supervised!(SalixStore.S3.Fake)

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      SalixIM.TestSupport.Fleet.stop_all!()

      if is_nil(previous_s3) do
        SystemsRuntime.delete_env(:salix_store, :s3_backend)
      else
        SystemsRuntime.put_env(:salix_store, :s3_backend, previous_s3)
      end
    end)

    :ok
  end

  test "build_preview/2 strips protocol markers, markdown framing, and formats commands and attachments" do
    user_msg = %{
      "message_id" => Ids.new_message_id(),
      "actor_type" => "user",
      "user_id" => "usr1_demo",
      "content" => [
        %{
          "type" => "text",
          "text" =>
            "## **帮我查一下** [GPT-5](comma:model/gpt-5) 的 [文档](https://example.com) " <>
              "```comma:internal\nsecret\n``` <user-reminder>hidden</user-reminder> " <>
              "[Screen](comma:screen/dev_1)\n[[comma-protocol]]\nprivate tail"
        }
      ]
    }

    assert %{
             "role" => "user",
             "actor_type" => "user",
             "user_id" => "usr1_demo",
             "text" => "帮我查一下 @GPT-5 的 文档"
           } = ReplyPreview.build_preview(user_msg, "user_chat")

    open_fence_msg = %{
      "message_id" => Ids.new_message_id(),
      "actor_type" => "agent",
      "content" => [
        %{"type" => "text", "text" => "Done.\n```comma:state\n{\"hidden\": true}"}
      ]
    }

    assert %{"text" => "Done."} = ReplyPreview.build_preview(open_fence_msg, "agent_task")

    command_msg = %{
      "message_id" => Ids.new_message_id(),
      "actor_type" => "user",
      "content" => [%{"type" => "text", "text" => "<salix-command>status</salix-command>"}]
    }

    assert %{"text" => "/status"} = ReplyPreview.build_preview(command_msg, "user_chat")

    manifest_only = %{
      "message_id" => Ids.new_message_id(),
      "actor_type" => "user",
      "content" => [
        %{
          "type" => "text",
          "text" =>
            "I've attached some files:\n\nAttached files in your workspace:\n- design.png (workspace file: /uploads/1-design.png)"
        }
      ]
    }

    assert %{"text" => "", "attachment_name" => "design.png"} =
             ReplyPreview.build_preview(manifest_only, "user_chat")

    file_block_only = %{
      "message_id" => Ids.new_message_id(),
      "actor_type" => "user",
      "content" => [%{"type" => "file", "file_name" => "spec.pdf"}]
    }

    assert %{"text" => "", "attachment_name" => "spec.pdf"} =
             ReplyPreview.build_preview(file_block_only, "user_chat")

    question_msg = %{
      "message_id" => Ids.new_message_id(),
      "actor_type" => "agent",
      "role_label" => "worker",
      "content" => [
        %{"type" => "question", "prompt" => "选择方案 A 还是 B？"},
        %{"type" => "text", "fallback_for" => "question", "text" => "1. A\n2. B"}
      ]
    }

    assert %{"role" => "assistant", "actor_role" => "worker", "text" => "选择方案 A 还是 B？"} =
             ReplyPreview.build_preview(question_msg, "agent_task")

    long_msg = %{
      "message_id" => Ids.new_message_id(),
      "actor_type" => "user",
      "content" => [%{"type" => "text", "text" => String.duplicate("中", 240)}]
    }

    assert %{"text" => truncated} = ReplyPreview.build_preview(long_msg, "user_chat")
    assert String.length(truncated) == 180

    named_user_msg = %{
      "message_id" => Ids.new_message_id(),
      "actor_type" => "user",
      "user_id" => "usr1_alice",
      "user_name" => "Alice",
      "content" => [%{"type" => "text", "text" => "Please compare the two budgets."}]
    }

    assert %{"author_name" => "Alice", "user_id" => "usr1_alice"} =
             ReplyPreview.build_preview(named_user_msg, "agent_task")
  end

  test "build_preview/2 skips hidden system, context, milestone, and station question messages" do
    hidden_cases = [
      %{
        "message_id" => Ids.new_message_id(),
        "actor_type" => "user",
        "content" => [%{"type" => "text", "text" => "[[comma-context]]\nprivate context"}]
      },
      %{
        "message_id" => Ids.new_message_id(),
        "actor_type" => "system",
        "agent_input" => %{"content" => "internal prompt"},
        "content" => [%{"type" => "text", "text" => "internal"}]
      },
      %{
        "message_id" => Ids.new_message_id(),
        "actor_type" => "system",
        "metadata" => %{"message_type" => "station_task_watch"},
        "content" => [%{"type" => "text", "text" => "watch"}]
      },
      %{
        "message_id" => Ids.new_message_id(),
        "actor_type" => "system",
        "role_label" => "runtime",
        "metadata" => %{"message_type" => "task_cancelled"},
        "content" => [
          %{
            "type" => "text",
            "text" => "The Router cancelled this Task. Stop work now."
          }
        ]
      },
      %{
        "message_id" => Ids.new_message_id(),
        "actor_type" => "system",
        "role_label" => "runtime",
        "metadata" => %{"message_type" => "task_manual_status"},
        "content" => [
          %{
            "type" => "text",
            "text" => "A user accepted this Task from review and marked it Done."
          }
        ]
      },
      %{
        "message_id" => Ids.new_message_id(),
        "actor_type" => "system",
        "role_label" => "runtime",
        "metadata" => %{
          "message_type" => "child_task_report",
          "child_task_conversation_id" => "cnv1_demo_child",
          "child_task_status" => "ready_for_review"
        },
        "content" => [
          %{
            "type" => "text",
            "text" =>
              "The child Task you created (\"Render chart\", conversation_id cnv1_demo_child) is now ready_for_review."
          }
        ]
      },
      %{
        "message_id" => Ids.new_message_id(),
        "actor_type" => "agent",
        "metadata" => %{"station_task_question" => %{"id" => "q1"}},
        "content" => [%{"type" => "text", "text" => "internal question"}]
      },
      %{
        "message_id" => Ids.new_message_id(),
        "actor_type" => "agent",
        "content" => [%{"type" => "milestone", "title" => "Step done"}]
      }
    ]

    for hidden <- hidden_cases do
      assert is_nil(ReplyPreview.build_preview(hidden, "user_chat"))
    end

    platform_projected = %{
      "message_id" => Ids.new_message_id(),
      "actor_type" => "system",
      "agent_input" => %{"content" => "secret ingress envelope"},
      "platform_message" => %{
        "provider" => "telegram",
        "role" => "user",
        "content" => [%{"type" => "text", "text" => "Check flight status"}]
      },
      "content" => [%{"type" => "text", "text" => "secret ingress envelope"}]
    }

    assert %{"role" => "user", "text" => "Check flight status"} =
             ReplyPreview.build_preview(platform_projected, "user_chat")
  end

  test "transcript reads attach reply_preview only for off-window targets and respect reply_previews: false" do
    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    SalixAgent.TestSupport.create_control_group!(group_id, %{"name" => "Reply Preview Home"})

    router =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        "name" => "Router",
        "role" => "router"
      })

    {:ok, _group} =
      SalixStore.CasRecord.update(SalixStore.Keys.ctl_group(group_id), fn group ->
        Map.put(group, "router_agent_id", router["agent_id"])
      end)

    {:ok, conversation} =
      ConversationInput.create_group_conversation(group_id, %{
        "kind" => "user_chat",
        "title" => "Home",
        "participants" => [
          %{
            "actor_type" => "user",
            "user_id" => "usr1_owner",
            "state" => "active",
            "notification_filter" => %{"messages" => "all", "statuses" => "none"}
          },
          %{
            "actor_type" => "agent",
            "agent_id" => router["agent_id"],
            "state" => "active",
            "notification_filter" => %{"messages" => "all", "statuses" => "none"}
          }
        ]
      })

    cid = conversation["conversation_id"]

    {:ok, origin} =
      ConversationServer.append_group_conversation_message(group_id, cid, %{
        "actor_type" => "user",
        "user_id" => "usr1_owner",
        "client_request_id" => "req-origin",
        "content" => "帮我生成两张 App 浅色模式对比截图",
        "delivery_filter" => %{"participant_ids" => []}
      })

    for idx <- 1..25 do
      {:ok, _} =
        ConversationServer.append_group_conversation_message(group_id, cid, %{
          "actor_type" => "user",
          "user_id" => "usr1_owner",
          "client_request_id" => "req-filler-#{idx}",
          "content" => "Unrelated message #{idx}",
          "delivery_filter" => %{"participant_ids" => []}
        })
    end

    {:ok, reply} =
      ConversationServer.append_group_conversation_agent_message(
        group_id,
        cid,
        router["agent_id"],
        %{
          "content" => "两张截图已经准备好了。",
          "reply_to_message_id" => origin["message_id"],
          "delivery_filter" => %{"participant_ids" => []}
        }
      )

    # Cold-start tail: 24 excludes seq 1 -> reply carries reply_preview for origin.
    # Internal reads omit reply_preview unless explicitly opted in.
    assert {:ok, %{"messages" => default_tail}} =
             Conversations.get_group_conversation_with_messages(group_id, cid, tail: 24)

    default_reply = Enum.find(default_tail, &(&1["message_id"] == reply["message_id"]))
    refute Map.has_key?(default_reply, "reply_preview")

    assert {:ok, %{"messages" => tail_messages}} =
             Conversations.get_group_conversation_with_messages(
               group_id,
               cid,
               tail: 24,
               reply_previews: true
             )

    tail_reply = Enum.find(tail_messages, &(&1["message_id"] == reply["message_id"]))

    assert tail_reply["reply_preview"] == %{
             "message_id" => origin["message_id"],
             "role" => "user",
             "actor_type" => "user",
             "user_id" => "usr1_owner",
             "text" => "帮我生成两张 App 浅色模式对比截图"
           }

    # Incremental SSE after_seq returns only reply -> also carries reply_preview.
    assert {:ok, %{"messages" => [sse_reply]}} =
             Conversations.get_group_conversation_with_messages(
               group_id,
               cid,
               after_seq: reply["seq"] - 1,
               reply_previews: true
             )

    assert sse_reply["message_id"] == reply["message_id"]
    assert sse_reply["reply_preview"]["text"] == "帮我生成两张 App 浅色模式对比截图"

    # Full read includes origin in the slice -> omits reply_preview (zero extra wire bytes).
    assert {:ok, %{"messages" => full_messages}} =
             Conversations.get_group_conversation_with_messages(
               group_id,
               cid,
               reply_previews: true
             )

    full_reply = Enum.find(full_messages, &(&1["message_id"] == reply["message_id"]))
    refute Map.has_key?(full_reply, "reply_preview")

    # Paged read attaches reply_preview only when opted in (activity views stay slim).
    assert {:ok, %{"messages" => page_messages}} =
             Conversations.list_group_conversation_message_page(
               group_id,
               cid,
               limit: 5,
               reply_previews: true
             )

    page_reply = Enum.find(page_messages, &(&1["message_id"] == reply["message_id"]))
    assert page_reply["reply_preview"]["message_id"] == origin["message_id"]

    assert {:ok, %{"messages" => slim_page}} =
             Conversations.list_group_conversation_message_page(group_id, cid, limit: 5)

    slim_reply = Enum.find(slim_page, &(&1["message_id"] == reply["message_id"]))
    refute Map.has_key?(slim_reply, "reply_preview")
  end
end
