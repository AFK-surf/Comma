defmodule Comma.Repo.Migrations.CreateSwarmTaskRequests do
  use Ecto.Migration

  def change do
    create table(:comma_swarm_task_requests, primary_key: false) do
      add(:id, :text, primary_key: true)
      add(:requester_user_id, :text, null: false)
      add(:workspace_id, :text, null: false)
      add(:sender_group_id, :text, null: false)
      add(:source_kind, :text, null: false)
      add(:client_request_id, :text, null: false)
      add(:org_id, :uuid, null: false)
      add(:org_name, :text, null: false)
      add(:project_id, :uuid, null: false)
      add(:swarm_name, :text, null: false)
      add(:dashboard_url, :text)
      add(:salix_group_id, :text, null: false)
      add(:bft_user_id, :uuid, null: false)
      add(:membership_id, :uuid, null: false)
      add(:personal_link_version, :integer)
      add(:binding_id, :uuid)
      add(:binding_version, :integer)
      add(:title, :text, null: false)
      add(:content, :text, null: false)
      add(:status, :text, default: "pending", null: false)
      add(:task_conversation_id, :text)
      add(:task_status_version, :bigint)
      add(:dispatch_job_id, :bigint)
      add(:next_reconcile_at, :utc_datetime_usec)
      add(:report_content, :text)
      add(:reported_at, :utc_datetime_usec)
      add(:error_reason, :text)

      timestamps(type: :utc_datetime_usec)
    end

    create(unique_index(:comma_swarm_task_requests, [:workspace_id, :client_request_id]))

    create(
      unique_index(:comma_swarm_task_requests, [:task_conversation_id],
        where: "task_conversation_id IS NOT NULL"
      )
    )

    create(
      index(:comma_swarm_task_requests, [:requester_user_id, :workspace_id, :inserted_at, :id],
        name: :comma_swarm_requests_by_workspace
      )
    )

    create(
      index(:comma_swarm_task_requests, [:org_id, :bft_user_id, :inserted_at],
        name: :comma_swarm_requests_by_org
      )
    )

    create(
      index(:comma_swarm_task_requests, [:org_id, :bft_user_id],
        where: "status IN ('pending', 'queued', 'running')",
        name: :comma_swarm_requests_pending
      )
    )

    create(
      index(:comma_swarm_task_requests, [:next_reconcile_at, :id],
        where: "next_reconcile_at IS NOT NULL",
        name: :comma_swarm_requests_due
      )
    )

    create(
      constraint(:comma_swarm_task_requests, :comma_swarm_requests_source_check,
        check: """
        (source_kind = 'personal_link' AND personal_link_version IS NOT NULL
           AND binding_id IS NULL AND binding_version IS NULL)
        OR
        (source_kind = 'team_binding' AND personal_link_version IS NULL
           AND binding_id IS NOT NULL AND binding_version IS NOT NULL)
        """
      )
    )
  end
end
