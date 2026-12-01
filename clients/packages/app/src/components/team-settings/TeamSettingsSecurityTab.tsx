// Settings › Team Workspace › Security: how members sign in (SSO), what each role may do, and where the workspace's
// agents run. Owners and admins see the SSO connection summary; a member sees whether SSO is on.
import type { TeamOrgRole } from "@comma/core-client";
import type { SettingsCategoryDefinition } from "@comma/ui/components/settings";
import type {
  SettingsPanelItem,
  SettingsPanelSection,
} from "@comma/ui/components/settings-panel";
import {
  consoleSection,
  factItem,
  formatDay,
  roleLabel,
  statusItem,
  teamCategoryIds,
  teamStateSections,
  type TeamSettingsContext,
} from "./teamSettingsPrimitives";

const roles: TeamOrgRole[] = ["owner", "admin", "member"];

export function useTeamSettingsSecurityTab(
  ctx: TeamSettingsContext
): SettingsCategoryDefinition {
  const { m, locale } = ctx;
  const base = {
    id: teamCategoryIds.security,
    icon: "team-security" as const,
    label: m.team_settings_security(),
    keywords: ["security", "sso", "sign-in", "role", "安全", "单点登录", "角色"],
  };
  const state = teamStateSections(ctx, "team.security");
  const overview = ctx.value?.overview;
  if (state || !overview) return { ...base, sections: state ?? [] };

  const { security, general } = overview;
  const admin = general.my_role !== "member";
  const ssoItems: SettingsPanelItem[] = [
    statusItem(
      "team.security.sso",
      m.team_settings_sso(),
      security.sso_enabled
        ? { label: m.team_settings_sso_on(), color: "success" }
        : { label: m.team_settings_sso_off(), color: "gray" },
      {
        description: !admin
          ? m.team_settings_sso_member_description()
          : security.sso_enabled && security.provider
            ? m.team_settings_sso_provider({ provider: security.provider })
            : m.team_settings_sso_off_description(),
      }
    ),
  ];
  if (admin && security.sso_enabled) {
    ssoItems.push(
      factItem(
        "team.security.sso.domains",
        m.team_settings_sso_domains(),
        security.allowed_domains?.length
          ? security.allowed_domains.join(", ")
          : m.team_settings_none()
      ),
      factItem(
        "team.security.sso.role",
        m.team_settings_sso_default_role(),
        security.default_role === "owner" ||
          security.default_role === "admin" ||
          security.default_role === "member"
          ? roleLabel(m, security.default_role)
          : m.team_settings_role_member()
      ),
      statusItem(
        "team.security.sso.secret",
        m.team_settings_sso_secret(),
        security.client_secret_configured
          ? { label: m.team_settings_sso_secret_set(), color: "success" }
          : { label: m.team_settings_sso_secret_unset(), color: "warning" }
      ),
      factItem(
        "team.security.sso.verified",
        m.team_settings_sso_verified(),
        formatDay(locale, security.last_verified_at) ?? m.team_settings_sso_never()
      )
    );
  }

  const roleDescriptions: Record<TeamOrgRole, string> = {
    owner: m.team_settings_role_owner_description(),
    admin: m.team_settings_role_admin_description(),
    member: m.team_settings_role_member_description(),
  };

  const sections: SettingsPanelSection[] = [
    { id: "team.security.sign-in", title: m.team_settings_sign_in(), items: ssoItems },
    {
      id: "team.security.roles",
      title: m.team_settings_roles(),
      items: roles.map(
        (role): SettingsPanelItem => ({
          id: `team.security.role.${role}`,
          title: roleLabel(m, role),
          description: roleDescriptions[role],
          ...(role === general.my_role
            ? { status: { label: m.team_settings_you(), color: "brand" as const } }
            : {}),
        })
      ),
    },
    {
      id: "team.security.runtime",
      title: m.team_settings_isolation(),
      items: [
        statusItem(
          "team.security.runtime.cloud",
          m.team_settings_isolation_title(),
          { label: m.team_settings_isolation_status(), color: "gray" },
          { description: m.team_settings_isolation_description() }
        ),
      ],
    },
    ...consoleSection(
      ctx,
      "team.security",
      (admin ? security.cft_security_url : null) ?? general.cft_dashboard_url,
      admin ? { label: m.team_settings_sso_manage() } : {}
    ),
  ];
  return { ...base, sections };
}
