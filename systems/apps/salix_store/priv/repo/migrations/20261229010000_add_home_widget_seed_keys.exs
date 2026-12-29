defmodule SalixStore.Repo.Migrations.AddHomeWidgetSeedKeys do
  use Ecto.Migration

  # Expand-only additive migration for workspace-scoped idempotent Home Widget
  # onboarding seeding, never-resurrect dismissal tracking, and one-shot
  # default-seeding completion marker.
  def up do
    execute("""
    ALTER TABLE home_widgets
      ADD COLUMN IF NOT EXISTS seed_key text
    """)

    execute("""
    ALTER TABLE home_spaces
      ADD COLUMN IF NOT EXISTS dismissed_seed_keys text[] NOT NULL DEFAULT '{}'::text[]
    """)

    execute("""
    ALTER TABLE home_workspace_revisions
      ADD COLUMN IF NOT EXISTS defaults_seeded_at bigint
    """)
  end

  def down do
    execute("""
    ALTER TABLE home_workspace_revisions
      DROP COLUMN IF EXISTS defaults_seeded_at
    """)

    execute("""
    ALTER TABLE home_spaces
      DROP COLUMN IF EXISTS dismissed_seed_keys
    """)

    execute("""
    ALTER TABLE home_widgets
      DROP COLUMN IF EXISTS seed_key
    """)
  end
end
