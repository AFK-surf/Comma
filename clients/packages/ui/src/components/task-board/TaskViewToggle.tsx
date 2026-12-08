import { useCommaMessages } from "@comma/i18n/react";
import { useState, type ReactNode } from "react";
import {
  BarsThreeIcon,
  LayoutColumnIcon,
  ListBulletsIcon,
  PanelLeftIcon,
} from "../icons";
import { cx } from "../utils";

export type TaskView = "feed" | "list" | "board" | "inbox";

export interface TaskViewToggleProps {
  value?: TaskView;
  defaultValue?: TaskView;
  onChange?: (view: TaskView) => void;
  disabled?: boolean;
  feedLabel?: string;
  listLabel?: string;
  boardLabel?: string;
  inboxLabel?: string;
  className?: string;
}

const optionRoot =
  "inline-flex size-6 items-center justify-center rounded-full border border-secondary bg-primary text-quaternary outline-none focus-visible:z-10 focus-visible:shadow-focus-gray-shadow-xs focus:outline-none [&_svg]:size-3";

const optionActive = "bg-tertiary text-primary";

const optionDisabled = "cursor-not-allowed border-secondary bg-disabled text-disabled";

export const TaskViewToggle = ({
  value,
  defaultValue = "inbox",
  onChange,
  disabled = false,
  feedLabel,
  listLabel,
  boardLabel,
  inboxLabel,
  className,
}: TaskViewToggleProps) => {
  const messages = useCommaMessages();
  const [internalValue, setInternalValue] = useState<TaskView>(value ?? defaultValue);
  const selected = value ?? internalValue;
  const resolvedFeedLabel = feedLabel ?? messages.tasks_feed_view();
  const resolvedListLabel = listLabel ?? messages.tasks_list_view();
  const resolvedBoardLabel = boardLabel ?? messages.tasks_board_view();
  const resolvedInboxLabel = inboxLabel ?? messages.tasks_inbox_view();

  const handleSelect = (next: TaskView) => {
    if (disabled || next === selected) return;
    if (value === undefined) setInternalValue(next);
    onChange?.(next);
  };

  const renderOption = (view: TaskView, label: string, icon: ReactNode) => {
    const isCurrent = view === selected;
    return (
      <button
        aria-label={label}
        aria-pressed={isCurrent}
        className={cx(
          optionRoot,
          isCurrent && optionActive,
          disabled && optionDisabled
        )}
        data-view={view}
        disabled={disabled}
        onClick={() => handleSelect(view)}
        type="button"
      >
        {icon}
      </button>
    );
  };

  return (
    <fieldset
      className={cx("m-0 inline-flex min-w-0 gap-md border-0 p-0", className)}
      data-slot="task-view-toggle"
    >
      {renderOption("inbox", resolvedInboxLabel, <PanelLeftIcon />)}
      {renderOption("board", resolvedBoardLabel, <LayoutColumnIcon />)}
      {renderOption("list", resolvedListLabel, <BarsThreeIcon />)}
      {renderOption("feed", resolvedFeedLabel, <ListBulletsIcon />)}
    </fieldset>
  );
};
