/**
 * Declarative Generative UI view tree contract, pure bounded expression
 * evaluator, condition matcher, and state action reducer.
 *
 * React's native renderer (`DeclarativeUiView.tsx`) imports it. Two copies
 * follow it and must change with it: the frame runtime (`runtime.ts`, whose
 * bootstrap is serialized into the frame and cannot import), which draws every
 * view on iOS and Android, and the Pion renderer
 * (`comma_app/src/dynamic_ui_view.pion`).
 * Zero `eval`, zero DOM dependency, fully deterministic.
 */

import { viewDrawing } from "./viewDraw";

/** What the drawings come to; the frame runtime gets the same functions. */
export const {
  isTileSize,
  formatFiniteNumber,
  chartDomain,
  niceStep,
  chartTicks,
  monotonePath,
  isMicroChart,
  microChart,
  dotRows,
  segmentShares,
  gaugePath,
  gaugeTall,
  formatFigure,
  isCurrencySign,
  levelFigures,
  tightUnit,
  groupsFigure,
  textEms,
  figureWidth,
  figureSize,
  VIEW_ROOM,
  stacksValues,
  liesUnderWords,
  figureWords,
  partTone,
  iconTone,
  rowMarks,
  facePile,
} = viewDrawing();

export type ViewTone = "neutral" | "brand" | "info" | "success" | "warning" | "error";
export type ViewGap = "xs" | "sm" | "md" | "lg";
export type ViewAlign = "start" | "center" | "end" | "stretch";
export type ViewJustify = "start" | "between" | "end";
export type ViewTextRole = "title" | "heading" | "body" | "caption" | "label" | "mono";
export type ViewStateScalar = string | number | boolean | null;
export type ViewState = Record<string, ViewStateScalar>;

/**
 * Where a view is drawn: a Home tile (`regular`, a square of one cell, or
 * `large`, the full row and one to two cells high), its opened workspace
 * (`expanded`) or a chat message (`chat`). The host names it and a
 * `when` reads it as `$size`; it is never part of the saved state.
 */
export const VIEW_SIZES = ["small", "medium", "large", "expanded", "chat"] as const;
export type ViewSize = (typeof VIEW_SIZES)[number];

export type ViewDensity = "compact" | "comfortable";

/** The glyphs a view can name; every renderer draws all of them. */
export const VIEW_ICONS = [
  "sun",
  "moon",
  "cloud",
  "partly-cloudy",
  "rain",
  "snow",
  "clock",
  "calendar",
  "location",
  "bell",
  "check",
  "info",
  "tag",
  "train",
  "airplane",
  "car",
  "shopping-bag",
  "git-pr",
  "git-merge",
  "git-commit",
  "git-branch",
  "circle-dot",
  "file-text",
  "users",
  "message-square",
  "check-circle",
  "alert-circle",
] as const;

/** The services an `icon` can name instead: each is drawn as its own logo, in its colours. */
export const VIEW_BRANDS = [
  "github",
  "linear",
  "slack",
  "notion",
  "figma",
  "stripe",
  "google",
  "gmail",
  "google-calendar",
  "google-drive",
  "google-meet",
  "zoom",
  "microsoft-teams",
  "outlook",
  "telegram",
  "wechat",
  "feishu",
  "dropbox",
  "hubspot",
  "jira",
  "monoid",
] as const;
export type ViewGlyph = (typeof VIEW_ICONS)[number];
export type ViewBrand = (typeof VIEW_BRANDS)[number];
export type ViewIcon = ViewGlyph | ViewBrand | `https://${string}`;

function isPrivateIpv4(host: string): boolean {
  const parts = host.split(".");
  if (parts.length !== 4) return false;
  const nums = parts.map((p) => (/^\d+$/.test(p) ? Number(p) : -1));
  if (nums.some((n) => n < 0 || n > 255)) return false;
  const [a, b] = nums as [number, number, number, number];
  return (
    a === 0 ||
    a === 10 ||
    (a === 100 && b >= 64 && b <= 127) ||
    a === 127 ||
    (a === 169 && b === 254) ||
    (a === 172 && b >= 16 && b <= 31) ||
    (a === 192 && b === 168) ||
    a >= 224
  );
}

/** Whether `value` is a validated public `https://` App Logo URL (matches SalixStore.DynamicUIView). */
export function isPublicHttpsIconUrl(value: string): boolean {
  if (value.length > 512 || !value.startsWith("https://")) return false;
  for (let i = 0; i < value.length; i += 1) {
    const code = value.charCodeAt(i);
    if (code <= 0x20 || code === 0x7f || code === 0x5c) return false;
  }
  try {
    const parsed = new URL(value);
    if (parsed.protocol !== "https:" || parsed.username || parsed.password)
      return false;
    const host = parsed.hostname.toLowerCase();
    if (!host || host.endsWith(".")) return false;
    if (
      host === "localhost" ||
      host.endsWith(".localhost") ||
      host.endsWith(".local") ||
      host.endsWith(".internal")
    ) {
      return false;
    }
    if (host.startsWith("[") || host.includes(":")) return false;
    if (/^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$/.test(host)) {
      return !isPrivateIpv4(host);
    }
    const lastLabel = host.split(".").at(-1) ?? "";
    if (/^(\d+|0x[0-9a-f]+)$/i.test(lastLabel)) return false;
    return host.includes(".");
  } catch {
    return false;
  }
}

/** Where a thing stands: each has one glyph and one colour everywhere. */
export type ViewStatus = "done" | "active" | "waiting" | "failed" | "todo";

export type ViewAction =
  | { set: Record<string, ViewStateScalar> }
  | { toggle: string }
  | { inc: string; by?: number; min?: number; max?: number }
  | { request: string }
  | { openUrl: string }
  | { expand: true }
  | { refresh: true };

export type ViewDelta = {
  value: string;
  direction?: "up" | "down" | "flat";
  good?: boolean;
};

export type ViewKvItem = {
  label: string;
  value: string | number;
  mono?: boolean;
  tone?: ViewTone;
  badge?: string;
};

export type ViewTableCell =
  | string
  | number
  | boolean
  | null
  | { text: string; tone?: ViewTone; mono?: boolean; badge?: string };

export type ViewChartSeries = {
  name: string;
  values: number[];
  tone?: ViewTone;
};

/** One share of a `progress` bar that is made of several. */
export type ViewSegment = {
  label: string;
  value: number;
  /** What its key says instead of the value. */
  valueText?: string;
  tone?: ViewTone;
};

export type ViewTabItem = {
  id: string;
  label: string;
  badge?: string;
  body: ViewNode[];
};

/** A person in `people`: either a display name or `{ name, src? }` with an optional safe avatar URL. */
export type ViewPerson = string | { name: string; src?: string };

export type ViewListItem = {
  title: string;
  subtitle?: string;
  /** Short text at the row's start, such as a time of day. */
  lead?: string;
  icon?: ViewIcon;
  /** Its glyph leads the row, or ends it where an icon or a bar leads. */
  status?: ViewStatus;
  /** Who it is about: a lone face leads the row, several end it. */
  people?: ViewPerson[];
  /** The row's dot when nothing else leads it, its icon, its bar and its badge. */
  tone?: ViewTone;
  /** Short text at the row's end. */
  meta?: string;
  /** An ISO time shown at the row's end as how long ago. */
  at?: string;
  badge?: string;
  when?: string;
  action?: ViewAction;
};

export type ViewDiffSegment = { kind: "same" | "add" | "del"; text: string };

export type ViewRange = { label?: string; start: number; end: number; tone?: ViewTone };

export type ViewSvgTone = ViewTone | "muted";

type SvgPaint = {
  tone?: ViewSvgTone;
  fill?: boolean;
  dash?: boolean;
  strokeWidth?: number;
  opacity?: number;
};

export type ViewSvgShape = SvgPaint &
  (
    | { type: "path"; d: string }
    | { type: "circle"; cx: number; cy: number; r: number }
    | { type: "line"; x1: number; y1: number; x2: number; y2: number }
    | { type: "rect"; x: number; y: number; width: number; height: number; rx?: number }
    | { type: "polyline" | "polygon"; points: string }
    | {
        type: "text";
        x: number;
        y: number;
        text: string;
        anchor?: "start" | "middle" | "end";
        size?: number;
      }
  );

type BaseNode = {
  when?: string;
};

export type ViewNode =
  | (BaseNode & {
      type: "stack";
      gap?: ViewGap;
      align?: ViewAlign;
      children: ViewNode[];
    })
  | (BaseNode & {
      type: "row";
      gap?: ViewGap;
      align?: "start" | "center" | "end";
      justify?: ViewJustify;
      wrap?: boolean;
      children: ViewNode[];
    })
  | (BaseNode & {
      type: "grid";
      cols?: 1 | 2 | 3 | 4;
      gap?: ViewGap;
      children: ViewNode[];
    })
  | (BaseNode & {
      type: "surface";
      title?: string;
      subtitle?: string;
      meta?: string;
      badge?: string;
      /** Its glyph stands in the badge, or in the head alone. */
      status?: ViewStatus;
      /** Whose it is, by name: their faces stand in the head. */
      people?: ViewPerson[];
      tone?: ViewTone;
      source?: string;
      observedAt?: string;
      icon?: ViewIcon;
      /** Compact by default in a tile, comfortable elsewhere. */
      density?: ViewDensity;
      children: ViewNode[];
    })
  | (BaseNode & {
      type: "inset";
      gap?: ViewGap;
      children: ViewNode[];
    })
  | (BaseNode & {
      type: "list";
      /**
       * What each row starts with: its icon or a dot in its tone, an upright
       * bar in its tone, or its number.
       */
      marker?: "dot" | "bar" | "number";
      items: ViewListItem[];
    })
  | (BaseNode & { type: "divider" })
  | (BaseNode & {
      type: "text";
      text: string;
      role?: ViewTextRole;
      tone?: ViewTone;
      muted?: boolean;
      bold?: boolean;
      /** The most lines it takes before it ends in an ellipsis, 1 to 6. */
      lines?: number;
      /** Phrases of the text set in ink among its quiet words. */
      emphasis?: string[];
    })
  | (BaseNode & {
      type: "metric";
      label?: string;
      value: string | number;
      unit?: string;
      delta?: ViewDelta;
      caption?: string;
    })
  | (BaseNode & {
      type: "badge";
      label: string;
      status?: ViewStatus;
      tone?: ViewTone;
    })
  | (BaseNode & {
      type: "progress";
      label?: string;
      /** Left out where `segments` say what fills it. */
      value?: number | string;
      max?: number;
      valueText?: string;
      tone?: ViewTone;
      /** The bar in this many equal pieces, 2 to 12. */
      steps?: number;
      segments?: ViewSegment[];
    })
  | (BaseNode & {
      type: "gauge";
      value: number | string;
      min?: number;
      max?: number;
      /** The figure in it, the value in percent of its range when left out. */
      valueText?: string;
      label?: string;
      /** The words at the scale's two ends. */
      ends?: string[];
      style?: "ring" | "arc";
      tone?: ViewTone;
    })
  | (BaseNode & {
      type: "kv";
      items: ViewKvItem[];
    })
  | (BaseNode & {
      type: "table";
      columns: string[];
      rows: ViewTableCell[][];
      align?: Array<"left" | "center" | "right">;
    })
  | (BaseNode & {
      type: "chart";
      /** `dots`: a dot per value, filled by its share of the most. */
      chart: "bar" | "line" | "dots";
      title?: string;
      unit?: string;
      labels: string[];
      values?: number[];
      /** Where each bar starts, for a bar that spans a range. */
      from?: number[];
      /** The full height: each bar stands in a track as tall. */
      max?: number;
      /** The label of the point that matters now. */
      highlight?: string;
      tone?: ViewTone;
      series?: ViewChartSeries[];
    })
  | (BaseNode & {
      type: "tabs";
      id: string;
      bind?: string;
      active?: string;
      items: ViewTabItem[];
    })
  | (BaseNode & {
      type: "collapse";
      title: string;
      subtitle?: string;
      open?: boolean;
      bind?: string;
      body: ViewNode[];
    })
  | (BaseNode & {
      type: "toggle";
      bind: string;
      label: string;
      note?: string;
      style?: "switch" | "check";
    })
  | (BaseNode & {
      type: "slider";
      bind: string;
      label: string;
      min: number;
      max: number;
      step?: number;
      unit?: string;
    })
  | (BaseNode & {
      type: "stepper";
      bind: string;
      label: string;
      min: number;
      max: number;
      step?: number;
      unit?: string;
    })
  | (BaseNode & {
      type: "segmented";
      bind: string;
      label?: string;
      options: Array<{ value: string; label: string }>;
    })
  | (BaseNode & {
      type: "diff";
      title?: string;
      segments: ViewDiffSegment[];
    })
  | (BaseNode & {
      type: "range_bar";
      label?: string;
      min: number;
      max: number;
      ticks?: string[];
      ranges: ViewRange[];
    })
  | (BaseNode & {
      type: "svg";
      viewBox: string;
      ariaLabel?: string;
      shapes: ViewSvgShape[];
    })
  | (BaseNode & {
      type: "button";
      label: string;
      variant?: "primary" | "secondary" | "ghost";
      action: ViewAction;
    })
  | (BaseNode & {
      type: "link";
      label: string;
      href: string;
      detail?: string;
    });

export type DeclarativeUiPayload = {
  version: number;
  view: ViewNode;
  state?: ViewState;
  summary: string;
  previous_ui_ref?: string;
};

export const VIEW_MAX_NODES = 500;
export const VIEW_MAX_DEPTH = 20;
export const VIEW_MAX_EXPR_LEN = 128;
export const VIEW_MAX_EXPR_OPS = 32;
export const VIEW_MAX_EXPR_DEPTH = 12;
export const VIEW_MAX_STATE_KEYS = 128;
export const VIEW_MAX_STATE_BYTES = 32_768;

// A hyphen is minus in `{expr}`, so a key never holds one.
const STATE_KEY_RE = /^[a-zA-Z_][a-zA-Z0-9_.]{0,63}$/;

export function isValidStateKey(key: unknown): key is string {
  // `__proto__` is the one key whose assignment changes an object's prototype.
  return typeof key === "string" && key !== "__proto__" && STATE_KEY_RE.test(key);
}

/**
 * The widget's own value at `key`. A key such as `constructor` or `toString`
 * names an inherited `Object.prototype` member, never widget state.
 */
export function readState(state: ViewState, key: string): ViewStateScalar | undefined {
  return Object.prototype.hasOwnProperty.call(state, key) ? state[key] : undefined;
}

export function isSafeHttpsUrl(value: unknown): value is string {
  if (typeof value !== "string" || value.length === 0 || value.length > 4000) {
    return false;
  }
  try {
    const parsed = new URL(value);
    return (
      parsed.protocol === "https:" &&
      parsed.hostname.length > 0 &&
      !parsed.username &&
      !parsed.password
    );
  } catch {
    return false;
  }
}

export function isDeclarativeViewPayload(
  payload: unknown
): payload is DeclarativeUiPayload {
  if (!payload || typeof payload !== "object" || Array.isArray(payload)) {
    return false;
  }
  const obj = payload as Record<string, unknown>;
  return (
    typeof obj.view === "object" &&
    obj.view !== null &&
    !Array.isArray(obj.view) &&
    typeof (obj.view as Record<string, unknown>).type === "string"
  );
}

/**
 * Counts nodes and verifies depth budget for a declarative view tree.
 */
export function checkViewBudget(
  node: unknown,
  maxNodes = VIEW_MAX_NODES,
  maxDepth = VIEW_MAX_DEPTH
): { ok: true; nodes: number } | { ok: false; reason: string } {
  let count = 0;
  const walk = (current: unknown, depth: number): string | null => {
    if (depth > maxDepth) return "UI tree exceeds its depth budget";
    if (!current || typeof current !== "object" || Array.isArray(current)) {
      return "Invalid UI node";
    }
    if (++count > maxNodes) return "UI tree exceeds its node budget";
    const n = current as Record<string, unknown>;
    if (Array.isArray(n.children)) {
      for (const child of n.children) {
        const err = walk(child, depth + 1);
        if (err) return err;
      }
    }
    if (Array.isArray(n.body)) {
      for (const child of n.body) {
        const err = walk(child, depth + 1);
        if (err) return err;
      }
    }
    if (n.type === "tabs" && Array.isArray(n.items)) {
      for (const item of n.items) {
        if (
          item &&
          typeof item === "object" &&
          Array.isArray((item as { body?: unknown }).body)
        ) {
          for (const child of (item as { body: unknown[] }).body) {
            const err = walk(child, depth + 1);
            if (err) return err;
          }
        }
      }
    }
    return null;
  };
  const err = walk(node, 0);
  return err ? { ok: false, reason: err } : { ok: true, nodes: count };
}

export function sanitizeState(raw: unknown): ViewState {
  const result: ViewState = {};
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return result;
  let count = 0;
  for (const [key, value] of Object.entries(raw as Record<string, unknown>)) {
    if (count >= VIEW_MAX_STATE_KEYS) break;
    if (!isValidStateKey(key)) continue;
    if (
      value === null ||
      typeof value === "boolean" ||
      typeof value === "string" ||
      (typeof value === "number" && Number.isFinite(value))
    ) {
      result[key] = value;
      count++;
    }
  }
  return result;
}

/**
 * What was kept over a view's own `state`: a widget keeps its answers while its
 * view is written anew. A kept value of another type than the view now starts
 * the key with is no answer to it, so the view's own stands.
 */
export function restoreState(base: ViewState, kept: ViewState): ViewState {
  const result = { ...base };
  for (const [key, value] of Object.entries(kept)) {
    const now = Object.hasOwn(base, key) ? base[key] : null;
    if (now === null || value === null || typeof now === typeof value)
      result[key] = value;
  }
  return result;
}

export function formatScalar(value: ViewStateScalar | undefined): string {
  if (typeof value === "boolean") return value ? "true" : "false";
  if (typeof value === "number") return formatFiniteNumber(value);
  return typeof value === "string" ? value : "";
}

function toNumeric(value: ViewStateScalar | undefined): number {
  if (typeof value === "number" && Number.isFinite(value)) return value;
  if (typeof value === "boolean") return value ? 1 : 0;
  if (typeof value === "string" && value.trim() !== "") {
    const parsed = Number(value);
    if (Number.isFinite(parsed)) return parsed;
  }
  return 0;
}

export function isTruthyScalar(value: ViewStateScalar | undefined): boolean {
  if (typeof value === "boolean") return value;
  if (typeof value === "number") return Number.isFinite(value) && value !== 0;
  return typeof value === "string" && value.trim().length > 0;
}

const SIZE_WHEN_RE = /^\$size\s*(!=|=)([\s\S]*)$/;

/**
 * Evaluates a `when` condition string against state:
 * - `"key"` (truthy)
 * - `"!key"` (falsy)
 * - `"key=value"` (stringified equality)
 * - `"key!=value"` (stringified inequality)
 * - `"$size=large|expanded"`, `"$size!=regular"` (where the view is drawn)
 */
/**
 * Single source of truth for `$size` token matching across v5 `when` and CIR `eq`/`neq`.
 * Normalizes legacy `"regular"` to `"small"`; when a payload declares no explicit `"medium"`
 * branch, `"medium"` falls back to matching `"small"`/`"regular"` so legacy 2-size cards
 * render cleanly instead of blanking out.
 */
export function viewSizeMatches(
  actual: ViewSize,
  candidate: string,
  hasExplicitMedium = false
): boolean {
  const norm = candidate === "regular" ? "small" : candidate;
  if (norm === actual) return true;
  return actual === "medium" && !hasExplicitMedium && norm === "small";
}

/** Single source of truth for `Match.cases` size fallback order. */
export const MATCH_CASE_FALLBACK: Readonly<Record<ViewSize, readonly string[]>> = {
  small: ["small", "regular", "default"],
  medium: ["medium", "regular", "small", "default", "large"],
  large: ["large", "default"],
  expanded: ["expanded", "default", "large"],
  chat: ["chat", "default", "expanded", "large"],
};

export function resolveMatchCase<T>(
  cases: Readonly<Record<string, T>> | undefined,
  size: ViewSize
): T | undefined {
  if (!cases) return undefined;
  for (const key of MATCH_CASE_FALLBACK[size]) {
    if (cases[key] !== undefined) return cases[key];
  }
  return undefined;
}

export function evaluateWhen(
  when: string | undefined,
  state: ViewState,
  size: ViewSize = "chat",
  hasExplicitMedium = false
): boolean {
  if (when === undefined) return true;
  const trimmed = when.trim();
  if (trimmed.length === 0 || trimmed.length > 80) return true;
  const sized = SIZE_WHEN_RE.exec(trimmed);
  if (sized) {
    const named = sized[2]!
      .split("|")
      .some((name) => viewSizeMatches(size, name.trim(), hasExplicitMedium));
    return sized[1] === "!=" ? !named : named;
  }
  const neqIdx = trimmed.indexOf("!=");
  if (neqIdx > 0) {
    const key = trimmed.slice(0, neqIdx).trim();
    const expected = trimmed.slice(neqIdx + 2).trim();
    if (!isValidStateKey(key)) return false;
    return formatScalar(readState(state, key)) !== expected;
  }
  const eqIdx = trimmed.indexOf("=");
  if (eqIdx > 0) {
    const key = trimmed.slice(0, eqIdx).trim();
    const expected = trimmed.slice(eqIdx + 1).trim();
    if (!isValidStateKey(key)) return false;
    return formatScalar(readState(state, key)) === expected;
  }
  if (trimmed.startsWith("!")) {
    const key = trimmed.slice(1).trim();
    if (!isValidStateKey(key)) return false;
    return !isTruthyScalar(readState(state, key));
  }
  if (!isValidStateKey(trimmed)) return false;
  return isTruthyScalar(readState(state, trimmed));
}

/**
 * What a tile's surface lays out: its children, or what a stack holds that stands
 * alone at this size, so what the tile has no room for goes part by part. A
 * stack's own `align` stays with each of them.
 */
export function tileParts(
  nodes: readonly ViewNode[],
  size: ViewSize,
  hasExplicitMedium = false
): readonly ViewNode[] {
  const sized = (node: ViewNode) => SIZE_WHEN_RE.test(node.when?.trim() ?? "");
  const standing = nodes.filter(
    (node) => !sized(node) || evaluateWhen(node.when, {}, size, hasExplicitMedium)
  );
  const only = standing[0];
  if (standing.length !== 1 || only?.type !== "stack") return nodes;
  if (only.when !== undefined && !sized(only)) return nodes;
  const { align } = only;
  if (!align || align === "stretch") {
    return tileParts(only.children, size, hasExplicitMedium);
  }
  return only.children.map((child) => ({
    type: "stack",
    align,
    ...(child.when === undefined ? {} : { when: child.when }),
    children: [child],
  }));
}

type Token =
  | { kind: "num"; value: number }
  | { kind: "ident"; value: string }
  | { kind: "op"; value: "+" | "-" | "*" | "/" | "(" | ")" | "," };

function tokenizeExpr(source: string): Token[] | null {
  if (source.length === 0 || source.length > VIEW_MAX_EXPR_LEN) return null;
  const tokens: Token[] = [];
  let i = 0;
  while (i < source.length) {
    const ch = source[i]!;
    if (ch === " " || ch === "\t" || ch === "\n" || ch === "\r") {
      i++;
      continue;
    }
    if (
      ch === "+" ||
      ch === "-" ||
      ch === "*" ||
      ch === "/" ||
      ch === "(" ||
      ch === ")" ||
      ch === ","
    ) {
      tokens.push({ kind: "op", value: ch });
      i++;
      continue;
    }
    if ((ch >= "0" && ch <= "9") || ch === ".") {
      const start = i;
      let dots = 0;
      while (i < source.length) {
        const c = source[i]!;
        if (c >= "0" && c <= "9") {
          i++;
        } else if (c === "." && dots === 0) {
          dots++;
          i++;
        } else {
          break;
        }
      }
      const raw = source.slice(start, i);
      const num = Number(raw);
      if (raw === "." || !Number.isFinite(num)) return null;
      tokens.push({ kind: "num", value: num });
      continue;
    }
    if ((ch >= "a" && ch <= "z") || (ch >= "A" && ch <= "Z") || ch === "_") {
      const start = i;
      while (i < source.length) {
        const c = source[i]!;
        if (
          (c >= "a" && c <= "z") ||
          (c >= "A" && c <= "Z") ||
          (c >= "0" && c <= "9") ||
          c === "_" ||
          c === "."
        ) {
          i++;
        } else {
          break;
        }
      }
      tokens.push({ kind: "ident", value: source.slice(start, i) });
      continue;
    }
    return null;
  }
  return tokens;
}

/**
 * Pure, bounded arithmetic expression evaluator over `state`.
 * Supports: `+`, `-`, `*`, `/`, unary `-`, `()`, `round(x[, d])`, `floor(x)`,
 * `ceil(x)`, `abs(x)`, `min(a, b)`, `max(a, b)`, and state variable lookups.
 * Division by zero and non-finite results safely return `0`.
 */
export function evaluateNumericExpr(expr: string, state: ViewState): number | null {
  const tokens = tokenizeExpr(expr.trim());
  if (!tokens || tokens.length === 0) return null;
  let pos = 0;
  let ops = 0;
  const tick = () => {
    if (++ops > VIEW_MAX_EXPR_OPS) throw new Error("expr_ops");
  };
  const peek = () => tokens[pos];
  const consume = () => tokens[pos++];

  const parseAdd = (depth: number): number => {
    if (depth > VIEW_MAX_EXPR_DEPTH) throw new Error("expr_depth");
    let left = parseMul(depth + 1);
    while (true) {
      const next = peek();
      if (next?.kind === "op" && (next.value === "+" || next.value === "-")) {
        consume();
        tick();
        const right = parseMul(depth + 1);
        left = next.value === "+" ? left + right : left - right;
        if (!Number.isFinite(left)) left = 0;
      } else {
        break;
      }
    }
    return left;
  };

  const parseMul = (depth: number): number => {
    if (depth > VIEW_MAX_EXPR_DEPTH) throw new Error("expr_depth");
    let left = parseUnary(depth + 1);
    while (true) {
      const next = peek();
      if (next?.kind === "op" && (next.value === "*" || next.value === "/")) {
        consume();
        tick();
        const right = parseUnary(depth + 1);
        if (next.value === "*") {
          left = left * right;
        } else {
          left = right === 0 ? 0 : left / right;
        }
        if (!Number.isFinite(left)) left = 0;
      } else {
        break;
      }
    }
    return left;
  };

  const parseUnary = (depth: number): number => {
    if (depth > VIEW_MAX_EXPR_DEPTH) throw new Error("expr_depth");
    const next = peek();
    if (next?.kind === "op" && next.value === "-") {
      consume();
      tick();
      const val = -parseUnary(depth + 1);
      return Number.isFinite(val) ? val : 0;
    }
    if (next?.kind === "op" && next.value === "+") {
      consume();
      tick();
      return parseUnary(depth + 1);
    }
    return parsePrimary(depth + 1);
  };

  const parsePrimary = (depth: number): number => {
    if (depth > VIEW_MAX_EXPR_DEPTH) throw new Error("expr_depth");
    const tok = consume();
    if (!tok) throw new Error("expr_eof");
    if (tok.kind === "num") return tok.value;
    if (tok.kind === "op" && tok.value === "(") {
      const val = parseAdd(depth + 1);
      const close = consume();
      if (!close || close.kind !== "op" || close.value !== ")") {
        throw new Error("expr_paren");
      }
      return val;
    }
    if (tok.kind === "ident") {
      const next = peek();
      if (next?.kind === "op" && next.value === "(") {
        consume();
        tick();
        const args: number[] = [];
        if (peek()?.kind !== "op" || (peek() as { value: string }).value !== ")") {
          while (true) {
            if (args.length >= 2) throw new Error("expr_args");
            args.push(parseAdd(depth + 1));
            const sep = peek();
            if (sep?.kind === "op" && sep.value === ",") {
              consume();
              continue;
            }
            break;
          }
        }
        const close = consume();
        if (!close || close.kind !== "op" || close.value !== ")") {
          throw new Error("expr_fn_paren");
        }
        return applyPureFn(tok.value, args);
      }
      return toNumeric(readState(state, tok.value));
    }
    throw new Error("expr_token");
  };

  try {
    const val = parseAdd(0);
    if (pos !== tokens.length) return null;
    return Number.isFinite(val) ? val : 0;
  } catch {
    return null;
  }
}

function applyPureFn(name: string, args: number[]): number {
  const a = args[0] ?? 0;
  const b = args[1] ?? 0;
  switch (name) {
    case "round": {
      if (args.length === 0) return throwFn();
      if (args.length === 1) return Math.round(a);
      const digits = Math.max(0, Math.min(6, Math.trunc(b)));
      const factor = 10 ** digits;
      return Math.round(a * factor) / factor;
    }
    case "floor":
      return args.length === 1 ? Math.floor(a) : throwFn();
    case "ceil":
      return args.length === 1 ? Math.ceil(a) : throwFn();
    case "abs":
      return args.length === 1 ? Math.abs(a) : throwFn();
    case "min":
      return args.length === 2 ? Math.min(a, b) : throwFn();
    case "max":
      return args.length === 2 ? Math.max(a, b) : throwFn();
    default:
      return throwFn();
  }
}

function throwFn(): never {
  throw new Error("expr_fn");
}

/**
 * Evaluates a single `{expr}` expression to a display string:
 * - If `expr` is a direct state key holding a string/boolean, returns its formatted scalar.
 * - Otherwise evaluates as a bounded arithmetic expression.
 * - Returns `null` if invalid (caller preserves literal text).
 */
export function evaluateTemplateExpr(expr: string, state: ViewState): string | null {
  const trimmed = expr.trim();
  if (trimmed.length === 0 || trimmed.length > VIEW_MAX_EXPR_LEN) return null;
  if (
    isValidStateKey(trimmed) &&
    Object.prototype.hasOwnProperty.call(state, trimmed)
  ) {
    return formatScalar(readState(state, trimmed));
  }
  const num = evaluateNumericExpr(trimmed, state);
  if (num !== null) return formatFiniteNumber(num);
  return null;
}

/**
 * Interpolates `{expr}` placeholders in a string template.
 * Supports `{{` and `}}` escapes for literal braces.
 */
export function interpolateTemplate(template: string, state: ViewState): string {
  if (!template.includes("{") && !template.includes("}")) return template;
  let out = "";
  let i = 0;
  while (i < template.length) {
    const ch = template[i]!;
    if (ch === "{" && template[i + 1] === "{") {
      out += "{";
      i += 2;
      continue;
    }
    if (ch === "}" && template[i + 1] === "}") {
      out += "}";
      i += 2;
      continue;
    }
    if (ch === "{") {
      const end = template.indexOf("}", i + 1);
      if (end > i + 1) {
        const inner = template.slice(i + 1, end);
        const evaluated = evaluateTemplateExpr(inner, state);
        if (evaluated !== null) {
          out += evaluated;
          i = end + 1;
          continue;
        }
      }
    }
    out += ch;
    i++;
  }
  return out;
}

/**
 * Resolves a numeric value (for `progress`) from either a number or an
 * expression string like `"{done}"` or `"done"`.
 */
export function resolveNumericValue(value: number | string, state: ViewState): number {
  if (typeof value === "number") return Number.isFinite(value) ? value : 0;
  const trimmed = value.trim();
  const unwrapped =
    trimmed.startsWith("{") && trimmed.endsWith("}")
      ? trimmed.slice(1, -1).trim()
      : trimmed;
  const evaluated = evaluateNumericExpr(unwrapped, state);
  return evaluated !== null && Number.isFinite(evaluated) ? evaluated : 0;
}

export type ActionOutcome = {
  nextState: ViewState;
  stateChanged: boolean;
  request?: string;
  openUrl?: string;
  expand?: true;
  refresh?: true;
};

/**
 * The state as text a person can read and an agent can parse: one `key: value`
 * line per key, as `{$state}` in a `request` puts it into the chat.
 */
export function describeState(state: ViewState): string {
  return Object.entries(state)
    .map(([key, value]) => `${key}: ${formatScalar(value)}`)
    .join("\n");
}

/**
 * Pure reducer for declarative button actions.
 */
export function applyViewAction(action: ViewAction, state: ViewState): ActionOutcome {
  if ("set" in action && action.set && typeof action.set === "object") {
    const next: ViewState = { ...state };
    let changed = false;
    for (const [k, v] of Object.entries(action.set)) {
      if (!isValidStateKey(k)) continue;
      if (
        v === null ||
        typeof v === "boolean" ||
        typeof v === "string" ||
        (typeof v === "number" && Number.isFinite(v))
      ) {
        if (readState(next, k) !== v) {
          next[k] = v;
          changed = true;
        }
      }
    }
    return { nextState: changed ? next : state, stateChanged: changed };
  }
  if ("toggle" in action && isValidStateKey(action.toggle)) {
    const prev = isTruthyScalar(readState(state, action.toggle));
    return {
      nextState: { ...state, [action.toggle]: !prev },
      stateChanged: true,
    };
  }
  if ("inc" in action && isValidStateKey(action.inc)) {
    const cur = toNumeric(readState(state, action.inc));
    const by =
      typeof action.by === "number" && Number.isFinite(action.by) ? action.by : 1;
    let nextVal = cur + by;
    if (typeof action.min === "number" && Number.isFinite(action.min)) {
      nextVal = Math.max(action.min, nextVal);
    }
    if (typeof action.max === "number" && Number.isFinite(action.max)) {
      nextVal = Math.min(action.max, nextVal);
    }
    if (!Number.isFinite(nextVal)) nextVal = cur;
    const cleaned = Number(nextVal.toPrecision(12));
    if (readState(state, action.inc) === cleaned) {
      return { nextState: state, stateChanged: false };
    }
    return {
      nextState: { ...state, [action.inc]: cleaned },
      stateChanged: true,
    };
  }
  if ("request" in action && typeof action.request === "string") {
    const text = action.request
      .split("{$state}")
      .map((part) => interpolateTemplate(part, state))
      .join(describeState(state))
      .trim()
      .slice(0, 4000);
    return text.length > 0
      ? { nextState: state, stateChanged: false, request: text }
      : { nextState: state, stateChanged: false };
  }
  if ("openUrl" in action && isSafeHttpsUrl(action.openUrl)) {
    return {
      nextState: state,
      stateChanged: false,
      openUrl: action.openUrl,
    };
  }
  if ("expand" in action && action.expand === true)
    return { nextState: state, stateChanged: false, expand: true };
  if ("refresh" in action && action.refresh === true)
    return { nextState: state, stateChanged: false, refresh: true };
  return { nextState: state, stateChanged: false };
}

export interface ActionDisplayCapabilities {
  readonly canExpand?: boolean;
  readonly canRefresh?: boolean;
}

/** Whether the action has anywhere to go: tiles expand; Home widgets refresh. */
export const showsAction = (
  action: ViewAction | undefined,
  size: ViewSize,
  capabilities?: ActionDisplayCapabilities
): boolean =>
  !action ||
  ((!("expand" in action) || (capabilities?.canExpand ?? isTileSize(size))) &&
    (!("refresh" in action) || (capabilities?.canRefresh ?? size !== "chat")));

/**
 * The most lines a text takes: what its author says, else what a tile has room
 * for. Undefined: all of them.
 */
export function textLines(
  lines: number | undefined,
  size: ViewSize
): number | undefined {
  if (typeof lines === "number" && lines >= 1) return Math.min(6, Math.trunc(lines));
  return isTileSize(size) ? (size === "large" ? 3 : 2) : undefined;
}

/**
 * `text` cut where a phrase of `emphasis` stands in it. At one place the longest
 * phrase wins, and every occurrence counts.
 */
export function emphasisRuns(
  text: string,
  emphasis: readonly string[] | undefined
): Array<{ text: string; strong: boolean }> {
  const phrases = (emphasis ?? [])
    .filter((phrase) => phrase.length > 0)
    .toSorted((a, b) => b.length - a.length);
  const runs: Array<{ text: string; strong: boolean }> = [];
  let plain = 0;
  let i = 0;
  while (i < text.length) {
    const hit = phrases.find((phrase) => text.startsWith(phrase, i));
    if (!hit) {
      i++;
      continue;
    }
    if (i > plain) runs.push({ text: text.slice(plain, i), strong: false });
    runs.push({ text: hit, strong: true });
    i += hit.length;
    plain = i;
  }
  if (plain < text.length) runs.push({ text: text.slice(plain), strong: false });
  return runs;
}

/** The next value of a stepper or `inc`: clamped, without floating-point dust. */
export function stepNumber(
  current: number,
  by: number,
  min?: number,
  max?: number
): number {
  let next = current + by;
  if (typeof min === "number" && Number.isFinite(min)) next = Math.max(min, next);
  if (typeof max === "number" && Number.isFinite(max)) next = Math.min(max, next);
  if (!Number.isFinite(next)) next = current;
  return Number(next.toPrecision(12));
}

export const VIEW_MAX_SVG_SHAPES = 64;
const SVG_PATH_RE = /^[MmLlHhVvCcSsQqTtAaZz0-9eE+\-.,\s]{1,2000}$/;
const SVG_POINTS_RE = /^[0-9eE+\-.,\s]{1,2000}$/;
const VIEW_BOX_RE =
  /^\s*(-?\d+(?:\.\d+)?)\s+(-?\d+(?:\.\d+)?)\s+(\d+(?:\.\d+)?)\s+(\d+(?:\.\d+)?)\s*$/;

/** The four numbers of an svg node's viewBox, or undefined when ui.create would refuse it. */
export function parseViewBox(
  value: unknown
): [number, number, number, number] | undefined {
  if (typeof value !== "string") return undefined;
  const m = VIEW_BOX_RE.exec(value);
  if (!m) return undefined;
  const box = [Number(m[1]), Number(m[2]), Number(m[3]), Number(m[4])] as const;
  return box[2] > 0 && box[3] > 0 && box[2] <= 4096 && box[3] <= 4096
    ? [...box]
    : undefined;
}

/** Whether an svg shape holds only geometry and the paint ui.create accepts: no colour, URL or style. */
export function isSafeSvgShape(shape: unknown): shape is ViewSvgShape {
  if (!shape || typeof shape !== "object") return false;
  const s = shape as Record<string, unknown>;
  const nums = (...keys: string[]) =>
    keys.every((k) => typeof s[k] === "number" && Number.isFinite(s[k]));
  switch (s.type) {
    case "path":
      return typeof s.d === "string" && SVG_PATH_RE.test(s.d);
    case "circle":
      return nums("cx", "cy", "r");
    case "line":
      return nums("x1", "y1", "x2", "y2");
    case "rect":
      return nums("x", "y", "width", "height");
    case "polyline":
    case "polygon":
      return typeof s.points === "string" && SVG_POINTS_RE.test(s.points);
    case "text":
      return nums("x", "y") && typeof s.text === "string" && s.text.length <= 200;
    default:
      return false;
  }
}

export * from "./cir";
export * from "./cirVm";
export * from "./v5ToCir";
