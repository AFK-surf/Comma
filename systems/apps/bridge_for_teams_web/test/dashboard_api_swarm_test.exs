defmodule BridgeForTeamsWeb.DashboardAPISwarmTest do
  @moduledoc """
  The Agent Swarm API behind the React Tasks and Settings pages and the
  Overview's Websites panel: paged tasks read from Salix, task creation with
  its places and models, the Scheduled view and schedule deletion, websites,
  rename, the default Task model, archive with its blockers, and the Access
  list. Swarm members create Tasks; other writes are for swarm admins, and a
  swarm member's is refused with a denied audit; someone outside the swarm
  gets 404.
  """
  use BridgeForTeamsWeb.DashboardCase, async: false

  use SystemsClock.Test,
    scope: ["Elixir.SalixStore", "Elixir.BridgeForTeamsWeb", "Elixir.BridgeForTeams"]

  alias BridgeForTeams.{
    Accounts,
    Agents,
    Memberships,
    Observability,
    ProjectIMConnects,
    Projects
  }

  alias BridgeForTeams.Salix.Reconciler

  defmodule SitesClient do
    use BridgeForTeams.TestSupport.CanonicalAgentClient
    @moduledoc false

    def list_agent_sites(agent_id),
      do: {:ok, [%{"name" => "marketing", "url" => "https://marketing-#{agent_id}.example.test"}]}
  end

  # A Salix node of the release before has no default place to run Tasks.
  defmodule PlaceUnknownClient do
    use BridgeForTeams.TestSupport.CanonicalAgentClient
    @moduledoc false

    def put_group_task_place(_tenant, _group, _place), do: {:error, :unavailable}
  end

  # A Salix node of the release before has no worker-less Task create.
  defmodule PlacementUnknownClient do
    use BridgeForTeams.TestSupport.CanonicalAgentClient
    @moduledoc false

    defdelegate get_group(group), to: BridgeForTeams.Salix.Erpc

    def create_placed_task_conversation(group_id, router_agent_id, attrs) do
      # What `:erpc.call` raises there, as `Erpc` answers it.
      {:error,
       {:error,
        {:exception, :undef,
         [
           {SalixIM.TaskPlacement, :create_task_conversation, [group_id, router_agent_id, attrs],
            []}
         ]}}}
      |> BridgeForTeams.Salix.Erpc.unknown_before_release(SalixIM.TaskPlacement)
    end
  end

  defmodule SchedulesClient do
    use BridgeForTeams.TestSupport.CanonicalAgentClient
    @moduledoc false
    # Cluster-wide schedules live in application env so deletes can change them.

    def list_group_im_connects(_group_id, _provider), do: {:ok, []}
    defdelegate triage_worker_configuration(group_id, opts), to: BridgeForTeams.Salix.Erpc

    def list_schedules_for_owners(_agent_ids, _group_id),
      do: {:ok, SystemsRuntime.get_env(:bridge_for_teams_core, :test_schedules, [])}

    def list_loops_for_owners(_agent_ids, _group_id) do
      case SystemsRuntime.get_env(:bridge_for_teams_core, :test_loops, []) do
        :unavailable -> {:error, :unavailable}
        loops -> {:ok, loops}
      end
    end

    def delete_schedule(id) do
      put_schedules(Enum.reject(schedules(), &(&1["id"] == id)))
      :ok
    end

    def update_schedule(id, changes) do
      case Enum.find(schedules(), &(&1["id"] == id)) do
        nil ->
          {:error, :not_found}

        current ->
          # As Salix merges: a recurrence kind replaces the others.
          dropped =
            cond do
              Map.has_key?(changes, "interval_minutes") -> ~w(cron timezone run_at)
              Map.has_key?(changes, "cron") -> ~w(interval_minutes run_at)
              Map.has_key?(changes, "run_at") -> ~w(interval_minutes cron timezone)
              true -> []
            end

          updated = current |> Map.drop(dropped) |> Map.merge(changes)
          put_schedules(Enum.map(schedules(), &if(&1["id"] == id, do: updated, else: &1)))
          {:ok, updated}
      end
    end

    def data_policy_describe_people(_tenant, _group, "conn_slack", ids),
      do:
        {:ok,
         Map.new(ids, fn
           "U_OWN" -> {"U_OWN", %{"name" => "Own Member", "email" => "own-member@example.com"}}
           id -> {id, %{"name" => "Ana Lin", "email" => "lin@example.com"}}
         end)}

    def update_task_schedule(_group_id, conversation_id, nil) do
      put_schedules(
        Enum.reject(schedules(), &(get_in(&1, ["payload", "conversation_id"]) == conversation_id))
      )

      {:ok, %{"conversation_id" => conversation_id, "schedule" => %{"schedule_id" => nil}}}
    end

    defp schedules, do: SystemsRuntime.get_env(:bridge_for_teams_core, :test_schedules, [])

    defp put_schedules(list),
      do: SystemsRuntime.put_env(:bridge_for_teams_core, :test_schedules, list)
  end

  defmodule UnavailableClient do
    use BridgeForTeams.TestSupport.CanonicalAgentClient
    @moduledoc false
    def list_group_im_connects(_group_id, _provider), do: {:ok, []}
    defdelegate triage_worker_configuration(group_id, opts), to: BridgeForTeams.Salix.Erpc
    def list_schedules_for_owners(_agent_ids, _group_id), do: {:error, :unavailable}
    def list_agent_sites(_agent_id), do: {:error, :unavailable}
    def list_group_conversations(_group_id, _opts), do: {:error, :unavailable}
  end

  defmodule LaterPageOutageClient do
    use BridgeForTeams.TestSupport.CanonicalAgentClient
    @moduledoc false
    # Requests run in the test process, which hears whenever agents are read.

    def list_group_conversations(_group_id, _opts), do: {:error, :timeout}

    def page_group_agents(tenant_id, group_id, opts) do
      SystemsRuntime.Proc.send(SystemsRuntime.Proc.self(), :agents_read)
      BridgeForTeams.Salix.Erpc.page_group_agents(tenant_id, group_id, opts)
    end
  end

  setup %{conn: conn} do
    SalixStore.S3.Fake.reset()
    %{conn: conn, user: user, org: org} = register_and_log_in_user(%{conn: conn})
    # The swarm model pickers offer only models an account serves.
    serve_models!(org)
    {:ok, project} = Projects.create_project(org.id, %{"name" => "Acme", "slug" => "acme"})
    drain_all()
    %{conn: conn, user: user, org: org, project: project}
  end

  describe "tasks" do
    test "lists tasks from Salix, newest first", %{conn: conn, org: org, project: project} do
      {:ok, titled} =
        create_conversation(project, %{
          "title" => "Incident triage",
          "kind" => "agent_task",
          "status" => "done",
          "schedule" => %{"schedule_id" => SalixStore.Ids.new_schedule_id(), "command" => "x"}
        })

      {:ok, untitled} = create_conversation(project, %{"title" => ""})

      data = conn |> get(swarm_path(org, project, "/tasks")) |> json_response(200) |> data()

      assert data["status"] == "ok"
      assert data["next_cursor"] == nil
      assert data["project"] == %{"id" => project.id, "name" => "Acme", "role" => "admin"}

      tasks = Map.new(data["tasks"], &{&1["id"], &1})

      assert %{
               "title" => "Incident triage",
               "status" => "done",
               "kind" => "agent_task",
               "scheduled" => true,
               "href" => href
             } = tasks[titled["conversation_id"]]

      assert href ==
               "/orgs/#{org.slug}/projects/#{project.id}/tasks/#{titled["conversation_id"]}"

      assert %{"title" => nil, "status" => "active", "scheduled" => false} =
               tasks[untitled["conversation_id"]]

      assert {:ok, _, 0} = DateTime.from_iso8601(tasks[untitled["conversation_id"]]["updated_at"])
    end

    test "costs a fixed number of queries however many tasks there are", %{
      conn: conn,
      org: org,
      project: project
    } do
      small = query_count(conn, swarm_path(org, project, "/tasks"))
      for n <- 1..5, do: {:ok, _} = create_conversation(project, %{"title" => "Task #{n}"})
      assert query_count(conn, swarm_path(org, project, "/tasks")) == small
    end

    test "says so when Salix is unavailable", %{conn: conn, org: org, project: project} do
      with_client(UnavailableClient)

      assert %{"status" => "unavailable", "tasks" => []} =
               conn |> get(swarm_path(org, project, "/tasks")) |> json_response(200) |> data()
    end

    test "creates a Task the swarm's Task agent runs, inside Salix by default; agent_id is ignored",
         %{conn: conn, org: org, project: project, user: user} do
      {:ok, worker} = create_agent(project, "helper")
      {:ok, router} = Agents.current_router(project)
      group_id = project.salix_group_id

      for title <- ["Launch support", ""] do
        assert %{"id" => id, "href" => href} =
                 conn
                 |> post(swarm_path(org, project, "/tasks"), %{
                   "title" => title,
                   "content" => "Draft the launch support plan.",
                   "agent_id" => worker.id
                 })
                 |> json_response(201)
                 |> data()

        assert href == "/orgs/#{org.slug}/projects/#{project.id}/tasks/#{id}"

        assert {:ok, %{"kind" => "agent_task"} = conversation} =
                 SalixIM.Conversations.get_group_conversation(group_id, id)

        # A blank title leaves Salix to name the Task.
        if title != "", do: assert(conversation["title"] == title)

        assert {:ok, %{"participants" => participants}} =
                 SalixIM.Conversations.list_group_conversation_participants(group_id, id)

        by_role = Map.new(participants, &{&1["role_label"], &1["agent_id"]})
        assert by_role["delegator"] == router.salix_agent_id
        assert by_role["worker"] == SalixAgent.TaskAgent.id(group_id)

        # Inside Salix: the Task agent's Session takes the Task.
        refute participants
               |> Enum.find(&(&1["role_label"] == "worker"))
               |> SalixIM.TaskConversationInput.station_worker?()
      end

      audit =
        org.id
        |> Observability.list_audit_logs(action: "project_conversation.created")
        |> List.first()

      assert audit.actor_user_id == user.id
      assert audit.metadata["agent_id"] == router.id
      refute inspect(audit) =~ "Launch support"
    end

    test "lists the places and models a Task can choose, the swarm's defaults marked", %{
      conn: conn,
      org: org,
      project: project
    } do
      ready = "device-ready"

      connect_station(org, project, ready, %{
        "tasks" => 2,
        "task_models" => %{"codex" => ["gpt-5.6-sol"]}
      })

      connect_station(org, project, "device-old-connector", %{})
      offline = "device-offline"
      offline_run = connect_station(org, project, offline, %{"tasks" => 2})
      {:ok, _} = SalixEnv.Registry.mark_disconnected(offline_run)

      {:ok, _result} =
        BridgeForTeams.Environments.reconcile_device_projection(projection_page_limit: 100)

      gpt = %{"kind" => "catalog", "model" => "gpt-5.6-sol", "allow_paid" => false}
      {:ok, _org} = BridgeForTeams.Orgs.update_org(org, %{"allowed_models" => [gpt]})

      # The swarm has an Agent VMM Cloud VM.
      ensure_vmm_cloud_vm!(org.salix_tenant_id, project.salix_group_id)

      targets = fn ->
        conn |> get(swarm_path(org, project, "/tasks/targets")) |> json_response(200) |> data()
      end

      # Salix, the Cloud VM and the station that takes Tasks now.
      assert %{"places" => places, "models" => models} = targets.()

      assert [
               %{"id" => "salix", "kind" => "salix", "default" => true},
               %{"id" => "cloud_vm", "kind" => "cloud_vm", "default" => false},
               %{
                 "id" => ^ready,
                 "kind" => "station",
                 "device_id" => ^ready,
                 "default" => false,
                 "models" => %{"codex" => ["gpt-5.6-sol"], "claude" => []}
               }
             ] = places

      assert [%{"key" => "", "choice" => nil, "label" => default}, platform, offered] = models
      assert default =~ "Swarm default"
      assert platform["choice"] == %{"kind" => "platform", "tier" => "worker"}
      assert %{"key" => "catalog:gpt-5.6-sol", "choice" => ^gpt} = offered

      # The swarm's default place is marked.
      {:ok, _place} =
        Projects.set_default_task_place(project, %{"kind" => "station", "device_id" => ready})

      assert %{"places" => places} = targets.()

      assert Enum.map(places, &{&1["id"], &1["default"]}) == [
               {"salix", false},
               {"cloud_vm", false},
               {ready, true}
             ]
    end

    test "Salix refuses a place or model the swarm cannot use, and nothing is made", %{
      conn: conn,
      org: org,
      project: project
    } do
      offline = "device-offline"
      offline_run = connect_station(org, project, offline, %{"tasks" => 2})
      {:ok, _} = SalixEnv.Registry.mark_disconnected(offline_run)
      gpt = %{"kind" => "catalog", "model" => "gpt-5.6-sol", "allow_paid" => false}
      {:ok, _org} = BridgeForTeams.Orgs.update_org(org, %{"allowed_models" => [gpt]})

      create = fn extra, status ->
        conn
        |> post(
          swarm_path(org, project, "/tasks"),
          Map.merge(%{"title" => "Refused", "content" => "Do it."}, extra)
        )
        |> json_response(status)
      end

      for {extra, code} <- [
            {%{"runs_on" => %{"kind" => "cloud_vm"}}, "cloud_vm_disabled"},
            {%{
               "runs_on" => %{"kind" => "station", "device_id" => offline},
               "model" => %{"kind" => "runtime", "provider" => "codex"}
             }, "station_offline"},
            {%{
               "runs_on" => %{"kind" => "station", "device_id" => "device-elsewhere"},
               "model" => %{"kind" => "runtime", "provider" => "codex"}
             }, "invalid_place"},
            {%{"model" => %{"kind" => "catalog", "model" => "claude-opus-4-7"}}, "invalid_model"},
            {%{"runs_on" => "station"}, "invalid_place"},
            {%{"content" => " "}, "invalid_task"},
            {%{"requester_user_id" => "forged-user"}, "invalid_task"},
            {%{"automatic_task_place" => true}, "invalid_task"}
          ] do
        assert %{"error" => %{"code" => ^code}} = create.(extra, 422)
      end

      assert {:ok, %{"data" => []}} =
               SalixIM.Conversations.list_group_conversations(project.salix_group_id, limit: 10)
    end

    test "a Salix node of the release before cannot create it: 503, and the browser asks again",
         %{conn: conn, org: org, project: project} do
      with_client(PlacementUnknownClient)

      assert %{"error" => %{"code" => "runtime_unavailable"}} =
               conn
               |> post(swarm_path(org, project, "/tasks"), %{"content" => "Do it."})
               |> json_response(503)

      with_client(BridgeForTeams.Salix.Erpc)

      assert %{"id" => _id} =
               conn
               |> post(swarm_path(org, project, "/tasks"), %{"content" => "Do it."})
               |> json_response(201)
               |> data()
    end

    test "a swarm member creates a Task too, on any place of the swarm", %{
      org: org,
      project: project
    } do
      member_conn = member_conn(org, project)

      assert %{"places" => [%{"id" => "salix", "default" => true} | _others]} =
               member_conn
               |> get(swarm_path(org, project, "/tasks/targets"))
               |> json_response(200)
               |> data()

      assert %{"id" => id} =
               member_conn
               |> post(swarm_path(org, project, "/tasks"), %{
                 "title" => "From a member",
                 "content" => "Summarize the week.",
                 "runs_on" => %{"kind" => "salix"},
                 "model" => %{"kind" => "platform", "tier" => "worker"}
               })
               |> json_response(201)
               |> data()

      # The member who asked is the Task's requester, also with a place and a model named.
      assert {:ok,
              %{"title" => "From a member", "source_refs" => %{"ifc_requester" => principal}}} =
               SalixIM.Conversations.get_group_conversation(project.salix_group_id, id)

      assert {:ok, {:comma_user, member_id}} = SalixAgent.Principal.decode(principal)

      assert {:ok, "user"} =
               BridgeForTeams.StationMembers.role(
                 org.salix_tenant_id,
                 project.salix_group_id,
                 member_id
               )

      assert %{"project" => %{"role" => "user"}} =
               member_conn
               |> get(swarm_path(org, project, "/tasks"))
               |> json_response(200)
               |> data()
    end
  end

  describe "schedules" do
    setup do
      on_exit(fn -> SystemsRuntime.delete_env(:bridge_for_teams_core, :test_schedules) end)
    end

    test "lists agent and task schedules with their recurrence, never another swarm's",
         %{conn: conn, org: org, project: project} do
      {:ok, agent} = create_agent(project, "scheduler")
      with_client(SchedulesClient)

      put_schedules([
        %{
          "id" => "sched-hourly",
          "agent_id" => agent.salix_agent_id,
          "prompt" => "daily standup digest",
          "interval_minutes" => 60,
          "created_at" => 1_700_000_000_000,
          "last_run" => 1_700_003_600_000
        },
        task_schedule(project),
        %{
          "id" => "sched-foreign",
          "agent_id" => "agent_someone_else",
          "prompt" => "not ours",
          "interval_minutes" => 5
        }
      ])

      data = conn |> get(swarm_path(org, project, "/schedules")) |> json_response(200) |> data()
      assert %{"status" => "ok", "truncated" => false} = data
      schedules = Map.new(data["schedules"], &{&1["id"], &1})
      refute Map.has_key?(schedules, "sched-foreign")

      assert %{
               "target" => "agent",
               "agent_name" => "scheduler",
               "prompt" => "daily standup digest",
               "recurrence" => "Every hour",
               "last_run_at" => "2023-11-14T23:13:20.000Z",
               "href" => agent_href
             } = schedules["sched-hourly"]

      assert agent_href == "/orgs/#{org.slug}/projects/#{project.id}/agents/#{agent.id}"

      assert %{
               "target" => "task",
               "prompt" => nil,
               "recurrence" => "Every Wednesday at 6:30 PM (Asia/Shanghai)",
               "last_run_at" => nil,
               "href" => task_href
             } = schedules["sched-task"]

      assert task_href == "/orgs/#{org.slug}/projects/#{project.id}/tasks/cnv1_task_schedule"
    end

    test "shows a chat reminder's time, maker and source, and pauses and resumes it", %{
      conn: conn,
      org: org,
      project: project,
      user: user
    } do
      {:ok, agent} = create_agent(project, "router")
      with_client(SchedulesClient)
      run_at = SystemsClock.system_time(:millisecond) + :timer.hours(3)

      put_schedules([
        %{
          "id" => "sched-once",
          "agent_id" => agent.salix_agent_id,
          "session_id" => "ses1_chat",
          "prompt" => "remind the team about the demo",
          "run_at" => run_at,
          "next_fire_at" => run_at,
          "ifc_creator" => "provider_user|conn_slack|U123",
          "created_at" => 1_700_000_000_000
        }
      ])

      assert %{
               "schedules" => [
                 %{
                   "recurrence" => "Once",
                   "once" => true,
                   "source" => "chat",
                   "status" => "active",
                   "next_run_at" => next_run_at,
                   "creator" => %{
                     "name" => "Ana Lin",
                     "email" => "lin@example.com",
                     "kind" => "chat"
                   }
                 }
               ]
             } =
               conn |> get(swarm_path(org, project, "/schedules")) |> json_response(200) |> data()

      assert {:ok, at, 0} = DateTime.from_iso8601(next_run_at)
      assert DateTime.to_unix(at, :millisecond) == run_at

      assert %{"schedules" => [%{"status" => "paused"}]} =
               conn
               |> post(swarm_path(org, project, "/schedules/sched-once/pause"))
               |> json_response(200)
               |> data()

      assert [audit] = Observability.list_audit_logs(org.id, action: "project_schedule.paused")
      assert audit.actor_user_id == user.id

      assert %{"schedules" => [%{"status" => "active"}]} =
               conn
               |> post(swarm_path(org, project, "/schedules/sched-once/resume"))
               |> json_response(200)
               |> data()

      assert %{"error" => %{"code" => "forbidden"}} =
               member_conn(org, project)
               |> post(swarm_path(org, project, "/schedules/sched-once/pause"))
               |> json_response(403)

      assert [%{"status" => "active"}] =
               SystemsRuntime.get_env(:bridge_for_teams_core, :test_schedules)
    end

    test "projects active schedules as paused and blocks resume while AI colleague is paused", %{
      conn: conn,
      org: org,
      project: project
    } do
      {:ok, agent} = create_agent(project, "router")
      with_client(SchedulesClient)

      run_at = 1_900_000_000_000

      put_schedules([
        %{
          "id" => "sched-active",
          "agent_id" => agent.salix_agent_id,
          "prompt" => "self-created reminder",
          "interval_minutes" => 60,
          "status" => "active",
          "next_fire_at" => run_at,
          "created_at" => 1_700_000_000_000,
          "last_run" => nil
        },
        %{
          "id" => "sched-archived",
          "agent_id" => agent.salix_agent_id,
          "prompt" => "archived reminder",
          "interval_minutes" => 60,
          "status" => "paused",
          "paused_by" => "archive",
          "next_fire_at" => nil,
          "created_at" => 1_700_000_000_001,
          "last_run" => nil
        }
      ])

      {:ok, paused_project} =
        project
        |> Ecto.Changeset.change(operator_paused_at: SystemsClock.utc_now())
        |> BridgeForTeams.Repo.update()

      paused_list =
        conn |> get(swarm_path(org, paused_project, "/schedules")) |> json_response(200) |> data()

      by_id = Map.new(paused_list["schedules"], &{&1["id"], &1})
      assert by_id["sched-active"]["status"] == "paused"
      assert by_id["sched-active"]["next_run_at"] == nil
      assert by_id["sched-archived"]["status"] == "archived"

      assert %{"error" => %{"code" => "operator_paused"}} =
               conn
               |> post(swarm_path(org, paused_project, "/schedules/sched-active/resume"))
               |> json_response(409)

      # Pausing an individual schedule still works while operator is paused.
      assert conn
             |> post(swarm_path(org, paused_project, "/schedules/sched-active/pause"))
             |> json_response(200)

      # Clearing operator_paused_at restores active display and allows resume.
      {:ok, resumed_project} =
        paused_project
        |> Ecto.Changeset.change(operator_paused_at: nil)
        |> BridgeForTeams.Repo.update()

      assert %{"schedules" => schedules} =
               conn
               |> post(swarm_path(org, resumed_project, "/schedules/sched-active/resume"))
               |> json_response(200)
               |> data()

      resumed_by_id = Map.new(schedules, &{&1["id"], &1})
      assert resumed_by_id["sched-active"]["status"] == "active"
      assert resumed_by_id["sched-active"]["next_run_at"] != nil
    end

    test "a member reads others' private reminders only as theirs; an admin reads them all", %{
      conn: conn,
      org: org,
      project: project
    } do
      {:ok, agent} = create_agent(project, "router")
      with_client(SchedulesClient)

      reminder = fn id, creator, origin ->
        %{
          "id" => id,
          "agent_id" => agent.salix_agent_id,
          "session_id" => "ses1_chat",
          "prompt" => "text of #{id}",
          "interval_minutes" => 60,
          "ifc_creator" => "provider_user|conn_slack|#{creator}",
          "origin_chat" => origin,
          "created_at" => 1_700_000_000_000
        }
      end

      put_schedules([
        reminder.("sched-dm", "U_ANA", %{"provider" => "slack", "private" => true}),
        reminder.("sched-old", "U_ANA", nil),
        reminder.("sched-channel", "U_ANA", %{"provider" => "slack", "private" => false}),
        reminder.("sched-mine", "U_OWN", %{"provider" => "slack", "private" => true})
      ])

      member = user_fixture(%{email: "own-member@example.com"})
      {:ok, _} = Memberships.put_org_member(org.id, member.id, "member")
      {:ok, _} = Memberships.put_project_member(project.id, member.id, "user")

      members_rows =
        log_in_user(build_conn(), member)
        |> get(swarm_path(org, project, "/schedules"))
        |> json_response(200)
        |> data()
        |> Map.fetch!("schedules")

      seen = Map.new(members_rows, &{&1["id"], &1})

      # Private rows come last whatever their time.
      assert members_rows
             |> Enum.drop_while(&(&1["private"] == false))
             |> Enum.all?(&(&1["private"] == true))

      # Another person's private reminder: whose it is, nothing else.
      assert %{"kind" => "personal", "private" => true} = seen["sched-dm"]

      assert seen["sched-dm"]["creator"] == %{
               "name" => "Ana Lin",
               "email" => nil,
               "kind" => "chat"
             }

      for key <- ~w(prompt recurrence next_run_at last_run_at last_outcome delivery form) do
        refute Map.has_key?(seen["sched-dm"], key)
      end

      # No chat recorded (made before chats were): private until known.
      assert %{"kind" => "unknown", "private" => true} = seen["sched-old"]

      assert %{"kind" => "enterprise", "private" => false, "prompt" => "text of sched-channel"} =
               seen["sched-channel"]

      # Their own, named by the email their directory gives.
      assert %{"kind" => "personal", "private" => false, "prompt" => "text of sched-mine"} =
               seen["sched-mine"]

      admin_seen =
        conn |> get(swarm_path(org, project, "/schedules")) |> json_response(200) |> data()

      assert Enum.all?(admin_seen["schedules"], &(&1["private"] == false and &1["prompt"] != nil))

      # A member whose directory gives no email is still known by the chat
      # user id they linked for their daily brief.
      linked = user_fixture()
      {:ok, _} = Memberships.put_org_member(org.id, linked.id, "member")
      {:ok, _} = Memberships.put_project_member(project.id, linked.id, "user")

      BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.DailyBriefMember{
        org_id: org.id,
        user_id: linked.id,
        provider: "slack",
        slack_workspace_id: "T1",
        slack_user_id: "U_ANA"
      })

      linked_seen =
        log_in_user(build_conn(), linked)
        |> get(swarm_path(org, project, "/schedules"))
        |> json_response(200)
        |> data()
        |> Map.fetch!("schedules")
        |> Map.new(&{&1["id"], &1})

      assert %{"private" => false, "prompt" => "text of sched-dm"} = linked_seen["sched-dm"]
      assert %{"private" => true} = linked_seen["sched-mine"]
    end

    test "flags the same reminder asked for twice", %{conn: conn, org: org, project: project} do
      {:ok, agent} = create_agent(project, "router")
      with_client(SchedulesClient)

      same = %{
        "agent_id" => agent.salix_agent_id,
        "prompt" => "Standup in 5 minutes",
        "cron" => "55 9 * * 1-5",
        "timezone" => "Asia/Shanghai",
        "next_fire_at" => 1_900_000_000_000,
        "created_at" => 1_700_000_000_000
      }

      put_schedules([
        Map.put(same, "id", "sched-a"),
        # Moved to another time without removing the old one: still a duplicate.
        same
        |> Map.merge(%{"id" => "sched-b", "prompt" => " standup in 5 minutes "})
        |> Map.put("cron", "0 10 * * 1-5"),
        # Paused: not counted.
        same |> Map.put("id", "sched-c") |> Map.put("status", "paused")
      ])

      flags =
        conn
        |> get(swarm_path(org, project, "/schedules"))
        |> json_response(200)
        |> data()
        |> Map.fetch!("schedules")
        |> Map.new(&{&1["id"], &1["duplicate"]})

      assert flags == %{"sched-a" => true, "sched-b" => true, "sched-c" => false}
    end

    test "pages past 200 schedules; the 201st is on the next page", %{
      conn: conn,
      org: org,
      project: project
    } do
      {:ok, agent} = create_agent(project, "router")
      with_client(SchedulesClient)

      put_schedules(
        for n <- 1..201 do
          %{
            "id" => "sched-#{n}",
            "agent_id" => agent.salix_agent_id,
            "prompt" => "reminder #{n}",
            "interval_minutes" => 60,
            "next_fire_at" => 1_800_000_000_000 + n,
            "created_at" => 1_700_000_000_000
          }
        end
      )

      first = conn |> get(swarm_path(org, project, "/schedules")) |> json_response(200) |> data()
      assert %{"truncated" => true, "next_cursor" => "200"} = first
      assert length(first["schedules"]) == 200

      assert %{"schedules" => [%{"id" => "sched-201"}], "next_cursor" => nil} =
               conn
               |> get(swarm_path(org, project, "/schedules"), %{"cursor" => "200"})
               |> json_response(200)
               |> data()
    end

    test "says where a reminder was asked for apart from where it posts", %{
      conn: conn,
      org: org,
      project: project
    } do
      {:ok, agent} = create_agent(project, "router")
      with_client(SchedulesClient)

      put_schedules([
        %{
          "id" => "sched-ops",
          "agent_id" => agent.salix_agent_id,
          "session_id" => "ses1_chat",
          "prompt" => "post the 10 AM numbers to the ops group",
          "cron" => "0 10 * * *",
          "timezone" => "Asia/Shanghai",
          "origin_chat" => %{"provider" => "feishu", "chat_id" => "oc_dm", "private" => true},
          "deliver_to" => %{
            "provider" => "feishu",
            "chat_id" => "oc_ops",
            "chat_name" => "运营群",
            "private" => false
          },
          "created_at" => 1_700_000_000_000
        },
        %{
          "id" => "sched-group",
          "agent_id" => agent.salix_agent_id,
          "session_id" => "ses1_chat",
          "prompt" => "post the weekly numbers",
          "interval_minutes" => 60,
          "origin_chat" => %{
            "provider" => "telegram",
            "chat_id" => "-100support",
            "chat_name" => "客服群",
            "private" => false
          },
          "deliver_to" => %{
            "provider" => "telegram",
            "chat_id" => "-100ops",
            "chat_name" => "运营群",
            "private" => false
          },
          "created_at" => 1_700_000_000_000
        },
        %{
          "id" => "sched-unsaid",
          "agent_id" => agent.salix_agent_id,
          "session_id" => "ses1_chat",
          "prompt" => "a reminder that names no chat",
          "interval_minutes" => 60,
          "origin_chat" => %{"provider" => "feishu", "chat_id" => "oc_dm", "private" => true},
          "created_at" => 1_700_000_000_000
        }
      ])

      rows =
        conn
        |> get(swarm_path(org, project, "/schedules"))
        |> json_response(200)
        |> data()
        |> Map.fetch!("schedules")
        |> Map.new(&{&1["id"], &1})

      # An admin: asked in a private chat, posting to the group the agent named.
      assert %{
               "created_in" => %{"provider" => "feishu", "private" => true},
               "deliver_to" => %{"provider" => "feishu", "private" => false, "name" => "运营群"}
             } = rows["sched-ops"]

      # A group the provider named, and where it posts.
      assert %{
               "created_in" => %{"private" => false, "name" => "客服群"},
               "deliver_to" => %{"name" => "运营群"}
             } = rows["sched-group"]

      # No recipient stated: nothing is shown as where it posts.
      assert %{"created_in" => %{"private" => true}, "deliver_to" => nil} = rows["sched-unsaid"]

      # Chat ids stay out of the answer.
      refute inspect(rows) =~ "oc_ops"
      refute inspect(rows) =~ "-100ops"

      # A member who did not ask for it reads the group schedule without names.
      member = user_fixture()
      {:ok, _} = Memberships.put_org_member(org.id, member.id, "member")
      {:ok, _} = Memberships.put_project_member(project.id, member.id, "user")

      member_rows =
        log_in_user(build_conn(), member)
        |> get(swarm_path(org, project, "/schedules"))
        |> json_response(200)
        |> data()
        |> Map.fetch!("schedules")
        |> Map.new(&{&1["id"], &1})

      assert %{
               "created_in" => %{"provider" => "telegram", "private" => false} = asked_in,
               "deliver_to" => %{"provider" => "telegram", "private" => false} = posts_to
             } = member_rows["sched-group"]

      refute Map.has_key?(asked_in, "name")
      refute Map.has_key?(posts_to, "name")
      refute inspect(member_rows) =~ "运营群"
    end

    test "an admin moves a reminder to another time or makes it repeat; a member cannot", %{
      conn: conn,
      org: org,
      project: project
    } do
      {:ok, agent} = create_agent(project, "router")
      with_client(SchedulesClient)

      put_schedules([
        %{
          "id" => "sched-move",
          "agent_id" => agent.salix_agent_id,
          "prompt" => "demo reminder",
          "run_at" => SystemsClock.system_time(:millisecond) + :timer.hours(1),
          "created_at" => 1_700_000_000_000
        }
      ])

      path = swarm_path(org, project, "/schedules/sched-move")

      # Saved with its time zone, so the form shows the same wall time again.
      assert %{
               "schedules" => [
                 %{
                   "recurrence" => "Once",
                   "form" => %{
                     "mode" => "once",
                     "run_at" => "2031-03-02 09:30",
                     "timezone" => "Asia/Shanghai"
                   }
                 }
               ]
             } =
               conn
               |> put(path, %{
                 "mode" => "once",
                 "run_at" => "2031-03-02 09:30",
                 "timezone" => "Asia/Shanghai"
               })
               |> json_response(200)
               |> data()

      assert [%{"run_at" => run_at}] =
               SystemsRuntime.get_env(:bridge_for_teams_core, :test_schedules)

      assert run_at == DateTime.to_unix(~U[2031-03-02 01:30:00Z], :millisecond)

      assert %{"error" => %{"code" => "invalid_schedule", "message" => passed}} =
               conn
               |> put(path, %{
                 "mode" => "once",
                 "run_at" => "2020-01-01 09:00",
                 "timezone" => "UTC"
               })
               |> json_response(422)

      assert passed =~ "passed"

      assert %{"error" => %{"message" => zone}} =
               conn
               |> put(path, %{
                 "mode" => "once",
                 "run_at" => "2031-03-02 09:30",
                 "timezone" => "Mars/Base"
               })
               |> json_response(422)

      assert zone =~ "time zone"

      assert %{"schedules" => [%{"recurrence" => "Every day at 9 AM (Asia/Shanghai)"}]} =
               conn
               |> put(path, %{
                 "mode" => "cron",
                 "cron" => "0 9 * * *",
                 "timezone" => "Asia/Shanghai"
               })
               |> json_response(200)
               |> data()

      assert %{"error" => %{"code" => "forbidden"}} =
               member_conn(org, project)
               |> put(path, %{
                 "mode" => "interval",
                 "interval_value" => "1",
                 "interval_unit" => "hours"
               })
               |> json_response(403)

      assert %{"recurrence" => "Once at 2031-03-02 09:30 (UTC)"} =
               conn
               |> get(swarm_path(org, project, "/schedules/preview"), %{
                 "mode" => "once",
                 "run_at" => "2031-03-02 09:30",
                 "timezone" => "UTC"
               })
               |> json_response(200)
               |> data()
    end

    test "the organization page lists the schedules of every Swarm the viewer opens", %{
      conn: conn,
      org: org,
      project: project
    } do
      {:ok, agent} = create_agent(project, "router")
      {:ok, other} = Projects.create_project(org.id, %{"name" => "Beta", "slug" => "beta"})
      drain_all()
      {:ok, other_agent} = create_agent(other, "beta router")
      with_client(SchedulesClient)

      put_schedules([
        %{
          "id" => "sched-acme",
          "agent_id" => agent.salix_agent_id,
          "prompt" => "acme digest",
          "interval_minutes" => 60,
          "next_fire_at" => 1_900_000_000_000,
          "created_at" => 1_700_000_000_000
        },
        %{
          "id" => "sched-beta",
          "agent_id" => other_agent.salix_agent_id,
          "prompt" => "beta digest",
          "interval_minutes" => 60,
          "next_fire_at" => 1_800_000_000_000,
          "created_at" => 1_700_000_000_000
        }
      ])

      data =
        conn
        |> get("/dashboard/api/v1/orgs/#{org.slug}/schedules")
        |> json_response(200)
        |> data()

      assert [
               %{"id" => "sched-beta", "swarm_name" => "Beta", "can_manage" => true},
               %{"id" => "sched-acme", "swarm_name" => "Acme", "project" => acme_id}
             ] = data["schedules"]

      assert acme_id == project.id

      assert %{
               "unavailable" => [],
               "loops_unavailable" => [],
               "more" => [],
               "next_swarm_cursor" => nil
             } = data

      # Loops that cannot be read are named, and the schedules stay listed.
      SystemsRuntime.put_env(:bridge_for_teams_core, :test_loops, :unavailable)
      on_exit(fn -> SystemsRuntime.delete_env(:bridge_for_teams_core, :test_loops) end)

      assert %{"schedules" => [_, _], "loops_unavailable" => [_, _] = without_loops} =
               conn
               |> get("/dashboard/api/v1/orgs/#{org.slug}/schedules")
               |> json_response(200)
               |> data()

      assert Enum.map(without_loops, & &1["name"]) |> Enum.sort() == ["Acme", "Beta"]

      SystemsRuntime.delete_env(:bridge_for_teams_core, :test_loops)

      # A member sees only the Swarms they were given, and manages none.
      member = user_fixture()
      {:ok, _} = Memberships.put_org_member(org.id, member.id, "member")
      {:ok, _} = Memberships.put_project_member(project.id, member.id, "user")

      assert %{"schedules" => [%{"id" => "sched-acme", "can_manage" => false}]} =
               log_in_user(build_conn(), member)
               |> get("/dashboard/api/v1/orgs/#{org.slug}/schedules")
               |> json_response(200)
               |> data()
    end

    test "the organization page reaches the 201st schedule of a Swarm and the 51st Swarm", %{
      conn: conn,
      org: org,
      project: project
    } do
      {:ok, agent} = create_agent(project, "router")

      # 50 more Swarms after "Acme" by name; the last of them is the 51st.
      # Keep the first and 50th on the full create_project + reconcile path and
      # bulk-insert interior filler Swarms 02..49 directly into projects.
      {:ok, first_swarm} =
        Projects.create_project(org.id, %{"name" => "Swarm 01", "slug" => "s1"})

      {:ok, last} = Projects.create_project(org.id, %{"name" => "Swarm 50", "slug" => "s50"})
      drain_all()

      template =
        BridgeForTeams.Repo.get!(BridgeForTeams.Schema.Project, first_swarm.id)
        |> Map.from_struct()
        |> Map.drop([
          :__meta__,
          :org,
          :department,
          :created_by_user,
          :operator_lead_user,
          :operator_mentor_user,
          :memberships,
          :agents
        ])

      filler_swarms =
        for n <- 2..49 do
          %{
            template
            | id: SystemsRuntime.Proc.uuid(),
              name: "Swarm #{String.pad_leading(Integer.to_string(n), 2, "0")}",
              slug: "s#{n}",
              salix_group_id: SalixStore.Ids.new_group_id(org.salix_tenant_id)
          }
        end

      assert {48, nil} =
               BridgeForTeams.Repo.insert_all(BridgeForTeams.Schema.Project, filler_swarms)

      {:ok, last_agent} = create_agent(last, "last router")
      with_client(SchedulesClient)

      put_schedules([
        %{
          "id" => "sched-last-swarm",
          "agent_id" => last_agent.salix_agent_id,
          "prompt" => "the 51st Swarm's reminder",
          "interval_minutes" => 60,
          "created_at" => 1_700_000_000_000
        }
        | for n <- 1..201 do
            %{
              "id" => "sched-#{n}",
              "agent_id" => agent.salix_agent_id,
              "prompt" => "reminder #{n}",
              "interval_minutes" => 60,
              "next_fire_at" => 1_800_000_000_000 + n,
              "created_at" => 1_700_000_000_000
            }
          end
      ])

      path = "/dashboard/api/v1/orgs/#{org.slug}/schedules"
      first = conn |> get(path) |> json_response(200) |> data()

      assert length(first["swarms"]) == 50
      assert length(first["schedules"]) == 200
      refute Enum.any?(first["schedules"], &(&1["id"] in ["sched-201", "sched-last-swarm"]))

      # The Swarm with more schedules is named with its next page.
      acme_id = project.id
      assert [%{"id" => ^acme_id, "name" => "Acme", "cursor" => cursor}] = first["more"]

      assert %{"schedules" => [%{"id" => "sched-201", "swarm_name" => "Acme"}], "more" => []} =
               conn
               |> get(path, %{"project" => acme_id, "cursor" => cursor})
               |> json_response(200)
               |> data()

      # The next Swarms are a page away.
      assert %{"next_swarm_cursor" => "50"} = first

      assert %{
               "swarms" => [%{"id" => last_id}],
               "schedules" => [%{"id" => "sched-last-swarm"}],
               "next_swarm_cursor" => nil
             } = conn |> get(path, %{"swarm_cursor" => "50"}) |> json_response(200) |> data()

      assert last_id == last.id
    end

    test "org paging visits every Schedule and Loop exactly once when fire times tie", %{
      conn: conn,
      org: org,
      project: project
    } do
      {:ok, agent} = create_agent(project, "router")
      with_client(SchedulesClient)

      same_time = 1_900_000_000_000

      put_schedules(
        for n <- 1..150 do
          %{
            "id" => "tie-sched-#{String.pad_leading(Integer.to_string(n), 3, "0")}",
            "agent_id" => agent.salix_agent_id,
            "prompt" => "tied schedule #{n}",
            "interval_minutes" => 60,
            "next_fire_at" => same_time,
            "created_at" => 1_700_000_000_000
          }
        end
      )

      SystemsRuntime.put_env(
        :bridge_for_teams_core,
        :test_loops,
        for n <- 1..150 do
          %{
            "loop_id" => "tie-loop-#{String.pad_leading(Integer.to_string(n), 3, "0")}",
            "agent_id" => agent.salix_agent_id,
            "group_id" => project.salix_group_id,
            "name" => "tied loop #{n}",
            "kind" => "agent",
            "status" => "active",
            "trigger" => %{"every_minutes" => 60},
            "next_run_at" => same_time,
            "created_at" => 1_700_000_000_000
          }
        end
      )

      on_exit(fn -> SystemsRuntime.delete_env(:bridge_for_teams_core, :test_loops) end)

      path = "/dashboard/api/v1/orgs/#{org.slug}/schedules"
      p1 = conn |> get(path) |> json_response(200) |> data()
      assert length(p1["schedules"]) == 200
      assert [%{"id" => pid, "cursor" => "200"}] = p1["more"]
      assert pid == project.id

      p2 =
        conn |> get(path, %{"project" => pid, "cursor" => "200"}) |> json_response(200) |> data()

      assert length(p2["schedules"]) == 100
      assert p2["more"] == []

      got =
        (p1["schedules"] ++ p2["schedules"])
        |> Enum.map(&{&1["project"], &1["type"], &1["id"]})

      expected =
        for(
          n <- 1..150,
          do:
            {project.id, "schedule",
             "tie-sched-#{String.pad_leading(Integer.to_string(n), 3, "0")}"}
        ) ++
          for(
            n <- 1..150,
            do:
              {project.id, "loop", "tie-loop-#{String.pad_leading(Integer.to_string(n), 3, "0")}"}
          )

      assert Enum.sort(got) == Enum.sort(expected)
      assert length(Enum.uniq(got)) == 300
    end

    test "deletes an agent schedule and a task schedule", %{
      conn: conn,
      org: org,
      project: project,
      user: user
    } do
      {:ok, agent} = create_agent(project, "scheduler")
      with_client(SchedulesClient)

      put_schedules([
        %{"id" => "sched-drop", "agent_id" => agent.salix_agent_id, "prompt" => "weekly report"},
        task_schedule(project)
      ])

      assert %{"schedules" => [%{"id" => "sched-task"}]} =
               conn
               |> delete(swarm_path(org, project, "/schedules/sched-drop"))
               |> json_response(200)
               |> data()

      assert [audit] = Observability.list_audit_logs(org.id, action: "project_schedule.deleted")
      assert audit.actor_user_id == user.id
      assert audit.resource_id == "sched-drop"
      refute inspect(audit) =~ "weekly report"

      assert %{"schedules" => []} =
               conn
               |> delete(swarm_path(org, project, "/schedules/sched-task"))
               |> json_response(200)
               |> data()

      assert [task_audit] =
               Observability.list_audit_logs(org.id, action: "project_task_schedule.delete")

      assert task_audit.resource_id == "cnv1_task_schedule"

      assert %{"error" => %{"code" => "schedule_not_found"}} =
               conn
               |> delete(swarm_path(org, project, "/schedules/sched-drop"))
               |> json_response(404)
    end

    test "a swarm member cannot delete a schedule; the attempt is audited", %{
      org: org,
      project: project
    } do
      with_client(SchedulesClient)
      put_schedules([task_schedule(project)])

      assert %{"error" => %{"code" => "forbidden"}} =
               member_conn(org, project)
               |> delete(swarm_path(org, project, "/schedules/sched-task"))
               |> json_response(403)

      assert [_still_there] = SystemsRuntime.get_env(:bridge_for_teams_core, :test_schedules)

      assert [audit] =
               Observability.list_audit_logs(org.id,
                 action: "project_schedule.deleted",
                 result: "denied"
               )

      assert audit.reason_class == "forbidden"
      assert audit.metadata["surface"] == "schedule"
      assert audit.metadata["schedule_id_configured"] in [true, "true"]
      refute inspect(audit) =~ "sched-task"
    end

    test "says so when Salix is unavailable", %{conn: conn, org: org, project: project} do
      with_client(UnavailableClient)

      assert %{"status" => "unavailable", "schedules" => []} =
               conn |> get(swarm_path(org, project, "/schedules")) |> json_response(200) |> data()
    end
  end

  describe "websites" do
    test "lists the sites the swarm's agents publish", %{conn: conn, org: org, project: project} do
      assert %{"status" => "ok", "items" => [], "total" => 0} =
               conn |> get(swarm_path(org, project, "/websites")) |> json_response(200) |> data()

      {:ok, agent} = create_agent(project, "publisher")
      with_client(SitesClient)
      BridgeForTeams.Sites.invalidate_project_sites_cache(project.id)

      data = conn |> get(swarm_path(org, project, "/websites")) |> json_response(200) |> data()
      assert data["total"] == length(data["items"])

      assert %{"name" => "marketing", "agent_name" => "publisher", "agent_href" => agent_href} =
               Enum.find(data["items"], &(&1["url"] =~ agent.salix_agent_id))

      assert agent_href == "/orgs/#{org.slug}/projects/#{project.id}/agents/#{agent.id}"
    end

    test "says so when Salix is unavailable", %{conn: conn, org: org, project: project} do
      {:ok, _agent} = create_agent(project, "publisher")
      with_client(UnavailableClient)
      BridgeForTeams.Sites.invalidate_project_sites_cache(project.id)

      assert %{"status" => "unavailable"} =
               conn |> get(swarm_path(org, project, "/websites")) |> json_response(200) |> data()
    end
  end

  defmodule SandboxesOn do
    @moduledoc "A Salix with Task sandboxes set up (`SalixAgent.Sandboxes`)."
    def enabled?, do: true
  end

  describe "settings" do
    test "where sandboxes are set up, a sandbox is a place to run Tasks; where the Cloud VM is retired, it is one no more",
         %{conn: conn, org: org, project: project} do
      SystemsRuntime.put_env(:salix_agent, :sandboxes_mod, SandboxesOn)

      on_exit(fn ->
        SystemsRuntime.delete_env(:salix_agent, :sandboxes_mod)
        SystemsRuntime.delete_env(:salix_agent, :cloud_vm_retired)
      end)

      # Sandboxes set up, and no VM provider for the swarm yet: a sandbox is a
      # place, the Cloud VM is not.
      assert %{
               "places" => [
                 %{"id" => "salix"},
                 %{"id" => "sandbox", "models" => %{"codex" => [], "claude" => []}}
               ]
             } =
               conn
               |> get(swarm_path(org, project, "/tasks/targets"))
               |> json_response(200)
               |> data()

      assert %{
               "cloud_vm" => %{
                 "selectable" => false,
                 "retired" => false,
                 "issue" => "No Cloud VM is set up for this swarm."
               }
             } =
               conn
               |> get(swarm_path(org, project, "/agents/targets"))
               |> json_response(200)
               |> data()

      # The swarm has an Agent VMM Cloud VM, not retired: both are places.
      ensure_vmm_cloud_vm!(org.salix_tenant_id, project.salix_group_id)

      assert %{"places" => places} =
               conn
               |> get(swarm_path(org, project, "/tasks/targets"))
               |> json_response(200)
               |> data()

      assert [
               %{"id" => "salix", "kind" => "salix"},
               %{"id" => "sandbox", "kind" => "sandbox", "label" => "A sandbox"},
               %{"id" => "cloud_vm", "kind" => "cloud_vm"}
             ] = places

      assert %{"cloud_vm" => %{"selectable" => true, "retired" => false}} =
               conn
               |> get(swarm_path(org, project, "/agents/targets"))
               |> json_response(200)
               |> data()

      SystemsRuntime.put_env(:salix_agent, :cloud_vm_retired, true)

      # The New task form: a sandbox, and no Cloud VM whatever the switch says.
      assert %{"places" => places} =
               conn
               |> get(swarm_path(org, project, "/tasks/targets"))
               |> json_response(200)
               |> data()

      assert [
               %{"id" => "salix", "kind" => "salix"},
               %{"id" => "sandbox", "kind" => "sandbox", "label" => "A sandbox"}
             ] = places

      # The place picker of Settings.
      assert %{
               "cloud_vm" => %{"selectable" => false, "retired" => true, "issue" => issue},
               "sandbox" => %{"selectable" => true}
             } =
               conn
               |> get(swarm_path(org, project, "/agents/targets"))
               |> json_response(200)
               |> data()

      assert issue == "The Cloud VM is retired here: a sandbox takes its place."

      # The default place: a sandbox is stored and named; the Cloud VM is refused.
      path = swarm_path(org, project, "/settings/task-place")

      assert %{"task_place" => %{"place" => %{"kind" => "sandbox"}, "label" => "A sandbox"}} =
               conn
               |> put(path, %{"place" => %{"kind" => "sandbox"}})
               |> json_response(200)
               |> data()

      assert {:ok, %{"kind" => "sandbox"}} = Projects.default_task_place(project)

      assert %{"error" => %{"code" => "cloud_vm_retired"}} =
               conn |> put(path, %{"place" => %{"kind" => "cloud_vm"}}) |> json_response(422)

      # Once the Group's Cloud VM is retired, the Devices page has no Cloud VM section left to stop.
      :ok = SalixStore.Compute.retire_group_workload(project.salix_group_id)

      assert %{"cloud_vm" => nil} =
               conn |> get(swarm_path(org, project, "/devices")) |> json_response(200) |> data()
    end

    test "shows identity, runtime ids and the access list", %{
      conn: conn,
      org: org,
      project: project
    } do
      grantee = user_fixture(email: "grantee@example.com", name: "Grace")
      {:ok, _} = Memberships.put_project_member(project.id, grantee.id, "user")

      data = conn |> get(swarm_path(org, project, "/settings")) |> json_response(200) |> data()

      assert data["project"] == %{
               "id" => project.id,
               "name" => "Acme",
               "slug" => "acme",
               "status" => "active",
               "role" => "admin",
               "runtime_id" => project.salix_group_id
             }

      assert data["org_runtime_id"] == org.salix_tenant_id
      assert %{"truncated" => false, "members" => members} = data["access"]

      grantee_id = grantee.id

      assert %{"id" => ^grantee_id, "name" => "Grace", "email" => "grantee@example.com"} =
               Enum.find(members, &(&1["id"] == grantee_id))
    end

    test "costs a fixed number of queries however many grants there are", %{
      conn: conn,
      org: org,
      project: project
    } do
      small = query_count(conn, swarm_path(org, project, "/settings"))

      for _ <- 1..3 do
        {:ok, _} = Memberships.put_project_member(project.id, user_fixture().id, "user")
      end

      assert query_count(conn, swarm_path(org, project, "/settings")) == small
    end

    test "renames the swarm and keeps its slug", %{conn: conn, org: org, project: project} do
      assert %{"project" => %{"name" => "Renamed Swarm", "slug" => "acme"}} =
               conn
               |> patch(swarm_path(org, project, "/settings"), %{"name" => "  Renamed Swarm "})
               |> json_response(200)
               |> data()

      assert {:ok, %{name: "Renamed Swarm", slug: "acme"}} = Projects.get_project(project.id)

      assert %{"error" => %{"details" => %{"fields" => %{"name" => ["can't be blank"]}}}} =
               conn
               |> patch(swarm_path(org, project, "/settings"), %{"name" => "   "})
               |> json_response(422)
    end

    test "an admin sets the default place to run Tasks: Salix, the Cloud VM or a station", %{
      conn: conn,
      org: org,
      project: project,
      user: admin
    } do
      path = swarm_path(org, project, "/settings/task-place")

      # Unset: Tasks run inside Salix.
      assert %{
               "task_place" => %{
                 "status" => "ok",
                 "place" => %{"kind" => "salix"},
                 "label" => "Salix"
               }
             } =
               conn |> get(swarm_path(org, project, "/settings")) |> json_response(200) |> data()

      # The Cloud VM is a place once the swarm has an Agent VMM Cloud VM.
      ensure_vmm_cloud_vm!(org.salix_tenant_id, project.salix_group_id)

      assert %{"task_place" => %{"place" => %{"kind" => "cloud_vm"}, "label" => "The Cloud VM"}} =
               conn
               |> put(path, %{"place" => %{"kind" => "cloud_vm"}})
               |> json_response(200)
               |> data()

      assert {:ok, %{"kind" => "cloud_vm"}} = Projects.default_task_place(project)

      # A station the swarm does not have is refused and changes nothing.
      assert %{"error" => %{"code" => "invalid_place"}} =
               conn
               |> put(path, %{
                 "place" => %{"kind" => "station", "device_id" => "device-elsewhere"}
               })
               |> json_response(422)

      # A Salix node of the release before: nothing is stored, and saving again works.
      with_client(PlaceUnknownClient)

      assert %{"error" => %{"code" => "write_failed"}} =
               conn |> put(path, %{"place" => %{"kind" => "salix"}}) |> json_response(503)

      with_client(BridgeForTeams.Salix.Erpc)

      assert %{"task_place" => %{"place" => %{"kind" => "salix"}}} =
               conn
               |> put(path, %{"place" => %{"kind" => "salix"}})
               |> json_response(200)
               |> data()

      audits = Observability.list_audit_logs(org.id, action: "project.default_task_place_changed")

      assert Enum.sort(Enum.map(audits, & &1.redacted_diff["default_task_place"]["to"])) == [
               "cloud_vm",
               "salix"
             ]

      assert Enum.all?(audits, &(&1.actor_user_id == admin.id and &1.result == "ok"))
    end

    test "a default place naming the Group's VM as its Agent VMM Host's station shows as the Cloud VM",
         %{conn: conn, org: org, project: project} do
      # As the Cloud VM cutover stores it for a Group whose VM is on its Host.
      vm = %{
        "kind" => "station",
        "device_id" => SalixStore.RuntimeIds.cloud_vm_device_id(project.salix_group_id)
      }

      {:ok, _} =
        SalixStore.CasRecord.update(
          SalixStore.Keys.ctl_group(project.salix_group_id),
          &Map.put(&1, "default_task_place", vm),
          create: false
        )

      assert %{"task_place" => %{"place" => ^vm, "label" => "The Cloud VM"}} =
               conn |> get(swarm_path(org, project, "/settings")) |> json_response(200) |> data()
    end

    test "an admin sets the default Task model from the platform model and the org's models", %{
      conn: conn,
      org: org,
      project: project,
      user: admin
    } do
      platform = %{"kind" => "platform", "tier" => "worker"}
      gpt = %{"kind" => "catalog", "model" => "gpt-5.6-sol", "allow_paid" => false}
      sol = %{"kind" => "catalog", "model" => "gpt-6.1-sol", "allow_paid" => false}
      {:ok, _org} = BridgeForTeams.Orgs.update_org(org, %{"allowed_models" => [gpt]})
      path = swarm_path(org, project, "/settings/task-model")

      # Unset: each Task runs the org's default Task model; that row clears a default.
      assert %{
               "task_model" => %{
                 "status" => "ok",
                 "key" => "",
                 "label" => "Organization default (" <> _,
                 "models" => rows
               }
             } =
               conn |> get(swarm_path(org, project, "/settings")) |> json_response(200) |> data()

      assert [
               %{"key" => "", "choice" => nil, "disabled" => false},
               %{"key" => "platform:worker", "choice" => ^platform, "disabled" => false},
               %{"key" => "catalog:gpt-5.6-sol", "choice" => ^gpt, "disabled" => false}
             ] = rows

      assert %{"error" => %{"code" => "invalid_model"}} =
               conn |> put(path, %{"model" => sol}) |> json_response(422)

      assert %{
               "task_model" => %{
                 "key" => "platform:worker",
                 "models" => [unset, platform_row | _]
               }
             } =
               conn |> put(path, %{"model" => platform}) |> json_response(200) |> data()

      assert %{"key" => "", "choice" => nil, "disabled" => false} = unset
      assert platform_row["choice"] == platform

      assert %{"task_model" => %{"key" => "catalog:gpt-5.6-sol", "label" => "GPT-5.6 Sol"}} =
               conn |> put(path, %{"model" => gpt}) |> json_response(200) |> data()

      assert {:ok, ^gpt} = Projects.default_task_model(project)

      # Clearing it gives each Task the org's default Task model again.
      assert %{"task_model" => %{"key" => "", "label" => "Organization default (" <> _}} =
               conn |> delete(path) |> json_response(200) |> data()

      assert {:ok, nil} = Projects.default_task_model(project)

      assert [_, _, _] =
               audits =
               Observability.list_audit_logs(org.id, action: "project.default_task_model_changed")

      assert Enum.all?(audits, &(&1.actor_user_id == admin.id and &1.result == "ok"))
    end

    # Prod 2026-11-18 (HyperShell): the org removed its only Claude account;
    # the swarm's default Task model stayed a Claude model, listed as an
    # ordinary choice, and every Task that named no model stopped.
    test "a default Task model no enabled account serves is named so and the picker leaves it out",
         %{conn: conn, org: org, project: project} do
      gpt = %{"kind" => "catalog", "model" => "gpt-5.6-sol", "allow_paid" => false}
      opus = %{"kind" => "catalog", "model" => "claude-opus-5-5", "allow_paid" => false}
      {:ok, org} = BridgeForTeams.Orgs.update_org(org, %{"allowed_models" => [gpt, opus]})
      {:ok, _} = Projects.set_default_task_model(project, opus)

      tenant = org.salix_tenant_id
      {:ok, %{"accounts" => accounts}} = SalixAgent.AccountPool.list(tenant)
      claude = Enum.find(accounts, &((&1["source"] || &1["provider"]) == "claude"))
      assert {:ok, _} = SalixAgent.AccountPool.delete(tenant, claude["id"], claude["version"])

      assert %{
               "task_model" => %{
                 "key" => "catalog:claude-opus-5-5",
                 "label" => label,
                 "unserved" => true,
                 "models" => rows
               }
             } =
               conn |> get(swarm_path(org, project, "/settings")) |> json_response(200) |> data()

      assert label =~ "no enabled account serves it"

      assert [
               %{"key" => "", "disabled" => false},
               %{"key" => "catalog:claude-opus-5-5", "disabled" => true, "label" => current},
               %{"key" => "platform:worker", "disabled" => false},
               %{"key" => "catalog:gpt-5.6-sol", "disabled" => false}
             ] = rows

      assert current =~ "(current; no enabled account serves it)"

      # Following an org default that no account serves says so too.
      {:ok, org} = BridgeForTeams.Orgs.update_org(org, %{"default_task_model" => opus})
      {:ok, nil} = Projects.clear_default_task_model(project)

      assert %{"task_model" => %{"key" => "", "unserved" => true, "label" => unset}} =
               conn |> get(swarm_path(org, project, "/settings")) |> json_response(200) |> data()

      assert unset =~ "; no enabled account serves it)"
    end

    test "an allowlisted discovery keeps its name in the default settings and its OpenAI group",
         %{conn: conn, org: org, project: project} do
      alias SalixAgent.SubscriptionStore, as: Store

      id = "gpt-7-preview"
      choice = %{"kind" => "catalog", "model" => id, "allow_paid" => false}
      [plan] = serve_models!(org, ["codex"])

      assert {:ok, _} =
               Store.update(
                 org.salix_tenant_id,
                 Map.merge(plan, %{
                   "models" => [id],
                   "model_info" => %{id => %{"name" => "GPT-7 Preview"}}
                 }),
                 plan["version"]
               )

      assert {:ok, _} =
               BridgeForTeams.Orgs.update_org(org, %{
                 "allowed_models" => [choice],
                 "default_task_model" => choice
               })

      settings =
        conn |> get(swarm_path(org, project, "/settings")) |> json_response(200) |> data()

      assert settings["task_model"]["label"] == "Organization default (GPT-7 Preview)"

      assert %{"choice" => ^choice, "group" => "OpenAI", "label" => "GPT-7 Preview"} =
               Enum.find(
                 settings["task_model"]["models"],
                 &(&1["key"] == "catalog:gpt-7-preview")
               )
    end

    test "without an allowed list, a model only an API key serves is offered pay-per-use and saves",
         %{conn: conn, org: org, project: project} do
      {:ok, _key} =
        SalixAgent.AccountPool.create(org.salix_tenant_id, %{
          "credential_kind" => "provider_api_key",
          "source" => "openrouter",
          "api_key" => "sk-or-v1-0123456789abcdef"
        })

      assert %{"task_model" => %{"models" => rows}} =
               conn |> get(swarm_path(org, project, "/settings")) |> json_response(200) |> data()

      # A model no subscription here serves (codex and claude only) is
      # offered only pay-per-use.
      keys = MapSet.new(rows, & &1["key"])

      assert %{"key" => key, "choice" => paid, "disabled" => false, "label" => label} =
               Enum.find(rows, fn row ->
                 String.ends_with?(row["key"], "+paid") and
                   not MapSet.member?(keys, String.trim_trailing(row["key"], "+paid"))
               end)

      assert paid["allow_paid"] == true
      assert label =~ "(pay-per-use)"

      assert %{"task_model" => %{"key" => ^key}} =
               conn
               |> put(swarm_path(org, project, "/settings/task-model"), %{"model" => paid})
               |> json_response(200)
               |> data()
    end

    test "an allowed list that allows a model only plain does not offer it pay-per-use",
         %{conn: conn, org: org, project: project} do
      {:ok, _key} =
        SalixAgent.AccountPool.create(org.salix_tenant_id, %{
          "credential_kind" => "provider_api_key",
          "source" => "openrouter",
          "api_key" => "sk-or-v1-0123456789abcdef"
        })

      # Only the key serves Claude models now.
      tenant = org.salix_tenant_id
      {:ok, %{"accounts" => accounts}} = SalixAgent.AccountPool.list(tenant)
      claude = Enum.find(accounts, &((&1["source"] || &1["provider"]) == "claude"))
      assert {:ok, _} = SalixAgent.AccountPool.delete(tenant, claude["id"], claude["version"])

      opus = %{"kind" => "catalog", "model" => "claude-opus-4-8", "allow_paid" => false}
      gpt = %{"kind" => "catalog", "model" => "gpt-5.6-sol", "allow_paid" => false}
      {:ok, org} = BridgeForTeams.Orgs.update_org(org, %{"allowed_models" => [gpt, opus]})

      assert %{"task_model" => %{"models" => rows}} =
               conn |> get(swarm_path(org, project, "/settings")) |> json_response(200) |> data()

      assert ["", "platform:worker", "catalog:gpt-5.6-sol"] = Enum.map(rows, & &1["key"])
    end

    test "archiving waits until every IM connection is disabled", %{
      conn: conn,
      org: org,
      project: project
    } do
      {:ok, connect} =
        ProjectIMConnects.create_project_connect(org.id, project.id, "slack", %{
          app_name: "Comma",
          app_id: "A123",
          client_id: "cid",
          client_secret: "fake-client-secret",
          signing_secret: "fake-signing-secret"
        })

      assert %{"error" => %{"code" => "archive_blocked", "message" => message}} =
               conn |> post(swarm_path(org, project, "/archive")) |> json_response(409)

      assert message =~ "Disable every IM connection"
      assert {:ok, %{status: "active"}} = Projects.get_project(project.id)

      {:ok, _} =
        ProjectIMConnects.disable_project_connect(org.id, project.id, connect["connect_id"])

      assert %{"redirect" => redirect, "notice" => notice} =
               conn |> post(swarm_path(org, project, "/archive")) |> json_response(200) |> data()

      assert redirect == "/orgs/#{org.slug}/projects"
      assert notice =~ "archived"

      assert {:ok, %{status: "archived", archived_at: %DateTime{}}} =
               Projects.get_project(project.id)
    end

    test "refuses to archive when Salix cannot confirm the swarm is quiet", %{
      conn: conn,
      org: org,
      project: project
    } do
      with_client(UnavailableClient)

      assert %{"error" => %{"code" => "runtime_unavailable"}} =
               conn |> post(swarm_path(org, project, "/archive")) |> json_response(503)

      assert {:ok, %{status: "active"}} = Projects.get_project(project.id)
    end

    test "a swarm member reads Settings but cannot rename or archive", %{
      org: org,
      project: project
    } do
      member_conn = member_conn(org, project)

      assert %{"project" => %{"role" => "user"}, "task_model" => %{"status" => "ok", "key" => ""}} =
               member_conn
               |> get(swarm_path(org, project, "/settings"))
               |> json_response(200)
               |> data()

      assert %{"error" => %{"message" => rename_message}} =
               member_conn
               |> patch(swarm_path(org, project, "/settings"), %{"name" => "Forged"})
               |> json_response(403)

      assert rename_message =~ "Only Agent Swarm admins can rename"

      assert %{"error" => %{"message" => archive_message}} =
               member_conn |> post(swarm_path(org, project, "/archive")) |> json_response(403)

      assert archive_message =~ "Only Agent Swarm admins can archive"
      assert {:ok, %{name: "Acme", status: "active"}} = Projects.get_project(project.id)

      assert %{"error" => %{"message" => model_message}} =
               member_conn
               |> put(swarm_path(org, project, "/settings/task-model"), %{
                 "model" => %{"kind" => "platform", "tier" => "worker"}
               })
               |> json_response(403)

      assert model_message =~ "Only Agent Swarm admins can change the default Task model"

      assert %{"error" => %{"message" => place_message}} =
               member_conn
               |> put(swarm_path(org, project, "/settings/task-place"), %{
                 "place" => %{"kind" => "salix"}
               })
               |> json_response(403)

      assert place_message =~ "Only Agent Swarm admins can change the default place to run Tasks"
      assert {:ok, nil} = Projects.default_task_place(project)
      assert {:ok, nil} = Projects.default_task_model(project)

      assert %{"error" => %{"message" => ^model_message}} =
               member_conn
               |> delete(swarm_path(org, project, "/settings/task-model"))
               |> json_response(403)

      for {action, count} <- [
            {"project.renamed", 1},
            {"project.archived", 1},
            {"project.default_task_model_changed", 2},
            {"project.default_task_place_changed", 1}
          ] do
        audits = Observability.list_audit_logs(org.id, action: action, result: "denied")
        assert length(audits) == count
        assert Enum.all?(audits, &(&1.resource_id == project.id))
        assert Enum.all?(audits, &(&1.reason_class == "forbidden"))
      end
    end
  end

  describe "access" do
    test "grants, changes and removes swarm access with audits", %{
      conn: conn,
      org: org,
      project: project,
      user: admin
    } do
      assert %{"access" => %{"members" => members}} =
               conn
               |> post(swarm_path(org, project, "/access"), %{
                 "email" => " Member@Example.com ",
                 "role" => "user"
               })
               |> json_response(200)
               |> data()

      {:ok, member} = Accounts.get_user_by_email("member@example.com")
      assert Enum.any?(members, &(&1["id"] == member.id and &1["role"] == "user"))
      assert {:ok, "user"} = Memberships.project_role(project.id, member.id)

      assert %{"access" => %{"members" => members}} =
               conn
               |> patch(swarm_path(org, project, "/access/#{member.id}"), %{"role" => "admin"})
               |> json_response(200)
               |> data()

      assert Enum.any?(members, &(&1["id"] == member.id and &1["role"] == "admin"))

      conn |> delete(swarm_path(org, project, "/access/#{member.id}")) |> json_response(200)
      assert {:error, :not_found} = Memberships.project_role(project.id, member.id)

      for {action, diff} <- [
            {"project_member.granted", %{"from" => nil, "to" => "user"}},
            {"project_member.role_changed", %{"from" => "user", "to" => "admin"}},
            {"project_member.removed", %{"from" => "admin", "to" => nil}}
          ] do
        assert [audit] = Observability.list_audit_logs(org.id, action: action)
        assert audit.actor_user_id == admin.id
        assert audit.resource_id == member.id
        assert audit.redacted_diff["role"] == diff
      end
    end

    test "a swarm member cannot change access; each attempt is audited", %{
      org: org,
      project: project,
      user: admin
    } do
      member_conn = member_conn(org, project)

      member_conn
      |> post(swarm_path(org, project, "/access"), %{
        "email" => "forged-access@example.com",
        "role" => "admin"
      })
      |> json_response(403)

      member_conn
      |> patch(swarm_path(org, project, "/access/#{admin.id}"), %{"role" => "admin"})
      |> json_response(403)

      member_conn |> delete(swarm_path(org, project, "/access/#{admin.id}")) |> json_response(403)

      assert {:error, :not_found} = Accounts.get_user_by_email("forged-access@example.com")

      assert [grant] =
               Observability.list_audit_logs(org.id,
                 action: "project_member.granted",
                 result: "denied"
               )

      assert is_nil(grant.resource_id)
      assert grant.metadata["attempted_email_configured"] in [true, "true"]
      assert grant.metadata["attempted_role"] == "admin"
      refute inspect(grant.metadata) =~ "forged-access"

      for action <- ["project_member.role_changed", "project_member.removed"] do
        assert [audit] = Observability.list_audit_logs(org.id, action: action, result: "denied")
        assert audit.resource_id == admin.id
        assert audit.metadata["surface"] == "project_access"
      end
    end
  end

  describe "visibility" do
    test "an org member without a grant, or an outsider, gets 404", %{org: org, project: project} do
      plain = user_fixture()
      {:ok, _} = Memberships.put_org_member(org.id, plain.id, "member")

      for page <- ["/tasks", "/schedules", "/websites", "/settings"] do
        assert %{"error" => %{"code" => "project_not_found"}} =
                 build_conn()
                 |> log_in_user(plain)
                 |> get(swarm_path(org, project, page))
                 |> json_response(404)

        assert %{"error" => %{"code" => "org_not_found"}} =
                 build_conn()
                 |> log_in_user(user_fixture())
                 |> get(swarm_path(org, project, page))
                 |> json_response(404)
      end

      assert %{"error" => %{"code" => "project_not_found"}} =
               build_conn()
               |> log_in_user(plain)
               |> post(swarm_path(org, project, "/archive"))
               |> json_response(404)
    end

    test "writes need the page's CSRF token", %{conn: conn, org: org, project: project} do
      conn = get(conn, ~p"/orgs/#{org.slug}/projects/#{project.id}/settings")

      [_, token] =
        Regex.run(~r/<meta name="csrf-token" content="([^"]+)"/, html_response(conn, 200))

      conn = conn |> recycle() |> put_private(:plug_skip_csrf_protection, false)

      assert_error_sent(403, fn ->
        patch(conn, swarm_path(org, project, "/settings"), %{"name" => "No token"})
      end)

      assert %{"ok" => true} =
               conn
               |> put_req_header("x-csrf-token", token)
               |> patch(swarm_path(org, project, "/settings"), %{"name" => "With token"})
               |> json_response(200)
    end
  end

  # `BridgeForTeams.SwarmGovernance`: off, an org admin manages every Swarm
  # (the tests above); on, only the org owner and the Swarm's one lead do.
  describe "strict Swarm governance" do
    test "org admins read the switch; only an owner turns it on or off", %{conn: conn, org: org} do
      path = "/dashboard/api/v1/orgs/#{org.slug}/settings/swarm-governance"
      admin = user_fixture()
      {:ok, _} = Memberships.put_org_member(org.id, admin.id, "admin")
      admin_conn = log_in_user(build_conn(), admin)
      member = user_fixture()
      {:ok, _} = Memberships.put_org_member(org.id, member.id, "member")
      member_conn = log_in_user(build_conn(), member)

      assert %{"strict_swarm_governance" => false} =
               admin_conn |> get(path) |> json_response(200) |> data()

      assert %{"error" => %{"code" => "forbidden"}} =
               admin_conn
               |> put(path, %{"strict_swarm_governance" => true})
               |> json_response(403)

      assert %{"error" => %{"code" => "forbidden"}} =
               member_conn
               |> put(path, %{"strict_swarm_governance" => true})
               |> json_response(403)

      assert %{"strict_swarm_governance" => true} =
               conn
               |> put(path, %{"strict_swarm_governance" => true})
               |> json_response(200)
               |> data()

      assert [audit] =
               Observability.list_audit_logs(org.id,
                 action: "org.swarm_governance.updated",
                 result: "ok"
               )

      assert audit.actor_user_id != admin.id

      # The admin's and the member's refused attempts are audited.
      assert [_, _] =
               Observability.list_audit_logs(org.id,
                 action: "org.swarm_governance.updated",
                 result: "denied"
               )
    end

    test "only the owner and the one lead manage the swarm; an org admin cannot reach it", %{
      conn: conn,
      org: org,
      project: project
    } do
      [admin, lead, other] = for _ <- 1..3, do: user_fixture()
      {:ok, _} = Memberships.put_org_member(org.id, admin.id, "admin")

      for user <- [lead, other],
          do: {:ok, _} = Memberships.put_org_member(org.id, user.id, "member")

      {:ok, _} = Memberships.put_project_member(project.id, lead.id, "admin")
      {:ok, _} = Memberships.put_project_member(project.id, other.id, "user")

      conn
      |> put("/dashboard/api/v1/orgs/#{org.slug}/settings/swarm-governance", %{
        "strict_swarm_governance" => true
      })
      |> json_response(200)

      admin_conn = log_in_user(build_conn(), admin)
      admin_conn |> get(swarm_path(org, project, "/settings")) |> json_response(404)

      admin_conn
      |> patch(swarm_path(org, project, "/settings"), %{"name" => "Taken over"})
      |> json_response(404)

      log_in_user(build_conn(), other)
      |> patch(swarm_path(org, project, "/settings"), %{"name" => "Taken over"})
      |> json_response(403)

      assert %{"project" => %{"name" => "By the lead"}} =
               log_in_user(build_conn(), lead)
               |> patch(swarm_path(org, project, "/settings"), %{"name" => "By the lead"})
               |> json_response(200)
               |> data()

      assert %{"project" => %{"name" => "By the owner"}} =
               conn
               |> patch(swarm_path(org, project, "/settings"), %{"name" => "By the owner"})
               |> json_response(200)
               |> data()

      # One lead: a second admin grant is refused until the lead leaves.
      assert %{"error" => %{"code" => "swarm_lead_exists"}} =
               conn
               |> patch(swarm_path(org, project, "/access/#{other.id}"), %{"role" => "admin"})
               |> json_response(409)

      assert {:ok, "user"} = Memberships.project_grant(project.id, other.id)

      # A Swarm's daily brief: the admin without a grant gets 404, the owner
      # does not.
      brief = "/dashboard/api/v1/orgs/#{org.slug}/daily-brief"
      settings = %{"project_id" => project.id, "enabled" => false}

      admin_conn |> put(brief <> "/settings", settings) |> json_response(404)
      admin_conn |> get(brief <> "?project_id=#{project.id}") |> json_response(404)
      refute conn |> put(brief <> "/settings", settings) |> Map.get(:status) == 404

      :ok = Memberships.remove_project_member(project.id, lead.id)
      {:ok, _} = Memberships.put_project_member(project.id, admin.id, "admin")
      refute admin_conn |> put(brief <> "/settings", settings) |> Map.get(:status) == 404

      # Triage manages every Swarm's chat connects: only the owner reaches it.
      for path <- ["/lark-triage", "/triage"] do
        admin_conn |> get("/dashboard/api/v1/orgs/#{org.slug}#{path}") |> json_response(404)
        refute conn |> get("/dashboard/api/v1/orgs/#{org.slug}#{path}") |> Map.get(:status) == 404
      end
    end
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
      Agents.get_agent(agent.id)
    end
  end

  # A device of the swarm whose Comma station reports `capabilities`; answers
  # its connector run.
  defp connect_station(org, project, device_id, capabilities) do
    {:ok, _transport_id, record} =
      SalixEnv.Registry.connect(
        "nonode@nohost",
        %{
          "tenant_id" => org.salix_tenant_id,
          "group_id" => project.salix_group_id,
          "device_id" => device_id,
          "connector_id" => "connector-" <> device_id,
          "name" => "Mac Studio"
        },
        transport_id: "transport-" <> device_id
      )

    run_id = record["connector_run_id"]
    {:ok, _} = SalixEnv.Registry.update_meta(run_id, &Map.put(&1, "capabilities", capabilities))
    refresh_device_projection(project.id, device_id, 20)
    run_id
  end

  defp refresh_device_projection(_project_id, _device_id, 0),
    do: flunk("device projection did not converge")

  defp refresh_device_projection(project_id, device_id, attempts) do
    assert {:ok, _result} =
             BridgeForTeams.Environments.reconcile_device_projection(projection_page_limit: 100)

    unless BridgeForTeams.Repo.get_by(BridgeForTeams.Schema.ProjectDeviceProjection,
             project_id: project_id,
             device_id: device_id
           ),
           do: refresh_device_projection(project_id, device_id, attempts - 1)
  end

  defp create_conversation(project, attrs) do
    SalixIM.ConversationServer.create_group_conversation(
      project.salix_group_id,
      Map.merge(
        %{"title" => "Task", "kind" => "user_chat", "status" => "active", "participants" => []},
        attrs
      )
    )
  end

  defp task_schedule(project) do
    %{
      "id" => "sched-task",
      "receiver" => "task",
      "payload" => %{
        "agent_group_id" => project.salix_group_id,
        "conversation_id" => "cnv1_task_schedule"
      },
      "cron" => "30 18 * * 3",
      "timezone" => "Asia/Shanghai",
      "created_at" => 1_700_000_000_000,
      "last_run" => nil
    }
  end

  defp put_schedules(list),
    do: SystemsRuntime.put_env(:bridge_for_teams_core, :test_schedules, list)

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

  defp ensure_vmm_cloud_vm!(tenant_id, group_id) do
    registration_id =
      "host-" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

    {:ok, registration} =
      SalixStore.AgentVMMFixtures.registration(%{
        id: registration_id,
        tenant_id: tenant_id,
        group_id: group_id,
        device_id: "host-device-#{registration_id}",
        credential: String.duplicate("h", 32)
      })

    {:ok, pool} =
      SalixStore.Compute.create_pool(%{
        id: "host-pool-" <> registration_id,
        tenant_id: tenant_id,
        name: "Host",
        region: "local",
        provider_policy: %{"providers" => ["agent_vmm"]},
        capabilities: ["runtime_exec"]
      })

    {:ok, environment} =
      SalixStore.Compute.create_environment(%{
        id: "host-project-" <> registration_id,
        tenant_id: tenant_id,
        owner_type: "project",
        owner_id: "project-" <> registration_id,
        pool_id: pool.id
      })

    {:ok, _binding} =
      SalixStore.Compute.create_provider_binding(%{
        id: "host-binding-" <> registration_id,
        pool_id: pool.id,
        environment_id: environment.id,
        provider: "agent_vmm",
        provider_ref: registration_id
      })

    Ecto.Changeset.change(registration, status: "ready", desired_enabled: true)
    |> SalixStore.Repo.update!()

    assert {:ok, :ok} =
             SalixStore.AgentVMM.observe_registration(registration_id, "gateway-test", %{
               "connectionEpoch" => "7",
               "inventoryWatermark" => 0,
               "inventory" => []
             })

    {:ok, _vm, :created} =
      SalixStore.Compute.ensure_group_workload(%{
        "tenant_id" => tenant_id,
        "group_id" => group_id,
        "provider" => "agent_vmm",
        "provider_resource_id" => registration_id,
        "provider_resource_name" =>
          SalixStore.RuntimeIds.cloud_vm_provider_resource_name(group_id),
        "env_id" => SalixStore.RuntimeIds.cloud_vm_env_id(group_id),
        "device_id" => SalixStore.RuntimeIds.cloud_vm_device_id(group_id),
        "connector_id" => SalixStore.RuntimeIds.cloud_vm_connector_id(group_id),
        "alias" => "cloud-vm",
        "status" => "ready",
        "created_at" => SystemsClock.system_time(:millisecond)
      })
  end
end
