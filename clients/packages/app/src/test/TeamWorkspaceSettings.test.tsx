import { useState } from "react";
import type {
  McpServersValue,
  PluginsValue,
  PluginToolGroupsValue,
  TeamAdminMember,
  TeamAdminMemberPage,
  TeamAdminMembersValue,
  TeamAdminOverview,
  TeamAdminValue,
  TeamOrgRole,
} from "@comma/core-client";
import { advance, flush } from "@comma/test-utils/fake-clock";
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { act, render, screen, within } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import userEvent from "@testing-library/user-event";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { useChannelsCategory } from "../components/channels/useChannelsCategory";
import { teamCategoryIds } from "../components/team-settings/teamSettingsPrimitives";
import { useTeamWorkspaceSettingsGroup } from "../components/team-settings/useTeamWorkspaceSettings";
import {
  jsonResponse,
  SettingsCategory,
  SettingsGroups,
  WebSettings,
} from "./settingsHarness";

beforeEach(() => {
  installNativeBridgeMock({ platform: "web" });
  vi.stubGlobal(
    "fetch",
    vi.fn(async () => jsonResponse({ data: [] }))
  );
});

afterEach(() => {
  vi.unstubAllGlobals();
});

const setting = (id: string) => {
  const row = document.querySelector<HTMLElement>(`[data-setting-id="${id}"]`);
  if (!row) throw new Error(`no setting ${id}`);
  return within(row);
};

function teamOverview(
  role: TeamOrgRole,
  patch: { soleOwner?: boolean; sso?: boolean; overSeats?: boolean } = {}
): TeamAdminOverview {
  const admin = role !== "member";
  return {
    workspace_id: "ws_team",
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
      owner_count: patch.soleOwner ? 1 : 2,
      admin_count: 1,
      billing_tier: "managed",
      billing_available: true,
      subscription_active: true,
      seat_limit: patch.overSeats ? 2 : 10,
      cft_dashboard_url: "https://teams.example.com/login?o=acme",
    },
    seats: {
      seat_consumption_rule: "org_membership",
      purchased_seats: patch.overSeats ? 2 : 10,
      directory_member_count: 3,
      occupied_seats: 3,
      remaining_seats: patch.overSeats ? 0 : 7,
      over_purchased_seats: patch.overSeats ?? false,
      active_bindings_count: 2,
      pending_bindings_count: 1,
    },
    permissions: {
      my_role: role,
      capabilities: {
        can_update_org: admin,
        can_manage_members: admin,
        can_manage_models: admin,
        can_leave_org: !patch.soleOwner,
        is_sole_owner: patch.soleOwner ?? false,
      },
      model_policy: admin
        ? { allowed_models: [], default_router_model: null, default_task_model: null }
        : null,
      department_count: admin ? 2 : null,
      search_grant_count: admin ? 0 : null,
    },
    security: admin
      ? {
          sso_enabled: patch.sso ?? false,
          provider: patch.sso ? "oidc" : null,
          allowed_domains: patch.sso ? ["example.com"] : [],
          default_role: patch.sso ? "member" : null,
          client_secret_configured: patch.sso ?? false,
          last_verified_at: null,
          cft_security_url: "https://teams.example.com/login?o=acme&sso",
        }
      : { sso_enabled: patch.sso ?? false },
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

const team: {
  id: string;
  groupId: string;
  name: string;
  kind: "team";
  orgId: string;
  orgName: string;
  orgRole?: TeamOrgRole;
} = {
  id: "ws_team",
  groupId: "grp_team",
  name: "Acme",
  kind: "team",
  orgId: "org_acme",
  orgName: "Acme",
};
const personal = {
  id: "ws_personal",
  groupId: "grp_personal",
  name: "Personal",
  kind: "standard" as const,
};

function members(page: Partial<TeamAdminMemberPage> = {}): TeamAdminMembersValue {
  return {
    status: "ready",
    workspace: "ws_team",
    error: null,
    page: {
      view: "admin",
      members: [
        {
          bft_user_id: "u_lin",
          name: "Lin",
          email: "lin@example.com",
          role: "owner",
          joined_at: null,
          is_self: true,
        },
        {
          bft_user_id: "u_ada",
          name: "Ada",
          email: "ada@example.com",
          role: "member",
          joined_at: null,
          is_self: false,
        },
      ],
      total: 2,
      limit: 20,
      offset: 0,
      next_offset: null,
      query: null,
      ...page,
    },
  };
}

const sidebar = () => screen.getByRole("complementary", { name: "Settings sections" });
const orgGeneral = () =>
  within(sidebar()).getAllByRole("button", { name: "General" }).at(-1)!;

function TeamGroupHarness() {
  const [activeCategoryId, setActiveCategoryId] = useState<string>(
    teamCategoryIds.general
  );
  const group = useTeamWorkspaceSettingsGroup({
    activeCategoryId,
    openCategory: setActiveCategoryId,
  });
  return (
    <SettingsGroups
      activeCategoryId={activeCategoryId}
      groups={group ? [group] : []}
      onActiveCategoryChange={setActiveCategoryId}
    />
  );
}

function TeamChannelsPage() {
  return (
    <SettingsCategory
      category={useChannelsCategory({ active: true, personalChannels: false })}
    />
  );
}

function makeTeamCore({
  overview,
  active = team,
  calls = () => null,
  page = () => members(),
  topics = {},
  subscribe,
}: {
  overview?: TeamAdminOverview;
  active?: typeof team | typeof personal;
  calls?: (name: string, params: unknown) => unknown;
  page?: (topic: Record<string, unknown>) => TeamAdminMembersValue;
  topics?: Record<string, unknown>;
  subscribe?: (topic: Record<string, unknown>) => void;
}) {
  const core = createScriptedCore({
    ...(subscribe ? { onSubscribe: subscribe } : {}),
    values: (topic) => {
      switch (topic.topic) {
        case "workspace":
          return { status: "ready", selected: true, workspace: active };
        case "workspaces":
          return {
            status: "ready",
            activeWorkspaceId: active.id,
            workspaces: [personal, team],
          };
        case "teamAdmin":
          return {
            status: overview ? "ready" : "loading",
            workspace: "ws_team",
            overview: overview ?? null,
            error: null,
          } satisfies TeamAdminValue;
        case "teamAdminMembers":
          return page(topic);
        case "locationSharing":
          return { enabled: false };
        default:
          return topics[String(topic.topic)];
      }
    },
    calls: (name, params) =>
      name === "systemFiles.instructions"
        ? { content: "", hash: "h0" }
        : calls(name, params),
  });
  const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime });
  return { core, user };
}

function teamSettings(options: Parameters<typeof makeTeamCore>[0]) {
  const result = makeTeamCore(options);
  render(<WebSettings core={result.core} />);
  return result;
}

function teamGroupSettings(options: Parameters<typeof makeTeamCore>[0]) {
  const result = makeTeamCore(options);
  render(result.core.wrap(<TeamGroupHarness />));
  return result;
}

function teamChannelsSettings(options: Parameters<typeof makeTeamCore>[0]) {
  const result = makeTeamCore(options);
  render(result.core.wrap(<TeamChannelsPage />));
  return result;
}

describe("Settings › Team Workspace", () => {
  it("adds the organization group in a Team Workspace, keeps local-computer pages, and leaves out personal-billing and voice pages", async () => {
    teamSettings({ overview: teamOverview("owner") });
    await flush();
    // The org-wide pages are named for the organization; the member's own copy of the workspace is "Your workspace".
    expect(within(sidebar()).getByText("Organization (Acme)")).toBeVisible();
    expect(within(sidebar()).getByText("Your workspace")).toBeVisible();
    expect(within(sidebar()).queryByText(/^Current workspace/)).toBeNull();
    // The member's own Account & General group comes first, the organization's pages after it.
    const text = sidebar().textContent ?? "";
    expect(text.indexOf("Account & General")).toBeGreaterThanOrEqual(0);
    expect(text.indexOf("Account & General")).toBeLessThan(
      text.indexOf("Organization (Acme)")
    );
    const names = within(sidebar())
      .getAllByRole("button")
      .map((button) => button.textContent);
    const start = names.indexOf("Members") - 1;
    expect(names.slice(start, start + 7)).toEqual([
      "General",
      "Members",
      "Permissions",
      "Security",
      "Plugins",
      "MCP",
      "Usage",
    ]);
    // Local-computer pages stay available in a Team Workspace; personal AI accounts, personal billing, and voice stay out.
    for (const shown of ["Devices", "Tailscale"])
      expect(within(sidebar()).getByRole("button", { name: shown })).toBeVisible();
    for (const hidden of ["Model & API", "Usage & billing", "Voice", "Shared tasks"])
      expect(within(sidebar()).queryByRole("button", { name: hidden })).toBeNull();
  });

  it("keeps the standard personal sidebar layout in a personal workspace even with a team workspace", async () => {
    teamSettings({ active: personal });
    await flush();
    const nav = within(sidebar());
    expect(nav.queryByText(/^Organization/)).toBeNull();
    expect(nav.queryByText("Account & General")).toBeNull();
    expect(nav.queryByText(/^Current workspace/)).toBeNull();
    expect(nav.queryByText("Your workspace")).toBeNull();
    expect(nav.queryByRole("button", { name: "Members" })).toBeNull();
    for (const group of [
      "Preferences",
      "Work",
      "System",
      "Archived",
      "Shared",
      "Advanced",
    ]) {
      expect(nav.getByText(group)).toBeVisible();
    }
    const text = sidebar().textContent ?? "";
    expect(text.indexOf("Preferences")).toBeLessThan(text.indexOf("Usage & billing"));
    expect(text.indexOf("Usage & billing")).toBeLessThan(text.indexOf("Work"));
    expect(text.indexOf("Work")).toBeLessThan(text.indexOf("Model & API"));
    expect(text.indexOf("System")).toBeLessThan(text.indexOf("Voice"));
    expect(text.indexOf("Archived")).toBeLessThan(text.indexOf("Archived tasks"));
    expect(text.indexOf("Shared")).toBeLessThan(text.indexOf("Shared tasks"));
    expect(text.indexOf("Advanced")).toBeLessThan(text.indexOf("Inbound API"));
    expect(text.indexOf("Advanced")).toBeLessThan(text.indexOf("Devices"));
    expect(text.indexOf("Advanced")).toBeLessThan(text.indexOf("Tailscale"));
    // Multi-workspace scope notes on General still clarify they apply only to Personal.
    expect(
      setting("replies.style").getByText(/Applies only to Personal\./)
    ).toBeVisible();
    expect(
      setting("router.instructions").getByText(/Applies only to Personal\./)
    ).toBeVisible();
  });

  it("lets an owner edit the org and shows a member the same facts read-only", async () => {
    const owner = teamGroupSettings({ overview: teamOverview("owner") });
    await flush();
    await owner.user.click(orgGeneral());
    await flush();
    expect(
      setting("team.general.name").getByRole("button", { name: "Edit name: Acme" })
    ).toBeVisible();
    expect(setting("team.general.slug").getByText("comma.surf/acme")).toBeVisible();
    expect(setting("team.general.role").getByText("Owner")).toBeVisible();
    expect(screen.getByRole("button", { name: "Open console" })).toBeVisible();
    expect(
      setting("team.general.icon").getByRole("button", { name: "Upload" })
    ).toBeEnabled();
  });

  it("puts the SSO setup on the SSO row for an admin, with the domains listed in full", async () => {
    const open = vi.spyOn(window, "open").mockReturnValue(null);
    const { user } = teamGroupSettings({
      overview: teamOverview("admin", { sso: true }),
    });
    await flush();
    await user.click(within(sidebar()).getByRole("button", { name: "Security" }));
    await flush();
    expect(setting("team.security.sso").getByText("On")).toBeVisible();
    await user.click(
      setting("team.security.sso").getByRole("button", { name: "Manage" })
    );
    expect(open).toHaveBeenCalledWith(
      "https://teams.example.com/login?o=acme&sso",
      "_blank",
      "noopener,noreferrer"
    );
    expect(setting("team.security.sso.domains").getByText("example.com")).toBeVisible();
    expect(screen.queryByText("Roles")).toBeNull();
    expect(screen.queryByRole("button", { name: "Open console" })).toBeNull();
  });

  it("shows a member the org read-only", async () => {
    const member = teamGroupSettings({ overview: teamOverview("member") });
    await flush();
    await member.user.click(orgGeneral());
    await flush();
    expect(setting("team.general.name").queryByRole("button")).toBeNull();
    expect(setting("team.general.name").getByText("Acme")).toBeVisible();
    expect(setting("team.general.icon").queryByRole("button")).toBeNull();
    expect(screen.getByText("Only owners and admins can edit.")).toBeVisible();
    await member.user.click(
      within(sidebar()).getByRole("button", { name: "Security" })
    );
    await flush();
    expect(setting("team.security.sso").getByText("Off")).toBeVisible();
    expect(setting("team.security.sso").queryByRole("button")).toBeNull();
    expect(
      document.querySelector('[data-setting-id="team.security.sso.secret"]')
    ).toBeNull();
  });

  it("says a taken team URL is taken before it is saved", async () => {
    const { user, core } = teamGroupSettings({
      overview: teamOverview("owner"),
      calls: (name, params) =>
        name === "teamAdmin.checkSlug"
          ? {
              slug: (params as { slug: string }).slug,
              available: false,
              reason: "taken",
            }
          : null,
    });
    await flush();
    await user.click(orgGeneral());
    await flush();
    await user.click(
      setting("team.general.slug").getByRole("button", {
        name: "Edit team URL: comma.surf/acme",
      })
    );
    const dialog = await screen.findByRole("dialog");
    expect(within(dialog).getByText("comma.surf/")).toBeVisible();
    const input = within(dialog).getByRole("textbox", { name: "Team URL" });
    await user.clear(input);
    await user.type(input, "Globex");
    await advance(400);
    expect(core.sentTo("teamAdmin.checkSlug")).toEqual([{ slug: "globex" }]);
    expect(
      within(dialog).getByText("Another organization uses this address.")
    ).toBeVisible();
    expect(within(dialog).getByRole("button", { name: /Save/ })).toBeDisabled();
  });

  it("explains leaving, and sends an owner the server finds to be the only one to Members", async () => {
    const { user, core } = teamGroupSettings({
      overview: teamOverview("owner"),
      calls: (name) => {
        if (name === "teamAdmin.leave")
          throw Object.assign(new Error("sole owner"), {
            code: "sole_owner_must_transfer",
            status: 409,
          });
        return null;
      },
    });
    await flush();
    await user.click(orgGeneral());
    await flush();
    await user.click(
      setting("team.general.leave").getByRole("button", { name: "Leave workspace" })
    );
    const dialog = await screen.findByRole("dialog");
    expect(within(dialog).getByText("Leave team workspace?")).toBeVisible();
    expect(
      within(dialog).getByText(/Your tasks, files and history stay with Acme/)
    ).toBeVisible();
    await user.click(within(dialog).getByRole("button", { name: /^Leave/ }));
    await flush();
    expect(core.sentTo("teamAdmin.leave")).toEqual([{ workspace: "ws_team" }]);
    const blocked = await screen.findByRole("dialog");
    expect(within(blocked).getByText("Transfer ownership first")).toBeVisible();
    await user.click(within(blocked).getByRole("button", { name: /Go to Members/ }));
    await flush();
    expect(screen.queryByText("Transfer ownership first")).toBeNull();
    expect(screen.getByText("3 of 10 seats")).toBeVisible();
    expect(memberRow("Lin").getByText("Lin (You)")).toBeVisible();
  });

  it("offers the only owner a hand-over to Members in place of Leave", async () => {
    const { user, core } = teamGroupSettings({
      overview: teamOverview("owner", { soleOwner: true }),
    });
    await flush();
    await user.click(orgGeneral());
    await flush();
    expect(
      setting("team.general.leave").queryByRole("button", { name: "Leave workspace" })
    ).toBeNull();
    await user.click(
      setting("team.general.leave").getByRole("button", { name: "Transfer ownership" })
    );
    await flush();
    expect(screen.queryByText("Transfer ownership first")).toBeNull();
    expect(screen.getByText("3 of 10 seats")).toBeVisible();
    expect(core.sentTo("teamAdmin.leave")).toEqual([]);
  });
});

const M = 1_000_000;

const binding = (status: string) => ({
  binding_id: `b_${status}`,
  binding_status: status,
  binding_version: 1,
  comma_email: null,
  team_workspace_id: null,
});

function adminRows(viewer: TeamOrgRole): TeamAdminMember[] {
  return [
    {
      bft_user_id: "u_lin",
      name: "Lin",
      email: "lin@example.com",
      role: viewer,
      joined_at: null,
      is_self: true,
      binding: binding("active"),
      usage: {
        cap_credits: 50 * M,
        cap_is_custom: false,
        monthly_used_credits: 12_500_000,
        remaining_credits: 37_500_000,
      },
    },
    {
      bft_user_id: "u_ada",
      name: "Ada",
      email: "ada@example.com",
      role: viewer === "owner" ? "admin" : "owner",
      joined_at: null,
      is_self: false,
      binding: binding("active"),
      usage: {
        cap_credits: 120 * M,
        cap_is_custom: true,
        monthly_used_credits: 38_420_000,
        remaining_credits: 81_580_000,
      },
    },
    {
      bft_user_id: "u_bo",
      name: "Bo",
      email: "bo@example.com",
      role: "member",
      joined_at: null,
      is_self: false,
      binding: binding("active"),
      usage: {
        cap_credits: 20 * M,
        cap_is_custom: true,
        monthly_used_credits: 4 * M,
        remaining_credits: 16 * M,
      },
    },
  ];
}

const adminPage = (viewer: TeamOrgRole) => () =>
  members({ members: adminRows(viewer), total: 3 });

const memberDirectory = () =>
  within(screen.getByRole("table", { name: "Member list" }));
const memberRow = (name: string) =>
  within(memberDirectory().getByRole("row", { name: new RegExp(name) }));

async function openMembers(user: ReturnType<typeof userEvent.setup>) {
  await flush();
  await user.click(
    within(sidebar()).getAllByRole("button", { name: "Members" }).at(-1)!
  );
  await flush();
}

async function memberMenu(
  user: ReturnType<typeof userEvent.setup>,
  name: string
): Promise<string[]> {
  await user.click(screen.getByRole("button", { name: `Actions for ${name}` }));
  return screen.getAllByRole("menuitem").map((item) => item.textContent ?? "");
}

/** A seat change whose outcome the server does not know yet (503). */
const seatChangeUnknown = () => {
  throw Object.assign(new Error("team_seat_change_unknown"), {
    code: "team_seat_change_unknown",
    status: 503,
    detail: { operation_key: "x" },
  });
};

const writeError = (code: string) => () => {
  throw Object.assign(new Error(code), { code, status: 409 });
};

describe("Settings › Team Workspace › Members", () => {
  it("shows the seat count, warns an admin past the bought seats, and states usage on one line", async () => {
    const { user } = teamGroupSettings({
      overview: teamOverview("owner", { overSeats: true }),
      page: adminPage("owner"),
    });
    await openMembers(user);
    expect(screen.getByText("3 of 2 seats")).toBeVisible();
    expect(screen.queryByText("Seats left")).toBeNull();
    expect(
      screen.getByText("More members than purchased seats. Add seats in the console.")
    ).toBeVisible();
    expect(screen.getByRole("button", { name: "Open console" })).toBeVisible();
    expect(
      memberDirectory()
        .getAllByRole("columnheader")
        .map((column) => column.textContent)
    ).toEqual(["Name", "Role", "Monthly usage", "Actions"]);
    expect(memberRow("Lin").getByText("12,500 credits / 50,000 credits")).toBeVisible();
    expect(memberRow("Bo").getByText("4,000 credits / 20,000 credits")).toBeVisible();
    expect(memberRow("Lin").queryByText("Custom")).toBeNull();
    expect(memberRow("Ada").getByText("Custom")).toBeVisible();
  });

  it("shows no seat count for an org without purchased seats", async () => {
    const overview = teamOverview("owner");
    const { user } = teamGroupSettings({
      overview: {
        ...overview,
        general: { ...overview.general, billing_tier: "self_serve", seat_limit: null },
        seats: {
          ...overview.seats,
          purchased_seats: 0,
          remaining_seats: null,
          over_purchased_seats: false,
        },
      },
      page: adminPage("owner"),
    });
    await openMembers(user);
    expect(memberRow("Lin").getByText("12,500 credits / 50,000 credits")).toBeVisible();
    expect(screen.queryByText(/ of \d+ seats$/u)).toBeNull();
    expect(screen.getByRole("button", { name: /Invite/ })).toBeVisible();
  });

  it("shows a member the directory with join dates and the seat count, with nothing to manage", async () => {
    const { user } = teamGroupSettings({
      overview: teamOverview("member", { overSeats: true }),
      page: () => {
        const page = members();
        page.page!.members[1] = {
          ...page.page!.members[1]!,
          joined_at: "2025-03-14T09:00:00Z",
        };
        return page;
      },
    });
    await openMembers(user);
    expect(screen.getByText("3 of 2 seats")).toBeVisible();
    expect(
      screen.queryByText("More members than purchased seats. Add seats in the console.")
    ).toBeNull();
    expect(
      memberDirectory()
        .getAllByRole("columnheader")
        .map((column) => column.textContent)
    ).toEqual(["Name", "Role", "Joined"]);
    expect(memberDirectory().getByRole("row", { name: /^Members\s*2$/ })).toBeVisible();
    expect(memberRow("Ada").getByText("Member")).toBeVisible();
    expect(memberRow("Ada").getByText("Mar 2025")).toBeVisible();
    expect(screen.queryByRole("button", { name: /Invite/ })).toBeNull();
    expect(screen.queryByRole("button", { name: /Actions for/ })).toBeNull();
  });

  it("shows a member's avatar where the row names one, and initials where it does not", async () => {
    const ada = {
      source: "colleague-avatar",
      workspace: "ws_team",
      colleague: "ws_ada",
      revision: "avt_ada",
    } as const;
    vi.spyOn(URL, "createObjectURL").mockReturnValue("blob:ada");
    const read = vi.fn((_source: unknown) => ({
      bytes: new Uint8Array([1]),
      type: "image/png",
    }));
    const { user } = teamGroupSettings({
      overview: teamOverview("member"),
      calls: (name, params) => (name === "files.read" ? read(params) : null),
      page: () => {
        const page = members();
        page.page!.members[1] = { ...page.page!.members[1]!, avatar: ada };
        return page;
      },
    });
    await openMembers(user);
    await flush();
    expect(read).toHaveBeenCalledWith(ada);
    const adaRow = memberDirectory().getByRole("row", { name: /Ada/ });
    expect(adaRow.querySelector("img")?.getAttribute("src")).toBe("blob:ada");
    const linRow = memberDirectory().getByRole("row", { name: /Lin/ });
    expect(linRow.querySelector("img")).toBeNull();
    expect(within(linRow).getByText("L")).toBeVisible();
  });

  it("says when the directory could not be read, and reads it again", async () => {
    const { user, core } = teamGroupSettings({
      overview: teamOverview("owner"),
      page: () => ({
        status: "error",
        workspace: "ws_team",
        page: null,
        error: "failed",
      }),
    });
    await openMembers(user);
    expect(screen.getByText("Couldn’t load members. Try again.")).toBeVisible();
    const before = core.sentTo("teamAdmin.refresh").length;
    await user.click(screen.getByRole("button", { name: "Try again" }));
    await flush();
    expect(core.sentTo("teamAdmin.refresh").slice(before)).toEqual([
      { workspace: "ws_team" },
    ]);
  });

  it("searches the directory once typing pauses, from its first page", async () => {
    const reads = new Set<string>();
    const { user } = teamGroupSettings({
      overview: teamOverview("owner"),
      page: (topic) => {
        reads.add(`${String(topic.offset ?? 0)} ${String(topic.query ?? "")}`.trim());
        return members({
          next_offset: topic.query ? null : 20,
          offset: Number(topic.offset ?? 0),
          total: 45,
        });
      },
    });
    await openMembers(user);
    await user.click(screen.getByRole("button", { name: "Next" }));
    await flush();
    expect([...reads]).toEqual(["0", "20"]);
    await user.type(
      screen.getByRole("searchbox", { name: "Search by name or email" }),
      "ada"
    );
    expect([...reads]).toEqual(["0", "20"]);
    await advance(300);
    expect([...reads]).toEqual(["0", "20", "0 ada"]);
    expect(screen.queryByRole("button", { name: "Next" })).toBeNull();
  });

  it("groups the shown page under workspace status bars and keeps pagination", async () => {
    const reads = new Set<number>();
    const rows = adminRows("owner");
    const firstPage = [
      rows[0]!,
      rows[1]!,
      { ...rows[2]!, binding: binding("pending_acceptance") },
    ];
    const paused = {
      ...rows[2]!,
      bft_user_id: "u_kai",
      name: "Kai",
      binding: binding("suspended"),
    };
    const { user } = teamGroupSettings({
      overview: teamOverview("owner"),
      page: (topic) => {
        const offset = Number(topic.offset ?? 0);
        reads.add(offset);
        return members({
          members: offset ? [paused] : firstPage,
          total: 4,
          offset,
          next_offset: offset ? null : 3,
        });
      },
    });
    await openMembers(user);
    const bars = () =>
      memberDirectory()
        .getAllByRole("row")
        .filter((row) => within(row).queryAllByRole("cell").length === 1)
        .map((row) => row.textContent);
    expect(bars()).toEqual(["Active2", "Invited1"]);
    expect(screen.queryByRole("button", { name: /Filter/ })).toBeNull();

    await user.click(screen.getByRole("button", { name: "Next" }));
    await flush();
    expect([...reads]).toEqual([0, 3]);
    expect(bars()).toEqual(["Paused1"]);
  });

  /** A self-serve org that sells its own seats, as an owner sees it. */
  function seatOverview(seat: {
    status: string | null;
    paid: number;
    limit: number;
    occupied: number;
    pending?: { target: number; key: string };
  }): TeamAdminOverview {
    const overview = teamOverview("owner");
    return {
      ...overview,
      general: {
        ...overview.general,
        billing_tier: "self_serve",
        seat_limit: seat.limit,
      },
      seats: {
        ...overview.seats,
        purchased_seats: seat.paid,
        seat_limit: seat.limit,
        occupied_seats: seat.occupied,
        directory_member_count: seat.occupied,
        remaining_seats: Math.max(seat.limit - seat.occupied, 0),
        over_purchased_seats: seat.occupied > seat.limit,
        pending_target: seat.pending?.target ?? null,
        pending_operation_key: seat.pending?.key ?? null,
      },
      permissions: {
        ...overview.permissions,
        capabilities: {
          ...overview.permissions.capabilities,
          can_invite: seat.occupied < seat.limit,
          can_manage_seats: true,
          can_topup: false,
        },
      },
      usage: {
        ...overview.usage,
        billing_tier: "self_serve",
        seat_subscription_status: seat.status,
        can_topup: false,
      },
    };
  }

  it("has an org without seats buy its first seats through Stripe checkout", async () => {
    const open = vi.spyOn(window, "open").mockReturnValue({
      opener: null,
      location: { href: "" },
      close: vi.fn(),
    } as never);
    const { user, core } = teamGroupSettings({
      overview: seatOverview({ status: null, paid: 0, limit: 0, occupied: 1 }),
      page: adminPage("owner"),
      calls: (name) =>
        name === "teamAdmin.seatCheckout"
          ? { url: "https://checkout.stripe.com/c/seats" }
          : null,
    });
    await openMembers(user);
    expect(setting("team.members.seats.none").getByText("No seats yet")).toBeVisible();
    // A full org adds seats where it would invite.
    expect(screen.queryByRole("button", { name: /Invite/ })).toBeNull();
    await user.click(
      setting("team.members.seats.none").getByRole("button", { name: "Buy seats" })
    );
    const dialog = await screen.findByRole("dialog", { name: "Buy seats" });
    expect(within(dialog).getByRole("textbox", { name: "Seats" })).toHaveValue("1");
    expect(
      within(dialog).getByText(
        "Total: $80 per month + tax. Stripe checkout opens in your browser."
      )
    ).toBeVisible();
    await user.click(
      within(dialog).getByRole("button", { name: "Continue to checkout" })
    );
    await flush();
    expect(core.sentTo("teamAdmin.seatCheckout")).toEqual([
      { workspace: "ws_team", quantity: 1 },
    ]);
    expect(open).toHaveBeenCalledWith("about:blank", "_blank");
    open.mockRestore();
  });

  it("adds seats with a key kept for a retry, and keeps the seats under the members", async () => {
    let answer: () => unknown = seatChangeUnknown;
    const { user, core } = teamGroupSettings({
      overview: seatOverview({ status: "active", paid: 3, limit: 3, occupied: 3 }),
      page: adminPage("owner"),
      calls: (name) => (name === "teamAdmin.changeSeats" ? answer() : null),
    });
    await openMembers(user);
    expect(setting("team.members.seats.used").getByText("3 of 3 seats")).toBeVisible();
    expect(
      screen.getByText("All seats are taken. Add seats before you invite more members.")
    ).toBeVisible();
    await user.click(screen.getByRole("button", { name: "Add seats" }));
    const dialog = await screen.findByRole("dialog", { name: "Change seats" });
    const field = within(dialog).getByRole("textbox", { name: "Seats" });
    expect(field).toHaveValue("4");
    expect(
      within(dialog).getByText(/^Seats added now: 1\. Today you pay about \$/u)
    ).toBeVisible();

    await user.click(within(dialog).getByRole("button", { name: "Change seats" }));
    await flush();
    expect(
      within(dialog).getByText(
        "The seat change is still being confirmed. Try again to check it: you are not charged twice."
      )
    ).toBeVisible();
    answer = () => ({ operation_key: "x", quantity: 3, pending: true });
    await user.click(within(dialog).getByRole("button", { name: "Change seats" }));
    await flush();
    const sent = core.sentTo("teamAdmin.changeSeats") as {
      quantity: number;
      operationKey: string;
    }[];
    expect(sent.map((p) => p.quantity)).toEqual([4, 4]);
    expect(sent[0]!.operationKey).toMatch(/^[A-Za-z0-9_-]{8,100}$/u);
    // The same intent tried again is the same key.
    expect(sent[1]!.operationKey).toBe(sent[0]!.operationKey);
    await advance(1_000);
    expect(screen.queryByRole("dialog", { name: "Change seats" })).toBeNull();

    // Fewer seats than members is refused before it is sent.
    await user.click(
      setting("team.members.seats.used").getByRole("button", { name: "Change seats" })
    );
    const again = await screen.findByRole("dialog", { name: "Change seats" });
    await user.clear(within(again).getByRole("textbox", { name: "Seats" }));
    await user.type(within(again).getByRole("textbox", { name: "Seats" }), "2");
    expect(
      within(again).getByText("Choose at least 3: one seat for each member.")
    ).toBeVisible();
    expect(within(again).getByRole("button", { name: "Change seats" })).toBeDisabled();
  });

  it("shows an increase waiting for payment and checks it with the same key", async () => {
    const { user, core } = teamGroupSettings({
      overview: seatOverview({
        status: "active",
        paid: 3,
        limit: 3,
        occupied: 2,
        pending: { target: 5, key: "seats-pending-key" },
      }),
      page: adminPage("owner"),
      calls: (name) =>
        name === "teamAdmin.changeSeats"
          ? { operation_key: "seats-pending-key", quantity: 5, pending: false }
          : null,
    });
    await openMembers(user);
    const pending = setting("team.members.seats.pending");
    expect(pending.getByText("Seats after payment: 5")).toBeVisible();
    expect(pending.getByText("Awaiting payment")).toBeVisible();
    // No second change while one waits.
    expect(
      setting("team.members.seats.used").queryByRole("button", { name: "Change seats" })
    ).toBeNull();
    await user.click(pending.getByRole("button", { name: "Check status" }));
    await flush();
    expect(core.sentTo("teamAdmin.changeSeats")).toEqual([
      { workspace: "ws_team", quantity: 5, operationKey: "seats-pending-key" },
    ]);
  });

  it("starts a change from the seats in effect after a decrease, and charges only what is above the seats paid", async () => {
    // Paid 3 this period, decreased to 1 (the limit narrows at once), one member.
    const { user } = teamGroupSettings({
      overview: seatOverview({ status: "active", paid: 3, limit: 1, occupied: 1 }),
      page: adminPage("owner"),
    });
    await openMembers(user);
    expect(setting("team.members.seats.used").getByText("1 of 1 seats")).toBeVisible();
    // Full: Add seats opens at one more than the seats in effect.
    await user.click(screen.getByRole("button", { name: "Add seats" }));
    const dialog = await screen.findByRole("dialog", { name: "Change seats" });
    const field = within(dialog).getByRole("textbox", { name: "Seats" });
    expect(field).toHaveValue("2");
    // Back up to seats paid this period: nothing charged today.
    const restore =
      "No charge today: these seats are paid for this period. From the next renewal: $160 per month + tax.";
    expect(within(dialog).getByText(restore)).toBeVisible();
    expect(within(dialog).getByRole("button", { name: "Change seats" })).toBeEnabled();
    await user.clear(field);
    await user.type(field, "3");
    expect(
      within(dialog).getByText(
        "No charge today: these seats are paid for this period. From the next renewal: $240 per month + tax."
      )
    ).toBeVisible();
    expect(within(dialog).getByRole("button", { name: "Change seats" })).toBeEnabled();
    // Above the seats paid: only those above are charged today.
    await user.clear(field);
    await user.type(field, "4");
    expect(
      within(dialog).getByText(/^Seats added now: 1\. Today you pay about /u)
    ).toBeVisible();
    // The seats in effect: nothing to change.
    await user.clear(field);
    await user.type(field, "1");
    expect(within(dialog).getByRole("button", { name: "Change seats" })).toBeDisabled();
  });

  it("takes no other change while one is under way, and checks any change under its own key", async () => {
    const { user, core } = teamGroupSettings({
      overview: seatOverview({
        status: "active",
        paid: 3,
        limit: 2,
        occupied: 2,
        pending: { target: 2, key: "seats-decrease-0001" },
      }),
      page: adminPage("owner"),
      calls: (name) =>
        name === "teamAdmin.changeSeats"
          ? { operation_key: "seats-decrease-0001", quantity: 2, pending: false }
          : null,
    });
    await openMembers(user);
    // Full and a change under way: Add seats waits for it.
    expect(screen.getByRole("button", { name: "Add seats" })).toBeDisabled();
    const pending = setting("team.members.seats.pending");
    expect(pending.getByText("Changing seats to 2")).toBeVisible();
    expect(pending.getByText("Not confirmed")).toBeVisible();
    await user.click(pending.getByRole("button", { name: "Check status" }));
    await flush();
    expect(core.sentTo("teamAdmin.changeSeats")).toEqual([
      { workspace: "ws_team", quantity: 2, operationKey: "seats-decrease-0001" },
    ]);
  });

  it("keeps a change's key only while its outcome is unknown: settled under the server's key, a new count and back take new keys", async () => {
    let answer: (params: unknown) => unknown = seatChangeUnknown;
    const { user, core } = teamGroupSettings({
      overview: seatOverview({ status: "active", paid: 3, limit: 3, occupied: 2 }),
      page: adminPage("owner"),
      calls: (name, params) =>
        name === "teamAdmin.changeSeats" ? answer(params) : null,
    });
    await openMembers(user);
    const change = async (to: string) => {
      await user.click(
        setting("team.members.seats.used").getByRole("button", { name: "Change seats" })
      );
      const dialog = await screen.findByRole("dialog", { name: "Change seats" });
      const field = within(dialog).getByRole("textbox", { name: "Seats" });
      await user.clear(field);
      await user.type(field, to);
      await user.click(within(dialog).getByRole("button", { name: "Change seats" }));
      await flush();
      await advance(1_000);
    };
    const keys = () =>
      (core.sentTo("teamAdmin.changeSeats") as { operationKey: string }[]).map(
        (p) => p.operationKey
      );
    await change("5");
    // Not known yet: the dialog says so; closed and opened again, the same count keeps its key.
    await user.click(screen.getByRole("button", { name: /^Cancel/u }));
    await advance(1_000);
    await change("5");
    expect(keys()[1]).toBe(keys()[0]);
    await user.click(screen.getByRole("button", { name: /^Cancel/u }));
    await advance(1_000);
    // The server names the change under way: checked under its key, it settles.
    answer = (params) => ({
      operation_key: (params as { operationKey: string }).operationKey,
      quantity: (params as { quantity: number }).quantity,
      pending: false,
    });
    act(() =>
      core.emit("teamAdmin", {
        status: "ready",
        workspace: "ws_team",
        overview: seatOverview({
          status: "active",
          paid: 3,
          limit: 3,
          occupied: 2,
          pending: { target: 5, key: keys()[0]! },
        }),
        error: null,
      })
    );
    await flush();
    await user.click(
      setting("team.members.seats.pending").getByRole("button", {
        name: "Check status",
      })
    );
    await flush();
    expect(keys()[2]).toBe(keys()[0]);
    act(() =>
      core.emit("teamAdmin", {
        status: "ready",
        workspace: "ws_team",
        overview: seatOverview({ status: "active", paid: 5, limit: 5, occupied: 2 }),
        error: null,
      })
    );
    await flush();
    await change("4");
    // Down to 4 from the 5 paid: the limit narrows at once.
    act(() =>
      core.emit("teamAdmin", {
        status: "ready",
        workspace: "ws_team",
        overview: seatOverview({ status: "active", paid: 5, limit: 4, occupied: 2 }),
        error: null,
      })
    );
    await flush();
    await change("5");
    expect(
      (core.sentTo("teamAdmin.changeSeats") as { quantity: number }[]).map(
        (p) => p.quantity
      )
    ).toEqual([5, 5, 5, 4, 5]);
    const [first, , , four, five] = keys();
    expect(five).toMatch(/^[A-Za-z0-9_-]{8,100}$/u);
    expect(four).not.toBe(first);
    expect(five).not.toBe(first);
    expect(five).not.toBe(four);
  });

  it("offers to add seats when an invitation finds every seat taken", async () => {
    const { user } = teamGroupSettings({
      overview: seatOverview({ status: "active", paid: 4, limit: 4, occupied: 3 }),
      page: adminPage("owner"),
      calls: (name) => {
        if (name === "teamAdmin.inviteMember")
          throw Object.assign(new Error("team_seat_limit_reached"), {
            code: "team_seat_limit_reached",
            status: 402,
            detail: { seat_limit: 4, occupied_seats: 4 },
          });
        return null;
      },
    });
    await openMembers(user);
    await user.click(screen.getByRole("button", { name: /Invite/ }));
    const dialog = await screen.findByRole("dialog");
    await user.type(
      within(dialog).getByRole("textbox", { name: "Email" }),
      "bo@example.com"
    );
    await user.click(within(dialog).getByRole("button", { name: /Send invitation/ }));
    await flush();
    expect(
      within(dialog).getByText("All seats are taken. Add seats to invite more members.")
    ).toBeVisible();
    await user.click(within(dialog).getByRole("button", { name: "Add seats" }));
    const seats = await screen.findByRole("dialog", { name: "Change seats" });
    expect(within(seats).getByRole("textbox", { name: "Seats" })).toHaveValue("5");
  });

  it("invites in one step, with role and limit, and words a refusal", async () => {
    const { user, core } = teamGroupSettings({
      overview: teamOverview("owner"),
      page: adminPage("owner"),
      calls: (name) =>
        name === "teamAdmin.inviteMember" ? writeError("already_member")() : null,
    });
    await openMembers(user);
    await user.click(screen.getByRole("button", { name: /Invite/ }));
    const dialog = await screen.findByRole("dialog");
    await user.type(
      within(dialog).getByRole("textbox", { name: "Email" }),
      "bo@example.com"
    );
    await user.click(within(dialog).getByRole("button", { name: "Admin" }));
    await user.type(
      within(dialog).getByRole("textbox", { name: "Monthly limit (credits)" }),
      "25500"
    );
    await user.click(within(dialog).getByRole("button", { name: /Send invitation/ }));
    await flush();
    expect(core.sentTo("teamAdmin.inviteMember")).toEqual([
      {
        workspace: "ws_team",
        email: "bo@example.com",
        role: "admin",
        capCredits: 25_500_000,
      },
    ]);
    expect(
      within(dialog).getByText(
        "This person is already a member with another role. Change their role in the list."
      )
    ).toBeVisible();
  });

  it("lets an admin invite only members and manage only members", async () => {
    const { user, core } = teamGroupSettings({
      overview: teamOverview("admin"),
      page: adminPage("admin"),
    });
    await openMembers(user);
    // An owner's row has no menu for an admin; a member's has no role changes.
    expect(screen.queryByRole("button", { name: "Actions for Ada" })).toBeNull();
    expect(await memberMenu(user, "Bo")).toEqual([
      "Edit monthly limit…",
      "Pause workspace…",
      "Remove from organization…",
    ]);
    await user.keyboard("{Escape}");
    await user.click(screen.getByRole("button", { name: /Invite/ }));
    const dialog = await screen.findByRole("dialog");
    expect(within(dialog).queryByRole("button", { name: "Admin" })).toBeNull();
    await user.type(
      within(dialog).getByRole("textbox", { name: "Email" }),
      "bo@example.com"
    );
    await user.click(within(dialog).getByRole("button", { name: /Send invitation/ }));
    await flush();
    expect(core.sentTo("teamAdmin.inviteMember")).toEqual([
      { workspace: "ws_team", email: "bo@example.com" },
    ]);
  });

  it("confirms making an owner, and keeps the only owner from stepping down", async () => {
    const { user, core } = teamGroupSettings({
      overview: teamOverview("owner", { soleOwner: true }),
      page: adminPage("owner"),
      calls: (name, params) =>
        name === "teamAdmin.updateMemberRole" &&
        (params as { bftUserId: string }).bftUserId === "u_lin"
          ? writeError("last_owner")()
          : {},
    });
    await openMembers(user);
    expect(await memberMenu(user, "Ada")).toEqual([
      "Make owner…",
      "Make member",
      "Edit monthly limit…",
      "Pause workspace…",
      "Remove from organization…",
    ]);
    await user.click(screen.getByRole("menuitem", { name: "Make owner…" }));
    const confirm = await screen.findByRole("dialog");
    expect(within(confirm).getByText("Make owner?")).toBeVisible();
    expect(within(confirm).getByText("ada@example.com")).toBeVisible();
    expect(core.sentTo("teamAdmin.updateMemberRole")).toEqual([]);
    await user.click(within(confirm).getByRole("button", { name: /^Make owner/ }));
    await flush();
    expect(core.sentTo("teamAdmin.updateMemberRole")).toEqual([
      { workspace: "ws_team", bftUserId: "u_ada", role: "owner" },
    ]);
    await advance(500);

    // Their own row: no pause or remove, and stepping down is confirmed, then refused for the last owner.
    expect(await memberMenu(user, "Lin")).toEqual([
      "Make admin",
      "Make member",
      "Edit monthly limit…",
    ]);
    await user.click(screen.getByRole("menuitem", { name: "Make member" }));
    const self = await screen.findByRole("dialog");
    await user.click(within(self).getByRole("button", { name: /^Change role/ }));
    await flush();
    expect(
      within(self).getByText(
        "The organization needs an owner. Make someone else an owner first."
      )
    ).toBeVisible();
  });

  it("sets a monthly limit in dollars, or puts it back to the org default", async () => {
    const { user, core } = teamGroupSettings({
      overview: teamOverview("owner"),
      page: adminPage("owner"),
    });
    await openMembers(user);
    await memberMenu(user, "Bo");
    await user.click(screen.getByRole("menuitem", { name: "Edit monthly limit…" }));
    let dialog = await screen.findByRole("dialog");
    const amount = within(dialog).getByRole("textbox", { name: "Amount (credits)" });
    expect(amount).toHaveValue("20000");
    await user.clear(amount);
    await user.type(amount, "12500x");
    await user.click(within(dialog).getByRole("button", { name: /^Save/ }));
    expect(
      within(dialog).getByText("Enter a credit amount such as 50000 or 12500.")
    ).toBeVisible();
    await user.type(amount, "{Backspace}");
    await user.click(within(dialog).getByRole("button", { name: /^Save/ }));
    await flush();
    expect(core.sentTo("teamAdmin.updateMemberCap")).toEqual([
      { workspace: "ws_team", bftUserId: "u_bo", capCredits: 12_500_000 },
    ]);
    await advance(500);

    await memberMenu(user, "Bo");
    await user.click(screen.getByRole("menuitem", { name: "Edit monthly limit…" }));
    dialog = await screen.findByRole("dialog");
    await user.click(within(dialog).getByRole("button", { name: "Use default" }));
    await flush();
    expect(core.sentTo("teamAdmin.updateMemberCap").at(-1)).toEqual({
      workspace: "ws_team",
      bftUserId: "u_bo",
      resetToDefault: true,
    });
  });

  it("tells pausing a workspace apart from removing the member", async () => {
    const { user, core } = teamGroupSettings({
      overview: teamOverview("owner"),
      page: adminPage("owner"),
    });
    await openMembers(user);
    await memberMenu(user, "Bo");
    await user.click(screen.getByRole("menuitem", { name: "Pause workspace…" }));
    let dialog = await screen.findByRole("dialog");
    expect(
      within(dialog).getByText("They stay in Acme and keep their seat.")
    ).toBeVisible();
    await user.click(within(dialog).getByRole("button", { name: /^Pause/ }));
    await flush();
    expect(core.sentTo("teamAdmin.unbindMember")).toEqual([
      { workspace: "ws_team", bftUserId: "u_bo" },
    ]);
    expect(core.sentTo("teamAdmin.removeMember")).toEqual([]);
    await advance(500);

    await memberMenu(user, "Bo");
    await user.click(
      screen.getByRole("menuitem", { name: "Remove from organization…" })
    );
    dialog = await screen.findByRole("dialog");
    expect(
      within(dialog).getByText(
        "Their company workspace is archived. Its tasks and files stay with Acme."
      )
    ).toBeVisible();
    expect(within(dialog).getByText("Their seat is freed.")).toBeVisible();
    await user.click(within(dialog).getByRole("button", { name: /^Remove/ }));
    await flush();
    expect(core.sentTo("teamAdmin.removeMember")).toEqual([
      { workspace: "ws_team", bftUserId: "u_bo" },
    ]);
  });
});

const mcpServers: McpServersValue = {
  error: null,
  organizationServers: [
    {
      id: "mcp_docs",
      name: "Acme Docs",
      url: "https://docs.example.com/mcp",
      transport: "streamable-http",
      bound: false,
      bound_groups_count: 2,
    },
  ],
  servers: [
    { id: "bind_search", name: "Search", status: "connected", tools: 8 },
    { id: "bind_drive", name: "Drive", status: "needs_authorization", tools: 0 },
  ],
};

describe("Team Workspace Linear", () => {
  // The member's own Team Workspace holds the Linear installation it made, which every colleague who links that
  // Linear organization uses: only an org owner or admin is offered its removal. Unlinking stays the member's.
  const linear = {
    workspace: "ws_team",
    state: {
      configured: true,
      installation: {
        id: "li_1",
        organization_id: "lo_1",
        organization_name: "Acme Linear",
        organization_url_key: "acme",
        installer: true,
        revoked: false,
        installed_at: "2026-11-01T00:00:00Z",
        updated_at: "2026-11-01T00:00:00Z",
      },
      member: {
        id: "lm_1",
        linear_user_id: "lu_1",
        linear_user_name: "Lin",
        linear_user_email: "lin@example.com",
        completion_state_policy: "unchanged",
        linked_at: "2026-11-01T00:00:00Z",
        updated_at: "2026-11-01T00:00:00Z",
      },
      completion_state_policies: ["unchanged", "in_review", "done"],
      workspace_id: "ws_team",
      workspace_name: "Acme",
    },
    attempt: null,
    checks: 0,
    error: false,
    busy: false,
  };

  it.each([
    ["owner", true],
    ["admin", true],
    ["member", false],
  ] as const)(
    "a %s is offered removing Comma from the Linear organization: %s",
    async (role, offered) => {
      const { user } = teamChannelsSettings({
        active: { ...team, orgRole: role },
        topics: { linear },
      });
      await flush();
      await user.click(screen.getByRole("button", { name: "Manage" }));
      expect(screen.getByRole("menuitem", { name: "Disconnect" })).toBeVisible();
      if (offered)
        expect(
          screen.getByRole("menuitem", { name: "Remove from organization" })
        ).toBeVisible();
      else
        expect(
          screen.queryByRole("menuitem", { name: "Remove from organization" })
        ).toBeNull();
    }
  );
});

describe("Team Workspace MCP", () => {
  it.each(["owner", "admin"] as const)(
    "lets an %s add and edit a definition, then confirms its organization-wide removal",
    async (role) => {
      const { core, user } = teamGroupSettings({
        overview: teamOverview(role),
        topics: { mcpServers },
        calls: (name) => (name === "mcpServer.add" ? {} : null),
      });
      await flush();
      await user.click(within(sidebar()).getByRole("button", { name: "MCP" }));
      expect(await screen.findByText("docs.example.com")).toBeVisible();
      expect(setting("team.mcp.org.mcp_docs").getByText("Not enabled")).toBeVisible();
      await user.click(screen.getByRole("button", { name: "Add server" }));
      let dialog = within(
        screen.getByRole("dialog", { name: "Add organization server" })
      );
      await user.type(
        dialog.getByRole("textbox", { name: "Server URL" }),
        "https://mcp.example.com/tools"
      );
      await user.type(
        dialog.getByRole("textbox", { name: "Name (optional)" }),
        "Tools"
      );
      await user.click(dialog.getByRole("button", { name: "Add" }));
      await advance(300);
      expect(core.sentTo("mcpServer.add")).toEqual([
        { workspace: team.id, url: "https://mcp.example.com/tools", name: "Tools" },
      ]);

      const definitionMenu = screen.getByRole("button", {
        name: "Manage organization server Acme Docs",
      });
      await user.click(definitionMenu);
      await user.click(screen.getByRole("menuitem", { name: "Edit" }));
      dialog = within(screen.getByRole("dialog", { name: "Edit organization server" }));
      const name = dialog.getByRole("textbox", { name: "Name" });
      await user.clear(name);
      await user.type(name, "Acme Handbook");
      await user.click(dialog.getByRole("button", { name: "Save" }));
      await advance(300);
      expect(core.sentTo("mcpServer.editDefinition")).toEqual([
        {
          workspace: team.id,
          server: "mcp_docs",
          name: "Acme Handbook",
          url: "https://docs.example.com/mcp",
          transport: "streamable-http",
        },
      ]);

      await user.click(definitionMenu);
      await user.click(screen.getByRole("menuitem", { name: "Delete server" }));
      dialog = within(
        screen.getByRole("dialog", { name: "Delete organization server?" })
      );
      expect(
        dialog.getByText(
          "Acme Docs is used by 2 workspaces. They will be disconnected."
        )
      ).toBeVisible();
      expect(core.sentTo("mcpServer.removeDefinition")).toEqual([]);
      await user.click(dialog.getByRole("button", { name: "Delete" }));
      await flush();
      expect(core.sentTo("mcpServer.removeDefinition")).toEqual([
        { workspace: team.id, server: "mcp_docs" },
      ]);
    }
  );

  it("keeps organization definitions read-only for a member who enables and connects servers in their workspace", async () => {
    const authorization = "https://auth.example.com/mcp";
    const open = vi.spyOn(window, "open").mockReturnValue(null);
    const { core, user } = teamGroupSettings({
      overview: teamOverview("member"),
      topics: { mcpServers },
      calls: (name) =>
        name === "mcpServer.connect" ? { authorizationUrl: authorization } : null,
    });
    await flush();
    await user.click(within(sidebar()).getByRole("button", { name: "MCP" }));
    expect(await screen.findByText("Acme Docs")).toBeVisible();
    expect(screen.queryByRole("button", { name: "Add server" })).toBeNull();
    expect(
      screen.getByText("Only owners and admins can add or change these servers.")
    ).toBeVisible();
    expect(
      screen.queryByRole("button", { name: "Manage organization server Acme Docs" })
    ).toBeNull();
    expect(screen.getByText("8 tools")).toBeVisible();
    expect(
      setting("team.mcp.connection.bind_drive").getByText("Needs sign-in")
    ).toBeVisible();

    await user.click(
      setting("team.mcp.org.mcp_docs").getByRole("button", { name: "Enable" })
    );
    expect(core.sentTo("mcpServer.bind")).toEqual([
      { workspace: team.id, server: "mcp_docs" },
    ]);
    await user.click(
      setting("team.mcp.connection.bind_drive").getByRole("button", { name: "Sign in" })
    );
    await flush();
    expect(core.sentTo("mcpServer.connect")).toEqual([
      { workspace: team.id, server: "bind_drive" },
    ]);
    expect(open).toHaveBeenCalledWith(authorization, "_blank", "noopener,noreferrer");

    await user.click(
      setting("team.mcp.connection.bind_search").getByRole("button", {
        name: "Manage connection to Search",
      })
    );
    await user.click(screen.getByRole("menuitem", { name: "Disconnect" }));
    await flush();
    expect(core.sentTo("mcpServer.remove")).toEqual([
      { workspace: team.id, server: "bind_search" },
    ]);
    expect(core.sentTo("mcpServer.removeDefinition")).toEqual([]);
  });

  it("keeps the other rows live while one server connects", async () => {
    const { core, user } = teamGroupSettings({
      overview: teamOverview("member"),
      topics: { mcpServers },
      calls: (name) =>
        name === "mcpServer.bind" ? new Promise(() => undefined) : null,
    });
    await flush();
    await user.click(within(sidebar()).getByRole("button", { name: "MCP" }));
    const docs = setting("team.mcp.org.mcp_docs");
    await user.click(await docs.findByRole("button", { name: "Enable" }));
    expect(docs.getByRole("status", { name: "Connecting…" })).toBeVisible();
    expect(docs.getByRole("button", { name: "Enable" })).toBeDisabled();

    await user.click(
      setting("team.mcp.connection.bind_drive").getByRole("button", { name: "Sign in" })
    );
    await flush();
    expect(core.sentTo("mcpServer.connect")).toEqual([
      { workspace: team.id, server: "bind_drive" },
    ]);
  });

  it("shows a live 403 inline after an administrator opens the add form", async () => {
    const { user } = teamGroupSettings({
      overview: teamOverview("admin"),
      topics: { mcpServers },
      calls: (name) => {
        if (name === "mcpServer.add")
          throw Object.assign(new Error("role changed"), {
            status: 403,
            code: "owner_or_admin_required",
          });
        return null;
      },
    });
    await flush();
    await user.click(within(sidebar()).getByRole("button", { name: "MCP" }));
    await user.click(await screen.findByRole("button", { name: "Add server" }));
    const dialog = within(
      screen.getByRole("dialog", { name: "Add organization server" })
    );
    await user.type(
      dialog.getByRole("textbox", { name: "Server URL" }),
      "https://mcp.example.com/tools"
    );
    await user.click(dialog.getByRole("button", { name: "Add" }));
    expect(await dialog.findByRole("alert")).toHaveTextContent(
      "Your role can't change this."
    );
  });

  it("keeps workspace connections available when the server has no organization catalog", async () => {
    const { user } = teamGroupSettings({
      overview: teamOverview("owner"),
      topics: { mcpServers: { servers: mcpServers.servers, error: null } },
    });
    await flush();
    await user.click(within(sidebar()).getByRole("button", { name: "MCP" }));
    expect(await screen.findByText("Search")).toBeVisible();
    expect(
      screen.getByRole("button", { name: "Manage connection to Search" })
    ).toBeVisible();
    expect(screen.queryByRole("button", { name: "Add server" })).toBeNull();
  });
});

const row = (id: string, name: string, installed = false) => ({
  id,
  name,
  summary: `Use ${name} in Comma.`,
  category: "Integrations",
  locked: false,
  installed,
  activity: "idle" as const,
  mcps: [],
  skills: [],
});

describe("Team Workspace plugins", () => {
  const plugins: PluginsValue = {
    status: "ready",
    workspace: team.id,
    plugins: [
      { ...row("github", "GitHub", true), toolGroups: true },
      row("notion", "Notion"),
      row("mac-apps", "Mac apps", true),
      row("blender", "Blender"),
      row("stillfail", "still.fail"),
    ],
    installed: ["github"],
    categories: [{ id: "integrations", name: null, plugins: ["notion"] }],
  };
  const pluginToolGroups: PluginToolGroupsValue = {
    groups: [{ id: "issues", name: "Issues", enabled: true }],
    error: null,
    pending: null,
  };

  it("lets a member install, configure and uninstall workspace plugins and respects the Team catalog projection", async () => {
    const subscribe = vi.fn();
    const { core, user } = teamGroupSettings({
      overview: teamOverview("member"),
      topics: { plugins, pluginToolGroups },
      subscribe,
    });
    await flush();
    expect(subscribe).not.toHaveBeenCalledWith(
      expect.objectContaining({ topic: "plugins" })
    );
    expect(subscribe).not.toHaveBeenCalledWith(
      expect.objectContaining({ topic: "mcpServers" })
    );
    await user.click(within(sidebar()).getByRole("button", { name: "Plugins" }));

    expect(await screen.findByText("Notion")).toBeVisible();
    for (const name of ["Mac apps", "Blender", "still.fail"]) {
      expect(screen.queryByText(name)).toBeNull();
    }
    await user.click(
      setting("team.plugins.notion").getByRole("button", { name: "Install" })
    );
    expect(core.sentTo("plugin.install")).toEqual([
      { workspace: team.id, plugin: "notion" },
    ]);

    await user.click(
      setting("team.plugins.github").getByRole("button", { name: "Manage" })
    );
    await user.click(await screen.findByLabelText("Turn Issues on or off"));
    expect(core.sentTo("plugin.toolGroup.set")).toEqual([
      { workspace: team.id, plugin: "github", group: "issues", enabled: false },
    ]);
    await user.click(screen.getByRole("button", { name: "Uninstall" }));
    expect(core.sentTo("plugin.uninstall")).toEqual([
      { workspace: team.id, plugin: "github" },
    ]);
  });

  it("shows an empty catalog as empty lists", async () => {
    const { user } = teamGroupSettings({
      overview: teamOverview("member"),
      topics: { plugins: { status: "empty" } satisfies PluginsValue },
    });
    await flush();
    await user.click(within(sidebar()).getByRole("button", { name: "Plugins" }));
    expect(await screen.findByText("No plugins installed.")).toBeVisible();
    expect(screen.getByText("No plugins available.")).toBeVisible();
    expect(screen.queryByRole("button", { name: "Retry" })).toBeNull();
  });

  it("says what an install in progress is doing", async () => {
    const { user } = teamGroupSettings({
      overview: teamOverview("member"),
      topics: {
        plugins: {
          ...plugins,
          plugins: plugins.plugins.map((plugin) =>
            plugin.id === "notion" ? { ...plugin, activity: "installing" } : plugin
          ),
        } satisfies PluginsValue,
      },
    });
    await flush();
    await user.click(within(sidebar()).getByRole("button", { name: "Plugins" }));
    const notion = setting("team.plugins.notion");
    expect(await notion.findByRole("status", { name: "Installing…" })).toBeVisible();
    expect(notion.getByRole("button", { name: "Install" })).toBeDisabled();
  });

  it("lets a member retry a catalog read for the same workspace", async () => {
    const { core, user } = teamGroupSettings({
      overview: teamOverview("member"),
      topics: {
        plugins: {
          status: "error",
          workspace: team.id,
          error: { code: "unavailable", message: "fixture" },
        } satisfies PluginsValue,
      },
    });
    await flush();
    await user.click(within(sidebar()).getByRole("button", { name: "Plugins" }));
    await user.click(await screen.findByRole("button", { name: "Retry" }));
    expect(core.sentTo("plugins.refresh")).toEqual([{ workspace: team.id }]);
  });
});
