import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { uiClock } from "@comma/ui/clock";
import { LoaderIcon } from "@comma/ui/components/icons";
import { useEffect, useMemo, useState, useSyncExternalStore } from "react";
import type { TaskViewModel } from "../tasks/useWorkspaceTasks";
import { useMinute } from "./useMinute";

const rowsShown = 3;
/** One over before this never shows: it would only flash. */
const settles = 1000;
const shortWindow = "(max-height: 639px)";

function useShortWindow() {
  return useSyncExternalStore(
    (listener) => {
      const query = globalThis.matchMedia?.(shortWindow);
      query?.addEventListener("change", listener);
      return () => query?.removeEventListener("change", listener);
    },
    () => globalThis.matchMedia?.(shortWindow).matches === true,
    () => false
  );
}

const startOf = (task: TaskViewModel) =>
  task.runStartedAt ?? task.createdAt ?? task.updatedAt;

/** The Tasks running now, the one begun last first; a Task just begun waits a second. */
export function useRunningTasks(tasks: readonly TaskViewModel[]) {
  const [now, setNow] = useState(() => uiClock.now());
  const fresh = Math.min(
    ...tasks.map((task) => startOf(task) + settles).filter((at) => at > now)
  );
  useEffect(
    () =>
      Number.isFinite(fresh)
        ? uiClock.after(Math.max(0, fresh - uiClock.now()), () => setNow(uiClock.now()))
        : undefined,
    [fresh]
  );
  return useMemo(
    () =>
      tasks
        .filter((task) => startOf(task) + settles <= now)
        .toSorted((left, right) => startOf(right) - startOf(left)),
    [now, tasks]
  );
}

/** "4m", "2h", "3d": how long, at one glance. */
function runningFor(since: number, now: number, locale: string) {
  const minutes = Math.floor((now - since) / 60_000);
  if (minutes < 1) return "";
  const [value, unit] =
    minutes < 60
      ? [minutes, "minute"]
      : minutes < 24 * 60
        ? [Math.floor(minutes / 60), "hour"]
        : [Math.floor(minutes / (24 * 60)), "day"];
  return new Intl.NumberFormat(locale, {
    style: "unit",
    unit: String(unit),
    unitDisplay: "narrow",
  }).format(Number(value));
}

/**
 * What Comma works on now. It belongs to no Space, so it stands over all of
 * them: a card like theirs that is not carried, sized or taken off.
 */
export function HomeRunningTasks({
  onOpenAll,
  onOpenTask,
  running,
}: {
  onOpenAll?: (() => void) | undefined;
  onOpenTask?: ((task: TaskViewModel) => void) | undefined;
  running: readonly TaskViewModel[];
}) {
  const messages = useCommaMessages();
  const locale = useCommaLocale();
  const now = useMinute();
  const limit = useShortWindow() ? 1 : rowsShown;
  const shown = running.slice(0, limit);
  const more = running.length - shown.length;
  return (
    // oxlint-disable-next-line jsx-a11y/no-noninteractive-element-interactions -- only keeps the right click from the menu of the Space under it.
    <section
      aria-label={messages.home_daily_todos()}
      className="comma-space-strip"
      data-testid="fp-daily-todos"
      onContextMenu={(event) => {
        event.preventDefault();
        event.stopPropagation();
      }}
    >
      <div className="comma-running-head">
        <h2>{messages.home_daily_todos()}</h2>
        {more > 0 ? (
          <button
            className="comma-running-more"
            data-testid="fp-daily-todo-more"
            disabled={!onOpenAll}
            onClick={onOpenAll}
            type="button"
          >
            {messages.home_running_more({ count: String(more) })}
          </button>
        ) : null}
      </div>
      <ul className="comma-running-list">
        {shown.map((task) => (
          <li className="comma-space-strip-card" key={task.id}>
            <button
              className="comma-running-row"
              data-testid="fp-daily-todo-row"
              disabled={!onOpenTask}
              onClick={() => onOpenTask?.(task)}
              type="button"
            >
              <LoaderIcon aria-hidden className="comma-task-status-spin size-3.5" />
              <span className="comma-running-title">{task.title}</span>
              <span className="comma-running-time">
                {runningFor(startOf(task), now, locale)}
              </span>
            </button>
          </li>
        ))}
      </ul>
    </section>
  );
}
