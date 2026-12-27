defmodule SalixStore.HomeSpacesAndWidgetsTest do
  use ExUnit.Case, async: false

  alias SalixStore.{HomeEvents, HomeSpaces, HomeWidgets, Repo}

  defp unique_ws do
    "grp1_home_test_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))
  end

  test "concurrent default HomeSpace bootstrap is idempotent and creates exactly one default" do
    ws = unique_ws()

    results =
      1..8
      |> Task.async_stream(fn _ -> HomeSpaces.list(ws) end, max_concurrency: 8)
      |> Enum.map(fn {:ok, res} -> res end)

    assert Enum.all?(results, fn
             {:ok, [space]} -> space["is_default"] == true and space["workspace_id"] == ws
             _ -> false
           end)

    default_ids =
      results
      |> Enum.map(fn {:ok, [space]} -> space["id"] end)
      |> Enum.uniq()

    assert length(default_ids) == 1

    # Default bootstrap also seeds exactly one native `meetings` builtin widget
    {:ok, widgets} = HomeWidgets.list(ws)
    assert length(widgets) == 1
    assert hd(widgets)["kind"] == "builtin"
    assert hd(widgets)["builtin_type"] == "meetings"
  end

  test "HomeSpace CRUD, Zan theme validation, reorder, and delete moves widgets to default space" do
    ws = unique_ws()
    {:ok, [default_space]} = HomeSpaces.list(ws)

    # Create a space with valid Zan coordinate theme ([0, 1])
    theme = %{
      "mode" => "dark",
      "points" => [%{"x" => 0.25, "y" => 0.5}, %{"x" => 0.6, "y" => 0.4}],
      "intensity" => 0.65,
      "grain" => 0.2
    }

    {:ok, work} =
      HomeSpaces.create(ws, %{"name" => "Work", "icon" => "briefcase", "theme" => theme})

    assert work["name"] == "Work"
    assert work["theme"] == theme
    assert work["revision"] > default_space["revision"]

    # Reject negative theme coordinates (strict [0, 1] contract)
    assert {:error, {:invalid_field, "theme.points", _}} =
             HomeSpaces.create(ws, %{
               "name" => "NegPoint",
               "theme" => %{
                 "mode" => "dark",
                 "points" => [%{"x" => -0.5, "y" => 0.4}],
                 "intensity" => 0.5,
                 "grain" => 0.1
               }
             })

    # Reject invalid theme (> 3 points)
    assert {:error, {:invalid_field, "theme.points", _}} =
             HomeSpaces.create(ws, %{
               "name" => "Bad",
               "theme" => %{
                 "mode" => "light",
                 "points" => [
                   %{"x" => 0, "y" => 0},
                   %{"x" => 0.1, "y" => 0.1},
                   %{"x" => 0.2, "y" => 0.2},
                   %{"x" => 0.3, "y" => 0.3}
                 ],
                 "intensity" => 0.5,
                 "grain" => 0.1
               }
             })

    # Optimistic concurrency on update
    {:ok, renamed} =
      HomeSpaces.update(ws, work["id"], %{
        "name" => "Focus",
        "expected_revision" => work["revision"]
      })

    assert renamed["name"] == "Focus"
    assert renamed["revision"] > work["revision"]

    assert {:error, :conflict} =
             HomeSpaces.update(ws, work["id"], %{
               "name" => "Stale",
               "expected_revision" => work["revision"]
             })

    # Reorder spaces
    {:ok, reordered} = HomeSpaces.reorder(ws, [work["id"], default_space["id"]])
    assert Enum.map(reordered, & &1["id"]) == [work["id"], default_space["id"]]

    # Cannot delete default space
    assert {:error, :cannot_delete_default_space} = HomeSpaces.delete(ws, default_space["id"])

    # Pin a widget in Work, then delete Work -> widget moves to default space (spec §4.3)
    {:ok, w1} =
      HomeWidgets.create(ws, %{
        "space_id" => work["id"],
        "kind" => "custom_ui",
        "title" => "Focus Card"
      })

    {:ok, del_res} = HomeSpaces.delete(ws, work["id"])
    assert del_res["moved_to_space_id"] == default_space["id"]
    assert del_res["moved_widget_ids"] == [w1["id"]]

    {:ok, moved} = HomeWidgets.get(ws, w1["id"])
    assert moved["space_id"] == default_space["id"]

    # Client-supplied id is idempotent on create and restores archived Space/Widget (Undo)
    {:ok, custom_sp} =
      HomeSpaces.create(ws, %{"id" => "client-sp-uuid-1", "name" => "ClientSpace"})

    {:ok, same_sp} =
      HomeSpaces.create(ws, %{"id" => "client-sp-uuid-1", "name" => "ClientSpace"})

    assert custom_sp["id"] == "client-sp-uuid-1"
    assert same_sp["id"] == "client-sp-uuid-1"
    assert same_sp["revision"] == custom_sp["revision"]

    {:ok, _} = HomeSpaces.delete(ws, "client-sp-uuid-1")

    {:ok, restored_sp} =
      HomeSpaces.create(ws, %{"id" => "client-sp-uuid-1", "name" => "ClientSpace"})

    assert restored_sp["id"] == "client-sp-uuid-1"
    assert restored_sp["revision"] > custom_sp["revision"]

    # Removing a builtin widget records its builtin_type in dismissed_builtin_types
    {:ok, b1} =
      HomeWidgets.create(ws, %{
        "id" => "client-wg-uuid-1",
        "kind" => "builtin",
        "builtin_type" => "connect_apps"
      })

    :ok = HomeWidgets.delete(ws, b1["id"])
    {:ok, layout_after_del} = HomeWidgets.get_layout(ws)
    assert "connect_apps" in layout_after_del["dismissed_builtin_types"]

    # Re-POSTing with same id restores the widget and clears dismissed_builtin_types
    {:ok, restored_b1} =
      HomeWidgets.create(ws, %{
        "id" => "client-wg-uuid-1",
        "kind" => "builtin",
        "builtin_type" => "connect_apps"
      })

    assert restored_b1["id"] == "client-wg-uuid-1"
    {:ok, layout_after_undo} = HomeWidgets.get_layout(ws)
    refute "connect_apps" in layout_after_undo["dismissed_builtin_types"]
  end

  test "widget records survive view_rev updates, reorder works atomically, and loop/schedule refresh works in place" do
    ws = unique_ws()
    :ok = HomeEvents.subscribe(ws)

    {:ok, [default_space]} = HomeSpaces.list(ws)
    {:ok, space2} = HomeSpaces.create(ws, %{"name" => "Second"})

    ui_v1 = "11111111-1111-4111-8111-111111111111"
    ui_v2 = "22222222-2222-4222-8222-222222222222"
    ui_sched_v1 = "33333333-3333-4333-8333-333333333333"
    ui_sched_v2 = "44444444-4444-4444-8444-444444444444"

    valid_payload = fn title ->
      %{
        "view" => %{
          "type" => "surface",
          "title" => title,
          "children" => [%{"type" => "text", "text" => title}]
        }
      }
    end

    {:ok, w1} =
      HomeWidgets.create(ws, %{
        "space_id" => default_space["id"],
        "kind" => "loop_ui",
        "size" => "large",
        "title" => "Daily Digest",
        "ui_ref" => ui_v1,
        "ui_payload" => valid_payload.("Daily Digest"),
        "loop_id" => "loop_abc"
      })

    # Legacy "sm" normalizes to "regular"
    {:ok, w2} =
      HomeWidgets.create(ws, %{
        "space_id" => default_space["id"],
        "kind" => "schedule_ui",
        "size" => "sm",
        "title" => "Morning Weather",
        "ui_ref" => ui_sched_v1,
        "schedule_id" => "sched_xyz"
      })

    assert w2["size"] == "regular"

    # Save persistent user interaction records keyed by widget_id
    {:ok, %{records: recs}} =
      HomeWidgets.upsert_records(ws, w1["id"], %{"q1" => "done", "score" => 42}, "usr_1")

    assert length(recs) == 2

    # Atomic reorder across spaces + size + col does NOT bump view_rev
    {:ok, reordered} =
      HomeWidgets.reorder(ws, [
        %{"id" => w1["id"], "space_id" => space2["id"], "sort_order" => 0, "size" => "large"},
        %{
          "id" => w2["id"],
          "space_id" => space2["id"],
          "sort_order" => 1,
          "col" => 1,
          "size" => "regular"
        }
      ])

    assert length(reordered) == 2
    w1_after_reorder = Enum.find(reordered, &(&1["id"] == w1["id"]))
    assert w1_after_reorder["space_id"] == space2["id"]
    assert w1_after_reorder["size"] == "large"
    assert w1_after_reorder["view_rev"] == 1

    # Stale base_view_rev returns conflict with latest
    assert {:error, {:conflict, latest}} =
             HomeWidgets.update(ws, w1["id"], %{"ui_ref" => ui_v2, "base_view_rev" => 99})

    assert latest["id"] == w1["id"]

    # Loop run refreshes ui_ref in place -> bumps view_rev, preserves persistent records in DB & SSE!
    {:ok, 1} =
      HomeWidgets.refresh_by_source(
        ws,
        %{loop_id: "loop_abc"},
        ui_v2,
        valid_payload.("Daily Digest v2"),
        "Daily Digest v2"
      )

    assert_received {:home_layout_changed,
                     %{
                       "type" => "widget.ui_refreshed",
                       "widget" => %{"id" => refreshed_id, "records" => broadcast_records}
                     }}

    assert refreshed_id == w1["id"]
    assert length(broadcast_records) == 2
    assert Enum.any?(broadcast_records, &(&1["key"] == "q1" and &1["value"] == "done"))

    {:ok, refreshed} = HomeWidgets.get(ws, w1["id"])
    assert refreshed["ui_ref"] == ui_v2
    assert refreshed["view_rev"] == 2
    assert refreshed["title"] == "Daily Digest v2"
    assert length(refreshed["records"]) == 2
    assert Enum.any?(refreshed["records"], &(&1["key"] == "q1" and &1["value"] == "done"))

    # Schedule run refreshes bound schedule widget
    {:ok, 1} =
      HomeWidgets.refresh_by_source(ws, %{schedule_id: "sched_xyz"}, ui_sched_v2, nil, nil)

    {:ok, sched_refreshed} = HomeWidgets.get(ws, w2["id"])
    assert sched_refreshed["ui_ref"] == ui_sched_v2
    assert sched_refreshed["view_rev"] == 2

    # Archiving phase via PATCH keeps widget in layout but hides it from HomeWidgets.list
    {:ok, archived_phase} = HomeWidgets.update(ws, w2["id"], %{"phase" => "archived"})
    assert archived_phase["phase"] == "archived"
    {:ok, listed_active} = HomeWidgets.list(ws)
    refute Enum.any?(listed_active, &(&1["id"] == w2["id"]))

    # Full layout read returns spaces, widgets (including default meetings & archived phase), and records in one call
    {:ok, layout} = HomeWidgets.get_layout(ws)
    assert length(layout["spaces"]) == 2
    assert length(layout["widgets"]) == 3
    assert Enum.find(layout["widgets"], &(&1["id"] == w1["id"]))["records"] |> length() == 2
  end

  test "refresh_by_source strictly matches loop_id/schedule_id and never overwrites unrelated cards in the same chat" do
    ws = unique_ws()

    {:ok, loop_a} =
      HomeWidgets.create(ws, %{
        "kind" => "loop_ui",
        "title" => "Loop A",
        "loop_id" => "loop_a",
        "placement_owner" => "agent",
        "source_conversation_id" => "cnv1_router_shared"
      })

    {:ok, loop_b} =
      HomeWidgets.create(ws, %{
        "kind" => "loop_ui",
        "title" => "Loop B",
        "loop_id" => "loop_b",
        "placement_owner" => "agent",
        "source_conversation_id" => "cnv1_router_shared"
      })

    ui_weather = "55555555-5555-4555-8555-555555555555"
    ui_b_v2 = "66666666-6666-4666-8666-666666666666"

    valid_b = %{
      "view" => %{
        "type" => "surface",
        "title" => "B result",
        "children" => [%{"type" => "text", "text" => "b"}]
      }
    }

    # Unrelated card in the same Router chat leaves pinned Loop widgets untouched
    assert {:ok, 0} =
             HomeWidgets.refresh_by_source(
               ws,
               %{loop_id: nil, schedule_id: nil},
               ui_weather,
               valid_b,
               "Tokyo weather"
             )

    {:ok, a_after_unrelated} = HomeWidgets.get(ws, loop_a["id"])
    assert a_after_unrelated["title"] == "Loop A"

    # Loop B's refresh only updates Loop B and never rebinds or overwrites Loop A
    assert {:ok, 1} =
             HomeWidgets.refresh_by_source(
               ws,
               %{loop_id: "loop_b", schedule_id: nil},
               ui_b_v2,
               valid_b,
               "B result"
             )

    {:ok, a_after_b} = HomeWidgets.get(ws, loop_a["id"])
    {:ok, b_after_b} = HomeWidgets.get(ws, loop_b["id"])
    assert a_after_b["loop_id"] == "loop_a"
    assert a_after_b["title"] == "Loop A"
    assert b_after_b["ui_ref"] == ui_b_v2
    assert b_after_b["title"] == "B result"
  end

  test "security: rejects non-UUID ui_ref, raw html/script ui_payload, and never reads cross-tenant S3 blobs" do
    ws = unique_ws()

    # Non-UUID ui_ref rejected on create & update
    assert {:error, {:invalid_field, "ui_ref", _}} =
             HomeWidgets.create(ws, %{"kind" => "custom_ui", "ui_ref" => "../../etc/passwd"})

    # Raw map without declarative view rejected
    assert {:error, {:invalid_field, "ui_payload.view", _}} =
             HomeWidgets.create(ws, %{
               "kind" => "custom_ui",
               "ui_payload" => %{"arbitrary" => "data"}
             })

    # Raw html/script rejected
    assert {:error, {:invalid_field, "ui_payload", _}} =
             HomeWidgets.create(ws, %{
               "kind" => "custom_ui",
               "ui_payload" => %{"html" => "<script>alert(1)</script>"}
             })

    # Even with a valid UUID ui_ref, backend never fetches global S3 blob into ui_payload
    foreign_uuid = "77777777-7777-4777-8777-777777777777"

    {:ok, w} =
      HomeWidgets.create(ws, %{
        "kind" => "custom_ui",
        "title" => "Ref Only",
        "ui_ref" => foreign_uuid
      })

    assert w["ui_ref"] == foreign_uuid
    assert w["ui_payload"] == nil

    # Update also enforces ui_payload validation
    assert {:error, {:invalid_field, "ui_payload", _}} =
             HomeWidgets.update(ws, w["id"], %{"ui_payload" => %{"script" => "evil()"}})
  end

  test "enforces per-turn 3-widget hard cap for agent-created widgets on the same source_message_id" do
    ws = unique_ws()
    msg_id = "msg_turn_cap_1"

    for i <- 1..3 do
      assert {:ok, _} =
               HomeWidgets.create(ws, %{
                 "kind" => "custom_ui",
                 "title" => "Card #{i}",
                 "placement_owner" => "agent",
                 "source_message_id" => msg_id
               })
    end

    assert {:error, :per_turn_widget_limit_reached} =
             HomeWidgets.create(ws, %{
               "kind" => "custom_ui",
               "title" => "Card 4",
               "placement_owner" => "agent",
               "source_message_id" => msg_id
             })
  end

  test "workspace home_revision is strictly monotonic across high-rev widgets and subsequent space updates" do
    ws = unique_ws()
    {:ok, [def_sp]} = HomeSpaces.list(ws)
    {:ok, w} = HomeWidgets.create(ws, %{"kind" => "custom_ui", "title" => "Busy Widget"})

    for i <- 1..5 do
      {:ok, _} = HomeWidgets.upsert_records(ws, w["id"], %{"k" => i}, "usr_1")
    end

    {:ok, layout1} = HomeWidgets.get_layout(ws)
    {:ok, updated_sp} = HomeSpaces.update(ws, def_sp["id"], %{"name" => "My Home"})
    {:ok, layout2} = HomeWidgets.get_layout(ws)

    assert updated_sp["revision"] > layout1["revision"]
    assert layout2["revision"] == updated_sp["revision"]
  end

  test "saving the same 200 records twice succeeds (quota counts only net new keys)" do
    ws = unique_ws()
    {:ok, w} = HomeWidgets.create(ws, %{"kind" => "custom_ui", "title" => "Form"})
    entries = Map.new(1..200, &{"k#{&1}", &1})

    assert {:ok, _} = HomeWidgets.upsert_records(ws, w["id"], entries, "usr_1")
    assert {:ok, _} = HomeWidgets.upsert_records(ws, w["id"], entries, "usr_1")
  end

  test "layout revision is monotonic and never drops when deleting the highest-revision widget" do
    ws = unique_ws()
    {:ok, w} = HomeWidgets.create(ws, %{"kind" => "custom_ui", "title" => "Form"})

    for i <- 1..10 do
      {:ok, _} = HomeWidgets.upsert_records(ws, w["id"], %{"k" => i}, "usr_1")
    end

    {:ok, before} = HomeWidgets.get_layout(ws)
    :ok = HomeWidgets.delete(ws, w["id"])
    {:ok, later} = HomeWidgets.get_layout(ws)
    assert later["revision"] >= before["revision"]
  end

  test "SQL EXPLAIN confirms indexed scans for home_spaces and home_widgets queries" do
    ws = unique_ws()
    {:ok, [sp]} = HomeSpaces.list(ws)

    {:ok, _w} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "loop_id" => "loop_idx"
      })

    # Disable seqscan in a rolled-back transaction to verify Postgres can plan via our indexes
    Repo.transaction(fn ->
      Repo.query!("SET LOCAL enable_seqscan = off")

      %{rows: space_plan} =
        Repo.query!(
          "EXPLAIN SELECT id FROM home_spaces WHERE workspace_id = $1 AND archived_at IS NULL ORDER BY sort_order, created_at LIMIT 24",
          [ws]
        )

      assert Enum.any?(space_plan, fn [line] ->
               String.contains?(line, "home_spaces_workspace_active_order_idx")
             end)

      %{rows: widget_plan} =
        Repo.query!(
          "EXPLAIN SELECT id FROM home_widgets WHERE workspace_id = $1 AND archived_at IS NULL ORDER BY sort_order, col, created_at LIMIT 100",
          [ws]
        )

      assert Enum.any?(widget_plan, fn [line] ->
               String.contains?(line, "home_widgets_workspace_active_order_idx")
             end)

      %{rows: loop_plan} =
        Repo.query!(
          "EXPLAIN SELECT id FROM home_widgets WHERE workspace_id = $1 AND loop_id = $2 AND archived_at IS NULL",
          [ws, "loop_idx"]
        )

      assert Enum.any?(loop_plan, fn [line] ->
               String.contains?(line, "home_widgets_loop_active_idx")
             end)

      Repo.rollback(:done)
    end)
  end

  test "home_ui_views resolves tenant-scoped ui_payload on pin/update, blocks cross-tenant oracle, and never leaves stale v1 payload" do
    ws_a = unique_ws()
    ws_b = unique_ws()
    ui_v1 = "55555555-5555-4555-8555-555555555551"
    ui_v2 = "55555555-5555-4555-8555-555555555552"
    ui_unknown = "55555555-5555-4555-8555-555555555553"

    payload_v1 = %{
      "version" => 4,
      "view" => %{
        "type" => "surface",
        "title" => "Tokyo Weather v1",
        "children" => [%{"type" => "text", "role" => "body", "text" => "18C Sunny"}]
      },
      "state" => %{"unit" => "C"}
    }

    payload_v2 = %{
      "version" => 4,
      "view" => %{
        "type" => "surface",
        "title" => "Tokyo Weather v2",
        "children" => [%{"type" => "text", "role" => "body", "text" => "21C Clear"}]
      },
      "state" => %{"unit" => "C"}
    }

    assert :ok = HomeWidgets.register_ui_view(ws_a, ui_v1, payload_v1)
    assert :ok = HomeWidgets.register_ui_view(ws_a, ui_v2, payload_v2)

    # Same-workspace agent pin resolves ui_payload and auto-extracts title
    {:ok, pinned} =
      HomeWidgets.create(ws_a, %{
        "kind" => "custom_ui",
        "placement_owner" => "agent",
        "ui_ref" => ui_v1
      })

    assert pinned["ui_ref"] == ui_v1
    assert pinned["ui_payload"] == payload_v1
    assert pinned["title"] == "Tokyo Weather v1"

    # Cross-workspace agent pin with ws_a's ui_ref is rejected (zero cross-tenant read)
    assert {:error, {:invalid_field, "ui_ref", "unknown ui_ref in workspace"}} =
             HomeWidgets.create(ws_b, %{
               "kind" => "custom_ui",
               "placement_owner" => "agent",
               "ui_ref" => ui_v1
             })

    # Cross-workspace user pin (e.g. AddToHome fallback) never sees ws_a's payload
    {:ok, user_b_widget} =
      HomeWidgets.create(ws_b, %{
        "kind" => "custom_ui",
        "placement_owner" => "user",
        "ui_ref" => ui_v1,
        "state_json" => %{"part" => %{"ui_ref" => ui_v1}}
      })

    assert user_b_widget["ui_payload"] == nil

    # Same-workspace update(ui_ref: ui_v2) replaces ui_payload with v2 and bumps view_rev
    {:ok, updated} =
      HomeWidgets.update(ws_a, pinned["id"], %{
        "ui_ref" => ui_v2,
        "require_known_ui_ref" => true
      })

    assert updated["ui_ref"] == ui_v2
    assert updated["ui_payload"] == payload_v2
    assert updated["view_rev"] == 2

    # Agent update with unknown ui_ref is rejected
    assert {:error, {:invalid_field, "ui_ref", "unknown ui_ref in workspace"}} =
             HomeWidgets.update(ws_a, pinned["id"], %{
               "ui_ref" => ui_unknown,
               "require_known_ui_ref" => true
             })

    # Client update advancing ui_ref to an unregistered ref clears stale v2 ui_payload to nil
    {:ok, cleared} =
      HomeWidgets.update(ws_a, pinned["id"], %{
        "ui_ref" => ui_unknown,
        "state_json" => %{"part" => %{"ui_ref" => ui_unknown}}
      })

    assert cleared["ui_ref"] == ui_unknown
    assert cleared["ui_payload"] == nil
  end

  test "upsert_records nil deletes key and create undo merges preserved state_json and records" do
    ws = unique_ws()
    client_id = "hwg_undo_merge_1"

    {:ok, w} =
      HomeWidgets.create(ws, %{
        "id" => client_id,
        "kind" => "custom_ui",
        "title" => "Checklist",
        "state_json" => %{"initial" => "keep", "drop_me" => "old"}
      })

    {:ok, %{widget: w1, records: recs1}} =
      HomeWidgets.upsert_records(ws, w["id"], %{"item_1" => true, "drop_me" => "val"}, "usr_1")

    assert Enum.any?(recs1, &(&1["key"] == "item_1"))
    assert Enum.any?(recs1, &(&1["key"] == "drop_me"))
    assert w1["state_json"]["drop_me"] == "val"

    # Writing nil deletes the key from home_widget_records and state_json
    {:ok, %{widget: w2, records: recs2}} =
      HomeWidgets.upsert_records(ws, w["id"], %{"drop_me" => nil}, "usr_1")

    refute Enum.any?(recs2, &(&1["key"] == "drop_me"))
    assert Enum.any?(recs2, &(&1["key"] == "item_1" and &1["value"] == true))
    refute Map.has_key?(w2["state_json"], "drop_me")
    assert w2["state_json"]["initial"] == "keep"

    # Soft-delete then Undo restore via create with same id preserves state_json and records
    assert :ok = HomeWidgets.delete(ws, w["id"])

    {:ok, restored} =
      HomeWidgets.create(ws, %{
        "id" => client_id,
        "kind" => "custom_ui",
        "title" => "Checklist",
        "state_json" => %{"restored_flag" => true}
      })

    assert restored["id"] == client_id
    assert restored["state_json"]["initial"] == "keep"
    assert restored["state_json"]["restored_flag"] == true
    assert Enum.any?(restored["records"], &(&1["key"] == "item_1" and &1["value"] == true))
  end
end
