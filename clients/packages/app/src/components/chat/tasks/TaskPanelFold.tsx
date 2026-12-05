import { useCommaMessages } from "@comma/i18n/react";
import {
  useEffect,
  useLayoutEffect,
  useReducer,
  useRef,
  useState,
  useSyncExternalStore,
  type ReactNode,
  type RefObject,
} from "react";
import { useChatSidebarOpen } from "../../chat-sidebar/ChatSidebarContext";
import { ShellIconButton } from "../../ShellIconButton";
import { TaskDetailsPanel } from "./TaskDetailsPanel";
import { TaskDetailsPopover, type TaskDetailsPopoverProps } from "./TaskDetailsPopover";
import {
  readTaskPanelCollapsed,
  subscribeTaskPanelCollapsed,
  toggleTaskPanelCollapsed,
} from "./taskPanelCollapse";

/** Fallback when the theme does not expose `--container-2xl` (in-flow column layout). */
const TASK_PANEL_COLLAPSE_FALLBACK_PX = 1024;
/**
 * Fallback when the theme does not expose `--container-4xl` (out-of-flow overlay layout):
 * centered 744px chat column + mirrored 332px trailing panel + 16px clearance on each side.
 */
const TASK_PANEL_OVERLAY_COLLAPSE_FALLBACK_PX = 1440;

/**
 * Whether the Task details sit in their trailing panel (`open === true`) or are
 * collapsed/folded behind the header toggle. A window drag crosses the
 * breakpoint mid-drag, so the decision lives outside the route's React state:
 * a fold or toggle re-renders only its readers (the body, the panel, the
 * header toggle), not the conversation that owns it.
 */
export interface TaskPanelFold {
  readonly overlay: boolean;
  getFitsSnapshot: () => boolean;
  getSnapshot: () => boolean;
  subscribe: (listener: () => void) => () => void;
  toggle: () => void;
}

function createTaskPanelFold(overlay: boolean): TaskPanelFold & {
  setCollapsed: (collapsed: boolean) => void;
  setFits: (fits: boolean) => void;
} {
  let fits = true;
  let collapsed = overlay ? readTaskPanelCollapsed() : false;
  const listeners = new Set<() => void>();
  const notify = () => {
    for (const listener of listeners) listener();
  };
  return {
    overlay,
    getFitsSnapshot: () => fits,
    getSnapshot: () => fits && !collapsed,
    setCollapsed: (next) => {
      if (next === collapsed) return;
      collapsed = next;
      notify();
    },
    setFits: (next) => {
      if (next === fits) return;
      fits = next;
      notify();
    },
    subscribe: (listener) => {
      listeners.add(listener);
      return () => listeners.delete(listener);
    },
    toggle: () => {
      if (!overlay) return;
      toggleTaskPanelCollapsed();
    },
  };
}

/**
 * Folds the details panel below the host's breakpoint (`--container-4xl` for
 * the out-of-flow Task overlay so it never covers the centered thread or
 * composer; `--container-2xl` for legacy in-flow callers).
 *
 * When `overlay` is enabled, the reader can also collapse/expand the panel at
 * wide widths from the header toggle; narrowing below the breakpoint folds it
 * into the header popover without losing that preference.
 *
 * The Chat Sidebar beside it takes its width in one step, so the fold is
 * decided in the commit that opens or closes it, and the thread lays out once
 * for both.
 */
export function useTaskPanelFold(
  hostRef: RefObject<HTMLElement | null>,
  enabled: boolean,
  options?: { overlay?: boolean }
): TaskPanelFold {
  const overlay = options?.overlay === true;
  const [fold] = useState(() => createTaskPanelFold(overlay));
  const trailingOpen = useChatSidebarOpen();

  // Keep persisted manual collapse state synchronized before paint and across windows.
  useLayoutEffect(() => {
    if (!enabled || !overlay) return undefined;
    const syncCollapsed = () => fold.setCollapsed(readTaskPanelCollapsed());
    syncCollapsed();
    return subscribeTaskPanelCollapsed(syncCollapsed);
  }, [enabled, fold, overlay]);

  // A layout effect, and keyed on the sidebar's open state: the fold has to
  // be decided in the commit that opens or closes the sidebar, before it
  // paints.
  useLayoutEffect(() => {
    if (!enabled) return undefined;
    const host = hostRef.current;
    if (!host || typeof ResizeObserver === "undefined") return undefined;

    const token = overlay ? "--container-4xl" : "--container-2xl";
    const fallback = overlay
      ? TASK_PANEL_OVERLAY_COLLAPSE_FALLBACK_PX
      : TASK_PANEL_COLLAPSE_FALLBACK_PX;
    const threshold = () => {
      const raw = getComputedStyle(host).getPropertyValue(token);
      const parsed = Number.parseFloat(raw);
      return Number.isFinite(parsed) && parsed > 0 ? parsed : fallback;
    };
    // A host that has not been laid out yet (or is display:none) measures 0;
    // that is "unknown", not "narrow", so it never folds the panel.
    const measure = (width: number) => {
      if (width > 0) fold.setFits(width >= threshold());
    };

    measure(host.getBoundingClientRect().width);
    const observer = new ResizeObserver((entries) => {
      const entry = entries[0];
      if (entry) measure(entry.contentRect.width);
    });
    observer.observe(host);
    return () => observer.disconnect();
  }, [enabled, fold, hostRef, overlay, trailingOpen]);

  return fold;
}

/**
 * `useSyncExternalStore` subscribes in a passive effect, and the owner
 * measures in its layout effect, which runs after its children's. The first
 * decision therefore reaches a reader only once passive effects run: within
 * the commit's task for a discrete event, but in a later task for a
 * transition mount, which the browser may paint first, with the open
 * default. A listener added in the layout phase takes that decision as a
 * state update inside the commit, which React applies before the paint; it
 * stands down once the store's own subscription is in place.
 */
function useFoldDecisionInCommit(fold: TaskPanelFold) {
  const [, rerender] = useReducer((count: number) => count + 1, 0);
  const bridge = useRef<(() => void) | null>(null);
  useLayoutEffect(() => {
    const unsubscribe = fold.subscribe(rerender);
    bridge.current = unsubscribe;
    return () => {
      unsubscribe();
      bridge.current = null;
    };
  }, [fold]);
  // Declared after the store read, so it runs after the store has subscribed.
  useEffect(() => {
    bridge.current?.();
    bridge.current = null;
  }, [fold]);
}

export function useTaskPanelOpen(fold: TaskPanelFold): boolean {
  const open = useSyncExternalStore(fold.subscribe, fold.getSnapshot, fold.getSnapshot);
  useFoldDecisionInCommit(fold);
  return open;
}

export function useTaskPanelFits(fold: TaskPanelFold): boolean {
  const fits = useSyncExternalStore(
    fold.subscribe,
    fold.getFitsSnapshot,
    fold.getFitsSnapshot
  );
  useFoldDecisionInCommit(fold);
  return fits;
}

/**
 * The Task body: the centered thread/composer and the trailing overlay details
 * panel. `children` is the owner's element, so a fold, collapse, or Task
 * details arriving reconciles this wrapper and the panel only, leaving the
 * conversation layout and mounted composer untouched.
 */
export function TaskPanelBody({
  children,
  floatingActions,
  fold,
  floatingTrigger,
  panel,
  panelId,
}: {
  children: ReactNode;
  /**
   * With `floatingTrigger`, controls that float before the trigger, as one
   * group in the transcript's top-right corner; they stay while the panel is
   * open.
   */
  floatingActions?: ReactNode;
  fold: TaskPanelFold;
  /**
   * The rail has no header row to hold the trigger, so once folded it floats
   * over the transcript's top-right corner instead of taking a row.
   */
  floatingTrigger: boolean;
  panel?: TaskDetailsPopoverProps | undefined;
  panelId?: string | undefined;
}) {
  const fits = useTaskPanelFits(fold);
  const open = useTaskPanelOpen(fold);
  return (
    <div
      className="comma-chat-body"
      data-panel-open={panel && open ? "true" : "false"}
      data-panel-overlay={fold.overlay ? "true" : undefined}
      data-testid={panel ? "task-conversation-body" : undefined}
    >
      <div className="comma-chat-main">{children}</div>
      {panel ? (
        <TaskDetailsPanel
          {...panel}
          id={panelId}
          key={panel.conversation.id}
          open={open}
        />
      ) : null}
      {panel && floatingTrigger && (floatingActions || !open) ? (
        <div className="comma-task-panel-float">
          {floatingActions}
          {!fits ? (
            <TaskDetailsPopover {...panel} />
          ) : !open ? (
            <TaskPanelToggle fold={fold} panel={panel} panelId={panelId} />
          ) : null}
        </div>
      ) : null}
    </div>
  );
}

/**
 * The header's details toggle button.
 *
 * When wide (`fits === true`), toggles the trailing out-of-flow details panel
 * open/collapsed with active/inactive styling. When narrow (`fits === false`),
 * opens the details in the anchored popover instead.
 */
export function TaskPanelToggle({
  fold,
  panel,
  panelId,
}: {
  fold: TaskPanelFold;
  panel: TaskDetailsPopoverProps;
  panelId?: string | undefined;
}) {
  const messages = useCommaMessages();
  const fits = useTaskPanelFits(fold);
  const open = useTaskPanelOpen(fold);
  if (!fits) return <TaskDetailsPopover {...panel} />;
  return (
    <ShellIconButton
      className="comma-task-panel-toggle"
      {...(open && panelId ? { controls: panelId } : {})}
      expanded={open}
      icon="list-bullets"
      label={open ? messages.task_panel_hide() : messages.task_panel_toggle()}
      onClick={fold.toggle}
      testId="task-panel-toggle"
    />
  );
}
