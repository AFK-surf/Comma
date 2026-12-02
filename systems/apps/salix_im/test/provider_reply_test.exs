defmodule SalixIM.ProviderReplyTest do
  use ExUnit.Case, async: true

  alias SalixIM.ProviderReply

  test "slack builds slack.reply_message in agent_markdown mode with metadata and escapes in control_command mode" do
    meta = %{
      "provider" => "slack",
      "channel_id" => "C123",
      "thread_ts" => "1700000001.000100"
    }

    assert {:ok, "slack", "slack.reply_message", params} =
             ProviderReply.build_call(meta, "**bold** <@U1>",
               mode: :agent_markdown,
               operation_ref: "cmft-out:out_1"
             )

    assert params["channel"] == "C123"
    assert params["thread_ts"] == "1700000001.000100"
    assert params["text"] == "**bold** <@U1>"
    assert params["metadata"]["event_type"] == "salix_conversation_delivery"
    assert params["metadata"]["event_payload"]["operation_ref"] == "cmft-out:out_1"

    assert {:ok, "slack", "slack.post_message", cmd_params} =
             ProviderReply.build_call(meta, "a & <!channel>", mode: :control_command)

    assert cmd_params["text"] == "a &amp; &lt;!channel&gt;"
    assert cmd_params["thread_ts"] == "1700000001.000100"
  end

  test "lark uses reply_to (never reply_to_message_id), chat_type-aware reply_in_thread, and open_id DM fallback" do
    group_meta = %{
      "provider" => "lark",
      "chat_id" => "oc_grp_1",
      "chat_type" => "group",
      "message_id" => "om_1"
    }

    assert {:ok, "lark", "lark.send_message", group_params} =
             ProviderReply.build_call(group_meta, "**ok**", mode: :agent_markdown)

    assert group_params["chat_id"] == "oc_grp_1"
    assert group_params["reply_to"] == "om_1"
    assert group_params["reply_in_thread"] == true
    refute Map.has_key?(group_params, "reply_to_message_id")
    refute Map.has_key?(group_params, "format")

    p2p_meta = Map.put(group_meta, "chat_type", "p2p")

    assert {:ok, "lark", "lark.send_message", p2p_params} =
             ProviderReply.build_call(p2p_meta, "hi", mode: :agent_markdown)

    assert p2p_params["reply_to"] == "om_1"
    assert p2p_params["reply_in_thread"] == false

    dm_menu_meta = %{
      "provider" => "lark",
      "chat_type" => "p2p",
      "sender_open_id" => "ou_person_1"
    }

    assert {:ok, "lark", "lark.send_message", dm_params} =
             ProviderReply.build_call(dm_menu_meta, "hello", mode: :agent_markdown)

    assert dm_params == %{
             "user_id" => "ou_person_1",
             "user_id_type" => "open_id",
             "text" => "hello"
           }
  end

  test "feishu sets reply_in_thread by chat_type and supports chat_id and open_id fallbacks" do
    group_meta = %{
      "provider" => "feishu",
      "chat_id" => "oc_fs_1",
      "chat_type" => "group",
      "message_id" => "om_fs_1",
      "message_thread_id" => "omt_1"
    }

    assert {:ok, "feishu", "feishu.reply_text", group_params} =
             ProviderReply.build_call(group_meta, "hi", mode: :agent_markdown)

    assert group_params["message_id"] == "om_fs_1"
    assert group_params["reply_in_thread"] == true
    assert group_params["thread_id"] == "omt_1"

    p2p_meta = Map.put(group_meta, "chat_type", "p2p")

    assert {:ok, "feishu", "feishu.reply_text", p2p_params} =
             ProviderReply.build_call(p2p_meta, "hi", mode: :agent_markdown)

    assert p2p_params["reply_in_thread"] == false
    refute Map.has_key?(p2p_params, "thread_id")

    open_id_meta = %{
      "provider" => "feishu",
      "chat_type" => "p2p",
      "sender_open_id" => "ou_fs_user"
    }

    assert {:ok, "feishu", "feishu.send_text", open_id_params} =
             ProviderReply.build_call(open_id_meta, "menu reply", mode: :agent_markdown)

    assert open_id_params == %{
             "receive_id" => "ou_fs_user",
             "receive_id_type" => "open_id",
             "text" => "menu reply"
           }
  end

  test "qq uses chat_id + text + format (never reply_to_message_id) and telegram carries message_thread_id" do
    qq_meta = %{
      "provider" => "qq",
      "chat_id" => "group:grp_1",
      "reply_message_id" => "qq_msg_1"
    }

    assert {:ok, "qq", "qq.send_message", qq_md} =
             ProviderReply.build_call(qq_meta, "**hi**", mode: :agent_markdown)

    assert qq_md == %{"chat_id" => "group:grp_1", "text" => "**hi**", "format" => "markdown"}

    assert {:ok, "qq", "qq.send_message", qq_cmd} =
             ProviderReply.build_call(qq_meta, "plain", mode: :control_command)

    assert qq_cmd == %{"chat_id" => "group:grp_1", "text" => "plain", "format" => "text"}

    tg_meta = %{"provider" => "telegram", "chat_id" => "-1001", "message_thread_id" => "42"}

    assert {:ok, "telegram", "telegram.send_message", tg_params} =
             ProviderReply.build_call(tg_meta, "tg reply", mode: :agent_markdown)

    assert tg_params == %{"chat_id" => "-1001", "message_thread_id" => "42", "text" => "tg reply"}
  end
end
