defmodule BridgeForTeams.Repo.Migrations.DropRedundantPrefixIndexes do
  use Ecto.Migration

  # Each index is a non-unique, non-partial B-tree whose columns are a leading
  # prefix of a wider non-partial index on the same table, which serves the
  # same lookups and foreign-key cascades.

  @disable_ddl_transaction true
  @disable_migration_lock true

  @indexes [
    {"feishu_app_bindings_org_id_index", "feishu_app_bindings", "org_id"},
    {"org_sso_identities_org_id_provider_index", "org_sso_identities", "org_id, provider"},
    {"search_grants_org_id_subject_kind_subject_id_index", "search_grants",
     "org_id, subject_kind, subject_id"}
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
