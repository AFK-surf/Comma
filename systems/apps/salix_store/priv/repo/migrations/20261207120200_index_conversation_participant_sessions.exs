defmodule SalixStore.Repo.Migrations.IndexConversationParticipantSessions do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true
  @index "salix_conversation_participants_session"

  def up do
    # PostgreSQL leaves an invalid index if a concurrent build is interrupted.
    execute(fn ->
      case repo().query!(
             "SELECT indisvalid FROM pg_index WHERE indexrelid = to_regclass($1)",
             [@index]
           ).rows do
        [[false]] -> repo().query!("DROP INDEX CONCURRENTLY IF EXISTS #{@index}")
        _ -> :ok
      end
    end)

    execute("""
    CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@index}
      ON salix_conversation_participants (group_id, session_id)
      WHERE session_id IS NOT NULL AND deleted_at IS NULL
    """)
  end

  def down, do: execute("DROP INDEX CONCURRENTLY IF EXISTS #{@index}")
end
