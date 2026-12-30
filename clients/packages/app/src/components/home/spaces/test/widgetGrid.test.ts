import { describe, expect, it } from "vitest";
import {
  dragWidgetRows,
  homeWidgetSizes,
  insertWidget,
  layoutWidgets,
  moveWidget,
  removeWidget,
  resizeWidget,
  stepWidget,
  trailingWidgetSlot,
  widgetMaxHeight,
  widgetMinFullHeight,
  widgetPlaces,
  widgetRows,
  widgetSizeIn,
  widgetUnder,
  type WidgetRow,
} from "../widgetGrid";

/** "a+b L:c": rows, a Regular one bare. */
const read = (text: string): readonly WidgetRow[] =>
  text
    .split(" ")
    .filter(Boolean)
    .map((row) =>
      row.split("+").map((name) => {
        if (name.startsWith("L:")) return { id: name.slice(2), size: "large" as const };
        if (name.startsWith("M:"))
          return { id: name.slice(2), size: "medium" as const };
        return { id: name, size: "small" as const };
      })
    );
const write = (rows: readonly WidgetRow[]) =>
  rows
    .map((row) =>
      row
        .map(
          ({ id, size }) =>
            `${size === "large" ? "L:" : size === "medium" ? "M:" : ""}${id}`
        )
        .join("+")
    )
    .join(" ");

/** The same sequence on every run (Park–Miller). */
function sequence(seed: number) {
  let state = seed;
  return (below: number) => {
    state = (state * 48271) % 2147483647;
    return state % below;
  };
}

/** What is wrong with these rows, for the widgets there should be. */
function faultsOf(rows: readonly WidgetRow[], ids: ReadonlySet<string>): string[] {
  const faults: string[] = [];
  const found = rows.flat().map((place) => place.id);
  if (found.length !== ids.size || found.some((id) => !ids.has(id)))
    faults.push("lost or doubled a widget");
  if (rows.filter((row) => row.length === 1 && row[0]!.size === "small").length > 1)
    faults.push("two Regular widgets by themselves");
  let bottom = 0;
  const { rects } = layoutWidgets(rows, 320);
  for (const row of rows) {
    const [left, right] = row.map((place) => rects.get(place.id)!);
    if (left!.y !== bottom) faults.push("a row out of place");
    if (right && (right.y !== left!.y || right.x < left!.x + left!.width))
      faults.push("two widgets overlap");
    bottom += left!.height + 12;
  }
  return faults;
}

describe("widget rows", () => {
  it("reads back what it stores", () => {
    for (const text of ["", "a", "a+b", "a L:b c+d", "L:a L:b c+d e"])
      expect(write(widgetRows(widgetPlaces(read(text))))).toBe(text);
  });

  it("keeps at most one Regular widget by itself", () => {
    expect(write(widgetRows(widgetPlaces(read("a L:b c L:d e"))))).toBe(
      "a+c L:b L:d e"
    );
  });

  it("trades two Regular widgets, and only them", () => {
    expect(write(moveWidget(read("a+b L:c d+e"), "a", "e"))).toBe("e+b L:c d+a");
    expect(write(moveWidget(read("a+b"), "a", "b"))).toBe("b+a");
  });

  it("trades whole rows for every other drop", () => {
    expect(write(moveWidget(read("a+b L:c L:d"), "a", "c"))).toBe("L:c a+b L:d");
    expect(write(moveWidget(read("L:c L:d a"), "d", "c"))).toBe("L:d L:c a");
    expect(write(moveWidget(read("a b+c"), "a", "a"))).toBe("a b+c");
  });

  it("gives a grown widget its row and closes up the ones it leaves", () => {
    expect(write(resizeWidget(read("a+b c"), "a", "large"))).toBe("L:a b+c");
    expect(write(resizeWidget(read("a L:b"), "b", "small"))).toBe("b+a");
    expect(write(removeWidget(read("a+b L:c d"), "a"))).toBe("b+d L:c");
  });

  it("puts a new widget on top", () => {
    expect(write(insertWidget(read("a+b"), { id: "n", size: "large" }))).toBe(
      "L:n a+b"
    );
    expect(write(insertWidget(read("L:a b"), { id: "n", size: "small" }))).toBe(
      "n+b L:a"
    );
  });

  it("steps by key, and stays where nothing is that way", () => {
    const rows = read("a+b L:c d");
    expect(write(stepWidget(rows, "a", "right"))).toBe("b+a L:c d");
    expect(write(stepWidget(rows, "a", "down"))).toBe("L:c a+b d");
    expect(write(stepWidget(rows, "d", "up"))).toBe("a+b d L:c");
    for (const [id, step] of [
      ["a", "left"],
      ["b", "right"],
      ["b", "up"],
      ["d", "down"],
    ] as const)
      expect(stepWidget(rows, id, step)).toBe(rows);
  });
});

describe("widget places", () => {
  it("lays out Small (1x1), Medium, and Large with bounded hybrid responsive geometry", () => {
    const contents = new Map([
      ["c", 90],
      ["d", 210],
    ]);
    const { height, rects } = layoutWidgets(read("a+b M:c L:d"), 320, contents);
    expect(rects.get("a")).toEqual({ x: 0, y: 0, width: 154, height: 154 });
    expect(rects.get("b")).toEqual({ x: 166, y: 0, width: 154, height: 154 });
    expect(rects.get("c")).toEqual({ x: 0, y: 166, width: 320, height: 104 });
    expect(rects.get("d")).toEqual({ x: 0, y: 282, width: 320, height: 210 });
    expect(height).toBe(492);
    expect(layoutWidgets([], 320).height).toBe(0);
  });

  it("matches Pion bounded responsive height across narrow, normal, and wide rails", () => {
    expect(widgetMinFullHeight).toBe(104);
    // Narrow rail (260px, cell = 124)
    expect(widgetSizeIn("small", 260)).toEqual({ width: 124, height: 140 });
    expect(widgetSizeIn("medium", 260, 0)).toEqual({ width: 260, height: 154 });
    expect(widgetSizeIn("medium", 260, 80)).toEqual({ width: 260, height: 104 });
    expect(widgetSizeIn("medium", 260, 220)).toEqual({ width: 260, height: 154 });
    expect(widgetSizeIn("large", 260, 0)).toEqual({ width: 260, height: 154 });
    expect(widgetSizeIn("large", 260, 128)).toEqual({ width: 260, height: 128 });
    expect(widgetSizeIn("large", 260, 500)).toEqual({ width: 260, height: 280 });

    // Normal rail (320px, cell = 154)
    expect(widgetSizeIn("small", 320, 500)).toEqual({ width: 154, height: 154 });
    expect(widgetSizeIn("medium", 320, 124)).toEqual({ width: 320, height: 124 });
    expect(widgetSizeIn("large", 320, 0)).toEqual({ width: 320, height: 154 });
    expect(widgetSizeIn("large", 320, 128)).toEqual({ width: 320, height: 128 });
    expect(widgetSizeIn("large", 320, 260)).toEqual({ width: 320, height: 260 });
    expect(widgetSizeIn("large", 320, 600)).toEqual({ width: 320, height: 320 });

    // Wide rail (460px, cell = 224)
    expect(widgetMaxHeight("small", 460)).toBe(176);
    expect(widgetMaxHeight("medium", 460)).toBe(188);
    expect(widgetMaxHeight("large", 460)).toBe(380);
    expect(widgetSizeIn("small", 460, 0)).toEqual({ width: 224, height: 176 });
    expect(widgetSizeIn("medium", 460, 250)).toEqual({ width: 460, height: 188 });
    expect(widgetSizeIn("large", 460, 0)).toEqual({ width: 460, height: 188 });
    expect(widgetSizeIn("large", 460, 500)).toEqual({ width: 460, height: 380 });
  });

  it("is over a widget only near its middle", () => {
    const layout = layoutWidgets(read("a+b L:c"), 320);
    expect(widgetUnder(layout, "a", { x: 243, y: 77 })).toBe("b");
    expect(widgetUnder(layout, "a", { x: 77, y: 77 })).toBeUndefined();
    expect(widgetUnder(layout, "a", { x: 172, y: 77 })).toBeUndefined();
    expect(widgetUnder(layout, "a", { x: 160, y: 243 })).toBe("c");
  });

  it("loses and overlaps nothing over a long run of moves", () => {
    const next = sequence(20261227);
    let rows: readonly WidgetRow[] = [];
    const ids = new Set<string>();
    const faults: string[] = [];
    for (let turn = 0; turn < 12_000; turn += 1) {
      const known = [...ids];
      const some = () => known[next(known.length)]!;
      const size = homeWidgetSizes[next(3)]!;
      const act = known.length < 3 ? 0 : next(known.length > 24 ? 10 : 12);
      const before = rows;
      if (act === 0 || act > 10) {
        const id = `w${turn}`;
        ids.add(id);
        rows = insertWidget(rows, { id, size });
      } else if (act < 6) {
        rows = moveWidget(rows, some(), some());
        // A move leaves every row but two as it was.
        if (rows.filter((row, index) => row !== before[index]).length > 2)
          faults.push(`turn ${turn}: moved more than two rows`);
      } else if (act < 9) rows = resizeWidget(rows, some(), size);
      else {
        const id = some();
        ids.delete(id);
        rows = removeWidget(rows, id);
      }
      faults.push(...faultsOf(rows, ids).map((fault) => `turn ${turn}: ${fault}`));
    }
    expect(faults).toEqual([]);
  });
});

describe("widget drag reorder solver", () => {
  it("inserts a Large card grabbed on the right half cleanly below and above a lone Regular card", () => {
    const contents = new Map([["a", 300]]);
    const rows0 = read("L:a b");
    const rows1 = dragWidgetRows(rows0, 320, contents, "a", 60, 100);
    expect(write(rows1)).toBe("b L:a");
    for (const dy of [-12, -4, 0, 4, 12]) {
      expect(write(dragWidgetRows(rows1, 320, contents, "a", 60, 100 + dy))).toBe(
        "b L:a"
      );
    }
    const rows2 = dragWidgetRows(rows1, 320, contents, "a", 80, 65);
    expect(write(rows2)).toBe("L:a b");
    for (const dy of [-12, 0, 12]) {
      expect(write(dragWidgetRows(rows2, 320, contents, "a", 80, 65 + dy))).toBe(
        "L:a b"
      );
    }
  });

  it("swaps Large and Medium cards cleanly with zero bounce-back oscillation", () => {
    const contents = new Map<string, number>([
      ["a", 240],
      ["b", 240],
      ["c", 300],
      ["d", 120],
    ]);
    const rows0 = read("L:a L:b");
    // span = 240 + 12 = 252, half = 126, hysteresis = 20.16 -> down threshold = 146.16, up threshold = 105.84
    expect(write(dragWidgetRows(rows0, 320, contents, "a", 0, 140))).toBe("L:a L:b");
    const rows1 = dragWidgetRows(rows0, 320, contents, "a", 0, 150);
    expect(write(rows1)).toBe("L:b L:a");
    for (const py of [150, 145, 130, 115, 155]) {
      expect(write(dragWidgetRows(rows1, 320, contents, "a", 0, py))).toBe("L:b L:a");
    }
    expect(write(dragWidgetRows(rows1, 320, contents, "a", 0, 100))).toBe("L:a L:b");

    // Unequal heights: tall Large (300) vs compact responsive Medium (120).
    const u0 = read("L:c M:d");
    const u1 = dragWidgetRows(u0, 320, contents, "c", 0, 80);
    expect(write(u1)).toBe("M:d L:c");
    expect(write(dragWidgetRows(u1, 320, contents, "c", 0, 75))).toBe("M:d L:c");
    expect(write(dragWidgetRows(u1, 320, contents, "c", 0, 50))).toBe("L:c M:d");
  });

  it("steps smoothly through Large + Regular + Large top -> middle -> bottom -> top", () => {
    const contents = new Map([
      ["a", 240],
      ["c", 240],
    ]);
    let rows = read("L:a b L:c");
    let sawMiddle = false;
    let sawBottom = false;
    for (let step = 0; step <= 52; step += 1) {
      const py = step * 10;
      rows = dragWidgetRows(rows, 320, contents, "a", 40, py);
      const s = write(rows);
      if (s === "b L:a L:c") sawMiddle = true;
      else if (s === "b L:c L:a") sawBottom = true;
      expect(s).not.toBe("L:c b L:a");
    }
    expect(sawMiddle).toBe(true);
    expect(sawBottom).toBe(true);
    expect(write(rows)).toBe("b L:c L:a");

    let sawMiddleUp = false;
    for (let step = 52; step >= 0; step -= 1) {
      rows = dragWidgetRows(rows, 320, contents, "a", 40, step * 10);
      if (write(rows) === "b L:a L:c") sawMiddleUp = true;
    }
    expect(sawMiddleUp).toBe(true);
    expect(write(rows)).toBe("L:a b L:c");

    // Single fast jump from top straight to bottom preserves relative order of b and L:c.
    expect(write(dragWidgetRows(read("L:a b L:c"), 320, contents, "a", 40, 480))).toBe(
      "b L:c L:a"
    );
  });

  it("handles Regular <-> Regular horizontal, cross-row, diagonal, and Regular <-> Large", () => {
    const contents = new Map([["c", 240]]);
    const r0 = read("a+b L:c d+e");
    const r1 = dragWidgetRows(r0, 320, contents, "a", 100, 0);
    expect(write(r1)).toBe("b+a L:c d+e");
    expect(write(dragWidgetRows(r1, 320, contents, "a", 95, 0))).toBe("b+a L:c d+e");
    expect(write(dragWidgetRows(r1, 320, contents, "a", 65, 0))).toBe("a+b L:c d+e");

    const r2 = dragWidgetRows(r0, 320, contents, "a", 0, 195);
    expect(write(r2)).toBe("L:c a+b d+e");
    expect(write(dragWidgetRows(r2, 320, contents, "a", 0, 185))).toBe("L:c a+b d+e");

    const r3 = dragWidgetRows(r2, 320, contents, "a", 0, 440);
    expect(write(r3)).toBe("L:c d+b a+e");

    const diag = dragWidgetRows(read("a+b c+d"), 320, contents, "a", 120, 120);
    expect(write(diag)).toBe("d+b c+a");
    expect(write(dragWidgetRows(diag, 320, contents, "a", 120, 120))).toBe("d+b c+a");
  });
});

describe("trailingWidgetSlot", () => {
  it("places the trailing 1x1 New widget slot cleanly without mutating rows or rects", () => {
    const width = 328; // side = 158, gap = 12
    const emptyRows = read("");
    const emptyLayout = layoutWidgets(emptyRows, width);
    expect(trailingWidgetSlot(emptyRows, emptyLayout, width)).toEqual({
      rect: { x: 0, y: 0, width: 158, height: 158 },
      height: 158,
    });
    expect(emptyLayout.rects.size).toBe(0);

    // 1 regular widget -> right column of row 0
    const oneRows = read("a");
    const oneLayout = layoutWidgets(oneRows, width);
    expect(trailingWidgetSlot(oneRows, oneLayout, width)).toEqual({
      rect: { x: 170, y: 0, width: 158, height: 158 },
      height: 158,
    });

    // 2 regular widgets -> next row left
    const twoRows = read("a+b");
    const twoLayout = layoutWidgets(twoRows, width);
    expect(trailingWidgetSlot(twoRows, twoLayout, width)).toEqual({
      rect: { x: 0, y: 170, width: 158, height: 158 },
      height: 328,
    });

    // 1 large (cold unmeasured = max_medium = 158) + 1 small -> right column of row 1
    const mixedRows = read("L:a b");
    const mixedLayout = layoutWidgets(mixedRows, width, new Map([["a", 220]]));
    expect(trailingWidgetSlot(mixedRows, mixedLayout, width)).toEqual({
      rect: { x: 170, y: 232, width: 158, height: 158 },
      height: 390,
    });

    // 1 medium + 1 small -> right column of row 1
    const medRows = read("M:a b");
    const medLayout = layoutWidgets(medRows, width);
    expect(trailingWidgetSlot(medRows, medLayout, width)).toEqual({
      rect: { x: 170, y: 170, width: 158, height: 158 },
      height: 328,
    });

    // 64 regular widgets (32 full rows) -> row 32 left
    const many = widgetRows(
      Array.from({ length: 64 }, (_, i) => ({
        id: `w${i}`,
        size: "small" as const,
        beside: i % 2 === 1,
      }))
    );
    const manyLayout = layoutWidgets(many, width);
    const slot64 = trailingWidgetSlot(many, manyLayout, width);
    expect(slot64.rect).toEqual({
      x: 0,
      y: manyLayout.height + 12,
      width: 158,
      height: 158,
    });
    expect(manyLayout.rects.size).toBe(64);
  });
});
