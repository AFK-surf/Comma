defmodule SalixAgent.HomeSpacesUITest do
  @moduledoc "`ui.create` with Home Spaces & Widgets generally available."
  use SystemsClock.Case, async: true

  alias SalixAgent.{HomeSpaces, ToolDisclosure, Tools}
  alias SalixAgent.Tools.DynamicUI

  @home_widgets Path.expand("../../../../clients/shared/home-widgets.json", __DIR__)
  @external_resource @home_widgets

  defp ctx(group_id, role \\ "router"),
    do: %{agent_id: "agt1_home_ui", group_id: group_id, role: role, runtime_kind: :internal}

  defp created(view, group_id, role \\ "router") do
    case DynamicUI.create(%{"view" => view, "summary" => "s"}, ctx(group_id, role)) do
      {result, [_event]} -> Jason.decode!(result)["content"]["version"]
      refused -> Jason.decode!(refused)["error"]
    end
  end

  defp stored(child) do
    args = %{"view" => %{"type" => "surface", "children" => [child]}, "summary" => "s"}

    with {:ok, %{"version" => 4, "view" => %{"children" => [child]}}} <- DynamicUI.validate(args),
         do: child
  end

  defp disclosed(group_id, role) do
    ctx = SalixAgent.TestSupport.with_plugin_projection(ctx(group_id, role))
    disclosure = ToolDisclosure.materialize_static(role, :internal, ctx)
    help = Tools.help(%{"tool" => "ui.create"}, Map.put(ctx, :tool_disclosure, disclosure))

    {disclosure["revision"], Jason.decode!(help)}
  end

  test "Home Spaces is generally available for every context" do
    for ctx <- [
          %{group_id: "grp1_home"},
          %{"group_id" => "grp1_home"},
          %{group_id: "grp1_plain"},
          %{group_id: nil},
          %{},
          nil
        ] do
      assert HomeSpaces.enabled?(ctx)
    end
  end

  test "a Home widget is created for any Group" do
    for {name, %{"view" => view}} <- @home_widgets |> File.read!() |> Jason.decode!(),
        role <- ["router", "worker"] do
      assert created(view, "grp1_home", role) == 5, name
      assert created(view, "grp1_plain", role) == 5, name
    end

    plain = DynamicUI.example_params()["view"]
    assert created(plain, "grp1_home") == 4
    assert created(plain, "grp1_plain") == 4
  end

  test "each role discloses the Home Spaces ui.create schema including pin" do
    for role <- ["router", "worker"] do
      {_rev, info} = disclosed("grp1_home", role)
      assert Map.has_key?(info["input_schema"]["properties"], "pin")
    end
  end

  test "level 4 validate still strips or rejects level-5 nodes when called directly" do
    text = %{"type" => "text", "text" => "Hi"}
    button = %{"type" => "button", "label" => "Open"}
    chart = %{"type" => "chart", "chart" => "bar", "labels" => ["a"], "values" => [1]}
    part = %{"label" => "Part", "value" => 2}

    for child <- [
          %{"type" => "inset", "children" => [text]},
          %{"type" => "list", "items" => [%{"title" => "Row"}]},
          %{"type" => "gauge", "value" => 3},
          %{"type" => "metric", "value" => 3},
          %{"type" => "progress", "segments" => [part, part]},
          %{chart | "chart" => "dots"},
          Map.put(text, "role", "label"),
          Map.put(text, "tone", "info"),
          %{"type" => "kv", "items" => [Map.put(part, "tone", "info")]},
          %{
            "type" => "table",
            "columns" => ["A"],
            "rows" => [[%{"text" => "x", "tone" => "info"}]]
          },
          Map.put(text, "when", "$size=large"),
          Map.put(text, "when", "$size!=regular"),
          Map.put(button, "action", %{"expand" => true}),
          %{
            "type" => "collapse",
            "title" => "More",
            "body" => [%{"type" => "gauge", "value" => 3}]
          },
          %{
            "type" => "tabs",
            "id" => "t",
            "items" => [%{"id" => "a", "label" => "A", "body" => [Map.put(text, "tone", "info")]}]
          }
        ] do
      assert {:error, "view", _, _} = stored(child), inspect(child)
    end

    for {plain, later} <- [
          {text, %{"lines" => 2, "emphasis" => ["Hi"]}},
          {chart, %{"highlight" => "a", "max" => 4, "tone" => "brand"}},
          {%{"type" => "progress", "value" => 3}, %{"steps" => 5}},
          {%{"type" => "badge", "label" => "Signed"}, %{"status" => "done"}},
          {%{"type" => "surface", "children" => [text]},
           %{"icon" => "github", "people" => ["Lin"]}}
        ] do
      assert stored(Map.merge(plain, later)) == plain

      assert stored(%{"type" => "stack", "children" => [Map.merge(plain, later)]})["children"] ==
               [plain]
    end
  end

  test "a malformed view is answered, not raised" do
    for child <- [
          3,
          %{},
          %{"type" => 3},
          %{"type" => "tabs", "id" => "t", "items" => ["a"]},
          %{
            "type" => "tabs",
            "id" => "t",
            "items" => [%{"id" => "a", "label" => "A", "body" => 3}]
          },
          %{"type" => "stack", "children" => "text"},
          %{"type" => "kv", "items" => "a"},
          %{"type" => "table", "columns" => ["A"], "rows" => "a"},
          %{"type" => "button", "label" => "Open", "action" => "open"}
        ] do
      view = %{"type" => "stack", "children" => [child]}
      assert created(view, "grp1_home") == "invalid_dynamic_ui", inspect(child)
    end
  end
end
