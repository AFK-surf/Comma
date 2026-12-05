import { useTopic } from "@comma/core-client";
import { useCommaMessages } from "@comma/i18n/react";
import { uiClock, type CancelUiTimer } from "@comma/ui/clock";
import { memo, useEffect, useRef, useState } from "react";
import {
  screenPageId,
  useOptionalChatSidebar,
} from "../../chat-sidebar/ChatSidebarContext";
import { ScreenStreamWindow } from "../../remote-screen/ScreenStreamWindow";
import { useDeviceScreenSource } from "../../remote-screen/useDeviceScreenSource";
import { useScreenDevicesEnabled } from "../../remote-screen/useScreenListing";
import type { CodingPanelTarget } from "./CodingSession";

// macOS clears NSWindowOcclusionStateVisible for ~500 ms across fullscreen Space
// transitions, flipping `document.visibilityState` to "hidden". Keeping an open
// view alive while fullscreen (and briefly across hidden transitions) prevents
// unmounting `document.fullscreenElement` mid-animation—which drops HTML
// fullscreen and bounces the window back out—and avoids tearing down the stream
// across the exit-fullscreen animation.
const HIDE_RELEASE_MS = 1_500;

function useDocumentVisible(): boolean {
  const [visible, setVisible] = useState(
    () => typeof document === "undefined" || document.visibilityState === "visible"
  );
  const visibleRef = useRef(visible);
  useEffect(() => {
    if (typeof document === "undefined") return undefined;
    let cancelHide: CancelUiTimer | undefined;
    const clearHide = () => {
      cancelHide?.();
      cancelHide = undefined;
    };
    const update = (next: boolean) => {
      visibleRef.current = next;
      setVisible(next);
    };
    const sync = () => {
      clearHide();
      if (document.visibilityState === "visible") {
        update(true);
        return;
      }
      if (!visibleRef.current || document.fullscreenElement) return;
      cancelHide = uiClock.after(HIDE_RELEASE_MS, () => {
        cancelHide = undefined;
        if (document.visibilityState !== "visible" && !document.fullscreenElement) {
          update(false);
        }
      });
    };
    sync();
    document.addEventListener("visibilitychange", sync);
    document.addEventListener("fullscreenchange", sync);
    return () => {
      clearHide();
      document.removeEventListener("visibilitychange", sync);
      document.removeEventListener("fullscreenchange", sync);
    };
  }, []);
  return visible;
}

/**
 * A coding Task's sandbox's screen, live, floating in the top-right corner of
 * the conversation pane: for the Task's owner (`owner`, the sandbox's
 * `place.screenOwner`), mounted while something is on that screen
 * (`place.screenActive`: a Session is using its browser on it). `device` is the
 * Device the sandbox runs as (`place.screenDevice`). It only looks; it stays
 * hidden until its first frame arrives, can be dragged or closed, opens in the
 * side panel on expand, and hides while the screen already has a tab there.
 *
 * It asks nothing by itself. It opens a view only while the page is visible,
 * keeps an open view across fullscreen and brief occlusion transitions, and
 * asks the sandbox to show its screen as it opens and while it is open
 * (`devices.openScreenView` with `task`).
 */
export const CodingScreenInline = memo(function CodingScreenInline({
  coding,
  owner,
  device,
  groupId,
  containment,
}: {
  coding: CodingPanelTarget;
  owner: string;
  device: string;
  groupId: string;
  /** The conversation pane the floating card docks inside (clear of right-hand panels). */
  containment?: HTMLElement | null | undefined;
}) {
  const enabled = useScreenDevicesEnabled();
  const sidebar = useOptionalChatSidebar();
  const visible = useDocumentVisible();
  const { value: session } = useTopic({ topic: "session" });
  const mine = session?.phase === "signed_in" && session.userId === owner;
  const { workspaceId, taskId } = coding;
  const key = `${taskId}\n${device}`;
  const [closedKey, setClosedKey] = useState<string>();
  if (!enabled || !mine || !visible || closedKey === key) return null;
  const page = { device, apps: [], target: "display" as const };
  const inPanel =
    sidebar?.isOpen === true &&
    sidebar.activeSession?.screenPages?.some(
      (open) => open.id === screenPageId(page)
    ) === true;
  if (inPanel) return null;
  return (
    <CodingScreenFloating
      containment={containment}
      device={device}
      onClose={() => setClosedKey(key)}
      onExpand={
        sidebar
          ? () =>
              sidebar.openScreen(
                sidebar.activeHost ?? {
                  workspaceId,
                  groupId,
                  conversationId: taskId,
                },
                { ...page, workspaceId, task: taskId }
              )
          : undefined
      }
      task={taskId}
      workspace={workspaceId}
    />
  );
});

function CodingScreenFloating({
  workspace,
  device,
  task,
  containment,
  onExpand,
  onClose,
}: {
  workspace: string;
  device: string;
  task: string;
  containment: HTMLElement | null | undefined;
  onExpand: (() => void) | undefined;
  onClose(): void;
}) {
  const messages = useCommaMessages();
  const source = useDeviceScreenSource(workspace, device, [], undefined, task);
  return (
    <ScreenStreamWindow
      appName={undefined}
      containment={containment}
      deckKey={`sandbox\n${task}\n${device}`}
      deviceName={messages.coding_screen_live()}
      hideName
      initialTarget="display"
      looks
      onClose={onClose}
      onExpand={onExpand}
      source={source}
    />
  );
}
