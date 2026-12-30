import type { TaskStatusBucket } from "@comma/i18n";
import {
  asksRouter,
  conversationMessageTurnKey,
  resolveTaskRef,
  type TaskRef,
  type ChatMessage,
  type ChatParticipantStatus,
} from "@comma/core/chat";

/**
 * A chat surface follows at most this many Task Participant feeds. Each feed is
 * one long-poll request, so a Router with many Tasks costs two requests, not
 * one per Task.
 */
export const MAX_FOCUS_TASK_FEEDS = 2;

/**
 * - `following`: the Router answers input from these Tasks, such as Worker reports.
 * - `waiting`: the Router waits on these running Tasks: the ones the current turn
 *   delegated, else every running Task this chat created.
 * - `working`: the Router is idle, and Workers run Tasks that this chat created.
 */
export type ActivityFocusMode = "following" | "waiting" | "working";

export type ActivityFocusTaskRef = {
  conversationId: string;
  groupId?: string | undefined;
  statusBucket?: TaskStatusBucket | undefined;
  title?: string | undefined;
  /** True when this Task's primary deliverable is generating or editing an image. */
  imageGeneration?: boolean | undefined;
  /** True when this Task published a Mini App. */
  miniApp?: boolean | undefined;
  /**
   * The turn of the person's last request to the Router before this chat
   * announced the Task, when there was one. A Quick Chat's own Task has the
   * Quick Chat's turn: the Quick Chat is the request it answers.
   */
  requestTurnKey?: string | undefined;
  updatedAt?: number | undefined;
};

export type ActivityFocusTarget = {
  mode: ActivityFocusMode;
  /** Every Task the state names, in display order. */
  tasks: readonly ActivityFocusTaskRef[];
};

export type ActivityFocusWorker = {
  /** Stable avatar identity: the public actor ID, else the Participant ID. */
  avatarId: string;
  name: string;
  participantId: string;
  /** Working now. A waiting or stopped Worker is not active. */
  active: boolean;
  /** Stopped with an error: the Router still waits, but nobody works on the Task. */
  failed?: boolean | undefined;
  /** The maker of the model it runs (`comma` for Comma's own), whose mark stands for it. */
  vendor?: string | undefined;
  /** The canonical tool the Worker is actively executing (e.g. `image.generate`), when active. */
  toolName?: string | undefined;
};

export type ActivityFocusTask = ActivityFocusTaskRef &
  TaskRef & {
    /** `null`: the Task's feed answered and has no Worker. Absent: not known yet. */
    worker?: ActivityFocusWorker | null | undefined;
  };

export type ActivityFocus = {
  groupId: string;
  mode: ActivityFocusMode;
  tasks: readonly ActivityFocusTask[];
};

/** A Task that ended or was archived: nothing works on it any more. */
function isEndedTaskStatus(statusBucket: TaskStatusBucket | undefined): boolean {
  return (
    statusBucket === "done" ||
    statusBucket === "cancelled" ||
    statusBucket === "archived"
  );
}

/** The turn the Router answers: the person's last message to it, a Quick Chat included. */
export function focusTurnKey(messages: readonly ChatMessage[]): string | undefined {
  const request = messages.findLast(asksRouter);
  return request && conversationMessageTurnKey(request);
}

/**
 * What the chat's reply slot can say about Task work, from facts the surface
 * already has: the Router's canonical status and the Tasks this chat created.
 * It never infers a Task from timing. A Task that ended (done, cancelled) or
 * was archived is never followed: its stale id in `workingConversationIds`
 * neither names the work nor takes a feed.
 */
export function selectActivityFocusTarget({
  createdTasks,
  currentTurnKey,
  participantStatus,
  resolvedTasks,
}: {
  createdTasks: readonly ActivityFocusTaskRef[];
  currentTurnKey: string | undefined;
  participantStatus: ChatParticipantStatus | undefined;
  /** Facts of Tasks this chat did not create, as the core knows them. */
  resolvedTasks?:
    | ReadonlyMap<
        string,
        Omit<ActivityFocusTaskRef, "conversationId" | "requestTurnKey">
      >
    | undefined;
}): ActivityFocusTarget | undefined {
  const running = createdTasks.filter((task) => task.statusBucket === "in_progress");
  if (participantStatus?.state === "active" && participantStatus.loopWake !== true) {
    const ids = participantStatus.workingConversationIds;
    if (ids?.length) {
      const known = new Map(createdTasks.map((task) => [task.conversationId, task]));
      const following: ActivityFocusTaskRef[] = [];
      for (const id of ids) {
        const task = known.get(id);
        const resolved = resolvedTasks?.get(id);
        if (isEndedTaskStatus(task?.statusBucket ?? resolved?.statusBucket)) continue;
        following.push(task ?? { conversationId: id, ...resolved });
      }
      if (following.length) return { mode: "following", tasks: following };
    }
    if (participantStatus.waiting) {
      // The Router's Session takes part in every Task it delegated, so a
      // report from any running Task ends the wait. The Tasks the current
      // turn delegated come first; after a follow-up message, such as a
      // question about progress, the wait is still on the earlier ones.
      const ofTurn =
        currentTurnKey === undefined
          ? []
          : running.filter((task) => task.requestTurnKey === currentTurnKey);
      return {
        mode: "waiting",
        tasks: ofTurn.length ? ofTurn : running,
      };
    }
    return undefined;
  }
  // An error notice owns the slot; a Loop wake is the Router's own background
  // work. Otherwise an idle Router leaves the slot to its running Tasks.
  if (participantStatus?.state === "error") return undefined;
  return running.length
    ? { mode: "working", tasks: running.slice(-MAX_FOCUS_TASK_FEEDS) }
    : undefined;
}

/** The Tasks whose Participant feeds the surface follows. */
export function focusFeedIds(target: ActivityFocusTarget | undefined): string[] {
  return (target?.tasks ?? [])
    .slice(0, MAX_FOCUS_TASK_FEEDS)
    .map((task) => task.conversationId);
}

/**
 * Join a target with resolved titles and followed Workers, without Tasks that
 * ended or were archived. A `following` state with none left says nothing. A `working` state
 * shows only Tasks whose Worker works now: an idle Router with a waiting or
 * stopped Worker leaves the slot empty.
 */
export function resolveActivityFocus(
  target: ActivityFocusTarget | undefined,
  facts: {
    groupId: string;
    titles: ReadonlyMap<
      string,
      Omit<ActivityFocusTaskRef, "conversationId" | "requestTurnKey">
    >;
    workers: ReadonlyMap<string, ActivityFocusWorker | null>;
  }
): ActivityFocus | undefined {
  if (!target) return undefined;
  const tasks = target.tasks
    .map((task): ActivityFocusTask => {
      const known = facts.titles.get(task.conversationId);
      return {
        ...task,
        ...resolveTaskRef(
          { ...task, groupId: task.groupId ?? known?.groupId },
          facts.groupId
        ),
        statusBucket: task.statusBucket ?? known?.statusBucket,
        imageGeneration: task.imageGeneration ?? known?.imageGeneration,
        miniApp: task.miniApp ?? known?.miniApp,
        title: task.title || known?.title || undefined,
        updatedAt: task.updatedAt ?? known?.updatedAt,
        worker: facts.workers.get(task.conversationId),
      };
    })
    .filter((task) => !isEndedTaskStatus(task.statusBucket));
  if (target.mode === "following" && !tasks.length) return undefined;
  if (target.mode !== "working")
    return { groupId: facts.groupId, mode: target.mode, tasks };
  const working = tasks.filter((task) => task.worker?.active === true);
  return working.length
    ? { groupId: facts.groupId, mode: "working", tasks: working }
    : undefined;
}
