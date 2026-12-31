defmodule CommaWeb.HomeMonoidObserverTest do
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb", "Elixir.Comma"]

  alias Comma.HomeOnboarding
  alias CommaWeb.{HomeMonoidObserver, HomeWidgetRefresh}
  alias SalixStore.{HomeEvents, HomeWidgets, Ids, StillfailStations}

  @global_env_keys [
    {:comma_core, :home_monoid_stations_fetcher},
    {:comma_core, :home_monoid_owner_emails_fetcher},
    {:comma_core, :home_monoid_personal_stations_fetcher},
    {:comma_web, :home_monoid_raw_stations_fetcher},
    {:salix_env, :device_connect_observers},
    {:salix_env, :device_disconnect_observers},
    {:salix_store, :stillfail_removal_observers},
    {:salix_store, :stillfail_link_observers},
    {:salix_web, :stillfail_task_index_observers}
  ]

  setup do
    saved_envs =
      Enum.map(@global_env_keys, fn {app, key} ->
        {app, key, SystemsRuntime.fetch_env(app, key)}
      end)

    on_exit(fn ->
      Enum.each(saved_envs, fn
        {app, key, {:ok, val}} -> SystemsRuntime.put_env(app, key, val)
        {app, key, :error} -> SystemsRuntime.delete_env(app, key)
      end)
    end)

    if SystemsRuntime.Proc.whereis(HomeWidgetRefresh) == nil do
      start_supervised!(HomeWidgetRefresh)
    end

    if SystemsRuntime.Proc.whereis(HomeMonoidObserver) == nil do
      start_supervised!(HomeMonoidObserver)
    end

    HomeMonoidObserver.clear_debounce()

    tenant_id = Ids.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)

    workspace = %{
      "id" => "ws_obs_#{SystemsRuntime.Proc.unique_integer([:positive])}",
      "default_group_id" => group_id,
      "router_agent_id" => "agt_router_#{group_id}"
    }

    %{tenant_id: tenant_id, group_id: group_id, workspace: workspace}
  end

  test "device_connected reconciles against live StillfailStations claim, sanitizes public monoid_stations, and marks unavailable on error",
       %{tenant_id: tenant_id, group_id: group_id} do
    :ok = HomeEvents.subscribe(group_id)

    # Non-stillfail device is a no-op
    assert :ok =
             HomeMonoidObserver.device_connected(%{
               "group_id" => group_id,
               "device_kind" => "desktop"
             })

    settle()
    assert :not_found = HomeWidgets.get_active_by_seed_key(group_id, "app:monoid")

    # Late async connect when DB has NO claimed workspace does not seed/resurrect a card
    assert :ok =
             HomeMonoidObserver.device_connected(%{
               "group_id" => group_id,
               "device_kind" => "stillfail",
               "stillfail_workspace" => "ws_stale"
             })

    settle()
    assert :not_found = HomeWidgets.get_active_by_seed_key(group_id, "app:monoid")

    # With a real claimed station in DB, device_connected seeds app:monoid
    dev_id = "dev_obs_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    assert {:ok, _} = StillfailStations.register(tenant_id, group_id, dev_id)
    assert {:ok, _} = StillfailStations.claim_workspace(tenant_id, group_id, dev_id, "ws_acme")

    assert :ok =
             HomeMonoidObserver.device_connected(%{
               "group_id" => group_id,
               "device_kind" => "stillfail",
               "stillfail_workspace" => "ws_acme"
             })

    settle()
    assert {:ok, widget} = HomeWidgets.get_active_by_seed_key(group_id, "app:monoid")
    assert widget["seed_key"] == "app:monoid"
    assert_received {:home_layout_changed, %{"type" => "widget.created", "widget_id" => widget_id}}
    assert widget_id == widget["id"]

    # Inject a non-empty station containing private owner_email + workspace_id -> broadcast keeps workspace_id and strips owner_email
    SystemsRuntime.put_env(:comma_web, :home_monoid_raw_stations_fetcher, fn ^group_id ->
      {:ok,
       [
         %{
           "id" => dev_id,
           "name" => "Mac Studio",
           "connected" => true,
           "workspace_id" => "ws_acme",
           "owner_email" => "secret@example.com",
           "workspace" => %{
             "id" => "ws_acme",
             "name" => "Acme Lab",
             "station_count" => 2,
             "owner_email" => "nested-secret@example.com"
           }
         }
       ]}
    end)

    assert :ok =
             HomeMonoidObserver.device_connected(%{
               "group_id" => group_id,
               "device_kind" => "stillfail",
               "device_id" => dev_id,
               "stillfail_workspace" => "ws_acme"
             })

    settle()

    assert_received {:home_layout_changed,
                     %{
                       "type" => "widget.ui_refreshed",
                       "widget_id" => ^widget_id,
                       "monoid_stations" => [sanitized]
                     }}

    assert sanitized["id"] == dev_id
    assert sanitized["workspace_id"] == "ws_acme"
    assert sanitized["connected"] == true
    assert sanitized["workspace"] == %{"id" => "ws_acme", "name" => "Acme Lab", "station_count" => 2}
    refute Map.has_key?(sanitized, "owner_email")
    refute Map.has_key?(sanitized["workspace"], "owner_email")

    # When station fetch fails, event explicitly flags monoid_stations_unavailable=true so SSE does not retry per subscriber
    SystemsRuntime.put_env(:comma_web, :home_monoid_raw_stations_fetcher, fn ^group_id ->
      {:error, :s3_timeout}
    end)

    assert :ok =
             HomeMonoidObserver.device_disconnected(%{
               "group_id" => group_id,
               "device_kind" => "stillfail",
               "device_id" => dev_id
             })

    settle()

    assert_received {:home_layout_changed,
                     %{
                       "type" => "widget.ui_refreshed",
                       "widget_id" => ^widget_id,
                       "monoid_stations_unavailable" => true
                     } = err_evt}

    refute Map.has_key?(err_evt, "monoid_stations")

    # Verify personal workspace projection under monoid_stations_unavailable makes ZERO owner_emails S3 calls
    owner_calls = :atomics.new(1, [])

    personal_ws = %{
      "id" => "ws_personal_unavail",
      "kind" => "standard",
      "owner_user_id" => "usr_lin",
      "members" => [%{"user_id" => "usr_lin"}]
    }

    base_opts = [
      locale: "en",
      user: %{"id" => "usr_lin", "email" => "lin@example.com"},
      group_id: group_id,
      workspace: personal_ws,
      device_owner_emails_fetcher: fn _gid ->
        :atomics.add_get(owner_calls, 1, 1)
        %{}
      end
    ]

    # Control: when stations are passed without device_owner_emails, the hook IS invoked once
    _control =
      HomeOnboarding.project_widget(
        err_evt["widget"],
        nil,
        Keyword.put(base_opts, :stations, [])
      )

    assert :atomics.get(owner_calls, 1) == 1

    # Real SSE path: HomeLayoutEndpoints.monoid_event_project_opts/2 suppresses owner_emails fetch (0 calls)
    :atomics.put(owner_calls, 1, 0)
    sse_opts = CommaWeb.HomeLayoutEndpoints.monoid_event_project_opts(err_evt, base_opts)
    _projected = HomeOnboarding.project_widget(err_evt["widget"], nil, sse_opts)
    assert :atomics.get(owner_calls, 1) == 0
  end

  test "single-flight refresh serializes per group and runs trailing dirty re-read so an older online read never overrides a newer offline transition",
       %{group_id: group_id} do
    :ok = HomeEvents.subscribe(group_id)

    assert {:ok, [widget]} =
             HomeOnboarding.seed_monoid_if_connected(group_id, monoid_connected?: true)

    widget_id = widget["id"]
    assert_received {:home_layout_changed, %{"type" => "widget.created", "widget_id" => ^widget_id}}

    test_pid = self()
    counter = :atomics.new(1, [])

    SystemsRuntime.put_env(:comma_web, :home_monoid_raw_stations_fetcher, fn ^group_id ->
      call_no = :atomics.add_get(counter, 1, 1)

      if call_no == 1 do
        send(test_pid, {:first_read_started, self()})

        receive do
          :release_first_read -> :ok
        end

        {:ok,
         [
           %{
             "id" => "dev_sf",
             "connected" => true,
             "workspace_id" => "ws_1",
             "workspace" => %{"name" => "Acme"}
           }
         ]}
      else
        {:ok,
         [
           %{
             "id" => "dev_sf",
             "connected" => false,
             "workspace_id" => "ws_1",
             "workspace" => %{"name" => "Acme"}
           }
         ]}
      end
    end)

    # First event starts an in-flight online read and blocks
    assert :ok = HomeMonoidObserver.notify_station_changed(group_id)

    worker_pid =
      receive do
        {:first_read_started, pid} -> pid
      end

    # While first read is in flight, a disconnect arrives -> marks group dirty (does not run concurrently)
    assert :ok =
             HomeMonoidObserver.device_disconnected(%{
               "group_id" => group_id,
               "device_kind" => "stillfail",
               "device_id" => "dev_sf"
             })

    _ = :sys.get_state(HomeMonoidObserver)
    assert :atomics.get(counter, 1) == 1

    # Release first read -> first broadcasts online, then trailing dirty re-read immediately runs and converges to offline
    send(worker_pid, :release_first_read)
    settle()

    assert :atomics.get(counter, 1) == 2

    # Pull both messages unconditionally with the same pattern to prove strict arrival order [online, offline]
    assert_received {:home_layout_changed, ev1}
    assert_received {:home_layout_changed, ev2}
    refute_received {:home_layout_changed, _}

    assert ev1["type"] == "widget.ui_refreshed"
    assert ev1["widget_id"] == widget_id
    assert [%{"connected" => true}] = ev1["monoid_stations"]

    assert ev2["type"] == "widget.ui_refreshed"
    assert ev2["widget_id"] == widget_id
    assert [%{"connected" => false}] = ev2["monoid_stations"]

    # Simulate two independent cluster nodes publishing {:monoid_refresh_signal, group_id}
    :atomics.put(counter, 1, 0)

    :ok =
      Phoenix.PubSub.broadcast(
        SalixStore.Stations.PubSub,
        "comma_home_monoid_refresh",
        {:monoid_refresh_signal, group_id}
      )

    worker_pid2 =
      receive do
        {:first_read_started, pid} -> pid
      end

    :ok =
      Phoenix.PubSub.broadcast(
        SalixStore.Stations.PubSub,
        "comma_home_monoid_refresh",
        {:monoid_refresh_signal, group_id}
      )

    _ = :sys.get_state(HomeMonoidObserver)
    assert :atomics.get(counter, 1) == 1

    send(worker_pid2, :release_first_read)
    settle()

    assert :atomics.get(counter, 1) == 2
    assert_received {:home_layout_changed, sig_ev1}
    assert_received {:home_layout_changed, sig_ev2}
    refute_received {:home_layout_changed, _}

    assert [%{"connected" => true}] = sig_ev1["monoid_stations"]
    assert [%{"connected" => false}] = sig_ev2["monoid_stations"]
  end

  test "device_connected and device_disconnected also refresh all linked borrowing groups across cursor pages",
       %{tenant_id: tenant_id, group_id: owner_group} do
    dev_id = "dev_borrow_rt_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    assert {:ok, _} = StillfailStations.register(tenant_id, owner_group, dev_id)
    assert {:ok, _} = StillfailStations.claim_workspace(tenant_id, owner_group, dev_id, "ws_br")

    borrowing_groups =
      for _ <- 1..5 do
        bg = Ids.new_group_id(tenant_id)
        assert {:ok, _} = StillfailStations.link_shared(tenant_id, bg, owner_group, dev_id, "ws_br")
        bg
      end
      |> Enum.sort()

    settle()

    # Cursor pagination with page_size: 2 returns all 5 borrowing groups in order
    assert StillfailStations.all_linked_groups(tenant_id, owner_group, dev_id, page_size: 2) ==
             borrowing_groups

    # link_shared observer already auto-seeded app:monoid in every borrowing group
    borrow_widgets =
      Enum.map(borrowing_groups, fn bg ->
        assert {:ok, w} = HomeWidgets.get_active_by_seed_key(bg, "app:monoid")
        :ok = HomeEvents.subscribe(bg)
        w["id"]
      end)

    assert :ok =
             HomeMonoidObserver.device_disconnected(%{
               "group_id" => owner_group,
               "device_kind" => "stillfail",
               "device_id" => dev_id
             })

    settle()

    for wid <- borrow_widgets do
      assert_received {:home_layout_changed,
                       %{
                         "type" => "widget.ui_refreshed",
                         "widget_id" => ^wid
                       }}
    end

    assert :ok =
             HomeMonoidObserver.device_connected(%{
               "group_id" => owner_group,
               "device_kind" => "stillfail",
               "device_id" => dev_id,
               "stillfail_workspace" => "ws_br"
             })

    settle()

    for wid <- borrow_widgets do
      assert_received {:home_layout_changed,
                       %{
                         "type" => "widget.ui_refreshed",
                         "widget_id" => ^wid
                       }}
    end
  end

  test "cascaded removal of an owned stillfail station archives untouched app:monoid in borrowing groups",
       %{tenant_id: tenant_id, group_id: owner_group} do
    borrowing_group = Ids.new_group_id(tenant_id)
    dev_id = "dev_cascade_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    assert {:ok, _} = StillfailStations.register(tenant_id, owner_group, dev_id)
    assert {:ok, _} = StillfailStations.claim_workspace(tenant_id, owner_group, dev_id, "ws_c")

    assert {:ok, _} =
             StillfailStations.link_shared(tenant_id, borrowing_group, owner_group, dev_id, "ws_c")

    settle()

    assert {:ok, [_w1]} = HomeOnboarding.seed_monoid_if_connected(owner_group)
    # link_shared observer already auto-seeded app:monoid in borrowing_group
    assert {:ok, _w2} = HomeWidgets.get_active_by_seed_key(borrowing_group, "app:monoid")

    :ok = StillfailStations.remove(dev_id)
    settle()

    assert :not_found = HomeWidgets.get_active_by_seed_key(owner_group, "app:monoid")
    assert :not_found = HomeWidgets.get_active_by_seed_key(borrowing_group, "app:monoid")
  end

  test "stillfail_tasks_changed uses leading + trailing 1000ms debounce so a 500ms trailing change is never dropped",
       %{group_id: group_id} do
    :ok = HomeEvents.subscribe(group_id)
    :ok = Phoenix.PubSub.subscribe(SalixStore.Stations.PubSub, "comma_home_monoid_refresh")

    assert {:ok, [widget]} =
             HomeOnboarding.seed_monoid_if_connected(group_id, monoid_connected?: true)

    widget_id = widget["id"]
    assert_received {:home_layout_changed, %{"type" => "widget.created", "widget_id" => ^widget_id}}

    # 0ms: leading edge fires cluster signal immediately (total = 1)
    assert :ok = HomeMonoidObserver.stillfail_tasks_changed(group_id, now_ms: 10_000)
    settle()

    assert_received {:monoid_refresh_signal, ^group_id}
    refute_received {:monoid_refresh_signal, ^group_id}

    assert_received {:home_layout_changed,
                     %{"type" => "widget.ui_refreshed", "widget_id" => ^widget_id}}

    # 500ms: inside 1000ms window -> deferred (no immediate signal, schedules trailing flush; total still 1)
    assert :ok = HomeMonoidObserver.stillfail_tasks_changed(group_id, now_ms: 10_500)
    settle()
    refute_received {:monoid_refresh_signal, ^group_id}
    refute_received {:home_layout_changed, %{"type" => "widget.ui_refreshed"}}

    # 1000ms: advance virtual clock 500ms (with NO third event) -> trailing flush broadcasts 2nd cluster signal!
    SystemsClock.advance(500)
    settle()

    assert_received {:monoid_refresh_signal, ^group_id}
    refute_received {:monoid_refresh_signal, ^group_id}

    assert_received {:home_layout_changed,
                     %{"type" => "widget.ui_refreshed", "widget_id" => ^widget_id}}

    # Once user/agent edits the widget (view_rev > 1), observer stops pushing ephemeral refreshes
    assert {:ok, _edited} =
             HomeWidgets.update(group_id, widget_id, %{
               "ui_payload" => %{
                 "version" => 5,
                 "summary" => "Custom Monoid view",
                 "view" => %{"type" => "surface", "title" => "Custom", "children" => []},
                 "state" => %{}
               }
             })

    assert_received {:home_layout_changed, %{"type" => "widget.updated"}}

    assert :ok = HomeMonoidObserver.stillfail_tasks_changed(group_id, now_ms: 13_000)
    settle()
    refute_received {:home_layout_changed, %{"type" => "widget.ui_refreshed"}}
  end

  test "HomeWidgetRefresh handles untouched app:monoid via zero-LLM onboarding path and edited app:monoid via #9800 background path",
       %{group_id: group_id, workspace: workspace} do
    assert {:ok, [widget]} =
             HomeOnboarding.seed_monoid_if_connected(group_id, monoid_connected?: true)

    assert {:onboarding, "app:monoid"} = HomeWidgetRefresh.classify_widget(widget)

    assert {:ok, :refreshed, body} =
             HomeWidgetRefresh.refresh(workspace, widget["id"],
               user: %{"id" => "usr_1", "email" => "lin@example.com"},
               locale: "en",
               now_ms: 1_798_692_500_000
             )

    assert body["mode"] == "onboarding"
    assert body["widget"]["seed_key"] == "app:monoid"
    assert body["widget"]["view_rev"] == 1

    # After user edits the card, view_rev > 1 falls back to #9800 background refresh delivery
    assert {:ok, edited} =
             HomeWidgets.update(group_id, widget["id"], %{
               "ui_payload" => %{
                 "version" => 5,
                 "summary" => "Custom Monoid board",
                 "view" => %{"type" => "surface", "title" => "Custom", "children" => []},
                 "state" => %{}
               }
             })

    assert :custom = HomeWidgetRefresh.classify_widget(edited)
    widget_id = widget["id"]

    assert {:ok, :queued, bg_body} =
             HomeWidgetRefresh.refresh(workspace, widget_id,
               user: %{"id" => "usr_1", "email" => "lin@example.com"},
               locale: "en",
               now_ms: 1_798_692_600_000,
               deliver_fn: fn agent_id, payload, opts ->
                 send(self(), {:delivered, agent_id, payload, opts})
                 {:ok, :created}
               end
             )

    assert bg_body["mode"] == "background"
    assert bg_body["widget_id"] == widget_id
    assert_received {:delivered, agent_id, payload, opts}
    assert agent_id == workspace["router_agent_id"]
    assert payload.kind == "schedule"
    assert payload.trusted_origin["target_widget_id"] == widget_id
    assert payload.trusted_origin["home_widget_refresh"] == true
    assert opts[:session_check] == :staging
  end
end
