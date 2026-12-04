defmodule Comma.Repo.Migrations.AllowBlockedTaskRequestGrants do
  use Ecto.Migration

  # A Team Workspace owner's block of a colleague is a grant row in status
  # `blocked`: one per (org, Workspace, colleague), kept until the owner
  # unblocks (`Comma.TaskRequests.block_colleague/4`).
  def up do
    drop(constraint(:comma_task_request_grants, :comma_task_request_grants_status_check))

    create(
      constraint(:comma_task_request_grants, :comma_task_request_grants_status_check,
        check: "status IN ('invited', 'active', 'revoked', 'blocked')"
      )
    )

    create(
      unique_index(:comma_task_request_grants, [:org_id, :workspace_id, :grantee_user_id],
        name: :comma_task_request_grants_org_ws_blocked_uidx,
        where: "org_id IS NOT NULL AND status = 'blocked'"
      )
    )
  end

  def down do
    drop(
      index(:comma_task_request_grants, [], name: :comma_task_request_grants_org_ws_blocked_uidx)
    )

    drop(constraint(:comma_task_request_grants, :comma_task_request_grants_status_check))

    create(
      constraint(:comma_task_request_grants, :comma_task_request_grants_status_check,
        check: "status IN ('invited', 'active', 'revoked')"
      )
    )
  end
end
