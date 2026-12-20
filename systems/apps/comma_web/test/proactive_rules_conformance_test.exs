defmodule CommaWeb.ProactiveRulesConformanceTest do
  # The server against the shared proactivity rules (clients/shared/proactivity-rules.json),
  # which the Electron and Pion desktop clients also replay.
  use ExUnit.Case, async: true

  alias Comma.ProactiveRootIdentity
  alias SalixStore.ProactiveKernel

  @rules_path Path.expand("../../../../clients/shared/proactivity-rules.json", __DIR__)
  @external_resource @rules_path
  @rules @rules_path |> File.read!() |> Jason.decode!()

  test "the deliverable formats match the shared wire enum" do
    assert CommaWeb.ProactivePrd.deliverable_formats() ==
             @rules["wire_enums"]["deliverable_formats"]
  end

  test "every accepted strong anchor vector is a valid root anchor" do
    for %{"ok" => true, "raw" => raw, "type" => type, "key" => key} <-
          @rules["vectors"]["strong_anchors"] do
      assert {:ok, %{"type" => ^type, "key" => ^key}} = ProactiveRootIdentity.anchor(type, key),
             raw

      assert {:ok, %{"type" => ^type, "key" => ^key}} =
               ProactiveRootIdentity.anchor(type, key, raw),
             raw
    end
  end

  test "every rejected strong anchor vector is rejected" do
    for %{"ok" => false, "raw" => raw} <- @rules["vectors"]["strong_anchors"] do
      assert {:error, _} = ProactiveKernel.anchor(raw), raw
    end
  end
end
