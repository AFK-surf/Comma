import { isReducedMotionEnabled } from "@comma/ui/tokens";
import {
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  type ReactNode,
} from "react";
import type { HomeReelAction } from "./HomeReel";
import { useHomeReelKeys } from "./homeReelKeys";

/** The left side while deciding: a card in it stands 400 wide, which its actions need to go by name. */
export const homeDecideMinWidth = 416;

/** Cards drawn at first, and each time the end comes near. */
const cardsAtOnce = 4;
const cardExit = 100;
const cardEnter = 160;
const makeRoom = { duration: 320, easing: "cubic-bezier(0.22, 1, 0.36, 1)" };

/**
 * The order of a list the reader is deciding through: `shown` as it stands, and
 * what came since where it belongs, but never above the one being read.
 */
export function steadyOrder(
  shown: readonly string[],
  incoming: readonly string[],
  reading: string | undefined
): readonly string[] {
  const here = new Set(incoming);
  const next = shown.filter((id) => here.has(id));
  const known = new Set(next);
  for (const [index, id] of incoming.entries()) {
    if (known.has(id)) continue;
    const before = index > 0 ? next.indexOf(incoming[index - 1]!) + 1 : 0;
    const floor = reading === undefined ? 0 : next.indexOf(reading) + 1;
    next.splice(Math.max(before, floor), 0, id);
    known.add(id);
  }
  return next.length === shown.length && next.every((id, at) => id === shown[at])
    ? shown
    : next;
}

/** `items` in the order they stood in when the list opened, while it is open. */
export function useSteadyOrder<T extends { id: string }>(
  items: T[],
  open: boolean,
  reading: string | undefined
): T[] {
  const [order, setOrder] = useState<readonly string[]>();
  const ids = items.map((item) => item.id);
  const next = open ? steadyOrder(order ?? ids, ids, reading) : undefined;
  if (next !== order) setOrder(next);
  return useMemo(() => {
    if (!next) return items;
    const byId = new Map(items.map((item) => [item.id, item]));
    return next.map((id) => byId.get(id)!);
  }, [items, next]);
}

/** How far a card is drawn from its place, mid-move. */
const driftOf = (node: HTMLElement) => {
  const { transform } = getComputedStyle(node);
  return transform === "none" || !transform ? 0 : new DOMMatrixReadOnly(transform).m42;
};

/** A card settled fades where it stood; the ones under it move up over its place. */
function useListMotion(ids: string) {
  const list = useRef<HTMLUListElement>(null);
  const last = useRef<{ ids: string; at: Map<HTMLElement, number> }>(undefined);
  // Every draw: a card may have grown by itself since the list last changed.
  useLayoutEffect(() => {
    const here = list.current!;
    const cards = [...here.children].filter(
      (node): node is HTMLElement =>
        node instanceof HTMLElement && !node.dataset.leaving
    );
    const at = new Map(cards.map((node) => [node, node.offsetTop]));
    const before = last.current;
    last.current = { ids, at };
    if (!before || before.ids === ids || isReducedMotionEnabled() || !here.animate)
      return;
    for (const [node, top] of before.at) {
      if (at.has(node)) continue;
      const ghost = node.cloneNode(true) as HTMLElement;
      ghost.dataset.leaving = "";
      ghost.inert = true;
      ghost.style.top = `${top}px`;
      here.append(ghost);
      const fade = ghost.animate([{ opacity: 1 }, { opacity: 0 }], {
        duration: cardExit,
        fill: "forwards",
      });
      fade.finished.then(
        () => ghost.remove(),
        () => ghost.remove()
      );
    }
    for (const [node, top] of at) {
      const was = before.at.get(node);
      if (was === undefined) {
        node.animate([{ opacity: 0 }, { opacity: 1 }], cardEnter);
        continue;
      }
      const from = was + driftOf(node) - top;
      if (Math.abs(from) < 0.5) continue;
      for (const running of node.getAnimations()) running.cancel();
      node.animate(
        [{ transform: `translateY(${from}px)` }, { transform: "none" }],
        makeRoom
      );
    }
  });
  return list;
}

/**
 * What waits on the reader, one under the other in Home's left side, the most
 * pressing first. The keys act on the card being read.
 */
export function HomeDecidePane({
  actions,
  cards,
  empty,
  onRead,
  onStep,
  reading,
}: {
  /** What the keys do to the card being read. */
  actions: readonly HomeReelAction[];
  cards: readonly { id: string; node: ReactNode }[];
  empty: ReactNode;
  onRead: (id: string) => void;
  onStep: (by: -1 | 1) => void;
  reading: string | undefined;
}) {
  useHomeReelKeys(true, actions, onStep);
  // A card reads what it is about once it is drawn: those far down wait.
  const end = useRef<HTMLDivElement>(null);
  const [batches, setBatches] = useState(1);
  const drawn = Math.max(
    batches * cardsAtOnce,
    cards.findIndex((card) => card.id === reading) + 2
  );
  const more = drawn < cards.length;
  useEffect(() => {
    if (!more || typeof IntersectionObserver === "undefined") return undefined;
    const observer = new IntersectionObserver(
      ([entry]) => {
        if (entry!.isIntersecting) setBatches(Math.ceil(drawn / cardsAtOnce) + 1);
      },
      { root: end.current!.parentElement, rootMargin: "0px 0px 100% 0px" }
    );
    observer.observe(end.current!);
    return () => observer.disconnect();
  }, [drawn, more]);
  const shown = cards.slice(0, drawn);
  const list = useListMotion(shown.map((card) => card.id).join("\n"));
  // Opening on a card, or stepping to it, brings it into view.
  useLayoutEffect(() => {
    if (!reading) return;
    list.current
      ?.querySelector(`:scope > [data-card="${CSS.escape(reading)}"]`)
      ?.scrollIntoView?.({ block: "nearest" });
  }, [list, reading]);
  return (
    <div className="comma-fp-deck-sheet comma-space-deck" data-testid="fp-deck-sheet">
      <div className="comma-space-deck-scroll">
        <ul className="comma-space-deck-list" ref={list}>
          {shown.map(({ id, node }) => (
            <li
              data-card={id}
              data-reading={id === reading || undefined}
              key={id}
              onFocusCapture={() => onRead(id)}
              onPointerDownCapture={() => onRead(id)}
            >
              {node}
            </li>
          ))}
        </ul>
        {cards.length === 0 ? empty : null}
        <div aria-hidden data-testid="fp-deck-end" ref={end} />
      </div>
    </div>
  );
}
