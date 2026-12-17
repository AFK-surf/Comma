import type { TeamAdminPool } from "@comma/core-client";
import type { SettingsCategoryDefinition } from "@comma/ui/components/settings";
import type {
  SettingsPanelItem,
  SettingsPanelSection,
} from "@comma/ui/components/settings-panel";
import {
  factItem,
  formatCredits,
  formatDay,
  meterItem,
  openExternal,
  teamCategoryIds,
  teamStateSections,
  type TeamSettingsContext,
} from "./teamSettingsPrimitives";

function billingConsoleUrl(url: string | null, slug: string) {
  if (!url || !URL.canParse(url)) return undefined;
  const consoleUrl = new URL(url);
  if (consoleUrl.protocol !== "https:" && consoleUrl.protocol !== "http:")
    return undefined;
  const destination = `/orgs/${encodeURIComponent(slug)}/settings/billing`;
  consoleUrl.searchParams.set("return_to", destination);
  return consoleUrl.href;
}

/**
 * Where an owner or admin adds to the pool: a self-serve org adds seats on the Members tab (each seat adds credits), and
 * only a viewer who may manage seats is sent there; a CFT-managed (or unmanaged) org's billing is in the CFT console. An
 * unknown tier offers neither.
 */
type PoolAction = { kind: "seats" } | { kind: "console"; url: string };

function poolAction(ctx: TeamSettingsContext): PoolAction | undefined {
  const overview = ctx.value?.overview;
  if (!overview) return undefined;
  const { general, permissions } = overview;
  if (general.billing_tier === "self_serve")
    return permissions.capabilities.can_manage_seats === true
      ? { kind: "seats" }
      : undefined;
  if (general.billing_tier !== "managed" && general.billing_tier !== "unmanaged")
    return undefined;
  const url = billingConsoleUrl(general.cft_dashboard_url, general.slug);
  return url ? { kind: "console", url } : undefined;
}

function organizationPool(
  ctx: TeamSettingsContext,
  pool: TeamAdminPool | null,
  action: PoolAction | undefined,
  exhausted: boolean
): SettingsPanelSection {
  const { m, locale } = ctx;
  const items: SettingsPanelItem[] = [];
  const balance = pool?.remaining_credits;
  const resetsOn = formatDay(locale, pool?.period_end ?? null);
  const expiring = pool?.expiring_credits;
  const prepaid = pool?.prepaid_credits;

  items.push(
    factItem(
      "team.usage.pool.balance",
      m.team_settings_pool_balance(),
      balance === undefined
        ? m.team_settings_unavailable()
        : formatCredits(locale, balance)
    )
  );
  if (expiring !== undefined) {
    items.push(
      factItem(
        "team.usage.pool.expiring",
        m.team_settings_pool_expiring(),
        formatCredits(locale, expiring),
        resetsOn
          ? { description: m.billing_team_resets_at({ date: resetsOn }) }
          : undefined
      )
    );
  }
  if (prepaid !== undefined) {
    items.push(
      factItem(
        "team.usage.pool.prepaid",
        m.team_settings_pool_prepaid(),
        formatCredits(locale, prepaid)
      )
    );
  }
  if (action?.kind === "console") {
    const { url } = action;
    items.push({
      id: "team.usage.pool.console",
      title: m.team_settings_pool_console(),
      control: {
        type: "button",
        label: m.team_settings_open_billing_console(),
        onPress: () => openExternal(url),
      },
    });
  } else if (action?.kind === "seats") {
    items.push({
      id: "team.usage.pool.seats",
      title: m.team_settings_seats(),
      control: {
        type: "button",
        label: m.team_settings_seats_change(),
        onPress: () => ctx.openCategory(teamCategoryIds.members),
      },
    });
  }
  return {
    id: "team.usage.pool",
    title: m.team_settings_pool(),
    items,
    ...(exhausted ? { note: m.team_settings_alert_pool_admin() } : {}),
  };
}

export function useTeamSettingsUsageTab(
  ctx: TeamSettingsContext
): SettingsCategoryDefinition {
  const { m, locale } = ctx;
  const base = {
    compact: true,
    id: teamCategoryIds.usage,
    icon: "team-usage" as const,
    label: m.team_settings_usage(),
    keywords: ["usage", "credits", "pool", "limit", "用量", "额度", "上限"],
  };
  const state = teamStateSections(ctx, "team.usage");
  const overview = ctx.value?.overview;
  if (state || !overview) return { ...base, sections: state ?? [] };

  const { general, usage } = overview;
  const { me } = usage;
  const usd = (credits: number) => formatCredits(locale, credits);
  const meItems: SettingsPanelItem[] = [];
  // The month a cap counts in: when it started and when it resets, so a member knows when the cap frees up.
  const periodStart = formatDay(locale, usage.pool?.period_start ?? null);
  const periodEnd = formatDay(locale, usage.pool?.period_end ?? null);
  if (periodStart && periodEnd) {
    meItems.push(
      factItem(
        "team.usage.me.period",
        m.team_settings_period(),
        m.team_settings_period_range({ start: periodStart, end: periodEnd })
      )
    );
  }
  if (!me) {
    meItems.push({
      id: "team.usage.me.unavailable",
      title: m.team_settings_my_usage_unavailable(),
    });
  } else if (me.cap_credits !== null && me.cap_credits > 0) {
    meItems.push(
      meterItem(
        "team.usage.me.used",
        m.team_settings_my_used(),
        m.team_settings_amount_of({
          used: usd(me.monthly_used_credits),
          total: usd(me.cap_credits),
        }),
        me.monthly_used_credits,
        me.cap_credits,
        {
          description: me.cap_is_custom
            ? m.team_settings_my_cap_custom()
            : m.team_settings_my_cap_default(),
        }
      )
    );
    // The cap is soft: use past it is said as an amount, while the bar stops at full.
    if (me.monthly_used_credits > me.cap_credits) {
      meItems.push(
        factItem(
          "team.usage.me.over",
          m.team_settings_my_over(),
          usd(me.monthly_used_credits - me.cap_credits)
        )
      );
    }
  } else {
    meItems.push(
      factItem(
        "team.usage.me.used",
        m.team_settings_my_used(),
        usd(me.monthly_used_credits)
      ),
      factItem(
        "team.usage.me.cap",
        m.team_settings_my_cap(),
        me.cap_credits === null
          ? m.team_settings_my_usage_no_cap()
          : usd(me.cap_credits)
      )
    );
  }

  const admin = general.my_role === "owner" || general.my_role === "admin";
  const poolExhausted = usage.exhaustion_state === "team_pool_exhausted";
  const sections: SettingsPanelSection[] = [];
  if (admin) {
    sections.push(organizationPool(ctx, usage.pool, poolAction(ctx), poolExhausted));
  }
  const personalNote =
    !admin && poolExhausted
      ? m.team_settings_alert_pool_member()
      : usage.exhaustion_state === "member_cap_exhausted"
        ? m.team_settings_alert_member_description()
        : undefined;
  sections.push({
    id: "team.usage.me",
    title: m.team_settings_my_usage(),
    items: meItems,
    ...(personalNote ? { note: personalNote } : {}),
  });
  return { ...base, sections };
}
