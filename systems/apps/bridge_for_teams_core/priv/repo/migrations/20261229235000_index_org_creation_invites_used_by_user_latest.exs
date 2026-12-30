defmodule BridgeForTeams.Repo.Migrations.IndexOrgCreationInvitesUsedByUserLatest do
  use Ecto.Migration

  # Expand only. Partial B-tree index for reading the latest redeemed invite
  # organization per user (`BridgeForTeams.OrgCreationInvites.redeemed_org_slug_for_user/3`).
  # Built concurrently so writes do not wait.
  @disable_ddl_transaction true
  @disable_migration_lock true

  @index_name "org_creation_invites_used_by_user_latest_idx"
  @index_definition "ON org_creation_invites (used_by_user_id, used_at DESC, id DESC) WHERE used_at IS NOT NULL"

  def up do
    execute(fn -> drop_invalid_index(@index_name) end)
    execute("CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@index_name} #{@index_definition}")
  end

  def down do
    execute("DROP INDEX CONCURRENTLY IF EXISTS #{@index_name}")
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
