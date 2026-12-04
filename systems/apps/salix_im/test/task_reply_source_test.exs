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
end
