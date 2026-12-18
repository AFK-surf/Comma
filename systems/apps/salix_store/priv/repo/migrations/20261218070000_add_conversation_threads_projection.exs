defmodule SalixStore.Repo.Migrations.AddConversationThreadsProjection do
  use Ecto.Migration

  def up do
    execute("""
    ALTER TABLE salix_conversation_messages
      ADD COLUMN IF NOT EXISTS thread_root_message_id text
    """)

    execute("""
    ALTER TABLE salix_conversations
      ADD COLUMN IF NOT EXISTS threads_indexed boolean NOT NULL DEFAULT false
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS salix_conversation_threads (
      group_id text NOT NULL,
      conversation_id text NOT NULL,
      root_message_id text NOT NULL,
      root_seq bigint NOT NULL,
      root_actor_type text,
      root_platform_source text,
      root_preview text,
      root_created_at timestamptz NOT NULL,
      reply_count integer NOT NULL DEFAULT 0,
      last_reply_seq bigint NOT NULL,
      last_reply_message_id text NOT NULL,
      last_reply_at timestamptz NOT NULL,
      last_reply_preview text,
      last_reply_actor_type text,
      last_reply_platform_source text,
      participants jsonb NOT NULL DEFAULT '[]'::jsonb,
      has_pending_card boolean NOT NULL DEFAULT false,
      PRIMARY KEY (group_id, conversation_id, root_message_id),
      CONSTRAINT salix_conversation_threads_conversation_fkey
        FOREIGN KEY (group_id, conversation_id)
        REFERENCES salix_conversations (group_id, conversation_id)
        ON DELETE CASCADE
    )
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS salix_conversation_threads_active_idx
      ON salix_conversation_threads (group_id, conversation_id, last_reply_at DESC, root_message_id DESC)
      WHERE reply_count > 0
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS salix_conversation_threads_unread_scan_idx
      ON salix_conversation_threads (group_id, conversation_id, last_reply_seq DESC)
      WHERE reply_count > 0
    """)
  end

  def down do
    execute("DROP TABLE IF EXISTS salix_conversation_threads")

    execute("""
    ALTER TABLE salix_conversations
      DROP COLUMN IF EXISTS threads_indexed
    """)

    execute("""
    ALTER TABLE salix_conversation_messages
      DROP COLUMN IF EXISTS thread_root_message_id
    """)
  end
end
