defmodule Comma.DesktopFeatureFlagsTest do
  use Comma.DataCase, async: false
  alias Comma.DesktopFeatureFlags, as: Flags
  alias Comma.PointToAsk.Availability, as: Ask
  alias Comma.Proactivity.Availability, as: Proactivity

  setup do
    Flags.invalidate()
    on_exit(&Flags.invalidate/0)
    SystemsRuntime.Test.put_env(:comma_core, :point_to_ask_enabled, false)
    SystemsRuntime.Test.put_env(:comma_core, :point_to_ask_user_ids, [])
    SystemsRuntime.Test.put_env(:comma_core, :proactivity_enabled, false)
    SystemsRuntime.Test.put_env(:comma_core, :proactivity_user_ids, [])
    :ok
  end

  test "guests cannot change personal flags" do
    assert {:error, :forbidden} =
             Flags.update_personal(%{"kind" => "guest"}, %{"proactivity_enabled" => true})
  end

  test "cache expires at five seconds and an unavailable policy uses the live config" do
    SystemsClock.manual(epoch: ~U[2026-12-12 00:00:00Z])
    on_exit(&SystemsClock.reset/0)
    refute Proactivity.enabled_for?("member")
    {1, _} = Repo.update_all(Flags, set: [proactivity_enabled: true, revision: 1])
    SystemsClock.advance(4_999)
    refute Proactivity.enabled_for?("member")
    SystemsClock.advance(1)
    assert Proactivity.enabled_for?("member")
    {1, _} = Repo.delete_all(Flags)
    SystemsClock.advance(5_000)
    refute Proactivity.enabled_for?("member")
    assert {:error, :desktop_flags_unavailable} = Flags.get_policy()
    SystemsRuntime.Test.put_env(:comma_core, :proactivity_user_ids, ["member"])
    assert Proactivity.enabled_for?("member")
    refute Proactivity.enabled_for?("other")
  end

  test "a node that cannot see the table uses config without exposing stale overrides" do
    Ecto.Adapters.SQL.query!(Repo, "SET LOCAL search_path TO pg_catalog")
    assert {:error, :desktop_flags_unavailable} = Flags.get_policy()
    refute Proactivity.enabled_for?("member")
    SystemsRuntime.Test.put_env(:comma_core, :proactivity_enabled, true)
    assert Proactivity.enabled_for?("member")
  end

  test "local writes take effect immediately and rolled back overrides do not escape" do
    refute Proactivity.enabled_for?("member")
    attrs = %{"expected_revision" => 0, "overrides" => %{"proactivity_enabled" => true}}

    assert {:error, :abort} =
             Repo.transaction(fn ->
               assert {:ok, _} = Flags.update_policy(attrs)
               Repo.rollback(:abort)
             end)

    refute Proactivity.enabled_for?("member")
    assert {:ok, _} = Flags.update_policy(attrs)
    assert Proactivity.enabled_for?("member")
    assert {:error, :revision_conflict} = Flags.update_policy(attrs)

    assert {:ok, _} =
             Flags.update_policy(%{
               "expected_revision" => 1,
               "overrides" => %{"proactivity_enabled" => nil}
             })

    refute Proactivity.enabled_for?("member")
  end

  test "reads policy and personal switches outside a transaction and caches personal lookups" do
    counter = :counters.new(1, [])
    handler_id = "desktop-flags-personal-sql-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    :ok =
      SystemsRuntime.Telemetry.attach(
        handler_id,
        [:comma, :repo, :query],
        &__MODULE__.count_personal_flag_query/4,
        counter
      )

    on_exit(fn -> SystemsRuntime.Telemetry.detach(handler_id) end)

    Ecto.Adapters.SQL.Sandbox.unboxed_run(Repo, fn ->
      uid = Comma.Accounts.User.new_id()
      user = %{"id" => uid, "kind" => "registered"}

      Repo.insert!(%Comma.Accounts.User{
        id: uid,
        kind: "registered",
        status: "active",
        email: String.downcase("desktop-flags-#{uid}@example.com")
      })

      try do
        assert {:ok, %{revision: _}} = Flags.get_policy()
        assert :ok = Flags.update_personal(user, %{"proactivity_enabled" => true})
        after_write = :counters.get(counter, 1)

        assert Proactivity.enabled_for?(user)
        assert Ask.enabled_for?(user)
        assert :counters.get(counter, 1) - after_write == 1

        after_first = :counters.get(counter, 1)
        assert Proactivity.enabled_for?(user)
        assert Ask.enabled_for?(user)
        assert :counters.get(counter, 1) == after_first

        assert :ok = Flags.update_personal(user, %{"proactivity_enabled" => false})
        refute Proactivity.enabled_for?(user)

        refute Flags.enabled_for?(
                 %{point_to_ask_enabled: nil},
                 "member",
                 :point_to_ask_enabled,
                 :point_to_ask_user_ids
               )
      after
        Repo.delete_all(from(f in "comma_user_desktop_flags", where: f.user_id == ^uid))
        Repo.delete_all(from(u in Comma.Accounts.User, where: u.id == ^uid))
      end
    end)
  end

  test "personal switches isolate in-transaction writes and do not leak on rollback" do
    uid = Comma.Accounts.User.new_id()
    user = %{"id" => uid, "kind" => "registered"}

    Repo.insert!(%Comma.Accounts.User{
      id: uid,
      kind: "registered",
      status: "active",
      email: String.downcase("tx-flags-#{uid}@example.com")
    })

    refute Proactivity.enabled_for?(user)

    assert {:error, :abort} =
             Repo.transaction(fn ->
               refute Proactivity.enabled_for?(user)
               assert :ok = Flags.update_personal(user, %{"proactivity_enabled" => true})
               assert Proactivity.enabled_for?(user)
               Repo.rollback(:abort)
             end)

    refute Proactivity.enabled_for?(user)
  end

  test "full personal cache evicts expired and live entries without dropping policy" do
    SystemsClock.manual(epoch: ~U[2026-12-12 00:00:00Z])
    on_exit(&SystemsClock.reset/0)
    counter = :counters.new(1, [])
    handler_id = "desktop-flags-evict-sql-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    :ok =
      SystemsRuntime.Telemetry.attach(
        handler_id,
        [:comma, :repo, :query],
        &__MODULE__.count_personal_flag_query/4,
        counter
      )

    on_exit(fn -> SystemsRuntime.Telemetry.detach(handler_id) end)

    uid = Comma.Accounts.User.new_id()
    user = %{"id" => uid, "kind" => "registered"}

    Repo.insert!(%Comma.Accounts.User{
      id: uid,
      kind: "registered",
      status: "active",
      email: String.downcase("evict-flags-#{uid}@example.com")
    })

    assert :ok = Flags.update_personal(user, %{"proactivity_enabled" => true})
    assert is_map(Flags.overrides())

    for i <- 1..4_095 do
      refute Flags.enabled_for?(
               %{point_to_ask_enabled: nil},
               "fill-#{i}",
               :point_to_ask_enabled,
               :point_to_ask_user_ids
             )
    end

    assert :ets.info(Flags, :size) == 4_096

    # Live full table evicts one personal entry and keeps :policy.
    before_live = :counters.get(counter, 1)
    assert Proactivity.enabled_for?(user)
    assert Ask.enabled_for?(user)
    assert :counters.get(counter, 1) - before_live == 1
    assert :ets.info(Flags, :size) == 4_096
    assert :ets.member(Flags, :policy)

    # Expired full table purges expired personal entries, refills, and caches hits.
    SystemsClock.advance(5_000)
    before_expired = :counters.get(counter, 1)
    assert Proactivity.enabled_for?(user)
    assert Ask.enabled_for?(user)
    assert :counters.get(counter, 1) - before_expired == 1
    assert :ets.info(Flags, :size) == 2
    assert :ets.member(Flags, :policy)

    after_refill = :counters.get(counter, 1)
    assert Proactivity.enabled_for?(user)
    assert Ask.enabled_for?(user)
    assert :counters.get(counter, 1) == after_refill
  end

  def count_personal_flag_query(_event, _measurements, metadata, counter) do
    if metadata[:source] == "comma_user_desktop_flags" or
         (is_binary(metadata[:query]) and
            String.contains?(metadata[:query], "comma_user_desktop_flags")) do
      :counters.add(counter, 1, 1)
    end
  end
end
