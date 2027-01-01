defmodule Salix.Bindings.AgentDriveTest do
  @moduledoc """
  The Drive port binding: a group resolves to its binding's handle, and each
  operation reaches the control-plane file API with it.
  """
  use SystemsClock.Case, async: false

  import Plug.Conn

  alias Salix.Bindings.AgentDrive
  alias Salix.Control.{DriveBindings, DriveSettings}

  setup do
    SalixStore.Repo.query!("WITH _b AS (DELETE FROM drive_bindings) DELETE FROM drive_settings")
    {:ok, tenant} = Salix.Control.Tenants.create(%{"name" => "Drive"})
    {:ok, group} = Salix.Control.Groups.create(%{"name" => "Drive group"}, tenant["tenant_id"])
    group_id = group["group_id"]

    {:ok, _} = DriveSettings.put_default(%{"base_url" => "http://127.0.0.1:1"})

    {:ok, _} =
      DriveBindings.put(group_id, %{"org_slug" => "comma-abc", "api_key" => "synch_agent-token"})

    previous = SystemsRuntime.get_env(:salix_web, :drive_req_options)
    SystemsRuntime.put_env(:salix_web, :drive_req_options, plug: {Req.Test, Salix.Drive.Files})

    on_exit(fn ->
      case previous do
        nil -> SystemsRuntime.delete_env(:salix_web, :drive_req_options)
        value -> SystemsRuntime.put_env(:salix_web, :drive_req_options, value)
      end

      DriveBindings.delete(group_id)
      DriveSettings.delete_default()
    end)

    {:ok, group_id: group_id}
  end

  defp entry(name, kind, size) do
    %{
      "name" => name,
      "path" => "docs/" <> name,
      "kind" => kind,
      "size" => size,
      "mtime_ns" => 1_756_800_000_000_000_000,
      "versions" => 1,
      "origin" => "laptop@default.comma-abc.sync.test",
      "root" => "r",
      "all" => []
    }
  end

  test "operations reach the group's org with its key", %{group_id: group_id} do
    Req.Test.stub(Salix.Drive.Files, fn conn ->
      assert get_req_header(conn, "authorization") == ["Bearer synch_agent-token"]
      assert String.starts_with?(conn.request_path, "/api/orgs/comma-abc/networks/default/browse")
      params = URI.decode_query(conn.query_string)

      if conn.request_path != "/api/orgs/comma-abc/networks/default/browse",
        do: assert(params["space"] == "comma-drive")

      case {conn.method, conn.request_path} do
        {"GET", "/api/orgs/comma-abc/networks/default/browse"} ->
          Req.Test.json(conn, %{
            "devices" => [],
            "writes" => %{"enabled" => true, "attached" => true, "device" => "cloud-1"}
          })

        {"GET", "/api/orgs/comma-abc/networks/default/browse/ls"} ->
          case params["path"] do
            "docs" ->
              Req.Test.json(conn, %{
                "entries" => [entry("a.md", "file", 2), entry("old.md", "tombstone", 0)],
                "cursor" => ""
              })

            "docs/sub" ->
              Req.Test.json(conn, %{
                "entries" => [entry("sub/c.md", "file", 1)],
                "cursor" => ""
              })

            _ ->
              Req.Test.json(conn, %{"entries" => [], "cursor" => ""})
          end

        {"GET", "/api/orgs/comma-abc/networks/default/browse/stat"} ->
          case params["path"] do
            "docs/a.md" ->
              Req.Test.json(conn, %{
                "versions" => [
                  %{
                    "root" => "r1",
                    "kind" => "file",
                    "size" => 2,
                    "mtime_ns" => 1_756_800_000_000_000_000,
                    "attestors" => ["laptop@default.comma-abc.sync.test"]
                  }
                ]
              })

            "docs/old.md" ->
              Req.Test.json(conn, %{
                "versions" => [
                  %{
                    "root" => "rt",
                    "kind" => "tombstone",
                    "size" => 0,
                    "mtime_ns" => 1_756_800_000_000_000_000
                  }
                ]
              })

            _ ->
              Req.Test.json(conn, %{"versions" => []})
          end

        {"GET", "/api/orgs/comma-abc/networks/default/browse/file"} ->
          conn
          |> put_resp_header("etag", ~s("r1"))
          |> send_resp(200, "hi")

        {"PUT", "/api/orgs/comma-abc/networks/default/browse/file"} ->
          Req.Test.json(conn, %{"root" => "r2", "size" => 3, "seq" => 7})

        {"DELETE", "/api/orgs/comma-abc/networks/default/browse/file"} ->
          Req.Test.json(conn, %{"withdrawn" => true, "still_published" => false})
      end
    end)

    assert {:ok, [%{path: "docs/a.md", name: "a.md", kind: "file", size: 2, modified_at: at}, _]} =
             AgentDrive.list(group_id, "docs")

    assert at == 1_756_800_000
    assert {:ok, %{kind: "file", size: 2, root: "r1"}} = AgentDrive.stat(group_id, "docs/a.md")
    assert {:ok, %{kind: "dir", size: 0}} = AgentDrive.stat(group_id, "docs/sub")
    assert {:error, :not_found} = AgentDrive.stat(group_id, "docs/old.md")
    assert {:error, :not_found} = AgentDrive.stat(group_id, "docs/none.md")
    assert {:ok, "hi", false} = AgentDrive.read(group_id, "docs/a.md", 100)
    assert {:ok, "hi", false, "r1"} = AgentDrive.read_for_edit(group_id, "docs/a.md", 100)
    assert {:ok, %{size: 3, root: "r2"}} = AgentDrive.write(group_id, "docs/b.md", "abc", 3)
    assert {:ok, %{withdrawn: true}} = AgentDrive.delete(group_id, "docs/a.md")
  end

  test "stat returns hosted newer file when device holds an older tombstone", %{
    group_id: group_id
  } do
    cloud_origin = "cloud-1@default.comma-abc.sync.test"

    Req.Test.stub(Salix.Drive.Files, fn conn ->
      params = URI.decode_query(conn.query_string)
      hosted? = params["origin"] == cloud_origin

      case {conn.request_path, hosted?} do
        {"/api/orgs/comma-abc/networks/default/browse", _} ->
          Req.Test.json(conn, %{
            "enabled" => true,
            "devices" => [
              %{
                "device" => "win-1",
                "origin" => "win-1@default.comma-abc.sync.test",
                "spaces" => ["comma-drive"]
              },
              %{
                "device" => "cloud-1",
                "origin" => cloud_origin,
                "spaces" => ["comma-drive"]
              }
            ],
            "writes" => %{"enabled" => true, "attached" => true, "device" => "cloud-1"}
          })

        {"/api/orgs/comma-abc/networks/default/browse/stat", false} ->
          Req.Test.json(conn, %{
            "versions" => [
              %{
                "root" => "tomb-1",
                "kind" => "tombstone",
                "size" => 0,
                "mtime_ns" => 1_000_000_000_000_000_000,
                "attestors" => ["win-1@default.comma-abc.sync.test"]
              }
            ]
          })

        {"/api/orgs/comma-abc/networks/default/browse/stat", true} ->
          Req.Test.json(conn, %{
            "versions" => [
              %{
                "root" => "cloud-2",
                "kind" => "file",
                "size" => 42,
                "mtime_ns" => 2_000_000_000_000_000_000,
                "attestors" => [cloud_origin]
              }
            ]
          })
      end
    end)

    assert {:ok, %{kind: "file", size: 42, root: "cloud-2", modified_at: 2_000_000_000}} =
             AgentDrive.stat(group_id, "docs/recreated.md")
  end

  test "stat falls back to dir when both views return 404 on browse/stat", %{
    group_id: group_id
  } do
    cloud_origin = "cloud-1@default.comma-abc.sync.test"

    Req.Test.stub(Salix.Drive.Files, fn conn ->
      params = URI.decode_query(conn.query_string)

      case conn.request_path do
        "/api/orgs/comma-abc/networks/default/browse" ->
          Req.Test.json(conn, %{
            "enabled" => true,
            "devices" => [
              %{
                "device" => "win-1",
                "origin" => "win-1@default.comma-abc.sync.test",
                "spaces" => ["comma-drive"]
              },
              %{
                "device" => "cloud-1",
                "origin" => cloud_origin,
                "spaces" => ["comma-drive"]
              }
            ],
            "writes" => %{"enabled" => true, "attached" => true, "device" => "cloud-1"}
          })

        "/api/orgs/comma-abc/networks/default/browse/stat" ->
          send_resp(conn, 404, "not_found")

        "/api/orgs/comma-abc/networks/default/browse/ls" ->
          assert params["path"] == "docs"
          Req.Test.json(conn, %{"entries" => [entry("a.md", "file", 2)], "cursor" => ""})
      end
    end)

    assert {:ok, %{kind: "dir", path: "docs", name: "docs", size: 0}} =
             AgentDrive.stat(group_id, "docs")
  end

  test "stat preserves 503 no-device-attached and no-cloud-attached in both view orders without calling browse/ls",
       %{group_id: group_id} do
    cloud_origin = "cloud-1@default.comma-abc.sync.test"

    for {error_code, expected} <- [
          {"no-device-attached", :no_device_attached},
          {"no-cloud-attached", :no_cloud_attached}
        ],
        {local_503?, hosted_503?} <- [{true, false}, {false, true}] do
      ls_calls = :atomics.new(1, [])

      Req.Test.stub(Salix.Drive.Files, fn conn ->
        params = URI.decode_query(conn.query_string)
        hosted? = params["origin"] == cloud_origin

        case conn.request_path do
          "/api/orgs/comma-abc/networks/default/browse" ->
            Req.Test.json(conn, %{
              "enabled" => true,
              "devices" => [
                %{
                  "device" => "win-1",
                  "origin" => "win-1@default.comma-abc.sync.test",
                  "spaces" => ["comma-drive"]
                },
                %{
                  "device" => "cloud-1",
                  "origin" => cloud_origin,
                  "spaces" => ["comma-drive"]
                }
              ],
              "writes" => %{"enabled" => true, "attached" => true, "device" => "cloud-1"}
            })

          "/api/orgs/comma-abc/networks/default/browse/stat" ->
            fail? = if hosted?, do: hosted_503?, else: local_503?

            if fail? do
              conn
              |> put_status(503)
              |> Req.Test.json(%{"error" => %{"code" => error_code, "message" => "unavailable"}})
            else
              send_resp(conn, 404, "not_found")
            end

          "/api/orgs/comma-abc/networks/default/browse/ls" ->
            :atomics.add(ls_calls, 1, 1)
            Req.Test.json(conn, %{"entries" => [], "cursor" => ""})
        end
      end)

      assert {:error, ^expected} = AgentDrive.stat(group_id, "docs/a.md")
      assert :atomics.get(ls_calls, 1) == 0
    end
  end

  defmodule FakeHealer do
    def ensure_enqueued_for_group(group_id) do
      if pid = SystemsRuntime.get_env(:salix_web, :test_healer_pid) do
        SystemsRuntime.Proc.send(pid, {:heal, group_id})
      end

      SystemsRuntime.get_env(:salix_web, :test_healer_result, {:ok, :skipped})
    end
  end

  defmodule RaisingHealer do
    def ensure_enqueued_for_group(_group_id), do: raise("boom")
  end

  defmodule ExitingHealer do
    def ensure_enqueued_for_group(_group_id), do: exit(:timeout)
  end

  test "missing binding triggers configured healer and reports provisioning only for active jobs",
       %{group_id: group_id} do
    DriveBindings.delete(group_id)
    previous_healer = SystemsRuntime.get_env(:salix_web, :drive_binding_healer)

    on_exit(fn ->
      case previous_healer do
        nil -> SystemsRuntime.delete_env(:salix_web, :drive_binding_healer)
        value -> SystemsRuntime.put_env(:salix_web, :drive_binding_healer, value)
      end

      SystemsRuntime.delete_env(:salix_web, :test_healer_pid)
      SystemsRuntime.delete_env(:salix_web, :test_healer_result)
    end)

    SystemsRuntime.put_env(:salix_web, :drive_binding_healer, FakeHealer)
    SystemsRuntime.put_env(:salix_web, :test_healer_pid, SystemsRuntime.Proc.self())
    SystemsRuntime.put_env(:salix_web, :test_healer_result, {:ok, %{state: "available"}})

    assert {:ok, %{available: false, writable: false, detail: detail}} =
             AgentDrive.status(group_id)

    assert_received {:heal, ^group_id}
    assert detail == SalixAgent.DriveMount.describe(:not_provisioned)

    # Cooldown-conflicted failed jobs (cancelled/discarded) report cooldown instead of "no Drive binding".
    for failed_state <- ["cancelled", "discarded"] do
      SystemsRuntime.put_env(:salix_web, :test_healer_result, {:ok, %{state: failed_state}})

      assert {:ok, %{available: false, writable: false, detail: cooldown_detail}} =
               AgentDrive.status(group_id)

      assert_received {:heal, ^group_id}
      assert cooldown_detail =~ "cooling down"
    end

    SystemsRuntime.put_env(:salix_web, :test_healer_result, {:ok, %{state: "completed"}})

    assert {:ok, %{available: false, writable: false, detail: completed_detail}} =
             AgentDrive.status(group_id)

    assert_received {:heal, ^group_id}
    assert completed_detail =~ "no Drive binding"

    # When healer skips, status stays not_configured.
    SystemsRuntime.put_env(:salix_web, :test_healer_result, {:ok, :skipped})

    assert {:ok, %{available: false, writable: false, detail: skipped_detail}} =
             AgentDrive.status(group_id)

    assert_received {:heal, ^group_id}
    assert skipped_detail =~ "no Drive binding"

    # File operations also trigger the healer on missing binding.
    assert {:error, :not_configured} = AgentDrive.list(group_id, "")
    assert_received {:heal, ^group_id}

    # Healer raises and exits never crash status checks.
    for failing_healer <- [RaisingHealer, ExitingHealer] do
      SystemsRuntime.put_env(:salix_web, :drive_binding_healer, failing_healer)

      assert {:ok, %{available: false, writable: false, detail: error_detail}} =
               AgentDrive.status(group_id)

      assert error_detail =~ "no Drive binding"
    end

    # An existing disabled operator binding never invokes the healer.
    SystemsRuntime.put_env(:salix_web, :drive_binding_healer, FakeHealer)
    SystemsRuntime.put_env(:salix_web, :test_healer_result, {:ok, %{state: "available"}})

    assert {:ok, _} =
             DriveBindings.put(group_id, %{
               "org_slug" => "manual-org",
               "api_key" => "synch_operator",
               "source" => "manual",
               "enabled" => false
             })

    assert {:ok, %{available: false, writable: false, detail: disabled_detail}} =
             AgentDrive.status(group_id)

    assert disabled_detail =~ "no Drive binding"
    refute_received {:heal, ^group_id}

    assert {:error, :not_configured} = AgentDrive.list(group_id, "")
    refute_received {:heal, ^group_id}
  end

  test "incomplete comma binding triggers healer while disabled comma binding does not", %{
    group_id: group_id
  } do
    previous_healer = SystemsRuntime.get_env(:salix_web, :drive_binding_healer)

    on_exit(fn ->
      case previous_healer do
        nil -> SystemsRuntime.delete_env(:salix_web, :drive_binding_healer)
        value -> SystemsRuntime.put_env(:salix_web, :drive_binding_healer, value)
      end

      SystemsRuntime.delete_env(:salix_web, :test_healer_pid)
      SystemsRuntime.delete_env(:salix_web, :test_healer_result)
    end)

    # Remove default DriveSettings so a comma row without base_url fails handle/1.
    DriveSettings.delete_default()

    assert {:ok, _} =
             DriveBindings.put(group_id, %{
               "org_slug" => "comma-abc",
               "api_key" => "synch_agent-token",
               "base_url" => "",
               "source" => "comma",
               "enabled" => true
             })

    SystemsRuntime.put_env(:salix_web, :drive_binding_healer, FakeHealer)
    SystemsRuntime.put_env(:salix_web, :test_healer_pid, SystemsRuntime.Proc.self())
    SystemsRuntime.put_env(:salix_web, :test_healer_result, {:ok, %{state: "available"}})

    assert {:ok, %{available: false, writable: false, detail: detail}} =
             AgentDrive.status(group_id)

    assert_received {:heal, ^group_id}
    assert detail == SalixAgent.DriveMount.describe(:not_provisioned)

    assert {:error, :not_configured} = AgentDrive.list(group_id, "")
    assert_received {:heal, ^group_id}

    # A disabled comma binding is never healed automatically.
    assert {:ok, _} = DriveBindings.put(group_id, %{"source" => "comma", "enabled" => false})

    assert {:ok, %{available: false, writable: false, detail: disabled_detail}} =
             AgentDrive.status(group_id)

    assert disabled_detail =~ "no Drive binding"
    refute_received {:heal, ^group_id}
  end

  test "status reports available at 8 online user devices and unavailable at 9 online user devices",
       %{group_id: group_id} do
    mk_device = fn name ->
      %{
        "device" => name,
        "origin" => "#{name}@default.comma-abc.sync.test",
        "spaces" => ["comma-drive"]
      }
    end

    eight_devices = for(i <- 1..8, do: mk_device.("dev-#{i}")) ++ [mk_device.("cloud-1")]
    nine_devices = for(i <- 1..9, do: mk_device.("dev-#{i}")) ++ [mk_device.("cloud-1")]

    Req.Test.stub(Salix.Drive.Files, fn conn ->
      assert conn.request_path == "/api/orgs/comma-abc/networks/default/browse"

      Req.Test.json(conn, %{
        "enabled" => true,
        "devices" => eight_devices,
        "writes" => %{"enabled" => true, "attached" => true, "device" => "cloud-1"}
      })
    end)

    assert {:ok, %{available: true, writable: true}} = AgentDrive.status(group_id)

    Req.Test.stub(Salix.Drive.Files, fn conn ->
      assert conn.request_path == "/api/orgs/comma-abc/networks/default/browse"

      Req.Test.json(conn, %{
        "enabled" => true,
        "devices" => nine_devices,
        "writes" => %{"enabled" => true, "attached" => true, "device" => "cloud-1"}
      })
    end)

    assert {:ok, %{available: false, writable: false, detail: detail}} =
             AgentDrive.status(group_id)

    assert detail =~ "too many online devices"
  end

  test "stat falls back to dir probe on tombstoned file paths while reusing topology and honoring skip_dir_probe and errors",
       %{group_id: group_id} do
    cloud_origin = "cloud-1@default.comma-abc.sync.test"
    laptop_origin = "laptop@default.comma-abc.sync.test"

    devices = [
      %{"device" => "laptop", "origin" => laptop_origin, "spaces" => ["comma-drive"]},
      %{"device" => "cloud-1", "origin" => cloud_origin, "spaces" => ["comma-drive"]}
    ]

    tombstone_versions = [
      %{
        "root" => "tomb-docs",
        "kind" => "tombstone",
        "size" => 0,
        "mtime_ns" => 1_756_800_000_000_000_000,
        "attestors" => [laptop_origin]
      }
    ]

    # 1) Tombstoned file replaced by a live directory: returns dir with single GET /browse,
    #    and skip_dir_probe: true returns :not_found with zero /browse/ls requests.
    browse_calls = :atomics.new(1, [])
    ls_calls = :atomics.new(1, [])

    Req.Test.stub(Salix.Drive.Files, fn conn ->
      params = URI.decode_query(conn.query_string)

      case {conn.request_path, params["path"]} do
        {"/api/orgs/comma-abc/networks/default/browse", _} ->
          :atomics.add(browse_calls, 1, 1)

          Req.Test.json(conn, %{
            "enabled" => true,
            "devices" => devices,
            "writes" => %{"enabled" => true, "attached" => true, "device" => "cloud-1"}
          })

        {"/api/orgs/comma-abc/networks/default/browse/stat", "docs"} ->
          Req.Test.json(conn, %{"versions" => tombstone_versions})

        {"/api/orgs/comma-abc/networks/default/browse/ls", "docs"} ->
          :atomics.add(ls_calls, 1, 1)
          Req.Test.json(conn, %{"entries" => [entry("a.md", "file", 5)], "cursor" => ""})
      end
    end)

    assert {:ok, %{kind: "dir", path: "docs", name: "docs", size: 0, modified_at: nil}} =
             AgentDrive.stat(group_id, "docs")

    assert :atomics.get(browse_calls, 1) == 1
    assert :atomics.get(ls_calls, 1) > 0

    :atomics.put(browse_calls, 1, 0)
    :atomics.put(ls_calls, 1, 0)

    assert {:error, :not_found} = AgentDrive.stat(group_id, "docs", skip_dir_probe: true)
    assert :atomics.get(browse_calls, 1) == 1
    assert :atomics.get(ls_calls, 1) == 0

    # 2) Tombstone with no live children under /browse/ls returns :not_found.
    Req.Test.stub(Salix.Drive.Files, fn conn ->
      params = URI.decode_query(conn.query_string)

      case {conn.request_path, params["path"]} do
        {"/api/orgs/comma-abc/networks/default/browse", _} ->
          Req.Test.json(conn, %{
            "enabled" => true,
            "devices" => devices,
            "writes" => %{"enabled" => true, "attached" => true, "device" => "cloud-1"}
          })

        {"/api/orgs/comma-abc/networks/default/browse/stat", "docs"} ->
          Req.Test.json(conn, %{"versions" => tombstone_versions})

        {"/api/orgs/comma-abc/networks/default/browse/ls", "docs"} ->
          Req.Test.json(conn, %{"entries" => [], "cursor" => ""})
      end
    end)

    assert {:error, :not_found} = AgentDrive.stat(group_id, "docs")

    # 3a) Tombstone with upstream 503 during /browse/ls surfaces the 503 error.
    Req.Test.stub(Salix.Drive.Files, fn conn ->
      params = URI.decode_query(conn.query_string)

      case {conn.request_path, params["path"]} do
        {"/api/orgs/comma-abc/networks/default/browse", _} ->
          Req.Test.json(conn, %{
            "enabled" => true,
            "devices" => devices,
            "writes" => %{"enabled" => true, "attached" => true, "device" => "cloud-1"}
          })

        {"/api/orgs/comma-abc/networks/default/browse/stat", "docs"} ->
          Req.Test.json(conn, %{"versions" => tombstone_versions})

        {"/api/orgs/comma-abc/networks/default/browse/ls", "docs"} ->
          send_resp(conn, 503, "daemon unavailable")
      end
    end)

    assert {:error, {:retryable, {:status, 503}}} = AgentDrive.stat(group_id, "docs")

    # 3b) Tombstone with paginated /browse/ls crossing walk_timeout surfaces :walk_timeout.
    SystemsClock.manual(drive: true)
    on_exit(&SystemsClock.reset/0)

    Req.Test.stub(Salix.Drive.Files, fn conn ->
      params = URI.decode_query(conn.query_string)

      case {conn.request_path, params["path"], params["cursor"]} do
        {"/api/orgs/comma-abc/networks/default/browse", _, _} ->
          Req.Test.json(conn, %{
            "enabled" => true,
            "devices" => [
              %{"device" => "cloud-1", "origin" => cloud_origin, "spaces" => ["comma-drive"]}
            ],
            "writes" => %{"enabled" => true, "attached" => true, "device" => "cloud-1"}
          })

        {"/api/orgs/comma-abc/networks/default/browse/stat", "docs", _} ->
          Req.Test.json(conn, %{"versions" => tombstone_versions})

        {"/api/orgs/comma-abc/networks/default/browse/ls", "docs", nil} ->
          Req.Test.json(conn, %{
            "entries" => [entry("dead.md", "tombstone", 0)],
            "cursor" => "p2"
          })

        {"/api/orgs/comma-abc/networks/default/browse/ls", "docs", "p2"} ->
          SystemsClock.advance(60)
          Req.Test.json(conn, %{"entries" => [entry("a.md", "file", 5)], "cursor" => ""})
      end
    end)

    assert {:error, {:retryable, :walk_timeout}} =
             AgentDrive.stat(group_id, "docs", walk_timeout: 50)
  end

  test "list_opts pins a single Drive binding snapshot across list/stat calls with zero extra DB queries and isolates other groups",
       %{group_id: group_id} do
    {:ok, tenant2} = Salix.Control.Tenants.create(%{"name" => "Drive 2"})

    {:ok, group2} =
      Salix.Control.Groups.create(%{"name" => "Drive group 2"}, tenant2["tenant_id"])

    other_group_id = group2["group_id"]

    {:ok, _} =
      DriveBindings.put(other_group_id, %{
        "org_slug" => "comma-other",
        "api_key" => "synch_other-token"
      })

    on_exit(fn -> DriveBindings.delete(other_group_id) end)

    Req.Test.stub(Salix.Drive.Files, fn conn ->
      params = URI.decode_query(conn.query_string)

      case {conn.request_path, get_req_header(conn, "authorization")} do
        {"/api/orgs/comma-abc/networks/default/browse", ["Bearer synch_agent-token"]} ->
          Req.Test.json(conn, %{
            "enabled" => true,
            "devices" => [
              %{
                "device" => "cloud-1",
                "origin" => "cloud-1@default.comma-abc.sync.test",
                "spaces" => ["comma-drive"]
              }
            ],
            "writes" => %{"enabled" => true, "attached" => true, "device" => "cloud-1"}
          })

        {"/api/orgs/comma-abc/networks/default/browse/ls", ["Bearer synch_agent-token"]} ->
          Req.Test.json(conn, %{
            "entries" => [entry("#{params["path"]}.md", "file", 5)],
            "cursor" => ""
          })

        {"/api/orgs/comma-abc/networks/default/browse/stat", ["Bearer synch_agent-token"]} ->
          Req.Test.json(conn, %{
            "versions" => [
              %{
                "root" => "r-pinned",
                "kind" => "file",
                "size" => 5,
                "mtime_ns" => 1_756_800_000_000_000_000
              }
            ]
          })

        {"/api/orgs/comma-other/networks/default/browse/ls", ["Bearer synch_other-token"]} ->
          Req.Test.json(conn, %{
            "entries" => [entry("other.md", "file", 9)],
            "cursor" => ""
          })
      end
    end)

    walk_opts = AgentDrive.list_opts(group_id)
    assert is_list(walk_opts)
    refute AgentDrive.walk_truncated?(walk_opts)

    # Mutate AND delete the DB binding mid-walk; pinned walk_opts must keep using original org/token.
    {:ok, _} =
      DriveBindings.put(group_id, %{
        "org_slug" => "comma-rotated",
        "api_key" => "synch_rotated-token"
      })

    DriveBindings.delete(group_id)

    handler_id = "agent-drive-snapshot-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    db_queries = :atomics.new(1, [])

    :telemetry.attach(
      handler_id,
      [:salix_store, :repo, :query],
      fn _event, _meas, meta, counter ->
        if is_binary(meta[:query]) and String.contains?(meta[:query], "drive_bindings") do
          :atomics.add(counter, 1, 1)
        end
      end,
      db_queries
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    assert {:ok, [%{name: "dir1.md"}]} = AgentDrive.list(group_id, "dir1", walk_opts)
    assert {:ok, [%{name: "dir2.md"}]} = AgentDrive.list(group_id, "dir2", walk_opts)
    assert {:ok, %{root: "r-pinned"}} = AgentDrive.stat(group_id, "dir1/a.md", walk_opts)
    assert :atomics.get(db_queries, 1) == 0

    # Passing group_id's walk_opts into another group must NOT leak group_id's pinned handle,
    # multi-view origins, error views, or walk_state counters.
    group_b_saw_group_a_origin = :atomics.new(1, [])

    # 1) group_a has dual-view :multi (dev-a + cloud-a); group_b is single-view (cloud-b).
    {:ok, _} =
      DriveBindings.put(group_id, %{
        "org_slug" => "comma-abc",
        "api_key" => "synch_agent-token"
      })

    Req.Test.stub(Salix.Drive.Files, fn conn ->
      params = URI.decode_query(conn.query_string)
      origin = params["origin"] || ""

      if String.contains?(conn.request_path, "comma-other") and
           String.contains?(origin, "comma-abc") do
        :atomics.add(group_b_saw_group_a_origin, 1, 1)
      end

      case {conn.request_path, get_req_header(conn, "authorization")} do
        {"/api/orgs/comma-abc/networks/default/browse", ["Bearer synch_agent-token"]} ->
          Req.Test.json(conn, %{
            "enabled" => true,
            "devices" => [
              %{
                "device" => "dev-a",
                "origin" => "dev-a@default.comma-abc.sync.test",
                "spaces" => ["comma-drive"]
              },
              %{
                "device" => "cloud-1",
                "origin" => "cloud-1@default.comma-abc.sync.test",
                "spaces" => ["comma-drive"]
              }
            ],
            "writes" => %{"enabled" => true, "attached" => true, "device" => "cloud-1"}
          })

        {"/api/orgs/comma-other/networks/default/browse", ["Bearer synch_other-token"]} ->
          Req.Test.json(conn, %{
            "enabled" => true,
            "devices" => [
              %{
                "device" => "cloud-1",
                "origin" => "cloud-1@default.comma-other.sync.test",
                "spaces" => ["comma-drive"]
              }
            ],
            "writes" => %{"enabled" => true, "attached" => true, "device" => "cloud-1"}
          })

        {"/api/orgs/comma-other/networks/default/browse/ls", ["Bearer synch_other-token"]} ->
          # Trigger cursor stall on group_b to verify it does NOT flip group_a's walk_truncated?
          entries = if params["cursor"], do: [], else: [entry("other.md", "file", 9)]

          Req.Test.json(conn, %{
            "entries" => entries,
            "cursor" => "stalled-cursor"
          })

        {"/api/orgs/comma-other/networks/default/browse/stat", ["Bearer synch_other-token"]} ->
          Req.Test.json(conn, %{
            "versions" => [
              %{
                "root" => "r-other",
                "kind" => "file",
                "size" => 9,
                "mtime_ns" => 1_756_800_000_000_000_000
              }
            ]
          })
      end
    end)

    multi_walk_opts = AgentDrive.list_opts(group_id)
    refute AgentDrive.walk_truncated?(multi_walk_opts)

    assert {:ok, [%{name: "other.md"}]} = AgentDrive.list(other_group_id, "docs", multi_walk_opts)

    assert {:ok, %{root: "r-other"}} =
             AgentDrive.stat(other_group_id, "docs/other.md", multi_walk_opts)

    assert :atomics.get(group_b_saw_group_a_origin, 1) == 0
    assert :atomics.get(db_queries, 1) >= 2
    refute AgentDrive.walk_truncated?(multi_walk_opts)

    # 2) group_a's walk_opts resolved {:error, :auth} on /browse -> passing to group_b must NOT leak :auth.
    Req.Test.stub(Salix.Drive.Files, fn conn ->
      case {conn.request_path, get_req_header(conn, "authorization")} do
        {"/api/orgs/comma-abc/networks/default/browse", ["Bearer synch_agent-token"]} ->
          send_resp(conn, 401, "unauthorized")

        {"/api/orgs/comma-other/networks/default/browse", ["Bearer synch_other-token"]} ->
          Req.Test.json(conn, %{
            "enabled" => true,
            "devices" => [
              %{
                "device" => "cloud-1",
                "origin" => "cloud-1@default.comma-other.sync.test",
                "spaces" => ["comma-drive"]
              }
            ],
            "writes" => %{"enabled" => true, "attached" => true, "device" => "cloud-1"}
          })

        {"/api/orgs/comma-other/networks/default/browse/ls", ["Bearer synch_other-token"]} ->
          Req.Test.json(conn, %{
            "entries" => [entry("healthy.md", "file", 3)],
            "cursor" => ""
          })
      end
    end)

    auth_err_walk_opts = AgentDrive.list_opts(group_id)
    assert {:error, :auth} = AgentDrive.list(group_id, "docs", auth_err_walk_opts)

    assert {:ok, [%{name: "healthy.md"}]} =
             AgentDrive.list(other_group_id, "docs", auth_err_walk_opts)

    # 3) Explicit :views without :drive_handle is preserved (only cross-group :drive_handle strips).
    assert {:ok, [%{name: "healthy.md"}]} =
             AgentDrive.list(other_group_id, "docs", views: :single)

    # 4) :auth failure on AgentDrive invokes healer.handle_drive_auth_failure_for_group/2
    # with the exact failed token once per walk (no duplicate trigger on cached :auth views).
    defmodule AuthFailureHealer do
      def handle_drive_auth_failure_for_group(group_id, failed_token) do
        if pid = :persistent_term.get({__MODULE__, :pid}, nil) do
          SystemsRuntime.Proc.send(pid, {:auth_healed, group_id, failed_token})
        end

        {:ok, :healed}
      end
    end

    prev_healer = SystemsRuntime.get_env(:salix_web, :drive_binding_healer)
    :persistent_term.put({AuthFailureHealer, :pid}, SystemsRuntime.Proc.self())
    SystemsRuntime.put_env(:salix_web, :drive_binding_healer, AuthFailureHealer)

    on_exit(fn ->
      :persistent_term.erase({AuthFailureHealer, :pid})

      case prev_healer do
        nil -> SystemsRuntime.delete_env(:salix_web, :drive_binding_healer)
        val -> SystemsRuntime.put_env(:salix_web, :drive_binding_healer, val)
      end
    end)

    healed_opts = AgentDrive.list_opts(group_id)
    assert_received {:auth_healed, ^group_id, "synch_agent-token"}

    # Reusing healed_opts (which already cached views: {:error, :auth}) must NOT re-trigger healer.
    assert {:error, :auth} = AgentDrive.list(group_id, "docs", healed_opts)
    refute_received {:auth_healed, _, _}

    # Direct single-call read returning 401 triggers healer once with the exact handle token.
    Req.Test.stub(Salix.Drive.Files, fn conn ->
      send_resp(conn, 401, "unauthorized")
    end)

    assert {:error, :auth} = AgentDrive.read(group_id, "docs/a.md", 1024)
    assert_received {:auth_healed, ^group_id, "synch_agent-token"}

    # 5) stat/3 when effective_stat returns :none (404) and stat_dir hits 401 (:auth)
    # also invokes handle_drive_auth_failure_for_group/2 with the exact handle token.
    Req.Test.stub(Salix.Drive.Files, fn conn ->
      case conn.request_path do
        "/api/orgs/comma-abc/networks/default/browse" ->
          Req.Test.json(conn, %{
            "enabled" => true,
            "devices" => [
              %{
                "device" => "cloud-1",
                "origin" => "cloud-1@default.comma-abc.sync.test",
                "spaces" => ["comma-drive"]
              }
            ],
            "writes" => %{"enabled" => true, "attached" => true, "device" => "cloud-1"}
          })

        "/api/orgs/comma-abc/networks/default/browse/stat" ->
          send_resp(conn, 404, "not found")

        "/api/orgs/comma-abc/networks/default/browse/ls" ->
          send_resp(conn, 401, "unauthorized")
      end
    end)

    assert {:error, :auth} = AgentDrive.stat(group_id, "docs")
    assert_received {:auth_healed, ^group_id, "synch_agent-token"}
  end

  test "list_opts preserves init error per group without cross-group bleed and mount fails closed on org validation",
       %{group_id: group_id} do
    missing_group = "grp-missing-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    assert [walk_init_error: {^missing_group, :not_configured}] =
             init_opts = AgentDrive.list_opts(missing_group)

    handler_id = "agent-drive-init-err-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    counter = :atomics.new(1, [])

    :ok =
      :telemetry.attach(
        handler_id,
        [:salix_store, :repo, :query],
        fn _event, _measurements, %{query: q}, ref ->
          if is_binary(q) and String.contains?(q, "drive_bindings"), do: :atomics.add(ref, 1, 1)
        end,
        counter
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    assert {:error, :not_configured} = AgentDrive.list(missing_group, "", init_opts)
    assert :atomics.get(counter, 1) == 0

    # Configure a Comma-managed binding carrying a stale sync_org_id.
    assert {:ok, _} =
             DriveBindings.put(group_id, %{
               "base_url" => "https://sync.test",
               "org_slug" => "comma-stale-org",
               "sync_org_id" => "org-stale-A",
               "api_key" => "synch_stale-key",
               "source" => "comma",
               "enabled" => true
             })

    defmodule StaleOrgValidator do
      def validate_group_binding_org(gid, org_id) do
        if pid = :persistent_term.get({__MODULE__, :pid}, nil) do
          SystemsRuntime.Proc.send(pid, {:validated_org, gid, org_id})
        end

        case org_id do
          "org-stale-A" -> {:error, :not_configured}
          "org-raise" -> raise "validator db outage"
          _ -> :ok
        end
      end

      def ensure_enqueued_for_group(_gid), do: {:ok, %{state: "available"}}
    end

    prev_healer = SystemsRuntime.get_env(:salix_web, :drive_binding_healer)
    :persistent_term.put({StaleOrgValidator, :pid}, SystemsRuntime.Proc.self())
    SystemsRuntime.put_env(:salix_web, :drive_binding_healer, StaleOrgValidator)

    on_exit(fn ->
      :persistent_term.erase({StaleOrgValidator, :pid})

      case prev_healer do
        nil -> SystemsRuntime.delete_env(:salix_web, :drive_binding_healer)
        val -> SystemsRuntime.put_env(:salix_web, :drive_binding_healer, val)
      end
    end)

    assert [walk_init_error: {^group_id, :not_configured}] = AgentDrive.list_opts(group_id)
    assert_received {:validated_org, ^group_id, "org-stale-A"}

    assert {:error, :not_configured} = AgentDrive.list(group_id, "")
    assert_received {:validated_org, ^group_id, "org-stale-A"}

    assert {:ok, %{available: false, writable: false, detail: detail}} =
             AgentDrive.status(group_id)

    assert_received {:validated_org, ^group_id, "org-stale-A"}
    assert detail =~ "setting up" or detail =~ "Drive"

    # When org validation raises, mount MUST fail closed with :unavailable (never fail-open).
    assert {:ok, _} =
             DriveBindings.put(group_id, %{
               "base_url" => "https://sync.test",
               "org_slug" => "comma-raise-org",
               "sync_org_id" => "org-raise",
               "api_key" => "synch_raise-key",
               "source" => "comma",
               "enabled" => true
             })

    assert [walk_init_error: {^group_id, :unavailable}] = AgentDrive.list_opts(group_id)
    assert_received {:validated_org, ^group_id, "org-raise"}
    assert {:error, :unavailable} = AgentDrive.list(group_id, "")
    assert_received {:validated_org, ^group_id, "org-raise"}

    # A manual binding is never rejected by org validation, and passing missing_group's
    # failed init_opts into healthy group_id strips the foreign :walk_init_error and succeeds.
    assert {:ok, _} =
             DriveBindings.put(group_id, %{
               "base_url" => "https://sync.test",
               "org_slug" => "manual-org",
               "sync_org_id" => "org-stale-A",
               "api_key" => "synch_manual-key",
               "source" => "manual",
               "enabled" => true
             })

    Req.Test.stub(Salix.Drive.Files, fn conn ->
      case conn.request_path do
        "/api/orgs/manual-org/networks/default/browse" ->
          send_resp(conn, 404, "legacy")

        "/api/orgs/manual-org/networks/default/browse/ls" ->
          Req.Test.json(conn, %{"entries" => [entry("ok.md", "file", 2)], "cursor" => ""})
      end
    end)

    opts = AgentDrive.list_opts(group_id)
    refute Keyword.has_key?(opts, :walk_init_error)
    refute_received {:validated_org, _, _}

    assert {:ok, [%{name: "ok.md"}]} = AgentDrive.list(group_id, "", init_opts)
  end
end
