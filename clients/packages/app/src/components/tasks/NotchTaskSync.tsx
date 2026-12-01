import { useTopic } from "@comma/core-client";
import {
  workspaceLabel,
  type ProductInboxListResult,
  type WorkspacesValue,
} from "@comma/core/contract";
import { useCommaMessages } from "@comma/i18n/react";
import {
  getNativeBridge,
  type NotchHostEvent,
  type NotchTaskItem,
} from "@comma/native-bridge";
import { useNavigate } from "@tanstack/react-router";
import {
  useCallback,
  useContext,
  useEffect,
  useMemo,
  useRef,
  useState,
  useSyncExternalStore,
} from "react";
import {
  useActiveWorkspaceId,
  useSelectWorkspace,
  useWorkspaces,
} from "../activeWorkspace";
import { useChatProductLease } from "../chat/ChatProvider";
import { MAX_FOCUS_TASK_FEEDS } from "../chat/thread/activity/activityFocus";
import { useTaskParticipantFeeds } from "../chat/thread/activity/useActivityFocus";
import { useWorkerSteps } from "../chat/thread/activity/useWorkerSteps";
import { TaskStepsContext } from "./taskSteps";
import { useWorkspaceTasks, type TaskViewModel } from "./useWorkspaceTasks";

/**
 * The Notch and the Task cards follow the Workers of at most this many running
 * Tasks, the most recently updated first. Each costs one Participant feed and
 * one Session history stream, as in the chat's activity card; other Tasks say
 * "In progress".
 */
const MAX_NOTCH_STEP_FEEDS = MAX_FOCUS_TASK_FEEDS;

/**
 * The Notch lists at most this many running Tasks, the most recently updated
 * first; the native contract takes 100, and Main adds its own sends to these.
 */
export const MAX_NOTCH_TASKS = 20;

// The native contract allows 2048 characters; one truncated line shows far fewer.
const MAX_STEP_LENGTH = 200;

const NO_STEPS: ReadonlyMap<string, string> = new Map();
const noSubscription = () => () => undefined;

/**
 * Owns the desktop task-to-Notch projection for the authenticated session.
 * The Swift host receives only in-progress one-shot tasks, so an empty
 * projection can unambiguously collapse and hide the native surface. Active
 * Loops and Collaborative Tasks stay `active` between Worker turns, so the
 * Notch never lists them; their Workers are still followed so the Home Tasks
 * rail and Tasks board show live steps through TaskStepsContext while they
 * execute. On the web, where no Notch shows, Workers are followed only while
 * one of those lists is shown.
 */
export function NotchTaskSync() {
  const bridge = getNativeBridge();
  const isDesktop = bridge.platform === "electron";
  const messages = useCommaMessages();
  const navigate = useNavigate();
  const selectWorkspace = useSelectWorkspace();
  // This authenticated-session owner retains the same projection for Web and
  // Electron. Only the native Notch side effect remains Electron-specific.
  const { tasks } = useWorkspaceTasks({ enabled: true });
  const runningTasks = useMemo(
    () => toNotchTaskItems(tasks, messages.tasks_in_progress()),
    [messages, tasks]
  );
  // Active Collaborative Tasks and Loops stay active between Worker turns: the
  // Notch never lists them, but their Workers are followed so Task cards show
  // a run while it executes.
  const collaborativeTasks = useMemo(
    () => toNotchCollaborativeTaskItems(tasks, messages.tasks_in_progress()),
    [messages, tasks]
  );
  const loopTasks = useMemo(
    () => toNotchLoopTaskItems(tasks, messages.tasks_in_progress()),
    [messages, tasks]
  );
  const taskSteps = useContext(TaskStepsContext);
  const watched = useSyncExternalStore(
    taskSteps?.subscribe ?? noSubscription,
    () => taskSteps?.watched() ?? false
  );
  const followed = useMemo(
    () =>
      isDesktop || watched
        ? notchStepFeedTasks(runningTasks, [...collaborativeTasks, ...loopTasks])
        : [],
    [collaborativeTasks, isDesktop, loopTasks, runningTasks, watched]
  );
  const [steps, setSteps] = useState(NO_STEPS);
  const reportStep = useCallback((taskId: string, words: string | undefined) => {
    setSteps((current) => {
      if (current.get(taskId) === words) return current;
      const next = new Map(current);
      if (words) next.set(taskId, words);
      else next.delete(taskId);
      return next;
    });
  }, []);
  useEffect(() => taskSteps?.publish(steps), [steps, taskSteps]);
  // With several workspaces the Notch lists the running Tasks of the others too, each named by its workspace.
  const workspaces = useWorkspaces(isDesktop);
  const activeWorkspaceId = useActiveWorkspaceId(isDesktop);
  const otherWorkspaces = useMemo(
    () => backgroundWorkspaces(workspaces, activeWorkspaceId),
    [activeWorkspaceId, workspaces]
  );
  const [background, setBackground] =
    useState<ReadonlyMap<string, NotchTaskItem[]>>(NO_BACKGROUND);
  const reportBackground = useCallback(
    (workspace: string, items: NotchTaskItem[] | undefined) => {
      setBackground((current) => {
        if (current.get(workspace) === items) return current;
        const next = new Map(current);
        if (items) next.set(workspace, items);
        else next.delete(workspace);
        return next;
      });
    },
    []
  );
  const personalLabel = messages.workspace_personal_label();
  const notchTasks = useMemo(() => {
    const own = withWorkerSteps(runningTasks, steps);
    const others = otherWorkspaces.flatMap((w) => background.get(w) ?? []);
    return withWorkspaceLabels(
      others.length > 0
        ? [...own, ...others].toSorted(newestFirst).slice(0, MAX_NOTCH_TASKS)
        : own,
      workspaces,
      personalLabel,
      (workspace, text) => messages.workspace_labeled({ text, workspace })
    );
  }, [
    background,
    messages,
    otherWorkspaces,
    personalLabel,
    runningTasks,
    steps,
    workspaces,
  ]);
  const tasksRef = useRef(notchTasks);
  tasksRef.current = notchTasks;
  // A Notch that takes no scene is said once, not at every change of the list.
  const warned = useRef(false);

  useEffect(() => {
    if (!isDesktop) return;

    void bridge.notch
      .update({
        dismissTaskLabel: messages.notch_task_dismiss(),
        hasActivity: notchTasks.length > 0,
        listSubtitle: messages.notch_tasks_subtitle(),
        listTitle: messages.notch_tasks_title(),
        openChatLabel: messages.inbox_open_chat(),
        tasks: notchTasks,
      })
      .catch((error: unknown) => {
        if (warned.current) return;
        warned.current = true;
        console.warn("The Notch did not take the Tasks.", error);
      });
  }, [bridge, isDesktop, messages, notchTasks]);

  useEffect(() => {
    if (!isDesktop) return;

    return bridge.notch.onEvent((event) => {
      handleNotchTaskOpen(event, tasksRef.current, {
        // The app works in the Task's workspace before its route opens.
        selectWorkspace,
        close: () => void bridge.notch.close().catch(() => undefined),
        focusMainWindow: () =>
          void bridge.windows.focus({ windowId: "win_main" }).catch(() => undefined),
        navigate: (task) => {
          void navigate({
            params: {
              conversationId: task.conversationId,
              groupId: task.groupId,
              workspaceId: task.workspaceId,
            },
            to: "/inbox/$workspaceId/$groupId/$conversationId",
          });
        },
      });
    });
  }, [bridge, isDesktop, navigate, selectWorkspace]);

  useEffect(
    () => () => {
      if (!isDesktop) return;
      void bridge.notch.hide().catch(() => undefined);
    },
    [bridge, isDesktop]
  );

  return (
    <>
      {isDesktop
        ? otherWorkspaces.map((workspace) => (
            <BackgroundWorkspaceTasks
              key={workspace}
              workspace={workspace}
              inProgressLabel={messages.tasks_in_progress()}
              onItems={reportBackground}
            />
          ))
        : null}
      {followed.map((task) => (
        <NotchTaskStepFeed
          key={task.id}
          task={task}
          onStep={reportStep}
          whileWorking={task.loop === true || task.collaborative === true}
        />
      ))}
    </>
  );
}

type ReportStep = (taskId: string, words: string | undefined) => void;

const NO_BACKGROUND: ReadonlyMap<string, NotchTaskItem[]> = new Map();

/**
 * The workspaces whose running Tasks the Notch lists beside the active one's: the account's others, while it has
 * several. One Task list each (`tasks` of that workspace), bounded by the account's workspaces.
 */
export function backgroundWorkspaces(
  value: WorkspacesValue | undefined,
  activeWorkspaceId: string | undefined
): string[] {
  if (value?.status !== "ready" || value.workspaces.length < 2 || !activeWorkspaceId)
    return [];
  return value.workspaces.map((w) => w.id).filter((id) => id !== activeWorkspaceId);
}

/** Follows another workspace's Task list and reports its running Tasks. */
function BackgroundWorkspaceTasks({
  workspace,
  inProgressLabel,
  onItems,
}: {
  workspace: string;
  inProgressLabel: string;
  onItems: (workspace: string, items: NotchTaskItem[] | undefined) => void;
}) {
  const list = useTopic({ topic: "tasks", workspace }).value as
    | ProductInboxListResult
    | null
    | undefined;
  const items = useMemo(
    () => (list ? runningListItems(list, inProgressLabel) : undefined),
    [inProgressLabel, list]
  );
  useEffect(() => onItems(workspace, items), [items, onItems, workspace]);
  useEffect(() => () => onItems(workspace, undefined), [onItems, workspace]);
  return null;
}

/** A Task list's running one-shot Tasks, the newest MAX_NOTCH_TASKS. */
export function runningListItems(
  list: ProductInboxListResult,
  inProgressLabel: string
): NotchTaskItem[] {
  return list.items
    .filter(
      (item) =>
        item.kind === "agent_task" &&
        item.statusBucket === "in_progress" &&
        !isCollaborativeTask(item)
    )
    .toSorted((left, right) => right.updatedAt - left.updatedAt)
    .slice(0, MAX_NOTCH_TASKS)
    .map((item) => ({
      conversationId: item.conversationId,
      groupId: item.groupId,
      id: item.id,
      ...(item.runStartedAt === undefined ? {} : { runStartedAt: item.runStartedAt }),
      status: "in_progress",
      subtitle: inProgressLabel,
      title: item.title,
      updatedAt: item.updatedAt,
      workspaceId: item.workspaceId,
    }));
}

/** With several workspaces, each row's line under its title starts with its workspace's name. */
export function withWorkspaceLabels(
  tasks: NotchTaskItem[],
  value: WorkspacesValue | undefined,
  personal: string,
  label: (workspace: string, text: string) => string
): NotchTaskItem[] {
  if (value?.status !== "ready" || value.workspaces.length < 2) return tasks;
  return tasks.map((task) => {
    const workspace = value.workspaces.find((w) => w.id === task.workspaceId);
    return workspace
      ? { ...task, subtitle: label(workspaceLabel(workspace, personal), task.subtitle) }
      : task;
  });
}

/** Follows one running Task's Worker and reports its latest step. */
function NotchTaskStepFeed({
  task,
  onStep,
  whileWorking,
}: {
  task: FollowedNotchTaskItem;
  onStep: ReportStep;
  whileWorking: boolean;
}) {
  const productLease = useChatProductLease();
  const ids = useMemo(() => [task.conversationId], [task.conversationId]);
  const worker = useTaskParticipantFeeds(task.groupId, ids).get(task.conversationId);
  const workerActive = worker?.active === true;

  useEffect(() => {
    if (task.collaborative === true && !workerActive) onStep(task.id, undefined);
  }, [onStep, task.collaborative, task.id, workerActive]);

  if (!worker || !productLease) return null;
  // An idle Collaborative Task does not need a session history stream until its Worker runs.
  if (task.collaborative === true && !workerActive) return null;
  return (
    <NotchWorkerStep
      taskId={task.id}
      groupId={task.groupId}
      conversationId={task.conversationId}
      participantId={worker.participantId}
      onStep={onStep}
      whileWorking={whileWorking}
    />
  );
}

function NotchWorkerStep({
  taskId,
  groupId,
  conversationId,
  participantId,
  onStep,
  whileWorking,
}: {
  taskId: string;
  groupId: string;
  conversationId: string;
  participantId: string;
  onStep: ReportStep;
  /** A Loop or Collaborative Task's last step stays in its history between runs: it counts only while the Worker works. */
  whileWorking: boolean;
}) {
  const history = useMemo(
    () => ({ groupId, conversationId, participantId }),
    [groupId, conversationId, participantId]
  );
  const view = useWorkerSteps(history);
  const words = whileWorking && !view.working ? undefined : view.shown?.words;
  useEffect(() => onStep(taskId, words), [onStep, taskId, words]);
  useEffect(() => () => onStep(taskId, undefined), [onStep, taskId]);
  return null;
}

const newestFirst = (left: NotchTaskItem, right: NotchTaskItem) =>
  right.updatedAt - left.updatedAt;

/**
 * The Tasks whose Workers the Notch follows: running one-shot Tasks first,
 * then long-lived active Tasks waiting between runs (Collaborative Tasks and
 * active Loops), each the newest first.
 */
export function notchStepFeedTasks(
  tasks: readonly NotchTaskItem[],
  idleBetweenRuns: readonly FollowedNotchTaskItem[] = []
): FollowedNotchTaskItem[] {
  return [
    ...tasks.toSorted(newestFirst),
    ...idleBetweenRuns.toSorted(newestFirst),
  ].slice(0, MAX_NOTCH_STEP_FEEDS);
}

/**
 * A Task whose Worker the Notch follows; `loop` and `collaborative` mark
 * long-lived active Tasks followed only for Task cards.
 */
export type FollowedNotchTaskItem = NotchTaskItem & {
  loop?: true;
  collaborative?: true;
};

/** Puts each followed Worker's latest step under its Task's title. */
export function withWorkerSteps(
  tasks: NotchTaskItem[],
  steps: ReadonlyMap<string, string>
): NotchTaskItem[] {
  if (steps.size === 0) return tasks;
  return tasks.map((task) => {
    const words = steps.get(task.id);
    return words ? { ...task, subtitle: words.slice(0, MAX_STEP_LENGTH) } : task;
  });
}

interface NotchTaskOpenActions {
  /** Makes the Task's workspace the one the app works in, before its route opens. */
  selectWorkspace: (workspaceId: string) => void;
  close: () => void;
  focusMainWindow: () => void;
  navigate: (task: NotchTaskItem) => void;
}

export function handleNotchTaskOpen(
  event: NotchHostEvent,
  tasks: readonly NotchTaskItem[],
  actions: NotchTaskOpenActions
) {
  if (event.type !== "action" || event.payload?.action !== "task:open") {
    return false;
  }

  const task = tasks.find((item) => item.id === event.payload?.value);
  if (!task) return false;

  actions.close();
  actions.focusMainWindow();
  actions.selectWorkspace(task.workspaceId);
  actions.navigate(task);
  return true;
}

function isCollaborativeTask(task: Pick<TaskViewModel, "together">): boolean {
  return (task.together?.length ?? 0) > 0;
}

/** The running one-shot Tasks the Notch lists: the newest MAX_NOTCH_TASKS, newest first. */
export function toNotchTaskItems(
  tasks: readonly TaskViewModel[],
  inProgressLabel: string
): NotchTaskItem[] {
  return notchItems(
    tasks.filter(
      (task) => task.statusBucket === "in_progress" && !isCollaborativeTask(task)
    ),
    inProgressLabel
  );
}

/** Active Collaborative Tasks: never listed in the Notch, followed for Task card steps while running. */
export function toNotchCollaborativeTaskItems(
  tasks: readonly TaskViewModel[],
  inProgressLabel: string
): FollowedNotchTaskItem[] {
  return notchItems(
    tasks.filter(
      (task) => task.statusBucket === "in_progress" && isCollaborativeTask(task)
    ),
    inProgressLabel
  ).map((task) => ({ ...task, collaborative: true as const }));
}

/** The active Loops (not paused and not setting up), which run from time to time: the newest MAX_NOTCH_TASKS. */
export function toNotchLoopTaskItems(
  tasks: readonly TaskViewModel[],
  inProgressLabel: string
): FollowedNotchTaskItem[] {
  return notchItems(
    tasks.filter(
      (task) =>
        task.statusBucket === "loops" &&
        task.loopStop === undefined &&
        task.loop?.state === "active"
    ),
    inProgressLabel
  ).map((task) => ({ ...task, loop: true as const }));
}

function notchItems(
  tasks: readonly TaskViewModel[],
  inProgressLabel: string
): NotchTaskItem[] {
  return tasks
    .toSorted((left, right) => right.updatedAt - left.updatedAt)
    .slice(0, MAX_NOTCH_TASKS)
    .map((task) => ({
      conversationId: task.conversationId,
      groupId: task.groupId,
      id: task.id,
      ...(task.runStartedAt === undefined ? {} : { runStartedAt: task.runStartedAt }),
      status: "in_progress",
      subtitle: inProgressLabel,
      title: task.title,
      updatedAt: task.updatedAt,
      workspaceId: task.workspaceId,
    }));
}
