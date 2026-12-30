defmodule SalixStore.HomeSpacesAndWidgetsTest do
  use ExUnit.Case, async: false

  alias SalixStore.{HomeEvents, HomeSpaces, HomeWidgets, Repo}

  defp unique_ws do
    "grp1_home_test_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))
  end

  defp seed_loop!(ws, loop_id) do
    now = SystemsClock.system_time(:millisecond)
    n = SystemsRuntime.Proc.unique_integer([:positive])

    {:ok, _} =
      SalixStore.Loops.create(%{
        "id" => loop_id,
        "tenant_id" => "ten1_hsw",
        "group_id" => ws,
        "agent_id" => "agt1_hsw_#{n}",
        "session_id" => "ses1_hsw_#{n}",
        "name" => "Loop #{loop_id}",
        "elf_sha256" => String.duplicate("a", 64),
        "elf_path" => "/loops/test.elf",
        "config" => %{},
        "status" => "active",
        "created_at" => now,
        "updated_at" => now
      })

    loop_id
  end

  defp seed_schedule!(ws, sched_id) do
    now = SystemsClock.system_time(:millisecond)
    n = SystemsRuntime.Proc.unique_integer([:positive])
    agent_id = "agt1_hsw_s_#{n}"

    Repo.query!(
      """
      INSERT INTO salix_agents
        (agent_id, tenant_id, group_id, role, config_revision, config_payload, owner_node, owner_epoch, root_revision)
      VALUES ($1, $2, $3, 'router', 1, ''::bytea, 'owner', 1, 1)
      ON CONFLICT (agent_id) DO NOTHING
      """,
      [agent_id, "ten1_hsw", ws]
    )

    {:ok, _} =
      SalixStore.Schedules.create(
        %{
          "id" => sched_id,
          "receiver" => "agent",
          "agent_id" => agent_id,
          "session_id" => "ses1_hsw_s_#{n}",
          "prompt" => "test schedule",
          "interval_minutes" => 30,
          "status" => "active",
          "created_at" => now,
          "updated_at" => now
        },
        now + 60_000
      )

    sched_id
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

    # Default bootstrap also seeds exactly one native `meetings` builtin widget (size: "large")
    {:ok, widgets} = HomeWidgets.list(ws)
    assert length(widgets) == 1
    assert hd(widgets)["kind"] == "builtin"
    assert hd(widgets)["builtin_type"] == "meetings"
    assert hd(widgets)["seed_key"] == "builtin:meetings"
    assert hd(widgets)["size"] == "large"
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

    # Client-supplied id (hsp_<uuid> / hwg_<uuid>) is idempotent on create and restores archived Space/Widget (Undo)
    client_sp_id = "hsp_11111111-1111-4111-8111-111111111111"
    client_wg_id = "hwg_11111111-1111-4111-8111-111111111111"

    assert {:error, {:invalid_field, "id", _}} =
             HomeSpaces.create(ws, %{"id" => "bad-space-id", "name" => "Bad"})

    assert {:error, {:invalid_field, "id", _}} =
             HomeWidgets.create(ws, %{"id" => "bad-widget-id", "kind" => "custom_ui"})

    # Theme mode supports "auto" and nil (normalized to "auto")
    {:ok, auto_sp} =
      HomeSpaces.create(ws, %{
        "id" => client_sp_id,
        "name" => "ClientSpace",
        "theme" => %{"mode" => nil, "points" => [], "intensity" => 0.0, "grain" => 0.0}
      })

    assert auto_sp["theme"]["mode"] == "auto"

    {:ok, same_sp} =
      HomeSpaces.create(ws, %{"id" => client_sp_id, "name" => "ClientSpace"})

    assert auto_sp["id"] == client_sp_id
    assert same_sp["id"] == client_sp_id
    assert same_sp["revision"] == auto_sp["revision"]

    {:ok, _} = HomeSpaces.delete(ws, client_sp_id)

    {:ok, restored_sp} =
      HomeSpaces.create(ws, %{"id" => client_sp_id, "name" => "ClientSpace"})

    assert restored_sp["id"] == client_sp_id
    assert restored_sp["revision"] > auto_sp["revision"]

    # Removing a builtin widget records its builtin_type in dismissed_builtin_types
    {:ok, b1} =
      HomeWidgets.create(ws, %{
        "id" => client_wg_id,
        "kind" => "builtin",
        "builtin_type" => "connect_apps"
      })

    :ok = HomeWidgets.delete(ws, b1["id"])
    {:ok, layout_after_del} = HomeWidgets.get_layout(ws)
    assert "connect_apps" in layout_after_del["dismissed_builtin_types"]

    # Re-POSTing with same id restores the widget and clears dismissed_builtin_types
    {:ok, restored_b1} =
      HomeWidgets.create(ws, %{
        "id" => client_wg_id,
        "kind" => "builtin",
        "builtin_type" => "connect_apps"
      })

    assert restored_b1["id"] == client_wg_id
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

    seed_loop!(ws, "loop_abc")
    seed_schedule!(ws, "sched_xyz")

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

    assert w2["size"] == "small"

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

    # PATCH phase="archived" is forbidden; archiving must go through delete/delete_with_meta
    assert {:error, {:invalid_field, "phase", _}} =
             HomeWidgets.update(ws, w2["id"], %{"phase" => "archived"})

    # Full layout read returns spaces, widgets (including default meetings), and records in one call
    {:ok, layout} = HomeWidgets.get_layout(ws)
    assert length(layout["spaces"]) == 2
    assert length(layout["widgets"]) == 3
    w1_in_layout = Enum.find(layout["widgets"], &(&1["id"] == w1["id"]))
    assert length(w1_in_layout["records"]) == 2

    # Unmatched loop_id yields nil source_loop_task_id; bound agent_loops row yields its task_conversation_id
    assert w1_in_layout["source_loop_task_id"] == nil

    now = SystemsClock.system_time(:millisecond)

    bound_loop_id =
      "loop_bound_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

    assert {:ok, bound_loop} =
             SalixStore.Loops.create(%{
               "id" => bound_loop_id,
               "tenant_id" => "ten1_test",
               "group_id" => ws,
               "agent_id" => "agt1_home_test",
               "session_id" => "ses1_home_test",
               "name" => "Bound Loop",
               "task_conversation_id" => "cnv1_loop_task_1",
               "trigger" => %{"every_seconds" => 3600},
               "status" => "active",
               "incarnation" => 1,
               "created_at" => now,
               "updated_at" => now
             })

    {:ok, bound_widget} =
      HomeWidgets.create(ws, %{
        "space_id" => default_space["id"],
        "kind" => "custom_ui",
        "title" => "Loop Bound Card",
        "loop_id" => bound_loop["id"]
      })

    assert bound_widget["source_loop_task_id"] == "cnv1_loop_task_1"
    {:ok, layout_with_loop} = HomeWidgets.get_layout(ws)
    bound_in_layout = Enum.find(layout_with_loop["widgets"], &(&1["id"] == bound_widget["id"]))
    assert bound_in_layout["source_loop_task_id"] == "cnv1_loop_task_1"
  end

  test "refresh_by_source strictly matches loop_id/schedule_id and never overwrites unrelated cards in the same chat" do
    ws = unique_ws()
    seed_loop!(ws, "loop_a")
    seed_loop!(ws, "loop_b")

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

  test "a null record clears its key, which is free for another" do
    ws = unique_ws()
    {:ok, w} = HomeWidgets.create(ws, %{"kind" => "custom_ui", "title" => "Checklist"})

    {:ok, _} = HomeWidgets.upsert_records(ws, w["id"], %{"date" => "2026-12-24", "ok" => true})

    assert {:ok, %{records: [%{"key" => "ok", "value" => true}], widget: cleared}} =
             HomeWidgets.upsert_records(ws, w["id"], %{"date" => nil, "never" => nil})

    refute Map.has_key?(cleared["state_json"], "date")
    refute Map.has_key?(cleared["state_json"], "never")

    assert {:ok, %{records: records}} =
             HomeWidgets.upsert_records(ws, w["id"], %{"date" => "2026-12-25"})

    assert Enum.find(records, &(&1["key"] == "date"))["value"] == "2026-12-25"
  end

  test "Undo puts a widget back in its place with its records, in one call" do
    ws = unique_ws()

    pin = %{
      "id" => "hwg_22222222-2222-4222-8222-222222222222",
      "kind" => "custom_ui",
      "title" => "Rates",
      "sort_order" => 7,
      "state_json" => %{"kept" => true}
    }

    {:ok, w} = HomeWidgets.create(ws, pin)
    {:ok, _} = HomeWidgets.upsert_records(ws, w["id"], %{"city" => "Oslo"})
    :ok = HomeWidgets.delete(ws, w["id"])

    assert {:ok, back} = HomeWidgets.create(ws, pin)
    assert back["sort_order"] == 7
    assert back["phase"] == "pinned"
    assert back["state_json"] == %{"city" => "Oslo", "kept" => true}
    assert {:ok, [%{"key" => "city", "value" => "Oslo"}]} = HomeWidgets.list_records(ws, w["id"])

    # Asked twice, it is there once and as it is.
    assert {:ok, again} = HomeWidgets.create(ws, pin)
    assert again["revision"] == back["revision"]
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
    seed_loop!(ws, "loop_idx")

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
    client_id = "hwg_33333333-3333-4333-8333-333333333333"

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

  test "concurrent writes serialize on home_workspace_revisions and never bypass per-turn 3-widget cap" do
    ws = unique_ws()
    {:ok, [_def_sp]} = HomeSpaces.list(ws)
    msg_id = "msg_concurrent_cap"

    results =
      1..8
      |> Task.async_stream(
        fn i ->
          HomeWidgets.create(ws, %{
            "kind" => "custom_ui",
            "title" => "Card #{i}",
            "placement_owner" => "agent",
            "source_message_id" => msg_id
          })
        end,
        max_concurrency: 8
      )
      |> Enum.map(fn {:ok, res} -> res end)

    ok_count = Enum.count(results, &match?({:ok, _}, &1))
    cap_count = Enum.count(results, &(&1 == {:error, :per_turn_widget_limit_reached}))

    assert ok_count == 3
    assert cap_count == 5
  end

  test "HomeSpaces.delete rejects when default_count + moving_count > 64 and repacks (sort_order, col) otherwise" do
    ws = unique_ws()
    {:ok, [def_sp]} = HomeSpaces.list(ws)
    {:ok, sp2} = HomeSpaces.create(ws, %{"name" => "Overflow"})

    # Default already has 1 builtin widget (meetings). Add 62 more -> 63 active in default.
    for i <- 1..62 do
      assert {:ok, _} =
               HomeWidgets.create(ws, %{
                 "space_id" => def_sp["id"],
                 "kind" => "custom_ui",
                 "title" => "D#{i}"
               })
    end

    # Add 2 widgets in sp2 -> 63 + 2 = 65 > 64 -> delete must reject with :widget_limit
    {:ok, m1} =
      HomeWidgets.create(ws, %{
        "space_id" => sp2["id"],
        "kind" => "custom_ui",
        "size" => "regular",
        "col" => 1,
        "title" => "M1"
      })

    {:ok, m2} =
      HomeWidgets.create(ws, %{
        "space_id" => sp2["id"],
        "kind" => "custom_ui",
        "size" => "large",
        "col" => 1,
        "title" => "M2"
      })

    assert {:error, :widget_limit} = HomeSpaces.delete(ws, sp2["id"])

    # Remove 1 widget from default -> 62 + 2 = 64 -> delete succeeds and repacks (sort_order, col)
    {:ok, def_widgets} = HomeWidgets.list(ws, space_id: def_sp["id"])
    victim = Enum.find(def_widgets, &(&1["kind"] == "custom_ui"))
    assert :ok = HomeWidgets.delete(ws, victim["id"])

    assert {:ok, del_res} = HomeSpaces.delete(ws, sp2["id"])
    assert del_res["moved_widget_ids"] == [m2["id"], m1["id"]]

    {:ok, m1_moved} = HomeWidgets.get(ws, m1["id"])
    {:ok, m2_moved} = HomeWidgets.get(ws, m2["id"])
    assert m1_moved["space_id"] == def_sp["id"]
    assert m1_moved["col"] == 0
    assert m2_moved["space_id"] == def_sp["id"]
    assert m2_moved["col"] == 0
    assert m1_moved["sort_order"] == m2_moved["sort_order"] + 1
  end

  test "refresh_by_source with no bound widgets and non-matching reorder/update/delete do zero revision bumps" do
    ws = unique_ws()
    :ok = HomeEvents.subscribe(ws)
    {:ok, [def_sp]} = HomeSpaces.list(ws)
    {:ok, layout_before} = HomeWidgets.get_layout(ws)
    rev_before = layout_before["revision"]

    # refresh_by_source for unbound loop_id -> {:ok, 0}, zero revision bump, zero broadcast
    assert {:ok, 0} =
             HomeWidgets.refresh_by_source(
               ws,
               %{loop_id: "loop_never_pinned"},
               "88888888-8888-4888-8888-888888888888",
               nil,
               "Ignored"
             )

    # reorder with unknown widget ID -> {:ok, []}, zero revision bump, zero "revision" => 0 broadcast
    assert {:ok, []} =
             HomeWidgets.reorder(ws, [
               %{"id" => "hwg_nonexistent", "space_id" => def_sp["id"], "sort_order" => 0}
             ])

    # update / delete non-existent widget -> :not_found, zero revision bump
    assert {:error, :not_found} =
             HomeWidgets.update(ws, "hwg_nonexistent", %{"title" => "Ghost"})

    assert {:error, :not_found} = HomeWidgets.delete(ws, "hwg_nonexistent")

    {:ok, layout_after} = HomeWidgets.get_layout(ws)
    assert layout_after["revision"] == rev_before
    refute_received {:home_layout_changed, _}
  end

  test "working placeholder creation and pin_working_placeholder atomic in-place fill" do
    ws = unique_ws()
    :ok = HomeEvents.subscribe(ws)
    {:ok, [def_sp]} = HomeSpaces.list(ws)
    {:ok, sp2} = HomeSpaces.create(ws, %{"name" => "Studio"})

    placeholder_id = "hwg_44444444-4444-4444-8444-444444444444"
    ui_ref = "99999999-9999-4999-8999-999999999999"

    payload = %{
      "version" => 4,
      "view" => %{
        "type" => "surface",
        "title" => "Filled Card",
        "children" => [%{"type" => "text", "text" => "Done"}]
      }
    }

    assert :ok = HomeWidgets.register_ui_view(ws, ui_ref, payload)

    {:ok, working} =
      HomeWidgets.create(ws, %{
        "id" => placeholder_id,
        "space_id" => sp2["id"],
        "phase" => "working",
        "size" => "large",
        "col" => 0,
        "sort_order" => 5,
        "title" => "Drafting..."
      })

    assert working["id"] == placeholder_id
    assert working["phase"] == "working"
    assert working["ui_ref"] == nil
    assert working["ui_payload"] == nil
    assert working["space_id"] == sp2["id"]
    assert working["size"] == "large"
    assert working["sort_order"] == 5

    assert {:ok, filled} =
             HomeWidgets.pin_working_placeholder(ws, placeholder_id, %{
               "ui_ref" => ui_ref,
               "require_known_ui_ref" => true
             })

    assert filled["id"] == placeholder_id
    assert filled["phase"] == "pinned"
    assert filled["ui_ref"] == ui_ref
    assert filled["ui_payload"] == payload
    assert filled["title"] == "Filled Card"
    # Preserves locked space_id & grid placement
    assert filled["space_id"] == sp2["id"]
    assert filled["size"] == "large"
    assert filled["col"] == 0
    assert filled["sort_order"] == 5
    assert filled["space_id"] != def_sp["id"]

    assert_received {:home_layout_changed,
                     %{
                       "type" => "widget.updated",
                       "widget_id" => ^placeholder_id
                     }}
  end

  test "binding loop_id or schedule_id keeps custom_ui when declarative UI is present and promotes only headless cards" do
    ws = unique_ws()
    {:ok, [def_sp]} = HomeSpaces.list(ws)

    payload = %{
      "version" => 4,
      "view" => %{
        "type" => "surface",
        "title" => "Tracker",
        "children" => [%{"type" => "text", "text" => "OK"}]
      }
    }

    seed_loop!(ws, "loop_promote_1")
    seed_loop!(ws, "loop_promote_2")
    seed_schedule!(ws, "sched_promote_2")
    seed_loop!(ws, "loop_ph_1")
    seed_schedule!(ws, "sched_ph_2")
    seed_loop!(ws, "loop_both_3")
    seed_schedule!(ws, "sched_both_3")

    # 1) Headless custom_ui (no ui_ref, no ui_payload) promotes on bind: loop_ui / schedule_ui
    {:ok, w1} =
      HomeWidgets.create(ws, %{
        "space_id" => def_sp["id"],
        "kind" => "custom_ui",
        "title" => "Loop Target"
      })

    assert w1["kind"] == "custom_ui"
    {:ok, w1_loop} = HomeWidgets.update(ws, w1["id"], %{"loop_id" => "loop_promote_1"})
    assert w1_loop["kind"] == "loop_ui"

    {:ok, w2} =
      HomeWidgets.create(ws, %{
        "space_id" => def_sp["id"],
        "kind" => "custom_ui",
        "title" => "Schedule Target"
      })

    {:ok, w2_sched} =
      HomeWidgets.update(ws, w2["id"], %{
        "schedule_id" => "sched_promote_2"
      })

    assert w2_sched["kind"] == "schedule_ui"

    # Binding both a live Loop and a live Schedule on one widget is rejected atomically
    assert {:error, :already_bound} =
             HomeWidgets.update(ws, w2["id"], %{
               "loop_id" => "loop_promote_2",
               "schedule_id" => "sched_promote_2"
             })

    assert {:error, :already_bound} =
             HomeWidgets.create(ws, %{
               "space_id" => def_sp["id"],
               "kind" => "custom_ui",
               "title" => "Dual Source Rejected",
               "loop_id" => "loop_both_3",
               "schedule_id" => "sched_both_3"
             })

    # 2) Declarative cards carrying ui_ref or ui_payload MUST stay kind="custom_ui"
    ph1 = "hwg_55555555-5555-4555-8555-555555555501"
    ui_ref1 = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa1"
    assert :ok = HomeWidgets.register_ui_view(ws, ui_ref1, payload)

    {:ok, _} =
      HomeWidgets.create(ws, %{
        "id" => ph1,
        "space_id" => def_sp["id"],
        "phase" => "working",
        "title" => "Draft"
      })

    {:ok, ph1_filled} =
      HomeWidgets.pin_working_placeholder(ws, ph1, %{
        "ui_ref" => ui_ref1,
        "require_known_ui_ref" => true,
        "loop_id" => "loop_ph_1"
      })

    assert ph1_filled["kind"] == "custom_ui"
    assert ph1_filled["loop_id"] == "loop_ph_1"

    # 3) register_and_pin_view (placeholder fill & new widget) with schedule_id keeps custom_ui
    ph2 = "hwg_55555555-5555-4555-8555-555555555502"
    ui_ref2 = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa2"

    {:ok, _} =
      HomeWidgets.create(ws, %{
        "id" => ph2,
        "space_id" => def_sp["id"],
        "phase" => "working",
        "title" => "Draft 2"
      })

    {:ok, ph2_filled, nil} =
      HomeWidgets.register_and_pin_view(
        ws,
        ui_ref2,
        payload,
        %{"widget_id" => ph2, "schedule_id" => "sched_ph_2"},
        prevalidated: true
      )

    assert ph2_filled["kind"] == "custom_ui"
    assert ph2_filled["schedule_id"] == "sched_ph_2"

    ui_ref3 = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa3"

    assert {:error, :already_bound} =
             HomeWidgets.register_and_pin_view(
               ws,
               ui_ref3,
               payload,
               %{"loop_id" => "loop_both_3", "schedule_id" => "sched_both_3"},
               prevalidated: true
             )

    {:ok, created_sched, nil} =
      HomeWidgets.register_and_pin_view(
        ws,
        ui_ref3,
        payload,
        %{"schedule_id" => "sched_both_3"},
        prevalidated: true
      )

    assert created_sched["kind"] == "custom_ui"
    assert created_sched["schedule_id"] == "sched_both_3"
  end

  test "register_and_pin_view creates space inside the same transaction: rollback leaves zero orphan space and success broadcasts space.created before widget.created" do
    ws = unique_ws()
    :ok = HomeEvents.subscribe(ws)

    payload = %{
      "version" => 4,
      "view" => %{
        "type" => "surface",
        "title" => "Atomic Card",
        "children" => [%{"type" => "text", "text" => "Hello"}]
      }
    }

    # 1) Success path: creates "AtomicSpace" and broadcasts space.created then widget.created
    {:ok, w1, created_space} =
      HomeWidgets.register_and_pin_view(
        ws,
        "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbb1",
        payload,
        %{"space_name" => "AtomicSpace", "source_message_id" => "msg_atomic_turn"},
        prevalidated: true
      )

    assert created_space["name"] == "AtomicSpace"
    assert w1["space_id"] == created_space["id"]
    assert created_space["revision"] < w1["revision"]

    space_id = created_space["id"]
    widget_id = w1["id"]

    assert_received {:home_layout_changed, %{"type" => "space.created", "space_id" => ^space_id}}

    assert_received {:home_layout_changed,
                     %{"type" => "widget.created", "widget_id" => ^widget_id}}

    # Fill remaining 2 slots of the per-turn 3-widget cap
    {:ok, _, nil} =
      HomeWidgets.register_and_pin_view(
        ws,
        "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbb2",
        payload,
        %{"space_id" => space_id, "source_message_id" => "msg_atomic_turn"},
        prevalidated: true
      )

    {:ok, _, nil} =
      HomeWidgets.register_and_pin_view(
        ws,
        "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbb3",
        payload,
        %{"space_id" => space_id, "source_message_id" => "msg_atomic_turn"},
        prevalidated: true
      )

    # Drain the reordered + created events from the 2nd and 3rd top-pinned widgets
    assert_received {:home_layout_changed, %{"type" => "widgets.reordered"}}
    assert_received {:home_layout_changed, %{"type" => "widget.created"}}
    assert_received {:home_layout_changed, %{"type" => "widgets.reordered"}}
    assert_received {:home_layout_changed, %{"type" => "widget.created"}}

    # 2) 4th widget in the same turn with a brand-new space_name must roll back completely
    assert {:error, :per_turn_widget_limit_reached} =
             HomeWidgets.register_and_pin_view(
               ws,
               "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbb4",
               payload,
               %{"space_name" => "OrphanSpace", "source_message_id" => "msg_atomic_turn"},
               prevalidated: true
             )

    {:ok, spaces} = HomeSpaces.list(ws)
    refute Enum.any?(spaces, &(&1["name"] == "OrphanSpace"))
    refute_received {:home_layout_changed, _}
  end

  test "reorder uses two-phase parking and resolves collisions under strict unique (space_id, sort_order, col) index" do
    ws = unique_ws()
    {:ok, [sp1]} = HomeSpaces.list(ws)
    {:ok, sp2} = HomeSpaces.create(ws, %{"name" => "Target Space"})

    # Enforce the production-style partial unique index on (space_id, sort_order, col)
    # during this test to prove zero unique_violation across swaps, cycles, and cross-space drags.
    Repo.query!("""
    CREATE UNIQUE INDEX IF NOT EXISTS home_widgets_test_active_slot_uidx
      ON home_widgets (space_id, sort_order, col)
      WHERE archived_at IS NULL
    """)

    on_exit(fn ->
      Repo.query!("DROP INDEX IF EXISTS home_widgets_test_active_slot_uidx")
    end)

    # Clear default seeded meetings widget so sp1 starts with exact controlled slots
    {:ok, initial_widgets} = HomeWidgets.list(ws, space_id: sp1["id"])
    Enum.each(initial_widgets, fn w -> :ok = HomeWidgets.delete(ws, w["id"]) end)

    {:ok, a} =
      HomeWidgets.create(ws, %{
        "space_id" => sp1["id"],
        "kind" => "custom_ui",
        "title" => "Card A",
        "sort_order" => 0,
        "col" => 0
      })

    {:ok, b} =
      HomeWidgets.create(ws, %{
        "space_id" => sp1["id"],
        "kind" => "custom_ui",
        "title" => "Card B",
        "sort_order" => 1,
        "col" => 0
      })

    {:ok, c} =
      HomeWidgets.create(ws, %{
        "space_id" => sp1["id"],
        "kind" => "custom_ui",
        "title" => "Card C",
        "sort_order" => 2,
        "col" => 0
      })

    # 1) 2-card swap: 0 <-> 1
    assert {:ok, swapped} =
             HomeWidgets.reorder(ws, [
               %{"id" => b["id"], "space_id" => sp1["id"], "sort_order" => 0, "col" => 0},
               %{"id" => a["id"], "space_id" => sp1["id"], "sort_order" => 1, "col" => 0}
             ])

    assert Enum.find(swapped, &(&1["id"] == b["id"]))["sort_order"] == 0
    assert Enum.find(swapped, &(&1["id"] == a["id"]))["sort_order"] == 1

    # 2) 3-card cyclic permutation: 0 -> 1 -> 2 -> 0 (B: 0->1, A: 1->2, C: 2->0)
    assert {:ok, cycled} =
             HomeWidgets.reorder(ws, [
               %{"id" => b["id"], "space_id" => sp1["id"], "sort_order" => 1, "col" => 0},
               %{"id" => a["id"], "space_id" => sp1["id"], "sort_order" => 2, "col" => 0},
               %{"id" => c["id"], "space_id" => sp1["id"], "sort_order" => 0, "col" => 0}
             ])

    assert Enum.find(cycled, &(&1["id"] == c["id"]))["sort_order"] == 0
    assert Enum.find(cycled, &(&1["id"] == b["id"]))["sort_order"] == 1
    assert Enum.find(cycled, &(&1["id"] == a["id"]))["sort_order"] == 2

    # 3) Cross-space drag onto target space sort_order=0 when an unmentioned resident occupies (0, 0)
    {:ok, resident} =
      HomeWidgets.create(ws, %{
        "space_id" => sp2["id"],
        "kind" => "custom_ui",
        "title" => "Target Resident",
        "sort_order" => 0,
        "col" => 0
      })

    assert {:ok, moved_batch} =
             HomeWidgets.reorder(ws, [
               %{"id" => a["id"], "space_id" => sp2["id"], "sort_order" => 0, "col" => 0}
             ])

    moved_a = Enum.find(moved_batch, &(&1["id"] == a["id"]))
    shifted_resident = Enum.find(moved_batch, &(&1["id"] == resident["id"]))
    assert moved_a["space_id"] == sp2["id"]
    assert moved_a["sort_order"] == 0
    assert shifted_resident["space_id"] == sp2["id"]
    assert shifted_resident["sort_order"] == 1

    {:ok, sp2_widgets} = HomeWidgets.list(ws, space_id: sp2["id"])
    slots = Enum.map(sp2_widgets, &{&1["sort_order"], &1["col"]})
    assert length(slots) == length(Enum.uniq(slots))
  end

  test "P0-1: server IDs are canonical UUIDs, legacy base64url IDs undo cleanly, business keys upsert idempotently, and create/2 shifts colliding (0,0) slots" do
    ws = unique_ws()
    {:ok, [def_sp]} = HomeSpaces.list(ws)
    {:ok, [seeded_meetings]} = HomeWidgets.list(ws, space_id: def_sp["id"])

    uuid_v4_re = ~r/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/
    assert Regex.match?(uuid_v4_re, String.replace_prefix(def_sp["id"], "hsp_", ""))

    # Seeded meetings builtin uses deterministic SHA-256 UUIDv5 matching client formula
    <<p1::binary-4, p2::binary-2, b6::8, b7::8, b8::8, b9::8, p5::binary-6, _::binary>> =
      :crypto.hash(:sha256, "comma:home_widget:" <> ws <> ":builtin:meetings")

    expected_meetings_hex =
      <<p1::binary-4, p2::binary-2, Bitwise.bor(Bitwise.band(b6, 0x0F), 0x50)::8, b7::8,
        Bitwise.bor(Bitwise.band(b8, 0x3F), 0x80)::8, b9::8, p5::binary-6>>
      |> Base.encode16(case: :lower)

    <<g1::binary-8, g2::binary-4, g3::binary-4, g4::binary-4, g5::binary-12>> =
      expected_meetings_hex

    assert seeded_meetings["id"] == "hwg_#{g1}-#{g2}-#{g3}-#{g4}-#{g5}"

    # 1) Legacy 16-char base64url Space & Widget IDs are accepted on Undo create/2
    legacy_sp_id = "hsp_AbCdEf0123456789"
    legacy_wg_id = "hwg_ZyXwVu9876543210"

    {:ok, legacy_sp} = HomeSpaces.create(ws, %{"id" => legacy_sp_id, "name" => "Legacy Space"})
    assert legacy_sp["id"] == legacy_sp_id
    {:ok, _} = HomeSpaces.delete(ws, legacy_sp_id)
    {:ok, restored_sp} = HomeSpaces.create(ws, %{"id" => legacy_sp_id, "name" => "Legacy Space"})
    assert restored_sp["id"] == legacy_sp_id

    {:ok, legacy_wg} =
      HomeWidgets.create(ws, %{
        "id" => legacy_wg_id,
        "space_id" => restored_sp["id"],
        "kind" => "custom_ui",
        "title" => "Legacy Card",
        "sort_order" => 0,
        "col" => 0
      })

    assert legacy_wg["id"] == legacy_wg_id
    :ok = HomeWidgets.delete(ws, legacy_wg_id)

    # 2) Enforce unique (space_id, sort_order, col) index to prove create/2 & Undo shift collisions in one transaction
    Repo.query!("""
    CREATE UNIQUE INDEX IF NOT EXISTS home_widgets_test_create_slot_uidx
      ON home_widgets (space_id, sort_order, col)
      WHERE archived_at IS NULL
    """)

    on_exit(fn ->
      Repo.query!("DROP INDEX IF EXISTS home_widgets_test_create_slot_uidx")
    end)

    # Occupy (0, 0) with a new widget, then create another at (0, 0) -> shifts existing to (1, 0)
    {:ok, first_at_zero} =
      HomeWidgets.create(ws, %{
        "space_id" => restored_sp["id"],
        "kind" => "custom_ui",
        "title" => "First At Zero",
        "sort_order" => 0,
        "col" => 0
      })

    {:ok, top_inserted} =
      HomeWidgets.create(ws, %{
        "space_id" => restored_sp["id"],
        "kind" => "custom_ui",
        "title" => "Top Inserted",
        "sort_order" => 0,
        "col" => 0
      })

    assert top_inserted["sort_order"] == 0
    {:ok, shifted_first} = HomeWidgets.get(ws, first_at_zero["id"])
    assert shifted_first["sort_order"] == 1

    # Undo archived legacy_wg back into (0, 0) -> shifts top_inserted & first_at_zero cleanly without unique_violation
    {:ok, restored_wg} =
      HomeWidgets.create(ws, %{
        "id" => legacy_wg_id,
        "space_id" => restored_sp["id"],
        "kind" => "custom_ui",
        "title" => "Legacy Card",
        "sort_order" => 0,
        "col" => 0
      })

    assert restored_wg["id"] == legacy_wg_id
    assert restored_wg["sort_order"] == 0

    {:ok, all_in_sp} = HomeWidgets.list(ws, space_id: restored_sp["id"])
    slots = Enum.map(all_in_sp, &{&1["sort_order"], &1["col"]})
    assert length(slots) == 3
    assert length(Enum.uniq(slots)) == 3

    # 3) Business-key idempotent upsert for builtin_type (workspace-wide singleton across spaces) and loop_id
    {:ok, b1} =
      HomeWidgets.create(ws, %{
        "space_id" => restored_sp["id"],
        "kind" => "builtin",
        "builtin_type" => "meetings"
      })

    # Default space already has seeded meetings -> cross-space builtin create deduplicates to singleton
    assert b1["id"] == seeded_meetings["id"]

    {:ok, b2} =
      HomeWidgets.create(ws, %{
        "space_id" => restored_sp["id"],
        "kind" => "builtin",
        "builtin_type" => "meetings"
      })

    assert b2["id"] == seeded_meetings["id"]

    seed_loop!(ws, "loop_idem_1")

    {:ok, l1} =
      HomeWidgets.create(ws, %{
        "space_id" => restored_sp["id"],
        "kind" => "custom_ui",
        "title" => "Loop One",
        "loop_id" => "loop_idem_1"
      })

    {:ok, l2} =
      HomeWidgets.create(ws, %{
        "space_id" => restored_sp["id"],
        "kind" => "custom_ui",
        "title" => "Loop One Dup",
        "loop_id" => "loop_idem_1"
      })

    assert l1["id"] == l2["id"]
  end

  test "P0-4 & P0-5: loop_id backfills task_conversation_id, loop_ui backfills loop_id from source_conversation_id, and refresh_by_source advances working -> pinned" do
    ws = unique_ws()
    other_ws = unique_ws()
    {:ok, [def_sp]} = HomeSpaces.list(ws)

    loop_id = "loop_p045_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

    task_conv_id =
      "cnv1_task_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

    now = SystemsClock.system_time(:millisecond)

    assert {:ok, _} =
             SalixStore.Loops.create(%{
               "id" => loop_id,
               "tenant_id" => "ten1_test",
               "group_id" => ws,
               "agent_id" => "agt1_p045",
               "session_id" => "ses1_p045",
               "name" => "Digest Loop",
               "task_conversation_id" => task_conv_id,
               "trigger" => %{"every_seconds" => 3600},
               "status" => "active",
               "incarnation" => 1,
               "created_at" => now,
               "updated_at" => now
             })

    payload = %{
      "version" => 5,
      "view" => %{
        "type" => "surface",
        "title" => "Live Digest",
        "children" => [%{"type" => "text", "text" => "fresh"}]
      },
      "state" => %{}
    }

    # 1) Binding loop_id with declarative ui_payload keeps kind="custom_ui" and backfills task_conversation_id
    {:ok, bound} =
      HomeWidgets.create(ws, %{
        "space_id" => def_sp["id"],
        "kind" => "custom_ui",
        "title" => "Live Digest",
        "loop_id" => loop_id,
        "source_conversation_id" => "cnv1_router_chat",
        "ui_payload" => payload
      })

    assert bound["kind"] == "custom_ui"
    assert bound["loop_id"] == loop_id
    assert bound["source_conversation_id"] == task_conv_id

    # Cross-tenant create with another workspace's loop_id is strictly rejected
    assert {:error, {:invalid_field, "loop_id", _}} =
             HomeWidgets.create(other_ws, %{
               "kind" => "custom_ui",
               "title" => "Foreign",
               "loop_id" => loop_id,
               "source_conversation_id" => "cnv1_other_router",
               "ui_payload" => payload
             })

    # 2) create/2 with kind="loop_ui" and only source_conversation_id auto-backfills loop_id
    {:ok, sp2} = HomeSpaces.create(ws, %{"name" => "Backfill Space"})

    {:ok, backfilled} =
      HomeWidgets.create(ws, %{
        "space_id" => sp2["id"],
        "kind" => "loop_ui",
        "phase" => "working",
        "title" => "Waiting Loop",
        "source_conversation_id" => task_conv_id
      })

    assert backfilled["loop_id"] == loop_id
    assert backfilled["phase"] == "working"

    # 3) refresh_by_source atomically advances phase: "working" -> "pinned" and registers ui_view when requested
    ui_ref_v2 = "cccccccc-cccc-4ccc-8ccc-ccccccccccc2"

    assert {:ok, 2} =
             HomeWidgets.refresh_by_source(
               ws,
               %{loop_id: loop_id},
               ui_ref_v2,
               payload,
               "Refreshed Digest",
               register_ui_view: true
             )

    {:ok, promoted} = HomeWidgets.get(ws, backfilled["id"])
    assert promoted["phase"] == "pinned"
    assert promoted["kind"] == "custom_ui"
    assert promoted["ui_ref"] == ui_ref_v2
    assert {:ok, _} = HomeWidgets.get_ui_view(ws, ui_ref_v2)
  end

  test "Round-2 P0-2, P0-3, P0-4, P1-6: phase=archived slot avoidance, large col=1 shifting, read-path self-healing, and dismissed_loop_conversation_ids" do
    ws = unique_ws()
    {:ok, [def_sp]} = HomeSpaces.list(ws)
    {:ok, sp2} = HomeSpaces.create(ws, %{"name" => "Round2Space"})

    Repo.query!("""
    CREATE UNIQUE INDEX IF NOT EXISTS home_widgets_test_r2_slot_uidx
      ON home_widgets (space_id, sort_order, col)
      WHERE archived_at IS NULL
    """)

    on_exit(fn ->
      Repo.query!("DROP INDEX IF EXISTS home_widgets_test_r2_slot_uidx")
    end)

    # 1) P0-2: phase="archived" with archived_at=NULL occupying (0,0) must not cause 23505 on create/2 or register_and_create_pinned_widget
    {:ok, arch_phase} =
      HomeWidgets.create(ws, %{
        "space_id" => sp2["id"],
        "kind" => "custom_ui",
        "title" => "Archived Phase Occupant",
        "sort_order" => 0,
        "col" => 0
      })

    # Simulate a legacy phase="archived" row with archived_at=NULL directly in DB
    Repo.query!(
      "UPDATE home_widgets SET phase = 'archived' WHERE workspace_id = $1 AND id = $2",
      [ws, arch_phase["id"]]
    )

    {:ok, top_card} =
      HomeWidgets.create(ws, %{
        "space_id" => sp2["id"],
        "kind" => "custom_ui",
        "title" => "New Top Card",
        "sort_order" => 0,
        "col" => 0
      })

    assert top_card["sort_order"] == 0

    payload = %{
      "version" => 5,
      "view" => %{
        "type" => "surface",
        "title" => "Pinned After Archived",
        "children" => [%{"type" => "text", "text" => "ok"}]
      },
      "state" => %{}
    }

    assert {:ok, pinned_after_arch, nil} =
             HomeWidgets.register_and_pin_view(
               ws,
               "dddddddd-dddd-4ddd-8ddd-ddddddddddd1",
               payload,
               %{"space_id" => sp2["id"]},
               prevalidated: true
             )

    assert pinned_after_arch["sort_order"] == 0
    {:ok, top_shifted} = HomeWidgets.get(ws, top_card["id"])
    assert top_shifted["sort_order"] >= 1

    # 2) P1-6: inserting a size="large" card at (0,0) shifts col=1 occupant at sort_order=0 as well
    {:ok, sp_large} = HomeSpaces.create(ws, %{"name" => "LargeShift"})

    {:ok, col1_card} =
      HomeWidgets.create(ws, %{
        "space_id" => sp_large["id"],
        "kind" => "custom_ui",
        "size" => "regular",
        "title" => "Right Column",
        "sort_order" => 0,
        "col" => 1
      })

    {:ok, large_card} =
      HomeWidgets.create(ws, %{
        "space_id" => sp_large["id"],
        "kind" => "custom_ui",
        "size" => "large",
        "title" => "Full Width Hero",
        "sort_order" => 0,
        "col" => 0
      })

    assert large_card["sort_order"] == 0
    {:ok, shifted_col1} = HomeWidgets.get(ws, col1_card["id"])
    assert shifted_col1["sort_order"] == 1
    assert shifted_col1["col"] == 1

    # 3) P0-3: read-path self-heals legacy kind="loop_ui" + ui_payload rows and projects task_conversation_id via LEFT JOIN
    loop_id =
      "loop_r2_heal_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

    task_conv_id =
      "cnv1_r2_task_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

    now = SystemsClock.system_time(:millisecond)

    assert {:ok, _} =
             SalixStore.Loops.create(%{
               "id" => loop_id,
               "tenant_id" => "ten1_test",
               "group_id" => ws,
               "agent_id" => "agt1_r2",
               "session_id" => "ses1_r2",
               "name" => "Heal Loop",
               "task_conversation_id" => task_conv_id,
               "trigger" => %{"every_seconds" => 3600},
               "status" => "active",
               "incarnation" => 1,
               "created_at" => now,
               "updated_at" => now
             })

    legacy_row_id = "hwg_eeeeeeee-eeee-4eee-8eee-eeeeeeeeeee1"

    Repo.query!(
      """
      INSERT INTO home_widgets (
        id, workspace_id, space_id, kind, size, sort_order, col, title, phase,
        placement_owner, ui_ref, ui_payload, view_rev, loop_id, source_conversation_id,
        state_json, revision, created_at, updated_at
      ) VALUES (
        $1, $2, $3, 'loop_ui', 'regular', 9, 0, 'Legacy Loop Card', 'pinned',
        'agent', 'dddddddd-dddd-4ddd-8ddd-ddddddddddd2', $4::jsonb, 1, $5, 'cnv1_old_router',
        '{}'::jsonb, 1, $6, $6
      )
      """,
      [legacy_row_id, ws, def_sp["id"], payload, loop_id, now]
    )

    {:ok, layout_healed} = HomeWidgets.get_layout(ws)
    healed_in_layout = Enum.find(layout_healed["widgets"], &(&1["id"] == legacy_row_id))
    assert healed_in_layout["kind"] == "custom_ui"
    assert healed_in_layout["source_conversation_id"] == task_conv_id

    {:ok, healed_by_get} = HomeWidgets.get(ws, legacy_row_id)
    assert healed_by_get["kind"] == "custom_ui"

    # 4) P0-4: dismissed_loop_conversation_ids handles multi-card delete, full delete, and re-pin clearing
    {:ok, second_loop_card} =
      HomeWidgets.create(ws, %{
        "space_id" => sp2["id"],
        "kind" => "custom_ui",
        "title" => "Second Card Same Loop",
        "loop_id" => loop_id
      })

    # Deleting one of two cards bound to the same Loop must NOT mark the loop dismissed
    :ok = HomeWidgets.delete(ws, legacy_row_id)
    {:ok, layout_one_left} = HomeWidgets.get_layout(ws)
    refute task_conv_id in layout_one_left["dismissed_loop_conversation_ids"]

    # Deleting the last active card marks task_conversation_id as dismissed
    :ok = HomeWidgets.delete(ws, second_loop_card["id"])
    {:ok, layout_all_deleted} = HomeWidgets.get_layout(ws)
    assert task_conv_id in layout_all_deleted["dismissed_loop_conversation_ids"]

    # Re-pinning a card for the same Loop automatically clears dismissed_loop_conversation_ids
    {:ok, _repinned} =
      HomeWidgets.create(ws, %{
        "space_id" => sp2["id"],
        "kind" => "custom_ui",
        "title" => "Repinned Loop Card",
        "loop_id" => loop_id
      })

    {:ok, layout_repinned} = HomeWidgets.get_layout(ws)
    refute task_conv_id in layout_repinned["dismissed_loop_conversation_ids"]
  end

  test "R3 P1-1, P1-2, P2-3: schedule_ui backfill+dismissal, update/3 cross-space (0,0) collision evacuation, and refresh_by_source source_conversation_id self-heal" do
    ws = unique_ws()
    {:ok, [def_sp]} = HomeSpaces.list(ws)
    {:ok, sp2} = HomeSpaces.create(ws, %{"name" => "Move Target", "icon" => "folder"})

    now = SystemsClock.system_time(:millisecond)
    loop_id = "loop_r3_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

    task_conv_id =
      "cnv1_r3_task_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

    assert {:ok, _} =
             SalixStore.Loops.create(%{
               "id" => loop_id,
               "tenant_id" => "ten1_test",
               "group_id" => ws,
               "agent_id" => "agt1_r3",
               "session_id" => "ses1_r3",
               "name" => "R3 Schedule Loop",
               "task_conversation_id" => task_conv_id,
               "trigger" => %{"every_seconds" => 3600},
               "status" => "active",
               "incarnation" => 1,
               "created_at" => now,
               "updated_at" => now
             })

    # 1) P1-1: schedule_ui with source_conversation_id backfills loop_id, and schedule_ui/schedule_id participates in dismissed_loop_conversation_ids
    {:ok, sched_card} =
      HomeWidgets.create(ws, %{
        "space_id" => def_sp["id"],
        "kind" => "schedule_ui",
        "title" => "Daily Schedule",
        "source_conversation_id" => task_conv_id
      })

    assert sched_card["loop_id"] == loop_id
    :ok = HomeWidgets.delete(ws, sched_card["id"])
    {:ok, layout_after_sched_del} = HomeWidgets.get_layout(ws)
    assert task_conv_id in layout_after_sched_del["dismissed_loop_conversation_ids"]

    # Pure schedule_id card (no loop_id) also marks and clears dismissed_loop_conversation_ids
    sched_conv_id =
      "cnv1_sched_only_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

    seed_schedule!(ws, "sch_r3_1")

    {:ok, sched_only} =
      HomeWidgets.create(ws, %{
        "space_id" => def_sp["id"],
        "kind" => "schedule_ui",
        "title" => "Pure Schedule",
        "schedule_id" => "sch_r3_1",
        "source_conversation_id" => sched_conv_id
      })

    :ok = HomeWidgets.delete(ws, sched_only["id"])
    {:ok, layout_sched_only_del} = HomeWidgets.get_layout(ws)
    assert sched_conv_id in layout_sched_only_del["dismissed_loop_conversation_ids"]

    {:ok, _sched_only_readded} =
      HomeWidgets.create(ws, %{
        "space_id" => def_sp["id"],
        "kind" => "schedule_ui",
        "title" => "Pure Schedule Readded",
        "schedule_id" => "sch_r3_1",
        "source_conversation_id" => sched_conv_id
      })

    {:ok, layout_sched_only_readded} = HomeWidgets.get_layout(ws)
    refute sched_conv_id in layout_sched_only_readded["dismissed_loop_conversation_ids"]

    # 2) P1-2: HomeWidgets.update/3 cross-space move into occupied (0, 0) evacuates resident without 23505
    Repo.query!("""
    CREATE UNIQUE INDEX IF NOT EXISTS home_widgets_test_r3_update_slot_uidx
      ON home_widgets (space_id, sort_order, col)
      WHERE archived_at IS NULL
    """)

    on_exit(fn ->
      Repo.query!("DROP INDEX IF EXISTS home_widgets_test_r3_update_slot_uidx")
    end)

    {:ok, resident} =
      HomeWidgets.create(ws, %{
        "space_id" => sp2["id"],
        "kind" => "custom_ui",
        "title" => "Resident At Zero",
        "sort_order" => 0,
        "col" => 0
      })

    {:ok, mover} =
      HomeWidgets.create(ws, %{
        "space_id" => def_sp["id"],
        "kind" => "custom_ui",
        "title" => "Mover Card",
        "sort_order" => 2,
        "col" => 0
      })

    :ok = HomeEvents.subscribe(ws)

    {:ok, moved} =
      HomeWidgets.update(ws, mover["id"], %{
        "space_id" => sp2["id"],
        "sort_order" => 0,
        "col" => 0
      })

    assert moved["space_id"] == sp2["id"]
    assert moved["sort_order"] == 0
    assert moved["col"] == 0

    {:ok, shifted_resident} = HomeWidgets.get(ws, resident["id"])
    assert shifted_resident["sort_order"] == 1

    assert_received {:home_layout_changed,
                     %{"type" => "widgets.reordered", "widgets" => shifted_list}}

    assert Enum.any?(shifted_list, &(&1["id"] == resident["id"] and &1["sort_order"] == 1))

    # 3) P2-3: refresh_by_source permanently heals legacy source_conversation_id in DB and SSE payload
    legacy_id = "hwg_ffffffff-ffff-4fff-8fff-fffffffffff3"

    payload = %{
      "version" => 5,
      "view" => %{
        "type" => "surface",
        "title" => "Healed View",
        "children" => [%{"type" => "text", "text" => "updated"}]
      },
      "state" => %{}
    }

    Repo.query!(
      """
      INSERT INTO home_widgets (
        id, workspace_id, space_id, kind, size, sort_order, col, title, phase,
        placement_owner, ui_ref, ui_payload, view_rev, loop_id, source_conversation_id,
        state_json, revision, created_at, updated_at
      ) VALUES (
        $1, $2, $3, 'loop_ui', 'regular', 8, 0, 'Stale Conv Card', 'pinned',
        'agent', 'ffffffff-ffff-4fff-8fff-fffffffffff1', $4::jsonb, 1, $5, 'cnv1_stale_router',
        '{}'::jsonb, 1, $6, $6
      )
      """,
      [legacy_id, ws, def_sp["id"], payload, loop_id, now]
    )

    assert {:ok, 1} =
             HomeWidgets.refresh_by_source(
               ws,
               %{loop_id: loop_id},
               "ffffffff-ffff-4fff-8fff-fffffffffff2",
               payload,
               "Healed View",
               register_ui_view: true
             )

    {:ok, healed_row} = HomeWidgets.get(ws, legacy_id)
    assert healed_row["source_conversation_id"] == task_conv_id
    assert healed_row["kind"] == "custom_ui"

    assert_received {:home_layout_changed,
                     %{
                       "type" => "widget.ui_refreshed",
                       "widget_id" => ^legacy_id,
                       "widget" => %{
                         "source_conversation_id" => ^task_conv_id,
                         "kind" => "custom_ui"
                       }
                     }}
  end

  test "create/2 and register_and_pin_view/5 always pin new widgets at (0, 0) and shift existing cards while seed_widgets/3 keeps fixed order" do
    ws = unique_ws()
    {:ok, [def_sp]} = HomeSpaces.list(ws)

    # 1) Onboarding seed_widgets/3 appends in fixed sequential order
    {:ok, [s1, s2]} =
      HomeWidgets.seed_widgets(ws, [
        %{
          "seed_key" => "default:weather",
          "kind" => "custom_ui",
          "size" => "regular",
          "title" => "Weather"
        },
        %{
          "seed_key" => "default:next_holiday",
          "kind" => "custom_ui",
          "size" => "regular",
          "title" => "Next Holiday"
        }
      ])

    assert s2["sort_order"] == s1["sort_order"] + 1

    # 2) HomeWidgets.create/2 without explicit sort_order pins at (0, 0) and shifts existing cards
    {:ok, created} =
      HomeWidgets.create(ws, %{
        "space_id" => def_sp["id"],
        "kind" => "custom_ui",
        "size" => "regular",
        "title" => "Top Created",
        "icon" =>
          "https://is1-ssl.mzstatic.com/image/thumb/Purple211/v4/aa/bb/cc/AppIcon-0-0-1x_U007emarketing-0-7-0-85-220.png/60x60bb.jpg"
      })

    assert created["sort_order"] == 0
    assert created["col"] == 0
    assert String.starts_with?(created["icon"], "https://is1-ssl.mzstatic.com/")

    # Private, trailing-dot, non-4-part IPv4, and backslash https:// icon URLs are rejected
    for bad_icon <- [
          "https://127.0.0.1/logo.png",
          "https://localhost./logo.png",
          "https://foo.local./logo.png",
          "https://example.com./logo.png",
          "https://127.1/logo.png",
          "https://0177.0.0.1/logo.png",
          "https://0x7f.0.0.1/logo.png",
          "https://example.com\\@127.0.0.1/logo.png"
        ] do
      assert {:error, {:invalid_field, "icon", _}} =
               HomeWidgets.create(ws, %{
                 "space_id" => def_sp["id"],
                 "kind" => "custom_ui",
                 "title" => "Bad Logo",
                 "icon" => bad_icon
               })
    end

    # 3) register_and_pin_view/5 (ui.create pin) also pins at (0, 0) and shifts residents down
    ui_ref = "88888888-8888-4888-8888-888888888881"

    payload = %{
      "version" => 5,
      "summary" => "Top Pinned",
      "view" => %{"type" => "surface", "title" => "Top Pinned", "children" => []}
    }

    assert {:ok, pinned, _} =
             HomeWidgets.register_and_pin_view(
               ws,
               ui_ref,
               payload,
               %{"space_id" => def_sp["id"], "size" => "regular", "title" => "Top Pinned"},
               prevalidated: true
             )

    assert pinned["sort_order"] == 0
    assert pinned["col"] == 0

    {:ok, all} = HomeWidgets.list(ws)
    by_id = Map.new(all, &{&1["id"], &1["sort_order"]})
    assert by_id[pinned["id"]] == 0
    assert by_id[created["id"]] == 1
    assert by_id[s1["id"]] > by_id[created["id"]]
    assert by_id[s2["id"]] == by_id[s1["id"]] + 1
  end

  test "top-pinning a regular widget over a row-0 large widget + row-1 dual regulars preserves large dual-column exclusivity" do
    ws = unique_ws()
    {:ok, [space]} = HomeSpaces.list(ws)

    # Set up row 0 large widget + row 1 dual regulars (col 0 and col 1)
    assert {:ok, w_r1} =
             HomeWidgets.create(ws, %{
               "space_id" => space["id"],
               "kind" => "custom_ui",
               "size" => "regular",
               "title" => "Row1 Right"
             })

    assert {:ok, w_r1} = HomeWidgets.update(ws, w_r1["id"], %{"sort_order" => 1, "col" => 1})

    assert {:ok, w_r0} =
             HomeWidgets.create(ws, %{
               "space_id" => space["id"],
               "kind" => "custom_ui",
               "size" => "regular",
               "title" => "Row1 Left"
             })

    assert {:ok, w_r0} = HomeWidgets.update(ws, w_r0["id"], %{"sort_order" => 1, "col" => 0})

    assert {:ok, w_large} =
             HomeWidgets.create(ws, %{
               "space_id" => space["id"],
               "kind" => "custom_ui",
               "size" => "large",
               "title" => "Hero Large"
             })

    assert {w_large["sort_order"], w_large["col"]} == {0, 0}

    # Pin a new regular widget at top (0, 0)
    assert {:ok, new_reg} =
             HomeWidgets.create(ws, %{
               "space_id" => space["id"],
               "kind" => "custom_ui",
               "size" => "regular",
               "title" => "New Top Regular"
             })

    assert new_reg["sort_order"] == 0
    assert new_reg["col"] == 0

    {:ok, all} = HomeWidgets.list(ws)
    by_id = Map.new(all, &{&1["id"], {&1["sort_order"], &1["col"], &1["size"]}})

    # New regular at (0, 0); hero large shifts to row 1 occupying [0, 1]; both row-1 regulars must shift past large to row 2!
    assert by_id[new_reg["id"]] == {0, 0, "small"}
    assert by_id[w_large["id"]] == {1, 0, "large"}
    assert by_id[w_r0["id"]] == {2, 0, "small"}
    assert by_id[w_r1["id"]] == {2, 1, "small"}
  end

  test "supports small, medium (2x1), and large (2x2) with legacy regular alias and 2-col collision evacuation" do
    ws = "ws_three_sizes_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    {:ok, layout} = HomeWidgets.get_layout(ws)
    [space | _] = layout["spaces"]

    # Legacy "regular" alias normalizes to "small"
    {:ok, w_legacy} =
      HomeWidgets.create(ws, %{
        "space_id" => space["id"],
        "kind" => "custom_ui",
        "size" => "regular",
        "title" => "Legacy Regular"
      })

    assert w_legacy["size"] == "small"

    # Explicit "small" + "medium" + "large"
    {:ok, w_small} =
      HomeWidgets.create(ws, %{
        "space_id" => space["id"],
        "kind" => "custom_ui",
        "size" => "small",
        "title" => "Small Tile"
      })

    assert w_small["size"] == "small"

    {:ok, w_medium} =
      HomeWidgets.create(ws, %{
        "space_id" => space["id"],
        "kind" => "custom_ui",
        "size" => "medium",
        "title" => "Medium Wide Tile"
      })

    assert w_medium["size"] == "medium"
    assert w_medium["sort_order"] == 0
    assert w_medium["col"] == 0

    {:ok, w_large} =
      HomeWidgets.create(ws, %{
        "space_id" => space["id"],
        "kind" => "custom_ui",
        "size" => "large",
        "title" => "Large Square Tile"
      })

    assert w_large["size"] == "large"
    assert w_large["sort_order"] == 0
    assert w_large["col"] == 0

    # Reorder mixed small + medium + large without collisions (medium & large normalize col -> 0)
    {:ok, reordered} =
      HomeWidgets.reorder(ws, [
        %{
          "id" => w_medium["id"],
          "space_id" => space["id"],
          "sort_order" => 0,
          "col" => 1,
          "size" => "medium"
        },
        %{
          "id" => w_small["id"],
          "space_id" => space["id"],
          "sort_order" => 1,
          "col" => 0,
          "size" => "small"
        },
        %{
          "id" => w_legacy["id"],
          "space_id" => space["id"],
          "sort_order" => 1,
          "col" => 1,
          "size" => "regular"
        },
        %{
          "id" => w_large["id"],
          "space_id" => space["id"],
          "sort_order" => 2,
          "col" => 1,
          "size" => "large"
        }
      ])

    by_id = Map.new(reordered, &{&1["id"], {&1["sort_order"], &1["col"], &1["size"]}})
    assert by_id[w_medium["id"]] == {0, 0, "medium"}
    assert by_id[w_small["id"]] == {1, 0, "small"}
    assert by_id[w_legacy["id"]] == {1, 1, "small"}
    assert by_id[w_large["id"]] == {2, 0, "large"}

    # Invalid size still rejected with clear message
    assert {:error, {:invalid_field, "size", _}} =
             HomeWidgets.update(ws, w_small["id"], %{"size" => "giant"})
  end

  test "get_layout dismissed_loop_conversation_ids is deterministically ordered by most recently archived" do
    ws = unique_ws()
    {:ok, [sp]} = HomeSpaces.list(ws)

    {:ok, w_old} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "loop_ui",
        "title" => "Older Dismissed",
        "source_conversation_id" => "cnv1_dismiss_old"
      })

    {:ok, w_new} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "loop_ui",
        "title" => "Newer Dismissed",
        "source_conversation_id" => "cnv1_dismiss_new"
      })

    Repo.query!(
      "UPDATE home_widgets SET archived_at = $1, updated_at = $1 WHERE id = $2",
      [1_700_000_001_000, w_old["id"]]
    )

    Repo.query!(
      "UPDATE home_widgets SET archived_at = $1, updated_at = $1 WHERE id = $2",
      [1_700_000_009_000, w_new["id"]]
    )

    {:ok, layout} = HomeWidgets.get_layout(ws)
    assert layout["dismissed_loop_conversation_ids"] == ["cnv1_dismiss_new", "cnv1_dismiss_old"]
  end

  test "legacy dual-source widget remains updatable/restorable, explicit dual-source (even ended) is rejected, and dead loop cleanup clears matching source_conversation_id" do
    ws = unique_ws()
    {:ok, [sp]} = HomeSpaces.list(ws)
    now = SystemsClock.system_time(:millisecond)

    live_loop_id = "lop1_legacy_live_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    ended_loop_id = "lop1_dead_clr_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    ended_conv_id = "cnv1_dead_clr_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    live_sched_id = "sch1_legacy_live_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    {:ok, _} =
      SalixStore.Loops.create(%{
        "id" => live_loop_id,
        "tenant_id" => "ten_legacy",
        "group_id" => ws,
        "agent_id" => "agt_legacy",
        "session_id" => "ses_legacy",
        "name" => "Live Legacy Loop",
        "trigger" => %{"every_minutes" => 15},
        "status" => "active",
        "config" => %{},
        "created_at" => now,
        "updated_at" => now
      })

    {:ok, _} =
      SalixStore.Loops.create(%{
        "id" => ended_loop_id,
        "tenant_id" => "ten_legacy",
        "group_id" => ws,
        "agent_id" => "agt_legacy",
        "session_id" => "ses_legacy",
        "task_conversation_id" => ended_conv_id,
        "name" => "Ended Loop",
        "trigger" => %{"every_minutes" => 15},
        "status" => "ended",
        "ended_at" => now - 1_000,
        "ended_reason" => "max_runs",
        "config" => %{},
        "created_at" => now - 5_000,
        "updated_at" => now - 1_000
      })

    seed_schedule!(ws, live_sched_id)

    # 1. Explicit dual-source creation is rejected even when the Loop is already ended
    assert {:error, :already_bound} =
             HomeWidgets.create(ws, %{
               "space_id" => sp["id"],
               "kind" => "custom_ui",
               "title" => "Explicit Contradiction",
               "loop_id" => ended_loop_id,
               "schedule_id" => live_sched_id
             })

    # 2. Legacy pre-existing dual-source widget allows content updates and soft-delete + Undo restore
    {:ok, w_legacy} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Legacy Dual Card",
        "loop_id" => live_loop_id
      })

    Repo.query!(
      "UPDATE home_widgets SET schedule_id = $1 WHERE workspace_id = $2 AND id = $3",
      [live_sched_id, ws, w_legacy["id"]]
    )

    assert {:ok, updated_legacy} =
             HomeWidgets.update(ws, w_legacy["id"], %{"title" => "Legacy Renamed"})

    assert updated_legacy["title"] == "Legacy Renamed"
    assert updated_legacy["loop_id"] == live_loop_id
    assert updated_legacy["schedule_id"] == live_sched_id

    assert {:ok, _} = HomeWidgets.delete_with_meta(ws, w_legacy["id"])

    assert {:ok, restored_legacy} =
             HomeWidgets.create(ws, %{
               "id" => w_legacy["id"],
               "space_id" => sp["id"],
               "kind" => "custom_ui",
               "title" => "Legacy Renamed",
               "loop_id" => live_loop_id,
               "schedule_id" => live_sched_id
             })

    assert restored_legacy["loop_id"] == live_loop_id
    assert restored_legacy["schedule_id"] == live_sched_id

    # 3. Attaching live schedule on a widget carrying an ended Loop clears both loop_id and matching source_conversation_id
    {:ok, w_dead_loop} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Dead Loop Takeover",
        "loop_id" => ended_loop_id,
        "source_conversation_id" => ended_conv_id
      })

    assert {:ok, cleaned} =
             HomeWidgets.update(ws, w_dead_loop["id"], %{"schedule_id" => live_sched_id})

    assert cleaned["schedule_id"] == live_sched_id
    assert is_nil(cleaned["loop_id"])
    assert is_nil(cleaned["source_conversation_id"])

    assert {:ok, %{"loop_id" => nil, "source_conversation_id" => nil}} =
             HomeWidgets.get(ws, w_dead_loop["id"])

    # 4. Legacy dual-source widget allows update/pin_working_placeholder passing unchanged loop_id
    assert {:ok, unchanged_legacy} =
             HomeWidgets.update(ws, w_legacy["id"], %{
               "loop_id" => live_loop_id,
               "title" => "Legacy Unchanged Loop"
             })

    assert unchanged_legacy["loop_id"] == live_loop_id
    assert unchanged_legacy["schedule_id"] == live_sched_id

    assert {:ok, pinned_legacy} =
             HomeWidgets.pin_working_placeholder(ws, w_legacy["id"], %{
               "loop_id" => live_loop_id,
               "title" => "Legacy Pinned Unchanged Loop"
             })

    assert pinned_legacy["loop_id"] == live_loop_id
    assert pinned_legacy["schedule_id"] == live_sched_id

    # 5. Live Schedule widget rejects explicit update adding an ended loop_id (:already_bound)
    {:ok, w_live_sched} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Live Sched Rejects Ended Loop",
        "schedule_id" => live_sched_id
      })

    assert {:error, :already_bound} =
             HomeWidgets.update(ws, w_live_sched["id"], %{"loop_id" => ended_loop_id})

    # 6. Explicit detach (loop_id: nil alone OR loop_id: nil + schedule_id: live_sched_id) clears matching source_conversation_id in return value AND DB
    live_conv_1 = "cnv1_detach_1_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    live_loop_1 = "lop1_detach_1_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    {:ok, _} =
      SalixStore.Loops.create(%{
        "id" => live_loop_1,
        "tenant_id" => "ten_legacy",
        "group_id" => ws,
        "agent_id" => "agt_legacy",
        "session_id" => "ses_legacy",
        "task_conversation_id" => live_conv_1,
        "name" => "Detach Loop 1",
        "trigger" => %{"every_minutes" => 15},
        "status" => "active",
        "config" => %{},
        "created_at" => now,
        "updated_at" => now
      })

    {:ok, w_detach_swap} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Detach And Swap",
        "loop_id" => live_loop_1,
        "source_conversation_id" => live_conv_1
      })

    assert {:ok, swapped} =
             HomeWidgets.update(ws, w_detach_swap["id"], %{
               "loop_id" => nil,
               "schedule_id" => live_sched_id
             })

    assert is_nil(swapped["loop_id"])
    assert swapped["schedule_id"] == live_sched_id
    assert is_nil(swapped["source_conversation_id"])

    assert {:ok, %{"loop_id" => nil, "source_conversation_id" => nil}} =
             HomeWidgets.get(ws, w_detach_swap["id"])

    {:ok, w_detach_only} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Detach Only",
        "loop_id" => live_loop_1,
        "source_conversation_id" => live_conv_1
      })

    assert {:ok, detached_only} = HomeWidgets.update(ws, w_detach_only["id"], %{"loop_id" => nil})
    assert is_nil(detached_only["loop_id"])
    assert is_nil(detached_only["source_conversation_id"])

    assert {:ok, %{"loop_id" => nil, "source_conversation_id" => nil}} =
             HomeWidgets.get(ws, w_detach_only["id"])
  end
end
