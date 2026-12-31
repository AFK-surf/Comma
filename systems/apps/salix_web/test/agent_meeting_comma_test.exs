defmodule Salix.Bindings.AgentMeetingCommaTest do
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle

  alias Salix.Bindings.AgentMeeting
  alias SalixIM.{Conversations, RouterConversationInput}
  alias SalixMeet.CommaProvider
  alias SalixStore.{CasRecord, Ids, Keys, S3}

  defmodule RuntimeDriver do
    use Agent

    def start_link(_ \\ []), do: Agent.start_link(fn -> [] end, name: __MODULE__)
    def join(doc), do: Agent.update(__MODULE__, &[doc | &1])
    def leave(meeting_id), do: Agent.update(__MODULE__, &[{:leave, meeting_id} | &1])
    def calls, do: Agent.get(__MODULE__, &Enum.reverse/1)
  end

  defmodule RecordingCommaChat do
    use Agent
    @behaviour SalixMeet.Ports.CommaChat

    def start_link(_ \\ []), do: Agent.start_link(fn -> [] end, name: __MODULE__)
    def channel_replies, do: Agent.get(__MODULE__, &Enum.reverse/1)

    @impl true
    def personal_settings(_group_id, _user_id) do
      SystemsRuntime.get_env(
        :salix_meet,
        :agent_meeting_test_personal_settings,
        {:ok, %{"enabled" => true}}
      )
    end

    @impl true
    def post(group_id, conversation_id, agent_id, idempotency_key, content) do
      SalixMeet.Ports.CommaChat.Conversation.post(
        group_id,
        conversation_id,
        agent_id,
        idempotency_key,
        content
      )
    end

    @impl true
    def post_channel_reply(group_id, channel_origin, agent_id, kind, text) do
      Agent.update(__MODULE__, fn list ->
        [
          %{
            group_id: group_id,
            channel_origin: channel_origin,
            agent_id: agent_id,
            kind: kind,
            text: text
          }
          | list
        ]
      end)

      {:ok, %{"sent" => true}}
    end
  end

  setup do
    envs = [
      {:salix_store, :s3_backend, S3.Fake},
      {:salix_agent, :llm, SalixAgent.LLM.Mock},
      {:salix_meet, :runtime_driver, RuntimeDriver},
      {:salix_meet, :agent_runtime_mod, SalixMeet.TestAgentRuntime},
      {:salix_meet, :comma_chat_mod, RecordingCommaChat},
      {:salix_meet, :agent_meeting_test_personal_settings, {:ok, %{"enabled" => true}}}
    ]

    previous =
      Enum.map(envs, fn {app, key, value} ->
        old = SystemsRuntime.fetch_env(app, key)
        SystemsRuntime.put_env(app, key, value)
        {app, key, old}
      end)

    SalixAgent.TestSupport.configure_control_fixtures!()

    if is_nil(SystemsRuntime.Proc.whereis(S3.Fake)), do: start_supervised!(S3.Fake)
    S3.Fake.reset()
    start_supervised!(SalixAgent.LLM.Mock)
    SalixAgent.TestSupport.stop_all_agents()
    start_supervised!(RuntimeDriver)
    start_supervised!(RecordingCommaChat)

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()

      Enum.each(previous, fn
        {app, key, {:ok, value}} -> SystemsRuntime.put_env(app, key, value)
        {app, key, :error} -> SystemsRuntime.delete_env(app, key)
      end)
    end)

    tenant_id = Ids.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    router_id = Ids.new_agent_id(group_id)

    SalixAgent.TestSupport.create_control_agent!(router_id, %{
      "tenant_id" => tenant_id,
      "group_id" => group_id,
      "name" => "Router",
      "role" => "router"
    })

    SalixAgent.TestSupport.create_control_group!(group_id, %{"router_agent_id" => router_id})
    {:ok, conversation} = RouterConversationInput.ensure(group_id)

    %{
      workspace: %{"default_group_id" => group_id, "salix_tenant_id" => tenant_id},
      conversation_id: conversation["conversation_id"],
      router_id: router_id
    }
  end

  test "the Router joins the Meet a person sends in Home and the chat hears the status from it",
       %{workspace: workspace, conversation_id: conversation_id, router_id: router_id} do
    group_id = workspace["default_group_id"]
    message_id = append_user_message(group_id, "usr_sender", "zh-CN")
    context = router_context(group_id, router_id, conversation_id, message_id)

    assert {:ok, %{"meeting_id" => meeting_id, "provider" => "comma"}} =
             AgentMeeting.join(group_id, %{}, context)

    assert {:ok, %{"status" => "already_active"}} = AgentMeeting.join(group_id, %{}, context)

    assert settle_until(fn ->
             with [_ | _] <- RuntimeDriver.calls(),
                  {:ok, messages} <-
                    Conversations.list_group_conversation_messages(group_id, conversation_id) do
               Enum.any?(messages, &(&1["actor_type"] == "agent"))
             else
               _ -> false
             end
           end)

    assert [%{"id" => ^meeting_id, "state" => state}] = RuntimeDriver.calls()
    assert state["comma_ref"]["user_id"] == "usr_sender"
    assert state["runtime_policy"]["join_as"] == "guest"

    assert {:ok, messages} =
             Conversations.list_group_conversation_messages(group_id, conversation_id)

    assert [notice] = Enum.filter(messages, &(&1["actor_type"] == "agent"))
    assert notice["agent_id"] == router_id
    assert [%{"text" => "正在以访客身份加入 Google Meet…"}] = notice["content"]
  end

  test "only the Router, answering a person's own message, can join",
       %{workspace: workspace, conversation_id: conversation_id, router_id: router_id} do
    group_id = workspace["default_group_id"]
    message_id = append_user_message(group_id, "usr_sender", "en")
    context = router_context(group_id, router_id, conversation_id, message_id)

    assert {:error, :router_current_human_request_required} =
             AgentMeeting.join(group_id, %{}, %{context | "role" => "worker"})

    forged = put_in(context, ["acting", "origin", "source_actor_type"], "agent")

    assert {:error, :router_current_human_request_required} =
             AgentMeeting.join(group_id, %{}, forged)

    assert RuntimeDriver.calls() == []
  end

  test "a human Telegram message joins via CommaProvider and mirrors status and Markdown notes back to Telegram",
       %{workspace: workspace, router_id: router_id} do
    group_id = workspace["default_group_id"]
    tenant_id = workspace["salix_tenant_id"]
    connect_id = "cnt_tg_1"
    seed_active_connect!(tenant_id, group_id, connect_id, "telegram")

    source_msg_id = "im_provider:telegram:#{connect_id}:1001"

    context = %{
      "agent_id" => router_id,
      "group_id" => group_id,
      "role" => "router",
      "acting" =>
        SalixStore.ActingPerson.encode(
          {:person,
           %{
             "provider" => "telegram",
             "agent_group_id" => group_id,
             "source_actor_type" => "provider_user",
             "source_message_id" => source_msg_id,
             "source_text" => "帮我加入 meet.google.com/abc-defg-hij",
             "provider_context" => %{
               "connect_id" => connect_id,
               "chat_id" => "888001",
               "chat_type" => "private",
               "message_id" => "42",
               "message_thread_id" => "7",
               "from_user_id" => "888001",
               "from_is_bot" => false
             }
           }, source_msg_id}
        )
    }

    assert {:ok, %{"meeting_id" => meeting_id, "provider" => "comma", "status" => "joining"}} =
             AgentMeeting.join(group_id, %{}, context)

    # Re-sending the same link in the same Telegram chat reuses the active meeting.
    assert {:ok, %{"status" => "already_active", "meeting_id" => ^meeting_id}} =
             AgentMeeting.join(group_id, %{}, context)

    assert settle_until(fn ->
             Enum.any?(RecordingCommaChat.channel_replies(), &(&1.kind == :joining))
           end)

    assert [%{kind: :joining, channel_origin: origin, text: joining_text}] =
             RecordingCommaChat.channel_replies()

    assert origin["provider"] == "telegram"
    assert origin["connect_id"] == connect_id
    assert origin["chat_id"] == "888001"
    assert origin["message_thread_id"] == "7"
    assert joining_text == "正在以访客身份加入 Google Meet…"

    # Simulate terminal publish and verify Markdown notes mirror to Telegram.
    {:ok, _doc, _etag} =
      SalixMeet.Store.update_state_retrying(meeting_id, fn state ->
        state
        |> Map.put("status", "done")
        |> Map.put("summary", %{
          "title" => "产品同步会",
          "key_points" => ["确认本周发布节奏"],
          "action_items" => []
        })
      end)

    {:ok, _state, _etag, claim} = SalixMeet.Store.claim_delivery(meeting_id, "test")

    assert {:ok, %{"published" => true}} =
             CommaProvider.publish(%{}, %{
               "meeting_id" => meeting_id,
               "kind" => "summary",
               "delivery_claim" => claim
             })

    replies = RecordingCommaChat.channel_replies()
    assert %{kind: :notes, text: notes_text} = List.last(replies)
    assert notes_text =~ "### 会议纪要：产品同步会"
    assert notes_text =~ "**要点**"
    assert notes_text =~ "- 确认本周发布节奏"
  end

  test "Telegram rejects bot-authored messages and inactive connects",
       %{workspace: workspace, router_id: router_id} do
    group_id = workspace["default_group_id"]
    tenant_id = workspace["salix_tenant_id"]
    connect_id = "cnt_tg_bot"
    seed_active_connect!(tenant_id, group_id, connect_id, "telegram")

    bot_context = %{
      "agent_id" => router_id,
      "group_id" => group_id,
      "role" => "router",
      "acting" =>
        SalixStore.ActingPerson.encode(
          {:person,
           %{
             "provider" => "telegram",
             "agent_group_id" => group_id,
             "source_actor_type" => "provider_user",
             "source_message_id" => "im_provider:telegram:#{connect_id}:2001",
             "source_text" => "https://meet.google.com/abc-defg-hij",
             "provider_context" => %{
               "connect_id" => connect_id,
               "chat_id" => "888001",
               "message_id" => "43",
               "from_user_id" => "999",
               "from_is_bot" => true
             }
           }, "im_provider:telegram:#{connect_id}:2001"}
        )
    }

    assert {:error, :router_current_human_request_required} =
             AgentMeeting.join(group_id, %{}, bot_context)

    inactive_context =
      bot_context
      |> put_in(["acting", "origin", "provider_context", "from_is_bot"], false)
      |> put_in(["acting", "origin", "provider_context", "connect_id"], "cnt_missing")

    assert {:error, :router_current_human_request_required} =
             AgentMeeting.join(group_id, %{}, inactive_context)
  end

  test "a human Signal message joins, leaves, and mirrors plain-text notes without Markdown",
       %{workspace: workspace, router_id: router_id} do
    group_id = workspace["default_group_id"]
    tenant_id = workspace["salix_tenant_id"]
    connect_id = "cnt_sig_1"
    seed_active_connect!(tenant_id, group_id, connect_id, "signal")

    source_msg_id = "im_provider:signal:#{connect_id}:aci-user:1700000001000"

    context = %{
      "agent_id" => router_id,
      "group_id" => group_id,
      "role" => "router",
      "acting" =>
        SalixStore.ActingPerson.encode(
          {:person,
           %{
             "provider" => "signal",
             "agent_group_id" => group_id,
             "source_actor_type" => "provider_user",
             "source_message_id" => source_msg_id,
             "source_text" => "Please join https://meet.google.com/xyz-uvwx-rst",
             "provider_context" => %{
               "connect_id" => connect_id,
               "chat_id" => "aci-user",
               "chat_type" => "private",
               "message_id" => "1700000001000",
               "from_user_id" => "aci-user"
             }
           }, source_msg_id}
        )
    }

    assert {:ok, %{"meeting_id" => meeting_id, "provider" => "comma", "status" => "joining"}} =
             AgentMeeting.join(group_id, %{}, context)

    # Signal can also ask the bot to leave.
    assert {:ok, %{"meeting_id" => ^meeting_id}} =
             AgentMeeting.leave(group_id, %{"meeting_id" => meeting_id}, context)

    {:ok, _doc, _etag} =
      SalixMeet.Store.update_state_retrying(meeting_id, fn state ->
        state
        |> Map.put("status", "done")
        |> Map.put("summary", %{
          "title" => "Roadmap Sync",
          "key_points" => ["Ship mobile and Signal support"],
          "action_items" => []
        })
      end)

    {:ok, _state, _etag, claim} = SalixMeet.Store.claim_delivery(meeting_id, "test")

    assert {:ok, %{"published" => true}} =
             CommaProvider.publish(%{}, %{
               "meeting_id" => meeting_id,
               "kind" => "summary",
               "delivery_claim" => claim
             })

    replies = RecordingCommaChat.channel_replies()
    assert %{kind: :notes, channel_origin: origin, text: notes_text} = List.last(replies)
    assert origin["provider"] == "signal"
    assert origin["chat_id"] == "aci-user"
    assert notes_text =~ "Meeting notes: Roadmap Sync"
    assert notes_text =~ "- Ship mobile and Signal support"
    refute notes_text =~ "###"
    refute notes_text =~ "**"
  end

  test "personal_bot_enabled? reflects workspace opt-in and leave works without meeting_id past 25 historical meetings",
       %{workspace: workspace, conversation_id: conversation_id, router_id: router_id} do
    group_id = workspace["default_group_id"]
    tenant_id = workspace["salix_tenant_id"]
    assert AgentMeeting.personal_bot_enabled?(group_id) == true

    SystemsRuntime.put_env(
      :salix_meet,
      :agent_meeting_test_personal_settings,
      {:ok, %{"enabled" => false}}
    )

    assert AgentMeeting.personal_bot_enabled?(group_id) == false

    SystemsRuntime.put_env(
      :salix_meet,
      :agent_meeting_test_personal_settings,
      {:ok, %{"enabled" => true}}
    )

    now = SystemsClock.system_time(:second)

    for idx <- 1..28 do
      {:ok, _, _} =
        SalixMeet.Store.create_once("mtg-am-hist-#{idx}",
          state: %{
            "tenant_id" => tenant_id,
            "group_id" => group_id,
            "provider" => "comma",
            "meet_url" => "https://meet.google.com/old-meet-url",
            "title" => "Old #{idx}",
            "status" => "done",
            "start_at" => now - 3600 + idx,
            "updated_at" => now - 3600 + idx
          }
        )
    end

    SalixStore.Repo.query!(
      "UPDATE meeting_group_projections SET inserted_at = NOW() - INTERVAL '1 hour' WHERE group_id = $1 AND meeting_id LIKE 'mtg-am-hist-%'",
      [group_id]
    )

    message_id = append_user_message(group_id, "usr_sender", "en")
    context = router_context(group_id, router_id, conversation_id, message_id)

    assert {:ok, %{"meeting_id" => active_id}} = AgentMeeting.join(group_id, %{}, context)

    # Leaving without specifying meeting_id finds the single active meeting despite >25 history rows.
    assert {:ok, %{"meeting_id" => ^active_id, "status" => "cancelled"}} =
             AgentMeeting.leave(group_id, %{}, context)
  end

  test "meeting.leave is accepted from a Meeting Task conversation",
       %{workspace: workspace, conversation_id: conversation_id, router_id: router_id} do
    group_id = workspace["default_group_id"]
    tenant_id = workspace["salix_tenant_id"]
    worker_id = Ids.new_agent_id(group_id)

    SalixAgent.TestSupport.create_control_agent!(worker_id, %{
      "tenant_id" => tenant_id,
      "group_id" => group_id,
      "name" => "Worker",
      "role" => "worker"
    })

    join_msg = append_user_message(group_id, "usr_sender", "en")
    join_ctx = router_context(group_id, router_id, conversation_id, join_msg)
    assert {:ok, %{"meeting_id" => meeting_id}} = AgentMeeting.join(group_id, %{}, join_ctx)

    task_attrs = %{
      "client_request_id" => "cloud-meeting-test:#{meeting_id}",
      "title" => "Google Meet",
      "content" => "Cloud meeting recording",
      "owner_user_id" => "usr_sender",
      "conversation_metadata" => %{"cloud_meeting" => %{"meeting_id" => meeting_id}},
      "schedule" => %{"schedule_id" => nil, "command" => "Cloud meeting recording"},
      "initial_message_attrs" => %{
        "actor_type" => "agent",
        "agent_id" => router_id,
        "content" => "Joining meeting…",
        "client_request_id" => "cloud-meeting-test:#{meeting_id}:entry",
        "metadata" => %{"message_type" => "meeting_context"}
      }
    }

    {:ok, task_id} =
      SalixIM.ConversationServer.reserve_task_conversation_id(
        group_id,
        router_id,
        worker_id,
        task_attrs
      )

    {:ok, _created} =
      SalixIM.TaskConversationInput.create_with_id(
        group_id,
        task_id,
        router_id,
        worker_id,
        task_attrs,
        initial_delivery: :context
      )

    {:ok, %{"message_id" => task_msg_id}} =
      SalixIM.ConversationServer.append_group_conversation_message(group_id, task_id, %{
        "client_request_id" => "leave-from-task-1",
        "actor_type" => "user",
        "user_id" => "usr_sender",
        "content" => "leave this meeting"
      })

    task_ctx = %{
      "agent_id" => router_id,
      "group_id" => group_id,
      "role" => "router",
      "acting" =>
        SalixStore.ActingPerson.encode(
          {:person,
           %{
             "provider" => "internal",
             "agent_group_id" => group_id,
             "conversation_id" => task_id,
             "conversation_kind" => "agent_task",
             "message_id" => task_msg_id,
             "source_actor_type" => "user"
           }, nil}
        )
    }

    assert {:ok, %{"meeting_id" => ^meeting_id, "status" => "cancelled"}} =
             AgentMeeting.leave(group_id, %{}, task_ctx)
  end

  defp seed_active_connect!(tenant_id, group_id, connect_id, provider) do
    {:ok, _} =
      CasRecord.create(Keys.ctl_im_connect(group_id, connect_id), %{
        "connect_id" => connect_id,
        "tenant_id" => tenant_id,
        "group_id" => group_id,
        "provider" => provider,
        "status" => "connected",
        "created_at" => SystemsClock.system_time(:second)
      })
  end

  defp router_context(group_id, router_id, conversation_id, message_id) do
    %{
      "agent_id" => router_id,
      "group_id" => group_id,
      "role" => "router",
      "acting" =>
        SalixStore.ActingPerson.encode(
          {:person,
           %{
             "provider" => "internal",
             "agent_group_id" => group_id,
             "conversation_id" => conversation_id,
             "conversation_kind" => "user_chat",
             "message_id" => message_id,
             "source_actor_type" => "user"
           }, nil}
        )
    }
  end

  defp append_user_message(group_id, user_id, locale) do
    {:ok, result} =
      RouterConversationInput.append_user_message(group_id, %{
        "client_request_id" => "meet-#{SystemsRuntime.Proc.unique_integer([:positive])}",
        "actor_type" => "user",
        "user_id" => user_id,
        "metadata" => %{"locale" => locale},
        "content" => "please join https://meet.google.com/abc-defg-hij"
      })

    result["message_id"]
  end
end
