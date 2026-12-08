defmodule BridgeForTeams.Repo.Migrations.CreateDashboardVersions do
  use Ecto.Migration

  # Expand only: a new table. One row per dashboard version this installation
  # has served, with the What's new entry written for it
  # (`BridgeForTeams.WhatsNew`). Only the newest finished versions keep their
  # source, which the next version is compared with.
  def change do
    create table(:dashboard_versions, primary_key: false) do
      add :source_digest, :string, primary_key: true
      add :source, :binary
      add :entry, :map
      add :attempts, :integer, null: false, default: 1
      add :claimed_at, :utc_datetime_usec, null: false
      add :finished_at, :utc_datetime_usec
      add :created_at, :utc_datetime_usec, null: false
    end

    # The What's new list, newest first.
    create index(:dashboard_versions, [:created_at], where: "entry IS NOT NULL")
  end
end
