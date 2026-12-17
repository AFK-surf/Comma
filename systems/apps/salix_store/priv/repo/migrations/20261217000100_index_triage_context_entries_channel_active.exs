defmodule SalixStore.Repo.Migrations.IndexTriageContextEntriesChannelActive do
  use Ecto.Migration

  # Partial expression B-tree index supporting channel-scoped active entry
  # lookup, revocation, and additive legacy-row shadowing EXISTS predicates
  # without touching the existing `state` CHECK constraint.
  @disable_ddl_transaction true
  @disable_migration_lock true

  @index "triage_context_entries_channel_active_idx"

  def up do
    case index_state() do
      [[true, true]] -> :ok
      [] -> :ok
      _invalid -> sql!("DROP INDEX CONCURRENTLY IF EXISTS #{@index}")
    end

    sql!("""
    CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@index}
      ON triage_context_entries (
        project_id,
        kind,
        lower(btrim(COALESCE(payload->>'subject', ''))),
        (payload->>'channel_key')
      )
      WHERE state = 'active' AND payload->>'knowledge_scope' = 'channel'
    """)

    unless index_state() == [[true, true]], do: raise("#{@index} is missing or invalid")
  end

  def down, do: sql!("DROP INDEX CONCURRENTLY IF EXISTS #{@index}")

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
