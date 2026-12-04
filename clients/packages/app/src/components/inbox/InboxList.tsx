import { uiClock } from "@comma/ui/clock";
import {
  defaultRangeExtractor,
  useVirtualizer,
  type Virtualizer,
  type Rect,
} from "@tanstack/react-virtual";
import { ScrollArea } from "@comma/ui/components/scroll-area";
import {
  useCallback,
  useMemo,
  useRef,
  useState,
  useLayoutEffect,
  type ReactNode,
} from "react";
import type { ProductInboxItem } from "@comma/core-client";
import type { TaskReviewSeenMarks } from "../tasks/taskReviewAttention";
import { InboxRow, type InboxGroupModel } from "./InboxGroup";
import type { InboxRequestEntry } from "./TaskRequestInbox";

/** A row of the list: a Task's notification, or someone's request waiting for the owner. */
export type InboxListEntry = ProductInboxItem | InboxRequestEntry;

const isRequest = (entry: InboxListEntry): entry is InboxRequestEntry =>
  "kind" in entry &&
  (entry.kind === "task_request" ||
    entry.kind === "task_request_sent" ||
    entry.kind === "collaboration_invite" ||
    entry.kind === "people_joined");
import { isInboxItemUnread, type InboxUnreadMarks } from "./inboxDeletion";

/** A Task's row is two lines high when it has the latest Agent text to show. */
const hasSubtitle = (entry: InboxListEntry) =>
  !isRequest(entry) && Boolean(entry.latestAgentText);

export function InboxList({
  groups,
  renderRequest,
  onArchiveItem,
  onDeleteItem,
  onMarkReadItem,
  onMarkUnreadItem,
  onOpenItem,
  seenMarks,
  selectedConversationId,
  unreadMarks,
  label,
  children,
}: {
  groups: InboxGroupModel<InboxListEntry>[];
  /** A request's row, among the Tasks' by when it came. */
  renderRequest: (row: InboxRequestEntry) => ReactNode;
  onArchiveItem?: ((item: ProductInboxItem) => void) | undefined;
  onDeleteItem: (item: ProductInboxItem) => void;
  onMarkReadItem: (item: ProductInboxItem) => void;
  onMarkUnreadItem: (item: ProductInboxItem) => void;
  onOpenItem: (item: ProductInboxItem) => void;
  seenMarks: TaskReviewSeenMarks;
  selectedConversationId: string | undefined;
  unreadMarks: InboxUnreadMarks;
  label: string;
  children?: ReactNode;
}) {
  const viewport = useRef<HTMLDivElement>(null);
  const rectListener = useRef<
    ((rect: { width: number; height: number }) => void) | undefined
  >(undefined);
  const [probe, setProbe] = useState<HTMLDivElement | null>(null);
  const [rowHeight, setRowHeight] = useState(36);
  // What a Task's second line, its latest Agent text, adds to its row.
  const [subtitleHeight, setSubtitleHeight] = useState(20);
  const [focusedId, setFocusedId] = useState<string | null>(null);
  const rows = useMemo(
    () =>
      groups.flatMap((group) =>
        group.items.map((item, index) => ({
          item,
          heading: index === 0 ? group.label : undefined,
          last: index === group.items.length - 1,
        }))
      ),
    [groups]
  );
  const focusedIndex = useMemo(
    () => rows.findIndex((row) => row.item.id === focusedId),
    [rows, focusedId]
  );
  const measure = useCallback(() => {
    const element = viewport.current;
    if (element)
      rectListener.current?.({
        width: element.clientWidth,
        height: element.clientHeight,
      });
    if (probe) {
      const row = probe.getBoundingClientRect().height;
      if (row) setRowHeight(row);
      const subtitle = probe.firstElementChild?.getBoundingClientRect().height;
      if (subtitle) setSubtitleHeight(subtitle);
    }
  }, [probe]);
  const virtualizer = useVirtualizer({
    count: rows.length,
    getScrollElement: () => viewport.current,
    getItemKey: useCallback((index) => rows[index]!.item.id, [rows]),
    estimateSize: (index) =>
      rowHeight +
      (hasSubtitle(rows[index]!.item) ? subtitleHeight : 0) +
      (rows[index]!.heading ? rowHeight - 8 : 0) +
      (index === rows.length - 1 ? 0 : rows[index]!.last ? 12 : 2),
    overscan: 5,
    paddingStart: 12,
    initialRect: { width: 320, height: 720 },
    observeElementRect: useCallback(
      (
        instance: Virtualizer<HTMLDivElement, Element>,
        callback: (rect: Rect) => void
      ) => {
        rectListener.current = callback;
        const element = instance.scrollElement;
        if (element && element.clientHeight > 0)
          callback({ width: element.clientWidth, height: element.clientHeight });
        return () => {
          rectListener.current = undefined;
        };
      },
      []
    ),
    rangeExtractor: useCallback(
      (range) => {
        const indexes = defaultRangeExtractor(range);
        if (focusedIndex >= 0)
          for (
            let index = Math.max(0, focusedIndex - 1);
            index <= Math.min(rows.length - 1, focusedIndex + 1);
            index++
          )
            indexes.push(index);
        return [...new Set(indexes)].toSorted((a, b) => a - b);
      },
      [focusedIndex, rows.length]
    ),
  });
  useLayoutEffect(
    () => virtualizer.measure(),
    [rowHeight, subtitleHeight, virtualizer]
  );
  const minute = Math.floor(uiClock.now() / 60_000);
  return (
    <ScrollArea
      ref={viewport}
      className="min-h-0 flex-1"
      contentClassName="flex min-h-full flex-col gap-lg px-md pb-md"
      edgeEffect="mask"
      edgeMask={{ endSize: 24, startSize: 16 }}
      orientation="vertical"
      contentResizeTarget={probe}
      onContentResize={measure}
      onViewportResize={measure}
      viewportProps={{ "aria-label": label }}
    >
      <div
        ref={setProbe}
        aria-hidden
        style={{
          position: "absolute",
          visibility: "hidden",
          pointerEvents: "none",
          height: "calc(var(--text-sm--line-height) + var(--spacing-md) * 2)",
          width: 1,
        }}
      >
        <div
          style={{ height: "calc(var(--text-xs--line-height) + var(--spacing-xxs))" }}
        />
      </div>
      <ul
        className="m-0 list-none p-0"
        aria-label={label}
        data-testid="inbox-list"
        style={{ height: virtualizer.getTotalSize(), position: "relative" }}
        onFocusCapture={(event) =>
          setFocusedId(
            (event.target as HTMLElement).closest<HTMLElement>("[data-inbox-row-id]")
              ?.dataset.inboxRowId ?? null
          )
        }
        onBlurCapture={(event) => {
          if (!event.currentTarget.contains(event.relatedTarget as Node | null))
            setFocusedId(null);
        }}
      >
        {virtualizer.getVirtualItems().map((virtual) => {
          const { item, heading } = rows[virtual.index]!;
          return (
            <li
              key={virtual.key}
              aria-posinset={virtual.index + 1}
              aria-setsize={rows.length}
              data-inbox-row-id={item.id}
              style={{
                position: "absolute",
                top: 0,
                left: 0,
                width: "100%",
                transform: `translateY(${virtual.start}px)`,
              }}
            >
              {heading ? (
                <h2 className="m-0 px-md pb-md text-sm font-medium leading-5 tracking-[-0.14px] text-quaternary">
                  {heading}
                </h2>
              ) : null}
              {isRequest(item) ? (
                renderRequest(item)
              ) : (
                <InboxRow
                  conversationId={item.conversationId}
                  groupId={item.groupId}
                  workspaceId={item.workspaceId}
                  title={item.title}
                  latestAgentText={item.latestAgentText}
                  status={item.status}
                  updatedAt={item.updatedAt}
                  loop={item.loop}
                  origin={item.origin}
                  requestedBy={item.requestedBy}
                  selected={item.conversationId === selectedConversationId}
                  unread={isInboxItemUnread(seenMarks, unreadMarks, item)}
                  minute={minute}
                  onArchive={
                    onArchiveItem &&
                    !item.unsupported?.includes("archive") &&
                    item.archiveAvailability?.allowed &&
                    item.archiveVersion
                      ? () => onArchiveItem(item)
                      : undefined
                  }
                  onDelete={() => onDeleteItem(item)}
                  onMarkRead={() => onMarkReadItem(item)}
                  onMarkUnread={() => onMarkUnreadItem(item)}
                  onOpen={() => onOpenItem(item)}
                />
              )}
            </li>
          );
        })}
      </ul>
      {children}
    </ScrollArea>
  );
}
