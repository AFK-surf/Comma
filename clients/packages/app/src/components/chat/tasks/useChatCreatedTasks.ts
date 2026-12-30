import { taskStatusFailed } from "@comma/i18n";
import { useTaskSummaries } from "../../tasks/useTaskArchive";
import { useTopicSelect, type ProductInboxListResult } from "@comma/core-client";
import {
  taskStatusBucket,
  type TaskLoopStanding,
  type TaskLoopStop,
  type TaskStatusBucket,
} from "@comma/ui/components/task-workspace";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { useEffect, useMemo, useRef } from "react";
import {
  taskLoopStanding,
  taskLoopStop,
  taskLoopZoneClock,
} from "../../tasks/taskLoopLabels";
import {
  taskReviewNeedsAttention,
  useTaskReviewSeenMarksOf,
} from "../../tasks/taskReviewAttention";
import { useHeldWhileDisabled } from "../../useHeldWhileDisabled";
import { useDismissedPanelTasks } from "./chatTaskPanelDismissals";
import type { ChatMessage } from "@comma/core/chat";
import {
  asksRouter,
  conversationMessageTurnKey,
  resolveTaskRef,
  type TaskRef,
} from "@comma/core/chat";

export type ChatCreatedTask = TaskRef & {
  /**
   * The canonical version an archive request must name. Present only while
   * the server allows archiving, so it doubles as the row's "can archive".
   */
  archiveVersion: number | undefined;
  /** Message that announced the task; the reveal highlights it. */
  messageId: string | undefined;
  /** Needs review and unseen since it last updated; drives the blue dot. */
  needsAttention: boolean;
  /** Set when this Task's primary deliverable is generating or editing an image. */
  imageGeneration?: boolean | undefined;
  /** Set when this Task published a Mini App (Mini Apps never deliver inline image attachments). */
  miniApp?: boolean | undefined;
  /**
   * The turn of the person's last request to the Router before the task was
   * announced; a Quick Chat's own task has the Quick Chat's turn. The reply
   * slot's wait reads it.
   */
  requestTurnKey?: string | undefined;
  /** Why the Task does not run while in progress: its Loop stopped. */
  loopStop: TaskLoopStop | undefined;
  /** Standing trigger or setup state while an active/pending Loop waits between runs. */
  loopStanding?: TaskLoopStanding | undefined;
  statusBucket: TaskStatusBucket;
  /** The Task waits for its person (`escalated`), e.g. on a question its Worker asked. */
  needsInput: boolean;
  title: string;
  /** Turn that announced the task; undefined for agent-only leading turns. */
  turnKey: string | undefined;
  /**
   * When the Task's latest run started (`run_started_at`, Unix milliseconds)
   * as this chat knows it; 0 for a Task from before the server kept it. A
   * Dismiss acknowledges this run.
   */
  version: number;
};

const NO_TASKS: readonly ChatCreatedTask[] = [];

type CreatedTaskRef = {
  conversationId: string;
  groupId: string | undefined;
  messageId: string | undefined;
  requestTurnKey: string | undefined;
  title: string | undefined;
  turnKey: string | undefined;
  updatedAt: number | undefined;
};

/**
 * Tasks created in this conversation, in transcript order: the core names
 * each message's (`ChatMessage.createdTasks`). An agent's message and a
 * person's Quick Chat announce Tasks; a person's `comma:task` mention is
 * none. A Quick Chat Task belongs to its own turn, and a Task the agent
 * announces after a Quick Chat still answers the request before it. Status is
 * overlaid from the live ProductInbox projection so the panel tracks
 * lifecycle changes without polling. Unconfirmed references stay hidden;
 * message snapshots are never authoritative lifecycle facts.
 *
 * A Task that ended without anything for its person to see (done or
 * cancelled) or was archived leaves the panel by itself, and docks again when
 * it runs again. A running Task, one that waits for review or input, and one
 * that failed dock.
 *
 * Settled Tasks acknowledged through "Reveal in Chat" or "Dismiss" are
 * filtered out until they run again: a running task always shows, and one
 * whose latest run started after the run acknowledged shows again. A rename,
 * a label or a review acceptance starts no run, so it does not bring a row
 * back. Nothing lifts an acknowledgement, so a device that never saw the task
 * run cannot keep its next result hidden.
 *
 * The list is derived only when one of its sources changes, and a task whose
 * facts did not change keeps its object. A long-lived conversation docks every
 * task it ever announced, so one task moving on must cost one row, not a
 * re-render of the list.
 */
export function useChatCreatedTasks({
  groupId,
  messages,
  workspaceReview,
}: {
  groupId: string;
  messages: readonly ChatMessage[];
  /**
   * When set (Home Router Chat), also dock workspace-wide `needs_review` Tasks
   * (including Station/Code Tasks) not announced in this chat's transcript.
   */
  workspaceReview?:
    | {
        enabled: boolean;
        workspaceId: string;
      }
    | undefined;
}): readonly ChatCreatedTask[] {
  const createdRefs = useMemo(() => {
    const seen = new Set<string>();
    const refs: CreatedTaskRef[] = [];
    // Every turn is a person's request to the Router, their Quick Chat included.
    let requestTurnKey: string | undefined;
    for (const message of messages) {
      if (asksRouter(message)) requestTurnKey = conversationMessageTurnKey(message);
      for (const task of message.createdTasks ?? []) {
        if (seen.has(task.conversationId)) continue;
        seen.add(task.conversationId);
        refs.push({
          conversationId: task.conversationId,
          groupId: task.groupId,
          messageId: message.messageId,
          requestTurnKey,
          title: task.title,
          turnKey: requestTurnKey,
          updatedAt: task.updatedAt,
        });
      }
    }
    return refs;
  }, [messages]);

  const createdIds = useMemo(
    () => createdRefs.map((ref) => ref.conversationId),
    [createdRefs]
  );
  const createdIdSet = useMemo(() => new Set(createdIds), [createdIds]);
  // The rows and marks of the Tasks this conversation created, from the live
  // projection and the reader's marks: a change to any other Task renders
  // nothing here.
  const projectedTasks = useProjectedTasks(groupId, createdRefs);
  const workspaceReviewItems = useWorkspaceReviewItems(
    workspaceReview?.workspaceId ?? "",
    workspaceReview?.enabled ?? false,
    createdIdSet
  );
  const reviewTrackIds = useMemo(
    () =>
      workspaceReviewItems.length === 0
        ? createdIds
        : [...createdIds, ...workspaceReviewItems.map((item) => item.conversationId)],
    [createdIds, workspaceReviewItems]
  );
  const seenReviewMarks = useTaskReviewSeenMarksOf(reviewTrackIds);
  const dismissed = useDismissedPanelTasks(reviewTrackIds);

  // The core asks the summary lane for the Tasks the list has no version of,
  // and says which facts are newer: the list's or the summary's.
  const summaries = useTaskSummaries(groupId, createdIds);
  const commaMessages = useCommaMessages();
  const locale = useCommaLocale();

  const previousRef = useRef(NO_TASKS);
  const visible = useMemo(() => {
    if (createdRefs.length === 0 && workspaceReviewItems.length === 0) return NO_TASKS;
    const previous = previousRef.current;
    let previousById: Map<string, ChatCreatedTask> | undefined;
    const loopClock = taskLoopZoneClock();
    const next: ChatCreatedTask[] = [];
    const reuseOrMake = (candidate: ChatCreatedTask) => {
      let before = previous[next.length];
      if (before?.conversationId !== candidate.conversationId) {
        previousById ??= new Map(previous.map((task) => [task.conversationId, task]));
        before = previousById.get(candidate.conversationId);
      }
      next.push(
        before &&
          before.archiveVersion === candidate.archiveVersion &&
          before.groupId === candidate.groupId &&
          before.messageId === candidate.messageId &&
          before.needsAttention === candidate.needsAttention &&
          before.loopStop?.text === candidate.loopStop?.text &&
          before.loopStop?.failed === candidate.loopStop?.failed &&
          before.loopStanding?.kind === candidate.loopStanding?.kind &&
          before.loopStanding?.text === candidate.loopStanding?.text &&
          before.loopStanding?.title === candidate.loopStanding?.title &&
          before.loopStanding?.nextRunText === candidate.loopStanding?.nextRunText &&
          before.requestTurnKey === candidate.requestTurnKey &&
          before.statusBucket === candidate.statusBucket &&
          before.needsInput === candidate.needsInput &&
          before.imageGeneration === candidate.imageGeneration &&
          before.miniApp === candidate.miniApp &&
          before.title === candidate.title &&
          before.turnKey === candidate.turnKey &&
          before.version === candidate.version
          ? before
          : candidate
      );
    };
    for (const ref of createdRefs) {
      const projected = projectedTasks.get(ref.conversationId);
      const known = summaries.get(ref.conversationId);
      if (!known && !projected) continue;
      const status = known?.status ?? projected!.status;
      const loop = known?.loop ?? projected?.loop;
      const statusBucket = taskStatusBucket(status, {
        loopState: loop?.state,
      });
      // A done, cancelled or archived Task leaves the panel by itself: nothing
      // is left to follow or review. A failure stays until it is acknowledged.
      if (
        statusBucket === "archived" ||
        statusBucket === "done" ||
        (statusBucket === "cancelled" && !taskStatusFailed(status))
      ) {
        continue;
      }
      const needsInput = status === "escalated";
      const loopStop = taskLoopStop(statusBucket, loop, commaMessages);
      const loopStanding = taskLoopStanding(
        statusBucket,
        loop,
        commaMessages,
        locale,
        loopClock
      );
      const updatedAt = projected?.updatedAt ?? ref.updatedAt ?? 0;
      const version = Math.max(
        known?.run_started_at ?? 0,
        projected?.runStartedAt ?? 0
      );
      // Settled and acknowledged at this run or a later one via "Reveal in
      // Chat" or "Dismiss": stays cleared. A running or standing Loop task always docks.
      if (
        statusBucket !== "in_progress" &&
        statusBucket !== "loops" &&
        (dismissed.get(ref.conversationId) ?? -1) >= version
      ) {
        continue;
      }
      // The same facts give the status, the title and the archive precondition.
      // Facts the core no longer confirms come without archive permission.
      const archiveVersion = known
        ? known.archive_availability?.allowed
          ? known.updated_at
          : undefined
        : projected?.archiveAvailability?.allowed
          ? projected.archiveVersion
          : undefined;
      const needsAttention =
        statusBucket === "needs_review" &&
        taskReviewNeedsAttention(seenReviewMarks, ref.conversationId, updatedAt);
      const title = known?.title ?? projected?.title ?? ref.title ?? "";
      const hasMiniApp = Boolean(known?.mini_app ?? projected?.miniApp);
      const imageGeneration =
        !hasMiniApp &&
        (known?.image_generation === true || projected?.imageGeneration === true)
          ? true
          : undefined;
      const taskRef = resolveTaskRef(
        { ...ref, groupId: known?.group_id ?? projected?.groupId ?? ref.groupId },
        groupId
      );
      reuseOrMake({
        archiveVersion,
        ...taskRef,
        messageId: ref.messageId,
        needsAttention,
        ...(imageGeneration ? { imageGeneration } : {}),
        ...(hasMiniApp ? { miniApp: true } : {}),
        loopStop,
        ...(loopStanding === undefined ? {} : { loopStanding }),
        requestTurnKey: ref.requestTurnKey,
        statusBucket,
        needsInput,
        title,
        turnKey: ref.turnKey,
        version,
      });
    }
    for (const item of workspaceReviewItems) {
      const status = item.status;
      const loop = item.loop;
      const statusBucket = taskStatusBucket(status, {
        loopState: loop?.state,
      });
      if (statusBucket !== "needs_review") continue;
      const needsInput = status === "escalated";
      const loopStop = taskLoopStop(statusBucket, loop, commaMessages);
      const loopStanding = taskLoopStanding(
        statusBucket,
        loop,
        commaMessages,
        locale,
        loopClock
      );
      const updatedAt = item.updatedAt ?? 0;
      const version =
        item.runStartedAt ?? (item.source === "station.chat" ? updatedAt : 0);
      if ((dismissed.get(item.conversationId) ?? -1) >= version) {
        continue;
      }
      const archiveVersion =
        item.source === "station.chat"
          ? !item.unsupported?.includes("archive")
            ? item.archiveVersion
            : undefined
          : item.archiveAvailability?.allowed
            ? item.archiveVersion
            : undefined;
      const needsAttention = taskReviewNeedsAttention(
        seenReviewMarks,
        item.conversationId,
        updatedAt
      );
      const title = item.title ?? "";
      const taskRef = resolveTaskRef(
        { conversationId: item.conversationId, groupId: item.groupId },
        groupId
      );
      reuseOrMake({
        archiveVersion,
        ...taskRef,
        messageId: undefined,
        needsAttention,
        loopStop,
        ...(loopStanding === undefined ? {} : { loopStanding }),
        requestTurnKey: undefined,
        statusBucket,
        needsInput,
        title,
        turnKey: undefined,
        version,
      });
    }
    const unchanged =
      next.length === previous.length &&
      next.every((task, index) => task === previous[index]);
    return unchanged ? previous : next;
  }, [
    commaMessages,
    createdRefs,
    dismissed,
    groupId,
    locale,
    projectedTasks,
    seenReviewMarks,
    summaries,
    workspaceReviewItems,
  ]);
  useEffect(() => {
    previousRef.current = visible;
  }, [visible]);

  return visible;
}

type ProjectedTask = ProductInboxListResult["items"][number];
const NO_PROJECTED_TASKS: ReadonlyMap<string, ProjectedTask> = new Map();
const NO_PROJECTED_LIST: readonly ProjectedTask[] = [];

/**
 * Workspace-wide `needs_review` Tasks (including Station/Code Tasks) not
 * already announced in this chat's transcript. Held while Home is hidden so
 * switching pages does not drop or rebuild the dock.
 */
function useWorkspaceReviewItems(
  workspaceId: string,
  enabled: boolean,
  createdIdSet: ReadonlySet<string>
): readonly ProjectedTask[] {
  const last = useRef(NO_PROJECTED_LIST);
  const selected = useTopicSelect(
    enabled && workspaceId
      ? ({ topic: "tasks", workspace: workspaceId, hosted: "1" } as const)
      : null,
    (value) => {
      if (!enabled || !workspaceId || !value) return NO_PROJECTED_LIST;
      if (value.activeWorkspaceId && value.activeWorkspaceId !== workspaceId) {
        return NO_PROJECTED_LIST;
      }
      const seen = new Set<string>();
      const rows: ProjectedTask[] = [];
      for (const item of value.items) {
        if (item.kind !== "agent_task") continue;
        if (createdIdSet.has(item.conversationId) || seen.has(item.conversationId)) {
          continue;
        }
        if (
          taskStatusBucket(item.status, { loopState: item.loop?.state }) !==
          "needs_review"
        ) {
          continue;
        }
        seen.add(item.conversationId);
        rows.push(item);
      }
      const previous = last.current;
      const same =
        rows.length === previous.length &&
        rows.every((row, index) => previous[index] === row);
      if (!same) last.current = rows.length === 0 ? NO_PROJECTED_LIST : rows;
      return last.current;
    }
  );
  return useHeldWhileDisabled(enabled, selected);
}

/**
 * The focused list's row of each of `ids` in the Group, by id. The map stays the
 * same object until one of those rows changes (the core keeps an unchanged row's
 * object), so the list's other changes render nothing.
 */
function useProjectedTasks(
  groupId: string,
  refs: readonly CreatedTaskRef[]
): ReadonlyMap<string, ProjectedTask> {
  const last = useRef(NO_PROJECTED_TASKS);
  return useTopicSelect({ topic: "tasks", workspace: "" }, (value) => {
    if (refs.length === 0) return NO_PROJECTED_TASKS;
    const expectedGroupById = new Map(
      refs.map(
        (ref) => [ref.conversationId, resolveTaskRef(ref, groupId).groupId] as const
      )
    );
    const rows = new Map<string, ProjectedTask>();
    for (const item of value?.items ?? []) {
      const expectedGroup = expectedGroupById.get(item.conversationId);
      if (
        expectedGroup !== undefined &&
        (item.groupId === expectedGroup ||
          (expectedGroup === groupId && Boolean(item.together?.length))) &&
        !rows.has(item.conversationId)
      ) {
        rows.set(item.conversationId, item);
      }
    }
    const previous = last.current;
    const same =
      rows.size === previous.size &&
      [...rows].every(([id, row]) => previous.get(id) === row);
    if (!same) last.current = rows;
    return last.current;
  });
}
