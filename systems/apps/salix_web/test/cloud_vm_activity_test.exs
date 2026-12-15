defmodule SalixWeb.CloudVMActivityTest do
  require SystemsRuntime.Proc

  use SystemsClock.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias SalixStore.{AgentVMM, Compute, Ids, Repo}

  setup do
    tenant_id = Ids.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)

    registration_id =
      "host-" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

    {:ok, _registration} =
      SalixStore.AgentVMMFixtures.registration(%{
        id: registration_id,
        tenant_id: tenant_id,
        group_id: group_id,
        device_id: "host-device",
        credential: String.duplicate("h", 32)
      })

    connect_host!(tenant_id, registration_id)

    assert {:ok, record, :created} =
             Compute.ensure_group_workload(ready_record(tenant_id, group_id, registration_id))

    {:ok, group_id: group_id, record: record}
  end

  test "nine concurrent begins commit one ledger and nine finishes remove their union", %{
    group_id: group_id
  } do
    operation_ids = Enum.map(1..9, &"read-#{&1}")

    results =
      concurrent(9, fn index ->
        SalixWeb.GroupStationLifecycle.begin_operation(group_id, "read",
          operation_id: "read-#{index}",
          mutating?: false
        )
      end)

    assert Enum.sort(results) == Enum.map(operation_ids, &{:ok, &1})

    assert {:ok, record} = Compute.group_workload(group_id)
    assert record["active_operation_count"] == 9
    assert Map.keys(record["active_operations"]) |> Enum.sort() == operation_ids

    assert Enum.all?(
             concurrent(operation_ids, fn operation_id ->
               SalixWeb.GroupStationLifecycle.finish_operation(
                 group_id,
                 operation_id,
                 "completed",
                 %{ok: true}
               )
             end),
             &(&1 == :ok)
           )

    assert {:ok, record} = Compute.group_workload(group_id)
    assert record["active_operation_count"] == 0
    assert record["active_operations"] == %{}
  end

  test "a committed drain rejects a later mutating begin after commit", %{group_id: group_id} do
    assert {:ok, snapshot} = Compute.group_workload(group_id)

    draining =
      snapshot
      |> Map.delete(:etag)
      |> Map.put("rollout_state", "draining")
      |> Map.put("worker_release_id", "release-draining")

    assert {:ok, %{"rollout_state" => "draining"}, _previous} =
             Compute.update_group_workload(group_id, fn _current -> draining end)

    assert {:error,
            {:vm_rolling_update,
             %{"rollout_id" => "release-draining", "active_operation_count" => 0}}} =
             SalixWeb.GroupStationLifecycle.begin_operation(group_id, "write",
               operation_id: "after-drain",
               mutating?: true
             )

    assert {:ok, %{"active_operation_count" => 0, "active_operations" => %{}}} =
             Compute.group_workload(group_id)
  end

  test "begin waits for the durable transaction and survives caller exit", %{
    group_id: group,
    record: record
  } do
    parent = SystemsRuntime.Proc.self()

    holder =
      SystemsRuntime.Task.async(fn ->
        Repo.transaction(fn ->
          Repo.query!("SELECT id FROM compute_workloads WHERE id = $1 FOR UPDATE", [
            record["workload_id"]
          ])

          SystemsRuntime.Proc.send(parent, :locked)

          SystemsRuntime.Proc.receive do
            :commit -> :ok
          end
        end)
      end)

    SystemsRuntime.Proc.receive do
      :locked -> :ok
    end

    caller =
      SystemsRuntime.Task.async(fn ->
        result =
          SalixWeb.GroupStationLifecycle.begin_operation(group, "read",
            operation_id: "durable",
            mutating?: false
          )

        SystemsRuntime.Proc.send(parent, {:began, result})
        result
      end)

    refute_receive {:began, _}, 50
    SystemsRuntime.Proc.send(holder.pid, :commit)
    assert {:ok, :ok} = SystemsRuntime.Task.await(holder, :infinity)
    assert {:ok, "durable"} = SystemsRuntime.Task.await(caller, :infinity)
    assert {:ok, stored} = Compute.group_workload(group)
    assert Map.has_key?(stored["active_operations"], "durable")

    assert {:ok, "durable"} =
             SalixWeb.GroupStationLifecycle.begin_operation(group, "read",
               operation_id: "durable",
               mutating?: false
             )

    assert {:ok, %{"active_operation_count" => 1}} = Compute.group_workload(group)
  end

  test "finish_result strips inline_image_base64 and image_base64 before persisting lifecycle activity",
       %{group_id: group_id} do
    assert {:ok, op_id} =
             SalixWeb.GroupStationLifecycle.begin_operation(group_id, "computer_use",
               operation_id: "cu-sanitize-op",
               mutating?: true
             )

    assert is_binary(op_id) and op_id != ""

    sentinel_inline = "SENTINEL_INLINE_SCREENSHOT_BASE64_DO_NOT_PERSIST"
    sentinel_read = "SENTINEL_READ_IMAGE_BASE64_DO_NOT_PERSIST"

    payload =
      {:ok,
       %{
         "ok" => true,
         "image_path" => "capture-1.jpg",
         "inline_image_base64" => sentinel_inline,
         "image_base64" => sentinel_read,
         "nested" => %{"inline_image_base64" => sentinel_inline}
       }}

    # Caller still receives the unmodified RPC result (for ScreenshotCache pre-priming).
    assert ^payload = SalixWeb.EnvDispatch.finish_result(group_id, op_id, payload)

    assert {:ok, %{"last_operation_result" => last_op} = record} =
             Compute.group_workload(group_id)

    assert is_map(last_op) and map_size(last_op) > 0
    last_op_serialized = inspect(last_op)
    refute last_op_serialized =~ sentinel_inline
    refute last_op_serialized =~ sentinel_read
    refute last_op_serialized =~ "inline_image_base64"
    refute last_op_serialized =~ "image_base64"
    refute inspect(record) =~ sentinel_inline
    refute inspect(record) =~ sentinel_read
  end

  defp concurrent(count, fun) when is_integer(count),
    do: concurrent(Enum.to_list(1..count), fun)

  defp concurrent(items, fun) do
    parent = SystemsRuntime.Proc.self()

    tasks =
      Enum.map(items, fn item ->
        SystemsRuntime.Task.async(fn ->
          SystemsRuntime.Proc.send(parent, {:ready, SystemsRuntime.Proc.self()})

          SystemsRuntime.Proc.receive do
            :go -> fun.(item)
          end
        end)
      end)

    pids =
      Enum.map(tasks, fn _task ->
        SystemsRuntime.Proc.receive do
          {:ready, pid} -> pid
        end
      end)

    Enum.each(pids, &send(&1, :go))
    Enum.map(tasks, &SystemsRuntime.Task.await(&1, :infinity))
  end

  defp ready_record(tenant_id, group_id, registration_id) do
    %{
      "tenant_id" => tenant_id,
      "group_id" => group_id,
      "schema_version" => 1,
      "provider" => "agent_vmm",
      "provider_resource_name" => "cloud-vm-#{group_id}",
      "provider_resource_id" => registration_id,
      "env_id" => "env-#{group_id}",
      "device_id" => "device-#{group_id}",
      "connector_id" => "connector-#{group_id}",
      "alias" => "cloud-vm",
      "status" => "ready",
      "rollout_state" => "ready",
      "ready_at" => SystemsClock.system_time(:millisecond),
      "active_operation_count" => 0,
      "active_operations" => %{}
    }
  end

  defp connect_host!(tenant, registration_id) do
    {:ok, pool} =
      Compute.create_pool(%{
        id: "host-pool-" <> registration_id,
        tenant_id: tenant,
        name: "Host",
        region: "local",
        provider_policy: %{"providers" => ["agent_vmm"]},
        capabilities: ["runtime_exec"]
      })

    {:ok, environment} =
      Compute.create_environment(%{
        id: "host-project-" <> registration_id,
        tenant_id: tenant,
        owner_type: "project",
        owner_id: "project-" <> registration_id,
        pool_id: pool.id
      })

    {:ok, _binding} =
      Compute.create_provider_binding(%{
        id: "host-binding-" <> registration_id,
        pool_id: pool.id,
        environment_id: environment.id,
        provider: "agent_vmm",
        provider_ref: registration_id
      })

    Repo.update_all(from(r in AgentVMM.Registration, where: r.id == ^registration_id),
      set: [status: "ready", desired_enabled: true]
    )

    assert {:ok, :ok} =
             AgentVMM.observe_registration(registration_id, "gateway-test", %{
               "connectionEpoch" => "7",
               "inventoryWatermark" => 0,
               "inventory" => []
             })
  end
end
