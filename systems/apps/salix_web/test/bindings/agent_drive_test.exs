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
          assert params["path"] == "docs"

          Req.Test.json(conn, %{
            "entries" => [entry("a.md", "file", 2), entry("old.md", "tombstone", 0)],
            "cursor" => ""
          })

        {"GET", "/api/orgs/comma-abc/networks/default/browse/file"} ->
          send_resp(conn, 200, "hi")

        {"PUT", "/api/orgs/comma-abc/networks/default/browse/file"} ->
          Req.Test.json(conn, %{"root" => "r2", "size" => 3, "seq" => 7})

        {"DELETE", "/api/orgs/comma-abc/networks/default/browse/file"} ->
          Req.Test.json(conn, %{"withdrawn" => true, "still_published" => false})
      end
    end)

    assert {:ok, [%{path: "docs/a.md", name: "a.md", kind: "file", size: 2, modified_at: at}, _]} =
             AgentDrive.list(group_id, "docs")

    assert at == 1_756_800_000
    assert {:ok, %{kind: "file", size: 2}} = AgentDrive.stat(group_id, "docs/a.md")
    assert {:error, :not_found} = AgentDrive.stat(group_id, "docs/old.md")
    assert {:error, :not_found} = AgentDrive.stat(group_id, "docs/none.md")
    assert {:ok, "hi", false} = AgentDrive.read(group_id, "docs/a.md", 100)
    assert {:ok, %{size: 3, root: "r2"}} = AgentDrive.write(group_id, "docs/b.md", "abc", 3)
    assert {:ok, %{withdrawn: true}} = AgentDrive.delete(group_id, "docs/a.md")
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

    # Cooldown-conflicted terminal jobs (cancelled/discarded) must not report provisioning.
    for terminal_state <- ["cancelled", "discarded", "completed"] do
      SystemsRuntime.put_env(:salix_web, :test_healer_result, {:ok, %{state: terminal_state}})

      assert {:ok, %{available: false, writable: false, detail: terminal_detail}} =
               AgentDrive.status(group_id)

      assert_received {:heal, ^group_id}
      assert terminal_detail =~ "no Drive binding"
    end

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
end
