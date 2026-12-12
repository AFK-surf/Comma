import { useCommaLocale } from "@comma/i18n/react";
import { uiClock } from "@comma/ui/clock";
import {
  ChevronLeftSmallIcon,
  ChevronRightSmallIcon,
  XIcon,
} from "@comma/ui/components/icons";
import { NativeSurfaceSuppressor } from "@comma/ui/components/native-surface/NativeSurfaceSuppressor";
import { isEditableTarget } from "@comma/ui/components/settings-shortcut";
import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
  type CSSProperties,
  type ReactNode,
  type WheelEvent as ReactWheelEvent,
} from "react";
import {
  Button as AriaButton,
  Dialog as RacDialog,
  Modal,
  ModalOverlay,
} from "react-aria-components";

/** One thing the card on screen can be done with, on its key (the card shows its own buttons). */
export type HomeReelAction = {
  id: string;
  label: string;
  icon: ReactNode;
  /** The key that runs it while the reel is open: a letter, or "Enter". */
  shortcut: string;
  primary?: boolean | undefined;
  disabled?: boolean | undefined;
  onPress: () => void;
};

/**
 * The queue the reel frames (the decisions deck): it draws its own card and
 * keeps its own place; the reel counts it, steps it and lends it its rail.
 */
export type HomeReelStage = {
  node: ReactNode;
  current: number;
  total: number;
  /** Every card of the queue as a glance, in order: the ones beside the card on screen show. */
  peers: readonly HomeReelPeer[];
  actions: readonly HomeReelAction[];
  onStep: (by: -1 | 1) => void;
  /** Names the up/down buttons and the count (`<id>-prev`, `<id>-next`, `<id>-counter`). */
  navTestId?: string | undefined;
  /** The count read aloud ("2 of 5"). */
  positionLabel?: string | undefined;
};

/** A card of the queue seen from the side: where it comes from, what it is about, and its reading. */
export type HomeReelPeer = {
  id: string;
  glyph: ReactNode;
  source: string;
  title: string;
  summary?: string | undefined;
  /**
   * The card's own top, drawn as the card draws it (the deck's), for a
   * glance that reads exactly like the card it turns into; else the glance
   * is drawn from the fields above.
   */
  card?: ReactNode;
};

/** How many cards on each side are drawn (the second only to slide in from off screen). */
const PEER_REACH = 2;

/** Where the reel was opened from, in the window: its first card grows out of it. */
export type HomeReelOrigin = { x: number; y: number };

export function reelOriginOf(element: Element): HomeReelOrigin {
  const box = element.getBoundingClientRect();
  return { x: box.left + box.width / 2, y: box.top + box.height / 2 };
}

// The opening is CSS (home-reel.css) and ends on its own event; this only tidies
// up after a page that plays none.
const OPENING_FALLBACK_MS = 5000;

// Less than this left to scroll is rounding, not words still to read.
const SCROLL_SLACK = 4;

/** Whether something between the target and the stage still scrolls the way the wheel turns. */
function canScrollWithin(target: EventTarget, stage: Element, deltaY: number): boolean {
  for (
    let node = target instanceof Element ? target : null;
    node && node !== stage;
    node = node.parentElement
  ) {
    if (node.scrollHeight <= node.clientHeight + SCROLL_SLACK) continue;
    const overflow = getComputedStyle(node).overflowY;
    if (overflow !== "auto" && overflow !== "scroll") continue;
    if (
      deltaY > 0
        ? node.scrollTop + node.clientHeight < node.scrollHeight - SCROLL_SLACK
        : node.scrollTop > SCROLL_SLACK
    )
      return true;
  }
  return false;
}

/**
 * The decisions read one at a time, the way Stories shows one: the page drops
 * behind the dark, one card stands in the middle, and the cards before and
 * after it wait at its sides, grey and a little smaller, cut by the window's
 * edge. ← → (or ↑ ↓), the arrows beside the card, a click on a side card or a
 * flick of the wheel moves the row along by one.
 */
export function HomeReel({
  children,
  label,
  onClose,
  open,
  origin,
  stage,
  testId,
  tools,
}: {
  /** Drawn inside the window (a context menu of its cards). */
  children?: ReactNode;
  label: string;
  onClose: () => void;
  open: boolean;
  origin?: HomeReelOrigin | undefined;
  stage: HomeReelStage;
  testId?: string | undefined;
  /** The queue's own controls (a refresh), at the window's corner beside the close. */
  tools?: ReactNode;
}) {
  const isZh = useCommaLocale().toLowerCase().startsWith("zh");
  const { current: position, total, actions, onStep } = stage;
  // The first card of an opening grows out of where it was opened from. Set
  // before the first paint, so the card is never drawn in place first.
  const [opening, setOpening] = useState(false);
  useLayoutEffect(() => {
    if (!open) return undefined;
    setOpening(true);
    return uiClock.after(OPENING_FALLBACK_MS, () => setOpening(false));
  }, [open]);
  const originStyle =
    origin && typeof window !== "undefined"
      ? ({
          "--reel-from-x": `${origin.x - window.innerWidth / 2}px`,
          "--reel-from-y": `${origin.y - window.innerHeight / 2}px`,
        } as CSSProperties)
      : undefined;
  // The opening ends with its last part: the side cards' fade where there are
  // any, else the card's own. Ended any sooner, the side cards would jump to
  // their full look mid-fade.
  const besides = stage.peers.some(
    (_, at) => at !== position && Math.abs(at - position) <= PEER_REACH
  );

  // The keys act on what is on screen as it is drawn now.
  const actionsRef = useRef(actions);
  const stepRef = useRef(onStep);
  useEffect(() => {
    actionsRef.current = actions;
    stepRef.current = onStep;
  });

  useEffect(() => {
    if (!open) return undefined;
    const act = (event: KeyboardEvent) => {
      if (event.metaKey || event.ctrlKey || event.altKey) return;
      if (event.defaultPrevented || isEditableTarget(event.target)) return;
      if (event.key === "ArrowRight" || event.key === "ArrowDown") stepRef.current(1);
      else if (event.key === "ArrowLeft" || event.key === "ArrowUp")
        stepRef.current(-1);
      else {
        const key = event.key.length === 1 ? event.key.toLowerCase() : event.key;
        const action = actionsRef.current.find(
          (candidate) =>
            !candidate.disabled &&
            (candidate.shortcut.length === 1
              ? candidate.shortcut.toLowerCase()
              : candidate.shortcut) === key
        );
        if (!action) return;
        action.onPress();
      }
      event.preventDefault();
    };
    window.addEventListener("keydown", act);
    return () => window.removeEventListener("keydown", act);
  }, [open]);

  // A flick steps one card; a card that scrolls its own words keeps the wheel
  // until it reaches its end.
  const wheelAtRef = useRef(0);
  const handleWheel = useCallback((event: ReactWheelEvent<HTMLDivElement>) => {
    // A sideways swipe moves the row; a vertical one only once the card's
    // own words have no more to scroll.
    const sideways = Math.abs(event.deltaX) > Math.abs(event.deltaY);
    const delta = sideways ? event.deltaX : event.deltaY;
    if (Math.abs(delta) < 24) return;
    if (!sideways && canScrollWithin(event.target, event.currentTarget, delta)) return;
    const now = uiClock.now();
    if (now - wheelAtRef.current < 600) return;
    wheelAtRef.current = now;
    stepRef.current(delta > 0 ? 1 : -1);
  }, []);

  return (
    <ModalOverlay
      className="comma-ig-reel-overlay comma-native-surface-overlay"
      isDismissable
      isOpen={open}
      onOpenChange={(next) => {
        if (!next) onClose();
      }}
    >
      <Modal className="comma-ig-reel-modal comma-native-surface-modal">
        <NativeSurfaceSuppressor />
        <RacDialog
          aria-label={label}
          // The deck sheet's class carries the card surface tokens; home-reel.css clears its sheet chrome.
          className="comma-fp-deck-sheet comma-ig-reel"
          data-testid={testId}
        >
          {/* React Aria's keyboard modality draws its ring: a pointer-opened reel shows none. */}
          <AriaButton
            aria-label={isZh ? "关闭" : "Close"}
            className="comma-ig-reel-close"
            onPress={onClose}
          >
            <XIcon />
          </AriaButton>
          {tools ? <div className="comma-ig-reel-tools">{tools}</div> : null}
          <div
            className="comma-ig-reel-stage"
            data-opening={opening ? "true" : undefined}
            onWheelCapture={handleWheel}
            style={originStyle}
          >
            {/* The cards beside the one on screen, grey and set back. */}
            {stage.peers.map((peer, at) => {
              const offset = at - position;
              if (offset === 0 || Math.abs(offset) > PEER_REACH) return null;
              return (
                <button
                  aria-label={peer.title}
                  className="comma-ig-reel-peer"
                  data-near={Math.abs(offset) === 1 ? "true" : undefined}
                  // homeDeckMotion.ts finds a glance by its card and place.
                  data-card={peer.card ? "true" : undefined}
                  data-offset={offset}
                  data-peer-id={peer.id}
                  key={peer.id}
                  onAnimationEnd={(event) => {
                    if (event.target === event.currentTarget) setOpening(false);
                  }}
                  onClick={() => onStep(offset > 0 ? 1 : -1)}
                  style={{ "--reel-offset": offset } as CSSProperties}
                  tabIndex={-1}
                  type="button"
                >
                  {peer.card ? (
                    <span className="comma-ig-reel-card comma-ig-reel-peer-card">
                      {peer.card}
                    </span>
                  ) : (
                    <>
                      <span className="comma-ig-reel-peer-source">
                        <span aria-hidden className="comma-ig-reel-peer-glyph">
                          {peer.glyph}
                        </span>
                        {peer.source}
                      </span>
                      <span className="comma-ig-reel-peer-title">{peer.title}</span>
                      {peer.summary ? (
                        <span className="comma-ig-reel-peer-summary">
                          {peer.summary}
                        </span>
                      ) : null}
                    </>
                  )}
                </button>
              );
            })}
            {/* The card, its bars and its arrows open as one. */}
            <div
              className="comma-ig-reel-column"
              onAnimationEnd={(event) => {
                if (event.target === event.currentTarget && !besides) setOpening(false);
              }}
            >
              {/* One card has no place in a row to show: no bars then. */}
              {total > 1 ? (
                <div aria-hidden className="comma-ig-reel-progress">
                  {Array.from({ length: total }, (_, at) => (
                    <span
                      data-state={
                        at === position ? "current" : at < position ? "seen" : undefined
                      }
                      key={at}
                    />
                  ))}
                </div>
              ) : null}
              <div className="comma-ig-reel-frame">
                <div className="comma-ig-reel-card comma-ig-reel-deck">
                  {stage.node}
                </div>
                {total > 1 ? (
                  <>
                    {/* In the gaps beside the card. At an end the arrow stays
                        focusable (aria-disabled), so focus never drops out. */}
                    <button
                      aria-disabled={position <= 0 ? true : undefined}
                      aria-label={isZh ? "上一条" : "Previous"}
                      className="comma-ig-reel-arrow"
                      data-side="before"
                      data-testid={
                        stage.navTestId ? `${stage.navTestId}-prev` : undefined
                      }
                      onClick={() => onStep(-1)}
                      type="button"
                    >
                      <ChevronLeftSmallIcon />
                    </button>
                    <button
                      aria-disabled={position >= total - 1 ? true : undefined}
                      aria-label={isZh ? "下一条" : "Next"}
                      className="comma-ig-reel-arrow"
                      data-side="after"
                      data-testid={
                        stage.navTestId ? `${stage.navTestId}-next` : undefined
                      }
                      onClick={() => onStep(1)}
                      type="button"
                    >
                      <ChevronRightSmallIcon />
                    </button>
                  </>
                ) : null}
              </div>
            </div>
          </div>
          {total > 0 ? (
            // The bars show where the card sits; this says it in words.
            <output
              aria-label={stage.positionLabel}
              aria-live="polite"
              className="sr-only"
              data-testid={stage.navTestId ? `${stage.navTestId}-counter` : undefined}
            >
              {position + 1} / {total}
            </output>
          ) : null}
          {children}
        </RacDialog>
      </Modal>
    </ModalOverlay>
  );
}
