defmodule SalixStore.Repo.Migrations.AddSourceGroupIdToSalixStillfailStations do
  use Ecto.Migration

  # Adds nullable `source_group_id` to `salix_stillfail_stations` so another
  # Group in the same tenant can link to an existing Group-owned still.fail
  # station without creating a second connector credential. Expand-only:
  # existing owned rows keep `source_group_id IS NULL`.
  @disable_ddl_transaction true
  @disable_migration_lock true

  @index "salix_stillfail_stations_source_group_idx"

  def up do
    sql!("ALTER TABLE salix_stillfail_stations ADD COLUMN IF NOT EXISTS source_group_id text")

    case index_state() do
      [[true, true]] -> :ok
      [] -> :ok
      _invalid -> sql!("DROP INDEX CONCURRENTLY IF EXISTS #{@index}")
    end

    sql!("""
    CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@index}
      ON salix_stillfail_stations (tenant_id, source_group_id, device_id)
      WHERE source_group_id IS NOT NULL
    """)

    unless index_state() == [[true, true]], do: raise("#{@index} is missing or invalid")
  end

  def down do
    sql!("DROP INDEX CONCURRENTLY IF EXISTS #{@index}")
    sql!("ALTER TABLE salix_stillfail_stations DROP COLUMN IF EXISTS source_group_id")
  end

  defp index_state do
    repo().query!(
      """
      SELECT index_metadata.indisvalid, index_metadata.indisready
      FROM pg_index AS index_metadata
      JOIN pg_class AS index_class ON index_class.oid = index_metadata.indexrelid
      WHERE index_class.relnamespace = current_schema()::regnamespace
        AND index_class.relname = $1
      """,
      [@index]
    ).rows
  end

  defp sql!(statement), do: repo().query!(statement, [])
end
