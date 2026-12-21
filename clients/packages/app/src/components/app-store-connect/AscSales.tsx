// Sales Reports: how the app sold lately, its trend, where the units came from and what they earned.
//
// - One range at a time (7 or 30 days): the totals, the chart and the proceeds all read that range. The server sends
//   30 days, so both ranges are cut here; units by country cover the 30 days only, and say so.
// - The chart begins the day before the first unit, so a new app's launch is not 20 empty days.
// - The trend is a line over a soft area, in ink: every day of the series is on it and the range picks which fill the
//   width, so only the reader's own act moves anything (switching the range glides the line to the new scale and
//   swaps the totals); a read that brings new numbers puts them in place at once.
import type { AscSalesReports } from "@comma/core/contract";
import { formatDate, formatNumber } from "@comma/i18n";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { Badge } from "@comma/ui/components/Badge";
import { Button, ButtonGroup } from "@comma/ui/components/Button";
import { SignalBarsIcon } from "@comma/ui/components/icons";
import { TitleSwap } from "@comma/ui/components/title-swap";
import { cx } from "@comma/ui/components/utils";
import { useId, useMemo, useState } from "react";
import {
  AscAutoHeight,
  AscCard,
  AscEmpty,
  AscField,
  AscSection,
  AscSurface,
  ascPressRow,
} from "./AscKit";

type Day = {
  date: string;
  units: number;
  proceeds_by_currency?: Record<string, number>;
};
type Range = 7 | 30;

/** Countries listed before "Show all". */
const topCountries = 5;

/** `2026-11-24` at noon UTC, so it names the same day in every time zone. */
const dayOf = (date: string) => new Date(`${date}T12:00:00Z`);

const sumUnits = (days: readonly Day[]) => days.reduce((sum, d) => sum + d.units, 0);

function sumProceeds(days: readonly Day[]) {
  const total: Record<string, number> = {};
  for (const day of days)
    for (const [currency, amount] of Object.entries(day.proceeds_by_currency ?? {}))
      total[currency] = (total[currency] ?? 0) + amount;
  return Object.entries(total).filter(([, amount]) => amount !== 0);
}

/** US dollars first (what App Store Connect reports in), then the larger amounts. */
const byCurrency = (a: [string, number], b: [string, number]) =>
  a[0] === "USD" ? -1 : b[0] === "USD" ? 1 : b[1] - a[1];

/**
 * The days a range shows, as indexes into the series: its last `range` days, but from the day before the first
 * unit when that is later, and never fewer than 7 days.
 */
function windowOf(series: readonly Day[], range: Range) {
  const end = series.length;
  let start = Math.max(0, end - range);
  const first = series.findIndex((d) => d.units > 0);
  if (first > 0) start = Math.max(start, Math.min(first - 1, end - 7));
  return { start: Math.max(0, start), end };
}

function useFormats() {
  const locale = useCommaLocale();
  const messages = useCommaMessages();
  return {
    locale,
    messages,
    day: (date: string) =>
      formatDate(dayOf(date), locale, {
        month: "short",
        day: "numeric",
        timeZone: "UTC",
      }),
    weekday: (date: string) =>
      formatDate(dayOf(date), locale, { weekday: "short", timeZone: "UTC" }),
    span: (start: string, end: string) =>
      messages.asc_sales_range({
        start: formatDate(dayOf(start), locale, {
          month: "short",
          day: "numeric",
          timeZone: "UTC",
        }),
        end: formatDate(dayOf(end), locale, {
          month: "short",
          day: "numeric",
          timeZone: "UTC",
        }),
      }),
    number: (value: number) => formatNumber(value, locale),
    units: (count: number) =>
      messages.asc_sales_units_n({
        count,
        formattedCount: formatNumber(count, locale),
      }),
    money: (amount: number, currency: string) =>
      formatNumber(amount, locale, { style: "currency", currency }),
    currencyName: (code: string) => {
      try {
        return new Intl.DisplayNames([locale], { type: "currency" }).of(code) ?? code;
      } catch {
        return code;
      }
    },
    region: (code: string) => {
      try {
        return new Intl.DisplayNames([locale], { type: "region" }).of(code) ?? code;
      } catch {
        return code;
      }
    },
  };
}

/**
 * Whether what the view shows now came from the reader's own act (a new range) on the numbers they acted on: then
 * it may glide there. Numbers a read brings (another `identity`) end it, so they land at once.
 */
function useActMotion(identity: string) {
  const [actedOn, setActedOn] = useState<string | null>(null);
  return { moving: actedOn === identity, act: () => setActedOn(identity) };
}

function Change({ current, previous }: { current: number; previous: number }) {
  const f = useFormats();
  if (previous === 0)
    return current > 0 ? (
      <span className="text-xs text-tertiary">
        {f.messages.asc_sales_none_before()}
      </span>
    ) : null;
  const change = (current - previous) / previous;
  const percent = formatNumber(change, f.locale, {
    style: "percent",
    maximumFractionDigits: 0,
    signDisplay: "exceptZero",
  });
  const rounded = Math.round(change * 100);
  return (
    <span className="flex min-w-0 items-center gap-xs text-xs text-tertiary">
      <Badge
        className="shrink-0"
        color={rounded > 0 ? "success" : rounded < 0 ? "error" : "gray"}
        size="sm"
      >
        {percent}
      </Badge>
      <span className="min-w-0 truncate">
        {f.messages.asc_sales_vs_previous({ units: f.units(previous) })}
      </span>
    </span>
  );
}

/** The range's units and proceeds, side by side, with how the units compare with the range before. */
function Totals({
  days,
  before,
  range,
  firstSale,
  identity,
}: {
  days: readonly Day[];
  before: readonly Day[] | null;
  range: Range;
  firstSale: string | null;
  identity: string;
}) {
  const f = useFormats();
  const units = sumUnits(days);
  const proceeds = sumProceeds(days).toSorted(byCurrency);
  const main = proceeds[0];
  return (
    <div className="grid grid-cols-2 gap-lg">
      <div className="flex min-w-0 flex-col gap-xs">
        <span className="text-xs text-tertiary">
          {f.messages.asc_sales_units_title()}
        </span>
        <TitleSwap
          className="text-display-xs font-semibold text-primary tabular-nums"
          identity={identity}
          text={f.number(units)}
        />
        <div className="flex h-5 min-w-0 items-center">
          {before ? (
            <Change current={units} previous={sumUnits(before)} />
          ) : firstSale && range === 30 ? (
            <span className="truncate text-xs text-tertiary">
              {f.messages.asc_sales_first_sale({ date: f.day(firstSale) })}
            </span>
          ) : null}
        </div>
      </div>
      <div className="flex min-w-0 flex-col gap-xs">
        <span className="text-xs text-tertiary">{f.messages.asc_sales_proceeds()}</span>
        <TitleSwap
          className="text-display-xs font-semibold text-primary tabular-nums"
          identity={identity}
          text={main ? f.money(main[1], main[0]) : "–"}
        />
        <div className="flex h-5 min-w-0 items-center">
          {proceeds.length > 1 ? (
            <span className="truncate text-xs text-tertiary">
              {f.messages.asc_sales_more_currencies({
                count: proceeds.length - 1,
                formattedCount: f.number(proceeds.length - 1),
              })}
            </span>
          ) : null}
        </div>
      </div>
    </div>
  );
}

/**
 * Daily units as a line over a soft area, from the day before the first unit. Every day of the series is on the
 * line and the range picks which fill the width, so a new range glides it there (`moving`). Pointer or arrow keys
 * pick a day (a slider to assistive tech): a guide and a point mark it, and the line above the chart reads it out.
 */
function DailyChart({
  series,
  start,
  end,
  moving,
}: {
  series: readonly Day[];
  start: number;
  end: number;
  moving: boolean;
}) {
  const f = useFormats();
  const gradient = useId();
  const [picked, setPicked] = useState<number | null>(null);
  const shown = series.slice(start, end);
  const count = Math.max(end - start, 1);
  const max = Math.max(4, ...shown.map((d) => d.units));
  // A round top: the gridlines fall on whole numbers.
  const step = Math.ceil(max / 4);
  const top = step * 4;
  const width = 100 / count;
  // A day's point: across, the middle of its column (past the edges outside the range); down, its units on the scale.
  const xOf = (index: number) => (index - start + 0.5) * width;
  const yOf = (units: number) => 100 - (units / top) * 100;
  const points = series.map(
    (d, i) => `${xOf(i).toFixed(3)} ${yOf(d.units).toFixed(3)}`
  );
  const line = points.length ? `M ${points.join(" L ")}` : "";
  const area = points.length
    ? `M ${xOf(0).toFixed(3)} 100 L ${points.join(" L ")} L ${xOf(series.length - 1).toFixed(3)} 100 Z`
    : "";
  const peak = shown.reduce<number | null>(
    (best, d, i) =>
      d.units > 0 && (best === null || d.units >= shown[best]!.units) ? i : best,
    null
  );
  const pickedDay =
    picked !== null && picked >= start && picked < end ? series[picked] : undefined;
  const pickedMain = pickedDay
    ? sumProceeds([pickedDay]).toSorted(byCurrency)[0]
    : undefined;
  const ticks =
    count <= 7
      ? shown.map((_, i) => i)
      : [0, Math.round((count - 1) / 3), Math.round(((count - 1) * 2) / 3), count - 1];
  const empty = sumUnits(shown) === 0;
  const readout = pickedDay
    ? [
        f.day(pickedDay.date),
        f.units(pickedDay.units),
        pickedMain ? f.money(pickedMain[1], pickedMain[0]) : "",
      ]
        .filter(Boolean)
        .join(" ")
    : peak !== null
      ? f.messages.asc_sales_best_day({
          units: f.units(shown[peak]!.units),
          date: f.day(shown[peak]!.date),
        })
      : "";
  return (
    <div className="flex flex-col gap-sm">
      <div aria-hidden className="flex h-5 min-w-0 items-center gap-sm text-xs">
        {pickedDay ? (
          <>
            <span className="shrink-0 text-tertiary">{f.day(pickedDay.date)}</span>
            <span className="shrink-0 font-medium text-primary tabular-nums">
              {f.units(pickedDay.units)}
            </span>
            {pickedMain ? (
              <span className="truncate text-tertiary tabular-nums">
                {f.money(pickedMain[1], pickedMain[0])}
              </span>
            ) : null}
          </>
        ) : peak !== null ? (
          <span className="truncate text-tertiary">
            {f.messages.asc_sales_best_day({
              units: f.units(shown[peak]!.units),
              date: f.day(shown[peak]!.date),
            })}
          </span>
        ) : null}
      </div>
      <div className="flex gap-sm">
        <div
          className="relative h-32 flex-1 rounded-xs has-[input:focus-visible]:shadow-focus-gray-shadow-xs"
          onPointerLeave={() => setPicked(null)}
        >
          {/* The keyboard's way through the days: arrow keys step, and it reads out the line above. */}
          <input
            aria-label={f.messages.asc_sales_chart_label({
              start: shown[0] ? f.day(shown[0].date) : "",
              end: shown.at(-1) ? f.day(shown.at(-1)!.date) : "",
            })}
            aria-valuetext={readout}
            className="sr-only"
            disabled={empty}
            max={end - 1}
            min={start}
            onBlur={() => setPicked(null)}
            onChange={(event) => setPicked(Number(event.target.value))}
            type="range"
            value={pickedDay ? picked! : end - 1}
          />
          {(empty ? [0] : [0, 1, 2, 3, 4]).map((i) => (
            <div
              key={i}
              aria-hidden
              className={cx(
                "absolute inset-x-0 border-t-[0.5px]",
                i === 0
                  ? "border-[color:var(--color-fg-senary)]"
                  : "border-dashed border-[color:var(--comma-asc-divider)]"
              )}
              style={{ bottom: `${(i / 4) * 100}%` }}
            />
          ))}
          {/* Every day of the series is a point; days outside the range sit past the edges, clipped, ready to glide
              in, so the path keeps its shape from one range to the other. */}
          {empty ? null : (
            <svg
              aria-hidden
              className={cx(
                "pointer-events-none absolute inset-0 size-full text-fg-primary",
                moving &&
                  "[&_path]:[transition:d_var(--motion-duration-spatial-move)_var(--motion-easing-spatial-move)] motion-reduce:[&_path]:transition-none [:root[data-comma-reduced-motion=true]_&_path]:transition-none"
              )}
              preserveAspectRatio="none"
              viewBox="0 0 100 100"
            >
              <defs>
                <linearGradient id={gradient} x1="0" x2="0" y1="0" y2="1">
                  <stop offset="0" stopColor="currentColor" stopOpacity="0.14" />
                  <stop offset="1" stopColor="currentColor" stopOpacity="0" />
                </linearGradient>
              </defs>
              <path d={area} fill={`url(#${gradient})`} />
              <path
                d={line}
                fill="none"
                stroke="currentColor"
                strokeLinecap="round"
                strokeLinejoin="round"
                strokeWidth="1.5"
                vectorEffect="non-scaling-stroke"
              />
            </svg>
          )}
          <div className="absolute inset-0">
            {series.map((day, index) => {
              const inside = index >= start && index < end;
              if (!inside) return null;
              return (
                <div
                  key={day.date}
                  aria-hidden
                  className="absolute bottom-0 top-0"
                  onPointerEnter={() => setPicked(index)}
                  style={{ left: `${(index - start) * width}%`, width: `${width}%` }}
                />
              );
            })}
          </div>
          {pickedDay && picked !== null ? (
            <>
              <div
                aria-hidden
                className="pointer-events-none absolute bottom-0 top-0 border-l-[0.5px] border-dashed border-[color:var(--color-fg-quinary)]"
                style={{ left: `${xOf(picked)}%` }}
              />
              <div
                aria-hidden
                className="pointer-events-none absolute size-2 -translate-x-1/2 translate-y-1/2 rounded-full bg-fg-primary shadow-[0_0_0_2px_var(--comma-asc-card)]"
                style={{
                  left: `${xOf(picked)}%`,
                  bottom: `${(pickedDay.units / top) * 100}%`,
                }}
              />
            </>
          ) : null}
          {empty ? (
            <div className="absolute inset-0 flex items-center justify-center text-sm text-tertiary">
              {f.messages.asc_sales_empty()}
            </div>
          ) : null}
        </div>
        <div
          aria-hidden
          className="relative h-32 w-6 shrink-0 text-right text-xs text-quaternary tabular-nums"
        >
          {(empty ? [0] : [0, 1, 2, 3, 4]).map((i) => (
            <span
              key={i}
              className="absolute right-0 translate-y-1/2 leading-none"
              style={{ bottom: `${(i / 4) * 100}%` }}
            >
              {f.number(step * i)}
            </span>
          ))}
        </div>
      </div>
      {/* Dates under their bars; the first and last keep inside the chart's edges. */}
      <div aria-hidden className="flex gap-sm">
        <div className="relative h-4 flex-1 text-xs text-quaternary">
          {ticks.map((i, n) => {
            const edge = count > 7 && (n === 0 || n === ticks.length - 1);
            return (
              <span
                key={`${i}-${n}`}
                className="absolute whitespace-nowrap"
                style={
                  edge
                    ? n === 0
                      ? { left: 0 }
                      : { right: 0 }
                    : { left: `${(i + 0.5) * width}%`, transform: "translateX(-50%)" }
                }
              >
                {shown[i]
                  ? count <= 7
                    ? f.weekday(shown[i]!.date)
                    : f.day(shown[i]!.date)
                  : ""}
              </span>
            );
          })}
        </div>
        <div className="w-6 shrink-0" />
      </div>
    </div>
  );
}

/** Units by country over the 30 days, as shares; the first five, then all on request. */
function Countries({ unitsByCountry }: { unitsByCountry: Record<string, number> }) {
  const f = useFormats();
  const [all, setAll] = useState(false);
  const rows = Object.entries(unitsByCountry)
    .filter(([, units]) => units > 0)
    .toSorted((a, b) => b[1] - a[1]);
  const total = rows.reduce((sum, [, units]) => sum + units, 0);
  if (!rows.length) return null;
  const shown = all ? rows : rows.slice(0, topCountries);
  return (
    <AscSection
      action={
        <span className="pr-sm text-xs text-quaternary">
          {f.messages.asc_sales_last30()}
        </span>
      }
      title={f.messages.asc_sales_countries()}
    >
      <AscAutoHeight>
        <AscCard>
          {shown.map(([code, units]) => (
            <div
              key={code}
              className="flex min-h-11 items-center gap-md px-lg py-md text-sm"
            >
              <span className="min-w-0 flex-1 truncate text-primary">
                {f.region(code)}
              </span>
              <span
                aria-hidden
                className="comma-asc-track h-1 w-16 shrink-0 overflow-hidden rounded-full"
              >
                <span
                  className="block h-full rounded-full bg-fg-primary"
                  style={{ width: `${(units / total) * 100}%` }}
                />
              </span>
              <span className="w-10 shrink-0 text-right text-primary tabular-nums">
                {f.number(units)}
              </span>
              <span className="w-10 shrink-0 text-right text-tertiary tabular-nums">
                {formatNumber(units / total, f.locale, {
                  style: "percent",
                  maximumFractionDigits: 0,
                })}
              </span>
            </div>
          ))}
          {rows.length > topCountries ? (
            <button
              aria-expanded={all}
              className={cx(
                ascPressRow,
                "min-h-11 items-center text-sm text-secondary"
              )}
              onClick={() => setAll(!all)}
              type="button"
            >
              {all
                ? f.messages.asc_sales_show_fewer()
                : f.messages.asc_sales_show_all({
                    count: rows.length,
                    formattedCount: f.number(rows.length),
                  })}
            </button>
          ) : null}
        </AscCard>
      </AscAutoHeight>
    </AscSection>
  );
}

export function AscSalesView({
  data,
  onReconnect,
}: {
  data: AscSalesReports;
  /** Signs in again in a Task, which reads the vendor number; without it the view only says what is missing. */
  onReconnect?: () => void;
}) {
  const f = useFormats();
  const [range, setRange] = useState<Range>(7);
  const series = useMemo(() => data.daily_series ?? [], [data.daily_series]);
  // New numbers from a read land at once; the same numbers in another range swap.
  const identity = `${data.end_date ?? ""}:${data.total_units ?? sumUnits(series)}`;
  const { moving, act } = useActMotion(identity);
  if (!data.vendor_available)
    return (
      // No vendor number yet: what is missing, and the one act that fetches it.
      <AscEmpty
        action={
          onReconnect ? (
            <Button hierarchy="secondary-gray" onPress={onReconnect} size="medium">
              {f.messages.asc_sales_reconnect()}
            </Button>
          ) : undefined
        }
        body={f.messages.asc_sales_no_vendor()}
        className="min-h-80"
        icon={<SignalBarsIcon className="size-6" />}
        title={f.messages.asc_sales_no_vendor_title()}
        tone="attention"
      />
    );

  const { start, end } = windowOf(series, range);
  const days = series.slice(Math.max(0, end - range), end);
  // The range before, when the series reaches back that far.
  const before =
    end - 2 * range >= 0 ? series.slice(end - 2 * range, end - range) : null;
  const firstIndex = series.findIndex((d) => d.units > 0);
  const firstSale = firstIndex > 0 ? series[firstIndex]!.date : null;
  const proceeds = sumProceeds(days).toSorted(byCurrency);
  const first = series[start];
  const last = series[end - 1];
  const pick = (id: string) => {
    const next = Number(id) as Range;
    if (next === range) return;
    act();
    setRange(next);
  };

  return (
    <div className="flex flex-col gap-3xl">
      <div className="flex flex-col gap-md">
        <div className="flex items-center justify-between gap-md">
          <ButtonGroup
            aria-label={f.messages.asc_sales_range_label()}
            size="medium"
            className="dark:bg-[color:var(--comma-asc-well)]"
            variant="segmented"
            items={[
              { id: "7", label: f.messages.asc_sales_range_7() },
              { id: "30", label: f.messages.asc_sales_range_30() },
            ]}
            onChange={pick}
            value={String(range)}
          />
          {first && last ? (
            <span className="truncate text-xs text-tertiary tabular-nums">
              {f.span(first.date, last.date)}
            </span>
          ) : null}
        </div>
        <AscSurface className="flex flex-col gap-lg" hero>
          <Totals
            before={before}
            days={days}
            firstSale={firstSale}
            identity={identity}
            range={range}
          />
          {series.length ? (
            <div className="border-t-[0.5px] border-[color:var(--comma-asc-divider)] pt-md">
              <DailyChart end={end} moving={moving} series={series} start={start} />
            </div>
          ) : null}
        </AscSurface>
      </div>

      <Countries unitsByCountry={data.units_by_country ?? {}} />

      {proceeds.length ? (
        <AscSection
          action={
            <span className="pr-sm text-xs text-quaternary">
              {range === 7
                ? f.messages.asc_sales_last7()
                : f.messages.asc_sales_last30()}
            </span>
          }
          title={f.messages.asc_sales_by_currency()}
        >
          <AscCard>
            {proceeds.map(([currency, amount]) => (
              <AscField
                key={currency}
                label={f.currencyName(currency)}
                value={f.money(amount, currency)}
              />
            ))}
          </AscCard>
        </AscSection>
      ) : null}
    </div>
  );
}
