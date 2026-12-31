defmodule SalixStore.Repo.Migrations.AddIndexSyncedAtToSalixStillfailStations do
  use Ecto.Migration

  def change do
    alter table(:salix_stillfail_stations) do
      add_if_not_exists :index_synced_at, :utc_datetime_usec
    end
  end
end
