defmodule SalixIM.StationTaskWatchTest do
  @moduledoc """
  A Task that runs on a station is watched for a delegation its Worker does
  not answer (`SalixIM.StationTaskWatch`): the watch reads the Task's
  Messages and the station's standing, logs one `station_task_stalled` per
  delegation and stage, counts it, and records every delegation's first
  reply. It writes nothing into the Task. The station answers as the test
  says (`Stations`); the Task is real.
  """
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle

  import ExUnit.CaptureLog, only: [capture_log: 1]

  alias SalixIM.{
    ConversationActor,
    ConversationMessage,
    ConversationPlacement,
    ConversationServer,
    Conversations,
    TaskConversationInput,
    TaskWorkerWatch
  }

  alias SalixStore.{Ids, Keys, Repo}

  @stalled [:salix_im, :station_task, :stalled]
  @answered [:salix_im, :station_task, :answered]
  @thresholds [
    vm_not_ready_ms: 1_000,
    station_offline_ms: 1_000,
    not_given_ms: 1_000,
    given_no_reply_ms: 10_000,
    running_ms: 3_000,
    idle_no_reply_ms: 2_000,
    cannot_start_ms: 3_000,
    recheck_ms: 1_000,
    stale_ms: 60_000
  ]
  @nudge SalixIM.TaskWorkerWatch.nudge_type()
  @notify SalixIM.TaskWorkerWatch.notify_type()
  @given {:ok, %{place: :cloud_vm, connected?: true, sent: 1, vm_status: "ready"}}

  defmodule Stations do
    @moduledoc "The stations Tasks run on (`SalixIM.Ports.TaskStations`): where one stands, as the test says."
    @behaviour SalixIM.Ports.TaskStations
    use Agent

    def start_link(_),
      do:
        SystemsRuntime.Agent.start_link(
          fn -> %{standing: :not_station, session: :unknown, asked: 0, asked_session: 0} end,
          name: __MODULE__
        )

    def answer(standing), do: SystemsRuntime.Agent.update(__MODULE__, &%{&1 | standing: standing})
    def asked, do: SystemsRuntime.Agent.get(__MODULE__, & &1.asked)

    @doc "What the station says of its Session when asked (`task.status`); `:unknown` is a station that cannot say."
    def session(status), do: SystemsRuntime.Agent.update(__MODULE__, &%{&1 | session: status})
    def asked_session, do: SystemsRuntime.Agent.get(__MODULE__, & &1.asked_session)

    @impl true
    def invite(_invitation), do: {:ok, "ember:c-1"}

    @impl true
    def joined(_row), do: :ok

    @impl true
    def appended(_group_id, _conversation_id), do: :ok

    @impl true
    def sandbox(_reservation), do: {:error, :no_sandboxes}

    @impl true
    def task_status(_group_id, _conversation_id, _status), do: :ok

    @impl true
    def standing(_group_id, _conversation_id) do
      case SystemsRuntime.Agent.get_and_update(
             __MODULE__,
             &{&1.standing, %{&1 | asked: &1.asked + 1}}
           ) do
        :raise -> raise "the station port fell over"
        # Something happens while the watch asks, then it is answered.
        meanwhile when is_function(meanwhile, 0) -> meanwhile.()
        standing -> standing
      end
    end

    @impl true
    def session_status(_group_id, _conversation_id) do
      case SystemsRuntime.Agent.get_and_update(
             __MODULE__,
             &{&1.session, %{&1 | asked_session: &1.asked_session + 1}}
           ) do
        meanwhile when is_function(meanwhile, 0) -> meanwhile.()
        status -> status
      end
    end
  end

  defmodule RouterActivity do
    @moduledoc "The Router Session's activity as the test says; every other Session's as the runtime says."
    @behaviour SalixIM.Ports.SessionActivity
    use Agent

    def start_link(_),
      do: SystemsRuntime.Agent.start_link(fn -> %{} end, name: __MODULE__)

    def set(agent_id, activity),
      do: SystemsRuntime.Agent.update(__MODULE__, &Map.put(&1, agent_id, activity))

    @impl true
    def get(agent_id, session_id) do
      case SystemsRuntime.Agent.get(__MODULE__, &Map.get(&1, agent_id)) do
        nil -> SalixIM.TestSupport.SessionActivity.get(agent_id, session_id)
        activity -> {:ok, activity}
      end
    end

    @impl true
    def subscribe(_agent_id, _session_id), do: :ok

    @impl true
    def unsubscribe(_agent_id, _session_id), do: :ok
  end

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    SalixIM.TestSupport.Fleet.stop_all!()

    keys = [
      {:salix_store, :s3_backend, SalixStore.S3.Fake},
      {:salix_agent, :llm, SalixAgent.LLM.Mock},
      {:salix_im, :agent_delivery_mod, SalixIM.TestSupport.AgentDelivery},
      {:salix_im, :session_activity_mod, SalixIM.TestSupport.SessionActivity},
      {:salix_im, :task_stations_mod, Stations},
      {:salix_im, :station_task_watch, @thresholds},
      {:salix_im, :task_worker_watch_grace_ms, nil}
    ]

    previous =
      Enum.map(keys, fn {app, key, _value} -> {app, key, SystemsRuntime.get_env(app, key)} end)

    Enum.each(keys, fn
      {app, key, nil} -> SystemsRuntime.delete_env(app, key)
      {app, key, value} -> SystemsRuntime.put_env(app, key, value)
    end)

    start_supervised!(SalixStore.S3.Fake)
    start_supervised!(SalixAgent.LLM.Mock)
    start_supervised!(Stations)

    test_pid = SystemsRuntime.Proc.self()
    handler = "station-task-watch-test-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    :ok =
      :telemetry.attach_many(
        handler,
        [@stalled, @answered],
        fn event, measurements, metadata, pid ->
          SystemsRuntime.Proc.send(pid, {:telemetry, event, measurements, metadata})
        end,
        test_pid
      )

    on_exit(fn ->
      :telemetry.detach(handler)

      try do
        SalixAgent.TestSupport.stop_all_agents()
        SalixIM.TestSupport.Fleet.stop_all!()
      after
        Enum.each(previous, fn
          {app, key, nil} -> SystemsRuntime.delete_env(app, key)
          {app, key, value} -> SystemsRuntime.put_env(app, key, value)
        end)
      end
    end)

    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    SalixAgent.TestSupport.create_control_group!(group_id, %{"name" => "Station Task watch"})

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
      SalixStore.CasRecord.update(Keys.ctl_group(group_id), fn group ->
        Map.put(group, "router_agent_id", router["agent_id"])
      end)

    {:ok,
     tenant_id: tenant_id,
     group_id: group_id,
     router_id: router["agent_id"],
     worker_id: worker["agent_id"],
     device_id: "dev-station-#{SystemsRuntime.Proc.unique_integer([:positive])}"}
  end

  test "a Task whose Worker is a Salix Session is left to the Worker watch", ctx do
    {_conversation_id, watch, _worker_pid} = start_task(ctx, "plain-task", false)

    settle_after(2_000)
    assert %{worker_agent_id: nil, pending: nil} = :sys.get_state(watch, :infinity)
    assert Stations.asked() == 0
    refute_received {:telemetry, _, _, _}
  end

  test "a committed delegation survives a reader failure and gives the station its reserved Message",
       ctx do
    {conversation_id, watch, worker_pid} = start_task(ctx, "reserved-reader-failure")
    {:ok, owner} = ConversationPlacement.ensure_started(ctx.group_id, conversation_id)
    reserved_at = now()

    attrs = %{
      "actor_type" => "agent",
      "agent_id" => ctx.router_id,
      "content" => "Continue the reserved delegation.",
      "client_request_id" => "reserved-reader-failure-followup",
      "created_at" => reserved_at,
      "delivery_filter" => %{"participant_ids" => [worker_pid]},
      "metadata" => %{"message_type" => "task_command"}
    }

    assert {:ok, %{"message_id" => reserved_id}} =
             ConversationServer.reserve_group_conversation_message(
               ctx.group_id,
               conversation_id,
               attrs
             )

    handler = {__MODULE__, make_ref()}

    # Fail the history reader after COMMIT without changing the stored Message.
    :ok =
      :telemetry.attach(
        handler,
        [:salix, :operation, :stop],
        fn _, _, metadata, observer ->
          if self() == owner and metadata.operation == "im_send_commit" and
               metadata.outcome == "ok" and not Process.get(handler, false) do
            Process.put(handler, true)

            Repo.query!(
              "ALTER TABLE salix_conversation_archives RENAME TO conversation_reader_unavailable"
            )

            send(observer, :message_reader_unavailable)
          end
        end,
        self()
      )

    :erlang.trace(watch, true, [:receive])

    on_exit(fn ->
      :telemetry.detach(handler)

      Repo.query!(
        "ALTER TABLE IF EXISTS conversation_reader_unavailable RENAME TO salix_conversation_archives"
      )
    end)

    result =
      ConversationServer.append_group_conversation_agent_message(
        ctx.group_id,
        conversation_id,
        ctx.router_id,
        Map.put(attrs, "created_at", reserved_at + 12_345)
      )

    assert_received :message_reader_unavailable

    assert {:error, :unavailable} =
             SalixIM.ConversationPGStore.message_by_id(
               SalixIM.ConversationPGStore.new(ctx.group_id, conversation_id),
               reserved_id
             )

    Repo.query!(
      "ALTER TABLE conversation_reader_unavailable RENAME TO salix_conversation_archives"
    )

    assert {:ok, %{"message_id" => ^reserved_id, "seq" => 2, "inserted" => true} = response} =
             result

    refute Map.has_key?(response, :appended_message)
    refute Map.has_key?(response, "content")

    settle_receive(
      {:trace, ^watch, :receive, {:"$gen_cast", {:appended, ^owner, _capability, message}}}
    )

    :erlang.trace(watch, false, [:receive])
    assert message["message_id"] == reserved_id
    assert message["seq"] == 2
    assert message["created_at"] == reserved_at
    assert text(message["content"]) == attrs["content"]
    assert %{pending: %{epoch: 2, at: ^reserved_at}} = :sys.get_state(watch, :infinity)
  end

  test "an unanswered delegation is reported once per stage, and its reply once reported", ctx do
    {conversation_id, watch, worker_pid} = start_task(ctx, "stalled-task")
    assert %{pending: %{epoch: 1, reported: [], timer: timer}} = :sys.get_state(watch, :infinity)
    assert is_reference(timer)

    # The Group's Cloud VM has not come back for the delegation: the Router
    # is told once, nothing else says so.
    Stations.answer({:ok, %{place: :cloud_vm, connected?: false, sent: 0, vm_status: "waking"}})
    log = capture_log(fn -> settle_after(1_000) end)

    assert log =~
             "station Task delegation unanswered: stage=vm_not_ready place=cloud_vm vm_status=waking epoch=1"

    assert_received {:telemetry, @stalled, %{count: 1}, %{phase: :vm_not_ready, kind: :cloud_vm}}

    assert %{pending: %{epoch: 1, reported: [:vm_not_ready]}} = :sys.get_state(watch, :infinity)
    router_pid = router_participant(ctx, conversation_id)
    assert [{@notify, [^router_pid], told}] = watch_messages(ctx, conversation_id)
    assert told["reason"] == "vm_not_ready"
    assert told["vm_status"] == "waking"
    assert {:ok, [message]} = messages_of_type(ctx, conversation_id, @notify)

    assert text(message["content"]) =~
             "the VM has not come up for it (vm_not_ready: its status is waking)"

    # The same stage again says nothing more.
    log = capture_log(fn -> settle_after(1_000) end)
    refute log =~ "station Task delegation unanswered"
    refute_received {:telemetry, @stalled, _, _}
    assert length(watch_messages(ctx, conversation_id)) == 1

    # The VM came up, but the station is not connected: a new stage.
    Stations.answer({:ok, %{place: :cloud_vm, connected?: false, sent: 0, vm_status: "ready"}})
    log = capture_log(fn -> settle_after(1_000) end)
    assert log =~ "stage=station_offline place=cloud_vm vm_status=ready epoch=1"
    assert_received {:telemetry, @stalled, _, %{phase: :station_offline, kind: :cloud_vm}}

    # Given and silent, 4 s in: not yet past that stage's threshold of 10 s.
    Stations.answer({:ok, %{place: :cloud_vm, connected?: true, sent: 1, vm_status: "ready"}})
    log = capture_log(fn -> settle_after(1_000) end)
    refute log =~ "station Task delegation unanswered"
    refute_received {:telemetry, @stalled, _, _}

    # Past it, with a station that cannot say where its Session stands (one
    # from before task.status): the last stage of this delegation, checked
    # every second meanwhile.
    log = capture_log(fn -> settle_after(6_000) end)
    assert log =~ "stage=given_no_reply place=cloud_vm vm_status=ready epoch=1"
    assert_received {:telemetry, @stalled, _, %{phase: :given_no_reply, kind: :cloud_vm}}
    refute_received {:telemetry, @stalled, _, _}
    assert Stations.asked_session() > 0

    # The VM's station Session answers: the wait is recorded, the stall is over.
    vm = SalixStore.RuntimeIds.cloud_vm_device_id(ctx.group_id)

    log =
      capture_log(fn ->
        assert {:ok, _reply} =
                 station_post(
                   %{ctx | device_id: vm},
                   conversation_id,
                   worker_pid,
                   "done",
                   "all_done"
                 )

        settle_until(fn -> :sys.get_state(watch, :infinity).pending == nil end)
      end)

    assert log =~
             "station Task delegation answered after a stall: stage=given_no_reply place=cloud_vm epoch=1"

    assert_received {:telemetry, @answered, %{duration: waited}, %{kind: :cloud_vm}}

    assert waited >= 10_000

    # Nothing more of the watch's went into the Task: the Router was told once.
    assert [{@notify, _, %{"reason" => "vm_not_ready"}}, "agent"] =
             watch_messages(ctx, conversation_id, true)

    settle_after(2_000)
    refute_received {:telemetry, @stalled, _, _}
  end

  defmodule CloudVMRetired do
    @moduledoc "Sandboxes set up, and every Group's Cloud VM retired (`SalixIM.Sandboxes`)."
    def enabled?, do: true
    def cloud_vm_retired?(_group_id), do: true
    def group_vm_retired?(_group_id), do: true
  end

  test "where the Cloud VM is retired, the Router of a Task whose VM does not come up is told to move the work to a sandbox, not to start the VM",
       ctx do
    # The watch reads the port in its own process; the binding ends with the test.
    SystemsRuntime.Test.shared()
    SystemsRuntime.Test.put_env(:salix_im, :sandboxes_mod, CloudVMRetired)

    {conversation_id, _watch, _worker_pid} = start_task(ctx, "retired-vm-task")

    Stations.answer({:ok, %{place: :cloud_vm, connected?: false, sent: 0, vm_status: "archived"}})
    capture_log(fn -> settle_after(1_000) end)

    assert [{@notify, [_router], %{"reason" => "vm_not_ready"}}] =
             watch_messages(ctx, conversation_id)

    assert {:ok, [message]} = messages_of_type(ctx, conversation_id, @notify)
    told = text(message["content"])
    # Before the cutover it said: "Call cloud_vm.start once to see what the VM does".
    refute told =~ "cloud_vm.start"
    assert told =~ "cloud_vm_retired"
    assert told =~ "runs_on {kind: sandbox}"
  end

  test "a sandbox Task's stall is counted under its own kind, and its Router is not told of a sandbox that is not ready",
       ctx do
    {conversation_id, watch, worker_pid} = start_task(ctx, "sandbox-task")
    sandbox = SalixStore.CodingSandboxes.device_id(conversation_id)

    # The Task's sandbox has not come up. The sandbox says so in the Task
    # itself, so the stage is reported and no one is told.
    Stations.answer({:ok, %{place: :sandbox, connected?: false, sent: 0, vm_status: "starting"}})
    log = capture_log(fn -> settle_after(1_000) end)
    assert log =~ "stage=vm_not_ready place=sandbox vm_status=starting epoch=1"

    assert_received {:telemetry, @stalled, %{count: 1}, %{phase: :vm_not_ready, kind: :sandbox}}

    assert watch_messages(ctx, conversation_id) == []

    # Up, with its station not connected: the next stage, the same kind.
    Stations.answer({:ok, %{place: :sandbox, connected?: false, sent: 0, vm_status: "ready"}})
    log = capture_log(fn -> settle_after(1_000) end)
    assert log =~ "stage=station_offline place=sandbox vm_status=ready epoch=1"
    assert_received {:telemetry, @stalled, _, %{phase: :station_offline, kind: :sandbox}}

    # Its station answers: the wait is recorded under the sandbox kind.
    Stations.answer({:ok, %{place: :sandbox, connected?: true, sent: 1, vm_status: "ready"}})

    log =
      capture_log(fn ->
        assert {:ok, _reply} =
                 station_post(
                   %{ctx | device_id: sandbox},
                   conversation_id,
                   worker_pid,
                   "done",
                   "all_done"
                 )

        settle_until(fn -> :sys.get_state(watch, :infinity).pending == nil end)
      end)

    assert log =~
             "station Task delegation answered after a stall: stage=station_offline place=sandbox epoch=1"

    assert_received {:telemetry, @answered, _, %{kind: :sandbox}}
    assert watch_messages(ctx, conversation_id) == []
  end

  test "a sandbox's notice reaches the Router and ends the wait as neither a reply nor a recovery",
       ctx do
    {conversation_id, watch, worker_pid} = start_task(ctx, "sandbox-lost")

    Stations.answer({:ok, %{place: :sandbox, connected?: false, sent: 1, vm_status: "lost"}})
    assert capture_log(fn -> settle_after(1_000) end) =~ "stage=vm_not_ready place=sandbox"
    assert_received {:telemetry, @stalled, _, %{phase: :vm_not_ready, kind: :sandbox}}

    log =
      capture_log(fn ->
        assert {:ok, notice} = sandbox_notice(ctx, conversation_id, worker_pid)
        assert ConversationMessage.addressed_to?(router_participant(ctx, conversation_id), notice)
        settle_until(fn -> :sys.get_state(watch, :infinity).pending == nil end)
      end)

    refute log =~ "answered after a stall"
    refute_received {:telemetry, @answered, _, _}
    assert watch_messages(ctx, conversation_id) == []
  end

  test "a sandbox's notice on a delegation older than stale_ms is no reply either", ctx do
    created_at = SystemsClock.system_time(:millisecond) - 120_000

    {conversation_id, watch, worker_pid} =
      start_task(ctx, "sandbox-old", true, created_at: created_at)

    assert %{pending: %{stale: true}} = :sys.get_state(watch, :infinity)

    log =
      capture_log(fn ->
        assert {:ok, _notice} = sandbox_notice(ctx, conversation_id, worker_pid)
        settle_until(fn -> :sys.get_state(watch, :infinity).pending == nil end)
      end)

    refute log =~ "answered after a stall"
    refute_received {:telemetry, @answered, _, _}
    assert watch_messages(ctx, conversation_id) == []
  end

  defp refused(seq, sent \\ 1),
    do:
      {:ok,
       %{
         place: :sandbox,
         connected?: false,
         sent: sent,
         vm_status: "stopped",
         billing_refused_seq: seq
       }}

  test "a sandbox refused by billing for the delegation is checked again past threshold, never reported",
       ctx do
    {conversation_id, watch, _worker_pid} = start_task(ctx, "sandbox-billing-refused")
    Stations.answer(refused(1))

    log =
      capture_log(fn ->
        settle_after(1_000)
        settle_after(1_000)
        settle_after(1_000)
      end)

    assert Stations.asked() >= 3
    refute log =~ "station Task delegation unanswered"
    refute_received {:telemetry, @stalled, _, _}
    assert watch_messages(ctx, conversation_id) == []
    assert %{pending: %{epoch: 1, reported: []}} = :sys.get_state(watch, :infinity)
  end

  test "a sandbox that leaves the billing refusal past threshold and then stalls is reported",
       ctx do
    {conversation_id, _watch, _worker_pid} = start_task(ctx, "sandbox-billing-then-stall")
    Stations.answer(refused(1))
    settle_after(1_500)
    assert Stations.asked() >= 1
    refute_received {:telemetry, @stalled, _, _}

    Stations.answer({:ok, %{place: :sandbox, connected?: false, sent: 1, vm_status: "starting"}})
    log = capture_log(fn -> settle_after(1_000) end)
    assert log =~ "stage=vm_not_ready place=sandbox vm_status=starting epoch=1"
    assert_received {:telemetry, @stalled, _, %{phase: :vm_not_ready, kind: :sandbox}}
    assert watch_messages(ctx, conversation_id) == []
  end

  test "a later delegation an older billing refusal does not cover is reported", ctx do
    {conversation_id, watch, worker_pid} = start_task(ctx, "sandbox-billing-new-epoch")
    Stations.answer(refused(1))
    settle_after(1_500)
    refute_received {:telemetry, @stalled, _, _}

    # Its wake was lost: the sandbox still stands refused for the first one only.
    assert {:ok, %{"seq" => seq}} = delegate(ctx, conversation_id, worker_pid, "try again")
    settle_until(fn -> match?(%{pending: %{epoch: ^seq}}, :sys.get_state(watch, :infinity)) end)
    Stations.answer(refused(1, seq))

    log = capture_log(fn -> settle_after(1_000) end)
    assert log =~ "stage=vm_not_ready place=sandbox vm_status=stopped epoch=#{seq}"
    assert_received {:telemetry, @stalled, _, %{phase: :vm_not_ready, kind: :sandbox}}
  end

  test "a later delegation billing refused again is not reported", ctx do
    {conversation_id, watch, worker_pid} = start_task(ctx, "sandbox-billing-refused-again")
    Stations.answer(refused(1))
    settle_after(1_500)

    assert {:ok, %{"seq" => seq}} = delegate(ctx, conversation_id, worker_pid, "try again")
    settle_until(fn -> match?(%{pending: %{epoch: ^seq}}, :sys.get_state(watch, :infinity)) end)
    Stations.answer(refused(seq, seq))

    log =
      capture_log(fn ->
        settle_after(1_000)
        settle_after(1_000)
      end)

    refute log =~ "station Task delegation unanswered"
    refute_received {:telemetry, @stalled, _, _}
    assert %{pending: %{epoch: ^seq, reported: []}} = :sys.get_state(watch, :infinity)
  end

  test "a Session that runs is waited for: no stall, no reminder, one note past running_ms",
       ctx do
    {conversation_id, watch, worker_pid} = start_task(ctx, "running-task")
    Stations.answer(@given)
    Stations.session({:ok, %{state: :running, pending: 0, for_ms: 500, last_failure: nil}})

    log = capture_log(fn -> settle_after(2_500) end)
    refute log =~ "station Task delegation unanswered"
    refute log =~ "still being worked on"
    refute_received {:telemetry, @stalled, _, _}

    log = capture_log(fn -> settle_after(1_500) end)

    assert log =~
             "still being worked on: stage=running place=cloud_vm station_state=running epoch=1"

    refute_received {:telemetry, @stalled, _, _}

    # Said once; an agent waiting on work it started is the same stage.
    Stations.session({:ok, %{state: :waiting, pending: 0, for_ms: 0, last_failure: nil}})
    log = capture_log(fn -> settle_after(2_000) end)
    refute log =~ "still being worked on"
    assert watch_messages(ctx, conversation_id) == []

    assert {:ok, _reply} = station_post(ctx, conversation_id, worker_pid, "done", "all_done")
    settle_until(fn -> :sys.get_state(watch, :infinity).pending == nil end)
    assert_received {:telemetry, @answered, _, _}
    refute_received {:telemetry, @stalled, _, _}
  end

  test "a Session idle without a reply is reminded once, then the Router is told once", ctx do
    {conversation_id, watch, worker_pid} = start_task(ctx, "idle-task")
    Stations.answer(@given)

    # Idle only just (the station measures it): at the 2 s check the delegation is old enough, the idleness is not.
    Stations.session({:ok, %{state: :idle, pending: 0, for_ms: 500, last_failure: nil}})
    settle_after(2_500)
    assert watch_messages(ctx, conversation_id) == []

    # Idle long enough: the Worker is reminded, in the Task, as a Worker inside Salix is.
    Stations.session({:ok, %{state: :idle, pending: 0, for_ms: 5_000, last_failure: nil}})
    log = capture_log(fn -> settle_after(1_000) end)
    assert log =~ "station Task Worker reminded: its Session is idle without a reply: epoch=1"
    assert [{@nudge, [^worker_pid], facts}] = watch_messages(ctx, conversation_id)
    assert facts == %{"epoch_seq" => 1, "issue" => nil, "station_state" => "idle"}
    refute log =~ "station Task delegation unanswered"
    refute_received {:telemetry, @stalled, _, _}
    # The reminder is no new delegation, and no reply.
    assert %{pending: %{epoch: 1}} = :sys.get_state(watch, :infinity)

    # The reminder's turn runs: nothing more while it does.
    Stations.session({:ok, %{state: :running, pending: 0, for_ms: 0, last_failure: nil}})
    settle_after(2_000)
    assert [{@nudge, _, _}] = watch_messages(ctx, conversation_id)

    # Idle again, long enough, still no reply: the Router is told, and the stall reported.
    Stations.session({:ok, %{state: :idle, pending: 0, for_ms: 5_000, last_failure: nil}})
    log = capture_log(fn -> settle_after(1_000) end)

    assert log =~
             "station Task delegation unanswered: stage=idle_no_reply place=cloud_vm vm_status=ready epoch=1"

    assert log =~ "station_state=idle"

    assert_received {:telemetry, @stalled, %{count: 1}, %{phase: :idle_no_reply, kind: :cloud_vm}}

    router_pid = router_participant(ctx, conversation_id)

    assert [{@nudge, _, _}, {@notify, [^router_pid], notified}] =
             watch_messages(ctx, conversation_id)

    assert notified["reason"] == "stopped_after_reminder"
    assert notified["epoch_seq"] == 1

    # Checked on: nothing twice.
    log = capture_log(fn -> settle_after(2_500) end)
    refute log =~ "reminded"
    refute log =~ "station Task delegation unanswered"
    refute_received {:telemetry, @stalled, _, _}
    assert length(watch_messages(ctx, conversation_id)) == 2

    # Answered after all: recovered, and a new delegation is a new epoch with its own reminder.
    vm = SalixStore.RuntimeIds.cloud_vm_device_id(ctx.group_id)

    log =
      capture_log(fn ->
        assert {:ok, _} =
                 station_post(
                   %{ctx | device_id: vm},
                   conversation_id,
                   worker_pid,
                   "done",
                   "all_done"
                 )

        settle_until(fn -> :sys.get_state(watch, :infinity).pending == nil end)
      end)

    assert log =~ "answered after a stall: stage=idle_no_reply place=cloud_vm epoch=1"
    assert_received {:telemetry, @answered, _, %{kind: :cloud_vm}}

    assert {:ok, %{"seq" => seq}} = delegate(ctx, conversation_id, worker_pid, "and now test it")
    settle_until(fn -> match?(%{pending: %{epoch: ^seq}}, :sys.get_state(watch, :infinity)) end)
    Stations.answer({:ok, %{place: :cloud_vm, connected?: true, sent: seq, vm_status: "ready"}})
    settle_after(2_500)

    # The reply, the new delegation, and the new epoch's own reminder.
    assert [_, _, "agent", "agent", {@nudge, [^worker_pid], %{"epoch_seq" => ^seq}}] =
             watch_messages(ctx, conversation_id, true)
  end

  test "a station Worker's result left active after the Router's turn tells the Router once",
       ctx do
    SystemsRuntime.put_env(:salix_im, :task_worker_watch_grace_ms, 1_000)
    SystemsRuntime.put_env(:salix_im, :session_activity_mod, RouterActivity)
    start_supervised!(RouterActivity)

    {conversation_id, watch, worker_pid} = start_task(ctx, "status-pending")
    Stations.answer(@given)
    router_pid = router_participant(ctx, conversation_id)
    RouterActivity.set(ctx.router_id, %{"state" => "active", "updated_at" => now()})

    # The station's Session posts its result and its turn still runs.
    Stations.session({:ok, %{state: :running, pending: 0, for_ms: 0, last_failure: nil}})

    assert {:ok, %{"seq" => result_seq}} =
             station_post(ctx, conversation_id, worker_pid, "the PDF is sent", nil)

    settle_after(2_500)
    assert status_messages(ctx, conversation_id) == []

    # Its Session is idle; the Router still works on the result.
    Stations.session({:ok, %{state: :idle, pending: 0, for_ms: 0, last_failure: nil}})
    settle_after(1_500)
    assert status_messages(ctx, conversation_id) == []

    # The Router ends its turn and leaves the Task active: it is told, once.
    RouterActivity.set(ctx.router_id, %{"state" => "stopped", "updated_at" => now()})
    settle_after(1_500)

    assert [{[^router_pid], %{"result_seq" => ^result_seq, "epoch_seq" => 1}}] =
             status_messages(ctx, conversation_id)

    assert %{review: nil} = :sys.get_state(watch, :infinity)
    settle_after(2_500)
    assert length(status_messages(ctx, conversation_id)) == 1

    # A new delegation and its result are checked again; a Task whose status
    # the Router decided is not.
    RouterActivity.set(ctx.router_id, %{"state" => "active", "updated_at" => now()})
    assert {:ok, _} = delegate(ctx, conversation_id, worker_pid, "and the OFD too")

    assert {:ok, %{"seq" => second}} =
             station_post(ctx, conversation_id, worker_pid, "the OFD is sent", nil)

    settle_until(fn ->
      match?(%{review: %{result_seq: ^second}}, :sys.get_state(watch, :infinity))
    end)

    assert {:ok, _} =
             ConversationServer.update_group_conversation(ctx.group_id, conversation_id, %{
               "status" => "ready_for_review"
             })

    settle_until(fn -> :sys.get_state(watch, :infinity).review == nil end)
    settle_after(2_500)
    assert length(status_messages(ctx, conversation_id)) == 1
  end

  test "a restarted watch finds its reminder in the Task and does not remind again", ctx do
    {conversation_id, watch, worker_pid} = start_task(ctx, "restart-task")
    Stations.answer(@given)
    Stations.session({:ok, %{state: :idle, pending: 0, for_ms: 5_000, last_failure: nil}})
    settle_until(fn -> watch_messages(ctx, conversation_id) != [] end)
    assert [{@nudge, [^worker_pid], _}] = watch_messages(ctx, conversation_id)

    # The Task's owner and its watch go, and come back.
    SalixIM.TestSupport.Fleet.stop_all!()
    refute Process.alive?(watch)
    assert {:ok, owner} = ConversationPlacement.ensure_started(ctx.group_id, conversation_id)
    assert {:ok, watch} = ConversationActor.station_task_watch(owner)
    settle_until(fn -> match?(%{pending: %{epoch: 1}}, :sys.get_state(watch, :infinity)) end)

    log = capture_log(fn -> settle_after(2_500) end)
    refute log =~ "reminded"
    router_pid = router_participant(ctx, conversation_id)

    assert [{@nudge, _, _}, {@notify, [^router_pid], %{"reason" => "stopped_after_reminder"}}] =
             watch_messages(ctx, conversation_id)

    assert_received {:telemetry, @stalled, _, %{phase: :idle_no_reply}}

    # And once more: the notification is found too.
    SalixIM.TestSupport.Fleet.stop_all!()
    assert {:ok, owner} = ConversationPlacement.ensure_started(ctx.group_id, conversation_id)
    assert {:ok, watch} = ConversationActor.station_task_watch(owner)
    settle_until(fn -> match?(%{pending: %{epoch: 1}}, :sys.get_state(watch, :infinity)) end)
    settle_after(2_500)
    assert length(watch_messages(ctx, conversation_id)) == 2
  end

  test "after a node start, the owners of active station Tasks are started again, and the reminder comes",
       ctx do
    # Two active station Tasks and one that ended, each with its station's row.
    {first_id, _watch, first_worker} = start_task(ctx, "restart-sweep-1")
    {second_id, _watch, second_worker} = start_task(ctx, "restart-sweep-2")
    {ended_id, _watch, _worker} = start_task(ctx, "restart-sweep-ended")
    for id <- [first_id, second_id, ended_id], do: station_row!(ctx, id)

    assert {:ok, _} =
             ConversationServer.update_group_conversation(ctx.group_id, ended_id, %{
               "status" => "ready_for_review"
             })

    Stations.answer(@given)
    Stations.session({:ok, %{state: :idle, pending: 0, for_ms: 5_000, last_failure: nil}})

    # The node restarts: its owners are gone, and nothing touches the Tasks,
    # so past idle_no_reply_ms nobody reminds the Workers.
    SalixIM.TestSupport.Fleet.stop_all!()
    refute SalixIM.ConversationFleet.running?(ctx.group_id, first_id)
    settle_after(2_500)
    assert watch_messages(ctx, first_id) == []
    assert watch_messages(ctx, second_id) == []

    # The sweep after the start, kept to this test's Group (the test database
    # is shared): one page per Task here, the ended one left out.
    assert {:ok, %{tasks: 2, started: 2, skipped: 0, failed: []}} =
             SalixIM.TaskWatchRecovery.sweep(group_id: ctx.group_id, page_size: 1)

    assert SalixIM.ConversationFleet.running?(ctx.group_id, first_id)
    assert SalixIM.ConversationFleet.running?(ctx.group_id, second_id)
    refute SalixIM.ConversationFleet.running?(ctx.group_id, ended_id)

    settle_until(fn ->
      watch_messages(ctx, first_id) != [] and watch_messages(ctx, second_id) != []
    end)

    assert [{@nudge, [^first_worker], _}] = watch_messages(ctx, first_id)
    assert [{@nudge, [^second_worker], _}] = watch_messages(ctx, second_id)

    # A second sweep finds the owners running and starts nothing twice.
    assert {:ok, %{tasks: 2, started: 2, skipped: 0, failed: []}} =
             SalixIM.TaskWatchRecovery.sweep(group_id: ctx.group_id)

    assert length(watch_messages(ctx, first_id)) == 1
  end

  test "a node starts only the station Tasks placed on it; their own nodes start the rest", ctx do
    {conversation_id, _watch, worker} = start_task(ctx, "restart-sweep-elsewhere")
    station_row!(ctx, conversation_id)
    Stations.answer(@given)
    Stations.session({:ok, %{state: :idle, pending: 0, for_ms: 5_000, last_failure: nil}})
    SalixIM.TestSupport.Fleet.stop_all!()

    # Placement puts every conversation on another node: nothing starts here,
    # and no call leaves this node for it.
    on_exit(fn -> SystemsRuntime.delete_env(:salix_im, :conversation_placement) end)
    SystemsRuntime.put_env(:salix_im, :conversation_placement, __MODULE__.PlacedElsewhere)

    assert {:ok, %{tasks: 1, started: 0, skipped: 1, failed: []}} =
             SalixIM.TaskWatchRecovery.sweep(group_id: ctx.group_id)

    refute SalixIM.ConversationFleet.running?(ctx.group_id, conversation_id)
    settle_after(2_500)
    assert watch_messages(ctx, conversation_id) == []

    # Placed here again (the node the ring names), the sweep starts it.
    SystemsRuntime.delete_env(:salix_im, :conversation_placement)

    assert {:ok, %{tasks: 1, started: 1, skipped: 0, failed: []}} =
             SalixIM.TaskWatchRecovery.sweep(group_id: ctx.group_id)

    assert SalixIM.ConversationFleet.running?(ctx.group_id, conversation_id)
    settle_until(fn -> watch_messages(ctx, conversation_id) != [] end)
    assert [{@nudge, [^worker], _}] = watch_messages(ctx, conversation_id)
  end

  test "a runtime that cannot start is reported to the Router without a reminder", ctx do
    {conversation_id, _watch, _worker_pid} = start_task(ctx, "cannot-start-task")
    Stations.answer(@given)

    Stations.session(
      {:ok,
       %{state: :cannot_start, pending: 1, for_ms: 0, last_failure: "the runner did not start"}}
    )

    # Not old enough: the station keeps trying by itself.
    settle_after(2_000)
    assert watch_messages(ctx, conversation_id) == []
    refute_received {:telemetry, @stalled, _, _}

    log = capture_log(fn -> settle_after(2_000) end)

    assert log =~ "stage=cannot_start place=cloud_vm vm_status=ready epoch=1"
    assert log =~ "station_state=cannot_start"

    assert_received {:telemetry, @stalled, _, %{phase: :cannot_start, kind: :cloud_vm}}
    router_pid = router_participant(ctx, conversation_id)
    assert [{@notify, [^router_pid], facts}] = watch_messages(ctx, conversation_id)
    assert facts["reason"] == "cannot_start"
    assert facts["last_failure"] == "the runner did not start"
    assert {:ok, [message]} = messages_of_type(ctx, conversation_id, @notify)

    assert text(message["content"]) =~
             "cannot start a turn for it (cannot_start): the runner did not start"

    settle_after(2_500)
    assert length(watch_messages(ctx, conversation_id)) == 1
    refute_received {:telemetry, @stalled, _, _}
  end

  test "a start failure that reads as sign-in or quota is reported to the Router at once", ctx do
    {conversation_id, _watch, _worker_pid} = start_task(ctx, "no-login-task")
    Stations.answer(@given)

    Stations.session(
      {:ok,
       %{
         state: :cannot_start,
         pending: 1,
         for_ms: 0,
         last_failure: "the machine login's token runs out"
       }}
    )

    settle_after(1_500)
    router_pid = router_participant(ctx, conversation_id)

    assert [{@notify, [^router_pid], %{"reason" => "cannot_start"}}] =
             watch_messages(ctx, conversation_id)

    assert_received {:telemetry, @stalled, _, %{phase: :cannot_start}}
  end

  test "ignores context_only messages and threads task_worker_nudge to the delegation", ctx do
    state = %{worker_participant_id: "prt_worker", worker_agent_id: "agt_worker"}

    delegation = %{
      "seq" => 1,
      "message_id" => "msg_del_1",
      "actor_type" => "user",
      "created_at" => 1_700_000_001_000,
      "metadata" => %{}
    }

    worker_reply = %{
      "seq" => 2,
      "message_id" => "msg_rep_1",
      "actor_type" => "agent",
      "agent_id" => "agt_worker",
      "participant_id" => "prt_worker",
      "content" => [%{"type" => "text", "text" => "Done"}],
      "created_at" => 1_700_000_002_000,
      "metadata" => %{}
    }

    context_only = %{
      "seq" => 3,
      "message_id" => "msg_ctx_1",
      "actor_type" => "user",
      "created_at" => 1_700_000_003_000,
      "metadata" => %{"context_only" => true}
    }

    assert {:answered, 1, 1_700_000_001_000, ^worker_reply} =
             SalixIM.StationTaskWatch.decide([delegation, worker_reply, context_only], state)

    assert {:unanswered, 1, 1_700_000_001_000, "msg_del_1"} =
             SalixIM.StationTaskWatch.decide([delegation, context_only], state)

    {conversation_id, _watch, _worker_pid} = start_task(ctx, "nudge-reply-thread")
    Stations.answer(@given)
    Stations.session({:ok, %{state: :idle, pending: 0, for_ms: 5_000, last_failure: nil}})

    assert {:ok, [opening | _]} =
             Conversations.list_group_conversation_messages(ctx.group_id, conversation_id,
               limit: 10
             )

    settle_after(2_500)
    assert {:ok, [nudge]} = messages_of_type(ctx, conversation_id, @nudge)
    assert nudge["reply_to_message_id"] == opening["message_id"]

    assert nudge["thread_root_message_id"] ==
             (opening["thread_root_message_id"] || opening["message_id"])
  end

  test "a watch Message that fails to append is retried, and the stage waits for it", ctx do
    {conversation_id, _watch, worker_pid} = start_task(ctx, "retry-task")
    Stations.answer(@given)
    on_exit(fn -> SystemsRuntime.delete_env(:salix_im, :task_worker_watch_fail_next_append) end)
    SystemsRuntime.put_env(:salix_im, :task_worker_watch_fail_next_append, true)
    Stations.session({:ok, %{state: :idle, pending: 0, for_ms: 5_000, last_failure: nil}})

    # The reminder is due at 2 s, and its append fails.
    log = capture_log(fn -> settle_after(2_500) end)
    assert log =~ "task_worker_nudge append failed"
    refute log =~ "reminded"
    assert watch_messages(ctx, conversation_id) == []

    # Appended at the retry, two seconds on.
    log = capture_log(fn -> settle_after(2_500) end)
    assert log =~ "reminded"
    assert [{@nudge, [^worker_pid], _}] = watch_messages(ctx, conversation_id)
  end

  test "a reminder whose appends keep failing is given up after five tries, and made at the next check",
       ctx do
    {conversation_id, watch, worker_pid} = start_task(ctx, "give-up-task")
    Stations.answer(@given)
    on_exit(fn -> SystemsRuntime.delete_env(:salix_im, :task_worker_watch_fail_next_append) end)
    SystemsRuntime.put_env(:salix_im, :task_worker_watch_fail_next_append, 6)
    Stations.session({:ok, %{state: :idle, pending: 0, for_ms: 5_000, last_failure: nil}})

    # Due at 2 s; retried 2, 4, 6, 8 and 10 s after each failure, then given up.
    # (The clock moves in one step and then settles, so each retry is reached
    # with its own step.)
    logs =
      for wait <- [2_500, 2_000, 4_000, 6_000, 8_000, 10_000],
          do: capture_log(fn -> settle_after(wait) end)

    log = Enum.join(logs)
    assert length(Regex.scan(~r/task_worker_nudge append failed/, log)) == 6
    assert log =~ "was not appended in 5 tries; checked again"
    assert watch_messages(ctx, conversation_id) == []
    assert %{pending: %{attempts: 0, timer: timer}} = :sys.get_state(watch, :infinity)
    assert is_reference(timer)

    # The next check, a second on, appends it.
    log = capture_log(fn -> settle_after(1_500) end)
    assert log =~ "reminded"
    assert [{@nudge, [^worker_pid], _}] = watch_messages(ctx, conversation_id)
  end

  test "a Task with no Router participant to tell still has its stall reported once", ctx do
    {conversation_id, watch, _worker_pid} = start_task(ctx, "no-router-task")
    Stations.answer(@given)
    :sys.replace_state(watch, &%{&1 | delegator_agent_id: nil})

    Stations.session(
      {:ok,
       %{state: :cannot_start, pending: 1, for_ms: 0, last_failure: "the runner did not start"}}
    )

    log = capture_log(fn -> settle_after(4_000) end)
    assert log =~ "no Router participant to notify"
    assert log =~ "stage=cannot_start place=cloud_vm vm_status=ready epoch=1"
    assert_received {:telemetry, @stalled, _, %{phase: :cannot_start}}
    assert watch_messages(ctx, conversation_id) == []

    log = capture_log(fn -> settle_after(2_500) end)
    refute log =~ "station Task delegation unanswered"
    refute_received {:telemetry, @stalled, _, _}
  end

  test "a Session idle with Messages pending is waited out, not reminded", ctx do
    {conversation_id, _watch, _worker_pid} = start_task(ctx, "held-task")
    Stations.answer(@given)
    Stations.session({:ok, %{state: :idle, pending: 2, for_ms: nil, last_failure: nil}})

    log = capture_log(fn -> settle_after(10_500) end)
    refute log =~ "reminded"
    assert watch_messages(ctx, conversation_id) == []
    assert log =~ "stage=given_no_reply place=cloud_vm vm_status=ready epoch=1"
    assert_received {:telemetry, @stalled, _, %{phase: :given_no_reply}}
  end

  test "a reply before the threshold reports nothing and records the wait", ctx do
    {conversation_id, watch, worker_pid} = start_task(ctx, "answered-task")
    Stations.answer({:ok, %{place: :device, connected?: true, sent: 1, vm_status: nil}})

    settle_after(500)
    assert {:ok, _reply} = station_post(ctx, conversation_id, worker_pid, "on it", nil)
    settle_until(fn -> :sys.get_state(watch, :infinity).pending == nil end)
    assert_received {:telemetry, @answered, %{duration: waited}, %{kind: :device}}
    assert waited in 500..600

    settle_after(4_000)
    assert Stations.asked() == 0
    refute_received {:telemetry, @stalled, _, _}
  end

  test "milestones alone from the Worker answer no delegation; its reply does", ctx do
    {conversation_id, watch, worker_pid} = start_task(ctx, "milestone-task")
    Stations.answer({:ok, %{place: :device, connected?: true, sent: 1, vm_status: nil}})

    assert {:ok, _milestones} =
             station_post(
               ctx,
               conversation_id,
               worker_pid,
               [%{"type" => "milestone", "title" => "Found the failing test"}],
               nil
             )

    settle_after(500)
    assert %{pending: %{epoch: 1}} = :sys.get_state(watch, :infinity)
    refute_received {:telemetry, @answered, _, _}

    assert {:ok, _reply} = station_post(ctx, conversation_id, worker_pid, "fixed it", nil)
    settle_until(fn -> :sys.get_state(watch, :infinity).pending == nil end)
    assert_received {:telemetry, @answered, _, %{kind: :device}}
  end

  test "a new delegation is a new epoch, and a Task that leaves active is not watched", ctx do
    {conversation_id, watch, worker_pid} = start_task(ctx, "epoch-task")
    Stations.answer({:ok, %{place: :device, connected?: true, sent: 1, vm_status: nil}})
    assert {:ok, _reply} = station_post(ctx, conversation_id, worker_pid, "done", "all_done")
    settle_until(fn -> :sys.get_state(watch, :infinity).pending == nil end)
    assert_received {:telemetry, @answered, _, _}

    # The Router gives the Worker more to do: the station was not given it yet.
    assert {:ok, %{"seq" => seq}} =
             ConversationServer.append_group_conversation_agent_message(
               ctx.group_id,
               conversation_id,
               ctx.router_id,
               %{
                 "content" => "and now test it",
                 "client_request_id" => "epoch-task-2",
                 "delivery_filter" => %{"participant_ids" => [worker_pid]},
                 "metadata" => %{"message_type" => "task_command"}
               }
             )

    settle_until(fn -> match?(%{pending: %{epoch: ^seq}}, :sys.get_state(watch, :infinity)) end)
    Stations.answer({:ok, %{place: :device, connected?: true, sent: seq - 1, vm_status: nil}})
    log = capture_log(fn -> settle_after(1_000) end)
    assert log =~ "stage=not_given place=device vm_status=- epoch=#{seq}"
    assert_received {:telemetry, @stalled, _, %{phase: :not_given, kind: :device}}

    # The Router ends the Task: its timer is void, and no reply is waited for.
    assert {:ok, _conversation} =
             ConversationServer.update_group_conversation(ctx.group_id, conversation_id, %{
               "status" => "ready_for_review"
             })

    settle_until(fn -> :sys.get_state(watch, :infinity).pending == nil end)
    asked = Stations.asked()
    settle_after(3_000)
    assert Stations.asked() == asked
    refute_received {:telemetry, _, _, _}
  end

  test "a station that left its Task is told to the Router once, and the wait ends", ctx do
    # Where the Task runs is on its record: no standing was read, and the
    # Group's Cloud VM left (its Sessions of the Task ended, it answered
    # `gone` to what it was given) before the watch ever saw it there.
    vm = SalixStore.RuntimeIds.cloud_vm_device_id(ctx.group_id)
    {conversation_id, watch, _worker_pid} = start_task(%{ctx | device_id: vm}, "left-task")
    assert Stations.asked() == 0
    assert :sys.get_state(watch, :infinity).place == :cloud_vm

    log = capture_log(fn -> settle_after(1_000) end)

    assert log =~
             "station Task delegation unanswered: stage=station_left place=cloud_vm vm_status=- epoch=1"

    assert_received {:telemetry, @stalled, %{count: 1}, %{phase: :station_left, kind: :cloud_vm}}

    router_pid = router_participant(ctx, conversation_id)
    assert [{@notify, [^router_pid], told}] = watch_messages(ctx, conversation_id)
    assert told["reason"] == "station_left"
    assert told["epoch_seq"] == 1
    assert told["issue"] == nil

    # Nothing to check on: no timer, no more reads, nothing twice.
    assert %{pending: nil, place: :cloud_vm} = :sys.get_state(watch, :infinity)
    assert Stations.asked() == 1
    settle_after(3_000)
    assert Stations.asked() == 1
    assert length(watch_messages(ctx, conversation_id)) == 1
    refute_received {:telemetry, _, _, _}
  end

  # A Worker's Task inside Salix, and a child Task of it on a station that
  # reports back to it (`SalixIM.Provider.Internal`, `report_to: "parent_task"`).
  defp reporting_child(ctx, request_id) do
    {parent, _parent_watch, _parent_worker} = start_task(ctx, request_id <> "-parent", false)

    {child, watch, _worker_pid} =
      start_task(ctx, request_id, true,
        source_refs: %{
          "report_to" => "parent_task",
          "origin_task_conversation_id" => parent,
          "origin_agent_id" => ctx.worker_id
        },
        worker_child_task: %{
          "origin_task_conversation_id" => parent,
          "report_to" => "parent_task"
        }
      )

    {parent, child, watch}
  end

  defp child_reports(ctx, parent) do
    {:ok, reports} =
      messages_of_type(ctx, parent, SalixIM.ChildTaskReport.message_type())

    reports
  end

  # The Router of the child Task is given none of its Messages.
  defp router_told_nothing(ctx, child) do
    assert {:ok, %{"participants" => participants}} =
             Conversations.list_group_conversation_participants(ctx.group_id, child)

    router = Enum.find(participants, &(&1["agent_id"] == ctx.router_id))
    assert router["notification_filter"] == %{"messages" => "none", "statuses" => "none"}

    assert {:ok, messages} =
             Conversations.list_group_conversation_messages(ctx.group_id, child, limit: 20)

    refute Enum.any?(messages, &ConversationMessage.targets_participant?(router, &1))
  end

  test "a child Task that reports to its parent Task tells its parent's Worker, not its Router, of a runtime that cannot start",
       ctx do
    {parent, child, _watch} = reporting_child(ctx, "cannot-start-child")
    Stations.answer(@given)

    Stations.session(
      {:ok,
       %{
         state: :cannot_start,
         pending: 1,
         for_ms: 0,
         last_failure: "the machine login's token runs out"
       }}
    )

    settle_after(1_500)

    assert [report] = child_reports(ctx, parent)

    assert %{
             "child_task_conversation_id" => ^child,
             "child_task_status" => "active",
             "child_task_issue" => "cannot_start"
           } = report["metadata"]

    assert {:ok, %{"participants" => parent_participants}} =
             Conversations.list_group_conversation_participants(ctx.group_id, parent)

    parent_worker = Enum.find(parent_participants, &SalixIM.TaskSessionSlots.primary_worker?/1)
    assert ConversationMessage.targets_participant?(parent_worker, report)
    assert text(report["content"]) =~ "cannot start yet (cannot_start)"

    # The child Task records that it told, so the stage is not told again.
    router_pid = router_participant(ctx, child)
    assert [{@notify, [^router_pid], %{"reason" => "cannot_start"}}] = watch_messages(ctx, child)
    router_told_nothing(ctx, child)

    settle_after(3_000)
    assert [_one] = child_reports(ctx, parent)
    assert length(watch_messages(ctx, child)) == 1
  end

  # A Task the owner made by accepting another person's Task Request.
  defp requested_task(ctx, request_id) do
    start_task(ctx, request_id, true,
      conversation_metadata: %{
        "origin" => %{"provider" => "task_request"},
        "task_request" => %{"id" => "trq_" <> request_id, "sender_name" => "Lin"}
      }
    )
  end

  defp task_status(ctx, conversation_id) do
    {:ok, task} = Conversations.get_group_conversation_record(ctx.group_id, conversation_id)
    task["status"]
  end

  test "a Task from another person's request goes into review once its station is done with a result, without its Router",
       ctx do
    SystemsRuntime.put_env(:salix_im, :task_worker_watch_grace_ms, 1_000)
    {conversation_id, watch, worker_pid} = requested_task(ctx, "requested-review")
    Stations.answer(@given)

    # The result is posted while the station's turn still runs: the Task stays active.
    Stations.session({:ok, %{state: :running, pending: 0, for_ms: 0, last_failure: nil}})
    assert {:ok, _} = station_post(ctx, conversation_id, worker_pid, "the PDF is sent", nil)
    settle_after(2_500)
    assert task_status(ctx, conversation_id) == "active"

    # Its Session is done: the Task waits for the owner's review, and no Router is asked.
    Stations.session({:ok, %{state: :idle, pending: 0, for_ms: 0, last_failure: nil}})
    settle_after(1_500)
    assert task_status(ctx, conversation_id) == "ready_for_review"
    assert status_messages(ctx, conversation_id) == []
    router_told_nothing(ctx, conversation_id)
    assert %{worker_agent_id: nil} = :sys.get_state(watch, :infinity)
  end

  test "a station Task Request freezes first_result_seq promptly under default 60s grace and polls with short backoff under 10m recheck_ms",
       ctx do
    SystemsRuntime.put_env(:salix_im, :task_worker_watch_grace_ms, 60_000)

    SystemsRuntime.put_env(
      :salix_im,
      :station_task_watch,
      Keyword.merge(@thresholds, recheck_ms: :timer.minutes(10), pending_review_poll_ms: 2_000)
    )

    Stations.answer(@given)

    # Case 1: station is already idle when the result lands -> enters ready_for_review
    # after the short 2s settle window (not 60s), freezing first_result_seq before an owner follow-up.
    Stations.session({:ok, %{state: :idle, pending: 0, for_ms: 0, last_failure: nil}})
    {conv_immediate, _watch1, worker_pid1} = requested_task(ctx, "requested-station-immediate")

    assert {:ok, %{"seq" => result_seq1}} =
             station_post(ctx, conv_immediate, worker_pid1, "Station answer A", nil)

    settle_after(2_500)
    assert task_status(ctx, conv_immediate) == "ready_for_review"

    assert {:ok, %{"metadata" => %{"task_request" => %{"first_result_seq" => ^result_seq1}}}} =
             Conversations.get_group_conversation_record(ctx.group_id, conv_immediate)

    # Case 2: station is still running when the first check fires -> uses 2s backoff instead of
    # waiting 10 minutes (recheck_ms), freezing as soon as the session goes idle.
    Stations.session({:ok, %{state: :running, pending: 0, for_ms: 0, last_failure: nil}})
    {conv_backoff, _watch2, worker_pid2} = requested_task(ctx, "requested-station-backoff")

    assert {:ok, %{"seq" => result_seq2}} =
             station_post(ctx, conv_backoff, worker_pid2, "Station answer B", nil)

    settle_after(2_500)
    assert task_status(ctx, conv_backoff) == "active"

    Stations.session({:ok, %{state: :idle, pending: 0, for_ms: 0, last_failure: nil}})
    settle_after(2_500)
    assert task_status(ctx, conv_backoff) == "ready_for_review"

    assert {:ok, %{"metadata" => %{"task_request" => %{"first_result_seq" => ^result_seq2}}}} =
             Conversations.get_group_conversation_record(ctx.group_id, conv_backoff)
  end

  test "a Task from another person's request fails when its station's Worker stops without a result, and waits through a recoverable stall",
       ctx do
    {conversation_id, _watch, _worker_pid} = requested_task(ctx, "requested-stopped")
    Stations.answer(@given)

    # A runtime that cannot start yet may still start: the Task stays active.
    Stations.session(
      {:ok, %{state: :cannot_start, pending: 1, for_ms: 0, last_failure: "overloaded"}}
    )

    settle_after(3_500)
    assert task_status(ctx, conversation_id) == "active"

    # A Session that sits idle after its reminder fails the Task.
    {other, _watch, _worker_pid} = requested_task(ctx, "requested-idle")
    Stations.session({:ok, %{state: :idle, pending: 0, for_ms: 5_000, last_failure: nil}})
    settle_after(3_000)
    assert [{@nudge, _, _}] = watch_messages(ctx, other)
    settle_after(1_500)
    assert task_status(ctx, other) == "failed"
    router_told_nothing(ctx, other)
  end

  # Salix's notice of the Task's sandbox, as `SalixWeb.StationTasks.notice/6` writes it.
  defp sandbox_notice(ctx, conversation_id, worker_pid, key, metadata) do
    ConversationServer.append_group_conversation_agent_message(
      ctx.group_id,
      conversation_id,
      ctx.worker_id,
      %{
        "kind" => "message",
        "actor_type" => "agent",
        "agent_id" => ctx.worker_id,
        "participant_id" => worker_pid,
        "content" => "The sandbox could not run. Reply to try again.",
        "client_request_id" => "sandbox-notice:#{conversation_id}:#{key}",
        "metadata" => Map.put(metadata, "kind", "sandbox_notice")
      }
    )
  end

  test "a Task from another person's request fails once its sandbox failed for good, and not when it was remade",
       ctx do
    Stations.answer(@given)
    Stations.session({:ok, %{state: :running, pending: 1, for_ms: 0, last_failure: nil}})

    # Remade, or a notice that says nothing ended: the Task goes on.
    {remade, _watch, worker_pid} = requested_task(ctx, "requested-sandbox-remade")
    assert {:ok, _} = sandbox_notice(ctx, remade, worker_pid, "remade", %{})
    settle_after(1_500)
    assert task_status(ctx, remade) == "active"

    # Failed, lost, refused for billing or not started because billing did
    # not answer: nothing more runs, so the Task fails at once.
    for reason <- ["sandbox_failed", "sandbox_lost", "billing", "billing_unavailable"] do
      {failed, _watch, worker_pid} = requested_task(ctx, "requested-sandbox-" <> reason)

      assert {:ok, _} =
               sandbox_notice(ctx, failed, worker_pid, reason, %{
                 "sandbox_interruption" => reason
               })

      settle_after(500)
      assert task_status(ctx, failed) == "failed"
      router_told_nothing(ctx, failed)
    end
  end

  test "a Worker's progress before its sandbox stopped for good is no result, and is not checked on",
       ctx do
    SystemsRuntime.put_env(:salix_im, :task_worker_watch_grace_ms, 1_000)
    Stations.answer(@given)
    Stations.session({:ok, %{state: :running, pending: 1, for_ms: 0, last_failure: nil}})
    {task, watch, worker_pid} = requested_task(ctx, "requested-progress-then-failed")

    assert {:ok, _} = station_post(ctx, task, worker_pid, "Half of it is done.", nil)
    settle_after(200)
    assert %{review: %{result_seq: progress}} = watching = :sys.get_state(watch, :infinity)

    assert {:ok, _} =
             sandbox_notice(ctx, task, worker_pid, "failed", %{
               "sandbox_interruption" => "sandbox_failed"
             })

    settle_after(200)
    assert :sys.get_state(watch, :infinity).review == nil

    # Read up to the notice by the Watch as it was then (as when failing the
    # Task did not go through): the progress alone is a result, with the
    # notice after it there is none.
    {:ok, messages} = Conversations.list_group_conversation_messages(ctx.group_id, task, tail: 50)
    notice = Enum.find(messages, &(get_in(&1, ["metadata", "kind"]) == "sandbox_notice"))
    upto = Enum.filter(messages, &(&1["seq"] <= notice["seq"]))

    assert {^progress, _epoch, _at} =
             SalixIM.StationTaskWatch.pending_result(upto -- [notice], watching)

    assert SalixIM.StationTaskWatch.pending_result(upto, watching) == nil

    # The grace runs out: the Task stays failed, never in review.
    settle_after(1_500)
    assert task_status(ctx, task) == "failed"
    router_told_nothing(ctx, task)
  end

  test "a Watch that starts after its sandbox stopped for good still fails the Task", ctx do
    Stations.answer(@given)
    Stations.session({:ok, %{state: :running, pending: 1, for_ms: 0, last_failure: nil}})
    {task, watch, worker_pid} = requested_task(ctx, "requested-failed-unseen")
    {:ok, owner} = ConversationPlacement.ensure_started(ctx.group_id, task)

    # The notice is written while the Watch takes nothing in, and the Watch
    # goes down with its owner before it reads it.
    :ok = :sys.suspend(watch)

    assert {:ok, _} =
             sandbox_notice(ctx, task, worker_pid, "lost", %{
               "sandbox_interruption" => "sandbox_lost"
             })

    assert task_status(ctx, task) == "active"
    ref = Process.monitor(owner)
    Process.exit(owner, :kill)
    settle_receive({:DOWN, ^ref, :process, ^owner, _})

    # Started again, the Watch finds the notice the Task's latest Message.
    {:ok, owner} = ConversationPlacement.ensure_started(ctx.group_id, task)
    assert {:ok, _watch} = ConversationActor.station_task_watch(owner)
    settle_after(500)
    assert task_status(ctx, task) == "failed"
    router_told_nothing(ctx, task)
  end

  test "a Task from another person's request with 60 milestones after its result still enters review and records first_result_seq",
       ctx do
    SystemsRuntime.put_env(:salix_im, :task_worker_watch_grace_ms, 1_000)
    Stations.answer(@given)
    Stations.session({:ok, %{state: :running, pending: 0, for_ms: 0, last_failure: nil}})

    # Live review_check: result A followed by 60 distinct milestones pushing A out of the 50-message tail.
    {live_task, _watch, worker_pid} = requested_task(ctx, "requested-60-milestones-live")

    assert {:ok, %{"seq" => result_seq}} =
             station_post(ctx, live_task, worker_pid, "The answer is 42.", nil)

    last_seq =
      Enum.reduce(1..60, result_seq, fn _, _acc ->
        assert {:ok, %{"seq" => seq}} = milestone(ctx, live_task, worker_pid)
        seq
      end)

    assert last_seq == result_seq + 60

    Stations.session({:ok, %{state: :idle, pending: 0, for_ms: 0, last_failure: nil}})
    settle_after(2_500)
    assert task_status(ctx, live_task) == "ready_for_review"

    assert {:ok, %{"metadata" => %{"task_request" => %{"first_result_seq" => ^result_seq}}}} =
             Conversations.get_group_conversation_record(ctx.group_id, live_task)

    # Restarted Watch (observe): result A + 60 distinct milestones written while Watch was down.
    {restart_task, watch2, worker_pid2} = requested_task(ctx, "requested-60-milestones-restart")
    {:ok, owner2} = ConversationPlacement.ensure_started(ctx.group_id, restart_task)
    :ok = :sys.suspend(watch2)

    assert {:ok, %{"seq" => result_seq2}} =
             station_post(ctx, restart_task, worker_pid2, "Restart answer.", nil)

    last_seq2 =
      Enum.reduce(1..60, result_seq2, fn _, _acc ->
        assert {:ok, %{"seq" => seq}} = milestone(ctx, restart_task, worker_pid2)
        seq
      end)

    assert last_seq2 == result_seq2 + 60

    ref = Process.monitor(owner2)
    Process.exit(owner2, :kill)
    settle_receive({:DOWN, ^ref, :process, ^owner2, _})
    assert task_status(ctx, restart_task) == "active"

    Stations.session({:ok, %{state: :idle, pending: 0, for_ms: 0, last_failure: nil}})
    {:ok, owner2} = ConversationPlacement.ensure_started(ctx.group_id, restart_task)
    assert {:ok, _watch2} = ConversationActor.station_task_watch(owner2)
    settle_after(2_500)
    settle_until(fn -> task_status(ctx, restart_task) == "ready_for_review" end)
    assert task_status(ctx, restart_task) == "ready_for_review"

    assert {:ok, %{"metadata" => %{"task_request" => %{"first_result_seq" => ^result_seq2}}}} =
             Conversations.get_group_conversation_record(ctx.group_id, restart_task)
  end

  test "a late review timer after terminal sandbox_notice + 60 milestones fails the Task instead of entering review",
       ctx do
    SystemsRuntime.put_env(:salix_im, :task_worker_watch_grace_ms, 1_000)
    Stations.answer(@given)
    Stations.session({:ok, %{state: :running, pending: 0, for_ms: 0, last_failure: nil}})

    {task, watch, worker_pid} = requested_task(ctx, "requested-late-review-after-sandbox-fail")
    {:ok, owner} = ConversationPlacement.ensure_started(ctx.group_id, task)

    # Worker posts progress at seq=2; Watch arms its review timer for progress_seq.
    assert {:ok, %{"seq" => progress_seq}} =
             station_post(ctx, task, worker_pid, "Partial progress.", nil)

    settle_after(200)
    assert %{review: %{result_seq: ^progress_seq}} = :sys.get_state(watch, :infinity)

    # Suspend Watch while terminal sandbox_notice + 60 distinct milestones land,
    # pushing the notice out of the 50-message tail before the review timer runs.
    :ok = :sys.suspend(watch)

    assert {:ok, %{"seq" => notice_seq}} =
             sandbox_notice(ctx, task, worker_pid, "late-review-failed", %{
               "sandbox_interruption" => "sandbox_failed"
             })

    last_seq =
      Enum.reduce(1..60, notice_seq, fn _, _acc ->
        assert {:ok, %{"seq" => seq}} = milestone(ctx, task, worker_pid)
        seq
      end)

    assert last_seq == notice_seq + 60

    # Even a direct child_result_ready from the Watch for the old progress_seq must be rejected by ConversationActor.
    test_pid = self()

    :sys.replace_state(watch, fn watch_state ->
      send(
        test_pid,
        {:direct_ready, ConversationActor.child_result_ready(owner, last_seq, progress_seq)}
      )

      watch_state
    end)

    assert_received {:direct_ready, {:ok, "active"}}

    Stations.session({:ok, %{state: :idle, pending: 0, for_ms: 0, last_failure: nil}})
    :ok = :sys.resume(watch)
    settle_after(2_500)

    assert task_status(ctx, task) == "failed"
    router_told_nothing(ctx, task)
  end

  @tag timeout: 180_000
  test "a restarted Watch recovers a Task result past 1,050 milestones in O(1) without paging",
       ctx do
    SystemsRuntime.put_env(:salix_im, :task_worker_watch_grace_ms, 1_000)
    Stations.answer(@given)
    Stations.session({:ok, %{state: :running, pending: 0, for_ms: 0, last_failure: nil}})

    {task, watch, worker_pid} = requested_task(ctx, "requested-1060-milestones-restart")
    {:ok, owner} = ConversationPlacement.ensure_started(ctx.group_id, task)
    :ok = :sys.suspend(watch)

    assert {:ok, %{"seq" => result_seq}} =
             station_post(ctx, task, worker_pid, "Deep milestone answer.", nil)

    # Append one milestone through the live ConversationServer path, then clone
    # its persisted row to reach 1,060 milestones before killing and restarting
    # the owner so Watch recovery reads the same DB shape without 1,060 serial
    # GenServer calls.
    assert {:ok, %{"seq" => first_milestone_seq}} = milestone(ctx, task, worker_pid)
    assert first_milestone_seq == result_seq + 1

    %{
      rows: [
        [thread_root_message_id, req_identity_tpl, req_fingerprint, payload_tpl, body_updated_at]
      ]
    } =
      Repo.query!(
        """
        SELECT thread_root_message_id, request_identity, request_fingerprint, payload, body_updated_at
        FROM salix_conversation_messages
        WHERE group_id = $1 AND conversation_id = $2 AND seq = $3
        """,
        [ctx.group_id, task, first_milestone_seq]
      )

    msg_tpl = :erlang.binary_to_term(payload_tpl, [:safe])

    bulk_rows =
      for offset <- 2..1_060 do
        seq = result_seq + offset
        msg_id = "#{msg_tpl["message_id"]}-bulk-#{offset}"
        req_id = "#{msg_tpl["client_request_id"]}-bulk-#{offset}"
        req_identity = if is_binary(req_identity_tpl), do: "#{req_identity_tpl}-bulk-#{offset}"

        msg =
          msg_tpl
          |> Map.put("seq", seq)
          |> Map.put("message_id", msg_id)
          |> Map.put("client_request_id", req_id)
          |> then(&if(req_identity, do: Map.put(&1, "request_identity", req_identity), else: &1))

        %{
          group_id: ctx.group_id,
          conversation_id: task,
          seq: seq,
          message_id: msg_id,
          thread_root_message_id: thread_root_message_id,
          request_identity: req_identity,
          request_fingerprint: req_fingerprint,
          revision: 1,
          payload: :erlang.term_to_binary(msg),
          body_updated_at: body_updated_at
        }
      end

    Enum.chunk_every(bulk_rows, 500)
    |> Enum.each(&Repo.insert_all("salix_conversation_messages", &1))

    last_seq = result_seq + 1_060

    %{num_rows: 1} =
      Repo.query!(
        """
        UPDATE salix_conversations
        SET message_tail_seq = $3, revision = revision + 1
        WHERE group_id = $1 AND conversation_id = $2
        """,
        [ctx.group_id, task, last_seq]
      )

    assert last_seq == result_seq + 1_060

    ref = Process.monitor(owner)
    Process.exit(owner, :kill)
    settle_receive({:DOWN, ^ref, :process, ^owner, _})
    assert task_status(ctx, task) == "active"

    Stations.session({:ok, %{state: :idle, pending: 0, for_ms: 0, last_failure: nil}})
    {:ok, owner} = ConversationPlacement.ensure_started(ctx.group_id, task)
    assert {:ok, watch} = ConversationActor.station_task_watch(owner)
    assert %{review: %{result_seq: ^result_seq}} = :sys.get_state(watch, :infinity)
    settle_after(2_500)

    assert task_status(ctx, task) == "ready_for_review"

    assert {:ok, %{"metadata" => %{"task_request" => %{"first_result_seq" => ^result_seq}}}} =
             Conversations.get_group_conversation_record(ctx.group_id, task)
  end

  test "a Task from another person's request fails when a terminal sandbox notice is followed by a milestone",
       ctx do
    Stations.answer(@given)
    Stations.session({:ok, %{state: :running, pending: 1, for_ms: 0, last_failure: nil}})

    # Live path: milestone lands before the Watch processes the terminal sandbox_notice,
    # causing the initial seq-fenced stop to hit :stale; Watch re-observes and fails the Task.
    {live_task, watch, worker_pid} = requested_task(ctx, "requested-sandbox-then-milestone-live")
    :ok = :sys.suspend(watch)

    assert {:ok, _} =
             sandbox_notice(ctx, live_task, worker_pid, "failed-live", %{
               "sandbox_interruption" => "sandbox_failed"
             })

    assert {:ok, _} = milestone(ctx, live_task, worker_pid)
    :ok = :sys.resume(watch)
    settle_after(500)
    assert task_status(ctx, live_task) == "failed"

    # Restart path: Watch starts after both terminal sandbox_notice and milestone landed.
    {restart_task, watch2, worker_pid2} =
      requested_task(ctx, "requested-sandbox-then-milestone-restart")

    {:ok, owner2} = ConversationPlacement.ensure_started(ctx.group_id, restart_task)
    :ok = :sys.suspend(watch2)

    assert {:ok, _} =
             sandbox_notice(ctx, restart_task, worker_pid2, "lost-restart", %{
               "sandbox_interruption" => "sandbox_lost"
             })

    assert {:ok, _} = milestone(ctx, restart_task, worker_pid2)
    assert task_status(ctx, restart_task) == "active"
    ref = Process.monitor(owner2)
    Process.exit(owner2, :kill)
    settle_receive({:DOWN, ^ref, :process, ^owner2, _})

    {:ok, owner2} = ConversationPlacement.ensure_started(ctx.group_id, restart_task)
    assert {:ok, _watch2} = ConversationActor.station_task_watch(owner2)
    settle_after(500)
    assert task_status(ctx, restart_task) == "failed"
  end

  test "a cloud_vm_notice is not treated as a Worker result", _ctx do
    at = SystemsClock.system_time(:millisecond)

    state = %{
      worker_agent_id: "agt_w",
      worker_participant_id: "prt_w",
      worker_participant_ids: ["prt_w"],
      self_review?: true
    }

    messages = [
      %{
        "seq" => 1,
        "message_id" => "msg_1",
        "actor_type" => "user",
        "participant_id" => "prt_owner",
        "content" => [%{"type" => "text", "text" => "do the work"}],
        "metadata" => %{"wake_targets" => ["prt_w"]},
        "created_at" => at
      },
      %{
        "seq" => 2,
        "message_id" => "msg_2",
        "actor_type" => "agent",
        "agent_id" => "agt_w",
        "participant_id" => "prt_w",
        "content" => [%{"type" => "text", "text" => "Cloud VM cutover complete."}],
        "metadata" => %{"kind" => "cloud_vm_notice"},
        "created_at" => at + 1_000
      }
    ]

    assert SalixIM.StationTaskWatch.pending_result(messages, state) == nil
  end

  test "a Worker's progress before the runtime's report that it stopped is no result for task_request Tasks, while non-task_request child Tasks keep review behavior",
       _ctx do
    ids = %{worker_participant_id: "prt_w", worker_agent_id: "agt_w", task_request?: true}
    at = SystemsClock.system_time(:millisecond)

    asked = fn seq ->
      %{
        "seq" => seq,
        "message_id" => "msg_#{seq}",
        "actor_type" => "user",
        "participant_id" => "prt_owner",
        "content" => [%{"type" => "text", "text" => "check the quote"}],
        "metadata" => %{"wake_targets" => ["prt_w"]},
        "created_at" => at
      }
    end

    said = fn seq, text, metadata ->
      %{
        "seq" => seq,
        "message_id" => "msg_#{seq}",
        "actor_type" => "agent",
        "agent_id" => "agt_w",
        "participant_id" => "prt_w",
        "content" => [%{"type" => "text", "text" => text}],
        "metadata" => metadata,
        "created_at" => at
      }
    end

    progress = [asked.(1), said.(2, "Half of it is done.", %{})]
    stopped = progress ++ [said.(3, "The Worker stopped.", %{"worker_task_failure" => true})]

    # Progress alone is the result; once the runtime reports the stop, it is not.
    assert {:review, 1, 2, _} = TaskWorkerWatch.decide(progress, ids, :stopped, nil, "v1")

    assert {:notify, 1, "worker_task_failure"} =
             TaskWorkerWatch.decide(stopped, ids, :stopped, nil, "v1")

    # Non-task_request self-reviewing child Tasks (report_to_parent?: true, task_request?: false)
    # keep their existing review behavior instead of being reclassified as worker_task_failure.
    child_ids = %{
      worker_participant_id: "prt_w",
      worker_agent_id: "agt_w",
      self_reviewing?: true,
      task_request?: false
    }

    assert {:review, 1, 3, _} = TaskWorkerWatch.decide(stopped, child_ids, :stopped, nil, "v1")

    # The owner asks again and the Worker answers: that answer is the result.
    again = stopped ++ [asked.(4), said.(5, "The quote is $1,200.", %{})]
    assert {:review, 4, 5, _} = TaskWorkerWatch.decide(again, ids, :stopped, nil, "v1")
  end

  test "a Task from another person's request accepted before its Router was made silent keeps that Router out all the same",
       ctx do
    SystemsRuntime.put_env(:salix_im, :task_worker_watch_grace_ms, 1_000)
    # As a release from before made it: the Router's delegator takes every Message.
    {conversation_id, _watch, worker_pid} = start_task(ctx, "requested-legacy")
    router = router_of(ctx, conversation_id)
    assert router["notification_filter"]["messages"] == "all"

    assert {:ok, _} =
             ConversationServer.update_group_conversation(ctx.group_id, conversation_id, %{
               "metadata" => %{
                 "origin" => %{"provider" => "task_request"},
                 "task_request" => %{"id" => "trq_requested-legacy", "sender_name" => "Lin"}
               }
             })

    # The release comes: the Task's owner and its watch start again.
    SalixIM.TestSupport.Fleet.stop_all!()
    assert {:ok, owner} = ConversationPlacement.ensure_started(ctx.group_id, conversation_id)
    assert {:ok, watch} = ConversationActor.station_task_watch(owner)
    settle_until(fn -> :sys.get_state(watch, :infinity).pending != nil end)
    assert router_of(ctx, conversation_id)["notification_filter"]["messages"] == "all"

    Stations.answer(@given)
    Stations.session({:ok, %{state: :idle, pending: 0, for_ms: 0, last_failure: nil}})
    assert {:ok, _} = station_post(ctx, conversation_id, worker_pid, "the PDF is sent", nil)
    settle_after(2_500)

    assert task_status(ctx, conversation_id) == "ready_for_review"

    {:ok, messages} =
      Conversations.list_group_conversation_messages(ctx.group_id, conversation_id, limit: 20)

    assert Enum.any?(messages, &(&1["actor_type"] == "agent"))
    refute Enum.any?(messages, &ConversationMessage.targets_participant?(router, &1))
    assert status_messages(ctx, conversation_id) == []
  end

  defp router_of(ctx, conversation_id) do
    {:ok, %{"participants" => participants}} =
      Conversations.list_group_conversation_participants(ctx.group_id, conversation_id)

    Enum.find(participants, &(&1["agent_id"] == ctx.router_id))
  end

  test "a Task from another person's request judged stopped on Messages before the owner's latest stays active",
       ctx do
    {conversation_id, watch, worker_pid} = requested_task(ctx, "requested-stale-stop")
    {:ok, owner} = ConversationPlacement.ensure_started(ctx.group_id, conversation_id)
    {:ok, task} = Conversations.get_group_conversation_record(ctx.group_id, conversation_id)
    judged_on = task["message_tail_seq"]

    # The owner asks for more after the stop was judged.
    assert {:ok, _} = delegate(ctx, conversation_id, worker_pid, "and the OFD too")

    # The watch tells the owner the Worker stopped, as it would (only a watch may).
    stop = fn tail ->
      test = self()

      :sys.replace_state(watch, fn watch_state ->
        send(test, {:stopped, ConversationActor.task_request_worker_stopped(owner, tail)})
        watch_state
      end)

      assert_received {:stopped, result}
      result
    end

    assert {:ok, "active"} = stop.(judged_on)
    assert task_status(ctx, conversation_id) == "active"

    # Judged again, then the station's Worker replies before the Task is failed: it stays active too,
    # even at the current tail_seq because an active pending Worker result supersedes a stop.
    {:ok, task} = Conversations.get_group_conversation_record(ctx.group_id, conversation_id)
    judged_again = task["message_tail_seq"]
    assert {:ok, _} = station_post(ctx, conversation_id, worker_pid, "the OFD is sent", nil)
    assert {:ok, status} = stop.(judged_again)
    assert status != "failed"

    {:ok, task} = Conversations.get_group_conversation_record(ctx.group_id, conversation_id)
    assert {:ok, "active"} = stop.(task["message_tail_seq"])

    # A new delegation clears the pending result; stopping at its tail fails the Task.
    assert {:ok, _} = delegate(ctx, conversation_id, worker_pid, "confirm receipt")
    {:ok, task} = Conversations.get_group_conversation_record(ctx.group_id, conversation_id)
    assert {:ok, "failed"} = stop.(task["message_tail_seq"])
  end

  test "task_request_worker_stopped with a stale interruption_seq is rejected even when tail_seq matches",
       ctx do
    {conversation_id, watch, worker_pid} = requested_task(ctx, "requested-stale-interruption-seq")
    {:ok, owner} = ConversationPlacement.ensure_started(ctx.group_id, conversation_id)
    :ok = :sys.suspend(watch)

    assert {:ok, %{"seq" => interruption_seq}} =
             sandbox_notice(ctx, conversation_id, worker_pid, "stale-interruption", %{
               "sandbox_interruption" => "sandbox_failed"
             })

    # A new delegation clears pending_interruption and advances message_tail_seq.
    assert {:ok, %{"seq" => new_tail}} =
             delegate(ctx, conversation_id, worker_pid, "retry with a new delegation")

    test_pid = self()

    :sys.replace_state(watch, fn watch_state ->
      send(
        test_pid,
        {:stale_stop,
         ConversationActor.task_request_worker_stopped(owner, new_tail, interruption_seq)}
      )

      watch_state
    end)

    assert_received {:stale_stop, {:ok, "active"}}
    assert task_status(ctx, conversation_id) == "active"
    :ok = :sys.resume(watch)
  end

  test "non-terminal runtime notices do not satisfy a pending delegation on a Task from another person's request",
       ctx do
    Stations.answer(@given)
    Stations.session({:ok, %{state: :idle, pending: 0, for_ms: 10_000, last_failure: nil}})

    for kind <- [:none, :cloud_vm_notice, :non_terminal_sandbox_notice] do
      {task, _watch, worker_pid} =
        requested_task(ctx, "requested-runtime-notice-#{kind}")

      case kind do
        :none ->
          :ok

        :cloud_vm_notice ->
          assert {:ok, _} =
                   ConversationServer.append_group_conversation_agent_message(
                     ctx.group_id,
                     task,
                     ctx.worker_id,
                     %{
                       "kind" => "message",
                       "actor_type" => "agent",
                       "agent_id" => ctx.worker_id,
                       "participant_id" => worker_pid,
                       "content" => "Cloud VM resumed.",
                       "client_request_id" => "cloud-vm-notice:#{task}",
                       "metadata" => %{"kind" => "cloud_vm_notice"}
                     }
                   )

        :non_terminal_sandbox_notice ->
          assert {:ok, _} =
                   sandbox_notice(ctx, task, worker_pid, "remade", %{
                     "sandbox_interruption" => "sandbox_remade"
                   })
      end

      settle_after(3_000)
      assert Enum.any?(watch_messages(ctx, task), &match?({@nudge, _, _}, &1))
      settle_after(2_000)
      assert task_status(ctx, task) == "failed"
    end

    # Restart recovery path: non-terminal runtime notice written while Watch was down
    # still leaves `pending` active after restart and leads to nudge + failed.
    {restart_task, watch2, worker_pid2} =
      requested_task(ctx, "requested-runtime-notice-restart")

    {:ok, owner2} = ConversationPlacement.ensure_started(ctx.group_id, restart_task)
    :ok = :sys.suspend(watch2)

    assert {:ok, _} =
             sandbox_notice(ctx, restart_task, worker_pid2, "remade-restart", %{
               "sandbox_interruption" => "sandbox_remade"
             })

    ref = Process.monitor(owner2)
    Process.exit(owner2, :kill)
    settle_receive({:DOWN, ^ref, :process, ^owner2, _})

    {:ok, owner2} = ConversationPlacement.ensure_started(ctx.group_id, restart_task)
    assert {:ok, watch2} = ConversationActor.station_task_watch(owner2)
    settle_after(200)
    assert :sys.get_state(watch2, :infinity).pending != nil

    settle_after(3_000)
    assert Enum.any?(watch_messages(ctx, restart_task), &match?({@nudge, _, _}, &1))
    settle_after(2_000)
    assert task_status(ctx, restart_task) == "failed"
  end

  test "a Task from another person's request told of a station that cannot start yet still fails when that station then leaves",
       ctx do
    {conversation_id, _watch, _worker_pid} = requested_task(ctx, "requested-stall-left")
    Stations.answer(@given)

    Stations.session(
      {:ok, %{state: :cannot_start, pending: 1, for_ms: 0, last_failure: "overloaded"}}
    )

    settle_after(3_500)
    assert task_status(ctx, conversation_id) == "active"

    assert [{@notify, _, %{"reason" => "cannot_start", "epoch_seq" => 1}}] =
             watch_messages(ctx, conversation_id)

    # The same delegation: the station is gone.
    Stations.answer(:not_station)
    settle_after(2_000)
    assert task_status(ctx, conversation_id) == "failed"
    router_told_nothing(ctx, conversation_id)
  end

  test "a Task from another person's request told of a station that cannot start yet still fails when its Session then sits idle after a reminder",
       ctx do
    {conversation_id, _watch, _worker_pid} = requested_task(ctx, "requested-stall-idle")
    Stations.answer(@given)

    Stations.session(
      {:ok, %{state: :cannot_start, pending: 1, for_ms: 0, last_failure: "overloaded"}}
    )

    settle_after(3_500)
    assert task_status(ctx, conversation_id) == "active"

    # The same delegation: its Session starts, then sits idle without a reply.
    Stations.session({:ok, %{state: :idle, pending: 0, for_ms: 5_000, last_failure: nil}})
    settle_after(1_500)
    assert Enum.any?(watch_messages(ctx, conversation_id), &match?({@nudge, _, _}, &1))
    assert task_status(ctx, conversation_id) == "active"
    settle_after(1_500)
    assert task_status(ctx, conversation_id) == "failed"
    router_told_nothing(ctx, conversation_id)
  end

  test "a Task from another person's request whose Worker records a milestone as its stop is judged is judged again, then fails",
       ctx do
    {conversation_id, _watch, worker_pid} = requested_task(ctx, "requested-milestone")
    test = self()

    # The watch read the Task's Messages; as it asks where the station stands,
    # the Worker records a milestone and the station leaves.
    Stations.answer(fn ->
      Stations.answer(:not_station)
      send(test, {:milestone, milestone(ctx, conversation_id, worker_pid)})
      :not_station
    end)

    settle_after(3_500)
    assert_received {:milestone, {:ok, _}}

    # That judgment was on Messages before the milestone: it fails nothing and
    # tells nothing; judged again on the milestone, the Task fails.
    settle_after(3_000)
    assert task_status(ctx, conversation_id) == "failed"
    router_told_nothing(ctx, conversation_id)
  end

  test "a child Task whose station left tells its parent's Worker once, not its Router", ctx do
    vm = SalixStore.RuntimeIds.cloud_vm_device_id(ctx.group_id)
    {parent, child, watch} = reporting_child(%{ctx | device_id: vm}, "left-child")

    settle_after(1_000)

    assert [%{"metadata" => %{"child_task_issue" => "station_left"}} = report] =
             child_reports(ctx, parent)

    assert text(report["content"]) =~ child
    assert %{pending: nil} = :sys.get_state(watch, :infinity)
    router_told_nothing(ctx, child)

    settle_after(3_000)
    assert [_one] = child_reports(ctx, parent)
  end

  test "a station that leaves after the Router was told is not told again", ctx do
    {conversation_id, watch, worker_pid} = start_task(ctx, "left-after-told-task")
    Stations.answer(@given)
    Stations.session({:ok, %{state: :idle, pending: 0, for_ms: 5_000, last_failure: nil}})

    # Reminded at 1 s, told at 2 s: the epoch's one notification is in the Task.
    settle_until(fn -> length(watch_messages(ctx, conversation_id)) == 2 end)
    router_pid = router_participant(ctx, conversation_id)

    assert [
             {@nudge, [^worker_pid], _},
             {@notify, [^router_pid], %{"reason" => "stopped_after_reminder"}}
           ] =
             watch_messages(ctx, conversation_id)

    assert_received {:telemetry, @stalled, _, %{phase: :idle_no_reply}}

    # The reminder reached a station whose Sessions of the Task ended: `gone`, and it left.
    Stations.answer(:not_station)

    log =
      capture_log(fn ->
        settle_until(fn -> :sys.get_state(watch, :infinity).pending == nil end)
      end)

    refute log =~ "stage=station_left"
    assert length(watch_messages(ctx, conversation_id)) == 2
    refute_received {:telemetry, @stalled, _, _}
  end

  test "a delegation older than stale_ms when the watch finds it is not reported", ctx do
    log =
      capture_log(fn ->
        {conversation_id, watch, worker_pid} =
          start_task(ctx, "stale-task", true,
            created_at: SystemsClock.system_time(:millisecond) - 120_000
          )

        assert %{pending: %{epoch: 1, stale: true, timer: nil}} = :sys.get_state(watch, :infinity)

        Stations.answer(
          {:ok, %{place: :cloud_vm, connected?: false, sent: 0, vm_status: "archived"}}
        )

        settle_after(3_000)
        assert Stations.asked() == 0
        refute_received {:telemetry, _, _, _}

        # Answered after all: not measured, as the watch did not wait for it.
        assert {:ok, _reply} = station_post(ctx, conversation_id, worker_pid, "late", "all_done")
        settle_until(fn -> :sys.get_state(watch, :infinity).pending == nil end)
        refute_received {:telemetry, _, _, _}
      end)

    assert log =~ "station Task delegation older than stale_ms is not watched: epoch=1"
    refute log =~ "station Task delegation unanswered"
  end

  test "a standing that cannot be read is asked again, not taken for a stage", ctx do
    {_conversation_id, watch, _worker_pid} = start_task(ctx, "unread-standing-task")
    Stations.answer({:error, :workload_unavailable})

    log = capture_log(fn -> settle_after(1_000) end)
    assert log =~ "standing not read, checked again"
    refute log =~ "station Task delegation unanswered"
    refute_received {:telemetry, @stalled, _, _}
    assert Stations.asked() == 1
    assert %{pending: %{epoch: 1, reported: [], timer: timer}} = :sys.get_state(watch, :infinity)
    assert is_reference(timer)

    Stations.answer({:ok, %{place: :cloud_vm, connected?: false, sent: 0, vm_status: "ready"}})
    settle_after(1_000)
    assert_received {:telemetry, @stalled, _, %{phase: :station_offline, kind: :cloud_vm}}
  end

  test "a delegation older than the Message window is still waited for", ctx do
    {conversation_id, watch, worker_pid} = start_task(ctx, "window-task")

    # Keep the first and last notes on the full append path and bulk-seed the
    # 48 interior notes so the delegation (seq 1) still lands outside the 50-message window.
    append_note = fn n ->
      assert {:ok, msg} =
               ConversationServer.append_group_conversation_agent_message(
                 ctx.group_id,
                 conversation_id,
                 ctx.router_id,
                 %{
                   "content" => "note #{n}",
                   "client_request_id" => "window-task-note-#{n}",
                   "delivery_filter" => %{"participant_ids" => []}
                 }
               )

      msg
    end

    first_note = append_note.(1)

    %{rows: [[raw_note_payload]]} =
      Repo.query!(
        "SELECT payload FROM salix_conversation_messages WHERE group_id = $1 AND conversation_id = $2 AND message_id = $3",
        [ctx.group_id, conversation_id, first_note["message_id"]]
      )

    note_template = :erlang.binary_to_term(raw_note_payload, [:safe])
    note_scope = SalixIM.ConversationPGStore.new(ctx.group_id, conversation_id)

    interior_notes =
      for n <- 2..49 do
        message_id = Ids.new_message_id()
        client_request_id = "window-task-note-#{n}"

        record =
          note_template
          |> Map.put("message_id", message_id)
          |> Map.put("seq", first_note["seq"] + (n - 1))
          |> Map.put("content", [%{"type" => "text", "text" => "note #{n}"}])
          |> Map.put("client_request_id", client_request_id)
          |> Map.put(
            "request_identity",
            ConversationMessage.request_identity(%{"client_request_id" => client_request_id})
          )
          |> Map.put("thread_root_message_id", message_id)

        record =
          Map.put(record, "request_fingerprint", ConversationMessage.request_fingerprint(record))

        %{record: record, revision: 1, tombstone: false, archive_first_seq: nil}
      end

    :ok = SalixIM.ConversationPGStore.import_messages!(note_scope, interior_notes)

    Repo.query!(
      "UPDATE salix_conversations SET message_tail_seq = $3, revision = revision + 1 WHERE group_id = $1 AND conversation_id = $2",
      [ctx.group_id, conversation_id, first_note["seq"] + 48]
    )

    assert %{"seq" => 51} = append_note.(50)

    settle()
    assert %{pending: %{epoch: 1}} = :sys.get_state(watch, :infinity)
    Stations.answer({:ok, %{place: :cloud_vm, connected?: true, sent: 51, vm_status: "ready"}})
    settle_after(1_000)
    assert %{pending: %{epoch: 1, timer: timer}} = :sys.get_state(watch, :infinity)
    assert is_reference(timer)

    assert {:ok, _reply} = station_post(ctx, conversation_id, worker_pid, "done", "all_done")
    settle_until(fn -> :sys.get_state(watch, :infinity).pending == nil end)
    assert_received {:telemetry, @answered, %{duration: waited}, %{kind: :device}}
    assert waited >= 1_000
  end

  test "a failure inside the watch is logged and the check made again", ctx do
    {conversation_id, watch, _worker_pid} = start_task(ctx, "failing-task")
    assert {:ok, owner} = ConversationPlacement.ensure_started(ctx.group_id, conversation_id)
    Stations.answer(:raise)

    log = capture_log(fn -> settle_after(1_000) end)
    assert log =~ "station task watch #{conversation_id} failed and checks again"
    assert log =~ "the station port fell over"
    assert Process.alive?(watch) and Process.alive?(owner)
    assert Stations.asked() == 1
    assert %{pending: %{epoch: 1, timer: timer}} = :sys.get_state(watch, :infinity)
    assert is_reference(timer)

    Stations.answer({:ok, %{place: :cloud_vm, connected?: false, sent: 0, vm_status: "ready"}})
    settle_after(1_000)
    assert_received {:telemetry, @stalled, _, %{phase: :station_offline, kind: :cloud_vm}}
  end

  test "the metrics' labels are finite" do
    metrics = Salix.Telemetry.metrics()

    stalled = Enum.find(metrics, &(&1.name == [:salix, :station_tasks, :stalled, :total]))
    assert stalled.tags == [:phase, :kind]

    assert stalled.tag_values.(%{phase: :vm_not_ready, kind: :cloud_vm}) ==
             %{phase: "vm_not_ready", kind: "cloud_vm"}

    for phase <- [:idle_no_reply, :cannot_start, :station_left, :given_no_reply] do
      assert stalled.tag_values.(%{phase: phase, kind: :device}).phase == Atom.to_string(phase)
    end

    assert stalled.tag_values.(%{phase: :bogus, kind: "dev-station-1"}) ==
             %{phase: "other", kind: "other"}

    reply = Enum.find(metrics, &(&1.name == [:salix, :station_tasks, :first_reply, :seconds]))
    assert reply.tags == [:kind]
    assert reply.tag_values.(%{kind: :device}).kind == "device"

    assert reply.tag_values.(%{}).kind == "other"
  end

  # A Task of the Router's for the Worker, run on the station `ctx.device_id`
  # (or by a Salix Session of the Worker's), with its watch and the Worker's
  # participant id.
  defp start_task(ctx, request_id, station? \\ true, opts \\ []) do
    command = "Summarize the thread and report back."
    created_at = Keyword.get(opts, :created_at, SystemsClock.system_time(:millisecond))

    attrs =
      %{
        "content" => command,
        "client_request_id" => request_id,
        "schedule" => %{"schedule_id" => nil, "command" => command},
        "initial_message_attrs" => %{
          "kind" => "message",
          "actor_type" => "agent",
          "agent_id" => ctx.router_id,
          "content" => command,
          "metadata" => %{"message_type" => "task_command"},
          "client_request_id" => "delegate-" <> request_id,
          "created_at" => created_at
        }
      }
      |> then(fn attrs ->
        if station?,
          do: Map.put(attrs, "runs_on", %{"kind" => "station", "device_id" => ctx.device_id}),
          else: attrs
      end)
      |> then(fn attrs ->
        case Keyword.get(opts, :source_refs) do
          nil -> attrs
          refs -> Map.put(attrs, "source_refs", refs)
        end
      end)
      |> then(fn attrs ->
        case Keyword.get(opts, :conversation_metadata) do
          nil -> attrs
          metadata -> Map.put(attrs, "conversation_metadata", metadata)
        end
      end)
      |> then(fn attrs ->
        case Keyword.get(opts, :worker_child_task) do
          nil -> attrs
          record -> Map.put(attrs, "worker_child_task", record)
        end
      end)

    assert {:ok, conversation_id} =
             ConversationServer.reserve_task_conversation_id(
               ctx.group_id,
               ctx.router_id,
               ctx.worker_id,
               attrs
             )

    assert {:ok, %{"conversation_id" => ^conversation_id}} =
             TaskConversationInput.create_with_id(
               ctx.group_id,
               conversation_id,
               ctx.router_id,
               ctx.worker_id,
               attrs
             )

    assert {:ok, %{"participants" => participants}} =
             Conversations.list_group_conversation_participants(ctx.group_id, conversation_id)

    worker = Enum.find(participants, &(&1["agent_id"] == ctx.worker_id))
    assert TaskConversationInput.station_worker?(worker) == station?

    assert {:ok, owner} = ConversationPlacement.ensure_started(ctx.group_id, conversation_id)
    assert {:ok, watch} = ConversationActor.station_task_watch(owner)

    if station?,
      do: settle_until(fn -> :sys.get_state(watch, :infinity).pending != nil end),
      else: settle()

    {conversation_id, watch, worker["participant_id"]}
  end

  # The station's Session takes part in the Task, as `SalixWeb.StationTasks`
  # records it (the test's station port records nothing).
  defp station_row!(ctx, conversation_id) do
    :ok =
      SalixStore.StationTaskSessions.join(%{
        tenant_id: ctx.tenant_id,
        group_id: ctx.group_id,
        conversation_id: conversation_id,
        device_id: ctx.device_id,
        session: "ember:c-1",
        agent_id: ctx.worker_id
      })
  end

  defp now, do: SystemsClock.system_time(:millisecond)

  defp text(content) when is_binary(content), do: content

  defp text(content) when is_list(content),
    do: content |> Enum.map(&(&1["text"] || "")) |> Enum.join("\n")

  # The watch's Messages in the Task, oldest first: each one's type, who it
  # was delivered to, and what it recorded. With `all`, every Message that is
  # not the first delegation (watch Messages as `{type, targets, facts}`, the
  # rest as their actor type).
  defp watch_messages(ctx, conversation_id, all \\ false) do
    assert {:ok, messages} =
             Conversations.list_group_conversation_messages(ctx.group_id, conversation_id,
               limit: 20
             )

    messages
    |> Enum.drop(1)
    |> Enum.flat_map(fn message ->
      case get_in(message, ["metadata", "message_type"]) do
        type when type in [@nudge, @notify] ->
          [
            {type, get_in(message, ["delivery_filter", "participant_ids"]),
             get_in(message, ["metadata", "task_worker_watch"])}
          ]

        _other ->
          if all, do: [message["actor_type"]], else: []
      end
    end)
  end

  # The Router's `task_status_pending` Messages: who each was delivered to, and what it recorded.
  defp status_messages(ctx, conversation_id) do
    {:ok, messages} =
      messages_of_type(ctx, conversation_id, SalixIM.TaskWorkerWatch.status_type())

    Enum.map(
      messages,
      &{get_in(&1, ["delivery_filter", "participant_ids"]),
       get_in(&1, ["metadata", "task_worker_watch"])}
    )
  end

  defp messages_of_type(ctx, conversation_id, type) do
    with {:ok, messages} <-
           Conversations.list_group_conversation_messages(ctx.group_id, conversation_id,
             limit: 20
           ),
         do: {:ok, Enum.filter(messages, &(get_in(&1, ["metadata", "message_type"]) == type))}
  end

  defp router_participant(ctx, conversation_id) do
    assert {:ok, %{"participants" => participants}} =
             Conversations.list_group_conversation_participants(ctx.group_id, conversation_id)

    Enum.find(participants, &(&1["agent_id"] == ctx.router_id))["participant_id"]
  end

  # The Router gives the Worker more to do.
  defp delegate(ctx, conversation_id, worker_pid, text) do
    ConversationServer.append_group_conversation_agent_message(
      ctx.group_id,
      conversation_id,
      ctx.router_id,
      %{
        "content" => text,
        "client_request_id" => "#{conversation_id}:#{text}",
        "delivery_filter" => %{"participant_ids" => [worker_pid]},
        "metadata" => %{"message_type" => "task_command"}
      }
    )
  end

  # A step the station's Worker records: no reply, no delegation.
  defp milestone(ctx, conversation_id, worker_pid) do
    ConversationServer.append_group_conversation_agent_message(
      ctx.group_id,
      conversation_id,
      ctx.worker_id,
      %{
        "kind" => "message",
        "actor_type" => "agent",
        "agent_id" => ctx.worker_id,
        "participant_id" => worker_pid,
        "content" => [%{"type" => "milestone", "title" => "Read the invoice"}],
        "client_request_id" =>
          "milestone:#{conversation_id}:#{SystemsRuntime.Proc.unique_integer([:positive, :monotonic])}"
      }
    )
  end

  # What the station's Session posts into the Task as the Worker (`task.post`).
  defp sandbox_notice(ctx, conversation_id, worker_pid) do
    ConversationServer.append_group_conversation_agent_message(
      ctx.group_id,
      conversation_id,
      ctx.worker_id,
      %{
        "kind" => "message",
        "actor_type" => "agent",
        "agent_id" => ctx.worker_id,
        "participant_id" => worker_pid,
        "content" => "The sandbox stopped unexpectedly.",
        "client_request_id" => "sandbox-notice:lost",
        "metadata" => %{"kind" => "sandbox_notice"}
      }
    )
  end

  defp station_post(ctx, conversation_id, worker_pid, text, declared) do
    metadata =
      %{"kind" => "station_task", "device_id" => ctx.device_id, "session" => "ember:c-1"}
      |> then(&if(declared, do: Map.put(&1, "declared", declared), else: &1))

    ConversationServer.append_group_conversation_agent_message(
      ctx.group_id,
      conversation_id,
      ctx.worker_id,
      %{
        "kind" => "message",
        "actor_type" => "agent",
        "agent_id" => ctx.worker_id,
        "participant_id" => worker_pid,
        "content" => text,
        "client_request_id" => "station-task:#{conversation_id}:#{inspect(text)}",
        "metadata" => metadata
      }
    )
  end

  test "active Loop Task ignores Router receipt notes in StationTaskWatch, while real task_loop_wake is tracked and notifies with loop_state",
       ctx do
    Stations.answer({:ok, %{place: :sandbox, connected?: true, sent: 1}})
    Stations.session({:ok, %{state: :idle, pending: 0, for_ms: 0}})

    {task, _pid, worker_pid} = start_task(ctx, "watch-loop-active")

    SalixIM.TestSupport.TaskLoops.install(%{
      task => %{
        "loop_id" => "lop_watch_1",
        "status" => "active",
        "trigger" => %{"events" => "PR review"},
        "run_count" => 0
      }
    })

    # Worker replies after setting up the Loop.
    assert {:ok, _} = station_post(ctx, task, worker_pid, "Loop registered.", "all_done")
    settle()

    # Router posts an ordinary acknowledgement note (not a task_command):
    # while the Loop is active, this must NOT count as a new unanswered delegation.
    assert {:ok, _} =
             ConversationServer.append_group_conversation_agent_message(
               ctx.group_id,
               task,
               ctx.router_id,
               %{
                 "content" => "Noted, relayed to user.",
                 "client_request_id" => "router-ack-1"
               }
             )

    SystemsClock.advance(20_000)
    settle()
    assert watch_messages(ctx, task) == []

    # A real task_loop_wake IS a delegation the Worker owes a reply for.
    assert {:ok, %{"participants" => participants}} =
             Conversations.list_group_conversation_participants(ctx.group_id, task)

    worker = Enum.find(participants, &(&1["participant_id"] == worker_pid))
    session_id = get_in(worker, ["payload", "session_id"])

    assert {:ok, :created} =
             ConversationServer.task_loop_wake(
               ctx.group_id,
               task,
               %{
                 "id" => "lop_watch_1",
                 "agent_id" => ctx.worker_id,
                 "session_id" => session_id,
                 "name" => "pr-watcher"
               },
               %{content: "New PR #7 comment", dedup_key: "pr-7-1"},
               "loop:lop_watch_1:pr-7-1"
             )

    Stations.answer({:ok, %{place: :sandbox, connected?: true, sent: 10}})
    Stations.session({:ok, %{state: :idle, pending: 0, for_ms: 5_000, last_failure: nil}})
    SystemsClock.advance(5_000)
    settle()
    SystemsClock.advance(15_000)
    settle()

    assert {:ok, [notify_msg]} = messages_of_type(ctx, task, @notify)
    body = text(notify_msg["content"])
    assert body =~ "keep the Task active so its Background Loop stays scheduled"
  end

  test "completed Task Router report without filter does not stall on reopen while real new delegations still alert and recover",
       ctx do
    sandbox_device = SalixStore.CodingSandboxes.device_id("reopen-sbx")

    {conversation_id, watch, worker_pid} =
      start_task(%{ctx | device_id: sandbox_device}, "reopen-stall")

    Stations.answer({:ok, %{place: :sandbox, connected?: true, sent: 1, vm_status: "ready"}})

    assert {:ok, _reply} =
             station_post(ctx, conversation_id, worker_pid, "first run done", "all_done")

    settle_until(fn -> :sys.get_state(watch, :infinity).pending == nil end)
    assert_received {:telemetry, @answered, _, _}

    # Router posts an unfiltered report (`task_command=true`, `delivery_filter=nil`)
    # right before closing the Task.
    assert {:ok, %{"seq" => report_seq, "message_id" => report_id}} =
             ConversationServer.append_group_conversation_agent_message(
               ctx.group_id,
               conversation_id,
               ctx.router_id,
               %{
                 "content" => "Summary for user",
                 "client_request_id" => "router-report-1",
                 "metadata" => %{"message_type" => "task_command"}
               }
             )

    assert {:ok, persisted_report} =
             Conversations.get_group_conversation_message(
               ctx.group_id,
               conversation_id,
               report_id
             )

    assert get_in(persisted_report, ["metadata", "task_command"]) == true
    assert is_nil(persisted_report["delivery_filter"])

    assert {:ok, _} =
             ConversationServer.update_group_conversation(ctx.group_id, conversation_id, %{
               "status" => "completed"
             })

    settle_until(fn -> :sys.get_state(watch, :infinity).pending == nil end)

    # Hours pass; user sends a follow-up on the ended Task (default-filtered
    # away from Worker), then Router reopens the Task while the sandbox is `ended`.
    SystemsClock.advance(20_000)

    {:ok, _} =
      ConversationServer.ensure_group_conversation_user_participant(
        ctx.group_id,
        conversation_id,
        %{
          "user_id" => "user-1",
          "role_label" => "requester"
        }
      )

    assert {:ok, %{"seq" => user_seq, "message_id" => followup_id}} =
             ConversationServer.append_group_conversation_message(
               ctx.group_id,
               conversation_id,
               %{
                 "kind" => "message",
                 "actor_type" => "user",
                 "user_id" => "user-1",
                 "content" => "follow up",
                 "client_request_id" => "ended-user-followup"
               }
             )

    assert {:ok, persisted_followup} =
             Conversations.get_group_conversation_message(
               ctx.group_id,
               conversation_id,
               followup_id
             )

    filter_pids = get_in(persisted_followup, ["delivery_filter", "participant_ids"])
    assert is_list(filter_pids)
    refute worker_pid in filter_pids

    Stations.answer(
      {:ok, %{place: :sandbox, connected?: true, sent: user_seq, vm_status: "ended"}}
    )

    log =
      capture_log(fn ->
        assert {:ok, _} =
                 ConversationServer.update_group_conversation(ctx.group_id, conversation_id, %{
                   "status" => "active"
                 })

        settle_after(2_000)
      end)

    refute log =~ "epoch=#{report_seq}"
    refute_received {:telemetry, @stalled, _, _}
    assert :sys.get_state(watch, :infinity).pending == nil
    assert watch_messages(ctx, conversation_id) == []

    # A real new delegation in the reopened round still alerts when sandbox stays `starting`,
    # and recovers when Worker replies with `answered_through_seq`.
    Stations.answer(
      {:ok, %{place: :sandbox, connected?: true, sent: user_seq, vm_status: "starting"}}
    )

    assert {:ok, %{"seq" => new_seq}} =
             ConversationServer.append_group_conversation_agent_message(
               ctx.group_id,
               conversation_id,
               ctx.router_id,
               %{
                 "content" => "please do round 2",
                 "client_request_id" => "round-2-delegation",
                 "delivery_filter" => %{"participant_ids" => [worker_pid]},
                 "metadata" => %{"message_type" => "task_command"}
               }
             )

    settle_until(fn ->
      match?(%{pending: %{epoch: ^new_seq}}, :sys.get_state(watch, :infinity))
    end)

    stall_log = capture_log(fn -> settle_after(1_000) end)
    assert stall_log =~ "stage=vm_not_ready place=sandbox vm_status=starting epoch=#{new_seq}"
    assert_received {:telemetry, @stalled, _, %{phase: :vm_not_ready, kind: :sandbox}}

    recover_log =
      capture_log(fn ->
        assert {:ok, _} =
                 ConversationServer.append_group_conversation_agent_message(
                   ctx.group_id,
                   conversation_id,
                   ctx.worker_id,
                   %{
                     "content" => "round 2 done",
                     "participant_id" => worker_pid,
                     "client_request_id" => "round-2-reply",
                     "metadata" => %{"answered_through_seq" => new_seq}
                   }
                 )

        settle_until(fn -> :sys.get_state(watch, :infinity).pending == nil end)
      end)

    assert recover_log =~ "station Task delegation answered after a stall"
    assert recover_log =~ "epoch=#{new_seq}"
    assert_received {:telemetry, @answered, _, %{kind: :sandbox}}
  end

  test "decide/2 ignores pre-close obligations (map and legacy integer), clamps pre-reopen wait start, and ignores empty wake_targets",
       _ctx do
    state = %SalixIM.StationTaskWatch{
      worker_agent_id: "agt_w",
      worker_participant_id: "ptp_w1",
      worker_participant_ids: ["ptp_w1", "ptp_w2"],
      run_ended_seq: 5,
      run_started_at: 1_700_000_100_000,
      worker_obligations: %{
        "ptp_w1" => %{"seq" => 4, "at" => 1_700_000_050_000, "message_id" => "msg_4"},
        "ptp_w2" => 3
      }
    }

    old_report = %{
      "seq" => 5,
      "agent_id" => "agt_r",
      "created_at" => 1_700_000_060_000,
      "message_id" => "msg_5",
      "metadata" => %{"task_command" => true}
    }

    empty_wake = %{
      "seq" => 6,
      "agent_id" => "agt_r",
      "created_at" => 1_700_000_070_000,
      "message_id" => "msg_6",
      "metadata" => %{"wake_targets" => []}
    }

    assert SalixIM.StationTaskWatch.decide([old_report, empty_wake], state) == :none

    pre_reopen_delegation = %{
      "seq" => 7,
      "agent_id" => "agt_r",
      "created_at" => 1_700_000_080_000,
      "message_id" => "msg_7",
      "metadata" => %{"wake_targets" => ["ptp_w1"]}
    }

    assert {:unanswered, 7, 1_700_000_100_000, "msg_7"} =
             SalixIM.StationTaskWatch.decide(
               [old_report, empty_wake, pre_reopen_delegation],
               state
             )
  end

  test "legacy completed Task without run_ended_seq does not stall on old Router report when reopened",
       ctx do
    sandbox_device = SalixStore.CodingSandboxes.device_id("legacy-reopen-sbx")

    {conversation_id, watch, worker_pid} =
      start_task(%{ctx | device_id: sandbox_device}, "legacy-reopen")

    Stations.answer({:ok, %{place: :sandbox, connected?: true, sent: 1, vm_status: "ready"}})

    assert {:ok, _reply} =
             station_post(ctx, conversation_id, worker_pid, "first run done", "all_done")

    settle_until(fn -> :sys.get_state(watch, :infinity).pending == nil end)

    assert {:ok, %{"seq" => report_seq}} =
             ConversationServer.append_group_conversation_agent_message(
               ctx.group_id,
               conversation_id,
               ctx.router_id,
               %{
                 "content" => "Summary for user",
                 "client_request_id" => "legacy-router-report",
                 "metadata" => %{"message_type" => "task_command"}
               }
             )

    assert {:ok, _} =
             ConversationServer.update_group_conversation(ctx.group_id, conversation_id, %{
               "status" => "completed"
             })

    settle_until(fn -> :sys.get_state(watch, :infinity).pending == nil end)

    # Simulate a pre-upgrade completed Task record without `run_ended_seq`.
    SalixIM.TestSupport.Fleet.stop_all!()

    %{rows: [[raw_meta]]} =
      Repo.query!(
        "SELECT metadata FROM salix_conversations WHERE group_id = $1 AND conversation_id = $2",
        [ctx.group_id, conversation_id]
      )

    legacy_meta =
      raw_meta
      |> :erlang.binary_to_term([:safe])
      |> Map.delete("run_ended_seq")
      |> :erlang.term_to_binary()

    Repo.query!(
      "UPDATE salix_conversations SET metadata = $3 WHERE group_id = $1 AND conversation_id = $2",
      [ctx.group_id, conversation_id, legacy_meta]
    )

    assert {:ok, legacy_conv} =
             Conversations.get_group_conversation(ctx.group_id, conversation_id)

    assert is_nil(legacy_conv["run_ended_seq"])

    {:ok, _} =
      ConversationServer.ensure_group_conversation_user_participant(
        ctx.group_id,
        conversation_id,
        %{
          "user_id" => "user-1",
          "role_label" => "requester"
        }
      )

    SystemsClock.advance(20_000)

    assert {:ok, %{"seq" => user_seq}} =
             ConversationServer.append_group_conversation_message(
               ctx.group_id,
               conversation_id,
               %{
                 "kind" => "message",
                 "actor_type" => "user",
                 "user_id" => "user-1",
                 "content" => "follow up",
                 "client_request_id" => "legacy-ended-followup"
               }
             )

    Stations.answer(
      {:ok, %{place: :sandbox, connected?: true, sent: user_seq, vm_status: "ended"}}
    )

    log =
      capture_log(fn ->
        assert {:ok, _} =
                 ConversationServer.update_group_conversation(ctx.group_id, conversation_id, %{
                   "status" => "active"
                 })

        settle_after(2_000)
      end)

    refute log =~ "epoch=#{report_seq}"
    refute_received {:telemetry, @stalled, _, _}

    assert {:ok, owner} = ConversationPlacement.ensure_started(ctx.group_id, conversation_id)
    assert {:ok, reopened_watch} = ConversationActor.station_task_watch(owner)
    assert :sys.get_state(reopened_watch, :infinity).pending == nil

    # An explicit pre-reopen delegation on a legacy completed Task is preserved
    # when reopened, and alerts for its own new seq (not the old Router report).
    Stations.answer(
      {:ok, %{place: :sandbox, connected?: true, sent: user_seq, vm_status: "starting"}}
    )

    assert {:ok, _} =
             ConversationServer.update_group_conversation(ctx.group_id, conversation_id, %{
               "status" => "completed"
             })

    SalixIM.TestSupport.Fleet.stop_all!()

    %{rows: [[raw_meta_2]]} =
      Repo.query!(
        "SELECT metadata FROM salix_conversations WHERE group_id = $1 AND conversation_id = $2",
        [ctx.group_id, conversation_id]
      )

    legacy_meta_2 =
      raw_meta_2
      |> :erlang.binary_to_term([:safe])
      |> Map.delete("run_ended_seq")
      |> :erlang.term_to_binary()

    Repo.query!(
      "UPDATE salix_conversations SET metadata = $3 WHERE group_id = $1 AND conversation_id = $2",
      [ctx.group_id, conversation_id, legacy_meta_2]
    )

    assert {:ok, %{"seq" => new_seq}} =
             ConversationServer.append_group_conversation_agent_message(
               ctx.group_id,
               conversation_id,
               ctx.router_id,
               %{
                 "content" => "please do round 2",
                 "client_request_id" => "legacy-round-2-delegation",
                 "delivery_filter" => %{"participant_ids" => [worker_pid]},
                 "metadata" => %{"message_type" => "task_command"}
               }
             )

    assert {:ok, _} =
             ConversationServer.update_group_conversation(ctx.group_id, conversation_id, %{
               "status" => "active"
             })

    assert {:ok, owner2} = ConversationPlacement.ensure_started(ctx.group_id, conversation_id)
    assert {:ok, reopened_watch_2} = ConversationActor.station_task_watch(owner2)

    settle_until(fn ->
      match?(%{pending: %{epoch: ^new_seq}}, :sys.get_state(reopened_watch_2, :infinity))
    end)

    stall_log = capture_log(fn -> settle_after(1_000) end)
    assert stall_log =~ "stage=vm_not_ready place=sandbox vm_status=starting epoch=#{new_seq}"
    assert_received {:telemetry, @stalled, _, %{phase: :vm_not_ready, kind: :sandbox}}
  end

  test "a requested station Task fails on task_turn_failed even after watch restart, keeps pending on task_run_blocked, and never freezes first_result_seq on manual completion",
       ctx do
    # 1. Watch restart recovery after task_turn_failed still fails the Task.
    {conv_fail, _watch_fail, worker_fail} = requested_task(ctx, "requested-turn-fail-restart")
    Stations.answer(@given)
    Stations.session({:ok, %{state: :idle, pending: 0, for_ms: 0, last_failure: nil}})

    assert {:ok, %{"seq" => fail_seq}} =
             ConversationServer.append_group_conversation_agent_message(
               ctx.group_id,
               conv_fail,
               ctx.worker_id,
               %{
                 "participant_id" => worker_fail,
                 "content" => "⚠️ Turn failed",
                 "client_request_id" => "watch-restart-turn-fail",
                 "metadata" => %{
                   "message_type" => "task_turn_failed",
                   "task_turn_failed" => %{"reason" => "exited"},
                   "answered_through_seq" => 1
                 }
               }
             )

    assert fail_seq == 2

    # Stop fleet immediately and restart owner to verify observe_tracked fails on active_interruption.
    SalixIM.TestSupport.Fleet.stop_all!()
    {:ok, _owner} = ConversationPlacement.ensure_started(ctx.group_id, conv_fail)
    settle_until(fn -> task_status(ctx, conv_fail) == "failed" end)
    assert task_status(ctx, conv_fail) == "failed"

    # 2. task_run_blocked keeps pending, does not enter review, and manual completion does not freeze first_result_seq.
    {conv_blocked, watch_blocked, worker_blocked} = requested_task(ctx, "requested-run-blocked")
    Stations.answer(@given)

    Stations.session(
      {:ok, %{state: :cannot_start, pending: 1, for_ms: 0, last_failure: "no account"}}
    )

    assert {:ok, %{"seq" => 2}} =
             ConversationServer.append_group_conversation_agent_message(
               ctx.group_id,
               conv_blocked,
               ctx.worker_id,
               %{
                 "participant_id" => worker_blocked,
                 "content" => "⚠️ cannot start",
                 "client_request_id" => "watch-run-blocked",
                 "metadata" => %{
                   "message_type" => "task_run_blocked",
                   "task_run_blocked" => %{"error" => "no account"},
                   "answered_through_seq" => 0
                 }
               }
             )

    settle_after(2_000)
    assert task_status(ctx, conv_blocked) == "active"
    assert %{pending: %{epoch: 1}, review: nil} = :sys.get_state(watch_blocked, :infinity)

    {:ok, blocked_conv} = Conversations.get_group_conversation(ctx.group_id, conv_blocked)

    assert {:ok, %{"status" => "completed"}} =
             ConversationServer.set_task_status(
               ctx.group_id,
               conv_blocked,
               "completed",
               blocked_conv["updated_at"],
               "user-1"
             )

    {:ok, completed_blocked} = Conversations.get_group_conversation(ctx.group_id, conv_blocked)
    assert get_in(completed_blocked, ["metadata", "task_request", "first_result_seq"]) == nil

    # 3. Stale answered_through_seq reply after epoch 2 never freezes first_result_seq on manual completion.
    {conv_stale, _watch_stale, worker_stale} = requested_task(ctx, "requested-stale-manual")
    Stations.answer({:ok, %{place: :cloud_vm, connected?: true, sent: 2, vm_status: "ready"}})
    Stations.session({:ok, %{state: :idle, pending: 0, for_ms: 0, last_failure: nil}})

    assert {:ok, %{"seq" => 2}} =
             ConversationServer.append_group_conversation_agent_message(
               ctx.group_id,
               conv_stale,
               ctx.router_id,
               %{
                 "content" => "Updated delegation",
                 "client_request_id" => "stale-manual-delegation",
                 "delivery_filter" => %{"participant_ids" => [worker_stale]},
                 "metadata" => %{"message_type" => "task_command"}
               }
             )

    assert {:ok, %{"seq" => 3}} =
             ConversationServer.append_group_conversation_agent_message(
               ctx.group_id,
               conv_stale,
               ctx.worker_id,
               %{
                 "participant_id" => worker_stale,
                 "content" => "Old answer",
                 "client_request_id" => "stale-manual-old-answer",
                 "metadata" => %{"answered_through_seq" => 1}
               }
             )

    settle_after(2_000)
    assert task_status(ctx, conv_stale) == "active"

    {:ok, stale_conv} = Conversations.get_group_conversation(ctx.group_id, conv_stale)

    assert {:ok, %{"status" => "completed"}} =
             ConversationServer.set_task_status(
               ctx.group_id,
               conv_stale,
               "completed",
               stale_conv["updated_at"],
               "user-1"
             )

    {:ok, completed_stale} = Conversations.get_group_conversation(ctx.group_id, conv_stale)
    assert get_in(completed_stale, ["metadata", "task_request", "first_result_seq"]) == nil
  end

  test "a requested station Task fences task_request_station_interrupted by tail_seq, keeps active on :none, and stays compatible with legacy stations without last_turn_outcome",
       ctx do
    # 1. Stale tail_seq fencing: a new message arriving concurrently while task.status returns :aborted
    # must NOT fail the new round.
    {conv_fence, _watch_fence, worker_fence} = requested_task(ctx, "requested-interrupted-fence")
    Stations.answer(@given)

    Stations.session(fn ->
      # Switch subsequent status reads to :running once the concurrent message lands.
      Stations.session({:ok, %{state: :running, pending: 0, for_ms: 0, last_failure: nil}})

      assert {:ok, %{"seq" => 3}} =
               ConversationServer.append_group_conversation_agent_message(
                 ctx.group_id,
                 conv_fence,
                 ctx.router_id,
                 %{
                   "content" => "New follow-up instruction",
                   "client_request_id" => "fence-followup-1",
                   "delivery_filter" => %{"participant_ids" => [worker_fence]},
                   "metadata" => %{"message_type" => "task_command"}
                 }
               )

      {:ok,
       %{state: :idle, pending: 0, for_ms: 0, last_failure: nil, last_turn_outcome: :aborted}}
    end)

    assert {:ok, %{"seq" => 2}} =
             ConversationServer.append_group_conversation_agent_message(
               ctx.group_id,
               conv_fence,
               ctx.worker_id,
               %{
                 "participant_id" => worker_fence,
                 "content" => "Preliminary estimate 10.",
                 "client_request_id" => "fence-progress-1",
                 "metadata" => %{"answered_through_seq" => 1}
               }
             )

    settle_after(2_000)
    assert task_status(ctx, conv_fence) == "active"

    # 2. New station reporting idle + last_turn_outcome: :none never freezes progress.
    {conv_none, _watch_none, worker_none} = requested_task(ctx, "requested-outcome-none")
    Stations.answer(@given)

    Stations.session(
      {:ok, %{state: :idle, pending: 0, for_ms: 0, last_failure: nil, last_turn_outcome: :none}}
    )

    assert {:ok, %{"seq" => 2}} =
             ConversationServer.append_group_conversation_agent_message(
               ctx.group_id,
               conv_none,
               ctx.worker_id,
               %{
                 "participant_id" => worker_none,
                 "content" => "Preliminary estimate 10.",
                 "client_request_id" => "none-progress-1",
                 "metadata" => %{"answered_through_seq" => 1}
               }
             )

    settle_after(2_000)
    assert task_status(ctx, conv_none) == "active"
    {:ok, none_conv} = Conversations.get_group_conversation(ctx.group_id, conv_none)
    assert get_in(none_conv, ["metadata", "task_request", "first_result_seq"]) == nil

    # 3. Legacy station without last_turn_outcome still enters ready_for_review on idle.
    {conv_legacy, _watch_legacy, worker_legacy} = requested_task(ctx, "requested-outcome-legacy")
    Stations.answer(@given)
    Stations.session({:ok, %{state: :idle, pending: 0, for_ms: 0, last_failure: nil}})

    assert {:ok, %{"seq" => 2}} =
             ConversationServer.append_group_conversation_agent_message(
               ctx.group_id,
               conv_legacy,
               ctx.worker_id,
               %{
                 "participant_id" => worker_legacy,
                 "content" => "Legacy final answer",
                 "client_request_id" => "legacy-final-1",
                 "metadata" => %{"answered_through_seq" => 1}
               }
             )

    settle_after(2_000)
    settle_until(fn -> task_status(ctx, conv_legacy) == "ready_for_review" end)
    assert task_status(ctx, conv_legacy) == "ready_for_review"
  end
end

# Placement that puts every conversation's owner on another node; starts go
# to the local fleet as in a single node, which the sweep must not reach.
defmodule SalixIM.StationTaskWatchTest.PlacedElsewhere do
  @moduledoc false
  @behaviour SalixIM.ConversationPlacement

  alias SalixIM.ConversationPlacement.LocalFleet

  @impl true
  defdelegate ensure_started(group_id, conversation_id, opts), to: LocalFleet

  @impl true
  defdelegate ensure_group_started(group_id, opts), to: LocalFleet

  @impl true
  defdelegate notify_group_conversation_mutation_if_running(group_id, mutation), to: LocalFleet

  @impl true
  def owner?(_group_id, _conversation_id), do: false
end
