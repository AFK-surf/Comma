defmodule Comma.Repo.Migrations.AddHomeSpacesDesktopFlag do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def up do
    execute("SET lock_timeout TO '5s'")

    execute("""
    ALTER TABLE comma_desktop_feature_flags
      ADD COLUMN IF NOT EXISTS home_spaces_enabled boolean,
      ADD COLUMN IF NOT EXISTS home_spaces_user_ids varchar(255)[]
    """)

    execute("""
    ALTER TABLE comma_user_desktop_flags
      ADD COLUMN IF NOT EXISTS home_spaces_enabled boolean NOT NULL DEFAULT false
    """)

    execute("RESET lock_timeout")
  end

  def down, do: raise("Preserve desktop feature flags. Use a forward migration.")
end
