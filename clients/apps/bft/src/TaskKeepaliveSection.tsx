import { Button } from "@comma/ui/components/Button";
import { ChoiceList } from "@comma/ui/components/choice-list";
import { CloudIcon } from "@comma/ui/components/icons";
import { useEffect, useId, useRef, useState } from "react";
import { BftApiError, type BftTaskKeepalive } from "./api";
import { formatDateTime } from "./format";
import { messages } from "./messages";
import { useApi, useResource } from "./resource";
import { FormDialog, useConfirm, useWrite } from "./settingsForm";

const t = messages.alwaysOn;
const durations = ["1", "7", "30"];
const dayMs = 24 * 60 * 60 * 1000;

export function TaskKeepaliveSection({
  org,
  project,
  refreshKey,
  task,
  taskTitle,
}: {
  org: string;
  project: string;
  refreshKey?: string;
  task: string;
  taskTitle?: string | null;
}) {
  const api = useApi();
  const [resource, retry, refresh] = useResource(
    `keepalive:${org}:${project}:${task}`,
    async (signal) => {
      try {
        return await api.taskKeepalive(org, project, task, signal);
      } catch (error) {
        if (
          error instanceof BftApiError &&
          typeof error.code === "string" &&
          [
            "keepalive_disallowed_in_privacy_swarm",
            "project_not_found",
            "task_not_found",
          ].includes(error.code)
        ) {
          return null;
        }
        throw error;
      }
    }
  );
  const [editing, setEditing] = useState(false);
  const titleId = useId();
  const confirm = useConfirm();
  const lastRefreshKey = useRef(refreshKey);

  useEffect(() => {
    if (lastRefreshKey.current !== refreshKey) {
      lastRefreshKey.current = refreshKey;
      refresh();
    }
  }, [refresh, refreshKey]);

  useEffect(() => {
    function refreshWhenVisible() {
      if (document.visibilityState === "visible") refresh();
    }
    document.addEventListener("visibilitychange", refreshWhenVisible);
    return () => document.removeEventListener("visibilitychange", refreshWhenVisible);
  }, [refresh]);

  if (resource.state === "loading") return null;
  if (resource.state === "ready" && !resource.data?.has_sandbox) return null;

  const status = resource.state === "ready" ? resource.data : null;
  const expiresAt = status?.keepalive_until ? Date.parse(status.keepalive_until) : 0;
  const active = expiresAt > Date.now();
  const noQuota = status?.quota.limit === 0;
  const canEnable = status?.eligible && !noQuota;

  return (
    <section aria-labelledby={titleId} className="bft-td-section">
      <h3 className="bft-td-section-heading" id={titleId}>
        {t.taskTitle}
      </h3>
      {status ? (
        <div className="bft-td-schedule-body">
          {active ? (
            <>
              <div className="bft-td-row">
                <span className="bft-td-pill">
                  <CloudIcon aria-hidden className="bft-td-prop-icon" />
                  <span>{t.expires(formatDateTime(expiresAt))}</span>
                </span>
              </div>
              {status.can_manage ? (
                <div className="bft-td-inline-actions">
                  <button
                    className="bft-td-inline-action"
                    disabled={!canEnable}
                    onClick={() => {
                      setEditing(true);
                      refresh();
                    }}
                    type="button"
                  >
                    {t.renew}
                  </button>
                  <button
                    className="bft-td-inline-action bft-td-inline-action-danger"
                    onClick={() =>
                      confirm.ask({
                        title: t.confirmReleaseTitle(taskTitle ?? undefined),
                        description: t.releaseTask,
                        cancelLabel: t.keepAlwaysOn,
                        confirmLabel: t.confirmRelease,
                        action: () =>
                          api.releaseTaskKeepalive(org, project, task).then(refresh),
                      })
                    }
                    type="button"
                  >
                    {t.release}
                  </button>
                </div>
              ) : null}
            </>
          ) : status.can_manage ? (
            <div className="bft-td-row">
              <button
                className="bft-td-pill bft-td-pill-interactive bft-td-pill-secondary"
                disabled={!canEnable}
                onClick={() => {
                  setEditing(true);
                  refresh();
                }}
                type="button"
              >
                <CloudIcon aria-hidden className="bft-td-prop-icon" />
                <span>{t.enable}</span>
              </button>
            </div>
          ) : (
            <div className="bft-td-row">
              <span className="bft-td-pill bft-td-pill-secondary">
                <CloudIcon aria-hidden className="bft-td-prop-icon" />
                <span>{t.inactive}</span>
              </span>
            </div>
          )}
          {status.can_manage && (noQuota || !status.eligible) ? (
            <p className="bft-td-muted-note">{noQuota ? t.noQuota : t.noSandbox}</p>
          ) : null}
        </div>
      ) : (
        <div className="bft-quiet-row bft-quiet-row-flush">
          <p className="bft-td-muted-note">{t.unavailable}</p>
          <Button hierarchy="secondary-gray" onPress={retry} size="small">
            {messages.states.retry}
          </Button>
        </div>
      )}
      {editing && status?.can_manage && canEnable ? (
        <KeepaliveDialog
          expiresAt={active ? expiresAt : null}
          quota={status.quota}
          onClose={() => setEditing(false)}
          onGrant={(days) => api.setTaskKeepalive(org, project, task, days)}
          onGranted={() => {
            setEditing(false);
            refresh();
          }}
        />
      ) : null}
      {confirm.dialog}
    </section>
  );
}

function KeepaliveDialog({
  expiresAt,
  quota,
  onClose,
  onGrant,
  onGranted,
}: {
  expiresAt: number | null;
  quota: BftTaskKeepalive["quota"];
  onClose: () => void;
  onGrant: (days: number) => Promise<unknown>;
  onGranted: () => void;
}) {
  const [duration, setDuration] = useState("7");
  const [now] = useState(Date.now);
  const write = useWrite();
  const id = useId();
  const days = Number(duration);
  const cost = `$${(days * 24 * 0.1192).toFixed(2)}`;
  const endAt = now + days * dayMs;
  const renewing = expiresAt !== null;
  const action = renewing ? t.confirmRenew : t.confirmEnable;
  const seatsUnavailable = renewing
    ? quota.occupied > quota.limit
    : quota.occupied >= quota.limit;

  return (
    <FormDialog
      description={t.organizationSeats(quota.occupied, quota.limit)}
      onClose={onClose}
      onSubmit={() => write.run(() => onGrant(days), onGranted)}
      submitDisabled={seatsUnavailable}
      submitLabel={action}
      title={action}
      write={write}
    >
      {renewing ? (
        <p className="bft-quiet-inline">{t.currentExpiry(formatDateTime(expiresAt))}</p>
      ) : null}
      {seatsUnavailable ? <p className="bft-quiet-inline">{t.noSeats}</p> : null}
      <span className="bft-task-label" id={id}>
        {t.duration}
      </span>
      <ChoiceList
        disabled={write.busy}
        labelledBy={id}
        name={id}
        onChange={([selected]) => {
          if (selected) setDuration(selected);
        }}
        options={durations.map((value) => ({
          id: value,
          label: t.days(Number(value)),
        }))}
        value={[duration]}
      />
      <p className="bft-quiet-inline">{t.expectedEnd(formatDateTime(endAt))}</p>
      {renewing && endAt < expiresAt ? (
        <p className="bft-quiet-inline">{t.shorterLease}</p>
      ) : null}
      <p className="bft-quiet-inline">{t.cost(cost)}</p>
      <p className="bft-quiet-inline">{t.disk}</p>
    </FormDialog>
  );
}
