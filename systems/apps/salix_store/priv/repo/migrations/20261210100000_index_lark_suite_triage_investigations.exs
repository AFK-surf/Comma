defmodule SalixStore.Repo.Migrations.IndexLarkSuiteTriageInvestigations do
  use Ecto.Migration

  # Group triage checks and expires running private investigations
  # (`SalixStore.GroupTriage.take_investigations/2`) every worker tick. Only a
  # few batches are `investigating` at any time, so this partial B-tree stays
  # small and no read scans the table's settled history.

  @disable_ddl_transaction true
  @disable_migration_lock true

  @index "lark_suite_triage_batches_investigating_idx"

  def up do
    case index_state() do
      [[true, true]] -> :ok
      [] -> :ok
      _invalid -> sql!("DROP INDEX CONCURRENTLY IF EXISTS #{@index}")
    end

    sql!("""
    CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@index}
      ON lark_suite_triage_batches (due_at, updated_at)
      WHERE state = 'applied' AND decision_kind = 'delegate' AND reason_code = 'investigating'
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
