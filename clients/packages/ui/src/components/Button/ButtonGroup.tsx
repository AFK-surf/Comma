import { useCommaMessages } from "@comma/i18n/react";
import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
  type ReactNode,
} from "react";
import { ChevronLeftSmallIcon, ChevronRightSmallIcon, PlaceholderIcon } from "../icons";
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
  /** Keep segmented items on a single non-wrapping line (tightened padding, horizontal scroll on overflow). */
  singleLine?: boolean;
  /** Tighter horizontal padding for narrow widget tiles (e.g. 5 short tabs in 328px). */
  compact?: boolean;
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
  singleLine = false,
  compact = false,
  className,
  "aria-label": ariaLabel,
}: ButtonGroupProps) => {
  const messages = useCommaMessages();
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

  const single = segmented && singleLine;
  const tight = single && (compact || items.length >= 4);
  const scrollRef = useRef<HTMLDivElement>(null);
  const [overflow, setOverflow] = useState({ left: false, right: false });

  const updateOverflow = useCallback(() => {
    const scroller = scrollRef.current;
    if (!scroller) return;
    const maxScroll = scroller.scrollWidth - scroller.clientWidth;
    const left = scroller.scrollLeft > 1;
    const right = maxScroll > 1 && scroller.scrollLeft < maxScroll - 1;
    setOverflow((prev) =>
      prev.left === left && prev.right === right ? prev : { left, right }
    );
  }, []);

  useLayoutEffect(() => {
    if (!single) return;
    updateOverflow();
    const scroller = scrollRef.current;
    if (!scroller || typeof ResizeObserver === "undefined") return;
    const ro = new ResizeObserver(() => updateOverflow());
    ro.observe(scroller);
    if (scroller.firstElementChild) {
      ro.observe(scroller.firstElementChild);
    }
    return () => ro.disconnect();
  }, [single, items.length, updateOverflow]);

  const scrollByDirection = useCallback(
    (dir: -1 | 1) => {
      const scroller = scrollRef.current;
      if (!scroller) return;
      const step = Math.max(Math.round(scroller.clientWidth * 0.7), 80);
      const maxScroll = Math.max(0, scroller.scrollWidth - scroller.clientWidth);
      const target = Math.max(0, Math.min(maxScroll, scroller.scrollLeft + dir * step));
      const reduced =
        typeof window !== "undefined" &&
        typeof window.matchMedia === "function" &&
        window.matchMedia("(prefers-reduced-motion: reduce)").matches;
      if (typeof scroller.scrollTo === "function") {
        scroller.scrollTo({
          left: target,
          behavior: reduced ? "auto" : "smooth",
        });
      } else {
        scroller.scrollLeft = target;
      }
      updateOverflow();
    },
    [updateOverflow]
  );

  useEffect(() => {
    if (!single) return;
    const scroller = scrollRef.current;
    if (!scroller) return;
    const activeBtn = scroller.querySelector<HTMLElement>('[aria-pressed="true"]');
    if (!activeBtn) return;
    const sRect = scroller.getBoundingClientRect();
    const bRect = activeBtn.getBoundingClientRect();
    if (sRect.width <= 0 || bRect.width <= 0) return;
    const maxScroll = scroller.scrollWidth - scroller.clientWidth;
    const edgeInset = maxScroll > 1 ? 30 : 2;
    if (bRect.right > sRect.right - edgeInset) {
      scroller.scrollLeft += bRect.right - sRect.right + edgeInset;
    } else if (bRect.left < sRect.left + edgeInset) {
      scroller.scrollLeft -= sRect.left - bRect.left + edgeInset;
    }
    updateOverflow();
  }, [single, selected, items.length, updateOverflow]);

  const fieldset = (
    <fieldset
      aria-label={ariaLabel}
      className={cx(
        "m-0 inline-flex min-w-0",
        segmented
          ? cx(
              "comma-segmented-track items-center gap-xxs border-0 bg-quaternary p-xxs dark:bg-secondary",
              single ? "w-max min-w-full flex-nowrap" : "flex-wrap",
              pill ? "rounded-full" : "rounded-lg"
            )
          : "overflow-hidden rounded-md border border-primary p-0 shadow-xs",
        !single && className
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
              "inline-flex items-center justify-center gap-2 transition-colors",
              tight ? "text-xs" : "text-sm",
              single && "flex-1 shrink-0 whitespace-nowrap",
              size === "medium"
                ? cx(
                    "py-1 font-medium",
                    tight ? "px-2" : single ? "px-2.5" : pill ? "px-3.5" : "px-3",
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

  if (!single) return fieldset;
  const scrollMask =
    overflow.left && overflow.right
      ? "linear-gradient(to right, transparent 0px, transparent 18px, black 42px, black calc(100% - 42px), transparent calc(100% - 18px), transparent 100%)"
      : overflow.left
        ? "linear-gradient(to right, transparent 0px, transparent 18px, black 42px, black 100%)"
        : overflow.right
          ? "linear-gradient(to right, black 0px, black calc(100% - 42px), transparent calc(100% - 18px), transparent 100%)"
          : undefined;
  return (
    <div
      className={cx(
        "relative max-w-full min-w-0 overflow-hidden bg-quaternary dark:bg-secondary",
        pill ? "rounded-full" : "rounded-lg",
        className
      )}
    >
      <div
        ref={scrollRef}
        data-segmented-scroll
        onScroll={updateOverflow}
        style={
          scrollMask
            ? { maskImage: scrollMask, WebkitMaskImage: scrollMask }
            : undefined
        }
        className="max-w-full min-w-0 overflow-x-auto [scrollbar-width:none] [&::-webkit-scrollbar]:hidden"
      >
        {fieldset}
      </div>
      {overflow.left ? (
        <div className="pointer-events-none absolute inset-y-0 left-0 z-10 flex w-6 items-center">
          <button
            type="button"
            aria-label={messages.shell_tab_scroll_left()}
            data-segmented-scroll-prev
            onClick={() => scrollByDirection(-1)}
            className="pointer-events-auto inline-flex h-full w-6 items-center justify-center text-secondary transition-colors hover:text-primary focus-visible:outline-none"
          >
            <ChevronLeftSmallIcon className="size-3.5" aria-hidden />
          </button>
        </div>
      ) : null}
      {overflow.right ? (
        <div className="pointer-events-none absolute inset-y-0 right-0 z-10 flex w-6 items-center justify-end">
          <button
            type="button"
            aria-label={messages.shell_tab_scroll_right()}
            data-segmented-scroll-next
            onClick={() => scrollByDirection(1)}
            className="pointer-events-auto inline-flex h-full w-6 items-center justify-center text-secondary transition-colors hover:text-primary focus-visible:outline-none"
          >
            <ChevronRightSmallIcon className="size-3.5" aria-hidden />
          </button>
        </div>
      ) : null}
    </div>
  );
};
