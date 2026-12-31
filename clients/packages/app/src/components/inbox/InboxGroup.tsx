import { uiClock } from "@comma/ui/clock";
import { memo, useContext, useRef } from "react";
import { Link } from "@tanstack/react-router";
import {
  formatDate,
  formatNumber,
  meetingExcerpt,
  messages as catalog,
  type CommaLocale,
} from "@comma/i18n";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import type { ProductInboxItem } from "@comma/core-client";
import {
  MoreHorizontalIcon,
  PeopleGroupFilledIcon,
  PeopleGroupIcon,
} from "@comma/ui/components/icons";
import { InboxItem } from "@comma/ui/components/inbox-item";
import { taskStatusBucket, taskStatusLabel } from "@comma/ui/components/task-workspace";
import { cx } from "@comma/ui/components/utils";
import { taskLoopLabel } from "../tasks/taskLoopLabels";
import {
  InboxOriginAvatar,
  InboxPersonAvatar,
  inboxOriginLabel,
  inboxStatusBadge,
} from "./InboxAvatars";
import { CommaAuthContext } from "../auth-context";
import { usePeopleAvatars, usePersonName } from "../people/usePersonName";
import { squish, taskRowLayout } from "./inboxRowContext";
import {
  inboxItemMenuTrigger,
  InboxItemMenuPopover,
  useInboxItemMenu,
  type InboxItemMenuAction,
} from "./InboxItemMenu";

export type InboxGroupModel<T extends { updatedAt: number } = ProductInboxItem> = {
  items: T[];
  key: string;
  label: string;
};

/**
 * The row's actions show at the end of its last line: a footer keeps clear of them while they do (hovered, focused,
 * menu open), its text cut short before the button rather than under it.
 */
export function inboxFooterClearance(menuOpen: boolean) {
  return menuOpen
    ? "pr-[24px]"
    : "group-hover/inbox-row:pr-[24px] group-focus-within/inbox-row:pr-[24px]";
}

export function inboxTaskSubtitle(
  latestAgentText: string | undefined,
  statusBucket: Parameters<typeof taskStatusLabel>[0],
  locale: CommaLocale
) {
  return (
    squish(meetingExcerpt(latestAgentText, locale)) ||
    taskStatusLabel(statusBucket, locale)
  );
}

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
  latestCollabMessage,
  selected,
  unread,
  onArchive,
  onDelete,
  onMarkRead,
  onMarkUnread,
  onOpen,
}: Pick<
  ProductInboxItem,
  | "conversationId"
  | "groupId"
  | "workspaceId"
  | "title"
  | "status"
  | "updatedAt"
  | "latestCollabMessage"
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
  // Every Inbox row is a Task, so it draws the same status glyph as Properties.
  const statusBucket = taskStatusBucket(status, { loopState: loop?.state });
  // Who asked for it, when it came from a request: its avatar shows them.
  const requester =
    origin === "task_request" && requestedBy ? requestedBy.name : undefined;
  const relativeTime = formatCompactRelative(updatedAt, locale);
  const taskTitle = squish(title) || messages.inbox_task_untitled();
  // Someone spoke in a Task together: who, over what they said, in the Task. Else the plain two lines.
  const layout = taskRowLayout({ latestCollabMessage });
  const said = layout.kind === "collab" ? layout.said : undefined;
  const speakerId = layout.kind === "collab" ? layout.speakerId : undefined;
  const auth = useContext(CommaAuthContext);
  const speakerIsSelf = Boolean(speakerId && speakerId === auth?.userId);
  const knownName = squish(usePersonName(speakerIsSelf ? undefined : speakerId));
  const speakerName = speakerIsSelf
    ? messages.inbox_speaker_you()
    : (layout.kind === "collab" ? layout.speakerName : undefined) ||
      knownName ||
      messages.inbox_speaker_someone();
  const speakerAvatar = usePeopleAvatars(Boolean(speakerId))(speakerId);
  // The face is the person's own: their name (the reader's own, for them), not "You" or "Someone".
  const speakerFaceName = speakerIsSelf
    ? squish(auth?.userDisplayName)
    : (layout.kind === "collab" ? layout.speakerName : undefined) || knownName;
  const latestLine = inboxTaskSubtitle(latestAgentText, statusBucket, locale);
  const where =
    layout.kind === "collab"
      ? `${messages.inbox_row_collab_in()} ${taskTitle}`
      : undefined;
  const footer =
    layout.kind === "collab" ? (
      <>
        <span className="inline-flex size-3 shrink-0 [&_svg]:size-full">
          <PeopleGroupIcon />
        </span>
        <span className="min-w-0 truncate">
          {messages.inbox_row_collab_in()} <span>{taskTitle}</span>
        </span>
      </>
    ) : undefined;
  const eyebrow =
    layout.kind === "collab" ? (
      <span className="text-secondary">{speakerName}</span>
    ) : undefined;
  const message = layout.kind === "collab" ? layout.said : taskTitle;
  const rowLabel = [layout.kind === "collab" ? speakerName : undefined, message, where];
  const menuActions: InboxItemMenuAction[] = [
    unread ? "mark-read" : "mark-unread",
    "delete",
    ...(onArchive ? (["archive"] as const) : []),
  ];

  return (
    <div className="group/inbox-row relative min-w-0">
      <Link
        aria-current={selected ? "page" : undefined}
        aria-label={[
          ...rowLabel,
          requester ? messages.task_requests_from({ name: requester }) : undefined,
          loop ? taskLoopLabel(loop, messages) : undefined,
        ]
          .filter(Boolean)
          .join(", ")}
        className="block rounded-[var(--comma-inbox-item-radius,var(--radius-xl))] no-underline outline-none focus-visible:shadow-focus-gray"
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
        to="/inbox/$workspaceId/$groupId/$conversationId"
      >
        <InboxItem
          avatar={
            said ? (
              // Who spoke: their own avatar, else their initials.
              <InboxPersonAvatar
                email={speakerIsSelf ? auth?.userEmail : undefined}
                name={speakerFaceName || undefined}
                source={speakerAvatar ?? undefined}
              />
            ) : requester && requestedBy ? (
              <InboxPersonAvatar
                name={requestedBy.name}
                source={
                  requestedBy.avatar
                    ? { source: "sender-avatar", ...requestedBy.avatar }
                    : undefined
                }
              />
            ) : (
              <InboxOriginAvatar origin={origin} />
            )
          }
          avatarLabel={
            said ? speakerName : (requester ?? inboxOriginLabel(messages, origin))
          }
          {...(said
            ? { badge: <PeopleGroupFilledIcon />, badgeTone: "purple" as const }
            : inboxStatusBadge(statusBucket))}
          eyebrow={eyebrow}
          footer={footer}
          footerClassName={inboxFooterClearance(menu.isOpen)}
          className="group-hover/inbox-row:bg-sidebar-bg-item"
          selected={selected || menu.isOpen}
          // What the Task's Worker last said; before it said anything, where the Task stands. A row with lines of its
          // own says it there.
          subtitle={layout.kind === "plain" ? latestLine : undefined}
          time={
            <span
              className={cx(
                "transition-opacity duration-[50ms]",
                // The row's actions show at its foot: the time there makes way for them. A row with an eyebrow keeps its
                // time on its first line, clear of them.
                eyebrow
                  ? undefined
                  : menu.isOpen
                    ? "opacity-0"
                    : "group-hover/inbox-row:opacity-0 group-focus-within/inbox-row:opacity-0"
              )}
            >
              {relativeTime}
            </span>
          }
          title={message}
          titleIdentity={conversationId}
          unread={unread}
        />
      </Link>
      <button
        aria-expanded={menu.isOpen}
        aria-haspopup="menu"
        aria-label={messages.inbox_item_actions()}
        className={cx(
          "absolute right-lg inline-flex size-5 shrink-0 cursor-pointer items-center justify-center rounded-sm border-0 bg-transparent p-xxs text-sidebar-icon-primary outline-none transition-colors duration-[50ms] hover:bg-quaternary-hover hover:text-sidebar-icon-primary focus-visible:shadow-focus-gray aria-expanded:bg-quaternary-hover aria-expanded:text-sidebar-icon-primary [&_svg]:size-3.5",
          // Level with the row's last line.
          eyebrow
            ? "bottom-md"
            : "bottom-[var(--comma-inbox-item-padding,var(--spacing-md))]",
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
