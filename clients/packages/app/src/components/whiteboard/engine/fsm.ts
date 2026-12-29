/**
 * Dual-track 240Hz Whiteboard State Machine (FSM).
 *
 * Track 1 (Committed): `WhiteboardDocument` + command-based Undo/Redo stack.
 * Track 2 (Transient 240Hz): Camera, springs, pointer drag/resize/marquee/crop,
 *   live mid-drag Alt-duplicate toggle, snap guides, and Alt-hover distances.
 *
 * Zero React or DOM dependencies. 100% deterministic when given an injected clock.
 */

import {
  computeEnsurePairInViewCamera,
  createCameraSpring,
  evaluateCameraSpring,
  lockCenterOnResize,
  PAIR_REFRAME_DURATION_MS,
  panCamera,
  screenToWorld,
  zoomWheelAtPoint,
  type CameraSpring,
} from "./camera";
import { HlcClock, recordTombstones } from "./collab";
import {
  canReorderNodes as canReorderNodesInList,
  cloneBoard,
  cloneNode,
  computeReorderedNodeOrder,
  copyNodeField,
  createWhiteboardId,
  MAX_BOARD_NODES,
  MERGEABLE_NODE_FIELDS,
  MIN_CROP_SPAN,
  MIN_NODE_SIZE,
  nextZIndex,
  nodeFieldEqual,
  normalizeCanvasBackground,
  normalizeCrop,
  stampNodeMutation,
  type WhiteboardBackground,
  type WhiteboardCamera,
  type WhiteboardCanvasSettings,
  type WhiteboardCrop,
  type WhiteboardDocument,
  type WhiteboardNode,
  type WhiteboardReorderMode,
  type WorldRect,
} from "./schema";
import {
  computeAltDistances,
  computeDragSnap,
  computeResizeSnap,
  type DistanceMeasurement,
  type EqualSpacingGuide,
  type ResizeHandle,
  type SnapGuideLine,
} from "./snap";
import { SpatialGrid } from "./spatialGrid";

export type InteractionMode = "idle" | "pan" | "marquee" | "drag" | "resize" | "crop";

export type CropHandle = "nw" | "n" | "ne" | "e" | "se" | "s" | "sw" | "w" | "move";

export interface ModifierState {
  altKey: boolean;
  shiftKey: boolean;
  metaOrCtrlKey: boolean;
  spaceKey: boolean;
}

export interface WhiteboardNodeDelta {
  id: string;
  before: WhiteboardNode | null;
  after: WhiteboardNode | null;
}

export interface WhiteboardUndoCommand {
  label: string;
  deltas: WhiteboardNodeDelta[];
  beforeSelection: string[];
  afterSelection: string[];
}

export interface CropSession {
  nodeId: string;
  initialCrop: WhiteboardCrop;
  draftCrop: WhiteboardCrop;
  activeHandle: CropHandle | null;
  dragStartWorld: { x: number; y: number } | null;
  dragStartCrop: WhiteboardCrop | null;
}

interface DragSession {
  startWorld: { x: number; y: number };
  currentWorld: { x: number; y: number };
  originals: Map<string, { x: number; y: number; w: number; h: number }>;
  clones: WhiteboardNode[] | null;
  isCloning: boolean;
  moved: boolean;
}

interface ResizeSession {
  nodeId: string;
  handle: ResizeHandle;
  startWorld: { x: number; y: number };
  initialRect: WorldRect;
  aspectRatio: number;
  moved: boolean;
}

interface PanSession {
  lastScreen: { x: number; y: number };
}

interface MarqueeSession {
  startWorld: { x: number; y: number };
  currentWorld: { x: number; y: number };
  additive: boolean;
  baseSelection: Set<string>;
}

export interface WhiteboardEngineHooks {
  onRenderNeeded?: () => void;
  onDocumentCommitted?: (doc: WhiteboardDocument) => void;
  onUiStateChanged?: () => void;
  hlcClock?: HlcClock | undefined;
}

export const BIRTH_ANIM_DURATION_MS = 280;
/** The refraction wave that turns a finished task's skeleton into its image (`skeletonShader.ts`). */
export const REVEAL_ANIM_DURATION_MS = 1150;
export const REDUCED_MOTION_FADE_MS = 120;
/** With Reduce Motion the reveal is a plain crossfade of this length. */
export const REVEAL_REDUCED_MOTION_FADE_MS = 180;

export interface NodeBirthAnim {
  sourceId: string;
  fromX: number;
  fromY: number;
  startMs: number;
  durationMs: number;
  reducedMotion: boolean;
}

export interface NodeRevealAnim {
  startMs: number;
  durationMs: number;
  reducedMotion: boolean;
}

const MAX_UNDO_STACK = 100;
const HANDLE_HIT_RADIUS_PX = 9;

export class WhiteboardEngine {
  private doc: WhiteboardDocument;
  private camera: WhiteboardCamera;
  private activeSpring: CameraSpring | null = null;
  /** In-memory composite animations (never written to `.cboard.json`). */
  private birthAnims = new Map<string, NodeBirthAnim>();
  private revealAnims = new Map<string, NodeRevealAnim>();
  private viewportW = 800;
  private viewportH = 600;

  private readonly grid = new SpatialGrid();
  private mode: InteractionMode = "idle";
  private selectedIds = new Set<string>();
  /** A background drawn but not saved (a color picker being dragged). */
  private backgroundPreview: WhiteboardBackground | null = null;
  private hoveredId: string | null = null;
  private hoveredResizeHandle: { nodeId: string; handle: ResizeHandle } | null = null;
  private hoveredCropHandle: CropHandle | null = null;
  private modifiers: ModifierState = {
    altKey: false,
    shiftKey: false,
    metaOrCtrlKey: false,
    spaceKey: false,
  };

  private dragSession: DragSession | null = null;
  private resizeSession: ResizeSession | null = null;
  private panSession: PanSession | null = null;
  private marqueeSession: MarqueeSession | null = null;
  private cropSession: CropSession | null = null;

  private activeGuides: SnapGuideLine[] = [];
  private activeEqualSpacing: EqualSpacingGuide[] = [];
  private activeAltDistances: DistanceMeasurement[] = [];

  private undoStack: WhiteboardUndoCommand[] = [];
  private redoStack: WhiteboardUndoCommand[] = [];
  private lastDuplicateDelta: { dx: number; dy: number } | null = null;
  private idSeq = 1;
  private hlcClock: HlcClock;
  private readonly hooks: WhiteboardEngineHooks;

  constructor(initialDoc: WhiteboardDocument, hooks: WhiteboardEngineHooks = {}) {
    this.doc = cloneBoard(initialDoc);
    this.camera = { ...this.doc.camera };
    this.hooks = hooks;
    this.hlcClock = hooks.hlcClock ?? new HlcClock("local");
    this.observeDocumentHlcs(this.doc);
    this.grid.rebuild(this.doc.nodes);
  }

  getHlcClock(): HlcClock {
    return this.hlcClock;
  }

  setHlcClock(clock: HlcClock): void {
    this.hlcClock = clock;
    this.observeDocumentHlcs(this.doc);
  }

  private observeDocumentHlcs(doc: WhiteboardDocument): void {
    const now = doc.updated_at_ms || 0;
    for (const node of doc.nodes) {
      if (node.hlc) this.hlcClock.observe(node.hlc, now);
      if (node.field_hlcs) {
        for (const fh of Object.values(node.field_hlcs)) {
          this.hlcClock.observe(fh, now);
        }
      }
    }
    if (doc.tombstones) {
      for (const tomb of Object.values(doc.tombstones)) {
        this.hlcClock.observe(tomb.hlc, now);
      }
    }
  }

  // ---------------------------------------------------------------------------
  // Getters
  // ---------------------------------------------------------------------------

  getDocument(): WhiteboardDocument {
    return this.doc;
  }

  getCamera(): WhiteboardCamera {
    return this.camera;
  }

  getMode(): InteractionMode {
    return this.mode;
  }

  getSelectedIds(): readonly string[] {
    return [...this.selectedIds];
  }

  getSelectedNodes(): WhiteboardNode[] {
    if (this.selectedIds.size === 0) return [];
    const nodes = this.getRenderNodes();
    return nodes.filter((n) => this.selectedIds.has(n.id));
  }

  /** Hit-tests the topmost live node under `(screenX, screenY)` via the spatial grid. */
  hitTestNodeAtScreen(screenX: number, screenY: number): WhiteboardNode | null {
    const world = screenToWorld(this.camera, screenX, screenY);
    return this.grid.hitTest(world.x, world.y);
  }

  /**
   * Returns the active nodes being manipulated for selection chrome:
   * during Alt+Drag cloning returns the live clone previews, otherwise selected nodes.
   */
  getActiveSelectionNodes(): WhiteboardNode[] {
    if (this.dragSession?.isCloning && this.dragSession.clones) {
      return this.dragSession.clones;
    }
    return this.getSelectedNodes();
  }

  setBoardTitle(title: string, nowMs: number): void {
    const trimmed = title.trim();
    if (!trimmed || trimmed === this.doc.title) return;
    this.doc = {
      ...this.doc,
      title: trimmed,
      updated_at_ms: nowMs,
    };
    this.hooks.onDocumentCommitted?.(this.doc);
    this.hooks.onUiStateChanged?.();
  }

  /** The canvas settings as drawn: the board's, with a background preview on top. */
  getCanvasSettings(): Readonly<WhiteboardCanvasSettings> {
    if (this.backgroundPreview === null) return this.doc.canvas;
    return { ...this.doc.canvas, background: this.backgroundPreview };
  }

  /**
   * Draws `background` without saving it, for a color picker being dragged;
   * `null` drops the preview. `setCanvasBackground` saves and drops it.
   */
  previewCanvasBackground(background: string | null): void {
    const next = background === null ? null : normalizeCanvasBackground(background);
    if (next === this.backgroundPreview) return;
    this.backgroundPreview = next;
    this.hooks.onRenderNeeded?.();
  }

  /** Changes the canvas background (preset key or `#RRGGBB`), redraws, and saves. */
  setCanvasBackground(background: string, nowMs: number): void {
    const next = normalizeCanvasBackground(background);
    const hadPreview = this.backgroundPreview !== null;
    this.backgroundPreview = null;
    if (next === this.doc.canvas.background) {
      if (hadPreview) this.hooks.onRenderNeeded?.();
      return;
    }
    this.commitCanvasSettings({ ...this.doc.canvas, background: next }, nowMs);
  }

  /** Shows or hides the dot grid, redraws, and saves. */
  setShowGrid(show: boolean, nowMs: number): void {
    if (show === this.doc.canvas.show_grid) return;
    this.commitCanvasSettings({ ...this.doc.canvas, show_grid: show }, nowMs);
  }

  private commitCanvasSettings(canvas: WhiteboardCanvasSettings, nowMs: number): void {
    this.doc = { ...this.doc, canvas, updated_at_ms: nowMs };
    this.hooks.onDocumentCommitted?.(this.doc);
    this.hooks.onRenderNeeded?.();
    this.hooks.onUiStateChanged?.();
  }

  getHoveredId(): string | null {
    return this.hoveredId;
  }

  getHoveredResizeHandle(): Readonly<{ nodeId: string; handle: ResizeHandle }> | null {
    return this.hoveredResizeHandle;
  }

  getActiveResizeHandle(): Readonly<{ nodeId: string; handle: ResizeHandle }> | null {
    if (!this.resizeSession) return null;
    return { nodeId: this.resizeSession.nodeId, handle: this.resizeSession.handle };
  }

  getHoveredCropHandle(): CropHandle | null {
    return this.hoveredCropHandle;
  }

  /**
   * Computes the Figma-aligned CSS cursor for the current pointer screen
   * position without triggering any React state update.
   */
  getCursorAt(screenX: number, screenY: number, readOnly = false): string {
    if (this.mode === "pan") return "grabbing";
    if (this.isCloningDrag()) return "copy";
    if (this.modifiers.spaceKey) return "grab";
    if (!readOnly) {
      if (this.mode === "crop" && this.cropSession) {
        const handle =
          this.cropSession.activeHandle ?? this.hitTestCropHandle(screenX, screenY);
        switch (handle) {
          case "nw":
          case "se":
            return "nwse-resize";
          case "ne":
          case "sw":
            return "nesw-resize";
          case "n":
          case "s":
            return "ns-resize";
          case "e":
          case "w":
            return "ew-resize";
          case "move":
            return "move";
          default:
            return "default";
        }
      }
      if (this.mode === "resize" && this.resizeSession) {
        return this.resizeSession.handle === "nw" || this.resizeSession.handle === "se"
          ? "nwse-resize"
          : "nesw-resize";
      }
      if (this.mode === "idle") {
        const hit = this.hitTestResizeHandle(screenX, screenY);
        if (hit) {
          return hit.handle === "nw" || hit.handle === "se"
            ? "nwse-resize"
            : "nesw-resize";
        }
      }
    }
    return "default";
  }

  /** The pointer left the canvas: nothing is hovered any more. */
  clearHover(): void {
    const hadHover =
      this.hoveredId !== null ||
      this.hoveredResizeHandle !== null ||
      this.hoveredCropHandle !== null;
    if (!hadHover) return;
    this.hoveredId = null;
    this.hoveredResizeHandle = null;
    this.hoveredCropHandle = null;
    this.recomputeAltDistances();
    this.hooks.onRenderNeeded?.();
  }

  getModifiers(): Readonly<ModifierState> {
    return this.modifiers;
  }

  getActiveGuides(): readonly SnapGuideLine[] {
    return this.activeGuides;
  }

  getActiveEqualSpacing(): readonly EqualSpacingGuide[] {
    return this.activeEqualSpacing;
  }

  getActiveAltDistances(): readonly DistanceMeasurement[] {
    return this.activeAltDistances;
  }

  getMarqueeRect(): WorldRect | null {
    if (!this.marqueeSession) return null;
    const { startWorld, currentWorld } = this.marqueeSession;
    return {
      x: Math.min(startWorld.x, currentWorld.x),
      y: Math.min(startWorld.y, currentWorld.y),
      w: Math.abs(currentWorld.x - startWorld.x),
      h: Math.abs(currentWorld.y - startWorld.y),
    };
  }

  getCropSession(): Readonly<CropSession> | null {
    return this.cropSession;
  }

  getUndoDepth(): number {
    return this.undoStack.length;
  }

  getRedoDepth(): number {
    return this.redoStack.length;
  }

  canUndo(): boolean {
    return this.undoStack.length > 0;
  }

  canRedo(): boolean {
    return this.redoStack.length > 0;
  }

  isAnimating(): boolean {
    return (
      this.activeSpring !== null ||
      this.birthAnims.size > 0 ||
      this.revealAnims.size > 0 ||
      this.doc.nodes.some((n) => n.pending_task?.status === "running")
    );
  }

  getNodeBirthAnim(nodeId: string): Readonly<NodeBirthAnim> | undefined {
    return this.birthAnims.get(nodeId);
  }

  getNodeRevealAnim(nodeId: string): Readonly<NodeRevealAnim> | undefined {
    return this.revealAnims.get(nodeId);
  }

  startNodeBirthAnimation(
    nodeId: string,
    source: WorldRect & { id: string },
    nowMs: number,
    reducedMotion = false
  ): void {
    this.birthAnims.set(nodeId, {
      sourceId: source.id,
      fromX: source.x + source.w * 0.65,
      fromY: source.y,
      startMs: nowMs,
      durationMs: reducedMotion ? REDUCED_MOTION_FADE_MS : BIRTH_ANIM_DURATION_MS,
      reducedMotion,
    });
    this.hooks.onRenderNeeded?.();
  }

  startNodeRevealAnimation(nodeId: string, nowMs: number, reducedMotion = false): void {
    this.birthAnims.delete(nodeId);
    this.revealAnims.set(nodeId, {
      startMs: nowMs,
      durationMs: reducedMotion
        ? REVEAL_REDUCED_MOTION_FADE_MS
        : REVEAL_ANIM_DURATION_MS,
      reducedMotion,
    });
    this.hooks.onRenderNeeded?.();
  }

  isCloningDrag(): boolean {
    return this.mode === "drag" && Boolean(this.dragSession?.isCloning);
  }

  /**
   * Returns all nodes to draw in the current frame, including live Alt-drag
   * clone previews when cloning mid-drag.
   */
  getRenderNodes(): WhiteboardNode[] {
    if (this.dragSession?.isCloning && this.dragSession.clones) {
      return [...this.doc.nodes, ...this.dragSession.clones];
    }
    return this.doc.nodes;
  }

  /**
   * Computes the union world bounding box of currently selected nodes (or
   * active clone previews during Alt-drag).
   */
  getSelectionBounds(): WorldRect | null {
    const nodes =
      this.dragSession?.isCloning && this.dragSession.clones
        ? this.dragSession.clones
        : this.getSelectedNodes();
    if (nodes.length === 0) return null;
    let minX = Infinity;
    let minY = Infinity;
    let maxX = -Infinity;
    let maxY = -Infinity;
    for (const n of nodes) {
      if (n.x < minX) minX = n.x;
      if (n.y < minY) minY = n.y;
      if (n.x + n.w > maxX) maxX = n.x + n.w;
      if (n.y + n.h > maxY) maxY = n.y + n.h;
    }
    return { x: minX, y: minY, w: maxX - minX, h: maxY - minY };
  }

  // ---------------------------------------------------------------------------
  // Document & Viewport Synchronization
  // ---------------------------------------------------------------------------

  replaceDocument(nextDoc: WhiteboardDocument, preserveCamera = true): void {
    const cam = preserveCamera ? { ...this.camera } : { ...nextDoc.camera };
    this.doc = cloneBoard(nextDoc);
    this.camera = cam;
    this.doc.camera = { ...cam };
    this.observeDocumentHlcs(this.doc);
    this.grid.rebuild(this.doc.nodes);
    // Prune selection and transient animations of deleted nodes
    const validIds = new Set(this.doc.nodes.map((n) => n.id));
    for (const id of this.selectedIds) {
      if (!validIds.has(id)) this.selectedIds.delete(id);
    }
    this.birthAnims.clear();
    this.revealAnims.clear();
    this.hooks.onRenderNeeded?.();
    this.hooks.onUiStateChanged?.();
  }

  setViewportSize(width: number, height: number): void {
    if (
      !Number.isFinite(width) ||
      !Number.isFinite(height) ||
      width <= 0 ||
      height <= 0
    ) {
      return;
    }
    if (this.viewportW === width && this.viewportH === height) return;
    this.camera = lockCenterOnResize(
      this.camera,
      this.viewportW,
      width,
      this.viewportH,
      height
    );
    this.doc.camera = { ...this.camera };
    // A spring under way ends at the same place of the resized viewport, not of
    // the old one: a sidebar that opens while the camera moves resizes it.
    if (this.activeSpring) {
      const shift = (camera: WhiteboardCamera) =>
        lockCenterOnResize(camera, this.viewportW, width, this.viewportH, height);
      this.activeSpring = {
        ...this.activeSpring,
        from: shift(this.activeSpring.from),
        to: shift(this.activeSpring.to),
      };
    }
    this.viewportW = width;
    this.viewportH = height;
    this.hooks.onRenderNeeded?.();
  }

  startCameraSpringTo(target: WhiteboardCamera, nowMs: number, durationMs = 220): void {
    this.activeSpring = createCameraSpring(this.camera, target, nowMs, durationMs);
    this.hooks.onRenderNeeded?.();
  }

  /**
   * Ensures `newNode` is cleanly inside the safe viewport rect when born from
   * `source` (never called on async completion). Does nothing if `newNode` is
   * already completely visible inside the safe rect.
   */
  ensurePairInView(
    source: WorldRect,
    newNode: WorldRect,
    nowMs: number,
    reducedMotion = false,
    bottomInsetPx = 0
  ): boolean {
    const target = computeEnsurePairInViewCamera(
      this.camera,
      source,
      newNode,
      this.viewportW,
      this.viewportH,
      bottomInsetPx
    );
    if (!target) return false;
    this.glideCameraTo(target, nowMs, reducedMotion);
    return true;
  }

  /**
   * Moves the camera to `target` on the interruptible spring, or at once with
   * Reduce Motion. Wheel, pinch and canvas drags stop it (`interruptSpring`).
   */
  glideCameraTo(
    target: WhiteboardCamera,
    nowMs: number,
    reducedMotion = false,
    durationMs = PAIR_REFRAME_DURATION_MS
  ): void {
    if (reducedMotion) {
      this.activeSpring = null;
      this.camera = { ...target };
      this.doc.camera = { ...target };
      this.hooks.onRenderNeeded?.();
      return;
    }
    this.startCameraSpringTo(target, nowMs, durationMs);
  }

  /** Where the camera comes to rest: its spring's end, or where it is. */
  getRestingCamera(): WhiteboardCamera {
    return this.activeSpring ? this.activeSpring.to : this.camera;
  }

  isCameraMoving(): boolean {
    return this.activeSpring !== null;
  }

  /**
   * True while the camera rests at `target` or its spring still heads there:
   * nothing else (a wheel, a pan, another spring, a resize) moved it since.
   */
  isCameraHeadingTo(target: WhiteboardCamera): boolean {
    const end = this.getRestingCamera();
    const eps = 1e-3;
    return (
      Math.abs(end.x - target.x) <= eps &&
      Math.abs(end.y - target.y) <= eps &&
      Math.abs(end.zoom - target.zoom) <= 1e-6
    );
  }

  /**
   * Advances any analytical camera spring and prunes finished composite
   * animations for the current timestamp `nowMs`.
   * Returns `true` if the camera or transient animation state changed.
   */
  tick(nowMs: number): boolean {
    let changed = false;
    if (this.activeSpring) {
      const { camera, done } = evaluateCameraSpring(this.activeSpring, nowMs);
      this.camera = camera;
      this.doc.camera = { ...camera };
      if (done) {
        this.activeSpring = null;
      }
      changed = true;
    }
    for (const [id, anim] of this.birthAnims) {
      if (nowMs - anim.startMs >= anim.durationMs) {
        this.birthAnims.delete(id);
        changed = true;
      }
    }
    for (const [id, anim] of this.revealAnims) {
      if (nowMs - anim.startMs >= anim.durationMs) {
        this.revealAnims.delete(id);
        changed = true;
      }
    }
    return changed;
  }

  interruptSpring(): void {
    if (this.activeSpring) {
      this.activeSpring = null;
    }
  }

  // ---------------------------------------------------------------------------
  // Wheel / Pinch / Modifiers
  // ---------------------------------------------------------------------------

  handleWheel(
    screenX: number,
    screenY: number,
    deltaX: number,
    deltaY: number,
    isZoomGesture: boolean
  ): void {
    if (
      !Number.isFinite(screenX) ||
      !Number.isFinite(screenY) ||
      !Number.isFinite(deltaX) ||
      !Number.isFinite(deltaY)
    ) {
      return;
    }
    // Frame-0 interruptible spring
    this.interruptSpring();

    if (isZoomGesture) {
      this.camera = zoomWheelAtPoint(this.camera, screenX, screenY, deltaY);
    } else {
      // 1:1 trackpad pan
      this.camera = panCamera(this.camera, -deltaX, -deltaY);
    }
    this.doc.camera = { ...this.camera };
    this.hooks.onRenderNeeded?.();
  }

  setModifiers(next: Partial<ModifierState>, nowMs = 0): void {
    const prevAlt = this.modifiers.altKey;
    const prevMeta = this.modifiers.metaOrCtrlKey;
    this.modifiers = { ...this.modifiers, ...next };

    // Live mid-drag Alt toggle without requiring pointer movement!
    if (this.mode === "drag" && this.dragSession) {
      if (this.modifiers.altKey !== prevAlt) {
        this.applyAltDragToggle(this.modifiers.altKey, nowMs);
      } else if (this.modifiers.metaOrCtrlKey !== prevMeta) {
        this.updateDragPositions();
      }
      this.hooks.onRenderNeeded?.();
      return;
    }

    // Update Alt-hover distance measurements when idle
    if (this.mode === "idle") {
      this.recomputeAltDistances();
      this.hooks.onRenderNeeded?.();
    }
  }

  handleWindowBlur(): void {
    const hadAlt = this.modifiers.altKey;
    this.modifiers = {
      altKey: false,
      shiftKey: false,
      metaOrCtrlKey: false,
      spaceKey: false,
    };
    if (this.mode === "drag" && this.dragSession && hadAlt) {
      this.applyAltDragToggle(false, 0);
    }
    this.activeAltDistances = [];
    this.hooks.onRenderNeeded?.();
  }

  // ---------------------------------------------------------------------------
  // Pointer Interactions
  // ---------------------------------------------------------------------------

  hitTestResizeHandle(
    screenX: number,
    screenY: number
  ): {
    nodeId: string;
    handle: ResizeHandle;
  } | null {
    if (this.selectedIds.size !== 1) return null;
    const id = [...this.selectedIds][0]!;
    const node = this.doc.nodes.find((n) => n.id === id);
    if (!node || node.locked) return null;

    const corners: Array<{ handle: ResizeHandle; wx: number; wy: number }> = [
      { handle: "nw", wx: node.x, wy: node.y },
      { handle: "ne", wx: node.x + node.w, wy: node.y },
      { handle: "sw", wx: node.x, wy: node.y + node.h },
      { handle: "se", wx: node.x + node.w, wy: node.y + node.h },
    ];
    for (const c of corners) {
      const sx = c.wx * this.camera.zoom + this.camera.x;
      const sy = c.wy * this.camera.zoom + this.camera.y;
      if (
        Math.abs(screenX - sx) <= HANDLE_HIT_RADIUS_PX &&
        Math.abs(screenY - sy) <= HANDLE_HIT_RADIUS_PX
      ) {
        return { nodeId: node.id, handle: c.handle };
      }
    }
    return null;
  }

  hitTestCropHandle(screenX: number, screenY: number): CropHandle | null {
    if (!this.cropSession) return null;
    const node = this.doc.nodes.find((n) => n.id === this.cropSession!.nodeId);
    if (!node) return null;
    const c = this.cropSession.draftCrop;
    const x0 = (node.x + c.u0 * node.w) * this.camera.zoom + this.camera.x;
    const y0 = (node.y + c.v0 * node.h) * this.camera.zoom + this.camera.y;
    const x1 = (node.x + c.u1 * node.w) * this.camera.zoom + this.camera.x;
    const y1 = (node.y + c.v1 * node.h) * this.camera.zoom + this.camera.y;
    const mx = (x0 + x1) * 0.5;
    const my = (y0 + y1) * 0.5;
    const r = 10;

    const pts: Array<[CropHandle, number, number]> = [
      ["nw", x0, y0],
      ["ne", x1, y0],
      ["sw", x0, y1],
      ["se", x1, y1],
      ["n", mx, y0],
      ["s", mx, y1],
      ["w", x0, my],
      ["e", x1, my],
    ];
    for (const [handle, hx, hy] of pts) {
      if (Math.abs(screenX - hx) <= r && Math.abs(screenY - hy) <= r) {
        return handle;
      }
    }
    if (screenX >= x0 && screenX <= x1 && screenY >= y0 && screenY <= y1) {
      return "move";
    }
    return null;
  }

  handlePointerDown(
    screenX: number,
    screenY: number,
    options: {
      button?: number;
      shiftKey?: boolean;
      altKey?: boolean;
      metaOrCtrlKey?: boolean;
      nowMs?: number;
      readOnly?: boolean;
    } = {}
  ): void {
    if (!Number.isFinite(screenX) || !Number.isFinite(screenY)) return;
    this.interruptSpring();

    const button = options.button ?? 0;
    const shiftKey = options.shiftKey ?? this.modifiers.shiftKey;
    const altKey = options.altKey ?? this.modifiers.altKey;
    const metaOrCtrlKey = options.metaOrCtrlKey ?? this.modifiers.metaOrCtrlKey;
    const nowMs = options.nowMs ?? 0;
    const isReadOnly = options.readOnly === true;
    this.modifiers = { ...this.modifiers, shiftKey, altKey, metaOrCtrlKey };

    // Middle mouse or Space + Left mouse => Pan
    if (button === 1 || (button === 0 && this.modifiers.spaceKey)) {
      this.mode = "pan";
      this.panSession = { lastScreen: { x: screenX, y: screenY } };
      this.hooks.onRenderNeeded?.();
      return;
    }

    if (button !== 0) return;

    const world = screenToWorld(this.camera, screenX, screenY);

    // Active crop mode takes precedence (never mutates when readOnly)
    if (this.mode === "crop" && this.cropSession) {
      if (isReadOnly) {
        this.cancelCrop();
        return;
      }
      const cropHandle = this.hitTestCropHandle(screenX, screenY);
      if (cropHandle) {
        this.cropSession = {
          ...this.cropSession,
          activeHandle: cropHandle,
          dragStartWorld: world,
          dragStartCrop: { ...this.cropSession.draftCrop },
        };
      } else {
        // Clicked outside crop rect -> commit crop
        this.commitCrop(nowMs);
      }
      this.hooks.onRenderNeeded?.();
      return;
    }

    // 1. Check resize handles on single selection (disabled in read-only mode)
    const resizeHit = isReadOnly ? null : this.hitTestResizeHandle(screenX, screenY);
    if (resizeHit) {
      const node = this.doc.nodes.find((n) => n.id === resizeHit.nodeId);
      if (node) {
        this.mode = "resize";
        this.resizeSession = {
          nodeId: node.id,
          handle: resizeHit.handle,
          startWorld: world,
          initialRect: { x: node.x, y: node.y, w: node.w, h: node.h },
          aspectRatio: node.w / Math.max(1, node.h),
          moved: false,
        };
        this.activeAltDistances = [];
        this.hooks.onRenderNeeded?.();
        return;
      }
    }

    // 2. Hit test nodes via SpatialGrid
    const hit = this.grid.hitTest(world.x, world.y);
    if (hit) {
      if (shiftKey) {
        if (this.selectedIds.has(hit.id)) {
          this.selectedIds.delete(hit.id);
        } else {
          this.selectedIds.add(hit.id);
        }
      } else if (!this.selectedIds.has(hit.id)) {
        this.selectedIds = new Set([hit.id]);
      }

      if (isReadOnly) {
        this.activeAltDistances = [];
        this.hooks.onRenderNeeded?.();
        this.hooks.onUiStateChanged?.();
        return;
      }

      // Start drag if at least one selected node is unlocked
      const originals = new Map<
        string,
        { x: number; y: number; w: number; h: number }
      >();
      for (const n of this.doc.nodes) {
        if (this.selectedIds.has(n.id) && !n.locked) {
          originals.set(n.id, { x: n.x, y: n.y, w: n.w, h: n.h });
        }
      }
      if (originals.size > 0) {
        this.mode = "drag";
        this.dragSession = {
          startWorld: world,
          currentWorld: world,
          originals,
          clones: null,
          isCloning: false,
          moved: false,
        };
        if (altKey) {
          this.applyAltDragToggle(true, nowMs);
        }
      }
      this.activeAltDistances = [];
      this.hooks.onRenderNeeded?.();
      this.hooks.onUiStateChanged?.();
      return;
    }

    // 3. Empty canvas => start marquee selection
    if (!shiftKey) {
      this.selectedIds.clear();
    }
    this.mode = "marquee";
    this.marqueeSession = {
      startWorld: world,
      currentWorld: world,
      additive: shiftKey,
      baseSelection: new Set(this.selectedIds),
    };
    this.activeAltDistances = [];
    this.hooks.onRenderNeeded?.();
    this.hooks.onUiStateChanged?.();
  }

  handlePointerMove(
    screenX: number,
    screenY: number,
    options: {
      shiftKey?: boolean;
      altKey?: boolean;
      metaOrCtrlKey?: boolean;
      nowMs?: number;
      readOnly?: boolean;
    } = {}
  ): void {
    if (!Number.isFinite(screenX) || !Number.isFinite(screenY)) return;
    if (options.shiftKey !== undefined) this.modifiers.shiftKey = options.shiftKey;
    if (options.metaOrCtrlKey !== undefined) {
      this.modifiers.metaOrCtrlKey = options.metaOrCtrlKey;
    }
    if (options.altKey !== undefined && options.altKey !== this.modifiers.altKey) {
      this.setModifiers({ altKey: options.altKey }, options.nowMs ?? 0);
    }

    if (this.mode === "pan" && this.panSession) {
      const dx = screenX - this.panSession.lastScreen.x;
      const dy = screenY - this.panSession.lastScreen.y;
      this.panSession.lastScreen = { x: screenX, y: screenY };
      this.camera = panCamera(this.camera, dx, dy);
      this.doc.camera = { ...this.camera };
      this.hooks.onRenderNeeded?.();
      return;
    }

    const world = screenToWorld(this.camera, screenX, screenY);

    if (this.mode === "drag" && this.dragSession) {
      this.dragSession.currentWorld = world;
      this.updateDragPositions();
      this.hooks.onRenderNeeded?.();
      return;
    }

    if (this.mode === "resize" && this.resizeSession) {
      this.updateResize(world);
      this.hooks.onRenderNeeded?.();
      return;
    }

    if (this.mode === "marquee" && this.marqueeSession) {
      this.marqueeSession.currentWorld = world;
      const rect = this.getMarqueeRect()!;
      const hits = this.grid.queryRect(rect);
      const nextSel = this.marqueeSession.additive
        ? new Set(this.marqueeSession.baseSelection)
        : new Set<string>();
      for (const n of hits) nextSel.add(n.id);
      this.selectedIds = nextSel;
      this.hooks.onRenderNeeded?.();
      return;
    }

    if (this.mode === "crop" && this.cropSession) {
      if (this.cropSession.activeHandle) {
        this.updateCropDrag(world);
        this.hooks.onRenderNeeded?.();
        return;
      }
      const nextCropHandle = options.readOnly
        ? null
        : this.hitTestCropHandle(screenX, screenY);
      if (nextCropHandle !== this.hoveredCropHandle) {
        this.hoveredCropHandle = nextCropHandle;
        this.hooks.onRenderNeeded?.();
      }
      return;
    }

    // Idle hover + handle hover + Alt distance measurement (canvas-only redraw, zero React re-render)
    const nextResizeHandle = options.readOnly
      ? null
      : this.hitTestResizeHandle(screenX, screenY);
    const resizeHandleChanged =
      nextResizeHandle?.nodeId !== this.hoveredResizeHandle?.nodeId ||
      nextResizeHandle?.handle !== this.hoveredResizeHandle?.handle;
    const cropHandleChanged = this.hoveredCropHandle !== null;
    this.hoveredResizeHandle = nextResizeHandle;
    this.hoveredCropHandle = null;

    const hit = this.grid.hitTest(world.x, world.y);
    const nextHover = hit ? hit.id : null;
    if (nextHover !== this.hoveredId) {
      this.hoveredId = nextHover;
      this.recomputeAltDistances();
      this.hooks.onRenderNeeded?.();
    } else if (this.modifiers.altKey) {
      this.recomputeAltDistances();
      this.hooks.onRenderNeeded?.();
    } else if (resizeHandleChanged || cropHandleChanged) {
      this.hooks.onRenderNeeded?.();
    }
  }

  handlePointerUp(nowMs = 0): void {
    if (this.mode === "pan") {
      this.mode = "idle";
      this.panSession = null;
      this.hooks.onRenderNeeded?.();
      // Back to idle: the selection chrome (toolbar) shows again.
      this.hooks.onUiStateChanged?.();
      return;
    }

    if (this.mode === "marquee") {
      this.mode = "idle";
      this.marqueeSession = null;
      this.hooks.onRenderNeeded?.();
      this.hooks.onUiStateChanged?.();
      return;
    }

    if (this.mode === "crop" && this.cropSession) {
      this.cropSession = {
        ...this.cropSession,
        activeHandle: null,
        dragStartWorld: null,
        dragStartCrop: null,
      };
      this.hooks.onRenderNeeded?.();
      return;
    }

    if (this.mode === "drag" && this.dragSession) {
      const session = this.dragSession;
      this.dragSession = null;
      this.mode = "idle";
      this.activeGuides = [];
      this.activeEqualSpacing = [];

      if (session.isCloning && session.clones && session.clones.length > 0) {
        // Restore originals (already at start) and commit clones as ONE Undo command.
        const beforeNodes = this.doc.nodes.map(cloneNode);
        const beforeSelection = [...this.selectedIds];
        let z = nextZIndex(this.doc.nodes);
        const committedClones = session.clones.map((c) => ({
          ...cloneNode(c),
          z_index: z++,
          updated_at_ms: nowMs,
        }));
        const firstOrig = [...session.originals.values()][0];
        const firstClone = committedClones[0];
        if (firstOrig && firstClone) {
          this.lastDuplicateDelta = {
            dx: firstClone.x - firstOrig.x,
            dy: firstClone.y - firstOrig.y,
          };
        }

        const afterNodes = [...this.doc.nodes, ...committedClones];
        const afterSelection = committedClones.map((c) => c.id);
        this.commitNodesMutation(
          "alt-duplicate",
          beforeNodes,
          afterNodes,
          beforeSelection,
          afterSelection,
          nowMs
        );
      } else if (session.moved) {
        // Build beforeNodes from session.originals
        const beforeNodes = this.doc.nodes.map((n) => {
          const orig = session.originals.get(n.id);
          return orig ? { ...cloneNode(n), x: orig.x, y: orig.y } : cloneNode(n);
        });
        const firstEntry = [...session.originals.entries()][0];
        if (firstEntry) {
          const movedNode = this.doc.nodes.find((n) => n.id === firstEntry[0]);
          if (movedNode) {
            this.lastDuplicateDelta = {
              dx: movedNode.x - firstEntry[1].x,
              dy: movedNode.y - firstEntry[1].y,
            };
          }
        }
        const afterNodes = this.doc.nodes.map((n) =>
          session.originals.has(n.id)
            ? { ...cloneNode(n), updated_at_ms: nowMs }
            : cloneNode(n)
        );
        const sel = [...this.selectedIds];
        this.commitNodesMutation("move", beforeNodes, afterNodes, sel, sel, nowMs);
      } else {
        // A click: nothing moved, but the mode is idle again, so the
        // selection toolbar must show.
        this.hooks.onRenderNeeded?.();
        this.hooks.onUiStateChanged?.();
      }
      return;
    }

    if (this.mode === "resize" && this.resizeSession) {
      const session = this.resizeSession;
      this.resizeSession = null;
      this.mode = "idle";
      this.activeGuides = [];

      if (session.moved) {
        const beforeNodes = this.doc.nodes.map((n) =>
          n.id === session.nodeId
            ? {
                ...cloneNode(n),
                x: session.initialRect.x,
                y: session.initialRect.y,
                w: session.initialRect.w,
                h: session.initialRect.h,
              }
            : cloneNode(n)
        );
        const afterNodes = this.doc.nodes.map((n) =>
          n.id === session.nodeId
            ? { ...cloneNode(n), updated_at_ms: nowMs }
            : cloneNode(n)
        );
        const sel = [...this.selectedIds];
        this.commitNodesMutation("resize", beforeNodes, afterNodes, sel, sel, nowMs);
      } else {
        this.hooks.onRenderNeeded?.();
      }
    }
  }

  /**
   * Safely rolls back any in-progress gesture without corrupting the document
   * or Undo stack (pointercancel / touch interruption immunity).
   */
  handlePointerCancel(): void {
    if (this.mode === "drag" && this.dragSession) {
      for (const n of this.doc.nodes) {
        const orig = this.dragSession.originals.get(n.id);
        if (orig) {
          n.x = orig.x;
          n.y = orig.y;
        }
      }
      this.dragSession = null;
      this.grid.rebuild(this.doc.nodes);
    } else if (this.mode === "resize" && this.resizeSession) {
      const node = this.doc.nodes.find((n) => n.id === this.resizeSession!.nodeId);
      if (node) {
        node.x = this.resizeSession.initialRect.x;
        node.y = this.resizeSession.initialRect.y;
        node.w = this.resizeSession.initialRect.w;
        node.h = this.resizeSession.initialRect.h;
      }
      this.resizeSession = null;
      this.grid.rebuild(this.doc.nodes);
    } else if (this.mode === "marquee" && this.marqueeSession) {
      this.selectedIds = new Set(this.marqueeSession.baseSelection);
      this.marqueeSession = null;
    } else if (this.mode === "pan") {
      this.panSession = null;
    } else if (this.mode === "crop" && this.cropSession) {
      if (this.cropSession.dragStartCrop) {
        this.cropSession = {
          ...this.cropSession,
          draftCrop: { ...this.cropSession.dragStartCrop },
          activeHandle: null,
          dragStartWorld: null,
          dragStartCrop: null,
        };
      }
      this.hooks.onRenderNeeded?.();
      return;
    }

    this.mode = "idle";
    this.hoveredResizeHandle = null;
    this.hoveredCropHandle = null;
    this.activeGuides = [];
    this.activeEqualSpacing = [];
    this.hooks.onRenderNeeded?.();
    this.hooks.onUiStateChanged?.();
  }

  // ---------------------------------------------------------------------------
  // Keyboard & Command Actions
  // ---------------------------------------------------------------------------

  selectNodes(ids: readonly string[]): void {
    const valid = new Set(this.doc.nodes.map((n) => n.id));
    this.selectedIds = new Set(ids.filter((id) => valid.has(id)));
    this.hoveredResizeHandle = null;
    this.recomputeAltDistances();
    this.hooks.onRenderNeeded?.();
    this.hooks.onUiStateChanged?.();
  }

  selectAll(): void {
    this.selectedIds = new Set(this.doc.nodes.map((n) => n.id));
    this.hoveredResizeHandle = null;
    this.hooks.onRenderNeeded?.();
    this.hooks.onUiStateChanged?.();
  }

  clearSelection(): void {
    if (this.selectedIds.size === 0) return;
    this.selectedIds.clear();
    this.hoveredResizeHandle = null;
    this.activeAltDistances = [];
    this.hooks.onRenderNeeded?.();
    this.hooks.onUiStateChanged?.();
  }

  getReservedExtraSlots(): number {
    let extra = 0;
    for (const node of this.doc.nodes) {
      if (
        node.pending_task?.status === "running" &&
        node.pending_task.action === "split_layers"
      ) {
        extra += 1;
      }
    }
    return extra;
  }

  hasCapacityFor(needed: number): boolean {
    return (
      needed >= 0 &&
      this.doc.nodes.length + this.getReservedExtraSlots() + needed <= MAX_BOARD_NODES
    );
  }

  addNode(node: WhiteboardNode, nowMs: number, select = true): boolean {
    const extraForNode =
      node.pending_task?.status === "running" &&
      node.pending_task.action === "split_layers"
        ? 1
        : 0;
    if (!this.hasCapacityFor(1 + extraForNode)) return false;
    const beforeNodes = this.doc.nodes.map(cloneNode);
    const beforeSelection = [...this.selectedIds];
    const nextNode = cloneNode(node);
    const afterNodes = [...beforeNodes, nextNode];
    const afterSelection = select ? [nextNode.id] : beforeSelection;
    this.commitNodesMutation(
      "add-node",
      beforeNodes,
      afterNodes,
      beforeSelection,
      afterSelection,
      nowMs
    );
    return true;
  }

  /** Atomically appends multiple nodes in a single undo entry and single persist commit. */
  addNodes(nodes: readonly WhiteboardNode[], nowMs: number, select = true): boolean {
    if (nodes.length === 0) return false;
    let extraForNodes = 0;
    for (const node of nodes) {
      if (
        node.pending_task?.status === "running" &&
        node.pending_task.action === "split_layers"
      ) {
        extraForNodes += 1;
      }
    }
    if (!this.hasCapacityFor(nodes.length + extraForNodes)) return false;
    const beforeNodes = this.doc.nodes.map(cloneNode);
    const beforeSelection = [...this.selectedIds];
    const nextNodes = nodes.map(cloneNode);
    const afterNodes = [...beforeNodes, ...nextNodes];
    const afterSelection = select ? nextNodes.map((n) => n.id) : beforeSelection;
    this.commitNodesMutation(
      "add-nodes",
      beforeNodes,
      afterNodes,
      beforeSelection,
      afterSelection,
      nowMs
    );
    return true;
  }

  /** Returns true when `ids` can move in the requested z-order direction. */
  canReorderNodes(ids: readonly string[], mode: WhiteboardReorderMode): boolean {
    return canReorderNodesInList(this.doc.nodes, ids, mode);
  }

  /**
   * Reorders `ids` in z-order (`front` | `forward` | `backward` | `back`) with
   * field-level HLC and delta undo. No-ops cleanly when order is unchanged.
   */
  reorderNodes(
    ids: readonly string[],
    mode: WhiteboardReorderMode,
    nowMs: number
  ): boolean {
    const reordered = computeReorderedNodeOrder(this.doc.nodes, ids, mode);
    if (!reordered) return false;

    const newZById = new Map<string, number>();
    for (let i = 0; i < reordered.length; i += 1) {
      newZById.set(reordered[i]!.id, i);
    }

    const beforeNodes = this.doc.nodes.map(cloneNode);
    let anyZChanged = false;
    const afterNodes = beforeNodes.map((node) => {
      const nextZ = newZById.get(node.id);
      if (nextZ === undefined || nextZ === node.z_index) {
        return cloneNode(node);
      }
      anyZChanged = true;
      return {
        ...cloneNode(node),
        z_index: nextZ,
        updated_at_ms: nowMs,
      };
    });

    if (!anyZChanged) return false;

    const selection = [...this.selectedIds];
    this.commitNodesMutation(
      "reorder-nodes",
      beforeNodes,
      afterNodes,
      selection,
      selection,
      nowMs
    );
    return true;
  }

  updateNode(
    nodeId: string,
    updater: (node: WhiteboardNode) => WhiteboardNode,
    nowMs: number,
    recordUndo = true
  ): boolean {
    const idx = this.doc.nodes.findIndex((n) => n.id === nodeId);
    if (idx === -1) return false;
    const beforeNodes = this.doc.nodes.map(cloneNode);
    const afterNodes = this.doc.nodes.map((n, i) =>
      i === idx
        ? { ...cloneNode(updater(cloneNode(n))), updated_at_ms: nowMs }
        : cloneNode(n)
    );
    if (recordUndo) {
      const sel = [...this.selectedIds];
      this.commitNodesMutation("update-node", beforeNodes, afterNodes, sel, sel, nowMs);
    } else {
      const hlc = this.hlcClock.next(nowMs);
      afterNodes[idx] = stampNodeMutation(beforeNodes[idx]!, afterNodes[idx]!, hlc);
      this.doc.nodes = afterNodes;
      this.doc.updated_at_ms = nowMs;
      this.grid.rebuild(this.doc.nodes);
      this.hooks.onDocumentCommitted?.(this.doc);
      this.hooks.onRenderNeeded?.();
      this.hooks.onUiStateChanged?.();
    }
    return true;
  }

  /** Sets the camera directly without committing or persisting (used by Follow Mode spring). */
  setCameraDirect(next: WhiteboardCamera): void {
    this.activeSpring = null;
    this.camera = {
      x: next.x,
      y: next.y,
      zoom: Math.max(0.02, Math.min(64, next.zoom)),
    };
  }

  /**
   * Reconciles a merged remote document into the live engine without disturbing
   * the user's current camera or selection, and without re-triggering a save.
   */
  syncRemoteDocument(reconciled: WhiteboardDocument): void {
    this.doc = cloneBoard(reconciled);
    this.observeDocumentHlcs(this.doc);
    const validIds = new Set(this.doc.nodes.map((n) => n.id));
    for (const id of this.selectedIds) {
      if (!validIds.has(id)) {
        this.selectedIds.delete(id);
      }
    }
    this.grid.rebuild(this.doc.nodes);
    this.hooks.onRenderNeeded?.();
    this.hooks.onUiStateChanged?.();
  }

  /**
   * Replaces a placeholder node in-place and optionally inserts additional
   * sibling output nodes (e.g. `split_layers` multi-image results) in one commit.
   */
  completePlaceholderNode(
    nodeId: string,
    updater: (node: WhiteboardNode) => WhiteboardNode,
    siblings: readonly WhiteboardNode[],
    nowMs: number
  ): boolean {
    const idx = this.doc.nodes.findIndex((n) => n.id === nodeId);
    if (idx === -1) return false;
    const prevNode = cloneNode(this.doc.nodes[idx]!);
    const selfReserved =
      prevNode.pending_task?.status === "running" &&
      prevNode.pending_task.action === "split_layers"
        ? 1
        : 0;
    const otherReserved = Math.max(0, this.getReservedExtraSlots() - selfReserved);
    if (this.doc.nodes.length + otherReserved + siblings.length > MAX_BOARD_NODES) {
      return false;
    }
    const hlc = this.hlcClock.next(nowMs);
    const completedPrimary = stampNodeMutation(
      prevNode,
      { ...cloneNode(updater(cloneNode(prevNode))), updated_at_ms: nowMs },
      hlc
    );
    const nextNodes = this.doc.nodes.map((n, i) =>
      i === idx ? cloneNode(completedPrimary) : cloneNode(n)
    );
    let z = nextZIndex(nextNodes);
    const completedSiblings: WhiteboardNode[] = [];
    for (const sib of siblings) {
      const stamped = stampNodeMutation(
        null,
        {
          ...cloneNode(sib),
          z_index: z++,
          updated_at_ms: nowMs,
        },
        hlc
      );
      nextNodes.push(stamped);
      completedSiblings.push(cloneNode(stamped));
    }
    this.doc.nodes = nextNodes;
    this.doc.updated_at_ms = nowMs;
    let patchedAddEntry = false;
    for (let i = this.undoStack.length - 1; i >= 0; i -= 1) {
      const entry = this.undoStack[i]!;
      const deltaIdx = entry.deltas.findIndex(
        (d) => d.before === null && d.after?.id === nodeId
      );
      if (deltaIdx === -1) continue;
      entry.deltas[deltaIdx] = {
        id: nodeId,
        before: null,
        after: cloneNode(completedPrimary),
      };
      for (const sib of completedSiblings) {
        if (!entry.deltas.some((d) => d.id === sib.id)) {
          entry.deltas.push({ id: sib.id, before: null, after: cloneNode(sib) });
        }
      }
      const nextSel = new Set(entry.afterSelection);
      nextSel.add(nodeId);
      for (const sib of completedSiblings) nextSel.add(sib.id);
      entry.afterSelection = Array.from(nextSel);
      patchedAddEntry = true;
      break;
    }
    const scrubRunningSnapshots = (stack: WhiteboardUndoCommand[]) => {
      for (const entry of stack) {
        for (const d of entry.deltas) {
          if (d.after?.id === nodeId && d.after.pending_task?.status === "running") {
            d.after = cloneNode(completedPrimary);
          }
          if (d.before?.id === nodeId && d.before.pending_task?.status === "running") {
            d.before = cloneNode(completedPrimary);
          }
        }
      }
    };
    if (patchedAddEntry) {
      this.redoStack = [];
      scrubRunningSnapshots(this.undoStack);
    } else {
      scrubRunningSnapshots(this.undoStack);
      scrubRunningSnapshots(this.redoStack);
    }
    this.grid.rebuild(this.doc.nodes);
    this.hooks.onDocumentCommitted?.(this.doc);
    this.hooks.onRenderNeeded?.();
    this.hooks.onUiStateChanged?.();
    return true;
  }

  /**
   * Non-destructively splits a video node at `splitTimeMs` into two clips sharing
   * the same source asset in a single atomic Undo command.
   */
  splitVideoNode(
    nodeId: string,
    splitTimeMs: number,
    rightClip: WhiteboardNode,
    nowMs: number
  ): boolean {
    if (!this.hasCapacityFor(1)) return false;
    const idx = this.doc.nodes.findIndex((n) => n.id === nodeId);
    if (idx === -1) return false;
    const target = this.doc.nodes[idx]!;
    if (target.kind !== "video" || !target.video) return false;

    const beforeNodes = this.doc.nodes.map(cloneNode);
    const beforeSelection = [...this.selectedIds];
    const splitMs = Math.round(splitTimeMs);
    const updatedLeft: WhiteboardNode = {
      ...cloneNode(target),
      video: {
        ...target.video,
        trim_end_ms: splitMs,
      },
      updated_at_ms: nowMs,
    };
    const nextRight: WhiteboardNode = {
      ...cloneNode(rightClip),
      z_index: nextZIndex(beforeNodes),
      updated_at_ms: nowMs,
    };
    const afterNodes = [
      ...beforeNodes.map((n, i) => (i === idx ? updatedLeft : n)),
      nextRight,
    ];
    this.commitNodesMutation(
      "split-video",
      beforeNodes,
      afterNodes,
      beforeSelection,
      [nextRight.id],
      nowMs
    );
    return true;
  }

  /**
   * Deletes selected nodes, protecting locked nodes.
   * Running AI placeholder nodes ARE deletable so users are never stuck with a zombie card.
   */
  deleteSelected(nowMs: number): number {
    if (this.selectedIds.size === 0) return 0;
    const toDelete = new Set<string>();
    for (const n of this.doc.nodes) {
      if (!this.selectedIds.has(n.id)) continue;
      if (n.locked) continue;
      toDelete.add(n.id);
    }
    if (toDelete.size === 0) return 0;

    const beforeNodes = this.doc.nodes.map(cloneNode);
    const beforeSelection = [...this.selectedIds];
    const afterNodes = beforeNodes.filter((n) => !toDelete.has(n.id));
    const afterSelection = beforeSelection.filter((id) => !toDelete.has(id));
    for (const id of toDelete) {
      this.birthAnims.delete(id);
      this.revealAnims.delete(id);
    }

    this.commitNodesMutation(
      "delete",
      beforeNodes,
      afterNodes,
      beforeSelection,
      afterSelection,
      nowMs
    );
    return toDelete.size;
  }

  /**
   * ⌘D Smart Offset Duplicate: repeats the last drag delta (or defaults to
   * +32, +32 when no prior drag delta exists) in a single atomic Undo command.
   */
  duplicateSelected(nowMs: number): WhiteboardNode[] {
    const selected = this.getSelectedNodes();
    if (selected.length === 0) return [];
    if (!this.hasCapacityFor(selected.length)) return [];

    const dx = this.lastDuplicateDelta?.dx ?? 32;
    const dy = this.lastDuplicateDelta?.dy ?? 32;
    const beforeNodes = this.doc.nodes.map(cloneNode);
    const beforeSelection = [...this.selectedIds];
    let z = nextZIndex(this.doc.nodes);

    const created: WhiteboardNode[] = selected.map((src) => {
      this.idSeq += 1;
      return {
        ...cloneNode(src),
        id: createWhiteboardId("n", nowMs, this.idSeq),
        x: src.x + dx,
        y: src.y + dy,
        z_index: z++,
        pending_task: null,
        updated_at_ms: nowMs,
      };
    });

    const afterNodes = [...beforeNodes, ...created];
    const afterSelection = created.map((n) => n.id);
    this.commitNodesMutation(
      "duplicate",
      beforeNodes,
      afterNodes,
      beforeSelection,
      afterSelection,
      nowMs
    );
    return created;
  }

  /**
   * Arrow-key nudge (1px default, 10px with Shift).
   */
  nudgeSelected(dx: number, dy: number, nowMs: number): boolean {
    if (this.selectedIds.size === 0 || (dx === 0 && dy === 0)) return false;
    const movable = this.doc.nodes.filter(
      (n) => this.selectedIds.has(n.id) && !n.locked
    );
    if (movable.length === 0) return false;

    const beforeNodes = this.doc.nodes.map(cloneNode);
    const afterNodes = this.doc.nodes.map((n) =>
      this.selectedIds.has(n.id) && !n.locked
        ? { ...cloneNode(n), x: n.x + dx, y: n.y + dy, updated_at_ms: nowMs }
        : cloneNode(n)
    );
    const sel = [...this.selectedIds];
    this.commitNodesMutation("nudge", beforeNodes, afterNodes, sel, sel, nowMs);
    return true;
  }

  // ---------------------------------------------------------------------------
  // Non-Destructive UV Crop Mode
  // ---------------------------------------------------------------------------

  enterCropMode(nodeId?: string): boolean {
    const targetId =
      nodeId ?? (this.selectedIds.size === 1 ? [...this.selectedIds][0] : undefined);
    if (!targetId) return false;
    const node = this.doc.nodes.find((n) => n.id === targetId);
    if (
      !node ||
      node.locked ||
      node.kind === "video" ||
      node.pending_task?.status === "running"
    ) {
      return false;
    }

    this.selectedIds = new Set([node.id]);
    this.mode = "crop";
    this.cropSession = {
      nodeId: node.id,
      initialCrop: normalizeCrop(node.crop),
      draftCrop: normalizeCrop(node.crop),
      activeHandle: null,
      dragStartWorld: null,
      dragStartCrop: null,
    };
    this.hooks.onRenderNeeded?.();
    this.hooks.onUiStateChanged?.();
    return true;
  }

  setDraftCrop(crop: Partial<WhiteboardCrop>): void {
    if (!this.cropSession) return;
    this.cropSession = {
      ...this.cropSession,
      draftCrop: normalizeCrop(crop),
    };
    this.hooks.onRenderNeeded?.();
  }

  commitCrop(nowMs: number): boolean {
    if (this.mode !== "crop" || !this.cropSession) return false;
    const { nodeId, initialCrop, draftCrop } = this.cropSession;
    const finalCrop = normalizeCrop(draftCrop);
    this.cropSession = null;
    this.mode = "idle";

    const changed =
      Math.abs(finalCrop.u0 - initialCrop.u0) > 1e-5 ||
      Math.abs(finalCrop.v0 - initialCrop.v0) > 1e-5 ||
      Math.abs(finalCrop.u1 - initialCrop.u1) > 1e-5 ||
      Math.abs(finalCrop.v1 - initialCrop.v1) > 1e-5;

    if (changed) {
      const beforeNodes = this.doc.nodes.map(cloneNode);
      const afterNodes = this.doc.nodes.map((n) =>
        n.id === nodeId
          ? { ...cloneNode(n), crop: finalCrop, updated_at_ms: nowMs }
          : cloneNode(n)
      );
      const sel = [...this.selectedIds];
      this.commitNodesMutation("crop", beforeNodes, afterNodes, sel, sel, nowMs);
    } else {
      this.hooks.onRenderNeeded?.();
      this.hooks.onUiStateChanged?.();
    }
    return true;
  }

  cancelCrop(): boolean {
    if (this.mode !== "crop" || !this.cropSession) return false;
    this.cropSession = null;
    this.mode = "idle";
    this.hooks.onRenderNeeded?.();
    this.hooks.onUiStateChanged?.();
    return true;
  }

  // ---------------------------------------------------------------------------
  // Undo / Redo
  // ---------------------------------------------------------------------------

  undo(nowMs: number): boolean {
    if (this.undoStack.length === 0) return false;
    if (this.mode !== "idle") this.handlePointerCancel();
    const cmd = this.undoStack.pop()!;
    this.redoStack.push(cmd);
    const beforeNodes = this.doc.nodes.map(cloneNode);
    const nextNodes = applyNodeDeltas(this.doc.nodes, cmd.deltas, "undo");
    this.applyStampedDocumentNodes(beforeNodes, nextNodes, nowMs);
    const existingIds = new Set(this.doc.nodes.map((n) => n.id));
    this.selectedIds = new Set(cmd.beforeSelection.filter((id) => existingIds.has(id)));
    this.grid.rebuild(this.doc.nodes);
    this.hooks.onDocumentCommitted?.(this.doc);
    this.hooks.onRenderNeeded?.();
    this.hooks.onUiStateChanged?.();
    return true;
  }

  redo(nowMs: number): boolean {
    if (this.redoStack.length === 0) return false;
    if (this.mode !== "idle") this.handlePointerCancel();
    const cmd = this.redoStack.pop()!;
    this.undoStack.push(cmd);
    const beforeNodes = this.doc.nodes.map(cloneNode);
    const nextNodes = applyNodeDeltas(this.doc.nodes, cmd.deltas, "redo");
    this.applyStampedDocumentNodes(beforeNodes, nextNodes, nowMs);
    const existingIds = new Set(this.doc.nodes.map((n) => n.id));
    this.selectedIds = new Set(cmd.afterSelection.filter((id) => existingIds.has(id)));
    this.grid.rebuild(this.doc.nodes);
    this.hooks.onDocumentCommitted?.(this.doc);
    this.hooks.onRenderNeeded?.();
    this.hooks.onUiStateChanged?.();
    return true;
  }

  // ---------------------------------------------------------------------------
  // Internal Helpers
  // ---------------------------------------------------------------------------

  private applyStampedDocumentNodes(
    beforeNodes: readonly WhiteboardNode[],
    afterNodes: readonly WhiteboardNode[],
    nowMs: number
  ): WhiteboardNode[] {
    const hlc = this.hlcClock.next(nowMs);
    const beforeMap = new Map<string, WhiteboardNode>();
    for (const b of beforeNodes) beforeMap.set(b.id, b);
    const afterIds = new Set<string>();

    const stampedNodes = afterNodes.map((rawAfter) => {
      const cloned = cloneNode(rawAfter);
      afterIds.add(cloned.id);
      const prev = beforeMap.get(cloned.id) ?? null;
      return stampNodeMutation(prev, cloned, hlc);
    });

    const deletedIds: string[] = [];
    for (const b of beforeNodes) {
      if (!afterIds.has(b.id)) deletedIds.push(b.id);
    }

    if (deletedIds.length > 0) {
      this.doc.tombstones = recordTombstones(
        this.doc.tombstones,
        deletedIds,
        hlc,
        nowMs
      );
    } else if (this.doc.tombstones) {
      // Clear tombstones for any node restored via Undo/Redo.
      let pruned = false;
      const nextTombstones = { ...this.doc.tombstones };
      for (const id of afterIds) {
        if (id in nextTombstones) {
          delete nextTombstones[id];
          pruned = true;
        }
      }
      if (pruned) {
        if (Object.keys(nextTombstones).length > 0) {
          this.doc.tombstones = nextTombstones;
        } else {
          delete this.doc.tombstones;
        }
      }
    }

    this.doc.nodes = stampedNodes;
    this.doc.updated_at_ms = nowMs;
    return stampedNodes;
  }

  private commitNodesMutation(
    label: string,
    beforeNodes: WhiteboardNode[],
    afterNodes: WhiteboardNode[],
    beforeSelection: string[],
    afterSelection: string[],
    nowMs: number
  ): void {
    if (afterNodes.length > MAX_BOARD_NODES && afterNodes.length > beforeNodes.length) {
      return;
    }
    const stampedAfterNodes = this.applyStampedDocumentNodes(
      beforeNodes,
      afterNodes,
      nowMs
    );
    const deltas = computeNodeDeltas(beforeNodes, stampedAfterNodes);
    this.undoStack.push({
      label,
      deltas,
      beforeSelection,
      afterSelection,
    });
    if (this.undoStack.length > MAX_UNDO_STACK) {
      this.undoStack.shift();
    }
    this.redoStack = [];
    this.selectedIds = new Set(afterSelection);
    this.grid.rebuild(this.doc.nodes);
    this.hooks.onDocumentCommitted?.(this.doc);
    this.hooks.onRenderNeeded?.();
    this.hooks.onUiStateChanged?.();
  }

  private applyAltDragToggle(enableClone: boolean, nowMs: number): void {
    const session = this.dragSession;
    if (!session) return;

    if (enableClone && !session.isCloning) {
      // Restore originals back to their starting positions and spawn live clones.
      let z = nextZIndex(this.doc.nodes);
      const clones: WhiteboardNode[] = [];
      for (const n of this.doc.nodes) {
        const orig = session.originals.get(n.id);
        if (!orig) continue;
        n.x = orig.x;
        n.y = orig.y;
        this.idSeq += 1;
        clones.push({
          ...cloneNode(n),
          id: createWhiteboardId("n", nowMs, this.idSeq),
          z_index: z++,
          pending_task: null,
        });
      }
      session.clones = clones;
      session.isCloning = true;
      this.updateDragPositions();
    } else if (!enableClone && session.isCloning) {
      // Drop live clones and resume moving originals.
      session.clones = null;
      session.isCloning = false;
      this.updateDragPositions();
    }
  }

  private updateDragPositions(): void {
    const session = this.dragSession;
    if (!session) return;

    let rawDx = session.currentWorld.x - session.startWorld.x;
    let rawDy = session.currentWorld.y - session.startWorld.y;

    // Shift axis-lock during drag
    if (this.modifiers.shiftKey) {
      if (Math.abs(rawDx) >= Math.abs(rawDy)) {
        rawDy = 0;
      } else {
        rawDx = 0;
      }
    }

    if (Math.abs(rawDx) > 0.25 || Math.abs(rawDy) > 0.25) {
      session.moved = true;
    }

    // Compute union bounding box of the dragged group at raw position
    let minX = Infinity;
    let minY = Infinity;
    let maxX = -Infinity;
    let maxY = -Infinity;
    for (const orig of session.originals.values()) {
      const x = orig.x + rawDx;
      const y = orig.y + rawDy;
      if (x < minX) minX = x;
      if (y < minY) minY = y;
      if (x + orig.w > maxX) maxX = x + orig.w;
      if (y + orig.h > maxY) maxY = y + orig.h;
    }
    const movingRect: WorldRect = {
      x: minX,
      y: minY,
      w: maxX - minX,
      h: maxY - minY,
    };

    // Candidates: when cloning, originals ARE valid snap targets! When moving, exclude originals.
    const candidates = session.isCloning
      ? this.doc.nodes
      : this.doc.nodes.filter((n) => !session.originals.has(n.id));

    const snap = computeDragSnap(
      movingRect,
      candidates,
      this.camera.zoom,
      this.modifiers.metaOrCtrlKey
    );
    const finalDx = rawDx + snap.dx;
    const finalDy = rawDy + snap.dy;
    this.activeGuides = snap.guides;
    this.activeEqualSpacing = snap.equalSpacing;

    if (session.isCloning && session.clones) {
      let i = 0;
      for (const orig of session.originals.values()) {
        const clone = session.clones[i++];
        if (clone) {
          clone.x = orig.x + finalDx;
          clone.y = orig.y + finalDy;
        }
      }
    } else {
      for (const n of this.doc.nodes) {
        const orig = session.originals.get(n.id);
        if (orig) {
          n.x = orig.x + finalDx;
          n.y = orig.y + finalDy;
        }
      }
      this.grid.rebuild(this.doc.nodes);
    }
  }

  private updateResize(world: { x: number; y: number }): void {
    const session = this.resizeSession;
    if (!session) return;
    const node = this.doc.nodes.find((n) => n.id === session.nodeId);
    if (!node) return;

    const dx = world.x - session.startWorld.x;
    const dy = world.y - session.startWorld.y;
    if (Math.abs(dx) > 0.25 || Math.abs(dy) > 0.25) {
      session.moved = true;
    }

    const init = session.initialRect;
    let x = init.x;
    let y = init.y;
    let w = init.w;
    let h = init.h;

    if (session.handle === "se") {
      w = Math.max(MIN_NODE_SIZE, init.w + dx);
      h = Math.max(MIN_NODE_SIZE, init.h + dy);
    } else if (session.handle === "sw") {
      w = Math.max(MIN_NODE_SIZE, init.w - dx);
      x = init.x + init.w - w;
      h = Math.max(MIN_NODE_SIZE, init.h + dy);
    } else if (session.handle === "ne") {
      w = Math.max(MIN_NODE_SIZE, init.w + dx);
      h = Math.max(MIN_NODE_SIZE, init.h - dy);
      y = init.y + init.h - h;
    } else {
      // nw
      w = Math.max(MIN_NODE_SIZE, init.w - dx);
      h = Math.max(MIN_NODE_SIZE, init.h - dy);
      x = init.x + init.w - w;
      y = init.y + init.h - h;
    }

    // Shift preserves aspect ratio
    if (this.modifiers.shiftKey && session.aspectRatio > 0) {
      const targetH = Math.max(MIN_NODE_SIZE, w / session.aspectRatio);
      if (session.handle === "ne" || session.handle === "nw") {
        y = init.y + init.h - targetH;
      }
      h = targetH;
    }

    const candidates = this.doc.nodes.filter((n) => n.id !== node.id);
    const snapped = computeResizeSnap(
      { x, y, w, h },
      session.handle,
      candidates,
      this.camera.zoom,
      this.modifiers.metaOrCtrlKey
    );

    node.x = snapped.rect.x;
    node.y = snapped.rect.y;
    node.w = Math.max(MIN_NODE_SIZE, snapped.rect.w);
    node.h = Math.max(MIN_NODE_SIZE, snapped.rect.h);
    this.activeGuides = snapped.guides;
    this.grid.rebuild(this.doc.nodes);
  }

  private updateCropDrag(world: { x: number; y: number }): void {
    const session = this.cropSession;
    if (
      !session ||
      !session.activeHandle ||
      !session.dragStartWorld ||
      !session.dragStartCrop
    ) {
      return;
    }
    const node = this.doc.nodes.find((n) => n.id === session.nodeId);
    if (!node || node.w <= 0 || node.h <= 0) return;

    const du = (world.x - session.dragStartWorld.x) / node.w;
    const dv = (world.y - session.dragStartWorld.y) / node.h;
    const base = session.dragStartCrop;
    let { u0, v0, u1, v1 } = base;
    const h = session.activeHandle;

    if (h === "move") {
      const spanU = u1 - u0;
      const spanV = v1 - v0;
      u0 = Math.min(1 - spanU, Math.max(0, base.u0 + du));
      v0 = Math.min(1 - spanV, Math.max(0, base.v0 + dv));
      u1 = u0 + spanU;
      v1 = v0 + spanV;
    } else {
      if (h.includes("w"))
        u0 = Math.min(base.u1 - MIN_CROP_SPAN, Math.max(0, base.u0 + du));
      if (h.includes("e"))
        u1 = Math.max(base.u0 + MIN_CROP_SPAN, Math.min(1, base.u1 + du));
      if (h.includes("n"))
        v0 = Math.min(base.v1 - MIN_CROP_SPAN, Math.max(0, base.v0 + dv));
      if (h.includes("s"))
        v1 = Math.max(base.v0 + MIN_CROP_SPAN, Math.min(1, base.v1 + dv));
    }

    this.cropSession = {
      ...session,
      draftCrop: normalizeCrop({ u0, v0, u1, v1 }),
    };
  }

  private recomputeAltDistances(): void {
    if (!this.modifiers.altKey || this.selectedIds.size === 0 || !this.hoveredId) {
      this.activeAltDistances = [];
      return;
    }
    if (this.selectedIds.has(this.hoveredId)) {
      this.activeAltDistances = [];
      return;
    }
    const sourceBounds = this.getSelectionBounds();
    const target = this.doc.nodes.find((n) => n.id === this.hoveredId);
    if (!sourceBounds || !target) {
      this.activeAltDistances = [];
      return;
    }
    this.activeAltDistances = computeAltDistances(sourceBounds, target);
  }
}

function nodesStructurallyEqual(a: WhiteboardNode, b: WhiteboardNode): boolean {
  return JSON.stringify(a) === JSON.stringify(b);
}

function computeNodeDeltas(
  beforeNodes: readonly WhiteboardNode[],
  afterNodes: readonly WhiteboardNode[]
): WhiteboardNodeDelta[] {
  const beforeMap = new Map<string, WhiteboardNode>();
  for (const n of beforeNodes) beforeMap.set(n.id, n);
  const afterMap = new Map<string, WhiteboardNode>();
  for (const n of afterNodes) afterMap.set(n.id, n);

  const deltas: WhiteboardNodeDelta[] = [];
  const visited = new Set<string>();

  for (const b of beforeNodes) {
    visited.add(b.id);
    const a = afterMap.get(b.id);
    if (!a) {
      deltas.push({ id: b.id, before: cloneNode(b), after: null });
    } else if (!nodesStructurallyEqual(b, a)) {
      deltas.push({ id: b.id, before: cloneNode(b), after: cloneNode(a) });
    }
  }

  for (const a of afterNodes) {
    if (visited.has(a.id)) continue;
    deltas.push({ id: a.id, before: null, after: cloneNode(a) });
  }

  return deltas;
}

function applyNodeDeltas(
  currentNodes: readonly WhiteboardNode[],
  deltas: readonly WhiteboardNodeDelta[],
  direction: "undo" | "redo"
): WhiteboardNode[] {
  const next = currentNodes.map(cloneNode);
  for (const delta of deltas) {
    const target = direction === "undo" ? delta.before : delta.after;
    const idx = next.findIndex((n) => n.id === delta.id);
    if (target === null) {
      if (idx >= 0) {
        next.splice(idx, 1);
      }
    } else if (delta.before !== null && delta.after !== null && idx >= 0) {
      const from = direction === "undo" ? delta.after : delta.before;
      const to = target;
      const current = next[idx]!;
      for (const field of MERGEABLE_NODE_FIELDS) {
        if (!nodeFieldEqual(from, to, field)) {
          copyNodeField(current, to, field);
        }
      }
    } else if (idx >= 0) {
      next[idx] = cloneNode(target);
    } else {
      next.push(cloneNode(target));
    }
  }
  return next;
}
