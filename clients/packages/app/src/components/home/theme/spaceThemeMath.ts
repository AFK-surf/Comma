/**
 * A Space's theme: its value, the color wheel it is picked on, the linked drag
 * of its points, and the chrome tokens drawn from it.
 *
 * `clients/pion/packages/comma_app/src/space_theme.pion` is the same arithmetic
 * in Pion. `clients/shared/space-theme-vectors.json` holds both to the same
 * results (`clients/scripts/gen-space-theme-vectors.ts` writes it).
 *
 * The left chrome (the window bar, the icon rail and the sidebar) is light or
 * dark as its Space says. The app's own appearance never reaches it: `auto`
 * follows the operating system, so callers pass the system's.
 */
import type { SpaceChromeLook } from "../../shell/SpaceChrome";
import {
  commaThemeLightnessNeutral,
  hexToOklch,
  oklchChromaEnvelope,
  oklchChromaGainFromSample,
  oklchShiftedLightness,
  semantic,
  semanticDark,
  shellInk,
} from "@comma/ui/tokens";

export type SpaceAppearance = "light" | "dark";
export type SpaceThemeMode = "auto" | SpaceAppearance;

/** A place on the wheel's unit square. Its color is `wheelColorAt`, never kept. */
export interface SpaceThemePoint {
  readonly x: number;
  readonly y: number;
}

export interface SpaceTheme {
  readonly mode: SpaceThemeMode;
  /** None is Plain. The first of one to three is the ground and the Space's own color. */
  readonly points: readonly SpaceThemePoint[];
  /** How much of the colors the ground takes, 0 to 1. */
  readonly intensity: number;
  /** 0 smooth, 1 the strongest grain. */
  readonly grain: number;
}

export const spaceThemeModes = ["auto", "light", "dark"] as const;
export const spaceThemeMaxPoints = 3;
export const spaceThemeDefaultIntensity = 0.4;
/** Opacity of the grain layer at grain 1. */
export const spaceGrainMaxOpacity = 0.5;

export const plainSpaceTheme: SpaceTheme = {
  mode: "auto",
  points: [],
  intensity: spaceThemeDefaultIntensity,
  grain: 0,
};

const TAU = Math.PI * 2;
const DEGREE = Math.PI / 180;
const CENTER_EPSILON = 1e-4;

const clamp = (value: number, min: number, max: number) =>
  value < min ? min : value > max ? max : value;
const clamp01 = (value: number) => clamp(value, 0, 1);
const roundTo = (value: number, digits: number) => {
  const scale = 10 ** digits;
  return Math.floor(value * scale + 0.5) / scale;
};

/** Into [0, 360). */
export const wrapDegrees = (degrees: number) => {
  const wrapped = degrees - Math.floor(degrees / 360) * 360;
  return wrapped >= 360 ? 0 : wrapped;
};

/** The short way round: into [-π, π]. */
export const wrapRadians = (radians: number) => {
  let wrapped = radians;
  while (wrapped > Math.PI) wrapped -= TAU;
  while (wrapped < -Math.PI) wrapped += TAU;
  return wrapped;
};

/* ---- Color ---------------------------------------------------------------- */

/** 0 to 1 each. */
export type Rgb = readonly [number, number, number];
type Hsl = readonly [number, number, number];

const toByte = (channel: number) => Math.floor(clamp01(channel) * 255 + 0.5);

const parseHex = (hex: string): Rgb => {
  const value = Number.parseInt(hex.slice(1, 7), 16);
  return [((value >> 16) & 255) / 255, ((value >> 8) & 255) / 255, (value & 255) / 255];
};

const formatHex = ([r, g, b]: Rgb) =>
  `#${((toByte(r) << 16) | (toByte(g) << 8) | toByte(b))
    .toString(16)
    .padStart(6, "0")
    .toUpperCase()}`;

const hueChannel = (p: number, q: number, turn: number) => {
  const t = turn < 0 ? turn + 1 : turn > 1 ? turn - 1 : turn;
  if (t < 1 / 6) return p + (q - p) * 6 * t;
  if (t < 0.5) return q;
  if (t < 2 / 3) return p + (q - p) * (2 / 3 - t) * 6;
  return p;
};

const hslToRgb = ([h, s, l]: Hsl): Rgb => {
  if (s <= 0) return [l, l, l];
  const q = l < 0.5 ? l * (1 + s) : l + s - l * s;
  const p = 2 * l - q;
  return [
    hueChannel(p, q, h + 1 / 3),
    hueChannel(p, q, h),
    hueChannel(p, q, h - 1 / 3),
  ];
};

const rgbToHsl = ([r, g, b]: Rgb): Hsl => {
  const max = Math.max(r, g, b);
  const min = Math.min(r, g, b);
  const l = (max + min) / 2;
  const d = max - min;
  if (d <= 0) return [0, 0, l];
  const s = l > 0.5 ? d / (2 - max - min) : d / (max + min);
  const sixth =
    max === r
      ? (g - b) / d + (g < b ? 6 : 0)
      : max === g
        ? (b - r) / d + 2
        : (r - g) / d + 4;
  return [sixth / 6, s, l];
};

const toLinear = (channel: number) =>
  channel <= 0.04045 ? channel / 12.92 : ((channel + 0.055) / 1.055) ** 2.4;

const luminance = ([r, g, b]: Rgb) =>
  0.2126 * toLinear(r) + 0.7152 * toLinear(g) + 0.0722 * toLinear(b);

/** WCAG 2 contrast. */
const contrast = (a: Rgb, b: Rgb) => {
  const one = luminance(a);
  const other = luminance(b);
  return (Math.max(one, other) + 0.05) / (Math.min(one, other) + 0.05);
};

/** `over` at `alpha` on `under`, channel by channel as a browser blends. */
const blend = (under: Rgb, over: Rgb, alpha: number): Rgb => [
  under[0] + (over[0] - under[0]) * alpha,
  under[1] + (over[1] - under[1]) * alpha,
  under[2] + (over[2] - under[2]) * alpha,
];

/* ---- The wheel ------------------------------------------------------------ */

const WHEEL_SATURATION = 0.74;
const WHEEL_SATURATION_RAMP = 0.22;
const WHEEL_CENTER_LIGHTNESS = 0.92;
const WHEEL_LIGHTNESS_SPAN = 0.48;

export interface WheelPolar {
  /** Radians clockwise from three o'clock. */
  readonly angle: number;
  /** 0 the middle, 1 the rim. */
  readonly radius: number;
}

export const toPolar = (x: number, y: number): WheelPolar => {
  const dx = (x - 0.5) * 2;
  const dy = (y - 0.5) * 2;
  const radius = clamp01(Math.sqrt(dx * dx + dy * dy));
  return { angle: radius < CENTER_EPSILON ? 0 : Math.atan2(dy, dx), radius };
};

export const fromPolar = (angle: number, radius: number) => {
  const r = clamp01(radius);
  return {
    x: clamp01(0.5 + 0.5 * r * Math.cos(angle)),
    y: clamp01(0.5 + 0.5 * r * Math.sin(angle)),
  };
};

/** The nearest place on the wheel: a pointer past the rim rides along it. */
export const clampToWheel = (x: number, y: number) => {
  const dx = (x - 0.5) * 2;
  const dy = (y - 0.5) * 2;
  const r = Math.sqrt(dx * dx + dy * dy);
  return r > 1 ? { x: 0.5 + (0.5 * dx) / r, y: 0.5 + (0.5 * dy) / r } : { x, y };
};

/** Angle is hue; the middle is pastel and the rim is rich. */
export const wheelColorAt = (x: number, y: number) => {
  const { angle, radius } = toPolar(x, y);
  const hue = angle / TAU;
  return formatHex(
    hslToRgb([
      hue < 0 ? hue + 1 : hue,
      radius < WHEEL_SATURATION_RAMP
        ? WHEEL_SATURATION * (radius / WHEEL_SATURATION_RAMP)
        : WHEEL_SATURATION,
      WHEEL_CENTER_LIGHTNESS - WHEEL_LIGHTNESS_SPAN * radius,
    ])
  );
};

/* ---- The linked drag ------------------------------------------------------ */

/** Where point `index` stands from the first when a theme gains it: opposite for two, split opposite for three. */
const defaultHarmony = (count: number, index: number) =>
  index === 0 ? 0 : count === 2 ? Math.PI : (index === 1 ? 150 : 210) * DEGREE;

/**
 * Each point's angle from the first. A point resting on the middle has no angle,
 * so it takes its default one. Keep the result across drags: a point that has
 * not caught up yet when the pointer lets go still knows where it belongs.
 */
export const harmonyOf = (points: readonly SpaceThemePoint[]): readonly number[] => {
  const polar = points.map((point) => toPolar(point.x, point.y));
  const first = polar[0];
  return polar.map(({ angle, radius }, index) =>
    index === 0
      ? 0
      : !first || first.radius < CENTER_EPSILON || radius < CENTER_EPSILON
        ? defaultHarmony(points.length, index)
        : wrapRadians(angle - first.angle)
  );
};

export interface SpaceThemeDrag {
  readonly index: number;
  /** Each point's angle from the one held. */
  readonly offsets: readonly number[];
  readonly startRadii: readonly number[];
  readonly angles: readonly number[];
  readonly x: number;
  readonly y: number;
  /** The held point's last angle, for when it crosses the middle. */
  readonly lastAngle: number;
}

/** Takes hold of point `index`. */
export const beginLinkedDrag = (
  points: readonly SpaceThemePoint[],
  index: number,
  harmony: readonly number[] = harmonyOf(points)
): SpaceThemeDrag => {
  const polar = points.map((point) => toPolar(point.x, point.y));
  const kept = harmony.length === points.length ? harmony : harmonyOf(points);
  const offsets = kept.map((angle) => wrapRadians(angle - (kept[index] ?? 0)));
  let lastAngle = polar[index]?.angle ?? 0;
  if ((polar[index]?.radius ?? 0) < CENTER_EPSILON) {
    // Held at the middle: the outermost of the others says which way it faces.
    let outermost = CENTER_EPSILON;
    polar.forEach(({ angle, radius }, other) => {
      if (radius < outermost) return;
      outermost = radius;
      lastAngle = wrapRadians(angle - (offsets[other] ?? 0));
    });
  }
  return {
    index,
    offsets,
    startRadii: polar.map(({ radius }) => radius),
    angles: polar.map(({ angle, radius }, other) =>
      radius < CENTER_EPSILON ? wrapRadians(lastAngle + (offsets[other] ?? 0)) : angle
    ),
    x: points[index]?.x ?? 0.5,
    y: points[index]?.y ?? 0.5,
    lastAngle,
  };
};

/**
 * Moves the held point to `(x, y)`. The others turn with it round the middle,
 * keeping their angles from it, and move in and out in proportion to it.
 *
 * Near the middle a small move of the hand is a large turn. The others may turn
 * only as far as the hand's own travel allows, so they never jump across the
 * wheel; away from the middle the bound is never reached and they turn as one.
 */
export const moveLinked = (
  points: readonly SpaceThemePoint[],
  drag: SpaceThemeDrag,
  x: number,
  y: number
): { points: readonly SpaceThemePoint[]; drag: SpaceThemeDrag } => {
  const held = points[drag.index];
  if (!held || drag.offsets.length !== points.length) return { points, drag };
  const to = clampToWheel(x, y);
  if (Math.abs(to.x - held.x) < 1e-6 && Math.abs(to.y - held.y) < 1e-6)
    return { points, drag };
  const { angle, radius } = toPolar(to.x, to.y);
  const facing = radius < CENTER_EPSILON ? drag.lastAngle : angle;
  const travel = Math.hypot((to.x - drag.x) * 2, (to.y - drag.y) * 2);
  const arc = (2 + 8 * clamp01(radius / 0.1)) * travel;
  const startRadius = drag.startRadii[drag.index] ?? 0;
  const angles: number[] = [];
  const moved = points.map((_, index) => {
    if (index === drag.index) {
      angles.push(facing);
      return to;
    }
    const start = drag.startRadii[index] ?? 0;
    const ratio = startRadius < CENTER_EPSILON ? 1 : Math.min(2, start / startRadius);
    const reach = clamp01(start + ratio * (radius - startRadius));
    const goal = wrapRadians(facing + (drag.offsets[index] ?? 0));
    const from = drag.angles[index] ?? goal;
    const turn = wrapRadians(goal - from);
    const most = arc / Math.max(reach, CENTER_EPSILON);
    const next =
      reach < CENTER_EPSILON || Math.abs(turn) <= most
        ? goal
        : wrapRadians(from + Math.sign(turn) * most);
    angles.push(next);
    return fromPolar(next, reach);
  });
  return {
    points: moved,
    drag: { ...drag, angles, x: to.x, y: to.y, lastAngle: facing },
  };
};

/** Moves one point and leaves the others (the modifier's drag). */
export const moveAlone = (
  points: readonly SpaceThemePoint[],
  index: number,
  x: number,
  y: number
): readonly SpaceThemePoint[] => {
  const to = clampToWheel(x, y);
  return points.map((point, other) => (other === index ? to : point));
};

/** The point under `(x, y)`: the one drawn on top first, then the nearest within reach. -1: none. */
export const pointUnder = (
  centers: readonly { readonly x: number; readonly y: number }[],
  x: number,
  y: number,
  radii: { readonly first: number; readonly rest: number; readonly reach: number }
) => {
  const distances = centers.map((center) => Math.hypot(center.x - x, center.y - y));
  const on = distances.findIndex(
    (distance, index) => distance <= (index === 0 ? radii.first : radii.rest)
  );
  if (on >= 0) return on;
  let nearest = -1;
  distances.forEach((distance, index) => {
    if (distance < (nearest < 0 ? radii.reach : (distances[nearest] ?? 0)))
      nearest = index;
  });
  return nearest;
};

/* ---- Changes -------------------------------------------------------------- */

export const withPoints = (
  theme: SpaceTheme,
  points: readonly SpaceThemePoint[]
): SpaceTheme => ({ ...theme, points });

/** One more color. Plain's first is Sky. */
export const addPoint = (theme: SpaceTheme): SpaceTheme => {
  const first = theme.points[0];
  if (!first) return withPoints(theme, [fromPolar(0.55 * TAU, 0.48)]);
  if (theme.points.length >= spaceThemeMaxPoints) return theme;
  const { angle, radius } = toPolar(first.x, first.y);
  const count = theme.points.length + 1;
  // A pale first color would put its partners on top of it.
  const reach = radius < 0.12 ? 0.45 : radius;
  return withPoints(theme, [
    first,
    ...Array.from({ length: count - 1 }, (_, index) =>
      fromPolar(angle + defaultHarmony(count, index + 1), reach)
    ),
  ]);
};

/** Takes the last color off, or the one at `index`. One always stays. */
export const removePoint = (
  theme: SpaceTheme,
  index = theme.points.length - 1
): SpaceTheme => {
  if (theme.points.length <= 1 || !theme.points[index]) return theme;
  const kept = theme.points.filter((_, other) => other !== index);
  const [first, second] = kept;
  if (!first || !second) return withPoints(theme, kept);
  // Two are left: opposite each other, as two are when added.
  const one = toPolar(first.x, first.y);
  const other = toPolar(second.x, second.y);
  const reach = one.radius >= 0.12 ? one.radius : Math.max(other.radius, 0.45);
  return withPoints(theme, [first, fromPolar(one.angle + Math.PI, reach)]);
};

/* ---- Presets -------------------------------------------------------------- */

/** Hues in degrees and distances from the wheel's middle, the strength and the grain, in the order shown. */
const presetTable = {
  plain: [[], 0.4, 0],
  mist: [[[215, 0.04]], 0.8, 0.1],
  linen: [[[36, 0.11]], 0.75, 0.15],
  sand: [[[32, 0.2]], 0.65, 0.2],
  blush: [[[350, 0.15]], 0.7, 0.1],
  clay: [
    [
      [18, 0.55],
      [38, 0.18],
    ],
    0.4,
    0.3,
  ],
  wisteria: [
    [
      [272, 0.45],
      [325, 0.36],
    ],
    0.4,
    0.2,
  ],
  glacier: [
    [
      [205, 0.5],
      [232, 0.14],
    ],
    0.38,
    0.1,
  ],
  sage: [[[125, 0.1]], 0.85, 0.2],
  midnight: [
    [
      [224, 0.7],
      [250, 0.4],
    ],
    0.46,
    0.2,
  ],
  plum: [
    [
      [318, 0.55],
      [275, 0.38],
    ],
    0.42,
    0.25,
  ],
  dusk: [
    [
      [20, 0.44],
      [330, 0.46],
      [265, 0.45],
    ],
    0.4,
    0.2,
  ],
  peony: [
    [
      [342, 0.55],
      [22, 0.3],
    ],
    0.4,
    0.15,
  ],
  honey: [
    [
      [42, 0.55],
      [25, 0.18],
    ],
    0.4,
    0.15,
  ],
  moss: [
    [
      [82, 0.42],
      [140, 0.32],
    ],
    0.38,
    0.3,
  ],
  forest: [
    [
      [148, 0.55],
      [172, 0.18],
    ],
    0.42,
    0.25,
  ],
  seaglass: [
    [
      [168, 0.34],
      [205, 0.58],
    ],
    0.4,
    0.1,
  ],
  aurora: [
    [
      [165, 0.44],
      [285, 0.42],
      [215, 0.46],
    ],
    0.4,
    0.15,
  ],
} as const;

export type SpaceThemePresetName = keyof typeof presetTable;

export interface SpaceThemePreset extends Omit<SpaceTheme, "mode"> {
  readonly name: SpaceThemePresetName;
}

export const spaceThemePresets: readonly SpaceThemePreset[] = (
  Object.entries(presetTable) as [
    SpaceThemePresetName,
    readonly [readonly (readonly [number, number])[], number, number],
  ][]
).map(([name, [places, intensity, grain]]) => ({
  name,
  points: places.map(([hue, radius]) => fromPolar(hue * DEGREE, radius)),
  intensity,
  grain,
}));

/** The theme with a preset's colors, strength and grain. It stays light or dark as it was. */
export const withPreset = (
  theme: SpaceTheme,
  { points, intensity, grain }: SpaceThemePreset
): SpaceTheme => ({ mode: theme.mode, points, intensity, grain });

/** The preset these points are, told by where they stand. */
export const presetOf = (points: readonly SpaceThemePoint[]) =>
  spaceThemePresets.find(
    (preset) =>
      preset.points.length === points.length &&
      preset.points.every(
        ({ x, y }, index) =>
          Math.abs(x - points[index]!.x) < 5e-4 && Math.abs(y - points[index]!.y) < 5e-4
      )
  )?.name ?? null;

/* ---- The wire ------------------------------------------------------------- */

/**
 * The JSON every client and the server keep, places to 4 decimals and amounts to
 * 3. What is drawn from them is never in it, so the drawing can change without
 * touching what people have.
 */
export const encodeSpaceTheme = (theme: SpaceTheme): SpaceTheme => ({
  mode: theme.mode,
  points: theme.points.map((point) => ({
    x: roundTo(point.x, 4),
    y: roundTo(point.y, 4),
  })),
  intensity: roundTo(clamp01(theme.intensity), 3),
  grain: roundTo(clamp01(theme.grain), 3),
});

const isRecord = (value: unknown): value is Record<string, unknown> =>
  typeof value === "object" && value !== null;
const amountOf = (value: unknown, otherwise: number) =>
  typeof value === "number" && Number.isFinite(value) ? clamp01(value) : otherwise;

/** Reads a kept theme. What is out of range is brought in, and what is not a point is left out. */
export const decodeSpaceTheme = (json: unknown): SpaceTheme => {
  if (!isRecord(json)) return plainSpaceTheme;
  const points = Array.isArray(json.points) ? json.points : [];
  return {
    mode: spaceThemeModes.find((mode) => mode === json.mode) ?? "auto",
    points: points
      .flatMap((point: unknown) =>
        isRecord(point) && Number.isFinite(point.x) && Number.isFinite(point.y)
          ? [clampToWheel(Number(point.x), Number(point.y))]
          : []
      )
      .slice(0, spaceThemeMaxPoints),
    intensity: amountOf(json.intensity, spaceThemeDefaultIntensity),
    grain: amountOf(json.grain, 0),
  };
};

export const sameSpaceTheme = (a: SpaceTheme, b: SpaceTheme) =>
  a === b ||
  JSON.stringify(encodeSpaceTheme(a)) === JSON.stringify(encodeSpaceTheme(b));

/* ---- Chrome tokens -------------------------------------------------------- */

/**
 * What a `ThemeScope` draws Comma's neutral tokens with (its `hue`): the hue in
 * degrees, the chroma's gain and the lightness.
 */
export interface SpaceThemeHue {
  readonly h: number;
  readonly c: number;
  readonly l: number;
}

const gray: SpaceThemeHue = { h: 0, c: 0, l: commaThemeLightnessNeutral };

/** How strong the chrome's text and icons are, 0 to 1: black on a light Space, white on a dark one. */
export interface SpaceChromeInk {
  readonly primary: number;
  readonly secondary: number;
  readonly tertiary: number;
}

/**
 * Everything the left chrome draws with. Colors are `#RRGGBB`, or `#RRGGBBAA`
 * for a layer laid over what is under it: the ground differs from place to
 * place, so text, rows and lines let it through instead of being a gray of
 * their own.
 *
 * `fg` has 7:1 or more, `fgSecondary` and `fgMuted` 4.5:1 or more, at every
 * point of the ground, plain, hovered and selected, on the card and a selected
 * row of it, and on the well and the popup.
 */
export interface SpaceChromeTokens {
  readonly isDark: boolean;
  /** The Space's own, for a `ThemeScope`. Plain has none and is drawn in Comma's gray. */
  readonly hue: SpaceThemeHue | null;
  /** The first color fills the ground, the last comes in from the right, a middle one rises from the foot. */
  readonly ground: string;
  readonly right: string | null;
  readonly foot: string | null;
  readonly grainOpacity: number;
  readonly ink: SpaceChromeInk;
  readonly fg: string;
  readonly fgSecondary: string;
  readonly fgMuted: string;
  readonly line: string;
  readonly hover: string;
  readonly selected: string;
  /** What a widget stands on, a tinted block in it, and a menu over the chrome: opaque. */
  readonly card: string;
  readonly well: string;
  readonly popup: string;
}

const WHITE: Rgb = [1, 1, 1];
const BLACK: Rgb = [0, 0, 0];

const looks = {
  light: {
    colors: semantic,
    ink: BLACK,
    /** What the text is where the ground lets it: `fg`, `fgSecondary`, `fgMuted`. */
    rest: {
      primary: shellInk.primary / 100,
      secondary: shellInk.secondary / 100,
      tertiary: shellInk.tertiary / 100,
    },
    mostColor: 0.64,
    /** What the grain adds to a stroke's width of ground on average at its strongest. */
    grain: 0.0161,
  },
  dark: {
    colors: semanticDark,
    ink: WHITE,
    rest: {
      primary: shellInk.primaryDark / 100,
      secondary: shellInk.secondaryDark / 100,
      tertiary: shellInk.tertiaryDark / 100,
    },
    mostColor: 0.78,
    grain: 0.0092,
  },
} as const;
type Look = (typeof looks)[SpaceAppearance];

const HOVER_SHARE = shellInk.hover / 100;
/** In the byte it is drawn with. */
const SELECTED_SHARE = toByte(shellInk.selected / 100) / 255;
const LINE_SHARE = shellInk.line / 100;
const CARD_SHARE = 0.07;
const WELL_SHARE = 0.12;
/** Neutrals take the Space's hue as a tint, never as a color of their own. */
const HUE_CHROMA_MAX = 0.015;
/** A little over 7 and 4.5, for what rounding to bytes takes. */
const PRIMARY_CONTRAST = 7.2;
const TEXT_CONTRAST = 4.62;
/** How finely the blends between the colors are looked through for the darkest. */
const BLEND_STEPS = 8;

const toGamma = (channel: number) =>
  channel > 0.0031308 ? 1.055 * channel ** (1 / 2.4) - 0.055 : 12.92 * channel;

export const oklchToRgb = (l: number, c: number, hueDeg: number): Rgb => {
  const a = c * Math.cos(hueDeg * DEGREE);
  const b = c * Math.sin(hueDeg * DEGREE);
  const long = (l + 0.3963377774 * a + 0.2158037573 * b) ** 3;
  const medium = (l - 0.1055613458 * a - 0.0638541728 * b) ** 3;
  const short = (l - 0.0894841775 * a - 1.291485548 * b) ** 3;
  const channel = (linear: number) => toGamma(clamp01(linear));
  return [
    channel(4.0767416621 * long - 3.3077115913 * medium + 0.2309699292 * short),
    channel(-1.2684380046 * long + 2.6097574011 * medium - 0.3413193965 * short),
    channel(-0.0041960863 * long - 0.7034186147 * medium + 1.707614701 * short),
  ];
};

/** One of Comma's neutral tokens as a `ThemeScope` of this hue draws it (`oklchNeutralCss`). */
const retint = (hex: string, hue: SpaceThemeHue) => {
  const { l } = hexToOklch(hex);
  return formatHex(
    oklchToRgb(oklchShiftedLightness(l, hue.l), hue.c * oklchChromaEnvelope(l), hue.h)
  );
};

const hueOf = (color: string): SpaceThemeHue => {
  const { l, c, h } = hexToOklch(color);
  return {
    h,
    c: Math.min(HUE_CHROMA_MAX, oklchChromaGainFromSample(c, l)),
    l: commaThemeLightnessNeutral,
  };
};

const inkHex = (look: Look) => (look.ink === WHITE ? "#FFFFFF" : "#000000");
const layer = (look: Look, share: number) =>
  `${inkHex(look)}${toByte(share).toString(16).padStart(2, "0").toUpperCase()}`;

/** The least share of the way from `from` to `to` at which `reads` holds, once it holds for good. */
const leastShare = (reads: (share: number) => boolean) => {
  if (reads(0)) return 0;
  let low = 0;
  let high = 1;
  for (let step = 0; step < 10; step += 1) {
    const middle = (low + high) / 2;
    if (reads(middle)) high = middle;
    else low = middle;
  }
  return high;
};

/** Ink of this strength against the surface it lies on. */
const inkContrast = (look: Look, strength: number, surface: Rgb) =>
  contrast(blend(surface, look.ink, strength), surface);

/**
 * The ground as the text hardest to read on it meets it: under the grain and a
 * selected row, which on a dark Space is on a card. Light cards are white, where
 * black ink reads better than on any ground.
 */
const underRow = (look: Look, ground: Rgb, grain: number) => {
  const grained = blend(ground, look.ink, look.grain * grain);
  const card = look.ink === WHITE ? blend(grained, WHITE, CARD_SHARE) : grained;
  return blend(card, look.ink, SELECTED_SHARE);
};

/**
 * Of all the blends the ground shows, the one its ink reads worst on. White ink:
 * one of the colors themselves, as no blend is lighter than the lightest of
 * them. Black ink: often between two, for red and cyan meet in a dark gray.
 */
const hardestGround = (look: Look, painted: readonly Rgb[]): Rgb => {
  const [first, second = first, third = first] = painted as readonly [Rgb, Rgb?, Rgb?];
  const steps = look.ink === WHITE ? 1 : BLEND_STEPS;
  let hardest = first;
  let least = Infinity;
  for (let a = 0; a <= (painted.length > 1 ? steps : 0); a += 1)
    for (let b = 0; b <= (painted.length > 2 ? steps - a : 0); b += 1) {
      const [toSecond, toThird] = [a / steps, b / steps];
      const mixed = [0, 1, 2].map(
        (channel) =>
          first[channel as 0] * (1 - toSecond - toThird) +
          second[channel as 0] * toSecond +
          third[channel as 0] * toThird
      ) as unknown as Rgb;
      const light = luminance(mixed) * (look.ink === WHITE ? -1 : 1);
      if (light < least) {
        least = light;
        hardest = mixed;
      }
    }
  return hardest;
};

/**
 * The theme's colors as the ground takes them: mixed into the paper by
 * `intensity`, and moved toward it only where full ink would not read.
 */
const paint = (
  look: Look,
  colors: readonly string[],
  intensity: number,
  grain: number
) => {
  const isDark = look.ink === WHITE;
  // A color is mixed into Plain's own ground.
  const paper = parseHex(look.colors.background.window);
  const most = intensity * look.mostColor;
  const reads = (ground: Rgb) =>
    inkContrast(look, 1, underRow(look, ground, grain)) >= PRIMARY_CONTRAST;
  const painted = colors.map((color) => {
    const [h, s, l] = rgbToHsl(parseHex(color));
    const saturation = isDark ? s * 0.8 : s;
    const start = isDark ? Math.min(l, 0.36) : l;
    const end = isDark ? Math.min(start, 0.14) : Math.max(start, 0.94);
    const at = (moved: number) =>
      blend(paper, hslToRgb([h, saturation, start + (end - start) * moved]), most);
    return at(leastShare((moved) => reads(at(moved))));
  });
  if (painted.length === 0) return painted;
  const faded = (share: number) => painted.map((color) => blend(color, paper, share));
  return faded(leastShare((share) => reads(hardestGround(look, faded(share)))));
};

/** Light or dark, as the Space says; `auto` as the operating system is. */
export const spaceAppearance = (
  theme: Pick<SpaceTheme, "mode">,
  systemAppearance: SpaceAppearance
): SpaceAppearance => (theme.mode === "auto" ? systemAppearance : theme.mode);

/**
 * The left chrome's tokens for a Space. `systemAppearance` is the operating
 * system's, never the app's own setting, and a Space without a color is
 * Comma's gray whatever hue the app has.
 */
export const deriveSpaceChromeTokens = (
  theme: SpaceTheme,
  systemAppearance: SpaceAppearance
): SpaceChromeTokens => {
  const appearance = spaceAppearance(theme, systemAppearance);
  const isDark = appearance === "dark";
  const look = looks[appearance];
  const grain = clamp01(theme.grain);
  const colors = theme.points.map(({ x, y }) => wheelColorAt(x, y));
  const own = colors[0] ? hueOf(colors[0]) : null;
  const window = retint(look.colors.background.window, own ?? gray);
  const painted = paint(look, colors, clamp01(theme.intensity), grain)
    // As it is drawn: in bytes.
    .map((color) => parseHex(formatHex(color)));
  const grounds = painted.length > 0 ? painted : [parseHex(window)];
  // Dark cards are lifted out of the ground, so on red they are reddish.
  const average = [0, 1, 2].map(
    (channel) =>
      grounds.reduce((sum, color) => sum + color[channel as 0 | 1 | 2], 0) /
      grounds.length
  ) as unknown as Rgb;
  const lifted = (share: number) => formatHex(blend(average, WHITE, share));
  const hardest = underRow(look, hardestGround(look, grounds), grain);
  /** `rest`, or as much more as the ground asks for, in hundredths. */
  const strength = (rest: number, wanted: number) =>
    Math.max(
      rest,
      Math.ceil(
        leastShare((share) => inkContrast(look, share, hardest) >= wanted) * 100
      ) / 100
    );
  const ink = {
    primary: strength(look.rest.primary, PRIMARY_CONTRAST),
    secondary: strength(look.rest.secondary, TEXT_CONTRAST),
    tertiary: strength(look.rest.tertiary, TEXT_CONTRAST),
  };
  return {
    isDark,
    hue: own,
    ground: formatHex(grounds[0]!),
    right: painted.length > 1 ? formatHex(painted[painted.length - 1]!) : null,
    foot: painted.length > 2 ? formatHex(painted[1]!) : null,
    grainOpacity: spaceGrainMaxOpacity * grain,
    ink,
    fg: layer(look, ink.primary),
    fgSecondary: layer(look, ink.secondary),
    fgMuted: layer(look, ink.tertiary),
    line: layer(look, LINE_SHARE),
    hover: layer(look, HOVER_SHARE),
    selected: layer(look, SELECTED_SHARE),
    card: isDark ? lifted(CARD_SHARE) : "#FFFFFF",
    well: isDark ? lifted(WELL_SHARE) : window,
    popup: isDark ? lifted(WELL_SHARE) : "#FFFFFF",
  };
};

/** What the picker's dots are drawn with where no color is near: a third text of the Space's hue. */
export const quietInkOf = ({ isDark, hue }: SpaceChromeTokens) =>
  parseHex(retint(looks[isDark ? "dark" : "light"].colors.text.tertiary, hue ?? gray));

/**
 * A preset's swatch, light or dark alike: its light ground, half as strong again
 * so that neighbors can be told apart at a swatch's size. Plain has no color.
 */
export const swatchColors = ({ points, intensity }: SpaceThemePreset) => {
  if (points.length === 0) return [];
  const { ground, foot, right } = deriveSpaceChromeTokens(
    { mode: "light", points, intensity: Math.min(1, intensity * 1.5), grain: 0 },
    "light"
  );
  return [ground, foot, right].filter((color) => color !== null);
};

/**
 * The same as the window's shell takes it (`SpaceChromeProvider`). Plain gives no
 * ground, so that the shell keeps its own.
 */
export const spaceChromeOf = ({
  isDark,
  hue,
  ground,
  right,
  foot,
  grainOpacity,
  card,
  ink,
}: SpaceChromeTokens): SpaceChromeLook => {
  const images = [
    foot && `linear-gradient(180deg, ${foot}00, ${foot})`,
    right && `linear-gradient(90deg, ${right}00, ${right})`,
  ].filter((image) => image !== null);
  return {
    mode: isDark ? ("dark" as const) : ("light" as const),
    hue: hue ?? undefined,
    background: hue ? ground : undefined,
    backgroundImage: images.length > 0 ? images.join(", ") : undefined,
    surface: hue ? card : undefined,
    grain: grainOpacity,
    ink,
  };
};

/** How far a control shows past its end for a pull of `past`: less and less, never `most`. */
export const overshoot = (past: number, most: number) =>
  past === 0
    ? 0
    : (Math.sign(past) * most * Math.abs(past)) / (Math.abs(past) + most * 4);

/* ---- The panel's place ---------------------------------------------------- */

export const spaceThemePanel = { width: 304, height: 406 } as const;
const PANEL_GAP = 12;
export const spaceThemePanelMargin = 8;

/**
 * Where the panel opens for a press or a menu at `anchor`: beside the sidebar,
 * level with the anchor, wholly in the window. Where there is no room beside the
 * sidebar (it fills a narrow window), over the anchor.
 */
export const placeSpaceThemePanel = (
  anchor: { readonly x: number; readonly y: number },
  sidebarRight: number,
  window: { readonly width: number; readonly height: number }
) => {
  const { width, height } = spaceThemePanel;
  const margin = spaceThemePanelMargin;
  const most = window.width - margin - width;
  const beside = sidebarRight + PANEL_GAP;
  const x = beside <= most ? beside : anchor.x - width / 2;
  return {
    x: Math.max(margin, Math.min(most, x)),
    y: Math.max(
      margin,
      Math.min(window.height - margin - height, anchor.y - height / 2)
    ),
  };
};
