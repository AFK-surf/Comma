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
} from "@tanstack/react-router";
import { afterEach, beforeAll, describe, expect, it, vi } from "vitest";
import { createTestCommaAuthValue } from "../../../test/productInboxProjectionHarness";
import { CommaAuthContext } from "../../auth-context";
import { CommaWebClientSettingsProvider } from "../../commaClientSettings";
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
  isGuest = false,
  initialEntry = "/",
  calls = () => null,
}: {
  workspaces?: object[];
  isGuest?: boolean;
  initialEntry?: string;
  calls?: (name: string, params: unknown) => unknown;
} = {}) {
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "workspaces"
        ? { status: "ready", activeWorkspaceId: "ws_personal", workspaces }
        : topic.topic === "workspace"
          ? { status: "ready", workspace: personal, selected: true }
          : topic.topic === "teamWorkspaceInvitations"
            ? { status: "ready", degraded: false, invitations: [] }
            : undefined,
    calls,
  });
  const auth = { ...createTestCommaAuthValue(), isGuest };
  const rootRoute = createRootRoute({
    component: () => (
      <CommaWebClientSettingsProvider>
        <CommaAuthContext.Provider value={auth}>
          <CommaAppShortcutsProvider>
            <CommaCenterStatusProvider>
              <SidebarChrome />
              <Outlet />
            </CommaCenterStatusProvider>
          </CommaAppShortcutsProvider>
        </CommaAuthContext.Provider>
      </CommaWebClientSettingsProvider>
    ),
  });
  const pages = ["/", "/tasks/$id"].map((path) =>
    createRoute({ getParentRoute: () => rootRoute, path, component: () => null })
  );
  const router = createRouter({
    routeTree: rootRoute.addChildren(pages),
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

async function openFromAccountMenu() {
  await userEvent.click(await screen.findByRole("button", { name: "Account" }));
  await userEvent.click(
    screen.getByRole("menuitem", { name: "Create team workspace…" })
  );
  return screen.findByRole("dialog", { name: "Create team workspace" });
}

describe("creating a team workspace", () => {
  beforeAll(() => {
    initializeCommaI18n(["en"]);
  });
  afterEach(() => vi.restoreAllMocks());

  it("is offered in the account menu while there is one workspace and no switcher", async () => {
    renderRail();
    expect(screen.queryByTestId("sidebar-workspace-switcher")).toBeNull();
    const dialog = await openFromAccountMenu();
    await userEvent.click(within(dialog).getByRole("button", { name: /Cancel/ }));
    expect(screen.queryByRole("dialog")).toBeNull();
  });

  it("is in the workspace switcher, not the account menu, once there are two workspaces", async () => {
    renderRail({ workspaces: [personal, globex] });
    await userEvent.click(
      await screen.findByRole("button", { name: "Switch workspace" })
    );
    await userEvent.click(
      screen.getByRole("menuitem", { name: "Create team workspace…" })
    );
    expect(
      await screen.findByRole("dialog", { name: "Create team workspace" })
    ).toBeVisible();
    await userEvent.click(screen.getByRole("button", { name: /Cancel/ }));

    await userEvent.click(screen.getByRole("button", { name: "Account" }));
    expect(
      screen.queryByRole("menuitem", { name: "Create team workspace…" })
    ).toBeNull();
  });

  it("is not offered to a guest", async () => {
    renderRail({ isGuest: true });
    await userEvent.click(await screen.findByRole("button", { name: "Account" }));
    expect(screen.getByRole("menuitem", { name: "Sign out" })).toBeVisible();
    expect(
      screen.queryByRole("menuitem", { name: "Create team workspace…" })
    ).toBeNull();
  });

  it("suggests the URL from the name until the URL is edited, and shows whether it is free", async () => {
    const { core } = renderRail({ calls: slugChecks(["acme-labs"], ["admin"]) });
    const dialog = await openFromAccountMenu();
    const name = within(dialog).getByRole("textbox", { name: "Name" });
    const url = within(dialog).getByRole("textbox", { name: "URL" });

    await userEvent.type(name, "Acme Labs");
    expect(url).toHaveValue("acme-labs");
    expect(await within(dialog).findByText("This URL is already taken.")).toBeVisible();
    expect(within(dialog).getByRole("button", { name: /^Create/ })).toBeDisabled();

    await userEvent.clear(url);
    await userEvent.type(url, "Admin");
    expect(url).toHaveValue("admin");
    expect(
      await within(dialog).findByText("This URL is reserved. Choose another.")
    ).toBeVisible();

    await userEvent.clear(url);
    await userEvent.type(url, "acme hq");
    expect(url).toHaveValue("acme-hq");
    expect(await within(dialog).findByText("Available")).toBeVisible();
    // Edited, the URL no longer follows the name.
    await userEvent.type(name, " Inc");
    expect(url).toHaveValue("acme-hq");
    expect(within(dialog).getByRole("button", { name: /^Create/ })).toBeEnabled();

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

  it("creates the workspace, goes Home from a page of the one before and says it switched", async () => {
    const success = vi.spyOn(toast, "success");
    const { core, router } = renderRail({
      initialEntry: "/tasks/t1",
      calls: (name, params) =>
        name === "teamWorkspaces.create"
          ? {
              workspace: acme,
              organization: { id: "org_acme", name: "Acme", slug: "acme" },
            }
          : slugChecks()(name, params),
    });
    const dialog = await openFromAccountMenu();
    await userEvent.type(within(dialog).getByRole("textbox", { name: "Name" }), "Acme");
    await within(dialog).findByText("Available");
    await userEvent.click(within(dialog).getByRole("button", { name: /^Create/ }));

    await vi.waitFor(() => expect(screen.queryByRole("dialog")).toBeNull());
    expect(core.sentTo("teamWorkspaces.create")).toEqual([
      { name: "Acme", slug: "acme" },
    ]);
    expect(router.state.location.pathname).toBe("/");
    expect(success).toHaveBeenCalledWith("Switched to Acme.");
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
    await userEvent.type(within(dialog).getByRole("textbox", { name: "Name" }), "Acme");
    await within(dialog).findByText("Available");
    await userEvent.click(within(dialog).getByRole("button", { name: /^Create/ }));
    expect(await within(dialog).findByText("This URL is already taken.")).toBeVisible();
    expect(within(dialog).getByRole("button", { name: /^Create/ })).toBeDisabled();

    answer = "self_serve_org_limit_reached";
    const url = within(dialog).getByRole("textbox", { name: "URL" });
    await userEvent.clear(url);
    await userEvent.type(url, "acme-hq");
    await within(dialog).findByText("Available");
    await userEvent.click(within(dialog).getByRole("button", { name: /^Create/ }));
    expect(await within(dialog).findByRole("alert")).toHaveTextContent(
      "You have reached the number of team workspaces you can create."
    );
    expect(screen.getByRole("dialog")).toBeVisible();
    expect(core.sentTo("teamWorkspaces.create")).toHaveLength(2);
  });
});
