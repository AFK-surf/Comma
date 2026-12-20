defmodule Comma.Repo.Migrations.AddThreadRootToRouterNotificationMessages do
  use Ecto.Migration

  # Adds nullable `thread_root_message_id` to `comma_router_notification_messages`
  # so main-chat reads only clear main-timeline positions while thread reads and
  # mutes clear their corresponding thread positions. Expand-only: existing rows
  # keep `thread_root_message_id IS NULL`.
  @disable_ddl_transaction true
  @disable_migration_lock true

  @index "comma_router_notification_messages_thread_root_seq_idx"

  def up do
    sql!(
      "ALTER TABLE comma_router_notification_messages ADD COLUMN IF NOT EXISTS thread_root_message_id text"
    )

    case index_state() do
      [[true, true]] -> :ok
      [] -> :ok
      _invalid -> sql!("DROP INDEX CONCURRENTLY IF EXISTS #{@index}")
    end

    sql!("""
    CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@index}
      ON comma_router_notification_messages (workspace_id, thread_root_message_id, seq)
    """)

    unless index_state() == [[true, true]], do: raise("#{@index} is missing or invalid")
  end

  def down do
    sql!("DROP INDEX CONCURRENTLY IF EXISTS #{@index}")

    sql!(
      "ALTER TABLE comma_router_notification_messages DROP COLUMN IF EXISTS thread_root_message_id"
    )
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
