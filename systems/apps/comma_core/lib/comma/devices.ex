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
      records = Enum.filter(page.records, &device_allowed?(workspace, &1["device_id"]))
      {:ok, %{devices: Enum.map(records, &public_device/1), next_cursor: page.next_cursor}}
    end
  end

  @doc """
  Settings › Devices: one page of the signed-in user's own computers that
  connected at least once, and on the first page the Workspace's Cloud VM
  (`cloud_vm`, nil when it has none). Other members' computers and install
  commands never used are not listed.

  A Team Workspace runs only in the cloud: its page lists none of the user's
  computers (200 with an empty `devices`, so clients from before still render
  the page), and still the Cloud VM.
  """
  def computers(user, session, workspace_id, params) do
    with {:ok, workspace} <- scope(user, session, workspace_id),
         {:ok, limit} <- page_limit(params["limit"]),
         {:ok, page} <- owned_computers(workspace, user, limit, params["cursor"]),
         {:ok, cloud_vm} <- cloud_vm(workspace, params["cursor"]) do
      {:ok,
       %{
         devices: Enum.map(page.records, &public_device/1),
         cloud_vm: cloud_vm && public_device(cloud_vm),
         next_cursor: page.next_cursor
       }}
    end
  end

  defp owned_computers(%{"kind" => "team"}, _user, _limit, _cursor),
    do: {:ok, %{records: [], next_cursor: nil}}

  defp owned_computers(workspace, user, limit, cursor) do
    Control.page_owned_environments(
      workspace["default_group_id"],
      workspace["salix_tenant_id"],
      user["id"],
      limit: limit,
      cursor: cursor
    )
  end

  # A Team Workspace never connects a member's own computer
  # (`Comma.Workspaces.team_group?/1`): there only the Group's Cloud VM and
  # its Tasks' sandboxes are devices. Any other device id is refused before it
  # is read, probed, renamed or given access; removing one stays open.
  defp device_allowed?(%{"kind" => "team"} = workspace, device_id) do
    device_id == SalixStore.RuntimeIds.cloud_vm_device_id(workspace["default_group_id"]) or
      SalixStore.CodingSandboxes.device?(device_id)
  end

  defp device_allowed?(_workspace, _device_id), do: true

  defp allowed_device(workspace, device_id) do
    if device_allowed?(workspace, device_id), do: :ok, else: {:error, :forbidden}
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

  def get(user, session, workspace_id, device_id) do
    with {:ok, workspace} <- scope(user, session, workspace_id),
         :ok <- allowed_device(workspace, device_id),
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
         :ok <- allowed_device(workspace, device_id),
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
         :ok <- allowed_device(workspace, device_id),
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

  def rename(user, session, workspace_id, device_id, params) do
    with {:ok, workspace} <- scope(user, session, workspace_id),
         :ok <- allowed_device(workspace, device_id),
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
  defp tasks_readiness(%{"status" => "connected"} = device) do
    case SalixStore.StationReadiness.check(device["capabilities"]) do
      :ready -> "ready"
      {reason, _info} -> Atom.to_string(reason)
    end
  end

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
