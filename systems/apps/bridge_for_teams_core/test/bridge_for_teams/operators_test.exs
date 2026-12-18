defmodule BridgeForTeams.OperatorsTest do
  @moduledoc """
  Existing AI colleagues (`BridgeForTeams.Operators`): creation is disabled,
  read-only badge overview, pause/resume, archive retirement, and bounded
  retirement of router-owned schedules via outbox and release sweep.
  """
  use BridgeForTeams.DataCase, async: false
  use SystemsClock.Test, scope: ["Elixir.BridgeForTeams"]

  import Ecto.Query

  alias BridgeForTeams.{Accounts, Memberships, Operators, Orgs, Projects, Repo}
  alias BridgeForTeams.Schema.{Agent, Project, ReconcileOutbox}

  defmodule Client do
    @moduledoc false
    @table :operators_test_salix

    def reset do
      if :ets.whereis(@table) != :undefined, do: :ets.delete(@table)
      :ets.new(@table, [:named_table, :public, :duplicate_bag])
    end

    def calls(kind), do: for({^kind, value} <- :ets.lookup(@table, kind), do: value)
    defp record(kind, value), do: :ets.insert(@table, {kind, value})

    defp current(kind, key),
      do: kind |> calls() |> Enum.filter(&(elem(&1, 0) == key)) |> List.last()

    def create_tenant(_attrs), do: {:ok, %{}}
    def get_tenant_config(_tenant_id, _name, default), do: {:ok, default}
    def list_group_plugin_definitions(_tenant, _group_id), do: {:ok, []}
    def list_group_plugin_enablements(_tenant, _group_id), do: {:ok, []}
    def stillfail_stations(_group_id), do: {:error, :unsupported}

    def write_agent_file(agent_id, path, body) do
      record(:file, {{agent_id, path}, body})
      {:ok, %{"path" => path}}
    end

    def read_agent_file(agent_id, path) do
      case current(:file, {agent_id, path}) do
        {_key, body} -> {:ok, body}
        nil -> {:error, :not_found}
      end
    end

    def on(point, fun), do: :ets.insert(@table, {{:hook, point}, fun})

    defp run_hook(point) do
      for {_key, fun} <- :ets.take(@table, {:hook, point}), do: fun.()
      :ok
    end

    def list_group_im_connects(_group_id, _provider) do
      case :ets.lookup(@table, :fail_connects) do
        [{:fail_connects, reason} | _] -> {:error, reason}
        [] -> {:ok, for({:connect, connect} <- :ets.lookup(@table, :connect), do: connect)}
      end
    end

    def fail_connects(reason), do: record(:fail_connects, reason)
    def put_connect(connect), do: record(:connect, connect)

    def lark_suite_triage(:overview, _request),
      do: {:ok, %{router_agent_id: "agt_router", connects: []}}

    def update_group(group_id, _tenant_id, attrs) do
      record(:update_group, {group_id, attrs})
      {:ok, attrs}
    end

    def put_group(group_id, attrs), do: record(:update_group, {group_id, attrs})

    def get_group(group_id) do
      {:ok,
       Enum.reduce(calls(:update_group), %{}, fn
         {^group_id, attrs}, group -> Map.merge(group, attrs)
         _other, group -> group
       end)}
    end

    def put_schedule(id, definition), do: record(:schedule, {id, definition})
    def fail_delete(id, reason), do: record(:fail_delete, {id, reason})
    def clear_fail_delete(id), do: :ets.match_delete(@table, {:fail_delete, {id, :_}})

    def get_schedule(id) do
      case current(:schedule, id) do
        {_id, %{} = schedule} -> {:ok, schedule}
        _ -> {:error, :not_found}
      end
    end

    def get_schedule(id, opts) do
      record(:get_schedule, {id, Keyword.fetch!(opts, :timeout)})
      run_hook({:get_schedule, id})
      get_schedule(id)
    end

    def delete_agent_owned_schedule(id, agent_id, opts) do
      record(:delete_agent_owned, {id, agent_id, Keyword.fetch!(opts, :timeout)})
      run_hook({:delete_agent_owned, id})

      case current(:fail_delete, id) do
        {_id, reason} ->
          {:error, reason}

        nil ->
          case get_schedule(id) do
            {:ok, %{"agent_id" => ^agent_id, "receiver" => receiver}} when receiver != "task" ->
              record(:schedule, {id, :deleted})
              :ok

            _other ->
              {:error, :not_found}
          end
      end
    end

    def delete_schedule(id) do
      record(:delete_schedule, id)
      {:error, :not_found}
    end

    def list_schedules_for_owners(_agent_ids, _group_id), do: {:ok, []}
    def page_group_agents(_tenant_id, _group_id, _opts), do: {:ok, %{items: [], next_cursor: nil}}
  end

  setup do
    Client.reset()
    previous = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)
    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, Client)

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, previous),
        else: SystemsRuntime.delete_env(:bridge_for_teams_core, :salix_client)
    end)

    {:ok, org} = Orgs.create_org(%{name: "Acme", slug: "acme-#{uniq()}"})
    owner = member!(org, "Olivia", "owner")
    lead = member!(org, "Lin", "member")
    %{org: org, owner: owner, lead: lead}
  end

  defp uniq, do: SystemsRuntime.Proc.unique_integer([:positive])

  defp member!(org, name, role) do
    {:ok, user} =
      Accounts.create_user(%{email: "#{String.downcase(name)}-#{uniq()}@example.com", name: name})

    {:ok, _} = Memberships.put_org_member(org.id, user.id, role)
    user
  end

  defp hire!(org, actor, params \\ %{}),
    do: BridgeForTeams.TestSupport.OperatorFixture.existing!(org, actor, params)

  defp settle_create_rows!(project) do
    from(r in ReconcileOutbox, where: r.status == "pending" and r.op != ^Operators.op())
    |> Repo.update_all(set: [status: "done"])

    project
  end

  defp router(project),
    do: Repo.one!(from(a in Agent, where: a.project_id == ^project.id and a.role == "router"))

  defp own(project, kind, attrs \\ %{}) do
    id = Operators.schedule_id(project, kind)

    Client.put_schedule(
      id,
      Map.merge(
        %{"id" => id, "agent_id" => router(project).salix_agent_id, "receiver" => "agent"},
        attrs
      )
    )

    id
  end

  defp gone?(id), do: Client.get_schedule(id) == {:error, :not_found}
  defp deadline(ms), do: SystemsClock.monotonic_time(:millisecond) + 5_000 + ms

  defp retire_rows(project) do
    from(r in ReconcileOutbox,
      where:
        r.aggregate == "project" and r.aggregate_id == ^project.id and r.op == ^Operators.op()
    )
    |> Repo.all()
  end

  test "no Project is made an AI colleague", %{org: org, owner: owner} do
    profile = %{
      "operator_role_template" => "customer_support",
      "operator_charter" => "Answer tickets. Never promise refunds.",
      "operator_lead_user_id" => owner.id
    }

    {:ok, project} =
      Projects.create_project(org.id, %{"name" => "Ops"},
        creator_user_id: owner.id,
        operator: profile
      )

    refute Operators.operator?(Repo.get!(Project, project.id))
    assert {:error, :not_operator} = Operators.overview(org, project, owner)
    assert retire_rows(project) == []
  end

  test "read-only badge returns UTF-8 truncated plan, installed chat providers, and unavailable state on read error",
       %{org: org, owner: owner} do
    project = hire!(org, owner) |> settle_create_rows!()
    plan = String.duplicate("计划", 12_000)
    Client.write_agent_file(router(project).salix_agent_id, "/PLAN.md", plan)

    Client.put_connect(%{
      "provider" => "slack",
      "connect_id" => "imc_slack",
      "oauth_completed_at" => 1
    })

    {:ok, overview} = Operators.overview(org, project, owner)
    assert %{"status" => "ready", "truncated" => true, "content" => content} = overview["plan"]

    assert byte_size(content) <= 65_536 and String.valid?(content) and
             String.starts_with?(plan, content)

    assert %{"status" => "ok", "chat_providers" => ["slack"]} = overview["channels"]
    assert {:ok, _json} = Jason.encode(overview)

    Client.fail_connects(:timeout)

    assert {:ok, %{"channels" => %{"status" => "unavailable"} = ch}} =
             Operators.overview(org, project, owner)

    refute Map.has_key?(ch, "chat_providers")
  end

  test "a schedule is retired only when owned by the Swarm's Router", %{org: org, owner: owner} do
    project = hire!(org, owner) |> settle_create_rows!()
    agent_id = router(project).salix_agent_id

    beat = own(project, "beat")
    assert :ok = Operators.retire_own_schedule(beat, agent_id, deadline(1_000))
    assert gone?(beat)

    assert :ok =
             Operators.retire_own_schedule(
               Operators.schedule_id(project, "digest"),
               agent_id,
               deadline(1_000)
             )

    other = own(project, "day1_report", %{"agent_id" => "agt_other"})
    task = own(project, "onboard", %{"receiver" => "task"})

    for id <- [other, task] do
      assert {:error, {:schedule_owner_mismatch, ^id}} =
               Operators.retire_own_schedule(id, agent_id, deadline(1_000))

      refute gone?(id)
    end

    assert Client.calls(:delete_schedule) == []
  end

  test "retire_from_outbox waits for Group, keeps description, retires schedules, and enforces tenant isolation",
       %{org: org, owner: owner} do
    project = hire!(org, owner)
    beat = own(project, "beat")
    payload = %{"project_id" => project.id, "mode" => "sync"}

    assert {:error, {:transient, :group_create_pending}} = Operators.retire_from_outbox(payload)
    settle_create_rows!(project)

    Client.put_group(project.salix_group_id, %{"tenant_id" => "ten_other"})
    assert {:error, :group_tenant_mismatch} = Operators.retire_from_outbox(payload)

    Client.put_group(project.salix_group_id, %{
      "tenant_id" => org.salix_tenant_id,
      "description" => "Kept as written"
    })

    assert {:ok, :retired} = Operators.retire_from_outbox(payload)
    assert gone?(beat)

    assert {:ok, %{"operator" => true, "description" => "Kept as written"}} =
             Client.get_group(project.salix_group_id)

    assert {:ok, :retired} = Operators.retire_from_outbox(payload)

    {:ok, plain} =
      Projects.create_project(org.id, %{"name" => "Plain"}, creator_user_id: owner.id)

    assert {:ok, :skipped} = Operators.retire_from_outbox(%{"project_id" => plain.id})

    assert {:ok, :skipped} =
             Operators.retire_from_outbox(%{"project_id" => SystemsRuntime.Proc.uuid()})
  end

  test "archiving queues retirement without writing Group", %{org: org, owner: owner} do
    project = hire!(org, owner) |> settle_create_rows!()
    beat = own(project, "beat")
    {:ok, archived} = Projects.archive_project(project)
    assert [_sync, _verify] = retire_rows(archived)

    updates = length(Client.calls(:update_group))
    assert {:ok, :retired} = Operators.retire_from_outbox(%{"project_id" => project.id})
    assert gone?(beat)
    assert length(Client.calls(:update_group)) == updates
  end

  test "pause writes Project and Group mark, rejects non-admin and plain Swarm, and resumes cleanly",
       %{org: org, owner: owner, lead: lead} do
    project = hire!(org, owner) |> settle_create_rows!()
    Client.put_group(project.salix_group_id, %{"tenant_id" => org.salix_tenant_id})

    assert {:error, :forbidden} = Operators.set_paused(org, project, lead, true)
    assert {:ok, %{"paused" => true}} = Operators.set_paused(org, project, owner, true)
    assert %Project{operator_paused_at: %DateTime{} = at} = Repo.get!(Project, project.id)
    assert {:ok, %{"operator" => true}} = Client.get_group(project.salix_group_id)

    assert {:ok, _} = Operators.set_paused(org, project, owner, true)
    assert Repo.get!(Project, project.id).operator_paused_at == at
    assert {:ok, %{"paused" => false}} = Operators.set_paused(org, project, owner, false)
    assert is_nil(Repo.get!(Project, project.id).operator_paused_at)

    {:ok, plain} =
      Projects.create_project(org.id, %{"name" => "Plain"}, creator_user_id: owner.id)

    assert {:error, :not_operator} = Operators.set_paused(org, plain, owner, true)
  end

  test "retire_page processes active, paused, and archived colleagues in id order, respects budgets, and resumes from cursor",
       %{org: org, owner: owner} do
    [first, second, third] =
      for name <- ~w(A B C) do
        project = hire!(org, owner, %{"name" => name}) |> settle_create_rows!()
        own(project, "beat")
        project
      end
      |> Enum.sort_by(& &1.id)

    {:ok, _} = Projects.archive_project(second)
    Client.put_group(third.salix_group_id, %{"tenant_id" => org.salix_tenant_id})
    {:ok, _} = Operators.set_paused(org, third, owner, true)

    assert {:error, :page_budget_exhausted} = Operators.retire_page(nil, 4_000)

    second_beat = Operators.schedule_id(second, "beat")
    Client.fail_delete(second_beat, :timeout)
    assert {:ok, %{processed: 1, next: next}} = Operators.retire_page(nil, 20_000)
    assert next == first.id
    assert gone?(Operators.schedule_id(first, "beat"))
    refute gone?(second_beat)

    Client.clear_fail_delete(second_beat)
    assert {:ok, %{processed: 2, next: nil}} = Operators.retire_page(first.id, 20_000)
    assert gone?(second_beat)
    assert gone?(Operators.schedule_id(third, "beat"))
    assert Enum.all?(Client.calls(:delete_agent_owned), fn {_id, _agent, t} -> t in 1..5_000 end)
  end

  test "retire_own_schedule and retire_page guard budget exhaustion before reread, late last delete, and empty page",
       %{org: org, owner: owner} do
    [first, second] =
      for name <- ~w(A B) do
        hire!(org, owner, %{"name" => name}) |> settle_create_rows!()
      end
      |> Enum.sort_by(& &1.id)

    beat = Operators.schedule_id(first, "beat")
    Client.on({:delete_agent_owned, beat}, fn -> SystemsClock.advance(4_500) end)

    assert {:error, {:transient, :page_budget_exhausted}} =
             Operators.retire_own_schedule(beat, router(first).salix_agent_id, deadline(4_000))

    assert Client.calls(:get_schedule) == []

    last = own(second, "probation")
    Client.on({:delete_agent_owned, last}, fn -> SystemsClock.advance(20_000) end)
    assert {:ok, %{processed: 1, next: next}} = Operators.retire_page(nil, 20_000)
    assert next == first.id
    assert gone?(last)
    assert {:error, :page_budget_exhausted} = Operators.retire_page(second.id, 0)
  end
end
