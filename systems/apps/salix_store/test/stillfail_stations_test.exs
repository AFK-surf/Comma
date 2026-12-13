defmodule SalixStore.StillfailStationsTest do
  use SystemsClock.Case, async: false

  alias SalixStore.{Repo, StillfailStations}

  @tenant "ten1_sf_dir_test"
  @group "grp1_sf_dir_test_1"
  @other_group "grp1_sf_dir_test_2"

  setup do
    Repo.query!("DELETE FROM salix_stillfail_stations")
    :ok
  end

  test "register enforces per-group cap, lists candidates in order, and checks existence" do
    assert {:ok, false} = StillfailStations.exists_in_group?(@tenant, @group)
    assert {:ok, []} = StillfailStations.list_device_ids(@tenant, @group)

    assert {:ok, _} = StillfailStations.register(@tenant, @group, "dev_b", max: 2)
    assert {:ok, _} = StillfailStations.register(@tenant, @group, "dev_a", max: 2)
    # Re-registering an existing device in the same group is idempotent.
    assert {:ok, _} = StillfailStations.register(@tenant, @group, "dev_a", max: 2)
    # A third distinct device hits the cap.
    assert {:error, :too_many_stillfail_stations} =
             StillfailStations.register(@tenant, @group, "dev_c", max: 2)

    assert {:ok, true} = StillfailStations.exists_in_group?(@tenant, @group)
    assert {:ok, ["dev_a", "dev_b"]} = StillfailStations.list_device_ids(@tenant, @group)
    assert {:ok, true} = StillfailStations.stillfail_device?(@tenant, @group, "dev_a")
    assert {:ok, false} = StillfailStations.stillfail_device?(@tenant, @other_group, "dev_a")
  end

  test "claim_workspace enforces atomic uniqueness per group while allowing reconnect and cross-group" do
    assert {:ok, %{newly_claimed: true}} =
             StillfailStations.claim_workspace(@tenant, @group, "dev_1", "ws_acme")

    # Same device reconnecting succeeds without conflict.
    assert {:ok, %{newly_claimed: false}} =
             StillfailStations.claim_workspace(@tenant, @group, "dev_1", "ws_acme")

    # Another device in the same Group is rejected with the holder device id.
    assert {:error, {:workspace_held, "dev_1"}} =
             StillfailStations.claim_workspace(@tenant, @group, "dev_2", "ws_acme")

    # Another Group can claim the same workspace id independently.
    assert {:ok, %{newly_claimed: true}} =
             StillfailStations.claim_workspace(@tenant, @other_group, "dev_3", "ws_acme")

    # Releasing the claim allows dev_2 to take it.
    assert :ok = StillfailStations.release_workspace_claim(@tenant, @group, "dev_1", "ws_acme")

    assert {:ok, %{newly_claimed: true}} =
             StillfailStations.claim_workspace(@tenant, @group, "dev_2", "ws_acme")
  end

  test "import_device preserves existing index cursors and skips conflicting legacy workspace_id" do
    {:ok, _} = StillfailStations.ensure(@tenant, @group, "dev_existing")

    Repo.query!(
      "UPDATE salix_stillfail_stations SET stats_epoch = 'ep1', stats_through = 42, index_epoch = 'iep1', index_through = 99 WHERE id = $1",
      [StillfailStations.id("dev_existing")]
    )

    assert {:ok, updated} =
             StillfailStations.import_device(@tenant, @group, "dev_existing", "ws_one")

    assert updated.stats_epoch == "ep1"
    assert updated.stats_through == 42
    assert updated.index_epoch == "iep1"
    assert updated.index_through == 99
    assert updated.workspace_id == "ws_one"

    # Legacy duplicate with the same workspace_id still gets its directory row without failing.
    assert {:ok, dup} =
             StillfailStations.import_device(@tenant, @group, "dev_dup", "ws_one")

    assert dup.device_id == "dev_dup"
    assert is_nil(dup.workspace_id)
  end

  test "link_shared supports same-tenant borrowing, rejects chaining/cross-tenant/cap, and separates unlink from cascade remove" do
    group_a = "grp1_sf_owner_a"
    group_b = "grp1_sf_borrow_b"
    group_c = "grp1_sf_borrow_c"
    other_tenant = "ten1_sf_other"

    assert {:ok, _} = StillfailStations.register(@tenant, group_a, "dev_owned", max: 1)

    assert {:ok, _} =
             StillfailStations.claim_workspace(@tenant, group_a, "dev_owned", "ws_shared")

    # Self-link refused.
    assert {:error, :same_group} =
             StillfailStations.link_shared(@tenant, group_a, group_a, "dev_owned", nil, max: 1)

    # Cross-tenant link refused (fail-closed).
    assert {:error, :source_not_found} =
             StillfailStations.link_shared(
               other_tenant,
               group_b,
               group_a,
               "dev_owned",
               nil,
               max: 1
             )

    # Borrowing succeeds and inherits workspace_id.
    assert {:ok, linked_b} =
             StillfailStations.link_shared(@tenant, group_b, group_a, "dev_owned", nil, max: 1)

    assert linked_b.source_group_id == group_a
    assert linked_b.workspace_id == "ws_shared"

    # Idempotent re-link succeeds even at max: 1.
    assert {:ok, ^linked_b} =
             StillfailStations.link_shared(@tenant, group_b, group_a, "dev_owned", nil, max: 1)

    # Chained borrowing (A -> B -> C) is rejected.
    assert {:error, :source_not_owned} =
             StillfailStations.link_shared(@tenant, group_c, group_b, "dev_owned", nil, max: 1)

    # Linking a second station into group_b hits max: 1.
    assert {:ok, _} = StillfailStations.register(@tenant, group_c, "dev_other", max: 1)

    assert {:error, :too_many_stillfail_stations} =
             StillfailStations.link_shared(@tenant, group_b, group_c, "dev_other", nil, max: 1)

    # Directory queries reflect ownership and link relationships.
    assert {:ok, ^group_a} = StillfailStations.owner_group(@tenant, group_a, "dev_owned")
    assert {:ok, ^group_a} = StillfailStations.owner_group(@tenant, group_b, "dev_owned")
    assert :error = StillfailStations.owner_group(@tenant, group_c, "dev_owned")
    assert StillfailStations.linked_device?(@tenant, group_b, "dev_owned", group_a)
    refute StillfailStations.linked_device?(other_tenant, group_b, "dev_owned", group_a)
    refute StillfailStations.linked_device?(@tenant, group_c, "dev_owned", group_a)
    assert [^group_b] = StillfailStations.linked_groups(@tenant, group_a, "dev_owned")
    assert {:ok, true} = StillfailStations.stillfail_device?(@tenant, group_b, "dev_owned")

    assert {:ok, owned_rows} = StillfailStations.list_owned_by_tenant(@tenant)

    assert Enum.map(owned_rows, &{&1.group_id, &1.device_id}) == [
             {group_c, "dev_other"},
             {group_a, "dev_owned"}
           ]

    # Borrower unlink deletes only borrower row and preserves owner row.
    assert {:ok, :unlinked} = StillfailStations.remove_in_group(@tenant, group_b, "dev_owned")
    assert {:ok, false} = StillfailStations.stillfail_device?(@tenant, group_b, "dev_owned")
    assert {:ok, true} = StillfailStations.stillfail_device?(@tenant, group_a, "dev_owned")

    # Re-link group_b and also link a fourth group, then remove owner -> cascades to all borrowers.
    group_d = "grp1_sf_borrow_d"

    assert {:ok, _} =
             StillfailStations.link_shared(@tenant, group_b, group_a, "dev_owned", nil, max: 1)

    assert {:ok, _} =
             StillfailStations.link_shared(@tenant, group_d, group_a, "dev_owned", nil, max: 1)

    assert [^group_b, ^group_d] = StillfailStations.linked_groups(@tenant, group_a, "dev_owned")

    assert {:ok, :removed} = StillfailStations.remove_in_group(@tenant, group_a, "dev_owned")
    assert {:ok, false} = StillfailStations.stillfail_device?(@tenant, group_a, "dev_owned")
    assert {:ok, false} = StillfailStations.stillfail_device?(@tenant, group_b, "dev_owned")
    assert {:ok, false} = StillfailStations.stillfail_device?(@tenant, group_d, "dev_owned")
    assert [] == StillfailStations.linked_groups(@tenant, group_a, "dev_owned")
  end
end
