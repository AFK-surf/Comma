defmodule CommaWeb.HomeMonoidObserver do
  @moduledoc """
  Event-driven observer that keeps the preset Monoid Home Widget (`app:monoid`)
  seeded, archived on full disconnect (including cascaded shared-link unlinks),
  and live-refreshed via `SalixStore.HomeEvents` with zero polling, zero LLM
  calls, and zero custom station cache state.

  1. Registers `SalixEnv.Registry.observe_device_connects/1`,
     `SalixEnv.Registry.observe_device_disconnects/1`,
     `SalixStore.StillfailStations.observe_removals/1`, and
     `SalixWeb.StationTaskIndex.observe_stillfail_changes/1`.
  2. Uses leading + trailing debounce (1,000 ms window) on
     `stillfail_tasks_changed/1` so rapid updates trigger immediately on the
     leading edge AND schedule at most one deterministic trailing flush via
     `SystemsClock.send_after/3` so the final state is never dropped.
  3. Serializes station-snapshot refresh per `group_id` via a single-flight
     asynchronous worker (`in_flight` + `dirty` trailing re-read in GenServer
     state): never performs DB/S3 I/O synchronously inside GenServer callbacks,
     and guarantees an older online read can never leave a group stuck behind a
     newer offline transition.
  4. Strips all private/personal fields from the broadcast snapshot (retaining
     only `id`, `name`, `connected`, `workspace_id`, and sanitized `workspace`)
     and marks read failures with `"monoid_stations_unavailable" => true` so
     SSE subscribers never amplify retries per connection.
  """

  use GenServer

  require Logger

  alias Comma.HomeOnboarding
  alias Comma.HomeOnboarding.Monoid
  alias SalixEnv.StillfailDevices
  alias SalixStore.{HomeEvents, HomeWidgets, Ids, StillfailStations}

  @debounce_table :comma_home_monoid_debounce
  @debounce_ms 1_000
  @max_entries 4_096
  @pubsub SalixStore.Stations.PubSub
  @refresh_signal_topic "comma_home_monoid_refresh"
  @public_station_fields ~w(id name connected workspace workspace_id)
  @public_workspace_fields ~w(id name station_count)

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    ensure_table(@debounce_table)

    SystemsRuntime.put_env(
      :comma_core,
      :home_monoid_stations_fetcher,
      &__MODULE__.public_stations/1
    )

    SystemsRuntime.put_env(
      :comma_core,
      :home_monoid_owner_emails_fetcher,
      &StillfailDevices.owner_emails_by_device/1
    )

    SystemsRuntime.put_env(
      :comma_core,
      :home_monoid_personal_stations_fetcher,
      &__MODULE__.fetch_personal_stations_and_owners/1
    )

    SalixEnv.Registry.observe_device_connects(__MODULE__)
    SalixEnv.Registry.observe_device_disconnects(__MODULE__)
    StillfailStations.observe_removals(__MODULE__)
    StillfailStations.observe_links(__MODULE__)
    SalixWeb.StationTaskIndex.observe_stillfail_changes(__MODULE__)

    if SystemsRuntime.Proc.whereis(@pubsub) do
      _ = Phoenix.PubSub.subscribe(@pubsub, @refresh_signal_topic)
    end

    {:ok,
     %{
       pending_trailing: %{},
       in_flight: %{},
       refs: %{},
       dirty: MapSet.new()
     }}
  end

  defp ensure_table(name) do
    if :ets.whereis(name) == :undefined do
      :ets.new(name, [
        :named_table,
        :public,
        :set,
        read_concurrency: true,
        write_concurrency: true
      ])
    end
  end

  @doc "Clears debounce and pending refresh state (for deterministic tests)."
  @spec clear_debounce() :: :ok
  def clear_debounce do
    if :ets.whereis(@debounce_table) != :undefined do
      :ets.delete_all_objects(@debounce_table)
    end

    if SystemsRuntime.Proc.whereis(__MODULE__) do
      try do
        SystemsClock.call(__MODULE__, :clear_pending, 1_000)
      catch
        :exit, _ -> :ok
      end
    end

    :ok
  end

  @doc """
  Single-read helper for proven sole-owner personal workspaces: reads
  `StillfailDevices.list/1` once and returns `{:ok, public_stations, owner_emails}`
  so personal workspaces never issue two serial S3 reads.
  """
  @spec fetch_personal_stations_and_owners(String.t()) :: {:ok, [map()], map()} | :error
  def fetch_personal_stations_and_owners(group_id)
      when is_binary(group_id) and group_id != "" do
    case raw_stations_list(group_id) do
      {:ok, list} when is_list(list) ->
        public = Enum.map(list, &sanitize_public_station/1)

        owners =
          Enum.reduce(list, %{}, fn s, acc ->
            id = s["id"]
            email = s["owner_email"]

            if is_binary(id) and id != "" and is_binary(email) and email != "",
              do: Map.put(acc, id, email),
              else: acc
          end)

        {:ok, public, owners}

      _ ->
        :error
    end
  rescue
    _ -> :error
  catch
    :exit, _ -> :error
  end

  def fetch_personal_stations_and_owners(_), do: :error

  @doc """
  Returns live non-personal public station metadata (`id`, `name`, `connected`,
  `workspace_id`, sanitized `workspace`) for `group_id`. Never includes
  `owner_email` or personal task data.
  """
  @spec public_stations(String.t()) :: [map()]
  def public_stations(group_id) when is_binary(group_id) and group_id != "" do
    case fetch_public_stations_snapshot(group_id) do
      {:ok, stations} -> stations
      :error -> []
    end
  end

  def public_stations(_), do: []

  @doc """
  Requests a serialized single-flight `widget.ui_refreshed` broadcast for
  `group_id` when an untouched `app:monoid` card exists.
  """
  @spec notify_station_changed(String.t()) :: :ok
  def notify_station_changed(group_id) when is_binary(group_id) and group_id != "" do
    request_refresh(group_id)
  end

  def notify_station_changed(_), do: :ok

  @doc """
  Removal observer callback (`SalixStore.StillfailStations.observe_removals/1`)
  invoked after `remove/1` or `remove_in_group/3` commits for the owning Group
  and every cascaded borrowing Group.
  """
  @spec stillfail_stations_removed([String.t()]) :: :ok
  def stillfail_stations_removed(group_ids) when is_list(group_ids) do
    Enum.each(group_ids, fn group_id ->
      if is_binary(group_id) and group_id != "" do
        case has_claimed_workspace?(group_id) do
          {:ok, false} ->
            _ = HomeWidgets.archive_unedited_seeded_widgets(group_id, [Monoid.seed_key()])

          {:ok, true} ->
            request_refresh(group_id)

          _ ->
            :ok
        end
      end
    end)

    :ok
  rescue
    e ->
      Logger.warning(
        "HomeMonoidObserver.stillfail_stations_removed failed open: #{inspect(e.__struct__)}"
      )

      :ok
  end

  def stillfail_stations_removed(_), do: :ok

  @doc """
  Shared-link observer callback (`SalixStore.StillfailStations.observe_links/1`)
  invoked after `link_shared/6` commits for a borrowing Group: seeds `app:monoid`
  (respecting `dismissed_seed_keys`) or requests a live refresh if already present.
  """
  @spec stillfail_station_linked(String.t()) :: :ok
  def stillfail_station_linked(group_id) when is_binary(group_id) and group_id != "" do
    case has_claimed_workspace?(group_id) do
      {:ok, true} ->
        case HomeOnboarding.seed_monoid_if_connected(group_id) do
          {:ok, [_ | _]} -> :ok
          _ -> request_refresh(group_id)
        end

      _ ->
        :ok
    end
  rescue
    e ->
      Logger.warning(
        "HomeMonoidObserver.stillfail_station_linked failed open: #{inspect(e.__struct__)}"
      )

      :ok
  end

  def stillfail_station_linked(_), do: :ok

  @doc """
  Device-connect observer callback (`SalixEnv.Registry.observe_device_connects/1`).
  Reconciles strictly against live `StillfailStations.has_claimed_workspace?/2`
  for the owning Group and every linked borrowing Group so a late async connect
  event can never resurrect an unlinked card.
  """
  @spec device_connected(map()) :: :ok
  def device_connected(
        %{
          "device_kind" => "stillfail",
          "group_id" => group_id,
          "stillfail_workspace" => ws
        } = snapshot
      )
      when is_binary(group_id) and group_id != "" and is_binary(ws) and ws != "" do
    device_id = snapshot["device_id"] || snapshot["id"]

    affected_groups =
      [group_id | linked_borrowing_groups(group_id, device_id)]
      |> Enum.uniq()

    Enum.each(affected_groups, fn gid ->
      case has_claimed_workspace?(gid) do
        {:ok, true} ->
          case HomeOnboarding.seed_monoid_if_connected(gid) do
            {:ok, [_ | _]} ->
              # `seed_widgets` already broadcast `widget.created`.
              :ok

            _ ->
              request_refresh(gid)
          end

        {:ok, false} ->
          _ = HomeWidgets.archive_unedited_seeded_widgets(gid, [Monoid.seed_key()])
          :ok

        _ ->
          :ok
      end
    end)

    :ok
  rescue
    e ->
      Logger.warning("HomeMonoidObserver.device_connected failed open: #{inspect(e.__struct__)}")
      :ok
  end

  def device_connected(_snapshot), do: :ok

  @doc """
  Device-disconnect observer callback (`SalixEnv.Registry.observe_device_disconnects/1`).
  Requests a serialized single-flight `widget.ui_refreshed` broadcast to the
  owning Group and every linked borrowing Group so open SSE clients immediately
  reflect offline status.
  """
  @spec device_disconnected(map()) :: :ok
  def device_disconnected(%{"device_kind" => "stillfail", "group_id" => group_id} = snapshot)
      when is_binary(group_id) and group_id != "" do
    device_id = snapshot["device_id"] || snapshot["id"]

    affected_groups =
      [group_id | linked_borrowing_groups(group_id, device_id)]
      |> Enum.uniq()

    Enum.each(affected_groups, &request_refresh/1)
    :ok
  rescue
    e ->
      Logger.warning(
        "HomeMonoidObserver.device_disconnected failed open: #{inspect(e.__struct__)}"
      )

      :ok
  end

  def device_disconnected(_snapshot), do: :ok

  @doc """
  `SalixWeb.StationTaskIndex` `:stillfail` scope observer callback.
  Leading + trailing debounce per `group_id` within `debounce_ms` (default
  1,000 ms): the first event requests a refresh immediately; any subsequent
  event inside the window schedules at most one trailing flush at window end so
  the latest state is never dropped.
  """
  @spec stillfail_tasks_changed(String.t(), keyword()) :: :ok
  def stillfail_tasks_changed(group_id, opts \\ [])

  def stillfail_tasks_changed(group_id, opts)
      when is_binary(group_id) and group_id != "" and is_list(opts) do
    debounce_ms = Keyword.get(opts, :debounce_ms, @debounce_ms)
    now_ms = Keyword.get(opts, :now_ms, SystemsClock.monotonic_time(:millisecond))

    case check_leading(group_id, now_ms, debounce_ms) do
      :fire_now ->
        request_refresh(group_id)

      {:defer, remaining_ms} ->
        schedule_trailing(group_id, remaining_ms)
    end
  rescue
    e ->
      Logger.warning(
        "HomeMonoidObserver.stillfail_tasks_changed failed open: #{inspect(e.__struct__)}"
      )

      :ok
  end

  def stillfail_tasks_changed(_group_id, _opts), do: :ok

  @impl true
  def handle_call(:clear_pending, _from, %{pending_trailing: pending} = state) do
    Enum.each(pending, fn {_gid, ref} -> SystemsClock.cancel_timer(ref) end)
    {:reply, :ok, %{state | pending_trailing: %{}, dirty: MapSet.new()}}
  end

  @impl true
  def handle_cast({:request_refresh, group_id}, state) do
    {:noreply, start_or_mark_dirty(state, group_id)}
  end

  @impl true
  def handle_cast({:schedule_trailing, group_id, delay_ms}, %{pending_trailing: pending} = state) do
    if Map.has_key?(pending, group_id) do
      {:noreply, state}
    else
      ref = SystemsClock.send_after(self(), {:flush_trailing, group_id}, max(delay_ms, 1))
      {:noreply, %{state | pending_trailing: Map.put(pending, group_id, ref)}}
    end
  end

  @impl true
  def handle_info({:monoid_refresh_signal, group_id}, state)
      when is_binary(group_id) and group_id != "" do
    {:noreply, start_or_mark_dirty(state, group_id)}
  end

  @impl true
  def handle_info({:flush_trailing, group_id}, %{pending_trailing: pending} = state) do
    next_pending = Map.delete(pending, group_id)

    if :ets.whereis(@debounce_table) != :undefined do
      :ets.insert(@debounce_table, {group_id, SystemsClock.monotonic_time(:millisecond)})
    end

    _ = request_refresh(group_id)
    {:noreply, %{state | pending_trailing: next_pending}}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Map.pop(state.refs, ref) do
      {nil, _} ->
        {:noreply, state}

      {group_id, next_refs} ->
        next_in_flight =
          if Map.get(state.in_flight, group_id) == ref,
            do: Map.delete(state.in_flight, group_id),
            else: state.in_flight

        base_state = %{state | in_flight: next_in_flight, refs: next_refs}

        if MapSet.member?(base_state.dirty, group_id) do
          cleaned = %{base_state | dirty: MapSet.delete(base_state.dirty, group_id)}
          {:noreply, start_or_mark_dirty(cleaned, group_id)}
        else
          {:noreply, base_state}
        end
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp start_or_mark_dirty(state, group_id) do
    if Map.has_key?(state.in_flight, group_id) do
      %{state | dirty: MapSet.put(state.dirty, group_id)}
    else
      {_pid, ref} =
        SystemsRuntime.Proc.spawn_monitor(fn ->
          broadcast_monoid_refresh(group_id)
        end)

      %{
        state
        | in_flight: Map.put(state.in_flight, group_id, ref),
          refs: Map.put(state.refs, ref, group_id)
      }
    end
  end

  defp request_refresh(group_id) do
    cond do
      SystemsRuntime.Proc.whereis(@pubsub) != nil ->
        _ = Phoenix.PubSub.broadcast(@pubsub, @refresh_signal_topic, {:monoid_refresh_signal, group_id})
        :ok

      SystemsRuntime.Proc.whereis(__MODULE__) != nil ->
        GenServer.cast(__MODULE__, {:request_refresh, group_id})
        :ok

      true ->
        broadcast_monoid_refresh(group_id)
    end
  end

  defp schedule_trailing(group_id, remaining_ms) do
    if SystemsRuntime.Proc.whereis(__MODULE__) do
      GenServer.cast(__MODULE__, {:schedule_trailing, group_id, remaining_ms})
    end

    :ok
  end

  defp raw_stations_list(group_id) do
    case SystemsRuntime.get_env(:comma_web, :home_monoid_raw_stations_fetcher) do
      fetcher when is_function(fetcher, 1) -> fetcher.(group_id)
      _ -> StillfailDevices.list(group_id)
    end
  end

  defp sanitize_public_station(station) when is_map(station) do
    station
    |> Map.take(@public_station_fields)
    |> then(fn s ->
      case s["workspace"] do
        ws when is_map(ws) -> Map.put(s, "workspace", Map.take(ws, @public_workspace_fields))
        _ -> s
      end
    end)
  end

  defp sanitize_public_station(_), do: %{}

  defp fetch_public_stations_snapshot(group_id) do
    case raw_stations_list(group_id) do
      {:ok, list} when is_list(list) ->
        {:ok, Enum.map(list, &sanitize_public_station/1)}

      _ ->
        :error
    end
  rescue
    _ -> :error
  catch
    :exit, _ -> :error
  end

  defp broadcast_monoid_refresh(group_id) do
    # Fetch the S3 station snapshot BEFORE reading the DB widget row so the
    # widget's monotonic `revision` is fresh right before `local_broadcast`
    # (preventing stale-revision drops in client `canAcceptWidget` after S3 I/O).
    snapshot_result = fetch_public_stations_snapshot(group_id)

    case HomeWidgets.get_active_by_seed_key(group_id, Monoid.seed_key()) do
      {:ok, widget} ->
        if HomeOnboarding.ephemeral_unmodified?(widget) do
          base = %{
            "widget_id" => widget["id"],
            "widget" => widget
          }

          payload =
            case snapshot_result do
              {:ok, public_stations} -> Map.put(base, "monoid_stations", public_stations)
              :error -> Map.put(base, "monoid_stations_unavailable", true)
            end

          HomeEvents.local_broadcast(group_id, "widget.ui_refreshed", payload)
        end

        :ok

      _ ->
        :ok
    end
  end

  defp linked_borrowing_groups(group_id, device_id)
       when is_binary(group_id) and group_id != "" and is_binary(device_id) and device_id != "" do
    if Ids.valid_group_id?(group_id) do
      StillfailStations.all_linked_groups(
        Ids.tenant_id_from_group!(group_id),
        group_id,
        device_id
      )
    else
      []
    end
  end

  defp linked_borrowing_groups(_, _), do: []

  defp has_claimed_workspace?(group_id) do
    if Ids.valid_group_id?(group_id) do
      StillfailStations.has_claimed_workspace?(Ids.tenant_id_from_group!(group_id), group_id)
    else
      {:ok, false}
    end
  end

  defp check_leading(_group_id, _now_ms, debounce_ms) when debounce_ms <= 0, do: :fire_now

  defp check_leading(group_id, now_ms, debounce_ms) do
    case :ets.whereis(@debounce_table) do
      :undefined ->
        :fire_now

      _tid ->
        evict_debounce_if_full(now_ms, debounce_ms)

        if :ets.insert_new(@debounce_table, {group_id, now_ms}) do
          :fire_now
        else
          cutoff = now_ms - debounce_ms

          replaced =
            :ets.select_replace(@debounce_table, [
              {{group_id, :"$1"}, [{:"=<", :"$1", cutoff}], [{{group_id, now_ms}}]}
            ])

          if replaced > 0 do
            :fire_now
          else
            remaining =
              case :ets.lookup(@debounce_table, group_id) do
                [{^group_id, last_ms}] -> max(1, debounce_ms - (now_ms - last_ms))
                _ -> debounce_ms
              end

            {:defer, remaining}
          end
        end
    end
  end

  defp evict_debounce_if_full(now_ms, debounce_ms) do
    size = :ets.info(@debounce_table, :size)

    if is_integer(size) and size >= @max_entries do
      cutoff = now_ms - debounce_ms
      :ets.select_delete(@debounce_table, [{{:_, :"$1"}, [{:"=<", :"$1", cutoff}], [true]}])
    end
  end
end
