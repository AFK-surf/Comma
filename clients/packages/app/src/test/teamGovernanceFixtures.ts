// The org overview and model catalog that the Team Workspace Permissions and Usage tests and their screenshots read.
import type {
  CatalogModel,
  ModelsValue,
  TeamAdminModelOption,
  TeamAdminOverview,
  TeamAdminUsage,
  TeamOrgRole,
} from "@comma/core-client";

export const teamWorkspace = {
  id: "ws_team",
  groupId: "grp_team",
  name: "Acme",
  kind: "team" as const,
  orgId: "org_acme",
  orgName: "Acme",
};

const catalogModel = (
  id: string,
  name: string,
  vendor: string,
  family: string
): CatalogModel => ({
  id,
  name,
  vendor,
  family,
  efforts: ["low", "medium", "high"],
  routes: {},
});

/** A few models of the platform catalog, in maker order. */
export const catalogModels: CatalogModel[] = [
  catalogModel("claude-opus-5", "Claude Opus 5", "anthropic", "Opus"),
  catalogModel("claude-sonnet-5", "Claude Sonnet 5", "anthropic", "Sonnet"),
  catalogModel("claude-haiku-5", "Claude Haiku 5", "anthropic", "Haiku"),
  catalogModel("gpt-5.5", "GPT 5.5", "openai", "GPT"),
  catalogModel("gpt-5.5-mini", "GPT 5.5 mini", "openai", "GPT mini"),
  catalogModel("gemini-3-pro", "Gemini 3 Pro", "google", "Gemini Pro"),
  catalogModel("deepseek-v4", "DeepSeek V4", "deepseek", "DeepSeek"),
  catalogModel("qwen-4-max", "Qwen 4 Max", "qwen", "Qwen Max"),
  catalogModel("kimi-k3", "Kimi K3", "kimi", "Kimi"),
];

export function modelsValue(models: CatalogModel[] = catalogModels): ModelsValue {
  return {
    workspace: teamWorkspace.id,
    catalog: { sources: {}, models },
    presets: [],
    profiles: [],
    moreProfiles: false,
    models: [],
    cloudTaskModels: [],
    sandboxTaskRuns: [],
    agents: null,
    error: false,
  };
}

/** The option of a plain catalog choice, as `BridgeForTeams.Models.option/2` makes it. */
export function catalogOption(
  model: string,
  label: string,
  patch: { allowPaid?: boolean } = {}
): TeamAdminModelOption {
  return {
    key: `catalog:${model}${patch.allowPaid ? "+paid" : ""}`,
    label,
    choice: { kind: "catalog", model, allow_paid: patch.allowPaid ?? false },
  };
}

export interface TeamOverviewPatch {
  allowedModels?: TeamAdminModelOption[];
  defaultRouterModel?: TeamAdminModelOption | null;
  defaultTaskModel?: TeamAdminModelOption | null;
  usage?: Partial<TeamAdminUsage>;
}

export function teamOverview(
  role: TeamOrgRole,
  patch: TeamOverviewPatch = {}
): TeamAdminOverview {
  const admin = role !== "member";
  return {
    workspace_id: teamWorkspace.id,
    general: {
      org_id: "org_acme",
      name: "Acme",
      slug: "acme",
      status: "active",
      default_locale: "en",
      has_icon: false,
      icon_hash: null,
      my_role: role,
      member_count: 3,
      owner_count: 1,
      admin_count: 1,
      billing_tier: "managed",
      billing_available: true,
      subscription_active: true,
      seat_limit: 10,
      cft_dashboard_url: "https://teams.example.com/login?o=acme",
    },
    seats: {
      seat_consumption_rule: "org_membership",
      purchased_seats: 10,
      directory_member_count: 3,
      occupied_seats: 3,
      remaining_seats: 7,
      over_purchased_seats: false,
      active_bindings_count: 2,
      pending_bindings_count: 1,
    },
    permissions: {
      my_role: role,
      capabilities: {
        can_update_org: admin,
        can_manage_members: admin,
        can_manage_models: admin,
        can_leave_org: role !== "owner",
        is_sole_owner: role === "owner",
      },
      model_policy: admin
        ? {
            allowed_models: patch.allowedModels ?? [],
            default_router_model: patch.defaultRouterModel ?? null,
            default_task_model: patch.defaultTaskModel ?? null,
          }
        : null,
      department_count: admin ? 4 : null,
      search_grant_count: admin ? 2 : null,
    },
    security: admin
      ? {
          sso_enabled: false,
          provider: null,
          allowed_domains: [],
          default_role: null,
          client_secret_configured: false,
          last_verified_at: null,
          cft_security_url: "https://teams.example.com/login?o=acme&sso",
        }
      : { sso_enabled: false },
    usage: {
      billing_tier: "managed",
      upgrade_placeholder: false,
      payer_label_kind: "company_pool",
      available: true,
      pool: {
        status: "active",
        period_start: "2026-12-01T00:00:00Z",
        period_end: "2027-01-01T00:00:00Z",
        ...(admin
          ? {
              granted_credits: 500_000_000,
              used_credits: 120_000_000,
              remaining_credits: 380_000_000,
              default_member_cap_credits: 50_000_000,
            }
          : {}),
      },
      me: {
        status: "active",
        cap_credits: 50_000_000,
        cap_is_custom: false,
        monthly_used_credits: 12_500_000,
        remaining_credits: 37_500_000,
        effective_remaining_credits: 37_500_000,
      },
      exhaustion_state: "none",
      ...patch.usage,
    },
    plugins: { available: true, catalog_count: 6, installed_count: 1, installed: [] },
    skills: { available: true, count: 2 },
    mcp: {
      available: true,
      count: 0,
      by_status: { connected: 0, needs_authorization: 0, failed: 0 },
      servers: [],
    },
  };
}
