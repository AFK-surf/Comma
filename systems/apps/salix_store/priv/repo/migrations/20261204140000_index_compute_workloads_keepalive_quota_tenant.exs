defmodule SalixStore.Repo.Migrations.IndexComputeWorkloadsKeepaliveQuotaTenant do
  use Ecto.Migration

  # Expand only. The always-on seats of an organization's quota tenant are
  # counted, under the seats' lock, over the coding sandbox Workloads marked
  # with that tenant (`SalixStore.CodingSandboxes.grant_keepalive/3`). The
  # predicate is stable (kind and the marker, no state or time), so a
  # Workload stays in the index while its lease or run changes. No existing
  # row carries the marker: no backfill.

  @disable_ddl_transaction true
  @disable_migration_lock true

  @index "compute_workloads_keepalive_quota_tenant_idx"

  def up do
    drop_invalid_index(@index)

    sql!("""
    CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@index}
      ON compute_workloads ((spec->>'keepalive_quota_tenant'))
      WHERE kind IN ('coding_sandbox', 'member_coding_sandbox')
        AND (spec ? 'keepalive_quota_tenant')
    """)

    assert_index_contract!(@index, [
      "keepalive_quota_tenant",
      "coding_sandbox",
      "member_coding_sandbox"
    ])
  end

  def down do
    sql!("DROP INDEX CONCURRENTLY IF EXISTS #{@index}")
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

  defp assert_index_contract!(name, required_fragments) do
    case repo().query!(
           """
           SELECT index_metadata.indisvalid, index_metadata.indisready,
                  pg_get_indexdef(index_metadata.indexrelid)
           FROM pg_index AS index_metadata
           JOIN pg_class AS index_class ON index_class.oid = index_metadata.indexrelid
           JOIN pg_namespace AS index_namespace ON index_namespace.oid = index_class.relnamespace
           WHERE index_namespace.nspname = current_schema()
             AND index_class.relname = $1
           """,
           [name]
         ).rows do
      [[true, true, definition]] ->
        unless Enum.all?(required_fragments, &String.contains?(definition, &1)) do
          raise "#{name} has an incompatible catalog shape"
        end

      _ ->
        raise "#{name} is missing, invalid, or has an incompatible catalog shape"
    end
  end

  defp sql!(statement), do: repo().query!(statement, [])
end
