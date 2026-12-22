// What the Admin API answers, as Effect Schemas. Each endpoint decodes in one of two modes (adminApi.ts): a strict
// endpoint rejects any field it does not declare (`onExcessProperty: "error"`, applied through the whole answer), and
// a lenient one drops them. A projection that keeps undeclared fields (`passthrough`) is a struct with a rest record,
// so it keeps them in either mode.
import { Schema } from "effect";

const Passthrough = [Schema.Record(Schema.String, Schema.Unknown)] as const;

/** A struct that keeps the fields it does not declare. */
function passthrough<const Fields extends Schema.Struct.Fields>(fields: Fields) {
  return Schema.StructWithRest(Schema.Struct(fields), Passthrough);
}

const nullish = <S extends Schema.Top>(schema: S) =>
  Schema.optional(Schema.NullOr(schema));
const NonNegative = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));
const WholeNonNegative = Schema.Finite.check(
  Schema.isInt(),
  Schema.isGreaterThanOrEqualTo(0)
);
const WholePositive = Schema.Finite.check(Schema.isInt(), Schema.isGreaterThan(0));
const Whole = Schema.Finite.check(Schema.isInt());
const NonEmpty = Schema.String.check(Schema.isMinLength(1));

const AdminLoginMethod = Schema.Union([
  Schema.Struct({ method: Schema.Literal("ssh_public_key") }),
  passthrough({
    method: Schema.Literals(["email_otp", "review_code"]),
    email: Schema.String,
  }),
  passthrough({
    method: Schema.Literal("google"),
    email_snapshot: Schema.String,
    email_verified: Schema.Boolean,
    linked_at: nullish(Schema.Finite),
    last_authenticated_at: nullish(Schema.Finite),
  }),
]);

export const AdminUser = passthrough({
  id: Schema.String,
  email: nullish(Schema.String),
  name: nullish(Schema.String),
  status: nullish(Schema.String),
  created_at: nullish(Schema.Finite),
  updated_at: nullish(Schema.Finite),
  review_login_configured: Schema.optional(Schema.Boolean),
  login_methods: Schema.optional(Schema.Array(AdminLoginMethod)),
  admin_access: Schema.optional(
    Schema.Struct({
      allowed: Schema.Boolean,
      decision: Schema.NullOr(Schema.Literals(["allow", "deny"])),
      source: Schema.Literals([
        "disabled",
        "domain_default",
        "explicit_allow",
        "explicit_deny",
        "none",
      ]),
    })
  ),
});

export const AdminUserPage = passthrough({
  data: Schema.Array(AdminUser),
  has_more: Schema.Boolean,
  next_cursor: Schema.NullOr(Schema.String),
});

export const AdminSession = Schema.Struct({
  id: Schema.String,
  auth_method: Schema.NullOr(
    Schema.Literals([
      "email_otp",
      "review_code",
      "google",
      "apple",
      "watch_pairing",
      "raycast_pairing",
      "ssh_public_key",
    ])
  ),
  session_source: Schema.Literals(["user_login", "ops_api"]),
  authenticated_at: Schema.NullOr(Schema.Finite),
  expires_at: Schema.Finite,
  last_seen_at: Schema.NullOr(Schema.Finite),
  revoked_at: Schema.NullOr(Schema.Finite),
  client_kind: Schema.NullOr(
    Schema.Literals([
      "web",
      "electron",
      "android",
      "ios",
      "watch",
      "raycast",
      "api",
      "ssh",
    ])
  ),
  device_label: Schema.NullOr(Schema.String),
  restricted: Schema.Boolean,
});

export const AdminSessionPage = Schema.Struct({
  data: Schema.Array(AdminSession),
  has_more: Schema.Boolean,
  next_cursor: Schema.NullOr(Schema.String),
});

const AdminSignalAccount = Schema.Struct({
  e164: nullish(Schema.String),
  state: nullish(Schema.String),
  scope: nullish(Schema.String),
});

export const AdminWorkspaceSignalNumber = Schema.Struct({
  workspace_id: Schema.optional(Schema.String),
  override: nullish(AdminSignalAccount),
  platform: nullish(AdminSignalAccount),
  effective: nullish(AdminSignalAccount),
});

export const AdminWorkspaceSandboxLimit = Schema.Struct({
  workspace_id: Schema.optional(Schema.String),
  override: nullish(Schema.Int),
  default: nullish(Schema.Int),
  effective: nullish(Schema.Int),
});

export const AdminWorkspaceBilling = Schema.Struct({
  workspace: Schema.NullOr(
    Schema.Struct({
      id: Schema.String,
      name: Schema.NullOr(Schema.String),
      status: Schema.Literals(["provisioning", "ready", "failed", "suspended"]),
      tenant_id: Schema.String,
      group_id: Schema.String,
      billing_account_id: Schema.String,
      created_at: Schema.Finite,
      updated_at: Schema.Finite,
    })
  ),
  billing: Schema.NullOr(
    Schema.Struct({
      account_id: Schema.String,
      account_status: Schema.Literals([
        "active",
        "inactive",
        "missing",
        "identity_mismatch",
      ]),
      current_credits: NonNegative,
      active_grants: Schema.Array(
        Schema.Struct({
          id: Schema.String,
          package_code: Schema.NullOr(Schema.String),
          package_version: Schema.NullOr(Schema.String),
          remaining_credits: NonNegative,
          valid_from: Schema.String,
          expires_at: Schema.NullOr(Schema.String),
          source_type: Schema.String,
          source_id: Schema.NullOr(Schema.String),
        })
      ),
      has_more: Schema.Boolean,
    })
  ),
});

export const AdminWorkspaceAgentRole = Schema.Literals(["router", "worker"]);

/** What an agent chose: Comma's built-in model, a catalog model, or its runtime's model. */
export const AdminWorkspaceAgentSelection = Schema.Union([
  Schema.Struct({ kind: Schema.Literal("builtin") }),
  Schema.Struct({
    kind: Schema.Literal("catalog"),
    model: Schema.String,
    reasoning_effort: nullish(Schema.String),
    allow_paid: Schema.optional(Schema.Boolean),
    profile_id: nullish(Schema.String),
  }),
  Schema.Struct({
    kind: Schema.Literal("runtime"),
    model: Schema.String,
    reasoning_effort: nullish(Schema.String),
  }),
]);

export const AdminWorkspaceAgentModel = Schema.Struct({
  agent_id: Schema.String,
  name: Schema.optional(Schema.String),
  scope: nullish(Schema.Literals(["platform", "global", "tenant"])),
  role: AdminWorkspaceAgentRole,
  // Whether the agent chose its model, follows the platform model, or runs the model the product's model policy sets.
  source: Schema.optional(
    Schema.Literals(["pinned", "platform_default", "org_policy"])
  ),
  model: Schema.String,
  model_display_name: nullish(Schema.String),
  model_vendor: nullish(Schema.String),
  model_icon: nullish(Schema.String),
  // Any subscription plan the backend pools, such as `codex` or `gemini`.
  account_pool: nullish(Schema.String),
  reasoning_effort: nullish(Schema.String),
  provider: Schema.String,
  selection: Schema.optional(AdminWorkspaceAgentSelection),
});

/** A Worker that runs on a connected or compute runtime and names no model of its own. */
const RuntimeAgentModel = Schema.Struct({
  agent_id: Schema.String,
  name: Schema.String,
  role: Schema.Literal("worker"),
  source: Schema.Literals(["agent_config", "runtime_default"]),
  model: Schema.NullOr(Schema.String),
  provider: Schema.NullOr(Schema.String),
  reasoning_effort: Schema.NullOr(Schema.String),
  runtime: Schema.Struct({
    kind: Schema.Literals(["connected", "compute"]),
    provider: Schema.String,
  }),
});

/** The agent a model change answers with: a model agent, or a runtime Worker. */
export const AdminWorkspaceAgentModelChange = Schema.Union([
  AdminWorkspaceAgentModel,
  RuntimeAgentModel,
]);

/** The platform model a role follows when nothing is chosen for it. */
export const AdminWorkspacePlatformModel = Schema.Struct({
  name: nullish(Schema.String),
  model: Schema.String,
  provider: nullish(Schema.String),
  model_display_name: nullish(Schema.String),
  model_vendor: nullish(Schema.String),
  model_icon: nullish(Schema.String),
});

export const AdminWorkspaceAgentModels = Schema.Struct({
  workspace_id: Schema.String,
  workers: Schema.optional(
    Schema.Struct({
      items: Schema.Array(
        Schema.Union([AdminWorkspaceAgentModel, RuntimeAgentModel])
      ).check(Schema.isMaxLength(50)),
      next_cursor: Schema.NullOr(Schema.String),
    })
  ),
  agents: Schema.Struct({
    router: AdminWorkspaceAgentModel,
    // Null for a workspace created without a default Worker.
    worker: Schema.NullOr(AdminWorkspaceAgentModel),
  }),
  platform_defaults: Schema.optional(
    Schema.Struct({
      router: Schema.NullOr(AdminWorkspacePlatformModel),
      worker: Schema.NullOr(AdminWorkspacePlatformModel),
    })
  ),
});

export const AdminAuditEvent = Schema.Struct({
  id: Schema.String,
  action: NonEmpty,
  outcome: Schema.Literals(["started", "succeeded", "failed", "rejected"]),
  actor: Schema.Struct({
    type: Schema.Literals(["comma_user", "ops"]),
    user_id: Schema.NullOr(Schema.String),
    email: Schema.NullOr(Schema.String),
  }),
  target: Schema.Struct({ type: Schema.String, id: Schema.String }),
  reason: Schema.String,
  error_code: Schema.NullOr(Schema.String),
  created_at: Schema.Finite,
  updated_at: Schema.Finite,
});

export const AdminAuditEventPage = Schema.Struct({
  data: Schema.Array(AdminAuditEvent),
  has_more: Schema.Boolean,
  next_cursor: Schema.NullOr(Schema.String),
});

/** A Comma for Teams Organization as CFT names it (`Comma.Admin.Organizations`). */
const AdminOrganizationIdentity = {
  id: Schema.String,
  slug: Schema.String,
  name: Schema.String,
  status: Schema.String,
  salix_tenant_id: nullish(Schema.String),
  billing_account_id: nullish(Schema.String),
  inserted_at: nullish(Schema.String),
};

export const AdminOrganizationRef = Schema.Struct(AdminOrganizationIdentity);

/** Who may see Team Workspaces of the Organization; `config.json` owns it, Admin only reads it. */
export const AdminTeamWorkspacesVisibility = Schema.Struct({
  enabled: Schema.Boolean,
  source: Schema.String,
  config_managed: Schema.Boolean,
});

/** How the Organization pays for Team Workspaces; null when billing could not be read. */
export const AdminOrganizationBillingMode = Schema.NullOr(Schema.String);

const AdminOrganizationCounts = Schema.Struct({
  members: WholeNonNegative,
  active_bindings: WholeNonNegative,
  pending_bindings: WholeNonNegative,
  swarms: Schema.optional(WholeNonNegative),
});

export const AdminOrganizationListItem = Schema.Struct({
  ...AdminOrganizationIdentity,
  counts: AdminOrganizationCounts,
  team_workspaces_visibility: AdminTeamWorkspacesVisibility,
  billing: Schema.Struct({
    billing_unavailable: Schema.Boolean,
    org_billing_account_id: nullish(Schema.String),
    account_error: nullish(Schema.String),
    mode: AdminOrganizationBillingMode,
    managed: nullish(Schema.Boolean),
    purchased_seats: nullish(WholeNonNegative),
    legacy_unlimited: nullish(Schema.Boolean),
  }),
  pool: Schema.NullOr(
    Schema.Struct({
      exists: Schema.Boolean,
      pool_billing_account_id: nullish(Schema.String),
      granted_credits: Whole,
      used_credits: Whole,
      remaining_credits: Whole,
      period_start: nullish(Schema.String),
      period_end: nullish(Schema.String),
    })
  ),
});

export const AdminOrganizationPage = Schema.Struct({
  data: Schema.Array(AdminOrganizationListItem),
  has_more: Schema.Boolean,
  next_cursor: Schema.NullOr(Schema.String),
});

const AdminPoolAllocation = Schema.Struct({
  id: Schema.String,
  provider: Schema.String,
  payment_key: nullish(Schema.String),
  command_id: nullish(Schema.String),
  status: Schema.String,
  delta_credits: Whole,
  target_seats: nullish(WholeNonNegative),
  grant_id: nullish(Schema.String),
  voidable: Schema.Boolean,
  inserted_at: nullish(Schema.String),
});

export const AdminOrganizationDetail = Schema.Struct({
  organization: Schema.Struct({
    ...AdminOrganizationIdentity,
    updated_at: nullish(Schema.String),
    cft_console_url: nullish(Schema.String),
  }),
  counts: AdminOrganizationCounts,
  team_workspaces_visibility: AdminTeamWorkspacesVisibility,
  billing: Schema.Struct({
    billing_unavailable: Schema.Boolean,
    org_billing_account_id: nullish(Schema.String),
    account_error: nullish(Schema.String),
    mode: AdminOrganizationBillingMode,
    legacy_unlimited: nullish(Schema.Boolean),
    coverage: nullish(
      Schema.Struct({
        managed: Schema.Boolean,
        account_active: nullish(Schema.Boolean),
        active: Schema.Boolean,
        purchased_seats: nullish(WholeNonNegative),
        expires_at: nullish(Schema.String),
        current_period_end: nullish(Schema.String),
        next_period_end: nullish(Schema.String),
        has_future_paid_cycle: nullish(Schema.Boolean),
        has_active_stripe_subscription: nullish(Schema.Boolean),
        provider: nullish(Schema.String),
      })
    ),
  }),
  pool: Schema.NullOr(
    Schema.Struct({
      exists: Schema.Boolean,
      pool_billing_account_id: nullish(Schema.String),
      org_billing_account_id: nullish(Schema.String),
      credits_per_seat: nullish(Whole),
      default_member_cap_credits: nullish(Whole),
      granted_credits: Whole,
      used_credits: Whole,
      window_used_credits: nullish(Whole),
      remaining_credits: Whole,
      period_start: nullish(Schema.String),
      period_end: nullish(Schema.String),
    })
  ),
  pool_windows: Schema.Array(
    Schema.Struct({
      id: Schema.String,
      cycle_id: nullish(Schema.String),
      window_index: nullish(WholeNonNegative),
      period_start: Schema.String,
      period_end: Schema.String,
      allocations: Schema.Array(AdminPoolAllocation),
    })
  ),
  pool_grant_batches: Schema.Array(
    Schema.Struct({
      command_id: Schema.String,
      manual_ref_prefix: nullish(Schema.String),
      seats: WholeNonNegative,
      months_count: WholeNonNegative,
      first_month: nullish(Schema.String),
      last_month: nullish(Schema.String),
      status_counts: Schema.Record(Schema.String, WholeNonNegative),
      voidable_months_count: WholeNonNegative,
      audit: Schema.NullOr(
        Schema.Struct({
          reason: nullish(Schema.String),
          actor_email: nullish(Schema.String),
          outcome: Schema.String,
          issued_at: nullish(Schema.String),
        })
      ),
    })
  ),
  monthly_pool_grant_eligibility: Schema.Struct({
    allowed: Schema.Boolean,
    blocked_reason: nullish(Schema.String),
  }),
});

const AdminPoolGrantAllocation = Schema.Struct({
  allocation_id: nullish(Schema.String),
  window_id: nullish(Schema.String),
  month: nullish(Schema.String),
  period_start: nullish(Schema.String),
  period_end: nullish(Schema.String),
  credits: nullish(Whole),
  status: nullish(Schema.String),
  grant_id: nullish(Schema.String),
});

export const AdminOrganizationPoolGrant = Schema.Struct({
  command_id: Schema.String,
  org_id: Schema.String,
  seats: WholeNonNegative,
  credits_per_month: Whole,
  start_month: Schema.String,
  months: WholeNonNegative,
  idempotent: nullish(Schema.Boolean),
  allocations: Schema.Array(AdminPoolGrantAllocation),
});

export const AdminOrganizationPoolVoid = Schema.Struct({
  command_id: Schema.String,
  grant_command_id: Schema.String,
  org_id: Schema.String,
  newly_voided: WholeNonNegative,
  voided: Schema.Array(AdminPoolGrantAllocation),
  preserved_active: Schema.Array(AdminPoolGrantAllocation),
});

/**
 * The sandboxes of an Organization's quota tenant (`CommaWeb.AdminOrganizationCommands`): always-on seats, the
 * sandboxes holding one (ids, kind, Group, state and times only, never Task content), and the live sandbox limit.
 */
export const AdminOrganizationSandboxes = Schema.Struct({
  org_id: Schema.String,
  salix_tenant_id: Schema.String,
  legacy_unlimited: nullish(Schema.Boolean),
  always_on_limit: WholeNonNegative,
  always_on_revision: WholeNonNegative,
  always_on_max: WholePositive,
  occupied: WholeNonNegative,
  max_sandboxes: nullish(WholePositive),
  max_sandboxes_override: nullish(WholePositive),
  max_sandboxes_default: nullish(WholePositive),
  max_sandboxes_ceiling: WholePositive,
  /** An estimate in credits for one seat held a whole month; always-on time has no price yet. */
  estimated_monthly_credits_per_seat: WholeNonNegative,
  workloads: Schema.Array(
    Schema.Struct({
      workload_id: Schema.String,
      kind: Schema.String,
      group_id: nullish(Schema.String),
      state: nullish(Schema.String),
      keepalive_until: nullish(Schema.String),
      started_at: nullish(Schema.String),
      task_count: WholeNonNegative,
    })
  ),
});

export const AdminOrganizationAlwaysOnLimit = Schema.Struct({
  command_id: Schema.String,
  org_id: Schema.String,
  always_on_limit: WholeNonNegative,
  always_on_revision: WholeNonNegative,
  previous_limit: nullish(WholeNonNegative),
});

export const AdminOrganizationMaxSandboxes = Schema.Struct({
  command_id: Schema.String,
  org_id: Schema.String,
  max_sandboxes: nullish(WholePositive),
  max_sandboxes_override: nullish(WholePositive),
  max_sandboxes_default: nullish(WholePositive),
  previous_override: nullish(WholePositive),
});

export const AdminOrganizationSandboxRelease = Schema.Struct({
  command_id: Schema.String,
  org_id: Schema.String,
  workload_id: Schema.String,
  released: WholeNonNegative,
});

export const AdminWorkspaceAlwaysOn = Schema.Struct({
  user_id: Schema.String,
  workspace_id: Schema.String,
  salix_tenant_id: Schema.String,
  always_on_limit: WholeNonNegative,
  always_on_revision: WholeNonNegative,
  always_on_max: WholePositive,
  occupied: WholeNonNegative,
  estimated_monthly_credits_per_seat: WholeNonNegative,
  workloads: Schema.Array(
    Schema.Struct({
      workload_id: Schema.String,
      kind: Schema.String,
      group_id: nullish(Schema.String),
      state: nullish(Schema.String),
      keepalive_until: nullish(Schema.String),
      started_at: nullish(Schema.String),
      task_count: WholeNonNegative,
    })
  ),
});

export const AdminWorkspaceAlwaysOnLimit = Schema.Struct({
  command_id: Schema.String,
  user_id: Schema.String,
  workspace_id: Schema.String,
  always_on_limit: WholeNonNegative,
  always_on_revision: WholeNonNegative,
  previous_limit: nullish(WholeNonNegative),
});

export const AdminWorkspaceAlwaysOnRelease = Schema.Struct({
  command_id: Schema.String,
  user_id: Schema.String,
  workspace_id: Schema.String,
  workload_id: Schema.String,
  released: WholeNonNegative,
});

export const AdminLookup = Schema.Struct({
  organizations: Schema.optional(
    Schema.Array(AdminOrganizationRef).check(Schema.isMaxLength(20))
  ),
  organizations_unavailable: Schema.optional(Schema.Boolean),
  data: Schema.Array(
    Schema.Struct({
      match: Schema.Literals([
        "email",
        "user_id",
        "workspace_id",
        "tenant_id",
        "group_id",
      ]),
      user: AdminUser,
      workspace: Schema.NullOr(
        Schema.Struct({
          id: Schema.String,
          name: Schema.NullOr(Schema.String),
          tenant_id: Schema.NullOr(Schema.String),
          group_id: Schema.NullOr(Schema.String),
        })
      ),
    })
  ).check(Schema.isMaxLength(20)),
});

export const AdminUserStats = Schema.Struct({
  registered_total: Schema.Finite,
  registered_team: Schema.Finite,
  team_email_domain: Schema.String,
  new_by_day: Schema.Array(
    Schema.Struct({ date: Schema.String, count: Schema.Finite })
  ),
});

const oauthClientFields = {
  id: Schema.String,
  name: Schema.String,
  confidential: Schema.Boolean,
  first_party: Schema.Boolean,
  redirect_uris: Schema.Array(Schema.String),
  disabled_at: Schema.NullOr(Schema.String),
  created_at: Schema.NullOr(Schema.String),
};

export const AdminOauthClient = Schema.Struct(oauthClientFields);

export const AdminOauthClientSecret = Schema.Struct({
  ...oauthClientFields,
  confidential: Schema.Literal(true),
  client_secret: NonEmpty,
});

export const AdminOauthClientCreation = Schema.Union([
  AdminOauthClientSecret,
  Schema.Struct({ ...oauthClientFields, confidential: Schema.Literal(false) }),
]);

export const RevokeSessionResult = Schema.Struct({
  revoked: Schema.Literal(true),
  session_id: Schema.String,
});

export const RevokeAllSessionsResult = Schema.Struct({
  revoked_count: WholeNonNegative,
});

export const AdminPackageVersion = passthrough({
  id: Schema.String,
  package_code: Schema.String,
  package_name: nullish(Schema.String),
  version: Schema.String,
  surface: Schema.String,
  kind: Schema.String,
  billing_period: nullish(Schema.String),
  grant_credits: Schema.Finite,
  grant_period: Schema.String,
  currency: nullish(Schema.String),
  amount_minor: nullish(Schema.Finite),
  effective_at: nullish(Schema.String),
  expires_at: nullish(Schema.String),
  status: Schema.String,
});

export const AdminRedeemCode = Schema.Struct({
  id: Schema.String,
  display_prefix: nullish(Schema.String),
  package_code: Schema.String,
  package_version: Schema.String,
  code_type: nullish(Schema.String),
  surface: nullish(Schema.String),
  scope_product_owner_type: nullish(Schema.String),
  scope_product_owner_id: nullish(Schema.String),
  status: nullish(Schema.String),
  max_redemptions: nullish(Schema.Finite),
  per_account_limit: nullish(Schema.Finite),
  valid_from: nullish(Schema.String),
  expires_at: nullish(Schema.String),
  metadata: Schema.optional(Schema.Unknown),
  code: Schema.optional(Schema.String),
});

export const AdminRedemption = Schema.Struct({
  id: Schema.String,
  redeem_code_id: Schema.String,
  billing_account_id: Schema.String,
  surface: nullish(Schema.String),
  product_owner_type: nullish(Schema.String),
  product_owner_id: nullish(Schema.String),
  source_type: nullish(Schema.String),
  source_id: nullish(Schema.String),
  source_event_id: nullish(Schema.String),
  idempotency_key: nullish(Schema.String),
  operator_snapshot: Schema.optional(Schema.Unknown),
  status: nullish(Schema.String),
  metadata: Schema.optional(Schema.Unknown),
});

/** A `{data: [...]}` page that keeps any other fields. */
export const DataPage = <S extends Schema.Top>(item: S) =>
  passthrough({ data: Schema.Array(item) });

export const AdminSupportSession = passthrough({
  id: Schema.String,
  token: Schema.String,
  expires_at: Schema.Finite,
  restricted: Schema.Literal(true),
  interaction_budget_remaining: nullish(Schema.Finite),
  tool_allowlist: Schema.optional(Schema.Array(Schema.String)),
  workspace_id: nullish(Schema.String),
  conversation_id: nullish(Schema.String),
});

export const AdminWorkspaceResult = passthrough({
  status: Schema.Literals(["provisioning", "ready"]),
  retry_after_seconds: Schema.optional(Schema.Finite),
  workspace: passthrough({ id: Schema.String, status: Schema.String }),
});

export const AdminRedemptionResult = Schema.Struct({
  redemption: AdminRedemption,
  idempotent: Schema.Boolean,
});

export const AdminManualGrantResult = Schema.Struct({
  manual_grant: Schema.Struct({
    id: Schema.String,
    billing_account_id: Schema.String,
    package_code: Schema.String,
    package_version: Schema.String,
    source_type: Schema.String,
    source_id: Schema.String,
    source_event_id: Schema.String,
    operator_snapshot: Schema.Struct({
      id: Schema.String,
      type: Schema.String,
      reason: Schema.NullOr(Schema.String),
    }),
    valid_from: Schema.String,
    expires_at: Schema.String,
    credit_grant_id: Schema.String,
    status: Schema.String,
  }),
  grant: Schema.NullOr(
    Schema.Struct({
      id: Schema.String,
      billing_account_id: Schema.String,
      package_code: Schema.optional(Schema.String),
      package_version: Schema.optional(Schema.String),
      initial_credits: Schema.optional(NonNegative),
      remaining_credits: NonNegative,
      valid_from: Schema.optional(Schema.String),
      expires_at: nullish(Schema.String),
      source_type: Schema.optional(Schema.String),
      source_id: Schema.optional(Schema.String),
      source_event_id: Schema.optional(Schema.String),
      status: Schema.String,
    })
  ),
  idempotent: Schema.Boolean,
});

export const AgentVmmOverview = passthrough({
  total: WholeNonNegative,
  ready: WholeNonNegative,
  needs_attention: WholeNonNegative,
  disabled: WholeNonNegative,
  revoked: WholeNonNegative,
  enrolling: WholeNonNegative,
  draining: WholeNonNegative,
  disconnected_or_stale: WholeNonNegative,
  lease_expiring: WholeNonNegative,
  unknown_outcome: WholeNonNegative,
});

export const AgentVmmEnvironment = passthrough({
  id: Schema.String,
  owner_type: Schema.String,
  owner_id: Schema.String,
  desired_state: Schema.String,
  observed_state: Schema.String,
  generation: Whole,
  revision: WholeNonNegative,
  binding_status: Schema.String,
  allocations: WholeNonNegative,
  workloads: WholeNonNegative,
  runtimes: WholeNonNegative,
  updated_at: Schema.String,
});

export const AgentVmmNode = passthrough({
  id: Schema.String,
  device_id: Schema.NullOr(Schema.String),
  group_id: Schema.String,
  status: Schema.String,
  issue: Schema.NullOr(Schema.String),
  updated_at: Schema.String,
  registration: passthrough({
    status: Schema.String,
    desired_enabled: Schema.Boolean,
    revision: WholeNonNegative,
    request_status: Schema.String,
    error_code: Schema.NullOr(Schema.String),
    retryable: Schema.Boolean,
  }),
  connection: passthrough({
    status: Schema.String,
    last_observed_at: Schema.NullOr(Schema.String),
    binding_count: WholeNonNegative,
  }),
  work: Schema.Record(Schema.String, Schema.Unknown),
  operations: Schema.Record(Schema.String, Schema.Unknown),
  environments: Schema.optional(Schema.Array(AgentVmmEnvironment)),
});

export const AgentVmmNodePage = Schema.Struct({
  data: Schema.Array(AgentVmmNode),
  has_more: Schema.Boolean,
  next_cursor: Schema.NullOr(Schema.String),
});

export const AgentVmmCommandResult = Schema.Struct({
  accepted: Schema.Literal(true),
  action: Schema.String,
  target: Schema.String,
  result_revision: WholeNonNegative,
});

export const FreeRouterPolicy = Schema.Struct({
  revision: WholeNonNegative,
  models: Schema.Array(
    Schema.Struct({ provider: Schema.String, sku: Schema.String })
  ).check(Schema.isMaxLength(100)),
});

export const GuestModePolicy = Schema.Struct({
  enabled: Schema.Boolean,
  salix_tenant_id: Schema.NullOr(Schema.String),
  daily_creation_limit: WholeNonNegative,
  tenant_concurrency: WholePositive,
  session_ttl_seconds: WholePositive,
  pow_difficulty: WholePositive,
  revision: WholeNonNegative,
  created_today: WholeNonNegative,
  im_enabled: Schema.optional(Schema.Boolean),
  imessage_guest_enabled: Schema.optional(Schema.Boolean),
  telegram_guest_enabled: Schema.optional(Schema.Boolean),
  im_pause_existing_when_disabled: Schema.optional(Schema.Boolean),
  telegram_require_entry_token: Schema.optional(Schema.Boolean),
  im_daily_creation_limit: Schema.optional(WholeNonNegative),
  im_hourly_creation_limit: Schema.optional(WholeNonNegative),
  im_trial_credits: Schema.optional(WholeNonNegative),
  telegram_trial_credits: Schema.optional(WholeNonNegative),
  telegram_verified_trial_credits: Schema.optional(WholeNonNegative),
  telegram_premium_trial_credits: Schema.optional(WholeNonNegative),
  imessage_daily_budget_credits: Schema.optional(WholeNonNegative),
  telegram_daily_budget_credits: Schema.optional(WholeNonNegative),
  telegram_verified_daily_budget_credits: Schema.optional(WholeNonNegative),
});

export const CmftExecutionMode = Schema.Literals(["cloud", "cmft"]);

/** An L4ES long-lived sandbox hosting one managed station of a CFT Project (Swarm). */
export const CmftSandbox = passthrough({
  id: Schema.String,
  org_id: Schema.String,
  project_id: Schema.String,
  salix_group_id: nullish(Schema.String),
  sandbox_name: Schema.String,
  image: nullish(Schema.String),
  size: nullish(Schema.String),
  state: Schema.String,
  desired_state: Schema.String,
  station_id: Schema.NullOr(Schema.String),
  station_online: Schema.Boolean,
  enabled_accounts_count: WholeNonNegative,
  eligible: Schema.Boolean,
  profile_revision: WholeNonNegative,
  applied_profile_revision: Schema.NullOr(WholeNonNegative),
  profile_sync_error: Schema.NullOr(Schema.String),
  last_l4es_state: nullish(Schema.String),
  last_error: Schema.NullOr(Schema.String),
  last_synced_at: nullish(Schema.String),
  created_at: nullish(Schema.String),
  updated_at: nullish(Schema.String),
});

/** What a bound Monoid workspace runs for its Swarm: everything, or only Workers while the Router stays in the cloud. */
export const CmftWorkspaceMode = Schema.Literals(["full", "workers_only"]);

/** The Monoid (still.fail) workspace bound to a Swarm as its CMFT runtime; `ready` means connected with CMFT v2 and session-scoped MCP. */
export const CmftBoundWorkspace = passthrough({
  device_id: Schema.String,
  mode: nullish(CmftWorkspaceMode),
  connected: Schema.Boolean,
  cmft_v2: Schema.Boolean,
  session_scoped_mcp: Schema.Boolean,
  name: nullish(Schema.String),
  ready: Schema.Boolean,
});

/** A CFT Organization's Project (Swarm) and where its work executes. */
export const CmftProject = passthrough({
  project_id: Schema.String,
  project_name: Schema.String,
  project_slug: nullish(Schema.String),
  org_id: Schema.String,
  org_name: Schema.String,
  org_slug: nullish(Schema.String),
  salix_group_id: nullish(Schema.String),
  execution_mode: CmftExecutionMode,
  cmft_config: Schema.optional(Schema.Record(Schema.String, Schema.Unknown)),
  mcp_revision: Schema.optional(WholeNonNegative),
  eligible_station_ids: Schema.Array(Schema.String),
  ready_for_cmft: Schema.Boolean,
  cmft_workspace: nullish(CmftBoundWorkspace),
  sandboxes: Schema.Array(CmftSandbox),
});

/** What a still.fail workspace said of itself as it connected. */
export const CmftWorkspaceIdentity = passthrough({
  name: Schema.String,
  emoji: nullish(Schema.String),
  station: nullish(Schema.String),
  station_count: nullish(WholeNonNegative),
});

/** One still.fail workspace connected to a Swarm's group; `name` is null until it first connects. */
export const CmftWorkspaceDevice = passthrough({
  id: Schema.String,
  name: nullish(Schema.String),
  workspace_id: nullish(Schema.String),
  connected: Schema.Boolean,
  connected_at: nullish(Schema.Union([Schema.String, Schema.Finite])),
  workspace: nullish(CmftWorkspaceIdentity),
  cmft_v2: Schema.Boolean,
  bound: Schema.Boolean,
});

/** The Swarm's still.fail workspaces and the one bound as its runtime. */
export const CmftWorkspaceList = passthrough({
  project_id: Schema.String,
  bound: nullish(CmftBoundWorkspace),
  workspaces: Schema.Array(CmftWorkspaceDevice),
});

/** A one-time `comma <server> <token>` line a workspace pastes to join the Swarm. */
export const CmftConnectLine = passthrough({ command: Schema.String });

/** One page of CFT Projects; `has_more` says another page starts at `offset + projects.length`. */
export const CmftProjectList = passthrough({
  projects: Schema.Array(CmftProject),
  total: Schema.optional(WholeNonNegative),
  limit: Schema.optional(WholeNonNegative),
  offset: Schema.optional(WholeNonNegative),
  has_more: Schema.optional(Schema.Boolean),
});

export const CmftQuotaCredits = passthrough({
  hasCredits: Schema.optional(Schema.Boolean),
  unlimited: Schema.optional(Schema.Boolean),
  balance: nullish(Schema.String),
});

export const CmftQuotaWindow = passthrough({
  label: Schema.String,
  usedPercent: Schema.Finite,
  resetsAt: nullish(Schema.Finite),
  windowMinutes: nullish(Schema.Finite),
  scope: nullish(Schema.String),
  mark: nullish(Schema.String),
  left: nullish(Schema.Finite),
  level: nullish(Schema.Literals(["ok", "amber", "red"])),
  refillShort: nullish(Schema.String),
});

/** Monoid's native `Quota`, as the managed station reports it. */
export const CmftAccountQuota = passthrough({
  state: Schema.optional(Schema.String),
  plan: nullish(Schema.String),
  // Monoid reports credits as a structured balance or a bare number.
  credits: nullish(Schema.Union([CmftQuotaCredits, Schema.Finite])),
  creditsText: nullish(Schema.String),
  detail: nullish(Schema.String),
  checkedAt: nullish(Schema.Finite),
  windows: Schema.optional(Schema.Array(CmftQuotaWindow)),
});

const cmftAccountFields = {
  id: Schema.String,
  pool_id: Schema.String,
  sandbox_id: Schema.NullOr(Schema.String),
  sandbox_name: nullish(Schema.String),
  project_id: nullish(Schema.String),
  station_id: nullish(Schema.String),
  label: Schema.String,
  provider: Schema.String,
  auth_kind: Schema.String,
  credential_fingerprint: nullish(Schema.String),
  enabled: Schema.Boolean,
  last_error: Schema.NullOr(Schema.String),
  rate_limit_until_ms: Schema.NullOr(Schema.Finite),
  last_reported_at: Schema.NullOr(Schema.String),
  handed_off_at: nullish(Schema.String),
  handed_off_sandbox_id: nullish(Schema.String),
  metadata: Schema.optional(Schema.Record(Schema.String, Schema.Unknown)),
  created_at: nullish(Schema.String),
  updated_at: nullish(Schema.String),
};

/**
 * A hosted subscription account as the wire carries it. Its `quota` is decoded on its own (adminApi.ts) so one
 * station's malformed report leaves the other accounts readable.
 */
export const CmftSubscriptionAccount = passthrough({
  ...cmftAccountFields,
  quota: Schema.optional(Schema.Unknown),
});

/** A hosted subscription account with its quota decoded (absent when unreported, empty, or unreadable). */
export const CmftSubscriptionAccountView = Schema.Struct({
  ...cmftAccountFields,
  quota: Schema.optional(CmftAccountQuota),
});

const cmftPoolFields = {
  id: Schema.String,
  name: Schema.String,
  provider: Schema.String,
  description: nullish(Schema.String),
  metadata: Schema.optional(Schema.Record(Schema.String, Schema.Unknown)),
  account_count: Schema.optional(WholeNonNegative),
  assigned_count: Schema.optional(WholeNonNegative),
  created_at: nullish(Schema.String),
  updated_at: nullish(Schema.String),
};

export const CmftSubscriptionPool = passthrough(cmftPoolFields);

/** A subscription pool without the accounts the list carries inline. */
export const CmftSubscriptionPoolView = Schema.Struct(cmftPoolFields);

const CmftPoolWithAccounts = passthrough({
  ...cmftPoolFields,
  accounts: Schema.optional(Schema.Array(CmftSubscriptionAccount)),
});

/** One page of subscription pools, paged like `CmftProjectList`. */
export const CmftPoolList = passthrough({
  pools: Schema.Array(CmftPoolWithAccounts),
  total: Schema.optional(WholeNonNegative),
  limit: Schema.optional(WholeNonNegative),
  offset: Schema.optional(WholeNonNegative),
  has_more: Schema.optional(Schema.Boolean),
});

export const CmftOkResult = passthrough({
  ok: Schema.Literal(true),
});

export const CmftRefreshAccountResult = passthrough({
  account_id: Schema.String,
  station_id: Schema.String,
  requested: Schema.Boolean,
});
