defmodule BillingCore.Repo.Migrations.IndexPersonalAutoTopupJobs do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  @old_index "org_auto_topup_jobs_org_inflight_uidx"
  @org_index "org_auto_topup_jobs_org_inflight_v2_uidx"
  @personal_index "org_auto_topup_jobs_personal_inflight_uidx"
  @completed_index "org_auto_topup_jobs_personal_completed_idx"

  def up do
    execute(fn ->
      Enum.each([@org_index, @personal_index, @completed_index], &drop_invalid/1)
    end)

    execute("""
    CREATE UNIQUE INDEX CONCURRENTLY IF NOT EXISTS #{@org_index}
      ON org_auto_topup_jobs (org_id)
      WHERE org_id IS NOT NULL AND status IN ('pending', 'processing')
    """)

    execute("""
    CREATE UNIQUE INDEX CONCURRENTLY IF NOT EXISTS #{@personal_index}
      ON org_auto_topup_jobs (pool_billing_account_id)
      WHERE org_id IS NULL AND status IN ('pending', 'processing')
    """)

    execute("""
    CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@completed_index}
      ON org_auto_topup_jobs (pool_billing_account_id, updated_at)
      WHERE org_id IS NULL AND status = 'succeeded'
    """)

    execute(fn -> assert_valid([@org_index, @personal_index, @completed_index]) end)
    execute("DROP INDEX CONCURRENTLY IF EXISTS #{@old_index}")
  end

  def down do
    execute(fn -> drop_invalid(@old_index) end)

    execute("""
    CREATE UNIQUE INDEX CONCURRENTLY IF NOT EXISTS #{@old_index}
      ON org_auto_topup_jobs (org_id) WHERE status IN ('pending', 'processing')
    """)

    execute(fn -> assert_valid([@old_index]) end)
    execute("DROP INDEX CONCURRENTLY IF EXISTS #{@completed_index}")
    execute("DROP INDEX CONCURRENTLY IF EXISTS #{@personal_index}")
    execute("DROP INDEX CONCURRENTLY IF EXISTS #{@org_index}")
  end

  defp drop_invalid(name) do
    if index_valid?(name) == false do
      repo().query!("DROP INDEX CONCURRENTLY IF EXISTS #{name}")
    end
  end

  defp assert_valid(names) do
    Enum.each(names, fn name ->
      unless index_valid?(name), do: raise("Auto top-up index is not valid: #{name}")
    end)
  end

  defp index_valid?(name) do
    case repo().query!("SELECT indisvalid FROM pg_index WHERE indexrelid = to_regclass($1)", [
           name
         ]).rows do
      [[valid]] -> valid
      [] -> nil
    end
  end
end
