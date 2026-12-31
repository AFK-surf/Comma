defmodule SalixStore.AgentVMMHostClientTest do
  use SystemsClock.Case, async: false

  use SystemsClock.Test, scope: ["Elixir.SalixStore"]
  import Ecto.Query
  alias SalixStore.{AgentVMM, AgentVMMHostClient, Compute, Repo}

  defmodule SessionCaller do
    def session_call(instance_id, session, "compute.image.import", payload, timeout_ms) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_store, :agent_vmm_host_client_test_pid),
        {
          :host_import_request,
          instance_id,
          session,
          payload
        }
      )

      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_store, :agent_vmm_host_client_test_pid),
        {:host_import_timeout, timeout_ms}
      )

      case SystemsRuntime.get_env(:salix_store, :agent_vmm_host_client_test_result) do
        :stream_stale -> {:error, :stale_session}
        _ -> {:ok, 200, %{"reference" => payload["x-comma-image-reference"]}}
      end
    end

    def session_call(instance_id, session, operation, payload, timeout_ms) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_store, :agent_vmm_host_client_test_pid),
        {
          :host_request,
          instance_id,
          session,
          operation,
          payload
        }
      )

      if operation == "compute.exec" do
        SystemsRuntime.Proc.send(
          SystemsRuntime.fetch_env!(:salix_store, :agent_vmm_host_client_test_pid),
          {:host_exec_timeout, timeout_ms}
        )
      end

      case SystemsRuntime.get_env(:salix_store, :agent_vmm_host_client_test_result) do
        {:error, _} = error ->
          error

        _ ->
          successful_call(operation, payload)
      end
    end

    defp successful_call("compute.exec", _body),
      do: {:ok, 200, %{"outcome" => "succeeded", "exit_code" => 0}}

    defp successful_call(_operation, %{"path" => path}) when is_binary(path),
      do: {:ok, 200, %{"path" => path, "kind" => "WORKSPACE_ENTRY_KIND_FILE"}}

    defp successful_call(_operation, _body),
      do: {:ok, 200, %{"outcome" => "succeeded"}}
  end

  setup do
    Repo.query!("""
    DO $$
    BEGIN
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

    previous = %{
      caller: SystemsRuntime.get_env(:salix_store, :agent_vmm_session_caller),
      pid: SystemsRuntime.get_env(:salix_store, :agent_vmm_host_client_test_pid),
      result: SystemsRuntime.get_env(:salix_store, :agent_vmm_host_client_test_result)
    }

    SystemsRuntime.put_env(:salix_store, :agent_vmm_session_caller, SessionCaller)

    SystemsRuntime.put_env(
      :salix_store,
      :agent_vmm_host_client_test_pid,
      SystemsRuntime.Proc.self()
    )

    SystemsRuntime.delete_env(:salix_store, :agent_vmm_host_client_test_result)

    on_exit(fn ->
      restore(:agent_vmm_session_caller, previous.caller)
      restore(:agent_vmm_host_client_test_pid, previous.pid)
      restore(:agent_vmm_host_client_test_result, previous.result)
    end)

    :ok
  end

  test "import errors retain progress and deterministic artifact identity across the worker boundary" do
    for {code, resource} <- [
          {"import_in_progress", "runtime"},
          {"data_loss", "image"},
          {"invalid_argument", "image"},
          {"not_found", "image"},
          {"permission_denied", "image"},
          {"data_loss", "runtime"}
        ] do
      error = %{
        "code" => code,
        "stage" => "image_import",
        "resource" => resource,
        "message" => "Image import result."
      }

      assert {:error, {:gateway_error, ^error}} =
               AgentVMMHostClient.HTTP.import_result(503, error)
    end
  end

  test "one dispatch resolves current authority once and the next dispatch observes revocation" do
    %{workload: workload} = ready_host_workload!("meeting_runtime")
    caller = self()
    handler = "vmm-current-target"

    :telemetry.attach(
      handler,
      [:salix_store, :repo, :query],
      fn _event, _measurements, _metadata, _ ->
        if self() == caller, do: send(caller, :vmm_target_query)
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:ok, _} = AgentVMMHostClient.exec_workload(%{"command" => ["true"]}, workload.id)
    settle_receive({:host_request, _, _, _, %{"command" => ["true"]}})
    assert_received :vmm_target_query
    refute_received :vmm_target_query

    Repo.update_all(AgentVMM.Registration, set: [status: "revoked"])
    assert_received :vmm_target_query

    assert {:error, :not_found} =
             AgentVMMHostClient.exec_workload(%{"command" => ["false"]}, workload.id)

    assert_received :vmm_target_query
    refute_received :vmm_target_query
    settle_refute_receive({:host_request, _, _, _, _})
  end

  test "dispatches through the current workload, allocation, runtime, and gateway fence" do
    %{
      workload: workload,
      allocation: allocation,
      runtime: runtime,
      environment: environment,
      session_expiry: session_expiry
    } = ready_host_workload!("meeting_runtime")

    assert {:ok, %{"path" => "src/main.ex"}} =
             AgentVMMHostClient.call(
               :workspace_stat,
               %{"path" => "src/main.ex"},
               workload.id
             )

    settle_receive(
      {:host_request, "gateway-a", first_session, "compute.workspace.stat",
       %{"path" => "src/main.ex"}}
    )

    assert first_session == %{
             registration_id: "registration",
             allocation_id: "allocation",
             allocation_generation: 1,
             connection_epoch: "4"
           }

    assert {:ok, execution_target} = AgentVMMHostClient.execution_target(workload.id)

    Repo.update_all(from(w in Compute.Workload, where: w.id == ^workload.id),
      set: [runtime_update: %{"phase" => "verifying"}]
    )

    Repo.update_all(from(r in Compute.RuntimeInstance, where: r.id == ^runtime.id),
      set: [readiness: "pending"]
    )

    assert {:ok, ^execution_target} = AgentVMMHostClient.execution_target(workload.id)

    auth = %{
      "action" => "acquire",
      "target" => execution_target,
      "execution_id" => "auth-verify",
      "kind" => "auth_operation",
      "operation_request_id" => "verify-1",
      "deadline_unix_nano" =>
        Integer.to_string(SystemsClock.system_time(:nanosecond) + 60_000_000_000)
    }

    assert {:ok, _} = AgentVMMHostClient.runtime_execution("acquire", auth, workload.id)
    settle_receive({:host_request, _, _, _, %{"execution_id" => "auth-verify"}})

    assert {:error, :workload_updating} =
             AgentVMMHostClient.runtime_execution(
               "acquire",
               Map.put(auth, "kind", "main_execution"),
               workload.id
             )

    assert {:error, :workload_updating} =
             AgentVMMHostClient.exec_workload(%{"command" => ["true"]}, workload.id)

    Repo.update_all(from(w in Compute.Workload, where: w.id == ^workload.id),
      set: [runtime_update: nil]
    )

    Repo.update_all(from(r in Compute.RuntimeInstance, where: r.id == ^runtime.id),
      set: [readiness: "ready"]
    )

    assert {:ok, _} =
             AgentVMMHostClient.runtime_execution(
               "acquire",
               %{
                 "action" => "acquire",
                 "target" => execution_target,
                 "execution_id" => "execution-1",
                 "kind" => "main_execution",
                 "deadline_unix_nano" => "0"
               },
               workload.id
             )

    settle_receive(
      {:host_request, "gateway-a", ^first_session, "compute.execution.acquire", execution_acquire}
    )

    assert execution_acquire["execution_id"] == "execution-1"
    assert execution_acquire["deadline_unix_nano"] == "0"

    assert {:ok, %{"outcome" => "succeeded"}} =
             AgentVMMHostClient.exec_workload(
               %{"command" => ["printf", "ok"]},
               workload.id
             )

    settle_receive({:host_request, "gateway-a", ^first_session, "compute.exec", args})
    assert args["command"] == ["printf", "ok"]
    assert Regex.match?(~r/\A[a-zA-Z0-9][a-zA-Z0-9_.-]{0,62}\z/, args["request_id"])

    assert {:ok, %{"outcome" => "succeeded"}} =
             AgentVMMHostClient.build_workload(
               %{
                 "dockerfile_path" => "Dockerfile",
                 "image" => "comma/test:latest",
                 "context_base64" => "Y29udGV4dA==",
                 "request_id" => "build-request-1"
               },
               workload.id
             )

    settle_receive({:host_request, "gateway-a", ^first_session, "compute.build.run", build_args})
    assert build_args["request_id"] == "build-request-1"

    manifest_digest = "sha256:" <> String.duplicate("b", 64)

    image = %{
      "class" => "station",
      "reference" => "comma.local/runtime/station@" <> manifest_digest,
      "platform" => "linux/arm64",
      "archiveUrl" =>
        "https://comma-release.afk.surf/runtime-bundles/sha256/#{String.duplicate("a", 64)}.erofs.zst",
      "archiveSize" => byte_size("erofs-archive"),
      "archiveSha256" => String.duplicate("a", 64),
      "manifestDigest" => manifest_digest
    }

    expected_image_reference = image["reference"]

    assert {:ok, %{"reference" => ^expected_image_reference}} =
             AgentVMMHostClient.import_workload_image(image, workload.id)

    settle_receive({:host_import_request, "gateway-a", ^first_session, import_headers})
    assert_received {:host_import_timeout, 760_000}
    assert import_headers["content-length"] == "0"
    assert import_headers["x-comma-archive-size"] == Integer.to_string(byte_size("erofs-archive"))
    assert import_headers["x-comma-archive-url"] == image["archiveUrl"]
    assert import_headers["x-comma-image-reference"] == image["reference"]

    legacy_oci_image = %{
      image
      | "archiveUrl" =>
          "https://comma-release.afk.surf/runtime-bundles/sha256/#{String.duplicate("a", 64)}.oci.tar"
    }

    assert {:ok, %{"reference" => ^expected_image_reference}} =
             AgentVMMHostClient.import_workload_image(legacy_oci_image, workload.id)

    settle_receive({:host_import_request, "gateway-a", ^first_session, legacy_headers})
    assert_received {:host_import_timeout, 760_000}
    assert legacy_headers["x-comma-archive-url"] == legacy_oci_image["archiveUrl"]

    request_id = Map.fetch!(import_headers, "x-comma-import-request-id")

    assert byte_size(request_id) == 63

    expected_request_id =
      "import-" <>
        (:crypto.hash(
           :sha256,
           Enum.join(
             [
               image["manifestDigest"],
               image["class"],
               image["archiveSha256"],
               "1",
               workload.id
             ],
             "\n"
           )
         )
         |> Base.encode16(case: :lower)
         |> binary_part(0, 56))

    assert request_id == expected_request_id

    assert {:error, :invalid_image_import} =
             AgentVMMHostClient.import_workload_image(
               %{image | "reference" => "comma.local/runtime/station:mutable"},
               workload.id
             )

    assert {:error, :invalid_image_import} =
             AgentVMMHostClient.import_workload_image(
               %{
                 image
                 | "class" => "external",
                   "reference" => "comma.local/runtime/external@" <> manifest_digest
               },
               workload.id
             )

    assert {:error, :invalid_image_import} =
             AgentVMMHostClient.import_workload_image(
               Map.delete(image, "manifestDigest"),
               workload.id
             )

    Repo.update_all(AgentVMM.Session,
      set: [expires_at: DateTime.add(SystemsClock.utc_now(), 779, :second)]
    )

    assert {:error, :insufficient_session_authority} =
             AgentVMMHostClient.import_workload_image(image, workload.id)

    settle_refute_receive({:host_import_request, _, _, _}, 20)
    Repo.update_all(AgentVMM.Session, set: [expires_at: session_expiry])

    assert {:ok, %{"outcome" => "succeeded"}} =
             AgentVMMHostClient.start_process(
               %{"command" => ["sh"], "request_id" => "process-request-1"},
               workload.id
             )

    settle_receive({:host_request, "gateway-a", ^first_session, "process.start", process_args})
    assert process_args["request_id"] == "process-request-1"

    assert {:error, :invalid_command} =
             AgentVMMHostClient.start_process(
               %{"command" => ["sh"]},
               workload.id
             )

    assert {:error, :invalid_request_id} =
             AgentVMMHostClient.start_process(
               %{"command" => ["sh"], "request_id" => String.duplicate("x", 64)},
               workload.id
             )

    settle_refute_receive({:host_request, _, _, _, %{"command" => ["sh"]}}, 20)

    assert {:ok, _} =
             AgentVMMHostClient.runtime_execution(
               "release",
               %{
                 "action" => "release",
                 "target" => execution_target,
                 "execution_id" => "execution-1",
                 "kind" => "main_execution"
               },
               workload.id
             )

    settle_receive(
      {:host_request, "gateway-a", ^first_session, "compute.execution.release", execution_release}
    )

    assert execution_release["execution_id"] == "execution-1"
    assert execution_release["expected_instance_id"] == execution_target["container_instance_id"]

    assert {:ok, _} =
             AgentVMMHostClient.import_workload_image(image, workload.id)

    settle_receive({:host_import_request, "gateway-a", ^first_session, renewed_headers})
    assert renewed_headers["x-comma-import-request-id"] == request_id

    Repo.update_all(AgentVMM.Session, set: [gateway_instance_id: "comma-1"])

    Repo.update_all(AgentVMM.Registration,
      set: [current_gateway_instance_id: "comma-1"]
    )

    assert {:ok, _} =
             AgentVMMHostClient.call(
               :workspace_stat,
               %{"path" => "replica"},
               workload.id
             )

    settle_receive({:host_request, "comma-1", ^first_session, "compute.workspace.stat", _})

    revision_before_stale = Repo.get!(Compute.Allocation, allocation.id).revision

    SystemsRuntime.put_env(
      :salix_store,
      :agent_vmm_host_client_test_result,
      :stream_stale
    )

    assert {:error, :stale_session} =
             AgentVMMHostClient.import_workload_image(image, workload.id)

    assert Repo.get_by!(AgentVMM.Session, allocation_generation: 1).status == "stale"
    assert Repo.get!(Compute.Allocation, allocation.id).revision == revision_before_stale + 1
    settle_receive({:host_import_request, _, _, _})
    Repo.update_all(AgentVMM.Session, set: [status: "ready"])
    revision_before_stale = Repo.get!(Compute.Allocation, allocation.id).revision

    SystemsRuntime.put_env(
      :salix_store,
      :agent_vmm_host_client_test_result,
      {:error, :stale_session}
    )

    assert {:error, :stale_session} =
             AgentVMMHostClient.call(:workspace_stat, %{"path" => "vanished"}, workload.id)

    assert Repo.get_by!(AgentVMM.Session, allocation_generation: 1).status == "stale"
    assert Repo.get!(Compute.Allocation, allocation.id).revision == revision_before_stale + 1

    assert {:error, :not_found} =
             AgentVMMHostClient.call(:workspace_stat, %{"path" => "vanished"}, workload.id)

    settle_receive({:host_request, _, _, _, %{"path" => "vanished"}})
    settle_refute_receive({:host_request, _, _, _, %{"path" => "vanished"}})

    assert {:error, :not_found} =
             AgentVMMHostClient.call(:workspace_stat, %{"path" => "."}, "other")

    assert {:error, :revision_conflict} =
             Compute.update_environment_intent(environment.id, environment.revision - 1, %{
               desired_state: "revoked"
             })

    # Lock the current row for the lifecycle mutation.
    assert {:ok, {:ok, revoked}} =
             Repo.transaction(fn ->
               current =
                 Repo.one!(
                   from(e in Compute.Environment,
                     where: e.id == ^environment.id,
                     lock: "FOR UPDATE"
                   )
                 )

               Compute.update_environment_intent(current.id, current.revision, %{
                 desired_state: "revoked"
               })
             end)

    assert revoked.generation == 2

    assert {:error, :not_found} =
             AgentVMMHostClient.call(
               :workspace_stat,
               %{"path" => "after-revoke"},
               workload.id
             )

    settle_refute_receive({:host_request, _, _, _, _})
  end

  test "a session without an active station_vmm lease or caller is unavailable, not stale" do
    %{workload: workload} = ready_host_workload!("shell")

    # No session caller or active station_vmm lease: target is unavailable.
    SystemsRuntime.delete_env(:salix_store, :agent_vmm_session_caller)

    assert {:error, :runtime_execution_target_unavailable} =
             AgentVMMHostClient.list_processes(%{}, workload.id)

    settle_refute_receive({:host_request, _, _, _, _})

    # The Host may still hold the session: Salix keeps it rather than marking it stale.
    assert {:ok, session} = AgentVMM.current_host_session_for_workload(workload.id)
    assert session.status == "ready"
  end

  test "Shell commands use Host authority without a Runtime Agent and retain target fences" do
    %{workload: workload, runtime: runtime, allocation: allocation} =
      ready_host_workload!("shell")

    Repo.update_all(from(r in Compute.RuntimeInstance, where: r.id == ^runtime.id),
      set: [status: "disconnected", readiness: "pending", caught_up_epoch: "0"]
    )

    assert {:ok, _} = AgentVMMHostClient.list_processes(%{}, workload.id)
    settle_receive({:host_request, "gateway-a", session, "process.list", %{}})

    assert session == %{
             registration_id: "registration",
             allocation_id: "allocation",
             allocation_generation: 1,
             connection_epoch: "4"
           }

    assert {:ok, _} =
             AgentVMMHostClient.start_process(
               %{"command" => ["printf", "ok"], "request_id" => "shell-start"},
               workload.id
             )

    settle_receive({:host_request, _, _, _, %{"request_id" => "shell-start"}})
    assert {:error, :not_found} = AgentVMMHostClient.execution_target(workload.id)

    for kind <- ["external_worker", "meeting_runtime", "service"] do
      Repo.update_all(from(w in Compute.Workload, where: w.id == ^workload.id), set: [kind: kind])
      assert {:error, :not_found} = AgentVMMHostClient.list_processes(%{}, workload.id)
    end

    Repo.update_all(Compute.Workload, set: [kind: "shell"])

    for phase <- ["stopping", "replacing", "verifying"] do
      Repo.update_all(Compute.Workload, set: [runtime_update: %{"phase" => phase}])
      assert {:error, :workload_updating} = AgentVMMHostClient.list_processes(%{}, workload.id)
    end

    Repo.update_all(Compute.Workload, set: [runtime_update: nil])
    Repo.update_all(AgentVMM.Registration, set: [status: "revoked"])
    assert {:error, :not_found} = AgentVMMHostClient.list_processes(%{}, workload.id)
    Repo.update_all(AgentVMM.Registration, set: [status: "ready"])
    Repo.update_all(AgentVMM.Session, set: [status: "stale"])
    assert {:error, :not_found} = AgentVMMHostClient.list_processes(%{}, workload.id)
    Repo.update_all(AgentVMM.Session, set: [status: "ready"])
    Repo.update_all(Compute.Allocation, set: [generation: allocation.generation + 1])
    assert {:error, :not_found} = AgentVMMHostClient.list_processes(%{}, workload.id)
    Repo.update_all(Compute.Allocation, set: [generation: allocation.generation])
    settle_refute_receive({:host_request, _, _, _, _})
    assert {:ok, _} = AgentVMMHostClient.list_processes(%{}, workload.id)
    settle_receive({:host_request, "gateway-a", ^session, "process.list", %{}})
  end

  test "workspace list, read, and write bind the workload /workspace volume_id while stat omits it" do
    %{workload: workload} = ready_host_workload!("shell")
    volume_id = "salix-vol-" <> String.duplicate("a", 52)

    Repo.update_all(from(w in Compute.Workload, where: w.id == ^workload.id),
      set: [
        spec: %{
          "volume_requirements" => [
            %{
              "role" => "provider_state",
              "volume_id" => volume_id,
              "destination" => "/workspace",
              "owner_uid" => 10_001,
              "owner_gid" => 10_001,
              "mode" => 0o755,
              "read_only" => false
            }
          ]
        }
      ]
    )

    assert {:ok, _} = AgentVMMHostClient.call(:workspace_list, %{"path" => "."}, workload.id)

    settle_receive(
      {:host_request, "gateway-a", _, "compute.workspace.list",
       %{"path" => ".", "volume_id" => ^volume_id}}
    )

    assert {:ok, _} =
             AgentVMMHostClient.call(
               :workspace_read,
               %{"path" => "note.txt", "volume_id" => ""},
               workload.id
             )

    settle_receive(
      {:host_request, "gateway-a", _, "compute.workspace.read",
       %{"path" => "note.txt", "volume_id" => ^volume_id}}
    )

    assert {:ok, _} =
             AgentVMMHostClient.call(
               :workspace_write,
               %{"path" => "note.txt", "content_base64" => Base.encode64("hi")},
               workload.id
             )

    settle_receive(
      {:host_request, "gateway-a", _, "compute.workspace.write",
       %{"path" => "note.txt", "volume_id" => ^volume_id}}
    )

    assert {:ok, _} =
             AgentVMMHostClient.call(
               :workspace_read,
               %{"path" => "note.txt", "volume_id" => "explicit-vol"},
               workload.id
             )

    settle_receive(
      {:host_request, "gateway-a", _, "compute.workspace.read",
       %{"path" => "note.txt", "volume_id" => "explicit-vol"}}
    )

    assert {:ok, _} = AgentVMMHostClient.call(:workspace_stat, %{"path" => "."}, workload.id)
    settle_receive({:host_request, "gateway-a", _, "compute.workspace.stat", stat_payload})
    refute Map.has_key?(stat_payload, "volume_id")
  end

  test "tail_process validates wait_ms bounds and forwards valid wait_ms" do
    %{workload: workload} = ready_host_workload!("shell")

    assert {:ok, _} =
             AgentVMMHostClient.tail_process(
               %{"process_id" => "proc-1", "wait_ms" => 0},
               workload.id
             )

    settle_receive(
      {:host_request, "gateway-a", _, "process.tail", %{"process_id" => "proc-1", "wait_ms" => 0}}
    )

    assert {:ok, _} =
             AgentVMMHostClient.tail_process(
               %{"process_id" => "proc-1", "wait_ms" => 30_000},
               workload.id
             )

    settle_receive(
      {:host_request, "gateway-a", _, "process.tail",
       %{"process_id" => "proc-1", "wait_ms" => 30_000}}
    )

    for invalid <- [-1, 30_001, "100", 1.5] do
      assert {:error, :invalid_wait_ms} =
               AgentVMMHostClient.tail_process(
                 %{"process_id" => "proc-1", "wait_ms" => invalid},
                 workload.id
               )
    end

    settle_refute_receive({:host_request, _, _, "process.tail", _})
  end

  test "stop_process validates optional signal values" do
    %{workload: workload} = ready_host_workload!("shell")

    for signal <- ["term", "int", "kill", "TERM"] do
      assert {:ok, _} =
               AgentVMMHostClient.stop_process(
                 %{"process_id" => "proc-1", "signal" => signal},
                 workload.id
               )

      settle_receive(
        {:host_request, "gateway-a", _, "process.stop",
         %{"process_id" => "proc-1", "signal" => ^signal}}
      )
    end

    for invalid <- ["hup", "SIGKILL", 9] do
      assert {:error, :invalid_process_signal} =
               AgentVMMHostClient.stop_process(
                 %{"process_id" => "proc-1", "signal" => invalid},
                 workload.id
               )
    end

    settle_refute_receive({:host_request, _, _, "process.stop", _})
  end

  test "exec_workload validates optional timeout_ms, allows full option set, and scales worker timeout" do
    %{workload: workload} = ready_host_workload!("shell")

    assert {:ok, _} =
             AgentVMMHostClient.exec_workload(
               %{
                 "command" => ["sh", "-c", "echo ok"],
                 "env" => ["A=1"],
                 "workdir" => "/workspace",
                 "user" => "10001:10001",
                 "timeout_ms" => 180_000,
                 "request_id" => "exec-timeout-valid"
               },
               workload.id
             )

    settle_receive(
      {:host_request, "gateway-a", _, "compute.exec",
       %{"command" => ["sh", "-c", "echo ok"], "timeout_ms" => 180_000}}
    )

    assert_received {:host_exec_timeout, 200_000}

    assert {:ok, _} =
             AgentVMMHostClient.exec_workload(
               %{"command" => ["true"], "timeout_ms" => 1_000},
               workload.id
             )

    settle_receive({:host_request, "gateway-a", _, "compute.exec", %{"timeout_ms" => 1_000}})
    assert_received {:host_exec_timeout, 95_000}

    assert {:ok, _} =
             AgentVMMHostClient.exec_workload(
               %{"command" => ["true"], "timeout_ms" => 300_000},
               workload.id
             )

    settle_receive({:host_request, "gateway-a", _, "compute.exec", %{"timeout_ms" => 300_000}})
    assert_received {:host_exec_timeout, 320_000}

    for invalid <- [0, 999, 300_001, "60000", 1.5] do
      assert {:error, :invalid_timeout_ms} =
               AgentVMMHostClient.exec_workload(
                 %{"command" => ["true"], "timeout_ms" => invalid},
                 workload.id
               )
    end

    settle_refute_receive({:host_request, _, _, "compute.exec", _})
  end

  defp ready_host_workload!(kind) do
    {:ok, _} =
      SalixStore.AgentVMMFixtures.registration(%{
        id: "registration",
        tenant_id: "tenant",
        group_id: "group",
        device_id: "device",
        credential: String.duplicate("e", 32)
      })

    Repo.update_all(AgentVMM.Registration, set: [status: "ready", desired_enabled: true])

    {:ok, pool} =
      Compute.create_pool(%{
        id: "pool",
        tenant_id: "tenant",
        name: "pool",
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
        provider_ref: "registration"
      })

    assert {:ok, :ok} =
             AgentVMM.observe_registration("registration", "gateway-a", %{
               "connectionEpoch" => "3",
               "inventoryWatermark" => 0,
               "inventory" => []
             })

    {:ok, allocation} =
      Compute.allocate(%{
        id: "allocation",
        environment_id: environment.id,
        provider_binding_id: binding.id,
        generation: 1
      })

    assert {:ok, :ok} =
             AgentVMM.observe_registration("registration", "gateway-a", %{
               "connectionEpoch" => "4",
               "inventoryWatermark" => 1,
               "inventory" => [
                 %{
                   "allocationId" => allocation.id,
                   "revision" => "1",
                   "state" => "ALLOCATION_STATE_READY"
                 }
               ]
             })

    allocation = Repo.get!(Compute.Allocation, allocation.id)

    {:ok, workload} =
      Compute.create_workload(%{
        id: "workload",
        environment_id: environment.id,
        allocation_id: allocation.id,
        kind: kind,
        template_key: if(kind == "shell", do: "shell.default"),
        generation: 1
      })

    {:ok, runtime} =
      Compute.observe_runtime(%{
        id: "runtime",
        workload_id: workload.id,
        allocation_id: allocation.id,
        generation: 1,
        connection_epoch: "4"
      })

    assert {:ok, _runtime} = Compute.complete_runtime_catch_up(runtime.id, runtime.revision, "4")

    {:ok, allocation} =
      Compute.observe_allocation_facts(
        allocation.id,
        allocation.revision,
        1,
        %{
          "container_status" => "running",
          "current_container" => %{"id" => "main", "instance_id" => "instance-1"},
          "runtime_container_instance_id" => "instance-1",
          "runtime_execution_epoch" => "4",
          "runtime_verified_host_epoch" => "4"
        },
        []
      )

    session_expiry = DateTime.add(SystemsClock.utc_now(), 900, :second)
    session_expires_unix_millis = DateTime.to_unix(session_expiry, :millisecond)

    tunnel_one =
      issue_open_session_command!(
        allocation,
        workload,
        allocation.generation,
        session_expires_unix_millis
      )

    assert {:error, :stale_session} =
             AgentVMM.observe_session("registration", "gateway-a", %{
               "allocationId" => allocation.id,
               "allocationGeneration" => 9,
               "connectionEpoch" => "4",
               "tunnelNonce" => tunnel_one,
               "expiresUnixMillis" => session_expires_unix_millis
             })

    assert {:ok, :ok} =
             AgentVMM.observe_session("registration", "gateway-a", %{
               "allocationId" => allocation.id,
               "allocationGeneration" => 1,
               "connectionEpoch" => "4",
               "tunnelNonce" => tunnel_one,
               "expiresUnixMillis" => session_expires_unix_millis
             })

    %{
      workload: workload,
      allocation: allocation,
      runtime: runtime,
      environment: environment,
      session_expiry: session_expiry
    }
  end

  defp issue_open_session_command!(
         allocation,
         workload,
         allocation_generation,
         expires_unix_millis
       ) do
    id = SystemsRuntime.Proc.uuid()

    assert {:ok, command} =
             Compute.enqueue_command(%{
               id: id,
               allocation_id: allocation.id,
               workload_id: workload.id,
               request_id: "open-session:#{allocation.revision}:#{allocation_generation}",
               kind: "runtime.open_session",
               classification: "desired_state",
               target_generation: allocation.generation,
               target_revision: allocation.revision,
               payload: %{
                 "command_json" => %{
                   "openSession" => %{
                     "allocationId" => allocation.id,
                     "allocationGeneration" => allocation_generation,
                     "executionOwnerId" => "runtime:#{workload.id}:#{workload.generation}"
                   }
                 }
               },
               deadline_at: DateTime.add(SystemsClock.utc_now(), 60, :second)
             })

    assert {1, _} =
             Repo.update_all(from(c in Compute.Command, where: c.id == ^id),
               set: [
                 status: "succeeded",
                 evidence: %{
                   "result" => %{
                     "sessionReady" => %{
                       "tunnelNonce" => "tunnel-#{allocation_generation}",
                       "expiresUnixMillis" => Integer.to_string(expires_unix_millis)
                     }
                   }
                 }
               ]
             )

    command && "tunnel-#{allocation_generation}"
  end

  defp restore(key, nil), do: SystemsRuntime.delete_env(:salix_store, key)
  defp restore(key, value), do: SystemsRuntime.put_env(:salix_store, key, value)

  defmodule FakeStationVMMClient do
    def call_leased(registration_id, env_id, owner_node, method, params, opts) do
      if test_pid = SystemsRuntime.get_env(:salix_store, :agent_vmm_host_client_test_pid) do
        SystemsRuntime.Proc.send(
          test_pid,
          {:station_vmm_call_leased, registration_id, env_id, owner_node, method, params, opts}
        )
      end

      case SystemsRuntime.get_env(:salix_store, :fake_station_vmm_reply) do
        nil -> {:ok, %{"outcome" => "succeeded", "via" => "station_vmm", "method" => method}}
        reply -> reply
      end
    end

    def open_stream_leased(registration_id, env_id, owner_node, kind, params, relay, opts) do
      if test_pid = SystemsRuntime.get_env(:salix_store, :agent_vmm_host_client_test_pid) do
        SystemsRuntime.Proc.send(
          test_pid,
          {:station_vmm_open_stream_leased, registration_id, env_id, owner_node, kind, params,
           relay, opts}
        )
      end

      {:ok,
       %{
         stream_id: "s-cutover-1",
         owner: self(),
         result: %{"ok" => true},
         send_credit: 262_144,
         recv_credit: 262_144
       }}
    end
  end

  test "routes through StationVMM when enabled and capability-advertised, preserves 1 query/dispatch, and falls back cleanly" do
    %{workload: workload, allocation: allocation} = ready_host_workload!("meeting_runtime")
    reg = Repo.get!(AgentVMM.Registration, "registration")

    sample_boot = %{
      "sandbox" => %{
        "scope_id" => reg.group_id,
        "sandbox_id" => "sandbox-1",
        "generation_id" => "gen-1"
      },
      "instance_id" => "inst-1",
      "boot_token_hash" => List.duplicate(7, 32)
    }

    prev_client = SystemsRuntime.get_env(:salix_store, :station_vmm_client)
    prev_enabled = SystemsRuntime.get_env(:salix_store, :station_vmm_routing_enabled)
    prev_reply = SystemsRuntime.get_env(:salix_store, :fake_station_vmm_reply)

    on_exit(fn ->
      restore(:station_vmm_client, prev_client)
      restore(:station_vmm_routing_enabled, prev_enabled)
      restore(:fake_station_vmm_reply, prev_reply)
    end)

    SystemsRuntime.put_env(:salix_store, :station_vmm_client, FakeStationVMMClient)
    SystemsRuntime.delete_env(:salix_store, :station_vmm_routing_enabled)

    # 1. Acquire a valid PG station_vmm lease with tenant & group match + advertised capabilities.
    {:ok, lease} =
      SalixStore.StationVMMLease.acquire_lease("registration", %{
        station_id: String.duplicate("ab", 32),
        env_id: "env-cutover-1",
        owner_node: to_string(node()),
        tenant_id: reg.tenant_id,
        group_id: reg.group_id,
        capabilities: %{
          "methods" => ["vmm.exec", "vmm.workspace", "vmm.stream_open", "vmm.container.start"]
        }
      })

    # Without a bound boot identity, legacy exec & open_stream do NOT misroute to StationVMM.
    assert {:ok, %{"outcome" => "succeeded", "exit_code" => 0}} =
             AgentVMMHostClient.exec_workload(%{"command" => ["/bin/true"]}, workload.id)

    settle_receive({:host_request, "gateway-a", _, "compute.exec", %{"command" => ["/bin/true"]}})

    assert {:error, :station_vmm_stream_unavailable} =
             AgentVMMHostClient.open_stream(workload.id, "exec", %{"command" => ["sh"]}, self())

    # Port 8183 must never bypass boot/request requirements for exec/logs streams.
    assert {:error, :station_vmm_stream_unavailable} =
             AgentVMMHostClient.open_stream(
               workload.id,
               "exec",
               %{"port" => 8183, "command" => ["sh"]},
               self()
             )

    # container_start with only definition (no start and no boot) falls back to legacy worker.
    assert {:ok, %{"outcome" => "succeeded"}} =
             AgentVMMHostClient.call(
               :container_start,
               %{"definition" => %{"image" => "alpine"}},
               workload.id
             )

    settle_receive({:host_request, "gateway-a", _, "compute.container.start", _})

    # container_start with definition + boot_json (string, not boot object) also falls back to legacy worker.
    assert {:ok, %{"outcome" => "succeeded"}} =
             AgentVMMHostClient.call(
               :container_start,
               %{
                 "definition" => %{"image" => "alpine"},
                 "boot_json" => Jason.encode!(sample_boot)
               },
               workload.id
             )

    settle_receive({:host_request, "gateway-a", _, "compute.container.start", _})

    # container_start with definition + valid boot object routes to StationVMM.
    assert {:ok, %{"via" => "station_vmm", "method" => "vmm.container.start"}} =
             AgentVMMHostClient.call(
               :container_start,
               %{"definition" => %{"image" => "alpine"}, "boot" => sample_boot},
               workload.id
             )

    settle_receive(
      {:station_vmm_call_leased, "registration", "env-cutover-1", _, "vmm.container.start",
       %{"definition" => %{"image" => "alpine"}, "boot" => ^sample_boot}, _}
    )

    # Bind the dom0 boot identity on allocation.provider_observation.
    Repo.update_all(
      from(a in Compute.Allocation, where: a.id == ^allocation.id),
      set: [provider_observation: Map.put(allocation.provider_observation, "boot", sample_boot)]
    )

    # Routing defaults to true: with env unset and bound boot, active station_vmm lease routes through StationVMM.
    assert {:ok, %{"via" => "station_vmm", "method" => "vmm.exec"}} =
             AgentVMMHostClient.exec_workload(%{"command" => ["/bin/true"]}, workload.id)

    settle_receive(
      {:station_vmm_call_leased, "registration", "env-cutover-1", _, "vmm.exec",
       %{
         "command" => ["/bin/true"],
         "boot" => ^sample_boot,
         "registration_id" => "registration",
         "connection_epoch" => "1"
       }, _}
    )

    # Explicit false kill-switch falls back to legacy worker.
    SystemsRuntime.put_env(:salix_store, :station_vmm_routing_enabled, false)

    assert {:ok, %{"outcome" => "succeeded", "exit_code" => 0}} =
             AgentVMMHostClient.exec_workload(%{"command" => ["/bin/true"]}, workload.id)

    settle_receive({:host_request, "gateway-a", _, "compute.exec", %{"command" => ["/bin/true"]}})

    # 2. Re-enable default routing: exec, mapped workspace ops, and open_stream use call_leased/open_stream_leased
    # with strictly 1 SQL query per dispatch, and overwrite caller-supplied fence params.
    SystemsRuntime.delete_env(:salix_store, :station_vmm_routing_enabled)

    caller = self()
    handler = "vmm-cutover-single-query"

    :telemetry.attach(
      handler,
      [:salix_store, :repo, :query],
      fn _event, _measurements, _metadata, _ ->
        if self() == caller, do: send(caller, :vmm_cutover_query)
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:ok, %{"via" => "station_vmm", "method" => "vmm.exec"}} =
             AgentVMMHostClient.exec_workload(%{"command" => ["/bin/echo", "hi"]}, workload.id)

    assert_received :vmm_cutover_query
    refute_received :vmm_cutover_query

    settle_receive(
      {:station_vmm_call_leased, "registration", "env-cutover-1", _, "vmm.exec",
       %{"command" => ["/bin/echo", "hi"], "registration_id" => "registration"}, _}
    )

    assert {:ok, %{"via" => "station_vmm", "method" => "vmm.workspace"}} =
             AgentVMMHostClient.call(:workspace_list, %{"path" => "."}, workload.id)

    assert_received :vmm_cutover_query
    refute_received :vmm_cutover_query

    settle_receive(
      {:station_vmm_call_leased, "registration", "env-cutover-1", _, "vmm.workspace",
       %{"op" => "list", "path" => "."}, _}
    )

    # Unmapped operations (e.g. process.list) stay on legacy worker with the legacy gateway's epoch (not station_vmm epoch).
    assert {:ok, _} = AgentVMMHostClient.list_processes(%{}, workload.id)
    assert_received :vmm_cutover_query
    refute_received :vmm_cutover_query
    settle_receive({:host_request, "gateway-a", %{connection_epoch: "4"}, "process.list", %{}})

    assert {:ok, %{stream_id: "s-cutover-1"}} =
             AgentVMMHostClient.open_stream(
               workload.id,
               "exec",
               %{
                 "command" => ["sh"],
                 "request" => %{"StreamExec" => %{"argv" => ["sh"]}},
                 "registration_id" => "spoofed"
               },
               self()
             )

    assert_received :vmm_cutover_query
    refute_received :vmm_cutover_query

    settle_receive(
      {:station_vmm_open_stream_leased, "registration", "env-cutover-1", _, "exec",
       %{
         "command" => ["sh"],
         "boot" => ^sample_boot,
         "request" => %{"StreamExec" => %{"argv" => ["sh"]}},
         "registration_id" => "registration",
         "connection_epoch" => "1"
       }, _, _}
    )

    # 3. Pre-send unavailability (:vmm_owner_node_unavailable / :vmm_env_not_registered) falls back transparently.
    for pre_send_err <- [:vmm_owner_node_unavailable, :vmm_env_not_registered] do
      SystemsRuntime.put_env(:salix_store, :fake_station_vmm_reply, {:error, pre_send_err})

      assert {:ok, %{"outcome" => "succeeded", "exit_code" => 0}} =
               AgentVMMHostClient.exec_workload(%{"command" => ["/bin/true"]}, workload.id)

      settle_receive(
        {:host_request, "gateway-a", _, "compute.exec", %{"command" => ["/bin/true"]}}
      )
    end

    # Post-send transport/erpc/host errors are normalized to {:error, :gateway_unavailable} without retrying.
    for post_send_err <- [:disconnected, :vmm_erpc_failed, "raw host error"] do
      SystemsRuntime.put_env(:salix_store, :fake_station_vmm_reply, {:error, post_send_err})

      assert {:error, :gateway_unavailable} =
               AgentVMMHostClient.exec_workload(%{"command" => ["/bin/true"]}, workload.id)

      settle_refute_receive({:host_request, _, _, _, _})
    end

    SystemsRuntime.delete_env(:salix_store, :fake_station_vmm_reply)

    # 4. Releasing PG lease falls back transparently to legacy worker and closes open_stream.
    assert :ok == SalixStore.StationVMMLease.release_lease("registration", lease.epoch)

    assert {:ok, %{"outcome" => "succeeded", "exit_code" => 0}} =
             AgentVMMHostClient.exec_workload(%{"command" => ["/bin/true"]}, workload.id)

    settle_receive({:host_request, "gateway-a", _, "compute.exec", %{"command" => ["/bin/true"]}})

    assert {:error, :station_vmm_stream_unavailable} =
             AgentVMMHostClient.open_stream(workload.id, "exec", %{}, self())
  end

  test "schedules and routes full container, image, volume, and process RPCs via StationVMM without agent_vmm_sessions" do
    %{workload: workload, allocation: allocation} = ready_host_workload!("shell")
    reg = Repo.get!(AgentVMM.Registration, "registration")

    sample_boot = %{
      "sandbox" => %{
        "scope_id" => reg.group_id,
        "sandbox_id" => "sandbox-pure",
        "generation_id" => "gen-1"
      },
      "instance_id" => "inst-pure",
      "boot_token_hash" => List.duplicate(9, 32)
    }

    prev_client = SystemsRuntime.get_env(:salix_store, :station_vmm_client)
    prev_enabled = SystemsRuntime.get_env(:salix_store, :station_vmm_routing_enabled)
    prev_reply = SystemsRuntime.get_env(:salix_store, :fake_station_vmm_reply)

    on_exit(fn ->
      restore(:station_vmm_client, prev_client)
      restore(:station_vmm_routing_enabled, prev_enabled)
      restore(:fake_station_vmm_reply, prev_reply)
    end)

    SystemsRuntime.put_env(:salix_store, :station_vmm_client, FakeStationVMMClient)
    SystemsRuntime.delete_env(:salix_store, :station_vmm_routing_enabled)
    SystemsRuntime.delete_env(:salix_store, :fake_station_vmm_reply)

    # Remove all legacy agent_vmm_sessions rows and clear legacy gateway fields on Registration.
    Repo.delete_all(AgentVMM.Session)

    Repo.update_all(
      from(r in AgentVMM.Registration, where: r.id == "registration"),
      set: [current_gateway_instance_id: nil, current_connection_epoch: nil]
    )

    Repo.update_all(
      from(a in Compute.Allocation, where: a.id == ^allocation.id),
      set: [provider_observation: Map.put(allocation.provider_observation, "boot", sample_boot)]
    )

    # Without a StationVMMLease or legacy session, projection is not schedulable.
    assert {:ok, %{session: nil}} =
             AgentVMM.current_session_projection_for_workload(workload.id)

    all_methods = [
      "vmm.exec",
      "vmm.container.create",
      "vmm.container.start",
      "vmm.container.list",
      "vmm.container.stop",
      "vmm.container.delete",
      "vmm.image.list",
      "vmm.image.import",
      "vmm.volume.create",
      "vmm.volume.list",
      "vmm.volume.delete",
      "vmm.process.start",
      "vmm.process.write",
      "vmm.process.tail",
      "vmm.process.stop",
      "vmm.workspace",
      "vmm.build_vm",
      "vmm.stream_open",
      "vmm.stream_close"
    ]

    {:ok, _lease} =
      SalixStore.StationVMMLease.acquire_lease("registration", %{
        station_id: String.duplicate("ab", 32),
        env_id: "env-pure-station-vmm",
        owner_node: to_string(node()),
        tenant_id: reg.tenant_id,
        group_id: reg.group_id,
        capabilities: %{"methods" => all_methods}
      })

    assert {:ok, %{session: %AgentVMM.Session{gateway_instance_id: nil}}} =
             AgentVMM.current_session_projection_for_workload(workload.id)

    # Incomplete dom0 shapes (bare id without start/volume, build_run without scope) never misroute to StationVMM.
    assert {:error, :gateway_unavailable} =
             AgentVMMHostClient.call(:container_start, %{"id" => "item-1"}, workload.id)

    assert {:error, :gateway_unavailable} =
             AgentVMMHostClient.call(:volume_create, %{"id" => "item-1"}, workload.id)

    assert {:error, :gateway_unavailable} =
             AgentVMMHostClient.build_workload(%{"dockerfile" => "FROM alpine"}, workload.id)

    settle_refute_receive({:station_vmm_call_leased, _, _, _, _, _, _})

    # Contract-aligned payloads route cleanly to StationVMM with bound boot / scope_id attached.
    for {op, payload, expected_method} <- [
          {:container_create, %{"start" => %{"image" => "alpine"}}, "vmm.container.create"},
          {:container_start, %{"start" => %{"image" => "alpine"}}, "vmm.container.start"},
          {:container_list, %{}, "vmm.container.list"},
          {:container_stop, %{"container_id" => "sandbox-pure"}, "vmm.container.stop"},
          {:container_delete, %{"container_id" => "sandbox-pure"}, "vmm.container.delete"},
          {:image_list, %{}, "vmm.image.list"},
          {:volume_create, %{"volume" => %{"scope_id" => reg.group_id, "volume_id" => "vol-1"}},
           "vmm.volume.create"},
          {:volume_list, %{}, "vmm.volume.list"},
          {:volume_delete, %{"volume_id" => "vol-1"}, "vmm.volume.delete"}
        ] do
      assert {:ok, %{"via" => "station_vmm", "method" => ^expected_method}} =
               AgentVMMHostClient.call(op, payload, workload.id)

      settle_receive(
        {:station_vmm_call_leased, "registration", "env-pure-station-vmm", _, ^expected_method,
         %{"registration_id" => "registration", "connection_epoch" => "1"}, _}
      )
    end

    # Stop/delete MUST NEVER attach container A's boot to target container B, and MUST reject
    # explicit boot or boot_json whose sandbox_id does not match target container_id.
    sample_boot_json = Jason.encode!(sample_boot)

    for op <- [:container_stop, :container_delete] do
      assert {:error, :mismatched_container_boot} =
               AgentVMMHostClient.call(op, %{"container_id" => "other-sandbox"}, workload.id)

      assert {:error, :mismatched_container_boot} =
               AgentVMMHostClient.call(
                 op,
                 %{"container_id" => "other-sandbox", "boot" => sample_boot},
                 workload.id
               )

      assert {:error, :mismatched_container_boot} =
               AgentVMMHostClient.call(
                 op,
                 %{"container_id" => "other-sandbox", "boot_json" => sample_boot_json},
                 workload.id
               )

      assert {:error, :mismatched_container_boot} =
               AgentVMMHostClient.call(
                 op,
                 %{"container_id" => "sandbox-pure", "boot_json" => "not-json"},
                 workload.id
               )
    end

    settle_refute_receive({:station_vmm_call_leased, _, _, _, _, _, _})

    # Inspect (vmm.container.list) returns host-wide VMs: filter strictly to valid boot matching
    # the current scope_id, dropping unverified neighbors (boot: nil) and other-scope containers.
    foreign_boot = %{
      "sandbox" => %{
        "scope_id" => "other-scope",
        "sandbox_id" => "sandbox-foreign",
        "generation_id" => "gen-9"
      },
      "instance_id" => "inst-foreign",
      "boot_token_hash" => List.duplicate(7, 32)
    }

    SystemsRuntime.put_env(
      :salix_store,
      :fake_station_vmm_reply,
      {:ok,
       %{
         "ok" => true,
         "containers" => [
           %{"boot" => nil, "l4h_vm_id" => "vm-unverified", "state" => "unverified"},
           %{
             "boot" => foreign_boot,
             "l4h_vm_id" => "vm-foreign",
             "state" => "verified",
             "quiesced" => false
           },
           %{
             "boot" => sample_boot,
             "l4h_vm_id" => "vm-own",
             "state" => "verified",
             "quiesced" => false
           }
         ]
       }}
    )

    assert {:ok, %{"containers" => [only_container]}} =
             AgentVMMHostClient.provider_call(:container_list, %{}, workload.id)

    assert only_container["id"] == "sandbox-pure"
    assert only_container["vm_id"] == "vm-own"
    assert only_container["state"] == "CONTAINER_STATE_RUNNING"
    assert only_container["boot"] == sample_boot

    SystemsRuntime.delete_env(:salix_store, :fake_station_vmm_reply)

    assert {:ok, %{"via" => "station_vmm", "method" => "vmm.process.start"}} =
             AgentVMMHostClient.start_process(
               %{"command" => ["/bin/cat"], "request_id" => "proc-req-1"},
               workload.id
             )

    settle_receive(
      {:station_vmm_call_leased, "registration", "env-pure-station-vmm", _, "vmm.process.start",
       %{"command" => ["/bin/cat"], "request_id" => "proc-req-1", "boot" => ^sample_boot}, _}
    )

    assert {:ok, %{"via" => "station_vmm", "method" => "vmm.process.write"}} =
             AgentVMMHostClient.write_process(
               %{"process_id" => "proc-1", "data_base64" => Base.encode64("hi")},
               workload.id
             )

    settle_receive(
      {:station_vmm_call_leased, "registration", "env-pure-station-vmm", _, "vmm.process.write",
       %{"process_id" => "proc-1", "boot" => ^sample_boot}, _}
    )

    assert {:ok, %{"via" => "station_vmm", "method" => "vmm.process.tail"}} =
             AgentVMMHostClient.tail_process(
               %{"process_id" => "proc-1", "wait_ms" => 500},
               workload.id
             )

    settle_receive(
      {:station_vmm_call_leased, "registration", "env-pure-station-vmm", _, "vmm.process.tail",
       %{"process_id" => "proc-1", "wait_ms" => 500, "boot" => ^sample_boot}, _}
    )

    assert {:ok, %{"via" => "station_vmm", "method" => "vmm.process.stop"}} =
             AgentVMMHostClient.stop_process(
               %{"process_id" => "proc-1", "signal" => "term"},
               workload.id
             )

    settle_receive(
      {:station_vmm_call_leased, "registration", "env-pure-station-vmm", _, "vmm.process.stop",
       %{"process_id" => "proc-1", "signal" => "term", "boot" => ^sample_boot}, _}
    )
  end

  test "pure station_vmm projection bounds expires_at to lease TTL and enforces runtime host_epoch fencing across reconnects" do
    %{workload: workload, allocation: allocation} = ready_host_workload!("meeting_runtime")
    reg = Repo.get!(AgentVMM.Registration, "registration")
    prev_client = SystemsRuntime.get_env(:salix_store, :station_vmm_client)
    prev_enabled = SystemsRuntime.get_env(:salix_store, :station_vmm_routing_enabled)

    on_exit(fn ->
      restore(:station_vmm_client, prev_client)
      restore(:station_vmm_routing_enabled, prev_enabled)
    end)

    SystemsRuntime.put_env(:salix_store, :station_vmm_client, FakeStationVMMClient)
    SystemsRuntime.delete_env(:salix_store, :station_vmm_routing_enabled)

    Repo.delete_all(AgentVMM.Session)

    Repo.update_all(
      from(r in AgentVMM.Registration, where: r.id == "registration"),
      set: [current_gateway_instance_id: nil, current_connection_epoch: nil]
    )

    {:ok, lease1} =
      SalixStore.StationVMMLease.acquire_lease(
        "registration",
        %{
          station_id: String.duplicate("ab", 32),
          env_id: "env-fence-1",
          owner_node: to_string(node()),
          tenant_id: reg.tenant_id,
          group_id: reg.group_id,
          capabilities: %{"methods" => ["vmm.exec"]}
        },
        lease_ttl_ms: 30_000
      )

    # Synthesized session separates renewable lease_expires_at from long-lived authorization expires_at.
    assert {:ok,
            %{
              session: %AgentVMM.Session{
                transport: :station_vmm,
                expires_at: projected_exp,
                lease_expires_at: projected_lease_exp,
                connection_epoch: "1"
              }
            }} = AgentVMM.current_session_projection_for_workload(workload.id)

    assert DateTime.compare(projected_lease_exp, lease1.lease_expires_at) == :eq
    assert DateTime.compare(projected_exp, lease1.lease_expires_at) == :gt

    # Mismatched runtime_verified_host_epoch ("epoch-1" != "1") is rejected for non-shell workloads.
    assert {:error, :not_found} =
             AgentVMMHostClient.exec_workload(%{"command" => ["/bin/true"]}, workload.id)

    # Once runtime verifies host epoch "1", dispatch succeeds with station_vmm epoch "1".
    sample_boot = %{
      "sandbox" => %{
        "scope_id" => reg.group_id,
        "sandbox_id" => "sandbox-fence",
        "generation_id" => "gen-1"
      },
      "instance_id" => "inst-fence",
      "boot_token_hash" => List.duplicate(11, 32)
    }

    obs1 =
      allocation.provider_observation
      |> Map.put("runtime_verified_host_epoch", "1")
      |> Map.put("boot", sample_boot)

    Repo.update_all(
      from(a in Compute.Allocation, where: a.id == ^allocation.id),
      set: [provider_observation: obs1]
    )

    assert {:ok, %{"via" => "station_vmm", "method" => "vmm.exec"}} =
             AgentVMMHostClient.exec_workload(%{"command" => ["/bin/true"]}, workload.id)

    settle_receive(
      {:station_vmm_call_leased, "registration", "env-fence-1", _, "vmm.exec",
       %{"connection_epoch" => "1", "boot" => ^sample_boot}, _}
    )

    # Reconnect bumps epoch to 2 -> stale verified epoch "1" is fenced until updated to "2".
    {:ok, %{epoch: 2}} =
      SalixStore.StationVMMLease.acquire_lease("registration", %{
        station_id: String.duplicate("ab", 32),
        env_id: "env-fence-2",
        owner_node: to_string(node()),
        tenant_id: reg.tenant_id,
        group_id: reg.group_id,
        capabilities: %{"methods" => ["vmm.exec"]}
      })

    assert {:error, :not_found} =
             AgentVMMHostClient.exec_workload(%{"command" => ["/bin/true"]}, workload.id)

    obs2 = Map.put(obs1, "runtime_verified_host_epoch", "2")

    Repo.update_all(
      from(a in Compute.Allocation, where: a.id == ^allocation.id),
      set: [provider_observation: obs2]
    )

    assert {:ok, %{"via" => "station_vmm", "method" => "vmm.exec"}} =
             AgentVMMHostClient.exec_workload(%{"command" => ["/bin/true"]}, workload.id)

    settle_receive(
      {:station_vmm_call_leased, "registration", "env-fence-2", _, "vmm.exec",
       %{"connection_epoch" => "2", "boot" => ^sample_boot}, _}
    )
  end

  test "dual-channel disconnect ordering keeps connected true while either transport is live and clears when both end" do
    %{workload: _workload} = ready_host_workload!("shell")
    reg = Repo.get!(AgentVMM.Registration, "registration")
    now = SystemsClock.utc_now()

    # Order A: Station disconnects while active legacy gateway session exists -> stays online.
    {:ok, lease1} =
      SalixStore.StationVMMLease.acquire_lease(
        "registration",
        %{
          station_id: String.duplicate("ab", 32),
          env_id: "env-dc-1",
          owner_node: to_string(node()),
          tenant_id: reg.tenant_id,
          group_id: reg.group_id
        },
        now: now,
        lease_ttl_ms: 10_000
      )

    assert :ok == SalixStore.StationVMMLease.release_lease("registration", lease1.epoch, now: now)
    assert Repo.get!(AgentVMM.Registration, "registration").connected == true

    # Order B: Legacy gateway disconnects FIRST while Station lease is active -> stays online,
    # then Station disconnects SECOND -> goes offline.
    {:ok, lease2} =
      SalixStore.StationVMMLease.acquire_lease(
        "registration",
        %{
          station_id: String.duplicate("ab", 32),
          env_id: "env-dc-2",
          owner_node: to_string(node()),
          tenant_id: reg.tenant_id,
          group_id: reg.group_id
        },
        lease_ttl_ms: 60_000
      )

    assert {:ok, _} = AgentVMM.mark_connection_lost("registration", "gateway-a", "4")
    assert Repo.get!(AgentVMM.Registration, "registration").connected == true

    assert :ok == SalixStore.StationVMMLease.release_lease("registration", lease2.epoch)
    assert Repo.get!(AgentVMM.Registration, "registration").connected == false
  end
end
