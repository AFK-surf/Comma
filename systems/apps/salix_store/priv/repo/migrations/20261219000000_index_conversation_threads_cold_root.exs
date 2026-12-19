defmodule SalixStore.Repo.Migrations.IndexConversationThreadsColdRoot do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  @cold_root_idx "salix_conversation_threads_cold_root_idx"

  def up do
    drop_if_invalid(@cold_root_idx)

    sql!("""
    CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@cold_root_idx}
      ON salix_conversation_threads (group_id, conversation_id, root_message_id)
      WHERE root_actor_type IS NULL
    """)

    unless index_state(@cold_root_idx) == [[true, true]],
      do: raise("#{@cold_root_idx} is missing or invalid")
  end

  def down do
    sql!("DROP INDEX CONCURRENTLY IF EXISTS #{@cold_root_idx}")
  end

  defp drop_if_invalid(index_name) do
    case index_state(index_name) do
      [[true, true]] -> :ok
      [] -> :ok
      _invalid -> sql!("DROP INDEX CONCURRENTLY IF EXISTS #{index_name}")
    end
  end

  defp index_state(index_name) do
    repo().query!(
      """
      SELECT index_metadata.indisvalid, index_metadata.indisready
      FROM pg_index AS index_metadata
      JOIN pg_class AS index_class ON index_class.oid = index_metadata.indexrelid
      WHERE index_class.relnamespace = current_schema()::regnamespace
        AND index_class.relname = $1
      """,
      [index_name]
    ).rows
  end

  defp sql!(statement), do: repo().query!(statement, [])
end
