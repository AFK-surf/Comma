import {
  useCall,
  useTopic,
  type Collaboration,
  type TaskRequestContact,
  type TaskRequestIncoming,
  type TaskRequestSent,
} from "@comma/core-client";
import {
  taskStatusBucket,
  taskStatusBucketLabel,
  type CommaLocale,
  type TaskStatusBucket,
} from "@comma/i18n";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { Button, ButtonGroup } from "@comma/ui/components/Button";
import { Dialog } from "@comma/ui/components/dialog";
import {
  ArchiveIcon,
  ChevronTriangleDownSmallIcon,
  CircleCheckIcon,
  CircleMinusOutlineIcon,
  CircleXIcon,
  NoteTextIcon,
  MoreHorizontalIcon,
  ResetIcon,
  TrashCanIcon,
} from "@comma/ui/components/icons";
import { Menu, MenuItem, MenuPopover, MenuTrigger } from "@comma/ui/components/menu";
import { taskStatusIcon } from "@comma/ui/components/task-workspace";
import { TaskListItem } from "@comma/ui/components/TaskListItem";
import { taskRequestAcceptBillingFailure } from "../billing/billingError";
import { toast } from "@comma/ui/components/toast";
import { cx } from "@comma/ui/components/utils";
import { useNavigate } from "@tanstack/react-router";
import { useContext, useMemo, useState, type ReactNode } from "react";
import { useWorkspacePreference } from "../activeWorkspace";
import { CommaAuthContext } from "../auth-context";
import {
  chatSidebarHostKey,
  peopleSidebarHost,
  useOptionalChatSidebarActions,
} from "../chat-sidebar/ChatSidebarContext";
import { formatCompactRelative } from "../inbox/InboxGroup";
import {
  sentSenderStatus,
  sentStatusBucket,
  sentStatusLabel,
} from "../inbox/TaskRequestInbox";
import { openTaskTarget } from "../tasks/openTaskTarget";
import { taskSequenceEntry, type TaskSequenceEntry } from "../tasks/taskSequence";
import { useWorkspaceTasks, type TaskViewModel } from "../tasks/useWorkspaceTasks";
import { AvatarStack, type Face } from "./AvatarStack";

/** How a Task concerns the person: done together, or handed to one Comma by the other. */
type Kind = "together" | "request";

type RowAction = {
  kind:
    | "archive"
    | "complete"
    | "cancel"
    | "close"
    | "withdraw"
    | "decline"
    | "delete"
    | "leave";
  label: string;
  run: () => void;
};

type Row = {
  key: string;
  kind: Kind;
  title: string;
  /** Where it stands; unknown for a Task together another person hosts (its status is theirs to read). */
  bucket: TaskStatusBucket | undefined;
  /** It waits for the account (an invite or a request to answer). */
  waiting: boolean;
  /** It waits for the other person: a request the account sent, not yet answered. */
  asked?: boolean;
  /** Milliseconds. */
  at: number;
  badge: ReactNode;
  /** Said instead of the time when the row ended without a Task (declined, expired). */
  word?: string | undefined;
  /** Actions offered in the row's context menu and trailing hover menu button. */
  actions?: readonly RowAction[] | undefined;
  /** The Task conversation this row opens, when it opens one (used for next/previous task stepping). */
  taskEntry?: TaskSequenceEntry | undefined;
  /** Non-task navigation fallback (pending invites, sent/unaccepted requests). */
  open?: (() => void) | undefined;
};

const FOLDED_DONE = 5;

type Known = { id: string; name: string | null; avatar?: Face["avatar"] };

const faces = (people: (Known | null)[]): Face[] =>
  people.flatMap((face) =>
    face
      ? [{ id: face.id, name: face.name, email: null, avatar: face.avatar ?? null }]
      : []
  );

/** The latest first. */
const byTime = (a: Row, b: Row) => b.at - a.at;

const archiveHostedTask = (task: TaskViewModel) => {
  const action = task.archiveAction;
  if (!action || action.disabledReason) return;
  void action.run().catch(() => undefined);
};

/**
 * Everything the account has to do with one person, on their page: the Tasks together it hosts with them, those they
 * or a third person host with both of them, and the requests either sent the other's Comma. One compact list, what
 * waits for the account and what runs first, the latest first; ended ones last, folded past five. A filter shows only
 * when there are both kinds.
 */
export function PersonTasks({ person }: { person: TaskRequestContact }) {
  const m = useCommaMessages();
  const locale = useCommaLocale();
  const call = useCall();
  const navigate = useNavigate();
  const sidebar = useOptionalChatSidebarActions();
  const own = useWorkspacePreference();
  const { tasks } = useWorkspaceTasks();
  const collaborations = useTopic({ topic: "collaborations" }).value?.items ?? [];
  const requests = useTopic(
    own !== undefined ? { topic: "taskRequests", prefer: own } : null
  ).value;
  const workspace = requests?.workspace ?? own;
  const [filter, setFilter] = useState<Kind | "all">("all");
  const [folds, setFolds] = useState<Record<string, boolean>>({});
  const [optimisticallyArchived, setOptimisticallyArchived] = useState<
    ReadonlySet<string>
  >(() => new Set());
  const [leavingIds, setLeavingIds] = useState<ReadonlySet<string>>(() => new Set());
  const name = person.name || person.email || "";
  const auth = useContext(CommaAuthContext);
  const requestFailed = (failure: unknown) => {
    const billingError = taskRequestAcceptBillingFailure(failure, m);
    if (billingError) {
      toast.error(billingError);
      return;
    }
    if ((failure as { code?: string } | null)?.code === "task_request_closed") {
      toast(m.task_requests_no_longer_waiting());
      void call("taskRequests.refresh", {}).catch(() => undefined);
      return;
    }
    toast.error(m.task_requests_failed());
  };
  // Looked up per row: by id, once per list.
  const peopleById = useMemo(
    () => new Map((requests?.people ?? []).map((p) => [p.id, p])),
    [requests?.people]
  );
  const tasksById = useMemo(
    () => new Map(tasks.map((task) => [task.conversationId, task])),
    [tasks]
  );
  // A person of a Task by their id, with their avatar where People has it.
  const known = (id: string, fallback: string | null = null): Known => {
    if (id === auth?.userId)
      return {
        id,
        name: auth.userDisplayName || auth.userEmail || null,
        avatar: auth.avatarRevision
          ? { source: "avatar", revision: auth.avatarRevision }
          : null,
      };
    if (id === person.id) return { id, name, avatar: person.avatar };
    // A seat given by email: shown as one, never by its address.
    if (id.includes("@")) return { id, name: "@" };
    const contact = peopleById.get(id);
    return {
      id,
      // Someone outside the account's People: by the name the Task gave.
      name: contact?.name ?? contact?.email ?? fallback,
      avatar: contact?.avatar ?? null,
    };
  };

  const archiveReceivedTask = (task: TaskViewModel) => {
    const action = task.archiveAction;
    if (!action || action.disabledReason) return;
    const id = task.conversationId;
    setOptimisticallyArchived((prev) => {
      const next = new Set(prev);
      next.add(id);
      return next;
    });
    void action.run().catch(() => {
      setOptimisticallyArchived((prev) => {
        if (!prev.has(id)) return prev;
        const next = new Set(prev);
        next.delete(id);
        return next;
      });
    });
  };

  const updateSent = (requestId: string, action: "complete" | "cancel" | "archive") => {
    void call("taskRequests.updateSent", {
      request: requestId,
      action,
      ...(own ? { workspace: own } : {}),
    }).then(() => {
      if (action === "archive") toast.success(m.tasks_archive_success());
    }, requestFailed);
  };

  const closeHostedCollaboration = (task: TaskViewModel) => {
    if (!task.archiveVersion) return;
    void call("tasks.setStatus", {
      group: task.groupId,
      conversation: task.conversationId,
      status: "cancelled",
      version: task.archiveVersion,
    }).then(
      (changed) => {
        if (!changed) return;
        toast.success(m.people_collab_closed_toast());
        if (sidebar && own) {
          sidebar.closeChat(
            peopleSidebarHost(own),
            chatSidebarHostKey({
              conversationId: task.conversationId,
              groupId: task.groupId,
              workspaceId: own,
            })
          );
        }
      },
      () => toast.error(m.task_requests_failed())
    );
  };

  const leaveCollaboration = (item: Collaboration) => {
    setLeavingIds((prev) => {
      const next = new Set(prev);
      next.add(item.id);
      return next;
    });
    const clearLeaving = () => {
      setLeavingIds((prev) => {
        if (!prev.has(item.id)) return prev;
        const next = new Set(prev);
        next.delete(item.id);
        return next;
      });
    };
    void call("collaborations.answer", { id: item.id, answer: "leave" }).then(
      () => {
        clearLeaving();
        toast.success(m.people_member_left_toast());
        if (sidebar && own) {
          sidebar.closeChat(
            peopleSidebarHost(own),
            chatSidebarHostKey({
              conversationId: item.task.id,
              groupId: item.task.group_id,
              workspaceId: own,
            })
          );
        }
      },
      () => {
        clearLeaving();
        toast.error(m.task_requests_failed());
      }
    );
  };

  const rows: Row[] = [
    // Tasks together the account hosts with them.
    ...tasks
      .filter((task) => task.together?.includes(person.id))
      .map((task): Row => {
        const actions: RowAction[] = [];
        if (
          (task.statusBucket === "in_progress" ||
            task.statusBucket === "needs_review") &&
          typeof task.archiveVersion === "number" &&
          task.archiveVersion > 0 &&
          task.runsOn?.kind !== "stillfail" &&
          !task.host
        ) {
          actions.push({
            kind: "close",
            label: m.people_collab_close(),
            run: () => closeHostedCollaboration(task),
          });
        }
        if (task.archiveAction && !task.archiveAction.disabledReason) {
          actions.push({
            kind: "archive",
            label: m.tasks_archive(),
            run: () => archiveHostedTask(task),
          });
        }
        return {
          key: `host:${task.conversationId}`,
          kind: "together",
          title: task.title,
          bucket: task.statusBucket,
          waiting: false,
          at: task.updatedAt,
          badge: (
            <AvatarStack
              max={3}
              size="compact"
              surface="row"
              // The account hosts it: its face first, then everyone it was started with.
              people={faces(
                [auth?.userId, ...(task.together ?? [])]
                  .filter((id): id is string => typeof id === "string")
                  .filter((id, i, ids) => ids.indexOf(id) === i)
                  .map((id) => known(id))
              )}
              total={task.togetherCount}
            />
          ),
          ...(actions.length > 0 ? { actions } : {}),
          taskEntry: taskSequenceEntry({
            conversationId: task.conversationId,
            groupId: task.groupId,
            workspaceId: task.workspaceId,
          }),
        };
      }),
    // Tasks together they, or a third person, host with both of them.
    ...collaborations
      .filter(
        (item: Collaboration) =>
          (item.status === "active" || item.status === "invited") &&
          !leavingIds.has(item.id) &&
          (item.host?.id === person.id ||
            item.members.some(
              (member) => member.status === "active" && member.person?.id === person.id
            ))
      )
      .map(
        (item): Row => ({
          key: `member:${item.id}`,
          kind: "together",
          title: item.title,
          bucket: item.task_status ? taskStatusBucket(item.task_status) : undefined,
          waiting: item.status === "invited",
          at: (item.invited_at ?? 0) * 1000,
          badge: (
            <AvatarStack
              max={3}
              size="compact"
              surface="row"
              people={faces(
                [
                  item.host,
                  ...item.members
                    .filter((member) => member.status === "active")
                    .map((member) => member.person),
                ].map((face) => {
                  if (!face) return null;
                  const resolved = known(face.id, face.name);
                  if (resolved.avatar || !face.avatar_id) return resolved;
                  return {
                    ...resolved,
                    avatar: {
                      source: "collaboration-avatar" as const,
                      group: item.task.group_id,
                      task: item.task.id,
                      user: face.id,
                      revision: face.avatar_id,
                    },
                  };
                })
              )}
            />
          ),
          ...(item.status === "active"
            ? {
                actions: [
                  {
                    kind: "leave" as const,
                    label: m.people_member_leave(),
                    run: () => leaveCollaboration(item),
                  },
                ],
              }
            : {}),
          ...(item.status === "invited"
            ? { open: () => void navigate({ to: "/inbox" }) }
            : {
                taskEntry: taskSequenceEntry({
                  conversationId: item.task.id,
                  groupId: item.task.group_id,
                  // Opened in the account's own Workspace: only the Task itself is the host's.
                  workspaceId: own ?? item.task.workspace_id,
                }),
              }),
        })
      ),
    // What they asked of the account's Comma.
    ...(requests?.received ?? [])
      .filter((request: TaskRequestIncoming) => {
        if (request.sender?.id !== person.id) return false;
        if (request.recipient_archived_at != null) return false;
        if (request.status === "accepted" && request.task) {
          if (
            optimisticallyArchived.has(request.task.id) ||
            (!tasksById.has(request.task.id) && request.task_status === "archived")
          ) {
            return false;
          }
        }
        return true;
      })
      .map((request): Row => {
        const task = request.task ? tasksById.get(request.task.id) : undefined;
        const ended = ["declined", "withdrawn", "expired"].includes(request.status);
        const actions: RowAction[] = [];
        if (request.status === "pending" && workspace) {
          actions.push({
            kind: "decline",
            label: m.task_requests_decline(),
            run: () =>
              void call("taskRequests.decline", {
                workspace,
                request: request.id,
              }).catch(requestFailed),
          });
        } else if (
          request.status === "accepted" &&
          task?.archiveAction &&
          !task.archiveAction.disabledReason
        ) {
          actions.push({
            kind: "archive",
            label: m.tasks_archive(),
            run: () => archiveReceivedTask(task),
          });
        } else if (ended && workspace) {
          actions.push({
            kind: "archive",
            label: m.task_requests_archive(),
            run: () =>
              void call("taskRequests.archiveIncoming", {
                workspace,
                request: request.id,
              }).then(() => toast.success(m.tasks_archive_success()), requestFailed),
          });
        }
        return {
          key: `from:${request.id}`,
          kind: "request",
          title: request.title,
          bucket:
            task?.statusBucket ??
            (request.task_status
              ? taskStatusBucket(request.task_status)
              : ended
                ? "cancelled"
                : undefined),
          waiting: request.status === "pending",
          at: task?.updatedAt ?? (request.created_at ?? 0) * 1000,
          badge: (
            <AvatarStack
              people={faces([known(person.id)])}
              size="compact"
              surface="row"
            />
          ),
          word:
            request.status === "declined"
              ? m.task_requests_status_declined()
              : request.status === "expired"
                ? m.task_requests_status_expired()
                : request.status === "withdrawn"
                  ? m.task_requests_status_withdrawn()
                  : undefined,
          ...(actions.length > 0 ? { actions } : {}),
          ...(request.task?.group_id && own
            ? {
                taskEntry: taskSequenceEntry({
                  conversationId: request.task.id,
                  groupId: request.task.group_id,
                  workspaceId: own,
                }),
              }
            : {
                open: () =>
                  void navigate({
                    params: { requestId: request.id },
                    to: "/inbox/request/$requestId",
                  }),
              }),
        };
      }),
    // What the account asked of their Comma.
    ...(requests?.sent ?? [])
      .filter(
        (sent: TaskRequestSent) =>
          sent.workspace?.owner?.id === person.id &&
          sent.status !== "withdrawn" &&
          sentSenderStatus(sent) !== "archived"
      )
      .map((sent): Row => {
        const senderState = sentSenderStatus(sent);
        const actions: RowAction[] = [];
        if (senderState === "pending") {
          actions.push({
            kind: "withdraw",
            label: m.task_requests_withdraw(),
            run: () =>
              void call("taskRequests.withdraw", {
                request: sent.id,
                ...(own ? { workspace: own } : {}),
              }).catch(requestFailed),
          });
        } else {
          if (
            sent.status === "accepted" &&
            (senderState === "accepted" ||
              senderState === "replied" ||
              senderState === "cancelled")
          ) {
            actions.push({
              kind: "complete",
              label: m.task_requests_mark_done(),
              run: () => updateSent(sent.id, "complete"),
            });
          }
          if (
            sent.status === "accepted" &&
            (senderState === "accepted" ||
              senderState === "replied" ||
              senderState === "completed")
          ) {
            actions.push({
              kind: "cancel",
              label: m.task_requests_cancel(),
              run: () => updateSent(sent.id, "cancel"),
            });
          }
          actions.push({
            kind: "archive",
            label: m.task_requests_archive(),
            run: () => updateSent(sent.id, "archive"),
          });
          actions.push({
            kind: "delete",
            label: m.task_requests_delete(),
            run: () =>
              void call("taskRequests.hide", {
                request: sent.id,
                ...(own ? { workspace: own } : {}),
              }).catch(requestFailed),
          });
        }
        return {
          key: `to:${sent.id}`,
          kind: "request",
          title: sent.title,
          bucket: sentStatusBucket(sent),
          waiting: false,
          asked: senderState === "pending",
          at: (sent.task_updated_at ?? sent.decided_at ?? sent.created_at ?? 0) * 1000,
          badge: (
            <AvatarStack
              people={faces([known(person.id)])}
              size="compact"
              surface="row"
            />
          ),
          word:
            sent.status === "declined" ||
            sent.status === "expired" ||
            senderState === "pending"
              ? sentStatusLabel(sent, m, locale)
              : undefined,
          ...(actions.length > 0 ? { actions } : {}),
          open: () =>
            void navigate({
              params: { requestId: sent.id },
              to: "/inbox/request/$requestId",
            }),
        };
      }),
  ];

  if (rows.length === 0) return null;
  const both =
    rows.some((r) => r.kind === "together") && rows.some((r) => r.kind === "request");
  // With one kind only the filter is hidden: it shows everything, whatever was chosen before.
  const shown = rows.filter((row) => !both || filter === "all" || row.kind === filter);
  // As the Tasks list groups them: what waits for the account first, then by status. A status the account cannot read
  // (a Task together another person hosts) and a request the other person has not answered yet count as running.
  const groups: {
    id: string;
    label: string;
    icon: ReactNode;
    rows: Row[];
  }[] = [
    {
      id: "waiting",
      label: m.people_tasks_waiting(),
      icon: <NoteTextIcon className="text-orange-500" />,
      rows: shown.filter((row) => row.waiting),
    },
    ...(["in_progress", "loops", "needs_review", "done", "cancelled"] as const).map(
      (bucket) => ({
        id: bucket,
        label: taskStatusBucketLabel(bucket, locale),
        icon: taskStatusIcon(bucket, { spins: false }),
        rows: shown.filter(
          (row) =>
            !row.waiting &&
            (row.bucket === "archived" ? "done" : (row.bucket ?? "in_progress")) ===
              bucket
        ),
      })
    ),
  ].filter((group) => group.rows.length > 0);

  const orderedGroups = groups.map((group) => {
    // Ended ones stay out of the way once there are many.
    const open =
      folds[group.id] ??
      !(["done", "cancelled"].includes(group.id) && group.rows.length > FOLDED_DONE);
    return {
      ...group,
      open,
      sortedRows: group.rows.toSorted(byTime),
    };
  });

  const seenTaskIds = new Set<string>();
  const taskSequence: TaskSequenceEntry[] = [];
  for (const group of orderedGroups) {
    if (!group.open) continue;
    for (const row of group.sortedRows) {
      if (!row.taskEntry || seenTaskIds.has(row.taskEntry.conversationId)) continue;
      seenTaskIds.add(row.taskEntry.conversationId);
      taskSequence.push(row.taskEntry);
    }
  }

  const openRow = (row: Row) => {
    if (row.taskEntry) {
      // In the right sidebar first, beside the person; its expand button opens the Task's own page.
      if (sidebar && own) {
        sidebar.openChat(peopleSidebarHost(own), {
          conversationId: row.taskEntry.conversationId,
          groupId: row.taskEntry.groupId,
          kind: "agent_task",
          title: row.title,
          workspaceId: row.taskEntry.workspaceId,
        });
        return;
      }
      void navigate({
        ...openTaskTarget(row.taskEntry),
        ...(taskSequence.length > 0 ? { state: { taskSequence } } : {}),
      });
      return;
    }
    row.open?.();
  };

  const line = (row: Row) => (
    <PersonTaskRow
      key={row.key}
      locale={locale}
      onOpen={() => openRow(row)}
      row={row}
    />
  );

  return (
    <section className="flex flex-col gap-sm" data-testid="person-tasks">
      <div className="flex items-center justify-between gap-md px-lg">
        <h3 className="m-0 flex items-baseline gap-sm text-sm font-medium text-primary">
          {m.people_detail_tasks()}
          <span className="font-mono text-sm tabular-nums text-quaternary">
            {rows.length}
          </span>
        </h3>
        {both ? (
          <ButtonGroup
            aria-label={m.people_detail_tasks()}
            items={[
              { id: "all", label: m.people_tasks_all() },
              { id: "together", label: m.people_task_together() },
              { id: "request", label: m.people_tasks_requests() },
            ]}
            onChange={(id) => setFilter(id as typeof filter)}
            size="medium"
            value={filter}
            variant="segmented"
          />
        ) : null}
      </div>
      {orderedGroups.map((group) => {
        const { open, sortedRows } = group;
        return (
          <div className="flex flex-col" key={group.id}>
            {/* The group's header is a row like its Tasks: its status icon over theirs, its name over their titles. */}
            <TaskListItem
              aria-expanded={open}
              as="button"
              className="bg-secondary"
              data-testid="person-task-group"
              icon={group.icon}
              layout="sidebar"
              onClick={() => setFolds((all) => ({ ...all, [group.id]: !open }))}
              onMouseDown={(event) => event.preventDefault()}
              tail={
                <ChevronTriangleDownSmallIcon
                  className={cx("size-3.5 text-quaternary", !open && "rotate-180")}
                />
              }
              title={
                <span className="font-medium">
                  {group.label}
                  <span className="ms-sm font-mono font-normal tabular-nums text-quaternary">
                    {group.rows.length}
                  </span>
                </span>
              }
              titleIdentity={group.id}
            />
            {open ? sortedRows.map(line) : null}
          </div>
        );
      })}
    </section>
  );
}

const actionIcon = (kind: RowAction["kind"]) => {
  switch (kind) {
    case "archive":
      return <ArchiveIcon />;
    case "complete":
      return <CircleCheckIcon />;
    case "cancel":
    case "close":
      return <CircleXIcon />;
    case "delete":
      return <TrashCanIcon />;
    case "withdraw":
      return <ResetIcon />;
    case "decline":
      return <CircleXIcon />;
    case "leave":
      return <CircleMinusOutlineIcon />;
  }
};

/**
 * One row of a person's Tasks: opens the Task or request, and for actionable rows offers archive/complete/cancel/
 * withdraw/decline/delete/leave via both right-click context menu and a quiet hover/focus menu button in the tail slot.
 */
function PersonTaskRow({
  locale,
  onOpen,
  row,
}: {
  locale: CommaLocale;
  onOpen: () => void;
  row: Row;
}) {
  const m = useCommaMessages();
  const [menuOpen, setMenuOpen] = useState(false);
  const [confirming, setConfirming] = useState<"delete" | "leave" | "close" | null>(
    null
  );
  const actions = row.actions;
  const hasActions = Boolean(actions && actions.length > 0);
  const deleteAction = actions?.find((action) => action.kind === "delete");
  const leaveAction = actions?.find((action) => action.kind === "leave");
  const closeAction = actions?.find((action) => action.kind === "close");
  const triggerAction = (key: string | number) => {
    const picked = actions?.find((action) => action.kind === String(key));
    if (!picked) return;
    if (
      picked.kind === "delete" ||
      picked.kind === "leave" ||
      picked.kind === "close"
    ) {
      setConfirming(picked.kind);
      return;
    }
    picked.run();
  };
  const menuItems = hasActions
    ? actions!.map((action) => (
        <MenuItem
          contentClassName="h-8"
          gutter="none"
          icon={actionIcon(action.kind)}
          id={action.kind}
          key={action.kind}
          tone={
            action.kind === "delete" ||
            action.kind === "leave" ||
            action.kind === "close"
              ? "destructive"
              : "default"
          }
        >
          {action.label}
        </MenuItem>
      ))
    : null;

  const item = (
    <TaskListItem
      as="button"
      badges={<span className="flex w-16 justify-end">{row.badge}</span>}
      className={cx(
        // The faces' cut-out ring follows the row's own fill, so no light halo shows on a filled row.
        "[--comma-face-ring:var(--color-main-panel-bg)] hover:[--comma-face-ring:var(--color-sidebar-bg-item)] data-[context-menu-open=true]:[--comma-face-ring:var(--color-sidebar-bg-item)] data-[selected=true]:[--comma-face-ring:var(--color-sidebar-bg-item)]",
        hasActions && "min-w-0 flex-1"
      )}
      {...(hasActions && menuItems
        ? {
            contextMenu: {
              "aria-label": m.inbox_item_actions(),
              children: menuItems,
              className: "bg-popup-secondary px-sm py-sm shadow-2xl",
              onAction: triggerAction,
            },
          }
        : {})}
      data-testid="person-task"
      icon={
        row.waiting || row.asked ? (
          // As Inbox marks a request: orange while the account must answer it, quiet while the other person must.
          <NoteTextIcon
            className={row.waiting ? "text-orange-500" : "text-quaternary"}
          />
        ) : (
          taskStatusIcon(row.bucket ?? "in_progress", {
            spins: row.bucket !== undefined,
          })
        )
      }
      layout="sidebar"
      onClick={onOpen}
      // A press opens the Task beside the list and leaves no pressed look on the row: the mouse does not focus it,
      // so no focus ring stays on it (Tab still does).
      onMouseDown={(event) => event.preventDefault()}
      selected={menuOpen}
      tail={
        // A word (waiting, declined) is a state, not a time: a quiet pill, apart from the times beside it.
        <span
          className={cx(
            "flex w-18 justify-end",
            hasActions &&
              "transition-opacity group-hover/person-task:opacity-0 group-focus-within/person-task:opacity-0 group-data-[menu-open=true]/person-task:opacity-0"
          )}
        >
          {row.word ? (
            <span className="rounded-full bg-secondary px-sm py-xxs text-xs font-normal text-tertiary">
              {row.word}
            </span>
          ) : (
            <span className="tabular-nums">
              {row.at ? formatCompactRelative(row.at, locale) : ""}
            </span>
          )}
        </span>
      }
      title={row.title}
      titleIdentity={row.key}
    />
  );

  if (!hasActions || !menuItems) return item;

  return (
    <div
      className="group/person-task relative flex items-center"
      data-menu-open={menuOpen ? "true" : undefined}
    >
      {item}
      <div
        className={cx(
          "pointer-events-none absolute right-md flex items-center transition-opacity",
          menuOpen
            ? "pointer-events-auto opacity-100"
            : "opacity-0 group-hover/person-task:pointer-events-auto group-hover/person-task:opacity-100 group-focus-within/person-task:pointer-events-auto group-focus-within/person-task:opacity-100"
        )}
      >
        <MenuTrigger isOpen={menuOpen} onOpenChange={setMenuOpen}>
          <Button
            aria-label={m.inbox_item_actions()}
            data-testid="person-task-actions"
            hierarchy="tertiary-gray"
            iconLeading={<MoreHorizontalIcon />}
            iconOnly
            size="small"
          />
          <MenuPopover placement="bottom end">
            <Menu
              aria-label={m.inbox_item_actions()}
              className="min-w-44 bg-popup-secondary px-sm py-sm shadow-2xl"
              onAction={triggerAction}
            >
              {menuItems}
            </Menu>
          </MenuPopover>
        </MenuTrigger>
      </div>
      {confirming === "delete" && deleteAction ? (
        <Dialog
          actions={[
            {
              hierarchy: "secondary-gray",
              label: m.task_requests_keep_in_list(),
              onPress: () => setConfirming(null),
            },
            {
              hierarchy: "destructive",
              label: m.task_requests_delete_request(),
              onPress: () => {
                setConfirming(null);
                deleteAction.run();
              },
            },
          ]}
          description={m.task_requests_delete_description()}
          isOpen
          onOpenChange={(open) => {
            if (!open) setConfirming(null);
          }}
          title={m.task_requests_delete_title()}
        />
      ) : null}
      {confirming === "leave" && leaveAction ? (
        <Dialog
          actions={[
            {
              hierarchy: "secondary-gray",
              label: m.people_member_leave_stay(),
              onPress: () => setConfirming(null),
            },
            {
              hierarchy: "destructive",
              label: m.people_member_leave_confirm(),
              onPress: () => {
                setConfirming(null);
                leaveAction.run();
              },
            },
          ]}
          description={m.people_member_leave_description()}
          isOpen
          onOpenChange={(open) => {
            if (!open) setConfirming(null);
          }}
          title={
            row.title.trim()
              ? m.people_member_leave_title_named({ title: row.title.trim() })
              : m.people_member_leave_title()
          }
        />
      ) : null}
      {confirming === "close" && closeAction ? (
        <Dialog
          actions={[
            {
              hierarchy: "secondary-gray",
              label: m.people_cancel(),
              onPress: () => setConfirming(null),
            },
            {
              hierarchy: "destructive",
              label: m.people_collab_close_confirm(),
              onPress: () => {
                setConfirming(null);
                closeAction.run();
              },
            },
          ]}
          description={m.people_collab_close_description()}
          isOpen
          onOpenChange={(open) => {
            if (!open) setConfirming(null);
          }}
          title={m.people_collab_close_title()}
        />
      ) : null}
    </div>
  );
}
