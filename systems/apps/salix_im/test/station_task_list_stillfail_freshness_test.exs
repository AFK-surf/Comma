defmodule SalixIM.StationTaskListStillfailFreshnessTest do
  use ExUnit.Case, async: false

  alias SalixIM.Provider.Internal
  alias SalixStore.{Ids, StationTaskIndex, StillfailStations}

  defmodule FreshnessPort do
    @behaviour SalixIM.Ports.StationHostedTasks

    @impl true
    def read(_scope, _station_id, _thread, _opts), do: {:error, :device_offline}

    @impl true
    def say(_scope, _station_id, _thread, _text, _key, _requester), do: {:error, :device_offline}

    @impl true
    def stillfail_stations(_group_id) do
      case SystemsRuntime.get_env(:salix_im, :test_stillfail_stations, []) do
        {:error, reason} -> {:error, reason}
        list when is_list(list) -> {:ok, list}
      end
    end
  end

  setup do
    prev_mod = SystemsRuntime.get_env(:salix_im, :station_hosted_tasks_mod)
    SystemsRuntime.put_env(:salix_im, :station_hosted_tasks_mod, FreshnessPort)

    on_exit(fn ->
      if prev_mod,
        do: SystemsRuntime.put_env(:salix_im, :station_hosted_tasks_mod, prev_mod),
        else: SystemsRuntime.delete_env(:salix_im, :station_hosted_tasks_mod)

      SystemsRuntime.delete_env(:salix_im, :test_stillfail_stations)
    end)

    tenant_id = Ids.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    scope = %{tenant_id: tenant_id, group_id: group_id, agent: %{"role" => "router"}}

    %{tenant_id: tenant_id, group_id: group_id, scope: scope}
  end

  test "source=stillfail returns connected state and last_synced_at for online and offline stations",
       %{tenant_id: tenant_id, group_id: group_id, scope: scope} do
    dev_online = "dev_sf_on_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    dev_offline = "dev_sf_off_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    assert {:ok, _} = StillfailStations.register(tenant_id, group_id, dev_online)

    assert {:ok, %{station: st_on}} =
             StillfailStations.claim_workspace(tenant_id, group_id, dev_online, "ws_on")

    assert {:ok, _} = StillfailStations.register(tenant_id, group_id, dev_offline)

    assert {:ok, %{station: st_off}} =
             StillfailStations.claim_workspace(tenant_id, group_id, dev_offline, "ws_off")

    assert {:ok, _} =
             StationTaskIndex.apply_page(st_on, dev_online, %{
               "epoch" => "ep-1",
               "reset" => true,
               "since" => 0,
               "through" => 1,
               "rows" => [
                 %{
                   "thread" => "t-1",
                   "rev" => 1,
                   "task" => "Deploy",
                   "title" => "Deploy API",
                   "status" => "in_progress",
                   "created_by" => "lin@example.com",
                   "created_at" => 1_700_000_000_000,
                   "last_activity_at" => 1_700_000_010_000
                 }
               ]
             })

    assert {:ok, _} =
             StationTaskIndex.apply_page(st_off, dev_offline, %{
               "epoch" => "ep-1",
               "reset" => true,
               "since" => 0,
               "through" => 1,
               "rows" => [
                 %{
                   "thread" => "t-2",
                   "rev" => 1,
                   "task" => "Cached",
                   "title" => "Stale cached session",
                   "status" => "in_progress",
                   "created_by" => "lin@example.com",
                   "created_at" => 1_700_000_000_000,
                   "last_activity_at" => 1_700_000_005_000
                 }
               ]
             })

    SystemsRuntime.put_env(:salix_im, :test_stillfail_stations, [
      %{
        "id" => dev_online,
        "name" => "Acme Online",
        "connected" => true,
        "workspace" => %{"name" => "Acme Online"}
      },
      %{
        "id" => dev_offline,
        "name" => "Acme Offline",
        "connected" => false,
        "workspace" => %{"name" => "Acme Offline"}
      }
    ])

    assert {:ok, resp} =
             Internal.call(scope, "internal.station_task.list", %{"source" => "stillfail"})

    assert resp["count"] == 2
    stations_by_id = Map.new(resp["stillfail_stations"], &{&1["device_id"], &1})

    assert stations_by_id[dev_online]["connected"] == true
    assert stations_by_id[dev_online]["workspace_name"] == "Acme Online"
    assert is_integer(stations_by_id[dev_online]["last_synced_at"])

    assert stations_by_id[dev_offline]["connected"] == false
    assert stations_by_id[dev_offline]["workspace_name"] == "Acme Offline"
    assert is_integer(stations_by_id[dev_offline]["last_synced_at"])

    assert {:ok, filtered} =
             Internal.call(scope, "internal.station_task.list", %{
               "source" => "stillfail",
               "device_id" => dev_offline
             })

    assert [only] = filtered["stillfail_stations"]
    assert only["device_id"] == dev_offline
    assert only["connected"] == false

    # Station that claimed a workspace without syncing any task index page has last_synced_at == nil
    dev_unsynced = "dev_sf_unsynced_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    assert {:ok, _} = StillfailStations.register(tenant_id, group_id, dev_unsynced)
    assert {:ok, _} = StillfailStations.claim_workspace(tenant_id, group_id, dev_unsynced, "ws_unsynced")

    SystemsRuntime.put_env(:salix_im, :test_stillfail_stations, [
      %{
        "id" => dev_unsynced,
        "name" => "Unsynced WS",
        "connected" => true,
        "workspace" => %{"name" => "Unsynced WS"}
      }
    ])

    assert {:ok, unsynced_resp} =
             Internal.call(scope, "internal.station_task.list", %{
               "source" => "stillfail",
               "device_id" => dev_unsynced
             })

    assert [unsynced_entry] = unsynced_resp["stillfail_stations"]
    assert unsynced_entry["last_synced_at"] == nil

    # Station status lookup failure returns station_status_unavailable=true and connected=nil
    SystemsRuntime.put_env(:salix_im, :test_stillfail_stations, {:error, :unavailable})

    assert {:ok, err_resp} =
             Internal.call(scope, "internal.station_task.list", %{"source" => "stillfail"})

    assert err_resp["station_status_unavailable"] == true
    err_by_id = Map.new(err_resp["stillfail_stations"], &{&1["device_id"], &1})
    assert err_by_id[dev_online]["connected"] == nil
    assert is_integer(err_by_id[dev_online]["last_synced_at"])
  end

  test "participant, created_by email normalization, and exclude_archived work without exposing participants",
       %{tenant_id: tenant_id, group_id: group_id, scope: scope} do
    dev = "dev_sf_part_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    assert {:ok, _} = StillfailStations.register(tenant_id, group_id, dev)
    assert {:ok, %{station: st}} = StillfailStations.claim_workspace(tenant_id, group_id, dev, "ws_p")

    assert {:ok, _} =
             StationTaskIndex.apply_page(st, dev, %{
               "epoch" => "ep-1",
               "reset" => true,
               "since" => 0,
               "through" => 5,
               "rows" => [
                 %{
                   "thread" => "t-created",
                   "rev" => 1,
                   "task" => "Created",
                   "title" => "Created by Lin",
                   "status" => "done",
                   "created_by" => " Lin@Example.COM ",
                   "created_at" => 1_700_000_001_000,
                   "last_activity_at" => 1_700_000_050_000
                 },
                 %{
                   "thread" => "t-part",
                   "rev" => 2,
                   "task" => "Participant",
                   "title" => "Lin in participants",
                   "status" => "in_progress",
                   "created_by" => "teammate@example.com",
                   "participants" => ["lin@example.com", "teammate@example.com"],
                   "created_at" => 1_700_000_002_000,
                   "last_activity_at" => 1_700_000_040_000
                 },
                 %{
                   "thread" => "t-waits",
                   "rev" => 3,
                   "task" => "Waits",
                   "title" => "Waits for Lin",
                   "status" => "in_progress",
                   "created_by" => "other@example.com",
                   "waits_for" => ["lin@example.com"],
                   "created_at" => 1_700_000_003_000,
                   "last_activity_at" => 1_700_000_030_000
                 },
                 %{
                   "thread" => "t-archived",
                   "rev" => 4,
                   "task" => "Archived",
                   "title" => "Old archived",
                   "status" => "archived",
                   "created_by" => "lin@example.com",
                   "created_at" => 1_700_000_004_000,
                   "last_activity_at" => 1_700_000_060_000
                 },
                 %{
                   "thread" => "t-non-email",
                   "rev" => 5,
                   "task" => "Named",
                   "title" => "Platform handle row",
                   "status" => "in_progress",
                   "created_by" => "LinBot",
                   "created_at" => 1_700_000_005_000,
                   "last_activity_at" => 1_700_000_020_000
                 }
               ]
             })

    # 1. participant matches created_by + participants + waits_for (case/space normalized)
    #    and exclude_archived keeps done while dropping archived, and never leaks participants field
    assert {:ok, resp} =
             Internal.call(scope, "internal.station_task.list", %{
               "source" => "stillfail",
               "participant" => "  LIN@example.com ",
               "exclude_archived" => true
             })

    titles = Enum.map(resp["tasks"], & &1["title"])
    assert titles == ["Created by Lin", "Lin in participants", "Waits for Lin"]
    refute Enum.any?(resp["tasks"], &Map.has_key?(&1, "participants"))

    # 2. Blank participant is rejected
    assert {:error, msg} =
             Internal.call(scope, "internal.station_task.list", %{
               "source" => "stillfail",
               "participant" => "   "
             })

    assert msg =~ "participant"

    # 3. exclude_archived + status=archived is rejected
    assert {:error, conflict_msg} =
             Internal.call(scope, "internal.station_task.list", %{
               "source" => "stillfail",
               "exclude_archived" => true,
               "status" => "archived"
             })

    assert conflict_msg =~ "exclude_archived"

    # 4. created_by normalizes emails, preserves exact match for non-email handles
    assert {:ok, by_email} =
             Internal.call(scope, "internal.station_task.list", %{
               "source" => "stillfail",
               "created_by" => "lin@example.com",
               "exclude_archived" => true
             })

    assert Enum.map(by_email["tasks"], & &1["title"]) == ["Created by Lin"]

    assert {:ok, exact_handle} =
             Internal.call(scope, "internal.station_task.list", %{
               "source" => "stillfail",
               "created_by" => "LinBot"
             })

    assert Enum.map(exact_handle["tasks"], & &1["title"]) == ["Platform handle row"]

    assert {:ok, wrong_case_handle} =
             Internal.call(scope, "internal.station_task.list", %{
               "source" => "stillfail",
               "created_by" => "linbot"
             })

    assert wrong_case_handle["tasks"] == []
  end
end
