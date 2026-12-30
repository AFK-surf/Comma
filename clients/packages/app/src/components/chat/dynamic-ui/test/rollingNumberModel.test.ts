import { describe, expect, it } from "vitest";
import {
  compareParsedDecimal,
  computeRollingShifts,
  diffRollingNumber,
  evaluateRollingEase,
  parseRollingNumber,
  ROLLING_NUMBER_DURATION_MS,
  rollingEnterAlpha,
  rollingExitAlpha,
  rollingSoloExitAlpha,
  type RollingPlan,
} from "../rollingNumberModel";

function reconstructPlan(plan: RollingPlan): { from: string; to: string } {
  let from = "";
  let to = "";
  for (const col of plan.columns) {
    if (col.kind === "static") {
      from += col.text;
      to += col.text;
    } else {
      from += col.from;
      to += col.to;
    }
  }
  return { from, to };
}

describe("parseRollingNumber (golden vectors shared with Pion)", () => {
  it("parses standard widget metrics, multi-letter currencies, unicode minus, decimals, signs, and deltas", () => {
    expect(parseRollingNumber("2,380")).toEqual({
      raw: "2,380",
      prefix: "",
      sign: "",
      signRaw: "",
      signAfterCurrency: false,
      currency: "",
      intDigits: "2380",
      fracDigits: "",
      hasCommas: true,
      suffix: "",
    });
    expect(parseRollingNumber("$232")).toEqual({
      raw: "$232",
      prefix: "",
      sign: "",
      signRaw: "",
      signAfterCurrency: false,
      currency: "$",
      intDigits: "232",
      fracDigits: "",
      hasCommas: false,
      suffix: "",
    });
    expect(parseRollingNumber("-US$120")).toEqual({
      raw: "-US$120",
      prefix: "",
      sign: "-",
      signRaw: "-",
      signAfterCurrency: false,
      currency: "US$",
      intDigits: "120",
      fracDigits: "",
      hasCommas: false,
      suffix: "",
    });
    expect(parseRollingNumber("US$-120")).toEqual({
      raw: "US$-120",
      prefix: "",
      sign: "-",
      signRaw: "-",
      signAfterCurrency: true,
      currency: "US$",
      intDigits: "120",
      fracDigits: "",
      hasCommas: false,
      suffix: "",
    });
    expect(parseRollingNumber("HK$ 45.5")).toEqual({
      raw: "HK$ 45.5",
      prefix: "",
      sign: "",
      signRaw: "",
      signAfterCurrency: false,
      currency: "HK$ ",
      intDigits: "45",
      fracDigits: "5",
      hasCommas: false,
      suffix: "",
    });
    expect(parseRollingNumber("CN¥88")).toEqual({
      raw: "CN¥88",
      prefix: "",
      sign: "",
      signRaw: "",
      signAfterCurrency: false,
      currency: "CN¥",
      intDigits: "88",
      fracDigits: "",
      hasCommas: false,
      suffix: "",
    });
    expect(parseRollingNumber("\u2212120")).toEqual({
      raw: "\u2212120",
      prefix: "",
      sign: "-",
      signRaw: "\u2212",
      signAfterCurrency: false,
      currency: "",
      intDigits: "120",
      fracDigits: "",
      hasCommas: false,
      suffix: "",
    });
    expect(parseRollingNumber("+0.3%")).toEqual({
      raw: "+0.3%",
      prefix: "",
      sign: "+",
      signRaw: "+",
      signAfterCurrency: false,
      currency: "",
      intDigits: "0",
      fracDigits: "3",
      hasCommas: false,
      suffix: "%",
    });
    expect(parseRollingNumber("-12.5°C")).toEqual({
      raw: "-12.5°C",
      prefix: "",
      sign: "-",
      signRaw: "-",
      signAfterCurrency: false,
      currency: "",
      intDigits: "12",
      fracDigits: "5",
      hasCommas: false,
      suffix: "°C",
    });
    expect(parseRollingNumber("↓ 29%")).toEqual({
      raw: "↓ 29%",
      prefix: "↓ ",
      sign: "",
      signRaw: "",
      signAfterCurrency: false,
      currency: "",
      intDigits: "29",
      fracDigits: "",
      hasCommas: false,
      suffix: "%",
    });
    expect(parseRollingNumber("↑ 7")).toEqual({
      raw: "↑ 7",
      prefix: "↑ ",
      sign: "",
      signRaw: "",
      signAfterCurrency: false,
      currency: "",
      intDigits: "7",
      fracDigits: "",
      hasCommas: false,
      suffix: "",
    });
    expect(parseRollingNumber("≈ 120")).not.toBeNull();
    expect(parseRollingNumber("≥ 95%")).not.toBeNull();
    expect(parseRollingNumber("< 10ms")).not.toBeNull();
    expect(parseRollingNumber("1.1K")).not.toBeNull();
  });

  it("safely rejects non-numeric, time, range, identifier, formula, and malformed values", () => {
    const rejected = [
      "",
      "--",
      "N/A",
      "Idle",
      "11:00 AM",
      "09:41",
      "01:23:45",
      "1 度电 → 3~4 度热",
      "3~4",
      "10-20",
      "12/28",
      "5 of 8",
      "v1.2",
      "v1.2.3",
      "Q1",
      "Q2",
      "#12",
      "P1",
      "ABCD$10",
      "a$10",
      "1,2",
      "1,,000",
      ",123",
      "123.",
      "1234567890123456789",
    ];
    for (const sample of rejected) {
      expect(parseRollingNumber(sample), `expected reject: ${sample}`).toBeNull();
    }
  });

  it("measures MAX_AFFIX_LEN by Unicode codepoints rather than UTF-16 code units", () => {
    // 16 emoji codepoints (32 UTF-16 code units) must be accepted; 17 must be rejected.
    const sixteenEmoji = "🚀".repeat(16);
    const seventeenEmoji = "🚀".repeat(17);
    expect(parseRollingNumber(`10${sixteenEmoji}`)).not.toBeNull();
    expect(parseRollingNumber(`10${seventeenEmoji}`)).toBeNull();
  });
});

describe("compareParsedDecimal & diffRollingNumber (column alignment, direction & coalescing)", () => {
  it("coalesces unchanged prefix/digits and rolls only changed digits upward", () => {
    const plan = diffRollingNumber("2,373", "2,380");
    expect(plan).not.toBeNull();
    expect(plan!.direction).toBe(1);
    expect(plan!.columns).toEqual([
      { kind: "static", text: "2,3" },
      { kind: "roll", from: "7", to: "8", delayMs: 28 },
      { kind: "roll", from: "3", to: "0", delayMs: 0 },
    ]);
    expect(plan!.totalDurationMs).toBe(ROLLING_NUMBER_DURATION_MS + 28);
    expect(reconstructPlan(plan!)).toEqual({ from: "2,373", to: "2,380" });
  });

  it("rolls downward when decreasing and keeps unchanged leading digits static", () => {
    const plan = diffRollingNumber("133", "128");
    expect(plan).not.toBeNull();
    expect(plan!.direction).toBe(-1);
    expect(plan!.columns).toEqual([
      { kind: "static", text: "1" },
      { kind: "roll", from: "3", to: "2", delayMs: 28 },
      { kind: "roll", from: "3", to: "8", delayMs: 0 },
    ]);
    expect(reconstructPlan(plan!)).toEqual({ from: "133", to: "128" });
  });

  it("handles negative multi-letter currency and Unicode minus direction accurately", () => {
    const negCurUp = diffRollingNumber("-US$120", "-US$45");
    expect(negCurUp).not.toBeNull();
    expect(negCurUp!.direction).toBe(1);
    expect(reconstructPlan(negCurUp!)).toEqual({ from: "-US$120", to: "-US$45" });

    const curNegUp = diffRollingNumber("US$-120", "US$-45");
    expect(curNegUp).not.toBeNull();
    expect(curNegUp!.direction).toBe(1);
    expect(reconstructPlan(curNegUp!)).toEqual({ from: "US$-120", to: "US$-45" });

    const signFlip = diffRollingNumber("US$120", "-US$45");
    expect(signFlip).not.toBeNull();
    expect(signFlip!.direction).toBe(-1);
    expect(reconstructPlan(signFlip!)).toEqual({ from: "US$120", to: "-US$45" });

    const unicodeMinusUp = diffRollingNumber("\u2212120", "\u221245");
    expect(unicodeMinusUp).not.toBeNull();
    expect(unicodeMinusUp!.direction).toBe(1);
    expect(reconstructPlan(unicodeMinusUp!)).toEqual({
      from: "\u2212120",
      to: "\u221245",
    });

    // Reject mixed sign placements that cannot be mapped without reordering currency.
    expect(diffRollingNumber("-US$120", "US$-45")).toBeNull();
  });

  it("compares 18-digit decimals accurately without Float64 precision loss", () => {
    const a = parseRollingNumber("999999999999999998")!;
    const b = parseRollingNumber("999999999999999999")!;
    expect(compareParsedDecimal(a, b)).toBe(-1);
    expect(compareParsedDecimal(b, a)).toBe(1);

    const up = diffRollingNumber("999999999999999998", "999999999999999999");
    expect(up).not.toBeNull();
    expect(up!.direction).toBe(1);
    expect(reconstructPlan(up!)).toEqual({
      from: "999999999999999998",
      to: "999999999999999999",
    });

    const down = diffRollingNumber("999999999999999999", "999999999999999998");
    expect(down).not.toBeNull();
    expect(down!.direction).toBe(-1);
    expect(reconstructPlan(down!)).toEqual({
      from: "999999999999999999",
      to: "999999999999999998",
    });

    const negZero = parseRollingNumber("-0.00")!;
    const posZero = parseRollingNumber("+0")!;
    expect(compareParsedDecimal(negZero, posZero)).toBe(0);
  });

  it("handles digit-count growth (9 -> 10) and shrink (10 -> 9)", () => {
    const grow = diffRollingNumber("9", "10");
    expect(grow).not.toBeNull();
    expect(grow!.direction).toBe(1);
    expect(grow!.columns).toEqual([
      { kind: "roll", from: "", to: "1", delayMs: 28 },
      { kind: "roll", from: "9", to: "0", delayMs: 0 },
    ]);
    expect(reconstructPlan(grow!)).toEqual({ from: "9", to: "10" });

    const shrink = diffRollingNumber("10", "9");
    expect(shrink).not.toBeNull();
    expect(shrink!.direction).toBe(-1);
    expect(shrink!.columns).toEqual([
      { kind: "roll", from: "1", to: "", delayMs: 28 },
      { kind: "roll", from: "0", to: "9", delayMs: 0 },
    ]);
    expect(reconstructPlan(shrink!)).toEqual({ from: "10", to: "9" });
  });

  it("handles thousands comma insertion (999 -> 1,000) and decimal expansion (1K -> 1.1K)", () => {
    const comma = diffRollingNumber("999", "1,000");
    expect(comma).not.toBeNull();
    expect(comma!.direction).toBe(1);
    expect(
      comma!.columns.some((c) => c.kind === "roll" && c.from === "" && c.to === ",")
    ).toBe(true);
    expect(reconstructPlan(comma!)).toEqual({ from: "999", to: "1,000" });

    const dec = diffRollingNumber("1K", "1.1K");
    expect(dec).not.toBeNull();
    expect(dec!.direction).toBe(1);
    expect(dec!.columns).toEqual([
      { kind: "static", text: "1" },
      { kind: "roll", from: "", to: ".", delayMs: 28 },
      { kind: "roll", from: "", to: "1", delayMs: 0 },
      { kind: "static", text: "K" },
    ]);
    expect(reconstructPlan(dec!)).toEqual({ from: "1K", to: "1.1K" });
  });

  it("rejects identifiers and currency, prefix, or unit mutations so incompatible changes snap silently", () => {
    expect(diffRollingNumber("$232", "¥232")).toBeNull();
    expect(diffRollingNumber("US$120", "HK$120")).toBeNull();
    expect(diffRollingNumber("↑ 7", "↓ 3")).toBeNull();
    expect(diffRollingNumber("999", "1.0K")).toBeNull();
    expect(diffRollingNumber("11:00 AM", "11:30 AM")).toBeNull();
    expect(diffRollingNumber("v1.2", "v1.3")).toBeNull();
    expect(diffRollingNumber("Q1", "Q2")).toBeNull();
    expect(diffRollingNumber("#12", "#13")).toBeNull();
    expect(diffRollingNumber("P1", "P2")).toBeNull();
    expect(diffRollingNumber("--", "42")).toBeNull();
    expect(diffRollingNumber("2,380", "2,380")).toBeNull();
  });

  it("evaluates smooth monotonic easing and continuous endpoint alphas", () => {
    expect(evaluateRollingEase(0)).toBe(0);
    expect(evaluateRollingEase(1)).toBe(1);
    let prev = 0;
    for (let i = 1; i <= 20; i++) {
      const cur = evaluateRollingEase(i / 20);
      expect(cur).toBeGreaterThanOrEqual(prev);
      prev = cur;
    }
    expect(rollingExitAlpha(0)).toBe(1);
    expect(rollingExitAlpha(1)).toBe(0);
    expect(rollingEnterAlpha(0)).toBe(0);
    expect(rollingEnterAlpha(1)).toBe(1);
    expect(rollingSoloExitAlpha(0)).toBe(1);
    expect(rollingSoloExitAlpha(0.95)).toBe(0);
  });

  it("computes exact continuous horizontal shifts for width decrease (-US$120 -> -US$45, 1,000 -> 999) and increase ($980 -> $12,480)", () => {
    // 1. Width decrease: -US$120 -> -US$45
    const decPlan = diffRollingNumber("-US$120", "-US$45")!;
    expect(decPlan).not.toBeNull();
    const decFromW = [40, 12, 12, 12];
    const decToW = [40, 0, 12, 12];
    const dec0 = computeRollingShifts(decPlan, decFromW, decToW, 0, 0);
    expect(dec0.columnShifts).toEqual([0, 0, 12, 12]);
    expect(dec0.tailShift).toBe(12);
    const decMid = computeRollingShifts(decPlan, decFromW, decToW, 0.5, 0.5);
    expect(decMid.columnShifts[2]).toBeCloseTo(6, 5);
    expect(decMid.columnShifts[3]).toBeCloseTo(6, 5);
    expect(decMid.tailShift).toBeCloseTo(6, 5);
    const dec1 = computeRollingShifts(decPlan, decFromW, decToW, 1, 1);
    expect(dec1.columnShifts).toEqual([0, 0, 0, 0]);
    expect(dec1.tailShift).toBe(0);

    // 2. Multi-column width decrease: 1,000 -> 999
    const dropPlan = diffRollingNumber("1,000", "999")!;
    const dropFromW = [12, 6, 12, 12, 12];
    const dropToW = [0, 0, 12, 12, 12];
    const drop0 = computeRollingShifts(dropPlan, dropFromW, dropToW, 0, 0);
    expect(drop0.columnShifts).toEqual([0, 12, 18, 18, 18]);
    expect(drop0.tailShift).toBe(18);
    const drop1 = computeRollingShifts(dropPlan, dropFromW, dropToW, 1, 1);
    expect(drop1.columnShifts).toEqual([0, 0, 0, 0, 0]);
    expect(drop1.tailShift).toBe(0);

    // 3. Width increase: $980 -> $12,480
    const incPlan = diffRollingNumber("$980", "$12,480")!;
    const incFromW = [12, 0, 0, 0, 12, 24];
    const incToW = [12, 12, 12, 6, 12, 24];
    const inc0 = computeRollingShifts(incPlan, incFromW, incToW, 0, 0);
    // Entering-only columns stay at 0 so adjacent entering digits never stack.
    expect(inc0.columnShifts).toEqual([0, 0, 0, 0, -30, -30]);
    expect(inc0.tailShift).toBe(-30);
    const incMid = computeRollingShifts(incPlan, incFromW, incToW, 0.5, 0.5);
    expect(incMid.columnShifts[4]).toBeCloseTo(-15, 5);
    expect(incMid.columnShifts[5]).toBeCloseTo(-15, 5);
    expect(incMid.tailShift).toBeCloseTo(-15, 5);
    const inc1 = computeRollingShifts(incPlan, incFromW, incToW, 1, 1);
    expect(inc1.columnShifts).toEqual([0, 0, 0, 0, 0, 0]);
    expect(inc1.tailShift).toBe(0);
  });
});
