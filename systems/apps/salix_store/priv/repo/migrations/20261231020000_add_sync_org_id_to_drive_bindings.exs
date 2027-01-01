defmodule SalixStore.Repo.Migrations.AddSyncOrgIdToDriveBindings do
  use Ecto.Migration

  def up do
    alter table(:drive_bindings) do
      add_if_not_exists(:sync_org_id, :text)
    end
  end

  def down do
    alter table(:drive_bindings) do
      remove_if_exists(:sync_org_id, :text)
    end
  end
end
