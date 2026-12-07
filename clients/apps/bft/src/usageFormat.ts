import { formatCompact, formatInteger } from "./format";
import { locale, messages } from "./messages";
import type { Usage, UsageBreakdown, UsageDimension, UsageSum } from "./usageApi";

/* What the Token usage page and its exported image say the same way. */

const t = messages.usage;
const language = locale === "zh_Hans" ? "zh-Hans" : "en";
const dayFormat = new Intl.DateTimeFormat(language, {
  month: "numeric",
  day: "numeric",
  timeZone: "UTC",
});
const longDayFormat = new Intl.DateTimeFormat(language, {
  month: "short",
  day: "numeric",
  weekday: "short",
  timeZone: "UTC",
});
const weekdayFormat = new Intl.DateTimeFormat(language, {
  weekday: "short",
  timeZone: "UTC",
});
export const monthFormat = new Intl.DateTimeFormat(language, {
  month: "short",
  timeZone: "UTC",
});
const cents = new Intl.NumberFormat(language, {
  style: "currency",
  currency: "USD",
  currencyDisplay: "narrowSymbol",
});
const dollars = new Intl.NumberFormat(language, {
  style: "currency",
  currency: "USD",
  currencyDisplay: "narrowSymbol",
  maximumFractionDigits: 0,
});
export const percentFormat = new Intl.NumberFormat(language, {
  style: "percent",
  maximumFractionDigits: 0,
});

export const dayMs = 86_400_000;
const shortDayFormat = new Intl.DateTimeFormat(language, {
  month: "short",
  day: "numeric",
  timeZone: "UTC",
});
export const shortDay = (day: string) => shortDayFormat.format(Date.parse(day));
export const dayLabel = (day: string) => dayFormat.format(Date.parse(day));
export const longDay = (day: string) => longDayFormat.format(Date.parse(day));
export const tokens = (sum: UsageSum) => sum.input + sum.output;
export const ratio = (part: number, whole: number) => (whole > 0 ? part / whole : 0);

export function money(value: number) {
  if (value > 0 && value < 0.01) return `<${cents.format(0.01)}`;
  return value >= 100 ? dollars.format(value) : cents.format(value);
}

/** A sum's cost; `≥` when some of its calls have no price, a dash when none has. */
export function costOf(sum: UsageSum) {
  if (sum.unpriced_calls === 0) return money(sum.cost);
  return sum.unpriced_calls >= sum.calls ? "—" : `≥${money(sum.cost)}`;
}

export interface UsageFigure {
  /** The daily field the figure adds up, for its small chart. */
  key: "cost" | "calls" | "input" | "output";
  label: string;
  value: string;
  /** The whole number when `value` is abbreviated. */
  title?: string;
  detail: string;
  /** Against the days before as many; nothing when they cannot be compared. */
  change?: string;
}

export function figures({ total, previous, days, day }: Usage): UsageFigure[] {
  const change = (now: number, before: number | undefined) => {
    if (!before) return {};
    const by = (now - before) / before;
    if (Math.abs(by) < 0.005) return { change: t.unchanged };
    return { change: `${by > 0 ? "↑" : "↓"}${percentFormat.format(Math.abs(by))}` };
  };
  const priced = total.unpriced_calls === 0 && previous?.unpriced_calls === 0;
  return [
    {
      key: "cost",
      label: t.cost,
      value: costOf(total),
      detail:
        total.unpriced_calls > 0
          ? t.unpriced(formatCompact(total.unpriced_calls))
          : t.estimate,
      ...(priced ? change(total.cost, previous?.cost) : {}),
    },
    {
      key: "calls",
      label: t.calls,
      value: formatCompact(total.calls),
      title: formatInteger(total.calls),
      detail: day
        ? t.onDay(longDay(day))
        : t.perDay(formatCompact(Math.round(total.calls / days))),
      ...change(total.calls, previous?.calls),
    },
    {
      key: "input",
      label: t.input,
      value: formatCompact(total.input),
      title: formatInteger(total.input),
      detail: t.cached(percentFormat.format(ratio(total.cache_read, total.input))),
      ...change(total.input, previous?.input),
    },
    {
      key: "output",
      label: t.output,
      value: formatCompact(total.output),
      title: formatInteger(total.output),
      detail: t.perCall(formatCompact(Math.round(ratio(total.output, total.calls)))),
      ...change(total.output, previous?.output),
    },
  ];
}

/** What the year comes to: its tokens, the days with any, and the most of a day. */
export function yearFigures({ days }: Usage["year"]) {
  const total = days.reduce((sum, day) => sum + day.tokens, 0);
  const most = days.reduce<(typeof days)[number] | null>(
    (best, day) => (best === null || day.tokens > best.tokens ? day : best),
    null
  );
  return {
    most: most?.tokens ?? 0,
    items: [
      { label: t.yearTokens, value: formatCompact(total) },
      { label: t.yearActive, value: t.dayCount(days.length) },
      {
        label: most ? t.yearMost(dayLabel(most.day)) : t.yearMost(""),
        value: formatCompact(most?.tokens ?? 0),
      },
    ],
  };
}

/** Monday, Wednesday and Friday, by their row of the year (Sunday is the first). */
export const yearWeekdays = [1, 3, 5].map((weekday) => ({
  weekday,
  label: weekdayFormat.format(Date.UTC(2026, 10, 1 + weekday)),
}));

/** What an entry is called: usage nothing names, or one whose name is gone. */
export function entryName(
  by: UsageDimension,
  key: string,
  name: string | null | undefined
) {
  if (key === "") return t.unnamed[by];
  return name ?? t.unknown[by];
}

/** The color of one part of the days; usage nothing names is gray, as the rest is. */
export function seriesColor({ series }: UsageBreakdown, part: number): number | "rest" {
  const key = series[part];
  const named = key !== null && key !== undefined && key !== "";
  return named ? part : "rest";
}

/** A round number at or above the highest day, for the axis. */
export function axisTop(max: number) {
  if (max <= 0) return 1;
  const unit = 10 ** Math.floor(Math.log10(max));
  return ([1, 2, 5, 10].find((step) => step * unit >= max) ?? 10) * unit;
}

/** The first and last day of the period, as "Nov 8 – Dec 7". */
export function rangeLabel(daily: Usage["daily"]) {
  const first = daily[0]?.day;
  const last = daily.at(-1)?.day;
  return first && last ? `${shortDay(first)} – ${shortDay(last)}` : "";
}

/** Each part's cost over the whole period, in the order of `series`. */
export const seriesTotals = ({ series, daily }: UsageBreakdown) =>
  series.map((_, part) => daily.reduce((sum, day) => sum + (day[part] ?? 0), 0));

export const axisLabel = (value: number) =>
  Number.isInteger(value) ? dollars.format(value) : cents.format(value);

/** The gap between the year's first day and the Sunday its week starts on, and its weeks. */
export function yearGrid({ from, to }: Usage["year"]) {
  const start = Date.parse(from);
  const lead = new Date(start).getUTCDay();
  const length = Math.round((Date.parse(to) - start) / dayMs) + 1;
  const days = Array.from({ length }, (_, index) => ({
    day: new Date(start + index * dayMs).toISOString().slice(0, 10),
    week: Math.floor((lead + index) / 7),
    weekday: (lead + index) % 7,
  }));
  const weeks = Math.ceil((lead + length) / 7);
  const months = days.filter(
    ({ day, week }) => day.endsWith("-01") && week < weeks - 2
  );
  return { days, weeks, months };
}

/** A day's shade, 0 for none and 1 to 4 by quarters of the most of a day. */
export const yearLevel = (used: number, most: number) =>
  used > 0 ? Math.min(4, Math.ceil((used / most) * 4)) : 0;

/** The words of what is picked: one entry, one day. */
export const pickLabels = ({ only, day }: Pick<Usage, "only" | "day">) => ({
  only: only ? `${t.by[only.by]}: ${entryName(only.by, only.key, only.name)}` : null,
  day: day ? longDay(day) : null,
});
