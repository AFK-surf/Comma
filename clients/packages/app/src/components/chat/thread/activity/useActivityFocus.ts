import { taskStatusBucket } from "@comma/i18n";
import { uiClock } from "@comma/ui/clock";
import { useEffect, useMemo, useState } from "react";
import { useTopic } from "@comma/core-client";
import { useTaskSummariesState } from "../../../tasks/useTaskArchive";
import { resolveTaskRef, type TaskRef } from "@comma/core/chat";
import type {
  ChatMediaKind,
  ChatMessage,
  ChatParticipantStatus,
} from "@comma/core/chat";
import type { ChatCreatedTask } from "../../tasks/useChatCreatedTasks";
import {
  focusTurnKey,
  MAX_FOCUS_TASK_FEEDS,
  resolveActivityFocus,
  selectActivityFocusTarget,
  type ActivityFocus,
  type ActivityFocusTask,
  type ActivityFocusTaskRef,
  type ActivityFocusWorker,
} from "./activityFocus";
import {
  CHAT_MEDIA_KINDS,
  generatedMediaKindOf,
  NO_GENERATORS,
  type DelegatedMedia,
} from "./chatMediaGeneration";

const NO_IDS: readonly string[] = [];
const NO_WORKERS: ReadonlyMap<string, ActivityFocusWorker | null> = new Map();

/**
 * What the reply slot can say about Task work in a chat (Home).
 * Task conversations show their own Participants instead, so they pass
 * `enabled: false` and open no feeds.
 */
export function useActivityFocus({
  createdTasks,
  enabled,
  groupId,
  messages,
  participantStatus,
}: {
  /** The Tasks this chat created (`useChatCreatedTasks`); none while not `enabled`. */
  createdTasks: readonly ChatCreatedTask[];
  enabled: boolean;
  groupId: string;
  messages: readonly ChatMessage[];
  participantStatus: ChatParticipantStatus | undefined;
}): ActivityFocus | undefined {
  const currentTurnKey = useMemo(() => focusTurnKey(messages), [messages]);
  // Tasks the Router follows are often outside this chat's own references.
  // Their status is read before the target, so a Task that ended is never
  // followed and never takes one of the feeds.
  const followingIds = useMemo(() => {
    const ids =
      enabled &&
      participantStatus?.state === "active" &&
      participantStatus.loopWake !== true
        ? participantStatus.workingConversationIds
        : undefined;
    if (!ids?.length) return NO_IDS;
    const named = new Set(
      createdTasks.filter((task) => task.title).map((task) => task.conversationId)
    );
    return ids.filter((id) => !named.has(id));
  }, [createdTasks, enabled, participantStatus]);
  const { titles, settled } = useTaskTitles(groupId, followingIds);
  const target = useMemo(
    () =>
      enabled
        ? selectActivityFocusTarget({
            createdTasks,
            currentTurnKey,
            participantStatus,
            resolvedTasks: titles,
          })
        : undefined,
    [createdTasks, currentTurnKey, enabled, participantStatus, titles]
  );
  // Until the core says how the followed Tasks stand, follow only the feeds of
  // Tasks known to run: a Task that ended never takes one. Each Task's feed
  // runs on its own Group so isolated-group Collaborative Tasks never poll Home.
  const feedTasks = useMemo(() => {
    const tasks =
      target && !settled
        ? target.tasks.filter((task) => task.statusBucket)
        : (target?.tasks ?? []);
    return tasks.slice(0, MAX_FOCUS_TASK_FEEDS).map((task) =>
      resolveTaskRef(
        {
          ...task,
          groupId: task.groupId ?? titles.get(task.conversationId)?.groupId,
        },
        groupId
      )
    );
  }, [groupId, settled, target, titles]);
  const workers = useGroupedTaskParticipantFeeds(feedTasks);
  const focus = useMemo(
    () => resolveActivityFocus(target, { groupId, titles, workers }),
    [groupId, target, titles, workers]
  );
  // Status events arrive often. Keep one object while the focus is the same.
  const signature = JSON.stringify(focus ?? null);
  return (
    useMemo(() => JSON.parse(signature) as ActivityFocus | null, [signature]) ??
    undefined
  );
}

/**
 * Titles and status for Tasks that this chat did not reference, as the core
 * knows them: the list's facts, else the account's summary lane. `settled`:
 * the core answered for every id.
 */
function useTaskTitles(
  groupId: string,
  ids: readonly string[]
): {
  titles: ReadonlyMap<
    string,
    Omit<ActivityFocusTaskRef, "conversationId" | "requestTurnKey">
  >;
  settled: boolean;
} {
  const { summaries, settled } = useTaskSummariesState(groupId, ids);
  const titles = useMemo(() => {
    const known = new Map<
      string,
      Omit<ActivityFocusTaskRef, "conversationId" | "requestTurnKey">
    >();
    for (const id of ids) {
      const summary = summaries.get(id);
      // A Task without a title still says whether it ended.
      if (summary)
        known.set(id, {
          ...(summary.group_id && summary.group_id !== groupId
            ? { groupId: summary.group_id }
            : {}),
          statusBucket: taskStatusBucket(summary.status, {
            loopState: summary.loop?.state,
          }),
          ...(summary.image_generation === true && !summary.mini_app
            ? { imageGeneration: true }
            : {}),
          ...(summary.title ? { title: summary.title } : {}),
        });
    }
    return known;
  }, [groupId, ids, summaries]);
  return { titles, settled };
}

function useGroupedTaskParticipantFeeds(
  tasks: readonly TaskRef[]
): ReadonlyMap<string, ActivityFocusWorker | null> {
  // MAX_FOCUS_TASK_FEEDS is 2, so focused Tasks span at most two Groups.
  const groups = useMemo(() => {
    const byGroup = new Map<string, string[]>();
    for (const task of tasks) {
      if (!task.groupId) continue;
      const list = byGroup.get(task.groupId);
      if (list) list.push(task.conversationId);
      else byGroup.set(task.groupId, [task.conversationId]);
    }
    return [...byGroup.entries()].map(([group, ids]) => ({
      group,
      ids: ids.join(","),
    }));
  }, [tasks]);
  const first = groups[0];
  const second = groups[1];
  const firstValue = useTopic(
    first && first.ids
      ? { topic: "taskWorkers", group: first.group, ids: first.ids }
      : null,
    { lingerMs: 0 }
  ).value;
  const secondValue = useTopic(
    second && second.ids
      ? { topic: "taskWorkers", group: second.group, ids: second.ids }
      : null,
    { lingerMs: 0 }
  ).value;
  return useMemo(() => {
    if (!firstValue && !secondValue) return NO_WORKERS;
    const merged = new Map<string, ActivityFocusWorker | null>();
    if (firstValue) {
      for (const [id, worker] of Object.entries(firstValue)) merged.set(id, worker);
    }
    if (secondValue) {
      for (const [id, worker] of Object.entries(secondValue)) merged.set(id, worker);
    }
    return merged;
  }, [firstValue, secondValue]);
}

/**
 * The bound Worker of at most MAX_FOCUS_TASK_FEEDS Tasks, from the same Task
 * Participant feed that a Task view uses, as the core follows it. The core
 * keeps the last snapshot through reconnects; a Task that leaves the focus
 * closes its feed.
 */
export function useTaskParticipantFeeds(
  groupId: string,
  ids: readonly string[]
): ReadonlyMap<string, ActivityFocusWorker | null> {
  const key = ids.slice(0, MAX_FOCUS_TASK_FEEDS).join(",");
  const { value } = useTopic(
    groupId && key ? { topic: "taskWorkers", group: groupId, ids: key } : null,
    { lingerMs: 0 }
  );
  return useMemo(() => (value ? new Map(Object.entries(value)) : NO_WORKERS), [value]);
}

/** How long a Task that is ready may wait for the Router to wake and deliver it. */
const DELIVERY_GRACE_MS = 15_000;
/** How long a Worker may take from the medium it made to a Task that is ready; the others wait along. */
const WRAP_UP_GRACE_MS = 60_000;

const NO_DELEGATED_MEDIA: DelegatedMedia = {
  generators: NO_GENERATORS,
  handingOff: new Set(),
};

/**
 * The media that this turn's Tasks make for the chat. A Task says so with the
 * tool its Worker runs now; one made for an image says it from its start
 * (`imageGeneration`). What a Task made stays awaited through its handoff: a
 * short while after its tool ends, and until the Router, awake, delivers it.
 */
export function useDelegatedMediaGeneration({
  createdTasks,
  enabled,
  groupId,
  messages,
  participantStatus,
  activityFocus,
}: {
  createdTasks: readonly ChatCreatedTask[];
  enabled: boolean;
  groupId: string;
  messages: readonly ChatMessage[];
  participantStatus: ChatParticipantStatus | undefined;
  activityFocus: ActivityFocus | undefined;
}): DelegatedMedia {
  const focusTasks = enabled ? activityFocus?.tasks : undefined;
  const focusIds = useMemo(
    () => focusTasks?.map((task) => task.conversationId) ?? NO_IDS,
    [focusTasks]
  );
  const { summaries } = useTaskSummariesState(groupId, focusIds);
  const turnKey = useMemo(
    () => (enabled ? focusTurnKey(messages) : undefined),
    [enabled, messages]
  );

  // What each Task was seen making in a turn: a tool that ended says nothing. A
  // render only adds, so one that React throws away takes nothing from the next.
  const [made] = useState(() => new Set<string>());
  useEffect(() => {
    for (const key of made) if (!key.startsWith(`${turnKey} `)) made.delete(key);
  }, [made, turnKey]);

  const { generators, handoffs } = useMemo(() => {
    const making: Partial<Record<ChatMediaKind, string[]>> = {};
    const ended: string[] = [];
    const turnOf = new Map(
      createdTasks.map((task) => [task.conversationId, task.requestTurnKey])
    );
    const follow = (
      task: ActivityFocusTaskRef,
      worker?: ActivityFocusTask["worker"]
    ) => {
      const id = task.conversationId;
      if (summaries.get(id)?.mini_app) return;
      const running = worker?.active
        ? generatedMediaKindOf(worker.toolName)
        : undefined;
      for (const kind of CHAT_MEDIA_KINDS) {
        const key = `${kind}:${id}`;
        const meant = kind === "image" && task.imageGeneration === true;
        if (running === kind || (meant && task.statusBucket === "in_progress")) {
          made.add(`${turnKey} ${key}`);
          const keys = (making[kind] ??= []);
          if (!keys.includes(`task:${id}`)) keys.push(`task:${id}`);
        } else if (
          made.has(`${turnKey} ${key}`) &&
          (task.statusBucket === "in_progress" ||
            task.statusBucket === "needs_review") &&
          !ended.some((handoff) => handoff.startsWith(`${key}:`))
        ) {
          ended.push(`${key}:${task.statusBucket}`);
        }
      }
    };
    // The focus knows the Worker, so it speaks first for a Task both name.
    for (const task of focusTasks ?? []) {
      const taskTurn = turnOf.get(task.conversationId);
      if (turnKey && taskTurn && taskTurn !== turnKey) continue;
      follow(task, task.worker);
    }
    const focused = new Set(focusIds);
    for (const task of enabled ? createdTasks : []) {
      if (focused.has(task.conversationId)) continue;
      if (turnKey && task.requestTurnKey !== turnKey) continue;
      follow(task);
    }
    return {
      generators: Object.keys(making).length > 0 ? making : NO_GENERATORS,
      handoffs: ended,
    };
  }, [createdTasks, enabled, focusIds, focusTasks, made, summaries, turnKey]);

  const handoffKey =
    handoffs.length > 0 ? `${turnKey ?? ""} ${handoffs.join(" ")}` : "";
  const [expiredKey, setExpiredKey] = useState("");
  useEffect(() => {
    if (!handoffKey) {
      setExpiredKey("");
      return undefined;
    }
    const grace = handoffKey.includes(":in_progress")
      ? WRAP_UP_GRACE_MS
      : DELIVERY_GRACE_MS;
    return uiClock.after(grace, () => setExpiredKey(handoffKey));
  }, [handoffKey]);
  const held = handoffKey !== expiredKey || participantStatus?.state === "active";

  return useMemo(() => {
    if (generators === NO_GENERATORS && !handoffKey) return NO_DELEGATED_MEDIA;
    const handingOff = new Set<ChatMediaKind>();
    for (const kind of CHAT_MEDIA_KINDS) {
      if (held && handoffKey.split(" ").some((part) => part.startsWith(`${kind}:`))) {
        handingOff.add(kind);
      }
    }
    return { generators, handingOff };
  }, [generators, handoffKey, held]);
}
