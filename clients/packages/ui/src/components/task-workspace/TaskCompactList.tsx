import type { HTMLAttributes, Key, ReactNode } from "react";
import { taskCardSurface } from "../task-board/styles";
import { TitleSwap } from "../title-swap";
import { cx } from "../utils";
import {
  taskNeutralIcon,
  taskStatusIcon,
  type TaskSummaryViewModel,
} from "./TaskSummaryCard";

const taskCompactListRoot = `m-0 box-border flex w-full min-w-0 max-w-full list-none flex-col gap-0 overflow-hidden p-xs text-left ${taskCardSurface}`;

const taskCompactListRowBase =
  "flex w-full min-w-0 items-center gap-md rounded-md px-lg py-md text-left text-sm leading-5 tracking-[-0.14px] outline-none transition-[background-color,box-shadow]";

const taskCompactListRowInteractive =
  "cursor-pointer hover:bg-sidebar-bg-item active:bg-quaternary-hover focus-visible:shadow-focus-gray";

const taskCompactListRowIcon =
  "comma-icon-slot inline-flex size-[18px] shrink-0 items-center justify-center [&_svg]:size-full";

const taskCompactListRowTitle = "min-w-0 flex-1 truncate font-medium text-primary";

const taskCompactListRowTitleMuted =
  "min-w-0 flex-1 truncate font-normal text-tertiary";

const taskCompactListRowTrailing = "flex shrink-0 items-center gap-md";

const taskCompactListRowBadges = "flex shrink-0 items-center gap-xs";

const taskCompactListRowModel =
  "flex shrink-0 items-center gap-xs text-xs font-normal leading-4 text-tertiary";

const taskCompactListRowTail =
  "shrink-0 whitespace-nowrap text-xs font-normal leading-4 text-quaternary tabular-nums";

const taskCompactListRowAvatar = "inline-flex shrink-0 items-center";

export interface TaskCompactListProps extends HTMLAttributes<HTMLUListElement> {
  children: ReactNode;
}

/**
 * Single bordered card hosting a compact vertical list of Tasks (used in chat
 * when an agent outputs more than two Tasks at once).
 */
export function TaskCompactList({
  children,
  className,
  ...rest
}: TaskCompactListProps) {
  return (
    <ul
      className={cx(taskCompactListRoot, className)}
      data-slot="task-compact-list"
      {...rest}
    >
      {children}
    </ul>
  );
}

export interface TaskCompactListRowProps extends Omit<
  HTMLAttributes<HTMLDivElement>,
  "title"
> {
  avatar?: ReactNode | undefined;
  badges?: ReactNode | undefined;
  interactive?: boolean | undefined;
  model?: ReactNode | undefined;
  tail?: ReactNode | undefined;
  task: Pick<
    TaskSummaryViewModel,
    "id" | "loopStanding" | "loopStop" | "statusBucket" | "title"
  >;
  /** Stable identity for animated title swaps; omit while rendering a placeholder. */
  titleIdentity?: Key | undefined;
  unavailable?: boolean | undefined;
}

/**
 * One compact row inside `TaskCompactList`: status icon, single-line title,
 * optional badges, model mark + name, and trailing user avatar.
 */
export function TaskCompactListRow({
  avatar,
  badges,
  className,
  interactive = false,
  model,
  tail,
  task,
  titleIdentity,
  unavailable = false,
  ...rest
}: TaskCompactListRowProps) {
  const isActive = task.statusBucket === "in_progress" || task.statusBucket === "loops";
  const standing = isActive && !task.loopStop ? task.loopStanding : undefined;
  const muted = unavailable || task.statusBucket === "archived";
  const hasTrailing = Boolean(badges || model || tail || avatar);

  return (
    <div
      className={cx(
        taskCompactListRowBase,
        interactive && taskCompactListRowInteractive,
        className
      )}
      data-slot="task-compact-list-row"
      data-status={unavailable ? "unavailable" : task.statusBucket}
      {...rest}
    >
      <span
        aria-hidden
        className={taskCompactListRowIcon}
        data-slot="task-compact-list-icon"
      >
        {unavailable
          ? taskNeutralIcon()
          : taskStatusIcon(task.statusBucket, {
              loopStop: task.loopStop,
              loopStanding: standing,
            })}
      </span>
      <TitleSwap
        className={muted ? taskCompactListRowTitleMuted : taskCompactListRowTitle}
        data-slot="task-compact-list-title"
        identity={titleIdentity}
        text={task.title}
        textClassName="truncate"
      />
      {hasTrailing ? (
        <div
          className={taskCompactListRowTrailing}
          data-slot="task-compact-list-trailing"
        >
          {badges ? (
            <div
              className={taskCompactListRowBadges}
              data-slot="task-compact-list-badges"
            >
              {badges}
            </div>
          ) : null}
          {model ? (
            <div
              className={taskCompactListRowModel}
              data-slot="task-compact-list-model"
            >
              {model}
            </div>
          ) : null}
          {tail ? (
            <span className={taskCompactListRowTail} data-slot="task-compact-list-tail">
              {tail}
            </span>
          ) : null}
          {avatar ? (
            <div
              className={taskCompactListRowAvatar}
              data-slot="task-compact-list-avatar"
            >
              {avatar}
            </div>
          ) : null}
        </div>
      ) : null}
    </div>
  );
}
