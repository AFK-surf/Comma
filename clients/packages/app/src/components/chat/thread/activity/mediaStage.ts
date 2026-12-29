import { uiClock, type CancelUiTimer } from "@comma/ui/clock";
import {
  isReducedMotionEnabled,
  motionLoopRate,
  subscribeToReducedMotion,
} from "@comma/ui/tokens";
import { REVEAL_ANIM_DURATION_MS } from "../../../whiteboard/engine/fsm";
import { resolveCanvasBackground } from "../../../whiteboard/engine/schema";
import {
  SKELETON_MODE,
  skeletonGround,
  WhiteboardSkeletonShader,
  type SkeletonCrop,
  type SkeletonDrawParams,
} from "../../../whiteboard/engine/skeletonShader";

/**
 * Draws the chat's image and video placeholders. One stage has one frame loop for every
 * card on it; a card (`MediaCanvas`) is one box from being made to uncovered.
 *
 * - A frame runs only while a card moves in sight. Off screen, in a hidden
 *   document, on a surface that is not shown or under reduced motion a card
 *   draws once and rests.
 * - A placeholder moves at most `motionLoopRate` times a second; an uncovering
 *   takes every frame.
 * - A card in sight has a canvas of its own that the shader draws on and the
 *   page shows: a frame is one draw of a few thousand pixels, and nothing is
 *   read back or copied. One that leaves hands it to the next, so the medium
 *   that takes a placeholder's place compiles nothing.
 * - A card without a canvas rests on its ground, and is told when it can have
 *   one. After the browser took a GL context back the page makes none for a
 *   while, longer each time: taking and making never chase each other.
 */

/** How long an idle canvas is kept for the next card. */
const CANVAS_LINGER_MS = 5_000;
/** A page has few GL contexts. More cards than this in sight at once: the others rest on their ground. */
const MOST_CANVASES = 6;
/** How long no canvas is made after the browser took one back, at first and at most. */
const LOSS_PAUSE_MS = 1_000;
const MOST_LOSS_PAUSE_MS = 60_000;

/** What a canvas stands for. A sound has none: its placeholder is its player. */
export type CanvasMediaKind = "image" | "video";

/** How long each takes to be uncovered; an image, as long as the whiteboard's. */
export const MEDIA_LANDING_MS: Record<CanvasMediaKind, number> = {
  image: REVEAL_ANIM_DURATION_MS,
  video: 480,
};

/** A canvas and the shader that draws on it. */
class Surface {
  readonly canvas = document.createElement("canvas");
  readonly shader: WhiteboardSkeletonShader;

  /** `onChange`: the shader has all it needs, or its GL context is gone. */
  constructor(
    flat: boolean,
    private readonly onChange: () => void
  ) {
    this.canvas.className = "comma-chat-media-canvas";
    this.canvas.addEventListener("webglcontextlost", onChange);
    this.shader = new WhiteboardSkeletonShader({
      canvas: this.canvas,
      flat,
      onReady: onChange,
    });
  }

  /** Whether it can still draw. */
  get works(): boolean {
    return !this.shader.isLost && !this.shader.isUnfit;
  }

  dispose() {
    this.canvas.removeEventListener("webglcontextlost", this.onChange);
    this.canvas.remove();
    this.shader.dispose();
  }
}

class MediaStage {
  private readonly idle: Surface[] = [];
  private lent = 0;
  private readonly cards = new Set<MediaCanvas>();
  private frame: CancelUiTimer | undefined;
  private release: CancelUiTimer | undefined;
  private looped = Number.NEGATIVE_INFINITY;
  /** The page's WebGL does not run the shader: every canvas is a 2D one. */
  private flat = false;
  /** Runs while no canvas is made; how long it is next, and when it last ended. */
  private pause: CancelUiTimer | undefined;
  private pauseMs = LOSS_PAUSE_MS;
  private resumed = Number.NEGATIVE_INFINITY;

  /** Cards on the stage (diagnostics and tests). */
  get cardCount(): number {
    return this.cards.size;
  }

  /** Canvases there are, idle ones too (diagnostics and tests). */
  get canvasCount(): number {
    return this.idle.length + this.lent;
  }

  /** Whether a frame is to come (tests: an idle stage has none). */
  get isMoving(): boolean {
    return this.frame !== undefined;
  }

  /** Puts a card on the stage and draws it at once, so it never shows empty. */
  add(card: MediaCanvas) {
    if (this.cards.size === 0) {
      document.addEventListener("visibilitychange", this.sync);
    }
    this.cards.add(card);
    // It alone: a canvas just given back is for the card that takes that one's place.
    card.draw(uiClock.monotonic());
    this.sync();
  }

  remove(card: MediaCanvas) {
    if (!this.cards.delete(card)) return;
    this.sync();
    if (this.cards.size > 0) return;
    document.removeEventListener("visibilitychange", this.sync);
  }

  /** A canvas for a card that came into sight, if the page can have one more. */
  borrow(): Surface | undefined {
    let surface = this.idle.pop();
    while (surface && !surface.works) {
      this.drop(surface);
      surface = this.idle.pop();
    }
    if (!surface && !this.pause && this.lent < MOST_CANVASES) {
      surface = new Surface(this.flat, () => {
        for (const card of this.cards) card.stale = true;
        this.sync();
      });
    }
    if (surface) this.lent += 1;
    return surface;
  }

  giveBack(surface: Surface) {
    this.lent -= 1;
    if (surface.works) {
      surface.canvas.remove();
      this.idle.push(surface);
      this.release?.();
      this.release = uiClock.after(CANVAS_LINGER_MS, () => {
        this.release = undefined;
        for (const idle of this.idle.splice(0)) idle.dispose();
      });
    } else {
      this.drop(surface);
    }
    this.wake();
  }

  /** Lets a canvas go that draws no more, and sees to it that the next ones do not go the same way. */
  private drop(surface: Surface) {
    if (surface.shader.isUnfit) this.flat = true;
    else if (!this.pause) {
      const now = uiClock.monotonic();
      if (now - this.resumed > MOST_LOSS_PAUSE_MS) this.pauseMs = LOSS_PAUSE_MS;
      this.pause = uiClock.after(this.pauseMs, () => {
        this.pause = undefined;
        this.resumed = uiClock.monotonic();
        this.wake();
      });
      this.pauseMs = Math.min(MOST_LOSS_PAUSE_MS, this.pauseMs * 2);
    }
    surface.dispose();
  }

  /** There may be a canvas now for who has none. */
  private wake() {
    for (const card of this.cards) if (card.waits) card.stale = true;
    this.sync();
  }

  /** Starts the loop if a card needs a frame, stops it if none does. */
  readonly sync = () => {
    let needed = false;
    for (const card of this.cards) {
      if (card.stale || card.landing || (card.loops && !document.hidden)) needed = true;
    }
    if (needed) {
      this.frame ??= uiClock.frame(() => {
        this.frame = undefined;
        this.draw();
      });
    } else {
      this.frame?.();
      this.frame = undefined;
    }
  };

  private draw() {
    const now = uiClock.monotonic();
    const loops = now - this.looped >= 1000 / motionLoopRate - 1;
    if (loops) this.looped = now;
    for (const card of this.cards) {
      if (card.stale || card.landing || (loops && card.loops)) card.draw(now);
    }
    this.sync();
  }
}

export const mediaStage = new MediaStage();

/** The part of the image an `object-fit: cover` box shows. */
function coverCrop(image: number, box: number, out: SkeletonCrop) {
  const across = image > box ? (1 - box / image) / 2 : 0;
  const down = image < box ? (1 - image / box) / 2 : 0;
  out.u0 = across;
  out.u1 = 1 - across;
  out.v0 = down;
  out.v1 = 1 - down;
}

/** What a card's component says of it, and may change at any time. */
export interface MediaCanvasLook {
  /** Seeds an image's wave; a video has one motion for all cards. */
  nodeId: string;
  isDark: boolean;
  /** Whether the surface it is on is shown. */
  active: boolean;
}

/** One card on the stage: `box` is where the medium it stands for shows. */
export class MediaCanvas {
  /** It must be drawn once more, whether it moves or not. */
  stale = true;
  private readonly leave: (() => void)[] = [];
  private surface: Surface | undefined;
  private seen = true;
  private began: number | undefined;
  private landed: (() => void) | undefined;
  private readonly params: SkeletonDrawParams = {
    nodeId: "",
    nowMs: 0,
    x: 0,
    y: 0,
    w: 0,
    h: 0,
    dpr: 1,
    mode: SKELETON_MODE.image,
    revealP: 0,
    reducedMotion: false,
    image: null,
    imageWidth: 0,
    imageHeight: 0,
    crop: { u0: 0, v0: 0, u1: 1, v1: 1 },
  };

  constructor(
    private readonly box: HTMLElement,
    private readonly kind: CanvasMediaKind,
    private look: MediaCanvasLook
  ) {
    this.measure();
    if (typeof ResizeObserver !== "undefined") {
      const sizes = new ResizeObserver(() => {
        if (this.measure()) this.touch();
      });
      sizes.observe(box);
      this.leave.push(() => sizes.disconnect());
    }
    if (typeof IntersectionObserver !== "undefined") {
      const sights = new IntersectionObserver((entries) => {
        this.seen = entries.at(-1)!.isIntersecting;
        this.rest();
      });
      sights.observe(box);
      this.leave.push(() => sights.disconnect());
    }
    this.leave.push(subscribeToReducedMotion(() => this.touch()));
    mediaStage.add(this);
  }

  get isDark(): boolean {
    return this.look.isDark;
  }

  /** Moves for as long as it stands: being made, in sight. */
  get loops(): boolean {
    return this.began === undefined && this.shows && !isReducedMotionEnabled();
  }

  /** Could show a canvas, and has none. */
  get waits(): boolean {
    return this.shows && !this.surface;
  }

  /** Is being uncovered. */
  get landing(): boolean {
    return this.began !== undefined;
  }

  show(look: MediaCanvasLook) {
    this.look = look;
    this.rest();
  }

  /**
   * The medium is there, under the canvas: uncovers it, then says so once. An
   * image is uncovered as the shader refracts it, so it is handed over.
   */
  land(landed: () => void, image?: HTMLImageElement) {
    if (this.began !== undefined) return;
    this.began = uiClock.monotonic();
    this.landed = landed;
    if (image) {
      this.params.image = image;
      this.params.imageWidth = image.naturalWidth || this.params.w;
      this.params.imageHeight = image.naturalHeight || this.params.h;
    }
    mediaStage.sync();
  }

  dispose() {
    for (const leave of this.leave) leave();
    this.landed = undefined;
    this.letGo();
    mediaStage.remove(this);
  }

  draw(now: number) {
    this.stale = false;
    const { look, params } = this;
    const land =
      this.began === undefined ? 0 : (now - this.began) / MEDIA_LANDING_MS[this.kind];
    if (land >= 1 || (this.began !== undefined && isReducedMotionEnabled())) {
      const { landed } = this;
      this.letGo();
      mediaStage.remove(this);
      landed?.();
      return;
    }
    const { w, h } = params;
    if (!this.shows || w === 0 || h === 0) return;
    params.nodeId = look.nodeId;
    params.nowMs = now;
    params.dpr = Math.min(3, window.devicePixelRatio || 1);
    params.mode = params.image ? SKELETON_MODE.reveal : SKELETON_MODE[this.kind];
    params.revealP = Math.max(0, land);
    params.reducedMotion = isReducedMotionEnabled();
    if (params.image) {
      coverCrop(params.imageWidth / params.imageHeight, w / h, params.crop);
    }
    if (this.surface && !this.surface.works) this.letGo();
    if (!this.surface) {
      this.surface = mediaStage.borrow();
      if (this.surface) this.box.append(this.surface.canvas);
    }
    const painted =
      this.surface?.shader.paint(params, this.ground, look.isDark) === true;
    this.cover(!painted);
    // It turned out not to work: another takes its place in the next frame.
    if (this.surface && !this.surface.works) this.stale = true;
  }

  private get shows(): boolean {
    return this.seen && this.look.active;
  }

  private get ground(): string {
    return resolveCanvasBackground("default", this.look.isDark ? "dark" : "light");
  }

  /** Its ground, while no canvas is over the box: the medium must not show through. */
  private cover(on: boolean) {
    this.box.style.backgroundColor = on
      ? skeletonGround(this.ground, this.look.isDark)
      : "";
  }

  /** Where it cannot be seen it needs no canvas; where it can it is drawn again. */
  private rest() {
    if (this.shows) {
      this.touch();
      return;
    }
    this.cover(true);
    this.letGo();
    mediaStage.sync();
  }

  private letGo() {
    const { surface } = this;
    if (!surface) return;
    this.surface = undefined;
    mediaStage.giveBack(surface);
  }

  private touch() {
    this.stale = true;
    mediaStage.sync();
  }

  private measure(): boolean {
    const { clientHeight: h, clientWidth: w } = this.box;
    if (w === this.params.w && h === this.params.h) return false;
    this.params.w = w;
    this.params.h = h;
    return true;
  }
}
