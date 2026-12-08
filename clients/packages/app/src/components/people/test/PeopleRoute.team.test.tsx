import { flush } from "@comma/test-utils/fake-clock";
import { act, render, screen, within } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import {
  createMemoryHistory,
  createRootRoute,
  createRoute,
  createRouter,
  RouterProvider,
  type AnyRouter,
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

const colleague = (id: string, name: string, extra: Record<string, unknown> = {}) => ({
  id,
  name,
  email: `${id}@acme.test`,
  avatar: null,
  sends: null,
  // Every colleague of the org is a target before any request made its grant.
  receives: [{ grant: `colleague:ws_${id}`, workspace: "Acme Robotics", full: false }],
  waiting: null,
  lastAt: null,
  lastTitle: null,
  ...extra,
});

describe("PeopleRoute in team workspace", () => {
  let shownRouter: AnyRouter | undefined;
  function renderTeam(
    people: unknown[],
    calls: (name: string) => unknown = () => null
  ) {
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
            people,
            grants: [],
            targets: [],
            incoming: [],
            sent: [],
            links: [],
            own: "review",
            error: false,
          };
        }
        return undefined;
      },
      calls,
    });
    const root = createRootRoute({});
    const home = createRoute({
      getParentRoute: () => root,
      path: "/",
      component: () => <div data-testid="home" />,
    });
    const peopleRoute = createRoute({
      getParentRoute: () => root,
      path: "/people",
      component: PeopleRoute,
    });
    const router = createRouter({
      routeTree: root.addChildren([home, peopleRoute]),
      history: createMemoryHistory({ initialEntries: ["/people"] }),
    });
    render(
      <CommaAuthContext.Provider value={authValue}>
        {core.wrap(<RouterProvider router={router} />)}
      </CommaAuthContext.Provider>
    );
    shownRouter = router;
    return core;
  }

  it("shows the person again on coming back to People", async () => {
    renderTeam([colleague("u_li", "Li Wei"), colleague("u_priya", "Priya Raman")]);
    await flush();

    await user().click(screen.getByText("Priya Raman"));
    await flush();
    expect(
      screen.getByRole("button", { name: "More for Priya Raman" })
    ).toBeInTheDocument();

    // Away (as to a Task's page) and back.
    await act(() => shownRouter?.navigate({ to: "/" }));
    await flush();
    await act(async () => shownRouter?.history.back());
    await flush();

    expect(screen.getByTestId("people-route")).toBeInTheDocument();
    expect(screen.queryByTestId("people-no-selection")).toBeNull();
    expect(
      screen.getByRole("button", { name: "More for Priya Raman" })
    ).toBeInTheDocument();
  });

  it("lists the org's colleagues as people, with nothing to connect and no public invite", async () => {
    renderTeam([colleague("u_li", "Li Wei"), colleague("u_priya", "Priya Raman")]);
    await flush();

    expect(screen.getByTestId("people-route")).toBeInTheDocument();
    expect(screen.getByText("Li Wei")).toBeInTheDocument();
    expect(screen.getByText("Priya Raman")).toBeInTheDocument();
    expect(screen.queryByTestId("people-team-colleagues")).toBeNull();
    expect(screen.queryByRole("button", { name: "Connect" })).toBeNull();
    expect(screen.queryByRole("button", { name: "Invite by email" })).toBeNull();
  });

  it("blocks a colleague from their menu, and unblocks a blocked one", async () => {
    const core = renderTeam([
      colleague("u_priya", "Priya Raman"),
      colleague("u_li", "Li Wei", { blocked: true }),
    ]);
    await flush();

    await user().click(screen.getByText("Priya Raman"));
    await flush();
    await user().click(screen.getByRole("button", { name: "More for Priya Raman" }));
    await user().click(screen.getByRole("menuitem", { name: "Block Priya Raman" }));
    await flush();
    expect(core.sent).toContainEqual([
      "taskRequests.block",
      { workspace: "ws_team", user: "u_priya" },
    ]);

    await user().click(screen.getByText("Li Wei"));
    await flush();
    expect(screen.getByTestId("people-blocked")).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Collaborate" })).toBeDisabled();
    expect(screen.getByRole("button", { name: "Request their Comma" })).toBeDisabled();
    await user().click(screen.getByRole("button", { name: "More for Li Wei" }));
    await user().click(screen.getByRole("menuitem", { name: "Unblock Li Wei" }));
    await flush();
    expect(core.sent).toContainEqual([
      "taskRequests.unblock",
      { workspace: "ws_team", user: "u_li" },
    ]);
  });

  it("starts a new Task together handed to People while it already shows someone", async () => {
    renderTeam([colleague("u_li", "Li Wei"), colleague("u_priya", "Priya Raman")]);
    await flush();
    await user().click(screen.getByText("Priya Raman"));
    await flush();
    expect(screen.queryByTestId("people-together-with")).toBeNull();

    // A done Task's "same people", in the sidebar beside People.
    await act(() =>
      shownRouter?.navigate({ to: "/people", search: { with: "u_li" } } as never)
    );
    await flush();

    expect(screen.getByTestId("people-together-with")).toBeInTheDocument();
  });

  it("excludes blocked colleagues from the start-together picker", async () => {
    renderTeam([
      colleague("u_priya", "Priya Raman"),
      colleague("u_li", "Li Wei", { blocked: true }),
    ]);
    await flush();

    await user().click(screen.getByText("Priya Raman"));
    await flush();
    await user().click(screen.getByRole("button", { name: "Collaborate" }));
    await flush();
    await user().click(screen.getByTestId("people-together-with"));
    await flush();
    expect(
      await screen.findByRole("menuitemcheckbox", { name: "Priya Raman" })
    ).toBeInTheDocument();
    expect(screen.queryByRole("menuitemcheckbox", { name: /Li Wei/ })).toBeNull();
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
