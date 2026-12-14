import {
  formatDate,
  messages,
  taskActivityLabel,
  taskStatusBucketLabel,
  visibleTaskStatusBuckets,
  type CommaLocale,
  type VisibleTaskStatusBucket,
} from "@comma/i18n";
import { useCommaLocale } from "@comma/i18n/react";
import type { ReactNode } from "react";
import {
  ArchiveIcon,
  BubbleAlertIcon,
  CalendarIcon,
  CircleCheckIcon,
  CircleDashedIcon,
  CircleXIcon,
  ExclamationTriangleIcon,
  EyeIcon,
  InfinityIcon,
  LoaderIcon,
  PauseIcon,
} from "../icons";
import {
  TaskCard,
  TaskCardMeta,
  TaskProgressText,
  type TaskCardProps,
} from "../task-board";
import { useTaskProgress } from "./taskProgress";
import type { TaskStatusBucket } from "./taskStatus";

export type { TaskStatusBucket } from "./taskStatus";

export type TaskWorker = "codex" | "claude";

export const TASK_WORKERS: readonly TaskWorker[] = ["codex", "claude"];

export type TaskWorkspaceMessage = {
  content: string;
  id: string;
  role: string;
  roleLabel: string;
};

/** Why a Task in progress does not run: its Loop stopped, in words, and whether on an error. */
export type TaskLoopStop = { text: string; failed: boolean };

/** Standing state of an active or pending Loop Task while waiting between runs. */
export type TaskLoopStanding = {
  kind: "scheduled" | "event_triggered" | "pending" | "other";
  text: string;
  title?: string | undefined;
  nextRunText?: string | undefined;
};

export type TaskSummaryViewModel = {
  archiveVersion?: number | undefined;
  archiveAction?: import("./TaskArchiveMenu").TaskArchiveAction | undefined;
  closeAction?: import("./TaskArchiveMenu").TaskCloseAction | undefined;
  openExternalAction?: import("./TaskArchiveMenu").TaskOpenExternalAction | undefined;
  activityStatus: string;
  id: string;
  lastMessage?: TaskWorkspaceMessage | undefined;
  /** Latest Agent / Worker text preview shown on compact split-pane Inbox view rows. */
  latestAgentText?: string | undefined;
  /** Where the Task was asked for: a chat provider key, or `comma` for the client. */
  origin?: string | undefined;
  /**
   * Why the Task's Loop stopped, while the Task is in progress. A stopped
   * Loop does not change the Task's status, so without this the Task would
   * read as running while nothing runs.
   */
  loopStop?: TaskLoopStop | undefined;
  /**
   * Standing trigger or setup state of an active/pending Loop Task while
   * waiting between runs, so it shows its schedule/watch glyph instead of
   * spinning indefinitely.
   */
  loopStanding?: TaskLoopStanding | undefined;
  statusBucket: TaskStatusBucket;
  title: string;
  updatedAt: number;
  worker?: TaskWorker | undefined;
};

const TASK_STATUS_ICONS: Record<VisibleTaskStatusBucket, ReactNode> = {
  in_progress: <LoaderIcon className="text-sidebar-icon-secondary" />,
  needs_review: <BubbleAlertIcon className="text-yellow-500" />,
  done: <CircleCheckIcon className="text-fg-success-primary" />,
  cancelled: <CircleXIcon className="text-fg-error-primary" />,
  loops: <InfinityIcon className="text-sidebar-icon-secondary" />,
};

const RUNNING_TASK_STATUS_ICON = (
  <LoaderIcon className="comma-task-status-spin text-sidebar-icon-secondary" />
);

/** The filled pause glyph is drawn a size smaller, so it weighs the same as the outlined status glyphs. */
const PAUSED_TASK_STATUS_ICON = (
  <PauseIcon className="comma-task-status-paused text-fg-warning-primary" />
);

const LOOP_FAILED_TASK_STATUS_ICON = (
  <ExclamationTriangleIcon className="comma-task-status-loop-failed text-fg-error-primary" />
);

const LOOP_STANDING_TASK_STATUS_ICONS: Record<TaskLoopStanding["kind"], ReactNode> = {
  scheduled: (
    <CalendarIcon className="comma-task-status-loop-standing text-sidebar-icon-secondary" />
  ),
  event_triggered: (
    <EyeIcon className="comma-task-status-loop-standing text-sidebar-icon-secondary" />
  ),
  pending: (
    <CircleDashedIcon className="comma-task-status-loop-standing text-sidebar-icon-secondary" />
  ),
  other: (
    <InfinityIcon className="comma-task-status-loop-standing text-sidebar-icon-secondary" />
  ),
};

/** The board's columns, in the order of the statuses every client shows (the core's `taskOrder` sections). */
export const TASK_STATUS_COLUMNS: ReadonlyArray<{
  bucket: TaskStatusBucket;
  icon: ReactNode;
}> = visibleTaskStatusBuckets.map((bucket) => ({
  bucket,
  icon: TASK_STATUS_ICONS[bucket],
}));

function isActiveTaskBucket(bucket: TaskStatusBucket): boolean {
  return bucket === "in_progress" || bucket === "loops";
}

export function TaskSummaryCard({
  progress,
  task,
  ...props
}: Omit<TaskCardProps, "footer" | "icon" | "meta" | "title"> & {
  /**
   * What a running Task does now, such as its Worker's latest step, in place
   * of the status words. Ignored once the Task stops running. Without it, the
   * card reads its Task's entry in TaskProgressContext.
   */
  progress?: string | undefined;
  task: TaskSummaryViewModel;
}) {
  const locale = useCommaLocale();
  const followed = useTaskProgress(task.id);
  const liveProgress = progress ?? followed;
  const standing =
    isActiveTaskBucket(task.statusBucket) && !task.loopStop
      ? task.loopStanding
      : undefined;

  return (
    <TaskCard
      footer={standing?.nextRunText ?? taskUpdatedAtLabel(task.updatedAt, locale)}
      icon={taskStatusIcon(
        standing && liveProgress ? "in_progress" : task.statusBucket,
        {
          loopStop: task.loopStop,
          loopStanding: standing && !liveProgress ? standing : undefined,
        }
      )}
      meta={taskMeta(task, locale, liveProgress)}
      title={task.title}
      titleIdentity={task.id}
      {...props}
    />
  );
}

/** A Task without a status to show, such as one this person can no longer open, or a row about Tasks in general. */
export function taskNeutralIcon() {
  return <CircleDashedIcon className="text-sidebar-icon-secondary" />;
}

/**
 * A Task's status glyph. In progress, it turns where it reports a running Task, as on iOS and Android; a control
 * that only names the status (a board column, a filter) passes `spins: false` and stays still. A Task in progress
 * or in `loops` whose Loop stopped (`loopStop`) shows the pause glyph, or the error glyph when it stopped on an error: nothing runs.
 * An active or pending Loop waiting between runs (`loopStanding`) shows its static trigger glyph instead of spinning.
 */
export function taskStatusIcon(
  bucket: TaskStatusBucket,
  {
    spins = true,
    loopStop,
    loopStanding,
  }: {
    spins?: boolean;
    loopStop?: Pick<TaskLoopStop, "failed"> | undefined;
    loopStanding?: Pick<TaskLoopStanding, "kind"> | undefined;
  } = {}
) {
  if (bucket === "archived") return <ArchiveIcon />;
  if (isActiveTaskBucket(bucket) && loopStop)
    return loopStop.failed ? LOOP_FAILED_TASK_STATUS_ICON : PAUSED_TASK_STATUS_ICON;
  if (isActiveTaskBucket(bucket) && loopStanding)
    return LOOP_STANDING_TASK_STATUS_ICONS[loopStanding.kind];
  if (bucket === "in_progress" && spins) return RUNNING_TASK_STATUS_ICON;
  return (
    TASK_STATUS_COLUMNS.find((column) => column.bucket === bucket)?.icon ??
    TASK_STATUS_COLUMNS[0]!.icon
  );
}

/**
 * Progress-line copy for a task, shared by every surface that shows one (the
 * Task card, its inline hover preview, the home Tasks rail). Only a running
 * task has progress to report: needs-review/done/cancelled have stopped making it — the status icon already
 * carries where they landed — so callers render the line exactly when this
 * returns a string, and shimmer it because it only exists while work runs.
 */
export function taskProgressLabel(
  task: TaskSummaryViewModel,
  locale: CommaLocale
): string | undefined {
  if (!isActiveTaskBucket(task.statusBucket)) return undefined;
  // An idle activity still means running — the worker just has nothing new to
  // report this second — so the line falls back to the status instead of
  // vanishing and making a live task look inert.
  return (
    task.lastMessage?.content ||
    taskActivityLabel(task.activityStatus, locale) ||
    taskStatusLabel(task.statusBucket, locale)
  );
}

function taskMeta(
  task: TaskSummaryViewModel,
  locale: CommaLocale,
  override: string | undefined
) {
  if (isActiveTaskBucket(task.statusBucket) && task.loopStop)
    return (
      <TaskCardMeta>
        <TaskProgressText>{task.loopStop.text}</TaskProgressText>
      </TaskCardMeta>
    );
  if (isActiveTaskBucket(task.statusBucket) && task.loopStanding && !override)
    return (
      <TaskCardMeta>
        <TaskProgressText title={task.loopStanding.title}>
          {task.loopStanding.text}
        </TaskProgressText>
      </TaskCardMeta>
    );
  const label = taskProgressLabel(task, locale);
  if (!label) return undefined;
  // A Worker's step comes live from its own Session.
  const progress = override || label;
  return (
    <TaskCardMeta>
      <TaskProgressText className="comma-shiny-text">{progress}</TaskProgressText>
    </TaskCardMeta>
  );
}

export function taskStatusLabel(bucket: TaskStatusBucket, locale: CommaLocale): string {
  return taskStatusBucketLabel(bucket, locale);
}

export function taskShortDateLabel(
  timestamp: number,
  locale: CommaLocale
): string | undefined {
  if (!timestamp) return undefined;
  const milliseconds = timestamp < 10_000_000_000 ? timestamp * 1_000 : timestamp;
  return formatDate(milliseconds, locale, {
    month: "short",
    day: "numeric",
  });
}

export function taskUpdatedAtLabel(timestamp: number, locale: CommaLocale): string {
  const date = taskShortDateLabel(timestamp, locale);
  if (!date) {
    return messages.tasks_updated_recently(undefined, { locale });
  }
  return messages.tasks_updated_date({ date }, { locale });
}
