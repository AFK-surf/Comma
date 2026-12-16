defmodule SalixMCP.StoreStatusTest do
  use SystemsClock.Case, async: false

  alias SalixMCP.Store
  alias SalixStore.S3

  defmodule CountingS3 do
    @moduledoc false
    def list(prefix, opts) do
      bump_counter(:store_status_test_list_counter)

      case SystemsRuntime.get_env(:salix_mcp, :store_status_test_list_mode, :delegate) do
        :error -> {:error, :storage_unavailable}
        :delegate -> S3.Fake.list(prefix, opts)
      end
    end

    def get(key, opts \\ []) do
      case SystemsRuntime.get_env(:salix_mcp, :store_status_test_fail_connection_key) do
        ^key -> {:error, :connection_read_timeout}
        _ -> S3.Fake.get(key, opts)
      end
    end

    def put(key, body, opts \\ []), do: S3.Fake.put(key, body, opts)
    def head(key), do: S3.Fake.head(key)
    def delete(key, opts \\ []), do: S3.Fake.delete(key, opts)

    defp bump_counter(key) do
      if ref = SystemsRuntime.get_env(:salix_mcp, key) do
        :atomics.add(ref, 1, 1)
      end
    end
  end

  setup do
    prev_s3 = SystemsRuntime.get_env(:salix_store, :s3_backend)
    start_supervised!(S3.Fake)
    list_counter = :atomics.new(1, [])
    SystemsRuntime.put_env(:salix_store, :s3_backend, CountingS3)
    SystemsRuntime.put_env(:salix_mcp, :store_status_test_list_counter, list_counter)
    SystemsRuntime.put_env(:salix_mcp, :store_status_test_list_mode, :delegate)
    SystemsRuntime.delete_env(:salix_mcp, :store_status_test_fail_connection_key)

    on_exit(fn ->
      SystemsRuntime.put_env(:salix_store, :s3_backend, prev_s3)
      SystemsRuntime.delete_env(:salix_mcp, :store_status_test_list_counter)
      SystemsRuntime.delete_env(:salix_mcp, :store_status_test_list_mode)
      SystemsRuntime.delete_env(:salix_mcp, :store_status_test_fail_connection_key)
    end)

    tenant = SalixStore.Ids.new_tenant_id()
    group = SalixStore.Ids.new_group_id(tenant)

    {:ok, definition} =
      Store.create_definition(%{
        "tenant_id" => tenant,
        "name" => "Test Remote MCP",
        "server_metadata" => %{
          "remotes" => [%{"type" => "streamable-http", "url" => "https://mcp.example.com"}]
        }
      })

    [target | _] = get_in(definition, ["server_metadata", "remotes"])

    {:ok, binding} =
      Store.create_binding(tenant, group, %{
        "mcp_id" => definition["mcp_id"],
        "alias" => "slack",
        "placement" => "server",
        "target_ref" => target["target_ref"]
      })

    {:ok, _conn} =
      Store.put_connection(binding, %{
        "status" => "connected",
        "remote_session_id" => "secret-session-token",
        "discovered" => %{
          "tools" => [%{"name" => "post_message", "description" => "Post message"}],
          "resources" => [],
          "prompts" => []
        }
      })

    %{
      tenant: tenant,
      group: group,
      definition: definition,
      target: target,
      binding: binding,
      list_counter: list_counter
    }
  end

  test "list_group_bindings_with_status preserves full public projection matching public_binding_with_connection/1",
       %{tenant: tenant, group: group, binding: binding, list_counter: list_counter} do
    :atomics.put(list_counter, 1, 0)

    assert {:ok, [listed]} = Store.list_group_bindings_with_status(tenant, group)
    assert listed["alias"] == "slack"
    assert is_map(listed["execution_profile"])
    refute Map.has_key?(listed["connection"], "remote_session_id")
    assert length(get_in(listed, ["connection", "discovered", "tools"])) == 1

    # Projection matches single-record public_binding_with_connection/1.
    {:ok, raw} = Store.get_binding(tenant, group, binding["binding_id"])
    assert listed == Store.public_binding_with_connection(raw)
    assert :atomics.get(list_counter, 1) == 1

    # Subsequent write is immediately reflected on the next authoritative read.
    assert {:ok, _} =
             Store.put_connection(binding, %{
               "status" => "connected",
               "discovered" => %{"tools" => []}
             })

    assert {:ok, [updated]} = Store.list_group_bindings_with_status(tenant, group)
    assert get_in(updated, ["connection", "discovered", "tools"]) == []
  end

  test "connection read failure keeps the binding/alias with conservative connection, returns :partial, and fails closed on new alias creation",
       %{tenant: tenant, group: group, definition: definition, target: target, binding: binding} do
    conn_key = SalixStore.Keys.ctl_mcp_connection(tenant, group, binding["binding_id"])
    SystemsRuntime.put_env(:salix_mcp, :store_status_test_fail_connection_key, conn_key)

    assert {:partial, [kept], [{:connection_read_failed, id, :connection_read_timeout}]} =
             Store.list_group_bindings_with_status(tenant, group)

    assert id == binding["binding_id"]
    assert kept["alias"] == "slack"
    assert is_map(kept["execution_profile"])
    assert kept["connection"]["status"] == "configured"

    # Fail-closed alias uniqueness on :partial: never assume a new alias is free.
    assert {:error, :binding_list_unavailable} =
             Store.create_binding(tenant, group, %{
               "mcp_id" => definition["mcp_id"],
               "alias" => "notion",
               "placement" => "server",
               "target_ref" => target["target_ref"]
             })

    # Clearing the fault recovers immediately.
    SystemsRuntime.delete_env(:salix_mcp, :store_status_test_fail_connection_key)
    assert {:ok, [recovered]} = Store.list_group_bindings_with_status(tenant, group)
    assert recovered["connection"]["status"] == "connected"
  end

  test "storage list failure returns {:error, {:list_failed, reason}} and fails closed on create_binding",
       %{tenant: tenant, group: group, definition: definition, target: target} do
    SystemsRuntime.put_env(:salix_mcp, :store_status_test_list_mode, :error)

    assert {:error, {:list_failed, :storage_unavailable}} =
             Store.list_group_bindings_with_status(tenant, group)

    assert {:error, :binding_list_unavailable} =
             Store.create_binding(tenant, group, %{
               "mcp_id" => definition["mcp_id"],
               "alias" => "github",
               "placement" => "server",
               "target_ref" => target["target_ref"]
             })
  end
end
