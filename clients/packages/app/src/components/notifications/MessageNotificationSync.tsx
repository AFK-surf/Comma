import { getNativeBridge } from "@comma/native-bridge";
import { useNavigate, useRouter } from "@tanstack/react-router";
import { useEffect } from "react";
import { useSelectWorkspace } from "../activeWorkspace";
import { isSettingsPath } from "../productShellPaths";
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

  useEffect(() => {
    if (!isDesktop) return;

    return bridge.messageNotifications.onEvent((event) => {
      if (!isSettingsPath(router.state.location.pathname)) closeSettings();
      if (event.type === "task-request-clicked") {
        void navigate({
          params: { requestId: event.requestId },
          to: "/inbox/request/$requestId",
        });
        return;
      }
      selectWorkspace(event.target.workspaceId);
      void navigate({ to: "/" });
    });
  }, [bridge, closeSettings, isDesktop, navigate, router, selectWorkspace]);

  return null;
}
