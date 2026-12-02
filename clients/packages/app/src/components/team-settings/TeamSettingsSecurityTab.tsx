// Settings › Team Workspace › Security: how members sign in (SSO) and where the workspace's agents run. Owners and
// admins see the SSO connection summary and open its setup in the console; a member sees whether SSO is on.
import type { SettingsCategoryDefinition } from "@comma/ui/components/settings";
import type {
  SettingsPanelItem,
  SettingsPanelSection,
} from "@comma/ui/components/settings-panel";
import { Tag } from "@comma/ui/components/tag";
import {
  factItem,
  formatDay,
  openExternal,
  roleLabel,
  teamCategoryIds,
  teamStateSections,
  type TeamSettingsContext,
} from "./teamSettingsPrimitives";

export function useTeamSettingsSecurityTab(
  ctx: TeamSettingsContext
): SettingsCategoryDefinition {
  const { m, locale } = ctx;
  const base = {
    compact: true,
    id: teamCategoryIds.security,
    icon: "team-security" as const,
    label: m.team_settings_security(),
    keywords: ["security", "sso", "sign-in", "安全", "单点登录"],
  };
  const state = teamStateSections(ctx, "team.security");
  const overview = ctx.value?.overview;
  if (state || !overview) return { ...base, sections: state ?? [] };

  const { security, general } = overview;
  const admin = general.my_role !== "member";
  const ssoUrl = admin
    ? (security.cft_security_url ?? general.cft_dashboard_url)
    : null;
  const ssoItems: SettingsPanelItem[] = [
    {
      id: "team.security.sso",
      title: m.team_settings_sso(),
      description: !admin
        ? m.team_settings_sso_member_description()
        : security.sso_enabled && security.provider
          ? m.team_settings_sso_provider({ provider: security.provider })
          : m.team_settings_sso_off_description(),
      status: security.sso_enabled
        ? { label: m.team_settings_sso_on(), color: "success" }
        : { label: m.team_settings_sso_off(), color: "gray" },
      ...(ssoUrl
        ? {
            control: {
              type: "button" as const,
              label: security.sso_enabled
                ? m.team_settings_sso_manage()
                : m.team_settings_sso_set_up(),
              onPress: () => openExternal(ssoUrl),
            },
          }
        : {}),
    },
  ];
  if (admin && security.sso_enabled) {
    const domains = security.allowed_domains ?? [];
    const defaultRole =
      security.default_role === "owner" || security.default_role === "admin"
        ? security.default_role
        : "member";
    ssoItems.push(
      domains.length
        ? {
            id: "team.security.sso.domains",
            title: m.team_settings_sso_domains(),
            content: (
              <div className="flex flex-wrap gap-xs">
                {domains.map((domain) => (
                  <Tag key={domain} color="gray" size="sm">
                    {domain}
                  </Tag>
                ))}
              </div>
            ),
          }
        : factItem(
            "team.security.sso.domains",
            m.team_settings_sso_domains(),
            m.team_settings_none()
          ),
      factItem(
        "team.security.sso.role",
        m.team_settings_sso_default_role(),
        roleLabel(m, defaultRole)
      ),
      {
        id: "team.security.sso.secret",
        title: m.team_settings_sso_secret(),
        status: security.client_secret_configured
          ? { label: m.team_settings_sso_secret_set(), color: "success" }
          : { label: m.team_settings_sso_secret_unset(), color: "warning" },
      },
      factItem(
        "team.security.sso.verified",
        m.team_settings_sso_verified(),
        formatDay(locale, security.last_verified_at) ?? m.team_settings_sso_never()
      )
    );
  }

  const sections: SettingsPanelSection[] = [
    { id: "team.security.sign-in", title: m.team_settings_sign_in(), items: ssoItems },
    {
      id: "team.security.runtime",
      title: m.team_settings_isolation(),
      items: [
        {
          id: "team.security.runtime.cloud",
          title: m.team_settings_isolation_title(),
          description: m.team_settings_isolation_description(),
        },
      ],
    },
  ];
  return { ...base, sections };
}
