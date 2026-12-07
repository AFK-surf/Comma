import type { BftCapabilities } from "./api";
import { messages } from "./messages";
import {
  normalizePath,
  type LarkTriageView,
  type MeetingsView,
  type SettingsPage,
  type TriageView,
} from "./router";

/*
 * The one navigation spec for an organization. The sidebar and the command
 * palette both render from it; the SPA renders every destination.
 */

export type NavIconName =
  | "usage"
  | "overview"
  | "swarms"
  | "groupCoverage"
  | "schedules"
  | "meetings"
  | "dailyBrief"
  | "triage"
  | "dataPolicy"
  | "health"
  | "runners"
  | "members"
  | "plugins"
  | "settings";

export interface NavLink {
  id: string;
  label: string;
  href: string;
  /** Pages of the active Agent Swarm; set only on that swarm's entry. */
  children?: NavLink[];
}

export interface NavItem extends NavLink {
  icon: NavIconName;
  /** `exact` for the org root; `prefix` when sub-pages belong to the item. */
  match: "exact" | "prefix";
  children: NavLink[];
}

export interface NavInput {
  org: string;
  capabilities: BftCapabilities;
  projects: readonly { id: string; name: string }[];
  /** Current path; the Agent Swarm it is inside expands its own pages. */
  pathname?: string;
}

export function orgHref(org: string, path = "") {
  return `/orgs/${encodeURIComponent(org)}${path}`;
}

/** The Settings pages, all rendered by the SPA. */
export const settingsPaths: Record<SettingsPage, string> = {
  general: "/settings",
  billing: "/settings/billing",
  "always-on": "/settings/always-on",
  models: "/settings/models",
  sso: "/settings/sso",
  integrations: "/settings/integrations",
};

/** The Meetings pages, all rendered by the SPA. */
export const meetingsPaths: Record<MeetingsView, string> = {
  upcoming: "/meetings",
  past: "/meetings/past",
  settings: "/meetings/settings",
};

/** The Slack triage pages, all rendered by the SPA. */
export const triagePaths: Record<TriageView, string> = {
  overview: "/triage",
  timeline: "/triage/timeline",
  knowledge: "/triage/knowledge",
};

/** The Feishu / Lark triage pages, all rendered by the SPA. */
export const larkTriagePaths: Record<LarkTriageView, string> = {
  overview: "/lark-triage",
  timeline: "/lark-triage/timeline",
};

/** An Agent Swarm's pages. */
const projectPages = [
  ["overview", "projectOverview", ""],
  ["tasks", "projectTasks", "/tasks"],
  ["agents", "projectAgents", "/agents"],
  ["devices", "projectDevices", "/devices"],
  ["plugins", "projectPlugins", "/plugins"],
  ["skills", "projectSkills", "/skills"],
  ["connections", "projectConnections", "/connections"],
  ["stillfail", "projectStillfail", "/stillfail"],
  ["usage", "projectUsage", "/usage"],
  ["settings", "projectSettings", "/settings"],
] as const satisfies readonly [string, keyof typeof messages.nav, string][];

export function projectHref(org: string, project: string, path = "") {
  return orgHref(org, `/projects/${encodeURIComponent(project)}${path}`);
}

export function buildOrgNav({
  org,
  capabilities,
  projects,
  pathname,
}: NavInput): NavItem[] {
  const href = (path: string) => orgHref(org, path);
  const page = (
    id: string,
    icon: NavIconName,
    label: string,
    path: string,
    children: NavLink[] = []
  ): NavItem => ({
    id,
    icon,
    label,
    href: href(path),
    match: path === "" ? "exact" : "prefix",
    children,
  });
  const sub = (id: string, label: string, path: string): NavLink => ({
    id,
    label,
    href: href(path),
  });
  const setting = (id: SettingsPage, label: string) =>
    sub(`settings:${id}`, label, settingsPaths[id]);
  const t = messages.nav;
  const current = pathname === undefined ? undefined : normalizePath(pathname);

  const project = ({ id, name }: { id: string; name: string }): NavLink => {
    const base = projectHref(org, id);
    const inside = current === base || current?.startsWith(`${base}/`) === true;
    return {
      id: `swarm:${id}`,
      label: name,
      href: base,
      ...(inside
        ? {
            children: projectPages.map(([key, label, path]) => ({
              id: `swarm:${id}:${key}`,
              label: t[label],
              href: `${base}${path}`,
            })),
          }
        : {}),
    };
  };

  const items: (NavItem | false)[] = [
    page("overview", "overview", t.overview, ""),
    page("swarms", "swarms", t.agentSwarms, "/projects", projects.map(project)),
    Boolean(capabilities.group_coverage) &&
      page(
        "group-coverage",
        "groupCoverage",
        messages.groupCoverage.title,
        "/group-coverage"
      ),
    Boolean(capabilities.usage) && page("usage", "usage", t.usage, "/usage"),
    page("schedules", "schedules", t.schedules, "/schedules"),
    capabilities.meetings &&
      page("meetings", "meetings", t.meetings, meetingsPaths.upcoming, [
        sub("meetings:upcoming", t.meetingsUpcoming, meetingsPaths.upcoming),
        sub("meetings:past", t.meetingsPast, meetingsPaths.past),
        sub("meetings:settings", t.meetingsSettings, meetingsPaths.settings),
      ]),
    capabilities.daily_brief &&
      page("daily-brief", "dailyBrief", t.dailyBrief, "/daily-brief"),
    // One Triage entry: Slack triage and group chat triage keep their pages.
    capabilities.triage &&
      page("triage", "triage", t.triage, triagePaths.overview, [
        sub("triage:overview", t.slackTriageOverview, triagePaths.overview),
        sub("triage:timeline", t.slackTriageTimeline, triagePaths.timeline),
        sub("triage:knowledge", t.triageKnowledge, triagePaths.knowledge),
        sub("lark-triage:overview", t.groupTriageOverview, larkTriagePaths.overview),
        sub("lark-triage:timeline", t.groupTriageTimeline, larkTriagePaths.timeline),
      ]),
    capabilities.data_policy &&
      page("data-policy", "dataPolicy", t.dataPolicy, "/data-policy"),
    capabilities.operations && page("health", "health", t.health, "/operations"),
    page("runners", "runners", t.runners, "/fin"),
    page("members", "members", t.members, "/members"),
    page("plugins", "plugins", t.plugins, "/plugins"),
    capabilities.settings &&
      page("settings", "settings", t.settings, "/settings", [
        setting("general", t.settingsGeneral),
        setting("billing", t.settingsBilling),
        setting("always-on", messages.alwaysOn.title),
        setting("models", t.settingsModels),
        setting("sso", t.settingsSso),
        setting("integrations", t.settingsIntegrations),
      ]),
  ];
  return items.filter((item): item is NavItem => item !== false);
}

/** An item is current on its own addresses and on any of its sub-pages. */
export function isNavItemActive(item: NavItem, pathname: string) {
  const path = normalizePath(pathname);
  if (path === item.href) return true;
  if (item.match === "prefix" && path.startsWith(`${item.href}/`)) return true;
  return item.children.some((child) => isNavLinkActive(child, pathname));
}

/**
 * A sub-page is current on its exact address; an entry with its own pages
 * (the active Agent Swarm) also covers every address below it.
 */
export function isNavLinkActive(link: NavLink, pathname: string) {
  const path = normalizePath(pathname);
  if (path === link.href) return true;
  return (link.children?.length ?? 0) > 0 && path.startsWith(`${link.href}/`);
}

export interface NavEntry {
  link: NavLink;
  /** The entry the link belongs to, shown as the palette subtitle. */
  parent: NavLink | undefined;
  icon: NavIconName;
}

// A sub-page at its parent's own address (settings "General", a swarm's
// "Overview") is the parent entry itself.
function subPages(parent: NavLink, icon: NavIconName): NavEntry[] {
  return (parent.children ?? [])
    .filter((child) => child.href !== parent.href)
    .flatMap((child) => [{ link: child, parent, icon }, ...subPages(child, icon)]);
}

/** Every destination, top-level items first-class and sub-pages with their parent. */
export function flattenNav(items: readonly NavItem[]): NavEntry[] {
  return items.flatMap((item) => [
    { link: item, parent: undefined, icon: item.icon },
    ...subPages(item, item.icon),
  ]);
}
