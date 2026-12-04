import { initializeCommaI18n } from "@comma/i18n";
import { render, screen, within } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { toast } from "@comma/ui/components/toast";
import userEvent from "@testing-library/user-event";
import {
  Outlet,
  RouterProvider,
  createMemoryHistory,
  createRootRoute,
  createRoute,
  createRouter,
  useParams,
} from "@tanstack/react-router";
import { afterEach, beforeAll, describe, expect, it, vi } from "vitest";
import { createTestCommaAuthValue } from "../../../test/productInboxProjectionHarness";
import { useWorkspacePage } from "../../activeWorkspace";
import { CommaAuthContext } from "../../auth-context";
import { CommaWebClientSettingsProvider } from "../../commaClientSettings";
import {
  CommaSettingsOverlayProvider,
  useCommaSettingsOverlay,
} from "../../settingsOverlay";
import { CommaAppShortcutsProvider } from "../../shortcuts/commaAppShortcuts";
import { CommaCenterStatusProvider } from "../CommaCenterStatusContext";
import { SidebarChrome } from "../SidebarChrome";

const personal = {
  id: "ws_personal",
  groupId: "grp_p",
  name: "Personal",
  kind: "standard",
};
const globex = {
  id: "ws_globex",
  groupId: "grp_g",
  name: "Globex",
  kind: "team",
  orgId: "org_g",
  orgName: "Globex",
};
/** The Settings modal as the rail left it: closed, or open and on which category. */
function SettingsProbe() {
  const { open, category } = useCommaSettingsOverlay();
  return (
    <output data-testid="settings-overlay">
      {open ? (category ?? "open") : "closed"}
    </output>
  );
}

/** A page that names its workspace in its address, and works in it as Task and Inbox conversations do. */
function WorkspacePage() {
  const { workspaceId } = useParams({ strict: false }) as { workspaceId?: string };
  useWorkspacePage(workspaceId);
  return null;
}

const acme = {
  id: "ws_acme",
  groupId: "grp_acme",
  name: "Acme",
  kind: "team",
  orgId: "org_acme",
  orgName: "Acme",
};

function renderRail({
  workspaces = [personal],
  active = personal,
  invitations = [],
  isGuest = false,
  initialEntry = "/",
  calls = () => null,
  canCreateTeamWorkspace = true,
}: {
  workspaces?: object[];
  active?: object;
  invitations?: object[];
  isGuest?: boolean;
  initialEntry?: string;
  calls?: (name: string, params: unknown) => unknown;
  canCreateTeamWorkspace?: boolean;
} = {}) {
  // The workspace the app works in, as `workspace.select` leaves it; `prefer` resolves to a listed workspace.
  let current = active as { id: string };
  let listed = workspaces as { id: string }[];
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "workspaces"
        ? {
            status: "ready",
            activeWorkspaceId: current.id,
            workspaces: listed,
            canCreateTeamWorkspace,
          }
        : topic.topic === "workspace"
          ? {
              status: "ready",
              workspace: listed.find((w) => w.id === topic.prefer) ?? current,
              selected: true,
            }
          : topic.topic === "teamWorkspaceInvitations"
            ? { status: "ready", degraded: false, invitations }
            : undefined,
    calls: (name, params) => {
      if (name === "workspace.select") {
        const id = (params as { workspace: string }).workspace;
        current = listed.find((w) => w.id === id) ?? current;
        core.changed("workspace");
        core.changed("workspaces");
      }
      const answer = calls(name, params) as { workspace?: { id: string } } | null;
      // As the core does: a new team workspace is listed and worked in before its answer.
      if (name === "teamWorkspaces.create" && answer?.workspace) {
        listed = [...listed, answer.workspace];
        current = answer.workspace;
        core.changed("workspace");
        core.changed("workspaces");
      }
      return answer;
    },
  });
  const auth = { ...createTestCommaAuthValue(), isGuest };
  const rootRoute = createRootRoute({
    component: () => (
      <CommaWebClientSettingsProvider>
        <CommaAuthContext.Provider value={auth}>
          <CommaAppShortcutsProvider>
            <CommaCenterStatusProvider>
              <CommaSettingsOverlayProvider>
                <SidebarChrome />
                <SettingsProbe />
                <Outlet />
              </CommaSettingsOverlayProvider>
            </CommaCenterStatusProvider>
          </CommaAppShortcutsProvider>
        </CommaAuthContext.Provider>
      </CommaWebClientSettingsProvider>
    ),
  });
  const pages = ["/", "/tasks", "/inbox"].map((path) =>
    createRoute({ getParentRoute: () => rootRoute, path, component: () => null })
  );
  const workspacePages = [
    "/tasks/$workspaceId/$groupId/$conversationId",
    "/inbox/$workspaceId/$groupId/$conversationId",
  ].map((path) =>
    createRoute({ getParentRoute: () => rootRoute, path, component: WorkspacePage })
  );
  const router = createRouter({
    routeTree: rootRoute.addChildren([...pages, ...workspacePages]),
    history: createMemoryHistory({ initialEntries: [initialEntry] }),
  });
  render(core.wrap(<RouterProvider router={router} />));
  return { core, router };
}

/** A slug check answered from `taken` (and `reserved`). */
function slugChecks(taken: string[] = [], reserved: string[] = []) {
  return (name: string, params: unknown) => {
    if (name !== "teamWorkspaces.checkSlug") return null;
    const slug = (params as { slug: string }).slug;
    const reason = taken.includes(slug)
      ? "taken"
      : reserved.includes(slug)
        ? "reserved"
        : null;
    return { available: reason === null, normalizedSlug: slug, reason };
  };
}

/** The URL's availability check has answered: the field no longer shows it checking. */
async function slugSettled(dialog: HTMLElement) {
  await vi.waitFor(() =>
    expect(within(dialog).queryByLabelText("Checking availability…")).toBeNull()
  );
}

/** The account menu's `Switch workspace` list, open. */
async function openWorkspaces() {
  await userEvent.click(await screen.findByRole("button", { name: "Account" }));
  await userEvent.click(screen.getByRole("menuitem", { name: "Switch workspace" }));
  return screen.findByTestId("sidebar-workspace-switcher");
}

async function openFromAccountMenu() {
  const list = await openWorkspaces();
  await userEvent.click(
    within(list).getByRole("menuitem", { name: "Create team workspace…" })
  );
  return screen.findByRole("dialog", { name: "Create team workspace" });
}

describe("workspaces in the account menu", () => {
  beforeAll(() => {
    initializeCommaI18n(["en"]);
  });
  afterEach(() => vi.restoreAllMocks());

  it("lists the account's workspaces under its email and switches from a Task to the Tasks list", async () => {
    const { core, router } = renderRail({
      workspaces: [personal, globex],
      initialEntry: "/tasks/ws_personal/grp_p/t1",
    });
    // One menu: there is no second switcher on the rail.
    expect(screen.queryByRole("button", { name: "Switch workspace" })).toBeNull();
    const list = await openWorkspaces();
    const mine = within(list).getByRole("group", { name: "test@example.com" });
    const rows = within(mine).getAllByRole("menuitem");
    expect(rows).toHaveLength(2);
    expect(rows[0]).toHaveTextContent(/Personal$/);
    expect(rows[1]).toHaveTextContent(/Globex$/);
    expect(within(list).getByRole("group", { name: "Account" })).toHaveTextContent(
      "Create team workspace…"
    );

    await userEvent.click(within(mine).getByRole("menuitem", { name: "Globex" }));
    expect(core.sentTo("workspace.select")).toEqual([{ workspace: "ws_globex" }]);
    await vi.waitFor(() => expect(router.state.location.pathname).toBe("/tasks"));
  });

  it("switches from an Inbox conversation of a team workspace to the person's own", async () => {
    const { core, router } = renderRail({
      workspaces: [personal, globex],
      active: globex,
      initialEntry: "/inbox/ws_globex/grp_g/c1",
    });
    const list = await openWorkspaces();
    await userEvent.click(within(list).getByRole("menuitem", { name: "Personal" }));

    await vi.waitFor(() => expect(router.state.location.pathname).toBe("/inbox"));
    // The conversation of the team workspace does not select it again on its way out.
    expect(core.sentTo("workspace.select")).toEqual([{ workspace: "ws_personal" }]);
  });

  it("opens Settings on the team's Members over the page, from a team workspace", async () => {
    const { router } = renderRail({
      workspaces: [personal, globex],
      active: globex,
      initialEntry: "/tasks/ws_globex/grp_g/t1",
    });
    await userEvent.click(await screen.findByRole("button", { name: "Account" }));
    await userEvent.click(
      screen.getByRole("menuitem", { name: "Invite and manage members" })
    );
    expect(screen.getByTestId("settings-overlay")).toHaveTextContent("team-members");
    // A modal, not a place: the Task the person was on stays.
    expect(router.state.location.pathname).toBe("/tasks/ws_globex/grp_g/t1");
  });

  it("does not offer a team member to invite and manage members", async () => {
    renderRail({
      workspaces: [personal, { ...globex, orgRole: "member" }],
      active: { ...globex, orgRole: "member" },
    });
    await userEvent.click(await screen.findByRole("button", { name: "Account" }));
    expect(screen.getByRole("menuitem", { name: "Settings" })).toBeVisible();
    expect(
      screen.queryByRole("menuitem", { name: "Invite and manage members" })
    ).toBeNull();
  });

  it("does not offer members in the personal workspace", async () => {
    renderRail({ workspaces: [personal, globex] });
    await userEvent.click(await screen.findByRole("button", { name: "Account" }));
    expect(screen.getByRole("menuitem", { name: "Settings" })).toBeVisible();
    expect(
      screen.queryByRole("menuitem", { name: "Invite and manage members" })
    ).toBeNull();
  });
});

describe("creating a team workspace", () => {
  beforeAll(() => {
    initializeCommaI18n(["en"]);
  });
  afterEach(() => vi.restoreAllMocks());

  it("is offered under Switch workspace in the account menu, with one workspace too", async () => {
    renderRail();
    const dialog = await openFromAccountMenu();
    await userEvent.click(within(dialog).getByRole("button", { name: /Cancel/ }));
    expect(screen.queryByRole("dialog")).toBeNull();
  });

  it("is not offered to a guest", async () => {
    renderRail({ isGuest: true });
    await userEvent.click(await screen.findByRole("button", { name: "Account" }));
    expect(screen.getByRole("menuitem", { name: "Sign out" })).toBeVisible();
    expect(screen.queryByRole("menuitem", { name: "Switch workspace" })).toBeNull();
    expect(
      screen.queryByRole("menuitem", { name: "Create team workspace…" })
    ).toBeNull();
  });

  it("is not offered while the server keeps Team Workspaces off for the account", async () => {
    renderRail({ canCreateTeamWorkspace: false });
    const list = await openWorkspaces();
    expect(within(list).getByRole("menuitem", { name: "Personal" })).toBeVisible();
    expect(
      within(list).queryByRole("menuitem", { name: "Create team workspace…" })
    ).toBeNull();
  });

  it("suggests the URL from the name until the URL is edited, and shows whether it is free", async () => {
    const { core } = renderRail({ calls: slugChecks(["acme-labs"], ["admin"]) });
    const dialog = await openFromAccountMenu();
    const name = within(dialog).getByRole("textbox", { name: "Workspace name" });
    const url = within(dialog).getByRole("textbox", { name: "Workspace URL" });

    await userEvent.type(name, "Acme Labs");
    expect(url).toHaveValue("acme-labs");
    expect(await within(dialog).findByText("This URL is already taken.")).toBeVisible();
    expect(
      within(dialog).getByRole("button", { name: /^Create workspace/ })
    ).toBeDisabled();

    await userEvent.clear(url);
    await userEvent.type(url, "Admin");
    expect(url).toHaveValue("admin");
    expect(
      await within(dialog).findByText("This URL is reserved. Choose another.")
    ).toBeVisible();

    await userEvent.clear(url);
    await userEvent.type(url, "acme hq");
    expect(url).toHaveValue("acme-hq");
    await slugSettled(dialog);
    expect(
      within(dialog).getByText("Lowercase letters, numbers and hyphens.")
    ).toBeVisible();
    // Edited, the URL no longer follows the name.
    await userEvent.type(name, " Inc");
    expect(url).toHaveValue("acme-hq");
    expect(
      within(dialog).getByRole("button", { name: /^Create workspace/ })
    ).toBeEnabled();

    await userEvent.clear(url);
    await userEvent.type(url, "a-");
    expect(
      await within(dialog).findByText(
        "Use 3–40 lowercase letters, numbers, or single hyphens."
      )
    ).toBeVisible();
    // A slug out of format is never asked about.
    expect(core.sentTo("teamWorkspaces.checkSlug")).not.toContainEqual({ slug: "a-" });
  });

  it("creates the workspace, leaves a page of the one before and says it switched", async () => {
    const success = vi.spyOn(toast, "success");
    const { core, router } = renderRail({
      initialEntry: "/tasks/ws_personal/grp_p/t1",
      calls: (name, params) =>
        name === "teamWorkspaces.create"
          ? {
              workspace: acme,
              organization: { id: "org_acme", name: "Acme", slug: "acme" },
            }
          : slugChecks()(name, params),
    });
    const dialog = await openFromAccountMenu();
    await userEvent.type(
      within(dialog).getByRole("textbox", { name: "Workspace name" }),
      "Acme"
    );
    await slugSettled(dialog);
    await userEvent.click(
      within(dialog).getByRole("button", { name: /^Create workspace/ })
    );

    await vi.waitFor(() => expect(screen.queryByRole("dialog")).toBeNull());
    expect(core.sentTo("teamWorkspaces.create")).toEqual([
      { name: "Acme", slug: "acme" },
    ]);
    expect(router.state.location.pathname).toBe("/tasks");
    expect(success).toHaveBeenCalledWith("Created Acme.");
  });

  it("shows a taken URL on the URL field and other refusals under the form", async () => {
    let answer = "slug_taken";
    const { core } = renderRail({
      calls: (name, params) => {
        if (name === "teamWorkspaces.create")
          throw Object.assign(new Error(answer), { code: answer });
        return slugChecks()(name, params);
      },
    });
    const dialog = await openFromAccountMenu();
    await userEvent.type(
      within(dialog).getByRole("textbox", { name: "Workspace name" }),
      "Acme"
    );
    await slugSettled(dialog);
    await userEvent.click(
      within(dialog).getByRole("button", { name: /^Create workspace/ })
    );
    expect(await within(dialog).findByText("This URL is already taken.")).toBeVisible();
    expect(
      within(dialog).getByRole("button", { name: /^Create workspace/ })
    ).toBeDisabled();

    answer = "self_serve_org_limit_reached";
    const url = within(dialog).getByRole("textbox", { name: "Workspace URL" });
    await userEvent.clear(url);
    await userEvent.type(url, "acme-hq");
    await slugSettled(dialog);
    await userEvent.click(
      within(dialog).getByRole("button", { name: /^Create workspace/ })
    );
    expect(await within(dialog).findByRole("alert")).toHaveTextContent(
      "You have reached the number of team workspaces you can create."
    );
    expect(screen.getByRole("dialog")).toBeVisible();
    expect(core.sentTo("teamWorkspaces.create")).toHaveLength(2);
  });
});

async function openInvitation() {
  await userEvent.click(await screen.findByRole("button", { name: "Account" }));
  // The rail's dot leads to the row that holds the invitations.
  const row = screen.getByRole("menuitem", { name: "Switch workspace" });
  expect(within(row).getByTestId("switch-workspace-invitations")).toBeVisible();
  await userEvent.click(row);
  const list = await screen.findByTestId("sidebar-workspace-switcher");
  const item = within(list).getByRole("menuitem", { name: /Join Globex/ });
  expect(item).toHaveTextContent("Invited by Ada Park");
  await userEvent.click(item);
  return screen.findByRole("dialog", { name: "Join workspace" });
}

describe("team workspace invitations in the account menu", () => {
  beforeAll(() => {
    initializeCommaI18n(["en"]);
  });
  afterEach(() => vi.restoreAllMocks());

  const invitation = {
    bindingId: "bnd_1",
    bindingVersion: 3,
    orgId: "org_g",
    orgName: "Globex",
    commaEmail: "lin@example.com",
    invitedAt: null,
    invitedByName: "Ada Park",
    invitedByEmail: "ada@example.com",
  };

  it("lists an invitation as a menu row whose details accept it", async () => {
    const { core } = renderRail({
      invitations: [invitation],
      calls: (name) =>
        name === "teamWorkspaceInvitations.accept" ? { workspace: null } : null,
    });
    const dialog = await openInvitation();
    expect(dialog).toHaveTextContent("You'll join Globex as lin@example.com.");
    expect(dialog).toHaveTextContent("Invited by Ada Park (ada@example.com)");
    await userEvent.click(within(dialog).getByRole("button", { name: /Accept/ }));
    await vi.waitFor(() => expect(screen.queryByRole("dialog")).toBeNull());
    expect(core.sentTo("teamWorkspaceInvitations.accept")).toEqual([
      { bindingId: "bnd_1", bindingVersion: 3 },
    ]);
  });

  it("declines from the details, and keeps them open when the answer fails", async () => {
    let fail = true;
    const { core } = renderRail({
      invitations: [invitation],
      calls: (name) => {
        if (name === "teamWorkspaceInvitations.decline" && fail) {
          fail = false;
          throw new Error("offline");
        }
        return null;
      },
    });
    const dialog = await openInvitation();
    await userEvent.click(within(dialog).getByRole("button", { name: /Decline/ }));
    await vi.waitFor(() =>
      expect(core.sentTo("teamWorkspaceInvitations.decline")).toHaveLength(1)
    );
    expect(screen.getByRole("dialog", { name: "Join workspace" })).toBeVisible();

    await userEvent.click(within(dialog).getByRole("button", { name: /Decline/ }));
    await vi.waitFor(() => expect(screen.queryByRole("dialog")).toBeNull());
    expect(core.sentTo("teamWorkspaceInvitations.decline")).toEqual([
      { bindingId: "bnd_1", bindingVersion: 3 },
      { bindingId: "bnd_1", bindingVersion: 3 },
    ]);
  });
});
