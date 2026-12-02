defmodule BridgeForTeams.Repo.Migrations.AddCmftProjectRuntimeAndSubscriptionPools do
  use Ecto.Migration

  def up do
    alter table(:projects) do
      add :execution_mode, :string, null: false, default: "cloud"
      add :cmft_config, :map, null: false, default: %{}
      add :mcp_revision, :bigint, null: false, default: 1
    end

    create constraint(:projects, :projects_execution_mode_valid,
             check: "execution_mode IN ('cloud', 'cmft')"
           )

    create constraint(:projects, :projects_mcp_revision_positive, check: "mcp_revision >= 1")

    create index(:projects, [:execution_mode])

    create table(:cmft_sandboxes, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :org_id, references(:organizations, type: :binary_id, on_delete: :delete_all),
        null: false

      add :project_id, references(:projects, type: :binary_id, on_delete: :delete_all),
        null: false

      add :salix_tenant_id, :string, null: false
      add :salix_group_id, :string, null: false
      add :sandbox_name, :string, null: false
      add :image, :string
      add :size, :string, null: false, default: "standard"
      add :state, :string, null: false, default: "provisioning"
      add :desired_state, :string, null: false, default: "running"
      add :station_id, :string
      add :enroll_token_id, :binary_id
      add :profile_revision, :bigint, null: false, default: 1
      add :applied_profile_revision, :bigint
      add :profile_sync_error, :string
      add :last_l4es_state, :string
      add :last_error, :string
      add :last_synced_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec, inserted_at: :created_at)
    end

    create unique_index(:cmft_sandboxes, [:sandbox_name],
             name: :cmft_sandboxes_sandbox_name_index
           )

    create unique_index(:cmft_sandboxes, [:station_id],
             where: "station_id IS NOT NULL",
             name: :cmft_sandboxes_station_id_unique_idx
           )

    create index(:cmft_sandboxes, [:project_id])
    create index(:cmft_sandboxes, [:org_id])
    create index(:cmft_sandboxes, [:salix_group_id])

    create constraint(:cmft_sandboxes, :cmft_sandboxes_state_valid,
             check:
               "state IN ('provisioning', 'running', 'stopped', 'restarting', 'error', 'deleting', 'deleted')"
           )

    create constraint(:cmft_sandboxes, :cmft_sandboxes_desired_state_valid,
             check: "desired_state IN ('running', 'stopped', 'deleted')"
           )

    create table(:cmft_enroll_tokens, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :org_id, references(:organizations, type: :binary_id, on_delete: :delete_all),
        null: false

      add :project_id, references(:projects, type: :binary_id, on_delete: :delete_all),
        null: false

      add :sandbox_id, references(:cmft_sandboxes, type: :binary_id, on_delete: :delete_all),
        null: false

      add :tenant_id, :string, null: false
      add :group_id, :string, null: false
      add :enroller_user_id, :string, null: false
      add :name, :string, null: false
      add :secret_hash, :binary, null: false
      add :max_uses, :integer, null: false, default: 1
      add :uses_count, :integer, null: false, default: 0
      add :expires_at, :utc_datetime_usec, null: false
      add :revoked_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec, inserted_at: :created_at, updated_at: false)
    end

    create index(:cmft_enroll_tokens, [:sandbox_id])
    create index(:cmft_enroll_tokens, [:project_id])

    create table(:cmft_channel_threads, primary_key: false) do
      add :thread_key, :string, primary_key: true

      add :project_id, references(:projects, type: :binary_id, on_delete: :delete_all),
        null: false

      add :salix_group_id, :string, null: false
      add :conversation_id, :string, null: false
      add :last_source_message_id, :string
      add :last_trusted_origin, :map, null: false, default: %{}

      timestamps(type: :utc_datetime_usec, inserted_at: :created_at)
    end

    create index(:cmft_channel_threads, [:project_id])
    create index(:cmft_channel_threads, [:salix_group_id, :conversation_id])
  end

  def down do
    drop table(:cmft_channel_threads)
    drop table(:cmft_enroll_tokens)
    drop table(:cmft_sandboxes)

    drop index(:projects, [:execution_mode])
    drop constraint(:projects, :projects_mcp_revision_positive)
    drop constraint(:projects, :projects_execution_mode_valid)

    alter table(:projects) do
      remove :mcp_revision
      remove :cmft_config
      remove :execution_mode
    end
  end
end
