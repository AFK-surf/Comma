defmodule SalixIM.SlackActivityTest do
  use SystemsClock.Case, async: false

  alias SalixIM.{RouterConversationInput, SlackActivity}
  alias SalixStore.{Crypto, Ids, Keys, S3}

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    SalixIM.TestSupport.Fleet.stop_all!()

    overrides = [
      {:salix_store, :s3_backend, S3.Fake},
      {:salix_agent, :conversation_source_mod, nil},
      {:salix_agent, :llm, SalixAgent.LLM.Mock}
    ]

    previous =
      for {app, key, value} <- overrides do
        old = SystemsRuntime.get_env(app, key)
        SystemsRuntime.put_env(app, key, value)
        {app, key, old}
      end

    start_supervised!(S3.Fake)
    start_supervised!(SalixAgent.LLM.Mock)

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      SalixIM.TestSupport.Fleet.stop_all!()

      Enum.each(previous, fn {app, key, value} ->
        if is_nil(value) do
          SystemsRuntime.delete_env(app, key)
        else
          SystemsRuntime.put_env(app, key, value)
        end
      end)
    end)

    tenant = Ids.new_tenant_id()
    group = Ids.new_group_id(tenant)
    SalixAgent.TestSupport.create_control_group!(group)

    router =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant, group, %{
        "role" => "router",
        "name" => "Router",
        "runtime_config" => %{"kind" => "internal"}
      })

    {:ok, _} =
      SalixStore.CasRecord.update(
        Keys.ctl_group(group),
        &Map.put(&1, "router_agent_id", router["agent_id"])
      )

    {:ok, _conversation} = RouterConversationInput.ensure(group)

    {:ok, tenant: tenant, group: group}
  end

  test "returns known/false on an empty group with no Slack routing or messages", %{group: group} do
    assert {:ok, %{"status" => "known", "seen" => false, "source" => "none"}} =
             SlackActivity.status(group, "cn_empty")
  end

  test "returns known/true only when router_status_window has a positive last_inbound_at", %{
    group: group
  } do
    connect_id = "cn_status_win"
    key = Keys.ctl_im_slack_router_status_window(connect_id)

    # Record without positive last_inbound_at must NOT count as seen
    assert {:ok, _} =
             S3.put(key, Jason.encode!(%{"connect_id" => connect_id, "last_inbound_at" => 0}))

    assert {:ok, %{"status" => "known", "seen" => false, "source" => "none"}} =
             SlackActivity.status(group, connect_id)

    # Record with positive last_inbound_at on targets counts as seen
    assert {:ok, _} =
             S3.put(
               key,
               Jason.encode!(%{
                 "connect_id" => connect_id,
                 "last_inbound_at" => 0,
                 "targets" => [%{"channel_id" => "C1", "last_inbound_at" => 1_782_000_001}]
               })
             )

    assert {:ok, %{"status" => "known", "seen" => true, "source" => "router_status_window"}} =
             SlackActivity.status(group, connect_id)

    # Record with positive top-level last_inbound_at counts as seen
    assert {:ok, _} =
             S3.put(
               key,
               Jason.encode!(%{"connect_id" => connect_id, "last_inbound_at" => 1_782_000_000})
             )

    assert {:ok, %{"status" => "known", "seen" => true, "source" => "router_status_window"}} =
             SlackActivity.status(group, connect_id)
  end

  test "negative: does NOT report seen/ready when Router user_chat only has member_joined_channel",
       %{group: group} do
    assert {:ok, _} =
             RouterConversationInput.append_user_message(group, %{
               "content" => "Slack bot joined a channel.",
               "metadata" => %{
                 "provider" => "slack",
                 "event_type" => "member_joined_channel",
                 "channel_id" => "C123",
                 "inviter_user_id" => "U123"
               }
             })

    assert {:ok, %{"status" => "known", "seen" => false, "source" => "none"}} =
             SlackActivity.status(group, "cn_join_only")
  end

  test "negative: does NOT report seen/ready when Router user_chat only has channel_created", %{
    group: group
  } do
    assert {:ok, _} =
             RouterConversationInput.append_user_message(group, %{
               "content" => "Slack channel created.",
               "metadata" => %{
                 "provider" => "slack",
                 "event_type" => "channel_created",
                 "channel_id" => "C456"
               }
             })

    assert {:ok, %{"status" => "known", "seen" => false, "source" => "none"}} =
             SlackActivity.status(group, "cn_created_only")
  end

  test "negative: manual thread_bindings or thread_route_owners S3 records alone return unknown (never ready/seen)",
       %{group: group} do
    binding_key = Keys.ctl_im_slack_thread_bindings_prefix(group) <> "binding_1.json"
    assert {:ok, _} = S3.put(binding_key, Jason.encode!(%{"thread_ts" => "1700000000.000100"}))

    assert {:ok, %{"status" => "unknown", "seen" => false, "source" => "thread_bindings_only"}} =
             SlackActivity.status(group, "cn_manual_bind")

    assert :ok = S3.delete(binding_key)

    owner_key = "ctl/im_slack_thread_route_owners/#{Crypto.hex(group)}/owner_1.json"
    assert {:ok, _} = S3.put(owner_key, Jason.encode!(%{"owner" => "agent_1"}))

    assert {:ok,
            %{"status" => "unknown", "seen" => false, "source" => "thread_route_owners_only"}} =
             SlackActivity.status(group, "cn_manual_owner")
  end

  test "returns known/false when Router user_chat only has internal or Feishu messages", %{
    group: group
  } do
    assert {:ok, _} =
             RouterConversationInput.append_user_message(group, %{
               "content" => "internal message"
             })

    assert {:ok, _} =
             RouterConversationInput.append_user_message(group, %{
               "content" => "feishu message",
               "metadata" => %{"provider" => "feishu", "event_type" => "message"}
             })

    assert {:ok, %{"status" => "known", "seen" => false, "source" => "none"}} =
             SlackActivity.status(group, "cn_none")
  end

  test "negative: does NOT report seen/ready on onboarding_report, app_authored peer bot, or provider_system origin; flips on human app_mention",
       %{group: group} do
    assert {:ok, _} =
             RouterConversationInput.append_user_message(group, %{
               "content" => "Onboarding summary",
               "metadata" => %{"provider" => "slack", "event_type" => "onboarding_report"}
             })

    assert {:ok, %{"status" => "known", "seen" => false, "source" => "none"}} =
             SlackActivity.status(group, "cn_bot_only")

    # Peer bot / app-authored Slack message (stored with event_type: "message")
    assert {:ok, _} =
             RouterConversationInput.append_user_message(group, %{
               "content" => "@comma automated alert",
               "metadata" => %{
                 "provider" => "slack",
                 "event_type" => "message",
                 "app_authored" => true,
                 "user_id" => "U_PEER_BOT"
               }
             })

    assert {:ok, %{"status" => "known", "seen" => false, "source" => "none"}} =
             SlackActivity.status(group, "cn_bot_only")

    # Trusted provider_system origin message
    assert {:ok, _} =
             RouterConversationInput.append_user_message(group, %{
               "content" => "system notification",
               "metadata" => %{
                 "provider" => "slack",
                 "event_type" => "message",
                 "trusted_origin" => "provider_system",
                 "user_id" => "U_SYS"
               }
             })

    assert {:ok, %{"status" => "known", "seen" => false, "source" => "none"}} =
             SlackActivity.status(group, "cn_bot_only")

    # Appending a real human app_mention flips to seen: true
    assert {:ok, _} =
             RouterConversationInput.append_user_message(group, %{
               "content" => "@comma help me",
               "metadata" => %{
                 "provider" => "slack",
                 "event_type" => "app_mention",
                 "user_id" => "U_HUMAN"
               }
             })

    assert {:ok, %{"status" => "known", "seen" => true, "source" => "router_user_chat"}} =
             SlackActivity.status(group, "cn_bot_only")
  end

  test "positive: returns known/true when Router user_chat contains real Slack message or app_mention",
       %{group: group} do
    assert {:ok, _} =
             RouterConversationInput.append_user_message(group, %{
               "content" => "bot joined",
               "metadata" => %{"provider" => "slack", "event_type" => "member_joined_channel"}
             })

    assert {:ok, _} =
             RouterConversationInput.append_user_message(group, %{
               "content" => "@comma help me triage",
               "metadata" => %{
                 "provider" => "slack",
                 "event_type" => "app_mention",
                 "user_id" => "U_HUMAN"
               }
             })

    assert {:ok, %{"status" => "known", "seen" => true, "source" => "router_user_chat"}} =
             SlackActivity.status(group, "cn_none")
  end

  test "returns unknown when bounded Router user_chat page is truncated without a real Slack interaction hit",
       %{group: group} do
    assert {:ok, _} =
             RouterConversationInput.append_user_message(group, %{
               "content" => "older real slack message",
               "metadata" => %{
                 "provider" => "slack",
                 "event_type" => "message",
                 "user_id" => "U1"
               }
             })

    for i <- 1..3 do
      assert {:ok, _} =
               RouterConversationInput.append_user_message(group, %{
                 "content" => "newer non-interaction #{i}",
                 "metadata" => %{"provider" => "slack", "event_type" => "member_joined_channel"}
               })
    end

    assert {:ok,
            %{
              "status" => "unknown",
              "seen" => false,
              "source" => "router_user_chat_truncated"
            }} = SlackActivity.status(group, "cn_none", router_message_limit: 2)
  end
end
