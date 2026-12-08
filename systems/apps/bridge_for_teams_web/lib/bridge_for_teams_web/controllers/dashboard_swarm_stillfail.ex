defmodule BridgeForTeamsWeb.DashboardSwarmStillfail do
  @moduledoc """
  The Agent Swarm still.fail page for `DashboardAPIController`: the swarm's
  still.fail station (`SalixEnv.StillfailDevices`), its one Monoid workspace,
  what still.fail's agents spent by person in the last 30 days (of one
  station with `device_id`), the station's line to connect with, removing it,
  and the Monoid takeover: whether that station runs the swarm as its Router
  (`BridgeForTeams.Cmft.workspace_takeover/1`).

  A swarm connects one Monoid workspace: Salix refuses a second line while the
  Group has a still.fail device (`connect_swarm_line/3`). A swarm connected
  several before keeps them listed and removable; it takes over only once one
  is left.

  The page reads Salix through the client (`stillfail_stations/1`,
  `station_usage/6`), two bounded queries of the swarm's Group. Every swarm
  member reads it; making a line, removing stations and turning the takeover
  on or off are for swarm admins, and a takeover change is audited. A line is
  shown once, at the answer that made it.
  """
  use Gettext, backend: BridgeForTeamsWeb.Gettext

  alias BridgeForTeams.{Cmft, Observability}
  alias BridgeForTeams.Salix.Client

  @takeover_action "project.monoid_takeover_changed"

  @source "stillfail"
  @days 30
  @system_card_kinds ~w(login secret vault signin device adb rig)
  @attention_kinds ~w(need failed done)
  @active_statuses ~w(in_progress running waiting needs_review)
  @active_window_ms 24 * 60 * 60 * 1_000
  @max_tasks 50

  @doc "The page; `device_id` in `params` keeps one station's usage and tasks."
  def page(_org, _user, project, role, params \\ %{}) do
    now = SystemsClock.utc_now()
    today = DateTime.to_date(now)
    from = today |> Date.add(-(@days - 1)) |> Date.to_iso8601()
    now_ms = DateTime.to_unix(now, :millisecond)

    with {:ok, device} <- device_filter(params),
         {:ok, stations} <- call(:stillfail_stations, [project.salix_group_id]),
         {:ok, usage} <-
           call(:station_usage, [
             project.salix_group_id,
             from,
             Date.to_iso8601(today),
             :person,
             @source,
             device
           ]) do
      tasks = load_tasks(project.salix_group_id, device, now_ms)

      {:ok,
       %{
         "project" => %{"id" => project.id, "name" => project.name, "role" => role},
         "days" => @days,
         "stations" => stations,
         "tasks" => tasks,
         "usage" => usage,
         "takeover" => takeover(project, stations)
       }}
    end
  end

  @doc """
  Turns the Monoid takeover on (`enabled: true` with the swarm's connected
  station `device_id`) or off (`enabled: false`; swarm admins only).
  """
  def set_takeover(org, user, project, role, params) do
    with :ok <- takeover_admin(org, user, project, role, params),
         {:ok, enabled, device} <- takeover_params(params),
         :ok <- takeover_station(project, enabled, device) do
      result =
        if enabled,
          do: Cmft.start_workspace_takeover(project.id, device),
          else: Cmft.stop_workspace_takeover(project.id)

      case result do
        {:ok, status} ->
          _ = takeover_audit(org, user, project, "ok", nil, enabled, device)

          {:ok,
           %{
             "notice" =>
               if(enabled,
                 do: gettext("Monoid now runs this Agent Swarm as its Router."),
                 else: gettext("This Agent Swarm's Router runs in the cloud again.")
               ),
             "takeover" => public_takeover(status)
           }}

        {:error, reason} ->
          _ = takeover_audit(org, user, project, "failed", reason, enabled, device)
          takeover_error(reason)
      end
    end
  end

  # `station_ready`: whether the swarm's one station could take over now, so
  # the page says "update Monoid" before an admin tries.
  defp takeover(project, stations) do
    case Cmft.workspace_takeover(project.id) do
      {:ok, status} ->
        ready =
          case stations do
            [%{"id" => id, "connected" => true}] -> Cmft.workspace_takeover_ready?(project.id, id)
            _ -> false
          end

        status |> public_takeover() |> Map.put("station_ready", ready)

      _other ->
        nil
    end
  rescue
    _ -> nil
  end

  defp public_takeover(%{"enabled" => enabled, "workspace" => workspace}) do
    %{
      "enabled" => enabled,
      "device_id" => workspace && workspace["device_id"],
      "ready" => is_map(workspace) and workspace["ready"] == true
    }
  end

  defp takeover_admin(org, user, project, role, params) do
    with {:error, 403, _code, _message, _details} = denied <- admin(role) do
      _ =
        takeover_audit(
          org,
          user,
          project,
          "denied",
          :forbidden,
          params["enabled"] == true,
          nil
        )

      denied
    end
  end

  defp takeover_params(%{"enabled" => true, "device_id" => device}) when is_binary(device) do
    case String.trim(device) do
      "" -> invalid_takeover()
      device -> {:ok, true, device}
    end
  end

  defp takeover_params(%{"enabled" => false}), do: {:ok, false, nil}
  defp takeover_params(_params), do: invalid_takeover()

  defp invalid_takeover,
    do:
      {:error, 422, "invalid_takeover",
       gettext("Choose a connected Monoid station to take over, or turn the takeover off."), %{}}

  # The takeover goes only to the swarm's one station, connected now.
  defp takeover_station(_project, false, _device), do: :ok

  defp takeover_station(project, true, device) do
    with {:ok, stations} <- call(:stillfail_stations, [project.salix_group_id]) do
      case {stations, Enum.find(stations, &(&1["id"] == device))} do
        {_stations, nil} ->
          {:error, 404, "not_found", gettext("This Agent Swarm has no such still.fail station."),
           %{}}

        {[_only], %{"connected" => true}} ->
          :ok

        {[_only], _offline} ->
          takeover_error(:workspace_not_ready)

        {_several, _station} ->
          {:error, 409, "too_many_stillfail_stations",
           gettext(
             "This Agent Swarm has more than one Monoid station. Keep one and disconnect the others, then try again."
           ), %{}}
      end
    end
  end

  defp takeover_error(:workspace_not_ready),
    do:
      {:error, 409, "monoid_not_ready",
       gettext(
         "This Monoid station cannot take over yet. Connect it and update Monoid, then try again."
       ), %{}}

  defp takeover_error(:not_found),
    do: {:error, 409, "project_inactive", gettext("This Agent Swarm is not active."), %{}}

  defp takeover_error(_reason),
    do: {:error, 503, "write_failed", gettext("Couldn't change the Monoid takeover."), %{}}

  defp takeover_audit(org, user, project, result, reason, enabled, device) do
    attrs = %{
      org_id: org.id,
      actor_type: "user",
      actor_user_id: user.id,
      actor_label: user.email || user.name || user.id,
      action: @takeover_action,
      resource_type: "project",
      resource_id: project.id,
      resource_label: project.name,
      result: result,
      request_id: SystemsRuntime.Proc.uuid(),
      metadata: %{"enabled" => enabled, "device_id" => device}
    }

    if result == "ok",
      do: Observability.record_audit(attrs),
      else: Observability.record_write_attempt(Map.put(attrs, :reason, reason))
  end

  @doc """
  The swarm's still.fail station line, `comma <server> <token>` (swarm admins
  only); refused while the swarm has a station.
  """
  def connect(org, _user, project, role, _params) do
    with :ok <- admin(role),
         {:ok, line} <-
           call(:stillfail_connect_line, [org.salix_tenant_id, project.salix_group_id]) do
      {:ok, %{"line" => line}}
    end
  end

  @doc "Removes the swarm's still.fail stations and what they sent (swarm admins only)."
  def disconnect(_org, _user, project, role) do
    with :ok <- admin(role),
         :ok <- release_workspace(project, :any),
         {:ok, _removed} <- call(:remove_stillfail_stations, [project.salix_group_id]) do
      {:ok, %{"notice" => gettext("This Agent Swarm no longer has still.fail stations.")}}
    end
  end

  @doc "Removes one still.fail station of the swarm and what it sent (swarm admins only)."
  def disconnect_one(_org, _user, project, role, device_id) do
    with :ok <- admin(role),
         :ok <- release_workspace(project, device_id),
         {:ok, _removed} <- call(:remove_stillfail_station, [project.salix_group_id, device_id]) do
      {:ok, %{"notice" => gettext("The still.fail station was disconnected.")}}
    end
  end

  # A removed station answers nothing: a takeover by it ends first.
  defp release_workspace(project, device) do
    case Cmft.release_workspace_device(project.id, device) do
      :ok -> :ok
      {:error, _reason} -> takeover_error(:release_failed)
    end
  end

  # An empty or absent `device_id` is every station's usage.
  defp device_filter(%{"device_id" => device}) when is_binary(device) do
    case String.trim(device) do
      "" -> {:ok, nil}
      device -> {:ok, device}
    end
  end

  defp device_filter(%{"device_id" => _invalid}),
    do: {:error, 422, "invalid_device", gettext("device_id must be a station's id."), %{}}

  defp device_filter(_params), do: {:ok, nil}

  defp call(fun, args) do
    case Client.call_optional(fun, args) do
      {:ok, value} ->
        {:ok, value}

      {:error, :not_found} ->
        {:error, 404, "not_found", gettext("This Agent Swarm has no such still.fail station."),
         %{}}

      {:error, :too_many_stillfail_stations} ->
        {:error, 409, "too_many_stillfail_stations",
         gettext(
           "This Agent Swarm already has a Monoid station. Disconnect it before you add another."
         ), %{}}

      {:error, :unsupported} ->
        {:error, 503, "unavailable", gettext("Salix cannot answer this yet."), %{}}

      {:error, reason} ->
        {:error, 503, "unavailable",
         gettext("Salix did not answer: %{reason}", reason: inspect(reason)), %{}}
    end
  end

  defp admin("admin"), do: :ok

  defp admin(_role),
    do: {:error, 403, "forbidden", gettext("Only Agent Swarm admins can change this."), %{}}

  defp load_tasks(group_id, device, now_ms) do
    case Client.call_optional(:daily_brief_station_tasks, [group_id]) do
      {:ok, rows} when is_list(rows) ->
        format_tasks(rows, device, now_ms)

      _other ->
        []
    end
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end

  defp format_tasks(rows, device, now_ms) do
    active_cutoff_ms = now_ms - @active_window_ms

    rows
    |> Enum.flat_map(&serialize_task(&1, device, active_cutoff_ms))
    |> Enum.sort_by(fn task ->
      {task_priority(task), -(task["last_activity_at"] || 0), task["id"]}
    end)
    |> Enum.take(@max_tasks)
  end

  defp serialize_task(row, device, active_cutoff_ms) when is_map(row) do
    station_id = normalize_optional_text(field(row, :station_id, "station_id"))
    thread = normalize_optional_text(field(row, :thread, "thread"))
    device_id = normalize_optional_text(field(row, :device_id, "device_id"))
    url = normalize_optional_text(field(row, :url, "url"))
    status = normalize_optional_text(field(row, :status, "status"))
    attention = normalize_optional_text(field(row, :attention, "attention"))
    last_activity_at = integer_or_nil(field(row, :last_activity_at, "last_activity_at"))

    valid_url? = is_binary(url) and String.starts_with?(url, "https://")
    matches_device? = is_nil(device) or device_id == device

    visible? =
      attention in @attention_kinds or
        (status in @active_statuses and is_integer(last_activity_at) and
           last_activity_at >= active_cutoff_ms)

    if is_binary(station_id) and is_binary(thread) and valid_url? and matches_device? and visible? do
      card_kind = extract_card_kind(field(row, :labels, "labels"))
      title = normalize_optional_text(field(row, :title, "title")) || thread

      [
        %{
          "id" => "#{station_id}:#{thread}",
          "station_id" => station_id,
          "device_id" => device_id,
          "title" => title,
          "url" => url,
          "status" => status,
          "attention" => attention,
          "note" => normalize_optional_text(field(row, :note, "note")),
          "card_kind" => card_kind,
          "waits_for" => normalize_waits_for(field(row, :waits_for, "waits_for")),
          "created_by" => normalize_optional_text(field(row, :created_by, "created_by")),
          "last_activity_at" => last_activity_at
        }
      ]
    else
      []
    end
  end

  defp serialize_task(_row, _device, _active_cutoff_ms), do: []

  defp task_priority(%{"attention" => "need", "card_kind" => kind})
       when kind in @system_card_kinds,
       do: 0

  defp task_priority(%{"attention" => "need"}), do: 1
  defp task_priority(%{"attention" => nil, "status" => "needs_review"}), do: 1
  defp task_priority(%{"attention" => "failed"}), do: 2
  defp task_priority(%{"attention" => "done"}), do: 3
  defp task_priority(_task), do: 4

  defp extract_card_kind(labels) when is_list(labels) do
    Enum.find_value(labels, fn
      "card:" <> kind when kind != "" -> kind
      _ -> nil
    end)
  end

  defp extract_card_kind(_labels), do: nil

  defp normalize_waits_for(list) when is_list(list) do
    list
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp normalize_waits_for(_), do: []

  defp normalize_optional_text(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_optional_text(_), do: nil

  defp integer_or_nil(value) when is_integer(value), do: value
  defp integer_or_nil(_), do: nil

  defp field(map, atom_key, string_key) do
    case Map.fetch(map, atom_key) do
      {:ok, value} -> value
      :error -> Map.get(map, string_key)
    end
  end
end
