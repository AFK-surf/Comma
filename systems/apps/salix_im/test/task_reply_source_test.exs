defmodule SalixIM.TaskReplySourceTest do
  use SystemsClock.Case, async: true
  alias SalixIM.{SourceRefProtection, TaskReplySource}

  defp context(channel, thread, source) do
    %{
      source_message_ids: [source],
      acting:
        {:person,
         %{
           "provider" => "slack",
           "agent_group_id" => "group",
           "source_message_id" => source,
           "provider_context" => %{
             "connect_id" => "slack",
             "channel_id" => channel,
             "thread_ts" => thread,
             "message_ts" => "100.000001"
           }
         }, source}
    }
  end

  test "original Task coordinates survive interleaved work and repeated reports" do
    a = context("CA", "1.000001", "source-a")
    b = context("CB", "2.000001", "source-b")
    refs_a = TaskReplySource.source_refs(%{group_id: "group"}, a)
    refs_b = TaskReplySource.source_refs(%{group_id: "group"}, b)

    for refs <- [refs_b, refs_a, refs_b, refs_a] do
      record = %{"conversation_kind" => "agent_task", "conversation_source_refs" => refs}
      content = TaskReplySource.content(record)
      source = refs["task_reply_source"]
      assert content =~ Jason.encode!(source)
      assert content =~ "im_api.slack.reply_message"
      assert content =~ "not authorization"
    end

    assert refs_a["task_reply_source"]["thread_ts"] == "1.000001"
    assert refs_b["task_reply_source"]["thread_ts"] == "2.000001"
    assert {:error, _} = SourceRefProtection.validate_create(refs_a)
    assert {:error, _} = SourceRefProtection.validate_update(refs_a, refs_b)
    assert {:error, _} = SourceRefProtection.validate_update(refs_a, %{})
    assert :ok = SourceRefProtection.validate_update(refs_a, refs_a)
  end

  for provider <- ~w(feishu lark) do
    test "#{provider}: the original message and chat are the Task's reply source" do
      provider = unquote(provider)
      source = "im_provider:#{provider}:connect:om_source"

      context = %{
        source_message_ids: [source],
        acting:
          {:person,
           %{
             "provider" => provider,
             "agent_group_id" => "group",
             "source_message_id" => source,
             "provider_context" => %{
               "connect_id" => "connect",
               "chat_id" => "oc_1",
               "message_id" => "om_source",
               "message_thread_id" => "omt_1",
               "root_message_id" => "om_root",
               "chat_type" => "group"
             }
           }, source}
      }

      refs = TaskReplySource.source_refs(%{group_id: "group"}, context)

      assert refs["task_reply_source"] == %{
               "provider" => provider,
               "connect_id" => "connect",
               "chat_id" => "oc_1",
               "message_id" => "om_source",
               "thread_id" => "omt_1",
               "root_message_id" => "om_root",
               "chat_type" => "group",
               "source_message_id" => source
             }

      record = %{"conversation_kind" => "agent_task", "conversation_source_refs" => refs}
      assert TaskReplySource.content(record) =~ "im_api.#{provider}.send_message"
    end
  end

  # A schedule run that wakes a Router after it answered this person creates
  # a Task that is not theirs, so it must not return results to their thread.
  test "an answered person superseded by a later source gives no reply source" do
    context = Map.put(context("CA", "1.000001", "source-a"), "person_source_superseded", true)
    assert TaskReplySource.source_refs(%{group_id: "group"}, context) == %{}
  end

  test "validate_task_card_target enforces Slack original reply source and allows missing source" do
    err = {:error, "Task card destination must match the Task's original reply source"}

    slack_task = %{
      "source_refs" => %{
        "task_reply_source" => %{
          "provider" => "slack",
          "connect_id" => "sl-1",
          "channel" => "C1",
          "thread_ts" => "100.000001"
        }
      }
    }

    assert :ok ==
             TaskReplySource.validate_task_card_target(slack_task, "slack", %{
               "connect_id" => "sl-1",
               "channel" => "C1",
               "thread_ts" => "100.000001"
             })

    assert err ==
             TaskReplySource.validate_task_card_target(slack_task, "slack", %{
               "connect_id" => "sl-2",
               "channel" => "C1",
               "thread_ts" => "100.000001"
             })

    assert err ==
             TaskReplySource.validate_task_card_target(slack_task, "slack", %{
               "connect_id" => "sl-1",
               "channel" => "C2",
               "thread_ts" => "100.000001"
             })

    assert err ==
             TaskReplySource.validate_task_card_target(slack_task, "slack", %{
               "connect_id" => "sl-1",
               "channel" => "C1",
               "thread_ts" => "200.000001"
             })

    assert :ok ==
             TaskReplySource.validate_task_card_target(slack_task, "slack", %{
               "connect_id" => " sl-1 ",
               "channel" => " C1 ",
               "thread_ts" => " 100.000001 "
             })

    assert err ==
             TaskReplySource.validate_task_card_target(slack_task, "feishu", %{
               "connect_id" => "sl-1",
               "chat_id" => "C1",
               "message_id" => "100.000001"
             })

    assert err ==
             TaskReplySource.validate_task_card_target(slack_task, "qq", %{
               "connect_id" => "qq-1",
               "chat_id" => "group:123"
             })

    # Tasks without task_reply_source (e.g. slash command without thread_ts or QQ/non-IM Task) pass.
    assert :ok ==
             TaskReplySource.validate_task_card_target(%{"source_refs" => %{}}, "slack", %{
               "connect_id" => "sl-1",
               "channel" => "C1",
               "thread_ts" => "100.000001"
             })

    assert :ok ==
             TaskReplySource.validate_task_card_target(%{"source_refs" => %{}}, "qq", %{
               "connect_id" => "qq-1",
               "chat_id" => "group:123"
             })

    # Malformed non-nil task_reply_source fails closed.
    for bad_source <- [%{}, %{"provider" => nil}, %{"provider" => "   "}, "corrupt"] do
      assert err ==
               TaskReplySource.validate_task_card_target(
                 %{"source_refs" => %{"task_reply_source" => bad_source}},
                 "slack",
                 %{"connect_id" => "sl-1", "channel" => "C1", "thread_ts" => "100.000001"}
               )
    end
  end

  for provider <- ~w(feishu lark) do
    test "validate_task_card_target enforces #{provider} original reply source including root_message_id" do
      provider = unquote(provider)
      other_provider = if provider == "feishu", do: "lark", else: "feishu"
      err = {:error, "Task card destination must match the Task's original reply source"}

      task = %{
        "source_refs" => %{
          "task_reply_source" => %{
            "provider" => provider,
            "connect_id" => "con-1",
            "chat_id" => "oc_1",
            "message_id" => "om_source",
            "root_message_id" => "om_root"
          }
        }
      }

      assert :ok ==
               TaskReplySource.validate_task_card_target(task, provider, %{
                 "connect_id" => "con-1",
                 "chat_id" => "oc_1",
                 "message_id" => "om_source"
               })

      assert {:ok,
              %{
                "connect_id" => "con-1",
                "chat_id" => "oc_1",
                "message_id" => "om_root",
                "allowed_message_ids" => ["om_root", "om_source"]
              }} ==
               TaskReplySource.resolve_task_card_target(task, provider, %{
                 "connect_id" => " con-1 ",
                 "chat_id" => " oc_1 ",
                 "message_id" => " om_source "
               })

      assert :ok ==
               TaskReplySource.validate_task_card_target(task, provider, %{
                 "connect_id" => "con-1",
                 "chat_id" => "oc_1",
                 "message_id" => "om_root"
               })

      assert err ==
               TaskReplySource.validate_task_card_target(task, other_provider, %{
                 "connect_id" => "con-1",
                 "chat_id" => "oc_1",
                 "message_id" => "om_source"
               })

      assert err ==
               TaskReplySource.validate_task_card_target(task, provider, %{
                 "connect_id" => "con-2",
                 "chat_id" => "oc_1",
                 "message_id" => "om_source"
               })

      assert err ==
               TaskReplySource.validate_task_card_target(task, provider, %{
                 "connect_id" => "con-1",
                 "chat_id" => "oc_other",
                 "message_id" => "om_source"
               })

      assert err ==
               TaskReplySource.validate_task_card_target(task, provider, %{
                 "connect_id" => "con-1",
                 "chat_id" => "oc_1",
                 "message_id" => "om_other"
               })
    end
  end
end
