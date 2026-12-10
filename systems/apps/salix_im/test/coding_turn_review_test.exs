defmodule SalixIM.CodingTurnReviewTest do
  @moduledoc """
  A coding Task goes into review once its sandbox Session ends a turn
  (`SalixIM.ConversationServer.coding_turn_ended/3`), with no Router turn: the
  Task is real; the stations answer as the test says.
  """
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle

  alias SalixIM.{ConversationServer, Conversations, TaskConversationInput}
  alias SalixStore.{Ids, Keys}

  defmodule Stations do
    @moduledoc "The stations (`SalixIM.Ports.TaskStations`): the statuses they were told."
    @behaviour SalixIM.Ports.TaskStations
    use Agent

    def start_link(_), do: SystemsRuntime.Agent.start_link(fn -> [] end, name: __MODULE__)
    def told, do: SystemsRuntime.Agent.get(__MODULE__, &Enum.reverse/1)

    @impl true
    def invite(_invitation), do: {:ok, "ember:c-1"}

    @impl true
    def joined(_row), do: :ok

    @impl true
    def moved(_move), do: :ok

    @impl true
    def sessions(_group_id, _conversation_id), do: {:ok, %{}}

    @impl true
    def sandbox(_reservation), do: :ok

    @impl true
    def task_status(_group_id, conversation_id, status),
      do: SystemsRuntime.Agent.update(__MODULE__, &[{conversation_id, status} | &1])

    @impl true
    def appended(_group_id, _conversation_id), do: :ok

    @impl true
    def standing(_group_id, _conversation_id), do: :not_station

    @impl true
    def session_status(_group_id, _conversation_id), do: :unknown
  end

  defmodule Product do
    @moduledoc "The product's checks of a place and a model (`SalixIM.Ports.TaskCreate`): each taken as asked."
    @behaviour SalixIM.Ports.TaskCreate

    @impl true
    def create_task_conversation(_group_id, _delegator, _target, _attrs), do: {:error, :unused}

    @impl true
    def runs_on(_scope, request), do: {:ok, request}

    @impl true
    def session_model(_scope, choice), do: {:ok, choice}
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
      {:salix_im, :task_create_mod, Product}
    ]

    previous =
      Enum.map(keys, fn {app, key, _value} -> {app, key, SystemsRuntime.get_env(app, key)} end)

    Enum.each(keys, fn {app, key, value} -> SystemsRuntime.put_env(app, key, value) end)

    start_supervised!(SalixStore.S3.Fake)
    start_supervised!(SalixAgent.LLM.Mock)
    start_supervised!(Stations)

    on_exit(fn ->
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
    SalixAgent.TestSupport.create_control_group!(group_id, %{"name" => "Coding"})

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

    {:ok, group_id: group_id, router_id: router["agent_id"], worker_id: worker["agent_id"]}
  end

  test "a coding Task is in review once its sandbox Session's turn ends, and its sandbox is told",
       ctx do
    task = start_task(ctx, "coding", %{"kind" => "sandbox"})
    seq = reply(ctx, task, "r1")

    assert {:ok, "ready_for_review"} =
             ConversationServer.coding_turn_ended(ctx.group_id, task, seq)

    assert status(ctx, task) == "ready_for_review"
    assert {task, "ready_for_review"} in Stations.told()

    # Told again (the station posts again), nothing changes.
    assert {:ok, "ready_for_review"} =
             ConversationServer.coding_turn_ended(ctx.group_id, task, seq)
  end

  test "a Message for the Worker of a coding Task in review makes it active again; its own does not",
       ctx do
    task = start_task(ctx, "reopen", %{"kind" => "sandbox"})
    seq = reply(ctx, task, "r1")

    assert {:ok, "ready_for_review"} =
             ConversationServer.coding_turn_ended(ctx.group_id, task, seq)

    reply(ctx, task, "r2")
    assert status(ctx, task) == "ready_for_review"

    follow_up(ctx, task)
    assert status(ctx, task) == "active"
    assert {task, "active"} in Stations.told()
  end

  test "a Message for the Worker of an escalated coding Task makes it active again; its own does not",
       ctx do
    task = start_task(ctx, "reopen-escalated", %{"kind" => "sandbox"})

    assert {:ok, %{"status" => "escalated"}} =
             ConversationServer.update_group_conversation(ctx.group_id, task, %{
               "status" => "escalated"
             })

    reply(ctx, task, "r-escalated")
    assert status(ctx, task) == "escalated"

    follow_up(ctx, task)
    assert status(ctx, task) == "active"
    assert {task, "active"} in Stations.told()
  end

  test "an escalated coding sandbox Task stays escalated on task_loop_wake", ctx do
    task = start_task(ctx, "escalated-loop-wake", %{"kind" => "sandbox"})

    assert {:ok, %{"status" => "escalated"}} =
             ConversationServer.update_group_conversation(ctx.group_id, task, %{
               "status" => "escalated"
             })

    assert {:ok, %{"participants" => participants}} =
             Conversations.list_group_conversation_participants(ctx.group_id, task)

    worker = Enum.find(participants, &(&1["agent_id"] == ctx.worker_id))
    session_id = get_in(worker, ["payload", "session_id"])

    loop = %{
      "id" => "lop_escalated_1",
      "agent_id" => ctx.worker_id,
      "session_id" => session_id,
      "name" => "pr-watcher"
    }

    assert {:ok, :created} =
             ConversationServer.task_loop_wake(
               ctx.group_id,
               task,
               loop,
               %{content: "New PR #42 review comment", dedup_key: "pr-42-escalated"},
               "loop:lop_escalated_1:pr-42-escalated"
             )

    assert status(ctx, task) == "escalated"
  end

  test "a follow-up after the Message that ended the turn keeps the coding Task active", ctx do
    task = start_task(ctx, "follow-up", %{"kind" => "sandbox"})
    seq = reply(ctx, task, "r1")

    follow_up(ctx, task)

    assert {:ok, "active"} = ConversationServer.coding_turn_ended(ctx.group_id, task, seq)
    assert status(ctx, task) == "active"
  end

  test "a Task that runs on a person's station stays active when a turn ends", ctx do
    task = start_task(ctx, "station", %{"kind" => "station", "device_id" => "dev-a"})
    seq = reply(ctx, task, "r1")

    assert {:ok, "active"} = ConversationServer.coding_turn_ended(ctx.group_id, task, seq)
    assert status(ctx, task) == "active"
  end

  test "a coding sandbox Task with an active requested Loop stays active on coding_turn_ended until the Loop ends",
       ctx do
    task = start_task(ctx, "coding-loop", %{"kind" => "sandbox"})

    SalixIM.TestSupport.TaskLoops.install(%{
      task => %{
        "loop_id" => "lop_active",
        "status" => "active",
        "trigger" => %{"events" => "PR review comments"},
        "run_count" => 1
      }
    })

    seq = reply(ctx, task, "r-loop-1")

    assert {:ok, "active"} = ConversationServer.coding_turn_ended(ctx.group_id, task, seq)
    assert status(ctx, task) == "active"

    # Once the requested Loop ends, a turn ending may move the Task to ready_for_review.
    SalixIM.TestSupport.TaskLoops.put_views(%{
      task => %{
        "loop_id" => "lop_active",
        "status" => "ended",
        "trigger" => %{"events" => "PR review comments"},
        "run_count" => 1
      }
    })

    assert {:ok, "ready_for_review"} =
             ConversationServer.coding_turn_ended(ctx.group_id, task, seq)

    assert status(ctx, task) == "ready_for_review"
  end

  test "a coding sandbox Task in ready_for_review reopens to active on task_loop_wake with clear metadata",
       ctx do
    task = start_task(ctx, "coding-wake-reopen", %{"kind" => "sandbox"})
    seq = reply(ctx, task, "r-before-wake")

    assert {:ok, "ready_for_review"} =
             ConversationServer.coding_turn_ended(ctx.group_id, task, seq)

    assert status(ctx, task) == "ready_for_review"

    assert {:ok, %{"participants" => participants}} =
             Conversations.list_group_conversation_participants(ctx.group_id, task)

    worker = Enum.find(participants, &(&1["agent_id"] == ctx.worker_id))
    session_id = get_in(worker, ["payload", "session_id"])

    loop = %{
      "id" => "lop_wake_1",
      "agent_id" => ctx.worker_id,
      "session_id" => session_id,
      "name" => "pr-watcher"
    }

    assert {:ok, :created} =
             ConversationServer.task_loop_wake(
               ctx.group_id,
               task,
               loop,
               %{content: "New PR #42 review comment", dedup_key: "pr-42-c1"},
               "loop:lop_wake_1:pr-42-c1"
             )

    assert status(ctx, task) == "active"
    assert {task, "active"} in Stations.told()

    {:ok, messages} = Conversations.list_group_conversation_messages(ctx.group_id, task)
    wake_msg = List.last(messages)
    assert wake_msg["actor_type"] == "system"
    assert wake_msg["content"] == [%{"text" => "New PR #42 review comment", "type" => "text"}]
    assert wake_msg["metadata"]["message_type"] == "task_loop_wake"
    assert wake_msg["metadata"]["loop_id"] == "lop_wake_1"
  end

  test "coding_turn_ended propagates TaskLoops query errors instead of silently keeping active",
       ctx do
    task = start_task(ctx, "coding-loop-err", %{"kind" => "sandbox"})
    seq = reply(ctx, task, "r-err")

    defmodule FailingTaskLoops do
      @behaviour SalixIM.Ports.TaskLoops
      @impl true
      def request_task_loop(_), do: {:error, :db_unavailable}
      @impl true
      def task_loops(_group_id, _ids), do: {:error, :db_unavailable}
      @impl true
      def end_task_loops(_group_id, _id, _reason), do: {:error, :db_unavailable}
      @impl true
      def delete_task_loops(_group_id, _id), do: {:error, :db_unavailable}
    end

    previous = SystemsRuntime.get_env(:salix_im, :task_loops_mod)
    SystemsRuntime.put_env(:salix_im, :task_loops_mod, FailingTaskLoops)

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:salix_im, :task_loops_mod, previous),
        else: SystemsRuntime.delete_env(:salix_im, :task_loops_mod)
    end)

    assert {:error, {:task_loops, :db_unavailable}} =
             ConversationServer.coding_turn_ended(ctx.group_id, task, seq)

    assert status(ctx, task) == "active"
  end

  # A child Task a Worker made in `parent` that reports back to it
  # (`SalixIM.Provider.Internal`).
  defp reporting_child(ctx, request_id, parent) do
    start_task(
      ctx,
      request_id,
      %{"kind" => "sandbox"},
      %{
        "report_to" => "parent_task",
        "origin_task_conversation_id" => parent,
        "origin_agent_id" => ctx.worker_id
      },
      %{
        "worker_child_task" => %{
          "origin_task_conversation_id" => parent,
          "report_to" => "parent_task"
        }
      }
    )
  end

  defp child_reports(ctx, parent) do
    assert {:ok, messages} =
             Conversations.list_group_conversation_messages(ctx.group_id, parent, limit: 50)

    Enum.filter(messages, &(get_in(&1, ["metadata", "message_type"]) == "child_task_report"))
  end

  defp primary_worker(ctx, task) do
    assert {:ok, %{"participants" => participants}} =
             Conversations.list_group_conversation_participants(ctx.group_id, task)

    Enum.find(participants, &SalixIM.TaskSessionSlots.primary_worker?/1)
  end

  test "a sandbox child Task reports its review and its end into its sandbox parent Task, reopening it, and never to its Router",
       ctx do
    parent = start_task(ctx, "sandbox-parent", %{"kind" => "sandbox"})
    parent_seq = reply(ctx, parent, "parent-r1")

    assert {:ok, "ready_for_review"} =
             ConversationServer.coding_turn_ended(ctx.group_id, parent, parent_seq)

    child = reporting_child(ctx, "sandbox-child", parent)

    assert {:ok, %{"participants" => child_participants}} =
             Conversations.list_group_conversation_participants(ctx.group_id, child)

    assert %{"notification_filter" => %{"messages" => "none", "statuses" => "none"}} =
             Enum.find(child_participants, &(&1["agent_id"] == ctx.router_id))

    # A long result: the report carries its head, as valid UTF-8.
    result = "Fixed: " <> String.duplicate("é", 2_000)
    child_seq = reply(ctx, child, "child-r1", result)

    assert {:ok, "ready_for_review"} =
             ConversationServer.coding_turn_ended(ctx.group_id, child, child_seq)

    assert [report] = child_reports(ctx, parent)

    assert %{"child_task_conversation_id" => ^child, "child_task_status" => "ready_for_review"} =
             report["metadata"]

    assert report["actor_type"] == "system"

    assert report["delivery_filter"]["participant_ids"] == [
             primary_worker(ctx, parent)["participant_id"]
           ]

    content = SalixIM.ConversationMessage.text_content(report["content"])
    assert String.valid?(content)
    assert content =~ child
    assert content =~ "Fixed: éé"
    assert byte_size(content) < byte_size(result)

    # The report is work for the parent's Worker: the parent in review is active again.
    assert status(ctx, parent) == "active"
    assert {parent, "active"} in Stations.told()

    # Told again, nothing more.
    assert {:ok, "ready_for_review"} =
             ConversationServer.coding_turn_ended(ctx.group_id, child, child_seq)

    assert [_one] = child_reports(ctx, parent)

    # The child Task's end is reported too.
    assert {:ok, _} =
             ConversationServer.update_group_conversation(ctx.group_id, child, %{
               "status" => "completed"
             })

    assert ["ready_for_review", "completed"] =
             Enum.map(child_reports(ctx, parent), &get_in(&1, ["metadata", "child_task_status"]))

    # The Router's Session was given nothing of the child Task.
    assert {:ok, child_messages} =
             Conversations.list_group_conversation_messages(ctx.group_id, child, limit: 50)

    router = Enum.find(child_participants, &(&1["agent_id"] == ctx.router_id))

    refute Enum.any?(
             child_messages,
             &SalixIM.ConversationMessage.targets_participant?(router, &1)
           )
  end

  test "a sandbox child Task reports into a parent Task inside Salix, and an ended parent is told nothing",
       ctx do
    parent = start_task(ctx, "salix-parent", nil)
    child = reporting_child(ctx, "salix-parent-child", parent)
    child_seq = reply(ctx, child, "salix-parent-child-r1", "Converted.")

    assert {:ok, "ready_for_review"} =
             ConversationServer.coding_turn_ended(ctx.group_id, child, child_seq)

    assert [report] = child_reports(ctx, parent)
    worker = primary_worker(ctx, parent)
    assert SalixIM.ConversationMessage.targets_participant?(worker, report)
    assert status(ctx, parent) == "active"

    # Once the parent Task ended, its child Task's end is reported to nobody,
    # and the child Task's status publication goes on.
    assert {:ok, _} =
             ConversationServer.update_group_conversation(ctx.group_id, parent, %{
               "status" => "completed"
             })

    assert {:ok, %{"status" => "failed"}} =
             ConversationServer.update_group_conversation(ctx.group_id, child, %{
               "status" => "failed"
             })

    assert [_one] = child_reports(ctx, parent)
    assert {child, "failed"} in Stations.told()
  end

  test "only a Task made to report has its report sent: refs written elsewhere route nothing",
       ctx do
    unrelated = start_task(ctx, "unrelated-root", nil)

    # As an older node could write it: the refs, and no report target.
    forged =
      start_task(ctx, "forged-child", %{"kind" => "sandbox"}, %{
        "report_to" => "parent_task",
        "origin_task_conversation_id" => unrelated
      })

    seq = reply(ctx, forged, "forged-r1", "Done.")

    assert {:ok, "ready_for_review"} =
             ConversationServer.coding_turn_ended(ctx.group_id, forged, seq)

    assert {:ok, forged_task} = Conversations.get_group_conversation(ctx.group_id, forged)
    refute SalixIM.ChildTaskReport.reports_to_parent?(forged_task)

    assert :unchanged =
             SalixIM.ChildTaskReport.notify_parent_stopped(forged_task, "station_left", 1)

    assert child_reports(ctx, unrelated) == []

    # Its Router is not silenced by them either.
    assert {:ok, %{"participants" => participants}} =
             Conversations.list_group_conversation_participants(ctx.group_id, forged)

    assert %{"notification_filter" => %{"messages" => "all"}} =
             Enum.find(participants, &(&1["agent_id"] == ctx.router_id))

    # No generic update or create writes the target.
    target = %{"origin_task_conversation_id" => unrelated, "report_to" => "parent_task"}

    assert {:error, {:conflict, "worker child task record is immutable"}} =
             ConversationServer.update_group_conversation(ctx.group_id, forged, %{
               "worker_child_task" => target
             })

    assert {:ok, %{"conversation_id" => generic}} =
             ConversationServer.create_group_conversation(ctx.group_id, %{
               "kind" => "agent_task",
               "title" => "Generic",
               "worker_child_task" => target
             })

    assert {:ok, raw, _revision} =
             SalixIM.ConversationPGStore.read(
               SalixIM.ConversationPGStore.new(ctx.group_id, generic)
             )

    refute Map.has_key?(raw, "worker_child_task")

    # A Task made to report keeps its target, and reports to it.
    parent = start_task(ctx, "real-parent", nil)
    child = reporting_child(ctx, "real-child", parent)
    child_seq = reply(ctx, child, "real-child-r1", "Done.")

    assert {:ok, "ready_for_review"} =
             ConversationServer.coding_turn_ended(ctx.group_id, child, child_seq)

    assert {:ok, raw_child, _revision} =
             SalixIM.ConversationPGStore.read(
               SalixIM.ConversationPGStore.new(ctx.group_id, child)
             )

    assert raw_child["worker_child_task"] == %{
             "origin_task_conversation_id" => parent,
             "report_to" => "parent_task"
           }

    assert {:ok, %{"participants" => child_participants}} =
             Conversations.list_group_conversation_participants(ctx.group_id, child)

    assert %{"notification_filter" => %{"messages" => "none", "statuses" => "none"}} =
             Enum.find(child_participants, &(&1["agent_id"] == ctx.router_id))

    assert [_report] = child_reports(ctx, parent)
    assert child_reports(ctx, unrelated) == []
  end

  test "a Worker's child Task that reports to the Router keeps its Router told and reports nowhere else",
       ctx do
    parent = start_task(ctx, "router-mode-parent", nil)

    child =
      start_task(ctx, "router-mode-child", %{"kind" => "sandbox"}, %{}, %{
        "worker_child_task" => %{
          "origin_task_conversation_id" => parent,
          "report_to" => "router"
        }
      })

    assert {:ok, %{"participants" => participants}} =
             Conversations.list_group_conversation_participants(ctx.group_id, child)

    assert %{"notification_filter" => %{"messages" => "all"}} =
             Enum.find(participants, &(&1["agent_id"] == ctx.router_id))

    seq = reply(ctx, child, "router-mode-r1", "Done.")

    assert {:ok, "ready_for_review"} =
             ConversationServer.coding_turn_ended(ctx.group_id, child, seq)

    assert child_reports(ctx, parent) == []
  end

  test "a Task that is itself a child Task takes no report naming it as origin", ctx do
    parent = start_task(ctx, "grand-parent", nil)
    child = reporting_child(ctx, "grand-child", parent)
    grandchild = reporting_child(ctx, "grand-grandchild", child)
    seq = reply(ctx, grandchild, "grand-grandchild-r1", "Done.")

    assert {:ok, "ready_for_review"} =
             ConversationServer.coding_turn_ended(ctx.group_id, grandchild, seq)

    assert child_reports(ctx, child) == []
    assert child_reports(ctx, parent) == []
  end

  test "a child Task whose Messages cannot be read is not reported without its result", ctx do
    parent = start_task(ctx, "unreadable-parent", nil)
    child = reporting_child(ctx, "unreadable-child", parent)

    # Its status as published, in review.
    scope = SalixIM.ConversationPGStore.new(ctx.group_id, child)
    assert {:ok, raw, _revision} = SalixIM.ConversationPGStore.read(scope)
    published = %{raw | "status" => "ready_for_review"} |> Map.put("provider_status_version", 7)

    assert {:error, :unavailable} =
             SalixIM.ChildTaskReport.notify_parent(published, fn -> {:error, :unavailable} end)

    assert child_reports(ctx, parent) == []

    # Read again (the publication's retry): reported, saying how far it read.
    assert :ok = SalixIM.ChildTaskReport.notify_parent(published, fn -> {:ok, []} end)
    assert [report] = child_reports(ctx, parent)

    assert SalixIM.ConversationMessage.text_content(report["content"]) =~
             "no text result in the child Task's latest 50 Messages"
  end

  test "a stall the watch goes on checking tells the parent's Worker not to replace the child Task; a stopped one, to read it first",
       ctx do
    parent = start_task(ctx, "stalled-parent", nil)
    child = reporting_child(ctx, "stalled-child", parent)
    assert {:ok, conversation} = Conversations.get_group_conversation(ctx.group_id, child)

    assert :ok = SalixIM.ChildTaskReport.notify_parent_stopped(conversation, "cannot_start", 1)
    assert :ok = SalixIM.ChildTaskReport.notify_parent_stopped(conversation, "station_left", 2)
    # The same stall again is the same report: nothing new is appended.
    assert :unchanged =
             SalixIM.ChildTaskReport.notify_parent_stopped(conversation, "cannot_start", 1)

    assert [pending, stopped] =
             Enum.map(
               child_reports(ctx, parent),
               &SalixIM.ConversationMessage.text_content(&1["content"])
             )

    assert pending =~ "cannot start yet (cannot_start)"
    assert pending =~ "Do not create a replacement Task"
    assert stopped =~ "stopped without a result (station_left)"
    assert stopped =~ "Read the child Task"
    refute stopped =~ "Do not create a replacement Task"
  end

  defp start_task(ctx, request_id, runs_on, source_refs \\ %{}, extra \\ %{}) do
    command = "Fix the failing test."

    attrs =
      Map.merge(extra, %{
        "content" => command,
        "client_request_id" => request_id,
        "schedule" => %{"schedule_id" => nil, "command" => command},
        "runs_on" => runs_on,
        "repo" => if(runs_on, do: %{"owner" => "afk-surf", "name" => "cue"}),
        "source_refs" => source_refs,
        "initial_message_attrs" => %{
          "kind" => "message",
          "actor_type" => "agent",
          "agent_id" => ctx.router_id,
          "content" => command,
          "metadata" => %{"message_type" => "task_command"},
          "client_request_id" => "delegate-" <> request_id
        }
      })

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

    settle()
    conversation_id
  end

  # The Worker's Message, as its station posts it: its seq.
  defp reply(ctx, task, key, content \\ "done") do
    assert {:ok, %{"participants" => participants}} =
             Conversations.list_group_conversation_participants(ctx.group_id, task)

    worker = Enum.find(participants, &(&1["agent_id"] == ctx.worker_id))

    assert {:ok, %{"seq" => seq}} =
             ConversationServer.append_group_conversation_agent_message(
               ctx.group_id,
               task,
               ctx.worker_id,
               %{
                 "kind" => "message",
                 "actor_type" => "agent",
                 "agent_id" => ctx.worker_id,
                 "participant_id" => worker["participant_id"],
                 "content" => content,
                 "client_request_id" => "station-task:" <> key
               }
             )

    seq
  end

  # The Router's follow-up in the Task.
  defp follow_up(ctx, task) do
    assert {:ok, _} =
             ConversationServer.append_group_conversation_agent_message(
               ctx.group_id,
               task,
               ctx.router_id,
               %{
                 "kind" => "message",
                 "actor_type" => "agent",
                 "agent_id" => ctx.router_id,
                 "content" => "also fix the docs",
                 "client_request_id" => "follow-up"
               }
             )
  end

  defp status(ctx, task) do
    assert {:ok, %{"status" => status}} = Conversations.get_group_conversation(ctx.group_id, task)
    status
  end
end
