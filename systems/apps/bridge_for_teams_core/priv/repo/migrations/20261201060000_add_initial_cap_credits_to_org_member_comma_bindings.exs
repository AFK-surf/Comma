defmodule BridgeForTeams.Repo.Migrations.AddInitialCapCreditsToOrgMemberCommaBindings do
  use Ecto.Migration

  # The monthly credit cap an admin chose when inviting the member. The
  # billing cap row exists only once the Team Workspace is active, so the
  # binding holds the choice until activation applies it.
  def change do
    alter table(:org_member_comma_bindings) do
      add :initial_cap_credits, :bigint
    end
  end
end
