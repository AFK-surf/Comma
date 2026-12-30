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
  hasAssistantMediaAfterMessage,
  NO_GENERATORS,
  type DelegatedMedia,
} from "./chatMediaGeneration";

const NO_IDS: readonly string[] = [];
const NO_TASKS: readonly ChatCreatedTask[] = [];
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
          ...(summary.mini_app ? { miniApp: true } : {}),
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
  handingOffTasks: NO_GENERATORS,
};

type DelegatedHandoff = {
  readonly id: string;
  readonly key: string;
  readonly kind: ChatMediaKind;
  readonly status: "in_progress" | "needs_review";
};

/**
 * The media that this chat's delegated Tasks make. A Task says so with the tool
 * its Worker runs now; one made for an image says it from its start
 * (`imageGeneration`). What a Task made stays awaited through its handoff: a
 * short while after its tool ends, and while the Router is actively consuming
 * that Task's report.
 */
export function useDelegatedMediaGeneration({
  conversationKey,
  createdTasks,
  enabled,
  messages,
  participantStatus,
  activityFocus,
}: {
  conversationKey?: string | undefined;
  createdTasks: readonly ChatCreatedTask[];
  enabled: boolean;
  messages?: readonly ChatMessage[] | undefined;
  participantStatus: ChatParticipantStatus | undefined;
  activityFocus: ActivityFocus | undefined;
}): DelegatedMedia {
  const focusTasks = enabled ? activityFocus?.tasks : undefined;
  const focusIds = useMemo(
    () => focusTasks?.map((task) => task.conversationId) ?? NO_IDS,
    [focusTasks]
  );

  // Fill any remaining taskWorkers feed slots (up to MAX_FOCUS_TASK_FEEDS) with
  // still-running non-imageGeneration createdTasks outside activityFocus so
  // earlier-turn video/audio tasks keep live Worker tool updates during Router
  // thinking/following/waiting without altering ActivityLine's displayed focus.
  const extraFeedTasks = useMemo(() => {
    if (!enabled) return NO_TASKS;
    const room = MAX_FOCUS_TASK_FEEDS - focusIds.length;
    if (room <= 0) return NO_TASKS;
    const focused = new Set(focusIds);
    const candidates = createdTasks.filter(
      (task) =>
        task.statusBucket === "in_progress" &&
        !focused.has(task.conversationId) &&
        !task.miniApp &&
        !task.imageGeneration &&
        Boolean(task.groupId)
    );
    return candidates.length > 0 ? candidates.slice(-room) : NO_TASKS;
  }, [createdTasks, enabled, focusIds]);
  const extraWorkers = useGroupedTaskParticipantFeeds(extraFeedTasks);

  // What each Task was seen making: a tool that ended says nothing. A render
  // only adds, so one that React throws away takes nothing from the next.
  const scope = conversationKey ?? "";
  const [scoped, setScoped] = useState(() => ({
    expired: new Set<string>(),
    made: new Set<string>(),
    scope,
  }));
  const current =
    scoped.scope === scope
      ? scoped
      : { expired: new Set<string>(), made: new Set<string>(), scope };
  if (current !== scoped) setScoped(current);
  const { expired, made } = current;

  const routerWorkingIds =
    participantStatus?.state === "active" && participantStatus.loopWake !== true
      ? participantStatus.workingConversationIds
      : undefined;

  const { generators, handoffs, alive } = useMemo(() => {
    const making: Partial<Record<ChatMediaKind, string[]>> = {};
    const ended: DelegatedHandoff[] = [];
    const kept = new Set<string>();
    const messageIdByTask = new Map(
      createdTasks.map((task) => [task.conversationId, task.messageId])
    );
    const follow = (
      task: ActivityFocusTaskRef,
      worker?: ActivityFocusTask["worker"] | null
    ) => {
      const id = task.conversationId;
      if (task.miniApp) return;
      const running = worker?.active
        ? generatedMediaKindOf(worker.toolName)
        : undefined;
      for (const kind of CHAT_MEDIA_KINDS) {
        const key = `${kind}:${id}`;
        const meant = kind === "image" && task.imageGeneration === true;
        if (
          running === kind ||
          (meant &&
            task.statusBucket === "in_progress" &&
            (made.has(key) ||
              !hasAssistantMediaAfterMessage(
                messages,
                messageIdByTask.get(id),
                "image"
              )))
        ) {
          made.add(key);
          kept.add(key);
          const keys = (making[kind] ??= []);
          if (!keys.includes(`task:${id}`)) keys.push(`task:${id}`);
        } else if (
          made.has(key) &&
          (task.statusBucket === "in_progress" ||
            task.statusBucket === "needs_review") &&
          !ended.some((handoff) => handoff.kind === kind && handoff.id === id)
        ) {
          kept.add(key);
          // Do not reopen a fresh needs_review timer after in_progress wrap-up already expired.
          if (
            task.statusBucket === "needs_review" &&
            expired.has(`${key}:in_progress`) &&
            routerWorkingIds?.includes(id) !== true
          ) {
            continue;
          }
          ended.push({
            id,
            key: `${key}:${task.statusBucket}`,
            kind,
            status: task.statusBucket,
          });
        }
      }
    };
    // The focus knows the Worker, so it speaks first for a Task both name.
    for (const task of focusTasks ?? []) {
      follow(task, task.worker);
    }
    const focused = new Set(focusIds);
    for (const task of enabled ? createdTasks : []) {
      if (focused.has(task.conversationId)) continue;
      follow(task, extraWorkers.get(task.conversationId));
    }
    return {
      generators: Object.keys(making).length > 0 ? making : NO_GENERATORS,
      handoffs: ended,
      alive: kept,
    };
  }, [
    createdTasks,
    enabled,
    expired,
    extraWorkers,
    focusIds,
    focusTasks,
    made,
    messages,
    routerWorkingIds,
  ]);

  // Prune finished/dropped tasks only while enabled so temporary surface pauses
  // (e.g. opening Settings or collapsing FloatingRouterChat) preserve `made`.
  useEffect(() => {
    if (!enabled) return;
    for (const key of made) if (!alive.has(key)) made.delete(key);
    let droppedExpired = false;
    for (const key of expired) {
      const taskKey = key.slice(0, key.lastIndexOf(":"));
      if (!alive.has(taskKey)) droppedExpired = true;
    }
    if (droppedExpired) {
      setScoped((prev) => {
        if (prev.scope !== scope) return prev;
        const nextExpired = new Set<string>();
        for (const key of prev.expired) {
          const taskKey = key.slice(0, key.lastIndexOf(":"));
          if (alive.has(taskKey)) nextExpired.add(key);
        }
        return { ...prev, expired: nextExpired };
      });
    }
  }, [alive, enabled, expired, made, scope]);

  const [timers] = useState(() => new Map<string, () => void>());
  useEffect(
    () => () => {
      for (const cancel of timers.values()) cancel();
      timers.clear();
    },
    [timers]
  );

  const pendingHandoffs = useMemo(
    () => handoffs.filter((handoff) => !expired.has(handoff.key)),
    [expired, handoffs]
  );
  useEffect(() => {
    if (!enabled) return;
    const activeKeys = new Set(pendingHandoffs.map((h) => `${scope}\0${h.key}`));
    for (const [timerKey, cancel] of timers) {
      if (!activeKeys.has(timerKey)) {
        cancel();
        timers.delete(timerKey);
      }
    }
    for (const handoff of pendingHandoffs) {
      const timerKey = `${scope}\0${handoff.key}`;
      if (timers.has(timerKey)) continue;
      const grace =
        handoff.status === "in_progress" ? WRAP_UP_GRACE_MS : DELIVERY_GRACE_MS;
      timers.set(
        timerKey,
        uiClock.after(grace, () => {
          timers.delete(timerKey);
          setScoped((prev) => {
            if (prev.scope !== scope || prev.expired.has(handoff.key)) return prev;
            const nextExpired = new Set(prev.expired);
            nextExpired.add(handoff.key);
            return { ...prev, expired: nextExpired };
          });
        })
      );
    }
  }, [enabled, pendingHandoffs, scope, timers]);

  return useMemo(() => {
    const handingOff = new Set<ChatMediaKind>();
    let handingOffTasks: Partial<Record<ChatMediaKind, string[]>> | undefined;
    for (const handoff of handoffs) {
      const held =
        !expired.has(handoff.key) || routerWorkingIds?.includes(handoff.id) === true;
      if (!held) continue;
      handingOff.add(handoff.kind);
      const list = ((handingOffTasks ??= {})[handoff.kind] ??= []);
      const taskKey = `task:${handoff.id}`;
      if (!list.includes(taskKey)) list.push(taskKey);
    }
    if (generators === NO_GENERATORS && handingOff.size === 0) {
      return NO_DELEGATED_MEDIA;
    }
    return {
      generators,
      handingOff,
      handingOffTasks: handingOffTasks ?? NO_GENERATORS,
    };
  }, [expired, generators, handoffs, routerWorkingIds]);
}
