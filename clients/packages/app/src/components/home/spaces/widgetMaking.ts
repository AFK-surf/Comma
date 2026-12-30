import { uiClock } from "@comma/ui/clock";
import {
  easingFunction,
  isReducedMotionEnabled,
  motionEasing,
  motionLoopRate,
  motionWidgetCast,
  motionWidgetGrid,
  subscribeToReducedMotion,
} from "@comma/ui/tokens";
import { startMoving, stopMoving, type HomeMover } from "./homeMotion";
import type { HomeWidgetSize } from "./widgetGrid";

/**
 * What is drawn on the grid of a widget being made, and its page landing there.
 * The numbers and the layouts are `motionWidgetGrid`'s and `motionWidgetCast`'s;
 * when each thing in a scene moves is said once here and once in Pion's
 * `home_widget_being_made.pion`, so both clients draw the same.
 */

/** A light is 4.2 across and its glow 14; a hairline stroke is 0.85 wide, a node 2.6. */
const light = 4.2;
const glow = 14;
const stroke = 0.85;
const node = 2.6;
/** What fades is drawn as pieces over each other, each this strong. */
const glowDiscs = 2;
const glowAlpha = 0.045;
const trailPieces = 3;
const layer = 0.17;
const fill = 0.065;
/** How far the lines round a crossing light up as a light lands there, in cells. */
const sparkCells = 1.75;
/** Where a scene stands whole, for one that may not move. */
const stillBeat = 5.5;
/** The width of a grid's line. */
const line = 0.75;

/** How far out of focus the page starts, in px. */
const pageBlur = 4;
/** The sheen: how it leans, in radians, how wide it is and how strong. */
const sheen = { lean: 0.35, wide: 80, ink: 0.095 };
const flashInk = 0.22;
/** The card's edge as it lights up: how wide and how strong, over each other. */
const edges = [
  [1, 0.32],
  [2.25, 0.08],
  [4.5, 0.04],
] as const;
const corner = 20;

const { beat, dim, rows, scene, small, stagger } = motionWidgetGrid;
const { damping, duration, from: drawnIn, gather, response } = motionWidgetCast;

type Cell = readonly [column: number, row: number];
type Point = readonly [x: number, y: number];
interface Pen {
  path: readonly Cell[];
  to: Cell;
  bars: readonly (readonly [column: number, foot: number, tall: number])[];
}
interface Size {
  width: number;
  height: number;
}

const ease = easingFunction(motionEasing.lightSweep);
/** How far what goes from `from` to `to` is at `at`. */
const way = (at: number, from: number, to: number) =>
  at <= from ? 0 : at >= to ? 1 : ease((at - from) / (to - from));

/**
 * Where the card of the widget `id` stands in the scenes as it starts, in
 * beats, and whether it is drawn the other way round: two side by side go their
 * own ways.
 */
export function makingStarts(id: string) {
  let hash = 0;
  for (let i = 0; i < id.length; i += 1) hash = (hash * 31 + id.charCodeAt(i)) % 9973;
  hash %= 24;
  const late = Math.floor(hash / 3);
  return { at: (hash % 3) * scene + late * 0.5, turned: late % 2 === 1 };
}

/** Reusable zero-allocation frame painter for one card's grid. */
class MakingPage {
  /** How strong all of what is drawn next is. */
  strength = 1;
  private ink!: CanvasRenderingContext2D;
  private columns = 0;
  private width = -1;
  private height = -1;
  private ratio = -1;
  private turned = false;
  private cellX = 0;
  private cellY = 0;
  private xs = new Float64Array(16);
  private ys = new Float64Array(rows + 1);
  private lastAlpha = -1;

  prepare(
    ink: CanvasRenderingContext2D,
    columns: number,
    size: Size,
    turned: boolean,
    ratio: number
  ) {
    this.ink = ink;
    this.lastAlpha = -1;
    if (
      this.columns === columns &&
      this.width === size.width &&
      this.height === size.height &&
      this.ratio === ratio &&
      this.turned === turned
    )
      return;
    this.columns = columns;
    this.width = size.width;
    this.height = size.height;
    this.ratio = ratio;
    this.turned = turned;
    this.cellX = size.width / columns;
    this.cellY = size.height / rows;
    if (this.xs.length <= columns) this.xs = new Float64Array(columns + 1);
    for (let c = 0; c <= columns; c += 1) {
      const col = turned ? columns - c : c;
      this.xs[c] =
        Math.round(((size.width * col) / columns - line / 2) * ratio) / ratio +
        line / 2;
    }
    for (let r = 0; r <= rows; r += 1) {
      this.ys[r] =
        Math.round(((size.height * r) / rows - line / 2) * ratio) / ratio + line / 2;
    }
  }

  private gx(c: number) {
    return this.xs[c]!;
  }

  private gy(r: number) {
    return this.ys[r]!;
  }

  private setAlpha(alpha: number) {
    const a = alpha * this.strength;
    if (Math.abs(a - this.lastAlpha) > 1e-4) {
      this.ink.globalAlpha = a;
      this.lastAlpha = a;
    }
  }

  private box(x: number, y: number, width: number, height: number, alpha: number) {
    this.setAlpha(alpha);
    this.ink.fillRect(x, y, width, height);
  }

  disc(x: number, y: number, across: number, alpha: number) {
    if (alpha <= 0) return;
    this.setAlpha(alpha);
    this.ink.beginPath();
    this.ink.arc(x, y, across / 2, 0, 2 * Math.PI);
    this.ink.fill();
  }

  /** A stroke of the grid's own line from one place on it to another. */
  private stroke(x0: number, y0: number, x1: number, y1: number, alpha: number) {
    const width = Math.abs(x1 - x0);
    const height = Math.abs(y1 - y0);
    if (alpha <= 0 || width + height < 0.05) return;
    const half = stroke / 2;
    if (width >= height) this.box(x0 < x1 ? x0 : x1, y0 - half, width, stroke, alpha);
    else this.box(x0 - half, y0 < y1 ? y0 : y1, stroke, height, alpha);
  }

  /** A crossing as a light lands on it at the beat `lands`: the lines round it light up. */
  private spark(x: number, y: number, t: number, lands: number) {
    const comes = way(t, lands - 0.25, lands + 0.75);
    const lit = comes * (1 - way(t, lands + 0.75, lands + 2.25));
    if (lit <= 0) return;
    const reach = sparkCells * (0.3 + 0.7 * comes);
    const a = 0.6 * layer * lit;
    for (let i = 0; i < trailPieces; i += 1) {
      const far = (reach * (trailPieces - i)) / trailPieces;
      const across = far * this.cellX;
      const down = far * this.cellY;
      this.stroke(x - across, y, x + across, y, a);
      this.stroke(x, y - down, x, y + down, a);
    }
  }

  private cornerEdge(
    ax: number,
    ay: number,
    bx: number,
    by: number,
    tx: number,
    ty: number,
    sinks: number,
    first: number,
    second: number,
    last: number,
    inkAlpha: number,
    turnNodeAlpha: number
  ) {
    this.stroke(
      ax + (tx - ax) * sinks,
      ay + (ty - ay) * sinks,
      ax + (tx - ax) * first,
      ay + (ty - ay) * first,
      inkAlpha
    );
    this.stroke(
      tx + (bx - tx) * last,
      ty + (by - ty) * last,
      tx + (bx - tx) * second,
      ty + (by - ty) * second,
      inkAlpha
    );
    this.disc(tx, ty, node, turnNodeAlpha);
  }

  /** What a pen has drawn at `t` beats of its scene. */
  block({ bars, path, to }: Pen, t: number) {
    if (t <= 0 || t >= scene) return;
    const legs = path.length - 1;
    const start = path[legs]!;
    const ax = this.gx(start[0]);
    const ay = this.gy(start[1]);
    const bx = this.gx(to[0]);
    const by = this.gy(to[1]);
    const sinks = way(t, 6.5, 7.5);
    const lit =
      way(t, 3.5, 4.5) *
      (1 - 0.3 * way(t, 4.5, 5.5) + 0.3 * way(t, 5.5, 6.5)) *
      (1 - sinks);
    if (lit > 0)
      this.box(
        ax < bx ? ax : bx,
        ay < by ? ay : by,
        Math.abs(bx - ax),
        Math.abs(by - ay),
        fill * lit
      );
    for (let i = 0; i < bars.length; i += 1) {
      const bar = bars[i]!;
      const up = way(t, 4 + 0.15 * i, 5 + 0.15 * i) - sinks;
      if (up <= 0) continue;
      const x0 = this.gx(bar[0]);
      const x1 = this.gx(bar[0] + 1);
      const y = this.gy(bar[1]);
      const top = this.gy(bar[1] - bar[2]);
      const height = up * (y - top);
      this.box(
        (x0 < x1 ? x0 : x1) + 2,
        y - height,
        Math.abs(x1 - x0) - 4,
        height,
        1.6 * fill
      );
    }
    // The trail, whose end follows half a beat behind.
    for (let leg = 0; leg < legs; leg += 1) {
      const from = 2 - legs + leg;
      const pCell = path[leg]!;
      const qCell = path[leg + 1]!;
      const px = this.gx(pCell[0]);
      const py = this.gy(pCell[1]);
      const qx = this.gx(qCell[0]);
      const qy = this.gy(qCell[1]);
      const hk = way(t, from, from + 1);
      const tk = way(t, from + 0.5, from + 1.5);
      if (hk <= tk) continue;
      const hx = px + (qx - px) * hk;
      const hy = py + (qy - py) * hk;
      const tx = px + (qx - px) * tk;
      const ty = py + (qy - py) * tk;
      for (let i = 0; i < trailPieces; i += 1) {
        const k = i / trailPieces;
        this.stroke(tx + (hx - tx) * k, ty + (hy - ty) * k, hx, hy, layer);
      }
    }
    // The edges, across first and down first; they go back into the light at the
    // end the way they were drawn.
    const inkAlpha = 0.48 - 0.22 * way(t, 4, 5);
    const first = way(t, 2, 3);
    const second = way(t, 3, 4);
    const last = way(t, 7, 8);
    const turnNodeAlpha = 0.55 * way(t, 2.5, 3.5) * (1 - last);
    this.cornerEdge(
      ax,
      ay,
      bx,
      by,
      bx,
      ay,
      sinks,
      first,
      second,
      last,
      inkAlpha,
      turnNodeAlpha
    );
    this.cornerEdge(
      ax,
      ay,
      bx,
      by,
      ax,
      by,
      sinks,
      first,
      second,
      last,
      inkAlpha,
      turnNodeAlpha
    );
    this.disc(ax, ay, node, 0.55 * way(t, 1.5, 2.5) * (1 - sinks));
    this.spark(ax, ay, t, 2);
    this.spark(bx, by, t, 4);
  }

  /** Draws one pen's two lights without allocating tuples. */
  drawLights(
    { path, to }: Pen,
    t: number,
    midX: number,
    midY: number,
    met: number,
    out: number
  ) {
    const legs = path.length - 1;
    const from = 2 - legs;
    let lit = way(t, from, from + 1) - way(t, 4, 5);
    let x0: number;
    let y0: number;
    let x1: number;
    let y1: number;
    if (t < 2) {
      let cx = this.gx(path[0]![0]);
      let cy = this.gy(path[0]![1]);
      for (let leg = 0; leg < legs; leg += 1) {
        const share = way(t, from + leg, from + leg + 1);
        if (share > 0) {
          const pCell = path[leg]!;
          const qCell = path[leg + 1]!;
          const px = this.gx(pCell[0]);
          const py = this.gy(pCell[1]);
          cx = px + (this.gx(qCell[0]) - px) * share;
          cy = py + (this.gy(qCell[1]) - py) * share;
        }
      }
      x0 = cx;
      y0 = cy;
      x1 = cx;
      y1 = cy;
    } else {
      const start = path[legs]!;
      const ax = this.gx(start[0]);
      const ay = this.gy(start[1]);
      const bx = this.gx(to[0]);
      const by = this.gy(to[1]);
      const first = way(t, 2, 3);
      const second = way(t, 3, 4);
      x0 = ax + (bx - ax) * first;
      y0 = ay + (by - ay) * second;
      x1 = ax + (bx - ax) * second;
      y1 = ay + (by - ay) * first;
    }
    lit = lit + (1 - lit) * met;
    const baseAlpha = (dim + (1 - dim) * lit) * out;
    const alpha = 0.58 * baseAlpha;
    const scale = small + (1 - small) * lit;
    const haloAlpha = glowAlpha * baseAlpha * baseAlpha;
    const px0 = x0 + (midX - x0) * met;
    const py0 = y0 + (midY - y0) * met;
    const px1 = x1 + (midX - x1) * met;
    const py1 = y1 + (midY - y1) * met;
    for (let n = 0; n < glowDiscs; n += 1) {
      const d = scale * (glow + ((light - glow) * n) / glowDiscs);
      this.disc(px0, py0, d, haloAlpha);
      this.disc(px1, py1, d, haloAlpha);
    }
    this.disc(px0, py0, scale * light, alpha);
    this.disc(px1, py1, scale * light, alpha);
  }
}

const sharedPage = new MakingPage();

/**
 * The scenes at `at` beats from the first one's start. `landing`: how many ms
 * into its landing the page is; all that is drawn goes on, the blocks fading
 * where they are and the lights drawn together.
 */
export function drawMaking(
  ink: CanvasRenderingContext2D,
  {
    at,
    landing,
    ratio,
    size,
    turned,
    widget,
  }: {
    at: number;
    landing: number | undefined;
    ratio: number;
    size: Size;
    turned: boolean;
    widget: HomeWidgetSize;
  },
  page: MakingPage = sharedPage
) {
  const { columns, scenes } =
    motionWidgetGrid[widget === "small" ? "regular" : "large"];
  const beats = scene * scenes.length;
  const now = ((at % beats) + beats) % beats;
  const index = Math.floor(now / scene) % scenes.length;
  const t = now - index * scene;
  page.prepare(ink, columns, size, turned, ratio);
  const pens: readonly Pen[] = scenes[index]!;
  const before: readonly Pen[] = scenes[(index + scenes.length - 1) % scenes.length]!;

  page.strength = gridStays(landing);
  if (page.strength > 0) {
    // The last of the scene before is still going.
    for (let i = 0; i < before.length; i += 1)
      page.block(before[i]!, t + scene - stagger * i);
    for (let i = 0; i < pens.length; i += 1) page.block(pens[i]!, t - stagger * i);
  }
  page.strength = 1;

  const met = landing === undefined ? 0 : way(landing, 0, gather);
  const out = landing === undefined ? 1 : 1 - way(landing, gather, 1.6 * gather);
  if (out <= 0) return;
  const midX = size.width / 2;
  const midY = size.height / 2;
  for (let i = 0; i < pens.length; i += 1) {
    page.drawLights(pens[i]!, t - stagger * i, midX, midY, met, out);
  }
}

const gridStays = (landing: number | undefined) =>
  landing === undefined ? 1 : 1 - way(landing, 0, 1.3 * gather);

/** How large the card is: it draws in with the lights and springs back from where they meet. */
export function landingScale(landing: number) {
  if (landing <= gather) return 1 - (1 - drawnIn) * way(landing, 0, gather);
  const omega = (2 * Math.PI) / response;
  const swing = omega * Math.sqrt(1 - damping * damping);
  const t = landing - gather;
  return (
    1 -
    (1 - drawnIn) *
      Math.exp(-damping * omega * t) *
      (Math.cos(swing * t) + ((damping * omega) / swing) * Math.sin(swing * t))
  );
}

/** How much of its page the card shows, which comes into focus as it does. */
const landingPage = (landing: number) => way(landing, 0.8 * gather, 1.7 * gather);

type Rgba = readonly [r: number, g: number, b: number, a: number];

const fallbackRgba: Rgba = [182, 184, 187, 1];

let probeCanvas: HTMLCanvasElement | undefined;
let probeCtx: CanvasRenderingContext2D | null | undefined;

function parseCssRgba(color: string): Rgba | undefined {
  const s = color.trim();
  const hex6 = /^#([0-9a-f]{2})([0-9a-f]{2})([0-9a-f]{2})([0-9a-f]{2})?$/i.exec(s);
  if (hex6) {
    return [
      Number.parseInt(hex6[1]!, 16),
      Number.parseInt(hex6[2]!, 16),
      Number.parseInt(hex6[3]!, 16),
      hex6[4] ? Number.parseInt(hex6[4], 16) / 255 : 1,
    ];
  }
  const hex3 = /^#([0-9a-f])([0-9a-f])([0-9a-f])$/i.exec(s);
  if (hex3) {
    return [
      Number.parseInt(hex3[1]! + hex3[1]!, 16),
      Number.parseInt(hex3[2]! + hex3[2]!, 16),
      Number.parseInt(hex3[3]! + hex3[3]!, 16),
      1,
    ];
  }
  const rgb =
    /^rgba?\(\s*([\d.]+)\s*[,\s]\s*([\d.]+)\s*[,\s]\s*([\d.]+)(?:\s*[,/]\s*([\d.]+)(%?))?\s*\)$/i.exec(
      s
    );
  if (rgb) {
    const a = rgb[4] ? Number(rgb[4]) / (rgb[5] ? 100 : 1) : 1;
    return [
      Math.round(Number(rgb[1])),
      Math.round(Number(rgb[2])),
      Math.round(Number(rgb[3])),
      Math.max(0, Math.min(1, a)),
    ];
  }
  const srgb =
    /^color\(\s*srgb\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)(?:\s*\/\s*([\d.]+)(%?))?\s*\)$/i.exec(
      s
    );
  if (srgb) {
    const a = srgb[4] ? Number(srgb[4]) / (srgb[5] ? 100 : 1) : 1;
    return [
      Math.round(Math.max(0, Math.min(1, Number(srgb[1]))) * 255),
      Math.round(Math.max(0, Math.min(1, Number(srgb[2]))) * 255),
      Math.round(Math.max(0, Math.min(1, Number(srgb[3]))) * 255),
      Math.max(0, Math.min(1, a)),
    ];
  }
  return undefined;
}

/**
 * Resolves any CSS color (hex, rgb/rgba, oklch, color(srgb ...), etc.) to an
 * integer RGB triple + alpha via a 1x1 probe canvas with deterministic fallback.
 */
function resolveColorRgba(doc: Document, color: string): Rgba {
  if (!color) return fallbackRgba;
  try {
    if (!probeCanvas || probeCanvas.ownerDocument !== doc) {
      probeCanvas = doc.createElement("canvas");
      probeCanvas.width = 1;
      probeCanvas.height = 1;
      probeCtx = probeCanvas.getContext("2d", { willReadFrequently: true });
    }
    if (probeCtx) {
      probeCtx.clearRect(0, 0, 1, 1);
      probeCtx.fillStyle = color;
      probeCtx.fillRect(0, 0, 1, 1);
      const data = probeCtx.getImageData(0, 0, 1, 1).data;
      if (data[3]! > 0) return [data[0]!, data[1]!, data[2]!, data[3]! / 255];
    }
  } catch {
    // Fall back to deterministic parser when 2D canvas readback is unavailable (e.g. jsdom).
  }
  return parseCssRgba(color) ?? fallbackRgba;
}

/**
 * The light the lights burst into over the card, where they met (`from`): a
 * flash, a sheen going out both ways and the card's edge lit for a moment.
 */
function drawLanding(
  ink: CanvasRenderingContext2D,
  { width, height }: Size,
  [x, y]: Point,
  landing: number,
  rgba: Rgba
) {
  const across = Math.cos(sheen.lean);
  const down = Math.sin(sheen.lean);
  const gone = way(landing, 0.8 * gather, 0.8 * duration);
  const reach = (width - x) * across + (height - y) * down + sheen.wide;
  const long = 2 * (width + height);
  const lit =
    way(landing, 0.7 * gather, 1.1 * gather) *
    (1 - way(landing, 1.6 * gather, 0.8 * duration));
  if (lit > 0) {
    ink.save();
    ink.translate(x, y);
    ink.rotate(sheen.lean);
    for (const far of [-gone * reach, gone * reach]) {
      ink.globalAlpha = lit * sheen.ink;
      ink.fillStyle = band(ink, rgba, far - sheen.wide / 2, far + sheen.wide / 2);
      ink.fillRect(far - sheen.wide / 2, -long / 2, sheen.wide, long);
    }
    ink.restore();
  }

  const flash =
    way(landing, 0.6 * gather, 1.1 * gather) *
    (1 - way(landing, 1.1 * gather, 2.2 * gather));
  if (flash > 0) {
    const size = y * (0.4 + 0.8 * way(landing, 0.6 * gather, 2.2 * gather));
    ink.save();
    ink.globalAlpha = flash * flashInk;
    ink.fillStyle = bloom(ink, rgba, x, y, 1.3 * size);
    ink.fillRect(x - 1.3 * size, y - 1.3 * size, 2.6 * size, 2.6 * size);
    ink.restore();
  }

  const edge =
    way(landing, 0.8 * gather, 1.4 * gather) *
    (1 - way(landing, 1.3 * gather, 0.9 * duration));
  if (edge <= 0) return;
  for (const [wide, strong] of edges) {
    // The card cuts the outer half of it.
    ink.globalAlpha = edge * strong;
    ink.lineWidth = 2 * wide;
    ink.beginPath();
    ink.roundRect(0, 0, width, height, corner);
    ink.stroke();
  }
}

/** Resolved RGBA colour, let through as `strengths` say along the way. */
function through(
  gradient: CanvasGradient,
  [r, g, b, baseAlpha]: Rgba,
  strengths: readonly (readonly [at: number, strength: number])[]
) {
  for (const [at, strength] of strengths) {
    const a = Math.round(baseAlpha * strength * 1000) / 1000;
    gradient.addColorStop(at, `rgba(${r}, ${g}, ${b}, ${a})`);
  }
  return gradient;
}

const band = (ink: CanvasRenderingContext2D, rgba: Rgba, from: number, to: number) =>
  through(ink.createLinearGradient(from, 0, to, 0), rgba, [
    [0, 0],
    [0.5, 1],
    [1, 0],
  ]);

/** A disc out of focus. */
const bloom = (
  ink: CanvasRenderingContext2D,
  rgba: Rgba,
  x: number,
  y: number,
  radius: number
) =>
  through(ink.createRadialGradient(x, y, 0, x, y, radius), rgba, [
    [0, 0.86],
    [0.23, 0.76],
    [0.46, 0.46],
    [0.69, 0.16],
    [0.85, 0.05],
    [1, 0],
  ]);

/** What of a card its grid stands on, and moves as its page lands. */
interface MakingCard {
  canvas: HTMLCanvasElement;
  /** The grid's own lines. */
  lines: SVGElement;
  /** All of the card, as it is drawn in. */
  lift: HTMLElement;
  /** What it shows, once it is there. */
  page: () => readonly HTMLElement[];
}

/**
 * Moves one card's grid, at most `motionLoopRate` times a second and only in
 * sight, and lands its page. One clock runs through both: `land` changes nothing
 * of what is drawn at that moment.
 */
export class WidgetMaking implements HomeMover {
  private readonly began = uiClock.monotonic();
  private readonly starts: { at: number; turned: boolean };
  private readonly page = new MakingPage();
  private readonly leave: (() => void)[] = [];
  private landed: number | undefined;
  private drawn = Number.NEGATIVE_INFINITY;
  private seen = true;
  private visible = true;
  /** The card, and what of it the grid stood on last. */
  private size: Size = { width: 0, height: 0 };
  private stood: Size = this.size;
  private color = "";
  private rgba: Rgba = fallbackRgba;
  private widget: HomeWidgetSize = "small";

  constructor(
    private readonly card: MakingCard,
    private readonly ink: CanvasRenderingContext2D | null,
    id: string
  ) {
    this.starts = makingStarts(id);
    const doc = card.canvas.ownerDocument;
    this.visible = !doc.hidden;
    this.measure();
    if (typeof ResizeObserver !== "undefined") {
      const sizes = new ResizeObserver(() => this.measure());
      sizes.observe(card.canvas);
      this.leave.push(() => sizes.disconnect());
    }
    if (typeof IntersectionObserver !== "undefined") {
      const sights = new IntersectionObserver((entries) => {
        this.seen = entries.at(-1)!.isIntersecting;
        if (this.seen && this.visible) this.go();
      });
      sights.observe(card.canvas);
      this.leave.push(() => sights.disconnect());
    }
    const onVisibility = () => {
      this.visible = !doc.hidden;
      if (this.seen && this.visible) this.go();
    };
    doc.addEventListener("visibilitychange", onVisibility);
    this.leave.push(() => doc.removeEventListener("visibilitychange", onVisibility));
    this.leave.push(subscribeToReducedMotion(() => this.go()));
    this.go();
  }

  /** Which layouts it draws: those of the size the widget is made for. */
  resize(widget: HomeWidgetSize) {
    if (widget === this.widget) return;
    this.widget = widget;
    this.measure();
  }

  /** Its page is there: from here on the grid stays as large as it stood. */
  land() {
    if (this.landed !== undefined) return;
    this.landed = uiClock.monotonic();
    this.go();
  }

  private go() {
    this.draw(uiClock.monotonic());
    startMoving(this);
  }

  step(now: number) {
    const still = isReducedMotionEnabled();
    const landing = this.landed === undefined ? undefined : now - this.landed;
    if (landing === undefined) {
      if (!this.seen || !this.visible || still) return false;
      if (now - this.drawn < 1000 / motionLoopRate - 1) return true;
    }
    this.draw(now);
    return landing === undefined || (!still && landing < duration);
  }

  private measure() {
    const { canvas, lines } = this.card;
    const { clientHeight: height, clientWidth: width } = canvas;
    const ratio = canvas.ownerDocument.defaultView?.devicePixelRatio ?? 1;
    this.size = { width, height };
    if (this.landed === undefined) {
      this.stood = this.size;
      lines.style.width = `${width}px`;
      lines.style.height = `${height}px`;
    }
    const [across, down] = [Math.round(width * ratio), Math.round(height * ratio)];
    if (canvas.width !== across || canvas.height !== down) {
      canvas.width = across;
      canvas.height = down;
    }
    this.color = getComputedStyle(canvas).color;
    this.rgba = resolveColorRgba(
      canvas.ownerDocument,
      this.color || (typeof this.ink?.fillStyle === "string" ? this.ink.fillStyle : "")
    );
    this.draw(uiClock.monotonic());
  }

  private draw(now: number) {
    this.drawn = now;
    const still = isReducedMotionEnabled();
    const landing =
      this.landed === undefined ? undefined : still ? duration : now - this.landed;
    if (landing !== undefined) this.moveCard(landing);
    const { canvas } = this.card;
    const { ink, size, stood } = this;
    if (!ink || size.width === 0) return;
    const ratio = canvas.width / size.width;
    ink.setTransform(ratio, 0, 0, ratio, 0, 0);
    ink.clearRect(0, 0, size.width, size.height);
    if (landing !== undefined && landing >= duration) return;
    ink.fillStyle = this.color;
    ink.strokeStyle = this.color;
    const { at, turned } = this.starts;
    drawMaking(
      ink,
      {
        at: still
          ? Math.floor(at / scene) * scene + stillBeat
          : at + (now - this.began) / beat,
        landing,
        ratio,
        size: stood,
        turned,
        widget: this.widget,
      },
      this.page
    );
    if (landing !== undefined)
      drawLanding(ink, size, [stood.width / 2, stood.height / 2], landing, this.rgba);
  }

  private moveCard(landing: number) {
    const { lift, lines, page } = this.card;
    const over = landing >= duration;
    lines.style.opacity = String(gridStays(landing));
    // Not `scale`: that eases by itself as the card is lifted.
    lift.style.transform = over ? "" : `scale(${landingScale(landing)})`;
    const shown = landingPage(landing);
    for (const part of page()) {
      part.style.opacity = shown >= 1 ? "" : String(shown);
      part.style.filter = shown >= 1 ? "" : `blur(${pageBlur * (1 - shown)}px)`;
    }
  }

  dispose() {
    stopMoving(this);
    for (const leave of this.leave) leave();
    if (this.landed !== undefined) this.moveCard(duration);
  }
}
