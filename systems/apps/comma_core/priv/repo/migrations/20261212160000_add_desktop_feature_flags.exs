defmodule Comma.Repo.Migrations.AddDesktopFeatureFlags do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true
  @actions ~w(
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
    set_workspace_always_on_limit release_workspace_always_on_sandbox
    delete_user update_desktop_flags
  )

  def up do
    execute("SET lock_timeout TO '5s'")

    execute("""
    CREATE TABLE IF NOT EXISTS comma_desktop_feature_flags (
      id integer PRIMARY KEY CHECK (id = 1),
      proactivity_enabled boolean,
      proactivity_user_ids varchar(255)[],
      proactivity_lane_f_enabled boolean,
      proactivity_lane_tr_enabled boolean,
      proactive_image_enabled boolean,
      proactive_image_user_ids varchar(255)[],
      proactive_image_allow_tenant_pool boolean,
      proactive_demo_enabled boolean,
      proactive_demo_user_ids varchar(255)[],
      point_to_ask_enabled boolean,
      point_to_ask_user_ids varchar(255)[],
      revision integer NOT NULL DEFAULT 0 CHECK (revision >= 0),
      updated_at timestamp(6) without time zone
    )
    """)

    execute("INSERT INTO comma_desktop_feature_flags (id) VALUES (1) ON CONFLICT DO NOTHING")

    execute("""
    ALTER TABLE comma_admin_audit_events
      DROP CONSTRAINT IF EXISTS comma_admin_audit_action_valid,
      ADD CONSTRAINT comma_admin_audit_action_valid
      CHECK (action IN (#{Enum.map_join(@actions, ",", &"'#{&1}'")})) NOT VALID
    """)

    execute(
      "ALTER TABLE comma_admin_audit_events VALIDATE CONSTRAINT comma_admin_audit_action_valid"
    )

    execute("RESET lock_timeout")
  end

  def down, do: raise("Preserve desktop policy and audit events. Use a forward migration.")
end
