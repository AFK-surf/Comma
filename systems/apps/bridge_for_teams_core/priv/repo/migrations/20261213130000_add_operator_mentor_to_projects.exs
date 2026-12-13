defmodule BridgeForTeams.Repo.Migrations.AddOperatorMentorToProjects do
  use Ecto.Migration

  # Expand only: nullable column with no default, so every existing Swarm
  # stays as it is (NULL). An AI colleague (`BridgeForTeams.Operators`)
  # optionally names a colleague mentor on its `projects` row. Deleting the
  # user clears the slot; setting a mentor grants no Swarm permissions.
  def change do
    alter table(:projects) do
      add :operator_mentor_user_id, references(:users, type: :binary_id, on_delete: :nilify_all)
    end
  end
end
