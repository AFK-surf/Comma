/**
 * Pure number tokenizer, column diff, and motion curve for NumberFlow-style
 * widget rolling numbers. Shared 1:1 with Pion `comma_ui/src/rolling_number.pion`.
 */

export const ROLLING_NUMBER_DELAY_MS = 2000;
export const ROLLING_NUMBER_DURATION_MS = 480;
export const ROLLING_NUMBER_STAGGER_MS = 28;
export const ROLLING_NUMBER_MAX_STAGGER_MS = 84;

// Causal 2-beat horizontal shift timings matching Pion `rolling_number.pion` 1:1.
export const ROLLING_GROW_SHIFT_MS = 135;
export const ROLLING_ENTER_ONLY_DELAY_MS = 105;
export const ROLLING_ENTER_ONLY_DURATION_MS = 375;
export const ROLLING_LEAVE_ONLY_DURATION_MS = 180;
export const ROLLING_SHRINK_SHIFT_DELAY_MS = 85;
export const ROLLING_SHRINK_SHIFT_MS = 375;

const MAX_AFFIX_LEN = 16;
const MAX_DIGITS = 18;
const CURRENCY_SYMBOLS = "$€£¥₹₩";
const UNICODE_MINUS = "\u2212"; // '−'

const ALLOWED_PREFIXES = new Set(["", "↑", "↓", "▲", "▼", "≈", "<", ">", "≤", "≥"]);

export type ParsedRollingNumber = {
  readonly raw: string;
  readonly prefix: string;
  /** Normalized semantic sign for numeric comparison: `""`, `"+"`, or `"-"`. */
  readonly sign: "" | "+" | "-";
  /** Exact rendered sign glyph (`""`, `"+"`, `"-"`, or `"−"`). */
  readonly signRaw: string;
  /** True when the sign appeared after the currency symbol (e.g. `US$-120`). */
  readonly signAfterCurrency: boolean;
  readonly currency: string;
  readonly intDigits: string;
  readonly fracDigits: string;
  readonly hasCommas: boolean;
  readonly suffix: string;
};

export type RollingColumn =
  | { readonly kind: "static"; readonly text: string }
  | {
      readonly kind: "roll";
      readonly from: string;
      readonly to: string;
      readonly delayMs: number;
    };

export type RollingPlan = {
  readonly from: string;
  readonly to: string;
  readonly direction: 1 | -1;
  readonly columns: readonly RollingColumn[];
  readonly totalDurationMs: number;
};

function isAsciiDigit(ch: string): boolean {
  const code = ch.charCodeAt(0);
  return code >= 48 && code <= 57;
}

function isAsciiUpper(ch: string): boolean {
  const code = ch.charCodeAt(0);
  return code >= 65 && code <= 90;
}

function isAsciiLetter(ch: string): boolean {
  const code = ch.charCodeAt(0);
  return (code >= 65 && code <= 90) || (code >= 97 && code <= 122);
}

function codePointCount(s: string): number {
  return Array.from(s).length;
}

function hasForbiddenDelimiter(raw: string): boolean {
  for (let i = 0; i < raw.length; i++) {
    const ch = raw[i]!;
    if (
      ch === ":" ||
      ch === "~" ||
      ch === "/" ||
      ch === "→" ||
      ch === "–" ||
      ch === "—"
    ) {
      return true;
    }
    if (ch === "-" && i + 1 < raw.length && raw[i + 1] === ">") {
      return true;
    }
  }
  return false;
}

/**
 * Strips a trailing currency designator matching `viewDraw.ts:isCurrencySign`
 * (`(?:[A-Z]{1,3})?[$€£¥₩₹]`) plus optional trailing ASCII spaces.
 */
function stripCurrencyEnd(s: string): readonly [string, string] {
  let end = s.length;
  while (end > 0 && s[end - 1] === " ") {
    end -= 1;
  }
  if (end === 0) return [s, ""];
  const sym = s[end - 1]!;
  if (!CURRENCY_SYMBOLS.includes(sym)) return [s, ""];

  // Scan contiguous ASCII letters immediately before the currency symbol.
  // Accept 0..3 uppercase ASCII letters (US$, HK$, CA$, CN¥, NT$, AU$, R$);
  // reject lowercase or >3 letter runs so identifiers like `ABCD$10` or `a$10` fail prefix checks.
  let letterStart = end - 1;
  while (letterStart > 0 && isAsciiLetter(s[letterStart - 1]!)) {
    letterStart -= 1;
  }
  const letterLen = end - 1 - letterStart;
  if (letterLen > 3) return [s, ""];
  for (let i = letterStart; i < end - 1; i++) {
    if (!isAsciiUpper(s[i]!)) return [s, ""];
  }
  return [s.slice(0, letterStart), s.slice(letterStart)];
}

function stripSignEnd(s: string): readonly [string, "" | "+" | "-", string] {
  if (s.endsWith("+")) {
    return [s.slice(0, -1), "+", "+"];
  }
  if (s.endsWith("-")) {
    return [s.slice(0, -1), "-", "-"];
  }
  if (s.endsWith(UNICODE_MINUS)) {
    return [s.slice(0, -UNICODE_MINUS.length), "-", UNICODE_MINUS];
  }
  return [s, "", ""];
}

function isAllZeroDigits(intDigits: string, fracDigits: string): boolean {
  for (let i = 0; i < intDigits.length; i++) {
    if (intDigits[i] !== "0") return false;
  }
  for (let i = 0; i < fracDigits.length; i++) {
    if (fracDigits[i] !== "0") return false;
  }
  return true;
}

function stripLeadingZeros(digits: string): string {
  let i = 0;
  while (i < digits.length && digits[i] === "0") {
    i += 1;
  }
  return digits.slice(i);
}

/**
 * Exact decimal string comparison between two parsed numbers with zero Float64 rounding.
 * Returns `-1` when `a < b`, `0` when `a == b`, and `1` when `a > b`.
 */
export function compareParsedDecimal(
  a: ParsedRollingNumber,
  b: ParsedRollingNumber
): -1 | 0 | 1 {
  const aZero = isAllZeroDigits(a.intDigits, a.fracDigits);
  const bZero = isAllZeroDigits(b.intDigits, b.fracDigits);
  if (aZero && bZero) return 0;

  const aNeg = a.sign === "-" && !aZero;
  const bNeg = b.sign === "-" && !bZero;
  if (aNeg !== bNeg) return aNeg ? -1 : 1;

  const ai = stripLeadingZeros(a.intDigits);
  const bi = stripLeadingZeros(b.intDigits);
  let magCmp: -1 | 0 | 1 = 0;
  if (ai.length !== bi.length) {
    magCmp = ai.length < bi.length ? -1 : 1;
  } else {
    for (let i = 0; i < ai.length; i++) {
      const ca = ai.charCodeAt(i);
      const cb = bi.charCodeAt(i);
      if (ca !== cb) {
        magCmp = ca < cb ? -1 : 1;
        break;
      }
    }
  }

  if (magCmp === 0) {
    const maxFrac = Math.max(a.fracDigits.length, b.fracDigits.length);
    for (let j = 0; j < maxFrac; j++) {
      const ca = j < a.fracDigits.length ? a.fracDigits.charCodeAt(j) : 48;
      const cb = j < b.fracDigits.length ? b.fracDigits.charCodeAt(j) : 48;
      if (ca !== cb) {
        magCmp = ca < cb ? -1 : 1;
        break;
      }
    }
  }

  if (magCmp === 0) return 0;
  return aNeg ? ((magCmp === 1 ? -1 : 1) as -1 | 1) : magCmp;
}

/**
 * Parses a single formatted numeric metric value into prefix, sign, currency,
 * digits, grouping, and suffix.
 * Returns `null` for non-numeric, multi-number, time, range, identifier, or malformed inputs.
 */
export function parseRollingNumber(raw: string): ParsedRollingNumber | null {
  if (raw.length === 0 || hasForbiddenDelimiter(raw)) return null;

  let firstDigit = -1;
  for (let i = 0; i < raw.length; i++) {
    if (isAsciiDigit(raw[i]!)) {
      firstDigit = i;
      break;
    }
  }
  if (firstDigit < 0) return null;

  // Scan integer portion (digits and valid 3-digit comma groups).
  let i = firstDigit;
  let intDigits = "";
  let hasCommas = false;
  let groupLen = 0;
  let firstGroupLen = -1;

  while (i < raw.length) {
    const ch = raw[i]!;
    if (isAsciiDigit(ch)) {
      intDigits += ch;
      groupLen += 1;
      i += 1;
    } else if (ch === ",") {
      if (groupLen === 0) return null;
      if (firstGroupLen < 0) {
        if (groupLen > 3) return null;
        firstGroupLen = groupLen;
      } else if (groupLen !== 3) {
        return null;
      }
      if (i + 1 >= raw.length || !isAsciiDigit(raw[i + 1]!)) return null;
      hasCommas = true;
      groupLen = 0;
      i += 1;
    } else {
      break;
    }
  }
  if (hasCommas && groupLen !== 3) return null;
  if (intDigits.length === 0) return null;

  // Scan optional fractional portion.
  let fracDigits = "";
  if (
    i < raw.length &&
    raw[i] === "." &&
    i + 1 < raw.length &&
    isAsciiDigit(raw[i + 1]!)
  ) {
    i += 1;
    while (i < raw.length && isAsciiDigit(raw[i]!)) {
      fracDigits += raw[i]!;
      i += 1;
    }
  }

  if (intDigits.length + fracDigits.length > MAX_DIGITS) return null;

  const suffix = raw.slice(i);
  if (codePointCount(suffix) > MAX_AFFIX_LEN) return null;
  if (suffix.startsWith(".") || suffix.startsWith(",")) return null;
  // Reject any additional digit run anywhere in suffix (ranges, ratios, versions, formulas).
  for (let k = 0; k < suffix.length; k++) {
    if (isAsciiDigit(suffix[k]!)) return null;
  }

  // Split leading region before firstDigit into prefix + optional sign + optional currency.
  const head = raw.slice(0, firstDigit);
  let prefix = "";
  let currency = "";
  let sign: "" | "+" | "-" = "";
  let signRaw = "";
  let signAfterCurrency = false;

  const [afterCur1, cur1] = stripCurrencyEnd(head);
  if (cur1 !== "") {
    currency = cur1;
    const [afterSign1, s1, sr1] = stripSignEnd(afterCur1);
    sign = s1;
    signRaw = sr1;
    prefix = afterSign1;
  } else {
    const [afterSign2, s2, sr2] = stripSignEnd(head);
    sign = s2;
    signRaw = sr2;
    if (sign !== "") {
      const [afterCur2, cur2] = stripCurrencyEnd(afterSign2);
      if (cur2 !== "") {
        currency = cur2;
        signAfterCurrency = true;
        prefix = afterCur2;
      } else {
        prefix = afterSign2;
      }
    } else {
      prefix = head;
    }
  }

  if (codePointCount(prefix) > MAX_AFFIX_LEN) return null;
  // Strict prefix whitelist: rejects identifiers like `v1.2`, `Q1`, `#12`, `P1`, `,123`, `..12`.
  if (!ALLOWED_PREFIXES.has(prefix.trim())) return null;

  return {
    raw,
    prefix,
    sign,
    signRaw,
    signAfterCurrency,
    currency,
    intDigits,
    fracDigits,
    hasCommas,
    suffix,
  };
}

/**
 * Computes a column-aligned rolling transition plan from `fromRaw` to `toRaw`.
 * Returns `null` when values are equal, unparseable, or structurally incompatible
 * (e.g. currency/prefix/unit changed) — callers must snap silently.
 */
export function diffRollingNumber(fromRaw: string, toRaw: string): RollingPlan | null {
  if (fromRaw === toRaw) return null;
  const a = parseRollingNumber(fromRaw);
  const b = parseRollingNumber(toRaw);
  if (!a || !b) return null;

  // Format/unit compatibility guard: currency, prefix (e.g. ↑ vs ↓), and suffix must match.
  if (a.prefix !== b.prefix || a.currency !== b.currency || a.suffix !== b.suffix) {
    return null;
  }
  if (
    a.signRaw !== "" &&
    b.signRaw !== "" &&
    a.signAfterCurrency !== b.signAfterCurrency
  ) {
    return null;
  }

  const cmp = compareParsedDecimal(a, b);
  const direction: 1 | -1 = cmp > 0 ? -1 : 1;

  type RawCol =
    | { kind: "static"; text: string }
    | { kind: "roll"; from: string; to: string };

  const rawCols: RawCol[] = [];
  const pushStatic = (text: string) => {
    if (text.length === 0) return;
    const prev = rawCols[rawCols.length - 1];
    if (prev && prev.kind === "static") {
      prev.text += text;
    } else {
      rawCols.push({ kind: "static", text });
    }
  };
  const pushRoll = (from: string, to: string) => {
    if (from === to) {
      pushStatic(to);
    } else {
      rawCols.push({ kind: "roll", from, to });
    }
  };

  pushStatic(a.prefix);
  const signAfter = b.signRaw !== "" ? b.signAfterCurrency : a.signAfterCurrency;
  if (signAfter) {
    pushStatic(a.currency);
    pushRoll(a.signRaw, b.signRaw);
  } else {
    pushRoll(a.signRaw, b.signRaw);
    pushStatic(a.currency);
  }

  // Right-aligned integer digits with thousands separators.
  const maxInt = Math.max(a.intDigits.length, b.intDigits.length);
  for (let pos = maxInt - 1; pos >= 0; pos--) {
    const aIdx = a.intDigits.length - 1 - pos;
    const bIdx = b.intDigits.length - 1 - pos;
    const da = aIdx >= 0 ? a.intDigits[aIdx]! : "";
    const db = bIdx >= 0 ? b.intDigits[bIdx]! : "";
    pushRoll(da, db);

    if (pos > 0 && pos % 3 === 0) {
      const aComma = a.hasCommas && a.intDigits.length > pos;
      const bComma = b.hasCommas && b.intDigits.length > pos;
      if (aComma && bComma) {
        pushStatic(",");
      } else if (!aComma && bComma) {
        pushRoll("", ",");
      } else if (aComma && !bComma) {
        pushRoll(",", "");
      }
    }
  }

  // Left-aligned fractional digits.
  if (a.fracDigits.length > 0 || b.fracDigits.length > 0) {
    const aDot = a.fracDigits.length > 0 ? "." : "";
    const bDot = b.fracDigits.length > 0 ? "." : "";
    pushRoll(aDot, bDot);

    const maxFrac = Math.max(a.fracDigits.length, b.fracDigits.length);
    for (let j = 0; j < maxFrac; j++) {
      const da = j < a.fracDigits.length ? a.fracDigits[j]! : "";
      const db = j < b.fracDigits.length ? b.fracDigits[j]! : "";
      pushRoll(da, db);
    }
  }

  pushStatic(a.suffix);

  // Count rolling columns to assign right-to-left stagger (least significant moves first).
  let rollTotal = 0;
  for (const col of rawCols) {
    if (col.kind === "roll") rollTotal += 1;
  }
  if (rollTotal === 0) return null;

  let seenRoll = 0;
  let maxDelay = 0;
  let hasEnteringOnly = false;
  let hasLeavingOnly = false;
  const columns: RollingColumn[] = rawCols.map((col) => {
    if (col.kind === "static") return col;
    const rightIndex = rollTotal - 1 - seenRoll;
    seenRoll += 1;
    const delayMs = Math.min(
      ROLLING_NUMBER_MAX_STAGGER_MS,
      rightIndex * ROLLING_NUMBER_STAGGER_MS
    );
    if (delayMs > maxDelay) maxDelay = delayMs;
    if (col.from === "" && col.to !== "") {
      hasEnteringOnly = true;
    } else if (col.from !== "" && col.to === "") {
      hasLeavingOnly = true;
    }
    return {
      kind: "roll",
      from: col.from,
      to: col.to,
      delayMs,
    };
  });

  let totalDurationMs = ROLLING_NUMBER_DURATION_MS + maxDelay;
  if (hasEnteringOnly) {
    totalDurationMs = Math.max(
      totalDurationMs,
      ROLLING_ENTER_ONLY_DELAY_MS + ROLLING_ENTER_ONLY_DURATION_MS
    );
  }
  if (hasLeavingOnly) {
    totalDurationMs = Math.max(
      totalDurationMs,
      ROLLING_SHRINK_SHIFT_DELAY_MS + ROLLING_SHRINK_SHIFT_MS
    );
  }

  return {
    from: fromRaw,
    to: toRaw,
    direction,
    columns,
    totalDurationMs,
  };
}

/** Smooth spring-like deceleration curve matching Pion `Bezier(0.22, 1.0, 0.36, 1.0)`. */
export function evaluateRollingEase(u: number): number {
  if (u <= 0) return 0;
  if (u >= 1) return 1;
  // Solve x(t) = u for cubic bezier P0=(0,0), P1=(0.22,1), P2=(0.36,1), P3=(1,1) via Newton-Raphson.
  const x1 = 0.22;
  const x2 = 0.36;
  const y1 = 1.0;
  const y2 = 1.0;
  let t = u;
  for (let iter = 0; iter < 6; iter++) {
    const mt = 1 - t;
    const x = 3 * mt * mt * t * x1 + 3 * mt * t * t * x2 + t * t * t;
    const dx = 3 * mt * mt * x1 + 6 * mt * t * (x2 - x1) + 3 * t * t * (1 - x2);
    if (Math.abs(dx) < 1e-6) break;
    const next = t - (x - u) / dx;
    t = next < 0 ? 0 : next > 1 ? 1 : next;
  }
  const mt = 1 - t;
  return 3 * mt * mt * t * y1 + 3 * mt * t * t * y2 + t * t * t;
}

function smoothstep(edge0: number, edge1: number, x: number): number {
  if (x <= edge0) return 0;
  if (x >= edge1) return 1;
  const t = (x - edge0) / (edge1 - edge0);
  return t * t * (3 - 2 * t);
}

/** Opacity of the outgoing digit as eased progress `p` moves from `0` to `1`. */
export function rollingExitAlpha(p: number): number {
  return 1 - smoothstep(0.48, 0.92, p);
}

/** Opacity of the incoming digit as eased progress `p` moves from `0` to `1`. */
export function rollingEnterAlpha(p: number): number {
  return smoothstep(0.06, 0.48, p);
}

/**
 * Opacity of a leaving-only digit/separator (`to === ""`) as it rolls out over
 * `ROLLING_LEAVE_ONLY_DURATION_MS` so it clears (`alpha === 0` ~100ms) right
 * before trailing digits begin gliding left (`110ms`).
 */
export function rollingSoloExitAlpha(p: number): number {
  return 1 - smoothstep(0.2, 0.92, p);
}

export type RollingShifts = {
  readonly columnShifts: readonly number[];
  readonly tailShift: number;
};

/**
 * Computes per-column horizontal GPU translateX offsets and the trailing-sibling
 * shift for a rolling transition laid out at the final (`to`) geometry.
 *
 * Shared 1:1 with Pion `comma_ui/src/rolling_number.pion:rolling_number_shifts`.
 */
export function computeRollingShifts(
  plan: RollingPlan,
  fromWidths: readonly number[],
  toWidths: readonly number[],
  growProgress: number,
  shrinkProgress: number
): RollingShifts {
  const n = plan.columns.length;
  const columnShifts = Array.from({ length: n }, () => 0);
  let accAll = 0;
  let accShrink = 0;

  for (let i = 0; i < n; i++) {
    const col = plan.columns[i]!;
    const isEnteringOnly = col.kind === "roll" && col.from === "" && col.to !== "";
    columnShifts[i] = isEnteringOnly ? accShrink : accAll;

    const wf = fromWidths[i] ?? 0;
    const wt = toWidths[i] ?? 0;
    const dw = wf - wt;
    if (dw > 0) {
      const rem = dw * (1 - shrinkProgress);
      accAll += rem;
      accShrink += rem;
    } else if (dw < 0) {
      const rem = dw * (1 - growProgress);
      accAll += rem;
    }
  }

  return { columnShifts, tailShift: accAll };
}
