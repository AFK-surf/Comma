import type { ReactNode } from "react";
import { PlaceholderIcon } from "../icons";
import { cx } from "../utils";

export interface ButtonGroupItem {
  id: string;
  label?: string;
  icon?: ReactNode;
  dot?: boolean;
  disabled?: boolean;
}

export interface ButtonGroupProps {
  items: ButtonGroupItem[];
  value?: string;
  defaultValue?: string;
  onChange?: (id: string) => void;
  /** `sm` is for a toolbar, where the group sits among other compact controls. */
  size?: "md" | "sm";
  /** `segmented` is a quiet track with the chosen part raised on it, for a switch between views. */
  variant?: "outline" | "segmented";
  className?: string;
  "aria-label"?: string;
}

export const ButtonGroup = ({
  items,
  value,
  defaultValue,
  onChange,
  size = "md",
  variant = "outline",
  className,
  "aria-label": ariaLabel,
}: ButtonGroupProps) => {
  const selected = value ?? defaultValue ?? items[0]?.id;
  const segmented = variant === "segmented";

  return (
    <fieldset
      aria-label={ariaLabel}
      className={cx(
        "m-0 inline-flex min-w-0",
        segmented
          ? "flex-wrap items-center gap-xxs rounded-lg border-0 bg-quaternary p-xxs dark:bg-secondary"
          : "overflow-hidden rounded-md border border-primary p-0 shadow-xs",
        className
      )}
    >
      {items.map((item) => {
        const isCurrent = item.id === selected;

        return (
          <button
            key={item.id}
            type="button"
            disabled={item.disabled}
            aria-pressed={isCurrent}
            onClick={() => onChange?.(item.id)}
            className={cx(
              "inline-flex items-center justify-center gap-2 text-sm transition-colors",
              size === "sm"
                ? cx("px-3 py-1 font-medium", segmented ? "min-h-7" : "min-h-8")
                : "min-h-10 px-4 py-2 font-semibold",
              "focus-visible:z-10 focus-visible:shadow-focus-gray-shadow-xs focus:outline-none",
              segmented
                ? cx(
                    "rounded-md border-0 whitespace-nowrap",
                    isCurrent
                      ? "bg-primary text-primary shadow-xs dark:bg-quaternary"
                      : "bg-transparent text-tertiary hover:text-primary"
                  )
                : cx(
                    "border-r border-primary last:border-r-0",
                    isCurrent
                      ? "bg-secondary text-primary"
                      : "bg-primary text-secondary hover:bg-secondary"
                  ),
              item.disabled &&
                (segmented
                  ? "cursor-not-allowed text-disabled hover:text-disabled"
                  : "cursor-not-allowed text-disabled hover:bg-primary")
            )}
          >
            {item.dot && (
              <span
                aria-hidden
                className="size-2 shrink-0 rounded-full bg-fg-success-primary"
              />
            )}
            {item.icon && !item.dot && <span className="shrink-0">{item.icon}</span>}
            {item.label}
            {item.icon && item.label === undefined && !item.dot && (
              <PlaceholderIcon className="size-5" />
            )}
          </button>
        );
      })}
    </fieldset>
  );
};
