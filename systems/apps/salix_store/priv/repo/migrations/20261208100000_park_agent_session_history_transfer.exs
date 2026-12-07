defmodule SalixStore.Repo.Migrations.ParkAgentSessionHistoryTransfer do
  use Ecto.Migration

  # Expand only. A record of more than 128 parts at a Session's cold frontier
  # stays in PG, so its transfer cannot progress. parked_cold_through records
  # that frontier, and the replacement pending index leaves such a Session out
  # until new records arrive. Existing parked Sessions get the marker on their
  # next visit: no backfill. Nothing scans agent_session_history_due.
  # agent_session_history_pending stays for the discovery query of Pods that
  # still run the previous release.

  @disable_ddl_transaction true
  @disable_migration_lock true

  @index "agent_session_history_pending_work"

  def up do
    sql!(
      "ALTER TABLE agent_session_history_states ADD COLUMN IF NOT EXISTS parked_cold_through bigint"
    )

    drop_invalid_index(@index)

    sql!("""
    CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@index}
      ON agent_session_history_states (agent_id, session_id)
      WHERE target_seq > indexed_through
        OR (cold_through < GREATEST(indexed_through - 256, 0)
          AND cold_through IS DISTINCT FROM parked_cold_through)
    """)

    sql!("DROP INDEX CONCURRENTLY IF EXISTS agent_session_history_due")
  end

  def down do
    sql!("""
    CREATE INDEX CONCURRENTLY IF NOT EXISTS agent_session_history_due
      ON agent_session_history_states (checked_at, agent_id, session_id)
    """)

    sql!("DROP INDEX CONCURRENTLY IF EXISTS #{@index}")
    sql!("ALTER TABLE agent_session_history_states DROP COLUMN IF EXISTS parked_cold_through")
  end

  defp drop_invalid_index(name) do
    case repo().query!(
           """
           SELECT index_metadata.indisvalid, index_metadata.indisready
           FROM pg_index AS index_metadata
           JOIN pg_class AS index_class ON index_class.oid = index_metadata.indexrelid
           JOIN pg_namespace AS index_namespace ON index_namespace.oid = index_class.relnamespace
           WHERE index_namespace.nspname = current_schema()
             AND index_class.relname = $1
           """,
           [name]
         ).rows do
      [[false, _ready]] -> sql!("DROP INDEX CONCURRENTLY IF EXISTS #{name}")
      [[_valid, false]] -> sql!("DROP INDEX CONCURRENTLY IF EXISTS #{name}")
      _ -> :ok
    end
  end

  defp sql!(statement), do: repo().query!(statement, [])
end
