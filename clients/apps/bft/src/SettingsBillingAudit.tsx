import { Button } from "@comma/ui/components/Button";
import { Dropdown } from "@comma/ui/components/dropdown";
import { InputField } from "@comma/ui/components/input";
import { useId, useState } from "react";
import { billingAuditExportHref } from "./api";
import type { BillingAudit, BillingAuditFilters } from "./billingApi";
import {
  BillingPicker,
  BillingStatus,
  BillingTable,
  BillingTime,
  formatUsd,
  usdCredits,
} from "./billingView";
import { DialogError } from "./dialogs";
import { formatInteger } from "./format";
import { messages } from "./messages";
import { dataKey, useApi, useResource } from "./resource";
import { FormSection, useWrite } from "./settingsForm";
import { ErrorState, Skeleton } from "./states";

const t = messages.billing;
const day = 86_400_000;
const ranges = [
  { id: "7", label: t.last7 },
  { id: "30", label: t.last30 },
  { id: "90", label: t.last90 },
  { id: "custom", label: t.custom },
];
const personLabel = (name: string | null, email: string | null) =>
  name ?? email ?? t.unattributed;

const money = (amount: string | null) =>
  amount === null ? t.noValue : formatUsd(Number(amount));

/** The UTC calendar day of an instant, as a date field holds it. */
const utcDay = (ms: number) => new Date(ms).toISOString().slice(0, 10);

/**
 * Filters apply as soon as they change. The last results stay on screen
 * while the next read runs, and the exports always use the applied filters.
 */
export function SettingsBillingAudit({
  org,
  swarms,
}: {
  org: string;
  swarms: readonly { id: string; name: string }[];
}) {
  const api = useApi();
  const [range, setRange] = useState("30");
  const [dates, setDates] = useState({ start: "", end: "" });
  const [model, setModel] = useState("");
  const [filters, setFilters] = useState<BillingAuditFilters>({});
  const [invalid, setInvalid] = useState(false);
  const [resource, retry] = useResource(
    `billing:audit:${org}:${JSON.stringify(filters)}`,
    (signal) => api.billingAudit(org, filters, signal)
  );
  const [shown, setShown] = useState<BillingAudit | null>(null);
  if (resource.state === "ready" && resource.data !== shown) setShown(resource.data);
  const [members] = useResource(`billing:audit-members:${org}`, (signal) =>
    api.members(org, signal)
  );
  const [knownModels, setKnownModels] = useState<BillingAudit["summary"]["by_model"]>(
    []
  );
  if (
    resource.state === "ready" &&
    !filters.model &&
    !filters.project_id &&
    !filters.member_user_id &&
    filters.source === undefined &&
    resource.data.summary.by_model !== knownModels
  ) {
    setKnownModels(resource.data.summary.by_model);
  }

  /** Applies a valid range; an edited one that is not says so and keeps the results. */
  const applyDays = (start: string, end: string, edited = false) => {
    const from = Date.parse(start);
    const to = Date.parse(end) + day;
    const valid =
      Number.isFinite(from) &&
      Number.isFinite(to) &&
      from < to &&
      to - from <= 90 * day;
    setInvalid(!valid && edited);
    if (valid)
      setFilters((current) => ({
        ...current,
        from: new Date(from).toISOString(),
        to: new Date(to).toISOString(),
      }));
  };
  const chooseRange = (next: string) => {
    setRange(next);
    setInvalid(false);
    const now = new Date().getTime();
    if (next !== "custom") {
      setFilters((current) => ({
        ...current,
        from: new Date(now - Number(next) * day).toISOString(),
        to: new Date(now).toISOString(),
      }));
      return;
    }
    // Start from the days the previous range covered, so nothing jumps.
    const days = range === "custom" ? 30 : Number(range);
    const start = utcDay(now - (days - 1) * day);
    const end = utcDay(now);
    setDates({ start, end });
    applyDays(start, end);
  };
  const changeDates = (patch: Partial<typeof dates>) => {
    const next = { ...dates, ...patch };
    setDates(next);
    applyDays(next.start, next.end, true);
  };
  const source = filters.project_id ?? filters.source ?? "";
  const chooseSource = (next: string) =>
    setFilters(({ source: _, ...current }) => ({
      ...current,
      ...(next === "" ? {} : { source: next === "team_workspace" ? next : "swarm" }),
      project_id:
        next === "" || next === "team_workspace" || next === "swarm" ? null : next,
    }));
  const chooseModel = (next: string) => {
    setModel(next);
    const selected = knownModels.find((row) => modelKey(row) === next);
    setFilters((current) => ({
      ...current,
      model: selected?.model ?? (next || null),
      provider: selected?.provider ?? null,
    }));
  };

  const rows = members.state === "ready" ? members.data.members : [];
  return (
    <FormSection
      id="usage-audit"
      title={t.audit}
      action={
        shown && resource.state !== "error" && shown.summary.total.row_count > 0 ? (
          <div className="bft-billing-actions">
            <a
              className="bft-btn bft-btn-sm"
              href={billingAuditExportHref(org, exportFilters(shown), "csv")}
              download
            >
              {t.csv}
            </a>
            <a
              className="bft-btn bft-btn-sm"
              href={billingAuditExportHref(org, exportFilters(shown), "json")}
              download
            >
              {t.json}
            </a>
          </div>
        ) : null
      }
    >
      <div className="bft-billing-fields bft-billing-filters">
        <Dropdown
          className="bft-form-field"
          items={ranges}
          label={t.dateRange}
          size="sm"
          value={range}
          onChange={chooseRange}
        />
        <BillingPicker
          label={t.source}
          empty={t.allSources}
          value={source}
          options={[
            { id: "team_workspace", label: t.teamWorkspace },
            { id: "swarm", label: t.allSwarms },
            ...swarms.map((swarm) => ({
              id: swarm.id,
              label: swarm.name,
              detail: t.swarm,
            })),
          ]}
          onChange={chooseSource}
        />
        <BillingPicker
          label={t.member}
          empty={t.allMembers}
          value={filters.member_user_id ?? ""}
          options={rows.map((row) => ({
            id: row.user_id,
            label: personLabel(row.name, row.email),
            ...(row.name && row.email ? { detail: row.email } : {}),
          }))}
          onChange={(member) =>
            setFilters((current) => ({ ...current, member_user_id: member || null }))
          }
        />
        <BillingPicker
          label={t.model}
          empty={t.allModels}
          value={model}
          options={knownModels
            .filter((row) => row.model !== null)
            .map((row) => ({
              label: row.model ?? t.unattributed,
              id: modelKey(row),
              ...(row.provider ? { detail: row.provider } : {}),
            }))}
          allowId={/^[a-zA-Z0-9][a-zA-Z0-9._:/-]{0,255}$/}
          typedLabel={t.useModel}
          onChange={chooseModel}
        />
      </div>
      {range === "custom" ? (
        <div className="bft-billing-fields">
          <InputField
            label={t.from}
            type="date"
            fieldSize="sm"
            value={dates.start}
            onChange={(event) => changeDates({ start: event.target.value })}
            wrapperClassName="bft-form-field"
          />
          <InputField
            label={t.to}
            type="date"
            fieldSize="sm"
            value={dates.end}
            onChange={(event) => changeDates({ end: event.target.value })}
            wrapperClassName="bft-form-field"
          />
        </div>
      ) : null}
      <DialogError message={invalid ? t.datesInvalid : undefined} />
      {resource.state === "error" ? (
        <ErrorState onRetry={retry} />
      ) : shown ? (
        <div aria-busy={resource.state === "loading"} className="bft-form">
          <AuditResults data={shown} org={org} key={dataKey(shown)} />
        </div>
      ) : (
        <Skeleton height={32} />
      )}
    </FormSection>
  );
}

const modelKey = (row: { provider: string | null; model: string | null }) =>
  JSON.stringify([row.provider, row.model]);

function exportFilters(data: BillingAudit): BillingAuditFilters {
  const { limit: _, ...filters } = data.filters;
  return filters;
}

function AuditResults({ data, org }: { data: BillingAudit; org: string }) {
  const api = useApi();
  const write = useWrite();
  const [page, setPage] = useState(data);
  const [positions, setPositions] = useState<string[]>([]);
  const { total, by_member, by_swarm, by_model } = data.summary;
  const applied = data.filters;
  const navigate = (next: string[]) => {
    const cursor = next.at(-1);
    if (!cursor) {
      setPage(data);
      setPositions([]);
      return;
    }
    write.run(
      () =>
        api.billingAudit(org, {
          ...exportFilters(data),
          limit: data.filters.limit,
          cursor,
        }),
      (result) => {
        setPage(result);
        setPositions(next);
      }
    );
  };
  const nextCursor = page.has_more ? page.next_cursor : null;
  if (total.row_count === 0 && page.items.length === 0)
    return <p className="bft-form-section-note">{t.noUsage}</p>;
  return (
    <>
      <div className="bft-billing-total">
        <p className="bft-billing-balance-label">{t.charged}</p>
        <p className="bft-billing-total-line">
          <span className="bft-billing-total-main">{money(total.usd_amount)}</span>
          <span>{t.entries(formatInteger(total.row_count), total.row_count)}</span>
          {total.grace_credits > 0 ? (
            <span data-tone="warn">
              {t.beyondBalance(usdCredits(total.grace_credits))}
            </span>
          ) : null}
        </p>
      </div>
      <div className="bft-billing-fields bft-billing-breakdowns">
        {/* A breakdown by what is already filtered repeats the total. */}
        {applied.member_user_id ? null : (
          <AuditBreakdown
            title={t.byMember}
            rows={by_member.map((row) => ({
              label: personLabel(row.member_name, row.member_email),
              amount: row.usd_amount,
            }))}
          />
        )}
        {applied.project_id || applied.source === "team_workspace" ? null : (
          <AuditBreakdown
            title={t.bySwarm}
            rows={by_swarm.map((row) => ({
              label: row.swarm_name ?? t.unattributed,
              amount: row.usd_amount,
            }))}
          />
        )}
        {applied.model ? null : (
          <AuditBreakdown
            title={t.byModel}
            rows={by_model.map((row) => ({
              label: row.model ?? t.unattributed,
              amount: row.usd_amount,
            }))}
          />
        )}
      </div>
      <BillingTable
        label={t.audit}
        // On a phone, Source and Model give way: the breakdowns above carry them.
        columns={[
          { label: t.eventTime, className: "bft-billing-time" },
          t.member,
          { label: t.source, className: "bft-billing-wide" },
          { label: t.model, className: "bft-billing-wide" },
          { label: t.charged, className: "bft-billing-num" },
        ]}
      >
        {page.items.map((row) => (
          <tr key={row.id}>
            <td className="bft-billing-time">
              <BillingTime iso={row.inserted_at} />
            </td>
            <td>
              {personLabel(row.member_name, row.member_email)}
              {row.member_name && row.member_email ? (
                <div className="bft-form-section-note">
                  <Email address={row.member_email} />
                </div>
              ) : null}
            </td>
            <td className="bft-billing-wide">
              {row.source === "swarm"
                ? (row.swarm_name ?? t.swarm)
                : row.source === "team_workspace"
                  ? t.teamWorkspace
                  : t.unattributed}
            </td>
            <td className="bft-billing-wide">
              {row.model ?? t.noValue}
              {row.provider ? (
                <div className="bft-form-section-note">{row.provider}</div>
              ) : null}
            </td>
            <td className="bft-billing-num">
              {money(row.usd_amount)}
              {row.status === "charged" ? null : (
                <div>
                  <BillingStatus status={row.status} />
                </div>
              )}
            </td>
          </tr>
        ))}
      </BillingTable>
      <DialogError message={write.error} />
      {positions.length || nextCursor ? (
        <div className="bft-billing-pager">
          <Button
            hierarchy="tertiary-gray"
            isDisabled={!positions.length || write.busy}
            onPress={() => navigate(positions.slice(0, -1))}
            size="sm"
          >
            {t.previousPage}
          </Button>
          <output className="bft-billing-page-number" aria-label={t.pageNumber}>
            {positions.length + 1}
          </output>
          <Button
            hierarchy="tertiary-gray"
            isDisabled={!nextCursor || write.busy}
            onPress={() => {
              if (nextCursor) navigate([...positions, nextCursor]);
            }}
            size="sm"
          >
            {t.nextPage}
          </Button>
        </div>
      ) : null}
    </>
  );
}

/** An address that may wrap after its `@` on a phone, never inside a word. */
function Email({ address }: { address: string }) {
  const at = address.indexOf("@");
  if (at < 0) return address;
  return (
    <>
      {address.slice(0, at + 1)}
      <wbr />
      {address.slice(at + 1)}
    </>
  );
}

function AuditBreakdown({
  title,
  rows,
}: {
  title: string;
  rows: { label: string; amount: string | null }[];
}) {
  const headingId = useId();
  if (!rows.length) return null;
  return (
    <section aria-labelledby={headingId} className="bft-billing-group">
      <h3 className="bft-billing-subhead" id={headingId}>
        {title}
      </h3>
      <ul className="bft-list bft-setting-rows">
        {rows.slice(0, 5).map((row, index) => (
          <li className="bft-setting-row bft-billing-breakdown" key={index}>
            <span>{row.label}</span>
            <span className="bft-billing-num">{money(row.amount)}</span>
          </li>
        ))}
      </ul>
    </section>
  );
}
