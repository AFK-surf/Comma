import { useEffect, useLayoutEffect, useRef, useState } from "react";
import { uiClock, type CancelUiTimer } from "../../clock";
import { PauseIcon } from "../icons";
import { LOADING_TURN_MS, PLAY_LOADING_MS, playLoadingPath } from "./playLoadingGlyph";
import { usePrefersReducedMotion } from "./usePrefersReducedMotion";

const useBrowserLayoutEffect =
  typeof window === "undefined" ? useEffect : useLayoutEffect;

/**
 * Play while it is not `loading`, the turning ring while it is, one opening
 * into the other. `covered`: Pause stands in its place, so the glyph holds as
 * it was while it fades, and is at once what it should be when it comes back.
 * The ring's turn is told by the page's clock, so one that takes another's
 * place goes on where that was. At rest nothing runs here: the browser turns
 * the ring by itself.
 */
const PlayLoadingIcon = ({
  covered,
  loading,
}: {
  covered: boolean;
  loading: boolean;
}) => {
  const reducedMotion = usePrefersReducedMotion();
  const svgRef = useRef<SVGSVGElement | null>(null);
  const pathRef = useRef<SVGPathElement | null>(null);
  const openRef = useRef(loading ? 1 : 0);
  const coveredRef = useRef(covered);
  // Drawn from here on by the effect, never again by React.
  const [firstPath] = useState(() => playLoadingPath(openRef.current, 0));

  useBrowserLayoutEffect(() => {
    const svg = svgRef.current;
    const path = pathRef.current;
    if (!svg || !path) return undefined;
    if (covered) {
      coveredRef.current = true;
      if (openRef.current > 0) {
        const turn = uiClock.monotonic() / LOADING_TURN_MS;
        path.setAttribute("d", playLoadingPath(openRef.current, turn));
      }
      return undefined;
    }
    const target = loading ? 1 : 0;
    if (coveredRef.current) openRef.current = target;
    coveredRef.current = false;
    let frame: CancelUiTimer | undefined;
    const rest = (time: number) => {
      openRef.current = target;
      path.setAttribute("d", playLoadingPath(target, 0));
      if (!loading || reducedMotion) return;
      svg.style.animationDelay = `${-(time % LOADING_TURN_MS)}ms`;
      svg.classList.add("animate-spin");
    };
    if (reducedMotion || openRef.current === target) {
      rest(uiClock.monotonic());
    } else {
      const from = openRef.current;
      const since = uiClock.monotonic();
      const draw = (time: number) => {
        // (a frame's time may be a little before the moment it was asked for)
        const moved = Math.max(0, time - since) / PLAY_LOADING_MS;
        const open = loading ? Math.min(1, from + moved) : Math.max(0, from - moved);
        if (open === target) {
          rest(time);
          return;
        }
        openRef.current = open;
        path.setAttribute("d", playLoadingPath(open, time / LOADING_TURN_MS));
        frame = uiClock.frame(draw, svg.ownerDocument.defaultView);
      };
      // At once: a ring that no longer turns by itself must not show a frame unturned.
      draw(since);
    }
    return () => {
      frame?.();
      svg.classList.remove("animate-spin");
    };
  }, [covered, loading, reducedMotion]);

  return (
    <svg
      aria-hidden="true"
      className="size-2xl"
      data-loading={loading ? "true" : undefined}
      fill="currentColor"
      ref={svgRef}
      viewBox="0 0 24 24"
    >
      <path d={firstPath} ref={pathRef} />
    </svg>
  );
};

/** How long playback may wait for its data before its button says so. */
const WAIT_SHOWN_AFTER_MS = 150;

type PlayPauseState = "play" | "pause" | "loading";

/**
 * The glyph of a player's Play button. A wait too short to see is not shown:
 * until then the glyph stays as it was. `pending`: there is nothing to play yet.
 */
export const PlayPauseIcon = ({
  isPlaying,
  isWaiting,
  pending,
}: {
  isPlaying: boolean;
  isWaiting: boolean;
  pending: boolean;
}) => {
  const state: PlayPauseState =
    pending || isWaiting ? "loading" : isPlaying ? "pause" : "play";
  const [shown, setShown] = useState(state);
  useBrowserLayoutEffect(() => {
    if (state === "loading" && !pending) {
      return uiClock.after(WAIT_SHOWN_AFTER_MS, () => setShown(state));
    }
    setShown(state);
    return undefined;
  }, [pending, state]);
  const glyph = state === "loading" ? shown : state;
  return (
    <span
      aria-hidden="true"
      className="t-icon-swap size-2xl"
      data-state={glyph === "pause" ? "b" : "a"}
    >
      <span className="t-icon inline-flex size-2xl" data-icon="a">
        <PlayLoadingIcon covered={glyph === "pause"} loading={glyph === "loading"} />
      </span>
      <span className="t-icon inline-flex size-2xl" data-icon="b">
        <PauseIcon className="size-2xl" />
      </span>
    </span>
  );
};
