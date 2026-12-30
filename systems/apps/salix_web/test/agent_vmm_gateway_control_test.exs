defmodule SalixWeb.AgentVMMGatewayControlTest do
  use SystemsClock.Case, async: false

  import Ecto.Query

  alias SalixStore.{AgentVMM, AgentVMMGatewayControl, Compute, Repo}

  @token String.duplicate("enroll-", 4)
  @connection_epoch "9223372036854775808"

  setup do
    Repo.query!("""
    DO $$
    BEGIN
      DELETE FROM agent_vmm_audit_events;
      DELETE FROM agent_vmm_membership_credentials;
      DELETE FROM agent_vmm_registration_observations;
      DELETE FROM agent_vmm_route_capabilities;
      DELETE FROM agent_vmm_sessions;
      DELETE FROM agent_vmm_registrations;
      DELETE FROM agent_vmm_trust_anchors;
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

    {:ok, _} =
      SalixStore.AgentVMMFixtures.registration(%{
        id: "registration",
        tenant_id: "tenant",
        group_id: "group",
        device_id: "device",
        credential: @token,
        desired_enabled: true
      })

    {:ok, _} =
      Compute.create_pool(%{
        id: "pool",
        tenant_id: "tenant",
        name: "Agent VMM",
        region: "local",
        capabilities: ["runtime_exec"],
        provider_policy: %{"providers" => ["agent_vmm"]}
      })

    {:ok, _} =
      Compute.create_environment(%{
        id: "environment",
        tenant_id: "tenant",
        owner_type: "project",
        owner_id: "project",
        pool_id: "pool"
      })

    {:ok, _} =
      Compute.create_provider_binding(%{
        id: "binding",
        pool_id: "pool",
        environment_id: "environment",
        provider: "agent_vmm",
        provider_ref: "registration"
      })

    :ok
  end

  test "credential authentication and opaque connection fencing" do
    credential = Base.encode64(@token)

    assert request("/v1/compute/authenticate", %{
             "registration_id" => "registration",
             "credential_b64" => credential
           }).status == 200

    rejected_credential =
      request("/v1/compute/authenticate", %{
        "registration_id" => "registration",
        "credential_b64" => Base.encode64("wrong credential")
      })

    assert rejected_credential.status == 401

    assert Jason.decode!(rejected_credential.resp_body)["error"] ==
             "registration_credential_rejected"

    hello = %{
      "registrationId" => "registration",
      "connectionEpoch" => "7",
      "inventoryWatermark" => "4",
      "inventory" => []
    }

    assert request("/v1/compute/connections/observe", %{"hello_b64" => encode_json(hello)}).status ==
             200

    registration = Repo.get!(AgentVMM.Registration, "registration")
    assert registration.current_gateway_instance_id == "gateway-a"
    assert registration.current_connection_epoch == "7"

    replacement = put_in(hello["connectionEpoch"], "2")

    assert request("/v1/compute/connections/observe", %{
             "hello_b64" => encode_json(replacement)
           }).status == 200

    assert Repo.get!(AgentVMM.Registration, "registration").current_connection_epoch == "2"

    now = SystemsClock.utc_now() |> DateTime.to_unix(:millisecond) |> Integer.to_string()

    observation = %{
      "sequence" => "2",
      "observedUnixMillis" => now,
      "capacity" => %{},
      "health" => %{"status" => "healthy", "components" => []},
      "usage" => %{"stale" => false},
      "inventoryWatermark" => "4",
      "inventoryObservedUnixMillis" => now
    }

    renewal = %{"connectionEpoch" => "2", "observation" => observation}

    assert request("/v1/compute/connections/observation", %{
             "registration_id" => "registration",
             "renewal_b64" => encode_json(renewal)
           }).status == 200

    stored = Repo.get!(AgentVMM.RegistrationObservation, "registration")
    assert stored.observation_sequence == 2
    assert stored.health_status == "healthy"

    assert request("/v1/compute/connections/observation", %{
             "registration_id" => "registration",
             "renewal_b64" => encode_json(renewal)
           }).status == 409

    assert request("/v1/compute/connections/observation", %{
             "registration_id" => "registration",
             "renewal_b64" => encode_json(put_in(renewal["connectionEpoch"], "7"))
           }).status == 409

    # Observation is disposable health data: unknown or out-of-bound fields
    # degrade one by one instead of rejecting the whole observation.
    skewed = SystemsClock.utc_now() |> DateTime.add(-3600) |> DateTime.to_unix(:millisecond)

    degraded_observation =
      renewal
      |> put_in(["observation", "sequence"], "3")
      |> put_in(["observation", "observedUnixMillis"], Integer.to_string(skewed))
      |> put_in(["observation", "capacity"], %{"maxEgressMode" => "EGRESS_MODE_FUTURE"})
      |> put_in(["observation", "health", "components"], [
        %{"component" => "vmmd", "status" => "healthy"},
        %{"component" => "future-component", "status" => "healthy"}
      ])

    assert request("/v1/compute/connections/observation", %{
             "registration_id" => "registration",
             "renewal_b64" => encode_json(degraded_observation)
           }).status == 200

    degraded = Repo.get!(AgentVMM.RegistrationObservation, "registration")
    assert degraded.observation_sequence == 3
    assert degraded.health_components == %{"vmmd" => "healthy"}
    assert degraded.capacity["max_egress_mode"] == nil
    assert degraded.observed_at == degraded.received_at

    # An unusable observation is not stored, but the live connection still
    # renews authorization.
    Repo.update_all(AgentVMM.Registration,
      set: [authorization_expires_at: DateTime.add(SystemsClock.utc_now(), 60, :second)]
    )

    unusable =
      request("/v1/compute/connections/observation", %{
        "registration_id" => "registration",
        "renewal_b64" => encode_json(put_in(renewal, ["observation", "sequence"], "0"))
      })

    assert unusable.status == 422
    assert Jason.decode!(unusable.resp_body)["error"] == "invalid_observation"
    assert Repo.get!(AgentVMM.RegistrationObservation, "registration").observation_sequence == 3

    assert DateTime.diff(
             Repo.get!(AgentVMM.Registration, "registration").authorization_expires_at,
             SystemsClock.utc_now()
           ) > 86_400

    assert request("/v1/compute/connections/observe", %{
             "hello_b64" => encode_json(replacement)
           }).status == 409

    assert request("/v1/compute/commands/claim", %{
             "registration_id" => "registration",
             "connection_epoch" => "2"
           }).status == 204

    for invalid <- ["0", "01", "18446744073709551616", 3] do
      invalid_hello = put_in(hello["connectionEpoch"], invalid)

      assert request("/v1/compute/connections/observe", %{
               "hello_b64" => encode_json(invalid_hello)
             }).status == 422
    end

    # Inactive authority keeps its own error code instead of invalid_observation.
    inactive_error = fn epoch ->
      response =
        request("/v1/compute/connections/observe", %{
          "hello_b64" => encode_json(put_in(hello["connectionEpoch"], epoch))
        })

      {response.status, Jason.decode!(response.resp_body)["error"]}
    end

    Repo.update_all(AgentVMM.Registration,
      set: [authorization_expires_at: DateTime.add(SystemsClock.utc_now(), -1, :second)]
    )

    assert inactive_error.("11") == {403, "authorization_expired"}

    Repo.update_all(AgentVMM.Registration,
      set: [
        authorization_expires_at: DateTime.add(SystemsClock.utc_now(), 60, :second),
        desired_enabled: false
      ]
    )

    assert inactive_error.("12") == {403, "registration_inactive"}
  end

  test "registration authentication reports a transient database fault as unavailable" do
    Repo.query!("ALTER TABLE agent_vmm_registrations RENAME TO agent_vmm_registrations_tmp")

    on_exit(fn ->
      Repo.query!("ALTER TABLE agent_vmm_registrations_tmp RENAME TO agent_vmm_registrations")
    end)

    response =
      request("/v1/compute/authenticate", %{
        "registration_id" => "registration",
        "credential_b64" => Base.encode64("credential")
      })

    assert response.status == 503

    assert Jason.decode!(response.resp_body)["error"] ==
             "registration_authentication_unavailable"
  end

  test "stale host inventory cannot revive an allocation after Environment drain" do
    Repo.update_all(AgentVMM.Registration,
      set: [status: "ready", desired_enabled: true]
    )

    assert {:ok, :ok} =
             AgentVMM.observe_registration("registration", "gateway-a", %{
               "connectionEpoch" => "8",
               "inventoryWatermark" => 0,
               "inventory" => []
             })

    environment = Repo.get!(Compute.Environment, "environment")

    {:ok, allocation} =
      Compute.allocate(%{
        id: "draining-allocation",
        environment_id: environment.id,
        provider_binding_id: "binding",
        generation: 1
      })

    {:ok, allocation} =
      Compute.observe_allocation(allocation.id, allocation.revision, 1, "ready", "succeeded")

    assert {:ok, _environment} =
             Compute.update_environment_intent(environment.id, environment.revision, %{
               desired_state: "draining"
             })

    assert Repo.get!(Compute.Allocation, allocation.id).status == "draining"

    hello = %{
      "registrationId" => "registration",
      "connectionEpoch" => "9",
      "inventoryWatermark" => "1",
      "inventory" => [
        %{"allocationId" => allocation.id, "revision" => "1", "state" => "ALLOCATION_STATE_READY"}
      ]
    }

    assert request("/v1/compute/connections/observe", %{"hello_b64" => encode_json(hello)}).status ==
             200

    stale = Repo.get!(Compute.Allocation, allocation.id)
    assert stale.status == "draining"
    assert stale.operation_outcome == "succeeded"

    release = claim_command!("9")
    assert Map.has_key?(release, "releaseAllocation")
    assert release["releaseAllocation"]["allocationId"] == allocation.id
  end

  test "a released allocation remains admissible without being revived" do
    Repo.update_all(AgentVMM.Registration,
      set: [status: "ready", desired_enabled: true]
    )

    assert {:ok, :ok} =
             AgentVMM.observe_registration("registration", "gateway-a", %{
               "connectionEpoch" => "10",
               "inventoryWatermark" => 0,
               "inventory" => []
             })

    environment = Repo.get!(Compute.Environment, "environment")

    {:ok, allocation} =
      Compute.allocate(%{
        id: "released-allocation",
        environment_id: environment.id,
        provider_binding_id: "binding",
        generation: 1
      })

    {:ok, allocation} =
      Compute.observe_allocation(allocation.id, allocation.revision, 1, "ready", "succeeded")

    {:ok, _released} =
      Compute.observe_allocation(allocation.id, allocation.revision, 1, "released", "succeeded")

    assert {:ok, :ok} =
             AgentVMM.observe_registration("registration", "gateway-b", %{
               "connectionEpoch" => "11",
               "inventoryWatermark" => 1,
               "inventory" => [
                 %{
                   "allocationId" => allocation.id,
                   "revision" => 3,
                   "state" => "ALLOCATION_STATE_RETAINED"
                 }
               ]
             })

    assert Repo.get!(Compute.Allocation, allocation.id).status == "released"

    assert AgentVMM.connected?("registration")
  end

  test "a released allocation is terminal for workload, observation, reconciliation, and claim" do
    Repo.update_all(AgentVMM.Registration, set: [status: "ready", desired_enabled: true])

    assert {:ok, :ok} =
             AgentVMM.observe_registration("registration", "gateway-a", %{
               "connectionEpoch" => "12",
               "inventoryWatermark" => 0,
               "inventory" => []
             })

    environment = Repo.get!(Compute.Environment, "environment")

    {:ok, allocation} =
      Compute.allocate(%{
        id: "terminal-allocation",
        environment_id: environment.id,
        provider_binding_id: "binding",
        generation: environment.generation
      })

    {:ok, allocation} =
      Compute.observe_allocation(
        allocation.id,
        allocation.revision,
        allocation.generation,
        "ready",
        "succeeded"
      )

    {:ok, workload} =
      Compute.create_workload(%{
        id: "terminal-workload",
        environment_id: environment.id,
        allocation_id: allocation.id,
        kind: "meeting_runtime",
        generation: environment.generation
      })

    {:ok, released} =
      Compute.observe_allocation(
        allocation.id,
        allocation.revision,
        allocation.generation,
        "released",
        "succeeded"
      )

    assert {:error, :allocation_released} =
             Compute.create_workload(%{
               id: "revived-workload",
               environment_id: environment.id,
               allocation_id: released.id,
               kind: "meeting_runtime",
               generation: environment.generation
             })

    assert {:error, :allocation_released} =
             Compute.observe_allocation(
               released.id,
               released.revision,
               released.generation,
               "ready",
               "succeeded"
             )

    assert {:error, :allocation_released} =
             SalixEnv.ComputeProviders.AgentVMM.reconcile(released, workload)

    assert {:error, :allocation_released} =
             Compute.enqueue_command(%{
               id: "terminal-command",
               allocation_id: released.id,
               workload_id: workload.id,
               request_id: "terminal-command",
               kind: "observe",
               classification: "read_only",
               target_generation: released.generation,
               target_revision: released.revision,
               payload: %{"workload_generation" => workload.generation},
               deadline_at: DateTime.add(SystemsClock.utc_now(), 60, :second)
             })

    now = SystemsClock.utc_now()

    assert {1, nil} =
             Repo.insert_all(Compute.Command, [
               %{
                 id: "mixed-version-terminal-command",
                 allocation_id: released.id,
                 workload_id: workload.id,
                 request_id: "mixed-version-terminal-command",
                 operation_id: "mixed-version-terminal-command",
                 target_ref: workload.id,
                 kind: "observe",
                 classification: "read_only",
                 target_generation: released.generation,
                 target_revision: released.revision,
                 connection_epoch: "12",
                 status: "pending",
                 outcome: "pending",
                 payload: %{
                   "workload_generation" => workload.generation,
                   "command_json" => %{"commandId" => "mixed-version-terminal-command"}
                 },
                 evidence: %{},
                 deadline_at: DateTime.add(now, 60, :second),
                 release_incarnation: nil,
                 next_attempt_at: nil,
                 attempt_count: 0,
                 created_at: now,
                 updated_at: now
               }
             ])

    assert request("/v1/compute/commands/claim", %{
             "registration_id" => "registration",
             "connection_epoch" => "12"
           }).status == 204

    assert Repo.get!(Compute.Command, "mixed-version-terminal-command").status == "pending"
  end

  test "discarded inventory settles only an existing exact release obligation" do
    Repo.update_all(AgentVMM.Registration, set: [status: "ready", desired_enabled: true])

    assert {:ok, :ok} =
             AgentVMM.observe_registration("registration", "gateway-a", %{
               "connectionEpoch" => "14",
               "inventoryWatermark" => 0,
               "inventory" => []
             })

    environment = Repo.get!(Compute.Environment, "environment")

    {:ok, allocation} =
      Compute.allocate(%{
        id: "discarded-allocation",
        environment_id: environment.id,
        provider_binding_id: "binding",
        generation: environment.generation
      })

    {:ok, allocation} =
      Compute.observe_allocation(
        allocation.id,
        allocation.revision,
        allocation.generation,
        "ready",
        "succeeded"
      )

    {:ok, workload} =
      Compute.create_workload(%{
        id: "discarded-workload",
        environment_id: environment.id,
        allocation_id: allocation.id,
        kind: "meeting_runtime",
        generation: environment.generation
      })

    assert {:ok, _} = Compute.stop_workload(workload.id, workload.revision, "terminal")
    draining = Repo.get!(Compute.Allocation, allocation.id)
    Repo.delete_all(from(c in Compute.Command, where: c.allocation_id == ^allocation.id))

    discarded_inventory = fn epoch, watermark ->
      request("/v1/compute/connections/observe", %{
        "hello_b64" =>
          encode_json(%{
            "registrationId" => "registration",
            "connectionEpoch" => epoch,
            "inventoryWatermark" => watermark,
            "inventory" => [
              %{
                "allocationId" => allocation.id,
                "revision" => "9",
                "state" => "ALLOCATION_STATE_DISCARDED"
              }
            ]
          })
      })
    end

    assert discarded_inventory.("15", 1).status == 422
    assert Repo.get!(Compute.Allocation, allocation.id).status == "draining"
    refute Repo.get_by(Compute.Command, allocation_id: allocation.id)

    assert {:ok, :inserted} =
             Compute.backfill_release_obligation(allocation.id, SystemsClock.utc_now())

    obligation = Repo.get_by!(Compute.Command, allocation_id: allocation.id)
    assert obligation.target_revision == draining.revision
    assert discarded_inventory.("16", 1).status == 200

    released = Repo.get!(Compute.Allocation, allocation.id)
    settled = Repo.get!(Compute.Command, obligation.id)
    assert released.status == "released"
    assert settled.status == "succeeded"
    assert settled.evidence["reason"] == "authoritative_inventory_discarded"
  end

  test "same-generation stop remains immediately claimable after retained inventory" do
    Repo.update_all(AgentVMM.Registration, set: [status: "ready", desired_enabled: true])

    assert {:ok, :ok} =
             AgentVMM.observe_registration("registration", "gateway-a", %{
               "connectionEpoch" => "17",
               "inventoryWatermark" => 0,
               "inventory" => []
             })

    environment = Repo.get!(Compute.Environment, "environment")

    {:ok, allocation} =
      Compute.allocate(%{
        id: "retained-terminal-allocation",
        environment_id: environment.id,
        provider_binding_id: "binding",
        generation: environment.generation
      })

    {:ok, allocation} =
      Compute.observe_allocation(
        allocation.id,
        allocation.revision,
        allocation.generation,
        "ready",
        "succeeded"
      )

    {:ok, workload} =
      Compute.create_workload(%{
        id: "retained-terminal-workload",
        environment_id: environment.id,
        allocation_id: allocation.id,
        kind: "meeting_runtime",
        generation: environment.generation
      })

    assert {:ok, _} = Compute.stop_workload(workload.id, workload.revision, "terminal")
    obligation = Repo.get_by!(Compute.Command, allocation_id: allocation.id)

    assert request("/v1/compute/connections/observe", %{
             "hello_b64" =>
               encode_json(%{
                 "registrationId" => "registration",
                 "connectionEpoch" => "18",
                 "inventoryWatermark" => 1,
                 "inventory" => [
                   %{
                     "allocationId" => allocation.id,
                     "revision" => "8",
                     "state" => "ALLOCATION_STATE_RETAINED"
                   }
                 ]
               })
           }).status == 200

    retained = Repo.get!(Compute.Allocation, allocation.id)
    synchronized = Repo.get!(Compute.Command, obligation.id)
    assert retained.status == "draining"
    assert retained.provider_observation["allocation_state"] == "retained"
    assert synchronized.target_revision == retained.revision

    claimed = claim_command!("18")
    assert claimed["commandId"] == obligation.id
    assert Map.has_key?(claimed, "releaseAllocation")
  end

  test "identical authoritative inventory advances only connection observation" do
    Repo.update_all(AgentVMM.Registration, set: [status: "ready", desired_enabled: true])

    assert {:ok, :ok} =
             AgentVMM.observe_registration("registration", "gateway-bootstrap", %{
               "connectionEpoch" => "20",
               "inventoryWatermark" => 0,
               "inventory" => []
             })

    environment = Repo.get!(Compute.Environment, "environment")

    {:ok, allocation} =
      Compute.allocate(%{
        id: "stable-inventory-allocation",
        environment_id: environment.id,
        provider_binding_id: "binding",
        generation: environment.generation
      })

    {:ok, allocation} =
      Compute.observe_allocation(
        allocation.id,
        allocation.revision,
        allocation.generation,
        "ready",
        "succeeded",
        %{"allocation_revision" => 7, "allocation_state" => "ready"},
        merge_provider_observation: true
      )

    inventory = [
      %{
        "allocationId" => allocation.id,
        "revision" => "7",
        "state" => "ALLOCATION_STATE_READY"
      }
    ]

    for {epoch, watermark} <- [{"21", "1"}, {"22", "2"}] do
      assert request("/v1/compute/connections/observe", %{
               "hello_b64" =>
                 encode_json(%{
                   "registrationId" => "registration",
                   "connectionEpoch" => epoch,
                   "inventoryWatermark" => watermark,
                   "inventory" => inventory
                 })
             }).status == 200

      assert Repo.get!(Compute.Allocation, allocation.id).revision == allocation.revision
      assert Repo.get!(AgentVMM.Registration, "registration").current_connection_epoch == epoch
    end

    changed = put_in(hd(inventory)["revision"], "8")

    assert request("/v1/compute/connections/observe", %{
             "hello_b64" =>
               encode_json(%{
                 "registrationId" => "registration",
                 "connectionEpoch" => "23",
                 "inventoryWatermark" => "3",
                 "inventory" => [changed]
               })
           }).status == 200

    assert Repo.get!(Compute.Allocation, allocation.id).revision == allocation.revision + 1
  end

  test "a pending ensure cannot be claimed after its workload stops" do
    Repo.update_all(AgentVMM.Registration, set: [status: "ready", desired_enabled: true])

    assert {:ok, :ok} =
             AgentVMM.observe_registration("registration", "gateway-a", %{
               "connectionEpoch" => @connection_epoch,
               "inventoryWatermark" => 0,
               "inventory" => []
             })

    environment = Repo.get!(Compute.Environment, "environment")

    {:ok, allocation} =
      Compute.allocate(%{
        id: "stopped-ensure-allocation",
        environment_id: environment.id,
        provider_binding_id: "binding",
        generation: environment.generation
      })

    {:ok, workload} =
      Compute.create_workload(%{
        id: "stopped-ensure-workload",
        environment_id: environment.id,
        allocation_id: allocation.id,
        kind: "meeting_runtime",
        spec: resource_v2_spec(),
        generation: environment.generation
      })

    assert {:ok, %{outcome: :pending, command: command}} =
             SalixEnv.ComputeProviders.AgentVMM.allocate(allocation, workload, [])

    Repo.update_all(from(w in Compute.Workload, where: w.id == ^workload.id),
      set: [generation: workload.generation + 1]
    )

    assert request("/v1/compute/commands/claim", %{
             "registration_id" => "registration",
             "connection_epoch" => @connection_epoch
           }).status == 204

    Repo.update_all(from(w in Compute.Workload, where: w.id == ^workload.id),
      set: [generation: workload.generation]
    )

    assert {:ok, _stopped} = Compute.stop_workload(workload.id, workload.revision, "terminal")

    release = claim_command!()
    assert Map.has_key?(release, "releaseAllocation")
    assert release["commandId"] != command.id

    assert Repo.get!(Compute.Command, command.id).status == "pending"
  end

  test "a retired allocation obligation retries and releases only its exact reservation" do
    Repo.update_all(AgentVMM.Registration, set: [status: "ready", desired_enabled: true])

    assert {:ok, :ok} =
             AgentVMM.observe_registration("registration", "gateway-bootstrap", %{
               "connectionEpoch" => "30",
               "inventoryWatermark" => 0,
               "inventory" => []
             })

    environment = Repo.get!(Compute.Environment, "environment")

    {:ok, allocation} =
      Compute.allocate(%{
        id: "terminal-release-allocation",
        environment_id: environment.id,
        provider_binding_id: "binding",
        generation: environment.generation
      })

    {:ok, allocation} =
      Compute.observe_allocation(
        allocation.id,
        allocation.revision,
        allocation.generation,
        "ready",
        "succeeded",
        %{"allocation_revision" => 4, "allocation_state" => "ready"},
        merge_provider_observation: true
      )

    {:ok, workload} =
      Compute.create_workload(%{
        id: "terminal-release-workload",
        environment_id: environment.id,
        allocation_id: allocation.id,
        kind: "meeting_runtime",
        generation: environment.generation
      })

    assert {:ok, _stopped} = Compute.stop_workload(workload.id, workload.revision, "terminal")

    obligation =
      Repo.get_by!(Compute.Command,
        allocation_id: allocation.id,
        kind: "allocation.release"
      )

    assert obligation.workload_id == nil

    assert obligation.release_incarnation ==
             Compute.release_incarnation(allocation.id, allocation.generation)

    environment = Repo.get!(Compute.Environment, environment.id)

    assert {:ok, _draining_environment} =
             Compute.update_environment_intent(environment.id, environment.revision, %{
               desired_state: "draining"
             })

    environment = Repo.get!(Compute.Environment, environment.id)

    assert {:ok, ready_environment} =
             Compute.update_environment_intent(environment.id, environment.revision, %{
               desired_state: "ready"
             })

    {:ok, replacement} =
      Compute.allocate(%{
        id: "replacement-allocation",
        environment_id: ready_environment.id,
        provider_binding_id: "binding",
        generation: ready_environment.generation
      })

    Repo.update_all(from(w in Compute.Workload, where: w.id == ^workload.id),
      set: [
        allocation_id: replacement.id,
        desired_state: "ready",
        observed_state: "ready",
        generation: ready_environment.generation
      ]
    )

    assert request("/v1/compute/connections/observe", %{
             "hello_b64" =>
               encode_json(%{
                 "registrationId" => "registration",
                 "connectionEpoch" => "31",
                 "inventoryWatermark" => "1",
                 "inventory" => [
                   %{
                     "allocationId" => allocation.id,
                     "revision" => "5",
                     "state" => "ALLOCATION_STATE_RETAINED"
                   }
                 ]
               })
           }).status == 200

    retired = Repo.get!(Compute.Allocation, allocation.id)
    assert retired.status == "draining"
    assert retired.generation < ready_environment.generation

    Repo.update_all(from(c in Compute.Command, where: c.id == ^obligation.id),
      set: [deadline_at: DateTime.add(SystemsClock.utc_now(), -1, :second)]
    )

    settle_at = SystemsClock.utc_now()

    assert {:ok, %{settled: 1}} =
             AgentVMM.settle_expired_commands(32, settle_at)

    assert {:ok, %{release_retries: 1}} =
             AgentVMM.settle_expired_commands(32, DateTime.add(settle_at, 6, :second))

    refreshed = Repo.get!(Compute.Command, obligation.id)

    assert refreshed.id == obligation.id
    assert refreshed.request_id == obligation.request_id
    assert refreshed.release_incarnation == obligation.release_incarnation
    assert refreshed.workload_id == nil
    assert refreshed.status == "pending"
    assert DateTime.compare(refreshed.deadline_at, SystemsClock.utc_now()) == :gt
    assert refreshed.target_generation == retired.generation
    assert refreshed.target_revision == retired.revision

    release_command = claim_command!("31")
    assert release_command["commandId"] == refreshed.id

    claimed = Repo.get!(Compute.Command, refreshed.id)
    assert claimed.status == "admitted"
    assert claimed.allocation_id == allocation.id
    assert claimed.target_generation == allocation.generation

    assert commit_command(release_command, "COMMAND_OUTCOME_SUCCEEDED").status == 200

    settled = Repo.get!(Compute.Command, refreshed.id)
    released = Repo.get!(Compute.Allocation, allocation.id)
    current = Repo.get!(Compute.Allocation, replacement.id)
    current_workload = Repo.get!(Compute.Workload, workload.id)

    assert settled.status == "succeeded"
    assert released.status == "released"
    assert released.generation == allocation.generation
    assert current.status == replacement.status
    assert current.generation == ready_environment.generation
    assert current_workload.allocation_id == current.id

    assert Repo.aggregate(
             from(c in Compute.Command,
               where: c.allocation_id == ^retired.id and c.kind == "allocation.release"
             ),
             :count
           ) == 1
  end

  test "revoked registration cannot re-observe its binding or claim pending work" do
    Repo.update_all(AgentVMM.Registration,
      set: [status: "ready", desired_enabled: true]
    )

    hello = %{
      "registrationId" => "registration",
      "connectionEpoch" => "7",
      "inventoryWatermark" => "1",
      "inventory" => []
    }

    assert request("/v1/compute/connections/observe", %{"hello_b64" => encode_json(hello)}).status ==
             200

    environment = Repo.get!(Compute.Environment, "environment")

    {:ok, allocation} =
      Compute.allocate(%{
        id: "revoked-allocation",
        environment_id: environment.id,
        provider_binding_id: "binding",
        generation: 1
      })

    {:ok, workload} =
      Compute.create_workload(%{
        id: "revoked-workload",
        environment_id: environment.id,
        allocation_id: allocation.id,
        kind: "meeting_runtime",
        spec: resource_v2_spec(),
        capability_requirements: ["runtime_exec"],
        generation: 1
      })

    assert {:ok, %{outcome: :pending}} =
             SalixEnv.ComputeProviders.AgentVMM.allocate(allocation, workload, [])

    registration = Repo.get!(AgentVMM.Registration, "registration")

    assert {:ok, revoked} =
             AgentVMM.revoke_registration("tenant", registration.id, registration.revision)

    assert revoked.status == "revoked"
    assert Repo.get!(AgentVMM.Registration, "registration").status == "revoked"

    reconnect = put_in(hello["connectionEpoch"], "8")

    revoked_hello =
      request("/v1/compute/connections/observe", %{"hello_b64" => encode_json(reconnect)})

    assert revoked_hello.status == 403
    assert Jason.decode!(revoked_hello.resp_body)["error"] == "registration_inactive"

    assert Repo.get!(AgentVMM.Registration, "registration").status == "revoked"

    assert request("/v1/compute/commands/claim", %{
             "registration_id" => "registration",
             "connection_epoch" => "7"
           }).status == 403

    assert Repo.all(Compute.Command) |> Enum.map(& &1.status) |> Enum.uniq() == ["pending"]

    assert Repo.all(Compute.Command) |> Enum.map(& &1.kind) |> Enum.sort() ==
             ["allocation.ensure"]

    assert {:ok, _} = SalixStore.ComputeWorkloadDeletion.retire_revoked()
    assert Repo.get!(Compute.Allocation, allocation.id).status == "released"

    assert Repo.get!(Compute.Allocation, allocation.id).provider_observation["data_deleted"] !=
             true

    assert Repo.get!(Compute.Workload, workload.id).deletion == nil
    assert Repo.all(Compute.Command) |> Enum.map(& &1.status) |> Enum.uniq() == ["cancelled"]
  end

  test "allocation and Workload session close and reopen through the real control API" do
    Repo.update_all(AgentVMM.Registration,
      set: [status: "ready", desired_enabled: true]
    )

    assert {:ok, :ok} =
             AgentVMM.observe_registration("registration", "gateway-a", %{
               "connectionEpoch" => "1",
               "inventoryWatermark" => 0,
               "inventory" => []
             })

    environment = Repo.get!(Compute.Environment, "environment")

    {:ok, allocation} =
      Compute.allocate(%{
        id: "allocation",
        environment_id: environment.id,
        provider_binding_id: "binding",
        generation: 1
      })

    {:ok, workload} =
      Compute.create_workload(%{
        id: "workload",
        environment_id: environment.id,
        allocation_id: allocation.id,
        kind: "meeting_runtime",
        spec: resource_v2_spec(),
        capability_requirements: ["runtime_exec"],
        generation: 1
      })

    hello = %{
      "registrationId" => "registration",
      "connectionEpoch" => @connection_epoch,
      "inventoryWatermark" => "1",
      "inventory" => []
    }

    assert request("/v1/compute/connections/observe", %{
             "hello_b64" => encode_json(hello)
           }).status == 200

    assert Repo.get!(AgentVMM.Registration, "registration").current_connection_epoch ==
             @connection_epoch

    {:ok, credential} =
      Compute.WorkloadCredential.issue(workload.id, nil, ["runtime"], 300)

    assert {:ok, %{outcome: :pending}} =
             SalixEnv.ComputeProviders.AgentVMM.allocate(allocation, workload, [])

    ensure = claim_command!()
    assert ensure["connectionEpoch"] == @connection_epoch
    assert ensure["ensureAllocation"]["allocationId"] == allocation.id
    assert commit_command(ensure, "COMMAND_OUTCOME_SUCCEEDED").status == 200
    assert Repo.get!(Compute.Allocation, allocation.id).status == "ready"

    refreshed_epoch = "9223372036854775809"

    assert request("/v1/compute/connections/observe", %{
             "hello_b64" =>
               encode_json(%{
                 hello
                 | "connectionEpoch" => refreshed_epoch,
                   "inventoryWatermark" => "2",
                   "inventory" => [
                     %{
                       "allocationId" => allocation.id,
                       "revision" => "5",
                       "state" => "ALLOCATION_STATE_READY"
                     }
                   ]
               })
           }).status == 200

    assert {:ok, %{outcome: :pending}} =
             SalixEnv.ComputeProviders.AgentVMM.bootstrap(allocation, workload, credential, [])

    open = claim_command!(refreshed_epoch)
    assert open["connectionEpoch"] == refreshed_epoch
    assert open["openSession"]["allocationGeneration"] == 1
    assert commit_command(open, "COMMAND_OUTCOME_SUCCEEDED").status == 200

    session_expires_unix_millis =
      Repo.get!(Compute.Command, open["commandId"]).evidence["result"]["sessionReady"][
        "expiresUnixMillis"
      ]

    Repo.update_all(Compute.Command,
      set: [deadline_at: DateTime.add(SystemsClock.utc_now(), -1, :second)]
    )

    assert {:ok, %{outcome: :succeeded}} =
             SalixEnv.ComputeProviders.AgentVMM.bootstrap(allocation, workload, credential, [])

    assert Repo.get!(Compute.Command, open["commandId"]).status == "succeeded"

    header = %{
      "registrationId" => "registration",
      "allocationId" => allocation.id,
      "allocationGeneration" => "1",
      "connectionEpoch" => refreshed_epoch,
      "tunnelNonce" => "host-tunnel-nonce",
      "expiresUnixMillis" => session_expires_unix_millis
    }

    assert request("/v1/compute/sessions/ready", %{"header_b64" => encode_json(header)}).status ==
             200

    assert {:ok, session} = AgentVMM.current_host_session_for_workload(workload.id)
    assert session.runtime_instance_id == "runtime:" <> workload.id
    assert session.connection_epoch == refreshed_epoch

    assert request("/v1/compute/connections/disconnected", %{
             "registration_id" => "registration",
             "connection_epoch" => refreshed_epoch
           }).status == 200

    reconnected_epoch = "9223372036854775810"

    assert request("/v1/compute/connections/observe", %{
             "hello_b64" =>
               encode_json(%{
                 hello
                 | "connectionEpoch" => reconnected_epoch,
                   "inventoryWatermark" => "3",
                   "inventory" => [
                     %{
                       "allocationId" => allocation.id,
                       "revision" => "6",
                       "state" => "ALLOCATION_STATE_READY"
                     }
                   ]
               })
           }).status == 200

    reconnected = Repo.get!(Compute.Allocation, allocation.id)

    assert {:ok, %{outcome: :pending}} =
             SalixEnv.ComputeProviders.AgentVMM.bootstrap(
               reconnected,
               workload,
               credential,
               []
             )

    reopened = claim_command!(reconnected_epoch)
    assert reopened["openSession"]["allocationGeneration"] == 1
    refute reopened["commandId"] == open["commandId"]
  end

  test "expired replayable command is reissued with a fresh attempt through the control API" do
    Repo.update_all(AgentVMM.Registration,
      set: [status: "ready", desired_enabled: true]
    )

    assert {:ok, :ok} =
             AgentVMM.observe_registration("registration", "gateway-a", %{
               "connectionEpoch" => @connection_epoch,
               "inventoryWatermark" => 1,
               "inventory" => []
             })

    environment = Repo.get!(Compute.Environment, "environment")

    {:ok, allocation} =
      Compute.allocate(%{
        id: "retry-allocation",
        environment_id: environment.id,
        provider_binding_id: "binding",
        generation: 1
      })

    {:ok, workload} =
      Compute.create_workload(%{
        id: "retry-workload",
        environment_id: environment.id,
        allocation_id: allocation.id,
        kind: "meeting_runtime",
        spec: resource_v2_spec(),
        capability_requirements: ["runtime_exec"],
        generation: 1
      })

    assert {:ok, %{outcome: :pending}} =
             SalixEnv.ComputeProviders.AgentVMM.allocate(allocation, workload, [])

    first = claim_command!()
    first_id = first["commandId"]

    Repo.update_all(Compute.Command,
      set: [deadline_at: DateTime.add(SystemsClock.utc_now(), -1, :second)]
    )

    assert {:ok, %{settled: 1, more?: false}} =
             AgentVMM.settle_expired_commands(32, SystemsClock.utc_now())

    assert {:ok, %{outcome: :pending}} =
             SalixEnv.ComputeProviders.AgentVMM.allocate(allocation, workload, [])

    retry = claim_command!()
    refute retry["commandId"] == first_id
    assert Repo.get(Compute.Command, first_id) == nil
    assert commit_command(first, "COMMAND_OUTCOME_SUCCEEDED").status != 200
    assert Repo.get!(Compute.Command, retry["commandId"]).status == "admitted"
  end

  test "retired PersonalMesh registry operations are rejected and retired tables fence writes" do
    for op <-
          ~w(registry_create registry_join registry_revoke registry_snapshot registry_endpoint registry_endpoints) do
      assert :error == AgentVMMGatewayControl.operation(op)
    end

    ts = ~U[2026-01-01 00:00:00Z]

    assert_raise Postgrex.Error, ~r/table personal_meshes is retired/, fn ->
      Repo.query!(
        "INSERT INTO personal_meshes (id, descriptor, registry_audience, revision, policy_epoch, member_limit, created_at, updated_at) VALUES ('m1', decode('00', 'hex'), 'aud', 1, 1, 32, $1::timestamptz, $1::timestamptz)",
        [ts]
      )
    end

    assert_raise Postgrex.Error, ~r/table service_routes is retired/, fn ->
      Repo.query!(
        "INSERT INTO service_routes (id, tenant_id, export_id, import_id, route_class, state, generation, revision, expires_at, created_at, updated_at) VALUES ('r1', 't1', 'e1', 'i1', 'private', 'preparing', 1, 1, $1::timestamptz, $1::timestamptz, $1::timestamptz)",
        [ts]
      )
    end

    assert_raise Postgrex.Error, ~r/table agent_vmm_trust_anchors is retired/, fn ->
      Repo.query!(
        "INSERT INTO agent_vmm_trust_anchors (id, tenant_id, authority_id, public_key, key_revision, policy_revision, not_before, expires_at) VALUES ('a1', 't1', 'auth', decode('00', 'hex'), 1, 1, $1::timestamptz, $1::timestamptz)",
        [ts]
      )
    end

    # Seed real rows with triggers temporarily disabled, then re-enable and verify
    # DELETE succeeds on existing rows (tenant erasure compatibility until contract DROP).
    try do
      Repo.query!("ALTER TABLE personal_meshes DISABLE TRIGGER personal_meshes_retired_write")

      Repo.query!(
        "ALTER TABLE agent_vmm_trust_anchors DISABLE TRIGGER agent_vmm_trust_anchors_retired_write"
      )

      Repo.query!(
        "INSERT INTO personal_meshes (id, descriptor, registry_audience, revision, policy_epoch, member_limit, created_at, updated_at) VALUES ('m-del', decode('00', 'hex'), 'aud', 1, 1, 32, $1::timestamptz, $1::timestamptz)",
        [ts]
      )

      Repo.query!(
        "INSERT INTO agent_vmm_trust_anchors (id, tenant_id, authority_id, public_key, key_revision, policy_revision, not_before, expires_at) VALUES ('a-del', 't1', 'auth', decode('00', 'hex'), 1, 1, $1::timestamptz, $1::timestamptz)",
        [ts]
      )
    after
      Repo.query!("ALTER TABLE personal_meshes ENABLE TRIGGER personal_meshes_retired_write")

      Repo.query!(
        "ALTER TABLE agent_vmm_trust_anchors ENABLE TRIGGER agent_vmm_trust_anchors_retired_write"
      )
    end

    assert {:ok, %{num_rows: 1}} = Repo.query("DELETE FROM personal_meshes WHERE id = 'm-del'")

    assert {:ok, %{num_rows: 1}} =
             Repo.query("DELETE FROM agent_vmm_trust_anchors WHERE id = 'a-del'")
  end

  test "observe_session does not bind workload A's OpenSession nonce onto newer workload B on the same allocation" do
    {:ok, pool} =
      Compute.create_pool(%{
        id: "pool-dual",
        tenant_id: "tenant",
        name: "dual-pool",
        region: "us-west",
        provider_policy: %{"providers" => ["agent_vmm"]},
        capabilities: ["runtime_exec"]
      })

    {:ok, env} =
      Compute.create_environment(%{
        id: "env-dual",
        tenant_id: "tenant",
        owner_type: "project",
        owner_id: "project-dual",
        pool_id: pool.id
      })

    {:ok, binding} =
      Compute.create_provider_binding(%{
        id: "binding-dual",
        pool_id: pool.id,
        environment_id: env.id,
        provider: "agent_vmm",
        provider_ref: "registration"
      })

    t1 = ~U[2026-01-01 00:00:01.000000Z]
    t2 = ~U[2026-01-01 00:00:02.000000Z]

    allocation =
      Repo.insert!(%Compute.Allocation{
        id: "alloc-dual",
        environment_id: env.id,
        provider_binding_id: binding.id,
        status: "ready",
        operation_outcome: "succeeded",
        generation: 1,
        revision: 1,
        created_at: t1,
        updated_at: t1
      })

    workload_a =
      Repo.insert!(%Compute.Workload{
        id: "workload-a",
        environment_id: env.id,
        allocation_id: allocation.id,
        kind: "shell",
        desired_state: "ready",
        observed_state: "pending",
        generation: 1,
        revision: 1,
        capability_requirements: ["runtime_exec"],
        created_at: t1,
        updated_at: t1
      })

    workload_b =
      Repo.insert!(%Compute.Workload{
        id: "workload-b",
        environment_id: env.id,
        allocation_id: allocation.id,
        kind: "shell",
        desired_state: "ready",
        observed_state: "pending",
        generation: 1,
        revision: 1,
        capability_requirements: ["runtime_exec"],
        created_at: t1,
        updated_at: t1
      })

    {:ok, _} =
      Compute.prepare_runtime_bootstrap(%{
        id: "runtime:" <> workload_a.id,
        workload_id: workload_a.id,
        allocation_id: allocation.id,
        generation: 1,
        connection_epoch: @connection_epoch
      })

    {:ok, _} =
      Compute.prepare_runtime_bootstrap(%{
        id: "runtime:" <> workload_b.id,
        workload_id: workload_b.id,
        allocation_id: allocation.id,
        generation: 1,
        connection_epoch: @connection_epoch
      })

    Repo.update_all(
      from(r in Compute.RuntimeInstance, where: r.id == ^("runtime:" <> workload_a.id)),
      set: [updated_at: t1]
    )

    Repo.update_all(
      from(r in Compute.RuntimeInstance, where: r.id == ^("runtime:" <> workload_b.id)),
      set: [updated_at: t2]
    )

    hello = %{
      "registrationId" => "registration",
      "connectionEpoch" => @connection_epoch,
      "inventoryWatermark" => "1",
      "inventory" => []
    }

    assert request("/v1/compute/connections/observe", %{"hello_b64" => encode_json(hello)}).status ==
             200

    expires_ms =
      DateTime.to_unix(DateTime.add(SystemsClock.utc_now(), 300, :second), :millisecond)

    cmd_id = SystemsRuntime.Proc.uuid()

    {:ok, _} =
      Compute.enqueue_command(%{
        id: cmd_id,
        allocation_id: allocation.id,
        workload_id: workload_a.id,
        request_id: "open-session-dual-a",
        kind: "runtime.open_session",
        classification: "desired_state",
        target_generation: 1,
        target_revision: allocation.revision,
        payload: %{
          "command_json" => %{
            "openSession" => %{
              "allocationId" => allocation.id,
              "allocationGeneration" => 1
            }
          }
        },
        deadline_at: DateTime.add(SystemsClock.utc_now(), 60, :second)
      })

    Repo.update_all(from(c in Compute.Command, where: c.id == ^cmd_id),
      set: [
        status: "succeeded",
        evidence: %{
          "result" => %{
            "sessionReady" => %{
              "tunnelNonce" => "nonce-for-workload-a",
              "expiresUnixMillis" => Integer.to_string(expires_ms)
            }
          }
        }
      ]
    )

    assert {:error, :stale_session} =
             AgentVMM.observe_session("registration", "gateway-a", %{
               "allocationId" => allocation.id,
               "allocationGeneration" => 1,
               "connectionEpoch" => @connection_epoch,
               "tunnelNonce" => "nonce-for-workload-a",
               "expiresUnixMillis" => expires_ms
             })
  end

  @control_operations %{
    "/v1/compute/authenticate" => :authenticate,
    "/v1/compute/connections/observe" => :observe_hello,
    "/v1/compute/connections/observation" => :settle_observation,
    "/v1/compute/commands/claim" => :claim_command,
    "/v1/compute/commands/commit" => :commit_result,
    "/v1/compute/connections/disconnected" => :disconnected,
    "/v1/compute/sessions/ready" => :observe_session
  }

  defp request(path, body) do
    operation = Map.fetch!(@control_operations, path)

    {status, response} = AgentVMMGatewayControl.call("gateway-a", operation, body)

    %{
      status: status,
      resp_body: if(is_nil(response), do: "", else: Jason.encode!(response))
    }
  end

  defp claim_command!(epoch \\ @connection_epoch) do
    response =
      request("/v1/compute/commands/claim", %{
        "registration_id" => "registration",
        "connection_epoch" => epoch
      })

    assert response.status == 200
    response.resp_body |> Jason.decode!() |> Map.fetch!("command_json")
  end

  defp commit_command(command, outcome) do
    result =
      cond do
        is_map(command["ensureAllocation"]) ->
          %{
            "allocation" => %{
              "allocationId" => command["ensureAllocation"]["allocationId"],
              "revision" => "5",
              "state" => "ALLOCATION_STATE_READY"
            }
          }

        is_map(command["releaseAllocation"]) ->
          %{
            "allocation" => %{
              "allocationId" => command["releaseAllocation"]["allocationId"],
              "revision" => "6",
              "state" => "ALLOCATION_STATE_DISCARDED"
            }
          }

        is_map(command["openSession"]) ->
          %{
            "sessionReady" => %{
              "allocationId" => command["openSession"]["allocationId"],
              "allocationGeneration" =>
                Integer.to_string(command["openSession"]["allocationGeneration"]),
              "tunnelNonce" => "host-tunnel-nonce",
              "expiresUnixMillis" =>
                Integer.to_string(SystemsClock.system_time(:millisecond) + 300_000)
            }
          }

        true ->
          %{}
      end

    request("/v1/compute/commands/commit", %{
      "registration_id" => "registration",
      "transcript" => %{
        "result" =>
          %{
            "commandId" => command["commandId"],
            "connectionEpoch" => command["connectionEpoch"],
            "outcome" => outcome
          }
          |> Map.merge(result),
        "evidence" => %{
          "commandId" => command["commandId"],
          "connectionEpoch" => command["connectionEpoch"],
          "stage" => "EXECUTION_STAGE_FINISHED"
        }
      }
    })
  end

  defp encode_json(value), do: value |> Jason.encode!() |> Base.encode64()

  defp resource_v2_spec do
    %{
      "resources" => %{
        "cpu_max_millis" => 1_000,
        "memory_max_bytes" => 536_870_912,
        "pid_max" => 512,
        "writable_quota_bytes" => 2_147_483_648
      }
    }
  end
end
