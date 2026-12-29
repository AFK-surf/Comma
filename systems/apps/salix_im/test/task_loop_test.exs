defmodule SalixIM.TaskLoopTest do
  @moduledoc """
  A Loop Task's Task-side rules (`SalixIM.TaskLoop`), through the Task's
  Conversation owner with the Loop runtime replaced by
  `SalixIM.TestSupport.TaskLoops`: the request written as the Task's Loop,
  the Worker's guidance, wakes, a Loop's end completing its Task, and the
  Task's end ending its Loop. No client takes part.
  """
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle

  alias SalixIM.{ConversationServer, Conversations, TaskLoop}
  alias SalixIM.TestSupport.TaskLoops

  defmodule CaptureDelivery do
    @moduledoc false
    @behaviour SalixIM.Ports.AgentDelivery

    @impl true
    def notify_conversation(agent, source),
      do: SalixIM.TestSupport.ConversationDelivery.notify(__MODULE__, agent, source)

    @impl true
    def conversation_progress(_, _, participant),
      do: SalixStore.CasRecord.get("test/conversation-delivery/#{participant}")

    def deliver(agent_id, payload, _opts) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.PersistentTerm.get({__MODULE__, :test}),
        {:delivered, agent_id, payload}
      )

      {:ok, :created}
    end

    @impl true
    def get_session(_agent_id, _session_id, _opts), do: {:error, :not_implemented}

    @impl true
    def get_session_messages(_agent_id, _session_id), do: {:error, :not_implemented}
  end

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    SalixIM.TestSupport.Fleet.stop_all!()
    previous_s3 = SystemsRuntime.get_env(:salix_store, :s3_backend)
    previous_delivery = SystemsRuntime.get_env(:salix_im, :agent_delivery_mod)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, CaptureDelivery)
    SystemsRuntime.PersistentTerm.put({CaptureDelivery, :test}, SystemsRuntime.Proc.self())
    start_supervised!(SalixStore.S3.Fake)
    TaskLoops.install()

    on_exit(fn ->
      SalixIM.TestSupport.Fleet.stop_all!()
      SystemsRuntime.PersistentTerm.erase({CaptureDelivery, :test})
      restore(:salix_store, :s3_backend, previous_s3)
      restore(:salix_im, :agent_delivery_mod, previous_delivery)
    end)

    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = SalixStore.Ids.new_group_id(tenant_id)
    SalixAgent.TestSupport.create_control_group!(group_id, %{"name" => "Loop Tasks"})

    router =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        "name" => "Router",
        "role" => "router"
      })

    worker =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        "name" => "Worker",
        "role" => "worker"
      })

    {:ok, _group} =
      SalixStore.CasRecord.update(SalixStore.Keys.ctl_group(group_id), fn group ->
        Map.put(group, "router_agent_id", router["agent_id"])
      end)

    {:ok, group_id: group_id, router: router["agent_id"], worker: worker["agent_id"]}
  end

  defp restore(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore(app, key, value), do: SystemsRuntime.put_env(app, key, value)

  defp create_task(ctx, request_id, loop, preset \\ false) do
    content = "Check PR #12 for new review comments and summarize them."
    attrs = %{"content" => content, "client_request_id" => request_id}
    attrs = if loop, do: Map.put(attrs, "loop", loop), else: attrs

    attrs =
      if preset,
        do:
          Map.put(attrs, "conversation_metadata", %{
            "proactive_reflection" => %{"preset" => true, "cadence" => "2h"}
          }),
        else: attrs

    {:ok, id} =
      ConversationServer.reserve_task_conversation_id(ctx.group_id, ctx.router, ctx.worker, attrs)

    {:ok, _created} =
      SalixIM.TaskConversationInput.create_with_id(
        ctx.group_id,
        id,
        ctx.router,
        ctx.worker,
        attrs
        |> Map.put("schedule", %{"schedule_id" => nil, "command" => content})
        |> Map.put("initial_message_attrs", %{
          "kind" => "message",
          "actor_type" => "agent",
          "agent_id" => ctx.router,
          "content" => content,
          "metadata" => %{"message_type" => "task_command"},
          "client_request_id" => "delegate-" <> id
        }),
        initial_delivery: if(preset, do: :context, else: :command)
      )

    id
  end

  defp task(ctx, id) do
    {:ok, task} = Conversations.get_group_conversation(ctx.group_id, id)
    task
  end

  defp ended(ctx, id, reason, limits) do
    ConversationServer.task_loop_ended(
      ctx.group_id,
      id,
      %{"loop_id" => "lop_" <> id},
      Map.merge(%{"ended_reason" => reason}, limits)
    )
  end

  defp worker_session(ctx, id) do
    case Conversations.list_group_conversation_participants(ctx.group_id, id) do
      {:ok, %{"participants" => participants}} ->
        case Enum.find(participants, &(&1["agent_id"] == ctx.worker)) do
          nil -> "missing"
          worker -> worker["payload"]["session_id"]
        end

      _ ->
        "missing"
    end
  end

  defp wake(ctx, id, source, content) do
    loop = %{"agent_id" => ctx.worker, "session_id" => worker_session(ctx, id)}

    ConversationServer.task_loop_wake(
      ctx.group_id,
      id,
      loop,
      %{content: content},
      source
    )
  end

  defp text(%{"content" => content}),
    do: Enum.map_join(List.wrap(content), &if(is_map(&1), do: &1["text"], else: &1))

  defp loop_notices(ctx, id) do
    {:ok, messages} = Conversations.list_group_conversation_messages(ctx.group_id, id, limit: 50)

    {:ok, %{"participants" => participants}} =
      Conversations.list_group_conversation_participants(ctx.group_id, id)

    router = Enum.find(participants, &(&1["agent_id"] == ctx.router))["participant_id"]

    notices =
      Enum.filter(messages, &(get_in(&1, ["metadata", "message_type"]) == "task_loop"))

    assert Enum.all?(notices, &(&1["delivery_filter"]["participant_ids"] == [router]))
    notices
  end

  test "a cron cadence without a timezone takes the requester's" do
    request = %{"cadence" => %{"cron" => "0 9 * * 1-5"}}

    assert {:ok, %{"cadence" => %{"cron" => "0 9 * * 1-5", "timezone" => "Asia/Shanghai"}}} =
             TaskLoop.request(request, now: 0, timezone: "Asia/Shanghai")

    assert {:error, "loop.cadence.timezone is required with cron" <> _} =
             TaskLoop.request(request, now: 0, timezone: nil)
  end

  test "an events cadence is a label of 1 to 32 characters, counted in graphemes" do
    request = &TaskLoop.request(%{"cadence" => %{"events" => &1}}, now: 0)

    # 32 Chinese characters are 96 bytes: the limit is the same for both.
    for label <- [String.duplicate("e", 32), String.duplicate("评", 32)] do
      assert {:ok, %{"cadence" => %{"events" => ^label}}} = request.(label)
    end

    for label <- [String.duplicate("e", 33), "  "] do
      assert {:error, "loop.cadence.events must be a label of 1 to 32 characters" <> _} =
               request.(label)
    end
  end

  test "a Loop Task writes its request as the Task's Loop, and the command tells the Worker how to run it",
       ctx do
    id =
      create_task(ctx, "loop-request", %{"cadence" => %{"every_minutes" => 60}, "max_runs" => 2})

    assert_received {:task_loops, :request, ^id}
    refute Map.has_key?(task(ctx, id), "loop")

    settle_receive({:delivered, worker, %{pre_deliveries: [context]}})
    assert worker == ctx.worker
    assert context.content =~ "This Task is a Loop Task"
    assert context.content =~ "every 60 minutes (at most 2 runs)"
    assert context.content =~ "passing no cadence"
    assert context.content =~ "loop.next_run"

    # A repeated create of the same Task leaves its Loop alone.
    assert create_task(ctx, "loop-request", %{
             "cadence" => %{"every_minutes" => 60},
             "max_runs" => 2
           }) == id

    refute_received {:task_loops, :request, ^id}
  end

  test "a wake reaches the Worker's Session in its Task once, and not after the Worker left",
       ctx do
    id = create_task(ctx, "loop-wake", %{"cadence" => %{"events" => "new comments on PR #12"}})

    body =
      Jason.encode!(%{
        "action" => "Review new comments.",
        "target" => "room-demo",
        "source_ref" => "thread-demo",
        "messages" => [%{"message_id" => "msg-demo", "update_time" => "42", "deleted" => false}],
        "next_action" => "Summarize the named comment in room-demo."
      })

    assert {:ok, :created} = wake(ctx, id, "loop:lop:a", body)
    assert {:ok, :duplicate} = wake(ctx, id, "loop:lop:a", "replacement content")

    assert {:ok, messages} =
             Conversations.list_group_conversation_messages(ctx.group_id, id, limit: 50)

    assert [wake_message] =
             Enum.filter(
               messages,
               &(get_in(&1, ["metadata", "message_type"]) == "task_loop_wake")
             )

    assert text(wake_message) == body

    {:ok, %{"participants" => participants}} =
      Conversations.list_group_conversation_participants(ctx.group_id, id)

    worker = Enum.find(participants, &(&1["agent_id"] == ctx.worker))

    assert {:ok, _} =
             ConversationServer.deactivate_group_conversation_participant(
               ctx.group_id,
               id,
               worker["participant_id"]
             )

    assert {:error, :task_worker_missing} = wake(ctx, id, "loop:lop:b", body)
    assert task(ctx, id)["status"] == "active"
  end

  test "a Loop that ended at its run limit or end time completes its Task and tells the Router once",
       ctx do
    by_runs = create_task(ctx, "loop-max-runs", %{"cadence" => %{"every_minutes" => 60}})
    by_time = create_task(ctx, "loop-ends-at", %{"cadence" => %{"every_minutes" => 60}})

    assert {:ok, :ended} = ended(ctx, by_runs, "max_runs", %{"max_runs" => 2})
    assert {:ok, :ended} = ended(ctx, by_runs, "max_runs", %{"max_runs" => 2})
    assert task(ctx, by_runs)["status"] == "completed"
    assert [notice] = loop_notices(ctx, by_runs)
    assert text(notice) =~ "reached its run limit of 2 runs"
    assert notice["metadata"]["task_loop"] == %{"event" => "ended", "reason" => "max_runs"}

    assert {:ok, :ended} = ended(ctx, by_time, "ends_at", %{"ends_at" => 1_000})
    assert task(ctx, by_time)["status"] == "completed"
    assert [notice] = loop_notices(ctx, by_time)
    assert text(notice) =~ "reached its end time"

    # A Task that already ended keeps its status and hears nothing.
    cancelled = create_task(ctx, "loop-cancelled", %{"cadence" => %{"every_minutes" => 60}})

    assert {:ok, _} =
             ConversationServer.set_task_status(
               ctx.group_id,
               cancelled,
               "cancelled",
               task(ctx, cancelled)["updated_at"],
               "user-1"
             )

    assert {:ok, :ended} = ended(ctx, cancelled, "max_runs", %{"max_runs" => 1})
    assert task(ctx, cancelled)["status"] == "cancelled"
    assert [] = loop_notices(ctx, cancelled)
  end

  test "a Task that ends ends its Loop: the Router's end and a user's Done or Cancel", ctx do
    loop = %{"cadence" => %{"every_minutes" => 30}}
    by_router = create_task(ctx, "loop-router-end", loop)
    by_user = create_task(ctx, "loop-user-end", loop)

    assert {:ok, %{"status" => "failed"}} =
             ConversationServer.update_group_conversation(ctx.group_id, by_router, %{
               "status" => "failed",
               router_agent_id: ctx.router
             })

    settle_receive({:task_loops, :end, ^by_router, "failed"})

    current = task(ctx, by_user)

    assert {:ok, %{"status" => "cancelled"}} =
             ConversationServer.set_task_status(
               ctx.group_id,
               by_user,
               "cancelled",
               current["updated_at"],
               "user-1"
             )

    settle_receive({:task_loops, :end, ^by_user, "cancelled"})
  end

  test "the Router completes a running Loop Task only at its stop condition or a person's request",
       ctx do
    id = create_task(ctx, "loop-complete", %{"cadence" => %{"every_minutes" => 1440}})
    running = %{"status" => "active", "trigger" => %{"every_minutes" => 1440}}
    TaskLoops.put_views(%{id => running})

    complete = fn human_turn_at ->
      ConversationServer.update_group_conversation(ctx.group_id, id, %{
        "status" => "completed",
        router_agent_id: ctx.router,
        router_human_turn_at: human_turn_at
      })
    end

    assert {:error, {:forbidden, refusal}} = complete.(nil)
    assert refusal =~ "one report is one run"
    assert task(ctx, id)["status"] == "active"
    settle_refute_receive({:task_loops, :end, ^id, _})

    TaskLoops.put_views(%{id => Map.put(running, "stop_condition", "the release shipped")})
    assert {:ok, %{"status" => "completed"}} = complete.(nil)
    settle_receive({:task_loops, :end, ^id, "completed"})

    asked = create_task(ctx, "loop-complete-asked", %{"cadence" => %{"every_minutes" => 1440}})
    TaskLoops.put_views(%{asked => running})

    assert {:ok, %{"status" => "completed"}} =
             ConversationServer.update_group_conversation(ctx.group_id, asked, %{
               "status" => "completed",
               router_agent_id: ctx.router,
               router_human_turn_at: SystemsClock.system_time(:millisecond)
             })

    settle_receive({:task_loops, :end, ^asked, "completed"})
  end

  test "the Task's waiting does not pause its Loop, and ready_for_review waits for its end",
       ctx do
    id = create_task(ctx, "loop-escalate", %{"cadence" => %{"every_minutes" => 15}})
    TaskLoops.put_views(%{id => %{"status" => "active", "trigger" => %{"every_minutes" => 15}}})
    update = &ConversationServer.update_group_conversation(ctx.group_id, id, &1)

    assert {:error, {:forbidden, refusal}} = update.(%{"status" => "ready_for_review"})
    assert refusal =~ "one report is one run"

    assert {:ok, %{"status" => "escalated"}} = update.(%{"status" => "escalated"})
    assert {:ok, %{"status" => "active"}} = update.(%{"status" => "active"})
    settle_refute_receive({:task_loops, :end, ^id, _})

    TaskLoops.put_views(%{id => %{"status" => "ended", "trigger" => %{"every_minutes" => 15}}})
    assert {:ok, %{"status" => "ready_for_review"}} = update.(%{"status" => "ready_for_review"})
  end

  test "a stopped or expired wake no longer blocks the next run" do
    now = SystemsClock.system_time(:millisecond)

    wake = %{
      "seq" => 1,
      "actor_type" => "system",
      "source_message_id" => "loop:id:1",
      "metadata" => %{"message_type" => "task_loop_wake"},
      "created_at" => now
    }

    stopped = %{"seq" => 2, "metadata" => %{"message_type" => "task_worker_stopped"}}
    assert SalixIM.TaskWorkerWatch.pending_loop_wake?(%{}, [wake], "worker")
    refute SalixIM.TaskWorkerWatch.pending_loop_wake?(%{}, [wake, stopped], "worker")

    assert SalixIM.TaskWorkerWatch.pending_loop_wake?(
             %{},
             [%{wake | "created_at" => now - 6_899_000}],
             "worker"
           )

    refute SalixIM.TaskWorkerWatch.pending_loop_wake?(
             %{},
             [%{wake | "created_at" => now - 6_900_000}],
             "worker"
           )
  end

  defmodule BrokenGate do
    def wake(_, _), do: raise("unavailable")
  end

  test "ordinary wakes bypass the preset gate and preserve worker errors", ctx do
    old = SystemsRuntime.get_env(:salix_im, :proactive_reflection_wake_gate)
    on_exit(fn -> restore(:salix_im, :proactive_reflection_wake_gate, old) end)
    SystemsRuntime.put_env(:salix_im, :proactive_reflection_wake_gate, BrokenGate)
    id = create_task(ctx, "ordinary", %{"cadence" => %{"every_minutes" => 120}})
    assert {:ok, :created} = wake(ctx, id, "loop:ordinary:1", "ordinary")

    assert {:error, :task_worker_missing} =
             ConversationServer.task_loop_wake(
               ctx.group_id,
               id,
               %{"agent_id" => ctx.router},
               %{content: "ordinary"},
               "loop:ordinary:2"
             )
  end

  defmodule Gate do
    def wake(_, "2h"), do: {:deliver, "current window"}
  end

  test "context and skipped ticks do not delegate, quiet settles just one wake", ctx do
    previous = SystemsRuntime.get_env(:salix_im, :proactive_reflection_wake_gate)
    on_exit(fn -> restore(:salix_im, :proactive_reflection_wake_gate, previous) end)
    SystemsRuntime.put_env(:salix_im, :proactive_reflection_wake_gate, nil)
    id = create_task(ctx, "preset", %{"cadence" => %{"every_minutes" => 120}}, true)
    assert {:ok, :skipped} = wake(ctx, id, "loop:lop:0", "unused")

    assert {:ok, [initial]} =
             Conversations.list_group_conversation_messages(ctx.group_id, id, limit: 50)

    refute_received {:delivered, _, _}
    assert initial["delivery_filter"]["participant_ids"] == []
    refute initial["task_loop_request"]
    SystemsRuntime.put_env(:salix_im, :proactive_reflection_wake_gate, BrokenGate)
    assert {:ok, :skipped} = wake(ctx, id, "loop:lop:error", "unused")
    SystemsRuntime.put_env(:salix_im, :proactive_reflection_wake_gate, Gate)
    assert {:ok, :created} = wake(ctx, id, "loop:lop:1", "unused")
    assert {:ok, :skipped} = wake(ctx, id, "loop:lop:2", "unused")

    assert {:ok, seq} =
             ConversationServer.task_loop_quiet(
               ctx.group_id,
               id,
               ctx.worker,
               worker_session(ctx, id),
               ["loop:lop:1"]
             )

    record = task(ctx, id)
    assert record["status"] == "active"
    [worker] = Map.keys(record["metadata"]["task_loop_quiet"])

    assert {:ok, messages} =
             Conversations.list_group_conversation_messages(ctx.group_id, id, limit: 50)

    assert length(messages) == 2

    ids = %{
      worker_agent_id: ctx.worker,
      worker_participant_id: worker,
      loop_router_agent_id: ctx.router,
      router_agent_id: ctx.router,
      quiet_seq: seq
    }

    assert :none = SalixIM.TaskWorkerWatch.decide(messages, ids, :stopped, nil, "quiet")

    for pending <- [nil, %{epoch: seq}] do
      state = Map.put(ids, :pending, pending)
      assert %{pending: nil} = SalixIM.StationTaskWatch.settle(state, messages, record)
      assert :quiet = SalixIM.StationTaskWatch.decide_check(messages, state, record)

      for actor <- ["user", "agent"] do
        ordinary = %{
          "seq" => seq - 1,
          "actor_type" => actor,
          "agent_id" => ctx.router,
          "metadata" => %{"message_type" => "task_command"},
          "delivery_filter" => %{"participant_ids" => [worker]},
          "created_at" => SystemsClock.system_time(:millisecond)
        }

        assert {:unanswered, ^seq, _, _} =
                 SalixIM.StationTaskWatch.decide_check(
                   [ordinary, List.last(messages)],
                   state,
                   record
                 )

        next = seq + 1

        assert {:unanswered, ^next, _, _} =
                 SalixIM.StationTaskWatch.decide_check(
                   messages ++ [%{ordinary | "seq" => next}],
                   state,
                   record
                 )
      end
    end

    assert {:ok, :created} = wake(ctx, id, "loop:lop:3", "unused")
  end

  defmodule CaptureWakeCtxGate do
    def wake(_group_id, cadence, wake_ctx) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.PersistentTerm.get({__MODULE__, :test}),
        {:wake_ctx, cadence, wake_ctx}
      )

      {:deliver, "hydrated reflection window"}
    end
  end

  test "archived preset reflection messages hydrate from S3 for pending_wake, last_wake_at_ms, and last_handoff",
       ctx do
    previous = SystemsRuntime.get_env(:salix_im, :proactive_reflection_wake_gate)
    SystemsRuntime.PersistentTerm.put({CaptureWakeCtxGate, :test}, SystemsRuntime.Proc.self())

    on_exit(fn ->
      SalixStore.S3.Fake.clear_blackhole()
      SystemsRuntime.PersistentTerm.erase({CaptureWakeCtxGate, :test})
      restore(:salix_im, :proactive_reflection_wake_gate, previous)
    end)

    SystemsRuntime.put_env(:salix_im, :proactive_reflection_wake_gate, CaptureWakeCtxGate)
    id = create_task(ctx, "preset-archive", %{"cadence" => %{"every_minutes" => 120}}, true)

    assert {:ok, :created} = wake(ctx, id, "loop:arch:1", "unused")
    assert_received {:wake_ctx, "2h", first_ctx}
    assert first_ctx[:last_wake_at_ms] == nil
    assert first_ctx[:last_handoff] == nil

    assert {:ok, all_after_wake1} =
             Conversations.list_group_conversation_messages(ctx.group_id, id, limit: 50)

    wake1_msg = Enum.find(all_after_wake1, &(&1["source_message_id"] == "loop:arch:1"))
    assert is_integer(wake1_msg["created_at"])

    # Archive all messages so the hot table has zero non-null payloads.
    assert {:ok, archive1} = ConversationServer.archive_messages(ctx.group_id, id)

    assert %{rows: [[0]]} =
             SalixStore.Repo.query!(
               "SELECT count(*) FROM salix_conversation_messages WHERE conversation_id = $1 AND payload IS NOT NULL",
               [id]
             )

    # An archived wake with no Worker reply still blocks the next wake via pending_wake.
    assert {:ok, :skipped} = wake(ctx, id, "loop:arch:2", "unused")
    refute_received {:wake_ctx, _, _}

    # Worker posts a handoff message (remains hot while archive1 is the sole archived segment).
    assert {:ok, %{"message_id" => handoff_id}} =
             ConversationServer.append_group_conversation_message(ctx.group_id, id, %{
               "actor_type" => "agent",
               "agent_id" => ctx.worker,
               "content" => "Handoff summary for archived wake",
               "client_request_id" => "worker-handoff-arch-1"
             })

    assert {:ok, all_after_handoff} =
             Conversations.list_group_conversation_messages(ctx.group_id, id, limit: 50)

    handoff_row = Enum.find(all_after_handoff, &(&1["message_id"] == handoff_id))
    assert is_integer(handoff_row["created_at"])

    # True single-segment S3 exception (only archive1 is archived; handoff is still hot) must not
    # crash the ConversationActor owner process.
    assert {:ok, owner_pid_before} =
             SalixIM.ConversationPlacement.ensure_started(ctx.group_id, id, [])

    SalixStore.S3.Fake.reset_read_log()
    :ok = SalixStore.S3.Fake.blackhole({:raise, "boom", :get, archive1.object_key})
    assert {:ok, :skipped} = wake(ctx, id, "loop:arch:raise", "unused")
    refute_received {:wake_ctx, _, _}

    assert %{rows: [[1]]} =
             SalixStore.Repo.query!(
               "SELECT count(*) FROM salix_conversation_archives WHERE conversation_id = $1",
               [id]
             )

    segment_reads =
      SalixStore.S3.Fake.read_log()
      |> Enum.filter(fn
        {:get, key} -> String.contains?(key, "/messages/segments/")
        _ -> false
      end)
      |> Enum.uniq()

    assert segment_reads == [{:get, archive1.object_key}]
    assert SystemsRuntime.Proc.alive?(owner_pid_before)

    assert {:ok, ^owner_pid_before} =
             SalixIM.ConversationPlacement.ensure_started(ctx.group_id, id, [])

    SalixStore.S3.Fake.clear_blackhole()

    # Now archive the handoff too so both segments are cold.
    assert {:ok, archive2} = ConversationServer.archive_messages(ctx.group_id, id)

    assert %{rows: [[0]]} =
             SalixStore.Repo.query!(
               "SELECT count(*) FROM salix_conversation_messages WHERE conversation_id = $1 AND payload IS NOT NULL",
               [id]
             )

    # S3 read failure must fail closed (:gate_error -> :skipped), never degrading to empty history.
    :ok = SalixStore.S3.Fake.blackhole({:fail, 503, :get, archive2.object_key})
    assert {:ok, :skipped} = wake(ctx, id, "loop:arch:fail", "unused")
    refute_received {:wake_ctx, _, _}
    SalixStore.S3.Fake.clear_blackhole()

    # Slow S3 read exceeding the reflection hydrate timeout fails closed without late writes.
    prev_timeout = SystemsRuntime.get_env(:salix_im, :reflection_archive_hydrate_timeout_ms)
    on_exit(fn -> restore(:salix_im, :reflection_archive_hydrate_timeout_ms, prev_timeout) end)
    SystemsRuntime.put_env(:salix_im, :reflection_archive_hydrate_timeout_ms, 50)
    tail_before_timeout = task(ctx, id)["message_tail_seq"]
    :ok = SalixStore.S3.Fake.blackhole({:delay, 250, :get, archive2.object_key})
    assert {:ok, :skipped} = wake(ctx, id, "loop:arch:timeout", "unused")
    refute_received {:wake_ctx, _, _}
    assert task(ctx, id)["message_tail_seq"] == tail_before_timeout
    SalixStore.S3.Fake.clear_blackhole()
    restore(:salix_im, :reflection_archive_hydrate_timeout_ms, prev_timeout)

    # Once S3 is readable, the second wake hydrates last_wake_at_ms and last_handoff accurately.
    assert {:ok, :created} = wake(ctx, id, "loop:arch:3", "unused")
    assert_received {:wake_ctx, "2h", second_ctx}
    assert second_ctx.last_wake_at_ms == wake1_msg["created_at"]
    assert second_ctx.last_handoff.at_ms == handoff_row["created_at"]
    assert second_ctx.last_handoff.preview =~ "Handoff summary for archived wake"
  end

  defmodule OldFourTupleOwner do
    use SystemsRuntime.Server

    def start_link(test_pid), do: SystemsRuntime.Server.start_link(__MODULE__, test_pid)

    @impl true
    def init(test_pid), do: {:ok, test_pid}

    @impl true
    def handle_call({:task_loop_wake, loop, payload, source_id}, _from, test_pid) do
      SystemsRuntime.Proc.send(test_pid, {:old_owner_received, loop, payload, source_id})
      {:reply, {:ok, :created}, test_pid}
    end
  end

  defmodule OldOwnerPlacement do
    def ensure_started(_group_id, _conversation_id, _opts) do
      {:ok, SystemsRuntime.PersistentTerm.get({__MODULE__, :owner_pid})}
    end
  end

  test "task_loop_wake keeps 4-tuple rolling-upgrade compatibility and enforces wake_deadline_ms",
       ctx do
    previous_gate = SystemsRuntime.get_env(:salix_im, :proactive_reflection_wake_gate)
    previous_placement = SystemsRuntime.get_env(:salix_im, :conversation_placement)
    SystemsRuntime.PersistentTerm.put({CaptureWakeCtxGate, :test}, SystemsRuntime.Proc.self())

    on_exit(fn ->
      SystemsRuntime.PersistentTerm.erase({CaptureWakeCtxGate, :test})
      SystemsRuntime.PersistentTerm.erase({OldOwnerPlacement, :owner_pid})
      restore(:salix_im, :proactive_reflection_wake_gate, previous_gate)
      restore(:salix_im, :conversation_placement, previous_placement)
    end)

    # 1. New ConversationServer -> old 4-tuple-only owner succeeds and attaches integer wake_deadline_ms.
    owner_pid = start_supervised!({OldFourTupleOwner, SystemsRuntime.Proc.self()})
    SystemsRuntime.PersistentTerm.put({OldOwnerPlacement, :owner_pid}, owner_pid)
    SystemsRuntime.put_env(:salix_im, :conversation_placement, OldOwnerPlacement)

    assert {:ok, :created} =
             ConversationServer.task_loop_wake(
               ctx.group_id,
               SalixStore.Ids.new_conversation_id(),
               %{"agent_id" => ctx.worker, "session_id" => "ses_old"},
               %{content: "compat"},
               "loop:old-owner:1"
             )

    assert_received {:old_owner_received, received_loop, %{content: "compat"}, "loop:old-owner:1"}
    assert is_integer(received_loop["wake_deadline_ms"])

    restore(:salix_im, :conversation_placement, previous_placement)
    SystemsRuntime.put_env(:salix_im, :proactive_reflection_wake_gate, CaptureWakeCtxGate)

    # 2. Direct 4-tuple without wake_deadline_ms: preset skips safely, ordinary Loop still succeeds.
    preset_id =
      create_task(ctx, "preset-no-deadline", %{"cadence" => %{"every_minutes" => 120}}, true)

    ordinary_id =
      create_task(ctx, "ordinary-no-deadline", %{"cadence" => %{"every_minutes" => 120}}, false)

    {:ok, preset_pid} = SalixIM.ConversationPlacement.ensure_started(ctx.group_id, preset_id, [])

    {:ok, ordinary_pid} =
      SalixIM.ConversationPlacement.ensure_started(ctx.group_id, ordinary_id, [])

    preset_tail_before = task(ctx, preset_id)["message_tail_seq"]

    assert {:ok, :skipped} =
             SystemsRuntime.Server.call(
               preset_pid,
               {:task_loop_wake,
                %{"agent_id" => ctx.worker, "session_id" => worker_session(ctx, preset_id)},
                %{content: "unused"}, "loop:no-deadline:preset"}
             )

    refute_received {:wake_ctx, _, _}
    assert task(ctx, preset_id)["message_tail_seq"] == preset_tail_before

    assert {:ok, :created} =
             SystemsRuntime.Server.call(
               ordinary_pid,
               {:task_loop_wake,
                %{"agent_id" => ctx.worker, "session_id" => worker_session(ctx, ordinary_id)},
                %{content: "ordinary"}, "loop:no-deadline:ordinary"}
             )

    # 3. Expired wake_deadline_ms (simulating mailbox queueing delay) skips before calling gate.
    expired_loop = %{
      "agent_id" => ctx.worker,
      "session_id" => worker_session(ctx, preset_id),
      "wake_deadline_ms" => SystemsClock.system_time(:millisecond) - 1
    }

    assert {:ok, :skipped} =
             ConversationServer.task_loop_wake(
               ctx.group_id,
               preset_id,
               expired_loop,
               %{content: "unused"},
               "loop:expired-deadline:preset"
             )

    refute_received {:wake_ctx, _, _}
    assert task(ctx, preset_id)["message_tail_seq"] == preset_tail_before
  end

  defmodule DisabledWakeGate do
    def enabled?, do: false

    def wake(group_id, cadence, wake_ctx) do
      if pid = SystemsRuntime.PersistentTerm.get({__MODULE__, :test}) do
        SystemsRuntime.Proc.send(pid, {:disabled_gate_woke, group_id, cadence, wake_ctx})
      end

      {:deliver, "should never be delivered"}
    end
  end

  test "disabled wake gate skips archived preset reflection before reading S3 or calling wake/3",
       ctx do
    previous = SystemsRuntime.get_env(:salix_im, :proactive_reflection_wake_gate)
    SystemsRuntime.PersistentTerm.put({CaptureWakeCtxGate, :test}, SystemsRuntime.Proc.self())
    SystemsRuntime.PersistentTerm.put({DisabledWakeGate, :test}, SystemsRuntime.Proc.self())

    on_exit(fn ->
      SystemsRuntime.PersistentTerm.erase({CaptureWakeCtxGate, :test})
      SystemsRuntime.PersistentTerm.erase({DisabledWakeGate, :test})
      restore(:salix_im, :proactive_reflection_wake_gate, previous)
    end)

    SystemsRuntime.put_env(:salix_im, :proactive_reflection_wake_gate, DisabledWakeGate)

    id =
      create_task(ctx, "preset-disabled-archive", %{"cadence" => %{"every_minutes" => 120}}, true)

    assert {:ok, archive} = ConversationServer.archive_messages(ctx.group_id, id)
    assert is_binary(archive.object_key)

    tail_before = task(ctx, id)["message_tail_seq"]
    SalixStore.S3.Fake.reset_read_log()

    assert {:ok, :skipped} = wake(ctx, id, "loop:dis-arch:1", "unused")
    refute_received {:disabled_gate_woke, _, _, _}
    assert task(ctx, id)["message_tail_seq"] == tail_before

    segment_reads =
      SalixStore.S3.Fake.read_log()
      |> Enum.filter(fn
        {:get, key} -> String.contains?(key, "/messages/segments/")
        _ -> false
      end)

    assert segment_reads == []
  end

  test "task_loop_ended with cancelled preserves an existing manual completed status without notice",
       ctx do
    id = create_task(ctx, "preset-manual-done", %{"cadence" => %{"every_minutes" => 120}}, true)
    initial = task(ctx, id)

    assert {:ok, %{"status" => "completed"}} =
             ConversationServer.set_task_status(
               ctx.group_id,
               id,
               "completed",
               initial["updated_at"],
               "u_owner"
             )

    before = task(ctx, id)
    tail_before = before["message_tail_seq"]

    assert %{"status" => "completed", "user_id" => "u_owner", "at" => at} =
             before["manual_status_change"]

    assert is_integer(at)

    assert {:ok, :ended} =
             ConversationServer.task_loop_ended(
               ctx.group_id,
               id,
               %{"loop_id" => "lop1_retired_daily"},
               %{"ended_reason" => "cancelled"}
             )

    after_task = task(ctx, id)
    assert after_task["status"] == "completed"
    assert after_task["manual_status_change"] == before["manual_status_change"]
    assert after_task["message_tail_seq"] == tail_before
  end

  defmodule SlowWakeGate do
    def wake(_group_id, _cadence, _wake_ctx) do
      SystemsClock.sleep(150)
      {:deliver, "late wake content"}
    end
  end

  test "slow wake gate exceeding reflection_wake_budget_ms skips without late writes", ctx do
    previous_gate = SystemsRuntime.get_env(:salix_im, :proactive_reflection_wake_gate)
    previous_budget = SystemsRuntime.get_env(:salix_im, :reflection_wake_budget_ms)

    on_exit(fn ->
      restore(:salix_im, :proactive_reflection_wake_gate, previous_gate)
      restore(:salix_im, :reflection_wake_budget_ms, previous_budget)
    end)

    SystemsRuntime.put_env(:salix_im, :proactive_reflection_wake_gate, SlowWakeGate)
    SystemsRuntime.put_env(:salix_im, :reflection_wake_budget_ms, 80)

    id = create_task(ctx, "preset-slow-gate", %{"cadence" => %{"every_minutes" => 120}}, true)
    tail_before = task(ctx, id)["message_tail_seq"]

    assert {:ok, :skipped} = wake(ctx, id, "loop:slow:1", "unused")
    assert task(ctx, id)["message_tail_seq"] == tail_before
  end

  test "recent_messages(limit=3) returns exact [2, 4, 5] and preserves pending_loop_wake? across all-hot, mixed, and all-cold states with tombstone and pure milestones",
       ctx do
    previous = SystemsRuntime.get_env(:salix_im, :proactive_reflection_wake_gate)
    on_exit(fn -> restore(:salix_im, :proactive_reflection_wake_gate, previous) end)
    SystemsRuntime.put_env(:salix_im, :proactive_reflection_wake_gate, Gate)

    id =
      create_task(ctx, "preset-tombstone-parity", %{"cadence" => %{"every_minutes" => 120}}, true)

    # seq 1: initial context message (created by create_task)
    # seq 2: unanswered preset reflection wake
    assert {:ok, :created} = wake(ctx, id, "loop:parity:1", "unused")

    # seq 3: message that will be tombstoned
    assert {:ok, %{"message_id" => deleted_id}} =
             ConversationServer.append_group_conversation_message(ctx.group_id, id, %{
               "actor_type" => "agent",
               "agent_id" => ctx.worker,
               "content" => "Deleted draft message",
               "client_request_id" => "parity-deleted-1"
             })

    # seq 4 & seq 5: pure milestone messages (only_milestones?/1 == true)
    assert {:ok, _m1} =
             ConversationServer.append_group_conversation_message(ctx.group_id, id, %{
               "actor_type" => "agent",
               "agent_id" => ctx.worker,
               "content" => [%{"type" => "milestone", "title" => "Step 1"}],
               "client_request_id" => "parity-milestone-1"
             })

    assert {:ok, _m2} =
             ConversationServer.append_group_conversation_message(ctx.group_id, id, %{
               "actor_type" => "agent",
               "agent_id" => ctx.worker,
               "content" => [%{"type" => "milestone", "title" => "Step 2"}],
               "client_request_id" => "parity-milestone-2"
             })

    SalixStore.Repo.query!(
      "UPDATE salix_conversation_messages SET tombstone = true, payload = NULL WHERE conversation_id = $1 AND message_id = $2",
      [id, deleted_id]
    )

    {:ok, %{"participants" => participants}} =
      Conversations.list_group_conversation_participants(ctx.group_id, id)

    worker_participant_id =
      Enum.find(participants, &(&1["agent_id"] == ctx.worker))["participant_id"]

    scope = SalixIM.ConversationPGStore.new(ctx.group_id, id)
    record = task(ctx, id)
    tail_seq = record["message_tail_seq"]
    assert tail_seq == 5

    # 1. All-hot: zero S3 reads, exact [2, 4, 5], pending_loop_wake? == true.
    SalixStore.S3.Fake.reset_read_log()
    assert {:ok, hot_msgs} = SalixIM.ConversationPGStore.recent_messages(scope, tail_seq, 3)
    assert SalixStore.S3.Fake.read_log(SystemsRuntime.Proc.self()) == []
    assert Enum.map(hot_msgs, & &1["seq"]) == [2, 4, 5]
    assert SalixIM.TaskWorkerWatch.pending_loop_wake?(record, hot_msgs, worker_participant_id)

    # 2. Mixed: archive first 2 live messages (seq 1..2), leave seq 4..5 hot -> exact [2, 4, 5].
    assert {:ok, _} = ConversationServer.archive_messages(ctx.group_id, id, 2)
    assert {:ok, mixed_msgs} = SalixIM.ConversationPGStore.recent_messages(scope, tail_seq, 3)
    assert Enum.map(mixed_msgs, & &1["seq"]) == [2, 4, 5]
    assert Enum.map(mixed_msgs, & &1["message_id"]) == Enum.map(hot_msgs, & &1["message_id"])
    assert SalixIM.TaskWorkerWatch.pending_loop_wake?(record, mixed_msgs, worker_participant_id)

    # 3. All-cold: archive remaining messages -> exact [2, 4, 5].
    assert {:ok, _} = ConversationServer.archive_messages(ctx.group_id, id)
    assert {:ok, cold_msgs} = SalixIM.ConversationPGStore.recent_messages(scope, tail_seq, 3)
    assert Enum.map(cold_msgs, & &1["seq"]) == [2, 4, 5]
    assert Enum.map(cold_msgs, & &1["message_id"]) == Enum.map(hot_msgs, & &1["message_id"])
    assert SalixIM.TaskWorkerWatch.pending_loop_wake?(record, cold_msgs, worker_participant_id)
  end
end
