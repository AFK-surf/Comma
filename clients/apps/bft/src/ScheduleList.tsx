import { Button } from "@comma/ui/components/Button";
import { ButtonGroup } from "@comma/ui/components/Button/ButtonGroup";
import { Dropdown } from "@comma/ui/components/dropdown";
import {
  CalendarRepeatIcon,
  ChevronRightSmallIcon,
  MoreHorizontalIcon,
  SearchIcon,
  XIcon,
} from "@comma/ui/components/icons";
import { InputField } from "@comma/ui/components/input";
import {
  Menu,
  MenuItem,
  MenuPopover,
  MenuSeparator,
  MenuTrigger,
} from "@comma/ui/components/menu";
import { Fragment, useEffect, useMemo, useState } from "react";
import {
  agentScheduleFormSchema,
  BftApiError,
  scheduleSources,
  taskScheduleIntervalUnits,
  type BftMissingPresetLoop,
  type BftSwarmSchedule,
} from "./api";
import { formatRelative, formatZonedDateTime } from "./format";
import { messages } from "./messages";
import { useApi } from "./resource";
import { spaLinkClick } from "./router";
import {
  allSchedules,
  chatPlaceLabel,
  choiceFromForm,
  choiceProblem,
  creatorShortName,
  filterSchedules,
  formFromChoice,
  groupSchedules,
  hasActiveScheduleFilters,
  noScheduleFilters,
  personLabel,
  scheduleCreators,
  scheduleKinds,
  summarizeSchedules,
  timePresets,
  timeZoneChoices,
  type ScheduleFilters,
  type TimeChoice,
} from "./scheduleModel";
import { FormDialog, TextField, useConfirm, useWrite } from "./settingsForm";

const t = messages.swarmTasks;
const emptyMissingPresets: BftMissingPresetLoop[] = [];

/** One listed schedule, with its Agent Swarm and whether the viewer manages it. */
export type ScheduleRow = BftSwarmSchedule & {
  project: string;
  swarm_name: string | null;
  can_manage: boolean;
};

// A schedule or Loop already gone: the list read again shows it as it is now.
const settle = (error: unknown) => {
  if (
    error instanceof BftApiError &&
    (error.code === "schedule_not_found" || error.code === "loop_not_found")
  )
    return;
  throw error;
};

// A preset already restored elsewhere: hide the entry and refresh the list.
const settlePresetRestore = (error: unknown) => {
  if (error instanceof BftApiError && error.code === "preset_already_exists") return;
  throw error;
};

const unnamed = (kind: "chat" | "comma") =>
  kind === "comma" ? t.unnamedCommaUser : t.unnamedChatUser;

const rowKey = (schedule: ScheduleRow) =>
  `${schedule.project}:${schedule.type}:${schedule.id}`;

/** The colour of a row's state badge: running, paused, stopped by errors, or done. */
function stateTone(schedule: ScheduleRow): "ok" | "warn" | "error" | "info" | "muted" {
  switch (schedule.status) {
    case "active":
      return schedule.last_outcome === "failed" ? "error" : "ok";
    case "paused":
      return "warn";
    case "failed":
      return "error";
    case "pending":
      return "info";
    default:
      return "muted";
  }
}

/** The first letter of a name for its avatar (a CJK name's first character). */
function initial(name: string) {
  const [first = "?"] = [...name.trim()];
  return first.toUpperCase();
}

/**
 * Who made a row: a named person with their initial, else "a chat user" (a
 * person whose name is not known) or "not recorded" (nobody), both muted.
 */
function CreatorCell({
  creator,
  sub,
  title,
}: {
  creator: ScheduleRow["creator"];
  sub: string | null;
  title?: string;
}) {
  const name = creator?.name ?? creator?.email ?? null;
  const label = name ?? (creator ? unnamed(creator.kind) : t.creatorNotRecorded);
  return (
    <div className="bft-sched-owner" title={title}>
      <span aria-hidden="true" className="bft-sched-owner-avatar">
        {name ? initial(name) : "?"}
      </span>
      <span className="bft-sched-owner-text">
        <span
          className="bft-sched-owner-name bft-truncate"
          data-system={name ? undefined : "true"}
        >
          {label}
        </span>
        {sub ? <span className="bft-sched-sub bft-truncate">{sub}</span> : null}
      </span>
    </div>
  );
}

/**
 * Schedules and Loops in one quiet, hierarchy-first table:
 * - Status tabs carry live counts directly (no redundant KPI card wall).
 * - Column 1 leads with full unbroken prompt + cadence (no inline badge noise).
 * - Column 2 unifies status dot, next-run countdown, and failure signal.
 * - Columns 3 & 4 recede into quiet target and creator context.
 */
export function ScheduleList({
  org,
  rows,
  missingPresets = emptyMissingPresets,
  showSwarm = false,
  onChanged,
  footer,
}: {
  org: string;
  rows: ScheduleRow[];
  missingPresets?: BftMissingPresetLoop[];
  showSwarm?: boolean;
  onChanged: () => void;
  footer?: React.ReactNode;
}) {
  const api = useApi();
  const [filters, setFilters] = useState<ScheduleFilters>(noScheduleFilters);
  const [swarm, setSwarm] = useState<string>(allSchedules);
  const [expanded, setExpanded] = useState<string>();
  const confirm = useConfirm();
  const [editing, setEditing] = useState<ScheduleRow>();
  const [settledPresets, setSettledPresets] = useState<string[]>([]);
  const write = useWrite();

  useEffect(() => {
    setSettledPresets((current) => (current.length === 0 ? current : []));
  }, [missingPresets]);

  const summary = useMemo(() => summarizeSchedules(rows), [rows]);
  const creators = useMemo(() => scheduleCreators(rows, unnamed), [rows]);
  const swarms = useMemo(
    () => [...new Map(rows.map((row) => [row.project, row.swarm_name ?? row.project]))],
    [rows]
  );

  const manage = rows.some((row) => row.can_manage);
  const shown = useMemo(
    () =>
      filterSchedules(rows, filters).filter(
        (row) => swarm === allSchedules || row.project === swarm
      ),
    [rows, filters, swarm]
  );

  const filter = (key: keyof ScheduleFilters) => (value: string) =>
    setFilters((current) => ({ ...current, [key]: value }));

  const resetAll = () => {
    setFilters(noScheduleFilters);
    setSwarm(allSchedules);
  };

  const isFiltered = hasActiveScheduleFilters(filters, swarm);
  const groups = useMemo(() => groupSchedules(shown), [shown]);
  const visibleMissingPresets = useMemo(
    () =>
      missingPresets.filter(
        (preset) =>
          (swarm === allSchedules || preset.project === swarm) &&
          !settledPresets.includes(`${preset.project}:${preset.key}`)
      ),
    [missingPresets, swarm, settledPresets]
  );
  const colCount = manage ? 5 : 4;

  // Status tabs embed live counts directly, ordered by operational urgency:
  // All -> Active -> Needs attention (if any) -> Paused.
  const statusItems = useMemo(
    () => [
      { id: allSchedules, label: t.statusAllCount(summary.total) },
      { id: "active", label: t.statusActiveCount(summary.active) },
      ...(summary.attention > 0
        ? [{ id: "attention", label: t.statusAttentionTab(summary.attention) }]
        : []),
      { id: "paused", label: t.statusPausedCount(summary.paused) },
    ],
    [summary.total, summary.active, summary.attention, summary.paused]
  );

  return (
    <>
      <div className="bft-sched-surface">
        <div className="bft-sched-toolbar">
          <div className="bft-sched-toolbar-primary">
            <ButtonGroup
              aria-label={t.filterStatus}
              items={statusItems}
              onChange={filter("status")}
              size="medium"
              value={
                filters.status === "attention" && summary.attention === 0
                  ? allSchedules
                  : filters.status
              }
              variant="segmented"
            />
            <label className="bft-filter bft-sched-search">
              <SearchIcon className="bft-filter-icon" />
              <input
                aria-label={t.searchSchedules}
                onChange={(event) => filter("query")(event.target.value)}
                placeholder={t.searchSchedules}
                type="text"
                value={filters.query ?? ""}
              />
              {filters.query ? (
                <button
                  aria-label={t.clearSearch}
                  className="bft-sched-search-clear"
                  onClick={() => filter("query")("")}
                  type="button"
                >
                  <XIcon />
                </button>
              ) : null}
            </label>
          </div>
          <div className="bft-sched-toolbar-secondary">
            <div className="bft-sched-dropdowns">
              {showSwarm && swarms.length > 1 ? (
                <Dropdown
                  ariaLabel={t.filterSwarm}
                  items={[
                    { id: allSchedules, label: t.allSwarms },
                    ...swarms.map(([id, label]) => ({ id, label })),
                  ]}
                  onChange={setSwarm}
                  size="xs"
                  value={swarm}
                  width="content"
                />
              ) : null}
              {creators.length > 0 ? (
                <Dropdown
                  ariaLabel={t.filterCreator}
                  items={[{ id: allSchedules, label: t.allCreators }, ...creators]}
                  onChange={filter("creator")}
                  size="xs"
                  value={filters.creator}
                  width="content"
                />
              ) : null}
              <Dropdown
                ariaLabel={t.filterKind}
                items={[
                  { id: allSchedules, label: t.allKinds },
                  ...scheduleKinds.map((id) => ({
                    id,
                    label: t.scheduleKinds[id] ?? id,
                  })),
                ]}
                onChange={filter("kind")}
                size="xs"
                value={filters.kind}
                width="content"
              />
              <Dropdown
                ariaLabel={t.filterSource}
                items={[
                  { id: allSchedules, label: t.allSources },
                  ...scheduleSources.map((id) => ({ id, label: t.sources[id] ?? id })),
                ]}
                onChange={filter("source")}
                size="xs"
                value={filters.source}
                width="content"
              />
            </div>
            {isFiltered ? (
              <div className="bft-sched-toolbar-meta">
                <span className="bft-sched-count">
                  {t.showingCount(shown.length, rows.length)}
                </span>
                <button className="bft-sched-reset" onClick={resetAll} type="button">
                  {t.resetFilters}
                </button>
              </div>
            ) : null}
          </div>
        </div>

        {write.error ? (
          <p className="bft-notice bft-sched-inline-notice">{write.error}</p>
        ) : null}

        {rows.length === 0 ? (
          <p className="bft-quiet bft-sched-empty">{t.schedulesEmpty}</p>
        ) : shown.length === 0 ? (
          <div className="bft-sched-empty-state">
            <p className="bft-quiet">{t.noScheduleMatches}</p>
            {isFiltered ? (
              <Button hierarchy="secondary-gray" onPress={resetAll} size="small">
                {t.resetFilters}
              </Button>
            ) : null}
          </div>
        ) : (
          <table className="bft-table bft-sched-table">
            <thead>
              <tr>
                <th className="bft-sched-col-main" scope="col">
                  {t.columnSchedule}
                </th>
                <th className="bft-sched-col-status" scope="col">
                  {t.columnStatusNext}
                </th>
                <th className="bft-sched-col-target" scope="col">
                  {t.columnTarget}
                </th>
                <th className="bft-sched-col-owner" scope="col">
                  {t.columnCreator}
                </th>
                {manage ? (
                  <th className="bft-sched-col-menu" scope="col">
                    <span className="bft-sr-only">{t.delete}</span>
                  </th>
                ) : null}
              </tr>
            </thead>
            {groups.map((group) => (
              <tbody className="bft-sched-group" data-group={group.id} key={group.id}>
                {groups.length > 1 ? (
                  <tr className="bft-sched-group-row">
                    <th colSpan={colCount} scope="colgroup">
                      <span className="bft-sched-group-label">
                        <span
                          aria-hidden="true"
                          className="bft-sched-dot"
                          data-tone={
                            group.id === "recurring" || group.id === "once"
                              ? "ok"
                              : group.id === "stopped"
                                ? "warn"
                                : "muted"
                          }
                        />
                        {t.groups[group.id]}
                        <span className="bft-sched-group-count">
                          {group.rows.length}
                        </span>
                      </span>
                    </th>
                  </tr>
                ) : null}
                {group.rows.map((schedule) => {
                  const key = rowKey(schedule);
                  const isExpanded = expanded === key;
                  return (
                    <ScheduleRowView
                      colCount={colCount}
                      expanded={isExpanded}
                      key={key}
                      manage={manage}
                      onDelete={() => {
                        const rowTitle =
                          schedule.target === "task"
                            ? (schedule.task_title ?? undefined)
                            : (schedule.prompt ?? undefined);
                        return schedule.type === "loop"
                          ? confirm.ask({
                              title: t.endTitle(rowTitle),
                              description:
                                schedule.target === "task" ? t.endTaskBody : t.endBody,
                              cancelLabel: t.keepLoop,
                              confirmLabel: t.endConfirm,
                              action: () =>
                                api
                                  .manageLoop(org, schedule.project, schedule.id, "end")
                                  .then(() => undefined, settle)
                                  .then(onChanged),
                            })
                          : confirm.ask({
                              title: t.deleteTitle(rowTitle),
                              description: t.deleteBody,
                              cancelLabel: t.keepSchedule,
                              confirmLabel: t.deleteConfirm,
                              action: () =>
                                api
                                  .deleteSchedule(org, schedule.project, schedule.id)
                                  .then(() => undefined, settle)
                                  .then(onChanged),
                            });
                      }}
                      onEdit={() => setEditing(schedule)}
                      onPause={(paused) =>
                        write.run(
                          () =>
                            schedule.type === "loop"
                              ? api
                                  .manageLoop(
                                    org,
                                    schedule.project,
                                    schedule.id,
                                    paused ? "pause" : "resume"
                                  )
                                  .then(() => undefined, settle)
                              : api
                                  .setSchedulePaused(
                                    org,
                                    schedule.project,
                                    schedule.id,
                                    paused
                                  )
                                  .then(() => undefined, settle),
                          onChanged
                        )
                      }
                      onToggle={() =>
                        setExpanded((current) => (current === key ? undefined : key))
                      }
                      schedule={schedule}
                      showSwarm={showSwarm}
                      writing={write.busy}
                    />
                  );
                })}
              </tbody>
            ))}
          </table>
        )}

        {visibleMissingPresets.length > 0 ? (
          <div className="bft-sched-missing-presets">
            {visibleMissingPresets.map((preset) => (
              <div
                className="bft-sched-missing-preset-row"
                key={`${preset.project}:${preset.key}`}
              >
                <div className="bft-sched-missing-preset-meta">
                  <span
                    aria-hidden="true"
                    className="bft-sched-dot"
                    data-tone="muted"
                  />
                  <span className="bft-sched-missing-preset-name">{preset.name}</span>
                  {preset.recurrence ? (
                    <span className="bft-sched-sub">· {preset.recurrence}</span>
                  ) : null}
                  {showSwarm && preset.swarm_name ? (
                    <span className="bft-sched-sub">· {preset.swarm_name}</span>
                  ) : null}
                  <span className="bft-sched-sub">· {t.presetOff}</span>
                </div>
                <Button
                  hierarchy="secondary-gray"
                  isDisabled={write.busy}
                  onPress={() => {
                    const presetId = `${preset.project}:${preset.key}`;
                    return write.run(
                      () =>
                        api
                          .restorePresetLoop(org, preset.project, preset.key)
                          .then(() => undefined, settlePresetRestore),
                      () => {
                        setSettledPresets((current) =>
                          current.includes(presetId) ? current : [...current, presetId]
                        );
                        onChanged();
                      }
                    );
                  }}
                  size="small"
                >
                  {t.restoreDefault}
                </Button>
              </div>
            ))}
          </div>
        ) : null}

        {footer}
      </div>

      {confirm.dialog}
      {editing ? (
        <EditScheduleDialog
          onClose={() => setEditing(undefined)}
          onSaved={() => {
            setEditing(undefined);
            onChanged();
          }}
          org={org}
          schedule={editing}
        />
      ) : null}
    </>
  );
}

function ScheduleRowView({
  schedule,
  showSwarm,
  manage,
  colCount,
  expanded,
  writing,
  onToggle,
  onEdit,
  onPause,
  onDelete,
}: {
  schedule: ScheduleRow;
  showSwarm: boolean;
  manage: boolean;
  colCount: number;
  expanded: boolean;
  writing: boolean;
  onToggle: () => void;
  onEdit: () => void;
  onPause: (paused: boolean) => void;
  onDelete: () => void;
}) {
  const makerFull = schedule.creator
    ? personLabel(schedule.creator, unnamed(schedule.creator.kind))
    : null;
  const makerShort = schedule.creator
    ? creatorShortName(schedule.creator, unnamed(schedule.creator.kind))
    : null;
  const target =
    schedule.target === "task"
      ? (schedule.task_title ?? t.targetTask)
      : (schedule.agent_name ?? messages.project.unnamedAgent);
  const swarmName = showSwarm ? schedule.swarm_name : null;

  if (schedule.private) {
    const whose = t.privateReminder(makerShort ?? t.unnamedChatUser);
    return (
      <tr className="bft-sched-row bft-sched-row-private" data-paused="true">
        <td aria-label={whose} className="bft-sched-col-main">
          <div className="bft-sched-headline-private">
            <span className="bft-sched-private-title">{whose}</span>
          </div>
        </td>
        <td aria-label={t.notScheduled} className="bft-sched-col-status">
          <span className="bft-sched-sub">{t.notScheduled}</span>
        </td>
        <td className="bft-sched-col-target">
          <div className="bft-sched-target-name bft-truncate">{target}</div>
          {swarmName ? (
            <div className="bft-sched-sub bft-truncate">{swarmName}</div>
          ) : null}
        </td>
        <td className="bft-sched-col-owner">
          <CreatorCell
            creator={schedule.creator}
            sub={t.scheduleKinds[schedule.kind] ?? null}
          />
        </td>
        {manage ? <td className="bft-sched-col-menu">{t.notScheduled}</td> : null}
      </tr>
    );
  }

  const loop = schedule.type === "loop";
  const paused = schedule.status !== "active";
  const tone = stateTone(schedule);
  const headline =
    schedule.target === "task"
      ? (schedule.task_title ?? t.runsTask)
      : (schedule.prompt ?? target);

  const next =
    !paused && schedule.next_run_at
      ? formatZonedDateTime(schedule.next_run_at)
      : undefined;
  const nextRelative =
    !paused && schedule.next_run_at ? formatRelative(schedule.next_run_at) : null;

  const lastRelative = schedule.last_run_at
    ? formatRelative(schedule.last_run_at)
    : null;
  const lastFailed = schedule.last_outcome === "failed";

  const deliverLabel = chatPlaceLabel(schedule.deliver_to);
  const createdInLabel = chatPlaceLabel(schedule.created_in);

  const runs =
    loop && schedule.run_count !== null
      ? schedule.max_runs
        ? t.runsOf(schedule.run_count, schedule.max_runs)
        : t.runsCount(schedule.run_count)
      : null;

  const changeable = loop
    ? schedule.can_manage &&
      (schedule.actions.includes("pause") || schedule.actions.includes("resume"))
    : schedule.can_manage &&
      schedule.target === "agent" &&
      schedule.status !== "archived";
  const canEdit = changeable && Boolean(schedule.form);
  const removable = loop
    ? schedule.can_manage && schedule.actions.includes("end")
    : schedule.can_manage;

  // Column 2. A running row needs no badge (its group already says it
  // runs): it leads with when it runs next, then the time, or a red badge
  // when its last run failed. Any other state leads with its badge, then
  // when it last ran.
  const failedWhileRunning = !paused && lastFailed;
  const stateLabel = t.stateLabels[schedule.status] ?? t.paused;
  const nextLine = !paused
    ? (nextRelative ?? next?.at ?? t.stateLabels.active ?? null)
    : null;
  const statusSecondary = !paused
    ? next?.at && nextRelative
      ? next.at
      : null
    : lastFailed
      ? t.lastFailed
      : lastRelative
        ? t.lastRunPrefix(lastRelative)
        : t.notRunYet;

  // Column 3 (Quiet Target): Agent/Task name on Line 1, "Swarm · channel" on Line 2.
  const targetPrimary =
    schedule.target === "task" && schedule.task_title ? t.openTask : target;
  const targetContextParts = [
    swarmName,
    deliverLabel ?? (schedule.target === "task" ? null : createdInLabel),
  ].filter(Boolean);
  const targetSub = targetContextParts.join(" · ");

  // Column 4: the person who asked for it, with their email, or where it was
  // made when no email is known. A row nobody is recorded for says so.
  const sourceLabel = t.sources[schedule.source] ?? schedule.source;
  const kindLabel = t.scheduleKinds[schedule.kind] ?? schedule.kind;
  const madeVia =
    schedule.source === "dashboard"
      ? t.creatorViaDashboard
      : schedule.source === "chat"
        ? t.creatorViaChat
        : sourceLabel;
  // The email goes under a name; a creator known only by email shows it once.
  const ownerSub = (schedule.creator?.name && schedule.creator.email) || madeVia;

  return (
    <Fragment>
      <tr
        className="bft-sched-row"
        data-expanded={expanded ? "true" : undefined}
        data-paused={paused ? "true" : undefined}
      >
        {/* Tier 1: Task prompt (unbroken full width) + cadence & quiet inline qualifiers */}
        <td className="bft-sched-col-main">
          <div className="bft-sched-main-cell">
            <button
              aria-expanded={expanded}
              aria-label={expanded ? t.hideDetails : t.viewDetails}
              className="bft-sched-expand-btn"
              onClick={onToggle}
              type="button"
            >
              <ChevronRightSmallIcon className="bft-sched-chevron" />
            </button>
            <div className="bft-sched-main-body">
              <button
                className="bft-sched-title"
                onClick={onToggle}
                title={headline}
                type="button"
              >
                {headline}
              </button>
              <div className="bft-sched-cadence">
                <span className="bft-truncate" title={schedule.recurrence}>
                  {schedule.recurrence}
                </span>
                {loop ? (
                  <>
                    <span aria-hidden="true" className="bft-sched-sep">
                      ·
                    </span>
                    <span className="bft-sched-meta-inline">{runs ?? t.pillLoop}</span>
                  </>
                ) : null}
                {schedule.duplicate ? (
                  <>
                    <span aria-hidden="true" className="bft-sched-sep">
                      ·
                    </span>
                    <span className="bft-sched-flag-warn" title={t.duplicateHint}>
                      {t.possibleDuplicate}
                    </span>
                  </>
                ) : null}
              </div>
            </div>
          </div>
        </td>

        <td className="bft-sched-col-status">
          <div className="bft-sched-status-primary">
            {paused ? (
              <span className="bft-sched-state" data-tone={tone}>
                <span aria-hidden="true" className="bft-sched-dot" data-tone={tone} />
                {stateLabel}
              </span>
            ) : (
              <span className="bft-sched-next bft-truncate" title={next?.at}>
                {nextLine}
              </span>
            )}
          </div>
          {failedWhileRunning ? (
            <div className="bft-sched-status-sub">
              <span className="bft-sched-state" data-tone="error">
                <span aria-hidden="true" className="bft-sched-dot" data-tone="error" />
                {t.lastFailed}
              </span>
            </div>
          ) : statusSecondary ? (
            <div
              className="bft-sched-status-sub bft-truncate"
              data-tone={paused && lastFailed ? "error" : undefined}
              title={next?.at ?? schedule.last_run_at ?? undefined}
            >
              {statusSecondary}
            </div>
          ) : null}
        </td>

        {/* Tier 2: Quiet execution target + Swarm / destination */}
        <td className="bft-sched-col-target">
          <a
            className="bft-sched-target-link bft-truncate"
            href={schedule.href}
            onClick={spaLinkClick}
            title={target}
          >
            {targetPrimary}
          </a>
          {targetSub ? (
            <div className="bft-sched-sub bft-truncate" title={targetSub}>
              {targetSub}
            </div>
          ) : null}
        </td>

        <td className="bft-sched-col-owner">
          <CreatorCell
            creator={schedule.creator}
            sub={ownerSub}
            title={makerFull ?? sourceLabel}
          />
        </td>

        {manage ? (
          <td className="bft-sched-col-menu">
            <MenuTrigger>
              <Button
                aria-label={t.actionsFor(target)}
                className="bft-sched-menu-trigger"
                hierarchy="tertiary-gray"
                isDisabled={writing}
                size="small"
              >
                <MoreHorizontalIcon className="bft-sched-menu-icon" />
              </Button>
              <MenuPopover className="bft-menu-popover" placement="bottom end">
                <Menu aria-label={t.actionsFor(target)}>
                  <MenuItem id="toggle" onAction={onToggle}>
                    {expanded ? t.hideDetails : t.viewDetails}
                  </MenuItem>
                  {canEdit ? (
                    <MenuItem id="edit" onAction={onEdit}>
                      {t.edit}
                    </MenuItem>
                  ) : null}
                  {changeable ? (
                    <MenuItem
                      id="pause"
                      onAction={() => onPause(schedule.status === "active")}
                    >
                      {paused ? t.resume : t.pause}
                    </MenuItem>
                  ) : null}
                  {removable ? <MenuSeparator /> : null}
                  {removable ? (
                    <MenuItem
                      className="bft-sched-menu-danger"
                      id="delete"
                      onAction={onDelete}
                    >
                      {loop ? t.end : t.delete}
                    </MenuItem>
                  ) : null}
                </Menu>
              </MenuPopover>
            </MenuTrigger>
          </td>
        ) : null}
      </tr>

      {expanded ? (
        <tr className="bft-sched-detail-row">
          <td colSpan={colCount}>
            <div className="bft-sched-detail-panel">
              {schedule.prompt ? (
                <div className="bft-sched-detail-prompt">
                  <div className="bft-sched-detail-label">{t.detailPrompt}</div>
                  <p className="bft-sched-detail-text">{schedule.prompt}</p>
                </div>
              ) : null}
              <dl className="bft-sched-detail-grid">
                <div>
                  <dt>{t.detailTarget}</dt>
                  <dd>
                    <a className="bft-link" href={schedule.href} onClick={spaLinkClick}>
                      {target}
                    </a>
                    {swarmName ? (
                      <span className="bft-sched-detail-muted">· {swarmName}</span>
                    ) : null}
                  </dd>
                </div>
                {schedule.target === "agent" ? (
                  <div>
                    <dt>{t.detailDeliverTo}</dt>
                    <dd>{deliverLabel ?? t.notRecorded}</dd>
                  </div>
                ) : null}
                <div>
                  <dt>{t.detailScope}</dt>
                  <dd>
                    {kindLabel} · {sourceLabel}
                  </dd>
                </div>
                {createdInLabel ? (
                  <div>
                    <dt>{t.detailCreatedIn}</dt>
                    <dd>{createdInLabel}</dd>
                  </div>
                ) : null}
                <div>
                  <dt>{t.detailCreator}</dt>
                  <dd>{makerFull ?? t.creatorNotRecorded}</dd>
                </div>
                <div>
                  <dt>{t.detailLastRun}</dt>
                  <dd>
                    <span>{lastRelative ?? t.neverRun}</span>
                    {schedule.last_outcome ? (
                      <span
                        className={
                          lastFailed
                            ? "bft-sched-detail-outcome-error"
                            : "bft-sched-detail-muted"
                        }
                      >
                        · {t.outcomes[schedule.last_outcome] ?? schedule.last_outcome}
                      </span>
                    ) : null}
                  </dd>
                </div>
                {runs ? (
                  <div>
                    <dt>{t.detailRuns}</dt>
                    <dd>{runs}</dd>
                  </div>
                ) : null}
              </dl>
              {canEdit || changeable || removable ? (
                <div className="bft-sched-detail-actions">
                  {canEdit ? (
                    <Button
                      hierarchy="secondary-gray"
                      isDisabled={writing}
                      onPress={onEdit}
                      size="small"
                    >
                      {t.edit}
                    </Button>
                  ) : null}
                  {changeable ? (
                    <Button
                      hierarchy="secondary-gray"
                      isDisabled={writing}
                      onPress={() => onPause(schedule.status === "active")}
                      size="small"
                    >
                      {paused ? t.resume : t.pause}
                    </Button>
                  ) : null}
                  {removable ? (
                    <Button
                      className="bft-sched-btn-danger"
                      hierarchy="tertiary-gray"
                      isDisabled={writing}
                      onPress={onDelete}
                      size="small"
                    >
                      {loop ? t.end : t.delete}
                    </Button>
                  ) : null}
                </div>
              ) : null}
            </div>
          </td>
        </tr>
      ) : null}
    </Fragment>
  );
}

const viewerZone = Intl.DateTimeFormat().resolvedOptions().timeZone;
const weekdays = ["1", "2", "3", "4", "5", "6", "0"];

/**
 * Changes when one agent schedule runs: once at a date and time, every day,
 * every weekday or one day a week at a time, every interval, or a cron, in
 * a time zone picked from a list. The server previews how it reads.
 */
function EditScheduleDialog({
  org,
  schedule,
  onSaved,
  onClose,
}: {
  org: string;
  schedule: ScheduleRow;
  onSaved: () => void;
  onClose: () => void;
}) {
  const api = useApi();
  const write = useWrite();
  const isLoop = schedule.type === "loop";
  const presets = isLoop
    ? timePresets.filter((preset) => preset !== "once")
    : timePresets;
  const [choice, setChoice] = useState<TimeChoice>(() => {
    // The Edit button shows only for a row with its form.
    const parsed = choiceFromForm(schedule.form ?? agentScheduleFormSchema.parse({}));
    return isLoop && parsed.preset === "once" ? { ...parsed, preset: "daily" } : parsed;
  });
  const [preview, setPreview] = useState<string | null>(null);
  const set = <K extends keyof TimeChoice>(key: K, value: TimeChoice[K]) =>
    setChoice((previous) => ({ ...previous, [key]: value }));
  const form = formFromChoice(choice);
  const problem = choiceProblem(choice, { isLoop });

  // The server says how the time reads, as the saved schedule will.
  const formKey = JSON.stringify(form);
  useEffect(() => {
    setPreview(null);
    if (problem) {
      return;
    }
    const current = JSON.parse(formKey) as typeof form;
    const controller = new AbortController();
    const timer = window.setTimeout(() => {
      api.previewSchedule(org, schedule.project, current, controller.signal).then(
        (reply) => {
          if (!controller.signal.aborted) setPreview(reply.recurrence);
        },
        () => {
          if (!controller.signal.aborted) setPreview(null);
        }
      );
    }, 250);
    return () => {
      window.clearTimeout(timer);
      controller.abort();
    };
  }, [api, org, schedule.project, formKey, problem]);

  const timeField = (
    <InputField
      className="w-full"
      disabled={write.busy}
      fieldSize="sm"
      label={t.time}
      onChange={(event) => set("time", event.target.value)}
      type="time"
      value={choice.time}
      wrapperClassName="bft-form-field"
      {...(problem === "time" ? { errorMessage: t.pickTime } : {})}
    />
  );

  const targetLabel =
    schedule.target === "task"
      ? (schedule.task_title ?? t.targetTask)
      : (schedule.agent_name ?? messages.project.unnamedAgent);

  return (
    <FormDialog
      description={t.editDialogSubtitle}
      onClose={() => {
        if (!write.busy) onClose();
      }}
      onSubmit={() => {
        // A field marks what is missing; nothing is sent until it is filled.
        if (!problem)
          write.run(
            () =>
              isLoop
                ? api.updateLoopTrigger(org, schedule.project, schedule.id, form)
                : api.updateSchedule(org, schedule.project, schedule.id, form),
            onSaved
          );
      }}
      submitDisabled={Boolean(problem)}
      submitLabel={t.saveTime}
      title={t.editTitle}
      write={write}
    >
      <div className="bft-sched-edit-context">
        <div className="bft-sched-edit-meta">
          <span className="bft-sched-edit-target">{targetLabel}</span>
          {schedule.swarm_name ? (
            <span className="bft-sched-detail-muted">· {schedule.swarm_name}</span>
          ) : null}
        </div>
        {schedule.prompt ? (
          <p className="bft-sched-edit-prompt">{schedule.prompt}</p>
        ) : null}
      </div>
      <Dropdown
        className="bft-form-field"
        disabled={write.busy}
        items={presets.map((id) => ({ id, label: t.presets[id] ?? id }))}
        label={t.repeat}
        onChange={(value) =>
          set("preset", presets.find((preset) => preset === value) ?? "daily")
        }
        size="sm"
        value={choice.preset}
      />
      {choice.preset === "once" ? (
        <InputField
          className="w-full"
          disabled={write.busy}
          fieldSize="sm"
          label={t.runAt}
          onChange={(event) => set("date_time", event.target.value)}
          type="datetime-local"
          value={choice.date_time}
          wrapperClassName="bft-form-field"
          {...(problem === "date_time" ? { errorMessage: t.pickDateTime } : {})}
        />
      ) : null}
      {choice.preset === "daily" || choice.preset === "weekdays" ? timeField : null}
      {choice.preset === "weekly" ? (
        <div className="bft-task-interval">
          <Dropdown
            className="bft-form-field"
            disabled={write.busy}
            items={weekdays.map((id) => ({ id, label: t.weekdays[id] ?? id }))}
            label={t.weekday}
            onChange={(value) => set("weekday", value)}
            size="sm"
            value={choice.weekday}
          />
          {timeField}
        </div>
      ) : null}
      {choice.preset === "interval" ? (
        <div className="bft-task-interval">
          <TextField
            disabled={write.busy}
            error={
              problem === "interval"
                ? isLoop
                  ? t.pickLoopInterval
                  : t.pickInterval
                : undefined
            }
            inputMode="numeric"
            label={messages.taskDetail.repeatEvery}
            onChange={(value) => set("interval_value", value.replace(/[^0-9]/g, ""))}
            value={choice.interval_value}
          />
          <Dropdown
            className="bft-form-field"
            disabled={write.busy}
            items={taskScheduleIntervalUnits.map((unit) => ({
              id: unit,
              label: messages.taskDetail.units[unit],
            }))}
            label={messages.taskDetail.unit}
            onChange={(value) =>
              set(
                "interval_unit",
                taskScheduleIntervalUnits.find((unit) => unit === value) ?? "days"
              )
            }
            size="sm"
            value={choice.interval_unit}
          />
        </div>
      ) : null}
      {choice.preset === "cron" ? (
        <TextField
          disabled={write.busy}
          hint={messages.taskDetail.cronHint}
          label={messages.taskDetail.cron}
          onChange={(value) => set("cron", value)}
          placeholder="0 17 * * *"
          value={choice.cron}
        />
      ) : null}
      {choice.preset === "interval" ? null : (
        <Dropdown
          className="bft-form-field"
          disabled={write.busy}
          items={timeZoneChoices(choice.timezone, viewerZone).map((id) => ({
            id,
            label: id,
          }))}
          label={messages.taskDetail.timezone}
          onChange={(value) => set("timezone", value)}
          size="sm"
          value={choice.timezone}
        />
      )}
      {preview ? (
        <output className="bft-sched-preview-chip">
          <CalendarRepeatIcon className="bft-sched-preview-icon" />
          <span>{preview}</span>
        </output>
      ) : null}
    </FormDialog>
  );
}
