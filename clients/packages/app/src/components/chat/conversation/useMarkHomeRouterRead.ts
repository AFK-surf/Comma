import type { ChatThreadScope } from "@comma/chat-contract";
import { useCall } from "@comma/core-client";
import { useEffect, useRef, type RefObject } from "react";

/**
 * Advances the server's Home Router read position (`notifications.readRouter`)
 * when the person views or interacts with the active Home conversation.
 *
 * Unlike auto-acknowledging every incoming message on mount/update, this waits
 * for a focus transition or user input event (`pointerdown`, `keydown`,
 * `wheel`, or returning to the Home surface while focused) so a reminder that
 * arrives while the desktop app was left open unattended stays unread for
 * fallback delivery.
 *
 * `scope` says what the reader saw: with thread replies folded (`main`) the
 * main chat's read position moves and each thread keeps its own unread state.
 */
export function useMarkHomeRouterRead({
  enabled,
  groupId,
  latestAssistantMessageId,
  scope,
  surfaceRef,
}: {
  enabled: boolean;
  groupId?: string | undefined;
  latestAssistantMessageId?: string | undefined;
  scope?: ChatThreadScope | undefined;
  surfaceRef?: RefObject<HTMLElement | null> | undefined;
}): void {
  const call = useCall();
  const acknowledgedRef = useRef<string | null>(null);
  const wasSurfaceActiveRef = useRef(false);

  useEffect(() => {
    const surfaceActive = Boolean(enabled && groupId);
    const becameActive = surfaceActive && !wasSurfaceActiveRef.current;
    wasSurfaceActiveRef.current = surfaceActive;

    if (!surfaceActive || !groupId || !latestAssistantMessageId) return;

    const key = `${groupId}:${latestAssistantMessageId}:${scope ?? ""}`;
    const acknowledge = () => {
      if (typeof document !== "undefined") {
        if (document.visibilityState === "hidden") return;
        if (typeof document.hasFocus === "function" && !document.hasFocus()) return;
      }
      if (acknowledgedRef.current === key) return;
      acknowledgedRef.current = key;
      void call("notifications.readRouter", {
        group: groupId,
        messageId: latestAssistantMessageId,
        ...(scope ? { scope } : {}),
      }).catch(() => {
        if (acknowledgedRef.current === key) acknowledgedRef.current = null;
      });
    };

    const acknowledgeOnInteraction = (event: Event) => {
      const surface = surfaceRef?.current;
      if (surface && event.target instanceof Node && !surface.contains(event.target)) {
        return;
      }
      acknowledge();
    };

    const acknowledgeOnFocus = () => {
      const surface = surfaceRef?.current;
      if (surface && typeof document !== "undefined") {
        const active = document.activeElement;
        const activeRoute =
          active instanceof Element ? active.closest(".comma-chat-route") : null;
        if (activeRoute && activeRoute !== surface) return;
      }
      acknowledge();
    };

    if (becameActive) {
      acknowledge();
    }

    if (typeof window === "undefined" || typeof document === "undefined") return;

    const onVisibilityChange = () => {
      if (document.visibilityState !== "hidden") acknowledgeOnFocus();
    };

    window.addEventListener("focus", acknowledgeOnFocus);
    window.addEventListener("pointerdown", acknowledgeOnInteraction, { passive: true });
    window.addEventListener("keydown", acknowledgeOnInteraction);
    window.addEventListener("wheel", acknowledgeOnInteraction, { passive: true });
    document.addEventListener("visibilitychange", onVisibilityChange);

    return () => {
      window.removeEventListener("focus", acknowledgeOnFocus);
      window.removeEventListener("pointerdown", acknowledgeOnInteraction);
      window.removeEventListener("keydown", acknowledgeOnInteraction);
      window.removeEventListener("wheel", acknowledgeOnInteraction);
      document.removeEventListener("visibilitychange", onVisibilityChange);
    };
  }, [call, enabled, groupId, latestAssistantMessageId, scope, surfaceRef]);
}
