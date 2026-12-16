defmodule Comma.Workers.TeamWorkspaceSuspension do
  @moduledoc """
  Asynchronous offboarding convergence for a suspended Team Comma Workspace.

  Carries the original `(binding_id, binding_version, workspace_id)` so a stale
  suspension job never touches a reactivated or newly rebound workspace.
  Performs:
    1. Durable collaborator disconnect broadcast (`CollaborationGuests.broadcast_revoked/1`)
       for any `guest_collaborator_ids` recorded at suspension time.
    2. Group-scoped station credential revocation (`Comma.Stations.Revocations.revoke_group_member/2`)
       independently of IM/VM convergence so transient failures never delay revocation.
    3. Re-checks workspace state right before calling Salix so a newly reactivated
       higher-version binding is never torn down, then deletes the Group API keys
       (`inbound` Router and `voice`), stops IM connections, requests
       non-destructive Cloud VM stop, and stops the coding sandboxes of the
       workspace's Group and the Collaborative Task Groups it hosts, removing
       their L4ES members, via Salix.
    4. Revokes any Comma-minted Synchronicity Drive API key for the workspace,
       even when step 3 failed; the first error retries the job.
  """

  use Oban.Worker,
    queue: :comma_external,
    max_attempts: 12,
    unique: [period: :infinity, fields: [:worker, :queue, :args]]

  alias Comma.CollaborationGuests
  alias Comma.Data.Workspace
  alias Comma.Repo
  alias Comma.Salix.Client, as: Salix
  alias Comma.TeamWorkspaces

  @impl Oban.Worker
  def perform(%Oban.Job{
        args:
          %{
            "workspace_id" => workspace_id,
            "user_id" => user_id,
            "binding_id" => binding_id,
            "binding_version" => binding_version
          } = args
      }) do
    guest_ids = List.wrap(args["guest_collaborator_ids"])
    removed_member_user_ids = List.wrap(args["removed_member_user_ids"])

    # Always broadcast collaborator revocations before checking workspace status:
    # even if the workspace is later reactivated, previously revoked guest sessions
    # and removed registered collaborators must disconnect and refresh.
    Enum.each(guest_ids, &CollaborationGuests.broadcast_revoked/1)
    Enum.each(removed_member_user_ids, &Comma.Collaborations.broadcast_changed/1)

    case Repo.get(Workspace, workspace_id) do
      %Workspace{kind: "team"} = workspace ->
        suspended_at = parse_suspended_at(args["suspended_at"], workspace.updated_at)

        # Always apply monotonic station AND connector revocations for this
        # suspension event's `suspended_at` / `binding_version` cutoff, even if
        # the workspace was already reactivated at a newer binding_version:
        # pre-suspension credentials MUST be revoked, while post-reactivation
        # credentials (`iat > suspended_at`, `binding_version > binding_version`)
        # remain valid and watermarks never regress.
        station_revocation = revoke_group_stations(workspace, user_id, suspended_at)
        connector_revocation = revoke_group_connectors(workspace, binding_version)
        vmm_revocation = revoke_group_agent_vmm_registrations(workspace, binding_version)

        teardown_result =
          if workspace.status == "suspended" and workspace.binding_version <= binding_version do
            # Hold the per-workspace lifecycle advisory lock across the re-check,
            # Salix scope teardown, and Drive key revocation so concurrent reactivation
            # at a higher binding_version is strictly serialized against teardown.
            # The teardown calls L4ES a few times per Group (the Workspace's and
            # each Collaborative Task Group it hosts), each call bounded, so the
            # lock's transaction has no overall timeout.
            lock_result =
              TeamWorkspaces.with_workspace_lifecycle_lock(
                workspace_id,
                fn ->
                  case Repo.get(Workspace, workspace_id) do
                    %Workspace{kind: "team", status: "suspended", binding_version: current_v} =
                        locked_ws
                    when current_v <= binding_version ->
                      payload = %{
                        "id" => locked_ws.id,
                        "salix_tenant_id" => locked_ws.salix_tenant_id,
                        "default_group_id" => locked_ws.salix_group_id,
                        "binding_id" => binding_id,
                        "binding_version" => binding_version,
                        "skip_connector_revocation" => true
                      }

                      # The Drive key is revoked whatever the Salix teardown answered;
                      # the first error is retried.
                      case suspend_salix_scope(payload) do
                        {:skip, :reactivated} = skip ->
                          skip

                        salix ->
                          {:confirmed, locked_ws,
                           Enum.find(
                             [salix, revoke_drive_key(locked_ws, payload)],
                             :ok,
                             &(&1 != :ok)
                           )}
                      end

                    _reactivated_or_deleted ->
                      {:skip, :reactivated}
                  end
                end,
                timeout: :infinity
              )

            case lock_result do
              {:ok, {:skip, :reactivated}} ->
                :ok

              {:ok, {:confirmed, locked_ws, tx_result}} ->
                # Execute SalixStore Standing Memory purge OUTSIDE `Comma.Repo.transaction`
                # (zero cross-repo nested writes); monotonic `purged_binding_version` +
                # reactivation guard ensure a late purge for `binding_version` never wipes `v+1`.
                purge_res = purge_group_standing_memories(locked_ws, binding_version)
                Enum.find([tx_result, purge_res], :ok, &(&1 != :ok))

              {:ok, :ok} ->
                :ok

              {:ok, {:error, reason}} ->
                {:error, reason}

              {:error, reason} ->
                {:error, reason}
            end
          else
            # Workspace was deleted or reactivated at a newer binding_version: skip IM/VM/Drive teardown.
            :ok
          end

        Enum.find(
          [teardown_result, station_revocation, connector_revocation, vmm_revocation],
          :ok,
          &(&1 != :ok)
        )

      _other ->
        :ok
    end
  end

  defp suspend_salix_scope(payload) do
    case Salix.suspend_workspace_scope(payload) do
      :ok -> :ok
      {:skip, :reactivated} -> {:skip, :reactivated}
      {:error, :salix_client_not_configured} -> :ok
      {:error, :not_implemented} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp revoke_group_stations(
         %Workspace{salix_tenant_id: tenant_id, salix_group_id: group_id},
         user_id,
         suspended_at
       )
       when is_binary(tenant_id) and is_binary(group_id) and is_binary(user_id) do
    opts = if(is_integer(suspended_at), do: [revoked_before: suspended_at], else: [])
    _ = Comma.Stations.Revocations.revoke_group_member(tenant_id, group_id, user_id, opts)
    _ = SalixStore.Stations.Events.group_authority_changed(group_id)
    :ok
  end

  defp revoke_group_stations(%Workspace{salix_group_id: group_id}, user_id, suspended_at)
       when is_binary(group_id) and is_binary(user_id) do
    opts = if(is_integer(suspended_at), do: [revoked_before: suspended_at], else: [])
    _ = Comma.Stations.Revocations.revoke_group_member(group_id, user_id, opts)
    :ok
  end

  defp revoke_group_stations(_workspace, _user_id, _suspended_at), do: :ok

  defp revoke_group_connectors(%Workspace{salix_group_id: group_id}, binding_version)
       when is_binary(group_id) and group_id != "" do
    opts = if(is_integer(binding_version), do: [max_binding_version: binding_version], else: [])

    case Salix.revoke_group_device_credentials(group_id, opts) do
      :ok -> :ok
      {:error, :salix_client_not_configured} -> :ok
      {:error, :not_implemented} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp revoke_group_connectors(_workspace, _binding_version), do: :ok

  defp revoke_group_agent_vmm_registrations(
         %Workspace{salix_tenant_id: tenant_id, salix_group_id: group_id},
         binding_version
       )
       when is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" do
    opts = if(is_integer(binding_version), do: [max_binding_version: binding_version], else: [])

    case Salix.revoke_group_agent_vmm_registrations(tenant_id, group_id, opts) do
      :ok -> :ok
      {:error, :salix_client_not_configured} -> :ok
      {:error, :not_implemented} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp revoke_group_agent_vmm_registrations(_workspace, _binding_version), do: :ok

  defp purge_group_standing_memories(
         %Workspace{salix_group_id: group_id, salix_router_agent_id: agent_id},
         binding_version
       )
       when is_binary(group_id) and group_id != "" do
    opts =
      []
      |> then(fn acc ->
        if is_integer(binding_version),
          do: Keyword.put(acc, :binding_version, binding_version),
          else: acc
      end)
      |> then(fn acc ->
        if is_binary(agent_id) and agent_id != "",
          do: Keyword.put(acc, :agent_ids, [agent_id]),
          else: acc
      end)

    store =
      SystemsRuntime.get_env(
        :comma_core,
        :standing_memory_store_mod,
        SalixStore.CondensedWorkspaces
      )

    case store.purge_group_standing_memories(group_id, opts) do
      {:ok, _epoch} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp purge_group_standing_memories(_workspace, _binding_version), do: :ok

  defp parse_suspended_at(unix, _fallback) when is_integer(unix), do: unix

  defp parse_suspended_at(iso, fallback) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _offset} -> DateTime.to_unix(dt)
      _ -> parse_suspended_at(nil, fallback)
    end
  end

  defp parse_suspended_at(_nil, %DateTime{} = dt), do: DateTime.to_unix(dt)
  defp parse_suspended_at(_nil, _fallback), do: nil

  defp revoke_drive_key(%Workspace{} = workspace, payload) do
    if Comma.Synchronicity.configured?() do
      case Salix.drive_binding(payload) do
        {:ok, %{"source" => "comma", "api_key_id" => key_id}}
        when is_binary(key_id) and key_id != "" ->
          client =
            SystemsRuntime.get_env(
              :comma_core,
              :synchronicity_client,
              Comma.Synchronicity.HTTP
            )

          case client.revoke_api_key(workspace.id, key_id) do
            :ok -> :ok
            {:error, :not_found} -> :ok
            {:error, :not_provisioned} -> :ok
            {:error, reason} -> {:error, reason}
          end

        {:ok, _other} ->
          :ok

        {:error, reason}
        when reason in [:not_found, :salix_client_not_configured, :not_implemented] ->
          :ok

        {:error, reason} ->
          {:error, reason}
      end
    else
      :ok
    end
  end
end
