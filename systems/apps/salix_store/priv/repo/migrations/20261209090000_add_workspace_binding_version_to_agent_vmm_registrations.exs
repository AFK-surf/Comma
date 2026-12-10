defmodule SalixStore.Repo.Migrations.AddWorkspaceBindingVersionToAgentVmmRegistrations do
  use Ecto.Migration

  def up do
    alter table(:agent_vmm_registrations) do
      add_if_not_exists(:workspace_binding_version, :bigint)
    end
  end

  def down do
    alter table(:agent_vmm_registrations) do
      remove_if_exists(:workspace_binding_version, :bigint)
    end
  end
end
