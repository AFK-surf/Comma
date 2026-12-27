import type { ChatThreadSummary } from "@comma/chat-contract";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { uiClock } from "@comma/ui/clock";
import {
  BellIcon,
  ChatBubbleIcon,
  CheckIcon,
  Filter2Icon,
  HomeIcon,
  MoreHorizontalIcon,
  SquareGridCircleIcon,
} from "@comma/ui/components/icons";
import { InboxItem } from "@comma/ui/components/inbox-item";
import { Menu, MenuItem, MenuPopover, MenuTrigger } from "@comma/ui/components/menu";
import { Tooltip } from "@comma/ui/components/tooltip";
import { cx } from "@comma/ui/components/utils";
import { spacing } from "@comma/ui/tokens";
import { Link, useNavigate, useParams } from "@tanstack/react-router";
import {
  memo,
  useCallback,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  type ReactNode,
} from "react";
import type { ResolvedConversationRef } from "@comma/core/chat";
import { useOptionalChatSidebarActions } from "../../chat-sidebar/ChatSidebarContext";
import { useOptionalChatRegistry } from "../../chat/ChatProvider";
import { useConversation } from "../../chat/conversation/useConversation";
import {
  QuestionCardActionsContext,
  QuestionCardAttachmentsContext,
  type QuestionCardActions,
} from "../../chat/question/QuestionCardContext";
import { Button as AriaButton } from "react-aria-components";
import { routerThreadHomeSearch } from "../../router-threads/HomeThreadDeepLink";
import {
  routerThreadTargetKey,
  type RouterThreadTarget,
} from "../../router-threads/routerThreadHost";
import { RouterThreadPane } from "../../router-threads/RouterThreadPane";
import {
  useRouterThreadActions,
  clearRouterThreadKeptUnread,
  keepRouterThreadUnreadWhileOpen,
  useRouterThreadList,
  useRouterThreadMessages,
  type RouterThreadActions,
  type RouterThreadListFilter,
} from "../../router-threads/useRouterThreads";
import { TASK_ORIGIN_KEYS, taskOriginLabel } from "../../tasks/taskOrigin";
import { InboxOriginAvatar, inboxOriginLabel } from "../InboxAvatars";
import {
  InboxItemMenuPopover,
  inboxItemMenuTrigger,
  useInboxItemMenu,
  type InboxItemMenuAction,
} from "../InboxItemMenu";
import { useInboxRouterTarget } from "./inboxRouterTarget";
import { threadRowLayout } from "../inboxRowContext";
import { formatCompactRelative } from "../InboxGroup";
import { InboxState } from "../InboxView";
import {
  useInboxHeldThread,
  useInboxOpenedThread,
  useInboxSection,
  useInboxThreadFilter,
  type InboxSection,
} from "./inboxSection";
import { useInboxFilters } from "../filters/InboxFiltersState";
import {
  INBOX_NO_PLATFORM,
  INBOX_STATUS_BUCKETS,
  type InboxFilters,
  type InboxPlatformKey,
} from "../filters/inboxFilters";

/** The platforms a thread can come from, as the Threads filter offers them. */
const THREAD_PLATFORMS = TASK_ORIGIN_KEYS.filter(
  (key) => key !== "task_request" && key !== "linear" && key !== "monoid"
);

/** The Threads list's filter: the platform its threads came from. Unread only is the Inbox's own toggle beside it. */
export function InboxThreadsFilterMenu({ className }: { className: string }) {
  const messages = useCommaMessages();
  const [filter, setFilter] = useInboxThreadFilter();
  const filtered = Boolean(filter.platform);
  return (
    <MenuTrigger>
      <AriaButton
        aria-label={messages.inbox_threads_filters()}
        className={className}
        data-filtered={filtered ? "true" : "false"}
        data-testid="inbox-threads-filter-trigger"
      >
        <Filter2Icon />
      </AriaButton>
      <MenuPopover offset={spacing.xs} placement="bottom end">
        <Menu
          aria-label={messages.inbox_threads_filters()}
          className="w-52 bg-popup-secondary px-sm py-sm shadow-2xl"
          onAction={(key) => {
            const id = String(key);
            if (id === "platform:all") setFilter({ ...filter, platform: undefined });
            else if (id.startsWith("platform:"))
              setFilter({ ...filter, platform: id.slice("platform:".length) });
          }}
        >
          <MenuItem
            contentClassName="h-8"
            gutter="none"
            icon={<SquareGridCircleIcon />}
            id="platform:all"
            shortcut={!filter.platform ? <CheckIcon className="size-4" /> : undefined}
          >
            {messages.inbox_threads_platform_all()}
          </MenuItem>
          {THREAD_PLATFORMS.map((key) => (
            <MenuItem
              contentClassName="h-8"
              gutter="none"
              icon={<span className="size-4" />}
              id={`platform:${key}`}
              key={key}
              shortcut={
                filter.platform === key ? <CheckIcon className="size-4" /> : undefined
              }
            >
              {taskOriginLabel(messages, key)}
            </MenuItem>
          ))}
        </Menu>
      </MenuPopover>
    </MenuTrigger>
  );
}

/** One thread in the Inbox: where it started, its latest reply, when. */
export const InboxThreadRow = memo(function InboxThreadRow({
  actions,
  selected,
  summary,
  target,
}: {
  actions: RouterThreadActions;
  selected: boolean;
  summary: ChatThreadSummary;
  target: RouterThreadTarget | undefined;
}) {
  const locale = useCommaLocale();
  const messages = useCommaMessages();
  const navigate = useNavigate();
  const rowRef = useRef<HTMLAnchorElement | null>(null);
  const moreButtonRef = useRef<HTMLButtonElement | null>(null);
  // The same menu as a Task's row: from its button, a right click at the cursor, or the ContextMenu key.
  const menu = useInboxItemMenu();
  const unread = summary.unread && !summary.muted;
  const origin = summary.rootPlatformSource ?? "comma";
  // Its latest reply over the thread its first words name, the time beside them.
  const layout = threadRowLayout(summary);
  const message = layout.pending
    ? messages.router_thread_pending_card()
    : (layout.message ?? messages.router_thread_title());
  const where = layout.thread ?? inboxOriginLabel(messages, origin);
  const time = formatCompactRelative(summary.lastReplyAt, locale, uiClock.now());
  const menuActions: InboxItemMenuAction[] = [
    unread ? "mark-read" : "mark-unread",
    summary.muted ? "unmute" : "mute",
    ...(target ? (["open-in-home"] as const) : []),
  ];
  return (
    <div
      className="group/inbox-row relative min-w-0"
      data-muted={summary.muted ? "true" : undefined}
      data-testid="inbox-thread-row"
    >
      <Link
        aria-current={selected ? "page" : undefined}
        aria-label={[
          message,
          `${messages.inbox_row_thread_in()} ${where}`,
          unread ? messages.router_thread_unread() : undefined,
        ]
          .filter(Boolean)
          .join(", ")}
        className="block rounded-xl no-underline outline-none focus-visible:shadow-focus-gray"
        {...inboxItemMenuTrigger(menu, rowRef)}
        params={{ rootMessageId: summary.rootMessageId }}
        ref={rowRef}
        to="/inbox/thread/$rootMessageId"
      >
        <InboxItem
          avatar={<InboxOriginAvatar origin={origin} />}
          avatarLabel={inboxOriginLabel(messages, origin)}
          className="group-hover/inbox-row:bg-sidebar-bg-item"
          footer={
            <>
              <span className="inline-flex size-3 shrink-0 [&_svg]:size-full">
                <ChatBubbleIcon />
              </span>
              <span className="min-w-0 truncate">
                {messages.inbox_row_thread_in()} <span>{where}</span>
              </span>
            </>
          }
          quiet={summary.muted}
          selected={selected || menu.isOpen}
          time={
            // A flex box of its own, not inline: the bell beside the time leaves the line its height. It makes way for
            // the row's actions at the line's end while they show.
            <span
              className={cx(
                "flex items-center gap-sm transition-opacity duration-[50ms]",
                menu.isOpen
                  ? "opacity-0"
                  : "group-hover/inbox-row:opacity-0 group-focus-within/inbox-row:opacity-0"
              )}
            >
              {summary.muted ? (
                <BellIcon
                  aria-label={messages.router_thread_muted()}
                  className="size-3 text-quaternary"
                />
              ) : null}
              {time}
            </span>
          }
          title={
            layout.pending ? (
              <span className="text-warning-primary">{message}</span>
            ) : (
              message
            )
          }
          titleIdentity={summary.rootMessageId}
          unread={unread}
        />
      </Link>
      <button
        aria-expanded={menu.isOpen}
        aria-haspopup="menu"
        aria-label={messages.router_thread_more()}
        className={cx(
          "absolute bottom-[var(--comma-inbox-item-padding,var(--spacing-md))] right-lg inline-flex size-5 shrink-0 cursor-pointer items-center justify-center rounded-sm border-0 bg-transparent p-xxs text-sidebar-icon-primary outline-none transition-colors duration-[50ms] hover:bg-quaternary-hover hover:text-sidebar-icon-primary focus-visible:shadow-focus-gray aria-expanded:bg-quaternary-hover aria-expanded:text-sidebar-icon-primary [&_svg]:size-3.5",
          // Hidden until the row is hovered or focused, and not pressable while hidden.
          menu.isOpen
            ? "opacity-100"
            : "pointer-events-none opacity-0 group-hover/inbox-row:pointer-events-auto group-hover/inbox-row:opacity-100 focus-visible:pointer-events-auto focus-visible:opacity-100"
        )}
        data-testid="inbox-thread-more"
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
          if (action === "mark-read") {
            if (target) clearRouterThreadKeptUnread(target, summary.rootMessageId);
            void actions
              .markRead(summary.rootMessageId, summary.lastReplySeq)
              .catch(() => undefined);
          } else if (action === "mark-unread") {
            // The thread open beside the list stays unread while it shows, as from its own menu.
            if (target)
              keepRouterThreadUnreadWhileOpen(
                target,
                summary.rootMessageId,
                summary.lastReplySeq
              );
            void actions.markUnread(summary.rootMessageId);
          } else if (action === "mute" || action === "unmute")
            void actions.setMuted(summary.rootMessageId, action === "mute");
          else if (action === "open-in-home" && target)
            void navigate({
              search: routerThreadHomeSearch({
                rootMessageId: summary.rootMessageId,
                workspaceId: target.workspaceId,
              }),
              to: "/",
            });
        }}
        onOpenChange={menu.onOpenChange}
        pointerOffsets={menu.pointerOffsets}
        triggerRef={menu.pointerOffsets ? rowRef : moreButtonRef}
      />
    </div>
  );
});

/** The core's order of a thread list: latest reply first, then the root id, descending (`sortSummaries`). */
function newestReplyFirst(a: ChatThreadSummary, b: ChatThreadSummary) {
  return (
    b.lastReplyAt - a.lastReplyAt ||
    (a.rootMessageId < b.rootMessageId ? 1 : a.rootMessageId > b.rootMessageId ? -1 : 0)
  );
}

/**
 * The Threads list as the Inbox shows it. Under Unread only, the thread open beside it keeps its place while it is
 * open: opening it reads it, and it would leave the list (and M and K would lose their place) under the reader. It
 * shows as the thread is now (its own summary, as the pane beside it reads it), in the list's order. Under any other
 * filter the list is the core's.
 */
function useInboxThreadItems(
  target: RouterThreadTarget | undefined,
  filter: RouterThreadListFilter,
  openRootMessageId: string | undefined
) {
  const { value, items } = useRouterThreadList(target, filter);
  const targetKey = routerThreadTargetKey(target);
  const platform = filter.platform ?? "";
  const holding = Boolean(filter.unreadOnly && openRootMessageId && targetKey);
  const open = openRootMessageId
    ? items.find((item) => item.rootMessageId === openRootMessageId)
    : undefined;
  const [held, setHeld] = useInboxHeldThread();
  const heldHere =
    holding &&
    held !== undefined &&
    held.targetKey === targetKey &&
    held.platform === platform &&
    held.summary.rootMessageId === openRootMessageId;
  // Before the pane beside it reads the thread (its effects run after this one): the list keeps what it last showed.
  useLayoutEffect(() => {
    if (holding && open && targetKey) setHeld({ platform, summary: open, targetKey });
    else if (held && !heldHere) setHeld(undefined);
  }, [held, heldHere, holding, open, platform, setHeld, targetKey]);
  const pinnedRoot = heldHere && !open ? openRootMessageId : undefined;
  const { value: detail } = useRouterThreadMessages(target, pinnedRoot);
  const pinned = pinnedRoot ? (detail?.summary ?? held?.summary) : undefined;
  const shown = useMemo(
    () => (pinned ? [...items, pinned].toSorted(newestReplyFirst) : items),
    [items, pinned]
  );
  return { value, items: shown };
}

/** A thread's platform as the Inbox's platform filter names it: where its root came from, Comma when nowhere else. */
export function threadPlatformKey(summary: ChatThreadSummary): InboxPlatformKey {
  const key = summary.rootPlatformSource?.trim().toLowerCase() || "comma";
  return (TASK_ORIGIN_KEYS as readonly string[]).includes(key)
    ? (key as InboxPlatformKey)
    : INBOX_NO_PLATFORM;
}

/** Task-only filters (status, schedule, request, Loop rule) leave the threads out of All, as they do the requests. */
function narrowsTasksOnly(filters: InboxFilters) {
  return (
    filters.statuses.size < INBOX_STATUS_BUCKETS.length ||
    filters.schedules !== undefined ||
    filters.requests !== undefined ||
    filters.loopRule !== undefined
  );
}

/**
 * The Router chat's threads as a section of the Inbox lists them: none under Tasks; under Threads the core's list by
 * the Threads platform filter; under All the same list narrowed by the Inbox's platform filter. Unread only is the
 * Inbox's one toggle for every section.
 */
export function useInboxThreadRows(
  target: RouterThreadTarget | undefined,
  openRootMessageId: string | undefined,
  section: InboxSection
) {
  const [inboxFilters] = useInboxFilters();
  const [threadFilter] = useInboxThreadFilter();
  const unreadOnly = inboxFilters.unreadOnly === true;
  const threadPlatform = section === "threads" ? threadFilter.platform : undefined;
  const filter = useMemo<RouterThreadListFilter>(
    () => ({
      ...(unreadOnly ? { unreadOnly: true } : {}),
      ...(threadPlatform ? { platform: threadPlatform } : {}),
    }),
    [threadPlatform, unreadOnly]
  );
  const { value, items } = useInboxThreadItems(target, filter, openRootMessageId);
  const narrowed = section === "all" && narrowsTasksOnly(inboxFilters);
  const platforms = section === "all" ? inboxFilters.platforms : undefined;
  const shown = useMemo(
    () =>
      section === "tasks" || narrowed
        ? noThreadRows
        : platforms
          ? items.filter((item) => platforms.has(threadPlatformKey(item)))
          : items,
    [items, narrowed, platforms, section]
  );
  return { filter, items: shown, narrowed, value };
}

const noThreadRows: readonly ChatThreadSummary[] = [];

/** The Inbox's Threads detail: the selected thread, stepping through the filtered list, with a way to it in Home. */
export function InboxThreadRoute() {
  const messages = useCommaMessages();
  const navigate = useNavigate();
  const { rootMessageId } = useParams({ strict: false }) as { rootMessageId?: string };
  const target = useInboxRouterTarget();
  const actions = useRouterThreadActions(target);
  const [section] = useInboxSection();
  // M and K step through the threads the list beside it shows.
  const { items } = useInboxThreadRows(target, rootMessageId, section);
  // Isolated renders (tests, stories) have no chat session: the rows then show without acting.
  const registry = useOptionalChatRegistry();
  const step = useCallback(
    (next: string) =>
      void navigate({
        params: { rootMessageId: next },
        replace: true,
        to: "/inbox/thread/$rootMessageId",
      }),
    [navigate]
  );
  const close = useCallback(() => {
    void navigate({ replace: true, to: "/inbox" });
  }, [navigate]);
  // A thread belongs to its workspace's Router chat: switched to another workspace, the Inbox lets it go rather
  // than ask the other chat for it.
  const targetKey = routerThreadTargetKey(target);
  const [openedIn, setOpenedIn] = useInboxOpenedThread();
  const movedAway = Boolean(
    rootMessageId &&
    targetKey &&
    openedIn?.rootMessageId === rootMessageId &&
    openedIn.targetKey !== targetKey
  );
  useEffect(() => {
    if (movedAway) close();
    else if (rootMessageId && targetKey) setOpenedIn({ rootMessageId, targetKey });
  }, [close, movedAway, rootMessageId, setOpenedIn, targetKey]);
  if (!rootMessageId || !target || movedAway) {
    return (
      <InboxState
        testId="inbox-thread-no-selection"
        title={messages.inbox_thread_no_selection()}
      />
    );
  }
  const openInHome = (
    <Tooltip content={messages.router_thread_open_in_home()} placement="bottom">
      <AriaButton
        aria-label={messages.router_thread_open_in_home()}
        className="comma-router-thread-home-button"
        data-testid="router-thread-open-in-home"
        onPress={() =>
          void navigate({
            search: routerThreadHomeSearch({
              rootMessageId,
              workspaceId: target.workspaceId,
            }),
            to: "/",
          })
        }
      >
        <HomeIcon />
        <span>{messages.router_thread_open_in_home()}</span>
      </AriaButton>
    </Tooltip>
  );
  const pane = (rowProps?: ThreadRowProps) => (
    <RouterThreadPane
      actions={actions}
      focusRequest={{ intent: "browse", seq: 1 }}
      headerActions={openInHome}
      key={`${targetKey}:${rootMessageId}`}
      keyboardActive
      onClose={close}
      onStep={step}
      order={items}
      rootMessageId={rootMessageId}
      {...(rowProps ? { rowProps } : {})}
      target={target}
      testId="inbox-router-thread-pane"
    />
  );
  return (
    <div className="comma-inbox-thread-detail" data-testid="inbox-thread-detail">
      {registry ? (
        <RouterChatRowActions target={target}>{pane}</RouterChatRowActions>
      ) : (
        pane()
      )}
    </div>
  );
}

type ThreadRowProps = NonNullable<Parameters<typeof RouterThreadPane>[0]["rowProps"]>;

/**
 * What the Router chat's rows can do in the Inbox as in Home: answer a question card (with its images), preview a
 * file on this device, and open a Task a message names beside the Inbox. It holds the Router chat as Home does: the
 * same channel, so no second stream.
 */
function RouterChatRowActions({
  children,
  target,
}: {
  children: (rowProps: ThreadRowProps) => ReactNode;
  target: RouterThreadTarget;
}) {
  const conversation = useConversation(
    target.workspaceId,
    target.groupId,
    target.conversationId,
    { routerChat: true }
  );
  const sidebar = useOptionalChatSidebarActions();
  const openChat = sidebar?.openChat;
  const {
    answerQuestion,
    attachFiles,
    previewLocalFile,
    removeAttachment,
    retryAttachment,
  } = conversation;
  const cardActions = useMemo<QuestionCardActions>(
    () => ({
      answer: answerQuestion,
      attach: (questionMessageId, files) => attachFiles(files, questionMessageId),
      removeAttachment: (questionMessageId, attachmentId) =>
        removeAttachment(attachmentId, questionMessageId),
      retryAttachment: (questionMessageId, attachmentId) =>
        retryAttachment(attachmentId, questionMessageId),
      ...(previewLocalFile ? { previewLocalFile } : {}),
    }),
    [answerQuestion, attachFiles, previewLocalFile, removeAttachment, retryAttachment]
  );
  const questionAttachments = conversation.state.questionAttachments;
  const attachments = useMemo(() => questionAttachments ?? {}, [questionAttachments]);
  const openConversationRef = useCallback(
    (conversationRef: ResolvedConversationRef) => {
      if (conversationRef.kind !== "agent_task" || !openChat) return;
      openChat(target, {
        conversationId: conversationRef.conversationId,
        groupId: conversationRef.groupId,
        kind: "agent_task",
        title: conversationRef.title,
        workspaceId: target.workspaceId,
      });
    },
    [openChat, target]
  );
  const rowProps = useMemo<ThreadRowProps>(
    () => ({
      ...(openChat ? { onOpenConversationRef: openConversationRef } : {}),
      ...(previewLocalFile ? { onPreviewLocalFile: previewLocalFile } : {}),
    }),
    [openChat, openConversationRef, previewLocalFile]
  );
  return (
    <QuestionCardActionsContext.Provider value={cardActions}>
      <QuestionCardAttachmentsContext.Provider value={attachments}>
        {children(rowProps)}
      </QuestionCardAttachmentsContext.Provider>
    </QuestionCardActionsContext.Provider>
  );
}

/** What the Inbox rail needs of the Router chat's threads for the section it shows. */
export function useInboxThreadsRail(
  target: RouterThreadTarget | undefined,
  selectedRootMessageId: string | undefined,
  section: InboxSection
) {
  const actions = useRouterThreadActions(target);
  const { filter, items, narrowed, value } = useInboxThreadRows(
    target,
    selectedRootMessageId,
    section
  );
  // The tab's dot: any thread with an unread reply, whatever the list shows.
  const { value: all, items: allItems } = useRouterThreadList(target);
  // Under All, the Inbox's filters count the threads it holds as they do the Tasks: each platform's, and the ones they
  // hide (of the threads loaded so far).
  const platformCounts = useMemo(() => {
    const counts = new Map<InboxPlatformKey, number>();
    if (section !== "all") return counts;
    for (const item of allItems) {
      const key = threadPlatformKey(item);
      counts.set(key, (counts.get(key) ?? 0) + 1);
    }
    return counts;
  }, [allItems, section]);
  // Under Threads, its own platform filter hides the rest: the threads it would show again (unread ones under Unread
  // only, which stays on).
  const [threadFilter, setThreadFilter] = useInboxThreadFilter();
  const platformFiltered = section === "threads" && Boolean(filter.platform);
  const hiddenCount = useMemo(() => {
    if (section !== "all" && !platformFiltered) return 0;
    const shown = new Set(items.map((item) => item.rootMessageId));
    return allItems.filter(
      (item) =>
        !shown.has(item.rootMessageId) &&
        (section === "all" || !filter.unreadOnly || item.unread)
    ).length;
  }, [allItems, filter.unreadOnly, items, platformFiltered, section]);
  const clearPlatform = useCallback(
    () => setThreadFilter({ ...threadFilter, platform: undefined }),
    [setThreadFilter, threadFilter]
  );
  return {
    actions,
    clearPlatform,
    filter,
    hiddenCount,
    platformFiltered,
    items,
    narrowed,
    platformCounts,
    selectedRootMessageId,
    target,
    unread: (all?.unreadThreadCount ?? 0) > 0,
    value,
  };
}
