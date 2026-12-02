defmodule BridgeForTeams.Repo.Migrations.AddDailyBriefMemberRetryAt do
  use Ecto.Migration

  def change do
    alter table(:daily_brief_members) do
      add :brief_retry_at, :utc_datetime_usec
    end
  end
end
