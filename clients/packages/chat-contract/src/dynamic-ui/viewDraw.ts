import type {
  ViewKvItem,
  ViewListItem,
  ViewNode,
  ViewSegment,
  ViewSize,
  ViewStatus,
  ViewSvgShape,
  ViewTone,
} from "./viewTree";

type ViewChart = Extract<ViewNode, { type: "chart" }>;

/**
 * What a view's drawings and figures come to before any renderer draws them:
 * a chart's range and path, a gauge's curve, a bar's shares, a figure's words
 * and type. `viewTree.ts` gives it to React; the frame runtime serializes this
 * function into the frame, so every helper stays inside it and it reads only
 * globals. Pion's copy is `comma_app/src/dynamic_ui_draw.pion`.
 */
/* oxlint-disable unicorn/consistent-function-scoping -- the runtime serializes viewDrawing, so its helpers must live inside it. */
export function viewDrawing() {
  /** Whether the size is a tile, whose height the host bounds. */
  const isTileSize = (size: ViewSize): boolean =>
    size === "small" || size === "medium" || size === "large";

  function formatFiniteNumber(n: number): string {
    if (!Number.isFinite(n)) return "0";
    // Strip IEEE-754 floating-point dust (e.g., 0.1 + 0.2 -> 0.3, -0 -> 0).
    const cleaned = Number(n.toPrecision(12));
    return Object.is(cleaned, -0) ? "0" : String(cleaned);
  }

  const sig12 = (n: number) => (n === 0 ? 0 : Number(n.toPrecision(12)));

  /**
   * A chart's value range `[base, top]`: from zero, or, for values that sit close
   * together far above it (the least over 65% of the most), from a floor 40% of
   * their spread under the least, so a run of 12.0 to 12.8 rises and falls
   * instead of standing as equal blocks. Pion: `duv_chart_domain`.
   */
  function chartDomain(values: readonly number[]): [number, number] {
    const finite = values.filter((v) => Number.isFinite(v));
    if (finite.length === 0) return [0, 1];
    const lo = Math.min(...finite);
    const hi = Math.max(...finite);
    let base = lo < 0 ? lo : 0;
    if (lo > 0 && hi > lo && lo / hi > 0.65) base = lo - (hi - lo) * 0.4;
    const top = hi > base ? hi : base + 1;
    return [sig12(base), sig12(top)];
  }

  /** A round step near `raw`: 1, 2, 2.5 or 5 times a power of ten. */
  function niceStep(raw: number): number {
    if (!Number.isFinite(raw) || raw <= 0) return 1;
    const p = 10 ** Math.floor(Math.log10(raw));
    const f = raw / p;
    const n = f <= 1 ? 1 : f <= 2 ? 2 : f <= 2.5 ? 2.5 : f <= 5 ? 5 : 10;
    return n * p;
  }

  /** A chart's grid values in `[base, top]`: round steps above the base, about three. */
  function chartTicks(base: number, top: number): number[] {
    const step = niceStep((top - base) / 3);
    const out: number[] = [];
    for (let k = Math.ceil(base / step), i = 0; i < 12; k++, i++) {
      const v = sig12(k * step);
      if (v > top + step * 0.001) break;
      if (v > base + step * 0.001 || (base === 0 && v === 0)) out.push(v);
    }
    return out;
  }

  const pathNumber = (v: number) => String(Math.round(v * 100) / 100);

  /**
   * A smooth SVG path through `points` (x rising) that never overshoots them,
   * as d3's `curveMonotoneX` draws. Pion: `duv_monotone_path`.
   */
  function monotonePath(points: ReadonlyArray<readonly [number, number]>): string {
    const n = points.length;
    const f = pathNumber;
    if (n === 0) return "";
    const [x0, y0] = points[0]!;
    let d = `M${f(x0)} ${f(y0)}`;
    if (n === 1) return d;
    if (n === 2) return `${d} L${f(points[1]![0])} ${f(points[1]![1])}`;
    const slope: number[] = [];
    for (let i = 0; i < n - 1; i++) {
      const dx = points[i + 1]![0] - points[i]![0];
      slope.push(dx === 0 ? 0 : (points[i + 1]![1] - points[i]![1]) / dx);
    }
    const m: number[] = [slope[0]!];
    for (let i = 1; i < n - 1; i++)
      m.push(slope[i - 1]! * slope[i]! <= 0 ? 0 : (slope[i - 1]! + slope[i]!) / 2);
    m.push(slope[n - 2]!);
    for (let i = 0; i < n - 1; i++) {
      if (slope[i] === 0) {
        m[i] = 0;
        m[i + 1] = 0;
      } else {
        const a = m[i]! / slope[i]!;
        const b = m[i + 1]! / slope[i]!;
        const s = a * a + b * b;
        if (s > 9) {
          const t = 3 / Math.sqrt(s);
          m[i] = t * a * slope[i]!;
          m[i + 1] = t * b * slope[i]!;
        }
      }
    }
    for (let i = 0; i < n - 1; i++) {
      const [xa, ya] = points[i]!;
      const [xb, yb] = points[i + 1]!;
      const h = (xb - xa) / 3;
      d += ` C${f(xa + h)} ${f(ya + m[i]! * h)} ${f(xb - h)} ${f(yb - m[i + 1]! * h)} ${f(xb)} ${f(yb)}`;
    }
    return d;
  }

  /**
   * Whether a chart is a micro-graphic: its shape alone, with no grid and no
   * values' gutter. It is one in a tile, and wherever it asks for what only a
   * micro-graphic draws.
   */
  const isMicroChart = (
    node: Pick<ViewChart, "chart" | "from" | "max" | "highlight">,
    size: ViewSize
  ): boolean =>
    isTileSize(size) ||
    node.chart === "dots" ||
    Boolean(node.from) ||
    node.max !== undefined ||
    node.highlight !== undefined;

  /** The room a micro-graphic's labels have at each size, in points. */
  const MICRO_ROOM: Record<ViewSize, number> = {
    small: 116,
    medium: 240,
    large: 240,
    expanded: 320,
    chat: 320,
  };

  const labelWidth = (label: string) =>
    Array.from(label).reduce(
      (sum, ch) => sum + ((ch.codePointAt(0) ?? 0) >= 0x1100 ? 11 : 6.5),
      0
    );

  /**
   * What a micro-graphic draws: every series' values from 0 to 1 up the plot,
   * where each bar starts, the marked point (-1 for none) and which labels stand
   * under it: all of them where they fit `room`, else the two ends.
   */
  function microChart(node: ViewChart, size: ViewSize, room = MICRO_ROOM[size]) {
    const n = node.labels.length;
    const all = (
      node.series?.length ? node.series.map((s) => s.values) : [node.values ?? []]
    ).map((values) => values.slice(0, n));
    const flat = all.flat();
    const from = node.from?.slice(0, n);
    const line = node.chart === "line";
    const least = Math.min(...flat, ...(from ?? []));
    const most = Math.max(...flat, ...(node.max === undefined ? [] : [node.max]));
    // A line shows its shape; bars and dots stand on nought unless they say where they start.
    const lo = flat.length === 0 ? 0 : line || from ? least : Math.min(0, least);
    const span = flat.length === 0 || most === lo ? 0 : most - lo;
    const at = (v: number) =>
      span === 0 ? (line ? 0.5 : 0) : Math.max(0, Math.min(1, (v - lo) / span));
    const first = all[0] ?? [];
    const named =
      node.highlight === undefined ? -1 : node.labels.lastIndexOf(node.highlight);
    const mark =
      named >= 0
        ? named
        : line
          ? first.length - 1
          : node.chart === "bar" && all.length === 1 && !from && node.max === undefined
            ? first.indexOf(Math.max(...first))
            : -1;
    const every =
      node.labels.reduce((sum, label) => sum + labelWidth(label) + 4, 0) <=
      Math.min(room, MICRO_ROOM[size]);
    return {
      series: all.map((values) => values.map(at)),
      // (a bar under nought hangs from it)
      starts:
        from?.map(at) ?? (!line && lo < 0 ? node.labels.map(() => at(0)) : undefined),
      mark,
      every: every && !line,
    };
  }

  /** How many rows a chart of `n` dots stands in. */
  const dotRows = (n: number): number => (n <= 10 ? 1 : n <= 20 ? 2 : n <= 42 ? 3 : 4);

  /** The shares of a bar in `segments`, and what is left of `max`, from 0 to 1. */
  function segmentShares(
    segments: readonly ViewSegment[],
    max?: number
  ): { shares: number[]; rest: number } {
    const values = segments.map((s) => Math.max(0, s.value));
    const sum = values.reduce((a, b) => a + b, 0);
    const whole = Math.max(sum, max ?? 0);
    if (whole <= 0) return { shares: values, rest: 1 };
    return { shares: values.map((v) => v / whole), rest: (whole - sum) / whole };
  }

  /**
   * A gauge's curve in a square of `d` with a stroke of `w`: a ring open at its
   * foot (270°) or a half round (`arc`), from the start to `share` of the way,
   * with its end point.
   */
  function gaugePath(
    style: "ring" | "arc",
    d: number,
    w: number,
    share: number
  ): { path: string; end: [number, number] } {
    const [start, sweep] = style === "arc" ? [180, 180] : [135, 270];
    const r = (d - w) / 2;
    const point = (deg: number): [number, number] => [
      d / 2 + r * Math.cos((deg * Math.PI) / 180),
      d / 2 + r * Math.sin((deg * Math.PI) / 180),
    ];
    const to = start + sweep * Math.max(0, Math.min(1, share));
    const [a, b] = [point(start), point(to)];
    return {
      path: `M${pathNumber(a[0])} ${pathNumber(a[1])} A${pathNumber(r)} ${pathNumber(r)} 0 ${to - start > 180 ? 1 : 0} 1 ${pathNumber(b[0])} ${pathNumber(b[1])}`,
      end: b,
    };
  }

  /**
   * How tall a gauge's drawing is: a ring's square less the room under its tips,
   * or with the scale's ends in a line of their own (16) clear of those tips.
   */
  function gaugeTall(style: "ring" | "arc", d: number, w: number, ends: boolean) {
    if (style === "arc") return d / 2 + w / 2;
    const tips = Math.ceil(gaugePath(style, d, w, 1).end[1] + w / 2);
    return ends ? Math.max(d, tips + 16) : tips;
  }

  /** A chart's number as it is read: thousands apart. */
  function formatFigure(n: number): string {
    const [whole = "", part] = formatFiniteNumber(n).split(".");
    if (!/^-?\d+$/.test(whole)) return formatFiniteNumber(n);
    const grouped = whole.replace(/\B(?=(\d{3})+$)/g, ",");
    return part === undefined ? grouped : `${grouped}.${part}`;
  }

  /** Whether a unit is a currency's sign, which stands before its figure. */
  const isCurrencySign = (unit: string | undefined): unit is string =>
    unit !== undefined && /^(?:[A-Z]{1,3})?[$€£¥₩₹]$/.test(unit.trim());

  /** A unit that stands on its figure (`12°`, `80%`), or "" for one said beside the title. */
  const tightUnit = (unit: string | undefined): string =>
    /^\s*(%|°[CF]?)\s*$/.exec(unit ?? "")?.[1] ?? "";

  /**
   * Whether figures side by side, what `seen` shows of a row, stand on one line
   * at their foot: nothing else stands there, and nothing under any of them.
   */
  const levelFigures = (
    row: readonly ViewNode[],
    seen: (node: ViewNode) => boolean
  ): boolean =>
    row
      .filter(seen)
      .flatMap((node) =>
        node.type === "inset" ? (node.children ?? []).filter(seen) : [node]
      )
      .every((node) => node.type === "metric" && !node.caption && !node.delta);

  /** Whether a figure is set with thousands apart: a short one of no unit may be a year. */
  const groupsFigure = (value: number, unit: string): boolean =>
    isCurrencySign(unit) ||
    Math.abs(value) >= 10_000 ||
    (Math.abs(value) >= 1000 && unit !== "" && unit !== "年");

  /** About how wide `text` is, in ems of the text face (calibrated for tabular digits/currency). */
  const textEms = (text: string): number =>
    Array.from(text).reduce((sum, ch) => {
      if ((ch.codePointAt(0) ?? 0) >= 0x1100) return sum + 1;
      if (" .,:;'|!°ilj".includes(ch)) return sum + 0.32;
      if (ch === "%") return sum + 0.88;
      if ("0123456789$€£¥₩₹+-".includes(ch)) return sum + 0.65;
      return sum + 0.62;
    }, 0);

  const FIGURE_STEPS = [36, 30, 24, 20, 18, 15, 13, 12] as const;

  /**
   * Width of a figure and its optional unit at `size` (fixed 4pt gap + fixed unit font size
   * 15pt when main > 24pt else 13pt, plus 1.5pt safety margin). Supports an optional DOM/native
   * `measureWidth` callback while keeping `viewDrawing` zero-DOM and pure.
   */
  function figureWidth(
    value: string,
    unit: string,
    size: number,
    measureWidth?: (text: string, fontSize: number, tabular: boolean) => number
  ): number {
    const valW = value
      ? measureWidth
        ? measureWidth(value, size, true)
        : size * textEms(value)
      : 0;
    const unitFontSize = size > 24 ? 15 : 13;
    const unitW = unit
      ? 4 +
        (measureWidth
          ? measureWidth(unit, unitFontSize, false)
          : unitFontSize * textEms(unit))
      : 0;
    return valW + unitW + 1.5;
  }

  /** The largest type, up to `most`, a figure and its unit take one line of `room` in. */
  function figureSize(
    value: string,
    unit: string,
    room: number,
    most: (typeof FIGURE_STEPS)[number],
    options?: {
      minSize?: (typeof FIGURE_STEPS)[number];
      measureWidth?: (text: string, fontSize: number, tabular: boolean) => number;
    }
  ): (typeof FIGURE_STEPS)[number] {
    const minSize = options?.minSize ?? 15;
    const measure = options?.measureWidth;
    const found = FIGURE_STEPS.find(
      (size) =>
        size <= most &&
        size >= minSize &&
        figureWidth(value, unit, size, measure) <= room
    );
    return found ?? (most < minSize ? most : minSize);
  }

  /** The width a view's body is laid out for, in points. */
  const VIEW_ROOM: Record<ViewSize, number> = {
    small: 122,
    medium: 288,
    large: 288,
    expanded: 400,
    chat: 360,
  };

  /** Whether a `kv` reads better with each value under its label: one is a sentence. */
  const stacksValues = (items: readonly ViewKvItem[]): boolean =>
    items.some((item) => typeof item.value === "string" && textEms(item.value) > 20);

  /** Whether a filled shape lies under words of the drawing, so it is only a wash. */
  function liesUnderWords(
    shape: ViewSvgShape,
    shapes: readonly ViewSvgShape[]
  ): boolean {
    if (!shape.fill || (shape.type !== "rect" && shape.type !== "circle")) return false;
    const [x0, y0, x1, y1] =
      shape.type === "rect"
        ? [shape.x, shape.y, shape.x + shape.width, shape.y + shape.height]
        : [
            shape.cx - shape.r,
            shape.cy - shape.r,
            shape.cx + shape.r,
            shape.cy + shape.r,
          ];
    return shapes.some(
      (s) => s.type === "text" && s.x >= x0 && s.x <= x1 && s.y >= y0 && s.y <= y1
    );
  }

  /**
   * A figure as it reads: its currency sign before the digits, a percent sign on
   * them, its other unit apart. Words with no digit (N/A, —) take no sign, and a
   * sign already there is not set twice.
   */
  const figureWords = (value: string | number, unit: string) => {
    const said =
      typeof value !== "number"
        ? value
        : groupsFigure(value, unit)
          ? formatFigure(value)
          : formatFiniteNumber(value);
    const figure = /\d/.test(said);
    if (unit.trim() === "%")
      return { value: figure && !/%\s*$/.test(said) ? `${said}%` : said, unit: "" };
    if (!isCurrencySign(unit)) return { value: said, unit };
    return {
      value:
        figure && !/[$€£¥₩₹]/.test(said)
          ? said.replace(/^\D*/, (lead) => `${lead}${unit.trim()}`)
          : said,
      unit: "",
    };
  };

  /** The tone a part is drawn in: its own, else its status's. */
  function partTone(part: {
    tone?: ViewTone;
    status?: ViewStatus;
  }): ViewTone | undefined {
    if (part.tone) return part.tone;
    switch (part.status) {
      case "done":
        return "success";
      case "active":
        return "info";
      case "waiting":
        return "warning";
      case "failed":
        return "error";
      case "todo":
        return "neutral";
      default:
        return undefined;
    }
  }

  /** The tone an icon is drawn in: the part's, else the weather's own colour. */
  function iconTone(
    icon: string | undefined,
    part: ViewTone | undefined
  ): ViewTone | undefined {
    if (part) return part;
    if (icon === "sun" || icon === "partly-cloudy") return "warning";
    return icon === "moon" || icon === "rain" || icon === "snow" ? "info" : undefined;
  }

  /**
   * What a list row starts and ends with. One mark leads it: its icon, else its
   * status, else its one person's face, else a dot in its tone. A status or faces
   * that do not lead stand at its end. In a numbered list a status takes the
   * number's place; beside a bar only an icon stands.
   */
  function rowMarks(
    item: Pick<ViewListItem, "icon" | "status" | "people" | "tone">,
    marker: "dot" | "bar" | "number" | undefined
  ): {
    lead: "icon" | "status" | "face" | "dot" | undefined;
    numbered: boolean;
    endStatus: boolean;
    endFaces: boolean;
  } {
    const plain = marker !== "bar" && marker !== "number";
    const people = item.people?.length ?? 0;
    const lead = item.icon
      ? "icon"
      : item.status && marker !== "bar"
        ? "status"
        : plain && people === 1
          ? "face"
          : plain && item.tone
            ? "dot"
            : undefined;
    return {
      lead,
      numbered: marker === "number" && lead !== "status",
      endStatus: Boolean(item.status) && lead !== "status",
      endFaces: people > 0 && lead !== "face",
    };
  }

  /** The faces a pile shows, and how many more it counts: three places in all. */
  function facePile<T>(people: readonly T[]): { shown: T[]; more: number } {
    const shown = people.slice(0, people.length > 3 ? 2 : 3);
    return { shown, more: people.length - shown.length };
  }

  return {
    isTileSize,
    formatFiniteNumber,
    chartDomain,
    niceStep,
    chartTicks,
    monotonePath,
    isMicroChart,
    microChart,
    dotRows,
    segmentShares,
    gaugePath,
    gaugeTall,
    formatFigure,
    isCurrencySign,
    tightUnit,
    levelFigures,
    groupsFigure,
    textEms,
    figureWidth,
    figureSize,
    VIEW_ROOM,
    stacksValues,
    liesUnderWords,
    figureWords,
    partTone,
    iconTone,
    rowMarks,
    facePile,
  };
}
