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
import { MessageNotificationSync } from "../MessageNotificationSync";

function setup(initialPath = "/tasks") {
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

  const rootRoute = createRootRoute({
    component: () => (
      <CommaSettingsOverlayProvider>
        <MessageNotificationSync />
        <OverlayProbe />
        <Outlet />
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
    wrapper: ({ children }: { children: ReactNode }) => core.wrap(children),
  });

  return {
    emit: (event: MessageNotificationEvent) => {
      act(() => {
        emitNotificationEvent?.(event);
      });
    },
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
});
