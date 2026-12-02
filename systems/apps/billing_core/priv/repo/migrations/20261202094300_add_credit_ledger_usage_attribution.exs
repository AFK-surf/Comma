defmodule BillingCore.Repo.Migrations.AddCreditLedgerUsageAttribution do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def up do
    execute("""
    ALTER TABLE credit_ledger
      ADD COLUMN IF NOT EXISTS org_id text,
      ADD COLUMN IF NOT EXISTS group_id text,
      ADD COLUMN IF NOT EXISTS bft_user_id text
    """)

    execute(fn ->
      drop_invalid_index("credit_ledger_org_inserted_idx")
      drop_invalid_index("credit_ledger_unattributed_account_time_idx")
    end)

    execute("""
    CREATE INDEX CONCURRENTLY IF NOT EXISTS credit_ledger_org_inserted_idx
      ON credit_ledger (org_id, inserted_at DESC, id) WHERE org_id IS NOT NULL
    """)

    execute("""
    CREATE INDEX CONCURRENTLY IF NOT EXISTS credit_ledger_unattributed_account_time_idx
      ON credit_ledger (billing_account_id, inserted_at DESC, id) WHERE org_id IS NULL
    """)
  end

  def down do
    execute("DROP INDEX CONCURRENTLY IF EXISTS credit_ledger_unattributed_account_time_idx")
    execute("DROP INDEX CONCURRENTLY IF EXISTS credit_ledger_org_inserted_idx")

    execute("""
    ALTER TABLE credit_ledger
      DROP COLUMN IF EXISTS org_id,
      DROP COLUMN IF EXISTS group_id,
      DROP COLUMN IF EXISTS bft_user_id
    """)
  end

  # PostgreSQL leaves an invalid index if a concurrent build is interrupted.
  defp drop_invalid_index(name) do
    repo = repo()

    case repo.query!(
           "SELECT indisvalid FROM pg_index WHERE indexrelid = to_regclass($1)",
           [name]
         ).rows do
      [[false]] -> repo.query!("DROP INDEX CONCURRENTLY IF EXISTS #{name}")
      _ -> :ok
    end
  end
end
