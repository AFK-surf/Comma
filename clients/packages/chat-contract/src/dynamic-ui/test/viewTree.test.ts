import { describe, expect, it } from "vitest";
import {
  applyViewAction,
  chartDomain,
  chartTicks,
  checkViewBudget,
  evaluateNumericExpr,
  evaluateWhen,
  formatFiniteNumber,
  interpolateTemplate,
  isDeclarativeViewPayload,
  isSafeHttpsUrl,
  resolveNumericValue,
  sanitizeState,
  type ViewState,
} from "../viewTree";

describe("dynamic-ui viewTree expression & action engine", () => {
  it("evaluates bounded arithmetic expressions and strips IEEE-754 dust", () => {
    const state: ViewState = { servings: 7, price: 0.1, tax: 0.2, ratio: 3 };
    expect(evaluateNumericExpr("servings * 75", state)).toBe(525);
    expect(evaluateNumericExpr("round(servings * 75 / ratio, 1)", state)).toBe(175);
    expect(evaluateNumericExpr("floor(7 / 2)", state)).toBe(3);
    expect(evaluateNumericExpr("ceil(7 / 2)", state)).toBe(4);
    expect(evaluateNumericExpr("min(servings, 5)", state)).toBe(5);
    expect(evaluateNumericExpr("max(servings, 10)", state)).toBe(10);
    expect(evaluateNumericExpr("abs(-servings)", state)).toBe(7);
    expect(formatFiniteNumber(evaluateNumericExpr("price + tax", state)!)).toBe("0.3");
  });

  it("handles division by zero, over-budget expressions, and invalid syntax safely", () => {
    const state: ViewState = { x: 10, zero: 0 };
    expect(evaluateNumericExpr("x / zero", state)).toBe(0);
    expect(evaluateNumericExpr("x / (1 - 1)", state)).toBe(0);
    expect(evaluateNumericExpr("unknownFn(1)", state)).toBeNull();
    expect(evaluateNumericExpr("1 + ".repeat(40) + "1", state)).toBeNull();
    expect(
      evaluateNumericExpr("(".repeat(20) + "1" + ")".repeat(20), state)
    ).toBeNull();
  });

  it("interpolates templates with expressions, scalars, and escaped braces", () => {
    const state: ViewState = { servings: 7, city: "Tokyo", ok: true };
    expect(
      interpolateTemplate("{{Bagels}} for {city}: {servings * 75}g flour ({ok})", state)
    ).toBe("{Bagels} for Tokyo: 525g flour (true)");
    // Unclosed or invalid expression stays literal rather than crashing.
    expect(interpolateTemplate("Keep {unclosed and {bad()}", state)).toBe(
      "Keep {unclosed and {bad()}"
    );
  });

  it("evaluates when conditions cleanly", () => {
    const state: ViewState = { show: true, count: 0, mode: "metric", empty: "" };
    expect(evaluateWhen(undefined, state)).toBe(true);
    expect(evaluateWhen("show", state)).toBe(true);
    expect(evaluateWhen("!show", state)).toBe(false);
    expect(evaluateWhen("count", state)).toBe(false);
    expect(evaluateWhen("!count", state)).toBe(true);
    expect(evaluateWhen("mode=metric", state)).toBe(true);
    expect(evaluateWhen("mode!=imperial", state)).toBe(true);
    expect(evaluateWhen("mode=imperial", state)).toBe(false);
    expect(evaluateWhen("empty", state)).toBe(false);
  });

  it("reads only the widget's own state, never Object.prototype members", () => {
    // A key such as `constructor` passes ui.create's key check. Before the fix,
    // reading it returned an inherited function and `.trim()` threw while rendering.
    const state = sanitizeState({ servings: 3 });
    for (const key of ["constructor", "toString", "valueOf", "hasOwnProperty"]) {
      expect(evaluateWhen(key, state)).toBe(false);
      expect(evaluateWhen(`!${key}`, state)).toBe(true);
      expect(evaluateWhen(`${key}=x`, state)).toBe(false);
      expect(interpolateTemplate(`{${key}}`, state)).toBe("0");
      expect(applyViewAction({ toggle: key }, state).nextState[key]).toBe(true);
      expect(applyViewAction({ inc: key }, state).nextState[key]).toBe(1);
    }
    expect(evaluateWhen("__proto__", state)).toBe(false);
    const polluted = applyViewAction({ set: { __proto__: null } as never }, state);
    expect(polluted.stateChanged).toBe(false);
    expect(Object.getPrototypeOf(polluted.nextState)).toBe(Object.prototype);
    expect(sanitizeState(JSON.parse('{"__proto__":1,"a":2}'))).toEqual({ a: 2 });
  });

  it("formats and parses numbers as the Pion renderer does", () => {
    const state: ViewState = { n: 3 };
    expect(interpolateTemplate("{1 / 3}", state)).toBe("0.333333333333");
    expect(interpolateTemplate("{n * .5}", state)).toBe("1.5");
    expect(interpolateTemplate("{round()}", state)).toBe("{round()}");
    expect(interpolateTemplate("{round(2.345, 2)}", state)).toBe("2.35");
  });

  it("reduces button actions purely with clamping and URL safety", () => {
    const base: ViewState = { n: 5, open: false };

    const inc = applyViewAction({ inc: "n", by: 10, min: 1, max: 12 }, base);
    expect(inc.stateChanged).toBe(true);
    expect(inc.nextState.n).toBe(12);

    const dec = applyViewAction({ inc: "n", by: -20, min: 1, max: 12 }, base);
    expect(dec.nextState.n).toBe(1);

    const toggled = applyViewAction({ toggle: "open" }, base);
    expect(toggled.nextState.open).toBe(true);

    const setRes = applyViewAction({ set: { n: 3, label: "ok" } }, base);
    expect(setRes.nextState).toEqual({ n: 3, open: false, label: "ok" });

    const req = applyViewAction({ request: "Order {n} bagels" }, base);
    expect(req.stateChanged).toBe(false);
    expect(req.request).toBe("Order 5 bagels");

    expect(applyViewAction({ openUrl: "https://example.test/a" }, base).openUrl).toBe(
      "https://example.test/a"
    );
    expect(
      applyViewAction({ openUrl: "javascript:alert(1)" }, base).openUrl
    ).toBeUndefined();
    expect(
      applyViewAction({ openUrl: "https://user:pass@example.test" }, base).openUrl
    ).toBeUndefined();
  });

  it("enforces node/depth budgets, card detection, and state sanitization", () => {
    expect(isSafeHttpsUrl("https://example.test/path")).toBe(true);
    expect(isSafeHttpsUrl("http://example.test")).toBe(false);
    expect(isSafeHttpsUrl("https://u:p@example.test")).toBe(false);

    expect(
      isDeclarativeViewPayload({
        version: 4,
        view: { type: "text", text: "hi" },
        summary: "hi",
      })
    ).toBe(true);
    expect(
      isDeclarativeViewPayload({ version: 1, html: "<p>hi</p>", script: "" })
    ).toBe(false);

    // Depth > 20 fails budget
    let deep: Record<string, unknown> = { type: "text", text: "leaf" };
    for (let i = 0; i < 22; i++) deep = { type: "stack", children: [deep] };
    expect(checkViewBudget(deep).ok).toBe(false);

    // Non-scalar and invalid keys are dropped by sanitizeState
    expect(
      sanitizeState({
        ok: 1,
        "bad key": 2,
        nested: { a: 1 },
        inf: Number.POSITIVE_INFINITY,
      })
    ).toEqual({ ok: 1 });

    expect(resolveNumericValue("{n * 10}", { n: 4 })).toBe(40);
  });

  it("gives chart values close together a floor under them and round grid values", () => {
    // A run of 12.0 to 12.8 km/h: from zero its bars stand as equal blocks; from a floor its rise shows.
    const [base, top] = chartDomain([11.9, 12.1, 12.2, 12.0, 12.8]);
    expect(base).toBeGreaterThan(0);
    expect(base).toBeLessThan(11.9);
    expect(top).toBe(12.8);
    expect((12.8 - base) / (11.9 - base)).toBeGreaterThan(2);
    expect(chartDomain([2, 9, 4])[0]).toBe(0);
    expect(chartDomain([-3, 5])[0]).toBe(-3);
    expect(chartTicks(10.8, 12.2)).toEqual([11, 11.5, 12]);
    expect(chartTicks(0, 100)).toEqual([0, 50, 100]);
  });

  it("keeps no hyphenated state key, since a hyphen in {expr} is minus", () => {
    // `{bagel-count * 75}` read a key bagel-count could name as bagel - count * 75: 0.
    const state = sanitizeState({ a: 5, b: 2, "bagel-count": 7, bagel_count: 7 });
    expect(Object.keys(state)).toEqual(["a", "b", "bagel_count"]);
    expect(evaluateNumericExpr("a-b", state)).toBe(3);
    expect(interpolateTemplate("{bagel_count * 75}", state)).toBe("525");
  });
});
