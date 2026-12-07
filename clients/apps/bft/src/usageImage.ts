import { formatCompact, formatDateTime } from "./format";
import { messages } from "./messages";
import type { Usage, UsageBreakdown } from "./usageApi";
import {
  axisLabel,
  axisTop,
  costOf,
  dayLabel,
  entryName,
  figures,
  longDay,
  money,
  monthFormat,
  percentFormat,
  pickLabels,
  rangeLabel,
  ratio,
  seriesColor,
  seriesTotals,
  tokens,
  yearFigures,
  yearGrid,
  yearLevel,
  yearWeekdays,
} from "./usageFormat";

/*
 * The Token usage page as one picture to send on: what is picked, its figures,
 * the days, the entries that used the most, and the year. It is drawn, not
 * captured, so it is the same in every browser and at every window size.
 */

const t = messages.usage;
const width = 1200;
const margin = 48;
const inner = width - 2 * margin;
const scale = 2;
const maxRows = 12;
const rowHeight = 40;
const chartHeight = 240;
/** The gap between cards and the padding inside one. */
const gap = 16;
const pad = 24;

/** The entries the picture lists, and the usage after them as one row. */
function rowsOf(breakdown: UsageBreakdown) {
  const { by, items, rest, series } = breakdown;
  const listed = items.slice(0, maxRows).map((item) => ({
    name: entryName(by, item.key, item.name),
    detail: item.detail,
    color: seriesColor(breakdown, series.indexOf(item.key)),
    sum: item,
  }));
  const after = [...items.slice(maxRows), ...(rest ? [rest] : [])];
  if (after.length === 0) return listed;
  const sum = {
    cost: 0,
    calls: 0,
    unpriced_calls: 0,
    input: 0,
    output: 0,
    cache_read: 0,
    cache_write: 0,
  };
  for (const item of after)
    for (const key of Object.keys(sum) as (keyof typeof sum)[]) sum[key] += item[key];
  return [...listed, { name: t.others, detail: null, color: "rest" as const, sum }];
}

export function drawUsageImage(
  canvas: HTMLCanvasElement,
  data: Usage,
  breakdown: UsageBreakdown,
  orgName: string | undefined
) {
  const context = canvas.getContext("2d");
  if (!context) throw new Error("no 2d canvas");
  const style = getComputedStyle(document.documentElement);
  const token = (name: string) => style.getPropertyValue(name).trim();
  const ink = token("--bft-text");
  const quiet = token("--bft-text-3");
  const faint = token("--bft-text-4");
  const line = token("--bft-line");
  const strong = token("--bft-line-strong");
  const card = token("--bft-usage-card-line");
  const chip = token("--bft-usage-chip");
  const canvasColor = token("--bft-canvas");
  const series = [1, 2, 3, 4, 5].map((part) => token(`--bft-series-${part}`));
  const gray = token("--bft-series-rest");
  const colorOf = (part: number | "rest") =>
    part === "rest" ? gray : (series[part] ?? gray);
  const family = getComputedStyle(document.body).fontFamily;

  const rows = rowsOf(breakdown);
  const grid = yearGrid(data.year);
  const yearFigureWidth = 240;
  const cell = Math.min(14, (inner - 2 * pad - 34 - yearFigureWidth - 24) / grid.weeks);
  const yearHeight = 64 + 7 * cell + 40;
  const figureHeight = 150;
  const heroHeight = 150 + chartHeight + 40;
  const rankingHeight = 64 + rows.length * rowHeight + 30;
  const height =
    margin +
    78 +
    figureHeight +
    gap +
    heroHeight +
    gap +
    rankingHeight +
    gap +
    yearHeight +
    56;
  canvas.width = width * scale;
  canvas.height = height * scale;
  context.scale(scale, scale);
  context.fillStyle = canvasColor;
  context.fillRect(0, 0, width, height);
  context.textBaseline = "middle";

  const text = (
    value: string,
    x: number,
    y: number,
    options: {
      size?: number;
      weight?: number;
      color?: string;
      align?: CanvasTextAlign;
      max?: number;
    } = {}
  ) => {
    const { size = 14, weight = 400, color = ink, align = "left", max } = options;
    context.font = `${weight} ${size}px ${family}`;
    context.fillStyle = color;
    context.textAlign = align;
    let shown = value;
    if (max !== undefined && context.measureText(shown).width > max) {
      const letters = [...value];
      while (
        letters.length > 0 &&
        context.measureText(`${letters.join("")}…`).width > max
      )
        letters.pop();
      shown = `${letters.join("")}…`;
    }
    context.fillText(shown, x, y);
    return context.measureText(shown).width;
  };
  const box = (
    x: number,
    y: number,
    w: number,
    h: number,
    color: string,
    radius: number | number[] = 0
  ) => {
    context.fillStyle = color;
    context.beginPath();
    context.roundRect(x, y, w, h, radius);
    context.fill();
  };
  const panel = (x: number, y: number, w: number, h: number) => {
    context.save();
    context.shadowColor = "rgb(16 24 40 / 6%)";
    context.shadowBlur = 6;
    context.shadowOffsetY = 1;
    box(x, y, w, h, canvasColor, 18);
    context.restore();
    context.strokeStyle = card;
    context.lineWidth = 1;
    context.beginPath();
    context.roundRect(x + 0.5, y + 0.5, w - 1, h - 1, 18);
    context.stroke();
  };
  const dashed = (y: number, x: number, w: number, solid = false) => {
    context.strokeStyle = strong;
    context.lineWidth = 1;
    context.setLineDash(solid ? [] : [4, 4]);
    context.beginPath();
    context.moveTo(x, Math.round(y) + 0.5);
    context.lineTo(x + w, Math.round(y) + 0.5);
    context.stroke();
    context.setLineDash([]);
  };

  // What it is of.
  let y = margin;
  const picked = pickLabels(data);
  text(t.title, margin, y + 14, { size: 28, weight: 700 });
  text(
    [orgName, data.project?.name, picked.day ?? t.lastDays(data.days), picked.only]
      .filter(Boolean)
      .join(" · "),
    margin,
    y + 48,
    { color: quiet, size: 15, max: inner }
  );
  y += 78;

  // The figures, each in its own color with its days under it.
  const shown = figures(data);
  const figureWidth = (inner - gap * (shown.length - 1)) / shown.length;
  shown.forEach(({ key, label, value, detail, change }, index) => {
    const x = margin + index * (figureWidth + gap);
    const color = token(`--bft-usage-${key}`);
    panel(x, y, figureWidth, figureHeight);
    box(x + 18, y + 22, 8, 8, color, 4);
    text(label, x + 32, y + 26, { color, size: 13, weight: 600 });
    const wide = text(value, x + 18, y + 58, { size: 28, weight: 700 });
    if (change) {
      context.font = `600 12px ${family}`;
      const pill = context.measureText(change).width + 16;
      box(x + 26 + wide, y + 48, pill, 22, chip, 11);
      text(change, x + 34 + wide, y + 59, {
        color: token("--bft-text-2"),
        size: 12,
        weight: 600,
      });
    }
    text(detail, x + 18, y + 88, { color: quiet, size: 12.5, max: figureWidth - 36 });
    const most = Math.max(...data.daily.map((day) => day[key]));
    const spark = {
      x: x + 18,
      w: figureWidth - 36,
      h: 30,
      bottom: y + figureHeight - 16,
    };
    const step = spark.w / data.daily.length;
    const bar = Math.min(12, step - 2);
    data.daily.forEach((day, at) => {
      const h = Math.max(most > 0 ? (day[key] / most) * spark.h : 0, 1.5);
      context.globalAlpha = data.day === null || data.day === day.day ? 0.85 : 0.22;
      box(spark.x + at * step + (step - bar) / 2, spark.bottom - h, bar, h, color, 2);
    });
    context.globalAlpha = 1;
  });
  y += figureHeight + gap;

  // The days: a headline over rounded bars, as the page draws them.
  panel(margin, y, inner, heroHeight);
  const left = margin + pad;
  const day = data.day ? data.daily.find((one) => one.day === data.day) : undefined;
  const average =
    data.daily.reduce((sum, one) => sum + one.cost, 0) / Math.max(data.daily.length, 1);
  text(day ? longDay(day.day) : t.average, left, y + 30, {
    color: quiet,
    size: 13,
    weight: 500,
  });
  text(day ? costOf(day) : money(average), left, y + 62, { size: 34, weight: 700 });
  text(
    day
      ? t.callsAndTokens(formatCompact(day.calls), formatCompact(tokens(day)))
      : rangeLabel(data.daily),
    left,
    y + 94,
    { color: quiet, size: 13 }
  );
  text(`${t.split} · ${t.by[breakdown.by]}`, margin + inner - pad, y + 30, {
    align: "right",
    color: quiet,
    size: 13,
  });
  const at = day ? data.daily.indexOf(day) : -1;
  const parts = at >= 0 ? (breakdown.daily[at] ?? []) : seriesTotals(breakdown);
  let chipX = left;
  breakdown.series.forEach((key, part) => {
    const name =
      key === null
        ? t.others
        : entryName(
            breakdown.by,
            key,
            breakdown.items.find((item) => item.key === key)?.name
          );
    const amount = money(parts[part] ?? 0);
    context.font = `400 12px ${family}`;
    const nameWidth = Math.min(context.measureText(name).width, 200);
    context.font = `600 12px ${family}`;
    const amountWidth = context.measureText(amount).width;
    const w = 20 + 6 + nameWidth + 8 + amountWidth + 10;
    if (chipX + w > margin + inner - pad) return;
    box(chipX, y + 116, w, 26, chip, 13);
    box(chipX + 10, y + 125, 8, 8, colorOf(seriesColor(breakdown, part)), 4);
    text(name, chipX + 24, y + 129, {
      color: token("--bft-text-2"),
      size: 12,
      max: 200,
    });
    text(amount, chipX + 32 + nameWidth, y + 129, { size: 12, weight: 600 });
    chipX += w + 8;
  });
  const chartTop = y + 160;
  const top = axisTop(Math.max(...data.daily.map(({ cost }) => cost)));
  const plot = { x: left, width: inner - 2 * pad - 52 };
  [1, 0.5, 0].forEach((of) => {
    const level = chartTop + chartHeight * (1 - of);
    dashed(level, plot.x, plot.width + 52, of === 0);
    text(axisLabel(top * of), plot.x + plot.width + 52, level - 8, {
      align: "right",
      color: faint,
      size: 11,
    });
  });
  const slot = plot.width / data.daily.length;
  const bar = Math.min(28, slot * 0.58);
  const last = data.daily.length - 1;
  data.daily.forEach((one, index) => {
    const x = plot.x + slot * (index + 0.5);
    const full = (one.cost / top) * chartHeight;
    const costs = (breakdown.daily[index] ?? []).map((cost, part) => ({ cost, part }));
    const visible = costs.filter(({ cost }) => cost / top >= 0.012);
    const sum = visible.reduce((total, { cost }) => total + cost, 0);
    context.globalAlpha = data.day && data.day !== one.day ? 0.3 : 1;
    context.save();
    context.beginPath();
    context.roundRect(
      x - bar / 2,
      chartTop + chartHeight - Math.max(full, 3),
      bar,
      Math.max(full, 3),
      [7, 7, 3, 3]
    );
    context.clip();
    let from = chartTop + chartHeight;
    const gaps = Math.max(visible.length - 1, 0) * 2;
    for (const { cost, part } of visible) {
      const size = sum > 0 ? (cost / sum) * Math.max(full - gaps, 0) : 0;
      box(x - bar / 2, from - size, bar, size, colorOf(seriesColor(breakdown, part)));
      from -= size + 2;
    }
    if (visible.length === 0) box(x - bar / 2, from - 3, bar, 3, gray);
    context.restore();
    context.globalAlpha = 1;
    if (data.daily.length <= 10 || (last - index) % 7 === 0)
      text(
        index === last ? t.today : dayLabel(one.day),
        x,
        chartTop + chartHeight + 16,
        {
          align: "center",
          color: quiet,
          size: 11,
        }
      );
  });
  y += heroHeight + gap;

  // The entries.
  panel(margin, y, inner, rankingHeight);
  text(t.ranking(t.by[breakdown.by]), left, y + 30, { size: 15, weight: 600 });
  const right = margin + inner - pad;
  const columns = [right - 240, right - 120, right] as const;
  const head = { align: "right", color: quiet, size: 12.5 } as const;
  const headY = y + 64;
  text(t.by[breakdown.by], left, headY, { color: quiet, size: 12.5 });
  text(t.share, columns[0] - 290, headY, { color: quiet, size: 12.5 });
  [t.calls, t.tokens, t.cost].forEach((label, index) =>
    text(label, columns[index] ?? 0, headY, head)
  );
  rows.forEach(({ name, detail, color, sum }, index) => {
    const rowY = headY + rowHeight * (index + 1);
    box(margin, rowY - rowHeight / 2, inner, 1, line);
    box(left, rowY - 4, 8, 8, colorOf(color), 4);
    const named = text(name, left + 18, rowY, { max: detail ? 380 : 500 });
    if (detail)
      text(detail, left + 28 + named, rowY, { color: quiet, size: 12, max: 130 });
    const share =
      data.total.cost > 0
        ? ratio(sum.cost, data.total.cost)
        : ratio(sum.calls, data.total.calls);
    const meter = { x: columns[0] - 290, w: 150 };
    box(meter.x, rowY - 4, meter.w, 8, chip, 4);
    if (share > 0)
      box(meter.x, rowY - 4, Math.max(meter.w * share, 8), 8, colorOf(color), 4);
    text(
      share > 0 && share < 0.01 ? "<1%" : percentFormat.format(share),
      meter.x + meter.w + 46,
      rowY,
      {
        align: "right",
        color: token("--bft-text-2"),
        size: 13,
      }
    );
    [formatCompact(sum.calls), formatCompact(tokens(sum)), costOf(sum)].forEach(
      (value, column) =>
        text(value, columns[column] ?? 0, rowY, { align: "right", size: 13 })
    );
  });
  y += rankingHeight + gap;

  // The year.
  panel(margin, y, inner, yearHeight);
  const used = new Map(data.year.days.map((one) => [one.day, one.tokens]));
  const { most, items } = yearFigures(data.year);
  text(t.year, left, y + 30, { size: 15, weight: 600 });
  const gridLeft = left + 34;
  const gridTop = y + 74;
  for (const { day: first, week } of grid.months)
    text(monthFormat.format(Date.parse(first)), gridLeft + week * cell, gridTop - 12, {
      color: quiet,
      size: 11,
    });
  for (const { weekday, label } of yearWeekdays)
    text(label, left, gridTop + (weekday + 0.5) * cell - 1, { color: quiet, size: 11 });
  const square = (x: number, from: number, level: number) =>
    box(x, from, cell - 3, cell - 3, token(`--bft-heat-${level}`), 3);
  for (const { day: one, week, weekday } of grid.days)
    square(
      gridLeft + week * cell,
      gridTop + weekday * cell,
      yearLevel(used.get(one) ?? 0, most)
    );
  const legendY = gridTop + 7 * cell + 10;
  const gridRight = gridLeft + grid.weeks * cell;
  const more = text(t.more, gridRight, legendY + cell / 2, {
    align: "right",
    color: quiet,
    size: 11,
  });
  const levels = gridRight - more - 6 - 5 * cell;
  [0, 1, 2, 3, 4].forEach((level) => square(levels + level * cell, legendY, level));
  text(t.less, levels - 6, legendY + cell / 2, {
    align: "right",
    color: quiet,
    size: 11,
  });
  items.forEach(({ label, value }, index) => {
    const x = right - yearFigureWidth;
    const row = gridTop + index * 40;
    box(x, row, yearFigureWidth, 34, chip, 12);
    text(label, x + 14, row + 17, { color: quiet, size: 12, max: 140 });
    text(value, x + yearFigureWidth - 14, row + 17, {
      align: "right",
      size: 16,
      weight: 700,
    });
  });

  text(t.basis, margin, height - margin + 14, { color: quiet, size: 12 });
  text(
    formatDateTime(data.refreshed_at ? Date.parse(data.refreshed_at) : null),
    width - margin,
    height - margin + 14,
    { align: "right", color: quiet, size: 12 }
  );
}

/** Saves the picture as `token-usage-<last day>.png`. */
export async function saveUsageImage(
  data: Usage,
  breakdown: UsageBreakdown,
  orgName: string | undefined
) {
  const canvas = document.createElement("canvas");
  drawUsageImage(canvas, data, breakdown, orgName);
  const blob = await new Promise<Blob | null>((resolve) =>
    canvas.toBlob(resolve, "image/png")
  );
  if (!blob) throw new Error("the canvas gave no image");
  const url = URL.createObjectURL(blob);
  const link = document.createElement("a");
  link.href = url;
  link.download = `token-usage-${data.day ?? data.daily.at(-1)?.day ?? ""}.png`;
  link.click();
  URL.revokeObjectURL(url);
}
