import type { MessageNotificationEvent } from "@comma/native-bridge";
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { act, render, waitFor } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import {
  Outlet,
  RouterProvider,
  createMemoryHistory,
  createRootRoute,
  createRoute,
  createRouter,
} from "@tanstack/react-router";
import type { ReactNode } from "react";
import { describe, expect, it } from "vitest";
import {
  CommaSettingsOverlayProvider,
  useCommaSettingsOverlay,
} from "../../settingsOverlay";
import {
  RouterChatFloatingProvider,
  useOptionalRouterChatFloatingActions,
  useOptionalRouterChatFloatingState,
} from "../../router-floating/RouterChatFloatingContext";
import { MessageNotificationSync } from "../MessageNotificationSync";
import { RouterThreadsOn } from "../../../test/routerThreadsOn";

function setup(
  initialPath = "/tasks",
  options: { floatingRouter?: boolean; routerThreads?: boolean } = {}
) {
  let emitNotificationEvent: ((event: MessageNotificationEvent) => void) | undefined;
  const bridge = installNativeBridgeMock({ platform: "electron", os: "macos" });
  bridge.messageNotifications.onEvent = (listener) => {
    emitNotificationEvent = listener;
    return () => {
      if (emitNotificationEvent === listener) emitNotificationEvent = undefined;
    };
  };

  const selectedWorkspaces: string[] = [];
  const core = createScriptedCore({
    calls: (name, params) => {
      if (name === "workspace.select") {
        const { workspace } = params as { workspace: string };
        selectedWorkspaces.push(workspace);
      }
      return null;
    },
  });

  let overlayState: ReturnType<typeof useCommaSettingsOverlay> | undefined;
  function OverlayProbe() {
    overlayState = useCommaSettingsOverlay();
    return null;
  }
  let floatingState: ReturnType<typeof useOptionalRouterChatFloatingState> = null;
  let floatingActions: ReturnType<typeof useOptionalRouterChatFloatingActions> = null;
  function FloatingProbe() {
    floatingState = useOptionalRouterChatFloatingState();
    floatingActions = useOptionalRouterChatFloatingActions();
    return null;
  }

  const rootRoute = createRootRoute({
    component: () => (
      <CommaSettingsOverlayProvider>
        <RouterChatFloatingProvider enabled={options.floatingRouter === true}>
          <MessageNotificationSync />
          <OverlayProbe />
          <FloatingProbe />
          <Outlet />
        </RouterChatFloatingProvider>
      </CommaSettingsOverlayProvider>
    ),
  });
  const homeRoute = createRoute({
    getParentRoute: () => rootRoute,
    path: "/",
    component: () => null,
  });
  const tasksRoute = createRoute({
    getParentRoute: () => rootRoute,
    path: "/tasks",
    component: () => null,
  });
  const settingsRoute = createRoute({
    getParentRoute: () => rootRoute,
    path: "/settings",
    component: () => null,
  });
  const inboxRequestRoute = createRoute({
    getParentRoute: () => rootRoute,
    path: "/inbox/request/$requestId",
    component: () => null,
  });

  const router = createRouter({
    routeTree: rootRoute.addChildren([
      homeRoute,
      tasksRoute,
      settingsRoute,
      inboxRequestRoute,
    ]),
    history: createMemoryHistory({ initialEntries: [initialPath] }),
  });

  render(<RouterProvider router={router} />, {
    wrapper: ({ children }: { children: ReactNode }) =>
      core.wrap(
        options.routerThreads === false ? (
          children
        ) : (
          <RouterThreadsOn>{children}</RouterThreadsOn>
        )
      ),
  });

  return {
    emit: (event: MessageNotificationEvent) => {
      act(() => {
        emitNotificationEvent?.(event);
      });
    },
    getFloating: () => floatingState!,
    getFloatingActions: () => floatingActions!,
    getOverlay: () => overlayState!,
    ready: () =>
      waitFor(() => {
        expect(emitNotificationEvent).toBeDefined();
        expect(overlayState).toBeDefined();
      }),
    router,
    selectedWorkspaces,
  };
}

describe("MessageNotificationSync", () => {
  it("navigates to Home and selects the notification workspace on banner click", async () => {
    const { emit, ready, router, selectedWorkspaces } = setup("/tasks");
    await ready();
    expect(router.state.location.pathname).toBe("/tasks");

    emit({
      target: {
        conversationId: "conv_1",
        groupId: "grp_1",
        workspaceId: "ws_personal",
      },
      type: "clicked",
    });

    await waitFor(() => expect(router.state.location.pathname).toBe("/"));
    expect(selectedWorkspaces).toEqual(["ws_personal"]);
  });

  it("closes an open Settings modal when already on Home", async () => {
    const { emit, getOverlay, ready, router, selectedWorkspaces } = setup("/");
    await ready();
    expect(router.state.location.pathname).toBe("/");

    act(() => {
      getOverlay().openSettings();
    });
    expect(getOverlay().open).toBe(true);

    emit({
      target: {
        conversationId: "conv_1",
        groupId: "grp_1",
        workspaceId: "ws_personal",
      },
      type: "clicked",
    });

    await waitFor(() => expect(getOverlay().open).toBe(false));
    expect(router.state.location.pathname).toBe("/");
    expect(selectedWorkspaces).toEqual(["ws_personal"]);
  });

  it("leaves routed /settings for Home instead of going back in history", async () => {
    const { emit, ready, router } = setup("/tasks");
    await ready();
    await act(async () => {
      await router.navigate({ to: "/settings" });
    });
    expect(router.state.location.pathname).toBe("/settings");

    emit({
      target: {
        conversationId: "conv_1",
        groupId: "grp_1",
        workspaceId: "ws_personal",
      },
      type: "clicked",
    });

    await waitFor(() => expect(router.state.location.pathname).toBe("/"));
  });

  it("navigates to the task request detail route on task-request-clicked", async () => {
    const { emit, ready, router, selectedWorkspaces } = setup("/tasks");
    await ready();

    emit({
      requestId: "trq_42",
      type: "task-request-clicked",
    });

    await waitFor(() =>
      expect(router.state.location.pathname).toBe("/inbox/request/trq_42")
    );
    expect(selectedWorkspaces).toEqual([]);
  });

  it("leaves routed /settings and navigates to Home to focus Router without expanding the floating window", async () => {
    const { emit, getFloating, ready, router, selectedWorkspaces } = setup("/tasks", {
      floatingRouter: true,
    });
    await ready();
    await act(async () => {
      await router.navigate({ to: "/settings" });
    });
    expect(router.state.location.pathname).toBe("/settings");
    expect(getFloating().isOpen).toBe(false);
    expect(getFloating().isExpanded).toBe(false);

    emit({
      target: {
        conversationId: "conv_1",
        groupId: "grp_1",
        workspaceId: "ws_personal",
      },
      type: "clicked",
    });

    await waitFor(() => {
      expect(router.state.location.pathname).toBe("/");
      expect(getFloating().isOpen).toBe(true);
      expect(getFloating().isExpanded).toBe(false);
      expect(
        (router.state.location.search as { router?: unknown }).router
      ).toBeUndefined();
    });
    expect(selectedWorkspaces).toEqual(["ws_personal"]);
  });

  it("opens and expands the floating Router when landing on /?router=expanded and clears the param", async () => {
    const { getFloating, ready, router } = setup("/?router=expanded", {
      floatingRouter: true,
    });
    await ready();

    await waitFor(() => {
      expect(getFloating().isOpen).toBe(true);
      expect(getFloating().isExpanded).toBe(true);
      expect(
        (router.state.location.search as { router?: unknown }).router
      ).toBeUndefined();
    });
  });

  it("clears /?router=expanded when floating layout is disabled", async () => {
    const { getFloating, ready, router } = setup("/?router=expanded", {
      floatingRouter: false,
    });
    await ready();

    await waitFor(() => {
      expect(
        (router.state.location.search as { router?: unknown }).router
      ).toBeUndefined();
    });
    expect(getFloating().isOpen).toBe(false);
  });

  it("opens and expands Router in place when preload replays a buffered click on subscribe", async () => {
    let pending: MessageNotificationEvent | undefined = {
      target: {
        conversationId: "conv_1",
        groupId: "grp_1",
        workspaceId: "ws_personal",
      },
      type: "clicked",
    };
    const bridge = installNativeBridgeMock({ platform: "electron", os: "macos" });
    bridge.messageNotifications.onEvent = (listener) => {
      if (pending) {
        const buffered = pending;
        pending = undefined;
        listener(buffered);
      }
      return () => undefined;
    };

    const selectedWorkspaces: string[] = [];
    const core = createScriptedCore({
      calls: (name, params) => {
        if (name === "workspace.select") {
          const { workspace } = params as { workspace: string };
          selectedWorkspaces.push(workspace);
        }
        return null;
      },
    });

    let floatingState: ReturnType<typeof useOptionalRouterChatFloatingState> = null;
    function FloatingProbe() {
      floatingState = useOptionalRouterChatFloatingState();
      return null;
    }

    const rootRoute = createRootRoute({
      component: () => (
        <CommaSettingsOverlayProvider>
          <RouterChatFloatingProvider enabled>
            <MessageNotificationSync />
            <FloatingProbe />
            <Outlet />
          </RouterChatFloatingProvider>
        </CommaSettingsOverlayProvider>
      ),
    });
    const tasksRoute = createRoute({
      getParentRoute: () => rootRoute,
      path: "/tasks",
      component: () => null,
    });
    const router = createRouter({
      routeTree: rootRoute.addChildren([tasksRoute]),
      history: createMemoryHistory({ initialEntries: ["/tasks"] }),
    });

    render(<RouterProvider router={router} />, {
      wrapper: ({ children }: { children: ReactNode }) => core.wrap(children),
    });

    await waitFor(() => {
      expect(floatingState?.isOpen).toBe(true);
      expect(floatingState?.isExpanded).toBe(true);
    });
    expect(router.state.location.pathname).toBe("/tasks");
    expect(selectedWorkspaces).toEqual(["ws_personal"]);
  });

  it("navigates to Home thread deep link and closes settings on hot thread notification click", async () => {
    const { emit, getFloating, getOverlay, ready, router, selectedWorkspaces } = setup(
      "/tasks",
      { floatingRouter: true }
    );
    await ready();
    act(() => {
      getOverlay().openSettings();
    });
    expect(getOverlay().open).toBe(true);

    emit({
      target: {
        conversationId: "conv_1",
        groupId: "grp_1",
        messageId: "msg_reply_1",
        threadRootMessageId: "msg_root_1",
        workspaceId: "ws_personal",
      },
      type: "clicked",
    } as MessageNotificationEvent);

    await waitFor(() => {
      expect(router.state.location.pathname).toBe("/");
      expect(router.state.location.search).toEqual({
        message: "msg_reply_1",
        thread: "msg_root_1",
        workspace: "ws_personal",
      });
    });
    expect(getOverlay().open).toBe(false);
    expect(getFloating().isOpen).toBe(false);
    expect(selectedWorkspaces).toEqual(["ws_personal"]);
  });

  it("preserves Home thread deep link when preload replays a buffered thread click on rebuilt window", async () => {
    let pending: MessageNotificationEvent | undefined = {
      target: {
        conversationId: "conv_1",
        groupId: "grp_1",
        messageId: "msg_reply_2",
        threadRootMessageId: "msg_root_2",
        workspaceId: "ws_personal",
      },
      type: "clicked",
    } as MessageNotificationEvent;
    const bridge = installNativeBridgeMock({ platform: "electron", os: "macos" });
    bridge.messageNotifications.onEvent = (listener) => {
      if (pending) {
        const buffered = pending;
        pending = undefined;
        listener(buffered);
      }
      return () => undefined;
    };

    const selectedWorkspaces: string[] = [];
    const core = createScriptedCore({
      calls: (name, params) => {
        if (name === "workspace.select") {
          const { workspace } = params as { workspace: string };
          selectedWorkspaces.push(workspace);
        }
        return null;
      },
    });

    const floatingRef: {
      current: ReturnType<typeof useOptionalRouterChatFloatingState>;
    } = { current: null };
    function FloatingProbe() {
      floatingRef.current = useOptionalRouterChatFloatingState();
      return null;
    }

    const rootRoute = createRootRoute({
      component: () => (
        <CommaSettingsOverlayProvider>
          <RouterChatFloatingProvider enabled>
            <MessageNotificationSync />
            <FloatingProbe />
            <Outlet />
          </RouterChatFloatingProvider>
        </CommaSettingsOverlayProvider>
      ),
    });
    const homeRoute = createRoute({
      getParentRoute: () => rootRoute,
      path: "/",
      component: () => null,
    });
    const router = createRouter({
      routeTree: rootRoute.addChildren([homeRoute]),
      history: createMemoryHistory({
        initialEntries: [
          "/?thread=msg_root_2&workspace=ws_personal&message=msg_reply_2",
        ],
      }),
    });

    render(<RouterProvider router={router} />, {
      wrapper: ({ children }: { children: ReactNode }) =>
        core.wrap(<RouterThreadsOn>{children}</RouterThreadsOn>),
    });

    await waitFor(() => {
      expect(floatingRef.current).not.toBeNull();
      expect(selectedWorkspaces).toEqual(["ws_personal"]);
      expect(router.state.location.pathname).toBe("/");
      expect(router.state.location.search).toEqual({
        message: "msg_reply_2",
        thread: "msg_root_2",
        workspace: "ws_personal",
      });
    });
    expect(floatingRef.current?.isOpen).toBe(false);
  });

  it("closes an open floating Router and opens Home thread deep link on thread notification click", async () => {
    const { emit, getFloating, getFloatingActions, ready, router, selectedWorkspaces } =
      setup("/tasks", { floatingRouter: true });
    await ready();
    act(() => {
      getFloatingActions().open({ expanded: true, focus: true });
    });
    expect(getFloating().isOpen).toBe(true);

    emit({
      target: {
        conversationId: "conv_1",
        groupId: "grp_1",
        threadRootMessageId: "msg_root_3",
        workspaceId: "ws_personal",
      },
      type: "clicked",
    } as MessageNotificationEvent);

    await waitFor(() => {
      expect(router.state.location.pathname).toBe("/");
      expect(router.state.location.search).toEqual({
        thread: "msg_root_3",
        workspace: "ws_personal",
      });
      expect(getFloating().isOpen).toBe(false);
    });
    expect(selectedWorkspaces).toEqual(["ws_personal"]);
  });

  it("switches workspace and navigates to Home thread deep link when clicking another workspace's thread notification", async () => {
    const { emit, ready, router, selectedWorkspaces } = setup("/", {
      floatingRouter: true,
    });
    await ready();

    emit({
      target: {
        conversationId: "conv_team",
        groupId: "grp_team",
        messageId: "msg_team_reply",
        threadRootMessageId: "msg_team_root",
        workspaceId: "ws_team",
      },
      type: "clicked",
    } as MessageNotificationEvent);

    await waitFor(() => {
      expect(router.state.location.pathname).toBe("/");
      expect(router.state.location.search).toEqual({
        message: "msg_team_reply",
        thread: "msg_team_root",
        workspace: "ws_team",
      });
    });
    expect(selectedWorkspaces).toEqual(["ws_team"]);
  });

  it("opens the Router chat, not a thread, for a thread's notification while Router threads are off", async () => {
    const { emit, getFloating, ready, router, selectedWorkspaces } = setup("/tasks", {
      floatingRouter: true,
      routerThreads: false,
    });
    await ready();

    emit({
      target: {
        conversationId: "conv_1",
        groupId: "grp_1",
        messageId: "msg_reply_4",
        threadRootMessageId: "msg_root_4",
        workspaceId: "ws_personal",
      },
      type: "clicked",
    } as MessageNotificationEvent);

    // As any message's notification: the floating Router opens, and no thread link is followed.
    await waitFor(() => expect(getFloating().isOpen).toBe(true));
    expect(getFloating().isExpanded).toBe(true);
    expect(router.state.location.pathname).toBe("/tasks");
    expect(router.state.location.search).toEqual({});
    expect(selectedWorkspaces).toEqual(["ws_personal"]);
  });
});
