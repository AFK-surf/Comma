/* oxlint-disable jsx-a11y/prefer-tag-over-role -- A color sits on a 2D wheel and an amount gives past its ends: no native input does either. */
import { useCommaMessages } from "@comma/i18n/react";
import { uiClock, type CancelUiTimer } from "@comma/ui/clock";
import { ButtonGroup } from "@comma/ui/components/Button";
import {
  ChevronLeftSmallIcon,
  ChevronRightSmallIcon,
  MinusIcon,
  PlusIcon,
} from "@comma/ui/components/icons";
import { Tooltip } from "@comma/ui/components/tooltip";
import {
  createSpring,
  placeSpring,
  springAtRest,
  springStateAt,
  type Spring,
} from "@comma/ui/motion";
import { isReducedMotionEnabled } from "@comma/ui/tokens";
import {
  useCallback,
  useEffect,
  useId,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  type KeyboardEvent as ReactKeyboardEvent,
  type PointerEvent as ReactPointerEvent,
} from "react";
import { Button as AriaButton } from "react-aria-components";

import { ThemeScope } from "../../themeScope";
import {
  drawSpaceDots,
  litSpaceDots,
  spaceDotField,
  type SpaceDotLight,
} from "./spaceThemeDots";
import {
  addPoint,
  beginLinkedDrag,
  clampToWheel,
  deriveSpaceChromeTokens,
  fromPolar,
  harmonyOf,
  moveAlone,
  moveLinked,
  removePoint,
  sameSpaceTheme,
  spaceThemeMaxPoints,
  spaceThemeModes,
  spaceThemePresets,
  swatchColors,
  pointUnder,
  overshoot,
  quietInkOf,
  presetOf,
  toPolar,
  wheelColorAt,
  withPoints,
  withPreset,
  wrapDegrees,
  type SpaceAppearance,
  type SpaceTheme,
  type SpaceThemeDrag,
  type SpaceThemeMode,
  type SpaceThemePreset,
  type SpaceThemePresetName,
  type SpaceThemePoint,
} from "./spaceThemeMath";

/* The panel, in CSS pixels. `space_theme_picker.pion` has the same numbers. */
const WHEEL_X = 144;
const WHEEL_Y = 116;
const WHEEL_RADIUS = 96;
const FIRST_SIZE = 28;
const REST_SIZE = 20;
const REACH = 26;
/** An amount's row, which is its track from end to end. */
const ROW_WIDTH = 288;
const ROW_PADDING = 12;
/** The bar inside the fill's edge: how far its left side is from it, and from the row's. */
const BAR_INSET = 9;
const BAR_START = 5;
/** The bar gives way to the words this near to it. */
const BAR_CLEAR = 8;
/** A press that moves no farther is a click. */
const CLICK_SLOP = 3;
/** A click this near to a whole tenth means it. */
const TENTH_REACH = 0.03125;
const DIGIT_HEIGHT = 20;
const PRESETS_IN_PAGE = 9;
/** The part of the presets' row that pages, and so the way from page to page. */
const PAGE_WIDTH = 240;
/** How far the pages show past their ends. */
const PAGE_OVERSHOOT = 16;
/** A trackpad does not say when the fingers leave it: this long without a move, in ms. */
const SWIPE_REST = 100;
/** How fast a swipe turns the page whatever its length, in pixels a second. */
const SWIPE_FLICK = 300;
/** Its speed is that of its last moves, in ms. */
const SWIPE_SPEED_OVER = 80;

const DEGREE = Math.PI / 180;
const HUE_STEP = 3;
const DEPTH_STEP = 0.03;
const AMOUNT_STEP = 0.02;
/** How far a row goes with a pull past its ends. */
const ROW_OVERSHOOT = 4;

/** Critically damped, 0.28s: what is drawn catches up with the theme and never passes it. */
const omega = (2 * Math.PI) / 0.28;
const settle = { stiffness: omega * omega, damping: 2 * omega };
/** The dots run a little behind the colors, critically damped as well. */
const trailOmega = (2 * Math.PI) / 0.26;
const trail = { stiffness: trailOmega * trailOmega, damping: 2 * trailOmega };
const liftOmega = (2 * Math.PI) / 0.24;
const lifting = { stiffness: liftOmega * liftOmega, damping: 2 * 0.86 * liftOmega };

const slots = [0, 1, 2] as const;
const amounts = ["intensity", "grain"] as const;
type Amount = (typeof amounts)[number];

const canvasX = (x: number) => WHEEL_X + (x - 0.5) * 2 * WHEEL_RADIUS;
const canvasY = (y: number) => WHEEL_Y + (y - 0.5) * 2 * WHEEL_RADIUS;
const wheelAt = (x: number, y: number) =>
  clampToWheel(
    0.5 + (x - WHEEL_X) / WHEEL_RADIUS / 2,
    0.5 + (y - WHEEL_Y) / WHEEL_RADIUS / 2
  );

const clamp01 = (value: number) => Math.min(1, Math.max(0, value));
const center: SpaceThemePoint = { x: 0.5, y: 0.5 };

/** What a pointer at `x` of a row says, and how far the row goes with one past its end. */
const amountAt = (x: number) => {
  const amount = clamp01(x / ROW_WIDTH);
  return { amount, past: overshoot(x - amount * ROW_WIDTH, ROW_OVERSHOOT) };
};
/** What a click there says: a whole tenth, if it is near one. */
const amountClicked = (x: number) => {
  const { amount } = amountAt(x);
  const tenth = Math.round(amount * 10) / 10;
  return Math.abs(amount - tenth) <= TENTH_REACH ? tenth : amount;
};

/** What a control draws ahead of or behind the theme, springing to nothing. */
type Lag = Spring;
const lagAt = (lag: Lag, now: number) => springStateAt(lag, now).position;
const addLag = (lag: Lag, now: number, by: number) => {
  const { position, velocity } = springStateAt(lag, now);
  lag.start = { position: position + by, velocity };
  lag.startTime = now;
  lag.target = 0;
};

interface Lags {
  readonly points: readonly {
    x: Lag;
    y: Lag;
    scale: Lag;
    /** Of the dots' light behind a color that is dragged. */
    trailX: Lag;
    trailY: Lag;
  }[];
  /** Of the dots' swell while a color is in the hand. */
  readonly lift: Lag;
  /** Of the fill's edge, in pixels. */
  readonly intensity: Lag;
  readonly grain: Lag;
  /** Of a row that was pulled past its end, in pixels. */
  readonly pull: Readonly<Record<Amount, Lag>>;
  /** Of the presets' pages, in pixels. */
  readonly pages: Lag;
}
const newLag = (spring = settle) => createSpring(spring, 0, 0);
const newLags = (): Lags => {
  return {
    points: slots.map(() => ({
      x: newLag(),
      y: newLag(),
      scale: newLag(),
      trailX: newLag(trail),
      trailY: newLag(trail),
    })),
    lift: newLag(lifting),
    intensity: newLag(),
    grain: newLag(),
    pull: { intensity: newLag(), grain: newLag() },
    pages: newLag(),
  };
};
const everyLag = (lags: Lags) => [
  ...lags.points.flatMap((point) => Object.values(point)),
  lags.lift,
  lags.intensity,
  lags.grain,
  ...Object.values(lags.pull),
  lags.pages,
];

interface Harmony {
  points: readonly SpaceThemePoint[];
  angles: readonly number[];
}

type Held =
  | {
      kind: "point";
      index: number;
      /** From the pointer to the held color's place, in canvas pixels. */
      grabX: number;
      grabY: number;
      alone: boolean;
      link: SpaceThemeDrag;
      /** The colors' angles before it, for a drag that is given up. */
      harmony: Harmony | null;
    }
  | {
      kind: Amount;
      /** Where the pointer went down. */
      x: number;
      y: number;
      /** A click so far, a drag from its next frame on, or a drag. */
      stage: "pressed" | "moved" | "dragged";
    };

/** Widths in an amount's row, in pixels. */
interface Words {
  label: number;
  digit: number;
  sign: number;
}

const widthOf = (element?: Element | null) =>
  element?.getBoundingClientRect().width ?? 0;

/** A preset's swatch: Plain's is the style sheet's. */
const swatchGround = (preset: SpaceThemePreset) => {
  const [first, second, third] = swatchColors(preset);
  if (!first || !second) return first;
  return third
    ? `linear-gradient(135deg, ${first} 15%, ${second} 50%, ${third} 85%)`
    : `linear-gradient(135deg, ${first} 25%, ${second} 75%)`;
};

/** Never changes, and the picker draws often. */
const swatchGrounds = new Map(
  spaceThemePresets.map((preset) => [preset.name, swatchGround(preset)])
);

const presetPages = Array.from(
  { length: Math.ceil(spaceThemePresets.length / PRESETS_IN_PAGE) },
  (_, page) =>
    spaceThemePresets.slice(page * PRESETS_IN_PAGE, (page + 1) * PRESETS_IN_PAGE)
);
const lastPage = presetPages.length - 1;
/** The page with the preset of these colors, or none for colors of one's own. */
const pageOf = (points: readonly SpaceThemePoint[]) => {
  const name = presetOf(points);
  const page = presetPages.findIndex((presets) =>
    presets.some((preset) => preset.name === name)
  );
  return page < 0 ? undefined : page;
};

/** A trackpad's sideways scroll over the presets, until it rests. */
interface Swipe {
  /** Where the fingers have the pages, in pixels: past the ends as well. */
  to: number;
  /** The last move, and the largest one. */
  last: number;
  peak: number;
  /** The pages have left it: what still comes is the system's own run-out. */
  spent: boolean;
  /** Its last moves, for its speed. */
  moves: { at: number; by: number }[];
}
/** Pixels a second. */
const speedOf = ({ moves }: Swipe) => {
  const [first, ...rest] = moves;
  const last = rest.at(-1);
  if (!first || !last || last.at <= first.at) return 0;
  return (rest.reduce((sum, { by }) => sum + by, 0) * 1000) / (last.at - first.at);
};
/** Where the pages are, but for their lag: at one of them, or with the fingers. */
const pagesAt = (page: number, swipe: Swipe | null) => {
  if (!swipe || swipe.spent) return page * PAGE_WIDTH;
  const { to } = swipe;
  const inside = Math.min(lastPage * PAGE_WIDTH, Math.max(0, to));
  return inside + overshoot(to - inside, PAGE_OVERSHOOT);
};

const digits = Array.from({ length: 10 }, (_, digit) => digit).join("\n");

/** Hundreds, tens and ones of a percentage; `null` where there is none to show. */
const digitsOf = (percent: number) => [
  percent >= 100 ? 1 : null,
  percent >= 10 ? Math.floor(percent / 10) % 10 : null,
  percent % 10,
];

export interface SpaceThemePickerProps {
  value: SpaceTheme;
  /** A change is made: once for a key or a press, once when a drag lets go. */
  onChange: (next: SpaceTheme) => void;
  /**
   * The theme at each frame of a drag. Paint it outside React
   * (`paintSpaceChrome`); `onChange` brings the one to keep.
   */
  onPreview?: (next: SpaceTheme) => void;
  /** The operating system's appearance, which `auto` follows. Not the app's setting. */
  systemAppearance: SpaceAppearance;
  /** It is on its way out: a drag still going on is given up. */
  isClosing?: boolean;
}

type Messages = ReturnType<typeof useCommaMessages>;

const presetLabelsOf = (m: Messages): Record<SpaceThemePresetName, string> => ({
  plain: m.space_theme_preset_plain(),
  mist: m.space_theme_preset_mist(),
  linen: m.space_theme_preset_linen(),
  sand: m.space_theme_preset_sand(),
  blush: m.space_theme_preset_blush(),
  clay: m.space_theme_preset_clay(),
  wisteria: m.space_theme_preset_wisteria(),
  glacier: m.space_theme_preset_glacier(),
  sage: m.space_theme_preset_sage(),
  midnight: m.space_theme_preset_midnight(),
  plum: m.space_theme_preset_plum(),
  dusk: m.space_theme_preset_dusk(),
  peony: m.space_theme_preset_peony(),
  honey: m.space_theme_preset_honey(),
  moss: m.space_theme_preset_moss(),
  forest: m.space_theme_preset_forest(),
  seaglass: m.space_theme_preset_seaglass(),
  aurora: m.space_theme_preset_aurora(),
});

/** What a theme is called: the preset it is, or Custom. */
export function spaceThemeName(m: Messages, { points }: Pick<SpaceTheme, "points">) {
  const preset = presetOf(points);
  return preset ? presetLabelsOf(m)[preset] : m.space_theme_custom();
}

/** Picks a Space's theme. Holds only the panel's content and ground: the caller places it. */
export function SpaceThemePicker({
  value,
  onChange,
  onPreview,
  systemAppearance,
  isClosing = false,
}: SpaceThemePickerProps) {
  const m = useCommaMessages();
  const hintId = useId();
  const [theme, setTheme] = useState(value);
  const [given, setGiven] = useState(value);
  if (given !== value) {
    setGiven(value);
    if (!sameSpaceTheme(theme, value)) setTheme(value);
  }
  const [page, setPage] = useState(() => pageOf(value.points) ?? 0);
  const panelRef = useRef<HTMLDivElement>(null);
  const presetsRef = useRef<HTMLDivElement>(null);
  const stripRef = useRef<HTMLDivElement>(null);
  const canvasRef = useRef<HTMLDivElement>(null);
  const dotsRef = useRef<HTMLCanvasElement>(null);
  /** Each color as it was last there, for the dots it leaves. */
  const lastColors = useRef<string[]>([]);
  const pointRefs = useRef<(HTMLSpanElement | null)[]>([]);
  const sliderRefs = useRef<Partial<Record<Amount, HTMLDivElement | null>>>({});
  const percentRefs = useRef<Partial<Record<Amount, HTMLSpanElement | null>>>({});
  /** How wide the words over each fill are: measured as the pointer comes, never in a frame. */
  const words = useRef<Partial<Record<Amount, Words>>>({});

  /** The theme on the screen: `theme`, or the drag's own while one goes on. */
  const shown = useRef(theme);
  const lags = useRef<Lags>(null);
  lags.current ??= newLags();
  const held = useRef<Held>(null);
  const pointer = useRef({ x: 0, y: 0, alone: false });
  const pulled = useRef(0);
  /** The page the presets are at, or on their way to: `page`, before React draws it. */
  const pageAt = useRef(page);
  const byArrow = useRef(false);
  const swipe = useRef<Swipe>(null);
  const swipeRest = useRef<CancelUiTimer>(undefined);
  /** Kept from drag to drag while the colors are the picker's own (`harmonyOf`). */
  const harmony = useRef<Harmony>(null);
  const anglesOf = useCallback(
    (points: readonly SpaceThemePoint[]) =>
      harmony.current?.points === points ? harmony.current.angles : harmonyOf(points),
    []
  );
  const frame = useRef<CancelUiTimer>(undefined);
  const release = useRef<() => void>(undefined);
  // What the panel holds of the app's own controls is drawn as the Space is.
  const scope = useMemo(
    () => deriveSpaceChromeTokens(theme, systemAppearance),
    [systemAppearance, theme]
  );
  const { isDark } = scope;
  const quiet = useMemo(() => quietInkOf(scope), [scope]);
  const latest = useRef({ theme, onChange, onPreview, isDark, quiet });
  useLayoutEffect(() => {
    latest.current = { theme, onChange, onPreview, isDark, quiet };
  });

  const paint = useCallback((now: number) => {
    const at = lags.current!;
    const { points } = shown.current;
    const lights: SpaceDotLight[] = [];
    const panel = panelRef.current;
    if (panel) {
      // In a drag the preset is left at once, not when it is kept.
      const custom = String(presetOf(points) === null);
      if (panel.dataset.custom !== custom) panel.dataset.custom = custom;
      const plain = String(points.length === 0);
      if (panel.dataset.plain !== plain) panel.dataset.plain = plain;
    }
    slots.forEach((slot) => {
      const node = pointRefs.current[slot];
      const lag = at.points[slot]!;
      if (!node) return;
      const point = points[slot];
      const scale = (point ? 1 : 0) + lagAt(lag.scale, now);
      // One taken off runs back into the first.
      const place = point ?? points[0] ?? center;
      const half = (slot === 0 ? FIRST_SIZE : REST_SIZE) / 2;
      const x = canvasX(place.x) + lagAt(lag.x, now) - half;
      const y = canvasY(place.y) + lagAt(lag.y, now) - half;
      node.style.transform = `translate3d(${x}px, ${y}px, 0) scale(${Math.max(0, scale)})`;
      // Nothing is seen of it at half its size or less, as of any size change here.
      const opacity = clamp01(scale * 2 - 1);
      node.style.opacity = String(opacity);
      node.style.visibility = opacity > 0 ? "visible" : "hidden";
      if (point) {
        const color = wheelColorAt(point.x, point.y);
        lastColors.current[slot] = color;
        node.style.setProperty("--space-point", color);
      }
      const color = lastColors.current[slot];
      if (scale > 0 && color)
        lights.push({
          x: x + half + lagAt(lag.trailX, now),
          y: y + half + lagAt(lag.trailY, now),
          color,
          size: scale,
        });
    });
    if (stripRef.current) {
      const x = pagesAt(pageAt.current, swipe.current) + lagAt(at.pages, now);
      stripRef.current.style.transform = `translate3d(${-x}px, 0, 0)`;
    }
    /** How far a row is filled, in pixels. */
    const filled = (kind: Amount) =>
      clamp01(shown.current[kind] + lagAt(at[kind], now) / ROW_WIDTH) * ROW_WIDTH;
    const context = dotsRef.current?.getContext("2d");
    if (context) {
      const look = latest.current;
      const { canvas } = context;
      const ratio = canvas.ownerDocument.defaultView?.devicePixelRatio ?? 1;
      const width = Math.round(spaceDotField.width * ratio);
      if (canvas.width !== width) {
        canvas.width = width;
        canvas.height = Math.round(spaceDotField.height * ratio);
      }
      context.setTransform(ratio, 0, 0, ratio, 0, 0);
      const intensity = filled("intensity") / ROW_WIDTH;
      const lift = (held.current?.kind === "point" ? 1 : 0) + lagAt(at.lift, now);
      drawSpaceDots(
        context,
        litSpaceDots(lights, { intensity, lift, isDark: look.isDark }),
        look.quiet
      );
    }
    for (const kind of amounts) {
      const percent = Math.round(shown.current[kind] * 100);
      const row = sliderRefs.current[kind]?.firstElementChild as HTMLElement | null;
      if (row) {
        const [fill, bar] = row.children as unknown as HTMLElement[];
        const end = filled(kind);
        const pull =
          lagAt(at.pull[kind], now) +
          (held.current?.kind === kind ? pulled.current : 0);
        row.style.transform = `translate3d(${pull}px, 0, 0)`;
        fill!.style.transform = `translate3d(${end - ROW_WIDTH}px, 0, 0)`;
        bar!.style.transform = `translate3d(${Math.max(BAR_START, end - BAR_INSET)}px, 0, 0)`;
        const wide = words.current[kind];
        if (wide) {
          const number = String(percent).length * wide.digit + wide.sign;
          const faint = String(
            end < ROW_PADDING + wide.label + BAR_CLEAR ||
              end > ROW_WIDTH - ROW_PADDING - number - BAR_CLEAR
          );
          if (bar!.dataset.faint !== faint) bar!.dataset.faint = faint;
        }
      }
      // Rolled into place, for a new text would lay the page out at each frame.
      digitsOf(percent).forEach((digit, index) => {
        const roll = percentRefs.current[kind]?.children[index]
          ?.firstElementChild as HTMLElement | null;
        if (!roll) return;
        roll.style.transform = `translateY(${-(digit ?? 0) * DIGIT_HEIGHT}px)`;
        roll.style.visibility = digit === null ? "hidden" : "visible";
      });
    }
  }, []);

  /** Where the held pointer has the theme now. */
  const follow = useCallback(() => {
    const drag = held.current;
    const from = shown.current;
    const { x, y, alone } = pointer.current;
    if (!drag) return from;
    if (drag.kind === "point") {
      const to = wheelAt(x + drag.grabX, y + drag.grabY);
      if (alone !== drag.alone) {
        drag.alone = alone;
        drag.link = beginLinkedDrag(from.points, drag.index, harmonyOf(from.points));
      }
      if (alone) {
        const points = moveAlone(from.points, drag.index, to.x, to.y);
        harmony.current = { points, angles: harmonyOf(points) };
        return withPoints(from, points);
      }
      const angles = anglesOf(from.points);
      const moved = moveLinked(from.points, drag.link, to.x, to.y);
      if (moved.points === from.points) return from;
      drag.link = moved.drag;
      harmony.current = { points: moved.points, angles };
      return withPoints(from, moved.points);
    }
    if (drag.stage === "pressed") return from;
    const { amount, past } = amountAt(x);
    if (drag.stage === "moved") {
      // The fill was not under the pointer: it runs there, and is held from there.
      drag.stage = "dragged";
      const now = uiClock.monotonic();
      const at = lags.current!;
      addLag(at[drag.kind], now, (from[drag.kind] - amount) * ROW_WIDTH);
      addLag(at.pull[drag.kind], now, -past);
    }
    pulled.current = past;
    return amount === from[drag.kind] ? from : { ...from, [drag.kind]: amount };
  }, [anglesOf]);

  /** The colors are where the pointer has them; the dots catch up. */
  const trailBehind = useCallback(
    (
      before: readonly SpaceThemePoint[],
      after: readonly SpaceThemePoint[],
      now: number
    ) =>
      slots.forEach((slot) => {
        // One that comes leaves the first color, and one that goes runs back into it.
        const from = before[slot] ?? before[0] ?? center;
        const to = after[slot] ?? after[0] ?? center;
        const { trailX, trailY } = lags.current!.points[slot]!;
        addLag(trailX, now, canvasX(from.x) - canvasX(to.x));
        addLag(trailY, now, canvasY(from.y) - canvasY(to.y));
      }),
    []
  );

  const tick = useCallback(
    (now: number) => {
      frame.current = undefined;
      if (held.current) {
        const next = follow();
        if (next !== shown.current) {
          trailBehind(shown.current.points, next.points, now);
          shown.current = next;
          latest.current.onPreview?.(next);
        }
      }
      let moving = false;
      const reduced = isReducedMotionEnabled();
      for (const lag of everyLag(lags.current!)) {
        if (reduced || springAtRest(springStateAt(lag, now), 0, 0.01, 0.1))
          placeSpring(lag, now, 0);
        else moving = true;
      }
      paint(now);
      if (moving) frame.current = uiClock.frame(tick);
    },
    [follow, paint, trailBehind]
  );
  const wake = useCallback(() => {
    frame.current ??= uiClock.frame(tick);
  }, [tick]);

  /** Shows `next`, each control springing there from where it is drawn now. */
  const show = useCallback(
    (next: SpaceTheme) => {
      const now = uiClock.monotonic();
      const before = shown.current;
      const at = lags.current!;
      slots.forEach((slot) => {
        const was = before.points[slot];
        const is = next.points[slot];
        const lag = at.points[slot]!;
        if (was && !is) addLag(lag.scale, now, 1);
        if (!was && is) addLag(lag.scale, now, -1);
        // One that comes leaves the first color, and one that goes runs back into it.
        const from = was ?? before.points[0] ?? center;
        const to = is ?? next.points[0] ?? center;
        addLag(lag.x, now, canvasX(from.x) - canvasX(to.x));
        addLag(lag.y, now, canvasY(from.y) - canvasY(to.y));
      });
      for (const kind of amounts)
        addLag(at[kind], now, (before[kind] - next[kind]) * ROW_WIDTH);
      shown.current = next;
      wake();
    },
    [wake]
  );

  /**
   * Brings a page, from where the pages are drawn now and as fast as they go, or as
   * they are thrown: only toward the page, and never so fast that they would pass it.
   */
  const turnTo = useCallback(
    (next: number, thrown?: number) => {
      const from = pagesAt(pageAt.current, swipe.current);
      if (swipe.current) swipe.current.spent = true;
      const lag = lags.current!.pages;
      addLag(lag, uiClock.monotonic(), from - next * PAGE_WIDTH);
      if (thrown !== undefined) {
        const { position, velocity } = lag.start;
        const toward = -Math.sign(position);
        const speed = Math.max(0, (velocity + thrown) * toward);
        lag.start = {
          position,
          velocity: toward * Math.min(speed, omega * Math.abs(position)),
        };
      }
      pageAt.current = next;
      setPage(next);
      wake();
    },
    [wake]
  );
  const turnBy = (pages: 1 | -1) => {
    byArrow.current = true;
    turnTo(Math.min(lastPage, Math.max(0, pageAt.current + pages)));
  };
  // Not React's `onWheel`, which cannot keep the browser from going back a page.
  useEffect(() => {
    const row = presetsRef.current;
    /** To the page a flick goes to, or the nearest one. */
    const settleSwipe = (going: Swipe, thrown: number) => {
      const speed = speedOf(going);
      const at = going.to / PAGE_WIDTH;
      let next = Math.round(at);
      if (speed > SWIPE_FLICK) next = Math.ceil(at);
      if (speed < -SWIPE_FLICK) next = Math.floor(at);
      turnTo(Math.min(lastPage, Math.max(0, next)), thrown);
    };
    const scroll = (event: WheelEvent) => {
      const { deltaX } = event;
      const size = Math.abs(deltaX);
      if (event.ctrlKey || event.deltaMode !== 0) return;
      if (!swipe.current && size <= Math.abs(event.deltaY)) return;
      event.preventDefault();
      swipeRest.current?.();
      swipeRest.current = uiClock.after(SWIPE_REST, () => {
        // It has stood still since: a flick here is of a trackpad with no run-out.
        if (swipe.current && !swipe.current.spent) settleSwipe(swipe.current, 0);
        swipe.current = null;
      });
      let going = swipe.current;
      // Fingers again, not the run-out: it turns back, or speeds up.
      const anew =
        going?.spent &&
        (deltaX * going.last < 0 || size > Math.abs(going.last) * 2 + 4);
      if (!going || anew) {
        going = {
          to: pageAt.current * PAGE_WIDTH,
          last: 0,
          peak: 0,
          spent: false,
          moves: [],
        };
        swipe.current = going;
      }
      if (deltaX !== 0) going.last = deltaX;
      if (going.spent) return;
      going.to += deltaX;
      going.peak = Math.max(going.peak, size);
      const now = uiClock.monotonic();
      going.moves.push({ at: now, by: deltaX });
      going.moves = going.moves.filter(({ at }) => now - at <= SWIPE_SPEED_OVER);
      const speed = speedOf(going);
      const past = going.to < 0 || going.to > lastPage * PAGE_WIDTH;
      // Half as fast as it was, the fingers have left it. Past an end its run-out
      // would hold the pages there for as long as it lasts.
      if (size < going.peak / 2 && (past || Math.abs(speed) > SWIPE_FLICK))
        settleSwipe(going, speed);
      else wake();
    };
    row?.addEventListener("wheel", scroll, { passive: false });
    return () => {
      row?.removeEventListener("wheel", scroll);
      swipeRest.current?.();
    };
  }, [turnTo, wake]);
  // An arrow is off at its end, and would take the focus with it.
  useLayoutEffect(() => {
    if (!byArrow.current) return;
    byArrow.current = false;
    const row = presetsRef.current;
    const other = page === 0 ? row?.lastElementChild : row?.firstElementChild;
    if (page === 0 || page === lastPage) (other as HTMLElement | undefined)?.focus();
  }, [page]);

  const commit = useCallback((next: SpaceTheme) => {
    setTheme(next);
    latest.current.onChange(next);
  }, []);
  const change = useCallback(
    (next: SpaceTheme) => {
      if (held.current || sameSpaceTheme(next, shown.current)) return;
      show(next);
      commit(next);
    },
    [commit, show]
  );

  /** Shows a theme that is not of this panel's making, and the page it is on. */
  const bring = useCallback(
    (next: SpaceTheme) => {
      show(next);
      turnTo(pageOf(next.points) ?? pageAt.current);
    },
    [show, turnTo]
  );
  // A theme from outside: another client's, or an undo. A drag going on keeps its own.
  useLayoutEffect(() => {
    if (held.current || sameSpaceTheme(shown.current, theme)) return;
    bring(theme);
  }, [bring, theme]);
  useLayoutEffect(() => {
    paint(uiClock.monotonic());
  }, [isDark, paint, quiet]);
  // Another screen, or the page's zoom: the dots are drawn for its pixels.
  useEffect(() => {
    const view = canvasRef.current?.ownerDocument.defaultView;
    const repaint = () => paint(uiClock.monotonic());
    view?.addEventListener("resize", repaint);
    return () => view?.removeEventListener("resize", repaint);
  }, [paint]);
  useLayoutEffect(() => {
    if (isClosing) release.current?.();
  }, [isClosing]);
  useEffect(
    () => () => {
      release.current?.();
      frame.current?.();
      frame.current = undefined;
    },
    []
  );

  /**
   * Holds the pointer wherever it goes, off the panel or the window. Only its letting
   * go keeps the drag: Escape, or a pointer that is taken away, gives it up.
   */
  const hold = (
    event: ReactPointerEvent<HTMLElement>,
    origin: { x: number; y: number },
    drag: Held,
    grabbed: HTMLElement | null,
    start: SpaceTheme
  ) => {
    const target = event.currentTarget;
    const view = target.ownerDocument.defaultView ?? window;
    const { pointerId } = event;
    held.current = drag;
    if (drag.kind === "point") addLag(lags.current!.lift, uiClock.monotonic(), -1);
    if (grabbed) grabbed.dataset.held = "true";
    const track = (moved: { clientX: number; clientY: number; altKey: boolean }) => {
      const x = moved.clientX - origin.x;
      const y = moved.clientY - origin.y;
      pointer.current = { x, y, alone: moved.altKey };
      if (drag.kind === "point" || drag.stage !== "pressed") return;
      if (Math.abs(x - drag.x) > CLICK_SLOP || Math.abs(y - drag.y) > CLICK_SLOP)
        drag.stage = "moved";
    };
    const move = (moved: PointerEvent) => {
      if (moved.pointerId !== pointerId) return;
      track(moved);
      wake();
    };
    const letGo = () => {
      held.current = null;
      release.current = undefined;
      if (grabbed) delete grabbed.dataset.held;
      const now = uiClock.monotonic();
      if (pulled.current !== 0 && drag.kind !== "point")
        addLag(lags.current!.pull[drag.kind], now, pulled.current);
      pulled.current = 0;
      if (drag.kind === "point") addLag(lags.current!.lift, now, 1);
      wake();
      view.removeEventListener("pointermove", move);
      view.removeEventListener("pointerup", up);
      view.removeEventListener("pointercancel", cancel);
      view.removeEventListener("keydown", escape, true);
      view.removeEventListener("blur", giveUp);
      target.removeEventListener("lostpointercapture", cancel);
      if (target.hasPointerCapture?.(pointerId))
        target.releasePointerCapture(pointerId);
    };
    /** Back to the theme that is kept: the one before the drag, or one from outside. */
    const goBack = () => {
      const { theme: kept } = latest.current;
      if (sameSpaceTheme(shown.current, kept)) return;
      latest.current.onPreview?.(kept);
      if (sameSpaceTheme(start, kept)) show(kept);
      else bring(kept);
    };
    const giveUp = () => {
      letGo();
      if (drag.kind === "point") harmony.current = drag.harmony;
      goBack();
    };
    const cancel = (taken: PointerEvent) => {
      if (taken.pointerId === pointerId) giveUp();
    };
    // Heard before the popover, which shuts on it.
    const escape = ({ key }: KeyboardEvent) => {
      if (key === "Escape") giveUp();
    };
    const up = (moved: PointerEvent) => {
      if (moved.pointerId !== pointerId) return;
      const next = follow();
      letGo();
      if (next !== shown.current) latest.current.onPreview?.(next);
      trailBehind(shown.current.points, next.points, uiClock.monotonic());
      shown.current = next;
      if (sameSpaceTheme(next, start)) goBack();
      else commit(next);
      if (drag.kind !== "point" && drag.stage === "pressed")
        change({ ...shown.current, [drag.kind]: amountClicked(drag.x) });
    };
    release.current = giveUp;
    view.addEventListener("pointermove", move);
    view.addEventListener("pointerup", up);
    view.addEventListener("pointercancel", cancel);
    view.addEventListener("keydown", escape, true);
    view.addEventListener("blur", giveUp);
    target.addEventListener("lostpointercapture", cancel);
    try {
      target.setPointerCapture(pointerId);
    } catch {
      // The pointer is already gone, or is a test's: the window's listeners suffice.
    }
    track(event);
    wake();
  };

  const holdPoint = (event: ReactPointerEvent<HTMLElement>) => {
    if (event.button !== 0 || !canvasRef.current) return;
    if ((event.target as Element).closest("[data-space-control]")) return;
    release.current?.();
    const box = canvasRef.current.getBoundingClientRect();
    const x = event.clientX - box.left;
    const y = event.clientY - box.top;
    const start = shown.current;
    const { current: harmonyBefore } = harmony;
    const to = wheelAt(x, y);
    // Plain takes its first color where it is pressed.
    if (start.points.length === 0) show(withPoints(start, [to]));
    const { points } = shown.current;
    const centers = points.map((point) => ({
      x: canvasX(point.x),
      y: canvasY(point.y),
    }));
    const under = pointUnder(centers, x, y, {
      first: FIRST_SIZE / 2,
      rest: REST_SIZE / 2,
      reach: REACH,
    });
    const index = Math.max(0, under);
    const angles = anglesOf(points);
    let grab = { x: 0, y: 0 };
    if (under >= 0) grab = { x: centers[index]!.x - x, y: centers[index]!.y - y };
    else {
      // A press on the open wheel brings the first color to it.
      const next = event.altKey
        ? moveAlone(points, 0, to.x, to.y)
        : moveLinked(points, beginLinkedDrag(points, 0, angles), to.x, to.y).points;
      harmony.current = {
        points: next,
        angles: event.altKey ? harmonyOf(next) : angles,
      };
      show(withPoints(start, next));
    }
    if (shown.current !== start) latest.current.onPreview?.(shown.current);
    const node = pointRefs.current[index] ?? null;
    node?.focus({ preventScroll: true });
    event.preventDefault();
    const now = shown.current.points;
    hold(
      event,
      { x: box.left, y: box.top },
      {
        kind: "point",
        index,
        grabX: grab.x,
        grabY: grab.y,
        alone: event.altKey,
        link: beginLinkedDrag(now, index, anglesOf(now)),
        harmony: harmonyBefore,
      },
      node,
      start
    );
  };

  const moveByKey = (event: ReactKeyboardEvent, index: number) => {
    if (event.ctrlKey || event.metaKey || held.current) return;
    const { points } = shown.current;
    if ((event.key === "Delete" || event.key === "Backspace") && index > 0) {
      event.preventDefault();
      pointRefs.current[index - 1]?.focus();
      change(removePoint(shown.current, index));
      return;
    }
    const step = event.shiftKey ? 5 : 1;
    const turn = event.key === "ArrowRight" ? 1 : event.key === "ArrowLeft" ? -1 : 0;
    const reach = event.key === "ArrowUp" ? 1 : event.key === "ArrowDown" ? -1 : 0;
    const point = points[index];
    if ((turn === 0 && reach === 0) || !point) return;
    event.preventDefault();
    const { angle, radius } = toPolar(point.x, point.y);
    const angles = anglesOf(points);
    const link = beginLinkedDrag(points, index, angles);
    const to = fromPolar(
      (radius > 0 ? angle : link.lastAngle) + turn * step * HUE_STEP * DEGREE,
      radius + reach * step * DEPTH_STEP
    );
    const next = event.altKey
      ? moveAlone(points, index, to.x, to.y)
      : moveLinked(points, link, to.x, to.y).points;
    if (next === points) return;
    harmony.current = { points: next, angles: event.altKey ? harmonyOf(next) : angles };
    change(withPoints(shown.current, next));
  };

  /** Plain has no color for the intensity to act on. */
  const isOff = (kind: Amount) =>
    kind === "intensity" && shown.current.points.length === 0;
  /** The words' widths, for the bar to keep clear of. */
  const measure = (row: HTMLElement, kind: Amount) => {
    const percent = percentRefs.current[kind];
    words.current[kind] = {
      label: widthOf(row.querySelector("[data-label]")),
      digit: widthOf(percent?.firstElementChild),
      sign: widthOf(percent?.lastElementChild),
    };
    paint(uiClock.monotonic());
  };

  const holdAmount = (event: ReactPointerEvent<HTMLElement>, kind: Amount) => {
    if (event.button !== 0 || isOff(kind)) return;
    release.current?.();
    const slider = event.currentTarget;
    const { left, top } = slider.getBoundingClientRect();
    slider.focus({ preventScroll: true });
    // Opened under a still pointer, it has not come in.
    if (!words.current[kind]) measure(slider, kind);
    event.preventDefault();
    hold(
      event,
      { x: left, y: top },
      { kind, x: event.clientX - left, y: event.clientY - top, stage: "pressed" },
      slider,
      shown.current
    );
  };
  const amountByKey = (event: ReactKeyboardEvent, kind: Amount) => {
    if (event.ctrlKey || event.metaKey || held.current || isOff(kind)) return;
    const amount = shown.current[kind];
    const step = AMOUNT_STEP * (event.shiftKey ? 5 : 1);
    const next = {
      ArrowRight: amount + step,
      ArrowUp: amount + step,
      ArrowLeft: amount - step,
      ArrowDown: amount - step,
      PageUp: amount + AMOUNT_STEP * 5,
      PageDown: amount - AMOUNT_STEP * 5,
      Home: 0,
      End: 1,
    }[event.key];
    if (next === undefined) return;
    event.preventDefault();
    const kept = clamp01(Math.round(next * 100) / 100);
    if (kept !== amount) change({ ...shown.current, [kind]: kept });
  };

  const modeLabels: Record<SpaceThemeMode, string> = {
    auto: m.settings_appearance_system(),
    light: m.settings_appearance_light(),
    dark: m.settings_appearance_dark(),
  };
  const amountLabels: Record<Amount, string> = {
    intensity: m.space_theme_intensity(),
    grain: m.space_theme_grain(),
  };
  const presetLabels = presetLabelsOf(m);
  const chosen = presetOf(theme.points);

  return (
    <ThemeScope
      aria-label={m.space_theme_picker()}
      className="comma-space-theme-picker"
      hue={scope.hue ?? undefined}
      mode={isDark ? "dark" : "light"}
      // A press focuses what it holds, without the ring that is for keys.
      onKeyDownCapture={({ currentTarget }) => delete currentTarget.dataset.pressed}
      onPointerDownCapture={({ currentTarget }) => {
        currentTarget.dataset.pressed = "true";
      }}
      ref={panelRef}
      role="group"
    >
      <div className="comma-space-theme-picker__head">
        <div className="comma-space-theme-picker__name">
          <span>{spaceThemeName(m, theme)}</span>
          <span aria-hidden="true">{m.space_theme_custom()}</span>
        </div>
        <ButtonGroup
          aria-label={m.space_theme_mode()}
          items={spaceThemeModes.map((mode) => ({ id: mode, label: modeLabels[mode] }))}
          onChange={(mode) =>
            change({ ...shown.current, mode: mode as SpaceThemeMode })
          }
          shape="pill"
          size="medium"
          value={theme.mode}
          variant="segmented"
        />
      </div>
      <div
        aria-describedby={hintId}
        aria-label={m.space_theme_canvas()}
        className="comma-space-theme-picker__canvas"
        onPointerDown={holdPoint}
        ref={canvasRef}
        role="group"
      >
        <canvas aria-hidden="true" ref={dotsRef} />
        <span hidden id={hintId}>
          {m.space_theme_canvas_hint()}
        </span>
        {slots.map((slot) => {
          const point = theme.points[slot];
          const { angle, radius } = toPolar(point?.x ?? 0.5, point?.y ?? 0.5);
          const hue = Math.round(wrapDegrees(angle / DEGREE)) % 360;
          return (
            <span
              aria-hidden={point ? undefined : true}
              aria-label={m.space_theme_color({ index: String(slot + 1) })}
              aria-valuemax={359}
              aria-valuemin={0}
              aria-valuenow={hue}
              aria-valuetext={m.space_theme_color_value({
                hue: String(hue),
                depth: String(Math.round(radius * 100)),
              })}
              className="comma-space-theme-picker__point"
              data-first={slot === 0 ? "" : undefined}
              key={slot}
              onKeyDown={(event) => moveByKey(event, slot)}
              role="slider"
              tabIndex={point ? 0 : -1}
              ref={(node) => {
                pointRefs.current[slot] = node;
              }}
            />
          );
        })}
        <div className="comma-space-theme-picker__count" data-space-control="">
          <AriaButton
            aria-label={m.space_theme_color_remove()}
            className="comma-space-theme-picker__button"
            isDisabled={theme.points.length <= 1}
            onPress={() => change(removePoint(shown.current))}
          >
            <MinusIcon aria-hidden />
          </AriaButton>
          <AriaButton
            aria-label={m.space_theme_color_add()}
            className="comma-space-theme-picker__button"
            isDisabled={theme.points.length >= spaceThemeMaxPoints}
            onPress={() => change(addPoint(shown.current))}
          >
            <PlusIcon aria-hidden />
          </AriaButton>
        </div>
      </div>
      <div
        aria-label={m.settings_theme_custom_swatches()}
        className="comma-space-theme-picker__presets"
        ref={presetsRef}
        role="group"
      >
        <AriaButton
          aria-label={m.space_theme_presets_previous()}
          className="comma-space-theme-picker__button"
          isDisabled={page === 0}
          onPress={() => turnBy(-1)}
        >
          <ChevronLeftSmallIcon aria-hidden />
        </AriaButton>
        <div className="comma-space-theme-picker__pages">
          <div ref={stripRef}>
            {presetPages.map((presets, index) => (
              <div inert={index !== page} key={presets[0]?.name}>
                {presets.map((preset) => (
                  <Tooltip
                    content={presetLabels[preset.name]}
                    key={preset.name}
                    placement="top"
                  >
                    <AriaButton
                      aria-label={presetLabels[preset.name]}
                      aria-pressed={chosen === preset.name}
                      className="comma-space-theme-picker__swatch"
                      onPress={() => change(withPreset(shown.current, preset))}
                    >
                      <span style={{ background: swatchGrounds.get(preset.name) }} />
                    </AriaButton>
                  </Tooltip>
                ))}
              </div>
            ))}
          </div>
        </div>
        <AriaButton
          aria-label={m.space_theme_presets_next()}
          className="comma-space-theme-picker__button"
          isDisabled={page === lastPage}
          onPress={() => turnBy(1)}
        >
          <ChevronRightSmallIcon aria-hidden />
        </AriaButton>
      </div>
      {amounts.map((kind) => {
        const percent = Math.round(theme[kind] * 100);
        const off = kind === "intensity" && theme.points.length === 0;
        return (
          <div
            aria-disabled={off || undefined}
            aria-label={amountLabels[kind]}
            aria-valuemax={100}
            aria-valuemin={0}
            aria-valuenow={percent}
            aria-valuetext={`${percent}%`}
            className="comma-space-theme-picker__amount"
            data-amount={kind}
            key={kind}
            onKeyDown={(event) => amountByKey(event, kind)}
            onPointerDown={(event) => holdAmount(event, kind)}
            onPointerEnter={(event) => measure(event.currentTarget, kind)}
            ref={(node) => {
              sliderRefs.current[kind] = node;
            }}
            role="slider"
            tabIndex={off ? -1 : 0}
          >
            <span aria-hidden="true" className="comma-space-theme-picker__row">
              <span className="comma-space-theme-picker__fill" />
              <span className="comma-space-theme-picker__bar" />
              <span data-label="">{amountLabels[kind]}</span>
              <span
                className="comma-space-theme-picker__percent"
                ref={(node) => {
                  percentRefs.current[kind] = node;
                }}
              >
                {["hundreds", "tens", "ones"].map((place) => (
                  <span key={place}>
                    <span>{digits}</span>
                  </span>
                ))}
                <span>%</span>
              </span>
            </span>
          </div>
        );
      })}
    </ThemeScope>
  );
}
