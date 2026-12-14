defmodule BridgeForTeams.TriageTest do
  use BridgeForTeams.DataCase, async: false

  alias BridgeForTeams.{Agents, Orgs, Projects, Triage}

  setup do
    SalixAgent.TestSupport.configure_platform_models!()
    {:ok, org} = Orgs.create_org(%{name: "Acme", slug: "acme-triage-#{unique()}"})

    {:ok, project} =
      BridgeForTeams.TestSupport.CanonicalAgentClient.create_provisioned_project(org.id, %{
        "name" => "Bridge",
        "slug" => "bridge-#{unique()}"
      })

    router = Enum.find(Agents.list_agents(project.id), &(&1.role == "router"))
    %{org: org, project: project, router: router}
  end

  test "router_agents/1 lists provisioned router agents for the org", %{
    org: org,
    project: project,
    router: router
  } do
    assert {:ok, [row]} = Triage.router_agents(org)
    assert row.agent_id == router.id
    assert row.salix_agent_id == router.salix_agent_id
    assert row.project_id == project.id
    assert row.group_id == project.salix_group_id
  end

  test "router_agents_for_project/2 scopes to one active standard project in the org", %{
    org: org,
    project: project,
    router: router
  } do
    assert {:ok, [row]} = Triage.router_agents_for_project(org, project)
    assert row.agent_id == router.id

    {:ok, other_org} = Orgs.create_org(%{name: "Other", slug: "other-triage-#{unique()}"})
    assert {:error, :project_not_found} = Triage.router_agents_for_project(other_org, project)
  end

  test "fetch_router_agent/3 resolves an active provisioned router and rejects foreign orgs", %{
    org: org,
    project: project,
    router: router
  } do
    assert {:ok, row} = Triage.fetch_router_agent(org, router.id, project)
    assert row.agent_id == router.id
    assert {:ok, row2} = Triage.fetch_router_agent(org, router.id)
    assert row2.agent_id == router.id

    {:ok, other_org} = Orgs.create_org(%{name: "Other2", slug: "other2-triage-#{unique()}"})
    assert {:error, :not_found} = Triage.fetch_router_agent(other_org, router.id)
  end

  test "archived projects are excluded from router_agents_for_project/2 and fetch_router_agent/3",
       %{org: org, project: project, router: router} do
    {:ok, archived} = Projects.archive_project(project)
    assert {:ok, []} = Triage.router_agents_for_project(org, archived)
    assert {:error, :not_found} = Triage.fetch_router_agent(org, router.id, archived)
  end

  defp unique, do: SystemsRuntime.Proc.unique_integer([:positive])
end
