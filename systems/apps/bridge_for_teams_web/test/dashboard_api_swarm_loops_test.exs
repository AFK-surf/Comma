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

  test "an active system preset is an enterprise Task and an admin can pause, resume and end it",
       %{conn: conn, org: org, project: project, ids: ids} do
    id = ids.task

    {:ok, _} =
      SalixStore.Loops.update(id, fn row ->
        {:ok,
         Map.merge(row, %{
           "status" => "active",
           "trigger" => %{"every_minutes" => 120},
           "ifc" => %{"creator" => "system", "read_only" => true},
           "config" => %{"preset" => true, "cadence" => "2h"}
         })}
      end)

    current = fn -> conn |> seen(org, project) |> Enum.find(&(&1["id"] == id)) end

    assert %{"status" => "active", "kind" => "enterprise", "actions" => ["pause", "end"]} =
             current.()

    for {action, status} <- [{"pause", "paused"}, {"resume", "active"}, {"end", "ended"}] do
      conn |> post(swarm_path(org, project, "/loops/#{id}/#{action}")) |> json_response(200)
      assert {:ok, %{"status" => ^status}} = SalixStore.Loops.get(id)
    end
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

  test "a swarm admin updates a timed Loop cadence (interval and daily cron), audited, without altering preset identity; members and invalid inputs are refused",
       %{conn: conn, org: org, project: project, user: user, ids: ids} do
    # Timed Loop includes `form`; event-driven Loop returns `form: nil`.
    initial = seen(conn, org, project)
    own_row = Enum.find(initial, &(&1["id"] == ids.own))
    task_row = Enum.find(initial, &(&1["id"] == ids.task))

    assert own_row["form"] == %{
             "mode" => "interval",
             "interval_value" => "1",
             "interval_unit" => "hours",
             "cron" => "",
             "timezone" => "UTC"
           }

    assert task_row["form"] == nil

    # Admin updates timed Loop to 30-minute interval.
    conn
    |> put(swarm_path(org, project, "/loops/#{ids.own}"), %{
      "mode" => "interval",
      "interval_value" => "30",
      "interval_unit" => "minutes"
    })
    |> json_response(200)

    assert {:ok, %{"trigger" => %{"every_minutes" => 30}}} = SalixStore.Loops.get(ids.own)

    assert [audit] = Observability.list_audit_logs(org.id, action: "project_loop.trigger_updated")
    assert audit.actor_user_id == user.id
    assert audit.resource_id == ids.own
    assert audit.metadata["previous_trigger"] == %{"every_minutes" => 60}
    assert audit.metadata["trigger"] == %{"every_minutes" => 30}

    # Updating a system preset reflection Loop to daily cron preserves its preset config/cadence ("2h").
    {:ok, _} =
      SalixStore.Loops.update(ids.task, fn row ->
        {:ok,
         Map.merge(row, %{
           "status" => "active",
           "trigger" => %{"every_minutes" => 120},
           "ifc" => %{"creator" => "system", "read_only" => true},
           "config" => %{"preset" => true, "cadence" => "2h"}
         })}
      end)

    conn
    |> put(swarm_path(org, project, "/loops/#{ids.task}"), %{
      "mode" => "cron",
      "cron" => "0 9 * * *",
      "timezone" => "Asia/Shanghai"
    })
    |> json_response(200)

    assert {:ok,
            %{
              "trigger" => %{"cron" => "0 9 * * *", "timezone" => "Asia/Shanghai"},
              "config" => %{"preset" => true, "cadence" => "2h"}
            }} = SalixStore.Loops.get(ids.task)

    # Validation refusals: "once", out-of-range interval (<5m or >24h), invalid timezone -> 422.
    for bad <- [
          %{"mode" => "once", "run_at" => "2027-01-01 09:00", "timezone" => "UTC"},
          %{"mode" => "interval", "interval_value" => "4", "interval_unit" => "minutes"},
          %{"mode" => "interval", "interval_value" => "2", "interval_unit" => "days"},
          %{"mode" => "cron", "cron" => "0 9 * * *", "timezone" => "Mars/Olympus"}
        ] do
      assert %{"error" => %{"code" => "invalid_schedule"}} =
               conn
               |> put(swarm_path(org, project, "/loops/#{ids.own}"), bad)
               |> json_response(422)
    end

    # Non-5-field and impossible crons are rejected with 422 in both active and paused states,
    # keeping the previous trigger intact; preview also rejects @reboot.
    for bad_cron <- ["@reboot", "0 0 30 2 *"] do
      assert %{"error" => %{"code" => "invalid_schedule"}} =
               conn
               |> put(swarm_path(org, project, "/loops/#{ids.own}"), %{
                 "mode" => "cron",
                 "cron" => bad_cron,
                 "timezone" => "UTC"
               })
               |> json_response(422)
    end

    for bad_cron <- ["@reboot", "0 0 30 2 *"] do
      assert %{"recurrence" => nil} =
               conn
               |> get(swarm_path(org, project, "/schedules/preview"), %{
                 "mode" => "cron",
                 "cron" => bad_cron,
                 "timezone" => "UTC"
               })
               |> json_response(200)
               |> data()
    end

    conn |> post(swarm_path(org, project, "/loops/#{ids.own}/pause")) |> json_response(200)

    for bad_cron <- ["@reboot", "0 0 30 2 *"] do
      assert %{"error" => %{"code" => "invalid_schedule"}} =
               conn
               |> put(swarm_path(org, project, "/loops/#{ids.own}"), %{
                 "mode" => "cron",
                 "cron" => bad_cron,
                 "timezone" => "UTC"
               })
               |> json_response(422)
    end

    assert {:ok, %{"trigger" => %{"every_minutes" => 30}, "status" => "paused"}} =
             SalixStore.Loops.get(ids.own)

    # Failed Loop: valid update succeeds (with reschedule_on_resume); invalid cron returns 422 and preserves old trigger.
    {:ok, _} =
      SalixStore.Loops.update(ids.own, fn row ->
        {:ok, Map.put(row, "status", "failed")}
      end)

    assert %{"status" => "ok"} =
             conn
             |> put(swarm_path(org, project, "/loops/#{ids.own}"), %{
               "mode" => "interval",
               "interval_value" => "45",
               "interval_unit" => "minutes"
             })
             |> json_response(200)
             |> data()

    assert {:ok,
            %{
              "trigger" => %{"every_minutes" => 45},
              "status" => "failed",
              "next_run_at" => nil,
              "ifc" => %{"reschedule_on_resume" => true}
            }} = SalixStore.Loops.get(ids.own)

    assert %{"error" => %{"code" => "invalid_schedule"}} =
             conn
             |> put(swarm_path(org, project, "/loops/#{ids.own}"), %{
               "mode" => "cron",
               "cron" => "0 0 30 2 *",
               "timezone" => "UTC"
             })
             |> json_response(422)

    assert {:ok, %{"trigger" => %{"every_minutes" => 45}, "status" => "failed"}} =
             SalixStore.Loops.get(ids.own)

    # Non-admin member is refused with 403 and a denied audit entry.
    member = member_conn(org, project)

    assert %{"error" => %{"code" => "forbidden"}} =
             member
             |> put(swarm_path(org, project, "/loops/#{ids.own}"), %{
               "mode" => "interval",
               "interval_value" => "15",
               "interval_unit" => "minutes"
             })
             |> json_response(403)

    assert [denied] =
             Observability.list_audit_logs(org.id,
               action: "project_loop.trigger_updated",
               result: "denied"
             )

    assert denied.reason_class == "forbidden"
  end

  test "says so when the Loops cannot be read, and keeps the schedules", %{
    conn: conn,
    org: org,
    project: project
  } do
    with_client(UnavailableClient)

    assert %{
             "status" => "ok",
             "loops_status" => "unavailable",
             "schedules" => [],
             "missing_presets" => []
           } =
             conn |> get(swarm_path(org, project, "/schedules")) |> json_response(200) |> data()
  end

  test "exposes missing_presets only to eligible Swarm admins and enforces restore authorization & conflicts",
       %{conn: conn, org: org, project: project, agent: agent} do
    prev_worker =
      SystemsRuntime.get_env(:bridge_for_teams_core, BridgeForTeams.ProactiveReflection.Worker)

    SystemsRuntime.put_env(
      :bridge_for_teams_core,
      BridgeForTeams.ProactiveReflection.Worker,
      enabled: true
    )

    on_exit(fn ->
      if prev_worker,
        do:
          SystemsRuntime.put_env(
            :bridge_for_teams_core,
            BridgeForTeams.ProactiveReflection.Worker,
            prev_worker
          ),
        else:
          SystemsRuntime.delete_env(
            :bridge_for_teams_core,
            BridgeForTeams.ProactiveReflection.Worker
          )
    end)

    # 1. No preset Loop exists -> admin sees missing_presets in both Swarm and Org schedules.
    swarm_page =
      conn |> get(swarm_path(org, project, "/schedules")) |> json_response(200) |> data()

    assert [
             %{
               "key" => "2h",
               "name" => "Proactive reflection",
               "project" => project_id,
               "swarm_name" => swarm_name
             }
           ] = swarm_page["missing_presets"]

    assert project_id == project.id
    assert swarm_name == project.name

    org_page =
      conn |> get("/dashboard/api/v1/orgs/#{org.slug}/schedules") |> json_response(200) |> data()

    assert Enum.any?(
             org_page["missing_presets"],
             &(&1["key"] == "2h" and &1["project"] == project.id)
           )

    # 2. Non-admin member sees empty missing_presets and gets 403 + denied audit on restore.
    member = member_conn(org, project)

    member_page =
      member |> get(swarm_path(org, project, "/schedules")) |> json_response(200) |> data()

    assert member_page["missing_presets"] == []

    assert %{"error" => %{"code" => "forbidden"}} =
             member
             |> post(swarm_path(org, project, "/loops/presets/2h/restore"))
             |> json_response(403)

    assert [denied] =
             Observability.list_audit_logs(org.id,
               action: "project_loop.preset_restored",
               result: "denied"
             )

    assert denied.reason_class == "forbidden"

    # 3. Unknown preset key returns 404.
    assert %{"error" => %{"code" => "preset_not_found"}} =
             conn
             |> post(swarm_path(org, project, "/loops/presets/unknown/restore"))
             |> json_response(404)

    # 4. Once a live Task preset Loop exists (even with a custom cadence/name), missing_presets is empty
    #    and restore returns 409 preset_already_exists.
    preset_id = SalixStore.Ids.new_loop_id()

    {:ok, _} =
      SalixStore.Loops.create(
        loop(preset_id, project.salix_group_id, agent.salix_agent_id, %{
          "task_conversation_id" => "cnv_preset_custom_1",
          "name" => "Renamed reflection",
          "trigger" => %{"every_minutes" => 30},
          "config" => %{"preset" => true, "cadence" => "2h"},
          "status" => "paused"
        })
      )

    on_exit(fn ->
      SalixStore.Repo.delete_all(from(r in SalixStore.Loops.Row, where: r.id == ^preset_id))
    end)

    present_page =
      conn |> get(swarm_path(org, project, "/schedules")) |> json_response(200) |> data()

    assert present_page["missing_presets"] == []

    assert %{"error" => %{"code" => "preset_already_exists"}} =
             conn
             |> post(swarm_path(org, project, "/loops/presets/2h/restore"))
             |> json_response(409)
  end

  test "end-to-end preset restore lifecycle: missing -> restore -> present -> end -> missing -> restore again",
       %{conn: conn, org: org, project: project, agent: agent} do
    prev_worker =
      SystemsRuntime.get_env(:bridge_for_teams_core, BridgeForTeams.ProactiveReflection.Worker)

    SystemsRuntime.put_env(
      :bridge_for_teams_core,
      BridgeForTeams.ProactiveReflection.Worker,
      enabled: true
    )

    on_exit(fn ->
      SalixStore.Repo.delete_all(
        from(r in SalixStore.Loops.Row,
          where: r.group_id == ^project.salix_group_id and r.name == "Proactive reflection"
        )
      )

      if prev_worker,
        do:
          SystemsRuntime.put_env(
            :bridge_for_teams_core,
            BridgeForTeams.ProactiveReflection.Worker,
            prev_worker
          ),
        else:
          SystemsRuntime.delete_env(
            :bridge_for_teams_core,
            BridgeForTeams.ProactiveReflection.Worker
          )
    end)

    # Real in-process Salix client with a lightweight coordinator stub that writes real SalixStore.Loops rows
    # (so GET /schedules, POST /loops/:id/end, and PresetReflectionCoordinator.status all exercise real DB queries).
    defmodule EndToEndRestoreClient do
      use BridgeForTeams.TestSupport.CanonicalAgentClient
      alias BridgeForTeams.Salix.Erpc
      alias SalixStore.{Ids, Loops}

      defdelegate get_group(group_id), to: Erpc
      defdelegate list_loops_for_owners(agent_ids, group_id), to: Erpc
      defdelegate list_schedules_for_owners(agent_ids, group_id), to: Erpc
      defdelegate end_loop(agent_id, loop_id), to: Erpc

      def preset_reflection_status(group_id, cadences, opts \\ []),
        do: Erpc.preset_reflection_status(group_id, cadences, opts)

      def coordinate_preset_reflection_loop(%{
            "group_id" => group_id,
            "cadence" => cadence,
            "name" => name,
            "trigger" => trigger,
            "mode" => "restore"
          }) do
        if Loops.live_preset_exists?(group_id, cadence) do
          {:error, :already_exists}
        else
          agent_id = SystemsRuntime.PersistentTerm.get({__MODULE__, :agent_id})
          uniq = SystemsRuntime.Proc.unique_integer([:positive])
          conv_id = "cnv_e2e_preset_#{uniq}"
          loop_id = Ids.new_loop_id()

          {:ok, _} =
            Loops.create(%{
              "id" => loop_id,
              "tenant_id" => "ten_loops_test",
              "group_id" => group_id,
              "agent_id" => agent_id,
              "session_id" => "ses_loops_test",
              "task_conversation_id" => conv_id,
              "name" => name,
              "trigger" => trigger,
              "elf_sha256" => "deadbeef",
              "elf_path" => "/loops/cft-preset-reflection-2h.elf",
              "config" => %{"preset" => true, "cadence" => cadence},
              "ifc" => %{"creator" => "system", "read_only" => true},
              "status" => "active",
              "created_at" => SystemsClock.system_time(:millisecond)
            })

          {:ok,
           %{
             "status" => "installed",
             "conversation_id" => conv_id,
             "client_request_id" => "cft-preset-loop-#{cadence}:#{group_id}:r#{uniq}"
           }}
        end
      end
    end

    SystemsRuntime.PersistentTerm.put({EndToEndRestoreClient, :agent_id}, agent.salix_agent_id)
    on_exit(fn -> SystemsRuntime.PersistentTerm.erase({EndToEndRestoreClient, :agent_id}) end)
    with_client(EndToEndRestoreClient)

    # 1. GET /schedules sees missing_presets: ["2h"]
    page1 = conn |> get(swarm_path(org, project, "/schedules")) |> json_response(200) |> data()
    assert [%{"key" => "2h"}] = page1["missing_presets"]

    # 2. POST /loops/presets/2h/restore creates a real live Loop row
    assert %{"data" => %{"status" => "ok", "preset_key" => "2h", "conversation_id" => conv1}} =
             conn
             |> post(swarm_path(org, project, "/loops/presets/2h/restore"))
             |> json_response(200)

    assert is_binary(conv1)

    # 3. Re-read GET /schedules: missing_presets is empty and live "Proactive reflection" row appears
    page2 = conn |> get(swarm_path(org, project, "/schedules")) |> json_response(200) |> data()
    assert page2["missing_presets"] == []

    restored_row =
      Enum.find(
        loops(page2),
        &(&1["prompt"] == "Proactive reflection" and &1["status"] == "active")
      )

    assert restored_row != nil

    # 4. POST /loops/:id/end ends the restored Loop
    assert %{"data" => %{"status" => "ok"}} =
             conn
             |> post(swarm_path(org, project, "/loops/#{restored_row["id"]}/end"))
             |> json_response(200)

    # 5. Re-read GET /schedules: missing_presets contains "2h" again
    page3 = conn |> get(swarm_path(org, project, "/schedules")) |> json_response(200) |> data()
    assert [%{"key" => "2h"}] = page3["missing_presets"]

    # 6. Restore again succeeds with a new conversation_id
    assert %{"data" => %{"status" => "ok", "preset_key" => "2h", "conversation_id" => conv2}} =
             conn
             |> post(swarm_path(org, project, "/loops/presets/2h/restore"))
             |> json_response(200)

    assert is_binary(conv2) and conv2 != conv1
  end

  test "old Salix node hides missing_presets and returns 503 on restore", %{
    conn: conn,
    org: org,
    project: project
  } do
    prev_worker =
      SystemsRuntime.get_env(:bridge_for_teams_core, BridgeForTeams.ProactiveReflection.Worker)

    SystemsRuntime.put_env(
      :bridge_for_teams_core,
      BridgeForTeams.ProactiveReflection.Worker,
      enabled: true
    )

    on_exit(fn ->
      if prev_worker,
        do:
          SystemsRuntime.put_env(
            :bridge_for_teams_core,
            BridgeForTeams.ProactiveReflection.Worker,
            prev_worker
          ),
        else:
          SystemsRuntime.delete_env(
            :bridge_for_teams_core,
            BridgeForTeams.ProactiveReflection.Worker
          )
    end)

    defmodule OldNodeClient do
      use BridgeForTeams.TestSupport.CanonicalAgentClient
      def list_loops_for_owners(_agent_ids, _group_id), do: {:ok, []}
      def list_schedules_for_owners(_agent_ids, _group_id), do: {:ok, []}
      def get_group(group_id), do: {:ok, %{"group_id" => group_id, "router_agent_id" => "agt_r"}}
      def preset_reflection_status(_group_id, _cadences, _opts \\ []), do: {:error, :unavailable}
      def coordinate_preset_reflection_loop(_attrs), do: {:error, :unavailable}
    end

    with_client(OldNodeClient)

    page = conn |> get(swarm_path(org, project, "/schedules")) |> json_response(200) |> data()
    assert page["loops_status"] == "ok"
    assert page["missing_presets"] == []

    assert %{"error" => %{"code" => "write_failed"}} =
             conn
             |> post(swarm_path(org, project, "/loops/presets/2h/restore"))
             |> json_response(503)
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
