defmodule SalixStore.Repo.Migrations.AddStatsRowCountToStations do
  use Ecto.Migration

  @lock_timeout "5s"

  # Cache the per-station row count alongside `stats_epoch`/`stats_through` so
  # `SalixStore.StationStatsIndex.apply_page/3` does not run an unconditional
  # full-station `count(*)` under the station `FOR UPDATE` lock on every page.
  # Nullable expand-only columns; existing rows start NULL and calibrate lazily
  # on the next net-positive insert or reset page.
  def up do
    execute("SET LOCAL lock_timeout TO '#{@lock_timeout}'")

    execute("""
    ALTER TABLE salix_stations
    ADD COLUMN IF NOT EXISTS stats_row_count bigint
    """)

    execute("""
    ALTER TABLE salix_stillfail_stations
    ADD COLUMN IF NOT EXISTS stats_row_count bigint
    """)
  end

  def down do
    execute("SET LOCAL lock_timeout TO '#{@lock_timeout}'")

    execute("""
    ALTER TABLE salix_stations
    DROP COLUMN IF EXISTS stats_row_count
    """)

    execute("""
    ALTER TABLE salix_stillfail_stations
    DROP COLUMN IF EXISTS stats_row_count
    """)
  end
end
