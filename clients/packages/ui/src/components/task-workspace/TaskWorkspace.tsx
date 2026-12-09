import { TaskArchiveMenu } from "./TaskArchiveMenu";
import {
  formatDate,
  formatNumber,
  messages as i18nCatalog,
  type CommaLocale,
} from "@comma/i18n";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { uiClock } from "../../clock";
import {
  memo,
  startTransition,
  useCallback,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  type KeyboardEvent,
  type MouseEvent,
  type ReactNode,
  type RefObject,
} from "react";
import { Focusable } from "react-aria-components";
import { Button } from "../Button";
import { Checkbox } from "../checkbox";
import { ChatPanelMessageItem } from "../chat-panel";
import {
  ArchiveIcon,
  Cursor1Icon,
  ExclamationTriangleIcon,
  ListChecksIcon,
  PlusSmallIcon,
} from "../icons";
import { PageLoading } from "../PageLoading";
import { MarkdownStream, type MarkdownStreamClipboard } from "../markdown-stream";
import { ScrollArea, ScrollAreaLoadMore } from "../scroll-area";
import { SelectionBar, selectionBarButtonClasses } from "../selection-bar";
import { toast } from "../toast";
import {
  TaskBoard,
  TaskBoardColumn,
  TaskBoardToolbar,
  TaskCardReorderItem,
  TaskCardReorderList,
  applyManualOrder,
  type TaskView,
} from "../task-board";
import { TaskChatPanel } from "../task-chat-panel";
import {
  TaskFeedView,
  type TaskFeedColumnId,
  type TaskFeedViewProps,
} from "../task-feed";
import { TaskListGroup, TaskListItem, type TaskListGroupProps } from "../TaskListItem";
import { Tooltip } from "../tooltip";
import { cx } from "../utils";
import { useTaskProgress } from "./taskProgress";
import {
  TASK_STATUS_COLUMNS,
  TASK_WORKERS,
  TaskSummaryCard,
  taskStatusIcon,
  taskStatusLabel,
  taskUpdatedAtLabel,
  type TaskStatusBucket,
  type TaskSummaryViewModel,
  type TaskWorker,
  type TaskWorkspaceMessage,
} from "./TaskSummaryCard";
import {
  TaskWorkspaceToolbarActions,
  isTaskFilterSectionNarrowed,
  type TaskFilterSection,
  type TaskFilterSectionGroup,
} from "./TaskWorkspaceToolbarActions";

export type TaskWorkspaceTask = TaskSummaryViewModel & {
  conversationId: string;
  groupId: string;
  messages: TaskWorkspaceMessage[];
  workspaceId: string;
};

export type TaskWorkspaceProps = {
  capabilityState?: "ready" | "planned";
  className?: string;
  /** Feed view state and callbacks when the user switches to `view === "feed"`. */
  feed?: TaskFeedViewProps | undefined;
  /** Extra filter dimensions (labels, platforms, dates) the caller resolves and narrows by. */
  filterSections?: readonly (TaskFilterSection | TaskFilterSectionGroup)[] | undefined;
  /** Chips under a card's title, e.g. its labels and where it was asked for. */
  renderTaskBadges?: ((task: TaskWorkspaceTask) => ReactNode) | undefined;
  /**
   * What the split Inbox rail shows beside a Task's title, such as the faces of
   * the people on it. Nothing when it returns nothing.
   */
  renderInboxRowBadges?: ((task: TaskWorkspaceTask) => ReactNode) | undefined;
  hasMore?: boolean | undefined;
  initialTaskId?: string;
  initialStatus?: TaskStatusBucket | undefined;
  initialView?: TaskView;
  onPrepareView?: ((view: TaskView) => void) | undefined;
  onViewChange?: ((view: TaskView) => void) | undefined;
  isDark?: boolean;
  loadError?: string | undefined;
  loadMoreError?: string | undefined;
  loadMorePending?: boolean | undefined;
  loading?: boolean | undefined;
  onCopyLink?: ((task: TaskWorkspaceTask) => Promise<void> | void) | undefined;
  codeClipboard?: MarkdownStreamClipboard | undefined;
  onChatWithComma?: (() => void) | undefined;
  onCreateTask?: (() => void) | undefined;
  onExpand?: ((task: TaskWorkspaceTask) => void) | undefined;
  onLoadMore?: (() => Promise<void> | void) | undefined;
  /**
   * Opens a Task. `shown` is every Task on show, in the order the reader sees
   * them (column by column, then down each column), so the opened Task's page
   * can step to its neighbours.
   */
  onOpenTask?:
    | ((task: TaskWorkspaceTask, shown: readonly TaskWorkspaceTask[]) => void)
    | undefined;
  /** Visible navigation targets, for bounded preparation owned by the runtime. */
  onVisibleTasksChange?: ((tasks: readonly TaskWorkspaceTask[]) => void) | undefined;
  /**
   * Hands a multi-selection to the Comma assistant. Its presence turns
   * selection on: shift-click a card or a row (or tick a row's checkbox) to
   * start one, then plain clicks toggle until the bar is closed.
   */
  onAskComma?: ((tasks: readonly TaskWorkspaceTask[]) => void) | undefined;
  onRetry?: (() => Promise<void> | void) | undefined;
  onSendMessage?:
    | ((task: TaskWorkspaceTask, text: string) => Promise<void> | void)
    | undefined;
  /**
   * Persisted per-bucket card order to layer over the projection. When given
   * together with `onTaskOrderChange`, drops report there instead of into the
   * board's own session state.
   */
  taskOrder?: Partial<Record<TaskStatusBucket, readonly string[]>> | undefined;
  onTaskOrderChange?: ((bucket: TaskStatusBucket, ids: string[]) => void) | undefined;
  tasks?: readonly TaskWorkspaceTask[];
  userEmail?: string;
  /**
   * Worker values the caller can resolve from real task data. Omit this to
   * keep the Worker filter unavailable rather than exposing a non-functional
   * control.
   */
  workerFilterOptions?: readonly TaskWorker[];
  /** Controlled selection for the split-pane Tasks `inbox` view (matches `task.id` or `task.conversationId`). */
  inboxSelectedTaskId?: string | undefined;
  /** Called when the user selects or clears a Task in the split-pane Tasks `inbox` view. */
  onInboxSelectTask?: ((task: TaskWorkspaceTask | undefined) => void) | undefined;
  /** Optional full-height detail node shown in the Tasks `inbox` right pane while a newly created Task is arriving in the list. */
  inboxDetailOverride?: ReactNode;
  /** Renders the live Task conversation on the right side of the Tasks `inbox` view. */
  renderInboxDetail?:
    | ((
        task: TaskWorkspaceTask,
        context: {
          onSelectTask: (next: TaskWorkspaceTask | undefined) => void;
          orderedTasks: readonly TaskWorkspaceTask[];
        }
      ) => ReactNode)
    | undefined;
  /** Renders the right pane of the Tasks `inbox` view when empty or no Task is selected (e.g. inline New Task composer). */
  renderInboxEmpty?: (() => ReactNode) | undefined;
  /** Increment to focus the inline New Task prompt in the split `inbox` view (e.g. from the `⌘N` shortcut). */
  inboxNewTaskFocusRequest?: number | undefined;
  /** Called when the split `inbox` toolbar reveals the inline New Task panel. */
  onShowInlineNewTask?: (() => void) | undefined;
  /** One line shown under the toolbar, above the Tasks (the sandbox keepalive), or nothing. */
  notice?: ReactNode;
};

const TASKS_NOT_CONNECTED_TOAST_ID = "tasks-not-connected";
const TASKS_SYNC_ERROR_TOAST_ID = "tasks-sync-error";
const TASKS_INBOX_RAIL_STORAGE_KEY = "comma.tasksInboxRailWidth";
const DEFAULT_INBOX_RAIL_WIDTH = 312;
const MIN_INBOX_RAIL_WIDTH = 240;
const RAIL_RESIZE_CLICK_SLOP = 3;
const RAIL_RESIZE_KEY_STEP = 16;

function maxInboxRailWidth() {
  return Math.max(
    DEFAULT_INBOX_RAIL_WIDTH,
    Math.floor((globalThis.window?.innerWidth ?? 0) / 2)
  );
}

function clampInboxRailWidth(width: number) {
  return Math.min(
    Math.max(Math.round(width), MIN_INBOX_RAIL_WIDTH),
    maxInboxRailWidth()
  );
}

function readStoredInboxRailWidth(): number | undefined {
  try {
    const raw = globalThis.localStorage?.getItem(TASKS_INBOX_RAIL_STORAGE_KEY);
    const width = raw ? Number(raw) : Number.NaN;
    return Number.isFinite(width) &&
      width >= MIN_INBOX_RAIL_WIDTH &&
      width !== DEFAULT_INBOX_RAIL_WIDTH
      ? width
      : undefined;
  } catch {
    return undefined;
  }
}

function storeInboxRailWidth(width: number | undefined) {
  try {
    if (width === undefined) {
      globalThis.localStorage?.removeItem(TASKS_INBOX_RAIL_STORAGE_KEY);
    } else {
      globalThis.localStorage?.setItem(TASKS_INBOX_RAIL_STORAGE_KEY, String(width));
    }
  } catch {
    // A blocked storage write still keeps the width for this session.
  }
}

function useTaskInboxRailWidth() {
  const [chosen, setChosen] = useState<number | undefined>(() =>
    readStoredInboxRailWidth()
  );
  const [, setWindowWidth] = useState(() => globalThis.window?.innerWidth ?? 0);
  useEffect(() => {
    if (chosen === undefined) return;
    const follow = () => setWindowWidth(window.innerWidth);
    window.addEventListener("resize", follow);
    return () => window.removeEventListener("resize", follow);
  }, [chosen]);
  const setWidth = useCallback((width: number | undefined) => {
    const next =
      width === undefined || Math.round(width) === DEFAULT_INBOX_RAIL_WIDTH
        ? undefined
        : clampInboxRailWidth(width);
    storeInboxRailWidth(next);
    setChosen(next);
  }, []);
  return {
    setWidth,
    width:
      chosen === undefined ? DEFAULT_INBOX_RAIL_WIDTH : clampInboxRailWidth(chosen),
  };
}

function preventRailResizeSelection(event: Event) {
  event.preventDefault();
}

function applyInboxRailWidth(rail: HTMLElement, width: number) {
  rail.style.flexBasis = `${width}px`;
  rail.style.width = `${width}px`;
}

function TaskInboxRailResizeHandle({
  hint,
  label,
  onWidthChange,
  rail,
  width,
}: {
  hint: string;
  label: string;
  onWidthChange: (width: number | undefined) => void;
  rail: RefObject<HTMLElement | null>;
  width: number;
}) {
  const stop = useRef<(() => void) | null>(null);
  const [resizing, setResizing] = useState(false);
  useEffect(() => () => stop.current?.(), []);

  return (
    <button
      aria-label={label}
      className="comma-rail-resize absolute inset-y-0 -right-1 z-[3] w-2 cursor-col-resize border-0 bg-transparent p-0"
      data-comma-functional-cursor=""
      data-edge="border"
      data-resizing={resizing ? "true" : undefined}
      data-testid="tasks-inbox-rail-resize"
      onKeyDown={(event) => {
        if (event.key === "ArrowLeft" || event.key === "ArrowRight") {
          event.preventDefault();
          onWidthChange(
            clampInboxRailWidth(
              width +
                (event.key === "ArrowRight"
                  ? RAIL_RESIZE_KEY_STEP
                  : -RAIL_RESIZE_KEY_STEP)
            )
          );
        } else if (event.key === "Enter" || event.key === " ") {
          event.preventDefault();
          onWidthChange(undefined);
        }
      }}
      onPointerDown={(event) => {
        const element = rail.current;
        if (event.button !== 0 || !element) return;
        event.preventDefault();
        stop.current?.();
        const target = event.currentTarget;
        const pointerId = event.pointerId;
        const startX = event.clientX;
        const startWidth = width;
        let dragged = false;
        let next = startWidth;
        target.setPointerCapture?.(pointerId);
        document.addEventListener("selectstart", preventRailResizeSelection);
        const move = (moved: PointerEvent) => {
          if (moved.pointerId !== pointerId) return;
          const dx = moved.clientX - startX;
          if (!dragged && Math.abs(dx) < RAIL_RESIZE_CLICK_SLOP) return;
          if (!dragged) {
            dragged = true;
            element.dataset.railResizing = "true";
            setResizing(true);
          }
          next = clampInboxRailWidth(startWidth + dx);
          applyInboxRailWidth(element, next);
        };
        const finish = () => {
          target.removeEventListener("pointermove", move);
          target.removeEventListener("pointerup", end);
          target.removeEventListener("pointercancel", end);
          document.removeEventListener("selectstart", preventRailResizeSelection);
          if (target.hasPointerCapture?.(pointerId)) {
            target.releasePointerCapture(pointerId);
          }
          delete element.dataset.railResizing;
          setResizing(false);
          stop.current = null;
        };
        const end = (ended: PointerEvent) => {
          if (ended.pointerId !== pointerId) return;
          finish();
          if (ended.type !== "pointerup") {
            if (dragged) applyInboxRailWidth(element, startWidth);
            return;
          }
          onWidthChange(dragged ? next : undefined);
        };
        target.addEventListener("pointermove", move);
        target.addEventListener("pointerup", end);
        target.addEventListener("pointercancel", end);
        stop.current = finish;
      }}
      title={hint}
      type="button"
    />
  );
}
const FEED_COLUMN_IDS: readonly TaskFeedColumnId[] = [
  "needs_review",
  "in_progress",
  "done",
  "cancelled",
];

/**
 * Complete Tasks product surface. Runtime owners supply task projections and
 * side effects; this component owns the header, view switching, task content,
 * selection, and optional detail conversation.
 */
export function TaskWorkspace({
  capabilityState = "ready",
  className,
  feed,
  filterSections = [],
  renderInboxRowBadges,
  renderTaskBadges,
  hasMore = false,
  inboxDetailOverride,
  inboxNewTaskFocusRequest,
  inboxSelectedTaskId,
  initialTaskId,
  initialView = "inbox",
  initialStatus,
  isDark = false,
  loadError,
  loadMoreError,
  loadMorePending = false,
  loading = false,
  onCopyLink,
  codeClipboard,
  onChatWithComma,
  onCreateTask,
  onExpand,
  onInboxSelectTask,
  onShowInlineNewTask,
  onLoadMore,
  onAskComma,
  onOpenTask,
  onPrepareView,
  onViewChange,
  onVisibleTasksChange,
  onRetry,
  onSendMessage,
  renderInboxDetail,
  renderInboxEmpty,
  taskOrder,
  onTaskOrderChange,
  tasks = [],
  userEmail,
  workerFilterOptions,
  notice,
}: TaskWorkspaceProps) {
  const rootRef = useRef<HTMLElement | null>(null);
  const inboxRailRef = useRef<HTMLDivElement | null>(null);
  const { setWidth: setInboxRailWidth, width: inboxRailWidth } =
    useTaskInboxRailWidth();
  const locale = useCommaLocale();
  const messages = useCommaMessages();
  const [selectedTaskId, setSelectedTaskId] = useState<string | undefined>(
    initialTaskId
  );
  const [internalInboxTaskId, setInternalInboxTaskId] = useState<string | undefined>(
    initialTaskId
  );
  const isInboxControlled =
    inboxSelectedTaskId !== undefined || onInboxSelectTask !== undefined;
  const activeInboxTaskKey = isInboxControlled
    ? inboxSelectedTaskId
    : internalInboxTaskId;
  const selectInboxTask = useCallback(
    (task: TaskWorkspaceTask | undefined) => {
      if (!isInboxControlled) {
        setInternalInboxTaskId(task?.id);
      }
      onInboxSelectTask?.(task);
    },
    [isInboxControlled, onInboxSelectTask]
  );
  const [view, setView] = useState<TaskView>(initialView);
  useEffect(() => {
    setView((current) => (current === initialView ? current : initialView));
  }, [initialView]);
  const [selectedStatuses, setSelectedStatuses] = useState<
    ReadonlySet<TaskStatusBucket>
  >(
    () =>
      new Set(
        initialStatus
          ? [initialStatus]
          : TASK_STATUS_COLUMNS.map((column) => column.bucket)
      )
  );
  const [excludedWorkers, setExcludedWorkers] = useState<ReadonlySet<TaskWorker>>(
    () => new Set()
  );
  const [actionError, setActionError] = useState<string | undefined>();
  /**
   * Card order the user set by dragging, per column. It layers over the
   * projection's own order, which stays the source of truth for anything the
   * user has not moved: tasks that arrive later lead the column the way they
   * do by default, and the drop that follows folds them into the manual run.
   */
  const [internalOrder, setInternalOrder] = useState<
    Partial<Record<TaskStatusBucket, readonly string[]>>
  >({});
  const manualOrder = taskOrder ?? internalOrder;
  const selectedTask = tasks.find((task) => task.id === selectedTaskId);
  const hasTasks = tasks.length > 0;
  const availableWorkers = useMemo(
    () =>
      TASK_WORKERS.filter((worker) => workerFilterOptions?.includes(worker) ?? false),
    [workerFilterOptions]
  );
  const selectedWorkers = useMemo(
    () => new Set(availableWorkers.filter((worker) => !excludedWorkers.has(worker))),
    [availableWorkers, excludedWorkers]
  );

  useEffect(() => {
    setSelectedTaskId(initialTaskId);
    setActionError(undefined);
  }, [initialTaskId]);

  useEffect(() => {
    if (selectedTaskId && !tasks.some((task) => task.id === selectedTaskId)) {
      setSelectedTaskId(undefined);
    }
  }, [selectedTaskId, tasks]);

  useEffect(() => {
    if (
      internalInboxTaskId &&
      !tasks.some(
        (task) =>
          task.id === internalInboxTaskId || task.conversationId === internalInboxTaskId
      )
    ) {
      setInternalInboxTaskId(undefined);
    }
  }, [internalInboxTaskId, tasks]);

  const isStatusFiltered = selectedStatuses.size < TASK_STATUS_COLUMNS.length;
  const isWorkerFiltered =
    availableWorkers.length > 0 && selectedWorkers.size < availableWorkers.length;
  const isSectionFiltered = filterSections.some(isTaskFilterSectionNarrowed);
  const isFiltered = isStatusFiltered || isWorkerFiltered || isSectionFiltered;

  const filteredTasks = useMemo(
    () =>
      tasks.filter(
        (task) =>
          selectedStatuses.has(task.statusBucket) &&
          (!isWorkerFiltered ||
            (task.worker !== undefined && selectedWorkers.has(task.worker)))
      ),
    [isWorkerFiltered, selectedStatuses, selectedWorkers, tasks]
  );
  // A column with nothing in it says nothing the toolbar's filter does not
  // already say, so the board only shows the ones holding cards.
  const sections = useMemo(
    () =>
      groupTasksByStatus(filteredTasks, selectedStatuses)
        .filter(({ tasks: sectionTasks }) => sectionTasks.length > 0)
        .map(({ column, tasks: sectionTasks }) => {
          const ordered = applyManualOrder(sectionTasks, manualOrder[column.bucket]);
          return { column, tasks: ordered, ids: ordered.map((task) => task.id) };
        }),
    [filteredTasks, manualOrder, selectedStatuses]
  );
  const statusCounts = useMemo(() => {
    if (view === "feed" && tasks.length === 0 && (feed?.entries.length ?? 0) > 0) {
      return countTasksByStatus(feed!.entries);
    }
    return countTasksByStatus(tasks);
  }, [feed, tasks, view]);
  const workerCounts = useMemo(() => countTasksByWorker(tasks), [tasks]);
  const tasksByConversationId = useMemo(
    () => new Map(tasks.map((task) => [task.conversationId, task])),
    [tasks]
  );
  const filteredFeedEntries = useMemo(() => {
    const source = feed?.entries ?? [];
    if (!isStatusFiltered && !isWorkerFiltered) return source;
    return source.filter((entry) => {
      if (isStatusFiltered && !selectedStatuses.has(entry.statusBucket)) {
        return false;
      }
      if (isWorkerFiltered) {
        const worker = tasksByConversationId.get(entry.conversationId)?.worker;
        if (worker === undefined || !selectedWorkers.has(worker)) return false;
      }
      return true;
    });
  }, [
    feed?.entries,
    isStatusFiltered,
    isWorkerFiltered,
    selectedStatuses,
    selectedWorkers,
    tasksByConversationId,
  ]);
  const allowedFeedColumns = useMemo(
    () =>
      isStatusFiltered
        ? FEED_COLUMN_IDS.filter((col) => selectedStatuses.has(col))
        : undefined,
    [isStatusFiltered, selectedStatuses]
  );
  const showFeedFilterEmptyState =
    view === "feed" &&
    !feed?.loading &&
    !feed?.loadError &&
    isFiltered &&
    (filteredFeedEntries.length === 0 ||
      (allowedFeedColumns !== undefined && allowedFeedColumns.length === 0));
  const visibleError = loadError ?? loadMoreError ?? actionError;
  const showEmptyState = !hasTasks && !loading && !visibleError;
  const showLoadingState = !hasTasks && loading;
  const showErrorState = !hasTasks && Boolean(visibleError);
  // Degraded states surface as persistent toasts (the board itself stays
  // usable) and dismiss themselves once the condition clears.
  useEffect(() => {
    if (capabilityState !== "planned") {
      toast.dismiss(TASKS_NOT_CONNECTED_TOAST_ID);
      return undefined;
    }
    toast.info(messages.tasks_not_connected(), {
      duration: Number.POSITIVE_INFINITY,
      id: TASKS_NOT_CONNECTED_TOAST_ID,
      testId: "tasks-not-connected",
    });
    return () => {
      toast.dismiss(TASKS_NOT_CONNECTED_TOAST_ID);
    };
  }, [capabilityState, messages]);
  const degradedError = hasTasks ? visibleError : undefined;
  useEffect(() => {
    if (!degradedError) {
      toast.dismiss(TASKS_SYNC_ERROR_TOAST_ID);
      return undefined;
    }
    toast.error(degradedError, {
      duration: Number.POSITIVE_INFINITY,
      id: TASKS_SYNC_ERROR_TOAST_ID,
      testId: "tasks-sync-error",
    });
    return () => {
      toast.dismiss(TASKS_SYNC_ERROR_TOAST_ID);
    };
  }, [degradedError]);

  // Status groups the reader folded in the list. Their Tasks are not on show,
  // so an opened Task's page does not step into them.
  const [foldedGroups, setFoldedGroups] = useState<ReadonlySet<TaskStatusBucket>>(
    () => new Set()
  );
  const setGroupOpen = useCallback((bucket: TaskStatusBucket, open: boolean) => {
    setFoldedGroups((current) => {
      if (current.has(bucket) !== open) return current;
      const next = new Set(current);
      if (open) next.delete(bucket);
      else next.add(bucket);
      return next;
    });
  }, []);
  // Read at open time so a press handler does not change with every reorder.
  const shownRef = useRef({ foldedGroups, sections, view });
  shownRef.current = { foldedGroups, sections, view };
  const selectTask = useCallback(
    (task: TaskWorkspaceTask) => {
      if (onOpenTask) {
        const shown = shownRef.current;
        onOpenTask(
          task,
          shown.sections.flatMap(({ column, tasks: sectionTasks }) =>
            shown.view === "list" && shown.foldedGroups.has(column.bucket)
              ? []
              : sectionTasks
          )
        );
        return;
      }
      setSelectedTaskId(task.id);
      setActionError(undefined);
    },
    [onOpenTask]
  );

  // Multi-selection: ids the reader has checked, kept only while their Tasks
  // are still on show. Shift-click starts one; while one stands, a plain
  // click toggles instead of opening, so a run of picks needs no modifier.
  const [checkedIds, setCheckedIds] = useState<ReadonlySet<string>>(() => new Set());
  const checkedTasks = useMemo(
    () => (onAskComma ? tasks.filter((task) => checkedIds.has(task.id)) : []),
    [checkedIds, onAskComma, tasks]
  );
  const selecting = checkedTasks.length > 0;
  // Read committed selection mode without replacing every row's click handler.
  const selectingRef = useRef(selecting);
  useLayoutEffect(() => {
    selectingRef.current = selecting;
  }, [selecting]);
  const clearChecked = useCallback(() => setCheckedIds(new Set()), []);
  const toggleChecked = useCallback((task: TaskWorkspaceTask, checked?: boolean) => {
    setCheckedIds((current) => {
      const next = new Set(current);
      if (checked ?? !next.has(task.id)) next.add(task.id);
      else next.delete(task.id);
      return next;
    });
  }, []);
  // Archive runs each checked Task's own action, the one its card menu
  // offers; a Task that cannot be archived yet (still running, or a station's)
  // is left in place, and the button and the notice say why.
  const archivableChecked = useMemo(
    () =>
      checkedTasks.filter(
        (task) => task.archiveAction !== undefined && !task.archiveAction.disabledReason
      ),
    [checkedTasks]
  );
  const archiveBlockReasons = useMemo(
    () => [
      ...new Set(
        checkedTasks.flatMap((task) =>
          task.archiveAction === undefined
            ? [messages.tasks_archive_not_here()]
            : task.archiveAction.disabledReason
              ? [task.archiveAction.disabledReason]
              : []
        )
      ),
    ],
    [checkedTasks, messages]
  );
  const archiveBlocked = archivableChecked.length === 0;
  const [archivingChecked, setArchivingChecked] = useState(false);
  const archiveChecked = async () => {
    const skipped = checkedTasks.length - archivableChecked.length;
    const reason = archiveBlockReasons.join(" · ");
    setArchivingChecked(true);
    try {
      await Promise.allSettled(
        archivableChecked.map((task) => task.archiveAction!.run())
      );
    } finally {
      setArchivingChecked(false);
      clearChecked();
    }
    if (skipped > 0) {
      toast.warning(
        messages.tasks_archive_selected_skipped({ count: String(skipped), reason }),
        {
          id: "tasks-archive-selected-skipped",
          testId: "tasks-archive-selected-skipped",
        }
      );
    }
  };
  const pressTask = useCallback(
    (task: TaskWorkspaceTask, event: MouseEvent | KeyboardEvent) => {
      if (onAskComma && (event.shiftKey || selectingRef.current)) {
        toggleChecked(task);
        return;
      }
      selectTask(task);
    },
    [onAskComma, toggleChecked, selectTask]
  );
  useEffect(() => {
    if (!selecting) return undefined;
    const onKeyDown = (event: globalThis.KeyboardEvent) => {
      if (event.key === "Escape") clearChecked();
    };
    document.addEventListener("keydown", onKeyDown);
    return () => document.removeEventListener("keydown", onKeyDown);
  }, [clearChecked, selecting]);

  // In the split Inbox, New task shows the inline New task panel on the right
  // instead of a dialog: it lets go of the selected Task (or the one just
  // created) and puts the cursor in the panel's prompt.
  const [inlineNewTaskFocus, setInlineNewTaskFocus] = useState(0);
  const lastExternalInlineFocusRef = useRef(inboxNewTaskFocusRequest ?? 0);
  const showInlineNewTask = useCallback(() => {
    if (activeInboxTaskKey !== undefined || inboxDetailOverride) {
      selectInboxTask(undefined);
    }
    onShowInlineNewTask?.();
    setInlineNewTaskFocus((count) => count + 1);
  }, [activeInboxTaskKey, inboxDetailOverride, onShowInlineNewTask, selectInboxTask]);
  useEffect(() => {
    if (inlineNewTaskFocus === 0) return;
    rootRef.current
      ?.querySelector<HTMLElement>('[data-testid="tasks-inbox-empty-detail"] textarea')
      ?.focus();
  }, [inlineNewTaskFocus]);
  useEffect(() => {
    const next = inboxNewTaskFocusRequest ?? 0;
    if (next === lastExternalInlineFocusRef.current) return;
    lastExternalInlineFocusRef.current = next;
    rootRef.current
      ?.querySelector<HTMLElement>('[data-testid="tasks-inbox-empty-detail"] textarea')
      ?.focus();
  }, [inboxNewTaskFocusRequest]);

  const toolbarActions = (
    <>
      <TaskWorkspaceToolbarActions
        filterSections={filterSections}
        onPrepareView={onPrepareView}
        onSelectedStatusesChange={setSelectedStatuses}
        onSelectedWorkersChange={(workers) =>
          setExcludedWorkers(
            new Set(availableWorkers.filter((worker) => !workers.has(worker)))
          )
        }
        // The menu closes in this event; the other view mounts every loaded
        // Task, so it renders without holding that response.
        onViewChange={(next) => {
          startTransition(() => setView(next));
          onViewChange?.(next);
        }}
        selectedStatuses={selectedStatuses}
        selectedWorkers={selectedWorkers}
        statusCounts={statusCounts}
        view={view}
        workerFilterOptions={availableWorkers}
        workerCounts={workerCounts}
      />
      {/* The board and list empty states offer task creation themselves. */}
      {onCreateTask &&
      ((view === "inbox" && renderInboxEmpty !== undefined) ||
        view === "feed" ||
        !showEmptyState) ? (
        // Sized as Drive's Transfer button, the toolbar button beside its filters.
        <Button
          className="h-auto gap-xs py-xs pr-lg pl-sm text-xs"
          data-testid="tasks-toolbar-new-task"
          hierarchy="secondary-gray"
          iconLeading={<PlusSmallIcon className="size-4 text-quaternary" />}
          onPress={
            view === "inbox" && renderInboxEmpty ? showInlineNewTask : onCreateTask
          }
          size="sm"
        >
          {messages.tasks_create_new()}
        </Button>
      ) : null}
    </>
  );

  // The next page loads as the reader reaches the end of the list. On the
  // board every column scrolls on its own over one shared page, so only a
  // column that scrolls asks for more when its end comes into view (a short
  // column's end is always in view). A board none of whose columns scrolls
  // has no end to reach: it pages on until one does or the list ends.
  // Resize can remove the last scrollable column without changing the tasks.
  // Recheck once React commits the shared ScrollArea resize notifications.
  const [boardSizeRevision, setBoardSizeRevision] = useState(0);
  const onColumnViewportResize = useCallback(
    () => setBoardSizeRevision((revision) => revision + 1),
    []
  );
  const canLoadMore = hasMore && onLoadMore !== undefined;
  const loadMoreFailed = loadMoreError !== undefined;
  const loadNextPage = useCallback(() => void onLoadMore?.(), [onLoadMore]);
  const pageEnd = (onlyWhenScrollable = false) =>
    onLoadMore ? (
      <ScrollAreaLoadMore
        className="py-md"
        failed={loadMoreFailed}
        hasMore={hasMore}
        loading={loadMorePending}
        onLoadMore={loadNextPage}
        onlyWhenScrollable={onlyWhenScrollable}
      />
    ) : null;
  useEffect(() => {
    const root = rootRef.current;
    if (view !== "board" || !root || !canLoadMore || loadMorePending || loadMoreFailed)
      return;
    const columns = root.querySelectorAll<HTMLElement>(
      '[data-slot="task-board-column"] [data-slot="scroll-area-viewport"]'
    );
    if (columns.length === 0) return;
    for (const column of columns) if (column.scrollHeight > column.clientHeight) return;
    loadNextPage();
  }, [
    canLoadMore,
    loadMoreFailed,
    loadMorePending,
    loadNextPage,
    sections,
    view,
    boardSizeRevision,
  ]);

  useEffect(() => {
    const root = rootRef.current;
    if (!root || !onVisibleTasksChange || typeof IntersectionObserver === "undefined")
      return;
    const nodes = [...root.querySelectorAll<HTMLElement>("[data-task-navigation-id]")];
    const visible = new Set<string>();
    const byId = new Map(tasks.map((task) => [task.id, task]));
    let intentId: string | undefined;
    const publish = () => {
      const ordered = nodes.flatMap((node) => {
        const id = node.dataset.taskNavigationId!;
        const task = visible.has(id) ? byId.get(id) : undefined;
        return task ? [task] : [];
      });
      const intent = ordered.find((task) => task.id === intentId);
      onVisibleTasksChange(
        intent ? [intent, ...ordered.filter((task) => task !== intent)] : ordered
      );
    };
    const prioritize = (event: Event) => {
      const id =
        event.target instanceof Element
          ? event.target.closest<HTMLElement>("[data-task-navigation-id]")?.dataset
              .taskNavigationId
          : undefined;
      if (id && id !== intentId) {
        intentId = id;
        publish();
      }
    };
    const observer = new IntersectionObserver(
      (entries) => {
        for (const entry of entries) {
          const id = (entry.target as HTMLElement).dataset.taskNavigationId!;
          if (entry.isIntersecting) visible.add(id);
          else visible.delete(id);
        }
        publish();
      },
      { root, threshold: 0.01 }
    );
    root.addEventListener("pointerover", prioritize);
    root.addEventListener("focusin", prioritize);
    for (const node of nodes) observer.observe(node);
    return () => {
      observer.disconnect();
      root.removeEventListener("pointerover", prioritize);
      root.removeEventListener("focusin", prioritize);
      onVisibleTasksChange([]);
    };
  }, [onVisibleTasksChange, sections, tasks, view]);

  const orderedInboxTasks = useMemo(
    () =>
      filteredTasks.toSorted(
        (a, b) =>
          normalizeTaskTimestamp(b.updatedAt) - normalizeTaskTimestamp(a.updatedAt)
      ),
    [filteredTasks]
  );
  const inboxDay = new Date(uiClock.now()).setHours(0, 0, 0, 0);
  const inboxGroups = useMemo(
    () =>
      groupTasksByDate(
        orderedInboxTasks,
        locale,
        inboxDay,
        messages.inbox_today(),
        messages.inbox_yesterday()
      ),
    [inboxDay, locale, messages, orderedInboxTasks]
  );
  const activeInboxTask = useMemo(
    () =>
      activeInboxTaskKey
        ? orderedInboxTasks.find(
            (task) =>
              task.id === activeInboxTaskKey ||
              task.conversationId === activeInboxTaskKey
          )
        : undefined,
    [activeInboxTaskKey, orderedInboxTasks]
  );
  const pressInboxTask = useCallback(
    (task: TaskWorkspaceTask, event: MouseEvent | KeyboardEvent) => {
      if (onAskComma && (event.shiftKey || selectingRef.current)) {
        toggleChecked(task);
        return;
      }
      selectInboxTask(task);
    },
    [onAskComma, selectInboxTask, toggleChecked]
  );
  const handleInboxRowKeyDown = useCallback(
    (task: TaskWorkspaceTask, event: KeyboardEvent) => {
      if (event.key !== "ArrowDown" && event.key !== "ArrowUp") return;
      if (orderedInboxTasks.length === 0) return;
      event.preventDefault();
      const currentIndex = orderedInboxTasks.findIndex((item) => item.id === task.id);
      const nextIndex =
        event.key === "ArrowDown"
          ? currentIndex < orderedInboxTasks.length - 1
            ? currentIndex + 1
            : 0
          : currentIndex > 0
            ? currentIndex - 1
            : orderedInboxTasks.length - 1;
      const nextTask = orderedInboxTasks[nextIndex];
      if (nextTask) selectInboxTask(nextTask);
    },
    [orderedInboxTasks, selectInboxTask]
  );

  return (
    <section
      ref={rootRef}
      aria-label={messages.tasks_region()}
      className={cx(
        "relative flex h-full min-h-0 w-full min-w-0 flex-1 flex-col bg-main-panel-bg",
        className
      )}
      aria-busy={loading || undefined}
      data-slot="task-workspace"
      data-testid="tasks-route"
    >
      <div className="flex min-h-0 min-w-0 flex-1">
        <div className="flex min-h-0 min-w-0 flex-1 flex-col">
          <TaskBoardToolbar
            actions={toolbarActions}
            className={
              view === "inbox"
                ? "shadow-[inset_0_-0.5px_0_0_var(--color-border-primary)]"
                : undefined
            }
            label={isFiltered ? messages.tasks_filtered() : messages.tasks_all()}
          />
          {notice}

          <div className="min-h-0 min-w-0 flex-1">
            {view === "inbox" ? (
              <div
                className="flex size-full min-h-0 min-w-0"
                data-slot="task-inbox-view"
                data-testid="tasks-inbox-view"
              >
                <div
                  aria-label={messages.tasks_inbox_rail_label()}
                  className="relative flex min-h-0 shrink-0 flex-col bg-main-panel-bg shadow-[inset_-0.5px_0_0_0_var(--color-border-primary)]"
                  data-slot="task-inbox-rail"
                  data-testid="tasks-inbox-rail"
                  ref={inboxRailRef}
                  style={{ flexBasis: inboxRailWidth, width: inboxRailWidth }}
                >
                  <TaskInboxRailResizeHandle
                    hint={messages.rail_resize_hint()}
                    label={messages.tasks_split_rail_resize()}
                    onWidthChange={setInboxRailWidth}
                    rail={inboxRailRef}
                    width={inboxRailWidth}
                  />
                  {showLoadingState ? (
                    <TaskWorkspaceLoadingState />
                  ) : showErrorState ? (
                    <TaskWorkspaceErrorState onRetry={onRetry} />
                  ) : showEmptyState ? (
                    renderInboxEmpty ? (
                      <>
                        <TaskWorkspaceCenteredState
                          className="gap-md"
                          slot="task-inbox-rail-empty"
                        >
                          <ListChecksIcon className="size-7 shrink-0 text-markdown-icon-primary" />
                          <h2 className="m-0 text-sm font-medium leading-5 tracking-[-0.14px] text-primary">
                            {messages.tasks_empty()}
                          </h2>
                          <p className="m-0 max-w-[220px] text-xs font-regular leading-4 text-tertiary">
                            {messages.tasks_empty_description()}
                          </p>
                        </TaskWorkspaceCenteredState>
                        {pageEnd()}
                      </>
                    ) : (
                      pageEnd()
                    )
                  ) : orderedInboxTasks.length === 0 ? (
                    <>
                      <TaskWorkspaceFilterEmptyState />
                      {pageEnd()}
                    </>
                  ) : (
                    <ScrollArea
                      className="size-full"
                      contentClassName="flex min-h-full flex-col gap-md p-md"
                      data-testid="tasks-inbox-list"
                      edgeEffect="mask"
                      orientation="vertical"
                    >
                      {inboxGroups.map((group) => (
                        <div className="flex flex-col gap-xxs" key={group.key}>
                          <div className="px-sm pt-xs pb-xxs text-xs font-medium text-tertiary">
                            {group.label}
                          </div>
                          {group.tasks.map((task) => (
                            <TaskWorkspaceInboxRow
                              renderBadges={renderInboxRowBadges}
                              checked={checkedIds.has(task.id)}
                              key={task.id}
                              locale={locale}
                              onKeyDown={handleInboxRowKeyDown}
                              onPress={pressInboxTask}
                              selected={task.id === activeInboxTask?.id}
                              task={task}
                            />
                          ))}
                        </div>
                      ))}
                      {pageEnd()}
                    </ScrollArea>
                  )}
                </div>

                <div
                  className="flex min-h-0 min-w-0 flex-1 flex-col bg-main-panel-bg"
                  data-slot="task-inbox-detail"
                  data-testid="tasks-inbox-detail"
                >
                  {activeInboxTask ? (
                    renderInboxDetail ? (
                      renderInboxDetail(activeInboxTask, {
                        onSelectTask: selectInboxTask,
                        orderedTasks: orderedInboxTasks,
                      })
                    ) : (
                      <TaskDetailPanel
                        {...(codeClipboard ? { codeClipboard } : {})}
                        className="size-full w-full flex-1"
                        isDark={isDark}
                        onClose={() => selectInboxTask(undefined)}
                        {...(onCopyLink
                          ? { onCopyLink: () => onCopyLink(activeInboxTask) }
                          : {})}
                        onError={setActionError}
                        {...(onOpenTask
                          ? {
                              onExpand: () =>
                                onOpenTask(activeInboxTask, orderedInboxTasks),
                            }
                          : onExpand
                            ? { onExpand: () => onExpand(activeInboxTask) }
                            : {})}
                        {...(onSendMessage
                          ? {
                              onSendMessage: (text: string) =>
                                onSendMessage(activeInboxTask, text),
                            }
                          : {})}
                        task={activeInboxTask}
                        userEmail={userEmail ?? messages.task_you()}
                      />
                    )
                  ) : inboxDetailOverride ? (
                    inboxDetailOverride
                  ) : renderInboxEmpty ? (
                    <div
                      className="flex min-h-0 flex-1 items-center-safe justify-center overflow-y-auto p-2xl"
                      data-testid="tasks-inbox-empty-detail"
                    >
                      {renderInboxEmpty()}
                    </div>
                  ) : !showLoadingState && !showErrorState ? (
                    <div
                      className="flex min-h-0 flex-1 items-center justify-center overflow-y-auto p-2xl"
                      data-testid="tasks-inbox-empty-detail"
                    >
                      <TaskWorkspaceEmptyState
                        onChatWithComma={onChatWithComma}
                        onCreateTask={onCreateTask}
                      />
                    </div>
                  ) : null}
                </div>
              </div>
            ) : view === "feed" ? (
              showFeedFilterEmptyState ? (
                <TaskWorkspaceFilterEmptyState />
              ) : (
                <TaskFeedView
                  onCreateTask={onCreateTask}
                  {...feed}
                  allowedColumns={allowedFeedColumns}
                  entries={filteredFeedEntries}
                  filterActive={isFiltered}
                />
              )
            ) : showLoadingState ? (
              <TaskWorkspaceLoadingState />
            ) : showErrorState ? (
              <TaskWorkspaceErrorState onRetry={onRetry} />
            ) : showEmptyState ? (
              <>
                <TaskWorkspaceEmptyState
                  onChatWithComma={onChatWithComma}
                  onCreateTask={onCreateTask}
                />
                {pageEnd()}
              </>
            ) : !hasTasks ? null : sections.length === 0 ? (
              <>
                <TaskWorkspaceFilterEmptyState />
                {pageEnd()}
              </>
            ) : view === "board" ? (
              <TaskBoard className="size-full" scrollAreaProps={{ edgeEffect: "mask" }}>
                {sections.map(({ column, tasks: sectionTasks, ids }) => (
                  <TaskBoardColumn
                    scrollAreaProps={{ onViewportResize: onColumnViewportResize }}
                    count={sectionTasks.length}
                    icon={column.icon}
                    key={column.bucket}
                    label={taskStatusLabel(column.bucket, locale)}
                  >
                    <TaskCardReorderList
                      ids={ids}
                      onReorder={(orderedIds) =>
                        onTaskOrderChange
                          ? onTaskOrderChange(column.bucket, orderedIds)
                          : setInternalOrder((current) => ({
                              ...current,
                              [column.bucket]: orderedIds,
                            }))
                      }
                    >
                      {sectionTasks.map((task) => (
                        <TaskWorkspaceBoardRow
                          checked={checkedIds.has(task.id)}
                          key={task.id}
                          locale={locale}
                          onPress={pressTask}
                          renderTaskBadges={renderTaskBadges}
                          selected={task.id === selectedTaskId}
                          task={task}
                        />
                      ))}
                    </TaskCardReorderList>
                    {pageEnd(true)}
                  </TaskBoardColumn>
                ))}
              </TaskBoard>
            ) : (
              <ScrollArea
                className="size-full bg-main-panel-bg"
                contentClassName="@container/tasks-list flex min-h-full flex-col gap-xs p-md"
                data-testid="tasks-list"
                edgeEffect="mask"
                orientation="vertical"
              >
                {sections.map(({ column, tasks: sectionTasks }) => (
                  <TaskListGroup
                    accent={taskStatusGroupAccent(column.bucket)}
                    count={sectionTasks.length}
                    icon={column.icon}
                    key={column.bucket}
                    label={taskStatusLabel(column.bucket, locale)}
                    onOpenChange={(open) => setGroupOpen(column.bucket, open)}
                    open={!foldedGroups.has(column.bucket)}
                  >
                    {sectionTasks.map((task) => (
                      <TaskWorkspaceListRow
                        renderTaskBadges={renderTaskBadges}
                        checked={checkedIds.has(task.id)}
                        key={task.id}
                        locale={locale}
                        onPress={pressTask}
                        {...(onAskComma ? { onToggleChecked: toggleChecked } : {})}
                        selected={task.id === selectedTaskId}
                        task={task}
                      />
                    ))}
                  </TaskListGroup>
                ))}
                {pageEnd()}
              </ScrollArea>
            )}
          </div>
        </div>

        {view !== "inbox" && selectedTask ? (
          <TaskDetailPanel
            {...(codeClipboard ? { codeClipboard } : {})}
            isDark={isDark}
            onClose={() => setSelectedTaskId(undefined)}
            {...(onCopyLink ? { onCopyLink: () => onCopyLink(selectedTask) } : {})}
            onError={setActionError}
            {...(onExpand ? { onExpand: () => onExpand(selectedTask) } : {})}
            {...(onSendMessage
              ? {
                  onSendMessage: (text: string) => onSendMessage(selectedTask, text),
                }
              : {})}
            task={selectedTask}
            userEmail={userEmail ?? messages.task_you()}
          />
        ) : null}
      </div>
      {onAskComma && selecting ? (
        <SelectionBar
          aria-label={messages.tasks_selection_toolbar()}
          clearLabel={messages.tasks_clear_selection()}
          clearTestId="tasks-clear-selection"
          countLabel={messages.tasks_selected_count({
            count: String(checkedTasks.length),
          })}
          onClear={clearChecked}
          testId="tasks-selection-bar"
        >
          <button
            className={cx(selectionBarButtonClasses, "px-md")}
            data-testid="tasks-ask-comma"
            onClick={() => {
              onAskComma(checkedTasks);
              clearChecked();
            }}
            type="button"
          >
            <Cursor1Icon aria-hidden className="size-5" />
            <span className="px-xxs whitespace-nowrap">
              {messages.tasks_ask_comma()}
            </span>
          </button>
          {/* Blocked is aria-disabled, not disabled: the button keeps hover and
              focus so its tooltip can say why nothing can be archived. */}
          <Tooltip
            content={archiveBlockReasons[0]}
            isDisabled={!archiveBlocked}
            placement="top"
            {...(archiveBlockReasons.length > 1
              ? { rows: archiveBlockReasons.map((label) => ({ label })) }
              : {})}
          >
            <Focusable>
              <button
                aria-disabled={archiveBlocked || undefined}
                className={cx(
                  selectionBarButtonClasses,
                  "px-md disabled:cursor-default disabled:opacity-50",
                  "aria-disabled:cursor-default aria-disabled:opacity-50 aria-disabled:hover:bg-button-secondary-bg aria-disabled:active:scale-100"
                )}
                data-testid="tasks-archive-selected"
                disabled={archivingChecked}
                onClick={() => {
                  if (!archiveBlocked) void archiveChecked();
                }}
                type="button"
              >
                <ArchiveIcon aria-hidden className="size-5" />
                <span className="px-xxs whitespace-nowrap">
                  {messages.tasks_archive_selected()}
                </span>
              </button>
            </Focusable>
          </Tooltip>
        </SelectionBar>
      ) : null}
    </section>
  );
}

function TaskWorkspaceCenteredState({
  children,
  className,
  role,
  slot,
}: {
  children: ReactNode;
  className?: string;
  role?: "alert";
  slot: string;
}) {
  return (
    <div
      className="flex size-full min-h-0 items-center justify-center p-xl"
      data-slot={slot}
      role={role}
    >
      <div
        className={cx("flex max-w-full flex-col items-center text-center", className)}
      >
        {children}
      </div>
    </div>
  );
}

function TaskWorkspaceLoadingState() {
  const messages = useCommaMessages();

  return (
    <PageLoading
      data-slot="task-workspace-loading-state"
      label={messages.tasks_loading()}
      indicator="spinner"
    />
  );
}

function TaskWorkspaceErrorState({
  onRetry,
}: {
  onRetry?: (() => Promise<void> | void) | undefined;
}) {
  const messages = useCommaMessages();

  return (
    <TaskWorkspaceCenteredState
      className="gap-xl"
      role="alert"
      slot="task-workspace-error-state"
    >
      <div className="flex flex-col items-center gap-md">
        <ExclamationTriangleIcon className="size-8 shrink-0 text-error-primary" />
        <h2 className="m-0 text-md font-medium leading-6 tracking-[-0.16px] text-primary">
          {messages.tasks_error_title()}
        </h2>
        <p className="m-0 max-w-[269px] text-balance text-sm font-regular leading-5 tracking-[-0.14px] text-tertiary">
          {onRetry ? messages.tasks_error_description() : messages.tasks_unavailable()}
        </p>
      </div>
      {onRetry ? (
        <Button
          className="h-auto px-lg py-xs"
          hierarchy="secondary-gray"
          onPress={onRetry}
          size="sm"
        >
          {messages.tasks_try_again()}
        </Button>
      ) : null}
    </TaskWorkspaceCenteredState>
  );
}

function TaskWorkspaceEmptyState({
  onChatWithComma,
  onCreateTask,
}: {
  onChatWithComma?: (() => void) | undefined;
  onCreateTask?: (() => void) | undefined;
}) {
  const messages = useCommaMessages();

  return (
    <TaskWorkspaceCenteredState className="gap-xl" slot="task-workspace-empty-state">
      <div className="flex flex-col items-center gap-md">
        <ListChecksIcon className="size-8 shrink-0 text-markdown-icon-primary" />
        <h2 className="m-0 text-md font-medium leading-6 tracking-[-0.16px] text-primary">
          {messages.tasks_empty()}
        </h2>
        <p className="m-0 max-w-[269px] text-sm font-regular leading-5 tracking-[-0.14px] text-tertiary">
          {messages.tasks_empty_description()}
        </p>
      </div>
      {onCreateTask || onChatWithComma ? (
        <div className="flex flex-wrap items-start justify-center gap-md">
          {onCreateTask ? (
            <Button className="h-auto px-md py-xs" onPress={onCreateTask} size="sm">
              {messages.tasks_create_new()}
            </Button>
          ) : null}
          {onChatWithComma ? (
            <Button
              className="h-auto px-lg py-xs"
              hierarchy="secondary-gray"
              onPress={onChatWithComma}
              size="sm"
            >
              {messages.tasks_chat_with_comma()}
            </Button>
          ) : null}
        </div>
      ) : null}
    </TaskWorkspaceCenteredState>
  );
}

function TaskWorkspaceFilterEmptyState() {
  const messages = useCommaMessages();

  return (
    <TaskWorkspaceCenteredState
      className="gap-md"
      slot="task-workspace-filter-empty-state"
    >
      <ListChecksIcon className="size-8 shrink-0 text-markdown-icon-primary" />
      <h2 className="m-0 text-md font-medium leading-6 tracking-[-0.16px] text-primary">
        {messages.tasks_empty()}
      </h2>
      <p className="m-0 max-w-[269px] text-sm font-regular leading-5 tracking-[-0.14px] text-tertiary">
        {messages.tasks_filter_no_matches()}
      </p>
    </TaskWorkspaceCenteredState>
  );
}

function groupTasksByStatus(
  tasks: readonly TaskWorkspaceTask[],
  visibleStatuses: ReadonlySet<TaskStatusBucket>
) {
  const grouped = new Map<TaskStatusBucket, TaskWorkspaceTask[]>(
    TASK_STATUS_COLUMNS.filter((column) => visibleStatuses.has(column.bucket)).map(
      (column) => [column.bucket, []]
    )
  );

  for (const task of tasks) {
    grouped.get(task.statusBucket)?.push(task);
  }

  return TASK_STATUS_COLUMNS.map((column) => ({
    column,
    tasks: grouped.get(column.bucket) ?? [],
  })).filter(({ column }) => visibleStatuses.has(column.bucket));
}

function countTasksByStatus(
  tasks: readonly Pick<TaskWorkspaceTask, "statusBucket">[]
): Record<TaskStatusBucket, number> {
  const counts: Record<TaskStatusBucket, number> = {
    in_progress: 0,
    needs_review: 0,
    done: 0,
    cancelled: 0,
    loops: 0,
    archived: 0,
  };
  for (const task of tasks) counts[task.statusBucket] += 1;
  return counts;
}

function countTasksByWorker(
  tasks: readonly TaskWorkspaceTask[]
): Record<TaskWorker, number> {
  const counts: Record<TaskWorker, number> = { codex: 0, claude: 0 };
  for (const task of tasks) {
    if (task.worker) counts[task.worker] += 1;
  }
  return counts;
}

type TaskWorkspaceRowProps = {
  renderTaskBadges: TaskWorkspaceProps["renderTaskBadges"];
  checked: boolean;
  locale: CommaLocale;
  onPress: (task: TaskWorkspaceTask, event: MouseEvent | KeyboardEvent) => void;
  selected: boolean;
  task: TaskWorkspaceTask;
};

const TaskWorkspaceBoardRow = memo(function TaskWorkspaceBoardRow({
  checked,
  onPress,
  renderTaskBadges,
  selected,
  task,
}: TaskWorkspaceRowProps) {
  return (
    <TaskCardReorderItem id={task.id}>
      <TaskArchiveMenu
        action={task.archiveAction}
        openExternalAction={task.openExternalAction}
        overlay="task-card"
      >
        <button
          aria-label={task.title}
          className="group/task-card w-full border-0 bg-transparent p-0 text-left"
          data-task-navigation-id={task.id}
          data-checked={checked ? "true" : undefined}
          onClick={(event) => onPress(task, event)}
          type="button"
        >
          <TaskSummaryCard
            badges={renderTaskBadges?.(task)}
            interactive
            checked={checked}
            selected={selected}
            task={task}
          />
        </button>
      </TaskArchiveMenu>
    </TaskCardReorderItem>
  );
});

const TaskWorkspaceListRow = memo(function TaskWorkspaceListRow({
  renderTaskBadges,
  checked,
  locale,
  onPress,
  onToggleChecked,
  selected,
  task,
}: TaskWorkspaceRowProps & {
  /** Present when the list can be multi-selected: the row grows a checkbox. */
  onToggleChecked?: ((task: TaskWorkspaceTask, checked: boolean) => void) | undefined;
}) {
  const messages = useCommaMessages();
  // With a checkbox inside, the row is a div playing button: a button may
  // not hold another control.
  const rowAs = onToggleChecked ? "div" : "button";
  return (
    <TaskArchiveMenu
      action={task.archiveAction}
      openExternalAction={task.openExternalAction}
      overlay="sidebar-item"
    >
      <TaskListItem
        aria-label={task.title}
        as={rowAs}
        badges={renderTaskBadges?.(task)}
        style={{
          contentVisibility: "auto",
          containIntrinsicBlockSize: "auto 1.25rem",
        }}
        checked={checked}
        data-task-navigation-id={task.id}
        icon={taskStatusIcon(task.statusBucket, {
          loopStop: task.loopStop,
          loopStanding: task.loopStanding,
        })}
        iconKey={
          task.loopStop
            ? task.loopStop.failed
              ? "loop-failed"
              : "loop-paused"
            : task.loopStanding
              ? `loop-standing-${task.loopStanding.kind}`
              : task.statusBucket
        }
        layout="content"
        titleIdentity={task.id}
        {...(onToggleChecked
          ? {
              leading: (
                <span
                  className={cx(
                    "flex shrink-0 items-center justify-center",
                    checked
                      ? "opacity-100"
                      : "opacity-0 group-hover/task-row:opacity-100 focus-within:opacity-100"
                  )}
                  onClick={(event) => event.stopPropagation()}
                  onKeyDown={(event) => event.stopPropagation()}
                  role="presentation"
                >
                  <Checkbox
                    aria-label={messages.tasks_select_task({ title: task.title })}
                    checked={checked}
                    onChange={(event) => onToggleChecked(task, event.target.checked)}
                    size="sm"
                  />
                </span>
              ),
              role: "button",
              tabIndex: 0,
              onKeyDown: (event: KeyboardEvent<HTMLDivElement>) => {
                if (event.target !== event.currentTarget) return;
                if (event.key === "Enter" || event.key === " ") {
                  event.preventDefault();
                  onPress(task, event);
                }
              },
            }
          : {})}
        className={onToggleChecked ? "group/task-row" : undefined}
        onClick={(event: MouseEvent) => onPress(task, event)}
        selected={selected}
        tail={
          task.updatedAt ? (
            <span className="shrink-0 whitespace-nowrap font-normal text-quaternary">
              {taskUpdatedAtLabel(task.updatedAt, locale)}
            </span>
          ) : null
        }
        title={task.title}
      />
    </TaskArchiveMenu>
  );
});

const TaskWorkspaceInboxRow = memo(function TaskWorkspaceInboxRow({
  renderBadges,
  checked,
  locale,
  onKeyDown,
  onPress,
  selected,
  task,
}: Omit<TaskWorkspaceRowProps, "renderTaskBadges"> & {
  /** A stable callback, called here, so the memoized row keeps its props from render to render. */
  renderBadges?: TaskWorkspaceProps["renderInboxRowBadges"];
  onKeyDown?: ((task: TaskWorkspaceTask, event: KeyboardEvent) => void) | undefined;
}) {
  const followed = useTaskProgress(task.id);
  const subtitle = followed ?? task.latestAgentText ?? task.lastMessage?.content;
  const isActiveBucket =
    task.statusBucket === "in_progress" || task.statusBucket === "loops";
  const standing = isActiveBucket && !task.loopStop ? task.loopStanding : undefined;
  const compactTime = task.updatedAt
    ? formatCompactTaskRelativeTime(task.updatedAt, locale)
    : null;

  return (
    <TaskArchiveMenu
      action={task.archiveAction}
      openExternalAction={task.openExternalAction}
      overlay="sidebar-item"
    >
      <TaskListItem
        aria-current={selected ? "true" : undefined}
        aria-label={task.title}
        as="button"
        badges={renderBadges?.(task)}
        checked={checked}
        className="hover:bg-sidebar-bg-item"
        data-task-navigation-id={task.id}
        data-testid="tasks-inbox-row"
        icon={taskStatusIcon(standing && followed ? "in_progress" : task.statusBucket, {
          loopStop: task.loopStop,
          loopStanding: standing && !followed ? standing : undefined,
        })}
        iconKey={
          task.loopStop
            ? task.loopStop.failed
              ? "loop-failed"
              : "loop-paused"
            : standing && !followed
              ? `loop-standing-${standing.kind}`
              : task.statusBucket
        }
        layout="sidebar"
        onClick={(event: MouseEvent) => onPress(task, event)}
        onKeyDown={(event: KeyboardEvent) => onKeyDown?.(task, event)}
        selected={selected}
        subtitle={subtitle}
        tail={
          compactTime ? (
            <span className="shrink-0 whitespace-nowrap font-normal text-quaternary">
              {compactTime}
            </span>
          ) : null
        }
        title={task.title}
        titleIdentity={task.id}
      />
    </TaskArchiveMenu>
  );
});

function formatCompactTaskRelativeTime(
  timestamp: number,
  locale: CommaLocale,
  now = uiClock.now()
): string {
  const seconds = Math.max(
    0,
    Math.round((now - normalizeTaskTimestamp(timestamp)) / 1000)
  );
  if (seconds < 60) return i18nCatalog.inbox_time_now(undefined, { locale });
  const minutes = Math.round(seconds / 60);
  if (minutes < 60) {
    return i18nCatalog.inbox_time_minutes(
      { formattedCount: formatNumber(minutes, locale) },
      { locale }
    );
  }
  const hours = Math.round(minutes / 60);
  if (hours < 24) {
    return i18nCatalog.inbox_time_hours(
      { formattedCount: formatNumber(hours, locale) },
      { locale }
    );
  }
  return i18nCatalog.inbox_time_days(
    { formattedCount: formatNumber(Math.round(hours / 24), locale) },
    { locale }
  );
}

function normalizeTaskTimestamp(timestamp: number): number {
  if (!Number.isFinite(timestamp) || timestamp <= 0) return 0;
  return timestamp < 1_000_000_000_000 ? timestamp * 1000 : timestamp;
}

function groupTasksByDate(
  tasks: readonly TaskWorkspaceTask[],
  locale: CommaLocale,
  todayStartMs: number,
  todayLabel: string,
  yesterdayLabel: string
): Array<{ key: string; label: string; tasks: TaskWorkspaceTask[] }> {
  const yesterdayStart = new Date(todayStartMs);
  yesterdayStart.setDate(yesterdayStart.getDate() - 1);
  const yesterdayStartMs = yesterdayStart.getTime();
  const groups = new Map<
    string,
    { key: string; label: string; tasks: TaskWorkspaceTask[] }
  >();

  for (const task of tasks) {
    const timestamp = normalizeTaskTimestamp(task.updatedAt);
    const key =
      timestamp >= todayStartMs
        ? "today"
        : timestamp >= yesterdayStartMs
          ? "yesterday"
          : timestamp > 0
            ? new Date(timestamp).toISOString().slice(0, 10)
            : "earlier";
    const existing = groups.get(key);
    if (existing) {
      existing.tasks.push(task);
    } else {
      const label =
        key === "today"
          ? todayLabel
          : key === "yesterday"
            ? yesterdayLabel
            : timestamp > 0
              ? formatDate(timestamp, locale, { day: "numeric", month: "short" })
              : yesterdayLabel;
      groups.set(key, { key, label, tasks: [task] });
    }
  }

  return [...groups.values()];
}

function TaskDetailPanel({
  className,
  codeClipboard,
  isDark,
  onClose,
  onCopyLink,
  onError,
  onExpand,
  onSendMessage,
  task,
  userEmail,
}: {
  className?: string | undefined;
  codeClipboard?: MarkdownStreamClipboard | undefined;
  isDark: boolean;
  onClose: () => void;
  onCopyLink?: (() => Promise<void> | void) | undefined;
  onError: (message: string | undefined) => void;
  onExpand?: (() => void) | undefined;
  onSendMessage?: ((text: string) => Promise<void> | void) | undefined;
  task: TaskWorkspaceTask;
  userEmail: string;
}) {
  const messages = useCommaMessages();
  const [reply, setReply] = useState("");
  const [sending, setSending] = useState(false);

  const sendReply = async (text: string) => {
    const message = text.trim();
    if (!message || sending || !onSendMessage) return;
    setSending(true);
    onError(undefined);
    try {
      await onSendMessage(message);
      setReply("");
    } catch (error) {
      onError(errorMessage(error));
    } finally {
      setSending(false);
    }
  };

  return (
    <TaskChatPanel
      aiInputProps={{
        "aria-label": messages.task_continue(),
        disabled: !onSendMessage,
        onSubmit: (text) => void sendReply(text),
        onValueChange: setReply,
        placeholder: messages.task_prompt_placeholder(),
        sendLabel: messages.task_send_message(),
        showAccessButton: false,
        showAttachButton: true,
        showVoiceButton: true,
        submitDisabled: sending,
        value: reply,
      }}
      className={cx("w-[62.17%] shrink-0", className)}
      onClose={onClose}
      {...(onCopyLink ? { onCopyLink: () => void onCopyLink() } : {})}
      {...(onExpand ? { onExpand } : {})}
      title={task.title}
    >
      {task.messages.length > 0 ? (
        task.messages.map((message) => (
          <ChatPanelMessageItem
            key={message.id}
            message={{
              author: message.role === "user" ? userEmail : message.roleLabel,
              content:
                message.role === "user" ? (
                  message.content
                ) : (
                  <MarkdownStream
                    animation="none"
                    {...(codeClipboard ? { clipboard: codeClipboard } : {})}
                    content={message.content}
                    final
                    isDark={isDark}
                    streamId={message.id}
                  />
                ),
              id: message.id,
              kind: message.role === "user" ? "user" : "assistant",
            }}
            variant="task"
          />
        ))
      ) : (
        <p className="m-0 text-sm text-tertiary">{messages.task_no_messages()}</p>
      )}
    </TaskChatPanel>
  );
}

function errorMessage(error: unknown) {
  return error instanceof Error ? error.message : String(error);
}

const TASK_STATUS_GROUP_ACCENTS = {
  in_progress: "neutral",
  needs_review: "warning",
  done: "success",
  cancelled: "error",
  loops: "neutral",
  archived: "neutral",
} satisfies Record<TaskStatusBucket, NonNullable<TaskListGroupProps["accent"]>>;

function taskStatusGroupAccent(bucket: TaskStatusBucket) {
  return TASK_STATUS_GROUP_ACCENTS[bucket];
}
