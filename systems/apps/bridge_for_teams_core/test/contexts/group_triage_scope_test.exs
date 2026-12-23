defmodule BridgeForTeams.GroupTriageScopeTest do
  use BridgeForTeams.DataCase, async: false

  alias BridgeForTeams.{Orgs, Repo, Triage}
  alias BridgeForTeams.Schema.{Agent, Project}
  alias SalixStore.{AgentPGStore, CasRecord, Head, Keys, S3}

  setup do
    S3.Fake.reset()
    :ok
  end

  defmodule TestSM do
    @moduledoc false
    def init(_id), do: %{}
    def hot(_state), do: %{}
  end

  test "resolves active org, project, and active Salix router agent and fails closed otherwise" do
    suffix = SystemsRuntime.Proc.unique_integer([:positive])
    group_id = "grp_scope_#{suffix}"
    router_salix_id = "agt_router_#{suffix}"
    worker_salix_id = "agt_worker_#{suffix}"

    {:ok, org} =
      Orgs.create_org(%{
        name: "Scope Org #{suffix}",
        slug: "scope-org-#{suffix}"
      })

    tenant_id = org.salix_tenant_id

    {:ok, project} =
      %Project{}
      |> Project.changeset(%{
        org_id: org.id,
        name: "Support Swarm",
        slug: "support-swarm-#{suffix}",
        salix_group_id: group_id
      })
      |> Repo.insert()

    {:ok, router} =
      %Agent{}
      |> Agent.changeset(%{
        project_id: project.id,
        salix_agent_id: router_salix_id,
        role: "router"
      })
      |> Repo.insert()

    {:ok, _worker} =
      %Agent{}
      |> Agent.changeset(%{
        project_id: project.id,
        salix_agent_id: worker_salix_id,
        role: "worker"
      })
      |> Repo.insert()

    # Missing Salix agent record fails closed.
    assert :none == Triage.resolve_scope(tenant_id, group_id, router_salix_id)

    # Active Salix router record resolves cleanly.
    seed_salix_agent!(router_salix_id, tenant_id, group_id, nil)

    assert {:ok, %{project_id: project_id, agent_id: agent_id}} =
             Triage.resolve_scope(tenant_id, group_id, router_salix_id)

    assert project_id == project.id
    assert agent_id == router.id

    # Wrong tenant, worker role, or missing group fail closed.
    assert :none == Triage.resolve_scope("tnt_other", group_id, router_salix_id)
    assert :none == Triage.resolve_scope(tenant_id, group_id, worker_salix_id)
    assert :none == Triage.resolve_scope(tenant_id, "grp_missing", router_salix_id)

    # Archived Salix router fails closed even while BFT project is active.
    archive_salix_agent!(router_salix_id, tenant_id, group_id)
    assert :none == Triage.resolve_scope(tenant_id, group_id, router_salix_id)

    # Restore active Salix router, then archive project -> fails closed.
    unarchive_salix_agent!(router_salix_id, tenant_id, group_id)
    assert {:ok, _} = Triage.resolve_scope(tenant_id, group_id, router_salix_id)

    {:ok, _archived} =
      project
      |> Ecto.Changeset.change(archived_at: SystemsClock.utc_now())
      |> Repo.update()

    assert :none == Triage.resolve_scope(tenant_id, group_id, router_salix_id)

    # Restore project, then deactivate organization -> fails closed.
    {:ok, _restored} =
      project
      |> Ecto.Changeset.change(archived_at: nil)
      |> Repo.update()

    {:ok, _inactive_org} =
      org
      |> Ecto.Changeset.change(status: "suspended")
      |> Repo.update()

    assert :none == Triage.resolve_scope(tenant_id, group_id, router_salix_id)
  end

  test "resolve_workspace_knowledge_scope allows active standard router and rejects operator or paused projects" do
    suffix = SystemsRuntime.Proc.unique_integer([:positive])
    group_id = "grp_wk_#{suffix}"
    router_salix_id = "agt_wk_router_#{suffix}"

    {:ok, org} =
      Orgs.create_org(%{name: "WK Org #{suffix}", slug: "wk-org-#{suffix}"})

    {:ok, project} =
      %Project{}
      |> Project.changeset(%{
        org_id: org.id,
        name: "Standard Swarm",
        slug: "std-swarm-#{suffix}",
        salix_group_id: group_id
      })
      |> Repo.insert()

    {:ok, router} =
      %Agent{}
      |> Agent.changeset(%{
        project_id: project.id,
        salix_agent_id: router_salix_id,
        role: "router"
      })
      |> Repo.insert()

    seed_salix_agent!(router_salix_id, org.salix_tenant_id, group_id, nil)
    seed_ctl_group!(group_id, org.salix_tenant_id, router_salix_id)

    assert {:ok, %{project_id: pid, agent_id: aid}} =
             Triage.resolve_workspace_knowledge_scope(
               org.salix_tenant_id,
               group_id,
               router_salix_id
             )

    assert pid == project.id
    assert aid == router.id

    assert {:ok, %{project_id: ^pid}} =
             Triage.resolve_workspace_knowledge_read_scope(org.salix_tenant_id, group_id)

    # Archived Salix router -> :none for both router and worker read scopes.
    archive_salix_agent!(router_salix_id, org.salix_tenant_id, group_id)

    assert :none ==
             Triage.resolve_workspace_knowledge_scope(
               org.salix_tenant_id,
               group_id,
               router_salix_id
             )

    assert :none == Triage.resolve_workspace_knowledge_read_scope(org.salix_tenant_id, group_id)

    unarchive_salix_agent!(router_salix_id, org.salix_tenant_id, group_id)

    assert {:ok, %{project_id: ^pid}} =
             Triage.resolve_workspace_knowledge_read_scope(org.salix_tenant_id, group_id)

    # Active operator swarm -> :none (resolve_scope/3 remains unaffected).
    role_template = hd(BridgeForTeams.Operators.role_templates())

    {:ok, op_project} =
      project
      |> Ecto.Changeset.change(operator_role_template: role_template, operator_paused_at: nil)
      |> Repo.update()

    assert {:ok, _} = Triage.resolve_scope(org.salix_tenant_id, group_id, router_salix_id)

    assert :none ==
             Triage.resolve_workspace_knowledge_scope(
               org.salix_tenant_id,
               group_id,
               router_salix_id
             )

    assert :none == Triage.resolve_workspace_knowledge_read_scope(org.salix_tenant_id, group_id)

    # Paused operator swarm -> :none.
    {:ok, paused_op} =
      op_project
      |> Ecto.Changeset.change(operator_paused_at: SystemsClock.utc_now())
      |> Repo.update()

    assert :none ==
             Triage.resolve_workspace_knowledge_scope(
               org.salix_tenant_id,
               group_id,
               router_salix_id
             )

    assert :none == Triage.resolve_workspace_knowledge_read_scope(org.salix_tenant_id, group_id)

    # Paused non-operator -> :none.
    {:ok, paused_std} =
      paused_op
      |> Ecto.Changeset.change(operator_role_template: nil)
      |> Repo.update()

    assert :none ==
             Triage.resolve_workspace_knowledge_scope(
               org.salix_tenant_id,
               group_id,
               router_salix_id
             )

    assert :none == Triage.resolve_workspace_knowledge_read_scope(org.salix_tenant_id, group_id)

    # Restore active standard project for storage-error verification.
    {:ok, _active_std} =
      paused_std
      |> Ecto.Changeset.change(operator_paused_at: nil)
      |> Repo.update()

    # BFT Repo storage failure returns {:error, :unavailable}, never :none.
    {:error, :rolled_back} =
      Repo.transaction(fn ->
        assert {:error, %Postgrex.Error{}} = Repo.query("SELECT 1 / 0")

        assert {:error, :unavailable} ==
                 Triage.resolve_workspace_knowledge_scope(
                   org.salix_tenant_id,
                   group_id,
                   router_salix_id
                 )

        assert {:error, :unavailable} ==
                 Triage.resolve_workspace_knowledge_read_scope(org.salix_tenant_id, group_id)

        Repo.rollback(:rolled_back)
      end)

    # SalixStore Repo failure (AgentPGStore.read_config error) returns {:error, :unavailable}.
    {:error, :rolled_back} =
      SalixStore.Repo.transaction(fn ->
        assert {:error, %Postgrex.Error{}} = SalixStore.Repo.query("SELECT 1 / 0")

        assert {:error, :unavailable} ==
                 Triage.resolve_workspace_knowledge_scope(
                   org.salix_tenant_id,
                   group_id,
                   router_salix_id
                 )

        assert {:error, :unavailable} ==
                 Triage.resolve_workspace_knowledge_read_scope(org.salix_tenant_id, group_id)

        SalixStore.Repo.rollback(:rolled_back)
      end)

    # Privacy and CXO projects -> :none.
    for restricted_kind <- ~w(privacy cxo) do
      r_group = "grp_wk_#{restricted_kind}_#{suffix}"
      r_router = "agt_wk_#{restricted_kind}_#{suffix}"

      {:ok, r_proj} =
        %Project{}
        |> Project.changeset(%{
          org_id: org.id,
          name: "Restricted #{restricted_kind}",
          slug: "restricted-#{restricted_kind}-#{suffix}",
          kind: restricted_kind,
          salix_group_id: r_group
        })
        |> Repo.insert()

      {:ok, _} =
        %Agent{}
        |> Agent.changeset(%{
          project_id: r_proj.id,
          salix_agent_id: r_router,
          role: "router"
        })
        |> Repo.insert()

      seed_salix_agent!(r_router, org.salix_tenant_id, r_group, nil)
      seed_ctl_group!(r_group, org.salix_tenant_id, r_router)

      assert :none ==
               Triage.resolve_workspace_knowledge_scope(org.salix_tenant_id, r_group, r_router)

      assert :none ==
               Triage.resolve_workspace_knowledge_read_scope(org.salix_tenant_id, r_group)
    end
  end

  test "resolve_workspace_knowledge_read_scope follows ctl_group active router across router replacements and distinguishes missing vs unavailable" do
    suffix = SystemsRuntime.Proc.unique_integer([:positive])
    group_id = "grp_wk_multi_#{suffix}"
    old_router_salix_id = "agt_wk_old_router_#{suffix}"
    active_router_salix_id = "agt_wk_new_router_#{suffix}"

    {:ok, org} =
      Orgs.create_org(%{name: "Multi Router Org #{suffix}", slug: "multi-router-org-#{suffix}"})

    {:ok, project} =
      %Project{}
      |> Project.changeset(%{
        org_id: org.id,
        name: "Multi Router Swarm",
        slug: "multi-router-swarm-#{suffix}",
        salix_group_id: group_id
      })
      |> Repo.insert()

    # Older router A inserted first, archived in Salix; newer router B active in Salix.
    {:ok, _old_router} =
      %Agent{}
      |> Agent.changeset(%{
        project_id: project.id,
        salix_agent_id: old_router_salix_id,
        role: "router"
      })
      |> Repo.insert()

    {:ok, _active_router} =
      %Agent{}
      |> Agent.changeset(%{
        project_id: project.id,
        salix_agent_id: active_router_salix_id,
        role: "router"
      })
      |> Repo.insert()

    seed_salix_agent!(old_router_salix_id, org.salix_tenant_id, group_id, 1_700_000_000)
    seed_salix_agent!(active_router_salix_id, org.salix_tenant_id, group_id, nil)

    # Missing ctl_group -> :none.
    assert :none == Triage.resolve_workspace_knowledge_read_scope(org.salix_tenant_id, group_id)

    # ctl_group without router_agent_id -> :none.
    seed_ctl_group!(group_id, org.salix_tenant_id, nil)
    assert :none == Triage.resolve_workspace_knowledge_read_scope(org.salix_tenant_id, group_id)

    # ctl_group with wrong tenant_id -> :none.
    seed_ctl_group!(group_id, "tnt_other", active_router_salix_id)
    assert :none == Triage.resolve_workspace_knowledge_read_scope(org.salix_tenant_id, group_id)

    # ctl_group pointing to active router B resolves even though older router A is archived.
    seed_ctl_group!(group_id, org.salix_tenant_id, active_router_salix_id)
    pid = project.id

    assert {:ok, %{project_id: ^pid}} =
             Triage.resolve_workspace_knowledge_read_scope(org.salix_tenant_id, group_id)

    # Also resolves when older router A is completely absent from Salix.
    SalixStore.Repo.query!("DELETE FROM salix_agents WHERE agent_id = $1", [old_router_salix_id])

    assert {:ok, %{project_id: ^pid}} =
             Triage.resolve_workspace_knowledge_read_scope(org.salix_tenant_id, group_id)

    # Transient ctl_group storage read failure returns {:error, :unavailable}, never :none.
    S3.Fake.set_fault({:fail, 503, :get, Keys.ctl_group(group_id)})

    assert {:error, :unavailable} ==
             Triage.resolve_workspace_knowledge_read_scope(org.salix_tenant_id, group_id)

    # Archiving active router B -> :none.
    archive_salix_agent!(active_router_salix_id, org.salix_tenant_id, group_id)
    assert :none == Triage.resolve_workspace_knowledge_read_scope(org.salix_tenant_id, group_id)
  end

  defp seed_ctl_group!(group_id, tenant_id, router_agent_id) do
    record =
      %{"group_id" => group_id, "tenant_id" => tenant_id}
      |> then(&if(router_agent_id, do: Map.put(&1, "router_agent_id", router_agent_id), else: &1))

    {:ok, _} = CasRecord.update(Keys.ctl_group(group_id), fn _ -> record end)
  end

  defp seed_salix_agent!(agent_id, tenant_id, group_id, archived_at) do
    record =
      %{
        "agent_id" => agent_id,
        "tenant_id" => tenant_id,
        "group_id" => group_id,
        "role" => "router",
        "name" => "Router"
      }
      |> then(&if(archived_at, do: Map.put(&1, "archived_at", archived_at), else: &1))

    head = %Head{epoch: 1, owner_node: "test", lease_until: 1234}

    {:ok, :ok} =
      SalixStore.Repo.transaction(fn ->
        AgentPGStore.import_roots!([{agent_id, head, TestSM, %{}, record}])
      end)
  end

  defp archive_salix_agent!(agent_id, tenant_id, group_id) do
    SalixStore.Repo.query!(
      "DELETE FROM salix_agents WHERE agent_id = $1",
      [agent_id]
    )

    seed_salix_agent!(agent_id, tenant_id, group_id, 1_700_000_000)
  end

  defp unarchive_salix_agent!(agent_id, tenant_id, group_id) do
    SalixStore.Repo.query!(
      "DELETE FROM salix_agents WHERE agent_id = $1",
      [agent_id]
    )

    seed_salix_agent!(agent_id, tenant_id, group_id, nil)
  end
end
