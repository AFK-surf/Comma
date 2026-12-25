defmodule BridgeForTeams.LegacyOperatorCompatTest do
  @moduledoc """
  Regression test: a Swarm whose `projects` row still holds legacy Operator
  columns (`operator_role_template`, `operator_paused_at`) is handled identically
  to an ordinary Swarm across triage scope resolution, triage voice, schedule
  resumption, and Loop resumption; retired `"bootstrap_operator"` outbox rows
  are skipped without error.
  """
  use BridgeForTeams.DataCase, async: false

  alias BridgeForTeams.{Loops, Orgs, Repo, Schedules, Triage, TriageDelegation}
  alias BridgeForTeams.Salix.Reconciler
  alias BridgeForTeams.Schema.{Agent, Project, ReconcileOutbox}
  alias SalixStore.{AgentPGStore, Head, Ids, S3}

  defmodule TestSM do
    @moduledoc false
    def init(_id), do: %{}
    def hot(_state), do: %{}
  end

  defmodule ScriptedSalixClient do
    use BridgeForTeams.TestSupport.CanonicalAgentClient

    @moduledoc false
    def list_schedules_for_owners(agent_ids, _group_id) do
      {:ok,
       Enum.map(agent_ids, fn agent_id ->
         %{
           "id" => "sch_#{agent_id}",
           "agent_id" => agent_id,
           "status" => "paused",
           "interval_minutes" => 60,
           "prompt" => "daily check"
         }
       end)}
    end

    def update_schedule(id, changes),
      do: {:ok, Map.merge(%{"id" => id, "status" => "paused"}, changes)}

    def list_loops_for_owners(agent_ids, _group_id) do
      {:ok,
       Enum.map(agent_ids, fn agent_id ->
         %{
           "loop_id" => "lop_#{agent_id}",
           "agent_id" => agent_id,
           "name" => "watcher",
           "status" => "paused",
           "paused_by" => "user"
         }
       end)}
    end

    def resume_loop(_agent_id, loop_id),
      do: {:ok, %{"loop_id" => loop_id, "status" => "active"}}
  end

  setup do
    unless SystemsRuntime.Proc.whereis(Ids), do: start_supervised!(Ids)
    S3.Fake.reset()

    prev_client = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)
    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, ScriptedSalixClient)

    on_exit(fn ->
      if prev_client,
        do: SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, prev_client),
        else: SystemsRuntime.delete_env(:bridge_for_teams_core, :salix_client)
    end)

    :ok
  end

  test "a Swarm with legacy operator columns in Postgres takes the same path as an ordinary Swarm" do
    suffix = SystemsRuntime.Proc.unique_integer([:positive])
    tenant_id = Ids.new_tenant_id()

    {:ok, org} =
      Orgs.create_org(%{
        name: "Compat Org #{suffix}",
        slug: "compat-org-#{suffix}"
      })

    org = Repo.update!(Ecto.Changeset.change(org, salix_tenant_id: tenant_id))

    {plain_project, plain_router} = seed_swarm!(org, tenant_id, "plain-#{suffix}")
    {legacy_project, legacy_router} = seed_swarm!(org, tenant_id, "legacy-#{suffix}")

    # Write legacy columns directly via SQL (Project schema no longer defines them).
    {:ok, legacy_id_bin} = Ecto.UUID.dump(legacy_project.id)

    Repo.query!(
      "UPDATE projects SET operator_role_template = $1, operator_paused_at = $2 WHERE id = $3",
      ["customer_support", SystemsClock.utc_now(), legacy_id_bin]
    )

    legacy_reloaded = Repo.get!(Project, legacy_project.id)
    plain_reloaded = Repo.get!(Project, plain_project.id)

    # 1. Both enter workspace knowledge / triage scope resolution identically.
    assert {:ok, %{project_id: plain_pid, agent_id: plain_aid}} =
             Triage.resolve_workspace_knowledge_scope(
               tenant_id,
               plain_reloaded.salix_group_id,
               plain_router.salix_agent_id
             )

    assert plain_pid == plain_reloaded.id
    assert plain_aid == plain_router.id

    assert {:ok, %{project_id: legacy_pid, agent_id: legacy_aid}} =
             Triage.resolve_workspace_knowledge_scope(
               tenant_id,
               legacy_reloaded.salix_group_id,
               legacy_router.salix_agent_id
             )

    assert legacy_pid == legacy_reloaded.id
    assert legacy_aid == legacy_router.id

    # 2. Both resolve to :triage voice (never :operator or :paused).
    assert TriageDelegation.triage_voice(plain_reloaded.salix_group_id) == {:ok, :triage}
    assert TriageDelegation.triage_voice(legacy_reloaded.salix_group_id) == {:ok, :triage}

    # 3. Resuming a paused schedule succeeds on both (never refused with :operator_paused).
    assert {:ok, %{"status" => "active"}} =
             Schedules.set_project_schedule_paused(
               plain_reloaded,
               "sch_#{plain_router.salix_agent_id}",
               false
             )

    assert {:ok, %{"status" => "active"}} =
             Schedules.set_project_schedule_paused(
               legacy_reloaded,
               "sch_#{legacy_router.salix_agent_id}",
               false
             )

    # 4. Resuming a paused Loop succeeds on both (never refused with :operator_paused).
    assert :ok =
             Loops.manage_project_loop(
               plain_reloaded,
               "lop_#{plain_router.salix_agent_id}",
               :resume
             )

    assert :ok =
             Loops.manage_project_loop(
               legacy_reloaded,
               "lop_#{legacy_router.salix_agent_id}",
               :resume
             )
  end

  test "reconciler skips retired bootstrap_operator outbox rows cleanly" do
    {:ok, row} =
      Reconciler.enqueue("project", SystemsRuntime.Proc.uuid(), "bootstrap_operator", %{
        "project_id" => SystemsRuntime.Proc.uuid(),
        "mode" => "retire"
      })

    assert {:ok, count} = Reconciler.drain_once()
    assert count >= 1

    settled = Repo.get!(ReconcileOutbox, row.id)
    assert settled.status == "done"
    assert settled.processed_at != nil
  end

  defp seed_swarm!(org, tenant_id, slug) do
    group_id = Ids.new_group_id(tenant_id)
    router_salix_id = Ids.new_agent_id(group_id)

    project =
      %Project{}
      |> Project.changeset(%{
        org_id: org.id,
        name: "Swarm #{slug}",
        slug: slug,
        salix_group_id: group_id
      })
      |> Repo.insert!()

    router =
      %Agent{}
      |> Agent.changeset(%{
        project_id: project.id,
        salix_agent_id: router_salix_id,
        role: "router"
      })
      |> Repo.insert!()

    record = %{
      "agent_id" => router_salix_id,
      "tenant_id" => tenant_id,
      "group_id" => group_id,
      "role" => "router",
      "name" => "Router"
    }

    head = %Head{epoch: 1, owner_node: "test", lease_until: 1234}

    {:ok, :ok} =
      SalixStore.Repo.transaction(fn ->
        AgentPGStore.import_roots!([{router_salix_id, head, TestSM, %{}, record}])
      end)

    {project, router}
  end
end
