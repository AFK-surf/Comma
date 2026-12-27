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

  test "HomeSpacesPolicy hides home.* tools, blocks execution, and omits Home Spaces prompt when home_spaces_enabled is false" do
    ws = unique_group()
    disabled_ctx = ctx_for(ws, "router", :ordinary, false)

    for {name, _desc, _fun, _wait, _opts} <- Tool.defs() do
      refute SalixAgent.HomeSpacesPolicy.allowed_tool?(disabled_ctx, name)
      refute SalixAgent.HomeSpacesPolicy.allowed_disclosure?(disabled_ctx, %{"name" => name})
    end

    assert %{"error" => "forbidden"} = Jason.decode!(Tool.space_list(%{}, disabled_ctx))

    assert %{"error" => "forbidden"} =
             Jason.decode!(Tool.widget_pin(%{"title" => "Disabled"}, disabled_ctx))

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

    assert prompt_off =~ "## Direct UI"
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

    assert prompt_on =~ "## Direct UI & Home Spaces"
    assert prompt_on =~ "home.widget.update(widget_id, ui_ref)"
  end
end
