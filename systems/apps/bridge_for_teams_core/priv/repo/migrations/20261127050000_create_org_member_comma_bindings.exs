defmodule BridgeForTeams.Repo.Migrations.CreateOrgMemberCommaBindings do
  use Ecto.Migration

  def up do
    create table(:org_member_comma_bindings, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :org_id, references(:organizations, type: :binary_id, on_delete: :delete_all),
        null: false

      add :user_id, references(:users, type: :binary_id, on_delete: :delete_all), null: false
      add :comma_email, :string, null: false
      add :comma_user_id, :string
      add :team_workspace_id, :string
      add :team_billing_account_id, :string
      add :binding_version, :bigint, null: false, default: 1
      add :status, :string, null: false
      add :bound_by_user_id, references(:users, type: :binary_id, on_delete: :nilify_all)
      add :bound_at, :utc_datetime_usec
      add :accepted_at, :utc_datetime_usec
      add :revoked_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec, inserted_at: :created_at)
    end

    create unique_index(:org_member_comma_bindings, [:org_id, :user_id],
             name: :org_member_comma_bindings_org_id_user_id_index
           )

    create unique_index(:org_member_comma_bindings, [:org_id, :comma_user_id],
             where:
               "comma_user_id IS NOT NULL AND status IN ('pending_acceptance', 'provisioning', 'active')",
             name: :org_member_comma_bindings_org_comma_user_active_idx
           )

    create unique_index(:org_member_comma_bindings, [:org_id, :comma_email],
             where:
               "status IN ('pending_signup', 'pending_acceptance', 'provisioning', 'active')",
             name: :org_member_comma_bindings_org_comma_email_active_idx
           )

    create index(:org_member_comma_bindings, [:comma_email, :status])
    create index(:org_member_comma_bindings, [:comma_user_id, :status])
    create index(:org_member_comma_bindings, [:org_id, :status])

    create constraint(
             :org_member_comma_bindings,
             :org_member_comma_bindings_status_valid,
             check:
               "status IN ('pending_signup', 'pending_acceptance', 'provisioning', 'active', 'suspended', 'unbound')"
           )

    create constraint(
             :org_member_comma_bindings,
             :org_member_comma_bindings_version_positive,
             check: "binding_version >= 1"
           )
  end

  def down do
    drop table(:org_member_comma_bindings)
  end
end
