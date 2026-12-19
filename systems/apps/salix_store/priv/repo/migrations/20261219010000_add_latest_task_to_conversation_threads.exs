defmodule SalixStore.Repo.Migrations.AddLatestTaskToConversationThreads do
  use Ecto.Migration

  def up do
    execute("""
    ALTER TABLE salix_conversation_threads
      ADD COLUMN IF NOT EXISTS latest_task_conversation_id text
    """)
  end

  def down do
    execute("""
    ALTER TABLE salix_conversation_threads
      DROP COLUMN IF EXISTS latest_task_conversation_id
    """)
  end
end
