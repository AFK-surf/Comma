import { messages } from "@comma/i18n";
import { useCommaLocale } from "@comma/i18n/react";
import {
  type CSSProperties,
  useCallback,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  type ReactNode,
} from "react";
import { uiClock } from "../../clock";
import { isReducedMotionEnabled, motionDuration, motionEasing } from "../../tokens";
import { ChevronDownSmallIcon, ClockIcon, PlusSmallIcon } from "../icons";
import {
  TaskCardReorderItem,
  TaskCardReorderList,
  applyManualOrder,
} from "../task-board";
import type { TaskSummaryViewModel } from "../task-workspace/TaskSummaryCard";
import type { TaskStatusBucket } from "../task-workspace/taskStatus";
import { ScrollArea } from "../scroll-area";
import { HomeTaskCard, type HomeTaskOpenOptions } from "./HomeTaskCard";
import {
  homeTasksAddButton,
  homeTasksAddIcon,
  homeTasksEmpty,
  homeTasksGroup,
  homeTasksGroupChevron,
  homeTasksGroupCount,
  homeTasksGroupHeader,
  homeTasksGroupReviewAction,
  homeTasksGroupRow,
  homeTasksHeader,
  homeTasksItem,
  homeTasksList,
  homeTasksPanel,
  homeTasksRoot,
  homeTasksHeaderActions,
  homeTasksShowAll,
  homeTasksSnoozedRestore,
  homeTasksTitle,
} from "./styles";

/* Matches the shared list surfaces (e.g. the Inbox): a shallow fade where
   content scrolls in from the top, a deeper one at the foot. */
const EDGE_MASK = { endSize: 24, startSize: 16 };

/** Cascade cap for cards arriving together; later ones share the last beat. */
export const HOME_TASKS_MAX_NEW_STAGGER = 8;

/** How many finished Tasks the board keeps in view; the rest live on the Tasks page. */
export const HOME_TASKS_RECENT_DONE = 8;

/**
 * The board's groups, top to bottom: what waits for the reader first, then
 * what runs, what runs on a schedule, and what finished lately.
 */
export type HomeTasksGroupId = "needs_review" | "in_progress" | "loops" | "done";

export const HOME_TASKS_GROUP_ORDER: readonly HomeTasksGroupId[] = [
  "needs_review",
  "in_progress",
  "loops",
  "done",
];

function groupOf(bucket: TaskStatusBucket): HomeTasksGroupId | undefined {
  switch (bucket) {
    case "needs_review":
    case "in_progress":
    case "loops":
      return bucket;
    case "done":
    case "cancelled":
      return "done";
    case "archived":
      return undefined;
  }
}

/** Which task ids each group shows, in order. */
type GroupLayout = Record<HomeTasksGroupId, readonly string[]>;

export interface HomeTasksProps<T extends TaskSummaryViewModel = TaskSummaryViewModel> {
  /** False while the host surface is hidden/paused (e.g. Home behind another route). */
  active?: boolean;
  onAddTask?: (() => void) | undefined;
  onOpenTask: (task: T, options: HomeTaskOpenOptions) => void;
  /** Opens the focused Review Queue for needs_review Tasks. */
  onReviewNeedsReview?: (() => void) | undefined;
  /** Opens every Task, past the ones the board keeps in view (the Tasks page). */
  onShowAll?: (() => void) | undefined;
  /** Restores a snoozed Task back into needs_review. */
  onUnsnoozeTask?: ((task: T) => void) | undefined;
  /** False while the task source is still loading; suppresses entry animations. */
  ready?: boolean;
  /** Needs-review Task IDs currently snoozed; moved into a quiet collapsed footer section. */
  snoozedTaskIds?: ReadonlySet<string> | undefined;
  /** Persisted per-bucket card order to layer over the projection. */
  taskOrder?: Partial<Record<TaskStatusBucket, readonly string[]>> | undefined;
  onTaskOrderChange?: ((bucket: TaskStatusBucket, ids: string[]) => void) | undefined;
  /** Badges for one card beyond the worker badge; the Tasks board supplies the same. */
  renderTaskBadges?: ((task: T) => ReactNode) | undefined;
  tasks: readonly T[];
}

/**
 * Home's Task board: every group of the reader's Tasks at once — waiting for
 * them, running, automated, recently finished — so a Task that changes status
 * moves to its new group instead of leaving the view.
 *
 * While the pointer is over the board its cards hold their places: a status
 * change or a new Task updates what the cards say but moves none of them, so
 * the card under the pointer is the card the reader meant. The board catches
 * up, gliding, once the pointer leaves — or immediately when the window blurs,
 * hides, or the host surface pauses.
 */
export function HomeTasks<T extends TaskSummaryViewModel>({
  active = true,
  onAddTask,
  onOpenTask,
  onReviewNeedsReview,
  onShowAll,
  onUnsnoozeTask,
  ready = true,
  snoozedTaskIds,
  taskOrder,
  onTaskOrderChange,
  tasks,
  renderTaskBadges,
}: HomeTasksProps<T>) {
  const locale = useCommaLocale();
  /**
   * Card order the user set by dragging, per status. Session-local unless the
   * caller keeps it: it layers over the projection's order, and tasks that
   * arrive later lead their group until the next drop folds them in.
   */
  const [internalOrder, setInternalOrder] = useState<
    Partial<Record<TaskStatusBucket, readonly string[]>>
  >({});
  const manualOrder = taskOrder ?? internalOrder;
  const byId = useMemo(() => new Map(tasks.map((task) => [task.id, task])), [tasks]);

  const snoozedTasks = useMemo(() => {
    if (!snoozedTaskIds || snoozedTaskIds.size === 0) return [];
    return tasks.filter(
      (task) => task.statusBucket === "needs_review" && snoozedTaskIds.has(task.id)
    );
  }, [snoozedTaskIds, tasks]);
  const [snoozedOpen, setSnoozedOpen] = useState(false);

  const liveLayout = useMemo<GroupLayout>(() => {
    const groups: Record<HomeTasksGroupId, T[]> = {
      needs_review: [],
      in_progress: [],
      loops: [],
      done: [],
    };
    for (const task of tasks) {
      if (task.statusBucket === "needs_review" && snoozedTaskIds?.has(task.id))
        continue;
      const group = groupOf(task.statusBucket);
      if (group) groups[group].push(task);
    }
    const ordered = (group: Exclude<HomeTasksGroupId, "done">) =>
      applyManualOrder(groups[group], manualOrder[group]).map((task) => task.id);
    return {
      needs_review: ordered("needs_review"),
      in_progress: ordered("in_progress"),
      loops: ordered("loops"),
      done: groups.done
        .toSorted((a, b) => b.updatedAt - a.updatedAt)
        .slice(0, HOME_TASKS_RECENT_DONE)
        .map((task) => task.id),
    };
  }, [manualOrder, snoozedTaskIds, tasks]);

  // The layout held while the pointer is over the board. A board still
  // loading, paused, or with no card holds nothing: there is no card to point
  // at, and a held empty layout would keep the board empty after Tasks arrive.
  const [heldLayout, setHeldLayout] = useState<GroupLayout | null>(null);
  const liveLayoutRef = useRef(liveLayout);
  liveLayoutRef.current = liveLayout;
  const readyRef = useRef(ready);
  readyRef.current = ready;
  const activeRef = useRef(active);
  activeRef.current = active;
  const hold = useCallback(() => {
    if (!activeRef.current || !readyRef.current || !hasCards(liveLayoutRef.current))
      return;
    if (typeof document !== "undefined" && document.hidden) return;
    setHeldLayout((current) => current ?? liveLayoutRef.current);
  }, []);
  const release = useCallback(() => setHeldLayout(null), []);
  // Switching apps or tabs fires blur / visibilitychange without pointerleave:
  // drop the hold so background status changes update the board right away.
  useEffect(() => {
    if (!heldLayout) return undefined;
    const handleVisibilityChange = () => {
      if (document.hidden) release();
    };
    window.addEventListener("blur", release);
    document.addEventListener("visibilitychange", handleVisibilityChange);
    return () => {
      window.removeEventListener("blur", release);
      document.removeEventListener("visibilitychange", handleVisibilityChange);
    };
  }, [heldLayout, release]);

  const layout = useMemo<GroupLayout>(() => {
    if (!heldLayout) return liveLayout;
    // Held: the same cards in the same places; one gone from the list goes.
    const keep = (ids: readonly string[]) => ids.filter((id) => byId.has(id));
    return {
      needs_review: keep(heldLayout.needs_review),
      in_progress: keep(heldLayout.in_progress),
      loops: keep(heldLayout.loops),
      done: keep(heldLayout.done),
    };
  }, [byId, heldLayout, liveLayout]);

  const [collapsed, setCollapsed] = useState<ReadonlySet<HomeTasksGroupId>>(
    () => new Set()
  );
  const toggleGroup = useCallback((group: HomeTasksGroupId) => {
    setCollapsed((current) => {
      const next = new Set(current);
      if (!next.delete(group)) next.add(group);
      return next;
    });
  }, []);

  const itemRefs = useRef(new Map<string, HTMLLIElement>());
  const observedItemsRef = useRef(new Set<HTMLLIElement>());
  const visibilityObserverRef = useRef<IntersectionObserver | null>(null);
  const prevTopsRef = useRef(new Map<string, number>());
  const flipAnimationsRef = useRef(new Map<string, Animation>());
  const listRootRef = useRef<HTMLDivElement>(null);
  /** True for the render right after a drag drop: its settle owns the motion. */
  const reorderSettlingRef = useRef(false);

  const newIds = useNewTaskIds(tasks, ready, active, listRootRef);
  const newIdsRef = useRef(newIds);
  newIdsRef.current = newIds;

  const cancelFlipAnimation = useCallback((id: string) => {
    const running = flipAnimationsRef.current.get(id);
    if (!running) return;
    flipAnimationsRef.current.delete(id);
    running.cancel?.();
  }, []);

  const cancelAllFlipAnimations = useCallback(() => {
    flipAnimationsRef.current.forEach((animation) => animation.cancel?.());
    flipAnimationsRef.current.clear();
  }, []);

  // One observer owns the list's continuous effects. Clipped cards retain
  // their layout and focus targets without advancing their status animation.
  useLayoutEffect(() => {
    if (typeof IntersectionObserver === "undefined") return;
    const observer = new IntersectionObserver((entries) => {
      for (const entry of entries) {
        // Threshold zero includes edge contact. The ratio can then grow
        // without another callback, so use the observer's intersection state.
        (entry.target as HTMLElement).dataset.motionVisible = String(
          entry.isIntersecting
        );
      }
    });
    visibilityObserverRef.current = observer;
    for (const element of observedItemsRef.current) {
      element.dataset.motionVisible = "false";
      observer.observe(element);
    }
    return () => {
      observer.disconnect();
      visibilityObserverRef.current = null;
    };
  }, []);

  // Layout top relative to listRootRef, unaffected by active WAAPI/CSS
  // transforms so mid-flight FLIP or resize refreshes never feed transforms
  // back into the next offset comparison.
  const readTops = useCallback(() => {
    const tops = new Map<string, number>();
    const root = listRootRef.current;
    itemRefs.current.forEach((element, id) => {
      if (element.isConnected) tops.set(id, offsetTopWithin(element, root));
    });
    return tops;
  }, []);

  // FLIP pass: when cards shift because a sibling arrived, left or changed
  // group, glide them from their previous offset instead of letting the layout
  // jump. Reading offsets forces a layout, so it runs only when the cards'
  // places change, never on a parent render that moves none.
  useLayoutEffect(() => {
    const root = listRootRef.current;
    if (!active || isLayoutSkipped(root)) {
      cancelAllFlipAnimations();
      prevTopsRef.current = new Map();
      return;
    }
    const tops = readTops();
    const previous = prevTopsRef.current;
    prevTopsRef.current = tops;
    // A drag drop settles through the reorder list's own FLIP pass; gliding
    // the rows too would move every card twice.
    if (reorderSettlingRef.current) {
      reorderSettlingRef.current = false;
      cancelAllFlipAnimations();
      return;
    }
    if (isSurfaceHidden(root) || isReducedMotionEnabled()) {
      cancelAllFlipAnimations();
      return;
    }
    tops.forEach((after, id) => {
      if (newIdsRef.current.has(id)) return;
      const before = previous.get(id);
      if (before === undefined || Math.abs(before - after) < 1) return;
      cancelFlipAnimation(id);
      const element = itemRefs.current.get(id);
      if (!element || typeof element.animate !== "function") return;
      const animation = element.animate(
        [
          { transform: `translateY(${before - after}px)` },
          { transform: "translateY(0)" },
        ],
        {
          duration: motionDuration.spatialMove,
          easing: motionEasing.surfaceSmoothOut,
        }
      );
      if (!animation) return;
      flipAnimationsRef.current.set(id, animation);
      const clear = () => {
        if (flipAnimationsRef.current.get(id) === animation) {
          flipAnimationsRef.current.delete(id);
        }
      };
      if (typeof animation.addEventListener === "function") {
        animation.addEventListener("finish", clear, { once: true });
        animation.addEventListener("cancel", clear, { once: true });
      }
    });
  }, [
    active,
    cancelAllFlipAnimations,
    cancelFlipAnimation,
    collapsed,
    layout,
    locale,
    readTops,
    renderTaskBadges,
  ]);

  // Cancel in-flight FLIP animations when backgrounded, and drop any animation
  // that stayed pending (`startTime === null`) while an occluded desktop window
  // wasn't compositing, so returning to the foreground never shows stale jumps.
  useEffect(() => {
    const handleVisibilityChange = () => {
      cancelAllFlipAnimations();
      if (
        !document.hidden &&
        activeRef.current &&
        !isLayoutSkipped(listRootRef.current)
      ) {
        prevTopsRef.current = readTops();
      }
    };
    const handleFocus = () => {
      flipAnimationsRef.current.forEach((animation, id) => {
        if (animation.startTime === null) {
          flipAnimationsRef.current.delete(id);
          animation.cancel?.();
        }
      });
    };
    document.addEventListener("visibilitychange", handleVisibilityChange);
    window.addEventListener("focus", handleFocus);
    return () => {
      document.removeEventListener("visibilitychange", handleVisibilityChange);
      window.removeEventListener("focus", handleFocus);
      cancelAllFlipAnimations();
    };
  }, [cancelAllFlipAnimations, readTops]);

  // A window resize, or a narrower rail rewrapping card text, shifts cards
  // without a render: the recorded offsets follow, without animating, or the
  // next change would glide cards from where they stood before the resize.
  const refreshCardOffsets = useCallback(() => {
    if (!activeRef.current || isLayoutSkipped(listRootRef.current)) {
      prevTopsRef.current = new Map();
      return;
    }
    prevTopsRef.current = readTops();
  }, [readTops]);

  const handleViewportResize = useCallback(() => {
    cancelAllFlipAnimations();
    refreshCardOffsets();
  }, [cancelAllFlipAnimations, refreshCardOffsets]);

  const registerItem = useCallback(
    (id: string, element: HTMLLIElement) => {
      itemRefs.current.set(id, element);
      observedItemsRef.current.add(element);
      if (visibilityObserverRef.current) {
        element.dataset.motionVisible = "false";
        visibilityObserverRef.current.observe(element);
      }
      return () => {
        if (itemRefs.current.get(id) === element) {
          itemRefs.current.delete(id);
          cancelFlipAnimation(id);
        }
        observedItemsRef.current.delete(element);
        visibilityObserverRef.current?.unobserve(element);
      };
    },
    [cancelFlipAnimation]
  );

  const handleReorder = useCallback(
    (group: Exclude<HomeTasksGroupId, "done">, ids: string[]) => {
      reorderSettlingRef.current = true;
      // A drop is the reader's own move: the held layout takes it at once.
      setHeldLayout((held) => (held ? { ...held, [group]: ids } : held));
      if (onTaskOrderChange) {
        onTaskOrderChange(group, ids);
        return;
      }
      setInternalOrder((currentOrder) => ({ ...currentOrder, [group]: ids }));
    },
    [onTaskOrderChange]
  );

  const shownGroups = HOME_TASKS_GROUP_ORDER.filter(
    (group) => layout[group].length > 0
  );
  const showEmpty = ready && shownGroups.length === 0 && snoozedTasks.length === 0;
  // A hold ends when the board pauses, stops loading, or loses its last held
  // card: the empty or paused surface can no longer deliver pointerleave.
  const holdLost =
    heldLayout !== null && (!active || !ready || shownGroups.length === 0);
  useLayoutEffect(() => {
    if (holdLost) setHeldLayout(null);
  }, [holdLost]);
  let newIndex = 0;

  return (
    <section
      aria-label={messages.tasks_region(undefined, { locale })}
      className={homeTasksRoot}
      data-testid="home-tasks-section"
    >
      <header className={homeTasksHeader}>
        <h2 className={homeTasksTitle} tabIndex={-1}>
          {messages.tasks_title(undefined, { locale })}
        </h2>
        <div className={homeTasksHeaderActions}>
          {onShowAll && tasks.length > 0 ? (
            <button className={homeTasksShowAll} onClick={onShowAll} type="button">
              {messages.tasks_all(undefined, { locale })}
            </button>
          ) : null}
          {onAddTask ? (
            <button
              aria-label={messages.tasks_create_new(undefined, { locale })}
              className={homeTasksAddButton}
              onClick={onAddTask}
              type="button"
            >
              <span aria-hidden className={homeTasksAddIcon}>
                <PlusSmallIcon />
              </span>
            </button>
          ) : null}
        </div>
      </header>
      {showEmpty ? (
        <p className={homeTasksEmpty}>{messages.tasks_empty(undefined, { locale })}</p>
      ) : (
        <ScrollArea
          className={homeTasksPanel}
          edgeEffect="mask"
          edgeMask={EDGE_MASK}
          onContentResize={refreshCardOffsets}
          onViewportResize={handleViewportResize}
          orientation="vertical"
        >
          <div
            className="relative flex flex-col"
            data-held={heldLayout ? "true" : undefined}
            data-testid="home-tasks-board"
            onPointerEnter={(event) => {
              if (event.pointerType === "mouse") hold();
            }}
            onPointerCancel={release}
            onPointerLeave={release}
            ref={listRootRef}
          >
            {shownGroups.map((group) => {
              const ids = layout[group];
              const open = !collapsed.has(group);
              const label = groupLabel(group, locale);
              const listId = `home-tasks-group-${group}`;
              const cards = ids.flatMap((id) => {
                const task = byId.get(id);
                if (!task) return [];
                const isNew = newIds.has(id);
                const style = isNew
                  ? ({
                      "--comma-home-tasks-new-index": Math.min(
                        newIndex++,
                        HOME_TASKS_MAX_NEW_STAGGER
                      ),
                    } as CSSProperties)
                  : undefined;
                const card = (
                  <HomeTaskCard
                    badges={renderTaskBadges?.(task)}
                    onOpen={onOpenTask}
                    task={task}
                  />
                );
                return [
                  <HomeTasksItem
                    data-state={isNew ? "new" : "settled"}
                    id={id}
                    key={id}
                    register={registerItem}
                    style={style}
                  >
                    {group === "done" ? (
                      card
                    ) : (
                      <TaskCardReorderItem id={id}>{card}</TaskCardReorderItem>
                    )}
                  </HomeTasksItem>,
                ];
              });
              const list = (
                <ul
                  className={homeTasksList}
                  data-testid="home-tasks-card-stack"
                  id={listId}
                >
                  {cards}
                </ul>
              );
              return (
                <section
                  aria-label={label}
                  className={homeTasksGroup}
                  data-group={group}
                  data-testid="home-tasks-group"
                  key={group}
                >
                  <h3 className={`m-0 ${homeTasksGroupRow}`}>
                    <button
                      aria-controls={listId}
                      aria-expanded={open}
                      className={homeTasksGroupHeader}
                      onClick={() => toggleGroup(group)}
                      type="button"
                    >
                      <span className="min-w-0 truncate">{label}</span>
                      <span className={homeTasksGroupCount}>{ids.length}</span>
                      <span
                        aria-hidden
                        className={homeTasksGroupChevron}
                        data-open={open ? "true" : "false"}
                      >
                        <ChevronDownSmallIcon />
                      </span>
                    </button>
                    {group === "needs_review" && onReviewNeedsReview ? (
                      <button
                        className={homeTasksGroupReviewAction}
                        data-testid="home-tasks-review-all"
                        onClick={onReviewNeedsReview}
                        type="button"
                      >
                        {messages.home_review_queue_open(undefined, { locale })}
                      </button>
                    ) : null}
                  </h3>
                  {open ? (
                    group === "done" ? (
                      list
                    ) : (
                      <TaskCardReorderList
                        className="contents"
                        ids={[...ids]}
                        onReorder={(next) => handleReorder(group, next)}
                      >
                        {list}
                      </TaskCardReorderList>
                    )
                  ) : null}
                </section>
              );
            })}
            {snoozedTasks.length > 0 ? (
              <section
                aria-label={messages.home_tasks_snoozed(undefined, { locale })}
                className={homeTasksGroup}
                data-group="snoozed"
                data-testid="home-tasks-snoozed-group"
              >
                <h3 className="m-0">
                  <button
                    aria-expanded={snoozedOpen}
                    className={homeTasksGroupHeader}
                    onClick={() => setSnoozedOpen((value) => !value)}
                    type="button"
                  >
                    <ClockIcon
                      aria-hidden
                      className="size-3.5 shrink-0 text-quaternary"
                    />
                    <span className="min-w-0 truncate">
                      {messages.home_tasks_snoozed(undefined, { locale })}
                    </span>
                    <span className={homeTasksGroupCount}>{snoozedTasks.length}</span>
                    <span
                      aria-hidden
                      className={homeTasksGroupChevron}
                      data-open={snoozedOpen ? "true" : "false"}
                    >
                      <ChevronDownSmallIcon />
                    </span>
                  </button>
                </h3>
                {snoozedOpen ? (
                  <ul className={homeTasksList}>
                    {snoozedTasks.map((task) => (
                      <li
                        className="flex items-center gap-sm rounded-lg border-[0.5px] border-primary bg-popup-secondary px-md py-sm text-xs text-secondary"
                        key={task.id}
                      >
                        <button
                          className="min-w-0 flex-1 cursor-pointer truncate border-0 bg-transparent p-0 text-left text-xs text-primary"
                          onClick={(event) =>
                            onOpenTask(task, {
                              newPage: event.metaKey || event.ctrlKey,
                            })
                          }
                          type="button"
                        >
                          {task.title}
                        </button>
                        {onUnsnoozeTask ? (
                          <button
                            className={homeTasksSnoozedRestore}
                            onClick={() => onUnsnoozeTask(task)}
                            type="button"
                          >
                            {messages.home_review_restore(undefined, { locale })}
                          </button>
                        ) : null}
                      </li>
                    ))}
                  </ul>
                ) : null}
              </section>
            ) : null}
          </div>
        </ScrollArea>
      )}
    </section>
  );
}

function hasCards(layout: GroupLayout) {
  return HOME_TASKS_GROUP_ORDER.some((group) => layout[group].length > 0);
}

/**
 * Layout top of `element` relative to `root`, ignoring CSS/WAAPI transforms.
 * Falls back to `element.offsetTop` in environments without layout boxes
 * (such as jsdom where `offsetParent` is null).
 */
function offsetTopWithin(element: HTMLElement, root: HTMLElement | null): number {
  if (!root) return element.offsetTop;
  let top = 0;
  let current: HTMLElement | null = element;
  while (current && current !== root) {
    top += current.offsetTop;
    current = current.offsetParent as HTMLElement | null;
  }
  return current === root ? top : element.offsetTop;
}

/** True when the host surface skips layout boxes (e.g. content-visibility: hidden). */
function isLayoutSkipped(root: HTMLElement | null): boolean {
  if (!root || !root.isConnected) return true;
  if (root.closest('[data-comma-surface-paused="true"]')) return true;
  if (typeof root.checkVisibility === "function" && !root.checkVisibility())
    return true;
  return false;
}

/** True while the document or host surface is hidden from view. */
function isSurfaceHidden(root: HTMLElement | null): boolean {
  if (typeof document !== "undefined" && document.hidden) return true;
  return isLayoutSkipped(root);
}

function groupLabel(
  group: HomeTasksGroupId,
  locale: ReturnType<typeof useCommaLocale>
) {
  switch (group) {
    case "needs_review":
      return messages.tasks_needs_review(undefined, { locale });
    case "in_progress":
      return messages.tasks_in_progress(undefined, { locale });
    case "loops":
      return messages.tasks_status_loops(undefined, { locale });
    case "done":
      return messages.home_tasks_recently_done(undefined, { locale });
  }
}

/**
 * Ids of Tasks that arrived live: never in a list the board showed before.
 * The first list after loading is the page's default state, not an arrival.
 * Each stays new until its entrance has played; arrivals while hidden or
 * paused settle immediately without starting an entrance transition.
 */
function useNewTaskIds(
  tasks: readonly TaskSummaryViewModel[],
  ready: boolean,
  active: boolean,
  listRootRef: { current: HTMLDivElement | null }
) {
  const seenRef = useRef<Set<string> | null>(
    ready ? new Set(tasks.map((task) => task.id)) : null
  );
  const [newIds, setNewIds] = useState<ReadonlySet<string>>(() => new Set());
  useLayoutEffect(() => {
    if (!ready) {
      // The source went away (e.g. a workspace switch): what loads next is a
      // fresh default state, not a burst of arrivals.
      seenRef.current = null;
      setNewIds((current) => (current.size === 0 ? current : new Set()));
      return;
    }
    const seen = seenRef.current;
    if (seen === null) {
      seenRef.current = new Set(tasks.map((task) => task.id));
      return;
    }
    const arrived = tasks.filter((task) => !seen.has(task.id)).map((task) => task.id);
    for (const id of arrived) seen.add(id);
    if (!active) {
      setNewIds((current) => (current.size === 0 ? current : new Set()));
      return;
    }
    if (arrived.length === 0) return;
    if (isSurfaceHidden(listRootRef.current) || isReducedMotionEnabled()) {
      setNewIds((current) => (current.size === 0 ? current : new Set()));
      return;
    }
    setNewIds((current) => new Set([...current, ...arrived]));
  }, [active, listRootRef, ready, tasks]);
  useEffect(() => {
    if (newIds.size === 0) return undefined;
    const cascade =
      Math.min(newIds.size - 1, HOME_TASKS_MAX_NEW_STAGGER) *
      motionDuration.revealStagger;
    const clear = () => setNewIds(new Set());
    const handleVisibilityChange = () => {
      if (document.hidden) clear();
    };
    document.addEventListener("visibilitychange", handleVisibilityChange);
    // Pop delay + duration + batch cascade, plus one extra beat so the
    // transition has finished before its rules are removed.
    const cancelTimer = uiClock.after(
      motionDuration.iconSwap + 2 * motionDuration.submenuOpenDelay + cascade,
      clear
    );
    return () => {
      document.removeEventListener("visibilitychange", handleVisibilityChange);
      cancelTimer();
    };
  }, [newIds]);
  return newIds;
}

/** Keeps observation attached across task updates and reorder renders. */
function HomeTasksItem({
  children,
  id,
  register,
  ...props
}: {
  children: ReactNode;
  "data-state"?: string;
  id: string;
  register: (id: string, element: HTMLLIElement) => () => void;
  style?: CSSProperties | undefined;
}) {
  const ref = useCallback(
    (element: HTMLLIElement | null) => (element ? register(id, element) : undefined),
    [id, register]
  );
  return (
    <li {...props} className={homeTasksItem} ref={ref}>
      {children}
    </li>
  );
}
