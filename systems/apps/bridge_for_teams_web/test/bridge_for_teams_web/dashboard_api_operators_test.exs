defmodule BridgeForTeamsWeb.DashboardAPIOperatorsTest do
  @moduledoc """
  AI colleagues through the dashboard API, against the in-process Salix: a
  hire makes the Swarm, the real reconciler creates its Group and Router and
  then bootstraps its documents and schedules; the badge reads them back; the
  lead confirms it; a member without a Swarm admin role is refused; archiving
  leaves no schedule behind.
  """
  use BridgeForTeamsWeb.DashboardCase, async: false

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

  # The first sync row (not the verify row a change also commits) of a Swarm.
  defp sync_row(project_id, status \\ nil) do
    import Ecto.Query

    from(r in BridgeForTeams.Schema.ReconcileOutbox,
      where:
        r.aggregate_id == ^project_id and r.op == "bootstrap_operator" and
          fragment("COALESCE((?->>'verify')::boolean, false) = false", r.payload),
      order_by: [asc: r.created_at],
      limit: 1
    )
    |> then(&if(status, do: where(&1, [r], r.status == ^status), else: &1))
    |> Repo.one!()
  end

  defp deliveries(project, fired),
    do:
      BridgeForTeamsWeb.ScheduleDeliveries.count(
        Enum.find(Repo.preload(project, :agents).agents, &(&1.role == "router")).salix_agent_id,
        fired
      )

  defp schedule_ids(project) do
    router = Enum.find(Repo.preload(project, :agents).agents, &(&1.role == "router"))
    {:ok, schedules} = Erpc.list_schedules_for_owners([router.salix_agent_id], nil)
    schedules |> Enum.map(& &1["id"]) |> MapSet.new()
  end

  defp hire!(org, actor, params) do
    {:ok, project} = Operators.hire(org, actor, params)
    project
  end

  test "hire, hire-options, and upgrading a plain Swarm are closed", ctx do
    %{conn: conn, org: org, owner: owner} = ctx

    assert conn |> get(api(org, "/operators/hire-options")) |> response(404)

    assert conn
           |> post(api(org, "/operators/hire"), %{
             "name" => "Support colleague",
             "role_template" => "customer_support",
             "charter" => "Answer tickets."
           })
           |> response(404)

    {:ok, plain} =
      Projects.create_project(org.id, %{"name" => "Plain Swarm"}, creator_user_id: owner.id)

    assert %{"error" => %{"code" => "operator_not_found"}} =
             conn
             |> patch(api(org, "/projects/#{plain.id}/operator"), %{
               "role_template" => "custom",
               "charter" => "Upgrade attempt."
             })
             |> json_response(404)

    assert is_nil(Repo.get!(Project, plain.id).operator_role_template)
  end

  test "bootstrap, badge and archive of an existing operator", ctx do
    %{org: org, owner: owner, lead: lead, lead_conn: lead_conn} = ctx

    %{id: id} =
      hire!(org, owner, %{
        "name" => "Support colleague",
        "role_template" => "customer_support",
        "charter" => "Answer tickets. Never promise refunds.",
        "lead_user_id" => lead.id,
        "probation_days" => 7
      })

    drain_all()

    project = Repo.get!(Project, id)
    ids = schedule_ids(project)

    assert ids == MapSet.new(~w(beat digest), &Operators.schedule_id(project, &1))

    assert %{
             "operator" => %{
               "operator" => %{"status" => "active", "day1_started" => false},
               "lead" => %{"email" => lead_email},
               "plan" => %{"status" => "pending"}
             }
           } =
             lead_conn
             |> get(api(org, "/projects/#{id}/operator"))
             |> json_response(200)
             |> data()

    assert lead_email == lead.email

    {:ok, _archived} = Projects.archive_project(Repo.get!(Project, id))
    drain_all()

    assert schedule_ids(project) == MapSet.new()
  end

  test "archiving a Swarm with a stale plain struct retires its Operator schedules", ctx do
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

    assert {:ok, :converged} =
             Operators.bootstrap_from_outbox(%{
               "project_id" => operator.id,
               "mode" => "bootstrap",
               "actor_user_id" => owner.id
             })

    assert schedule_ids(operator) ==
             MapSet.new(~w(beat digest), &Operators.schedule_id(operator, &1))

    assert is_nil(stale_plain.operator_role_template)
    assert {:ok, _} = Projects.archive_project(stale_plain)
    drain_all()
    assert schedule_ids(operator) == MapSet.new()
  end

  test "a CLI session reads the badge and pauses an existing colleague", ctx do
    %{owner: owner, org: org} = ctx

    %{id: id} =
      hire!(org, owner, %{
        "name" => "Bot",
        "role_template" => "custom",
        "charter" => "Watch the queue."
      })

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

  test "bad input is 422 and only a Swarm admin changes or pauses it", ctx do
    %{conn: conn, org: org, owner: owner, bystander: bystander, bystander_conn: bystander_conn} =
      ctx

    %{id: id} =
      hire!(org, owner, %{
        "name" => "Bot",
        "role_template" => "custom",
        "charter" => "Watch the queue."
      })

    # A page opened before the probation was retired may still send a
    # confirmation or a length: refused, and nothing changes.
    for {field, value} <- [{"graduate", true}, {"probation_days", 14}] do
      assert %{"error" => %{"code" => "invalid_operator", "details" => %{"fields" => fields}}} =
               conn
               |> patch(api(org, "/projects/#{id}/operator"), %{field => value})
               |> json_response(422)

      assert Map.keys(fields) == [field]
    end

    # Not granted: the Swarm is not visible.
    assert %{"error" => %{"code" => "project_not_found"}} =
             bystander_conn
             |> patch(api(org, "/projects/#{id}/operator"), %{"charter" => "Mine."})
             |> json_response(404)

    {:ok, _} = Memberships.put_project_member(id, bystander.id, "user")

    assert %{"error" => %{"code" => "forbidden"}} =
             bystander_conn
             |> patch(api(org, "/projects/#{id}/operator"), %{"charter" => "Mine."})
             |> json_response(403)

    assert %{"error" => %{"code" => "forbidden"}} =
             bystander_conn
             |> post(api(org, "/projects/#{id}/operator/pause"), %{"paused" => true})
             |> json_response(403)

    assert Repo.get!(Project, id).operator_charter == "Watch the queue."
    assert is_nil(Repo.get!(Project, id).operator_paused_at)
  end

  defp router_prompt(project) do
    router = Enum.find(Repo.preload(project, :agents, force: true).agents, &(&1.role == "router"))
    org = Repo.get!(BridgeForTeams.Schema.Organization, project.org_id)
    {:ok, record} = Erpc.get_agent(router.salix_agent_id, org.salix_tenant_id)
    record["system_prompt"]
  end

  defp failed_rows do
    import Ecto.Query

    Repo.all(
      from(r in BridgeForTeams.Schema.ReconcileOutbox,
        where: r.status == "failed",
        select: {r.op, r.last_error}
      )
    )
  end

  test "each change reaches the Router's instructions in Salix", ctx do
    %{org: org, owner: owner, lead: lead, lead_conn: lead_conn} = ctx

    %{id: id} =
      hire!(org, owner, %{
        "name" => "Support colleague",
        "role_template" => "customer_support",
        "charter" => "Answer tickets. Never promise refunds.",
        "lead_user_id" => lead.id
      })

    drain_all()
    project = Repo.get!(Project, id)
    assert router_prompt(project) =~ lead.email

    patch_ok = fn body ->
      lead_conn |> patch(api(org, "/projects/#{id}/operator"), body) |> json_response(200)
      drain_all()
    end

    patch_ok.(%{"charter" => "Answer tickets within four hours."})
    assert router_prompt(project) =~ "Answer tickets within four hours."

    new_lead = user_fixture()
    {:ok, _} = Memberships.put_org_member(org.id, new_lead.id, "member")
    patch_ok.(%{"lead_user_id" => new_lead.id})
    assert router_prompt(project) =~ new_lead.email
    refute router_prompt(project) =~ lead.email

    assert failed_rows() == []
  end

  # Regressions from the independent review (Astra, PR #7114 round 1).

  # Day 1 and its plan report fire once each. A replay of the bootstrap
  # row makes the same occurrence again (its time is a stored fact), and its
  # run claim answers the second firing without delivering.
  test "a one-shot that fired is not delivered again when its bootstrap row is replayed",
       ctx do
    %{org: org, owner: owner} = ctx

    %{id: id} =
      hire!(org, owner, %{
        "name" => "Welcome review",
        "role_template" => "custom",
        "charter" => "Review tickets."
      })

    drain_all()
    project = Repo.get!(Project, id)
    # Day 1 starts with its first ready chat connect.
    :ok = BridgeForTeams.Operators.Reachability.connect_ready(project, "feishu")
    drain_all()
    project = Repo.get!(Project, id)
    ids = for kind <- ~w(day1 day1_report), do: Operators.schedule_id(project, kind)

    fired =
      for schedule_id <- ids do
        {:ok, schedule} = Erpc.get_schedule(schedule_id)
        assert {:ok, :fired} = fire(schedule)
        assert {:error, :not_found} = Erpc.get_schedule(schedule_id)
        schedule
      end

    assert deliveries(project, fired) == 2

    row = sync_row(id)

    assert {:ok, :converged} = Operators.bootstrap_from_outbox(row.payload)

    for first <- fired do
      case Erpc.get_schedule(first["id"]) do
        {:ok, again} ->
          assert again["run_at"] == first["run_at"]
          assert {:ok, :already_fired} = fire(again)

        {:error, :not_found} ->
          :ok
      end
    end

    assert deliveries(project, fired) == 2
  end

  # A one-shot occurrence its run claim records as fired is not made again by
  # any later convergence, here a replay after the Router changed its session:
  # correctness does not rest on how each session dedupes a delivery.
  test "a one-shot that fired is not made again after the Router changed its session", ctx do
    %{org: org, owner: owner} = ctx

    %{id: id} =
      hire!(org, owner, %{
        "name" => "Session review",
        "role_template" => "custom",
        "charter" => "Review tickets."
      })

    drain_all()
    project = Repo.get!(Project, id)
    # Day 1 and its plan report start with its first ready chat connect.
    :ok = BridgeForTeams.Operators.Reachability.connect_ready(project, "feishu")
    drain_all()
    project = Repo.get!(Project, id)
    org = Repo.get!(BridgeForTeams.Schema.Organization, org.id)
    ids = for kind <- ~w(day1 day1_report), do: Operators.schedule_id(project, kind)

    fired =
      for schedule_id <- ids do
        {:ok, schedule} = Erpc.get_schedule(schedule_id)
        assert {:ok, :fired} = fire(schedule)
        schedule
      end

    router = Enum.find(Repo.preload(project, :agents).agents, &(&1.role == "router"))
    {:ok, record} = SalixAgent.Control.get(router.salix_agent_id, org.salix_tenant_id)

    assert {:ok, _switched} =
             SalixAgent.AgentActor.switch_router_session(
               router.salix_agent_id,
               org.salix_tenant_id,
               record["router_session_id"]
             )

    # Firing again after the change adds nothing: no occurrence is remade.
    before = deliveries(project, fired)
    assert before >= 2

    # The replay and the verify rows: neither occurrence is made again.
    assert {:ok, :converged} = Operators.bootstrap_from_outbox(sync_row(id).payload)
    verify_all_rows(id)

    for schedule_id <- ids, do: assert({:error, :not_found} = Erpc.get_schedule(schedule_id))
    assert deliveries(project, fired) == before
  end

  defp fire(schedule),
    do: SalixCluster.Schedules.fire(schedule, schedule["run_at"], now: schedule["run_at"])

  # Every verify row of the Swarm, run now (as after their 15 minutes).
  defp verify_all_rows(project_id) do
    import Ecto.Query

    from(r in BridgeForTeams.Schema.ReconcileOutbox,
      where:
        r.aggregate_id == ^project_id and r.op == "bootstrap_operator" and
          fragment("COALESCE((?->>'verify')::boolean, false) = true", r.payload)
    )
    |> Repo.all()
    |> Enum.each(&assert({:ok, :converged} = Operators.bootstrap_from_outbox(&1.payload)))
  end

  test "a strict hire has a single lead", ctx do
    %{org: org, owner: owner, lead: lead} = ctx
    {:ok, _} = BridgeForTeams.SwarmGovernance.set(org, true, actor_user_id: owner.id)

    %{id: id} =
      hire!(org, owner, %{
        "name" => "Strict review",
        "role_template" => "custom",
        "charter" => "Review tickets.",
        "lead_user_id" => lead.id
      })

    assert Memberships.explicit_project_admin_ids(id) == [lead.id]
  end

  # The row of an earlier change arrives after a newer one: the Router keeps
  # the newer charter, because each row writes the profile as it is when it
  # applies.
  test "a late row of an earlier change does not bring back the earlier charter", ctx do
    %{org: org, owner: owner, conn: conn} = ctx
    alias BridgeForTeams.Schema.ReconcileOutbox

    %{id: id} =
      hire!(org, owner, %{
        "name" => "Charter review",
        "role_template" => "custom",
        "charter" => "First charter."
      })

    drain_all()
    path = api(org, "/projects/#{id}/operator")
    conn |> patch(path, %{"charter" => "Review weekly."}) |> json_response(200)

    late = sync_row(id, "pending")

    late
    |> Ecto.Changeset.change(payload: Map.put(late.payload, "not_before_ms", 9_000_000_000_000))
    |> Repo.update!()

    conn |> patch(path, %{"charter" => "Review monthly."}) |> json_response(200)
    drain_all()
    project = Repo.get!(Project, id)
    assert router_prompt(project) =~ "Review monthly."

    Repo.get!(ReconcileOutbox, late.id)
    |> Ecto.Changeset.change(payload: late.payload)
    |> Repo.update!()

    drain_all()
    assert router_prompt(project) =~ "Review monthly."
    refute router_prompt(project) =~ "Review weekly."
  end

  test "editing the charter changes the Router's actual instructions", ctx do
    %{org: org, owner: owner, conn: conn} = ctx

    %{id: id} =
      hire!(org, owner, %{
        "name" => "Edit review",
        "role_template" => "custom",
        "charter" => "Review weekly."
      })

    drain_all()

    conn
    |> patch(api(org, "/projects/#{id}/operator"), %{"charter" => "Review monthly."})
    |> json_response(200)

    drain_all()
    project = Repo.get!(Project, id)
    assert project.operator_charter == "Review monthly."
    assert router_prompt(project) =~ "Review monthly."
    assert router_prompt(project) =~ "/memory/semantic/agent.md"
    refute router_prompt(project) =~ "/MEMORY.md"
  end

  # The AI colleague's own schedules do not block archiving (archiving deletes
  # them); a schedule someone made still does.
  test "archiving is blocked only by schedules people made", ctx do
    %{org: org, owner: owner, conn: conn} = ctx

    %{id: id} =
      hire!(org, owner, %{
        "name" => "Archive own",
        "role_template" => "custom",
        "charter" => "Review tickets."
      })

    drain_all()
    project = Repo.get!(Project, id)
    assert MapSet.size(schedule_ids(project)) == 2
    router = Enum.find(Repo.preload(project, :agents).agents, &(&1.role == "router"))

    {:ok, _} =
      Erpc.create_schedule(%{
        "id" => "sch1_0000000000000000777",
        "agent_id" => router.salix_agent_id,
        "name" => "Mine",
        "cron" => "0 9 * * *",
        "timezone" => "UTC",
        "prompt" => "Check the queue."
      })

    assert %{"error" => %{"code" => "archive_blocked"}} =
             conn |> post(api(org, "/projects/#{id}/archive")) |> json_response(409)

    :ok = Erpc.delete_schedule("sch1_0000000000000000777")

    conn |> post(api(org, "/projects/#{id}/archive")) |> json_response(200)
    drain_all()
    assert MapSet.size(schedule_ids(project)) == 0
  end

  # The hire form fills the charter with the role's way of working; it reaches
  # the Router's instructions with the rest of the charter.
  test "the way of working in the charter reaches the Router's instructions", ctx do
    %{org: org, owner: owner} = ctx

    charter =
      "Answer customer questions.\n\nHow you work and speak\n" <>
        "Acknowledge the person's concern first, then give the next step."

    %{id: id} =
      hire!(org, owner, %{
        "name" => "Style review",
        "role_template" => "customer_support",
        "charter" => charter
      })

    drain_all()
    prompt = router_prompt(Repo.get!(Project, id))
    assert prompt =~ "How you work and speak"
    assert prompt =~ "Acknowledge the person's concern first"
  end

  test "update mentor_user_id through API without granting Swarm admin", ctx do
    %{
      conn: conn,
      org: org,
      owner: owner,
      lead: lead,
      bystander: mentor,
      bystander_conn: mentor_conn
    } =
      ctx

    %{id: id} =
      hire!(org, owner, %{
        "name" => "Mentored colleague",
        "role_template" => "customer_support",
        "charter" => "Help colleagues.",
        "lead_user_id" => lead.id,
        "mentor_user_id" => mentor.id
      })

    drain_all()

    assert %{
             "operator" => %{
               "mentor" => %{
                 "person" => %{"id" => mentor_id, "email" => mentor_email},
                 "workspace" => %{"status" => "none", "connected" => false}
               }
             }
           } =
             conn
             |> get(api(org, "/projects/#{id}/operator"))
             |> json_response(200)
             |> data()

    assert mentor_id == mentor.id
    assert mentor_email == mentor.email

    # Mentor has no Swarm grant (not even visibility) and cannot update the Operator.
    assert Memberships.project_grant(id, mentor.id) == {:error, :not_found}

    assert %{"error" => %{"code" => "project_not_found"}} =
             mentor_conn
             |> patch(api(org, "/projects/#{id}/operator"), %{"charter" => "Unauthorized."})
             |> json_response(404)

    # Lead/owner can clear the mentor with empty string.
    assert %{"operator" => %{"mentor" => %{"person" => nil}}} =
             conn
             |> patch(api(org, "/projects/#{id}/operator"), %{"mentor_user_id" => ""})
             |> json_response(200)
             |> data()
  end
end
