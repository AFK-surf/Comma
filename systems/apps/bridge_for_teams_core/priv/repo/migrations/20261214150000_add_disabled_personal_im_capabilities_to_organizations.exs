defmodule BridgeForTeams.Repo.Migrations.AddDisabledPersonalImCapabilitiesToOrganizations do
  use Ecto.Migration

  def change do
    alter table(:organizations) do
      add(:disabled_personal_im_capabilities, {:array, :string}, default: [], null: false)
    end
  end
end
