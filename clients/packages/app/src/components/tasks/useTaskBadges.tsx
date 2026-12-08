import { useCommaMessages } from "@comma/i18n/react";
import { useCallback, useMemo, type ReactNode } from "react";
import type { CommaTaskLabel, CommaTaskLabelCatalog } from "@comma/core/api-schemas";
import type { TaskLoop } from "@comma/core/contract";
import type { ProductInboxItem } from "@comma/core-client";
import { openNativePlatformExternalUrl } from "../../nativePlatformActions";
import { useTaskLabelsCatalog } from "../chat/tasks/labels/useTaskLabelsCatalog";
import {
  TaskLabelChip,
  TaskHostChip,
  TaskLabelOverflowChip,
  TaskPlatformChip,
  TaskPullRequestChip,
  TaskRequestChip,
  TaskScheduleChip,
  type TaskPullRequest,
} from "./taskChips";
import { taskLoopFilterKey } from "./taskLoopLabels";
import { requestPersonKey } from "./requestPeople";
import { TaskTogetherChip } from "../people/TogetherChip";
import { taskOriginKey, taskOriginLabel, type TaskOriginKey } from "./taskOrigin";
import type { TasksFilterLink } from "./taskChips";

/** Card metadata comes from the same owner projection as the task title. */
export interface TaskMeta {
  labels: readonly string[];
  clientPlatform?: string | undefined;
}

type LoadedTask = {
  conversationId: string;
  labels?: readonly string[] | undefined;
  clientPlatform?: string | undefined;
  /** Set on a coding Task that has a pull request. */
  pullRequest?: TaskPullRequest | undefined;
  /** Set on a Loop Task only. */
  loop?: TaskLoop | undefined;
  /** Set when a Comma-initiated Task runs on a connected Monoid (`still.fail`) station. */
  runsOn?: ProductInboxItem["runsOn"];
  /** Set on a Task a station hosts. */
  host?: TaskHostFacts | undefined;
  /** Set on a Task accepted from another person's request. */
  requestedBy?: ProductInboxItem["requestedBy"];
  /** Set on a Task together: the people it was started with. */
  together?: readonly string[] | undefined;
  /** A Task together: how many people it has, where `together` names only the first. */
  togetherCount?: number | undefined;
};

type TaskHostFacts = {
  machine: string | null;
  online: boolean | null;
  model: string | null;
};

export interface TaskBadges {
  catalog: CommaTaskLabelCatalog | undefined;
  catalogById: ReadonlyMap<string, CommaTaskLabel>;
  metaById: ReadonlyMap<string, TaskMeta>;
  renderTaskBadges: (task: {
    conversationId: string;
    origin?: string | undefined;
  }) => ReactNode;
  /** Who else is on a Task, for the Tasks Inbox rail: nothing on a Task of one's own. */
  renderTaskPeople: (task: {
    conversationId: string;
    origin?: string | undefined;
  }) => ReactNode;
}

/**
 * Home and Tasks read label membership directly from the shared inbox projection.
 * One Group catalog supplies names and colors, independent of the number of tasks.
 * Membership changes refresh the catalog to include newly created labels.
 */
export function useTaskBadges(
  groupId: string | undefined,
  tasks: readonly LoadedTask[],
  onOpen?: ((filter: TasksFilterLink) => void) | undefined
): TaskBadges {
  const labelIds = useMemo(
    () =>
      JSON.stringify(
        [...new Set(tasks.flatMap((task) => task.labels ?? []))].toSorted()
      ),
    [tasks]
  );
  const { catalog } = useTaskLabelsCatalog(groupId, true, labelIds);
  const catalogById = useMemo(() => {
    const byId = new Map<string, CommaTaskLabel>();
    for (const label of catalog?.labels ?? []) byId.set(label.id, label);
    return byId;
  }, [catalog]);
  const metaById = useMemo(
    () =>
      new Map(
        tasks.flatMap((task) =>
          task.labels === undefined
            ? []
            : [
                [
                  task.conversationId,
                  {
                    labels: task.labels,
                    clientPlatform: task.clientPlatform
                      ? ["macos", "windows", "linux", "ios", "android", "web"].includes(
                          task.clientPlatform
                        )
                        ? task.clientPlatform
                        : "unknown"
                      : undefined,
                  },
                ] as const,
              ]
        )
      ),
    [tasks]
  );
  const loops = useMemo(
    () =>
      new Map(
        tasks.flatMap((task) =>
          task.loop ? [[task.conversationId, task.loop] as const] : []
        )
      ),
    [tasks]
  );

  const pullRequests = useMemo(
    () =>
      new Map(
        tasks.flatMap((task) =>
          task.pullRequest ? [[task.conversationId, task.pullRequest] as const] : []
        )
      ),
    [tasks]
  );

  const runsOns = useMemo(
    () =>
      new Map(
        tasks.flatMap((task) =>
          task.runsOn ? [[task.conversationId, task.runsOn] as const] : []
        )
      ),
    [tasks]
  );

  const hosts = useMemo(
    () =>
      new Map(
        tasks.flatMap((task) =>
          task.host ? [[task.conversationId, task.host] as const] : []
        )
      ),
    [tasks]
  );

  const requesters = useMemo(
    () =>
      new Map(
        tasks.flatMap((task) =>
          task.requestedBy ? [[task.conversationId, task.requestedBy] as const] : []
        )
      ),
    [tasks]
  );

  const togethers = useMemo(
    () =>
      new Map(
        tasks.flatMap((task) =>
          task.together?.length
            ? [
                [
                  task.conversationId,
                  { people: task.together, total: task.togetherCount },
                ] as const,
              ]
            : []
        )
      ),
    [tasks]
  );

  const renderTaskBadges = useCallback(
    (task: { conversationId: string; origin?: string | undefined }): ReactNode => {
      const host = hosts.get(task.conversationId);
      const runsOn = runsOns.get(task.conversationId);
      const requestedBy = requesters.get(task.conversationId);
      const together = togethers.get(task.conversationId);
      const origin = taskOriginKey(task.origin);
      const loop = loops.get(task.conversationId);
      const pullRequest = pullRequests.get(task.conversationId);
      const labels =
        metaById
          .get(task.conversationId)
          ?.labels.flatMap((id) => catalogById.get(id) ?? []) ?? [];
      // A Task a station hosts says where it runs before its labels.
      if (host)
        return (
          <>
            <TaskHostChip host={host} nested testId="task-card-host" />
            {labels.length > 0 || pullRequest ? (
              <TaskBadgeChips
                labels={labels}
                onOpen={onOpen}
                origin={undefined}
                pullRequest={pullRequest}
              />
            ) : null}
          </>
        );
      if (
        labels.length === 0 &&
        !pullRequest &&
        !origin &&
        !loop &&
        !together &&
        !runsOn
      )
        return null;
      return (
        <TaskBadgeChips
          conversationId={task.conversationId}
          labels={labels}
          loop={loop}
          onOpen={onOpen}
          origin={origin}
          pullRequest={pullRequest}
          requestedBy={requestedBy}
          runsOn={runsOn}
          together={together?.people}
          togetherTotal={together?.total}
        />
      );
    },
    [
      catalogById,
      hosts,
      loops,
      metaById,
      onOpen,
      pullRequests,
      requesters,
      runsOns,
      togethers,
    ]
  );

  // The Tasks Inbox rail shows only who else is on a Task: the faces of a Task
  // together, or who sent the request it came from. A Task of one's own shows
  // nothing.
  const renderTaskPeople = useCallback(
    (task: { conversationId: string; origin?: string | undefined }): ReactNode => {
      const together = togethers.get(task.conversationId);
      if (together)
        return (
          <TaskTogetherChip
            conversationId={task.conversationId}
            people={together.people}
            total={together.total}
          />
        );
      const requestedBy = requesters.get(task.conversationId);
      if (taskOriginKey(task.origin) !== "task_request" || !requestedBy) return null;
      return (
        <TaskRequestChip
          avatar={
            requestedBy.avatar
              ? { source: "sender-avatar", ...requestedBy.avatar }
              : undefined
          }
          direction="from"
          iconOnly
          name={requestedBy.name}
          nested
          testId="task-inbox-row-request"
        />
      );
    },
    [requesters, togethers]
  );

  return { catalog, catalogById, metaById, renderTaskBadges, renderTaskPeople };
}

/**
 * The chips every Task card wears: the trigger type on a Loop Task, its labels, the
 * "+N labels" fold for squeezed list rows, its pull request, then its platform (or, for a Task from a request, who
 * sent it). With `onOpen` each chip opens the Tasks page narrowed to it; without, they are plain (a hover card).
 */
export function TaskBadgeChips({
  conversationId,
  labels,
  loop,
  onOpen,
  origin,
  pullRequest,
  requestedBy,
  runsOn,
  together,
  togetherTotal,
}: {
  /** The Task the chips are of; a Task together's faces read its Members on hover. */
  conversationId?: string | undefined;
  labels: readonly CommaTaskLabel[];
  /** A Loop Task: one a Loop runs or ran. */
  loop?: TaskLoop | undefined;
  onOpen?: ((filter: TasksFilterLink) => void) | undefined;
  origin: TaskOriginKey | undefined;
  /** A coding Task's pull request; with `onOpen` its chip opens it, as the other chips act. */
  pullRequest?: TaskPullRequest | undefined;
  /** Who sent the request the Task came from: its chip names them. */
  requestedBy?: ProductInboxItem["requestedBy"];
  /** Set when a Comma-initiated Task runs on a connected Monoid (`still.fail`) station. */
  runsOn?: ProductInboxItem["runsOn"];
  /** A Task together: the people it was started with, whose faces stand in for its platform. */
  together?: readonly string[] | undefined;
  /** How many people the Task together has, where `together` names only the first. */
  togetherTotal?: number | undefined;
}) {
  const messages = useCommaMessages();
  const isMonoid = runsOn?.kind === "stillfail";
  const showOriginChip =
    origin && !(isMonoid && (origin === "comma" || origin === "monoid"));
  // A squeezed row keeps two chips; the trigger chip takes the first place.
  const folded = labels.length - (loop ? 1 : 2);
  return (
    <>
      {loop ? (
        <TaskScheduleChip
          loop={loop}
          nested
          onOpen={
            onOpen ? () => onOpen({ schedule: taskLoopFilterKey(loop) }) : undefined
          }
          testId="task-card-schedule"
        />
      ) : null}
      {labels.map((label) => (
        <TaskLabelChip
          color={label.color}
          key={label.id}
          name={label.name}
          nested
          onOpen={onOpen ? () => onOpen({ label: label.id }) : undefined}
          testId="task-card-label"
        />
      ))}
      {folded > 0 ? <TaskLabelOverflowChip count={folded} /> : null}
      {pullRequest ? (
        <TaskPullRequestChip
          nested
          onOpen={
            onOpen
              ? () => void openNativePlatformExternalUrl(pullRequest.url)
              : undefined
          }
          pullRequest={pullRequest}
        />
      ) : null}
      {together && conversationId ? (
        <TaskTogetherChip
          conversationId={conversationId}
          people={together}
          total={togetherTotal}
        />
      ) : origin === "task_request" && requestedBy ? (
        <TaskRequestChip
          avatar={
            requestedBy.avatar
              ? { source: "sender-avatar", ...requestedBy.avatar }
              : undefined
          }
          direction="from"
          name={requestedBy.name}
          nested
          onOpen={
            onOpen
              ? () => onOpen({ request: requestPersonKey("from", requestedBy) })
              : undefined
          }
          testId="task-card-request"
        />
      ) : showOriginChip ? (
        <TaskPlatformChip
          label={taskOriginLabel(messages, origin)}
          nested
          onOpen={onOpen ? () => onOpen({ platform: origin }) : undefined}
          origin={origin}
          testId="task-card-platform"
        />
      ) : null}
      {isMonoid ? (
        <TaskPlatformChip
          label={runsOn.workspace || taskOriginLabel(messages, "monoid")}
          nested
          onOpen={onOpen ? () => onOpen({ platform: "monoid" }) : undefined}
          origin="monoid"
          testId="task-card-monoid"
        />
      ) : null}
    </>
  );
}
