defmodule SalixStore.Repo.Migrations.AddConversationSearchTaskCreatedAt do
  use Ecto.Migration

  # Expand only. The Task's creation time (milliseconds, from the canonical
  # Conversation) on its search projection state, for the CXO global read
  # `visible_from` check of a title hit (`SalixStore.ConversationSearch`).
  # A nullable column without a default changes only the catalog. A state
  # written before this release has none and no title hit on that path
  # until its next projection write stamps it: its Task is older than any
  # `visible_from`, since the switch did not exist before.
  def change do
    alter table(:conversation_search_states) do
      add_if_not_exists(:task_created_at, :bigint)
    end
  end
end
