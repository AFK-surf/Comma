import { getNativeBridge } from "@comma/native-bridge";
import { useNavigate, useRouter, useRouterState } from "@tanstack/react-router";
import { useEffect } from "react";
import { useSelectWorkspace } from "../activeWorkspace";
import { isSettingsPath } from "../productShellPaths";
import { useOptionalRouterChatFloatingActions } from "../router-floating/RouterChatFloatingContext";
import { useCommaSettingsOverlay } from "../settingsOverlay";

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
  ]);

  return null;
}
