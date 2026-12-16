defmodule BridgeForTeamsWeb.OperatorOverlapTest do
  @moduledoc """
  An AI colleague's bootstrap rows when two drainers run one row at once,
  against the in-process Salix. One run is held just before a Salix write
  while the other finishes the row; the held run then writes what it read.
  What a change promises (`DOMAIN_CONCEPTS.md`, AI colleague): both rows of a
  change read the Swarm when they run, so after the verify row the Router and
  the schedules follow the Swarm; a one-shot occurrence is accepted once per
  Router session, and may be accepted again in a new session when the Router
  changes sessions while a late remake lands; and a write that lands after
  both rows stays until the next change. The clock is real: a schedule's
  delivery waits on it.
  """
  use BridgeForTeamsWeb.DashboardCase, async: false

  import Ecto.Query

  alias BridgeForTeams.{Operators, Projects, Repo}
  alias BridgeForTeams.Salix.{Erpc, Reconciler}
  alias BridgeForTeams.Schema.{Organization, Project, ReconcileOutbox}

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
    %{conn: conn, owner: owner, org: org}
  end

  defp api(org, rest), do: "/dashboard/api/v1/orgs/#{org.slug}#{rest}"

  defp drain_all do
    case Reconciler.drain_once() do
      {:ok, 0} -> :ok
      {:ok, _} -> drain_all()
    end
  end

  # Lets the verify rows of the Swarm's changes so far run now.
  defp verify_all(project) do
    from(r in ReconcileOutbox,
      where:
        r.op == "bootstrap_operator" and r.status == "pending" and
          r.aggregate_id == ^project.id and
          fragment("COALESCE((?->>'verify')::boolean, false)", r.payload),
      update: [set: [payload: fragment("jsonb_set(?, '{not_before_ms}', '0')", r.payload)]]
    )
    |> Repo.update_all([])

    drain_all()
  end

  defp schedule_ids(project) do
    {:ok, schedules} = Erpc.list_schedules_for_owners([router(project).salix_agent_id], nil)
    schedules |> Enum.map(& &1["id"]) |> MapSet.new()
  end

  defp router(project),
    do: Enum.find(Repo.preload(project, :agents, force: true).agents, &(&1.role == "router"))

  defp router_prompt(project) do
    org = Repo.get!(Organization, project.org_id)
    {:ok, record} = Erpc.get_agent(router(project).salix_agent_id, org.salix_tenant_id)
    record["system_prompt"]
  end

  defp deliveries(project, fired),
    do: BridgeForTeamsWeb.ScheduleDeliveries.count(router(project).salix_agent_id, fired)

  # The sync rows (not the verify rows) of the Swarm, oldest first.
  defp statuses(id) do
    from(r in ReconcileOutbox,
      where:
        r.op == "bootstrap_operator" and r.aggregate_id == ^id and
          fragment("COALESCE((?->>'verify')::boolean, false) = false", r.payload),
      select: r.status,
      order_by: r.created_at
    )
    |> Repo.all()
  end

  defmodule GatedClient do
    @moduledoc false
    # `Erpc`, except that the process that set `:operator_overlap_gate` to
    # `{owner, point}` stops at that write until `owner` resumes it.
    alias BridgeForTeams.Salix.Erpc

    for {name, arity} <- Erpc.__info__(:functions),
        {name, arity} not in [configure_agent: 3, create_schedule: 1] do
      args = Macro.generate_arguments(arity, __MODULE__)
      defdelegate unquote(name)(unquote_splicing(args)), to: Erpc
    end

    def configure_agent(agent, tenant, attrs) do
      gate(:configure)
      Erpc.configure_agent(agent, tenant, attrs)
    end

    def create_schedule(attrs) do
      gate(attrs["id"])
      Erpc.create_schedule(attrs)
    end

    defp gate(point) do
      case Process.get(:operator_overlap_gate) do
        {owner, ^point} ->
          Process.delete(:operator_overlap_gate)
          send(owner, {:held_at_write, self()})

          receive do
            :resume_write -> :ok
          end

        _other ->
          :ok
      end
    end
  end

  # A second drainer runs the Swarm's rows and stops just before `point`.
  defp hold_drain(id, point) do
    previous = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, previous),
        else: SystemsRuntime.delete_env(:bridge_for_teams_core, :salix_client)
    end)

    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, GatedClient)
    owner = self()

    task =
      Task.async(fn ->
        Process.put(:operator_overlap_gate, {owner, point})
        Reconciler.settle_aggregate("project", id)
      end)

    pid = task.pid

    receive do
      {:held_at_write, ^pid} -> task
    end
  end

  defp resume_drain(task) do
    send(task.pid, :resume_write)
    assert {:ok, _} = Task.await(task, :infinity)
    drain_all()
  end

  defp upgrade(%{org: org, owner: owner}) do
    {:ok, plain} =
      Projects.create_project(org.id, %{"name" => "Overlap review"}, creator_user_id: owner.id)

    drain_all()

    operator =
      plain
      |> Ecto.Changeset.change()
      |> Project.put_operator(%{
        "operator_role_template" => "custom",
        "operator_charter" => "Weekly review.",
        "operator_lead_user_id" => owner.id
      })
      |> Repo.update!()

    payload = %{
      "project_id" => operator.id,
      "mode" => "bootstrap",
      "timezone" => "UTC",
      "work_beat_cron" => "0 9 * * 1-5",
      "actor_user_id" => owner.id
    }

    {:ok, _} = BridgeForTeams.Outbox.enqueue("project", operator.id, Operators.op(), payload)

    {:ok, _} =
      BridgeForTeams.Outbox.enqueue(
        "project",
        operator.id,
        Operators.op(),
        Map.merge(payload, %{
          "verify" => true,
          "not_before_ms" => SystemsClock.system_time(:millisecond) + 15 * 60_000
        })
      )

    {operator, api(org, "/projects/#{operator.id}/operator")}
  end

  test "a held run that writes the old role is set right by the verify row", ctx do
    {plain, path} = upgrade(ctx)
    held = hold_drain(plain.id, :configure)
    drain_all()
    assert statuses(plain.id) == ["done"]

    ctx.conn |> patch(path, %{"charter" => "Monthly review."}) |> json_response(200)
    drain_all()
    assert router_prompt(plain) =~ "Monthly review."
    assert statuses(plain.id) == ["done", "done"]

    resume_drain(held)
    verify_all(plain)
    assert router_prompt(plain) =~ "Monthly review."
    refute router_prompt(plain) =~ "Weekly review."
  end

  test "a held upgrade leaves no schedule once the Swarm is archived", ctx do
    {plain, _path} = upgrade(ctx)
    held = hold_drain(plain.id, Operators.schedule_id(plain, "beat"))
    assert {:ok, _} = Projects.archive_project(plain)
    drain_all()
    assert MapSet.size(schedule_ids(plain)) == 0

    resume_drain(held)
    verify_all(plain)
    assert MapSet.size(schedule_ids(plain)) == 0
  end

  test "a Day 1 made again by a held run is not delivered twice in one session", ctx do
    {plain, _path} = upgrade(ctx)
    drain_all()
    # Day 1 starts with its first ready chat connect.
    :ok =
      BridgeForTeams.Operators.Reachability.connect_ready(Repo.get!(Project, plain.id), "feishu")

    target = Operators.schedule_id(plain, "day1")
    held = hold_drain(plain.id, target)
    drain_all()
    # The upgrade and the connect.
    assert statuses(plain.id) == ["done", "done"]

    {:ok, first} = Erpc.get_schedule(target)
    assert {:ok, :fired} = fire(first)
    assert {:error, :not_found} = Erpc.get_schedule(target)

    resume_drain(held)
    verify_all(plain)

    case Erpc.get_schedule(target) do
      {:ok, again} ->
        assert again["run_at"] == first["run_at"]
        assert {:ok, :already_fired} = fire(again)

      {:error, :not_found} ->
        :ok
    end

    # The held run read no claim before the first firing, so it may make the
    # occurrence again; the Router's session (unchanged here) dedupes it.
    assert deliveries(plain, [first]) == 1
  end

  # The boundary the contract states: two runs both read no claim, one makes
  # Day 1 and it fires, the Router changes sessions, the other run's late
  # create lands. Changing sessions and the remake add nothing; the second
  # firing is accepted again in the new session.
  test "a Day 1 remade while its Router changed sessions is accepted again there", ctx do
    {plain, _path} = upgrade(ctx)
    drain_all()
    # Day 1 starts with its first ready chat connect.
    :ok =
      BridgeForTeams.Operators.Reachability.connect_ready(Repo.get!(Project, plain.id), "feishu")

    target = Operators.schedule_id(plain, "day1")
    held = hold_drain(plain.id, target)
    drain_all()
    # The upgrade and the connect.
    assert statuses(plain.id) == ["done", "done"]

    {:ok, first} = Erpc.get_schedule(target)
    assert {:ok, :fired} = fire(first)
    assert {:error, :not_found} = Erpc.get_schedule(target)

    agent_id = router(plain).salix_agent_id
    {:ok, record} = SalixAgent.Control.get(agent_id, ctx.org.salix_tenant_id)
    source = "schedule:#{first["id"]}:#{first["run_at"]}"
    old_session = record["router_session_id"]
    assert accepted_day1?(agent_id, old_session, source)

    {:ok, %{"router_session_id" => new_session}} =
      SalixAgent.AgentActor.switch_router_session(agent_id, ctx.org.salix_tenant_id, old_session)

    refute accepted_day1?(agent_id, new_session, source)

    resume_drain(held)
    verify_all(plain)
    refute accepted_day1?(agent_id, new_session, source)

    assert {:ok, again} = Erpc.get_schedule(target)
    assert again["run_at"] == first["run_at"]
    assert {:ok, :already_fired} = fire(again)
    assert accepted_day1?(agent_id, new_session, source)
  end

  # A single statement sees either a queued input or its committed transcript.
  defp accepted_day1?(agent_id, session_id, source) do
    sql = """
    SELECT payload FROM salix_session_inputs
    WHERE agent_id = $1 AND session_id = $2 AND kind = 'user_message'
    UNION ALL
    SELECT payload FROM salix_session_records
    WHERE agent_id = $1 AND session_id = $2 AND kind = 'message'
    """

    SalixStore.Repo.query!(sql, [agent_id, session_id]).rows
    |> Enum.any?(fn [payload] ->
      case SalixAgent.InternalSessionStore.PGCodec.decode(payload) do
        %{"payload" => %{"role" => "user", "source_message_id" => ^source}} -> true
        %{role: "user", source_message_id: ^source} -> true
        _ -> false
      end
    end)
  end

  test "the first-day report keeps its own seven-day recovery window", ctx do
    {plain, _path} = upgrade(ctx)
    drain_all()
    project = Repo.get!(Project, plain.id)
    :ok = BridgeForTeams.Operators.Reachability.connect_ready(project, "feishu")
    drain_all()
    id = Operators.schedule_id(project, "day1_report")
    assert {:ok, _initial} = Erpc.get_schedule(id)
    assert :ok = Erpc.delete_schedule(id)

    # As if it was greeted 7 days and 4 hours ago: Day 1 is past its window,
    # its report (8 hours later) is not.
    greeted_at = DateTime.add(SystemsClock.utc_now(), -(7 * 24 + 4) * 3_600, :second)

    Repo.update_all(from(p in Project, where: p.id == ^plain.id),
      set: [operator_greeted_at: greeted_at]
    )

    report_at = BridgeForTeams.Operators.Reachability.last_run_at(greeted_at)
    assert report_at + 7 * 86_400_000 > SystemsClock.system_time(:millisecond)

    assert {:ok, :converged} =
             Operators.bootstrap_from_outbox(%{"project_id" => plain.id, "mode" => "sync"})

    assert {:ok, %{"run_at" => ^report_at}} = Erpc.get_schedule(id)
  end

  # An Operator's pause and resume leave its Loops as they are: one its lead
  # paused stays paused, one that runs keeps running.
  test "an Operator's pause and resume touch no Loop", ctx do
    {plain, _path} = upgrade(ctx)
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
      SalixStore.Repo.delete_all(from(l in SalixStore.Loops.Row, where: l.id in ^[running, mine]))
    end
  end

  # The boundary a change does not cover: a write of the old role that lands
  # after both rows of the newer change finished stays until the next change.
  test "an old write landing after both rows stays until the next change", ctx do
    {plain, path} = upgrade(ctx)
    held = hold_drain(plain.id, :configure)

    ctx.conn |> patch(path, %{"charter" => "Monthly review."}) |> json_response(200)
    drain_all()
    verify_all(plain)
    assert router_prompt(plain) =~ "Monthly review."

    # The held run read the Swarm before the change: it writes the weekly role.
    resume_drain(held)
    assert router_prompt(plain) =~ "Weekly review."

    ctx.conn |> patch(path, %{"charter" => "Quarterly review."}) |> json_response(200)
    drain_all()
    assert router_prompt(plain) =~ "Quarterly review."
  end

  defp fire(schedule),
    do: SalixCluster.Schedules.fire(schedule, schedule["run_at"], now: schedule["run_at"])
end
