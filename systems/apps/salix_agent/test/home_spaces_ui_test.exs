defmodule SalixAgent.HomeSpacesUITest do
  @moduledoc "`ui.create` in a Group with Home Spaces and in one without."
  use SystemsClock.Case, async: true

  alias SalixAgent.{HomeSpaces, ToolDisclosure, Tools}
  alias SalixAgent.Tools.DynamicUI

  @home_widgets Path.expand("../../../../clients/shared/home-widgets.json", __DIR__)
  @external_resource @home_widgets

  defmodule Availability do
    def enabled_for_ctx?(%{group_id: "grp1_home"}), do: true
    def enabled_for_ctx?(%{group_id: "grp1_down"}), do: raise("no database")
    def enabled_for_ctx?(%{group_id: "grp1_odd"}), do: {:ok, true}
    def enabled_for_ctx?(_ctx), do: false
  end

  setup do
    SystemsRuntime.Test.put_env(:salix_agent, :home_spaces_mod, Availability)
  end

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

  test "Home Spaces is on only where Comma says so" do
    assert HomeSpaces.enabled?(%{group_id: "grp1_home"})
    assert HomeSpaces.enabled?(%{"group_id" => "grp1_home"})

    for ctx <- [
          %{group_id: "grp1_plain"},
          %{group_id: "grp1_down"},
          %{group_id: "grp1_odd"},
          %{group_id: nil},
          %{},
          nil
        ] do
      refute HomeSpaces.enabled?(ctx)
    end

    # A release of Comma that has no such flag yet.
    SystemsRuntime.Test.put_env(:salix_agent, :home_spaces_mod, :"Elixir.Comma.NoSuchModule")
    refute HomeSpaces.enabled?(%{group_id: "grp1_home"})
    SystemsRuntime.Test.put_env(:salix_agent, :home_spaces_mod, String)
    refute HomeSpaces.enabled?(%{group_id: "grp1_home"})
  end

  test "a Home widget is created only for a Group with Home Spaces" do
    for {name, %{"view" => view}} <- @home_widgets |> File.read!() |> Jason.decode!(),
        role <- ["router", "worker"] do
      assert created(view, "grp1_home", role) == 5, name
      assert created(view, "grp1_plain", role) == "invalid_dynamic_ui", name
      assert created(view, "grp1_down", role) == "invalid_dynamic_ui", name
    end

    plain = DynamicUI.example_params()["view"]
    assert created(plain, "grp1_home") == 4
    assert created(plain, "grp1_plain") == 4
  end

  test "each role reads the tool its Group has" do
    for role <- ["router", "worker"] do
      {on_revision, on} = disclosed("grp1_home", role)
      {off_revision, off} = disclosed("grp1_plain", role)
      {no_flag_revision, no_flag} = disclosed(nil, role)

      assert off == no_flag
      assert off_revision == no_flag_revision
      assert on_revision != off_revision
      assert on["manual"] != off["manual"]
      assert on["input_schema"] != off["input_schema"]

      # The arguments are the same: only what a view may hold differs.
      assert Map.keys(on["input_schema"]["properties"]) ==
               Map.keys(off["input_schema"]["properties"])
    end
  end

  test "without Home Spaces a view holds no node, word or action that came with it" do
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

    # What no client drew then is not stored, so no client draws it now.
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

  test "without Home Spaces a view keeps the size every client draws" do
    text = %{"type" => "text", "text" => "leaf"}
    wide = &%{"type" => "stack", "children" => List.duplicate(text, &1 - 1)}

    deep =
      &Enum.reduce(1..&1, text, fn _, child -> %{"type" => "stack", "children" => [child]} end)

    for {view, version} <- [{wide.(500), 4}, {deep.(20), 4}] do
      assert created(view, "grp1_plain") == version
      assert created(view, "grp1_home") == "invalid_dynamic_ui"
    end

    for view <- [wide.(501), deep.(21)],
        do: assert(created(view, "grp1_plain") == "invalid_dynamic_ui")
  end

  test "a malformed view is answered, not raised, with and without Home Spaces" do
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
        ],
        group_id <- ["grp1_home", "grp1_plain"] do
      view = %{"type" => "stack", "children" => [child]}
      assert created(view, group_id) == "invalid_dynamic_ui", inspect({group_id, child})
    end
  end
end
