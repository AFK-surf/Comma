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

export type ViewTone = "neutral" | "brand" | "success" | "warning" | "error";
export type ViewGap = "xs" | "sm" | "md" | "lg";
export type ViewAlign = "start" | "center" | "end" | "stretch";
export type ViewJustify = "start" | "between" | "end";
export type ViewTextRole = "title" | "heading" | "body" | "caption" | "mono";
export type ViewStateScalar = string | number | boolean | null;
export type ViewState = Record<string, ViewStateScalar>;

export type ViewAction =
  | { set: Record<string, ViewStateScalar> }
  | { toggle: string }
  | { inc: string; by?: number; min?: number; max?: number }
  | { request: string }
  | { openUrl: string };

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

export type ViewTabItem = {
  id: string;
  label: string;
  badge?: string;
  body: ViewNode[];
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
      tone?: ViewTone;
      source?: string;
      observedAt?: string;
      children: ViewNode[];
    })
  | (BaseNode & { type: "divider" })
  | (BaseNode & {
      type: "text";
      text: string;
      role?: ViewTextRole;
      tone?: ViewTone;
      muted?: boolean;
      bold?: boolean;
    })
  | (BaseNode & {
      type: "metric";
      label: string;
      value: string | number;
      unit?: string;
      delta?: ViewDelta;
      caption?: string;
    })
  | (BaseNode & {
      type: "badge";
      label: string;
      tone?: ViewTone;
    })
  | (BaseNode & {
      type: "progress";
      label?: string;
      value: number | string;
      max?: number;
      valueText?: string;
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
      chart: "bar" | "line";
      title?: string;
      unit?: string;
      labels: string[];
      values?: number[];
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

export function formatScalar(value: ViewStateScalar | undefined): string {
  if (typeof value === "boolean") return value ? "true" : "false";
  if (typeof value === "number") return formatFiniteNumber(value);
  return typeof value === "string" ? value : "";
}

export function formatFiniteNumber(n: number): string {
  if (!Number.isFinite(n)) return "0";
  // Strip IEEE-754 floating-point dust (e.g., 0.1 + 0.2 -> 0.3, -0 -> 0).
  const cleaned = Number(n.toPrecision(12));
  return Object.is(cleaned, -0) ? "0" : String(cleaned);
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

/**
 * Evaluates a `when` condition string against state:
 * - `"key"` (truthy)
 * - `"!key"` (falsy)
 * - `"key=value"` (stringified equality)
 * - `"key!=value"` (stringified inequality)
 */
export function evaluateWhen(when: string | undefined, state: ViewState): boolean {
  if (when === undefined) return true;
  const trimmed = when.trim();
  if (trimmed.length === 0 || trimmed.length > 80) return true;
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
};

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
    const text = interpolateTemplate(action.request, state).trim().slice(0, 4000);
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
  return { nextState: state, stateChanged: false };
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

const sig12 = (n: number) => (n === 0 ? 0 : Number(n.toPrecision(12)));

/**
 * A chart's value range `[base, top]`: from zero, or, for values that sit close
 * together far above it (the least over 65% of the most), from a floor 40% of
 * their spread under the least, so a run of 12.0 to 12.8 rises and falls
 * instead of standing as equal blocks. Pion: `duv_chart_domain`.
 */
export function chartDomain(values: readonly number[]): [number, number] {
  const finite = values.filter((v) => Number.isFinite(v));
  if (finite.length === 0) return [0, 1];
  const lo = Math.min(...finite);
  const hi = Math.max(...finite);
  let base = lo < 0 ? lo : 0;
  if (lo > 0 && hi > lo && lo / hi > 0.65) base = lo - (hi - lo) * 0.4;
  const top = hi > base ? hi : base + 1;
  return [sig12(base), sig12(top)];
}

/** A round step near `raw`: 1, 2, 2.5 or 5 times a power of ten. */
export function niceStep(raw: number): number {
  if (!Number.isFinite(raw) || raw <= 0) return 1;
  const p = 10 ** Math.floor(Math.log10(raw));
  const f = raw / p;
  const n = f <= 1 ? 1 : f <= 2 ? 2 : f <= 2.5 ? 2.5 : f <= 5 ? 5 : 10;
  return n * p;
}

/** A chart's grid values in `[base, top]`: round steps above the base, about three. */
export function chartTicks(base: number, top: number): number[] {
  const step = niceStep((top - base) / 3);
  const out: number[] = [];
  for (let k = Math.ceil(base / step), i = 0; i < 12; k++, i++) {
    const v = sig12(k * step);
    if (v > top + step * 0.001) break;
    if (v > base + step * 0.001 || (base === 0 && v === 0)) out.push(v);
  }
  return out;
}

const pathNumber = (v: number) => String(Math.round(v * 100) / 100);

/**
 * A smooth SVG path through `points` (x rising) that never overshoots them,
 * as d3's `curveMonotoneX` draws. Pion: `duv_monotone_path`.
 */
export function monotonePath(points: ReadonlyArray<readonly [number, number]>): string {
  const n = points.length;
  const f = pathNumber;
  if (n === 0) return "";
  const [x0, y0] = points[0]!;
  let d = `M${f(x0)} ${f(y0)}`;
  if (n === 1) return d;
  if (n === 2) return `${d} L${f(points[1]![0])} ${f(points[1]![1])}`;
  const slope: number[] = [];
  for (let i = 0; i < n - 1; i++) {
    const dx = points[i + 1]![0] - points[i]![0];
    slope.push(dx === 0 ? 0 : (points[i + 1]![1] - points[i]![1]) / dx);
  }
  const m: number[] = [slope[0]!];
  for (let i = 1; i < n - 1; i++)
    m.push(slope[i - 1]! * slope[i]! <= 0 ? 0 : (slope[i - 1]! + slope[i]!) / 2);
  m.push(slope[n - 2]!);
  for (let i = 0; i < n - 1; i++) {
    if (slope[i] === 0) {
      m[i] = 0;
      m[i + 1] = 0;
    } else {
      const a = m[i]! / slope[i]!;
      const b = m[i + 1]! / slope[i]!;
      const s = a * a + b * b;
      if (s > 9) {
        const t = 3 / Math.sqrt(s);
        m[i] = t * a * slope[i]!;
        m[i + 1] = t * b * slope[i]!;
      }
    }
  }
  for (let i = 0; i < n - 1; i++) {
    const [xa, ya] = points[i]!;
    const [xb, yb] = points[i + 1]!;
    const h = (xb - xa) / 3;
    d += ` C${f(xa + h)} ${f(ya + m[i]! * h)} ${f(xb - h)} ${f(yb - m[i + 1]! * h)} ${f(xb)} ${f(yb)}`;
  }
  return d;
}
