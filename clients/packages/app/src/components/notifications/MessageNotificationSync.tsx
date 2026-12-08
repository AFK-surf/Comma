import { getNativeBridge } from "@comma/native-bridge";
import { useNavigate, useRouter } from "@tanstack/react-router";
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
      if (routerFloating?.enabled) {
        if (onSettingsRoute) void navigate({ to: "/" });
        routerFloating.open({ focus: true });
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
