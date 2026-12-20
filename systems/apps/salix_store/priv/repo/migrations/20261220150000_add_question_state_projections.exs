defmodule SalixStore.Repo.Migrations.AddQuestionStateProjections do
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS salix_conversation_question_deciders (
      group_id text NOT NULL,
      conversation_id text NOT NULL,
      target_message_id text NOT NULL,
      decider_kind text NOT NULL,
      decider_message_id text NOT NULL,
      decider_seq bigint NOT NULL,
      PRIMARY KEY (group_id, conversation_id, target_message_id, decider_kind),
      CONSTRAINT salix_conv_q_deciders_conversation_fkey
        FOREIGN KEY (group_id, conversation_id)
        REFERENCES salix_conversations (group_id, conversation_id)
        ON DELETE CASCADE,
      CONSTRAINT salix_conv_q_deciders_kind_chk
        CHECK (decider_kind IN ('explicit', 'direct'))
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS salix_conversation_thread_backfill (
      group_id text NOT NULL,
      conversation_id text NOT NULL,
      root_message_id text NOT NULL,
      summary jsonb NOT NULL,
      PRIMARY KEY (group_id, conversation_id, root_message_id),
      CONSTRAINT salix_conv_thread_backfill_conversation_fkey
        FOREIGN KEY (group_id, conversation_id)
        REFERENCES salix_conversations (group_id, conversation_id)
        ON DELETE CASCADE
    )
    """)

    execute("""
    ALTER TABLE salix_conversation_threads
      ADD COLUMN IF NOT EXISTS pending_question_state jsonb
    """)

    execute("""
    ALTER TABLE salix_conversations
      ADD COLUMN IF NOT EXISTS question_state_indexed_seq bigint NOT NULL DEFAULT 0
    """)
  end

  def down do
    execute("""
    ALTER TABLE salix_conversations
      DROP COLUMN IF EXISTS question_state_indexed_seq
    """)

    execute("""
    ALTER TABLE salix_conversation_threads
      DROP COLUMN IF EXISTS pending_question_state
    """)

    execute("DROP TABLE IF EXISTS salix_conversation_thread_backfill")
    execute("DROP TABLE IF EXISTS salix_conversation_question_deciders")
  end
end
