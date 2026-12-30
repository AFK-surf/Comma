defmodule SalixStore.Repo.Migrations.AddStationVmmLeaseToAgentVmmRegistrations do
  use Ecto.Migration

  def change do
    alter table(:agent_vmm_registrations) do
      add_if_not_exists(:station_vmm_station_id, :text)
      add_if_not_exists(:station_vmm_env_id, :text)
      add_if_not_exists(:station_vmm_owner_node, :text)
      add_if_not_exists(:station_vmm_connector_run_id, :text)
      add_if_not_exists(:station_vmm_capabilities, :map, default: %{}, null: false)
      add_if_not_exists(:station_vmm_epoch, :bigint, default: 0, null: false)
      add_if_not_exists(:station_vmm_lease_expires_at, :utc_datetime_usec)
    end
  end
end
