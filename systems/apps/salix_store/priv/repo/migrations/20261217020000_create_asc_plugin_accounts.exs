defmodule SalixStore.Repo.Migrations.CreateAscPluginAccounts do
  use Ecto.Migration

  # Single-authority Postgres tables for App Store Connect API Key plugin accounts
  # and iOS Task ASO nudge cooldowns.
  # Expand-only additive migration: old runtimes ignore these tables.
  def up do
    create_if_not_exists table(:asc_plugin_accounts, primary_key: false) do
      add(:binding_id, :text, primary_key: true)
      add(:tenant_id, :text, null: false)
      add(:group_id, :text, null: false)
      add(:key_type, :text, null: false, default: "team")
      add(:issuer_id, :text)
      add(:key_id, :text, null: false)
      add(:credentials_ciphertext, :binary, null: false)
      add(:default_app_id, :text)
      add(:default_app_name, :text)
      add(:default_bundle_id, :text)
      add(:discovered_apps, :jsonb, null: false, default: fragment("'[]'::jsonb"))
      add(:status, :text, null: false, default: "ok")
      add(:state, :text, null: false, default: "active")
      add(:created_at, :timestamptz, null: false, default: fragment("now()"))
      add(:updated_at, :timestamptz, null: false, default: fragment("now()"))
    end

    execute("""
    CREATE UNIQUE INDEX IF NOT EXISTS asc_plugin_accounts_group_active_uidx
      ON asc_plugin_accounts (tenant_id, group_id)
      WHERE state != 'retired'
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS asc_plugin_accounts_group_state_idx
      ON asc_plugin_accounts (tenant_id, group_id, state)
    """)

    create_if_not_exists table(:asc_aso_nudges, primary_key: false) do
      add(:id, :text, primary_key: true)
      add(:tenant_id, :text, null: false)
      add(:group_id, :text, null: false)
      add(:repo_key, :text, null: false)
      add(:trigger_kind, :text, null: false)
      add(:last_nudged_at, :timestamptz, null: false)
      add(:last_task_id, :text)
      add(:created_at, :timestamptz, null: false, default: fragment("now()"))
      add(:updated_at, :timestamptz, null: false, default: fragment("now()"))
    end

    execute("""
    CREATE UNIQUE INDEX IF NOT EXISTS asc_aso_nudges_scope_uidx
      ON asc_aso_nudges (tenant_id, group_id, repo_key, trigger_kind)
    """)

    create_if_not_exists table(:asc_retired_scopes, primary_key: false) do
      add(:scope_key, :text, primary_key: true)
      add(:retired_at, :timestamptz, null: false, default: fragment("now()"))
    end
  end

  def down do
    drop_if_exists(table(:asc_retired_scopes))
    drop_if_exists(table(:asc_aso_nudges))
    drop_if_exists(table(:asc_plugin_accounts))
  end
end
