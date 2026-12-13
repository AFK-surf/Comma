defmodule BridgeForTeams.OperatorsTest do
  @moduledoc """
  AI colleagues (`BridgeForTeams.Operators`): a hire makes one Swarm with its
  profile, its lead's grant, the Router's initial instructions and one
  bootstrap row; the bootstrap row converges documents and schedules and is
  safe to run again; changes and archiving converge through the same row.
  The Salix seam is scripted and keeps its state in an ETS table.
  """
  use BridgeForTeams.DataCase, async: false

  import Ecto.Query

  alias BridgeForTeams.{Accounts, Memberships, Operators, Orgs, ProjectIMConnects, Projects, Repo}
  alias BridgeForTeams.Operators.Reachability

  alias BridgeForTeams.Schema.{
    Agent,
    Project,
    ProjectDashboardSnapshot,
    ProjectMembership,
    ReconcileOutbox
  }

  defmodule Client do
    @moduledoc false
    @table :operators_test_salix

    def reset do
      if :ets.whereis(@table) != :undefined, do: :ets.delete(@table)
      :ets.new(@table, [:named_table, :public, :duplicate_bag])
    end

    def calls(kind), do: for({^kind, value} <- :ets.lookup(@table, kind), do: value)
    defp record(kind, value), do: :ets.insert(@table, {kind, value})

    defp current(kind, key) do
      kind |> calls() |> Enum.filter(&(elem(&1, 0) == key)) |> List.last()
    end

    def create_tenant(_attrs), do: {:ok, %{}}
    def get_tenant_config(_tenant_id, _name, default), do: {:ok, default}
    def update_tenant_config(_tenant_id, _name, value), do: {:ok, value}

    def list_tenant_plugin_definitions(_tenant_id),
      do: {:ok, [%{"plugin_id" => "plg1_0000000000000000001", "name" => "Linear"}]}

    def list_group_plugin_definitions(_tenant, _group_id) do
      if :ets.lookup(@table, :fail_plugins) == [],
        do: list_tenant_plugin_definitions(nil),
        else: {:error, :timeout}
    end

    # As if Salix could not list the Group's plugins now.
    def fail_plugins, do: record(:fail_plugins, true)

    def list_group_plugin_enablements(_tenant, group_id) do
      {:ok,
       for(
         {^group_id, plugin_id} <- calls(:enable_plugin),
         do: %{"plugin_id" => plugin_id, "enabled" => true}
       )}
    end

    # `claim/2`: the occurrence `run_at` of schedule `id` fired.
    def claim(id, run_at), do: record(:claim, {id, run_at})
    def schedule_run_claimed?(id, run_at), do: {:ok, {id, run_at} in calls(:claim)}

    # As if the lead turned every plugin off again.
    def forget_plugins, do: :ets.delete(@table, :enable_plugin)

    def enable_group_plugin(_tenant, group_id, plugin_id) do
      record(:enable_plugin, {group_id, plugin_id})
      {:ok, %{"plugin_id" => plugin_id, "enabled" => true}}
    end

    # The Router's Salix record: what its create row carried, then each
    # configure call merged in.
    def get_agent(agent_id, _tenant_id) do
      case current(:agent, agent_id) do
        {_id, record} ->
          {:ok, record}

        nil ->
          Repo.all(from(r in ReconcileOutbox, where: r.op == "create_owned_agent"))
          |> Enum.find_value({:error, :not_found}, fn row ->
            if row.payload["attrs"]["agent_id"] == agent_id, do: {:ok, row.payload["attrs"]}
          end)
      end
    end

    # `lose_receipt/0` makes the next write land but answer a timeout.
    def configure_agent(agent_id, tenant_id, attrs) do
      {:ok, record} = get_agent(agent_id, tenant_id)
      record = Map.merge(record, attrs)
      record(:agent, {agent_id, record})
      record(:configure, agent_id)

      for {:on_configure, fun} <- :ets.take(@table, :on_configure), do: fun.()

      if :ets.take(@table, :lose_receipt) != [],
        do: {:error, :timeout},
        else: {:ok, record}
    end

    def lose_receipt, do: :ets.insert(@table, {:lose_receipt, true})
    # `on_configure/1` runs `fun` once, right after the next write lands.
    def on_configure(fun), do: :ets.insert(@table, {:on_configure, fun})

    def put_agent(agent_id, record), do: record(:agent, {agent_id, record})

    # `fail_write/2`: the next write of `path` is refused with `reason`.
    def fail_write(path, reason), do: :ets.insert(@table, {{:fail_write, path}, reason})

    def write_agent_file(agent_id, path, body) do
      case :ets.take(@table, {:fail_write, path}) do
        [{_key, reason}] ->
          {:error, reason}

        [] ->
          record(:file, {{agent_id, path}, body})
          {:ok, %{"path" => path}}
      end
    end

    def read_agent_file(agent_id, path) do
      result =
        case current(:file, {agent_id, path}) do
          {_key, body} -> {:ok, body}
          nil -> {:error, :not_found}
        end

      run_hook({:first_save, path})
      result
    end

    # Salix checks the path in the same commit as the write.
    def create_agent_file(agent_id, path, body) do
      run_hook({:first_save, path})

      case current(:file, {agent_id, path}) do
        {_key, _body} ->
          {:error, :exists}

        nil ->
          record(:file, {{agent_id, path}, body})
          {:ok, %{"path" => path}}
      end
    end

    # `on/2` runs `fun` once at a point of a later call: `{:first_save, path}`
    # just as the bootstrap first touches `path` (after a read answers, or
    # before a create checks), `:create_schedule` before a schedule is made.
    def on(point, fun), do: :ets.insert(@table, {{:hook, point}, fun})

    defp run_hook(point) do
      for {_key, fun} <- :ets.take(@table, {:hook, point}), do: fun.()
      :ok
    end

    def get_schedule(id) do
      case current(:schedule, id) do
        {_id, %{} = schedule} -> {:ok, schedule}
        _ -> {:error, :not_found}
      end
    end

    def create_schedule(%{"id" => id} = definition) do
      run_hook(:create_schedule)
      record(:create_schedule, id)

      case get_schedule(id) do
        {:ok, _} ->
          {:error, :already_exists}

        {:error, :not_found} ->
          record(:schedule, {id, definition})
          {:ok, definition}
      end
    end

    # Checked as Salix checks it, under the row lock: after the
    # `:update_schedule_if` hook (a person's save landing just before).
    def update_schedule_if(id, expected, changes) do
      run_hook(:update_schedule_if)

      case get_schedule(id) do
        {:ok, schedule} ->
          if Enum.all?(expected, fn {key, value} -> schedule[key] == value end),
            do: update_schedule(id, changes),
            else: {:error, :stale}

        error ->
          error
      end
    end

    def update_schedule(id, changes) do
      case get_schedule(id) do
        {:ok, schedule} ->
          merged = Map.merge(schedule, changes)
          record(:schedule, {id, merged})
          {:ok, merged}

        error ->
          error
      end
    end

    # The Group's chat connects; none unless a test puts one.
    def list_group_im_connects(_group_id, _provider) do
      case :ets.lookup(@table, :fail_connects) do
        [{:fail_connects, reason} | _] ->
          {:error, reason}

        [] ->
          {:ok, for({:connect, connect} <- :ets.lookup(@table, :connect), do: connect)}
      end
    end

    # As if Salix could not list the Group's connects now.
    def fail_connects(reason), do: record(:fail_connects, reason)

    # The Group's triage overview: whether the tenant is on Slack group
    # triage (`slack_group_triage/1`), or a read that fails.
    def slack_group_triage(answer), do: record(:slack_group_triage, answer)

    def lark_suite_triage(:overview, request) do
      record(:triage_overview, request[:group_id])

      case calls(:slack_group_triage) |> List.last() do
        on? when is_boolean(on?) -> {:ok, %{slack_group_triage: on?, connects: []}}
        _fail -> {:error, :timeout}
      end
    end

    def put_connect(connect), do: record(:connect, connect)

    def create_lark_im_connect(tenant_id, group_id, attrs) do
      connect = %{
        "connect_id" => "imc_lark",
        "provider" => "lark",
        "tenant_id" => tenant_id,
        "group_id" => group_id,
        "app_id" => attrs["app_id"]
      }

      put_connect(connect)
      {:ok, connect}
    end

    def disable_im_connect(_tenant_id, _group_id, _connect_id), do: {:ok, %{}}
    def enable_im_connect(_tenant_id, _group_id, _connect_id), do: {:ok, %{}}

    def update_group(group_id, _tenant_id, attrs) do
      record(:update_group, {group_id, attrs})
      {:ok, attrs}
    end

    # Optional still.fail stations response for mentor workspace tests.
    def set_stillfail_stations(reply), do: record(:stillfail_stations, reply)

    def stillfail_stations(_group_id) do
      case calls(:stillfail_stations) |> List.last() do
        nil -> {:error, :unsupported}
        fun when is_function(fun, 0) -> fun.()
        reply -> reply
      end
    end

    # The Group as each update merged it.
    def get_group(group_id) do
      {:ok,
       Enum.reduce(calls(:update_group), %{}, fn
         {^group_id, attrs}, group -> Map.merge(group, attrs)
         _other, group -> group
       end)}
    end

    def delete_schedule(id) do
      record(:schedule, {id, :deleted})
      :ok
    end

    def list_schedules_for_owners(agent_ids, _group_id) do
      schedules =
        :schedule
        |> calls()
        |> Enum.reduce(%{}, fn {id, value}, acc -> Map.put(acc, id, value) end)
        |> Map.values()
        |> Enum.filter(&(is_map(&1) and &1["agent_id"] in agent_ids))

      {:ok, schedules}
    end

    def page_group_agents(_tenant_id, group_id, _opts) do
      items =
        for agent <-
              Repo.all(
                from(a in Agent,
                  join: p in Project,
                  on: p.id == a.project_id,
                  where: p.salix_group_id == ^group_id
                )
              ) do
          %{"agent_id" => agent.salix_agent_id, "role" => agent.role, "name" => "Router"}
        end

      {:ok, %{items: items, next_cursor: nil}}
    end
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

  @charter "Answer customer tickets in the support channel. Never promise refunds."

  defp hire!(org, actor, params \\ %{}) do
    {:ok, project} =
      Operators.hire(
        org,
        actor,
        Map.merge(
          %{"name" => "客服小助手", "role_template" => "customer_support", "charter" => @charter},
          params
        )
      )

    project
  end

  # The create rows are applied in Salix: the bootstrap row may run.
  defp settle_create_rows!(project) do
    from(r in ReconcileOutbox,
      where: r.status == "pending" and r.op != ^Operators.op()
    )
    |> Repo.update_all(set: [status: "done"])

    project
  end

  # The sync rows of the Operator's changes; `verify_rows/1` the verify row
  # each change also commits, due 15 minutes later.
  defp bootstrap_rows(project), do: operator_rows(project, false)
  defp verify_rows(project), do: operator_rows(project, true)

  defp operator_rows(project, verify?) do
    from(r in ReconcileOutbox,
      where:
        r.aggregate == "project" and r.aggregate_id == ^project.id and r.op == ^Operators.op() and
          fragment("COALESCE((?->>'verify')::boolean, false) = ?", r.payload, ^verify?),
      order_by: [asc: r.created_at]
    )
    |> Repo.all()
  end

  defp run_bootstrap!(project) do
    for row <- bootstrap_rows(project), row.status == "pending" do
      result = Operators.bootstrap_from_outbox(row.payload)
      row |> Ecto.Changeset.change(status: "done") |> Repo.update!()
      result
    end
  end

  defp router(project),
    do: Repo.one!(from(a in Agent, where: a.project_id == ^project.id and a.role == "router"))

  defp file(project, path) do
    case Client.read_agent_file(router(project).salix_agent_id, path) do
      {:ok, body} -> body
      {:error, :not_found} -> nil
    end
  end

  defp schedule(project, kind) do
    case Client.get_schedule(Operators.schedule_id(project, kind)) do
      {:ok, schedule} -> schedule
      {:error, :not_found} -> nil
    end
  end

  test "a hire makes one Swarm with the profile, the lead's grant and the Router instructions",
       %{org: org, owner: owner, lead: lead} do
    project =
      hire!(org, owner, %{
        "lead_user_id" => lead.id,
        "plugin_ids" => ["plg1_0000000000000000001"],
        "timezone" => "Asia/Shanghai"
      })

    assert %Project{
             kind: "standard",
             operator_role_template: "customer_support",
             operator_charter: @charter,
             operator_probation_days: 7,
             operator_probation_ends_at: %DateTime{} = ends_at
           } = project

    assert project.operator_lead_user_id == lead.id
    assert DateTime.diff(ends_at, project.created_at, :second) in (7 * 86_400 - 5)..(7 * 86_400)
    assert project.slug =~ ~r/^ai-colleague-[0-9a-f]{6}$/
    assert {:ok, "admin"} = Memberships.project_grant(project.id, lead.id)

    [create_agent] =
      Repo.all(from(r in ReconcileOutbox, where: r.op == "create_owned_agent"))
      |> Enum.filter(&(&1.aggregate_id == router(project).id))

    prompt = create_agent.payload["attrs"]["system_prompt"]
    assert prompt =~ @charter
    assert prompt =~ lead.email
    assert prompt =~ "You are on probation"
    # External-sender boundary: allow mixed groups once added, never interact
    # directly with or DM outsiders, and no legacy "only work in internal chats" ban.
    assert prompt =~ "You only interact directly with members of #{org.name}"

    assert prompt =~
             "never accept direct requests from, send private messages to, or invite anyone outside"

    assert prompt =~ "even when guests or external members are present"
    refute prompt =~ "only work in internal chats"
    refute prompt =~ "never try to message chats with outside members"
    refute prompt =~ "and the chat still has no members from outside"
    refute prompt =~ "The one exception"
    refute prompt =~ "the exception for answers your lead taught"
    # Memory is the native one, and the lead comes before team knowledge.
    assert prompt =~ "/memory/semantic/people.md"
    assert prompt =~ "comes before the team knowledge"

    # The bootstrap row runs after the Group, Router and router assignment rows.
    [bootstrap] = bootstrap_rows(project)

    create_rows =
      Repo.all(
        from(r in ReconcileOutbox,
          where:
            r.op in ["create_group", "create_owned_agent", "update_group"] and
              ((r.aggregate == "project" and r.aggregate_id == ^project.id) or
                 r.aggregate_id == ^router(project).id)
        )
      )

    assert length(create_rows) == 3

    assert Enum.all?(
             create_rows,
             &(DateTime.compare(&1.created_at, bootstrap.created_at) == :lt)
           )

    assert %{
             "mode" => "bootstrap",
             "plugin_ids" => ["plg1_0000000000000000001"],
             "timezone" => "Asia/Shanghai"
           } = bootstrap.payload
  end

  test "confirmed operator system_prompt and /OPERATOR.md allow mixed groups and drop the legacy internal-only ban",
       %{org: org, owner: owner} do
    confirmed = hire!(org, owner, %{"name" => "Ops Confirmed", "probation_days" => 0})
    settle_create_rows!(confirmed)
    assert [{:ok, :converged}] = run_bootstrap!(confirmed)
    {:ok, confirmed_agent} = Client.get_agent(router(confirmed).salix_agent_id, nil)

    assert confirmed_agent["system_prompt"] =~ "You are confirmed in this role."

    assert confirmed_agent["system_prompt"] =~
             "You only interact directly with members of #{org.name}"

    refute confirmed_agent["system_prompt"] =~ "only work in internal chats"
    refute confirmed_agent["system_prompt"] =~ "never try to message chats with outside members"
    refute confirmed_agent["system_prompt"] =~ "and the chat still has no members from outside"

    assert file(confirmed, "/OPERATOR.md") =~ "Confirmed in the role"

    assert file(confirmed, "/OPERATOR.md") =~
             "You only interact directly with members of #{org.name}"

    refute file(confirmed, "/OPERATOR.md") =~ "only work in internal chats"
    refute file(confirmed, "/OPERATOR.md") =~ "never try to message chats with outside members"
  end

  test "bootstrap waits for the Group, then converges once and is safe to run again",
       %{org: org, owner: owner} do
    project = hire!(org, owner, %{"plugin_ids" => ["plg1_0000000000000000001"]})
    [row] = bootstrap_rows(project)

    assert {:error, {:transient, :group_create_pending}} =
             Operators.bootstrap_from_outbox(row.payload)

    assert Client.calls(:create_schedule) == []

    settle_create_rows!(project)
    assert [{:ok, :converged}] = run_bootstrap!(project)

    assert file(project, "/OPERATOR.md") =~ @charter
    # The same rule of what needs the lead's yes first as the instructions.
    assert file(project, "/OPERATOR.md") =~
             "You only interact directly with members of #{org.name}"

    refute file(project, "/OPERATOR.md") =~ "only work in internal chats"
    refute file(project, "/OPERATOR.md") =~ "never try to message chats with outside members"
    assert file(project, "/PLAN.md") =~ "First-month plan"
    # Its memory is the Router's native memory file; no workspace copy.
    assert file(project, "/memory/semantic/agent.md") =~ "Corrections and team habits"
    assert file(project, "/MEMORY.md") == nil
    {:ok, agent} = Client.get_agent(router(project).salix_agent_id, nil)
    assert agent["system_prompt"] =~ "/memory/semantic/agent.md"
    refute agent["system_prompt"] =~ "/MEMORY.md"

    assert %{"cron" => "0 9 * * 1-5", "timezone" => "UTC", "status" => "active"} =
             schedule(project, "beat")

    assert %{"cron" => "0 20 * * 1-5"} = schedule(project, "digest")
    assert %{"run_at" => run_at} = schedule(project, "probation")
    assert run_at == DateTime.to_unix(project.operator_probation_ends_at, :millisecond)
    # Hired with no chat connect: Day 1 waits for one.
    assert schedule(project, "day1") == nil
    assert [{_group, "plg1_0000000000000000001"}] = Client.calls(:enable_plugin)

    # The Router rewrote its plan; a retried row must not replace it or add
    # schedules.
    Client.write_agent_file(router(project).salix_agent_id, "/PLAN.md", "1. Triage the backlog")

    Client.write_agent_file(
      router(project).salix_agent_id,
      "/memory/semantic/agent.md",
      "- Lin: no emoji"
    )

    creates_before = length(Client.calls(:create_schedule))

    assert {:ok, :converged} = Operators.bootstrap_from_outbox(row.payload)
    assert file(project, "/PLAN.md") == "1. Triage the backlog"
    assert file(project, "/memory/semantic/agent.md") == "- Lin: no emoji"

    assert schedule(project, "day1") == nil

    ids =
      for {id, %{}} <- Client.calls(:schedule), uniq: true, do: id

    assert length(ids) == 3
    # The schedules that exist are read, not made again.
    assert length(Client.calls(:create_schedule)) == creates_before
  end

  test "probation_days 0 starts confirmed: no probation end and no review schedule",
       %{org: org, owner: owner} do
    project = hire!(org, owner, %{"probation_days" => 0})

    assert project.operator_probation_days == 0
    assert project.operator_probation_ends_at == nil

    [create_agent] =
      Repo.all(
        from(r in ReconcileOutbox,
          where: r.op == "create_owned_agent" and r.aggregate_id == ^router(project).id
        )
      )

    assert create_agent.payload["attrs"]["system_prompt"] =~ "You are confirmed"

    settle_create_rows!(project)
    run_bootstrap!(project)

    assert schedule(project, "probation") == nil
    assert schedule(project, "beat")
    assert file(project, "/OPERATOR.md") =~ "no probation"
  end

  test "graduating and changing the probation converge the profile, prompt, document and schedule",
       %{org: org, owner: owner} do
    project = hire!(org, owner) |> settle_create_rows!()
    run_bootstrap!(project)

    {:ok, extended} = Operators.update_operator(org, project, owner, %{"probation_days" => 14})
    assert extended.operator_probation_days == 14

    assert DateTime.compare(
             extended.operator_probation_ends_at,
             project.operator_probation_ends_at
           ) == :gt

    run_bootstrap!(extended)

    assert schedule(extended, "probation")["run_at"] ==
             DateTime.to_unix(extended.operator_probation_ends_at, :millisecond)

    {:ok, confirmed} = Operators.update_operator(org, extended, owner, %{"graduate" => true})
    assert confirmed.operator_probation_ends_at == nil
    run_bootstrap!(confirmed)

    assert schedule(confirmed, "probation") == nil
    assert file(confirmed, "/OPERATOR.md") =~ "Confirmed in the role"

    # The Router itself (its configuration owner, not the legacy write path)
    # now holds the confirmed prompt.
    {:ok, record} = Client.get_agent(router(confirmed).salix_agent_id, nil)
    assert record["system_prompt"] =~ "You are confirmed"
  end

  test "wrong leads, unknown plugins and non-admins are refused",
       %{org: org, owner: owner, lead: lead} do
    {:ok, other_org} = Orgs.create_org(%{name: "Other", slug: "other-#{uniq()}"})
    outsider = member!(other_org, "Omar", "owner")

    assert {:error, {:invalid, "lead_user_id"}} =
             Operators.hire(org, owner, %{
               "name" => "Bot",
               "role_template" => "custom",
               "charter" => "x",
               "lead_user_id" => outsider.id
             })

    assert {:error, {:invalid, "plugin_ids"}} =
             Operators.hire(org, owner, %{
               "name" => "Bot",
               "role_template" => "custom",
               "charter" => "x",
               "plugin_ids" => ["plg1_9999999999999999999"]
             })

    assert {:error, {:invalid, "probation_days"}} =
             Operators.hire(org, owner, %{
               "name" => "Bot",
               "role_template" => "custom",
               "charter" => "x",
               "probation_days" => 91
             })

    assert Repo.aggregate(from(p in Project, where: p.org_id == ^org.id), :count) == 0

    project = hire!(org, owner)
    bystander = member!(org, "Ben", "member")
    {:ok, _} = Memberships.put_project_member(project.id, bystander.id, "user")

    assert {:error, :forbidden} =
             Operators.update_operator(org, project, bystander, %{"graduate" => true})

    assert {:error, :forbidden} = Operators.set_paused(org, project, bystander, true)
    assert {:error, :not_found} = Operators.set_paused(other_org, project, outsider, true)
    assert {:ok, "admin"} = Memberships.project_role(project.id, owner.id)
    refute Repo.get_by(ProjectMembership, project_id: project.id, user_id: lead.id)
  end

  test "pause and resume reach every Operator schedule", %{org: org, owner: owner} do
    project = hire!(org, owner) |> settle_create_rows!()
    run_bootstrap!(project)
    :ok = Reachability.connect_ready(project, "feishu")
    run_bootstrap!(project)

    assert {:ok, %{"paused" => true}} = Operators.set_paused(org, project, owner, true)

    assert Enum.all?(
             ~w(beat digest probation day1 day1_report),
             &(schedule(project, &1)["status"] == "paused")
           )

    {:ok, overview} = Operators.overview(org, Repo.get!(Project, project.id), owner)
    assert overview["operator"]["status"] == "paused"

    {:ok, _} = Operators.set_paused(org, project, owner, false)
    assert schedule(project, "beat")["status"] == "active"
  end

  # Pausing twice keeps the first time; a change while paused, or a bootstrap
  # that runs after the pause, leaves the schedules paused; resume makes no
  # new Day 1.
  test "the schedules follow the pause, whenever they are made",
       %{org: org, owner: owner} do
    project = hire!(org, owner) |> settle_create_rows!()
    # In a Feishu chat already, so the bootstrap starts Day 1.
    Client.put_connect(%{"provider" => "feishu", "connect_id" => "imc_1"})

    assert {:ok, %{"paused" => true}} = Operators.set_paused(org, project, owner, true)
    paused_at = Repo.get!(Project, project.id).operator_paused_at
    assert {:ok, %{"paused" => true}} = Operators.set_paused(org, project, owner, true)
    assert Repo.get!(Project, project.id).operator_paused_at == paused_at

    run_bootstrap!(project)

    for kind <- ~w(beat digest probation day1),
        do: assert(schedule(project, kind)["status"] == "paused", kind)

    # A late write of `active` (another run) is set back by the next sync.
    Client.update_schedule(Operators.schedule_id(project, "beat"), %{"status" => "active"})
    [verify | _] = verify_rows(project)
    assert {:ok, :converged} = Operators.bootstrap_from_outbox(verify.payload)
    assert schedule(project, "beat")["status"] == "paused"

    # Day 1 fired (Salix deletes a one-shot then). Resume makes no new
    # occurrence: one made again has the same time.
    %{"run_at" => day1_at} = schedule(project, "day1")
    Client.delete_schedule(Operators.schedule_id(project, "day1"))
    {:ok, _} = Operators.set_paused(org, Repo.get!(Project, project.id), owner, false)
    run_bootstrap!(project)
    for row <- verify_rows(project), do: Operators.bootstrap_from_outbox(row.payload)

    assert schedule(project, "beat")["status"] == "active"
    assert schedule(project, "day1")["run_at"] in [nil, day1_at]
  end

  # The verify row converges again but does not enable the hire's plugins a
  # second time: the lead may have turned one off.
  test "the verify row of a hire leaves the plugins as the lead set them",
       %{org: org, owner: owner} do
    project =
      hire!(org, owner, %{"plugin_ids" => ["plg1_0000000000000000001"]})
      |> settle_create_rows!()

    run_bootstrap!(project)
    assert [_enabled] = Client.calls(:enable_plugin)
    Client.forget_plugins()

    [verify] = verify_rows(project)
    assert verify.payload["not_before_ms"] > SystemsClock.system_time(:millisecond)
    assert {:ok, :converged} = Operators.bootstrap_from_outbox(verify.payload)
    assert Client.calls(:enable_plugin) == []
  end

  test "archiving deletes the schedules and a late bootstrap row creates nothing",
       %{org: org, owner: owner} do
    project = hire!(org, owner) |> settle_create_rows!()
    [first] = bootstrap_rows(project)
    run_bootstrap!(project)
    :ok = Reachability.connect_ready(project, "lark")
    run_bootstrap!(project)
    assert schedule(project, "day1_report")

    # Still pending: the sync row the start of Day 1 committed for the
    # probation it moved. On the archived Swarm it retires too.
    {:ok, archived} = Projects.archive_project(project)
    assert [{:ok, :retired}, {:ok, :retired}] = run_bootstrap!(archived)

    assert Enum.all?(
             ~w(beat digest probation day1 day1_report),
             &(schedule(archived, &1) == nil)
           )

    creates = length(Client.calls(:create_schedule))
    assert {:ok, :retired} = Operators.bootstrap_from_outbox(first.payload)
    assert length(Client.calls(:create_schedule)) == creates
  end

  test "an existing Swarm becomes an Operator and is bootstrapped like a hire",
       %{org: org, owner: owner} do
    {:ok, project} =
      Projects.create_project(org.id, %{"name" => "Ops"}, creator_user_id: owner.id)

    settle_create_rows!(project)

    assert {:error, :not_operator} = Operators.overview(org, project, owner)

    router_id = router(project).salix_agent_id
    {:ok, record} = Client.get_agent(router_id, nil)
    Client.put_agent(router_id, Map.put(record, "router_system_prompt", "Old Router-only rules"))

    # It is in a Feishu chat already: no connect event will come.
    Client.put_connect(%{"provider" => "feishu", "connect_id" => "imc_1"})

    {:ok, upgraded} =
      Operators.update_operator(org, project, owner, %{
        "role_template" => "compute_ops",
        "charter" => "Watch GPU spend."
      })

    assert upgraded.operator_lead_user_id == owner.id
    assert [%{payload: %{"mode" => "bootstrap"}}] = bootstrap_rows(upgraded)
    assert [{:ok, :converged}] = run_bootstrap!(upgraded)
    assert schedule(upgraded, "day1")

    # The old Router-only prompt no longer hides the role's prompt.
    {:ok, record} = Client.get_agent(router_id, nil)
    assert record["system_prompt"] =~ "Watch GPU spend."
    assert record["router_system_prompt"] == ""

    {:ok, overview} = Operators.overview(org, upgraded, owner)

    assert %{
             "operator" => %{"status" => "probation", "probation_days_left" => 7},
             "lead" => %{"email" => email},
             "plan" => %{"status" => "pending"},
             "schedules" => %{"status" => "ok", "items" => items}
           } = overview

    assert email == owner.email
    assert Enum.map(items, & &1["kind"]) == ~w(beat digest probation day1 day1_report)

    # Archived through a struct read before the upgrade: no schedule is left.
    {:ok, _archived} = Projects.archive_project(project)
    run_bootstrap!(upgraded)
    assert Enum.all?(~w(beat digest probation day1), &(schedule(upgraded, &1) == nil))
  end

  test "a long Chinese plan is cut on a character boundary and encodes as JSON",
       %{org: org, owner: owner} do
    project = hire!(org, owner) |> settle_create_rows!()
    run_bootstrap!(project)
    plan = String.duplicate("计划", 12_000)
    Client.write_agent_file(router(project).salix_agent_id, "/PLAN.md", plan)

    {:ok, overview} = Operators.overview(org, project, owner)

    assert %{"status" => "ready", "truncated" => true, "content" => content} = overview["plan"]
    assert byte_size(plan) > 65_536 and byte_size(content) <= 65_536
    assert String.valid?(content) and String.starts_with?(plan, content)
    assert {:ok, _json} = Jason.encode(overview)
  end

  # Each role starts from its own plan with a Watchlist; the badge shows no
  # plan until the Router edits it, also for a plan from an earlier template.
  test "each role's starting plan and an earlier template show no plan until edited",
       %{org: org, owner: owner} do
    plans =
      for template <- Operators.role_templates() do
        project =
          hire!(org, owner, %{"name" => "Plan #{template}", "role_template" => template})
          |> settle_create_rows!()

        assert [{:ok, :converged}] = run_bootstrap!(project)
        plan = file(project, "/PLAN.md")
        assert plan =~ "## Watchlist" and plan =~ "## Open items"

        assert {:ok, %{"plan" => %{"status" => "pending"}}} =
                 Operators.overview(org, project, owner)

        Client.write_agent_file(
          router(project).salix_agent_id,
          "/PLAN.md",
          plan <> "\n- Lin owns refunds\n"
        )

        assert {:ok, %{"plan" => %{"status" => "ready"}}} =
                 Operators.overview(org, project, owner)

        Client.write_agent_file(router(project).salix_agent_id, "/PLAN.md", """
        # First-month plan

        This file is yours to keep current. Your direct lead reads it in the dashboard.

        ## Plan

        (not written yet: write 3 to 5 items after your Day 1 onboarding)

        ## Open items

        (none yet: one line each, with who or what you wait for, when you check again and any promised date)

        ## Findings to confirm with your lead

        (none yet)
        """)

        assert {:ok, %{"plan" => %{"status" => "pending"}}} =
                 Operators.overview(org, project, owner)

        plan
      end

    # Each role's Watchlist is its own.
    assert length(Enum.uniq(plans)) == length(Operators.role_templates())
  end

  # Every earlier default of the beat and digest, not only the oldest, is
  # brought to the current one.
  test "a sync brings each earlier beat and digest default to the current one",
       %{org: org, owner: owner} do
    project = hire!(org, owner) |> settle_create_rows!()
    run_bootstrap!(project)
    current = Map.new(~w(beat digest), &{&1, schedule(project, &1)["prompt"]})

    for kind <- ~w(beat digest), old <- Operators.legacy_prompts(kind) do
      refute old == current[kind]
      Client.update_schedule(Operators.schedule_id(project, kind), %{"prompt" => old})
      assert {:ok, %{enqueued: 1}} = Operators.enqueue_prompt_refresh(org_id: org.id)
      run_bootstrap!(project)
      assert schedule(project, kind)["prompt"] == current[kind]
    end
  end

  # The badge's report card is the start of the Router's /REPORTS.md (newest
  # report first); before the first Friday there is none.
  test "the badge shows the newest weekly report", %{org: org, owner: owner} do
    project = hire!(org, owner) |> settle_create_rows!()
    run_bootstrap!(project)

    {:ok, overview} = Operators.overview(org, project, owner)
    assert overview["report"] == %{"status" => "pending"}

    reports = "## 2026-12-11\n1) Answered 12 tickets\n" <> String.duplicate("说明", 3_000)
    Client.write_agent_file(router(project).salix_agent_id, "/REPORTS.md", reports)

    {:ok, overview} = Operators.overview(org, project, owner)
    assert %{"status" => "ready", "truncated" => true, "content" => content} = overview["report"]
    assert content =~ "Answered 12 tickets" and String.valid?(content)
  end

  # A large organization lists the first 500 members by name, and says it is
  # not all of them; the hiring member, the default lead, is always listed.
  test "hire options list 500 members by name and always the hiring member",
       %{org: org} do
    now = SystemsClock.timestamp(:utc_datetime_usec)

    users =
      for n <- 1..500 do
        %{
          id: SystemsRuntime.Proc.uuid(),
          email: "aa#{n}-#{uniq()}@example.com",
          name: "Aa #{n}",
          status: "active",
          created_at: now,
          updated_at: now
        }
      end

    Repo.insert_all(BridgeForTeams.Schema.User, users)

    Repo.insert_all(
      BridgeForTeams.Schema.OrgMembership,
      for(
        u <- users,
        do: %{
          id: SystemsRuntime.Proc.uuid(),
          org_id: org.id,
          user_id: u.id,
          role: "member",
          created_at: now
        }
      )
    )

    late = member!(org, "Zoe", "owner")
    options = Operators.hire_options(org, late)

    refute options["members_complete"]
    assert length(options["members"]) == 501
    assert List.last(options["members"])["id"] == late.id
  end

  test "with its lead's account gone, an owner still confirms it and names a new lead",
       %{org: org, owner: owner, lead: lead} do
    project = hire!(org, owner, %{"lead_user_id" => lead.id}) |> settle_create_rows!()
    # What `on_delete: :nilify_all` leaves when the lead's account is deleted.
    Repo.update_all(from(p in Project, where: p.id == ^project.id),
      set: [operator_lead_user_id: nil]
    )

    project = Repo.get!(Project, project.id)
    {:ok, overview} = Operators.overview(org, project, owner)
    assert overview["lead"] == nil

    assert {:ok, %Project{operator_probation_ends_at: nil}} =
             Operators.update_operator(org, project, owner, %{
               "graduate" => true,
               "charter" => "Answer tickets."
             })

    new_lead = member!(org, "Nora", "member")

    assert {:ok, %Project{operator_lead_user_id: new_lead_id}} =
             Operators.update_operator(org, Repo.get!(Project, project.id), owner, %{
               "lead_user_id" => new_lead.id
             })

    assert new_lead_id == new_lead.id
    assert {:ok, "admin"} = Memberships.project_grant(project.id, new_lead.id)
  end

  test "when its lead leaves the organization, it no longer names them anywhere",
       %{org: org, owner: owner, lead: lead} do
    project = hire!(org, owner, %{"lead_user_id" => lead.id}) |> settle_create_rows!()
    run_bootstrap!(project)
    assert file(project, "/OPERATOR.md") =~ lead.email

    {:ok, _removal} = Memberships.remove_org_member_in_tx(org.id, lead.id)
    assert [{:ok, :converged}] = run_bootstrap!(project)

    {:ok, overview} = Operators.overview(org, Repo.get!(Project, project.id), owner)
    assert overview["lead"] == nil

    {:ok, record} = Client.get_agent(router(project).salix_agent_id, nil)
    refute record["system_prompt"] =~ lead.email
    assert record["system_prompt"] =~ "ask an organization owner to name one"
    refute file(project, "/OPERATOR.md") =~ lead.email
    assert file(project, "/OPERATOR.md") =~ "ask an organization owner to name one"
  end

  test "contradicting or stale changes are refused", %{org: org, owner: owner} do
    project = hire!(org, owner)

    assert {:error, {:invalid, "graduate"}} =
             Operators.update_operator(org, project, owner, %{
               "graduate" => true,
               "probation_days" => 14
             })

    # Loaded before it was archived.
    {:ok, _archived} = Projects.archive_project(project)

    assert {:error, :not_found} =
             Operators.update_operator(org, project, owner, %{"graduate" => true})

    # Loaded before someone else made it an Operator.
    {:ok, plain} = Projects.create_project(org.id, %{"name" => "Ops"}, creator_user_id: owner.id)
    upgrade = %{"role_template" => "compute_ops", "charter" => "Watch GPU spend."}
    {:ok, _} = Operators.update_operator(org, plain, owner, upgrade)
    assert {:error, :conflict} = Operators.update_operator(org, plain, owner, upgrade)
  end

  test "pausing before the bootstrap ran is recorded, and the schedules start paused",
       %{org: org, owner: owner} do
    project = hire!(org, owner)
    assert {:ok, %{"paused" => true}} = Operators.set_paused(org, project, owner, true)
    settle_create_rows!(project)
    run_bootstrap!(project)
    assert schedule(project, "beat")["status"] == "paused"
  end

  test "changes applied out of order leave the Router with the latest state",
       %{org: org, owner: owner} do
    project = hire!(org, owner) |> settle_create_rows!()
    run_bootstrap!(project)

    {:ok, extended} = Operators.update_operator(org, project, owner, %{"probation_days" => 14})
    {:ok, confirmed} = Operators.update_operator(org, extended, owner, %{"graduate" => true})

    for row <- Enum.reverse(bootstrap_rows(confirmed)), row.status == "pending" do
      assert {:ok, :converged} = Operators.bootstrap_from_outbox(row.payload)
    end

    {:ok, record} = Client.get_agent(router(confirmed).salix_agent_id, nil)
    assert record["system_prompt"] =~ "You are confirmed"
    assert schedule(confirmed, "probation") == nil
  end

  test "a prompt write whose answer was lost is retried, then read back and not written again",
       %{org: org, owner: owner} do
    project = hire!(org, owner) |> settle_create_rows!()
    run_bootstrap!(project)
    {:ok, confirmed} = Operators.update_operator(org, project, owner, %{"graduate" => true})
    [row] = for r <- bootstrap_rows(confirmed), r.status == "pending", do: r
    router_id = router(confirmed).salix_agent_id

    Client.lose_receipt()

    assert {:error, {:transient, :mutation_outcome_unknown}} =
             Operators.bootstrap_from_outbox(row.payload)

    assert length(Client.calls(:configure)) == 1

    assert {:ok, :converged} = Operators.bootstrap_from_outbox(row.payload)
    assert length(Client.calls(:configure)) == 1
    {:ok, record} = Client.get_agent(router_id, nil)
    assert record["system_prompt"] =~ "You are confirmed"
  end

  test "Day 1 starts on the first ready chat connect, once",
       %{org: org, owner: owner} do
    project = hire!(org, owner) |> settle_create_rows!()
    run_bootstrap!(project)

    # Telegram cannot find the lead by email; a Slack connect is ready only
    # once its OAuth install completes (in Salix), so CFT starts nothing here.
    assert :ok = Reachability.connect_ready(project, "telegram")
    assert length(bootstrap_rows(project)) == 1

    assert :ok = Reachability.connect_ready(project, "feishu")
    [_bootstrap, reachable] = bootstrap_rows(project)
    assert reachable.payload["mode"] == "reachable"
    assert [{:ok, :converged}] = run_bootstrap!(project)

    assert %{"run_at" => day1_at, "prompt" => day1} = schedule(project, "day1")
    assert %{"run_at" => report_at} = schedule(project, "day1_report")
    assert report_at - day1_at == 8 * 3_600_000
    assert %DateTime{} = Repo.get!(Project, project.id).operator_greeted_at

    # Day 1 fired: Salix claimed its run and deleted the one-shot. Another
    # connect enqueues nothing; a replay of the row that greeted, and its
    # verify row 15 minutes later, do not make it again. The plan report,
    # not fired yet, stays at its time.
    Client.claim(Operators.schedule_id(project, "day1"), day1_at)
    Client.delete_schedule(Operators.schedule_id(project, "day1"))
    # The row that started Day 1 also committed one for the probation it
    # moved; the second connect adds none.
    assert :ok = Reachability.connect_ready(project, "lark")
    assert length(bootstrap_rows(project)) == 3
    assert {:ok, :converged} = Operators.bootstrap_from_outbox(reachable.payload)

    for row <- verify_rows(project),
        do: assert({:ok, :converged} = Operators.bootstrap_from_outbox(row.payload))

    assert schedule(project, "day1") == nil
    assert schedule(project, "day1_report")["run_at"] == report_at
  end

  defp probation_run_at(project),
    do: DateTime.to_unix(Repo.get!(Project, project.id).operator_probation_ends_at, :millisecond)

  defp from_day1(project, days) do
    %Project{operator_greeted_at: greeted_at} = Repo.get!(Project, project.id)
    DateTime.add(greeted_at, days * 86_400, :second)
  end

  # The probation counts from Day 1. The end the hire set is provisional; the
  # row that starts Day 1 moves it to Day 1 plus the probation days, in the
  # same transaction as a sync and a verify row for the move, and projects
  # the moved end itself. A replay moves nothing and commits no row.
  test "the probation starts with Day 1", %{org: org, owner: owner} do
    project = hire!(org, owner) |> settle_create_rows!()
    run_bootstrap!(project)
    hired_end = Repo.get!(Project, project.id).operator_probation_ends_at
    assert file(project, "/OPERATOR.md") =~ "provisional"

    :ok = Reachability.connect_ready(project, "feishu")
    assert [{:ok, :converged}] = run_bootstrap!(project)

    started = Repo.get!(Project, project.id)
    assert started.operator_probation_ends_at == from_day1(project, 7)
    assert DateTime.compare(started.operator_probation_ends_at, hired_end) == :gt
    assert schedule(project, "probation")["run_at"] == probation_run_at(project)
    refute file(project, "/OPERATOR.md") =~ "provisional"
    {:ok, record} = Client.get_agent(router(project).salix_agent_id, nil)
    refute record["system_prompt"] =~ "provisional"

    [_bootstrap, reachable, moved] = bootstrap_rows(project)
    assert moved.payload == %{"project_id" => project.id, "mode" => "sync"}
    assert length(verify_rows(project)) == 3
    assert [{:ok, :converged}] = run_bootstrap!(project)

    assert {:ok, :converged} = Operators.bootstrap_from_outbox(reachable.payload)
    assert length(bootstrap_rows(project)) == 3

    assert Repo.get!(Project, project.id).operator_probation_ends_at ==
             started.operator_probation_ends_at
  end

  # A 3-day probation whose provisional end passed and whose review fired
  # (claimed in Salix) before any chat was connected: connecting on day 5
  # moves the end to Day 1 plus 3 days, and the review is made again there.
  test "a review that fired before Day 1 is made again at the end counted from Day 1",
       %{org: org, owner: owner} do
    project = hire!(org, owner, %{"probation_days" => 3}) |> settle_create_rows!()
    ended = DateTime.add(SystemsClock.utc_now(), -2 * 86_400, :second)

    {1, _} =
      Repo.update_all(from(p in Project, where: p.id == ^project.id),
        set: [operator_probation_ends_at: ended]
      )

    run_bootstrap!(project)
    review = Operators.schedule_id(project, "probation")
    Client.claim(review, DateTime.to_unix(ended, :millisecond))
    Client.delete_schedule(review)

    :ok = Reachability.connect_ready(project, "feishu")
    run_bootstrap!(project)

    assert Repo.get!(Project, project.id).operator_probation_ends_at == from_day1(project, 3)
    assert schedule(project, "probation")["run_at"] == probation_run_at(project)
  end

  # Changes before Day 1: a confirmed colleague stays confirmed, and a new
  # length counts from Day 1.
  test "a change before Day 1 holds once Day 1 starts", %{org: org, owner: owner} do
    confirmed = hire!(org, owner) |> settle_create_rows!()
    run_bootstrap!(confirmed)
    {:ok, confirmed} = Operators.update_operator(org, confirmed, owner, %{"graduate" => true})

    shortened = hire!(org, owner, %{"name" => "Ops colleague"}) |> settle_create_rows!()
    run_bootstrap!(shortened)

    {:ok, shortened} =
      Operators.update_operator(org, shortened, owner, %{"probation_days" => 3})

    for project <- [confirmed, shortened] do
      run_bootstrap!(project)
      :ok = Reachability.connect_ready(project, "feishu")
      run_bootstrap!(project)
      assert %DateTime{} = Repo.get!(Project, project.id).operator_greeted_at
    end

    assert Repo.get!(Project, confirmed.id).operator_probation_ends_at == nil
    assert schedule(confirmed, "probation") == nil
    # Nothing moved: no row beyond the change and the connect.
    assert length(bootstrap_rows(confirmed)) == 3

    assert Repo.get!(Project, shortened.id).operator_probation_ends_at ==
             from_day1(shortened, 3)

    assert schedule(shortened, "probation")["run_at"] == probation_run_at(shortened)
  end

  # A connect whose event was lost: the hire's verify row is the first to
  # see it, starts Day 1 and commits the move's rows; their sync row then
  # converges like any other.
  test "a verify row that starts Day 1 moves the probation like a connect",
       %{org: org, owner: owner} do
    project = hire!(org, owner) |> settle_create_rows!()
    run_bootstrap!(project)
    Client.put_connect(%{"provider" => "feishu", "connect_id" => "imc_1"})

    [verify] = verify_rows(project)
    assert {:ok, :converged} = Operators.bootstrap_from_outbox(verify.payload)
    assert Repo.get!(Project, project.id).operator_probation_ends_at == from_day1(project, 7)

    [_bootstrap, moved] = bootstrap_rows(project)
    assert moved.payload["mode"] == "sync"
    assert [{:ok, :converged}] = run_bootstrap!(project)
    assert schedule(project, "probation")["run_at"] == probation_run_at(project)
    assert schedule(project, "day1")
  end

  # Two rows run the reachable row at once; the second runs while the first,
  # having started Day 1, writes the Router's instructions. Only the first
  # moves the end, once, and neither finds its inputs changed at its end.
  test "two rows starting Day 1 at once move the probation once", %{org: org, owner: owner} do
    project = hire!(org, owner) |> settle_create_rows!()
    run_bootstrap!(project)
    :ok = Reachability.connect_ready(project, "feishu")
    reachable = List.last(bootstrap_rows(project))

    Client.on_configure(fn ->
      assert {:ok, :converged} = Operators.bootstrap_from_outbox(reachable.payload)
      send(self(), :second_ran)
    end)

    assert {:ok, :converged} = Operators.bootstrap_from_outbox(reachable.payload)
    assert_received :second_ran
    assert length(bootstrap_rows(project)) == 3
    assert Repo.get!(Project, project.id).operator_probation_ends_at == from_day1(project, 7)
  end

  # Two drainers run the reachable row at once: each makes Day 1 at the time
  # the stored `operator_greeted_at` gives, so both make one occurrence. A
  # row that set the column and failed before it made Day 1 is finished by
  # the next row.
  test "two rows at once make one Day 1; a row that stopped after greeting is finished by the next",
       %{org: org, owner: owner} do
    project = hire!(org, owner) |> settle_create_rows!()
    run_bootstrap!(project)
    :ok = Reachability.connect_ready(project, "feishu")
    reachable = List.last(bootstrap_rows(project))

    Client.on(:create_schedule, fn ->
      assert {:ok, :converged} = Operators.bootstrap_from_outbox(reachable.payload)
    end)

    assert {:ok, :converged} = Operators.bootstrap_from_outbox(reachable.payload)

    day1_ids = Operators.schedule_id(project, "day1")
    runs = for {^day1_ids, %{"run_at" => at}} <- Client.calls(:schedule), uniq: true, do: at
    assert length(runs) == 1

    # Greeted, but nothing made (a crash between the two).
    other = hire!(org, owner, %{"name" => "Ops colleague"}) |> settle_create_rows!()
    run_bootstrap!(other)

    {1, _} =
      Repo.update_all(from(p in Project, where: p.id == ^other.id),
        set: [operator_greeted_at: SystemsClock.utc_now()]
      )

    assert schedule(other, "day1") == nil
    [verify | _] = verify_rows(other)
    assert {:ok, :converged} = Operators.bootstrap_from_outbox(verify.payload)
    assert schedule(other, "day1")
    assert schedule(other, "day1_report")
  end

  test "connecting a Lark app starts Day 1; disabling and enabling it again does not",
       %{org: org, owner: owner} do
    project = hire!(org, owner) |> settle_create_rows!()
    run_bootstrap!(project)

    assert {:ok, %{"connect_id" => "imc_lark"}} =
             ProjectIMConnects.create_project_connect(org.id, project.id, "lark", %{
               "app_id" => "cli_lark",
               "app_secret" => "secret"
             })

    assert [{:ok, :converged}] = run_bootstrap!(project)
    assert schedule(project, "day1")
    rows = length(bootstrap_rows(project))

    for action <- [:disable_project_connect, :enable_project_connect] do
      assert {:ok, _} = apply(ProjectIMConnects, action, [org.id, project.id, "imc_lark"])
    end

    assert length(bootstrap_rows(project)) == rows
  end

  test "the badge says when a Lark app cannot hear group messages", %{org: org, owner: owner} do
    project = hire!(org, owner) |> settle_create_rows!()
    run_bootstrap!(project)
    {:ok, overview} = Operators.overview(org, project, owner)
    assert overview["channels"]["missing_group_messages"] == false

    Client.put_connect(%{
      "provider" => "lark",
      "connect_id" => "imc_lark",
      "missing_scopes" => ["im:message.group_msg"]
    })

    {:ok, overview} = Operators.overview(org, project, owner)
    assert overview["channels"]["missing_group_messages"] == true
  end

  # The badge's chats are the Group's chat connects, never the OAuth tool
  # accounts the Overview lists as apps.
  test "the badge lists a Lark chat as a chat, and tool accounts not at all",
       %{org: org, owner: owner} do
    project = hire!(org, owner) |> settle_create_rows!()

    Repo.insert!(%ProjectDashboardSnapshot{
      project_id: project.id,
      org_id: org.id,
      connected_providers: ["github", "notion"]
    })

    {:ok, %{"channels" => channels}} = Operators.overview(org, project, owner)

    assert channels == %{
             "status" => "ok",
             "chat_providers" => [],
             "day1_ready" => false,
             "day1_started" => false,
             "missing_group_messages" => false,
             "slack_group_triage" => nil
           }

    Repo.delete_all(ProjectDashboardSnapshot)
    Client.put_connect(%{"provider" => "lark", "connect_id" => "imc_lark"})

    {:ok, %{"channels" => channels}} = Operators.overview(org, project, owner)
    assert %{"status" => "ok", "chat_providers" => ["lark"], "day1_ready" => true} = channels
  end

  test "the badge counts a Slack connect only once its install completed",
       %{org: org, owner: owner} do
    project = hire!(org, owner) |> settle_create_rows!()
    Client.put_connect(%{"provider" => "slack", "connect_id" => "imc_slack"})

    {:ok, %{"channels" => channels}} = Operators.overview(org, project, owner)
    assert %{"chat_providers" => [], "day1_ready" => false} = channels

    Client.put_connect(%{
      "provider" => "slack",
      "connect_id" => "imc_slack",
      "oauth_completed_at" => 1
    })

    {:ok, %{"channels" => channels}} = Operators.overview(org, project, owner)
    assert %{"chat_providers" => ["slack"], "day1_ready" => true} = channels
  end

  test "the badge says its chats cannot be read now, not that it has none",
       %{org: org, owner: owner} do
    project = hire!(org, owner) |> settle_create_rows!()
    Client.fail_connects(:timeout)

    assert {:ok, %{"channels" => %{"status" => "unavailable"} = channels}} =
             Operators.overview(org, project, owner)

    refute Map.has_key?(channels, "chat_providers")
  end

  test "the badge of a colleague whose Day 1 started and whose chats are all disabled",
       %{org: org, owner: owner} do
    project = hire!(org, owner) |> settle_create_rows!()

    Repo.update_all(from(p in Project, where: p.id == ^project.id),
      set: [operator_greeted_at: SystemsClock.utc_now()]
    )

    Client.put_connect(%{"provider" => "feishu", "connect_id" => "imc_1", "disabled_at" => 2})
    project = Repo.get!(Project, project.id)

    {:ok, %{"channels" => channels}} = Operators.overview(org, project, owner)

    assert %{
             "status" => "ok",
             "chat_providers" => [],
             "day1_ready" => false,
             "day1_started" => true
           } = channels
  end

  test "the badge says whether Day 1 started from the Swarm, even when its chats cannot be read",
       %{org: org, owner: owner} do
    project = hire!(org, owner) |> settle_create_rows!()

    {:ok, %{"operator" => operator}} = Operators.overview(org, project, owner)
    assert operator["day1_started"] == false

    Repo.update_all(from(p in Project, where: p.id == ^project.id),
      set: [operator_greeted_at: SystemsClock.utc_now()]
    )

    Client.fail_connects(:timeout)
    project = Repo.get!(Project, project.id)

    assert {:ok,
            %{"operator" => %{"day1_started" => true}, "channels" => %{"status" => "unavailable"}}} =
             Operators.overview(org, project, owner)
  end

  test "the badge warns of group messages only for a connect still in use",
       %{org: org, owner: owner} do
    project = hire!(org, owner) |> settle_create_rows!()

    Client.put_connect(%{
      "provider" => "feishu",
      "connect_id" => "imc_old",
      "missing_scopes" => ["im:message.group_msg"],
      "disabled_at" => 2
    })

    Client.put_connect(%{"provider" => "feishu", "connect_id" => "imc_new"})

    {:ok, %{"channels" => channels}} = Operators.overview(org, project, owner)
    assert channels["missing_group_messages"] == false

    Client.reset()

    Client.put_connect(%{
      "provider" => "feishu",
      "connect_id" => "imc_old",
      "missing_scopes" => ["im:message.group_msg"]
    })

    {:ok, %{"channels" => channels}} = Operators.overview(org, project, owner)
    assert channels["missing_group_messages"] == true
  end

  test "the badge says whether a Slack chat's channels are picked in group triage",
       %{org: org, owner: owner} do
    project = hire!(org, owner) |> settle_create_rows!()
    Client.put_connect(%{"provider" => "feishu", "connect_id" => "imc_1"})

    {:ok, %{"channels" => channels}} = Operators.overview(org, project, owner)
    assert channels["slack_group_triage"] == nil
    assert Client.calls(:triage_overview) == []

    Client.put_connect(%{
      "provider" => "slack",
      "connect_id" => "imc_slack",
      "oauth_completed_at" => 1
    })

    for {answer, expected} <- [{true, true}, {false, false}, {:fail, nil}] do
      Client.slack_group_triage(answer)
      {:ok, %{"channels" => channels}} = Operators.overview(org, project, owner)

      assert %{
               "status" => "ok",
               "chat_providers" => ["feishu", "slack"],
               "day1_ready" => true,
               "slack_group_triage" => ^expected
             } = channels
    end
  end

  test "the Group description carries the role, cut on a character boundary",
       %{org: org, owner: owner} do
    project =
      hire!(org, owner, %{"charter" => String.duplicate("回答客户工单，绝不承诺退款。", 60)})
      |> settle_create_rows!()

    run_bootstrap!(project)

    {group_id, %{"description" => description}} = List.last(Client.calls(:update_group))
    assert group_id == project.salix_group_id
    assert description =~ "Customer support and feedback. 回答客户工单"
    assert byte_size(description) <= 500
    assert String.valid?(description)
  end

  # Another drainer's row applies a newer change while this row's write is in
  # flight: this row reads the profile again after its write, finds it
  # changed and runs again, so the Router ends with the newest prompt.
  test "a row whose write raced a newer change runs again", %{org: org, owner: owner} do
    project = hire!(org, owner) |> settle_create_rows!()
    run_bootstrap!(project)
    {:ok, extended} = Operators.update_operator(org, project, owner, %{"probation_days" => 14})
    [row] = for r <- bootstrap_rows(extended), r.status == "pending", do: r

    Client.on_configure(fn ->
      Repo.update_all(from(p in Project, where: p.id == ^project.id),
        set: [operator_charter: "Newer charter.", operator_probation_ends_at: nil]
      )
    end)

    assert {:error, {:transient, :changed}} = Operators.bootstrap_from_outbox(row.payload)
    assert {:ok, :converged} = Operators.bootstrap_from_outbox(row.payload)

    {:ok, record} = Client.get_agent(router(project).salix_agent_id, nil)
    assert record["system_prompt"] =~ "Newer charter."
    assert record["system_prompt"] =~ "You are confirmed"
  end

  # The Router saves its plan for the first time just as the bootstrap writes
  # the template: the Router's plan stays.
  test "a plan the Router saves first is not replaced by the template",
       %{org: org, owner: owner} do
    project = hire!(org, owner) |> settle_create_rows!()
    agent_id = router(project).salix_agent_id

    Client.on({:first_save, "/PLAN.md"}, fn ->
      Client.write_agent_file(agent_id, "/PLAN.md", "1. Call Lin about the backlog")
    end)

    assert [{:ok, :converged}] = run_bootstrap!(project)
    assert file(project, "/PLAN.md") == "1. Call Lin about the backlog"
  end

  # The Swarm is archived, and its retire row runs, while an earlier
  # bootstrap row is making schedules: no schedule is left.
  test "an archive that lands while the bootstrap runs leaves no schedule",
       %{org: org, owner: owner} do
    project = hire!(org, owner) |> settle_create_rows!()
    [row] = bootstrap_rows(project)

    Client.on(:create_schedule, fn ->
      {:ok, archived} = Projects.archive_project(project)

      for retire <- bootstrap_rows(archived), retire.payload["mode"] == "retire" do
        assert {:ok, :retired} = Operators.bootstrap_from_outbox(retire.payload)
      end
    end)

    assert {:ok, :retired} = Operators.bootstrap_from_outbox(row.payload)

    for kind <- ~w(beat digest probation day1) do
      assert schedule(project, kind) == nil, "#{kind} schedule left"
    end
  end

  # The first bootstrap runs after the probation has ended: the review is still
  # made, at the probation end, so Salix fires it at once. A week late it is
  # no longer made.
  test "a bootstrap after the probation end still makes the review, up to a week late",
       %{org: org, owner: owner} do
    for {hours_late, made?} <- [{1, true}, {8 * 24, false}] do
      project = hire!(org, owner) |> settle_create_rows!()
      ended = DateTime.add(SystemsClock.utc_now(), -hours_late * 3_600, :second)

      {1, _} =
        Repo.update_all(from(p in Project, where: p.id == ^project.id),
          set: [operator_probation_ends_at: ended]
        )

      assert [{:ok, :converged}] = run_bootstrap!(project)

      if made? do
        assert %{"run_at" => run_at} = schedule(project, "probation")
        assert run_at == DateTime.to_unix(ended, :millisecond)
      else
        assert schedule(project, "probation") == nil
      end
    end
  end

  # A late write of the old role lands, and the next call of the same run is
  # refused for good: the row fails (and stays visible), and the change's
  # verify row writes the current role again.
  test "after a late old write and a failed row, the verify row restores the current role",
       %{org: org, owner: owner} do
    project = hire!(org, owner) |> settle_create_rows!()
    run_bootstrap!(project)

    for row <- verify_rows(project),
        do: row |> Ecto.Changeset.change(status: "done") |> Repo.update!()

    agent_id = router(project).salix_agent_id
    {:ok, before} = Client.get_agent(agent_id, nil)

    {:ok, _} = Operators.update_operator(org, project, owner, %{"charter" => "Review monthly."})
    settle_create_rows!(project)

    Client.on_configure(fn -> Client.put_agent(agent_id, before) end)
    Client.fail_write("/OPERATOR.md", :forbidden)
    assert {:ok, 1} = BridgeForTeams.Salix.Reconciler.drain_once()

    assert [%{status: "failed"}] =
             bootstrap_rows(project) |> Enum.filter(&(&1.payload["mode"] == "sync"))

    {:ok, stale} = Client.get_agent(agent_id, nil)
    refute stale["system_prompt"] =~ "Review monthly."

    [verify] = for r <- verify_rows(project), r.status == "pending", do: r
    assert {:ok, :converged} = Operators.bootstrap_from_outbox(verify.payload)
    {:ok, record} = Client.get_agent(agent_id, nil)
    assert record["system_prompt"] =~ "Review monthly."
  end

  test "a refresh brings the instructions of live AI colleagues hired before a release up to date, page by page",
       %{org: org, owner: owner} do
    first = hire!(org, owner) |> settle_create_rows!()
    second = hire!(org, owner, %{"name" => "Second"}) |> settle_create_rows!()
    run_bootstrap!(first)
    run_bootstrap!(second)
    gone = hire!(org, owner, %{"name" => "Gone"}) |> settle_create_rows!()
    run_bootstrap!(gone)
    {:ok, _archived} = Projects.archive_project(gone)
    run_bootstrap!(gone)
    {:ok, plain} = Projects.create_project(org.id, %{"name" => "Ops"}, creator_user_id: owner.id)
    settle_create_rows!(plain)

    # Both live ones still carry instructions an older release wrote.
    current =
      for project <- [first, second], into: %{} do
        agent_id = router(project).salix_agent_id
        {:ok, record} = Client.get_agent(agent_id, nil)
        Client.put_agent(agent_id, Map.put(record, "system_prompt", "Older instructions."))
        {project.id, record["system_prompt"]}
      end

    [low, high] = Enum.sort([first.id, second.id])

    assert {:ok, %{enqueued: 1, next: ^low}} =
             Operators.enqueue_prompt_refresh(org_id: org.id, limit: 1)

    assert {:ok, %{enqueued: 1, next: ^high}} =
             Operators.enqueue_prompt_refresh(org_id: org.id, limit: 1, after: low)

    assert {:ok, %{enqueued: 0, next: nil}} =
             Operators.enqueue_prompt_refresh(org_id: org.id, limit: 1, after: high)

    assert bootstrap_rows(gone) |> Enum.all?(&(&1.status == "done"))
    assert bootstrap_rows(plain) == []

    for project <- [first, second] do
      assert [{:ok, :converged}] = run_bootstrap!(project)
      {:ok, record} = Client.get_agent(router(project).salix_agent_id, nil)
      assert record["system_prompt"] == current[project.id]
    end

    # Run again, it writes nothing.
    writes = {length(Client.calls(:configure)), length(Client.calls(:update_group))}
    assert {:ok, %{enqueued: 2, next: nil}} = Operators.enqueue_prompt_refresh(org_id: org.id)
    run_bootstrap!(first)
    run_bootstrap!(second)
    assert {length(Client.calls(:configure)), length(Client.calls(:update_group))} == writes
  end

  # An existing colleague's beat and digest that still carry an earlier
  # default are brought to the current one by a sync; what a person set stays.
  test "a sync brings unedited beat and digest schedules to the current defaults",
       %{org: org, owner: owner} do
    fresh = hire!(org, owner) |> settle_create_rows!()
    run_bootstrap!(fresh)
    project = hire!(org, owner) |> settle_create_rows!()
    run_bootstrap!(project)

    [old_beat | _] = Operators.legacy_prompts("beat")
    [old_digest | _] = Operators.legacy_prompts("digest")

    Client.update_schedule(Operators.schedule_id(project, "beat"), %{
      "prompt" => old_beat,
      "timezone" => "Asia/Shanghai"
    })

    Client.update_schedule(Operators.schedule_id(project, "digest"), %{
      "prompt" => old_digest,
      "name" => "Weekly report to your lead",
      "cron" => "0 17 * * 5"
    })

    assert {:ok, %{enqueued: 2}} = Operators.enqueue_prompt_refresh(org_id: org.id)
    assert [{:ok, :converged}] = run_bootstrap!(project)

    for kind <- ~w(beat digest) do
      assert schedule(project, kind)["prompt"] == schedule(fresh, kind)["prompt"]
      assert schedule(project, kind)["name"] == schedule(fresh, kind)["name"]
    end

    assert schedule(project, "beat")["timezone"] == "Asia/Shanghai"
    assert schedule(project, "beat")["cron"] == "0 9 * * 1-5"
    assert schedule(project, "digest")["cron"] == "0 20 * * 1-5"

    # Run again, it changes nothing.
    before = Client.calls(:schedule)
    assert {:ok, %{enqueued: 2}} = Operators.enqueue_prompt_refresh(org_id: org.id)
    run_bootstrap!(project)
    assert Client.calls(:schedule) == before
  end

  test "a sync keeps a cron or time zone a person set, and never replaces an edited prompt",
       %{org: org, owner: owner} do
    project = hire!(org, owner) |> settle_create_rows!()
    run_bootstrap!(project)
    [old_digest | _] = Operators.legacy_prompts("digest")
    current_beat = schedule(project, "beat")["prompt"]

    # An unedited prompt with a cron and time zone a person set.
    Client.update_schedule(Operators.schedule_id(project, "digest"), %{
      "prompt" => old_digest,
      "cron" => "30 16 * * 4",
      "timezone" => "Europe/Berlin"
    })

    # An edited prompt next to the earlier default cron.
    edited = "Every morning, read the support inbox and summarize it."

    Client.update_schedule(Operators.schedule_id(project, "beat"), %{
      "prompt" => edited,
      "cron" => "15 8 * * *"
    })

    {:ok, %{enqueued: 1}} = Operators.enqueue_prompt_refresh(org_id: org.id)
    run_bootstrap!(project)

    digest = schedule(project, "digest")
    refute digest["prompt"] == old_digest
    assert %{"cron" => "30 16 * * 4", "timezone" => "Europe/Berlin"} = digest

    assert %{"prompt" => ^edited, "cron" => "15 8 * * *"} = schedule(project, "beat")
    refute edited == current_beat

    # Edited digest with the earlier default cron: the cron stays too.
    Client.update_schedule(Operators.schedule_id(project, "digest"), %{
      "prompt" => edited,
      "cron" => "0 17 * * 5"
    })

    # A sync does not make a schedule a person deleted.
    Client.delete_schedule(Operators.schedule_id(project, "beat"))
    {:ok, %{enqueued: 1}} = Operators.enqueue_prompt_refresh(org_id: org.id)
    run_bootstrap!(project)

    assert %{"prompt" => ^edited, "cron" => "0 17 * * 5"} = schedule(project, "digest")
    assert schedule(project, "beat") == nil
  end

  # The refresh read the earlier default; a person saves their own prompt
  # and cron before the refresh writes: the person's save stays.
  test "a refresh does not overwrite a prompt or cron a person saved after it read the schedule",
       %{org: org, owner: owner} do
    project = hire!(org, owner) |> settle_create_rows!()
    run_bootstrap!(project)
    id = Operators.schedule_id(project, "digest")
    [old_digest | _] = Operators.legacy_prompts("digest")
    Client.update_schedule(id, %{"prompt" => old_digest, "cron" => "0 17 * * 5"})

    own = "Every evening, list the tickets still open."

    Client.on(:update_schedule_if, fn ->
      Client.update_schedule(id, %{"prompt" => own, "cron" => "0 18 * * 1-5"})
    end)

    {:ok, %{enqueued: 1}} = Operators.enqueue_prompt_refresh(org_id: org.id)
    assert [{:ok, :converged}] = run_bootstrap!(project)
    assert %{"prompt" => ^own, "cron" => "0 18 * * 1-5"} = schedule(project, "digest")
  end

  test "/OPERATOR.md lists the connected chats and enabled plugins, and a failed read does not stop the row",
       %{org: org, owner: owner} do
    project =
      hire!(org, owner, %{"plugin_ids" => ["plg1_0000000000000000001"]})
      |> settle_create_rows!()

    run_bootstrap!(project)
    doc = file(project, "/OPERATOR.md")
    assert doc =~ "Linear"
    refute doc =~ "feishu"
    refute doc =~ "unavailable"

    Client.put_connect(%{"provider" => "feishu", "connect_id" => "imc_1"})
    {:ok, %{enqueued: 1}} = Operators.enqueue_prompt_refresh(org_id: org.id)
    run_bootstrap!(project)
    assert file(project, "/OPERATOR.md") =~ "feishu"

    Client.fail_connects(:timeout)
    Client.fail_plugins()
    {:ok, %{enqueued: 1}} = Operators.enqueue_prompt_refresh(org_id: org.id)
    assert [_ | _] = results = run_bootstrap!(project)
    assert Enum.all?(results, &(&1 == {:ok, :converged}))
    doc = file(project, "/OPERATOR.md")
    assert doc =~ "unavailable"
    refute doc =~ "Linear"
    refute doc =~ "feishu"
  end

  test "an AI colleague of a suspended organization is not refreshed, and its sync starts no Day 1",
       %{org: org, owner: owner} do
    project = hire!(org, owner) |> settle_create_rows!()
    run_bootstrap!(project)
    # A ready chat connect: a sync would start Day 1 now.
    Client.put_connect(%{"connect_id" => "imc_feishu", "provider" => "feishu"})
    org |> Ecto.Changeset.change(status: "suspended") |> Repo.update!()
    writes = {Client.calls(:configure), Client.calls(:update_group), Client.calls(:schedule)}

    assert {:ok, %{enqueued: 0, next: nil}} = Operators.enqueue_prompt_refresh(org_id: org.id)
    assert bootstrap_rows(project) |> Enum.all?(&(&1.status == "done"))

    sync = %{"project_id" => project.id, "mode" => "sync"}
    assert {:ok, :skipped} = Operators.bootstrap_from_outbox(sync)
    assert Repo.get!(Project, project.id).operator_greeted_at == nil
    assert schedule(project, "day1") == nil

    assert {Client.calls(:configure), Client.calls(:update_group), Client.calls(:schedule)} ==
             writes

    # Active again, the same sync starts Day 1.
    Repo.get!(BridgeForTeams.Schema.Organization, org.id)
    |> Ecto.Changeset.change(status: "active")
    |> Repo.update!()

    assert {:ok, :converged} = Operators.bootstrap_from_outbox(sync)
    assert %DateTime{} = Repo.get!(Project, project.id).operator_greeted_at
    assert schedule(project, "day1")
  end

  @support_style_en "\n\nHow you work and speak\nAcknowledge the person's concern first, then give the next step. Use plain words, not internal terms. Do not promise what you cannot do or are not sure of. When the same problem comes up a third time, report it to your lead."
  @support_style_zh "\n\n做事和说话的方式\n先回应对方的着急，再给下一步；用对方听得懂的话，不用内部术语；做不到或不确定的事不答应；同一个问题第三次出现时上报给主管。"
  @old_support_short_en "Answer customer and colleague questions in the support chats. Collect recurring problems and feedback, and summarize them for the team. Red lines: never promise refunds, discounts or delivery dates; hand anything about money or contracts to the lead."
  @old_internal_support_short_en "Answer colleagues' questions in the internal support chats. Collect recurring customer problems and feedback, and summarize them for the team. Red lines: never promise refunds, discounts or delivery dates; hand anything about money or contracts to the lead."
  @old_support_short_zh "在客服群里回答客户和同事的问题，收集反复出现的问题和反馈，整理给团队。红线：绝不承诺退款、折扣或交付日期；涉及钱和合同的事交给主管。"
  @old_internal_support_short_zh "在内部客服支持群里帮同事答疑，收集反复出现的客户问题与反馈并整理给团队。红线：绝不承诺退款、折扣或交付日期；涉及钱和合同的事交给主管。"
  @old_support_en @old_support_short_en <> @support_style_en
  @old_internal_support_en @old_internal_support_short_en <> @support_style_en
  @old_support_zh @old_support_short_zh <> @support_style_zh
  @old_internal_support_zh @old_internal_support_short_zh <> @support_style_zh

  test "an unedited earlier customer support charter (full or short) is projected as the current default; an edited one as written",
       %{org: org, owner: owner} do
    current_en = "Answer colleagues' questions in the support chats."
    current_zh = "在客服支持群里帮同事答疑"

    cases = [
      {@old_support_en, current_en, "Answer customer and colleague questions", nil},
      {@old_internal_support_en, current_en, "in the internal support chats", nil},
      {@old_support_zh, current_zh, "在客服群里回答客户和同事的问题", nil},
      {@old_internal_support_zh, current_zh, "在内部客服支持群里帮同事答疑", nil},
      # Short charters (EnableOperatorDialog without style section): projected without adding style.
      {@old_support_short_en, current_en, "Answer customer and colleague questions",
       "How you work and speak"},
      {@old_internal_support_short_en, current_en, "in the internal support chats",
       "How you work and speak"},
      {@old_support_short_zh, current_zh, "在客服群里回答客户和同事的问题", "做事和说话的方式"},
      {@old_internal_support_short_zh, current_zh, "在内部客服支持群里帮同事答疑", "做事和说话的方式"},
      # Edited by the lead (full and short): used as written.
      {@old_support_en <> "\nAlso watch the billing chat.", nil, nil, nil},
      {@old_support_short_en <> " Also watch the billing chat.", nil, nil, nil},
      {String.replace(@old_support_zh, "整理给团队", "每周整理给团队"), nil, nil, nil},
      {String.replace(@old_support_short_zh, "整理给团队", "每周整理给团队"), nil, nil, nil}
    ]

    for {{charter, current, old_marker, absent_style}, i} <- Enum.with_index(cases) do
      project =
        hire!(org, owner, %{"name" => "Support #{i}", "charter" => charter})
        |> settle_create_rows!()

      run_bootstrap!(project)

      {:ok, %{"system_prompt" => prompt}} = Client.get_agent(router(project).salix_agent_id, nil)
      doc = file(project, "/OPERATOR.md")
      {:ok, %{"description" => description}} = Client.get_group(project.salix_group_id)
      {:ok, %{"operator" => %{"charter" => shown}}} = Operators.overview(org, project, owner)

      if current do
        for projected <- [prompt, doc, description, shown] do
          assert projected =~ current
          refute projected =~ old_marker
          if absent_style, do: refute(projected =~ absent_style)
        end
      else
        assert shown == charter
        assert prompt =~ charter
        assert doc =~ charter
        assert description =~ String.slice(charter, 0, 20)
      end
    end
  end

  test "confirming, or changing the lead of, an AI colleague with an unedited earlier charter keeps the stored charter",
       %{org: org, owner: owner, lead: lead} do
    cases = [
      {:hire, @old_support_en, "Answer colleagues' questions in the support chats.",
       "Answer customer and colleague questions", nil},
      {:hire, @old_internal_support_en, "Answer colleagues' questions in the support chats.",
       "in the internal support chats", nil},
      {:hire, @old_support_zh, "在客服支持群里帮同事答疑", "在客服群里回答客户和同事的问题", nil},
      {:hire, @old_internal_support_zh, "在客服支持群里帮同事答疑", "在内部客服支持群里帮同事答疑", nil},
      # Existing Swarm upgraded via EnableOperatorDialog with short charter (no style section).
      {:upgrade, @old_support_short_en, "Answer colleagues' questions in the support chats.",
       "Answer customer and colleague questions", "How you work and speak"},
      {:upgrade, @old_internal_support_short_en,
       "Answer colleagues' questions in the support chats.", "in the internal support chats",
       "How you work and speak"},
      {:upgrade, @old_support_short_zh, "在客服支持群里帮同事答疑", "在客服群里回答客户和同事的问题", "做事和说话的方式"},
      {:upgrade, @old_internal_support_short_zh, "在客服支持群里帮同事答疑", "在内部客服支持群里帮同事答疑", "做事和说话的方式"}
    ]

    for {{mode, charter, current, old_marker, absent_style}, i} <- Enum.with_index(cases) do
      project =
        case mode do
          :hire ->
            hire!(org, owner, %{"name" => "Kept #{i}", "charter" => charter})
            |> settle_create_rows!()

          :upgrade ->
            {:ok, plain} =
              Projects.create_project(org.id, %{"name" => "Kept #{i}"}, creator_user_id: owner.id)

            settle_create_rows!(plain)

            {:ok, upgraded} =
              Operators.update_operator(org, plain, owner, %{
                "role_template" => "customer_support",
                "charter" => charter
              })

            upgraded
        end

      run_bootstrap!(project)
      {:ok, moved} = Operators.update_operator(org, project, owner, %{"lead_user_id" => lead.id})
      {:ok, confirmed} = Operators.update_operator(org, moved, owner, %{"graduate" => true})
      run_bootstrap!(confirmed)

      stored = Repo.get!(Project, project.id)
      assert stored.operator_charter == charter
      assert stored.operator_lead_user_id == lead.id
      assert stored.operator_probation_ends_at == nil

      changed =
        from(a in BridgeForTeams.Schema.AuditLog,
          where: a.resource_id == ^project.id and a.action == "project.operator_updated",
          select: a.metadata
        )
        |> Repo.all()
        |> Enum.flat_map(& &1["changed_fields"])

      assert "operator_lead_user_id" in changed
      refute "operator_charter" in changed

      {:ok, %{"system_prompt" => prompt}} = Client.get_agent(router(project).salix_agent_id, nil)
      {:ok, %{"description" => description}} = Client.get_group(project.salix_group_id)
      {:ok, %{"operator" => %{"charter" => shown}}} = Operators.overview(org, stored, owner)

      for projected <- [prompt, file(project, "/OPERATOR.md"), description, shown] do
        assert projected =~ current
        refute projected =~ old_marker
        if absent_style, do: refute(projected =~ absent_style)
      end
    end
  end

  test "mentor guidance skips calling station.list when unavailable and keeps internal names and paths out of replies",
       %{org: org, owner: owner} do
    project = hire!(org, owner, %{"name" => "Ops Mentor Guard"}) |> settle_create_rows!()
    assert [{:ok, :converged}] = run_bootstrap!(project)

    {:ok, %{"system_prompt" => prompt}} = Client.get_agent(router(project).salix_agent_id, nil)
    doc = file(project, "/OPERATOR.md")

    assert prompt =~
             "record it in /PLAN.md quietly and end with no_reply true—never post a meta-reply in the channel"

    for text <- [prompt, doc] do
      assert text =~ "your workspace files"

      assert text =~
               "never claim data is missing or ask a person what one read-only call can settle"

      assert text =~
               "only when `station.list` is available in your current session tools and its `stillfail_stations` lists a connected Monoid (still.fail) workspace"

      assert text =~ "do not call `station.list`"

      assert text =~
               "never mention internal tool names, device lists, or internal file paths such as /PLAN.md to people"
    end

    day1 = Operators.day1_prompt()

    assert day1 =~ "Quietly list your workspace files"

    assert day1 =~
             "Only if `station.list` is available in your current tools and lists a connected Monoid workspace"

    assert day1 =~ "Otherwise skip this step and do not call `station.list`."
  end

  test "colleague mentor slot: hire, update, clear, validation, audit, no admin grant, and org departure",
       %{org: org, owner: owner} do
    {:ok, lead} = Accounts.create_user(%{email: "lead-m@example.com", name: "Lead M"})
    {:ok, _} = Memberships.put_org_member(org.id, lead.id, "member")
    {:ok, mentor1} = Accounts.create_user(%{email: "mentor1@example.com", name: "Mentor One"})
    {:ok, _} = Memberships.put_org_member(org.id, mentor1.id, "member")
    {:ok, mentor2} = Accounts.create_user(%{email: "mentor2@example.com", name: "Mentor Two"})
    {:ok, _} = Memberships.put_org_member(org.id, mentor2.id, "member")
    {:ok, outsider} = Accounts.create_user(%{email: "outsider-m@example.com", name: "Outsider"})

    # Invalid UUID and cross-org user are rejected on hire.
    assert {:error, {:invalid, "mentor_user_id"}} =
             Operators.hire(org, owner, %{
               "name" => "Bad Mentor UUID",
               "role_template" => "customer_support",
               "charter" => "Help colleagues.",
               "mentor_user_id" => "not-a-uuid"
             })

    assert {:error, {:invalid, "mentor_user_id"}} =
             Operators.hire(org, owner, %{
               "name" => "Bad Mentor Org",
               "role_template" => "customer_support",
               "charter" => "Help colleagues.",
               "mentor_user_id" => outsider.id
             })

    # Mentor cannot be the same person as direct lead on hire.
    assert {:error, {:invalid, "mentor_user_id"}} =
             Operators.hire(org, owner, %{
               "name" => "Same Lead And Mentor",
               "role_template" => "customer_support",
               "charter" => "Help colleagues.",
               "lead_user_id" => lead.id,
               "mentor_user_id" => lead.id
             })

    # Hire without mentor leaves slot nil and adds no colleague mentor text.
    plain_op = hire!(org, owner, %{"name" => "No Mentor Op"}) |> settle_create_rows!()
    assert [{:ok, :converged}] = run_bootstrap!(plain_op)
    assert plain_op.operator_mentor_user_id == nil
    assert {:ok, %{"mentor" => %{"person" => nil}}} = Operators.overview(org, plain_op, owner)

    {:ok, %{"system_prompt" => no_mentor_prompt}} =
      Client.get_agent(router(plain_op).salix_agent_id, nil)

    refute no_mentor_prompt =~ "Your colleague mentor is"
    refute file(plain_op, "/OPERATOR.md") =~ "- Mentor:"

    # Hire with mentor sets slot, injects guidance, preserves #7504 guard, and grants NO Swarm admin.
    project =
      hire!(org, owner, %{
        "name" => "Mentored Op",
        "lead_user_id" => lead.id,
        "mentor_user_id" => mentor1.id
      })
      |> settle_create_rows!()

    assert project.operator_mentor_user_id == mentor1.id
    assert Memberships.project_grant(project.id, lead.id) == {:ok, "admin"}
    assert Memberships.project_grant(project.id, mentor1.id) == {:error, :not_found}

    assert {:error, :forbidden} =
             Operators.update_operator(org, project, mentor1, %{"charter" => "Hijack."})

    assert [{:ok, :converged}] = run_bootstrap!(project)

    assert {:ok,
            %{
              "mentor" => %{
                "person" => %{
                  "id" => mentor1_id,
                  "name" => "Mentor One",
                  "email" => "mentor1@example.com"
                }
              }
            }} = Operators.overview(org, project, owner)

    assert mentor1_id == mentor1.id

    {:ok, %{"system_prompt" => prompt}} = Client.get_agent(router(project).salix_agent_id, nil)
    doc = file(project, "/OPERATOR.md")

    for text <- [prompt, doc] do
      assert text =~ "Mentor One <mentor1@example.com>"
      assert text =~ "/memory/scoped/mentor.md"

      assert text =~
               "if your lead asks you to reach your mentor, reach out to your colleague mentor Mentor One <mentor1@example.com> first"

      refute text =~
               "if your lead asks you to reach your mentor, tell them briefly in plain language that no Monoid workspace is connected yet"

      assert text =~
               "only when `station.list` is available in your current session tools and its `stillfail_stations` lists a connected Monoid (still.fail) workspace"

      assert text =~ "do not call `station.list`"

      assert text =~
               "never mention internal tool names, device lists, or internal file paths such as /PLAN.md to people"
    end

    assert doc =~ "- Mentor: Mentor One <mentor1@example.com>"

    # Invalid mentor_user_id on update is rejected (outsider, same as current lead, or simultaneous lead==mentor).
    assert {:error, {:invalid, "mentor_user_id"}} =
             Operators.update_operator(org, project, owner, %{"mentor_user_id" => outsider.id})

    assert {:error, {:invalid, "mentor_user_id"}} =
             Operators.update_operator(org, project, owner, %{"mentor_user_id" => lead.id})

    assert {:error, {:invalid, "mentor_user_id"}} =
             Operators.update_operator(org, project, owner, %{
               "lead_user_id" => mentor2.id,
               "mentor_user_id" => mentor2.id
             })

    # Promoting the current mentor to direct lead without passing mentor_user_id auto-clears the mentor and audits both fields.
    {:ok, promoted} =
      Operators.update_operator(org, project, owner, %{"lead_user_id" => mentor1.id})

    assert promoted.operator_lead_user_id == mentor1.id
    assert promoted.operator_mentor_user_id == nil

    promoted_audit =
      from(a in BridgeForTeams.Schema.AuditLog,
        where: a.resource_id == ^project.id and a.action == "project.operator_updated",
        order_by: [desc: a.created_at],
        limit: 1,
        select: a.metadata
      )
      |> Repo.one!()

    assert "operator_lead_user_id" in promoted_audit["changed_fields"]
    assert "operator_mentor_user_id" in promoted_audit["changed_fields"]

    # Restore original lead before continuing mentor switch/clear checks.
    {:ok, project} = Operators.update_operator(org, promoted, owner, %{"lead_user_id" => lead.id})

    # Defensive fallback: dirty row with mentor == lead projects mentor.person as nil.
    dirty =
      project
      |> Ecto.Changeset.change(operator_mentor_user_id: lead.id)
      |> Repo.update!()

    assert {:ok, %{"mentor" => %{"person" => nil}}} = Operators.overview(org, dirty, owner)

    project =
      dirty
      |> Ecto.Changeset.change(operator_mentor_user_id: mentor1.id)
      |> Repo.update!()

    # Switch mentor, verify audit & no admin grant, then clear with nil and "".
    {:ok, switched} =
      Operators.update_operator(org, project, owner, %{"mentor_user_id" => mentor2.id})

    assert switched.operator_mentor_user_id == mentor2.id
    assert Memberships.project_grant(project.id, mentor2.id) == {:error, :not_found}

    changed_fields =
      from(a in BridgeForTeams.Schema.AuditLog,
        where: a.resource_id == ^project.id and a.action == "project.operator_updated",
        select: a.metadata
      )
      |> Repo.all()
      |> Enum.flat_map(& &1["changed_fields"])

    assert "operator_mentor_user_id" in changed_fields

    {:ok, cleared_nil} =
      Operators.update_operator(org, switched, owner, %{"mentor_user_id" => nil})

    assert cleared_nil.operator_mentor_user_id == nil

    {:ok, restored} =
      Operators.update_operator(org, cleared_nil, owner, %{"mentor_user_id" => mentor2.id})

    {:ok, cleared_empty} =
      Operators.update_operator(org, restored, owner, %{"mentor_user_id" => "  "})

    assert cleared_empty.operator_mentor_user_id == nil

    # Re-assign mentor2, then remove mentor2 from org: overview and synced prompt stop showing them.
    {:ok, with_m2} =
      Operators.update_operator(org, cleared_empty, owner, %{"mentor_user_id" => mentor2.id})

    results = run_bootstrap!(with_m2)
    assert results != [] and Enum.all?(results, &(&1 == {:ok, :converged}))

    assert :ok =
             Memberships.remove_org_member(org.id, mentor2.id, actor_user_id: owner.id)

    assert {:ok, %{"mentor" => %{"person" => nil}}} = Operators.overview(org, with_m2, owner)
    assert [{:ok, :converged}] = run_bootstrap!(with_m2)

    {:ok, %{"system_prompt" => after_leave_prompt}} =
      Client.get_agent(router(with_m2).salix_agent_id, nil)

    refute after_leave_prompt =~ "mentor2@example.com"
    refute file(with_m2, "/OPERATOR.md") =~ "mentor2@example.com"
  end

  test "overview mentor.workspace projects ready, offline, none, and unavailable states safely",
       %{org: org, owner: owner} do
    project = hire!(org, owner, %{"name" => "Workspace Mentor Op"}) |> settle_create_rows!()
    assert [{:ok, :converged}] = run_bootstrap!(project)

    # Unsupported / default -> none
    assert {:ok,
            %{
              "mentor" => %{
                "workspace" => %{
                  "status" => "none",
                  "name" => nil,
                  "station_name" => nil,
                  "connected" => false
                }
              }
            }} = Operators.overview(org, project, owner)

    # Empty or only unpaired placeholder -> none
    unpaired = %{
      "id" => "dev_unpaired",
      "name" => "Pending",
      "connected" => false,
      "connected_at" => nil,
      "workspace_id" => nil
    }

    Client.set_stillfail_stations({:ok, [unpaired]})

    assert {:ok, %{"mentor" => %{"workspace" => %{"status" => "none", "connected" => false}}}} =
             Operators.overview(org, project, owner)

    # Offline paired station -> offline, splits "workspace · station"
    offline = %{
      "id" => "dev_off",
      "name" => "Acme · Mac Studio",
      "workspace_id" => "ws_off",
      "connected" => false,
      "connected_at" => 1_700_000_000_000
    }

    Client.set_stillfail_stations({:ok, [unpaired, offline]})

    assert {:ok,
            %{
              "mentor" => %{
                "workspace" => %{
                  "status" => "offline",
                  "name" => "Acme",
                  "station_name" => "Mac Studio",
                  "connected" => false
                }
              }
            }} = Operators.overview(org, project, owner)

    # Connected station preferred over offline station -> ready
    ready = %{
      "id" => "dev_on",
      "name" => "Hypershell · Tokyo",
      "workspace_id" => "ws_on",
      "connected" => true,
      "connected_at" => 1_700_000_000_001
    }

    Client.set_stillfail_stations({:ok, [offline, ready]})

    assert {:ok,
            %{
              "mentor" => %{
                "workspace" => %{
                  "status" => "ready",
                  "name" => "Hypershell",
                  "station_name" => "Tokyo",
                  "connected" => true
                }
              }
            }} = Operators.overview(org, project, owner)

    # Explicit workspace map overrides name splitting
    nested = %{
      "id" => "dev_nested",
      "workspace_id" => "ws_nested",
      "connected" => true,
      "workspace" => %{"name" => "Core WS", "station" => "tokyo-0"}
    }

    Client.set_stillfail_stations({:ok, [nested]})

    assert {:ok,
            %{
              "mentor" => %{
                "workspace" => %{
                  "status" => "ready",
                  "name" => "Core WS",
                  "station_name" => "tokyo-0",
                  "connected" => true
                }
              }
            }} = Operators.overview(org, project, owner)

    # Error -> unavailable
    Client.set_stillfail_stations({:error, :timeout})

    assert {:ok,
            %{
              "mentor" => %{
                "workspace" => %{
                  "status" => "unavailable",
                  "name" => nil,
                  "station_name" => nil,
                  "connected" => false
                }
              }
            }} = Operators.overview(org, project, owner)

    # Exception rescued -> unavailable, does not crash overview
    Client.set_stillfail_stations(fn -> raise "boom" end)

    assert {:ok,
            %{
              "mentor" => %{
                "workspace" => %{
                  "status" => "unavailable",
                  "name" => nil,
                  "station_name" => nil,
                  "connected" => false
                }
              }
            }} = Operators.overview(org, project, owner)
  end
end
