defmodule Comma.DesktopFeatureFlagsTest do
  use Comma.DataCase, async: false
  alias Comma.DesktopFeatureFlags, as: Flags
  alias Comma.PointToAsk.Availability, as: Ask

  setup do
    Flags.invalidate()
    on_exit(&Flags.invalidate/0)
    SystemsRuntime.Test.put_env(:comma_core, :point_to_ask_enabled, false)
    SystemsRuntime.Test.put_env(:comma_core, :point_to_ask_user_ids, [])
    :ok
  end

  test "guests cannot change personal flags" do
    assert {:error, :forbidden} =
             Flags.update_personal(%{"kind" => "guest"}, %{"proactivity_enabled" => true})
  end

  test "cache expires at five seconds and an unavailable policy uses the live config" do
    SystemsClock.manual(epoch: ~U[2026-12-12 00:00:00Z])
    on_exit(&SystemsClock.reset/0)
    refute Ask.enabled_for?("member")
    {1, _} = Repo.update_all(Flags, set: [point_to_ask_enabled: true, revision: 1])
    SystemsClock.advance(4_999)
    refute Ask.enabled_for?("member")
    SystemsClock.advance(1)
    assert Ask.enabled_for?("member")
    {1, _} = Repo.delete_all(Flags)
    SystemsClock.advance(5_000)
    refute Ask.enabled_for?("member")
    assert {:error, :desktop_flags_unavailable} = Flags.get_policy()
    SystemsRuntime.Test.put_env(:comma_core, :point_to_ask_user_ids, ["member"])
    assert Ask.enabled_for?("member")
    refute Ask.enabled_for?("other")
  end

  test "a node that cannot see the table uses config without exposing stale overrides" do
    Ecto.Adapters.SQL.query!(Repo, "SET LOCAL search_path TO pg_catalog")
    assert {:error, :desktop_flags_unavailable} = Flags.get_policy()
    refute Ask.enabled_for?("member")
    SystemsRuntime.Test.put_env(:comma_core, :point_to_ask_enabled, true)
    assert Ask.enabled_for?("member")
  end

  test "local writes take effect immediately and rolled back overrides do not escape" do
    refute Ask.enabled_for?("member")
    attrs = %{"expected_revision" => 0, "overrides" => %{"point_to_ask_enabled" => true}}

    assert {:error, :abort} =
             Repo.transaction(fn ->
               assert {:ok, _} = Flags.update_policy(attrs)
               Repo.rollback(:abort)
             end)

    refute Ask.enabled_for?("member")
    assert {:ok, _} = Flags.update_policy(attrs)
    assert Ask.enabled_for?("member")
    assert {:error, :revision_conflict} = Flags.update_policy(attrs)

    assert {:ok, _} =
             Flags.update_policy(%{
               "expected_revision" => 1,
               "overrides" => %{"point_to_ask_enabled" => nil}
             })

    refute Ask.enabled_for?("member")
  end
end
