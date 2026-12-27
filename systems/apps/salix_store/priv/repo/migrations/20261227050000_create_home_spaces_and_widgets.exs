defmodule SalixStore.Repo.Migrations.CreateHomeSpacesAndWidgets do
  use Ecto.Migration

  # Expand-only additive migration for Comma Home Spaces, Home Widgets,
  # and persistent Widget Records (keyed by widget_id, independent of view_rev).
  # Old runtimes ignore these tables.
  def up do
    create_if_not_exists table(:home_ui_views, primary_key: false) do
      add(:workspace_id, :text, primary_key: true)
      add(:ui_ref, :text, primary_key: true)
      add(:ui_payload, :jsonb, null: false)
      add(:created_at, :bigint, null: false)
    end

    create_if_not_exists table(:home_workspace_revisions, primary_key: false) do
      add(:workspace_id, :text, primary_key: true)
      add(:revision, :bigint, null: false, default: 0)
      add(:updated_at, :bigint, null: false)
    end

    create_if_not_exists table(:home_spaces, primary_key: false) do
      add(:id, :text, primary_key: true)
      add(:workspace_id, :text, null: false)
      add(:name, :text, null: false)
      add(:icon, :text, null: false, default: "home")
      add(:theme, :jsonb, null: false, default: fragment("'{}'::jsonb"))
      add(:sort_order, :integer, null: false, default: 0)
      add(:is_default, :boolean, null: false, default: false)
      add(:archived_at, :bigint)
      add(:revision, :integer, null: false, default: 1)
      add(:created_at, :bigint, null: false)
      add(:updated_at, :bigint, null: false)
    end

    execute("""
    CREATE INDEX IF NOT EXISTS home_spaces_workspace_active_order_idx
      ON home_spaces (workspace_id, archived_at, sort_order, created_at)
    """)

    execute("""
    CREATE UNIQUE INDEX IF NOT EXISTS home_spaces_workspace_default_uidx
      ON home_spaces (workspace_id)
      WHERE is_default = true AND archived_at IS NULL
    """)

    create_if_not_exists table(:home_widgets, primary_key: false) do
      add(:id, :text, primary_key: true)
      add(:workspace_id, :text, null: false)

      add(
        :space_id,
        references(:home_spaces, column: :id, type: :text, on_delete: :delete_all),
        null: false
      )

      add(:kind, :text, null: false)
      add(:size, :text, null: false, default: "regular")
      add(:sort_order, :integer, null: false, default: 0)
      add(:col, :integer, null: false, default: 0)
      add(:title, :text, null: false, default: "")
      add(:icon, :text)
      add(:phase, :text, null: false, default: "pinned")
      add(:placement_owner, :text, null: false, default: "user")
      add(:ui_ref, :text)
      add(:ui_payload, :jsonb)
      add(:view_rev, :integer, null: false, default: 1)
      add(:loop_id, :text)
      add(:schedule_id, :text)
      add(:source_conversation_id, :text)
      add(:source_message_id, :text)
      add(:builtin_type, :text)
      add(:state_json, :jsonb, null: false, default: fragment("'{}'::jsonb"))
      add(:revision, :integer, null: false, default: 1)
      add(:archived_at, :bigint)
      add(:created_at, :bigint, null: false)
      add(:updated_at, :bigint, null: false)
    end

    execute("""
    CREATE INDEX IF NOT EXISTS home_widgets_workspace_active_order_idx
      ON home_widgets (workspace_id, archived_at, sort_order, col, created_at)
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS home_widgets_space_active_order_idx
      ON home_widgets (space_id, archived_at, sort_order, col, created_at)
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS home_widgets_loop_active_idx
      ON home_widgets (workspace_id, loop_id)
      WHERE loop_id IS NOT NULL AND archived_at IS NULL
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS home_widgets_schedule_active_idx
      ON home_widgets (workspace_id, schedule_id)
      WHERE schedule_id IS NOT NULL AND archived_at IS NULL
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS home_widgets_dismissed_builtin_idx
      ON home_widgets (workspace_id, builtin_type)
      WHERE kind = 'builtin' AND archived_at IS NOT NULL AND builtin_type IS NOT NULL
    """)

    create_if_not_exists table(:home_widget_records, primary_key: false) do
      add(
        :widget_id,
        references(:home_widgets, column: :id, type: :text, on_delete: :delete_all),
        primary_key: true
      )

      add(:key, :text, primary_key: true)
      add(:workspace_id, :text, null: false)
      add(:value, :jsonb, null: false)
      add(:updated_at, :bigint, null: false)
      add(:by, :text, null: false, default: "user")
    end

    execute("""
    CREATE INDEX IF NOT EXISTS home_widget_records_workspace_widget_idx
      ON home_widget_records (workspace_id, widget_id)
    """)
  end

  def down do
    drop_if_exists(table(:home_widget_records))
    drop_if_exists(table(:home_widgets))
    drop_if_exists(table(:home_spaces))
    drop_if_exists(table(:home_workspace_revisions))
    drop_if_exists(table(:home_ui_views))
  end
end
