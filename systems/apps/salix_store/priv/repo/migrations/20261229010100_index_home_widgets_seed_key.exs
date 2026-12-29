defmodule SalixStore.Repo.Migrations.IndexHomeWidgetsSeedKey do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  @seed_key_index "home_widgets_workspace_seed_key_uidx"

  # Guarantees concurrent onboarding / layout seeding never inserts duplicate
  # active widgets for the same (workspace_id, seed_key) across any Space.
  def up do
    drop_if_invalid(@seed_key_index)

    sql!("""
    CREATE UNIQUE INDEX CONCURRENTLY IF NOT EXISTS #{@seed_key_index}
      ON home_widgets (workspace_id, seed_key)
      WHERE archived_at IS NULL AND seed_key IS NOT NULL
    """)

    unless index_state(@seed_key_index) == [[true, true]],
      do: raise("#{@seed_key_index} is missing or invalid")
  end

  def down do
    sql!("DROP INDEX CONCURRENTLY IF EXISTS #{@seed_key_index}")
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
