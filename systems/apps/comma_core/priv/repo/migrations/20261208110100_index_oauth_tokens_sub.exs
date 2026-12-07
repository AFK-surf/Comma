defmodule Comma.Repo.Migrations.IndexOauthTokensSub do
  use Ecto.Migration

  # Expand only: indexes `oauth_tokens(sub)` so account-deletion OAuth token
  # revocation and deletion avoid sequential scans under the User row lock.
  @disable_ddl_transaction true
  @disable_migration_lock true

  def up do
    execute("CREATE INDEX CONCURRENTLY IF NOT EXISTS oauth_tokens_sub_idx ON oauth_tokens (sub)")
  end

  def down do
    execute("DROP INDEX CONCURRENTLY IF EXISTS oauth_tokens_sub_idx")
  end
end
