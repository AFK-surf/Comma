// The shared grammar of Settings › Team Workspace: every tab is built from the Settings panel's own sections and rows
// (cards with hairline borders, a status dot in the trailing edge, a note under a card), so the Team pages read as the
// rest of Settings does. The helpers here only fill that grammar from the org overview.
import type { TeamAdminValue, TeamOrgRole } from "@comma/core-client";
import { formatDate, type CommaLocale } from "@comma/i18n";
import type { useCommaMessages } from "@comma/i18n/react";
import { Button } from "@comma/ui/components/Button";
import type { BadgeColor } from "@comma/ui/components/Badge";
import type {
  SettingsPanelItem,
  SettingsPanelSection,
} from "@comma/ui/components/settings-panel";
import type { ReactNode } from "react";
import { openNativePlatformExternalUrl } from "../../nativePlatformActions";

export type Messages = ReturnType<typeof useCommaMessages>;

/** The sidebar ids of the Team Workspace group, in its order. */
export const teamCategoryIds = {
  general: "team-general",
  members: "team-members",
  permissions: "team-permissions",
  security: "team-security",
  plugins: "team-plugins",
  mcp: "team-mcp",
  usage: "team-usage",
} as const;

/** What every tab is given: the Team Workspace, its overview as the core keeps it, and how to move between tabs. */
export interface TeamSettingsContext {
  workspace: string;
  value: TeamAdminValue | undefined;
  m: Messages;
  locale: CommaLocale;
  refresh: () => void;
  openCategory: (id: string) => void;
}

export function roleLabel(m: Messages, role: TeamOrgRole): string {
  return role === "owner"
    ? m.team_settings_role_owner()
    : role === "admin"
      ? m.team_settings_role_admin()
      : m.team_settings_role_member();
}

/** Credits are millionths of a US dollar. */
export function formatCredits(locale: string, credits: number): string {
  return new Intl.NumberFormat(locale, {
    style: "currency",
    currency: "USD",
    minimumFractionDigits: credits % 1_000_000 === 0 ? 0 : 2,
    maximumFractionDigits: 2,
  }).format(credits / 1_000_000);
}

export function formatCount(locale: string, count: number): string {
  return new Intl.NumberFormat(locale).format(count);
}

export function formatDay(
  locale: CommaLocale,
  iso: string | null | undefined
): string | null {
  if (!iso) return null;
  const date = new Date(iso);
  return Number.isFinite(date.getTime())
    ? formatDate(date, locale, { dateStyle: "medium" })
    : null;
}

/** A value read off the org, right-aligned in the row's control edge; numbers line up in a column. */
export function TeamFact({ children }: { children: ReactNode }) {
  return (
    <span className="max-w-72 truncate text-sm text-tertiary tabular-nums">
      {children}
    </span>
  );
}

/** A row that states one fact. `status` shows as the panel's dot badge instead of plain text. */
export function factItem(
  id: string,
  title: string,
  value: ReactNode,
  extra: Pick<SettingsPanelItem, "description" | "keywords"> = {}
): SettingsPanelItem {
  return {
    id,
    title,
    ...extra,
    control: { type: "custom", content: <TeamFact>{value}</TeamFact> },
  };
}

export function statusItem(
  id: string,
  title: string,
  status: { label: string; color: BadgeColor },
  extra: Pick<SettingsPanelItem, "description" | "keywords"> = {}
): SettingsPanelItem {
  return { id, title, ...extra, status };
}

/** Used against a total, as Usage and billing draws it: a thin bar that turns red once nothing is left. */
export function TeamMeterBar({ used, total }: { used: number; total: number }) {
  const percent = total > 0 ? Math.min(100, Math.round((used / total) * 100)) : 0;
  const exhausted = total > 0 && used >= total;
  return (
    <div
      aria-hidden="true"
      className="h-1.5 w-full overflow-hidden rounded-full bg-secondary"
    >
      <div
        className={
          exhausted
            ? "h-full rounded-full bg-error-solid"
            : "h-full rounded-full bg-brand-solid"
        }
        style={{ width: `${percent}%` }}
      />
    </div>
  );
}

/** A row that states an amount used of a total (`value`, in the control edge) with its bar under it. */
export function meterItem(
  id: string,
  title: string,
  value: string,
  used: number,
  total: number,
  extra: Pick<SettingsPanelItem, "description" | "keywords"> = {}
): SettingsPanelItem {
  return {
    ...factItem(id, title, value, extra),
    content: <TeamMeterBar total={total} used={used} />,
  };
}

export function openExternal(url: string) {
  void openNativePlatformExternalUrl(url).catch(() => undefined);
}

/** The CFT console, for what Comma does not edit yet. None when the server has no console address. */
export function consoleSection(
  ctx: TeamSettingsContext,
  id: string,
  url: string | null | undefined,
  copy: { title?: string; description?: string; label?: string } = {}
): SettingsPanelSection[] {
  const { m } = ctx;
  if (!url) return [];
  // A member's console shows the org, not its billing or SSO.
  const admin = ctx.value?.overview?.general.my_role !== "member";
  return [
    {
      id: `${id}.console`,
      title: "",
      items: [
        {
          id: `${id}.console.open`,
          title: copy.title ?? m.team_settings_console_title(),
          description:
            copy.description ??
            (admin
              ? m.team_settings_console_description()
              : m.team_settings_console_member_description()),
          control: {
            type: "custom",
            content: (
              <Button
                hierarchy="secondary-gray"
                onPress={() => openExternal(url)}
                size="sm"
              >
                {copy.label ?? m.team_settings_open_console()}
              </Button>
            ),
          },
        },
      ],
    },
  ];
}

/**
 * While nothing is read yet: one loading row; after a failed first read: why, and a retry. Null once the overview
 * is there (a later failed read keeps it on show).
 */
export function teamStateSections(
  ctx: TeamSettingsContext,
  id: string
): SettingsPanelSection[] | null {
  const { m, value } = ctx;
  if (value?.overview) return null;
  if (!value || value.status === "loading") {
    return [
      {
        id: `${id}.loading`,
        title: "",
        items: [
          {
            id: `${id}.loading.row`,
            title: m.team_settings_loading(),
            status: { label: m.team_settings_loading(), color: "gray", loading: true },
          },
        ],
      },
    ];
  }
  const forbidden =
    value.error === "forbidden" ||
    value.error === "not_team_workspace" ||
    value.error === "not_member" ||
    value.error === "not_bound";
  return [
    {
      id: `${id}.error`,
      title: "",
      items: [
        {
          id: `${id}.error.row`,
          title: forbidden
            ? m.team_settings_load_forbidden()
            : m.team_settings_load_failed(),
          control: {
            type: "custom",
            content: (
              <Button hierarchy="secondary-gray" onPress={ctx.refresh} size="sm">
                {m.common_retry()}
              </Button>
            ),
          },
        },
      ],
    },
  ];
}
