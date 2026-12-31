defmodule SalixWeb.StationHostedTasks do
  @moduledoc """
  `SalixIM.Ports.StationHostedTasks`: the Router reads a Task a station hosts
  and writes in it, through the station's Connector (`task.read`,
  `task.say`). The Task is found in the Group's Task index
  (`SalixStore.StationTaskIndex`), which says which Device runs the station;
  only that Device's connected run is asked. A write names its Group
  (`requester_name`), for a station several Groups write in.
  """
  @behaviour SalixIM.Ports.StationHostedTasks

  alias SalixStore.StationTaskIndex

  @timeout_ms 15_000
  @read_limit 100
  @max_email_bytes 200
  @email_regex ~r/^[^\s@]+@[^\s@]+$/

  @impl true
  def read(scope, station_id, thread, opts) do
    after_seq = non_negative(opts["after"]) || 0
    limit = min(non_negative(opts["limit"]) || @read_limit, @read_limit)

    ask(scope, station_id, thread, "task.read", fn task ->
      %{"task" => task, "after" => after_seq, "limit" => limit}
    end)
  end

  @impl true
  def read_file(scope, station_id, thread, seq, file, offset \\ 0)
      when is_integer(seq) and seq > 0 and is_binary(file) and file != "" and
             is_integer(offset) and offset >= 0 do
    ask(scope, station_id, thread, "task.read_file", fn task ->
      %{"task" => task, "seq" => seq, "file" => file, "offset" => offset}
    end)
  end

  @impl true
  def say(scope, station_id, thread, text, key, requester, opts \\ %{}) do
    ask(scope, station_id, thread, "task.say", fn task ->
      base = %{
        "task" => task,
        "text" => text,
        "key" => key,
        "requester" => requester,
        "requester_name" => requester_name(scope, requester)
      }

      base =
        if is_map(opts) and (opts[:close_card] == true or opts["close_card"] == true),
          do: Map.put(base, "close_card", true),
          else: base

      expected_seq =
        if is_map(opts), do: opts["expected_card_seq"] || opts[:expected_card_seq]

      base =
        if is_integer(expected_seq) and expected_seq > 0,
          do: Map.put(base, "expected_card_seq", expected_seq),
          else: base

      raw_email =
        (is_map(opts) && (opts["requester_email"] || opts[:requester_email])) ||
          scope[:requester_email] || scope["requester_email"]

      case normalize_requester_email(raw_email) do
        email when is_binary(email) -> Map.put(base, "requester_email", email)
        nil -> base
      end
    end)
  end

  @impl true
  def workspace_names(group_id) do
    with {:ok, devices} <- SalixEnv.StillfailDevices.list(group_id) do
      {:ok,
       for(
         %{"id" => id, "name" => name} when is_binary(name) <- devices,
         into: %{},
         do: {id, name}
       )}
    end
  end

  @impl true
  def stillfail_stations(group_id) do
    SalixEnv.StillfailDevices.list(group_id)
  end

  # Every unenrolled computer with Tasks in the Group's index is checked
  # against its owner, so no page of the Group's devices hides one.
  @impl true
  def owned_device_ids(%{tenant_id: tenant_id, group_id: group_id} = scope, viewer_user_id)
      when is_binary(tenant_id) and is_binary(group_id) and is_binary(viewer_user_id) and
             viewer_user_id != "" do
    owned_among(scope, viewer_user_id, StationTaskIndex.unenrolled_device_ids(group_id))
  end

  def owned_device_ids(_scope, _viewer_user_id), do: []

  defp owned_among(%{tenant_id: tenant_id, group_id: group_id}, viewer_user_id, device_ids)
       when is_binary(tenant_id) and is_binary(group_id) and is_binary(viewer_user_id) and
              viewer_user_id != "" do
    device_ids
    |> Enum.reject(&SalixStore.CodingSandboxes.device?/1)
    |> Enum.filter(fn device_id ->
      match?(
        {:ok, _},
        SalixEnv.Control.get_owned_environment(device_id, group_id, tenant_id, viewer_user_id)
      )
    end)
  end

  defp owned_among(_scope, _viewer_user_id, _device_ids), do: []

  # Who writes, as people see it where several Groups write in one place (a
  # still.fail workspace connected to several Comma workspaces and Agent
  # Swarms): the Group, by its name; "Comma" when it still has the default
  # unnamed workspace name (unless the Router has a custom name).
  @default_workspace_name "default workspace"

  defp requester_name(scope, requester) do
    case Salix.Control.Groups.get(scope.group_id) do
      {:ok, %{"name" => name}} when is_binary(name) ->
        trimmed = String.trim(name)

        if trimmed != "" and String.downcase(trimmed) != @default_workspace_name do
          trimmed
        else
          fallback_requester_name(requester)
        end

      _ ->
        fallback_requester_name(requester)
    end
  end

  defp fallback_requester_name(requester) when is_binary(requester) do
    trimmed = String.trim(requester)

    if trimmed != "" and String.downcase(trimmed) not in ["router", @default_workspace_name] do
      trimmed
    else
      "Comma"
    end
  end

  defp fallback_requester_name(_requester), do: "Comma"

  defp ask(scope, station_id, thread, method, params) do
    with %StationTaskIndex.Row{} = row <-
           find_row(scope, station_id, thread) || {:error, :not_found},
         run_id when is_binary(run_id) <-
           online_run(scope.tenant_id, scope.group_id, row.device_id) || {:error, :device_offline} do
      case connector().request(run_id, method, params.(row.task), timeout: @timeout_ms) do
        {:ok, %{} = answer} -> {:ok, answer}
        {:ok, _answer} -> {:error, {:station_refused, "the station answered nothing"}}
        {:error, :disconnected} -> {:error, :device_offline}
        {:error, reason} -> {:error, {:station_refused, reason(reason)}}
      end
    end
  end

  # A row of an enrolled or connected station first; only when the thread is
  # on an unenrolled personal desktop is that one device checked against the
  # viewer, so other Tasks never read the owner of every device of the Group.
  defp find_row(scope, station_id, thread) do
    StationTaskIndex.get(scope.group_id, station_id, thread) ||
      case StationTaskIndex.unenrolled_device_id(scope.group_id, station_id, thread) do
        device_id when is_binary(device_id) ->
          viewer = scope[:viewer_user_id] || scope["viewer_user_id"]

          case owned_among(scope, viewer, [device_id]) do
            [] -> nil
            owned -> StationTaskIndex.get(scope.group_id, station_id, thread, owned)
          end

        nil ->
          nil
      end
  end

  defp online_run(tenant, group, device) do
    device_group = SalixEnv.StillfailDevices.owner_group(tenant, group, device)

    case SalixEnv.Registry.get_device(tenant, device_group, device) do
      {:ok, %{"status" => "connected", "connector_run_id" => run_id}}
      when is_binary(run_id) and run_id != "" ->
        run_id

      _ ->
        nil
    end
  end

  defp non_negative(value) when is_integer(value) and value >= 0, do: value
  defp non_negative(_value), do: nil

  defp normalize_requester_email(value) when is_binary(value) do
    trimmed = value |> String.trim() |> String.downcase()

    if trimmed != "" and byte_size(trimmed) <= @max_email_bytes and
         not String.contains?(trimmed, ":") and Regex.match?(@email_regex, trimmed) do
      trimmed
    end
  end

  defp normalize_requester_email(_value), do: nil

  defp reason(reason) when is_binary(reason), do: reason
  defp reason(reason), do: inspect(reason)

  defp connector,
    do:
      SystemsRuntime.get_env(:salix_web, :station_tasks, [])[:connector] ||
        SalixEnv.Connector.Live
end
