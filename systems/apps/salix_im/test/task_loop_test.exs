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

  test "loop request validates optional target_widget_id and forwards it to TaskLoops" do
    now = SystemsClock.system_time(:millisecond)

    assert {:ok, parsed} =
             TaskLoop.request(
               %{
                 "cadence" => %{"every_minutes" => 15},
                 "target_widget_id" => "  hwg_weather_1  "
               },
               now: now
             )

    assert parsed["target_widget_id"] == "hwg_weather_1"

    assert {:error, "loop.target_widget_id must not be empty"} =
             TaskLoop.request(
               %{"cadence" => %{"every_minutes" => 15}, "target_widget_id" => "   "},
               now: now
             )

    assert {:error, "loop.target_widget_id is over 64 bytes"} =
             TaskLoop.request(
               %{
                 "cadence" => %{"every_minutes" => 15},
                 "target_widget_id" => String.duplicate("w", 65)
               },
               now: now
             )

    assert {:error, "loop.target_widget_id must be text"} =
             TaskLoop.request(
               %{"cadence" => %{"every_minutes" => 15}, "target_widget_id" => 123},
               now: now
             )
  end

  test "TaskLoop.request_keys matches Manuals loop schema properties for task.create and task.update" do
    assert {:ok, %{"apis" => apis}} = SalixIM.Provider.Manuals.manual("internal")
    expected = MapSet.new(TaskLoop.request_keys())

    for api_name <- ["internal.task.create", "internal.task.update"] do
      spec = Enum.find(apis, &(&1["name"] == api_name))
      assert is_map(spec), "missing manual for #{api_name}"

      loop_schema = get_in(spec, ["input_schema", "properties", "loop"])
      assert is_map(loop_schema)
      assert MapSet.new(Map.keys(loop_schema["properties"])) == expected
      assert get_in(loop_schema, ["properties", "target_widget_id", "type"]) == ["string", "null"]
    end
  end

  test "end-to-end Router internal.task.create & task.update: disambiguation, atomic bind, source_refs sealing into Worker trusted_origin, standalone null, and restart inherit/detach",
       ctx do
    prev_task_loops = SystemsRuntime.get_env(:salix_im, :task_loops_mod)
    SystemsRuntime.put_env(:salix_im, :task_loops_mod, SalixAgent.Loops)

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      restore(:salix_im, :task_loops_mod, prev_task_loops)
    end)

    {:ok, [sp]} = SalixStore.HomeSpaces.list(ctx.group_id)

    {:ok, w1} =
      SalixStore.HomeWidgets.create(ctx.group_id, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Shanghai Weather"
      })

    {:ok, w2} =
      SalixStore.HomeWidgets.create(ctx.group_id, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "PR Radar"
      })

    router_session = SalixStore.Ids.new_session_id()

    call_router = fn api, params, tool_ctx ->
      SalixIM.Provider.call_api(ctx.router, "internal", api, %{
        "connect_id" => "internal",
        "tool_call_id" => "tc_" <> SalixStore.Ids.new_message_id(),
        "tool_context" => Map.merge(%{"session_id" => router_session}, tool_ctx),
        "params" => params
      })
    end

    reply_origin = fn msg_id, sent_at ->
      %{
        "provider" => "internal",
        "source_actor_type" => "user",
        "source_message_id" => msg_id,
        "source_sent_at_ms" => sent_at
      }
    end

    build_router_tool_ctx = fn target_ids, msg_id, sent_at ->
      origin = reply_origin.(msg_id, sent_at)

      %{
        agent_id: ctx.router,
        session_id: router_session,
        group_id: ctx.group_id,
        role: "router",
        guest_policy: :ordinary,
        collaboration_policy: :ordinary,
        home_spaces_enabled: true,
        acting: {:person, origin, msg_id},
        source_message_ids: [msg_id],
        trusted_origins: [origin],
        target_widget_id: if(length(target_ids) == 1, do: hd(target_ids)),
        target_widget_ids: target_ids
      }
      |> SalixAgent.Tools.ImRouter.provider_tool_context()
    end

    t0 = SystemsClock.system_time(:millisecond)

    # 1. Reply-card turn with NO hwg_ in content and omitted loop.target_widget_id -> rejected with disambiguation error
    ctx_w1 = build_router_tool_ctx.([w1["id"]], "msg_w1_1", t0)

    assert {:error, disambig_msg} =
             call_router.(
               "internal.task.create",
               %{
                 "content" => "Refresh this card every 15 minutes",
                 "runs_on" => %{"kind" => "salix"},
                 "loop" => %{"cadence" => %{"every_minutes" => 15}}
               },
               ctx_w1
             )

    assert disambig_msg =~ w1["id"]
    assert disambig_msg =~ "Shanghai Weather"
    assert disambig_msg =~ "null"

    # 2. Retry with explicit loop.target_widget_id: w1["id"] -> atomic bind + source_refs + ConversationSource seals Worker trusted_origin
    assert {:ok, created_bound} =
             call_router.(
               "internal.task.create",
               %{
                 "content" => "Refresh this card every 15 minutes",
                 "runs_on" => %{"kind" => "salix"},
                 "loop" => %{
                   "cadence" => %{"every_minutes" => 15},
                   "target_widget_id" => w1["id"]
                 }
               },
               ctx_w1
             )

    bound_task_id = created_bound["conversation_id"]
    assert get_in(task(ctx, bound_task_id), ["source_refs", "home_widget_id"]) == w1["id"]

    assert {:ok, %{"loop_id" => l1_id, "source_loop_task_id" => ^bound_task_id}} =
             SalixStore.HomeWidgets.get(ctx.group_id, w1["id"])

    assert is_binary(l1_id) and l1_id != ""

    # ConversationSource.materialize seals target_widget_id into Worker trusted_origin
    expected_worker = task(ctx, bound_task_id)["task_worker_agent_id"]
    settle_receive({:delivered, delivered_worker, %{trusted_origin: sealed_origin}})
    assert delivered_worker == expected_worker
    assert sealed_origin["conversation_id"] == bound_task_id
    assert sealed_origin["target_widget_id"] == w1["id"]

    # 3. Retry with explicit loop.target_widget_id: nil -> standalone Loop Task, w1 untouched
    assert {:ok, created_standalone} =
             call_router.(
               "internal.task.create",
               %{
                 "content" => "Also run a separate digest every 30 minutes",
                 "runs_on" => %{"kind" => "salix"},
                 "loop" => %{"cadence" => %{"every_minutes" => 30}, "target_widget_id" => nil}
               },
               ctx_w1
             )

    standalone_task_id = created_standalone["conversation_id"]
    refute get_in(task(ctx, standalone_task_id), ["source_refs", "home_widget_id"])
    assert {:ok, %{"loop_id" => ^l1_id}} = SalixStore.HomeWidgets.get(ctx.group_id, w1["id"])

    # 4. Batched multi-card turn -> disambiguation lists BOTH cards (including bound source_loop_task_id)
    ctx_multi = build_router_tool_ctx.([w1["id"], w2["id"]], "msg_multi_1", t0 + 1_000)

    assert {:error, multi_msg} =
             call_router.(
               "internal.task.create",
               %{
                 "content" => "Monitor these cards every hour",
                 "runs_on" => %{"kind" => "salix"},
                 "loop" => %{"cadence" => %{"every_minutes" => 60}}
               },
               ctx_multi
             )

    assert multi_msg =~ w1["id"]
    assert multi_msg =~ bound_task_id
    assert multi_msg =~ w2["id"]
    assert multi_msg =~ "PR Radar"

    # 5. Non-loop task.create with single active candidate writes source_refs["home_widget_id"]
    ctx_w2 = build_router_tool_ctx.([w2["id"]], "msg_w2_1", t0 + 2_000)

    assert {:ok, created_non_loop} =
             call_router.(
               "internal.task.create",
               %{
                 "content" => "Update the PR Radar card once",
                 "runs_on" => %{"kind" => "salix"}
               },
               ctx_w2
             )

    assert get_in(task(ctx, created_non_loop["conversation_id"]), [
             "source_refs",
             "home_widget_id"
           ]) == w2["id"]

    # 6. own_work: true with loop.target_widget_id is rejected
    assert {:error, own_work_err} =
             call_router.(
               "internal.task.create",
               %{
                 "content" => "Internal check",
                 "runs_on" => %{"kind" => "salix"},
                 "own_work" => true,
                 "loop" => %{
                   "cadence" => %{"every_minutes" => 60},
                   "target_widget_id" => w2["id"]
                 }
               },
               ctx_w2
             )

    assert own_work_err =~ "not allowed on own_work"

    # 7. task.update restarting ended Loop:
    router_session_for = fn conv_id ->
      {:ok, %{"participants" => parts}} =
        Conversations.list_group_conversation_participants(ctx.group_id, conv_id)

      Enum.find(parts, &(&1["agent_id"] == ctx.router))["payload"]["session_id"]
    end

    # (a) Omitting target_widget_id auto-inherits Task's widget w1 and migrates w1.loop_id
    assert {:ok, ended_l1} = SalixAgent.Loops.end_loop(l1_id, "max_runs")
    t_restart_1 = ended_l1["ended_at"] + 5_000
    bound_router_ses = router_session_for.(bound_task_id)

    ctx_plain =
      build_router_tool_ctx.([], "msg_restart_1", t_restart_1)
      |> Map.put("session_id", bound_router_ses)

    assert {:ok, %{"updated" => true}} =
             call_router.(
               "internal.task.update",
               %{
                 "conversation_id" => bound_task_id,
                 "command" => "Resume every 20 minutes",
                 "loop" => %{"cadence" => %{"every_minutes" => 20}}
               },
               ctx_plain
             )

    assert {:ok, %{"loop_id" => l1_restarted_id}} =
             SalixStore.HomeWidgets.get(ctx.group_id, w1["id"])

    assert l1_restarted_id != l1_id

    # (b) Explicit target_widget_id: nil detaches: clears w1.loop_id, clears source_refs["home_widget_id"],
    #     and subsequent Worker Tools.Loops.create stays standalone without rebinding w1
    assert {:ok, ended_l1_r} = SalixAgent.Loops.end_loop(l1_restarted_id, "max_runs")
    t_restart_2 = ended_l1_r["ended_at"] + 5_000

    ctx_detach =
      build_router_tool_ctx.([], "msg_restart_2", t_restart_2)
      |> Map.put("session_id", bound_router_ses)

    assert {:ok, %{"updated" => true}} =
             call_router.(
               "internal.task.update",
               %{
                 "conversation_id" => bound_task_id,
                 "command" => "Run standalone every 45 minutes",
                 "loop" => %{"cadence" => %{"every_minutes" => 45}, "target_widget_id" => nil}
               },
               ctx_detach
             )

    {:ok, [detached_loop]} = SalixStore.Loops.list_by_tasks(ctx.group_id, [bound_task_id])
    refute Map.has_key?(detached_loop["config"], "owned_by_widget_id")
    assert {:ok, %{"loop_id" => nil}} = SalixStore.HomeWidgets.get(ctx.group_id, w1["id"])
    refute get_in(task(ctx, bound_task_id), ["source_refs", "home_widget_id"])

    # Seed worker binary and activate detached Loop via real Tools.Loops.create -> stays standalone
    {:ok, ev} =
      SalixAgent.AgentWorkspace.prepare_write(
        expected_worker,
        "/loops/detach.elf",
        <<0x7F, ?E, ?L, ?F, 1, 1>>
      )

    {:ok, _} =
      SalixAgent.AgentWorkspace.seed_operation(
        expected_worker,
        "detach:#{SystemsRuntime.Proc.unique_integer([:positive])}",
        %{},
        [ev]
      )

    {:ok, %{"tenant_id" => tenant_id}} = SalixAgent.AgentControl.get_record(expected_worker)

    worker_detach_ctx = %{
      agent_id: expected_worker,
      session_id: SalixStore.Ids.new_session_id(),
      group_id: ctx.group_id,
      tenant_id: tenant_id,
      role: "worker",
      guest_policy: :ordinary,
      collaboration_policy: :ordinary,
      home_spaces_enabled: true,
      conversation_id: bound_task_id,
      task_conversation_id: bound_task_id
    }

    activated_detached =
      Jason.decode!(
        SalixAgent.Tools.Loops.create(%{"path" => "/loops/detach.elf"}, worker_detach_ctx)
      )

    assert activated_detached["loop_id"] == detached_loop["id"]
    refute Map.has_key?(activated_detached["config"], "owned_by_widget_id")
    assert {:ok, %{"loop_id" => nil}} = SalixStore.HomeWidgets.get(ctx.group_id, w1["id"])

    # (c) Restarting an unbound ended Loop during a widget-reply turn returns disambiguation error
    {:ok, [standalone_loop]} = SalixStore.Loops.list_by_tasks(ctx.group_id, [standalone_task_id])
    assert {:ok, ended_standalone} = SalixAgent.Loops.end_loop(standalone_loop["id"], "max_runs")
    t_restart_3 = ended_standalone["ended_at"] + 5_000

    ctx_w2_restart =
      build_router_tool_ctx.([w2["id"]], "msg_restart_3", t_restart_3)
      |> Map.put("session_id", router_session_for.(standalone_task_id))

    assert {:error, restart_disambig} =
             call_router.(
               "internal.task.update",
               %{
                 "conversation_id" => standalone_task_id,
                 "command" => "Restart every 30 minutes",
                 "loop" => %{"cadence" => %{"every_minutes" => 30}}
               },
               ctx_w2_restart
             )

    assert restart_disambig =~ w2["id"]
    assert restart_disambig =~ "null"
  end

  test "R3 restart closure, pending conflict, policy symmetry, scheduled/child non-inheritance, and InternalSession->RoundConfig->ImRouter chain",
       ctx do
    prev_task_loops = SystemsRuntime.get_env(:salix_im, :task_loops_mod)
    SystemsRuntime.put_env(:salix_im, :task_loops_mod, SalixAgent.Loops)

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      restore(:salix_im, :task_loops_mod, prev_task_loops)
    end)

    {:ok, [sp]} = SalixStore.HomeSpaces.list(ctx.group_id)

    {:ok, w1} =
      SalixStore.HomeWidgets.create(ctx.group_id, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Card One"
      })

    {:ok, w2} =
      SalixStore.HomeWidgets.create(ctx.group_id, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Card Two"
      })

    {:ok, w_x} =
      SalixStore.HomeWidgets.create(ctx.group_id, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Card X"
      })

    router_session = SalixStore.Ids.new_session_id()

    call_router = fn api, params, tool_ctx ->
      SalixIM.Provider.call_api(ctx.router, "internal", api, %{
        "connect_id" => "internal",
        "tool_call_id" => "tc_" <> SalixStore.Ids.new_message_id(),
        "tool_context" => Map.merge(%{"session_id" => router_session}, tool_ctx),
        "params" => params
      })
    end

    router_session_for = fn conv_id ->
      {:ok, %{"participants" => parts}} =
        Conversations.list_group_conversation_participants(ctx.group_id, conv_id)

      Enum.find(parts, &(&1["agent_id"] == ctx.router))["payload"]["session_id"]
    end

    # 1. TRUE end-to-end chain (NO manual target_widget_ids!):
    #    InternalSession user message with attached home_widget quote -> RoundConfig -> ImRouter.provider_tool_context -> internal.task.create
    t0 = SystemsClock.system_time(:millisecond)
    msg_id = "msg_e2e_real_1"

    human_origin = %{
      "provider" => "internal",
      "source_actor_type" => "user",
      "source_message_id" => msg_id,
      "source_sent_at_ms" => t0
    }

    internal_session =
      SalixAgent.InternalSession.new(ctx.router, router_session)
      |> SalixAgent.InternalSession.apply_events([
        %{
          "type" => "delivery",
          "message_id" => 1,
          "from_queue" => true,
          "role" => "user",
          "content" =>
            "Attached text from home_widget:\n> target_widget_id: #{w1["id"]}\n\nKeep this updated every 15 minutes",
          "source_message_id" => msg_id,
          "trusted_origin" => human_origin,
          "created_at" => t0
        }
      ])

    e2e_ctx =
      %{
        agent_id: ctx.router,
        session_id: router_session,
        group_id: ctx.group_id,
        role: "router",
        guest_policy: :ordinary,
        collaboration_policy: :ordinary,
        home_spaces_enabled: true,
        acting: {:person, human_origin, msg_id},
        source_message_ids: [msg_id],
        trusted_origins: [human_origin]
      }
      |> SalixAgent.RoundConfig.put_activation_target_widget_ids(
        internal_session,
        [msg_id],
        role: "router"
      )
      |> SalixAgent.Tools.ImRouter.provider_tool_context()

    assert e2e_ctx["target_widget_id"] == w1["id"]
    assert e2e_ctx["target_widget_ids"] == [w1["id"]]

    assert {:error, e2e_disambig} =
             call_router.(
               "internal.task.create",
               %{
                 "content" => "Keep this updated every 15 minutes",
                 "runs_on" => %{"kind" => "salix"},
                 "loop" => %{"cadence" => %{"every_minutes" => 15}}
               },
               e2e_ctx
             )

    assert e2e_disambig =~ w1["id"]

    assert {:ok, %{"conversation_id" => task_a}} =
             call_router.(
               "internal.task.create",
               %{
                 "content" => "Keep this updated every 15 minutes",
                 "runs_on" => %{"kind" => "salix"},
                 "loop" => %{
                   "cadence" => %{"every_minutes" => 15},
                   "target_widget_id" => w1["id"]
                 }
               },
               e2e_ctx
             )

    task_a_ses = router_session_for.(task_a)
    {:ok, %{"loop_id" => l_a1}} = SalixStore.HomeWidgets.get(ctx.group_id, w1["id"])
    assert is_binary(l_a1)

    # 2. Pending Loop retry conflict: mismatched target_widget_id OR cadence returns error (NOT fake updated: true)
    assert {:error, _pending_conflict_target} =
             call_router.(
               "internal.task.update",
               %{
                 "conversation_id" => task_a,
                 "command" => "Rebind while still pending",
                 "loop" => %{
                   "cadence" => %{"every_minutes" => 15},
                   "target_widget_id" => w2["id"]
                 }
               },
               Map.put(e2e_ctx, "session_id", task_a_ses)
             )

    assert {:error, _pending_conflict_cadence} =
             call_router.(
               "internal.task.update",
               %{
                 "conversation_id" => task_a,
                 "command" => "Change cadence while still pending",
                 "loop" => %{
                   "cadence" => %{"every_minutes" => 30},
                   "target_widget_id" => w1["id"]
                 }
               },
               Map.put(e2e_ctx, "session_id", task_a_ses)
             )

    # 3. Cross-widget rebind via task.update(target_widget_id: w2): clears w1.loop_id, binds w2, updates source_refs
    assert {:ok, ended_a1} = SalixAgent.Loops.end_loop(l_a1, "max_runs")

    restart_ctx = fn ses, target_ids, msg_id_arg, ts ->
      origin = %{
        "provider" => "internal",
        "source_actor_type" => "user",
        "source_message_id" => msg_id_arg,
        "source_sent_at_ms" => ts
      }

      %{
        agent_id: ctx.router,
        session_id: ses,
        group_id: ctx.group_id,
        role: "router",
        guest_policy: :ordinary,
        collaboration_policy: :ordinary,
        home_spaces_enabled: true,
        acting: {:person, origin, msg_id_arg},
        source_message_ids: [msg_id_arg],
        trusted_origins: [origin],
        target_widget_id: if(length(target_ids) == 1, do: hd(target_ids)),
        target_widget_ids: target_ids
      }
      |> SalixAgent.Tools.ImRouter.provider_tool_context()
      |> Map.put("session_id", ses)
    end

    assert {:ok, %{"updated" => true}} =
             call_router.(
               "internal.task.update",
               %{
                 "conversation_id" => task_a,
                 "command" => "Move monitor to Card Two",
                 "loop" => %{
                   "cadence" => %{"every_minutes" => 20},
                   "target_widget_id" => w2["id"]
                 }
               },
               restart_ctx.(task_a_ses, [], "msg_rebind_1", ended_a1["ended_at"] + 5_000)
             )

    assert {:ok, %{"loop_id" => nil}} = SalixStore.HomeWidgets.get(ctx.group_id, w1["id"])
    assert {:ok, %{"loop_id" => l_a2}} = SalixStore.HomeWidgets.get(ctx.group_id, w2["id"])
    assert is_binary(l_a2) and l_a2 != l_a1
    assert get_in(task(ctx, task_a), ["source_refs", "home_widget_id"]) == w2["id"]

    # 4. Turn pointing at Card X while restarting Task A (bound to w2) omitting target_widget_id -> disambiguates (does NOT silently pick w2!)
    assert {:ok, ended_a2} = SalixAgent.Loops.end_loop(l_a2, "max_runs")

    assert {:error, turn_x_disambig} =
             call_router.(
               "internal.task.update",
               %{
                 "conversation_id" => task_a,
                 "command" => "Restart every 20m",
                 "loop" => %{"cadence" => %{"every_minutes" => 20}}
               },
               restart_ctx.(task_a_ses, [w_x["id"]], "msg_turn_x", ended_a2["ended_at"] + 5_000)
             )

    assert turn_x_disambig =~ w_x["id"]

    # 5. Rebound-away guard: w2 gets bound to Task B -> plain restart of Task A omitting target_widget_id detaches cleanly, NEVER steals w2 or kills Task B!
    assert {:ok, %{"conversation_id" => task_b}} =
             call_router.(
               "internal.task.create",
               %{
                 "content" => "Take over Card Two",
                 "runs_on" => %{"kind" => "salix"},
                 "loop" => %{
                   "cadence" => %{"every_minutes" => 15},
                   "target_widget_id" => w2["id"]
                 }
               },
               %{"session_id" => router_session}
             )

    assert {:ok, %{"loop_id" => l_b1, "source_loop_task_id" => ^task_b}} =
             SalixStore.HomeWidgets.get(ctx.group_id, w2["id"])

    assert {:ok, %{"updated" => true}} =
             call_router.(
               "internal.task.update",
               %{
                 "conversation_id" => task_a,
                 "command" => "Resume Task A independently",
                 "loop" => %{"cadence" => %{"every_minutes" => 25}}
               },
               restart_ctx.(task_a_ses, [], "msg_rebound_away", ended_a2["ended_at"] + 10_000)
             )

    assert {:ok, %{"loop_id" => ^l_b1, "source_loop_task_id" => ^task_b}} =
             SalixStore.HomeWidgets.get(ctx.group_id, w2["id"])

    assert {:ok, %{"status" => "pending"}} = SalixStore.Loops.get(l_b1)
    refute get_in(task(ctx, task_a), ["source_refs", "home_widget_id"])

    # 6. Delete widget -> Loop ends -> task.update omitting target_widget_id auto-detaches AND Worker loop.create activates cleanly!
    {:ok, w_del} =
      SalixStore.HomeWidgets.create(ctx.group_id, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Soon Deleted Card"
      })

    assert {:ok, %{"conversation_id" => task_del}} =
             call_router.(
               "internal.task.create",
               %{
                 "content" => "Watch soon-deleted card",
                 "runs_on" => %{"kind" => "salix"},
                 "loop" => %{
                   "cadence" => %{"every_minutes" => 15},
                   "target_widget_id" => w_del["id"]
                 }
               },
               %{"session_id" => router_session}
             )

    {:ok, %{"loop_id" => l_del_1}} = SalixStore.HomeWidgets.get(ctx.group_id, w_del["id"])
    assert {:ok, _} = SalixStore.HomeWidgets.delete_with_meta(ctx.group_id, w_del["id"])
    assert {:ok, ended_del} = SalixAgent.Loops.end_loop(l_del_1, "widget_archived")

    assert {:ok, %{"updated" => true}} =
             call_router.(
               "internal.task.update",
               %{
                 "conversation_id" => task_del,
                 "command" => "Continue monitoring as standalone",
                 "loop" => %{"cadence" => %{"every_minutes" => 30}}
               },
               restart_ctx.(
                 router_session_for.(task_del),
                 [],
                 "msg_del_restart",
                 ended_del["ended_at"] + 5_000
               )
             )

    refute get_in(task(ctx, task_del), ["source_refs", "home_widget_id"])
    {:ok, [del_restarted_loop]} = SalixStore.Loops.list_by_tasks(ctx.group_id, [task_del])
    refute Map.has_key?(del_restarted_loop["config"], "owned_by_widget_id")

    del_worker = task(ctx, task_del)["task_worker_agent_id"]
    {:ok, %{"tenant_id" => del_tenant}} = SalixAgent.AgentControl.get_record(del_worker)

    {:ok, ev_del} =
      SalixAgent.AgentWorkspace.prepare_write(
        del_worker,
        "/loops/del_restart.elf",
        <<0x7F, ?E, ?L, ?F, 1, 1>>
      )

    {:ok, _} =
      SalixAgent.AgentWorkspace.seed_operation(
        del_worker,
        "del_restart:#{SystemsRuntime.Proc.unique_integer([:positive])}",
        %{},
        [ev_del]
      )

    del_activated =
      Jason.decode!(
        SalixAgent.Tools.Loops.create(
          %{"path" => "/loops/del_restart.elf"},
          %{
            agent_id: del_worker,
            session_id: SalixStore.Ids.new_session_id(),
            group_id: ctx.group_id,
            tenant_id: del_tenant,
            role: "worker",
            guest_policy: :ordinary,
            collaboration_policy: :ordinary,
            home_spaces_enabled: true,
            conversation_id: task_del,
            task_conversation_id: task_del
          }
        )
      )

    assert del_activated["status"] == "active"

    # 7. Policy symmetry: collaboration_policy: "restricted" and guest_policy: "restricted" reject explicit loop.target_widget_id on BOTH task.create and task.update
    for policy_ctx <- [
          %{"collaboration_policy" => "restricted"},
          %{"guest_policy" => "restricted"}
        ] do
      assert {:error, err_create} =
               call_router.(
                 "internal.task.create",
                 %{
                   "content" => "Restricted bind",
                   "runs_on" => %{"kind" => "salix"},
                   "loop" => %{
                     "cadence" => %{"every_minutes" => 15},
                     "target_widget_id" => w_x["id"]
                   }
                 },
                 policy_ctx
               )

      assert err_create =~ "not allowed"

      assert {:error, err_update} =
               call_router.(
                 "internal.task.update",
                 %{
                   "conversation_id" => task_a,
                   "command" => "Restricted rebind",
                   "loop" => %{
                     "cadence" => %{"every_minutes" => 15},
                     "target_widget_id" => w_x["id"]
                   }
                 },
                 Map.merge(
                   restart_ctx.(
                     task_a_ses,
                     [],
                     "msg_restricted_upd",
                     ended_a2["ended_at"] + 20_000
                   ),
                   policy_ctx
                 )
               )

      assert err_update =~ "not allowed"
    end

    # 8. Scheduled Task (schedule != nil) and child Task (parent_task_id != nil) do NOT inherit source_refs["home_widget_id"]
    ctx_wx = %{
      "target_widget_id" => w_x["id"],
      "target_widget_ids" => [w_x["id"]]
    }

    assert {:ok, %{"conversation_id" => sched_task_id}} =
             call_router.(
               "internal.task.create",
               %{
                 "content" => "Scheduled reminder task",
                 "runs_on" => %{"kind" => "salix"},
                 "schedule" => %{"interval_minutes" => 60}
               },
               ctx_wx
             )

    refute get_in(task(ctx, sched_task_id), ["source_refs", "home_widget_id"])

    assert {:ok, %{"conversation_id" => child_task_id}} =
             call_router.(
               "internal.task.create",
               %{
                 "content" => "Child subtask",
                 "runs_on" => %{"kind" => "salix"},
                 "parent_task_id" => task_a
               },
               ctx_wx
             )

    refute get_in(task(ctx, child_task_id), ["source_refs", "home_widget_id"])

    # 9. Task Loop wake propagates payload.loop_incarnation into Worker trusted_origin["loop_incarnation"]
    {:ok, %{"participants" => del_parts}} =
      Conversations.list_group_conversation_participants(ctx.group_id, task_del)

    del_worker_ses =
      Enum.find(del_parts, &(&1["agent_id"] == del_worker))["payload"]["session_id"]

    assert {:ok, :created} =
             ConversationServer.task_loop_wake(
               ctx.group_id,
               task_del,
               %{
                 "group_id" => ctx.group_id,
                 "conversation_id" => task_del,
                 "loop_id" => del_restarted_loop["id"],
                 "agent_id" => del_worker,
                 "session_id" => del_worker_ses
               },
               %{content: "Incarnation wake check", loop_incarnation: 7},
               "loop:#{del_restarted_loop["id"]}:inc7"
             )

    settle_receive({:delivered, ^del_worker, %{trusted_origin: %{"loop_incarnation" => 7}}})

    # 10. Card taken over by an active Schedule after its old Loop ended -> restarting old Task omitting target_widget_id auto-detaches cleanly
    {:ok, w_sched_takeover} =
      SalixStore.HomeWidgets.create(ctx.group_id, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Schedule Takeover Card"
      })

    assert {:ok, %{"conversation_id" => task_takeover}} =
             call_router.(
               "internal.task.create",
               %{
                 "content" => "Monitor before schedule takeover",
                 "runs_on" => %{"kind" => "salix"},
                 "loop" => %{
                   "cadence" => %{"every_minutes" => 15},
                   "target_widget_id" => w_sched_takeover["id"]
                 }
               },
               %{"session_id" => router_session}
             )

    {:ok, %{"loop_id" => l_to_1}} =
      SalixStore.HomeWidgets.get(ctx.group_id, w_sched_takeover["id"])

    assert {:ok, ended_to_1} = SalixAgent.Loops.end_loop(l_to_1, "max_runs")

    # Direct non-Internal ConversationServer.restart_task_loop without detach_widget or target_widget_id preserves source_refs["home_widget_id"]
    assert {:ok, _} =
             ConversationServer.restart_task_loop(
               ctx.group_id,
               task_takeover,
               %{"cadence" => %{"every_minutes" => 20}},
               "Direct restart keeping ref",
               ctx.router,
               "direct-restart-keep-ref",
               ended_to_1["ended_at"] + 5_000
             )

    assert get_in(task(ctx, task_takeover), ["source_refs", "home_widget_id"]) ==
             w_sched_takeover["id"]

    # Now bind an active Schedule to w_sched_takeover; restarting task_takeover via Internal omitting target_widget_id auto-detaches instead of failing :already_bound
    sched_now = SystemsClock.system_time(:millisecond)
    sched_to_id = "sch1_to_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    {:ok, _} =
      SalixStore.Schedules.create(
        %{
          "id" => sched_to_id,
          "receiver" => "agent",
          "agent_id" => ctx.router,
          "session_id" => router_session,
          "prompt" => "active schedule takeover",
          "interval_minutes" => 30,
          "status" => "active",
          "payload" => %{"agent_group_id" => ctx.group_id},
          "created_at" => sched_now,
          "updated_at" => sched_now
        },
        sched_now + 60_000
      )

    {:ok, _} =
      SalixStore.HomeWidgets.update(ctx.group_id, w_sched_takeover["id"], %{
        "schedule_id" => sched_to_id
      })

    assert {:ok, %{"updated" => true}} =
             call_router.(
               "internal.task.update",
               %{
                 "conversation_id" => task_takeover,
                 "command" => "Restart independently after schedule takeover",
                 "loop" => %{"cadence" => %{"every_minutes" => 25}}
               },
               restart_ctx.(
                 router_session_for.(task_takeover),
                 [],
                 "msg_sched_takeover_restart",
                 ended_to_1["ended_at"] + 15_000
               )
             )

    refute get_in(task(ctx, task_takeover), ["source_refs", "home_widget_id"])
    {:ok, [detached_to_loop]} = SalixStore.Loops.list_by_tasks(ctx.group_id, [task_takeover])
    refute Map.has_key?(detached_to_loop["config"], "owned_by_widget_id")

    assert {:ok, %{"schedule_id" => ^sched_to_id, "loop_id" => nil}} =
             SalixStore.HomeWidgets.get(ctx.group_id, w_sched_takeover["id"])
  end

  defmodule InlineCmftDispatcher do
    @moduledoc false
    def maybe_dispatch_staged_delivery(_agent_id, _entry, _opts),
      do: {:cmft_forward, fn -> {:ok, %{"ok" => true}} end}
  end

  defmodule FailingPlacement do
    @moduledoc false
    @behaviour SalixIM.ConversationPlacement

    @impl true
    def ensure_started(group_id, conversation_id, opts) do
      case SystemsRuntime.PersistentTerm.get({__MODULE__, :hook}, nil) do
        fun when is_function(fun, 3) ->
          fun.(group_id, conversation_id, opts)

        _ ->
          SalixIM.ConversationPlacement.LocalFleet.ensure_started(group_id, conversation_id, opts)
      end
    end

    @impl true
    def ensure_group_started(group_id, opts),
      do: SalixIM.ConversationPlacement.LocalFleet.ensure_group_started(group_id, opts)

    @impl true
    def notify_group_conversation_mutation_if_running(group_id, mutation),
      do:
        SalixIM.ConversationPlacement.LocalFleet.notify_group_conversation_mutation_if_running(
          group_id,
          mutation
        )

    @impl true
    def owner?(group_id, conversation_id),
      do: SalixIM.ConversationPlacement.LocalFleet.owner?(group_id, conversation_id)
  end

  defp call_router_api(router, router_session, api, params, tool_ctx) do
    SalixIM.Provider.call_api(router, "internal", api, %{
      "connect_id" => "internal",
      "tool_call_id" => "tc_" <> SalixStore.Ids.new_message_id(),
      "tool_context" => Map.merge(%{"session_id" => router_session}, tool_ctx),
      "params" => params
    })
  end

  defp router_session_for(group_id, router, conv_id) do
    {:ok, %{"participants" => parts}} =
      Conversations.list_group_conversation_participants(group_id, conv_id)

    Enum.find(parts, &(&1["agent_id"] == router))["payload"]["session_id"]
  end

  defp build_restart_ctx(ctx, ses, target_ids, msg_id_arg, ts) do
    origin = %{
      "provider" => "internal",
      "source_actor_type" => "user",
      "source_message_id" => msg_id_arg,
      "source_sent_at_ms" => ts
    }

    %{
      agent_id: ctx.router,
      session_id: ses,
      group_id: ctx.group_id,
      role: "router",
      guest_policy: :ordinary,
      collaboration_policy: :ordinary,
      home_spaces_enabled: true,
      acting: {:person, origin, msg_id_arg},
      source_message_ids: [msg_id_arg],
      trusted_origins: [origin],
      target_widget_id: if(length(target_ids) == 1, do: hd(target_ids)),
      target_widget_ids: target_ids
    }
    |> SalixAgent.Tools.ImRouter.provider_tool_context()
    |> Map.put("session_id", ses)
  end

  test "store-arbitrated restart preserves unstamped pin, transfers shared owner, fences pending retries, and keeps card on restricted turn",
       ctx do
    prev_task_loops = SystemsRuntime.get_env(:salix_im, :task_loops_mod)
    SystemsRuntime.put_env(:salix_im, :task_loops_mod, SalixAgent.Loops)

    on_exit(fn ->
      restore(:salix_im, :task_loops_mod, prev_task_loops)
    end)

    {:ok, [sp]} = SalixStore.HomeSpaces.list(ctx.group_id)
    router_session = SalixStore.Ids.new_session_id()

    # 1a: Unstamped card (pinned to independent Loop via loop_id) omitting target_widget_id on restart migrates while staying unstamped
    {:ok, w_unstamped} =
      SalixStore.HomeWidgets.create(ctx.group_id, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Unstamped Pin Card"
      })

    assert {:ok, %{"conversation_id" => task_indep}} =
             call_router_api(
               ctx.router,
               router_session,
               "internal.task.create",
               %{
                 "content" => "Independent loop later pinned",
                 "runs_on" => %{"kind" => "salix"},
                 "loop" => %{"cadence" => %{"every_minutes" => 15}}
               },
               %{}
             )

    {:ok, [l_indep_1]} = SalixStore.Loops.list_by_tasks(ctx.group_id, [task_indep])
    refute Map.has_key?(l_indep_1["config"], "owned_by_widget_id")

    {:ok, _} =
      SalixStore.HomeWidgets.update(ctx.group_id, w_unstamped["id"], %{
        "loop_id" => l_indep_1["id"]
      })

    assert {:ok, ended_indep_1} = SalixAgent.Loops.end_loop(l_indep_1["id"], "max_runs")

    assert {:ok, %{"updated" => true}} =
             call_router_api(
               ctx.router,
               router_session,
               "internal.task.update",
               %{
                 "conversation_id" => task_indep,
                 "command" => "Resume independent loop",
                 "loop" => %{"cadence" => %{"every_minutes" => 20}}
               },
               build_restart_ctx(
                 ctx,
                 router_session_for(ctx.group_id, ctx.router, task_indep),
                 [],
                 "msg_unstamped_restart",
                 ended_indep_1["ended_at"] + 5_000
               )
             )

    {:ok, [l_indep_2]} = SalixStore.Loops.list_by_tasks(ctx.group_id, [task_indep])
    assert l_indep_2["id"] != l_indep_1["id"]
    refute Map.has_key?(l_indep_2["config"], "owned_by_widget_id")

    assert {:ok, %{"loop_id" => l_indep_2_bound}} =
             SalixStore.HomeWidgets.get(ctx.group_id, w_unstamped["id"])

    assert l_indep_2_bound == l_indep_2["id"]

    # 1b: Shared card primary deleted -> secondary migrates AND receives owned_by_widget_id + source_refs["home_widget_id"]
    {:ok, w_pri} =
      SalixStore.HomeWidgets.create(ctx.group_id, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Primary Shared"
      })

    {:ok, w_sec} =
      SalixStore.HomeWidgets.create(ctx.group_id, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Secondary Shared"
      })

    assert {:ok, %{"conversation_id" => task_shared}} =
             call_router_api(
               ctx.router,
               router_session,
               "internal.task.create",
               %{
                 "content" => "Shared monitor loop",
                 "runs_on" => %{"kind" => "salix"},
                 "loop" => %{
                   "cadence" => %{"every_minutes" => 15},
                   "target_widget_id" => w_pri["id"]
                 }
               },
               %{}
             )

    {:ok, %{"loop_id" => l_sh_1}} = SalixStore.HomeWidgets.get(ctx.group_id, w_pri["id"])
    {:ok, _} = SalixStore.HomeWidgets.update(ctx.group_id, w_sec["id"], %{"loop_id" => l_sh_1})
    assert {:ok, _} = SalixStore.HomeWidgets.delete_with_meta(ctx.group_id, w_pri["id"])
    assert {:ok, ended_sh_1} = SalixAgent.Loops.end_loop(l_sh_1, "max_runs")

    assert {:ok, %{"updated" => true}} =
             call_router_api(
               ctx.router,
               router_session,
               "internal.task.update",
               %{
                 "conversation_id" => task_shared,
                 "command" => "Continue shared monitor",
                 "loop" => %{"cadence" => %{"every_minutes" => 25}}
               },
               build_restart_ctx(
                 ctx,
                 router_session_for(ctx.group_id, ctx.router, task_shared),
                 [],
                 "msg_shared_restart",
                 ended_sh_1["ended_at"] + 5_000
               )
             )

    {:ok, [l_sh_2]} = SalixStore.Loops.list_by_tasks(ctx.group_id, [task_shared])
    assert l_sh_2["id"] != l_sh_1
    assert l_sh_2["config"]["owned_by_widget_id"] == w_sec["id"]

    assert {:ok, %{"loop_id" => l_sh_2_id}} =
             SalixStore.HomeWidgets.get(ctx.group_id, w_sec["id"])

    assert l_sh_2_id == l_sh_2["id"]
    assert get_in(task(ctx, task_shared), ["source_refs", "home_widget_id"]) == w_sec["id"]

    # 1c: idempotent omitted retry on pending Loop succeeds, while explicit null / other widget / changed `until` conflict
    assert {:ok, %{"updated" => true}} =
             call_router_api(
               ctx.router,
               router_session,
               "internal.task.update",
               %{
                 "conversation_id" => task_shared,
                 "command" => "Continue shared monitor (idempotent retry)",
                 "loop" => %{"cadence" => %{"every_minutes" => 25}}
               },
               build_restart_ctx(
                 ctx,
                 router_session_for(ctx.group_id, ctx.router, task_shared),
                 [],
                 "msg_pending_idempotent_omit",
                 ended_sh_1["ended_at"] + 5_500
               )
             )

    {:ok, [l_sh_2_retry]} = SalixStore.Loops.list_by_tasks(ctx.group_id, [task_shared])
    assert l_sh_2_retry["id"] == l_sh_2["id"]
    assert l_sh_2_retry["config"]["owned_by_widget_id"] == w_sec["id"]

    assert {:error, detach_conflict_err} =
             call_router_api(
               ctx.router,
               router_session,
               "internal.task.update",
               %{
                 "conversation_id" => task_shared,
                 "command" => "Detach while still pending",
                 "loop" => %{
                   "cadence" => %{"every_minutes" => 25},
                   "target_widget_id" => nil
                 }
               },
               build_restart_ctx(
                 ctx,
                 router_session_for(ctx.group_id, ctx.router, task_shared),
                 [],
                 "msg_pending_detach_conflict",
                 ended_sh_1["ended_at"] + 5_600
               )
             )

    assert detach_conflict_err =~ "conflict" or detach_conflict_err =~ "already"

    assert {:error, rebind_conflict_err} =
             call_router_api(
               ctx.router,
               router_session,
               "internal.task.update",
               %{
                 "conversation_id" => task_shared,
                 "command" => "Rebind to another widget while still pending",
                 "loop" => %{
                   "cadence" => %{"every_minutes" => 25},
                   "target_widget_id" => w_unstamped["id"]
                 }
               },
               build_restart_ctx(
                 ctx,
                 router_session_for(ctx.group_id, ctx.router, task_shared),
                 [],
                 "msg_pending_rebind_conflict",
                 ended_sh_1["ended_at"] + 5_700
               )
             )

    assert rebind_conflict_err =~ "conflict" or rebind_conflict_err =~ "already"

    assert {:error, stop_conflict_err} =
             call_router_api(
               ctx.router,
               router_session,
               "internal.task.update",
               %{
                 "conversation_id" => task_shared,
                 "command" => "Change stop condition while pending",
                 "loop" => %{
                   "cadence" => %{"every_minutes" => 25},
                   "until" => "when all checks pass"
                 }
               },
               build_restart_ctx(
                 ctx,
                 router_session_for(ctx.group_id, ctx.router, task_shared),
                 [],
                 "msg_pending_stop_conflict",
                 ended_sh_1["ended_at"] + 6_000
               )
             )

    assert stop_conflict_err =~ "conflict" or stop_conflict_err =~ "already"

    # 1d: Restricted turn omitting target_widget_id on restart does NOT detach or break card
    assert {:ok, ended_sh_2} = SalixAgent.Loops.end_loop(l_sh_2["id"], "max_runs")

    restricted_restart_ctx =
      build_restart_ctx(
        ctx,
        router_session_for(ctx.group_id, ctx.router, task_shared),
        [],
        "msg_restricted_keep",
        ended_sh_2["ended_at"] + 5_000
      )
      |> Map.put("guest_policy", "restricted")

    assert {:ok, %{"updated" => true}} =
             call_router_api(
               ctx.router,
               router_session,
               "internal.task.update",
               %{
                 "conversation_id" => task_shared,
                 "command" => "Restricted resume keeping existing widget",
                 "loop" => %{"cadence" => %{"every_minutes" => 30}}
               },
               restricted_restart_ctx
             )

    {:ok, [l_sh_3]} = SalixStore.Loops.list_by_tasks(ctx.group_id, [task_shared])
    assert l_sh_3["id"] != l_sh_2["id"]
    assert l_sh_3["config"]["owned_by_widget_id"] == w_sec["id"]

    assert {:ok, %{"loop_id" => l_sh_3_id}} =
             SalixStore.HomeWidgets.get(ctx.group_id, w_sec["id"])

    assert l_sh_3_id == l_sh_3["id"]
  end

  test "actor-serialized restart rejections (stale timestamp and deactivated worker) commit no new Loop row",
       ctx do
    prev_task_loops = SystemsRuntime.get_env(:salix_im, :task_loops_mod)
    SystemsRuntime.put_env(:salix_im, :task_loops_mod, SalixAgent.Loops)

    on_exit(fn ->
      restore(:salix_im, :task_loops_mod, prev_task_loops)
    end)

    {:ok, [sp]} = SalixStore.HomeSpaces.list(ctx.group_id)
    router_session = SalixStore.Ids.new_session_id()

    {:ok, w_actor} =
      SalixStore.HomeWidgets.create(ctx.group_id, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Actor Guard Card"
      })

    assert {:ok, %{"conversation_id" => task_id}} =
             call_router_api(
               ctx.router,
               router_session,
               "internal.task.create",
               %{
                 "content" => "Actor guard monitor",
                 "runs_on" => %{"kind" => "salix"},
                 "loop" => %{
                   "cadence" => %{"every_minutes" => 15},
                   "target_widget_id" => w_actor["id"]
                 }
               },
               %{}
             )

    {:ok, [l1]} = SalixStore.Loops.list_by_tasks(ctx.group_id, [task_id])
    assert {:ok, ended_l1} = SalixAgent.Loops.end_loop(l1["id"], "max_runs")

    # 1. human_at <= ended_at fails restart_allowed inside ConversationActor before request_loop runs
    assert {:error, _stale_restart_err} =
             call_router_api(
               ctx.router,
               router_session,
               "internal.task.update",
               %{
                 "conversation_id" => task_id,
                 "command" => "Stale restart timestamp",
                 "loop" => %{"cadence" => %{"every_minutes" => 35}}
               },
               build_restart_ctx(
                 ctx,
                 router_session_for(ctx.group_id, ctx.router, task_id),
                 [],
                 "msg_actor_reject_stale",
                 ended_l1["ended_at"] - 1_000
               )
             )

    {:ok, [still_ended_1]} = SalixStore.Loops.list_by_tasks(ctx.group_id, [task_id])
    assert still_ended_1["id"] == l1["id"]
    assert still_ended_1["status"] == "ended"

    # 2. Deactivated Worker participant fails inside Actor without committing a new Loop row
    {:ok, %{"participants" => parts}} =
      Conversations.list_group_conversation_participants(ctx.group_id, task_id)

    worker_ptp = Enum.find(parts, &(&1["role_label"] == "worker"))

    assert {:ok, _} =
             ConversationServer.deactivate_group_conversation_participant(
               ctx.group_id,
               task_id,
               worker_ptp["participant_id"]
             )

    assert {:error, _missing_worker_err} =
             call_router_api(
               ctx.router,
               router_session,
               "internal.task.update",
               %{
                 "conversation_id" => task_id,
                 "command" => "Restart with no active worker",
                 "loop" => %{"cadence" => %{"every_minutes" => 35}}
               },
               build_restart_ctx(
                 ctx,
                 router_session_for(ctx.group_id, ctx.router, task_id),
                 [],
                 "msg_actor_reject_worker",
                 ended_l1["ended_at"] + 10_000
               )
             )

    {:ok, [still_ended_2]} = SalixStore.Loops.list_by_tasks(ctx.group_id, [task_id])
    assert still_ended_2["id"] == l1["id"]
    assert still_ended_2["status"] == "ended"
  end

  test "TaskConversationInput preserves pending Loop on create_task failures (timeout, commit_indeterminate, rejection) and idempotent retry reuses it",
       ctx do
    prev_task_loops = SystemsRuntime.get_env(:salix_im, :task_loops_mod)
    prev_placement = SystemsRuntime.get_env(:salix_im, :conversation_placement)
    SystemsRuntime.put_env(:salix_im, :task_loops_mod, SalixAgent.Loops)
    SystemsRuntime.put_env(:salix_im, :conversation_placement, FailingPlacement)

    on_exit(fn ->
      SystemsRuntime.PersistentTerm.erase({FailingPlacement, :hook})
      restore(:salix_im, :task_loops_mod, prev_task_loops)
      restore(:salix_im, :conversation_placement, prev_placement)
    end)

    {:ok, [sp]} = SalixStore.HomeSpaces.list(ctx.group_id)

    make_tci_attrs = fn req_id, widget_id ->
      %{
        "content" => "Create loop task for #{req_id}",
        "client_request_id" => req_id,
        "schedule" => %{"schedule_id" => nil, "command" => "Create loop task for #{req_id}"},
        "loop" => %{
          "cadence" => %{"every_minutes" => 15},
          "target_widget_id" => widget_id
        },
        "initial_message_attrs" => %{
          "kind" => "message",
          "actor_type" => "agent",
          "agent_id" => ctx.router,
          "content" => "Create loop task for #{req_id}",
          "metadata" => %{"message_type" => "task_command"},
          "client_request_id" => "delegate-" <> req_id
        }
      }
    end

    for {label, err_reason} <- [
          {"timeout", {:owner_unreachable, "owner", :timeout}},
          {"indeterminate", :commit_indeterminate},
          {"rejection", :invalid_conversation_create_request}
        ] do
      {:ok, widget} =
        SalixStore.HomeWidgets.create(ctx.group_id, %{
          "space_id" => sp["id"],
          "kind" => "custom_ui",
          "title" => "TCI #{label} Card"
        })

      req_id = "tci-#{label}-1"

      {:ok, conv_id} =
        ConversationServer.reserve_task_conversation_id(ctx.group_id, ctx.router, ctx.worker, %{
          "client_request_id" => req_id
        })

      SystemsRuntime.PersistentTerm.put({FailingPlacement, :hook}, fn gid, cid, opts ->
        if cid == conv_id do
          {:error, err_reason}
        else
          SalixIM.ConversationPlacement.LocalFleet.ensure_started(gid, cid, opts)
        end
      end)

      assert {:error, ^err_reason} =
               SalixIM.TaskConversationInput.create_with_id(
                 ctx.group_id,
                 conv_id,
                 ctx.router,
                 ctx.worker,
                 make_tci_attrs.(req_id, widget["id"])
               )

      {:ok, [pending_loop]} = SalixStore.Loops.list_by_tasks(ctx.group_id, [conv_id])
      assert pending_loop["status"] == "pending"

      assert {:ok, %{"loop_id" => bound_loop_id}} =
               SalixStore.HomeWidgets.get(ctx.group_id, widget["id"])

      assert bound_loop_id == pending_loop["id"]

      # Idempotent retry on the same conversation_id succeeds and reuses the exact same pending Loop
      SystemsRuntime.PersistentTerm.erase({FailingPlacement, :hook})

      assert {:ok, %{"conversation_id" => ^conv_id}} =
               SalixIM.TaskConversationInput.create_with_id(
                 ctx.group_id,
                 conv_id,
                 ctx.router,
                 ctx.worker,
                 make_tci_attrs.(req_id, widget["id"])
               )

      {:ok, [reused_loop]} = SalixStore.Loops.list_by_tasks(ctx.group_id, [conv_id])
      assert reused_loop["id"] == pending_loop["id"]
    end
  end

  test "worker child internal.task.create does not inherit parent source_refs home_widget_id",
       ctx do
    prev_task_loops = SystemsRuntime.get_env(:salix_im, :task_loops_mod)
    SystemsRuntime.put_env(:salix_im, :task_loops_mod, SalixAgent.Loops)

    on_exit(fn ->
      restore(:salix_im, :task_loops_mod, prev_task_loops)
    end)

    {:ok, [sp]} = SalixStore.HomeSpaces.list(ctx.group_id)
    router_session = SalixStore.Ids.new_session_id()

    {:ok, w_parent} =
      SalixStore.HomeWidgets.create(ctx.group_id, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Parent Widget Card"
      })

    assert {:ok, %{"conversation_id" => parent_task_id}} =
             call_router_api(
               ctx.router,
               router_session,
               "internal.task.create",
               %{
                 "content" => "Parent task bound to widget",
                 "runs_on" => %{"kind" => "salix"}
               },
               %{
                 "target_widget_id" => w_parent["id"],
                 "target_widget_ids" => [w_parent["id"]]
               }
             )

    assert get_in(task(ctx, parent_task_id), ["source_refs", "home_widget_id"]) == w_parent["id"]

    parent_worker = task(ctx, parent_task_id)["task_worker_agent_id"]

    {:ok, %{"participants" => parent_parts}} =
      Conversations.list_group_conversation_participants(ctx.group_id, parent_task_id)

    parent_worker_ses =
      Enum.find(parent_parts, &(&1["agent_id"] == parent_worker))["payload"]["session_id"]

    assert {:ok, %{"conversation_id" => worker_child_id}} =
             SalixIM.Provider.call_api(parent_worker, "internal", "internal.task.create", %{
               "connect_id" => "internal",
               "tool_call_id" => "tc_worker_child_" <> SalixStore.Ids.new_message_id(),
               "tool_context" => %{
                 "session_id" => parent_worker_ses,
                 "task_conversation_id" => parent_task_id,
                 "target_widget_id" => w_parent["id"],
                 "target_widget_ids" => [w_parent["id"]]
               },
               "params" => %{
                 "content" => "Subtask spawned by worker",
                 "runs_on" => %{"kind" => "salix"}
               }
             })

    refute get_in(task(ctx, worker_child_id), ["source_refs", "home_widget_id"])
  end

  test "ConversationDelivery.materialize_agent (string and list blocks) flows through ExternalToolCall to Internal disambiguation",
       ctx do
    prev_task_loops = SystemsRuntime.get_env(:salix_im, :task_loops_mod)
    prev_cmft = SystemsRuntime.get_env(:salix_agent, :cmft_inbound_dispatcher)
    prev_im_provider = SystemsRuntime.get_env(:salix_agent, :im_provider_mod)
    SystemsRuntime.put_env(:salix_im, :task_loops_mod, SalixAgent.Loops)

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      restore(:salix_im, :task_loops_mod, prev_task_loops)
      restore(:salix_agent, :cmft_inbound_dispatcher, prev_cmft)
      restore(:salix_agent, :im_provider_mod, prev_im_provider)
    end)

    {:ok, [sp]} = SalixStore.HomeSpaces.list(ctx.group_id)

    {:ok, w_ext} =
      SalixStore.HomeWidgets.create(ctx.group_id, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "External Delivery Card"
      })

    ext_session = SalixStore.Ids.new_session_id()
    ext_now = SystemsClock.system_time(:millisecond)

    delivery_rec = %{
      "agent_group_id" => ctx.group_id,
      "conversation_id" => SalixStore.Ids.new_conversation_id(),
      "conversation_kind" => "user_chat",
      "participant_id" => SalixStore.Ids.new_participant_id(),
      "participant_agent_id" => ctx.router,
      "participant_role_label" => "router",
      "participant_payload" => %{"session_id" => ext_session},
      "source_actor_type" => "user",
      "source_participant_id" => SalixStore.Ids.new_participant_id(),
      "message_id" => SalixStore.Ids.new_message_id(),
      "message_seq" => 1,
      "message_created_at" => ext_now,
      "message_content" =>
        "Attached text from home_widget:\n> target_widget_id: #{w_ext["id"]}\n\nRefresh this card every 20 minutes",
      "message_metadata" => %{}
    }

    assert {:ok, materialized_agent, materialized_payload, materialized_opts} =
             SalixIM.ConversationDelivery.materialize_agent(delivery_rec)

    assert materialized_agent == ctx.router
    assert materialized_payload.trusted_origin["target_widget_id"] == w_ext["id"]
    assert materialized_payload.trusted_origin["target_widget_ids"] == [w_ext["id"]]

    source_msg_id = Keyword.fetch!(materialized_opts, :source_message_id)

    SystemsRuntime.put_env(:salix_agent, :cmft_inbound_dispatcher, InlineCmftDispatcher)
    SystemsRuntime.put_env(:salix_agent, :im_provider_mod, SalixIM.Provider)

    assert {:ok, :committed, []} =
             SalixAgent.AgentActor.SessionDelivery.stage(
               ctx.router,
               %{
                 source_message_id: source_msg_id,
                 payload: Map.merge(materialized_payload, %{kind: "user", role: "user"})
               },
               cmft_check: true
             )

    assert {:ok, %{error: true, content: ext_disambig_err}} =
             SalixAgent.ExternalToolCall.execute(
               ctx.router,
               ext_session,
               "im_api.internal.task.create",
               %{
                 "connect_id" => "internal",
                 "content" => "Refresh this card every 20 minutes",
                 "runs_on" => %{"kind" => "salix"},
                 "loop" => %{"cadence" => %{"every_minutes" => 20}}
               },
               role: "router",
               source_message_ids: [source_msg_id],
               requester_source_message_ids: [source_msg_id],
               origins: %{source_msg_id => materialized_payload.trusted_origin}
             )

    assert ext_disambig_err =~ w_ext["id"]
    assert ext_disambig_err =~ "External Delivery Card"
    assert ext_disambig_err =~ "null"

    # List-block message_content (e.g., attachments + multi-block human reply) also seals target_widget_ids in ConversationDelivery
    list_delivery_rec = %{
      delivery_rec
      | "message_id" => SalixStore.Ids.new_message_id(),
        "message_seq" => 2,
        "message_content" => [
          %{
            "type" => "text",
            "text" => "Attached text from home_widget:\n> target_widget_id: #{w_ext["id"]}"
          },
          %{"type" => "text", "text" => "Refresh this card every 20 minutes"}
        ]
    }

    assert {:ok, list_agent, list_payload, _list_opts} =
             SalixIM.ConversationDelivery.materialize_agent(list_delivery_rec)

    assert list_agent == ctx.router
    assert list_payload.trusted_origin["target_widget_id"] == w_ext["id"]
    assert list_payload.trusted_origin["target_widget_ids"] == [w_ext["id"]]
  end

  test "pure message validation rejects malformed serialized block strings before mutating Loops on task.create and task.update; non-loop single-widget tasks seal content_only write mode",
       ctx do
    prev_task_loops = SystemsRuntime.get_env(:salix_im, :task_loops_mod)
    SystemsRuntime.put_env(:salix_im, :task_loops_mod, SalixAgent.Loops)

    on_exit(fn ->
      restore(:salix_im, :task_loops_mod, prev_task_loops)
    end)

    {:ok, [sp]} = SalixStore.HomeSpaces.list(ctx.group_id)
    router_session = SalixStore.Ids.new_session_id()

    {:ok, w_bad_create} =
      SalixStore.HomeWidgets.create(ctx.group_id, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Bad Create Guard"
      })

    malformed_blocks = Jason.encode!([%{"type" => "text", "text" => "bad serialized block"}])

    # 1. task.create with loop + target_widget_id rejects malformed initial command BEFORE creating a pending Loop
    {:ok, loops_before_create} = SalixStore.Loops.list_by_agent(ctx.worker)

    assert {:error, create_err} =
             call_router_api(
               ctx.router,
               router_session,
               "internal.task.create",
               %{
                 "content" => malformed_blocks,
                 "runs_on" => %{"kind" => "salix"},
                 "loop" => %{
                   "cadence" => %{"every_minutes" => 15},
                   "target_widget_id" => w_bad_create["id"]
                 }
               },
               %{}
             )

    assert create_err =~ "JSON-encoded content block array"

    {:ok, loops_after_create} = SalixStore.Loops.list_by_agent(ctx.worker)
    assert length(loops_after_create) == length(loops_before_create)

    assert {:ok, %{"loop_id" => nil}} =
             SalixStore.HomeWidgets.get(ctx.group_id, w_bad_create["id"])

    # 2. task.update restart rejects malformed command BEFORE creating/restarting a Loop or mutating Task/Widget
    {:ok, w_bad_restart} =
      SalixStore.HomeWidgets.create(ctx.group_id, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Bad Restart Guard"
      })

    assert {:ok, %{"conversation_id" => task_id}} =
             call_router_api(
               ctx.router,
               router_session,
               "internal.task.create",
               %{
                 "content" => "Monitor card cleanly",
                 "runs_on" => %{"kind" => "salix"},
                 "loop" => %{
                   "cadence" => %{"every_minutes" => 15},
                   "target_widget_id" => w_bad_restart["id"]
                 }
               },
               %{}
             )

    # Loop Task MUST NOT stamp home_widget_write_mode
    created_task = task(ctx, task_id)
    assert get_in(created_task, ["source_refs", "home_widget_id"]) == w_bad_restart["id"]
    refute get_in(created_task, ["source_refs", "home_widget_write_mode"])

    {:ok, [loop_row]} = SalixStore.Loops.list_by_tasks(ctx.group_id, [task_id])
    loop_id = loop_row["id"]
    {:ok, _} = SalixAgent.Loops.end_loop(loop_id, "max_runs")
    assert {:ok, :ended} = ended(ctx, task_id, "max_runs", %{})
    assert task(ctx, task_id)["status"] == "completed"
    {:ok, ended_before} = SalixStore.Loops.get(loop_id)
    now_ack = SystemsClock.system_time(:millisecond)

    {1, _} =
      SalixStore.Repo.insert_all("agent_loop_acks", [
        %{loop_id: loop_id, event_id: "evt_preserve_1", acked_at: now_ack}
      ])

    assert SalixStore.Loops.acked?(loop_id, "evt_preserve_1")

    later_ts = (ended_before["ended_at"] || SystemsClock.system_time(:millisecond)) + 10_000

    assert {:error, restart_err} =
             call_router_api(
               ctx.router,
               router_session,
               "internal.task.update",
               %{
                 "conversation_id" => task_id,
                 "command" => malformed_blocks,
                 "loop" => %{
                   "cadence" => %{"every_minutes" => 30},
                   "target_widget_id" => w_bad_restart["id"]
                 }
               },
               build_restart_ctx(
                 ctx,
                 router_session_for(ctx.group_id, ctx.router, task_id),
                 [],
                 "msg_bad_restart_blocks",
                 later_ts
               )
             )

    assert restart_err =~ "JSON-encoded content block array"

    {:ok, ended_after} = SalixStore.Loops.get(loop_id)

    assert Map.delete(ended_after, "task_settle_pending") ==
             Map.delete(ended_before, "task_settle_pending")

    assert SalixStore.Loops.acked?(loop_id, "evt_preserve_1")
    assert task(ctx, task_id)["status"] == "completed"

    assert {:ok, %{"loop_id" => ^loop_id}} =
             SalixStore.HomeWidgets.get(ctx.group_id, w_bad_restart["id"])

    # 3. Non-loop single-widget task seals home_widget_write_mode: "content_only" on source_refs
    {:ok, w_content_only} =
      SalixStore.HomeWidgets.create(ctx.group_id, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "One-Shot Edit Card"
      })

    assert {:ok, %{"conversation_id" => edit_task_id}} =
             call_router_api(
               ctx.router,
               router_session,
               "internal.task.create",
               %{
                 "content" => "Polish the title on this card",
                 "runs_on" => %{"kind" => "salix"}
               },
               %{
                 "target_widget_id" => w_content_only["id"],
                 "target_widget_ids" => [w_content_only["id"]]
               }
             )

    edit_task = task(ctx, edit_task_id)
    assert get_in(edit_task, ["source_refs", "home_widget_id"]) == w_content_only["id"]
    assert get_in(edit_task, ["source_refs", "home_widget_write_mode"]) == "content_only"
  end

  test "loop.quiet after task_worker_nudge records original wake seq, unlocks ordinary Loop Task decide_check, and rejects unsafe mixes",
       ctx do
    # Ordinary (non-preset) Loop Task
    id = create_task(ctx, "ordinary-loop", %{"cadence" => %{"every_minutes" => 30}}, false)

    {:ok, %{"participants" => participants}} =
      Conversations.list_group_conversation_participants(ctx.group_id, id)

    worker_pid = Enum.find(participants, &(&1["agent_id"] == ctx.worker))["participant_id"]
    worker_sess = worker_session(ctx, id)
    {:ok, owner_pid} = SalixIM.ConversationPlacement.ensure_started(ctx.group_id, id)

    append_nudge = fn key, content, epoch_seq, issue ->
      caller = self()
      prev_watch = :sys.get_state(owner_pid).worker_watch_pid
      :sys.replace_state(owner_pid, &%{&1 | worker_watch_pid: caller})

      try do
        SalixIM.ConversationActor.send_system_message(owner_pid, worker_pid, %{
          "idempotency_key" => key,
          "role_label" => "runtime",
          "content" => content,
          "metadata" => %{
            "message_type" => SalixIM.TaskWorkerWatch.nudge_type(),
            "task_worker_watch" => %{
              "epoch_seq" => epoch_seq,
              "issue" => issue,
              "target_participant_id" => worker_pid
            }
          }
        })
      after
        :sys.replace_state(owner_pid, &%{&1 | worker_watch_pid: prev_watch})
      end
    end

    # First settle the initial task_command with a worker reply so the only open delegation is a Loop wake.
    assert {:ok, _reply} =
             ConversationServer.append_group_conversation_message(ctx.group_id, id, %{
               "actor_type" => "agent",
               "agent_id" => ctx.worker,
               "content" => "Loop installed and running.",
               "client_request_id" => "a4-initial-reply"
             })

    assert {:ok, :created} = wake(ctx, id, "loop:lop_a4:run-1", "poll check")

    {:ok, msgs_after_wake} =
      Conversations.list_group_conversation_messages(ctx.group_id, id, limit: 50)

    wake_msg = Enum.find(msgs_after_wake, &(&1["source_message_id"] == "loop:lop_a4:run-1"))
    wake_seq = wake_msg["seq"]

    # Append a normal (issue: nil) task_worker_nudge targeting epoch_seq == wake_seq.
    assert {:ok, nudge_msg} =
             append_nudge.(
               "task-worker-watch:nudge:#{wake_seq}",
               SalixIM.TaskWorkerWatch.nudge_content(nil, quiet_wakes_only?: true),
               wake_seq,
               nil
             )

    assert nudge_msg["seq"] > wake_seq

    {:ok, nudge_source} =
      SalixIM.ConversationSourceIdentity.encode(id, nudge_msg["message_id"], worker_pid)

    # Calling task_loop_quiet with the nudge source records wake_seq (NOT nudge_msg["seq"]).
    assert {:ok, ^wake_seq} =
             ConversationServer.task_loop_quiet(ctx.group_id, id, ctx.worker, worker_sess, [
               nudge_source
             ])

    record = task(ctx, id)
    assert get_in(record, ["metadata", "task_loop_quiet", worker_pid]) == wake_seq

    # Replay is idempotent and monotonic.
    assert {:ok, ^wake_seq} =
             ConversationServer.task_loop_quiet(ctx.group_id, id, ctx.worker, worker_sess, [
               nudge_source
             ])

    assert get_in(task(ctx, id), ["metadata", "task_loop_quiet", worker_pid]) == wake_seq

    # StationTaskWatch.decide_check returns :quiet for this ordinary (non-preset) Loop Task.
    {:ok, all_msgs} =
      Conversations.list_group_conversation_messages(ctx.group_id, id, limit: 50)

    watch_state = %{
      worker_agent_id: ctx.worker,
      worker_participant_id: worker_pid,
      loop_router_agent_id: ctx.router,
      router_agent_id: ctx.router,
      preset_reflection?: false,
      pending: %{epoch: wake_seq}
    }

    assert :quiet = SalixIM.StationTaskWatch.decide_check(all_msgs, watch_state, record)

    # If an open worker_obligation exists after quiet, decide_check must NOT return :quiet.
    ob_state =
      Map.put(watch_state, :worker_obligations, %{
        worker_pid => %{
          "seq" => nudge_msg["seq"] + 5,
          "at" => SystemsClock.system_time(:millisecond),
          "message_id" => "msg_ob_after"
        }
      })

    assert {:unanswered, _, _, _} =
             SalixIM.StationTaskWatch.decide_check(all_msgs, ob_state, record)

    # An older persisted non-quiet / out-of-window obligation (ob_seq < wake_seq) must also block :quiet.
    tail_without_old_ob = Enum.filter(all_msgs, &(&1["seq"] >= wake_seq))

    assert :quiet =
             SalixIM.StationTaskWatch.decide_check(tail_without_old_ob, watch_state, record)

    old_ob_state =
      Map.put(watch_state, :worker_obligations, %{
        worker_pid => %{
          "seq" => max(wake_seq - 1, 1),
          "at" => SystemsClock.system_time(:millisecond),
          "message_id" => "msg_ob_before_window"
        }
      })

    assert {:unanswered, _, _, _} =
             SalixIM.StationTaskWatch.decide_check(tail_without_old_ob, old_ob_state, record)

    # Negative 1: nudge with non-nil issue ("input_round_budget_parked") must be rejected.
    assert {:ok, parked_nudge} =
             append_nudge.(
               "task-worker-watch:nudge:parked:#{wake_seq}",
               SalixIM.TaskWorkerWatch.nudge_content("input_round_budget_parked"),
               wake_seq,
               "input_round_budget_parked"
             )

    {:ok, parked_source} =
      SalixIM.ConversationSourceIdentity.encode(id, parked_nudge["message_id"], worker_pid)

    assert {:error, :not_quiet} =
             ConversationServer.task_loop_quiet(ctx.group_id, id, ctx.worker, worker_sess, [
               parked_source
             ])

    # Negative 2: nudge pointing to a lifecycle notice must be rejected.
    assert {:ok, :created} = wake(ctx, id, "loop:lop_a4:lifecycle:paused", "loop paused")

    {:ok, msgs_lifecycle} =
      Conversations.list_group_conversation_messages(ctx.group_id, id, limit: 50)

    lifecycle_msg =
      Enum.find(msgs_lifecycle, &(&1["source_message_id"] == "loop:lop_a4:lifecycle:paused"))

    assert {:ok, lifecycle_nudge} =
             append_nudge.(
               "task-worker-watch:nudge:lifecycle:#{lifecycle_msg["seq"]}",
               SalixIM.TaskWorkerWatch.nudge_content(nil),
               lifecycle_msg["seq"],
               nil
             )

    {:ok, lifecycle_source} =
      SalixIM.ConversationSourceIdentity.encode(id, lifecycle_nudge["message_id"], worker_pid)

    assert {:error, :not_quiet} =
             ConversationServer.task_loop_quiet(ctx.group_id, id, ctx.worker, worker_sess, [
               lifecycle_source
             ])

    # Negative 3: nudge for a quiet_wake when a human follow-up is also open must be rejected.
    assert {:ok, _reply2} =
             ConversationServer.append_group_conversation_message(ctx.group_id, id, %{
               "actor_type" => "agent",
               "agent_id" => ctx.worker,
               "content" => "Acknowledged pause.",
               "client_request_id" => "a4-reply-2"
             })

    assert {:ok, :created} = wake(ctx, id, "loop:lop_a4:run-2", "poll check 2")

    assert {:ok, _user_part} =
             ConversationServer.ensure_group_conversation_user_participant(ctx.group_id, id, %{
               "user_id" => "usr_human_a4",
               "display_name" => "Human"
             })

    assert {:ok, _human_msg} =
             ConversationServer.append_group_conversation_message(ctx.group_id, id, %{
               "actor_type" => "user",
               "user_id" => "usr_human_a4",
               "content" => "Please also check staging",
               "delivery_filter" => %{"participant_ids" => [worker_pid]},
               "client_request_id" => "a4-human-followup"
             })

    {:ok, msgs_mixed} =
      Conversations.list_group_conversation_messages(ctx.group_id, id, limit: 50)

    wake2_msg = Enum.find(msgs_mixed, &(&1["source_message_id"] == "loop:lop_a4:run-2"))

    assert {:ok, mixed_nudge} =
             append_nudge.(
               "task-worker-watch:nudge:mixed:#{wake2_msg["seq"]}",
               SalixIM.TaskWorkerWatch.nudge_content(nil),
               wake2_msg["seq"],
               nil
             )

    {:ok, mixed_source} =
      SalixIM.ConversationSourceIdentity.encode(id, mixed_nudge["message_id"], worker_pid)

    assert {:error, :not_quiet} =
             ConversationServer.task_loop_quiet(ctx.group_id, id, ctx.worker, worker_sess, [
               mixed_source
             ])

    # Negative 4: persisted open human/Router obligation outside the recent message window must still reject loop.quiet.
    assert {:ok, _reply3} =
             ConversationServer.append_group_conversation_message(ctx.group_id, id, %{
               "actor_type" => "agent",
               "agent_id" => ctx.worker,
               "content" => "Settled previous follow-up.",
               "client_request_id" => "a4-reply-3"
             })

    assert {:ok, :created} = wake(ctx, id, "loop:lop_a4:run-3", "poll check 3")

    {:ok, msgs_ob} =
      Conversations.list_group_conversation_messages(ctx.group_id, id, limit: 50)

    wake3_msg = Enum.find(msgs_ob, &(&1["source_message_id"] == "loop:lop_a4:run-3"))

    assert {:ok, ob_nudge} =
             append_nudge.(
               "task-worker-watch:nudge:persisted-ob:#{wake3_msg["seq"]}",
               SalixIM.TaskWorkerWatch.nudge_content(nil, quiet_wakes_only?: true),
               wake3_msg["seq"],
               nil
             )

    {:ok, ob_nudge_source} =
      SalixIM.ConversationSourceIdentity.encode(id, ob_nudge["message_id"], worker_pid)

    # Persist an unanswered obligation whose seq is > settled floor and absent from the 200-message hot window.
    store_pid = :sys.get_state(owner_pid).store_pid

    update_store_rec = fn fun ->
      caller = self()
      prev_owner = :sys.get_state(store_pid).owner
      :sys.replace_state(store_pid, &%{&1 | owner: caller})

      try do
        SalixIM.ConversationStore.update_with_previous(store_pid, fun)
      after
        :sys.replace_state(store_pid, &%{&1 | owner: prev_owner})
      end
    end

    assert {:ok, _prev, _updated} =
             update_store_rec.(fn rec ->
               meta = Map.get(rec, "metadata") || %{}

               obs = %{
                 worker_pid => %{
                   "seq" => wake3_msg["seq"] + 500,
                   "at" => SystemsClock.system_time(:millisecond),
                   "message_id" => "msg_outside_200_window"
                 }
               }

               Map.put(rec, "metadata", Map.put(meta, "worker_obligations", obs))
             end)

    assert {:error, :not_quiet} =
             ConversationServer.task_loop_quiet(ctx.group_id, id, ctx.worker, worker_sess, [
               ob_nudge_source
             ])

    # Once the persisted obligation is cleared, the same quiet-wake nudge settles wake3_msg["seq"].
    assert {:ok, _prev, _updated} =
             update_store_rec.(fn rec ->
               meta = Map.get(rec, "metadata") || %{}
               Map.put(rec, "metadata", Map.delete(meta, "worker_obligations"))
             end)

    wake3_seq = wake3_msg["seq"]

    assert {:ok, ^wake3_seq} =
             ConversationServer.task_loop_quiet(ctx.group_id, id, ctx.worker, worker_sess, [
               ob_nudge_source
             ])

    # Positive (active Loop + Router ordinary note): when TaskLoop.loop_runs? is true, a non-command
    # Router note alongside a Loop wake does not block loop.quiet after task_worker_nudge.
    assert {:ok, _reply4} =
             ConversationServer.append_group_conversation_message(ctx.group_id, id, %{
               "actor_type" => "agent",
               "agent_id" => ctx.worker,
               "content" => "Ready for next cycle.",
               "client_request_id" => "a4-reply-4"
             })

    TaskLoops.put_views(%{
      id => %{"status" => "active", "trigger" => %{"every_minutes" => 30}}
    })

    assert {:ok, _router_note} =
             ConversationServer.append_group_conversation_message(ctx.group_id, id, %{
               "actor_type" => "agent",
               "agent_id" => ctx.router,
               "content" => "FYI noting context for the active watch.",
               "client_request_id" => "a4-router-note"
             })

    assert {:ok, :created} = wake(ctx, id, "loop:lop_a4:run-4", "poll check 4")

    {:ok, msgs_note} =
      Conversations.list_group_conversation_messages(ctx.group_id, id, tail: 20)

    wake4_msg = Enum.find(msgs_note, &(&1["source_message_id"] == "loop:lop_a4:run-4"))
    wake4_seq = wake4_msg["seq"]

    assert {:ok, note_nudge} =
             append_nudge.(
               "task-worker-watch:nudge:router-note:#{wake4_seq}",
               SalixIM.TaskWorkerWatch.nudge_content(nil, quiet_wakes_only?: true),
               wake4_seq,
               nil
             )

    {:ok, note_nudge_source} =
      SalixIM.ConversationSourceIdentity.encode(id, note_nudge["message_id"], worker_pid)

    assert {:ok, ^wake4_seq} =
             ConversationServer.task_loop_quiet(ctx.group_id, id, ctx.worker, worker_sess, [
               note_nudge_source
             ])

    assert get_in(task(ctx, id), ["metadata", "task_loop_quiet", worker_pid]) == wake4_seq

    # Negative 5 (real 200-message hot window overflow): an unanswered human message pushed beyond
    # the 200-message hot window by 205 Loop wakes must still reject loop.quiet (fail-closed floor).
    overflow_id =
      create_task(ctx, "ordinary-loop-overflow", %{"cadence" => %{"every_minutes" => 30}}, false)

    {:ok, %{"participants" => overflow_parts}} =
      Conversations.list_group_conversation_participants(ctx.group_id, overflow_id)

    overflow_worker_pid =
      Enum.find(overflow_parts, &(&1["agent_id"] == ctx.worker))["participant_id"]

    overflow_worker_sess = worker_session(ctx, overflow_id)

    {:ok, overflow_owner_pid} =
      SalixIM.ConversationPlacement.ensure_started(ctx.group_id, overflow_id)

    assert {:ok, _overflow_user_part} =
             ConversationServer.ensure_group_conversation_user_participant(
               ctx.group_id,
               overflow_id,
               %{
                 "user_id" => "usr_human_overflow",
                 "display_name" => "Overflow Human"
               }
             )

    assert {:ok, _unanswered_human} =
             ConversationServer.append_group_conversation_message(ctx.group_id, overflow_id, %{
               "actor_type" => "user",
               "user_id" => "usr_human_overflow",
               "content" => "Unanswered human request before 205 wakes",
               "delivery_filter" => %{"participant_ids" => [overflow_worker_pid]},
               "client_request_id" => "a4-overflow-human"
             })

    for i <- 1..205 do
      assert {:ok, :created} =
               wake(ctx, overflow_id, "loop:lop_a4:overflow-#{i}", "overflow poll #{i}")
    end

    {:ok, overflow_tail} =
      Conversations.list_group_conversation_messages(ctx.group_id, overflow_id, tail: 5)

    wake205_msg =
      Enum.find(overflow_tail, &(&1["source_message_id"] == "loop:lop_a4:overflow-205"))

    wake205_seq = wake205_msg["seq"]

    caller = self()
    prev_overflow_watch = :sys.get_state(overflow_owner_pid).worker_watch_pid
    :sys.replace_state(overflow_owner_pid, &%{&1 | worker_watch_pid: caller})

    overflow_nudge =
      try do
        {:ok, msg} =
          SalixIM.ConversationActor.send_system_message(
            overflow_owner_pid,
            overflow_worker_pid,
            %{
              "idempotency_key" => "task-worker-watch:nudge:overflow:#{wake205_seq}",
              "role_label" => "runtime",
              "content" => SalixIM.TaskWorkerWatch.nudge_content(nil, quiet_wakes_only?: true),
              "metadata" => %{
                "message_type" => SalixIM.TaskWorkerWatch.nudge_type(),
                "task_worker_watch" => %{
                  "epoch_seq" => wake205_seq,
                  "issue" => nil,
                  "target_participant_id" => overflow_worker_pid
                }
              }
            }
          )

        msg
      after
        :sys.replace_state(overflow_owner_pid, &%{&1 | worker_watch_pid: prev_overflow_watch})
      end

    {:ok, overflow_nudge_source} =
      SalixIM.ConversationSourceIdentity.encode(
        overflow_id,
        overflow_nudge["message_id"],
        overflow_worker_pid
      )

    assert {:error, :not_quiet} =
             ConversationServer.task_loop_quiet(
               ctx.group_id,
               overflow_id,
               ctx.worker,
               overflow_worker_sess,
               [overflow_nudge_source]
             )
  end
end
