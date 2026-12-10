import {
  useLayoutEffect,
  useRef,
  useState,
  type HTMLAttributes,
  type RefObject,
} from "react";
import { cx } from "../utils";

type IndicatorRect = {
  x: number;
  y: number;
  width: number;
  height: number;
};

const defaultActiveSelector =
  '[data-segmented-active="true"], [aria-pressed="true"], [aria-selected="true"]';

const sameRect = (a: IndicatorRect | null, b: IndicatorRect | null) =>
  a !== null &&
  b !== null &&
  Math.abs(a.x - b.x) < 0.5 &&
  Math.abs(a.y - b.y) < 0.5 &&
  Math.abs(a.width - b.width) < 0.5 &&
  Math.abs(a.height - b.height) < 0.5;

function parseScaleToken(token: string | undefined): number {
  if (!token) return 1;
  if (token.endsWith("%")) {
    const pct = Number.parseFloat(token);
    return Number.isFinite(pct) && pct > 0 ? pct / 100 : 1;
  }
  const n = Number.parseFloat(token);
  return Number.isFinite(n) && n > 0 ? n : 1;
}

function parseCssScale(raw: string | undefined): [number, number] {
  const trimmed = raw?.trim();
  if (!trimmed || trimmed === "none") return [1, 1];
  const parts = trimmed.split(/\s+/);
  const sx = parseScaleToken(parts[0]);
  const sy = parts.length > 1 ? parseScaleToken(parts[1]) : sx;
  return [sx, sy];
}

function parsePxToken(token: string | undefined): number {
  if (!token || !token.endsWith("px")) return 0;
  const n = Number.parseFloat(token);
  return Number.isFinite(n) ? n : 0;
}

function parseCssTranslate(raw: string | undefined): [number, number] {
  const trimmed = raw?.trim();
  if (!trimmed || trimmed === "none") return [0, 0];
  const parts = trimmed.split(/\s+/);
  return [parsePxToken(parts[0]), parsePxToken(parts[1])];
}

function parseCssTransform(raw: string | undefined): {
  sx: number;
  sy: number;
  tx: number;
  ty: number;
} {
  const trimmed = raw?.trim();
  if (!trimmed || trimmed === "none") return { sx: 1, sy: 1, tx: 0, ty: 0 };
  const match2d = /^matrix\(([^)]+)\)$/.exec(trimmed);
  if (match2d) {
    const nums = match2d[1]!.split(",").map((s) => Number.parseFloat(s.trim()));
    if (
      nums.length === 6 &&
      nums.every(Number.isFinite) &&
      Math.abs(nums[1]!) < 1e-4 &&
      Math.abs(nums[2]!) < 1e-4 &&
      nums[0]! > 0 &&
      nums[3]! > 0
    ) {
      return { sx: nums[0]!, sy: nums[3]!, tx: nums[4]!, ty: nums[5]! };
    }
  }
  const match3d = /^matrix3d\(([^)]+)\)$/.exec(trimmed);
  if (match3d) {
    const nums = match3d[1]!.split(",").map((s) => Number.parseFloat(s.trim()));
    if (
      nums.length === 16 &&
      nums.every(Number.isFinite) &&
      Math.abs(nums[1]!) < 1e-4 &&
      Math.abs(nums[4]!) < 1e-4 &&
      nums[0]! > 0 &&
      nums[5]! > 0
    ) {
      return { sx: nums[0]!, sy: nums[5]!, tx: nums[12]!, ty: nums[13]! };
    }
  }
  return { sx: 1, sy: 1, tx: 0, ty: 0 };
}

function parseOriginAxis(token: string | undefined, size: number): number {
  if (!token) return size / 2;
  if (token.endsWith("%")) {
    const pct = Number.parseFloat(token);
    return Number.isFinite(pct) ? (size * pct) / 100 : size / 2;
  }
  const px = Number.parseFloat(token);
  return Number.isFinite(px) ? px : size / 2;
}

function measureActiveItem(
  container: HTMLElement,
  selector: string
): { item: HTMLElement; rect: IndicatorRect } | null {
  const item = container.querySelector<HTMLElement>(selector);
  if (!item) return null;

  const containerRect = container.getBoundingClientRect();
  const itemRect = item.getBoundingClientRect();
  if (
    containerRect.width <= 0 ||
    containerRect.height <= 0 ||
    itemRect.width <= 0 ||
    itemRect.height <= 0
  ) {
    return null;
  }

  // `offsetWidth`/`offsetHeight` round to integers, so ignore sub-pixel drift
  // when computing CSS transform scale on unscaled containers.
  const containerScaleX =
    container.offsetWidth > 0 &&
    Math.abs(containerRect.width - container.offsetWidth) > 1
      ? containerRect.width / container.offsetWidth
      : 1;
  const containerScaleY =
    container.offsetHeight > 0 &&
    Math.abs(containerRect.height - container.offsetHeight) > 1
      ? containerRect.height / container.offsetHeight
      : 1;

  // Strip the active button's own CSS `scale` / `transform` / `translate`
  // (e.g. `:active` press scale) so the indicator settles on the button's
  // untransformed layout bounds while preserving sub-pixel precision.
  const win = container.ownerDocument.defaultView;
  const style = win?.getComputedStyle(item);
  const [cssScaleX, cssScaleY] = parseCssScale(style?.scale);
  const [cssTx, cssTy] = parseCssTranslate(style?.translate);
  const mat = parseCssTransform(style?.transform);
  const itemScaleX = cssScaleX * mat.sx;
  const itemScaleY = cssScaleY * mat.sy;

  const width = itemRect.width / containerScaleX / itemScaleX;
  const height = itemRect.height / containerScaleY / itemScaleY;

  const originParts = style?.transformOrigin?.trim().split(/\s+/) ?? [];
  const originX = parseOriginAxis(originParts[0], width);
  const originY = parseOriginAxis(originParts[1], height);
  const itemTx = cssTx + cssScaleX * mat.tx;
  const itemTy = cssTy + cssScaleY * mat.ty;

  return {
    item,
    rect: {
      x:
        (itemRect.left - containerRect.left) / containerScaleX -
        container.clientLeft +
        container.scrollLeft -
        originX * (1 - itemScaleX) -
        itemTx,
      y:
        (itemRect.top - containerRect.top) / containerScaleY -
        container.clientTop +
        container.scrollTop -
        originY * (1 - itemScaleY) -
        itemTy,
      width,
      height,
    },
  };
}

function writeRect(indicator: HTMLElement, rect: IndicatorRect) {
  indicator.style.setProperty("--segmented-x", `${rect.x}px`);
  indicator.style.setProperty("--segmented-y", `${rect.y}px`);
  indicator.style.setProperty("--segmented-w", `${rect.width}px`);
  indicator.style.setProperty("--segmented-h", `${rect.height}px`);
}

export interface UseSegmentedIndicatorOptions {
  /** Disable measurement when the track is not in a sliding-pill variant. */
  enabled?: boolean;
  /** Selector for the currently selected item inside the track. */
  activeSelector?: string;
}

/**
 * Tracks the active item inside a segmented control or pill tab row and drives
 * a single sliding indicator behind it. Snaps without motion on mount, resize,
 * and font-load reflows; glides smoothly on selection changes.
 */
export function useSegmentedIndicator<T extends HTMLElement = HTMLElement>(
  activeKey: string | number | boolean | null | undefined,
  options: UseSegmentedIndicatorOptions = {}
): {
  containerRef: RefObject<T | null>;
  indicatorRef: RefObject<HTMLSpanElement | null>;
  ready: boolean;
} {
  const { enabled = true, activeSelector = defaultActiveSelector } = options;
  const containerRef = useRef<T | null>(null);
  const indicatorRef = useRef<HTMLSpanElement | null>(null);
  const hasMeasuredRef = useRef(false);
  const lastActiveKeyRef = useRef(activeKey);
  const lastRectRef = useRef<IndicatorRect | null>(null);
  const syncRef = useRef<((animate: boolean) => HTMLElement | null) | null>(null);
  const observerRef = useRef<ResizeObserver | null>(null);
  const observedRef = useRef<WeakSet<Element>>(new WeakSet());
  const [ready, setReady] = useState(false);

  const observeElements = (
    container: HTMLElement,
    indicator: HTMLElement,
    activeItem: HTMLElement | null
  ) => {
    const observer = observerRef.current;
    if (!observer) return;
    const observed = observedRef.current;
    const track = (el: Element | null) => {
      if (!el || el === indicator || observed.has(el)) return;
      observed.add(el);
      observer.observe(el);
    };
    track(container);
    for (const child of container.children) {
      track(child);
    }
    track(activeItem);
  };

  useLayoutEffect(() => {
    const container = containerRef.current;
    const indicator = indicatorRef.current;
    if (!enabled || !container || !indicator) {
      hasMeasuredRef.current = false;
      lastRectRef.current = null;
      syncRef.current = null;
      observerRef.current = null;
      setReady(false);
      return;
    }

    const sync = (animate: boolean): HTMLElement | null => {
      const measured = measureActiveItem(container, activeSelector);
      if (!measured) {
        hasMeasuredRef.current = false;
        lastRectRef.current = null;
        indicator.dataset.animate = "false";
        indicator.dataset.ready = "false";
        setReady(false);
        return null;
      }

      if (
        !animate &&
        hasMeasuredRef.current &&
        sameRect(lastRectRef.current, measured.rect)
      ) {
        return measured.item;
      }

      if (animate && indicator.dataset.animate !== "true") {
        // Ensure the prior snapped geometry is committed before turning on transitions.
        indicator.getBoundingClientRect();
      }

      indicator.dataset.animate = animate ? "true" : "false";
      writeRect(indicator, measured.rect);
      indicator.dataset.ready = "true";
      lastRectRef.current = measured.rect;
      hasMeasuredRef.current = true;
      setReady(true);
      return measured.item;
    };

    syncRef.current = sync;
    const keyChanged = hasMeasuredRef.current && lastActiveKeyRef.current !== activeKey;
    const activeItem = sync(keyChanged);
    lastActiveKeyRef.current = activeKey;

    if (typeof ResizeObserver === "undefined") {
      return () => {
        syncRef.current = null;
      };
    }

    const observer = new ResizeObserver(() => {
      sync(false);
    });
    observerRef.current = observer;
    observedRef.current = new WeakSet();
    observeElements(container, indicator, activeItem);

    let cancelled = false;
    const fonts = container.ownerDocument.fonts;
    if (fonts && fonts.status !== "loaded") {
      void fonts.ready.then(() => {
        if (!cancelled) sync(false);
      });
    }

    return () => {
      cancelled = true;
      syncRef.current = null;
      observerRef.current = null;
      observer.disconnect();
    };
  }, [activeKey, activeSelector, enabled]);

  // Keep the indicator aligned when sibling labels grow/shrink or items are
  // added/removed without changing `activeKey` or the container's outer size.
  useLayoutEffect(() => {
    if (!enabled) return;
    const container = containerRef.current;
    const indicator = indicatorRef.current;
    const activeItem = syncRef.current?.(false) ?? null;
    if (container && indicator) {
      observeElements(container, indicator, activeItem);
    }
  });

  return { containerRef, indicatorRef, ready };
}

export interface SegmentedIndicatorProps extends HTMLAttributes<HTMLSpanElement> {
  indicatorRef: RefObject<HTMLSpanElement | null>;
}

/** Sliding active-state pill placed inside a `.comma-segmented-track` container. */
export function SegmentedIndicator({
  className,
  indicatorRef,
  ...props
}: SegmentedIndicatorProps) {
  return (
    <span
      aria-hidden="true"
      className={cx("comma-segmented-indicator", className)}
      data-animate="false"
      data-ready="false"
      data-slot="segmented-indicator"
      ref={indicatorRef}
      {...props}
    />
  );
}
