defmodule BridgeForTeamsWeb.OperatorBrainTest do
  @moduledoc """
  Swarm admin boundaries for an existing AI colleague's brain and playbooks,
  read-only system skills, unreadable skill fail-closed, and archived refusal.
  """
  use BridgeForTeamsWeb.DashboardCase, async: false

  alias BridgeForTeams.{Memberships, Operators, Projects, Repo}
  alias BridgeForTeams.Salix.{Erpc, Reconciler}
  alias BridgeForTeams.Schema.Project

  defmodule UnreadableSkills do
    @moduledoc false
    for {name, arity} <- Erpc.__info__(:functions), {name, arity} != {:list_agent_skills, 2} do
      args = Macro.generate_arguments(arity, __MODULE__)
      def unquote(name)(unquote_splicing(args)), do: Erpc.unquote(name)(unquote_splicing(args))
    end

    def list_agent_skills(agent_id, tenant_id) do
      with {:ok, %{"skills" => skills} = catalog} <- Erpc.list_agent_skills(agent_id, tenant_id) do
        {:ok, %{catalog | "skills" => Enum.map(skills, &Map.put(&1, "content", nil))}}
      end
    end
  end

  setup %{conn: conn} do
    SalixStore.S3.Fake.reset()
    %{conn: conn, user: owner, org: org} = register_and_log_in_user(%{conn: conn})
    drain_all()

    bystander = user_fixture()
    {:ok, _} = Memberships.put_org_member(org.id, bystander.id, "member")

    %{
      conn: conn,
      owner: owner,
      org: org,
      bystander: bystander,
      bystander_conn: log_in_user(build_conn(), bystander)
    }
  end

  test "only a Swarm admin reads learned docs, and nobody writes retired doc routes", ctx do
    %{conn: conn, org: org, bystander: bystander, bystander_conn: bystander_conn} = ctx
    project = hire!(ctx.owner, org)
    [memory_doc, _people_doc] = Operators.memory_docs()
    rule = "Refunds over 500 need a second review."
    {:ok, _} = Erpc.write_agent_file(router_id(project), memory_doc, rule)

    assert %{
             "brain" => %{
               "status" => "ok",
               "memory" => %{"status" => "ready", "content" => ^rule, "revision" => revision},
               "people" => %{"status" => "pending", "revision" => nil}
             }
           } = badge(conn, org, project)

    {:ok, _} = Memberships.put_project_member(project.id, bystander.id, "user")
    seen = badge(bystander_conn, org, project)
    assert seen["brain"] == %{"status" => "forbidden"}
    refute Jason.encode!(seen) =~ rule

    for doc <- ["memory", "people", "plan"] do
      assert conn
             |> put(api(org, "/projects/#{project.id}/operator/docs/#{doc}"), %{
               "content" => "Changed.",
               "base_revision" => revision
             })
             |> response(404)
    end

    assert {:ok, ^rule} = Erpc.read_agent_file(router_id(project), memory_doc)
  end

  test "Swarm admin edits a playbook; stale base, non-admin, and system skills are refused",
       ctx do
    %{conn: conn, org: org, bystander: bystander, bystander_conn: bystander_conn} = ctx
    project = hire!(ctx.owner, org)

    assert conn
           |> post(skills_path(org, project), %{
             "name" => "Refunds",
             "instructions" => "Ask first."
           })
           |> json_response(201)

    %{"custom" => [%{"id" => id}], "system" => [%{"id" => system_id} | _]} =
      conn |> get(skills_path(org, project)) |> json_response(200) |> data()

    opened = revision(conn, org, project, id)

    assert conn
           |> put(skills_path(org, project, id), edit("Refunds", "Check order first.", opened))
           |> json_response(200)

    assert %{"error" => %{"code" => "skill_changed"}} =
             conn
             |> put(skills_path(org, project, id), edit("Refunds", "Overwrite.", opened))
             |> json_response(409)

    current = revision(conn, org, project, id)
    {:ok, _} = Memberships.put_project_member(project.id, bystander.id, "user")

    assert %{"error" => %{"code" => "forbidden"}} =
             bystander_conn
             |> put(skills_path(org, project, id), edit("Refunds", "x", current))
             |> json_response(403)

    assert %{"error" => %{"code" => "skill_not_found"}} =
             conn
             |> put(skills_path(org, project, system_id), edit("Mine now", "x", current))
             |> json_response(404)

    with_client(UnreadableSkills, fn ->
      assert %{"error" => %{"code" => "runtime_unavailable"}} =
               conn |> get(skills_path(org, project, id)) |> json_response(503)

      assert conn
             |> put(skills_path(org, project, id), edit("Refunds", "Changed.", current))
             |> json_response(503)
    end)
  end

  test "an archived colleague refuses all playbook writes", %{conn: conn, org: org, owner: owner} do
    project = hire!(owner, org)

    assert conn
           |> post(skills_path(org, project), %{"name" => "Refunds", "instructions" => "Ask."})
           |> json_response(201)

    %{"custom" => [%{"id" => id}]} =
      conn |> get(skills_path(org, project)) |> json_response(200) |> data()

    kept = revision(conn, org, project, id)
    {:ok, _} = Projects.archive_project(Repo.get!(Project, project.id))
    drain_all()

    assert conn
           |> post(skills_path(org, project), %{"name" => "New", "instructions" => "x"})
           |> json_response(404)

    assert conn
           |> put(skills_path(org, project, id), edit("Refunds", "Changed.", kept))
           |> json_response(404)

    assert conn |> delete(skills_path(org, project, id)) |> json_response(404)
    assert revision(conn, org, project, id) == kept
  end

  test "after archive, owner and lead read handover without brain while a member gets forbidden",
       %{org: org, owner: owner, bystander: member, bystander_conn: member_conn} do
    lead = user_fixture()
    {:ok, _} = Memberships.put_org_member(org.id, lead.id, "member")

    project =
      BridgeForTeams.TestSupport.OperatorFixture.existing!(org, owner, %{
        "name" => "Leaving colleague",
        "lead_user_id" => lead.id
      })

    drain_all()
    {:ok, _} = Memberships.put_project_member(project.id, member.id, "user")
    {:ok, _} = Projects.archive_project(Repo.get!(Project, project.id))
    drain_all()

    for user <- [owner, lead] do
      seen = badge(log_in_user(build_conn(), user), org, project)
      assert %{"status" => "ok"} = seen["handover"]
      refute Map.has_key?(seen, "brain")
    end

    assert %{"status" => "forbidden"} = badge(member_conn, org, project)["handover"]
  end

  defp api(org, rest), do: "/dashboard/api/v1/orgs/#{org.slug}#{rest}"
  defp data(%{"data" => data}), do: data

  defp skills_path(org, project, id \\ nil),
    do: api(org, "/projects/#{project.id}/skills" <> if(id, do: "/" <> id, else: ""))

  defp edit(name, steps, revision),
    do: %{"name" => name, "instructions" => steps, "base_revision" => revision}

  defp revision(conn, org, project, id) do
    %{"skill" => %{"revision" => revision}} =
      conn |> get(skills_path(org, project, id)) |> json_response(200) |> data()

    revision
  end

  defp with_client(client, fun) do
    previous = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)
    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, client)
    try do: fun.(), after: SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, previous)
  end

  defp hire!(actor, org) do
    project =
      BridgeForTeams.TestSupport.OperatorFixture.existing!(org, actor, %{
        "name" => "Support colleague",
        "role_template" => "customer_support"
      })

    drain_all()
    Repo.get!(Project, project.id)
  end

  defp badge(conn, org, project),
    do:
      conn
      |> get(api(org, "/projects/#{project.id}/operator"))
      |> json_response(200)
      |> data()
      |> Map.fetch!("operator")

  defp router_id(project),
    do:
      Enum.find(Repo.preload(project, :agents, force: true).agents, &(&1.role == "router")).salix_agent_id

  defp drain_all do
    case Reconciler.drain_once() do
      {:ok, 0} -> :ok
      {:ok, _} -> drain_all()
    end
  end
end
