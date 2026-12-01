defmodule BridgeForTeams.Repo.Migrations.AddOrgTeamProjectionVersion do
  use Ecto.Migration

  # Monotonic per-organization counter for the Org -> Team Comma Workspace
  # projection (`BridgeForTeams.TeamWorkspaceProjection`). It increases in the
  # same transaction as each projected organization or member-role change.
  def up do
    execute("SET LOCAL lock_timeout TO '5s'")

    alter table(:organizations) do
      add(:team_projection_version, :bigint, null: false, default: 0)
    end
  end

  def down do
    alter table(:organizations) do
      remove(:team_projection_version)
    end
  end
end
