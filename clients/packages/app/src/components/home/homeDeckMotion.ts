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
 * One card is on top, in the middle of the reel's row; the cards at its sides
 * are glances of theirs (HomeReel.tsx), drawn shorter. Stepping through the
 * queue (the reel's arrows, keys, wheel and side cards) moves the row along:
 * the card shrinks back to a side card's place as the next one comes in from
 * the other side. A card and its glance are one thing in two looks, so where
 * one turns into the other they cross-fade on the move, never swap in place:
 * the glance coming in fades out as the whole card fades in over it, and the
 * card going aside fades into its glance as it lands. A card the reader is
 * done with (its main action, or "Leave it") is lifted off the row, smaller
 * and fading, and the row closes the gap once it is mostly gone. An Undo drops
 * it back on top. Transform and opacity only.
 */

/** Why the top card leaves. */
export type DeckCardExit = "execute" | "dismiss" | "snooze" | "next" | "prev";

/**
 * How the new top card arrives. `return` is an Undo dropping it back on top;
 * `next` and `prev` follow a step through the queue; `fill-next` and
 * `fill-prev` close the gap a card lifted off the row leaves.
 */
export type DeckCardEnter =
  | "promote"
  | "return"
  | "next"
  | "prev"
  | "fill-next"
  | "fill-prev";

/**
 * A step moves a card by one place in the row: its width less what a side
 * card gives up to its scale, plus the gap (home-reel.css `--reel-gap`, and
 * `--reel-peer-scale`), on the iOS drawer curve.
 */
const STEP_MS = 300;
const STEP_EASING = motionEasing.drawer;
const PEER_SCALE = 0.9;
const PEER_OPACITY = 0.4;
const STEP_GAP_FALLBACK_PX = 64;

/**
 * How a card the reader is done with leaves the row: up and set back at once
 * (it answers the click), fully opaque for the first part of its rise, then
 * gone in a short accelerating fade. Half-clear over the reel's dark scrim a
 * card reads as grey: fading over the whole lift (even eased in), it showed
 * as a grey card for most of it.
 */
const LIFT_PX = 56;
const LIFT_SCALE = 0.92;
const LIFT_MS = 220;
const LIFT_FADE_MS = 150;
/** The part of LIFT_FADE_MS the lifted card stays opaque. */
const LIFT_OPAQUE_SHARE = 0.7;
/**
 * The row closes the gap this long after a card is lifted off it, so the
 * lifted card is mostly gone before the next one crosses its place: moving
 * together, two half-clear cards showed through each other.
 */
const FILL_DELAY_MS = 100;
/**
 * A card coming to the middle fades in over its glance this fast: whole
 * while it is still on its way, so the card it passes never shows through.
 */
const CARD_IN_MS = 120;
/** A held glance that no card came for goes away after this long. */
const HELD_GLANCE_MAX_MS = 1500;

function stepDistance(card: HTMLElement): number {
  const gap = Number.parseFloat(getComputedStyle(card).getPropertyValue("--reel-gap"));
  return (
    card.offsetWidth * (1 + PEER_SCALE) * 0.5 +
    (Number.isFinite(gap) ? gap : STEP_GAP_FALLBACK_PX)
  );
}

/** Tilt per pixel of horizontal drag. */
const DRAG_TILT_DEG_PER_PX = 0.035;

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
  const height = card.offsetHeight;
  const shrink = motionScale.routineDismiss;
  switch (exit) {
    // Done with, either way: the card is lifted off the row and set back;
    // the row closes the gap once it is mostly gone (FILL_DELAY_MS).
    case "execute":
    case "dismiss":
      return [
        { transform: from },
        { transform: `translateY(-${LIFT_PX}px) scale(${LIFT_SCALE})` },
      ];
    case "snooze":
      return [
        { opacity: 1, transform: from },
        { opacity: 0, transform: `translateY(${height * 0.35}px) scale(${shrink})` },
      ];
    case "next":
    case "prev": {
      const shift = (exit === "next" ? -1 : 1) * stepDistance(card);
      return [
        { transform: from },
        { transform: `translateX(${shift}px) scale(${PEER_SCALE})` },
      ];
    }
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
  if (exit === "next" || exit === "prev") {
    // To the side card's place and size on the drawer curve. Its fade runs
    // on the clock (eased, it would be over in the first frames): to a side
    // card's look by the time it is nearly there, then into its glance as
    // that fades in under it (playDeckGlanceArrive).
    ghost.animate(exitKeyframes(card, exit), {
      duration: STEP_MS,
      easing: STEP_EASING,
      fill: "forwards",
    });
    ghost
      .animate(
        [{ opacity: 1 }, { offset: 0.5, opacity: PEER_OPACITY }, { opacity: 0 }],
        {
          duration: STEP_MS,
          fill: "forwards",
        }
      )
      .finished.then(remove, remove);
    return;
  }
  if (exit === "execute" || exit === "dismiss") {
    ghost.animate(exitKeyframes(card, exit), {
      duration: LIFT_MS,
      easing: motionEasing.surfaceSmoothOut,
      fill: "forwards",
    });
    ghost
      .animate(
        [
          { opacity: 1 },
          { offset: LIFT_OPAQUE_SHARE, opacity: 1, easing: motionEasing.sharpIn },
          { opacity: 0 },
        ],
        { duration: LIFT_FADE_MS, fill: "forwards" }
      )
      .finished.then(remove, remove);
    return;
  }
  ghost
    .animate(exitKeyframes(card, exit), {
      duration: motionDuration.routineDismissClose,
      easing: motionEasing.surfaceSmoothOut,
      fill: "forwards",
    })
    .finished.then(remove, remove);
}

function reelStageOf(node: Element): HTMLElement | null {
  return node.closest<HTMLElement>(".comma-ig-reel-stage");
}

function findGlance(stage: HTMLElement, match: (glance: HTMLElement) => boolean) {
  for (const el of stage.querySelectorAll<HTMLElement>(".comma-ig-reel-peer")) {
    if (match(el)) return el;
  }
  return undefined;
}

/** A transform that centres a glance (HomeReel.tsx) on `box`'s centre, at `scale`. */
function glancePose(stage: HTMLElement, box: DOMRect, scale: number): string {
  const frame = stage.getBoundingClientRect();
  const dx = box.left + box.width / 2 - (frame.left + frame.width / 2);
  const dy = box.top + box.height / 2 - (frame.top + frame.height / 2);
  return `translate(-50%, -50%) translate(${dx}px, ${dy}px) scale(${scale})`;
}

/**
 * Before a step, or a lift that the next card fills: keeps a copy of the
 * glance at `side` (1: right, -1: left) where it stands, since React takes
 * it away as its card comes to the middle. playDeckCardEnter then moves it
 * along with that card and fades it out as the card fades in over it. After
 * a lift the rest of the row waits with it (FILL_DELAY_MS, home-reel.css
 * `--reel-row-delay`).
 */
export function holdDeckGlance(
  stack: HTMLElement | null,
  side: -1 | 1,
  afterLift: boolean
): void {
  if (!stack || deckMotionReduced()) return;
  const stage = reelStageOf(stack);
  if (!stage) return;
  const glance = findGlance(stage, (el) => el.dataset.offset === String(side));
  if (!glance || typeof glance.animate !== "function") return;
  for (const held of stage.querySelectorAll<HTMLElement>("[data-held-glance]")) {
    held.remove();
  }
  const copy = glance.cloneNode(true) as HTMLElement;
  for (const node of [copy, ...copy.querySelectorAll("[data-testid]")]) {
    node.removeAttribute("data-testid");
  }
  copy.removeAttribute("data-peer-id");
  copy.removeAttribute("data-offset");
  copy.setAttribute("aria-hidden", "true");
  copy.dataset.heldGlance = afterLift ? "fill" : "step";
  copy.inert = true;
  copy.tabIndex = -1;
  copy.style.pointerEvents = "none";
  copy.style.animation = "none";
  copy.style.transition = "none";
  copy.style.opacity = getComputedStyle(glance).opacity;
  glance.after(copy);
  if (afterLift) stage.style.setProperty("--reel-row-delay", `${FILL_DELAY_MS}ms`);
  // Gone by itself if no card ever comes for it (the deck closed first).
  copy.animate([], { duration: HELD_GLANCE_MAX_MS }).finished.then(
    () => letGoOfGlance(stage, copy),
    () => undefined
  );
}

function letGoOfGlance(stage: HTMLElement, copy: HTMLElement): void {
  copy.remove();
  stage.style.removeProperty("--reel-row-delay");
}

/** Moves the held glance along with `card` coming to the middle, fading it out. */
function playHeldGlance(card: HTMLElement, delay: number): void {
  const stage = reelStageOf(card);
  const copy = stage?.querySelector<HTMLElement>("[data-held-glance]");
  if (!stage || !copy) return;
  // The hold that would let it go (jsdom draws no animations to list).
  for (const hold of copy.getAnimations?.() ?? []) hold.cancel();
  const start = copy.getBoundingClientRect();
  const end = card.getBoundingClientRect();
  const remove = () => letGoOfGlance(stage, copy);
  copy.animate([{ opacity: copy.style.opacity }, { opacity: 0 }], {
    delay,
    duration: CARD_IN_MS,
    easing: motionEasing.surfaceSmoothOut,
    fill: "both",
  });
  copy
    .animate(
      [
        { transform: glancePose(stage, start, PEER_SCALE) },
        { transform: glancePose(stage, end, 1) },
      ],
      { delay, duration: STEP_MS, easing: STEP_EASING, fill: "both" }
    )
    .finished.then(remove, remove);
}

/**
 * After a step or an Undo, the card that left the middle (`leftId`) is a side
 * card again: its glance comes from the middle with it, under the copy of the
 * whole card going there, and fades in as that copy fades out
 * (exitKeyframes). `slot` is the middle card's box, read before it moves.
 */
export function playDeckGlanceArrive(
  card: HTMLElement | null,
  leftId: string,
  slot: DOMRect
): void {
  if (!card || deckMotionReduced()) return;
  const stage = reelStageOf(card);
  if (!stage) return;
  const glance = findGlance(stage, (el) => el.dataset.peerId === leftId);
  if (
    !glance ||
    glance.dataset.offset === undefined ||
    typeof glance.animate !== "function"
  ) {
    return;
  }
  glance.animate([{ transform: glancePose(stage, slot, 1) }, {}], {
    duration: STEP_MS,
    easing: STEP_EASING,
  });
  glance.animate([{ opacity: 0 }, { offset: 0.5, opacity: 0 }, {}], {
    duration: STEP_MS,
  });
}

/**
 * Brings the new top card in: from its side place on a step, back down from
 * above for an Undo, else from the first sheet's pose (a step up, a hair
 * small) grown into place. The pose is read from the stack's own variables
 * (home-desk.css).
 */
export function playDeckCardEnter(
  card: HTMLElement | null,
  enter: DeckCardEnter
): void {
  if (!card || deckMotionReduced() || typeof card.animate !== "function") return;
  if (
    enter === "next" ||
    enter === "prev" ||
    enter === "fill-next" ||
    enter === "fill-prev"
  ) {
    // From the side card's place and size to the middle, fading in over its
    // glance (holdDeckGlance) and whole well before it lands, so it covers
    // the copy of the card leaving under it.
    const fromRight = enter === "next" || enter === "fill-next";
    const shift = (fromRight ? 1 : -1) * stepDistance(card);
    const delay = enter === "fill-next" || enter === "fill-prev" ? FILL_DELAY_MS : 0;
    playHeldGlance(card, delay);
    card.animate(
      [
        { transform: `translateX(${shift}px) scale(${PEER_SCALE})` },
        { transform: "none" },
      ],
      { delay, duration: STEP_MS, easing: STEP_EASING, fill: "backwards" }
    );
    card.animate([{ opacity: 0 }, { opacity: 1 }], {
      delay,
      duration: CARD_IN_MS,
      easing: motionEasing.surfaceSmoothOut,
      fill: "backwards",
    });
    return;
  }
  if (enter === "return") {
    // An Undo puts the card back where it was lifted from (exitKeyframes):
    // down from above and back to size. It is whole from its first frame:
    // faded in, the card stepping aside under it showed through its text.
    card.animate(
      [
        { transform: `translateY(-${LIFT_PX}px) scale(${LIFT_SCALE})` },
        { transform: "none" },
      ],
      { duration: STEP_MS, easing: STEP_EASING }
    );
    return;
  }
  const style = getComputedStyle(card);
  const rawStep = Number.parseFloat(style.getPropertyValue("--fp-stack-step"));
  const step = Number.isFinite(rawStep) ? rawStep : 0;
  card.animate(
    [
      { opacity: 0, transform: `translateY(-${step}px) scale(0.95)` },
      { offset: 0.4, opacity: 1 },
      { opacity: 1, transform: "none" },
    ],
    {
      duration: motionDuration.dialogEnter,
      easing: motionEasing.surfaceSmoothOut,
    }
  );
}

/** How long the settled note takes to go: quicker than it came. */
const NOTE_OUT_MS = 150;

/**
 * A ref for the settled note, which comes and goes: when React takes it away,
 * a copy stays where it stood and fades out (it came in with a fade and a
 * rise, home-desk.css), instead of vanishing. The copy stands in the note
 * slot's own holder, since the slot shrinks around nothing once it is empty.
 */
export function useLeavingNote<T extends HTMLElement>(): (node: T | null) => void {
  const shownRef = useRef<T | null>(null);
  return useCallback((node: T | null) => {
    const shown = shownRef.current;
    shownRef.current = node;
    if (node || !shown?.isConnected || typeof shown.animate !== "function") return;
    const holder = shown.parentElement?.offsetParent;
    if (!(holder instanceof HTMLElement)) return;
    const box = shown.getBoundingClientRect();
    const frame = holder.getBoundingClientRect();
    const copy = shown.cloneNode(true) as HTMLElement;
    for (const el of [copy, ...copy.querySelectorAll("[data-testid]")]) {
      el.removeAttribute("data-testid");
    }
    copy.setAttribute("aria-hidden", "true");
    copy.inert = true;
    Object.assign(copy.style, {
      position: "absolute",
      left: `${box.left - frame.left - holder.clientLeft + holder.scrollLeft}px`,
      top: `${box.top - frame.top - holder.clientTop + holder.scrollTop}px`,
      width: `${box.width}px`,
      margin: "0",
      pointerEvents: "none",
      transition: "none",
    });
    holder.append(copy);
    const remove = () => copy.remove();
    copy
      .animate(
        deckMotionReduced()
          ? [{ opacity: 1 }, { opacity: 0 }]
          : [
              { opacity: 1, transform: "none" },
              {
                opacity: 0,
                transform: `translateY(4px) scale(${motionScale.pressed})`,
              },
            ],
        {
          duration: NOTE_OUT_MS,
          easing: motionEasing.surfaceSmoothOut,
          fill: "forwards",
        }
      )
      .finished.then(remove, remove);
  }, []);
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
