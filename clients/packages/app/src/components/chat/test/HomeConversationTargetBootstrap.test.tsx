import { render, screen } from "@comma/test-utils/render";
import {
  Outlet,
  RouterProvider,
  createMemoryHistory,
  createRootRoute,
  createRoute,
  createRouter,
} from "@tanstack/react-router";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { HomeConversationTargetBootstrap } from "../HomeConversationTargetBootstrap";

const harness = vi.hoisted(() => ({
  chatState: { status: "loading" } as
    | { status: "loading" }
    | { status: "hidden" }
    | {
        groupId: string;
        status: "provisioning";
        workspaceId: string;
        retryAfterSeconds: number;
      }
    | {
        groupId: string;
        status: "ready";
        workspaceId: string;
        conversation: {
          group_id: string;
          id: string;
          kind: "user_chat";
          status: string;
          title: string;
        };
      },
  homeConversationTarget: undefined as
    | { conversationId: string; groupId: string; workspaceId: string }
    | undefined,
  activeWorkspace: undefined as
    | { status: "ready"; workspace?: { id: string; kind?: "standard" | "team" } }
    | undefined,
  rememberHomeConversationTarget: vi.fn(),
  useWorkspaceChat: vi.fn(),
}));

vi.mock("../../activeWorkspace", () => ({
  useActiveWorkspace: (enabled = true) =>
    enabled ? harness.activeWorkspace : undefined,
}));

vi.mock("../ChatProvider", () => ({
  useChatRegistry: () => ({
    rememberHomeConversationTarget: harness.rememberHomeConversationTarget,
  }),
  useHomeConversationTarget: () => harness.homeConversationTarget,
}));

vi.mock("../useWorkspaceChat", () => ({
  useWorkspaceChat: (...args: unknown[]) => {
    harness.useWorkspaceChat(...args);
    return { retry: vi.fn(), state: harness.chatState };
  },
}));

const routeProbe = () => <div data-testid="route-probe" />;

async function renderBootstrapAt(
  initialEntry: string,
  { standDownOnHome = false }: { standDownOnHome?: boolean } = {}
) {
  const rootRoute = createRootRoute({
    component: () => (
      <>
        <HomeConversationTargetBootstrap standDownOnHome={standDownOnHome} />
        <Outlet />
      </>
    ),
  });
  const indexRoute = createRoute({
    getParentRoute: () => rootRoute,
    path: "/",
    component: routeProbe,
  });
  const pluginsRoute = createRoute({
    getParentRoute: () => rootRoute,
    path: "plugins",
    component: routeProbe,
  });
  const settingsRoute = createRoute({
    getParentRoute: () => rootRoute,
    path: "settings",
    component: routeProbe,
  });
  const router = createRouter({
    routeTree: rootRoute.addChildren([indexRoute, pluginsRoute, settingsRoute]),
    history: createMemoryHistory({ initialEntries: [initialEntry] }),
  });

  render(<RouterProvider router={router} />);
  await screen.findByTestId("route-probe");
}

describe("HomeConversationTargetBootstrap", () => {
  beforeEach(() => {
    harness.chatState = { status: "loading" };
    harness.homeConversationTarget = undefined;
    harness.activeWorkspace = undefined;
    harness.rememberHomeConversationTarget.mockReset();
    harness.useWorkspaceChat.mockReset();
  });

  it("does not remember a target before the Workspace resolves ready", async () => {
    harness.chatState = {
      groupId: "grp_boot",
      retryAfterSeconds: 2,
      status: "provisioning",
      workspaceId: "wsp_boot",
    };

    await renderBootstrapAt("/plugins");

    expect(harness.useWorkspaceChat).toHaveBeenCalled();
    expect(harness.rememberHomeConversationTarget).not.toHaveBeenCalled();
  });

  it("resolves on Home by default so the collapsed floating Router receives live unread and status updates", async () => {
    harness.chatState = {
      conversation: {
        group_id: "grp_home",
        id: "cnv_home",
        kind: "user_chat",
        status: "active",
        title: "Home",
      },
      groupId: "grp_home",
      status: "ready",
      workspaceId: "wsp_home",
    };

    await renderBootstrapAt("/");

    expect(harness.useWorkspaceChat).toHaveBeenCalledWith({ activateWorkspace: false });
    expect(harness.rememberHomeConversationTarget).toHaveBeenCalledWith(
      "wsp_home",
      "grp_home",
      "cnv_home",
      harness.chatState.conversation
    );
  });

  it("re-resolves when switching from a personal workspace to a team workspace while Router stays closed", async () => {
    harness.homeConversationTarget = {
      conversationId: "cnv_personal",
      groupId: "grp_personal",
      workspaceId: "wsp_personal",
    };
    harness.activeWorkspace = {
      status: "ready",
      workspace: { id: "wsp_team", kind: "team" },
    };
    harness.chatState = {
      conversation: {
        group_id: "grp_team",
        id: "cnv_team",
        kind: "user_chat",
        status: "active",
        title: "Team",
      },
      groupId: "grp_team",
      status: "ready",
      workspaceId: "wsp_team",
    };

    await renderBootstrapAt("/");

    expect(harness.useWorkspaceChat).toHaveBeenCalledWith({ activateWorkspace: false });
    expect(harness.rememberHomeConversationTarget).toHaveBeenCalledWith(
      "wsp_team",
      "grp_team",
      "cnv_team",
      harness.chatState.conversation
    );
  });

  it("stands down on an explicit Home ?workspace= deep link", async () => {
    await renderBootstrapAt("/?workspace=wsp_team");

    expect(harness.useWorkspaceChat).not.toHaveBeenCalled();
    expect(harness.rememberHomeConversationTarget).not.toHaveBeenCalled();
  });

  it.each([
    {
      name: "stands down while embedded Home owns resolution (guest session)",
      path: "/",
      remembered: undefined,
      standDownOnHome: true,
    },
    {
      name: "stands down under the Settings overlay",
      path: "/settings",
      remembered: undefined,
      standDownOnHome: false,
    },
    {
      name: "stands down once a target is already remembered",
      path: "/plugins",
      remembered: {
        conversationId: "cnv_kept",
        groupId: "grp_test",
        workspaceId: "wsp_kept",
      },
      standDownOnHome: false,
    },
  ])("$name", async ({ path, remembered, standDownOnHome }) => {
    if (remembered) harness.homeConversationTarget = remembered;

    await renderBootstrapAt(path, { standDownOnHome });

    expect(harness.useWorkspaceChat).not.toHaveBeenCalled();
    expect(harness.rememberHomeConversationTarget).not.toHaveBeenCalled();
  });
});
