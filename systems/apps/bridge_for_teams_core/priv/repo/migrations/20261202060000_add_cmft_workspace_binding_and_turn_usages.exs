defmodule BridgeForTeams.Repo.Migrations.AddCmftWorkspaceBindingAndTurnUsages do
  use Ecto.Migration

  def up do
    alter table(:projects) do
      add :cmft_workspace_device_id, :string
      add :cmft_workspace_mode, :string
    end

    create constraint(:projects, :projects_cmft_workspace_mode_valid,
             check:
               "cmft_workspace_mode IS NULL OR cmft_workspace_mode IN ('workers_only', 'full')"
           )

    create constraint(:projects, :projects_cmft_workspace_binding_complete,
             check: "(cmft_workspace_device_id IS NULL) = (cmft_workspace_mode IS NULL)"
           )

    create index(:projects, [:cmft_workspace_device_id],
             where: "cmft_workspace_device_id IS NOT NULL",
             name: :projects_cmft_workspace_device_id_idx
           )

    alter table(:cmft_channel_threads) do
      add :last_station_id, :string
    end

    create table(:cmft_turn_usages, primary_key: false) do
      add :project_id, references(:projects, type: :binary_id, on_delete: :delete_all),
        primary_key: true

      add :id, :string, primary_key: true

      add :org_id, :binary_id, null: false
      add :salix_group_id, :string, null: false
      add :agent_id, :string
      add :cft_session_id, :string
      add :role, :string, null: false
      add :thread_key, :string
      add :runtime, :string
      add :model, :string
      add :input_tokens, :bigint, null: false, default: 0
      add :output_tokens, :bigint, null: false, default: 0
      add :cache_read_tokens, :bigint, null: false, default: 0
      add :cache_write_tokens, :bigint, null: false, default: 0
      add :duration_ms, :bigint, null: false, default: 0
      add :tool_calls, :integer, null: false, default: 0
      add :reported_by, :string, null: false
      add :occurred_at, :utc_datetime_usec, null: false

      timestamps(type: :utc_datetime_usec, inserted_at: :created_at, updated_at: false)
    end

    create index(:cmft_turn_usages, [:project_id, :occurred_at])
    create index(:cmft_turn_usages, [:org_id, :occurred_at])

    create constraint(:cmft_turn_usages, :cmft_turn_usages_role_valid,
             check: "role IN ('router', 'worker')"
           )

    create constraint(:cmft_turn_usages, :cmft_turn_usages_counts_non_negative,
             check:
               "input_tokens >= 0 AND output_tokens >= 0 AND cache_read_tokens >= 0 AND cache_write_tokens >= 0 AND duration_ms >= 0 AND tool_calls >= 0"
           )
  end

  def down do
    drop table(:cmft_turn_usages)

    alter table(:cmft_channel_threads) do
      remove :last_station_id
    end

    drop index(:projects, [:cmft_workspace_device_id],
           name: :projects_cmft_workspace_device_id_idx
         )

    drop constraint(:projects, :projects_cmft_workspace_binding_complete)
    drop constraint(:projects, :projects_cmft_workspace_mode_valid)

    alter table(:projects) do
      remove :cmft_workspace_device_id
      remove :cmft_workspace_mode
    end
  end
end
