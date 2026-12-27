/**
 * The flight of a chat picture onto its Task's whiteboard.
 *
 * One flight at a time, in three beats:
 * 1. lift: the picture leaves the chat where it was clicked. Its box is read
 *    before anything else changes, so the chat reflowing under an opening
 *    sidebar never moves it;
 * 2. travel: once the board's panel can say where the card goes, the picture
 *    heads there. The end is read again on every frame, so a sidebar still
 *    sliding in, a resize, or a card that shows up late only bends the path;
 * 3. landing: the flight holds until the canvas can draw the very same pixels,
 *    then both swap in one frame.
 *
 * An open sidebar and a closed one take the same path: a closed one only makes
 * the panel answer a few frames later.
 *
 * Every pose is a function of the UI clock's time, and no frame is asked for
 * unless a flight is in the air.
 */

import { uiClock, type CancelUiTimer } from "@comma/ui/clock";
import { isReducedMotionEnabled } from "@comma/ui/tokens";
import { criticallyDampedProgress } from "./engine/camera";
import type { WhiteboardNodeKind } from "./engine/schema";

/** The picture comes off the page for this long before it may travel. */
export const FLY_LIFT_MS = 65;
export const FLY_TRAVEL_MS = 375;
/** How long a lifted picture waits for a panel that can receive it. */
export const FLY_PANEL_WAIT_MS = 600;
/** How long an arrived picture stands in for a card still being pinned or decoded. */
export const FLY_CARD_WAIT_MS = 3_000;
export const FLY_FADE_MS = 120;
/** A predicted end that turns out different is corrected over this long. */
const FLY_RETARGET_MS = 180;
const FLY_LIFT_SCALE = 0.03;
const FLY_ARC_RATIO = 0.05;
const FLY_ARC_MAX_PX = 28;
/** Below this window width the board covers the chat: there is no side to fly to. */
const FLY_MIN_WINDOW_W = 640;
/** Longest side of the picture's snapshot, in pixels. */
const FLY_SNAPSHOT_MAX_PX = 1_280;
/** How far above a picture its rounded frame may sit. */
const FRAME_SEARCH_DEPTH = 4;

export interface FlyRect {
  x: number;
  y: number;
  w: number;
  h: number;
}

/** The shown part of a picture, as fractions of the whole. */
export interface FlyCrop {
  u0: number;
  v0: number;
  u1: number;
  v1: number;
}

/**
 * How a picture is drawn: the box of the whole picture in viewport pixels, and
 * the part of it that shows. Chat's `object-fit: cover` and a board card's crop
 * are the same thing here, so the way between them never stretches the picture.
 */
export interface FlyPose {
  box: FlyRect;
  crop: FlyCrop;
  radius: number;
}

export interface FlySource {
  pose: FlyPose;
  /** Pixel size of the picture itself. */
  naturalW: number;
  naturalH: number;
  kind: WhiteboardNodeKind;
  /** What the chat showed at the click. It outlives the chat's own blob URL. */
  snapshot: HTMLCanvasElement;
}

/** Where a flight ends, as the board's panel sees it now. */
export interface FlyTarget {
  pose: FlyPose;
  /** False while the card does not exist yet and `pose` predicts it. */
  placed: boolean;
  /** The canvas can draw the card at rest, in `pose`, this frame. */
  ready: boolean;
}

/** What a mounted board panel offers flights. */
export interface FlyLanding {
  /** Null while the panel cannot be seen, or when the card is gone. */
  resolve: (flight: WhiteboardFlight) => FlyTarget | null;
  /** Draws the canvas now, with the card on it. */
  reveal: () => void;
}

export interface WhiteboardFlight {
  readonly id: number;
  readonly boardKey: string;
  /** What is flying: a second click on it joins the flight in the air. */
  readonly mediaKey: string;
  readonly source: FlySource;
  /** The board card it lands on, once the panel has placed or found it. */
  readonly nodeId: string | null;
}

/** The elements the portal lends the flight. */
export interface FlyElements {
  root: HTMLElement;
  shadow: HTMLElement;
  picture: HTMLElement;
}

interface FlightClock {
  /** The first frame, not the click: a slow commit must not eat the lift. */
  startedAt: number | null;
  launchedAt: number | null;
  arrivedAt: number | null;
  fadingAt: number | null;
  lastTarget: FlyTarget | null;
  retarget: { from: FlyPose; at: number } | null;
}

export function whiteboardBoardKey(groupId: string, boardId: string): string {
  return `${groupId}::${boardId}`;
}

// ---------------------------------------------------------------------------
// Geometry
// ---------------------------------------------------------------------------

const pct = (fraction: number) => `${(Math.max(0, fraction) * 100).toFixed(3)}%`;
const lerp = (a: number, b: number, p: number) => a + (b - a) * p;

export function mixPose(a: FlyPose, b: FlyPose, p: number): FlyPose {
  return {
    box: {
      x: lerp(a.box.x, b.box.x, p),
      y: lerp(a.box.y, b.box.y, p),
      w: lerp(a.box.w, b.box.w, p),
      h: lerp(a.box.h, b.box.h, p),
    },
    crop: {
      u0: lerp(a.crop.u0, b.crop.u0, p),
      v0: lerp(a.crop.v0, b.crop.v0, p),
      u1: lerp(a.crop.u1, b.crop.u1, p),
      v1: lerp(a.crop.v1, b.crop.v1, p),
    },
    radius: lerp(a.radius, b.radius, p),
  };
}

/** The visible frame of a pose: its box less what the crop hides. */
export function visibleFrame({ box, crop }: FlyPose): FlyRect {
  return {
    x: box.x + crop.u0 * box.w,
    y: box.y + crop.v0 * box.h,
    w: (crop.u1 - crop.u0) * box.w,
    h: (crop.v1 - crop.v0) * box.h,
  };
}

/** The pose of a picture whose `crop` exactly fills `frame` (a board card). */
export function poseOfCrop(frame: FlyRect, crop: FlyCrop, radius = 0): FlyPose {
  const w = frame.w / Math.max(1e-3, crop.u1 - crop.u0);
  const h = frame.h / Math.max(1e-3, crop.v1 - crop.v0);
  return {
    box: { x: frame.x - crop.u0 * w, y: frame.y - crop.v0 * h, w, h },
    crop: { ...crop },
    radius,
  };
}

/** The pose of a picture `frame` shows by `object-fit: cover` (or `contain`). */
export function poseOfFit(
  frame: FlyRect,
  naturalW: number,
  naturalH: number,
  fit: "cover" | "contain",
  radius = 0
): FlyPose {
  const sx = frame.w / naturalW;
  const sy = frame.h / naturalH;
  const scale = fit === "cover" ? Math.max(sx, sy) : Math.min(sx, sy);
  const w = naturalW * scale;
  const h = naturalH * scale;
  const hiddenU = Math.max(0, (w - frame.w) / 2 / w);
  const hiddenV = Math.max(0, (h - frame.h) / 2 / h);
  return {
    box: { x: frame.x + (frame.w - w) / 2, y: frame.y + (frame.h - h) / 2, w, h },
    crop: { u0: hiddenU, v0: hiddenV, u1: 1 - hiddenU, v1: 1 - hiddenV },
    radius,
  };
}

// ---------------------------------------------------------------------------
// Reading the source
// ---------------------------------------------------------------------------

type FlyMedia = HTMLImageElement | HTMLVideoElement;

/**
 * The picture a click or a context menu in the chat is about: the event's own
 * picture, else the largest one shown in the figure or full-window viewer that
 * holds the pressed control. Null for a press that is about no picture.
 */
export function pressedMedia(target: EventTarget | null): FlyMedia | null {
  if (!(target instanceof Element)) return null;
  if (target instanceof HTMLImageElement || target instanceof HTMLVideoElement) {
    return target;
  }
  const owner = target.closest('figure, [role="dialog"]');
  if (!owner) return null;
  // The nearest holder first: in an unfolded group, the control's own card.
  for (
    let holder: Element | null = target;
    holder;
    holder = holder === owner ? null : holder.parentElement
  ) {
    let best: FlyMedia | null = null;
    let bestArea = 0;
    for (const media of holder.querySelectorAll<FlyMedia>("img, video")) {
      if (media.closest('[aria-hidden="true"], [inert]')) continue;
      const rect = media.getBoundingClientRect();
      const area = rect.width * rect.height;
      if (area > bestArea) {
        best = media;
        bestArea = area;
      }
    }
    if (best) return best;
  }
  return null;
}

function frameRadius(media: Element, rect: DOMRect): number {
  let element: Element | null = media;
  for (let depth = 0; element && depth <= FRAME_SEARCH_DEPTH; depth += 1) {
    const box = element.getBoundingClientRect();
    // Only a box drawn around the picture rounds its corners.
    if (
      Math.abs(box.width - rect.width) > 4 ||
      Math.abs(box.height - rect.height) > 4
    ) {
      return 0;
    }
    const radius = Number.parseFloat(getComputedStyle(element).borderTopLeftRadius);
    if (radius > 0) return Math.min(radius, rect.width / 2, rect.height / 2);
    element = element.parentElement;
  }
  return 0;
}

/** Reads what `media` shows and where. Null when there is nothing to fly. */
export function captureFlySource(media: FlyMedia | null): FlySource | null {
  if (!media?.isConnected) return null;
  const rect = media.getBoundingClientRect();
  if (rect.width <= 0 || rect.height <= 0) return null;
  const isVideo = media instanceof HTMLVideoElement;
  const naturalW = isVideo ? media.videoWidth : media.naturalWidth;
  const naturalH = isVideo ? media.videoHeight : media.naturalHeight;
  if (naturalW <= 0 || naturalH <= 0) return null;

  // A copy, not another <img> of the same URL: the chat may revoke a blob URL
  // or drop the element while the picture flies, and a video has no URL of its
  // current frame. It is already decoded, so it also shows on the first frame.
  const snapshot = document.createElement("canvas");
  const scale = Math.min(1, FLY_SNAPSHOT_MAX_PX / Math.max(naturalW, naturalH));
  snapshot.width = Math.max(1, Math.round(naturalW * scale));
  snapshot.height = Math.max(1, Math.round(naturalH * scale));
  const ctx = snapshot.getContext("2d");
  if (!ctx) return null;
  try {
    ctx.drawImage(media, 0, 0, snapshot.width, snapshot.height);
  } catch {
    // A picture that failed to decode has nothing to show.
    return null;
  }

  return {
    pose: poseOfFit(
      { x: rect.left, y: rect.top, w: rect.width, h: rect.height },
      naturalW,
      naturalH,
      getComputedStyle(media).objectFit === "contain" ? "contain" : "cover",
      frameRadius(media, rect)
    ),
    naturalW,
    naturalH,
    kind: isVideo ? "video" : "image",
    snapshot,
  };
}

// ---------------------------------------------------------------------------
// The flight
// ---------------------------------------------------------------------------

export class WhiteboardFlyController {
  private flight: WhiteboardFlight | null = null;
  private clock: FlightClock | null = null;
  private elements: FlyElements | null = null;
  private cancelFrame: CancelUiTimer | null = null;
  private nextId = 0;
  private portals = 0;
  private readonly landings = new Map<string, FlyLanding>();
  private readonly listeners = new Set<() => void>();

  readonly subscribe = (listener: () => void): (() => void) => {
    this.listeners.add(listener);
    return () => {
      this.listeners.delete(listener);
    };
  };

  readonly getFlight = (): WhiteboardFlight | null => this.flight;

  /** A flight needs somewhere to show: none starts without a mounted portal. */
  registerPortal(): () => void {
    this.portals += 1;
    return () => {
      this.portals -= 1;
    };
  }

  /** The card the canvas must leave out: its flight is still in the air. */
  hiddenNodeId(boardKey: string): string | null {
    return this.flight?.boardKey === boardKey && this.clock?.fadingAt === null
      ? this.flight.nodeId
      : null;
  }

  /**
   * Starts a flight, before the caller opens the sidebar or changes any state.
   * Returns its id for the board to claim, or undefined where there is nothing
   * to fly (Reduce Motion, a narrow window, no picture): the board then opens
   * and focuses the card as it does on its own.
   */
  begin(request: {
    boardKey: string;
    mediaKey: string;
    media: FlyMedia | null;
  }): number | undefined {
    if (
      this.portals === 0 ||
      isReducedMotionEnabled() ||
      window.innerWidth < FLY_MIN_WINDOW_W
    ) {
      this.end();
      return undefined;
    }
    const current = this.flight;
    if (
      current &&
      this.clock?.fadingAt === null &&
      current.boardKey === request.boardKey &&
      current.mediaKey === request.mediaKey
    ) {
      return current.id;
    }
    const source = captureFlySource(request.media);
    if (!source) {
      this.end();
      return undefined;
    }
    this.clear();
    this.nextId += 1;
    this.flight = {
      id: this.nextId,
      boardKey: request.boardKey,
      mediaKey: request.mediaKey,
      source,
      nodeId: null,
    };
    this.clock = {
      startedAt: null,
      launchedAt: null,
      arrivedAt: null,
      fadingAt: null,
      lastTarget: null,
      retarget: null,
    };
    this.emit();
    return this.nextId;
  }

  /** The board placed or found the card of flight `id`. */
  claim(id: number | undefined, nodeId: string): void {
    if (!this.flight || this.flight.id !== id || this.flight.nodeId === nodeId) return;
    this.flight = { ...this.flight, nodeId };
    this.emit();
  }

  /** Ends flight `id` where it is: its card is not coming. */
  cancel(id: number | undefined): void {
    if (this.flight && this.flight.id === id) this.end();
  }

  cancelBoard(boardKey: string): void {
    if (this.flight?.boardKey === boardKey) this.end();
  }

  /**
   * Offers `landing` to flights of `boardKey`. A panel that goes away ends its
   * flight on the next frame, so a remount within one commit does not.
   */
  registerLanding(boardKey: string, landing: FlyLanding): () => void {
    this.landings.set(boardKey, landing);
    return () => {
      if (this.landings.get(boardKey) === landing) this.landings.delete(boardKey);
    };
  }

  /** The portal's elements for flight `id`; draws it before they are painted. */
  attach(id: number, elements: FlyElements): () => void {
    if (this.flight?.id !== id) return () => {};
    this.elements = elements;
    const { pose } = this.flight.source;
    const frame = visibleFrame(pose);
    elements.picture.style.width = `${pose.box.w}px`;
    elements.picture.style.height = `${pose.box.h}px`;
    elements.shadow.style.width = `${frame.w}px`;
    elements.shadow.style.height = `${frame.h}px`;
    this.draw(pose, 0, 1);
    this.requestFrame();
    // As with a landing, an unmount ends the flight on the next frame.
    return () => {
      if (this.elements === elements) this.elements = null;
    };
  }

  private requestFrame(): void {
    this.cancelFrame ??= uiClock.frame(() => {
      this.cancelFrame = null;
      if (this.elements) this.step(uiClock.now());
      else this.end();
      if (this.flight) this.requestFrame();
    });
  }

  private step(now: number): void {
    const { flight, clock } = this;
    if (!flight || !clock) return;
    clock.startedAt ??= now;
    const age = now - clock.startedAt;
    const target = this.landings.get(flight.boardKey)?.resolve(flight) ?? null;

    if (!target) {
      // The panel was there and is not: closed, switched, or its card deleted.
      if (clock.lastTarget) {
        this.end();
        return;
      }
      if (age >= FLY_PANEL_WAIT_MS) clock.fadingAt ??= now;
    }
    if (target) this.follow(clock, target, now);
    if (target && age >= FLY_LIFT_MS) clock.launchedAt ??= now;

    const travel =
      clock.launchedAt === null
        ? 0
        : criticallyDampedProgress(now - clock.launchedAt, FLY_TRAVEL_MS);
    const pose =
      target && travel > 0
        ? mixPose(flight.source.pose, this.endPose(clock, target, now), travel)
        : flight.source.pose;

    if (target && travel >= 1) {
      clock.arrivedAt ??= now;
      if (clock.fadingAt === null) {
        if (target.ready && !clock.retarget) {
          this.land();
          return;
        }
        if (now - clock.arrivedAt >= FLY_CARD_WAIT_MS) {
          clock.fadingAt = now;
          this.landings.get(flight.boardKey)?.reveal();
        }
      }
    }

    const fade =
      clock.fadingAt === null
        ? 1
        : 1 - Math.min(1, (now - clock.fadingAt) / FLY_FADE_MS);
    if (fade <= 0) {
      this.end();
      return;
    }
    const lift = Math.min(1, age / FLY_LIFT_MS);
    this.draw(this.airborne(pose, flight, target, travel), lift * (1 - travel), fade);
  }

  /** Keeps the path unbroken when the predicted end gives way to the card's own. */
  private follow(clock: FlightClock, target: FlyTarget, now: number): void {
    const last = clock.lastTarget;
    if (last && !last.placed && target.placed && clock.launchedAt !== null) {
      clock.retarget = { from: last.pose, at: now };
    }
    clock.lastTarget = target;
  }

  private endPose(clock: FlightClock, target: FlyTarget, now: number): FlyPose {
    if (!clock.retarget) return target.pose;
    const p = criticallyDampedProgress(now - clock.retarget.at, FLY_RETARGET_MS);
    if (p >= 1) {
      clock.retarget = null;
      return target.pose;
    }
    return mixPose(clock.retarget.from, target.pose, p);
  }

  /** A slight upward arc, in proportion to the distance. */
  private airborne(
    pose: FlyPose,
    flight: WhiteboardFlight,
    target: FlyTarget | null,
    travel: number
  ): FlyPose {
    if (!target || travel <= 0 || travel >= 1) return pose;
    const distance = Math.hypot(
      target.pose.box.x - flight.source.pose.box.x,
      target.pose.box.y - flight.source.pose.box.y
    );
    const arc = Math.min(FLY_ARC_MAX_PX, distance * FLY_ARC_RATIO);
    const rise = arc * 4 * travel * (1 - travel);
    return { ...pose, box: { ...pose.box, y: pose.box.y - rise } };
  }

  /** The card and the flight swap in this frame: neither, or both, never show. */
  private land(): void {
    if (this.elements) this.elements.root.style.visibility = "hidden";
    this.end();
  }

  private end(): void {
    if (!this.flight) return;
    this.clear();
    this.emit();
  }

  /** Whatever ends a flight, the card left out for it is drawn again at once. */
  private clear(): void {
    const { flight } = this;
    this.cancelFrame?.();
    this.cancelFrame = null;
    this.elements = null;
    this.flight = null;
    this.clock = null;
    if (flight?.nodeId) this.landings.get(flight.boardKey)?.reveal();
  }

  private emit(): void {
    for (const listener of this.listeners) listener();
  }

  /** Compositor properties only: no style here changes layout. */
  private draw(pose: FlyPose, lift: number, opacity: number): void {
    const { elements, flight } = this;
    if (!elements || !flight) return;
    const base = flight.source.pose;
    const baseFrame = visibleFrame(base);
    const scale = 1 + FLY_LIFT_SCALE * lift;
    const flat = visibleFrame(pose);
    // The lift grows the picture about the middle of what shows of it.
    const cx = flat.x + flat.w / 2;
    const cy = flat.y + flat.h / 2;
    const raise = (rect: FlyRect): FlyRect => ({
      x: cx + (rect.x - cx) * scale,
      y: cy + (rect.y - cy) * scale,
      w: rect.w * scale,
      h: rect.h * scale,
    });
    const box = raise(pose.box);
    const frame = raise(flat);
    const sx = box.w / base.box.w;
    const sy = box.h / base.box.h;
    const { crop } = pose;

    elements.root.style.opacity = String(opacity);
    elements.picture.style.transform = `translate3d(${box.x}px, ${box.y}px, 0) scale(${sx}, ${sy})`;
    // The radius is in the picture's own, scaled space.
    elements.picture.style.clipPath = `inset(${pct(crop.v0)} ${pct(1 - crop.u1)} ${pct(1 - crop.v1)} ${pct(crop.u0)} round ${pose.radius / sx}px / ${pose.radius / sy}px)`;
    elements.shadow.style.transform = `translate3d(${frame.x}px, ${frame.y}px, 0) scale(${frame.w / baseFrame.w}, ${frame.h / baseFrame.h})`;
    elements.shadow.style.opacity = String(lift);
  }
}

/** A window has one chat and one board side by side, and one flight between them. */
export const whiteboardFly = new WhiteboardFlyController();
