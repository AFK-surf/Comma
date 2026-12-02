defmodule SalixStore.Repo.Migrations.AddWorkspaceIdToSalixStillfailStations do
  use Ecto.Migration

  # Promotes `salix_stillfail_stations` to the Group's bounded still.fail
  # candidate directory and enforces atomic `(tenant_id, group_id, workspace_id)`
  # uniqueness when a still.fail station binds its workspace. Expand-only:
  # nullable column plus two indexes so existing rows migrate without backfill.
  def change do
    alter table(:salix_stillfail_stations) do
      add(:workspace_id, :text)
    end

    create(
      index(:salix_stillfail_stations, [:tenant_id, :group_id, :device_id],
        name: :salix_stillfail_stations_tenant_group_device_idx
      )
    )

    create(
      unique_index(:salix_stillfail_stations, [:tenant_id, :group_id, :workspace_id],
        where: "workspace_id IS NOT NULL",
        name: :salix_stillfail_stations_group_workspace_uidx
      )
    )
  end
end
