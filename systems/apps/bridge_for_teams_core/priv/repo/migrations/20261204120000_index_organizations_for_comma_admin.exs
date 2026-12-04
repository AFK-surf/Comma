defmodule BridgeForTeams.Repo.Migrations.IndexOrganizationsForCommaAdmin do
  use Ecto.Migration

  # Expand only. Indexes for the Comma Admin organization list and search
  # (`BridgeForTeams.CommaAdminOrgs`): keyset pages newest first, and a
  # case-insensitive prefix match of the slug and the name. Old releases do
  # not read them. The indexes are built concurrently, so no write waits.
  @disable_ddl_transaction true
  @disable_migration_lock true

  @indexes [
    {"organizations_created_at_id_idx", "ON organizations (created_at DESC, id DESC)"},
    {"organizations_slug_prefix_idx", "ON organizations (slug text_pattern_ops)"},
    {"organizations_lower_name_prefix_idx", "ON organizations (lower(name) text_pattern_ops)"}
  ]

  def up do
    execute(fn -> Enum.each(@indexes, fn {name, _} -> drop_invalid_index(name) end) end)

    for {name, definition} <- @indexes do
      execute("CREATE INDEX CONCURRENTLY IF NOT EXISTS #{name} #{definition}")
    end
  end

  def down do
    for {name, _} <- Enum.reverse(@indexes) do
      execute("DROP INDEX CONCURRENTLY IF EXISTS #{name}")
    end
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
