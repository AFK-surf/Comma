import { Button } from "@comma/ui/components/Button";
import { Dropdown } from "@comma/ui/components/dropdown";
import { InputField } from "@comma/ui/components/input";
import { useState } from "react";
import { billingAuditExportHref } from "./api";
import type { BillingAudit, BillingAuditFilters } from "./billingApi";
import {
  BillingPicker,
  BillingResource,
  BillingStatus,
  BillingTable,
  formatUsd,
} from "./billingView";
import { DialogError } from "./dialogs";
import { formatDateTime, formatInteger } from "./format";
import { messages } from "./messages";
import { MetricCards } from "./MetricCards";
import { dataKey, useApi, useResource } from "./resource";
import { FormSection, useWrite } from "./settingsForm";

const t = messages.billing;
const day = 86_400_000;
const ranges = [
  { id: "7", label: t.last7 },
  { id: "30", label: t.last30 },
  { id: "90", label: t.last90 },
  { id: "custom", label: t.custom },
];
const sources = [
  { id: "all", label: t.allSources },
  { id: "team_workspace", label: t.teamWorkspace },
  { id: "swarm", label: t.swarm },
];
const personLabel = (name: string | null, email: string | null) =>
  name ?? email ?? t.unattributed;

const money = (amount: string | null) =>
  amount === null ? t.noValue : formatUsd(Number(amount));

export function SettingsBillingAudit({
  org,
  swarms,
}: {
  org: string;
  swarms: readonly { id: string; name: string }[];
}) {
  const api = useApi();
  const [draft, setDraft] = useState({
    range: "30",
    start: "",
    end: "",
    source: "all" as NonNullable<BillingAuditFilters["source"]>,
    member: "",
    swarm: "",
    model: "",
  });
  const [filters, setFilters] = useState<BillingAuditFilters>({});
  const [invalid, setInvalid] = useState(false);
  const [resource, retry] = useResource(
    `billing:audit:${org}:${JSON.stringify(filters)}`,
    (signal) => api.billingAudit(org, filters, signal)
  );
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

  const set = (patch: Partial<typeof draft>) => {
    setInvalid(false);
    setDraft((current) => ({ ...current, ...patch }));
  };
  const apply = () => {
    const to =
      draft.range === "custom" ? Date.parse(draft.end) + day : new Date().getTime();
    const from =
      draft.range === "custom"
        ? Date.parse(draft.start)
        : to - Number(draft.range) * day;
    if (
      !Number.isFinite(from) ||
      !Number.isFinite(to) ||
      from >= to ||
      to - from > 90 * day
    ) {
      setInvalid(true);
      return;
    }
    const selected = knownModels.find((row) => modelKey(row) === draft.model);
    setFilters({
      from: new Date(from).toISOString(),
      to: new Date(to).toISOString(),
      ...(draft.source === "all" ? {} : { source: draft.source }),
      member_user_id: draft.member || null,
      project_id: draft.swarm || null,
      model: selected?.model ?? (draft.model || null),
      provider: selected?.provider ?? null,
    });
    setInvalid(false);
  };

  const rows = members.state === "ready" ? members.data.members : [];
  return (
    <FormSection id="usage-audit" title={t.audit} description={t.auditDescription}>
      <div className="bft-billing-fields bft-billing-filters">
        <Dropdown
          className="bft-form-field"
          items={ranges}
          label={t.dateRange}
          size="sm"
          value={draft.range}
          onChange={(range) => set({ range })}
        />
        <Dropdown
          className="bft-form-field"
          items={sources}
          label={t.source}
          size="sm"
          value={draft.source}
          onChange={(source) => set({ source: source as typeof draft.source })}
        />
        <BillingPicker
          label={t.member}
          empty={t.allMembers}
          value={draft.member}
          options={rows.map((row) => ({
            id: row.user_id,
            label: personLabel(row.name, row.email),
            ...(row.name && row.email ? { detail: row.email } : {}),
          }))}
          onChange={(member) => set({ member })}
        />
        <BillingPicker
          label={t.swarm}
          empty={t.allSwarms}
          value={draft.swarm}
          options={swarms.map((swarm) => ({ label: swarm.name, id: swarm.id }))}
          onChange={(swarm) => set({ swarm })}
        />
        <BillingPicker
          label={t.model}
          empty={t.allModels}
          value={draft.model}
          options={knownModels
            .filter((row) => row.model !== null)
            .map((row) => ({
              label: row.model ?? t.unattributed,
              id: modelKey(row),
              ...(row.provider ? { detail: row.provider } : {}),
            }))}
          allowId={/^[a-zA-Z0-9][a-zA-Z0-9._:/-]{0,255}$/}
          typedLabel={t.useModel}
          onChange={(model) => set({ model })}
        />
      </div>
      {draft.range === "custom" ? (
        <div className="bft-billing-fields">
          <InputField
            label={t.from}
            type="date"
            fieldSize="sm"
            value={draft.start}
            onChange={(event) => set({ start: event.target.value })}
            wrapperClassName="bft-form-field"
          />
          <InputField
            label={t.to}
            type="date"
            fieldSize="sm"
            value={draft.end}
            onChange={(event) => set({ end: event.target.value })}
            wrapperClassName="bft-form-field"
          />
        </div>
      ) : null}
      <DialogError message={invalid ? t.datesInvalid : undefined} />
      <div className="bft-billing-row">
        <Button hierarchy="secondary-gray" onPress={apply} size="sm">
          {t.applyFilters}
        </Button>
        {resource.state === "ready" ? (
          <div className="bft-billing-actions">
            <a
              className="bft-btn bft-btn-sm"
              href={billingAuditExportHref(org, exportFilters(resource.data), "csv")}
              download
            >
              {t.csv}
            </a>
            <a
              className="bft-btn bft-btn-sm"
              href={billingAuditExportHref(org, exportFilters(resource.data), "json")}
              download
            >
              {t.json}
            </a>
          </div>
        ) : null}
      </div>
      <BillingResource resource={resource} retry={retry}>
        {(data) => <AuditResults data={data} org={org} key={dataKey(data)} />}
      </BillingResource>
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
  return (
    <>
      <div className="bft-billing-balance">
        <MetricCards
          cards={[
            {
              label: t.charged,
              value: money(total.usd_amount),
              detail: formatInteger(total.charged_credits),
            },
            { label: t.calculated, value: formatInteger(total.calculated_credits) },
            { label: t.grace, value: formatInteger(total.grace_credits) },
            { label: t.entries, value: formatInteger(total.row_count) },
          ]}
        />
      </div>
      {total.row_count > 0 ? (
        <div className="bft-billing-fields">
          <AuditBreakdown
            title={t.byMember}
            rows={by_member.map((row) => ({
              label: personLabel(row.member_name, row.member_email),
              amount: row.usd_amount,
            }))}
          />
          <AuditBreakdown
            title={t.bySwarm}
            rows={by_swarm.map((row) => ({
              label: row.swarm_name ?? t.unattributed,
              amount: row.usd_amount,
            }))}
          />
          <AuditBreakdown
            title={t.byModel}
            rows={by_model.map((row) => ({
              label: row.model ?? t.unattributed,
              amount: row.usd_amount,
            }))}
          />
        </div>
      ) : null}
      {page.items.length ? (
        <BillingTable
          label={t.audit}
          columns={[
            t.eventTime,
            t.source,
            t.member,
            t.swarm,
            t.model,
            t.charged,
            t.status,
          ]}
        >
          {page.items.map((row) => (
            <tr key={row.id}>
              <td>{formatDateTime(Date.parse(row.inserted_at))}</td>
              <td>
                {sources.find((item) => item.id === row.source)?.label ??
                  t.unattributed}
              </td>
              <td>
                {personLabel(row.member_name, row.member_email)}
                {row.member_name && row.member_email ? (
                  <div className="bft-form-section-note">{row.member_email}</div>
                ) : null}
              </td>
              <td>{row.swarm_name ?? t.noValue}</td>
              <td>
                {row.model ?? t.noValue}
                {row.provider ? (
                  <div className="bft-form-section-note">{row.provider}</div>
                ) : null}
              </td>
              <td className="bft-billing-num">{money(row.usd_amount)}</td>
              <td>
                <BillingStatus status={row.status} />
              </td>
            </tr>
          ))}
        </BillingTable>
      ) : (
        <p className="bft-form-section-note">{t.noUsage}</p>
      )}
      <DialogError message={write.error} />
      {positions.length || nextCursor ? (
        <div className="bft-billing-actions">
          <Button
            hierarchy="secondary-gray"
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
            hierarchy="secondary-gray"
            isDisabled={!nextCursor || write.busy}
            onPress={() => {
              if (nextCursor) navigate([...positions, nextCursor]);
            }}
            size="sm"
          >
            {write.busy ? t.loadingMore : t.nextPage}
          </Button>
        </div>
      ) : null}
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
  return (
    <FormSection title={title} level={3}>
      {rows.length ? (
        <ul className="bft-list bft-setting-rows">
          {rows.slice(0, 5).map((row, index) => (
            <li className="bft-setting-row bft-billing-breakdown" key={index}>
              <span>{row.label}</span>
              <span className="bft-billing-num">{money(row.amount)}</span>
            </li>
          ))}
        </ul>
      ) : (
        <p className="bft-form-section-note">{t.noValue}</p>
      )}
    </FormSection>
  );
}
