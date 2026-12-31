defmodule SalixStore.DynamicUIViewTest do
  use ExUnit.Case, async: true

  alias SalixStore.DynamicUIView

  test "kv validates character count separately from blank or invalid values" do
    value = String.duplicate("好", 400)
    assert :ok = validate_value(value)
    assert :ok = validate_value(0)
    assert :ok = validate_value(1.5)

    assert {:error, "view", "kv.items[].value must be non-empty text or a number", _} =
             validate_value(String.duplicate(" ", 401))

    assert {:error, "view", "kv.items[].value must be text or a number", _} =
             validate_value(false)

    assert {:error, "view", "kv.items[].value has 401 chars (must be <= 400 chars)",
            "Shorten the value or move long explanations to a text node"} =
             validate_value(value <> "好")
  end

  defp validate_value(value) do
    view = %{"type" => "kv", "items" => [%{"label" => "Status", "value" => value}]}
    DynamicUIView.validate(view, nil)
  end
end
