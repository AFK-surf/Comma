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
end
