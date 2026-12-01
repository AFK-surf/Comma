defmodule Comma.Repo.Migrations.AddTeamWorkspaceOrgProjection do
  use Ecto.Migration

  # Org -> Team Comma Workspace projection columns
  # (`Comma.TeamWorkspaces.apply_org_projection/1`). All are null or 0 on
  # `standard` and `guest` Workspaces. `org_role` is a UI projection only and
  # never authorizes an organization management write.
  def up do
    execute("SET LOCAL lock_timeout TO '5s'")

    alter table(:comma_workspaces) do
      add(:org_slug, :text)
      add(:org_icon_hash, :text)
      add(:org_status, :text)
      add(:org_model_policy, :map)
      add(:org_role, :text)
      add(:org_projection_version, :bigint, null: false, default: 0)
      add(:org_role_version, :bigint, null: false, default: 0)
    end
  end

  def down do
    alter table(:comma_workspaces) do
      remove(:org_slug)
      remove(:org_icon_hash)
      remove(:org_status)
      remove(:org_model_policy)
      remove(:org_role)
      remove(:org_projection_version)
      remove(:org_role_version)
    end
  end
end
