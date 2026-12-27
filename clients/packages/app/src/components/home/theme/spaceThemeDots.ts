/**
 * The dots a Space's colors are picked on: eleven by eleven, quiet until a
 * color is near, which swells those round it and tints them.
 *
 * After MoodPad of AFK-surf/invar-ui. `space_theme_dots.pion` is the same
 * arithmetic, and `clients/shared/space-theme-dot-vectors.json` holds both to
 * the same results.
 */
import { hexToOklch } from "@comma/ui/tokens";

import { oklchToRgb, type Rgb } from "./spaceThemeMath";

/** What the dots are drawn on, in CSS pixels. */
export const spaceDotField = { width: 288, height: 232 };
const SIDE = 11;
const MIDDLE = 5;
const STEP_X = 24;
const STEP_Y = 20;
const REST = 1.4;
const REST_ON_AXIS = 2;
/** The middle one is a ring: this far to the middle of its line. */
const RING = 3;
const RING_GROWTH = 1.6;
const RING_WIDTH = 1.25;
const MOST = 9.6;
const SIGMA = 26;
const INK_AT_REST = 0.32;
const INK_ON_AXIS = 0.55;
/** Less than this is not seen, and no color is worked out for it. */
const LEAST_GLOW = 0.004;

/** A color over the dots. */
export interface SpaceDotLight {
  /** Where it is drawn in the field. */
  readonly x: number;
  readonly y: number;
  readonly color: string;
  /** How much of it is there while it comes or goes, 0 to 1. */
  readonly size: number;
}

export interface SpaceDot {
  readonly x: number;
  readonly y: number;
  readonly radius: number;
  /** `share` of `tint` lies over the dot's own quiet ink, which is `rest` strong. */
  readonly tint: Rgb | null;
  readonly share: number;
  readonly rest: number;
  readonly isRing: boolean;
}

const clamp = (value: number, min: number, max: number) =>
  Math.min(max, Math.max(min, value));

/** `exp(-u)`, as near as is seen where a dot is lit at all. */
const falloff = (u: number) => 1 / (1 + u + u ** 2 / 2 + u ** 3 / 6 + u ** 4 / 24);

/**
 * A color as light on a neutral ground, in OKLab: neither dark nor so pale that
 * it is lost there. A pale one made deeper is that much fuller.
 */
const lightOf = (color: string, intensity: number, isDark: boolean) => {
  const { l, c, h } = hexToOklch(color);
  const to = isDark ? clamp(l, 0.72, 0.86) : clamp(l, 0.68, 0.8);
  const fuller = (c * (1 - to)) / (1 - Math.min(l, 0.98));
  const chroma = clamp(
    (0.7 + 0.5 * intensity) * Math.min(fuller, Math.max(c, 0.1)),
    0,
    0.16
  );
  const angle = (h * Math.PI) / 180;
  return { l: to, a: chroma * Math.cos(angle), b: chroma * Math.sin(angle) };
};

/**
 * Every dot under `lights`, row by row from the top left. `intensity` is the
 * theme's, and `lift` goes from 0 to 1 as a color is taken in the hand. Lights
 * over one another add up to no more than one, and mix by how much of each is
 * there.
 */
export function litSpaceDots(
  lights: readonly SpaceDotLight[],
  { intensity, lift, isDark }: { intensity: number; lift: number; isDark: boolean }
): SpaceDot[] {
  const lit = lights.map(({ x, y, color, size }) => ({
    x,
    y,
    amount: clamp(size * (0.5 + 0.5 * intensity) * (0.8 + 0.2 * lift), 0, 1),
    ...lightOf(color, intensity, isDark),
  }));
  const dots: SpaceDot[] = [];
  for (let row = 0; row < SIDE; row += 1)
    for (let column = 0; column < SIDE; column += 1) {
      const x = spaceDotField.width / 2 + (column - MIDDLE) * STEP_X;
      const y = spaceDotField.height / 2 + (row - MIDDLE) * STEP_Y;
      const isRing = row === MIDDLE && column === MIDDLE;
      const isOnAxis = row === MIDDLE || column === MIDDLE;
      let unlit = 1;
      let sum = 0;
      let [l, a, b] = [0, 0, 0];
      for (const light of lit) {
        const distance = (x - light.x) ** 2 + (y - light.y) ** 2;
        const near = light.amount * falloff(distance / (2 * SIGMA * SIGMA));
        unlit *= 1 - near;
        sum += near;
        l += near * light.l;
        a += near * light.a;
        b += near * light.b;
      }
      const glow = 1 - unlit;
      const isLit = glow > LEAST_GLOW;
      const still = isOnAxis ? REST_ON_AXIS : REST;
      dots.push({
        x,
        y,
        radius: isRing ? RING + RING_GROWTH * glow : still + glow * (MOST - still),
        tint: isLit
          ? oklchToRgb(
              l / sum,
              Math.hypot(a, b) / sum,
              (Math.atan2(b, a) * 180) / Math.PI
            )
          : null,
        // The color comes in well before the size.
        share: isLit ? 1 - unlit ** 4 : 0,
        rest: isOnAxis ? INK_ON_AXIS : INK_AT_REST,
        isRing,
      });
    }
  return dots;
}

/** How soft the edge of a dot this big is, 0 to 1. */
const softness = (radius: number) => {
  const t = clamp((radius - 2.6) / 1.4, 0, 1);
  return t * t * (3 - 2 * t);
};

/** Draws the dots, in `quiet` ink where nothing lights them. */
export function drawSpaceDots(
  context: CanvasRenderingContext2D,
  dots: readonly SpaceDot[],
  quiet: Rgb
) {
  context.clearRect(0, 0, spaceDotField.width, spaceDotField.height);
  for (const { x, y, radius, tint, share, rest, isRing } of dots) {
    // As `color-mix(in srgb, …)` has it: each color by how much of it there is.
    const alpha = share + (1 - share) * rest;
    const channels = quiet.map(
      (channel, index) =>
        (255 * ((tint?.[index] ?? 0) * share + channel * rest * (1 - share))) / alpha
    );
    const ink = (strength: number) =>
      `rgb(${channels.map((channel) => channel.toFixed(2)).join(" ")} / ${(alpha * strength).toFixed(4)})`;
    const round = (size: number, strength: number) => {
      context.beginPath();
      context.arc(x, y, size, 0, 2 * Math.PI);
      context.fillStyle = ink(strength);
      context.fill();
    };
    if (isRing) {
      context.beginPath();
      context.arc(x, y, radius, 0, 2 * Math.PI);
      context.strokeStyle = ink(1);
      context.lineWidth = RING_WIDTH;
      context.stroke();
      continue;
    }
    const soft = softness(radius);
    if (soft > 0) {
      round(radius * (1 + 0.16 * soft), 0.16 * soft);
      round(radius * (1 + 0.08 * soft), 0.28 * soft);
      round(radius, 0.45 * soft);
    }
    round(radius * (1 - 0.08 * soft), 1);
  }
}
