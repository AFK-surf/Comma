defmodule SalixIM.AgentDeliveryPayloadReminderTest do
  use SystemsClock.Case, async: false

  alias SalixIM.AgentDeliveryPayload
  alias SalixStore.Ids

  test "Router content exposes the canonical source message id instead of provider metadata" do
    group_id = Ids.new_group_id(Ids.new_tenant_id())
    router_id = Ids.new_agent_id(group_id)
    group = %{"group_id" => group_id, "router_agent_id" => router_id}

    router = %{
      "agent_id" => router_id,
      "role" => "router",
      "router_session_id" => Ids.new_session_id()
    }

    metadata = %{
      "provider" => "slack",
      "connect_id" => "sl1",
      "channel_id" => "C1",
      "thread_ts" => "10.000",
      "source_message_id" => "metadata-spoof"
    }

    assert {:ok, routed} =
             AgentDeliveryPayload.provider_router_delivery(
               group,
               router,
               "Please investigate",
               metadata,
               source_message_id: "slack-admitted-source"
             )

    assert routed["trusted_origin"]["source_message_id"] == "slack-admitted-source"
    assert routed["content"] =~ "\nsource_message_id=slack-admitted-source\n"
    refute routed["content"] =~ "metadata-spoof"
  end

  test "a group triage source keeps whether its batch holds an app's message, either way" do
    group_id = Ids.new_group_id(Ids.new_tenant_id())
    router_id = Ids.new_agent_id(group_id)
    group = %{"group_id" => group_id, "router_agent_id" => router_id}

    router = %{
      "agent_id" => router_id,
      "role" => "router",
      "router_session_id" => Ids.new_session_id()
    }

    for contains_app <- [true, false] do
      metadata = %{
        "provider" => "slack",
        "connect_id" => "sl1",
        "channel_id" => "C1",
        "thread_ts" => "10.000",
        "user_id" => "U1",
        "event_id" => "triage:bat_1",
        "triage_contains_app" => contains_app
      }

      assert {:ok, routed} =
               AgentDeliveryPayload.provider_router_delivery(group, router, "Hi", metadata,
                 source_message_id: "im_provider:slack:sl1:triage:bat_1"
               )

      assert routed["trusted_origin"]["provider_context"]["triage_contains_app"] == contains_app
    end
  end

  test "a Slack source tells the Router to leave a thread it is told to stop following" do
    group_id = Ids.new_group_id(Ids.new_tenant_id())
    router_id = Ids.new_agent_id(group_id)
    group = %{"group_id" => group_id, "router_agent_id" => router_id}

    router = %{
      "agent_id" => router_id,
      "role" => "router",
      "router_session_id" => Ids.new_session_id()
    }

    metadata = %{
      "provider" => "slack",
      "connect_id" => "sl1",
      "channel_id" => "C1",
      "thread_ts" => "10.000"
    }

    assert {:ok, routed} =
             AgentDeliveryPayload.provider_router_delivery(group, router, "闭嘴", metadata,
               source_message_id: "slack-admitted-source"
             )

    assert routed["content"] =~ "(stop watching, shut up, 别跟了, 闭嘴)"
    assert routed["content"] =~ "staying silent is not enough"
    assert routed["content"] =~ "call im_api.slack.leave_thread as your last action"
  end

  test "an iMessage SMS fallback source exposes message_transport and short-SMS guidance" do
    group_id = Ids.new_group_id(Ids.new_tenant_id())
    router_id = Ids.new_agent_id(group_id)
    group = %{"group_id" => group_id, "router_agent_id" => router_id}

    router = %{
      "agent_id" => router_id,
      "role" => "router",
      "router_session_id" => Ids.new_session_id()
    }

    base = %{
      "provider" => "imessage",
      "connect_id" => "imc1_test",
      "chat_id" => "pho_spc_test",
      "chat_type" => "private",
      "message_id" => "pho_msg_1"
    }

    assert {:ok, sms} =
             AgentDeliveryPayload.provider_router_delivery(
               group,
               router,
               "Hi",
               Map.put(base, "message_transport", "sms"),
               source_message_id: "im_provider:imessage:imc1_test:pho_msg_1"
             )

    assert sms["content"] =~ "\nmessage_transport=sms\n"
    assert sms["content"] =~ "SMS fallback"
    assert sms["content"] =~ "under 300 plain ASCII characters"

    assert {:ok, imsg} =
             AgentDeliveryPayload.provider_router_delivery(
               group,
               router,
               "Hi",
               Map.put(base, "message_transport", "imessage"),
               source_message_id: "im_provider:imessage:imc1_test:pho_msg_2"
             )

    assert imsg["content"] =~ "\nmessage_transport=imessage\n"
    refute imsg["content"] =~ "SMS fallback"
  end

  test "WeChat and Telegram sources include explicit reply tool and parameter guidance" do
    group_id = Ids.new_group_id(Ids.new_tenant_id())
    router_id = Ids.new_agent_id(group_id)
    group = %{"group_id" => group_id, "router_agent_id" => router_id}

    router = %{
      "agent_id" => router_id,
      "role" => "router",
      "router_session_id" => Ids.new_session_id()
    }

    assert {:ok, wechat} =
             AgentDeliveryPayload.provider_router_delivery(
               group,
               router,
               "在吗",
               %{
                 "provider" => "wechat",
                 "connect_id" => "imc1_wx_1",
                 "wechat_id" => "wx_user_1"
               },
               source_message_id: "im_provider:wechat:imc1_wx_1:msg_1"
             )

    assert wechat["content"] =~ "im_api.wechat.reply_text"
    assert wechat["content"] =~ "im_api.wechat.reply_video"

    assert {:ok, telegram} =
             AgentDeliveryPayload.provider_router_delivery(
               group,
               router,
               "hello",
               %{
                 "provider" => "telegram",
                 "connect_id" => "imc1_tg_1",
                 "chat_id" => "42",
                 "message_thread_id" => "7"
               },
               source_message_id: "im_provider:telegram:imc1_tg_1:42:1"
             )

    assert telegram["content"] =~ "im_api.telegram.send_message"
  end
end
