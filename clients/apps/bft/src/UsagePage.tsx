import { Button } from "@comma/ui/components/Button";
import { ButtonGroup } from "@comma/ui/components/Button/ButtonGroup";
import { XIcon } from "@comma/ui/components/icons";
import { ScrollArea } from "@comma/ui/components/scroll-area";
import { useState } from "react";
import { BftApiError } from "./api";
import { showFlash } from "./flash";
import { formatCompact, formatInteger, formatRelative } from "./format";
import { messages } from "./messages";
import { orgHref, projectHref } from "./navSpec";
import { useApi, useLastReady, useResource } from "./resource";
import { navigate, spaLinkClick, useSearch } from "./router";
import { ErrorState, Forbidden, Skeleton, StaleNotice } from "./states";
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
import {
  usageDimensions,
  type Usage,
  type UsageBreakdown,
  type UsageDimension,
  type UsageEntry,
  type UsageQuery,
  type UsageSum,
} from "./usageApi";
import { saveUsageImage } from "./usageImage";

const t = messages.usage;

const isDimension = (value: string | null): value is UsageDimension =>
  (usageDimensions as readonly (string | null)[]).includes(value);

/**
 * What an organization's agents, or one Agent Swarm's, used: the last 7 or 30
 * days against the days before, each day split by one dimension, the entries
 * that used the most, and a year of days. The address keeps what is picked.
 */
export function UsagePage({
  org,
  orgName,
  project,
}: {
  org: string;
  orgName: string | undefined;
  project?: string;
}) {
  const api = useApi();
  const search = useSearch();
  const params = new URLSearchParams(search);
  const only = params.get("only");
  const key = params.get("key");
  const query: UsageQuery = {
    days: params.get("days") === "7" ? 7 : 30,
    day: params.get("day"),
    only: isDimension(only) && key !== null ? { by: only, key } : null,
  };
  const read = new URLSearchParams(params);
  read.delete("by");
  const scope = `usage:${org}:${project ?? ""}`;
  const [first, retry] = useResource(`${scope}:${read}`, (signal) =>
    api.usage(org, project ?? null, query, signal)
  );
  const { data, resource, stale } = useLastReady(first, scope);
  const path = project ? projectHref(org, project, "/usage") : orgHref(org, "/usage");

  const pick = (changes: Record<string, string | null>) => {
    const next = new URLSearchParams(search);
    for (const [name, value] of Object.entries(changes)) {
      if (value === null) next.delete(name);
      else next.set(name, value);
    }
    navigate(next.size > 0 ? `${path}?${next}` : path, { replace: true });
  };

  if (
    first.state === "error" &&
    first.error instanceof BftApiError &&
    first.error.status === 403
  )
    return <Forbidden org={org} />;

  const picked = data && pickLabels(data);
  const asked = params.get("by");
  const shown =
    data?.breakdowns.find(({ by }) => by === asked) ??
    data?.breakdowns.find(({ by }) => by !== data.only?.by) ??
    data?.breakdowns[0];

  return (
    <div className="bft-page">
      <div className="bft-page-header">
        <div className="bft-page-heading">
          <h1>{t.title}</h1>
          <p>{t.description(data?.project?.name)}</p>
        </div>
        <div className="bft-page-actions">
          {data && shown ? (
            <Button
              hierarchy="secondary-gray"
              isDisabled={resource.state !== "ready"}
              onPress={() => {
                saveUsageImage(data, shown, orgName).catch(() =>
                  showFlash({ kind: "error", text: t.exportFailed }, path)
                );
              }}
              size="sm"
            >
              {t.exportImage}
            </Button>
          ) : null}
          <ButtonGroup
            aria-label={t.period}
            items={[
              { id: "7", label: t.lastDays(7) },
              { id: "30", label: t.lastDays(30) },
            ]}
            onChange={(days) => pick({ days: days === "30" ? null : days, day: null })}
            size="sm"
            value={String(query.days)}
            variant="segmented"
          />
        </div>
      </div>
      {resource.state === "error" && !data ? (
        <div className="bft-panel bft-panel-fill">
          <ErrorState onRetry={retry} />
        </div>
      ) : (
        <ScrollArea
          className="bft-usage-scroll"
          contentClassName="bft-usage"
          edgeEffect="none"
          orientation="vertical"
          scrollbarVisibility="hover"
          viewportClassName="bft-scroll-viewport"
        >
          {stale ? <StaleNotice onRetry={retry} /> : null}
          <Figures data={data} />
          {data && shown ? (
            <>
              {picked?.only || picked?.day ? (
                <div className="bft-usage-toolbar">
                  {picked.only ? (
                    <Pick
                      label={picked.only}
                      onClear={() => pick({ only: null, key: null })}
                    />
                  ) : null}
                  {picked.day ? (
                    <Pick label={picked.day} onClear={() => pick({ day: null })} />
                  ) : null}
                </div>
              ) : null}
              <Daily
                breakdown={shown}
                data={data}
                onDay={(day) => pick({ day: day === data.day ? null : day })}
                split={
                  <ButtonGroup
                    aria-label={t.split}
                    items={data.breakdowns
                      .filter(({ by }) => by !== data.only?.by)
                      .map(({ by }) => ({ id: by, label: t.by[by] }))}
                    onChange={(by) => pick({ by })}
                    size="sm"
                    value={shown.by}
                    variant="segmented"
                  />
                }
              />
              <Ranking
                key={`${shown.by}:${read}`}
                breakdown={shown}
                data={data}
                onOnly={(entry) => pick({ only: shown.by, key: entry.key, by: null })}
              />
              <Year year={data.year} />
            </>
          ) : (
            <div aria-busy="true" className="bft-panel bft-panel-body">
              <Skeleton height={260} />
            </div>
          )}
          {data ? (
            <p className="bft-usage-note">
              {t.basis}
              {data.refreshed_at
                ? ` ${t.refreshed(formatRelative(data.refreshed_at) ?? "")}`
                : ""}
            </p>
          ) : null}
        </ScrollArea>
      )}
    </div>
  );
}

function Pick({ label, onClear }: { label: string; onClear: () => void }) {
  return (
    <span className="bft-usage-pick">
      <span className="bft-truncate">{label}</span>
      <Button
        aria-label={t.clear(label)}
        hierarchy="tertiary-gray"
        iconLeading={<XIcon />}
        iconOnly
        onPress={onClear}
        size="xs"
      />
    </span>
  );
}

function Figures({ data }: { data: Usage | undefined }) {
  return (
    <div className="bft-usage-figures">
      {data
        ? figures(data).map(({ key, label, value, title, detail, change }) => {
            const most = Math.max(...data.daily.map((day) => day[key]));
            return (
              <section className="bft-usage-figure" data-figure={key} key={label}>
                <h2>
                  <span aria-hidden="true" className="bft-usage-figure-dot" />
                  {label}
                </h2>
                <p className="bft-usage-figure-value">
                  <span title={title}>{value}</span>
                  {change ? (
                    <span className="bft-usage-change" title={t.versus(data.days)}>
                      {change}
                    </span>
                  ) : null}
                </p>
                <p>{detail}</p>
                <span aria-hidden="true" className="bft-usage-spark">
                  {data.daily.map((day) => (
                    <span
                      data-on={
                        data.day === null || data.day === day.day ? true : undefined
                      }
                      key={day.day}
                      style={{
                        height: `${most > 0 ? Math.max((day[key] / most) * 100, 4) : 4}%`,
                      }}
                    />
                  ))}
                </span>
              </section>
            );
          })
        : Array.from({ length: 4 }, (_, index) => (
            <div aria-busy="true" className="bft-usage-figure" key={index}>
              <Skeleton width="40%" />
              <Skeleton height={28} width="50%" />
              <Skeleton width="60%" />
            </div>
          ))}
    </div>
  );
}

const nameOf = ({ by, items }: UsageBreakdown, key: string | null) =>
  key === null
    ? t.others
    : entryName(by, key, items.find((item) => item.key === key)?.name);

function Daily({
  data,
  breakdown,
  split,
  onDay,
}: {
  data: Usage;
  breakdown: UsageBreakdown;
  split: React.ReactNode;
  onDay: (day: string) => void;
}) {
  const [hovered, setHovered] = useState<number | null>(null);
  const pickedAt = data.day ? data.daily.findIndex(({ day }) => day === data.day) : -1;
  const at = hovered ?? (pickedAt >= 0 ? pickedAt : null);
  const day = at === null ? undefined : data.daily[at];
  const parts =
    day && at !== null ? (breakdown.daily[at] ?? []) : seriesTotals(breakdown);
  const average =
    data.daily.reduce((sum, one) => sum + one.cost, 0) / Math.max(data.daily.length, 1);
  const unpriced = data.daily.some(({ unpriced_calls }) => unpriced_calls > 0);

  return (
    <section aria-labelledby="bft-usage-days" className="bft-panel bft-usage-card">
      <div className="bft-usage-hero">
        <div className="bft-usage-headline" aria-live="polite">
          <h2 id="bft-usage-days">{day ? longDay(day.day) : t.average}</h2>
          <p className="bft-usage-headline-value">
            {day ? costOf(day) : `${unpriced ? "≥" : ""}${money(average)}`}
          </p>
          <p>
            {day
              ? t.callsAndTokens(formatCompact(day.calls), formatCompact(tokens(day)))
              : rangeLabel(data.daily)}
          </p>
        </div>
        {split}
      </div>
      <ul className="bft-usage-legend">
        {breakdown.series.map((key, part) => (
          <li key={key ?? "rest"}>
            <span
              aria-hidden="true"
              className="bft-usage-swatch"
              data-series={seriesColor(breakdown, part)}
            />
            <span className="bft-truncate">{nameOf(breakdown, key)}</span>
            <span className="bft-usage-legend-value">{money(parts[part] ?? 0)}</span>
          </li>
        ))}
      </ul>
      {data.daily.every(({ calls }) => calls === 0) ? (
        <p className="bft-empty">{t.empty}</p>
      ) : (
        <Days
          at={at}
          breakdown={breakdown}
          data={data}
          onDay={onDay}
          onHover={setHovered}
        />
      )}
      {breakdown.since ? (
        <p className="bft-usage-since">
          {t.since(dayLabel(breakdown.since.slice(0, 10)))}
        </p>
      ) : null}
    </section>
  );
}

function Ranking({
  data,
  breakdown,
  onOnly,
}: {
  data: Usage;
  breakdown: UsageBreakdown;
  onOnly: (entry: UsageEntry) => void;
}) {
  const { by, items, series, rest } = breakdown;
  const [all, setAll] = useState(false);
  if (items.length === 0) return null;
  const listed = all ? items : items.slice(0, 10);
  return (
    <section aria-labelledby="bft-usage-ranking" className="bft-panel bft-usage-card">
      <div className="bft-usage-head">
        <h2 id="bft-usage-ranking">{t.ranking(t.by[by])}</h2>
      </div>
      <table aria-labelledby="bft-usage-ranking" className="bft-table bft-usage-table">
        <thead>
          <tr>
            <th>{t.by[by]}</th>
            <th className="bft-usage-col-share">{t.share}</th>
            <th className="bft-col-num bft-usage-col-calls">{t.calls}</th>
            <th className="bft-col-num">{t.tokens}</th>
            <th className="bft-col-num">{t.cost}</th>
          </tr>
        </thead>
        <tbody>
          {listed.map((item) => (
            <Row
              color={seriesColor(breakdown, series.indexOf(item.key))}
              key={item.key}
              sum={item}
              total={data.total}
            >
              <EntryName by={by} entry={item} onOnly={onOnly} />
            </Row>
          ))}
          {rest && listed.length === items.length ? (
            <Row color="rest" sum={rest} total={data.total}>
              {t.others}
            </Row>
          ) : null}
        </tbody>
      </table>
      {listed.length < items.length ? (
        <button className="bft-usage-all" onClick={() => setAll(true)} type="button">
          {t.showAll(items.length)}
        </button>
      ) : null}
    </section>
  );
}

function EntryName({
  by,
  entry,
  onOnly,
}: {
  by: UsageDimension;
  entry: UsageEntry;
  onOnly: (entry: UsageEntry) => void;
}) {
  const name = entryName(by, entry.key, entry.name);
  const detail = entry.detail ? (
    <span className="bft-usage-detail">{entry.detail}</span>
  ) : null;
  // A conversation opens; anything else is seen alone.
  if (entry.href)
    return (
      <>
        <a className="bft-link" href={entry.href} onClick={spaLinkClick} title={name}>
          {name}
        </a>
        {detail}
      </>
    );
  if (by === "conversations" || entry.key === "")
    return (
      <>
        <span className="bft-truncate" title={name}>
          {name}
        </span>
        {detail}
      </>
    );
  return (
    <>
      <button
        className="bft-usage-only"
        onClick={() => onOnly(entry)}
        title={t.seeOnly(name)}
        type="button"
      >
        {name}
      </button>
      {detail}
    </>
  );
}

function Row({
  color,
  sum,
  total,
  children,
}: {
  color: number | "rest";
  sum: UsageSum;
  total: UsageSum;
  children: React.ReactNode;
}) {
  const share =
    total.cost > 0 ? ratio(sum.cost, total.cost) : ratio(sum.calls, total.calls);
  const percent = share > 0 && share < 0.01 ? "<1%" : percentFormat.format(share);
  return (
    <tr>
      <td>
        <span className="bft-usage-name">
          <span aria-hidden="true" className="bft-usage-swatch" data-series={color} />
          {children}
        </span>
      </td>
      <td aria-label={percent} className="bft-usage-col-share">
        <span className="bft-usage-share">
          <span aria-hidden="true" className="bft-usage-meter">
            <span data-series={color} style={{ width: `${share * 100}%` }} />
          </span>
          <span className="bft-usage-percent">{percent}</span>
        </span>
      </td>
      <td className="bft-col-num bft-usage-col-calls">{formatCompact(sum.calls)}</td>
      <td className="bft-col-num" title={formatInteger(tokens(sum))}>
        {formatCompact(tokens(sum))}
      </td>
      <td className="bft-col-num">{costOf(sum)}</td>
    </tr>
  );
}

function Days({
  data,
  breakdown,
  at,
  onDay,
  onHover,
}: {
  data: Usage;
  breakdown: UsageBreakdown;
  at: number | null;
  onDay: (day: string) => void;
  onHover: (index: number | null) => void;
}) {
  const top = axisTop(Math.max(...data.daily.map(({ cost }) => cost)));
  const last = data.daily.length - 1;

  return (
    <div className="bft-usage-chart">
      <div aria-hidden="true" className="bft-usage-grid-lines">
        {[1, 0.5, 0].map((of) => (
          <span key={of} style={{ top: `${(1 - of) * 100}%` }}>
            <span>{axisLabel(top * of)}</span>
          </span>
        ))}
      </div>
      <div className="bft-usage-plot" onPointerLeave={() => onHover(null)}>
        {data.daily.map((day, index) => (
          <button
            aria-label={t.dayLabel(
              longDay(day.day),
              costOf(day),
              formatCompact(tokens(day))
            )}
            aria-pressed={data.day === day.day}
            className="bft-usage-day"
            data-at={at === index ? true : undefined}
            data-dim={at !== null && at !== index ? true : undefined}
            key={day.day}
            onBlur={() => onHover(null)}
            onClick={() => onDay(day.day)}
            onFocus={() => onHover(index)}
            onPointerEnter={() => onHover(index)}
            type="button"
          >
            <span className="bft-usage-column">
              <span
                className="bft-usage-bar"
                style={{ height: `${(day.cost / top) * 100}%` }}
              >
                {/* A part too thin to see is left out, as a hairline would be noise. */}
                {(breakdown.daily[index] ?? []).map((cost, part) =>
                  cost / top >= 0.012 ? (
                    <span
                      data-series={seriesColor(breakdown, part)}
                      key={part}
                      style={{ flexGrow: cost }}
                    />
                  ) : null
                )}
              </span>
            </span>
            <span className="bft-usage-tick">
              {data.daily.length <= 10 || (last - index) % 7 === 0
                ? index === last
                  ? t.today
                  : dayLabel(day.day)
                : ""}
            </span>
          </button>
        ))}
      </div>
    </div>
  );
}

/** A year of days as GitHub draws contributions: a column a week, Sunday first. */
function Year({ year }: { year: Usage["year"] }) {
  const used = new Map(year.days.map(({ day, tokens: n }) => [day, n]));
  const { most, items } = yearFigures(year);
  const { days, weeks, months } = yearGrid(year);

  return (
    <section aria-labelledby="bft-usage-year" className="bft-panel bft-usage-card">
      <div className="bft-usage-head">
        <h2 id="bft-usage-year">{t.year}</h2>
      </div>
      <div className="bft-usage-year">
        <div className="bft-usage-calendar">
          <figure
            aria-label={t.yearSummary(items[0]?.value ?? "", year.days.length)}
            className="bft-usage-grid"
            style={{ gridTemplateColumns: `auto repeat(${weeks}, 11px)` }}
          >
            {months.map(({ day, week }) => (
              <span
                className="bft-usage-month"
                key={day}
                style={{ gridColumnStart: week + 2 }}
              >
                {monthFormat.format(Date.parse(day))}
              </span>
            ))}
            {yearWeekdays.map(({ weekday, label }) => (
              <span
                className="bft-usage-weekday"
                key={weekday}
                style={{ gridRowStart: weekday + 2 }}
              >
                {label}
              </span>
            ))}
            {days.map(({ day, week, weekday }) => {
              const n = used.get(day) ?? 0;
              return (
                <span
                  className="bft-usage-cell"
                  data-level={yearLevel(n, most)}
                  key={day}
                  style={{ gridColumnStart: week + 2, gridRowStart: weekday + 2 }}
                  title={t.yearDay(longDay(day), formatCompact(n))}
                />
              );
            })}
          </figure>
          <p aria-hidden="true" className="bft-usage-levels">
            {t.less}
            {[0, 1, 2, 3, 4].map((level) => (
              <span className="bft-usage-cell" data-level={level} key={level} />
            ))}
            {t.more}
          </p>
        </div>
        <dl className="bft-usage-year-figures">
          {items.map(({ label, value }) => (
            <div key={label}>
              <dt>{label}</dt>
              <dd>{value}</dd>
            </div>
          ))}
        </dl>
      </div>
    </section>
  );
}
