import { InboxInvitationRowView } from "../people/Invitations";
import { countTaskLoopRules } from "@comma/core/task-loop-filter";
import { useTaskLoopRuleFilter } from "../tasks/useTaskLoopRuleFilter";
import { uiClock } from "@comma/ui/clock";
import { InboxList } from "./InboxList";
import { PageLoading } from "@comma/ui/components/PageLoading";
import { formatNumber } from "@comma/i18n";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import {
  useCall,
  type ProductInboxItem,
  type ProductInboxListResult,
  type ProductInboxListSource,
} from "@comma/core-client";
import { Button } from "@comma/ui/components/Button";
import { ContentHeader } from "@comma/ui/components/content-header";
import { ScrollArea, ScrollAreaLoadMore } from "@comma/ui/components/scroll-area";
import { InboxMarkUnreadIcon, XIcon } from "@comma/ui/components/icons";
import { taskToolbarIconButtonClassName } from "@comma/ui/components/task-workspace";
import { Tooltip } from "@comma/ui/components/tooltip";
import { cx } from "@comma/ui/components/utils";
import { ToggleButton } from "react-aria-components";
import type { ChatThreadSummary } from "@comma/chat-contract";
import { toast } from "@comma/ui/components/toast";
import { useNavigate } from "@tanstack/react-router";
import { useCallback, useEffect, useMemo, useRef, type ReactNode } from "react";
import { useTaskReviewSeenMarks } from "../tasks/taskReviewAttention";
import { useTaskArchive } from "../tasks/useTaskArchive";
import { InboxActionsMenu } from "./InboxActionsMenu";
import { useHomeSpacesEnabled } from "../homeSpacesFlag";
import { RailResizeHandle, useRailWidth } from "../railResize";
import { commaInboxConversationRailWidth } from "../shellGeometry";
import {
  InboxRequestRowView,
  InboxRequestLoadMore,
  InboxSentRowView,
  useInboxInvitationRows,
  useInboxJoinedRows,
  InboxJoinedRowView,
  type InboxJoinedRow,
  useInboxRequestRows,
  useInboxSentRows,
  type InboxRequestEntry,
  type InboxSentRow,
} from "./TaskRequestInbox";
import { InboxFilterMenu } from "./filters/InboxFilterMenu";
import { useInboxFilters } from "./filters/InboxFiltersState";
import {
  applyInboxFilters,
  applyInboxRequestFilters,
  countInboxItemsByPlatform,
  countInboxRequests,
  countInboxTasksBySchedule,
  countInboxTasksByStatus,
  isInboxFiltered,
  unfilteredInbox,
  type InboxPlatformCounts,
} from "./filters/inboxFilters";
import {
  formatCompactRelative,
  groupInboxItems,
  normalizeTimestamp,
} from "./InboxGroup";
import {
  inboxThreadEntry,
  isInboxThreadEntry,
  type InboxListEntry,
  type InboxThreadEntry,
} from "./InboxList";
import {
  isInboxItemDeleted,
  isInboxItemUnread,
  useInboxMarkActions,
  useInboxDeletedMarks,
  useInboxUnreadMarks,
} from "./inboxDeletion";
import { useInboxSyncToasts, type InboxLoadError } from "./useInboxSyncToasts";
import { usePublishTaskSequence, type TaskSequence } from "../tasks/taskSequence";
import { InboxSectionTabs } from "./threads/InboxSectionTabs";
import type { InboxSection } from "./threads/inboxSection";

export interface InboxViewProps {
  loadMoreError?: InboxLoadError | undefined;
  loadMorePending?: boolean | undefined;
  onLoadMore?: (() => void) | undefined;
  result: ProductInboxListResult | null;
  selectedConversationId?: string | undefined;
  /** The request open in the detail pane, if one is. */
  selectedRequestId?: string | undefined;
  selectedInvitationId?: string | undefined;
  /**
   * The Router chat's threads as the rail's second list: the tabs under the header switch to it. Without it the
   * rail lists Tasks and requests only.
   */
  threads?: InboxViewThreads | undefined;
}

/** The Router chat's threads as the rail lists them, beside the Tasks (All) or on their own (Threads). */
export interface InboxViewThreads {
  section: InboxSection;
  onSectionChange: (section: InboxSection) => void;
  /** A thread has a reply the reader has not read (muted ones aside). */
  unread: boolean;
  /** The threads this section lists, newest reply first. */
  items: readonly ChatThreadSummary[];
  /**
   * The threads the filters hide: under All the Inbox's, under Threads its own platform filter's. And how many threads
   * each platform holds, under All.
   */
  hiddenCount: number;
  /** Under Threads, its own filter (the platform) is on. */
  filtered: boolean;
  /** Turns the Threads section's own filter off. */
  onClearFilter: () => void;
  platformCounts: InboxPlatformCounts;
  loading: boolean;
  failed: boolean;
  hasMore: boolean;
  loadingMore: boolean;
  onLoadMore: () => void;
  onMarkAllRead: () => void;
  renderRow: (summary: ChatThreadSummary) => ReactNode;
  /** The Threads section's own filter (the platform), drawn with the rail's icon button look. */
  filterMenu: ReactNode;
}

/**
 * Figma 379:5180 — the Inbox conversation rail. Data and navigation stay in
 * the app layer; the visual rows, badges, controls, and scrolling come from
 * shared @comma/ui components. It renders caller-supplied source states without
 * fabricated data.
 */
export function InboxView({
  loadMoreError,
  loadMorePending = false,
  onLoadMore,
  result,
  selectedConversationId,
  selectedRequestId,
  selectedInvitationId,
  threads,
}: InboxViewProps) {
  const locale = useCommaLocale();
  const messages = useCommaMessages();
  const homeSpaces = useHomeSpacesEnabled();
  // The rail's own quiet icon button; without either, the Task toolbar's.
  const iconButtonClassName = homeSpaces
    ? "comma-chrome-icon-button"
    : threads
      ? "comma-inbox-icon-button"
      : undefined;
  const [filters, setFilters] = useInboxFilters();
  const deletedMarks = useInboxDeletedMarks();
  const markActions = useInboxMarkActions();
  const unreadMarks = useInboxUnreadMarks();
  const seenMarks = useTaskReviewSeenMarks();
  useInboxSyncToasts(result, loadMoreError, onLoadMore);
  // Someone's requests waiting for the owner are notifications too, among the Tasks by when they came, until answered.
  // A request is no Task's platform, status or schedule, so any filter hides the requests with the rest it leaves out.
  const call = useCall();
  // Requests the person sent follow along too, as the Tasks they asked for.
  const incomingRows = useInboxRequestRows();
  const allSentRows = useInboxSentRows();
  // A sent request the person deleted stays hidden until its decision or its Task's status changes.
  const sentRows = useMemo(
    () => allSentRows.filter((row) => !isInboxItemDeleted(deletedMarks, row)),
    [allSentRows, deletedMarks]
  );
  // Invitations to Tasks others host wait here too, as requests do.
  const invitationRows = useInboxInvitationRows();
  // Someone who took the person's invite link: a notification until hidden, as a decided sent request.
  const allJoinedRows = useInboxJoinedRows();
  const joinedRows = useMemo(
    () => allJoinedRows.filter((row) => !isInboxItemDeleted(deletedMarks, row)),
    [allJoinedRows, deletedMarks]
  );
  const allRequestRows = useMemo<InboxRequestEntry[]>(
    () => [...incomingRows, ...invitationRows, ...sentRows, ...joinedRows],
    [incomingRows, invitationRows, joinedRows, sentRows]
  );
  // Opening the Inbox reads them again: the server tells no client of a new one.
  useEffect(() => {
    void call("taskRequests.refresh", {}).catch(() => undefined);
    // Invitations to Tasks together come the same way: read again on opening.
    void call("collaborations.refresh", {}).catch(() => undefined);
  }, [call]);
  // Archived conversations and deleted notifications leave the rail; filters
  // only hide rows, and the footer reports how many.
  const items = useMemo(
    () =>
      (result?.items ?? []).filter(
        (item) => item.status !== "archived" && !isInboxItemDeleted(deletedMarks, item)
      ),
    [result?.items, deletedMarks]
  );
  const visibleItems = useMemo(() => {
    const shown = applyInboxFilters(items, filters);
    return filters.unreadOnly
      ? shown.filter((item) => isInboxItemUnread(seenMarks, unreadMarks, item))
      : shown;
  }, [items, filters, seenMarks, unreadMarks]);
  const [readItems, unreadItems] = useMemo(() => {
    const read: ProductInboxItem[] = [];
    const unread: ProductInboxItem[] = [];
    for (const item of visibleItems) {
      (isInboxItemUnread(seenMarks, unreadMarks, item) ? unread : read).push(item);
    }
    return [read, unread];
  }, [visibleItems, seenMarks, unreadMarks]);
  const filtered = isInboxFiltered(filters);
  const requestRows = useMemo(() => {
    const shown = filtered
      ? applyInboxRequestFilters(allRequestRows, filters)
      : allRequestRows;
    // Unread keeps what still waits for an answer: requests received and invitations.
    return filters.unreadOnly
      ? shown.filter(
          (row) => row.kind === "task_request" || row.kind === "collaboration_invite"
        )
      : shown;
  }, [allRequestRows, filtered, filters]);
  // Someone's request or invitation still waits for an answer.
  const pendingRequests = requestRows.some(
    (row) => row.kind === "task_request" || row.kind === "collaboration_invite"
  );
  const hiddenCount =
    items.length -
    visibleItems.length +
    allRequestRows.length -
    requestRows.length +
    (threads?.section === "all" ? threads.hiddenCount : 0);
  const day = new Date(uiClock.now()).setHours(0, 0, 0, 0);
  // All lists everything by when it came; Tasks the Tasks with their requests; Threads the Router chat's threads.
  const section: InboxSection = threads?.section ?? "tasks";
  const showsTasks = section !== "threads";
  const showsThreads = threads !== undefined && section !== "tasks";
  const threadItems = threads?.items;
  const threadEntries = useMemo(
    () => (showsThreads && threadItems ? threadItems.map(inboxThreadEntry) : []),
    [showsThreads, threadItems]
  );
  const groups = useMemo(
    () =>
      groupInboxItems(
        mergeByTime(showsTasks ? visibleItems : [], [
          ...(showsTasks ? requestRows : []),
          ...threadEntries,
        ]),
        locale,
        day
      ),
    [visibleItems, requestRows, threadEntries, showsTasks, locale, day]
  );
  // While a filter is on, the list ends saying what it hides, with a way to turn it off: the Inbox's filters, or under
  // Threads their own (once they have loaded).
  const filterFooter = showsTasks ? (
    result && filtered ? (
      <InboxFilterFooter
        hiddenCount={hiddenCount}
        onClear={() => setFilters(unfilteredInbox())}
      />
    ) : null
  ) : threads?.filtered && !threads.loading ? (
    <InboxFilterFooter
      hiddenCount={threads.hiddenCount}
      onClear={threads.onClearFilter}
    />
  ) : null;
  // The open conversation's header steps through the rail in the order it shows.
  const navigate = useNavigate();
  const { clearUnread } = markActions;
  const sequence = useMemo<TaskSequence | undefined>(() => {
    if (!result) return undefined;
    // Stepping goes through the Tasks: a request is answered from its own pane, not stepped through.
    const rows = groups
      .flatMap((group) => group.items)
      .filter(
        (row): row is ProductInboxItem => !isRequestRow(row) && !isInboxThreadEntry(row)
      );
    return {
      entries: rows,
      open: (index) => {
        const item = rows[index];
        if (!item) return;
        clearUnread([item.id]);
        void navigate({
          params: {
            conversationId: item.conversationId,
            groupId: item.groupId,
            workspaceId: item.workspaceId,
          },
          replace: true,
          to: "/inbox/$workspaceId/$groupId/$conversationId",
        });
      },
    };
  }, [clearUnread, groups, navigate, result]);
  usePublishTaskSequence(sequence);
  const threadPlatformCounts =
    threads?.section === "all" ? threads.platformCounts : undefined;
  const platformCounts = useMemo(() => {
    const counts = new Map(countInboxItemsByPlatform(items));
    for (const [key, count] of threadPlatformCounts ?? [])
      counts.set(key, (counts.get(key) ?? 0) + count);
    return counts;
  }, [items, threadPlatformCounts]);
  const requestCounts = useMemo(
    () =>
      countInboxRequests(
        items,
        allRequestRows,
        messages.task_requests_unknown_person(),
        locale
      ),
    [allRequestRows, items, locale, messages]
  );
  const statusCounts = useMemo(() => countInboxTasksByStatus(items), [items]);
  const scheduleCounts = useMemo(() => countInboxTasksBySchedule(items), [items]);
  const loopTasks = useMemo(
    () => items.filter((item) => item.kind === "agent_task"),
    [items]
  );
  const loopRules = useMemo(() => countTaskLoopRules(loopTasks), [loopTasks]);
  const editLoopRule = useCallback(
    (loopRule: string | undefined) =>
      setFilters((current) => ({ ...current, loopRule })),
    [setFilters]
  );
  const ruleSection = useTaskLoopRuleFilter(
    loopRules,
    loopTasks.length,
    filters.loopRule,
    editLoopRule
  );
  const sourceLabels: Record<ProductInboxListSource, string> = {
    cache: messages.inbox_source_cache(),
    "live-sync": messages.inbox_source_live(),
    error: messages.inbox_source_error(),
    unavailable: messages.inbox_source_unavailable(),
  };

  const archiveTask = useTaskArchive();
  const archiveItem = useCallback(
    (item: ProductInboxItem) => {
      if (!item.archiveVersion) return;
      void archiveTask(
        {
          id: item.conversationId,
          group_id: item.groupId,
          updated_at: item.archiveVersion,
        },
        "archive"
      )
        .then(() => {
          if (item.conversationId === selectedConversationId) {
            void navigate({ replace: true, to: "/inbox" });
          }
        })
        .catch(() => undefined);
    },
    [archiveTask, navigate, selectedConversationId]
  );

  // Deleting acts on what the rail lists right now, filters included: its Tasks and the sent requests already decided
  // (one still waiting is withdrawn, not hidden; none carries the attention dot). Deleting the open one closes it too.
  const decidedSentRows = requestRows.filter(
    (row): row is InboxSentRow | InboxJoinedRow =>
      (row.kind === "task_request_sent" && row.sent.status !== "pending") ||
      row.kind === "people_joined"
  );
  const deleteItems = (
    targets: readonly (ProductInboxItem | InboxSentRow | InboxJoinedRow)[]
  ) => {
    markActions.deleteItems(targets);
    if (
      targets.some((target) =>
        isRequestRow(target)
          ? target.kind === "task_request_sent" && target.sent.id === selectedRequestId
          : target.conversationId === selectedConversationId
      )
    ) {
      void navigate({ replace: true, to: "/inbox" });
    }
    toast.success(
      messages.inbox_deleted_count({
        count: targets.length,
        formattedCount: formatNumber(targets.length, locale),
      })
    );
  };

  // Unread only is one toggle for every section; the filter is the section's own.
  const unreadOnly = filters.unreadOnly === true;
  const unreadToggle = (
    <Tooltip content={messages.inbox_threads_unread_only()} placement="bottom">
      <ToggleButton
        aria-label={messages.inbox_threads_unread_only()}
        className={
          iconButtonClassName ??
          cx(taskToolbarIconButtonClassName, unreadOnly && "bg-tertiary text-primary")
        }
        data-testid="inbox-unread-toggle"
        isSelected={unreadOnly}
        onChange={(next) =>
          setFilters((current) => ({ ...current, unreadOnly: next || undefined }))
        }
      >
        <InboxMarkUnreadIcon />
      </ToggleButton>
    </Tooltip>
  );
  const actionsMenu = (
    <InboxActionsMenu
      canDeleteAll={visibleItems.length + decidedSentRows.length > 0}
      canDeleteRead={readItems.length + decidedSentRows.length > 0}
      canMarkAllRead={
        (showsTasks && unreadItems.length > 0) || (showsThreads && threads.unread)
      }
      deletable={showsTasks}
      onDeleteAll={() => deleteItems([...visibleItems, ...decidedSentRows])}
      onDeleteRead={() => deleteItems([...readItems, ...decidedSentRows])}
      onMarkAllRead={() => {
        if (showsTasks) markActions.markRead(unreadItems);
        if (showsThreads && threads.unread) threads.onMarkAllRead();
      }}
      triggerClassName={iconButtonClassName}
    />
  );
  const filterMenu = (
    <InboxFilterMenu
      filters={filters}
      onFiltersChange={setFilters}
      platformCounts={platformCounts}
      requestCounts={requestCounts}
      scheduleCounts={scheduleCounts}
      ruleSection={ruleSection}
      statusCounts={statusCounts}
      triggerClassName={iconButtonClassName}
    />
  );

  return (
    <InboxRail>
      <ContentHeader
        className={cx("comma-inbox-rail-header", !threads && "justify-between")}
      >
        <h1 className="m-0 truncate text-sm font-medium leading-5 tracking-[-0.14px] text-primary">
          {messages.inbox_title()}
        </h1>
        {threads ? (
          actionsMenu
        ) : (
          <div className="flex shrink-0 items-center gap-xs">
            {actionsMenu}
            {unreadToggle}
            {filterMenu}
          </div>
        )}
      </ContentHeader>
      {threads ? (
        <InboxSectionTabs
          onSectionChange={threads.onSectionChange}
          section={section}
          unread={{
            tasks: unreadItems.length > 0 || pendingRequests,
            threads: threads.unread,
          }}
        >
          {unreadToggle}
          {section === "threads" ? threads.filterMenu : filterMenu}
        </InboxSectionTabs>
      ) : null}
      {result && showsTasks ? (
        <span
          className="app-sr-only"
          data-source={result.source}
          data-testid="inbox-source"
        >
          {sourceLabels[result.source]}
          {result.lastSyncedAt
            ? ` · ${formatCompactRelative(result.lastSyncedAt, locale)}`
            : ""}
        </span>
      ) : null}
      {groups.length > 0 ||
      (showsTasks && result?.hasMore) ||
      (showsThreads && threads.hasMore) ? (
        <InboxList
          groups={groups}
          renderRequest={(row) =>
            row.kind === "people_joined" ? (
              <InboxJoinedRowView onDelete={() => deleteItems([row])} row={row} />
            ) : row.kind === "collaboration_invite" ? (
              <InboxInvitationRowView
                row={row}
                selected={row.invitation.id === selectedInvitationId}
              />
            ) : row.kind === "task_request_sent" ? (
              <InboxSentRowView
                onDelete={() => deleteItems([row])}
                row={row}
                selected={row.sent.id === selectedRequestId}
              />
            ) : (
              <InboxRequestRowView
                row={row}
                selected={row.request.id === selectedRequestId}
              />
            )
          }
          renderThread={threads ? (row) => threads.renderRow(row.summary) : undefined}
          onArchiveItem={archiveItem}
          onDeleteItem={(item) => deleteItems([item])}
          onMarkReadItem={(item) => markActions.markRead([item])}
          onMarkUnreadItem={(item) => markActions.markUnread([item])}
          onOpenItem={(item) => markActions.clearUnread([item.id])}
          seenMarks={seenMarks}
          selectedConversationId={selectedConversationId}
          unreadMarks={unreadMarks}
          label={messages.inbox_list()}
        >
          {showsTasks ? <InboxRequestLoadMore /> : null}
          {/* Source pages can contain only hidden notifications. Fetch them in
              the background. The error toast owns the retry action. */}
          {showsTasks && result && onLoadMore ? (
            <ScrollAreaLoadMore
              className="px-lg"
              failed={loadMoreError !== undefined}
              hasMore={result.hasMore === true}
              loading={loadMorePending}
              onLoadMore={onLoadMore}
              quiet
            />
          ) : null}
          {showsThreads ? (
            <ScrollAreaLoadMore
              className="px-lg"
              failed={threads.failed}
              hasMore={threads.hasMore}
              loading={threads.loadingMore}
              onLoadMore={threads.onLoadMore}
              quiet
            />
          ) : null}
          {filterFooter}
        </InboxList>
      ) : (
        <ScrollArea
          className={cx("min-h-0 flex-1", homeSpaces && "comma-inbox-scroll")}
          contentClassName="flex min-h-full flex-col gap-lg px-md pb-md pt-lg"
          edgeEffect="mask"
          edgeMask={{ endSize: 24, startSize: 16 }}
          viewportProps={{ "aria-label": messages.inbox_list() }}
        >
          {showsTasks ? <InboxRequestLoadMore /> : null}
          {showsTasks && !result ? (
            <PageLoading label={messages.inbox_loading()} indicator="spinner" />
          ) : null}
          {filterFooter}
        </ScrollArea>
      )}
      {groups.length === 0 &&
      (!showsTasks || (result && !result.hasMore)) &&
      (!showsThreads || (!threads.hasMore && !threads.loading)) ? (
        // On the rail's own middle, level with the detail pane's empty state beside it.
        <InboxState
          overlay
          {...(section === "threads" ? { testId: "inbox-threads-empty" } : {})}
          title={
            section === "threads"
              ? messages.inbox_threads_empty()
              : messages.inbox_empty()
          }
        />
      ) : null}
      {/* Nothing to show yet while the threads load: Tasks, once there are any, show at once. */}
      {groups.length === 0 &&
      showsThreads &&
      threads.loading &&
      (section === "threads" || result) ? (
        <InboxState overlay title={messages.inbox_loading()} />
      ) : null}
    </InboxRail>
  );
}

/** What the Inbox's list stands in: the page's sidebar (RouteSplit), or without one a rail of its own. */
function InboxRail({ children }: { children: ReactNode }) {
  const messages = useCommaMessages();
  if (!useHomeSpacesEnabled())
    return <ResizableInboxRail>{children}</ResizableInboxRail>;
  return (
    <section
      aria-label={messages.inbox_region()}
      className="relative flex min-h-0 flex-1 flex-col"
      data-testid="inbox-conversation-rail"
    >
      {children}
    </section>
  );
}

function ResizableInboxRail({ children }: { children: ReactNode }) {
  const messages = useCommaMessages();
  // The reader may widen the list up to half the window; its divider resets it.
  const railRef = useRef<HTMLElement | null>(null);
  const { width: railWidth, setWidth: setRailWidth } = useRailWidth(
    "comma.inboxRailWidth",
    commaInboxConversationRailWidth
  );
  return (
    <aside
      aria-label={messages.inbox_region()}
      className="relative flex h-full min-h-0 shrink-0 flex-col bg-main-panel-bg shadow-[inset_-0.5px_0_0_0_var(--color-border-primary)]"
      data-testid="inbox-conversation-rail"
      ref={railRef}
      style={{ flexBasis: railWidth, width: railWidth }}
    >
      <RailResizeHandle
        hint={messages.rail_resize_hint()}
        label={messages.inbox_rail_resize()}
        minWidth={commaInboxConversationRailWidth}
        onWidthChange={setRailWidth}
        rail={railRef}
        testId="inbox-rail-resize"
        width={railWidth}
      />
      {children}
    </aside>
  );
}

const isRequestRow = (row: InboxListEntry): row is InboxRequestEntry =>
  "kind" in row &&
  (row.kind === "task_request" ||
    row.kind === "task_request_sent" ||
    row.kind === "collaboration_invite" ||
    row.kind === "people_joined");

/**
 * The Tasks in the order the list gives them, with each request placed before the first Task older than it: the
 * Tasks keep their order, and a request sits among them by when it came.
 */
function mergeByTime(
  items: readonly ProductInboxItem[],
  requests: readonly (InboxRequestEntry | InboxThreadEntry)[]
): InboxListEntry[] {
  const waiting = requests.toSorted(
    (a, b) => normalizeTimestamp(b.updatedAt) - normalizeTimestamp(a.updatedAt)
  );
  const merged: InboxListEntry[] = [];
  let next = 0;
  for (const item of items) {
    const time = normalizeTimestamp(item.updatedAt);
    while (next < waiting.length && normalizeTimestamp(waiting[next]!.updatedAt) > time)
      merged.push(waiting[next++]!);
    merged.push(item);
  }
  return [...merged, ...waiting.slice(next)];
}

/** Loading and empty copy, centered in the rail or the detail pane. */
export function InboxState({
  overlay = false,
  testId = "inbox-empty",
  title,
}: {
  /** Centred on the whole of its positioned container, over what else it holds, rather than in the flow. */
  overlay?: boolean;
  testId?: string;
  title: string;
}) {
  return (
    <div
      className={
        overlay
          ? "pointer-events-none absolute inset-0 flex items-center justify-center text-center"
          : "flex min-h-48 flex-1 flex-col items-center justify-center gap-md px-xl text-center"
      }
      data-testid={testId}
    >
      <span className="text-sm text-tertiary">{title}</span>
    </div>
  );
}

/** Follows the last row while a filter is on, saying what the filter hides. */
function InboxFilterFooter({
  hiddenCount,
  onClear,
}: {
  hiddenCount: number;
  onClear: () => void;
}) {
  const locale = useCommaLocale();
  const messages = useCommaMessages();

  return (
    <div
      className="flex flex-col items-center gap-xs px-md text-center"
      data-testid="inbox-filter-footer"
    >
      <p className="m-0 text-sm leading-5">
        <span className="font-medium text-primary">
          {messages.inbox_filter_notification_count({
            count: hiddenCount,
            formattedCount: formatNumber(hiddenCount, locale),
          })}
        </span>{" "}
        <span className="text-tertiary">{messages.inbox_hidden_by_filters()}</span>
      </p>
      <Button
        hierarchy="tertiary-gray"
        className="h-3xl! pl-sm [--comma-button-hover-bg:var(--color-bg-quaternary)]"
        iconTrailing={<XIcon />}
        onPress={onClear}
        size="small"
      >
        {messages.inbox_clear_filters()}
      </Button>
    </div>
  );
}
