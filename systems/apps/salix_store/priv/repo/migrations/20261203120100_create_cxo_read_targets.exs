defmodule SalixStore.Repo.Migrations.CreateCxoReadTargets do
  use Ecto.Migration

  # Expand only. The disposable projection of the Groups a tenant's `"cxo"`
  # Group may read while its Organization's CXO global read is on
  # (`SalixStore.CxoReadTargets`). BridgeForTeams rebuilds it from nothing on
  # every sync; nothing else writes it.
  def change do
    create table(:cxo_read_targets, primary_key: false) do
      add(:tenant_id, :text, primary_key: true)
      add(:group_id, :text, primary_key: true)
      add(:target_kind, :text, null: false)
      add(:visible_from, :utc_datetime_usec, null: false)
      add(:updated_at, :utc_datetime_usec, null: false)
    end

    create(
      constraint(:cxo_read_targets, :cxo_read_targets_kind_valid,
        check: "target_kind IN ('standard_swarm', 'team_workspace')"
      )
    )
  end
end
