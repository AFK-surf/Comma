import { useNavigate, useRouter, useRouterState } from "@tanstack/react-router";
import {
  createContext,
  useCallback,
  useContext,
  useEffect,
  useMemo,
  useRef,
  useState,
  useSyncExternalStore,
  type ReactNode,
} from "react";
import { openTaskTarget } from "./openTaskTarget";

/** One stop in a Task sequence: the conversation a detail page shows. */
export interface TaskSequenceEntry {
  conversationId: string;
  groupId: string;
  workspaceId: string;
  archiveVersion?: number | undefined;
  title?: string | undefined;
}

/** The list a Task page steps through with its up and down buttons. */
export interface TaskSequence {
  entries: readonly TaskSequenceEntry[];
  open: (index: number) => void;
}

declare module "@tanstack/history" {
  interface HistoryState {
    /**
     * The Tasks page's cards as the reader saw them when they opened this
     * Task, in reading order. Kept in the history entry, so Back and Forward
     * return to a Task with the same neighbours.
     */
    taskSequence?: readonly TaskSequenceEntry[];
  }
}

export function taskSequenceEntry(task: TaskSequenceEntry): TaskSequenceEntry {
  return {
    conversationId: task.conversationId,
    groupId: task.groupId,
    workspaceId: task.workspaceId,
    ...(task.archiveVersion !== undefined
      ? { archiveVersion: task.archiveVersion }
      : {}),
    ...(task.title !== undefined ? { title: task.title } : {}),
  };
}

/**
 * A list shown beside the detail page (the Inbox rail) publishes its live
 * order here. A store, not context state, so a reorder re-renders only the
 * navigator and never the conversation under it.
 */
class TaskSequenceSource {
  private sequence: TaskSequence | undefined;
  private readonly listeners = new Set<() => void>();

  get = () => this.sequence;

  set(sequence: TaskSequence | undefined) {
    this.sequence = sequence;
    for (const listener of this.listeners) listener();
  }

  subscribe = (listener: () => void) => {
    this.listeners.add(listener);
    return () => {
      this.listeners.delete(listener);
    };
  };
}

const TaskSequenceSourceContext = createContext<TaskSequenceSource | undefined>(
  undefined
);

export function TaskSequenceSourceProvider({ children }: { children: ReactNode }) {
  const [source] = useState(() => new TaskSequenceSource());
  return (
    <TaskSequenceSourceContext.Provider value={source}>
      {children}
    </TaskSequenceSourceContext.Provider>
  );
}

export function usePublishTaskSequence(sequence: TaskSequence | undefined) {
  const source = useContext(TaskSequenceSourceContext);
  useEffect(() => {
    source?.set(sequence);
  }, [sequence, source]);
  useEffect(() => {
    if (!source) return undefined;
    return () => source.set(undefined);
  }, [source]);
}

const noSource = new TaskSequenceSource();

/**
 * The sequence the current Task page belongs to: the live list beside it, or
 * else the Tasks page order it was opened from. `undefined` for a Task opened
 * anywhere else.
 */
export function useTaskSequence(): TaskSequence | undefined {
  const source = useContext(TaskSequenceSourceContext) ?? noSource;
  const live = useSyncExternalStore(source.subscribe, source.get);
  const opened = useRouterState({
    select: (state) => state.location.state.taskSequence,
  });
  const navigate = useNavigate();
  return useMemo(
    () =>
      live ??
      (opened
        ? {
            entries: opened,
            open: (index: number) => {
              const entry = opened[index];
              if (!entry) return;
              void navigate({
                ...openTaskTarget(entry),
                replace: true,
                state: { taskSequence: opened },
              });
            },
          }
        : undefined),
    [live, navigate, opened]
  );
}

function findTaskSequenceEntry(
  entries: readonly TaskSequenceEntry[] | undefined,
  groupId: string | undefined,
  conversationId: string | undefined
): TaskSequenceEntry | undefined {
  if (!entries || !conversationId) return undefined;
  return entries.find(
    (entry) =>
      entry.conversationId === conversationId && (!groupId || entry.groupId === groupId)
  );
}

function sameSequenceEntryMeta(
  a: TaskSequenceEntry | undefined,
  b: TaskSequenceEntry | undefined
): boolean {
  if (a === b) return true;
  if (!a || !b) return false;
  return (
    a.conversationId === b.conversationId &&
    a.groupId === b.groupId &&
    a.workspaceId === b.workspaceId &&
    a.title === b.title &&
    a.archiveVersion === b.archiveVersion
  );
}

/**
 * The single entry for `(groupId, conversationId)` in the live list beside the
 * detail page or the Tasks page order it was opened from. Reordering other
 * Tasks in the list keeps the same snapshot reference so the conversation view
 * does not re-render.
 */
export function useTaskSequenceEntry(
  groupId: string | undefined,
  conversationId: string | undefined
): TaskSequenceEntry | undefined {
  const source = useContext(TaskSequenceSourceContext) ?? noSource;
  const cachedRef = useRef<TaskSequenceEntry | undefined>(undefined);
  const getLiveEntry = useCallback(() => {
    const found = findTaskSequenceEntry(source.get()?.entries, groupId, conversationId);
    if (sameSequenceEntryMeta(cachedRef.current, found)) {
      return cachedRef.current;
    }
    cachedRef.current = found;
    return found;
  }, [conversationId, groupId, source]);
  const live = useSyncExternalStore(source.subscribe, getLiveEntry, getLiveEntry);
  const router = useRouter({ warn: false });
  if (live) return live;
  const opened = router?.state?.location?.state?.taskSequence;
  return findTaskSequenceEntry(opened, groupId, conversationId);
}
