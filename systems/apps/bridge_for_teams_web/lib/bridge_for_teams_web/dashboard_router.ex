defmodule BridgeForTeamsWeb.DashboardRouter do
  @moduledoc """
  Router for the BridgeForTeams dashboard (port 4101). The `:browser`
  pipeline runs the standard plugs plus `fetch_current_user` (resolves the
  signed session cookie into `:current_user`). Dashboard pages are the React
  app served by `Dashboard.SPAController` behind `:require_authenticated`, and
  read and write through the `/dashboard/api/v1` JSON API. Anonymous users are
  redirected to `/login`, which drives the existing OIDC flow via
  `BridgeForTeamsWeb.Dashboard.AuthController`.

  ## Adding a route

  Add a page as a `get` to `SPAController` in the authenticated scope and its
  data as JSON API routes, or a `get/post` to a controller in the `:browser`
  scope for non-page actions.
  """
  use BridgeForTeamsWeb.Dashboard, :router

  def telemetry_route(conn) do
    case Phoenix.Router.route_info(__MODULE__, conn.method, conn.path_info, conn.host) do
      %{route: route} -> route
      _ -> "unmatched"
    end
  end

  import Plug.Conn

  alias BridgeForTeams.Auth
  alias BridgeForTeams.Auth.Sessions
  alias BridgeForTeams.CLI.Login, as: CLILogin
  alias BridgeForTeams.Orgs
  alias BridgeForTeamsWeb.CLISessionAuth
  alias BridgeForTeamsWeb.JSON

  import BridgeForTeamsWeb.Dashboard.Auth, only: [fetch_current_user: 2, require_authenticated: 2]

  pipeline :dashboard_api do
    plug(BridgeForTeamsWeb.OfacGeo)
    plug(:put_runtime_auth_no_store)
    plug(:accepts, ["json"])
  end

  pipeline :dashboard_download_api do
    plug(:accepts, ["json", "csv"])
  end

  # A request without an `Authorization` header uses the browser session
  # cookie and CSRF protection. A request with one is a BFT CLI session and
  # never falls back to the cookie. The scopes below add
  # `:dashboard_api_cli_org_grant` or `:dashboard_api_browser_only`.
  pipeline :dashboard_api_session do
    plug(:authenticate_dashboard_api)
    plug(:authorize_sso_session_api_org)
  end

  pipeline :dashboard_api_browser_only do
    plug(:reject_cli_session)
  end

  pipeline :dashboard_api_cli_org_grant do
    plug(:authorize_cli_session_org_grant)
  end

  pipeline :provisioner_api do
    plug(:accepts, ["json"])
    plug(:authenticate_provisioner_api_key)
  end

  pipeline :cli_api do
    plug(:put_runtime_auth_no_store)
    plug(:accepts, ["json"])
    plug(:authenticate_cli_session)
  end

  pipeline :dashboard_locale do
    plug(BridgeForTeamsWeb.Dashboard.Locale)
  end

  pipeline :cli_auth_api do
    plug(BridgeForTeamsWeb.OfacGeo)
    plug(:accepts, ["json"])
  end

  pipeline :browser do
    plug(BridgeForTeamsWeb.OfacGeo)
    plug(:accepts, ["html"])
    plug(:fetch_session)
    plug(:fetch_flash)
    plug(:put_root_layout, html: {BridgeForTeamsWeb.Dashboard.Layouts, :root})
    plug(:protect_from_forgery)
    plug(:put_secure_browser_headers)
    plug(:fetch_current_user)
    plug(BridgeForTeamsWeb.Dashboard.Locale)
  end

  pipeline :browser_json do
    plug(:accepts, ["json"])
    plug(:fetch_session)
    plug(:put_secure_browser_headers)
  end

  # The remote MCP server (Streamable HTTP, JSON-RPC 2.0) for BFT CLI Bearer
  # sessions. It authenticates itself and sends each tool call back through
  # this router (`BridgeForTeamsWeb.MCP.Server`).
  scope "/", BridgeForTeamsWeb.MCP do
    post("/mcp", Server, :post)
    get("/mcp", Server, :get)
  end

  scope "/", BridgeForTeamsWeb do
    get("/live", HealthController, :live)
    get("/ready", HealthController, :ready)
    get("/health", HealthController, :ready)
  end

  # Public auth actions (login form + OIDC start/callback/logout).
  scope "/", BridgeForTeamsWeb.Dashboard do
    pipe_through(:browser)

    # Locale switcher (writes the session cookie, then redirects back).
    get("/locale/:locale", LocaleController, :update)

    get("/login", AuthController, :login, private: %{ofac_geo: :html})
    get("/signup", AuthController, :signup, private: %{ofac_geo: :html})
    post("/signup", AuthController, :create_from_invite, private: %{ofac_geo: :html})
    get("/signup/teams", AuthController, :teams_signup, private: %{ofac_geo: :html})
    post("/signup/teams", AuthController, :buy_teams, private: %{ofac_geo: :html})
    get("/signup/payment", AuthController, :teams_payment)
    post("/auth/start", AuthController, :start, private: %{ofac_geo: :html})
    get("/auth/callback", AuthController, :callback, private: %{ofac_geo: :html})
    get("/auth/recovery", AuthController, :recover, private: %{ofac_geo: :html})

    # Email magic-link fallback for orgs without an SSO connection.
    get("/auth/email", AuthController, :email_login, private: %{ofac_geo: :html})
    post("/auth/email/send", AuthController, :send_login_link, private: %{ofac_geo: :html})
    get("/auth/email/verify", AuthController, :verify_login_link, private: %{ofac_geo: :html})

    delete("/logout", AuthController, :logout)

    # Dev/e2e-only login bypass (404 unless :dev_login flag is set; never prod).
    get("/dev/login", AuthController, :dev_login)
  end

  scope "/", BridgeForTeamsWeb.Dashboard do
    pipe_through(:browser_json)

    get("/signup/payment/status", AuthController, :teams_payment_status)
  end

  # Public product bootstrap endpoints that do not require an authenticated CLI
  # or dashboard session.
  scope "/v1", BridgeForTeamsWeb do
    get("/cli/install.sh", BFTCLIInstallController, :show)
    get("/cli/release", BFTCLIInstallController, :release)
    get("/orgs/:org_id/runners/install.sh", MacMiniInstallController, :show)
    post("/billing/m2square/webhook", M2squareWebhookController, :webhook)
  end

  # The signed-in user, for a browser or a BFT CLI session.
  scope "/dashboard/api/v1", BridgeForTeamsWeb do
    pipe_through([:dashboard_api, :dashboard_api_session, :dashboard_locale])

    get("/session", DashboardAPIController, :session)
  end

  # Browser-only user actions: a BFT CLI session gets 403.
  scope "/dashboard/api/v1", BridgeForTeamsWeb do
    pipe_through([
      :dashboard_api,
      :dashboard_api_session,
      :dashboard_api_browser_only,
      :dashboard_locale
    ])

    delete(
      "/orgs/:org/settings/cli-sessions/:id",
      DashboardAPIController,
      :revoke_settings_cli_session
    )

    # The signed-in user's personal Comma links (`BridgeForTeams.PersonalBridge`).
    post("/personal-links/describe", DashboardAPIController, :describe_personal_link)
    post("/orgs/:org/personal-link/approve", DashboardAPIController, :approve_personal_link)

    # The Data policy page's recent inbound blocks: metadata of refused
    # Feishu and Lark events, for an org owner or admin in a browser only.
    get(
      "/orgs/:org/data-policy/:project_id/recent-blocks",
      DashboardAPIController,
      :data_policy_recent_blocks
    )

    get(
      "/orgs/:org/data-policy/:project_id/pending-requests",
      DashboardAPIController,
      :data_policy_pending_requests
    )

    get("/cli/device-login/:user_code", DashboardAPIController, :cli_login)

    post("/cli/device-login/:user_code/approve", DashboardAPIController, :approve_cli_login,
      private: %{ofac_geo: :json}
    )

    post("/cli/device-login/:user_code/deny", DashboardAPIController, :deny_cli_login)

    # The first-run onboarding wizard; it belongs to the user, not to an org.
    get("/onboarding", DashboardAPIController, :onboarding_wizard)
    get("/onboarding/integrations", DashboardAPIController, :onboarding_wizard_integrations)
    put("/onboarding/capabilities", DashboardAPIController, :save_onboarding_capabilities)
    post("/onboarding/profile", DashboardAPIController, :save_onboarding_profile)
    post("/onboarding/connect", DashboardAPIController, :connect_onboarding_toolkit)
    post("/onboarding/complete", DashboardAPIController, :complete_onboarding)
    post("/onboarding/skip", DashboardAPIController, :skip_onboarding)
  end

  # Org-scoped API: a BFT CLI session reaches only orgs granted to it.
  scope "/dashboard/api/v1", BridgeForTeamsWeb.Dashboard do
    pipe_through([
      :dashboard_download_api,
      :dashboard_api_session,
      :dashboard_api_cli_org_grant,
      :dashboard_locale
    ])

    get("/orgs/:org/billing/usage-audit/export", BillingUsageAuditController, :export)
  end

  # JSON API for the React dashboard; same browser session and locale as the
  # pages. Every route here is org-scoped: a BFT CLI session reaches only orgs
  # granted to it.
  scope "/dashboard/api/v1", BridgeForTeamsWeb do
    pipe_through([
      :dashboard_api,
      :dashboard_api_session,
      :dashboard_api_cli_org_grant,
      :dashboard_locale
    ])

    post(
      "/orgs/:org/projects/:project/compute-nodes/agent-vmm/install-commands",
      ProjectComputeController,
      :agent_vmm_install_command
    )

    post(
      "/orgs/:org/projects/:project/compute-nodes/agent-vmm/registrations/:registration_id/recovery/challenge",
      ProjectComputeController,
      :agent_vmm_recovery_challenge
    )

    post(
      "/orgs/:org/projects/:project/compute-nodes/agent-vmm/registrations/:registration_id/recovery",
      ProjectComputeController,
      :agent_vmm_replace_credential
    )

    get("/orgs/:org/context", DashboardAPIController, :context)
    get("/orgs/:org/overview", DashboardAPIController, :overview)
    get("/orgs/:org/sandboxes/always-on", DashboardAlwaysOnController, :index)

    post(
      "/orgs/:org/sandboxes/always-on/:workload_id/release",
      DashboardAlwaysOnController,
      :release_workload
    )

    get("/orgs/:org/schedules", DashboardAPIController, :org_schedules)
    get("/orgs/:org/group-coverage/chats", DashboardAPIController, :group_coverage_chats)
    get("/orgs/:org/usage", DashboardAPIController, :org_usage)
    post("/orgs/:org/group-coverage/refresh", DashboardAPIController, :group_coverage_refresh)
    # The first-run checklist on the Overview.
    get("/orgs/:org/onboarding", DashboardAPIController, :onboarding)
    get("/orgs/:org/onboarding/team", DashboardAPIController, :team_onboarding)

    post(
      "/orgs/:org/onboarding/team/ensure-swarm",
      DashboardAPIController,
      :ensure_team_onboarding_swarm
    )

    post("/orgs/:org/onboarding/dismiss", DashboardAPIController, :dismiss_onboarding)

    post(
      "/orgs/:org/onboarding/remind-admins",
      DashboardAPIController,
      :remind_onboarding_admins
    )

    get("/orgs/:org/health", DashboardAPIController, :health)
    get("/orgs/:org/audit", DashboardAPIController, :audit)
    get("/orgs/:org/projects", DashboardAPIController, :projects)
    post("/orgs/:org/projects", DashboardAPIController, :create_project)

    post(
      "/orgs/:org/projects/:id/slack-onboarding-report",
      DashboardSlackOnboardingReportController,
      :trigger
    )

    get(
      "/orgs/:org/project-creation-requests",
      DashboardAPIController,
      :project_creation_requests
    )

    post(
      "/orgs/:org/project-creation-requests",
      DashboardAPIController,
      :create_project_creation_request
    )

    get(
      "/orgs/:org/project-creation-requests/:id",
      DashboardAPIController,
      :project_creation_request
    )

    post(
      "/orgs/:org/project-creation-requests/:id/cancel",
      DashboardAPIController,
      :cancel_project_creation_request
    )

    post(
      "/orgs/:org/project-creation-requests/:id/approve",
      DashboardAPIController,
      :approve_project_creation_request
    )

    post(
      "/orgs/:org/project-creation-requests/:id/reject",
      DashboardAPIController,
      :reject_project_creation_request
    )

    post("/orgs/:org/departments", DashboardAPIController, :create_department)
    patch("/orgs/:org/departments/:department_id", DashboardAPIController, :update_department)
    delete("/orgs/:org/departments/:department_id", DashboardAPIController, :delete_department)
    get("/orgs/:org/projects/:id/overview", DashboardAPIController, :project_overview)

    # One Agent Swarm's React pages: Agents (with the agent detail rail),
    # Devices (with Compute environments), Plugins (with one plugin's
    # connections), Skills, Tasks (with its Scheduled view), Connections
    # (messaging channels and accounts), the Overview's Websites panel, and
    # Settings with Access.
    scope "/orgs/:org/projects/:id" do
      # The swarm's still.fail link: how it stands, its usage, connecting it,
      # and whether a connected Monoid workspace takes over as its Router.
      get("/usage", DashboardAPIController, :project_usage)
      get("/stillfail", DashboardAPIController, :project_stillfail)
      post("/stillfail/line", DashboardAPIController, :connect_project_stillfail)
      post("/stillfail/attach", DashboardAPIController, :attach_project_stillfail)
      post("/stillfail/reuse", DashboardAPIController, :reuse_project_stillfail)
      put("/stillfail/takeover", DashboardAPIController, :set_project_stillfail_takeover)
      delete("/stillfail/stations", DashboardAPIController, :disconnect_project_stillfail)

      delete(
        "/stillfail/stations/:device_id/pending",
        DashboardAPIController,
        :cancel_pending_project_stillfail_station
      )

      delete(
        "/stillfail/stations/:device_id",
        DashboardAPIController,
        :disconnect_project_stillfail_station
      )

      get("/agents", DashboardAPIController, :project_agents)
      post("/agents", DashboardAPIController, :create_project_agent)
      get("/agents/targets", DashboardAPIController, :project_agent_targets)
      get("/agents/:agent_id", DashboardAPIController, :project_agent)
      patch("/agents/:agent_id", DashboardAPIController, :configure_project_agent)
      get("/agents/:agent_id/config", DashboardAPIController, :project_agent_config)
      put("/agents/:agent_id/runtime", DashboardAPIController, :rebind_project_agent)
      post("/agents/:agent_id/archive", DashboardAPIController, :archive_project_agent)

      post(
        "/agents/:agent_id/router-session",
        DashboardAPIController,
        :switch_project_agent_session
      )

      get("/devices", DashboardAPIController, :project_devices)
      get("/devices/runners", DashboardAPIController, :project_device_runners)
      put("/devices/cloud-vm/runner", DashboardAPIController, :set_project_cloud_vm_runner)
      delete("/devices/cloud-vm/runner", DashboardAPIController, :remove_project_cloud_vm_runner)
      post("/devices/hardware", DashboardAPIController, :provision_project_hardware_device)
      post("/devices/station", DashboardAPIController, :create_project_station_install)
      post("/devices/refresh", DashboardAPIController, :refresh_project_devices)
      post("/devices/:device_id/disconnect", DashboardAPIController, :disconnect_project_device)

      put(
        "/devices/:device_id/operations",
        DashboardAPIController,
        :set_project_device_operations
      )

      delete("/devices/:device_id", DashboardAPIController, :delete_project_device)

      post(
        "/compute/:environment_id/shell",
        DashboardAPIController,
        :create_project_shell_workload
      )

      post("/compute/:environment_id/drain", DashboardAPIController, :drain_project_environment)
      post("/compute/:environment_id/revoke", DashboardAPIController, :revoke_project_environment)
      get("/plugins", DashboardAPIController, :project_plugins)
      post("/plugins", DashboardAPIController, :create_project_plugin)
      get("/plugins/:plugin_id", DashboardAPIController, :project_plugin)
      put("/plugins/:plugin_id", DashboardAPIController, :update_project_plugin)

      put(
        "/plugins/:plugin_id/enablement",
        DashboardAPIController,
        :set_project_plugin_enablement
      )

      post(
        "/plugins/:plugin_id/connections/:connection_id/connect",
        DashboardAPIController,
        :connect_project_plugin
      )

      post(
        "/plugins/:plugin_id/connections/:connection_id/disconnect",
        DashboardAPIController,
        :disconnect_project_plugin
      )

      get("/connections", DashboardAPIController, :project_connections)
      get("/connections/slack/manifest", DashboardAPIController, :project_slack_manifest)
      post("/connections/feishu", DashboardAPIController, :create_project_feishu_connect)
      post("/connections/feishu/checks", DashboardAPIController, :run_project_feishu_checks)
      post("/connections/qq", DashboardAPIController, :create_project_qq_connect)
      post("/connections/telegram", DashboardAPIController, :create_project_telegram_connect)
      post("/connections/wecom", DashboardAPIController, :create_project_wecom_connect)

      put(
        "/connections/telegram/:connect_id/chats",
        DashboardAPIController,
        :update_project_telegram_chats
      )

      post("/connections/lark", DashboardAPIController, :create_project_lark_connect)

      post(
        "/connections/feishu/registration",
        DashboardAPIController,
        :begin_project_feishu_registration
      )

      post(
        "/connections/feishu/registration/poll",
        DashboardAPIController,
        :poll_project_feishu_registration
      )

      post(
        "/connections/lark/registration",
        DashboardAPIController,
        :begin_project_lark_registration
      )

      post(
        "/connections/lark/registration/poll",
        DashboardAPIController,
        :poll_project_lark_registration
      )

      post(
        "/connections/lark/:connect_id/checks",
        DashboardAPIController,
        :run_project_lark_checks
      )

      put(
        "/connections/qq/:connect_id/menu",
        DashboardAPIController,
        :update_project_qq_command_menu
      )

      post("/connections/slack", DashboardAPIController, :create_project_slack_connect)

      post(
        "/connections/slack/from-config-token",
        DashboardAPIController,
        :create_project_slack_connect_from_config_token
      )

      post(
        "/connections/slack/:connect_id/checks",
        DashboardAPIController,
        :run_project_slack_checks
      )

      post(
        "/connections/slack/:connect_id/bot-checks",
        DashboardAPIController,
        :run_project_slack_bot_checks
      )

      get(
        "/connections/slack/:connect_id/public-channels",
        DashboardAPIController,
        :list_project_slack_public_channels
      )

      post(
        "/connections/slack/:connect_id/join-channels",
        DashboardAPIController,
        :join_project_slack_channels
      )

      put(
        "/connections/slack/:connect_id/auto-join",
        DashboardAPIController,
        :update_project_slack_auto_join
      )

      # Whose people a Slack, Feishu or Lark connect's people are, and the
      # people granted by name on an external one.
      put(
        "/connections/:provider/:connect_id/member-scope",
        DashboardAPIController,
        :update_project_connect_member_scope
      )

      put(
        "/connections/:provider/:connect_id/audience-exemptions",
        DashboardAPIController,
        :update_project_connect_audience_exemptions
      )

      post(
        "/connections/:provider/:connect_id/member-grants",
        DashboardAPIController,
        :grant_project_connect_member
      )

      delete(
        "/connections/:provider/:connect_id/member-grants/:subject",
        DashboardAPIController,
        :revoke_project_connect_member
      )

      get(
        "/connections/:provider/:connect_id/people",
        DashboardAPIController,
        :project_connect_people
      )

      put(
        "/connections/im/:connect_id/enablement",
        DashboardAPIController,
        :set_project_im_connect_enablement
      )

      delete("/connections/im/:connect_id", DashboardAPIController, :delete_project_im_connect)
      post("/connections/signal/claims", DashboardAPIController, :create_project_signal_claim)

      delete(
        "/connections/signal/bindings/:binding_id",
        DashboardAPIController,
        :remove_project_signal_binding
      )

      put("/connections/tailnet", DashboardAPIController, :connect_project_tailnet)
      delete("/connections/tailnet", DashboardAPIController, :disconnect_project_tailnet)
      post("/connections/accounts", DashboardAPIController, :connect_project_account)

      put(
        "/connections/accounts/:binding_id/enablement",
        DashboardAPIController,
        :set_project_account_enablement
      )

      delete(
        "/connections/accounts/:binding_id",
        DashboardAPIController,
        :delete_project_account
      )

      post(
        "/connections/composio/:toolkit/connect",
        DashboardAPIController,
        :connect_project_composio
      )

      delete(
        "/connections/composio/:account_id",
        DashboardAPIController,
        :delete_project_composio
      )

      get("/skills", DashboardAPIController, :project_skills)
      post("/skills", DashboardAPIController, :create_project_skill)
      post("/skills/upload", DashboardAPIController, :upload_project_skill)
      get("/skills/:skill_id", DashboardAPIController, :project_skill)
      put("/skills/:skill_id", DashboardAPIController, :update_project_skill)
      delete("/skills/:skill_id", DashboardAPIController, :delete_project_skill)
      get("/websites", DashboardAPIController, :project_websites)
      get("/tasks", DashboardAPIController, :project_tasks)
      post("/tasks", DashboardAPIController, :create_project_task)
      get("/tasks/targets", DashboardAPIController, :project_task_targets)
      # Task detail: the thread (polled with `after`, paged with `before`),
      # steering, review acceptance and the task's own schedule.
      get("/tasks/:task_id", DashboardAPIController, :project_task)
      get("/tasks/:task_id/keepalive", DashboardAlwaysOnController, :task)
      put("/tasks/:task_id/keepalive", DashboardAlwaysOnController, :put_task)
      delete("/tasks/:task_id/keepalive", DashboardAlwaysOnController, :release_task)
      get("/tasks/:task_id/messages", DashboardAPIController, :project_task_messages)
      post("/tasks/:task_id/messages", DashboardAPIController, :send_project_task_message)
      post("/tasks/:task_id/review", DashboardAPIController, :accept_project_task_review)
      put("/tasks/:task_id/schedule", DashboardAPIController, :put_project_task_schedule)
      delete("/tasks/:task_id/schedule", DashboardAPIController, :delete_project_task_schedule)

      get(
        "/tasks/:task_id/schedule/preview",
        DashboardAPIController,
        :preview_project_task_schedule
      )

      get("/schedules", DashboardAPIController, :project_schedules)
      get("/schedules/preview", DashboardAPIController, :preview_project_schedule)
      put("/schedules/:schedule_id", DashboardAPIController, :update_project_schedule)
      delete("/schedules/:schedule_id", DashboardAPIController, :delete_project_schedule)
      post("/schedules/:schedule_id/pause", DashboardAPIController, :pause_project_schedule)
      post("/schedules/:schedule_id/resume", DashboardAPIController, :resume_project_schedule)
      put("/loops/:loop_id", DashboardAPIController, :update_project_loop)
      post("/loops/:loop_id/pause", DashboardAPIController, :pause_project_loop)
      post("/loops/:loop_id/resume", DashboardAPIController, :resume_project_loop)
      post("/loops/:loop_id/end", DashboardAPIController, :end_project_loop)

      post(
        "/loops/presets/:preset_key/restore",
        DashboardAPIController,
        :restore_project_loop_preset
      )

      get("/settings", DashboardAPIController, :project_settings)
      patch("/settings", DashboardAPIController, :update_project_settings)
      put("/settings/department", DashboardAPIController, :put_project_department)
      put("/settings/search-grants", DashboardAPIController, :put_project_search_grants)
      put("/settings/task-model", DashboardAPIController, :put_project_task_model)
      delete("/settings/task-model", DashboardAPIController, :delete_project_task_model)
      put("/settings/task-place", DashboardAPIController, :put_project_task_place)
      post("/archive", DashboardAPIController, :archive_project)
      get("/access", DashboardAPIController, :project_access)
      post("/access", DashboardAPIController, :grant_project_access)
      patch("/access/:user_id", DashboardAPIController, :update_project_access)
      delete("/access/:user_id", DashboardAPIController, :remove_project_access)
    end

    get("/orgs/:org/plugins", DashboardAPIController, :plugins)
    post("/orgs/:org/plugins", DashboardAPIController, :create_plugin)
    put("/orgs/:org/plugins/:plugin_id", DashboardAPIController, :update_plugin)

    # Meetings and Data policy: owner/admin pages of one Agent Swarm.
    get("/orgs/:org/daily-brief", DashboardAPIController, :daily_brief)
    get("/orgs/:org/daily-brief/channels", DashboardAPIController, :daily_brief_channels)
    put("/orgs/:org/daily-brief/settings", DashboardAPIController, :save_daily_brief)
    post("/orgs/:org/daily-brief/members/sync", DashboardAPIController, :sync_daily_brief_members)

    put(
      "/orgs/:org/daily-brief/members/:member",
      DashboardAPIController,
      :update_daily_brief_member
    )

    post(
      "/orgs/:org/daily-brief/members/:member/send",
      DashboardAPIController,
      :request_daily_brief
    )

    get("/orgs/:org/meetings/:project_id", DashboardAPIController, :meetings)
    put("/orgs/:org/meetings/:project_id/settings", DashboardAPIController, :save_meetings)

    post(
      "/orgs/:org/meetings/:project_id/calendars/subscribe",
      DashboardAPIController,
      :subscribe_meeting_calendar
    )

    get("/orgs/:org/meetings/:project_id/:read", DashboardAPIController, :meetings_read)
    get("/orgs/:org/data-policy/:project_id", DashboardAPIController, :data_policy)
    patch("/orgs/:org/data-policy/:project_id", DashboardAPIController, :update_data_policy)

    get(
      "/orgs/:org/data-policy/:project_id/connects/:connect_id/people",
      DashboardAPIController,
      :data_policy_people
    )

    get(
      "/orgs/:org/data-policy/:project_id/connects/:connect_id/departments",
      DashboardAPIController,
      :data_policy_departments
    )

    # Cross-Swarm asks to one Swarm: its leads and org owners only; anyone else
    # gets project_not_found.
    scope "/orgs/:org/projects/:project/cross-swarm-asks" do
      get("/settings", DashboardAPIController, :cross_swarm_ask_settings)
      patch("/settings", DashboardAPIController, :update_cross_swarm_ask_settings)
      get("/", DashboardAPIController, :cross_swarm_asks)
      get("/:id", DashboardAPIController, :cross_swarm_ask)
      post("/:id/approve", DashboardAPIController, :approve_cross_swarm_ask)
      post("/:id/reject", DashboardAPIController, :reject_cross_swarm_ask)
    end

    # Offline Dreaming schedule: org owners only; anyone else gets the non-member 404.
    get("/orgs/:org/dreaming", DashboardAPIController, :dreaming)
    put("/orgs/:org/dreaming", DashboardAPIController, :update_dreaming)
    post("/orgs/:org/dreaming/runs", DashboardAPIController, :trigger_dreaming)

    # Dreaming Skill proposals: org owners only; anyone else gets the non-member 404.
    scope "/orgs/:org/dreaming-skills" do
      get("/", DashboardAPIController, :dreaming_skills)
      post("/", DashboardAPIController, :create_dreaming_skill)
      get("/:id", DashboardAPIController, :dreaming_skill)
      post("/:id/approve", DashboardAPIController, :approve_dreaming_skill)
      post("/:id/reject", DashboardAPIController, :reject_dreaming_skill)
      post("/:id/revoke", DashboardAPIController, :revoke_dreaming_skill)
    end

    # Feishu / Lark triage: owner/admin pages for one router Agent (`agent` param).
    scope "/orgs/:org/lark-triage" do
      get("/", DashboardAPIController, :lark_triage)
      get("/chats", DashboardAPIController, :lark_triage_chats)
      put("/sources/:connect_id", DashboardAPIController, :set_lark_triage_source)
      post("/sources/:connect_id/chats", DashboardAPIController, :add_lark_triage_chats)

      put(
        "/sources/:connect_id/chats/:chat_id",
        DashboardAPIController,
        :set_lark_triage_chat
      )

      get("/activity", DashboardAPIController, :lark_triage_activity)
      post("/reveal", DashboardAPIController, :reveal_lark_triage_text)
    end

    # Triage knowledge: owner/admin page for one router Agent (`agent` param).
    scope "/orgs/:org/triage" do
      get("/knowledge", DashboardAPIController, :triage_knowledge)
    end

    get("/orgs/:org/members", DashboardAPIController, :members)
    post("/orgs/:org/members", DashboardAPIController, :invite_member)
    patch("/orgs/:org/members/:user_id", DashboardAPIController, :update_member)
    delete("/orgs/:org/members/:user_id", DashboardAPIController, :remove_member)

    put(
      "/orgs/:org/members/:user_id/comma-binding",
      DashboardAPIController,
      :bind_member_comma
    )

    delete(
      "/orgs/:org/members/:user_id/comma-binding",
      DashboardAPIController,
      :unbind_member_comma
    )

    post(
      "/orgs/:org/members/:user_id/comma-binding/invite/resend",
      DashboardAPIController,
      :resend_member_comma_invite
    )

    delete(
      "/orgs/:org/members/:user_id/comma-binding/invite",
      DashboardAPIController,
      :revoke_member_comma_invite
    )

    patch(
      "/orgs/:org/members/:user_id/credit-cap",
      DashboardAPIController,
      :update_member_credit_cap
    )

    get("/orgs/:org/runners", DashboardAPIController, :runners)
    get("/orgs/:org/runners/onboarding", DashboardAPIController, :runner_onboarding)

    post(
      "/orgs/:org/runners/install-commands",
      DashboardAPIController,
      :create_runner_install_command
    )

    delete("/orgs/:org/runners/keys/:id", DashboardAPIController, :revoke_runner_key)
    post("/orgs/:org/runners/keys/:id/rotate", DashboardAPIController, :rotate_runner_key)
    delete("/orgs/:org/runners/:id", DashboardAPIController, :remove_runner)

    get("/orgs/:org/settings/general", DashboardAPIController, :settings_general)
    patch("/orgs/:org/settings/general", DashboardAPIController, :update_settings_general)
    get("/orgs/:org/billing/overview", DashboardAPIController, :org_billing_overview)

    post("/orgs/:org/billing/seats/checkout", DashboardAPIController, :org_seat_checkout,
      private: %{ofac_geo: :json}
    )

    patch("/orgs/:org/billing/seats", DashboardAPIController, :org_seat_change,
      private: %{ofac_geo: :json}
    )

    post("/orgs/:org/billing/topup-checkout", DashboardAPIController, :org_topup_checkout,
      private: %{ofac_geo: :json}
    )

    post("/orgs/:org/billing/setup-checkout", DashboardAPIController, :org_billing_setup_checkout,
      private: %{ofac_geo: :json}
    )

    post("/orgs/:org/billing/setup-intent", DashboardAPIController, :org_billing_setup_intent,
      private: %{ofac_geo: :json}
    )

    patch("/orgs/:org/billing/auto-topup", DashboardAPIController, :org_billing_auto_topup)

    post("/orgs/:org/settings/billing/portal", DashboardAPIController, :teams_billing_portal)

    get("/orgs/:org/billing/controls", Dashboard.BillingControlsController, :show)
    patch("/orgs/:org/billing/controls", Dashboard.BillingControlsController, :update)

    get(
      "/orgs/:org/billing/usage-audit",
      Dashboard.BillingUsageAuditController,
      :index
    )

    post("/orgs/:org/settings/billing/renew", DashboardAPIController, :teams_billing_renew,
      private: %{ofac_geo: :json}
    )

    get("/orgs/:org/settings/models", DashboardAPIController, :settings_models)
    put("/orgs/:org/settings/models", DashboardAPIController, :update_settings_models)

    scope "/orgs/:org/settings/models" do
      get("/accounts", DashboardAPIController, :model_accounts)
      post("/accounts", DashboardAPIController, :create_model_account)
      post("/accounts/oauth", DashboardAPIController, :begin_model_account_oauth)

      post(
        "/accounts/oauth/:attempt_id/complete",
        DashboardAPIController,
        :complete_model_account_oauth
      )

      patch("/accounts/:id", DashboardAPIController, :update_model_account)
      delete("/accounts/:id", DashboardAPIController, :delete_model_account)
      post("/accounts/:id/quota", DashboardAPIController, :refresh_model_account_quota)
      post("/accounts/:id/reset", DashboardAPIController, :reset_model_account_quota)
      get("/accounts/:id/usage", DashboardAPIController, :model_account_usage)
    end

    get("/orgs/:org/settings/task-handoff", DashboardAPIController, :settings_task_handoff)

    put(
      "/orgs/:org/settings/task-handoff",
      DashboardAPIController,
      :update_settings_task_handoff
    )

    get(
      "/orgs/:org/settings/swarm-governance",
      DashboardAPIController,
      :settings_swarm_governance
    )

    put(
      "/orgs/:org/settings/swarm-governance",
      DashboardAPIController,
      :update_settings_swarm_governance
    )

    get(
      "/orgs/:org/settings/member-im-policy",
      DashboardAPIController,
      :settings_member_im_policy
    )

    put(
      "/orgs/:org/settings/member-im-policy",
      DashboardAPIController,
      :update_settings_member_im_policy
    )

    get(
      "/orgs/:org/settings/member-im-policy/health",
      DashboardAPIController,
      :settings_member_im_policy_health
    )

    get("/orgs/:org/settings/cxo-global-read", DashboardAPIController, :settings_cxo_global_read)

    put(
      "/orgs/:org/settings/cxo-global-read",
      DashboardAPIController,
      :update_settings_cxo_global_read
    )

    get("/orgs/:org/settings/sso", DashboardAPIController, :settings_sso)
    put("/orgs/:org/settings/sso", DashboardAPIController, :update_settings_sso)
    post("/orgs/:org/settings/sso/checks", DashboardAPIController, :run_settings_sso_checks)
    get("/orgs/:org/settings/integrations", DashboardAPIController, :settings_integrations)

    put(
      "/orgs/:org/settings/integrations/oauth/:provider",
      DashboardAPIController,
      :save_settings_oauth_app
    )

    delete(
      "/orgs/:org/settings/integrations/oauth/:provider",
      DashboardAPIController,
      :delete_settings_oauth_app
    )

    put(
      "/orgs/:org/settings/integrations/composio",
      DashboardAPIController,
      :save_settings_composio
    )

    delete(
      "/orgs/:org/settings/integrations/composio",
      DashboardAPIController,
      :delete_settings_composio
    )

    put("/orgs/:org/settings/integrations/signal", DashboardAPIController, :save_settings_signal)

    post(
      "/orgs/:org/settings/integrations/feishu/apps",
      DashboardAPIController,
      :create_settings_feishu_app
    )

    put(
      "/orgs/:org/settings/integrations/feishu/apps/:id",
      DashboardAPIController,
      :update_settings_feishu_app
    )

    delete(
      "/orgs/:org/settings/integrations/feishu/apps/:id",
      DashboardAPIController,
      :delete_settings_feishu_app
    )
  end

  scope "/dashboard", BridgeForTeamsWeb do
    pipe_through([:dashboard_api, :dashboard_api_session, :dashboard_api_browser_only])

    post(
      "/orgs/:org/projects/:project/runtime-auth",
      ProjectDeviceController,
      :private_runtime_auth
    )

    get(
      "/orgs/:org/projects/:project/devices/:device_id/runtimes/:runtime_id/managed-auth",
      ProjectComputeController,
      :managed_auth
    )

    put(
      "/orgs/:org/projects/:project/devices/:device_id/runtimes/:runtime_id/managed-auth",
      ProjectComputeController,
      :managed_auth
    )

    delete(
      "/orgs/:org/projects/:project/devices/:device_id/runtimes/:runtime_id/managed-auth",
      ProjectComputeController,
      :managed_auth
    )

    get("/cli/sessions", CLIAuthController, :sessions)
    delete("/cli/sessions/:session_id", CLIAuthController, :revoke_session)
  end

  scope "/v1", BridgeForTeamsWeb do
    pipe_through(:cli_api)

    get("/orgs/:org/projects/:project/agents", ProjectAgentController, :index)
    post("/orgs/:org/projects/:project/agents", ProjectAgentController, :create)

    patch(
      "/orgs/:org/projects/:project/agents/:agent/runtime",
      ProjectAgentController,
      :rebind_runtime
    )

    patch("/orgs/:org/projects/:project/agents/:agent", ProjectAgentController, :update)

    get("/orgs/:org/projects/:project/devices", ProjectDeviceController, :index)

    post(
      "/orgs/:org/projects/:project/compute-nodes/agent-vmm/install-commands",
      ProjectComputeController,
      :agent_vmm_install_command
    )

    get("/orgs/:org/projects/:project/compute", ProjectComputeController, :index)

    post(
      "/orgs/:org/projects/:project/compute-nodes/agent-vmm/registrations",
      ProjectComputeController,
      :request_agent_vmm_install
    )

    get(
      "/orgs/:org/projects/:project/compute-nodes/agent-vmm/registrations/:registration_id",
      ProjectComputeController,
      :get_agent_vmm_install
    )

    post(
      "/orgs/:org/projects/:project/compute-nodes/agent-vmm/registrations/:registration_id/retry",
      ProjectComputeController,
      :retry_agent_vmm_install
    )

    post(
      "/orgs/:org/projects/:project/compute-nodes/agent-vmm/registrations/:registration_id/revoke",
      ProjectComputeController,
      :revoke_agent_vmm_install
    )

    post(
      "/orgs/:org/projects/:project/compute-nodes/agent-vmm/registrations/:registration_id/enable",
      ProjectComputeController,
      :enable_agent_vmm_install
    )

    post(
      "/orgs/:org/projects/:project/compute-nodes/agent-vmm/registrations/:registration_id/disable",
      ProjectComputeController,
      :disable_agent_vmm_install
    )

    post(
      "/orgs/:org/projects/:project/compute-nodes/agent-vmm/registrations/:registration_id/recovery/challenge",
      ProjectComputeController,
      :agent_vmm_recovery_challenge
    )

    post(
      "/orgs/:org/projects/:project/compute-nodes/agent-vmm/registrations/:registration_id/recovery",
      ProjectComputeController,
      :agent_vmm_replace_credential
    )

    post("/orgs/:org/compute/pools", OrgComputeController, :create_pool)
    put("/orgs/:org/compute/pools/:pool_id", OrgComputeController, :update_pool)
    post("/orgs/:org/compute/providers", OrgComputeController, :configure_default_provider)

    post(
      "/orgs/:org/compute/pools/:pool_id/providers",
      OrgComputeController,
      :configure_provider
    )

    put(
      "/orgs/:org/compute/providers/:provider_id",
      OrgComputeController,
      :update_provider
    )

    post(
      "/orgs/:org/projects/:project/compute/grants",
      ProjectComputeController,
      :grant
    )

    post(
      "/orgs/:org/projects/:project/compute/environments",
      ProjectComputeController,
      :create_environment
    )

    post(
      "/orgs/:org/projects/:project/compute/workloads",
      ProjectComputeController,
      :create_workload
    )

    put(
      "/orgs/:org/projects/:project/compute/environments/:environment_id/retention",
      ProjectComputeController,
      :retain
    )

    post(
      "/orgs/:org/projects/:project/compute/environments/:environment_id/drain",
      ProjectComputeController,
      :drain
    )

    post(
      "/orgs/:org/projects/:project/compute/environments/:environment_id/revoke",
      ProjectComputeController,
      :revoke
    )

    post(
      "/orgs/:org/projects/:project/devices/:device_id/disconnect",
      ProjectDeviceController,
      :disconnect
    )

    get(
      "/orgs/:org/projects/:project/devices/:device_id/runtimes/:device_runtime_id/auth",
      ProjectDeviceController,
      :runtime_auth
    )

    post(
      "/orgs/:org/projects/:project/devices/:device_id/runtimes/:device_runtime_id/auth/login",
      ProjectDeviceController,
      :start_runtime_login
    )

    delete(
      "/orgs/:org/projects/:project/devices/:device_id/runtimes/:device_runtime_id/auth/login",
      ProjectDeviceController,
      :cancel_runtime_login
    )

    get("/orgs/:org/projects/:project/im/slack/connects", ProjectIMConnectController, :index)

    post(
      "/orgs/:org/projects/:project/im/slack/connects",
      ProjectIMConnectController,
      :create_slack
    )

    patch(
      "/orgs/:org/projects/:project/im/slack/connects/:connect_id",
      ProjectIMConnectController,
      :update_slack
    )

    post(
      "/orgs/:org/projects/:project/im/slack/connects/:connect_id/disable",
      ProjectIMConnectController,
      :disable_slack
    )

    post(
      "/orgs/:org/projects/:project/im/slack/connects/:connect_id/enable",
      ProjectIMConnectController,
      :enable_slack
    )

    delete(
      "/orgs/:org/projects/:project/im/slack/connects/:connect_id",
      ProjectIMConnectController,
      :delete_slack
    )

    get("/orgs/:org/runners", RunnerController, :index)
    post("/orgs/:org/runners/install-command", RunnerController, :install_command)
  end

  scope "/v1/cli", BridgeForTeamsWeb do
    pipe_through(:cli_auth_api)

    post("/auth/device", CLIAuthController, :start_device_authorization,
      private: %{ofac_geo: :json}
    )

    post("/auth/device/poll", CLIAuthController, :poll_device_authorization,
      private: %{ofac_geo: :json}
    )
  end

  scope "/v1/cli", BridgeForTeamsWeb do
    pipe_through(:cli_api)

    get("/context", CLIController, :context)
    get("/orgs", CLIController, :orgs)
    post("/orgs/invites", CLIController, :create_org_invite)
    get("/orgs/onboarding-status", CLIController, :orgs_onboarding_status)
    get("/projects", CLIController, :projects)
    get("/conversations", CLIController, :conversations)
    get("/conversations/:conversation_id", CLIController, :conversation)
    get("/conversations/:conversation_id/messages", CLIController, :conversation_messages)
    post("/conversations/:conversation_id/messages", CLIController, :conversation_send)

    get(
      "/conversations/:conversation_id/participants/:participant_id/status",
      CLIController,
      :conversation_participant_status
    )

    get("/conversations/:conversation_id/trace", CLIController, :conversation_trace)
    get("/conversations/:conversation_id/delivery", CLIController, :conversation_delivery)
    post("/conversations/:conversation_id/redeliver", CLIController, :conversation_redeliver)
    post("/feishu/apps", CLIController, :upsert_feishu_app)
    get("/feishu/apps/selected", CLIController, :selected_feishu_app)
    post("/feishu/setup", CLIController, :feishu_setup)
    post("/feishu/connect", CLIController, :feishu_connect)
    post("/feishu/checks", CLIController, :feishu_checks)
    post("/qq/connect", CLIController, :qq_connect)
    get("/qq/status", CLIController, :qq_status)
    post("/qq/menu", CLIController, :qq_menu)
    post("/wecom/connect", CLIController, :wecom_connect)
    get("/wecom/status", CLIController, :wecom_status)
    post("/telegram/connect", CLIController, :telegram_connect)
    get("/telegram/status", CLIController, :telegram_status)
    post("/telegram/chats", CLIController, :telegram_chats)
    post("/lark/connect", CLIController, :lark_connect)
    get("/lark/status", CLIController, :lark_status)
    post("/lark/checks", CLIController, :lark_checks)
    get("/lark/scopes", CLIController, :lark_scopes)
    post("/sso/checks", CLIController, :sso_checks)
    post("/auth/logout", CLIAuthController, :logout)
    post("/auth/orgs/device", CLIAuthController, :start_org_grant_authorization)
    post("/auth/orgs/device/poll", CLIAuthController, :poll_org_grant_authorization)
    post("/auth/orgs/revoke", CLIAuthController, :revoke_org_grant)
    post("/slack/setup", CLIController, :slack_setup)
    get("/meetings/calendar/status", CLIController, :meeting_calendar_status)
    post("/meetings/replay", CLIController, :meeting_summary_replay)
    get("/triage/status", CLIController, :triage_status)
    get("/triage/chats", CLIController, :triage_chats)
    post("/triage/source", CLIController, :triage_set_source)
    post("/triage/chats/add", CLIController, :triage_add_chats)
    post("/triage/chat", CLIController, :triage_set_chat)
    get("/triage/timeline", CLIController, :triage_timeline)
  end

  scope "/v1", BridgeForTeamsWeb do
    pipe_through(:provisioner_api)

    post("/orgs/:org_id/runners", MacMiniProvisionerController, :register)

    post(
      "/orgs/:org_id/runners/:provisioner_id/heartbeat",
      MacMiniProvisionerController,
      :heartbeat
    )
  end

  # Authenticated dashboard pages.
  scope "/", BridgeForTeamsWeb.Dashboard do
    pipe_through([:browser, :require_authenticated, :authorize_sso_session_browser_org])

    get(
      "/orgs/:org/projects/:id/tasks/:conversation_id/messages/:message_id/attachments/:index",
      ConversationAttachmentController,
      :show
    )

    get(
      "/tasks/:tenant_id/:group_id/:conversation_id",
      SalixConversationController,
      :show
    )

    get("/orgs/:org/operations/audit.csv", OperationsExportController, :audit)

    # A member's own Slack authorization for daily-brief direct messages.
    get("/orgs/:org/daily-brief/direct-messages/connect", DailyBriefController, :connect)
    get("/orgs/:org/daily-brief/direct-messages/connected", DailyBriefController, :connected)

    get(
      "/orgs/:org/daily-brief/direct-messages/disconnect",
      DailyBriefController,
      :disconnect_form
    )

    post("/orgs/:org/daily-brief/direct-messages/disconnect", DailyBriefController, :disconnect)

    # Pages owned by the React dashboard (clients/apps/bft).
    get("/", SPAController, :index)
    # The organization picker is the top-bar switcher; `/orgs` opens the
    # first organization like `/`.
    get("/orgs", SPAController, :index)
    get("/orgs/:org", SPAController, :index)
    get("/orgs/:org/group-coverage", SPAController, :index)
    get("/orgs/:org/usage", SPAController, :index)
    get("/orgs/:org/schedules", SPAController, :index)
    get("/orgs/:org/projects", SPAController, :index)
    get("/orgs/:org/projects/:id", SPAController, :index)
    # Agent Swarm pages: Agents (an agent's address opens it in the detail
    # rail), Devices, Plugins (with one plugin's page), Skills, Tasks (the
    # retired Schedules page is its Scheduled view), Connections (the retired
    # Integrations page is its messaging section), Settings (Access is a
    # section of it), and the retired Websites page, which opens the Overview.
    for page <-
          ~w(agents devices plugins skills usage tasks schedules settings access websites) do
      get("/orgs/:org/projects/:id/#{page}", SPAController, :index)
    end

    # The onboarding steps link to the swarm's messaging and Monoid setup,
    # so Connections (and its retired Integrations address) and Monoid
    # (stillfail) skip the first-run gate.
    for page <- ~w(connections integrations stillfail) do
      get("/orgs/:org/projects/:id/#{page}", SPAController, :before_onboarding)
    end

    get("/orgs/:org/projects/:id/agents/:agent_id", SPAController, :index)
    # Task detail. The retired session inspector's address opens it.
    get("/orgs/:org/projects/:id/tasks/:conversation_id", SPAController, :index)
    get("/orgs/:org/projects/:id/tasks/:conversation_id/session", SPAController, :task_session)
    get("/orgs/:org/projects/:id/plugins/:plugin_id", SPAController, :index)

    get("/orgs/:org/plugins", SPAController, :index)
    get("/orgs/:org/meetings", SPAController, :index)
    get("/orgs/:org/meetings/past", SPAController, :index)
    get("/orgs/:org/meetings/settings", SPAController, :index)
    get("/orgs/:org/daily-brief", SPAController, :index)
    get("/orgs/:org/data-policy", SPAController, :index)
    # Health replaced the Operations console; old tab bookmarks land on it.
    get("/orgs/:org/operations", SPAController, :index)
    get("/orgs/:org/operations/:tab", SPAController, :index)
    get("/orgs/:org/members", SPAController, :index)
    # Slack triage: Overview, Timeline and Knowledge. The retired Context,
    # Memory and Raw data addresses open the Overview.
    get("/orgs/:org/triage", SPAController, :index)

    for page <- ~w(timeline knowledge context memory data) do
      get("/orgs/:org/triage/#{page}", SPAController, :index)
    end

    # Feishu / Lark triage: Overview and Timeline.
    get("/orgs/:org/lark-triage", SPAController, :index)
    get("/orgs/:org/lark-triage/timeline", SPAController, :index)

    # The Runners page keeps the URL of the retired Fin page.
    get("/orgs/:org/fin", SPAController, :index)
    # Settings: General, AI models, Single sign-on and Integrations. The
    # retired OAuth, Signal and Feishu tab URLs open the Integrations page.
    get("/orgs/:org/settings", SPAController, :index)
    get("/orgs/:org/settings/general", SPAController, :settings_general)
    get("/orgs/:org/settings/billing", SPAController, :index)
    get("/orgs/:org/settings/always-on", SPAController, :index)
    get("/orgs/:org/settings/models", SPAController, :index)
    get("/orgs/:org/settings/sso", SPAController, :index)
    get("/orgs/:org/settings/oauth", SPAController, :index)
    get("/orgs/:org/settings/signal", SPAController, :index)
    get("/orgs/:org/settings/feishu", SPAController, :index)
    # The onboarding integrations step sends admins to Composio before they
    # finish onboarding, so these two pages skip the first-run gate too.
    get("/orgs/:org/settings/integrations", SPAController, :before_onboarding)
    get("/orgs/:org/settings/composio", SPAController, :before_onboarding)
    # Old links to the retired private-template and organization-account
    # pages open AI models.
    get("/orgs/:org/settings/models/templates", SPAController, :index)
    get("/orgs/:org/settings/subscriptions", SPAController, :index)
    # BFT CLI device-login approval: owners and admins only, and exempt from
    # the first-run gate so a deep link from the terminal is not lost.
    get("/cli/device-login", SPAController, :cli_device_login)
    get("/cli/device-login/:user_code", SPAController, :cli_device_login)

    get("/impersonate", ImpersonationController, :new)
    post("/impersonate", ImpersonationController, :create)

    # Reopen the first-run flow (user-menu action; available to everyone,
    # onboarded or not). Same scope as the wizard: authenticated, not gated.
    post("/onboarding/restart", OnboardingController, :restart)
    # The retired tasks step: stale tabs and bookmarks resume the wizard.
    get("/onboarding/tasks", OnboardingController, :resume)

    # First-run onboarding (React): authenticated but not gated, since this is
    # where the gate sends people. Each step has an address so the Composio
    # round trip lands back on /onboarding/integrations.
    get("/personal-link", SPAController, :before_onboarding)
    get("/onboarding", SPAController, :onboarding)
    get("/onboarding/profile", SPAController, :onboarding)
    get("/onboarding/integrations", SPAController, :onboarding)
    get("/onboarding/team", SPAController, :before_onboarding)
    get("/onboarding/team/*rest", SPAController, :before_onboarding)
  end

  defp authenticate_provisioner_api_key(conn, _opts) do
    with {:ok, token} <- CLISessionAuth.bearer_token(conn),
         {:ok, %{org_id: org_id, scopes: scopes, runner_stable_id: runner_stable_id}} <-
           Auth.authenticate_api_key(token) do
      conn
      |> assign(:current_org, org_id)
      |> assign(:auth_scopes, scopes)
      |> assign(:auth_runner_stable_id, runner_stable_id)
    else
      _ ->
        conn
        |> JSON.send_error(:unauthenticated, 401)
        |> halt()
    end
  end

  # This runs before authentication so unauthorized runtime-auth requests
  # receive the same non-cacheable treatment as successful ceremonies.
  defp put_runtime_auth_no_store(conn, _opts) do
    case conn.path_info do
      ["dashboard", "orgs", _org, "projects", _project, "runtime-auth" | _rest] ->
        put_resp_header(conn, "cache-control", "no-store")

      [
        "dashboard",
        "orgs",
        _org,
        "projects",
        _project,
        "workloads",
        _workload,
        "managed-auth"
      ] ->
        put_resp_header(conn, "cache-control", "no-store")

      [
        "v1",
        "orgs",
        _org,
        "projects",
        _project,
        "devices",
        _device_id,
        "runtimes",
        _device_runtime_id,
        "auth"
        | _rest
      ] ->
        put_resp_header(conn, "cache-control", "no-store")

      _other ->
        conn
    end
  end

  defp authenticate_cli_session(conn, _opts) do
    case CLISessionAuth.authenticate(conn) do
      {:ok, %{user: user, token: token, session: session}} ->
        conn
        |> assign(:current_user, user)
        |> assign(:current_cli_token, token)
        |> assign(:current_cli_session, session)

      {:error, :refresh_failed} ->
        conn
        |> send_cli_error(
          500,
          "cli_session_refresh_failed",
          "Could not refresh the BFT CLI session. Retry the command."
        )
        |> halt()

      {:error, :unauthenticated} ->
        conn
        |> send_cli_error(401, "unauthenticated", "Run bft auth login first.")
        |> halt()
    end
  end

  defp authenticate_dashboard_api(conn, _opts) do
    plugs =
      case get_req_header(conn, "authorization") do
        [] ->
          [
            &fetch_session/2,
            &protect_from_forgery/2,
            &put_secure_browser_headers/2,
            &fetch_current_user/2,
            &require_dashboard_api_authenticated/2
          ]

        _present ->
          [&put_secure_browser_headers/2, &authenticate_cli_session/2]
      end

    Enum.reduce_while(plugs, conn, fn plug, conn ->
      conn = plug.(conn, [])
      if conn.halted, do: {:halt, conn}, else: {:cont, conn}
    end)
  end

  defp authorize_sso_session_api_org(conn, _opts) do
    case check_sso_session_org_param(conn) do
      :ok ->
        conn

      :forbidden ->
        conn
        |> send_cli_error(404, "org_not_found", "Organization not found.")
        |> halt()
    end
  end

  defp authorize_sso_session_browser_org(conn, _opts) do
    case check_sso_session_org_param(conn) do
      :ok ->
        conn

      :forbidden ->
        conn
        |> send_resp(404, "Not found")
        |> halt()
    end
  end

  defp check_sso_session_org_param(conn) do
    case conn.assigns[:current_auth_session] do
      %{sso_org_id: sso_org_id} = session when is_binary(sso_org_id) ->
        case conn.path_params["org"] || conn.path_params["org_id"] do
          nil ->
            :ok

          ref ->
            with {:ok, org} <- resolve_org_ref(ref),
                 true <- Sessions.allows_org?(session, org.id) do
              :ok
            else
              _ -> :forbidden
            end
        end

      _ ->
        :ok
    end
  end

  defp resolve_org_ref(ref) when is_binary(ref) do
    case Ecto.UUID.cast(ref) do
      {:ok, uuid} -> Orgs.get_org(uuid)
      :error -> Orgs.get_org_by_slug(ref)
    end
  end

  defp resolve_org_ref(_ref), do: {:error, :not_found}

  # Runs after routing, so it reads the decoded `:org` path parameter. An
  # unknown org and an org not granted to the CLI session get the same 404, as
  # the dashboard API does for a non-member. A route without `:org` is not
  # org-scoped and gets 403.
  defp authorize_cli_session_org_grant(conn, _opts) do
    case {conn.assigns[:current_cli_session], conn.path_params} do
      {nil, _params} ->
        conn

      {session, %{"org" => slug}} ->
        with {:ok, org} <- Orgs.get_org_by_slug(slug),
             :ok <- CLILogin.authorize_cli_session_org(session, org.id) do
          conn
        else
          _ ->
            conn
            |> send_cli_error(404, "org_not_found", "Organization not found.")
            |> halt()
        end

      {_session, _params} ->
        reject_cli_session(conn, [])
    end
  end

  defp reject_cli_session(conn, _opts) do
    if conn.assigns[:current_cli_session] do
      conn
      |> send_cli_error(
        403,
        "cli_session_not_allowed",
        "A BFT CLI session cannot use this endpoint. Use the BFT dashboard."
      )
      |> halt()
    else
      conn
    end
  end

  defp require_dashboard_api_authenticated(conn, _opts) do
    if conn.assigns[:current_user] do
      conn
    else
      conn
      |> send_cli_error(401, "unauthenticated", "Log in to the BFT dashboard first.")
      |> halt()
    end
  end

  defp send_cli_error(conn, status, code, message) do
    JSON.send_json(
      conn,
      %{
        "ok" => false,
        "error" => %{
          "code" => code,
          "message" => message,
          "details" => %{}
        }
      },
      status
    )
  end
end
