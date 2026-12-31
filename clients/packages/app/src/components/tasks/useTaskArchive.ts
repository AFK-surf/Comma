import { coreErrorMessage } from "@comma/core/request-failure";
import {
  useCall,
  useTopic,
  type TaskSummariesValue,
  type TaskSummary,
} from "@comma/core-client";
import { useCommaMessages } from "@comma/i18n/react";
import { toast } from "@comma/ui/components/toast";
import { type TaskArchiveAction } from "@comma/ui/components/task-workspace/TaskArchiveMenu";
import { useCallback, useMemo, useRef } from "react";

const NONE: ReadonlyMap<string, TaskSummary> = new Map();

/**
 * The facts of Tasks a surface refers to, by id, as the core keeps them
 * (`taskSummaries`): the list's when it has them, else the account's summary
 * cache. `fetch: false` reads nothing and shows what is known. An unchanged
 * Task keeps its object.
 */
export function useTaskSummaries(
  groupId: string,
  ids: readonly string[],
  options: { fetch?: boolean } = {}
): ReadonlyMap<string, TaskSummary> {
  return useTaskSummariesState(groupId, ids, options).summaries;
}

/**
 * The same facts, and whether they are settled: every id is known, or the
 * server has answered for it, so a missing one is gone rather than still being
 * read. No ids are settled at once.
 */
export function useTaskSummariesState(
  groupId: string,
  ids: readonly string[],
  { fetch = true }: { fetch?: boolean } = {}
): { summaries: ReadonlyMap<string, TaskSummary>; settled: boolean } {
  const key = [...new Set(ids.filter(Boolean))].toSorted().join(",");
  const { value } = useTopic(
    groupId && key
      ? {
          topic: "taskSummaries",
          group: groupId,
          ids: key,
          ...(fetch ? {} : { peek: "1" }),
        }
      : null
  );
  // Another set of ids is another topic: until its first value, what the
  // last one said of the same Group stands.
  const last = useRef<{ groupId: string; value: TaskSummariesValue } | null>(null);
  if (value) last.current = { groupId, value };
  const shown =
    groupId && key
      ? (value ?? (last.current?.groupId === groupId ? last.current.value : undefined))
      : undefined;
  const summaries = useMemo(
    () =>
      shown ? new Map(shown.summaries.map((summary) => [summary.id, summary])) : NONE,
    [shown]
  );
  const settled = !key || (value !== undefined && value !== null && !value.pending);
  return useMemo(() => ({ summaries, settled }), [summaries, settled]);
}

/** One Task's facts: the caller renders again only when they change. */
export function useTaskSummary(
  groupId: string,
  conversationId: string,
  options: { fetch?: boolean } = {}
): TaskSummary | undefined {
  return useTaskSummaries(groupId, conversationId ? [conversationId] : [], options).get(
    conversationId
  );
}

/**
 * Archives or unarchives a Task through the core (`tasks.archive`): the list
 * stops showing an archived Task at once, and the server's answer decides
 * whether it stays gone. Says how it went.
 */
export function useTaskArchive() {
  const call = useCall();
  const messages = useCommaMessages();
  return useCallback(
    async (
      task: Pick<TaskSummary, "id" | "group_id" | "updated_at">,
      action: "archive" | "unarchive"
    ) => {
      try {
        if (!task.updated_at) throw new Error(messages.tasks_archive_unavailable());
        const changed = await call("tasks.archive", {
          group: task.group_id,
          conversation: task.id,
          action,
          version: task.updated_at,
        });
        // Another change of this Task was already under way: it says how it went.
        if (!changed) return;
        toast.success(() =>
          action === "archive"
            ? messages.tasks_archive_success()
            : messages.tasks_unarchive_success()
        );
      } catch (error) {
        toast.error(() =>
          !task.updated_at
            ? messages.tasks_archive_unavailable()
            : coreErrorMessage(error, messages.tasks_archive_failed)
        );
        throw error;
      }
    },
    [call, messages]
  );
}

/**
 * Ends an open hosted collaborative Task as `cancelled` through the core (`tasks.setStatus`).
 */
export function useTaskClose() {
  const call = useCall();
  const messages = useCommaMessages();
  return useCallback(
    async (task: Pick<TaskSummary, "id" | "group_id" | "updated_at">) => {
      try {
        if (!task.updated_at) throw new Error(messages.task_requests_failed());
        const changed = await call("tasks.setStatus", {
          group: task.group_id,
          conversation: task.id,
          status: "cancelled",
          version: task.updated_at,
        });
        if (!changed) return;
        toast.success(() => messages.people_collab_closed_toast());
      } catch (error) {
        toast.error(() => messages.task_requests_failed());
        throw error;
      }
    },
    [call, messages]
  );
}

export function archiveDisabledReason(
  reason: string | null | undefined,
  messages: ReturnType<typeof useCommaMessages>
): string {
  switch (reason) {
    case "not_finished":
      return messages.tasks_archive_not_finished();
    default:
      return messages.tasks_archive_unavailable();
  }
}

export function useArchiveAction(group: string, id: string): TaskArchiveAction {
  const summary = useTaskSummary(group, id),
    change = useTaskArchive(),
    messages = useCommaMessages();
  return useMemo(
    () => ({
      disabledReason: summary?.archive_availability?.allowed
        ? undefined
        : archiveDisabledReason(summary?.archive_availability?.reason, messages),
      run: async () => {
        if (summary) await change(summary, "archive");
      },
    }),
    [change, messages, summary]
  );
}
