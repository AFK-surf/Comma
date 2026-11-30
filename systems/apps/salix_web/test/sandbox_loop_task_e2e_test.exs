defmodule SalixWeb.SandboxLoopTaskE2ETest do
  @moduledoc """
  Real-chain deterministic E2E for a Sandbox Loop Task using real
  `ConversationActor`, `TaskConversationInput`, `StationTasks`, `CodingSandboxes`,
  `SalixAgent.Loops`, and `SystemsClock` virtual time (no manual
  `CodingSandboxes.task_status("active")` shortcuts).
  """
  use SystemsClock.Case, async: false

  use SalixAgent.TestSupport.Settle,
    scope: ["Elixir.SalixWeb", "Elixir.SalixEnv", "Elixir.SalixIM"]

  alias SalixEnv.Registry
  alias SalixIM.{ConversationServer, TaskConversationInput}
  alias SalixStore.CodingSandboxes, as: Store
  alias SalixStore.Keys
  alias SalixWeb.{CodingSandboxes, StationTasks}

  defmodule GitHub do
    @moduledoc false
    def token(_tenant, _group), do: {:ok, %{token: "ghu_group_token", expires_at: nil}}

    def user("ghu_group_token"),
      do: {:ok, %{login: "octo", id: 7, email: "7+octo@users.noreply.github.com"}}

    def repo(_token, owner, name),
      do:
        {:ok, %{full_name: "#{owner}/#{name}", default_branch: "main", private: true, push: true}}
  end

  defmodule Signer do
    @moduledoc false
    def sign(claims), do: {:ok, "assertion-for-" <> claims.workspace_id}
  end

  defmodule Station do
    @moduledoc false
    use Agent

    def start_link(_),
      do:
        SystemsRuntime.Agent.start_link(
          fn -> %{"state" => "idle", "pending" => 0, "for_ms" => 0} end,
          name: __MODULE__
        )

    def set_status(status), do: SystemsRuntime.Agent.update(__MODULE__, fn _ -> status end)

    def request(_run_id, method, params, _opts) do
      if pid = SystemsRuntime.get_env(:salix_web, :sandbox_loop_e2e_pid) do
        SystemsRuntime.Proc.send(pid, {:station_rpc, method, params})
      end

      case method do
        "task.invite" -> {:ok, %{"session" => "ember:c-1"}}
        "task.put" -> {:ok, %{"through" => params["through"]}}
        "task.status" -> {:ok, SystemsRuntime.Agent.get(__MODULE__, & &1)}
        _ -> {:ok, %{}}
      end
    end
  end

  setup do
    SalixWeb.TestSupport.CodingSandboxes.park_left!()
    SalixAgent.TestSupport.stop_all_agents()
    SalixIM.TestSupport.Fleet.stop_all!()

    start_supervised!(Station)
    start_supervised!(SalixWeb.L4ESRecent)

    Req.Test.stub(__MODULE__, fn conn ->
      cond do
        conn.method == "POST" and String.ends_with?(conn.request_path, "/stop") ->
          Req.Test.json(conn, %{"state" => "stopped"})

        conn.method == "POST" ->
          Req.Test.json(Plug.Conn.put_status(conn, 201), %{"state" => "scheduled"})

        conn.method == "GET" ->
          Req.Test.json(conn, %{"state" => "running"})

        true ->
          Req.Test.json(conn, %{})
      end
    end)

    Req.Test.set_req_test_to_shared()

    env_overrides = [
      {:salix_web, :l4es,
       [url: "https://l4es.test", req_options: [plug: {Req.Test, __MODULE__}]]},
      {:salix_web, :l4es_assertion_signer, Signer},
      {:salix_web, :coding_github, GitHub},
      {:salix_web, :station_tasks, [connector: Station]},
      {:salix_web, :sandbox_loop_e2e_pid, self()},
      {:salix_im, :task_stations_mod, StationTasks},
      {:salix_store, :compute_workload_credential_secret, String.duplicate("s", 32)}
    ]

    previous =
      Enum.map(env_overrides, fn {app, key, _val} ->
        {app, key, SystemsRuntime.get_env(app, key)}
      end)

    Enum.each(env_overrides, fn {app, key, val} -> SystemsRuntime.put_env(app, key, val) end)

    on_exit(fn ->
      try do
        SalixAgent.TestSupport.stop_all_agents()
        SalixIM.TestSupport.Fleet.stop_all!()
      after
        Enum.each(previous, fn
          {app, key, nil} -> SystemsRuntime.delete_env(app, key)
          {app, key, val} -> SystemsRuntime.put_env(app, key, val)
        end)
      end
    end)

    {:ok, tenant} = Salix.Control.Tenants.create(%{"name" => "Sandbox Loop E2E"})

    {:ok, group} =
      Salix.Control.Groups.create(%{"name" => "Sandbox Loop E2E"}, tenant["tenant_id"])

    {:ok, router} =
      SalixAgent.Control.create(
        %{"group_id" => group["group_id"], "name" => "Router", "role" => "router"},
        tenant["tenant_id"]
      )

    {:ok, worker} =
      SalixAgent.Control.create(
        %{"group_id" => group["group_id"], "name" => "Worker", "role" => "worker"},
        tenant["tenant_id"]
      )

    {:ok, _} =
      SalixStore.CasRecord.update(Keys.ctl_group(group["group_id"]), fn g ->
        Map.put(g, "router_agent_id", router["agent_id"])
      end)

    SalixWeb.L4ESRecent.forget(group["group_id"])

    {:ok,
     tenant_id: tenant["tenant_id"],
     group_id: group["group_id"],
     router_id: router["agent_id"],
     worker_id: worker["agent_id"]}
  end

  test "full sandbox Loop Task chain: task_loop_request delivery -> loop.create -> 3m idle park -> task_loop_wake wakes parked sandbox -> completed reclaims sandbox as ended",
       ctx do
    loop_req = %{
      "cadence" => %{"events" => "New PR comments"}
    }

    command = "Watch PR #12 and review each new comment."

    attrs = %{
      "content" => command,
      "client_request_id" => "sbx-loop-e2e-1",
      "schedule" => %{"schedule_id" => nil, "command" => command},
      "runs_on" => %{"kind" => "sandbox"},
      "repo" => %{
        "owner" => "ann",
        "name" => "api",
        "base_ref" => "main",
        "branch" => "comma/code"
      },
      "owner_user_id" => "usr_owner",
      "loop" => loop_req,
      "initial_message_attrs" => %{
        "kind" => "message",
        "actor_type" => "agent",
        "agent_id" => ctx.router_id,
        "content" => command,
        "metadata" => %{"message_type" => "task_command"},
        "client_request_id" => "delegate-sbx-loop-e2e-1"
      }
    }

    assert {:ok, task_id} =
             ConversationServer.reserve_task_conversation_id(
               ctx.group_id,
               ctx.router_id,
               ctx.worker_id,
               attrs
             )

    device_id = Store.device_id(task_id)

    assert {:ok, _} =
             TaskConversationInput.create_with_id(
               ctx.group_id,
               task_id,
               ctx.router_id,
               ctx.worker_id,
               put_in(attrs, ["runs_on", "device_id"], device_id)
             )

    # 1. Start sandbox gen 1 and connect; verify task.put includes task_loop_request guidance + per-Task ELF path.
    w1 = due!(ctx.tenant_id, task_id)
    view1 = connect!(ctx.tenant_id, ctx.group_id, task_id, device_id, w1)
    settle()

    assert_received {:station_rpc, "task.put", %{"messages" => initial_msgs}}

    assert Enum.any?(initial_msgs, fn m ->
             m["text"] =~ "This Task is a Loop Task" and
               m["text"] =~ "/loops/#{task_id}.elf"
           end)

    # 2. Sandbox builds and creates the Task's Loop via StationTasks.tool_call.
    source = """
    #include "spinfoam.h"
    SF_MAIN sf_i64 main(void) { return 0; }
    """

    elf_path = "/loops/#{task_id}.elf"

    assert {:ok, %{"error" => false, "content" => build_json}} =
             StationTasks.tool_call(view1, %{
               "task" => task_id,
               "session" => "ember:c-1",
               "tool" => "loop.build",
               "args" => %{"source" => source, "path" => elf_path}
             })

    assert %{"state" => "succeeded", "path" => ^elf_path} = Jason.decode!(build_json)

    assert {:ok, %{"error" => false, "content" => create_json}} =
             StationTasks.tool_call(view1, %{
               "task" => task_id,
               "session" => "ember:c-1",
               "tool" => "loop.create",
               "args" => %{"path" => elf_path, "name" => "pr-12-watcher"}
             })

    created = Jason.decode!(create_json)
    loop_id = created["loop_id"]
    assert created["status"] == "active"

    # 3. Worker posts setup reply; coding_turn_ended keeps Task active (Loop is active).
    assert {:ok, %{"seq" => setup_seq}} =
             StationTasks.post(view1, %{
               "task" => task_id,
               "session" => "ember:c-1",
               "text" => "Watching PR #12 now.",
               "key" => "setup-done",
               "declared" => "all_done"
             })

    assert {:ok, "active"} =
             ConversationServer.coding_turn_ended(ctx.group_id, task_id, setup_seq)

    # 4. Advance virtual clock by 3 minutes while session is idle & Worker owes no answer:
    #    active Loop sandbox parks to "stopped" in 3 minutes (not 2 hours).
    Station.set_status(%{"state" => "idle", "pending" => 0, "for_ms" => 180_000})
    _ = due!(ctx.tenant_id, task_id)
    parked = workload(ctx.tenant_id, task_id)
    assert parked.spec["state"] == "stopped"

    # Disconnect gen 1 transport so StationTasks.give sees :device_offline and calls CodingSandboxes.wake.
    assert {:ok, _} = Registry.mark_disconnected(view1.connector_run_id)

    # 5. An ongoing task_loop_wake arrives while the Loop Task is active:
    #    real ConversationActor -> StationTasks.appended -> give (:unreachable) -> CodingSandboxes.wake
    #    wakes the parked sandbox to generation 2 and delivers task_loop_wake via task.put.
    {:ok, worker_session_id} =
      ConversationServer.task_loop_worker(ctx.group_id, task_id, %{"agent_id" => ctx.worker_id})

    loop_map = %{
      "id" => loop_id,
      "agent_id" => ctx.worker_id,
      "session_id" => worker_session_id,
      "name" => "pr-12-watcher"
    }

    assert {:ok, :created} =
             ConversationServer.task_loop_wake(
               ctx.group_id,
               task_id,
               loop_map,
               %{content: "PR #12 comment: please add a test", dedup_key: "c-1"},
               "loop:#{loop_id}:c-1"
             )

    settle()

    # Sandbox advanced to generation 2 to handle the wake.
    w2 = workload(ctx.tenant_id, task_id)
    assert w2.generation == w1.generation + 1

    # Drain earlier gen-1 station_rpc messages before checking gen-2 delivery.
    drain_station_rpcs()

    # Gen 2 starts, connects, says hello, and delivers the task_loop_wake via task.put.
    w2_started = due!(ctx.tenant_id, task_id)
    assert w2_started.spec["state"] == "starting"
    view2 = connect!(ctx.tenant_id, ctx.group_id, task_id, device_id, w2_started)
    assert {:ok, _} = StationTasks.hello(view2, %{"tasks" => []})
    settle()

    assert_received {:station_rpc, "task.put", %{"messages" => wake_msgs}}

    assert Enum.any?(wake_msgs, fn m ->
             m["text"] == "PR #12 comment: please add a test" and
               m["author"] == %{"kind" => "ember", "id" => "system"}
           end)

    # 6. Worker answers the wake; then when task_loop_ended completes the Task (e.g. max_runs),
    #    the sandbox is reclaimed immediately as "ended" under the standard completed rule
    #    even if a trailing wake was appended concurrently with completion.
    assert {:ok, _} =
             StationTasks.post(view2, %{
               "task" => task_id,
               "session" => "ember:c-1",
               "text" => "Reviewed comment and pushed fix.",
               "key" => "wake-reply",
               "declared" => "all_done"
             })

    assert {:ok, :created} =
             ConversationServer.task_loop_wake(
               ctx.group_id,
               task_id,
               loop_map,
               %{content: "PR #12 final comment", dedup_key: "c-2"},
               "loop:#{loop_id}:c-2"
             )

    assert {:ok, :ended} =
             ConversationServer.task_loop_ended(
               ctx.group_id,
               task_id,
               loop_map,
               %{"ended_reason" => "max_runs", "max_runs" => 2}
             )

    settle()
    _ = due!(ctx.tenant_id, task_id)
    assert workload(ctx.tenant_id, task_id).spec["state"] == "ended"

    # Cleanup loop row
    _ = SalixAgent.Loops.delete(ctx.worker_id, loop_id)
  end

  test "restarting an ended sandbox Loop Task delivers the new task_loop_request guidance via task.put",
       ctx do
    command = "Check CI every 30 minutes."

    attrs = %{
      "content" => command,
      "client_request_id" => "sbx-loop-restart-1",
      "schedule" => %{"schedule_id" => nil, "command" => command},
      "runs_on" => %{"kind" => "sandbox"},
      "repo" => %{
        "owner" => "ann",
        "name" => "api",
        "base_ref" => "main",
        "branch" => "comma/code"
      },
      "owner_user_id" => "usr_owner",
      "loop" => %{"cadence" => %{"every_minutes" => 30}},
      "initial_message_attrs" => %{
        "kind" => "message",
        "actor_type" => "agent",
        "agent_id" => ctx.router_id,
        "content" => command,
        "metadata" => %{"message_type" => "task_command"},
        "client_request_id" => "delegate-sbx-loop-restart-1"
      }
    }

    assert {:ok, task_id} =
             ConversationServer.reserve_task_conversation_id(
               ctx.group_id,
               ctx.router_id,
               ctx.worker_id,
               attrs
             )

    device_id = Store.device_id(task_id)

    assert {:ok, _} =
             TaskConversationInput.create_with_id(
               ctx.group_id,
               task_id,
               ctx.router_id,
               ctx.worker_id,
               put_in(attrs, ["runs_on", "device_id"], device_id)
             )

    w1 = due!(ctx.tenant_id, task_id)
    _view1 = connect!(ctx.tenant_id, ctx.group_id, task_id, device_id, w1)
    settle()
    drain_station_rpcs()

    new_request = %{"cadence" => %{"every_minutes" => 15}, "max_runs" => 3}

    assert {:ok, _reopened} =
             ConversationServer.restart_task_loop(
               ctx.group_id,
               task_id,
               new_request,
               "Check CI every 15 minutes now.",
               ctx.router_id,
               "restart-src-1",
               SystemsClock.system_time(:millisecond) + 1_000
             )

    settle()

    assert_received {:station_rpc, "task.put", %{"messages" => restart_msgs}}

    assert Enum.any?(restart_msgs, fn m ->
             m["text"] =~ "Check CI every 15 minutes now." and
               m["text"] =~ "every 15 minutes" and
               m["text"] =~ "/loops/#{task_id}.elf"
           end)
  end

  defp workload(tenant_id, task_id) do
    {:ok, w} = Store.get_by_conversation(tenant_id, task_id)
    w
  end

  defp due!(tenant_id, task_id) do
    w = workload(tenant_id, task_id)
    {:ok, _} = Store.update(w.id, fn cur -> {:ok, Map.put(cur.spec, "next_check_at", "0")} end)
    CodingSandboxes.check_due()
    workload(tenant_id, task_id)
  end

  defp connect!(tenant_id, group_id, task_id, device_id, w) do
    transport = Store.transport_id(task_id)

    {:ok, ^transport, record} =
      Registry.connect(
        "test-node",
        %{
          "tenant_id" => tenant_id,
          "group_id" => group_id,
          "device_id" => device_id,
          "connector_id" => Store.connector_id(task_id),
          "workload_id" => w.id,
          "workload_generation" => w.generation,
          "name" => "Coding sandbox"
        },
        transport_id: transport
      )

    view = %{
      tenant_id: tenant_id,
      group_id: group_id,
      device_id: device_id,
      connector_run_id: record["connector_run_id"],
      workload_id: w.id,
      workload_generation: w.generation
    }

    CodingSandboxes.connected(view)
    view
  end

  defp drain_station_rpcs do
    case Process.info(self(), :messages) do
      {:messages, msgs} ->
        Enum.each(msgs, fn
          {:station_rpc, _, _} = msg ->
            assert_received ^msg

          _ ->
            :ok
        end)

      _ ->
        :ok
    end
  end
end
