import {
  isReducedMotionEnabled,
  motionDuration,
  motionEasing,
  motionScale,
} from "@comma/ui/tokens";
import {
  useCallback,
  useEffect,
  useRef,
  type MouseEvent as ReactMouseEvent,
  type PointerEvent as ReactPointerEvent,
} from "react";

/**
 * Motion of the decision deck's single-card stack (HomeFirstPrinciples).
 *
 * One card is on top. The cards under it show as one or two blank sheets
 * fanned out above it, each a step higher and tilted a touch further
 * (home-desk.css `.comma-fp-stack-layer`).
 * A card that leaves is thrown in the direction of what happened to it:
 * done to the right, marked done to the left, snoozed down. The next card
 * rises from the first sheet into its place. Transform and opacity only.
 */

/** Why the top card leaves. */
export type DeckCardExit = "execute" | "dismiss" | "snooze" | "next" | "prev";

/** How the new top card arrives. `return` is an Undo dropping it back on top. */
export type DeckCardEnter = "promote" | "return";

/** Tilt per pixel of horizontal drag, and the tilt a thrown card ends at. */
const DRAG_TILT_DEG_PER_PX = 0.035;
const THROW_TILT_DEG = 6;

/** A drag moves the card only once it is clearly horizontal. */
const DRAG_SLOP_PX = 8;
/** Past an end of the deck, a drag moves the card this much of the pointer. */
const DRAG_RESISTANCE = 0.25;

/** Distance a released card must travel to switch cards: a quarter of the
 * card, never more than a comfortable flick on a wide window. */
function commitDistance(card: HTMLElement): number {
  return Math.min(card.offsetWidth * 0.25, 140);
}

export function deckMotionReduced(): boolean {
  return isReducedMotionEnabled();
}

function exitKeyframes(card: HTMLElement, exit: DeckCardExit): Keyframe[] {
  const from = card.style.transform || "none";
  const width = card.offsetWidth;
  const height = card.offsetHeight;
  const shrink = motionScale.routineDismiss;
  switch (exit) {
    case "execute":
      return [
        { opacity: 1, transform: from },
        {
          opacity: 0,
          transform: `translate(${width * 0.9}px, -${height * 0.04}px) rotate(${THROW_TILT_DEG}deg)`,
        },
      ];
    case "dismiss":
      return [
        { opacity: 1, transform: from },
        {
          opacity: 0,
          transform: `translate(-${width * 0.9}px, -${height * 0.04}px) rotate(-${THROW_TILT_DEG}deg)`,
        },
      ];
    case "snooze":
      return [
        { opacity: 1, transform: from },
        { opacity: 0, transform: `translateY(${height * 0.35}px) scale(${shrink})` },
      ];
    case "next":
      return [
        { opacity: 1, transform: from },
        {
          opacity: 0,
          transform: `translateX(-${width * 0.45}px) rotate(-${THROW_TILT_DEG / 2}deg)`,
        },
      ];
    case "prev":
      return [
        { opacity: 1, transform: from },
        {
          opacity: 0,
          transform: `translateX(${width * 0.45}px) rotate(${THROW_TILT_DEG / 2}deg)`,
        },
      ];
  }
}

function findStackCard(stack: HTMLElement, id: string): HTMLElement | undefined {
  for (const el of stack.querySelectorAll<HTMLElement>("[data-fp-card-id]")) {
    if (el.dataset.fpCardId === id) return el;
  }
  return undefined;
}

/**
 * Leaves an inert copy of the top card where it stands (dragged or not)
 * and throws it away while React puts the next card in its place. The copy
 * carries no test ids or card id, so nothing finds it as a card.
 */
export function playDeckCardExit(
  stack: HTMLElement | null,
  id: string,
  exit: DeckCardExit
): void {
  if (!stack || deckMotionReduced()) return;
  const card = findStackCard(stack, id);
  const layer = stack.querySelector<HTMLElement>(".comma-fp-feed-ghosts");
  if (!card || !layer || typeof card.animate !== "function") return;
  const ghost = card.cloneNode(true) as HTMLElement;
  const sourceFields = card.querySelectorAll("textarea");
  ghost.querySelectorAll("textarea").forEach((field, index) => {
    field.value = sourceFields[index]?.value ?? field.value;
  });
  for (const node of [ghost, ...ghost.querySelectorAll("[data-testid]")]) {
    node.removeAttribute("data-testid");
  }
  ghost.removeAttribute("data-fp-card-id");
  ghost.removeAttribute("data-dragging");
  ghost.setAttribute("aria-hidden", "true");
  ghost.inert = true;
  ghost.classList.add("comma-fp-feed-ghost");
  ghost.style.top = `${card.offsetTop}px`;
  ghost.style.left = `${card.offsetLeft}px`;
  ghost.style.width = `${card.offsetWidth}px`;
  ghost.style.height = `${card.offsetHeight}px`;
  layer.append(ghost);
  const remove = () => ghost.remove();
  ghost
    .animate(exitKeyframes(card, exit), {
      duration: motionDuration.routineDismissClose,
      easing: motionEasing.surfaceSmoothOut,
      fill: "forwards",
    })
    .finished.then(remove, remove);
}

/**
 * Brings the new top card in: from the first sheet's pose (a step up and
 * left, tilted, a hair small) straightened and grown into place, or dropped back on top for
 * an Undo. The pose is read from the stack's own variables (home-desk.css).
 */
export function playDeckCardEnter(
  card: HTMLElement | null,
  enter: DeckCardEnter
): void {
  if (!card || deckMotionReduced() || typeof card.animate !== "function") return;
  const style = getComputedStyle(card);
  const rawStep = Number.parseFloat(style.getPropertyValue("--fp-stack-step"));
  const step = Number.isFinite(rawStep) ? rawStep : 0;
  const from =
    enter === "promote"
      ? `translateY(-${step}px) scale(0.95)`
      : `translateY(-${step * 2}px) scale(${motionScale.pressed})`;
  card.animate(
    [
      { opacity: 0, transform: from },
      { offset: 0.4, opacity: 1 },
      { opacity: 1, transform: "none" },
    ],
    {
      duration: motionDuration.dialogEnter,
      easing: motionEasing.surfaceSmoothOut,
    }
  );
}

type DragState = {
  card: HTMLElement;
  pointerId: number;
  startX: number;
  startY: number;
  dx: number;
  dragging: boolean;
};

/**
 * Drag the top card sideways to switch cards: left for the next card, right
 * for the previous one. A short drag springs back; past an end of the deck the
 * card resists. A mouse drags from the card's header only, so text in the card
 * stays selectable; touch and pen drag from anywhere that is not a control.
 * Nothing is decided by a drag: executing and marking done stay buttons.
 */
export function useDeckSwipe(options: {
  canGo: (direction: -1 | 1) => boolean;
  isInteractive: (target: EventTarget | null) => boolean;
  onCommit: (direction: -1 | 1) => void;
}) {
  const optionsRef = useRef(options);
  optionsRef.current = options;
  const stateRef = useRef<DragState | undefined>(undefined);
  const suppressClickRef = useRef(false);
  const detachRef = useRef<(() => void) | undefined>(undefined);

  useEffect(() => () => detachRef.current?.(), []);

  const onPointerDown = useCallback((event: ReactPointerEvent<HTMLElement>) => {
    // A drag released off the card left no click to swallow.
    suppressClickRef.current = false;
    if (event.button !== 0 || stateRef.current) return;
    const target = event.target;
    if (!(target instanceof Element)) return;
    const card = target.closest<HTMLElement>("[data-fp-card-id]");
    if (!card || !event.currentTarget.contains(card)) return;
    if (optionsRef.current.isInteractive(target)) return;
    if (event.pointerType === "mouse" && !target.closest(".comma-fp-feed-card-head")) {
      return;
    }
    stateRef.current = {
      card,
      dragging: false,
      dx: 0,
      pointerId: event.pointerId,
      startX: event.clientX,
      startY: event.clientY,
    };

    const move = (moveEvent: PointerEvent) => {
      const state = stateRef.current;
      if (!state || moveEvent.pointerId !== state.pointerId) return;
      const dx = moveEvent.clientX - state.startX;
      const dy = moveEvent.clientY - state.startY;
      if (!state.dragging) {
        if (Math.abs(dy) > DRAG_SLOP_PX && Math.abs(dy) > Math.abs(dx)) {
          end();
          return;
        }
        if (Math.abs(dx) < DRAG_SLOP_PX) return;
        state.dragging = true;
        state.card.dataset.dragging = "true";
        state.card.setPointerCapture?.(state.pointerId);
        globalThis.getSelection?.()?.removeAllRanges();
      }
      const direction: -1 | 1 = dx < 0 ? 1 : -1;
      const shown = optionsRef.current.canGo(direction) ? dx : dx * DRAG_RESISTANCE;
      state.dx = shown;
      state.card.style.transform = `translateX(${shown}px) rotate(${shown * DRAG_TILT_DEG_PER_PX}deg)`;
    };

    const up = (upEvent: PointerEvent) => {
      const state = stateRef.current;
      if (!state || upEvent.pointerId !== state.pointerId) return;
      if (!state.dragging) {
        end();
        return;
      }
      suppressClickRef.current = true;
      const direction: -1 | 1 = state.dx < 0 ? 1 : -1;
      const committed =
        Math.abs(state.dx) >= commitDistance(state.card) &&
        optionsRef.current.canGo(direction);
      const released = state.card;
      end();
      if (committed) {
        // The thrown copy starts where the card was let go (playDeckCardExit
        // reads the inline transform); the card itself is replaced.
        optionsRef.current.onCommit(direction);
        released.style.transform = "";
        delete released.dataset.dragging;
        return;
      }
      const from = released.style.transform;
      released.style.transform = "";
      delete released.dataset.dragging;
      if (from && !deckMotionReduced() && typeof released.animate === "function") {
        released.animate([{ transform: from }, { transform: "none" }], {
          duration: motionDuration.spatialMove,
          easing: motionEasing.surfaceSmoothOut,
        });
      }
    };

    const cancel = (cancelEvent: PointerEvent) => {
      const state = stateRef.current;
      if (!state || cancelEvent.pointerId !== state.pointerId) return;
      state.card.style.transform = "";
      delete state.card.dataset.dragging;
      end();
    };

    function end() {
      detachRef.current?.();
    }

    window.addEventListener("pointermove", move);
    window.addEventListener("pointerup", up);
    window.addEventListener("pointercancel", cancel);
    detachRef.current = () => {
      window.removeEventListener("pointermove", move);
      window.removeEventListener("pointerup", up);
      window.removeEventListener("pointercancel", cancel);
      stateRef.current = undefined;
      detachRef.current = undefined;
    };
  }, []);

  /** A drag that ends over the card is no click on it. */
  const onClickCapture = useCallback((event: ReactMouseEvent<HTMLElement>) => {
    if (!suppressClickRef.current) return;
    suppressClickRef.current = false;
    event.preventDefault();
    event.stopPropagation();
  }, []);

  return { onClickCapture, onPointerDown };
}
