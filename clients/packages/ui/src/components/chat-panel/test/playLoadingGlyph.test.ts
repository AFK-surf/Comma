import { describe, expect, it } from "vitest";
import { playLoadingPath } from "../playLoadingGlyph";

/** Its contours, each the points it is told in. */
const contours = (path: string) =>
  path
    .split("Z")
    .filter(Boolean)
    .map((contour) =>
      contour
        .split(/[ML]/)
        .filter(Boolean)
        .map((point) => point.split(" ").map(Number) as [number, number])
    );

/** The area a contour encloses, below zero the other way round. */
const area = (points: [number, number][]) =>
  points.reduce((sum, [x, y], index) => {
    const [nextX, nextY] = points[(index + 1) % points.length]!;
    return sum + (x * nextY - nextX * y) / 2;
  }, 0);

const ink = (open: number, turn: number) =>
  contours(playLoadingPath(open, turn)).reduce((sum, points) => sum + area(points), 0);

describe("the play triangle that opens into the loading ring", () => {
  it("is the triangle at rest, whichever way the ring would stand", () => {
    const [triangle, ...others] = contours(playLoadingPath(0, 0));
    expect(others).toEqual([]);
    const xs = triangle!.map(([x]) => x);
    const ys = triangle!.map(([, y]) => y);
    // The box of the product's Play glyph.
    expect(Math.min(...xs)).toBeCloseTo(3, 0);
    expect(Math.max(...xs)).toBeCloseTo(21, 0);
    expect(Math.min(...ys)).toBeCloseTo(2.2, 0);
    expect(Math.max(...ys)).toBeCloseTo(21.8, 0);
    expect(playLoadingPath(0, 0.4)).toBe(playLoadingPath(0, 0));
  });

  it("is a ring with a cut and three dots once open", () => {
    const [line, ...dots] = contours(playLoadingPath(1, 0));
    expect(dots).toHaveLength(3);
    for (const [x, y] of line!) {
      const reach = Math.hypot(x - 12, y - 12);
      expect(reach).toBeGreaterThan(8.55);
      expect(reach).toBeLessThan(10.42);
    }
    // The dots stand in the cut, up and to the left of the middle.
    for (const dot of dots) for (const [x] of dot) expect(x).toBeLessThan(9);
  });

  it("goes from one to the other without a jump, forwards and backwards", () => {
    let before = ink(0, 0);
    for (let step = 1; step <= 360; step += 1) {
      const now = ink(step / 360, step / 1000);
      expect(Math.abs(now - before)).toBeLessThan(4);
      before = now;
    }
  });

  // Pion draws the same: `comma_ui` `play_loading_test.pion` holds these numbers too.
  it("is the shape both clients draw", () => {
    const points = [0, 0.3, 0.6, 1].map((open) => {
      const shape = contours(playLoadingPath(open, 0.25));
      return [shape.length, shape[0]![30]!, Number(ink(open, 0.25).toFixed(1))];
    });
    expect(points).toEqual([
      [1, [21.027, 12], 240.4],
      [2, [21.563, 12], 256.9],
      [1, [13.064, 22.203], 128.8],
      [4, [17.195, 20.998], 85.9],
    ]);
  });
});
