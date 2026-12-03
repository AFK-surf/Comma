defmodule BridgeForTeams.Repo.Migrations.CreateDreamingSchedules do
  use Ecto.Migration

  # Expand only: two new tables. An Organization's offline Dreaming schedule
  # (one row, off until an owner turns it on) and one row per distillation
  # window it ran or skipped (`BridgeForTeams.DreamingDistillation`).
  def change do
    create table(:dreaming_schedules, primary_key: false) do
      add :org_id, references(:organizations, type: :binary_id, on_delete: :delete_all),
        primary_key: true

      add :enabled, :boolean, null: false, default: false
      add :period, :string, null: false, default: "daily"
      add :owner_user_id, references(:users, type: :binary_id, on_delete: :nilify_all)
      add :last_window_until_at, :utc_datetime_usec
      add :next_run_at, :utc_datetime_usec
      add :paused_reason, :string

      timestamps(type: :utc_datetime_usec, inserted_at: :created_at)
    end

    create constraint(:dreaming_schedules, :dreaming_schedules_period_valid,
             check: "period IN ('daily', 'weekly')"
           )

    create index(:dreaming_schedules, [:next_run_at],
             name: :dreaming_schedules_due_index,
             where: "enabled"
           )

    create table(:dreaming_runs, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :org_id, references(:organizations, type: :binary_id, on_delete: :delete_all),
        null: false

      add :trigger, :string, null: false
      add :actor_user_id, references(:users, type: :binary_id, on_delete: :nilify_all)
      add :status, :string, null: false
      add :reason, :string
      add :window_since, :utc_datetime_usec
      add :window_until, :utc_datetime_usec
      add :conversation_id, :string
      add :read_calls, :integer, null: false, default: 0
      add :proposals, :integer, null: false, default: 0
      add :expires_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec, inserted_at: :created_at)
    end

    create constraint(:dreaming_runs, :dreaming_runs_status_valid,
             check: "status IN ('claimed', 'started', 'skipped', 'failed')"
           )

    create constraint(:dreaming_runs, :dreaming_runs_trigger_valid,
             check: "trigger IN ('schedule', 'manual')"
           )

    create index(:dreaming_runs, [:org_id, :created_at])

    create unique_index(:dreaming_runs, [:org_id, :window_since, :window_until],
             name: :dreaming_runs_org_window_index,
             where: "window_since IS NOT NULL"
           )

    create index(:dreaming_runs, [:conversation_id],
             name: :dreaming_runs_conversation_index,
             where: "conversation_id IS NOT NULL"
           )
  end
end
