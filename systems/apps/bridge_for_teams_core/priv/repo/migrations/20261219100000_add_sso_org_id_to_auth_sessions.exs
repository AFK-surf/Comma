defmodule BridgeForTeams.Repo.Migrations.AddSsoOrgIdToAuthSessions do
  use Ecto.Migration

  def change do
    alter table(:auth_sessions) do
      add(:sso_org_id, :binary_id)
    end
  end
end
