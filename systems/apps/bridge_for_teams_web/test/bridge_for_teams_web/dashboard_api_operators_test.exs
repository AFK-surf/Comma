defmodule BridgeForTeamsWeb.DashboardAPIOperatorsTest do
  @moduledoc """
  Existing AI colleagues through the dashboard API, against the in-process
  Salix: no new one is made and its profile and documents are no longer
  written; the badge reads it; only a Swarm admin pauses it; the real
  reconciler retires its fixed schedules, and archiving leaves none.
  """
  use BridgeForTeamsWeb.DashboardCase, async: false

  require Ecto.Query

  alias BridgeForTeams.{Memberships, Operators, Projects, Repo}
  alias BridgeForTeams.Salix.{Erpc, Reconciler}
  alias BridgeForTeams.Schema.Project

  setup %{conn: conn} do
    prev_group_context = SystemsRuntime.get_env(:salix_agent, :group_context_mod)
    SystemsRuntime.put_env(:salix_agent, :group_context_mod, Salix.Bindings.AgentGroupContext)

    on_exit(fn ->
      if prev_group_context,
        do: SystemsRuntime.put_env(:salix_agent, :group_context_mod, prev_group_context),
        else: SystemsRuntime.delete_env(:salix_agent, :group_context_mod)
    end)

    SalixStore.S3.Fake.reset()
    bind_product_group_port!()
    %{conn: conn, user: owner, org: org} = register_and_log_in_user(%{conn: conn})
    drain_all()

    lead = user_fixture()
    {:ok, _} = Memberships.put_org_member(org.id, lead.id, "member")
    bystander = user_fixture()
    {:ok, _} = Memberships.put_org_member(org.id, bystander.id, "member")

    %{
      conn: conn,
      owner: owner,
      org: org,
      lead: lead,
      lead_conn: log_in_user(build_conn(), lead),
      bystander: bystander,
      bystander_conn: log_in_user(build_conn(), bystander)
    }
  end

  defp api(org, rest), do: "/dashboard/api/v1/orgs/#{org.slug}#{rest}"
  defp data(%{"data" => data}), do: data

  defp drain_all do
    case Reconciler.drain_once() do
      {:ok, 0} -> :ok
      {:ok, _} -> drain_all()
    end
  end

  defp schedule_ids(project) do
    router = Enum.find(Repo.preload(project, :agents).agents, &(&1.role == "router"))
    {:ok, schedules} = Erpc.list_schedules_for_owners([router.salix_agent_id], nil)
    schedules |> Enum.map(& &1["id"]) |> MapSet.new()
  end

  defp hire!(org, actor, params),
    do: BridgeForTeams.TestSupport.OperatorFixture.existing!(org, actor, params)

  defp router(project),
    do: Enum.find(Repo.preload(project, :agents).agents, &(&1.role == "router"))

  # A fixed schedule an earlier release made for the colleague's Router.
  defp legacy_schedule!(project, kind) do
    {:ok, _} =
      Erpc.create_schedule(%{
        "id" => Operators.schedule_id(project, kind),
        "agent_id" => router(project).salix_agent_id,
        "name" => kind,
        "cron" => "0 9 * * *",
        "timezone" => "UTC",
        "prompt" => "Legacy #{kind}."
      })
  end

  test "hire, profile and document writes are closed", ctx do
    %{conn: conn, org: org, owner: owner} = ctx

    assert conn |> get(api(org, "/operators/hire-options")) |> response(404)

    assert conn
           |> post(api(org, "/operators/hire"), %{
             "name" => "Support colleague",
             "role_template" => "customer_support",
             "charter" => "Answer tickets."
           })
           |> response(404)

    %{id: id} = hire!(org, owner, %{"charter" => "Watch the queue."})
    drain_all()

    assert conn
           |> patch(api(org, "/projects/#{id}/operator"), %{"charter" => "Changed."})
           |> response(404)

    assert conn
           |> put(api(org, "/projects/#{id}/operator/docs/plan"), %{
             "content" => "Changed.",
             "base_revision" => nil
           })
           |> response(404)

    assert Repo.get!(Project, id).operator_charter == "Watch the queue."
  end

  test "the retirement row removes an existing colleague's schedules; the badge still reads it",
       ctx do
    %{org: org, owner: owner, lead: lead, lead_conn: lead_conn} = ctx

    project =
      hire!(org, owner, %{"name" => "Support colleague", "lead_user_id" => lead.id})

    drain_all()

    for kind <- ~w(beat digest), do: legacy_schedule!(project, kind)
    assert MapSet.size(schedule_ids(project)) == 2

    :ok = Operators.enqueue_sync(project)
    drain_all()
    assert schedule_ids(project) == MapSet.new()

    assert %{
             "operator" => %{
               "operator" => %{"status" => "active", "day1_started" => false},
               "lead" => %{"email" => lead_email}
             }
           } =
             lead_conn
             |> get(api(org, "/projects/#{project.id}/operator"))
             |> json_response(200)
             |> data()

    assert lead_email == lead.email
  end

  test "archiving is blocked only by schedules people made, and retires the colleague's own",
       ctx do
    %{org: org, owner: owner, conn: conn} = ctx
    project = hire!(org, owner, %{"name" => "Archive own"})
    drain_all()
    legacy_schedule!(project, "beat")

    {:ok, _} =
      Erpc.create_schedule(%{
        "id" => "sch1_0000000000000000777",
        "agent_id" => router(project).salix_agent_id,
        "name" => "Mine",
        "cron" => "0 9 * * *",
        "timezone" => "UTC",
        "prompt" => "Check the queue."
      })

    assert %{"error" => %{"code" => "archive_blocked"}} =
             conn |> post(api(org, "/projects/#{project.id}/archive")) |> json_response(409)

    :ok = Erpc.delete_schedule("sch1_0000000000000000777")

    conn |> post(api(org, "/projects/#{project.id}/archive")) |> json_response(200)
    drain_all()
    assert MapSet.size(schedule_ids(project)) == 0
  end

  test "archiving a Swarm with a stale plain struct retires its colleague's schedules", ctx do
    %{org: org, owner: owner} = ctx

    {:ok, stale_plain} =
      Projects.create_project(org.id, %{"name" => "Review"}, creator_user_id: owner.id)

    drain_all()

    operator =
      stale_plain
      |> Ecto.Changeset.change()
      |> Project.put_operator(%{
        "operator_role_template" => "custom",
        "operator_charter" => "Review tickets.",
        "operator_lead_user_id" => owner.id
      })
      |> Repo.update!()

    for kind <- ~w(beat digest), do: legacy_schedule!(operator, kind)
    assert MapSet.size(schedule_ids(operator)) == 2

    assert is_nil(stale_plain.operator_role_template)
    assert {:ok, _} = Projects.archive_project(stale_plain)
    drain_all()
    assert schedule_ids(operator) == MapSet.new()
  end

  test "a CLI session reads the badge and pauses an existing colleague", ctx do
    %{owner: owner, org: org} = ctx
    %{id: id} = hire!(org, owner, %{"name" => "Bot", "role_template" => "custom"})
    drain_all()

    {:ok, %{token: token, session: session}} =
      BridgeForTeams.Auth.Sessions.create(owner, device: "bft-cli")

    {:ok, _} = BridgeForTeams.CLI.Login.grant_cli_session_orgs(session, [org.id], owner.id)

    cli =
      build_conn()
      |> put_req_header("accept", "application/json")
      |> put_req_header("authorization", "Bearer #{token}")

    assert %{"operator" => %{"operator" => %{"status" => "active"}}} =
             cli |> get(api(org, "/projects/#{id}/operator")) |> json_response(200) |> data()

    assert %{"paused" => true} =
             cli
             |> post(api(org, "/projects/#{id}/operator/pause"), %{"paused" => true})
             |> json_response(200)
             |> data()

    assert %Project{operator_paused_at: %DateTime{}} = Repo.get!(Project, id)
  end

  test "bad input is 422 and only a Swarm admin pauses it", ctx do
    %{conn: conn, org: org, owner: owner, bystander: bystander, bystander_conn: bystander_conn} =
      ctx

    %{id: id} = hire!(org, owner, %{"name" => "Bot", "role_template" => "custom"})
    drain_all()

    assert %{"error" => %{"code" => "invalid_operator"}} =
             conn
             |> post(api(org, "/projects/#{id}/operator/pause"), %{"paused" => "yes"})
             |> json_response(422)

    # Not granted: the Swarm is not visible.
    assert %{"error" => %{"code" => "project_not_found"}} =
             bystander_conn
             |> post(api(org, "/projects/#{id}/operator/pause"), %{"paused" => true})
             |> json_response(404)

    {:ok, _} = Memberships.put_project_member(id, bystander.id, "user")

    assert %{"error" => %{"code" => "forbidden"}} =
             bystander_conn
             |> post(api(org, "/projects/#{id}/operator/pause"), %{"paused" => true})
             |> json_response(403)

    assert is_nil(Repo.get!(Project, id).operator_paused_at)
  end

  test "an Operator's pause and resume touch no Loop", ctx do
    plain = hire!(ctx.org, ctx.owner, %{"name" => "Loops"})
    drain_all()
    project = Repo.get!(Project, plain.id)
    agent_id = router(project).salix_agent_id

    [running, mine] =
      for _n <- 1..2 do
        loop_id = SalixStore.Ids.new_loop_id()

        {:ok, _} =
          SalixStore.Loops.create(%{
            "id" => loop_id,
            "tenant_id" => ctx.org.salix_tenant_id,
            "group_id" => project.salix_group_id,
            "agent_id" => agent_id,
            "session_id" => "ses_review",
            "elf_sha256" => "deadbeef",
            "elf_path" => "/loops/main.elf",
            "trigger" => %{"every_minutes" => 60},
            "config" => %{},
            "created_at" => 1_700_000_000_000
          })

        loop_id
      end

    try do
      assert :ok =
               BridgeForTeams.Loops.manage_project_loop(project, mine, :pause,
                 actor_user_id: ctx.owner.id
               )

      {:ok, before} = SalixStore.Loops.get(running)

      assert {:ok, _} = Operators.set_paused(ctx.org, project, ctx.owner, true)
      assert {:ok, %{"status" => "paused", "paused_by" => "user"}} = SalixStore.Loops.get(mine)
      assert {:ok, %{"status" => status}} = SalixStore.Loops.get(running)
      assert status == before["status"]

      assert {:ok, _} =
               Operators.set_paused(ctx.org, Repo.get!(Project, plain.id), ctx.owner, false)

      assert {:ok, %{"status" => "paused", "paused_by" => "user"}} = SalixStore.Loops.get(mine)
      assert {:ok, %{"status" => ^status}} = SalixStore.Loops.get(running)
    after
      for id <- [running, mine],
          do: SalixStore.Repo.delete_all(SalixStore.Loops.Row |> Ecto.Query.where(id: ^id))
    end
  end
end
