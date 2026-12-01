defmodule BillingCore.Repo.Migrations.AddTeamsSelfServeTier do
  use Ecto.Migration

  def change do
    alter table(:billing_accounts) do
      add(:teams_self_serve, :boolean, null: false, default: false)
    end

    create(
      constraint(:billing_accounts, :billing_accounts_teams_tier_single,
        check: "NOT (teams_subscription_required AND teams_self_serve)"
      )
    )
  end
end
