defmodule SalixStore.Repo.Migrations.IndexConversationMessagesThreads do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  @thread_root_idx "salix_conversation_messages_thread_root_seq_idx"
  @main_timeline_idx "salix_conversation_messages_main_timeline_idx"
  @backfill_idx "salix_conversations_threads_backfill_idx"

  def up do
    drop_if_invalid(@thread_root_idx)

    sql!("""
    CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@thread_root_idx}
      ON salix_conversation_messages (group_id, conversation_id, thread_root_message_id, seq)
      WHERE thread_root_message_id IS NOT NULL AND NOT tombstone
    """)

    unless index_state(@thread_root_idx) == [[true, true]],
      do: raise("#{@thread_root_idx} is missing or invalid")

    drop_if_invalid(@main_timeline_idx)

    sql!("""
    CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@main_timeline_idx}
      ON salix_conversation_messages (group_id, conversation_id, seq)
      WHERE thread_root_message_id IS NOT NULL AND thread_root_message_id = message_id AND NOT tombstone
    """)

    unless index_state(@main_timeline_idx) == [[true, true]],
      do: raise("#{@main_timeline_idx} is missing or invalid")

    drop_if_invalid(@backfill_idx)

    sql!("""
    CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@backfill_idx}
      ON salix_conversations (group_id, conversation_id)
      WHERE kind = 'user_chat' AND revision > 0 AND deleted_at IS NULL AND NOT threads_indexed
    """)

    unless index_state(@backfill_idx) == [[true, true]],
      do: raise("#{@backfill_idx} is missing or invalid")
  end

  def down do
    sql!("DROP INDEX CONCURRENTLY IF EXISTS #{@backfill_idx}")
    sql!("DROP INDEX CONCURRENTLY IF EXISTS #{@main_timeline_idx}")
    sql!("DROP INDEX CONCURRENTLY IF EXISTS #{@thread_root_idx}")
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
