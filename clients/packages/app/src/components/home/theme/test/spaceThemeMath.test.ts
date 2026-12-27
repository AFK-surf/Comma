import { hexToOklch } from "@comma/ui/tokens";
import { describe, expect, it } from "vitest";

import vectors from "../../../../../../../shared/space-theme-vectors.json";

import {
  addPoint,
  beginLinkedDrag,
  decodeSpaceTheme,
  deriveSpaceChromeTokens,
  encodeSpaceTheme,
  fromPolar,
  harmonyOf,
  moveAlone,
  moveLinked,
  overshoot,
  placeSpaceThemePanel,
  plainSpaceTheme,
  pointUnder,
  presetOf,
  removePoint,
  spaceChromeOf,
  spaceThemeModes,
  spaceThemePresets,
  toPolar,
  wheelColorAt,
  withPreset,
  wrapRadians,
  type SpaceAppearance,
  type SpaceChromeTokens,
  type SpaceTheme,
  type SpaceThemePoint,
} from "../spaceThemeMath";

const DEGREE = Math.PI / 180;
const at = (degrees: number, radius: number) => fromPolar(degrees * DEGREE, radius);
const degreesOf = (point: SpaceThemePoint) => toPolar(point.x, point.y).angle / DEGREE;
const radiusOf = (point: SpaceThemePoint) => toPolar(point.x, point.y).radius;
const apart = (a: number, b: number) =>
  Math.abs(wrapRadians((a - b) * DEGREE)) / DEGREE;
const three = [at(20, 0.6), at(170, 0.45), at(230, 0.3)];

/** Drags point `index` along the polar places in small steps, as a pointer does. */
const dragAlong = (
  points: readonly SpaceThemePoint[],
  index: number,
  path: readonly { x: number; y: number }[]
) => {
  let drag = beginLinkedDrag(points, index);
  let current = points;
  const frames = [current];
  for (const to of path) {
    ({ points: current, drag } = moveLinked(current, drag, to.x, to.y));
    frames.push(current);
  }
  return { points: current, frames };
};
const arcPath = (from: number, to: number, radius: number, steps = 60) =>
  Array.from({ length: steps }, (_, i) =>
    fromPolar((from + ((to - from) * (i + 1)) / steps) * DEGREE, radius)
  );
const linePath = (
  from: { x: number; y: number },
  to: { x: number; y: number },
  steps = 60
) =>
  Array.from({ length: steps }, (_, i) => ({
    x: from.x + ((to.x - from.x) * (i + 1)) / steps,
    y: from.y + ((to.y - from.y) * (i + 1)) / steps,
  }));

describe("the linked drag", () => {
  it.each([0, 1, 2])(
    "turns all three by the same angle when point %i turns",
    (held) => {
      const from = degreesOf(three[held]!);
      const { frames } = dragAlong(
        three,
        held,
        arcPath(from, from + 200, radiusOf(three[held]!))
      );
      for (const frame of frames.slice(1)) {
        const turned = degreesOf(frame[held]!) - from;
        frame.forEach((point, index) => {
          expect(
            apart(degreesOf(point) - degreesOf(three[index]!), turned)
          ).toBeLessThan(1e-6);
          expect(radiusOf(point)).toBeCloseTo(radiusOf(three[index]!), 9);
        });
      }
    }
  );

  it("moves the others in and out in proportion, keeping their angles", () => {
    const { points } = dragAlong(
      three,
      0,
      linePath(three[0]!, fromPolar(20 * DEGREE, 0.3))
    );
    expect(radiusOf(points[1]!)).toBeCloseTo(0.225, 9);
    expect(radiusOf(points[2]!)).toBeCloseTo(0.15, 9);
    expect(degreesOf(points[1]!)).toBeCloseTo(170, 6);
    expect(apart(degreesOf(points[2]!), 230)).toBeLessThan(1e-6);
  });

  it("comes back to where it started when the pointer does", () => {
    const { points } = dragAlong(three, 1, [
      ...arcPath(170, 80, 0.45),
      ...arcPath(80, 170, 0.45),
    ]);
    points.forEach((point, index) => {
      expect(point.x).toBeCloseTo(three[index]!.x, 9);
      expect(point.y).toBeCloseTo(three[index]!.y, 9);
    });
  });

  it("never throws a point across the wheel as the held one crosses the middle", () => {
    const { frames, points } = dragAlong(
      three,
      0,
      linePath(three[0]!, fromPolar(201 * DEGREE, 0.6), 120)
    );
    for (let index = 1; index < frames.length; index += 1) {
      const travel = Math.hypot(
        frames[index]![0]!.x - frames[index - 1]![0]!.x,
        frames[index]![0]!.y - frames[index - 1]![0]!.y
      );
      frames[index]!.forEach((point, other) => {
        const before = frames[index - 1]![other]!;
        expect(Math.hypot(point.x - before.x, point.y - before.y)).toBeLessThanOrEqual(
          travel * 12
        );
      });
    }
    // Past the middle they have caught up with their angles again.
    const held = degreesOf(points[0]!);
    expect(apart(degreesOf(points[1]!) - held, 150)).toBeLessThan(1e-6);
    expect(apart(degreesOf(points[2]!) - held, 210)).toBeLessThan(1e-6);
  });

  it("keeps every point on the wheel for a pointer far outside it", () => {
    const { frames } = dragAlong(three, 2, [
      { x: 6, y: -4 },
      { x: -9, y: 0.5 },
      { x: 0.5, y: 40 },
    ]);
    for (const point of frames.flat()) {
      expect(Math.hypot((point.x - 0.5) * 2, (point.y - 0.5) * 2)).toBeLessThanOrEqual(
        1 + 1e-9
      );
    }
    expect(radiusOf(frames.at(-1)![2]!)).toBeCloseTo(1, 9);
  });

  it("gives points resting on the middle an angle to leave it by", () => {
    const center = { x: 0.5, y: 0.5 };
    const { points } = dragAlong(
      [center, center],
      0,
      linePath(center, fromPolar(0, 0.5), 200)
    );
    expect(apart(degreesOf(points[1]!), 180)).toBeLessThan(1e-6);
    expect(radiusOf(points[1]!)).toBeCloseTo(0.5, 9);
  });

  it("remembers the harmony of a drag that ended on the middle", () => {
    const harmony = harmonyOf(three);
    const { points: resting } = dragAlong(
      three,
      0,
      linePath(three[0]!, { x: 0.5, y: 0.5 })
    );
    let drag = beginLinkedDrag(resting, 0, harmony);
    let points: readonly SpaceThemePoint[] = resting;
    for (const to of linePath({ x: 0.5, y: 0.5 }, fromPolar(90 * DEGREE, 0.6), 120))
      ({ points, drag } = moveLinked(points, drag, to.x, to.y));
    expect(apart(degreesOf(points[1]!), 240)).toBeLessThan(1e-6);
    expect(apart(degreesOf(points[2]!), 300)).toBeLessThan(1e-6);
  });

  it("does nothing for a pointer that has not moved", () => {
    const drag = beginLinkedDrag(three, 0);
    expect(moveLinked(three, drag, three[0]!.x, three[0]!.y).points).toBe(three);
  });

  it("moves only the held point when asked to", () => {
    const moved = moveAlone(three, 1, 0.5, 0.9);
    expect(moved[0]).toBe(three[0]);
    expect(moved[2]).toBe(three[2]);
    expect(moved[1]).toEqual({ x: 0.5, y: 0.9 });
  });
});

describe("picking a point up", () => {
  const radii = { first: 22, rest: 13, reach: 26 };
  it("takes the one on top, then the nearest within reach, then none", () => {
    const centers = [
      { x: 100, y: 100 },
      { x: 118, y: 100 },
      { x: 200, y: 100 },
    ];
    expect(pointUnder(centers, 116, 100, radii)).toBe(0);
    expect(pointUnder(centers, 128, 100, radii)).toBe(1);
    expect(pointUnder(centers, 180, 100, radii)).toBe(2);
    expect(pointUnder(centers, 160, 200, radii)).toBe(-1);
  });
});

describe("one to three points", () => {
  const one: SpaceTheme = { ...plainSpaceTheme, points: [at(30, 0.6)] };

  it("adds the second opposite and the third to split opposite", () => {
    const two = addPoint(one);
    expect(two.points[0]).toBe(one.points[0]);
    expect(apart(degreesOf(two.points[1]!), 210)).toBeLessThan(1e-6);
    const full = addPoint(two);
    expect(full.points).toHaveLength(3);
    expect(apart(degreesOf(full.points[1]!), 180)).toBeLessThan(1e-6);
    expect(apart(degreesOf(full.points[2]!), 240)).toBeLessThan(1e-6);
    full.points.forEach((point) => expect(radiusOf(point)).toBeCloseTo(0.6, 9));
    expect(addPoint(full)).toBe(full);
  });

  it("puts the partners of a pale point where they can be seen", () => {
    const two = addPoint({ ...one, points: [at(0, 0.02)] });
    expect(radiusOf(two.points[1]!)).toBeCloseTo(0.45, 9);
  });

  it("always keeps one", () => {
    const full = addPoint(addPoint(one));
    const two = removePoint(full);
    expect(two.points).toHaveLength(2);
    expect(apart(degreesOf(two.points[1]!), 210)).toBeLessThan(1e-6);
    const last = removePoint(two);
    expect(last.points).toEqual(one.points);
    expect(removePoint(last)).toBe(last);
  });

  it("takes off the one named and keeps the rest's order", () => {
    const full = addPoint(addPoint(one));
    expect(removePoint(full, 1).points[0]).toBe(full.points[0]);
    expect(removePoint(full, 0).points[0]).toBe(full.points[1]);
    expect(removePoint(full, 7)).toBe(full);
  });

  it("gives Plain its first", () => {
    const first = addPoint(plainSpaceTheme);
    expect(first.points).toHaveLength(1);
    expect(removePoint(plainSpaceTheme)).toBe(plainSpaceTheme);
  });

  it("has no preset with a color hidden under another", () => {
    // On the 96px wheel the first color is 28px wide and lies on top; the others are 20px.
    for (const { name, points } of spaceThemePresets)
      points.forEach((point, index) =>
        points.slice(0, index).forEach((other, before) => {
          const distance = Math.hypot(point.x - other.x, point.y - other.y) * 2 * 96;
          expect(distance, name).toBeGreaterThan(before === 0 ? 24 : 20);
        })
      );
  });

  it("takes a preset's colors, strength and grain, and knows it until a color moves", () => {
    const names = new Set(
      spaceThemePresets.map(({ name, points }) => {
        expect(presetOf(points)).toBe(name);
        return presetOf(points.map(({ x, y }) => ({ x: x + 0.01, y })));
      })
    );
    // Moved ones are none of them; Plain has nothing to move.
    expect([...names].toSorted()).toEqual([null, "plain"]);
    const dark: SpaceTheme = { ...plainSpaceTheme, mode: "dark", points: [at(3, 1)] };
    const [plain, preset] = spaceThemePresets;
    const { points, intensity, grain } = preset!;
    expect(withPreset(dark, preset!)).toEqual({
      mode: "dark",
      points,
      intensity,
      grain,
    });
    expect(withPreset(dark, plain!)).toEqual({ ...plainSpaceTheme, mode: "dark" });
  });
});

describe("the wire", () => {
  it("reads back what it wrote", () => {
    for (const { points } of spaceThemePresets) {
      const theme: SpaceTheme = {
        mode: "dark",
        points,
        intensity: 0.65432,
        grain: 0.12345,
      };
      const wire = encodeSpaceTheme(theme);
      const read = decodeSpaceTheme(JSON.parse(JSON.stringify(wire)));
      expect(read).toEqual(wire);
      expect(encodeSpaceTheme(read)).toEqual(wire);
      expect(read).toMatchObject({ mode: "dark", intensity: 0.654, grain: 0.123 });
    }
  });

  it("brings what is out of range in, and leaves out what is not a point", () => {
    expect(
      decodeSpaceTheme({
        mode: "sepia",
        points: [
          { x: 9, y: 0.5 },
          { x: "1", y: 0 },
          null,
          { x: 0.5, y: 0.5 },
          { x: 0.5, y: 0.25 },
          { x: 0.1, y: 0.5 },
        ],
        intensity: -3,
        grain: 7,
      })
    ).toEqual({
      mode: "auto",
      points: [
        { x: 1, y: 0.5 },
        { x: 0.5, y: 0.5 },
        { x: 0.5, y: 0.25 },
      ],
      intensity: 0,
      grain: 1,
    });
    for (const broken of [null, 3, {}, { points: 4 }])
      expect(decodeSpaceTheme(broken)).toEqual(plainSpaceTheme);
  });
});

/* A browser's own arithmetic, kept apart from the module's. */
type Pixel = readonly [number, number, number];
const bytesOf = (color: string) =>
  [1, 3, 5, 7].map(
    (from) => Number.parseInt(color.slice(from, from + 2) || "ff", 16) / 255
  );
const over = (under: Pixel, color: string, share = 1): Pixel => {
  const [r, g, b, alpha] = bytesOf(color) as [number, number, number, number];
  const mixed = (from: number, to: number) => from + (to - from) * alpha * share;
  return [mixed(under[0], r), mixed(under[1], g), mixed(under[2], b)];
};
const inked = (surface: Pixel, ink: string) => contrastOf(over(surface, ink), surface);
const opaque = (color: string) => over([0, 0, 0], color);
/** As the screen has it: whole bytes. */
const luminanceOf = (pixel: Pixel) => {
  const [r, g, b] = pixel.map((channel) => {
    const byte = Math.round(channel * 255) / 255;
    return byte <= 0.04045 ? byte / 12.92 : ((byte + 0.055) / 1.055) ** 2.4;
  }) as [number, number, number];
  return 0.2126 * r + 0.7152 * g + 0.0722 * b;
};
const contrastOf = (a: Pixel, b: Pixel) => {
  const [one, other] = [luminanceOf(a), luminanceOf(b)];
  return (Math.max(one, other) + 0.05) / (Math.min(one, other) + 0.05);
};

/** Every surface the chrome's text can stand on, all over the painted gradient. */
const surfaces = (tokens: SpaceChromeTokens, grain: number) => {
  const card = opaque(tokens.card);
  const found = [card, over(card, tokens.selected)];
  found.push(...[tokens.well, tokens.popup].map(opaque));
  const shares = Array.from({ length: 13 }, (_, step) => step / 12);
  for (const right of tokens.right ? shares : [0])
    for (const foot of tokens.foot ? shares : [0]) {
      let ground = opaque(tokens.ground);
      if (tokens.right) ground = over(ground, tokens.right, right);
      if (tokens.foot) ground = over(ground, tokens.foot, foot);
      // The grain as a stroke of text sees it: the mean of its white and black speckles.
      ground = tokens.isDark
        ? over(ground, "#FFFFFF", 0.0092 * grain)
        : over(ground, "#000000", 0.0161 * grain);
      found.push(ground, over(ground, tokens.hover), over(ground, tokens.selected));
    }
  return found;
};
/** The worst contrast of the main text over 7, or of the rest over 4.5: 1 or more passes. */
const worstContrast = (theme: SpaceTheme, system: SpaceAppearance) => {
  const tokens = deriveSpaceChromeTokens(theme, system);
  let worst = 21;
  for (const surface of surfaces(tokens, theme.grain))
    worst = Math.min(
      worst,
      inked(surface, tokens.fg) / 7,
      inked(surface, tokens.fgSecondary) / 4.5,
      inked(surface, tokens.fgMuted) / 4.5
    );
  return worst;
};
const everyAmount = [
  { intensity: 1, grain: 0 },
  { intensity: 1, grain: 1 },
  { intensity: 0.4, grain: 0.3 },
];

describe("chrome tokens", () => {
  it("is as the system for auto, and as the Space otherwise", () => {
    const appearances = spaceThemeModes.map((mode) =>
      (["light", "dark"] as const).map(
        (system) => deriveSpaceChromeTokens({ ...plainSpaceTheme, mode }, system).isDark
      )
    );
    expect(appearances).toEqual([
      [false, true],
      [false, false],
      [true, true],
    ]);
  });

  it("reads at 7:1 and 4.5:1 everywhere, for one color anywhere on the wheel", () => {
    for (const amount of everyAmount)
      for (let degrees = 0; degrees < 360; degrees += 10)
        for (const radius of [0, 0.1, 0.22, 0.5, 0.8, 1])
          for (const system of ["light", "dark"] as const) {
            const theme = {
              mode: "auto",
              points: [at(degrees, radius)],
              ...amount,
            } as const;
            expect(
              worstContrast(theme, system),
              JSON.stringify([system, degrees, radius, amount])
            ).toBeGreaterThanOrEqual(1);
          }
  });

  it("reads at 7:1 and 4.5:1 everywhere, for two and three colors", () => {
    for (const amount of everyAmount)
      for (let degrees = 0; degrees < 360; degrees += 30)
        for (const between of [40, 90, 150, 180, 210])
          for (const radius of [0.05, 0.5, 1])
            for (const system of ["light", "dark"] as const) {
              const pair = [at(degrees, radius), at(degrees + between, 1 - radius / 2)];
              for (const points of [pair, [...pair, at(degrees - between, 0.9)]])
                expect(
                  worstContrast({ mode: "auto", points, ...amount }, system),
                  JSON.stringify([system, degrees, between, radius, amount])
                ).toBeGreaterThanOrEqual(1);
            }
  });

  it("has stronger ink on a stronger ground, and no more than it needs on a pale one", () => {
    for (const system of ["light", "dark"] as const) {
      const of = (intensity: number) =>
        deriveSpaceChromeTokens(
          { mode: "auto", points: [at(250, 0.9)], intensity, grain: 0 },
          system
        ).ink;
      const [pale, strong] = [of(0), of(1)];
      expect(strong.tertiary).toBeGreaterThan(pale.tertiary);
      expect(pale.primary).toBeGreaterThan(pale.secondary);
      expect(pale.secondary).toBeGreaterThan(pale.tertiary);
      expect(strong.primary).toBeLessThanOrEqual(1);
    }
  });

  it("lets a stronger intensity show more of the color", () => {
    const distance = (system: SpaceAppearance, intensity: number) => {
      const of = (amount: number) =>
        opaque(
          deriveSpaceChromeTokens(
            { mode: "auto", points: [at(200, 0.8)], intensity: amount, grain: 0 },
            system
          ).ground
        );
      const [bare, colored] = [of(0), of(intensity)];
      return Math.hypot(...bare.map((channel, index) => channel - colored[index]!));
    };
    for (const system of ["light", "dark"] as const) {
      expect(distance(system, 0.3)).toBeGreaterThan(0.01);
      expect(distance(system, 0.9)).toBeGreaterThan(distance(system, 0.3));
    }
  });

  it("draws Plain in Comma's gray, and a color's neutrals in its own hue", () => {
    const plain = deriveSpaceChromeTokens(plainSpaceTheme, "light");
    expect(plain).toMatchObject({
      hue: null,
      right: null,
      foot: null,
      grainOpacity: 0,
    });
    expect(hexToOklch(plain.ground).c).toBeCloseTo(0, 3);
    const colored = deriveSpaceChromeTokens(
      { ...plainSpaceTheme, points: [at(0, 0.8)] },
      "light"
    );
    expect(colored.hue?.h).toBeCloseTo(hexToOklch(wheelColorAt(0.9, 0.5)).h, 6);
  });

  it("puts the last color at the right and the middle one at the foot", () => {
    const of = (count: number) =>
      deriveSpaceChromeTokens(
        { ...plainSpaceTheme, points: three.slice(0, count) },
        "dark"
      );
    const alone = three.map(
      (point) =>
        deriveSpaceChromeTokens(
          { ...plainSpaceTheme, points: [three[0]!, point] },
          "dark"
        ).right
    );
    expect(of(2)).toMatchObject({ right: alone[1], foot: null });
    expect(of(3)).toMatchObject({
      ground: of(1).ground,
      right: alone[2],
      foot: alone[1],
    });
  });
});

describe("what the shell takes", () => {
  it("has the same gradient over the first color, and nothing of its own for Plain", () => {
    const tokens = deriveSpaceChromeTokens(
      { ...plainSpaceTheme, points: three, grain: 0.5 },
      "dark"
    );
    const chrome = spaceChromeOf(tokens);
    expect(chrome).toMatchObject({
      mode: "dark",
      hue: tokens.hue,
      background: tokens.ground,
      surface: tokens.card,
      grain: tokens.grainOpacity,
      ink: tokens.ink,
    });
    // The first listed lies on top.
    expect(chrome.backgroundImage?.indexOf(tokens.foot!)).toBeLessThan(
      chrome.backgroundImage!.indexOf(tokens.right!)
    );
    const plain = spaceChromeOf(deriveSpaceChromeTokens(plainSpaceTheme, "light"));
    expect(plain).toMatchObject({ mode: "light" });
    expect([plain.hue, plain.background, plain.backgroundImage, plain.surface]).toEqual(
      [undefined, undefined, undefined, undefined]
    );
  });
});

describe("the panel's place", () => {
  const window = { width: 1440, height: 900 };

  it("is beside the sidebar, level with what opened it", () => {
    expect(placeSpaceThemePanel({ x: 200, y: 450 }, 380, window)).toEqual({
      x: 392,
      y: 247,
    });
  });

  it("is wholly in the window for an anchor at either end of it", () => {
    expect(placeSpaceThemePanel({ x: 200, y: 885 }, 380, window).y).toBe(486);
    expect(placeSpaceThemePanel({ x: 200, y: 20 }, 380, window).y).toBe(8);
    // A window too low for it keeps the panel's top in sight.
    const low = { width: 900, height: 400 };
    expect(placeSpaceThemePanel({ x: 9, y: 200 }, 380, low).y).toBe(8);
  });

  it("comes over the anchor where the sidebar fills the window", () => {
    const narrow = { width: 640, height: 900 };
    expect(placeSpaceThemePanel({ x: 300, y: 450 }, 640, narrow).x).toBe(148);
    expect(placeSpaceThemePanel({ x: 30, y: 450 }, 640, narrow).x).toBe(8);
    expect(placeSpaceThemePanel({ x: 630, y: 450 }, 640, narrow).x).toBe(328);
  });
});

const pointsOf = (pairs: readonly number[][]) =>
  pairs.map(([x, y]) => ({ x: x!, y: y! }));
const expectAt = (points: readonly SpaceThemePoint[], pairs: readonly number[][]) => {
  expect(points).toHaveLength(pairs.length);
  points.forEach(({ x, y }, index) => {
    expect(x).toBeCloseTo(pairs[index]![0]!, 7);
    expect(y).toBeCloseTo(pairs[index]![1]!, 7);
  });
};

describe("the vectors shared with the Pion client", () => {
  it("give the same colors on the wheel", () => {
    for (const [x, y, color] of vectors.wheel)
      expect(wheelColorAt(Number(x), Number(y))).toBe(color);
  });

  it("give the same drags and the same counts", () => {
    for (const { points: start, index, path, frames } of vectors.drags) {
      let points: readonly SpaceThemePoint[] = pointsOf(start);
      let drag = beginLinkedDrag(points, index);
      pointsOf(path).forEach((to, frame) => {
        ({ points, drag } = moveLinked(points, drag, to.x, to.y));
        expectAt(points, frames[frame]!);
      });
    }
    for (const count of vectors.counts) {
      const two = addPoint({ ...plainSpaceTheme, points: pointsOf(count.one) });
      expectAt(two.points, count.two);
      expectAt(addPoint(two).points, count.three);
      expectAt(removePoint(addPoint(two), 0).points, count.withoutFirst);
    }
  });

  it("give the same tokens", () => {
    for (const { theme, system, tokens } of vectors.tokens) {
      const kept = decodeSpaceTheme(theme);
      expect(kept).toEqual(theme);
      expect(deriveSpaceChromeTokens(kept, system as SpaceAppearance)).toEqual(tokens);
    }
  });
});

describe("a control pulled past its end", () => {
  it("gives less and less and never more than its limit", () => {
    expect(overshoot(0, 6)).toBe(0);
    expect(overshoot(-20, 6)).toBe(-overshoot(20, 6));
    let before = 0;
    let gain = Infinity;
    for (let past = 10; past < 2000; past += 10) {
      const next = overshoot(past, 6);
      expect(next).toBeLessThan(6);
      expect(next - before).toBeLessThan(gain);
      gain = next - before;
      before = next;
    }
  });
});
