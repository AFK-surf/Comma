/**
 * Imperative High-DPI Canvas2D renderer for the 240Hz Comma Whiteboard.
 *
 * - Strictly on-demand frames on the UI clock (zero idle frames when stationary).
 * - Zero React state updates or DOM layout reflows during interaction.
 * - Zoom-invariant Figma selection chrome, coral-red alignment/equal-spacing/Alt-distance
 *   guides, UV-cropped rendering with >400% pixel grid, and skeleton placeholders.
 */

import { uiClock, type CancelUiTimer } from "@comma/ui/clock";
import { isReducedMotionEnabled } from "@comma/ui/tokens";
import { whiteboardMediaTitle } from "../mediaTitle";
import { easeSmoothOut, viewportWorldBounds, worldToScreen } from "./camera";
import { computeFailedCardLabelLayout } from "./geometry";
import type { WhiteboardEngine } from "./fsm";
import {
  localVideoPosterKey,
  selectLodTier,
  type LodEntry,
  type LodImageCache,
} from "./lodCache";
import {
  canvasGridDotColor,
  effectiveVideoRange,
  formatVideoTime,
  isDarkCanvasBackground,
  isFullCrop,
  isLocalUploadPlaceholder,
  resolveCanvasBackground,
  type WhiteboardNode,
} from "./schema";
import {
  revealEase,
  WhiteboardSkeletonShader,
  type SkeletonDrawParams,
  type SkeletonShaderStats,
} from "./skeletonShader";
import type { NodeRevealAnim } from "./fsm";

export type WhiteboardTheme = "light" | "dark";

export interface WhiteboardRendererLabels {
  removingBg: string;
  upscaling: string;
  splittingLayers: string;
  generating: string;
  failed: string;
}

const DEFAULT_LABELS: WhiteboardRendererLabels = {
  removingBg: "Removing BG…",
  upscaling: "Upscaling…",
  splittingLayers: "Splitting layers…",
  generating: "Generating…",
  failed: "Generation failed",
};

export interface WhiteboardRendererOptions {
  engine: WhiteboardEngine;
  lodCache: LodImageCache;
  theme?: WhiteboardTheme;
  labels?: Partial<WhiteboardRendererLabels>;
  loadAssetBlob?: (node: WhiteboardNode) => Promise<Blob | null>;
  /** Returns the active `<video>` element for a video node when loaded/playing. */
  getVideoElement?: (nodeId: string) => HTMLVideoElement | null;
  /** Returns true only while a video node is actively playing (0 idle frames when paused). */
  isVideoPlaying?: () => boolean;
  /** True while the card's hover player shows its own time. */
  hidesDurationPill?: (nodeId: string) => boolean;
  /** Returns live remote drag overrides for nodes held first by a remote peer. */
  getRemoteCardOverrides?: () => Map<
    string,
    { x: number; y: number; w: number; h: number }
  >;
  /** Returns in-memory virtual skeleton placeholder nodes for Chat-driven AI activities. */
  getVirtualNodes?: () => readonly WhiteboardNode[];
  /** The card a flight from the chat is still bringing: loaded, but not drawn yet. */
  getHiddenNodeId?: () => string | null;
  onFrameDrawn?: () => void;
  /** Makes the skeleton shader's offscreen canvas; tests pass `() => null` for the Canvas2D look. */
  createShaderCanvas?: () => HTMLCanvasElement | null;
}

const SELECTION_BLUE = "#0D99FF";
const GUIDE_RED = "#FF4D4F";
/** The selection frame of a card that just landed fades in over this long. */
const LANDED_CHROME_FADE_MS = 140;
const HANDLE_SIZE = 8;
const HANDLE_RADIUS = 1.5;
const LABEL_FONT =
  '500 12px -apple-system, BlinkMacSystemFont, "Inter", "Segoe UI", sans-serif';
const DIM_FONT =
  '400 12px -apple-system, BlinkMacSystemFont, "Inter", "Segoe UI", sans-serif';
const PILL_FONT =
  '600 11px -apple-system, BlinkMacSystemFont, "Inter", "Segoe UI", sans-serif';

/** World step of the dot grid before it adapts to zoom. */
export const GRID_BASE_STEP = 24;
/** The primary grid lattice keeps its screen spacing in [18, 36) px. */
const GRID_MIN_SCREEN_STEP = 18;
/** The half-step lattice starts fading in once it reaches 14 px, so no visible spacing is under 14 px. */
const GRID_MINOR_FADE_START = 14;
/** Dot diameter in CSS px. */
const GRID_DOT_SIZE = 1.5;

/**
 * Screen spacing of the adaptive dot grid at a zoom: the primary lattice is
 * `24 * 2^k` world units so it stays within [18, 36) px, and the half-step
 * lattice between its dots fades in (`minorAlpha`) as it grows from 14 to 18 px.
 * At a power-of-two switch the faded-in half step becomes the new primary
 * lattice, so the grid never jumps.
 */
export function computeGridSpacing(zoom: number): {
  major: number;
  minor: number;
  minorAlpha: number;
} {
  const safeZoom = zoom > 0 && Number.isFinite(zoom) ? zoom : 1;
  const k = Math.ceil(Math.log2(GRID_MIN_SCREEN_STEP / (GRID_BASE_STEP * safeZoom)));
  let major = GRID_BASE_STEP * 2 ** k * safeZoom;
  // Guard floating-point edges of log2.
  if (major < GRID_MIN_SCREEN_STEP - 1e-6) major *= 2;
  if (major >= GRID_MIN_SCREEN_STEP * 2 - 1e-6) major *= 0.5;
  const minor = major * 0.5;
  const t = Math.min(
    1,
    Math.max(
      0,
      (minor - GRID_MINOR_FADE_START) / (GRID_MIN_SCREEN_STEP - GRID_MINOR_FADE_START)
    )
  );
  return { major, minor, minorAlpha: t * t * (3 - 2 * t) };
}

/** Node chrome tuned to the canvas background's tone (not the app theme). */
interface CanvasTonePalette {
  checkerA: string;
  checkerB: string;
  nodeHairline: string;
  nodeShadow: string;
  loadingBg: string;
  skeletonBase: string;
  skeletonBorder: string;
  skeletonSheen: string;
  failedBg: string;
  failedBorder: string;
  failedText: string;
  pixelGrid: string;
}

type CanvasTone = "light" | "dark";

const PALETTES: Record<CanvasTone, CanvasTonePalette> = {
  light: {
    checkerA: "#FFFFFF",
    checkerB: "#F2F2F4",
    nodeHairline: "rgba(17, 24, 39, 0.10)",
    nodeShadow: "rgba(16, 24, 40, 0.10)",
    loadingBg: "#E6E6EA",
    skeletonBase: "#E6E8EE",
    skeletonBorder: "rgba(17, 24, 39, 0.08)",
    skeletonSheen: "rgba(255, 255, 255, 0.58)",
    failedBg: "#FDF3F2",
    failedBorder: "rgba(217, 45, 32, 0.20)",
    failedText: "#B42318",
    pixelGrid: "rgba(0, 0, 0, 0.14)",
  },
  dark: {
    checkerA: "#2A2B2F",
    checkerB: "#323338",
    nodeHairline: "rgba(255, 255, 255, 0.10)",
    nodeShadow: "rgba(0, 0, 0, 0.40)",
    loadingBg: "#26272B",
    skeletonBase: "#25272D",
    skeletonBorder: "rgba(255, 255, 255, 0.08)",
    skeletonSheen: "rgba(255, 255, 255, 0.07)",
    failedBg: "rgba(240, 68, 56, 0.10)",
    failedBorder: "rgba(249, 112, 102, 0.28)",
    failedText: "#F97066",
    pixelGrid: "rgba(255, 255, 255, 0.16)",
  },
};

type ThemePalette = CanvasTonePalette;

export class WhiteboardRenderer {
  private readonly engine: WhiteboardEngine;
  private readonly lodCache: LodImageCache;
  private readonly loadAssetBlob:
    | ((node: WhiteboardNode) => Promise<Blob | null>)
    | undefined;
  private readonly getVideoElement:
    | ((nodeId: string) => HTMLVideoElement | null)
    | undefined;
  private readonly isVideoPlaying: (() => boolean) | undefined;
  private readonly hidesDurationPill: ((nodeId: string) => boolean) | undefined;
  private readonly getRemoteCardOverrides:
    | (() => Map<string, { x: number; y: number; w: number; h: number }>)
    | undefined;
  private readonly getVirtualNodes: (() => readonly WhiteboardNode[]) | undefined;
  private readonly getHiddenNodeId: (() => string | null) | undefined;
  private readonly onFrameDrawn: (() => void) | undefined;
  private theme: WhiteboardTheme;
  private labels: WhiteboardRendererLabels;
  private canvas: HTMLCanvasElement | null = null;
  private ctx: CanvasRenderingContext2D | null = null;
  private cancelFrame: CancelUiTimer | null = null;
  private width = 800;
  private height = 600;
  private dpr = 1;
  private renderedFrameCount = 0;
  private hiddenNodeId: string | null = null;
  private landedAtMs: number | null = null;
  private readonly createShaderCanvas: (() => HTMLCanvasElement | null) | undefined;
  /** Made on the first running skeleton or reveal; freed by `dispose`. */
  private skeletonShader: WhiteboardSkeletonShader | null = null;
  private frameBgHex = "#EFEFF2";
  private frameIsDark = false;
  private frameReducedMotion: boolean | null = null;
  /** Monotonic timestamp (ms) sampled per frame for skeleton wave/reveal flow (aligned with ChatMediaGeneratingCard). */
  private frameSkeletonNowMs = 0;
  private readonly skeletonParams: SkeletonDrawParams = {
    nodeId: "",
    nowMs: 0,
    x: 0,
    y: 0,
    w: 0,
    h: 0,
    dpr: 1,
    mode: 0,
    revealP: 0,
    reducedMotion: false,
    image: null,
    imageWidth: 0,
    imageHeight: 0,
    crop: { u0: 0, v0: 0, u1: 1, v1: 1 },
  };

  constructor(options: WhiteboardRendererOptions) {
    this.engine = options.engine;
    this.lodCache = options.lodCache;
    this.theme = options.theme ?? "light";
    this.labels = { ...DEFAULT_LABELS, ...options.labels };
    this.loadAssetBlob = options.loadAssetBlob;
    this.getVideoElement = options.getVideoElement;
    this.isVideoPlaying = options.isVideoPlaying;
    this.hidesDurationPill = options.hidesDurationPill;
    this.getRemoteCardOverrides = options.getRemoteCardOverrides;
    this.getVirtualNodes = options.getVirtualNodes;
    this.getHiddenNodeId = options.getHiddenNodeId;
    this.onFrameDrawn = options.onFrameDrawn;
    this.createShaderCanvas = options.createShaderCanvas;
  }

  get frameCount(): number {
    return this.renderedFrameCount;
  }

  /** The skeleton shader's counters, or null before any skeleton or reveal was drawn. */
  getSkeletonShaderStats(): Readonly<SkeletonShaderStats> | null {
    return this.skeletonShader?.stats ?? null;
  }

  /** Detaches and frees the skeleton shader's GL canvas, program and textures. */
  dispose(): void {
    this.detach();
    this.skeletonShader?.dispose();
    this.skeletonShader = null;
  }

  private reducedMotionThisFrame(): boolean {
    this.frameReducedMotion ??= isReducedMotionEnabled();
    return this.frameReducedMotion;
  }

  private fillSkeletonParams(
    node: WhiteboardNode,
    entry: LodEntry | null,
    sw: number,
    sh: number,
    nowMs: number,
    reveal: Readonly<NodeRevealAnim> | null,
    isCroppingThis: boolean
  ): SkeletonDrawParams {
    const p = this.skeletonParams;
    p.nodeId = node.id;
    p.nowMs = this.frameSkeletonNowMs;
    p.w = sw;
    p.h = sh;
    p.dpr = this.dpr;
    p.mode = reveal && entry ? 1 : 0;
    p.revealP = reveal
      ? Math.min(1, Math.max(0, (nowMs - reveal.startMs) / reveal.durationMs))
      : 0;
    p.reducedMotion = reveal ? reveal.reducedMotion : this.reducedMotionThisFrame();
    p.image = reveal && entry ? entry.image : null;
    p.imageWidth = entry?.width ?? 0;
    p.imageHeight = entry?.height ?? 0;
    const fullCrop = node.kind === "video" || isCroppingThis;
    p.crop.u0 = fullCrop ? 0 : node.crop.u0;
    p.crop.v0 = fullCrop ? 0 : node.crop.v0;
    p.crop.u1 = fullCrop ? 1 : node.crop.u1;
    p.crop.v1 = fullCrop ? 1 : node.crop.v1;
    return p;
  }

  /**
   * Renders every visible running skeleton and reveal into the shader's atlas
   * before any node is drawn, so the frame copies GL output to the 2D canvas
   * after all GL work: one synchronisation per frame, not one per card.
   */
  private prepareSkeletons(
    visible: readonly WhiteboardNode[],
    zoom: number,
    nowMs: number,
    cropNodeId: string | null
  ): void {
    for (let i = 0; i < visible.length; i++) {
      const node = visible[i]!;
      const reveal = this.engine.getNodeRevealAnim(node.id) ?? null;
      const running =
        node.pending_task !== null && node.pending_task.status !== "failed";
      if (!running && !reveal) continue;
      let entry: LodEntry | null = null;
      const sw = node.w * zoom;
      const sh = node.h * zoom;
      if (!running && reveal) {
        if (node.kind === "video") {
          const videoEl = this.getVideoElement?.(node.id) ?? null;
          if (videoEl && videoEl.readyState >= 2) continue;
        }
        entry = this.lodCache.getBest(
          assetKeyOf(node),
          selectLodTier(sw, sh, this.dpr)
        );
      }
      this.shader().prepare(
        this.fillSkeletonParams(
          node,
          entry,
          sw,
          sh,
          nowMs,
          running ? null : reveal,
          cropNodeId === node.id
        )
      );
    }
  }

  private shader(): WhiteboardSkeletonShader {
    if (!this.skeletonShader) {
      this.skeletonShader = new WhiteboardSkeletonShader({
        onReady: () => this.requestDraw(),
        ...(this.createShaderCanvas ? { createCanvas: this.createShaderCanvas } : {}),
      });
      this.skeletonShader.beginFrame(this.frameBgHex, this.frameIsDark);
    }
    return this.skeletonShader;
  }

  /** The `#RRGGBB` the canvas paints now (board background resolved in the current theme). */
  getResolvedBackground(): string {
    return resolveCanvasBackground(
      this.engine.getCanvasSettings().background,
      this.theme
    );
  }

  attach(canvas: HTMLCanvasElement): void {
    this.canvas = canvas;
    this.ctx = canvas.getContext("2d");
    this.requestDraw();
  }

  detach(): void {
    this.cancelFrame?.();
    this.cancelFrame = null;
    this.canvas = null;
    this.ctx = null;
  }

  setTheme(theme: WhiteboardTheme): void {
    if (this.theme === theme) return;
    this.theme = theme;
    this.requestDraw();
  }

  setLabels(labels: Partial<WhiteboardRendererLabels>): void {
    this.labels = { ...this.labels, ...labels };
    this.requestDraw();
  }

  private syncBackingStoreSize(): void {
    if (!this.canvas) return;
    const targetW = Math.round(this.width * this.dpr);
    const targetH = Math.round(this.height * this.dpr);
    if (this.canvas.width !== targetW || this.canvas.height !== targetH) {
      this.canvas.width = targetW;
      this.canvas.height = targetH;
    }
  }

  resize(width: number, height: number, dpr = 1): void {
    if (width <= 0 || height <= 0) return;
    const nextDpr = Math.max(1, Math.min(4, dpr));
    const targetW = Math.round(width * nextDpr);
    const targetH = Math.round(height * nextDpr);
    if (
      this.width === width &&
      this.height === height &&
      this.dpr === nextDpr &&
      (!this.canvas ||
        (this.canvas.width === targetW && this.canvas.height === targetH))
    ) {
      return;
    }
    this.width = width;
    this.height = height;
    this.dpr = nextDpr;
    this.engine.setViewportSize(width, height);
    if (this.ctx) {
      this.cancelFrame?.();
      this.cancelFrame = null;
      this.renderFrame(uiClock.now(), uiClock.monotonic());
      if (
        this.engine.isAnimating() ||
        this.landedAtMs !== null ||
        this.isVideoPlaying?.()
      ) {
        this.requestDraw();
      }
      return;
    }
    this.requestDraw();
  }

  /**
   * Schedules a single on-demand rAF frame. Never loops when idle.
   */
  requestDraw(): void {
    if (this.cancelFrame !== null) return;
    if (typeof requestAnimationFrame !== "function") {
      this.renderFrame(uiClock.now(), uiClock.monotonic());
      return;
    }
    // Frames read the UI clock's wall time, the same time base the springs
    // start on (`startCameraSpringTo(..., uiClock.now())`); the platform's
    // frame timestamp is monotonic and would never reach a spring's start.
    // Skeleton wave animation samples `uiClock.monotonic()` (aligned with
    // `ChatMediaGeneratingCard`).
    this.cancelFrame = uiClock.frame(() => {
      this.cancelFrame = null;
      this.renderFrame(uiClock.now(), uiClock.monotonic());
      if (
        this.engine.isAnimating() ||
        this.landedAtMs !== null ||
        this.isVideoPlaying?.()
      ) {
        this.requestDraw();
      }
    });
  }

  /** True when the card's picture is decoded, or it has none to decode. */
  hasNodePixels(node: WhiteboardNode): boolean {
    if (node.pending_task) return true;
    const key = assetKeyOf(node);
    if (
      node.kind === "video" &&
      !node.video?.poster_path &&
      !this.lodCache.getBlob(key)
    ) {
      return true;
    }
    const cam = this.engine.getRestingCamera();
    const tier = selectLodTier(node.w * cam.zoom, node.h * cam.zoom, this.dpr);
    return this.lodCache.getBest(key, tier) !== null;
  }

  /**
   * Renders one complete frame synchronously (can also be called directly in
   * deterministic benchmarks or offscreen tests).
   */
  renderFrame(nowMs: number, skeletonNowMs = uiClock.monotonic()): void {
    const ctx = this.ctx;
    if (!ctx) return;

    this.syncBackingStoreSize();
    this.frameSkeletonNowMs = skeletonNowMs;
    this.engine.tick(nowMs);
    this.renderedFrameCount += 1;
    this.onFrameDrawn?.();

    const hiddenNodeId = this.getHiddenNodeId?.() ?? null;
    if (this.hiddenNodeId !== null && hiddenNodeId === null) this.landedAtMs = nowMs;
    this.hiddenNodeId = hiddenNodeId;
    const landedP =
      this.landedAtMs === null
        ? 1
        : Math.min(1, Math.max(0, (nowMs - this.landedAtMs) / LANDED_CHROME_FADE_MS));
    if (landedP >= 1) this.landedAtMs = null;

    const cam = this.engine.getCamera();
    const canvasSettings = this.engine.getCanvasSettings();
    const bgHex = resolveCanvasBackground(canvasSettings.background, this.theme);
    const isDark = isDarkCanvasBackground(bgHex);
    const palette = PALETTES[isDark ? "dark" : "light"];
    this.frameBgHex = bgHex;
    this.frameIsDark = isDark;
    this.frameReducedMotion = null;
    this.skeletonShader?.beginFrame(bgHex, isDark);
    const w = this.width;
    const h = this.height;

    ctx.save();
    ctx.setTransform(this.dpr, 0, 0, this.dpr, 0, 0);

    // 1. Background & adaptive dot grid
    ctx.fillStyle = bgHex;
    ctx.fillRect(0, 0, w, h);
    if (canvasSettings.show_grid) {
      this.drawDotGrid(ctx, cam.x, cam.y, cam.zoom, w, h, canvasGridDotColor(bgHex));
    }

    // 2. Visible nodes sorted by z_index (birth-peeling nodes render behind their source)
    const viewBounds = viewportWorldBounds(cam, w, h);
    const rawNodes = this.engine.getRenderNodes();
    const virtualNodes = this.getVirtualNodes?.() ?? [];
    const combinedNodes =
      virtualNodes.length > 0 ? [...rawNodes, ...virtualNodes] : rawNodes;
    const remoteOverrides = this.getRemoteCardOverrides?.();
    const allNodes =
      remoteOverrides && remoteOverrides.size > 0
        ? combinedNodes.map((n) => {
            const ov = remoteOverrides.get(n.id);
            return ov ? { ...n, x: ov.x, y: ov.y, w: ov.w, h: ov.h } : n;
          })
        : combinedNodes;
    const visible: WhiteboardNode[] = [];
    const nodeById = new Map<string, WhiteboardNode>();
    for (let i = 0; i < allNodes.length; i++) {
      const n = allNodes[i]!;
      nodeById.set(n.id, n);
      const birth = this.engine.getNodeBirthAnim(n.id);
      if (
        birth !== undefined ||
        (n.x + n.w >= viewBounds.x - 40 &&
          n.x <= viewBounds.x + viewBounds.w + 40 &&
          n.y + n.h >= viewBounds.y - 40 &&
          n.y <= viewBounds.y + viewBounds.h + 40)
      ) {
        visible.push(n);
      }
    }
    const effectiveZ = (n: WhiteboardNode): number => {
      const birth = this.engine.getNodeBirthAnim(n.id);
      if (birth) {
        const src = nodeById.get(birth.sourceId);
        if (src) return src.z_index - 0.5;
      }
      return n.z_index;
    };
    visible.sort((a, b) => effectiveZ(a) - effectiveZ(b));

    const cropSession = this.engine.getCropSession();
    this.prepareSkeletons(visible, cam.zoom, nowMs, cropSession?.nodeId ?? null);

    for (let i = 0; i < visible.length; i++) {
      const node = visible[i]!;
      const isCroppingThis = cropSession?.nodeId === node.id;
      this.drawNode(ctx, node, cam, nowMs, palette, isCroppingThis);
    }
    // Reveal textures of cards that finished or left the view go now.
    this.skeletonShader?.endFrame();

    // 3. Crop overlay (mask + rule of thirds + handles)
    if (cropSession) {
      const cropNode = allNodes.find((n) => n.id === cropSession.nodeId);
      if (cropNode) {
        this.drawCropOverlay(ctx, cropNode, cropSession.draftCrop, cam);
      }
    }

    // 4. Selection chrome (skip while cropping)
    if (!cropSession) {
      ctx.save();
      ctx.globalAlpha = landedP;
      this.drawSelectionChrome(ctx, allNodes, cam);
      ctx.restore();
    }

    // 5. Marquee selection box
    const marquee = this.engine.getMarqueeRect();
    if (marquee && marquee.w > 0 && marquee.h > 0) {
      const tl = worldToScreen(cam, marquee.x, marquee.y);
      const mw = marquee.w * cam.zoom;
      const mh = marquee.h * cam.zoom;
      ctx.fillStyle = "rgba(13, 153, 255, 0.08)";
      ctx.fillRect(tl.x, tl.y, mw, mh);
      ctx.strokeStyle = SELECTION_BLUE;
      ctx.lineWidth = 1;
      ctx.strokeRect(tl.x + 0.5, tl.y + 0.5, mw, mh);
    }

    // 6. Figma Coral-Red smart guides, equal-spacing pills, and Alt distances
    this.drawSnapGuides(ctx, cam);
    this.drawEqualSpacing(ctx, cam);
    this.drawAltDistances(ctx, cam);

    ctx.restore();
  }

  // ---------------------------------------------------------------------------
  // Drawing Helpers
  // ---------------------------------------------------------------------------

  private drawDotGrid(
    ctx: CanvasRenderingContext2D,
    camX: number,
    camY: number,
    zoom: number,
    w: number,
    h: number,
    color: string
  ): void {
    const { major, minor, minorAlpha } = computeGridSpacing(zoom);
    const dpr = this.dpr;
    const size = GRID_DOT_SIZE;
    const half = size * 0.5;
    const snap = (v: number) => Math.round((v - half) * dpr) / dpr;

    ctx.save();
    ctx.fillStyle = color;
    // Primary lattice (dots at world multiples of the major step).
    const n0 = Math.ceil((-size - camX) / major);
    const m0 = Math.ceil((-size - camY) / major);
    for (let m = m0; camY + m * major < h + size; m++) {
      const y = snap(camY + m * major);
      for (let n = n0; camX + n * major < w + size; n++) {
        ctx.fillRect(snap(camX + n * major), y, size, size);
      }
    }
    // Half-step lattice fades in between the primary dots.
    if (minorAlpha > 0.02) {
      ctx.globalAlpha = minorAlpha;
      const i0 = Math.ceil((-size - camX) / minor);
      const j0 = Math.ceil((-size - camY) / minor);
      for (let j = j0; camY + j * minor < h + size; j++) {
        const y = snap(camY + j * minor);
        const rowIsMajor = (j & 1) === 0;
        for (let i = i0; camX + i * minor < w + size; i++) {
          if (rowIsMajor && (i & 1) === 0) continue;
          ctx.fillRect(snap(camX + i * minor), y, size, size);
        }
      }
    }
    ctx.restore();
  }

  private drawNode(
    ctx: CanvasRenderingContext2D,
    node: WhiteboardNode,
    cam: { x: number; y: number; zoom: number },
    nowMs: number,
    palette: ThemePalette,
    isCroppingThis: boolean
  ): void {
    const birth = this.engine.getNodeBirthAnim(node.id);
    const reveal = this.engine.getNodeRevealAnim(node.id);

    let worldX = node.x;
    let worldY = node.y;
    let birthScale = 1;
    let birthAlpha = 1;
    if (birth) {
      const raw = Math.min(1, Math.max(0, (nowMs - birth.startMs) / birth.durationMs));
      const p = birth.reducedMotion ? raw : easeSmoothOut(raw);
      birthAlpha = p;
      if (!birth.reducedMotion) {
        worldX = birth.fromX + (node.x - birth.fromX) * p;
        worldY = birth.fromY + (node.y - birth.fromY) * p;
        birthScale = 0.94 + 0.06 * p;
      }
    }

    const sx = worldX * cam.zoom + cam.x;
    const sy = worldY * cam.zoom + cam.y;
    const sw = node.w * cam.zoom;
    const sh = node.h * cam.zoom;

    // Pending AI task card / error card
    const hidden = node.id === this.hiddenNodeId;
    if (node.pending_task) {
      if (hidden) return;
      if (birth) {
        ctx.save();
        ctx.globalAlpha *= birthAlpha;
        if (birthScale !== 1) {
          const cx = sx + sw * 0.5;
          const cy = sy + sh * 0.5;
          ctx.translate(cx, cy);
          ctx.scale(birthScale, birthScale);
          ctx.translate(-cx, -cy);
        }
        this.drawPendingTaskCard(ctx, node, sx, sy, sw, sh, cam, nowMs, palette);
        ctx.restore();
      } else {
        this.drawPendingTaskCard(ctx, node, sx, sy, sw, sh, cam, nowMs, palette);
      }
      return;
    }

    const isVideo = node.kind === "video";
    const videoEl = isVideo ? (this.getVideoElement?.(node.id) ?? null) : null;
    const isPlayingVideo = Boolean(videoEl && !videoEl.paused && !videoEl.ended);

    const assetKey = assetKeyOf(node);
    const desiredTier = selectLodTier(sw, sh, this.dpr);
    const entry = this.lodCache.getBest(assetKey, desiredTier);

    const hasRemotePoster = Boolean(node.video?.poster_path);
    const hasLocalPosterBlob =
      isVideo && !hasRemotePoster && Boolean(this.lodCache.getBlob(assetKey));
    if (
      !this.lodCache.hasTier(assetKey, desiredTier) &&
      ((!isVideo && this.loadAssetBlob) ||
        (isVideo && hasRemotePoster && this.loadAssetBlob) ||
        hasLocalPosterBlob)
    ) {
      this.lodCache.requestTier(
        assetKey,
        desiredTier,
        hasLocalPosterBlob
          ? async () => this.lodCache.getBlob(assetKey) ?? null
          : () => this.loadAssetBlob!(node),
        () => this.requestDraw()
      );
    }

    // Its picture is asked for above, so it is there when the flight lands.
    if (hidden) return;

    const videoReady = Boolean(videoEl && videoEl.readyState >= 2);
    if (reveal && !videoReady) {
      this.drawRevealCard(
        ctx,
        node,
        entry,
        sx,
        sy,
        sw,
        sh,
        cam.zoom,
        nowMs,
        reveal,
        palette,
        isCroppingThis
      );
      return;
    }

    // Soft grounding shadow (Skia's analytic blurred-rect path keeps it cheap)
    if (sw >= 6 && sh >= 6) {
      ctx.save();
      ctx.shadowColor = palette.nodeShadow;
      ctx.shadowBlur = 4 * this.dpr;
      ctx.shadowOffsetY = 1 * this.dpr;
      ctx.fillStyle = isVideo ? "#191B1F" : palette.checkerA;
      ctx.fillRect(sx, sy, sw, sh);
      ctx.restore();
    }

    if (videoEl && videoReady) {
      ctx.save();
      ctx.fillStyle = "#0F1012";
      ctx.fillRect(sx, sy, sw, sh);
      ctx.drawImage(videoEl, sx, sy, sw, sh);
      ctx.restore();
    } else if (entry) {
      ctx.save();
      // Subtle transparency checkerboard behind image
      if (!isVideo && sw >= 12 && sh >= 12) {
        this.drawCheckerboard(ctx, sx, sy, sw, sh, palette);
      }

      const crop =
        isVideo || isCroppingThis ? { u0: 0, v0: 0, u1: 1, v1: 1 } : node.crop;
      const srcX = crop.u0 * entry.width;
      const srcY = crop.v0 * entry.height;
      const srcW = Math.max(1, (crop.u1 - crop.u0) * entry.width);
      const srcH = Math.max(1, (crop.v1 - crop.v0) * entry.height);

      ctx.imageSmoothingEnabled = cam.zoom <= 4.0;
      ctx.drawImage(entry.image, srcX, srcY, srcW, srcH, sx, sy, sw, sh);

      // >400% pixel grid overlay (images only)
      if (!isVideo && cam.zoom > 4.0 && !isCroppingThis) {
        this.drawPixelGrid(ctx, sx, sy, sw, sh, node, palette.pixelGrid);
      }
      ctx.restore();
    } else {
      // Subtle transparency checkerboard + loading placeholder
      if (!isVideo && sw >= 12 && sh >= 12) {
        this.drawCheckerboard(ctx, sx, sy, sw, sh, palette);
      }
      ctx.fillStyle = isVideo ? "#191B1F" : palette.loadingBg;
      ctx.fillRect(sx, sy, sw, sh);
    }

    // Paused video: only the bottom-left duration pill; the frame itself stays unobstructed
    if (
      isVideo &&
      !isPlayingVideo &&
      sw >= 72 &&
      sh >= 48 &&
      !this.hidesDurationPill?.(node.id)
    ) {
      this.drawVideoDurationPill(ctx, node, sx, sy, sh);
    }

    // 0.5px hairline keeps white product shots apart from a light canvas
    if (sw >= 4 && sh >= 4) {
      ctx.strokeStyle = palette.nodeHairline;
      ctx.lineWidth = 0.5;
      ctx.strokeRect(sx + 0.25, sy + 0.25, sw - 0.5, sh - 0.5);
    }
  }

  /** Bottom-left translucent tabular-nums duration pill (trimmed or full duration). */
  private drawVideoDurationPill(
    ctx: CanvasRenderingContext2D,
    node: WhiteboardNode,
    sx: number,
    sy: number,
    sh: number
  ): void {
    ctx.save();
    const { durationMs } = effectiveVideoRange(node.video);
    if (durationMs > 0) {
      const text = formatVideoTime(durationMs);
      ctx.font = PILL_FONT;
      const tw = Math.ceil(ctx.measureText(text).width);
      const pillW = tw + 12;
      const pillH = 20;
      const px = sx + 8;
      const py = sy + sh - pillH - 8;
      roundRectPath(ctx, px, py, pillW, pillH, 6);
      ctx.fillStyle = "rgba(17, 19, 24, 0.62)";
      ctx.fill();
      ctx.fillStyle = "rgba(255, 255, 255, 0.94)";
      ctx.textBaseline = "middle";
      ctx.textAlign = "center";
      ctx.fillText(text, px + pillW * 0.5, py + pillH * 0.5 + 0.5);
    }
    ctx.restore();
  }

  private drawCheckerboard(
    ctx: CanvasRenderingContext2D,
    sx: number,
    sy: number,
    sw: number,
    sh: number,
    palette: ThemePalette
  ): void {
    ctx.save();
    ctx.beginPath();
    ctx.rect(sx, sy, sw, sh);
    ctx.clip();
    ctx.fillStyle = palette.checkerA;
    ctx.fillRect(sx, sy, sw, sh);
    const tile = 8;
    ctx.fillStyle = palette.checkerB;
    const cols = Math.min(200, Math.ceil(sw / tile));
    const rows = Math.min(200, Math.ceil(sh / tile));
    for (let r = 0; r < rows; r++) {
      for (let c = r % 2; c < cols; c += 2) {
        ctx.fillRect(sx + c * tile, sy + r * tile, tile, tile);
      }
    }
    ctx.restore();
  }

  private drawPixelGrid(
    ctx: CanvasRenderingContext2D,
    sx: number,
    sy: number,
    sw: number,
    sh: number,
    node: WhiteboardNode,
    color: string
  ): void {
    const pxW = Math.max(1, Math.round(node.natural_w * (node.crop.u1 - node.crop.u0)));
    const pxH = Math.max(1, Math.round(node.natural_h * (node.crop.v1 - node.crop.v0)));
    const stepX = sw / pxW;
    const stepY = sh / pxH;
    if (stepX < 4 || stepY < 4) return;

    ctx.strokeStyle = color;
    ctx.lineWidth = 0.5;
    ctx.beginPath();
    for (let x = sx + stepX; x < sx + sw; x += stepX) {
      ctx.moveTo(x, sy);
      ctx.lineTo(x, sy + sh);
    }
    for (let y = sy + stepY; y < sy + sh; y += stepY) {
      ctx.moveTo(sx, y);
      ctx.lineTo(sx + sw, y);
    }
    ctx.stroke();
  }

  private pendingLabel(node: WhiteboardNode): string {
    const pt = node.pending_task!;
    if (pt.status === "failed") return pt.error || this.labels.failed;
    switch (pt.action) {
      case "remove_bg":
        return this.labels.removingBg;
      case "upscale":
        return this.labels.upscaling;
      case "split_layers":
        return this.labels.splittingLayers;
      default:
        return this.labels.generating;
    }
  }

  private drawPendingTaskCard(
    ctx: CanvasRenderingContext2D,
    node: WhiteboardNode,
    sx: number,
    sy: number,
    sw: number,
    sh: number,
    cam: { x: number; y: number; zoom: number },
    nowMs: number,
    palette: ThemePalette
  ): void {
    const radius = Math.max(2, Math.min(12, 12 * cam.zoom));
    if (node.pending_task!.status !== "failed") {
      if (isLocalUploadPlaceholder(node)) {
        this.drawUploadLoadingCard(ctx, node, sx, sy, sw, sh, radius, nowMs);
        return;
      }
      this.drawSkeletonCard(
        ctx,
        node,
        null,
        sx,
        sy,
        sw,
        sh,
        radius,
        nowMs,
        palette,
        null,
        false
      );
      return;
    }

    ctx.save();
    roundRectPath(ctx, sx, sy, sw, sh, radius);
    ctx.fillStyle = palette.failedBg;
    ctx.fill();
    roundRectPath(
      ctx,
      sx + 0.25,
      sy + 0.25,
      Math.max(0, sw - 0.5),
      Math.max(0, sh - 0.5),
      radius
    );
    ctx.strokeStyle = palette.failedBorder;
    ctx.lineWidth = 0.5;
    ctx.stroke();

    const labelLayout = computeFailedCardLabelLayout(sw, sh);
    if (labelLayout.visible) {
      ctx.font = LABEL_FONT;
      ctx.textBaseline = "middle";
      ctx.textAlign = "center";
      ctx.fillStyle = palette.failedText;
      ctx.fillText(
        truncateText(ctx, this.pendingLabel(node), Math.max(24, sw - 20)),
        sx + sw * 0.5,
        sy + labelLayout.textZoneH * 0.5 + 0.5
      );
    }
    ctx.restore();
  }

  /**
   * Standard neutral upload loading card for drag-and-drop / clipboard paste:
   * - If the local preview image is already decoded in `lodCache`, draws the
   *   real image immediately at its true aspect ratio under a light scrim + thin spinner.
   * - Otherwise draws a subtle neutral card with a 1px border + centered thin spinner.
   * Never uses the AI image-generation skeleton shader.
   */
  private drawUploadLoadingCard(
    ctx: CanvasRenderingContext2D,
    node: WhiteboardNode,
    sx: number,
    sy: number,
    sw: number,
    sh: number,
    radius: number,
    nowMs: number
  ): void {
    const previewKey = node.asset.file_path || node.id;
    const desiredTier = selectLodTier(sw, sh, this.dpr);
    const previewEntry = this.lodCache.getBest(previewKey, desiredTier);
    if (!previewEntry && !this.lodCache.hasTier(previewKey, desiredTier)) {
      const localBlob = this.lodCache.getBlob(previewKey);
      if (localBlob) {
        this.lodCache.requestTier(
          previewKey,
          desiredTier,
          async () => localBlob,
          () => this.requestDraw()
        );
      }
    }

    ctx.save();
    if (previewEntry) {
      ctx.drawImage(previewEntry.image, sx, sy, sw, sh);
      ctx.fillStyle = "rgba(0, 0, 0, 0.22)";
      ctx.fillRect(sx, sy, sw, sh);
    } else {
      roundRectPath(ctx, sx, sy, sw, sh, radius);
      ctx.fillStyle = this.frameIsDark ? "#232528" : "#F5F5F7";
      ctx.fill();
      roundRectPath(
        ctx,
        sx + 0.5,
        sy + 0.5,
        Math.max(0, sw - 1),
        Math.max(0, sh - 1),
        radius
      );
      ctx.strokeStyle = this.frameIsDark
        ? "rgba(255, 255, 255, 0.10)"
        : "rgba(0, 0, 0, 0.08)";
      ctx.lineWidth = 1;
      ctx.stroke();
    }

    if (sw >= 32 && sh >= 32) {
      const cx = sx + sw * 0.5;
      const cy = sy + sh * 0.5;
      const r = Math.max(7, Math.min(11, Math.min(sw, sh) * 0.09));
      const angle = ((nowMs % 900) / 900) * Math.PI * 2;
      ctx.lineWidth = 1.75;
      ctx.lineCap = "round";
      ctx.beginPath();
      ctx.arc(cx, cy, r, 0, Math.PI * 2);
      ctx.strokeStyle = previewEntry
        ? "rgba(255, 255, 255, 0.28)"
        : this.frameIsDark
          ? "rgba(255, 255, 255, 0.14)"
          : "rgba(0, 0, 0, 0.10)";
      ctx.stroke();
      ctx.beginPath();
      ctx.arc(cx, cy, r, angle, angle + Math.PI * 1.35);
      ctx.strokeStyle = previewEntry
        ? "rgba(255, 255, 255, 0.92)"
        : this.frameIsDark
          ? "rgba(255, 255, 255, 0.65)"
          : "rgba(0, 0, 0, 0.45)";
      ctx.stroke();
    }
    ctx.restore();
  }

  /**
   * A reveal card: the finished image comes in through the skeleton shader's
   * refraction wave while the corner radius eases from the skeleton's to the
   * image's square edge. Before the image has decoded it keeps the loading look.
   */
  private drawRevealCard(
    ctx: CanvasRenderingContext2D,
    node: WhiteboardNode,
    entry: LodEntry | null,
    sx: number,
    sy: number,
    sw: number,
    sh: number,
    zoom: number,
    nowMs: number,
    reveal: Readonly<NodeRevealAnim>,
    palette: ThemePalette,
    isCroppingThis: boolean
  ): void {
    const raw = Math.min(1, Math.max(0, (nowMs - reveal.startMs) / reveal.durationMs));
    const eased = reveal.reducedMotion ? raw : revealEase(raw);
    const radius = Math.max(2, Math.min(12, 12 * zoom)) * (entry ? 1 - eased : 1);
    this.drawSkeletonCard(
      ctx,
      node,
      entry,
      sx,
      sy,
      sw,
      sh,
      radius,
      nowMs,
      palette,
      reveal,
      isCroppingThis
    );
  }

  /**
   * A running task's pure skeleton (no pill, dot, text or inner blocks) or a
   * reveal, drawn by the skeleton shader inside the card's rounded shape, with
   * the card's soft shadow and 0.5px hairline around it.
   */
  private drawSkeletonCard(
    ctx: CanvasRenderingContext2D,
    node: WhiteboardNode,
    entry: LodEntry | null,
    sx: number,
    sy: number,
    sw: number,
    sh: number,
    radius: number,
    nowMs: number,
    palette: ThemePalette,
    reveal: Readonly<NodeRevealAnim> | null,
    isCroppingThis: boolean
  ): void {
    ctx.save();
    if (sw >= 6 && sh >= 6) {
      ctx.save();
      ctx.shadowColor = palette.nodeShadow;
      ctx.shadowBlur = 4 * this.dpr;
      ctx.shadowOffsetY = 1 * this.dpr;
      roundRectPath(ctx, sx, sy, sw, sh, radius);
      ctx.fillStyle = palette.skeletonBase;
      ctx.fill();
      ctx.restore();
    }
    ctx.save();
    roundRectPath(ctx, sx, sy, sw, sh, radius);
    ctx.clip();
    const p = this.fillSkeletonParams(
      node,
      entry,
      sw,
      sh,
      nowMs,
      reveal,
      isCroppingThis
    );
    p.x = sx;
    p.y = sy;
    this.shader().draw(ctx, p);
    ctx.restore();

    roundRectPath(
      ctx,
      sx + 0.25,
      sy + 0.25,
      Math.max(0, sw - 0.5),
      Math.max(0, sh - 0.5),
      radius
    );
    ctx.strokeStyle = reveal ? palette.nodeHairline : palette.skeletonBorder;
    ctx.lineWidth = 0.5;
    ctx.stroke();
    ctx.restore();
  }

  private drawSelectionChrome(
    ctx: CanvasRenderingContext2D,
    allNodes: readonly WhiteboardNode[],
    cam: { x: number; y: number; zoom: number }
  ): void {
    const selectedIds = new Set(this.engine.getSelectedIds());
    const selected = this.engine.getActiveSelectionNodes();

    // Hover outline on unselected node
    const hoveredId = this.engine.getHoveredId();
    if (hoveredId && hoveredId !== this.hiddenNodeId && !selectedIds.has(hoveredId)) {
      const hovered = allNodes.find((n) => n.id === hoveredId);
      if (hovered) {
        const hsx = hovered.x * cam.zoom + cam.x;
        const hsy = hovered.y * cam.zoom + cam.y;
        ctx.strokeStyle = "rgba(13, 153, 255, 0.55)";
        ctx.lineWidth = 1;
        ctx.strokeRect(
          hsx + 0.5,
          hsy + 0.5,
          hovered.w * cam.zoom,
          hovered.h * cam.zoom
        );
      }
    }

    if (selected.length === 0) return;
    if (selected.some((n) => n.id === this.hiddenNodeId)) return;
    if (selected.length === 1 && this.engine.getNodeBirthAnim(selected[0]!.id)) {
      return;
    }

    const bounds = this.engine.getSelectionBounds();
    if (!bounds) return;

    const bx = bounds.x * cam.zoom + cam.x;
    const by = bounds.y * cam.zoom + cam.y;
    const bw = bounds.w * cam.zoom;
    const bh = bounds.h * cam.zoom;

    // Individual outlines for multi-select
    if (selected.length > 1) {
      ctx.strokeStyle = "rgba(13, 153, 255, 0.55)";
      ctx.lineWidth = 1;
      for (const n of selected) {
        ctx.strokeRect(
          n.x * cam.zoom + cam.x,
          n.y * cam.zoom + cam.y,
          n.w * cam.zoom,
          n.h * cam.zoom
        );
      }
    }

    // Primary #0D99FF 1.5px zoom-invariant frame
    ctx.strokeStyle = SELECTION_BLUE;
    ctx.lineWidth = 1.5;
    ctx.strokeRect(bx, by, bw, bh);

    // 4 square corner handles (8x8 screen px, white fill, 1.5px #0D99FF stroke, 1.5px radius)
    // Hovered or actively dragged handle gets subtle Figma-style +2px emphasis.
    const highlightedHandle =
      selected.length === 1
        ? (this.engine.getActiveResizeHandle() ?? this.engine.getHoveredResizeHandle())
        : null;
    const singleId = selected.length === 1 ? selected[0]!.id : null;
    const corners: Array<["nw" | "ne" | "sw" | "se", number, number]> = [
      ["nw", bx, by],
      ["ne", bx + bw, by],
      ["sw", bx, by + bh],
      ["se", bx + bw, by + bh],
    ];
    for (const [handleKey, cx, cy] of corners) {
      const emphasized =
        highlightedHandle !== null &&
        highlightedHandle.nodeId === singleId &&
        highlightedHandle.handle === handleKey;
      const size = emphasized ? HANDLE_SIZE + 2 : HANDLE_SIZE;
      const half = size * 0.5;
      roundRectPath(ctx, cx - half, cy - half, size, size, HANDLE_RADIUS);
      ctx.fillStyle = "#FFFFFF";
      ctx.fill();
      ctx.strokeStyle = SELECTION_BLUE;
      ctx.lineWidth = emphasized ? 2 : 1.5;
      ctx.stroke();
    }

    // Single-selection top header: [12px image icon] <title> ... <W> × <H>
    if (selected.length === 1) {
      const node = selected[0]!;
      const labelY = by - 11;
      const showDims = bw >= 140;

      let dimsWidth = 0;
      let dimsText = "";
      if (showDims) {
        const effW = isFullCrop(node.crop)
          ? Math.round(node.natural_w)
          : Math.max(1, Math.round(node.natural_w * (node.crop.u1 - node.crop.u0)));
        const effH = isFullCrop(node.crop)
          ? Math.round(node.natural_h)
          : Math.max(1, Math.round(node.natural_h * (node.crop.v1 - node.crop.v0)));
        dimsText = `${effW} × ${effH}`;
        ctx.font = DIM_FONT;
        dimsWidth = ctx.measureText(dimsText).width + 10;
        ctx.fillStyle = SELECTION_BLUE;
        ctx.textAlign = "right";
        ctx.textBaseline = "middle";
        ctx.fillText(dimsText, bx + bw, labelY);
      }

      // 12px media-kind icon on top-left (film/play for video, mountain for image)
      const iconSize = 12;
      const iconX = bx + 2;
      const iconY = labelY - iconSize * 0.5;
      if (node.kind === "video") {
        drawVideoGlyph(ctx, iconX, iconY, iconSize, SELECTION_BLUE);
      } else {
        drawImageGlyph(ctx, iconX, iconY, iconSize, SELECTION_BLUE);
      }

      // Smart-truncated title beside icon
      const titleX = iconX + iconSize + 5;
      const maxTitleW = Math.max(24, bw - (titleX - bx) - dimsWidth);
      ctx.font = LABEL_FONT;
      ctx.fillStyle = SELECTION_BLUE;
      ctx.textAlign = "left";
      ctx.textBaseline = "middle";
      const displayTitle = truncateText(
        ctx,
        whiteboardMediaTitle(node.title, node.kind),
        maxTitleW
      );
      ctx.fillText(displayTitle, titleX, labelY);
    }
  }

  private drawCropOverlay(
    ctx: CanvasRenderingContext2D,
    node: WhiteboardNode,
    crop: { u0: number; v0: number; u1: number; v1: number },
    cam: { x: number; y: number; zoom: number }
  ): void {
    const nx = node.x * cam.zoom + cam.x;
    const ny = node.y * cam.zoom + cam.y;
    const nw = node.w * cam.zoom;
    const nh = node.h * cam.zoom;

    const cx = nx + crop.u0 * nw;
    const cy = ny + crop.v0 * nh;
    const cw = (crop.u1 - crop.u0) * nw;
    const ch = (crop.v1 - crop.v0) * nh;

    ctx.save();
    // Dim outside crop rect
    ctx.fillStyle = "rgba(0, 0, 0, 0.48)";
    ctx.beginPath();
    ctx.rect(nx, ny, nw, nh);
    ctx.rect(cx, cy, cw, ch);
    ctx.fill("evenodd");

    // Rule-of-thirds grid
    ctx.strokeStyle = "rgba(255, 255, 255, 0.55)";
    ctx.lineWidth = 1;
    ctx.beginPath();
    ctx.moveTo(cx + cw / 3, cy);
    ctx.lineTo(cx + cw / 3, cy + ch);
    ctx.moveTo(cx + (2 * cw) / 3, cy);
    ctx.lineTo(cx + (2 * cw) / 3, cy + ch);
    ctx.moveTo(cx, cy + ch / 3);
    ctx.lineTo(cx + cw, cy + ch / 3);
    ctx.moveTo(cx, cy + (2 * ch) / 3);
    ctx.lineTo(cx + cw, cy + (2 * ch) / 3);
    ctx.stroke();

    // Crop border
    ctx.strokeStyle = "#FFFFFF";
    ctx.lineWidth = 1.5;
    ctx.strokeRect(cx, cy, cw, ch);

    // Corner handles
    const activeCropHandle =
      this.engine.getCropSession()?.activeHandle ?? this.engine.getHoveredCropHandle();
    const handlePts: Array<["nw" | "ne" | "sw" | "se", number, number]> = [
      ["nw", cx, cy],
      ["ne", cx + cw, cy],
      ["sw", cx, cy + ch],
      ["se", cx + cw, cy + ch],
    ];
    for (const [handleKey, hx, hy] of handlePts) {
      const emphasized = activeCropHandle === handleKey;
      const size = emphasized ? HANDLE_SIZE + 2 : HANDLE_SIZE;
      const half = size * 0.5;
      roundRectPath(ctx, hx - half, hy - half, size, size, HANDLE_RADIUS);
      ctx.fillStyle = "#FFFFFF";
      ctx.fill();
      ctx.strokeStyle = SELECTION_BLUE;
      ctx.lineWidth = emphasized ? 2 : 1.5;
      ctx.stroke();
    }
    ctx.restore();
  }

  private drawSnapGuides(
    ctx: CanvasRenderingContext2D,
    cam: { x: number; y: number; zoom: number }
  ): void {
    const guides = this.engine.getActiveGuides();
    if (guides.length === 0) return;

    ctx.save();
    ctx.strokeStyle = GUIDE_RED;
    ctx.lineWidth = 1;

    for (const g of guides) {
      ctx.beginPath();
      if (g.axis === "x") {
        const sx = g.position * cam.zoom + cam.x;
        const y0 = g.start * cam.zoom + cam.y;
        const y1 = g.end * cam.zoom + cam.y;
        ctx.moveTo(sx, y0);
        ctx.lineTo(sx, y1);
      } else {
        const sy = g.position * cam.zoom + cam.y;
        const x0 = g.start * cam.zoom + cam.x;
        const x1 = g.end * cam.zoom + cam.x;
        ctx.moveTo(x0, sy);
        ctx.lineTo(x1, sy);
      }
      ctx.stroke();

      // × contact marks (5px arms => 2.5px half-arm)
      for (const pt of g.crosses) {
        const px = pt.x * cam.zoom + cam.x;
        const py = pt.y * cam.zoom + cam.y;
        drawCrossMark(ctx, px, py, 2.5);
      }
    }
    ctx.restore();
  }

  private drawEqualSpacing(
    ctx: CanvasRenderingContext2D,
    cam: { x: number; y: number; zoom: number }
  ): void {
    const groups = this.engine.getActiveEqualSpacing();
    if (groups.length === 0) return;

    ctx.save();
    for (const group of groups) {
      for (const seg of group.segments) {
        const label = String(Math.round(seg.gap));
        ctx.strokeStyle = GUIDE_RED;
        ctx.lineWidth = 1;
        ctx.beginPath();
        if (group.axis === "x") {
          const x0 = seg.from * cam.zoom + cam.x;
          const x1 = seg.to * cam.zoom + cam.x;
          const y = seg.crossCoord * cam.zoom + cam.y;
          ctx.moveTo(x0, y);
          ctx.lineTo(x1, y);
          ctx.moveTo(x0, y - 4);
          ctx.lineTo(x0, y + 4);
          ctx.moveTo(x1, y - 4);
          ctx.lineTo(x1, y + 4);
          ctx.stroke();
          drawRedPill(ctx, (x0 + x1) * 0.5, y + 14, label);
        } else {
          const y0 = seg.from * cam.zoom + cam.y;
          const y1 = seg.to * cam.zoom + cam.y;
          const x = seg.crossCoord * cam.zoom + cam.x;
          ctx.moveTo(x, y0);
          ctx.lineTo(x, y1);
          ctx.moveTo(x - 4, y0);
          ctx.lineTo(x + 4, y0);
          ctx.moveTo(x - 4, y1);
          ctx.lineTo(x + 4, y1);
          ctx.stroke();
          drawRedPill(ctx, x + 20, (y0 + y1) * 0.5, label);
        }
      }
    }
    ctx.restore();
  }

  private drawAltDistances(
    ctx: CanvasRenderingContext2D,
    cam: { x: number; y: number; zoom: number }
  ): void {
    const distances = this.engine.getActiveAltDistances();
    if (distances.length === 0) return;

    ctx.save();
    for (const d of distances) {
      const label = String(Math.round(d.distance));
      // Dashed projection lines
      if (d.projections.length > 0) {
        ctx.save();
        ctx.strokeStyle = GUIDE_RED;
        ctx.lineWidth = 1;
        ctx.setLineDash([4, 3]);
        ctx.beginPath();
        for (const p of d.projections) {
          ctx.moveTo(p.x1 * cam.zoom + cam.x, p.y1 * cam.zoom + cam.y);
          ctx.lineTo(p.x2 * cam.zoom + cam.x, p.y2 * cam.zoom + cam.y);
        }
        ctx.stroke();
        ctx.restore();
      }

      // Solid measurement line
      ctx.strokeStyle = GUIDE_RED;
      ctx.lineWidth = 1;
      ctx.beginPath();
      if (d.axis === "x") {
        const x0 = d.from * cam.zoom + cam.x;
        const x1 = d.to * cam.zoom + cam.x;
        const y = d.crossCoord * cam.zoom + cam.y;
        ctx.moveTo(x0, y);
        ctx.lineTo(x1, y);
        ctx.stroke();
        drawRedPill(ctx, (x0 + x1) * 0.5, y - 14, label);
      } else {
        const y0 = d.from * cam.zoom + cam.y;
        const y1 = d.to * cam.zoom + cam.y;
        const x = d.crossCoord * cam.zoom + cam.x;
        ctx.moveTo(x, y0);
        ctx.lineTo(x, y1);
        ctx.stroke();
        drawRedPill(ctx, x + 22, (y0 + y1) * 0.5, label);
      }
    }
    ctx.restore();
  }
}

/** LOD cache key of a node's picture (a video's poster). */
function assetKeyOf(node: WhiteboardNode): string {
  if (node.kind === "video") {
    if (node.video?.poster_path) return node.video.poster_path;
    return localVideoPosterKey(node.asset.file_path || node.id);
  }
  return node.asset.file_path || node.id;
}

function roundRectPath(
  ctx: CanvasRenderingContext2D,
  x: number,
  y: number,
  w: number,
  h: number,
  r: number
): void {
  const rad = Math.min(r, w * 0.5, h * 0.5);
  ctx.beginPath();
  ctx.moveTo(x + rad, y);
  ctx.arcTo(x + w, y, x + w, y + h, rad);
  ctx.arcTo(x + w, y + h, x, y + h, rad);
  ctx.arcTo(x, y + h, x, y, rad);
  ctx.arcTo(x, y, x + w, y, rad);
  ctx.closePath();
}

function drawCrossMark(
  ctx: CanvasRenderingContext2D,
  x: number,
  y: number,
  half: number
): void {
  ctx.beginPath();
  ctx.moveTo(x - half, y - half);
  ctx.lineTo(x + half, y + half);
  ctx.moveTo(x + half, y - half);
  ctx.lineTo(x - half, y + half);
  ctx.stroke();
}

function drawRedPill(
  ctx: CanvasRenderingContext2D,
  cx: number,
  cy: number,
  text: string
): void {
  ctx.font = PILL_FONT;
  const textW = ctx.measureText(text).width;
  const padX = 5;
  const pillW = textW + padX * 2;
  const pillH = 18;
  roundRectPath(ctx, cx - pillW * 0.5, cy - pillH * 0.5, pillW, pillH, 4);
  ctx.fillStyle = GUIDE_RED;
  ctx.fill();
  ctx.fillStyle = "#FFFFFF";
  ctx.textAlign = "center";
  ctx.textBaseline = "middle";
  ctx.fillText(text, cx, cy + 0.5);
}

function drawImageGlyph(
  ctx: CanvasRenderingContext2D,
  x: number,
  y: number,
  size: number,
  color: string
): void {
  ctx.save();
  roundRectPath(ctx, x, y, size, size, 2);
  ctx.fillStyle = color;
  ctx.fill();
  // Inner mountain + sun cutout
  ctx.fillStyle = "#FFFFFF";
  ctx.beginPath();
  ctx.arc(x + size * 0.68, y + size * 0.34, size * 0.12, 0, Math.PI * 2);
  ctx.fill();
  ctx.beginPath();
  ctx.moveTo(x + size * 0.15, y + size * 0.82);
  ctx.lineTo(x + size * 0.42, y + size * 0.48);
  ctx.lineTo(x + size * 0.62, y + size * 0.7);
  ctx.lineTo(x + size * 0.74, y + size * 0.58);
  ctx.lineTo(x + size * 0.88, y + size * 0.82);
  ctx.closePath();
  ctx.fill();
  ctx.restore();
}

function drawVideoGlyph(
  ctx: CanvasRenderingContext2D,
  x: number,
  y: number,
  size: number,
  color: string
): void {
  ctx.save();
  roundRectPath(ctx, x, y, size, size, 2);
  ctx.fillStyle = color;
  ctx.fill();
  // Crisp white optically-centered play triangle cutout
  ctx.fillStyle = "#FFFFFF";
  ctx.beginPath();
  ctx.moveTo(x + size * 0.36, y + size * 0.25);
  ctx.lineTo(x + size * 0.78, y + size * 0.5);
  ctx.lineTo(x + size * 0.36, y + size * 0.75);
  ctx.closePath();
  ctx.fill();
  ctx.restore();
}

function truncateText(
  ctx: CanvasRenderingContext2D,
  text: string,
  maxWidth: number
): string {
  if (ctx.measureText(text).width <= maxWidth) return text;
  const ellipsis = "…";
  const ellipsisW = ctx.measureText(ellipsis).width;
  if (maxWidth <= ellipsisW) return ellipsis;
  let lo = 0;
  let hi = text.length;
  while (lo < hi) {
    const mid = Math.ceil((lo + hi) * 0.5);
    if (ctx.measureText(text.slice(0, mid)).width + ellipsisW <= maxWidth) {
      lo = mid;
    } else {
      hi = mid - 1;
    }
  }
  return `${text.slice(0, lo)}${ellipsis}`;
}
