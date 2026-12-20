defmodule SalixStore.Repo.Migrations.IndexConversationQuestionStateBackfill do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  @qstate_backfill_idx "salix_conversations_qstate_backfill_idx"

  def up do
    drop_if_invalid(@qstate_backfill_idx)

    sql!("""
    CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@qstate_backfill_idx}
      ON salix_conversations (group_id, conversation_id)
      WHERE kind = 'user_chat' AND revision > 0 AND deleted_at IS NULL
        AND threads_indexed
        AND question_state_indexed_seq < message_tail_seq
    """)

    unless index_state(@qstate_backfill_idx) == [[true, true]],
      do: raise("#{@qstate_backfill_idx} is missing or invalid")
  end

  def down do
    sql!("DROP INDEX CONCURRENTLY IF EXISTS #{@qstate_backfill_idx}")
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
