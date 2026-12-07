defmodule Comma.Repo.Migrations.AddWorkspaceAlwaysOnAdminAuditActions do
  use Ecto.Migration

  # Expand only: the Comma Admin always-on seat limit and always-on release
  # of a personal Workspace (`target_type: "user_workspace"`).
  # Old releases never write these actions.
  @disable_ddl_transaction true
  @disable_migration_lock true
  @constraint "comma_admin_audit_action_valid"
  @table "comma_admin_audit_events"

  @old_actions ~w(
    create_user update_user set_admin_access create_support_session bootstrap_workspace
    update_workspace_vm revoke_user_session revoke_all_user_sessions create_redeem_code
    disable_redeem_code apply_redeem_code issue_workspace_credits create_oauth_client
    rotate_oauth_client_secret disable_oauth_client enable_oauth_client retry_agent_vmm_install
    enable_agent_vmm_registration disable_agent_vmm_registration revoke_agent_vmm_registration
    drain_compute_environment revoke_compute_environment create_shell_workload
    update_workspace_agent_model update_free_router_models update_model_selection_policy
    update_guest_policy create_guest_tenant disable_mini_app enable_mini_app
    update_workspace_sandbox_limit update_workspace_signal_number change_user_email
    cmft_set_project_mode cmft_create_sandbox cmft_start_sandbox cmft_stop_sandbox
    cmft_restart_sandbox cmft_sync_sandbox cmft_delete_sandbox cmft_create_subscription_pool
    cmft_update_subscription_pool cmft_delete_subscription_pool cmft_add_subscription_account
    cmft_update_subscription_account cmft_delete_subscription_account
    cmft_assign_subscription_account cmft_refresh_subscription_account
    cmft_bind_workspace cmft_unbind_workspace cmft_set_workspace_mode
    cmft_create_workspace_connect_line grant_org_monthly_pool void_org_monthly_pool
    set_org_always_on_limit set_org_max_sandboxes release_org_always_on_sandbox
  )

  @workspace_always_on_actions ~w(
    set_workspace_always_on_limit release_workspace_always_on_sandbox
  )

  @new_actions @old_actions ++ @workspace_always_on_actions

  def up, do: swap_constraint(@new_actions)
  def down, do: swap_constraint(@old_actions)

  defp swap_constraint(actions) do
    check = "action IN (" <> Enum.map_join(actions, ",", &"'#{&1}'") <> ")"
    execute("SET lock_timeout TO '5s'")
    # One statement: an interruption never leaves the table without the check.
    execute("""
    ALTER TABLE #{@table}
      DROP CONSTRAINT IF EXISTS #{@constraint},
      ADD CONSTRAINT #{@constraint} CHECK (#{check}) NOT VALID
    """)

    execute("ALTER TABLE #{@table} VALIDATE CONSTRAINT #{@constraint}")
    execute("RESET lock_timeout")
  end
end
