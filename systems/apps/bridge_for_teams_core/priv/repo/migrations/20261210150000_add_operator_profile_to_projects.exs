defmodule BridgeForTeams.Repo.Migrations.AddOperatorProfileToProjects do
  use Ecto.Migration

  # Expand only: nullable columns with no default, so every existing Swarm
  # stays as it is (all NULL). An Agent Swarm hired as an AI colleague
  # (`BridgeForTeams.Operators`) keeps its role template, charter, probation
  # and direct lead on its own `projects` row, with when its Day 1 started
  # (after its first chat connect) and when it was paused.
  # The row's deletion removes them; a deleted user leaves no lead.
  def change do
    alter table(:projects) do
      add :operator_role_template, :string
      add :operator_charter, :text
      add :operator_probation_days, :integer
      add :operator_probation_ends_at, :utc_datetime_usec
      add :operator_lead_user_id, references(:users, type: :binary_id, on_delete: :nilify_all)
      add :operator_greeted_at, :utc_datetime_usec
      add :operator_paused_at, :utc_datetime_usec
    end

    create constraint(:projects, :projects_operator_role_template_valid,
             check:
               "operator_role_template IS NULL OR operator_role_template IN ('customer_support', 'engineering_oncall', 'compute_ops', 'data_ops', 'custom')"
           )

    create constraint(:projects, :projects_operator_probation_days_valid,
             check:
               "operator_probation_days IS NULL OR (operator_probation_days >= 0 AND operator_probation_days <= 90)"
           )
  end
end
