import type { ButtonProps as AriaButtonProps } from "react-aria-components";
import { Button as AriaButton } from "react-aria-components";
import { XIcon } from "../icons";
import { cx, definedProps } from "../utils";
import { baseClasses, hierarchyClasses } from "./styles";

export type CloseButtonSize = "lg" | "md" | "sm";

/**
 * Three standard close-button tiers across Comma:
 * - `lg`: 28×28 target, 20px XIcon — dialogs, drawers, panels, sidebars.
 * - `md`: 24×24 target, 16px XIcon — toasts, banners, compact cards, inline bars.
 * - `sm`: 20×20 target, 16px XIcon — tabs, search clear, filter chips.
 */
export const closeButtonSizeClasses: Record<CloseButtonSize, string> = {
  lg: "size-7 p-0 rounded-sm [--button-press-scale:0.94]",
  md: "size-6 p-0 rounded-sm [--button-press-scale:0.94]",
  sm: "size-5 p-0 rounded-xs [--button-press-scale:0.94]",
};

const closeButtonIconClasses: Record<CloseButtonSize, string> = {
  lg: "comma-icon-slot inline-flex size-4 shrink-0 items-center justify-center [&_svg]:size-full",
  md: "comma-icon-slot inline-flex size-3.5 shrink-0 items-center justify-center [&_svg]:size-full",
  sm: "comma-icon-slot inline-flex size-3.5 shrink-0 items-center justify-center [&_svg]:size-full",
};

export interface CloseButtonProps extends Omit<
  AriaButtonProps,
  "className" | "children"
> {
  size?: CloseButtonSize;
  className?: string;
  disabled?: boolean;
}

export const CloseButton = ({
  size = "lg",
  type = "button",
  className,
  isDisabled,
  disabled,
  ...rest
}: CloseButtonProps) => (
  <AriaButton
    type={type}
    {...definedProps({ isDisabled: isDisabled ?? disabled })}
    className={cx(
      baseClasses,
      hierarchyClasses["tertiary-gray"],
      closeButtonSizeClasses[size],
      "shrink-0 gap-0",
      className
    )}
    {...rest}
  >
    <span className="inline-flex shrink-0 items-center justify-center leading-none">
      <span className={closeButtonIconClasses[size]}>
        <XIcon aria-hidden="true" />
      </span>
    </span>
  </AriaButton>
);
