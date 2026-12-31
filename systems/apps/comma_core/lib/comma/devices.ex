defmodule Comma.Devices do
  @moduledoc "Workspace-scoped device settings backed by the Salix device owner."

  require Logger

  alias SalixEnv.Control

  def page(user, session, workspace_id, params) do
    with {:ok, workspace} <- scope(user, session, workspace_id),
         {:ok, limit} <- page_limit(params["limit"]),
         {:ok, page} <-
           Control.page_group_environments(
             workspace["default_group_id"],
             workspace["salix_tenant_id"],
             limit: limit,
             cursor: params["cursor"]
           ) do
      {:ok, %{devices: Enum.map(page.records, &public_device/1), next_cursor: page.next_cursor}}
    end
  end

  @orphan_station_prefix "station_"

  @doc """
  Settings › Devices: one page of the signed-in user's own computers that
  connected at least once (plus any orphaned enrolled device stations of the
  signed-in user whose Connector device record was already deleted), and on the
  first page the Workspace's Cloud VM (`cloud_vm`, nil when it has none). Other
  members' computers and install commands never used are not listed.

  Applies to both personal and Team Workspaces.
  """
  def computers(user, session, workspace_id, params) do
    with {:ok, workspace} <- scope(user, session, workspace_id),
         {:ok, limit} <- page_limit(params["limit"]),
         {:ok, page} <- owned_computers(workspace, user, limit, params["cursor"]),
         {:ok, cloud_vm} <- cloud_vm(workspace, params["cursor"]) do
      devices = Enum.map(page.records, &public_device/1)
      remaining = max(limit - length(devices), 0)

      orphans =
        if is_nil(page.next_cursor) and remaining > 0 do
          workspace
          |> orphan_enrolled_stations(user, devices)
          |> Enum.take(remaining)
        else
          []
        end

      {:ok,
       %{
         devices: devices ++ orphans,
         cloud_vm: cloud_vm && public_device(cloud_vm),
         next_cursor: page.next_cursor
       }}
    end
  end

  defp owned_computers(workspace, user, limit, cursor) do
    Control.page_owned_environments(
      workspace["default_group_id"],
      workspace["salix_tenant_id"],
      user["id"],
      limit: limit,
      cursor: cursor
    )
  end

  # Where the Cloud VM is retired the page lists it only while the Workspace
  # still has one that is not archived (`SalixAgent.Sandboxes.cloud_vm_shown?/1`):
  # people stop it or remove its runner there.
  defp cloud_vm(workspace, nil) do
    if SalixAgent.Sandboxes.cloud_vm_shown?(workspace["default_group_id"]),
      do:
        Control.group_compute_environment(
          workspace["default_group_id"],
          workspace["salix_tenant_id"]
        ),
      else: {:ok, nil}
  end

  defp cloud_vm(_workspace, _cursor), do: {:ok, nil}

  def get(user, session, workspace_id, @orphan_station_prefix <> station_id) do
    with {:ok, workspace} <- scope(user, session, workspace_id),
         {:ok, station} <- orphan_station_for_user(workspace, user, station_id) do
      {:ok, public_orphan_station(station)}
    end
  end

  def get(user, session, workspace_id, device_id) do
    with {:ok, workspace} <- scope(user, session, workspace_id),
         {:ok, device} <-
           Control.get_environment(
             device_id,
             workspace["default_group_id"],
             workspace["salix_tenant_id"]
           ) do
      {:ok, public_device(device)}
    end
  end

  def probe(_user, %{"restricted" => true}, _workspace_id, _device_id),
    do: {:error, :forbidden}

  def probe(user, session, workspace_id, device_id) do
    with {:ok, workspace} <- scope(user, session, workspace_id),
         {:ok, device} <-
           Control.get_environment(
             device_id,
             workspace["default_group_id"],
             workspace["salix_tenant_id"]
           ),
         :ok <- allow_probe(device),
         :ok <-
           Control.discover_runtimes(
             device_id,
             workspace["default_group_id"],
             workspace["salix_tenant_id"]
           ),
         {:ok, updated} <-
           Control.get_environment(
             device_id,
             workspace["default_group_id"],
             workspace["salix_tenant_id"]
           ) do
      {:ok, public_device(updated)}
    else
      {:error, reason} when reason in [:forbidden, :not_found, :unsupported_for_kind] ->
        {:error, reason}

      {:error, _} ->
        {:error, {:unavailable, "Device runtime check failed"}}
    end
  end

  # A still.fail station answers no coding-agent probe: it is never asked.
  defp allow_probe(%{"device_kind" => "stillfail"}), do: {:error, :unsupported_for_kind}

  defp allow_probe(%{"status" => "connected"} = device) do
    if public_device(device)["allows_operations"], do: :ok, else: {:error, :forbidden}
  end

  defp allow_probe(_device), do: {:error, :connector_disconnected}

  @access_levels ~w(off read full)

  @doc """
  Sets a computer's one access value (`off`, `read` or `full`), which its
  station's device connection and device tools share. Only the computer's
  owner sets it. The body is `{access}`, or the `{allow_operations}` boolean of
  clients from before: true is full, false is read (an Off computer stays Off).

  A station that reports its access (`capabilities.access`) takes the value
  as asked. An older station or Go connector knows two levels: Read and Full
  go to it as `allow_operations`, and Off is refused with its upgrade reason
  (`station_outdated` or `device_needs_station`), nothing changed.

  A still.fail station has no access value (it takes Tasks only, never files
  or commands): `:unsupported_for_kind`, nothing asked of it.
  """
  def set_access(_user, %{"restricted" => true}, _workspace_id, _device_id, _params),
    do: {:error, :forbidden}

  def set_access(user, session, workspace_id, device_id, params) do
    with {:ok, wanted} <- access_request(params),
         {:ok, workspace} <- scope(user, session, workspace_id),
         {:ok, device} <-
           Control.get_owned_environment(
             device_id,
             workspace["default_group_id"],
             workspace["salix_tenant_id"],
             user["id"]
           ),
         :ok <- takes_access(device),
         {:ok, request} <- connector_access_request(device, wanted),
         {:ok, result} <-
           SalixEnv.Connector.Live.request(device["connector_run_id"], "device_access", request),
         {:ok, access} <- confirmed_access(wanted, result) do
      {:ok, %{access: access, allows_operations: access == "full"}}
    end
  end

  defp takes_access(%{"device_kind" => "stillfail"}), do: {:error, :unsupported_for_kind}
  defp takes_access(_device), do: :ok

  defp access_request(%{"access" => access}) when access in @access_levels,
    do: {:ok, {:level, access}}

  defp access_request(%{"allow_operations" => allow}) when is_boolean(allow),
    do: {:ok, {:allow, allow}}

  defp access_request(_params),
    do: {:error, {:bad_request, "access must be off, read or full"}}

  defp connector_access_request(device, {:level, access}) do
    cond do
      reports_access?(device) -> {:ok, %{"access" => access}}
      access == "off" -> {:error, outdated_access(device)}
      true -> {:ok, %{"allow_operations" => access == "full"}}
    end
  end

  # A station that reports its access maps the old boolean itself (it knows Off).
  defp connector_access_request(_device, {:allow, allow}),
    do: {:ok, %{"allow_operations" => allow}}

  defp reports_access?(device), do: get_in(device, ["capabilities", "access"]) in @access_levels

  defp outdated_access(device) do
    case SalixStore.StationReadiness.check(device["capabilities"]) do
      {reason, _info} -> reason
      :ready -> :station_outdated
    end
  end

  defp confirmed_access({:level, access}, %{"access" => access}), do: {:ok, access}

  # A connector from before answers the boolean alone.
  defp confirmed_access({:level, access}, %{"allows_operations" => allow} = result)
       when not is_map_key(result, "access") and allow == (access == "full"),
       do: {:ok, access}

  defp confirmed_access({:allow, allow}, %{"access" => access, "allows_operations" => allow})
       when access in @access_levels,
       do: {:ok, access}

  defp confirmed_access({:allow, allow}, %{"allows_operations" => allow} = result)
       when not is_map_key(result, "access"),
       do: {:ok, if(allow, do: "full", else: "read")}

  defp confirmed_access(_wanted, _result), do: {:error, :device_access_unavailable}

  def rename(_user, %{"restricted" => true}, _, _, _), do: {:error, :forbidden}

  def rename(user, session, workspace_id, @orphan_station_prefix <> station_id, params) do
    with {:ok, workspace} <- scope(user, session, workspace_id),
         {:ok, _station} <- orphan_station_for_user(workspace, user, station_id),
         {:ok, renamed} <-
           SalixStore.Stations.rename(
             workspace["salix_tenant_id"],
             workspace["default_group_id"],
             station_id,
             params["name"]
           ) do
      SalixStore.Stations.Events.roster_changed(renamed.group_id)
      SalixStore.Stations.Events.station_changed(renamed.id)
      {:ok, public_orphan_station(renamed)}
    end
  end

  def rename(user, session, workspace_id, device_id, params) do
    with {:ok, workspace} <- scope(user, session, workspace_id),
         {:ok, device} <-
           Control.rename_environment(
             device_id,
             workspace["default_group_id"],
             workspace["salix_tenant_id"],
             params["name"]
           ) do
      {:ok, public_device(device)}
    end
  end

  def remove(_user, %{"restricted" => true}, _, _), do: {:error, :forbidden}

  def remove(user, session, workspace_id, @orphan_station_prefix <> station_id) do
    with {:ok, workspace} <- scope(user, session, workspace_id),
         {:ok, station} <- orphan_station_for_user(workspace, user, station_id) do
      expected_enrolled_at_us =
        if match?(%DateTime{}, station.enrolled_at),
          do: DateTime.to_unix(station.enrolled_at, :microsecond)

      _ = Comma.Stations.Window.station(station_id)

      case SalixStore.Stations.remove_returning_enrolled_at(
             workspace["salix_tenant_id"],
             workspace["default_group_id"],
             station_id,
             expected_enrolled_at_us
           ) do
        {:ok, removed_enrolled_at_us} ->
          if is_integer(removed_enrolled_at_us) and removed_enrolled_at_us > 0 do
            _ =
              Comma.Ports.CmftControl.unregister_managed_station(
                station_id,
                removed_enrolled_at_us
              )
          end

          SalixStore.Stations.Events.station_removed(station_id)
          Comma.Stations.Window.tell_removed(station_id)
          SalixStore.Stations.Events.roster_changed(workspace["default_group_id"])
          {:ok, %{removed: true}}

        {:error, _} = error ->
          error
      end
    end
  end

  def remove(user, session, workspace_id, device_id) do
    with {:ok, workspace} <- scope(user, session, workspace_id) do
      case Control.remove_environment(
             device_id,
             workspace["default_group_id"],
             workspace["salix_tenant_id"]
           ) do
        {:ok, _device} ->
          {:ok, %{removed: true}}

        # A server that owned one of its connections has not confirmed that it
        # stopped (for example, it left the cluster). The device stays until an
        # operator proves that the connection stopped.
        {:error, {:owner_stop_unconfirmed, reason}} ->
          Logger.warning(
            "device not removed: owner stop unconfirmed device=#{device_id} " <>
              "group=#{workspace["default_group_id"]} reason=#{inspect(reason)}"
          )

          {:error, :device_stop_unconfirmed}

        {:error, _} = error ->
          error
      end
    end
  end

  defp scope(user, session, workspace_id) do
    with {:ok, workspace} <- Comma.Workspaces.authorize(user, session, workspace_id),
         {:ok, workspace} <- Comma.Salix.Client.impl().resolve_workspace_scope(workspace) do
      {:ok, workspace}
    end
  end

  defp orphan_enrolled_stations(workspace, user, shown_devices) do
    tenant_id = workspace["salix_tenant_id"]
    group_id = workspace["default_group_id"]
    user_id = user["id"]

    shown_station_ids =
      shown_devices
      |> Enum.map(& &1["station_id"])
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    if is_binary(tenant_id) and is_binary(group_id) and is_binary(user_id) and user_id != "" do
      SalixStore.Stations.roster(tenant_id, group_id)
      |> Enum.filter(fn s ->
        s.kind == "device" and s.enrolled_by == user_id and
          not MapSet.member?(shown_station_ids, s.id) and
          check_orphan_enrolled_station(tenant_id, group_id, s.id) == :orphan
      end)
      |> Enum.map(&public_orphan_station/1)
    else
      []
    end
  rescue
    _ -> []
  end

  defp orphan_station_for_user(workspace, user, station_id) do
    tenant_id = workspace["salix_tenant_id"]
    group_id = workspace["default_group_id"]
    user_id = user["id"]

    with true <- SalixStore.Stations.valid_id?(station_id) || {:error, :not_found},
         {:ok, station} <- SalixStore.Stations.get_roster_row(station_id),
         true <-
           (station.tenant_id == tenant_id and station.group_id == group_id and
              is_nil(station.removed_at) and station.kind == "device" and
              station.enrolled_by == user_id) ||
             {:error, :not_found},
         :orphan <- check_orphan_enrolled_station(tenant_id, group_id, station.id) do
      {:ok, station}
    else
      :has_device -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  # Fail-closed check: only returns `:orphan` when every device ever recorded
  # for `station_id` in `StationDeviceLookup` explicitly resolves to `:not_found`
  # in `SalixEnv.Registry` (pruning confirmed dead lookup rows so future polls
  # issue zero S3 reads). Any transient S3/DB error returns `{:error, {:unavailable, ...}}`
  # so a live station is never misprojected or removed during storage degradation.
  defp check_orphan_enrolled_station(tenant_id, group_id, station_id) do
    device_ids =
      SalixStore.StationDeviceLookup.devices_of_station(tenant_id, group_id, station_id)

    Enum.reduce_while(device_ids, :orphan, fn device_id, :orphan ->
      case SalixEnv.Registry.get_device(tenant_id, group_id, device_id) do
        {:ok, _device} ->
          {:halt, :has_device}

        {:error, :not_found} ->
          _ = SalixStore.StationDeviceLookup.remove(tenant_id, group_id, device_id)
          {:cont, :orphan}

        {:error, reason} ->
          {:halt, {:error, {:unavailable, {:device_lookup_failed, reason}}}}
      end
    end)
  rescue
    error ->
      {:error, {:unavailable, {:device_lookup_exception, Exception.message(error)}}}
  end

  defp public_orphan_station(station) do
    name =
      if is_binary(station.name) and String.trim(station.name) != "",
        do: station.name,
        else: station.id

    base = %{
      "device_id" => @orphan_station_prefix <> station.id,
      "station_id" => station.id,
      "name" => name,
      "status" => "disconnected",
      "allows_operations" => false,
      "access" => "off",
      "tasks_readiness" => "offline",
      "task_models" => %{},
      "screen_view" => false,
      "device_runtimes" => []
    }

    case station.updated_at || station.enrolled_at do
      %DateTime{} = dt -> Map.put(base, "updated_at", DateTime.to_unix(dt, :second))
      _ -> base
    end
  end

  defp page_limit(nil), do: {:ok, 20}
  defp page_limit(value) when is_integer(value) and value in 1..50, do: {:ok, value}

  defp page_limit(value) when is_binary(value) do
    case Integer.parse(value) do
      {limit, ""} -> page_limit(limit)
      _ -> {:error, {:bad_request, "limit must be between 1 and 50"}}
    end
  end

  defp page_limit(_), do: {:error, {:bad_request, "limit must be between 1 and 50"}}

  # Control has already removed private commands, paths and credentials. Keep
  # this client projection narrow; discovery does not trigger provider probes.
  # Readiness and models come from the device record already read, so a page
  # makes no call per device. `station_id` is the station the device's
  # Connector proved it runs, absent until one did. `screen_view`: whether
  # that station serves the computer's display on the mesh, as it says.
  # `device_kind`: what the device was set up as, absent for a computer
  # (`stillfail` for a still.fail station, `hardware` for a Comma board).
  defp public_device(device) do
    device
    |> Map.take(
      ~w(device_id device_kind station_id name alias status os arch connected_at disconnected_at updated_at environments device_runtimes system_info)
    )
    |> Map.put("name", display_name(device))
    |> Map.put(
      "allows_operations",
      Enum.any?(device["environments"] || [], fn env ->
        env["requires_permission"] == false
      end)
    )
    |> Map.put("tasks_readiness", tasks_readiness(device))
    |> Map.put("task_models", task_models(device))
    |> Map.put("screen_view", get_in(device, ["capabilities", "screen_view"]) == true)
    |> put_access(device)
  end

  # "offline" while the Connector is disconnected. Otherwise "ready", or why
  # the station cannot take Tasks (`SalixStore.StationReadiness`):
  # "device_needs_station" (the old connector) or "station_outdated".
  defp tasks_readiness(%{"status" => "connected"} = device),
    do: SalixStore.StationReadiness.tasks_readiness(device["capabilities"])

  defp tasks_readiness(_device), do: "offline"

  # The models the station reports it can run, by runtime (`codex`, `claude`),
  # as Control made public. Empty when the station reports none.
  defp task_models(device) do
    case device["capabilities"] do
      %{"task_models" => %{} = models} -> models
      _none -> %{}
    end
  end

  # The computer's one access value as its station reports it; a connector
  # from before has two levels, Full when it allows operations, else Read.
  defp put_access(public, device) do
    access =
      case get_in(device, ["capabilities", "access"]) do
        level when level in @access_levels -> level
        _ -> if public["allows_operations"], do: "full", else: "read"
      end

    Map.put(public, "access", access)
  end

  @doc """
  The name members see for a device: its display name, else its hostname.
  Hostnames belong to the authorized settings projection, not the Agent API
  name.
  """
  def display_name(device) do
    Enum.find(
      [
        device["display_name"],
        get_in(device, ["system_info", "hostname"]),
        device["name"],
        device["device_id"]
      ],
      fn value ->
        is_binary(value) and String.trim(value) != ""
      end
    )
  end
end
