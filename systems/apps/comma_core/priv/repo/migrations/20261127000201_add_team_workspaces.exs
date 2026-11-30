defmodule Comma.Repo.Migrations.AddTeamWorkspaces do
  use Ecto.Migration

  def up do
    execute("SET LOCAL lock_timeout TO '5s'")

    alter table(:comma_workspaces) do
      add(:org_id, :text)
      add(:org_name, :text)
      add(:org_salix_tenant_id, :text)
      add(:bft_user_id, :text)
      add(:binding_id, :text)
      add(:binding_version, :bigint, null: false, default: 0)
    end

    drop(constraint(:comma_workspaces, :comma_workspaces_kind_valid))

    execute("""
    ALTER TABLE comma_workspaces
    ADD CONSTRAINT comma_workspaces_kind_valid CHECK (
      kind IN ('standard', 'guest', 'team')
      AND (kind != 'guest' OR salix_worker_agent_id IS NULL)
      AND (kind != 'team' OR org_id IS NOT NULL)
    ) NOT VALID
    """)

    execute("ALTER TABLE comma_workspaces VALIDATE CONSTRAINT comma_workspaces_kind_valid")

    drop(
      unique_index(:comma_workspaces, [:salix_tenant_id],
        name: :comma_workspaces_salix_tenant_id_index
      )
    )

    create(
      unique_index(:comma_workspaces, [:salix_tenant_id],
        name: :comma_workspaces_salix_tenant_id_index,
        where: "kind IN ('standard', 'team')"
      )
    )

    create(
      unique_index(:comma_workspaces, [:org_id, :owner_user_id],
        name: :comma_workspaces_team_org_owner_uidx,
        where: "kind = 'team' AND status NOT IN ('deleted', 'suspended')"
      )
    )

    create(
      index(:comma_workspaces, [:org_id, :bft_user_id],
        name: :comma_workspaces_team_org_bft_user_idx,
        where: "kind = 'team'"
      )
    )

    create table(:comma_team_binding_watermarks, primary_key: false) do
      add(:org_id, :text, primary_key: true)
      add(:bft_user_id, :text, primary_key: true)
      add(:binding_id, :text, null: false)
      add(:last_version, :bigint, null: false)
      add(:last_op, :text, null: false)
      add(:target_comma_user_id, :text)
      add(:target_workspace_id, :text)
      add(:updated_at, :utc_datetime_usec, null: false)
    end

    execute("""
    ALTER TABLE comma_team_binding_watermarks
    ADD CONSTRAINT comma_team_binding_watermarks_op_valid CHECK (
      last_op IN ('provision', 'suspend')
    )
    """)

    alter table(:comma_task_request_grants) do
      add(:org_id, :text)
    end

    create(
      index(:comma_task_request_grants, [:org_id, :workspace_id],
        name: :comma_task_request_grants_org_workspace_idx,
        where: "org_id IS NOT NULL"
      )
    )

    create(
      index(:comma_task_request_grants, [:org_id, :grantee_user_id],
        name: :comma_task_request_grants_org_grantee_idx,
        where: "org_id IS NOT NULL"
      )
    )

    create(
      unique_index(:comma_task_request_grants, [:org_id, :workspace_id, :grantee_user_id],
        name: :comma_task_request_grants_org_ws_grantee_uidx,
        where: "org_id IS NOT NULL AND status = 'active'"
      )
    )

    alter table(:comma_task_requests) do
      add(:org_id, :text)
    end

    drop(unique_index(:comma_task_requests, [:sender_user_id, :client_request_id]))

    execute("""
    CREATE UNIQUE INDEX comma_task_requests_sender_org_client_request_uidx
    ON comma_task_requests (sender_user_id, COALESCE(org_id, ''), client_request_id)
    """)

    create(
      index(:comma_task_requests, [:org_id, :sender_user_id],
        name: :comma_task_requests_org_sender_idx,
        where: "org_id IS NOT NULL"
      )
    )
  end

  def down do
    execute("SET LOCAL lock_timeout TO '5s'")

    drop(
      index(:comma_task_requests, [:org_id, :sender_user_id],
        name: :comma_task_requests_org_sender_idx
      )
    )

    execute("DROP INDEX IF EXISTS comma_task_requests_sender_org_client_request_uidx")

    create(unique_index(:comma_task_requests, [:sender_user_id, :client_request_id]))

    alter table(:comma_task_requests) do
      remove(:org_id)
    end

    drop(
      unique_index(:comma_task_request_grants, [:org_id, :workspace_id, :grantee_user_id],
        name: :comma_task_request_grants_org_ws_grantee_uidx
      )
    )

    drop(
      index(:comma_task_request_grants, [:org_id, :grantee_user_id],
        name: :comma_task_request_grants_org_grantee_idx
      )
    )

    drop(
      index(:comma_task_request_grants, [:org_id, :workspace_id],
        name: :comma_task_request_grants_org_workspace_idx
      )
    )

    alter table(:comma_task_request_grants) do
      remove(:org_id)
    end

    drop(table(:comma_team_binding_watermarks))

    drop(
      index(:comma_workspaces, [:org_id, :bft_user_id],
        name: :comma_workspaces_team_org_bft_user_idx
      )
    )

    drop(
      unique_index(:comma_workspaces, [:org_id, :owner_user_id],
        name: :comma_workspaces_team_org_owner_uidx
      )
    )

    drop(
      unique_index(:comma_workspaces, [:salix_tenant_id],
        name: :comma_workspaces_salix_tenant_id_index
      )
    )

    create(
      unique_index(:comma_workspaces, [:salix_tenant_id],
        name: :comma_workspaces_salix_tenant_id_index,
        where: "kind = 'standard'"
      )
    )

    drop(constraint(:comma_workspaces, :comma_workspaces_kind_valid))

    execute("""
    ALTER TABLE comma_workspaces
    ADD CONSTRAINT comma_workspaces_kind_valid CHECK (
      kind IN ('standard', 'guest')
      AND (kind = 'standard' OR salix_worker_agent_id IS NULL)
    ) NOT VALID
    """)

    execute("ALTER TABLE comma_workspaces VALIDATE CONSTRAINT comma_workspaces_kind_valid")

    alter table(:comma_workspaces) do
      remove(:binding_version)
      remove(:binding_id)
      remove(:bft_user_id)
      remove(:org_salix_tenant_id)
      remove(:org_name)
      remove(:org_id)
    end
  end
end
