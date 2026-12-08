import { useCommaMessages } from "@comma/i18n/react";
import { uiClock } from "@comma/ui/clock";
import {
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
  type CSSProperties,
} from "react";
import { InboxRowDestinationContext } from "../inbox/InboxGroup";
import { InboxRoute } from "../inbox/InboxRoute";
import { InboxLaunchProvider } from "../inbox/TaskRequestInbox";
import { TaskSequenceSourceProvider } from "../tasks/taskSequence";
import {
  useNotificationsPopoverMode,
  useOptionalNotificationsPopoverActions,
} from "./NotificationsPopoverContext";

/** The popover's exit transition in notifications-popover.css, plus one frame. */
const NOTIFICATIONS_SETTLE_MS = 180;
/** Gap between the icon rail and the popover. */
const RAIL_GAP = 6;
/** Distance kept from the window's edges. */
const EDGE_INSET = 12;
/** Where it opens with no bell to sit beside (the rail folded away): below the window bar. */
const FALLBACK_POSITION = { left: EDGE_INSET, top: 56 } as const;

/** Any trigger inside the popover that currently owns an open portaled menu. */
const openDescendantMenuSelector =
  'button[aria-expanded="true"], [role="button"][aria-expanded="true"]';

/** Portaled overlays (menus, dropdowns, dialogs) that should not count as an outside click. */
const portaledOverlaySelector =
  '[data-slot="menu-popover"], [data-slot="dropdown-popover"], [role="dialog"], [role="alertdialog"]';

/** Open overlays that take Escape priority when focus is outside the popover. */
const activeOverlaySelector =
  '[role="dialog"], [role="alertdialog"], [data-slot="menu-popover"]:not([data-exiting]), [data-slot="dropdown-popover"]:not([data-exiting])';

/** A row that opens what it is about: pressing it in a hover popover closes the popover. */
const openingRowSelector = [
  '[data-testid="inbox-item"]',
  '[data-testid="inbox-task-request"]',
  '[data-testid="inbox-task-request-sent"]',
  '[data-testid="inbox-collaboration-invite"]',
].join(", ");

/**
 * The Notifications popover beside the icon rail's bell, Slack's Activity
 * style. Nothing mounts and nothing is read until it first opens; once closed
 * and its exit has played, its content is skipped with `content-visibility`
 * (never `visibility`, which would restyle the whole list).
 */
export function NotificationsPopover() {
  const actions = useOptionalNotificationsPopoverActions();
  const mode = useNotificationsPopoverMode();
  const messages = useCommaMessages();
  const open = mode !== "closed";
  const [mounted, setMounted] = useState(false);
  if (open && !mounted) setMounted(true);
  const [settledClosed, setSettledClosed] = useState(true);
  if (open && settledClosed) setSettledClosed(false);
  const [position, setPosition] = useState<{ left: number; top: number }>(
    FALLBACK_POSITION
  );
  const panelRef = useRef<HTMLElement | null>(null);
  const pointerInsideRef = useRef(false);

  const hasOpenDescendantMenu = () =>
    Boolean(panelRef.current?.querySelector(openDescendantMenuSelector));

  // Beside the rail, level with the bell; the list fills the window's height below.
  // A folded rail leaves no bell to measure: it opens below the window bar.
  useLayoutEffect(() => {
    if (!open) return undefined;
    const place = () => {
      const anchor = actions?.anchor();
      const rect = anchor?.getBoundingClientRect();
      const next =
        anchor && rect && rect.width > 0
          ? {
              left: Math.max(
                EDGE_INSET,
                Math.round(
                  (
                    anchor.closest<HTMLElement>(".comma-sidebar-body") ?? anchor
                  ).getBoundingClientRect().right + RAIL_GAP
                )
              ),
              top: Math.max(EDGE_INSET, Math.round(rect.top)),
            }
          : FALLBACK_POSITION;
      setPosition((current) =>
        current.left === next.left && current.top === next.top ? current : next
      );
    };
    place();
    window.addEventListener("resize", place);
    return () => window.removeEventListener("resize", place);
  }, [actions, open]);

  useEffect(() => {
    const node = panelRef.current;
    if (!node || open || settledClosed) return undefined;
    const settle = () => setSettledClosed(true);
    const onEnd = (event: TransitionEvent) => {
      if (event.target === node && event.propertyName === "opacity") settle();
    };
    node.addEventListener("transitionend", onEnd);
    node.addEventListener("transitioncancel", onEnd);
    const cancelFallback = uiClock.after(NOTIFICATIONS_SETTLE_MS, settle);
    return () => {
      node.removeEventListener("transitionend", onEnd);
      node.removeEventListener("transitioncancel", onEnd);
      cancelFallback();
    };
  }, [open, settledClosed]);

  // Browser/trackpad history navigation closes the popover.
  useEffect(() => {
    if (!open) return undefined;
    const onPopState = () => actions?.close();
    window.addEventListener("popstate", onPopState);
    return () => window.removeEventListener("popstate", onPopState);
  }, [actions, open]);

  // Clicking outside the popover (and outside the bell or any portaled
  // menu/dialog opened from it) closes it.
  useEffect(() => {
    const node = panelRef.current;
    if (!node || !open) return undefined;
    const onPointerDown = (event: PointerEvent) => {
      if (!(event.target instanceof Node)) return;
      if (node.contains(event.target)) return;
      if (actions?.anchor()?.contains(event.target)) return;
      if (
        event.target instanceof Element &&
        event.target.closest(portaledOverlaySelector)
      ) {
        return;
      }
      // Let an open descendant menu handle the first outside click itself.
      if (hasOpenDescendantMenu()) return;
      actions?.close();
    };
    document.addEventListener("pointerdown", onPointerDown, true);
    return () => document.removeEventListener("pointerdown", onPointerDown, true);
  }, [actions, open]);

  // Escape closes the popover after any menu or dialog inside/above it has
  // closed, unless focus is inside the floating Router window.
  useEffect(() => {
    const node = panelRef.current;
    if (!node || !open) return undefined;
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key !== "Escape" || event.defaultPrevented || event.isComposing) {
        return;
      }
      if (!(event.target instanceof Node)) return;
      const onBell = actions?.anchor()?.contains(event.target) === true;
      const insidePopover = node.contains(event.target);
      if (!insidePopover && !onBell) {
        if (document.querySelector(activeOverlaySelector)) return;
        if (
          event.target instanceof Element &&
          event.target.closest('[data-testid="floating-router-window"]')
        ) {
          return;
        }
      }
      event.preventDefault();
      actions?.close();
      actions?.anchor()?.querySelector<HTMLElement>("a, button")?.focus();
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [actions, open]);

  // Opening a row from a hover popover closes it; a pinned one stays for the next row.
  // A native listener: a press by pointer or by keyboard on a row arrives as a click.
  useEffect(() => {
    const node = panelRef.current;
    if (!node || mode !== "hover") return undefined;
    const onClick = (event: Event) => {
      if (event.target instanceof Element && event.target.closest(openingRowSelector)) {
        actions?.close();
      }
    };
    node.addEventListener("click", onClick);
    return () => node.removeEventListener("click", onClick);
  }, [actions, mode, mounted]);

  // Portaled menus opened from inside the popover (filter, actions, row menu)
  // render outside this DOM subtree, so moving the pointer onto them fires
  // pointerLeave on the panel. Hold a hover popover open for as long as any
  // descendant menu stays expanded, and release once the menu closes if the
  // pointer is no longer on the panel or the bell.
  useEffect(() => {
    const node = panelRef.current;
    if (!node || mode !== "hover" || typeof MutationObserver === "undefined") {
      return undefined;
    }
    let menuWasOpen = Boolean(node.querySelector(openDescendantMenuSelector));
    const observer = new MutationObserver(() => {
      const menuOpen = Boolean(node.querySelector(openDescendantMenuSelector));
      if (menuOpen === menuWasOpen) return;
      menuWasOpen = menuOpen;
      if (menuOpen) {
        actions?.hoverStart();
        return;
      }
      const stillHovered =
        pointerInsideRef.current ||
        node.matches(":hover") ||
        actions?.anchor()?.matches(":hover") === true;
      if (!stillHovered) {
        actions?.hoverEnd();
      }
    });
    observer.observe(node, {
      attributeFilter: ["aria-expanded"],
      attributes: true,
      subtree: true,
    });
    return () => observer.disconnect();
  }, [actions, mode, mounted]);

  // If the popover itself closes (shortcut, bell toggle, row open) while a
  // portaled descendant menu (and optional submenu) is expanded, dismiss it so
  // no menu stays floating over the underlying page.
  useEffect(() => {
    const node = panelRef.current;
    if (!node || open) return;
    pointerInsideRef.current = false;
    for (let depth = 0; depth < 3; depth += 1) {
      if (!node.querySelector(openDescendantMenuSelector)) break;
      document.dispatchEvent(
        new KeyboardEvent("keydown", { bubbles: true, cancelable: true, key: "Escape" })
      );
    }
  }, [open]);

  if (!actions?.enabled || !mounted) return null;

  const style = {
    "--comma-notifications-left": `${position.left}px`,
    "--comma-notifications-top": `${position.top}px`,
  } as CSSProperties;

  return (
    <section
      aria-hidden={open ? undefined : true}
      aria-label={messages.notifications_title()}
      className="comma-notifications-popover"
      data-mode={mode}
      data-open={open ? "true" : "false"}
      data-testid="notifications-popover"
      inert={open ? undefined : true}
      onPointerEnter={() => {
        pointerInsideRef.current = true;
        actions.hoverStart();
      }}
      onPointerLeave={() => {
        pointerInsideRef.current = false;
        if (hasOpenDescendantMenu()) return;
        actions.hoverEnd();
      }}
      ref={panelRef}
      style={style}
    >
      <div
        className="comma-notifications-popover-body"
        data-comma-surface-paused={open ? undefined : "true"}
        style={!open && settledClosed ? { contentVisibility: "hidden" } : undefined}
      >
        <InboxRowDestinationContext.Provider value="task">
          <TaskSequenceSourceProvider>
            <InboxLaunchProvider>
              <InboxRoute active={open} variant="popover" />
            </InboxLaunchProvider>
          </TaskSequenceSourceProvider>
        </InboxRowDestinationContext.Provider>
      </div>
    </section>
  );
}
