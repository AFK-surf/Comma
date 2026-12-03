defmodule BridgeForTeams.Repo.Migrations.AddOrgStrictSwarmGovernance do
  use Ecto.Migration

  # Expand only. The organization switch for strict Agent Swarm governance
  # (`BridgeForTeams.SwarmGovernance`), off by default: existing rows and rows
  # that old releases insert keep today's behavior. Old releases neither read
  # nor write the column.
  def change do
    alter table(:organizations) do
      add :strict_swarm_governance, :boolean, null: false, default: false
    end
  end
end
