import { uiClock, type CancelUiTimer } from "../../clock";
import { motionDuration } from "../../tokens";

export interface SafeAreaPoint {
  x: number;
  y: number;
}

export interface SafeAreaRect {
  left: number;
  right: number;
  top: number;
  bottom: number;
}

export type SubmenuSafeAreaSide = "left" | "right";

export interface SubmenuSafeTriangle {
  apex: SafeAreaPoint;
  cornerTop: SafeAreaPoint;
  cornerBottom: SafeAreaPoint;
  side: SubmenuSafeAreaSide;
  edgeX: number;
}

export interface SubmenuSafeAreaOptions {
  /** Extra vertical margin (px) added above/below the submenu's near edge. */
  cornerPadding?: number;
  /**
   * Horizontal distance (px) the triangle apex trails behind the advancing
   * pointer. Keeps steep Bresenham vertical steps inside the cone while
   * tightening the cone as the pointer nears the submenu.
   */
  apexLag?: number;
  /** Horizontal retreat (px) away from the submenu that immediately disarms. */
  retreatTolerance?: number;
}

export const SUBMENU_SAFE_AREA_MANAGED = "managed";
export const SUBMENU_SAFE_AREA_CORNER_PADDING_PX = 10;
export const SUBMENU_SAFE_AREA_APEX_LAG_PX = 8;
export const SUBMENU_SAFE_AREA_RETREAT_TOLERANCE_PX = 4;

/** Tolerance (px) for flush/border-overlapping submenus relative to their trigger. */
const SIDE_OVERLAP_TOLERANCE_PX = 4;
/**
 * Cumulative pure-vertical drift (px) on the trigger row without horizontal
 * advance toward the submenu that snaps the lagging apex back to the pointer.
 * Keeps 1-4px Bresenham steps on steep diagonals protected while ensuring
 * smooth 60/120Hz vertical moves switch siblings in 0ms.
 */
const VERTICAL_RESET_THRESHOLD_PX = 6;

export function isPointInRect(point: SafeAreaPoint, rect: SafeAreaRect): boolean {
  return (
    point.x >= rect.left &&
    point.x <= rect.right &&
    point.y >= rect.top &&
    point.y <= rect.bottom
  );
}

/**
 * Whether `point` lies inside or on the edges of the non-degenerate triangle
 * `(a, b, c)`, independent of vertex winding order.
 */
export function isPointInTriangle(
  point: SafeAreaPoint,
  a: SafeAreaPoint,
  b: SafeAreaPoint,
  c: SafeAreaPoint
): boolean {
  const area2 = (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x);
  if (Math.abs(area2) < 1e-6) {
    return false;
  }

  const cross = (from: SafeAreaPoint, to: SafeAreaPoint) =>
    (to.x - from.x) * (point.y - from.y) - (to.y - from.y) * (point.x - from.x);

  const ab = cross(a, b);
  const bc = cross(b, c);
  const ca = cross(c, a);
  return (ab >= 0 && bc >= 0 && ca >= 0) || (ab <= 0 && bc <= 0 && ca <= 0);
}

/**
 * Determine which horizontal side of its trigger the submenu opens on.
 * Returns `null` when the submenu overlays the trigger horizontally (e.g. narrow
 * viewport fallback), so the safe triangle fails open and never traps pointer input.
 */
export function resolveSubmenuSide(
  submenuRect: SafeAreaRect,
  triggerRect: SafeAreaRect
): SubmenuSafeAreaSide | null {
  if (
    submenuRect.right - submenuRect.left <= 0 ||
    submenuRect.bottom - submenuRect.top <= 0
  ) {
    return null;
  }

  const onRight = submenuRect.left >= triggerRect.right - SIDE_OVERLAP_TOLERANCE_PX;
  const onLeft = submenuRect.right <= triggerRect.left + SIDE_OVERLAP_TOLERANCE_PX;
  if (onRight && !onLeft) return "right";
  if (onLeft && !onRight) return "left";
  return null;
}

/**
 * Compute the geometric safe triangle spanning from `apex` to the submenu's
 * near-edge top and bottom corners (extended vertically by `cornerPadding`).
 */
export function computeSubmenuSafeTriangle(
  apex: SafeAreaPoint,
  submenuRect: SafeAreaRect,
  triggerRect: SafeAreaRect,
  cornerPadding = SUBMENU_SAFE_AREA_CORNER_PADDING_PX
): SubmenuSafeTriangle | null {
  const side = resolveSubmenuSide(submenuRect, triggerRect);
  if (!side) return null;

  const edgeX = side === "right" ? submenuRect.left : submenuRect.right;
  const dir = side === "right" ? 1 : -1;
  if (dir * (edgeX - apex.x) <= 0) {
    return null;
  }

  return {
    apex,
    cornerTop: { x: edgeX, y: submenuRect.top - cornerPadding },
    cornerBottom: { x: edgeX, y: submenuRect.bottom + cornerPadding },
    side,
    edgeX,
  };
}

export interface SubmenuSafeAreaTracker {
  /**
   * Track pointer motion while on the open submenu's trigger row.
   * When `side` is known and the pointer advances horizontally toward the
   * submenu, the apex trails by `apexLag` along the trajectory so a 1px
   * Bresenham vertical step right across the row boundary stays inside the cone;
   * purely vertical or backward motion snaps the apex to the current point for
   * 0ms vertical sibling switching.
   */
  recordTriggerPoint(point: SafeAreaPoint, side?: SubmenuSafeAreaSide | null): void;
  /**
   * Evaluate a pointer position outside the open trigger row.
   * Returns `true` when the pointer is moving within the safe triangle toward
   * the submenu and sibling rows should stay shielded.
   */
  evaluate(
    point: SafeAreaPoint,
    submenuRect: SafeAreaRect,
    triggerRect: SafeAreaRect
  ): boolean;
  getTriangle(
    submenuRect: SafeAreaRect,
    triggerRect: SafeAreaRect
  ): SubmenuSafeTriangle | null;
  isArmed(): boolean;
  isProtecting(): boolean;
  disarm(): void;
}

function advanceApexAlongTrajectory(
  anchor: SafeAreaPoint,
  point: SafeAreaPoint,
  advance: number,
  apexLag: number
): SafeAreaPoint {
  if (advance <= apexLag || advance <= 0) {
    return anchor;
  }
  const ratio = (advance - apexLag) / advance;
  return {
    x: anchor.x + (point.x - anchor.x) * ratio,
    y: anchor.y + (point.y - anchor.y) * ratio,
  };
}

export function createSubmenuSafeAreaTracker(
  options: SubmenuSafeAreaOptions = {}
): SubmenuSafeAreaTracker {
  const cornerPadding = options.cornerPadding ?? SUBMENU_SAFE_AREA_CORNER_PADDING_PX;
  const apexLag = options.apexLag ?? SUBMENU_SAFE_AREA_APEX_LAG_PX;
  const retreatTolerance =
    options.retreatTolerance ?? SUBMENU_SAFE_AREA_RETREAT_TOLERANCE_PX;

  let anchor: SafeAreaPoint | null = null;
  let lastTriggerPoint: SafeAreaPoint | null = null;
  let lastEvaluatedPoint: SafeAreaPoint | null = null;
  let furthestProgress: number | null = null;
  let verticalDriftSinceAdvance = 0;
  let protecting = false;

  const disarm = () => {
    anchor = null;
    lastTriggerPoint = null;
    lastEvaluatedPoint = null;
    furthestProgress = null;
    verticalDriftSinceAdvance = 0;
    protecting = false;
  };

  return {
    recordTriggerPoint(point, side = null) {
      lastEvaluatedPoint = null;
      furthestProgress = null;
      protecting = false;

      if (!anchor || !lastTriggerPoint || !side) {
        anchor = { x: point.x, y: point.y };
        lastTriggerPoint = { x: point.x, y: point.y };
        verticalDriftSinceAdvance = 0;
        return;
      }

      const dir = side === "right" ? 1 : -1;
      const stepX = dir * (point.x - lastTriggerPoint.x);
      const stepY = Math.abs(point.y - lastTriggerPoint.y);
      const advanceFromAnchor = dir * (point.x - anchor.x);

      if (stepX > 0) {
        verticalDriftSinceAdvance = 0;
        if (advanceFromAnchor > apexLag) {
          anchor = advanceApexAlongTrajectory(
            anchor,
            point,
            advanceFromAnchor,
            apexLag
          );
        }
      } else if (stepX < 0) {
        verticalDriftSinceAdvance = 0;
        anchor = { x: point.x, y: point.y };
      } else {
        verticalDriftSinceAdvance += stepY;
        if (verticalDriftSinceAdvance >= VERTICAL_RESET_THRESHOLD_PX) {
          anchor = { x: point.x, y: point.y };
          verticalDriftSinceAdvance = 0;
        }
      }

      lastTriggerPoint = { x: point.x, y: point.y };
    },

    evaluate(point, submenuRect, triggerRect) {
      if (!anchor) {
        protecting = false;
        return false;
      }

      if (isPointInRect(point, submenuRect)) {
        disarm();
        return false;
      }

      if (
        lastEvaluatedPoint &&
        lastEvaluatedPoint.x === point.x &&
        lastEvaluatedPoint.y === point.y
      ) {
        return protecting;
      }

      const triangle = computeSubmenuSafeTriangle(
        anchor,
        submenuRect,
        triggerRect,
        cornerPadding
      );
      if (!triangle) {
        disarm();
        return false;
      }

      const dir = triangle.side === "right" ? 1 : -1;
      const progress = dir * point.x;
      const advanceFromAnchor = progress - dir * anchor.x;

      if (furthestProgress !== null && furthestProgress - progress > retreatTolerance) {
        disarm();
        return false;
      }

      if (
        advanceFromAnchor <= 0 ||
        !isPointInTriangle(
          point,
          triangle.apex,
          triangle.cornerTop,
          triangle.cornerBottom
        )
      ) {
        disarm();
        return false;
      }

      furthestProgress =
        furthestProgress === null ? progress : Math.max(furthestProgress, progress);
      if (advanceFromAnchor > apexLag) {
        anchor = advanceApexAlongTrajectory(anchor, point, advanceFromAnchor, apexLag);
      }
      lastEvaluatedPoint = { x: point.x, y: point.y };
      protecting = true;
      return true;
    },

    getTriangle(submenuRect, triggerRect) {
      if (!anchor) return null;
      return computeSubmenuSafeTriangle(
        anchor,
        submenuRect,
        triggerRect,
        cornerPadding
      );
    },

    isArmed() {
      return anchor !== null;
    },

    isProtecting() {
      return protecting;
    },

    disarm,
  };
}

export interface ActiveSubmenuRegistration {
  getSubmenuElement: () => HTMLElement | null;
  getTriggerElement: () => HTMLElement | null;
  containsTarget?: (target: Node) => boolean;
}

export interface MenuSafeAreaController {
  attachParent(popover: HTMLElement | null): void;
  registerSubmenu(registration: ActiveSubmenuRegistration): () => void;
  containsDescendant(target: Node): boolean;
  /**
   * Evaluate a mouse exit from the menu group (e.g., entering the gap between
   * parent menu and submenu). Keeps the submenu open and schedules idle release
   * if the pointer is travelling inside the safe triangle; returns `false`
   * otherwise so normal pointer-leave close proceeds.
   */
  holdAcrossGap(point: SafeAreaPoint): boolean;
  setOnReleaseOutsideGroup(handler: ((point: SafeAreaPoint) => void) | null): void;
  destroy(): void;
}

function dispatchSyntheticHover(target: Element, point: SafeAreaPoint) {
  const view = target.ownerDocument.defaultView;
  const PointerEventCtor = view?.PointerEvent ?? globalThis.PointerEvent;
  if (typeof PointerEventCtor === "function") {
    // React's EnterLeaveEventPlugin synthesizes `onPointerEnter` from
    // `pointerover` only when `relatedTarget === null` (otherwise it assumes
    // the matching `pointerout` already dispatched enter/leave).
    target.dispatchEvent(
      new PointerEventCtor("pointerover", {
        bubbles: true,
        cancelable: true,
        clientX: point.x,
        clientY: point.y,
        pointerType: "mouse",
        relatedTarget: null,
      })
    );
    return;
  }

  const MouseEventCtor = view?.MouseEvent ?? globalThis.MouseEvent;
  if (typeof MouseEventCtor === "function") {
    target.dispatchEvent(
      new MouseEventCtor("mouseover", {
        bubbles: true,
        cancelable: true,
        clientX: point.x,
        clientY: point.y,
        relatedTarget: null,
      })
    );
  }
}

/**
 * DOM controller bound to a parent `<MenuPopover>`.
 * Tracks pointer movement over its open submenu trigger, intercepts sibling
 * `pointerover`/`mouseover` in capture phase while the pointer travels inside
 * the geometric safe triangle toward the open submenu, keeps clicks native, and
 * releases smoothly on exit or `submenuSafeAreaIdle` dwell.
 */
export function createMenuSafeAreaController(
  options: SubmenuSafeAreaOptions & { idleTimeoutMs?: number } = {}
): MenuSafeAreaController {
  const tracker = createSubmenuSafeAreaTracker(options);
  const idleTimeoutMs = options.idleTimeoutMs ?? motionDuration.submenuSafeAreaIdle;

  let parentPopover: HTMLElement | null = null;
  let activeRegistration: ActiveSubmenuRegistration | null = null;
  let idleTimer: CancelUiTimer | undefined;
  let lastPointerOnParent: { point: SafeAreaPoint; target: Node | null } | null = null;
  let lastProtectedPoint: SafeAreaPoint | null = null;
  let onReleaseOutsideGroup: ((point: SafeAreaPoint) => void) | null = null;
  let listeningTarget: Window | Document | null = null;

  const cancelIdleTimer = () => {
    if (idleTimer) {
      idleTimer();
      idleTimer = undefined;
    }
  };

  const resetProtection = () => {
    cancelIdleTimer();
    lastProtectedPoint = null;
    tracker.disarm();
  };

  const getActiveElements = () => {
    if (!parentPopover?.isConnected || !activeRegistration) return null;
    const submenuEl = activeRegistration.getSubmenuElement();
    const triggerEl = activeRegistration.getTriggerElement();
    if (!submenuEl?.isConnected || !triggerEl?.isConnected) return null;
    if (!parentPopover.contains(triggerEl)) return null;
    return { submenuEl, triggerEl };
  };

  const isTargetInsideSubmenu = (
    target: EventTarget | null,
    submenuEl: HTMLElement
  ) => {
    if (!(target instanceof Node)) return false;
    if (submenuEl.contains(target)) return true;
    return activeRegistration?.containsTarget?.(target) ?? false;
  };

  const releaseAtPoint = (
    point: SafeAreaPoint,
    fallbackTarget: EventTarget | null,
    activeTrigger: HTMLElement | null
  ) => {
    resetProtection();
    const parent = parentPopover;
    if (!parent?.isConnected) return;

    const doc = parent.ownerDocument;
    const hitTarget =
      typeof doc.elementFromPoint === "function"
        ? doc.elementFromPoint(point.x, point.y)
        : null;
    const target =
      hitTarget ?? (fallbackTarget instanceof Element ? fallbackTarget : null);

    if (target && parent.contains(target)) {
      if (!activeTrigger?.contains(target)) {
        dispatchSyntheticHover(target, point);
      }
      return;
    }

    onReleaseOutsideGroup?.(point);
  };

  const scheduleIdleRelease = (point: SafeAreaPoint) => {
    cancelIdleTimer();
    lastProtectedPoint = point;
    idleTimer = uiClock.after(idleTimeoutMs, () => {
      idleTimer = undefined;
      const elements = getActiveElements();
      const targetPoint = lastProtectedPoint ?? point;
      releaseAtPoint(targetPoint, null, elements?.triggerEl ?? null);
    });
  };

  const seedAnchorFromParentPointer = () => {
    const elements = getActiveElements();
    if (!elements || !lastPointerOnParent?.target) return;
    if (elements.triggerEl.contains(lastPointerOnParent.target)) {
      const side = resolveSubmenuSide(
        elements.submenuEl.getBoundingClientRect(),
        elements.triggerEl.getBoundingClientRect()
      );
      tracker.recordTriggerPoint(lastPointerOnParent.point, side);
    }
  };

  const evaluateTargetEvent = (
    point: SafeAreaPoint,
    target: EventTarget | null,
    isHoverBoundary: boolean
  ): boolean => {
    const elements = getActiveElements();
    if (!elements) {
      resetProtection();
      return false;
    }

    const { submenuEl, triggerEl } = elements;
    if (isTargetInsideSubmenu(target, submenuEl)) {
      resetProtection();
      return false;
    }

    if (target instanceof Node && triggerEl.contains(target)) {
      cancelIdleTimer();
      lastProtectedPoint = null;
      const side = resolveSubmenuSide(
        submenuEl.getBoundingClientRect(),
        triggerEl.getBoundingClientRect()
      );
      tracker.recordTriggerPoint(point, side);
      return false;
    }

    if (!tracker.isArmed()) {
      return false;
    }

    const wasProtecting = tracker.isProtecting();
    const stillProtected = tracker.evaluate(
      point,
      submenuEl.getBoundingClientRect(),
      triggerEl.getBoundingClientRect()
    );

    if (stillProtected) {
      scheduleIdleRelease(point);
      return true;
    }

    // Disarmed while moving off the safe triangle. If this happened on a
    // pointermove while resting over a previously shielded sibling item,
    // immediately hand hover to the item underneath.
    if (wasProtecting && !isHoverBoundary) {
      releaseAtPoint(point, target, triggerEl);
    } else {
      resetProtection();
    }
    return false;
  };

  const hasPointerEvents = () => {
    const view = parentPopover?.ownerDocument.defaultView;
    return typeof (view?.PointerEvent ?? globalThis.PointerEvent) === "function";
  };

  const handleWindowPointerOutCapture = (event: PointerEvent) => {
    if (event.pointerType !== "mouse") return;
    const parent = parentPopover;
    if (!parent?.isConnected) return;
    // React's EnterLeaveEventPlugin synthesizes `onPointerEnter` on
    // `relatedTarget` directly from `pointerout` on the portal/root container.
    // Intercept at window capture (above document.body/#root) when moving onto
    // a shielded sibling row inside the parent popover.
    const nextTarget = event.relatedTarget;
    if (nextTarget instanceof Node && parent.contains(nextTarget)) {
      const point = { x: event.clientX, y: event.clientY };
      lastPointerOnParent = { point, target: nextTarget };
      if (evaluateTargetEvent(point, nextTarget, true)) {
        event.stopPropagation();
      }
      return;
    }

    // Pointer left the parent popover altogether (to the submenu, across a gap,
    // outside the menu, or out of the viewport). Clear stale parent coordinates
    // and disarm or update the idle release point so no ghost hover fires later.
    if (event.target instanceof Node && parent.contains(event.target)) {
      lastPointerOnParent = null;
      if (!(nextTarget instanceof Node)) {
        resetProtection();
        return;
      }
      const elements = getActiveElements();
      if (elements && isTargetInsideSubmenu(nextTarget, elements.submenuEl)) {
        resetProtection();
        return;
      }
      evaluateTargetEvent({ x: event.clientX, y: event.clientY }, nextTarget, true);
    }
  };

  const handleWindowPointerOverCapture = (event: PointerEvent) => {
    if (event.pointerType !== "mouse") return;
    const parent = parentPopover;
    if (!parent?.isConnected) return;

    const elements = getActiveElements();
    if (elements && isTargetInsideSubmenu(event.target, elements.submenuEl)) {
      resetProtection();
      return;
    }

    if (!(event.target instanceof Node) || !parent.contains(event.target)) return;
    const point = { x: event.clientX, y: event.clientY };
    lastPointerOnParent = { point, target: event.target };
    if (evaluateTargetEvent(point, event.target, true)) {
      event.stopPropagation();
    }
  };

  const handleWindowMouseOutCapture = (event: MouseEvent) => {
    const parent = parentPopover;
    if (!parent?.isConnected) return;
    const nextTarget = event.relatedTarget;
    if (!(nextTarget instanceof Node) || !parent.contains(nextTarget)) return;
    if (hasPointerEvents()) {
      const elements = getActiveElements();
      if (
        elements &&
        !elements.triggerEl.contains(nextTarget) &&
        tracker.isProtecting()
      ) {
        event.stopPropagation();
      }
      return;
    }
    const point = { x: event.clientX, y: event.clientY };
    lastPointerOnParent = { point, target: nextTarget };
    if (evaluateTargetEvent(point, nextTarget, true)) {
      event.stopPropagation();
    }
  };

  const handleWindowMouseOverCapture = (event: MouseEvent) => {
    const parent = parentPopover;
    if (!parent?.isConnected) return;
    if (!(event.target instanceof Node) || !parent.contains(event.target)) return;
    if (hasPointerEvents()) {
      const elements = getActiveElements();
      if (
        elements &&
        !elements.triggerEl.contains(event.target) &&
        tracker.isProtecting()
      ) {
        event.stopPropagation();
      }
      return;
    }
    const point = { x: event.clientX, y: event.clientY };
    lastPointerOnParent = { point, target: event.target };
    if (evaluateTargetEvent(point, event.target, true)) {
      event.stopPropagation();
    }
  };

  const handleWindowPointerDownCapture = (event: PointerEvent) => {
    const parent = parentPopover;
    if (
      parent?.isConnected &&
      event.target instanceof Node &&
      parent.contains(event.target)
    ) {
      // Never block clicks over the safe triangle; disarm immediately so the
      // click executes cleanly on the first press.
      resetProtection();
    }
  };

  const handleWindowPointerMoveCapture = (event: PointerEvent) => {
    if (event.pointerType !== "mouse") return;
    const point = { x: event.clientX, y: event.clientY };
    const parent = parentPopover;
    if (parent && event.target instanceof Node && parent.contains(event.target)) {
      lastPointerOnParent = { point, target: event.target };
    } else {
      lastPointerOnParent = null;
    }
    evaluateTargetEvent(point, event.target, false);
  };

  const handleWindowKeyDownCapture = () => {
    if (tracker.isArmed()) {
      resetProtection();
    }
  };

  const handleParentScrollCapture = () => {
    lastPointerOnParent = null;
    resetProtection();
  };

  const detachParentScrollListener = () => {
    if (!parentPopover) return;
    parentPopover.removeEventListener("scroll", handleParentScrollCapture, true);
  };

  const detachGlobalListeners = () => {
    if (!listeningTarget) return;
    listeningTarget.removeEventListener(
      "pointerout",
      handleWindowPointerOutCapture as EventListener,
      true
    );
    listeningTarget.removeEventListener(
      "pointerover",
      handleWindowPointerOverCapture as EventListener,
      true
    );
    listeningTarget.removeEventListener(
      "mouseout",
      handleWindowMouseOutCapture as EventListener,
      true
    );
    listeningTarget.removeEventListener(
      "mouseover",
      handleWindowMouseOverCapture as EventListener,
      true
    );
    listeningTarget.removeEventListener(
      "pointerdown",
      handleWindowPointerDownCapture as EventListener,
      true
    );
    listeningTarget.removeEventListener(
      "pointermove",
      handleWindowPointerMoveCapture as EventListener,
      true
    );
    listeningTarget.removeEventListener(
      "keydown",
      handleWindowKeyDownCapture as EventListener,
      true
    );
    listeningTarget = null;
  };

  const attachGlobalListeners = (doc: Document) => {
    const target: Window | Document = doc.defaultView ?? doc;
    if (listeningTarget === target) return;
    detachGlobalListeners();
    listeningTarget = target;
    target.addEventListener(
      "pointerout",
      handleWindowPointerOutCapture as EventListener,
      true
    );
    target.addEventListener(
      "pointerover",
      handleWindowPointerOverCapture as EventListener,
      true
    );
    target.addEventListener(
      "mouseout",
      handleWindowMouseOutCapture as EventListener,
      true
    );
    target.addEventListener(
      "mouseover",
      handleWindowMouseOverCapture as EventListener,
      true
    );
    target.addEventListener(
      "pointerdown",
      handleWindowPointerDownCapture as EventListener,
      true
    );
    target.addEventListener(
      "pointermove",
      handleWindowPointerMoveCapture as EventListener,
      true
    );
    target.addEventListener(
      "keydown",
      handleWindowKeyDownCapture as EventListener,
      true
    );
  };

  return {
    attachParent(popover) {
      if (parentPopover === popover) return;
      detachParentScrollListener();
      detachGlobalListeners();
      resetProtection();
      lastPointerOnParent = null;
      parentPopover = popover;

      if (popover) {
        popover.addEventListener("scroll", handleParentScrollCapture, {
          capture: true,
          passive: true,
        });
        attachGlobalListeners(popover.ownerDocument);
        seedAnchorFromParentPointer();
      }
    },

    registerSubmenu(registration) {
      resetProtection();
      activeRegistration = registration;
      seedAnchorFromParentPointer();

      return () => {
        if (activeRegistration === registration) {
          activeRegistration = null;
          resetProtection();
        }
      };
    },

    containsDescendant(target) {
      if (parentPopover?.contains(target)) return true;
      const submenuEl = activeRegistration?.getSubmenuElement();
      if (submenuEl?.contains(target)) return true;
      return activeRegistration?.containsTarget?.(target) ?? false;
    },

    holdAcrossGap(point) {
      const elements = getActiveElements();
      if (!elements || !tracker.isArmed()) return false;
      const stillProtected = tracker.evaluate(
        point,
        elements.submenuEl.getBoundingClientRect(),
        elements.triggerEl.getBoundingClientRect()
      );
      if (stillProtected) {
        scheduleIdleRelease(point);
        return true;
      }
      resetProtection();
      return false;
    },

    setOnReleaseOutsideGroup(handler) {
      onReleaseOutsideGroup = handler;
    },

    destroy() {
      detachParentScrollListener();
      detachGlobalListeners();
      resetProtection();
      parentPopover = null;
      activeRegistration = null;
      lastPointerOnParent = null;
      onReleaseOutsideGroup = null;
    },
  };
}
