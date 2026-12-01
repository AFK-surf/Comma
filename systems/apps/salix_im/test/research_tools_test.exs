defmodule SalixIM.ResearchToolsTest do
  use ExUnit.Case, async: true

  alias SalixIM.Triage.ResearchTools

  test "Triage admits provider research and private downloads without opening sends or other reads" do
    for operation <- ~w(slack.search feishu.fetch_message_resource lark.fetch_doc_media
                         qq.fetch_file signal.list_groups line.list_chats
                         internal.triage.read_context slack.pin_message) do
      assert ResearchTools.permitted?("im_api." <> operation, %{}), operation
    end

    for operation <- ~w(slack.reply_message feishu.send_message imessage.send_message
                         wechat.reply_text line.send_message wecom.send_message
                         telegram.list_chats internal.apps.get internal.apps.link.get) do
      refute ResearchTools.permitted?("im_api." <> operation, %{}), operation
    end
  end

  test "Triage preserves the arguments that keep document work private" do
    for provider <- ~w(feishu lark) do
      update = "im_api.#{provider}.update_doc"
      assert ResearchTools.permitted?(update, %{"command" => "block_move_after"})
      refute ResearchTools.permitted?(update, %{"command" => "append"})

      create = "im_api.#{provider}.create_doc"
      assert ResearchTools.permitted?(create, %{})
      refute ResearchTools.permitted?(create, %{"share_chat_id" => "other-chat"})

      share = "im_api.#{provider}.update_doc_link_share"
      assert ResearchTools.permitted?(share, %{"link_share_entity" => "closed"})
      refute ResearchTools.permitted?(share, %{"link_share_entity" => "tenant_readable"})
    end
  end
end
