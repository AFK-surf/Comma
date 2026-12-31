defmodule SalixStore.DynamicUIViewDiagnosticsTest do
  use ExUnit.Case, async: true
  alias SalixStore.DynamicUIView

  test "a missing type reports the exact node and at most six sorted keys" do
    node = Map.new(~w(g b e d c a f), &{&1, "private value"})
    surface = %{"type" => "surface", "children" => [%{"type" => "divider"}, node]}
    assert {:error, "view", message, hint} = DynamicUIView.validate(surface, %{})
    assert message == ~s|missing required "type" at view.children[1] (keys: a, b, c, d, e, f)|
    assert hint =~ ~s("type")
  end

  test "tab and collapse bodies identify the failing index and preserve unknown root errors" do
    tab = %{"id" => "a", "label" => "A", "body" => [%{"type" => "divider"}, %{"type" => ""}]}
    tabs = %{"type" => "tabs", "id" => "t", "items" => [tab]}
    assert {:error, "view", msg, _} = DynamicUIView.validate(tabs, %{})
    assert msg =~ ~s|missing required "type" at view.items[0].body[1]|

    collapse = %{"type" => "collapse", "title" => "Details", "body" => [42]}
    assert {:error, "view", msg, _} = DynamicUIView.validate(collapse, %{})
    assert msg =~ "at view.body[0]"

    assert {:error, "view", "collapse.body must be a list of nodes", _} =
             DynamicUIView.validate(%{collapse | "body" => nil}, %{})

    assert {:error, "view", "inset.children must be a list of nodes", _} =
             DynamicUIView.validate(%{"type" => "inset"}, %{})

    assert {:error, "view", "tabs.items[].body must be a list of nodes", _} =
             DynamicUIView.validate(%{tabs | "items" => [%{tab | "body" => %{}}]}, %{})

    unknown = %{"type" => "card"}
    assert {:error, "view", root, _} = DynamicUIView.validate(unknown, %{})
    assert root == ~s(Unsupported view node type "card")

    assert {:error, "view", msg, _} =
             DynamicUIView.validate(%{collapse | "body" => [unknown]}, %{})

    assert msg == root <> " at view.body[0]"
  end

  test "columns and rows report the invalid index, actual type or size and expected size" do
    table = %{
      "type" => "table",
      "columns" => [%{"key" => "slot", "label" => "Slot"}],
      "rows" => []
    }

    assert {:error, "view", msg, hint} = DynamicUIView.validate(table, %{})
    assert msg == "table.columns[0] must be a string up to 80 characters, got object"
    assert hint =~ ~s|["Name", "Status"]|

    nested = %{"type" => "stack", "children" => [table]}
    assert {:error, "view", msg, _} = DynamicUIView.validate(nested, %{})
    assert msg =~ "view.children[0] (table).columns[0]"

    long = %{table | "columns" => ["Name", String.duplicate("列", 81)]}
    assert {:error, "view", msg, _} = DynamicUIView.validate(long, %{})
    assert msg =~ "columns[1] must be a string up to 80 characters, got 81 characters"

    uneven = %{table | "columns" => ["Name", "Status"], "rows" => [["A", "B"], []]}
    assert {:error, "view", msg, _} = DynamicUIView.validate(uneven, %{})
    assert msg =~ "rows[1] must have 2 cells, got 0 cells"
  end
end
