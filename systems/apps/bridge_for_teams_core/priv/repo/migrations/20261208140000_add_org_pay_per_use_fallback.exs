defmodule BridgeForTeams.Repo.Migrations.AddOrgPayPerUseFallback do
  use Ecto.Migration

  # Whether a used-up subscription hands over to pay-per-use keys for a model
  # that both serve (`BridgeForTeams.Models.offered/4`). Off for every org.
  def change do
    alter table(:organizations) do
      add :pay_per_use_fallback, :boolean, null: false, default: false
    end
  end
end
