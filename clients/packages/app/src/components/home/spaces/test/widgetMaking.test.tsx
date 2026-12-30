import { installUiClock } from "@comma/ui/clock";
import { createVirtualUiClock } from "@comma/ui/clock/virtual";
import {
  motionWidgetCast,
  motionWidgetGrid,
  writeDocumentReducedMotion,
} from "@comma/ui/tokens";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import type { HomeWidgetSize } from "../widgetGrid";
import { makingStarts, WidgetMaking } from "../widgetMaking";

let clock: ReturnType<typeof createVirtualUiClock>;
let restore: () => void;
let made: WidgetMaking | undefined;
beforeEach(() => {
  clock = createVirtualUiClock();
  restore = installUiClock(clock);
});
afterEach(() => {
  made?.dispose();
  writeDocumentReducedMotion(false);
  restore();
});

const sizes = {
  small: { width: 154, height: 154 },
  medium: { width: 320, height: 154 },
  large: { width: 320, height: 154 },
} as const;

const gradient = {
  // A browser takes nothing but a valid colour; always emit rgba(r, g, b, a).
  addColorStop: (_: number, color: string) =>
    expect(color).toMatch(/^rgba\(\d+, \d+, \d+, [0-9.]+\)$/),
} as unknown as CanvasGradient;

/** One card's grid, and what the last frame of it drew. */
function card(size: HomeWidgetSize = "small", id = "asked", themeColor = "#b6b8bb") {
  let discs: { x: number; y: number; across: number }[] = [];
  let boxes = 0;
  let inked: string | CanvasGradient = themeColor;
  const ink = {
    globalAlpha: 1,
    get fillStyle() {
      return inked;
    },
    // It says a colour back in its own way, and a gradient as it is.
    set fillStyle(style: string | CanvasGradient) {
      inked = typeof style === "string" ? themeColor : style;
    },
    clearRect: () => {
      discs = [];
      boxes = 0;
    },
    arc: (x: number, y: number, radius: number) =>
      discs.push({ x, y, across: 2 * radius }),
    fillRect: () => {
      boxes += 1;
    },
    createLinearGradient: () => gradient,
    createRadialGradient: () => gradient,
    ...Object.fromEntries(
      ["setTransform", "beginPath", "fill", "save", "restore", "translate"]
        .concat(["rotate", "roundRect", "stroke"])
        .map((name) => [name, () => {}])
    ),
  } as unknown as CanvasRenderingContext2D;
  const canvas = document.createElement("canvas");
  Object.defineProperties(canvas, {
    clientWidth: { value: sizes[size].width },
    clientHeight: { value: sizes[size].height },
  });
  const lift = document.createElement("div");
  const page = document.createElement("div");
  const lines = document.createElementNS("http://www.w3.org/2000/svg", "svg");
  const making = new WidgetMaking({ canvas, lift, lines, page: () => [page] }, ink, id);
  making.resize(size);
  made = making;
  return {
    making,
    lift,
    page,
    lights: () => discs.filter(({ across }) => across > 3.2 && across < 4.6),
    drawn: () => discs.length + boxes,
  };
}
type Lights = ReturnType<ReturnType<typeof card>["lights"]>;

const furthest = (before: Lights, now: Lights) =>
  Math.max(...now.map(({ x, y }, i) => Math.hypot(x - before[i]!.x, y - before[i]!.y)));
/** How far `at` is from the nearest line of a grid of such cells. */
const off = (at: number, cell: number) => Math.abs(at - Math.round(at / cell) * cell);
const nearest = (before: Lights, x: number, y: number) =>
  Math.min(...before.map((was) => Math.hypot(x - was.x, y - was.y)));

describe("a widget being made", () => {
  it.each(["small", "large"] as const)(
    "draws along a %s grid's lines all the way round, and no light jumps",
    (size) => {
      const { lights } = card(size);
      const { columns, scenes } =
        motionWidgetGrid[size === "small" ? "regular" : "large"];
      const { height, width } = sizes[size];
      let before = lights();
      expect(before).toHaveLength(2 * scenes[0].length);
      const frames = (motionWidgetGrid.beat * motionWidgetGrid.scene * 3 * 60) / 1000;
      for (let i = 0; i < frames; i += 1) {
        clock.advanceFrames(1);
        const now = lights();
        for (const { x, y } of now) {
          expect(
            Math.min(off(x, width / columns), off(y, height / motionWidgetGrid.rows))
          ).toBeLessThan(1);
          // The lights a scene ends with are the next one's, in an order of its own.
          expect(nearest(before, x, y)).toBeLessThan(34);
        }
        before = now;
      }
    }
  );

  it.each([8, 82, 133, 207, 284])(
    "lands its page from wherever its lights are, %i frames on",
    (frames) => {
      const { drawn, lift, lights, making, page } = card();
      clock.advanceFrames(frames);
      let before = lights();
      making.land();
      // The moment it lands nothing of what is drawn is another.
      expect(furthest(before, lights())).toBeLessThan(4);
      expect(page.style.opacity).toBe("0");
      expect(lift.style.transform).toBe("scale(1)");
      for (let i = 0; i < 16; i += 1) {
        clock.advanceFrames(1);
        const now = lights();
        expect(now).toHaveLength(before.length);
        expect(furthest(before, now)).toBeLessThan(i < 3 ? 12 : 36);
        before = now;
      }
      for (const { x, y } of before)
        expect(Math.hypot(x - before[0]!.x, y - before[0]!.y)).toBeLessThan(1);
      clock.advanceFrames(Math.ceil((motionWidgetCast.duration * 60) / 1000));
      expect(drawn()).toBe(0);
      expect(lift.style.transform).toBe("");
      expect(page.style.opacity).toBe("");
      expect(clock.pending()).toBe(0);
    }
  );

  it("stands still where motion is reduced, and its page takes its place at once", () => {
    writeDocumentReducedMotion(true);
    const { drawn, lift, lights, making, page } = card();
    clock.advance(50);
    expect(clock.pending()).toBe(0);
    expect(drawn()).toBeGreaterThan(lights().length);
    making.land();
    expect(drawn()).toBe(0);
    expect(lift.style.transform).toBe("");
    expect(page.style.opacity).toBe("");
  });

  it("stands two cards apart from each other", () => {
    const starts = ["a1", "a2", "a3", "a4"].map((id) =>
      JSON.stringify(makingStarts(id))
    );
    expect(new Set(starts).size).toBe(starts.length);
  });

  it.each(["rgba(182, 184, 187, 0.64)", "color(srgb 0.71 0.72 0.73 / 0.64)"])(
    "lands cleanly with translucent or wide-gamut theme color %s",
    (themeColor) => {
      const { drawn, lift, making, page } = card("small", "translucent", themeColor);
      clock.advanceFrames(24);
      making.land();
      for (
        let i = 0;
        i < Math.ceil((motionWidgetCast.duration * 60) / 1000) + 2;
        i += 1
      )
        clock.advanceFrames(1);
      expect(drawn()).toBe(0);
      expect(lift.style.transform).toBe("");
      expect(page.style.opacity).toBe("");
      expect(page.style.filter).toBe("");
      expect(clock.pending()).toBe(0);
    }
  );
});
