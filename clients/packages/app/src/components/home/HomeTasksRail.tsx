import { HomeTasks, type HomeTaskOpenOptions } from "@comma/ui/components/home-tasks";
import { useNavigate } from "@tanstack/react-router";
import { memo, useCallback, useMemo } from "react";
import { openTaskTarget } from "../tasks/openTaskTarget";
import { useOpenTasksFilter } from "../tasks/taskChips";
import { TaskStepCards } from "../tasks/taskSteps";
import { useTaskBadges } from "../tasks/useTaskBadges";
import { useTaskOrder } from "../tasks/useTaskOrder";
import { useWorkspaceTasks, type TaskViewModel } from "../tasks/useWorkspaceTasks";
import { unsnoozeReviewItem, useSnoozedReviewItems } from "./reviewSnooze";

const EMPTY_TASKS: readonly TaskViewModel[] = [];

/**
 * Keeps the Home Tasks surface stable before Workspace Chat has resolved,
 * without starting the product-inbox projection against a session that may
 * still be mounting or tearing down.
 */
export function HomeTasksRailLoading() {
  return (
    <HomeTasks<TaskViewModel>
      onOpenTask={() => undefined}
      ready={false}
      tasks={EMPTY_TASKS}
    />
  );
}

/**
 * Comma home Tasks board: every group of the workspace's Tasks at once.
 * Follows the same product-inbox projection as the Tasks page, so Tasks
 * created through the Comma Router agent appear here too, and a Task that
 * changes status moves to its new group rather than out of view.
 *
 * `onOpenBeside` opens a Task beside Home's chat (its Chat Sidebar); with ⌘
 * or Ctrl held, or without it, the Task opens on its own page.
 */
// Memoized: the Home screen that mounts this rail re-renders on every chat
// emit — each composer keystroke included — and re-creates the rail's element.
// The rail's own subscriptions decide when it renders; a keystroke is not one.
export const HomeTasksRail = memo(function HomeTasksRail({
  enabled = true,
  onOpenBeside,
  onReviewNeedsReview,
}: {
  enabled?: boolean;
  onOpenBeside?: ((task: TaskViewModel) => void) | undefined;
  onReviewNeedsReview?: (() => void) | undefined;
} = {}) {
  const navigate = useNavigate();
  const { activeGroupId, activeWorkspaceId, loading, taskLoadError, tasks } =
    useWorkspaceTasks({
      enabled,
      stationTasks: true,
    });
  const snoozedEntries = useSnoozedReviewItems(activeWorkspaceId ?? "");
  const snoozedTaskIds = useMemo(() => {
    const ids = new Set<string>();
    for (const entry of snoozedEntries) {
      if (entry.kind === "task") ids.add(entry.key);
    }
    return ids.size > 0 ? ids : undefined;
  }, [snoozedEntries]);
  const handleUnsnoozeTask = useCallback(
    (task: TaskViewModel) => {
      if (!activeWorkspaceId) return;
      unsnoozeReviewItem(activeWorkspaceId, "task", task.id);
    },
    [activeWorkspaceId]
  );
  const { orders, setBucketOrder } = useTaskOrder(activeGroupId, tasks);
  // The Tasks board's Loops, label and platform chips, so a card reads the
  // same here.
  const openTasksFilter = useOpenTasksFilter();
  const { renderTaskBadges } = useTaskBadges(activeGroupId, tasks, openTasksFilter);

  const openTask = useCallback(
    (task: TaskViewModel, { newPage }: HomeTaskOpenOptions) => {
      if (onOpenBeside && !newPage) {
        onOpenBeside(task);
        return;
      }
      void navigate(openTaskTarget(task));
    },
    [navigate, onOpenBeside]
  );
  const showAll = useCallback(() => {
    void navigate({ to: "/tasks" });
  }, [navigate]);

  // Running cards show their Workers' latest steps while Home shows.
  return (
    <TaskStepCards active={enabled}>
      <HomeTasks
        active={enabled}
        onOpenTask={openTask}
        onReviewNeedsReview={onReviewNeedsReview}
        onShowAll={showAll}
        onTaskOrderChange={setBucketOrder}
        onUnsnoozeTask={handleUnsnoozeTask}
        ready={!loading && taskLoadError === undefined}
        renderTaskBadges={renderTaskBadges}
        snoozedTaskIds={snoozedTaskIds}
        taskOrder={orders}
        tasks={tasks}
      />
    </TaskStepCards>
  );
});
