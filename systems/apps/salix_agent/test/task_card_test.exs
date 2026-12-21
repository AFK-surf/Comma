defmodule SalixAgent.Tools.TaskCardTest do
  use SystemsClock.Case, async: false

  alias SalixAgent.ProviderReplyObligation
  alias SalixAgent.Tools.TaskCard

  @task_id "cnv1_2094348809374007296_2094348809378209001"
  @rollup_id "cnv1_2094348809374007296_2094348809378209000"

  defmodule FakeIM do
    @behaviour SalixAgent.Tools.ImRouter
    @response_key {__MODULE__, :response}
    @calls_key {__MODULE__, :calls}

    def set_response(response), do: SystemsRuntime.PersistentTerm.put(@response_key, response)

    def reset_calls, do: SystemsRuntime.PersistentTerm.put(@calls_key, :atomics.new(1, []))

    def call_count do
      case SystemsRuntime.PersistentTerm.get(@calls_key, nil) do
        nil -> 0
        ref -> :atomics.get(ref, 1)
      end
    end

    def clear do
      SystemsRuntime.PersistentTerm.erase(@response_key)
      SystemsRuntime.PersistentTerm.erase(@calls_key)
    end

    @impl true
    def list_connects(_agent_id) do
      {:ok,
       [
         %{"connect_id" => "slack-1", "provider" => "slack"},
         %{"connect_id" => "feishu-1", "provider" => "feishu"},
         %{"connect_id" => "lark-1", "provider" => "lark"}
       ]}
    end

    @impl true
    def provider_manual("slack") do
      {:ok,
       %{
         "provider" => "slack",
         "apis" => [
           %{
             "name" => "slack.post_task_card",
             "safety" => "write",
             "description" => "Publish one Slack Task card.",
             "required_params" => ["conversation_id", "channel", "thread_ts"],
             "parameters" => %{
               "conversation_id" => "task conversation",
               "channel" => "channel",
               "thread_ts" => "thread"
             }
           }
         ]
       }}
    end

    def provider_manual(provider) when provider in ["feishu", "lark"] do
      {:ok,
       %{
         "provider" => provider,
         "apis" => [
           %{
             "name" => "#{provider}.post_task_card",
             "safety" => "write",
             "description" => "Publish one #{provider} Task card.",
             "required_params" => ["conversation_id", "chat_id", "message_id"],
             "parameters" => %{
               "conversation_id" => "task conversation",
               "chat_id" => "chat",
               "message_id" => "message",
               "chat_type" => "group"
             }
           }
         ]
       }}
    end

    def provider_manual(_provider), do: {:error, :not_found}

    @impl true
    def call_api(_agent_id, _provider, _operation, _args) do
      if ref = SystemsRuntime.PersistentTerm.get(@calls_key, nil), do: :atomics.add(ref, 1, 1)
      SystemsRuntime.PersistentTerm.get(@response_key, {:error, "unexpected call"})
    end
  end

  setup do
    previous_im = SystemsRuntime.get_env(:salix_agent, :im_provider_mod)
    SystemsRuntime.put_env(:salix_agent, :im_provider_mod, FakeIM)
    FakeIM.reset_calls()

    on_exit(fn ->
      FakeIM.clear()

      if previous_im,
        do: SystemsRuntime.put_env(:salix_agent, :im_provider_mod, previous_im),
        else: SystemsRuntime.delete_env(:salix_agent, :im_provider_mod)
    end)

    :ok
  end

  defp base_result do
    %{"created" => true, "conversation_id" => @task_id, "conversation_kind" => "agent_task"}
  end

  defp base_ctx(origin, source_id \\ "src-1", extra \\ %{}) do
    ctx =
      %{
        agent_id: "agt1_router",
        session_id: "ses1_test",
        group_id: "grp1_test",
        role: "router",
        runtime_kind: :internal,
        tool_call_id: "call-1",
        tool_deadline_ms: SystemsClock.monotonic_time(:millisecond) + 60_000,
        acting: {:person, origin, source_id}
      }
      |> Map.merge(extra)
      |> SalixAgent.TestSupport.with_plugin_projection()

    Map.put(
      ctx,
      :tool_disclosure,
      SalixAgent.ToolDisclosure.materialize("router", :internal, ctx)
    )
  end

  defp slack_origin(provider_context, extra \\ %{}) do
    Map.merge(
      %{
        "provider" => "slack",
        "source_actor_type" => "provider_user",
        "agent_group_id" => "grp1_test",
        "source_message_id" => "src-1",
        "provider_context" => provider_context
      },
      extra
    )
  end

  test "successful auto-publish preserves backward-compatible delivery fields and target" do
    FakeIM.set_response(
      {:ok,
       %{
         "conversation_id" => @task_id,
         "task_id" => "comma_task_1",
         "delivery_status" => "queued",
         "rollup_conversation_id" => @rollup_id
       }}
    )

    origin =
      slack_origin(%{
        "connect_id" => "slack-1",
        "channel_id" => "C0TEST",
        "thread_ts" => "1787630100.000100"
      })

    result = TaskCard.after_create(base_result(), base_ctx(origin))
    card = result["task_card"]

    assert card["status"] == "queued"
    assert card["delivery_status"] == "queued"
    assert card["task_id"] == "comma_task_1"
    assert card["rollup_conversation_id"] == @rollup_id
    assert card["target"]["conversation_id"] == @task_id
    assert card["target"]["channel"] == "C0TEST"
    assert card["target"]["thread_ts"] == "1787630100.000100"
  end

  test "successful auto-publish handles delivered status and falls back from blank thread_ts to message_ts" do
    FakeIM.set_response(
      {:ok,
       %{
         "conversation_id" => @task_id,
         "task_id" => "comma_task_2",
         "delivery_status" => "delivered"
       }}
    )

    origin =
      slack_origin(%{
        "connect_id" => "slack-1",
        "channel_id" => "C0TEST",
        "thread_ts" => "   ",
        "message_ts" => "1787630200.000200"
      })

    result = TaskCard.after_create(base_result(), base_ctx(origin))
    card = result["task_card"]

    assert card["status"] == "delivered"
    assert card["delivery_status"] == "delivered"
    assert card["target"]["thread_ts"] == "1787630200.000200"
  end

  test "internal human with inherited parent task_reply_source does not auto-publish, while Worker report does" do
    FakeIM.set_response(
      {:ok,
       %{
         "conversation_id" => @task_id,
         "task_id" => "comma_task_parent",
         "delivery_status" => "queued"
       }}
    )

    inherited_slack_result =
      Map.put(base_result(), "task_reply_source", %{
        "provider" => "slack",
        "connect_id" => "slack-1",
        "channel" => "C0PARENT",
        "thread_ts" => "1787630300.000300"
      })

    inherited_feishu_result =
      Map.put(base_result(), "task_reply_source", %{
        "provider" => "feishu",
        "connect_id" => "feishu-1",
        "chat_id" => "oc_parent",
        "message_id" => "om_parent"
      })

    internal_user = %{
      "provider" => "internal",
      "source_actor_type" => "user",
      "agent_group_id" => "grp1_test",
      "source_message_id" => "src-1"
    }

    for inherited <- [inherited_slack_result, inherited_feishu_result] do
      res = TaskCard.after_create(inherited, base_ctx(internal_user))
      assert res["task_card"]["status"] == "not_auto_published"
      assert res["task_card"]["reason"] == "internal_person_source"
    end

    assert FakeIM.call_count() == 0

    worker_report = %{
      "provider" => "internal",
      "source_actor_type" => "agent",
      "agent_group_id" => "grp1_test",
      "source_message_id" => "src-1"
    }

    worker_res = TaskCard.after_create(inherited_slack_result, base_ctx(worker_report))
    assert worker_res["task_card"]["status"] == "queued"
    assert FakeIM.call_count() == 1
  end

  test "explicit statuses for own_work, slash command without thread coords, missing connect, and non-auto sources" do
    slack_human =
      slack_origin(%{
        "connect_id" => "slack-1",
        "channel_id" => "C0TEST",
        "thread_ts" => "1787630100.000100"
      })

    own = TaskCard.after_create(base_result(), base_ctx(slack_human), %{"own_work" => true})
    assert own["task_card"]["status"] == "not_applicable"
    assert own["task_card"]["reason"] == "own_work"

    slash_no_thread =
      slack_origin(%{
        "connect_id" => "slack-1",
        "channel_id" => "C0TEST",
        "event_type" => "slash_command"
      })

    slash = TaskCard.after_create(base_result(), base_ctx(slash_no_thread))
    assert slash["task_card"]["status"] == "manual_required"
    assert slash["task_card"]["reason"] == "missing_slack_thread_coordinates"
    assert slash["task_card"]["next_action"] =~ "First post a channel message"
    assert slash["task_card"]["next_action"] =~ "im_api.slack.post_task_card"

    non_slash_missing_coords =
      slack_origin(%{
        "connect_id" => "slack-1",
        "channel_id" => "C0TEST"
      })

    missing_coords = TaskCard.after_create(base_result(), base_ctx(non_slash_missing_coords))
    assert missing_coords["task_card"]["status"] == "manual_required"
    assert missing_coords["task_card"]["reason"] == "missing_slack_thread_coordinates"
    refute missing_coords["task_card"]["next_action"] =~ "First post a channel message"

    for extra_slash <- [%{}, %{"thread_ts" => "1787630100.000100"}] do
      slash_missing_channel =
        slack_origin(
          Map.merge(
            %{"connect_id" => "slack-1", "event_type" => "slash_command"},
            extra_slash
          )
        )

      res = TaskCard.after_create(base_result(), base_ctx(slash_missing_channel))
      assert res["task_card"]["status"] == "manual_required"
      assert res["task_card"]["reason"] == "missing_slack_thread_coordinates"
      refute res["task_card"]["next_action"] =~ "First post a channel message"
    end

    slash_candidates =
      ProviderReplyObligation.card_obligation_events("ses1_test", %{
        name: "im_api.internal.task.create",
        status: "completed",
        content: Jason.encode!(slash),
        args: %{"connect_id" => "internal", "content" => "Investigate"}
      })

    assert [%{"type" => "provider_card_obligation_added"}] = slash_candidates

    no_connect =
      slack_origin(%{
        "channel_id" => "C0TEST",
        "thread_ts" => "1787630100.000100"
      })

    missing_connect = TaskCard.after_create(base_result(), base_ctx(no_connect))
    assert missing_connect["task_card"]["status"] == "manual_required"
    assert missing_connect["task_card"]["reason"] == "missing_connect"

    feishu_missing_coords = %{
      "provider" => "feishu",
      "source_actor_type" => "provider_user",
      "agent_group_id" => "grp1_test",
      "source_message_id" => "src-1",
      "provider_context" => %{"connect_id" => "feishu-1", "chat_id" => "oc_1"}
    }

    feishu = TaskCard.after_create(base_result(), base_ctx(feishu_missing_coords))
    assert feishu["task_card"]["status"] == "not_auto_published"
    assert feishu["task_card"]["reason"] == "missing_source_coordinates"

    wechat = %{
      "provider" => "wechat",
      "source_actor_type" => "provider_user",
      "agent_group_id" => "grp1_test",
      "source_message_id" => "src-1",
      "provider_context" => %{"connect_id" => "wx-1"}
    }

    unsupported = TaskCard.after_create(base_result(), base_ctx(wechat))
    assert unsupported["task_card"]["status"] == "not_auto_published"
    assert unsupported["task_card"]["reason"] == "unsupported_provider"
  end

  test "automatic delivery failure returns explicit failed status with reason and keeps ACK card obligation for retry" do
    FakeIM.set_response({:error, "slack rate limited"})

    origin =
      slack_origin(%{
        "connect_id" => "slack-1",
        "channel_id" => "C0TEST",
        "thread_ts" => "1787630100.000100"
      })

    failed = TaskCard.after_create(base_result(), base_ctx(origin))
    assert failed["task_card"]["status"] == "failed"
    assert failed["task_card"]["reason"] == "provider_delivery_failed"
    assert is_binary(failed["task_card"]["next_action"])

    candidates =
      ProviderReplyObligation.card_obligation_events("ses1_test", %{
        name: "im_api.internal.task.create",
        status: "completed",
        content: Jason.encode!(failed),
        args: %{"connect_id" => "internal", "content" => "Investigate"}
      })

    assert [%{"type" => "provider_card_obligation_added"}] = candidates

    expired =
      TaskCard.after_create(
        base_result(),
        base_ctx(origin, "src-1", %{
          tool_deadline_ms: SystemsClock.monotonic_time(:millisecond)
        })
      )

    assert expired["task_card"]["status"] == "failed"
    assert expired["task_card"]["reason"] == "delivery_budget_exhausted"
  end
end
