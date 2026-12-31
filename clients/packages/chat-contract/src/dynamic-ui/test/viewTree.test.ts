import { describe, expect, it } from "vitest";
import {
  applyViewAction,
  chartDomain,
  chartTicks,
  checkViewBudget,
  emphasisRuns,
  evaluateNumericExpr,
  evaluateWhen,
  figureSize,
  facePile,
  figureWords,
  partTone,
  rowMarks,
  formatFigure,
  formatFiniteNumber,
  gaugePath,
  gaugeTall,
  interpolateTemplate,
  isDeclarativeViewPayload,
  isSafeHttpsUrl,
  levelFigures,
  liesUnderWords,
  microChart,
  resolveNumericValue,
  restoreState,
  sanitizeState,
  segmentShares,
  showsAction,
  stacksValues,
  textLines,
  tileParts,
  type ViewNode,
  type ViewState,
} from "../viewTree";

const marks = (item: Parameters<typeof rowMarks>[0], marker?: "bar" | "number") => {
  const { lead, numbered, endStatus, endFaces } = rowMarks(item, marker);
  return [lead, numbered, endStatus, endFaces];
};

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

  it("reads $size as where the view is drawn, and as a chat message unless told", () => {
    expect(evaluateWhen("$size=large", {}, "large")).toBe(true);
    expect(evaluateWhen("$size = large | expanded", {}, "expanded")).toBe(true);
    expect(evaluateWhen("$size=large|expanded", {}, "small")).toBe(false);
    expect(evaluateWhen("$size!=regular|large", {}, "large")).toBe(false);
    expect(evaluateWhen("$size!=regular", {}, "large")).toBe(true);
    expect(evaluateWhen("$size=chat", {})).toBe(true);
    // State can never stand for the size.
    expect(evaluateWhen("$size=regular", { $size: "regular" }, "large")).toBe(false);
  });

  it("puts the whole state into a request as lines, and opens a workspace only from a tile", () => {
    const state = { choice: "a", sure: 3, note: null, done: true };
    expect(applyViewAction({ request: "Save {choice}\n{$state}" }, state).request).toBe(
      "Save a\nchoice: a\nsure: 3\nnote: \ndone: true"
    );
    expect(applyViewAction({ expand: true }, state)).toEqual({
      nextState: state,
      stateChanged: false,
      expand: true,
    });
    expect(showsAction({ expand: true }, "small")).toBe(true);
    expect(showsAction({ expand: true }, "expanded")).toBe(false);
    expect(showsAction({ expand: true }, "chat")).toBe(false);
    expect(showsAction({ request: "Go" }, "chat")).toBe(true);
  });

  it("keeps answers across a new version unless their key now holds another type", () => {
    expect(
      restoreState(
        { choice: "", sure: 3, seen: false, extra: null },
        { choice: "b", sure: "high", seen: true, extra: "kept", gone: 1 }
      )
    ).toEqual({ choice: "b", sure: 3, seen: true, extra: "kept", gone: 1 });
  });

  it("limits a text's lines by its author, else by the tile", () => {
    expect(textLines(undefined, "small")).toBe(2);
    expect(textLines(undefined, "large")).toBe(3);
    expect(textLines(undefined, "chat")).toBeUndefined();
    expect(textLines(1, "chat")).toBe(1);
    expect(textLines(9, "large")).toBe(6);
  });

  it("cuts a sentence at its emphasised phrases, the longest first", () => {
    expect(emphasisRuns("v2 beat v2.1 today", ["v2", "v2.1"])).toEqual([
      { text: "v2", strong: true },
      { text: " beat ", strong: false },
      { text: "v2.1", strong: true },
      { text: " today", strong: false },
    ]);
    expect(emphasisRuns("仓库 16 分钟前更新", ["16 分钟前"])).toEqual([
      { text: "仓库 ", strong: false },
      { text: "16 分钟前", strong: true },
      { text: "更新", strong: false },
    ]);
    expect(emphasisRuns("plain", [""])).toEqual([{ text: "plain", strong: false }]);
  });

  it("says a figure as it is read: its sign first, thousands apart, a year whole", () => {
    expect(figureWords(72000, "$")).toEqual({ value: "$72,000", unit: "" });
    expect(figureWords(-1200, "€")).toEqual({ value: "-€1,200", unit: "" });
    expect(figureWords("~86,500", "$")).toEqual({ value: "~$86,500", unit: "" });
    expect(figureWords(7500, "orders")).toEqual({ value: "7,500", unit: "orders" });
    expect(figureWords("20–25", "%")).toEqual({ value: "20–25%", unit: "" });
    expect(figureWords(2026, "")).toEqual({ value: "2026", unit: "" });
    expect(figureWords(2026, "年")).toEqual({ value: "2026", unit: "年" });
    // One sign, and none on words.
    expect(figureWords("$1,200", "$")).toEqual({ value: "$1,200", unit: "" });
    expect(figureWords("82%", "%")).toEqual({ value: "82%", unit: "" });
    for (const word of ["N/A", "—"])
      for (const unit of ["$", "%"])
        expect(figureWords(word, unit)).toEqual({ value: word, unit: "" });
    expect(formatFigure(156278.5)).toBe("156,278.5");
  });

  it("leads a row with one mark and ends it with the others", () => {
    const [status, lone, two] = ["done", ["Lin"], ["Lin", "Mei"]] as const;
    expect(marks({ icon: "github", status, people: [...lone] })).toEqual([
      "icon",
      false,
      true,
      true,
    ]);
    expect(marks({ status, people: [...two], tone: "error" })).toEqual([
      "status",
      false,
      false,
      true,
    ]);
    expect(marks({ people: [...lone], tone: "info" })[0]).toBe("face");
    expect(marks({ people: [...two], tone: "info" })).toEqual([
      "dot",
      false,
      false,
      true,
    ]);
    // Beside a bar or a number no face leads; a status takes the number's place.
    expect(marks({ status, people: [...lone] }, "bar")).toEqual([
      undefined,
      false,
      true,
      true,
    ]);
    expect(marks({}, "number")).toEqual([undefined, true, false, false]);
    expect(marks({ status }, "number").slice(0, 2)).toEqual(["status", false]);
  });

  it("takes a part's own tone before its status's, and counts the faces left over", () => {
    expect(partTone({ status: "failed" })).toBe("error");
    expect(partTone({ status: "failed", tone: "warning" })).toBe("warning");
    expect(facePile(["A", "B", "C"])).toEqual({ shown: ["A", "B", "C"], more: 0 });
    expect(facePile(["A", "B", "C", "D"])).toEqual({ shown: ["A", "B"], more: 2 });
  });

  it("sets a figure as large as its room lets it stand on one line", () => {
    expect(figureSize("11°", "", 122, 36)).toBe(36);
    const long = figureSize("¥156,300", "", 122, 36);
    expect(long).toBeLessThan(36);
    expect(figureSize("¥156,300", "", 288, 36)).toBe(36);
    // The type never passes what its place allows, and never leaves the steps.
    expect(figureSize("4", "", 288, 24)).toBe(24);
    expect(figureSize("a sentence that no tile has room for", "", 122, 36)).toBe(15);
    // Tile floor reaches 12pt and supports injected font measurement.
    expect(
      figureSize("a sentence that no tile has room for", "", 122, 36, { minSize: 12 })
    ).toBe(12);
    expect(
      figureSize("12,580", "", 77, 24, {
        minSize: 12,
        measureWidth: (s, px) => s.length * px * 0.62,
      })
    ).toBe(20);
    // Unit uses fixed 4pt gap + fixed 13pt/15pt unit font size.
    expect(figureSize("12,580", "kg", 90, 24, { minSize: 12 })).toBeLessThanOrEqual(20);
  });

  it("draws a micro chart from its marked point and its bars' own starts", () => {
    const labels = ["a", "b", "c"];
    const line = microChart(
      { type: "chart", chart: "line", labels, values: [10, 30, 20], highlight: "b" },
      "small"
    );
    expect(line.mark).toBe(1);
    expect(line.series).toEqual([[0, 1, 0.5]]);
    // Without a named point a line's latest and a bar chart's highest matter.
    expect(
      microChart({ type: "chart", chart: "line", labels, values: [1, 3, 2] }, "large")
        .mark
    ).toBe(2);
    const bars = microChart(
      { type: "chart", chart: "bar", labels, values: [1, 4, 2] },
      "large"
    );
    expect(bars.mark).toBe(1);
    expect(bars.series).toEqual([[0.25, 1, 0.5]]);
    const ranges = microChart(
      { type: "chart", chart: "bar", labels, from: [0, 5, 2], values: [5, 10, 4] },
      "large"
    );
    expect(ranges.starts).toEqual([0, 0.5, 0.2]);
    expect(ranges.series).toEqual([[0.5, 1, 0.4]]);
    // Bars against a goal do not pick a winner.
    expect(
      microChart(
        { type: "chart", chart: "bar", labels, values: [1, 4, 2], max: 8 },
        "large"
      )
    ).toMatchObject({ mark: -1, series: [[0.125, 0.5, 0.25]] });
  });

  it("names every bar only where the names fit the room the chart stands in", () => {
    const labels = ["12/21", "12/22", "12/23", "12/24", "12/25"];
    const every = (room?: number) =>
      microChart(
        { type: "chart", chart: "bar", labels, values: [1, 4, 2, 3, 5] },
        "large",
        room
      ).every;
    expect(every()).toBe(true);
    expect(every(136)).toBe(false);
  });

  it("lays a stack that fills a tile out part by part", () => {
    const [one, two]: ViewNode[] = [
      { type: "text", text: "one" },
      { type: "text", text: "two", when: "$size=large" },
    ];
    const only = (extra: object): ViewNode[] => [
      { type: "stack", children: [one!, two!], when: "$size!=expanded", ...extra },
      { type: "text", text: "opened", when: "$size=expanded" },
    ];
    expect(tileParts(only({}), "large")).toEqual([one, two]);
    // An author's alignment stays, and a part keeps its own condition.
    expect(tileParts(only({ align: "center" }), "large")).toMatchObject([
      { align: "center", children: [one] },
      { align: "center", children: [two], when: "$size=large" },
    ]);
    // One the state may hide is a part of its own.
    const hidden = only({ when: "open" });
    expect(tileParts(hidden, "large")).toBe(hidden);
  });

  it("sets figures on one line only where nothing else stands in their row", () => {
    const figure: ViewNode = { type: "metric", label: "Commits", value: 3 };
    const chart: ViewNode = {
      type: "chart",
      chart: "line",
      labels: ["a"],
      values: [1],
    };
    const captioned: ViewNode = { ...figure, caption: "today" };
    expect(levelFigures([figure, figure], () => true)).toBe(true);
    expect(levelFigures([figure, chart], () => true)).toBe(false);
    expect(levelFigures([figure, chart], (node) => node !== chart)).toBe(true);
    expect(levelFigures([figure, captioned], () => true)).toBe(false);
  });

  it("shares a bar out and leaves the rest of its whole empty", () => {
    const parts = [
      { label: "a", value: 5 },
      { label: "b", value: 2 },
    ];
    expect(segmentShares(parts, 10)).toEqual({ shares: [0.5, 0.2], rest: 0.3 });
    expect(segmentShares(parts).rest).toBe(0);
    // Parts past the whole fill it; nothing at all leaves it empty.
    expect(segmentShares(parts, 5).shares.reduce((a, b) => a + b)).toBeCloseTo(1);
    expect(segmentShares([{ label: "a", value: 0 }]).rest).toBe(1);
  });

  it("runs a gauge from its start to its value", () => {
    // A half round of 100 with a stroke of 10: from the left foot over the top.
    const half = gaugePath("arc", 100, 10, 0.5).end;
    expect(half[0]).toBeCloseTo(50);
    expect(half[1]).toBeCloseTo(5);
    const past = gaugePath("arc", 100, 10, 3).end;
    expect(past[0]).toBeCloseTo(95);
    expect(past[1]).toBeCloseTo(50);
    const ring = gaugePath("ring", 100, 10, 0.5).end;
    expect(ring[0]).toBeCloseTo(50);
    expect(ring[1]).toBeCloseTo(5);
  });

  it("keeps a line for a gauge's ends under its tips, whatever its size", () => {
    for (const [d, w] of [
      [64, 7],
      [92, 10],
      [128, 12],
    ] as const) {
      const tips = gaugePath("ring", d, w, 1).end[1] + w / 2;
      expect(gaugeTall("ring", d, w, true) - tips).toBeGreaterThanOrEqual(16);
    }
    // A tile has no more room for a ring with its ends than for one without.
    expect(gaugeTall("ring", 92, 10, true)).toBeLessThanOrEqual(96);
  });

  it("puts a value under its label once one of them is a sentence", () => {
    expect(stacksValues([{ label: "Flour", value: "200 g" }])).toBe(false);
    expect(
      stacksValues([
        { label: "Flour", value: "200 g" },
        { label: "Then", value: "Walk the lantern-lit lane, then eat near the river." },
      ])
    ).toBe(true);
  });

  it("keeps a filled shape from hiding the words on it", () => {
    const box = {
      type: "rect",
      x: 0,
      y: 0,
      width: 40,
      height: 20,
      fill: true,
    } as const;
    const words = { type: "text", x: 20, y: 12, text: "Pump" } as const;
    expect(liesUnderWords(box, [box, words])).toBe(true);
    expect(liesUnderWords(box, [box, { ...words, x: 60 }])).toBe(false);
    expect(liesUnderWords({ ...box, fill: false }, [box, words])).toBe(false);
  });

  it("handles native refresh actions on Home widget sizes and hides them in chat", () => {
    const res = applyViewAction({ refresh: true }, { a: 1 });
    expect(res).toEqual({ nextState: { a: 1 }, stateChanged: false, refresh: true });

    expect(showsAction({ refresh: true }, "chat")).toBe(false);
    expect(showsAction({ refresh: true }, "large", { canRefresh: false })).toBe(false);
    expect(showsAction({ refresh: true }, "chat", { canRefresh: true })).toBe(true);
    expect(showsAction({ refresh: true }, "small")).toBe(true);
    expect(showsAction({ refresh: true }, "medium")).toBe(true);
    expect(showsAction({ refresh: true }, "large")).toBe(true);
    expect(showsAction({ refresh: true }, "expanded")).toBe(true);
  });
});
