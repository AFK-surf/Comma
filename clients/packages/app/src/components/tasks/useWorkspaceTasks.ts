import { getLocale } from "@comma/i18n";
import { useTaskArchive, useTaskClose, archiveDisabledReason } from "./useTaskArchive";
import { useCommaMessages } from "@comma/i18n/react";
import { useCommaLocale } from "@comma/i18n/react";
import {
  type ProductInboxHost,
  type ProductInboxItem,
  type ProductInboxListResult,
  type TaskLoop,
} from "@comma/core-client";
import {
  taskStatusBucket,
  type TaskWorkspaceTask,
} from "@comma/ui/components/task-workspace";
import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import {
  productInboxErrorMessage,
  useProductInboxProjection,
} from "../../product-inbox";
import {
  taskLoopStanding,
  taskLoopStop,
  taskLoopZoneClock,
  type TaskLoopZoneClock,
} from "./taskLoopLabels";
import { taskOriginKey, type TaskOriginKey } from "./taskOrigin";
import { useSelectWorkspace, useWorkspacePreference } from "../activeWorkspace";
import { useHeldWhileDisabled } from "../useHeldWhileDisabled";

/** Where a Task a station hosts runs (a station's own chat, listed from the Task index). */
export interface TaskHost {
  station: string;
  thread: string;
  /** The machine's name, where this device knows it; null else. */
  machine: string | null;
  /** Whether the machine is online, where this device knows it. */
  online: boolean | null;
  model: string | null;
}

export type TaskViewModel = TaskWorkspaceTask & {
  origin: TaskOriginKey | undefined;
  /** Set when a Comma-initiated Task runs on a connected Monoid (`still.fail`) station. */
  runsOn?: ProductInboxItem["runsOn"];
  /** Set on a Task a station hosts. */
  host?: TaskHost | undefined;
  labels?: readonly string[] | undefined;
  clientPlatform?: string | undefined;
  /** Set on a Task accepted from another person's request: who sent it. */
  requestedBy?: ProductInboxItem["requestedBy"];
  /** Set on a Task together: the people it was started with, whose faces its card wears. */
  together?: readonly string[] | undefined;
  /** A Task together: how many people it has, its host included, where `together` names only the first. */
  togetherCount?: number | undefined;
  /** Set on a Loop Task only: its cards wear the Loops chip. */
  loop?: TaskLoop | undefined;
  /** When the Task's latest run started (Unix milliseconds); absent for a Task from before it was kept. */
  runStartedAt?: number | undefined;
  /** When the Task was created (Unix milliseconds); absent where its server did not say. */
  createdAt?: number | undefined;
};

export interface UseWorkspaceTasksOptions {
  /**
   * Retains the host-owned ProductInbox projection while this surface is
   * active. A surface that stops (Home behind another page) keeps the Tasks it
   * showed and stops following them.
   */
  enabled?: boolean;
  /** Lists the Tasks the workspace's stations host too (the Tasks page and Home's rail open them). */
  stationTasks?: boolean;
}

export interface WorkspaceTasksState {
  activeGroupId: string | undefined;
  activeWorkspaceId: string | undefined;
  loadMore: () => Promise<void>;
  loadMoreState: { error?: () => string; pending: boolean };
  loading: boolean;
  result: ProductInboxListResult | null | undefined;
  retryTasks: () => void;
  taskLoadError: (() => string) | undefined;
  /** Why the list on show is the one this device kept: its last read failed. Said once for the list, not per Task. */
  taskSyncError: (() => string) | undefined;
  tasks: TaskViewModel[];
}

export function useWorkspaceTasks({
  enabled = true,
  stationTasks: withStationTasks = false,
}: UseWorkspaceTasksOptions = {}): WorkspaceTasksState {
  const locale = useCommaLocale();
  const archive = useTaskArchive();
  const closeTask = useTaskClose();
  const messages = useCommaMessages();
  // While disabled, every source holds the value it had when the surface was
  // last active, so nothing derived from it changes: a hidden rail does not
  // drop its cards and rebuild them, and a page switch renders none of them.
  const preference = useHeldWhileDisabled(enabled, useWorkspacePreference(enabled));
  const activeWorkspaceId = preference || undefined;
  const selectWorkspace = useSelectWorkspace();
  const [loadMoreState, setLoadMoreState] = useState<{
    error?: () => string;
    pending: boolean;
  }>({ pending: false });
  const projection = useProductInboxProjection({
    enabled: enabled && preference !== undefined,
    ...(activeWorkspaceId ? { workspaceId: activeWorkspaceId } : {}),
    hosted: withStationTasks,
  });
  const { refresh } = projection;
  const result = useHeldWhileDisabled(enabled, projection.result);

  useEffect(() => {
    const next = result?.activeWorkspaceId;
    if (next && next !== activeWorkspaceId) selectWorkspace(next);
  }, [activeWorkspaceId, result?.activeWorkspaceId, selectWorkspace]);

  const taskCache = useRef(new Map<string, TaskViewModel>());
  const tasks = useMemo(() => {
    if (!result) return [];
    const previous = taskCache.current;
    const next = new Map<string, TaskViewModel>();
    const loopClock = taskLoopZoneClock();
    const list = result.items
      .filter((item) => item.kind === "agent_task" && item.status !== "archived")
      .map((item) => {
        const fresh = toTaskViewModel(item, messages, locale, loopClock);
        fresh.archiveVersion = item.archiveVersion;
        // One the core says cannot be archived from here (a Task a station hosts) offers no archive.
        if (!item.unsupported?.includes("archive")) {
          fresh.archiveAction = {
            disabledReason: item.archiveAvailability?.allowed
              ? undefined
              : archiveDisabledReason(item.archiveAvailability?.reason, messages),
            run: () =>
              archive(
                {
                  id: item.conversationId,
                  group_id: item.groupId,
                  updated_at: item.archiveVersion,
                },
                "archive"
              ),
          };
          if (
            (item.together?.length ?? 0) > 0 &&
            (item.status === "active" ||
              item.status === "ready_for_review" ||
              item.status === "escalated") &&
            typeof item.archiveVersion === "number" &&
            item.archiveVersion > 0 &&
            item.runsOn?.kind !== "stillfail"
          ) {
            fresh.closeAction = {
              run: () =>
                closeTask({
                  id: item.conversationId,
                  group_id: item.groupId,
                  updated_at: item.archiveVersion,
                }),
            };
          }
        }
        const cached = previous.get(fresh.id);
        const model =
          cached &&
          cached.archiveVersion === fresh.archiveVersion &&
          sameTaskViewModel(cached, fresh) &&
          cached.archiveAction?.disabledReason ===
            fresh.archiveAction?.disabledReason &&
          Boolean(cached.closeAction) === Boolean(fresh.closeAction)
            ? cached
            : fresh;
        next.set(model.id, model);
        return model;
      });
    taskCache.current = next;
    return list;
  }, [result, archive, closeTask, locale, messages]);
  const selectedWorkspaceId = result?.activeWorkspaceId || activeWorkspaceId;
  const activeGroupId = useMemo(
    () =>
      result?.workspaces?.find((workspace) => workspace.id === selectedWorkspaceId)
        ?.group_id ??
      tasks.find((task) => task.workspaceId === selectedWorkspaceId)?.groupId,
    [result?.workspaces, selectedWorkspaceId, tasks]
  );

  const loadMore = useCallback(async () => {
    if (loadMoreState.pending || !result?.hasMore || !result.nextCursor) return;
    const workspaceId = result.activeWorkspaceId || activeWorkspaceId;
    if (!workspaceId) return;

    setLoadMoreState({ pending: true });
    try {
      await refresh({
        cursor: result.nextCursor,
        workspaceId,
      });
      setLoadMoreState({ pending: false });
    } catch (error) {
      // The core says why with the list's own error code.
      setLoadMoreState({
        error: () =>
          productInboxErrorMessage(
            (error as { code?: string }).code,
            getLocale(),
            (error as { status?: number }).status
          ),
        pending: false,
      });
    }
  }, [activeWorkspaceId, loadMoreState.pending, refresh, result]);

  const retryTasks = useCallback(() => {
    setLoadMoreState({ pending: false });
    void refresh({ workspaceId: activeWorkspaceId }).catch(() => undefined);
  }, [activeWorkspaceId, refresh]);
  const code = result?.errorCode;
  const status = result?.errorStatus;
  const errorText = useCallback(
    () => productInboxErrorMessage(code, getLocale(), status),
    [code, status]
  );
  const taskLoadError =
    result?.source === "error" || result?.source === "unavailable"
      ? errorText
      : undefined;
  const taskSyncError = result?.source === "cache" && code ? errorText : undefined;

  return {
    activeGroupId,
    activeWorkspaceId,
    loadMore,
    loadMoreState,
    loading: !result,
    result,
    retryTasks,
    taskLoadError,
    taskSyncError,
    tasks,
  };
}

function toTaskViewModel(
  item: ProductInboxItem,
  messages: ReturnType<typeof useCommaMessages>,
  locale: ReturnType<typeof useCommaLocale>,
  loopClock: TaskLoopZoneClock
): TaskViewModel {
  const host = item.host;
  const statusBucket = taskStatusBucket(item.status, {
    loopState: item.loop?.state,
  });
  const loopStop = taskLoopStop(statusBucket, item.loop, messages);
  const loopStanding = taskLoopStanding(
    statusBucket,
    item.loop,
    messages,
    locale,
    loopClock
  );
  return {
    activityStatus:
      item.status === "active" && item.meetingPhase
        ? `meeting_${item.meetingPhase}`
        : item.status,
    conversationId: item.conversationId,
    groupId: item.groupId,
    id: item.id,
    ...(item.latestAgentText ? { latestAgentText: item.latestAgentText } : {}),
    messages: [],
    origin: taskOriginKey(item.origin),
    ...(item.runsOn ? { runsOn: item.runsOn } : {}),
    labels: item.labels,
    clientPlatform: item.clientPlatform,
    ...(item.requestedBy ? { requestedBy: item.requestedBy } : {}),
    ...(item.together ? { together: item.together } : {}),
    ...(item.togetherCount === undefined ? {} : { togetherCount: item.togetherCount }),
    loop: item.loop,
    ...(loopStop === undefined ? {} : { loopStop }),
    ...(loopStanding === undefined ? {} : { loopStanding }),
    statusBucket,
    title: item.title,
    updatedAt: item.updatedAt,
    workspaceId: item.workspaceId,
    ...(item.runStartedAt === undefined ? {} : { runStartedAt: item.runStartedAt }),
    ...(item.createdAt === undefined ? {} : { createdAt: item.createdAt }),
    // A Task a station hosts: where it runs, and what runs it.
    ...(host ? { host: toTaskHost(host) } : {}),
    ...(host?.runtime === "codex" || host?.runtime === "claude"
      ? { worker: host.runtime }
      : {}),
  };
}

function toTaskHost(host: ProductInboxHost): TaskHost {
  return {
    station: host.station,
    thread: host.thread,
    machine: host.machine?.name ?? null,
    online: host.machine ? host.machine.online : null,
    model: host.model,
  };
}

function sameTaskViewModel(a: TaskViewModel, b: TaskViewModel): boolean {
  return (
    a.activityStatus === b.activityStatus &&
    a.conversationId === b.conversationId &&
    a.groupId === b.groupId &&
    a.latestAgentText === b.latestAgentText &&
    a.origin === b.origin &&
    a.runsOn?.kind === b.runsOn?.kind &&
    a.runsOn?.deviceId === b.runsOn?.deviceId &&
    a.runsOn?.workspace === b.runsOn?.workspace &&
    a.clientPlatform === b.clientPlatform &&
    a.requestedBy?.id === b.requestedBy?.id &&
    a.requestedBy?.name === b.requestedBy?.name &&
    a.requestedBy?.avatar?.revision === b.requestedBy?.avatar?.revision &&
    a.together?.join(",") === b.together?.join(",") &&
    a.togetherCount === b.togetherCount &&
    (a.labels === b.labels ||
      (a.labels !== undefined &&
        b.labels !== undefined &&
        a.labels.length === b.labels.length &&
        a.labels.every((label, index) => label === b.labels?.[index]))) &&
    sameLoop(a.loop, b.loop) &&
    a.runStartedAt === b.runStartedAt &&
    a.createdAt === b.createdAt &&
    a.statusBucket === b.statusBucket &&
    a.loopStop?.text === b.loopStop?.text &&
    a.loopStop?.failed === b.loopStop?.failed &&
    a.loopStanding?.kind === b.loopStanding?.kind &&
    a.loopStanding?.text === b.loopStanding?.text &&
    a.loopStanding?.title === b.loopStanding?.title &&
    a.loopStanding?.nextRunText === b.loopStanding?.nextRunText &&
    a.title === b.title &&
    a.updatedAt === b.updatedAt &&
    a.workspaceId === b.workspaceId &&
    a.worker === b.worker &&
    a.host?.machine === b.host?.machine &&
    a.host?.online === b.host?.online &&
    a.host?.model === b.host?.model
  );
}

/** Each topic value is a new object; a Loop changes when one of its facts does. */
function sameLoop(a: TaskLoop | undefined, b: TaskLoop | undefined) {
  return a === b || JSON.stringify(a) === JSON.stringify(b);
}
