// Settings › Team Workspace › Usage: which of the two limits stops work when it runs out (the company credit pool,
// or the viewer's own monthly limit), the pool this period (amounts for owners and admins only), the viewer's own
// limit and what is left to them, who pays, and the small-team upgrade.
import type { TeamAdminPool, TeamAdminPoolStatus } from "@comma/core-client";
import type { BadgeColor } from "@comma/ui/components/Badge";
import { Button } from "@comma/ui/components/Button";
import { ExclamationTriangleIcon } from "@comma/ui/components/icons";
import type { SettingsCategoryDefinition } from "@comma/ui/components/settings";
import type {
  SettingsPanelItem,
  SettingsPanelSection,
} from "@comma/ui/components/settings-panel";
import { toast } from "@comma/ui/components/toast";
import {
  factItem,
  formatCredits,
  formatDay,
  meterItem,
  openExternal,
  statusItem,
  teamCategoryIds,
  teamStateSections,
  type Messages,
  type TeamSettingsContext,
} from "./teamSettingsPrimitives";

function poolStatus(
  m: Messages,
  status: TeamAdminPoolStatus
): { label: string; color: BadgeColor; hint?: string } {
  switch (status) {
    case "active":
      return { label: m.team_settings_pool_active(), color: "success" };
    case "exhausted":
      return { label: m.team_settings_pool_exhausted(), color: "error" };
    case "not_provisioned":
      return {
        label: m.team_settings_pool_not_provisioned(),
        color: "gray",
        hint: m.team_settings_pool_not_provisioned_hint(),
      };
    case "no_active_window":
      return {
        label: m.team_settings_pool_no_window(),
        color: "warning",
        hint: m.team_settings_pool_no_window_hint(),
      };
  }
}

function planLabel(m: Messages, tier: string | null): string {
  switch (tier) {
    case "managed":
      return m.team_settings_plan_managed();
    case "self_serve":
      return m.team_settings_plan_self_serve();
    case "unmanaged":
      return m.team_settings_plan_unmanaged();
    default:
      return m.team_settings_plan_unknown();
  }
}

const percentOf = (locale: string, used: number, total: number) =>
  new Intl.NumberFormat(locale, { style: "percent", maximumFractionDigits: 0 }).format(
    total > 0 ? Math.min(used / total, 1) : 0
  );

export function useTeamSettingsUsageTab(
  ctx: TeamSettingsContext
): SettingsCategoryDefinition {
  const { m, locale } = ctx;
  const base = {
    id: teamCategoryIds.usage,
    icon: "team-usage" as const,
    label: m.team_settings_usage(),
    keywords: [
      "usage",
      "credits",
      "pool",
      "limit",
      "upgrade",
      "用量",
      "额度",
      "上限",
      "升级",
    ],
  };
  const state = teamStateSections(ctx, "team.usage");
  const overview = ctx.value?.overview;
  if (state || !overview) return { ...base, sections: state ?? [] };

  const { usage, general } = overview;
  const usd = (credits: number) => formatCredits(locale, credits);
  const { pool, me } = usage;
  const consoleUrl = general.cft_dashboard_url;
  const admin = general.my_role !== "member";
  const consoleButton = (label: string) =>
    consoleUrl
      ? {
          control: {
            type: "custom" as const,
            content: (
              <Button
                hierarchy="secondary-gray"
                onPress={() => openExternal(consoleUrl)}
                size="sm"
              >
                {label}
              </Button>
            ),
          },
        }
      : {};

  // Which limit stops work: an empty pool stops every member, so it wins over the viewer's own limit.
  const alert: SettingsPanelSection[] =
    usage.exhaustion_state === "team_pool_exhausted"
      ? [
          {
            id: "team.usage.alert",
            title: "",
            items: [
              {
                id: "team.usage.alert.pool",
                title: m.team_settings_alert_pool_title(),
                description: admin
                  ? m.team_settings_alert_pool_admin()
                  : m.team_settings_alert_pool_member(),
                icon: <ExclamationTriangleIcon className="text-fg-error-primary" />,
                ...(admin ? consoleButton(m.team_settings_add_credits()) : {}),
              },
            ],
          },
        ]
      : usage.exhaustion_state === "member_cap_exhausted"
        ? [
            {
              id: "team.usage.alert",
              title: "",
              items: [
                {
                  id: "team.usage.alert.member",
                  title: m.team_settings_alert_member_title(),
                  description: m.team_settings_alert_member_description(),
                  icon: <ExclamationTriangleIcon className="text-fg-warning-primary" />,
                },
              ],
            },
          ]
        : [];

  const poolItems = (shown: TeamAdminPool): SettingsPanelItem[] => {
    const status = poolStatus(m, shown.status);
    const items: SettingsPanelItem[] = [
      statusItem(
        "team.usage.pool.status",
        m.team_settings_pool_status(),
        status,
        status.hint ? { description: status.hint } : {}
      ),
    ];
    const start = formatDay(locale, shown.period_start);
    const end = formatDay(locale, shown.period_end);
    if (start && end)
      items.push(
        factItem(
          "team.usage.pool.period",
          m.team_settings_pool_period(),
          m.team_settings_pool_period_value({ start, end })
        )
      );
    if (shown.granted_credits !== undefined && shown.used_credits !== undefined) {
      const remaining = Math.max(
        shown.remaining_credits ?? shown.granted_credits - shown.used_credits,
        0
      );
      items.push(
        meterItem(
          "team.usage.pool.used",
          m.team_settings_pool_used(),
          m.team_settings_amount_of({
            used: usd(shown.used_credits),
            total: usd(shown.granted_credits),
          }),
          shown.used_credits,
          shown.granted_credits,
          {
            description: m.team_settings_pool_left_detail({
              amount: usd(remaining),
              percent: percentOf(locale, shown.used_credits, shown.granted_credits),
            }),
          }
        )
      );
    }
    if (shown.default_member_cap_credits !== undefined)
      items.push(
        factItem(
          "team.usage.pool.default-cap",
          m.team_settings_pool_default_cap(),
          usd(shown.default_member_cap_credits)
        )
      );
    return items;
  };

  const meItems: SettingsPanelItem[] = !me
    ? [
        {
          id: "team.usage.me.unavailable",
          title: m.team_settings_my_usage_unavailable(),
        },
      ]
    : [
        me.cap_credits !== null
          ? meterItem(
              "team.usage.me.used",
              m.team_settings_my_used(),
              m.team_settings_amount_of({
                used: usd(me.monthly_used_credits),
                total: usd(me.cap_credits),
              }),
              me.monthly_used_credits,
              me.cap_credits
            )
          : factItem(
              "team.usage.me.used",
              m.team_settings_my_used(),
              usd(me.monthly_used_credits)
            ),
        factItem(
          "team.usage.me.cap",
          m.team_settings_my_cap(),
          me.cap_credits === null
            ? m.team_settings_my_usage_no_cap()
            : usd(me.cap_credits),
          me.cap_credits === null
            ? { description: m.team_settings_my_cap_none_hint() }
            : {
                description: me.cap_is_custom
                  ? m.team_settings_my_cap_custom()
                  : m.team_settings_my_cap_default(),
              }
        ),
        ...(me.effective_remaining_credits !== null &&
        me.effective_remaining_credits !== undefined
          ? [
              factItem(
                "team.usage.me.available",
                m.team_settings_my_available(),
                usd(Math.max(me.effective_remaining_credits, 0)),
                { description: m.team_settings_my_available_hint() }
              ),
            ]
          : []),
      ];

  const selfServe = usage.billing_tier === "self_serve";
  const upgrade = () => {
    if (consoleUrl) openExternal(consoleUrl);
    else toast.info(m.team_settings_upgrade_soon());
  };

  const sections: SettingsPanelSection[] = [
    ...alert,
    {
      id: "team.usage.pool",
      title: m.team_settings_pool(),
      ...(pool && !admin ? { description: m.team_settings_pool_member_hint() } : {}),
      items: pool
        ? poolItems(pool)
        : [
            factItem(
              "team.usage.pool.unavailable",
              m.team_settings_pool_status(),
              m.team_settings_unavailable()
            ),
          ],
    },
    {
      id: "team.usage.me",
      title: m.team_settings_my_usage(),
      items: meItems,
    },
    {
      id: "team.usage.plan",
      title: m.team_settings_billing(),
      items: [
        factItem(
          "team.usage.plan.payer",
          m.team_settings_payer(),
          m.team_settings_payer_org(),
          { description: m.team_settings_pool_payer() }
        ),
        factItem(
          "team.usage.plan.tier",
          m.team_settings_plan(),
          planLabel(m, usage.billing_tier),
          selfServe ? { description: m.team_settings_plan_self_serve_hint() } : {}
        ),
        ...(usage.upgrade_placeholder && admin
          ? [
              {
                id: "team.usage.plan.upgrade",
                title: m.team_settings_upgrade_title(),
                description: m.team_settings_upgrade_description(),
                control: {
                  type: "custom" as const,
                  content: (
                    <Button hierarchy="secondary-gray" onPress={upgrade} size="sm">
                      {m.team_settings_upgrade()}
                    </Button>
                  ),
                },
              },
            ]
          : []),
      ],
    },
  ];
  return { ...base, sections };
}
