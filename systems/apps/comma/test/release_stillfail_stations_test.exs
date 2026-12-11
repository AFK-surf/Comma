defmodule Comma.ReleaseStillfailStationsTest do
  use SystemsClock.Case, async: false

  alias Salix.Control.{Groups, Tenants}
  alias SalixEnv.{ConnectorTokens, Registry, StillfailDevices}
  alias SalixStore.{CodingSandboxes, Keys, Repo, S3, StillfailStations}
  alias SalixWeb.Migrations.StillfailStationsBackfill

  @marker "stillfail_stations_directory_v1"

  setup do
    S3.Fake.reset()
    Repo.query!("DELETE FROM salix_cutover_markers WHERE name = $1", [@marker])
    Repo.query!("DELETE FROM salix_stillfail_stations")

    on_exit(fn ->
      S3.Fake.clear_blackhole()
      S3.Fake.reset()
      Repo.query!("DELETE FROM salix_cutover_markers WHERE name = $1", [@marker])
      Repo.query!("DELETE FROM salix_stillfail_stations")
    end)

    :ok
  end

  test "backfills pending and connected still.fail devices past >100 sandboxes across Comma and CFT groups" do
    {:ok, cft_tenant} = Tenants.create(%{"name" => "CFT Org"})
    {:ok, cft_group} = Groups.create(%{"name" => "Swarm"}, cft_tenant["tenant_id"])

    {:ok, comma_tenant} = Tenants.create(%{"name" => "Personal"})
    {:ok, comma_group} = Groups.create(%{"name" => "Default"}, comma_tenant["tenant_id"])

    # Seed 105 coding sandboxes in the CFT group so still.fail lies on page 2.
    for idx <- 1..105 do
      dev_id =
        CodingSandboxes.device_id("cnv1_#{String.pad_leading(Integer.to_string(idx), 4, "0")}")

      key = Keys.ctl_group_device(cft_tenant["tenant_id"], cft_group["group_id"], dev_id)

      {:ok, _} =
        S3.put(
          key,
          Jason.encode!(%{
            "device_id" => dev_id,
            "tenant_id" => cft_tenant["tenant_id"],
            "group_id" => cft_group["group_id"],
            "status" => "disconnected",
            "meta" => %{"kind" => "coding_sandbox"}
          })
        )
    end

    # Legacy still.fail device in CFT (connected, with workspace_id, no PG row yet).
    cft_sf_id = "dev_legacy_cft_sf"

    {:ok, _} =
      S3.put(
        Keys.ctl_group_device(cft_tenant["tenant_id"], cft_group["group_id"], cft_sf_id),
        Jason.encode!(%{
          "device_id" => cft_sf_id,
          "tenant_id" => cft_tenant["tenant_id"],
          "group_id" => cft_group["group_id"],
          "status" => "connected",
          "connected_at" => 1_796_000_000_000,
          "display_name" => "Acme · studio",
          "meta" => %{
            "surface" => "comma",
            "device_kind" => "stillfail",
            "stillfail_workspace" => "ws_cft_1"
          }
        })
      )

    # Legacy pending never-connected still.fail device in Comma (no PG row yet).
    comma_sf_id = "dev_legacy_comma_pending"

    {:ok, _} =
      S3.put(
        Keys.ctl_group_device(comma_tenant["tenant_id"], comma_group["group_id"], comma_sf_id),
        Jason.encode!(%{
          "device_id" => comma_sf_id,
          "tenant_id" => comma_tenant["tenant_id"],
          "group_id" => comma_group["group_id"],
          "status" => "disconnected",
          "meta" => %{"surface" => "comma", "device_kind" => "stillfail"}
        })
      )

    # Drain all post-rollout pages (skips >100 dev-sbx-* keys so it completes in 1 page).
    {total_processed, pages} = drain_pages(0, 0)
    assert total_processed == 2
    assert pages == 1

    # Idempotent: subsequent call does nothing.
    assert {:ok, %{processed: 0, done: true}} = StillfailStationsBackfill.after_rollout_page()

    # Both devices are now discoverable via the PG-backed StillfailDevices API.
    assert {:ok, [%{"id" => ^cft_sf_id, "workspace_id" => "ws_cft_1"}]} =
             StillfailDevices.list(cft_group["group_id"])

    assert {:ok, [%{"id" => ^comma_sf_id, "connected" => false}]} =
             StillfailDevices.list(comma_group["group_id"])

    # Workspace claim was populated in Postgres too.
    assert {:ok, ^cft_sf_id} =
             StillfailStations.workspace_holder(
               cft_tenant["tenant_id"],
               cft_group["group_id"],
               "dev_other",
               "ws_cft_1"
             )
  end

  test "backfill propagates S3 group-list errors without marking complete" do
    {:ok, tenant} = Tenants.create(%{"name" => "Transient Fault Org"})
    {:ok, group} = Groups.create(%{"name" => "Swarm"}, tenant["tenant_id"])

    {:ok, token} =
      ConnectorTokens.create_group_connector_token(group["group_id"], tenant["tenant_id"], %{
        "default_name" => "Monoid",
        "meta" => %{"surface" => "comma", "device_kind" => "stillfail"}
      })

    device_id = token["device_id"]

    :ok =
      S3.Fake.set_fault(
        {:fail, 503, :list, {:prefix, Keys.ctl_groups_prefix_for_tenant(tenant["tenant_id"])}}
      )

    assert {:error, {:stillfail_stations_groups, _, {:http, 503}}} =
             StillfailStationsBackfill.after_rollout_page()

    # Marker must NOT be complete; retrying after the fault succeeds and imports the device.
    assert {:ok, %{processed: 1, done: true}} = StillfailStationsBackfill.after_rollout_page()

    assert {:ok, [^device_id]} =
             StillfailStations.list_device_ids(tenant["tenant_id"], group["group_id"])
  end

  test "backfill batches multiple empty groups within one release page" do
    {:ok, tenant} = Tenants.create(%{"name" => "Many Groups Org"})
    for i <- 1..30, do: {:ok, _} = Groups.create(%{"name" => "G#{i}"}, tenant["tenant_id"])

    {0, pages} = drain_pages(0, 0)
    assert pages == 1
  end

  test "list and remove_all handle >64 legacy rows and unindexed legacy connect lines" do
    {:ok, tenant} = Tenants.create(%{"name" => "Legacy Volume Org"})
    {:ok, group} = Groups.create(%{"name" => "Swarm"}, tenant["tenant_id"])

    devices =
      for _ <- 1..70 do
        {:ok, token} =
          ConnectorTokens.create_group_connector_token(group["group_id"], tenant["tenant_id"], %{
            "default_name" => "Monoid",
            "meta" => %{"surface" => "comma", "device_kind" => "stillfail"}
          })

        token["device_id"]
      end

    # Backfill first 70 devices into PG.
    {70, _pages} = drain_pages(0, 0)

    assert {:ok, listed} = StillfailDevices.list(group["group_id"])
    assert length(listed) == 70

    # Also mint one unindexed legacy line (simulating pre-backfill window) and one stale PG row.
    {:ok, unindexed_token} =
      ConnectorTokens.create_group_connector_token(group["group_id"], tenant["tenant_id"], %{
        "default_name" => "Monoid",
        "meta" => %{"surface" => "comma", "device_kind" => "stillfail"}
      })

    unindexed_id = unindexed_token["device_id"]

    {:ok, _} =
      StillfailStations.ensure(tenant["tenant_id"], group["group_id"], "dev_stale_pg_row")

    assert :ok = StillfailDevices.remove_all(group["group_id"])

    assert {:ok, []} = StillfailStations.list_device_ids(tenant["tenant_id"], group["group_id"])

    for id <- [unindexed_id | devices] do
      assert {:error, :not_found} =
               Registry.get_device(tenant["tenant_id"], group["group_id"], id)
    end
  end

  test "concurrent backfill propagates mid-batch device-list errors and completes cleanly across small budgets" do
    pairs =
      for i <- 1..12 do
        {:ok, tenant} = Tenants.create(%{"name" => "Concurrent Org #{i}"})
        {:ok, group} = Groups.create(%{"name" => "Swarm #{i}"}, tenant["tenant_id"])

        {:ok, token} =
          ConnectorTokens.create_group_connector_token(group["group_id"], tenant["tenant_id"], %{
            "default_name" => "Monoid #{i}",
            "meta" => %{"surface" => "comma", "device_kind" => "stillfail"}
          })

        {tenant["tenant_id"], group["group_id"], token["device_id"]}
      end

    {fault_tenant, fault_group, _} = Enum.at(pairs, 5)

    :ok =
      S3.Fake.set_fault(
        {:fail, 503, :list, {:prefix, Keys.ctl_group_devices_prefix(fault_tenant, fault_group)}}
      )

    assert {:error, _} = StillfailStationsBackfill.after_rollout_page(concurrency: 8)

    # Retrying after the transient fault completes all 12 groups in 1 page with 8-way concurrency.
    assert {:ok, %{processed: 12, done: true}} =
             StillfailStationsBackfill.after_rollout_page(concurrency: 8)

    for {tenant_id, group_id, device_id} <- pairs do
      assert {:ok, [^device_id]} = StillfailStations.list_device_ids(tenant_id, group_id)
    end

    # Also verify cursor JSON round-tripping with minimal budgets (group_budget: 1, device_budget: 1)
    # and concurrent batches (group_budget: 3, device_budget: 2, concurrency: 8).
    for opts <- [
          [group_budget: 1, device_budget: 1, concurrency: 8],
          [group_budget: 3, device_budget: 2, concurrency: 8]
        ] do
      Repo.query!("DELETE FROM salix_stillfail_stations")

      total =
        Stream.unfold({:start, nil}, fn
          :done ->
            nil

          {_, cursor} ->
            json_cursor = if cursor, do: cursor |> Jason.encode!() |> Jason.decode!(), else: nil
            {:ok, %{processed: n, next: next}} = StillfailStationsBackfill.page(json_cursor, opts)
            {n, if(is_nil(next), do: :done, else: {:cont, next})}
        end)
        |> Enum.sum()

      assert total == 12
    end
  end

  test "mid-batch partial group resumes its remaining devices and preserves trailing groups in the batch" do
    {:ok, tenant} = Tenants.create(%{"name" => "Mid Batch Org"})

    groups =
      for i <- 1..6 do
        {:ok, group} = Groups.create(%{"name" => "G#{i}"}, tenant["tenant_id"])
        group["group_id"]
      end
      |> Enum.sort()

    expected_ids =
      groups
      |> Enum.with_index(1)
      |> Enum.flat_map(fn {group_id, idx} ->
        count = if idx == 3, do: 9, else: 1

        for j <- 1..count do
          {:ok, token} =
            ConnectorTokens.create_group_connector_token(group_id, tenant["tenant_id"], %{
              "default_name" => "Monoid #{idx}-#{j}",
              "meta" => %{"surface" => "comma", "device_kind" => "stillfail"}
            })

          {group_id, token["device_id"]}
        end
      end)

    # Batch 6 groups with device_budget: 12 (per_group_limit: 2): group 3 truncates mid-batch.
    assert {:ok, %{processed: p1, next: next1}} =
             StillfailStationsBackfill.page(nil,
               group_budget: 6,
               device_budget: 12,
               concurrency: 6
             )

    assert is_map(next1)
    assert p1 == 4
    # Group 3 stays at head with a device_cursor, and groups 4..6 remain queued behind it.
    assert length(next1["pending_groups"]) == 4
    assert is_binary(next1["device_cursor"])

    next1_json = next1 |> Jason.encode!() |> Jason.decode!()

    assert {:ok, %{processed: p2, next: nil}} =
             StillfailStationsBackfill.page(next1_json,
               group_budget: 6,
               device_budget: 50,
               concurrency: 6
             )

    assert p1 + p2 == length(expected_ids)

    for {group_id, device_id} <- expected_ids do
      assert {:ok, ids} = StillfailStations.list_device_ids(tenant["tenant_id"], group_id)
      assert device_id in ids
    end
  end

  defp drain_pages(acc, pages) when pages < 50 do
    case StillfailStationsBackfill.after_rollout_page() do
      {:ok, %{processed: n, done: true}} -> {acc + n, pages + 1}
      {:ok, %{processed: n, done: false}} -> drain_pages(acc + n, pages + 1)
    end
  end
end
