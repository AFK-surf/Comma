defmodule SalixWeb.RuntimeTaskPlacementTest do
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.SalixWeb", "Elixir.SalixEnv"]

  import Ecto.Query
  require SystemsClock
  alias SalixStore.{AgentVMM, Compute, Repo, StationDeviceLookup, StationTaskSessions}
  alias SalixEnv.Registry
  alias SalixIM.TaskPlacement

  defmodule Product do
    @behaviour SalixStore.StationMembers
    def role(_, _, user) when user in ~w(alice bob), do: {:ok, "member"}
    def role(_, _, _), do: :none
    def manager_role?(_), do: false
    def read_only_role?(_), do: false
    def workspace_name(_, _), do: {:ok, "Test"}
    def workspace_active?(_, _), do: true
  end

  defmodule Station do
    use Agent

    def start_link(_),
      do:
        Agent.start_link(fn -> %{lost: true, invites: [], starts: [], sessions: %{}} end,
          name: __MODULE__
        )

    def state, do: Agent.get(__MODULE__, & &1)

    def request(run, "task.invite", params, _opts) do
      Agent.get_and_update(__MODULE__, fn state ->
        session = Map.get(state.sessions, params["task"], "session:" <> params["task"])

        next = %{
          state
          | lost: false,
            invites: state.invites ++ [{run, params["task"]}],
            starts: state.starts ++ [params["start"]],
            sessions: Map.put(state.sessions, params["task"], session)
        }

        {if(state.lost, do: {:error, :timeout}, else: {:ok, %{"session" => session}}), next}
      end)
    end

    def request(_, "task.put", params, _), do: {:ok, %{"through" => params["through"]}}

    def request(_, "task.status", _, _),
      do: {:ok, %{"state" => "running", "pending" => 0, "for_ms" => 0}}
  end

  setup do
    previous_members = SystemsRuntime.get_env(:salix_store, :station_members)
    previous_station = SystemsRuntime.get_env(:salix_web, :station_tasks)
    SystemsRuntime.put_env(:salix_store, :station_members, [Product])
    SystemsRuntime.put_env(:salix_web, :station_tasks, connector: Station)
    start_supervised!(Station)

    on_exit(fn ->
      SystemsRuntime.put_env(:salix_store, :station_members, previous_members)

      if previous_station,
        do: SystemsRuntime.put_env(:salix_web, :station_tasks, previous_station),
        else: SystemsRuntime.delete_env(:salix_web, :station_tasks)
    end)

    {:ok, tenant} = Salix.Control.Tenants.create(%{"name" => "Runtime placement"})

    {:ok, group} =
      Salix.Control.Groups.create(%{"name" => "Runtime placement"}, tenant["tenant_id"])

    {:ok, router} =
      SalixAgent.Control.create(
        %{"group_id" => group["group_id"], "role" => "router", "name" => "Router"},
        tenant["tenant_id"]
      )

    {:ok, _} =
      Salix.Control.Groups.update(group["group_id"], %{"router_agent_id" => router["agent_id"]})

    scope = %{
      tenant_id: tenant["tenant_id"],
      group_id: group["group_id"],
      agent_id: router["agent_id"]
    }

    %{scope: scope}
  end

  test "model routing preserves the default Station and commits its invited Task", %{scope: scope} do
    {device, _run} = physical(scope, "routing-default", "alice")
    Agent.update(Station, &%{&1 | lost: false})

    policy = %{
      "mode" => "routes",
      "schema_version" => 2,
      "revision" => "station-test",
      "entries" => [
        %{
          "key" => "all",
          "description" => "All internal tasks",
          "model" => %{"kind" => "catalog", "model" => "gpt-6-sol"}
        }
      ]
    }

    {:ok, _} =
      SalixAgent.TaskPlace.put(scope.tenant_id, scope.group_id, %{
        "kind" => "station",
        "device_id" => device
      })

    {:ok, _} = Salix.Control.Groups.update(scope.group_id, %{"task_model_selection" => policy})

    assert {:ok, created} =
             TaskPlacement.create_task_conversation(
               scope.group_id,
               scope.agent_id,
               %{"content" => "Build the project", "client_request_id" => "routing-station"},
               %{requester_user_id: "alice"}
             )

    task = created["conversation_id"]

    assert {:ok, conversation} =
             SalixIM.Conversations.get_group_conversation(scope.group_id, task)

    assert conversation["runs_on"]["device_id"] == device
    assert [{_, ^task}] = Station.state().invites
    assert {:ok, [_]} = StationTaskSessions.of_task(scope.group_id, task)
    refute get_in(conversation, ["metadata", "task_model_selection"])

    # Explicit policies constrain internal Tasks, never Station runtime choices.
    {:ok, _} =
      Salix.Control.Groups.update(scope.group_id, %{
        "task_model_selection" => %{
          "mode" => "explicit",
          "actions" => [%{"model" => "gpt-6-sol", "reasoning_effort" => "medium"}]
        }
      })

    assert {:ok, second} =
             TaskPlacement.create_task_conversation(
               scope.group_id,
               scope.agent_id,
               %{"content" => "Build another project", "client_request_id" => "explicit-station"},
               %{requester_user_id: "alice"}
             )

    assert {:ok, second_conversation} =
             SalixIM.Conversations.get_group_conversation(
               scope.group_id,
               second["conversation_id"]
             )

    assert second_conversation["runs_on"]["device_id"] == device
    assert length(Station.state().invites) == 2
  end

  test "a Monoid workspace's station is named to its relay station; no other device takes one",
       %{scope: scope} do
    {monoid, run} = physical(scope, "monoid-relay", "alice")
    {:ok, _} = Registry.update_meta(run, &Map.put(&1, "device_kind", "stillfail"))
    {desktop, _run} = physical(scope, "plain-desktop", "alice")
    Agent.update(Station, &%{&1 | lost: false})

    assert {:ok, created} =
             TaskPlacement.create_task_conversation(
               scope.group_id,
               scope.agent_id,
               %{
                 "content" => "Run the nightly build",
                 "client_request_id" => "monoid-station",
                 "runs_on" => %{
                   "kind" => "station",
                   "device_id" => monoid,
                   "station" => " st_linux "
                 }
               },
               %{requester_user_id: "alice"}
             )

    task = created["conversation_id"]

    assert {:ok, %{"runs_on" => %{"device_id" => ^monoid, "station" => "st_linux"}}} =
             SalixIM.Conversations.get_group_conversation(scope.group_id, task)

    assert [{_, ^task}] = Station.state().invites
    assert [%{"station" => "st_linux"}] = Station.state().starts

    # A desktop station has no workspace stations; a blank station names none.
    for {device, station} <- [{desktop, "st_linux"}, {monoid, " "}] do
      runs_on = %{"kind" => "station", "device_id" => device, "station" => station}

      assert {:error, {:runs_on, :invalid_runs_on, :requested}} =
               TaskPlacement.resolve(scope, scope.agent_id, %{"runs_on" => runs_on}, false)
    end
  end

  test "a lost invitation reply pins the same Station across automatic candidate changes", %{
    scope: scope
  } do
    {device, run} = physical(scope, "z-original", "alice")

    attrs = %{
      "content" => "Build the project",
      "client_request_id" => "lost-reply",
      "model" => %{"kind" => "runtime", "provider" => "codex"}
    }

    trusted = %{requester_user_id: "alice"}
    repo = %{"owner" => "acme", "name" => "api"}

    for request <- [
          attrs,
          Map.put(attrs, "runs_on", %{"kind" => "station", "device_id" => device})
        ] do
      assert {:error, {:runs_on, :repo_requires_sandbox, :requested}} =
               TaskPlacement.create_task_conversation(
                 scope.group_id,
                 scope.agent_id,
                 Map.put(request, "repo", repo),
                 trusted
               )
    end

    assert Station.state().invites == []

    assert {:error, _} =
             TaskPlacement.create_task_conversation(
               scope.group_id,
               scope.agent_id,
               attrs,
               trusted
             )

    assert %{invites: [{^run, conversation}], sessions: sessions} = Station.state()
    assert map_size(sessions) == 1

    assert {:error, {:runs_on, :repo_requires_sandbox, :requested}} =
             TaskPlacement.create_task_conversation(
               scope.group_id,
               scope.agent_id,
               Map.put(attrs, "repo", repo),
               trusted
             )

    assert length(Station.state().invites) == 1

    # A fresh selection would choose this earlier device. This is the same
    # request, so the existing creation receipt owns its prior target.
    {_other, other_run} = physical(scope, "a-new-preferred", "alice")
    physical(scope, "0-another-user", "bob")
    {:ok, _} = SalixAgent.TaskPlace.put(scope.tenant_id, scope.group_id, %{"kind" => "salix"})

    assert {:ok, result} =
             TaskPlacement.create_task_conversation(
               scope.group_id,
               scope.agent_id,
               attrs,
               trusted
             )

    assert result["conversation_id"] == conversation

    assert {:ok, stored} =
             SalixIM.Conversations.get_group_conversation(scope.group_id, conversation)

    assert stored["runs_on"] == %{"kind" => "station", "device_id" => device}

    assert {:ok, [%{device_id: ^device, session: session}]} =
             StationTaskSessions.of_task(scope.group_id, conversation)

    assert sessions[conversation] == session

    assert %{invites: [{^run, ^conversation}, {^run, ^conversation}], sessions: ^sessions} =
             Station.state()

    refute Enum.any?(Station.state().invites, &(elem(&1, 0) == other_run))

    {:ok, _} = Registry.mark_disconnected(run)

    assert {:ok, replay} =
             TaskPlacement.create_task_conversation(
               scope.group_id,
               scope.agent_id,
               attrs,
               trusted
             )

    assert replay["conversation_id"] == conversation

    assert length(Station.state().invites) == 2
  end

  test "automatic placement uses only the requesting member's opted-in source; explicit and internal choices stay explicit",
       %{scope: scope} do
    {bob, _} = physical(scope, "bob-only", "bob")
    runtime = %{"kind" => "runtime", "provider" => "codex"}
    request = Map.put(scope, :requester_user_id, "alice")
    assert {:error, :cloud_vm_disabled} = SalixWeb.TaskStations.resolve(request, runtime)
    {none, _} = physical(scope, "alice-none", "alice", %{"codex" => []})
    assert {:error, :cloud_vm_disabled} = SalixWeb.TaskStations.resolve(request, runtime)
    {alice, _} = physical(scope, "alice-allowed", "alice")

    assert {:ok, %{"kind" => "station", "device_id" => ^alice}} =
             SalixWeb.TaskStations.resolve(request, runtime)

    assert {:ok, %{"device_id" => ^bob}} =
             Salix.Bindings.AgentConversations.runs_on(request, %{
               "kind" => "station",
               "device_id" => bob
             })

    assert {:ok, %{runs_on: nil}} = TaskPlacement.resolve(request, scope.agent_id, %{}, false)

    assert {:ok, %{runs_on: nil}} =
             TaskPlacement.resolve(
               request,
               scope.agent_id,
               %{"runs_on" => %{"kind" => "salix"}},
               false
             )

    assert {:error, :invalid_requester_parameter} =
             TaskPlacement.create_task_conversation(
               scope.group_id,
               scope.agent_id,
               %{"content" => "x", "requester_user_id" => "bob"},
               %{}
             )

    refute none == alice
  end

  defmodule Signer do
    @moduledoc false
    def sign(claims), do: {:ok, claims}
  end

  test "where the Cloud VM is retired, automatic placement and a sandbox default end in a sandbox of the Task's own",
       %{scope: scope} do
    runtime = %{"kind" => "runtime", "provider" => "codex"}
    request = Map.put(scope, :requester_user_id, "alice")

    # Without sandboxes, automatic placement falls through to the Cloud VM.
    assert {:error, :cloud_vm_disabled} = SalixWeb.TaskStations.resolve(request, runtime)

    sandboxes_on!()
    on_exit(fn -> SystemsRuntime.delete_env(:salix_agent, :cloud_vm_retired) end)

    # Sandboxes set up, the Cloud VM not retired: automatic placement still ends at the Cloud VM.
    assert {:error, :cloud_vm_disabled} = SalixWeb.TaskStations.resolve(request, runtime)

    previous_retired = SystemsRuntime.get_env(:salix_agent, :cloud_vm_retired)

    on_exit(fn ->
      if is_nil(previous_retired),
        do: SystemsRuntime.delete_env(:salix_agent, :cloud_vm_retired),
        else: SystemsRuntime.put_env(:salix_agent, :cloud_vm_retired, previous_retired)
    end)

    SystemsRuntime.put_env(:salix_agent, :cloud_vm_retired, true)

    # No VMM Station, no personal Station of the requester: a sandbox, which
    # runs Codex on the workspace's Codex account.
    assert {:ok, %{"kind" => "sandbox"}} = SalixWeb.TaskStations.resolve(request, runtime)
    lend(scope, "codex-team", "codex")

    assert {:ok, %{runs_on: %{"kind" => "sandbox"}}} =
             TaskPlacement.resolve(request, scope.agent_id, %{"model" => runtime}, false)

    # The requester's own computer still comes first.
    {alice, _} = physical(scope, "alice-first", "alice")

    assert {:ok, %{"kind" => "station", "device_id" => ^alice}} =
             SalixWeb.TaskStations.resolve(request, runtime)

    # A Group whose default place is the sandbox places every runtime Task there.
    assert {:ok, %{"kind" => "sandbox"}} =
             SalixAgent.TaskPlace.put(scope.tenant_id, scope.group_id, %{"kind" => "sandbox"})

    assert {:ok, %{runs_on: %{"kind" => "sandbox"}}} =
             TaskPlacement.resolve(request, scope.agent_id, %{"model" => runtime}, false)

    # A Loop Task takes no default: it runs inside Salix.
    assert {:ok, %{runs_on: nil, source: :salix}} =
             TaskPlacement.resolve(request, scope.agent_id, %{}, true)
  end

  test "a Loop Task may run on a sandbox (explicit or bound) with a runtime model, while refusing non-sandbox stations and Cloud VM",
       %{scope: scope} do
    sandboxes_on!()
    lend(scope, "codex-team", "codex")
    codex = %{"kind" => "runtime", "provider" => "codex"}

    # Explicit runs_on: sandbox with a runtime model succeeds for a Loop Task.
    assert {:ok, %{runs_on: %{"kind" => "sandbox"}, session_model: ^codex, source: :requested}} =
             TaskPlacement.resolve(
               scope,
               scope.agent_id,
               %{"runs_on" => %{"kind" => "sandbox"}, "model" => codex},
               true
             )

    # A Worker bound to a sandbox may run a Loop Task there.
    bound =
      SalixAgent.TestSupport.create_control_agent_in_group!(
        scope.tenant_id,
        scope.group_id,
        %{
          "name" => "Sandbox Loop Worker",
          "role" => "worker",
          "station_binding" => %{
            "runs_on" => %{"kind" => "sandbox"},
            "model" => codex
          }
        }
      )

    assert {:ok, %{runs_on: %{"kind" => "sandbox"}, session_model: ^codex, source: :binding}} =
             TaskPlacement.resolve(scope, bound["agent_id"], %{}, true)

    # Explicit non-sandbox station and Cloud VM (even when retired) are still refused for Loop Tasks.
    {alice, _} = physical(scope, "alice-loop-station", "alice")

    assert {:error, {:runs_on, :station_for_loop, :requested}} =
             TaskPlacement.resolve(
               scope,
               scope.agent_id,
               %{"runs_on" => %{"kind" => "station", "device_id" => alice}, "model" => codex},
               true
             )

    previous_retired = SystemsRuntime.get_env(:salix_agent, :cloud_vm_retired)

    on_exit(fn ->
      if is_nil(previous_retired),
        do: SystemsRuntime.delete_env(:salix_agent, :cloud_vm_retired),
        else: SystemsRuntime.put_env(:salix_agent, :cloud_vm_retired, previous_retired)
    end)

    SystemsRuntime.put_env(:salix_agent, :cloud_vm_retired, true)

    assert {:error, {:runs_on, :station_for_loop, :requested}} =
             TaskPlacement.resolve(
               scope,
               scope.agent_id,
               %{"runs_on" => %{"kind" => "cloud_vm"}},
               true
             )
  end

  test "a sandbox Task's runtime needs an account the workspace lends a sandbox", %{scope: scope} do
    SystemsRuntime.put_env(:salix_web, :l4es, url: "https://l4es.test", max_sandboxes: 2)
    SystemsRuntime.put_env(:salix_web, :l4es_assertion_signer, Signer)

    on_exit(fn ->
      for key <- [:l4es, :l4es_assertion_signer], do: SystemsRuntime.delete_env(:salix_web, key)
    end)

    claude = %{"kind" => "runtime", "provider" => "claude"}
    sandbox = %{"runs_on" => %{"kind" => "sandbox"}, "model" => claude}

    # No account at all: no runtime runs there.
    assert {:error, {:model, {:not_in_sandbox, []}}} =
             TaskPlacement.resolve(
               scope,
               scope.agent_id,
               put_in(sandbox, ["model", "provider"], "codex"),
               false
             )

    lend(scope, "codex-team", "codex")

    # A Codex account only: the sandbox's station would refuse a Claude Task
    # once started, so the placement refuses it before a sandbox is made.
    assert {:error, {:model, {:not_in_sandbox, ["codex"]}} = refusal} =
             TaskPlacement.resolve(scope, scope.agent_id, sandbox, false)

    assert TaskPlacement.message(refusal) =~ "accounts for codex only"

    # So is a model id of that runtime.
    assert {:error, {:model, {:not_in_sandbox, _}}} =
             TaskPlacement.resolve(
               scope,
               scope.agent_id,
               put_in(sandbox, ["model", "model"], "claude-opus-5-5"),
               false
             )

    # A custom endpoint speaking the Anthropic protocol can run Claude.
    assert {:ok, _} =
             SalixAgent.SubscriptionStore.create(scope.tenant_id, %{
               "id" => "anthropic-compatible",
               "credential" => "api_key",
               "source" => "custom",
               "protocol" => "anthropic",
               "disabled" => false
             })

    assert {:ok, %{runs_on: %{"kind" => "sandbox"}, session_model: ^claude}} =
             TaskPlacement.resolve(scope, scope.agent_id, sandbox, false)

    lend(scope, "claude-team", "claude")

    assert {:ok, %{runs_on: %{"kind" => "sandbox"}, session_model: ^claude}} =
             TaskPlacement.resolve(scope, scope.agent_id, sandbox, false)
  end

  test "a Task that selected one account is checked against that account alone",
       %{scope: scope} do
    sandboxes_on!()
    lend(scope, "codex-team", "codex")
    lend(scope, "claude-team", "claude")
    claude = %{"kind" => "runtime", "provider" => "claude"}

    create = fn account ->
      TaskPlacement.create_task_conversation(scope.group_id, scope.agent_id, %{
        "title" => "Fix it",
        "content" => "Fix it",
        "runs_on" => %{"kind" => "sandbox"},
        "model" => claude,
        "account_id" => account,
        "client_request_id" => "selected-#{account}"
      })
    end

    # The sandbox would be lent the Codex account alone, so Claude is refused
    # before a Task or sandbox is made.
    assert {:error, {:model, {:not_in_sandbox, ["codex"]}}} = create.("codex-team")
    assert {:ok, _task} = create.("claude-team")
  end

  test "a Worker bound to a sandbox with a runtime the sandbox cannot run is refused",
       %{scope: scope} do
    sandboxes_on!()

    {:ok, bound} =
      SalixAgent.Control.create(
        %{
          "group_id" => scope.group_id,
          "name" => "Claude in a sandbox",
          "role" => "worker",
          "station_binding" => %{
            "runs_on" => %{"kind" => "sandbox"},
            "model" => %{"kind" => "runtime", "provider" => "claude"}
          }
        },
        scope.tenant_id
      )

    # The Task names no model: the binding's runtime is checked as a named one.
    lend(scope, "codex-team", "codex")

    assert {:error, {:model, {:not_in_sandbox, ["codex"]}}} =
             TaskPlacement.resolve(scope, bound["agent_id"], %{}, false)

    lend(scope, "claude-team", "claude")

    assert {:ok, %{runs_on: %{"kind" => "sandbox"}, session_model: %{"provider" => "claude"}}} =
             TaskPlacement.resolve(scope, bound["agent_id"], %{}, false)
  end

  defp sandboxes_on! do
    SystemsRuntime.put_env(:salix_web, :l4es, url: "https://l4es.test", max_sandboxes: 2)
    SystemsRuntime.put_env(:salix_web, :l4es_assertion_signer, Signer)
    sandboxes_mod = SystemsRuntime.get_env(:salix_agent, :sandboxes_mod)
    SystemsRuntime.put_env(:salix_agent, :sandboxes_mod, SalixWeb.L4ES)

    on_exit(fn ->
      for key <- [:l4es, :l4es_assertion_signer], do: SystemsRuntime.delete_env(:salix_web, key)

      if sandboxes_mod,
        do: SystemsRuntime.put_env(:salix_agent, :sandboxes_mod, sandboxes_mod),
        else: SystemsRuntime.delete_env(:salix_agent, :sandboxes_mod)
    end)
  end

  test "concurrent automatic creates invite only the winning receipt's Station", %{scope: scope} do
    {a, run_a} = physical(scope, "concurrent-a", "alice")
    {b, run_b} = physical(scope, "concurrent-b", "alice")
    {:ok, worker} = SalixAgent.TaskAgent.ensure(scope)

    attrs = %{
      "content" => "Build once",
      "client_request_id" => "concurrent-auto",
      "automatic_task_place" => true,
      "session_model" => %{"kind" => "runtime", "provider" => "codex"}
    }

    results =
      [a, b]
      |> Task.async_stream(
        fn device ->
          SalixCluster.TaskSchedules.create_task_conversation(
            scope.group_id,
            scope.agent_id,
            worker,
            Map.put(attrs, "runs_on", %{"kind" => "station", "device_id" => device})
          )
        end,
        max_concurrency: 2,
        ordered: false
      )
      |> Enum.to_list()

    assert Enum.any?(results, &match?({:ok, {:ok, _}}, &1))
    assert %{invites: [first | _] = invites, sessions: sessions} = Station.state()
    assert elem(first, 0) in [run_a, run_b]
    assert Enum.all?(invites, &(&1 == first))
    assert map_size(sessions) == 1
  end

  test "authenticated Host observations prepare one reusable Station without changing Host authority",
       %{scope: scope} do
    {registration, _, _} = host(scope, "observed")
    hello = %{"connectionEpoch" => "2", "inventoryWatermark" => 0, "inventory" => []}
    assert {:ok, :ok} = AgentVMM.observe_registration(registration.id, "gateway", hello)
    assert {:ok, first} = Compute.group_station(scope.tenant_id, scope.group_id)

    assert {:ok, :ok} =
             AgentVMM.observe_registration(
               registration.id,
               "gateway",
               Map.put(hello, "connectionEpoch", "3")
             )

    assert {:ok, again} = Compute.group_station(scope.tenant_id, scope.group_id)
    assert first["workload_id"] == again["workload_id"]

    assert Repo.aggregate(
             from(w in Compute.Workload, where: w.id == ^first["workload_id"]),
             :count
           ) == 1

    {other, other_environment, _} = host(scope, "second-observed")

    assert {:error, :ambiguous_vmm_hosts} =
             Compute.group_vmm_placement(scope.tenant_id, scope.group_id)

    assert {:ok, first_workload} =
             SalixStore.ComputeGroupStation.prepare_registration(registration.id)

    assert first_workload.id == first["workload_id"]

    assert {:ok, second_workload} =
             SalixStore.ComputeGroupStation.prepare_registration(other.id)

    assert second_workload.environment_id == other_environment.id
    refute second_workload.id == first_workload.id

    # An offline Host keeps its work without blocking preparation here.
    Repo.update_all(from(r in AgentVMM.Registration, where: r.id == ^other.id),
      set: [connected: false]
    )

    assert {:ok, same} = SalixStore.ComputeGroupStation.prepare_registration(registration.id)
    assert same.id == first_workload.id
    assert {:error, :not_found} = SalixStore.ComputeGroupStation.prepare_registration(other.id)
    assert Repo.get!(Compute.Workload, second_workload.id).desired_state == "ready"

    Repo.update_all(from(w in Compute.Workload, where: w.id == ^first_workload.id),
      set: [desired_state: "stopped"]
    )

    assert {:ok, %{desired_state: "stopped"}} =
             SalixStore.ComputeGroupStation.prepare_registration(registration.id, true)

    assert AgentVMM.connected?(registration.id)
  end

  test "a new Host connection reopens a Station parked on a Host-side failure", %{scope: scope} do
    {registration, _, _} = host(scope, "parked")
    hello = %{"connectionEpoch" => "2", "inventoryWatermark" => 0, "inventory" => []}
    assert {:ok, :ok} = AgentVMM.observe_registration(registration.id, "gateway", hello)
    assert {:ok, %{"workload_id" => id}} = Compute.group_station(scope.tenant_id, scope.group_id)
    station = Repo.get!(Compute.Workload, id)
    now = SystemsClock.utc_now()

    park = fn code, detail ->
      Repo.delete_all(from(c in Compute.ReconcilerClaim, where: c.workload_id == ^id))

      Repo.insert!(%Compute.ReconcilerClaim{
        id: "parked-" <> code,
        provider: "agent_vmm",
        workload_id: id,
        generation: station.generation,
        claim_token: "parked",
        attempt_count: 9,
        last_error: Map.merge(%{"kind" => "action_required", "code" => code}, detail),
        created_at: now,
        updated_at: now
      })
    end

    reconnect = fn epoch ->
      assert {:ok, :ok} =
               AgentVMM.observe_registration(
                 registration.id,
                 "gateway",
                 Map.put(hello, "connectionEpoch", epoch)
               )

      Repo.get_by!(Compute.ReconcilerClaim, workload_id: id).last_error
    end

    # A person must inspect the old container, free Host storage, or replace
    # the image first.
    for {code, detail, epoch} <- [
          {"container_start_evidence_unavailable", %{}, "3"},
          {"resource_capacity_exhausted", %{"resource" => "storage_headroom"}, "4"},
          {"invalid_argument", %{"stage" => "image_import", "image_import_failures" => 1}, "5"}
        ] do
      park.(code, detail)
      assert %{"kind" => "action_required", "code" => ^code} = reconnect.(epoch)
    end

    park.("provider_command_outcome_unknown", %{})
    assert reconnect.("6") == %{}
    assert Repo.get!(Compute.Workload, id).observed_state == "pending"

    # Import attempts used up on the old Host get a new window on the new one.
    for {code, epoch} <- [{"image_import_failed", "7"}, {"deadline_exceeded", "8"}] do
      park.(code, %{"stage" => "image_import", "image_import_failures" => 5})
      assert reconnect.(epoch) == %{}
      assert Repo.get!(Compute.Workload, id).observed_state == "pending"
    end

    # A Station waiting in retryable backoff wakes immediately on reconnect.
    Repo.delete_all(from(c in Compute.ReconcilerClaim, where: c.workload_id == ^id))
    retry_at = DateTime.add(SystemsClock.utc_now(), 60, :second)

    Repo.insert!(%Compute.ReconcilerClaim{
      id: "retryable-backoff",
      provider: "agent_vmm",
      workload_id: id,
      generation: station.generation,
      claim_token: "retryable",
      attempt_count: 3,
      last_error: %{"kind" => "retryable", "code" => "invalid_container_state"},
      next_retry_at: retry_at,
      created_at: now,
      updated_at: now
    })

    assert %{"kind" => "retryable", "code" => "invalid_container_state"} = reconnect.("9")
    claim = Repo.get_by!(Compute.ReconcilerClaim, workload_id: id)
    assert DateTime.compare(claim.next_retry_at, SystemsClock.utc_now()) != :gt
  end

  test "concurrent preparation reuses one Station under its exact registration", %{scope: scope} do
    {registration, environment, _} = host(scope, "concurrent-prepare", prepare: false)
    {other, _, _} = host(scope, "unrelated-prepare")

    results =
      1..2
      |> Task.async_stream(
        fn _ ->
          SalixStore.ComputeGroupStation.prepare_registration(registration.id)
        end,
        max_concurrency: 2
      )
      |> Enum.to_list()

    assert [{:ok, {:ok, first}}, {:ok, {:ok, second}}] = results
    assert first.id == second.id
    assert first.environment_id == environment.id

    assert Repo.aggregate(
             from(w in Compute.Workload,
               where: w.environment_id == ^environment.id and w.template_key == "station.default"
             ),
             :count
           ) == 1

    Repo.update_all(from(r in AgentVMM.Registration, where: r.id == ^other.id),
      set: [status: "revoked"]
    )

    assert {:error, :not_found} = SalixStore.ComputeGroupStation.prepare_registration(other.id)
  end

  test "a person's computers are their own connected Stations, whatever runtime they run", %{
    scope: scope
  } do
    {laptop, _} = physical(scope, "own-laptop", "alice", %{"claude" => []})
    {desk, _} = physical(scope, "own-desk", "alice", %{"codex" => ["codex-default"]})
    physical(scope, "theirs", "bob")

    assert {:ok, computers} =
             SalixWeb.TaskStations.personal_computers(Map.put(scope, :requester_user_id, "alice"))

    assert computers |> Enum.map(& &1["device_id"]) |> Enum.sort() == Enum.sort([laptop, desk])
    assert Enum.all?(computers, &is_binary(&1["station_id"]))
  end

  test "a bounded personal candidate page does not claim later Stations are unavailable", %{
    scope: scope
  } do
    for n <- 1..8, do: physical(scope, "limited-#{n}", "alice", %{"codex" => []})
    {later, _} = physical(scope, "z-later", "alice")

    assert {:error, :station_candidate_page_exhausted} =
             SalixWeb.TaskStations.resolve(Map.put(scope, :requester_user_id, "alice"), %{
               "kind" => "runtime",
               "provider" => "codex"
             })

    assert {:ok, %{"device_id" => ^later}} =
             Salix.Bindings.AgentConversations.runs_on(scope, %{
               "kind" => "station",
               "device_id" => later
             })
  end

  test "VMM Station coexists with Cloudflare and keeps exact registration authority", %{
    scope: scope
  } do
    {:ok, cloud, :created} =
      Compute.ensure_group_workload(%{
        "tenant_id" => scope.tenant_id,
        "group_id" => scope.group_id,
        "provider" => "cloudflare",
        "provider_resource_id" => "cf",
        "provider_resource_name" => "cf",
        "device_id" => SalixStore.RuntimeIds.cloud_vm_device_id(scope.group_id),
        "provider_migration" => %{
          "phase" => "committed",
          "archive_hold" => "awaiting_durable_archive"
        },
        "status" => "archived",
        "archive" => %{"key" => "kept"}
      })

    {registration, environment, binding} = host(scope, "host-one")
    assert {:ok, station} = Compute.ensure_group_station(scope.tenant_id, scope.group_id)
    assert station.kind == "service"
    assert station.owner_ref == %{"kind" => "group", "id" => scope.group_id}
    assert station.environment_id == environment.id

    Repo.update_all(from(a in Compute.Allocation, where: a.id == ^station.allocation_id),
      set: [status: "ready"]
    )

    assert {:ok, %{id: same}} = Compute.ensure_group_station(scope.tenant_id, scope.group_id)
    assert same == station.id
    assert {:ok, ^cloud} = Compute.group_workload(scope.group_id)
    assert {:ok, record} = Compute.group_station(scope.tenant_id, scope.group_id)
    assert record["device_id"] != cloud["device_id"]

    assert :ok =
             Compute.group_provider_mutation_admission(
               scope.tenant_id,
               scope.group_id,
               record["device_id"]
             )

    assert {:error, :provider_cutover_archive_pending} =
             Compute.group_provider_mutation_admission(
               scope.tenant_id,
               scope.group_id,
               cloud["device_id"]
             )

    assert :ok =
             SalixStore.ComputeGroupStation.admit_device(
               scope.tenant_id,
               scope.group_id,
               record["device_id"]
             )

    {:ok, _, runtime_device} =
      Registry.connect(
        to_string(node()),
        %{
          "tenant_id" => scope.tenant_id,
          "group_id" => scope.group_id,
          "device_id" => record["device_id"],
          "connector_id" => record["connector_id"],
          "managed_compute" => true,
          "workload_id" => station.id,
          "workload_generation" => station.generation
        },
        transport_id: record["env_id"]
      )

    {:ok, token} =
      SalixWeb.StationLLM.token(%{
        tenant_id: scope.tenant_id,
        group_id: scope.group_id,
        device_id: record["device_id"],
        connector_run_id: runtime_device["connector_run_id"],
        workload_id: station.id,
        workload_generation: station.generation
      })

    refute SalixWeb.StationLLM.admit(Plug.Test.conn(:post, "/v1/station-llm/responses"), token).halted

    Repo.update_all(from(r in AgentVMM.Registration, where: r.id == ^registration.id),
      set: [desired_enabled: false]
    )

    assert {:error, :vmm_station_not_authorized} =
             SalixStore.ComputeGroupStation.admit_device(
               scope.tenant_id,
               scope.group_id,
               record["device_id"]
             )

    assert SalixWeb.StationLLM.admit(Plug.Test.conn(:post, "/v1/station-llm/responses"), token).status ==
             401

    assert {:error, :not_found} = Compute.group_vmm_environment(scope.tenant_id, scope.group_id)

    Repo.update_all(from(r in AgentVMM.Registration, where: r.id == ^registration.id),
      set: [desired_enabled: true]
    )

    allocation = Repo.get!(Compute.Allocation, station.allocation_id)

    for status <- ~w(allocating draining released failed) do
      Repo.update_all(from(a in Compute.Allocation, where: a.id == ^allocation.id),
        set: [status: status]
      )

      assert {:error, :vmm_station_not_authorized} =
               SalixStore.ComputeGroupStation.admit_device(
                 scope.tenant_id,
                 scope.group_id,
                 record["device_id"]
               )

      assert {:error, :managed_provider_changed} =
               SalixStore.ComputeGroupStation.with_connection(
                 station.id,
                 station.generation,
                 fn -> flunk("inactive allocation cannot reconnect") end
               )
    end

    Repo.update_all(from(a in Compute.Allocation, where: a.id == ^allocation.id),
      set: [status: allocation.status]
    )

    Repo.update_all(from(w in Compute.Workload, where: w.id == ^station.id),
      set: [desired_state: "stopped"]
    )

    assert {:ok, %{id: ^same, desired_state: "stopped"}} =
             Compute.ensure_group_station(scope.tenant_id, scope.group_id)

    Repo.update_all(from(r in AgentVMM.Registration, where: r.id == ^registration.id),
      set: [status: "revoked"]
    )

    {_replacement, _new_environment, _new_binding} = host(scope, "host-replacement")
    assert {:ok, replacement} = Compute.ensure_group_station(scope.tenant_id, scope.group_id)
    refute replacement.id == station.id
    assert Repo.get!(Compute.ProviderBinding, binding.id).provider_ref == registration.id
    assert {:ok, ^cloud} = Compute.group_workload(scope.group_id)
  end

  test "legacy VMM Group Station keeps its identity and exact Host authority", %{scope: scope} do
    {registration, _, _} = host(scope, "legacy")

    assert {:ok, legacy, :created} =
             Compute.ensure_group_workload(%{
               "tenant_id" => scope.tenant_id,
               "group_id" => scope.group_id,
               "provider" => "agent_vmm",
               "provider_resource_id" => registration.id,
               "provider_resource_name" => "legacy-container",
               "provider_spec" => %{"profile_key" => "station.default"},
               "device_id" => SalixStore.RuntimeIds.cloud_vm_device_id(scope.group_id),
               "status" => "ready"
             })

    assert {:ok, %{id: workload_id}} =
             Compute.ensure_group_station(scope.tenant_id, scope.group_id)

    assert workload_id == legacy["workload_id"]

    Repo.update_all(from(a in Compute.Allocation, where: a.id == ^legacy["allocation_id"]),
      set: [status: "ready"]
    )

    assert :ok =
             SalixStore.ComputeGroupStation.admit_device(
               scope.tenant_id,
               scope.group_id,
               legacy["device_id"]
             )

    Repo.update_all(from(r in AgentVMM.Registration, where: r.id == ^registration.id),
      set: [desired_enabled: false]
    )

    assert {:error, :vmm_station_not_authorized} =
             Compute.group_provider_mutation_admission(
               scope.tenant_id,
               scope.group_id,
               legacy["device_id"]
             )

    assert {:error, :managed_provider_changed} =
             SalixStore.ComputeGroupStation.with_connection(
               workload_id,
               legacy["generation"],
               fn -> flunk("revoked legacy VMM cannot reconnect") end
             )

    assert {:ok, ^legacy} = Compute.group_workload(scope.group_id)
  end

  test "Allocation release while connection admission waits cannot admit a stale ready target", %{
    scope: scope
  } do
    host(scope, "connection-release")
    assert {:ok, station} = Compute.ensure_group_station(scope.tenant_id, scope.group_id)

    Repo.update_all(from(a in Compute.Allocation, where: a.id == ^station.allocation_id),
      set: [status: "ready"]
    )

    allocation = Repo.get!(Compute.Allocation, station.allocation_id)
    handler = {__MODULE__, :connection_release, make_ref()}

    :ok =
      SystemsRuntime.Telemetry.attach(
        handler,
        [:salix_store, :repo, :query],
        fn _, _, meta, owner ->
          if Process.get(:connection_release_barrier) == true and
               String.contains?(meta.query, "FROM \"compute_provider_bindings\"") do
            Process.delete(:connection_release_barrier)
            send(owner, {:connection_owner_nominated, self()})

            SystemsClock.vreceive do
              :continue_connection -> :ok
            after
              5_000 -> raise "connection barrier timed out"
            end
          end
        end,
        self()
      )

    on_exit(fn -> SystemsRuntime.Telemetry.detach(handler) end)

    task =
      Task.async(fn ->
        Process.put(:connection_release_barrier, true)

        SalixStore.ComputeGroupStation.with_connection(station.id, station.generation, fn ->
          :connected
        end)
      end)

    settle_receive({:connection_owner_nominated, caller})

    assert {:ok, %{status: "released"}} =
             Compute.observe_allocation(
               allocation.id,
               allocation.revision,
               allocation.generation,
               "released",
               "succeeded"
             )

    send(caller, :continue_connection)
    assert {:error, :managed_provider_changed} = settled_await(task)
  end

  test "external IM computer choice reads same-thread history and Router replies from the Router session",
       %{scope: scope} do
    alias SalixAgent.InternalSession
    alias SalixAgent.InternalSessionStore.PG

    {mbp, _} = physical(scope, "mbp", "alice")
    {mini, _} = physical(scope, "mini", "alice")

    session_id = SalixStore.Ids.new_session_id()

    slack_origin = fn msg_id, text, thread_ts ->
      %{
        "provider" => "slack",
        "source_actor_type" => "provider_user",
        "source_message_id" => msg_id,
        "source_text" => text,
        "provider_context" => %{
          "connect_id" => "conn_slack",
          "channel_id" => "C123",
          "channel_type" => "mpim",
          "thread_ts" => thread_ts
        }
      }
    end

    other_thread_origin = slack_origin.("m_other", "在 device-mbp 上跑", "999.0")
    first_origin = slack_origin.("m_1", "帮我跑一下脚本", "100.1")
    reply_origin = slack_origin.("m_2", "随便哪台都行", "100.1")

    state =
      InternalSession.new(scope.agent_id, session_id)
      |> InternalSession.apply_events([
        %{
          "type" => "delivery",
          "from_queue" => true,
          "message_id" => 1,
          "role" => "user",
          "content" => "other thread",
          "source_message_id" => "m_other",
          "trusted_origin" => other_thread_origin
        },
        %{
          "type" => "delivery",
          "from_queue" => true,
          "message_id" => 2,
          "role" => "user",
          "content" => "first request",
          "source_message_id" => "m_1",
          "trusted_origin" => first_origin
        },
        %{
          "type" => "assistant",
          "message_id" => 3,
          "content" => "",
          "tool_calls" => [
            %{
              id: "tc_reply_1",
              name: "end_turn",
              args: %{
                "outcome" => "blocked",
                "reply" => %{
                  "tool" => "im_api.slack.send_message",
                  "params" => %{
                    "channel" => "C123",
                    "thread_ts" => "100.1",
                    "text" => "你现在有两台电脑在线：#{mbp} 和 #{mini}，这次想在哪台跑，还是用云端沙盒？"
                  }
                }
              }
            }
          ]
        }
      ])

    assert {:ok, frozen} = PG.prepare_import(scope.agent_id, state, %{})
    assert {:ok, :ok} = Repo.transaction(fn -> PG.import_session!(frozen) end)

    choice_scope =
      Map.merge(scope, %{
        requester_user_id: "alice",
        computer_choice_session_id: session_id
      })

    assert {:ok, history} =
             Salix.Bindings.AgentConversations.external_choice_messages(
               choice_scope,
               first_origin,
               20
             )

    # Other thread is excluded; newest message is the Router's Slack reply, followed by m_1.
    assert [
             %{"actor_type" => "agent", "external_reply" => true},
             %{"actor_type" => "user", "message_id" => "m_1"}
           ] = history

    # Before the Router asked (simulating a brand-new thread without prior reply), choice is required.
    fresh_origin = slack_origin.("m_fresh", "帮我跑一下脚本", "200.1")

    assert {:error, {:computer_choice_required, computers, "slack"}} =
             SalixIM.ComputerChoice.check(
               Map.put(choice_scope, :computer_choice, fresh_origin),
               %{},
               %{"kind" => "station", "device_id" => mbp}
             )

    assert length(computers) == 2

    # Once the user replies in the same thread after the Router listed both computers,
    # even without repeating a computer name ("随便哪台都行"), the guard does not loop.
    assert :ok =
             SalixIM.ComputerChoice.check(
               Map.put(choice_scope, :computer_choice, reply_origin),
               %{},
               %{"kind" => "station", "device_id" => mbp}
             )
  end

  test "runs_on resolves a station_id to its authorized Connector device_id via StationDeviceLookup",
       %{scope: scope} do
    {device, _run_id} = physical(scope, "station-lookup", "lin")
    station = Base.encode16(:crypto.hash(:sha256, device), case: :lower)

    assert {:ok, %{"kind" => "station", "device_id" => ^device}} =
             Salix.Bindings.AgentConversations.runs_on(scope, %{
               "kind" => "station",
               "device_id" => station
             })

    # Cross-group isolation: another group's station_id is never resolved.
    {:ok, other_group} =
      Salix.Control.Groups.create(%{"name" => "Other runtime placement"}, scope.tenant_id)

    other_scope = %{scope | group_id: other_group["group_id"]}

    assert {:error, :device_not_found} =
             Salix.Bindings.AgentConversations.runs_on(other_scope, %{
               "kind" => "station",
               "device_id" => station
             })

    # Offline candidate via station_id surfaces :device_offline (not masked as :device_not_found).
    {offline_dev, offline_run} = physical(scope, "station-offline", "lin")
    offline_station = Base.encode16(:crypto.hash(:sha256, offline_dev), case: :lower)
    {:ok, _} = Registry.mark_disconnected(offline_run)

    assert {:error, :device_offline} =
             Salix.Bindings.AgentConversations.runs_on(scope, %{
               "kind" => "station",
               "device_id" => offline_station
             })

    # Multi-candidate: when the same station_id maps to an offline device and a connected
    # authorized device in the same group, the fallback skips the offline one and resolves
    # the connected device.
    {live_dev, _live_run} = physical(scope, "station-live", "lin")

    :ok =
      StationDeviceLookup.record(
        scope.tenant_id,
        scope.group_id,
        live_dev,
        offline_station,
        "lin"
      )

    assert {:ok, %{"kind" => "station", "device_id" => ^live_dev}} =
             Salix.Bindings.AgentConversations.runs_on(scope, %{
               "kind" => "station",
               "device_id" => offline_station
             })

    # Unauthorized / non-station device mapped to a station_id is refused by full device checks.
    unauth_dev = "device-unauth-" <> scope.group_id
    unauth_station = Base.encode16(:crypto.hash(:sha256, unauth_dev), case: :lower)

    {:ok, _, _} =
      Registry.connect(
        to_string(node()),
        %{
          "tenant_id" => scope.tenant_id,
          "group_id" => scope.group_id,
          "device_id" => unauth_dev,
          "connector_id" => "connector-" <> unauth_dev,
          "owner_user_id" => "lin",
          "station_id" => unauth_station,
          "capabilities" => %{}
        },
        transport_id: "transport-unauth-" <> SystemsRuntime.Proc.uuid()
      )

    :ok =
      StationDeviceLookup.record(
        scope.tenant_id,
        scope.group_id,
        unauth_dev,
        unauth_station,
        "lin"
      )

    assert {:error, {:device_needs_station, _}} =
             Salix.Bindings.AgentConversations.runs_on(scope, %{
               "kind" => "station",
               "device_id" => unauth_station
             })
  end

  # An enabled subscription account, which a sandbox's station is lent.
  defp lend(scope, id, source) do
    {:ok, _account} =
      SalixAgent.SubscriptionStore.create(scope.tenant_id, %{
        "id" => id,
        "credential" => "subscription",
        "source" => source,
        "status" => "ok",
        "disabled" => false
      })
  end

  defp physical(scope, id, owner, models \\ %{"codex" => ["codex-default"]}) do
    transport = "transport-" <> id <> "-" <> SystemsRuntime.Proc.uuid()
    device = "device-" <> id <> "-" <> scope.group_id
    station = Base.encode16(:crypto.hash(:sha256, device), case: :lower)

    {:ok, _, record} =
      Registry.connect(
        to_string(node()),
        %{
          "tenant_id" => scope.tenant_id,
          "group_id" => scope.group_id,
          "device_id" => device,
          "connector_id" => "connector-" <> device,
          "owner_user_id" => owner,
          "station_id" => station,
          "capabilities" => %{"tasks" => 2, "task_models" => models}
        },
        transport_id: transport
      )

    :ok = StationDeviceLookup.record(scope.tenant_id, scope.group_id, device, station, owner)
    {device, record["connector_run_id"]}
  end

  defp host(scope, id, opts \\ []) do
    id = id <> "-" <> scope.group_id

    {:ok, registration} =
      SalixStore.AgentVMMFixtures.registration(%{
        id: id,
        tenant_id: scope.tenant_id,
        group_id: scope.group_id,
        device_id: "device-" <> id,
        credential: String.duplicate("e", 32)
      })

    {:ok, pool} = Compute.ensure_managed_default_pool(scope.tenant_id, "agent_vmm")

    {:ok, environment} =
      Compute.create_environment(%{
        id: "env-" <> id,
        tenant_id: scope.tenant_id,
        owner_type: "project",
        owner_id: "project-" <> id,
        pool_id: pool.id
      })

    {:ok, binding} =
      Compute.create_provider_binding(%{
        id: "binding-" <> id,
        pool_id: pool.id,
        environment_id: environment.id,
        provider: "agent_vmm",
        provider_ref: id
      })

    Repo.update_all(from(r in AgentVMM.Registration, where: r.id == ^id),
      set: [status: "ready", desired_enabled: true]
    )

    if Keyword.get(opts, :prepare, true) do
      assert {:ok, :ok} =
               AgentVMM.observe_registration(id, "test", %{
                 "connectionEpoch" => "1",
                 "inventoryWatermark" => 0,
                 "inventory" => []
               })
    else
      Repo.update_all(from(r in AgentVMM.Registration, where: r.id == ^id),
        set: [connected: true]
      )
    end

    {registration, environment, binding}
  end
end
