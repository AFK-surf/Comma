import { uiClock } from "@comma/ui/clock";
import {
  defaultRangeExtractor,
  useVirtualizer,
  type Virtualizer,
  type Rect,
} from "@tanstack/react-virtual";
import { ScrollArea } from "@comma/ui/components/scroll-area";
import { cx } from "@comma/ui/components/utils";
import {
  useCallback,
  useMemo,
  useRef,
  useState,
  useLayoutEffect,
  type ReactNode,
} from "react";
import type { ChatThreadSummary } from "@comma/chat-contract";
import type { ProductInboxItem } from "@comma/core-client";
import { useHomeSpacesEnabled } from "../homeSpacesFlag";
import type { TaskReviewSeenMarks } from "../tasks/taskReviewAttention";
import { InboxRow, type InboxGroupModel } from "./InboxGroup";
import {
  taskRowLayout,
  taskRowShape,
  threadRowShape,
  type InboxRowShape,
} from "./inboxRowContext";
import type { InboxRequestEntry } from "./TaskRequestInbox";

/** A thread of the Router chat, among the Tasks by its latest reply. */
export type InboxThreadEntry = {
  kind: "router_thread";
  id: string;
  summary: ChatThreadSummary;
  updatedAt: number;
};

export const inboxThreadEntry = (summary: ChatThreadSummary): InboxThreadEntry => ({
  id: `thread:${summary.rootMessageId}`,
  kind: "router_thread",
  summary,
  updatedAt: summary.lastReplyAt,
});

/** A row of the list: a Task's notification, someone's request waiting for the owner, or a Router thread. */
export type InboxListEntry = ProductInboxItem | InboxRequestEntry | InboxThreadEntry;

export const isInboxThreadEntry = (entry: InboxListEntry): entry is InboxThreadEntry =>
  "kind" in entry && entry.kind === "router_thread";

/**
 * The lines a row shows around its title. The rows lay themselves out with the same helpers, so the list sizes each
 * row as it draws it.
 */
export function inboxRowShape(entry: InboxListEntry): InboxRowShape {
  if (isInboxThreadEntry(entry)) return threadRowShape();
  if (isRequest(entry)) return { eyebrow: false, subtitle: true, footer: false };
  return taskRowShape(taskRowLayout(entry));
}

const isRequest = (entry: InboxListEntry): entry is InboxRequestEntry =>
  "kind" in entry &&
  (entry.kind === "task_request" ||
    entry.kind === "task_request_sent" ||
    entry.kind === "collaboration_invite" ||
    entry.kind === "people_joined");
import { isInboxItemUnread, type InboxUnreadMarks } from "./inboxDeletion";

/** A probe line's height with the gap above it. */
const withGap = (line: Element | undefined) =>
  line
    ? line.getBoundingClientRect().height +
      (Number.parseFloat(getComputedStyle(line).marginTop) || 0)
    : 0;

export function InboxList({
  groups,
  renderRequest,
  renderThread,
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
  /** A Router thread's row, among the rest by its latest reply. */
  renderThread?: ((row: InboxThreadEntry) => ReactNode) | undefined;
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
  // What every row's second line (what was said, or what came of it) adds to it.
  const [subtitleHeight, setSubtitleHeight] = useState(22);
  // What a small line (a row's eyebrow or footer) adds to it.
  const [smallLineHeight, setSmallLineHeight] = useState(18);
  // The footer's, set back 2px further; and what a row of three lines adds to its padding.
  const [footerHeight, setFooterHeight] = useState(20);
  const [layeredPadding, setLayeredPadding] = useState(4);
  const [focusedId, setFocusedId] = useState<string | null>(null);
  // On the window's chrome a plain row is 4px lower, and the sidebar insets the rows itself.
  const homeSpaces = useHomeSpacesEnabled();
  const headingInset = homeSpaces ? 4 : 8;
  const rows = useMemo(
    () =>
      groups.flatMap((group) =>
        group.items.map((item, index) => ({
          item,
          heading: index === 0 ? group.label : undefined,
          last: index === group.items.length - 1,
          shape: inboxRowShape(item),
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
      const eyebrow = withGap(probe.children[1]);
      if (eyebrow) setSmallLineHeight(eyebrow);
      const footer = withGap(probe.children[2]);
      if (footer) setFooterHeight(footer);
      const layered = probe.children[3]?.getBoundingClientRect().height;
      const plain = probe.children[4]?.getBoundingClientRect().height;
      if (layered !== undefined && plain !== undefined)
        setLayeredPadding(layered - plain);
    }
  }, [probe]);
  const virtualizer = useVirtualizer({
    count: rows.length,
    getScrollElement: () => viewport.current,
    getItemKey: useCallback((index) => rows[index]!.item.id, [rows]),
    estimateSize: (index) =>
      rowHeight +
      (rows[index]!.shape.subtitle ? subtitleHeight : 0) +
      (rows[index]!.shape.eyebrow ? smallLineHeight : 0) +
      (rows[index]!.shape.footer ? footerHeight : 0) +
      (rows[index]!.shape.eyebrow || rows[index]!.shape.footer ? layeredPadding : 0) +
      (rows[index]!.heading ? rowHeight - headingInset : 0) +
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
  // A row that changes its lines (someone spoke in its Task, its Worker spoke first) moves the rows below it at once.
  const shapes = rows
    .map(
      ({ heading, last, shape }) =>
        `${+shape.eyebrow}${+shape.subtitle}${+shape.footer}${+Boolean(heading)}${+last}`
    )
    .join("");
  useLayoutEffect(
    () => virtualizer.measure(),
    [
      footerHeight,
      layeredPadding,
      shapes,
      smallLineHeight,
      rowHeight,
      subtitleHeight,
      virtualizer,
    ]
  );
  const minute = Math.floor(uiClock.now() / 60_000);
  return (
    <ScrollArea
      ref={viewport}
      className={cx("min-h-0 flex-1", homeSpaces && "comma-inbox-scroll")}
      // Rows run 4px from the rail's edges, their content 16px in from there (InboxItem's own padding).
      contentClassName={cx(
        "flex min-h-full flex-col gap-lg pb-md",
        !homeSpaces && "px-xs"
      )}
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
          height:
            "calc(var(--text-sm--line-height) + var(--comma-inbox-item-padding, var(--spacing-md)) * 2)",
          width: 1,
        }}
      >
        <div
          style={{ height: "calc(var(--text-sm--line-height) + var(--spacing-xxs))" }}
        />
        {/* The small lines as InboxItem draws them, with their gaps: the eyebrow's, then the footer's, set back 2px
            more; and a row of three lines' padding beside a plain row's. */}
        <div className="text-xs leading-4" style={{ marginTop: "var(--spacing-xxs)" }}>
          &nbsp;
        </div>
        <div
          className="text-xs leading-4"
          style={{ marginTop: "calc(var(--spacing-xxs) + 2px)" }}
        >
          &nbsp;
        </div>
        <div className="py-[10px]" />
        <div className="py-[var(--comma-inbox-item-padding,var(--spacing-md))]" />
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
                <h2 className="m-0 px-lg pb-md text-sm font-medium leading-5 tracking-[-0.14px] text-quaternary">
                  {heading}
                </h2>
              ) : null}
              {isInboxThreadEntry(item) ? (
                renderThread?.(item)
              ) : isRequest(item) ? (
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
                  latestCollabMessage={item.latestCollabMessage}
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
