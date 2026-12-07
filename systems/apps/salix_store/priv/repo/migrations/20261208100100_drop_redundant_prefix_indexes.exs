defmodule SalixStore.Repo.Migrations.DropRedundantPrefixIndexes do
  use Ecto.Migration

  # Each index is a non-unique, non-partial B-tree whose columns are a leading
  # prefix of a wider non-partial index on the same table, which serves the
  # same lookups and foreign-key cascades.

  @disable_ddl_transaction true
  @disable_migration_lock true

  @indexes [
    {"agent_group_api_keys_group_id_index", "agent_group_api_keys", "group_id"},
    {"compute_migration_items_run_id_legacy_id_index", "compute_migration_items",
     "run_id, legacy_id"},
    {"compute_workloads_allocation_id_index", "compute_workloads", "allocation_id"},
    {"runtime_subscription_bindings_tenant_id_account_id_index", "runtime_subscription_bindings",
     "tenant_id, account_id"},
    {"salix_task_feed_entries_conversation_idx", "salix_task_feed_entries",
     "group_id, conversation_id"}
  ]

  def up do
    for {name, _table, _columns} <- @indexes,
        do: repo().query!("DROP INDEX CONCURRENTLY IF EXISTS #{name}", [])
  end

  def down do
    for {name, table, columns} <- @indexes,
        do:
          repo().query!(
            "CREATE INDEX CONCURRENTLY IF NOT EXISTS #{name} ON #{table} (#{columns})",
            []
          )
  end
end
