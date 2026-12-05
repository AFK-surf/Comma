import {
  createContext,
  useContext,
  useLayoutEffect,
  useRef,
  useState,
  type ReactNode,
  type RefObject,
} from "react";

// Matches React Aria's default 12px horizontal containerPadding on each side.
const OVERLAY_BOUNDARY_HORIZONTAL_INSET_PX = 24;

const OverlayBoundaryContext = createContext<RefObject<Element | null> | undefined>(
  undefined
);

export interface OverlayBoundaryProviderProps {
  /**
   * Element whose bounds keep floating overlays (such as hover cards and
   * hover panels) inside the surface — for example, clear of a native browser
   * view beside a route. Pass `undefined` to clear an inherited boundary
   * inside a full-window modal.
   */
  boundaryRef: RefObject<Element | null> | undefined;
  children: ReactNode;
}

export function OverlayBoundaryProvider({
  boundaryRef,
  children,
}: OverlayBoundaryProviderProps) {
  return (
    <OverlayBoundaryContext.Provider value={boundaryRef}>
      {children}
    </OverlayBoundaryContext.Provider>
  );
}

export function useOverlayBoundary(): RefObject<Element | null> | undefined {
  return useContext(OverlayBoundaryContext);
}

/**
 * Resolves `boundaryRef.current` while an overlay is active and triggers a
 * single layout re-sync if the ref attaches after the first render pass.
 */
export function useOverlayBoundaryElement(
  boundaryRef: RefObject<Element | null> | undefined,
  active: boolean
): Element | null {
  const [, syncBoundary] = useState(0);
  const boundaryElement = active ? (boundaryRef?.current ?? null) : null;
  useLayoutEffect(() => {
    if (active && (boundaryRef?.current ?? null) !== boundaryElement) {
      syncBoundary((count) => count + 1);
    }
  }, [active, boundaryElement, boundaryRef]);
  return boundaryElement;
}

function readCssMaxWidthPx(element: HTMLElement): number | undefined {
  const previousInlineMaxWidth = element.style.maxWidth;
  element.style.maxWidth = "";
  const computed = getComputedStyle(element).maxWidth;
  element.style.maxWidth = previousInlineMaxWidth;
  if (!computed.endsWith("px")) return undefined;
  const parsed = Number.parseFloat(computed);
  return Number.isFinite(parsed) ? parsed : undefined;
}

/**
 * Computes an inline `maxWidth` only when the boundary is tighter than the
 * overlay's own CSS `max-width` (or when CSS sets none). That preserves tighter
 * caller utilities like `max-w-[200px]` in wide panes while still clamping them
 * when the boundary shrinks narrower than the caller's cap.
 */
export function useBoundaryMaxWidth({
  active,
  boundaryElement,
  className,
  overlayRef,
  updatePosition,
}: {
  active: boolean;
  boundaryElement: Element | null;
  className?: string | undefined;
  overlayRef: RefObject<HTMLElement | null>;
  updatePosition: () => void;
}): number | undefined {
  const [maxWidth, setMaxWidth] = useState<number | undefined>(undefined);
  const maxWidthRef = useRef<number | undefined>(undefined);
  maxWidthRef.current = maxWidth;
  const updatePositionRef = useRef(updatePosition);
  updatePositionRef.current = updatePosition;

  useLayoutEffect(() => {
    if (!active || !boundaryElement) {
      setMaxWidth((current) => (current === undefined ? current : undefined));
      return undefined;
    }

    const syncMaxWidth = () => {
      const boundaryWidth = boundaryElement.clientWidth;
      const next =
        boundaryWidth > 0
          ? (() => {
              const available = Math.max(
                0,
                boundaryWidth - OVERLAY_BOUNDARY_HORIZONTAL_INSET_PX
              );
              const overlay = overlayRef.current;
              const cssMaxWidth = overlay ? readCssMaxWidthPx(overlay) : undefined;
              return cssMaxWidth !== undefined && cssMaxWidth <= available
                ? undefined
                : available;
            })()
          : undefined;
      const unchanged = next === maxWidthRef.current;
      setMaxWidth((current) => (current === next ? current : next));
      return unchanged;
    };

    syncMaxWidth();

    const handleResize = () => {
      // When maxWidth changes, the layout effect below repositions after the
      // new inline maxWidth commits; otherwise reposition immediately.
      if (syncMaxWidth()) updatePositionRef.current();
    };

    const observer =
      typeof ResizeObserver === "undefined" ? null : new ResizeObserver(handleResize);
    observer?.observe(boundaryElement);
    if (typeof window !== "undefined") {
      window.addEventListener("resize", handleResize);
    }
    return () => {
      observer?.disconnect();
      if (typeof window !== "undefined") {
        window.removeEventListener("resize", handleResize);
      }
    };
  }, [active, boundaryElement, className, overlayRef]);

  useLayoutEffect(() => {
    if (!active || !boundaryElement) return;
    updatePositionRef.current();
  }, [active, boundaryElement, maxWidth]);

  return maxWidth;
}
