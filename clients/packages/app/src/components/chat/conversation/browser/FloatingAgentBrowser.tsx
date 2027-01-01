import {
  useCallback,
  useLayoutEffect,
  useRef,
  useState,
  type PointerEvent,
  type ReactNode,
  type RefObject,
} from "react";
import { consumeAgentBrowserOrigin } from "./agentBrowserPlace";

/** Where the reader put the window, in CSS pixels from the chat's top left corner, and how wide they made it. */
export type FloatingSpot = { x: number; y: number; width: number };
/** The chat's size, and the top of its part the window may cover (below its header, which stays reachable). */
export type FloatingArea = { width: number; height: number; top: number };
/**
 * What the window holds besides its screen (`chrome`: toolbar, address row, notices and controls) and the screen's
 * proportions (`ratio`, width over height): its height is `chrome + width / ratio`.
 */
export type FloatingShape = { chrome: number; ratio: number };

const STORAGE_KEY = "comma.agent-browser.floating";
/** Space kept between the window and the chat's edges. */
const EDGE = 16;
const MIN_WIDTH = 360;
const DEFAULT_WIDTH = 720;

function storedSpot(): FloatingSpot | undefined {
  try {
    const raw = window.localStorage.getItem(STORAGE_KEY);
    if (!raw) return undefined;
    const value = JSON.parse(raw) as Partial<FloatingSpot>;
    return [value.x, value.y, value.width].every(
      (n) => typeof n === "number" && Number.isFinite(n)
    )
      ? (value as FloatingSpot)
      : undefined;
  } catch {
    return undefined;
  }
}

function storeSpot(spot: FloatingSpot) {
  try {
    window.localStorage.setItem(STORAGE_KEY, JSON.stringify(spot));
  } catch {
    // The window opens where it was in this window only.
  }
}

/**
 * Where the window is and how large: as wide as the reader made it, its height following its content, inside the chat
 * below its header. A window too tall for the chat gets narrower, so its whole screen still shows.
 */
export function placeWindow(
  spot: FloatingSpot,
  area: FloatingArea,
  shape: FloatingShape
) {
  const top = area.top + EDGE;
  const tallest = Math.max(0, area.height - top - EDGE);
  const fitting = Math.max(0, (tallest - shape.chrome) * shape.ratio);
  const widest = Math.max(0, area.width - 2 * EDGE);
  const width = Math.max(
    Math.min(MIN_WIDTH, widest, fitting),
    Math.min(spot.width, widest, fitting)
  );
  const height = shape.chrome + width / shape.ratio;
  return {
    width,
    height,
    x: Math.max(EDGE, Math.min(spot.x, area.width - width - EDGE)),
    y: Math.max(top, Math.min(spot.y, area.height - height - EDGE)),
  };
}

/** Where the window first opens: at the top right under the chat's header, as wide as fits. */
export function defaultSpot(area: FloatingArea): FloatingSpot {
  const width = Math.min(DEFAULT_WIDTH, area.width - 2 * EDGE);
  return { x: area.width - width - EDGE, y: area.top + EDGE, width };
}

type Gesture = {
  kind: "move" | "resize";
  pointer: number;
  x: number;
  y: number;
  from: FloatingSpot;
};

/**
 * A window over the chat (`area`) that the reader moves by its title bar (`[data-agent-browser-drag]`) and widens or
 * narrows by its corner; its height follows what it holds, so taking control of the browser makes it taller. It never
 * covers the chat's header (`.comma-chat-header`, or `[data-agent-browser-header]` where the chat has none), where its
 * trigger is. Its place and width stay for the reader's next window, kept inside the chat as it resizes.
 */
export function FloatingAgentBrowser({
  area,
  browserKey,
  headerOffsetKey,
  children,
}: {
  area: RefObject<HTMLElement | null>;
  browserKey?: string | undefined;
  headerOffsetKey?: boolean | string | undefined;
  children: ReactNode;
}) {
  const root = useRef<HTMLDivElement>(null);
  const entered = useRef(false);
  const [spot, setSpot] = useState<FloatingSpot>();
  const [bounds, setBounds] = useState<FloatingArea>();
  const [shape, setShape] = useState<FloatingShape>({ chrome: 0, ratio: 16 / 9 });
  const gesture = useRef<Gesture | undefined>(undefined);
  const measureArea = useCallback((): FloatingArea | undefined => {
    const element = area.current;
    const box = element?.getBoundingClientRect();
    if (!element || !box) return undefined;
    const header = element
      .querySelector(".comma-chat-header, [data-agent-browser-header]")
      ?.getBoundingClientRect();
    return {
      width: box.width,
      height: box.height,
      top: header ? Math.max(0, header.bottom - box.top) : 0,
    };
  }, [area]);
  // The chat's size, and the window's own content: what is not its screen, and the screen's proportions.
  useLayoutEffect(() => {
    const element = area.current;
    const first = measureArea();
    if (!element || !first) return;
    setBounds(first);
    setSpot((current) => current ?? storedSpot() ?? defaultSpot(first));
    const measureShape = () => {
      const frame = root.current;
      const screen = frame?.querySelector("canvas")?.getBoundingClientRect();
      if (!frame || !screen || screen.width <= 0 || screen.height <= 0) return;
      const chrome = frame.getBoundingClientRect().height - screen.height;
      const ratio = screen.width / screen.height;
      setShape((current) =>
        Math.abs(current.chrome - chrome) < 0.5 &&
        Math.abs(current.ratio - ratio) < 0.001
          ? current
          : { chrome, ratio }
      );
    };
    measureShape();
    if (typeof ResizeObserver === "undefined") return;
    const observer = new ResizeObserver(() => {
      const next = measureArea();
      if (next)
        setBounds((current) =>
          current &&
          current.width === next.width &&
          current.height === next.height &&
          current.top === next.top
            ? current
            : next
        );
      measureShape();
    });
    observer.observe(element);
    if (root.current) observer.observe(root.current);
    return () => observer.disconnect();
  }, [area, measureArea]);

  useLayoutEffect(() => {
    const next = measureArea();
    if (!next) return;
    setBounds((current) =>
      current &&
      current.width === next.width &&
      current.height === next.height &&
      current.top === next.top
        ? current
        : next
    );
  }, [headerOffsetKey, measureArea]);

  const placed = spot && bounds ? placeWindow(spot, bounds, shape) : undefined;
  const activeAnim = useRef<Animation | null>(null);

  // Animate once when first placed: isotropic FLIP from an inline card's
  // footprint when popped out from chat, or a crisp compositor PiP entrance.
  useLayoutEffect(() => {
    if (!placed || entered.current || !root.current) return;
    entered.current = true;
    const node = root.current;
    const reduced =
      document.documentElement.dataset.commaReducedMotion === "true" ||
      (typeof matchMedia === "function" &&
        matchMedia("(prefers-reduced-motion: reduce)").matches);
    const origin = browserKey ? consumeAgentBrowserOrigin(browserKey) : undefined;
    if (reduced || typeof node.animate !== "function") return;
    activeAnim.current?.cancel();
    const target = node.getBoundingClientRect();
    let anim: Animation;
    if (origin && target.width > 0 && target.height > 0) {
      const dx = origin.left - target.left;
      const dy = origin.top - target.top;
      // Uniform scale keeps the 44px toolbar typography & icons undistorted.
      const scale = Math.max(0.5, Math.min(1.6, origin.width / target.width));
      node.style.transformOrigin = "top left";
      anim = node.animate(
        [
          {
            transform: `translate(${dx}px, ${dy}px) scale(${scale})`,
            opacity: 0.92,
          },
          { transform: "translate(0px, 0px) scale(1)", opacity: 1 },
        ],
        {
          duration: 240,
          easing: "cubic-bezier(0.32, 0.72, 0, 1)",
        }
      );
    } else {
      anim = node.animate([{ opacity: 0 }, { opacity: 1 }], {
        duration: 150,
        easing: "cubic-bezier(0.22, 1, 0.36, 1)",
      });
    }
    activeAnim.current = anim;
    const cleanup = () => {
      if (activeAnim.current === anim) {
        activeAnim.current = null;
        node.style.removeProperty("transform-origin");
      }
    };
    void anim.finished.then(cleanup, cleanup);
    return () => {
      if (activeAnim.current === anim) {
        anim.cancel();
        activeAnim.current = null;
        node.style.removeProperty("transform-origin");
      }
    };
  }, [browserKey, placed]);

  const begin = (event: PointerEvent<HTMLElement>, kind: Gesture["kind"]) => {
    if (!placed || event.button !== 0) return;
    event.preventDefault();
    gesture.current = {
      kind,
      pointer: event.pointerId,
      x: event.clientX,
      y: event.clientY,
      from: { x: placed.x, y: placed.y, width: placed.width },
    };
    event.currentTarget.setPointerCapture(event.pointerId);
  };
  const follow = (event: PointerEvent<HTMLElement>) => {
    const current = gesture.current;
    if (!current || event.pointerId !== current.pointer) return;
    const dx = event.clientX - current.x;
    const dy = event.clientY - current.y;
    const { from } = current;
    setSpot(
      current.kind === "move"
        ? { ...from, x: from.x + dx, y: from.y + dy }
        : { ...from, width: from.width + dx }
    );
  };
  const end = (event: PointerEvent<HTMLElement>) => {
    if (gesture.current?.pointer !== event.pointerId) return;
    gesture.current = undefined;
    if (event.currentTarget.hasPointerCapture(event.pointerId))
      event.currentTarget.releasePointerCapture(event.pointerId);
    // What is kept is where the window is, not where the pointer went past an edge.
    if (placed) {
      const kept = { x: placed.x, y: placed.y, width: placed.width };
      setSpot(kept);
      storeSpot(kept);
    }
  };

  return (
    <div
      ref={root}
      data-agent-browser-floating=""
      className="absolute z-(--z-index-picture-in-picture) flex"
      style={
        placed
          ? { left: placed.x, top: placed.y, width: placed.width }
          : { visibility: "hidden" }
      }
      onPointerDown={(event) => {
        if (
          !(event.target instanceof Element) ||
          !event.target.closest("[data-agent-browser-drag]") ||
          event.target.closest("button, input, a, [role=button], [role=combobox]")
        )
          return;
        begin(event, "move");
      }}
      onPointerMove={follow}
      onPointerUp={end}
      onPointerCancel={end}
    >
      {children}
      {/* The corner widens or narrows the window; its moves reach the window's handlers. */}
      <span
        aria-hidden
        data-agent-browser-resize=""
        className="absolute right-0 bottom-0 size-4 cursor-ew-resize"
        onPointerDown={(event) => {
          event.stopPropagation();
          begin(event, "resize");
        }}
      />
    </div>
  );
}
