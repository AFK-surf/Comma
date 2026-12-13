defmodule Comma.ProactiveRootIdentityTest do
  use ExUnit.Case, async: true

  alias Comma.ProactiveRootIdentity

  test "desktop_note accepts 32..64 lowercase hex keys and rejects invalid ones" do
    k32 = "desktop_note:" <> String.duplicate("a1", 16)
    k64 = "desktop_note:" <> String.duplicate("0f", 32)

    assert {:ok, %{"type" => "desktop_note", "key" => ^k32}} =
             ProactiveRootIdentity.anchor("desktop_note", k32)

    assert {:ok, %{"type" => "desktop_note", "key" => ^k64}} =
             ProactiveRootIdentity.anchor("desktop_note", k64)

    for bad <- [
          "desktop_note:" <> String.duplicate("a", 31),
          "desktop_note:" <> String.duplicate("a", 65),
          "desktop_note:" <> String.duplicate("A", 32),
          "desktop_note:" <> String.duplicate("g", 32),
          "slack:acme/C01/1.000001"
        ] do
      assert {:error, :invalid_anchor} = ProactiveRootIdentity.anchor("desktop_note", bad)
    end

    assert {:error, :invalid_anchor} =
             ProactiveRootIdentity.anchor("desktop_note", k32, "https://example.com")
  end
end
