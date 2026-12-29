import type { ManualTaskStatus } from "@comma/chat-contract";
import { taskStatusBucketLabel, type TaskStatusBucket } from "@comma/i18n";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import {
  CheckIcon,
  CloudIcon,
  DevicesIcon,
  GlobeIcon,
  LoadingCircleIcon,
  MacbookAirIcon,
  MacbookIcon,
  PhoneDynamicIslandIcon,
  PlusSmallIcon,
  ShapesPlusXSquareCircleIcon,
} from "@comma/ui/components/icons";
import { Menu, MenuItem, MenuPopover, MenuTrigger } from "@comma/ui/components/menu";
import { taskStatusBucket, taskStatusIcon } from "@comma/ui/components/task-workspace";
import { Button as AriaButton } from "react-aria-components";
import {
  useCallback,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  type ReactNode,
} from "react";
import type { CommaConversation, CommaTaskLabel } from "@comma/core/api-schemas";
import type { ChatTaskActivity } from "@comma/chat-contract";
import type { TaskFile, TaskLoop } from "@comma/core-client";
import { LabelDot } from "../../tasks/labelColor";
import { ChipLabelText, type TasksFilterLink } from "../../tasks/taskChips";
import { taskLoopStanding, taskLoopStop } from "../../tasks/taskLoopLabels";
import { TaskOriginIcon, taskOriginKey, taskOriginLabel } from "../../tasks/taskOrigin";
import { TaskRequestPersonSection } from "../../tasks/TaskRequestPersonSection";
import { TaskLabelPicker } from "./labels/TaskLabelPicker";
import {
  CodingChangesSection,
  CodingRecordSections,
  CodingSandboxRow,
  CodingSandboxRows,
  CodingUsageSection,
  type CodingPanelTarget,
} from "./CodingSession";
import { TaskScreenRows } from "../../remote-screen/ScreenLink";
import { TaskActivitySection } from "./TaskActivitySection";
import { TaskFilesSection } from "./TaskFilesSection";
import { TaskLoopSection } from "./TaskLoopSection";
import { useTaskLabelsCatalog } from "./labels/useTaskLabelsCatalog";
import type { ChatTaskRun, ChatWorkerSession } from "@comma/core/chat";
import { WorkerModelMark } from "../thread/activity/WorkerModelMark";
import { taskRunModel, taskRunPlace } from "./taskRunLabel";
import { WorkerSessionsRoster } from "./WorkerSessionsRoster";

export type TaskDetailsStatusState = "idle" | "pending" | "failed";

export interface TaskDetailsPanelProps {
  /** The Task's milestones as its Activity; absent while the Task has none. */
  activity?: ChatTaskActivity | undefined;
  /** The Task's Agent works now; the Activity ends with a live row while the Task is in progress. */
  activityWorking?: boolean | undefined;
  /** The Task's facts the panel shows; a Loop Task's Loop comes as `loop`. */
  conversation: Pick<
    CommaConversation,
    | "client_platform"
    | "id"
    | "labels"
    | "origin"
    | "requested_by"
    | "requested_by_avatar"
    | "runs_on"
    | "status"
  >;
  groupId: string;
  /** A Loop Task's Loop, as the core read it; absent for every other Task. */
  loop?: TaskLoop | undefined;
  /** Where the Task runs and its model; the panel names no Agent. */
  run?: ChatTaskRun | undefined;
  /** Active worker sessions on a multi-session Task (rendered only when > 1). */
  workerSessions?: readonly ChatWorkerSession[] | undefined;
  /** Opens a Worker session's history (the sidebar's Session history tab); absent where this device shows none. */
  onOpenWorkerSession?: ((session: ChatWorkerSession) => void) | undefined;
  /**
   * A coding Task's sandbox, where the panel's coding actions and reads go (its changes, record, terminal and pull
   * request); absent where the panel only shows the Task.
   */
  coding?: CodingPanelTarget | undefined;
  /** Shows a coding Task's changes, at `file` when given (the sidebar's Changes tab); absent where no sidebar can show them. */
  onOpenCodingChanges?: ((file?: string) => void) | undefined;
  /** Shows a coding Task's terminal inside the app (a browser tab of the sidebar); absent where none can. */
  onOpenCodingTerminal?: ((url: string) => void) | undefined;
  /** Ready cloud browser of this Task, if any, shown as an interactive row in Environment. */
  browser?:
    | {
        control: "agent" | "handoff_pending" | "human" | "disconnected";
        open: boolean;
      }
    | undefined;
  /** Opens or focuses the Task's cloud browser (docked in the sidebar when available). */
  onOpenBrowser?: (() => void) | undefined;
  /** Whiteboard summary for the Task's Properties panel; absent when whiteboard is disabled. */
  whiteboard?:
    | {
        unplacedCount: number;
        hasNodes: boolean;
        open: boolean;
        applying: boolean;
        readOnly?: boolean | undefined;
      }
    | undefined;
  /** Applies unplaced Task media to the whiteboard or opens the whiteboard sidebar. */
  onWhiteboardAction?: (() => void) | undefined;
  /** Opens the picker that runs the Task on another model; absent when the viewer cannot switch it. */
  onSwitchRun?: (() => void) | undefined;
  /** Opens the Tasks page narrowed to the clicked property. */
  onOpenTasksFilter?: ((filter: TasksFilterLink) => void) | undefined;
  /** A section of the people of a Task together, under its properties; none for any other Task. */
  members?: ReactNode;
  /** Opens a file the Task's Agents attached (the sidebar's file preview); without it no Files section shows. */
  onOpenFile?: ((file: TaskFile) => void) | undefined;
  /** Adds one of those files to this chat's message by reference (a file row's context menu). */
  onAttachFile?: ((file: TaskFile) => unknown) | undefined;
  /**
   * Ends an in-progress or in-review Task by hand; absent when the viewer
   * cannot change this Task's status.
   */
  onSetStatus?: ((status: ManualTaskStatus) => unknown) | undefined;
  /** Replaces the Task's labels; absent when the viewer cannot edit labels. */
  onSetLabels?: ((labelIds: string[]) => unknown) | undefined;
  /** Whether the Task can carry labels at all: without, no Label section. */
  labeled?: boolean | undefined;
  /** Whether the viewer is shown the Task's Properties (its status and where it came from): without, none. */
  properties?: boolean | undefined;
  /** Reads the Task's history the Activity has not read yet (`activity.earlier`). */
  onReadEarlierActivity?: (() => void) | undefined;
  /** Shows an Activity step's message in the Task chat; absent where no chat is shown. */
  onRevealActivityStep?: ((messageId: string) => void) | undefined;
  /** DOM id for `aria-controls` on the header details toggle. */
  id?: string | undefined;
  open: boolean;
  statusState?: TaskDetailsStatusState | undefined;
  /**
   * `column`: the second column of a Task route or the chat sidebar, folded
   * below the host's breakpoint.
   * `popover`: inside the trigger's popover once the column has folded.
   * `embedded`: the read-only Comma Web panel owns the outer scroll area.
   */
  layout?: "column" | "popover" | "embedded";
}

const PLATFORM_KEYS = [
  "macos",
  "windows",
  "linux",
  "ios",
  "android",
  "web",
  "unknown",
] as const;
type PlatformKey = (typeof PLATFORM_KEYS)[number];

function platformKey(platform: string | undefined): PlatformKey | undefined {
  if (!platform) return undefined;
  return PLATFORM_KEYS.find((key) => key === platform) ?? "unknown";
}

/** The device the Task was asked from, drawn the way a message's source is. */
const PLATFORM_ICONS: Record<PlatformKey, typeof MacbookIcon> = {
  macos: MacbookAirIcon,
  windows: MacbookAirIcon,
  linux: MacbookAirIcon,
  ios: PhoneDynamicIslandIcon,
  android: PhoneDynamicIslandIcon,
  web: GlobeIcon,
  unknown: DevicesIcon,
};

function PlatformIcon({ platform }: { platform: PlatformKey }) {
  const Icon = PLATFORM_ICONS[platform];
  return <Icon className="size-4 text-quaternary" />;
}

const manualStatusTargets: ReadonlyArray<{
  bucket: TaskStatusBucket;
  status: ManualTaskStatus;
}> = [
  { bucket: "done", status: "completed" },
  { bucket: "cancelled", status: "cancelled" },
];

const currentStatusKey = "current-status";

export function TaskDetailsPanel({
  activity,
  activityWorking = false,
  conversation,
  groupId,
  run,
  workerSessions,
  onOpenWorkerSession,
  coding,
  onOpenCodingChanges,
  onOpenCodingTerminal,
  browser,
  onOpenBrowser,
  whiteboard,
  onWhiteboardAction,
  onSwitchRun,
  onOpenTasksFilter,
  onOpenFile,
  onAttachFile,
  onReadEarlierActivity,
  onRevealActivityStep,
  onSetLabels,
  onSetStatus,
  labeled = true,
  properties = true,
  loop,
  id: panelId,
  open,
  statusState = "idle",
  layout = "column",
  members,
}: TaskDetailsPanelProps) {
  const messages = useCommaMessages();
  const locale = useCommaLocale();
  const bucket = taskStatusBucket(conversation.status, { loopState: loop?.state });
  const origin = taskOriginKey(conversation.origin);
  const runModel = run ? taskRunModel(messages, run.model) : undefined;
  const shownRunModel = runModel ?? messages.task_run_default_model();
  const platform =
    origin === "comma" ? platformKey(conversation.client_platform) : undefined;
  // A Task someone asked for names them in a Request section of its own, in place of its origin.
  const requester =
    origin === "task_request" && conversation.requested_by
      ? conversation.requested_by
      : undefined;
  const originLabel = origin ? taskOriginLabel(messages, origin) : undefined;
  // At most the visible route and sidebar panels read once per membership change.
  // A server-approved new label must become visible without reopening the Task.
  const labelsKey = JSON.stringify([conversation.id, conversation.labels ?? []]);
  // The read starts when the details are first shown. A fold is the window's
  // width, not a new look at the Task: folding and unfolding while the window
  // is dragged across the breakpoint reads nothing more.
  const [shown, setShown] = useState(open);
  if (open && !shown) setShown(true);
  const { catalog } = useTaskLabelsCatalog(groupId, shown, labelsKey);
  const [labelBusy, setLabelBusy] = useState(false);

  const appliedIds = useMemo(() => conversation.labels ?? [], [conversation.labels]);
  const catalogById = useMemo(() => {
    const byId = new Map<string, CommaTaskLabel>();
    for (const label of catalog?.labels ?? []) byId.set(label.id, label);
    return byId;
  }, [catalog]);
  const applied = useMemo(
    () => appliedIds.flatMap((id) => catalogById.get(id) ?? []),
    [appliedIds, catalogById]
  );
  // A label deleted from the catalog leaves its id on the Task; the server
  // refuses any write naming it. Every write starts from the labels still in
  // the catalog, so a stale id can never block the next add or remove.
  const knownAppliedIds = useMemo(() => applied.map((label) => label.id), [applied]);
  const catalogLabels = catalog?.labels ?? [];
  const labelRequestNeedsAttention = useMemo(
    () =>
      catalog?.proposals.some(
        (proposal) =>
          (proposal.status === "pending" ||
            (proposal.status === "approved" &&
              ["pending", "conflict"].includes(proposal.application_status ?? ""))) &&
          ["create", "apply"].includes(proposal.op) &&
          proposal.payload["conversation_id"] === conversation.id
      ) ?? false,
    [catalog, conversation.id]
  );

  const changeLabels = useCallback(
    async (next: string[]) => {
      if (!onSetLabels) return;
      setLabelBusy(true);
      try {
        await onSetLabels(next);
      } finally {
        setLabelBusy(false);
      }
    },
    [onSetLabels]
  );
  // An unchecked chip starts leaving the moment the picker row is pressed,
  // ahead of the write; if the write fails it simply settles back into place.
  const [leavingLabelIds, setLeavingLabelIds] = useState<ReadonlySet<string>>(
    () => new Set()
  );
  const pickLabels = useCallback(
    async (next: string[]) => {
      const removed = knownAppliedIds.filter((id) => !next.includes(id));
      if (removed.length > 0) {
        setLeavingLabelIds((current) => new Set([...current, ...removed]));
      }
      try {
        await changeLabels(next);
      } finally {
        if (removed.length > 0) {
          setLeavingLabelIds((current) => {
            const rest = new Set(current);
            for (const id of removed) rest.delete(id);
            return rest;
          });
        }
      }
    },
    [changeLabels, knownAppliedIds]
  );
  // The picker opens from whichever chip or "+" was pressed, so it sits
  // under the pointer.
  const addLabelRef = useRef<HTMLButtonElement>(null);
  const [pickerAnchor, setPickerAnchor] = useState<HTMLElement | null>(null);
  const pickerAnchorRef = useMemo(() => ({ current: pickerAnchor }), [pickerAnchor]);
  // A removed chip cannot position the open picker. Use the permanent button
  // before the browser paints, including when labels change outside this panel.
  useLayoutEffect(() => {
    if (pickerAnchor && !pickerAnchor.isConnected) {
      setPickerAnchor(addLabelRef.current);
    }
  }, [applied, pickerAnchor]);
  const canPickLabels = onSetLabels !== undefined && catalogLabels.length > 0;

  // Where the Task was asked from, not where it runs: Environment names that.
  const createdOnLabel = (key: PlatformKey): string => {
    switch (key) {
      case "macos":
        return messages.task_panel_created_on_macos();
      case "windows":
        return messages.task_panel_created_on_windows();
      case "linux":
        return messages.task_panel_created_on_linux();
      case "ios":
        return messages.task_panel_created_on_ios();
      case "android":
        return messages.task_panel_created_on_android();
      case "web":
        return messages.task_panel_created_on_web();
      default:
        return messages.task_panel_created_on_unknown();
    }
  };

  const statusTargets = onSetStatus
    ? manualStatusTargets.filter((target) => target.bucket !== bucket)
    : [];
  // A status change swaps the pill at once, with no exit or enter motion.
  const statusPill = (
    <>
      <span aria-hidden className="comma-icon-slot size-4 shrink-0 [&_svg]:size-4">
        {taskStatusIcon(bucket, {
          loopStop: taskLoopStop(bucket, loop, messages),
          loopStanding: taskLoopStanding(bucket, loop, messages, locale),
        })}
      </span>
      {taskStatusBucketLabel(bucket, locale)}
    </>
  );
  // The pill opens the menu only when the Task can be ended by hand.
  const statusMenuEnabled = statusTargets.length > 0;

  const onStatusAction = (key: string | number) => {
    const target = statusTargets.find((candidate) => candidate.bucket === key);
    if (target && statusState !== "pending") onSetStatus?.(target.status);
  };

  return (
    <aside
      // A folded or collapsed panel is hidden and inert for assistive tech and keyboard focus.
      aria-hidden={!open}
      aria-label={messages.task_panel_region()}
      className="comma-task-panel"
      data-layout={layout}
      data-open={open ? "true" : "false"}
      data-testid="task-details-panel"
      id={panelId}
      inert={!open}
    >
      <div className="comma-task-panel-inner">
        {properties ? (
          <section
            className="comma-task-panel-section"
            data-testid="task-panel-properties"
          >
            <h2 className="comma-task-panel-heading">
              {messages.task_panel_properties()}
            </h2>
            <div className="comma-task-panel-row">
              <MenuTrigger>
                <AriaButton
                  isDisabled={!statusMenuEnabled}
                  data-interactive={statusMenuEnabled ? "true" : undefined}
                  className="comma-task-panel-pill"
                  data-status-pending={statusState === "pending" ? "true" : undefined}
                  data-status={bucket}
                  data-testid="task-conversation-status"
                >
                  {statusPill}
                </AriaButton>
                <MenuPopover placement="bottom start">
                  <Menu
                    aria-label={messages.task_panel_status_menu()}
                    onAction={onStatusAction}
                  >
                    <MenuItem
                      icon={taskStatusIcon(bucket, { spins: false })}
                      // A stable id: React Aria refuses an item whose id changes,
                      // and the current status changes while the menu is mounted.
                      id={currentStatusKey}
                      key={currentStatusKey}
                      shortcut={<CheckIcon />}
                      textValue={taskStatusBucketLabel(bucket, locale)}
                    >
                      {taskStatusBucketLabel(bucket, locale)}
                    </MenuItem>
                    {statusTargets.map((target) => (
                      <MenuItem
                        icon={taskStatusIcon(target.bucket)}
                        id={target.bucket}
                        isDisabled={statusState === "pending"}
                        key={target.bucket}
                        textValue={taskStatusBucketLabel(target.bucket, locale)}
                      >
                        {taskStatusBucketLabel(target.bucket, locale)}
                      </MenuItem>
                    ))}
                  </Menu>
                </MenuPopover>
              </MenuTrigger>
            </div>
            {statusState === "failed" ? (
              <p className="comma-task-panel-feedback" role="alert">
                {messages.task_panel_status_failed()}
              </p>
            ) : null}
            {origin && !requester ? (
              <div className="comma-task-panel-row">
                {onOpenTasksFilter ? (
                  <button
                    className="comma-task-panel-pill"
                    data-interactive="true"
                    data-origin={origin}
                    data-testid="task-panel-origin"
                    onClick={() => onOpenTasksFilter({ platform: origin })}
                    type="button"
                  >
                    <TaskOriginIcon origin={origin} />
                    {originLabel}
                  </button>
                ) : (
                  <span
                    className="comma-task-panel-pill"
                    data-origin={origin}
                    data-testid="task-panel-origin"
                  >
                    <TaskOriginIcon origin={origin} />
                    {originLabel}
                  </span>
                )}
              </div>
            ) : null}
            {platform ? (
              <div className="comma-task-panel-row" data-testid="task-panel-platform">
                <button
                  className="comma-task-panel-pill"
                  type="button"
                  disabled={!onOpenTasksFilter}
                  data-interactive={onOpenTasksFilter ? "true" : undefined}
                  data-platform={platform}
                  onClick={() => onOpenTasksFilter?.({ clientPlatform: platform })}
                >
                  <PlatformIcon platform={platform} />
                  {createdOnLabel(platform)}
                </button>
              </div>
            ) : null}
          </section>
        ) : null}

        {members}

        {requester ? (
          <TaskRequestPersonSection
            avatar={
              conversation.requested_by_avatar
                ? { source: "sender-avatar", ...conversation.requested_by_avatar }
                : undefined
            }
            heading={messages.task_panel_request()}
            name={requester}
            testId="task-panel-request"
          />
        ) : null}

        {labeled ? (
          <section className="comma-task-panel-section" data-testid="task-panel-labels">
            <h2 className="comma-task-panel-heading">{messages.task_panel_label()}</h2>
            <div className="comma-task-panel-chips">
              {applied.map((label) =>
                canPickLabels ? (
                  <button
                    className="comma-task-label-chip"
                    data-interactive="true"
                    data-leaving={leavingLabelIds.has(label.id) ? "true" : undefined}
                    key={label.id}
                    onClick={(event) => setPickerAnchor(event.currentTarget)}
                    type="button"
                  >
                    <LabelDot color={label.color} />
                    <ChipLabelText text={label.name} />
                  </button>
                ) : (
                  <span
                    className="comma-task-label-chip"
                    data-leaving={leavingLabelIds.has(label.id) ? "true" : undefined}
                    key={label.id}
                  >
                    <LabelDot color={label.color} />
                    <ChipLabelText text={label.name} />
                  </span>
                )
              )}
              {applied.length === 0 && !canPickLabels ? (
                <span className="comma-task-panel-empty">
                  {messages.task_panel_no_labels()}
                </span>
              ) : null}
              {canPickLabels ? (
                // With no label on the Task the button says what it does, outlined
                // like a label chip; after a label it is the bare plus.
                <AriaButton
                  {...(applied.length > 0
                    ? { "aria-label": messages.task_panel_add_label() }
                    : { "data-labeled": "true" })}
                  className="comma-task-panel-add-label"
                  ref={addLabelRef}
                  isDisabled={labelBusy}
                  onPress={(event) => setPickerAnchor(event.target as HTMLElement)}
                >
                  <PlusSmallIcon />
                  {applied.length > 0 ? null : messages.task_panel_add_label()}
                </AriaButton>
              ) : null}
            </div>
            {canPickLabels ? (
              <TaskLabelPicker
                anchorRef={pickerAnchorRef}
                appliedIds={knownAppliedIds}
                isDisabled={labelBusy}
                isOpen={pickerAnchor !== null}
                labels={catalogLabels}
                onChange={(next) => void pickLabels(next)}
                onOpenChange={(isOpen) => {
                  if (!isOpen) setPickerAnchor(null);
                }}
              />
            ) : null}
            {labelRequestNeedsAttention ? (
              <p
                className="comma-task-panel-muted"
                data-testid="task-panel-label-pending"
              >
                {messages.task_panel_label_pending()}
              </p>
            ) : null}
          </section>
        ) : null}

        {onOpenFile ? (
          <TaskFilesSection
            // As the server closes a Task to imports: cancelled or archived.
            closed={
              conversation.status === "cancelled" || conversation.status === "archived"
            }
            conversationId={conversation.id}
            groupId={groupId}
            key={conversation.id}
            onAttachFile={onAttachFile}
            onOpenFile={onOpenFile}
            working={activityWorking}
          />
        ) : null}

        {whiteboard &&
        onWhiteboardAction &&
        (whiteboard.readOnly
          ? whiteboard.hasNodes
          : whiteboard.unplacedCount > 0 || whiteboard.hasNodes) ? (
          <section
            className="comma-task-panel-section"
            data-testid="task-panel-whiteboard"
          >
            <h2 className="comma-task-panel-heading">
              {messages.whiteboard_default_title()}
            </h2>
            <div className="comma-task-panel-row">
              {(() => {
                const showApply = !whiteboard.readOnly && whiteboard.unplacedCount > 0;
                return (
                  <button
                    aria-busy={whiteboard.applying ? "true" : undefined}
                    aria-pressed={
                      !showApply && !whiteboard.applying ? whiteboard.open : undefined
                    }
                    className="comma-task-panel-pill min-w-0"
                    data-interactive="true"
                    data-testid="task-panel-whiteboard-button"
                    disabled={whiteboard.applying}
                    onClick={onWhiteboardAction}
                    type="button"
                  >
                    {whiteboard.applying ? (
                      <LoadingCircleIcon className="size-4 shrink-0 animate-spin text-quaternary" />
                    ) : (
                      <ShapesPlusXSquareCircleIcon className="size-4 shrink-0 text-quaternary" />
                    )}
                    <span className="truncate">
                      {whiteboard.applying
                        ? messages.whiteboard_applying()
                        : showApply
                          ? messages.whiteboard_apply_count({
                              count: String(whiteboard.unplacedCount),
                            })
                          : messages.whiteboard_open()}
                    </span>
                  </button>
                );
              })()}
            </div>
          </section>
        ) : null}

        <WorkerSessionsRoster
          onOpenSession={onOpenWorkerSession}
          primaryModelFallback={runModel ?? undefined}
          sessions={workerSessions}
        />

        {run || (browser && onOpenBrowser) ? (
          <section
            className="comma-task-panel-section"
            data-testid="task-panel-environment"
          >
            <h2 className="comma-task-panel-heading">
              {messages.task_panel_environment()}
            </h2>
            {run ? (
              <>
                {run.place.kind === "sandbox" ? (
                  // A coding Task's place is its sandbox: the row says where it stands.
                  <CodingSandboxRow place={run.place} />
                ) : (
                  <div
                    className="comma-task-panel-row"
                    data-testid="task-panel-run-place"
                  >
                    <span className="comma-task-panel-pill min-w-0">
                      {run.place.kind === "station" ? (
                        conversation.runs_on?.kind === "stillfail" ? (
                          <TaskOriginIcon className="size-4 shrink-0" origin="monoid" />
                        ) : (
                          <MacbookIcon className="size-4 shrink-0 text-quaternary" />
                        )
                      ) : (
                        <CloudIcon className="size-4 shrink-0 text-quaternary" />
                      )}
                      <span className="truncate">
                        {taskRunPlace(messages, run.place)}
                      </span>
                    </span>
                  </div>
                )}
                {(workerSessions?.length ?? 0) <= 1 && (runModel || onSwitchRun) ? (
                  <div
                    className="comma-task-panel-row"
                    data-testid="task-panel-run-model"
                  >
                    {onSwitchRun ? (
                      // The model opens the picker that runs the Task on another one.
                      <button
                        aria-label={`${shownRunModel} · ${messages.task_run_switch()}`}
                        className="comma-task-panel-pill min-w-0"
                        data-interactive="true"
                        data-testid="task-panel-run-switch"
                        onClick={onSwitchRun}
                        title={messages.task_run_switch()}
                        type="button"
                      >
                        <span className="flex size-4 shrink-0 items-center justify-center">
                          <WorkerModelMark className="size-4" vendor={run.vendor} />
                        </span>
                        <span className="truncate">{shownRunModel}</span>
                      </button>
                    ) : (
                      <span className="comma-task-panel-pill min-w-0">
                        {/* The mark sits in the glyphs' 16px slot at their 16px optical
                            size, so it and its text line up with the row above. */}
                        <span className="flex size-4 shrink-0 items-center justify-center">
                          <WorkerModelMark className="size-4" vendor={run.vendor} />
                        </span>
                        <span className="truncate">{runModel}</span>
                      </span>
                    )}
                  </div>
                ) : null}
                {run.place.kind === "station" ? (
                  <TaskScreenRows device={run.place.deviceId} />
                ) : null}
                {run.place.kind === "sandbox" ? (
                  <CodingSandboxRows
                    coding={coding}
                    onOpenTerminal={onOpenCodingTerminal}
                    place={run.place}
                    shown={shown}
                    working={activityWorking}
                  />
                ) : null}
              </>
            ) : null}
            {browser && onOpenBrowser ? (
              <div className="comma-task-panel-row" data-testid="task-panel-browser">
                <button
                  aria-pressed={browser.open}
                  className="comma-task-panel-pill min-w-0"
                  data-interactive="true"
                  data-testid="task-panel-browser-button"
                  onClick={onOpenBrowser}
                  type="button"
                >
                  <GlobeIcon className="size-4 shrink-0 text-quaternary" />
                  <span className="truncate">{messages.chat_browser_open()}</span>
                </button>
              </div>
            ) : null}
          </section>
        ) : null}

        {loop ? (
          <TaskLoopSection loop={loop} onOpenTasksFilter={onOpenTasksFilter} />
        ) : null}

        {coding && run?.place.kind === "sandbox" && run.place.repo ? (
          // A coding Task's record stands in for its Activity: its steps come from the sandbox, not from milestones.
          // Keyed by the Task, so another Task's changes and record never show while this one's are read.
          <>
            <CodingRecordSections
              coding={coding}
              facts={run.facts}
              key={coding.taskId}
              place={run.place}
              working={activityWorking}
            >
              <CodingChangesSection
                coding={coding}
                facts={run.facts}
                onOpenChanges={onOpenCodingChanges}
                place={run.place}
                working={activityWorking}
              />
            </CodingRecordSections>
          </>
        ) : (
          <>
            {/* A sandbox Task with no coding record here (no repository, or no sandbox to read): the token use the server kept stands for it. */}
            {run?.place.kind === "sandbox" && run.facts?.usage ? (
              <CodingUsageSection usage={run.facts.usage} />
            ) : null}
            {activity ? (
              <TaskActivitySection
                activity={activity}
                onReadEarlier={onReadEarlierActivity}
                onRevealStep={onRevealActivityStep}
                working={
                  (bucket === "in_progress" || bucket === "loops") && activityWorking
                }
              />
            ) : null}
          </>
        )}
      </div>
    </aside>
  );
}
