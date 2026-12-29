defmodule BillingCore.Repo.Migrations.AddPackageMultiplierOverrides do
  use Ecto.Migration

  def up do
    execute("""
    ALTER TABLE billing_package_versions
      ADD COLUMN credit_multipliers_override jsonb,
      ADD COLUMN override_revision bigint NOT NULL DEFAULT 0,
      ADD COLUMN override_updated_at timestamptz,
      ADD COLUMN override_updated_by_command_id text
    """)
  end

  def down do
    execute("""
    ALTER TABLE billing_package_versions
      DROP COLUMN credit_multipliers_override,
      DROP COLUMN override_revision,
      DROP COLUMN override_updated_at,
      DROP COLUMN override_updated_by_command_id
    """)
  end
end
