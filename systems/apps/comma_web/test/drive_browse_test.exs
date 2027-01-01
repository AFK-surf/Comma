defmodule CommaWeb.DriveBrowseTest do
  use Comma.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  @moduletag :capture_log

  @admin_token "test-token"
  @opts CommaWeb.Router.init([])

  # A Drive with one listing per directory, the way `browse/ls` answers.
  defmodule FakeDrive do
    def start(dirs, files),
      do: Agent.start_link(fn -> %{dirs: dirs, files: files, lists: 0} end, name: __MODULE__)

    def lists, do: Agent.get(__MODULE__, & &1.lists)

    def list(_group, path) do
      Agent.get_and_update(__MODULE__, fn state ->
        {Map.fetch(state.dirs, path), %{state | lists: state.lists + 1}}
      end)
      |> case do
        {:ok, {:error, _reason} = error} -> error
        {:ok, entries} -> {:ok, entries}
        :error -> {:error, :not_found}
      end
    end

    def stream(_group, "Comma"), do: {:error, {:invalid, {:bad_request, "is-directory"}}}

    def stream(_group, path) do
      case Agent.get(__MODULE__, &Map.fetch(&1.files, path)) do
        {:ok, body} ->
          {:ok, [binary_part(body, 0, 3), binary_part(body, 3, byte_size(body) - 3)],
           byte_size(body)}

        :error ->
          {:error, :not_found}
      end
    end
  end

  setup do
    unless Process.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)

    if Process.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    # The request runs in Bandit/Plug processes of this test: the bindings are shared.
    :ok = SystemsRuntime.Test.shared()
    :ok = SystemsRuntime.Test.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    :ok = SystemsRuntime.Test.put_env(:comma_web, :api_token, @admin_token)
    :ok = SystemsRuntime.Test.put_env(:comma_core, :salix_client, CommaWeb.SalixClient)
    :ok = SystemsRuntime.Test.put_env(:salix_agent, :drive_mod, FakeDrive)

    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner) end)

    :ok
  end

  test "the owner reads the hosted tree and a file's bytes" do
    {:ok, _} =
      FakeDrive.start(
        %{
          "" => [
            entry("Comma", "dir"),
            entry("notes.md", "file", 5),
            entry("gone.txt", "tombstone")
          ],
          "Comma" => [entry("Comma/Notebook.md", "file", 11)]
        },
        %{"Comma/Notebook.md" => "# Notebook\n"}
      )

    %{workspace: workspace, session: session} = fixture("drive-owner@example.com")
    group_id = workspace["default_group_id"]

    tree = get(session["token"], "/v1/comma/groups/#{group_id}/drive/tree") |> json(200)

    assert tree["truncated"] == false

    assert Enum.map(tree["entries"], &{&1["path"], &1["kind"]}) == [
             {"Comma", "dir"},
             {"notes.md", "file"},
             {"Comma/Notebook.md", "file"}
           ]

    assert %{"name" => "Notebook.md", "size" => 11, "modified_at" => 1_790_000_000} =
             Enum.find(tree["entries"], &(&1["path"] == "Comma/Notebook.md"))

    file = get(session["token"], drive_file(group_id, "Comma/Notebook.md"))
    assert file.status == 200
    assert file.resp_body == "# Notebook\n"
    assert get_resp_header(file, "cache-control") == ["private, no-store"]
    assert get_resp_header(file, "x-content-type-options") == ["nosniff"]

    assert get(session["token"], drive_file(group_id, "missing.md")) |> json(404)

    # A path the control plane refuses (a directory) is the caller's mistake.
    assert %{"error" => "invalid_drive_path"} =
             get(session["token"], drive_file(group_id, "Comma")) |> json(400)

    # Personal Workspace hosted Drive remains read-only over HTTP.
    assert conn(:put, drive_file(group_id, "notes.md"), "blocked")
           |> put_req_header("authorization", "Bearer #{session["token"]}")
           |> put_req_header("content-type", "application/octet-stream")
           |> call()
           |> json(403)

    assert conn(:delete, drive_file(group_id, "notes.md"))
           |> put_req_header("authorization", "Bearer #{session["token"]}")
           |> call()
           |> json(403)
  end

  test "a tree past its budget says it is truncated instead of listing on" do
    # 100 folders side by side: the walk stops at its listing budget.
    folders = for index <- 1..100, do: "f#{String.pad_leading("#{index}", 3, "0")}"
    dirs = Map.new(folders, &{&1, []}) |> Map.put("", Enum.map(folders, &entry(&1, "dir")))

    {:ok, _} = FakeDrive.start(dirs, %{})
    %{workspace: workspace, session: session} = fixture("drive-deep@example.com")

    tree =
      get(session["token"], "/v1/comma/groups/#{workspace["default_group_id"]}/drive/tree")
      |> json(200)

    assert tree["truncated"] == true
    assert FakeDrive.lists() == 64
  end

  test "a global upstream error in a subdirectory halts the walk immediately" do
    folders = for index <- 1..20, do: "f#{String.pad_leading("#{index}", 2, "0")}"
    %{workspace: workspace, session: session} = fixture("drive-halt@example.com")

    for err <- [{:retryable, :timeout}, {:retryable, :walk_timeout}, :no_cloud_attached] do
      dirs =
        Map.new(folders, &{&1, {:error, err}})
        |> Map.put("", Enum.map(folders, &entry(&1, "dir")))

      if pid = Process.whereis(FakeDrive), do: Agent.stop(pid)
      {:ok, _} = FakeDrive.start(dirs, %{})

      tree =
        get(session["token"], "/v1/comma/groups/#{workspace["default_group_id"]}/drive/tree")
        |> json(200)

      assert tree["truncated"] == true

      # Root + first bounded concurrent batch of 8 failing subdirs (9 requests, halting before f09..f20).
      assert FakeDrive.lists() == 9
    end
  end

  test "GET /v1/comma/me/synchronicity/status supports workspace_id and prefers active workspace" do
    prev_sync = SystemsRuntime.get_env(:comma_core, :synchronicity)

    on_exit(fn ->
      case prev_sync do
        nil -> SystemsRuntime.delete_env(:comma_core, :synchronicity)
        value -> SystemsRuntime.put_env(:comma_core, :synchronicity, value)
      end
    end)

    :ok =
      SystemsRuntime.Test.put_env(:comma_core, :synchronicity,
        base_url: "https://sync.example.test",
        provisioning_secret: String.duplicate("s", 32)
      )

    user =
      conn(:post, "/v1/comma/admin/users", %{"email" => "lin@example.com", "name" => "Lin"})
      |> put_req_header("authorization", "Bearer #{@admin_token}")
      |> call()
      |> json(201)

    older_id = "a-wsp-prov-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    active_id = "z-wsp-active-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    {:ok, _} = Comma.Workspaces.create_for_user(user["id"], %{"workspace_id" => older_id})
    {:ok, _} = Comma.Workspaces.create_for_user(user["id"], %{"workspace_id" => active_id})

    import Ecto.Query

    Comma.Repo.update_all(
      from(w in Comma.Data.Workspace, where: w.id == ^older_id),
      set: [
        status: "provisioning",
        sync_network_id: "net-older",
        inserted_at: ~U[2026-01-01 00:00:00.000000Z]
      ]
    )

    Comma.Repo.update_all(
      from(w in Comma.Data.Workspace, where: w.id == ^active_id),
      set: [
        status: "active",
        sync_org_id: "org-active",
        sync_network_id: "net-active",
        inserted_at: ~U[2026-01-02 00:00:00.000000Z]
      ]
    )

    session =
      conn(:post, "/v1/comma/admin/users/#{user["id"]}/sessions", %{})
      |> put_req_header("authorization", "Bearer #{@admin_token}")
      |> call()
      |> json(201)

    # Without workspace_id (or empty string), prefers the active standard workspace over older provisioning one.
    default_status =
      get(session["token"], "/v1/comma/me/synchronicity/status") |> json(200)

    assert default_status["network_id"] == "net-active"
    assert default_status["org_slug"] == nil

    # When a Drive binding exists for the workspace's default group, status includes its org_slug.
    active_ws = Comma.Repo.get!(Comma.Data.Workspace, active_id)

    {:ok, _} =
      Salix.Control.DriveBindings.put(active_ws.salix_group_id, %{
        "base_url" => "https://sync.example.test",
        "org_slug" => "comma-org-active",
        "network" => "net-active",
        "space" => "comma-drive",
        "api_key" => "synch_status_test_key",
        "source" => "comma",
        "enabled" => true
      })

    bound_status =
      get(session["token"], "/v1/comma/me/synchronicity/status") |> json(200)

    assert bound_status["network_id"] == "net-active"
    assert bound_status["org_slug"] == "comma-org-active"
    assert bound_status["agent_access"] == true

    empty_param_status =
      get(session["token"], "/v1/comma/me/synchronicity/status?workspace_id=") |> json(200)

    assert empty_param_status["network_id"] == "net-active"
    assert empty_param_status["org_slug"] == "comma-org-active"

    # With explicit workspace_id, returns that workspace's status.
    explicit_status =
      get(session["token"], "/v1/comma/me/synchronicity/status?workspace_id=#{older_id}")
      |> json(200)

    assert explicit_status["network_id"] == "net-older"

    # Non-string workspace_id query param returns 400 instead of crashing.
    assert get(session["token"], "/v1/comma/me/synchronicity/status?workspace_id[]=a")
           |> json(400)

    # Unknown workspace_id and another user's workspace_id both return 404.
    assert get(session["token"], "/v1/comma/me/synchronicity/status?workspace_id=wsp-missing")
           |> json(404)

    other_user =
      conn(:post, "/v1/comma/admin/users", %{
        "email" => "other-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.com",
        "name" => "Other"
      })
      |> put_req_header("authorization", "Bearer #{@admin_token}")
      |> call()
      |> json(201)

    other_ws_id = "wsp-other-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    {:ok, _} =
      Comma.Workspaces.create_for_user(other_user["id"], %{"workspace_id" => other_ws_id})

    assert get(session["token"], "/v1/comma/me/synchronicity/status?workspace_id=#{other_ws_id}")
           |> json(404)

    # Own team workspace returns 403.
    team_id = "wsp-team-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    {:ok, _} = Comma.Workspaces.create_for_user(user["id"], %{"workspace_id" => team_id})

    Comma.Repo.update_all(
      from(w in Comma.Data.Workspace, where: w.id == ^team_id),
      set: [kind: "team", status: "active", org_id: "org-team-test"]
    )

    assert get(session["token"], "/v1/comma/me/synchronicity/status?workspace_id=#{team_id}")
           |> json(403)

    # When synchronicity is unconfigured, returns 200 unconfigured.
    :ok = SystemsRuntime.Test.put_env(:comma_core, :synchronicity, nil)

    unconfigured =
      get(session["token"], "/v1/comma/me/synchronicity/status") |> json(200)

    assert unconfigured["status"] == "unconfigured"
    assert unconfigured["configured"] == false
  end

  test "only the owner's full session reads, and refusals stay generic" do
    {:ok, _} =
      FakeDrive.start(%{"" => [entry("a.txt", "file", 1)]}, %{"a.txt" => "abcd"})

    %{user: user, workspace: workspace, session: session} = fixture("drive-auth@example.com")
    group_id = workspace["default_group_id"]

    assert conn(:get, "/v1/comma/groups/#{group_id}/drive/tree") |> call() |> Map.get(:status) ==
             401

    %{session: other} = fixture("drive-other@example.com")
    assert get(other["token"], "/v1/comma/groups/#{group_id}/drive/tree") |> json(404)
    assert get(other["token"], drive_file(group_id, "a.txt")) |> json(404)

    restricted =
      conn(:post, "/v1/comma/admin/users/#{user["id"]}/sessions", %{
        "restricted" => true,
        "group_id" => group_id
      })
      |> put_req_header("authorization", "Bearer #{@admin_token}")
      |> call()
      |> json(201)

    assert get(restricted["token"], "/v1/comma/groups/#{group_id}/drive/tree") |> json(403)
    assert get(restricted["token"], drive_file(group_id, "a.txt")) |> json(403)

    for path <- ["", "/a.txt", "a/../b", "a//b", "./a"] do
      assert %{"error" => "invalid_drive_path"} =
               get(session["token"], drive_file(group_id, path)) |> json(400)
    end

    :ok = SystemsRuntime.Test.put_env(:salix_agent, :drive_mod, SalixAgent.Drive.Unconfigured)

    assert %{"error" => "drive_unavailable"} =
             get(session["token"], "/v1/comma/groups/#{group_id}/drive/tree") |> json(409)
  end

  defmodule BarrierDrive do
    def start(test_pid, dirs) do
      Agent.start_link(fn -> %{test_pid: test_pid, dirs: dirs} end, name: __MODULE__)
    end

    def list(_group, path, _opts \\ []) do
      %{test_pid: test_pid, dirs: dirs} = Agent.get(__MODULE__, & &1)

      if String.starts_with?(path, "b") do
        SystemsRuntime.Proc.send(test_pid, {:barrier_entered, path, SystemsRuntime.Proc.self()})

        receive do
          :release -> :ok
        end
      end

      case Map.fetch(dirs, path) do
        {:ok, entries} -> {:ok, entries}
        :error -> {:error, :not_found}
      end
    end
  end

  test "tree walks same-level subdirectories concurrently in bounded batches of 8 while keeping deterministic ascending order" do
    test_pid = SystemsRuntime.Proc.self()
    first_batch = for i <- 1..8, do: "b#{String.pad_leading("#{i}", 2, "0")}"
    second_batch = ["c01", "c02"]
    all_folders = first_batch ++ second_batch

    dirs =
      all_folders
      |> Map.new(fn folder -> {folder, [entry("#{folder}/file.txt", "file", 1)]} end)
      |> Map.put("", Enum.map(all_folders, &entry(&1, "dir")))

    {:ok, _} = BarrierDrive.start(test_pid, dirs)
    on_exit(fn -> if pid = Process.whereis(BarrierDrive), do: Agent.stop(pid) end)

    :ok = SystemsRuntime.Test.put_env(:salix_agent, :drive_mod, BarrierDrive)
    %{workspace: workspace, session: session} = fixture("drive-batch@example.com")
    group_id = workspace["default_group_id"]

    tree_task =
      Task.async(fn ->
        get(session["token"], "/v1/comma/groups/#{group_id}/drive/tree") |> json(200)
      end)

    # All 8 sibling directories in batch 1 must run concurrently before any completes.
    entered =
      for _ <- 1..8, into: %{} do
        receive do
          {:barrier_entered, path, worker} -> {path, worker}
        end
      end

    assert MapSet.new(Map.keys(entered)) == MapSet.new(first_batch)

    # Release in reverse order (b08..b01) and verify output order remains strictly ascending.
    for path <- Enum.reverse(first_batch) do
      SystemsRuntime.Proc.send(Map.fetch!(entered, path), :release)
    end

    tree = Task.await(tree_task, :infinity)
    assert tree["truncated"] == false

    expected_paths =
      all_folders ++ Enum.map(all_folders, &"#{&1}/file.txt")

    assert Enum.map(tree["entries"], & &1["path"]) == expected_paths
  end

  test "tree propagates walk truncation when a single directory hits the 50-page listing cap" do
    %{workspace: workspace, session: session} = fixture("drive-page-cap@example.com")
    group_id = workspace["default_group_id"]

    {:ok, _} =
      Salix.Control.DriveBindings.put(group_id, %{
        "base_url" => "https://sync.example.test",
        "org_slug" => "comma-trunc",
        "network" => "default",
        "space" => "comma-drive",
        "api_key" => "synch_trunc_token",
        "source" => "comma",
        "enabled" => true
      })

    prev_req_opts = SystemsRuntime.get_env(:salix_web, :drive_req_options)

    on_exit(fn ->
      case prev_req_opts do
        nil -> SystemsRuntime.delete_env(:salix_web, :drive_req_options)
        value -> SystemsRuntime.put_env(:salix_web, :drive_req_options, value)
      end

      Salix.Control.DriveBindings.delete(group_id)
    end)

    :ok = SystemsRuntime.Test.put_env(:salix_agent, :drive_mod, Salix.Bindings.AgentDrive)
    SystemsRuntime.put_env(:salix_web, :drive_req_options, plug: {Req.Test, Salix.Drive.Files})

    Req.Test.stub(Salix.Drive.Files, fn conn ->
      params = URI.decode_query(conn.query_string)

      case conn.request_path do
        "/api/orgs/comma-trunc/networks/default/browse" ->
          Req.Test.json(conn, %{
            "enabled" => true,
            "devices" => [
              %{
                "device" => "cloud-1",
                "origin" => "cloud-1@default.comma-trunc.sync.test",
                "spaces" => ["comma-drive"]
              }
            ],
            "writes" => %{"enabled" => true, "attached" => true, "device" => "cloud-1"}
          })

        "/api/orgs/comma-trunc/networks/default/browse/ls" ->
          page =
            case params["cursor"] do
              nil -> 1
              "" -> 1
              "p" <> rest -> String.to_integer(rest)
            end

          Req.Test.json(conn, %{
            "entries" => [
              %{
                "name" => "f#{page}.txt",
                "path" => "f#{page}.txt",
                "kind" => "file",
                "size" => page,
                "mtime_ns" => 1_790_000_000_000_000_000,
                "versions" => 1,
                "origin" => "cloud-1@default.comma-trunc.sync.test",
                "root" => "r#{page}",
                "all" => []
              }
            ],
            "cursor" => "p#{page + 1}"
          })
      end
    end)

    tree = get(session["token"], "/v1/comma/groups/#{group_id}/drive/tree") |> json(200)
    assert tree["truncated"] == true
    assert length(tree["entries"]) == 50
  end

  defmodule EnrollErrorClient do
    @behaviour Comma.Synchronicity.Client

    @impl true
    def provision_workspace(_workspace_id, _name, _owner), do: {:error, {:retryable, :unused}}

    @impl true
    def enroll_device(_workspace_id, nk, _label, _owner) do
      case nk do
        "nk-org-conflict" -> {:error, {:invalid, {:conflict, "device_org_conflict"}}}
        "nk-dev-conflict" -> {:error, {:invalid, {:conflict, "device_conflict"}}}
        "nk-stale" -> {:error, :not_provisioned}
      end
    end

    @impl true
    def mint_api_key(_workspace_id, _owner, _name), do: {:error, {:retryable, :unused}}

    @impl true
    def revoke_api_key(_workspace_id, _key_id), do: {:error, {:retryable, :unused}}
  end

  test "PUT /v1/comma/me/synchronicity/devices/current distinguishes device_org_conflict, device_conflict, and stale not_provisioned" do
    prev_sync = SystemsRuntime.get_env(:comma_core, :synchronicity)
    prev_client = SystemsRuntime.get_env(:comma_core, :synchronicity_client)

    on_exit(fn ->
      case prev_sync do
        nil -> SystemsRuntime.delete_env(:comma_core, :synchronicity)
        value -> SystemsRuntime.put_env(:comma_core, :synchronicity, value)
      end

      case prev_client do
        nil -> SystemsRuntime.delete_env(:comma_core, :synchronicity_client)
        value -> SystemsRuntime.put_env(:comma_core, :synchronicity_client, value)
      end
    end)

    :ok =
      SystemsRuntime.Test.put_env(:comma_core, :synchronicity,
        base_url: "https://sync.example.test",
        provisioning_secret: String.duplicate("s", 32)
      )

    :ok = SystemsRuntime.Test.put_env(:comma_core, :synchronicity_client, EnrollErrorClient)

    %{workspace: workspace, session: session} = fixture("drive-enroll-err@example.com")
    workspace_id = workspace["id"]

    import Ecto.Query

    Comma.Repo.update_all(
      from(w in Comma.Data.Workspace, where: w.id == ^workspace_id),
      set: [sync_org_id: "org-existing", sync_network_id: "net-existing"]
    )

    put_device = fn nk ->
      conn(:put, "/v1/comma/me/synchronicity/devices/current", %{
        "nk" => nk,
        "label" => "laptop",
        "workspace_id" => workspace_id
      })
      |> put_req_header("authorization", "Bearer #{session["token"]}")
      |> call()
    end

    assert %{"error" => "device_org_conflict"} = put_device.("nk-org-conflict") |> json(409)
    assert %{"error" => "device_conflict"} = put_device.("nk-dev-conflict") |> json(409)

    # Stale control-plane mapping returns workspace_not_provisioned, preserves existing sync IDs
    # (avoiding destructive clearing races), and enqueues SynchronicityProvision for self-heal.
    assert %{"error" => "workspace_not_provisioned"} = put_device.("nk-stale") |> json(409)
    still_set = Comma.Repo.get!(Comma.Data.Workspace, workspace_id)
    assert still_set.sync_org_id == "org-existing"
    assert still_set.sync_network_id == "net-existing"

    enqueued =
      Comma.Repo.all(
        from(j in Oban.Job,
          where: j.worker == "Comma.Workers.SynchronicityProvision"
        )
      )

    assert Enum.any?(enqueued, &(&1.args["workspace_id"] == workspace_id))
  end

  test "offline_probe_budget_exceeded in one subdirectory marks tree truncated without aborting sibling subdirectories" do
    dirs = %{
      "" => [entry("d01", "dir"), entry("d02", "dir"), entry("d03", "dir")],
      "d01" => [entry("d01/ok1.txt", "file", 1)],
      "d02" => {:error, {:retryable, :offline_probe_budget_exceeded}},
      "d03" => [entry("d03/ok3.txt", "file", 1)]
    }

    if pid = Process.whereis(FakeDrive), do: Agent.stop(pid)
    {:ok, _} = FakeDrive.start(dirs, %{})
    %{workspace: workspace, session: session} = fixture("drive-probe-budget@example.com")

    tree =
      get(session["token"], "/v1/comma/groups/#{workspace["default_group_id"]}/drive/tree")
      |> json(200)

    assert tree["truncated"] == true

    assert Enum.map(tree["entries"], & &1["path"]) == [
             "d01",
             "d02",
             "d03",
             "d01/ok1.txt",
             "d03/ok3.txt"
           ]
  end

  defmodule ProbeBudgetDrive do
    @behaviour SalixAgent.Drive

    def configure(cfg), do: :persistent_term.put({__MODULE__, :cfg}, cfg)
    def clear, do: :persistent_term.erase({__MODULE__, :cfg})

    @impl true
    def list(_group_id, path), do: list("", path, [])

    @impl true
    def list(_group_id, "", _opts) do
      {:ok,
       [
         %{path: "dir_a", name: "dir_a", kind: "dir", size: 0, modified_at: 1},
         %{path: "dir_b", name: "dir_b", kind: "dir", size: 0, modified_at: 1},
         %{path: "dir_c", name: "dir_c", kind: "dir", size: 0, modified_at: 1}
       ]}
    end

    def list(_group_id, "dir_a", opts) do
      cfg = :persistent_term.get({__MODULE__, :cfg})
      max_probes = Keyword.get(opts, :max_offline_stat_probes, 64)

      if max_probes == 0 do
        # Wait until dir_b finishes Pass 1 first to prove ascending-order determinism.
        wait_until = fn wait_until ->
          if :atomics.get(cfg.b_pass1_done, 1) == 0 do
            :erlang.yield()
            wait_until.(wait_until)
          end
        end

        wait_until.(wait_until)
      end

      case run_probes(cfg.total_probes, opts, 2) do
        :ok ->
          {:ok, [%{path: "dir_a/a.txt", name: "a.txt", kind: "file", size: 1, modified_at: 1}]}

        {:error, _} = err ->
          err
      end
    end

    def list(_group_id, "dir_b", opts) do
      cfg = :persistent_term.get({__MODULE__, :cfg})
      max_probes = Keyword.get(opts, :max_offline_stat_probes, 64)

      res =
        case run_probes(cfg.total_probes, opts, 1) do
          :ok ->
            {:ok, [%{path: "dir_b/b.txt", name: "b.txt", kind: "file", size: 1, modified_at: 1}]}

          {:error, _} = err ->
            err
        end

      if max_probes == 0, do: :atomics.put(cfg.b_pass1_done, 1, 1)
      res
    end

    def list(_group_id, "dir_c", _opts) do
      {:ok, [%{path: "dir_c/c.txt", name: "c.txt", kind: "file", size: 1, modified_at: 1}]}
    end

    defp run_probes(total_probes, opts, needed) do
      counter = Keyword.get(opts, :probe_counter)
      max_probes = Keyword.get(opts, :max_offline_stat_probes, 64)

      Enum.reduce_while(1..needed, :ok, fn _i, :ok ->
        next = if counter, do: :atomics.add_get(counter, 1, 1), else: 1

        if next > max_probes do
          {:halt, {:error, {:retryable, :offline_probe_budget_exceeded}}}
        else
          :atomics.add(total_probes, 1, 1)
          {:cont, :ok}
        end
      end)
    end

    @impl true
    def list_opts(_group_id), do: [walk_marker: true]
    @impl true
    def walk_truncated?(_opts), do: false
    @impl true
    def stat(_group_id, _path), do: {:error, :not_found}
    @impl true
    def read(_group_id, _path, _max_bytes), do: {:error, :not_found}
    @impl true
    def stream(_group_id, _path), do: {:error, :not_found}
    @impl true
    def write(_group_id, _path, _body, _size), do: {:error, :drive_not_configured}
    @impl true
    def delete(_group_id, _path), do: {:error, :drive_not_configured}
    @impl true
    def status(_group_id), do: {:ok, %{available: true, writable: false, detail: "ok"}}
  end

  test "concurrent batch enforces strict offline probe budget ceiling deterministically by ascending subdir order" do
    b_pass1_done = :atomics.new(1, [])
    total_probes = :atomics.new(1, [])
    ProbeBudgetDrive.configure(%{b_pass1_done: b_pass1_done, total_probes: total_probes})
    :ok = SystemsRuntime.Test.put_env(:salix_web, :drive_max_offline_stat_probes, 2)
    :ok = SystemsRuntime.Test.put_env(:salix_agent, :drive_mod, ProbeBudgetDrive)

    on_exit(fn ->
      ProbeBudgetDrive.clear()
    end)

    # Budget is 2 probes total:
    # - Pass 1 runs all 3 subdirs concurrently with max_offline_stat_probes: 0 (0 probes sent;
    #   dir_c succeeds immediately, dir_a & dir_b return :offline_probe_budget_exceeded).
    # - Pass 2 retries sequentially in ascending order: dir_a consumes 2 probes (remaining 0)
    #   and succeeds; dir_b sees remaining == 0 so is skipped immediately without issuing any probe.
    # Total probes issued across the entire tree MUST equal 2 (strictly <= cap).
    assert {:ok, %{"entries" => entries, "truncated" => true}} =
             CommaWeb.DriveBrowse.tree("grp-det-probes")

    assert :atomics.get(total_probes, 1) == 2

    assert Enum.map(entries, & &1["path"]) == [
             "dir_a",
             "dir_b",
             "dir_c",
             "dir_a/a.txt",
             "dir_c/c.txt"
           ]
  end

  defmodule RequestCapProbeDrive do
    def configure(state), do: :persistent_term.put({__MODULE__, :state}, state)
    def clear, do: :persistent_term.erase({__MODULE__, :state})

    # Deliberately returns [] from list_opts/1 to prove DriveBrowse still injects
    # probe_counter and max_offline_stat_probes whenever list/3 is exported.
    def list_opts(_group_id), do: []

    def list(_group_id, "", opts) do
      %{list_calls: calls, saw_probe_opts: saw} = :persistent_term.get({__MODULE__, :state})
      :atomics.add(calls, 1, 1)

      if Keyword.has_key?(opts, :probe_counter) and
           Keyword.has_key?(opts, :max_offline_stat_probes) do
        :atomics.add(saw, 1, 1)
      end

      dirs =
        for i <- 1..63 do
          path = "d" <> String.pad_leading(Integer.to_string(i), 2, "0")
          %{path: path, name: path, kind: "dir", size: 0, modified_at: 1_790_000_000}
        end

      {:ok, dirs}
    end

    def list(_group_id, path, opts) do
      %{list_calls: calls, saw_probe_opts: saw} = :persistent_term.get({__MODULE__, :state})
      :atomics.add(calls, 1, 1)

      if Keyword.has_key?(opts, :probe_counter) and
           Keyword.has_key?(opts, :max_offline_stat_probes) do
        :atomics.add(saw, 1, 1)
      end

      max_probes = Keyword.fetch!(opts, :max_offline_stat_probes)
      counter = Keyword.fetch!(opts, :probe_counter)

      if max_probes == 0 do
        {:error, {:retryable, :offline_probe_budget_exceeded}}
      else
        :atomics.add(counter, 1, 1)

        {:ok,
         [
           %{
             path: "#{path}/item.txt",
             name: "item.txt",
             kind: "file",
             size: 1,
             modified_at: 1_790_000_000
           }
         ]}
      end
    end
  end

  test "DriveBrowse Pass 2 retries count toward the 64-request cap and inject probe opts even when list_opts is empty" do
    list_calls = :atomics.new(1, [])
    saw_probe_opts = :atomics.new(1, [])

    RequestCapProbeDrive.configure(%{list_calls: list_calls, saw_probe_opts: saw_probe_opts})
    :ok = SystemsRuntime.Test.put_env(:salix_web, :drive_max_offline_stat_probes, 64)
    :ok = SystemsRuntime.Test.put_env(:salix_agent, :drive_mod, RequestCapProbeDrive)

    on_exit(fn -> RequestCapProbeDrive.clear() end)

    assert {:ok, %{"entries" => entries, "truncated" => true}} =
             CommaWeb.DriveBrowse.tree("grp-req-cap")

    # Root (1) + Pass 1 + Pass 2 MUST never exceed @max_requests (64).
    assert :atomics.get(list_calls, 1) == 64
    assert :atomics.get(saw_probe_opts, 1) == 64
    # 63 top-level dirs + 31 Pass-2 retried children (1 + 8+8 + 8+8 + 8+8 + 8+7 = 64).
    files = Enum.filter(entries, &(&1["kind"] == "file"))
    assert length(files) == 31
  end

  defp entry(path, kind, size \\ 0),
    do: %{
      path: path,
      name: Path.basename(path),
      kind: kind,
      size: size,
      modified_at: 1_790_000_000
    }

  defp drive_file(group_id, path),
    do: "/v1/comma/groups/#{group_id}/drive/file?" <> URI.encode_query(%{"path" => path})

  defp fixture(email) do
    user =
      conn(:post, "/v1/comma/admin/users", %{"email" => email, "name" => "Drive"})
      |> put_req_header("authorization", "Bearer #{@admin_token}")
      |> call()
      |> json(201)

    workspace = create_ready_workspace!(user["id"])
    :ok = CommaWeb.TestConvergence.workspace!(workspace["id"])

    session =
      conn(:post, "/v1/comma/admin/users/#{user["id"]}/sessions", %{})
      |> put_req_header("authorization", "Bearer #{@admin_token}")
      |> call()
      |> json(201)

    %{user: user, workspace: workspace, session: session}
  end

  defp get(token, path),
    do: conn(:get, path) |> put_req_header("authorization", "Bearer #{token}") |> call()

  defp call(conn), do: CommaWeb.Router.call(conn, @opts)

  defp json(conn, status) do
    assert conn.status == status, conn.resp_body
    Jason.decode!(conn.resp_body)
  end
end
