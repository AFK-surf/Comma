defmodule SalixWeb.StationTaskIndex do
  @moduledoc """
  A station's `task.index` request on its Connector run: a page of the Task
  index it keeps (`SalixStore.StationTaskIndex`, which says what a page
  holds). Salix answers what it holds afterwards, `{"epoch", "through"}`.

  Only a run that proved its station's key (`relay_register`,
  `SalixWeb.StationRelay`: the iroh endpoint id is the station id) may send,
  and only while that station is an active station of the run's Group, or
  the run of a still.fail station connected through its Comma connect (a
  Device of `device_kind` `stillfail`, `SalixEnv.StillfailDevices`); any
  other run is answered `not_this_group`. Salix stamps the run's Device on
  every row. One connection sends at most 4 pages a second; more are
  answered `rate_limited`.
  """

  alias SalixEnv.{StationConnection, StillfailDevices}
  alias SalixStore.{StationTaskIndex, Stations}

  @pages_per_second 4
  @pg __MODULE__.PG

  def child_spec(_opts), do: %{id: @pg, start: {:pg, :start_link, [@pg]}}

  @doc """
  Sends `subscriber` `{:station_tasks_invalidated, group_id}` each time a
  Comma computer station of the Group changes the Task index Salix holds,
  until it exits. Updates from `still.fail` stations do not notify member
  streams because `list/1` excludes them.
  """
  def subscribe(group_id, subscriber)
      when is_binary(group_id) and is_pid(subscriber) do
    :pg.join(@pg, {:station_tasks, group_id}, subscriber)
  end

  @doc """
  Sends `subscriber` `{:station_tasks_invalidated, group_id}` each time any
  Group's station Task index changes, until `subscriber` exits.
  """
  def subscribe_all(subscriber) when is_pid(subscriber) do
    :pg.join(@pg, :station_tasks_all, subscriber)
  end

  @doc """
  The Group's station-hosted Tasks its members' clients list
  (`SalixStore.StationTaskIndex.list_for_members/1`).
  """
  def list(group_id), do: StationTaskIndex.list_for_members(group_id)

  @doc "The station id a relay registration proved, else nil."
  def station_id(%{endpoint: key}) when is_binary(key), do: Base.encode16(key, case: :lower)
  def station_id(_relay), do: nil

  @doc """
  Counts one page against the connection's rate: `{:ok, window}` to apply it,
  `{:error, :rate_limited}` when the connection sent its pages for this
  second. `window` is the connection's, nil at first.
  """
  def admit(window, now_ms) when is_integer(now_ms) do
    case window do
      %{start: start, count: count} when now_ms - start < 1_000 ->
        if count < @pages_per_second,
          do: {:ok, %{start: start, count: count + 1}},
          else: {:error, :rate_limited}

      _ ->
        {:ok, %{start: now_ms, count: 1}}
    end
  end

  @doc """
  Applies a page from the authenticated connection `view`, whose relay
  registration proved `station_id`. The run and its Workload generation must
  still be current when the page is stored.
  """
  def receive_page(station_id, view, params) do
    case StationConnection.with_current(
           view,
           fn _record -> apply_page(station_id, view, params) end,
           lock: true
         ) do
      {:ok, held, changed_group, scope} ->
        if changed_group, do: invalidated(changed_group, scope)
        {:ok, held}

      result ->
        result
    end
  end

  defp apply_page(nil, view, params) do
    with {:ok, station} <- StillfailDevices.station(view) do
      case StationTaskIndex.apply_page(station, view.device_id, params) do
        {:error, :station_removed} ->
          {:error, :not_this_group}

        {:ok, held} ->
          changed_group = if held != StationTaskIndex.held(station), do: station.group_id
          {:ok, held, changed_group, :stillfail}

        result ->
          result
      end
    end
  end

  defp apply_page(station_id, view, params) do
    with true <- is_binary(station_id) || {:error, :not_this_group},
         {:ok, station} <- Stations.active_station(station_id),
         true <-
           {station.tenant_id, station.group_id} == {view.tenant_id, view.group_id} ||
             {:error, :not_this_group} do
      case StationTaskIndex.apply_page(station, view.device_id, params) do
        {:error, :station_removed} ->
          {:error, :not_this_group}

        {:ok, held} ->
          changed_group = if held != StationTaskIndex.held(station), do: station.group_id
          {:ok, held, changed_group, :member}

        result ->
          result
      end
    else
      {:error, :station_removed} -> {:error, :not_this_group}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Notifies global subscribers (`subscribe_all/1`) and the station task index
  observer that a Group's `still.fail` station visibility or identity metadata
  changed. Personal Comma member streams (`subscribe/2`) are not notified
  because `list/1` excludes `still.fail` rows.
  """
  def notify_stillfail_changed(group_id) when is_binary(group_id),
    do: invalidated(group_id, :stillfail)

  def notify_stillfail_changed(_group_id), do: :ok

  defp invalidated(group_id, scope) do
    member_pids =
      if scope == :member,
        do: :pg.get_members(@pg, {:station_tasks, group_id}),
        else: []

    pids =
      (member_pids ++ :pg.get_members(@pg, :station_tasks_all))
      |> Enum.uniq()

    for pid <- pids,
        do: SystemsRuntime.Proc.send(pid, {:station_tasks_invalidated, group_id})

    if obs = SystemsRuntime.get_env(:salix_web, :station_task_index_observer) do
      try do
        _ = obs.station_tasks_changed(group_id)
      rescue
        _ -> :ok
      end
    end

    :ok
  end
end
