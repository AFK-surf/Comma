import { Button } from "@comma/ui/components/Button";
import { Dropdown } from "@comma/ui/components/dropdown";
import { Toggle } from "@comma/ui/components/toggle";
import { useEffect, useRef, useState } from "react";
import type { BftSwarmStillfail } from "./api";
import { CodeBlock, CopyButton, writeErrorMessage } from "./dialogs";
import { showFlash } from "./flash";
import { formatCompact, formatInteger, formatRelative } from "./format";
import { messages } from "./messages";
import { projectHref } from "./navSpec";
import { useApi, useLastReady, type Resource } from "./resource";
import { navigate, useSearch } from "./router";
import { FormSection, SettingsPage, useConfirm } from "./settingsForm";
import { StaleNotice } from "./states";
import { useMonoidConnect } from "./useMonoidConnect";

const t = messages.swarmStillfail;

const money = new Intl.NumberFormat(undefined, {
  style: "currency",
  currency: "USD",
  maximumFractionDigits: 2,
});

// The usage view of every station together (Dropdown ids cannot be empty).
const allStations = "all";

type Station = BftSwarmStillfail["stations"][number];
type StillfailTask = BftSwarmStillfail["tasks"][number];
type UsageRow = BftSwarmStillfail["usage"][number];

const systemCardKinds = new Set([
  "login",
  "secret",
  "vault",
  "signin",
  "device",
  "adb",
  "rig",
]);

const stationName = (station: Station) => station.name ?? "Monoid";

function taskState(task: StillfailTask): {
  label: string;
  tone?: "ok" | "warn" | "error";
} {
  if (task.attention === "need") {
    if (task.card_kind && systemCardKinds.has(task.card_kind)) {
      return { label: t.stateAuth, tone: "warn" };
    }
    return { label: t.stateWaitingReply, tone: "warn" };
  }
  if (task.attention === null && task.status === "needs_review") {
    return { label: t.stateWaitingReply, tone: "warn" };
  }
  if (task.attention === "failed") return { label: t.stateFailed, tone: "error" };
  if (task.attention === "done") return { label: t.stateDone, tone: "ok" };
  return { label: t.stateRunning };
}

/**
 * An Agent Swarm's Monoid: one card for the two things an admin does here,
 * connecting the swarm's one Monoid workspace and choosing whether it is the
 * swarm's Router, then its tasks and usage once it has connected. A swarm
 * that connected several stations before sees them listed until an admin
 * disconnects all but one.
 */
export function SwarmStillfailPage({
  org,
  project,
  first,
  onRetry,
}: {
  org: string;
  project: string;
  first: Resource<BftSwarmStillfail>;
  onRetry: () => void;
}) {
  const api = useApi();
  const search = useSearch();
  const fromOnboarding = new URLSearchParams(search).get("from") === "onboarding";
  const { resource, stale } = useLastReady(first);
  const confirm = useConfirm();
  const [busy, setBusy] = useState(false);
  // The line made last, shown until the page is left: it is not given again.
  const [line, setLine] = useState<string | null>(null);
  const path = projectHref(org, project, "/stillfail");
  const readyPage = resource.state === "ready" ? resource.data : null;
  const monoidConnect = useMonoidConnect({
    org,
    projectId: project,
    teamName: readyPage?.project.name ?? org,
    stillfailData: readyPage,
    canAct: readyPage?.project.role === "admin",
    onRefresh: onRetry,
  });

  const run = (write: () => Promise<unknown>) => {
    setBusy(true);
    write().then(
      () => {
        setBusy(false);
        onRetry();
      },
      (error: unknown) => {
        setBusy(false);
        showFlash({ kind: "error", text: writeErrorMessage(error) ?? "" }, path);
        onRetry();
      }
    );
  };

  const makeLine = () => {
    run(() =>
      api.stillfailLine(org, project).then((made) => {
        setLine(made.line);
        monoidConnect.markCommandFlowStarted(made.device_id);
      })
    );
  };

  // A station that never connected goes without asking: nothing of it is lost.
  const cancel = (station: Station) =>
    run(() =>
      api
        .removeStillfailStation(org, project, station.id, { pendingOnly: true })
        .then(() => setLine(null))
    );

  const remakeLine = (station: Station) =>
    run(() =>
      api
        .removeStillfailStation(org, project, station.id, { pendingOnly: true })
        .then(() => api.stillfailLine(org, project))
        .then((made) => {
          setLine(made.line);
          monoidConnect.markCommandFlowStarted(made.device_id);
        })
    );

  const removeAll = () =>
    run(() => api.removeStillfail(org, project).then(() => setLine(null)));

  const disconnect = (station: Station, router: boolean) =>
    confirm.ask({
      title: t.disconnectTitle(stationName(station)),
      description: router
        ? `${t.disconnectBody(stationName(station))} ${t.disconnectRouter}`
        : t.disconnectBody(stationName(station)),
      cancelLabel: t.keepConnected,
      confirmLabel: t.disconnectConfirm,
      action: () =>
        api.removeStillfailStation(org, project, station.id).then(() => {
          setLine(null);
          onRetry();
        }),
    });

  const setRouter = (station: Station, on: boolean) =>
    confirm.ask({
      title: on ? t.routerOnTitle : t.routerOffTitle,
      description: on ? t.routerOnBody(stationName(station)) : t.routerOffBody,
      cancelLabel: t.keepRouter,
      confirmLabel: on ? t.routerOnConfirm : t.routerOffConfirm,
      action: () =>
        api
          .setStillfailTakeover(
            org,
            project,
            on ? { enabled: true, device_id: station.id } : { enabled: false }
          )
          .then(onRetry),
    });

  return (
    <SettingsPage
      description={null}
      onRetry={onRetry}
      resource={resource}
      title={t.title}
      wide
    >
      {(page) => {
        const manage = page.project.role === "admin";
        const [only] = page.stations;
        const connected = page.stations.some(
          (station) => station.connected_at !== null
        );
        const singleState =
          page.stations.length === 1 ? cardState(only ?? null, page.takeover) : null;
        const onboardingHref = `/onboarding/team?org=${encodeURIComponent(org)}`;
        return (
          <div className="bft-stillfail-page">
            {stale ? <StaleNotice onRetry={onRetry} /> : null}
            {page.stations.length > 1 ? (
              <LegacyStations
                busy={busy}
                manage={manage}
                onDisconnect={(station) => disconnect(station, false)}
                onRemoveAll={removeAll}
                stations={page.stations}
              />
            ) : (
              <MonoidCard
                busy={busy}
                line={line}
                manage={manage}
                onCancel={cancel}
                onConnect={makeLine}
                onDisconnect={disconnect}
                onRefresh={onRetry}
                onRemakeLine={remakeLine}
                onRetryTakeover={(deviceId) =>
                  void monoidConnect.turnOnTakeover(deviceId)
                }
                onRouter={setRouter}
                station={only ?? null}
                takeover={page.takeover}
                takeoverError={monoidConnect.takeoverError}
                takingOver={monoidConnect.takingOver}
              />
            )}
            {fromOnboarding ? (
              <div className="bft-inline-actions">
                <Button
                  hierarchy={singleState === "router" ? "primary" : "tertiary-gray"}
                  onPress={() => navigate(onboardingHref)}
                  size="medium"
                >
                  {t.backToOnboarding}
                </Button>
              </div>
            ) : null}
            {!fromOnboarding && connected ? (
              <>
                <Tasks org={org} page={page} project={project} />
                <Usage org={org} page={page} project={project} />
              </>
            ) : null}
            {confirm.dialog}
          </div>
        );
      }}
    </SettingsPage>
  );
}

// While the card waits for a new station to connect, it reads the page again
// this often, for at most `waitPolls` reads, only while the tab is visible:
// one admin's tab, at most 120 bounded reads of the swarm's one Group.
const waitPollMs = 5_000;
const waitPolls = 120;

function useWaitPoll(waiting: boolean, refresh: () => void) {
  const latest = useRef(refresh);
  latest.current = refresh;
  useEffect(() => {
    if (!waiting) return undefined;
    let left = waitPolls;
    const timer = window.setInterval(() => {
      if (document.hidden) return;
      left -= 1;
      if (left <= 0) window.clearInterval(timer);
      latest.current();
    }, waitPollMs);
    return () => window.clearInterval(timer);
  }, [waiting]);
}

export type CardState = "none" | "waiting" | "offline" | "update" | "online" | "router";

export function cardState(
  station: Station | null,
  takeover: BftSwarmStillfail["takeover"]
): CardState {
  if (!station) return "none";
  if (station.connected_at === null && !station.connected) return "waiting";
  if (takeover?.enabled && takeover.device_id === station.id)
    return station.connected ? (takeover.ready ? "router" : "update") : "offline";
  if (!station.connected) return "offline";
  return takeover?.station_ready === false ? "update" : "online";
}

const badges: Record<
  Exclude<CardState, "none" | "waiting">,
  { label: string; tone?: "ok" | "warn" }
> = {
  online: { label: t.badgeOnline, tone: "ok" },
  offline: { label: t.badgeOffline },
  update: { label: t.badgeUpdate, tone: "warn" },
  router: { label: t.badgeRouter, tone: "ok" },
};

/**
 * The swarm's Monoid in one card: a button to connect it; the line to paste
 * while it has not connected; then its name and state with Disconnect, and
 * below a divider the switch that makes it the swarm's Router.
 */
function MonoidCard({
  station,
  takeover,
  manage,
  busy,
  line,
  takingOver,
  takeoverError,
  onConnect,
  onCancel,
  onRemakeLine,
  onDisconnect,
  onRouter,
  onRetryTakeover,
  onRefresh,
}: {
  station: Station | null;
  takeover: BftSwarmStillfail["takeover"];
  manage: boolean;
  busy: boolean;
  line: string | null;
  takingOver: boolean;
  takeoverError: string | null;
  onConnect: () => void;
  onCancel: (station: Station) => void;
  onRemakeLine: (station: Station) => void;
  onDisconnect: (station: Station, router: boolean) => void;
  onRouter: (station: Station, on: boolean) => void;
  onRetryTakeover: (deviceId: string) => void;
  onRefresh: () => void;
}) {
  const state = cardState(station, takeover);
  useWaitPoll(state === "waiting" && manage, onRefresh);

  if (state === "none" && line === null) {
    return (
      <section aria-label={t.title} className="bft-monoid-card">
        <p className="bft-monoid-intro">{manage ? t.intro : t.introMember}</p>
        {manage ? (
          <div>
            <Button
              hierarchy="primary"
              isDisabled={busy}
              onPress={onConnect}
              size="medium"
            >
              {t.connect}
            </Button>
          </div>
        ) : null}
      </section>
    );
  }

  // A line just made shows at once, before the page lists its station.
  if (state === "none" || state === "waiting" || !station) {
    return (
      <section aria-label={t.title} className="bft-monoid-card">
        {manage && line !== null ? (
          <>
            <p className="bft-monoid-intro">{t.lineHint}</p>
            <div className="bft-monoid-line">
              <CodeBlock label={t.line} text={line} />
              <CopyButton label={t.line} text={line} />
            </div>
          </>
        ) : manage ? (
          <p className="bft-monoid-intro">{t.lineLost}</p>
        ) : null}
        <div className="bft-monoid-row">
          <output className="bft-status" data-tone="warn">
            {t.waiting}
          </output>
          {manage && station ? (
            <div className="bft-inline-actions">
              {line === null ? (
                <Button
                  hierarchy="secondary-gray"
                  isDisabled={busy}
                  onPress={() => onRemakeLine(station)}
                  size="small"
                >
                  {t.newLine}
                </Button>
              ) : null}
              <Button
                hierarchy="tertiary-gray"
                isDisabled={busy}
                onPress={() => onCancel(station)}
                size="small"
              >
                {t.cancel}
              </Button>
            </div>
          ) : null}
        </div>
      </section>
    );
  }

  const router = takeover?.enabled === true && takeover.device_id === station.id;
  const badge = badges[state];
  const blocked = !router && (state === "offline" || state === "update");
  const hint = router
    ? state === "offline"
      ? t.routerOffline
      : state === "update"
        ? t.routerUpdate
        : t.routerHint
    : state === "offline"
      ? t.routerNeedsOnline
      : state === "update"
        ? t.routerUpdate
        : t.routerHint;

  return (
    <section aria-label={t.title} className="bft-monoid-card">
      <div className="bft-monoid-row">
        <div className="bft-monoid-identity">
          <strong>{stationName(station)}</strong>
          <span className="bft-status" data-tone={badge.tone}>
            {badge.label}
          </span>
        </div>
        {manage ? (
          <Button
            hierarchy="secondary-gray"
            isDisabled={busy}
            onPress={() => onDisconnect(station, router)}
            size="small"
          >
            {t.disconnect}
          </Button>
        ) : null}
      </div>
      <div className="bft-monoid-setting">
        <div className="bft-monoid-setting-text">
          <span className="bft-monoid-setting-label">{t.routerLabel}</span>
          <span className="bft-monoid-setting-hint">{hint}</span>
        </div>
        <Toggle
          aria-label={t.routerLabel}
          checked={router}
          disabled={!manage || busy || blocked || takingOver}
          onChange={() => onRouter(station, !router)}
          size="sm"
        />
      </div>
      {manage && !router && takeoverError ? (
        <div className="bft-monoid-row">
          <span className="bft-status" data-tone="error">
            {takeoverError}
          </span>
          <Button
            hierarchy="secondary-gray"
            isDisabled={busy || takingOver}
            onPress={() => onRetryTakeover(station.id)}
            size="small"
          >
            {t.retry}
          </Button>
        </div>
      ) : null}
    </section>
  );
}

/**
 * The stations of a swarm that connected several before it took one Monoid
 * workspace: each to disconnect, or all at once, until one is left.
 */
function LegacyStations({
  stations,
  manage,
  busy,
  onDisconnect,
  onRemoveAll,
}: {
  stations: Station[];
  manage: boolean;
  busy: boolean;
  onDisconnect: (station: Station) => void;
  onRemoveAll: () => void;
}) {
  return (
    <FormSection title={t.stations}>
      <p className="bft-quiet bft-quiet-inline">{t.severalStations(stations.length)}</p>
      <table className="bft-table">
        <thead>
          <tr>
            <th scope="col">{t.name}</th>
            <th scope="col">{t.state}</th>
            <th scope="col">{t.since}</th>
            {manage ? (
              <th className="bft-col-actions bft-stillfail-col-actions" scope="col">
                <span className="bft-sr-only">{t.actions}</span>
              </th>
            ) : null}
          </tr>
        </thead>
        <tbody>
          {stations.map((station) => (
            <tr key={station.id}>
              <td>{stationName(station)}</td>
              <td>{station.connected ? t.badgeOnline : t.badgeOffline}</td>
              <td>
                {station.connected_at
                  ? formatRelative(new Date(station.connected_at).toISOString())
                  : t.never}
              </td>
              {manage ? (
                <td className="bft-col-actions bft-stillfail-col-actions">
                  <Button
                    aria-label={t.disconnectFor(stationName(station))}
                    hierarchy="tertiary-gray"
                    isDisabled={busy}
                    onPress={() => onDisconnect(station)}
                    size="small"
                  >
                    {t.disconnect}
                  </Button>
                </td>
              ) : null}
            </tr>
          ))}
        </tbody>
      </table>
      {manage ? (
        <div className="bft-inline-actions">
          <button
            className="bft-btn"
            disabled={busy}
            onClick={onRemoveAll}
            type="button"
          >
            {t.remove}
          </button>
        </div>
      ) : null}
    </FormSection>
  );
}

/**
 * Monoid tasks needing attention or active in the last 24 hours: every
 * station's together, or, with two or more stations, one station's as the
 * viewer picks it (queried from the server by `device_id`, like `Usage`).
 */
function Tasks({
  org,
  project,
  page,
}: {
  org: string;
  project: string;
  page: BftSwarmStillfail;
}) {
  const api = useApi();
  const [station, setStation] = useState(allStations);
  const [picked, setPicked] = useState<{
    page: BftSwarmStillfail;
    station: string;
    tasks?: StillfailTask[];
    error?: string;
  } | null>(null);
  const stations = page.stations;
  const shown =
    stations.length > 1 && stations.some((s) => s.id === station)
      ? station
      : allStations;

  useEffect(() => {
    if (shown === allStations) return;
    const controller = new AbortController();
    api.swarmStillfail(org, project, controller.signal, shown).then(
      (answer) => setPicked({ page, station: shown, tasks: answer.tasks }),
      (error: unknown) => {
        if (!controller.signal.aborted)
          setPicked({ page, station: shown, error: writeErrorMessage(error) ?? "" });
      }
    );
    return () => controller.abort();
  }, [api, org, project, page, shown]);

  const current = picked?.page === page && picked.station === shown ? picked : null;
  const fresh = shown === allStations ? page.tasks : current?.tasks;
  // While another station's tasks load, the rows shown last stay, marked busy.
  const last = useRef(page.tasks);
  if (fresh) last.current = fresh;
  const tasks = fresh ?? last.current;
  const busy = fresh === undefined && !current?.error;

  return (
    <FormSection
      action={
        stations.length > 1 ? (
          <Dropdown
            ariaLabel={t.tasksOf}
            items={[
              { id: allStations, label: t.allWorkspaces },
              ...stations.map((s) => ({ id: s.id, label: stationName(s) })),
            ]}
            onChange={setStation}
            size="xs"
            value={shown}
            width="content"
          />
        ) : null
      }
      title={t.tasks}
    >
      {current?.error ? (
        <p className="bft-quiet bft-quiet-inline" role="alert">
          {current.error}
        </p>
      ) : tasks.length === 0 ? (
        <p aria-busy={busy || undefined} className="bft-quiet bft-quiet-inline">
          {t.noTasks}
        </p>
      ) : (
        <table aria-busy={busy || undefined} className="bft-table">
          <thead>
            <tr>
              <th scope="col">{t.task}</th>
              <th className="bft-stillfail-col-state" scope="col">
                {t.taskState}
              </th>
              <th className="bft-stillfail-col-waiting" scope="col">
                {t.waitingOn}
              </th>
              <th className="bft-stillfail-col-updated" scope="col">
                {t.updated}
              </th>
            </tr>
          </thead>
          <tbody>
            {tasks.map((task) => {
              const state = taskState(task);
              const waiting =
                task.waits_for.length > 0
                  ? task.waits_for.join(", ")
                  : (task.created_by ?? "—");
              return (
                <tr key={task.id}>
                  <td>
                    <a
                      className="bft-link"
                      href={task.url}
                      rel="noopener noreferrer"
                      target="_blank"
                      title={task.title}
                    >
                      {task.title}
                    </a>
                    {task.note ? (
                      <div
                        className="bft-stillfail-task-note bft-truncate"
                        title={task.note}
                      >
                        {task.note}
                      </div>
                    ) : null}
                  </td>
                  <td className="bft-stillfail-col-state">
                    <span className="bft-status" data-tone={state.tone}>
                      {state.label}
                    </span>
                  </td>
                  <td className="bft-stillfail-col-waiting">
                    <div className="bft-truncate" title={waiting}>
                      {waiting}
                    </div>
                  </td>
                  <td className="bft-stillfail-col-updated">
                    {task.last_activity_at !== null
                      ? formatRelative(new Date(task.last_activity_at).toISOString())
                      : "—"}
                  </td>
                </tr>
              );
            })}
          </tbody>
        </table>
      )}
    </FormSection>
  );
}

/**
 * What still.fail's agents spent by person: every station's together, or, with
 * two or more stations, one station's as the viewer picks it (the page asked
 * again with that station).
 */
function Usage({
  org,
  project,
  page,
}: {
  org: string;
  project: string;
  page: BftSwarmStillfail;
}) {
  const api = useApi();
  const [station, setStation] = useState(allStations);
  // One station's usage as last read, for the page it was read with: a page
  // read again (after a disconnect) reads it again.
  const [picked, setPicked] = useState<{
    page: BftSwarmStillfail;
    station: string;
    usage?: UsageRow[];
    error?: string;
  } | null>(null);
  const stations = page.stations;
  // The picker shows with two stations or more; with fewer it is every station's.
  const shown =
    stations.length > 1 && stations.some((s) => s.id === station)
      ? station
      : allStations;

  useEffect(() => {
    if (shown === allStations) return;
    const controller = new AbortController();
    api.swarmStillfail(org, project, controller.signal, shown).then(
      (answer) => setPicked({ page, station: shown, usage: answer.usage }),
      (error: unknown) => {
        if (!controller.signal.aborted)
          setPicked({ page, station: shown, error: writeErrorMessage(error) ?? "" });
      }
    );
    return () => controller.abort();
  }, [api, org, project, page, shown]);

  const current = picked?.page === page && picked.station === shown ? picked : null;
  const fresh = shown === allStations ? page.usage : current?.usage;
  // While another station's usage loads, the rows shown last stay, marked busy.
  const last = useRef(page.usage);
  if (fresh) last.current = fresh;
  const usage = fresh ?? last.current;
  const busy = fresh === undefined && !current?.error;
  // A model with no list price has no cost: the estimate leaves its calls out, and says so.
  const unpriced = usage.some((row) => row.cost === null);
  const listed = usage.length > 0 && !current?.error;

  return (
    <FormSection
      action={
        stations.length > 1 ? (
          <Dropdown
            ariaLabel={t.usageOf}
            items={[
              { id: allStations, label: t.allWorkspaces },
              ...stations.map((s) => ({ id: s.id, label: stationName(s) })),
            ]}
            onChange={setStation}
            size="xs"
            value={shown}
            width="content"
          />
        ) : null
      }
      title={t.usage(page.days)}
      description={listed ? t.costNote : undefined}
    >
      {current?.error ? (
        <p className="bft-quiet bft-quiet-inline" role="alert">
          {current.error}
        </p>
      ) : usage.length === 0 ? (
        <p aria-busy={busy || undefined} className="bft-quiet bft-quiet-inline">
          {t.noUsage}
        </p>
      ) : (
        <table aria-busy={busy || undefined} className="bft-table">
          <thead>
            <tr>
              <th scope="col">{t.person}</th>
              <th scope="col">{t.calls}</th>
              <th scope="col">{t.tokens}</th>
              <th scope="col">{t.cost}</th>
            </tr>
          </thead>
          <tbody>
            {usage.map((row) => (
              <tr key={row.key ?? ""}>
                <td>{row.key ?? t.unknownPerson}</td>
                <td>{formatInteger(row.calls)}</td>
                <td
                  title={formatInteger(
                    row.input + row.cache_read + row.cache_write + row.output
                  )}
                >
                  {formatCompact(
                    row.input + row.cache_read + row.cache_write + row.output
                  )}
                </td>
                <td>{row.cost === null ? t.unpriced : money.format(row.cost)}</td>
              </tr>
            ))}
          </tbody>
        </table>
      )}
      {listed && unpriced ? (
        <p className="bft-form-section-note">{t.unpricedNote}</p>
      ) : null}
    </FormSection>
  );
}
