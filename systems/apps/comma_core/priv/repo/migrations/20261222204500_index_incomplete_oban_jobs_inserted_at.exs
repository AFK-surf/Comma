defmodule Comma.Repo.Migrations.IndexIncompleteObanJobsInsertedAt do
  use Ecto.Migration
  @disable_ddl_transaction true
  @disable_migration_lock true

  @index_name "oban_jobs_incomplete_inserted_at_index"

  # Oban's uniqueness check for `states: :incomplete` filters
  # `state = ANY($1) AND inserted_at >= $2 AND args @> $3 LIMIT 1`.
  # Without a partial index covering the five incomplete states from
  # `Oban.Job.unique_states(:incomplete)`, PostgreSQL combines the full-table
  # `args` GIN index with a broad state index scan across a day of finished jobs.
  def up do
    drop_if_invalid(@index_name)

    sql!("""
    CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@index_name}
      ON public.oban_jobs (inserted_at)
      WHERE state IN ('suspended', 'available', 'scheduled', 'executing', 'retryable')
    """)

    unless index_state(@index_name) == [[true, true]],
      do: raise("public.#{@index_name} is missing or invalid")
  end

  def down do
    sql!("DROP INDEX CONCURRENTLY IF EXISTS public.#{@index_name}")
  end

  defp drop_if_invalid(index_name) do
    case index_state(index_name) do
      [[true, true]] -> :ok
      [] -> :ok
      _invalid -> sql!("DROP INDEX CONCURRENTLY IF EXISTS public.#{index_name}")
    end
  end

  defp index_state(index_name) do
    repo().query!(
      """
      SELECT index_metadata.indisvalid, index_metadata.indisready
      FROM pg_index AS index_metadata
      JOIN pg_class AS index_class ON index_class.oid = index_metadata.indexrelid
      JOIN pg_namespace AS ns ON ns.oid = index_class.relnamespace
      WHERE ns.nspname = 'public' AND index_class.relname = $1
      """,
      [index_name]
    ).rows
  end

  defp sql!(statement), do: repo().query!(statement, [])
end
