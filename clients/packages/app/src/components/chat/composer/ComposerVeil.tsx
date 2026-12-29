import { uiClock } from "@comma/ui/clock";
import { isReducedMotionEnabled } from "@comma/ui/tokens";
import { AGENT_CARD_EXIT_MS } from "../agent-card/AgentCard";
import { useEffect, useLayoutEffect, useRef, useState, type RefObject } from "react";
import { createPortal } from "react-dom";

/**
 * Over the conversation while its composer writes something else than a message:
 * the thread steps back and the composer does not. A press on it, or Esc from
 * anywhere, leaves.
 */
export function ComposerVeil({
  composer,
  onLeave,
  open,
}: {
  composer: RefObject<HTMLElement | null>;
  onLeave: (() => void) | undefined;
  open: boolean;
}) {
  const [pane, setPane] = useState<Element | null>(null);
  useLayoutEffect(() => {
    if (open) setPane(composer.current?.closest(".comma-chat-drop-zone") ?? null);
    else if (pane)
      return uiClock.after(isReducedMotionEnabled() ? 0 : AGENT_CARD_EXIT_MS, () =>
        setPane(null)
      );
    return undefined;
  }, [composer, open, pane]);

  const leave = useRef(onLeave);
  useLayoutEffect(() => {
    leave.current = onLeave;
  });
  useEffect(() => {
    if (!open) return undefined;
    // The composer has its own Esc, and so has a menu: each is over before this hears of it.
    const onKey = (event: KeyboardEvent) => {
      if (event.key !== "Escape" || event.defaultPrevented) return;
      // Home stays there while another page shows, and Esc is that page's.
      if (composer.current?.checkVisibility?.({ visibilityProperty: true }) === false)
        return;
      event.preventDefault();
      leave.current?.();
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [composer, open]);

  return pane
    ? createPortal(
        // oxlint-disable-next-line jsx-a11y/click-events-have-key-events, jsx-a11y/no-static-element-interactions -- Esc and the mode's own close button do the same.
        <div
          aria-hidden
          className="comma-composer-veil"
          data-leaving={open ? undefined : ""}
          data-testid="composer-veil"
          onClick={() => leave.current?.()}
        />,
        pane
      )
    : null;
}
