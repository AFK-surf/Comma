defmodule SalixStore.Repo.Migrations.IndexAgentSessionHistorySummaries do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  @index "agent_session_history_summaries"

  # Hot.summaries/6 filters `agent_id=$1 AND session_id=$2 AND seq<=$3 AND
  # kind='fact' AND tool_name=$4`. Without a partial index on compaction
  # summary facts, history.search scans every hot document row in the session
  # (especially wide multi-part or parked sessions) and hits the 500 ms
  # statement_timeout. Indexing only `kind = 'fact'` avoids write overhead on
  # messages and tool results and does not reintroduce the dropped trigram GIN.
  def up do
    drop_if_invalid(@index)

    sql!("""
    CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@index}
      ON agent_session_history_documents (agent_id, session_id, tool_name, seq DESC, part DESC)
      WHERE kind = 'fact'
    """)

    unless index_state(@index) == [[true, true]],
      do: raise("#{@index} is missing or invalid")
  end

  def down do
    sql!("DROP INDEX CONCURRENTLY IF EXISTS #{@index}")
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
