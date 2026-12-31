import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useId,
  useRef,
  useState,
} from "react";
import { Button as AriaButton } from "react-aria-components";
import { useThemeScopeAttributes } from "@comma/ui/components/theme-scope";
import { TooltipBubble } from "@comma/ui/components/tooltip";
import { uiClock, type CancelUiTimer } from "@comma/ui/clock";
import { createPortal } from "react-dom";
import { shellLayout } from "@comma/ui/tokens";
import { useCommaMessages } from "@comma/i18n/react";
import { sidebarRoom } from "./routeSplitLayout";
import { setSidebarWidth, type SidebarPage } from "./sidebarPreferences";

/** One arrow key press moves the seam this far. */
const KEY_STEP = 16;

function preventResizeSelection(event: Event) {
  event.preventDefault();
}

/**
 * The full-height seam between a page's sidebar and its canvas resizes or folds the sidebar and brings it back.
 *
 * It owns the gutter at the sidebar's edge and rides that edge as the sidebar folds (shell.css): the control that sat
 * beside the open sidebar ends up at the route's own edge, which is where a reader looks for a shut panel.
 *
 * A folded sidebar's indicator shows on folding and on any mouse movement in the window, then hides after one second
 * without one. An open one shows a short hint for three seconds when the mouse enters its content. Movement inside the
 * content does not restart the hint, and a press there (a tab, a row) ends it: the reader found what they came for.
 */
export function RouteSidebarHandle({
  canvasWants,
  controls,
  folded: collapsed,
  label,
  minWidth,
  onToggle,
  page,
}: {
  canvasWants: number | undefined;
  /** The sidebar's element id. */
  controls: string;
  folded: boolean;
  label: string;
  minWidth: number;
  onToggle: () => void;
  page: SidebarPage;
}) {
  const messages = useCommaMessages();
  const themeScope = useThemeScopeAttributes();
  const handleRef = useRef<HTMLButtonElement | null>(null);
  const stopResizeRef = useRef<((keep: boolean) => void) | null>(null);
  const draggedRef = useRef(false);
  const [resizing, setResizing] = useState(false);
  const tooltipId = useId();
  const [tooltipOpen, setTooltipOpen] = useState(false);
  const tooltipRef = useRef<HTMLDivElement | null>(null);
  const tooltipTimer = useRef<CancelUiTimer | null>(null);
  const pointerPosition = useRef({ x: 0, y: 0 });
  /** The sidebar's width as it is, and the widest the route lets it be. */
  const widths = () => {
    const layout = handleRef.current?.parentElement;
    const surface = layout?.querySelector<HTMLElement>(
      ":scope > .comma-route-sidebar > .comma-route-sidebar-surface"
    );
    if (!layout || !surface) return undefined;
    return {
      layout,
      now: surface.offsetWidth,
      max: Math.max(minWidth, sidebarRoom(layout.clientWidth, canvasWants)),
    };
  };
  const positionTooltip = useCallback(() => {
    const tooltip = tooltipRef.current;
    if (!tooltip) return;
    const { x, y } = pointerPosition.current;
    const halfHeight = tooltip.offsetHeight / 2;
    const left = Math.min(
      Math.max(x + 14, 8),
      Math.max(8, window.innerWidth - 8 - tooltip.offsetWidth)
    );
    const top = Math.min(
      Math.max(y, 8 + halfHeight),
      window.innerHeight - 8 - halfHeight
    );
    tooltip.style.transform = `translate3d(${left}px, ${top}px, 0)`;
  }, []);
  const cancelTooltipTimer = useCallback(() => {
    if (tooltipTimer.current !== null) tooltipTimer.current();
    tooltipTimer.current = null;
  }, []);
  const hideTooltip = useCallback(() => {
    cancelTooltipTimer();
    setTooltipOpen(false);
  }, [cancelTooltipTimer]);
  useEffect(() => cancelTooltipTimer, [cancelTooltipTimer]);
  useEffect(() => hideTooltip(), [collapsed, hideTooltip]);
  useLayoutEffect(() => {
    if (tooltipOpen) positionTooltip();
  }, [tooltipOpen, collapsed, positionTooltip]);

  useEffect(() => () => stopResizeRef.current?.(true), []);

  useEffect(() => {
    const handle = handleRef.current;
    const rail = document.getElementById(controls);
    if (!handle || !rail || collapsed) return;

    // At most one timer per open sidebar. Content movement does not renew it.
    // Only the handle changes, without layout reads or content renders.
    let hintTimer: CancelUiTimer | undefined;
    // One hint per visit, and only pointerleave ends a visit. When the content
    // under the mouse is replaced (the briefing loads, a list refreshes), the
    // browser fires pointerenter on the sidebar again without a pointerleave.
    let visiting = false;
    const hide = () => {
      hintTimer?.();
      handle.dataset.regionHint = "false";
    };
    const reveal = () => {
      visiting = true;
      hintTimer?.();
      handle.dataset.regionHint = "true";
      hintTimer = uiClock.after(3000, hide);
    };
    const enter = (event: PointerEvent) => {
      if (event.pointerType === "mouse" && !visiting) reveal();
    };
    const leave = () => {
      visiting = false;
      hide();
    };
    // The visit goes on (no new hint until the mouse leaves), but the hint is
    // not left standing beside what the reader is using.
    const press = () => hide();
    rail.addEventListener("pointerenter", enter);
    rail.addEventListener("pointerleave", leave);
    rail.addEventListener("pointerdown", press);
    // An opening sidebar can arrive underneath a stationary mouse.
    if (rail.matches(":hover")) reveal();
    return () => {
      hintTimer?.();
      rail.removeEventListener("pointerenter", enter);
      rail.removeEventListener("pointerleave", leave);
      rail.removeEventListener("pointerdown", press);
      delete handle.dataset.regionHint;
    };
  }, [collapsed, controls]);

  useEffect(() => {
    const handle = handleRef.current;
    if (!handle || !collapsed) return;

    // At most two local timers/listeners, one per folded sidebar.
    let idleTimer: CancelUiTimer | undefined;
    const reveal = () => {
      handle.dataset.mouseActive = "true";
      idleTimer?.();
      idleTimer = uiClock.after(1000, () => {
        handle.dataset.mouseActive = "false";
      });
    };
    const track = (event: PointerEvent) => {
      if (event.pointerType === "mouse") reveal();
    };

    reveal();
    window.addEventListener("pointermove", track, { capture: true, passive: true });
    return () => {
      idleTimer?.();
      window.removeEventListener("pointermove", track, true);
      delete handle.dataset.mouseActive;
    };
  }, [collapsed]);

  return (
    <>
      <AriaButton
        aria-controls={controls}
        {...(tooltipOpen ? { "aria-describedby": tooltipId } : {})}
        aria-expanded={!collapsed}
        aria-label={
          collapsed
            ? messages.home_expand_panel({ panel: label })
            : messages.home_collapse_panel({ panel: label })
        }
        className="comma-route-sidebar-handle"
        data-comma-functional-cursor=""
        data-no-press-feedback
        data-rail-seam=""
        data-testid={`${page}-sidebar-handle`}
        onPointerEnter={(event) => {
          if (event.pointerType !== "mouse" || event.buttons !== 0) return;
          pointerPosition.current = { x: event.clientX, y: event.clientY };
          cancelTooltipTimer();
          tooltipTimer.current = uiClock.after(300, () => {
            tooltipTimer.current = null;
            setTooltipOpen(true);
          });
        }}
        onPointerMove={(event) => {
          pointerPosition.current = { x: event.clientX, y: event.clientY };
          positionTooltip();
        }}
        onPointerLeave={hideTooltip}
        onFocus={(event) => {
          if (!event.currentTarget.matches(":focus-visible")) return;
          const box = event.currentTarget.getBoundingClientRect();
          pointerPosition.current = {
            x: box.x + box.width / 2,
            y: box.y + box.height / 2,
          };
          setTooltipOpen(true);
        }}
        onBlur={hideTooltip}
        onPointerDown={(event) => {
          hideTooltip();
          draggedRef.current = false;
          if (event.button !== 0 || collapsed) return;
          stopResizeRef.current?.(true);
          const handle = event.currentTarget;
          const start = widths();
          if (!start) return;
          const { layout, max } = start;
          let anchorX = event.clientX;
          let anchorWidth = start.now;
          const pointerId = event.pointerId;
          document.addEventListener("selectstart", preventResizeSelection, true);
          // The latest width only, once per frame, on the element that lays the two out: no render of either until
          // release commits it.
          const settled = layout.style.getPropertyValue("--comma-sidebar-preferred");
          let resizeFrame: CancelUiTimer | undefined;
          let pendingWidth: number | undefined;
          let previewedWidth: number | undefined;
          let stopped = false;
          const flushWidth = () => {
            resizeFrame?.();
            resizeFrame = undefined;
            if (pendingWidth === undefined || pendingWidth === previewedWidth) return;
            previewedWidth = pendingWidth;
            layout.style.setProperty(
              "--comma-sidebar-preferred",
              `${previewedWidth}px`
            );
          };
          const stop = (keep: boolean) => {
            if (stopped) return;
            stopped = true;
            if (keep) {
              flushWidth();
              // The last preview stays until React writes that same value: removing it would flash the width before.
              if (previewedWidth !== undefined) setSidebarWidth(previewedWidth);
            } else {
              resizeFrame?.();
              layout.style.setProperty("--comma-sidebar-preferred", settled);
            }
            window.removeEventListener("pointermove", move);
            window.removeEventListener("pointerup", finish);
            window.removeEventListener("pointercancel", finish);
            window.removeEventListener("blur", lost);
            handle.removeEventListener("lostpointercapture", lost);
            document.removeEventListener("selectstart", preventResizeSelection, true);
            delete layout.dataset.resizing;
            setResizing(false);
            stopResizeRef.current = null;
            if (handle.hasPointerCapture?.(pointerId))
              handle.releasePointerCapture(pointerId);
          };
          const lost = () => stop(true);
          const finish = (up: PointerEvent) => {
            if (up.pointerId === pointerId) stop(true);
          };
          const move = (moveEvent: PointerEvent) => {
            if (moveEvent.pointerId !== pointerId) return;
            const delta = moveEvent.clientX - anchorX;
            if (!draggedRef.current && Math.abs(delta) < 3) return;
            // React Aria hit-tests a plain press on release. Add the cursor
            // shield only once this is a drag, so it cannot cover a click.
            if (!draggedRef.current) {
              layout.dataset.resizing = "true";
              setResizing(true);
            }
            draggedRef.current = true;
            const requested = anchorWidth + delta;
            if (requested < shellLayout.sidebarFoldWidth) {
              // It comes back at the width it had before this drag.
              stop(false);
              onToggle();
              return;
            }
            pendingWidth = Math.min(max, Math.max(minWidth, Math.round(requested)));
            resizeFrame ??= uiClock.frame(flushWidth);
            // At the upper bound, reversing direction must respond immediately.
            if (requested > max) {
              anchorX = moveEvent.clientX;
              anchorWidth = max;
            }
          };
          stopResizeRef.current = stop;
          window.addEventListener("pointermove", move);
          window.addEventListener("pointerup", finish);
          window.addEventListener("pointercancel", finish);
          window.addEventListener("blur", lost);
          handle.addEventListener("lostpointercapture", lost);
          try {
            handle.setPointerCapture(pointerId);
          } catch {
            /* Window listeners suffice. */
          }
        }}
        onKeyDown={(event) => {
          if (event.key === "Escape") hideTooltip();
          if (collapsed || !["ArrowLeft", "ArrowRight", "Home"].includes(event.key))
            return;
          event.preventDefault();
          const current = widths();
          if (!current) return;
          const step = event.key === "ArrowRight" ? KEY_STEP : -KEY_STEP;
          setSidebarWidth(
            event.key === "Home"
              ? shellLayout.sidebarWidth
              : Math.max(minWidth, Math.min(current.max, current.now + step))
          );
        }}
        onPress={(event) => {
          if (
            draggedRef.current &&
            event.pointerType !== "keyboard" &&
            event.pointerType !== "virtual"
          ) {
            draggedRef.current = false;
            return;
          }
          hideTooltip();
          onToggle();
        }}
        ref={handleRef}
        {...(resizing ? { style: { cursor: "col-resize" } } : {})}
        type="button"
      />
      {resizing
        ? createPortal(
            <div
              aria-hidden="true"
              className="fixed inset-0 z-[60] cursor-col-resize"
              data-testid="sidebar-resize-shield"
            />,
            document.body
          )
        : null}
      {tooltipOpen
        ? createPortal(
            <div
              {...themeScope}
              className="comma-sidebar-edge-tooltip"
              role="tooltip"
              id={tooltipId}
              data-testid={`${page}-sidebar-tooltip`}
              ref={tooltipRef}
            >
              <div className="comma-sidebar-edge-tooltip-bubble">
                <TooltipBubble
                  content={
                    collapsed
                      ? messages.home_panel_click_to_expand()
                      : messages.home_panel_click_to_collapse()
                  }
                  rows={
                    collapsed
                      ? [{ label: messages.home_panel_click_to_expand() }]
                      : [
                          { label: messages.home_panel_click_to_collapse() },
                          { label: messages.shell_sidebar_drag_to_resize() },
                        ]
                  }
                />
              </div>
            </div>,
            document.body
          )
        : null}
    </>
  );
}
