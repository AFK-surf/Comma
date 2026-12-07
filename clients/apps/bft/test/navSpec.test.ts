import { describe, expect, it } from "vitest";
import type { BftCapabilities } from "../src/api";
import {
  buildOrgNav,
  flattenNav,
  isNavItemActive,
  isNavLinkActive,
} from "../src/navSpec";

const allOff: BftCapabilities = {
  operations: false,
  triage: false,
  data_policy: false,
  meetings: false,
  daily_brief: false,
  settings: false,
};
const projects = [{ id: "p 1", name: "Support Desk" }];

describe("BFT navigation spec", () => {
  it("hides capability-gated items", () => {
    const nav = buildOrgNav({ org: "acme", capabilities: allOff, projects });
    expect(nav.map((item) => item.id)).toEqual([
      "overview",
      "swarms",
      "schedules",
      "runners",
      "members",
      "plugins",
    ]);
  });

  it("shows every item and submenu when all capabilities are on", () => {
    const capabilities = Object.fromEntries(
      Object.keys(allOff).map((key) => [key, true])
    ) as unknown as BftCapabilities;
    const nav = buildOrgNav({ org: "acme", capabilities, projects });
    expect(nav.map((item) => item.id)).toEqual([
      "overview",
      "swarms",
      "schedules",
      "meetings",
      "daily-brief",
      "triage",
      "data-policy",
      "health",
      "runners",
      "members",
      "plugins",
      "settings",
    ]);
    const swarms = nav.find((item) => item.id === "swarms");
    expect(swarms?.children.map((child) => child.href)).toEqual([
      "/orgs/acme/projects/p%201",
    ]);
    const triage = nav.find((item) => item.id === "triage");
    expect(triage?.children.map((child) => [child.label, child.href])).toEqual([
      ["Slack overview", "/orgs/acme/triage"],
      ["Slack timeline", "/orgs/acme/triage/timeline"],
      ["Knowledge", "/orgs/acme/triage/knowledge"],
      ["Group chats", "/orgs/acme/lark-triage"],
      ["Group chat timeline", "/orgs/acme/lark-triage/timeline"],
    ]);
    // A group chat page keeps the one Triage entry open.
    expect(triage && isNavItemActive(triage, "/orgs/acme/lark-triage/timeline")).toBe(
      true
    );
    const meetings = nav.find((item) => item.id === "meetings");
    expect(meetings?.children.map((child) => [child.label, child.href])).toEqual([
      ["Upcoming", "/orgs/acme/meetings"],
      ["Past", "/orgs/acme/meetings/past"],
      ["Settings", "/orgs/acme/meetings/settings"],
    ]);
    // The palette lists sub-pages but not the "General", "Upcoming" and
    // "Overview" duplicates of their parent.
    expect(flattenNav(nav)).toHaveLength(13 + 1 + 5 + 2 + 2 + 1);
  });

  it("lists the Settings pages", () => {
    const nav = buildOrgNav({
      org: "acme",
      capabilities: { ...allOff, settings: true },
      projects,
    });
    const settings = nav.find((item) => item.id === "settings");
    expect(settings?.children.map((child) => [child.label, child.href])).toEqual([
      ["General", "/orgs/acme/settings"],
      ["Billing & audit", "/orgs/acme/settings/billing"],
      ["Always-on sandboxes", "/orgs/acme/settings/always-on"],
      ["AI models", "/orgs/acme/settings/models"],
      ["Single sign-on", "/orgs/acme/settings/sso"],
      ["Integrations", "/orgs/acme/settings/integrations"],
    ]);
    const integrations = settings?.children.find(
      (item) => item.id === "settings:integrations"
    );
    expect(
      integrations && isNavLinkActive(integrations, "/orgs/acme/settings/integrations/")
    ).toBe(true);
    expect(settings && isNavItemActive(settings, "/orgs/acme/settings/sso")).toBe(true);
  });

  it("matches Overview exactly and other items by prefix", () => {
    const [overview, swarms] = buildOrgNav({
      org: "acme",
      capabilities: allOff,
      projects,
    });
    expect(overview && isNavItemActive(overview, "/orgs/acme")).toBe(true);
    expect(overview && isNavItemActive(overview, "/orgs/acme/projects")).toBe(false);
    expect(swarms && isNavItemActive(swarms, "/orgs/acme/projects/p%201")).toBe(true);
    expect(swarms && isNavItemActive(swarms, "/orgs/acme/projectsx")).toBe(false);
  });

  it("expands only the Agent Swarm the current page is inside", () => {
    const nav = buildOrgNav({
      org: "acme",
      capabilities: allOff,
      projects: [...projects, { id: "p2", name: "Sales" }],
      pathname: "/orgs/acme/projects/p%201/agents/a1",
    });
    const [active, other] = nav.find((item) => item.id === "swarms")?.children ?? [];
    expect(other?.children).toBeUndefined();
    expect(
      active && isNavLinkActive(active, "/orgs/acme/projects/p%201/agents/a1")
    ).toBe(true);
    const pages = active?.children ?? [];
    expect(
      pages.map((page) => page.href.replace("/orgs/acme/projects/p%201", ""))
    ).toEqual([
      "",
      "/tasks",
      "/agents",
      "/devices",
      "/plugins",
      "/skills",
      "/connections",
      "/stillfail",
      "/usage",
      "/settings",
    ]);
    // The palette lists the swarm's pages under its name, without a duplicate Overview.
    const swarmPages = flattenNav(nav).filter((entry) => entry.parent === active);
    expect(swarmPages).toHaveLength(9);
    expect(swarmPages[0]?.link.label).toBe("Tasks");

    const outside = buildOrgNav({
      org: "acme",
      capabilities: allOff,
      projects,
      pathname: "/orgs/acme/projects/p%2010",
    });
    expect(outside.find((item) => item.id === "swarms")?.children[0]?.children).toBe(
      undefined
    );
  });
});
