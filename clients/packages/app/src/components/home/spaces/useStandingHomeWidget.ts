import { getWorkspaceCapabilities } from "@comma/core/contract";
import { useTopic } from "@comma/core-client";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { uiClock } from "@comma/ui/clock";
import {
  createContext,
  createElement,
  useContext,
  useMemo,
  useRef,
  useState,
  type ReactNode,
} from "react";
import { useWorkspacePreference, useWorkspaces } from "../../activeWorkspace";
import { CommaAuthContext } from "../../auth-context";
import { useUpcomingMeetings } from "../../meetings/useUpcomingMeetings";
import { useWorkspaceTasks, type TaskViewModel } from "../../tasks/useWorkspaceTasks";
import {
  buildHomeDeskReminders,
  type HomeDeskRemindersModel,
} from "../HomeDeskReminders";
import { mergeHomePeople } from "../meetingFaces";
import {
  useHomeLayout,
  useHomeLayoutLoaded,
  type HomeLayoutAdapter,
} from "./homeLayoutAdapter";
import {
  resolveHomeWidgets,
  type HomeLayoutState,
  type HomeLoopSource,
  type HomeSpaceRecord,
  type HomeWidgetRecord,
} from "./homeLayoutModel";
import { useReaderHomeLayout } from "./useReaderHomeLayout";

/**
 * Active, non-collaborative Loop Tasks that Home auto-places or keeps alive
 * (aligned with `HomeDeskReminders.tsx` and Pion `AppModel::standing_widget`).
 */
export function homeLoopsFromTasks(tasks: readonly TaskViewModel[]): HomeLoopSource[] {
  return tasks
    .filter((task) => task.statusBucket === "loops" && !task.together?.length)
    .toSorted((left, right) => right.updatedAt - left.updatedAt)
    .map((task) => ({
      id: task.conversationId,
      scheduled: task.loop?.cadence?.events === undefined,
    }));
}

function sameLoopSources(
  left: readonly HomeLoopSource[],
  right: readonly HomeLoopSource[]
): boolean {
  if (left.length !== right.length) return false;
  for (let i = 0; i < left.length; i += 1) {
    if (left[i]!.id !== right[i]!.id || left[i]!.scheduled !== right[i]!.scheduled) {
      return false;
    }
  }
  return true;
}

function sameLoopTaskPreview(a: TaskViewModel, b: TaskViewModel): boolean {
  return (
    a.conversationId === b.conversationId &&
    a.title === b.title &&
    a.statusBucket === b.statusBucket &&
    a.latestAgentText === b.latestAgentText &&
    a.lastMessage?.content === b.lastMessage?.content &&
    a.loop?.lastWakeAt === b.loop?.lastWakeAt &&
    a.loopStanding?.text === b.loopStanding?.text &&
    a.loopStop?.text === b.loopStop?.text &&
    a.loopStop?.failed === b.loopStop?.failed
  );
}

function sameTaskMap(
  left: ReadonlyMap<string, TaskViewModel>,
  right: ReadonlyMap<string, TaskViewModel>
): boolean {
  if (left.size !== right.size) return false;
  for (const [id, task] of left) {
    const other = right.get(id);
    if (!other || !sameLoopTaskPreview(task, other)) return false;
  }
  return true;
}

/**
 * Resolves all currently standing Home widgets across Spaces — including
 * auto-placed builtins (`meetings`, `collabs`) and running Loop cards —
 * plus a conversationId index of live Tasks for Loop title & navigation.
 */
export function resolveStandingHomeWidgets(
  state: HomeLayoutState,
  tasks: readonly TaskViewModel[],
  precomputedLoops?: readonly HomeLoopSource[]
): {
  tasksByConversationId: ReadonlyMap<string, TaskViewModel>;
  widgetsById: ReadonlyMap<string, HomeWidgetRecord>;
} {
  const loops = precomputedLoops ?? homeLoopsFromTasks(tasks);
  const bySpace = resolveHomeWidgets(state, loops);
  const widgetsById = new Map<string, HomeWidgetRecord>();
  const loopTaskIds = new Set<string>();
  for (const widgets of bySpace.values()) {
    for (const widget of widgets) {
      widgetsById.set(widget.id, widget);
      if (widget.loopId) loopTaskIds.add(widget.loopId);
    }
  }
  const tasksByConversationId = new Map<string, TaskViewModel>();
  for (const task of tasks) {
    if (task.conversationId && loopTaskIds.has(task.conversationId)) {
      tasksByConversationId.set(task.conversationId, task);
    }
  }
  return { tasksByConversationId, widgetsById };
}

/**
 * Shared hook aligning Web widget resolution with Pion `AppModel::standing_widget`:
 * resolves auto-placed builtins, running Loops, and persisted custom UI widgets
 * from the reader's Home layout and workspace Tasks.
 * Structurally stabilizes `homeLoops` and `tasksByConversationId` so unrelated
 * non-Loop Task updates never invalidate standing widgets or memoized thumbnails.
 */
export function useStandingHomeWidgets(
  workspaceId: string | undefined,
  userId?: string | null,
  options?: { readonly enabled?: boolean | undefined }
) {
  const enabled = options?.enabled ?? true;
  const { key, layout } = useReaderHomeLayout(
    enabled ? workspaceId : undefined,
    userId
  );
  const state = useHomeLayout(layout);
  const loaded = useHomeLayoutLoaded(layout);
  const { result, tasks } = useWorkspaceTasks({
    enabled: enabled && Boolean(workspaceId),
  });
  const workspaceTasks = useMemo(
    () =>
      !enabled ||
      (result?.activeWorkspaceId && result.activeWorkspaceId !== workspaceId)
        ? []
        : tasks,
    [enabled, result?.activeWorkspaceId, tasks, workspaceId]
  );

  // Structurally stabilize active Loop sources so unrelated Task updates keep
  // `widgetsById` referentially identical (0 downstream re-renders).
  const loopsRef = useRef<HomeLoopSource[]>([]);
  const stableLoops = useMemo(() => {
    const next = homeLoopsFromTasks(workspaceTasks);
    if (sameLoopSources(loopsRef.current, next)) {
      return loopsRef.current;
    }
    loopsRef.current = next;
    return next;
  }, [workspaceTasks]);

  const widgetsById = useMemo(() => {
    const bySpace = resolveHomeWidgets(state, stableLoops);
    const map = new Map<string, HomeWidgetRecord>();
    for (const widgets of bySpace.values()) {
      for (const widget of widgets) {
        map.set(widget.id, widget);
      }
    }
    return map;
  }, [state, stableLoops]);

  // Structurally stabilize only Tasks referenced by standing Loop widgets.
  const loopTasksRef = useRef<ReadonlyMap<string, TaskViewModel>>(new Map());
  const tasksByConversationId = useMemo(() => {
    const loopIds = new Set<string>();
    for (const widget of widgetsById.values()) {
      if (widget.loopId) loopIds.add(widget.loopId);
    }
    const next = new Map<string, TaskViewModel>();
    if (loopIds.size > 0) {
      for (const task of workspaceTasks) {
        if (task.conversationId && loopIds.has(task.conversationId)) {
          next.set(task.conversationId, task);
        }
      }
    }
    if (sameTaskMap(loopTasksRef.current, next)) {
      return loopTasksRef.current;
    }
    loopTasksRef.current = next;
    return next;
  }, [widgetsById, workspaceTasks]);

  return {
    activeSpaceId: state.activeSpaceId,
    key,
    layout,
    loaded,
    spaces: state.spaces,
    state,
    tasks: workspaceTasks,
    tasksByConversationId,
    tasksLoaded: Boolean(
      result &&
      (!workspaceId ||
        !result.activeWorkspaceId ||
        result.activeWorkspaceId === workspaceId)
    ),
    widgets: state.widgets,
    widgetsById,
  };
}

export interface ThreadHomeWidgetsSnapshot {
  readonly layout: HomeLayoutAdapter;
  readonly loaded: boolean;
  readonly remindersModel: HomeDeskRemindersModel;
  readonly snapshotNowMs: number;
  readonly spaces: readonly HomeSpaceRecord[];
  readonly tasksByConversationId: ReadonlyMap<string, TaskViewModel>;
  readonly widgetsById: ReadonlyMap<string, HomeWidgetRecord>;
}

export const ThreadHomeWidgetsContext = createContext<
  ThreadHomeWidgetsSnapshot | undefined
>(undefined);

function sameTogetherIds(
  left: readonly string[] | undefined,
  right: readonly string[] | undefined
): boolean {
  const a = left ?? [];
  const b = right ?? [];
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    if (a[i] !== b[i]) return false;
  }
  return true;
}

function sameReminderTask(a: TaskViewModel, b: TaskViewModel): boolean {
  return (
    sameLoopTaskPreview(a, b) &&
    a.updatedAt === b.updatedAt &&
    sameTogetherIds(a.together, b.together)
  );
}

function sameReminderTaskList(
  left: readonly TaskViewModel[],
  right: readonly TaskViewModel[]
): boolean {
  if (left.length !== right.length) return false;
  for (let i = 0; i < left.length; i += 1) {
    if (!sameReminderTask(left[i]!, right[i]!)) return false;
  }
  return true;
}

/**
 * Thread-scoped shared snapshot for widget reply thumbnails: subscribes ONCE per
 * chat thread (and only when the thread actually contains widget replies) instead
 * of once per message row, providing stable references for `React.memo` thumbnails.
 */
export function useThreadHomeWidgetsState(
  workspaceId: string | undefined,
  userId?: string | null,
  enabled = true
): ThreadHomeWidgetsSnapshot {
  const auth = useContext(CommaAuthContext);
  const locale = useCommaLocale();
  const messages = useCommaMessages();
  const [snapshotNowMs] = useState(() => uiClock.now());
  const { layout, loaded, spaces, tasks, tasksByConversationId, widgetsById } =
    useStandingHomeWidgets(workspaceId, userId, { enabled });

  const { meetings: upcomingMeetings } = useUpcomingMeetings({
    enabled: enabled && Boolean(workspaceId),
    workspaceId,
  });
  const collaborations = useTopic(
    enabled && Boolean(workspaceId) ? { topic: "collaborations" } : null
  ).value?.items;

  // Wire workspace people directory (aligned with HomeDeskReminders / RouteScreens)
  // so meeting attendee faces and collaborative task participant labels resolve identically.
  const workspacePreference = useWorkspacePreference(enabled);
  const workspacesValue = useWorkspaces(enabled);
  const teamColleaguesWorkspaceId = useMemo(() => {
    if (!enabled || !workspaceId) return undefined;
    const workspaces = workspacesValue?.workspaces ?? [];
    const current = workspaces.find((workspace) => workspace.id === workspaceId);
    if (current && getWorkspaceCapabilities(current).has("orgSettings")) {
      return workspaceId;
    }
    return workspaces.find((workspace) =>
      getWorkspaceCapabilities(workspace).has("orgSettings")
    )?.id;
  }, [enabled, workspaceId, workspacesValue?.workspaces]);
  const peopleContacts = useTopic(
    enabled && Boolean(workspaceId) && workspacePreference !== undefined
      ? { topic: "taskRequests", prefer: workspacePreference }
      : null
  ).value?.people;
  const teamColleagues = useTopic(
    enabled && teamColleaguesWorkspaceId
      ? { topic: "teamColleagues", workspace: teamColleaguesWorkspaceId }
      : null
  ).value?.colleagues;
  const homePeople = useMemo(
    () =>
      enabled
        ? mergeHomePeople(peopleContacts, teamColleagues, {
            id: auth?.userId,
            name: auth?.userDisplayName,
            email: auth?.userEmail,
            avatarRevision: auth?.avatarRevision,
          })
        : undefined,
    [
      auth?.avatarRevision,
      auth?.userDisplayName,
      auth?.userEmail,
      auth?.userId,
      enabled,
      peopleContacts,
      teamColleagues,
    ]
  );

  // Pre-filter relevant tasks (active loops or collaborative tasks) before building
  // reminders so unrelated single-chat Task streaming updates skip `buildHomeDeskReminders` in O(1),
  // while meeting/collab/loop field updates propagate without lossy truncation.
  const relevantTasksRef = useRef<TaskViewModel[]>([]);
  const stableRelevantTasks = useMemo(() => {
    const next = tasks.filter(
      (task) => task.statusBucket === "loops" || (task.together?.length ?? 0) > 0
    );
    if (sameReminderTaskList(relevantTasksRef.current, next)) {
      return relevantTasksRef.current;
    }
    relevantTasksRef.current = next;
    return next;
  }, [tasks]);

  const remindersModel = useMemo(
    () =>
      buildHomeDeskReminders({
        collaborations: collaborations ?? undefined,
        currentUserId: userId ?? undefined,
        formatInvitedMeta: (host) => messages.collab_guest_invited_title({ host }),
        items: [],
        locale,
        nowMs: snapshotNowMs,
        people: homePeople,
        tasks: stableRelevantTasks,
        upcomingMeetings,
        waitingLabel: messages.people_tasks_waiting(),
      }),
    [
      collaborations,
      homePeople,
      locale,
      messages,
      snapshotNowMs,
      stableRelevantTasks,
      upcomingMeetings,
      userId,
    ]
  );

  return useMemo(
    () => ({
      layout,
      loaded,
      remindersModel,
      snapshotNowMs,
      spaces,
      tasksByConversationId,
      widgetsById,
    }),
    [
      layout,
      loaded,
      remindersModel,
      snapshotNowMs,
      spaces,
      tasksByConversationId,
      widgetsById,
    ]
  );
}

export function ThreadHomeWidgetsProvider({
  children,
  enabled,
  workspaceId,
}: {
  children: ReactNode;
  enabled: boolean;
  workspaceId: string | undefined;
}) {
  const auth = useContext(CommaAuthContext);
  const snapshot = useThreadHomeWidgetsState(workspaceId, auth?.userId, enabled);
  return createElement(
    ThreadHomeWidgetsContext.Provider,
    { value: enabled ? snapshot : undefined },
    children
  );
}
