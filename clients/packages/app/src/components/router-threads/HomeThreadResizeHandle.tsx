/* oxlint-disable jsx-a11y/prefer-tag-over-role -- the handle is a window splitter: an hr can be neither focused nor dragged. */
import { useCommaMessages } from "@comma/i18n/react";
import { uiClock, type CancelUiTimer } from "@comma/ui/clock";
import { TooltipBubble } from "@comma/ui/components/tooltip";
import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
  type KeyboardEvent as ReactKeyboardEvent,
  type PointerEvent as ReactPointerEvent,
} from "react";
import { createPortal } from "react-dom";
import {
  clampHomeThreadWidth,
  commaHomeThreadDockMaxWidth,
  commaHomeThreadDrawerMaxWidth,
  commaHomeThreadSidebarMinWidth,
  commaHomeThreadSidebarWidth,
} from "../shellGeometry";

/** A press moves this far before it is a drag (HomeRailHandle, railResize). */
const DRAG_THRESHOLD_PX = 3;
const KEY_STEP = 16;
const KEY_STEP_LARGE = 48;
const TOOLTIP_DELAY_MS = 300;
const TOOLTIP_POINTER_OFFSET = 14;
const TOOLTIP_WINDOW_INSET = 8;

type Bounds = { max: number; min: number };

/**
 * Where the handle resizes Home's thread: at the seam of the docked rail (`seam`, a child of
 * `.comma-home-layout`), or on the drawer's own leading edge (`inside`).
 */
type Edge = "seam" | "inside";

function boundsOf(
  edge: Edge,
  routeWidth: number,
  greetWidth: number | undefined
): Bounds {
  if (edge === "inside") {
    const max = commaHomeThreadDrawerMaxWidth(routeWidth);
    return { max, min: Math.min(max, commaHomeThreadSidebarMinWidth) };
  }
  return {
    max: commaHomeThreadDockMaxWidth({ greetWidth, routeWidth }),
    min: commaHomeThreadSidebarMinWidth,
  };
}

/** The element that holds the preview width, and the one whose box is the thread now. */
function targetsOf(handle: HTMLElement, edge: Edge) {
  if (edge === "inside") {
    const drawer = handle.closest<HTMLElement>(".comma-home-thread-drawer");
    return {
      owner: drawer,
      panel: drawer,
      property: "--comma-home-thread-drawer-width",
    };
  }
  const layout = handle.closest<HTMLElement>(".comma-home-layout");
  return {
    owner: layout,
    panel:
      layout?.querySelector<HTMLElement>(":scope > .comma-home-tasks-rail") ?? null,
    property: "--comma-home-tasks-preferred",
  };
}

function routeOf(handle: HTMLElement | null) {
  return handle?.closest<HTMLElement>(".comma-fp-desk") ?? null;
}

function preventSelection(event: Event) {
  event.preventDefault();
}

/**
 * Resizes Home's Router thread from its leading edge. Invisible at rest; a hairline shows on hover, focus and
 * while dragging. A drag previews its width in a CSS property on the layout (no React render per frame) and
 * commits once on release; Escape or a cancelled pointer puts the width back. Double-click, Enter or Space
 * restore the default width.
 */
export function HomeThreadResizeHandle({
  edge,
  greetWidth,
  onWidthChange,
  width,
}: {
  edge: Edge;
  /** Greeting's preferred width beside the docked thread; undefined while Greeting is out of the layout. */
  greetWidth?: number | undefined;
  onWidthChange: (width: number) => void;
  /** The reader's preferred width. */
  width: number;
}) {
  const messages = useCommaMessages();
  const label = messages.shell_sidebar_drag_to_resize();
  const handleRef = useRef<HTMLButtonElement | null>(null);
  const widthRef = useRef(width);
  widthRef.current = width;
  const greetWidthRef = useRef(greetWidth);
  greetWidthRef.current = greetWidth;
  const stopRef = useRef<((commit: boolean) => void) | null>(null);
  const [resizing, setResizing] = useState(false);
  const [routeWidth, setRouteWidth] = useState<number>();
  const [tooltipOpen, setTooltipOpen] = useState(false);
  const tooltipRef = useRef<HTMLDivElement | null>(null);
  const tooltipTimer = useRef<CancelUiTimer | null>(null);
  const pointer = useRef({ x: 0, y: 0 });

  // The bounds follow the route (a window drag, the Chat Sidebar), read for the slider's value alone.
  useLayoutEffect(() => {
    const route = routeOf(handleRef.current);
    if (!route) return undefined;
    const measure = () => setRouteWidth(route.clientWidth);
    measure();
    if (typeof ResizeObserver === "undefined") return undefined;
    const observer = new ResizeObserver(measure);
    observer.observe(route);
    return () => observer.disconnect();
  }, []);

  const currentBounds = useCallback((): Bounds | undefined => {
    const route = routeOf(handleRef.current);
    return route ? boundsOf(edge, route.clientWidth, greetWidthRef.current) : undefined;
  }, [edge]);

  const positionTooltip = useCallback(() => {
    const tooltip = tooltipRef.current;
    if (!tooltip) return;
    const { x, y } = pointer.current;
    const halfHeight = tooltip.offsetHeight / 2;
    const left = Math.min(
      Math.max(x - TOOLTIP_POINTER_OFFSET - tooltip.offsetWidth, TOOLTIP_WINDOW_INSET),
      Math.max(
        TOOLTIP_WINDOW_INSET,
        window.innerWidth - TOOLTIP_WINDOW_INSET - tooltip.offsetWidth
      )
    );
    const top = Math.min(
      Math.max(y, TOOLTIP_WINDOW_INSET + halfHeight),
      window.innerHeight - TOOLTIP_WINDOW_INSET - halfHeight
    );
    tooltip.style.transform = `translate3d(${left}px, ${top}px, 0)`;
  }, []);
  const cancelTooltipTimer = useCallback(() => {
    tooltipTimer.current?.();
    tooltipTimer.current = null;
  }, []);
  const hideTooltip = useCallback(() => {
    cancelTooltipTimer();
    setTooltipOpen(false);
  }, [cancelTooltipTimer]);
  useLayoutEffect(() => {
    if (tooltipOpen) positionTooltip();
  }, [positionTooltip, tooltipOpen]);
  useEffect(() => cancelTooltipTimer, [cancelTooltipTimer]);
  // Unmounted mid-drag (the thread closed, or folded into the drawer): the drag ends where it is.
  useEffect(() => () => stopRef.current?.(false), []);

  const commit = useCallback(
    (next: number) => {
      if (next !== widthRef.current) onWidthChange(next);
    },
    [onWidthChange]
  );

  const startResize = (event: ReactPointerEvent<HTMLButtonElement>) => {
    if (event.button !== 0) return;
    hideTooltip();
    stopRef.current?.(true);
    const handle = event.currentTarget;
    const { owner, panel, property } = targetsOf(handle, edge);
    const bounds = currentBounds();
    if (!owner || !panel || !bounds) return;
    event.preventDefault();
    const pointerId = event.pointerId;
    // The drag starts from the width the thread shows, which the route may hold below the preference.
    let anchorX = event.clientX;
    let anchorWidth = clampHomeThreadWidth(
      panel.getBoundingClientRect().width,
      bounds.max
    );
    anchorWidth = Math.max(bounds.min, anchorWidth);
    let frame: CancelUiTimer | undefined;
    let pending: number | undefined;
    let previewed: number | undefined;
    let dragging = false;
    const write = (value: number) => owner.style.setProperty(property, `${value}px`);
    const flush = () => {
      frame?.();
      frame = undefined;
      if (pending === undefined || pending === previewed) return;
      previewed = pending;
      write(previewed);
    };
    const move = (moveEvent: PointerEvent) => {
      if (moveEvent.pointerId !== pointerId) return;
      // The thread grows toward the chat: a drag to the left widens it.
      const requested = anchorWidth + (anchorX - moveEvent.clientX);
      if (!dragging) {
        if (Math.abs(anchorX - moveEvent.clientX) < DRAG_THRESHOLD_PX) return;
        dragging = true;
        handle.dataset.resizing = "true";
        setResizing(true);
      }
      // The route may change under a drag (a window resize, the Chat Sidebar): bound each move as it is now.
      const now = currentBounds() ?? bounds;
      const next = Math.min(now.max, Math.max(now.min, Math.round(requested)));
      // At either bound the anchor follows the pointer, so turning back answers at once.
      if (requested > now.max || requested < now.min) {
        anchorX = moveEvent.clientX;
        anchorWidth = next;
      }
      pending = next;
      frame ??= uiClock.frame(flush);
    };
    const stop = (keep: boolean) => {
      if (stopRef.current !== stop) return;
      stopRef.current = null;
      if (keep) flush();
      else {
        frame?.();
        frame = undefined;
      }
      window.removeEventListener("pointermove", move);
      window.removeEventListener("pointerup", up);
      window.removeEventListener("pointercancel", cancel);
      window.removeEventListener("keydown", escape, true);
      window.removeEventListener("blur", blur);
      handle.removeEventListener("lostpointercapture", blur);
      document.removeEventListener("selectstart", preventSelection, true);
      delete handle.dataset.resizing;
      if (handle.hasPointerCapture?.(pointerId))
        handle.releasePointerCapture(pointerId);
      setResizing(false);
      // The preview stays in place until React writes the same value, so release shows no step.
      if (keep && previewed !== undefined) commit(previewed);
      else if (previewed !== undefined) write(widthRef.current);
    };
    const up = (upEvent: PointerEvent) => {
      if (upEvent.pointerId === pointerId) stop(true);
    };
    const cancel = (cancelEvent: PointerEvent) => {
      if (cancelEvent.pointerId === pointerId) stop(false);
    };
    const escape = (keyEvent: KeyboardEvent) => {
      if (keyEvent.key !== "Escape") return;
      keyEvent.preventDefault();
      keyEvent.stopPropagation();
      stop(false);
    };
    const blur = () => stop(true);
    stopRef.current = stop;
    window.addEventListener("pointermove", move);
    window.addEventListener("pointerup", up);
    window.addEventListener("pointercancel", cancel);
    window.addEventListener("keydown", escape, true);
    window.addEventListener("blur", blur);
    handle.addEventListener("lostpointercapture", blur);
    document.addEventListener("selectstart", preventSelection, true);
    try {
      handle.setPointerCapture(pointerId);
    } catch {
      /* The window listeners carry the drag. */
    }
  };

  const bounds =
    routeWidth === undefined ? undefined : boundsOf(edge, routeWidth, greetWidth);
  const shownWidth = bounds ? Math.min(bounds.max, Math.max(bounds.min, width)) : width;

  const onKeyDown = (event: ReactKeyboardEvent<HTMLButtonElement>) => {
    if (event.key === "Escape") {
      hideTooltip();
      return;
    }
    const now = currentBounds();
    if (!now) return;
    const current = Math.min(now.max, Math.max(now.min, widthRef.current));
    const step = event.shiftKey ? KEY_STEP_LARGE : KEY_STEP;
    let next: number;
    switch (event.key) {
      case "ArrowLeft":
        next = current + step;
        break;
      case "ArrowRight":
        next = current - step;
        break;
      case "Home":
        next = now.min;
        break;
      case "End":
        next = now.max;
        break;
      case "Enter":
      case " ":
        next = commaHomeThreadSidebarWidth;
        break;
      default:
        return;
    }
    event.preventDefault();
    const reset = event.key === "Enter" || event.key === " ";
    commit(reset ? next : Math.min(now.max, Math.max(now.min, next)));
  };

  return (
    <>
      <button
        aria-label={label}
        aria-orientation="vertical"
        aria-valuemax={bounds?.max ?? shownWidth}
        aria-valuemin={bounds?.min ?? commaHomeThreadSidebarMinWidth}
        aria-valuenow={shownWidth}
        className="comma-home-thread-resize-handle"
        data-comma-functional-cursor=""
        data-edge={edge}
        data-testid={
          edge === "inside"
            ? "home-thread-drawer-resize-handle"
            : "home-thread-resize-handle"
        }
        onBlur={hideTooltip}
        onDoubleClick={() => {
          stopRef.current?.(false);
          commit(commaHomeThreadSidebarWidth);
        }}
        onKeyDown={onKeyDown}
        onPointerDown={startResize}
        onPointerEnter={(event) => {
          if (event.pointerType !== "mouse" || event.buttons !== 0) return;
          pointer.current = { x: event.clientX, y: event.clientY };
          cancelTooltipTimer();
          tooltipTimer.current = uiClock.after(TOOLTIP_DELAY_MS, () => {
            tooltipTimer.current = null;
            setTooltipOpen(true);
          });
        }}
        onPointerLeave={hideTooltip}
        onPointerMove={(event) => {
          pointer.current = { x: event.clientX, y: event.clientY };
          positionTooltip();
        }}
        ref={handleRef}
        role="separator"
        tabIndex={0}
        type="button"
      />
      {resizing
        ? createPortal(
            <div
              aria-hidden="true"
              className="fixed inset-0 z-[60] cursor-col-resize select-none"
              data-testid="home-thread-resize-shield"
            />,
            document.body
          )
        : null}
      {tooltipOpen && !resizing
        ? createPortal(
            <div
              aria-hidden="true"
              className="comma-sidebar-edge-tooltip comma-home-thread-resize-tooltip"
              data-testid="home-thread-resize-tooltip"
              ref={tooltipRef}
            >
              <div className="comma-sidebar-edge-tooltip-bubble">
                <TooltipBubble content={label} />
              </div>
            </div>,
            document.body
          )
        : null}
    </>
  );
}
