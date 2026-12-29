defmodule Comma.DesktopFeatureFlagsTest do
  use Comma.DataCase, async: false
  alias Comma.DesktopFeatureFlags, as: Flags
  alias Comma.HomeSpaces.Availability, as: HomeSpaces
  alias Comma.PointToAsk.Availability, as: Ask
  alias Comma.Proactivity.Availability, as: Proactivity

  setup do
    Flags.invalidate()
    on_exit(&Flags.invalidate/0)
    SystemsRuntime.Test.put_env(:comma_core, :point_to_ask_enabled, false)
    SystemsRuntime.Test.put_env(:comma_core, :point_to_ask_user_ids, [])
    SystemsRuntime.Test.put_env(:comma_core, :proactivity_enabled, false)
    SystemsRuntime.Test.put_env(:comma_core, :proactivity_user_ids, [])
    SystemsRuntime.Test.put_env(:comma_core, :home_spaces_enabled, false)
    SystemsRuntime.Test.put_env(:comma_core, :home_spaces_user_ids, [])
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

  test "home_spaces_enabled is always enabled (GA) regardless of config, personal, or admin overrides" do
    uid = Comma.Accounts.User.new_id()
    user = %{"id" => uid, "kind" => "registered"}

    group_id =
      "grp1_home_flag_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

    ws_id =
      "wsp1_home_flag_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

    Repo.insert!(%Comma.Accounts.User{
      id: uid,
      kind: "registered",
      status: "active",
      email: String.downcase("home-flag-#{uid}@example.com")
    })

    Repo.insert!(%Comma.Data.Workspace{
      id: ws_id,
      owner_user_id: uid,
      salix_tenant_id: "ten1_home_flag",
      salix_group_id: group_id,
      group_generation: "test",
      salix_router_agent_id: "agt1_home_flag_router_" <> uid,
      salix_worker_agent_id: "agt1_home_flag_worker_" <> uid,
      billing_owner_id: "acct_home_flag_" <> uid,
      name: "Home Flag Workspace",
      status: "active"
    })

    # Always enabled by default
    assert HomeSpaces.enabled_for?(user)
    assert Flags.home_spaces_enabled?(user)
    assert HomeSpaces.enabled_for_ctx?(%{group_id: group_id})
    assert HomeSpaces.enabled_for_ctx?(%{group_id: "grp1_other_unknown"})
    assert :ok = HomeSpaces.check(user)
    assert Flags.group_owner_id(group_id) == uid

    # Rolling compatibility: old clients writing personal/policy home_spaces_enabled=false still see GA enabled
    assert :ok = Flags.update_personal(user, %{"home_spaces_enabled" => false})
    assert HomeSpaces.enabled_for?(user)

    assert {:ok, _} =
             Flags.update_policy(%{
               "expected_revision" => 0,
               "overrides" => %{"home_spaces_enabled" => false}
             })

    assert HomeSpaces.enabled_for?(user)
    assert HomeSpaces.enabled_for_ctx?(%{group_id: group_id})
  end

  @tag sandbox: false
  test "does not cache DBConnection.OwnershipError for policy or personal flags" do
    SystemsClock.manual(epoch: ~U[2026-12-12 00:00:00Z])
    on_exit(&SystemsClock.reset/0)

    uid = Comma.Accounts.User.new_id()
    user = %{"id" => uid, "kind" => "registered"}
    personal_base = %{proactivity_enabled: nil, home_spaces_enabled: nil}

    # Confirm Repo is in :manual sandbox without an owner.
    assert_raise DBConnection.OwnershipError, fn -> Repo.get(Flags, 1) end

    # Public policy read stays fail-closed with the existing error tuple.
    assert {:error, :desktop_flags_unavailable} = Flags.get_policy()

    # Policy and personal paths both fail closed without caching OwnershipError.
    refute Proactivity.enabled_for?(user)
    assert HomeSpaces.enabled_for?(user)

    refute Flags.enabled_for?(
             personal_base,
             uid,
             :proactivity_enabled,
             :proactivity_user_ids
           )

    refute Flags.enabled_for?(
             personal_base,
             uid,
             :home_spaces_enabled,
             :home_spaces_user_ids
           )

    # Restore an owner without calling Flags.invalidate() or advancing the clock.
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)

    Repo.insert!(%Comma.Accounts.User{
      id: uid,
      kind: "registered",
      status: "active",
      email: String.downcase("ownership-flags-#{uid}@example.com")
    })

    # Write directly so update_personal/update_policy cache invalidation does not mask a stale miss.
    {1, _} =
      Repo.insert_all("comma_user_desktop_flags", [
        %{
          user_id: uid,
          proactivity_enabled: true,
          point_to_ask_enabled: false,
          home_spaces_enabled: true,
          updated_at: SystemsClock.timestamp(:utc_datetime_usec)
        }
      ])

    assert Flags.enabled_for?(
             personal_base,
             uid,
             :proactivity_enabled,
             :proactivity_user_ids
           )

    assert Flags.enabled_for?(
             personal_base,
             uid,
             :home_spaces_enabled,
             :home_spaces_user_ids
           )

    assert Proactivity.enabled_for?(user)
    assert HomeSpaces.enabled_for?(user)
  end

  @tag sandbox: false
  test "does not cache DBConnection.OwnershipError for policy overrides" do
    SystemsClock.manual(epoch: ~U[2026-12-12 00:00:00Z])
    on_exit(&SystemsClock.reset/0)

    assert_raise DBConnection.OwnershipError, fn -> Repo.get(Flags, 1) end

    refute Proactivity.enabled_for?("member")
    assert HomeSpaces.enabled_for?("member")

    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)

    # Write directly so update_policy publication does not mask a negative-cached policy.
    {1, _} =
      Repo.update_all(Flags,
        set: [proactivity_enabled: true, home_spaces_enabled: true, revision: 1]
      )

    assert {:ok, _} = Flags.get_policy()
    assert Proactivity.enabled_for?("member")
    assert HomeSpaces.enabled_for?("member")
  end

  def count_personal_flag_query(_event, _measurements, metadata, counter) do
    if metadata[:source] == "comma_user_desktop_flags" or
         (is_binary(metadata[:query]) and
            String.contains?(metadata[:query], "comma_user_desktop_flags")) do
      :counters.add(counter, 1, 1)
    end
  end
end
