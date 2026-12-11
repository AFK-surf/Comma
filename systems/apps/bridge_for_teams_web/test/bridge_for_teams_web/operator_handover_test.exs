defmodule BridgeForTeamsWeb.OperatorHandoverTest do
  @moduledoc """
  The handover document a successor gets (`BridgeForTeams.Operators.Handover`),
  against the in-process Salix: a copy of what its predecessor left, written
  last and only once, that nothing else waits on. The successor's own plan,
  memory and schedules come either way. The hire form lists the colleagues a
  member may take over, however many others left since.
  """
  use BridgeForTeamsWeb.DashboardCase, async: false

  import Ecto.Query

  alias BridgeForTeams.{Memberships, Operators, Projects, Repo}
  alias BridgeForTeams.Salix.{Erpc, Reconciler}
  alias BridgeForTeams.Schema.{Project, ReconcileOutbox}

  # Real Salix, except what a test asks for: the predecessor's listed files
  # whose bodies cannot be read (`:predecessor`), or a successor whose
  # `/HANDOVER.md` state cannot be told (`:target`). Each touch of the
  # predecessor's workspace is told to the test process.
  defmodule Faults do
    @moduledoc false
    for {name, arity} <- BridgeForTeams.Salix.Erpc.__info__(:functions),
        name not in [:read_agent_file, :list_agent_files, :create_agent_file] do
      args = Macro.generate_arguments(arity, __MODULE__)
      def unquote(name)(unquote_splicing(args)), do: Erpc.unquote(name)(unquote_splicing(args))
    end

    defp opt(key), do: :persistent_term.get({__MODULE__, key}, nil)

    def list_agent_files(agent_id, path) do
      cond do
        agent_id == opt(:predecessor_agent) ->
          send(opt(:test), {:touched_predecessor, path})
          Erpc.list_agent_files(agent_id, path)

        agent_id == opt(:target_agent) and path == "/HANDOVER.md" and opt(:target_unknown) ->
          {:error, :timeout}

        true ->
          Erpc.list_agent_files(agent_id, path)
      end
    end

    def create_agent_file(agent_id, path, body, opts \\ [])

    def create_agent_file(agent_id, "/HANDOVER.md", body, opts) do
      cond do
        agent_id == opt(:target_agent) and opt(:lose_link) ->
          {:ok, _} = Erpc.create_agent_file(agent_id, "/HANDOVER.md", body, opts)
          {:error, :unavailable}

        agent_id == opt(:target_agent) and opt(:lose_ack) ->
          {:ok, _} = Erpc.create_agent_file(agent_id, "/HANDOVER.md", body, opts)
          send(opt(:test), {:lost_handover_ack, :committed})
          {:error, :timeout}

        agent_id == opt(:target_agent) and opt(:create_fails) ->
          {:error, :timeout}

        true ->
          Erpc.create_agent_file(agent_id, "/HANDOVER.md", body, opts)
      end
    end

    def create_agent_file(agent_id, "/PLAN.md", body, opts) do
      if agent_id == opt(:target_agent) and opt(:plan_fails),
        do: {:error, :timeout},
        else: Erpc.create_agent_file(agent_id, "/PLAN.md", body, opts)
    end

    def create_agent_file(agent_id, path, body, opts),
      do: Erpc.create_agent_file(agent_id, path, body, opts)

    def read_agent_file(agent_id, path) do
      if agent_id == opt(:predecessor_agent) and opt(:unreadable),
        do: {:error, :unavailable},
        else: Erpc.read_agent_file(agent_id, path)
    end
  end

  # A configured client implementing the original callback surface.
  defmodule ThreeArgClient do
    for {name, arity} <- Erpc.__info__(:functions), {name, arity} != {:create_agent_file, 4} do
      args = Macro.generate_arguments(arity, __MODULE__)
      def unquote(name)(unquote_splicing(args)), do: Erpc.unquote(name)(unquote_splicing(args))
    end
  end

  defmodule CreateGate do
    for {name, arity} <- Erpc.__info__(:functions), {name, arity} != {:create_agent_file, 4} do
      args = Macro.generate_arguments(arity, __MODULE__)
      def unquote(name)(unquote_splicing(args)), do: Erpc.unquote(name)(unquote_splicing(args))
    end

    def create_agent_file(id, path, body, opts) do
      owner = Process.get(:create_gate_owner)
      send(owner, {:before_create, self(), body, opts[:idempotency_key]})

      receive do
        :commit_now -> :ok
      end

      outcome = Erpc.create_agent_file(id, path, body, opts)

      send(
        owner,
        {:create_outcome, self(), elem(outcome, 0), if(outcome == {:error, :exists}, do: :exists)}
      )

      outcome
    end
  end

  setup do
    SalixStore.S3.Fake.reset()
    SalixAgent.TestSupport.configure_platform_models!()
    %{user: owner, org: org} = org_with_owner_fixture()
    drain_all()
    %{owner: owner, org: org}
  end

  test "a successor gets a copy of what its predecessor left, and keeps its own memory", ctx do
    %{org: org, owner: owner} = ctx
    rule = "Refunds over 500 need a second review."
    predecessor = leave!(org, owner, rule)
    successor = hire!(org, owner, %{"handover_from_project_id" => predecessor.id})
    [memory_doc, _people_doc] = Operators.memory_docs()

    assert_started(successor)
    handover = file(successor, "/HANDOVER.md")
    assert handover =~ "Handover from Support colleague"
    assert handover =~ rule
    assert handover =~ "Answer tickets. Never promise refunds."
    assert handover =~ "stay with its old Swarm"
    # Its people notes were never written: confirmed absent, quoted as none.
    assert handover =~ "## Its notes in /memory/semantic/people.md\n\n(none)"
    refute file(successor, memory_doc) =~ rule

    {:ok, %{"skills" => skills}} =
      Erpc.list_agent_skills(router(successor).salix_agent_id, org.salix_tenant_id)

    refute Enum.any?(skills, &(&1["skill_id"] == "refund-triage"))
  end

  test "a listed source file that cannot be read leaves the successor complete, with no handover",
       ctx do
    %{org: org, owner: owner} = ctx
    predecessor = leave!(org, owner, "Kept rule.")
    unreadable!(predecessor)

    successor =
      with_client(Faults, fn ->
        hire!(org, owner, %{"handover_from_project_id" => predecessor.id})
      end)

    assert_received {:touched_predecessor, _path}
    assert_started(successor)
    assert file(successor, "/HANDOVER.md") == {:error, :not_found}
  end

  test "a written handover is neither read again nor changed", ctx do
    %{org: org, owner: owner} = ctx
    predecessor = leave!(org, owner, "Kept rule.")
    successor = hire!(org, owner, %{"handover_from_project_id" => predecessor.id})

    {:ok, _} =
      Erpc.write_agent_file(router(successor).salix_agent_id, "/HANDOVER.md", "Mine now.")

    unreadable!(predecessor)

    with_client(Faults, fn -> replay!(successor) end)
    refute_received {:touched_predecessor, _path}
    assert file(successor, "/HANDOVER.md") == "Mine now."

    # An empty file is there too.
    {:ok, _} = Erpc.write_agent_file(router(successor).salix_agent_id, "/HANDOVER.md", "")
    with_client(Faults, fn -> replay!(successor) end)
    refute_received {:touched_predecessor, _path}
    assert file(successor, "/HANDOVER.md") == ""
  end

  test "a handover whose create is not confirmed leaves the row settled and the rest in place",
       ctx do
    %{org: org, owner: owner} = ctx
    predecessor = leave!(org, owner, "Kept rule.")

    {:ok, successor} =
      Operators.hire(
        org,
        owner,
        Map.merge(base_params(), %{"handover_from_project_id" => predecessor.id})
      )

    successor = Repo.get!(Project, successor.id)
    faults!(target_agent: router(successor).salix_agent_id, create_fails: true)
    with_client(Faults, fn -> drain_all() end)

    assert_started(successor)
    assert file(successor, "/HANDOVER.md") == {:error, :not_found}
  end

  test "a deleted handover is written again from the material as it is then", ctx do
    %{org: org, owner: owner} = ctx
    predecessor = leave!(org, owner, "First rule.")
    successor = hire!(org, owner, %{"handover_from_project_id" => predecessor.id})
    assert file(successor, "/HANDOVER.md") =~ "First rule."

    [memory_doc, _people_doc] = Operators.memory_docs()

    {:ok, _} =
      Erpc.write_agent_file(router(predecessor).salix_agent_id, memory_doc, "Later rule.")

    {:ok, _} = Erpc.delete_agent_path(router(successor).salix_agent_id, "/HANDOVER.md")
    replay!(successor)

    assert file(successor, "/HANDOVER.md") =~ "Later rule."
  end

  test "a successor whose handover state cannot be told does not read the predecessor", ctx do
    %{org: org, owner: owner} = ctx
    predecessor = leave!(org, owner, "Kept rule.")

    {:ok, successor} =
      Operators.hire(
        org,
        owner,
        Map.merge(base_params(), %{"handover_from_project_id" => predecessor.id})
      )

    successor = Repo.get!(Project, successor.id)

    faults!(
      predecessor_agent: router(predecessor).salix_agent_id,
      target_agent: router(successor).salix_agent_id,
      target_unknown: true
    )

    with_client(Faults, fn -> drain_all() end)

    refute_received {:touched_predecessor, _path}
    assert_started(successor)
    assert file(successor, "/HANDOVER.md") == {:error, :not_found}
  end

  test "a row that names a colleague of another organization copies nothing", ctx do
    %{org: org, owner: owner} = ctx
    %{user: other_owner, org: other_org} = org_with_owner_fixture()
    drain_all()
    foreign = leave!(other_org, other_owner, "Other company's rule.")

    {:ok, successor} = Operators.hire(org, owner, base_params())

    from(r in ReconcileOutbox,
      where:
        r.aggregate == "project" and r.aggregate_id == ^successor.id and
          r.op == ^Operators.op() and r.status == "pending"
    )
    |> Repo.all()
    |> Enum.each(fn row ->
      row
      |> Ecto.Changeset.change(
        payload: Map.put(row.payload, "handover_from_project_id", foreign.id)
      )
      |> Repo.update!()
    end)

    drain_all()
    successor = Repo.get!(Project, successor.id)
    assert_started(successor)
    assert file(successor, "/HANDOVER.md") == {:error, :not_found}
  end

  test "each quoted document is cut at 16 KiB and says so", ctx do
    %{org: org, owner: owner} = ctx
    long = String.duplicate("Refund rule line. ", 1_500)
    predecessor = leave!(org, owner, long)
    successor = hire!(org, owner, %{"handover_from_project_id" => predecessor.id})

    handover = file(successor, "/HANDOVER.md")

    assert handover =~ ~r/\(excerpt: the first \d+ bytes of 27000\)/

    refute handover =~ long
  end

  test "the hire form lists the caller's eligible predecessor after 50 unrelated departures",
       ctx do
    %{org: org} = ctx
    lead = user_fixture()
    {:ok, _} = Memberships.put_org_member(org.id, lead.id, "member")
    now = SystemsClock.utc_now()

    [eligible | _newer] =
      for offset <- 50..0//-1 do
        bare_project_fixture(org)
        |> Ecto.Changeset.change(
          archived_at: DateTime.add(now, -offset, :second),
          status: "archived",
          slug: nil,
          operator_role_template: "custom"
        )
        |> Repo.update!()
      end

    {:ok, _} = Memberships.put_project_member(eligible.id, lead.id, "admin")
    assert {:ok, _} = Operators.Handover.source(org, lead, eligible.id)
    assert [%{"id" => id}] = Operators.hire_options(org, lead)["handover_sources"]
    assert id == eligible.id
  end

  test "a deleted handover can be recreated when the predecessor has not changed", ctx do
    %{org: org, owner: owner} = ctx
    previous = leave!(org, owner, "Same rule.")
    successor = hire!(org, owner, %{"handover_from_project_id" => previous.id})
    original = file(successor, "/HANDOVER.md")
    assert is_binary(original)

    {:ok, _} = Erpc.delete_agent_path(router(successor).salix_agent_id, "/HANDOVER.md")
    assert file(successor, "/HANDOVER.md") == {:error, :not_found}
    replay!(successor)
    assert file(successor, "/HANDOVER.md") == original
  end

  test "a transient ordinary plan write defers the hire and its retry finishes normally", ctx do
    %{org: org, owner: owner} = ctx
    previous = leave!(org, owner, "Review invoices.")
    :ok = SystemsClock.manual(drive: true)
    on_exit(&SystemsClock.reset/0)

    {:ok, successor} =
      Operators.hire(org, owner, Map.put(base_params(), "handover_from_project_id", previous.id))

    faults!(
      target_agent: router(successor).salix_agent_id,
      plan_fails: true,
      predecessor_agent: router(previous).salix_agent_id
    )

    with_client(Faults, fn -> drain_all() end)

    row =
      from(r in ReconcileOutbox,
        where: r.aggregate_id == ^successor.id and r.op == ^Operators.op(),
        where: fragment("(?->>'verify') IS NULL", r.payload)
      )
      |> Repo.one!()

    assert row.status == "pending"
    assert row.attempts > 0
    assert file(successor, "/PLAN.md") == {:error, :not_found}
    assert file(successor, "/HANDOVER.md") == {:error, :not_found}
    refute_received {:touched_predecessor, _path}

    SystemsClock.advance(60_000)
    drain_all()
    assert Repo.get!(ReconcileOutbox, row.id).status == "done"
    assert_started(successor)
    assert file(successor, "/HANDOVER.md") =~ "Review invoices."
  end

  test "a four byte quote crossing the limit is complete and empty source notes are distinct",
       ctx do
    %{org: org, owner: owner} = ctx
    prefix = String.duplicate("a", 16_383)
    previous = leave!(org, owner, prefix <> "🌱tail")
    [_memory, people] = Operators.memory_docs()
    {:ok, _} = Erpc.write_agent_file(router(previous).salix_agent_id, people, "")
    successor = hire!(org, owner, %{"handover_from_project_id" => previous.id})
    book = file(successor, "/HANDOVER.md")
    assert String.valid?(book)
    assert book =~ prefix <> "\n\n(excerpt: the first 16383 bytes of 16391)"
    assert book =~ people <> "\n\n(empty)"
  end

  test "a write timeout can leave a committed handover that the verify run preserves", ctx do
    %{org: org, owner: owner} = ctx
    previous = leave!(org, owner, "Original approval rule.")
    :ok = SystemsClock.manual(drive: true)
    on_exit(&SystemsClock.reset/0)

    {:ok, successor} =
      Operators.hire(org, owner, Map.put(base_params(), "handover_from_project_id", previous.id))

    faults!(
      target_agent: router(successor).salix_agent_id,
      lose_ack: true,
      predecessor_agent: router(previous).salix_agent_id
    )

    with_client(Faults, fn -> drain_all() end)
    assert_started(successor)
    assert_received {:lost_handover_ack, :committed}
    original = file(successor, "/HANDOVER.md")
    assert original =~ "Original approval rule."

    [memory, _people] = Operators.memory_docs()

    {:ok, _} =
      Erpc.write_agent_file(router(previous).salix_agent_id, memory, "Later approval rule.")

    SystemsClock.advance(16 * 60_000)
    drain_all()
    assert file(successor, "/HANDOVER.md") == original

    statuses =
      from(r in ReconcileOutbox,
        where: r.aggregate_id == ^successor.id and r.op == ^Operators.op(),
        select: r.status
      )
      |> Repo.all()

    assert statuses == ["done", "done"]
  end

  test "a client without the optional keyed create settles the hire", ctx do
    %{org: org, owner: owner} = ctx
    previous = leave!(org, owner, "A rule.")

    {:ok, next} =
      Operators.hire(org, owner, Map.put(base_params(), "handover_from_project_id", previous.id))

    # Drain the same ordinary operations as the normal hire. Report only the
    # failing callback's identity so the assertion never includes file bodies.
    result =
      with_client(ThreeArgClient, fn ->
        Enum.reduce_while(1..20, :ok, fn _, _ ->
          case Reconciler.drain_once() do
            {:ok, 0} ->
              {:halt, :ok}

            {:ok, _} ->
              {:cont, :ok}

            {:error, {:exception, %UndefinedFunctionError{} = e}} ->
              {:halt, {:missing_callback, e.module, e.function, e.arity}}

            other ->
              {:halt, other}
          end
        end)
      end)

    assert result == :ok
    assert_started(next)
  end

  test "overlapping hire and verify preserve the first committed handover", ctx do
    %{org: org, owner: owner} = ctx
    previous = leave!(org, owner, "First source version.")
    next = hire!(org, owner, %{"handover_from_project_id" => previous.id})
    {:ok, _} = Erpc.delete_agent_path(router(next).salix_agent_id, "/HANDOVER.md")

    rows =
      from(r in ReconcileOutbox, where: r.aggregate_id == ^next.id and r.op == ^Operators.op())
      |> Repo.all()

    sync = Enum.find(rows, &is_nil(&1.payload["verify"]))
    verify = Enum.find(rows, &(&1.payload["verify"] == true))
    test_pid = self()

    start = fn payload ->
      Task.async(fn ->
        Process.put(:create_gate_owner, test_pid)
        Operators.bootstrap_from_outbox(payload)
      end)
    end

    with_client(CreateGate, fn ->
      first = start.(sync.payload)
      p1 = first.pid
      {body1, key1} = receive(do: ({:before_create, ^p1, body, key} -> {body, key}))
      assert body1 =~ "First source version."
      [memory, _] = Operators.memory_docs()

      {:ok, _} =
        Erpc.write_agent_file(router(previous).salix_agent_id, memory, "Second source version.")

      second = start.(verify.payload)
      p2 = second.pid
      {body2, key2} = receive(do: ({:before_create, ^p2, body, key} -> {body, key}))
      assert body2 =~ "Second source version."
      refute key1 == key2

      send(p2, :commit_now)
      receive(do: ({:create_outcome, ^p2, :ok, nil} -> :ok))
      assert {:ok, :converged} == Task.await(second, :infinity)
      send(p1, :commit_now)
      receive(do: ({:create_outcome, ^p1, :error, :exists} -> :ok))
      assert {:ok, :converged} == Task.await(first, :infinity)
      assert file(next, "/HANDOVER.md") == body2
    end)
  end

  test "a disconnected create is reported as unconfirmed when the file already landed", ctx do
    %{org: org, owner: owner} = ctx
    previous = leave!(org, owner, "Preserve the approved copy.")

    {:ok, next} =
      Operators.hire(org, owner, Map.put(base_params(), "handover_from_project_id", previous.id))

    faults!(target_agent: router(next).salix_agent_id, lose_link: true)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        with_client(Faults, fn -> drain_all() end)
      end)

    assert_started(next)
    assert file(next, "/HANDOVER.md") =~ "Preserve the approved copy."
    # Limit the diagnostic comparison to this operation's own message.
    observed = Regex.run(~r/operator handover (?:not written|not confirmed)/, log)
    assert observed == ["operator handover not confirmed"]
  end

  defp base_params,
    do: %{
      "name" => "Support colleague",
      "role_template" => "customer_support",
      "charter" => "Answer tickets. Never promise refunds."
    }

  defp hire!(org, owner, params) do
    {:ok, project} = Operators.hire(org, owner, Map.merge(base_params(), params))
    drain_all()
    Repo.get!(Project, project.id)
  end

  # An AI colleague that wrote a rule into its memory and made a skill, then
  # left.
  defp leave!(org, owner, rule) do
    project = hire!(org, owner, %{})
    [memory_doc, _people_doc] = Operators.memory_docs()
    {:ok, _} = Erpc.write_agent_file(router(project).salix_agent_id, memory_doc, rule)

    {:ok, _} =
      Erpc.create_agent_skill(router(project).salix_agent_id, org.salix_tenant_id, %{
        "skill_id" => "refund-triage",
        "name" => "Refund triage",
        "description" => "Triage refunds",
        "content" => "Ask finance first."
      })

    {:ok, archived} = Projects.archive_project(project)
    drain_all()
    archived
  end

  defp faults!(opts) do
    :persistent_term.put({Faults, :test}, self())
    for {key, value} <- opts, do: :persistent_term.put({Faults, key}, value)

    on_exit(fn ->
      for key <- [:test | Keyword.keys(opts)], do: :persistent_term.erase({Faults, key})
    end)
  end

  defp unreadable!(predecessor),
    do: faults!(predecessor_agent: router(predecessor).salix_agent_id, unreadable: true)

  defp replay!(project) do
    from(r in ReconcileOutbox,
      where: r.aggregate_id == ^project.id and r.op == ^Operators.op()
    )
    |> Repo.update_all(set: [status: "pending", attempts: 0])

    drain_all()
  end

  # Its own plan, its memory template and its schedules, with no failed row.
  defp assert_started(project) do
    [memory_doc, _people_doc] = Operators.memory_docs()
    assert is_binary(file(project, "/PLAN.md"))
    assert file(project, memory_doc) =~ "Corrections and team habits"

    {:ok, schedules} = Erpc.list_schedules_for_owners([router(project).salix_agent_id], nil)
    ids = MapSet.new(schedules, & &1["id"])

    for kind <- ~w(beat digest probation) do
      assert MapSet.member?(ids, Operators.schedule_id(project, kind)), kind
    end

    assert [] ==
             Repo.all(
               from(r in ReconcileOutbox,
                 where: r.aggregate_id == ^project.id and r.status in ["failed", "pending"],
                 where: fragment("(?->>'verify') IS NULL", r.payload),
                 select: {r.op, r.status, r.last_error}
               )
             )

    project
  end

  defp file(project, path) do
    case Erpc.read_agent_file(router(project).salix_agent_id, path) do
      {:ok, body} -> body
      other -> other
    end
  end

  defp router(project),
    do: Enum.find(Repo.preload(project, :agents, force: true).agents, &(&1.role == "router"))

  defp with_client(client, fun) do
    previous = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)
    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, client)

    try do
      fun.()
    after
      SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, previous)
    end
  end

  defp drain_all do
    case Reconciler.drain_once() do
      {:ok, 0} -> :ok
      {:ok, _} -> drain_all()
    end
  end
end
