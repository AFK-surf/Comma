defmodule SalixEnv.ComputeProviders.AgentVMM do
  @moduledoc """
  Agent VMM provider refinement for the provider-neutral Compute contract.

  Durable command creation does not consume a transport sequence. Delivery
  allocates the sequence when it claims the command.
  """

  @behaviour SalixEnv.ComputeProvider

  import Ecto.Query

  alias SalixStore.{
    AgentVMM,
    AgentVMMHostClient,
    Compute,
    Repo,
    RuntimeBundleCatalog
  }

  @minimum_container_log_limit_bytes 1_048_576
  @maximum_container_log_limit_bytes 67_108_864
  @provider_volume_destination "/workspace"
  @provider_volume_mode 0o700
  @provider_volume_owner 1_000

  @impl true
  def capabilities, do: [:runtime_exec, :runtime_process, :service_private]

  @impl true
  def allocate(allocation, workload, _opts) do
    case Repo.get(Compute.Allocation, field(allocation, :id)) do
      nil ->
        {:error, :not_found}

      current ->
        case allocation_connection(current) do
          {:ok, %{transport: :station_vmm, connection_epoch: epoch}} ->
            allocate_station_vmm(current, epoch)

          _ ->
            enqueue(current, workload, "allocation.ensure", "desired_state", %{})
        end
    end
  end

  @impl true
  def observe(allocation, _opts) do
    case Repo.get(Compute.Allocation, field(allocation, :id)) do
      nil ->
        {:error, :not_found}

      %{operation_outcome: "succeeded"} = current ->
        {:ok, %{outcome: :succeeded, resource: current}}

      %{operation_outcome: "failed"} = current ->
        {:ok, %{outcome: :failed, resource: current}}

      %{operation_outcome: "unknown_outcome"} = current ->
        {:ok, %{outcome: :unknown_outcome, resource: current}}

      %{operation_outcome: "pending"} = current ->
        {:ok, %{outcome: :pending, resource: current}}

      _ ->
        {:error, :invalid_operation_outcome}
    end
  end

  @impl true
  def release(allocation, opts) do
    case Repo.get(Compute.Allocation, field(allocation, :id)) do
      nil ->
        {:error, :not_found}

      %Compute.Allocation{status: "released"} ->
        {:error, :allocation_released}

      current ->
        case allocation_connection(current) do
          {:ok, %{transport: :station_vmm}} ->
            release_station_vmm(current, opts)

          _ ->
            case Compute.release_obligation(current.id, current.generation) do
              {:ok, command} -> {:ok, %{outcome: :pending, command: command}}
              {:error, _} = error -> error
            end
        end
    end
  end

  @impl true
  def bootstrap(allocation, workload, credential, opts) do
    if bootstrap_authorized?(credential, workload, opts) do
      current = Repo.get(Compute.Allocation, field(allocation, :id))

      cond do
        is_nil(current) ->
          {:error, :not_found}

        current.status != "ready" ->
          {:error, :allocation_not_ready}

        match?({:ok, %{transport: :station_vmm}}, allocation_connection(current)) ->
          {:ok, %{outcome: :succeeded, resource: current}}

        true ->
          enqueue_runtime_session(current, workload)
      end
    else
      {:error, :invalid_workload_credential}
    end
  end

  @doc "Advance one exact shell Workload by one idempotent provider operation."
  def reconcile(allocation, workload, opts \\ []) do
    SalixStore.ComputeWorkloadUpdate.with_lock(field(workload, :id), fn ->
      current_workload = Repo.get!(Compute.Workload, field(workload, :id))

      if current_workload.generation != field(workload, :generation),
        do: {:error, :stale_generation},
        else: reconcile_current(allocation, current_workload, opts)
    end)
  end

  defp reconcile_current(allocation, workload, opts) do
    current = Repo.get(Compute.Allocation, field(allocation, :id))
    observation = (current && current.provider_observation) || %{}

    cond do
      not is_nil(field(workload, :deletion)) ->
        SalixStore.ComputeWorkloadDeletion.advance(current, workload)

      is_nil(current) ->
        {:error, :not_found}

      current.status == "released" ->
        {:error, :allocation_released}

      provider_fact(current, "allocation_state", nil) == "retained" ->
        {:error, :allocation_retained}

      field(workload, :desired_state) == "draining" ->
        reconcile_drain(current, workload, opts)

      field(workload, :desired_state) == "stopped" ->
        reconcile_release(current, workload, opts)

      # A stored Workload of a retired template (the External Runtime's
      # external.*) is left as it is: no allocation, image or container
      # operation. The reconciler parks it for an operator; deletion still runs.
      retired_runtime_template?(workload) ->
        {:error, :runtime_template_retired}

      current.status != "ready" ->
        allocate(current, workload, opts)

      true ->
        reconcile_ready_workload(current, workload, observation)
    end
  end

  @doc """
  Stop the Workload's container and keep its volume: a Group's Cloud VM on a
  Host sleeps this way. `operation` names the stop, so a retry repeats the same
  Host requests. Answers `:stopped` once the Host lists the container stopped
  or absent.
  """
  def stop_container(allocation, workload, operation) when is_binary(operation) do
    with {:ok, _session} <- AgentVMM.current_host_session_for_workload(field(workload, :id)),
         {:ok, listed} <-
           AgentVMMHostClient.provider_call(:container_list, %{}, field(workload, :id)),
         {:ok, container} <- find_container(listed, container_id(workload)) do
      case container && normalize_container_state(container["state"]) do
        nil ->
          with {:ok, _} <- persist_absent_container(allocation), do: {:ok, :stopped}

        state when state in ["created", "stopped"] ->
          with {:ok, _} <- persist_container_facts(allocation, container), do: {:ok, :stopped}

        "running" ->
          stop_running_container(allocation, workload, container, operation)

        _ ->
          {:error, :invalid_container_state}
      end
    end
  end

  defp stop_running_container(allocation, workload, container, operation) do
    instance_id = container["instance_id"]
    quiesce_request_id = operation_request_id("sleep-quiesce:" <> operation, workload)

    with true <-
           (is_binary(instance_id) and instance_id != "") ||
             {:error, :container_instance_unavailable},
         {:ok, _response} <-
           AgentVMMHostClient.provider_call(
             :container_quiesce,
             %{
               "request_id" => quiesce_request_id,
               "container_id" => container["id"],
               "expected_instance_id" => instance_id,
               "minimum_idle_seconds" => 0
             },
             field(workload, :id)
           ),
         {:ok, _response} <-
           AgentVMMHostClient.provider_call(
             :container_stop,
             %{
               "request_id" => operation_request_id("sleep-stop:" <> operation, workload),
               "container_id" => container["id"],
               "expected_instance_id" => instance_id,
               "quiesce_request_id" => quiesce_request_id,
               "timeout_seconds" => 30
             }
             |> then(fn m ->
               if is_map(container["boot"]) and map_size(container["boot"]) > 0,
                 do: Map.put(m, "boot", container["boot"]),
                 else: m
             end),
             field(workload, :id)
           ),
         {:ok, listed} <-
           AgentVMMHostClient.provider_call(:container_list, %{}, field(workload, :id)),
         {:ok, stopped} <- find_container(listed, container["id"]),
         state when state in ["created", "stopped"] <-
           stopped && normalize_container_state(stopped["state"]),
         {:ok, _allocation} <- persist_container_facts(allocation, stopped) do
      {:ok, :stopped}
    else
      {:error, _} = error -> error
      _ -> {:error, :workload_stop_unconfirmed}
    end
  end

  @impl true
  def checkpoint(_allocation, _opts), do: {:error, :unsupported}

  @impl true
  def restore(_allocation, _checkpoint, _opts), do: {:error, :unsupported}

  defp reconcile_release(allocation, workload, opts) do
    release(
      allocation,
      opts
      |> Keyword.put(:workload_id, field(workload, :id))
      |> Keyword.put(:workload_generation, field(workload, :generation))
    )
  end

  defp reconcile_drain(allocation, workload, opts) do
    reconcile_release(allocation, workload, opts)
  end

  defp reconcile_image(allocation, workload, image_metadata, session) do
    cond do
      not authority_covers_image_import?(session) ->
        refresh_runtime_session(allocation, workload)

      true ->
        do_reconcile_image(allocation, workload, image_metadata)
    end
  end

  defp do_reconcile_image(allocation, workload, image_metadata) do
    with {:ok, listed} <-
           AgentVMMHostClient.provider_call(
             :image_list,
             %{},
             field(workload, :id)
           ),
         {:ok, image} <- find_image(listed, image_metadata),
         {:ok, allocation} <-
           if(image,
             do:
               persist_facts(allocation, %{
                 "imported_reference" => image_metadata["reference"]
               }),
             else: import_image(allocation, workload, image_metadata)
           ) do
      {:ok, %{outcome: :pending, resource: allocation, image_imported: true}}
    end
  end

  defp import_image(allocation, workload, image_metadata) do
    with {:ok, _response} <-
           AgentVMMHostClient.import_workload_image(
             image_metadata,
             field(workload, :id)
           ),
         {:ok, listed} <-
           AgentVMMHostClient.provider_call(
             :image_list,
             %{},
             field(workload, :id)
           ),
         {:ok, image} <- find_image(listed, image_metadata) do
      case image do
        nil ->
          {:error, :imported_image_not_observed}

        _image ->
          persist_facts(allocation, %{
            "imported_reference" => image_metadata["reference"]
          })
      end
    else
      {:error, _} = error -> error
    end
  end

  defp reconcile_container(allocation, workload, image_metadata, session) do
    with {:ok, listed} <-
           AgentVMMHostClient.provider_call(
             :container_list,
             %{},
             field(workload, :id)
           ),
         {:ok, container} <- find_container(listed, container_id(workload)) do
      if container do
        with :ok <- ensure_current_runtime_session(workload, session),
             {:ok, allocation} <- persist_container_facts(allocation, container, workload) do
          {:ok, %{outcome: :pending, resource: allocation}}
        end
      else
        if field(workload, :observed_state) == "ready" do
          with :ok <- ensure_current_runtime_session(workload, session),
               {:ok, %{resource: allocation}} <- persist_absent_container(allocation, workload),
               do: {:ok, %{outcome: :pending, resource: allocation}}
        else
          reconcile_absent_container(allocation, workload, image_metadata, session)
        end
      end
    end
  end

  defp reconcile_absent_container(allocation, workload, image_metadata, session) do
    with {:ok, listed} <-
           AgentVMMHostClient.provider_call(
             :image_list,
             %{},
             field(workload, :id)
           ),
         {:ok, image} <- find_image(listed, image_metadata) do
      if image do
        with {:ok, allocation} <-
               create_container(allocation, workload, image_metadata["reference"]) do
          {:ok, %{outcome: :pending, resource: allocation}}
        end
      else
        reconcile_missing_container_image(allocation, workload, image_metadata, session)
      end
    end
  end

  defp reconcile_missing_container_image(allocation, workload, image_metadata, session) do
    cond do
      not authority_covers_image_import?(session) ->
        refresh_runtime_session(allocation, workload)

      true ->
        with {:ok, allocation} <- import_image(allocation, workload, image_metadata),
             {:ok, allocation} <-
               create_container(allocation, workload, image_metadata["reference"]) do
          {:ok, %{outcome: :pending, resource: allocation, image_imported: true}}
        end
    end
  end

  defp refresh_runtime_session(allocation, workload) do
    enqueue_runtime_session(allocation, workload)
  end

  defp create_container(allocation, workload, image_reference) do
    spec = field(workload, :spec) || %{}

    with {:ok, volumes} <- required_volumes(workload, spec),
         :ok <- ensure_required_volumes(workload, volumes),
         {:ok, log_limit_bytes} <- container_log_limit(spec),
         {:ok, allocation} <- prepare_container_execution(allocation, workload),
         {:ok, env, request_id} <- runtime_bootstrap_env(workload),
         env <- container_env(env, volumes, workload),
         {:ok, response} <-
           AgentVMMHostClient.provider_call(
             :container_create,
             %{
               "request_id" => request_id,
               "container_id" => container_id(workload),
               "image" => image_reference,
               "entrypoint" => Map.get(spec, "entrypoint", []),
               "command" => Map.get(spec, "command", []),
               "env" => env,
               "read_only_root" => true,
               "log_limit_bytes" => log_limit_bytes,
               "volumes" => volume_mounts(volumes)
             },
             field(workload, :id)
           ),
         %{"container" => container} <- response,
         {:ok, allocation} <- persist_container_facts(allocation, container),
         {:ok, allocation} <-
           persist_facts(
             allocation,
             %{
               "runtime_container_generation_id" => container["generation_id"]
             }
           ) do
      {:ok, allocation}
    else
      {:ok, _} -> {:error, :invalid_container_observation}
      {:error, _} = error -> error
    end
  end

  defp prepare_container_execution(allocation, _workload), do: {:ok, allocation}

  defp refresh_runtime_container(allocation, workload) do
    with {:ok, session, container} <- current_container_observation(workload) do
      case container && normalize_container_state(container["state"]) do
        nil ->
          with :ok <- ensure_current_runtime_session(workload, session),
               {:ok, %{resource: allocation}} <- persist_absent_container(allocation, workload) do
            {:ok, allocation}
          end

        "running" ->
          confirm_runtime_container(allocation, workload, container, session)

        state when state in ["created", "stopped"] ->
          persist_verified_runtime_container(allocation, workload, container, session)

        _ ->
          {:error, :runtime_instance_changed}
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :runtime_instance_changed}
    end
  end

  defp current_container_observation(workload) do
    with {:ok, session} <- AgentVMM.current_host_session_for_workload(field(workload, :id)),
         {:ok, listed} <-
           AgentVMMHostClient.provider_call(:container_list, %{}, field(workload, :id)),
         {:ok, container} <- find_container(listed, container_id(workload)) do
      {:ok, session, container}
    end
  end

  defp confirm_runtime_container(allocation, workload, container, session) do
    with true <- is_map(container),
         true <- normalize_container_state(container["state"]) == "running",
         {:ok, allocation} <-
           persist_verified_runtime_container(allocation, workload, container, session) do
      {:ok, allocation}
    else
      {:error, _} = error -> error
      _ -> {:error, :runtime_instance_changed}
    end
  end

  defp persist_verified_runtime_container(allocation, workload, container, session) do
    with {:ok, facts} <-
           verified_runtime_container_facts(allocation, workload, container, session),
         do: persist_facts(allocation, facts, workload)
  end

  defp verified_runtime_container_facts(allocation, workload, container, session) do
    with true <- is_map(container),
         {:ok, generation} <- verified_container_generation(allocation, container),
         {:ok, instance} <- verified_container_instance(allocation, workload, container),
         :ok <- ensure_current_runtime_session(workload, session) do
      {:ok,
       %{
         "current_container" => container,
         "container_status" => normalize_container_state(container["state"]),
         "container_generation_id" => generation,
         "runtime_container_generation_id" => generation,
         "runtime_container_instance_id" => instance,
         "runtime_verified_host_epoch" => session.connection_epoch
       }}
    else
      {:error, _} = error -> error
      _ -> {:error, :runtime_instance_changed}
    end
  end

  # The generation Salix verified last must match the listed container. Before
  # the first verification, adopt a running container whose generation is the
  # delete fence `container_generation_id`: the container Salix recorded under
  # this name, at creation or when `reconcile_container` found it listed with
  # no container recorded. Created/stopped observations can confirm that
  # same container without granting a live execution identity.
  defp verified_container_generation(allocation, container) do
    generation = container["generation_id"]
    verified = provider_fact(allocation, "runtime_container_generation_id", nil)
    created = provider_fact(allocation, "container_generation_id", nil)

    cond do
      not (is_binary(generation) and generation != "") ->
        {:error, :runtime_instance_changed}

      is_binary(verified) and verified != "" ->
        if generation == verified,
          do: {:ok, generation},
          else: {:error, :runtime_instance_changed}

      generation == created and
          normalize_container_state(container["state"]) in ["created", "stopped", "running"] ->
        {:ok, generation}

      true ->
        {:error, :runtime_instance_changed}
    end
  end

  # A verified container generation can run as a new instance after a Guest
  # restart, and that instance replaces the recorded one.
  defp verified_container_instance(_allocation, _workload, container) do
    instance = container["instance_id"]

    case normalize_container_state(container["state"]) do
      "running" when is_binary(instance) and instance != "" ->
        {:ok, instance}

      state when state in ["created", "stopped"] ->
        # A stopped container has no live execution authority. Agent VMM can
        # therefore omit instance_id while retaining generation_id as the
        # delete fence. Do not invent an execution identity.
        {:ok, if(is_binary(instance) and instance != "", do: instance, else: nil)}

      _ ->
        {:error, :runtime_instance_changed}
    end
  end

  defp ensure_current_runtime_session(workload, session) do
    case AgentVMM.current_host_session_for_workload(field(workload, :id)) do
      {:ok, current_session}
      when current_session.connection_epoch == session.connection_epoch and
             current_session.gateway_instance_id == session.gateway_instance_id ->
        :ok

      _ ->
        {:error, :runtime_instance_changed}
    end
  end

  defp required_volumes(workload, spec) do
    requirements = Map.get(spec, "volume_requirements", [])

    case field(workload, :template_key) do
      "shell.default" when requirements == [] ->
        {:ok, []}

      template when template in ["station.default", "shell.default"] ->
        expected_id = provider_state_volume_id(workload)
        expected_owner = if template == "shell.default", do: 10_001, else: @provider_volume_owner

        case requirements do
          [
            %{
              "role" => "provider_state",
              "volume_id" => ^expected_id,
              "destination" => @provider_volume_destination,
              "owner_uid" => ^expected_owner,
              "owner_gid" => ^expected_owner,
              "mode" => @provider_volume_mode,
              "read_only" => false
            } = requirement
          ] ->
            {:ok, [requirement]}

          _ ->
            {:error, :invalid_volume_requirements}
        end

      _other ->
        if requirements == [], do: {:ok, []}, else: {:error, :invalid_volume_requirements}
    end
  end

  defp ensure_required_volumes(_workload, []), do: :ok

  defp ensure_required_volumes(workload, volumes) do
    with {:ok, listed} <-
           AgentVMMHostClient.provider_call(:volume_list, %{}, field(workload, :id)),
         {:ok, existing_ids} <- listed_volume_ids(listed) do
      Enum.reduce_while(volumes, :ok, fn volume, :ok ->
        if volume["volume_id"] in existing_ids do
          {:cont, :ok}
        else
          case create_required_volume(workload, volume) do
            :ok -> {:cont, :ok}
            {:error, _} = error -> {:halt, error}
          end
        end
      end)
    end
  end

  defp create_required_volume(workload, volume) do
    with {:ok, %{"volume" => %{"id" => id}}} <-
           AgentVMMHostClient.provider_call(
             :volume_create,
             %{
               "request_id" => provider_state_volume_request_id(workload),
               "volume_id" => volume["volume_id"],
               "owner_uid" => volume["owner_uid"],
               "owner_gid" => volume["owner_gid"],
               "mode" => volume["mode"]
             },
             field(workload, :id)
           ),
         true <- id == volume["volume_id"] do
      :ok
    else
      false -> {:error, :invalid_volume_observation}
      {:ok, _response} -> {:error, :invalid_volume_observation}
      {:error, _} = error -> error
    end
  end

  defp listed_volume_ids(%{"volumes" => volumes}) when is_list(volumes) do
    if Enum.all?(volumes, &(is_map(&1) and is_binary(&1["id"]))) do
      {:ok, Enum.map(volumes, & &1["id"])}
    else
      {:error, :invalid_volume_inventory}
    end
  end

  defp listed_volume_ids(response) when response == %{}, do: {:ok, []}
  defp listed_volume_ids(_response), do: {:error, :invalid_volume_inventory}

  defp volume_mounts(volumes) do
    Enum.map(volumes, fn volume ->
      %{
        "volume_id" => volume["volume_id"],
        "destination" => volume["destination"],
        "read_only" => volume["read_only"]
      }
    end)
  end

  defp container_env(env, [], _workload), do: env

  defp container_env(env, [_provider_state], workload) do
    case field(workload, :template_key) do
      template when template in ["station.default", "shell.default"] -> ["HOME=/workspace" | env]
    end
  end

  defp provider_state_volume_id(workload) do
    digest =
      :crypto.hash(:sha256, "provider_state:" <> field(workload, :id))
      |> Base.encode16(case: :lower)

    "salix-vol-" <> binary_part(digest, 0, 52)
  end

  defp provider_state_volume_request_id(workload) do
    digest =
      :crypto.hash(:sha256, "provider-state-volume-create:" <> field(workload, :id))
      |> Base.encode16(case: :lower)

    "salix-vol-" <> binary_part(digest, 0, 52)
  end

  defp runtime_bootstrap_env(workload) do
    with {:ok, env} <- station_env(workload),
         do: {:ok, env, operation_request_id("create", workload)}
  end

  # A Group's Cloud VM station connects out to Salix's /v1/connect with its
  # Workload's connect credential, which ends with the Workload's generation,
  # as the Cloudflare Container's station does.
  defp station_env(workload) do
    if field(workload, :template_key) == "station.default" do
      with server when is_binary(server) and server != "" <-
             SalixEnv.Ports.PublicURL.connector_server_url(),
           {:ok, token} <-
             Compute.WorkloadCredential.issue_connect(
               field(workload, :id),
               field(workload, :generation)
             ) do
        {:ok, ["SALIX_SERVER=" <> server, "SALIX_WORKLOAD_CREDENTIAL=" <> token]}
      else
        _ -> {:error, :station_connect_unavailable}
      end
    else
      {:ok, []}
    end
  end

  defp container_log_limit(spec) do
    case Map.fetch(spec, "log_limit_bytes") do
      {:ok, value}
      when is_integer(value) and value >= @minimum_container_log_limit_bytes and
             value <= @maximum_container_log_limit_bytes ->
        {:ok, value}

      _ ->
        {:error, :invalid_container_log_limit}
    end
  end

  defp reconcile_ready_workload(current, workload, _observation) do
    case RuntimeBundleCatalog.image_for_workload(workload) do
      {:ok, image_metadata} ->
        expected_reference = image_metadata["reference"]

        case AgentVMM.current_host_session_for_workload(field(workload, :id)) do
          {:error, :not_found} ->
            enqueue_runtime_session(current, workload)

          {:error, reason} ->
            {:error, reason}

          {:ok, session} ->
            case reconcile_superseded_container(current, workload) do
              {:ok, :converged} ->
                cond do
                  provider_fact(current, "imported_reference", nil) != expected_reference ->
                    reconcile_image(current, workload, image_metadata, session)

                  not is_map(provider_fact(current, "current_container", nil)) or
                      map_size(provider_fact(current, "current_container", %{}) || %{}) == 0 ->
                    reconcile_container(current, workload, image_metadata, session)

                  provider_fact(current, "container_status", nil) in ["created", "stopped"] ->
                    reconcile_container_start(current, workload)

                  provider_fact(current, "container_status", nil) == "running" ->
                    with {:ok, current} <- refresh_runtime_container(current, workload) do
                      if provider_fact(current, "container_status", nil) == "running" do
                        reconcile_runtime_ready(current, workload, current.provider_observation)
                      else
                        {:ok, %{outcome: :pending, resource: current}}
                      end
                    end

                  true ->
                    {:error, :invalid_container_state}
                end

              {:ok, allocation} ->
                {:ok, %{outcome: :pending, resource: allocation}}

              {:error, _} = error ->
                error
            end
        end

      {:error, _} = error ->
        error
    end
  end

  defp retired_runtime_template?(workload) do
    case field(workload, :template_key) do
      key when is_binary(key) -> key not in RuntimeBundleCatalog.keys()
      _ -> false
    end
  end

  defp persist_absent_container(allocation, workload \\ nil) do
    with {:ok, allocation} <-
           persist_facts(
             allocation,
             %{
               "current_container" => %{},
               "container_status" => "absent",
               "container_generation_id" => nil,
               "runtime_bootstrap_expires_at" => nil,
               "runtime_execution_epoch" => nil,
               "runtime_container_instance_id" => nil,
               "runtime_container_generation_id" => nil,
               "runtime_verified_host_epoch" => nil
             },
             workload
           ) do
      {:ok, %{outcome: :succeeded, resource: allocation, observation: %{}}}
    end
  end

  defp reconcile_container_start(allocation, workload) do
    with {:ok, session, container} <- current_container_observation(workload) do
      case container && normalize_container_state(container["state"]) do
        "running" ->
          with {:ok, current} <-
                 confirm_runtime_container(allocation, workload, container, session),
               do: reconcile_runtime_ready(current, workload, current.provider_observation)

        state when state in ["created", "stopped"] ->
          with {:ok, facts} <-
                 verified_runtime_container_facts(allocation, workload, container, session) do
            if field(workload, :observed_state) == "ready" do
              with {:ok, current} <- persist_facts(allocation, facts, workload),
                   do: {:ok, %{outcome: :pending, resource: current}}
            else
              # Keep the fresh proof local until the last RPC completes. The
              # Workload is already pending; no new row lock spans the Start.
              current = %{
                allocation
                | provider_observation: Map.merge(allocation.provider_observation || %{}, facts)
              }

              start_observed_container(current, workload)
            end
          end

        nil ->
          with :ok <- ensure_current_runtime_session(workload, session),
               {:ok, %{resource: current}} <- persist_absent_container(allocation, workload),
               do: {:ok, %{outcome: :pending, resource: current}}

        _ ->
          {:error, :invalid_container_state}
      end
    end
  end

  defp start_observed_container(allocation, workload) do
    with {:ok, request_id} <- container_start_request_id(allocation, workload),
         {:ok, session} <- AgentVMM.current_host_session_for_workload(field(workload, :id)),
         {:ok, _response} <-
           AgentVMMHostClient.provider_call(
             :container_start,
             %{
               "request_id" => request_id,
               "container_id" => container_id(workload),
               "expected_generation_id" =>
                 provider_fact(allocation, "container_generation_id", "")
             },
             field(workload, :id),
             %{
               workload_generation: field(workload, :generation),
               allocation_id: field(allocation, :id),
               allocation_generation: field(allocation, :generation)
             }
           ),
         {:ok, listed} <-
           AgentVMMHostClient.provider_call(
             :container_list,
             %{},
             field(workload, :id)
           ),
         {:ok, container} <- find_container(listed, container_id(workload)),
         {:ok, allocation} <- confirm_runtime_container(allocation, workload, container, session) do
      {:ok, %{outcome: :pending, resource: allocation}}
    end
  end

  defp container_start_request_id(allocation, workload) do
    container = provider_fact(allocation, "current_container", %{})
    generation = provider_fact(allocation, "container_generation_id", nil)
    previous = container["start_request_instance_id"]
    state = normalize_container_state(container["state"])

    intent =
      case state do
        "created" -> "initial"
        "stopped" when is_binary(previous) and previous != "" -> previous
        _ -> nil
      end

    if is_binary(generation) and generation != "" and container["generation_id"] == generation and
         is_binary(intent) and
         (state != "stopped" or container["instance_id"] in [nil, "", previous]) do
      {:ok, operation_request_id("start:" <> generation <> ":" <> intent, workload)}
    else
      {:error, :container_start_evidence_unavailable}
    end
  end

  defp reconcile_runtime_ready(allocation, _workload, observation) do
    with {:ok, allocation} <- persist_facts(allocation, observation) do
      {:ok,
       %{
         outcome: :succeeded,
         resource: allocation,
         observation: %{
           "current_container" => provider_fact(allocation, "current_container", %{})
         }
       }}
    end
  end

  # A provider Host session can share a group scope across multiple workloads.
  # After a Workload generation changes, converge only containers belonging to
  # older generations of THIS Workload (never touching sibling workloads in the
  # same group), passing each superseded container's own boot payload.
  defp reconcile_superseded_container(allocation, workload) do
    if field(workload, :generation) <= 1 do
      {:ok, :converged}
    else
      expected_id = container_id(workload)
      prior_ids = superseded_container_ids(allocation, workload, expected_id)

      with {:ok, listed} <-
             AgentVMMHostClient.provider_call(:container_list, %{}, field(workload, :id)),
           {:ok, containers} <- validated_containers(listed, expected_id) do
        case Enum.find(containers, &MapSet.member?(prior_ids, &1["id"])) do
          nil ->
            {:ok, :converged}

          %{"state" => state} = container when state in ["running", "CONTAINER_STATE_RUNNING"] ->
            stop_args =
              %{
                "request_id" =>
                  operation_request_id(
                    "superseded-stop:" <>
                      container["id"] <> ":" <> container["generation_id"],
                    workload
                  ),
                "container_id" => container["id"],
                "timeout_seconds" => 30
              }
              |> maybe_put_container_boot(container["boot"])

            with {:ok, _response} <-
                   AgentVMMHostClient.provider_call(
                     :container_stop,
                     stop_args,
                     field(workload, :id)
                   ) do
              {:ok, allocation}
            end

          container ->
            delete_args =
              %{
                "request_id" =>
                  operation_request_id(
                    "superseded-delete:" <>
                      container["id"] <> ":" <> container["generation_id"],
                    workload
                  ),
                "container_id" => container["id"],
                "expected_generation_id" => container["generation_id"]
              }
              |> maybe_put_container_boot(container["boot"])

            with {:ok, _response} <-
                   AgentVMMHostClient.provider_call(
                     :container_delete,
                     delete_args,
                     field(workload, :id)
                   ),
                 {:ok, allocation} <- clear_deleted_container_facts(allocation, container["id"]) do
              {:ok, allocation}
            end
        end
      end
    end
  end

  defp superseded_container_ids(allocation, workload, expected_id) do
    workload_id = field(workload, :id)
    generation = field(workload, :generation)

    prior_gen_ids =
      if is_integer(generation) and generation > 1 do
        for gen <- 1..(generation - 1), do: container_id_for_generation(workload_id, gen)
      else
        []
      end

    recorded_id = get_in(allocation.provider_observation || %{}, ["current_container", "id"])

    (prior_gen_ids ++ [recorded_id])
    |> Enum.filter(&(is_binary(&1) and &1 != "" and &1 != expected_id))
    |> MapSet.new()
  end

  defp maybe_put_container_boot(args, boot) when is_map(boot) and map_size(boot) > 0,
    do: Map.put(args, "boot", boot)

  defp maybe_put_container_boot(args, _boot), do: args

  defp validated_containers(response, expected_id) do
    containers = if response == %{}, do: [], else: response["containers"]

    valid? =
      is_list(containers) and
        Enum.all?(containers, fn container ->
          is_map(container) and
            (container["id"] == expected_id or salix_container_id?(container["id"])) and
            is_binary(container["generation_id"]) and container["generation_id"] != "" and
            normalize_container_state(container["state"]) in ["created", "running", "stopped"]
        end)

    if valid?,
      do: {:ok, Enum.sort_by(containers, & &1["id"])},
      else: {:error, :invalid_container_inventory}
  end

  defp salix_container_id?("salix-" <> digest) when byte_size(digest) == 32 do
    String.match?(digest, ~r/\A[0-9a-f]{32}\z/)
  end

  defp salix_container_id?(_id), do: false

  defp clear_deleted_container_facts(allocation, deleted_id) do
    case provider_fact(allocation, "current_container", nil) do
      %{"id" => ^deleted_id} ->
        persist_facts(allocation, %{
          "current_container" => %{},
          "container_status" => nil,
          "container_generation_id" => nil,
          "runtime_bootstrap_expires_at" => nil,
          "runtime_execution_epoch" => nil,
          "runtime_container_instance_id" => nil,
          "runtime_container_generation_id" => nil,
          "runtime_verified_host_epoch" => nil
        })

      _other ->
        {:ok, allocation}
    end
  end

  defp persist_container_facts(allocation, container, workload \\ nil) do
    with state when is_binary(state) <- normalize_container_state(container["state"]) do
      persist_facts(
        allocation,
        %{
          "current_container" => container,
          "container_status" => state,
          "container_generation_id" => container["generation_id"]
        },
        workload
      )
    end
  end

  defp persist_facts(allocation, facts, workload \\ nil) do
    case Compute.observe_allocation_facts(
           field(allocation, :id),
           field(allocation, :revision),
           field(allocation, :generation),
           facts,
           ["health"],
           workload
         ) do
      {:ok, allocation} -> {:ok, allocation}
      {:error, _} = error -> error
    end
  end

  defp find_image(%{"images" => images}, image_metadata) when is_list(images) do
    {:ok,
     Enum.find(images, fn image ->
       is_map(image) and image["reference"] == image_metadata["reference"] and
         image["digest"] == image_metadata["manifestDigest"] and
         image_metadata["platform"] in (image["platforms"] || [])
     end)}
  end

  # protojson omits an empty repeated field, so an empty ListImagesResponse is
  # encoded as `{}` rather than `%{"images" => []}`.
  defp find_image(response, _image_metadata) when response == %{}, do: {:ok, nil}

  defp find_image(_, _), do: {:error, :invalid_image_inventory}

  defp find_container(%{"containers" => containers}, expected_id) when is_list(containers) do
    {:ok, Enum.find(containers, &(is_map(&1) and &1["id"] == expected_id))}
  end

  # protojson omits an empty repeated field, so an empty ListContainersResponse
  # is encoded as `{}`.
  defp find_container(response, _expected_id) when response == %{}, do: {:ok, nil}

  defp find_container(_, _), do: {:error, :invalid_container_inventory}

  defp normalize_container_state("CONTAINER_STATE_CREATED"), do: "created"
  defp normalize_container_state("CONTAINER_STATE_RUNNING"), do: "running"
  defp normalize_container_state("CONTAINER_STATE_STOPPED"), do: "stopped"
  defp normalize_container_state("created"), do: "created"
  defp normalize_container_state("running"), do: "running"
  defp normalize_container_state("stopped"), do: "stopped"
  defp normalize_container_state(_), do: {:error, :invalid_container_state}

  defp container_id(workload) do
    container_id_for_generation(field(workload, :id), field(workload, :generation))
  end

  defp container_id_for_generation(workload_id, generation) do
    digest =
      :crypto.hash(:sha256, workload_id <> ":" <> Integer.to_string(generation))
      |> Base.encode16(case: :lower)

    # Agent VMM prefixes the external ID with `container-<96-bit namespace>-`
    # inside its shared containerd namespace. Keep the composed ID within
    # containerd's 76-byte identifier limit.
    "salix-" <> binary_part(digest, 0, 32)
  end

  defp operation_request_id(kind, workload) do
    digest =
      :crypto.hash(
        :sha256,
        kind <>
          ":" <> field(workload, :id) <> ":" <> Integer.to_string(field(workload, :generation))
      )
      |> Base.encode16(case: :lower)

    "salix-" <> binary_part(digest, 0, 56)
  end

  defp enqueue_runtime_session(allocation, workload) do
    case ensure_runtime_execution_identity(allocation, workload) do
      {:ok, current} ->
        enqueue(current, workload, "runtime.open_session", "desired_state", %{})

      {:error, :awaiting_connection_observation} ->
        {:ok, %{outcome: :pending, resource: allocation}}

      {:error, _} = error ->
        error
    end
  end

  defp ensure_runtime_execution_identity(allocation, workload) do
    case Repo.get_by(Compute.RuntimeInstance,
           workload_id: field(workload, :id),
           allocation_id: allocation.id,
           generation: field(workload, :generation)
         ) do
      %Compute.RuntimeInstance{} ->
        {:ok, allocation}

      nil ->
        with {:ok, epoch} <- connection_epoch(allocation) do
          case Compute.prepare_runtime_bootstrap(%{
                 id: "runtime:" <> field(workload, :id),
                 workload_id: field(workload, :id),
                 allocation_id: allocation.id,
                 generation: field(workload, :generation),
                 connection_epoch: epoch
               }) do
            {:ok, _runtime} -> {:ok, allocation}
            {:error, _} = error -> error
          end
        end
    end
  end

  defp enqueue(allocation, workload, kind, classification, payload) do
    allocation_id = field(allocation, :id)
    current = Repo.get(Compute.Allocation, allocation_id)

    if is_nil(current) do
      {:error, :not_found}
    else
      with {:ok, epoch} <- connection_epoch(current) do
        request_id = command_request_id(current, workload, kind, epoch)
        command_id = command_id(current, kind, request_id)

        with {:ok, encoded_command} <-
               command_json(
                 current,
                 workload,
                 kind,
                 command_id,
                 payload
               ) do
          case enqueue_registration_command(current, fn ->
                 Compute.enqueue_command_with_status(%{
                   id: command_id,
                   allocation_id: allocation_id,
                   workload_id: workload && field(workload, :id),
                   request_id: request_id,
                   kind: kind,
                   classification: classification,
                   target_generation: current.generation,
                   target_revision: current.revision,
                   connection_epoch: "0",
                   payload:
                     payload
                     |> Map.put("workload_generation", workload && field(workload, :generation))
                     |> Map.put(
                       "command_json",
                       encoded_command
                     ),
                   deadline_at: DateTime.add(SystemsClock.utc_now(), 60, :second)
                 })
               end) do
            {:ok, %{command: command}} ->
              enqueued_command_result(command, current)

            {:error, _} = error ->
              error
          end
        end
      else
        {:error, :awaiting_connection_observation} ->
          {:ok, %{outcome: :pending, resource: current}}

        {:error, _} = error ->
          error
      end
    end
  end

  defp enqueued_command_result(%{status: status} = command, _allocation)
       when status in ["pending", "admitted", "executing"],
       do: {:ok, %{outcome: :pending, command: command}}

  defp enqueued_command_result(%{status: "succeeded"}, allocation),
    do: {:ok, %{outcome: :succeeded, resource: allocation}}

  defp enqueued_command_result(command, _allocation) do
    if get_in(command.evidence || %{}, ["result", "capacityDimension"]) ==
         "CAPACITY_DIMENSION_STORAGE_HEADROOM" do
      {:error,
       {:gateway_error,
        %{"code" => "resource_capacity_exhausted", "resource" => "storage_headroom"}}}
    else
      code =
        if command.status == "unknown_outcome",
          do: "provider_command_outcome_unknown",
          else: "provider_command_failed"

      {:error, {:gateway_error, %{"code" => code}}}
    end
  end

  defp enqueue_registration_command(allocation, insert) do
    Repo.transaction(fn ->
      binding = Repo.get!(Compute.ProviderBinding, allocation.provider_binding_id)
      pool = Repo.get!(Compute.Pool, binding.pool_id)

      registration =
        Repo.one!(
          from(r in SalixStore.AgentVMM.Registration,
            where: r.id == ^binding.provider_ref,
            lock: "FOR UPDATE"
          )
        )

      if registration.tenant_id != pool.tenant_id do
        Repo.rollback(:provider_scope_mismatch)
      end

      case insert.() do
        {:ok, command, status} ->
          %{command: command, sequence_status: status}

        {:error, reason} ->
          Repo.rollback(reason)
      end
    end)
  end

  defp command_json(allocation, workload, kind, command_id, _payload) do
    base = %{
      "commandId" => command_id,
      "timeoutMillis" => 60_000,
      "targetRevision" => host_target_revision(allocation, kind)
    }

    command =
      case kind do
        "allocation.ensure" ->
          resources = allocation_resources(workload)

          {"ensureAllocation",
           %{
             "allocationId" => allocation.id,
             "displayLabel" => allocation.id,
             "generation" => allocation.generation,
             "limits" => resources,
             "egressMode" => egress_mode(allocation, workload),
             "policyRevision" => policy_revision(allocation)
           }}

        "runtime.open_session" ->
          with {:ok, owner} <- runtime_execution_owner(allocation, workload) do
            {"openSession",
             %{
               "allocationId" => allocation.id,
               "allocationGeneration" => allocation.generation,
               "executionOwnerId" => owner
             }}
          end
      end

    case command do
      {:error, _} = error -> error
      {field, value} -> {:ok, Map.put(base, field, value)}
    end
  end

  defp runtime_execution_owner(allocation, workload) do
    case Repo.get_by(Compute.RuntimeInstance,
           workload_id: field(workload, :id),
           allocation_id: allocation.id,
           generation: field(workload, :generation)
         ) do
      %Compute.RuntimeInstance{id: id, generation: generation} ->
        {:ok, "#{id}:#{generation}"}

      _ ->
        {:error, :runtime_instance_unavailable}
    end
  end

  defp allocation_connection(allocation) do
    case Repo.get(Compute.ProviderBinding, allocation.provider_binding_id) do
      %Compute.ProviderBinding{provider_ref: registration_id} when is_binary(registration_id) ->
        AgentVMM.current_connection(registration_id)

      _ ->
        {:error, :not_found}
    end
  end

  defp allocate_station_vmm(allocation, epoch) do
    case Compute.observe_allocation(
           allocation.id,
           allocation.revision,
           allocation.generation,
           "ready",
           "succeeded",
           %{
             "allocation_revision" => max(allocation.revision, 1),
             "allocation_state" => "ready",
             "station_vmm_epoch" => epoch
           },
           merge_provider_observation: true
         ) do
      {:ok, updated} -> {:ok, %{outcome: :succeeded, resource: updated}}
      {:error, _} = error -> error
    end
  end

  defp release_station_vmm(allocation, opts) do
    workload = resolve_release_workload(allocation, opts)

    case cleanup_station_vmm_container(allocation, workload) do
      :ok ->
        with {:ok, released} <-
               Compute.observe_allocation(
                 allocation.id,
                 allocation.revision,
                 allocation.generation,
                 "released",
                 "succeeded",
                 %{
                   "allocation_revision" => max(allocation.revision, 1),
                   "allocation_state" => "released"
                 },
                 retired_generation_release: true,
                 merge_provider_observation: true
               ) do
          Repo.update_all(
            from(c in Compute.Command,
              where:
                c.allocation_id == ^allocation.id and c.kind == "allocation.release" and
                  c.status in ["pending", "admitted", "executing"]
            ),
            set: [
              status: "succeeded",
              outcome: "succeeded",
              next_attempt_at: nil,
              updated_at: SystemsClock.utc_now()
            ]
          )

          {:ok, %{outcome: :succeeded, resource: released}}
        end

      :pending ->
        {:ok, %{outcome: :pending, resource: allocation}}
    end
  end

  defp resolve_release_workload(allocation, opts) do
    case Keyword.get(opts, :workload_id) do
      id when is_binary(id) and id != "" ->
        Repo.get(Compute.Workload, id)

      _ ->
        Repo.one(from(w in Compute.Workload, where: w.allocation_id == ^allocation.id, limit: 1))
    end
  end

  defp cleanup_station_vmm_container(allocation, %Compute.Workload{} = workload) do
    observation = allocation.provider_observation || %{}

    with {:ok, containers} <- discover_station_vmm_release_containers(workload, observation),
         :ok <- destroy_station_vmm_release_containers(workload.id, containers) do
      :ok
    else
      {:error, _reason} -> :pending
    end
  end

  defp cleanup_station_vmm_container(_allocation, nil), do: :ok

  defp discover_station_vmm_release_containers(workload, observation) do
    case AgentVMMHostClient.provider_call(:container_list, %{}, workload.id, nil,
           settlement: true
         ) do
      {:ok, listed} when is_map(listed) ->
        expected_ids =
          [container_id(workload), get_in(observation, ["current_container", "id"])]
          |> Enum.filter(&(is_binary(&1) and &1 != ""))
          |> Enum.uniq()

        matched_live =
          listed["containers"]
          |> List.wrap()
          |> Enum.filter(fn entry ->
            is_map(entry) and is_binary(entry["id"]) and entry["id"] in expected_ids
          end)
          |> Enum.map(fn entry ->
            %{id: entry["id"], boot: if(is_map(entry["boot"]), do: entry["boot"], else: nil)}
          end)

        recorded =
          case get_in(observation, ["current_container", "id"]) do
            cid when is_binary(cid) and cid != "" ->
              if Enum.any?(matched_live, &(&1.id == cid)) do
                []
              else
                boot = get_in(observation, ["current_container", "boot"])
                [%{id: cid, boot: if(is_map(boot), do: boot, else: nil)}]
              end

            _ ->
              []
          end

        {:ok, matched_live ++ recorded}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp destroy_station_vmm_release_containers(workload_id, containers) do
    Enum.reduce_while(containers, :ok, fn %{id: cid, boot: boot}, :ok ->
      args =
        %{"container_id" => cid, "force" => true}
        |> then(fn m ->
          if is_map(boot) and map_size(boot) > 0, do: Map.put(m, "boot", boot), else: m
        end)

      case AgentVMMHostClient.provider_call(:container_delete, args, workload_id, nil,
             settlement: true
           ) do
        {:ok, _} -> {:cont, :ok}
        {:error, {:gateway_error, %{"code" => "not_found"}}} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp connection_epoch(allocation) do
    with {:ok, connection} <- allocation_connection(allocation),
         do: SalixStore.ComputeContract.connection_epoch(connection.connection_epoch)
  end

  defp authority_covers_image_import?(%AgentVMM.Session{
         transport: :station_vmm,
         lease_expires_at: %DateTime{} = lease_expires_at,
         expires_at: %DateTime{} = auth_expires_at
       }) do
    now = SystemsClock.utc_now()

    DateTime.compare(lease_expires_at, now) == :gt and
      DateTime.compare(
        auth_expires_at,
        DateTime.add(now, AgentVMMHostClient.image_import_authority_seconds(), :second)
      ) == :gt
  end

  defp authority_covers_image_import?(%AgentVMM.Session{expires_at: expires_at}),
    do: authority_covers_image_import?(expires_at)

  defp authority_covers_image_import?(%DateTime{} = expires_at) do
    DateTime.compare(
      expires_at,
      DateTime.add(
        SystemsClock.utc_now(),
        AgentVMMHostClient.image_import_authority_seconds(),
        :second
      )
    ) == :gt
  end

  defp authority_covers_image_import?(_), do: false

  # OpenSession authority is scoped to one gateway connection epoch. A
  # succeeded command from a disconnected epoch cannot recover the new Host
  # tunnel, and a nearly expired session cannot authorize the next bounded
  # operation. Include the current session incarnation so one desired refresh
  # remains idempotent while a newly observed session can be refreshed later.
  defp command_request_id(allocation, workload, "runtime.open_session", epoch) do
    # Expired sessions still distinguish a replacement from the initial open.
    # This is a command deduplication key, not execution authority.
    workload_id = field(workload, :id)
    workload_generation = field(workload, :generation)

    expires_at =
      Repo.one(
        from(s in AgentVMM.Session,
          join: r in Compute.RuntimeInstance,
          on: r.id == s.runtime_instance_id,
          where:
            r.workload_id == ^workload_id and r.generation == ^workload_generation and
              r.allocation_id == ^allocation.id and s.allocation_id == ^allocation.id and
              s.allocation_generation == ^allocation.generation and s.connection_epoch == ^epoch,
          order_by: [desc: s.updated_at],
          limit: 1,
          select: s.expires_at
        )
      )

    session_incarnation =
      if expires_at, do: DateTime.to_unix(expires_at, :microsecond), else: "none"

    "runtime.open_session:#{field(workload, :id)}:#{field(workload, :generation)}:#{allocation.generation}:#{allocation.revision}:#{epoch}:#{session_incarnation}"
  end

  defp command_request_id(allocation, workload, kind, _epoch) do
    "#{kind}:#{field(workload || %{}, :id) || "allocation"}:#{allocation.generation}:#{allocation.revision}"
  end

  defp command_id(_allocation, _kind, _request_id), do: SystemsRuntime.Proc.uuid()

  defp provider_fact(allocation, key, fallback),
    do: Map.get(field(allocation, :provider_observation) || %{}, key, fallback)

  defp allocation_resources(workload) do
    spec = field(workload || %{}, :spec) || %{}
    intent = Map.get(spec, "resources", %{})

    %{
      "pids" => positive_integer(intent, "pid_max"),
      "diskBytes" => positive_integer(intent, "writable_quota_bytes")
    }
  end

  defp egress_mode(allocation, workload) do
    binding = Repo.get!(Compute.ProviderBinding, allocation.provider_binding_id)
    pool = Repo.get!(Compute.Pool, binding.pool_id)
    intent = Map.merge(pool.provider_policy || %{}, field(workload || %{}, :spec) || %{})

    case Map.get(intent, "egress_mode", "public_internet") do
      "deny_all" -> "EGRESS_MODE_DENY_ALL"
      _ -> "EGRESS_MODE_PUBLIC_INTERNET"
    end
  end

  defp policy_revision(allocation) do
    binding = Repo.get!(Compute.ProviderBinding, allocation.provider_binding_id)
    pool = Repo.get!(Compute.Pool, binding.pool_id)
    registration = Repo.get!(SalixStore.AgentVMM.Registration, binding.provider_ref)

    if registration.tenant_id != pool.tenant_id do
      raise "provider registration tenant does not match compute pool tenant"
    end

    registration.policy_revision
  end

  defp host_target_revision(allocation, "allocation.ensure"), do: policy_revision(allocation)

  defp host_target_revision(allocation, _kind),
    do: provider_fact(allocation, "allocation_revision", 0)

  defp positive_integer(map, key) do
    case Map.get(map, key) do
      value when is_integer(value) and value > 0 -> value
      _ -> raise ArgumentError, "workload resource-v2 field #{key} is required"
    end
  end

  defp scoped_credential?(%{"token" => token, "workload_id" => id}, workload)
       when is_binary(token) and is_binary(id),
       do:
         id == field(workload, :id) and
           match?({:ok, _}, SalixStore.Compute.WorkloadCredential.verify(token, id, "runtime"))

  defp scoped_credential?(_, _), do: false

  defp bootstrap_authorized?(credential, workload, opts) do
    claim_token = Keyword.get(opts, :claim_token)
    workload_id = field(workload, :id)
    generation = field(workload, :generation)
    now = SystemsClock.utc_now()

    (is_binary(claim_token) and claim_token != "" and
       Repo.exists?(
         from(c in Compute.ReconcilerClaim,
           where:
             c.provider == "agent_vmm" and c.workload_id == ^workload_id and
               c.generation == ^generation and c.claim_token == ^claim_token and
               c.lease_expires_at > ^now
         )
       )) or scoped_credential?(credential, workload)
  end

  defp field(map, key), do: Map.get(map, key) || Map.get(map, Atom.to_string(key))
end
