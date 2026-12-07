defmodule Comma.Repo.Migrations.DropRedundantPrefixIndexes do
  use Ecto.Migration

  # Each index is a non-unique, non-partial B-tree whose columns are a leading
  # prefix of a wider non-partial index on the same table, which serves the
  # same lookups and foreign-key cascades.

  @disable_ddl_transaction true
  @disable_migration_lock true

  @indexes [
    {"comma_linear_agent_sessions_installation_id_index", "comma_linear_agent_sessions",
     "installation_id"},
    {"comma_task_collaborators_host_user_id_index", "comma_task_collaborators", "host_user_id"}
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
