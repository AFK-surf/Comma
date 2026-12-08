import { uiClock } from "@comma/ui/clock";
import { createContext, memo, useContext, useRef } from "react";
import { Link } from "@tanstack/react-router";
import {
  formatDate,
  formatNumber,
  messages as catalog,
  type CommaLocale,
} from "@comma/i18n";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import type { ProductInboxItem } from "@comma/core-client";
import { MoreHorizontalIcon } from "@comma/ui/components/icons";
import { TaskListItem } from "@comma/ui/components/TaskListItem";
import { taskStatusBucket, taskStatusIcon } from "@comma/ui/components/task-workspace";
import { cx } from "@comma/ui/components/utils";
import { taskLoopFilterKey, taskLoopLabel } from "../tasks/taskLoopLabels";
import { requestPersonKey } from "../tasks/requestPeople";
import {
  TaskRequestChip,
  TaskScheduleChip,
  useOpenTasksFilter,
} from "../tasks/taskChips";
import {
  inboxItemMenuTrigger,
  InboxItemMenuPopover,
  useInboxItemMenu,
  type InboxItemMenuAction,
} from "./InboxItemMenu";

/**
 * Where a Task's row opens it: beside the Inbox rail on the Inbox page, or the Task's own page from the Notifications
 * popover, which has no detail pane of its own.
 */
export const InboxRowDestinationContext = createContext<"inbox" | "task">("inbox");

export type InboxGroupModel<T extends { updatedAt: number } = ProductInboxItem> = {
  items: T[];
  key: string;
  label: string;
};

export const InboxRow = memo(function InboxRow({
  conversationId,
  groupId,
  workspaceId,
  title,
  latestAgentText,
  status,
  updatedAt,
  loop,
  origin,
  requestedBy,
  selected,
  unread,
  onArchive,
  onDelete,
  onMarkRead,
  onMarkUnread,
  onOpen,
}: Pick<
  ProductInboxItem,
  "conversationId" | "groupId" | "workspaceId" | "title" | "status" | "updatedAt"
> & {
  /** The row's second line: what the Task's Worker or the Router last said. */
  latestAgentText?: string | undefined;
  /** The row names the Loop's trigger type. */
  loop: ProductInboxItem["loop"];
  origin?: string | undefined;
  /** A Task from a request names who sent it. */
  requestedBy?: ProductInboxItem["requestedBy"];
  selected: boolean;
  unread: boolean;
  minute: number;
  onArchive?: (() => void) | undefined;
  onDelete: () => void;
  onMarkRead: () => void;
  onMarkUnread: () => void;
  onOpen: () => void;
}) {
  const locale = useCommaLocale();
  const messages = useCommaMessages();
  const rowRef = useRef<HTMLAnchorElement | null>(null);
  const moreButtonRef = useRef<HTMLButtonElement | null>(null);
  const menu = useInboxItemMenu();
  const openTasksFilter = useOpenTasksFilter();
  const destination = useContext(InboxRowDestinationContext);
  // Every Inbox row is a Task, so it draws the same status glyph as Properties.
  const statusBucket = taskStatusBucket(status, { loopState: loop?.state });
  const relativeTime = formatCompactRelative(updatedAt, locale);
  const menuActions: InboxItemMenuAction[] = [
    unread ? "mark-read" : "mark-unread",
    ...(onArchive ? (["archive"] as const) : []),
    "delete",
  ];

  return (
    <div className="group/inbox-row relative min-w-0">
      <Link
        aria-current={selected ? "page" : undefined}
        aria-label={[title, loop ? taskLoopLabel(loop, messages) : undefined]
          .filter(Boolean)
          .join(", ")}
        className="block rounded-xl no-underline outline-none focus-visible:shadow-focus-gray"
        data-task-status={status}
        data-testid="inbox-item"
        onClick={onOpen}
        {...inboxItemMenuTrigger(menu, rowRef)}
        params={{
          conversationId,
          groupId,
          workspaceId,
        }}
        ref={rowRef}
        to={
          destination === "task"
            ? "/tasks/$workspaceId/$groupId/$conversationId"
            : "/inbox/$workspaceId/$groupId/$conversationId"
        }
      >
        <TaskListItem
          badges={
            loop || (origin === "task_request" && requestedBy) ? (
              <>
                {loop ? (
                  <TaskScheduleChip
                    loop={loop}
                    iconOnly
                    nested
                    onOpen={() =>
                      openTasksFilter({ schedule: taskLoopFilterKey(loop) })
                    }
                    testId="inbox-item-schedule"
                  />
                ) : null}
                {origin === "task_request" && requestedBy ? (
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
                    onOpen={() =>
                      openTasksFilter({
                        request: requestPersonKey("from", requestedBy),
                      })
                    }
                    testId="inbox-item-request"
                  />
                ) : null}
              </>
            ) : undefined
          }
          className="group-hover/inbox-row:bg-sidebar-bg-item"
          dot={unread}
          icon={taskStatusIcon(statusBucket)}
          iconKey={statusBucket}
          layout="sidebar"
          selected={selected || menu.isOpen}
          subtitle={latestAgentText}
          tail={
            <span
              className={cx(
                "transition-opacity duration-[50ms]",
                menu.isOpen
                  ? "opacity-0"
                  : "group-hover/inbox-row:opacity-0 group-focus-within/inbox-row:opacity-0"
              )}
            >
              {relativeTime}
            </span>
          }
          title={title}
          titleIdentity={conversationId}
        />
      </Link>
      <button
        aria-expanded={menu.isOpen}
        aria-haspopup="menu"
        aria-label={messages.inbox_item_actions()}
        className={cx(
          "absolute right-lg top-md inline-flex size-5 shrink-0 cursor-pointer items-center justify-center rounded-sm border-0 bg-transparent p-xxs text-sidebar-icon-primary outline-none transition-colors duration-[50ms] hover:bg-quaternary-hover hover:text-sidebar-icon-primary focus-visible:shadow-focus-gray aria-expanded:bg-quaternary-hover aria-expanded:text-sidebar-icon-primary",
          menu.isOpen
            ? "opacity-100"
            : "pointer-events-none opacity-0 group-hover/inbox-row:pointer-events-auto group-hover/inbox-row:opacity-100 focus-visible:pointer-events-auto focus-visible:opacity-100"
        )}
        data-testid="inbox-item-more"
        onClick={(event) => {
          event.stopPropagation();
          if (menu.isOpen) menu.onOpenChange(false);
          else menu.open(null);
        }}
        ref={moreButtonRef}
        type="button"
      >
        <MoreHorizontalIcon className="size-4" />
      </button>
      <InboxItemMenuPopover
        actions={menuActions}
        isOpen={menu.isOpen}
        onAction={(action) => {
          if (action === "delete") onDelete();
          else if (action === "archive") onArchive?.();
          else if (action === "mark-unread") onMarkUnread();
          else if (action === "mark-read") onMarkRead();
        }}
        onOpenChange={menu.onOpenChange}
        pointerOffsets={menu.pointerOffsets}
        triggerRef={menu.pointerOffsets ? rowRef : moreButtonRef}
      />
    </div>
  );
});

export function groupInboxItems<T extends { updatedAt: number }>(
  items: T[],
  locale: CommaLocale,
  now = uiClock.now()
) {
  const today = startOfDay(now);
  const yesterday = startOfPreviousDay(now);
  const groups = new Map<string, InboxGroupModel<T>>();

  for (const item of items) {
    const timestamp = normalizeTimestamp(item.updatedAt);
    const key =
      timestamp >= today
        ? "today"
        : timestamp >= yesterday
          ? "yesterday"
          : new Date(timestamp).toISOString().slice(0, 10);
    const current = groups.get(key);
    if (current) {
      current.items.push(item);
    } else {
      const label =
        key === "today"
          ? catalog.inbox_today(undefined, { locale })
          : key === "yesterday"
            ? catalog.inbox_yesterday(undefined, { locale })
            : formatDate(timestamp, locale, { day: "numeric", month: "short" });
      groups.set(key, { key, label, items: [item] });
    }
  }

  return [...groups.values()];
}

export function formatCompactRelative(
  timestamp: number,
  locale: CommaLocale,
  now = uiClock.now()
): string {
  const seconds = Math.max(0, Math.round((now - normalizeTimestamp(timestamp)) / 1000));
  if (seconds < 60) return catalog.inbox_time_now(undefined, { locale });
  const minutes = Math.round(seconds / 60);
  if (minutes < 60) {
    return catalog.inbox_time_minutes(
      { formattedCount: formatNumber(minutes, locale) },
      { locale }
    );
  }
  const hours = Math.round(minutes / 60);
  if (hours < 24) {
    return catalog.inbox_time_hours(
      { formattedCount: formatNumber(hours, locale) },
      { locale }
    );
  }
  return catalog.inbox_time_days(
    { formattedCount: formatNumber(Math.round(hours / 24), locale) },
    { locale }
  );
}

export function normalizeTimestamp(timestamp: number) {
  return timestamp > 0 && timestamp < 10_000_000_000 ? timestamp * 1000 : timestamp;
}

function startOfDay(timestamp: number) {
  const date = new Date(timestamp);
  date.setHours(0, 0, 0, 0);
  return date.getTime();
}

function startOfPreviousDay(timestamp: number) {
  const date = new Date(timestamp);
  date.setDate(date.getDate() - 1);
  date.setHours(0, 0, 0, 0);
  return date.getTime();
}
