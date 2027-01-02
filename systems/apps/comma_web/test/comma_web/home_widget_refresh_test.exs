defmodule CommaWeb.HomeWidgetRefreshTest do
  use ExUnit.Case, async: false

  alias Comma.HomeOnboarding.Holidays
  alias CommaWeb.HomeWidgetRefresh
  alias SalixAgent.Tools.HomeWidgets, as: HomeWidgetsTool
  alias SalixStore.{HomeEvents, HomeSpaces, HomeWidgets, Loops}

  setup do
    if SystemsRuntime.Proc.whereis(HomeWidgetRefresh) == nil do
      start_supervised!(HomeWidgetRefresh)
    end

    group_id = "grp_refresh_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    {:ok, space} = HomeSpaces.get_default(group_id)

    workspace = %{
      "id" => "ws_#{group_id}",
      "default_group_id" => group_id,
      "router_agent_id" => "agt_router_#{group_id}"
    }

    user = %{"id" => "usr_test_1"}

    %{group_id: group_id, space: space, workspace: workspace, user: user}
  end

  test "classify_widget trims whitespace for loop_id, builtin_type, and recognizes PR 20 seed_key" do
    assert HomeWidgetRefresh.classify_widget(%{"loop_id" => "  ", "builtin_type" => "  "}) ==
             :custom

    assert HomeWidgetRefresh.classify_widget(%{"loop_id" => " loop_1 "}) == {:loop, "loop_1"}

    assert HomeWidgetRefresh.classify_widget(%{"seed_key" => "default:weather"}) ==
             {:onboarding, "default:weather"}

    assert HomeWidgetRefresh.classify_widget(%{"seed_key" => "default:next_holiday"}) ==
             {:onboarding, "default:next_holiday"}

    assert HomeWidgetRefresh.classify_widget(%{"builtin_type" => " meetings "}) ==
             {:builtin, "meetings"}
  end

  test "bound Loop widget triggers zero-LLM immediate tick and deduplicates concurrent clicks", %{
    group_id: group_id,
    space: space,
    workspace: workspace,
    user: user
  } do
    loop_id = "loop_abc_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    now = SystemsClock.system_time(:millisecond)

    assert {:ok, _} =
             Loops.create(%{
               "id" => loop_id,
               "agent_id" => "agt_loop_#{loop_id}",
               "tenant_id" => "ten_refresh_test",
               "group_id" => group_id,
               "session_id" => "ses_loop_#{loop_id}",
               "name" => "PR Watcher Loop",
               "trigger" => %{"every_minutes" => 5},
               "status" => "active",
               "incarnation" => 1,
               "config" => %{"supports_widget_refresh" => true},
               "checkpoint" => %{},
               "created_at" => now,
               "updated_at" => now
             })

    {:ok, widget} =
      HomeWidgets.create(group_id, %{
        "space_id" => space["id"],
        "kind" => "custom_ui",
        "title" => "PR Watcher",
        "loop_id" => loop_id
      })

    # First: exercise the REAL unmocked SalixAgent.Loops.poke_event/3 contract.
    # Because no Spinfoam object is resident in this unit test, poke_event returns
    # {:error, :not_resident} with ZERO Postgres pending_events writes and falls back
    # to silent background refresh cleanly.
    assert {:ok, :queued, fallback_body} =
             HomeWidgetRefresh.refresh(workspace, widget["id"],
               user: user,
               deliver_fn: fn _, payload, _ ->
                 send(self(), {:fallback_prompt, payload.content})
                 {:ok, :created}
               end,
               now_ms: 1_700_000_000_000
             )

    assert fallback_body["status"] == "queued"
    assert fallback_body["mode"] == "background"
    assert fallback_body["deduped"] == false
    assert HomeWidgetRefresh.inflight?(group_id, widget["id"], 1_700_000_000_100)
    assert_received {:fallback_prompt, prompt_text}
    assert String.contains?(prompt_text, loop_id)
    {:ok, untouched_loop} = Loops.get(loop_id)
    assert (untouched_loop["pending_events"] || %{}) == %{}

    # Second concurrent click is coalesced without calling trigger again
    parent = self()

    trigger_fn = fn got_group_id, got_loop_id, event ->
      send(parent, {:loop_triggered, got_group_id, got_loop_id, event})
      {:ok, :poked}
    end

    assert {:ok, :in_progress, body2} =
             HomeWidgetRefresh.refresh(workspace, widget["id"],
               loop_trigger: trigger_fn,
               now_ms: 1_700_000_005_000
             )

    assert body2["status"] == "in_progress"
    assert body2["deduped"] == true
    refute_received {:loop_triggered, _, _, _}

    # Expired lock is atomically taken over via select_replace CAS and passes ephemeral event envelope
    assert {:ok, :queued, body3} =
             HomeWidgetRefresh.refresh(workspace, widget["id"],
               loop_trigger: trigger_fn,
               now_ms: 1_700_000_070_000
             )

    assert body3["mode"] == "loop"
    assert body3["loop_id"] == loop_id
    assert body3["deduped"] == false

    assert_received {:loop_triggered, ^group_id, ^loop_id,
                     %{
                       "event_id" => "widget_refresh:" <> _,
                       "topic" => "home_widget.refresh",
                       "payload" => %{
                         "widget_id" => wid,
                         "source" => "home_widget_refresh",
                         "ephemeral" => true
                       }
                     }}

    assert wid == widget["id"]

    # PubSub broadcast clears inflight state AND unsubscribes idle group (no PubSub leak)
    HomeEvents.broadcast(group_id, "widget.updated", %{
      "workspace_id" => group_id,
      "widget_id" => widget["id"]
    })

    # Synchronize with GenServer mailbox
    state = :sys.get_state(HomeWidgetRefresh)
    refute HomeWidgetRefresh.inflight?(group_id, widget["id"], 1_700_000_070_100)
    refute MapSet.member?(state.subscribed_groups, group_id)
  end

  test "manual weather refresh respects nested locale when top-level options are absent",
       %{group_id: group, workspace: workspace} do
    geo = Comma.HomeOnboarding.Geo.default("US")
    offline = fn _ -> {:error, :offline} end
    spec = Comma.HomeOnboarding.Weather.build_widget_spec(geo, fetcher: offline)
    {:ok, [card]} = HomeWidgets.seed_widgets(group, [spec])

    assert {:ok, :refreshed, body} =
             HomeWidgetRefresh.refresh(workspace, card["id"],
               lazy_geo: geo,
               weather_opts: [locale: "zh-CN", fetcher: offline]
             )

    assert body["widget"]["title"] == geo.city <> "天气"
  end

  test "PR 20 default:next_holiday and default:weather onboarding widgets refresh synchronously with 0 LLM",
       %{
         group_id: group_id,
         workspace: workspace
       } do
    geo = %{country: "US", city: "San Francisco", lat: 37.7749, lon: -122.4194, locale: "en"}
    seed_spec = Holidays.build_widget_spec(geo, ~U[2026-01-01 00:00:00Z])
    {:ok, [holiday_widget]} = HomeWidgets.seed_widgets(group_id, [seed_spec])

    assert {:ok, :refreshed, body} =
             HomeWidgetRefresh.refresh(workspace, holiday_widget["id"],
               lazy_geo: fn -> geo end,
               now_ms: 1_700_000_100_000
             )

    assert body["status"] == "refreshed"
    assert body["mode"] == "onboarding"
    assert body["widget"]["id"] == holiday_widget["id"]
    assert body["widget"]["revision"] > holiday_widget["revision"]
    assert is_map(body["widget"]["ui_payload"])
    refute HomeWidgetRefresh.inflight?(group_id, holiday_widget["id"], 1_700_000_100_100)
  end

  test "custom widget delivers synchronously via standard SalixAgent.deliver/3 contract and clears on failure",
       %{
         group_id: group_id,
         space: space,
         workspace: workspace,
         user: user
       } do
    {:ok, widget} =
      HomeWidgets.create(group_id, %{
        "space_id" => space["id"],
        "kind" => "custom_ui",
        "title" => "Release Tracker"
      })

    parent = self()

    deliver_ok = fn agent_id, payload, delivery_opts ->
      send(parent, {:delivered, agent_id, payload, delivery_opts})
      {:ok, :queued}
    end

    assert {:ok, :queued, body} =
             HomeWidgetRefresh.refresh(workspace, widget["id"],
               user: user,
               deliver_fn: deliver_ok,
               now_ms: 1_700_000_200_000
             )

    assert body["status"] == "queued"
    assert body["mode"] == "background"

    assert_received {:delivered, agent_id, payload, delivery_opts}
    assert agent_id == workspace["router_agent_id"]
    assert payload.kind == "schedule"
    assert payload.role == "user"
    assert payload.source_sent_at_ms == 1_700_000_200_000
    assert payload.content =~ "Attached text from home_widget:"
    assert payload.content =~ "> target_widget_id: #{widget["id"]}"
    assert payload.content =~ "> widget_action: refresh"
    assert is_map(payload[:trusted_origin])

    assert delivery_opts[:source_message_id] ==
             "widget_refresh:#{widget["id"]}:rev#{widget["revision"]}:#{div(1_700_000_200_000, 15_000)}"

    assert delivery_opts[:session_check] == :staging
    assert delivery_opts[:create] == false
    assert delivery_opts[:surface] == "comma"

    # Failure clears inflight immediately and returns error honestly
    HomeWidgetRefresh.clear(group_id, widget["id"])
    deliver_fail = fn _agent_id, _payload, _opts -> {:error, :agent_not_found} end

    assert {:error, :agent_not_found} =
             HomeWidgetRefresh.refresh(workspace, widget["id"],
               user: user,
               deliver_fn: deliver_fail,
               now_ms: 1_700_000_201_000
             )

    refute HomeWidgetRefresh.inflight?(group_id, widget["id"], 1_700_000_201_100)
  end

  test "real SalixAgent.deliver/3 contract without mocking rejects missing agent cleanly (no swallowed Task error)",
       %{
         group_id: group_id,
         space: space,
         workspace: workspace,
         user: user
       } do
    {:ok, widget} =
      HomeWidgets.create(group_id, %{
        "space_id" => space["id"],
        "kind" => "custom_ui",
        "title" => "Unmocked Contract Widget"
      })

    # Calling real SalixAgent.deliver/3 with no_wake: true on a nonexistent agent
    # must fail synchronously (not return false 202) and clear inflight state.
    result =
      HomeWidgetRefresh.refresh(workspace, widget["id"],
        user: user,
        no_wake: true,
        now_ms: 1_700_000_250_000
      )

    assert match?({:error, _}, result)
    refute HomeWidgetRefresh.inflight?(group_id, widget["id"], 1_700_000_250_100)
  end

  test "cross-workspace widget_id is rejected with :not_found", %{
    group_id: group_id,
    space: space
  } do
    {:ok, widget} =
      HomeWidgets.create(group_id, %{
        "space_id" => space["id"],
        "kind" => "custom_ui",
        "title" => "Tenant A Card"
      })

    other_workspace = %{
      "id" => "ws_other",
      "default_group_id" => "grp_other_#{SystemsRuntime.Proc.unique_integer([:positive])}",
      "router_agent_id" => "agt_other"
    }

    assert {:error, :not_found} = HomeWidgetRefresh.refresh(other_workspace, widget["id"])
  end

  test "Tools.HomeWidgets resolves target_space_id / target_space_name fallback from ctx attached_texts",
       %{
         group_id: group_id
       } do
    {:ok, comma_space} = HomeSpaces.create(group_id, %{"name" => "Comma"})

    ctx = %{
      group_id: group_id,
      tenant_id: "ten1_test",
      agent_id: "agt1_test",
      role: "router",
      guest_policy: :ordinary,
      collaboration_policy: :ordinary,
      home_spaces_enabled: true,
      attached_texts: [
        "Attached text from home_widget:\n> target_widget_id: hwg_fallback_1\n> widget_action: create\n> target_space_id: #{comma_space["id"]}\n> target_space_name: Comma"
      ]
    }

    result =
      Jason.decode!(
        HomeWidgetsTool.widget_pin(
          %{
            "title" => "PR Monitor",
            "ui_payload" => %{"version" => 4, "view" => %{"type" => "surface", "children" => []}}
          },
          ctx
        )
      )

    assert result["widget"]["space_id"] == comma_space["id"]
  end

  test "error normalization maps Loop and custom delivery errors to honest status codes and clears lock",
       %{
         group_id: group_id,
         space: space,
         workspace: workspace,
         user: user
       } do
    loop_id = "loop_err_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    now = SystemsClock.system_time(:millisecond)

    assert {:ok, _} =
             Loops.create(%{
               "id" => loop_id,
               "agent_id" => "agt_loop_#{loop_id}",
               "tenant_id" => "ten_refresh_test",
               "group_id" => group_id,
               "session_id" => "ses_loop_#{loop_id}",
               "name" => "Paused Loop",
               "trigger" => %{"every_minutes" => 5},
               "status" => "active",
               "incarnation" => 1,
               "config" => %{"supports_widget_refresh" => true},
               "checkpoint" => %{},
               "created_at" => now,
               "updated_at" => now
             })

    {:ok, loop_widget} =
      HomeWidgets.create(group_id, %{
        "space_id" => space["id"],
        "kind" => "custom_ui",
        "title" => "Loop Card",
        "loop_id" => loop_id
      })

    # Non-active Loop (paused/pending/failed/ended) falls back to silent background refresh
    assert {:ok, :queued, %{"status" => "queued", "mode" => "background"}} =
             HomeWidgetRefresh.refresh(workspace, loop_widget["id"],
               user: user,
               loop_trigger: fn _, _, _ -> {:error, {:not_active, "paused"}} end,
               deliver_fn: fn _, _, _ -> {:ok, :created} end,
               now_ms: 1_700_001_000_000
             )

    HomeWidgetRefresh.clear(group_id, loop_widget["id"])

    assert {:ok, :queued, %{"status" => "queued", "mode" => "background"}} =
             HomeWidgetRefresh.refresh(workspace, loop_widget["id"],
               user: user,
               loop_trigger: fn _, _, _ -> {:error, {:not_active, "pending"}} end,
               deliver_fn: fn _, _, _ -> {:ok, :created} end,
               now_ms: 1_700_001_000_500
             )

    HomeWidgetRefresh.clear(group_id, loop_widget["id"])

    # Legacy/custom Loop without supports_widget_refresh falls back to silent background refresh
    # and NEVER delivers an unackable home_widget.refresh event to the Loop mailbox.
    legacy_loop_id = "loop_legacy_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    assert {:ok, _} =
             Loops.create(%{
               "id" => legacy_loop_id,
               "agent_id" => "agt_loop_#{legacy_loop_id}",
               "tenant_id" => "ten_refresh_test",
               "group_id" => group_id,
               "session_id" => "ses_loop_#{legacy_loop_id}",
               "name" => "Legacy Loop",
               "trigger" => %{"every_minutes" => 5},
               "status" => "active",
               "incarnation" => 1,
               "config" => %{},
               "checkpoint" => %{},
               "created_at" => now,
               "updated_at" => now
             })

    {:ok, legacy_widget} =
      HomeWidgets.create(group_id, %{
        "space_id" => space["id"],
        "kind" => "custom_ui",
        "title" => "Legacy Loop Card",
        "loop_id" => legacy_loop_id
      })

    parent = self()

    assert {:ok, :queued, %{"status" => "queued", "mode" => "background"}} =
             HomeWidgetRefresh.refresh(workspace, legacy_widget["id"],
               user: user,
               loop_trigger: fn _, _, _ ->
                 send(parent, :unexpected_loop_trigger)
                 :ok
               end,
               deliver_fn: fn _, _, _ -> {:ok, :created} end,
               now_ms: 1_700_001_000_750
             )

    refute_received :unexpected_loop_trigger
    {:ok, legacy_loop} = Loops.get(legacy_loop_id)
    assert (legacy_loop["pending_events"] || %{}) == %{}
    HomeWidgetRefresh.clear(group_id, legacy_widget["id"])

    assert {:error, :unavailable} =
             HomeWidgetRefresh.refresh(workspace, loop_widget["id"],
               loop_trigger: fn _, _, _ -> {:error, :mailbox_full} end,
               now_ms: 1_700_001_001_000
             )

    refute HomeWidgetRefresh.inflight?(group_id, loop_widget["id"], 1_700_001_001_100)

    # Stale incarnation falls back cleanly to background refresh
    assert {:ok, :queued, %{"status" => "queued", "mode" => "background"}} =
             HomeWidgetRefresh.refresh(workspace, loop_widget["id"],
               user: user,
               loop_trigger: fn _, _, _ -> {:error, :stale_incarnation} end,
               deliver_fn: fn _, _, _ -> {:ok, :created} end,
               now_ms: 1_700_001_001_200
             )

    HomeWidgetRefresh.clear(group_id, loop_widget["id"])

    # Busy Spinfoam host maps honestly to 503 unavailable without double-writing
    assert {:error, :unavailable} =
             HomeWidgetRefresh.refresh(workspace, loop_widget["id"],
               loop_trigger: fn _, _, _ -> {:error, :busy} end,
               now_ms: 1_700_001_001_300
             )

    refute HomeWidgetRefresh.inflight?(group_id, loop_widget["id"], 1_700_001_001_400)

    # Pure task-status loop_ui row without loop_id or ui_payload is rejected (not overwritten via :custom)
    {:ok, pure_task_widget} =
      HomeWidgets.create(group_id, %{
        "space_id" => space["id"],
        "kind" => "loop_ui",
        "title" => "Pure Task Card"
      })

    assert {:error, :not_found} =
             HomeWidgetRefresh.refresh(workspace, pure_task_widget["id"],
               user: user,
               now_ms: 1_700_001_001_500
             )

    # Loop killed solely by legacy unacked home_widget.refresh events self-heals to active on refresh,
    # while a Loop that failed for another reason stays failed.
    stale_failed_id = "loop_stale_fail_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    assert {:ok, _} =
             Loops.create(%{
               "id" => stale_failed_id,
               "agent_id" => "agt_loop_#{stale_failed_id}",
               "tenant_id" => "ten_refresh_test",
               "group_id" => group_id,
               "session_id" => "ses_loop_#{stale_failed_id}",
               "name" => "Stale Failed Loop",
               "trigger" => %{"every_minutes" => 60},
               "status" => "failed",
               "failure" => "Event acknowledgement deadline exceeded",
               "pending_events" => %{
                 "widget_refresh:old:1" => %{
                   "event_id" => "widget_refresh:old:1",
                   "topic" => "home_widget.refresh",
                   "payload" => %{}
                 }
               },
               "incarnation" => 1,
               "config" => %{},
               "checkpoint" => %{},
               "created_at" => now,
               "updated_at" => now
             })

    {:ok, stale_widget} =
      HomeWidgets.create(group_id, %{
        "space_id" => space["id"],
        "kind" => "custom_ui",
        "title" => "Stale Loop Card",
        "loop_id" => stale_failed_id
      })

    assert {:ok, :queued, %{"mode" => "background"}} =
             HomeWidgetRefresh.refresh(workspace, stale_widget["id"],
               user: user,
               deliver_fn: fn _, _, _ -> {:ok, :created} end,
               now_ms: 1_700_001_001_600
             )

    {:ok, recovered_loop} = Loops.get(stale_failed_id)
    assert recovered_loop["status"] == "active"
    assert recovered_loop["failure"] == nil
    assert recovered_loop["pending_events"] == %{}

    real_failed_id = "loop_real_fail_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    assert {:ok, _} =
             Loops.create(%{
               "id" => real_failed_id,
               "agent_id" => "agt_loop_#{real_failed_id}",
               "tenant_id" => "ten_refresh_test",
               "group_id" => group_id,
               "session_id" => "ses_loop_#{real_failed_id}",
               "name" => "Real Failed Loop",
               "trigger" => %{"every_minutes" => 60},
               "status" => "failed",
               "failure" => "program fault",
               "pending_events" => %{},
               "incarnation" => 1,
               "config" => %{},
               "checkpoint" => %{},
               "created_at" => now,
               "updated_at" => now
             })

    {:ok, real_failed_widget} =
      HomeWidgets.create(group_id, %{
        "space_id" => space["id"],
        "kind" => "custom_ui",
        "title" => "Real Failed Card",
        "loop_id" => real_failed_id
      })

    assert {:ok, :queued, %{"mode" => "background"}} =
             HomeWidgetRefresh.refresh(workspace, real_failed_widget["id"],
               user: user,
               deliver_fn: fn _, _, _ -> {:ok, :created} end,
               now_ms: 1_700_001_001_700
             )

    {:ok, still_failed_loop} = Loops.get(real_failed_id)
    assert still_failed_loop["status"] == "failed"

    {:ok, custom_widget} =
      HomeWidgets.create(group_id, %{
        "space_id" => space["id"],
        "kind" => "custom_ui",
        "title" => "Custom Card"
      })

    for {raw_err, expected} <- [
          {:timeout, :unavailable},
          {:not_owner, :unavailable},
          {{:unavailable, :overloaded}, :unavailable},
          {:not_found, :router_agent_unavailable},
          {:agent_archived, :router_agent_unavailable}
        ] do
      assert {:error, ^expected} =
               HomeWidgetRefresh.refresh(workspace, custom_widget["id"],
                 user: user,
                 deliver_fn: fn _, _, _ -> {:error, raw_err} end,
                 now_ms: 1_700_001_002_000
               )

      refute HomeWidgetRefresh.inflight?(group_id, custom_widget["id"], 1_700_001_002_100)
    end
  end

  test "onboarding manual refresh keeps viewer-neutral view_rev, live projection, custom title, and onboarding eligibility; user edits route to :custom",
       %{
         group_id: group_id,
         workspace: workspace,
         user: user
       } do
    geo = %{"country" => "CN", "timezone" => "Asia/Shanghai", "lat" => 31.23, "lon" => 121.47}

    assert {:ok, seeded} =
             Comma.HomeOnboarding.ensure_default_widgets(workspace, geo,
               fetcher: fn _, _ -> {:ok, %{"temp_c" => 18, "condition" => "Clear"}} end,
               now: ~U[2026-12-29 08:00:00Z]
             )

    holiday = Enum.find(seeded, &(&1["seed_key"] == "default:next_holiday"))
    assert holiday["view_rev"] == 1
    assert {:onboarding, "default:next_holiday"} == HomeWidgetRefresh.classify_widget(holiday)

    # User renames the card via metadata PATCH; system refresh must preserve custom title
    assert {:ok, renamed} =
             HomeWidgets.update(group_id, holiday["id"], %{"title" => "放假倒计时"})

    assert renamed["title"] == "放假倒计时"

    assert {:ok, :refreshed, body} =
             HomeWidgetRefresh.refresh(workspace, holiday["id"],
               lazy_geo: geo,
               now_ms: 1_700_001_010_000
             )

    assert body["mode"] == "onboarding"
    assert body["widget"]["view_rev"] == 1
    assert body["widget"]["revision"] > renamed["revision"]
    assert body["widget"]["title"] == "放假倒计时"
    assert Comma.HomeOnboarding.ephemeral_unmodified?(body["widget"])

    assert {:onboarding, "default:next_holiday"} ==
             HomeWidgetRefresh.classify_widget(body["widget"])

    # System-refreshed default card does NOT exit onboarding for newly authorized plugins
    assert {:ok, [gh]} = Comma.HomeOnboarding.seed_for_plugin(workspace, "github")
    assert gh["seed_key"] == "app:github"

    # Live read projection still works after manual refresh and preserves user title
    {:ok, layout} = HomeWidgets.get_layout(group_id)

    projected =
      Comma.HomeOnboarding.refresh_ephemeral_layout(layout, geo,
        fetcher: fn _, _ -> {:ok, %{"temp_c" => 19, "condition" => "Sunny"}} end,
        now: ~U[2026-12-30 08:00:00Z]
      )

    projected_holiday =
      Enum.find(projected["widgets"], &(&1["seed_key"] == "default:next_holiday"))

    assert projected_holiday["state_json"]["daysLeft"] == 2
    assert projected_holiday["title"] == "放假倒计时"

    # Once a user edits the card payload, view_rev advances past _ephemeral_view_rev and routes to :custom
    custom_payload = %{
      "version" => 5,
      "summary" => "Edited Holiday",
      "view" => %{
        "type" => "surface",
        "title" => "My Holiday Plan",
        "children" => [%{"type" => "text", "text" => "Custom"}]
      },
      "state" => %{}
    }

    assert {:ok, edited} =
             HomeWidgets.update(group_id, holiday["id"], %{"ui_payload" => custom_payload})

    assert edited["view_rev"] == 2
    refute Comma.HomeOnboarding.ephemeral_unmodified?(edited)
    assert :custom == HomeWidgetRefresh.classify_widget(edited)

    parent = self()

    assert {:ok, :queued, queued_body} =
             HomeWidgetRefresh.refresh(workspace, edited["id"],
               user: user,
               deliver_fn: fn agent_id, payload, opts ->
                 send(parent, {:delivered, agent_id, payload, opts})
                 {:ok, %{}}
               end,
               now_ms: 1_700_001_020_000
             )

    assert queued_body["mode"] == "background"
    assert_received {:delivered, _agent_id, %{kind: "schedule", content: content}, opts}
    assert is_binary(content) and content =~ edited["id"]
    assert Keyword.get(opts, :source_message_id) =~ edited["id"]
  end

  test "app:* starter card silent refresh dispatches background schedule delivery with canonical seed spec",
       %{
         workspace: workspace,
         user: user
       } do
    assert {:ok, [gh]} = Comma.HomeOnboarding.seed_for_plugin(workspace, "github")
    assert :custom == HomeWidgetRefresh.classify_widget(gh)

    parent = self()

    assert {:ok, :queued, body} =
             HomeWidgetRefresh.refresh(workspace, gh["id"],
               user: user,
               deliver_fn: fn agent_id, payload, opts ->
                 send(parent, {:delivered, agent_id, payload, opts})
                 {:ok, %{}}
               end,
               now_ms: 1_700_001_030_000
             )

    assert body["mode"] == "background"
    assert_received {:delivered, _agent_id, %{kind: "schedule", content: content}, opts}
    {:ok, spec} = Comma.HomeOnboarding.seed_refresh_spec("app:github")
    assert content =~ gh["id"]
    assert content =~ spec.request
    assert Keyword.get(opts, :source_message_id) =~ gh["id"]
  end

  test "real HomeWidgetRefresh payload seals home_widget_refresh trusted_origin (with or without user) so RoundConfig + widget_pin updates original card when widget_id is omitted",
       %{
         group_id: group_id,
         space: space,
         workspace: workspace,
         user: user
       } do
    {:ok, widget} =
      HomeWidgets.create(group_id, %{
        "space_id" => space["id"],
        "kind" => "custom_ui",
        "title" => "Silent Refresh Target V1"
      })

    parent = self()

    for {case_user, ts, expected_title} <- [
          {user, 1_700_002_000_000, "Silent Refresh Target V2"},
          {nil, 1_700_002_010_000, "Silent Refresh Target V3"}
        ] do
      HomeWidgetRefresh.clear(group_id, widget["id"])

      assert {:ok, :queued, _} =
               HomeWidgetRefresh.refresh(workspace, widget["id"],
                 user: case_user,
                 deliver_fn: fn agent_id, payload, opts ->
                   send(parent, {:refresh_payload, agent_id, payload, opts})
                   {:ok, %{}}
                 end,
                 now_ms: ts
               )

      assert_received {:refresh_payload, _agent_id, payload, opts}
      origin = payload[:trusted_origin]
      assert is_map(origin)
      assert origin["home_widget_refresh"] == true
      assert origin["target_widget_id"] == widget["id"]

      src_id = Keyword.fetch!(opts, :source_message_id)

      ctx =
        %{
          group_id: group_id,
          tenant_id: "ten1_test",
          agent_id: workspace["router_agent_id"],
          role: "router",
          guest_policy: :ordinary,
          collaboration_policy: :ordinary,
          home_spaces_enabled: true,
          trusted_origins: [origin],
          source_message_ids: [src_id]
        }
        |> SalixAgent.RoundConfig.put_activation_target_widget_ids(
          %{
            trusted_origins: [origin],
            input_messages: [
              %{
                "role" => "user",
                "content" => payload.content,
                "source_message_id" => src_id,
                "trusted_origin" => origin
              }
            ]
          },
          [src_id],
          role: "router"
        )

      assert ctx[:target_widget_id] == widget["id"]
      assert ctx[:target_widget_ids] == [widget["id"]]

      # Model omits widget_id on home.widget.pin -> updates original card in place!
      pin_res =
        Jason.decode!(
          HomeWidgetsTool.widget_pin(
            %{
              "title" => expected_title,
              "ui_payload" => %{
                "version" => 4,
                "view" => %{"type" => "surface", "children" => []}
              }
            },
            ctx
          )
        )

      assert pin_res["widget"]["id"] == widget["id"]
      assert pin_res["widget"]["title"] == expected_title
    end
  end

  test "deduped refresh returns remaining_ms and widget.refresh_settled clears inflight lock and PubSub subscription immediately",
       %{
         group_id: group_id,
         space: space,
         workspace: workspace,
         user: user
       } do
    {:ok, widget} =
      HomeWidgets.create(group_id, %{
        "space_id" => space["id"],
        "kind" => "custom_ui",
        "title" => "Feishu"
      })

    assert {:ok, :queued, %{"status" => "queued", "deduped" => false}} =
             HomeWidgetRefresh.refresh(workspace, widget["id"],
               user: user,
               deliver_fn: fn _, _, _ -> {:ok, :queued} end,
               now_ms: 1_700_003_000_000
             )

    assert HomeWidgetRefresh.inflight?(group_id, widget["id"], 1_700_003_005_000)

    # Second click 10s later reports remaining_ms == 35_000 (45_000 - 10_000)
    assert {:ok, :in_progress, %{"deduped" => true, "remaining_ms" => 35_000}} =
             HomeWidgetRefresh.refresh(workspace, widget["id"],
               user: user,
               deliver_fn: fn _, _, _ -> flunk("must not re-deliver while deduped") end,
               now_ms: 1_700_003_010_000
             )

    # Zero-PG-write widget.refresh_settled event clears inflight lock and unsubscribes idle group immediately
    HomeEvents.broadcast(group_id, "widget.refresh_settled", %{
      "workspace_id" => group_id,
      "widget_id" => widget["id"],
      "outcome" => "settled"
    })

    state = :sys.get_state(HomeWidgetRefresh)
    refute HomeWidgetRefresh.inflight?(group_id, widget["id"], 1_700_003_010_100)
    refute MapSet.member?(state.subscribed_groups, group_id)
  end

  test "background refresh seals source_message_id on trusted_origin and DynamicUI records _content_origin without mutating source_message_id or spawning a schedule",
       %{
         group_id: group_id,
         workspace: workspace,
         user: user
       } do
    router_agent_id = workspace["router_agent_id"]
    assert {:ok, [gh]} = Comma.HomeOnboarding.seed_for_plugin(workspace, "github")
    assert is_nil(gh["loop_id"]) and is_nil(gh["schedule_id"])

    parent = SystemsRuntime.Proc.self()

    assert {:ok, :queued, %{"mode" => "background"}} =
             HomeWidgetRefresh.refresh(workspace, gh["id"],
               user: user,
               deliver_fn: fn agent_id, payload, opts ->
                 SystemsRuntime.Proc.send(parent, {:gh_refresh, agent_id, payload, opts})
                 {:ok, :queued}
               end,
               now_ms: 1_700_004_000_000
             )

    HomeWidgetRefresh.clear(group_id, gh["id"])
    assert_received {:gh_refresh, ^router_agent_id, payload, opts}
    origin = payload[:trusted_origin]
    src_id = Keyword.fetch!(opts, :source_message_id)
    assert String.starts_with?(src_id, "widget_refresh:#{gh["id"]}:")
    assert origin["home_widget_refresh"] == true
    assert origin["target_widget_id"] == gh["id"]
    assert origin["source_message_id"] == src_id

    router_ctx = %{
      group_id: group_id,
      tenant_id: "ten1_refresh_bind",
      agent_id: router_agent_id,
      session_id: SalixStore.Ids.new_session_id(),
      role: "router",
      guest_policy: :ordinary,
      collaboration_policy: :ordinary,
      home_spaces_enabled: true,
      acting: {:person, origin, src_id},
      trusted_origins: [origin],
      source_message_ids: [src_id]
    }

    gh_list_view = %{
      "type" => "surface",
      "title" => "GitHub PRs & Issues",
      "children" => [
        %{
          "type" => "list",
          "items" => [
            %{"title" => "Fix flaky worker timeout", "subtitle" => "#412"},
            %{"title" => "Add cache warm-up", "subtitle" => "#418"}
          ]
        }
      ]
    }

    {ui_json, _events} =
      SalixAgent.Tools.DynamicUI.create(
        %{
          "view" => gh_list_view,
          "summary" => "2 PRs awaiting review",
          "pin" => %{"widget_id" => gh["id"], "base_view_rev" => gh["view_rev"]}
        },
        router_ctx
      )

    ui_res = Jason.decode!(ui_json)
    assert ui_res["pinned"] == true
    assert ui_res["widget_id"] == gh["id"]
    assert ui_res["widget"]["schedule_id"] == nil

    {:ok, updated_gh} = HomeWidgets.get(group_id, gh["id"])
    assert updated_gh["view_rev"] == 2
    assert updated_gh["source_message_id"] == nil
    assert updated_gh["schedule_id"] == nil
    assert updated_gh["state_json"]["_content_origin"] == "widget_refresh"
  end
end
