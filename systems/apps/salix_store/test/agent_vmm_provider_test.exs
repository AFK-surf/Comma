defmodule SalixStore.AgentVMMProviderTest do
  require SystemsRuntime.Proc

  use SystemsClock.Case, async: false

  use SystemsClock.Test, scope: ["Elixir.SalixStore"]
  import Ecto.Query

  alias SalixStore.{AgentVMM, Compute, Repo}

  setup do
    Repo.query!("""
    DO $$
    BEGIN
      DELETE FROM agent_vmm_audit_events;
      DELETE FROM agent_vmm_registration_observations;
      DELETE FROM agent_vmm_sessions;
      DELETE FROM agent_vmm_registrations;
      DELETE FROM coding_sandbox_attachments;
      DELETE FROM compute_commands;
      DELETE FROM compute_grants;
      DELETE FROM compute_runtime_inputs;
      DELETE FROM compute_runtime_instances;
      DELETE FROM external_worker_bindings;
      DELETE FROM external_worker_operations;
      DELETE FROM service_routes;
      DELETE FROM service_exports;
      DELETE FROM service_imports;
      DELETE FROM compute_workloads;
      DELETE FROM compute_allocations;
      DELETE FROM compute_provider_bindings;
      DELETE FROM compute_environments;
      DELETE FROM compute_pools;
    END $$;
    """)

    :ok
  end

  test "reenabling an enrolled registration preserves credentials and accepts reconnection" do
    credential = String.duplicate("b", 32)

    assert {:ok, registration} =
             SalixStore.AgentVMMFixtures.registration(%{
               id: "resume-registration",
               tenant_id: "tenant",
               group_id: "group",
               device_id: "device",
               credential: credential
             })

    assert {:ok, disabled} =
             AgentVMM.configure_registration(registration.id, registration.revision, false)

    assert {:ok, pending} =
             AgentVMM.configure_registration(registration.id, disabled.revision, true)

    assert pending.status == "ready"
    enrolled = pending

    assert {:ok, disabled} =
             AgentVMM.configure_registration(registration.id, enrolled.revision, false)

    hello = %{"connectionEpoch" => "1", "inventoryWatermark" => 0, "inventory" => []}

    assert {:error, :registration_inactive} =
             AgentVMM.observe_registration(registration.id, "gateway", hello)

    assert {:ok, resumed} =
             AgentVMM.configure_registration(registration.id, disabled.revision, true)

    assert :ok = AgentVMM.authenticate_registration(registration.id, credential)
    assert {:ok, :ok} = AgentVMM.observe_registration(registration.id, "gateway", hello)
    assert resumed.status == "ready"

    assert {:ok, revoked} =
             AgentVMM.revoke_registration("tenant", registration.id, resumed.revision)

    assert {:error, :revision_conflict} =
             AgentVMM.configure_registration(registration.id, revoked.revision, true)
  end

  test "distinct Project Registrations on one Host keep separate authority" do
    attrs = %{
      id: "registration-a",
      tenant_id: "tenant",
      group_id: "group-a",
      device_id: "shared-device",
      credential: String.duplicate("a", 32)
    }

    assert {:ok, registration_a} = SalixStore.AgentVMMFixtures.registration(attrs)

    assert {:error, :already_exists} =
             SalixStore.AgentVMMFixtures.registration(%{
               attrs
               | id: "registration-a-retry",
                 credential: String.duplicate("c", 32)
             })

    assert {:ok, registration_b} =
             SalixStore.AgentVMMFixtures.registration(%{
               attrs
               | id: "registration-b",
                 group_id: "group-b",
                 credential: String.duplicate("b", 32)
             })

    assert Repo.aggregate(AgentVMM.Registration, :count) == 2

    assert {:ok, revoked_a} =
             AgentVMM.revoke_registration("tenant", registration_a.id, registration_a.revision)

    assert revoked_a.status == "revoked"
    assert Repo.get!(AgentVMM.Registration, registration_b.id).status == registration_b.status
    assert Repo.get!(AgentVMM.Registration, registration_b.id).revision == registration_b.revision
  end

  test "registration is Provider-private and revoke fences the referenced Compute generation" do
    {:ok, registration} =
      SalixStore.AgentVMMFixtures.registration(%{
        id: "registration",
        tenant_id: "tenant",
        group_id: "group",
        device_id: "device",
        credential: String.duplicate("a", 32)
      })

    Repo.update_all(AgentVMM.Registration, set: [status: "ready", desired_enabled: true])

    {:ok, pool} =
      Compute.create_pool(%{
        id: "pool",
        tenant_id: "tenant",
        name: "default",
        region: "local",
        provider_policy: %{"providers" => ["agent_vmm"]}
      })

    {:ok, environment} =
      Compute.create_environment(%{
        id: "environment",
        tenant_id: "tenant",
        owner_type: "project",
        owner_id: "project",
        pool_id: pool.id
      })

    {:ok, binding} =
      Compute.create_provider_binding(%{
        id: "binding",
        pool_id: pool.id,
        environment_id: environment.id,
        provider: "agent_vmm",
        provider_ref: registration.id,
        generation: 1
      })

    make_registration_available(registration.id, "90")

    {:ok, _allocation} =
      Compute.allocate(%{
        id: "allocation",
        environment_id: environment.id,
        provider_binding_id: binding.id,
        generation: 1
      })

    {1, _} =
      Repo.update_all(
        from(a in Compute.Allocation, where: a.id == "allocation"),
        set: [status: "ready"]
      )

    assert {:ok, :ok} =
             AgentVMM.observe_registration(registration.id, "gateway", %{
               "connectionEpoch" => "91",
               "inventoryWatermark" => 0,
               "inventory" => []
             })

    assert AgentVMM.connected?(registration.id)

    ready = %{
      "allocationId" => "allocation",
      "revision" => "1",
      "state" => "ALLOCATION_STATE_READY"
    }

    draining = Map.put(ready, "state", "ALLOCATION_STATE_DRAINING")
    residual = Map.put(ready, "allocationId", "unknown-allocation")
    fillers = Enum.map(1..64, &Map.put(residual, "allocationId", "residual-#{&1}"))

    # Inventory is disposable: a contradictory duplicate is dropped, unknown
    # entries are residual Host facts, entries past the per-request bound wait
    # for a later observation, and an unusable embedded observation is not
    # stored. None of them blocks the hello or the renewal.
    for {epoch, inventory, observation} <- [
          {"92", [ready, draining], nil},
          {"93", [residual, Map.delete(ready, "allocationId")], "not-an-observation"},
          {"94", fillers ++ [draining], %{"sequence" => "0"}}
        ] do
      Repo.update_all(from(r in AgentVMM.Registration, where: r.id == ^registration.id),
        set: [authorization_expires_at: DateTime.add(SystemsClock.utc_now(), 60, :second)]
      )

      hello = %{"connectionEpoch" => epoch, "inventoryWatermark" => 0, "inventory" => inventory}
      hello = if observation, do: Map.put(hello, "observation", observation), else: hello

      assert {:ok, :ok} = AgentVMM.observe_registration(registration.id, "gateway", hello)
      assert Repo.get!(Compute.Allocation, "allocation").status == "ready"

      assert Repo.get!(AgentVMM.Registration, registration.id).current_connection_epoch ==
               epoch

      refute Repo.get(AgentVMM.RegistrationObservation, registration.id)

      assert DateTime.diff(
               Repo.get!(AgentVMM.Registration, registration.id).authorization_expires_at,
               SystemsClock.utc_now()
             ) > 86_400
    end

    assert {:ok, :ok} =
             AgentVMM.observe_registration(registration.id, "gateway", %{
               "connectionEpoch" => "1",
               "inventoryWatermark" => 1,
               "inventory" => [
                 %{
                   "allocationId" => "allocation",
                   "revision" => "1",
                   "state" => "ALLOCATION_STATE_READY"
                 }
               ]
             })

    assert Repo.get!(Compute.Allocation, "allocation").status == "ready"

    allocation = Repo.get!(Compute.Allocation, "allocation")

    {:ok, workload} =
      Compute.create_workload(%{
        id: "workload",
        environment_id: environment.id,
        allocation_id: allocation.id,
        kind: "meeting_runtime",
        generation: allocation.generation
      })

    deadline = DateTime.add(SystemsClock.utc_now(), 60, :second)

    for {id, classification} <- [{"side", "side_effecting"}, {"read", "read_only"}] do
      assert {:ok, _} =
               Compute.enqueue_command(%{
                 id: id,
                 allocation_id: allocation.id,
                 workload_id: workload.id,
                 request_id: id,
                 kind: id,
                 classification: classification,
                 target_generation: allocation.generation,
                 target_revision: allocation.revision,
                 connection_epoch: "0",
                 payload: %{
                   "workload_generation" => workload.generation,
                   "command_json" => %{"commandId" => id}
                 },
                 deadline_at: deadline
               })

      assert {:ok, %{id: ^id}} =
               AgentVMM.claim_registration_command(registration.id, "gateway", "1")
    end

    assert {:ok, :ok} =
             AgentVMM.observe_registration(registration.id, "gateway-next", %{
               "connectionEpoch" => "2",
               "inventoryWatermark" => 2,
               "inventory" => [
                 %{
                   "allocationId" => "allocation",
                   "revision" => "2",
                   "state" => "ALLOCATION_STATE_READY"
                 }
               ]
             })

    assert {:ok, %{settled: 2}} = AgentVMM.settle_disconnected_commands(32)
    assert Repo.get!(Compute.Command, "side").status == "unknown_outcome"
    assert Repo.get!(Compute.Command, "read").status == "pending"

    assert {:ok, :ok} =
             AgentVMM.observe_registration(registration.id, "gateway-stale-inventory", %{
               "connectionEpoch" => "3",
               "inventoryWatermark" => 3,
               "inventory" => [
                 %{
                   "allocationId" => "allocation",
                   "revision" => "1",
                   "state" => "ALLOCATION_STATE_READY"
                 }
               ]
             })

    assert Repo.get!(Compute.Allocation, "allocation").provider_observation[
             "allocation_revision"
           ] == 2

    assert {:ok, disabled} = AgentVMM.configure_registration(registration.id, 1, false)
    assert disabled.status == "disabled"
    assert disabled.desired_enabled == false
    assert Repo.get!(Compute.ProviderBinding, binding.id).status == "disabled"
    assert Repo.get!(Compute.Allocation, "allocation").status == "draining"
    assert Repo.get!(Compute.Environment, environment.id).desired_state == "ready"

    assert {:ok, revoked} = AgentVMM.revoke_registration("tenant", registration.id, 2)
    assert revoked.status == "revoked"
    # Registration seals authority immediately; provider projections do not own it.
    assert {:error, :revision_conflict} =
             AgentVMM.configure_registration(registration.id, revoked.revision, true)

    assert {:error, :registration_inactive} =
             AgentVMM.observe_registration(registration.id, "gateway", %{
               "connectionEpoch" => "4",
               "inventoryWatermark" => 0,
               "inventory" => []
             })

    assert {:ok, %{unknown_outcome: 0, pending: 0}} =
             AgentVMM.mark_connection_lost(registration.id, "gateway-stale-inventory", "3")

    assert {:ok, _} = SalixStore.ComputeWorkloadDeletion.retire_revoked()
    retired = Repo.get!(Compute.Allocation, "allocation")
    assert retired.status == "released"
    assert retired.provider_observation["cloud_retired"]
    assert retired.provider_observation["data_deleted"] != true
    assert Repo.get!(Compute.Environment, environment.id).desired_state == "ready"
    assert Repo.get!(Compute.Environment, environment.id).generation == 1
    assert {:ok, %{settled: 0, release_retries: 0}} = AgentVMM.settle_expired_commands()

    release =
      Repo.get_by!(Compute.Command, allocation_id: "allocation", kind: "allocation.release")

    assert release.status == "cancelled"
  end

  test "reconnect preserves the current durable allocation" do
    {:ok, registration} =
      SalixStore.AgentVMMFixtures.registration(%{
        id: "registration",
        tenant_id: "tenant",
        group_id: "group",
        device_id: "device",
        credential: String.duplicate("a", 32)
      })

    Repo.update_all(AgentVMM.Registration, set: [status: "ready", desired_enabled: true])

    {:ok, pool} =
      Compute.create_pool(%{
        id: "pool",
        tenant_id: "tenant",
        name: "default",
        region: "local",
        provider_policy: %{"providers" => ["agent_vmm"]}
      })

    {:ok, environment} =
      Compute.create_environment(%{
        id: "environment",
        tenant_id: "tenant",
        owner_type: "project",
        owner_id: "project",
        pool_id: pool.id
      })

    {:ok, binding} =
      Compute.create_provider_binding(%{
        id: "binding",
        pool_id: pool.id,
        environment_id: environment.id,
        provider: "agent_vmm",
        provider_ref: registration.id,
        generation: 1
      })

    make_registration_available(registration.id, "90")

    {:ok, _allocation} =
      Compute.allocate(%{
        id: "allocation",
        environment_id: environment.id,
        provider_binding_id: binding.id,
        generation: 1
      })

    assert {:ok, :ok} =
             AgentVMM.observe_registration(registration.id, "gateway", %{
               "connectionEpoch" => "1",
               "inventoryWatermark" => 1,
               "inventory" => [
                 %{
                   "allocationId" => "allocation",
                   "revision" => "1",
                   "state" => "ALLOCATION_STATE_READY"
                 }
               ]
             })

    assert {:error, :stale_connection} =
             AgentVMM.observe_registration(registration.id, "gateway-replay", %{
               "connectionEpoch" => "1",
               "inventoryWatermark" => 1,
               "inventory" => [
                 %{
                   "allocationId" => "allocation",
                   "revision" => "1",
                   "state" => "ALLOCATION_STATE_READY"
                 }
               ]
             })

    allocation = Repo.get!(Compute.Allocation, "allocation")
    allocation_revision = allocation.provider_observation["allocation_revision"]

    inventory = %{
      "allocationId" => allocation.id,
      "revision" => Integer.to_string(allocation_revision),
      "state" => "ALLOCATION_STATE_READY"
    }

    assert {:ok, :ok} =
             AgentVMM.observe_registration(registration.id, "gateway-next", %{
               "connectionEpoch" => "2",
               "inventoryWatermark" => 2,
               "inventory" => [inventory]
             })

    reconnected = Repo.get!(Compute.Allocation, allocation.id)
    assert reconnected.status == "ready"
    assert reconnected.generation == allocation.generation
    assert reconnected.provider_observation["allocation_revision"] == allocation_revision

    assert {:ok, :ok} =
             AgentVMM.observe_registration(registration.id, "gateway-next-2", %{
               "connectionEpoch" => "3",
               "inventoryWatermark" => 3,
               "inventory" => []
             })

    assert AgentVMM.connected?(registration.id)
    assert Repo.get!(Compute.Allocation, allocation.id).status == "ready"

    Repo.update_all(from(a in Compute.Allocation, where: a.id == ^allocation.id),
      set: [status: "released"]
    )

    assert {:ok, :ok} =
             AgentVMM.observe_registration(registration.id, "gateway-after-release", %{
               "connectionEpoch" => "4",
               "inventoryWatermark" => 4,
               "inventory" => [inventory]
             })

    assert Repo.get!(Compute.Allocation, allocation.id).status == "released"
  end

  test "registration_workspace_authorized?/1 fails closed for Team registrations when compute authority module is unavailable" do
    SystemsRuntime.Test.put_env(
      :salix_store,
      :compute_authority_mod,
      :r5_nonexistent_compute_authority_module
    )

    team_reg = %SalixStore.AgentVMM.Registration{
      surface: "comma",
      workspace_binding_version: 2
    }

    personal_reg = %SalixStore.AgentVMM.Registration{
      surface: "comma",
      workspace_binding_version: nil
    }

    refute AgentVMM.registration_workspace_authorized?(team_reg)
    assert AgentVMM.registration_workspace_authorized?(personal_reg)
  end

  defp make_registration_available(registration_id, epoch) do
    assert {:ok, :ok} =
             AgentVMM.observe_registration(registration_id, "bootstrap-gateway", %{
               "connectionEpoch" => epoch,
               "inventoryWatermark" => 0,
               "inventory" => []
             })
  end
end
