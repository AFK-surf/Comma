defmodule Comma.Repo.Migrations.CreateCommaRouterThreadStates do
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS comma_router_thread_states (
      user_id text NOT NULL,
      workspace_id text NOT NULL,
      conversation_id text NOT NULL,
      root_message_id text NOT NULL,
      read_seq bigint NOT NULL DEFAULT 0,
      muted boolean NOT NULL DEFAULT false,
      marked_unread boolean NOT NULL DEFAULT false,
      updated_at timestamptz NOT NULL,
      PRIMARY KEY (user_id, workspace_id, conversation_id, root_message_id)
    )
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS comma_router_thread_states_active_flags_idx
      ON comma_router_thread_states (user_id, workspace_id, conversation_id)
      WHERE muted OR marked_unread
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS comma_router_thread_states_read_seq_idx
      ON comma_router_thread_states (user_id, workspace_id, conversation_id, read_seq DESC)
    """)
  end

  def down do
    execute("DROP TABLE IF EXISTS comma_router_thread_states")
  end
end
