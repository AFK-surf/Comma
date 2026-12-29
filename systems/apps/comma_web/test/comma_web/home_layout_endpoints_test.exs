defmodule CommaWeb.HomeLayoutEndpointsTest do
  use ExUnit.Case, async: false
  import Plug.Conn
  import Plug.Test

  alias CommaWeb.HomeLayoutEndpoints
  alias SalixStore.{HomeSpaces, HomeWidgets}

  setup do
    Comma.DesktopFeatureFlags.invalidate()
    on_exit(&Comma.DesktopFeatureFlags.invalidate/0)
    :ok
  end

  defp unique_workspace do
    n = Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))
    %{"id" => "wsp1_home_ep_" <> n, "default_group_id" => "grp1_home_ep_" <> n}
  end

  test "create_widget whitelists params, forces placement_owner=user, and supports phase=working placeholder" do
    ws = unique_workspace()
    {:ok, [def_sp]} = HomeSpaces.list(ws["default_group_id"])
    placeholder_id = "hwg_66666666-6666-4666-8666-666666666666"

    conn =
      conn(:post, "/v1/comma/workspaces/#{ws["id"]}/home/widgets")
      |> HomeLayoutEndpoints.create_widget(ws, %{
        "id" => placeholder_id,
        "space_id" => def_sp["id"],
        "phase" => "working",
        "size" => "large",
        "col" => 0,
        "sort_order" => 2,
        "title" => "Generating...",
        "placement_owner" => "agent",
        "require_known_ui_ref" => true
      })

    assert conn.status == 201
    %{"widget" => widget} = Jason.decode!(conn.resp_body)
    assert widget["id"] == placeholder_id
    assert widget["placement_owner"] == "user"
    assert widget["phase"] == "working"
    assert widget["ui_ref"] == nil
    assert widget["ui_payload"] == nil
    assert widget["space_id"] == def_sp["id"]
    assert widget["size"] == "large"
    assert widget["sort_order"] == 2
  end

  test "delete_space returns HTTP 422 widget_limit when moving widgets would exceed 64 in default space" do
    ws = unique_workspace()
    group_id = ws["default_group_id"]
    {:ok, [def_sp]} = HomeSpaces.list(group_id)
    {:ok, sp2} = HomeSpaces.create(group_id, %{"name" => "Extra"})

    # Default space starts with 1 builtin widget (meetings); fill to 64 active widgets
    for i <- 1..63 do
      assert {:ok, _} =
               HomeWidgets.create(group_id, %{
                 "space_id" => def_sp["id"],
                 "kind" => "custom_ui",
                 "title" => "W#{i}"
               })
    end

    assert {:ok, _} =
             HomeWidgets.create(group_id, %{
               "space_id" => sp2["id"],
               "kind" => "custom_ui",
               "title" => "Overflow"
             })

    conn =
      conn(:delete, "/v1/comma/workspaces/#{ws["id"]}/home/spaces/#{sp2["id"]}")
      |> HomeLayoutEndpoints.delete_space(ws, sp2["id"])

    assert conn.status == 422
    assert %{"error" => "widget_limit"} = Jason.decode!(conn.resp_body)
  end

  test "GET /home/layout and SSE snapshot carry monotonic top-level integer revision" do
    ws = unique_workspace()

    conn1 =
      conn(:get, "/v1/comma/workspaces/#{ws["id"]}/home/layout")
      |> HomeLayoutEndpoints.get_layout(ws)

    assert conn1.status == 200
    layout1 = Jason.decode!(conn1.resp_body)
    assert is_integer(layout1["revision"]) and layout1["revision"] >= 1

    # Mutate layout -> revision strictly increases
    conn_create =
      conn(:post, "/v1/comma/workspaces/#{ws["id"]}/home/widgets")
      |> HomeLayoutEndpoints.create_widget(ws, %{
        "kind" => "custom_ui",
        "title" => "Rev Check"
      })

    assert conn_create.status == 201
    %{"widget" => created} = Jason.decode!(conn_create.resp_body)
    assert created["revision"] > layout1["revision"]

    conn2 =
      conn(:get, "/v1/comma/workspaces/#{ws["id"]}/home/layout")
      |> HomeLayoutEndpoints.get_layout(ws)

    assert conn2.status == 200
    layout2 = Jason.decode!(conn2.resp_body)
    assert layout2["revision"] == created["revision"]
    assert layout2["revision"] > layout1["revision"]

    # SSE snapshot also carries the exact top-level integer revision
    send(self(), {SalixWeb.EventStream, :draining})

    sse_conn =
      conn(:get, "/v1/comma/workspaces/#{ws["id"]}/home/events")
      |> HomeLayoutEndpoints.events(%{"id" => "usr_rev_1"}, %{}, ws)

    assert sse_conn.status == 200
    assert sse_conn.resp_body =~ "event: snapshot\n"
    [_, data_json] = Regex.run(~r/event: snapshot\ndata: (.+)\n\n/, sse_conn.resp_body)
    snapshot = Jason.decode!(data_json)
    assert snapshot["revision"] == layout2["revision"]
  end

  test "POST /home/widgets safely backfills ui_payload from state_json.part on non-working widgets only" do
    ws = unique_workspace()
    {:ok, [def_sp]} = HomeSpaces.list(ws["default_group_id"])

    valid_part = %{
      "version" => 4,
      "view" => %{
        "type" => "surface",
        "title" => "From State Part",
        "children" => [%{"type" => "text", "text" => "Backfilled"}]
      },
      "state" => %{"count" => 1}
    }

    # 1) Non-working with ui_payload=nil and valid state_json.part -> backfills ui_payload
    conn1 =
      conn(:post, "/v1/comma/workspaces/#{ws["id"]}/home/widgets")
      |> HomeLayoutEndpoints.create_widget(ws, %{
        "space_id" => def_sp["id"],
        "kind" => "custom_ui",
        "phase" => "pinned",
        "state_json" => %{"part" => valid_part}
      })

    assert conn1.status == 201
    %{"widget" => w1} = Jason.decode!(conn1.resp_body)
    assert w1["ui_payload"] == valid_part
    assert w1["title"] == "From State Part"

    # 2) Working placeholder with state_json.part -> does NOT backfill ui_payload
    conn2 =
      conn(:post, "/v1/comma/workspaces/#{ws["id"]}/home/widgets")
      |> HomeLayoutEndpoints.create_widget(ws, %{
        "space_id" => def_sp["id"],
        "phase" => "working",
        "title" => "Drafting",
        "state_json" => %{"part" => valid_part}
      })

    assert conn2.status == 201
    %{"widget" => w2} = Jason.decode!(conn2.resp_body)
    assert w2["ui_payload"] == nil

    # 3) Unsafe/invalid state_json.part (html/script or malformed view) -> ignored safely (ui_payload stays nil)
    conn3 =
      conn(:post, "/v1/comma/workspaces/#{ws["id"]}/home/widgets")
      |> HomeLayoutEndpoints.create_widget(ws, %{
        "space_id" => def_sp["id"],
        "kind" => "custom_ui",
        "title" => "Unsafe Part",
        "state_json" => %{"part" => %{"html" => "<script>alert(1)</script>"}}
      })

    assert conn3.status == 201
    %{"widget" => w3} = Jason.decode!(conn3.resp_body)
    assert w3["ui_payload"] == nil
  end

  test "DELETE /home/widgets/:id returns deleted, widget_id, space_id, and monotonic revision" do
    ws = unique_workspace()
    {:ok, [def_sp]} = HomeSpaces.list(ws["default_group_id"])

    conn_create =
      conn(:post, "/v1/comma/workspaces/#{ws["id"]}/home/widgets")
      |> HomeLayoutEndpoints.create_widget(ws, %{
        "space_id" => def_sp["id"],
        "kind" => "custom_ui",
        "title" => "Delete Rev Check"
      })

    assert conn_create.status == 201
    %{"widget" => created} = Jason.decode!(conn_create.resp_body)

    conn_del =
      conn(:delete, "/v1/comma/workspaces/#{ws["id"]}/home/widgets/#{created["id"]}")
      |> HomeLayoutEndpoints.delete_widget(ws, created["id"])

    assert conn_del.status == 200
    body = Jason.decode!(conn_del.resp_body)
    assert body["deleted"] == true
    assert body["widget_id"] == created["id"]
    assert body["space_id"] == def_sp["id"]
    assert is_integer(body["revision"]) and body["revision"] > created["revision"]
  end

  test "GET /home/layout seeds IP-based weather and next_holiday when home_spaces_enabled is on and never resurrects deleted cards" do
    SystemsRuntime.Test.put_env(:comma_core, :home_spaces_enabled, true)
    Comma.HomeOnboarding.Weather.clear_cache()

    SystemsRuntime.Test.put_env(:comma_core, :home_weather_fetcher, fn _geo, _opts ->
      {:ok,
       %{
         "current" => %{"temperature_2m" => 19.0, "weather_code" => 0},
         "daily" => %{
           "weather_code" => [0, 1],
           "temperature_2m_max" => [23.0, 22.0],
           "temperature_2m_min" => [14.0, 13.0]
         }
       }}
    end)

    ws = unique_workspace()

    conn1 =
      conn(:get, "/v1/comma/workspaces/#{ws["id"]}/home/layout")
      |> put_req_header("cf-ipcountry", "CN")
      |> put_req_header("cf-ipcity", "Shanghai")
      |> HomeLayoutEndpoints.get_layout(ws, %{"id" => "usr_onb_1"})

    assert conn1.status == 200
    layout1 = Jason.decode!(conn1.resp_body)

    seed_keys1 =
      layout1["widgets"] |> Enum.map(& &1["seed_key"]) |> Enum.reject(&is_nil/1) |> Enum.sort()

    assert seed_keys1 == ["default:next_holiday", "default:weather"]

    # Reload is strictly idempotent with identical revision
    conn2 =
      conn(:get, "/v1/comma/workspaces/#{ws["id"]}/home/layout")
      |> put_req_header("cf-ipcountry", "CN")
      |> put_req_header("cf-ipcity", "Shanghai")
      |> HomeLayoutEndpoints.get_layout(ws, %{"id" => "usr_onb_1"})

    assert conn2.status == 200
    layout2 = Jason.decode!(conn2.resp_body)
    assert layout2["revision"] == layout1["revision"]

    # Delete default:weather -> never resurrects on subsequent GET /home/layout
    weather_widget = Enum.find(layout1["widgets"], &(&1["seed_key"] == "default:weather"))

    conn_del =
      conn(:delete, "/v1/comma/workspaces/#{ws["id"]}/home/widgets/#{weather_widget["id"]}")
      |> HomeLayoutEndpoints.delete_widget(ws, weather_widget["id"])

    assert conn_del.status == 200

    conn3 =
      conn(:get, "/v1/comma/workspaces/#{ws["id"]}/home/layout")
      |> put_req_header("cf-ipcountry", "CN")
      |> put_req_header("cf-ipcity", "Shanghai")
      |> HomeLayoutEndpoints.get_layout(ws, %{"id" => "usr_onb_1"})

    assert conn3.status == 200
    layout3 = Jason.decode!(conn3.resp_body)
    assert "default:weather" in layout3["dismissed_seed_keys"]
    refute Enum.any?(layout3["widgets"], &(&1["seed_key"] == "default:weather"))
  end

  test "GET /home/events SSE triggers Trigger B seeding on first connect and stays zero-write on reconnect" do
    SystemsRuntime.Test.put_env(:comma_core, :home_spaces_enabled, true)
    Comma.HomeOnboarding.Weather.clear_cache()

    SystemsRuntime.Test.put_env(:comma_core, :home_weather_fetcher, fn _geo, _opts ->
      {:ok,
       %{
         "current" => %{"temperature_2m" => 21.0, "weather_code" => 0},
         "daily" => %{
           "weather_code" => [0, 1],
           "temperature_2m_max" => [24.0, 23.0],
           "temperature_2m_min" => [15.0, 14.0]
         }
       }}
    end)

    ws = unique_workspace()
    user = %{"id" => "usr_sse_onb_1"}

    # First SSE connect seeds default:weather + default:next_holiday BEFORE subscribing
    # so the initial snapshot includes both cards and no redundant widget.created is emitted.
    send(self(), {SalixWeb.EventStream, :draining})

    sse1 =
      conn(:get, "/v1/comma/workspaces/#{ws["id"]}/home/events")
      |> put_req_header("cf-ipcountry", "CN")
      |> put_req_header("cf-ipcity", "Shanghai")
      |> HomeLayoutEndpoints.events(user, %{}, ws)

    assert sse1.status == 200
    assert sse1.resp_body =~ "event: snapshot\n"
    refute sse1.resp_body =~ "event: layout_changed\n"
    [_, snap1_json] = Regex.run(~r/event: snapshot\ndata: (.+)\n\n/, sse1.resp_body)
    snap1 = Jason.decode!(snap1_json)

    seed_keys1 =
      snap1["widgets"] |> Enum.map(& &1["seed_key"]) |> Enum.reject(&is_nil/1) |> Enum.sort()

    assert seed_keys1 == ["default:next_holiday", "default:weather"]
    assert is_integer(snap1["defaults_seeded_at"])
    weather1 = Enum.find(snap1["widgets"], &(&1["seed_key"] == "default:weather"))
    assert weather1["state_json"]["temperature"] == 21

    # Second SSE reconnect skips seeding (identical revision) and still projects live weather/holiday
    send(self(), {SalixWeb.EventStream, :draining})

    sse2 =
      conn(:get, "/v1/comma/workspaces/#{ws["id"]}/home/events")
      |> put_req_header("cf-ipcountry", "CN")
      |> put_req_header("cf-ipcity", "Shanghai")
      |> HomeLayoutEndpoints.events(user, %{}, ws)

    assert sse2.status == 200
    [_, snap2_json] = Regex.run(~r/event: snapshot\ndata: (.+)\n\n/, sse2.resp_body)
    snap2 = Jason.decode!(snap2_json)
    assert snap2["revision"] == snap1["revision"]
    weather2 = Enum.find(snap2["widgets"], &(&1["seed_key"] == "default:weather"))
    assert weather2["state_json"]["temperature"] == 21
  end

  test "HTTP create_widget and update_widget reject top-level owns_source, silently strip legacy state_json._owns_source, and support full Undo + PATCH roundtrip" do
    ws = unique_workspace()
    group_id = ws["default_group_id"]
    {:ok, [def_sp]} = HomeSpaces.list(group_id)

    conn_bad_create_1 =
      conn(:post, "/v1/comma/workspaces/#{ws["id"]}/home/widgets")
      |> HomeLayoutEndpoints.create_widget(ws, %{
        "space_id" => def_sp["id"],
        "title" => "Owned Attempt",
        "owns_source" => true
      })

    assert conn_bad_create_1.status == 400
    assert Jason.decode!(conn_bad_create_1.resp_body)["field"] == "owns_source"

    # Legacy state_json._owns_source echoed by clients is silently stripped, never 400
    conn_legacy_create =
      conn(:post, "/v1/comma/workspaces/#{ws["id"]}/home/widgets")
      |> HomeLayoutEndpoints.create_widget(ws, %{
        "space_id" => def_sp["id"],
        "kind" => "custom_ui",
        "title" => "Legacy State Echo",
        "state_json" => %{"_owns_source" => true, "note" => "kept"}
      })

    assert conn_legacy_create.status == 201
    %{"widget" => w} = Jason.decode!(conn_legacy_create.resp_body)
    refute Map.has_key?(w["state_json"], "_owns_source")
    assert w["state_json"]["note"] == "kept"

    conn_bad_patch_1 =
      conn(:patch, "/v1/comma/workspaces/#{ws["id"]}/home/widgets/#{w["id"]}")
      |> HomeLayoutEndpoints.update_widget(ws, w["id"], %{"owns_source" => true})

    assert conn_bad_patch_1.status == 400
    assert Jason.decode!(conn_bad_patch_1.resp_body)["field"] == "owns_source"

    conn_legacy_patch =
      conn(:patch, "/v1/comma/workspaces/#{ws["id"]}/home/widgets/#{w["id"]}")
      |> HomeLayoutEndpoints.update_widget(ws, w["id"], %{
        "title" => "Renamed",
        "state_json" => %{"_owns_source" => true, "note" => "patched"}
      })

    assert conn_legacy_patch.status == 200
    %{"widget" => patched} = Jason.decode!(conn_legacy_patch.resp_body)
    assert patched["title"] == "Renamed"
    refute Map.has_key?(patched["state_json"], "_owns_source")
    assert patched["state_json"]["note"] == "patched"

    # Full P1-1 roundtrip: create owned monitoring widget -> GET layout -> DELETE -> Undo POST
    # echoing full state_json -> Loop returns active -> PATCH title succeeds
    n = Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))
    widget_id = "hwg_77777777-7777-4777-8777-" <> String.pad_leading(n, 12, "0")
    loop_id = "loop1_ep_" <> n
    now = SystemsClock.system_time(:millisecond)

    assert {:ok, _} =
             SalixStore.Loops.create(%{
               "id" => loop_id,
               "agent_id" => "agt1_ep_" <> n,
               "tenant_id" => "ten1_ep",
               "group_id" => group_id,
               "session_id" => "ses1_ep_" <> n,
               "name" => "Owned Monitor Loop",
               "trigger" => %{"every_minutes" => 5},
               "status" => "active",
               "incarnation" => 1,
               "config" => %{
                 "owned_by_widget_id" => widget_id,
                 "owned_by_workspace_id" => group_id
               },
               "checkpoint" => %{},
               "created_at" => now,
               "updated_at" => now
             })

    assert {:ok, _created} =
             HomeWidgets.create(group_id, %{
               "id" => widget_id,
               "space_id" => def_sp["id"],
               "kind" => "custom_ui",
               "title" => "Owned Monitor",
               "loop_id" => loop_id,
               "owns_source" => true,
               "state_json" => %{"_notify_mode" => "heads_up"}
             })

    conn_get =
      conn(:get, "/v1/comma/workspaces/#{ws["id"]}/home/layout")
      |> HomeLayoutEndpoints.get_layout(ws)

    assert conn_get.status == 200
    layout = Jason.decode!(conn_get.resp_body)
    fetched = Enum.find(layout["widgets"], &(&1["id"] == widget_id))
    assert is_map(fetched)
    refute Map.has_key?(fetched["state_json"], "_owns_source")
    assert fetched["state_json"]["_notify_mode"] == "heads_up"

    conn_del =
      conn(:delete, "/v1/comma/workspaces/#{ws["id"]}/home/widgets/#{widget_id}")
      |> HomeLayoutEndpoints.delete_widget(ws, widget_id)

    assert conn_del.status == 200

    assert {:ok, %{"status" => "paused", "paused_by" => "widget_archived"}} =
             SalixStore.Loops.get(loop_id)

    # Undo POST echoing the exact state_json returned by GET layout
    conn_undo =
      conn(:post, "/v1/comma/workspaces/#{ws["id"]}/home/widgets")
      |> HomeLayoutEndpoints.create_widget(ws, %{
        "id" => widget_id,
        "space_id" => def_sp["id"],
        "kind" => "custom_ui",
        "title" => fetched["title"],
        "state_json" => fetched["state_json"]
      })

    assert conn_undo.status == 201
    assert {:ok, %{"status" => "active"}} = SalixStore.Loops.get(loop_id)

    # PATCH title echoing state_json also succeeds
    conn_patch_after_undo =
      conn(:patch, "/v1/comma/workspaces/#{ws["id"]}/home/widgets/#{widget_id}")
      |> HomeLayoutEndpoints.update_widget(ws, widget_id, %{
        "title" => "Owned Monitor v2",
        "state_json" => fetched["state_json"]
      })

    assert conn_patch_after_undo.status == 200
    assert Jason.decode!(conn_patch_after_undo.resp_body)["widget"]["title"] == "Owned Monitor v2"
  end
end
