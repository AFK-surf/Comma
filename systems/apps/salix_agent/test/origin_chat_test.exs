defmodule SalixAgent.OriginChatTest do
  use ExUnit.Case, async: true

  alias SalixAgent.OriginChat

  defp private?(provider, context),
    do:
      OriginChat.from_origin(%{"provider" => provider, "provider_context" => context})["private"]

  test "tells a chat with the bot or a closed group from a shared chat, per provider" do
    assert private?("slack", %{"channel_id" => "D0DM"})
    assert private?("slack", %{"channel_id" => "G0MPIM"})
    refute private?("slack", %{"channel_id" => "C0TEAM"})
    assert private?("feishu", %{"chat_id" => "oc_1", "chat_type" => "p2p"})
    refute private?("lark", %{"chat_id" => "oc_2", "chat_type" => "group"})
    assert private?("telegram", %{"chat_id" => "1", "chat_type" => "private"})
    assert private?("wecom", %{"chat_id" => "user:zhang"})
    refute private?("wecom", %{"chat_id" => "group:ops"})
    assert private?("qq", %{"chat_id" => "c2c:abc"})
    refute private?("qq", %{"chat_id" => "g1", "chat_type" => "group"})
    refute private?("qq", %{"chat_id" => "group:g2"})
    assert private?("lark", %{"chat_id" => "oc_4", "chat_type" => "private"})
    assert private?("wechat", %{"wechat_id" => "wx_peer"})

    # A source that does not say leaves it unknown, not shared.
    assert private?("feishu", %{"chat_id" => "oc_3"}) == nil

    assert OriginChat.from_origin(%{"source_actor_type" => "comma_user"}) ==
             %{"provider" => "comma", "private" => true}
  end

  test "keeps the chat's title when the provider sends one" do
    assert %{"chat_name" => "客服群", "private" => false} =
             OriginChat.from_origin(%{
               "provider" => "telegram",
               "provider_context" => %{
                 "chat_id" => "-100support",
                 "chat_type" => "supergroup",
                 "chat_title" => "客服群"
               }
             })
  end
end
