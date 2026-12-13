defmodule BridgeForTeamsWeb.DashboardAPISwarmLoopsTest do
  @moduledoc """
  The Loops in the Agent Swarm Scheduled view, through the real
  erpc boundary to the in-process Salix: the swarm's Loops and never another
  swarm's; swarm admins pause and end a Loop with an audit entry; a swarm
  member's write is refused with a denied audit.
  """
  use BridgeForTeamsWeb.DashboardCase, async: false

  use SystemsClock.Test,
    scope: ["Elixir.SalixStore", "Elixir.BridgeForTeamsWeb", "Elixir.BridgeForTeams"]

  import Ecto.Query, only: [from: 2]

  alias BridgeForTeams.{Memberships, Observability, Projects}
  alias BridgeForTeams.Salix.Reconciler
  alias BridgeForTeams.Schema.Project

  defmodule UnavailableClient do
    use BridgeForTeams.TestSupport.CanonicalAgentClient
    @moduledoc false
    def list_loops_for_owners(_agent_ids, _group_id), do: {:error, :unavailable}
    def list_schedules_for_owners(_agent_ids, _group_id), do: {:ok, []}
  end

  setup %{conn: conn} do
    %{conn: conn, user: user, org: org} = register_and_log_in_user(%{conn: conn})
    {:ok, project} = Projects.create_project(org.id, %{"name" => "Acme", "slug" => "acme"})
    drain_all()
    {:ok, agent} = create_agent(project, "watcher")
    project = BridgeForTeams.Repo.get!(Project, project.id)

    ids = %{
      own: SalixStore.Ids.new_loop_id(),
      task: SalixStore.Ids.new_loop_id(),
      foreign: SalixStore.Ids.new_loop_id()
    }

    on_exit(fn ->
      SalixStore.Repo.delete_all(from(r in SalixStore.Loops.Row, where: r.id in ^Map.values(ids)))
    end)

    {:ok, _} =
      SalixStore.Loops.create(
        loop(ids.own, project.salix_group_id, agent.salix_agent_id, %{
          "name" => "Inbox digest",
          "trigger" => %{"every_minutes" => 60},
          "max_runs" => 10,
          "run_count" => 3,
          "created_at" => 1_700_000_000_000
        })
      )

    # A Loop Task of the swarm's group, run by a Worker that is no BFT agent.
    {:ok, _} =
      SalixStore.Loops.create(
        loop(ids.task, project.salix_group_id, "agt1_task_worker", %{
          "task_conversation_id" => "cnv1_loop_task",
          "trigger" => %{"events" => "each new pull request comment"},
          "status" => "pending",
          "ifc" => %{},
          "created_at" => 1_700_000_100_000
        })
      )

    {:ok, _} =
      SalixStore.Loops.create(loop(ids.foreign, "grp_someone_else", "agt1_someone_else"))

    %{conn: conn, user: user, org: org, project: project, agent: agent, ids: ids}
  end

  test "lists the swarm's Loops with its schedules and never another swarm's", %{
    conn: conn,
    org: org,
    project: project,
    agent: agent,
    ids: ids
  } do
    data = conn |> get(swarm_path(org, project, "/schedules")) |> json_response(200) |> data()
    assert %{"status" => "ok", "loops_status" => "ok", "project" => %{"role" => "admin"}} = data
    loops = loops(data)
    assert Enum.sort(Enum.map(loops, & &1["id"])) == Enum.sort([ids.task, ids.own])

    assert %{
             "type" => "loop",
             "source" => "loop",
             "prompt" => "Inbox digest",
             "target" => "agent",
             "agent_name" => "watcher",
             "href" => agent_href,
             "recurrence" => "Every hour",
             "status" => "active",
             "run_count" => 3,
             "max_runs" => 10,
             # Asked for in a chat that was not recorded.
             "kind" => "unknown",
             "creator" => %{"kind" => "comma"},
             "actions" => ["pause", "end"]
           } = Enum.find(loops, &(&1["id"] == ids.own))

    assert agent_href == "/orgs/#{org.slug}/projects/#{project.id}/agents/#{agent.id}"

    assert %{
             "target" => "task",
             "kind" => "enterprise",
             "href" => task_href,
             "recurrence" => "each new pull request comment",
             "status" => "pending",
             "creator" => nil,
             "actions" => ["end"]
           } = Enum.find(loops, &(&1["id"] == ids.task))

    assert task_href == "/orgs/#{org.slug}/projects/#{project.id}/tasks/cnv1_loop_task"
  end

  test "a swarm admin pauses and ends a Loop, audited; another swarm's Loop is not found", %{
    conn: conn,
    org: org,
    project: project,
    user: user,
    ids: ids
  } do
    conn |> post(swarm_path(org, project, "/loops/#{ids.own}/pause")) |> json_response(200)
    assert {:ok, %{"status" => "paused", "paused_by" => "user"}} = SalixStore.Loops.get(ids.own)

    assert %{"status" => "paused", "actions" => ["resume", "end"]} =
             conn |> seen(org, project) |> Enum.find(&(&1["id"] == ids.own))

    assert [audit] = Observability.list_audit_logs(org.id, action: "project_loop.paused")
    assert audit.actor_user_id == user.id and audit.resource_id == ids.own

    conn |> post(swarm_path(org, project, "/loops/#{ids.own}/end")) |> json_response(200)

    assert {:ok, %{"status" => "ended", "ended_reason" => "cancelled"}} =
             SalixStore.Loops.get(ids.own)

    assert [_] = Observability.list_audit_logs(org.id, action: "project_loop.ended")

    # An ended Loop stays ended.
    assert %{"error" => %{"code" => "loop_conflict"}} =
             conn
             |> post(swarm_path(org, project, "/loops/#{ids.own}/pause"))
             |> json_response(409)

    assert %{"error" => %{"code" => "loop_not_found"}} =
             conn
             |> post(swarm_path(org, project, "/loops/#{ids.foreign}/end"))
             |> json_response(404)

    assert {:ok, %{"status" => "active"}} = SalixStore.Loops.get(ids.foreign)
  end

  test "a member reads a person's own Loop only as theirs and cannot end one; audited", %{
    org: org,
    project: project,
    ids: ids
  } do
    member = member_conn(org, project)
    seen = seen(member, org, project)

    # Another person's Loop with no recorded chat: whose it is, nothing else.
    own = Enum.find(seen, &(&1["id"] == ids.own))
    assert %{"private" => true, "kind" => "unknown"} = own

    for key <- ~w(prompt recurrence next_run_at last_run_at actions run_count),
        do: refute(Map.has_key?(own, key))

    # A Loop Task shows as its Task does.
    assert %{"private" => false} = Enum.find(seen, &(&1["id"] == ids.task))

    assert %{"error" => %{"code" => "forbidden"}} =
             member
             |> post(swarm_path(org, project, "/loops/#{ids.own}/end"))
             |> json_response(403)

    assert {:ok, %{"status" => "active"}} = SalixStore.Loops.get(ids.own)

    assert [audit] =
             Observability.list_audit_logs(org.id, action: "project_loop.ended", result: "denied")

    assert audit.reason_class == "forbidden"
    assert audit.metadata["surface"] == "loop"
  end

  test "pages past 201 Loops and manages the 202nd Loop", %{
    conn: conn,
    org: org,
    project: project,
    agent: agent
  } do
    extra_ids =
      for n <- 1..202 do
        id = SalixStore.Ids.new_loop_id()

        {:ok, _} =
          SalixStore.Loops.create(
            loop(id, project.salix_group_id, agent.salix_agent_id, %{
              "name" => "Bulk loop #{n}",
              "trigger" => %{"every_minutes" => 60},
              "next_run_at" => 1_900_000_000_000 + n,
              "created_at" => 1_700_000_000_000 + n
            })
          )

        id
      end

    on_exit(fn ->
      SalixStore.Repo.delete_all(from(r in SalixStore.Loops.Row, where: r.id in ^extra_ids))
    end)

    page1 = conn |> get(swarm_path(org, project, "/schedules")) |> json_response(200) |> data()
    assert length(page1["schedules"]) == 200
    assert page1["next_cursor"] == "200"

    page2 =
      conn
      |> get(swarm_path(org, project, "/schedules"), %{"cursor" => "200"})
      |> json_response(200)
      |> data()

    assert page2["next_cursor"] == nil

    seen_ids = Enum.map(page1["schedules"] ++ page2["schedules"], & &1["id"])
    assert Enum.uniq(seen_ids) == seen_ids
    last_id = List.last(extra_ids)
    assert last_id in seen_ids

    # The 202nd Loop can also be paused through the dashboard endpoint.
    conn |> post(swarm_path(org, project, "/loops/#{last_id}/pause")) |> json_response(200)
    assert {:ok, %{"status" => "paused"}} = SalixStore.Loops.get(last_id)
  end

  test "says so when the Loops cannot be read, and keeps the schedules", %{
    conn: conn,
    org: org,
    project: project
  } do
    with_client(UnavailableClient)

    assert %{"status" => "ok", "loops_status" => "unavailable", "schedules" => []} =
             conn |> get(swarm_path(org, project, "/schedules")) |> json_response(200) |> data()
  end

  test "projects active Loops as paused and blocks resume while AI colleague is paused", %{
    conn: conn,
    org: org,
    project: project,
    ids: ids
  } do
    {:ok, paused_project} =
      project
      |> Ecto.Changeset.change(operator_paused_at: SystemsClock.utc_now())
      |> BridgeForTeams.Repo.update()

    paused_loops = seen(conn, org, paused_project)
    own = Enum.find(paused_loops, &(&1["id"] == ids.own))
    task = Enum.find(paused_loops, &(&1["id"] == ids.task))

    assert own["status"] == "paused"
    assert own["next_run_at"] == nil
    assert own["actions"] == ["end"]
    assert task["status"] == "pending"
    assert task["actions"] == ["end"]

    # Resuming a Loop is rejected with 409 operator_paused while colleague is paused, and audited.
    assert %{"error" => %{"code" => "operator_paused"}} =
             conn
             |> post(swarm_path(org, paused_project, "/loops/#{ids.own}/resume"))
             |> json_response(409)

    assert [attempt] =
             Observability.list_audit_logs(org.id,
               action: "project_loop.resumed",
               result: "failed"
             )

    assert attempt.reason_class == "operator_paused"
    assert attempt.resource_id == ids.own

    # Unknown / foreign Loop still returns 404 (not 409) while colleague is paused.
    assert %{"error" => %{"code" => "loop_not_found"}} =
             conn
             |> post(swarm_path(org, paused_project, "/loops/#{ids.foreign}/resume"))
             |> json_response(404)

    # Pausing a Loop directly still works while colleague is paused, and a user-paused
    # Loop also exposes only ["end"] (never "resume") while the colleague is paused.
    conn |> post(swarm_path(org, paused_project, "/loops/#{ids.own}/pause")) |> json_response(200)
    assert {:ok, %{"status" => "paused", "paused_by" => "user"}} = SalixStore.Loops.get(ids.own)

    user_paused_own =
      seen(conn, org, paused_project) |> Enum.find(&(&1["id"] == ids.own))

    assert user_paused_own["status"] == "paused"
    assert user_paused_own["actions"] == ["end"]

    # Clearing operator_paused_at restores ["resume", "end"] and allows resuming again.
    {:ok, resumed_project} =
      paused_project
      |> Ecto.Changeset.change(operator_paused_at: nil)
      |> BridgeForTeams.Repo.update()

    assert %{"status" => "paused", "actions" => ["resume", "end"]} =
             seen(conn, org, resumed_project) |> Enum.find(&(&1["id"] == ids.own))

    conn
    |> post(swarm_path(org, resumed_project, "/loops/#{ids.own}/resume"))
    |> json_response(200)

    assert {:ok, %{"status" => "active"}} = SalixStore.Loops.get(ids.own)

    resumed_own = seen(conn, org, resumed_project) |> Enum.find(&(&1["id"] == ids.own))
    assert resumed_own["status"] == "active"
    assert resumed_own["actions"] == ["pause", "end"]
  end

  defp seen(conn, org, project),
    do:
      conn
      |> get(swarm_path(org, project, "/schedules"))
      |> json_response(200)
      |> data()
      |> loops()

  defp loops(%{"schedules" => rows}), do: Enum.filter(rows, &(&1["type"] == "loop"))

  defp loop(id, group_id, agent_id, overrides \\ %{}) do
    Map.merge(
      %{
        "id" => id,
        "tenant_id" => "ten_loops_test",
        "group_id" => group_id,
        "agent_id" => agent_id,
        "session_id" => "ses_loops_test",
        "elf_sha256" => "deadbeef",
        "elf_path" => "/loops/main.elf",
        "config" => %{},
        "ifc" => %{"creator" => "comma_user|u1"},
        "created_at" => 1_600_000_000_000
      },
      overrides
    )
  end

  defp swarm_path(org, project, rest),
    do: "/dashboard/api/v1/orgs/#{org.slug}/projects/#{project.id}#{rest}"

  defp data(%{"data" => data}), do: data

  defp member_conn(org, project) do
    member = user_fixture()
    {:ok, _} = Memberships.put_org_member(org.id, member.id, "member")
    {:ok, _} = Memberships.put_project_member(project.id, member.id, "user")
    log_in_user(build_conn(), member)
  end

  defp create_agent(project, name) do
    with {:ok, agent} <-
           BridgeForTeams.TestSupport.LegacyWorker.create(project.id, %{
             "name" => name,
             "role" => "worker"
           }) do
      drain_all()
      BridgeForTeams.Agents.get_agent(agent.id)
    end
  end

  defp with_client(client) do
    previous = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)
    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, client)

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, previous),
        else: SystemsRuntime.delete_env(:bridge_for_teams_core, :salix_client)
    end)
  end

  defp drain_all do
    case Reconciler.drain_once() do
      {:ok, 0} -> :ok
      {:ok, _} -> drain_all()
    end
  end
end
