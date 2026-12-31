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

    assert seed_keys1 == ["builtin:meetings", "default:next_holiday", "default:weather"]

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

    assert seed_keys1 == ["builtin:meetings", "default:next_holiday", "default:weather"]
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

  test "a competing edit between refresh read and write returns a conflict" do
    ws = unique_workspace()
    group = ws["default_group_id"]
    holiday = Comma.HomeOnboarding.Holidays.build_widget_spec(%{country: "US"}, ~D[2026-01-01])
    {:ok, [card]} = HomeWidgets.seed_widgets(group, [holiday])
    owner = self()
    key = {__MODULE__, owner}

    # Interleave a real edit after the first read, before the refresh can save its snapshot.
    handler = fn _, _, meta, _ ->
      if self() == owner and meta.source == "home_widgets" do
        :telemetry.detach(key)
        HomeWidgets.update(group, card["id"], %{"title" => "My holiday"})
      end
    end

    :ok = :telemetry.attach(key, [:salix_store, :repo, :query], handler, nil)

    try do
      response = HomeLayoutEndpoints.refresh_widget(conn(:post, "/"), %{}, ws, card["id"])
      assert response.status == 409
      assert Jason.decode!(response.resp_body)["error"] == "conflict"
      assert {:ok, %{"title" => "My holiday"}} = HomeWidgets.get(group, card["id"])
      refute CommaWeb.HomeWidgetRefresh.inflight?(group, card["id"])
    after
      :telemetry.detach(key)
    end
  end

  test "reorder and record writes return the viewer's localized card" do
    ws = unique_workspace()
    group = ws["default_group_id"]
    user = %{"id" => "viewer", "locale" => "zh-CN"}
    [app] = Comma.HomeOnboarding.plugin_specs("feishu")
    {:ok, [card]} = HomeWidgets.seed_widgets(group, [app])
    item = Map.take(card, ["id", "space_id"]) |> Map.put("sort_order", 7)

    reordered =
      HomeLayoutEndpoints.reorder_widgets(conn(:post, "/"), ws, %{"items" => [item]}, user)

    assert reordered.status == 200
    [moved] = Jason.decode!(reordered.resp_body)["widgets"]

    saved =
      HomeLayoutEndpoints.upsert_widget_records(conn(:post, "/"), user, ws, card["id"], %{
        "records" => %{"q1" => "done"}
      })

    assert saved.status == 200

    for widget <- [moved, Jason.decode!(saved.resp_body)["widget"]] do
      assert widget["title"] == "飞书"
      assert widget["ui_payload"]["view"]["subtitle"] == "未读消息和待审批事项"
      assert widget["workspace_id"] == ws["id"]
    end

    assert {:ok, %{"title" => "Feishu", "view_rev" => 1}} = HomeWidgets.get(group, card["id"])
  end

  test "PATCH and stale PATCH project the same card without storing the viewer language" do
    ws = unique_workspace()
    group = ws["default_group_id"]
    user = %{"locale" => "zh-CN"}
    [app] = Comma.HomeOnboarding.plugin_specs("feishu")
    {:ok, [card]} = HomeWidgets.seed_widgets(group, [app])
    patch = %{"sort_order" => 7, "expected_revision" => card["revision"]}

    for {status, field} <- [{200, "widget"}, {409, "latest"}] do
      response =
        conn(:patch, "/")
        |> put_req_header("accept-language", "en-US")
        |> HomeLayoutEndpoints.update_widget(ws, card["id"], patch, user)

      assert response.status == status
      widget = Jason.decode!(response.resp_body)[field]
      assert widget["title"] == "飞书"
      assert widget["ui_payload"]["view"]["subtitle"] == "未读消息和待审批事项"
      assert widget["workspace_id"] == ws["id"]
      assert widget["view_rev"] == 1
    end

    {:ok, widgets} = HomeWidgets.list(group)
    stored = Enum.find(widgets, &(&1["id"] == card["id"]))
    assert stored["view_rev"] == 1
    assert stored["title"] == "Feishu"
    assert stored["ui_payload"] == card["ui_payload"]
  end

  defmodule LocaleSwitchAdapter do
    # Advance only when Plug writes a frame, so the account changes between events.
    defdelegate send_chunked(state, status, headers), to: Plug.Adapters.Test.Conn
    defdelegate get_http_protocol(state), to: Plug.Adapters.Test.Conn

    def chunk(%{locales: [locale | rest]} = state, body) do
      {:ok, _} = Comma.Accounts.update_user(state.user_id, %{"locale" => locale})
      send(self(), {:home_layout_changed, state.event})
      Plug.Adapters.Test.Conn.chunk(%{state | locales: rest}, body)
    end

    def chunk(%{locales: []} = state, body) do
      send(self(), {SalixWeb.EventStream, :draining})
      Plug.Adapters.Test.Conn.chunk(state, body)
    end
  end

  test "one Home stream follows English, Chinese and English without rewriting the card" do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Comma.Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)
    ws = unique_workspace()
    group = ws["default_group_id"]
    {:ok, user} = Comma.Accounts.create_user(%{"email" => "stream-#{group}@comma.test"})
    {:ok, user} = Comma.Accounts.update_user(user["id"], %{"locale" => "en"})
    [app] = Comma.HomeOnboarding.plugin_specs("feishu")
    {:ok, [card]} = HomeWidgets.seed_widgets(group, [app])
    base = conn(:get, "/") |> put_req_header("cf-ipcountry", "US")
    {_, state} = base.adapter

    state =
      Map.merge(state, %{
        user_id: user["id"],
        locales: ["en", "zh-CN", "en"],
        event: %{"widget" => card, "widgets" => [card]}
      })

    stream = %{base | adapter: {LocaleSwitchAdapter, state}}
    frames = HomeLayoutEndpoints.events(stream, user, %{}, ws).resp_body

    [first, chinese, last] =
      for [_, data] <- Regex.scan(~r/event: layout_changed\ndata: (.+)\n\n/, frames),
          do: Jason.decode!(data)

    assert first == last

    for widget <- [first["widget"], hd(first["widgets"])] do
      assert widget["title"] == "Feishu"
      assert widget["ui_payload"] == card["ui_payload"]
      view = widget["ui_payload"]["view"]
      assert view["subtitle"] == "Unread messages & pending approvals"
      [_, button] = view["children"]
      assert button["label"] == "Update now"
      assert button["action"] == %{"refresh" => true}
    end

    for widget <- [chinese["widget"], hd(chinese["widgets"])] do
      assert widget["title"] == "飞书"
      view = widget["ui_payload"]["view"]
      assert view["subtitle"] == "未读消息和待审批事项"
      [body, button] = view["children"]
      assert body["text"] =~ "未读的飞书消息"
      assert button["label"] == "立即更新"
      assert button["action"] == %{"refresh" => true}
    end

    assert {:ok, stored} = HomeWidgets.get(group, card["id"])

    assert Map.take(stored, ~w(title ui_payload view_rev)) ==
             Map.take(card, ~w(title ui_payload view_rev))
  end

  test "account locale wins for GET, snapshot, both incremental shapes and manual refresh" do
    ws = unique_workspace()
    group = ws["default_group_id"]
    user = %{"id" => "viewer", "locale" => "zh-CN"}

    base =
      conn(:get, "/")
      |> put_req_header("cf-ipcountry", "US")
      |> put_req_header("accept-language", "en-US")

    [app] = Comma.HomeOnboarding.plugin_specs("feishu")
    holiday = Comma.HomeOnboarding.Holidays.build_widget_spec(%{country: "US"}, ~D[2026-01-01])
    {:ok, seeded} = HomeWidgets.seed_widgets(group, [app, holiday])
    card = Enum.find(seeded, &(&1["seed_key"] == "app:feishu"))
    calendar = Enum.find(seeded, &(&1["seed_key"] == "default:next_holiday"))
    layout = HomeLayoutEndpoints.get_layout(base, ws, user).resp_body |> Jason.decode!()
    assert Enum.any?(layout["widgets"], &(&1["title"] == "飞书"))

    assert Enum.any?(
             layout["widgets"],
             &(&1["seed_key"] == "builtin:meetings" and &1["title"] == "会议")
           )

    send(self(), {:home_layout_changed, %{"widget" => card, "widgets" => [card]}})
    send(self(), {SalixWeb.EventStream, :draining})
    frames = HomeLayoutEndpoints.events(base, user, %{}, ws).resp_body

    [snapshot, change] =
      for [_, data] <- Regex.scan(~r/data: (.+)\n\n/, frames), do: Jason.decode!(data)

    assert Enum.any?(snapshot["widgets"], &(&1["title"] == "飞书"))
    assert change["widget"]["title"] == "飞书"
    assert hd(change["widgets"])["title"] == "飞书"

    body =
      HomeLayoutEndpoints.refresh_widget(base, user, ws, calendar["id"]).resp_body
      |> Jason.decode!()

    assert body["widget"]["title"] =~ ~r/\p{Han}/u
    assert body["widget"]["state_json"]["country"] == "US"
    assert is_integer(body["widget"]["state_json"]["_refreshed_at"])
    {:ok, stored} = HomeWidgets.list(group)

    for original <- [calendar, card] do
      current = Enum.find(stored, &(&1["id"] == original["id"]))
      assert current["title"] == original["title"]
      assert current["ui_payload"] == original["ui_payload"]
      assert current["view_rev"] == 1
    end
  end

  test "HTTP undo of deleted app:monoid strips client-echoed personal ui_payload, state_json, and synthetic hwg_ ui_ref before DB persistence" do
    tenant_id = SalixStore.Ids.new_tenant_id()
    group_id = SalixStore.Ids.new_group_id(tenant_id)
    ws = %{"id" => "wsp1_undo_monoid_#{SystemsRuntime.Proc.unique_integer([:positive])}", "default_group_id" => group_id}
    dev_id = "dev_undo_http_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    assert {:ok, _} = SalixStore.StillfailStations.register(tenant_id, group_id, dev_id)

    assert {:ok, %{station: st}} =
             SalixStore.StillfailStations.claim_workspace(tenant_id, group_id, dev_id, "ws_http")

    assert {:ok, _} =
             SalixStore.StationTaskIndex.apply_page(st, dev_id, %{
               "epoch" => "ep-1",
               "reset" => true,
               "since" => 0,
               "through" => 1,
               "rows" => [
                 %{
                   "rev" => 1,
                   "thread" => "t-http-secret",
                   "task" => "HTTP Secret",
                   "title" => "HTTP Member A Private Deal",
                   "status" => "in_progress",
                   "created_by" => "alice@example.com",
                   "waits_for" => ["alice@example.com"],
                   "attention" => "need",
                   "url" => "https://app.monoid.build/o/ws/st/http-secret",
                   "created_at" => 1_700_000_001_000,
                   "last_activity_at" => 1_700_000_500_000
                 }
               ]
             })

    assert {:ok, [seeded]} = Comma.HomeOnboarding.seed_monoid_if_connected(ws)
    widget_id = seeded["id"]
    user_a = %{"id" => "usr_alice", "email" => "alice@example.com"}

    # Step 1: Member A GET /home/layout receives projected private session
    get_conn =
      conn(:get, "/v1/comma/workspaces/#{ws["id"]}/home/layout")
      |> HomeLayoutEndpoints.get_layout(ws, user_a)

    assert get_conn.status == 200
    layout = Jason.decode!(get_conn.resp_body)
    monoid_a = Enum.find(layout["widgets"], &(&1["id"] == widget_id))
    assert Jason.encode!(monoid_a["ui_payload"]) =~ "HTTP Member A Private Deal"

    # Step 2: Member A deletes the widget
    del_conn =
      conn(:delete, "/v1/comma/workspaces/#{ws["id"]}/home/widgets/#{widget_id}")
      |> HomeLayoutEndpoints.delete_widget(ws, widget_id)

    assert del_conn.status == 200

    # Step 3: Member A clicks Undo -> POST /home/widgets echoing synthetic hwg_ ui_ref + personal payload
    undo_conn =
      conn(:post, "/v1/comma/workspaces/#{ws["id"]}/home/widgets")
      |> HomeLayoutEndpoints.create_widget(
        ws,
        %{
          "id" => widget_id,
          "space_id" => seeded["space_id"],
          "kind" => "custom_ui",
          "size" => "medium",
          "title" => "Monoid",
          "phase" => "pinned",
          "ui_ref" => widget_id,
          "ui_payload" => monoid_a["ui_payload"],
          "state_json" => monoid_a["state_json"]
        },
        user_a
      )

    assert undo_conn.status == 201

    # Step 4: Inspect raw DB row directly -> zero personal data persisted
    raw_row = SalixStore.Repo.get!(SalixStore.HomeWidgets.Row, widget_id)
    assert is_nil(raw_row.ui_ref)
    refute Jason.encode!(raw_row.ui_payload) =~ "HTTP Member A Private Deal"
    refute Jason.encode!(raw_row.ui_payload) =~ "http-secret"
    assert raw_row.ui_payload == seeded["ui_payload"]
    assert raw_row.state_json["needsYou"] in [nil, 0]
    assert raw_row.state_json["sessionCount"] in [nil, 0]
  end

  test "widgets.reordered event projects viewer's zh-CN Monoid sessions instead of falling back to empty DB seed template" do
    tenant_id = SalixStore.Ids.new_tenant_id()
    group_id = SalixStore.Ids.new_group_id(tenant_id)
    ws = %{"id" => "wsp1_reorder_monoid_#{SystemsRuntime.Proc.unique_integer([:positive])}", "default_group_id" => group_id}
    dev_id = "dev_reorder_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    assert {:ok, _} = SalixStore.StillfailStations.register(tenant_id, group_id, dev_id)

    assert {:ok, %{station: st}} =
             SalixStore.StillfailStations.claim_workspace(tenant_id, group_id, dev_id, "ws_reord")

    assert {:ok, _} =
             SalixStore.StationTaskIndex.apply_page(st, dev_id, %{
               "epoch" => "ep-1",
               "reset" => true,
               "since" => 0,
               "through" => 1,
               "rows" => [
                 %{
                   "rev" => 1,
                   "thread" => "t-zh-reorder",
                   "task" => "Reorder Task",
                   "title" => "确认灰度发布窗口",
                   "status" => "in_progress",
                   "created_by" => "lin@example.com",
                   "waits_for" => ["lin@example.com"],
                   "attention" => "need",
                   "created_at" => 1_700_000_001_000,
                   "last_activity_at" => 1_700_000_500_000
                 }
               ]
             })

    assert {:ok, [seeded]} = Comma.HomeOnboarding.seed_monoid_if_connected(ws)
    user = %{"id" => "usr_lin", "email" => "lin@example.com"}

    reorder_event = %{
      "type" => "widgets.reordered",
      "widgets" => [seeded]
    }

    project_opts =
      HomeLayoutEndpoints.monoid_event_project_opts(reorder_event,
        locale: "zh-CN",
        user: user,
        group_id: group_id,
        stations: [%{"id" => dev_id, "connected" => true, "workspace" => %{"name" => "Acme Lab"}}]
      )

    projected =
      Comma.HomeOnboarding.refresh_ephemeral_layout(reorder_event, nil, project_opts)

    [monoid_widget] = projected["widgets"]
    assert Jason.encode!(monoid_widget["ui_payload"]) =~ "确认灰度发布窗口"
    assert monoid_widget["state_json"]["needsYou"] == 1
    refute Jason.encode!(monoid_widget["ui_payload"]) =~ "No active sessions"
  end
end
