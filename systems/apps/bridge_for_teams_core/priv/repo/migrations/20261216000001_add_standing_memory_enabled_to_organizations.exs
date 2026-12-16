defmodule BridgeForTeams.Repo.Migrations.AddStandingMemoryEnabledToOrganizations do
  use Ecto.Migration

  def change do
    alter table(:organizations) do
      add(:standing_memory_enabled, :boolean, default: true, null: false)
    end
  end
end
