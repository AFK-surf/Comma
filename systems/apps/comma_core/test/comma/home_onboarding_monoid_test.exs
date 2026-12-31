defmodule Comma.HomeOnboardingMonoidTest do
  use ExUnit.Case, async: false

  alias Comma.HomeOnboarding
  alias Comma.HomeOnboarding.{Geo, Monoid}
  alias SalixStore.{DynamicUIView, HomeWidgets, Ids, StationTaskIndex, StillfailStations}

  setup do
    Comma.DesktopFeatureFlags.invalidate()
    on_exit(&Comma.DesktopFeatureFlags.invalidate/0)
    SystemsRuntime.Test.put_env(:comma_core, :home_spaces_enabled, true)
    :ok
  end

  defp unique_ids do
    n = Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))
    tenant_id = Ids.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    workspace = %{"id" => "wsp1_monoid_" <> n, "default_group_id" => group_id}
    {tenant_id, group_id, workspace, "dev_sf_" <> n}
  end

  defp seed_stillfail_rows(station, device_id, rows) do
    page = %{
      "epoch" => "ep-1",
      "reset" => true,
      "since" => 0,
      "through" => length(rows),
      "rows" =>
        rows
        |> Enum.with_index(1)
        |> Enum.map(fn {row, rev} -> Map.put(row, "rev", rev) end)
    }

    assert {:ok, _held} = StationTaskIndex.apply_page(station, device_id, page)
  end

  describe "seeding and lifecycle" do
    test "unpaired stillfail station (workspace_id nil) never seeds app:monoid" do
      {tenant_id, group_id, ws, device_id} = unique_ids()

      assert {:ok, _station} = StillfailStations.register(tenant_id, group_id, device_id)
      assert {:ok, false} = StillfailStations.has_claimed_workspace?(tenant_id, group_id)
      assert {:ok, []} = HomeOnboarding.seed_monoid_if_connected(ws)

      {:ok, layout} = HomeWidgets.get_layout(group_id)

      assert {:seeded, inserted} =
               HomeOnboarding.reconcile_layout(ws, layout, Geo.default("US"),
                 installed_plugin_ids: ["stillfail"],
                 fetcher: fn _geo, _opts -> {:error, :offline} end
               )

      refute Enum.any?(inserted, &(&1["seed_key"] == "app:monoid"))
    end

    test "paired stillfail station seeds app:monoid on fresh empty home and on existing non-empty home" do
      {tenant_id, group_id, ws, device_id} = unique_ids()

      assert {:ok, _custom} =
               HomeWidgets.create(group_id, %{
                 "kind" => "custom_ui",
                 "size" => "small",
                 "title" => "My Note"
               })

      :ok = HomeWidgets.mark_defaults_seeded(group_id)
      assert {:ok, _} = StillfailStations.register(tenant_id, group_id, device_id)
      assert {:ok, _} = StillfailStations.claim_workspace(tenant_id, group_id, device_id, "ws_acme")
      assert {:ok, true} = StillfailStations.has_claimed_workspace?(tenant_id, group_id)

      {:ok, layout} = HomeWidgets.get_layout(group_id)
      assert not is_nil(layout["defaults_seeded_at"])

      assert {:seeded, [monoid_widget]} =
               HomeOnboarding.reconcile_layout(ws, layout, Geo.default("US"),
                 stations: [
                   %{"id" => device_id, "connected" => true, "workspace" => %{"name" => "Acme"}}
                 ],
                 tasks: []
               )

      assert monoid_widget["seed_key"] == "app:monoid"
      assert monoid_widget["size"] == "medium"
      assert HomeOnboarding.ephemeral_unmodified?(monoid_widget)

      {:ok, layout2} = HomeWidgets.get_layout(group_id)
      assert :noop = HomeOnboarding.reconcile_layout(ws, layout2, Geo.default("US"))
    end

    test "deleting app:monoid writes dismissed_seed_keys and never resurrects on reconnect or reconcile" do
      {tenant_id, group_id, ws, device_id} = unique_ids()
      assert {:ok, _} = StillfailStations.register(tenant_id, group_id, device_id)
      assert {:ok, _} = StillfailStations.claim_workspace(tenant_id, group_id, device_id, "ws_acme")

      assert {:ok, [widget]} = HomeOnboarding.seed_monoid_if_connected(ws)
      assert {:ok, _} = HomeWidgets.delete_with_meta(group_id, widget["id"])

      {:ok, layout} = HomeWidgets.get_layout(group_id)
      assert "app:monoid" in layout["dismissed_seed_keys"]

      assert {:ok, []} = HomeOnboarding.seed_monoid_if_connected(ws)
      assert :noop = HomeOnboarding.reconcile_layout(ws, layout, Geo.default("US"))
    end

    test "disconnecting last stillfail station archives unedited card without dismissing so reconnecting re-seeds" do
      {tenant_id, group_id, ws, device_id} = unique_ids()
      assert {:ok, _} = StillfailStations.register(tenant_id, group_id, device_id)
      assert {:ok, _} = StillfailStations.claim_workspace(tenant_id, group_id, device_id, "ws_acme")

      assert {:ok, [widget]} = HomeOnboarding.seed_monoid_if_connected(ws)
      assert widget["seed_key"] == "app:monoid"

      assert {:ok, 0} = HomeOnboarding.cleanup_monoid_if_disconnected(ws)

      :ok = StillfailStations.remove(device_id)
      assert {:ok, 1} = HomeOnboarding.cleanup_monoid_if_disconnected(ws)

      {:ok, layout} = HomeWidgets.get_layout(group_id)
      refute Enum.any?(layout["widgets"], &(&1["seed_key"] == "app:monoid"))
      refute "app:monoid" in layout["dismissed_seed_keys"]

      assert {:ok, _} = StillfailStations.register(tenant_id, group_id, device_id <> "_2")

      assert {:ok, _} =
               StillfailStations.claim_workspace(tenant_id, group_id, device_id <> "_2", "ws_acme")

      assert {:ok, [reseeded]} = HomeOnboarding.seed_monoid_if_connected(ws)
      assert reseeded["seed_key"] == "app:monoid"
    end
  end

  describe "viewer isolation, personal-workspace alias gating, and ordering" do
    test "list_stillfail_for_viewer isolates teammates, scopes device alias strictly to its device_id, includes participants, and prioritizes only waiting-on-viewer" do
      {tenant_id, group_id, _ws, device_a} = unique_ids()
      device_b = device_a <> "_b"

      assert {:ok, _} = StillfailStations.register(tenant_id, group_id, device_a)

      assert {:ok, %{station: st_a}} =
               StillfailStations.claim_workspace(tenant_id, group_id, device_a, "ws_a")

      assert {:ok, _} = StillfailStations.register(tenant_id, group_id, device_b)

      assert {:ok, %{station: st_b}} =
               StillfailStations.claim_workspace(tenant_id, group_id, device_b, "ws_b")

      seed_stillfail_rows(st_a, device_a, [
        %{
          "thread" => "t-done",
          "task" => "Done task",
          "title" => "Finished migration",
          "status" => "done",
          "created_by" => "lin@example.com",
          "created_at" => 1_700_000_001_000,
          "last_activity_at" => 1_700_000_500_000,
          "attention" => "done"
        },
        %{
          "thread" => "t-need-other",
          "task" => "Waiting on someone else",
          "title" => "Waiting on teammate approval",
          "status" => "done",
          "created_by" => "lin@example.com",
          "waits_for" => ["other@example.com"],
          "created_at" => 1_700_000_001_500,
          "last_activity_at" => 1_700_000_990_000,
          "attention" => "need"
        },
        %{
          "thread" => "t-participant-only",
          "task" => "Participant thread",
          "title" => "Shared design review",
          "status" => "in_progress",
          "created_by" => "teammate@example.com",
          "participants" => ["lin@example.com"],
          "waits_for" => [],
          "created_at" => 1_700_000_002_000,
          "last_activity_at" => 1_700_000_450_000
        },
        %{
          "thread" => "t-alias-on-a",
          "task" => "Alias task on device A",
          "title" => "Build release artifact",
          "status" => "in_progress",
          "created_by" => "alias-owner@example.com",
          "created_at" => 1_700_000_002_500,
          "last_activity_at" => 1_700_000_400_000
        },
        %{
          "thread" => "t-failed",
          "task" => "Failed task",
          "title" => "Nightly benchmark",
          "status" => "done",
          "created_by" => "lin@example.com",
          "created_at" => 1_700_000_003_000,
          "last_activity_at" => 1_700_000_300_000,
          "attention" => "failed"
        },
        %{
          "thread" => "t-need-me",
          "task" => "Need task",
          "title" => "Approve staging deploy",
          "status" => "in_progress",
          "created_by" => "teammate@example.com",
          "waits_for" => ["lin@example.com"],
          "created_at" => 1_700_000_004_000,
          "last_activity_at" => 1_700_000_200_000,
          "attention" => "need",
          "note" => "Waiting on your sign-off",
          "url" => "https://app.monoid.build/o/ws/s/t-need"
        },
        %{
          "thread" => "t-other",
          "task" => "Teammate private task",
          "title" => "Secret teammate work",
          "status" => "in_progress",
          "created_by" => "teammate@example.com",
          "created_at" => 1_700_000_005_000,
          "last_activity_at" => 1_700_000_900_000,
          "attention" => "need"
        },
        %{
          "thread" => "t-archived",
          "task" => "Archived task",
          "title" => "Old archived thread",
          "status" => "archived",
          "created_by" => "lin@example.com",
          "created_at" => 1_700_000_006_000,
          "last_activity_at" => 1_700_000_999_000
        }
      ])

      # Device B has a row owned by alias-owner@example.com, which MUST NOT match device A's alias
      seed_stillfail_rows(st_b, device_b, [
        %{
          "thread" => "t-alias-on-b",
          "task" => "Alias task on device B",
          "title" => "Other device private session",
          "status" => "in_progress",
          "created_by" => "alias-owner@example.com",
          "created_at" => 1_700_000_002_600,
          "last_activity_at" => 1_700_000_800_000
        }
      ])

      assert [] == StationTaskIndex.list_stillfail_for_viewer(group_id, nil, %{}, 24)
      assert [] == StationTaskIndex.list_stillfail_for_viewer(group_id, "   ", %{}, 24)

      rows =
        StationTaskIndex.list_stillfail_for_viewer(
          group_id,
          "Lin@Example.com",
          %{device_a => "alias-owner@example.com"},
          24
        )

      # t-need-me is prioritized first; in_progress rows follow; failed ranks ahead of done/other;
      # t-participant-only is included; t-alias-on-b is NOT leaked across devices.
      assert Enum.map(rows, & &1.thread) == [
               "t-need-me",
               "t-participant-only",
               "t-alias-on-a",
               "t-failed",
               "t-need-other",
               "t-done"
             ]
    end

    test "persisted DB seed row contains zero personal session data and projection error falls back to empty template" do
      {tenant_id, group_id, ws, device_id} = unique_ids()
      assert {:ok, _} = StillfailStations.register(tenant_id, group_id, device_id)

      assert {:ok, %{station: st}} =
               StillfailStations.claim_workspace(tenant_id, group_id, device_id, "ws_secret")

      seed_stillfail_rows(st, device_id, [
        %{
          "thread" => "t-secret",
          "task" => "Confidential deal",
          "title" => "Confidential M&A Plan",
          "status" => "in_progress",
          "created_by" => "lin@example.com",
          "waits_for" => ["lin@example.com"],
          "attention" => "need",
          "note" => "Private note",
          "url" => "https://app.monoid.build/o/ws/st/secret",
          "created_at" => 1_700_000_001_000,
          "last_activity_at" => 1_700_000_500_000
        }
      ])

      assert {:ok, [seeded]} =
               HomeOnboarding.seed_monoid_if_connected(ws,
                 user: %{"id" => "usr_lin", "email" => "lin@example.com"}
               )

      # Raw persisted row in DB must never contain personal titles, URLs, or counts
      assert {:ok, raw_db_row} = HomeWidgets.get(group_id, seeded["id"])
      encoded = Jason.encode!(raw_db_row["ui_payload"])
      refute encoded =~ "Confidential M&A Plan"
      refute encoded =~ "app.monoid.build/o/ws/st/secret"
      assert raw_db_row["state_json"]["sessionCount"] == 0
      assert raw_db_row["state_json"]["needsYou"] == 0

      # If live projection raises (with a real viewer), project_widget's outer rescue
      # falls back to empty neutral template (never stale DB payload/url/state)
      stale_row =
        raw_db_row
        |> put_in(["ui_payload", "summary"], "STALE PERSONAL LEAK")
        |> put_in(["ui_payload", "view", "children"], [
          %{
            "type" => "list",
            "items" => [
              %{
                "title" => "Secret Stale Title",
                "action" => %{"openUrl" => "https://app.monoid.build/o/ws/st/stale"}
              }
            ]
          }
        ])
        |> put_in(["state_json", "needsYou"], 9)

      projected =
        HomeOnboarding.project_widget(stale_row, nil,
          group_id: group_id,
          user: %{"id" => "usr_lin", "email" => "lin@example.com"},
          stations_fetcher: fn _gid -> raise "boom" end
        )

      projected_json = Jason.encode!(projected["ui_payload"])
      refute projected_json =~ "STALE PERSONAL LEAK"
      refute projected_json =~ "Secret Stale Title"
      refute projected_json =~ "app.monoid.build/o/ws/st/stale"
      assert projected["state_json"]["sessionCount"] == 0
      assert projected["state_json"]["needsYou"] == 0
    end

    test "DELETE followed by Undo restore POST never persists viewer A personal payload or synthetic hwg_ ui_ref into shared DB row" do
      {tenant_id, group_id, ws, device_id} = unique_ids()
      assert {:ok, _} = StillfailStations.register(tenant_id, group_id, device_id)

      assert {:ok, %{station: st}} =
               StillfailStations.claim_workspace(tenant_id, group_id, device_id, "ws_undo")

      seed_stillfail_rows(st, device_id, [
        %{
          "thread" => "t-a",
          "task" => "A private",
          "title" => "Viewer A Secret Roadmap",
          "status" => "in_progress",
          "created_by" => "alice@example.com",
          "waits_for" => ["alice@example.com"],
          "attention" => "need",
          "url" => "https://app.monoid.build/o/ws/st/alice-only",
          "created_at" => 1_700_000_001_000,
          "last_activity_at" => 1_700_000_500_000
        }
      ])

      assert {:ok, [seeded]} = HomeOnboarding.seed_monoid_if_connected(ws)
      widget_id = seeded["id"]

      # Delete the preset card
      assert {:ok, _} = HomeWidgets.delete_with_meta(group_id, widget_id)

      # Simulate a client Undo restore echoing Viewer A's projected payload + state
      alice_projected =
        Monoid.build_widget_spec(group_id,
          stations: [%{"id" => device_id, "connected" => true, "workspace" => %{"name" => "Acme"}}],
          user: %{"id" => "usr_alice", "email" => "alice@example.com"}
        )

      assert {:ok, restored} =
               HomeWidgets.create(group_id, %{
                 "id" => widget_id,
                 "kind" => "custom_ui",
                 "size" => "medium",
                 "title" => "Monoid",
                 "phase" => "pinned",
                 "ui_payload" => alice_projected["ui_payload"],
                 "state_json" => alice_projected["state_json"]
               })

      assert restored["id"] == widget_id

      # Inspect raw persisted Postgres row directly: zero personal data from Viewer A
      raw_row = SalixStore.Repo.get!(HomeWidgets.Row, widget_id)
      raw_json = Jason.encode!(raw_row.ui_payload)
      refute raw_json =~ "Viewer A Secret Roadmap"
      refute raw_json =~ "alice-only"
      assert raw_row.ui_ref == nil
      assert raw_row.state_json["needsYou"] == 0
      assert raw_row.state_json["sessionCount"] == 0

      # Viewer B projecting the restored widget sees only Viewer B's own data (0 sessions)
      bob_view =
        HomeOnboarding.project_widget(restored, nil,
          group_id: group_id,
          stations: [%{"id" => device_id, "connected" => true, "workspace" => %{"name" => "Acme"}}],
          user: %{"id" => "usr_bob", "email" => "bob@example.com"}
        )

      refute Jason.encode!(bob_view["ui_payload"]) =~ "Viewer A Secret Roadmap"
      assert bob_view["state_json"]["sessionCount"] == 0
    end

    test "reconcile_layout compensates and archives untouched app:monoid on first load without skipping default onboarding cards" do
      {tenant_id, owner_group, _ws_owner, device_id} = unique_ids()
      borrowing_group = Ids.new_group_id(tenant_id)
      ws_borrow = %{"id" => "wsp_borrow_#{SystemsRuntime.Proc.unique_integer([:positive])}", "default_group_id" => borrowing_group}

      assert {:ok, _} = StillfailStations.register(tenant_id, owner_group, device_id)
      assert {:ok, _} = StillfailStations.claim_workspace(tenant_id, owner_group, device_id, "ws_shared")
      assert {:ok, _} = StillfailStations.link_shared(tenant_id, borrowing_group, owner_group, device_id, "ws_shared")

      # Deliberately do NOT stamp defaults_seeded_at so first-read compensation is exercised
      assert {:ok, [seeded]} = HomeOnboarding.seed_monoid_if_connected(ws_borrow)
      assert seeded["seed_key"] == "app:monoid"

      # Isolate removal observers to deterministically simulate a missed notification
      prev_observers = SystemsRuntime.get_env(:salix_store, :stillfail_removal_observers, [])
      SystemsRuntime.put_env(:salix_store, :stillfail_removal_observers, [])

      on_exit(fn ->
        SystemsRuntime.put_env(:salix_store, :stillfail_removal_observers, prev_observers)
      end)

      # Remove owning station (cascades borrowing link)
      :ok = StillfailStations.remove(device_id)

      # Layout read reconciles: archives stale untouched card without dismissing AND still seeds default cards
      {:ok, layout_before} = HomeWidgets.get_layout(borrowing_group)
      assert is_nil(layout_before["defaults_seeded_at"])
      assert Enum.any?(layout_before["widgets"], &(&1["seed_key"] == "app:monoid"))

      assert {:seeded, inserted} =
               HomeOnboarding.reconcile_layout(ws_borrow, layout_before, Geo.default("US"),
                 installed_plugin_ids: [],
                 fetcher: fn _geo, _opts -> {:error, :offline} end
               )

      assert Enum.any?(inserted, &(&1["seed_key"] == "default:weather"))
      assert Enum.any?(inserted, &(&1["seed_key"] == "default:next_holiday"))

      {:ok, layout_after} = HomeWidgets.get_layout(borrowing_group)
      refute Enum.any?(layout_after["widgets"], &(&1["seed_key"] == "app:monoid"))
      refute "app:monoid" in layout_after["dismissed_seed_keys"]
      assert Enum.any?(layout_after["widgets"], &(&1["seed_key"] == "default:weather"))
      assert Enum.any?(layout_after["widgets"], &(&1["seed_key"] == "default:next_holiday"))
    end

    test "summary_and_recent_stillfail_for_viewer counts 25+ needs_you accurately, ignores NULL attention, and prevents 24 old failed rows from drowning out running sessions" do
      {tenant_id, group_id, _ws, device_id} = unique_ids()
      assert {:ok, _} = StillfailStations.register(tenant_id, group_id, device_id)

      assert {:ok, %{station: st}} =
               StillfailStations.claim_workspace(tenant_id, group_id, device_id, "ws_scale")

      need_rows =
        for i <- 1..25 do
          %{
            "thread" => "t-need-#{i}",
            "task" => "Need #{i}",
            "title" => "Need item #{i}",
            "status" => "in_progress",
            "created_by" => "lin@example.com",
            "waits_for" => ["lin@example.com"],
            "attention" => "need",
            "created_at" => 1_700_000_000_000 + i,
            "last_activity_at" => 1_700_000_000_000 + i
          }
        end

      null_attention_row = %{
        "thread" => "t-null-attn",
        "task" => "Null attn",
        "title" => "No attention flag",
        "status" => "done",
        "created_by" => "lin@example.com",
        "waits_for" => ["lin@example.com"],
        "attention" => nil,
        "created_at" => 1_700_000_900_000,
        "last_activity_at" => 1_700_000_900_000
      }

      seed_stillfail_rows(st, device_id, [null_attention_row | need_rows])

      summary =
        StationTaskIndex.summary_and_recent_stillfail_for_viewer(
          group_id,
          "lin@example.com",
          %{},
          8
        )

      assert summary.needs_you == 25
      assert summary.total == 26
      assert length(summary.items) == 8
      refute Enum.any?(summary.items, &(&1.thread == "t-null-attn"))

      # End-to-end projection against real Postgres must report full count 25
      projected_25 =
        Monoid.build_widget_spec(group_id,
          stations: [%{"id" => device_id, "connected" => true, "workspace" => %{"name" => "Acme"}}],
          user: %{"id" => "usr_lin", "email" => "lin@example.com"},
          locale: "en"
        )

      assert projected_25["state_json"]["needsYou"] == 25
      assert projected_25["state_json"]["sessionCount"] == 26

      # 24 old failed rows + 2 new running rows -> running=2 and both running rows appear first
      failed_rows =
        for i <- 1..24 do
          %{
            "thread" => "t-fail-#{i}",
            "task" => "Fail #{i}",
            "title" => "Old failure #{i}",
            "status" => "done",
            "created_by" => "lin@example.com",
            "attention" => "failed",
            "created_at" => 1_700_000_100_000 + i,
            "last_activity_at" => 1_700_000_100_000 + i
          }
        end

      running_rows =
        for i <- 1..2 do
          %{
            "thread" => "t-run-#{i}",
            "task" => "Run #{i}",
            "title" => "Active run #{i}",
            "status" => "in_progress",
            "created_by" => "lin@example.com",
            "created_at" => 1_700_000_500_000 + i,
            "last_activity_at" => 1_700_000_500_000 + i
          }
        end

      seed_stillfail_rows(st, device_id, failed_rows ++ running_rows)

      summary2 =
        StationTaskIndex.summary_and_recent_stillfail_for_viewer(
          group_id,
          "lin@example.com",
          %{},
          8
        )

      assert summary2.running == 2
      assert summary2.failed == 24
      assert Enum.take(Enum.map(summary2.items, & &1.thread), 2) == ["t-run-2", "t-run-1"]

      projected_run =
        Monoid.build_widget_spec(group_id,
          stations: [%{"id" => device_id, "connected" => true, "workspace" => %{"name" => "Acme"}}],
          user: %{"id" => "usr_lin", "email" => "lin@example.com"},
          locale: "en"
        )

      assert projected_run["state_json"]["running"] == 2
      [_, %{"items" => projected_items}] = projected_run["ui_payload"]["view"]["children"]
      assert length(projected_items) == 8
      assert Enum.take(Enum.map(projected_items, & &1["title"]), 2) == ["Active run 2", "Active run 1"]
    end

    test "DynamicUIView normalizes stillfail icons, HomeWidgets persists monoid, and Monoid maps needs_review" do
      for raw <- ["monoid", "stillfail", "still.fail", "STILL.FAIL"] do
        raw_view = %{
          "type" => "surface",
          "title" => "Monoid",
          "icon" => raw,
          "children" => []
        }

        assert :ok = DynamicUIView.validate(raw_view, %{})

        completed = DynamicUIView.complete(raw_view)
        assert completed["icon"] == "monoid"
        assert :ok = DynamicUIView.validate(completed, %{})
      end

      {_tenant_id, group_id, _ws, _device_id} = unique_ids()

      assert {:ok, created} =
               HomeWidgets.create(group_id, %{
                 "kind" => "custom_ui",
                 "title" => "Legacy Icon Card",
                 "ui_payload" => %{
                   "version" => 5,
                   "summary" => "Legacy icon",
                   "view" => %{
                     "type" => "surface",
                     "title" => "Legacy",
                     "icon" => "stillfail",
                     "children" => []
                   },
                   "state" => %{}
                 }
               })

      assert created["ui_payload"]["view"]["icon"] == "monoid"
      assert {:ok, fetched} = HomeWidgets.get(group_id, created["id"])
      assert fetched["ui_payload"]["view"]["icon"] == "monoid"

      spec =
        Monoid.build_widget_spec_from_data(
          [%{"id" => "dev_1", "connected" => true, "workspace" => %{"name" => "Acme"}}],
          [
            %{
              device_id: "dev_1",
              title: "Review PR",
              status: "needs_review",
              attention: nil,
              waits_for: [],
              url: "https://user:pass@app.monoid.build/o/ws/st/1",
              last_activity_at: 1_798_692_000_000
            }
          ],
          locale: "en",
          viewer_email: "lin@example.com"
        )

      assert :ok = DynamicUIView.validate(spec["ui_payload"]["view"], spec["ui_payload"]["state"])
      [_, %{"items" => [item]}] = spec["ui_payload"]["view"]["children"]
      assert item["status"] == "todo"
      refute Map.has_key?(item, "action")
    end

    test "shared/team workspace never exposes station owner_email alias to members or owner" do
      {tenant_id, group_id, _ws, device_id} = unique_ids()
      assert {:ok, _} = StillfailStations.register(tenant_id, group_id, device_id)

      assert {:ok, %{station: st}} =
               StillfailStations.claim_workspace(tenant_id, group_id, device_id, "ws_team")

      seed_stillfail_rows(st, device_id, [
        %{
          "thread" => "t-owner-alias",
          "task" => "Owner alias session",
          "title" => "Owner private session",
          "status" => "in_progress",
          "created_by" => "station-owner@example.com",
          "created_at" => 1_700_000_001_000,
          "last_activity_at" => 1_700_000_500_000
        }
      ])

      stations = [
        %{
          "id" => device_id,
          "connected" => true,
          "owner_email" => "station-owner@example.com",
          "workspace" => %{"name" => "Team Lab"}
        }
      ]

      shared_ws = %{
        "id" => "ws_shared",
        "kind" => "standard",
        "owner_user_id" => "usr_owner",
        "members" => [%{"user_id" => "usr_owner"}, %{"user_id" => "usr_member"}]
      }

      team_ws = %{
        "id" => "ws_team",
        "kind" => "team",
        "owner_user_id" => "usr_owner",
        "members" => [%{"user_id" => "usr_owner"}]
      }

      personal_ws = %{
        "id" => "ws_personal",
        "kind" => "standard",
        "owner_user_id" => "usr_owner",
        "members" => [%{"user_id" => "usr_owner"}]
      }

      # Member in shared workspace must NOT see owner's alias session
      shared_spec =
        Monoid.build_widget_spec(group_id,
          stations: stations,
          workspace: shared_ws,
          user: %{"id" => "usr_member", "email" => "member@example.com"},
          locale: "en"
        )

      assert shared_spec["state_json"]["sessionCount"] == 0

      # Team workspace also fails closed
      team_spec =
        Monoid.build_widget_spec(group_id,
          stations: stations,
          workspace: team_ws,
          user: %{"id" => "usr_owner", "email" => "lin@example.com"},
          locale: "en"
        )

      assert team_spec["state_json"]["sessionCount"] == 0

      # Sole owner of personal standard workspace receives their bound device alias
      personal_spec =
        Monoid.build_widget_spec(group_id,
          stations: stations,
          workspace: personal_ws,
          user: %{"id" => "usr_owner", "email" => "lin@example.com"},
          locale: "en"
        )

      assert personal_spec["state_json"]["sessionCount"] == 1
    end

    test "renders valid zh-CN and en DynamicUIView and does not miscount attention=need waiting on others" do
      stations = [
        %{
          "id" => "dev_1",
          "connected" => true,
          "workspace_id" => "ws_1",
          "workspace" => %{"name" => "Acme Lab", "station_count" => 3}
        }
      ]

      tasks = [
        %{
          device_id: "dev_1",
          title: "Waiting on colleague reply",
          status: "done",
          attention: "need",
          waits_for: ["colleague@example.com"],
          note: "Colleague to confirm",
          last_activity_at: 1_798_692_900_000,
          url: "https://app.monoid.build/o/ws/st/c-other"
        },
        %{
          device_id: "dev_1",
          title: "Approve staging rollout",
          status: "in_progress",
          attention: "need",
          waits_for: ["lin@example.com"],
          note: "Need approval before promoting build",
          last_activity_at: 1_798_692_000_000,
          url: "https://app.monoid.build/o/ws/st/c-1"
        },
        %{
          device_id: "dev_1",
          title: "Run nightly perf regression",
          status: "in_progress",
          attention: nil,
          waits_for: [],
          note: nil,
          last_activity_at: 1_798_691_000_000,
          url: "https://app.monoid.build/o/ws/st/c-2"
        },
        %{
          device_id: "dev_1",
          title: "Fix flaky CI shard",
          status: "done",
          attention: "failed",
          waits_for: [],
          note: "Timeout in integration step",
          last_activity_at: 1_798_690_000_000,
          url: "javascript:alert(1)"
        },
        %{
          device_id: "dev_1",
          title: "Fifth expanded-only session",
          status: "done",
          attention: "done",
          waits_for: [],
          note: nil,
          last_activity_at: 1_798_688_000_000,
          url: nil
        }
      ]

      zh_spec =
        Monoid.build_widget_spec_from_data(stations, tasks,
          locale: "zh-CN",
          viewer_email: "lin@example.com"
        )

      en_spec =
        Monoid.build_widget_spec_from_data(stations, tasks,
          locale: "en",
          viewer_email: "lin@example.com"
        )

      for spec <- [zh_spec, en_spec] do
        view = spec["ui_payload"]["view"]
        state = spec["ui_payload"]["state"]
        assert :ok = DynamicUIView.validate(view, state)
        assert view["icon"] == "monoid"
        refute Map.has_key?(view, "status")
        # Only c-1 waits on lin@example.com; c-other (waiting on colleague) is NOT counted in needsYou
        assert state["needsYou"] == 1

        [metric, list] = view["children"]
        assert metric["when"] == "$size=small"
        assert metric["value"] == "1"
        assert list["type"] == "list"
        assert length(list["items"]) == 5

        items = list["items"]
        assert Enum.at(items, 0)["title"] == "Approve staging rollout"
        assert Enum.at(items, 0)["status"] == "waiting"
        assert Enum.at(items, 0)["tone"] == "warning"

        assert Enum.at(items, 0)["action"] == %{
                 "openUrl" => "https://app.monoid.build/o/ws/st/c-1"
               }

        # In-progress is 2nd (after waiting-on-viewer)
        assert Enum.at(items, 1)["title"] == "Run nightly perf regression"
        # Failed row has javascript: URL stripped
        failed_item = Enum.find(items, &(&1["title"] == "Fix flaky CI shard"))
        refute Map.has_key?(failed_item, "action")

        # Waiting-on-colleague row is NOT promoted and NOT marked warning
        colleague_item = Enum.find(items, &(&1["title"] == "Waiting on colleague reply"))
        assert colleague_item["status"] == "todo"
        refute Map.has_key?(colleague_item, "tone")

        assert Enum.at(items, 3)["when"] == "$size=large|expanded|chat"
        assert Enum.at(items, 4)["when"] == "$size=expanded|chat"
      end

      assert zh_spec["ui_payload"]["view"]["meta"] == "Acme Lab"
      assert en_spec["ui_payload"]["view"]["meta"] == "Acme Lab"

      offline_spec =
        Monoid.build_widget_spec_from_data(
          [%{"id" => "dev_1", "connected" => false, "workspace" => %{"name" => "Acme Lab"}}],
          [],
          locale: "zh-CN",
          viewer_email: "lin@example.com"
        )

      assert :ok =
               DynamicUIView.validate(
                 offline_spec["ui_payload"]["view"],
                 offline_spec["ui_payload"]["state"]
               )

      refute Map.has_key?(offline_spec["ui_payload"]["view"], "status")
      assert offline_spec["ui_payload"]["view"]["meta"] == "Acme Lab · 离线"
      # Single workspace named "Monoid" online has meta == nil -> summary must never have empty "()" or trailing "— "
      monoid_named_stations = [
        %{"id" => "dev_1", "connected" => true, "workspace" => %{"name" => "Monoid"}}
      ]

      for loc <- ["zh-CN", "en"] do
        empty_spec =
          Monoid.build_widget_spec_from_data(monoid_named_stations, [],
            locale: loc,
            viewer_email: "lin@example.com"
          )

        refute Map.has_key?(empty_spec["ui_payload"]["view"], "meta")
        refute empty_spec["ui_payload"]["summary"] =~ "()"
        refute String.ends_with?(empty_spec["ui_payload"]["summary"], "— ")

        active_spec =
          Monoid.build_widget_spec_from_data(monoid_named_stations, tasks,
            locale: loc,
            viewer_email: "lin@example.com"
          )

        refute Map.has_key?(active_spec["ui_payload"]["view"], "meta")
        refute active_spec["ui_payload"]["summary"] =~ "()"
        refute String.ends_with?(active_spec["ui_payload"]["summary"], "— ")
      end
    end

    test "borrowing group linked via StillfailStations.link_shared reads owner tasks, sync time, and page_group" do
      {tenant_id, owner_group, _ws_owner, device_id} = unique_ids()
      borrowing_group = Ids.new_group_id(tenant_id)

      assert {:ok, _} = StillfailStations.register(tenant_id, owner_group, device_id)

      assert {:ok, %{station: st}} =
               StillfailStations.claim_workspace(tenant_id, owner_group, device_id, "ws_shared_1")

      assert {:ok, _} =
               StillfailStations.link_shared(
                 tenant_id,
                 borrowing_group,
                 owner_group,
                 device_id,
                 "ws_shared_1"
               )

      seed_stillfail_rows(st, device_id, [
        %{
          "thread" => "t-shared-need",
          "task" => "Shared Need",
          "title" => "Approve shared deployment",
          "status" => "in_progress",
          "created_by" => "lin@example.com",
          "waits_for" => ["lin@example.com"],
          "attention" => "need",
          "created_at" => 1_700_000_001_000,
          "last_activity_at" => 1_700_000_500_000
        },
        %{
          "thread" => "t-shared-fail",
          "task" => "Shared Fail",
          "title" => "Failed job",
          "status" => "done",
          "created_by" => "lin@example.com",
          "attention" => "failed",
          "created_at" => 1_700_000_001_000,
          "last_activity_at" => 1_700_000_100_000
        },
        %{
          "thread" => "t-shared-done",
          "task" => "Shared Done",
          "title" => "Newer completed job",
          "status" => "done",
          "created_by" => "lin@example.com",
          "attention" => "done",
          "created_at" => 1_700_000_001_000,
          "last_activity_at" => 1_700_000_900_000
        }
      ])

      summary =
        StationTaskIndex.summary_and_recent_stillfail_for_viewer(
          borrowing_group,
          "lin@example.com",
          %{},
          8
        )

      assert summary.needs_you == 1
      assert summary.failed == 1
      assert summary.total == 3
      # Order: waiting (t-shared-need) -> failed (t-shared-fail) -> newer done (t-shared-done)
      assert Enum.map(summary.items, & &1.thread) == [
               "t-shared-need",
               "t-shared-fail",
               "t-shared-done"
             ]

      # Borrowing group inherits owner's index_synced_at
      assert {:ok, sync_map} = StationTaskIndex.stillfail_sync_times(borrowing_group)
      assert is_integer(sync_map[device_id]) and sync_map[device_id] > 0

      # page_group with source="stillfail" returns owning station rows + trims waits_for
      {rows, false} =
        StationTaskIndex.page_group(borrowing_group,
          source: "stillfail",
          waits_for: "  LIN@EXAMPLE.COM  "
        )

      assert Enum.map(rows, & &1.thread) == ["t-shared-need"]
    end

    test "PATCH on untouched app:monoid strips personal state_json counters, Undo clears dismissed_seed_keys, and seed_refresh_spec covers app:monoid" do
      {_tenant_id, group_id, ws, _device_id} = unique_ids()

      assert {:ok, [seeded]} = HomeOnboarding.seed_monoid_if_connected(ws, monoid_connected?: true)
      widget_id = seeded["id"]

      # PATCH with personal counters only merges allowlisted system keys (kept)
      assert {:ok, patched} =
               HomeWidgets.update(group_id, widget_id, %{
                 "state_json" => %{
                   "kept" => true,
                   "needsYou" => 99,
                   "running" => 7,
                   "sessionCount" => 42
                 }
               })

      assert patched["state_json"]["kept"] == true
      assert patched["state_json"]["needsYou"] in [nil, 0]
      assert patched["state_json"]["sessionCount"] in [nil, 0]

      # Delete records dismissed_seed_keys; Undo unarchive clears dismissed_seed_keys
      assert {:ok, _} = HomeWidgets.delete_with_meta(group_id, widget_id)
      {:ok, layout_del} = HomeWidgets.get_layout(group_id)
      assert "app:monoid" in layout_del["dismissed_seed_keys"]

      assert {:ok, _restored} =
               HomeWidgets.create(group_id, %{
                 "id" => widget_id,
                 "space_id" => seeded["space_id"],
                 "kind" => "custom_ui",
                 "size" => "medium",
                 "title" => "Monoid",
                 "phase" => "pinned"
               })

      {:ok, layout_restored} = HomeWidgets.get_layout(group_id)
      refute "app:monoid" in layout_restored["dismissed_seed_keys"]

      # Edited app:monoid (view_rev > 1) keeps custom state_json on PATCH
      assert {:ok, edited} =
               HomeWidgets.update(group_id, widget_id, %{
                 "ui_payload" => %{
                   "version" => 5,
                   "summary" => "Custom",
                   "view" => %{"type" => "surface", "title" => "Custom", "children" => []},
                   "state" => %{"customKey" => "keep-me"}
                 },
                 "state_json" => %{"customKey" => "keep-me"}
               })

      assert edited["view_rev"] == 2
      assert edited["state_json"]["customKey"] == "keep-me"

      # seed_refresh_spec covers app:monoid
      assert {:ok, spec} = HomeOnboarding.seed_refresh_spec("app:monoid", locale: "en")
      assert spec.seed_key == "app:monoid"
      assert spec.request =~ "station_task.list"

      # DynamicUIView.Level4 normalizes still-fail icon aliases to monoid
      assert {:ok, level4_view} =
               DynamicUIView.Level4.validate(
                 %{
                   "type" => "surface",
                   "title" => "Monoid",
                   "children" => [%{"type" => "text", "text" => "ok"}]
                 },
                 %{}
               )

      assert level4_view["type"] == "surface"
    end
  end
end
