defmodule BridgeForTeamsWeb.DashboardSwarmStillfailTest do
  use BridgeForTeamsWeb.DashboardCase, async: false

  alias BridgeForTeams.{Cmft, Memberships, Observability, Projects, SwarmGovernance}
  alias BridgeForTeams.Salix.Reconciler

  @now ~U[2026-11-25 03:00:00.000000Z]

  defmodule FakeStillfailClient do
    use BridgeForTeams.TestSupport.CanonicalAgentClient
    @moduledoc false

    # Two stations, as a swarm connected before it took one Monoid workspace.
    def stillfail_stations(_group_id) do
      SystemsRuntime.get_env(
        :bridge_for_teams_core,
        :stillfail_page_test_stations,
        {:ok,
         [station("dev_1", "Hypershell · Tokyo", true), station("dev_2", "Office Mac", false)]}
      )
    end

    def station(id, name, connected) do
      %{
        "id" => id,
        "name" => name,
        "workspace_id" => "ws_" <> id,
        "connected" => connected,
        "connected_at" => DateTime.to_unix(~U[2026-11-24 10:00:00Z], :millisecond)
      }
    end

    def station_usage(_group_id, _from, _to, _by, _source, _device) do
      {:ok, []}
    end

    def daily_brief_station_tasks(_group_id) do
      SystemsRuntime.get_env(:bridge_for_teams_core, :stillfail_page_test_tasks, {:ok, []})
    end

    def remove_stillfail_station(_group_id, _device_id), do: {:ok, :removed}

    def stillfail_attach_token_hash(tenant_id, group_id, token_hash, replace_device_id \\ nil) do
      case SystemsRuntime.get_env(:bridge_for_teams_core, :stillfail_page_test_attach_result) do
        fun when is_function(fun, 4) ->
          fun.(tenant_id, group_id, token_hash, replace_device_id)

        fun when is_function(fun, 3) ->
          fun.(tenant_id, group_id, token_hash)

        {:ok, _} = ok ->
          ok

        {:error, _} = err ->
          err

        nil ->
          {:ok, %{"server" => "wss://salix.example.test", "device_id" => "dev_attached"}}
      end
    end

    def stillfail_connect_line_with_device(_tenant_id, _group_id) do
      case SystemsRuntime.get_env(:bridge_for_teams_core, :stillfail_page_test_line_result) do
        {:ok, _} = ok ->
          ok

        {:error, _} = err ->
          err

        nil ->
          {:ok, %{"line" => "comma wss://salix.example.test tok_1", "device_id" => "dev_line_1"}}
      end
    end

    def cancel_pending_stillfail_station(_group_id, _device_id) do
      case SystemsRuntime.get_env(
             :bridge_for_teams_core,
             :stillfail_page_test_cancel_pending_result
           ) do
        {:ok, _} = ok -> ok
        {:error, _} = err -> err
        nil -> {:ok, :removed}
      end
    end

    def list_group_im_connects(_group_id, _provider), do: {:ok, []}
    def slack_manifest(_name), do: {:ok, %{}}
    def get_group(_group_id), do: {:error, :not_found}
    def list_oauth_provider_apps(_tenant_id), do: {:ok, []}
    def list_group_oauth_bindings(_group_id), do: {:ok, []}
    def get_composio_settings(_tenant_id), do: {:ok, %{"configured" => false}}
    def list_composio_connected_accounts(_tenant_id, _group_id), do: {:ok, []}

    def list_tenant_stillfail_stations(_tenant_id) do
      SystemsRuntime.get_env(
        :bridge_for_teams_core,
        :stillfail_page_test_tenant_owned,
        {:ok, []}
      )
    end

    def link_stillfail_station(tenant_id, target_group_id, source_group_id, device_id) do
      case SystemsRuntime.get_env(:bridge_for_teams_core, :stillfail_page_test_link_result) do
        fun when is_function(fun, 4) ->
          fun.(tenant_id, target_group_id, source_group_id, device_id)

        {:ok, _} = ok ->
          ok

        {:error, _} = err ->
          err

        nil ->
          {:ok,
           %{
             "id" => device_id,
             "name" => "Shared Monoid",
             "workspace_id" => "ws_" <> device_id,
             "connected" => true,
             "connected_at" => DateTime.to_unix(~U[2026-11-24 10:00:00Z], :millisecond),
             "shared" => true,
             "source_group_id" => source_group_id
           }}
      end
    end
  end

  # The Salix Device record `BridgeForTeams.Cmft.workspace_status/3` reads:
  # dev_1 is connected and runs CMFT v2 unless a test makes it an old Monoid.
  defmodule FakeDeviceRegistry do
    @moduledoc false

    def get_device(_tenant_id, _group_id, "dev_1") do
      cmft_v2 = SystemsRuntime.get_env(:bridge_for_teams_core, :stillfail_test_cmft_v2, 1)

      {:ok,
       %{
         "status" => "connected",
         "connector_run_id" => "run_1",
         "display_name" => "Monoid",
         "meta" => %{
           "device_kind" => "stillfail",
           "capabilities" => %{"cmft_v2" => cmft_v2, "session_scoped_mcp" => cmft_v2}
         }
       }}
    end

    def get_device(_tenant_id, _group_id, _device_id), do: {:error, :not_found}
  end

  setup %{conn: conn} do
    :ok = SystemsClock.manual(epoch: @now)
    on_exit(&SystemsClock.reset/0)

    %{conn: conn, user: user, org: org} = register_and_log_in_user(%{conn: conn})
    {:ok, project} = Projects.create_project(org.id, %{"name" => "Ops", "slug" => "ops"})
    drain_all()

    with_client(FakeStillfailClient)
    SystemsRuntime.put_env(:bridge_for_teams_core, :cmft_device_registry, FakeDeviceRegistry)

    on_exit(fn ->
      SystemsRuntime.delete_env(:bridge_for_teams_core, :stillfail_page_test_tasks)
      SystemsRuntime.delete_env(:bridge_for_teams_core, :cmft_device_registry)
      SystemsRuntime.delete_env(:bridge_for_teams_core, :stillfail_test_cmft_v2)
      SystemsRuntime.delete_env(:bridge_for_teams_core, :stillfail_page_test_stations)
      SystemsRuntime.delete_env(:bridge_for_teams_core, :stillfail_page_test_tenant_owned)
      SystemsRuntime.delete_env(:bridge_for_teams_core, :stillfail_page_test_link_result)
      SystemsRuntime.delete_env(:bridge_for_teams_core, :stillfail_page_test_attach_result)
    end)

    %{conn: conn, user: user, org: org, project: project}
  end

  test "returns tasks sorted by priority, filtered by https URL and 24h active window, and capped at 50",
       %{conn: conn, org: org, project: project} do
    now_ms = DateTime.to_unix(@now, :millisecond)

    rows = [
      # Active running task within 24h (rank 4)
      %{
        station_id: "st_1",
        device_id: "dev_1",
        thread: "c-running",
        title: "Running build",
        url: "https://still.fail/c/c-running",
        status: "running",
        attention: nil,
        note: "Compiling",
        labels: [],
        waits_for: [],
        created_by: "alice@example.test",
        last_activity_at: now_ms - 60_000
      },
      # Stale active task >24h ago with no attention -> excluded
      %{
        station_id: "st_1",
        device_id: "dev_1",
        thread: "c-stale-running",
        title: "Old running",
        url: "https://still.fail/c/c-stale-running",
        status: "running",
        attention: nil,
        labels: [],
        waits_for: [],
        created_by: "alice@example.test",
        last_activity_at: now_ms - 25 * 3_600_000
      },
      # Invalid URL -> excluded
      %{
        station_id: "st_1",
        device_id: "dev_1",
        thread: "c-http",
        title: "Insecure URL",
        url: "http://still.fail/c/c-http",
        status: "needs_review",
        attention: "need",
        labels: ["card:login"],
        waits_for: ["alice@example.test"],
        last_activity_at: now_ms - 10_000
      },
      # Done task (rank 3)
      %{
        station_id: "st_1",
        device_id: "dev_1",
        thread: "c-done",
        title: "Finished deploy",
        url: "https://still.fail/c/c-done",
        status: "done",
        attention: "done",
        note: "Merged",
        labels: [],
        waits_for: ["bob@example.test"],
        created_by: "bob@example.test",
        last_activity_at: now_ms - 5_000
      },
      # Failed task (rank 2)
      %{
        station_id: "st_2",
        device_id: "dev_2",
        thread: "c-failed",
        title: "Failed export",
        url: "https://still.fail/c/c-failed",
        status: "in_progress",
        attention: "failed",
        note: "429 rate limit",
        labels: [],
        waits_for: ["wu@example.test"],
        created_by: "wu@example.test",
        last_activity_at: now_ms - 20_000
      },
      # Ordinary need task (rank 1)
      %{
        station_id: "st_1",
        device_id: "dev_1",
        thread: "c-need",
        title: "Pick target",
        url: "https://still.fail/c/c-need",
        status: "needs_review",
        attention: "need",
        note: "Staging or Prod",
        labels: ["card:options"],
        waits_for: ["alice@example.test"],
        created_by: "alice@example.test",
        last_activity_at: now_ms - 30_000
      },
      # Legacy station without attention field but status needs_review (rank 1)
      %{
        station_id: "st_1",
        device_id: "dev_1",
        thread: "c-legacy-review",
        title: "Legacy review",
        url: "https://still.fail/c/c-legacy-review",
        status: "needs_review",
        attention: nil,
        note: nil,
        labels: [],
        waits_for: [],
        created_by: "legacy@example.test",
        last_activity_at: now_ms - 40_000
      },
      # System auth card need (rank 0)
      %{
        station_id: "st_1",
        device_id: "dev_1",
        thread: "c-login",
        title: "Login required",
        url: "https://still.fail/c/c-login",
        status: "needs_review",
        attention: "need",
        note: "gh auth login",
        labels: ["card:login"],
        waits_for: ["lin@example.test"],
        created_by: "lin@example.test",
        last_activity_at: now_ms - 120_000
      }
    ]

    SystemsRuntime.put_env(:bridge_for_teams_core, :stillfail_page_test_tasks, {:ok, rows})

    data = conn |> get(swarm_path(org, project, "/stillfail")) |> json_response(200) |> data()
    tasks = data["tasks"]

    assert Enum.map(tasks, & &1["id"]) == [
             "st_1:c-login",
             "st_1:c-need",
             "st_1:c-legacy-review",
             "st_2:c-failed",
             "st_1:c-done",
             "st_1:c-running"
           ]

    [login_task | _] = tasks

    assert login_task == %{
             "id" => "st_1:c-login",
             "station_id" => "st_1",
             "device_id" => "dev_1",
             "title" => "Login required",
             "url" => "https://still.fail/c/c-login",
             "status" => "needs_review",
             "attention" => "need",
             "note" => "gh auth login",
             "card_kind" => "login",
             "waits_for" => ["lin@example.test"],
             "created_by" => "lin@example.test",
             "last_activity_at" => now_ms - 120_000
           }

    # Filtering by device_id returns only that station's tasks.
    filtered =
      conn
      |> get(swarm_path(org, project, "/stillfail?device_id=dev_2"))
      |> json_response(200)
      |> data()

    assert Enum.map(filtered["tasks"], & &1["id"]) == ["st_2:c-failed"]

    # Cap at 50 tasks.
    many_rows =
      for i <- 1..60 do
        %{
          station_id: "st_1",
          device_id: "dev_1",
          thread: "c-done-#{i}",
          title: "Done #{i}",
          url: "https://still.fail/c/c-done-#{i}",
          status: "done",
          attention: "done",
          labels: [],
          waits_for: [],
          last_activity_at: now_ms - i * 1_000
        }
      end

    SystemsRuntime.put_env(:bridge_for_teams_core, :stillfail_page_test_tasks, {:ok, many_rows})

    capped = conn |> get(swarm_path(org, project, "/stillfail")) |> json_response(200) |> data()
    assert length(capped["tasks"]) == 50
    assert hd(capped["tasks"])["id"] == "st_1:c-done-1"
  end

  test "degrades tasks to empty list without failing the page when Salix task index is unsupported or unavailable",
       %{conn: conn, org: org, project: project} do
    for error <- [{:error, :unsupported}, {:error, :unavailable}] do
      SystemsRuntime.put_env(:bridge_for_teams_core, :stillfail_page_test_tasks, error)

      data = conn |> get(swarm_path(org, project, "/stillfail")) |> json_response(200) |> data()
      assert data["tasks"] == []
      assert length(data["stations"]) == 2
    end
  end

  describe "Monoid takeover" do
    # A swarm connects one Monoid workspace: its station dev_1.
    setup do
      stations(connected: true)
    end

    test "an admin hands the Router to the swarm's Monoid station and takes it back",
         %{conn: conn, org: org, project: project} do
      assert %{"enabled" => false, "device_id" => nil, "station_ready" => true} =
               page(conn, org, project)["takeover"]

      on = conn |> set_takeover(org, project, true, "dev_1") |> json_response(200) |> data()
      assert on["takeover"] == %{"enabled" => true, "device_id" => "dev_1", "ready" => true}

      assert {:ok, %{"execution_mode" => "cmft", "cmft_workspace" => %{"mode" => "full"}}} =
               Cmft.get_project_status(project.id)

      assert %{"enabled" => true, "device_id" => "dev_1"} = page(conn, org, project)["takeover"]

      off = conn |> set_takeover(org, project, false) |> json_response(200) |> data()
      assert off["takeover"] == %{"enabled" => false, "device_id" => nil, "ready" => false}

      assert {:ok, %{"execution_mode" => "cloud", "cmft_workspace" => nil}} =
               Cmft.get_project_status(project.id)

      assert [_off, _on] =
               Observability.list_audit_logs(org.id,
                 action: "project.monoid_takeover_changed",
                 result: "ok"
               )
    end

    test "a station that cannot answer never takes over",
         %{conn: conn, org: org, project: project} do
      # Connected on a Monoid without CMFT v2.
      SystemsRuntime.put_env(:bridge_for_teams_core, :stillfail_test_cmft_v2, 0)
      assert %{"station_ready" => false} = page(conn, org, project)["takeover"]
      refused(conn, org, project, "dev_1", 409, "monoid_not_ready")

      SystemsRuntime.delete_env(:bridge_for_teams_core, :stillfail_test_cmft_v2)
      stations(connected: false)
      refused(conn, org, project, "dev_1", 409, "monoid_not_ready")
      refused(conn, org, project, "dev_9", 404, "not_found")

      assert {:ok, %{"execution_mode" => "cloud", "cmft_workspace" => nil}} =
               Cmft.get_project_status(project.id)
    end

    test "a swarm still holding several stations from before takes over once one is left",
         %{conn: conn, org: org, project: project} do
      SystemsRuntime.delete_env(:bridge_for_teams_core, :stillfail_page_test_stations)
      assert length(page(conn, org, project)["stations"]) == 2
      refused(conn, org, project, "dev_1", 409, "too_many_stillfail_stations")

      assert {:ok, %{"execution_mode" => "cloud", "cmft_workspace" => nil}} =
               Cmft.get_project_status(project.id)

      conn |> delete(swarm_path(org, project, "/stillfail/stations/dev_2")) |> json_response(200)
      stations(connected: true)
      conn |> set_takeover(org, project, true, "dev_1") |> json_response(200)
    end

    test "a swarm member cannot change the takeover", %{org: org, project: project} do
      member = user_fixture()
      {:ok, _} = Memberships.put_org_member(org.id, member.id, "member")
      {:ok, _} = Memberships.put_project_member(project.id, member.id, "user")
      member_conn = log_in_user(build_conn(), member)

      assert %{"error" => %{"code" => "forbidden"}} =
               member_conn |> set_takeover(org, project, true, "dev_1") |> json_response(403)

      assert [audit] =
               Observability.list_audit_logs(org.id,
                 action: "project.monoid_takeover_changed",
                 result: "denied"
               )

      assert audit.actor_user_id == member.id
      assert {:ok, %{"execution_mode" => "cloud"}} = Cmft.get_project_status(project.id)
    end

    test "disconnecting the station that took over returns the Router to the cloud",
         %{conn: conn, org: org, project: project} do
      conn |> set_takeover(org, project, true, "dev_1") |> json_response(200)
      assert {:ok, %{"execution_mode" => "cmft"}} = Cmft.get_project_status(project.id)

      conn |> delete(swarm_path(org, project, "/stillfail/stations/dev_1")) |> json_response(200)

      assert {:ok, %{"execution_mode" => "cloud", "cmft_workspace" => nil}} =
               Cmft.get_project_status(project.id)
    end

    test "refuses takeover when the bound Monoid station is shared",
         %{conn: conn, org: org, project: project} do
      SystemsRuntime.put_env(
        :bridge_for_teams_core,
        :stillfail_page_test_stations,
        {:ok,
         [
           FakeStillfailClient.station("dev_1", "Shared Monoid", true)
           |> Map.put("shared", true)
           |> Map.put("source_group_id", "grp1_source")
         ]}
      )

      assert %{"station_ready" => false} = page(conn, org, project)["takeover"]
      refused(conn, org, project, "dev_1", 409, "shared_stillfail_station")
      assert {:ok, %{"execution_mode" => "cloud"}} = Cmft.get_project_status(project.id)
    end
  end

  describe "SPA route /orgs/:org/projects/:id/stillfail" do
    test "serves the SPA shell instead of 404", %{conn: conn, org: org, project: project} do
      conn = get(conn, "/orgs/#{org.slug}/projects/#{project.id}/stillfail")
      refute conn.status == 404
      assert conn.status in [200, 302]
    end
  end

  describe "organization-level Monoid workspace reuse" do
    test "POST /stillfail/reuse links an owned org station, records audit, and enforces permissions and boundaries",
         %{conn: conn, org: org, project: target} do
      {:ok, source} =
        Projects.create_project(org.id, %{"name" => "Platform", "slug" => "platform"})

      {:ok, archived_src} = Projects.create_project(org.id, %{"name" => "Old", "slug" => "old"})
      {:ok, _} = Projects.archive_project(archived_src)

      %{org: other_org} = register_and_log_in_user(%{conn: build_conn()})

      {:ok, other_project} =
        Projects.create_project(other_org.id, %{"name" => "Other", "slug" => "other"})

      # Happy path: org owner links Platform's owned station to Ops.
      resp =
        conn
        |> post(swarm_path(org, target, "/stillfail/reuse"), %{
          "source_project_id" => source.id,
          "device_id" => "dev_plat"
        })
        |> json_response(200)
        |> data()

      assert resp["station"]["id"] == "dev_plat"
      assert resp["station"]["shared"] == true
      assert resp["station"]["source_project"] == %{"id" => source.id, "name" => source.name}

      assert [audit] =
               Observability.list_audit_logs(org.id,
                 action: "project.stillfail_station_reused",
                 result: "ok"
               )

      assert audit.resource_id == target.id
      assert audit.metadata["source_project_id"] == source.id
      assert audit.metadata["device_id"] == "dev_plat"
      assert audit.metadata["workspace_id"] == "ws_dev_plat"

      # Cross-org source -> 404.
      assert %{"error" => %{"code" => "not_found"}} =
               conn
               |> post(swarm_path(org, target, "/stillfail/reuse"), %{
                 "source_project_id" => other_project.id,
                 "device_id" => "dev_other"
               })
               |> json_response(404)

      # Archived source -> 409.
      assert %{"error" => %{"code" => "project_archived"}} =
               conn
               |> post(swarm_path(org, target, "/stillfail/reuse"), %{
                 "source_project_id" => archived_src.id,
                 "device_id" => "dev_arch"
               })
               |> json_response(409)

      # Self-reuse -> 422.
      assert %{"error" => %{"code" => "same_project"}} =
               conn
               |> post(swarm_path(org, target, "/stillfail/reuse"), %{
                 "source_project_id" => target.id,
                 "device_id" => "dev_self"
               })
               |> json_response(422)

      # Chained reuse (Salix reports :source_not_owned) -> 409.
      SystemsRuntime.put_env(
        :bridge_for_teams_core,
        :stillfail_page_test_link_result,
        {:error, :source_not_owned}
      )

      assert %{"error" => %{"code" => "source_not_owned"}} =
               conn
               |> post(swarm_path(org, target, "/stillfail/reuse"), %{
                 "source_project_id" => source.id,
                 "device_id" => "dev_plat"
               })
               |> json_response(409)

      # Workspace already connected in target swarm -> 409 workspace_already_connected.
      SystemsRuntime.put_env(
        :bridge_for_teams_core,
        :stillfail_page_test_link_result,
        {:error, {:workspace_held, "dev_existing"}}
      )

      assert %{"error" => %{"code" => "workspace_already_connected"}} =
               conn
               |> post(swarm_path(org, target, "/stillfail/reuse"), %{
                 "source_project_id" => source.id,
                 "device_id" => "dev_plat"
               })
               |> json_response(409)

      SystemsRuntime.delete_env(:bridge_for_teams_core, :stillfail_page_test_link_result)

      # Target admin who is NOT org admin and NOT source project admin -> 403.
      target_admin = user_fixture()
      {:ok, _} = Memberships.put_org_member(org.id, target_admin.id, "member")
      {:ok, _} = Memberships.put_project_member(target.id, target_admin.id, "admin")
      {:ok, _} = Memberships.put_project_member(source.id, target_admin.id, "user")
      target_admin_conn = log_in_user(build_conn(), target_admin)

      assert %{"error" => %{"code" => "forbidden"}} =
               target_admin_conn
               |> post(swarm_path(org, target, "/stillfail/reuse"), %{
                 "source_project_id" => source.id,
                 "device_id" => "dev_plat"
               })
               |> json_response(403)

      # Granting source project admin allows reuse.
      {:ok, _} = Memberships.put_project_member(source.id, target_admin.id, "admin")

      assert %{"station" => %{"shared" => true}} =
               target_admin_conn
               |> post(swarm_path(org, target, "/stillfail/reuse"), %{
                 "source_project_id" => source.id,
                 "device_id" => "dev_plat"
               })
               |> json_response(200)
               |> data()
    end

    test "GET /stillfail and GET /connections filter available_org_stations by permission and expose monoid summary",
         %{conn: conn, org: org, project: target} do
      {:ok, src_a} = Projects.create_project(org.id, %{"name" => "Alpha", "slug" => "alpha"})
      {:ok, src_b} = Projects.create_project(org.id, %{"name" => "Beta", "slug" => "beta"})

      SystemsRuntime.put_env(
        :bridge_for_teams_core,
        :stillfail_page_test_tenant_owned,
        {:ok,
         [
           %{
             "group_id" => src_a.salix_group_id,
             "device_id" => "dev_a",
             "workspace_id" => "ws_a",
             "workspace_name" => "Alpha WS",
             "station_name" => "Alpha Mac",
             "connected" => true
           },
           %{
             "group_id" => src_b.salix_group_id,
             "device_id" => "dev_b",
             "workspace_id" => "ws_b",
             "workspace_name" => "Beta WS",
             "station_name" => "Beta Mac",
             "connected" => false
           }
         ]}
      )

      # When target has no bound stations, org owner sees both Alpha and Beta,
      # and partial admin (only admin of src_a) sees only Alpha.
      SystemsRuntime.put_env(:bridge_for_teams_core, :stillfail_page_test_stations, {:ok, []})
      empty_owner_page = page(conn, org, target)

      assert Enum.map(empty_owner_page["available_org_stations"], & &1["device_id"]) == [
               "dev_a",
               "dev_b"
             ]

      partial_admin = user_fixture()
      {:ok, _} = Memberships.put_org_member(org.id, partial_admin.id, "member")
      {:ok, _} = Memberships.put_project_member(target.id, partial_admin.id, "admin")
      {:ok, _} = Memberships.put_project_member(src_a.id, partial_admin.id, "admin")
      {:ok, _} = Memberships.put_project_member(src_b.id, partial_admin.id, "user")
      partial_conn = log_in_user(build_conn(), partial_admin)

      partial_page = page(partial_conn, org, target)
      assert Enum.map(partial_page["available_org_stations"], & &1["device_id"]) == ["dev_a"]

      # When target already binds dev_a as a shared station, dev_a is excluded from available_org_stations.
      SystemsRuntime.put_env(
        :bridge_for_teams_core,
        :stillfail_page_test_stations,
        {:ok,
         [
           FakeStillfailClient.station("dev_a", "Alpha Monoid", true)
           |> Map.put("shared", true)
           |> Map.put("source_group_id", src_a.salix_group_id)
         ]}
      )

      owner_page = page(conn, org, target)
      assert [decorated] = owner_page["stations"]
      assert decorated["shared"] == true
      assert decorated["source_project"] == %{"id" => src_a.id, "name" => "Alpha"}
      assert Enum.map(owner_page["available_org_stations"], & &1["device_id"]) == ["dev_b"]

      # GET /connections exposes the same monoid summary with bound dev_a excluded.
      connections_data =
        conn |> get(swarm_path(org, target, "/connections")) |> json_response(200) |> data()

      assert connections_data["monoid"]["status"] == "ready"
      assert connections_data["monoid"]["max"] == 1
      assert length(connections_data["monoid"]["stations"]) == 1

      assert Enum.map(connections_data["monoid"]["available_org_stations"], & &1["device_id"]) ==
               ["dev_b"]

      # Non-admin member always gets empty available_org_stations.
      member = user_fixture()
      {:ok, _} = Memberships.put_org_member(org.id, member.id, "member")
      {:ok, _} = Memberships.put_project_member(target.id, member.id, "user")
      member_conn = log_in_user(build_conn(), member)

      member_page = page(member_conn, org, target)
      assert member_page["available_org_stations"] == []
    end

    test "an org admin derives nothing from the org role alone under strict governance",
         %{conn: conn, user: owner, org: org, project: target} do
      {:ok, src_a} = Projects.create_project(org.id, %{"name" => "Alpha", "slug" => "alpha"})

      SystemsRuntime.put_env(
        :bridge_for_teams_core,
        :stillfail_page_test_tenant_owned,
        {:ok,
         [
           %{
             "group_id" => src_a.salix_group_id,
             "device_id" => "dev_a",
             "workspace_id" => "ws_a",
             "workspace_name" => "Alpha WS",
             "station_name" => "Alpha Mac",
             "connected" => true
           }
         ]}
      )

      SystemsRuntime.put_env(:bridge_for_teams_core, :stillfail_page_test_stations, {:ok, []})

      org_admin = user_fixture()
      {:ok, _} = Memberships.put_org_member(org.id, org_admin.id, "admin")
      # An explicit grant on the target Swarm, which survives the switch: the
      # refusal below is about the source Swarm, not the target.
      {:ok, _} = Memberships.put_project_member(target.id, org_admin.id, "admin")
      admin_conn = log_in_user(build_conn(), org_admin)

      # Without the switch the org admin still derives admin on Alpha.
      assert Enum.map(page(admin_conn, org, target)["available_org_stations"], & &1["device_id"]) ==
               ["dev_a"]

      # Under strict governance the derived role is gone: neither enumerated
      # nor reusable, while the owner keeps both.
      {:ok, _} = SwarmGovernance.set(org, true, actor_user_id: owner.id)

      assert page(admin_conn, org, target)["available_org_stations"] == []

      assert %{"error" => %{"code" => "forbidden"}} =
               admin_conn
               |> post(swarm_path(org, target, "/stillfail/reuse"), %{
                 "source_project_id" => src_a.id,
                 "device_id" => "dev_a"
               })
               |> json_response(403)

      assert Enum.map(page(conn, org, target)["available_org_stations"], & &1["device_id"]) == [
               "dev_a"
             ]

      resp =
        conn
        |> post(swarm_path(org, target, "/stillfail/reuse"), %{
          "source_project_id" => src_a.id,
          "device_id" => "dev_a"
        })
        |> json_response(200)

      assert resp["data"]["station"]["id"] == "dev_a"
    end
  end

  describe "POST /stillfail/attach" do
    @valid_hash String.duplicate("a", 64)

    test "registers token_hash for swarm admins and records an audit event", %{
      conn: conn,
      org: org,
      project: project
    } do
      parent = self()

      SystemsRuntime.put_env(
        :bridge_for_teams_core,
        :stillfail_page_test_attach_result,
        fn tenant_id, group_id, token_hash, replace_device_id ->
          send(parent, {:attach_called, tenant_id, group_id, token_hash, replace_device_id})
          {:ok, %{"server" => "wss://salix.example.test", "device_id" => "dev_attached_1"}}
        end
      )

      resp =
        conn
        |> post(swarm_path(org, project, "/stillfail/attach"), %{"token_hash" => @valid_hash})
        |> json_response(200)

      assert resp["ok"] == true

      assert resp["data"] == %{
               "server" => "wss://salix.example.test",
               "device_id" => "dev_attached_1"
             }

      assert_received {:attach_called, tenant_id, group_id, @valid_hash, nil}
      assert tenant_id == org.salix_tenant_id
      assert group_id == project.salix_group_id

      # Passing replace_device_id forwards it to Salix; non-string fails with 422.
      assert %{"device_id" => "dev_attached_1"} =
               conn
               |> post(swarm_path(org, project, "/stillfail/attach"), %{
                 "token_hash" => @valid_hash,
                 "replace_device_id" => "dev_wait_1"
               })
               |> json_response(200)
               |> data()

      assert_received {:attach_called, ^tenant_id, ^group_id, @valid_hash, "dev_wait_1"}

      assert %{"error" => %{"code" => "invalid_replace_device_id"}} =
               conn
               |> post(swarm_path(org, project, "/stillfail/attach"), %{
                 "token_hash" => @valid_hash,
                 "replace_device_id" => 123
               })
               |> json_response(422)

      assert [audit1, audit2] =
               Observability.list_audit_logs(org.id,
                 action: "project.stillfail_station_attached",
                 result: "ok"
               )

      assert audit1.resource_id == project.id
      assert audit1.metadata["device_id"] == "dev_attached_1"
      assert audit2.resource_id == project.id
      assert audit2.metadata["device_id"] == "dev_attached_1"
    end

    test "rejects invalid token_hash with 422 invalid_token_hash", %{
      conn: conn,
      org: org,
      project: project
    } do
      for bad <- [nil, "", "abc", String.duplicate("A", 64), String.duplicate("g", 64)] do
        body = if is_nil(bad), do: %{}, else: %{"token_hash" => bad}

        assert %{"error" => %{"code" => "invalid_token_hash"}} =
                 conn
                 |> post(swarm_path(org, project, "/stillfail/attach"), body)
                 |> json_response(422)
      end
    end

    test "rejects non-admin members with 403 forbidden", %{
      org: org,
      project: project
    } do
      %{conn: member_conn, user: member} =
        register_and_log_in_user(%{conn: Phoenix.ConnTest.build_conn()})

      {:ok, _} = Memberships.put_org_member(org.id, member.id, "member")
      {:ok, _} = Memberships.put_project_member(project.id, member.id, "user")

      assert %{"error" => %{"code" => "forbidden"}} =
               member_conn
               |> post(swarm_path(org, project, "/stillfail/attach"), %{
                 "token_hash" => @valid_hash
               })
               |> json_response(403)
    end

    test "maps :too_many_stillfail_stations to 409 already_connected", %{
      conn: conn,
      org: org,
      project: project
    } do
      SystemsRuntime.put_env(
        :bridge_for_teams_core,
        :stillfail_page_test_attach_result,
        {:error, :too_many_stillfail_stations}
      )

      assert %{"error" => %{"code" => "already_connected"}} =
               conn
               |> post(swarm_path(org, project, "/stillfail/attach"), %{
                 "token_hash" => @valid_hash
               })
               |> json_response(409)
    end

    test "rejects trailing newline in token_hash and does not leak raw errors on 503", %{
      conn: conn,
      org: org,
      project: project
    } do
      assert %{"error" => %{"code" => "invalid_token_hash"}} =
               conn
               |> post(swarm_path(org, project, "/stillfail/attach"), %{
                 "token_hash" => @valid_hash <> "\n"
               })
               |> json_response(422)

      SystemsRuntime.put_env(
        :bridge_for_teams_core,
        :stillfail_page_test_attach_result,
        {:error, {:internal_secret, "do_not_leak"}}
      )

      resp =
        conn
        |> post(swarm_path(org, project, "/stillfail/attach"), %{
          "token_hash" => @valid_hash
        })
        |> json_response(503)

      assert %{"error" => %{"code" => "unavailable", "message" => msg}} = resp
      refute msg =~ "do_not_leak"
    end

    test "POST /stillfail/line returns line and device_id", %{
      conn: conn,
      org: org,
      project: project
    } do
      assert %{"line" => "comma wss://salix.example.test tok_1", "device_id" => "dev_line_1"} =
               conn
               |> post(swarm_path(org, project, "/stillfail/line"), %{})
               |> json_response(200)
               |> data()
    end

    test "DELETE /stillfail/stations/:device_id/pending cancels pending and refuses connected without releasing takeover",
         %{
           conn: conn,
           org: org,
           project: project
         } do
      stations(connected: true)

      assert %{"takeover" => %{"enabled" => true}} =
               conn |> set_takeover(org, project, true, "dev_1") |> json_response(200) |> data()

      # Dedicated pending cancel route returns 200 when pending cancel succeeds.
      SystemsRuntime.put_env(
        :bridge_for_teams_core,
        :stillfail_page_test_cancel_pending_result,
        {:ok, :removed}
      )

      assert %{"notice" => _} =
               conn
               |> delete(swarm_path(org, project, "/stillfail/stations/dev_pending/pending"))
               |> json_response(200)
               |> data()

      # When already connected, returns 409 already_connected and preserves active takeover.
      SystemsRuntime.put_env(
        :bridge_for_teams_core,
        :stillfail_page_test_cancel_pending_result,
        {:error, :already_connected}
      )

      assert %{"error" => %{"code" => "already_connected"}} =
               conn
               |> delete(swarm_path(org, project, "/stillfail/stations/dev_1/pending"))
               |> json_response(409)

      assert %{"takeover" => %{"enabled" => true, "device_id" => "dev_1"}} =
               page(conn, org, project)

      # Formal DELETE /stillfail/stations/:device_id still disconnects and releases takeover.
      assert %{"notice" => _} =
               conn
               |> delete(swarm_path(org, project, "/stillfail/stations/dev_1"))
               |> json_response(200)
               |> data()

      assert %{"takeover" => %{"enabled" => false}} = page(conn, org, project)
    end
  end

  defp stations(connected: connected) do
    SystemsRuntime.put_env(
      :bridge_for_teams_core,
      :stillfail_page_test_stations,
      {:ok, [FakeStillfailClient.station("dev_1", "Hypershell · Tokyo", connected)]}
    )
  end

  defp set_takeover(conn, org, project, enabled, device \\ nil) do
    body =
      if device, do: %{"enabled" => enabled, "device_id" => device}, else: %{"enabled" => enabled}

    put(conn, swarm_path(org, project, "/stillfail/takeover"), body)
  end

  defp refused(conn, org, project, device, status, code) do
    assert %{"error" => %{"code" => ^code}} =
             conn |> set_takeover(org, project, true, device) |> json_response(status)
  end

  defp page(conn, org, project),
    do: conn |> get(swarm_path(org, project, "/stillfail")) |> json_response(200) |> data()

  defp swarm_path(org, project, suffix),
    do: "/dashboard/api/v1/orgs/#{org.slug}/projects/#{project.id}#{suffix}"

  defp data(%{"ok" => true, "data" => payload}), do: payload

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
