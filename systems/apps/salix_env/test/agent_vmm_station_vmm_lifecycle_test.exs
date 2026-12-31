defmodule SalixEnv.AgentVMMStationVMMLifecycleTest do
  use SystemsClock.Case, async: false
  import Ecto.Query

  alias SalixEnv.ComputeProviders.AgentVMM, as: Provider

  alias SalixStore.{
    AgentVMM,
    AgentVMMHostClient,
    Compute,
    ComputeWorkloadDeletion,
    Repo,
    RuntimeBundleCatalog,
    StationVMMLease
  }

  # Golden dom0 `Start` and `Inspect` wire payloads aligned 1:1 with
  # `systems/station/pion/packages/station_vmm/src/station_vmm_test.pion:29-47,208-209,279-287`.
  defmodule FakeStationVMM do
    def call_leased(registration_id, env_id, owner_node, method, params, opts) do
      if pid = Process.get(:station_vmm_test_pid) do
        send(pid, {:station_vmm_call, registration_id, env_id, owner_node, method, params, opts})
      end

      agent = Process.get(:fake_vmm_state_agent)

      case method do
        "vmm.image.list" ->
          images = Agent.get(agent, & &1.images)
          if images == [], do: {:ok, %{}}, else: {:ok, %{"images" => images}}

        "vmm.image_import" ->
          image = %{
            "reference" => params["x-comma-image-reference"],
            "digest" => params["x-comma-manifest-digest"],
            "platforms" => [params["x-comma-platform"]]
          }

          Agent.update(agent, fn s -> %{s | images: [image | s.images]} end)
          {:ok, %{"ok" => true, "imported" => true}}

        "vmm.volume.list" ->
          case Agent.get(agent, & &1.fail_volume_list) do
            nil ->
              volumes = Agent.get(agent, & &1.volumes)

              if volumes == [],
                do: {:ok, %{"ok" => true, "volumes" => []}},
                else: {:ok, %{"ok" => true, "volumes" => volumes}}

            error ->
              error
          end

        "vmm.volume.create" ->
          vol = %{"id" => params["volume_id"], "volume_id" => params["volume_id"]}
          Agent.update(agent, fn s -> %{s | volumes: [vol | s.volumes]} end)
          {:ok, %{"ok" => true, "volume" => vol}}

        "vmm.volume.delete" ->
          case Agent.get(agent, & &1.fail_volume_delete) do
            nil ->
              Agent.update(agent, fn s ->
                %{s | volumes: Enum.reject(s.volumes, &(&1["id"] == params["volume_id"]))}
              end)

              {:ok, %{"ok" => true}}

            error ->
              error
          end

        "vmm.container.list" ->
          case Agent.get(agent, & &1.fail_container_list) do
            nil ->
              # Exact golden Inspect reply shape from station_vmm_test.pion:279-287.
              entries = Agent.get(agent, & &1.inspect_entries)
              {:ok, %{"ok" => true, "containers" => entries}}

            error ->
              error
          end

        "vmm.container.create" ->
          with :ok <- verify_golden_start_params(params) do
            boot = params["boot"]

            # Exact golden dom0 Start reply wrapped by dispatch.pion (`incarnation`).
            incarnation = %{
              "boot" => boot,
              "l4h_vm_id" => "vm-started-1",
              "slot_ip" => "10.0.0.2",
              "started_at" => 1000
            }

            new_entries = [
              %{
                "boot" => boot,
                "l4h_vm_id" => "vm-live-1",
                "state" => "verified",
                "quiesced" => false
              },
              %{
                "boot" => nil,
                "l4h_vm_id" => "vm-unverified-2",
                "state" => "unverified",
                "quiesced" => false
              }
            ]

            Agent.update(agent, fn s ->
              %{s | inspect_entries: new_entries ++ s.inspect_entries}
            end)

            {:ok, %{"ok" => true, "incarnation" => incarnation}}
          end

        "vmm.container.start" ->
          with :ok <- verify_golden_start_params(params) do
            boot = params["boot"]

            incarnation = %{
              "boot" => boot,
              "l4h_vm_id" => "vm-started-1",
              "slot_ip" => "10.0.0.2",
              "started_at" => 1000
            }

            {:ok, %{"ok" => true, "incarnation" => incarnation}}
          end

        "vmm.exec" ->
          {:ok,
           %{
             "exit_code" => 0,
             "stdout_base64" => Base.encode64("hello-station-vmm\n"),
             "stderr_base64" => ""
           }}

        "vmm.container.stop" ->
          target_id = params["container_id"]

          Agent.update(agent, fn s ->
            updated =
              Enum.map(s.inspect_entries, fn entry ->
                if get_in(entry, ["boot", "sandbox", "sandbox_id"]) == target_id do
                  %{entry | "state" => "quiesced", "quiesced" => true}
                else
                  entry
                end
              end)

            %{s | inspect_entries: updated}
          end)

          {:ok, %{"ok" => true}}

        "vmm.container.delete" ->
          case Agent.get(agent, & &1.fail_delete) do
            nil ->
              target_id = params["container_id"]

              Agent.update(agent, fn s ->
                remaining =
                  Enum.reject(s.inspect_entries, fn entry ->
                    get_in(entry, ["boot", "sandbox", "sandbox_id"]) == target_id
                  end)

                %{s | inspect_entries: remaining}
              end)

              {:ok, %{"ok" => true}}

            error ->
              error
          end

        _ ->
          {:ok, %{}}
      end
    end

    defp verify_golden_start_params(params) do
      boot = params["boot"]
      sandbox = is_map(boot) && boot["sandbox"]

      if is_map(params["start"]) and is_map(params["definition"]) and is_map(boot) and
           is_map(sandbox) and is_binary(sandbox["scope_id"]) and sandbox["scope_id"] != "" and
           is_binary(sandbox["sandbox_id"]) and sandbox["sandbox_id"] != "" and
           is_binary(sandbox["generation_id"]) and sandbox["generation_id"] != "" and
           is_binary(boot["instance_id"]) and boot["instance_id"] != "" and
           is_list(boot["boot_token_hash"]) and length(boot["boot_token_hash"]) == 32 do
        :ok
      else
        {:error, :invalid_station_vmm_boot_payload}
      end
    end
  end

  setup do
    SystemsRuntime.Test.put_env(:salix_store, :station_vmm_routing_enabled, true)
    SystemsRuntime.Test.put_env(:salix_store, :station_vmm_client, FakeStationVMM)
    SystemsRuntime.Test.put_env(:salix_store, :agent_vmm_session_caller, nil)
    Process.put(:station_vmm_test_pid, self())

    Repo.query!("""
    DO $$
    BEGIN
      DELETE FROM agent_vmm_registration_observations;
      DELETE FROM agent_vmm_sessions;
      DELETE FROM agent_vmm_registrations;
      DELETE FROM compute_commands;
      DELETE FROM compute_grants;
      DELETE FROM compute_runtime_inputs;
      DELETE FROM compute_runtime_instances;
      DELETE FROM compute_workloads;
      DELETE FROM compute_allocations;
      DELETE FROM compute_provider_bindings;
      DELETE FROM compute_environments;
      DELETE FROM compute_pools;
    END $$;
    """)

    :ok
  end

  defp seed_cold_start_station_vmm!(suffix, opts \\ []) do
    tenant_id = "ten-svmm-#{suffix}"
    project_id = "proj-svmm-#{suffix}"
    station_id = :crypto.hash(:sha256, "svmm-#{suffix}") |> Base.encode16(case: :lower)
    env_id = "env-svmm-#{suffix}"
    owner_node = to_string(node())
    preloaded_images = Keyword.get(opts, :images, [])
    generation = Keyword.get(opts, :generation, 1)

    {:ok, agent} =
      Agent.start_link(fn ->
        %{
          images: preloaded_images,
          volumes: [],
          inspect_entries: [],
          fail_delete: nil,
          fail_volume_delete: nil,
          fail_container_list: nil,
          fail_volume_list: nil
        }
      end)

    Process.put(:fake_vmm_state_agent, agent)

    {:ok, pool} = Compute.ensure_managed_default_pool(tenant_id, "agent_vmm")
    now = SystemsClock.utc_now()

    environment =
      Repo.insert!(%Compute.Environment{
        id: env_id,
        tenant_id: tenant_id,
        owner_type: "project",
        owner_id: project_id,
        pool_id: pool.id,
        generation: generation,
        desired_state: "ready",
        observed_state: "ready",
        created_at: now,
        updated_at: now
      })

    # Cold-start registration purely via StationVMMLease with short 60s renewable lease
    # (well below the 780s image-import threshold) and 7-day host authorization.
    {:ok, lease} =
      StationVMMLease.acquire_lease(
        nil,
        %{
          station_id: station_id,
          env_id: env_id,
          owner_node: owner_node,
          tenant_id: tenant_id,
          group_id: project_id,
          device_id: "dev-#{suffix}",
          environment_id: environment.id,
          lease_ttl_seconds: 60,
          capabilities: %{
            "methods" => [
              "vmm.image.list",
              "vmm.image_import",
              "vmm.volume.list",
              "vmm.volume.create",
              "vmm.volume.delete",
              "vmm.container.list",
              "vmm.container.create",
              "vmm.container.start",
              "vmm.container.stop",
              "vmm.container.delete",
              "vmm.exec"
            ]
          }
        },
        auto_register: true
      )

    registration = Repo.get!(AgentVMM.Registration, lease.registration_id)
    assert is_nil(registration.current_gateway_instance_id)
    assert is_nil(registration.current_connection_epoch)
    assert registration.station_vmm_epoch == 1

    binding =
      Repo.one!(
        from(b in Compute.ProviderBinding,
          where: b.provider == "agent_vmm" and b.provider_ref == ^registration.id
        )
      )

    allocation =
      Repo.insert!(%Compute.Allocation{
        id: "alloc-#{suffix}",
        environment_id: environment.id,
        provider_binding_id: binding.id,
        generation: generation,
        revision: 1,
        status: "pending",
        operation_outcome: "pending",
        dispatch_protocol: "registration_commands",
        provider_observation: %{},
        created_at: now,
        updated_at: now
      })

    {:ok, workload} =
      Compute.create_workload(%{
        id: "wl-#{suffix}",
        environment_id: environment.id,
        allocation_id: allocation.id,
        kind: "shell",
        template_key: "shell.default",
        capability_requirements: ["runtime_exec", "runtime_process"],
        generation: generation
      })

    %{
      agent: agent,
      lease: lease,
      registration: registration,
      binding: binding,
      environment: environment,
      allocation: allocation,
      workload: workload,
      tenant_id: tenant_id,
      project_id: project_id
    }
  end

  defp deterministic_container_id(workload) do
    digest =
      :crypto.hash(:sha256, "#{workload.id}:#{workload.generation}")
      |> Base.encode16(case: :lower)

    "salix-" <> binary_part(digest, 0, 32)
  end

  defp deterministic_volume_id(workload) do
    digest =
      :crypto.hash(:sha256, "provider_state:" <> workload.id)
      |> Base.encode16(case: :lower)

    "salix-vol-" <> binary_part(digest, 0, 52)
  end

  defp reconcile_to_running!(ctx) do
    # 1. Allocate pending -> ready
    assert {:ok, %{outcome: :succeeded, resource: alloc1}} =
             Provider.reconcile(ctx.allocation, ctx.workload)

    assert alloc1.status == "ready"
    assert Repo.aggregate(Compute.Command, :count) == 0

    # 2. Image reconciliation (must NOT fall back to runtime.open_session despite 60s lease)
    assert {:ok, %{outcome: :pending, resource: alloc2, image_imported: true}} =
             Provider.reconcile(alloc1, ctx.workload)

    assert is_binary(alloc2.provider_observation["imported_reference"])
    assert Repo.aggregate(Compute.Command, :count) == 0

    # 3. Container creation via golden dom0 Start -> returns incarnation with l4h_vm_id -> running
    assert {:ok, %{outcome: :pending, resource: alloc3}} =
             Provider.reconcile(alloc2, ctx.workload)

    assert alloc3.provider_observation["container_status"] == "running"
    assert alloc3.provider_observation["current_container"]["vm_id"] == "vm-started-1"

    assert is_binary(alloc3.provider_observation["current_container"]["instance_id"])
    assert is_map(alloc3.provider_observation["current_container"]["boot"]["sandbox"])
    assert Repo.aggregate(Compute.Command, :count) == 0

    # 4. Next reconcile calls golden dom0 Inspect (state: "verified" + unverified peer)
    #    and confirms running state against the exact boot.sandbox.sandbox_id & boot.instance_id.
    assert {:ok, %{outcome: :succeeded, resource: alloc4}} =
             Provider.reconcile(alloc3, ctx.workload)

    assert alloc4.provider_observation["container_status"] == "running"
    assert alloc4.provider_observation["current_container"]["vm_id"] == "vm-live-1"
    assert alloc4.provider_observation["runtime_verified_host_epoch"] == "1"
    assert Repo.aggregate(Compute.Command, :count) == 0

    alloc4
  end

  test "pure station_vmm cold-start reconcile imports image with 60s renewable lease, aligns Start & Inspect golden JSON, executes, and enforces release failure/success" do
    ctx = seed_cold_start_station_vmm!("cold-import")

    assert {:ok, %{transport: :station_vmm, connection_epoch: "1"}} =
             AgentVMM.current_connection(ctx.registration.id)

    running_alloc = reconcile_to_running!(ctx)

    assert_received {:station_vmm_call, _, _, _, "vmm.image_import", _, _}
    assert_received {:station_vmm_call, _, _, _, "vmm.container.create", create_params, _}
    assert is_map(create_params["boot"]["sandbox"])
    assert length(create_params["boot"]["boot_token_hash"]) == 32
    assert_received {:station_vmm_call, _, _, _, "vmm.container.list", _, _}

    # Execute command over vmm.exec against the reconciled running container.
    assert {:ok, exec_result} =
             AgentVMMHostClient.exec_workload(
               %{"command" => ["echo", "hello-station-vmm"], "request_id" => "req-exec-1"},
               ctx.workload.id
             )

    assert exec_result["exit_code"] == 0
    assert_received {:station_vmm_call, _, _, _, "vmm.exec", exec_params, _}
    assert exec_params["connection_epoch"] == "1"

    # Release failure MUST stay pending and MUST NOT mark allocation released.
    Agent.update(ctx.agent, &%{&1 | fail_delete: {:error, :timeout}})

    assert {:ok, %{outcome: :pending}} =
             Provider.release(running_alloc, workload_id: ctx.workload.id)

    assert Repo.get!(Compute.Allocation, running_alloc.id).status == "ready"

    # Once Host confirms deletion, release settles cleanly.
    Agent.update(ctx.agent, &%{&1 | fail_delete: nil})

    assert {:ok, %{outcome: :succeeded, resource: released}} =
             Provider.release(running_alloc, workload_id: ctx.workload.id)

    assert released.status == "released"
    assert_received {:station_vmm_call, _, _, _, "vmm.container.delete", _, _}
    assert Repo.aggregate(Compute.Command, :count) == 0
  end

  test "pure station_vmm cold-start reconcile reuses pre-existing host image without re-importing" do
    ctx = seed_cold_start_station_vmm!("cached-image")
    {:ok, image_meta} = RuntimeBundleCatalog.image_for_workload(ctx.workload)

    preloaded = [
      %{
        "reference" => image_meta["reference"],
        "digest" => image_meta["manifestDigest"],
        "platforms" => [image_meta["platform"]]
      }
    ]

    Agent.update(ctx.agent, &%{&1 | images: preloaded})
    _running_alloc = reconcile_to_running!(ctx)

    refute_received {:station_vmm_call, _, _, _, "vmm.image_import", _, _}
    assert_received {:station_vmm_call, _, _, _, "vmm.image.list", _, _}
    assert_received {:station_vmm_call, _, _, _, "vmm.container.create", _, _}
    assert_received {:station_vmm_call, _, _, _, "vmm.container.list", _, _}
    assert Repo.aggregate(Compute.Command, :count) == 0
  end

  test "real ComputeWorkloadDeletion start -> draining -> advance retains pending on failure and settles only after Host confirms delete" do
    ctx = seed_cold_start_station_vmm!("delete-draining")
    running_alloc = reconcile_to_running!(ctx)

    assert {:ok, deleting_wl} =
             ComputeWorkloadDeletion.start(
               ctx.tenant_id,
               ctx.project_id,
               ctx.workload.id,
               ctx.workload.generation,
               "del-req-real-1",
               fn -> :ok end
             )

    assert deleting_wl.desired_state == "draining"
    assert deleting_wl.deletion["phase"] == "settling_work"

    # Failure regression: Host container delete fails -> MUST NOT mark data_deleted or complete or released.
    Agent.update(ctx.agent, &%{&1 | fail_delete: {:error, :timeout}})

    assert {:ok, %{outcome: :pending}} =
             ComputeWorkloadDeletion.advance(running_alloc, deleting_wl)

    assert_received {:station_vmm_call, _, _, _, "vmm.container.delete", _, _}

    failed_alloc = Repo.get!(Compute.Allocation, running_alloc.id)
    failed_wl = Repo.get!(Compute.Workload, ctx.workload.id)
    assert failed_alloc.status == "ready"
    refute failed_alloc.provider_observation["data_deleted"] == true
    assert failed_wl.desired_state == "draining"
    assert failed_wl.deletion["phase"] == "cleaning"
    assert failed_wl.deletion["error"] == "station_vmm_disposal_failed:gateway_unavailable"

    # Retry succeeds once Host confirms deletion (proving settlement: true matches draining + cleaning).
    Agent.update(ctx.agent, &%{&1 | fail_delete: nil})

    assert {:ok, %{outcome: :succeeded}} =
             ComputeWorkloadDeletion.advance(failed_alloc, failed_wl)

    assert_received {:station_vmm_call, _, _, _, "vmm.container.delete", del_params, _}

    assert del_params["container_id"] ==
             running_alloc.provider_observation["current_container"]["id"]

    final_alloc = Repo.get!(Compute.Allocation, running_alloc.id)
    final_wl = Repo.get!(Compute.Workload, ctx.workload.id)
    assert final_alloc.status == "released"
    assert final_alloc.provider_observation["data_deleted"] == true
    assert final_wl.deletion["phase"] == "complete"
    assert final_wl.deletion["proof"] == "station_vmm_disposal"
    assert final_wl.desired_state == "stopped"
    assert final_wl.observed_state == "stopped"
    assert Repo.aggregate(Compute.Command, :count) == 0
  end

  test "deletion after lost Start reply (empty observation) discovers and destroys live container + volume from Host Inspect/volume_list" do
    ctx = seed_cold_start_station_vmm!("delete-lost-start")

    assert {:ok, %{outcome: :succeeded, resource: ready_alloc}} =
             Provider.reconcile(ctx.allocation, ctx.workload)

    # Simulate lost Start reply: local provider_observation has NO current_container and workload.spec has NO volumes,
    # while Host actually holds both a live container and the workload's provider_state volume.
    cid = deterministic_container_id(ctx.workload)
    vid = deterministic_volume_id(ctx.workload)

    live_boot = %{
      "sandbox" => %{
        "scope_id" => ctx.project_id,
        "sandbox_id" => cid,
        "generation_id" => "gen-1"
      },
      "instance_id" => "inst-lost-start",
      "boot_token_hash" => Enum.to_list(1..32)
    }

    Agent.update(ctx.agent, fn s ->
      %{
        s
        | inspect_entries: [
            %{
              "boot" => live_boot,
              "l4h_vm_id" => "vm-orphan-1",
              "state" => "verified",
              "quiesced" => false
            }
          ],
          volumes: [%{"id" => vid, "volume_id" => vid, "scope_id" => ctx.project_id}]
      }
    end)

    assert {:ok, deleting_wl} =
             ComputeWorkloadDeletion.start(
               ctx.tenant_id,
               ctx.project_id,
               ctx.workload.id,
               ctx.workload.generation,
               "del-lost-start-1",
               fn -> :ok end
             )

    # Volume delete failure MUST keep pending even after container delete succeeded.
    Agent.update(ctx.agent, &%{&1 | fail_volume_delete: {:error, :timeout}})

    assert {:ok, %{outcome: :pending}} =
             ComputeWorkloadDeletion.advance(ready_alloc, deleting_wl)

    assert_received {:station_vmm_call, _, _, _, "vmm.container.list", _, _}
    assert_received {:station_vmm_call, _, _, _, "vmm.volume.list", vol_list_params, _}
    assert vol_list_params["scope_id"] == ctx.project_id
    assert_received {:station_vmm_call, _, _, _, "vmm.container.delete", del_c_params, _}
    assert del_c_params["boot"] == live_boot
    assert_received {:station_vmm_call, _, _, _, "vmm.volume.delete", del_v_params, _}
    assert del_v_params["volume_id"] == vid
    assert del_v_params["scope_id"] == ctx.project_id

    failed_alloc = Repo.get!(Compute.Allocation, ready_alloc.id)
    failed_wl = Repo.get!(Compute.Workload, ctx.workload.id)
    assert failed_alloc.status == "ready"
    refute failed_alloc.provider_observation["data_deleted"] == true
    assert failed_wl.deletion["phase"] == "cleaning"

    # Retry succeeds once Host confirms volume deletion.
    Agent.update(ctx.agent, &%{&1 | fail_volume_delete: nil})

    assert {:ok, %{outcome: :succeeded}} =
             ComputeWorkloadDeletion.advance(failed_alloc, failed_wl)

    final_alloc = Repo.get!(Compute.Allocation, ready_alloc.id)
    assert final_alloc.status == "released"
    assert final_alloc.provider_observation["data_deleted"] == true
  end

  test "deletion with empty observation retains pending when Host container_list or volume_list query fails" do
    ctx = seed_cold_start_station_vmm!("delete-list-fail")

    assert {:ok, %{outcome: :succeeded, resource: ready_alloc}} =
             Provider.reconcile(ctx.allocation, ctx.workload)

    assert {:ok, deleting_wl} =
             ComputeWorkloadDeletion.start(
               ctx.tenant_id,
               ctx.project_id,
               ctx.workload.id,
               ctx.workload.generation,
               "del-list-fail-1",
               fn -> :ok end
             )

    # 1. container_list fails -> MUST stay pending, never mark data_deleted=true.
    Agent.update(ctx.agent, &%{&1 | fail_container_list: {:error, :timeout}})

    assert {:ok, %{outcome: :pending}} =
             ComputeWorkloadDeletion.advance(ready_alloc, deleting_wl)

    alloc1 = Repo.get!(Compute.Allocation, ready_alloc.id)
    wl1 = Repo.get!(Compute.Workload, ctx.workload.id)
    assert alloc1.status == "ready"
    refute alloc1.provider_observation["data_deleted"] == true
    assert wl1.desired_state == "draining"
    assert wl1.deletion["phase"] == "cleaning"

    # 2. volume_list fails -> MUST stay pending, never mark data_deleted=true.
    Agent.update(
      ctx.agent,
      &%{&1 | fail_container_list: nil, fail_volume_list: {:error, :timeout}}
    )

    assert {:ok, %{outcome: :pending}} = ComputeWorkloadDeletion.advance(alloc1, wl1)

    alloc2 = Repo.get!(Compute.Allocation, ready_alloc.id)
    wl2 = Repo.get!(Compute.Workload, ctx.workload.id)
    assert alloc2.status == "ready"
    refute alloc2.provider_observation["data_deleted"] == true
    assert wl2.desired_state == "draining"
    assert wl2.deletion["phase"] == "cleaning"

    # 3. Once both live queries succeed and confirm empty Host state, deletion completes.
    Agent.update(ctx.agent, &%{&1 | fail_volume_list: nil})

    assert {:ok, %{outcome: :succeeded}} = ComputeWorkloadDeletion.advance(alloc2, wl2)

    final_alloc = Repo.get!(Compute.Allocation, ready_alloc.id)
    assert final_alloc.status == "released"
    assert final_alloc.provider_observation["data_deleted"] == true
  end

  test "Inspect filters unverified neighbors and foreign scopes on shared Host across 2nd-generation reconcile" do
    ctx = seed_cold_start_station_vmm!("shared-host-scope")
    ready_alloc = reconcile_to_running!(ctx)

    # Inject an unverified neighbor and a foreign-scope container (even with the SAME sandbox_id)
    # ahead of our own verified container on the same shared Host.
    own_container = ready_alloc.provider_observation["current_container"]
    own_cid = own_container["id"]
    own_boot = own_container["boot"]

    foreign_boot =
      put_in(own_boot, ["sandbox", "scope_id"], "foreign-project-scope")
      |> Map.put("instance_id", "inst-foreign")

    Agent.update(ctx.agent, fn s ->
      %{
        s
        | inspect_entries: [
            %{
              "boot" => nil,
              "l4h_vm_id" => "vm-unverified-peer",
              "state" => "unverified",
              "quiesced" => false
            },
            %{
              "boot" => foreign_boot,
              "l4h_vm_id" => "vm-foreign-scope",
              "state" => "verified",
              "quiesced" => false
            },
            %{
              "boot" => own_boot,
              "l4h_vm_id" => "vm-own-verified",
              "state" => "verified",
              "quiesced" => false
            }
          ]
      }
    end)

    assert {:ok, %{outcome: :succeeded, resource: inspected_alloc}} =
             Provider.reconcile(ready_alloc, ctx.workload)

    current = inspected_alloc.provider_observation["current_container"]
    assert current["id"] == own_cid
    assert current["instance_id"] == own_boot["instance_id"]
    assert current["vm_id"] == "vm-own-verified"
    assert current["state"] == "CONTAINER_STATE_RUNNING"
    assert current["boot"] == own_boot
  end

  test "ordinary release with empty observation queries live Host container_list, preserves volumes, and stays pending on failure" do
    ctx = seed_cold_start_station_vmm!("release-empty-obs")

    assert {:ok, %{outcome: :succeeded, resource: ready_alloc}} =
             Provider.reconcile(ctx.allocation, ctx.workload)

    assert is_nil(get_in(ready_alloc.provider_observation || %{}, ["current_container", "id"]))

    cid =
      "salix-" <>
        (Base.encode16(
           :crypto.hash(:sha256, "#{ctx.workload.id}:#{ctx.workload.generation}"),
           case: :lower
         )
         |> binary_part(0, 32))

    live_boot = %{
      "sandbox" => %{
        "scope_id" => ctx.project_id,
        "sandbox_id" => cid,
        "generation_id" => "gen-live-release"
      },
      "instance_id" => "inst-live-release",
      "boot_token_hash" => List.duplicate(4, 32)
    }

    Agent.update(ctx.agent, fn s ->
      %{
        s
        | inspect_entries: [
            %{
              "boot" => live_boot,
              "l4h_vm_id" => "vm-live-release",
              "state" => "verified",
              "quiesced" => false
            }
          ],
          volumes: [%{"id" => "vol-keep-on-release", "volume_id" => "vol-keep-on-release"}],
          fail_container_list: {:error, :timeout}
      }
    end)

    # 1. container_list fails -> MUST stay pending (never 0-call :ok or released).
    assert {:ok, %{outcome: :pending}} =
             Provider.release(ready_alloc, workload_id: ctx.workload.id)

    assert Repo.get!(Compute.Allocation, ready_alloc.id).status == "ready"
    assert_received {:station_vmm_call, _, _, _, "vmm.container.list", _, _}

    # 2. container_list succeeds and discovers live container, container_delete fails -> stays pending.
    Agent.update(
      ctx.agent,
      &%{&1 | fail_container_list: nil, fail_delete: {:error, :timeout}}
    )

    assert {:ok, %{outcome: :pending}} =
             Provider.release(ready_alloc, workload_id: ctx.workload.id)

    assert Repo.get!(Compute.Allocation, ready_alloc.id).status == "ready"
    assert_received {:station_vmm_call, _, _, _, "vmm.container.list", _, _}
    assert_received {:station_vmm_call, _, _, _, "vmm.container.delete", del_params_1, _}
    assert del_params_1["container_id"] == cid
    assert del_params_1["boot"] == live_boot
    refute_received {:station_vmm_call, _, _, _, "vmm.volume.delete", _, _}

    # 3. container_delete succeeds -> transitions to released while keeping volume intact.
    Agent.update(ctx.agent, &%{&1 | fail_delete: nil})

    assert {:ok, %{outcome: :succeeded, resource: released_alloc}} =
             Provider.release(ready_alloc, workload_id: ctx.workload.id)

    assert released_alloc.status == "released"
    assert_received {:station_vmm_call, _, _, _, "vmm.container.delete", del_params_2, _}
    assert del_params_2["container_id"] == cid
    assert del_params_2["boot"] == live_boot
    refute_received {:station_vmm_call, _, _, _, "vmm.volume.delete", _, _}
    assert [%{"id" => "vol-keep-on-release"}] = Agent.get(ctx.agent, & &1.volumes)
  end

  test "Compute.stop_workload transitions allocation to draining and Provider.release still settles over station_vmm" do
    ctx = seed_cold_start_station_vmm!("stop-workload-draining")
    running_alloc = reconcile_to_running!(ctx)
    live_wl = Repo.get!(Compute.Workload, ctx.workload.id)

    assert {:ok, stopped_wl} =
             Compute.stop_workload(live_wl.id, live_wl.revision, "user_stop")

    assert stopped_wl.desired_state == "stopped"
    draining_alloc = Repo.get!(Compute.Allocation, running_alloc.id)
    assert draining_alloc.status == "draining"

    # settlement: true session MUST still resolve while allocation.status == "draining".
    assert {:ok, %{outcome: :succeeded, resource: released_alloc}} =
             Provider.release(draining_alloc, workload_id: stopped_wl.id)

    assert released_alloc.status == "released"
    assert_received {:station_vmm_call, _, _, _, "vmm.container.list", _, _}
    assert_received {:station_vmm_call, _, _, _, "vmm.container.delete", del_params, _}
    assert del_params["container_id"] == deterministic_container_id(stopped_wl)
  end

  test "generation-2 reconcile cleans only this workload's prior generation and never touches sibling workload in same group" do
    ctx = seed_cold_start_station_vmm!("gen2-sibling-isolation", generation: 2)
    gen1_cid = deterministic_container_id(%{id: ctx.workload.id, generation: 1})
    gen2_cid = deterministic_container_id(ctx.workload)
    sibling_cid = "salix-" <> String.duplicate("a", 32)

    sibling_boot = %{
      "sandbox" => %{
        "scope_id" => ctx.project_id,
        "sandbox_id" => sibling_cid,
        "generation_id" => "gen-sibling-1"
      },
      "instance_id" => "inst-sibling-1",
      "boot_token_hash" => List.duplicate(5, 32)
    }

    gen1_boot = %{
      "sandbox" => %{
        "scope_id" => ctx.project_id,
        "sandbox_id" => gen1_cid,
        "generation_id" => "gen-1"
      },
      "instance_id" => "inst-gen1",
      "boot_token_hash" => List.duplicate(6, 32)
    }

    Agent.update(ctx.agent, fn s ->
      %{
        s
        | inspect_entries: [
            %{
              "boot" => sibling_boot,
              "l4h_vm_id" => "vm-sibling",
              "state" => "verified",
              "quiesced" => false
            },
            %{
              "boot" => gen1_boot,
              "l4h_vm_id" => "vm-gen1",
              "state" => "verified",
              "quiesced" => false
            }
          ]
      }
    end)

    # Converge allocation + image + volume + gen-2 create + gen-1 stop + gen-1 delete + gen-2 running.
    alloc_final =
      Enum.reduce_while(1..12, ctx.allocation, fn _step, alloc ->
        case Provider.reconcile(alloc, ctx.workload) do
          {:ok, %{outcome: :succeeded, resource: next_alloc}} ->
            obs = next_alloc.provider_observation || %{}
            current_cid = get_in(obs, ["current_container", "id"])
            current_state = get_in(obs, ["current_container", "state"])

            if current_cid == gen2_cid and current_state == "CONTAINER_STATE_RUNNING" do
              {:halt, next_alloc}
            else
              {:cont, next_alloc}
            end

          {:ok, %{outcome: :pending, resource: next_alloc}} ->
            {:cont, next_alloc}
        end
      end)

    assert get_in(alloc_final.provider_observation, ["current_container", "id"]) == gen2_cid

    assert get_in(alloc_final.provider_observation, ["current_container", "state"]) ==
             "CONTAINER_STATE_RUNNING"

    # Gen-1 container was stopped and deleted with its own boot.
    assert_received {:station_vmm_call, _, _, _, "vmm.container.stop", stop_params, _}
    assert stop_params["container_id"] == gen1_cid
    assert stop_params["boot"] == gen1_boot

    assert_received {:station_vmm_call, _, _, _, "vmm.container.delete", del_params, _}
    assert del_params["container_id"] == gen1_cid
    assert del_params["boot"] == gen1_boot

    # Sibling workload's container in the same group was NEVER stopped or deleted and remains live.
    refute_received {:station_vmm_call, _, _, _, "vmm.container.stop",
                     %{"container_id" => ^sibling_cid}, _}

    refute_received {:station_vmm_call, _, _, _, "vmm.container.delete",
                     %{"container_id" => ^sibling_cid}, _}

    remaining_ids =
      ctx.agent
      |> Agent.get(& &1.inspect_entries)
      |> Enum.map(&get_in(&1, ["boot", "sandbox", "sandbox_id"]))

    assert sibling_cid in remaining_ids
    assert gen2_cid in remaining_ids
    refute gen1_cid in remaining_ids
  end
end
