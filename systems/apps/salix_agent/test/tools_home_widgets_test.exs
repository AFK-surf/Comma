defmodule SalixAgent.ToolsHomeWidgetsTest do
  use ExUnit.Case, async: false

  alias SalixAgent.Tools.HomeWidgets, as: Tool
  alias SalixStore.{HomeSpaces, HomeWidgets}

  defp ctx_for(group_id, role, guest_policy \\ :ordinary, home_spaces_enabled \\ true) do
    %{
      group_id: group_id,
      tenant_id: "ten1_test",
      agent_id: "agt1_test",
      role: role,
      guest_policy: guest_policy,
      collaboration_policy: :ordinary,
      home_spaces_enabled: home_spaces_enabled
    }
  end

  defp unique_group do
    "grp1_agent_home_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))
  end

  test "Router manages all spaces and widgets end-to-end with workspace isolation" do
    ws_a = unique_group()
    ws_b = unique_group()
    ctx_a = ctx_for(ws_a, "router")
    ctx_b = ctx_for(ws_b, "router")

    # List bootstraps default HomeSpace
    %{"spaces" => [def_a]} = Jason.decode!(Tool.space_list(%{}, ctx_a))
    assert def_a["is_default"] == true

    # Create + update + reorder spaces
    %{"space" => sp2} =
      Jason.decode!(
        Tool.space_create(
          %{
            "name" => "Research",
            "icon" => "sparkles",
            "theme" => %{
              "mode" => "dark",
              "points" => [%{"x" => 0.3, "y" => 0.2}],
              "intensity" => 0.7,
              "grain" => 0.15
            }
          },
          ctx_a
        )
      )

    assert sp2["name"] == "Research"

    %{"space" => sp2_renamed} =
      Jason.decode!(Tool.space_update(%{"space_id" => sp2["id"], "name" => "Deep Work"}, ctx_a))

    assert sp2_renamed["name"] == "Deep Work"

    %{"spaces" => reordered} =
      Jason.decode!(Tool.space_reorder(%{"space_ids" => [sp2["id"], def_a["id"]]}, ctx_a))

    assert Enum.map(reordered, & &1["id"]) == [sp2["id"], def_a["id"]]

    # Pin widget by space_name that does not yet exist -> auto-creates Space
    %{"widget" => w1, "created_space" => auto_sp} =
      Jason.decode!(
        Tool.widget_pin(
          %{
            "space_name" => "Travel",
            "title" => "Tokyo Checklist",
            "size" => "regular",
            "phase" => "working"
          },
          ctx_a
        )
      )

    assert auto_sp["name"] == "Travel"
    assert w1["space_id"] == auto_sp["id"]

    # Persist user record on w1, then read via home.widget.read_state
    {:ok, _} = HomeWidgets.upsert_records(ws_a, w1["id"], %{"passport" => true}, "usr_zanwei")

    read_res = Jason.decode!(Tool.widget_read_state(%{"widget_id" => w1["id"]}, ctx_a))
    assert read_res["widget_id"] == w1["id"]
    assert Enum.any?(read_res["records"], &(&1["key"] == "passport" and &1["value"] == true))

    # Cross-workspace isolation: ws_b cannot read, update, or remove ws_a's widget
    assert %{"error" => "not_found"} =
             Jason.decode!(Tool.widget_read_state(%{"widget_id" => w1["id"]}, ctx_b))

    assert %{"error" => "not_found"} =
             Jason.decode!(Tool.widget_remove(%{"widget_id" => w1["id"]}, ctx_b))

    # Router can move widget across spaces and delete non-default space
    %{"widget" => moved} =
      Jason.decode!(
        Tool.widget_update(
          %{"widget_id" => w1["id"], "space_id" => sp2["id"], "size" => "large"},
          ctx_a
        )
      )

    assert moved["space_id"] == sp2["id"]
    assert moved["size"] == "large"

    del_sp = Jason.decode!(Tool.space_delete(%{"space_id" => sp2["id"]}, ctx_a))
    assert del_sp["moved_to_space_id"] == def_a["id"]
    assert del_sp["moved_widget_ids"] == [w1["id"]]

    # Router cannot delete default space
    assert %{"error" => "cannot_delete_default_space"} =
             Jason.decode!(Tool.space_delete(%{"space_id" => def_a["id"]}, ctx_a))

    # Router can remove widget
    assert %{"removed" => true} =
             Jason.decode!(Tool.widget_remove(%{"widget_id" => w1["id"]}, ctx_a))

    {:ok, remaining} = HomeSpaces.list(ws_a)
    assert Enum.any?(remaining, &(&1["id"] == def_a["id"]))
  end

  test "GuestPolicy hides and blocks all home.* tools in guest Router rounds" do
    ws = unique_group()
    guest_ctx = ctx_for(ws, "router", :restricted)

    for {name, _desc, _fun, _wait, _opts} <- Tool.defs() do
      refute SalixAgent.GuestPolicy.allowed_tool?(guest_ctx, name)
      refute SalixAgent.GuestPolicy.allowed_disclosure?(guest_ctx, %{"name" => name})
    end

    assert %{"error" => "forbidden"} = Jason.decode!(Tool.space_list(%{}, guest_ctx))

    assert %{"error" => "forbidden"} =
             Jason.decode!(Tool.widget_pin(%{"title" => "Nope"}, guest_ctx))
  end

  test "home.widget.pin and home.widget.update resolve tenant-scoped ui_ref from home_ui_views" do
    ws_a = unique_group()
    ws_b = unique_group()
    ctx_a = ctx_for(ws_a, "router")
    ctx_b = ctx_for(ws_b, "router")

    ui_v1 = "66666666-6666-4666-8666-666666666661"
    ui_v2 = "66666666-6666-4666-8666-666666666662"

    payload_v1 = %{
      "version" => 4,
      "view" => %{
        "type" => "surface",
        "title" => "Sprint Pulse v1",
        "children" => [%{"type" => "text", "role" => "body", "text" => "v1 body"}]
      },
      "state" => %{}
    }

    payload_v2 = %{
      "version" => 4,
      "view" => %{
        "type" => "surface",
        "title" => "Sprint Pulse v2",
        "children" => [%{"type" => "text", "role" => "body", "text" => "v2 body"}]
      },
      "state" => %{}
    }

    assert :ok = HomeWidgets.register_ui_view(ws_a, ui_v1, payload_v1)
    assert :ok = HomeWidgets.register_ui_view(ws_a, ui_v2, payload_v2)

    %{"widget" => pinned} =
      Jason.decode!(Tool.widget_pin(%{"ui_ref" => ui_v1, "size" => "regular"}, ctx_a))

    assert pinned["title"] == "Sprint Pulse v1"
    {:ok, stored_v1} = HomeWidgets.get(ws_a, pinned["id"])
    assert stored_v1["ui_payload"] == payload_v1

    # Cross-tenant pin with ws_a's ui_ref is rejected
    assert %{"error" => "invalid_field", "field" => "ui_ref"} =
             Jason.decode!(Tool.widget_pin(%{"ui_ref" => ui_v1}, ctx_b))

    # In-place update with ui_v2 updates ui_payload to v2
    %{"widget" => updated} =
      Jason.decode!(Tool.widget_update(%{"widget_id" => pinned["id"], "ui_ref" => ui_v2}, ctx_a))

    assert updated["view_rev"] == 2
    {:ok, stored_v2} = HomeWidgets.get(ws_a, pinned["id"])
    assert stored_v2["ui_payload"] == payload_v2
  end

  test "SalixAgent.HomeSpaces allows home.* tools and includes Home Spaces prompt by default (GA)" do
    ws = unique_group()
    ctx = ctx_for(ws, "router", :ordinary)

    for {name, _desc, _fun, _wait, _opts} <- Tool.defs() do
      assert SalixAgent.HomeSpaces.allowed_tool?(ctx, name)
      assert SalixAgent.HomeSpaces.allowed_disclosure?(ctx, %{"name" => name})
    end

    assert %{"spaces" => [_ | _]} = Jason.decode!(Tool.space_list(%{}, ctx))

    # Router prompt omits Home Spaces instructions when home.widget.pin is not disclosed
    prompt_off =
      SalixAgent.ToolPolicy.compose_session_prompt(
        "router",
        %{},
        nil,
        :internal,
        %{"tools" => [%{"name" => "ui.create", "callable" => true}]},
        nil
      )

    assert prompt_off =~ "## Generative UI"
    refute prompt_off =~ "Home Spaces"
    refute prompt_off =~ "home.widget.pin"

    prompt_on =
      SalixAgent.ToolPolicy.compose_session_prompt(
        "router",
        %{},
        nil,
        :internal,
        %{
          "tools" => [
            %{"name" => "ui.create", "callable" => true},
            %{"name" => "home.widget.pin", "callable" => true}
          ]
        },
        nil
      )

    assert prompt_on =~ "## Generative UI & Home Spaces"
    assert prompt_on =~ "ui.create(..., pin:"
    assert prompt_on =~ "First-frame-first"
    assert prompt_on =~ "loop.target_widget_id"
    assert prompt_on =~ "home.widget.update(widget_id, ui_ref)"
  end

  test "home.widget.pin fills working placeholder in place and enforces strict ActingPerson.origin! on :unnamed" do
    ws = unique_group()
    ctx = ctx_for(ws, "router")
    {:ok, [def_sp]} = HomeSpaces.list(ws)
    {:ok, sp2} = HomeSpaces.create(ws, %{"name" => "PinnedTarget"})

    placeholder_id = "hwg_55555555-5555-4555-8555-555555555555"
    ui_ref = "77777777-7777-4777-8777-777777777771"

    payload = %{
      "version" => 4,
      "view" => %{
        "type" => "surface",
        "title" => "Weather Now",
        "children" => [%{"type" => "text", "text" => "20C"}]
      }
    }

    assert :ok = HomeWidgets.register_ui_view(ws, ui_ref, payload)

    {:ok, _working} =
      HomeWidgets.create(ws, %{
        "id" => placeholder_id,
        "space_id" => sp2["id"],
        "phase" => "working",
        "size" => "large",
        "col" => 0,
        "sort_order" => 3,
        "title" => "Working..."
      })

    # Passing widget_id fills the working placeholder in place, preserving locked space_id/size/sort_order
    %{"widget" => filled} =
      Jason.decode!(
        Tool.widget_pin(
          %{
            "widget_id" => placeholder_id,
            "space_id" => def_sp["id"],
            "size" => "regular",
            "ui_ref" => ui_ref
          },
          ctx
        )
      )

    assert filled["id"] == placeholder_id
    assert filled["phase"] == "pinned"
    assert filled["title"] == "Weather Now"
    assert filled["space_id"] == sp2["id"]
    assert filled["size"] == "large"
    assert filled["sort_order"] == 3

    # Pinning an already-pinned non-builtin widget_id updates it in place (Refresh/Reply),
    # preserving space_id/size/sort_order and bumping view_rev without creating a duplicate widget.
    other_ui_ref = "77777777-7777-4777-8777-777777777772"
    assert :ok = HomeWidgets.register_ui_view(ws, other_ui_ref, payload)
    {:ok, widgets_before} = HomeWidgets.list(ws)

    %{"widget" => refreshed_in_place} =
      Jason.decode!(
        Tool.widget_pin(%{"widget_id" => placeholder_id, "ui_ref" => other_ui_ref}, ctx)
      )

    assert refreshed_in_place["id"] == placeholder_id
    assert refreshed_in_place["ui_ref"] == other_ui_ref
    assert refreshed_in_place["view_rev"] == 3
    assert refreshed_in_place["space_id"] == sp2["id"]
    assert refreshed_in_place["size"] == "large"
    assert refreshed_in_place["sort_order"] == 3

    {:ok, widgets_after} = HomeWidgets.list(ws)
    assert length(widgets_after) == length(widgets_before)

    # Builtin widgets MUST never be overwritten via widget_pin(widget_id: ...)
    builtin_meetings = Enum.find(widgets_after, &(&1["kind"] == "builtin"))

    assert %{"error" => "not_found"} =
             Jason.decode!(
               Tool.widget_pin(
                 %{"widget_id" => builtin_meetings["id"], "ui_ref" => other_ui_ref},
                 ctx
               )
             )

    # Pinning a deleted working placeholder widget_id returns an error and does not resurrect/create a widget
    deleted_placeholder_id = "hwg_88888888-8888-4888-8888-888888888881"

    {:ok, _working2} =
      HomeWidgets.create(ws, %{
        "id" => deleted_placeholder_id,
        "space_id" => sp2["id"],
        "phase" => "working",
        "title" => "Canceled..."
      })

    assert :ok = HomeWidgets.delete(ws, deleted_placeholder_id)

    assert %{"error" => "not_found"} =
             Jason.decode!(
               Tool.widget_pin(%{"widget_id" => deleted_placeholder_id, "ui_ref" => ui_ref}, ctx)
             )

    assert {:ok, ^widgets_after} = HomeWidgets.list(ws)

    # :unnamed acting person raises ActingPerson.guidance() instead of bypassing per-turn cap
    unnamed_ctx = Map.put(ctx, :acting, :unnamed)

    assert_raise RuntimeError, ~r/source_message_id/, fn ->
      Tool.widget_pin(%{"ui_ref" => ui_ref}, unnamed_ctx)
    end
  end

  test "DynamicUI.create registers 32-hex Blob ui_ref and home.widget.pin resolves it" do
    ws_on = unique_group()

    view = %{
      "type" => "surface",
      "title" => "Live Weather",
      "children" => [%{"type" => "text", "text" => "22C"}]
    }

    ctx_on = ctx_for(ws_on, "router", :ordinary)

    {res_on, _events} =
      SalixAgent.Tools.DynamicUI.create(%{"view" => view, "summary" => "22C"}, ctx_on)

    ui_ref_on = Jason.decode!(res_on)["ui_ref"]
    assert {:ok, _payload} = HomeWidgets.get_ui_view(ws_on, ui_ref_on)

    %{"widget" => pinned} = Jason.decode!(Tool.widget_pin(%{"ui_ref" => ui_ref_on}, ctx_on))
    assert pinned["ui_ref"] == ui_ref_on
    assert pinned["title"] == "Live Weather"
  end

  test "ui.create with pin fills working placeholder in place in a single call with zero VFS readback" do
    ws = unique_group()
    ctx = ctx_for(ws, "router", :ordinary, true)
    {:ok, [def_sp]} = HomeSpaces.list(ws)
    {:ok, sp2} = HomeSpaces.create(ws, %{"name" => "Focus"})

    placeholder_id = "hwg_a5000001-5555-4555-8555-555555555501"

    {:ok, _working} =
      HomeWidgets.create(ws, %{
        "id" => placeholder_id,
        "space_id" => sp2["id"],
        "phase" => "working",
        "size" => "large",
        "col" => 0,
        "sort_order" => 4,
        "title" => "Generating..."
      })

    view = %{
      "type" => "surface",
      "title" => "design-dna Stars",
      "icon" => "github",
      "children" => [
        %{"type" => "metric", "value" => "2,371", "caption" => "GitHub stars"}
      ]
    }

    {res_json, [event]} =
      SalixAgent.Tools.DynamicUI.create(
        %{
          "view" => view,
          "summary" => "zanwei/design-dna has 2,371 stars",
          "pin" => %{
            "widget_id" => placeholder_id,
            "space_id" => def_sp["id"],
            "size" => "regular"
          }
        },
        ctx
      )

    res = Jason.decode!(res_json)
    assert res["pinned"] == true
    assert res["widget_id"] == placeholder_id
    assert res["space_id"] == sp2["id"]
    assert res["ui_ref"] == event["ref"]["uuid"]
    assert res["content"]["type"] == "dynamic_ui"

    {:ok, stored} = HomeWidgets.get(ws, placeholder_id)
    assert stored["phase"] == "pinned"
    assert stored["title"] == "design-dna Stars"
    assert stored["space_id"] == sp2["id"]
    assert stored["size"] == "large"
    assert stored["sort_order"] == 4
    assert stored["ui_ref"] == res["ui_ref"]
    assert stored["ui_payload"]["view"]["title"] == "design-dna Stars"
    assert {:ok, _} = HomeWidgets.get_ui_view(ws, res["ui_ref"])
  end

  defp seed_loop!(ws, loop_id, incarnation \\ 0) do
    now = SystemsClock.system_time(:millisecond)
    n = SystemsRuntime.Proc.unique_integer([:positive])

    {:ok, _} =
      SalixStore.Loops.create(%{
        "id" => loop_id,
        "tenant_id" => "ten1_thw",
        "group_id" => ws,
        "agent_id" => "agt1_thw_#{n}",
        "session_id" => "ses1_thw_#{n}",
        "name" => "Test Loop #{loop_id}",
        "elf_sha256" => String.duplicate("a", 64),
        "elf_path" => "/loops/test.elf",
        "config" => %{},
        "status" => "active",
        "incarnation" => incarnation,
        "created_at" => now,
        "updated_at" => now
      })

    loop_id
  end

  defp seed_schedule!(ws, sched_id) do
    now = SystemsClock.system_time(:millisecond)
    n = SystemsRuntime.Proc.unique_integer([:positive])
    agent_id = "agt1_thw_s_#{n}"

    SalixStore.Repo.query!(
      """
      INSERT INTO salix_agents
        (agent_id, tenant_id, group_id, role, config_revision, config_payload, owner_node, owner_epoch, root_revision)
      VALUES ($1, $2, $3, 'router', 1, ''::bytea, 'owner', 1, 1)
      ON CONFLICT (agent_id) DO NOTHING
      """,
      [agent_id, "ten1_thw", ws]
    )

    {:ok, _} =
      SalixStore.Schedules.create(
        %{
          "id" => sched_id,
          "receiver" => "agent",
          "agent_id" => agent_id,
          "session_id" => "ses1_thw_s_#{n}",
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

  test "ui.create with pin space_name creates space and pins widget atomically; pin failure preserves ui_ref and content" do
    ws = unique_group()
    ctx = ctx_for(ws, "router", :ordinary, true)

    view = %{
      "type" => "surface",
      "title" => "USD / JPY",
      "children" => [%{"type" => "metric", "value" => "154.2"}]
    }

    {res_json, [_event]} =
      SalixAgent.Tools.DynamicUI.create(
        %{
          "view" => view,
          "summary" => "USD/JPY 154.2",
          "pin" => %{"space_name" => "Markets", "size" => "regular"}
        },
        ctx
      )

    res = Jason.decode!(res_json)
    assert res["pinned"] == true
    assert is_binary(res["widget_id"])
    assert res["created_space"]["name"] == "Markets"
    assert res["space_id"] == res["created_space"]["id"]

    # Bind loop_id asynchronously via home.widget.update onto the already-pinned live card
    # Declarative card keeps kind="custom_ui" so Pion never drops its declarative view.
    fx_loop =
      seed_loop!(
        ws,
        "loop_fx_1_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))
      )

    %{"widget" => bound} =
      Jason.decode!(
        Tool.widget_update(%{"widget_id" => res["widget_id"], "loop_id" => fx_loop}, ctx)
      )

    assert bound["loop_id"] == fx_loop
    assert bound["kind"] == "custom_ui"

    # Pin failure (unknown widget_id) returns pin_error while keeping ui_ref & content intact
    {err_json, [_event2]} =
      SalixAgent.Tools.DynamicUI.create(
        %{
          "view" => view,
          "summary" => "USD/JPY 154.2",
          "pin" => %{"widget_id" => "hwg_a5000002-5555-4555-8555-555555555502"}
        },
        ctx
      )

    err_res = Jason.decode!(err_json)
    assert err_res["pinned"] == false
    assert err_res["pin_error"] == "not_found"
    assert is_binary(err_res["ui_ref"])
    assert err_res["content"]["ui_ref"] == err_res["ui_ref"]
    assert {:ok, _} = HomeWidgets.get_ui_view(ws, err_res["ui_ref"])
  end

  test "home.widget.pin for loop_ui and schedule_ui without ui_ref auto-generates a valid initial summary view" do
    ws = unique_group()
    ctx = ctx_for(ws, "router", :ordinary, true)

    stars_loop =
      seed_loop!(
        ws,
        "loop_stars_1_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))
      )

    brief_sched =
      seed_schedule!(
        ws,
        "sched_brief_1_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))
      )

    %{"widget" => loop_widget} =
      Jason.decode!(
        Tool.widget_pin(
          %{"title" => "design-dna Stars", "loop_id" => stars_loop},
          ctx
        )
      )

    assert loop_widget["kind"] == "custom_ui"
    assert loop_widget["loop_id"] == stars_loop
    {:ok, stored_loop} = HomeWidgets.get(ws, loop_widget["id"])
    assert is_map(stored_loop["ui_payload"])
    assert :ok == SalixStore.DynamicUIView.validate(stored_loop["ui_payload"]["view"], %{})
    assert stored_loop["ui_payload"]["view"]["title"] == "design-dna Stars"

    %{"widget" => sched_widget} =
      Jason.decode!(
        Tool.widget_pin(
          %{"title" => "Morning Brief", "schedule_id" => brief_sched},
          ctx
        )
      )

    assert sched_widget["kind"] == "custom_ui"
    assert sched_widget["schedule_id"] == brief_sched
    {:ok, stored_sched} = HomeWidgets.get(ws, sched_widget["id"])
    assert is_map(stored_sched["ui_payload"])
    assert :ok == SalixStore.DynamicUIView.validate(stored_sched["ui_payload"]["view"], %{})
    assert stored_sched["ui_payload"]["view"]["title"] == "Morning Brief"
  end

  test "DynamicUI.create with pin map enforces strict ActingPerson.origin! to block :unnamed per-turn cap bypass" do
    ws = unique_group()
    ctx = ctx_for(ws, "router", :ordinary, true)
    unnamed_ctx = Map.put(ctx, :acting, :unnamed)

    view = %{
      "type" => "surface",
      "title" => "Strict Origin Check",
      "children" => [%{"type" => "text", "text" => "Guarded"}]
    }

    assert_raise RuntimeError, ~r/source_message_id/, fn ->
      SalixAgent.Tools.DynamicUI.create(
        %{
          "view" => view,
          "summary" => "Guarded",
          "pin" => %{"space_name" => "NeverCreated"}
        },
        unnamed_ctx
      )
    end

    {:ok, spaces} = HomeSpaces.list(ws)
    refute Enum.any?(spaces, &(&1["name"] == "NeverCreated"))
  end

  defmodule HomeRefreshFakeLoopsStore do
    def get(id) do
      case :persistent_term.get({__MODULE__, id}, :not_found) do
        {:ok, row} -> {:ok, row}
        :not_found -> {:error, :not_found}
      end
    end

    def put(id, row), do: :persistent_term.put({__MODULE__, id}, {:ok, row})
    def erase(id), do: :persistent_term.erase({__MODULE__, id})
  end

  test "Loop Capabilities.call home.widget.refresh updates only its own bound widget in place and blocks cross-loop/cross-workspace access" do
    ws_a = unique_group()
    ws_b = unique_group()
    :ok = SalixStore.HomeEvents.subscribe(ws_a)

    loop_a_id =
      "loop_home_refresh_a_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

    loop_b_id =
      "loop_home_refresh_b_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

    prev_loops_store = SystemsRuntime.get_env(:salix_agent, :loops_store_mod)
    SystemsRuntime.put_env(:salix_agent, :loops_store_mod, HomeRefreshFakeLoopsStore)

    HomeRefreshFakeLoopsStore.put(loop_a_id, %{
      "id" => loop_a_id,
      "status" => "active",
      "incarnation" => 1,
      "read_only" => false,
      "config" => %{}
    })

    on_exit(fn ->
      HomeRefreshFakeLoopsStore.erase(loop_a_id)

      if is_nil(prev_loops_store),
        do: SystemsRuntime.delete_env(:salix_agent, :loops_store_mod),
        else: SystemsRuntime.put_env(:salix_agent, :loops_store_mod, prev_loops_store)
    end)

    v1_payload = %{
      "version" => 5,
      "view" => %{
        "type" => "surface",
        "title" => "Stock v1",
        "children" => [%{"type" => "text", "text" => "100 USD"}]
      },
      "state" => %{}
    }

    seed_loop!(ws_a, loop_a_id, 1)
    seed_loop!(ws_a, loop_b_id, 1)

    {:ok, bound_a} =
      HomeWidgets.create(ws_a, %{
        "kind" => "loop_ui",
        "title" => "Stock v1",
        "loop_id" => loop_a_id,
        "ui_payload" => v1_payload
      })

    {:ok, _} = HomeWidgets.upsert_records(ws_a, bound_a["id"], %{"note" => "keep me"}, "usr_1")

    {:ok, other_loop_widget} =
      HomeWidgets.create(ws_a, %{
        "kind" => "loop_ui",
        "title" => "Other Loop",
        "loop_id" => loop_b_id,
        "ui_payload" => v1_payload
      })

    {:ok, other_ws_widget} =
      HomeWidgets.create(ws_b, %{
        "kind" => "loop_ui",
        "title" => "Other WS Same LoopId",
        "ui_payload" => v1_payload
      })

    SalixStore.Repo.query!(
      "UPDATE home_widgets SET loop_id = $1 WHERE id = $2",
      [loop_a_id, other_ws_widget["id"]]
    )

    loop_ref = %{
      loop_id: loop_a_id,
      incarnation: 1,
      agent_id: "agt1_loop_refresh",
      session_id: "ses1_loop_refresh",
      tenant_id: "ten1_test",
      group_id: ws_a,
      read_only: false
    }

    # Even if guest tries to spoof loop_id/workspace_id/widget_id in args, scope is strictly loop_ref
    assert {:ok, %{"status" => "refreshed", "updated" => 1, "ui_ref" => ui_ref}} =
             SalixAgent.Loops.Capabilities.call(loop_ref, "home.widget.refresh", %{
               "loop_id" => loop_b_id,
               "workspace_id" => ws_b,
               "widget_id" => other_loop_widget["id"],
               "title" => "Stock v2",
               "view" => %{
                 "type" => "surface",
                 "title" => "Stock v2",
                 "children" => [%{"type" => "text", "text" => "108 USD"}]
               },
               "state" => %{"price" => 108}
             })

    assert is_binary(ui_ref)

    assert_received {:home_layout_changed,
                     %{
                       "type" => "widget.ui_refreshed",
                       "widget_id" => refreshed_id,
                       "view_rev" => 2,
                       "widget" => %{"records" => [%{"key" => "note", "value" => "keep me"}]}
                     }}

    assert refreshed_id == bound_a["id"]

    {:ok, updated_a} = HomeWidgets.get(ws_a, bound_a["id"])
    assert updated_a["title"] == "Stock v2"
    assert updated_a["view_rev"] == 2
    assert updated_a["ui_ref"] == ui_ref
    assert updated_a["ui_payload"]["state"] == %{"price" => 108}
    assert Enum.any?(updated_a["records"], &(&1["key"] == "note" and &1["value"] == "keep me"))

    # Other loop in same workspace and same loop_id in other workspace remain untouched
    {:ok, untouched_other_loop} = HomeWidgets.get(ws_a, other_loop_widget["id"])
    assert untouched_other_loop["title"] == "Other Loop"
    assert untouched_other_loop["view_rev"] == 1

    {:ok, untouched_other_ws} = HomeWidgets.get(ws_b, other_ws_widget["id"])
    assert untouched_other_ws["title"] == "Other WS Same LoopId"
    assert untouched_other_ws["view_rev"] == 1

    # read_only loop cannot call home.widget.refresh
    refute "home.widget.refresh" in SalixAgent.Loops.Capabilities.read_only_allowed_names()

    assert {:error, "capability not available to loops: home.widget.refresh"} =
             SalixAgent.Loops.Capabilities.call(
               %{loop_ref | read_only: true},
               "home.widget.refresh",
               %{"view" => %{"type" => "surface", "title" => "No", "children" => []}}
             )
  end

  test "DynamicUI.create refreshes bound HomeWidget via ctx.trusted_origins loop_id (agent.notify wake)" do
    ws = unique_group()
    :ok = SalixStore.HomeEvents.subscribe(ws)

    loop_id =
      "loop_notify_wake_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

    seed_loop!(ws, loop_id)

    {:ok, bound} =
      HomeWidgets.create(ws, %{
        "kind" => "loop_ui",
        "title" => "Monitor v1",
        "loop_id" => loop_id,
        "ui_payload" => %{
          "version" => 5,
          "view" => %{
            "type" => "surface",
            "title" => "Monitor v1",
            "children" => [%{"type" => "text", "text" => "initial"}]
          },
          "state" => %{}
        }
      })

    {:ok, _} = HomeWidgets.upsert_records(ws, bound["id"], %{"ack" => true}, "usr_1")

    # Simulate an agent.notify wake where ctx.trusted_origins carries the loop origin
    # while ActingPerson.origin(ctx) / ctx.loop_id is absent.
    ctx = %{
      agent_id:
        "agt1_notify_wake_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive])),
      group_id: ws,
      tenant_id: "ten1_test",
      role: "router",
      home_spaces_enabled: true,
      trusted_origins: [
        %{"provider" => "internal", "source_actor_type" => "person"},
        %{"provider" => "loop", "loop_id" => loop_id, "loop_incarnation" => 0}
      ]
    }

    input = %{
      "view" => %{
        "type" => "surface",
        "title" => "Monitor v2",
        "children" => [%{"type" => "text", "text" => "refreshed from notify wake"}]
      },
      "state" => %{"status" => "ok"},
      "summary" => "Monitor v2 summary"
    }

    {result_json, _events} = SalixAgent.Tools.DynamicUI.create(input, ctx)
    decoded = Jason.decode!(result_json)
    assert is_binary(decoded["ui_ref"])

    assert_received {:home_layout_changed,
                     %{
                       "type" => "widget.ui_refreshed",
                       "widget_id" => refreshed_id,
                       "view_rev" => 2
                     }}

    assert refreshed_id == bound["id"]

    {:ok, refreshed} = HomeWidgets.get(ws, bound["id"])
    assert refreshed["ui_ref"] == decoded["ui_ref"]
    assert refreshed["title"] == "Monitor v2"
    assert refreshed["view_rev"] == 2
    assert Enum.any?(refreshed["records"], &(&1["key"] == "ack" and &1["value"] == true))
  end

  test "P0-2: ui.create(pin: ...) resolves explicit pin.target_widget_id and implicit ctx attached_texts target_widget_id into working placeholder" do
    ws = unique_group()
    {:ok, [def_sp]} = HomeSpaces.list(ws)
    {:ok, sp2} = HomeSpaces.create(ws, %{"name" => "ImplicitTarget"})

    ph_explicit = "hwg_d1000001-5555-4555-8555-555555555501"
    ph_implicit = "hwg_d1000002-5555-4555-8555-555555555502"

    {:ok, _} =
      HomeWidgets.create(ws, %{
        "id" => ph_explicit,
        "space_id" => sp2["id"],
        "phase" => "working",
        "size" => "large",
        "sort_order" => 2,
        "title" => "Making 1..."
      })

    {:ok, _} =
      HomeWidgets.create(ws, %{
        "id" => ph_implicit,
        "space_id" => sp2["id"],
        "phase" => "working",
        "size" => "regular",
        "sort_order" => 3,
        "title" => "Making 2..."
      })

    view1 = %{
      "type" => "surface",
      "title" => "Explicit Target Card",
      "children" => [%{"type" => "text", "text" => "filled via pin.target_widget_id"}]
    }

    ctx = ctx_for(ws, "router", :ordinary, true)

    {res1_json, [_]} =
      SalixAgent.Tools.DynamicUI.create(
        %{
          "view" => view1,
          "summary" => "Explicit target",
          "pin" => %{"target_widget_id" => ph_explicit, "space_id" => def_sp["id"]}
        },
        ctx
      )

    res1 = Jason.decode!(res1_json)
    assert res1["pinned"] == true
    assert res1["widget_id"] == ph_explicit
    assert res1["space_id"] == sp2["id"]

    # Implicit resolution from ctx.attached_texts without explicit pin.widget_id
    ctx_with_attached =
      Map.put(ctx, :attached_texts, [
        "Context metadata\n[target_widget_id: #{ph_implicit}]"
      ])

    view2 = %{
      "type" => "surface",
      "title" => "Implicit Target Card",
      "children" => [%{"type" => "text", "text" => "filled via attached_texts"}]
    }

    {res2_json, [_]} =
      SalixAgent.Tools.DynamicUI.create(
        %{
          "view" => view2,
          "summary" => "Implicit target",
          "pin" => %{"size" => "large"}
        },
        ctx_with_attached
      )

    res2 = Jason.decode!(res2_json)
    assert res2["pinned"] == true
    assert res2["widget_id"] == ph_implicit
    assert res2["space_id"] == sp2["id"]

    # Must fill in place without creating duplicate cards (1 seeded meetings + 2 filled placeholders = 3)
    {:ok, all_widgets} = HomeWidgets.list(ws)
    assert length(all_widgets) == 3
  end

  test "P0-5: Task Worker ui.create in a Loop-bound agent_task conversation refreshes bound HomeWidget automatically with tenant isolation" do
    ws_a = unique_group()
    ws_b = unique_group()
    :ok = SalixStore.HomeEvents.subscribe(ws_a)

    loop_id =
      "loop_task_auto_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

    task_conv_id =
      "cnv1_task_auto_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

    now = SystemsClock.system_time(:millisecond)

    assert {:ok, _} =
             SalixStore.Loops.create(%{
               "id" => loop_id,
               "tenant_id" => "ten1_test",
               "group_id" => ws_a,
               "agent_id" => "agt1_worker_auto",
               "session_id" => "ses1_worker_auto",
               "name" => "Worker Bound Loop",
               "task_conversation_id" => task_conv_id,
               "trigger" => %{"every_seconds" => 1800},
               "status" => "active",
               "incarnation" => 1,
               "created_at" => now,
               "updated_at" => now
             })

    {:ok, bound} =
      HomeWidgets.create(ws_a, %{
        "kind" => "custom_ui",
        "phase" => "working",
        "title" => "Initial Working Card",
        "loop_id" => loop_id
      })

    {:ok, foreign} =
      HomeWidgets.create(ws_b, %{
        "kind" => "custom_ui",
        "title" => "Foreign Card"
      })

    # Simulate legacy cross-tenant loop_id row to prove runtime auto-refresh still enforces tenant isolation
    SalixStore.Repo.query!(
      "UPDATE home_widgets SET loop_id = $1 WHERE id = $2",
      [loop_id, foreign["id"]]
    )

    # Task Worker runs inside agent_task conversation with NO explicit loop_id in ctx/origin
    worker_ctx = %{
      agent_id:
        "agt1_worker_auto_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive])),
      group_id: ws_a,
      tenant_id: "ten1_test",
      role: "worker",
      home_spaces_enabled: true,
      acting:
        {:person,
         %{
           "provider" => "internal",
           "conversation_kind" => "agent_task",
           "conversation_id" => task_conv_id
         }, "msg_worker_run_1"}
    }

    {res_json, _events} =
      SalixAgent.Tools.DynamicUI.create(
        %{
          "view" => %{
            "type" => "surface",
            "title" => "Worker Refreshed",
            "children" => [%{"type" => "text", "text" => "updated from task worker"}]
          },
          "summary" => "Worker Refreshed"
        },
        worker_ctx
      )

    res = Jason.decode!(res_json)
    assert is_binary(res["ui_ref"])

    {:ok, refreshed} = HomeWidgets.get(ws_a, bound["id"])
    assert refreshed["ui_ref"] == res["ui_ref"]
    assert refreshed["title"] == "Worker Refreshed"
    assert refreshed["phase"] == "pinned"
    assert refreshed["view_rev"] == 2

    # Tenant isolation: ws_b's widget with same loop_id stays untouched
    {:ok, untouched_foreign} = HomeWidgets.get(ws_b, foreign["id"])
    assert untouched_foreign["title"] == "Foreign Card"
    assert untouched_foreign["view_rev"] == 1
  end

  test "P0-5: Loop Capabilities home.widget.refresh runs DynamicUIView.complete/1 and atomically registers home_ui_views" do
    ws = unique_group()

    loop_id =
      "loop_cap_complete_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

    prev_loops_store = SystemsRuntime.get_env(:salix_agent, :loops_store_mod)
    SystemsRuntime.put_env(:salix_agent, :loops_store_mod, HomeRefreshFakeLoopsStore)

    HomeRefreshFakeLoopsStore.put(loop_id, %{
      "id" => loop_id,
      "status" => "active",
      "incarnation" => 1,
      "read_only" => false,
      "config" => %{}
    })

    on_exit(fn ->
      HomeRefreshFakeLoopsStore.erase(loop_id)

      if is_nil(prev_loops_store),
        do: SystemsRuntime.delete_env(:salix_agent, :loops_store_mod),
        else: SystemsRuntime.put_env(:salix_agent, :loops_store_mod, prev_loops_store)
    end)

    seed_loop!(ws, loop_id, 1)

    {:ok, working} =
      HomeWidgets.create(ws, %{
        "kind" => "custom_ui",
        "phase" => "working",
        "title" => "Pending Loop Card",
        "loop_id" => loop_id
      })

    loop_ref = %{
      loop_id: loop_id,
      incarnation: 1,
      agent_id: "agt1_cap_complete",
      session_id: "ses1_cap_complete",
      tenant_id: "ten1_test",
      group_id: ws,
      read_only: false
    }

    # Include cosmetic slips that DynamicUIView.complete/1 normalizes (uppercase tone, unknown icon)
    assert {:ok, %{"status" => "refreshed", "updated" => 1, "ui_ref" => ui_ref}} =
             SalixAgent.Loops.Capabilities.call(loop_ref, "home.widget.refresh", %{
               "view" => %{
                 "type" => "surface",
                 "title" => "Completed Card",
                 "icon" => "nonexistent_icon_xyz",
                 "children" => [
                   %{"type" => "badge", "label" => "OK", "tone" => "SUCCESS"}
                 ]
               },
               "state" => %{}
             })

    {:ok, refreshed} = HomeWidgets.get(ws, working["id"])
    assert refreshed["phase"] == "pinned"
    assert refreshed["ui_ref"] == ui_ref
    assert refreshed["ui_payload"]["view"]["icon"] == nil
    assert hd(refreshed["ui_payload"]["view"]["children"])["tone"] == "success"
    assert {:ok, registered} = HomeWidgets.get_ui_view(ws, ui_ref)
    assert registered["view"]["title"] == "Completed Card"
  end

  test "Round-2 P0-1 & P1-6: Refresh/Reply updates pinned card in place via trailing-dash base64url target_widget_id and rejects builtin, while paused Loop refreshes on Task Worker ui.create" do
    ws = unique_group()
    {:ok, [def_sp]} = HomeSpaces.list(ws)
    {:ok, sp2} = HomeSpaces.create(ws, %{"name" => "RefreshTarget"})

    # Base64url widget ID ending with '-' (trailing hyphen)
    trailing_dash_id = "hwg_AbCdEf012345678-"

    {:ok, pinned} =
      HomeWidgets.create(ws, %{
        "id" => trailing_dash_id,
        "space_id" => sp2["id"],
        "kind" => "custom_ui",
        "phase" => "pinned",
        "size" => "large",
        "sort_order" => 4,
        "title" => "Pinned v1"
      })

    {:ok, _} = HomeWidgets.upsert_records(ws, pinned["id"], %{"saved" => "keep"}, "usr_1")

    # 1-step ui.create(pin: %{}) with implicit trailing-dash target_widget_id refreshes pinned card in place
    ctx_refresh =
      ctx_for(ws, "router", :ordinary, true)
      |> Map.put(:attached_texts, ["Refresh this widget\ntarget_widget_id: #{trailing_dash_id}"])

    {res_json, [_]} =
      SalixAgent.Tools.DynamicUI.create(
        %{
          "view" => %{
            "type" => "surface",
            "title" => "Pinned v2",
            "children" => [%{"type" => "text", "text" => "refreshed"}]
          },
          "summary" => "Pinned v2",
          "pin" => %{"space_id" => def_sp["id"], "size" => "regular"}
        },
        ctx_refresh
      )

    res = Jason.decode!(res_json)
    assert res["pinned"] == true
    assert res["widget_id"] == trailing_dash_id
    assert res["space_id"] == sp2["id"]

    {:ok, after_refresh} = HomeWidgets.get(ws, trailing_dash_id)
    assert after_refresh["title"] == "Pinned v2"
    assert after_refresh["view_rev"] == 2
    assert after_refresh["size"] == "large"
    assert after_refresh["sort_order"] == 4
    assert Enum.any?(after_refresh["records"], &(&1["key"] == "saved" and &1["value"] == "keep"))

    # P1-6: paused Loop bound to agent_task still refreshes widget when Task Worker calls ui.create
    paused_loop_id =
      "loop_paused_r2_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

    paused_task_conv =
      "cnv1_paused_task_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

    now = SystemsClock.system_time(:millisecond)

    assert {:ok, _} =
             SalixStore.Loops.create(%{
               "id" => paused_loop_id,
               "tenant_id" => "ten1_test",
               "group_id" => ws,
               "agent_id" => "agt1_paused_r2",
               "session_id" => "ses1_paused_r2",
               "name" => "Paused Loop",
               "task_conversation_id" => paused_task_conv,
               "trigger" => %{"every_seconds" => 3600},
               "status" => "paused",
               "incarnation" => 1,
               "created_at" => now,
               "updated_at" => now
             })

    {:ok, paused_widget} =
      HomeWidgets.create(ws, %{
        "space_id" => sp2["id"],
        "kind" => "custom_ui",
        "title" => "Paused v1",
        "loop_id" => paused_loop_id
      })

    worker_ctx = %{
      agent_id:
        "agt1_paused_r2_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive])),
      group_id: ws,
      tenant_id: "ten1_test",
      role: "worker",
      home_spaces_enabled: true,
      acting:
        {:person,
         %{
           "provider" => "internal",
           "conversation_kind" => "agent_task",
           "conversation_id" => paused_task_conv
         }, "msg_paused_worker_1"}
    }

    {worker_res_json, _events} =
      SalixAgent.Tools.DynamicUI.create(
        %{
          "view" => %{
            "type" => "surface",
            "title" => "Paused v2",
            "children" => [%{"type" => "text", "text" => "manual run on paused loop"}]
          },
          "summary" => "Paused v2"
        },
        worker_ctx
      )

    worker_res = Jason.decode!(worker_res_json)
    {:ok, paused_after} = HomeWidgets.get(ws, paused_widget["id"])
    assert paused_after["ui_ref"] == worker_res["ui_ref"]
    assert paused_after["title"] == "Paused v2"
    assert paused_after["view_rev"] == 2
  end

  test "Intelligent UI PR 2: refresh_by_source and Loop home.widget.refresh pure data refresh preserves CIR program and home_widget_records" do
    ws = unique_group()

    loop_id =
      "loop_cir_data_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

    seed_loop!(ws, loop_id)

    prev_iui = SystemsRuntime.get_env(:salix_store, :intelligent_ui_enabled)
    SystemsRuntime.put_env(:salix_store, :intelligent_ui_enabled, true)

    on_exit(fn ->
      if is_nil(prev_iui),
        do: SystemsRuntime.delete_env(:salix_store, :intelligent_ui_enabled),
        else: SystemsRuntime.put_env(:salix_store, :intelligent_ui_enabled, prev_iui)
    end)

    code = """
    <UI title="eBPF Net" icon="activity" summary="Net OK">
      const data = useData({ rxMbps: 12, txMbps: 8 });
      const [unit, setUnit] = useState("Mbps", { persist: true });
      <Surface>
        <Grid columns={2}>
          <Metric label="RX" value={data.rxMbps} unit={unit} />
          <Metric label="TX" value={data.txMbps} unit={unit} />
        </Grid>
      </Surface>
    </UI>
    """

    {:ok, cir} = SalixStore.IntelligentUI.Compiler.compile(code)

    initial_ui_ref = SystemsRuntime.Proc.uuid()

    {:ok, widget} =
      HomeWidgets.create(ws, %{
        "kind" => "custom_ui",
        "phase" => "pinned",
        "title" => "eBPF Net",
        "loop_id" => loop_id,
        "ui_ref" => initial_ui_ref,
        "ui_payload" => cir
      })

    {:ok, _} = HomeWidgets.upsert_records(ws, widget["id"], %{"unit" => "Gbps"}, "usr_1")

    # Use real production Reconciler.loop_ref/1 after begin_incarnation
    {:ok, inc1_record} =
      SalixAgent.Loops.begin_incarnation(loop_id, Atom.to_string(node()), "sess_inc1")

    loop_ref = SalixAgent.Loops.Reconciler.loop_ref(inc1_record)
    assert loop_ref.incarnation == 1

    # home.widget.read_state returns ui_ref for caller-supplied CAS loop
    assert {:ok, read_state_res} =
             SalixAgent.Loops.Capabilities.call(loop_ref, "home.widget.read_state", %{})

    assert read_state_res["status"] == "ok"
    assert read_state_res["widget_id"] == widget["id"]
    assert read_state_res["ui_ref"] == initial_ui_ref

    # Pure data refresh without expected_ui_ref succeeds (zero LLM)
    assert {:ok, %{"status" => "refreshed", "updated" => 1, "mode" => "data_only"}} =
             SalixAgent.Loops.Capabilities.call(loop_ref, "home.widget.refresh", %{
               "data" => %{"rxMbps" => 94, "txMbps" => 41}
             })

    {:ok, after_refresh} = HomeWidgets.get(ws, widget["id"])
    assert after_refresh["view_rev"] == 2
    assert after_refresh["ui_ref"] == initial_ui_ref
    assert after_refresh["ui_payload"]["data"] == %{"rxMbps" => 94, "txMbps" => 41}
    # Program fields 100% preserved
    assert after_refresh["ui_payload"]["nodes"] == cir["nodes"]
    assert after_refresh["ui_payload"]["exprs"] == cir["exprs"]
    assert after_refresh["ui_payload"]["consts"] == cir["consts"]
    assert after_refresh["ui_payload"]["state"] == cir["state"]
    assert after_refresh["ui_payload"]["handlers"] == cir["handlers"]
    # Persistent user records 100% preserved
    assert Enum.any?(
             after_refresh["records"],
             &(&1["key"] == "unit" and &1["value"] == "Gbps")
           )

    # Pure data refresh with matching expected_ui_ref succeeds
    assert {:ok, %{"status" => "refreshed", "updated" => 1, "mode" => "data_only"}} =
             SalixAgent.Loops.Capabilities.call(loop_ref, "home.widget.refresh", %{
               "data" => %{"rxMbps" => 95, "txMbps" => 42},
               "expected_ui_ref" => initial_ui_ref
             })

    {:ok, after_cas_ok} = HomeWidgets.get(ws, widget["id"])
    assert after_cas_ok["view_rev"] == 3
    assert after_cas_ok["ui_payload"]["data"] == %{"rxMbps" => 95, "txMbps" => 42}

    # Rejects explicit null / blank / non-string expected_ui_ref (never silently degrades to omitted)
    for bad_ref <- [nil, "", "   ", 123] do
      assert {:error, bad_ref_reason} =
               SalixAgent.Loops.Capabilities.call(loop_ref, "home.widget.refresh", %{
                 "data" => %{"rxMbps" => 1},
                 "expected_ui_ref" => bad_ref
               })

      assert bad_ref_reason =~ "expected_ui_ref"

      assert {:error, {:invalid_field, "expected_ui_ref", _}} =
               HomeWidgets.refresh_by_source(ws, %{loop_id: loop_id}, nil, nil, nil,
                 data: %{"rxMbps" => 1},
                 expected_incarnation: 1,
                 expected_ui_ref: bad_ref
               )
    end

    {:ok, after_bad_ref} = HomeWidgets.get(ws, widget["id"])
    assert after_bad_ref["view_rev"] == 3
    assert after_bad_ref["ui_payload"]["data"] == %{"rxMbps" => 95, "txMbps" => 42}

    # Rejects > 64 KB data payload
    oversized = %{"blob" => String.duplicate("x", 65_600)}

    assert {:error, reason} =
             SalixAgent.Loops.Capabilities.call(loop_ref, "home.widget.refresh", %{
               "data" => oversized
             })

    assert reason =~ "64"

    # Rejects forbidden prototype keys in data
    assert {:error, bad_key_reason} =
             SalixAgent.Loops.Capabilities.call(loop_ref, "home.widget.refresh", %{
               "data" => %{"__proto__" => %{"polluted" => true}}
             })

    assert bad_key_reason =~ "forbidden"

    # External program replacement changes ui_ref -> stale expected_ui_ref is rejected with stale_program
    new_ui_ref = SystemsRuntime.Proc.uuid()

    {:ok, _} =
      HomeWidgets.update(ws, widget["id"], %{"ui_ref" => new_ui_ref, "ui_payload" => cir})

    {:ok, before_stale} = HomeWidgets.get(ws, widget["id"])
    stale_check_rev = before_stale["view_rev"]

    assert {:error, stale_reason} =
             SalixAgent.Loops.Capabilities.call(loop_ref, "home.widget.refresh", %{
               "data" => %{"rxMbps" => 50},
               "expected_ui_ref" => initial_ui_ref
             })

    assert stale_reason =~ "stale_program"

    {:ok, after_stale} = HomeWidgets.get(ws, widget["id"])
    assert after_stale["view_rev"] == stale_check_rev
    assert after_stale["ui_payload"]["data"] == cir["data"]

    # Passing the new expected_ui_ref succeeds
    assert {:ok, %{"status" => "refreshed", "updated" => 1, "mode" => "data_only"}} =
             SalixAgent.Loops.Capabilities.call(loop_ref, "home.widget.refresh", %{
               "data" => %{"rxMbps" => 88, "txMbps" => 33},
               "expected_ui_ref" => new_ui_ref
             })

    {:ok, after_new_ref_ok} = HomeWidgets.get(ws, widget["id"])
    assert after_new_ref_ok["view_rev"] == stale_check_rev + 1
    assert after_new_ref_ok["ui_payload"]["data"] == %{"rxMbps" => 88, "txMbps" => 33}

    # Code refresh returns new ui_ref; pure data refresh with that ui_ref succeeds
    code_v2 = """
    <UI title="eBPF Net v2" icon="activity" summary="Net v2">
      const data = useData({ rxMbps: 1, txMbps: 1 });
      <Surface><Metric label="RX" value={data.rxMbps} /></Surface>
    </UI>
    """

    assert {:ok, %{"status" => "refreshed", "updated" => 1, "ui_ref" => code_v2_ref}} =
             SalixAgent.Loops.Capabilities.call(loop_ref, "home.widget.refresh", %{
               "code" => code_v2
             })

    assert {:ok, %{"status" => "refreshed", "updated" => 1, "mode" => "data_only"}} =
             SalixAgent.Loops.Capabilities.call(loop_ref, "home.widget.refresh", %{
               "data" => %{"rxMbps" => 123, "txMbps" => 45},
               "expected_ui_ref" => code_v2_ref
             })

    {:ok, after_code_data} = HomeWidgets.get(ws, widget["id"])
    assert after_code_data["ui_ref"] == code_v2_ref
    assert after_code_data["ui_payload"]["data"] == %{"rxMbps" => 123, "txMbps" => 45}

    # Stale incarnation is rejected for BOTH pure data AND code refresh (inside PG transaction)
    stale_inc_ref = Map.put(loop_ref, :incarnation, 0)

    assert {:error, stale_inc_reason} =
             SalixAgent.Loops.Capabilities.call(stale_inc_ref, "home.widget.refresh", %{
               "data" => %{"rxMbps" => 10}
             })

    assert stale_inc_reason =~ "stale_incarnation" or stale_inc_reason =~ "no longer current"

    stale_code_ui_ref = SystemsRuntime.Proc.uuid()

    assert {:error, :stale_incarnation} =
             HomeWidgets.refresh_by_source(
               ws,
               %{loop_id: loop_id},
               stale_code_ui_ref,
               cir,
               "Should Not Write",
               register_ui_view: true,
               expected_loop_incarnation: 0
             )

    assert :not_found == HomeWidgets.get_ui_view(ws, stale_code_ui_ref)

    {:ok, after_stale_code} = HomeWidgets.get(ws, widget["id"])
    assert after_stale_code["ui_ref"] == code_v2_ref
    assert after_stale_code["view_rev"] == after_code_data["view_rev"]

    # Paused loop is rejected
    SalixStore.Repo.query!(
      "UPDATE agent_loops SET status = 'paused' WHERE group_id = $1 AND id = $2",
      [ws, loop_id]
    )

    assert {:error, paused_reason} =
             SalixAgent.Loops.Capabilities.call(loop_ref, "home.widget.refresh", %{
               "data" => %{"rxMbps" => 10}
             })

    assert paused_reason =~ "stale_incarnation" or paused_reason =~ "no longer current"

    # Missing loop record is rejected (never falls through)
    SalixStore.Repo.query!("DELETE FROM agent_loops WHERE group_id = $1 AND id = $2", [
      ws,
      loop_id
    ])

    assert {:error, missing_reason} =
             SalixAgent.Loops.Capabilities.call(loop_ref, "home.widget.refresh", %{
               "data" => %{"rxMbps" => 70}
             })

    assert missing_reason =~ "stale_incarnation" or missing_reason =~ "no longer current"

    # Pure data refresh rejects non-CIR (v5) widgets with invalid_field (real 6-arg call)
    non_cir_loop =
      "loop_v5_only_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

    seed_loop!(ws, non_cir_loop)

    {:ok, v5_widget} =
      HomeWidgets.create(ws, %{
        "kind" => "custom_ui",
        "phase" => "pinned",
        "title" => "Legacy v5",
        "loop_id" => non_cir_loop,
        "ui_ref" => SystemsRuntime.Proc.uuid(),
        "ui_payload" => %{"version" => 5, "view" => %{"type" => "surface", "children" => []}}
      })

    assert {:error, {:invalid_field, "data", "target widget is not a CIR v1 program"}} =
             HomeWidgets.refresh_by_source(ws, %{loop_id: non_cir_loop}, nil, nil, nil,
               data: %{"k" => 1},
               expected_incarnation: 0
             )

    {:ok, untouched_v5} = HomeWidgets.get(ws, v5_widget["id"])
    assert untouched_v5["view_rev"] == 1
    assert untouched_v5["ui_payload"]["version"] == 5
  end

  test "home.widget.pin schema exposes base_view_rev and returns structured conflict JSON without crashing" do
    pin_schema = SalixAgent.Tools.HomeWidgets.schema("home.widget.pin")
    assert Map.has_key?(pin_schema["properties"], "base_view_rev")

    ws = "grp_pin_cas_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    :ok = HomeSpaces.ensure_default_space(ws)
    ctx = ctx_for(ws, "router")

    ui_ref1 = SystemsRuntime.Proc.uuid()
    ui_ref2 = SystemsRuntime.Proc.uuid()

    payload1 = %{
      "version" => 5,
      "summary" => "v1",
      "view" => %{"type" => "surface", "title" => "V1", "children" => []}
    }

    payload2 = %{
      "version" => 5,
      "summary" => "v2",
      "view" => %{"type" => "surface", "title" => "V2", "children" => []}
    }

    assert :ok = HomeWidgets.register_ui_view(ws, ui_ref1, payload1)
    assert :ok = HomeWidgets.register_ui_view(ws, ui_ref2, payload2)

    {:ok, widget} =
      HomeWidgets.create(ws, %{
        "kind" => "custom_ui",
        "phase" => "pinned",
        "title" => "Starter",
        "ui_ref" => ui_ref1,
        "ui_payload" => payload1
      })

    # Bump view_rev to 2
    {:ok, bumped} = HomeWidgets.update(ws, widget["id"], %{"ui_payload" => payload2})
    assert bumped["view_rev"] == 2

    # Stale base_view_rev == 1 returns structured conflict JSON (no tuple to_string crash)
    conflict =
      SalixAgent.Tools.HomeWidgets.widget_pin(
        %{
          "widget_id" => widget["id"],
          "ui_ref" => ui_ref2,
          "base_view_rev" => 1
        },
        ctx
      )
      |> Jason.decode!()

    assert conflict["error"] == "conflict"
    assert conflict["latest"]["id"] == widget["id"]
    assert conflict["latest"]["view_rev"] == 2
    refute Map.has_key?(conflict["latest"], "ui_payload")

    # Matching base_view_rev == 2 succeeds
    ok_res =
      SalixAgent.Tools.HomeWidgets.widget_pin(
        %{
          "widget_id" => widget["id"],
          "ui_ref" => ui_ref2,
          "title" => "Replaced",
          "base_view_rev" => 2
        },
        ctx
      )
      |> Jason.decode!()

    assert ok_res["widget"]["id"] == widget["id"]
    assert ok_res["widget"]["title"] == "Replaced"
    assert ok_res["widget"]["view_rev"] == 3
  end

  test "home.widget.pin resolves CIR v1 payloads stored in AgentWorkspace VFS fallback" do
    ws = "grp_cir_vfs_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    :ok = HomeSpaces.ensure_default_space(ws)
    ctx = ctx_for(ws, "router")
    agent_id = ctx.agent_id

    {:ok, cir_payload} =
      SalixStore.IntelligentUI.Compiler.compile(
        "<UI><Surface><Text>Live CIR</Text></Surface></UI>"
      )

    {:ok, event} =
      SalixAgent.StorageAuthorization.prepare_write(
        agent_id,
        "/.salix/ui/cir_vfs_fallback.json",
        Jason.encode!(cir_payload),
        ctx
      )

    assert {:ok, _committed} =
             SalixAgent.AgentWorkspace.seed_operation(
               agent_id,
               "op_cir_vfs_#{SystemsRuntime.Proc.unique_integer([:positive])}",
               %{"ok" => true},
               [event]
             )

    ui_ref = event["ref"]["uuid"]

    pinned =
      SalixAgent.Tools.HomeWidgets.widget_pin(
        %{"ui_ref" => ui_ref, "title" => "CIR VFS Card"},
        ctx
      )
      |> Jason.decode!()

    assert pinned["widget"]["ui_ref"] == ui_ref
    assert pinned["widget"]["title"] == "CIR VFS Card"
    {:ok, stored} = HomeWidgets.get(ws, pinned["widget"]["id"])
    assert stored["ui_payload"]["format"] == "cir/1"
  end

  test "ImRouter.provider_tool_context forwards target_widget_id(s) only when allowed and not person_superseded" do
    ws = unique_group()
    w1 = "hwg_11111111-1111-4111-8111-111111111101"
    w2 = "hwg_11111111-1111-4111-8111-111111111102"

    base =
      ctx_for(ws, "router")
      |> Map.merge(%{
        session_id: SalixStore.Ids.new_session_id(),
        target_widget_id: w1,
        target_widget_ids: [w1, w2]
      })

    forwarded = SalixAgent.Tools.ImRouter.provider_tool_context(base)
    assert forwarded["target_widget_id"] == w1
    assert forwarded["target_widget_ids"] == [w1, w2]

    # Superseded person turn strips target_widget context
    slack_origin = %{
      "provider" => "slack",
      "source_actor_type" => "provider_user",
      "provider_context" => %{"connect_id" => "c1", "channel_id" => "C1", "thread_ts" => "1700.1"},
      "source_message_id" => "msg_1"
    }

    superseded =
      Map.merge(base, %{
        acting: {:person, slack_origin, "msg_1"},
        pending_reply_targets: [],
        source_message_ids: ["msg_1", "schedule:sch1:1"],
        trusted_origins: [slack_origin]
      })

    assert SalixAgent.Tools.TaskCard.person_superseded?(superseded)
    ctx_superseded = SalixAgent.Tools.ImRouter.provider_tool_context(superseded)
    refute Map.has_key?(ctx_superseded, "target_widget_id")
    refute Map.has_key?(ctx_superseded, "target_widget_ids")

    # Restricted collaboration policy strips target_widget context
    ctx_collab =
      SalixAgent.Tools.ImRouter.provider_tool_context(
        Map.put(base, :collaboration_policy, :restricted)
      )

    refute Map.has_key?(ctx_collab, "target_widget_id")
    refute Map.has_key?(ctx_collab, "target_widget_ids")

    # Restricted guest policy strips target_widget context (HomeSpaces.allowed_tool? is false)
    ctx_guest =
      SalixAgent.Tools.ImRouter.provider_tool_context(Map.put(base, :guest_policy, :restricted))

    refute Map.has_key?(ctx_guest, "target_widget_id")
    refute Map.has_key?(ctx_guest, "target_widget_ids")
  end

  test "target_widget_id extraction handles CJK/backticks, blocks multi-ID ambiguity, loop/external origins, and worker prose injection" do
    ws = unique_group()
    {:ok, [sp]} = HomeSpaces.list(ws)

    w1 = "hwg_22222222-2222-4222-8222-222222222201"
    w2 = "hwg_22222222-2222-4222-8222-222222222202"

    {:ok, _} =
      HomeWidgets.create(ws, %{
        "id" => w1,
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Card 1"
      })

    {:ok, _} =
      HomeWidgets.create(ws, %{
        "id" => w2,
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Card 2"
      })

    router = ctx_for(ws, "router")

    # CJK-adjacent & backtick marker
    cjk_ctx = Map.put(router, :attached_texts, ["卡片target_widget_id：`#{w1}`"])
    assert Tool.resolve_implicit_target_widget_ids(cjk_ctx) == [w1]
    assert Tool.resolve_pin_target_widget_id(ws, %{}, cjk_ctx) == w1

    # Multiple distinct IDs -> both returned in ids list, but pin target is nil (no blind overwrite)
    multi_ctx =
      Map.put(router, :attached_texts, [
        "target_widget_id: #{w1}\ntarget_widget_id = #{w2}"
      ])

    assert Tool.resolve_implicit_target_widget_ids(multi_ctx) == [w1, w2]
    assert Tool.resolve_pin_target_widget_id(ws, %{}, multi_ctx) == nil

    # Loop wake origin and external (slack) origin are NEVER scanned
    loop_ctx =
      router
      |> Map.put(:attached_texts, ["target_widget_id: #{w1}"])
      |> Map.put(:trusted_origins, [%{"provider" => "loop", "target_widget_id" => w1}])

    assert Tool.resolve_implicit_target_widget_ids(loop_ctx) == []

    slack_ctx =
      router
      |> Map.put(:attached_texts, ["target_widget_id: #{w1}"])
      |> Map.put(:trusted_origins, [%{"provider" => "slack", "target_widget_id" => w1}])

    assert Tool.resolve_implicit_target_widget_ids(slack_ctx) == []

    # Worker NEVER reads turn_text/attached_texts/bare target_widget_id; only sealed agent_task origin
    worker_prose =
      ctx_for(ws, "worker")
      |> Map.merge(%{
        target_widget_id: w1,
        turn_text: "target_widget_id: #{w1}",
        attached_texts: ["target_widget_id: #{w1}"]
      })

    assert Tool.resolve_implicit_target_widget_ids(worker_prose) == []

    worker_sealed =
      ctx_for(ws, "worker")
      |> Map.merge(%{
        task_conversation_id: "cnv1_sealed_task",
        trusted_origins: [
          %{
            "provider" => "internal",
            "conversation_kind" => "agent_task",
            "conversation_id" => "cnv1_sealed_task",
            "target_widget_id" => w1
          }
        ]
      })

    assert Tool.resolve_implicit_target_widget_ids(worker_sealed) == [w1]
  end

  test "unified Worker write authorization across home.widget.update, home.widget.pin, ui.create(pin), business_key bypass, CollaborationPolicy, and home.widget.remove" do
    ws = unique_group()
    {:ok, [sp]} = HomeSpaces.list(ws)
    now = SystemsClock.system_time(:millisecond)

    worker_a = "agt1_auth_a_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    worker_b = "agt1_auth_b_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    ses_a = SalixStore.Ids.new_session_id()
    ses_a_other = SalixStore.Ids.new_session_id()
    ses_b = SalixStore.Ids.new_session_id()

    for aid <- [worker_a, worker_b] do
      SalixStore.Repo.query!(
        """
        INSERT INTO salix_agents
          (agent_id, tenant_id, group_id, role, config_revision, config_payload, owner_node, owner_epoch, root_revision)
        VALUES ($1, 'ten1_test', $2, 'worker', 1, ''::bytea, 'owner', 1, 1)
        ON CONFLICT (agent_id) DO NOTHING
        """,
        [aid, ws]
      )
    end

    # Seed valid UI view for home.widget.pin
    ui_ref = SystemsRuntime.Proc.uuid()

    ui_payload = %{
      "version" => 5,
      "summary" => "Updated View",
      "view" => %{
        "type" => "surface",
        "title" => "Updated",
        "children" => [%{"type" => "text", "text" => "ok"}]
      }
    }

    assert :ok = HomeWidgets.register_ui_view(ws, ui_ref, ui_payload)

    cir_view = %{
      "type" => "surface",
      "title" => "Dynamic UI Update",
      "children" => [%{"type" => "text", "text" => "hello"}]
    }

    # Seed 4 cards:
    # (1) Task Loop card (source_conversation_id overwritten by Router, only source_loop_task_id matches Task A)
    task_a = "cnv1_auth_task_a_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    task_loop_id = "lop1_auth_task_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    {:ok, _} =
      SalixStore.Loops.create(%{
        "id" => task_loop_id,
        "tenant_id" => "ten1_test",
        "group_id" => ws,
        "agent_id" => worker_a,
        "session_id" => ses_a,
        "task_conversation_id" => task_a,
        "name" => "Task A Loop",
        "trigger" => %{"every_minutes" => 15},
        "status" => "active",
        "config" => %{},
        "incarnation" => 1,
        "created_at" => now,
        "updated_at" => now
      })

    {:ok, w_task_loop} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "phase" => "pinned",
        "title" => "Task Loop Card",
        "loop_id" => task_loop_id
      })

    # Simulate Router reply overwriting source_conversation_id
    SalixStore.Repo.query!(
      "UPDATE home_widgets SET source_conversation_id = 'cnv1_router_main' WHERE id = $1",
      [w_task_loop["id"]]
    )

    # (2) Schedule card owned by worker_a + ses_a
    sched_id = "sch1_auth_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    {:ok, _} =
      SalixStore.Schedules.create(
        %{
          "id" => sched_id,
          "receiver" => "agent",
          "agent_id" => worker_a,
          "session_id" => ses_a,
          "prompt" => "refresh",
          "interval_minutes" => 15,
          "status" => "active",
          "payload" => %{"agent_group_id" => ws},
          "created_at" => now,
          "updated_at" => now
        },
        now + 60_000
      )

    {:ok, w_sched} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "phase" => "pinned",
        "title" => "Schedule Card",
        "schedule_id" => sched_id
      })

    # (3) Non-task Loop card owned by worker_a
    free_loop_id = "lop1_auth_free_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    {:ok, _} =
      SalixStore.Loops.create(%{
        "id" => free_loop_id,
        "tenant_id" => "ten1_test",
        "group_id" => ws,
        "agent_id" => worker_a,
        "session_id" => ses_a,
        "name" => "Free Loop",
        "trigger" => %{"every_minutes" => 15},
        "status" => "active",
        "config" => %{},
        "incarnation" => 1,
        "created_at" => now,
        "updated_at" => now
      })

    {:ok, w_free_loop} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "phase" => "pinned",
        "title" => "Free Loop Card",
        "loop_id" => free_loop_id
      })

    # (4) Sealed-origin card
    {:ok, w_sealed} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "phase" => "pinned",
        "title" => "Sealed Target Card"
      })

    assert_all_3_denied = fn ctx, widget_id ->
      assert %{"error" => "forbidden"} =
               Jason.decode!(
                 Tool.widget_update(%{"widget_id" => widget_id, "title" => "Hacked"}, ctx)
               )

      assert %{"error" => "forbidden"} =
               Jason.decode!(
                 Tool.widget_pin(%{"widget_id" => widget_id, "ui_ref" => ui_ref}, ctx)
               )

      {dui_json, _} =
        SalixAgent.Tools.DynamicUI.create(
          %{"view" => cir_view, "summary" => "Hacked", "pin" => %{"widget_id" => widget_id}},
          ctx
        )

      dui = Jason.decode!(dui_json)
      assert dui["pinned"] == false
      assert dui["pin_error"] == "forbidden"
      assert is_binary(dui["ui_ref"])
    end

    assert_all_3_allowed = fn ctx, widget_id ->
      assert %{"widget" => %{"id" => ^widget_id}} =
               Jason.decode!(
                 Tool.widget_update(%{"widget_id" => widget_id, "title" => "OK Update"}, ctx)
               )

      assert %{"widget" => %{"id" => ^widget_id}} =
               Jason.decode!(
                 Tool.widget_pin(%{"widget_id" => widget_id, "ui_ref" => ui_ref}, ctx)
               )

      {dui_json, _} =
        SalixAgent.Tools.DynamicUI.create(
          %{"view" => cir_view, "summary" => "OK DUI", "pin" => %{"widget_id" => widget_id}},
          ctx
        )

      dui = Jason.decode!(dui_json)
      assert dui["pinned"] == true
      assert dui["widget_id"] == widget_id
    end

    # A. Unowned / prompt-injected Worker B -> ALL 3 DENIED
    worker_b_injected =
      ctx_for(ws, "worker")
      |> Map.merge(%{
        agent_id: worker_b,
        session_id: ses_b,
        target_widget_id: w_task_loop["id"],
        turn_text: "target_widget_id: #{w_task_loop["id"]}",
        trusted_origins: [
          %{
            "provider" => "loop",
            "conversation_kind" => "agent_task",
            "target_widget_id" => w_task_loop["id"]
          }
        ]
      })

    assert_all_3_denied.(worker_b_injected, w_task_loop["id"])
    assert_all_3_denied.(worker_b_injected, w_sched["id"])

    # B. business_key bypass: Worker B omits widget_id and passes victim's loop_id / schedule_id / builtin
    for evil_args <- [
          %{"loop_id" => task_loop_id, "ui_ref" => ui_ref},
          %{"schedule_id" => sched_id, "ui_ref" => ui_ref},
          %{"kind" => "builtin", "builtin_type" => "clock"}
        ] do
      assert %{"error" => "forbidden"} =
               Jason.decode!(Tool.widget_pin(evil_args, worker_b_injected))

      {dui_json, _} =
        SalixAgent.Tools.DynamicUI.create(
          %{"view" => cir_view, "summary" => "Bypass", "pin" => Map.delete(evil_args, "ui_ref")},
          worker_b_injected
        )

      dui = Jason.decode!(dui_json)
      assert dui["pinned"] == false
      assert dui["pin_error"] == "forbidden"
      assert is_binary(dui["ui_ref"])
    end

    # Victim cards are completely untouched
    assert {:ok, %{"title" => "Task Loop Card"}} = HomeWidgets.get(ws, w_task_loop["id"])
    assert {:ok, %{"title" => "Schedule Card"}} = HomeWidgets.get(ws, w_sched["id"])

    # C. Same agent_id (worker_a) with DIFFERENT session_id -> schedule card DENIED on all 3 entries!
    same_agent_other_session =
      ctx_for(ws, "worker")
      |> Map.merge(%{agent_id: worker_a, session_id: ses_a_other})

    assert_all_3_denied.(same_agent_other_session, w_sched["id"])

    # D. Restricted collaboration worker -> ALL 3 + new pin DENIED
    collab_worker =
      ctx_for(ws, "worker")
      |> Map.merge(%{
        agent_id: worker_a,
        session_id: ses_a,
        collaboration_policy: :restricted
      })

    assert_all_3_denied.(collab_worker, w_sched["id"])

    {collab_new_json, _} =
      SalixAgent.Tools.DynamicUI.create(
        %{"view" => cir_view, "summary" => "Collab New", "pin" => %{"title" => "Sneak"}},
        collab_worker
      )

    collab_new = Jason.decode!(collab_new_json)
    assert collab_new["pinned"] == false
    assert collab_new["pin_error"] == "forbidden"

    # E. Authorized Workers PASS all 3 write entries:
    # (1) Task Loop worker (via source_loop_task_id even with Router source_conversation_id)
    task_worker_ctx =
      ctx_for(ws, "worker")
      |> Map.merge(%{agent_id: worker_a, session_id: ses_a, task_conversation_id: task_a})

    assert_all_3_allowed.(task_worker_ctx, w_task_loop["id"])

    # (2a) Schedule worker via :session_id
    sched_worker_ctx =
      ctx_for(ws, "worker")
      |> Map.merge(%{agent_id: worker_a, session_id: ses_a})

    assert_all_3_allowed.(sched_worker_ctx, w_sched["id"])

    # (2b) Schedule worker via :task_worker_session_id (StationToolCalls shape)
    sched_station_ctx =
      ctx_for(ws, "worker")
      |> Map.merge(%{agent_id: worker_a, task_worker_session_id: ses_a})

    assert_all_3_allowed.(sched_station_ctx, w_sched["id"])

    # (3) Non-task Loop worker
    assert_all_3_allowed.(sched_worker_ctx, w_free_loop["id"])

    # (4) Sealed agent_task origin target_widget_id
    sealed_task = "cnv1_sealed_auth_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    sealed_worker_ctx =
      ctx_for(ws, "worker")
      |> Map.merge(%{
        agent_id: worker_b,
        session_id: ses_b,
        task_conversation_id: sealed_task,
        trusted_origins: [
          %{
            "provider" => "internal",
            "conversation_kind" => "agent_task",
            "conversation_id" => sealed_task,
            "target_widget_id" => w_sealed["id"]
          }
        ]
      })

    assert_all_3_allowed.(sealed_worker_ctx, w_sealed["id"])

    # F. home.widget.remove ALWAYS rejects Worker even on its own card
    assert %{"error" => "forbidden"} =
             Jason.decode!(
               Tool.widget_remove(%{"widget_id" => w_task_loop["id"]}, task_worker_ctx)
             )
  end

  test "DynamicUI maybe_refresh_bound_home_widgets enforces explicit loop_id/schedule_id priority, real Capabilities loop_incarnation, and rejects mixed origins" do
    ws = unique_group()
    {:ok, [sp]} = HomeSpaces.list(ws)
    now = SystemsClock.system_time(:millisecond)

    worker_id = "agt1_ref_iso_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    session_id = SalixStore.Ids.new_session_id()
    task_conv_id = "cnv1_ref_iso_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    SalixStore.Repo.query!(
      """
      INSERT INTO salix_agents
        (agent_id, tenant_id, group_id, role, config_revision, config_payload, owner_node, owner_epoch, root_revision)
      VALUES ($1, 'ten1_test', $2, 'worker', 1, ''::bytea, 'owner', 1, 1)
      ON CONFLICT (agent_id) DO NOTHING
      """,
      [worker_id, ws]
    )

    loop_id = "lop1_iso_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    sched_id = "sch1_iso_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    {:ok, loop_row} =
      SalixStore.Loops.create(%{
        "id" => loop_id,
        "tenant_id" => "ten1_test",
        "group_id" => ws,
        "agent_id" => worker_id,
        "session_id" => session_id,
        "task_conversation_id" => task_conv_id,
        "name" => "Iso Loop",
        "trigger" => %{"every_minutes" => 15},
        "status" => "active",
        "config" => %{},
        "ifc" => %{"creator" => SalixAgent.Principal.encode!({:comma_user, "usr1_creator"})},
        "incarnation" => 3,
        "created_at" => now,
        "updated_at" => now
      })

    {:ok, _} =
      SalixStore.Schedules.create(
        %{
          "id" => sched_id,
          "receiver" => "agent",
          "agent_id" => worker_id,
          "session_id" => session_id,
          "prompt" => "unrelated sched",
          "interval_minutes" => 15,
          "status" => "active",
          "payload" => %{"agent_group_id" => ws},
          "created_at" => now,
          "updated_at" => now
        },
        now + 60_000
      )

    {:ok, w_loop} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "phase" => "pinned",
        "title" => "Loop Card V1",
        "loop_id" => loop_id
      })

    {:ok, w_sched} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "phase" => "pinned",
        "title" => "Schedule Card V1",
        "schedule_id" => sched_id
      })

    # 1. Mixed explicit loop_id + schedule_id skips auto-refresh (neither card touched)
    mixed_ctx =
      ctx_for(ws, "worker")
      |> Map.merge(%{
        agent_id: worker_id,
        session_id: session_id,
        acting:
          {:person,
           %{
             "provider" => "loop",
             "loop_id" => loop_id,
             "loop_incarnation" => 3,
             "schedule_id" => sched_id
           }, "loop:#{loop_id}:mix"}
      })

    SalixAgent.Tools.DynamicUI.create(
      %{
        "view" => %{
          "type" => "surface",
          "title" => "Mixed Ignored",
          "children" => [%{"type" => "text", "text" => "mixed"}]
        },
        "summary" => "Mixed Ignored"
      },
      mixed_ctx
    )

    assert {:ok, %{"title" => "Loop Card V1"}} = HomeWidgets.get(ws, w_loop["id"])
    assert {:ok, %{"title" => "Schedule Card V1"}} = HomeWidgets.get(ws, w_sched["id"])

    # 2. Real SalixAgent.Principal.loop_origin + loop_incarnation stamping blocks stale (2 < 3) and refreshes live (3 == 3) ONLY for w_loop
    base_loop_origin =
      SalixAgent.Principal.loop_origin(loop_id, SalixAgent.Loops.creator(loop_row))

    assert is_map(base_loop_origin)

    stale_loop_origin = Map.put(base_loop_origin, "loop_incarnation", 2)

    stale_ctx =
      ctx_for(ws, "worker")
      |> Map.merge(%{
        agent_id: worker_id,
        session_id: session_id,
        acting: {:person, stale_loop_origin, "loop:#{loop_id}:stale"}
      })

    SalixAgent.Tools.DynamicUI.create(
      %{
        "view" => %{
          "type" => "surface",
          "title" => "Stale Refresh",
          "children" => [%{"type" => "text", "text" => "stale"}]
        },
        "summary" => "Stale Refresh"
      },
      stale_ctx
    )

    assert {:ok, %{"title" => "Loop Card V1"}} = HomeWidgets.get(ws, w_loop["id"])
    assert {:ok, %{"title" => "Schedule Card V1"}} = HomeWidgets.get(ws, w_sched["id"])

    live_loop_origin = Map.put(base_loop_origin, "loop_incarnation", loop_row["incarnation"])

    live_ctx =
      ctx_for(ws, "worker")
      |> Map.merge(%{
        agent_id: worker_id,
        session_id: session_id,
        acting: {:person, live_loop_origin, "loop:#{loop_id}:live"}
      })

    SalixAgent.Tools.DynamicUI.create(
      %{
        "view" => %{
          "type" => "surface",
          "title" => "Loop Card V2",
          "children" => [%{"type" => "text", "text" => "fresh"}]
        },
        "summary" => "Loop Card V2"
      },
      live_ctx
    )

    assert {:ok, %{"title" => "Loop Card V2"}} = HomeWidgets.get(ws, w_loop["id"])
    assert {:ok, %{"title" => "Schedule Card V1"}} = HomeWidgets.get(ws, w_sched["id"])

    # 3. Explicit schedule_id wake in a session that ALSO has an active Task Loop refreshes ONLY w_sched (NOT w_loop!)
    sched_ctx =
      ctx_for(ws, "worker")
      |> Map.merge(%{
        agent_id: worker_id,
        session_id: session_id,
        conversation_id: task_conv_id,
        task_conversation_id: task_conv_id,
        acting:
          {:person,
           %{
             "provider" => "schedule",
             "schedule_id" => sched_id
           }, "schedule:#{sched_id}:1"}
      })

    SalixAgent.Tools.DynamicUI.create(
      %{
        "view" => %{
          "type" => "surface",
          "title" => "Schedule Card V2",
          "children" => [%{"type" => "text", "text" => "sched fresh"}]
        },
        "summary" => "Schedule Card V2"
      },
      sched_ctx
    )

    assert {:ok, %{"title" => "Loop Card V2"}} = HomeWidgets.get(ws, w_loop["id"])
    assert {:ok, %{"title" => "Schedule Card V2"}} = HomeWidgets.get(ws, w_sched["id"])

    # 4. Mixed-incarnation batch for the SAME loop_id (inc 2 + inc 3, no single acting) skips auto-refresh
    mixed_inc_ctx =
      ctx_for(ws, "worker")
      |> Map.merge(%{
        agent_id: worker_id,
        session_id: session_id,
        acting: :none,
        trusted_origins: [
          %{"provider" => "loop", "loop_id" => loop_id, "loop_incarnation" => 2},
          %{"provider" => "loop", "loop_id" => loop_id, "loop_incarnation" => 3}
        ]
      })

    SalixAgent.Tools.DynamicUI.create(
      %{
        "view" => %{
          "type" => "surface",
          "title" => "Mixed Incarnation Should Skip",
          "children" => [%{"type" => "text", "text" => "skip"}]
        },
        "summary" => "Mixed Incarnation Should Skip"
      },
      mixed_inc_ctx
    )

    assert {:ok, %{"title" => "Loop Card V2"}} = HomeWidgets.get(ws, w_loop["id"])

    # 5. Explicit provider: "loop" missing loop_incarnation skips auto-refresh
    missing_inc_ctx =
      ctx_for(ws, "worker")
      |> Map.merge(%{
        agent_id: worker_id,
        session_id: session_id,
        acting: :none,
        trusted_origins: [
          %{"provider" => "loop", "loop_id" => loop_id}
        ]
      })

    SalixAgent.Tools.DynamicUI.create(
      %{
        "view" => %{
          "type" => "surface",
          "title" => "Missing Incarnation Should Skip",
          "children" => [%{"type" => "text", "text" => "skip"}]
        },
        "summary" => "Missing Incarnation Should Skip"
      },
      missing_inc_ctx
    )

    assert {:ok, %{"title" => "Loop Card V2"}} = HomeWidgets.get(ws, w_loop["id"])

    # 6. Batched multiple distinct schedule_ids (no single acting) in a Worker Session that also owns
    #    an unrelated active Loop skips auto-refresh completely (never falls back to resolve_active_task_loop_ids).
    sched_id_2 = "sch1_iso2_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    {:ok, _} =
      SalixStore.Schedules.create(
        %{
          "id" => sched_id_2,
          "receiver" => "agent",
          "agent_id" => worker_id,
          "session_id" => session_id,
          "prompt" => "second batched sched",
          "interval_minutes" => 15,
          "status" => "active",
          "payload" => %{"agent_group_id" => ws},
          "created_at" => now,
          "updated_at" => now
        },
        now + 60_000
      )

    {:ok, w_sched_2} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "phase" => "pinned",
        "title" => "Schedule Card 2 V1",
        "schedule_id" => sched_id_2
      })

    batched_multi_sched_ctx =
      ctx_for(ws, "worker")
      |> Map.merge(%{
        agent_id: worker_id,
        session_id: session_id,
        conversation_id: task_conv_id,
        task_conversation_id: task_conv_id,
        acting: :none,
        trusted_origins: [
          %{"provider" => "schedule", "schedule_id" => sched_id},
          %{"provider" => "schedule", "schedule_id" => sched_id_2}
        ]
      })

    SalixAgent.Tools.DynamicUI.create(
      %{
        "view" => %{
          "type" => "surface",
          "title" => "Multi Schedule Conflict Should Skip",
          "children" => [%{"type" => "text", "text" => "skip"}]
        },
        "summary" => "Multi Schedule Conflict Should Skip"
      },
      batched_multi_sched_ctx
    )

    assert {:ok, %{"title" => "Loop Card V2"}} = HomeWidgets.get(ws, w_loop["id"])
    assert {:ok, %{"title" => "Schedule Card V2"}} = HomeWidgets.get(ws, w_sched["id"])
    assert {:ok, %{"title" => "Schedule Card 2 V1"}} = HomeWidgets.get(ws, w_sched_2["id"])
  end

  test "RoundConfig never scans creatorless/no-origin messages and non-task Loop worker is isolated by session_id" do
    ws = unique_group()
    {:ok, [sp]} = HomeSpaces.list(ws)
    now = SystemsClock.system_time(:millisecond)

    {:ok, victim} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "phase" => "pinned",
        "title" => "Victim Card"
      })

    # 1. No-origin message (trusted_origin: nil, e.g. creatorless Loop wake) is NEVER scanned in InternalSession or map context
    msg_no_origin = %{
      "role" => "user",
      "content" => "Background loop:\ntarget_widget_id: #{victim["id"]}",
      "source_message_id" => "loop:lop1_anon:1",
      "trusted_origin" => nil
    }

    assert [] ==
             SalixAgent.RoundConfig.current_activation_target_widget_ids(
               %{
                 input_messages: [msg_no_origin],
                 turn_text: msg_no_origin["content"],
                 attached_texts: [msg_no_origin["content"]],
                 trusted_origins: []
               },
               ["loop:lop1_anon:1"],
               role: "router"
             )

    session =
      SalixAgent.InternalSession.new("agt_no_origin", "ses_no_origin")
      |> SalixAgent.InternalSession.apply_events([
        %{
          "type" => "delivery",
          "message_id" => 1,
          "from_queue" => true,
          "role" => "user",
          "content" => "Background loop:\ntarget_widget_id: #{victim["id"]}",
          "source_message_id" => "loop:lop1_anon:1",
          "trusted_origin" => nil,
          "created_at" => now
        }
      ])

    assert [] ==
             SalixAgent.RoundConfig.current_activation_target_widget_ids(
               session,
               ["loop:lop1_anon:1"],
               role: "router"
             )

    # 2. Non-task Loop worker (scope.task == nil): matching session_id authorized, different session_id on same agent_id forbidden
    worker_id = "agt1_nontask_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    ses_a = SalixStore.Ids.new_session_id()
    ses_b = SalixStore.Ids.new_session_id()

    SalixStore.Repo.query!(
      """
      INSERT INTO salix_agents
        (agent_id, tenant_id, group_id, role, config_revision, config_payload, owner_node, owner_epoch, root_revision)
      VALUES ($1, 'ten1_test', $2, 'worker', 1, ''::bytea, 'owner', 1, 1)
      ON CONFLICT (agent_id) DO NOTHING
      """,
      [worker_id, ws]
    )

    loop_a = "lop1_nt_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    {:ok, _} =
      SalixStore.Loops.create(%{
        "id" => loop_a,
        "tenant_id" => "ten1_test",
        "group_id" => ws,
        "agent_id" => worker_id,
        "session_id" => ses_a,
        "name" => "Non-task Loop A",
        "trigger" => %{"every_minutes" => 15},
        "status" => "active",
        "config" => %{},
        "created_at" => now,
        "updated_at" => now
      })

    {:ok, w_nt} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "phase" => "pinned",
        "title" => "Non-Task Loop Card",
        "loop_id" => loop_a
      })

    ctx_a =
      ctx_for(ws, "worker")
      |> Map.merge(%{agent_id: worker_id, session_id: ses_a})

    ctx_b =
      ctx_for(ws, "worker")
      |> Map.merge(%{agent_id: worker_id, session_id: ses_b})

    assert {:ok, _} =
             SalixAgent.Tools.HomeWidgets.authorize_widget_write(ws, w_nt["id"], ctx_a)

    assert {:error, :forbidden} =
             SalixAgent.Tools.HomeWidgets.authorize_widget_write(ws, w_nt["id"], ctx_b)

    # Worker missing agent_id fails closed on resolve_worker_scope, and missing session_id fails closed on authorize_widget_write
    assert :error =
             SalixAgent.Tools.HomeWidgets.resolve_worker_scope(%{role: "worker"})

    assert {:error, :forbidden} =
             SalixAgent.Tools.HomeWidgets.authorize_widget_write(
               ws,
               w_nt["id"],
               ctx_for(ws, "worker") |> Map.merge(%{agent_id: worker_id, session_id: nil})
             )

    # 3. Worker expected_revision fencing blocks forged/stale expected_revision across all three write entrypoints
    {:ok, rev_card} = HomeWidgets.get(ws, w_nt["id"])
    cur_rev = rev_card["revision"]

    # (a) home.widget.update rejects forged rev + 1
    upd_conflict =
      Jason.decode!(
        SalixAgent.Tools.HomeWidgets.widget_update(
          %{
            "widget_id" => w_nt["id"],
            "title" => "Forged Update",
            "expected_revision" => cur_rev + 1
          },
          ctx_a
        )
      )

    assert upd_conflict["error"] == "conflict"
    assert upd_conflict["latest"]["revision"] == cur_rev
    assert {:ok, %{"title" => "Non-Task Loop Card"}} = HomeWidgets.get(ws, w_nt["id"])

    # (b) home.widget.pin (update branch) rejects forged rev + 1
    pin_conflict =
      Jason.decode!(
        SalixAgent.Tools.HomeWidgets.widget_pin(
          %{
            "widget_id" => w_nt["id"],
            "title" => "Forged Pin",
            "expected_revision" => cur_rev + 1,
            "ui_payload" => %{
              "version" => 4,
              "view" => %{"type" => "surface", "children" => []}
            }
          },
          ctx_a
        )
      )

    assert pin_conflict["error"] == "conflict"
    assert pin_conflict["latest"]["revision"] == cur_rev
    assert {:ok, %{"title" => "Non-Task Loop Card"}} = HomeWidgets.get(ws, w_nt["id"])

    # (c) ui.create(pin: ...) rejects forged rev + 1 and preserves ui_ref
    {dui_conflict_json, _events} =
      SalixAgent.Tools.DynamicUI.create(
        %{
          "view" => %{
            "type" => "surface",
            "title" => "Forged DynamicUI",
            "children" => [%{"type" => "text", "text" => "forged"}]
          },
          "summary" => "Forged DynamicUI",
          "pin" => %{
            "widget_id" => w_nt["id"],
            "expected_revision" => cur_rev + 1
          }
        },
        ctx_a
      )

    dui_conflict = Jason.decode!(dui_conflict_json)

    assert dui_conflict["pinned"] == false
    assert dui_conflict["pin_error"] == "conflict"
    assert dui_conflict["latest"]["revision"] == cur_rev
    assert is_binary(dui_conflict["ui_ref"])
    assert {:ok, %{"title" => "Non-Task Loop Card"}} = HomeWidgets.get(ws, w_nt["id"])

    # (d) Direct store functions enforce expected_revision inside the workspace lock
    assert {:error, {:conflict, %{"revision" => ^cur_rev}}} =
             HomeWidgets.pin_working_placeholder(ws, w_nt["id"], %{
               "title" => "Stale Store Pin",
               "expected_revision" => cur_rev + 1,
               "ui_payload" => %{
                 "version" => 4,
                 "view" => %{"type" => "surface", "children" => []}
               }
             })

    assert {:error, {:conflict, %{"revision" => ^cur_rev}}} =
             HomeWidgets.register_and_pin_view(
               ws,
               "00000000-0000-4000-8000-000000000099",
               %{"version" => 4, "view" => %{"type" => "surface", "children" => []}},
               %{"widget_id" => w_nt["id"], "expected_revision" => cur_rev + 1},
               prevalidated: true
             )
  end

  test "batched multi-widget home_widget_refresh rejects omitted widget_id instead of creating duplicate cards, and updates each widget with explicit widget_id" do
    ws = unique_group()
    {:ok, [sp]} = HomeSpaces.list(ws)

    {:ok, w1} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "Feishu"
      })

    {:ok, w2} =
      HomeWidgets.create(ws, %{
        "space_id" => sp["id"],
        "kind" => "custom_ui",
        "title" => "GitHub"
      })

    {:ok, widgets_before} = HomeWidgets.list(ws)
    ids_before = widgets_before |> Enum.map(& &1["id"]) |> Enum.sort()

    creator = SalixAgent.Principal.encode!({:comma_user, "usr_lin"})

    o1 =
      SalixAgent.Principal.schedule_origin("widget_refresh:" <> w1["id"], creator)
      |> Map.merge(%{
        "home_widget_refresh" => true,
        "target_widget_id" => w1["id"],
        "source_message_id" => "widget_refresh:#{w1["id"]}:1"
      })

    o2 =
      SalixAgent.Principal.schedule_origin("widget_refresh:" <> w2["id"], creator)
      |> Map.merge(%{
        "home_widget_refresh" => true,
        "target_widget_id" => w2["id"],
        "source_message_id" => "widget_refresh:#{w2["id"]}:2"
      })

    ctx =
      ctx_for(ws, "router")
      |> Map.merge(%{
        trusted_origins: [o1, o2],
        source_message_ids: [o1["source_message_id"], o2["source_message_id"]]
      })

    # Omitting widget_id on widget_pin fails closed with ambiguous_target_widget (no duplicate card).
    ambig_pin =
      Jason.decode!(
        Tool.widget_pin(
          %{
            "title" => "Should Not Duplicate",
            "ui_payload" => %{"version" => 4, "view" => %{"type" => "surface", "children" => []}}
          },
          ctx
        )
      )

    assert ambig_pin["error"] == "ambiguous_target_widget"

    # Omitting widget_id on ui.create(pin: %{}) also returns pin_error without duplicating.
    {ambig_dui_json, _effects} =
      SalixAgent.Tools.DynamicUI.create(
        %{
          "view" => %{
            "type" => "surface",
            "title" => "Should Not Duplicate",
            "children" => [%{"type" => "text", "text" => "hello"}]
          },
          "summary" => "Should Not Duplicate",
          "pin" => %{}
        },
        ctx
      )

    ambig_dui = Jason.decode!(ambig_dui_json)

    assert ambig_dui["pinned"] == false
    assert ambig_dui["pin_error"] == "ambiguous_target_widget"

    {:ok, widgets_after_reject} = HomeWidgets.list(ws)
    assert Enum.sort(Enum.map(widgets_after_reject, & &1["id"])) == ids_before

    # Explicit widget_id updates each card cleanly in place.
    ok1 =
      Jason.decode!(
        Tool.widget_pin(
          %{
            "widget_id" => w1["id"],
            "title" => "Feishu Updated",
            "ui_payload" => %{"version" => 4, "view" => %{"type" => "surface", "children" => []}}
          },
          ctx
        )
      )

    ok2 =
      Jason.decode!(
        Tool.widget_pin(
          %{
            "widget_id" => w2["id"],
            "title" => "GitHub Updated",
            "ui_payload" => %{"version" => 4, "view" => %{"type" => "surface", "children" => []}}
          },
          ctx
        )
      )

    assert ok1["widget"]["id"] == w1["id"]
    assert ok1["widget"]["title"] == "Feishu Updated"
    assert ok2["widget"]["id"] == w2["id"]
    assert ok2["widget"]["title"] == "GitHub Updated"

    {:ok, widgets_after_update} = HomeWidgets.list(ws)
    assert Enum.sort(Enum.map(widgets_after_update, & &1["id"])) == ids_before
  end

  test "home.widget.update records widget_refresh or user_chat provenance when updating ui_ref" do
    ws = unique_group()
    {:ok, [def_sp]} = HomeSpaces.list(ws)

    {:ok, w1} =
      HomeWidgets.create(ws, %{
        "space_id" => def_sp["id"],
        "kind" => "custom_ui",
        "title" => "Slack Refresh Card"
      })

    {:ok, w2} =
      HomeWidgets.create(ws, %{
        "space_id" => def_sp["id"],
        "kind" => "custom_ui",
        "title" => "Slack Chat Card"
      })

    ref1 = "99999999-9999-4999-8999-999999999991"
    ref2 = "99999999-9999-4999-8999-999999999992"

    payload = %{
      "version" => 4,
      "summary" => "Updated Slack card",
      "view" => %{"type" => "surface", "title" => "Slack", "children" => []}
    }

    assert :ok = HomeWidgets.register_ui_view(ws, ref1, payload)
    assert :ok = HomeWidgets.register_ui_view(ws, ref2, payload)

    brief_origin = %{
      "provider" => "schedule",
      "proactive_handoff" => true,
      "source_actor_type" => "system",
      "source_message_id" => "proactive-morning-brief-ctx:2027-01-01"
    }

    refresh_msg_id = "widget_refresh:#{w1["id"]}:rev1:42"

    refresh_origin = %{
      "provider" => "schedule",
      "home_widget_refresh" => true,
      "target_widget_id" => w1["id"],
      "source_message_id" => refresh_msg_id
    }

    refresh_ctx =
      ctx_for(ws, "router")
      |> Map.merge(%{
        acting: {:source, brief_origin, "proactive-morning-brief-ctx:2027-01-01"},
        trusted_origins: [brief_origin, refresh_origin],
        trusted_origin_source_message_ids: [
          "proactive-morning-brief-ctx:2027-01-01",
          refresh_msg_id
        ]
      })

    # Title-only update does not stamp provenance
    %{"widget" => renamed} =
      Jason.decode!(
        Tool.widget_update(%{"widget_id" => w1["id"], "title" => "Renamed"}, refresh_ctx)
      )

    assert renamed["source_message_id"] == nil
    assert renamed["source_conversation_id"] == nil
    assert renamed["state_json"]["_content_origin"] == nil

    # ui_ref update stamps widget_refresh _content_origin without mutating source_message_id
    %{"widget" => refreshed} =
      Jason.decode!(Tool.widget_update(%{"widget_id" => w1["id"], "ui_ref" => ref1}, refresh_ctx))

    assert refreshed["source_conversation_id"] == nil
    assert refreshed["source_message_id"] == nil
    assert refreshed["state_json"]["_content_origin"] == "widget_refresh"

    # user_chat ui_ref update stamps _content_origin="user_edit" and conversation_id without overwriting source_message_id
    chat_origin = %{
      "provider" => "internal",
      "source_actor_type" => "user",
      "conversation_kind" => "user_chat",
      "conversation_id" => "cnv1_slack_custom_edit"
    }

    chat_ctx =
      ctx_for(ws, "router")
      |> Map.merge(%{
        acting: {:person, chat_origin, "msg_user_update_1"},
        trusted_origins: [chat_origin]
      })

    %{"widget" => user_updated} =
      Jason.decode!(Tool.widget_update(%{"widget_id" => w2["id"], "ui_ref" => ref2}, chat_ctx))

    assert user_updated["source_conversation_id"] == "cnv1_slack_custom_edit"
    assert user_updated["source_message_id"] == nil
    assert user_updated["state_json"]["_content_origin"] == "user_edit"
  end

  test "updating 3 existing pinned cards then creating 1 new card in the same user_chat turn does not hit per_turn_widget_limit_reached" do
    ws = unique_group()
    {:ok, [def_sp]} = HomeSpaces.list(ws)

    existing_widgets =
      for idx <- 1..3 do
        orig_msg = "msg_create_existing_#{idx}"

        {:ok, w} =
          HomeWidgets.create(ws, %{
            "space_id" => def_sp["id"],
            "kind" => "custom_ui",
            "phase" => "pinned",
            "title" => "Existing Card #{idx}",
            "placement_owner" => "agent",
            "source_message_id" => orig_msg
          })

        {w, orig_msg}
      end

    turn_msg_id = "msg_same_turn_edit_and_create"

    chat_origin = %{
      "provider" => "internal",
      "source_actor_type" => "user",
      "conversation_kind" => "user_chat",
      "conversation_id" => "cnv1_turn_quota_check"
    }

    chat_ctx =
      ctx_for(ws, "router")
      |> Map.merge(%{
        acting: {:person, chat_origin, turn_msg_id},
        trusted_origins: [chat_origin]
      })

    for {{w, orig_msg}, idx} <- Enum.with_index(existing_widgets, 1) do
      view = %{
        "type" => "surface",
        "title" => "Updated Card #{idx}",
        "children" => [%{"type" => "text", "text" => "Edited in turn"}]
      }

      {json, _events} =
        SalixAgent.Tools.DynamicUI.create(
          %{
            "view" => view,
            "summary" => "Updated Card #{idx}",
            "pin" => %{"widget_id" => w["id"], "base_view_rev" => w["view_rev"]}
          },
          chat_ctx
        )

      res = Jason.decode!(json)
      assert res["pinned"] == true
      assert res["widget_id"] == w["id"]

      {:ok, refreshed} = HomeWidgets.get(ws, w["id"])
      assert refreshed["source_message_id"] == orig_msg
      assert refreshed["state_json"]["_content_origin"] == "user_edit"
    end

    # Creating the 1st brand-new widget in the same turn must succeed (quota count is 0, not 3).
    new_view = %{
      "type" => "surface",
      "title" => "Brand New Card",
      "children" => [%{"type" => "text", "text" => "Created in same turn"}]
    }

    {new_json, _events} =
      SalixAgent.Tools.DynamicUI.create(
        %{
          "view" => new_view,
          "summary" => "Brand New Card",
          "pin" => %{}
        },
        chat_ctx
      )

    new_res = Jason.decode!(new_json)
    assert new_res["pinned"] == true
    refute new_res["pin_error"]

    {:ok, created} = HomeWidgets.get(ws, new_res["widget_id"])
    assert created["source_message_id"] == turn_msg_id
    assert created["source_conversation_id"] == "cnv1_turn_quota_check"
  end
end
