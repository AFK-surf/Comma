defmodule BridgeForTeams.PresetReflectionLoopsRestoreTest do
  use BridgeForTeams.DataCase, async: false

  alias BridgeForTeams.{Observability, Orgs, PresetReflectionLoops}

  defmodule ScriptedCoordinatorClient do
    @state_key {__MODULE__, :state}

    def start(initial \\ %{}) do
      state =
        initial
        |> Map.put_new(:groups, %{})
        |> Map.put_new(:status_result, {:ok, %{"supported" => true, "live_cadences" => []}})
        |> Map.put_new(:coord_results, [])
        |> Map.put_new(:coord_calls, [])
        |> Map.put_new(:status_calls, [])

      {:ok, agent} = Agent.start_link(fn -> state end)
      SystemsRuntime.PersistentTerm.put(@state_key, agent)
      agent
    end

    def stop(agent) do
      SystemsRuntime.PersistentTerm.erase(@state_key)
      if Process.alive?(agent), do: Agent.stop(agent)
    end

    def agent!, do: SystemsRuntime.PersistentTerm.get(@state_key)
    def state, do: Agent.get(agent!(), & &1)

    def put_status_result(result),
      do: Agent.update(agent!(), &Map.put(&1, :status_result, result))

    def put_coord_results(results),
      do: Agent.update(agent!(), &Map.put(&1, :coord_results, results))

    def get_group(group_id) do
      case Agent.get(agent!(), &Map.get(&1.groups, group_id)) do
        nil -> {:error, :not_found}
        router -> {:ok, %{"group_id" => group_id, "router_agent_id" => router}}
      end
    end

    def preset_reflection_status(group_id, cadences, opts \\ []) do
      Agent.get_and_update(agent!(), fn state ->
        {state.status_result,
         Map.update!(state, :status_calls, &[{group_id, cadences, opts} | &1])}
      end)
    end

    def coordinate_preset_reflection_loop(attrs) do
      Agent.get_and_update(agent!(), fn state ->
        state = Map.update!(state, :coord_calls, &[attrs | &1])

        case state.coord_results do
          [reply | rest] -> {reply, Map.put(state, :coord_results, rest)}
          [] -> {{:error, :unexpected_call}, state}
        end
      end)
    end
  end

  defmodule OldSalixNodeClient do
    @moduledoc false
    def get_group(group_id),
      do: {:ok, %{"group_id" => group_id, "router_agent_id" => "agt_router_1"}}

    # Simulates an older Salix node that does not export preset_reflection_status
    # or coordinate_preset_reflection_loop (ERPC.unknown_before_release -> :unavailable).
    def preset_reflection_status(_group_id, _cadences, _opts \\ []), do: {:error, :unavailable}
    def coordinate_preset_reflection_loop(_attrs), do: {:error, :unavailable}
  end

  setup do
    {:ok, org} =
      Orgs.create_org(%{
        name: "Restore Org",
        slug: "restore-org-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      })

    {:ok, project} = BridgeForTeams.Projects.create_project(org.id, %{name: "Ops Swarm"})

    {:ok, project} =
      project
      |> Ecto.Changeset.change(salix_group_id: "grp_restore_#{project.id}")
      |> BridgeForTeams.Repo.update()

    prev_client = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)

    prev_worker =
      SystemsRuntime.get_env(:bridge_for_teams_core, BridgeForTeams.ProactiveReflection.Worker)

    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, ScriptedCoordinatorClient)

    SystemsRuntime.put_env(
      :bridge_for_teams_core,
      BridgeForTeams.ProactiveReflection.Worker,
      enabled: true
    )

    agent =
      ScriptedCoordinatorClient.start(%{
        groups: %{project.salix_group_id => "agt_router_1"}
      })

    on_exit(fn ->
      ScriptedCoordinatorClient.stop(agent)

      if prev_client,
        do: SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, prev_client),
        else: SystemsRuntime.delete_env(:bridge_for_teams_core, :salix_client)

      if prev_worker,
        do:
          SystemsRuntime.put_env(
            :bridge_for_teams_core,
            BridgeForTeams.ProactiveReflection.Worker,
            prev_worker
          ),
        else:
          SystemsRuntime.delete_env(
            :bridge_for_teams_core,
            BridgeForTeams.ProactiveReflection.Worker
          )
    end)

    %{org: org, project: project}
  end

  test "delegates restore to coordinator, audits success, and forwards :already_exists / :in_progress",
       %{org: org, project: project} do
    group = project.salix_group_id

    ScriptedCoordinatorClient.put_coord_results([
      {:ok,
       %{
         "status" => "installed",
         "conversation_id" => "cnv_restored_1",
         "client_request_id" => "cft-preset-loop-2h:#{group}:r2"
       }},
      {:error, :already_exists},
      {:error, :in_progress}
    ])

    assert {:ok, %{"status" => "ok", "preset_key" => "2h", "conversation_id" => "cnv_restored_1"}} =
             PresetReflectionLoops.restore_preset(org, project, "2h")

    assert [audit] =
             Observability.list_audit_logs(org.id,
               action: "project_loop.preset_restored",
               result: "ok"
             )

    assert audit.metadata["client_request_id"] == "cft-preset-loop-2h:#{group}:r2"

    assert {:error, :already_exists} = PresetReflectionLoops.restore_preset(org, project, "2h")
    assert {:error, :in_progress} = PresetReflectionLoops.restore_preset(org, project, "2h")

    calls = ScriptedCoordinatorClient.state().coord_calls
    assert length(calls) == 3
    assert Enum.all?(calls, &(&1["mode"] == "restore" and &1["cadence"] == "2h"))
  end

  test "concurrent double-click surfaces one ok and one :already_exists from coordinator", %{
    org: org,
    project: project
  } do
    group = project.salix_group_id

    ScriptedCoordinatorClient.put_coord_results([
      {:ok,
       %{
         "status" => "installed",
         "conversation_id" => "cnv_concurrent_1",
         "client_request_id" => "cft-preset-loop-2h:#{group}:r1"
       }},
      {:error, :already_exists}
    ])

    tasks =
      for _ <- 1..2 do
        Task.async(fn -> PresetReflectionLoops.restore_preset(org, project, "2h") end)
      end

    results = Enum.map(tasks, &Task.await(&1, :infinity))
    assert Enum.count(results, &match?({:ok, %{"status" => "ok"}}, &1)) == 1
    assert Enum.count(results, &(&1 == {:error, :already_exists})) == 1
  end

  test "refuses when disabled, billing blocked, or quota full, and audits failed attempts",
       %{org: org, project: project} do
    # 1. Globally disabled
    SystemsRuntime.put_env(
      :bridge_for_teams_core,
      BridgeForTeams.ProactiveReflection.Worker,
      enabled: false
    )

    assert {:error, :preset_disabled} = PresetReflectionLoops.restore_preset(org, project, "2h")

    # 2. Billing blocked (teams_subscription_required = true without active subscription)
    SystemsRuntime.put_env(
      :bridge_for_teams_core,
      BridgeForTeams.ProactiveReflection.Worker,
      enabled: true
    )

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      "UPDATE billing_accounts SET teams_subscription_required = true WHERE id = $1",
      [org.billing_account_id]
    )

    assert {:error, {:billing_blocked, _}} =
             PresetReflectionLoops.restore_preset(org, project, "2h")

    # 3. Active Loop quota full
    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      "UPDATE billing_accounts SET teams_subscription_required = false WHERE id = $1",
      [org.billing_account_id]
    )

    ScriptedCoordinatorClient.put_coord_results([{:error, :quota}])
    assert {:error, :quota} = PresetReflectionLoops.restore_preset(org, project, "2h")

    failed_audits =
      Observability.list_audit_logs(org.id,
        action: "project_loop.preset_restored",
        result: "failed"
      )

    assert length(failed_audits) == 3
  end

  test "missing_presets forwards timeout option and fails closed on old Salix nodes",
       %{org: org, project: project} do
    assert [%{key: "2h"}] =
             PresetReflectionLoops.missing_presets(org, project, "ok", timeout: 3_000)

    assert [{group_id, ["2h"], [timeout: 3_000]}] = ScriptedCoordinatorClient.state().status_calls
    assert group_id == project.salix_group_id

    # When coordinator reports 2h live, missing_presets is empty.
    ScriptedCoordinatorClient.put_status_result(
      {:ok, %{"supported" => true, "live_cadences" => ["2h"]}}
    )

    assert [] = PresetReflectionLoops.missing_presets(org, project, "ok")

    # Old Salix node hides missing_presets and refuses restore with :unavailable.
    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, OldSalixNodeClient)
    assert [] = PresetReflectionLoops.missing_presets(org, project, "ok", timeout: 3_000)
    assert {:error, :unavailable} = PresetReflectionLoops.restore_preset(org, project, "2h")
  end
end
