/**
 * Pure-logic Comma Whiteboard AI-Native Collaboration & Multi-AI Cursors Engine (v3).
 *
 * Zero React or DOM dependencies. Encapsulates:
 * - OKLCH 8-color worker palette (`PAL` light + `PALD` dark ring accent) & Figma arrow path
 * - HLC generator with server-time clamp (`<= server_now_ms + 5_000`) & tombstone stamping
 * - WebSocket lifecycle state machine (`hello`/`ai_activity`/`live`/`rev`/`ping`/`pong`)
 *   with close code handling (`4004` readonly/ended, `4008`/`4010`/drop exponential backoff)
 * - 30Hz send throttling (`33ms`) for `live` card drag preview + 1500ms stale expiry +
 *   concurrent drag clash (first holder real card, second dashed ghost) + settle spring (`ω=16`)
 * - Multi-AI Cursors engine (strict monotonic `seq` & phase machine, 900ms reading dwell,
 *   150ms staggered takeoff, closed-form critically damped flight spring `S(s, ω=18)`,
 *   7-slot endpoint-only deterministic pill avoidance, 24-cursor cap, concentric ring timing,
 *   provenance rounded-elbow dashed lines, virtual skeleton fallback, `idle_2s == 0`)
 */

import type {
  WhiteboardRealtimeActor,
  WhiteboardRealtimeTicket,
  WhiteboardRealtimeTicketResult,
} from "@comma/core/contract";
import { uiClock, type CancelUiTimer } from "@comma/ui/clock";
import { worldToScreen } from "./camera";
import {
  compareHlcStrings,
  FULL_CROP,
  nextZIndex,
  placeDerivedNode,
  placeStandaloneNode,
  TOMBSTONE_TTL_MS,
  type WhiteboardCamera,
  type WhiteboardDocument,
  type WhiteboardEditAction,
  type WhiteboardNode,
  type WhiteboardTombstone,
} from "./schema";

// ---------------------------------------------------------------------------
// §3.1 Worker OKLCH 8-Color Palette (0-Byte Parity Across Electron & Pion)
// ---------------------------------------------------------------------------

export interface CollabPeerColor {
  readonly index: number;
  readonly hex: string;
  readonly darkHex: string;
  readonly oklch: string;
}

export const COLLAB_PEER_PALETTE: readonly CollabPeerColor[] = Object.freeze([
  { index: 0, hex: "#6948EA", darkHex: "#9F87FF", oklch: "oklch(0.538 0.230 285)" },
  { index: 1, hex: "#AE4703", darkHex: "#E98348", oklch: "oklch(0.529 0.150 45)" },
  { index: 2, hex: "#077280", darkHex: "#3FAFBF", oklch: "oklch(0.506 0.086 210)" },
  { index: 3, hex: "#D3259C", darkHex: "#FF6BCB", oklch: "oklch(0.591 0.230 345)" },
  { index: 4, hex: "#227702", darkHex: "#5FB73F", oklch: "oklch(0.500 0.160 140)" },
  { index: 5, hex: "#DB0249", darkHex: "#FF6277", oklch: "oklch(0.567 0.226 15)" },
  { index: 6, hex: "#8A7304", darkHex: "#C6AC45", oklch: "oklch(0.560 0.114 95)" },
  { index: 7, hex: "#A738D1", darkHex: "#DC78FF", oklch: "oklch(0.568 0.230 315)" },
]);

export function peerColorForIndex(colorIndex: number): CollabPeerColor {
  const safe = Number.isFinite(colorIndex) ? Math.floor(colorIndex) : 0;
  const idx =
    ((safe % COLLAB_PEER_PALETTE.length) + COLLAB_PEER_PALETTE.length) %
    COLLAB_PEER_PALETTE.length;
  return COLLAB_PEER_PALETTE[idx]!;
}

export function defaultColorIndexForWorkerKind(kind: string): number {
  switch (kind) {
    case "image_model":
      return 0;
    case "upscale":
      return 1;
    case "video_model":
      return 2;
    case "remove_bg":
      return 3;
    default:
      return 0;
  }
}

// ---------------------------------------------------------------------------
// §5.1 Rounded Asymmetric Arrow Geometry (Tip Anchored Strictly at (0, 0))
// ---------------------------------------------------------------------------

function polarPt(radius: number, deg: number): [number, number] {
  const rad = (deg * Math.PI) / 180;
  return [radius * Math.cos(rad), radius * Math.sin(rad)];
}

function fmtCoord(v: number): number {
  return Number(v.toFixed(3));
}

export function buildFigmaCursorArrowPath(): string {
  const tipRadius = 0.7;
  const shiftDist = tipRadius / Math.sin((22 * Math.PI) / 180) - tipRadius;
  const [sx, sy] = polarPt(shiftDist, 55);
  const rawPts: [number, number][] = [
    [0, 0],
    polarPt(21.6, 77),
    polarPt(13.4, 55),
    polarPt(21.6, 33),
  ];
  const pts: [number, number][] = rawPts.map(([x, y]) => [x - sx, y - sy]);
  const radii = [0.7, 2, 1.2, 2] as const;

  const n = pts.length;
  const segs: string[] = [];

  for (let i = 0; i < n; i++) {
    const prev = pts[(i - 1 + n) % n]!;
    const curr = pts[i]!;
    const next = pts[(i + 1) % n]!;
    const r = radii[i]!;

    const v1x = prev[0] - curr[0];
    const v1y = prev[1] - curr[1];
    const len1 = Math.hypot(v1x, v1y) || 1;
    const u1x = v1x / len1;
    const u1y = v1y / len1;

    const v2x = next[0] - curr[0];
    const v2y = next[1] - curr[1];
    const len2 = Math.hypot(v2x, v2y) || 1;
    const u2x = v2x / len2;
    const u2y = v2y / len2;

    const dot = Math.max(-1, Math.min(1, u1x * u2x + u1y * u2y));
    const halfAngle = Math.acos(dot) * 0.5;
    const tanHalf = Math.tan(halfAngle) || 1e-6;
    const trim = Math.min(r / tanHalf, len1 * 0.45, len2 * 0.45);

    const startX = curr[0] + u1x * trim;
    const startY = curr[1] + u1y * trim;
    const endX = curr[0] + u2x * trim;
    const endY = curr[1] + u2y * trim;

    if (i === 0) {
      segs.push(`M ${fmtCoord(startX)} ${fmtCoord(startY)}`);
    } else {
      segs.push(`L ${fmtCoord(startX)} ${fmtCoord(startY)}`);
    }
    segs.push(
      `Q ${fmtCoord(curr[0])} ${fmtCoord(curr[1])} ${fmtCoord(endX)} ${fmtCoord(endY)}`
    );
  }
  segs.push("Z");
  return segs.join(" ");
}

export const FIGMA_CURSOR_ARROW_PATH = buildFigmaCursorArrowPath();

// ---------------------------------------------------------------------------
// Hybrid Logical Clock (HLC) & Bad-Clock Clamp
// ---------------------------------------------------------------------------

export const HLC_MAX_FUTURE_SKEW_MS = 5_000;

export interface ParsedHlc {
  ms: number;
  counter: number;
  actorId: string;
}

export function formatHlc(ms: number, counter: number, actorId: string): string {
  const safeMs = Math.max(0, Math.floor(ms));
  const safeCounter = Math.max(0, Math.min(9999, Math.floor(counter)));
  return `${String(safeMs).padStart(13, "0")}:${String(safeCounter).padStart(4, "0")}:${actorId}`;
}

export function parseHlc(hlc: string): ParsedHlc | null {
  const first = hlc.indexOf(":");
  if (first <= 0) return null;
  const second = hlc.indexOf(":", first + 1);
  if (second <= first + 1) return null;
  const ms = Number(hlc.slice(0, first));
  const counter = Number(hlc.slice(first + 1, second));
  const actorId = hlc.slice(second + 1);
  if (
    !Number.isFinite(ms) ||
    !Number.isFinite(counter) ||
    ms < 0 ||
    counter < 0 ||
    !actorId
  ) {
    return null;
  }
  return { ms: Math.floor(ms), counter: Math.floor(counter), actorId };
}

/**
 * Monotonic Hybrid Logical Clock with bad-clock clamping against `server_now_ms + 5000`.
 */
export class HlcClock {
  private lastMs = 0;
  private counter = 0;
  private serverOffsetMs = 0;
  private hasServerOffset = false;
  private actorId: string;

  constructor(actorId = "local") {
    this.actorId = actorId;
  }

  setActorId(actorId: string): void {
    if (actorId) this.actorId = actorId;
  }

  syncServerTime(serverNowMs: number, localNowMs: number): void {
    if (!Number.isFinite(serverNowMs) || !Number.isFinite(localNowMs)) return;
    this.serverOffsetMs = serverNowMs - localNowMs;
    this.hasServerOffset = true;
  }

  getServerOffsetMs(): number {
    return this.hasServerOffset ? this.serverOffsetMs : 0;
  }

  private effectiveNow(localNowMs: number): number {
    const raw = this.hasServerOffset ? localNowMs + this.serverOffsetMs : localNowMs;
    return Math.max(0, Math.floor(raw));
  }

  next(localNowMs: number): string {
    const wall = this.effectiveNow(localNowMs);
    if (wall > this.lastMs) {
      this.lastMs = wall;
      this.counter = 0;
    } else {
      this.counter = Math.min(9999, this.counter + 1);
    }
    return formatHlc(this.lastMs, this.counter, this.actorId);
  }

  observe(remoteHlc: string, localNowMs: number): void {
    const parsed = parseHlc(remoteHlc);
    if (!parsed) return;
    const wall = this.effectiveNow(localNowMs);
    const maxAllowedMs = wall + HLC_MAX_FUTURE_SKEW_MS;
    const clampedRemoteMs = Math.min(parsed.ms, maxAllowedMs);

    const maxMs = Math.max(wall, this.lastMs, clampedRemoteMs);
    if (maxMs === this.lastMs && maxMs === clampedRemoteMs) {
      this.counter = Math.min(9999, Math.max(this.counter, parsed.counter) + 1);
    } else if (maxMs === this.lastMs) {
      this.counter = Math.min(9999, this.counter + 1);
    } else if (maxMs === clampedRemoteMs) {
      this.counter = Math.min(9999, parsed.counter + 1);
    } else {
      this.counter = 0;
    }
    this.lastMs = maxMs;
  }
}

export function stampNodeHlc(
  node: WhiteboardNode,
  hlc: string,
  changedFields: readonly string[]
): WhiteboardNode {
  const nextFieldHlcs: Record<string, string> = { ...node.field_hlcs };
  for (const field of changedFields) {
    nextFieldHlcs[field] = hlc;
  }
  return {
    ...node,
    hlc,
    field_hlcs: nextFieldHlcs,
  };
}

export function recordTombstones(
  existing: Record<string, WhiteboardTombstone> | undefined,
  deletedIds: readonly string[],
  hlc: string,
  nowMs: number
): Record<string, WhiteboardTombstone> {
  const out: Record<string, WhiteboardTombstone> = {};
  if (existing) {
    for (const [id, t] of Object.entries(existing)) {
      if (nowMs - t.deleted_at_ms <= TOMBSTONE_TTL_MS) {
        out[id] = t;
      }
    }
  }
  for (const id of deletedIds) {
    const prev = out[id];
    if (!prev || compareHlcStrings(hlc, prev.hlc) > 0) {
      out[id] = { hlc, deleted_at_ms: nowMs };
    }
  }
  return out;
}

// ---------------------------------------------------------------------------
// Critically Damped Springs (Analytical f(dt) + Closed-Form Flight S(s, ω=18))
// ---------------------------------------------------------------------------

export const CONFLICT_SETTLE_SPRING_OMEGA = 16;
export const AI_FLIGHT_SPRING_OMEGA = 18;

export interface Spring1DState {
  value: number;
  velocity: number;
}

export function stepCriticallyDampedSpring(
  state: Spring1DState,
  target: number,
  omega: number,
  dtSec: number,
  epsilon = 0.05
): { value: number; velocity: number; settled: boolean } {
  const dx = state.value - target;
  if (Math.abs(dx) <= epsilon && Math.abs(state.velocity) <= epsilon * omega) {
    return { value: target, velocity: 0, settled: true };
  }
  const dt = Math.max(0, Math.min(0.05, dtSec));
  if (dt === 0) {
    return { value: state.value, velocity: state.velocity, settled: false };
  }
  const exp = Math.exp(-omega * dt);
  const c2 = state.velocity + omega * dx;
  const nextVal = target + (dx + c2 * dt) * exp;
  const nextVel = (state.velocity - omega * c2 * dt) * exp;
  if (Math.abs(nextVal - target) <= epsilon && Math.abs(nextVel) <= epsilon * omega) {
    return { value: target, velocity: 0, settled: true };
  }
  return { value: nextVal, velocity: nextVel, settled: false };
}

/**
 * Closed-form critically damped spring `S(s, ω)`:
 * identical trajectory at 60 / 120 / 144 / 240Hz.
 */
export function closedFormSpring(
  elapsedSec: number,
  omega = AI_FLIGHT_SPRING_OMEGA,
  reducedMotion = false
): number {
  if (elapsedSec <= 0) return 0;
  if (reducedMotion) return 1;
  const u = omega * elapsedSec;
  if (u > 14) return 1;
  return 1 - (1 + u) * Math.exp(-u);
}

// ---------------------------------------------------------------------------
// §5.3 Multi-AI Cursor Timing, Anchors, 7-Slot Avoidance & Provenance Lines
// ---------------------------------------------------------------------------

export const AI_FADE_IN_MS = 180;
export const AI_READING_MIN_DWELL_MS = 900;
export const AI_TAKEOFF_STAGGER_MS = 150;
export const AI_FLIGHT_DURATION_MS = 650;
export const AI_RING_DEG_PER_SEC = 300;
export const AI_DONE_CLOSE_MS = 220;
export const AI_DONE_HOLD_MS = 400;
export const AI_FADE_OUT_MS = 320;
export const AI_PROVENANCE_FADE_IN_MS = 250;
export const AI_PROVENANCE_FADE_OUT_MS = 280;
export const MAX_RENDERED_AI_CURSORS = 24;
export const MAX_RENDERED_CURSORS = MAX_RENDERED_AI_CURSORS;

export const AI_PILL_HEIGHT = 24;

/** Exact 7 candidate offsets `[dx, dy]` from contract §5.3 (negative `dx` means right-aligned `dx - pillW`). */
export const AI_PILL_CANDIDATE_SLOTS: readonly (readonly [number, number])[] =
  Object.freeze([
    [12, 17],
    [12, 45],
    [-4, 17],
    [12, -32],
    [-4, -32],
    [12, 73],
    [-4, 45],
  ]);

const READING_LANE_FRACTIONS: readonly (readonly [number, number])[] = Object.freeze([
  [0.07, 0.09],
  [0.22, 0.37],
  [0.12, 0.65],
]);

export type AiActivityPhase =
  | "queued"
  | "reading"
  | "working"
  | "done"
  | "failed"
  | "canceled";

const PHASE_RANK: Record<AiActivityPhase, number> = {
  queued: 0,
  reading: 1,
  working: 2,
  done: 3,
  failed: 3,
  canceled: 3,
};

export function isTerminalAiPhase(phase: AiActivityPhase): boolean {
  return phase === "done" || phase === "failed" || phase === "canceled";
}

export interface AiActivityWorker {
  kind: string;
  label: string;
}

export interface AiActivityRequester {
  user_id: string;
  name: string;
  avatar_url?: string | null | undefined;
}

export interface AiActivityWire {
  id: string;
  seq: number;
  phase: AiActivityPhase;
  source_node_id: string | null;
  node_id: string | null;
  lane: number;
  color_index: number;
  worker: AiActivityWorker;
  action_label: string;
  requester: AiActivityRequester | null;
  started_at_ms: number;
  expires_at_ms: number;
}

export interface AiActivityInternal {
  wire: AiActivityWire;
  createdLocalMs: number;
  readingEnteredLocalMs: number | null;
  flightStartLocalMs: number | null;
  workingEnteredLocalMs: number | null;
  terminalLocalMs: number | null;
  snappedToWorking: boolean;
  isOptimistic: boolean;
}

export interface AiPillSlotInput {
  id: string;
  startedAtMs: number;
  tipX: number;
  tipY: number;
  pillW: number;
  pillH: number;
}

export interface AiPillSlotPlacement {
  id: string;
  offsetX: number;
  offsetY: number;
  slotIndex: number;
}

function compareActivityOrder(
  a: { startedAtMs: number; id: string },
  b: { startedAtMs: number; id: string }
): number {
  if (a.startedAtMs !== b.startedAtMs) return a.startedAtMs - b.startedAtMs;
  return a.id < b.id ? -1 : a.id > b.id ? 1 : 0;
}

/**
 * Contract §5.3 exact 7-slot deterministic pill avoidance (evaluated ONLY at resting endpoints):
 * `cost = k + (outOfViewport ? 300 : 0) + 200 * overlappingPlacedPills(+2px) + 100 * overlappingOtherTips([x-1..x+17, y-1..y+20])`.
 */
export function computeAiCursorPillOffsets(
  inputs: readonly AiPillSlotInput[],
  viewportW: number,
  viewportH: number
): Map<string, AiPillSlotPlacement> {
  const sorted = inputs.toSorted(compareActivityOrder);
  const placedX: number[] = [];
  const placedY: number[] = [];
  const placedW: number[] = [];
  const placedH: number[] = [];
  const result = new Map<string, AiPillSlotPlacement>();

  for (let i = 0; i < sorted.length; i++) {
    const item = sorted[i]!;
    const pw = item.pillW;
    const ph = item.pillH;
    const tipX = item.tipX;
    const tipY = item.tipY;

    let bestIdx = 0;
    let bestCost = Infinity;
    let bestOx = 12;
    let bestOy = 17;

    for (let k = 0; k < AI_PILL_CANDIDATE_SLOTS.length; k++) {
      const [dx, dy] = AI_PILL_CANDIDATE_SLOTS[k]!;
      const ox = dx < 0 ? dx - pw : dx;
      const oy = dy;
      const bx = tipX + ox;
      const by = tipY + oy;

      let cost = k;
      if (bx < 0 || by < 0 || bx + pw > viewportW || by + ph > viewportH) {
        cost += 300;
      }

      // Overlap with already-placed pills (+2px margin)
      for (let j = 0; j < placedX.length; j++) {
        const px = placedX[j]!;
        const py = placedY[j]!;
        if (
          bx - 2 < px + placedW[j]! &&
          bx + pw + 2 > px &&
          by - 2 < py + placedH[j]! &&
          by + ph + 2 > py
        ) {
          cost += 200;
        }
      }

      // Overlap with other cursor arrow tips ([x-1..x+17, y-1..y+20])
      for (let m = 0; m < sorted.length; m++) {
        if (m === i) continue;
        const other = sorted[m]!;
        if (
          bx < other.tipX + 17 &&
          bx + pw > other.tipX - 1 &&
          by < other.tipY + 20 &&
          by + ph > other.tipY - 1
        ) {
          cost += 100;
        }
      }

      if (cost < bestCost) {
        bestCost = cost;
        bestIdx = k;
        bestOx = ox;
        bestOy = oy;
      }
    }

    placedX.push(tipX + bestOx);
    placedY.push(tipY + bestOy);
    placedW.push(pw);
    placedH.push(ph);
    result.set(item.id, {
      id: item.id,
      offsetX: bestOx,
      offsetY: bestOy,
      slotIndex: bestIdx,
    });
  }

  return result;
}

/** Reading anchor tip position in screen coordinates on `sourceRect` (§5.3). */
export function computeReadingAnchorScreen(
  sourceRect: { x: number; y: number; w: number; h: number },
  camera: WhiteboardCamera,
  lane: number
): { x: number; y: number } {
  const safeLane = Math.max(0, Math.floor(lane));
  const [fx, fy] = READING_LANE_FRACTIONS[safeLane % 3]!;
  const extraShiftX = Math.floor(safeLane / 3) * 24;
  const tl = worldToScreen(camera, sourceRect.x, sourceRect.y);
  const sw = Math.max(1, sourceRect.w * camera.zoom);
  const sh = Math.max(1, sourceRect.h * camera.zoom);
  const maxLocalX = Math.max(0, sw - 16);
  const x = tl.x + Math.min(maxLocalX, sw * fx + extraShiftX);
  const y = tl.y + sh * fy;
  return { x, y };
}

/** Optical-center working anchor tip position on target card (§5.3). */
export function computeWorkingAnchorScreen(
  targetRect: { x: number; y: number; w: number; h: number },
  camera: WhiteboardCamera,
  pillW: number
): { x: number; y: number } {
  const center = worldToScreen(
    camera,
    targetRect.x + targetRect.w * 0.5,
    targetRect.y + targetRect.h * 0.5
  );
  return {
    x: center.x - (12 + pillW) * 0.5,
    y: center.y - 20.5,
  };
}

/**
 * Builds the rounded-elbow orthogonal SVG path (`r = 6`) from `sourceRect` right-center
 * to `targetRect` left-center with deterministic staggering for multiple lines from the same source.
 */
export function buildProvenancePath(
  sourceRect: { x: number; y: number; w: number; h: number },
  targetRect: { x: number; y: number; w: number; h: number },
  camera: WhiteboardCamera,
  indexOnSource: number,
  totalOnSource: number
): string {
  const sx1 = (sourceRect.x + sourceRect.w) * camera.zoom + camera.x;
  const scy = (sourceRect.y + sourceRect.h * 0.5) * camera.zoom + camera.y;
  const tx0 = targetRect.x * camera.zoom + camera.x;
  const tcy = (targetRect.y + targetRect.h * 0.5) * camera.zoom + camera.y;

  const centeredIdx = indexOnSource - (totalOnSource - 1) * 0.5;
  const maxStaggerY = Math.max(0, sourceRect.h * camera.zoom * 0.35);
  const staggerY = Math.max(-maxStaggerY, Math.min(maxStaggerY, centeredIdx * 12));
  const y0 = scy + staggerY;
  const y1 = tcy;

  if (Math.abs(y1 - y0) < 0.75) {
    return `M ${fmtCoord(sx1)} ${fmtCoord(y0)} L ${fmtCoord(tx0)} ${fmtCoord(y1)}`;
  }

  const dx = tx0 - sx1;
  const midBase = sx1 + dx * 0.5;
  const maxStaggerX = Math.max(0, Math.abs(dx) * 0.3);
  const staggerX = Math.max(-maxStaggerX, Math.min(maxStaggerX, centeredIdx * 10));
  const xm = midBase + staggerX;

  const dirX1 = xm >= sx1 ? 1 : -1;
  const dirX2 = tx0 >= xm ? 1 : -1;
  const dirY = y1 > y0 ? 1 : -1;

  const r = Math.min(
    6,
    Math.abs(y1 - y0) * 0.5,
    Math.abs(xm - sx1) * 0.5,
    Math.abs(tx0 - xm) * 0.5
  );

  if (r < 0.5) {
    return `M ${fmtCoord(sx1)} ${fmtCoord(y0)} L ${fmtCoord(xm)} ${fmtCoord(y0)} L ${fmtCoord(xm)} ${fmtCoord(y1)} L ${fmtCoord(tx0)} ${fmtCoord(y1)}`;
  }

  return [
    `M ${fmtCoord(sx1)} ${fmtCoord(y0)}`,
    `L ${fmtCoord(xm - dirX1 * r)} ${fmtCoord(y0)}`,
    `Q ${fmtCoord(xm)} ${fmtCoord(y0)} ${fmtCoord(xm)} ${fmtCoord(y0 + dirY * r)}`,
    `L ${fmtCoord(xm)} ${fmtCoord(y1 - dirY * r)}`,
    `Q ${fmtCoord(xm)} ${fmtCoord(y1)} ${fmtCoord(xm + dirX2 * r)} ${fmtCoord(y1)}`,
    `L ${fmtCoord(tx0)} ${fmtCoord(y1)}`,
  ].join(" ");
}

/**
 * Concise prompt summary for `action_label`: `<= 6` CJK grapheme clusters or `<= 16` ASCII chars.
 */
export function summarizeActionLabel(prompt: string | null | undefined): string {
  if (!prompt) return "";
  const trimmed = prompt.trim().replace(/\s+/g, " ");
  if (!trimmed) return "";
  const chars = Array.from(trimmed);
  const hasCjk = /[\u3040-\u30ff\u3400-\u9fff\uf900-\ufaff\uac00-\ud7af]/.test(trimmed);
  const maxLen = hasCjk ? 6 : 16;
  if (chars.length <= maxLen) return trimmed;
  return chars.slice(0, maxLen).join("").trimEnd();
}

export interface AiCursorRenderSnapshot {
  id: string;
  phase: AiActivityPhase;
  colorIndex: number;
  colorHex: string;
  darkColorHex: string;
  workerKind: string;
  workerLabel: string;
  actionLabel: string;
  requester: AiActivityRequester | null;
  isSelf: boolean;
  isCompact: boolean;
  /** Screen coordinates of cursor arrow tip `(0,0)` */
  tipX: number;
  tipY: number;
  /** Pill offset relative to tip */
  pillOffsetX: number;
  pillOffsetY: number;
  /** Overall cursor opacity `[0..1]` */
  opacity: number;
  /** Progress ring fraction `[0..1]` (`0` in queued, `0.25` in reading/working, `0.25->1` in done) */
  ringProgress: number;
  /** Progress ring rotation in degrees */
  ringRotationDeg: number;
  /** Source/target rects for provenance dashed line */
  sourceNodeId: string | null;
  targetNodeId: string;
  provenanceOpacity: number;
  lane: number;
  startedAtMs: number;
}

export interface ProvenanceLineSnapshot {
  id: string;
  pathD: string;
  colorHex: string;
  darkColorHex: string;
  opacity: number;
}

function measureAiLabelWidth(str: string): number {
  let px = 0;
  for (const ch of str) {
    px += ch.charCodeAt(0) > 255 ? 12 : 6.8;
  }
  return px;
}

/** Estimates pill width in screen px without DOM reflow (matches 12px Inter/SF metrics). */
export function estimateAiPillWidth(
  workerLabel: string,
  actionLabel: string,
  hasRequester: boolean,
  isCompact: boolean
): number {
  if (isCompact && hasRequester) return 24;
  const workerW = measureAiLabelWidth(workerLabel);
  const actionW = actionLabel ? 5 + measureAiLabelWidth(actionLabel) : 0;
  // With requester: 4px pad + 16px avatar + 7px gap + text + 10px right pad = 37 + text
  // Without requester: 10px left + text + 10px right = 20 + text
  const base = hasRequester ? 37 : 20;
  return Math.ceil(base + workerW + actionW);
}

// ---------------------------------------------------------------------------
// Realtime Wire Types, State Machine & Collab Controller
// ---------------------------------------------------------------------------

export const COLLAB_SEND_INTERVAL_MS = 33; // 30Hz max send rate for `live` drag ops
export const REMOTE_LIVE_STALE_MS = 1_500;

export const WS_CLOSE_REVOKED_OR_ENDED = 4004;
export const WS_CLOSE_SILENCE = 4008;
export const WS_CLOSE_LIFETIME = 4010;

export type CollabConnectionState =
  | "disconnected"
  | "connecting"
  | "connected"
  | "reconnecting"
  | "readonly_ended";

export interface RemoteLiveOp {
  id: string;
  x: number;
  y: number;
  w: number;
  h: number;
  ts?: number | undefined;
  te?: number | undefined;
}

interface RemoteLivePeerEntry {
  connId: string;
  colorIndex: number;
  ops: Map<string, { op: RemoteLiveOp; receivedAtMs: number }>;
}

export interface RemoteDragGhost {
  nodeId: string;
  connId: string;
  colorHex: string;
  x: number;
  y: number;
  w: number;
  h: number;
}

export interface RemoteSettleAnim {
  nodeId: string;
  x: Spring1DState;
  y: Spring1DState;
  w: Spring1DState;
  h: Spring1DState;
  targetX: number;
  targetY: number;
  targetW: number;
  targetH: number;
}

/** Minimal WebSocket interface so unit tests can inject a deterministic mock socket. */
export interface CollabWebSocketLike {
  readonly readyState: number;
  onopen: ((ev: unknown) => void) | null;
  onmessage: ((ev: { data: unknown }) => void) | null;
  onclose: ((ev: { code: number; reason?: string }) => void) | null;
  onerror: ((ev: unknown) => void) | null;
  send(data: string): void;
  close(code?: number, reason?: string): void;
}

export interface CollabClock {
  now(): number;
  after(ms: number, fn: () => void): CancelUiTimer;
}

export interface CollabControllerOptions {
  mintTicket: () => Promise<WhiteboardRealtimeTicketResult>;
  createWebSocket?: (url: string) => CollabWebSocketLike;
  clock?: CollabClock;
  myUserId?: string | null;
  onRemoteRevision?: (
    rev: string,
    prevRev: string | null,
    connId: string | null
  ) => void;
  onActivitiesChanged?: () => void;
  onHelloReceived?: () => void;
  onConnectionStateChanged?: (state: CollabConnectionState) => void;
  onCanWriteChanged?: (canWrite: boolean) => void;
  onAnimationNeeded?: () => void;
  getCommittedNodeRect?: (
    nodeId: string
  ) => { x: number; y: number; w: number; h: number } | null;
}

const WS_OPEN = 1;
const RECONNECT_BACKOFF_MS = [500, 1000, 2000, 4000, 8000, 15000] as const;
const PING_INTERVAL_MS = 25_000;

function hashConnColorIndex(connId: string): number {
  let h = 0;
  for (let i = 0; i < connId.length; i++) {
    h = (h * 31 + connId.charCodeAt(i)) | 0;
  }
  return Math.abs(h) % COLLAB_PEER_PALETTE.length;
}

function parseAiActivityWire(raw: unknown): AiActivityWire | null {
  if (!raw || typeof raw !== "object") return null;
  const o = raw as Record<string, unknown>;
  if (typeof o.id !== "string" || !o.id) return null;
  const phase = o.phase;
  if (
    phase !== "queued" &&
    phase !== "reading" &&
    phase !== "working" &&
    phase !== "done" &&
    phase !== "failed" &&
    phase !== "canceled"
  ) {
    return null;
  }
  const seq = typeof o.seq === "number" && Number.isFinite(o.seq) ? o.seq : 0;
  const workerRaw =
    o.worker && typeof o.worker === "object"
      ? (o.worker as Record<string, unknown>)
      : null;
  const workerKind =
    workerRaw && typeof workerRaw.kind === "string" ? workerRaw.kind : "image_model";
  const workerLabel =
    workerRaw && typeof workerRaw.label === "string" ? workerRaw.label : "AI";

  let requester: AiActivityRequester | null = null;
  if (o.requester && typeof o.requester === "object") {
    const r = o.requester as Record<string, unknown>;
    if (typeof r.user_id === "string" && r.user_id) {
      requester = {
        user_id: r.user_id,
        name: typeof r.name === "string" ? r.name : "",
        avatar_url:
          typeof r.avatar_url === "string" || r.avatar_url === null
            ? r.avatar_url
            : null,
      };
    }
  }

  return {
    id: o.id,
    seq,
    phase,
    source_node_id: typeof o.source_node_id === "string" ? o.source_node_id : null,
    node_id: typeof o.node_id === "string" ? o.node_id : null,
    lane:
      typeof o.lane === "number" && Number.isFinite(o.lane)
        ? Math.max(0, Math.floor(o.lane))
        : 0,
    color_index:
      typeof o.color_index === "number" && Number.isFinite(o.color_index)
        ? Math.floor(o.color_index)
        : defaultColorIndexForWorkerKind(workerKind),
    worker: { kind: workerKind, label: workerLabel },
    action_label: typeof o.action_label === "string" ? o.action_label : "",
    requester,
    started_at_ms:
      typeof o.started_at_ms === "number" && Number.isFinite(o.started_at_ms)
        ? o.started_at_ms
        : 0,
    expires_at_ms:
      typeof o.expires_at_ms === "number" && Number.isFinite(o.expires_at_ms)
        ? o.expires_at_ms
        : 0,
  };
}

export class WhiteboardCollabController {
  private readonly opts: CollabControllerOptions;
  private readonly clock: CollabClock;
  private readonly createWebSocket: (url: string) => CollabWebSocketLike;

  private state: CollabConnectionState = "disconnected";
  private receivedHello = false;
  private socket: CollabWebSocketLike | null = null;
  private ticket: WhiteboardRealtimeTicket | null = null;
  private connId: string | null = null;
  private localActor: WhiteboardRealtimeActor | null = null;
  private lastCanWrite: boolean | null = null;
  private myUserIdOverride: string | null;
  private readonly hlc = new HlcClock("local");

  /** Live card drag previews keyed by remote `conn_id`. */
  private remoteLive = new Map<string, RemoteLivePeerEntry>();
  private localDraggingNodeIds = new Set<string>();
  /** First-holder ownership per nodeId: `"local"` or remote `conn_id`. */
  private dragHolders = new Map<string, string>();
  private settleAnims = new Map<string, RemoteSettleAnim>();

  /** Active & fading-out AI activities keyed by `activity.id`. */
  private activities = new Map<string, AiActivityInternal>();
  private activitiesVersion = 0;

  /** O(1) cache for virtual placeholder nodes across same-frame render + overlay sync. */
  private virtualCacheDocRef: readonly WhiteboardNode[] | null = null;
  private virtualCacheDocLen = -1;
  private virtualCacheActVer = -1;
  private virtualCacheResult: WhiteboardNode[] = [];

  /** O(1) node lookup index cache for 240Hz `computeAiFrame`. */
  private aiFrameNodeMapRef: readonly WhiteboardNode[] | null = null;
  private aiFrameNodeMapLen = -1;
  private aiFrameNodeMap = new Map<string, WhiteboardNode>();

  private lastLiveSentMs = -Infinity;
  private pendingLiveOps: RemoteLiveOp[] | null = null;
  private liveFlushTimer: CancelUiTimer | null = null;

  private reconnectAttempt = 0;
  private reconnectTimer: CancelUiTimer | null = null;
  private pingTimer: CancelUiTimer | null = null;
  private disposed = false;

  /** Zoom settle tracking for compact folded mode (§5.2). */
  private lastZoom = 1;
  private lastZoomChangedMs = -Infinity;

  constructor(opts: CollabControllerOptions) {
    this.opts = opts;
    this.myUserIdOverride = opts.myUserId ?? null;
    this.clock = opts.clock ?? {
      now: () => uiClock.now(),
      after: (ms, fn) => uiClock.after(ms, fn),
    };
    this.createWebSocket =
      opts.createWebSocket ??
      ((url: string) => new WebSocket(url) as unknown as CollabWebSocketLike);
  }

  // ---------------------------------------------------------------------------
  // Lifecycle
  // ---------------------------------------------------------------------------

  getConnectionState(): CollabConnectionState {
    return this.state;
  }

  hasReceivedHello(): boolean {
    return this.receivedHello;
  }

  getConnId(): string | null {
    return this.connId;
  }

  getLocalActor(): WhiteboardRealtimeActor | null {
    return this.localActor;
  }

  canWrite(): boolean | null {
    return this.localActor ? this.localActor.can_write : null;
  }

  getMyUserId(): string | null {
    return this.localActor?.user_id ?? this.myUserIdOverride;
  }

  setMyUserId(userId: string | null): void {
    this.myUserIdOverride = userId;
  }

  getHlcClock(): HlcClock {
    return this.hlc;
  }

  isReadOnlyEnded(): boolean {
    return this.state === "readonly_ended";
  }

  async connect(): Promise<void> {
    if (this.disposed || this.state === "readonly_ended") return;
    if (this.state === "connecting" || this.state === "connected") return;
    this.clearTimers();
    this.setState(this.reconnectAttempt > 0 ? "reconnecting" : "connecting");

    const res = await this.opts.mintTicket();
    if (this.disposed || this.isReadOnlyEnded()) return;

    if (res.kind === "error") {
      if (res.status === 403 || res.status === 404 || res.status === 410) {
        this.setState("readonly_ended");
        return;
      }
      // Non-transient protocol/schema validation or client-contract errors must not
      // trigger an unbounded reconnect loop or leave "Reconnecting…" stuck on screen.
      if (
        res.nonRetryable === true ||
        (res.status !== undefined &&
          ((res.status >= 200 && res.status < 300) ||
            res.status === 400 ||
            res.status === 401 ||
            res.status === 422))
      ) {
        this.reconnectAttempt = 0;
        this.setState("disconnected");
        return;
      }
      this.scheduleReconnect();
      return;
    }

    this.ticket = res.ticket;
    this.connId = res.ticket.conn_id;
    this.localActor = res.ticket.actor;
    if (this.lastCanWrite !== res.ticket.actor.can_write) {
      this.lastCanWrite = res.ticket.actor.can_write;
      this.opts.onCanWriteChanged?.(res.ticket.actor.can_write);
    }
    this.hlc.setActorId(res.ticket.actor.user_id);
    this.hlc.syncServerTime(res.ticket.server_now_ms, this.clock.now());

    const wsUrl = this.buildWsUrl(res.ticket.ws_url, res.ticket.ticket);
    let ws: CollabWebSocketLike;
    try {
      ws = this.createWebSocket(wsUrl);
    } catch {
      this.scheduleReconnect();
      return;
    }
    this.socket = ws;

    /* oxlint-disable unicorn/prefer-add-event-listener */
    ws.onopen = () => {
      if (this.disposed || this.socket !== ws) return;
      this.reconnectAttempt = 0;
      this.setState("connected");
      this.schedulePing();
    };

    ws.onmessage = (ev) => {
      if (this.disposed || this.socket !== ws) return;
      if (typeof ev.data !== "string") return;
      this.handleServerMessage(ev.data);
    };

    ws.onerror = () => {
      // onclose handles reconnect / state transition.
    };

    ws.onclose = (ev) => {
      if (this.socket === ws) this.socket = null;
      this.clearPingTimer();
      if (this.disposed) return;

      if (ev.code === WS_CLOSE_REVOKED_OR_ENDED) {
        this.remoteLive.clear();
        this.dragHolders.clear();
        this.setState("readonly_ended");
        return;
      }

      // 4008 (3m silence), 4010 (1h lifetime), or network drop -> silent reconnect.
      this.scheduleReconnect();
    };
    /* oxlint-enable unicorn/prefer-add-event-listener */
  }

  disconnect(): void {
    this.disposed = true;
    this.clearTimers();
    if (this.socket) {
      try {
        this.socket.close(1000, "client_disconnect");
      } catch {
        // ignore close errors
      }
      this.socket = null;
    }
    this.receivedHello = false;
    this.lastCanWrite = null;
    this.remoteLive.clear();
    this.dragHolders.clear();
    this.settleAnims.clear();
    this.activities.clear();
    this.activitiesVersion += 1;
    this.virtualCacheDocRef = null;
    this.virtualCacheDocLen = -1;
    this.virtualCacheActVer = -1;
    this.virtualCacheResult = [];
    this.aiFrameNodeMapRef = null;
    this.aiFrameNodeMapLen = -1;
    this.aiFrameNodeMap.clear();
    this.setState("disconnected");
  }

  private buildWsUrl(wsUrl: string, ticket: string): string {
    const sep = wsUrl.includes("?") ? "&" : "?";
    return wsUrl.includes("ticket=")
      ? wsUrl
      : `${wsUrl}${sep}ticket=${encodeURIComponent(ticket)}`;
  }

  private setState(next: CollabConnectionState): void {
    if (this.state === next) return;
    this.state = next;
    this.opts.onConnectionStateChanged?.(next);
  }

  private scheduleReconnect(): void {
    if (this.disposed || this.state === "readonly_ended") return;
    this.setState("reconnecting");
    const idx = Math.min(this.reconnectAttempt, RECONNECT_BACKOFF_MS.length - 1);
    const delay = RECONNECT_BACKOFF_MS[idx]!;
    this.reconnectAttempt += 1;
    this.reconnectTimer?.();
    this.reconnectTimer = this.clock.after(delay, () => {
      this.reconnectTimer = null;
      void this.connect();
    });
  }

  private schedulePing(): void {
    this.clearPingTimer();
    this.pingTimer = this.clock.after(PING_INTERVAL_MS, () => {
      this.pingTimer = null;
      if (this.socket && this.socket.readyState === WS_OPEN) {
        this.sendRaw({ t: "ping" });
        this.schedulePing();
      }
    });
  }

  private clearPingTimer(): void {
    this.pingTimer?.();
    this.pingTimer = null;
  }

  private clearTimers(): void {
    this.clearPingTimer();
    this.reconnectTimer?.();
    this.reconnectTimer = null;
    this.liveFlushTimer?.();
    this.liveFlushTimer = null;
  }

  private sendRaw(payload: Record<string, unknown>): void {
    if (!this.socket || this.socket.readyState !== WS_OPEN) return;
    try {
      this.socket.send(JSON.stringify(payload));
    } catch {
      // socket errors trigger onclose
    }
  }

  // ---------------------------------------------------------------------------
  // Outgoing Throttled `live` Drag Preview Frames (Max 30Hz)
  // ---------------------------------------------------------------------------

  sendLiveOps(ops: readonly RemoteLiveOp[]): void {
    if (this.state !== "connected") return;
    if (this.localActor && !this.localActor.can_write) return;

    const now = this.clock.now();
    const elapsed = now - this.lastLiveSentMs;
    const copy = ops.map((op) => ({ ...op }));

    if (elapsed >= COLLAB_SEND_INTERVAL_MS) {
      this.lastLiveSentMs = now;
      this.pendingLiveOps = null;
      this.sendRaw({ t: "live", ops: copy });
      return;
    }

    this.pendingLiveOps = copy;
    if (!this.liveFlushTimer) {
      this.liveFlushTimer = this.clock.after(
        Math.max(1, COLLAB_SEND_INTERVAL_MS - elapsed),
        () => {
          this.liveFlushTimer = null;
          if (this.pendingLiveOps && this.state === "connected") {
            this.lastLiveSentMs = this.clock.now();
            this.sendRaw({ t: "live", ops: this.pendingLiveOps });
            this.pendingLiveOps = null;
          }
        }
      );
    }
  }

  /** Marks which nodes the local user is actively dragging (first-holder wins real card). */
  setLocalDraggingNodes(nodeIds: readonly string[]): void {
    const next = new Set(nodeIds);
    for (const id of this.localDraggingNodeIds) {
      if (!next.has(id) && this.dragHolders.get(id) === "local") {
        this.dragHolders.delete(id);
      }
    }
    for (const id of next) {
      if (!this.dragHolders.has(id)) {
        this.dragHolders.set(id, "local");
      }
    }
    this.localDraggingNodeIds = next;
  }

  // ---------------------------------------------------------------------------
  // Local Optimistic AI Activity (Solo / Before Server Echo Arrives)
  // ---------------------------------------------------------------------------

  startOptimisticAiActivity(input: {
    id: string;
    sourceNodeId: string | null;
    nodeId: string;
    workerKind: string;
    workerLabel: string;
    actionLabel: string;
    requester?: AiActivityRequester | null;
    nowMs?: number;
  }): void {
    const now = input.nowMs ?? this.clock.now();
    const existing = this.activities.get(input.id);
    // If server already drove this activity, never overwrite with optimistic state.
    if (existing && !existing.isOptimistic) return;

    const usedLanes = new Set<number>();
    for (const entry of this.activities.values()) {
      if (
        !isTerminalAiPhase(entry.wire.phase) &&
        entry.wire.source_node_id === input.sourceNodeId
      ) {
        usedLanes.add(entry.wire.lane);
      }
    }
    let lane = 0;
    while (usedLanes.has(lane)) lane += 1;

    const requester: AiActivityRequester | null =
      input.requester !== undefined
        ? input.requester
        : this.localActor
          ? {
              user_id: this.localActor.user_id,
              name: this.localActor.display_name,
              avatar_url: this.localActor.avatar_url ?? null,
            }
          : this.myUserIdOverride
            ? { user_id: this.myUserIdOverride, name: "You", avatar_url: null }
            : null;

    const initialPhase: AiActivityPhase = input.sourceNodeId ? "reading" : "working";
    const wire: AiActivityWire = {
      id: input.id,
      seq: 0,
      phase: initialPhase,
      source_node_id: input.sourceNodeId,
      node_id: input.nodeId,
      lane,
      color_index: defaultColorIndexForWorkerKind(input.workerKind),
      worker: { kind: input.workerKind, label: input.workerLabel },
      action_label: input.actionLabel,
      requester,
      started_at_ms: now,
      expires_at_ms: now + 90_000,
    };

    this.activities.set(input.id, {
      wire,
      createdLocalMs: now,
      readingEnteredLocalMs: initialPhase === "reading" ? now : null,
      flightStartLocalMs:
        initialPhase === "reading"
          ? now + AI_READING_MIN_DWELL_MS + lane * AI_TAKEOFF_STAGGER_MS
          : null,
      workingEnteredLocalMs: initialPhase === "working" ? now : null,
      terminalLocalMs: null,
      snappedToWorking: initialPhase === "working",
      isOptimistic: true,
    });
    this.activitiesVersion += 1;
    this.opts.onActivitiesChanged?.();
    this.opts.onAnimationNeeded?.();
  }

  finishOptimisticAiActivity(
    id: string,
    phase: "done" | "failed" | "canceled",
    nowMs?: number
  ): void {
    const entry = this.activities.get(id);
    if (!entry) return;
    if (isTerminalAiPhase(entry.wire.phase)) return;
    const now = nowMs ?? this.clock.now();
    entry.wire = { ...entry.wire, phase };
    entry.terminalLocalMs = now;
    this.activitiesVersion += 1;
    this.opts.onActivitiesChanged?.();
    this.opts.onAnimationNeeded?.();
  }

  // ---------------------------------------------------------------------------
  // Incoming Server Messages
  // ---------------------------------------------------------------------------

  /** Exposed for deterministic unit tests and socket message dispatch. */
  handleServerMessage(raw: string): void {
    let msg: Record<string, unknown>;
    try {
      const parsed = JSON.parse(raw);
      if (!parsed || typeof parsed !== "object") return;
      msg = parsed as Record<string, unknown>;
    } catch {
      return;
    }

    const now = this.clock.now();
    const t = msg.t;

    if (t === "hello") {
      this.receivedHello = true;
      if (typeof msg.conn_id === "string") this.connId = msg.conn_id;
      const serverNowMs =
        typeof msg.server_now_ms === "number" ? msg.server_now_ms : now;
      if (typeof msg.server_now_ms === "number") {
        this.hlc.syncServerTime(msg.server_now_ms, now);
      }
      this.remoteLive.clear();
      this.dragHolders.clear();
      this.reconcileHelloActivities(msg.activities, serverNowMs, now);
      if (typeof msg.revision === "string" && msg.revision) {
        this.opts.onRemoteRevision?.(msg.revision, null, null);
      }
      this.opts.onHelloReceived?.();
      this.opts.onActivitiesChanged?.();
      if (this.activities.size > 0) {
        this.opts.onAnimationNeeded?.();
      }
      return;
    }

    if (t === "ai_activity") {
      const wire = parseAiActivityWire(msg);
      if (!wire) return;
      this.applyAiActivityFrame(wire, now);
      return;
    }

    if (t === "live") {
      const cid = typeof msg.conn_id === "string" ? msg.conn_id : null;
      if (!cid || cid === this.connId) return;
      const ops = Array.isArray(msg.ops) ? msg.ops : [];
      let entry = this.remoteLive.get(cid);
      if (!entry) {
        if (ops.length === 0) return;
        const colorIndex =
          typeof msg.color_index === "number"
            ? msg.color_index
            : hashConnColorIndex(cid);
        entry = { connId: cid, colorIndex, ops: new Map() };
        this.remoteLive.set(cid, entry);
      }

      const activeIds = new Set<string>();
      for (const rawOp of ops) {
        if (!rawOp || typeof rawOp !== "object") continue;
        const op = rawOp as Record<string, unknown>;
        if (
          typeof op.id !== "string" ||
          typeof op.x !== "number" ||
          typeof op.y !== "number" ||
          typeof op.w !== "number" ||
          typeof op.h !== "number"
        ) {
          continue;
        }
        activeIds.add(op.id);
        const parsedOp: RemoteLiveOp = {
          id: op.id,
          x: op.x,
          y: op.y,
          w: op.w,
          h: op.h,
          ...(typeof op.ts === "number" ? { ts: op.ts } : {}),
          ...(typeof op.te === "number" ? { te: op.te } : {}),
        };
        entry.ops.set(op.id, { op: parsedOp, receivedAtMs: now });
        this.settleAnims.delete(op.id);
        if (!this.dragHolders.has(op.id)) {
          this.dragHolders.set(op.id, cid);
        }
      }

      for (const [nodeId, prev] of entry.ops.entries()) {
        if (!activeIds.has(nodeId)) {
          entry.ops.delete(nodeId);
          if (this.dragHolders.get(nodeId) === cid) {
            this.dragHolders.delete(nodeId);
          }
          this.startSettleForNode(nodeId, prev.op);
        }
      }

      if (entry.ops.size === 0) {
        this.remoteLive.delete(cid);
      }
      this.opts.onAnimationNeeded?.();
      return;
    }

    if (t === "rev") {
      const rev = typeof msg.rev === "string" ? msg.rev : null;
      const prevRev = typeof msg.prev_rev === "string" ? msg.prev_rev : null;
      const actorConnId = typeof msg.conn_id === "string" ? msg.conn_id : null;
      if (rev && actorConnId !== this.connId) {
        this.opts.onRemoteRevision?.(rev, prevRev, actorConnId);
      }
      return;
    }

    if (t === "pong") {
      if (typeof msg.server_now_ms === "number") {
        this.hlc.syncServerTime(msg.server_now_ms, now);
      }
    }
  }

  private reconcileHelloActivities(
    rawActivities: unknown,
    serverNowMs: number,
    localNowMs: number
  ): void {
    const incomingIds = new Set<string>();
    if (Array.isArray(rawActivities)) {
      for (const raw of rawActivities) {
        const wire = parseAiActivityWire(raw);
        if (!wire) continue;
        if (isTerminalAiPhase(wire.phase)) continue;
        if (wire.expires_at_ms > 0 && wire.expires_at_ms <= serverNowMs) continue;
        incomingIds.add(wire.id);

        const existing = this.activities.get(wire.id);
        if (existing && !existing.isOptimistic && existing.wire.seq >= wire.seq) {
          continue;
        }
        // Late-join / reconnect: snap directly onto target placeholder card (no reading/flight replay!).
        this.activities.set(wire.id, {
          wire,
          createdLocalMs: localNowMs,
          readingEnteredLocalMs: null,
          flightStartLocalMs: null,
          workingEnteredLocalMs: localNowMs,
          terminalLocalMs: null,
          snappedToWorking: true,
          isOptimistic: false,
        });
      }
    }

    // Drop any stale non-optimistic activities absent from server snapshot.
    for (const [id, entry] of this.activities.entries()) {
      if (
        !entry.isOptimistic &&
        !incomingIds.has(id) &&
        !isTerminalAiPhase(entry.wire.phase)
      ) {
        entry.wire = { ...entry.wire, phase: "canceled" };
        entry.terminalLocalMs = localNowMs;
      }
    }
    this.activitiesVersion += 1;
  }

  private applyAiActivityFrame(wire: AiActivityWire, localNowMs: number): void {
    const existing = this.activities.get(wire.id);
    if (existing) {
      if (!existing.isOptimistic) {
        // Strict monotonic seq & phase guard
        if (wire.seq <= existing.wire.seq) return;
        if (PHASE_RANK[wire.phase] < PHASE_RANK[existing.wire.phase]) return;
      }

      const prevPhase = existing.wire.phase;
      existing.wire = wire;
      existing.isOptimistic = false;

      if (wire.phase === "reading" && existing.readingEnteredLocalMs === null) {
        existing.readingEnteredLocalMs = localNowMs;
      } else if (wire.phase === "working") {
        if (existing.workingEnteredLocalMs === null) {
          existing.workingEnteredLocalMs = localNowMs;
        }
        if (
          !existing.snappedToWorking &&
          existing.readingEnteredLocalMs !== null &&
          existing.flightStartLocalMs === null &&
          wire.source_node_id
        ) {
          const minTakeoff = existing.readingEnteredLocalMs + AI_READING_MIN_DWELL_MS;
          const baseTakeoff = Math.max(localNowMs, minTakeoff);
          existing.flightStartLocalMs = baseTakeoff + wire.lane * AI_TAKEOFF_STAGGER_MS;
        } else if (!wire.source_node_id) {
          existing.snappedToWorking = true;
        }
      } else if (isTerminalAiPhase(wire.phase) && !isTerminalAiPhase(prevPhase)) {
        existing.terminalLocalMs = localNowMs;
      }

      this.activitiesVersion += 1;
      this.opts.onActivitiesChanged?.();
      this.opts.onAnimationNeeded?.();
      return;
    }

    // Brand-new activity
    if (isTerminalAiPhase(wire.phase)) {
      // Never spawn a cursor for an already-finished unknown activity.
      return;
    }

    const isReading =
      wire.phase === "reading" || (wire.phase === "queued" && !!wire.source_node_id);
    const snapDirect = wire.phase === "working" && !wire.source_node_id;
    this.activities.set(wire.id, {
      wire,
      createdLocalMs: localNowMs,
      readingEnteredLocalMs: isReading ? localNowMs : null,
      flightStartLocalMs:
        wire.phase === "working" && wire.source_node_id
          ? localNowMs + AI_READING_MIN_DWELL_MS + wire.lane * AI_TAKEOFF_STAGGER_MS
          : null,
      workingEnteredLocalMs: wire.phase === "working" ? localNowMs : null,
      terminalLocalMs: null,
      snappedToWorking: snapDirect,
      isOptimistic: false,
    });
    this.activitiesVersion += 1;
    this.opts.onActivitiesChanged?.();
    this.opts.onAnimationNeeded?.();
  }

  private startSettleForNode(nodeId: string, lastOp: RemoteLiveOp): void {
    const committed = this.opts.getCommittedNodeRect?.(nodeId);
    if (!committed) return;
    const dx = Math.abs(lastOp.x - committed.x);
    const dy = Math.abs(lastOp.y - committed.y);
    const dw = Math.abs(lastOp.w - committed.w);
    const dh = Math.abs(lastOp.h - committed.h);
    if (dx < 0.5 && dy < 0.5 && dw < 0.5 && dh < 0.5) return;

    this.settleAnims.set(nodeId, {
      nodeId,
      x: { value: lastOp.x, velocity: 0 },
      y: { value: lastOp.y, velocity: 0 },
      w: { value: lastOp.w, velocity: 0 },
      h: { value: lastOp.h, velocity: 0 },
      targetX: committed.x,
      targetY: committed.y,
      targetW: committed.w,
      targetH: committed.h,
    });
    this.opts.onAnimationNeeded?.();
  }

  // ---------------------------------------------------------------------------
  // Per-Frame Tick (AI Activity Lifecycle, Stale Live Expiry, Settle Springs)
  // ---------------------------------------------------------------------------

  /**
   * Advances AI activity lifecycles, expires stale `live` ops (> 1500ms) and expired
   * AI activities (`expires_at_ms`), and steps conflict settle springs.
   * Returns `{ needsAnotherFrame }`: when 0 activities, 0 live ops, and 0 settle anims
   * remain, returns `false` so the rAF loop stops completely (`idle_2s == 0`).
   */
  tick(
    nowMs: number,
    dtSec: number,
    currentCamera: WhiteboardCamera
  ): { needsAnotherFrame: boolean } {
    let needsAnotherFrame = false;

    // Track zoom changes for compact folded pill evaluation (§5.2)
    if (Math.abs(currentCamera.zoom - this.lastZoom) > 1e-4) {
      this.lastZoom = currentCamera.zoom;
      this.lastZoomChangedMs = nowMs;
    }

    // 1. AI activities lifecycle & expiration
    const effectiveServerNow = nowMs + this.hlc.getServerOffsetMs();
    for (const [id, entry] of this.activities.entries()) {
      // Promote optimistic reading -> working automatically after dwell
      if (
        entry.isOptimistic &&
        entry.wire.phase === "reading" &&
        entry.flightStartLocalMs !== null &&
        nowMs >= entry.flightStartLocalMs
      ) {
        entry.wire = { ...entry.wire, phase: "working" };
        entry.workingEnteredLocalMs = nowMs;
        this.activitiesVersion += 1;
      }

      // Check server expiry (`expires_at_ms`)
      if (
        !isTerminalAiPhase(entry.wire.phase) &&
        entry.wire.expires_at_ms > 0 &&
        effectiveServerNow >= entry.wire.expires_at_ms
      ) {
        entry.wire = { ...entry.wire, phase: "canceled" };
        entry.terminalLocalMs = nowMs;
        this.activitiesVersion += 1;
      }

      if (isTerminalAiPhase(entry.wire.phase) && entry.terminalLocalMs !== null) {
        const sinceTerm = nowMs - entry.terminalLocalMs;
        const totalOutMs =
          entry.wire.phase === "done"
            ? AI_DONE_CLOSE_MS + AI_DONE_HOLD_MS + AI_FADE_OUT_MS
            : AI_FADE_OUT_MS;
        if (sinceTerm >= totalOutMs) {
          this.activities.delete(id);
          this.activitiesVersion += 1;
          continue;
        }
      }

      needsAnotherFrame = true;
    }

    // 2. Stale live drag ops (> 1500ms)
    for (const [cid, peer] of this.remoteLive.entries()) {
      for (const [nodeId, entry] of peer.ops.entries()) {
        if (nowMs - entry.receivedAtMs >= REMOTE_LIVE_STALE_MS) {
          peer.ops.delete(nodeId);
          if (this.dragHolders.get(nodeId) === cid) {
            this.dragHolders.delete(nodeId);
          }
          this.startSettleForNode(nodeId, entry.op);
        } else {
          needsAnotherFrame = true;
        }
      }
      if (peer.ops.size === 0) {
        this.remoteLive.delete(cid);
      }
    }

    // 3. Conflict settle springs (ω = 16)
    for (const [nodeId, anim] of this.settleAnims.entries()) {
      const sx = stepCriticallyDampedSpring(
        anim.x,
        anim.targetX,
        CONFLICT_SETTLE_SPRING_OMEGA,
        dtSec,
        0.2
      );
      const sy = stepCriticallyDampedSpring(
        anim.y,
        anim.targetY,
        CONFLICT_SETTLE_SPRING_OMEGA,
        dtSec,
        0.2
      );
      const sw = stepCriticallyDampedSpring(
        anim.w,
        anim.targetW,
        CONFLICT_SETTLE_SPRING_OMEGA,
        dtSec,
        0.2
      );
      const sh = stepCriticallyDampedSpring(
        anim.h,
        anim.targetH,
        CONFLICT_SETTLE_SPRING_OMEGA,
        dtSec,
        0.2
      );
      anim.x = { value: sx.value, velocity: sx.velocity };
      anim.y = { value: sy.value, velocity: sy.velocity };
      anim.w = { value: sw.value, velocity: sw.velocity };
      anim.h = { value: sh.value, velocity: sh.velocity };
      if (sx.settled && sy.settled && sw.settled && sh.settled) {
        this.settleAnims.delete(nodeId);
      } else {
        needsAnotherFrame = true;
      }
    }

    return { needsAnotherFrame };
  }

  // ---------------------------------------------------------------------------
  // Virtual Skeleton Fallback (§5.4) & Multi-AI Cursor Frame Snapshot
  // ---------------------------------------------------------------------------

  hasActiveActivities(): boolean {
    return this.activities.size > 0;
  }

  getActivities(): readonly AiActivityWire[] {
    return [...this.activities.values()].map((e) => e.wire);
  }

  /**
   * Computes deterministic virtual skeleton nodes for Chat-driven `ai_activity`
   * entries whose `node_id` is `null` or not yet present in `.cboard.json` (§5.4).
   * Caps upfront to `MAX_RENDERED_AI_CURSORS` (24) most recently started activities
   * and caches the result in O(1) by `(docNodesRef, docNodes.length, activitiesVersion)`.
   */
  getVirtualPlaceholderNodes(docNodes: readonly WhiteboardNode[]): WhiteboardNode[] {
    if (this.activities.size === 0) {
      if (this.virtualCacheResult.length !== 0) {
        this.virtualCacheResult = [];
      }
      this.virtualCacheDocRef = docNodes;
      this.virtualCacheDocLen = docNodes.length;
      this.virtualCacheActVer = this.activitiesVersion;
      return this.virtualCacheResult;
    }
    if (
      this.virtualCacheDocRef === docNodes &&
      this.virtualCacheDocLen === docNodes.length &&
      this.virtualCacheActVer === this.activitiesVersion
    ) {
      return this.virtualCacheResult;
    }

    const existingById = new Map<string, WhiteboardNode>();
    for (let i = 0; i < docNodes.length; i += 1) {
      const n = docNodes[i]!;
      existingById.set(n.id, n);
    }

    // Cap upfront to 24 most recently started activities before placement scans,
    // then sort oldest-first so placement coordinates remain deterministic.
    const capped = [...this.activities.values()]
      .toSorted(
        (a, b) =>
          b.wire.started_at_ms - a.wire.started_at_ms ||
          (a.wire.id < b.wire.id ? -1 : a.wire.id > b.wire.id ? 1 : 0)
      )
      .slice(0, MAX_RENDERED_AI_CURSORS);

    const ordered = capped.toSorted((a, b) =>
      compareActivityOrder(
        { startedAtMs: a.wire.started_at_ms, id: a.wire.id },
        { startedAtMs: b.wire.started_at_ms, id: b.wire.id }
      )
    );

    const occupied: WhiteboardNode[] = [...docNodes];
    const virtuals: WhiteboardNode[] = [];

    for (const entry of ordered) {
      const w = entry.wire;
      const targetId = w.node_id ?? `virtual_${w.id}`;
      if (existingById.has(targetId)) continue;
      // Don't show a virtual skeleton once failed/canceled (fade cursor out cleanly)
      if (w.phase === "failed" || w.phase === "canceled") continue;

      const sourceNode = w.source_node_id
        ? (existingById.get(w.source_node_id) ?? null)
        : null;
      const cardW = sourceNode ? sourceNode.w : 400;
      const cardH = sourceNode
        ? w.worker.kind === "video_model"
          ? Math.round((cardW * 9) / 16)
          : sourceNode.h
        : 300;
      const pos = sourceNode
        ? placeDerivedNode(sourceNode, cardW, cardH, occupied)
        : placeStandaloneNode(cardW, cardH, occupied);

      const action: WhiteboardEditAction =
        w.worker.kind === "remove_bg"
          ? "remove_bg"
          : w.worker.kind === "upscale"
            ? "upscale"
            : "quick_edit";

      const node: WhiteboardNode = {
        id: targetId,
        kind: w.worker.kind === "video_model" ? "video" : "image",
        title: w.action_label || w.worker.label,
        x: pos.x,
        y: pos.y,
        w: cardW,
        h: cardH,
        natural_w: cardW,
        natural_h: cardH,
        z_index: nextZIndex(occupied),
        locked: false,
        asset: { file_path: "", mime_type: "image/png" },
        crop: { ...FULL_CROP },
        lineage: {
          parent_node_id: w.source_node_id,
          source_task_id: null,
          action,
          prompt: w.action_label || null,
        },
        pending_task: {
          task_id: w.id,
          action,
          status: "running",
          prompt: w.action_label || null,
          error: null,
        },
        updated_at_ms: w.started_at_ms,
      };
      occupied.push(node);
      existingById.set(node.id, node);
      virtuals.push(node);
    }

    this.virtualCacheDocRef = docNodes;
    this.virtualCacheDocLen = docNodes.length;
    this.virtualCacheActVer = this.activitiesVersion;
    this.virtualCacheResult = virtuals;
    return virtuals;
  }

  /**
   * Computes all visible AI cursors (capped at 24 most recently started) and
   * provenance dashed lines for the current frame. Zero React state updates.
   */
  computeAiFrame(
    nowMs: number,
    camera: WhiteboardCamera,
    viewportW: number,
    viewportH: number,
    allNodes: readonly WhiteboardNode[],
    reducedMotion = false
  ): {
    cursors: AiCursorRenderSnapshot[];
    provenanceLines: ProvenanceLineSnapshot[];
  } {
    if (this.activities.size === 0) {
      return { cursors: [], provenanceLines: [] };
    }

    if (
      this.aiFrameNodeMapRef !== allNodes ||
      this.aiFrameNodeMapLen !== allNodes.length
    ) {
      this.aiFrameNodeMap.clear();
      for (let i = 0; i < allNodes.length; i += 1) {
        const n = allNodes[i]!;
        this.aiFrameNodeMap.set(n.id, n);
      }
      this.aiFrameNodeMapRef = allNodes;
      this.aiFrameNodeMapLen = allNodes.length;
    }
    const nodeById = this.aiFrameNodeMap;

    const overrides = this.getRemoteCardOverrides(nowMs);
    const rectOf = (
      nodeId: string | null
    ): { x: number; y: number; w: number; h: number } | null => {
      if (!nodeId) return null;
      const ov = overrides.get(nodeId);
      if (ov) return ov;
      const n = nodeById.get(nodeId);
      return n ? { x: n.x, y: n.y, w: n.w, h: n.h } : null;
    };

    // Cap at 24 most recently started AI cursors (§5.4)
    const activeEntries = [...this.activities.values()]
      .toSorted(
        (a, b) =>
          b.wire.started_at_ms - a.wire.started_at_ms ||
          (a.wire.id < b.wire.id ? -1 : a.wire.id > b.wire.id ? 1 : 0)
      )
      .slice(0, MAX_RENDERED_AI_CURSORS);

    const myUserId = this.getMyUserId();
    const zoomSettled = nowMs - this.lastZoomChangedMs >= 120;

    // Precompute endpoints and pill widths for 7-slot avoidance at resting endpoints only
    interface PreparedItem {
      entry: AiActivityInternal;
      sourceRect: { x: number; y: number; w: number; h: number } | null;
      targetRect: { x: number; y: number; w: number; h: number } | null;
      targetNodeId: string;
      isSelf: boolean;
      isCompact: boolean;
      pillW: number;
      readTip: { x: number; y: number };
      workTip: { x: number; y: number };
      flightT: number;
    }

    const prepared: PreparedItem[] = [];
    const readingSlotInputs: AiPillSlotInput[] = [];
    const workingSlotInputs: AiPillSlotInput[] = [];

    for (const entry of activeEntries) {
      const w = entry.wire;
      const targetNodeId = w.node_id ?? `virtual_${w.id}`;
      const sourceRect = rectOf(w.source_node_id);
      const targetRect = rectOf(targetNodeId);
      if (!sourceRect && !targetRect) continue;

      const isSelf = Boolean(
        myUserId && w.requester && w.requester.user_id === myUserId
      );
      const fullPillW = estimateAiPillWidth(
        w.worker.label,
        w.action_label,
        w.requester !== null,
        false
      );
      const targetScreenW = targetRect ? targetRect.w * camera.zoom : Infinity;
      const isCompact =
        w.requester !== null &&
        zoomSettled &&
        targetRect !== null &&
        targetScreenW < fullPillW + 12;
      const pillW = isCompact ? 24 : fullPillW;

      const workTip = targetRect
        ? computeWorkingAnchorScreen(targetRect, camera, pillW)
        : computeReadingAnchorScreen(sourceRect!, camera, w.lane);
      const readTip = sourceRect
        ? computeReadingAnchorScreen(sourceRect, camera, w.lane)
        : workTip;

      let flightT = 0;
      if (entry.snappedToWorking || !sourceRect || !targetRect) {
        flightT = 1;
      } else if (w.phase === "queued" || w.phase === "reading") {
        flightT = 0;
      } else if (entry.flightStartLocalMs !== null) {
        const elapsedSec = (nowMs - entry.flightStartLocalMs) / 1000;
        flightT = closedFormSpring(elapsedSec, AI_FLIGHT_SPRING_OMEGA, reducedMotion);
      } else {
        flightT = 1;
      }

      prepared.push({
        entry,
        sourceRect,
        targetRect,
        targetNodeId,
        isSelf,
        isCompact,
        pillW,
        readTip,
        workTip,
        flightT,
      });

      readingSlotInputs.push({
        id: w.id,
        startedAtMs: w.started_at_ms,
        tipX: readTip.x,
        tipY: readTip.y,
        pillW,
        pillH: AI_PILL_HEIGHT,
      });
      workingSlotInputs.push({
        id: w.id,
        startedAtMs: w.started_at_ms,
        tipX: workTip.x,
        tipY: workTip.y,
        pillW,
        pillH: AI_PILL_HEIGHT,
      });
    }

    const readSlots = computeAiCursorPillOffsets(
      readingSlotInputs,
      viewportW,
      viewportH
    );
    const workSlots = computeAiCursorPillOffsets(
      workingSlotInputs,
      viewportW,
      viewportH
    );

    // Group active provenance lines by source_node_id so fan-out lines stagger deterministically
    const provenanceBySource = new Map<string, PreparedItem[]>();
    for (const item of prepared) {
      if (!item.sourceRect || !item.targetRect || !item.entry.wire.source_node_id) {
        continue;
      }
      if (
        item.flightT <= 0.01 &&
        item.entry.wire.phase !== "working" &&
        !isTerminalAiPhase(item.entry.wire.phase)
      ) {
        continue;
      }
      let list = provenanceBySource.get(item.entry.wire.source_node_id);
      if (!list) {
        list = [];
        provenanceBySource.set(item.entry.wire.source_node_id, list);
      }
      list.push(item);
    }
    for (const list of provenanceBySource.values()) {
      // Order fan-out lines by target vertical center so exit ports never cross
      list.sort((a, b) => {
        const ay = a.targetRect ? a.targetRect.y + a.targetRect.h * 0.5 : 0;
        const by = b.targetRect ? b.targetRect.y + b.targetRect.h * 0.5 : 0;
        if (ay !== by) return ay - by;
        return (
          a.entry.wire.lane - b.entry.wire.lane ||
          compareActivityOrder(
            { startedAtMs: a.entry.wire.started_at_ms, id: a.entry.wire.id },
            { startedAtMs: b.entry.wire.started_at_ms, id: b.entry.wire.id }
          )
        );
      });
    }

    const cursors: AiCursorRenderSnapshot[] = [];
    const provenanceLines: ProvenanceLineSnapshot[] = [];

    for (const item of prepared) {
      const { entry, readTip, workTip, flightT } = item;
      const w = entry.wire;
      const color = peerColorForIndex(w.color_index);

      const s0 = readSlots.get(w.id);
      const s1 = workSlots.get(w.id);
      const ox0 = s0?.offsetX ?? 12;
      const oy0 = s0?.offsetY ?? 17;
      const ox1 = s1?.offsetX ?? 12;
      const oy1 = s1?.offsetY ?? 17;

      const tipX = readTip.x + (workTip.x - readTip.x) * flightT;
      const tipY = readTip.y + (workTip.y - readTip.y) * flightT;
      const pillOffsetX = ox0 + (ox1 - ox0) * flightT;
      const pillOffsetY = oy0 + (oy1 - oy0) * flightT;

      // Fade-in (180ms ease-out) & fade-out (320ms)
      const ageMs = Math.max(0, nowMs - entry.createdLocalMs);
      const fadeInT = Math.min(1, ageMs / AI_FADE_IN_MS);
      let opacity = 1 - (1 - fadeInT) * (1 - fadeInT);

      // Ring progress & spin
      let ringProgress = 0.25;
      let ringRotationDeg = reducedMotion
        ? 0
        : ((ageMs / 1000) * AI_RING_DEG_PER_SEC) % 360;

      if (w.phase === "queued") {
        ringProgress = 0;
        ringRotationDeg = 0;
      } else if (w.phase === "done" && entry.terminalLocalMs !== null) {
        const sinceDone = Math.max(0, nowMs - entry.terminalLocalMs);
        const closeT = Math.min(1, sinceDone / AI_DONE_CLOSE_MS);
        const easedClose = 1 - (1 - closeT) * (1 - closeT);
        ringProgress = 0.25 + 0.75 * easedClose;
        if (sinceDone > AI_DONE_CLOSE_MS + AI_DONE_HOLD_MS) {
          const outT = Math.min(
            1,
            (sinceDone - AI_DONE_CLOSE_MS - AI_DONE_HOLD_MS) / AI_FADE_OUT_MS
          );
          opacity *= 1 - outT;
        }
      } else if (
        (w.phase === "failed" || w.phase === "canceled") &&
        entry.terminalLocalMs !== null
      ) {
        const outT = Math.min(
          1,
          Math.max(0, nowMs - entry.terminalLocalMs) / AI_FADE_OUT_MS
        );
        opacity *= 1 - outT;
      }

      // Provenance dashed line opacity (fades in 250ms on working, fades out 280ms on terminal)
      let provenanceOpacity = 0;
      if (item.sourceRect && item.targetRect && w.source_node_id) {
        if (isTerminalAiPhase(w.phase) && entry.terminalLocalMs !== null) {
          const outT = Math.min(
            1,
            Math.max(0, nowMs - entry.terminalLocalMs) / AI_PROVENANCE_FADE_OUT_MS
          );
          provenanceOpacity = 0.62 * (1 - outT);
        } else if (w.phase === "working" || flightT > 0.05) {
          const workStart =
            entry.flightStartLocalMs ??
            entry.workingEnteredLocalMs ??
            entry.createdLocalMs;
          const inT = Math.min(
            1,
            Math.max(0, nowMs - workStart) / AI_PROVENANCE_FADE_IN_MS
          );
          provenanceOpacity = 0.62 * inT;
        }

        if (provenanceOpacity > 0.005) {
          const group = provenanceBySource.get(w.source_node_id) ?? [item];
          const idx = Math.max(0, group.indexOf(item));
          provenanceLines.push({
            id: w.id,
            pathD: buildProvenancePath(
              item.sourceRect,
              item.targetRect,
              camera,
              idx,
              group.length
            ),
            colorHex: color.hex,
            darkColorHex: color.darkHex,
            opacity: provenanceOpacity,
          });
        }
      }

      cursors.push({
        id: w.id,
        phase: w.phase,
        colorIndex: color.index,
        colorHex: color.hex,
        darkColorHex: color.darkHex,
        workerKind: w.worker.kind,
        workerLabel: w.worker.label,
        actionLabel: w.action_label,
        requester: w.requester,
        isSelf: item.isSelf,
        isCompact: item.isCompact,
        tipX,
        tipY,
        pillOffsetX,
        pillOffsetY,
        opacity: Math.max(0, Math.min(1, opacity)),
        ringProgress,
        ringRotationDeg,
        sourceNodeId: w.source_node_id,
        targetNodeId: item.targetNodeId,
        provenanceOpacity,
        lane: w.lane,
        startedAtMs: w.started_at_ms,
      });
    }

    return { cursors, provenanceLines };
  }

  // ---------------------------------------------------------------------------
  // Live Drag Overrides & Concurrent Drag Ghosts
  // ---------------------------------------------------------------------------

  getRemoteCardOverrides(
    nowMs = this.clock.now()
  ): Map<string, { x: number; y: number; w: number; h: number }> {
    const out = new Map<string, { x: number; y: number; w: number; h: number }>();
    for (const [nodeId, anim] of this.settleAnims) {
      out.set(nodeId, {
        x: anim.x.value,
        y: anim.y.value,
        w: anim.w.value,
        h: anim.h.value,
      });
    }
    for (const [cid, peer] of this.remoteLive) {
      for (const [nodeId, entry] of peer.ops) {
        if (nowMs - entry.receivedAtMs >= REMOTE_LIVE_STALE_MS) continue;
        if (this.dragHolders.get(nodeId) === cid) {
          out.set(nodeId, {
            x: entry.op.x,
            y: entry.op.y,
            w: entry.op.w,
            h: entry.op.h,
          });
        }
      }
    }
    return out;
  }

  getRemoteDragGhosts(nowMs = this.clock.now()): RemoteDragGhost[] {
    const ghosts: RemoteDragGhost[] = [];
    for (const [cid, peer] of this.remoteLive) {
      const colorHex = peerColorForIndex(peer.colorIndex).hex;
      for (const [nodeId, entry] of peer.ops) {
        if (nowMs - entry.receivedAtMs >= REMOTE_LIVE_STALE_MS) continue;
        const holder = this.dragHolders.get(nodeId);
        if (holder && holder !== cid) {
          ghosts.push({
            nodeId,
            connId: cid,
            colorHex,
            x: entry.op.x,
            y: entry.op.y,
            w: entry.op.w,
            h: entry.op.h,
          });
        }
      }
    }
    return ghosts;
  }
}

/**
 * Helper to check whether a media asset (`file_path`) is already on the board
 * so Slice 1 "Whiteboard" entry is strictly idempotent (focuses existing node
 * instead of duplicating).
 */
export function findExistingNodeByFilePath(
  doc: Pick<WhiteboardDocument, "nodes">,
  filePath: string
): WhiteboardNode | null {
  if (!filePath) return null;
  for (const node of doc.nodes) {
    if (node.asset.file_path === filePath) return node;
  }
  return null;
}

/**
 * Finds an existing live node on the board matching an incoming chat attachment:
 * first by exact `file_path`, then by `source_blob_uuid` (cross-surface dedup
 * between Router Chat and Task Chat), then by `(source_message_id, source_attachment_index)`
 * (and `source_conversation_id` when both sides provide it).
 */
export function findExistingNodeForIncoming(
  doc: Pick<WhiteboardDocument, "nodes">,
  asset: Pick<
    WhiteboardNode["asset"],
    | "file_path"
    | "source_conversation_id"
    | "source_message_id"
    | "source_attachment_index"
    | "source_blob_uuid"
  >
): WhiteboardNode | null {
  const byPath = findExistingNodeByFilePath(doc, asset.file_path);
  if (byPath) return byPath;
  if (asset.source_blob_uuid) {
    for (const node of doc.nodes) {
      if (node.asset.source_blob_uuid === asset.source_blob_uuid) {
        return node;
      }
    }
  }
  if (asset.source_message_id != null && asset.source_attachment_index != null) {
    for (const node of doc.nodes) {
      if (
        node.asset.source_message_id === asset.source_message_id &&
        node.asset.source_attachment_index === asset.source_attachment_index
      ) {
        if (
          asset.source_conversation_id &&
          node.asset.source_conversation_id &&
          node.asset.source_conversation_id !== asset.source_conversation_id
        ) {
          continue;
        }
        return node;
      }
    }
  }
  return null;
}
