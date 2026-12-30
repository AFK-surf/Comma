/**
 * CIR v1 (Compact Instruction Representation v1) wire protocol contract,
 * static validator, and safe paint/URL/key guards.
 *
 * Byte-level parity with:
 * - TypeScript VM (`cirVm.ts`)
 * - Pion VM (`clients/pion/packages/comma_app/src/cir_vm.pion`)
 * - Elixir compiler (PR 2)
 */

import { isSafeHttpsUrl, parseViewBox, type ViewSize } from "./viewTree";

export const CIR_FORMAT = "cir/1" as const;
export const CIR_VERSION = 6 as const;
export const CIR_MAX_FUEL = 4096;
export const CIR_MAX_NODES = 500;
export const CIR_MAX_DEPTH = 20;
export const CIR_MAX_LIST_ITEMS = 256;
export const CIR_MAX_SVG_SHAPES = 64;
export const CIR_MAX_STATE_KEYS = 128;
export const CIR_MAX_STATE_BYTES = 32_768;
export const CIR_MAX_CONSTS_DATA_BYTES = 131_072;
export const CIR_MAX_RENDERED_NODES = 2048;
export const CIR_MAX_EXPRS = 1024;
export const CIR_MAX_EXPR_DEPTH = 24;
export const CIR_MAX_HANDLERS = 256;
export const CIR_MAX_HANDLER_OPS = 32;
export const CIR_MAX_CONSTS = 1024;
export const CIR_MAX_CONCAT_CHARS = 16_384;

export type CirClock = "none" | "1m" | "1s";
export type CirSlotType = "string" | "number" | "boolean" | "array" | "object" | "any";

export type CirValue =
  | null
  | boolean
  | number
  | string
  | CirValue[]
  | { [key: string]: CirValue };

export type CirState = Record<string, CirValue>;

export type CirStateSlot = {
  type: CirSlotType;
  init?: CirValue;
  persist?: boolean;
};

/**
 * An expression in `payload.exprs` or inline as an operand:
 * - `["op", ...args]` instruction array
 * - primitive literal (`null | boolean | number | string`)
 */
export type CirExpr = [string, ...unknown[]] | null | boolean | number | string;

/** Reference to an expression in `payload.exprs` by index, or an inline expression. */
export type CirExprRef = number | CirExpr;

export type CirHandlerOp =
  | ["set", string, CirExprRef]
  | ["toggle", string]
  | ["inc", string, CirExprRef, CirExprRef?, CirExprRef?]
  | ["copy", CirExprRef]
  | ["request", CirExprRef]
  | ["openUrl", CirExprRef]
  | ["expand"]
  | ["refresh"];

export type CirHandler = CirHandlerOp[];

export type CirEach = {
  listExpr: CirExprRef;
  templateNode: number;
};

export type CirSvgFillRule = "nonzero" | "evenodd";
export type CirSvgLinecap = "butt" | "round" | "square";
export type CirSvgLinejoin = "miter" | "round" | "bevel";

export type CirSvgStyle = {
  fill?: string;
  stroke?: string;
  darkFill?: string;
  darkStroke?: string;
  fillRule?: CirSvgFillRule;
  strokeWidth?: number;
  strokeLinecap?: CirSvgLinecap;
  strokeLinejoin?: CirSvgLinejoin;
  strokeDasharray?: string;
  opacity?: number;
  /** Legacy v5 compatibility tone when converted via v5ToCir */
  tone?: string;
};

export type CirSvgShape = CirSvgStyle &
  (
    | { type: "G"; transform?: string; children: CirSvgShape[] }
    | { type: "Path"; d: string }
    | { type: "Circle"; cx: number; cy: number; r: number }
    | {
        type: "Rect";
        x: number;
        y: number;
        width: number;
        height: number;
        rx?: number;
        ry?: number;
      }
    | { type: "Line"; x1: number; y1: number; x2: number; y2: number }
    | { type: "Polyline"; points: string }
    | { type: "Polygon"; points: string }
    | {
        type: "Text";
        x: number;
        y: number;
        text: string;
        anchor?: "start" | "middle" | "end";
        size?: number;
      }
  );

export type CirNodeKind =
  | "Surface"
  | "Inset"
  | "Stack"
  | "Row"
  | "Grid"
  | "Divider"
  | "Match"
  | "Text"
  | "Metric"
  | "Badge"
  | "Progress"
  | "Gauge"
  | "Kv"
  | "Table"
  | "List"
  | "Item"
  | "Chart"
  | "RangeBar"
  | "Clock"
  | "Svg"
  | "Media"
  | "LinkCard"
  | "Diff"
  | "Tabs"
  | "Tab"
  | "Collapse"
  | "Slider"
  | "Stepper"
  | "Segmented"
  | "Toggle"
  | "Input"
  | "Button";

export type CirNode = {
  type: CirNodeKind;
  when?: CirExprRef;
  children?: number[];
  each?: CirEach;
  /** Component-specific static or expression-bound props. */
  props?: Record<string, unknown>;
  /** Handler index in `payload.handlers` for primary interaction (press/change). */
  onPress?: number;
  onChange?: number;
  /** Match cases by `$size`: `small | medium | large | expanded | chat` (legacy `regular` aliases `small`). */
  cases?: Partial<Record<ViewSize | "regular" | "default", number | number[]>>;
};

export type CirPayload = {
  version: typeof CIR_VERSION;
  format: typeof CIR_FORMAT;
  summary: string;
  title?: string;
  icon?: string;
  source?: string;
  observedAt?: string;
  streaming?: boolean;
  clock?: CirClock;
  consts: CirValue[];
  data: Record<string, CirValue>;
  state: Record<string, CirStateSlot>;
  exprs: CirExpr[];
  handlers: CirHandler[];
  nodes: CirNode[];
  root: number;
  previous_ui_ref?: string;
};

const FORBIDDEN_KEYS = new Set(["__proto__", "constructor", "prototype"]);
const STATE_KEY_RE = /^[a-zA-Z_][a-zA-Z0-9_.]{0,63}$/;
const HEX_COLOR_RE = /^#(?:[0-9a-fA-F]{6}|[0-9a-fA-F]{8})$/;
const SEMANTIC_PAINTS = new Set([
  "none",
  "neutral",
  "muted",
  "brand",
  "info",
  "success",
  "warning",
  "error",
  "fg",
  "fg-primary",
  "fg-secondary",
  "fg-muted",
  "fg-tertiary",
  "bg",
  "bg-primary",
  "bg-secondary",
  "accent",
]);
const SVG_PATH_RE = /^[MmLlHhVvCcSsQqTtAaZz0-9eE+\-.,\s]{1,4000}$/;
const SVG_POINTS_RE = /^[0-9eE+\-.,\s]{1,4000}$/;
const SVG_DASHARRAY_RE = /^[0-9.,\s]{1,64}$/;
const SVG_TRANSFORM_RE =
  /^(?:\s*(?:translate|scale|rotate)\(\s*-?\d+(?:\.\d+)?(?:\s*[,\s]\s*-?\d+(?:\.\d+)?){0,2}\s*\)\s*){1,4}$/;
const SAFE_MEDIA_PATH_RE =
  /^\/(?:v1\/comma\/cas\/ui|cas|blobs|media)\/[a-zA-Z0-9._\-/]{1,512}$/;

const VALID_NODE_KINDS = new Set<string>([
  "Surface",
  "Inset",
  "Stack",
  "Row",
  "Grid",
  "Divider",
  "Match",
  "Text",
  "Metric",
  "Badge",
  "Progress",
  "Gauge",
  "Kv",
  "Table",
  "List",
  "Item",
  "Chart",
  "RangeBar",
  "Clock",
  "Svg",
  "Media",
  "LinkCard",
  "Diff",
  "Tabs",
  "Tab",
  "Collapse",
  "Slider",
  "Stepper",
  "Segmented",
  "Toggle",
  "Input",
  "Button",
]);

export function isForbiddenKey(key: string): boolean {
  return FORBIDDEN_KEYS.has(key);
}

export function isValidCirStateKey(key: unknown): key is string {
  return typeof key === "string" && !FORBIDDEN_KEYS.has(key) && STATE_KEY_RE.test(key);
}

export function isSafeCirPaint(paint: unknown): paint is string {
  if (typeof paint !== "string" || paint.length === 0 || paint.length > 32) {
    return false;
  }
  const lower = paint.toLowerCase();
  if (
    lower.includes("url(") ||
    lower.includes("script") ||
    lower.includes("expression")
  ) {
    return false;
  }
  return SEMANTIC_PAINTS.has(paint) || HEX_COLOR_RE.test(paint);
}

export function isSafeCirMediaSrc(src: unknown): src is string {
  if (typeof src !== "string" || src.length === 0 || src.length > 2048) {
    return false;
  }
  if (src.startsWith("https://")) {
    return isSafeHttpsUrl(src);
  }
  // Relative local media paths and cas: refs must never contain traversal or percent-encoding.
  if (src.includes("..") || src.includes("%") || src.includes("\\")) return false;
  if (SAFE_MEDIA_PATH_RE.test(src)) return true;
  if (src.startsWith("cas:")) {
    return /^cas:[a-zA-Z0-9._\-/]{4,256}$/.test(src);
  }
  return false;
}

export function isCirStateWithinBudget(state: CirState): boolean {
  try {
    return (
      new TextEncoder().encode(JSON.stringify(state)).length <= CIR_MAX_STATE_BYTES
    );
  } catch {
    return false;
  }
}

export function isSafeCirSvgShape(
  shape: unknown,
  budget: { count: number } = { count: 0 },
  depth = 0
): shape is CirSvgShape {
  if (depth > 6 || !shape || typeof shape !== "object" || Array.isArray(shape)) {
    return false;
  }
  if (++budget.count > CIR_MAX_SVG_SHAPES) return false;
  const s = shape as Record<string, unknown>;
  if (typeof s.type !== "string") return false;
  // Explicitly forbid dangerous SVG tags
  const lowerType = s.type.toLowerCase();
  if (
    lowerType === "foreignobject" ||
    lowerType === "script" ||
    lowerType === "image" ||
    lowerType === "use"
  ) {
    return false;
  }
  // Validate paint attributes
  for (const k of ["fill", "stroke", "darkFill", "darkStroke"]) {
    if (s[k] !== undefined && !isSafeCirPaint(s[k])) return false;
  }
  if (
    s.fillRule !== undefined &&
    s.fillRule !== "nonzero" &&
    s.fillRule !== "evenodd"
  ) {
    return false;
  }
  if (
    s.strokeWidth !== undefined &&
    (typeof s.strokeWidth !== "number" ||
      !Number.isFinite(s.strokeWidth) ||
      s.strokeWidth < 0 ||
      s.strokeWidth > 64)
  ) {
    return false;
  }
  if (
    s.strokeLinecap !== undefined &&
    s.strokeLinecap !== "butt" &&
    s.strokeLinecap !== "round" &&
    s.strokeLinecap !== "square"
  ) {
    return false;
  }
  if (
    s.strokeLinejoin !== undefined &&
    s.strokeLinejoin !== "miter" &&
    s.strokeLinejoin !== "round" &&
    s.strokeLinejoin !== "bevel"
  ) {
    return false;
  }
  if (
    s.strokeDasharray !== undefined &&
    (typeof s.strokeDasharray !== "string" || !SVG_DASHARRAY_RE.test(s.strokeDasharray))
  ) {
    return false;
  }
  if (
    s.opacity !== undefined &&
    (typeof s.opacity !== "number" ||
      !Number.isFinite(s.opacity) ||
      s.opacity < 0 ||
      s.opacity > 1)
  ) {
    return false;
  }
  const nums = (...keys: string[]) =>
    keys.every((k) => typeof s[k] === "number" && Number.isFinite(s[k]));

  switch (s.type) {
    case "G": {
      if (
        s.transform !== undefined &&
        (typeof s.transform !== "string" || !SVG_TRANSFORM_RE.test(s.transform))
      ) {
        return false;
      }
      if (!Array.isArray(s.children)) return false;
      return s.children.every((child) => isSafeCirSvgShape(child, budget, depth + 1));
    }
    case "Path":
      return typeof s.d === "string" && SVG_PATH_RE.test(s.d);
    case "Circle":
      return nums("cx", "cy", "r") && (s.r as number) >= 0;
    case "Rect":
      return (
        nums("x", "y", "width", "height") &&
        (s.width as number) >= 0 &&
        (s.height as number) >= 0 &&
        (s.rx === undefined || (typeof s.rx === "number" && Number.isFinite(s.rx))) &&
        (s.ry === undefined || (typeof s.ry === "number" && Number.isFinite(s.ry)))
      );
    case "Line":
      return nums("x1", "y1", "x2", "y2");
    case "Polyline":
    case "Polygon":
      return typeof s.points === "string" && SVG_POINTS_RE.test(s.points);
    case "Text":
      return nums("x", "y") && typeof s.text === "string" && s.text.length <= 200;
    default:
      return false;
  }
}

export function isCirPayload(payload: unknown): payload is CirPayload {
  if (!payload || typeof payload !== "object" || Array.isArray(payload)) {
    return false;
  }
  const obj = payload as Record<string, unknown>;
  return (
    obj.format === CIR_FORMAT &&
    obj.version === CIR_VERSION &&
    Array.isArray(obj.nodes) &&
    typeof obj.root === "number"
  );
}

export type CirValidationResult =
  | { ok: true; nodeCount: number }
  | { ok: false; reason: string };

/**
 * Static validator for a CIR v1 payload:
 * - Enforces version/format, table bounds, acyclic expr references,
 *   acyclic node tree with depth <= 20 and nodes <= 500,
 *   safe state keys, and safe SVG shapes.
 */
export function validateCirPayload(payload: unknown): CirValidationResult {
  if (!isCirPayload(payload)) {
    return { ok: false, reason: "Invalid CIR v1 payload header" };
  }
  if (typeof payload.summary !== "string") {
    return { ok: false, reason: "CIR payload missing summary" };
  }
  if (
    payload.clock !== undefined &&
    payload.clock !== "none" &&
    payload.clock !== "1m" &&
    payload.clock !== "1s"
  ) {
    return { ok: false, reason: "Invalid CIR clock mode" };
  }
  if (!Array.isArray(payload.consts) || payload.consts.length > CIR_MAX_CONSTS) {
    return { ok: false, reason: "CIR consts table invalid or exceeds budget" };
  }
  if (!Array.isArray(payload.exprs) || payload.exprs.length > CIR_MAX_EXPRS) {
    return { ok: false, reason: "CIR exprs table invalid or exceeds budget" };
  }
  if (!Array.isArray(payload.handlers) || payload.handlers.length > CIR_MAX_HANDLERS) {
    return { ok: false, reason: "CIR handlers table invalid or exceeds budget" };
  }
  if (payload.nodes.length === 0 || payload.nodes.length > CIR_MAX_NODES) {
    return { ok: false, reason: "CIR nodes table empty or exceeds budget" };
  }
  if (
    !Number.isInteger(payload.root) ||
    payload.root < 0 ||
    payload.root >= payload.nodes.length
  ) {
    return { ok: false, reason: "CIR root index out of bounds" };
  }
  if (
    !payload.data ||
    typeof payload.data !== "object" ||
    Array.isArray(payload.data)
  ) {
    return { ok: false, reason: "CIR data must be an object" };
  }
  if (
    !payload.state ||
    typeof payload.state !== "object" ||
    Array.isArray(payload.state)
  ) {
    return { ok: false, reason: "CIR state must be an object" };
  }
  const stateEntries = Object.entries(payload.state);
  if (stateEntries.length > CIR_MAX_STATE_KEYS) {
    return { ok: false, reason: "CIR state exceeds key budget" };
  }
  for (const [k] of stateEntries) {
    if (!isValidCirStateKey(k)) {
      return { ok: false, reason: `Invalid CIR state key: ${k}` };
    }
  }
  try {
    if (
      new TextEncoder().encode(JSON.stringify(payload.state)).length >
      CIR_MAX_STATE_BYTES
    ) {
      return { ok: false, reason: "CIR state exceeds 32 KiB byte budget" };
    }
    const cdBytes =
      new TextEncoder().encode(JSON.stringify(payload.consts)).length +
      new TextEncoder().encode(JSON.stringify(payload.data)).length;
    if (cdBytes > CIR_MAX_CONSTS_DATA_BYTES) {
      return { ok: false, reason: "CIR consts/data exceeds byte budget" };
    }
  } catch {
    return { ok: false, reason: "CIR state/data not serializable" };
  }

  // Validate exprs are strictly acyclic (any `["ref", id]` must have id < currentIdx)
  const checkExprAcyclic = (
    expr: unknown,
    currentIdx: number,
    depth: number
  ): string | null => {
    if (depth > CIR_MAX_EXPR_DEPTH) return "CIR expression exceeds depth budget";
    if (!Array.isArray(expr)) return null;
    if (expr.length === 0 || typeof expr[0] !== "string") {
      return "CIR expression op must be a string";
    }
    const op = expr[0];
    if (op === "ref") {
      const target = expr[1];
      if (
        typeof target !== "number" ||
        !Number.isInteger(target) ||
        target < 0 ||
        target >= payload.exprs.length
      ) {
        return "CIR ref index out of bounds";
      }
      if (currentIdx >= 0 && target >= currentIdx) {
        return "CIR cyclic or forward expression reference";
      }
      return null;
    }
    if (op === "state" || op === "hasState" || op === "data") {
      for (let i = 1; i < expr.length; i++) {
        if (typeof expr[i] === "string" && isForbiddenKey(expr[i] as string)) {
          return "CIR forbidden key access";
        }
      }
    }
    // Check sub-expressions
    for (let i = 1; i < expr.length; i++) {
      const arg = expr[i];
      if (Array.isArray(arg)) {
        const err = checkExprAcyclic(arg, currentIdx, depth + 1);
        if (err) return err;
      } else if (
        (op === "filter" || op === "map" || op === "sortBy") &&
        i === 2 &&
        typeof arg === "number"
      ) {
        if (
          !Number.isInteger(arg) ||
          arg < 0 ||
          arg >= payload.exprs.length ||
          (currentIdx >= 0 && arg >= currentIdx)
        ) {
          return "CIR collection callback expr ref invalid or cyclic";
        }
      }
    }
    return null;
  };

  for (let i = 0; i < payload.exprs.length; i++) {
    const err = checkExprAcyclic(payload.exprs[i], i, 0);
    if (err) return { ok: false, reason: err };
  }

  // Validate handlers (including inline expressions)
  for (const h of payload.handlers) {
    if (!Array.isArray(h) || h.length > CIR_MAX_HANDLER_OPS) {
      return { ok: false, reason: "CIR handler invalid or exceeds op budget" };
    }
    for (const op of h) {
      if (!Array.isArray(op) || typeof op[0] !== "string") {
        return { ok: false, reason: "CIR handler op invalid" };
      }
      if (
        (op[0] === "set" || op[0] === "toggle" || op[0] === "inc") &&
        !isValidCirStateKey(op[1])
      ) {
        return { ok: false, reason: "CIR handler targets invalid state key" };
      }
      const exprStart = op[0] === "set" || op[0] === "inc" ? 2 : 1;
      for (let ai = exprStart; ai < op.length; ai++) {
        const arg = op[ai];
        if (typeof arg === "number") {
          if (!Number.isInteger(arg) || arg < 0 || arg >= payload.exprs.length) {
            return { ok: false, reason: "CIR handler expr ref out of bounds" };
          }
        } else if (Array.isArray(arg)) {
          const err = checkExprAcyclic(arg, -1, 0);
          if (err) return { ok: false, reason: err };
        }
      }
    }
  }

  const checkExprRef = (ref: unknown): string | null => {
    if (typeof ref === "number") {
      if (!Number.isInteger(ref) || ref < 0 || ref >= payload.exprs.length) {
        return "CIR expr ref out of bounds";
      }
      return null;
    }
    if (Array.isArray(ref)) return checkExprAcyclic(ref, -1, 0);
    return null;
  };

  const checkPropExprs = (val: unknown, depth: number): string | null => {
    if (depth > 8) {
      return "CIR prop nesting exceeds depth budget";
    }
    if (val === null || val === undefined || typeof val !== "object") {
      return null;
    }
    if (Array.isArray(val)) {
      for (const el of val) {
        const err = checkPropExprs(el, depth + 1);
        if (err) return err;
      }
      return null;
    }
    const obj = val as Record<string, unknown>;
    if ("$expr" in obj) {
      return checkExprRef(obj.$expr);
    }
    for (const v of Object.values(obj)) {
      const err = checkPropExprs(v, depth + 1);
      if (err) return err;
    }
    return null;
  };

  // Validate node graph is acyclic, within depth & node budgets, no nested `each`,
  // safe SVG shapes, safe Media.src (no dynamic `$expr`), valid `bind`, and valid expr refs
  let visitedCount = 0;
  const inStack = new Set<number>();
  const walkNode = (idx: number, depth: number, inEach: boolean): string | null => {
    if (depth > CIR_MAX_DEPTH) return "CIR tree exceeds depth budget";
    if (!Number.isInteger(idx) || idx < 0 || idx >= payload.nodes.length) {
      return "CIR node index out of bounds";
    }
    if (inStack.has(idx)) return "CIR node graph contains a cycle";
    if (++visitedCount > CIR_MAX_NODES) return "CIR tree exceeds node budget";
    const node = payload.nodes[idx];
    if (!node || typeof node !== "object" || !VALID_NODE_KINDS.has(node.type)) {
      return "CIR invalid node type";
    }
    if (node.when !== undefined) {
      const err = checkExprRef(node.when);
      if (err) return err;
    }
    const p = node.props ?? {};
    if (p.bind !== undefined && !isValidCirStateKey(p.bind)) {
      return "CIR node bind targets invalid state key";
    }
    const propErr = checkPropExprs(p, 0);
    if (propErr) return propErr;
    if (node.type === "Media" && p.src !== undefined) {
      if (typeof p.src !== "string" || !isSafeCirMediaSrc(p.src)) {
        return "CIR Media.src must be a static safe media URL or cas: ref";
      }
    }
    if (Array.isArray(p.people)) {
      for (const person of p.people) {
        if (
          person &&
          typeof person === "object" &&
          !Array.isArray(person) &&
          (person as Record<string, unknown>).src !== undefined
        ) {
          const src = (person as Record<string, unknown>).src;
          if (typeof src !== "string" || !isSafeCirMediaSrc(src)) {
            return "CIR people[].src must be a static safe media URL or cas: ref";
          }
        }
      }
    }
    if (node.type === "LinkCard") {
      if (
        p.favicon !== undefined &&
        (typeof p.favicon !== "string" || !isSafeHttpsUrl(p.favicon))
      ) {
        return "CIR LinkCard.favicon must be a static safe https URL";
      }
      if (
        p.ogImage !== undefined &&
        (typeof p.ogImage !== "string" || !isSafeHttpsUrl(p.ogImage))
      ) {
        return "CIR LinkCard.ogImage must be a static safe https URL";
      }
    }
    if (
      node.type === "Diff" &&
      (p.beforeNode !== undefined ||
        p.afterNode !== undefined ||
        (node as Record<string, unknown>).beforeNode !== undefined ||
        (node as Record<string, unknown>).afterNode !== undefined)
    ) {
      return "CIR Diff must use children [before, after] instead of beforeNode/afterNode";
    }
    if (node.type === "Svg") {
      if (p.viewBox !== undefined && !parseViewBox(p.viewBox)) {
        return "CIR Svg invalid viewBox";
      }
      if (Array.isArray(p.shapes)) {
        const svgBudget = { count: 0 };
        for (const sh of p.shapes) {
          if (!isSafeCirSvgShape(sh, svgBudget, 0)) {
            return "CIR Svg contains unsafe shape or exceeds 64 shapes";
          }
        }
      }
    }
    inStack.add(idx);
    if (Array.isArray(node.children)) {
      for (const childIdx of node.children) {
        const err = walkNode(childIdx, depth + 1, inEach);
        if (err) return err;
      }
    }
    if (node.each && typeof node.each === "object") {
      if (inEach) return "CIR nested each is forbidden";
      const listErr = checkExprRef(node.each.listExpr);
      if (listErr) return listErr;
      const err = walkNode(node.each.templateNode, depth + 1, true);
      if (err) return err;
    }
    if (node.cases && typeof node.cases === "object") {
      for (const target of Object.values(node.cases)) {
        if (typeof target === "number") {
          const err = walkNode(target, depth + 1, inEach);
          if (err) return err;
        } else if (Array.isArray(target)) {
          for (const t of target) {
            const err = walkNode(t, depth + 1, inEach);
            if (err) return err;
          }
        }
      }
    }
    inStack.delete(idx);
    return null;
  };

  const treeErr = walkNode(payload.root, 0, false);
  if (treeErr) return { ok: false, reason: treeErr };
  return { ok: true, nodeCount: visitedCount };
}
