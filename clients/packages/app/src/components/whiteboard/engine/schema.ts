/**
 * Comma Whiteboard `.cboard.json` v1 schema, strict validation, and ETag CAS
 * node-level 3-way merge. Pure TypeScript with zero React or DOM dependencies.
 */

export const WHITEBOARD_SCHEMA_VERSION = 1 as const;
export const MAX_BOARD_NODES = 2000;
export const MAX_BOARD_BYTES = 2 * 1024 * 1024;
export const MIN_CROP_SPAN = 0.02;
export const MIN_NODE_SIZE = 16;
export const MIN_VIDEO_TRIM_MS = 200;

export type WhiteboardNodeKind = "image" | "video";

export type WhiteboardVideoPlaybackRate = 0.5 | 1 | 1.5 | 2;

export const WHITEBOARD_VIDEO_SPEEDS: readonly WhiteboardVideoPlaybackRate[] = [
  0.5, 1, 1.5, 2,
] as const;

export interface WhiteboardVideoMeta {
  duration_ms: number;
  trim_start_ms?: number | undefined;
  trim_end_ms?: number | undefined;
  poster_path?: string | undefined;
  muted?: boolean | undefined;
  playback_rate?: WhiteboardVideoPlaybackRate | undefined;
  loop?: boolean | undefined;
}

export const BOARD_ID_REGEX = /^[A-Za-z0-9_-]{4,64}$/;
export const UPLOAD_PATH_REGEX = /^\/uploads\/[A-Za-z0-9_-]{22}-[A-Za-z0-9._-]+$/;

export type WhiteboardEditAction =
  | "quick_edit"
  | "remove_bg"
  | "upscale"
  | "split_layers";

export const WHITEBOARD_EDIT_ACTIONS: readonly WhiteboardEditAction[] = [
  "quick_edit",
  "remove_bg",
  "upscale",
  "split_layers",
] as const;

export interface WhiteboardCamera {
  x: number;
  y: number;
  zoom: number;
}

export interface WhiteboardCrop {
  u0: number;
  v0: number;
  u1: number;
  v1: number;
}

export interface WhiteboardAsset {
  file_path: string;
  mime_type: string;
  source_conversation_id?: string | null;
  source_message_id?: string | null;
  source_attachment_index?: number | null;
  source_blob_uuid?: string | null;
}

export interface WhiteboardLineage {
  parent_node_id: string | null;
  source_task_id: string | null;
  action: WhiteboardEditAction | null;
  prompt: string | null;
}

export interface WhiteboardPendingTask {
  task_id: string;
  action: WhiteboardEditAction;
  status: "running" | "failed";
  prompt: string | null;
  error: string | null;
  source_cropped?: boolean | undefined;
}

export interface WhiteboardTombstone {
  hlc: string;
  deleted_at_ms: number;
}

export const TOMBSTONE_TTL_MS = 7 * 24 * 60 * 60 * 1000;

export interface WhiteboardNode {
  id: string;
  kind: WhiteboardNodeKind;
  title: string;
  x: number;
  y: number;
  w: number;
  h: number;
  natural_w: number;
  natural_h: number;
  z_index: number;
  locked: boolean;
  asset: WhiteboardAsset;
  crop: WhiteboardCrop;
  video?: WhiteboardVideoMeta | null | undefined;
  lineage: WhiteboardLineage;
  pending_task: WhiteboardPendingTask | null;
  source_file_path?: string | undefined;
  updated_at_ms: number;
  hlc?: string | undefined;
  field_hlcs?: Record<string, string> | undefined;
}

/** Named canvas backgrounds shared with the Pion client (`.cboard.json` `canvas.background`). */
export type WhiteboardBackgroundPreset =
  | "default"
  | "white"
  | "warm"
  | "cool"
  | "slate"
  | "charcoal";

/** A preset key, or a custom `#RRGGBB` color. */
export type WhiteboardBackground = WhiteboardBackgroundPreset | `#${string}`;

export interface WhiteboardCanvasSettings {
  background: WhiteboardBackground;
  show_grid: boolean;
}

export interface WhiteboardBackgroundPresetSpec {
  key: WhiteboardBackgroundPreset;
  /** Color in a light theme. */
  light: string;
  /** Color in a dark theme. Only `default` follows the theme. */
  dark: string;
}

export const WHITEBOARD_BG_PRESETS: readonly WhiteboardBackgroundPresetSpec[] = [
  { key: "default", light: "#EFEFF2", dark: "#1A1B1E" },
  { key: "white", light: "#FBFBFB", dark: "#FBFBFB" },
  { key: "warm", light: "#F3EFE8", dark: "#F3EFE8" },
  { key: "cool", light: "#E7EBF0", dark: "#E7EBF0" },
  { key: "slate", light: "#2A2C30", dark: "#2A2C30" },
  { key: "charcoal", light: "#141517", dark: "#141517" },
] as const;

export const DEFAULT_CANVAS_SETTINGS: Readonly<WhiteboardCanvasSettings> =
  Object.freeze({
    background: "default",
    show_grid: true,
  });

const HEX_COLOR_REGEX = /^#[0-9a-fA-F]{6}$/;

export function isWhiteboardBackgroundPreset(
  value: unknown
): value is WhiteboardBackgroundPreset {
  return (
    typeof value === "string" &&
    WHITEBOARD_BG_PRESETS.some((preset) => preset.key === value)
  );
}

/** Accepts a preset key or `#RRGGBB` (stored upper-case); anything else becomes `"default"`. */
export function normalizeCanvasBackground(value: unknown): WhiteboardBackground {
  if (isWhiteboardBackgroundPreset(value)) return value;
  if (typeof value === "string" && HEX_COLOR_REGEX.test(value)) {
    return value.toUpperCase() as WhiteboardBackground;
  }
  return "default";
}

/** Reads an optional `canvas` object; missing or invalid fields take their defaults. */
export function normalizeCanvasSettings(value: unknown): WhiteboardCanvasSettings {
  const raw =
    value && typeof value === "object" ? (value as Record<string, unknown>) : {};
  return {
    background: normalizeCanvasBackground(raw.background),
    show_grid:
      typeof raw.show_grid === "boolean"
        ? raw.show_grid
        : DEFAULT_CANVAS_SETTINGS.show_grid,
  };
}

/** The `#RRGGBB` color a background paints in the given theme. */
export function resolveCanvasBackground(
  background: WhiteboardBackground,
  theme: "light" | "dark"
): string {
  const preset = WHITEBOARD_BG_PRESETS.find((p) => p.key === background);
  if (preset) return theme === "dark" ? preset.dark : preset.light;
  return HEX_COLOR_REGEX.test(background) ? background.toUpperCase() : "#EFEFF2";
}

/** Relative luma in [0, 1]: `(0.299 R + 0.587 G + 0.114 B) / 255`. */
export function canvasBackgroundLuma(hex: string): number {
  if (!HEX_COLOR_REGEX.test(hex)) return 1;
  const r = Number.parseInt(hex.slice(1, 3), 16);
  const g = Number.parseInt(hex.slice(3, 5), 16);
  const b = Number.parseInt(hex.slice(5, 7), 16);
  return (0.299 * r + 0.587 * g + 0.114 * b) / 255;
}

export function isDarkCanvasBackground(hex: string): boolean {
  return canvasBackgroundLuma(hex) < 0.5;
}

/** Grid dot color: dark ink on a light background, light ink on a dark one. */
export function canvasGridDotColor(hex: string): string {
  return isDarkCanvasBackground(hex)
    ? "rgba(255, 255, 255, 0.14)"
    : "rgba(17, 24, 39, 0.16)";
}

/** A color as hue in degrees [0, 360), saturation and value in [0, 1]. */
export interface HsvColor {
  h: number;
  s: number;
  v: number;
}

/** `#RRGGBB` to HSV; an invalid color reads as white. */
export function hexToHsv(hex: string): HsvColor {
  if (!HEX_COLOR_REGEX.test(hex)) return { h: 0, s: 0, v: 1 };
  const r = Number.parseInt(hex.slice(1, 3), 16) / 255;
  const g = Number.parseInt(hex.slice(3, 5), 16) / 255;
  const b = Number.parseInt(hex.slice(5, 7), 16) / 255;
  const max = Math.max(r, g, b);
  const d = max - Math.min(r, g, b);
  let h = 0;
  if (d > 0) {
    if (max === r) h = ((g - b) / d) % 6;
    else if (max === g) h = (b - r) / d + 2;
    else h = (r - g) / d + 4;
    h *= 60;
    if (h < 0) h += 360;
  }
  return { h, s: max === 0 ? 0 : d / max, v: max };
}

/** HSV to upper-case `#RRGGBB`; out-of-range inputs are clamped. */
export function hsvToHex({ h, s, v }: HsvColor): string {
  const hue = (((h % 360) + 360) % 360) / 60;
  const sat = Math.min(1, Math.max(0, s));
  const val = Math.min(1, Math.max(0, v));
  const c = val * sat;
  const x = c * (1 - Math.abs((hue % 2) - 1));
  const [r, g, b] =
    hue < 1
      ? [c, x, 0]
      : hue < 2
        ? [x, c, 0]
        : hue < 3
          ? [0, c, x]
          : hue < 4
            ? [0, x, c]
            : hue < 5
              ? [x, 0, c]
              : [c, 0, x];
  const m = val - c;
  const byte = (n: number) =>
    Math.round((n + m) * 255)
      .toString(16)
      .padStart(2, "0");
  return `#${byte(r)}${byte(g)}${byte(b)}`.toUpperCase();
}

export interface WhiteboardDocument {
  schema_version: 1;
  id: string;
  title: string;
  conversation_id: string;
  created_at_ms: number;
  updated_at_ms: number;
  camera: WhiteboardCamera;
  canvas: WhiteboardCanvasSettings;
  nodes: WhiteboardNode[];
  tombstones?: Record<string, WhiteboardTombstone> | undefined;
}

export interface WhiteboardSummary {
  id: string;
  title: string;
  conversation_id: string;
  node_count: number;
  updated_at_ms: number;
  revision: string;
}

export interface WorldRect {
  x: number;
  y: number;
  w: number;
  h: number;
}

export const FULL_CROP: Readonly<WhiteboardCrop> = Object.freeze({
  u0: 0,
  v0: 0,
  u1: 1,
  v1: 1,
});

export const DEFAULT_CAMERA: Readonly<WhiteboardCamera> = Object.freeze({
  x: 0,
  y: 0,
  zoom: 1,
});

export function isFiniteNumber(value: unknown): value is number {
  return typeof value === "number" && Number.isFinite(value);
}

/**
 * Deterministic default board ID for a conversation (shared by Web & Pion):
 * `"wb_"` + sanitized (`[A-Za-z0-9_-]`) first 48 chars of `conversationId`,
 * falling back to `"wb_default"`.
 */
export function defaultConversationBoardId(conversationId: string): string {
  const safe = conversationId.replace(/[^A-Za-z0-9_-]/g, "").slice(0, 48);
  return safe ? `wb_${safe}` : "wb_default";
}

/**
 * The Task whose board a conversation may open: an `agent_task` owns exactly
 * one board; any other conversation has none.
 */
export function whiteboardTaskConversationId(
  conversation: { kind?: string | undefined; id?: string | undefined } | undefined
): string | undefined {
  return conversation?.kind === "agent_task" && conversation.id
    ? conversation.id
    : undefined;
}

export function isValidBoardId(id: string): boolean {
  return BOARD_ID_REGEX.test(id);
}

export function isValidUploadPath(path: string): boolean {
  return UPLOAD_PATH_REGEX.test(path);
}

export function isValidEditAction(action: unknown): action is WhiteboardEditAction {
  return (
    typeof action === "string" &&
    (WHITEBOARD_EDIT_ACTIONS as readonly string[]).includes(action)
  );
}

/**
 * Clamps and normalizes a UV crop rectangle so it never flips and always
 * respects the minimum span (0.02) within [0, 1].
 */
export function normalizeCrop(
  crop: Partial<WhiteboardCrop> | null | undefined
): WhiteboardCrop {
  if (!crop) return { ...FULL_CROP };
  let u0 = isFiniteNumber(crop.u0) ? Math.min(1, Math.max(0, crop.u0)) : 0;
  let v0 = isFiniteNumber(crop.v0) ? Math.min(1, Math.max(0, crop.v0)) : 0;
  let u1 = isFiniteNumber(crop.u1) ? Math.min(1, Math.max(0, crop.u1)) : 1;
  let v1 = isFiniteNumber(crop.v1) ? Math.min(1, Math.max(0, crop.v1)) : 1;

  if (u0 > u1) {
    const tmp = u0;
    u0 = u1;
    u1 = tmp;
  }
  if (v0 > v1) {
    const tmp = v0;
    v0 = v1;
    v1 = tmp;
  }

  if (u1 - u0 < MIN_CROP_SPAN) {
    if (u0 + MIN_CROP_SPAN <= 1) {
      u1 = u0 + MIN_CROP_SPAN;
    } else {
      u1 = 1;
      u0 = 1 - MIN_CROP_SPAN;
    }
  }
  if (v1 - v0 < MIN_CROP_SPAN) {
    if (v0 + MIN_CROP_SPAN <= 1) {
      v1 = v0 + MIN_CROP_SPAN;
    } else {
      v1 = 1;
      v0 = 1 - MIN_CROP_SPAN;
    }
  }

  return { u0, v0, u1, v1 };
}

export function isFullCrop(crop: WhiteboardCrop | null | undefined): boolean {
  if (!crop) return true;
  return (
    crop.u0 <= 1e-4 && crop.v0 <= 1e-4 && crop.u1 >= 1 - 1e-4 && crop.v1 >= 1 - 1e-4
  );
}

export function isValidCrop(crop: WhiteboardCrop): boolean {
  return (
    isFiniteNumber(crop.u0) &&
    isFiniteNumber(crop.v0) &&
    isFiniteNumber(crop.u1) &&
    isFiniteNumber(crop.v1) &&
    crop.u0 >= 0 &&
    crop.v0 >= 0 &&
    crop.u1 <= 1 &&
    crop.v1 <= 1 &&
    crop.u1 - crop.u0 >= MIN_CROP_SPAN - 1e-9 &&
    crop.v1 - crop.v0 >= MIN_CROP_SPAN - 1e-9
  );
}

function generateInstanceEntropyTag(): string {
  const bytes = new Uint8Array(6);
  if (typeof globalThis.crypto?.getRandomValues === "function") {
    globalThis.crypto.getRandomValues(bytes);
  } else {
    for (let i = 0; i < bytes.length; i += 1) {
      bytes[i] = Math.floor(Math.random() * 256);
    }
  }
  let acc = 0;
  for (let i = 0; i < 4; i += 1) {
    acc = (acc * 256 + bytes[i]!) >>> 0;
  }
  const hi = acc.toString(36);
  const lo = ((bytes[4]! * 256 + bytes[5]!) >>> 0).toString(36);
  return `${hi}${lo}`.slice(0, 6).padStart(6, "0");
}

let defaultInstanceEntropy: string | null = null;

/** Process/instance-level 6-char base36 random tag used to prevent cross-window ID collisions. */
export function getWhiteboardInstanceEntropy(): string {
  if (defaultInstanceEntropy === null) {
    defaultInstanceEntropy = generateInstanceEntropyTag();
  }
  return defaultInstanceEntropy;
}

export function createWhiteboardId(
  prefix: "wb" | "n" | "wb-edit",
  timestampMs: number,
  seq: number,
  entropy?: string
): string {
  const tsPart = Math.max(0, Math.floor(timestampMs)).toString(36);
  const seqPart = Math.max(0, Math.floor(seq)).toString(36).padStart(4, "0");
  const rawTag = entropy !== undefined ? entropy : getWhiteboardInstanceEntropy();
  const safeTag = rawTag.replace(/[^A-Za-z0-9_-]/g, "").slice(0, 12);
  return safeTag
    ? `${prefix}_${tsPart}${seqPart}_${safeTag}`
    : `${prefix}_${tsPart}${seqPart}`;
}

export function createEmptyBoard(params: {
  id: string;
  title: string;
  conversationId: string;
  nowMs: number;
}): WhiteboardDocument {
  return {
    schema_version: WHITEBOARD_SCHEMA_VERSION,
    id: params.id,
    title: params.title,
    conversation_id: params.conversationId,
    created_at_ms: params.nowMs,
    updated_at_ms: params.nowMs,
    camera: { ...DEFAULT_CAMERA },
    canvas: { ...DEFAULT_CANVAS_SETTINGS },
    nodes: [],
  };
}

export function isValidVideoPlaybackRate(
  value: unknown
): value is WhiteboardVideoPlaybackRate {
  return value === 0.5 || value === 1 || value === 1.5 || value === 2;
}

export function normalizeVideoMeta(raw: unknown): WhiteboardVideoMeta | null {
  if (!raw || typeof raw !== "object") return null;
  const obj = raw as Record<string, unknown>;
  if (!isFiniteNumber(obj.duration_ms) || obj.duration_ms < 0) return null;
  const duration_ms = Math.round(obj.duration_ms);

  let trim_start_ms =
    isFiniteNumber(obj.trim_start_ms) && obj.trim_start_ms >= 0
      ? Math.round(obj.trim_start_ms)
      : undefined;
  let trim_end_ms =
    isFiniteNumber(obj.trim_end_ms) && obj.trim_end_ms >= 0
      ? Math.round(obj.trim_end_ms)
      : undefined;

  if (trim_start_ms !== undefined || trim_end_ms !== undefined) {
    const start = Math.max(0, Math.min(duration_ms, trim_start_ms ?? 0));
    const end = Math.max(0, Math.min(duration_ms, trim_end_ms ?? duration_ms));
    const minSpan = duration_ms >= MIN_VIDEO_TRIM_MS ? MIN_VIDEO_TRIM_MS : 0;
    if (end - start < minSpan || end <= start) {
      trim_start_ms = undefined;
      trim_end_ms = undefined;
    } else {
      trim_start_ms = start;
      trim_end_ms = end;
    }
  }

  let poster_path: string | undefined;
  if (typeof obj.poster_path === "string" && obj.poster_path.length > 0) {
    if (!isValidUploadPath(obj.poster_path)) return null;
    poster_path = obj.poster_path;
  }

  return {
    duration_ms,
    ...(trim_start_ms !== undefined ? { trim_start_ms } : {}),
    ...(trim_end_ms !== undefined ? { trim_end_ms } : {}),
    ...(poster_path !== undefined ? { poster_path } : {}),
    muted: Boolean(obj.muted),
    playback_rate: isValidVideoPlaybackRate(obj.playback_rate) ? obj.playback_rate : 1,
    loop: obj.loop === undefined ? true : Boolean(obj.loop),
  };
}

export function effectiveVideoRange(video: WhiteboardVideoMeta | null | undefined): {
  startMs: number;
  endMs: number;
  durationMs: number;
} {
  const total = Math.max(0, Math.round(video?.duration_ms ?? 0));
  const startMs = Math.max(0, Math.min(total, Math.round(video?.trim_start_ms ?? 0)));
  const rawEnd =
    video?.trim_end_ms !== undefined
      ? Math.max(0, Math.min(total, Math.round(video.trim_end_ms)))
      : total;
  const endMs = rawEnd > startMs ? rawEnd : total;
  return { startMs, endMs, durationMs: Math.max(0, endMs - startMs) };
}

export function isVideoTrimmed(video: WhiteboardVideoMeta | null | undefined): boolean {
  if (!video || video.duration_ms <= 0) return false;
  const { startMs, endMs } = effectiveVideoRange(video);
  return startMs > 0 || endMs < video.duration_ms;
}

/** True when trim, mute, or speed differs from the raw uploaded video (needs server export). */
export function isVideoEdited(video: WhiteboardVideoMeta | null | undefined): boolean {
  if (!video) return false;
  return (
    isVideoTrimmed(video) || Boolean(video.muted) || (video.playback_rate ?? 1) !== 1
  );
}

/** True when playhead `timeMs` leaves at least `MIN_VIDEO_TRIM_MS` (200ms) on both sides. */
export function canSplitVideoAt(
  video: WhiteboardVideoMeta | null | undefined,
  timeMs: number
): boolean {
  if (!video || video.duration_ms < MIN_VIDEO_TRIM_MS * 2) return false;
  const { startMs, endMs } = effectiveVideoRange(video);
  return timeMs >= startMs + MIN_VIDEO_TRIM_MS && timeMs <= endMs - MIN_VIDEO_TRIM_MS;
}

export function formatVideoTime(ms: number): string {
  const totalSec = Math.max(0, Math.floor(ms / 1000));
  const mins = Math.floor(totalSec / 60);
  const secs = totalSec % 60;
  return `${String(mins).padStart(2, "0")}:${String(secs).padStart(2, "0")}`;
}

function formatTenthsClock(tenths: number): string {
  const mins = Math.floor(tenths / 600);
  const secs = Math.floor((tenths % 600) / 10);
  const t = tenths % 10;
  return `${String(mins).padStart(2, "0")}:${String(secs).padStart(2, "0")}.${t}`;
}

/**
 * Formats a Trim range with 0.1s precision and exact arithmetic consistency:
 * both bounds round to tenths of a second first so `end - start === duration`.
 */
export function formatVideoTrimReadout(startMs: number, endMs: number): string {
  const startT = Math.max(0, Math.round(startMs / 100));
  const endT = Math.max(startT, Math.round(endMs / 100));
  const spanT = endT - startT;
  return `${formatTenthsClock(startT)} – ${formatTenthsClock(endT)} (${(spanT / 10).toFixed(1)}s)`;
}

export function cloneNode(node: WhiteboardNode): WhiteboardNode {
  return {
    ...node,
    asset: { ...node.asset },
    crop: { ...node.crop },
    ...(node.video ? { video: { ...node.video } } : {}),
    lineage: { ...node.lineage },
    pending_task: node.pending_task ? { ...node.pending_task } : null,
    ...(node.source_file_path !== undefined
      ? { source_file_path: node.source_file_path }
      : {}),
    ...(node.hlc !== undefined ? { hlc: node.hlc } : {}),
    ...(node.field_hlcs ? { field_hlcs: { ...node.field_hlcs } } : {}),
  };
}

export function cloneTombstones(
  tombstones: Record<string, WhiteboardTombstone> | undefined
): Record<string, WhiteboardTombstone> | undefined {
  if (!tombstones) return undefined;
  const out: Record<string, WhiteboardTombstone> = {};
  for (const [id, entry] of Object.entries(tombstones)) {
    out[id] = { hlc: entry.hlc, deleted_at_ms: entry.deleted_at_ms };
  }
  return out;
}

export function cloneBoard(board: WhiteboardDocument): WhiteboardDocument {
  const tombstones = cloneTombstones(board.tombstones);
  return {
    ...board,
    camera: { ...board.camera },
    canvas: normalizeCanvasSettings(board.canvas),
    nodes: board.nodes.map(cloneNode),
    ...(tombstones ? { tombstones } : {}),
  };
}

export type ValidateBoardResult =
  | { ok: true; board: WhiteboardDocument }
  | { ok: false; error: string };

export function validateBoard(raw: unknown): ValidateBoardResult {
  if (!raw || typeof raw !== "object") {
    return { ok: false, error: "Board must be an object." };
  }
  const obj = raw as Record<string, unknown>;
  if (obj.schema_version !== WHITEBOARD_SCHEMA_VERSION) {
    return { ok: false, error: "Unsupported schema_version." };
  }
  if (typeof obj.id !== "string" || !isValidBoardId(obj.id)) {
    return { ok: false, error: "Invalid board id." };
  }
  if (typeof obj.title !== "string") {
    return { ok: false, error: "Board title must be a string." };
  }
  if (typeof obj.conversation_id !== "string" || obj.conversation_id.length === 0) {
    return { ok: false, error: "Board conversation_id is required." };
  }
  if (!isFiniteNumber(obj.created_at_ms) || !isFiniteNumber(obj.updated_at_ms)) {
    return { ok: false, error: "Board timestamps must be finite numbers." };
  }
  const cam = obj.camera as Record<string, unknown> | undefined;
  if (
    !cam ||
    typeof cam !== "object" ||
    !isFiniteNumber(cam.x) ||
    !isFiniteNumber(cam.y) ||
    !isFiniteNumber(cam.zoom) ||
    cam.zoom <= 0
  ) {
    return { ok: false, error: "Invalid camera." };
  }
  if (!Array.isArray(obj.nodes)) {
    return { ok: false, error: "Board nodes must be an array." };
  }
  if (obj.nodes.length > MAX_BOARD_NODES) {
    return { ok: false, error: `Board exceeds max ${MAX_BOARD_NODES} nodes.` };
  }

  const seenIds = new Set<string>();
  const nodes: WhiteboardNode[] = [];
  for (let i = 0; i < obj.nodes.length; i++) {
    const rawNode = obj.nodes[i];
    if (!rawNode || typeof rawNode !== "object") {
      return { ok: false, error: `Node at index ${i} must be an object.` };
    }
    const n = rawNode as Record<string, unknown>;
    if (typeof n.id !== "string" || n.id.length === 0 || seenIds.has(n.id)) {
      return { ok: false, error: `Invalid or duplicate node id at index ${i}.` };
    }
    seenIds.add(n.id);
    const kind: WhiteboardNodeKind =
      n.kind === undefined ? "image" : (n.kind as WhiteboardNodeKind);
    if (kind !== "image" && kind !== "video") {
      return { ok: false, error: `Unsupported node kind at index ${i}.` };
    }
    if (
      !isFiniteNumber(n.x) ||
      !isFiniteNumber(n.y) ||
      !isFiniteNumber(n.w) ||
      !isFiniteNumber(n.h) ||
      n.w <= 0 ||
      n.h <= 0 ||
      !isFiniteNumber(n.natural_w) ||
      !isFiniteNumber(n.natural_h) ||
      n.natural_w <= 0 ||
      n.natural_h <= 0 ||
      !isFiniteNumber(n.z_index) ||
      !isFiniteNumber(n.updated_at_ms)
    ) {
      return { ok: false, error: `Invalid numeric fields on node ${n.id}.` };
    }
    const asset = n.asset as Record<string, unknown> | undefined;
    if (
      !asset ||
      typeof asset !== "object" ||
      typeof asset.file_path !== "string" ||
      typeof asset.mime_type !== "string"
    ) {
      return { ok: false, error: `Invalid asset on node ${n.id}.` };
    }
    if (asset.file_path.length > 0 && !isValidUploadPath(asset.file_path)) {
      return { ok: false, error: `Invalid upload path on node ${n.id}.` };
    }
    const rawCrop = n.crop as WhiteboardCrop | null | undefined;
    const crop = rawCrop ? { ...rawCrop } : { ...FULL_CROP };
    if (!isValidCrop(crop)) {
      return { ok: false, error: `Invalid crop bounds on node ${n.id}.` };
    }
    let video: WhiteboardVideoMeta | undefined;
    if (kind === "video") {
      const normalized = normalizeVideoMeta(n.video ?? { duration_ms: 0 });
      if (!normalized) {
        return { ok: false, error: `Invalid video metadata on node ${n.id}.` };
      }
      video = normalized;
    }
    const rawLineage = (n.lineage ?? {}) as Record<string, unknown>;
    const lineage: WhiteboardLineage = {
      parent_node_id:
        typeof rawLineage.parent_node_id === "string"
          ? rawLineage.parent_node_id
          : null,
      source_task_id:
        typeof rawLineage.source_task_id === "string"
          ? rawLineage.source_task_id
          : null,
      action: isValidEditAction(rawLineage.action) ? rawLineage.action : null,
      prompt: typeof rawLineage.prompt === "string" ? rawLineage.prompt : null,
    };

    let pending_task: WhiteboardPendingTask | null = null;
    if (n.pending_task !== null && n.pending_task !== undefined) {
      const pt = n.pending_task as Record<string, unknown>;
      if (
        typeof pt !== "object" ||
        typeof pt.task_id !== "string" ||
        pt.task_id.length < 1 ||
        pt.task_id.length > 128 ||
        !isValidEditAction(pt.action) ||
        (pt.status !== "running" && pt.status !== "failed")
      ) {
        return { ok: false, error: `Invalid pending_task on node ${n.id}.` };
      }
      pending_task = {
        task_id: pt.task_id,
        action: pt.action,
        status: pt.status,
        prompt: typeof pt.prompt === "string" ? pt.prompt : null,
        error: typeof pt.error === "string" ? pt.error : null,
        ...(typeof pt.source_cropped === "boolean"
          ? { source_cropped: pt.source_cropped }
          : {}),
      };
    }

    let field_hlcs: Record<string, string> | undefined;
    if (
      n.field_hlcs &&
      typeof n.field_hlcs === "object" &&
      !Array.isArray(n.field_hlcs)
    ) {
      const cleaned: Record<string, string> = {};
      for (const [k, v] of Object.entries(n.field_hlcs as Record<string, unknown>)) {
        if (typeof v === "string" && v.length > 0) cleaned[k] = v;
      }
      if (Object.keys(cleaned).length > 0) field_hlcs = cleaned;
    }

    nodes.push({
      id: n.id,
      kind,
      title: typeof n.title === "string" ? n.title : "",
      x: n.x,
      y: n.y,
      w: n.w,
      h: n.h,
      natural_w: n.natural_w,
      natural_h: n.natural_h,
      z_index: n.z_index,
      locked: Boolean(n.locked),
      asset: {
        file_path: asset.file_path,
        mime_type: asset.mime_type,
        source_conversation_id:
          typeof asset.source_conversation_id === "string"
            ? asset.source_conversation_id
            : null,
        source_message_id:
          typeof asset.source_message_id === "string" ? asset.source_message_id : null,
        source_attachment_index: isFiniteNumber(asset.source_attachment_index)
          ? asset.source_attachment_index
          : null,
        ...(typeof asset.source_blob_uuid === "string" &&
        asset.source_blob_uuid.length > 0
          ? { source_blob_uuid: asset.source_blob_uuid }
          : {}),
      },
      crop,
      ...(video ? { video } : {}),
      lineage,
      pending_task,
      ...(typeof n.source_file_path === "string" && n.source_file_path.length > 0
        ? { source_file_path: n.source_file_path }
        : {}),
      updated_at_ms: n.updated_at_ms,
      ...(typeof n.hlc === "string" && n.hlc.length > 0 ? { hlc: n.hlc } : {}),
      ...(field_hlcs ? { field_hlcs } : {}),
    });
  }

  let tombstones: Record<string, WhiteboardTombstone> | undefined;
  if (
    obj.tombstones &&
    typeof obj.tombstones === "object" &&
    !Array.isArray(obj.tombstones)
  ) {
    const cleaned: Record<string, WhiteboardTombstone> = {};
    for (const [nodeId, rawTombstone] of Object.entries(
      obj.tombstones as Record<string, unknown>
    )) {
      if (!rawTombstone || typeof rawTombstone !== "object") continue;
      const t = rawTombstone as Record<string, unknown>;
      if (
        typeof t.hlc === "string" &&
        t.hlc.length > 0 &&
        isFiniteNumber(t.deleted_at_ms)
      ) {
        cleaned[nodeId] = { hlc: t.hlc, deleted_at_ms: t.deleted_at_ms };
      }
    }
    if (Object.keys(cleaned).length > 0) tombstones = cleaned;
  }

  return {
    ok: true,
    board: {
      schema_version: WHITEBOARD_SCHEMA_VERSION,
      id: obj.id,
      title: obj.title,
      conversation_id: obj.conversation_id,
      created_at_ms: obj.created_at_ms,
      updated_at_ms: obj.updated_at_ms,
      camera: {
        x: cam.x,
        y: cam.y,
        zoom: Math.min(64, Math.max(0.02, cam.zoom)),
      },
      canvas: normalizeCanvasSettings(obj.canvas),
      nodes,
      ...(tombstones ? { tombstones } : {}),
    },
  };
}

/**
 * Compares two HLC strings `"<13-digit-ms>:<4-digit-counter>:<actor_id>"`.
 * Lexicographical order matches chronological + counter + actor tie-break order.
 */
export function compareHlcStrings(
  a: string | undefined,
  b: string | undefined
): number {
  const sa = a ?? "";
  const sb = b ?? "";
  if (sa === sb) return 0;
  return sa < sb ? -1 : 1;
}

/** Synthesizes a comparable HLC fallback from `updated_at_ms` when legacy nodes lack `hlc`. */
export function effectiveNodeHlc(node: WhiteboardNode): string {
  if (node.hlc) return node.hlc;
  const ms = Math.max(0, Math.floor(node.updated_at_ms));
  return `${String(ms).padStart(13, "0")}:0000:legacy`;
}

/**
 * Returns the maximum HLC across `effectiveNodeHlc(node)` and every entry in
 * `node.field_hlcs`. Used for tombstone and 3-way deletion comparisons so a
 * node whose field HLCs advanced (e.g., Pion asset completion) is never killed
 * by an older tombstone or dropped as unmodified.
 */
export function maxNodeHlc(node: WhiteboardNode): string {
  let max = effectiveNodeHlc(node);
  if (node.field_hlcs) {
    for (const fh of Object.values(node.field_hlcs)) {
      if (compareHlcStrings(fh, max) > 0) {
        max = fh;
      }
    }
  }
  return max;
}

/**
 * Deterministic HLC bump used when `mergeBoards` repositions concurrently added
 * overlapping nodes. Uses fixed actor `"merge"` so every peer computes the exact
 * same winning coordinate HLC.
 */
export function bumpDeoverlapHlc(hlc: string): string {
  const first = hlc.indexOf(":");
  const second = first > 0 ? hlc.indexOf(":", first + 1) : -1;
  let ms = 0;
  let counter = 0;
  if (first > 0 && second > first + 1) {
    const parsedMs = Number(hlc.slice(0, first));
    const parsedCounter = Number(hlc.slice(first + 1, second));
    if (Number.isFinite(parsedMs) && parsedMs >= 0) ms = Math.floor(parsedMs);
    if (Number.isFinite(parsedCounter) && parsedCounter >= 0) {
      counter = Math.floor(parsedCounter);
    }
  }
  if (counter < 9999) {
    return `${String(ms).padStart(13, "0")}:${String(counter + 1).padStart(4, "0")}:merge`;
  }
  return `${String(ms + 1).padStart(13, "0")}:0000:merge`;
}

function effectiveFieldHlc(node: WhiteboardNode, field: string): string {
  return node.field_hlcs?.[field] ?? effectiveNodeHlc(node);
}

export const MERGEABLE_NODE_FIELDS = [
  "kind",
  "title",
  "x",
  "y",
  "w",
  "h",
  "natural_w",
  "natural_h",
  "z_index",
  "locked",
  "asset",
  "crop",
  "video",
  "lineage",
  "pending_task",
  "source_file_path",
] as const;

export type MergeableNodeField = (typeof MERGEABLE_NODE_FIELDS)[number];

export function nodeFieldEqual(
  a: WhiteboardNode,
  b: WhiteboardNode,
  field: MergeableNodeField
): boolean {
  if (field === "crop") {
    return (
      a.crop.u0 === b.crop.u0 &&
      a.crop.v0 === b.crop.v0 &&
      a.crop.u1 === b.crop.u1 &&
      a.crop.v1 === b.crop.v1
    );
  }
  if (field === "asset") {
    return (
      a.asset.file_path === b.asset.file_path &&
      a.asset.mime_type === b.asset.mime_type &&
      (a.asset.source_conversation_id ?? null) ===
        (b.asset.source_conversation_id ?? null) &&
      (a.asset.source_message_id ?? null) === (b.asset.source_message_id ?? null) &&
      (a.asset.source_attachment_index ?? null) ===
        (b.asset.source_attachment_index ?? null) &&
      (a.asset.source_blob_uuid ?? null) === (b.asset.source_blob_uuid ?? null)
    );
  }
  if (field === "lineage") {
    return (
      a.lineage.parent_node_id === b.lineage.parent_node_id &&
      a.lineage.source_task_id === b.lineage.source_task_id &&
      a.lineage.action === b.lineage.action &&
      a.lineage.prompt === b.lineage.prompt
    );
  }
  if (field === "video") {
    return JSON.stringify(a.video ?? null) === JSON.stringify(b.video ?? null);
  }
  if (field === "pending_task") {
    return (
      JSON.stringify(a.pending_task ?? null) === JSON.stringify(b.pending_task ?? null)
    );
  }
  return a[field] === b[field];
}

/** Deep-copies a single mergeable field from `src` onto `dst`. */
export function copyNodeField(
  dst: WhiteboardNode,
  src: WhiteboardNode,
  field: MergeableNodeField
): void {
  if (field === "crop") {
    dst.crop = { ...src.crop };
  } else if (field === "asset") {
    dst.asset = { ...src.asset };
  } else if (field === "lineage") {
    dst.lineage = { ...src.lineage };
  } else if (field === "video") {
    if (src.video) dst.video = { ...src.video };
    else delete dst.video;
  } else if (field === "pending_task") {
    dst.pending_task = src.pending_task ? { ...src.pending_task } : null;
  } else if (field === "source_file_path") {
    if (src.source_file_path !== undefined) dst.source_file_path = src.source_file_path;
    else delete dst.source_file_path;
  } else {
    (dst as unknown as Record<string, unknown>)[field] = src[field];
  }
}

/**
 * Stamps `hlc` onto `after` and its changed `field_hlcs` entries.
 * For existing nodes lacking prior `field_hlcs` (legacy nodes), seeds unchanged
 * mergeable fields with `effectiveNodeHlc(before)` so raising `after.hlc` never
 * causes unchanged fields to overwrite a peer's concurrent edits during 3-way merge.
 */
export function stampNodeMutation(
  before: WhiteboardNode | null,
  after: WhiteboardNode,
  hlc: string
): WhiteboardNode {
  const nextFieldHlcs: Record<string, string> = {};
  if (!before) {
    for (const field of MERGEABLE_NODE_FIELDS) {
      nextFieldHlcs[field] = hlc;
    }
    return {
      ...after,
      hlc,
      field_hlcs: nextFieldHlcs,
    };
  }

  const prevNodeHlc = effectiveNodeHlc(before);
  let anyChanged = false;
  for (const field of MERGEABLE_NODE_FIELDS) {
    const prevFieldHlc = before.field_hlcs?.[field] ?? prevNodeHlc;
    if (!nodeFieldEqual(before, after, field)) {
      nextFieldHlcs[field] = hlc;
      anyChanged = true;
    } else {
      nextFieldHlcs[field] = prevFieldHlc;
    }
  }

  if (!anyChanged) {
    return after;
  }

  return {
    ...after,
    hlc,
    field_hlcs: nextFieldHlcs,
  };
}

function mergeNodeFields(
  local: WhiteboardNode,
  remote: WhiteboardNode
): WhiteboardNode {
  const hasAnyHlc = Boolean(
    local.hlc || local.field_hlcs || remote.hlc || remote.field_hlcs
  );
  if (!hasAnyHlc) {
    return remote.updated_at_ms > local.updated_at_ms
      ? cloneNode(remote)
      : cloneNode(local);
  }
  const base =
    compareHlcStrings(effectiveNodeHlc(remote), effectiveNodeHlc(local)) > 0
      ? cloneNode(remote)
      : cloneNode(local);
  const mergedFieldHlcs: Record<string, string> = {
    ...remote.field_hlcs,
    ...local.field_hlcs,
  };

  for (const field of MERGEABLE_NODE_FIELDS) {
    const lHlc = effectiveFieldHlc(local, field);
    const rHlc = effectiveFieldHlc(remote, field);
    const cmp = compareHlcStrings(rHlc, lHlc);
    if (cmp > 0) {
      copyNodeField(base, remote, field);
      mergedFieldHlcs[field] = rHlc;
    } else {
      copyNodeField(base, local, field);
      mergedFieldHlcs[field] = lHlc;
    }
  }

  base.updated_at_ms = Math.max(local.updated_at_ms, remote.updated_at_ms);
  const topHlc =
    compareHlcStrings(effectiveNodeHlc(remote), effectiveNodeHlc(local)) > 0
      ? effectiveNodeHlc(remote)
      : effectiveNodeHlc(local);
  base.hlc = topHlc;
  if (Object.keys(mergedFieldHlcs).length > 0) {
    base.field_hlcs = mergedFieldHlcs;
  }
  return base;
}

/**
 * Node- and field-level 3-way merge for ETag CAS 412 conflict resolution.
 * Supports HLC field-level LWW and 7-day tombstones (preventing zombie resurrection
 * when `node_hlc <= tombstone.hlc`). Always preserves `local.camera`.
 */
export function mergeBoards(
  base: WhiteboardDocument | null,
  local: WhiteboardDocument,
  remote: WhiteboardDocument,
  nowMs?: number
): WhiteboardDocument {
  const referenceNowMs =
    nowMs ??
    Math.max(local.updated_at_ms, remote.updated_at_ms, base?.updated_at_ms ?? 0);

  // Merge & prune 7-day tombstones from both sides (newest HLC wins per nodeId).
  const mergedTombstones: Record<string, WhiteboardTombstone> = {};
  const ingestTombstones = (src: Record<string, WhiteboardTombstone> | undefined) => {
    if (!src) return;
    for (const [id, entry] of Object.entries(src)) {
      if (referenceNowMs - entry.deleted_at_ms > TOMBSTONE_TTL_MS) continue;
      const existing = mergedTombstones[id];
      if (!existing || compareHlcStrings(entry.hlc, existing.hlc) > 0) {
        mergedTombstones[id] = { hlc: entry.hlc, deleted_at_ms: entry.deleted_at_ms };
      }
    }
  };
  ingestTombstones(local.tombstones);
  ingestTombstones(remote.tombstones);

  const baseMap = new Map<string, WhiteboardNode>();
  if (base) {
    for (const node of base.nodes) baseMap.set(node.id, node);
  }
  const localMap = new Map<string, WhiteboardNode>();
  for (const node of local.nodes) localMap.set(node.id, node);
  const remoteMap = new Map<string, WhiteboardNode>();
  for (const node of remote.nodes) remoteMap.set(node.id, node);

  const allIds = new Set<string>([...localMap.keys(), ...remoteMap.keys()]);

  const mergedNodes: WhiteboardNode[] = [];
  for (const id of allIds) {
    const b = baseMap.get(id);
    const l = localMap.get(id);
    const r = remoteMap.get(id);
    const tomb = mergedTombstones[id];

    const isKilledByTombstone = (node: WhiteboardNode): boolean =>
      tomb !== undefined && compareHlcStrings(maxNodeHlc(node), tomb.hlc) <= 0;

    if (l && r) {
      const merged = mergeNodeFields(l, r);
      if (!isKilledByTombstone(merged)) {
        mergedNodes.push(merged);
      }
    } else if (l && !r) {
      if (isKilledByTombstone(l)) continue;
      if (!b) {
        mergedNodes.push(cloneNode(l));
      } else if (
        compareHlcStrings(maxNodeHlc(l), maxNodeHlc(b)) > 0 ||
        l.updated_at_ms > b.updated_at_ms
      ) {
        mergedNodes.push(cloneNode(l));
      }
    } else if (!l && r) {
      if (isKilledByTombstone(r)) continue;
      if (!b) {
        mergedNodes.push(cloneNode(r));
      } else if (
        compareHlcStrings(maxNodeHlc(r), maxNodeHlc(b)) > 0 ||
        r.updated_at_ms > b.updated_at_ms
      ) {
        mergedNodes.push(cloneNode(r));
      }
    }
  }

  // Deterministic de-overlap for concurrently added nodes (e.g. two peers
  // deriving from the same source card at identical coordinates like (432, 0)).
  // Only runs when both sides independently added at least one new node not in base,
  // preserving intentional overlaps made by a single peer or already in base.
  const localOnlyNew: WhiteboardNode[] = [];
  const remoteOnlyNew: WhiteboardNode[] = [];
  for (const node of mergedNodes) {
    if (baseMap.has(node.id)) continue;
    const inLocal = localMap.has(node.id);
    const inRemote = remoteMap.has(node.id);
    if (inLocal && !inRemote) localOnlyNew.push(node);
    else if (!inLocal && inRemote) remoteOnlyNew.push(node);
  }
  if (localOnlyNew.length > 0 && remoteOnlyNew.length > 0) {
    const concurrentNew = [...localOnlyNew, ...remoteOnlyNew].toSorted(
      (a, b) =>
        a.updated_at_ms - b.updated_at_ms || (a.id < b.id ? -1 : a.id > b.id ? 1 : 0)
    );
    const concurrentNewIds = new Set(concurrentNew.map((n) => n.id));
    const placed: WhiteboardNode[] = mergedNodes.filter(
      (n) => !concurrentNewIds.has(n.id)
    );
    for (const node of concurrentNew) {
      if (placed.some((other) => rectsOverlap(node, other, 8))) {
        const parentId = node.lineage.parent_node_id;
        const parent = parentId ? placed.find((p) => p.id === parentId) : undefined;
        const pos = parent
          ? placeDerivedNode(parent, node.w, node.h, placed)
          : placeStandaloneNode(node.w, node.h, placed);
        if (pos.x !== node.x || pos.y !== node.y) {
          node.x = pos.x;
          node.y = pos.y;
          let baseHlc = maxNodeHlc(node);
          const xHlc = effectiveFieldHlc(node, "x");
          const yHlc = effectiveFieldHlc(node, "y");
          if (compareHlcStrings(xHlc, baseHlc) > 0) baseHlc = xHlc;
          if (compareHlcStrings(yHlc, baseHlc) > 0) baseHlc = yHlc;
          const bumpedHlc = bumpDeoverlapHlc(baseHlc);
          node.field_hlcs = {
            ...node.field_hlcs,
            x: bumpedHlc,
            y: bumpedHlc,
          };
          const bumpedMs = Number(bumpedHlc.slice(0, bumpedHlc.indexOf(":")));
          node.updated_at_ms = Math.max(
            node.updated_at_ms + 1,
            Number.isFinite(bumpedMs) ? bumpedMs : 0
          );
        }
      }
      placed.push(node);
    }
  }

  mergedNodes.sort((a, b) => a.z_index - b.z_index || a.id.localeCompare(b.id));

  const pickNewerTitle = (): string => {
    if (remote.updated_at_ms !== local.updated_at_ms) {
      return remote.updated_at_ms > local.updated_at_ms ? remote.title : local.title;
    }
    return remote.title > local.title ? remote.title : local.title;
  };

  let title = local.title;
  if (base) {
    const localTitleChanged = local.title !== base.title;
    const remoteTitleChanged = remote.title !== base.title;
    if (!localTitleChanged && remoteTitleChanged) {
      title = remote.title;
    } else if (localTitleChanged && remoteTitleChanged) {
      title = pickNewerTitle();
    }
  } else {
    title = pickNewerTitle();
  }

  const localCanvas = normalizeCanvasSettings(local.canvas);
  const remoteCanvas = normalizeCanvasSettings(remote.canvas);
  const baseCanvas = base ? normalizeCanvasSettings(base.canvas) : null;
  const pickCanvasField = <K extends keyof WhiteboardCanvasSettings>(
    key: K
  ): WhiteboardCanvasSettings[K] => {
    if (localCanvas[key] === remoteCanvas[key]) return localCanvas[key];
    if (baseCanvas) {
      const localChanged = localCanvas[key] !== baseCanvas[key];
      const remoteChanged = remoteCanvas[key] !== baseCanvas[key];
      if (!localChanged && remoteChanged) return remoteCanvas[key];
      if (localChanged && !remoteChanged) return localCanvas[key];
    }
    if (remote.updated_at_ms !== local.updated_at_ms) {
      return remote.updated_at_ms > local.updated_at_ms
        ? remoteCanvas[key]
        : localCanvas[key];
    }
    return String(remoteCanvas[key]) > String(localCanvas[key])
      ? remoteCanvas[key]
      : localCanvas[key];
  };
  const canvas: WhiteboardCanvasSettings = {
    background: pickCanvasField("background"),
    show_grid: pickCanvasField("show_grid"),
  };

  return {
    schema_version: WHITEBOARD_SCHEMA_VERSION,
    id: local.id,
    title,
    conversation_id: local.conversation_id || remote.conversation_id,
    created_at_ms: Math.min(local.created_at_ms, remote.created_at_ms),
    updated_at_ms: Math.max(local.updated_at_ms, remote.updated_at_ms),
    camera: { ...local.camera },
    canvas,
    nodes: mergedNodes,
    ...(Object.keys(mergedTombstones).length > 0
      ? { tombstones: mergedTombstones }
      : {}),
  };
}

export const NODE_GAP = 32;
export const COLLISION_MARGIN = 16;
export const MAX_COLUMN_STACK = 3;

export function rectsOverlap(a: WorldRect, b: WorldRect, margin = 0): boolean {
  return (
    a.x < b.x + b.w + margin &&
    a.x + a.w + margin > b.x &&
    a.y < b.y + b.h + margin &&
    a.y + a.h + margin > b.y
  );
}

/**
 * Deterministic collision-free placement for a derived edit (`remove_bg`,
 * `upscale`, `quick_edit`) beside `source` (`whiteboard-contract.md` v5 §6.1).
 *
 * Sibling variants of the same `source` stack vertically in the preferred right
 * column (`colX = source.x + source.w + 32`), up to `MAX_COLUMN_STACK = 3`
 * rows, then advance rightward into a fresh column. Guaranteed zero overlap.
 */
export function placeDerivedNode(
  source: WhiteboardNode,
  width: number,
  height: number,
  nodes: readonly WhiteboardNode[]
): { x: number; y: number } {
  let colX = source.x + source.w + NODE_GAP;

  const rightChildren = nodes.filter(
    (n) => n.lineage.parent_node_id === source.id && Math.abs(n.x - colX) <= 48
  );

  let y = source.y;
  let stackRow = 0;
  let maxRightInCol = colX + width;

  if (rightChildren.length > 0) {
    let lowestBottom = -Infinity;
    for (const child of rightChildren) {
      if (child.y + child.h > lowestBottom) lowestBottom = child.y + child.h;
      if (child.x + child.w > maxRightInCol) maxRightInCol = child.x + child.w;
    }
    y = lowestBottom + NODE_GAP;
    stackRow = rightChildren.length;
  }

  for (let colAttempt = 0; colAttempt < 64; colAttempt += 1) {
    while (stackRow < MAX_COLUMN_STACK) {
      const cand: WorldRect = { x: colX, y, w: width, h: height };
      let lowestBlockerBottom = -Infinity;
      let collided = false;
      for (const n of nodes) {
        if (rectsOverlap(cand, n, COLLISION_MARGIN)) {
          collided = true;
          if (n.y + n.h > lowestBlockerBottom) lowestBlockerBottom = n.y + n.h;
          if (n.x + n.w > maxRightInCol) maxRightInCol = n.x + n.w;
        }
      }
      if (!collided) {
        return { x: colX, y };
      }
      y = lowestBlockerBottom + NODE_GAP;
      stackRow += 1;
    }

    colX = Math.max(colX + width, maxRightInCol) + NODE_GAP;
    y = source.y;
    stackRow = 0;
    maxRightInCol = colX + width;
  }

  let maxRight = colX;
  for (const n of nodes) {
    if (n.x + n.w > maxRight) maxRight = n.x + n.w;
  }
  return { x: maxRight + NODE_GAP, y: source.y };
}

/**
 * Places additional horizontal nodes to the right of `anchor` along `anchor.y`,
 * stepping right on any collision against `occupied` (and each other).
 */
export function placeHorizontalFollowing(
  anchor: WorldRect,
  sizes: readonly { w: number; h: number }[],
  existing: readonly WorldRect[]
): { x: number; y: number }[] {
  const occupied: WorldRect[] = [...existing, anchor];
  const positions: { x: number; y: number }[] = [];
  let prevRight = anchor.x + anchor.w;
  const rowY = anchor.y;

  for (const size of sizes) {
    let x = prevRight + NODE_GAP;
    for (let guard = 0; guard < 128; guard += 1) {
      const cand: WorldRect = { x, y: rowY, w: size.w, h: size.h };
      let maxBlockerRight = -Infinity;
      let collided = false;
      for (const occ of occupied) {
        if (rectsOverlap(cand, occ, COLLISION_MARGIN)) {
          collided = true;
          if (occ.x + occ.w > maxBlockerRight) maxBlockerRight = occ.x + occ.w;
        }
      }
      if (!collided) break;
      x = maxBlockerRight + NODE_GAP;
    }
    const placed: WorldRect = { x, y: rowY, w: size.w, h: size.h };
    occupied.push(placed);
    positions.push({ x, y: rowY });
    prevRight = x + size.w;
  }

  return positions;
}

/**
 * Deterministic collision-free placement for multi-output `split_layers`:
 * layer 0 uses `placeDerivedNode`, subsequent layers expand horizontally
 * rightward along `layer0.y` with `NODE_GAP = 32` and collision avoidance.
 */
export function placeSplitLayersNodes(
  source: WhiteboardNode,
  sizes: readonly { w: number; h: number }[],
  nodes: readonly WhiteboardNode[]
): { x: number; y: number }[] {
  if (sizes.length === 0) return [];
  const firstSize = sizes[0]!;
  const firstPos = placeDerivedNode(source, firstSize.w, firstSize.h, nodes);
  if (sizes.length === 1) return [firstPos];

  const rest = placeHorizontalFollowing(
    { x: firstPos.x, y: firstPos.y, w: firstSize.w, h: firstSize.h },
    sizes.slice(1),
    nodes
  );
  return [firstPos, ...rest];
}

/**
 * Deterministic collision-free placement for standalone nodes opened from chat
 * or dropped onto the canvas (`whiteboard-contract.md` v5 §6.1).
 *
 * Empty board -> `(0, 0)`. Otherwise appends to the bottom row until row width
 * exceeds `max(avgW, 240) * 3.5`, then wraps cleanly to a new row.
 */
export function placeStandaloneNode(
  width: number,
  height: number,
  nodes: readonly WhiteboardNode[]
): { x: number; y: number } {
  if (nodes.length === 0) {
    return { x: 0, y: 0 };
  }

  let boardMinX = Infinity;
  let boardMaxBottom = -Infinity;
  let totalW = 0;
  let bottomAnchor = nodes[0]!;
  for (const n of nodes) {
    if (n.x < boardMinX) boardMinX = n.x;
    if (n.y + n.h > boardMaxBottom) {
      boardMaxBottom = n.y + n.h;
      bottomAnchor = n;
    }
    totalW += n.w;
  }
  const avgW = totalW / nodes.length;
  const maxRowWidth = Math.max(avgW, 240) * 3.5;

  const rowNodes = nodes.filter(
    (n) => n.y < bottomAnchor.y + bottomAnchor.h && n.y + n.h > bottomAnchor.y
  );
  let rowLeft = Infinity;
  let rowRight = -Infinity;
  let rowY = Infinity;
  for (const n of rowNodes) {
    if (n.x < rowLeft) rowLeft = n.x;
    if (n.x + n.w > rowRight) rowRight = n.x + n.w;
    if (n.y < rowY) rowY = n.y;
  }

  let x: number;
  let y: number;
  if (rowRight + NODE_GAP + width - rowLeft <= maxRowWidth) {
    x = rowRight + NODE_GAP;
    y = rowY;
  } else {
    x = boardMinX;
    y = boardMaxBottom + NODE_GAP;
  }

  for (let guard = 0; guard < 128; guard += 1) {
    const cand: WorldRect = { x, y, w: width, h: height };
    let maxBlockerRight = -Infinity;
    let maxBlockerBottom = -Infinity;
    let collided = false;
    for (const n of nodes) {
      if (rectsOverlap(cand, n, COLLISION_MARGIN)) {
        collided = true;
        if (n.x + n.w > maxBlockerRight) maxBlockerRight = n.x + n.w;
        if (n.y + n.h > maxBlockerBottom) maxBlockerBottom = n.y + n.h;
      }
    }
    if (!collided) return { x, y };
    const nextX = maxBlockerRight + NODE_GAP;
    if (nextX + width - boardMinX <= maxRowWidth) {
      x = nextX;
    } else {
      x = boardMinX;
      y = Math.max(y + height, maxBlockerBottom) + NODE_GAP;
    }
  }

  return { x: boardMinX, y: boardMaxBottom + NODE_GAP };
}

/**
 * Returns true when `node` is completely visible inside the current screen viewport.
 */
export function isNodeVisibleInViewport(
  node: WorldRect,
  camera: WhiteboardCamera,
  viewport: { w: number; h: number }
): boolean {
  if (viewport.w <= 0 || viewport.h <= 0 || camera.zoom <= 0) return false;
  const sx0 = node.x * camera.zoom + camera.x;
  const sy0 = node.y * camera.zoom + camera.y;
  const sx1 = (node.x + node.w) * camera.zoom + camera.x;
  const sy1 = (node.y + node.h) * camera.zoom + camera.y;
  return sx0 >= 0 && sy0 >= 0 && sx1 <= viewport.w && sy1 <= viewport.h;
}

/**
 * Places a newly added node at the center of the user's current viewport.
 * If that spot overlaps an existing card, nudges by the minimum distance needed
 * to clear collisions (preferring positions that stay inside the current viewport).
 */
export function placeNodeInViewportCenter(
  width: number,
  height: number,
  camera: WhiteboardCamera,
  viewport: { w: number; h: number },
  nodes: readonly WhiteboardNode[]
): { x: number; y: number } {
  if (viewport.w <= 0 || viewport.h <= 0 || camera.zoom <= 0) {
    return placeStandaloneNode(width, height, nodes);
  }

  const cx = (viewport.w * 0.5 - camera.x) / camera.zoom;
  const cy = (viewport.h * 0.5 - camera.y) / camera.zoom;
  const idealX = cx - width * 0.5;
  const idealY = cy - height * 0.5;

  const isFree = (x: number, y: number) =>
    !nodes.some((n) =>
      rectsOverlap({ x, y, w: width, h: height }, n, COLLISION_MARGIN)
    );

  if (isFree(idealX, idealY)) {
    return { x: idealX, y: idealY };
  }

  const vpLeft = -camera.x / camera.zoom;
  const vpTop = -camera.y / camera.zoom;
  const vpRight = (viewport.w - camera.x) / camera.zoom;
  const vpBottom = (viewport.h - camera.y) / camera.zoom;
  const inViewport = (x: number, y: number) =>
    x >= vpLeft && x + width <= vpRight && y >= vpTop && y + height <= vpBottom;

  type Candidate = { x: number; y: number; distSq: number };
  const best: { inside: Candidate | null; any: Candidate | null } = {
    inside: null,
    any: null,
  };

  const consider = (x: number, y: number) => {
    if (!isFree(x, y)) return;
    const dx = x - idealX;
    const dy = y - idealY;
    const distSq = dx * dx + dy * dy;
    if (best.any === null || distSq < best.any.distSq) {
      best.any = { x, y, distSq };
    }
    if (inViewport(x, y) && (best.inside === null || distSq < best.inside.distSq)) {
      best.inside = { x, y, distSq };
    }
  };

  // Edge-adjacent candidates around any node blocking the viewport center.
  for (const n of nodes) {
    if (
      !rectsOverlap({ x: idealX, y: idealY, w: width, h: height }, n, COLLISION_MARGIN)
    ) {
      continue;
    }
    consider(n.x + n.w + NODE_GAP, idealY);
    consider(n.x - width - NODE_GAP, idealY);
    consider(idealX, n.y + n.h + NODE_GAP);
    consider(idealX, n.y - height - NODE_GAP);
  }

  // Expanding grid rings around the viewport center for minimal-distance clearance.
  const step = Math.max(24, Math.min(width, height) * 0.25);
  for (let ring = 1; ring <= 14; ring += 1) {
    for (let gx = -ring; gx <= ring; gx += 1) {
      for (let gy = -ring; gy <= ring; gy += 1) {
        if (Math.abs(gx) !== ring && Math.abs(gy) !== ring) continue;
        consider(idealX + gx * step, idealY + gy * step);
      }
    }
    if (best.inside !== null) break;
  }

  if (best.inside !== null) return { x: best.inside.x, y: best.inside.y };
  if (best.any !== null) return { x: best.any.x, y: best.any.y };
  return placeStandaloneNode(width, height, nodes);
}

/**
 * Finds a clean non-overlapping world position for a new node of size `(w, h)`.
 * If `anchor` is provided, places to the right of `anchor` first, stepping right
 * or down until clear of existing nodes.
 */
export function findNonOverlappingPlacement(
  nodes: readonly WhiteboardNode[],
  w: number,
  h: number,
  anchor?: { x: number; y: number }
): { x: number; y: number } {
  const gap = 32;
  const startX = anchor ? anchor.x : 80;
  const startY = anchor ? anchor.y : 80;

  const isFree = (x: number, y: number) =>
    !nodes.some((n) => rectsOverlap({ x, y, w, h }, n, 12));

  if (isFree(startX, startY)) {
    return { x: startX, y: startY };
  }

  // Step right in columns, wrapping to next row every 4 tries.
  for (let row = 0; row < 20; row++) {
    for (let col = 0; col < 6; col++) {
      const cx = startX + col * (w + gap);
      const cy = startY + row * (h + gap);
      if (isFree(cx, cy)) {
        return { x: cx, y: cy };
      }
    }
  }

  // Fallback: place to the right of the rightmost node.
  let maxRight = startX;
  for (const n of nodes) {
    if (n.x + n.w > maxRight) maxRight = n.x + n.w;
  }
  return { x: maxRight + gap, y: startY };
}

export function nextZIndex(nodes: readonly WhiteboardNode[]): number {
  let max = 0;
  for (const n of nodes) {
    if (n.z_index > max) max = n.z_index;
  }
  return max + 1;
}

export type WhiteboardReorderMode = "front" | "forward" | "backward" | "back";

function sortNodesByZOrder(nodes: readonly WhiteboardNode[]): WhiteboardNode[] {
  return nodes.toSorted(
    (a, b) => a.z_index - b.z_index || (a.id < b.id ? -1 : a.id > b.id ? 1 : 0)
  );
}

/**
 * Pure Figma-style layer reorder computation.
 * Returns the next ordered node list when the z-order actually changes, or
 * `null` when the requested move is a no-op (e.g. already at the boundary).
 */
export function computeReorderedNodeOrder(
  nodes: readonly WhiteboardNode[],
  ids: readonly string[],
  mode: WhiteboardReorderMode
): WhiteboardNode[] | null {
  if (nodes.length <= 1 || ids.length === 0) return null;
  const sorted = sortNodesByZOrder(nodes);
  const selected = new Set(ids);
  let selectedCount = 0;
  for (const n of sorted) {
    if (selected.has(n.id)) selectedCount += 1;
  }
  if (selectedCount === 0 || selectedCount === sorted.length) return null;

  let next: WhiteboardNode[];
  if (mode === "front") {
    const unselected = sorted.filter((n) => !selected.has(n.id));
    const chosen = sorted.filter((n) => selected.has(n.id));
    next = [...unselected, ...chosen];
  } else if (mode === "back") {
    const chosen = sorted.filter((n) => selected.has(n.id));
    const unselected = sorted.filter((n) => !selected.has(n.id));
    next = [...chosen, ...unselected];
  } else if (mode === "forward") {
    next = [...sorted];
    for (let i = next.length - 2; i >= 0; i -= 1) {
      if (selected.has(next[i]!.id) && !selected.has(next[i + 1]!.id)) {
        const tmp = next[i]!;
        next[i] = next[i + 1]!;
        next[i + 1] = tmp;
      }
    }
  } else {
    next = [...sorted];
    for (let i = 1; i < next.length; i += 1) {
      if (selected.has(next[i]!.id) && !selected.has(next[i - 1]!.id)) {
        const tmp = next[i]!;
        next[i] = next[i - 1]!;
        next[i - 1] = tmp;
      }
    }
  }

  let changed = false;
  for (let i = 0; i < sorted.length; i += 1) {
    if (sorted[i]!.id !== next[i]!.id) {
      changed = true;
      break;
    }
  }
  return changed ? next : null;
}

/** Pure predicate controlling whether a layer reorder action is enabled. */
export function canReorderNodes(
  nodes: readonly WhiteboardNode[],
  ids: readonly string[],
  mode: WhiteboardReorderMode
): boolean {
  return computeReorderedNodeOrder(nodes, ids, mode) !== null;
}

const BATCH_GRID_GAP = 28;
const BATCH_GRID_EXISTING_OFFSET_X = 64;
const BATCH_GRID_TARGET_LONG_EDGE = 420;
const BATCH_GRID_MIN_SIDE = 160;
const BATCH_GRID_MAX_SIDE = 560;

export interface BatchGridItemSize {
  naturalWidth: number;
  naturalHeight: number;
}

export interface BatchGridPlacement {
  x: number;
  y: number;
  w: number;
  h: number;
}

/**
 * Normalizes a media item's natural dimensions to a balanced Figma-style grid
 * card size (~420px long edge, each side clamped to [160, 560]).
 */
export function normalizeBatchGridCardSize(
  naturalWidth: number,
  naturalHeight: number
): { w: number; h: number } {
  const nw = isFiniteNumber(naturalWidth) && naturalWidth > 0 ? naturalWidth : 1024;
  const nh = isFiniteNumber(naturalHeight) && naturalHeight > 0 ? naturalHeight : 1024;
  const scale = BATCH_GRID_TARGET_LONG_EDGE / Math.max(nw, nh);
  const w = Math.min(
    BATCH_GRID_MAX_SIDE,
    Math.max(BATCH_GRID_MIN_SIDE, Math.round(nw * scale))
  );
  const h = Math.min(
    BATCH_GRID_MAX_SIDE,
    Math.max(BATCH_GRID_MIN_SIDE, Math.round(nh * scale))
  );
  return { w, h };
}

/**
 * Deterministic Figma Tidy-Up / Grid Auto-Layout placement for a batch of media
 * items (ordered chronologically).
 *
 * - Columns: `min(4, max(1, ceil(sqrt(items.length))))`
 * - Top-aligned rows, left-aligned column tracks, `GAP = 28px`
 * - Empty board: grid centered around `(0, 0)`
 * - Non-empty board: never moves existing nodes; places the new grid at
 *   `(maxX + 64, minY)` to the right of existing nodes' bounding box.
 */
export function placeBatchInGrid(
  items: readonly BatchGridItemSize[],
  existingNodes: readonly Pick<WhiteboardNode, "x" | "y" | "w" | "h">[]
): BatchGridPlacement[] {
  if (items.length === 0) return [];

  const sizes = items.map((item) =>
    normalizeBatchGridCardSize(item.naturalWidth, item.naturalHeight)
  );
  const cols = Math.min(4, Math.max(1, Math.ceil(Math.sqrt(items.length))));
  const rows = Math.ceil(items.length / cols);

  const colWidths = Array.from({ length: cols }, () => 0);
  const rowHeights = Array.from({ length: rows }, () => 0);
  for (let i = 0; i < sizes.length; i += 1) {
    const r = Math.floor(i / cols);
    const c = i % cols;
    const sz = sizes[i]!;
    if (sz.w > colWidths[c]!) colWidths[c] = sz.w;
    if (sz.h > rowHeights[r]!) rowHeights[r] = sz.h;
  }

  const colOffsets = Array.from({ length: cols }, () => 0);
  for (let c = 1; c < cols; c += 1) {
    colOffsets[c] = colOffsets[c - 1]! + colWidths[c - 1]! + BATCH_GRID_GAP;
  }
  const rowOffsets = Array.from({ length: rows }, () => 0);
  for (let r = 1; r < rows; r += 1) {
    rowOffsets[r] = rowOffsets[r - 1]! + rowHeights[r - 1]! + BATCH_GRID_GAP;
  }

  const totalW =
    colWidths.reduce((sum, w) => sum + w, 0) + Math.max(0, cols - 1) * BATCH_GRID_GAP;
  const totalH =
    rowHeights.reduce((sum, h) => sum + h, 0) + Math.max(0, rows - 1) * BATCH_GRID_GAP;

  let originX: number;
  let originY: number;
  if (existingNodes.length === 0) {
    originX = Math.round(-totalW / 2);
    originY = Math.round(-totalH / 2);
  } else {
    let maxX = -Infinity;
    let minY = Infinity;
    for (const node of existingNodes) {
      if (node.x + node.w > maxX) maxX = node.x + node.w;
      if (node.y < minY) minY = node.y;
    }
    originX = Math.round(maxX + BATCH_GRID_EXISTING_OFFSET_X);
    originY = Math.round(minY);
  }

  return sizes.map((sz, i) => {
    const r = Math.floor(i / cols);
    const c = i % cols;
    return {
      x: originX + colOffsets[c]!,
      y: originY + rowOffsets[r]!,
      w: sz.w,
      h: sz.h,
    };
  });
}

/**
 * Local upload placeholders (`wb-drop-*` with empty `file_path`) are purely
 * client-transient UI state: they render a standard upload spinner (never the
 * AI image-generation skeleton) and are never persisted into `.cboard.json`.
 */
export function isLocalUploadPlaceholder(
  node: Pick<WhiteboardNode, "pending_task" | "asset">
): boolean {
  return Boolean(
    node.pending_task?.task_id.startsWith("wb-drop-") && !node.asset.file_path
  );
}

/** Returns a document snapshot with all local upload placeholders stripped. */
export function stripLocalUploadPlaceholders(
  doc: WhiteboardDocument
): WhiteboardDocument {
  if (!doc.nodes.some(isLocalUploadPlaceholder)) return doc;
  return {
    ...doc,
    nodes: doc.nodes.filter((n) => !isLocalUploadPlaceholder(n)),
  };
}
