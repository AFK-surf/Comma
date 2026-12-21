import { useState, type ReactNode } from "react";
import { PlaceholderIcon } from "../icons";
import { cx } from "../utils";
import { SegmentedIndicator, useSegmentedIndicator } from "./SegmentedIndicator";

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
  /** `medium` is for a toolbar, where the group sits among other compact controls. */
  size?: "normal" | "medium";
  /** `segmented` is a quiet track with the chosen part raised on it, for a switch between views. */
  variant?: "outline" | "segmented";
  /** `pill` draws a segmented track, its chosen part and each part as full pills. */
  shape?: "rounded" | "pill";
  className?: string;
  "aria-label"?: string;
}

export const ButtonGroup = ({
  items,
  value,
  defaultValue,
  onChange,
  size = "normal",
  variant = "outline",
  shape = "rounded",
  className,
  "aria-label": ariaLabel,
}: ButtonGroupProps) => {
  const [internalValue, setInternalValue] = useState<string | undefined>(
    () => defaultValue
  );
  const uncontrolledSelected =
    internalValue !== undefined && items.some((item) => item.id === internalValue)
      ? internalValue
      : items[0]?.id;
  const selected = value !== undefined ? value : uncontrolledSelected;
  const segmented = variant === "segmented";
  const pill = segmented && shape === "pill";
  const { containerRef, indicatorRef, ready } =
    useSegmentedIndicator<HTMLFieldSetElement>(selected, { enabled: segmented });

  const handleSelect = (id: string) => {
    if (value === undefined) setInternalValue(id);
    onChange?.(id);
  };

  return (
    <fieldset
      aria-label={ariaLabel}
      className={cx(
        "m-0 inline-flex min-w-0",
        segmented
          ? cx(
              "comma-segmented-track flex-wrap items-center gap-xxs border-0 bg-quaternary p-xxs dark:bg-secondary",
              pill ? "rounded-full" : "rounded-lg"
            )
          : "overflow-hidden rounded-md border border-primary p-0 shadow-xs",
        className
      )}
      data-segmented-ready={segmented && ready ? "true" : undefined}
      ref={segmented ? containerRef : undefined}
    >
      {segmented ? (
        <SegmentedIndicator
          className={cx(
            "bg-primary shadow-xs dark:bg-quaternary",
            pill ? "rounded-full" : "rounded-md"
          )}
          indicatorRef={indicatorRef}
        />
      ) : null}
      {items.map((item) => {
        const isCurrent = item.id === selected;

        return (
          <button
            key={item.id}
            type="button"
            disabled={item.disabled}
            aria-pressed={isCurrent}
            onClick={() => handleSelect(item.id)}
            className={cx(
              "inline-flex items-center justify-center gap-2 text-sm transition-colors",
              size === "medium"
                ? cx(
                    "py-1 font-medium",
                    pill ? "px-3.5" : "px-3",
                    segmented ? "min-h-7" : "min-h-8"
                  )
                : "min-h-8 px-3 py-1.5 font-semibold",
              "focus-visible:z-10 focus-visible:shadow-focus-gray-shadow-xs focus:outline-none",
              segmented
                ? cx(
                    "border-0 whitespace-nowrap",
                    pill ? "rounded-full" : "rounded-md",
                    isCurrent
                      ? ready
                        ? "bg-transparent text-primary"
                        : "bg-primary text-primary shadow-xs dark:bg-quaternary"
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
              <PlaceholderIcon className="size-4" />
            )}
          </button>
        );
      })}
    </fieldset>
  );
};
