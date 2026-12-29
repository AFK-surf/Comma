defmodule SalixIM.ImageGenerationTaskTest do
  use ExUnit.Case, async: true

  alias SalixIM.Provider.Manuals

  test "internal.task.create schema exposes boolean image_generation flag" do
    assert {:ok, %{"apis" => apis}} = Manuals.manual("internal")

    spec = Enum.find(apis, &(&1["name"] == "internal.task.create"))

    assert is_map(spec)
    prop = get_in(spec, ["input_schema", "properties", "image_generation"])
    assert prop["type"] == "boolean"
  end
end
