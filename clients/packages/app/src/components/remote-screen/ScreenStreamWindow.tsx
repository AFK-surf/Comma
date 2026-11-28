import { useCommaMessages } from "@comma/i18n/react";
import { Cursor1Icon, PanelRightIcon, XIcon } from "@comma/ui/components/icons";
import { registerKeepClearElement } from "@comma/ui/components/keep-clear/keepClear";
import { isReducedMotionEnabled, motionDuration } from "@comma/ui/tokens";
import {
  useLayoutEffect,
  useRef,
  useState,
  type CSSProperties,
  type PointerEvent as ReactPointerEvent,
  type RefObject,
} from "react";
import { createPortal } from "react-dom";
import { useScreenStreamTarget } from "./remoteScreenStream";
import { useScreenStreamShows } from "./useScreenStreamShows";
import { useScreenWatchHint } from "./useScreenWatchHint";
import {
  ScreenStreamAction,
  ScreenStreamFullscreenAction,
  ScreenStreamName,
  ScreenStreamTargetAction,
} from "./ScreenStreamChrome";
import {
  ScreenStreamStage,
  useFullscreen,
  type ScreenStreamSource,
  type ScreenStreamTarget,
} from "./ScreenStreamStage";
import { useScreenQuality } from "./screenQuality";
import {
  frontScreenCard,
  holdScreenDeck,
  placeScreenCard,
  springFrames,
  useScreenDeck,
  type DragRoom,
} from "./screenDeck";
import type { ScreenStreamState } from "./meshScreenStream";

/**
 * A small floating card that shows a computer's screen live: one app's
 * windows, or the whole desktop. The picture fills it; its name sits on the
 * picture (unless `hideName` is true) and its actions show on hover. It drags anywhere and only shows:
 * the computer is controlled from the big screen, which is the side panel
 * (`onExpand`) or this card filling the screen (unless `looks` is true, in
 * which case it only looks).
 *
 * It opens in the top end corner of `containment`, clear of the reading
 * column, right-side panels, and the composer, like the video that keeps
 * playing in a corner. That video keeps clear of it.
 */
export function ScreenStreamWindow({
  appName,
  deviceName,
  source,
  containment,
  deckKey,
  initialTarget,
  looks = false,
  hideName = false,
  onExpand,
  onClose,
}: {
  /** The streamed app's name, when the Agent named one. */
  appName: string | undefined;
  /** Fixed title for the card (e.g. a Task's sandbox screen). */
  deviceName?: string | undefined;
  source: ScreenStreamSource;
  /** This card's identity in the deck of cards (screenDeck.ts). */
  deckKey: string;
  /** The area the card rests in; the whole window when absent. */
  containment?: HTMLElement | null | undefined;
  /** What it shows first: an app's windows, unless asked for the whole display. */
  initialTarget?: ScreenStreamTarget | undefined;
  /** Only looks (a Task's sandbox): no target toggle and never driven even in fullscreen. */
  looks?: boolean | undefined;
  /** Hides the corner name pill over the picture while keeping `aria-label`. */
  hideName?: boolean | undefined;
  /** Opens the screen in the side panel; absent where there is none. */
  onExpand?: (() => void) | undefined;
  onClose(): void;
}) {
  const messages = useCommaMessages();
  const [target, pickTarget] = useScreenStreamTarget(source.key, initialTarget);
  const [wantsControl, setWantsControl] = useState(false);
  // The side panel's 画质: the same stream when it moves between them.
  const [quality] = useScreenQuality();
  const { locked, title, notice, canControl, forget, stage } = useScreenStreamShows({
    target,
    appName,
    deviceName,
    dropControl: () => setWantsControl(false),
  });
  const toggleTarget = () => {
    forget();
    pickTarget();
  };
  const [state, setState] = useState<ScreenStreamState>("connecting");
  // It shows once its first picture plays, or says why none will: a card that
  // is still connecting is not put in front of the person.
  const [ready, setReady] = useState(false);
  const { depth, count, duplicate } = useScreenDeck(deckKey, ready);
  const behind = depth > 0;
  const [dragging, setDragging] = useState(false);
  // The picture's shape, once it has one: the card takes it.
  const [ratio, setRatio] = useState(16 / 10);
  const card = useRef<HTMLElement>(null);
  const [full, toggleFull] = useFullscreen(card, !looks && wantsControl);
  const control = !looks && full && wantsControl;
  const watchHint = useScreenWatchHint({
    control,
    canControl: !looks && canControl,
    notice,
    showing: `${source.key}\n${target}`,
  });
  // The corner it rests in: the containment's top end corner, as the area moves or resizes.
  const [corner, setCorner] = useState({ x: 0, y: 0 });
  useLayoutEffect(() => {
    const element = card.current;
    if (!element) return undefined;
    const rest = () => {
      const area = containment?.getBoundingClientRect() ?? {
        left: 0,
        top: 0,
        right: document.documentElement.clientWidth,
      };
      const inset =
        Number.parseFloat(getComputedStyle(element).getPropertyValue("--spacing-xl")) ||
        16;
      setCorner({
        x: Math.max(area.left + inset, area.right - inset - element.offsetWidth),
        y: area.top + inset,
      });
    };
    rest();
    const observer = new ResizeObserver(rest);
    if (containment) observer.observe(containment);
    observer.observe(document.documentElement);
    observer.observe(element);
    window.addEventListener("resize", rest);
    return () => {
      observer.disconnect();
      window.removeEventListener("resize", rest);
    };
  }, [behind, containment, duplicate]);
  useLayoutEffect(
    () => (card.current && ready ? registerKeepClearElement(card.current) : undefined),
    [behind, duplicate, ready]
  );
  // The deck writes the card's place: its resting corner and where the deck is.
  useLayoutEffect(() => {
    const element = card.current;
    if (!element) return undefined;
    if (!full) return placeScreenCard(deckKey, element, corner);
    // Filling the screen it has no place of its own.
    element.style.translate = "";
    return undefined;
  }, [behind, corner, deckKey, duplicate, full]);

  // Held, the card stays under the pointer where it was taken (screenDeck.ts).
  const drag = (event: ReactPointerEvent<HTMLElement>) => {
    if (
      full ||
      dragging ||
      !event.isPrimary ||
      event.button !== 0 ||
      (event.target as HTMLElement).closest("button")
    )
      return;
    const handle = event.currentTarget;
    const hold = holdScreenDeck(
      deckKey,
      { x: event.clientX, y: event.clientY },
      dragRoom(handle, containment, corner)
    );
    if (!hold) return;
    handle.setPointerCapture(event.pointerId);
    setDragging(true);
    const onMove = (moved: PointerEvent) => {
      if (moved.pointerId === event.pointerId)
        hold.move({ x: moved.clientX, y: moved.clientY });
    };
    const onUp = (ended: PointerEvent) => {
      if (ended.pointerId !== event.pointerId) return;
      handle.removeEventListener("pointermove", onMove);
      handle.removeEventListener("pointerup", onUp);
      handle.removeEventListener("pointercancel", onUp);
      setDragging(false);
      hold.end();
    };
    handle.addEventListener("pointermove", onMove);
    handle.addEventListener("pointerup", onUp);
    handle.addEventListener("pointercancel", onUp);
  };

  // Arrives out of its resting corner on a crisp Apple PiP spring (scale + subtle
  // spatial travel + optical blur materialization) and leaves along the exact
  // inverse path back into its nearest corner as a still of its last frame.
  const containmentRef = useRef(containment);
  containmentRef.current = containment;
  const cancelExit = useRef<(() => void) | undefined>(undefined);
  useLayoutEffect(() => {
    const element = card.current;
    cancelExit.current?.();
    cancelExit.current = undefined;
    if (!element || behind || !ready) return undefined;
    arrive(element, containmentRef.current);
    return () => {
      cancelExit.current = leaveAsStill(element, containmentRef.current);
    };
  }, [behind, duplicate, ready]);

  if (duplicate) return null;
  // Behind the front card: an edge of it alone, which brings it to the front. It holds no stream.
  if (behind) {
    return createPortal(
      <button
        aria-label={title}
        className="comma-remote-screen"
        data-depth={Math.min(depth, 3)}
        data-testid="remote-screen-behind"
        onClick={() => frontScreenCard(deckKey)}
        ref={card as RefObject<HTMLButtonElement>}
        style={{ "--comma-remote-screen-ratio": ratio } as CSSProperties}
        type="button"
      />,
      document.body
    );
  }

  return createPortal(
    <section
      aria-label={title}
      className="comma-remote-screen"
      data-control={control}
      data-dragging={dragging}
      data-full={full}
      data-locked={locked}
      data-pending={!ready}
      data-state={state}
      data-testid={ready ? "remote-screen" : "remote-screen-pending"}
      onPointerDown={drag}
      ref={card}
      style={{ "--comma-remote-screen-ratio": ratio } as CSSProperties}
    >
      <ScreenStreamStage
        {...stage}
        control={control}
        onControlRefused={(why) => {
          setWantsControl(false);
          watchHint.refused(why);
        }}
        onShape={setRatio}
        quality={quality}
        onState={(next) => {
          setState(next);
          if (next !== "connecting") setReady(true);
        }}
        source={source}
        state={state}
        target={target}
        // (not filling the screen, a press on the card moves it)
        watching={!looks && full ? watchHint.watching : undefined}
      />
      {hideName ? null : <ScreenStreamName count={count} title={notice ?? title} />}
      <div className="comma-remote-screen-actions">
        {looks ? null : (
          <ScreenStreamTargetAction onToggle={toggleTarget} target={target} />
        )}
        {full ? (
          looks ? null : (
            <ScreenStreamAction
              attention={watchHint.attention}
              disabled={!wantsControl && !canControl}
              icon={<Cursor1Icon aria-hidden />}
              label={messages.remote_screen_control()}
              onClick={() => {
                if (!wantsControl) watchHint.asked();
                setWantsControl(!wantsControl);
              }}
              pressed={wantsControl}
            />
          )
        ) : onExpand ? (
          <ScreenStreamAction
            icon={<PanelRightIcon aria-hidden />}
            label={messages.remote_screen_expand()}
            onClick={onExpand}
          />
        ) : null}
        <ScreenStreamFullscreenAction full={full} onToggle={toggleFull} />
        {full ? null : (
          <ScreenStreamAction
            icon={<XIcon aria-hidden />}
            label={messages.remote_screen_close()}
            onClick={onClose}
          />
        )}
      </div>
    </section>,
    document.body
  );
}

/** The offsets from its resting corner that keep the card inside its area. */
function dragRoom(
  element: HTMLElement,
  containment: HTMLElement | null | undefined,
  corner: { x: number; y: number }
): DragRoom {
  const inset =
    Number.parseFloat(getComputedStyle(element).getPropertyValue("--spacing-md")) || 8;
  const area = containment?.getBoundingClientRect() ?? {
    left: 0,
    top: 0,
    right: document.documentElement.clientWidth,
    bottom: document.documentElement.clientHeight,
  };
  return {
    minX: area.left + inset - corner.x,
    maxX:
      Math.max(area.left + inset, area.right - inset - element.offsetWidth) - corner.x,
    minY: area.top + inset - corner.y,
    maxY:
      Math.max(area.top + inset, area.bottom - inset - element.offsetHeight) - corner.y,
    width: area.right - area.left,
    height: area.bottom - area.top,
  };
}

// Apple-design fluid PiP transitions:
// - Symmetric spatial path anchored to the card's nearest corner inside its container.
// - Arrival: responsive spring (0.32s, damping 0.94) that emerges smoothly from its
//   corner with a subtle micro-travel and optical blur clearing as it lands.
// - Exit: brisk critically-damped spring (0.22s, damping 1.0) receding back along the
//   inverse path from the card's live presentation state (interruptible mid-flight).
const ARRIVE = springFrames(0.32, 0.94);
const LEAVE = springFrames(0.22, 1);
const SMALL = 0.86;
const TUCK_X = 10;
const TUCK_Y = 8;
const ARRIVE_BLUR = 6;
const LEAVE_BLUR = 4;

const mix = (from: number, to: number, at: number) => from + (to - from) * at;

/**
 * Picks the corner of `containment` the card currently rests nearest so enter
 * and exit always move symmetrically out of / back into that corner.
 */
function anchorCorner(
  element: HTMLElement,
  containment: HTMLElement | null | undefined
): { origin: string; dx: number; dy: number } {
  if (element.dataset.full === "true") {
    return { origin: "center", dx: 0, dy: 0 };
  }
  const area = containment?.getBoundingClientRect() ?? {
    left: 0,
    top: 0,
    right: document.documentElement.clientWidth,
    bottom: document.documentElement.clientHeight,
  };
  const rect = element.getBoundingClientRect();
  if (rect.width <= 0 || rect.height <= 0 || area.right <= area.left) {
    return { origin: "right top", dx: TUCK_X, dy: -TUCK_Y };
  }
  const onLeft = rect.left + rect.width / 2 < (area.left + area.right) / 2;
  const onBottom = rect.top + rect.height / 2 > (area.top + area.bottom) / 2;
  return {
    origin: `${onLeft ? "left" : "right"} ${onBottom ? "bottom" : "top"}`,
    dx: onLeft ? -TUCK_X : TUCK_X,
    dy: onBottom ? TUCK_Y : -TUCK_Y,
  };
}

function livePresentation(root: HTMLElement) {
  const look = getComputedStyle(root);
  const scale = Number.parseFloat(look.scale) || 1;
  const opacity = Number.parseFloat(look.opacity) || 1;
  let tx = 0;
  let ty = 0;
  if (
    look.transform &&
    look.transform !== "none" &&
    typeof DOMMatrixReadOnly === "function"
  ) {
    try {
      const m = new DOMMatrixReadOnly(look.transform);
      tx = m.m41;
      ty = m.m42;
    } catch {
      // ignore unparseable transform
    }
  }
  const blurMatch = look.filter?.match(/blur\(([0-9.]+)px\)/);
  const blur = blurMatch ? Number.parseFloat(blurMatch[1]!) || 0 : 0;
  return { scale, opacity, tx, ty, blur };
}

function arrive(element: HTMLElement, containment: HTMLElement | null | undefined) {
  if (typeof element.animate !== "function") return;
  const anchor = anchorCorner(element, containment);
  element.style.transformOrigin = anchor.origin;
  if (isReducedMotionEnabled()) {
    element.animate([{ opacity: 0 }, { opacity: 1 }], {
      duration: motionDuration.stateChange,
    });
    return;
  }
  element.animate(
    ARRIVE.values.map((at) => {
      const blur = Math.max(0, 1 - at * 1.65) * ARRIVE_BLUR;
      return {
        scale: String(mix(SMALL, 1, at)),
        transform: `translate3d(${mix(anchor.dx, 0, at).toFixed(2)}px, ${mix(anchor.dy, 0, at).toFixed(2)}px, 0)`,
        filter: blur > 0.05 ? `blur(${blur.toFixed(2)}px)` : "blur(0px)",
        // Materializes into full opacity well before settling so content stays crisp.
        opacity: Math.min(1, Math.max(0, at * 2.8)),
      };
    }),
    { duration: ARRIVE.duration, easing: "linear" }
  );
}

/**
 * Draws the card's exit over the page after it has left the document: a copy
 * with the picture's last frame goes back the way the card came. It starts
 * from the card's live presentation state (scale, offset, blur, opacity), so
 * one that leaves while it still arrives turns round without a jump. Returns a
 * cancel for StrictMode's replayed setup, which runs before the queued exit.
 */
function leaveAsStill(root: HTMLElement, containment: HTMLElement | null | undefined) {
  if (typeof root.animate !== "function") return undefined;
  const parent = root.parentNode;
  const frame = root.querySelector("video");
  const from = livePresentation(root);
  const anchor = anchorCorner(root, containment);
  const still = root.cloneNode(true) as HTMLElement;
  still.setAttribute("aria-hidden", "true");
  still.inert = true;
  still.dataset.leaving = "true";
  still.style.transformOrigin = anchor.origin;
  delete still.dataset.testid;
  const copy = still.querySelector("video");
  // (a picture hidden while it says locked stays hidden on the way out)
  if (
    copy &&
    frame &&
    root.dataset.locked !== "true" &&
    frame.videoWidth > 0 &&
    frame.videoHeight > 0
  ) {
    const density = Math.min(
      1,
      (root.clientWidth * devicePixelRatio) / frame.videoWidth,
      (root.clientHeight * devicePixelRatio) / frame.videoHeight
    );
    const canvas = document.createElement("canvas");
    canvas.width = Math.round(frame.videoWidth * density);
    canvas.height = Math.round(frame.videoHeight * density);
    canvas.getContext("2d")?.drawImage(frame, 0, 0, canvas.width, canvas.height);
    copy.replaceWith(canvas);
  }
  let cancelled = false;
  queueMicrotask(() => {
    if (cancelled || !parent) return;
    parent.appendChild(still);
    const exit = isReducedMotionEnabled()
      ? still.animate([{ opacity: from.opacity }, { opacity: 0 }], {
          duration: motionDuration.stateChange,
          fill: "forwards",
        })
      : still.animate(
          LEAVE.values.map((at) => {
            const blur = mix(from.blur, LEAVE_BLUR, Math.min(1, at * 1.25));
            return {
              scale: String(mix(from.scale, SMALL, at)),
              transform: `translate3d(${mix(from.tx, anchor.dx, at).toFixed(2)}px, ${mix(from.ty, anchor.dy, at).toFixed(2)}px, 0)`,
              filter: `blur(${blur.toFixed(2)}px)`,
              opacity: mix(from.opacity, 0, Math.min(1, at * 1.12)),
            };
          }),
          { duration: LEAVE.duration, easing: "linear", fill: "forwards" }
        );
    void exit.finished.then(() => still.remove()).catch(() => still.remove());
  });
  return () => {
    cancelled = true;
  };
}
