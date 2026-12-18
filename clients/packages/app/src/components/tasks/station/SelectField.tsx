import { ChevronDownIcon } from "@comma/ui/components/icons";
import { cx } from "@comma/ui/components/utils";
import type { KeyboardEvent as ReactKeyboardEvent, ReactNode } from "react";
import { Button as AriaButton } from "react-aria-components";

/**
 * One line of a card's property list: its label in the list's first column, and in the second the trigger of the menu
 * that picks its value, with a hint under it. The line's two cells sit in its list's grid, so every value starts on one
 * line. The trigger goes inside the field's `MenuTrigger` or `DialogTrigger`.
 */
export function SelectField({
  label,
  labelId,
  hint,
  children,
}: {
  label: string;
  labelId: string;
  hint?: ReactNode;
  children: ReactNode;
}) {
  return (
    <div className="comma-select-field">
      <span className="comma-select-field-label" id={labelId}>
        {label}
      </span>
      <span className="comma-select-field-value">
        {children}
        {hint ? <span className="comma-select-field-hint">{hint}</span> : null}
      </span>
    </div>
  );
}

/**
 * A value picked from a menu: its mark, its words and a small chevron, bare until the pointer, the open menu or the
 * keyboard's focus shows its bounds. Its padding hangs before its column, so its words start on the column's line.
 * `title` is the card's own title set as a choice, as the New task window's title is.
 */
export function SelectFieldTrigger({
  labelId,
  "aria-label": ariaLabel,
  leading,
  children,
  title = false,
  isDisabled = false,
  onKeyDown,
}: {
  labelId?: string;
  "aria-label"?: string;
  leading?: ReactNode;
  children: ReactNode;
  title?: boolean;
  isDisabled?: boolean;
  onKeyDown?: ((event: ReactKeyboardEvent<HTMLElement>) => void) | undefined;
}) {
  return (
    <AriaButton
      {...(labelId ? { "aria-labelledby": labelId } : {})}
      {...(ariaLabel ? { "aria-label": ariaLabel } : {})}
      className={({ isFocusVisible, isDisabled: disabled }) =>
        cx(
          "-ms-sm flex h-[calc(var(--spacing-3xl)+var(--spacing-xs))] max-w-[calc(100%+var(--spacing-sm))] min-w-0 items-center gap-xs rounded-md ps-sm pe-xs text-left text-sm text-primary outline-none transition-colors duration-[var(--motion-duration-state-change)] ease-[var(--motion-easing-smooth-out)] hover:bg-quaternary aria-expanded:bg-quaternary",
          title && "font-semibold",
          isFocusVisible && "shadow-focus-brand-shadow-xs",
          disabled && "cursor-not-allowed text-disabled hover:bg-transparent"
        )
      }
      data-no-press-feedback=""
      isDisabled={isDisabled}
      {...(onKeyDown ? { onKeyDown } : {})}
    >
      {leading ? (
        <span className="flex shrink-0 items-center [&_svg]:size-4">{leading}</span>
      ) : null}
      <span className="min-w-0 truncate">{children}</span>
      <ChevronDownIcon
        aria-hidden="true"
        className="size-3.5 shrink-0 text-quaternary"
      />
    </AriaButton>
  );
}
