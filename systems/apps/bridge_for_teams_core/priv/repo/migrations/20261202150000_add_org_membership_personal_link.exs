defmodule BridgeForTeams.Repo.Migrations.AddOrgMembershipPersonalLink do
  use Ecto.Migration

  # Expand only. A member's personal Comma account link lives on their
  # `org_memberships` row (`BridgeForTeams.PersonalBridge`); two organization
  # switches, off by default, allow work to move between the organization and
  # its members' personal Comma. Old releases neither read nor write these
  # columns. The indexes are built concurrently, so no write waits for them.
  @disable_ddl_transaction true
  @disable_migration_lock true

  def up do
    execute("SET lock_timeout TO '5s'")

    execute("""
    ALTER TABLE org_memberships
      ADD COLUMN IF NOT EXISTS personal_comma_user_id text,
      ADD COLUMN IF NOT EXISTS personal_link_version integer NOT NULL DEFAULT 1,
      ADD COLUMN IF NOT EXISTS personal_linked_at timestamp(6) without time zone
    """)

    execute("""
    ALTER TABLE organizations
      ADD COLUMN IF NOT EXISTS allow_cft_to_personal boolean NOT NULL DEFAULT false,
      ADD COLUMN IF NOT EXISTS allow_personal_to_cft boolean NOT NULL DEFAULT false
    """)

    execute("RESET lock_timeout")

    execute(fn ->
      drop_invalid_index("org_memberships_org_personal_comma_user_uidx")
      drop_invalid_index("org_memberships_personal_comma_user_idx")
    end)

    execute("""
    CREATE UNIQUE INDEX CONCURRENTLY IF NOT EXISTS org_memberships_org_personal_comma_user_uidx
      ON org_memberships (org_id, personal_comma_user_id)
      WHERE personal_comma_user_id IS NOT NULL
    """)

    execute("""
    CREATE INDEX CONCURRENTLY IF NOT EXISTS org_memberships_personal_comma_user_idx
      ON org_memberships (personal_comma_user_id)
      WHERE personal_comma_user_id IS NOT NULL
    """)
  end

  def down do
    execute("DROP INDEX CONCURRENTLY IF EXISTS org_memberships_personal_comma_user_idx")
    execute("DROP INDEX CONCURRENTLY IF EXISTS org_memberships_org_personal_comma_user_uidx")

    execute("""
    ALTER TABLE organizations
      DROP COLUMN IF EXISTS allow_personal_to_cft,
      DROP COLUMN IF EXISTS allow_cft_to_personal
    """)

    execute("""
    ALTER TABLE org_memberships
      DROP COLUMN IF EXISTS personal_linked_at,
      DROP COLUMN IF EXISTS personal_link_version,
      DROP COLUMN IF EXISTS personal_comma_user_id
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
