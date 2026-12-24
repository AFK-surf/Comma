defmodule Comma.Repo.Migrations.AddOpenThreadRecheck do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  @index "comma_open_threads_due_recheck_index"

  def up do
    alter_column("ADD COLUMN IF NOT EXISTS next_recheck_at timestamp(6) without time zone")

    if index_state() == [[false]] do
      repo().query!("DROP INDEX CONCURRENTLY IF EXISTS public.#{@index}")
    end

    repo().query!("""
    CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@index}
      ON public.comma_open_threads (profile_id, next_recheck_at)
      WHERE status = 'open' AND due_on IS NOT NULL AND corrected_at IS NULL
    """)

    unless index_state() == [[true]], do: raise("public.#{@index} is missing or invalid")
  end

  def down do
    repo().query!("DROP INDEX CONCURRENTLY IF EXISTS public.#{@index}")
    alter_column("DROP COLUMN IF EXISTS next_recheck_at")
  end

  defp alter_column(action) do
    {:ok, _} =
      repo().transaction(fn ->
        repo().query!("SET LOCAL lock_timeout TO '5s'")
        repo().query!("ALTER TABLE public.comma_open_threads #{action}")
      end)
  end

  defp index_state do
    repo().query!("""
    SELECT indisvalid AND indisready FROM pg_index
    WHERE indexrelid = to_regclass('public.#{@index}')
    """).rows
  end
end
