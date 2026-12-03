import { flush } from "@comma/test-utils/fake-clock";
import { render, screen, within } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import {
  createMemoryHistory,
  createRootRoute,
  createRoute,
  createRouter,
  RouterProvider,
} from "@tanstack/react-router";
import userEvent from "@testing-library/user-event";
import { defaultCommaClientSettings } from "@comma/native-bridge";
import { describe, expect, it, vi } from "vitest";
import { CommaAuthContext, type CommaAuthContextValue } from "../../auth-context";
import { CommaWebClientSettingsProvider } from "../../commaClientSettings";
import { PeopleRoute } from "../PeopleRoute";

const user = () => userEvent.setup({ advanceTimers: vi.advanceTimersByTime });

const authValue = {
  apiBaseUrl: "https://comma.test",
  authenticated: true,
  userId: "u_me",
  userEmail: "maya@acme.test",
  userDisplayName: "Maya Chen",
  signOut: vi.fn(),
} as unknown as CommaAuthContextValue;

describe("PeopleRoute in team workspace", () => {
  it("shows deduplicated team colleagues, hides public invite actions, and connects by targetWorkspaceId", async () => {
    const core = createScriptedCore({
      values: (topic) => {
        if (topic.topic === "workspace") {
          return {
            status: "ready",
            selected: true,
            workspace: {
              id: "ws_team",
              groupId: "grp_team",
              name: "Acme Robotics",
              kind: "team",
              orgId: "org_acme",
              orgName: "Acme Robotics",
            },
          };
        }
        if (topic.topic === "taskRequests") {
          return {
            workspace: "ws_team",
            people: [
              {
                id: "u_li",
                name: "Li Wei",
                email: "li@acme.test",
                avatar: null,
                sends: null,
                receives: [],
                waiting: null,
                lastAt: null,
                lastTitle: null,
              },
            ],
            grants: [],
            targets: [],
            incoming: [],
            sent: [],
            links: [],
            own: "review",
            error: false,
          };
        }
        if (topic.topic === "teamColleagues") {
          return {
            status: "ready",
            workspaceId: "ws_team",
            colleagues: [
              {
                bftUserId: "bft_li",
                commaUserId: "u_li",
                workspaceId: "ws_li",
                name: "Li Wei",
                email: "li@acme.test",
                avatar: null,
                connected: false,
              },
              {
                bftUserId: "bft_priya",
                commaUserId: "u_priya",
                workspaceId: "ws_priya",
                name: "Priya Raman",
                email: "priya@acme.test",
                avatar: {
                  source: "colleague-avatar",
                  workspace: "ws_team",
                  colleague: "ws_priya",
                  revision: "avt_priya",
                },
                connected: false,
              },
            ],
          };
        }
        return undefined;
      },
      calls: () => null,
    });

    const root = createRootRoute({});
    const home = createRoute({
      getParentRoute: () => root,
      path: "/",
      component: () => <div data-testid="home" />,
    });
    const people = createRoute({
      getParentRoute: () => root,
      path: "/people",
      component: PeopleRoute,
    });
    const router = createRouter({
      routeTree: root.addChildren([home, people]),
      history: createMemoryHistory({ initialEntries: ["/people"] }),
    });
    render(
      <CommaAuthContext.Provider value={authValue}>
        {core.wrap(<RouterProvider router={router} />)}
      </CommaAuthContext.Provider>
    );
    await flush();

    // Auto-enabled in team workspace without bouncing to home.
    expect(screen.getByTestId("people-route")).toBeInTheDocument();

    const colleaguesSection = screen.getByTestId("people-team-colleagues");
    // Li Wei is already in `people` so must be deduplicated from the colleagues section.
    expect(within(colleaguesSection).queryByText("Li Wei")).toBeNull();
    expect(within(colleaguesSection).getByText("Priya Raman")).toBeInTheDocument();
    // Her face is read as the list first shows her, before any Connect.
    expect(core.sentTo("files.read")).toEqual([
      {
        source: "colleague-avatar",
        workspace: "ws_team",
        colleague: "ws_priya",
        revision: "avt_priya",
      },
    ]);

    await user().click(
      within(colleaguesSection).getByRole("button", { name: "Connect" })
    );
    await flush();
    expect(core.sent).toContainEqual([
      "teamColleagues.connect",
      { workspace: "ws_team", targetWorkspaceId: "ws_priya" },
    ]);

    // External email invite is hidden in Team workspace StartTogether composer.
    expect(screen.queryByRole("button", { name: "Invite by email" })).toBeNull();
  });
});

describe("PeopleRoute's add menu", () => {
  function renderPeople(kind: "team" | "standard") {
    const core = createScriptedCore({
      values: (topic) => {
        if (topic.topic === "workspace")
          return {
            status: "ready",
            selected: true,
            workspace: { id: "ws_1", groupId: "grp_1", name: "One", kind },
          };
        if (topic.topic === "taskRequests")
          return {
            workspace: "ws_1",
            people: [],
            grants: [],
            targets: [],
            incoming: [],
            sent: [],
            links: [],
            own: "review",
            error: false,
          };
        if (topic.topic === "teamColleagues")
          return { status: "ready", workspaceId: "ws_1", colleagues: [] };
        return undefined;
      },
      calls: () => null,
    });
    const root = createRootRoute({});
    const people = createRoute({
      getParentRoute: () => root,
      path: "/people",
      component: PeopleRoute,
    });
    const router = createRouter({
      routeTree: root.addChildren([people]),
      history: createMemoryHistory({ initialEntries: ["/people"] }),
    });
    render(
      <CommaAuthContext.Provider value={authValue}>
        <CommaWebClientSettingsProvider
          initialSettings={{ ...defaultCommaClientSettings, peopleEnabled: true }}
        >
          {core.wrap(<RouterProvider router={router} />)}
        </CommaWebClientSettingsProvider>
      </CommaAuthContext.Provider>
    );
  }

  it("is not offered in a Team workspace, where it would open empty", async () => {
    renderPeople("team");
    await flush();
    expect(screen.getByTestId("people-route")).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Add" })).toBeNull();
  });

  it("offers adding people in a Personal workspace", async () => {
    renderPeople("standard");
    await flush();
    await user().click(screen.getByRole("button", { name: "Add" }));
    await flush();
    expect(
      screen.getByRole("menuitem", { name: "Copy invite link" })
    ).toBeInTheDocument();
  });
});

describe("PeopleRoute's list", () => {
  it("says a failed read and reads again on Retry, instead of loading forever", async () => {
    const core = createScriptedCore({
      values: (topic) => {
        if (topic.topic === "workspace")
          return {
            status: "ready",
            selected: true,
            workspace: {
              id: "ws_team",
              groupId: "grp_team",
              name: "Acme",
              kind: "team",
            },
          };
        if (topic.topic === "taskRequests")
          return {
            workspace: "ws_team",
            people: null,
            grants: null,
            targets: null,
            incoming: null,
            sent: null,
            links: null,
            own: null,
            error: true,
          };
        if (topic.topic === "teamColleagues")
          return { status: "ready", workspaceId: "ws_team", colleagues: [] };
        return undefined;
      },
      calls: () => null,
    });
    const root = createRootRoute({});
    const people = createRoute({
      getParentRoute: () => root,
      path: "/people",
      component: PeopleRoute,
    });
    const router = createRouter({
      routeTree: root.addChildren([people]),
      history: createMemoryHistory({ initialEntries: ["/people"] }),
    });
    render(
      <CommaAuthContext.Provider value={authValue}>
        {core.wrap(<RouterProvider router={router} />)}
      </CommaAuthContext.Provider>
    );
    await flush();

    const failed = screen.getByTestId("people-load-failed");
    expect(screen.queryByLabelText("Loading people…")).toBeNull();
    await user().click(within(failed).getByRole("button", { name: "Retry" }));
    await flush();
    expect(core.sent).toContainEqual(["taskRequests.refresh", {}]);
  });
});
