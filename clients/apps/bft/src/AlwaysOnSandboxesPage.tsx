import { Button } from "@comma/ui/components/Button";
import { useId } from "react";
import type { BftAlwaysOnSandboxes } from "./api";
import { formatDateTime, formatInteger } from "./format";
import { messages } from "./messages";
import { useApi, useResource } from "./resource";
import { SettingsPage, useConfirm } from "./settingsForm";

const t = messages.alwaysOn;

export function AlwaysOnSandboxesPage({ org }: { org: string }) {
  const api = useApi();
  const [resource, retry] = useResource(`always-on:${org}`, (signal) =>
    api.alwaysOnSandboxes(org, signal)
  );
  const confirm = useConfirm();
  const heading = useId();

  const release = (row: BftAlwaysOnSandboxes["workloads"][number], label: string) =>
    confirm.ask({
      title: t.confirmReleaseTitle(label),
      description: t.releaseWorkload(label, row.workload_id),
      cancelLabel: t.keepAlwaysOn,
      confirmLabel: t.confirmRelease,
      action: () => api.releaseAlwaysOnWorkload(org, row.workload_id).then(retry),
    });

  return (
    <SettingsPage
      description={null}
      onRetry={retry}
      resource={resource}
      title={t.title}
      wide
    >
      {({ limit, occupied, workloads }) => (
        <section aria-labelledby={heading} className="bft-always-on">
          <h2 id={heading}>{t.organizationSeats(occupied, limit)}</h2>
          {workloads.length ? (
            <ul className="bft-always-on-list">
              {workloads.map((row) => {
                const workspace = row.source_kind === "team_workspace";
                const source = workspace ? t.workspace : t.swarm;
                const label =
                  workspace || row.label === "Agent Swarm" ? source : row.label;

                return (
                  <li className="bft-always-on-row" key={row.workload_id}>
                    <div className="bft-always-on-name">
                      <strong>{label}</strong>
                      {label !== source ? <span>{source}</span> : null}
                      <code>{row.workload_id}</code>
                    </div>
                    <dl className="bft-always-on-facts">
                      <div>
                        <dt>{t.state}</dt>
                        <dd>{t[row.state]}</dd>
                      </div>
                      <div>
                        <dt>{t.started}</dt>
                        <dd>{date(row.started_at)}</dd>
                      </div>
                      <div>
                        <dt>{t.expiry}</dt>
                        <dd>{date(row.keepalive_until)}</dd>
                      </div>
                      <div>
                        <dt>{t.tasks}</dt>
                        <dd>{formatInteger(row.task_count)}</dd>
                      </div>
                    </dl>
                    {row.can_release ? (
                      <Button
                        hierarchy="secondary-gray"
                        onPress={() => release(row, label)}
                        size="small"
                      >
                        {t.release}
                      </Button>
                    ) : null}
                  </li>
                );
              })}
            </ul>
          ) : (
            <p className="bft-quiet-inline">{t.noWorkloads}</p>
          )}
          {occupied > workloads.length ? (
            <p className="bft-quiet-inline">{t.partial}</p>
          ) : null}
          {confirm.dialog}
        </section>
      )}
    </SettingsPage>
  );
}

function date(iso: string | null) {
  const parsed = iso === null ? NaN : Date.parse(iso);
  return formatDateTime(Number.isFinite(parsed) ? parsed : null);
}
