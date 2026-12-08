defmodule SalixStore.Repo.Migrations.RemoveOrphanedCloudVmStations do
  use Ecto.Migration

  # Removes control-plane Cloud VM rows (`kind = 'cloud_vm'`) in `salix_stations`
  # that are no longer referenced by any active Compute Workload.
  # Enrolled user device rows (`kind = 'device'`) are never touched.
  def up do
    execute("""
    WITH active_station_ids AS MATERIALIZED (
      SELECT DISTINCT w.spec->'device'->>'station_id' AS id
      FROM compute_workloads w
      JOIN compute_allocations a ON a.id = w.allocation_id
      WHERE w.spec->'device'->>'station_id' IS NOT NULL
        AND COALESCE(w.spec->>'group_default', 'true') <> 'false'
        AND w.desired_state <> 'stopped'
        AND w.deletion IS NULL
        AND a.status NOT IN ('released', 'failed')
    ),
    removed AS (
      UPDATE salix_stations s
      SET removed_at = NOW(),
          updated_at = NOW(),
          index_epoch = NULL,
          index_through = NULL,
          stats_epoch = NULL,
          stats_through = NULL
      WHERE s.kind = 'cloud_vm'
        AND s.removed_at IS NULL
        AND NOT EXISTS (
          SELECT 1
          FROM active_station_ids a
          WHERE a.id = s.id
        )
      RETURNING s.id
    ),
    deleted_tasks AS (
      DELETE FROM salix_station_task_index t
      USING removed r
      WHERE t.station_id = r.id
    )
    DELETE FROM salix_station_stats_index st
    USING removed r
    WHERE st.station_id = r.id
    """)
  end

  def down do
    :ok
  end
end
