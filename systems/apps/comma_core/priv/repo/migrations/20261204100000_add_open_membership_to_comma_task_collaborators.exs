defmodule Comma.Repo.Migrations.AddOpenMembershipToCommaTaskCollaborators do
  use Ecto.Migration

  # A Team Workspace's Collaborative Task started from this release on takes
  # members after it starts (`Comma.Collaborations.add_members/5`). Every row
  # that exists now keeps its fixed membership: the default is `false`.
  def change do
    alter table(:comma_task_collaborators) do
      add(:open_membership, :boolean, null: false, default: false)
    end
  end
end
