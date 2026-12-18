defmodule SalixIM.QuickCuaTaskTest do
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.SalixIM"]

  alias SalixIM.{
    ConversationActor,
    ConversationParticipantProjection,
    ConversationServer,
    Conversations,
    Provider,
    QuickCuaTask,
    TaskConversationInput,
    TaskWorkerWatch
  }

  alias SalixStore.{CasRecord, Ids, Keys, S3}

  defmodule FakeTaskCreate do
    @moduledoc false
    @behaviour SalixIM.Ports.TaskCreate

    def set_owner(pid), do: SystemsRuntime.PersistentTerm.put({__MODULE__, :owner}, pid)
    def set_worker(id), do: SystemsRuntime.PersistentTerm.put({__MODULE__, :worker}, id)
    def set_mode(mode), do: SystemsRuntime.PersistentTerm.put({__MODULE__, :mode}, mode)

    def set_voice_cua_model(model),
      do: SystemsRuntime.PersistentTerm.put({__MODULE__, :voice_cua_model}, model)

    def set_platform_routing(policy),
      do: SystemsRuntime.PersistentTerm.put({__MODULE__, :platform_routing}, policy)

    def reset do
      for key <- [:owner, :worker, :mode, :voice_cua_model, :platform_routing] do
        SystemsRuntime.PersistentTerm.erase({__MODULE__, key})
      end
    end

    @impl true
    def release_quick_cua(agent, session) do
      case SystemsRuntime.PersistentTerm.get({__MODULE__, :owner}, nil) do
        nil -> :ok
        owner -> SystemsRuntime.Proc.send(owner, {:release_quick_cua, agent, session})
      end

      SalixAgent.InternalSessionActor.release_quick_cua(agent, session)
    end

    @impl true
    def task_worker(_scope) do
      case SystemsRuntime.PersistentTerm.get({__MODULE__, :worker}, nil) do
        id when is_binary(id) -> {:ok, id}
        _ -> {:error, :task_worker_required}
      end
    end

    @impl true
    def create_task_conversation(group_id, delegator_agent_id, target_agent_id, attrs) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.PersistentTerm.get({__MODULE__, :owner}),
        {:task_create, group_id, delegator_agent_id, target_agent_id, attrs}
      )

      case SystemsRuntime.PersistentTerm.get({__MODULE__, :mode}, :ok) do
        :commit_then_error ->
          {:ok, _} = do_create(group_id, delegator_agent_id, target_agent_id, attrs)
          {:error, :timeout}

        :reserve_then_error ->
          {:ok, _cid, _attrs} =
            ConversationServer.reserve_task_conversation(
              group_id,
              delegator_agent_id,
              target_agent_id,
              attrs
            )

          {:error, :storage_unavailable}

        :ok ->
          do_create(group_id, delegator_agent_id, target_agent_id, attrs)
      end
    end

    defp do_create(group_id, delegator_agent_id, target_agent_id, attrs) do
      with {:ok, conversation_id, attrs} <-
             ConversationServer.reserve_task_conversation(
               group_id,
               delegator_agent_id,
               target_agent_id,
               attrs
             ) do
        initial_message = %{
          "kind" => "message",
          "actor_type" => "agent",
          "agent_id" => delegator_agent_id,
          "content" => attrs["content"]
        }

        TaskConversationInput.create_with_id(
          group_id,
          conversation_id,
          delegator_agent_id,
          target_agent_id,
          attrs
          |> Map.put("schedule", %{
            "schedule_id" => nil,
            "command" => String.trim(attrs["content"])
          })
          |> Map.put("initial_message_attrs", initial_message)
        )
      end
    end

    @impl true
    def session_model(_scope, choice), do: {:ok, choice}

    @impl true
    def voice_cua_task_model(_scope),
      do: {:ok, SystemsRuntime.PersistentTerm.get({__MODULE__, :voice_cua_model}, nil)}

    @impl true
    def platform_routing,
      do: SystemsRuntime.PersistentTerm.get({__MODULE__, :platform_routing}, nil)

    @impl true
    def select_model(_context, _policy, _content) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.PersistentTerm.get({__MODULE__, :owner}),
        :select_model_called
      )

      {:ok, %{"kind" => "platform", "tier" => "worker", "model" => "gpt-6-sol"}, %{}}
    end
  end

  defmodule FakeCallActor do
    use GenServer

    def start_link(opts) do
      GenServer.start_link(__MODULE__, opts)
    end

    @impl true
    def init(%{call_id: call_id, owner: owner}) do
      :pg.join(Provider.Voice.pg_scope(), {:call, call_id}, self())
      {:ok, %{owner: owner}}
    end

    @impl true
    def handle_cast({:voice_provider_notify, op, request}, state) do
      send(state.owner, {:call_notified, op, request})
      {:noreply, state}
    end

    @impl true
    def handle_call({:voice_provider, op, request}, _from, state) do
      send(state.owner, {:call_provider_called, op, request})

      {:reply, {:ok, %{"ok" => true, "presented" => "desktop_card", "delivery_id" => "vf_1"}},
       state}
    end
  end

  setup do
    previous_mod = SystemsRuntime.fetch_env(:salix_im, :task_create_mod)
    if SystemsRuntime.Proc.whereis(S3.Fake), do: S3.Fake.reset(), else: start_supervised!(S3.Fake)

    if is_nil(Process.whereis(Provider.Voice.pg_scope())) do
      start_supervised!(%{
        id: Provider.Voice.pg_scope(),
        start: {:pg, :start_link, [Provider.Voice.pg_scope()]}
      })
    end

    SystemsRuntime.put_env(:salix_im, :task_create_mod, FakeTaskCreate)
    FakeTaskCreate.set_owner(SystemsRuntime.Proc.self())
    FakeTaskCreate.set_mode(:ok)

    on_exit(fn ->
      FakeTaskCreate.reset()
      SalixAgent.TestSupport.stop_all_agents()

      case previous_mod do
        {:ok, mod} -> SystemsRuntime.put_env(:salix_im, :task_create_mod, mod)
        :error -> SystemsRuntime.delete_env(:salix_im, :task_create_mod)
      end
    end)

    router_id = SalixAgent.TestSupport.new_agent_id()
    router = SalixAgent.TestSupport.create_control_agent!(router_id, %{role: "router"})
    group_id = router["group_id"]
    tenant_id = router["tenant_id"]

    worker_id = Ids.new_agent_id(group_id)
    FakeTaskCreate.set_worker(worker_id)

    _worker =
      SalixAgent.TestSupport.create_control_agent!(worker_id, %{
        role: "worker",
        group_id: group_id,
        tenant_id: tenant_id
      })

    {:ok, _} =
      CasRecord.update(Keys.ctl_group(group_id), fn g ->
        g
        |> Map.put("router_agent_id", router_id)
        |> Map.put("task_agent_id", worker_id)
      end)

    {:ok, tenant_id: tenant_id, group_id: group_id, router_id: router_id, worker_id: worker_id}
  end

  test "dispatch creates a silent-Router Task with structured metadata, default CUA model, fail-closed caller_user_id, and safe 3-way error classification",
       %{
         group_id: group_id,
         router_id: router_id,
         worker_id: worker_id
       } do
    terra_choice = %{
      "kind" => "platform",
      "tier" => "worker",
      "model" => "gpt-6.1-terra",
      "reasoning_effort" => "low"
    }

    FakeTaskCreate.set_voice_cua_model(terra_choice)

    FakeTaskCreate.set_platform_routing(%{
      "mode" => "routes",
      "routes" => [%{"id" => "r1", "label" => "General", "model" => "gpt-6-sol"}]
    })

    # 1. Missing or blank caller_user_id is a definite pre-create refusal -> {:fallback, ...}.
    assert {:fallback, :invalid_quick_cua_task} =
             QuickCuaTask.dispatch(group_id, router_id, %{
               "device_id" => "dev_mac",
               "call_id" => "call_1",
               "connect_id" => "con_1",
               "delegation_id" => "cmd_no_caller",
               "text" => "Reply to Bob on Slack"
             })

    assert {:fallback, :invalid_quick_cua_task} =
             QuickCuaTask.dispatch(group_id, router_id, %{
               "device_id" => "dev_mac",
               "call_id" => "call_1",
               "connect_id" => "con_1",
               "delegation_id" => "cmd_blank_caller",
               "text" => "Reply to Bob on Slack",
               "caller_user_id" => "   "
             })

    # 2. Normal dispatch creates a silent-Router Task locked to terra_choice with 0 Jev routing.
    assert {:ok, %{"task_id" => task_id, "task_title" => title}} =
             QuickCuaTask.dispatch(group_id, router_id, %{
               "device_id" => "dev_mac",
               "call_id" => "call_1",
               "connect_id" => "con_1",
               "delegation_id" => "cmd_1",
               "text" => "Reply to Bob on Slack",
               "active_app" => "Slack",
               "caller_user_id" => "usr_lin"
             })

    assert title == "Slack · Reply"
    assert_received {:task_create, ^group_id, ^router_id, ^worker_id, _create_attrs}
    refute_received :select_model_called

    {:ok, conversation} = Conversations.get_group_conversation_record(group_id, task_id)
    assert Conversations.quick_cua_task?(conversation)
    assert TaskWorkerWatch.self_reviewing?(conversation)
    assert conversation["metadata"]["quick_cua_direct"] == true
    assert conversation["metadata"]["voice_cua_mode"] == true
    assert conversation["metadata"]["computer_use"] == true
    assert conversation["metadata"]["voice_active_app"] == "Slack"
    assert conversation["metadata"]["voice_caller_user_id"] == "usr_lin"

    scope = SalixIM.ConversationPGStore.new(group_id, task_id)
    cluster = %{"cluster_key" => "run:2"}
    assert :ok = SalixIM.TaskFeed.sync!(scope, nil, conversation, nil)

    assert ^cluster =
             SalixIM.TaskFeed.backfill_messages!(scope, conversation, [%{"seq" => 1}], cluster)

    assert %{num_rows: 0} =
             SalixStore.Repo.query!(
               "SELECT 1 FROM salix_task_feed_entries WHERE group_id = $1 AND conversation_id = $2",
               [group_id, task_id]
             )

    {:ok, participants} = ConversationParticipantProjection.list_bounded(group_id, task_id)
    router_part = Enum.find(participants, &(&1["agent_id"] == router_id))
    assert router_part["notification_filter"] == %{"messages" => "none", "statuses" => "none"}

    worker_part = Enum.find(participants, &(&1["agent_id"] == worker_id))
    assert get_in(worker_part, ["payload", "session_model"]) == terra_choice

    # 3. Indeterminate error after Task actually committed recovers {:ok, ...} via lookup_task_create_request.
    FakeTaskCreate.set_mode(:commit_then_error)

    assert {:ok, %{"task_id" => recovered_id}} =
             QuickCuaTask.dispatch(group_id, router_id, %{
               "device_id" => "dev_mac",
               "call_id" => "call_1",
               "connect_id" => "con_1",
               "delegation_id" => "cmd_recovered",
               "text" => "Committed before timeout",
               "caller_user_id" => "usr_lin"
             })

    assert is_binary(recovered_id) and recovered_id != ""

    # 4. Indeterminate error with only a reservation returns {:error, ...} (NEVER {:fallback, ...}).
    FakeTaskCreate.set_mode(:reserve_then_error)

    assert {:error, :storage_unavailable} =
             QuickCuaTask.dispatch(group_id, router_id, %{
               "device_id" => "dev_mac",
               "call_id" => "call_1",
               "connect_id" => "con_1",
               "delegation_id" => "cmd_reserved_only",
               "text" => "Only reserved",
               "caller_user_id" => "usr_lin"
             })

    # 5. Group with explicit task_model_selection returns {:fallback, :explicit_model_required}
    #    BEFORE any reservation or task_create call.
    FakeTaskCreate.set_mode(:ok)

    {:ok, _} =
      CasRecord.update(Keys.ctl_group(group_id), fn g ->
        Map.put(g, "task_model_selection", %{
          "mode" => "explicit",
          "actions" => [%{"model" => "gpt-6-sol", "reasoning_effort" => "medium"}]
        })
      end)

    assert {:fallback, :explicit_model_required} =
             QuickCuaTask.dispatch(group_id, router_id, %{
               "device_id" => "dev_mac",
               "call_id" => "call_1",
               "connect_id" => "con_1",
               "delegation_id" => "cmd_explicit",
               "text" => "Needs explicit model",
               "caller_user_id" => "usr_lin"
             })

    refute_received {:task_create, ^group_id, _, _,
                     %{"client_request_id" => "qcc:con_1:call_1:cmd_explicit"}}
  end

  test "dispatch treats the previous app as a fallback when the user names an app",
       %{group_id: group_id, router_id: router_id} do
    for {id, text, app, title} <- [
          {"open_zh", "我让你打开 Arc", "monoid", "电脑 · 打开应用"},
          {"open_en", "open Arc", "monoid", "Desktop · Open"},
          {"reply", "回复消息", "Slack", "Slack · 回复消息"},
          {"missing", "open Arc", nil, "Desktop · Open"},
          {"blank", "open Arc", "  ", "Desktop · Open"}
        ] do
      attrs = %{
        "device_id" => "dev_mac",
        "call_id" => "call_target",
        "connect_id" => "con_target",
        "delegation_id" => id,
        "text" => text,
        "caller_user_id" => "usr_lin"
      }

      attrs = if app, do: Map.put(attrs, "active_app", app), else: attrs

      assert {:ok, %{"task_title" => ^title}} =
               QuickCuaTask.dispatch(group_id, router_id, attrs)

      assert_received {:task_create, ^group_id, ^router_id, _, %{"content" => content}}
      [header, ^text, _instructions] = String.split(content, "\n\n", parts: 3)
      [_, json] = String.split(header, ": ", parts: 2)
      context = Jason.decode!(json)

      if is_nil(app) or String.trim(app) == "" do
        refute Map.has_key?(context, "fallback")
      else
        assert get_in(context, ["fallback", "active_app"]) == app
      end
    end
  end

  test "cancel preserves the reviewed session for a follow-up and close completes the Task",
       %{group_id: group, router_id: router, worker_id: worker} do
    first = %{
      "device_id" => "mac",
      "call_id" => "call_multi",
      "connect_id" => "con_multi",
      "delegation_id" => "cmd_1",
      "caller_user_id" => "usr_lin",
      "text" => "Open calendar"
    }

    assert {:ok, %{"task_id" => task}} = QuickCuaTask.dispatch(group, router, first)

    session = fn ->
      {:ok, participants} = ConversationParticipantProjection.list_bounded(group, task)
      get_in(Enum.find(participants, &(&1["agent_id"] == worker)), ["payload", "session_id"])
    end

    assert "ses1_" <> _ = original_session = session.()
    {:ok, owner} = SalixIM.ConversationPlacement.ensure_started(group, task)
    {:ok, watch} = ConversationActor.task_worker_watch(owner)

    review = fn ->
      {:ok, record} = Conversations.get_group_conversation_record(group, task)
      test = self()

      :sys.replace_state(watch, fn state ->
        send(
          test,
          {:review, ConversationActor.child_result_ready(owner, record["message_tail_seq"])}
        )

        state
      end)

      assert_received {:review, {:ok, "ready_for_review"}}
    end

    review.()

    alias SalixAgent.DirectScreenComputerUse
    target = %{device_id: "mac", environment_id: "screen"}

    {:ok, _, token} =
      DirectScreenComputerUse.begin_call(worker, original_session, target, :activating)

    assert :ok = QuickCuaTask.cancel(group, task)

    assert {:ok, %{"status" => "ready_for_review"}} =
             Conversations.get_group_conversation_record(group, task)

    assert DirectScreenComputerUse.active?(worker, original_session, target)
    refute_received {:release_quick_cua, ^worker, ^original_session}

    next =
      Map.merge(first, %{
        "delegation_id" => "cmd_2",
        "turn_seq" => 2,
        "active_app" => "Calendar",
        "text" => "Tomorrow"
      })

    assert {:ok, %{"inserted" => true}} = QuickCuaTask.append_turn(group, task, router, next)
    assert {:ok, %{"inserted" => false}} = QuickCuaTask.append_turn(group, task, router, next)

    assert {:ok,
            %{
              "status" => "active",
              "metadata" => %{"voice_turn_seq" => 2, "voice_active_app" => "Calendar"}
            }} =
             Conversations.get_group_conversation_record(group, task)

    assert original_session == session.()
    assert DirectScreenComputerUse.active?(worker, original_session, target)
    refute_received {:release_quick_cua, ^worker, ^original_session}
    :ok = DirectScreenComputerUse.finish_call(token, :not_started)
    review.()

    assert_screen_release(worker, original_session, fn ->
      assert {:ok, "completed"} = QuickCuaTask.close(group, task)
    end)

    assert_received {:release_quick_cua, ^worker, ^original_session}
    assert {:error, :task_closed} = QuickCuaTask.append_turn(group, task, router, next)
  end

  defp assert_screen_release(agent, session, stop) do
    alias SalixAgent.DirectScreenComputerUse
    target = %{device_id: "mac", environment_id: "screen"}
    {:ok, _, token} = DirectScreenComputerUse.begin_call(agent, session, target, :activating)
    assert DirectScreenComputerUse.active?(agent, session, target)
    stop.()
    refute DirectScreenComputerUse.active?(agent, session, target)
    assert DirectScreenComputerUse.closing?(agent, session, target)
    :ok = DirectScreenComputerUse.finish_call(token, :not_started)
    refute DirectScreenComputerUse.session_tracked?(agent, session)
  end

  test "build_title produces bounded action-category titles without echoing spoken text",
       %{
         group_id: group_id,
         router_id: router_id
       } do
    # 1. English + active_app (Reply category, never echoes raw words)
    assert {:ok, %{"task_title" => en_title}} =
             QuickCuaTask.dispatch(group_id, router_id, %{
               "device_id" => "dev_mac",
               "call_id" => "call_titles",
               "connect_id" => "con_titles",
               "delegation_id" => "cmd_title_en",
               "text" => "Reply to Bob on Slack about Friday dinner",
               "active_app" => "Slack",
               "caller_user_id" => "usr_lin"
             })

    assert en_title == "Slack · Reply"
    refute String.contains?(en_title, "Bob")
    refute String.contains?(en_title, "Friday")

    # 2. Chinese + no active_app (Check category)
    zh_check = "帮我打开日历查一下明天的日程"

    assert {:ok, %{"task_title" => zh_title}} =
             QuickCuaTask.dispatch(group_id, router_id, %{
               "device_id" => "dev_mac",
               "call_id" => "call_titles",
               "connect_id" => "con_titles",
               "delegation_id" => "cmd_title_zh",
               "text" => zh_check,
               "caller_user_id" => "usr_lin"
             })

    assert zh_title == "电脑 · 查看内容"
    refute String.contains?(zh_title, "日历")
    refute String.contains?(zh_title, "明天")

    # 3. 84-grapheme long Chinese (with active_app and without active_app)
    long_zh =
      "帮我把桌面上名字叫年度采购合同终稿的那份文件整理成三段简明摘要然后打开邮箱新建一封草稿粘贴进去并且检查一下附件里有没有漏掉报价单和盖章扫描页最后保存草稿不要直接发给对方"

    assert String.length(long_zh) == 84

    assert {:ok, %{"task_title" => long_zh_app_title}} =
             QuickCuaTask.dispatch(group_id, router_id, %{
               "device_id" => "dev_mac",
               "call_id" => "call_titles",
               "connect_id" => "con_titles",
               "delegation_id" => "cmd_title_long_zh_app",
               "text" => long_zh,
               "active_app" => "Safari",
               "caller_user_id" => "usr_lin"
             })

    assert long_zh_app_title == "Safari · 查看内容"
    refute String.contains?(long_zh_app_title, "年度采购合同")

    # 3b. Keyword precision: "Check the email" -> Check, negated send + draft -> Edit
    assert {:ok, %{"task_title" => check_email_title}} =
             QuickCuaTask.dispatch(group_id, router_id, %{
               "device_id" => "dev_mac",
               "call_id" => "call_titles",
               "connect_id" => "con_titles",
               "delegation_id" => "cmd_title_check_email",
               "text" => "Check the email",
               "caller_user_id" => "usr_lin"
             })

    assert check_email_title == "Desktop · Check"

    assert {:ok, %{"task_title" => negated_draft_title}} =
             QuickCuaTask.dispatch(group_id, router_id, %{
               "device_id" => "dev_mac",
               "call_id" => "call_titles",
               "connect_id" => "con_titles",
               "delegation_id" => "cmd_title_negated_draft",
               "text" => "不要发送，只写一封草稿",
               "caller_user_id" => "usr_lin"
             })

    assert negated_draft_title == "电脑 · 编辑内容"

    # 4. Unknown intent fallback (with and without active_app, EN & CJK)
    assert {:ok, %{"task_title" => fallback_zh}} =
             QuickCuaTask.dispatch(group_id, router_id, %{
               "device_id" => "dev_mac",
               "call_id" => "call_titles",
               "connect_id" => "con_titles",
               "delegation_id" => "cmd_title_fallback_zh",
               "text" => "把桌面上乱七八糟的文件归拢一下",
               "caller_user_id" => "usr_lin"
             })

    assert fallback_zh == "电脑操控"

    assert {:ok, %{"task_title" => fallback_en}} =
             QuickCuaTask.dispatch(group_id, router_id, %{
               "device_id" => "dev_mac",
               "call_id" => "call_titles",
               "connect_id" => "con_titles",
               "delegation_id" => "cmd_title_fallback_en",
               "text" => "Tidy up those windows neatly",
               "caller_user_id" => "usr_lin"
             })

    assert fallback_en == "Desktop Control"

    # 5. Overlong 60-grapheme active_app is bounded to 24 graphemes so action label stays intact
    long_app = String.duplicate("VeryLongAppName", 4)
    assert String.length(long_app) == 60

    assert {:ok, %{"task_title" => long_app_title}} =
             QuickCuaTask.dispatch(group_id, router_id, %{
               "device_id" => "dev_mac",
               "call_id" => "call_titles",
               "connect_id" => "con_titles",
               "delegation_id" => "cmd_title_long_app",
               "text" => "Tidy up those windows neatly",
               "active_app" => long_app,
               "caller_user_id" => "usr_lin"
             })

    assert long_app_title == "#{String.slice(long_app, 0, 23)}… · Control"
    assert String.ends_with?(long_app_title, " · Control")
    refute String.contains?(long_app_title, "Tidy")
  end

  test "settle (:complete/:fail/:cancelled), atomic cancel/stopped fences, and non-blocking ConversationActor queue",
       %{
         group_id: group_id,
         router_id: router_id,
         worker_id: worker_id
       } do
    call_id = "call_live_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    fake_call = start_supervised!({FakeCallActor, %{call_id: call_id, owner: self()}})

    assert {:ok, %{"task_id" => task_id}} =
             QuickCuaTask.dispatch(group_id, router_id, %{
               "device_id" => "dev_mac",
               "call_id" => call_id,
               "connect_id" => "con_live",
               "delegation_id" => "cmd_7",
               "text" => "Open Calendar",
               "caller_user_id" => "usr_lin"
             })

    {:ok, conversation} = Conversations.get_group_conversation_record(group_id, task_id)

    {:ok, owner_pid} = SalixIM.ConversationPlacement.ensure_started(group_id, task_id)
    {:ok, watch_pid} = ConversationActor.task_worker_watch(owner_pid)

    run_as_watch = fn reason, tail ->
      test_pid = self()

      :sys.replace_state(watch_pid, fn watch_state ->
        send(
          test_pid,
          {:watch_stopped, QuickCuaTask.stopped(owner_pid, conversation, reason, tail)}
        )

        watch_state
      end)

      assert_received {:watch_stopped, result}
      result
    end

    # 1. Stale tail_seq on stopped/4 returns :error so TaskWorkerWatch retries with fresh state
    #    instead of marking acted or overwriting the active Task.
    assert :error == run_as_watch.("worker_crashed", 999)
    refute_received {:call_notified, :fail, _}

    # 2. Recoverable stall does nothing.
    assert :unchanged == run_as_watch.("cannot_start", conversation["message_tail_seq"])

    # 3. Matching tail_seq on non-recoverable stall fails Task atomically and pushes :fail once via async queue.
    assert :ok == run_as_watch.("worker_crashed", conversation["message_tail_seq"])

    settle_receive({:call_notified, :fail, %{"delegation_id" => "cmd_7", "task_id" => ^task_id}})
    settle_refute_receive({:call_notified, :fail, _}, 40)

    {:ok, failed_conv} = Conversations.get_group_conversation_record(group_id, task_id)
    assert failed_conv["status"] == "failed"

    # 4. Atomic cancel/2 does NOT overwrite an already-failed/completed Task and sends no announcement.
    {:ok, msgs_before_terminal_cancel} =
      Conversations.list_group_conversation_messages(group_id, task_id)

    assert :ok == QuickCuaTask.cancel(group_id, task_id)
    {:ok, still_failed} = Conversations.get_group_conversation_record(group_id, task_id)
    assert still_failed["status"] == "failed"

    {:ok, msgs_after_terminal_cancel} =
      Conversations.list_group_conversation_messages(group_id, task_id)

    assert length(msgs_after_terminal_cancel) == length(msgs_before_terminal_cancel)

    # 4b. Atomic cancel/2 on an ACTIVE Task transitions to cancelled AND announces cancellation to the Worker.
    assert {:ok, %{"task_id" => orphan_active_id}} =
             QuickCuaTask.dispatch(group_id, router_id, %{
               "device_id" => "dev_mac",
               "call_id" => call_id,
               "connect_id" => "con_live",
               "delegation_id" => "cmd_7b",
               "text" => "Active orphan",
               "caller_user_id" => "usr_lin"
             })

    {:ok, participants} =
      ConversationParticipantProjection.list_bounded(group_id, orphan_active_id)

    worker = Enum.find(participants, &(&1["agent_id"] == worker_id))

    assert_screen_release(worker_id, worker["payload"]["session_id"], fn ->
      assert :ok == QuickCuaTask.cancel(group_id, orphan_active_id)
    end)

    {:ok, cancelled_orphan} =
      Conversations.get_group_conversation_record(group_id, orphan_active_id)

    assert cancelled_orphan["status"] == "cancelled"

    {:ok, orphan_msgs} =
      Conversations.list_group_conversation_messages(group_id, orphan_active_id)

    assert Enum.any?(orphan_msgs, &(get_in(&1, ["metadata", "message_type"]) == "task_cancelled"))

    settle_receive(
      {:call_notified, :cancelled, %{"delegation_id" => "cmd_7b", "task_id" => ^orphan_active_id}}
    )

    # 5. Manual Task-page cancellation (ConversationServer.set_task_status) notifies :cancelled.
    assert {:ok, %{"task_id" => cancel_id}} =
             QuickCuaTask.dispatch(group_id, router_id, %{
               "device_id" => "dev_mac",
               "call_id" => call_id,
               "connect_id" => "con_live",
               "delegation_id" => "cmd_8",
               "text" => "Cancel via status",
               "caller_user_id" => "usr_lin"
             })

    {:ok, active_conv} = Conversations.get_group_conversation_record(group_id, cancel_id)

    assert {:ok, %{"status" => "cancelled"}} =
             ConversationServer.set_task_status(
               group_id,
               cancel_id,
               "cancelled",
               active_conv["updated_at"],
               "usr_lin"
             )

    settle_receive(
      {:call_notified, :cancelled, %{"delegation_id" => "cmd_8", "task_id" => ^cancel_id}}
    )

    # 6. Non-blocking cast: suspending CallActor does NOT block ConversationActor message append
    #    or status publish, and BEAM preserves strict FIFO ordering (:note before :complete) once resumed.
    assert {:ok, %{"task_id" => async_id}} =
             QuickCuaTask.dispatch(group_id, router_id, %{
               "device_id" => "dev_mac",
               "call_id" => call_id,
               "connect_id" => "con_live",
               "delegation_id" => "cmd_9",
               "text" => "Non-blocking test",
               "caller_user_id" => "usr_lin"
             })

    {:ok, async_owner} = SalixIM.ConversationPlacement.ensure_started(group_id, async_id)
    :ok = SystemsRuntime.Server.suspend(fake_call)

    on_exit(fn ->
      if Process.alive?(fake_call), do: :sys.resume(fake_call)
    end)

    assert {:ok, _} =
             ConversationServer.append_group_conversation_message(group_id, async_id, %{
               "actor_type" => "agent",
               "agent_id" => worker_id,
               "content" => "Step 1 working..."
             })

    assert {:ok, async_conv} = Conversations.get_group_conversation_record(group_id, async_id)

    assert {:ok, _} =
             ConversationServer.set_task_status(
               group_id,
               async_id,
               "completed",
               async_conv["updated_at"],
               "usr_lin"
             )

    assert Process.alive?(async_owner)
    refute_received {:call_notified, _, %{"delegation_id" => "cmd_9"}}

    :ok = SystemsRuntime.Server.resume(fake_call)

    received =
      for _ <- 1..2 do
        settle_receive({:call_notified, op, %{"delegation_id" => "cmd_9"} = req})
        {op, req["text"], req["task_id"]}
      end

    assert received == [
             {:note, "Step 1 working...", async_id},
             {:complete, "Step 1 working...", async_id}
           ]

    settle_refute_receive({:call_notified, _, %{"delegation_id" => "cmd_9"}}, 40)

    # Missing/ended call silently returns :ok without crashing or blocking.
    assert :ok ==
             Provider.Voice.notify_call("call_missing", "con_live", group_id, :complete, %{
               "text" => "Hi"
             })
  end

  test "direct QCC Worker can call voice.present_file only for its own bound call and device", %{
    tenant_id: tenant_id,
    group_id: group_id,
    router_id: router_id,
    worker_id: worker_id
  } do
    {:ok, connect} = SalixIM.ProviderConnects.ensure_voice_im_connect(tenant_id, group_id)
    connect_id = connect["connect_id"]
    call_id = "call_present_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    _fake_call = start_supervised!({FakeCallActor, %{call_id: call_id, owner: self()}})

    assert {:ok, %{"task_id" => qcc_task_id}} =
             QuickCuaTask.dispatch(group_id, router_id, %{
               "device_id" => "dev_mac_bound",
               "call_id" => call_id,
               "connect_id" => connect_id,
               "delegation_id" => "cmd_file_1",
               "text" => "Show me report.pdf",
               "caller_user_id" => "usr_lin"
             })

    assert {:ok, _} =
             QuickCuaTask.append_turn(group_id, qcc_task_id, router_id, %{
               "call_id" => call_id,
               "connect_id" => connect_id,
               "device_id" => "dev_mac_bound",
               "caller_user_id" => "usr_lin",
               "delegation_id" => "cmd_file_2",
               "turn_seq" => 2,
               "text" => "Show the report again"
             })

    qcc_origin = %{
      "provider" => "internal",
      "conversation_kind" => "agent_task",
      "agent_group_id" => group_id,
      "conversation_id" => qcc_task_id,
      "voice_caller_user_id" => "usr_lin"
    }

    present = fn origin, params ->
      Provider.call_api(worker_id, "voice", "voice.present_file", %{
        "connect_id" => connect_id,
        "tool_context" => %{"acting" => {:source, origin, "src_qcc_1"}},
        "params" => params
      })
    end

    # 0. Tool discovery catalog exposes ONLY voice.present_file and the bound voice connect to the active QCC Worker;
    #    ordinary Workers see neither voice connect nor voice manual.
    qcc_ctx = %{"acting" => {:source, qcc_origin, "src_qcc_1"}}
    assert {:ok, catalog} = Provider.discovery_catalog(worker_id, qcc_ctx)

    assert Enum.any?(
             catalog.connects,
             &(&1["provider"] == "voice" and &1["connect_id"] == connect_id)
           )

    assert Enum.map(catalog.manuals["voice"]["apis"], & &1["name"]) == ["voice.present_file"]

    # 1. Real SalixAgent.Tools.ImRouter dynamic call -> Provider -> Provider.Voice -> FakeCallActor succeeds
    #    both when optional call_id is omitted AND when explicit matching call_id is passed
    #    (even though internal/agent_task origin carries voice_caller_user_id).
    prev_im_mod = SystemsRuntime.fetch_env(:salix_agent, :im_provider_mod)
    SystemsRuntime.put_env(:salix_agent, :im_provider_mod, Provider)

    on_exit(fn ->
      case prev_im_mod do
        {:ok, mod} -> SystemsRuntime.put_env(:salix_agent, :im_provider_mod, mod)
        :error -> SystemsRuntime.delete_env(:salix_agent, :im_provider_mod)
      end
    end)

    {:ok, participants} = ConversationParticipantProjection.list_bounded(group_id, qcc_task_id)
    worker = Enum.find(participants, &(&1["agent_id"] == worker_id))

    source = %{
      group_id: group_id,
      conversation_id: qcc_task_id,
      participant_id: worker["participant_id"]
    }

    {:ok, binding} = SalixIM.ConversationSource.binding(worker_id, source)
    {:ok, messages} = Conversations.list_group_conversation_messages(group_id, qcc_task_id)
    {:ok, snapshot} = SalixAgent.RoundConfig.build_round_snapshot(worker_id)

    materialize = fn origins ->
      context = %{
        trusted_origins: origins,
        source_message_ids: Enum.map(origins, & &1["source_message_id"])
      }

      {:ok, round} =
        SalixAgent.RoundConfig.materialize_round_snapshot(worker_id, snapshot, context)

      round.session_config
    end

    origins =
      for message <- messages, message["agent_id"] == router_id do
        {:ok, entry} = SalixIM.ConversationSource.entry(binding, message)
        entry.payload.trusted_origin
      end

    [origin, latest] = origins
    refute Map.has_key?(origin, "quick_cua_closed")
    command = Enum.find(messages, &(&1["message_id"] == latest["message_id"]))
    review = Map.put(binding.conversation, "status", "ready_for_review")
    {:ok, reviewed} = SalixIM.ConversationSource.entry(%{binding | conversation: review}, command)
    refute Map.has_key?(reviewed.payload.trusted_origin, "quick_cua_closed")

    compact = materialize.([origin])
    ordinary = materialize.([Map.delete(origin, "voice_cua_mode")])
    batch = materialize.(origins)

    for id <- [qcc_task_id, connect_id, call_id, "dev_mac_bound"] do
      refute batch.system_prompt =~ id
    end

    assert compact.system_prompt == materialize.([latest]).system_prompt
    assert compact.system_prompt == batch.system_prompt
    assert SalixAgent.ToolDisclosure.callable?(batch, "im_api.voice.present_file")
    assert byte_size(compact.system_prompt) < div(byte_size(ordinary.system_prompt), 2)
    assert compact.tool_specs == ordinary.tool_specs
    assert Enum.map(compact.tool_specs, & &1["name"]) == ~w(call wait_for end_turn)

    for tool <-
          ~w(env.computer_use im_api.internal.send_message im_api.voice.present_file tool_call.get_result) do
      assert compact.system_prompt =~ tool
      assert SalixAgent.ToolDisclosure.callable?(compact, tool)
    end

    im_router_ctx = %{
      agent_id: worker_id,
      role: "worker",
      acting: SalixAgent.ToolCallProvenance.activation_acting(origins)
    }

    json_omitted =
      SalixAgent.Tools.ImRouter.call_dynamic_operation(
        "im_api.voice.present_file",
        %{
          "connect_id" => connect_id,
          "device_id" => "dev_mac_bound",
          "path" => "~/report.pdf",
          "label" => "report.pdf"
        },
        im_router_ctx
      )

    assert %{"presented" => "desktop_card", "call_id" => ^call_id, "ok" => true} =
             Jason.decode!(json_omitted)

    settle_receive({:call_provider_called, :present_file, req})
    assert req["caller_user_id"] == "usr_lin"
    assert req["device_id"] == "dev_mac_bound"
    assert req["path"] == "~/report.pdf"

    json_explicit =
      SalixAgent.Tools.ImRouter.call_dynamic_operation(
        "im_api.voice.present_file",
        %{
          "connect_id" => connect_id,
          "call_id" => call_id,
          "device_id" => "dev_mac_bound",
          "path" => "~/summary.pdf"
        },
        im_router_ctx
      )

    assert %{"presented" => "desktop_card", "call_id" => ^call_id, "ok" => true} =
             Jason.decode!(json_explicit)

    settle_receive({:call_provider_called, :present_file, %{"path" => "~/summary.pdf"}})

    # Non-present_file voice ops (e.g. voice.say) remain rejected for QCC Worker even via ImRouter.
    assert_raise RuntimeError, fn ->
      SalixAgent.Tools.ImRouter.call_dynamic_operation(
        "im_api.voice.say",
        %{"connect_id" => connect_id, "text" => "Not allowed"},
        im_router_ctx
      )
    end

    # 2. Wrong device_id is fail-closed rejected.
    assert {:error, _} =
             present.(qcc_origin, %{"device_id" => "dev_other", "path" => "~/report.pdf"})

    # 3. Wrong call_id is fail-closed rejected.
    assert {:error, _} =
             present.(qcc_origin, %{
               "call_id" => "call_other",
               "device_id" => "dev_mac_bound",
               "path" => "~/report.pdf"
             })

    # 4. Ordinary non-QCC Worker Task sees no voice connect/manual and is fail-closed rejected via IMRouter & Provider.
    {:ok, %{"conversation" => %{"conversation_id" => ordinary_task_id}}} =
      SalixIM.TaskPlacement.create_task_conversation(
        group_id,
        router_id,
        %{
          "title" => "Ordinary task",
          "content" => "Regular work",
          "runs_on" => %{"kind" => "salix"}
        },
        %{requester_user_id: "usr_lin"}
      )

    ordinary_origin = %{qcc_origin | "conversation_id" => ordinary_task_id}
    ordinary_ctx = %{"acting" => {:source, ordinary_origin, "src_ord_1"}}
    assert {:ok, ord_catalog} = Provider.discovery_catalog(worker_id, ordinary_ctx)
    refute Enum.any?(ord_catalog.connects, &(&1["provider"] == "voice"))
    refute Map.has_key?(ord_catalog.manuals, "voice")

    assert_raise RuntimeError, ~r/connect not found/i, fn ->
      SalixAgent.Tools.ImRouter.call_dynamic_operation(
        "im_api.voice.present_file",
        %{
          "connect_id" => connect_id,
          "call_id" => call_id,
          "device_id" => "dev_mac_bound",
          "path" => "~/report.pdf"
        },
        %{agent_id: worker_id, role: "worker", acting: {:source, ordinary_origin, "src_ord_1"}}
      )
    end

    assert {:error, _} =
             present.(ordinary_origin, %{
               "call_id" => call_id,
               "device_id" => "dev_mac_bound",
               "path" => "~/report.pdf"
             })

    assert :ok = QuickCuaTask.cancel(group_id, qcc_task_id)

    revoked = materialize.([origin])
    refute SalixAgent.ToolDisclosure.callable?(revoked, "im_api.voice.present_file")
    refute revoked.system_prompt =~ "im_api.voice.present_file"

    assert {:ok, %{"status" => "cancelled"} = cancelled} =
             Conversations.get_group_conversation_record(group_id, qcc_task_id)

    {:ok, entry} = SalixIM.ConversationSource.entry(%{binding | conversation: cancelled}, command)
    closing = entry.payload.trusted_origin

    assert %{"quick_cua_direct" => true, "voice_cua_mode" => true, "quick_cua_closed" => true} =
             closing

    assert revoked.system_prompt == materialize.([closing]).system_prompt
    assert byte_size(revoked.system_prompt) < div(byte_size(ordinary.system_prompt), 2)

    assert {:error, _} =
             present.(closing, %{"device_id" => "dev_mac_bound", "path" => "~/report.pdf"})

    settle_refute_receive({:call_provider_called, :present_file, _}, 30)
  end

  test "AgentDeliveryPayload projects voice_active_app into trusted_origin and Router model input",
       %{
         group_id: group_id,
         router_id: router_id
       } do
    {:ok, group} = SalixIM.GroupDirectory.get_group(group_id)
    {:ok, router_agent} = SalixIM.GroupDirectory.get_agent(router_id)

    metadata = %{
      "provider" => "voice",
      "connect_id" => "con_voice_1",
      "chat_id" => "vc_1",
      "from_user_id" => "key_1",
      "source_actor_type" => "provider_user",
      "voice_text_only" => true,
      "voice_cua_mode" => true,
      "voice_cua_device_id" => "dev_mac",
      "voice_active_app" => "Safari"
    }

    assert {:ok, delivery} =
             SalixIM.AgentDeliveryPayload.provider_router_delivery(
               group,
               router_agent,
               "Summarize current page",
               metadata,
               source_message_id: "im_provider:voice:con_voice_1:vc_1:cmd_1",
               trusted_source_text: "Summarize current page"
             )

    assert get_in(delivery, ["trusted_origin", "provider_context", "voice_active_app"]) ==
             "Safari"

    assert delivery["content"] =~ "voice_active_app=Safari"
  end

  test "TaskWorkerWatch blocking errors and failed settlement on direct QCC Tasks never misreport progress as success or error reason" do
    ids = %{
      worker_participant_id: "part_w",
      worker_agent_id: "agt_w",
      primary?: true,
      quick_cua?: true
    }

    progress_only = [
      %{"seq" => 1, "actor_type" => "agent", "agent_id" => "agt_r", "content" => "Run CUA"},
      %{
        "seq" => 2,
        "actor_type" => "agent",
        "participant_id" => "part_w",
        "agent_id" => "agt_w",
        "content" => "Opening app...",
        "created_at" => 1_700_000_000_002
      }
    ]

    # Progress (seq 2) then blocking error WITHOUT a persisted failure report -> {:notify, 1, issue} (NOT :review).
    for issue <- ~w(model_unavailable quota_exhausted insufficient_credits) do
      assert {:notify, 1, ^issue} =
               TaskWorkerWatch.decide(progress_only, ids, :error, issue, "v1")
    end

    # Failed settlement with only progress messages (no worker_task_failure) falls back to "Couldn't finish."
    call_id = "call_fail_summary_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    _fake_call = start_supervised!({FakeCallActor, %{call_id: call_id, owner: self()}})

    failed_conv = %{
      "kind" => "agent_task",
      "status" => "failed",
      "conversation_id" => "conv_fail_1",
      "agent_group_id" => "grp_1",
      "task_worker_agent_id" => "agt_w",
      "metadata" => %{
        "quick_cua_direct" => true,
        "voice_call_id" => call_id,
        "voice_connect_id" => "con_1",
        "voice_delegation_id" => "cmd_fail_1"
      }
    }

    assert :ok == QuickCuaTask.settle(failed_conv, fn -> {:ok, progress_only} end)

    settle_receive(
      {:call_notified, :fail, %{"delegation_id" => "cmd_fail_1", "text" => "Couldn't finish."}}
    )

    # Progress (seq 2) then worker_task_failure (seq 3) -> failure summary is extracted, and stopped without new reply notifies.
    with_failure_report =
      progress_only ++
        [
          %{
            "seq" => 3,
            "actor_type" => "agent",
            "participant_id" => "part_w",
            "agent_id" => "agt_w",
            "content" => "Model unavailable.",
            "metadata" => %{"worker_task_failure" => true}
          }
        ]

    assert {:notify, 1, "worker_task_failure"} ==
             TaskWorkerWatch.decide(with_failure_report, ids, :stopped, nil, "v1")

    assert :ok == QuickCuaTask.settle(failed_conv, fn -> {:ok, with_failure_report} end)

    settle_receive(
      {:call_notified, :fail, %{"delegation_id" => "cmd_fail_1", "text" => "Model unavailable."}}
    )

    # A stale failure report from an earlier turn (before a new delegation at seq 4) is NOT reused.
    stale_turn_failure =
      with_failure_report ++
        [
          %{
            "seq" => 4,
            "actor_type" => "agent",
            "agent_id" => "agt_r",
            "content" => "Retry CUA"
          },
          %{
            "seq" => 5,
            "actor_type" => "agent",
            "participant_id" => "part_w",
            "agent_id" => "agt_w",
            "content" => "Retrying step..."
          }
        ]

    assert :ok == QuickCuaTask.settle(failed_conv, fn -> {:ok, stale_turn_failure} end)

    settle_receive(
      {:call_notified, :fail, %{"delegation_id" => "cmd_fail_1", "text" => "Couldn't finish."}}
    )

    assert :ok ==
             QuickCuaTask.settle(%{failed_conv | "status" => "ready_for_review"}, fn ->
               {:ok, Enum.take(stale_turn_failure, 4)}
             end)

    settle_receive({:call_notified, :complete, %{"text" => "Done."}})

    # The first activation writes after the follow-up. Its source still belongs to the prior turn.
    next_turn = put_in(failed_conv, ["metadata", "voice_turn_epoch"], 4)

    late = %{
      "seq" => 6,
      "actor_type" => "agent",
      "agent_id" => "agt_w",
      "participant_id" => "part_w",
      "content" => "Old result",
      "metadata" => %{"task_request_source_seq" => 1}
    }

    messages = Enum.take(stale_turn_failure, 4) ++ [late]

    assert {:nudge, 4, _} =
             TaskWorkerWatch.decide(messages, Map.put(ids, :qcc_epoch, 4), :stopped, nil, "v2")

    assert :ok = QuickCuaTask.report_progress(%{next_turn | "status" => "active"}, late)

    assert :ok =
             QuickCuaTask.settle(%{next_turn | "status" => "ready_for_review"}, fn ->
               {:ok, messages}
             end)

    settle_receive({:call_notified, :complete, %{"text" => "Done."}})
    refute_received {:call_notified, :note, %{"text" => "Old result"}}

    # A later valid Worker reply (seq 4 > 3) after recovery enters :review on clean :stopped.
    recovered =
      with_failure_report ++
        [
          %{
            "seq" => 4,
            "actor_type" => "agent",
            "participant_id" => "part_w",
            "agent_id" => "agt_w",
            "content" => "Finished opening app.",
            "created_at" => 1_700_000_000_004
          }
        ]

    assert {:review, 1, 4, 1_700_000_000_004} ==
             TaskWorkerWatch.decide(recovered, ids, :stopped, nil, "v1")
  end
end
