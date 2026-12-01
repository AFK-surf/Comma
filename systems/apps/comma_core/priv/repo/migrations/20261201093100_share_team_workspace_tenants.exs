defmodule Comma.Repo.Migrations.ShareTeamWorkspaceTenants do
  use Ecto.Migration

  def change do
    execute("SET LOCAL lock_timeout TO '5s'", "SET LOCAL lock_timeout TO '5s'")

    create(
      index(:comma_workspaces, [:salix_tenant_id],
        name: :comma_workspaces_tenant_lookup_idx,
        where: "kind <> 'team' OR salix_tenant_id IS DISTINCT FROM org_salix_tenant_id"
      )
    )

    drop(
      unique_index(:comma_workspaces, [:salix_tenant_id], where: "kind IN ('standard', 'team')")
    )

    create(unique_index(:comma_workspaces, [:salix_tenant_id], where: "kind = 'standard'"))
  end
end
