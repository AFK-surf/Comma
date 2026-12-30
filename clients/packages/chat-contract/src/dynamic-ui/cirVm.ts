/**
 * Step-bounded pure reactive CIR-VM (Compact Instruction Representation v1).
 *
 * Security & determinism invariants:
 * - MAX_FUEL = 4096 per evaluation; fuel exhaustion returns null safely, never throws.
 * - Zero global object access, zero prototype chain traversal, `__proto__`/`constructor`/`prototype` blocked.
 * - Bounded collection operators (<= 256 items).
 * - Strict finite-number arithmetic (div/mod by 0 -> 0, NaN/Inf -> 0).
 * - Zero external dependencies; byte-level parity with Pion `cir_vm.pion`.
 */

import {
  CIR_MAX_CONCAT_CHARS,
  CIR_MAX_EXPR_DEPTH,
  CIR_MAX_FUEL,
  CIR_MAX_LIST_ITEMS,
  CIR_MAX_STATE_KEYS,
  isCirStateWithinBudget,
  isForbiddenKey,
  isValidCirStateKey,
  type CirExprRef,
  type CirPayload,
  type CirState,
  type CirValue,
} from "./cir";
import {
  formatFiniteNumber,
  isSafeHttpsUrl,
  viewSizeMatches,
  type ViewSize,
} from "./viewTree";

export type CirEnv = {
  size: ViewSize;
  /** Quantized wall-clock epoch ms (injected from `@comma/ui/clock`, never Date.now()). */
  now: number;
  state: CirState;
  item?: CirValue;
  index?: number;
  eventValue?: CirValue;
  /**
   * When rendering a legacy payload with no explicit `medium` branch at `size === "medium"`,
   * treat `small`/`regular` size comparisons as matching `medium`.
   */
  legacyMediumAsSmall?: boolean;
};

const CIR_TREE_MAX_DEPTH = 20;
const CIR_REF_DEREF_LIMIT = 8;

/**
 * Bounded dereference of explicit `["ref", id]` chains (up to `CIR_REF_DEREF_LIMIT` hops).
 * Shared by `cirHasExplicitMedium` and `eq`/`neq` size evaluation so detection and evaluation
 * obey identical semantics. Never treats bare numeric literals as `exprs[id]`.
 */
function derefCirExpr(exprs: readonly unknown[], arg: unknown): unknown {
  let cur: unknown = arg;
  for (let hops = 0; hops < CIR_REF_DEREF_LIMIT; hops++) {
    if (!Array.isArray(cur) || cur.length < 2 || cur[0] !== "ref") break;
    const id = cur[1];
    if (
      typeof id === "number" &&
      Number.isInteger(id) &&
      id >= 0 &&
      id < exprs.length
    ) {
      cur = exprs[id];
      continue;
    }
    break;
  }
  return cur;
}

function derefCirSizeEnv(exprs: readonly unknown[], arg: unknown): boolean {
  return isCirSizeEnv(derefCirExpr(exprs, arg));
}

function derefCirConstString(
  exprs: readonly unknown[],
  consts: readonly CirValue[],
  arg: unknown
): string | undefined {
  const cur = derefCirExpr(exprs, arg);
  if (typeof cur === "string") return cur;
  if (Array.isArray(cur) && cur.length >= 2 && cur[0] === "const") {
    const idx = cur[1];
    if (
      typeof idx === "number" &&
      Number.isInteger(idx) &&
      idx >= 0 &&
      idx < consts.length
    ) {
      const v = consts[idx];
      return typeof v === "string" ? v : undefined;
    }
  }
  return undefined;
}

/**
 * Whether a CIR payload's reachable tree from `root` explicitly declares any `medium` branch
 * (via `Match.cases.medium` or an `["env", "size"]` comparison against `"medium"` in inline
 * or referenced expressions, props, or reachable handlers). Unreferenced orphan nodes/exprs
 * are ignored, and bare numeric literals / `["const", idx]` indices are never chased as `exprs[id]`.
 */
export function cirHasExplicitMedium(payload: CirPayload): boolean {
  const visitedNodes = new Set<number>();
  const visitedExprs = new Set<number>();
  const visitedHandlers = new Set<number>();

  const scanExprId = (id: number, depth: number): boolean => {
    if (
      depth > CIR_MAX_EXPR_DEPTH ||
      !Number.isInteger(id) ||
      id < 0 ||
      id >= payload.exprs.length ||
      visitedExprs.has(id)
    ) {
      return false;
    }
    visitedExprs.add(id);
    return scanInlineExpr(payload.exprs[id], depth + 1);
  };

  /** True expression-reference slot (`when`, `listExpr`, `$expr`, handler op args, collection callback). */
  const scanExprSlot = (refOrExpr: unknown, depth: number): boolean => {
    if (depth > CIR_MAX_EXPR_DEPTH) return false;
    if (typeof refOrExpr === "number") {
      return scanExprId(refOrExpr, depth);
    }
    return scanInlineExpr(refOrExpr, depth);
  };

  /** Inline expression AST: bare numbers are numeric literals, NEVER `exprs[id]`. */
  const scanInlineExpr = (expr: unknown, depth: number): boolean => {
    if (depth > CIR_MAX_EXPR_DEPTH) return false;
    if (
      expr !== null &&
      typeof expr === "object" &&
      !Array.isArray(expr) &&
      Object.prototype.hasOwnProperty.call(expr, "$expr")
    ) {
      return scanExprSlot((expr as { $expr: unknown }).$expr, depth + 1);
    }
    if (!Array.isArray(expr) || expr.length === 0) return false;
    const op = expr[0];
    if (op === "const") return false;
    if (op === "ref" && expr.length >= 2) {
      return typeof expr[1] === "number" ? scanExprId(expr[1], depth + 1) : false;
    }
    if ((op === "eq" || op === "neq") && expr.length >= 3) {
      if (
        (derefCirSizeEnv(payload.exprs, expr[1]) &&
          derefCirConstString(payload.exprs, payload.consts, expr[2]) === "medium") ||
        (derefCirSizeEnv(payload.exprs, expr[2]) &&
          derefCirConstString(payload.exprs, payload.consts, expr[1]) === "medium")
      ) {
        return true;
      }
    }
    if ((op === "filter" || op === "map" || op === "sortBy") && expr.length >= 3) {
      if (scanInlineExpr(expr[1], depth + 1)) return true;
      if (scanExprSlot(expr[2], depth + 1)) return true;
      for (let i = 3; i < expr.length; i++) {
        if (scanInlineExpr(expr[i], depth + 1)) return true;
      }
      return false;
    }
    for (let i = 1; i < expr.length; i++) {
      if (scanInlineExpr(expr[i], depth + 1)) return true;
    }
    return false;
  };

  const scanProps = (val: unknown, depth: number): boolean => {
    if (depth > CIR_MAX_EXPR_DEPTH || val === null || val === undefined) return false;
    if (typeof val !== "object") return false;
    if (Array.isArray(val)) {
      for (const item of val) {
        if (scanProps(item, depth + 1)) return true;
      }
      return false;
    }
    if (Object.prototype.hasOwnProperty.call(val, "$expr")) {
      return scanExprSlot((val as { $expr: unknown }).$expr, 0);
    }
    for (const v of Object.values(val as Record<string, unknown>)) {
      if (scanProps(v, depth + 1)) return true;
    }
    return false;
  };

  const scanHandler = (hIdx: unknown): boolean => {
    if (
      typeof hIdx !== "number" ||
      !Number.isInteger(hIdx) ||
      hIdx < 0 ||
      hIdx >= payload.handlers.length ||
      visitedHandlers.has(hIdx)
    ) {
      return false;
    }
    visitedHandlers.add(hIdx);
    const ops = payload.handlers[hIdx];
    if (!Array.isArray(ops)) return false;
    for (const rawOp of ops) {
      const op: readonly unknown[] = Array.isArray(rawOp) ? rawOp : [];
      if (op.length === 0) continue;
      const name = op[0];
      if (name === "set" && op.length >= 3 && scanExprSlot(op[2], 0)) return true;
      if (name === "inc" && op.length >= 3) {
        for (const argIdx of [2, 3, 4]) {
          if (
            op.length > argIdx &&
            op[argIdx] !== null &&
            op[argIdx] !== undefined &&
            scanExprSlot(op[argIdx], 0)
          ) {
            return true;
          }
        }
      }
      if (
        (name === "copy" || name === "request" || name === "openUrl") &&
        op.length >= 2 &&
        scanExprSlot(op[1], 0)
      ) {
        return true;
      }
    }
    return false;
  };

  const walkNode = (idx: number, depth: number): boolean => {
    if (
      depth > CIR_TREE_MAX_DEPTH ||
      !Number.isInteger(idx) ||
      idx < 0 ||
      idx >= payload.nodes.length ||
      visitedNodes.has(idx)
    ) {
      return false;
    }
    visitedNodes.add(idx);
    const node = payload.nodes[idx];
    if (!node) return false;
    if (node.when !== undefined && scanExprSlot(node.when, 0)) return true;
    if (node.onPress !== undefined && scanHandler(node.onPress)) return true;
    if (node.onChange !== undefined && scanHandler(node.onChange)) return true;
    if (node.props !== undefined && scanProps(node.props, 0)) return true;
    if (node.type === "Match" && node.cases) {
      if (Object.prototype.hasOwnProperty.call(node.cases, "medium")) return true;
      for (const target of Object.values(node.cases)) {
        if (Array.isArray(target)) {
          for (const c of target) {
            if (typeof c === "number" && walkNode(c, depth + 1)) return true;
          }
        } else if (typeof target === "number" && walkNode(target, depth + 1)) {
          return true;
        }
      }
    }
    if (node.each) {
      if (node.each.listExpr !== undefined && scanExprSlot(node.each.listExpr, 0)) {
        return true;
      }
      if (
        typeof node.each.templateNode === "number" &&
        walkNode(node.each.templateNode, depth + 1)
      ) {
        return true;
      }
    }
    if (Array.isArray(node.children)) {
      for (const c of node.children) {
        if (typeof c === "number" && walkNode(c, depth + 1)) return true;
      }
    }
    return false;
  };

  return walkNode(payload.root, 0);
}

export type CirEvalResult = {
  value: CirValue;
  fuelUsed: number;
  exhausted: boolean;
};

export type CirHandlerOutcome = {
  nextState: CirState;
  stateChanged: boolean;
  copied?: string;
  request?: string;
  openUrl?: string;
  expand?: true;
  refresh?: true;
  fuelUsed: number;
  exhausted: boolean;
};

class FuelExhaustedError extends Error {
  constructor() {
    super("fuel_exhausted");
  }
}

const STRICT_DEC_NUM_RE = /^[+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?$/;

export function cirToNum(v: CirValue): number {
  if (typeof v === "number") return Number.isFinite(v) ? v : 0;
  if (typeof v === "boolean") return v ? 1 : 0;
  if (typeof v === "string") {
    const t = v.trim();
    if (t.length === 0 || !STRICT_DEC_NUM_RE.test(t)) return 0;
    const n = Number(t);
    return Number.isFinite(n) ? n : 0;
  }
  return 0;
}

export function cirToBool(v: CirValue): boolean {
  if (v === null || v === undefined) return false;
  if (typeof v === "boolean") return v;
  if (typeof v === "number") return Number.isFinite(v) && v !== 0;
  if (typeof v === "string") return v.length > 0;
  if (Array.isArray(v)) return v.length > 0;
  if (typeof v === "object") return Object.keys(v).length > 0;
  return false;
}

export function cirToStr(v: CirValue): string {
  if (v === null || v === undefined) return "";
  if (typeof v === "string") return v;
  if (typeof v === "boolean") return v ? "true" : "false";
  if (typeof v === "number") {
    if (!Number.isFinite(v)) return "0";
    if (Object.is(v, -0)) return "0";
    if (Number.isInteger(v) && Math.abs(v) <= Number.MAX_SAFE_INTEGER) {
      return String(v);
    }
    if (Math.abs(v) >= 1e12) return String(v);
    return formatFiniteNumber(v);
  }
  return "";
}

function cirCleanNum(n: number): number {
  if (!Number.isFinite(n)) return 0;
  if (Number.isInteger(n) && Math.abs(n) <= Number.MAX_SAFE_INTEGER) {
    return Object.is(n, -0) ? 0 : n;
  }
  const c = Math.abs(n) < 1e12 ? Number(n.toPrecision(12)) : n;
  return Object.is(c, -0) ? 0 : c;
}

function cirSafeGet(target: CirValue, key: CirValue): CirValue {
  if (target === null || target === undefined) return null;
  if (Array.isArray(target)) {
    const idx = typeof key === "number" ? Math.trunc(key) : Math.trunc(cirToNum(key));
    if (idx < 0 || idx >= target.length) return null;
    const val = target[idx];
    return val === undefined ? null : val;
  }
  if (typeof target === "object") {
    const k = cirToStr(key);
    if (!k || isForbiddenKey(k)) return null;
    if (!Object.prototype.hasOwnProperty.call(target, k)) return null;
    const val = (target as Record<string, CirValue>)[k];
    return val === undefined ? null : val;
  }
  return null;
}

function cirDeepEqual(a: CirValue, b: CirValue, depth = 0): boolean {
  if (a === b) return true;
  if (depth > 16) return false;
  if (typeof a === "number" && typeof b === "number") {
    return a === b;
  }
  if (a === null || b === null || typeof a !== typeof b) return false;
  if (Array.isArray(a) || Array.isArray(b)) {
    if (!Array.isArray(a) || !Array.isArray(b) || a.length !== b.length) return false;
    for (let i = 0; i < a.length; i++) {
      if (!cirDeepEqual(a[i] ?? null, b[i] ?? null, depth + 1)) return false;
    }
    return true;
  }
  if (typeof a === "object" && typeof b === "object") {
    const ka = Object.keys(a);
    const kb = Object.keys(b);
    if (ka.length !== kb.length) return false;
    for (const k of ka) {
      if (!Object.prototype.hasOwnProperty.call(b, k)) return false;
      if (
        !cirDeepEqual(
          (a as Record<string, CirValue>)[k] ?? null,
          (b as Record<string, CirValue>)[k] ?? null,
          depth + 1
        )
      ) {
        return false;
      }
    }
    return true;
  }
  return false;
}

function compareCodePoints(a: string, b: string): number {
  let ia = 0;
  let ib = 0;
  while (ia < a.length && ib < b.length) {
    const ca = a.codePointAt(ia)!;
    const cb = b.codePointAt(ib)!;
    if (ca !== cb) return ca < cb ? -1 : 1;
    ia += ca > 0xffff ? 2 : 1;
    ib += cb > 0xffff ? 2 : 1;
  }
  return ia < a.length ? 1 : ib < b.length ? -1 : 0;
}

function cirCompare(a: CirValue, b: CirValue): number {
  if (a === b) return 0;
  if (a === null) return -1;
  if (b === null) return 1;
  if (typeof a === "number" && typeof b === "number") {
    return a < b ? -1 : a > b ? 1 : 0;
  }
  if (typeof a === "string" && typeof b === "string") {
    return compareCodePoints(a, b);
  }
  if (typeof a === "boolean" && typeof b === "boolean") {
    return a === b ? 0 : a ? 1 : -1;
  }
  return compareCodePoints(cirToStr(a), cirToStr(b));
}

const ISO_DATE_RE =
  /^(\d{4})-(\d{2})-(\d{2})(?:[T ](\d{2}):(\d{2})(?::(\d{2})(?:\.(\d{1,9}))?)?(Z|[+-]\d{2}:?\d{2})?)?$/;

function isValidCalendarDate(y: number, m: number, d: number): boolean {
  if (m < 1 || m > 12 || d < 1) return false;
  const leap = (y % 4 === 0 && y % 100 !== 0) || y % 400 === 0;
  const maxD = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][m - 1]!;
  return d <= maxD;
}

function parseCirIsoMs(raw: string): number {
  const s = raw.trim();
  const m = ISO_DATE_RE.exec(s);
  if (!m) return Number.NaN;
  const year = Number(m[1]);
  const month = Number(m[2]);
  const day = Number(m[3]);
  if (!isValidCalendarDate(year, month, day)) return Number.NaN;
  const hour = m[4] ? Number(m[4]) : 0;
  const min = m[5] ? Number(m[5]) : 0;
  const sec = m[6] ? Number(m[6]) : 0;
  if (hour > 23 || min > 59 || sec > 59) return Number.NaN;
  const frac = m[7] ? Number(m[7].slice(0, 3).padEnd(3, "0")) : 0;
  let tzOffsetMin = 0;
  if (m[8] && m[8] !== "Z") {
    const tz = m[8];
    const sign = tz[0] === "-" ? -1 : 1;
    const digits = tz.slice(1).replace(":", "");
    const tzh = Number(digits.slice(0, 2));
    const tzm = Number(digits.slice(2, 4));
    if (tzh > 23 || tzm > 59) return Number.NaN;
    tzOffsetMin = sign * (tzh * 60 + tzm);
  }
  return Date.UTC(year, month - 1, day, hour, min, sec, frac) - tzOffsetMin * 60_000;
}

/**
 * Deterministic relative time formatting against `nowMs` (no system clock access).
 * Byte-identical between TS and Pion (timezone-less ISO treated as UTC; invalid dates rejected).
 */
export function cirFormatRelTime(target: CirValue, nowMs: number): string {
  let targetMs: number;
  if (typeof target === "number" && Number.isFinite(target)) {
    targetMs = target;
  } else if (typeof target === "string" && target.trim().length > 0) {
    targetMs = parseCirIsoMs(target);
  } else {
    return "";
  }
  if (!Number.isFinite(targetMs) || !Number.isFinite(nowMs)) return "";
  const diffSec = Math.trunc((nowMs - targetMs) / 1000);
  if (diffSec >= 0) {
    if (diffSec < 60) return "just now";
    if (diffSec < 3600) return `${Math.trunc(diffSec / 60)}m ago`;
    if (diffSec < 86400) return `${Math.trunc(diffSec / 3600)}h ago`;
    return `${Math.trunc(diffSec / 86400)}d ago`;
  }
  const aheadSec = -diffSec;
  if (aheadSec < 60) return "in <1m";
  if (aheadSec < 3600) return `in ${Math.trunc(aheadSec / 60)}m`;
  if (aheadSec < 86400) return `in ${Math.trunc(aheadSec / 3600)}h`;
  return `in ${Math.trunc(aheadSec / 86400)}d`;
}

/**
 * Deterministic number formatting (optional decimal places `decimals`).
 * Byte-identical between TS and Pion.
 */
export function cirFormatNum(val: CirValue, decimals?: CirValue): string {
  const n = cirCleanNum(cirToNum(val));
  if (decimals !== undefined && decimals !== null) {
    const d = Math.max(0, Math.min(6, Math.trunc(cirToNum(decimals))));
    const factor = 10 ** d;
    const rounded = Math.round(n * factor) / factor;
    const clean = Object.is(rounded, -0) ? 0 : rounded;
    return clean.toFixed(d);
  }
  return formatFiniteNumber(n);
}

type EvalCtx = {
  payload: CirPayload;
  env: CirEnv;
  fuel: number;
  maxFuel: number;
};

function consumeFuel(ctx: EvalCtx, cost = 1): void {
  ctx.fuel += cost;
  if (ctx.fuel > ctx.maxFuel) {
    throw new FuelExhaustedError();
  }
}

function evalNode(
  ctx: EvalCtx,
  expr: CirExprRef | unknown,
  item: CirValue,
  index: number,
  depth: number,
  activeRefs: Set<number>
): CirValue {
  consumeFuel(ctx, 1);
  if (depth > CIR_MAX_EXPR_DEPTH) return null;
  if (expr === null || expr === undefined) return null;
  if (typeof expr === "boolean" || typeof expr === "string") return expr;
  if (typeof expr === "number") {
    return Number.isFinite(expr) ? expr : 0;
  }
  if (!Array.isArray(expr) || expr.length === 0) return null;
  const op = expr[0];
  if (typeof op !== "string") return null;

  const ev = (arg: unknown): CirValue =>
    evalNode(ctx, arg, item, index, depth + 1, activeRefs);

  const evalByRefOrInline = (
    refOrExpr: unknown,
    subItem: CirValue,
    subIndex: number
  ): CirValue => {
    if (typeof refOrExpr === "number" && Number.isInteger(refOrExpr)) {
      if (
        refOrExpr < 0 ||
        refOrExpr >= ctx.payload.exprs.length ||
        activeRefs.has(refOrExpr)
      ) {
        return null;
      }
      activeRefs.add(refOrExpr);
      try {
        return evalNode(
          ctx,
          ctx.payload.exprs[refOrExpr],
          subItem,
          subIndex,
          depth + 1,
          activeRefs
        );
      } finally {
        activeRefs.delete(refOrExpr);
      }
    }
    return evalNode(ctx, refOrExpr, subItem, subIndex, depth + 1, activeRefs);
  };

  switch (op) {
    // --- Constants & reads ---
    case "const": {
      if (typeof expr[1] !== "number" || !Number.isInteger(expr[1])) return null;
      const idx = expr[1];
      if (idx < 0 || idx >= ctx.payload.consts.length) return null;
      const v = ctx.payload.consts[idx];
      return v === undefined ? null : v;
    }
    case "ref": {
      if (typeof expr[1] !== "number" || !Number.isInteger(expr[1])) return null;
      return evalByRefOrInline(expr[1], item, index);
    }
    case "state": {
      const key = expr[1];
      if (typeof key !== "string" || !isValidCirStateKey(key)) return null;
      if (!Object.prototype.hasOwnProperty.call(ctx.env.state, key)) return null;
      const v = ctx.env.state[key];
      return v === undefined ? null : v;
    }
    case "hasState": {
      const key = expr[1];
      if (typeof key !== "string" || !isValidCirStateKey(key)) return false;
      return Object.prototype.hasOwnProperty.call(ctx.env.state, key);
    }
    case "data": {
      let cur: CirValue = ctx.payload.data;
      for (let i = 1; i < expr.length; i++) {
        const seg = expr[i];
        const keyVal: CirValue = Array.isArray(seg)
          ? ev(seg)
          : typeof seg === "string" || typeof seg === "number"
            ? seg
            : null;
        if (typeof keyVal === "string" && isForbiddenKey(keyVal)) return null;
        cur = cirSafeGet(cur, keyVal);
        if (cur === null) return null;
      }
      return cur;
    }
    case "env": {
      const which = expr[1];
      if (which === "size") return ctx.env.size;
      if (which === "now") return ctx.env.now;
      if (which === "event") return ctx.env.eventValue ?? null;
      return null;
    }
    case "item":
      return item;
    case "index":
      return index;

    // --- Arithmetic ---
    case "plus": {
      const a = ev(expr[1]);
      const b = ev(expr[2]);
      if (typeof a === "string" || typeof b === "string") {
        const sa = cirToStr(a);
        const sb = cirToStr(b);
        const ca = Array.from(sa);
        const cb = Array.from(sb);
        const total = ca.length + cb.length;
        consumeFuel(ctx, Math.max(1, Math.ceil(total / 256)));
        if (total > CIR_MAX_CONCAT_CHARS) {
          const out: string[] = [];
          for (let i = 0; i < ca.length && out.length < CIR_MAX_CONCAT_CHARS; i++)
            out.push(ca[i]!);
          for (let i = 0; i < cb.length && out.length < CIR_MAX_CONCAT_CHARS; i++)
            out.push(cb[i]!);
          return out.join("");
        }
        return sa + sb;
      }
      return cirCleanNum(cirToNum(a) + cirToNum(b));
    }
    case "orVal": {
      const a = ev(expr[1]);
      return cirToBool(a) ? a : ev(expr[2]);
    }
    case "andVal": {
      const a = ev(expr[1]);
      return cirToBool(a) ? ev(expr[2]) : a;
    }
    case "add": {
      let acc = cirToNum(ev(expr[1]));
      for (let i = 2; i < expr.length; i++) {
        acc = cirCleanNum(acc + cirToNum(ev(expr[i])));
      }
      return acc;
    }
    case "sub":
      return cirCleanNum(cirToNum(ev(expr[1])) - cirToNum(ev(expr[2])));
    case "mul": {
      let acc = cirToNum(ev(expr[1]));
      for (let i = 2; i < expr.length; i++) {
        acc = cirCleanNum(acc * cirToNum(ev(expr[i])));
      }
      return acc;
    }
    case "div": {
      const a = cirToNum(ev(expr[1]));
      const b = cirToNum(ev(expr[2]));
      return b === 0 ? 0 : cirCleanNum(a / b);
    }
    case "mod": {
      const a = cirToNum(ev(expr[1]));
      const b = cirToNum(ev(expr[2]));
      return b === 0 ? 0 : cirCleanNum(a % b);
    }
    case "neg":
      return cirCleanNum(-cirToNum(ev(expr[1])));
    case "abs":
      return cirCleanNum(Math.abs(cirToNum(ev(expr[1]))));
    case "floor":
      return cirCleanNum(Math.floor(cirToNum(ev(expr[1]))));
    case "ceil":
      return cirCleanNum(Math.ceil(cirToNum(ev(expr[1]))));
    case "round": {
      const a = cirToNum(ev(expr[1]));
      if (expr.length >= 3) {
        const d = Math.max(0, Math.min(6, Math.trunc(cirToNum(ev(expr[2])))));
        const f = 10 ** d;
        return cirCleanNum(Math.round(a * f) / f);
      }
      return cirCleanNum(Math.round(a));
    }

    // --- Comparison & logic ---
    case "eq":
    case "neq": {
      const a = ev(expr[1]);
      const b = ev(expr[2]);
      let same: boolean;
      if (derefCirSizeEnv(ctx.payload.exprs, expr[1]) && typeof b === "string") {
        same = viewSizeMatches(ctx.env.size, b, !ctx.env.legacyMediumAsSmall);
      } else if (derefCirSizeEnv(ctx.payload.exprs, expr[2]) && typeof a === "string") {
        same = viewSizeMatches(ctx.env.size, a, !ctx.env.legacyMediumAsSmall);
      } else {
        same = cirDeepEqual(a, b);
      }
      return op === "eq" ? same : !same;
    }
    case "lt":
      return cirCompare(ev(expr[1]), ev(expr[2])) < 0;
    case "lte":
      return cirCompare(ev(expr[1]), ev(expr[2])) <= 0;
    case "gt":
      return cirCompare(ev(expr[1]), ev(expr[2])) > 0;
    case "gte":
      return cirCompare(ev(expr[1]), ev(expr[2])) >= 0;
    case "not":
      return !cirToBool(ev(expr[1]));
    case "and": {
      let last: CirValue = true;
      for (let i = 1; i < expr.length; i++) {
        last = ev(expr[i]);
        if (!cirToBool(last)) return false;
      }
      return cirToBool(last);
    }
    case "or": {
      for (let i = 1; i < expr.length; i++) {
        if (cirToBool(ev(expr[i]))) return true;
      }
      return false;
    }
    case "if": {
      const cond = cirToBool(ev(expr[1]));
      return cond ? ev(expr[2]) : ev(expr[3]);
    }
    case "coalesce": {
      for (let i = 1; i < expr.length; i++) {
        const v = ev(expr[i]);
        if (v !== null) return v;
      }
      return null;
    }

    // --- String & formatting ---
    case "concat": {
      const outChars: string[] = [];
      for (let i = 1; i < expr.length; i++) {
        const piece = cirToStr(ev(expr[i]));
        if (piece.length > 0) {
          const chars = Array.from(piece);
          consumeFuel(ctx, Math.max(1, Math.ceil(chars.length / 256)));
          const rem = CIR_MAX_CONCAT_CHARS - outChars.length;
          if (chars.length >= rem) {
            for (let ci = 0; ci < rem; ci++) outChars.push(chars[ci]!);
            return outChars.join("");
          }
          for (const ch of chars) outChars.push(ch);
        }
      }
      return outChars.join("");
    }
    case "lower":
      return cirToStr(ev(expr[1])).toLowerCase();
    case "upper":
      return cirToStr(ev(expr[1])).toUpperCase();
    case "trim":
      return cirToStr(ev(expr[1])).trim();
    case "includes": {
      const hay = ev(expr[1]);
      const needle = ev(expr[2]);
      if (Array.isArray(hay)) {
        const lim = Math.min(hay.length, CIR_MAX_LIST_ITEMS);
        for (let i = 0; i < lim; i++) {
          consumeFuel(ctx, 1);
          if (cirDeepEqual(hay[i] ?? null, needle)) return true;
        }
        return false;
      }
      return cirToStr(hay).includes(cirToStr(needle));
    }
    case "len": {
      const target = ev(expr[1]);
      if (typeof target === "string") return Array.from(target).length;
      if (Array.isArray(target)) return target.length;
      if (target && typeof target === "object") return Object.keys(target).length;
      return 0;
    }
    case "relTime":
      return cirFormatRelTime(ev(expr[1]), ctx.env.now);
    case "fmtNum":
      return cirFormatNum(ev(expr[1]), expr.length >= 3 ? ev(expr[2]) : undefined);
    case "slice": {
      const target = ev(expr[1]);
      const start = Math.trunc(cirToNum(ev(expr[2])));
      const endVal = expr.length >= 4 ? ev(expr[3]) : null;
      const end =
        endVal === null || endVal === undefined
          ? undefined
          : Math.trunc(cirToNum(endVal));
      if (typeof target === "string") {
        const chars = Array.from(target);
        return (end === undefined ? chars.slice(start) : chars.slice(start, end)).join(
          ""
        );
      }
      if (Array.isArray(target)) {
        const sliced =
          end === undefined ? target.slice(start) : target.slice(start, end);
        return sliced.slice(0, CIR_MAX_LIST_ITEMS);
      }
      return "";
    }

    // --- Collection ops (bounded <= 256) ---
    case "get": {
      const target = ev(expr[1]);
      const key = ev(expr[2]);
      return cirSafeGet(target, key);
    }
    case "count": {
      const target = ev(expr[1]);
      if (Array.isArray(target)) return Math.min(target.length, CIR_MAX_LIST_ITEMS);
      if (typeof target === "string") return Array.from(target).length;
      return 0;
    }
    case "sum": {
      const target = ev(expr[1]);
      if (!Array.isArray(target)) return 0;
      const lim = Math.min(target.length, CIR_MAX_LIST_ITEMS);
      let total = 0;
      for (let i = 0; i < lim; i++) {
        consumeFuel(ctx, 1);
        total = cirCleanNum(total + cirToNum(target[i] ?? null));
      }
      return total;
    }
    case "min": {
      if (expr.length >= 3) {
        const a = cirToNum(ev(expr[1]));
        const b = cirToNum(ev(expr[2]));
        return a < b ? a : b;
      }
      const target = ev(expr[1]);
      if (!Array.isArray(target) || target.length === 0) return null;
      const lim = Math.min(target.length, CIR_MAX_LIST_ITEMS);
      let best = cirToNum(target[0] ?? null);
      for (let i = 1; i < lim; i++) {
        consumeFuel(ctx, 1);
        const cur = cirToNum(target[i] ?? null);
        if (cur < best) best = cur;
      }
      return best;
    }
    case "max": {
      if (expr.length >= 3) {
        const a = cirToNum(ev(expr[1]));
        const b = cirToNum(ev(expr[2]));
        return a > b ? a : b;
      }
      const target = ev(expr[1]);
      if (!Array.isArray(target) || target.length === 0) return null;
      const lim = Math.min(target.length, CIR_MAX_LIST_ITEMS);
      let best = cirToNum(target[0] ?? null);
      for (let i = 1; i < lim; i++) {
        consumeFuel(ctx, 1);
        const cur = cirToNum(target[i] ?? null);
        if (cur > best) best = cur;
      }
      return best;
    }
    case "filter": {
      const list = ev(expr[1]);
      if (!Array.isArray(list)) return [];
      const pred = expr[2];
      const lim = Math.min(list.length, CIR_MAX_LIST_ITEMS);
      const out: CirValue[] = [];
      for (let i = 0; i < lim; i++) {
        consumeFuel(ctx, 1);
        const el = list[i] ?? null;
        if (cirToBool(evalByRefOrInline(pred, el, i))) {
          out.push(el);
        }
      }
      return out;
    }
    case "map": {
      const list = ev(expr[1]);
      if (!Array.isArray(list)) return [];
      const mapper = expr[2];
      const lim = Math.min(list.length, CIR_MAX_LIST_ITEMS);
      const out: CirValue[] = [];
      for (let i = 0; i < lim; i++) {
        consumeFuel(ctx, 1);
        const el = list[i] ?? null;
        out.push(evalByRefOrInline(mapper, el, i));
      }
      return out;
    }
    case "sortBy": {
      const list = ev(expr[1]);
      if (!Array.isArray(list)) return [];
      const keyExpr = expr[2];
      const dirVal = expr.length >= 4 ? cirToStr(ev(expr[3])) : "asc";
      const desc = dirVal === "desc";
      const lim = Math.min(list.length, CIR_MAX_LIST_ITEMS);
      const keyed: Array<{ el: CirValue; key: CirValue; idx: number }> = [];
      for (let i = 0; i < lim; i++) {
        consumeFuel(ctx, 1);
        const el = list[i] ?? null;
        keyed.push({ el, key: evalByRefOrInline(keyExpr, el, i), idx: i });
      }
      keyed.sort((a, b) => {
        const cmp = cirCompare(a.key, b.key);
        if (cmp !== 0) return desc ? -cmp : cmp;
        return a.idx - b.idx;
      });
      return keyed.map((entry) => entry.el);
    }

    default:
      return null;
  }
}

/**
 * Evaluates a CIR expression (by index into `payload.exprs` or inline array/literal)
 * under strict fuel budget (`MAX_FUEL = 4096`). Never throws.
 */
export function evalCirExpr(
  payload: CirPayload,
  exprOrId: CirExprRef,
  env: CirEnv,
  maxFuel = CIR_MAX_FUEL
): CirEvalResult {
  const ctx: EvalCtx = { payload, env, fuel: 0, maxFuel };
  const activeRefs = new Set<number>();
  try {
    let target: unknown = exprOrId;
    if (typeof exprOrId === "number" && Number.isInteger(exprOrId)) {
      if (exprOrId < 0 || exprOrId >= payload.exprs.length) {
        return { value: null, fuelUsed: 1, exhausted: false };
      }
      activeRefs.add(exprOrId);
      target = payload.exprs[exprOrId];
    }
    const value = evalNode(
      ctx,
      target,
      env.item ?? null,
      env.index ?? 0,
      0,
      activeRefs
    );
    return { value, fuelUsed: ctx.fuel, exhausted: false };
  } catch (err) {
    if (err instanceof FuelExhaustedError) {
      return { value: null, fuelUsed: ctx.fuel, exhausted: true };
    }
    return { value: null, fuelUsed: ctx.fuel, exhausted: false };
  }
}

/**
 * Executes a handler from `payload.handlers[handlerIdx]` purely against `env.state`.
 * Never silently sends a `request`; returns `{ request }` for the host composer/WidgetReply.
 */
export function runCirHandler(
  payload: CirPayload,
  handlerIdx: number,
  env: CirEnv,
  maxFuel = CIR_MAX_FUEL
): CirHandlerOutcome {
  if (
    !Number.isInteger(handlerIdx) ||
    handlerIdx < 0 ||
    handlerIdx >= payload.handlers.length
  ) {
    return {
      nextState: env.state,
      stateChanged: false,
      fuelUsed: 0,
      exhausted: false,
    };
  }
  const ops = payload.handlers[handlerIdx]!;
  let curState: CirState = { ...env.state };
  let stateChanged = false;
  let copied: string | undefined;
  let request: string | undefined;
  let openUrl: string | undefined;
  let expand: true | undefined;
  let refresh: true | undefined;
  let fuelUsed = 0;

  const abortExhausted = (): CirHandlerOutcome => ({
    nextState: env.state,
    stateChanged: false,
    fuelUsed,
    exhausted: true,
  });

  for (const op of ops) {
    if (!Array.isArray(op) || typeof op[0] !== "string") continue;
    if (maxFuel - fuelUsed <= 0) return abortExhausted();
    const stepEnv: CirEnv = { ...env, state: curState };
    const evalArg = (arg: CirExprRef): CirEvalResult => {
      const rem = maxFuel - fuelUsed;
      if (rem <= 0) return { value: null, fuelUsed: 0, exhausted: true };
      const res = evalCirExpr(payload, arg, stepEnv, rem);
      fuelUsed += res.fuelUsed;
      return res;
    };

    switch (op[0]) {
      case "set": {
        const key = op[1];
        if (!isValidCirStateKey(key)) break;
        const res = evalArg(op[2]);
        if (res.exhausted) return abortExhausted();
        const hasPrev = Object.prototype.hasOwnProperty.call(curState, key);
        const prev = hasPrev ? curState[key] : undefined;
        if (!hasPrev || !cirDeepEqual(prev ?? null, res.value)) {
          const candidate: CirState = { ...curState, [key]: res.value };
          if (!isCirStateWithinBudget(candidate)) return abortExhausted();
          curState = candidate;
          stateChanged = true;
        }
        break;
      }
      case "toggle": {
        const key = op[1];
        if (!isValidCirStateKey(key)) break;
        fuelUsed += 1;
        if (fuelUsed > maxFuel) return abortExhausted();
        const prev = Object.prototype.hasOwnProperty.call(curState, key)
          ? curState[key]
          : false;
        const candidate: CirState = { ...curState, [key]: !cirToBool(prev ?? false) };
        if (!isCirStateWithinBudget(candidate)) return abortExhausted();
        curState = candidate;
        stateChanged = true;
        break;
      }
      case "inc": {
        const key = op[1];
        if (!isValidCirStateKey(key)) break;
        const deltaRes = evalArg(op[2]);
        if (deltaRes.exhausted) return abortExhausted();
        const cur = cirToNum(
          Object.prototype.hasOwnProperty.call(curState, key) ? curState[key]! : 0
        );
        let nextVal = cirCleanNum(cur + cirToNum(deltaRes.value));
        if (op[3] !== undefined && op[3] !== null) {
          const minRes = evalArg(op[3]);
          if (minRes.exhausted) return abortExhausted();
          if (minRes.value !== null)
            nextVal = Math.max(cirToNum(minRes.value), nextVal);
        }
        if (op[4] !== undefined && op[4] !== null) {
          const maxRes = evalArg(op[4]);
          if (maxRes.exhausted) return abortExhausted();
          if (maxRes.value !== null)
            nextVal = Math.min(cirToNum(maxRes.value), nextVal);
        }
        nextVal = cirCleanNum(nextVal);
        if (curState[key] !== nextVal) {
          const candidate: CirState = { ...curState, [key]: nextVal };
          if (!isCirStateWithinBudget(candidate)) return abortExhausted();
          curState = candidate;
          stateChanged = true;
        }
        break;
      }
      case "copy": {
        const res = evalArg(op[1]);
        if (res.exhausted) return abortExhausted();
        const text = Array.from(cirToStr(res.value)).slice(0, 4000).join("");
        if (text.length > 0) copied = text;
        break;
      }
      case "request": {
        const res = evalArg(op[1]);
        if (res.exhausted) return abortExhausted();
        const text = Array.from(cirToStr(res.value).trim()).slice(0, 4000).join("");
        if (text.length > 0) request = text;
        break;
      }
      case "openUrl": {
        const res = evalArg(op[1]);
        if (res.exhausted) return abortExhausted();
        const url = cirToStr(res.value);
        if (isSafeHttpsUrl(url)) openUrl = url;
        break;
      }
      case "expand": {
        fuelUsed += 1;
        if (fuelUsed > maxFuel) return abortExhausted();
        expand = true;
        break;
      }
      case "refresh": {
        fuelUsed += 1;
        if (fuelUsed > maxFuel) return abortExhausted();
        refresh = true;
        break;
      }
    }
  }

  return {
    nextState: stateChanged ? curState : env.state,
    stateChanged,
    ...(copied !== undefined ? { copied } : {}),
    ...(request !== undefined ? { request } : {}),
    ...(openUrl !== undefined ? { openUrl } : {}),
    ...(expand ? { expand } : {}),
    ...(refresh ? { refresh } : {}),
    fuelUsed,
    exhausted: false,
  };
}

function matchesSlotType(value: CirValue, slotType: string): boolean {
  if (value === null || slotType === "any") return true;
  if (slotType === "string") return typeof value === "string";
  if (slotType === "number") return typeof value === "number" && Number.isFinite(value);
  if (slotType === "boolean") return typeof value === "boolean";
  if (slotType === "array") return Array.isArray(value);
  if (slotType === "object")
    return typeof value === "object" && value !== null && !Array.isArray(value);
  return false;
}

/**
 * Initializes CIR runtime state from `payload.state` slots, restoring compatible
 * persisted values from `savedState` (strictly declared keys only).
 */
export function initCirState(
  payload: CirPayload,
  savedState?: Record<string, unknown> | null
): CirState {
  const out: CirState = {};
  let count = 0;
  for (const [key, slot] of Object.entries(payload.state)) {
    if (count >= CIR_MAX_STATE_KEYS || !isValidCirStateKey(key)) continue;
    if (slot.init !== undefined) {
      out[key] = slot.init;
    }
    count++;
  }
  if (savedState && typeof savedState === "object" && !Array.isArray(savedState)) {
    for (const [key, raw] of Object.entries(savedState)) {
      if (!isValidCirStateKey(key)) continue;
      if (!Object.prototype.hasOwnProperty.call(payload.state, key)) continue;
      const slot = payload.state[key]!;
      if (slot.persist === false) continue;
      if (matchesSlotType(raw as CirValue, slot.type)) {
        out[key] = raw as CirValue;
      }
    }
  }
  return out;
}

/** Filters runtime state to only persistable slots (`persist !== false`). */
export function persistableCirState(payload: CirPayload, state: CirState): CirState {
  const out: CirState = {};
  for (const [key, val] of Object.entries(state)) {
    if (!isValidCirStateKey(key)) continue;
    const slot = Object.prototype.hasOwnProperty.call(payload.state, key)
      ? payload.state[key]
      : undefined;
    if (slot && slot.persist === false) continue;
    out[key] = val;
  }
  return out;
}

function isCirSizeEnv(e: unknown): boolean {
  return Array.isArray(e) && e[0] === "env" && e[1] === "size";
}
