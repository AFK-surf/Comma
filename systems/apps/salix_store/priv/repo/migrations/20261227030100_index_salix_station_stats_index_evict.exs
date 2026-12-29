defmodule SalixStore.Repo.Migrations.IndexSalixStationStatsIndexEvict do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  @task_index "salix_station_stats_index_station_task_evict_idx"
  @usage_index "salix_station_stats_index_station_usage_evict_idx"

  # Supports `SalixStore.StationStatsIndex` cap-eviction queries without sorting
  # all rows of a station under the `FOR UPDATE` station lock:
  #   * task count & oldest-task eviction: `(station_id, rev, key) WHERE kind = 'task'`
  #   * undated & oldest-dated usage eviction: `(station_id, day NULLS FIRST, rev, key) WHERE kind = 'usage'`
  def up do
    drop_if_invalid(@task_index)

    sql!("""
    CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@task_index}
      ON salix_station_stats_index (station_id, rev, key)
      WHERE kind = 'task'
    """)

    unless index_state(@task_index) == [[true, true]],
      do: raise("#{@task_index} is missing or invalid")

    drop_if_invalid(@usage_index)

    sql!("""
    CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@usage_index}
      ON salix_station_stats_index (station_id, day NULLS FIRST, rev, key)
      WHERE kind = 'usage'
    """)

    unless index_state(@usage_index) == [[true, true]],
      do: raise("#{@usage_index} is missing or invalid")
  end

  def down do
    sql!("DROP INDEX CONCURRENTLY IF EXISTS #{@usage_index}")
    sql!("DROP INDEX CONCURRENTLY IF EXISTS #{@task_index}")
  end

  defp drop_if_invalid(name) do
    case index_state(name) do
      [[true, true]] -> :ok
      [] -> :ok
      _invalid -> sql!("DROP INDEX CONCURRENTLY IF EXISTS #{name}")
    end
  end

  defp index_state(name) do
    repo().query!(
      """
      SELECT index_metadata.indisvalid, index_metadata.indisready
      FROM pg_index AS index_metadata
      JOIN pg_class AS index_class ON index_class.oid = index_metadata.indexrelid
      JOIN pg_namespace AS index_namespace ON index_namespace.oid = index_class.relnamespace
      WHERE index_namespace.nspname = current_schema()
        AND index_class.relname = $1
      """,
      [name]
    ).rows
  end

  defp sql!(statement), do: repo().query!(statement, [])
end
