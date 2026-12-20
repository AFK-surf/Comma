import { getNativeBridge } from "@comma/native-bridge";
import { useNavigate, useRouter, useRouterState } from "@tanstack/react-router";
import { useEffect } from "react";
import { useSelectWorkspace } from "../activeWorkspace";
import { isSettingsPath } from "../productShellPaths";
import { useOptionalRouterChatFloatingActions } from "../router-floating/RouterChatFloatingContext";
import { routerThreadHomeSearch } from "../router-threads/HomeThreadDeepLink";
import { useRouterThreadsEnabled } from "../router-threads/routerThreadHost";
import { useCommaSettingsOverlay } from "../settingsOverlay";

function readTargetString(target: object, key: string): string | undefined {
  if (!(key in target)) return undefined;
  const value: unknown = Reflect.get(target, key);
  return typeof value === "string" && value.length > 0 ? value : undefined;
}

/**
 * Bridges a click on a Main-raised message notification back into the product
 * window, so it lands on the Router chat. Main owns the banner, its sound and
 * the app icon badge, so System Settings governs all three.
 */
export function MessageNotificationSync() {
  const bridge = getNativeBridge();
  const isDesktop = bridge.platform === "electron";
  const navigate = useNavigate();
  const router = useRouter();
  const selectWorkspace = useSelectWorkspace();
  const { closeSettings } = useCommaSettingsOverlay();
  const routerFloating = useOptionalRouterChatFloatingActions();
  // Without Router threads a thread's notification opens the Router chat, as any other.
  const threadsEnabled = useRouterThreadsEnabled();
  const routeRouter = useRouterState({
    select: (state) => {
      if (state.location.pathname !== "/") return undefined;
      const routerParam = (state.location.search as { router?: unknown }).router;
      return routerParam === "expanded" || routerParam === "open"
        ? routerParam
        : undefined;
    },
  });

  useEffect(() => {
    if (!routeRouter) return;
    closeSettings();
    if (routerFloating?.enabled) {
      routerFloating.open({
        expanded: routeRouter === "expanded",
        focus: true,
      });
    }
    void navigate({
      replace: true,
      search: (search) => ({ ...search, router: undefined }),
      to: "/",
    });
  }, [closeSettings, navigate, routeRouter, routerFloating]);

  useEffect(() => {
    if (!isDesktop) return;

    return bridge.messageNotifications.onEvent((event) => {
      const onSettingsRoute = isSettingsPath(router.state.location.pathname);
      if (!onSettingsRoute) closeSettings();
      if (event.type === "task-request-clicked") {
        void navigate({
          params: { requestId: event.requestId },
          to: "/inbox/request/$requestId",
        });
        return;
      }
      const threadRootMessageId = threadsEnabled
        ? readTargetString(event.target, "threadRootMessageId")
        : undefined;
      if (threadRootMessageId) {
        const messageId = readTargetString(event.target, "messageId");
        closeSettings();
        routerFloating?.close();
        selectWorkspace(event.target.workspaceId);
        void navigate({
          search: routerThreadHomeSearch({
            messageId,
            rootMessageId: threadRootMessageId,
            workspaceId: event.target.workspaceId,
          }),
          to: "/",
        });
        return;
      }
      selectWorkspace(event.target.workspaceId);
      if (onSettingsRoute) {
        void navigate({ search: { router: "open" }, to: "/" });
      } else if (routerFloating?.enabled) {
        routerFloating.open({ expanded: true, focus: true });
      } else {
        void navigate({ to: "/" });
      }
    });
  }, [
    bridge,
    closeSettings,
    isDesktop,
    navigate,
    router,
    routerFloating,
    selectWorkspace,
    threadsEnabled,
  ]);

  return null;
}
