defmodule BridgeForTeamsWeb.DashboardAPIDreamingTest do
  @moduledoc """
  Offline Dreaming distillation (`BridgeForTeams.DreamingDistillation`):
  only a live owner reads or changes the schedule or starts a window; each
  window checks the owner, the `"cxo"` Swarm and the CXO global read before
  anything is read, never reaches back before the CXO global read was
  turned on, and makes one Task; the Task's reads stay in its window and
  budget, and its proposals are pending, once per Skill and window.

  Salix is scripted: the Task create, the `"cxo"` Group's Router and the
  connect directory. Proposals and their rows are real.
  """
  use BridgeForTeamsWeb.DashboardCase, async: false

  use SystemsClock.Test,
    scope: ["Elixir.SalixStore", "Elixir.BridgeForTeamsWeb", "Elixir.BridgeForTeams"],
    epoch: ~U[2026-06-01 00:00:00Z]

  import Ecto.Query

  alias BridgeForTeams.{CxoGlobalRead, DreamingDistillation, Memberships, Observability, Repo}
  alias BridgeForTeams.Schema.{DreamingRun, DreamingSkillProposal, Organization, Project}
  alias BridgeForTeams.TestSupport.CanonicalAgentClient
  alias SalixIM.{ConversationPlacement, Conversations}

  @day 86_400

  # The `"cxo"` Group's Router, its Task create (each call reported to the
  # test, the same Task for the same request) and the connect directory.
  defmodule TaskClient do
    use BridgeForTeams.TestSupport.CanonicalAgentClient
    @moduledoc false

    def get_group(group_id),
      do: {:ok, %{"group_id" => group_id, "router_agent_id" => router(group_id)}}

    def router(group_id) do
      "grp1_" <> body = group_id
      "agt1_" <> body <> "_1000000000000000001"
    end

    def create_cxo_dreaming_task_conversation(group_id, router_id, attrs, %{run_id: run_id}) do
      request = "cxo-dreaming:" <> run_id

      SystemsRuntime.Proc.send(
        SystemsRuntime.Proc.self(),
        {:task_created, group_id, router_id, Map.put(attrs, "client_request_id", request)}
      )

      if Process.get(:task_create_fails) do
        {:error, :unavailable}
      else
        tasks = Process.get(:tasks, %{})
        id = Map.get(tasks, request, "cnv1_#{1_000_000_000_000_000_000 + map_size(tasks)}")
        Process.put(:tasks, Map.put(tasks, request, id))
        {:ok, %{"conversation_id" => id}}
      end
    end

    def data_policy_people(_tenant_id, _group_id, _connect_id, email) do
      case Map.get(Process.get(:directory, %{}), email) do
        nil -> {:ok, []}
        open_id -> {:ok, [%{"id" => open_id, "email" => email}]}
      end
    end

    def memory_writers_overview(_tenant_id, _group_id), do: {:ok, %{"connects" => []}}
  end

  setup %{conn: conn} do
    previous = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)

    %{conn: conn, user: owner, org: org} = register_and_log_in_user(%{conn: conn})

    {:ok, sales} =
      CanonicalAgentClient.create_provisioned_project(org.id, %{
        "name" => "Sales",
        "slug" => "sales-#{uniq()}"
      })

    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, TaskClient)
    on_exit(fn -> SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, previous) end)

    cxo =
      Repo.insert!(%Project{
        org_id: org.id,
        name: "CXO #{uniq()}",
        slug: "cxo-#{uniq()}",
        kind: "cxo",
        salix_group_id: SalixStore.Ids.new_group_id(org.salix_tenant_id)
      })

    Process.put(:directory, %{String.downcase(owner.email) => "ou_owner"})
    %{conn: conn, owner: owner, org: org, sales: sales, cxo: cxo}
  end

  describe "authority" do
    test "only a live owner reads, changes or starts it; anyone else gets 404 and an audit row",
         ctx do
      %{conn: conn, org: org} = ctx
      global_read_on!(ctx)

      second = user_fixture()
      {:ok, _} = Memberships.put_org_member(org.id, second.id, "owner")
      second_conn = log_in_user(build_conn(), second)
      assert %{"schedule" => %{"enabled" => false}} = show!(second_conn, org)
      {:ok, _} = Memberships.put_org_member(org.id, second.id, "admin")

      for other <- [conn_with_role(org, "admin"), conn_with_role(org, "member"), second_conn] do
        assert %{"error" => %{"code" => "org_not_found"}} =
                 other |> get(api_path(org)) |> json_response(404)

        assert %{"error" => %{"code" => "org_not_found"}} =
                 other |> put(api_path(org), %{"enabled" => true}) |> json_response(404)

        assert %{"error" => %{"code" => "org_not_found"}} =
                 other |> post(api_path(org, "/runs")) |> json_response(404)
      end

      for action <- ~w(read update trigger) do
        assert [_ | _] =
                 Observability.list_audit_logs(org.id,
                   action: "dreaming_schedule." <> action,
                   result: "denied"
                 )
      end

      # Nothing changed, nothing ran.
      assert %{"schedule" => %{"enabled" => false}, "runs" => []} = show!(conn, org)
      refute_received {:task_created, _, _, _}
    end

    test "turning it on needs the cxo Swarm and the CXO global read", ctx do
      %{conn: conn, org: org, owner: owner, cxo: cxo} = ctx

      assert %{"error" => %{"code" => "cxo_global_read_required"}} =
               conn |> put(api_path(org), %{"enabled" => true}) |> json_response(409)

      global_read_on!(ctx)

      assert %{"error" => %{"code" => "invalid_period"}} =
               conn
               |> put(api_path(org), %{"enabled" => true, "period" => "hourly"})
               |> json_response(422)

      assert %{"schedule" => schedule} =
               conn
               |> put(api_path(org), %{"enabled" => true, "period" => "weekly"})
               |> json_response(200)
               |> data()

      assert schedule["enabled"] == true
      assert schedule["period"] == "weekly"
      assert schedule["owner_user_id"] == owner.id

      # Without an active cxo Swarm it cannot be turned on again.
      assert %{"schedule" => %{"enabled" => false}} =
               conn |> put(api_path(org), %{"enabled" => false}) |> json_response(200) |> data()

      Repo.update_all(where(Project, id: ^cxo.id),
        set: [archived_at: SystemsClock.timestamp(:utc_datetime_usec)]
      )

      assert %{"error" => %{"code" => "cxo_swarm_required"}} =
               conn |> put(api_path(org), %{"enabled" => true}) |> json_response(409)
    end
  end

  describe "scheduled windows" do
    test "the first window starts no earlier than the CXO global read; a window makes one Task",
         ctx do
      %{conn: conn, org: org, cxo: cxo} = ctx
      enabled_at = global_read_on!(ctx)
      schedule = enable!(conn, org)
      {:ok, initial_cursor, _} = DateTime.from_iso8601(schedule["last_window_until_at"])
      assert DateTime.compare(initial_cursor, enabled_at) != :lt

      # Not due before one period has passed.
      assert {:ok, 0} = DreamingDistillation.run_due()
      refute_received {:task_created, _, _, _}

      SystemsClock.advance(@day * 1_000 + 1_000)
      assert {:ok, 1} = DreamingDistillation.run_due()
      group = cxo.salix_group_id
      router = TaskClient.router(group)
      assert_received {:task_created, ^group, ^router, attrs}
      assert attrs["client_request_id"] =~ "cxo-dreaming:"

      [run] = runs(org)
      assert run.status == "started"
      assert run.trigger == "schedule"
      # Never earlier than the switch, even though a whole day is asked for.
      assert DateTime.compare(run.window_since, enabled_at) != :lt
      assert DateTime.diff(run.window_until, run.window_since) == @day
      assert attrs["content"] =~ iso(run.window_since)

      # The same window again makes nothing new.
      assert {:ok, 0} = DreamingDistillation.run_due()
      refute_received {:task_created, _, _, _}

      # The next window follows on from the cursor.
      SystemsClock.advance(@day * 1_000)
      assert {:ok, 1} = DreamingDistillation.run_due()
      assert_received {:task_created, ^group, ^router, _attrs}
      [next, ^run] = runs(org)
      assert next.window_since == run.window_until
    end

    test "a window whose Task could not be made is tried again with the same run", ctx do
      %{conn: conn, org: org} = ctx
      global_read_on!(ctx)
      enable!(conn, org)
      SystemsClock.advance(@day * 1_000 + 1_000)

      Process.put(:task_create_fails, true)
      assert {:ok, 1} = DreamingDistillation.run_due()
      assert_received {:task_created, _, _, %{"client_request_id" => request}}
      assert [%DreamingRun{status: "failed"} = failed] = runs(org)

      # Retried after five minutes, as the same run and the same request.
      Process.delete(:task_create_fails)
      assert {:ok, 0} = DreamingDistillation.run_due()
      SystemsClock.advance(300_000)
      assert {:ok, 1} = DreamingDistillation.run_due()
      assert_received {:task_created, _, _, %{"client_request_id" => ^request}}
      assert [%DreamingRun{id: id, status: "started"}] = runs(org)
      assert id == failed.id
    end

    test "a demoted owner or the CXO global read off stops it before anything is read", ctx do
      %{conn: conn, org: org, owner: owner} = ctx
      global_read_on!(ctx)
      second = user_fixture()
      {:ok, _} = Memberships.put_org_member(org.id, second.id, "owner")
      second_conn = log_in_user(build_conn(), second)
      enable!(second_conn, org)

      # The owner it runs as is demoted.
      {:ok, _} = Memberships.put_org_member(org.id, second.id, "admin")
      SystemsClock.advance(@day * 1_000 + 1_000)
      assert {:ok, 1} = DreamingDistillation.run_due()
      refute_received {:task_created, _, _, _}

      assert [%DreamingRun{status: "skipped", reason: "org_owner_required"}] = runs(org)

      assert %{"schedule" => %{"enabled" => false, "paused_reason" => "org_owner_required"}} =
               show!(conn, org)

      assert [_] = Observability.list_audit_logs(org.id, action: "dreaming_run.skipped")
      assert Repo.aggregate(where(DreamingSkillProposal, org_id: ^org.id), :count) == 0

      # On again as a live owner, then the CXO global read goes off.
      enable!(conn, org)
      {:ok, _} = CxoGlobalRead.set_enabled(org, false, actor_user_id: owner.id)
      SystemsClock.advance(@day * 1_000 + 1_000)
      assert {:ok, 1} = DreamingDistillation.run_due()
      refute_received {:task_created, _, _, _}

      assert %{"schedule" => %{"enabled" => false, "paused_reason" => "cxo_global_read_off"}} =
               show!(conn, org)
    end

    test "an owner starts one window now; with nothing new there is nothing to start", ctx do
      %{conn: conn, org: org} = ctx
      enabled_at = global_read_on!(ctx)
      SystemsClock.advance(3_600_000)

      assert %{"run" => run} =
               conn |> post(api_path(org, "/runs")) |> json_response(200) |> data()

      assert run["status"] == "started"
      assert run["trigger"] == "manual"
      assert_received {:task_created, _, _, _}

      {:ok, since, _} = DateTime.from_iso8601(run["window_since"])
      assert DateTime.compare(since, enabled_at) != :lt

      assert %{"error" => %{"code" => "nothing_to_distill"}} =
               conn |> post(api_path(org, "/runs")) |> json_response(409)
    end
  end

  # The real Salix path: the run's Task, its Worker and the Worker's tools.
  defmodule SalixClient do
    use BridgeForTeams.TestSupport.CanonicalAgentClient
    @moduledoc false

    defdelegate get_group(group_id), to: BridgeForTeams.Salix.Erpc

    defdelegate create_cxo_dreaming_task_conversation(group, router, attrs, context),
      to: BridgeForTeams.Salix.Erpc
  end

  test "the run's Task runs on the cxo Group's read-only Dreaming Worker, not its Task agent",
       ctx do
    %{org: org, owner: owner} = ctx
    {group, task_id} = real_run!(ctx)
    {:ok, task} = SalixIM.Conversations.get_group_conversation_record(group, task_id)

    {:ok, task_agent} =
      SalixAgent.TaskAgent.ensure(%{tenant_id: org.salix_tenant_id, group_id: group})

    refute task["task_worker_agent_id"] == task_agent

    {:ok, worker} = SalixAgent.Control.get_record(task["task_worker_agent_id"])
    assert worker["purpose"] == SalixAgent.CxoDreamingPolicy.purpose()
    assert worker["role"] == "worker"
    assert worker["hidden"] == true

    {:ok, config} =
      SalixAgent.RoundConfig.build_runtime_session_config(worker["agent_id"], "worker", %{})

    assert config.tool_disclosure["cxo_dreaming_policy"] == "read_only"
    names = Enum.map(config.tool_disclosure["tools"], & &1["name"])
    assert "cxo.list_tasks" in names
    assert "dreaming.propose_skill" in names
    refute Enum.any?(names, &String.starts_with?(&1, "web."))
    refute "fs.write_file" in names

    # The Group's Task agent keeps its tools.
    {:ok, task_config} =
      SalixAgent.RoundConfig.build_runtime_session_config(task_agent, "worker", %{})

    assert task_config.tool_disclosure["cxo_dreaming_policy"] == "ordinary"
    assert "fs.write_file" in Enum.map(task_config.tool_disclosure["tools"], & &1["name"])

    # The same run asked again is the same Task, on the same Worker.
    assert {:error, :nothing_to_distill} = DreamingDistillation.trigger(org, owner.id)
  end

  test "the cxo Router hears nothing of the run's Task: not its Worker's reply, not its end",
       ctx do
    {group, task_id} = real_run!(ctx)

    {:ok, %{"participants" => participants}} =
      Conversations.list_group_conversation_participants(group, task_id)

    delegator = Enum.find(participants, &(&1["role_label"] == "delegator"))
    assert delegator["notification_filter"] == %{"messages" => "none", "statuses" => "none"}
    assert router_inputs(group) == []

    # The Worker replies in the Task, which then goes into review by itself.
    {:ok, task} = Conversations.get_group_conversation_record(group, task_id)
    worker = task["task_worker_agent_id"]

    participant =
      Enum.find(participants, &(&1["actor_type"] == "agent" and &1["agent_id"] == worker))

    {:ok, _} =
      SalixIM.ConversationServer.append_group_conversation_message(group, task_id, %{
        "kind" => "message",
        "participant_id" => participant["participant_id"],
        "actor_type" => "agent",
        "agent_id" => worker,
        "content" => [%{"type" => "text", "text" => "Proposed weekly-recap from the window."}],
        "idempotency_key" => "dreaming-reply-#{uniq()}"
      })

    {:ok, task} = Conversations.get_group_conversation_record(group, task_id)
    {:ok, owner} = ConversationPlacement.ensure_started(group, task_id)
    {:ok, watch} = SalixIM.ConversationActor.task_worker_watch(owner)
    test = SystemsRuntime.Proc.self()

    :sys.replace_state(watch, fn state ->
      result = SalixIM.ConversationActor.child_result_ready(owner, task["message_tail_seq"])
      SystemsRuntime.Proc.send(test, {:review, result})
      state
    end)

    assert_received {:review, {:ok, "ready_for_review"}}

    # The Router's conversation got no input from the reply or the end.
    assert router_inputs(group) == []
  end

  describe "the distillation Task" do
    setup ctx do
      global_read_on!(ctx)
      SystemsClock.advance(3_600_000)
      {:ok, %{"run" => run}} = DreamingDistillation.trigger(ctx.org, ctx.owner.id)
      assert_received {:task_created, _, _, _}
      %{run: run}
    end

    test "its reads stay in its window and budget, and end with its owner's role", ctx do
      %{org: org, cxo: cxo, run: run} = ctx

      read = fn tool, extra ->
        DreamingDistillation.authorize_read(
          Map.merge(
            %{
              "tenant_id" => org.salix_tenant_id,
              "group_id" => cxo.salix_group_id,
              "conversation_id" => run["conversation_id"],
              "tool" => tool
            },
            extra
          )
        )
      end

      window = %{"since" => iso(run["window_since"]), "until" => iso(run["window_until"])}
      assert {:ok, _window} = read.("cxo.list_tasks", window)
      assert {:ok, _window} = read.("cxo.read_task", %{})

      # Before the window, or a search: refused.
      earlier = %{window | "since" => run["window_since"] |> DateTime.add(-1) |> iso()}
      assert {:error, :outside_window} = read.("cxo.list_tasks", earlier)
      assert {:error, :tool_not_allowed} = read.("cxo.search_tasks", %{})

      # Another Task of the cxo Group is no run.
      assert {:error, :not_a_dreaming_run} =
               DreamingDistillation.authorize_read(%{
                 "tenant_id" => org.salix_tenant_id,
                 "group_id" => cxo.salix_group_id,
                 "conversation_id" => "cnv1_9999999999999999999",
                 "tool" => "cxo.read_task"
               })

      # The budget is bounded.
      for _ <- 3..DreamingDistillation.max_read_calls(),
          do: assert({:ok, _} = read.("cxo.read_task", %{}))

      assert {:error, :read_budget_exhausted} = read.("cxo.read_task", %{})
    end

    test "a demoted run owner ends the run's reads and proposals", ctx do
      %{org: org, cxo: cxo, owner: owner, run: run, sales: sales} = ctx
      second = user_fixture()
      {:ok, _} = Memberships.put_org_member(org.id, second.id, "owner")
      {:ok, _} = Memberships.put_org_member(org.id, owner.id, "admin")

      request = %{
        "tenant_id" => org.salix_tenant_id,
        "group_id" => cxo.salix_group_id,
        "conversation_id" => run["conversation_id"]
      }

      assert {:error, :org_owner_required} =
               DreamingDistillation.authorize_read(Map.put(request, "tool", "cxo.read_task"))

      assert {:error, :run_expired} =
               DreamingDistillation.propose(Map.merge(request, proposal(sales)))

      assert Repo.aggregate(where(DreamingSkillProposal, org_id: ^org.id), :count) == 0
    end

    test "its proposals are pending, once per Skill in its window", ctx do
      %{org: org, cxo: cxo, owner: owner, run: run, sales: sales} = ctx

      request =
        Map.merge(
          %{
            "tenant_id" => org.salix_tenant_id,
            "group_id" => cxo.salix_group_id,
            "conversation_id" => run["conversation_id"],
            "principals" => []
          },
          proposal(sales)
        )

      assert {:ok, %{"created" => true, "status" => "pending"} = first} =
               DreamingDistillation.propose(request)

      assert first["source_window_key"] ==
               "org_dreaming:#{iso(run["window_since"])}..#{iso(run["window_until"])}:weekly-recap"

      assert {:ok, %{"created" => false} = again} = DreamingDistillation.propose(request)
      assert again["proposal_id"] == first["proposal_id"]

      proposal = Repo.get!(DreamingSkillProposal, first["proposal_id"])
      assert proposal.status == "pending"
      assert proposal.created_by_user_id == owner.id
      assert proposal.delivery_results == %{}
      assert Repo.aggregate(where(DreamingSkillProposal, org_id: ^org.id), :count) == 1

      assert {:ok, %{"proposals" => [listed]}} = DreamingDistillation.list_proposals(request)
      assert listed["proposal_id"] == first["proposal_id"]
      refute Map.has_key?(listed, "skill_body")
    end

    test "outside a run, only the one owner the supervisor names may propose", ctx do
      %{org: org, cxo: cxo, owner: owner, sales: sales} = ctx

      request = fn open_id ->
        Map.merge(
          %{
            "tenant_id" => org.salix_tenant_id,
            "group_id" => cxo.salix_group_id,
            "conversation_id" => nil,
            "principals" => [%{"connect_id" => "imc_cxo", "open_id" => open_id}]
          },
          proposal(sales)
        )
      end

      assert {:error, :org_owner_required} = DreamingDistillation.propose(request.("ou_member"))

      assert {:ok, %{"created" => true, "source_window_key" => nil}} =
               DreamingDistillation.propose(request.("ou_owner"))

      {:ok, _} = Memberships.put_org_member(org.id, user_fixture().id, "owner")
      {:ok, _} = Memberships.put_org_member(org.id, owner.id, "admin")
      assert {:error, :org_owner_required} = DreamingDistillation.propose(request.("ou_owner"))

      # A standard Swarm's Group is no cxo Group.
      assert {:error, :not_a_cxo_swarm} =
               DreamingDistillation.propose(%{
                 request.("ou_owner")
                 | "group_id" => sales.salix_group_id
               })
    end
  end

  # ---- helpers ----

  # A real `"cxo"` Swarm with the CXO global read on, and one started run's
  # Task made through Salix: `{group_id, task_conversation_id}`.
  defp real_run!(%{org: org, owner: owner, cxo: fake} = ctx) do
    Repo.update_all(where(Project, id: ^fake.id),
      set: [archived_at: SystemsClock.timestamp(:utc_datetime_usec)]
    )

    {:ok, cxo} =
      CanonicalAgentClient.create_provisioned_project(
        org.id,
        %{"name" => "CXO", "slug" => "cxo-real-#{uniq()}"},
        kind: "cxo"
      )

    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, SalixClient)
    global_read_on!(ctx)
    group = cxo.salix_group_id
    {:ok, _} = Salix.Control.Groups.set_cxo_global_read(group, org.salix_tenant_id, true)
    SystemsClock.advance(3_600_000)

    assert {:ok, %{"run" => %{"status" => "started", "conversation_id" => task_id}}} =
             DreamingDistillation.trigger(org, owner.id)

    {group, task_id}
  end

  # The inputs the `"cxo"` Group's Router conversation received.
  defp router_inputs(group_id) do
    {:ok, conversation} = SalixIM.RouterConversationInput.ensure(group_id)

    {:ok, messages} =
      SalixIM.Conversations.list_group_conversation_messages(
        group_id,
        conversation["conversation_id"],
        limit: 100
      )

    Enum.filter(messages, &is_map(&1["agent_input"]))
  end

  defp proposal(target),
    do: %{
      "skill_name" => "weekly-recap",
      "skill_description" => "Weekly recap",
      "skill_body" => "Summarize the week.",
      "target_project_ids" => [target.id],
      "evidence_refs" => [%{"conversation_id" => "cnv1_1000000000000000001"}]
    }

  defp global_read_on!(%{org: org, owner: owner}) do
    {:ok, %{effective_at: at}} = CxoGlobalRead.set_enabled(org, true, actor_user_id: owner.id)
    assert Repo.get!(Organization, org.id).cxo_global_read_enabled_at == at
    at
  end

  defp enable!(conn, org) do
    assert %{"schedule" => %{"enabled" => true} = schedule} =
             conn |> put(api_path(org), %{"enabled" => true}) |> json_response(200) |> data()

    schedule
  end

  defp iso(%DateTime{} = at), do: at |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  defp show!(conn, org), do: conn |> get(api_path(org)) |> json_response(200) |> data()

  defp runs(org),
    do:
      Repo.all(
        from(r in DreamingRun,
          where: r.org_id == ^org.id,
          order_by: [desc: r.created_at, desc: r.id]
        )
      )

  defp conn_with_role(org, role) do
    user = user_fixture()
    {:ok, _} = Memberships.put_org_member(org.id, user.id, role)
    log_in_user(build_conn(), user)
  end

  defp api_path(org, rest \\ ""), do: "/dashboard/api/v1/orgs/#{org.slug}/dreaming#{rest}"
  defp data(%{"data" => data}), do: data
  defp uniq, do: SystemsRuntime.Proc.unique_integer([:positive])
end
