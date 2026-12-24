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

  test "Slack reminder renders bot_mentioned for both direct mentions and unmentioned replies" do
    group_id = Ids.new_group_id(Ids.new_tenant_id())
    router_id = Ids.new_agent_id(group_id)
    group = %{"group_id" => group_id, "router_agent_id" => router_id}

    router = %{
      "agent_id" => router_id,
      "role" => "router",
      "router_session_id" => Ids.new_session_id()
    }

    base = %{
      "provider" => "slack",
      "connect_id" => "sl1",
      "channel_id" => "C1",
      "thread_ts" => "10.000",
      "event_type" => "message"
    }

    assert {:ok, mentioned} =
             AgentDeliveryPayload.provider_router_delivery(
               group,
               router,
               "<@U_BOT> can you check this?",
               Map.merge(base, %{"bot_mentioned" => true, "app_authored" => true}),
               source_message_id: "im_provider:slack:sl1:app:C1:10.000"
             )

    assert mentioned["trusted_origin"]["provider_context"]["bot_mentioned"] == true
    assert mentioned["content"] =~ "\nbot_mentioned=true\n"
    assert mentioned["content"] =~ "\napp_authored=true\n"

    assert {:ok, unmentioned} =
             AgentDeliveryPayload.provider_router_delivery(
               group,
               router,
               "follow up without mention",
               Map.put(base, "bot_mentioned", false),
               source_message_id: "im_provider:slack:sl1:ev-2"
             )

    assert unmentioned["trusted_origin"]["provider_context"]["bot_mentioned"] == false
    assert unmentioned["content"] =~ "\nbot_mentioned=false\n"
    refute unmentioned["content"] =~ "app_authored="

    dm =
      Map.merge(base, %{"channel_id" => "D1", "channel_type" => "im", "bot_mentioned" => false})

    assert {:ok, direct} =
             AgentDeliveryPayload.provider_router_delivery(group, router, "Hi", dm,
               source_message_id: "im_provider:slack:sl1:ev-3"
             )

    assert %{"channel_type" => "im", "bot_mentioned" => false} =
             direct["trusted_origin"]["provider_context"]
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

  test "Slack delivery stays compact without embedding the Group label catalog and keeps slash_command separate" do
    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    SalixAgent.TestSupport.create_control_group!(group_id, %{"name" => "Compact Slack"})
    assert {:ok, %{"labels" => [_ | _] = labels}} = SalixIM.TaskLabels.list(group_id)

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

    assert byte_size(routed["content"]) < 800
    assert routed["trusted_origin"]["provider"] == "slack"
    assert routed["trusted_origin"]["source_message_id"] == "slack-admitted-source"
    assert routed["content"] =~ "\nsource_message_id=slack-admitted-source\n"
    assert routed["content"] =~ "\nchannel_id=C1\n"
    assert routed["content"] =~ "\nthread_ts=10.000\n"

    for label <- labels do
      refute String.contains?(routed["content"], label["id"])
    end

    slash_metadata = %{
      "provider" => "slack",
      "connect_id" => "sl1",
      "channel_id" => "C1",
      "event_type" => "slash_command"
    }

    assert {:ok, slash_routed} =
             AgentDeliveryPayload.provider_router_delivery(
               group,
               router,
               "/triage status",
               slash_metadata,
               source_message_id: "slack-slash-source"
             )

    assert slash_routed["trusted_origin"]["provider"] == "slack"
    assert slash_routed["trusted_origin"]["source_message_id"] == "slack-slash-source"
    assert slash_routed["content"] =~ "\nsource_message_id=slack-slash-source\n"
    assert slash_routed["content"] =~ "\nchannel_id=C1\n"
    refute slash_routed["content"] =~ "\nthread_ts="
    assert slash_routed["content"] != routed["content"]

    assert routed["provider_reply_obligation"] == %{
             "provider" => "slack",
             "connect_id" => "sl1",
             "channel" => "C1",
             "thread_ts" => "10.000"
           }

    assert is_nil(slash_routed["provider_reply_obligation"])

    normal_slack_hint =
      "hi"
      |> AgentDeliveryPayload.provider_message_content(%{
        "provider" => "slack",
        "connect_id" => "sl1",
        "channel_id" => "C1",
        "message_ts" => "10.000"
      })
      |> String.split("\n")
      |> Enum.at(3)

    slash_hint =
      "hi"
      |> AgentDeliveryPayload.provider_message_content(slash_metadata)
      |> String.split("\n")
      |> Enum.at(3)

    assert is_binary(normal_slack_hint) and normal_slack_hint != ""
    assert is_binary(slash_hint) and slash_hint != ""
    assert slash_hint != normal_slack_hint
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
