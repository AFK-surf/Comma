import { uiClock } from "@comma/ui/clock";
import { isReducedMotionEnabled, motionDuration } from "@comma/ui/tokens";
import { useLayoutEffect, useRef, useState } from "react";
import { createPortal } from "react-dom";

/** The corner of a card (`--space-corner`). */
const corner = 20;

const OPEN_TRACK_MS = 250;
const CLOSE_TRACK_MS = 140;

const card = (id: string) =>
  document.querySelector<HTMLElement>(
    `[data-widget-id="${CSS.escape(id)}"] > .comma-widget-lift`
  );

/** Live rendered box of the card (includes current CSS scale), clipped to its scroll viewport. */
function shownBox(node: HTMLElement) {
  const box = node.getBoundingClientRect();
  const page = node.closest("[data-space-scroll]")?.getBoundingClientRect() ?? box;
  const top = Math.max(box.top, page.top);
  const bottom = Math.min(box.bottom, page.bottom);
  return {
    left: box.left,
    top,
    width: box.width,
    height: Math.max(0, bottom - top),
  };
}

/** The window with a card cut out of it, corners and all. */
const around = ({ height, left, top, width }: ReturnType<typeof shownBox>) => {
  const r = Math.min(corner, width / 2, height / 2);
  const arc = (x: number, y: number) => `a${r},${r} 0 0 1 ${x},${y}`;
  return `path(evenodd,"M0,0H${window.innerWidth}V${window.innerHeight}H0Z M${left + r},${top}h${width - 2 * r}${arc(r, r)}v${height - 2 * r}${arc(-r, r)}h${2 * r - width}${arc(-r, -r)}v${2 * r - height}${arc(r, -r)}Z")`;
};

/**
 * While a widget's menu is open the whole window steps back, soft and dim, and
 * the widget stands in it as it is. Nothing of the widget moves or is drawn again:
 * the veil has a hole where it lies.
 */
export function WidgetSpotlight({ id, open }: { id: string; open: boolean }) {
  const [there, setThere] = useState(open);
  if (open && !there) setThere(true);
  const veil = useRef<HTMLDivElement>(null);
  const edge = useRef<HTMLDivElement>(null);
  useLayoutEffect(() => {
    if (open || !there) return undefined;
    return uiClock.after(isReducedMotionEnabled() ? 0 : motionDuration.menuExit, () =>
      setThere(false)
    );
  }, [open, there]);
  useLayoutEffect(() => {
    if (!there) return undefined;
    const measure = () => {
      const node = card(id);
      if (!node || !veil.current || !edge.current) return;
      const box = shownBox(node);
      veil.current.style.clipPath = around(box);
      Object.assign(edge.current.style, {
        left: `${box.left}px`,
        top: `${box.top}px`,
        width: `${box.width}px`,
        height: `${box.height}px`,
      });
    };
    measure();
    const scroller = card(id)?.closest<HTMLElement>("[data-space-scroll]") ?? null;
    window.addEventListener("resize", measure);
    scroller?.addEventListener("scroll", measure, { passive: true });
    let cancelFrame: (() => void) | undefined;
    if (!isReducedMotionEnabled()) {
      const endAt = uiClock.now() + (open ? OPEN_TRACK_MS : CLOSE_TRACK_MS);
      const tick = () => {
        measure();
        if (uiClock.now() < endAt) {
          cancelFrame = uiClock.frame(tick);
        } else {
          cancelFrame = undefined;
        }
      };
      cancelFrame = uiClock.frame(tick);
    }
    return () => {
      cancelFrame?.();
      window.removeEventListener("resize", measure);
      scroller?.removeEventListener("scroll", measure);
    };
  }, [id, open, there]);
  if (!there) return null;
  return createPortal(
    <div
      aria-hidden
      className="comma-widget-spotlight"
      data-leaving={open ? undefined : ""}
      data-testid="home-widget-spotlight"
      onContextMenu={(event) => {
        event.preventDefault();
        event.stopPropagation();
      }}
    >
      <div className="comma-widget-spotlight-veil" ref={veil} />
      <div className="comma-widget-spotlight-edge" ref={edge} />
    </div>,
    document.body
  );
}
