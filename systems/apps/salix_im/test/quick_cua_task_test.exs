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

  test "dispatch creates a visible silent-Router Task with structured metadata, default CUA model, fail-closed caller_user_id, and safe 3-way error classification",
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

    # 2. Normal dispatch creates a visible silent-Router Task locked to terra_choice with 0 Jev routing.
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

    assert title == "Reply to Bob on Slack"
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

    assert :ok == QuickCuaTask.cancel(group_id, orphan_active_id)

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

    settle_receive(
      {:call_notified, :note, %{"delegation_id" => "cmd_9", "text" => "Step 1 working..."}}
    )

    settle_receive(
      {:call_notified, :complete,
       %{"delegation_id" => "cmd_9", "task_id" => ^async_id, "text" => "Step 1 working..."}}
    )

    settle_refute_receive({:call_notified, :complete, %{"delegation_id" => "cmd_9"}}, 40)

    # Missing/ended call silently returns :ok without crashing or blocking.
    assert :ok ==
             Provider.Voice.notify_call("call_missing", "con_live", group_id, :complete, %{
               "text" => "Hi"
             })
  end

  test "TaskWorkerWatch treats worker_task_failure on direct QCC Tasks as failure and resumes review on later reply" do
    ids = %{
      worker_participant_id: "part_w",
      worker_agent_id: "agt_w",
      primary?: true,
      quick_cua?: true
    }

    # Progress (seq 2) then worker_task_failure (seq 3) -> {:notify, 1, "worker_task_failure"} (NOT :review).
    messages = [
      %{"seq" => 1, "actor_type" => "agent", "agent_id" => "agt_r", "content" => "Run CUA"},
      %{
        "seq" => 2,
        "actor_type" => "agent",
        "participant_id" => "part_w",
        "agent_id" => "agt_w",
        "content" => "Opening app..."
      },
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
             TaskWorkerWatch.decide(messages, ids, :error, "model_unavailable", "v1")

    # A later valid Worker reply (seq 4 > 3) after the failure report enters :review.
    recovered =
      messages ++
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
