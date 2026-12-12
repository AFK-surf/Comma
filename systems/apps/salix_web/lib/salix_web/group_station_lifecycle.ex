defmodule SalixWeb.GroupStationLifecycle do
  @moduledoc "Idle suspension and operation lifecycle of Group-owned native runtimes; Session work remains authoritative."

  alias SalixStore.{Compute, RuntimeIds}

  @idle_archive_ms 300_000
  @idle_archive_refusal_backoff_max 4
  @station_activity_coalesce_ms 30_000

  @mutating_vm_operations MapSet.new([
                            "exec",
                            "write",
                            "write_stream",
                            "computer_use",
                            "process_write"
                          ])

  @doc "Fetch the Group Cloud VM workload record."
  @spec get_record(String.t()) :: {:ok, map()} | {:error, :not_found | term()}
  def get_record(group_id), do: Compute.group_workload(group_id)

  @doc "Keep pre-dispatch execution demand until a bounded deadline."
  def hold(group, tenant, device_id, until) do
    case Compute.update_group_workload(group, fn
           %{
             "tenant_id" => ^tenant,
             "device_id" => ^device_id,
             "provider" => "agent_vmm",
             "status" => status
           } = current
           when status in ~w(creating ready archived waking) ->
             current
             |> Map.put("runtime_activity", SystemsRuntime.Proc.uuid())
             |> Map.put(
               "runtime_selection_until",
               max(current["runtime_selection_until"] || 0, until)
             )

           _ ->
             {:error, :target_unavailable}
         end) do
      {:ok, _, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # Cloudflare Cloud VMs are retired and never started again.
  # The Agent VMM Host's container is the Group's own machine and wakes as before.
  def wake(group) do
    case Compute.group_workload(group) do
      {:ok, %{"provider" => "cloudflare"} = rec} ->
        {:error, retired_error(rec["env_id"])}

      # The tenant's own Host: its stopped container starts again, unmetered.
      {:ok, %{"provider" => "agent_vmm", "status" => status} = rec}
      when status in ~w(archived waking) ->
        request_wake(rec)

      _ ->
        :ok
    end
  end

  @doc """
  What a command or Task told the Group's retired Cloud VM is not started
  answers: not retryable, with what to do instead.
  """
  def retired_error(env_id \\ nil) do
    %{
      "error_class" => "cloud_vm_retired",
      "retryable" => false,
      "message" =>
        "the Group's Cloud VM is retired here: sandboxes have taken its place, and it is not " <>
          "started again. Run the work in a sandbox Task: task.create with runs_on {kind: sandbox}.",
      "env_id" => env_id
    }
  end

  @doc "Repair a missing ready connection or return retryable archive/wake state."
  @spec wake_if_archived(String.t()) :: {:error, term()} | :no_environment
  def wake_if_archived(group_id) when is_binary(group_id) do
    case wake(group_id) do
      {:error, %{"error_class" => _} = error} ->
        {:error, error}

      {:error, reason} when reason != :runtime_waking ->
        {:error, unavailable_error(group_id)}

      _ ->
        wake_if_archived_status(group_id)
    end
  end

  def wake_if_archived(_group_id), do: :no_environment

  defp wake_if_archived_status(group_id) do
    case get_record(group_id) do
      {:ok, %{"status" => "archived"} = rec} ->
        {:error, {:vm_waking, %{"retry_after_ms" => 1_000, "env_id" => rec["env_id"]}}}

      {:ok, %{"status" => "waking"} = rec} ->
        {:error, {:vm_waking, %{"retry_after_ms" => 1_000, "env_id" => rec["env_id"]}}}

      {:ok, %{"status" => "archiving"} = rec} ->
        {:error, {:vm_archiving, %{"retry_after_ms" => 1_000, "env_id" => rec["env_id"]}}}

      {:ok, %{"provider" => "agent_vmm", "status" => "ready"} = rec} ->
        if SalixWeb.ComputeProviders.AgentVMMCloudVM.station_connected?(rec) do
          {:error, {:vm_waking, %{"retry_after_ms" => 1_000, "env_id" => rec["env_id"]}}}
        else
          :no_environment
        end

      _ ->
        :no_environment
    end
  end

  @doc "Start a VM operation on a Group Cloud VM."
  @spec begin_operation(String.t(), String.t(), keyword()) ::
          {:ok, String.t() | nil} | {:error, term()}
  def begin_operation(group_id, kind, opts \\ [])

  def begin_operation(group_id, kind, opts)
      when is_binary(group_id) and is_binary(kind) do
    with :ok <- wake(group_id) do
      mutating? = Keyword.get(opts, :mutating?, MapSet.member?(@mutating_vm_operations, kind))
      agent_id = Keyword.get(opts, :agent_id)
      operation_id = Keyword.get(opts, :operation_id) || random_operation_id(kind)

      case Compute.begin_group_operation(
             group_id,
             %{
               operation_id: operation_id,
               kind: kind,
               mutating?: mutating?,
               agent_id: agent_id,
               idempotency_class: Keyword.get(opts, :idempotency_class, idempotency_class(kind))
             },
             nil
           ) do
        {:wake, {:error, _} = error} ->
          case wake(group_id) do
            {:error, %{"error_class" => _} = reason} -> {:error, reason}
            _ -> error
          end

        result ->
          result
      end
    end
  end

  def begin_operation(_group_id, _kind, _opts), do: {:ok, nil}

  @doc "Finish a VM operation started by begin_operation/3."
  @spec finish_operation(String.t(), String.t() | nil, String.t(), term()) ::
          :ok | {:error, term()}
  def finish_operation(_group_id, nil, _state, _result), do: :ok

  def finish_operation(group_id, operation_id, state, result)
      when is_binary(group_id) and is_binary(operation_id) do
    Compute.finish_group_operation(group_id, %{
      operation_id: operation_id,
      state: state,
      result: result
    })
  end

  @doc "Mark an agent settle only when that agent used cloud-vm since its previous settle."
  @spec mark_agent_settled(String.t()) :: :ok
  def mark_agent_settled(agent_id) when is_binary(agent_id) do
    with {:ok, agent} <- SalixAgent.Control.get(agent_id),
         group_id when is_binary(group_id) <- agent["group_id"] || agent["agent_group_id"] do
      _ =
        update_record(group_id, fn rec ->
          if rec["last_vm_operation_agent_id"] == agent_id do
            rec
            |> Map.put("last_agent_settled_after_vm_at", now_ms())
            |> Map.delete("last_vm_operation_agent_id")
          else
            rec
          end
        end)

      :ok
    else
      _ -> :ok
    end
  end

  def mark_agent_settled(_agent_id), do: :ok

  @doc """
  Record Task activity on the Group's Cloud VM station so idle sleep waits
  after a refused idle archive ends. At most one write per #{@station_activity_coalesce_ms} ms.
  """
  @spec mark_station_activity(String.t(), String.t()) :: :ok
  def mark_station_activity(group_id, device_id)
      when is_binary(group_id) and is_binary(device_id) do
    if device_id == RuntimeIds.cloud_vm_device_id(group_id) do
      now = now_ms()

      with {:ok, rec} <- get_record(group_id),
           true <- now - (rec["last_station_activity_at"] || 0) >= @station_activity_coalesce_ms do
        _ =
          update_record(group_id, fn current ->
            if current["device_id"] == device_id do
              current
              |> Map.put("last_station_activity_at", now)
              |> Map.delete("archive_retry_at")
              |> Map.delete("archive_refusals")
            else
              current
            end
          end)
      end
    end

    :ok
  end

  def mark_station_activity(_group_id, _device_id), do: :ok

  @doc """
  Ensure an existing Agent VMM Group Cloud VM is provisioning (restarting it
  if failed). New Cloudflare VMs are retired and never provisioned.
  """
  @spec ensure_provisioning(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def ensure_provisioning(%{"group_id" => group_id} = agent, _opts \\ []) do
    if SalixStore.TenantProfiles.router_only?(agent["tenant_id"]) do
      {:error, :router_only_tenant}
    else
      case get_record(group_id) do
        {:ok, %{"provider" => "agent_vmm"}} ->
          with {:ok, rec, _outcome} <- restart_if_failed(group_id), do: {:ok, rec}

        {:ok, %{"provider" => "cloudflare"} = rec} ->
          {:error, retired_error(rec["env_id"])}

        {:error, :not_found} ->
          {:error, retired_error()}

        {:error, _} = error ->
          error
      end
    end
  end

  @doc "Return a structured retryable error for an unavailable cloud-vm alias."
  @spec unavailable_error(String.t()) :: map()
  def unavailable_error(group_id) when is_binary(group_id) do
    base = %{
      "error_class" => "vm_unavailable",
      "retryable" => true,
      "message" => "VM unavailable"
    }

    case get_record(group_id) do
      {:ok, %{"provider" => "agent_vmm"} = rec} ->
        base
        |> Map.put("env_id", rec["env_id"])
        |> maybe_put("sandbox_id", rec["provider_resource_id"])
        |> maybe_put("connection_generation", rec["connection_generation"])
        |> maybe_put("status", rec["status"])

      {:ok, %{"provider" => "cloudflare"} = rec} ->
        retired_error(rec["env_id"])

      _ ->
        base
    end
  end

  def unavailable_error(group_id), do: unavailable_error(to_string(group_id || ""))

  defp restart_if_failed(group_id) do
    case get_record(group_id) do
      {:ok, %{"provider" => "agent_vmm", "status" => "failed"}} ->
        case update_record(group_id, fn current ->
               if current["status"] == "failed" do
                 Map.merge(current, %{
                   "status" => "creating",
                   "error" => nil,
                   "node_id" => nil,
                   "attempt_at" => nil,
                   "created_at" => now_ms()
                 })
               else
                 {:error, :restart_already_won}
               end
             end) do
          {:ok, restarted} -> {:ok, restarted, :restarted}
          {:error, :restart_already_won} -> restart_if_failed(group_id)
          {:error, _} = error -> error
        end

      {:ok, %{"provider" => "agent_vmm"} = rec} ->
        {:ok, rec, :existing}

      {:ok, _other} ->
        {:error, :provider_mismatch}

      {:error, _} = error ->
        error
    end
  end

  defp update_record(group_id, fun) do
    case Compute.update_group_workload(group_id, fun) do
      {:ok, updated, _previous} -> {:ok, updated}
      {:error, reason} -> {:error, reason}
    end
  end

  defp request_wake(rec) do
    case SalixEnv.ComputeReconciler.request_group_wake(rec["group_id"]) do
      {:error, :group_recovery_action_required} ->
        {:error,
         %{
           "error_class" => "vm_recovery_action_required",
           "retryable" => false,
           "message" => "VM recovery requires operator action",
           "env_id" => rec["env_id"]
         }}

      result ->
        result
    end
  end

  @doc "Whether the Group Station can suspend without interrupting current work."
  def idle_eligible(rec, opts), do: idle_archive_eligible?(rec, opts)

  defp idle_archive_eligible?(%{"provider" => "agent_vmm", "status" => "ready"} = rec, opts) do
    now = opts[:now] || now_ms()
    idle_ms = idle_period(opts)
    settled = rec["last_agent_settled_after_vm_at"]
    # A provisioned VM that has never run an operation has no agent settlement
    # to wait for. Start its idle grace at readiness, not at provision start.
    idle_since =
      settled ||
        if(is_nil(rec["last_operation_at"]), do: rec["ready_at"])

    active_count = rec["active_operation_count"] || 0

    cond do
      provider_cutover_archive_hold?(rec) ->
        {:skip, :provider_cutover_archive_pending}

      not Keyword.get(opts, :force, false) and (rec["archive_retry_at"] || 0) > now ->
        {:skip, :archive_retry_pending}

      (rec["runtime_selection_until"] || 0) > now ->
        {:skip, :runtime_selection}

      # A teardown abandons the operations still counted active (one that
      # never finished would hold the stop for good) and waits for no agent
      # settle: the VM is wanted stopped.
      Keyword.get(opts, :abandon_operations, false) ->
        :ok

      active_count > 0 ->
        {:skip, :active_operations}

      is_nil(idle_since) ->
        {:skip, :not_settled_after_vm}

      Keyword.get(opts, :force, false) ->
        :ok

      now - idle_clock_start(rec, idle_since) >= idle_ms ->
        :ok

      true ->
        {:skip, :not_idle}
    end
  end

  defp idle_archive_eligible?(_rec, _opts), do: {:skip, :not_ready}

  # The idle clock starts at the latest of: readiness, the last operation Salix
  # ran on the VM, the agent's settle after it, and the station's last Task
  # activity (`mark_station_activity/2`).
  def idle_clock_start(rec, idle_since) do
    Enum.max([
      rec["last_operation_at"] || 0,
      idle_since || 0,
      rec["ready_at"] || 0,
      rec["last_station_activity_at"] || 0
    ])
  end

  @doc """
  The station refused to park for an idle archive (it was busy): the record,
  back to ready, waits a full idle period before the next one, doubled for
  each refusal in a row (at most #{@idle_archive_refusal_backoff_max} times),
  until the VM is used again (a Salix operation, or the station's Task
  activity) or archives.
  """
  @spec refused_idle_archive(map(), keyword()) :: map()
  def refused_idle_archive(current, opts) do
    refusals = (current["archive_refusals"] || 0) + 1

    wait =
      idle_period(opts) *
        min(Integer.pow(2, refusals - 1), @idle_archive_refusal_backoff_max)

    current
    |> Map.put("archive_refusals", refusals)
    |> Map.put("archive_retry_at", now_ms() + wait)
  end

  def provider_cutover_archive_hold?(rec),
    do:
      get_in(rec, ["provider_migration", "archive_hold"]) ==
        "awaiting_durable_archive"

  @doc false
  def idle_period(opts), do: Keyword.get(opts, :idle_archive_ms, @idle_archive_ms)

  defp idempotency_class(kind)
       when kind in ["read", "read_stream", "process_list", "process_tail"],
       do: "read_only"

  defp idempotency_class(_kind), do: "mutating"

  defp random_operation_id(kind) do
    "#{kind}-" <> (SystemsRuntime.Proc.random_bytes(8) |> Base.encode16(case: :lower))
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp now_ms, do: SystemsClock.system_time(:millisecond)
end
