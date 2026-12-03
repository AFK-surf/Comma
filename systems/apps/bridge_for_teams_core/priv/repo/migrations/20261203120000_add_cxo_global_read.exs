defmodule BridgeForTeams.Repo.Migrations.AddCxoGlobalRead do
  use Ecto.Migration

  # Expand only. `organizations.cxo_global_read_enabled_at` is nil while the
  # Organization's CXO global read is off (every row, and rows old releases
  # insert); `org_member_comma_bindings.activated_at` is when a binding last
  # became `active`, nil for bindings made active before it
  # (`BridgeForTeams.CxoGlobalRead` falls back to `created_at`).
  def change do
    alter table(:organizations) do
      add :cxo_global_read_enabled_at, :utc_datetime_usec
    end

    alter table(:org_member_comma_bindings) do
      add :activated_at, :utc_datetime_usec
    end
  end
end
