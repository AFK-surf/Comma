// Writes shared/space-theme-vectors.json: what the Space theme's arithmetic gives, for the web client's tests
// (spaceThemeMath.test.ts) and the Pion client's (space_theme_test.pion) to be held to alike.
//
//   pnpm --dir clients --filter @comma/ui exec tsx ../../scripts/gen-space-theme-vectors.ts
import { writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { format, resolveConfig } from "prettier";
import {
  addPoint,
  beginLinkedDrag,
  deriveSpaceChromeTokens,
  encodeSpaceTheme,
  fromPolar,
  moveLinked,
  plainSpaceTheme,
  removePoint,
  spaceThemePresets,
  wheelColorAt,
  type SpaceTheme,
  type SpaceThemePoint,
} from "../packages/app/src/components/home/theme/spaceThemeMath";

const round = (value: number) => Math.round(value * 1e9) / 1e9;
const pairs = (points: readonly SpaceThemePoint[]) =>
  points.map(({ x, y }) => [round(x), round(y)]);
const at = (degrees: number, radius: number) =>
  fromPolar((degrees * Math.PI) / 180, radius);
const line = (from: SpaceThemePoint, to: SpaceThemePoint, steps: number) =>
  Array.from({ length: steps }, (_, step) => ({
    x: from.x + ((to.x - from.x) * (step + 1)) / steps,
    y: from.y + ((to.y - from.y) * (step + 1)) / steps,
  }));

const wheel = [0, 40, 85, 130, 175, 220, 265, 310].flatMap((degrees) =>
  [0, 0.12, 0.5, 1].map((radius) => {
    const { x, y } = at(degrees, radius);
    return [round(x), round(y), wheelColorAt(round(x), round(y))];
  })
);

const three = [at(20, 0.6), at(170, 0.45), at(230, 0.3)];
const center = { x: 0.5, y: 0.5 };
const drags = [
  { points: three, index: 0, path: line(three[0]!, at(80, 0.6), 8) },
  { points: three, index: 1, path: line(three[1]!, at(200, 0.9), 6) },
  // Through the middle, slowly and at once.
  { points: three, index: 0, path: line(three[0]!, at(201, 0.6), 24) },
  { points: three, index: 2, path: line(three[2]!, at(49, 0.7), 2) },
  // Far outside the wheel.
  { points: three, index: 2, path: [at(230, 1), { x: 6, y: -4 }, { x: -9, y: 0.5 }] },
  { points: [center, center], index: 0, path: line(center, at(0, 0.5), 10) },
  { points: three.slice(0, 2), index: 1, path: line(three[1]!, center, 5) },
].map(({ points, index, path }) => {
  const rounded = pairs(path).map(([x, y]) => ({ x: x!, y: y! }));
  let now: readonly SpaceThemePoint[] = pairs(points).map(([x, y]) => ({
    x: x!,
    y: y!,
  }));
  const start = now;
  let drag = beginLinkedDrag(now, index);
  const frames = rounded.map((to) => {
    ({ points: now, drag } = moveLinked(now, drag, to.x, to.y));
    return pairs(now);
  });
  return { points: pairs(start), index, path: pairs(rounded), frames };
});

/** The table every client offers. */
const presets = spaceThemePresets.map(({ name, points, intensity, grain }) => ({
  name,
  points: pairs(points),
  intensity,
  grain,
}));

const counts = [at(0, 0.02), at(33, 0.7), at(250, 1)].map((first) => {
  const one: SpaceTheme = { ...plainSpaceTheme, points: [first] };
  const two = addPoint(one);
  const full = addPoint(two);
  return {
    one: pairs(one.points),
    two: pairs(two.points),
    three: pairs(full.points),
    withoutFirst: pairs(removePoint(full, 0).points),
  };
});

const tokens = [
  plainSpaceTheme,
  ...spaceThemePresets.flatMap(({ name: _, ...preset }) => [
    { mode: "auto", ...preset } as const,
    { mode: "auto", ...preset, intensity: 1, grain: 1 } as const,
  ]),
  // Strong colors, which the ground gives up some of and the ink answers.
  ...[0, 60, 120, 180, 240, 300].flatMap((degrees) =>
    [[0], [0, 180], [0, 150, 210]].map(
      (harmony) =>
        ({
          mode: "auto",
          points: harmony.map((turn) => at(degrees + turn, 0.9)),
          intensity: 1,
          grain: 0.5,
        }) as const
    )
  ),
].flatMap((theme) => {
  const wire = encodeSpaceTheme(theme);
  return (["light", "dark"] as const).map((system) => ({
    theme: wire,
    system,
    tokens: deriveSpaceChromeTokens(wire, system),
  }));
});

const file = fileURLToPath(
  new URL("../shared/space-theme-vectors.json", import.meta.url)
);
const json = JSON.stringify({ wheel, drags, counts, presets, tokens });
writeFileSync(
  file,
  await format(json, { ...(await resolveConfig(file)), filepath: file })
);
