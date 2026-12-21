import type { ButtonHierarchy, ButtonSize } from "./types";

export const baseClasses =
  "inline-flex items-center justify-center gap-1 font-medium " +
  "focus:outline-none disabled:cursor-not-allowed whitespace-nowrap";

export const hierarchyClasses: Record<ButtonHierarchy, string> = {
  primary:
    "comma-btn-surface-primary bg-button-primary-bg text-button-primary-fg border border-button-primary-border " +
    "hover:bg-button-primary-bg-hover hover:border-button-primary-border-hover " +
    "focus-visible:shadow-focus-brand-shadow-xs " +
    "disabled:bg-disabled disabled:border-secondary disabled:text-disabled disabled:shadow-none disabled:bg-none",
  "primary-gray":
    "comma-btn-surface-primary bg-fg-primary text-[color:var(--color-bg-primary)] border border-transparent " +
    "hover:bg-[color:color-mix(in_oklab,var(--color-fg-primary)_86%,var(--color-bg-primary))] " +
    "focus-visible:shadow-focus-gray-shadow-xs " +
    "disabled:bg-disabled disabled:border-secondary disabled:text-disabled disabled:shadow-none disabled:bg-none",
  "secondary-color":
    "comma-btn-surface-secondary bg-button-secondary-color-bg text-button-secondary-color-fg border border-button-secondary-color-border " +
    "hover:bg-button-secondary-color-bg-hover hover:text-button-secondary-color-fg-hover hover:border-button-secondary-color-border-hover " +
    "focus-visible:shadow-focus-brand-shadow-xs " +
    "disabled:bg-disabled disabled:border-secondary disabled:text-disabled disabled:shadow-none",
  "secondary-gray":
    "comma-btn-surface-secondary bg-button-secondary-bg text-button-secondary-fg border border-button-secondary-border " +
    "hover:bg-secondary hover:text-primary " +
    "focus-visible:shadow-focus-gray-shadow-xs " +
    "disabled:bg-disabled disabled:border-secondary disabled:text-disabled disabled:shadow-none",
  "tertiary-color":
    "bg-transparent text-button-tertiary-color-fg border border-transparent " +
    "hover:bg-button-tertiary-color-bg-hover hover:text-button-tertiary-color-fg-hover " +
    "focus-visible:shadow-focus-brand " +
    "disabled:text-disabled",
  "tertiary-gray":
    "bg-transparent text-button-tertiary-fg border border-transparent " +
    "[--comma-button-hover-bg:var(--color-button-tertiary-bg-hover)] [--comma-button-hover-fg:var(--color-button-tertiary-fg-hover)] " +
    "hover:bg-[var(--comma-button-hover-bg)] hover:text-[var(--comma-button-hover-fg)] " +
    "focus-visible:shadow-focus-gray " +
    "disabled:text-disabled",
  "link-color":
    "bg-transparent text-button-tertiary-color-fg border-0 shadow-none p-0 h-auto " +
    "hover:text-button-tertiary-color-fg-hover " +
    "focus-visible:shadow-focus-brand " +
    "disabled:text-disabled",
  "link-gray":
    "bg-transparent text-button-tertiary-fg border-0 shadow-none p-0 h-auto " +
    "hover:text-button-tertiary-fg-hover " +
    "focus-visible:shadow-focus-gray " +
    "disabled:text-disabled",
  destructive:
    "comma-btn-surface-primary bg-button-primary-error-bg text-button-primary-error-fg border border-button-primary-error-border " +
    "hover:bg-button-primary-error-bg-hover hover:border-button-primary-error-border-hover " +
    "focus-visible:shadow-focus-error-shadow-xs " +
    "disabled:bg-error-200 disabled:border-error-200 disabled:text-white/70 disabled:shadow-none disabled:bg-none",
};

export const sizeClasses: Record<ButtonSize, string> = {
  small: "h-6 px-2 text-xs rounded-md",
  medium: "h-7 px-2.5 text-xs rounded-md",
  normal: "h-8 px-3 text-sm rounded-md",
  large: "h-9 px-3.5 text-sm rounded-md",
};

/**
 * Optical horizontal padding compensation when a button pairs text with a
 * leading or trailing icon. Icons carry ~2px of internal viewBox inset per
 * side, so trimming 2px on the icon side keeps left and right visual margins
 * balanced (6 / 8 / 10 / 12px).
 */
export const leadingIconPaddingClasses: Record<ButtonSize, string> = {
  small: "ps-1.5",
  medium: "ps-2",
  normal: "ps-2.5",
  large: "ps-3",
};

export const trailingIconPaddingClasses: Record<ButtonSize, string> = {
  small: "pe-1.5",
  medium: "pe-2",
  normal: "pe-2.5",
  large: "pe-3",
};

export const iconOnlySizeClasses: Record<ButtonSize, string> = {
  small: "h-6 w-6 p-0 rounded-sm",
  medium: "h-7 w-7 p-0 rounded-sm",
  normal: "h-8 w-8 p-0 rounded-sm",
  large: "h-9 w-9 p-0 rounded-sm",
};

export const linkSizeClasses: Record<ButtonSize, string> = {
  small: "text-xs",
  medium: "text-xs",
  normal: "text-sm",
  large: "text-sm",
};

/** Status indicator shown before button label when `dotLeading` is set. */
export const dotSizeClasses: Record<ButtonSize, string> = {
  small: "size-1.5",
  medium: "size-1.5",
  normal: "size-2",
  large: "size-2",
};

/** Icon slot scales with button size; child SVGs fill the slot. */
export const iconSlotClasses: Record<ButtonSize, string> = {
  small:
    "comma-icon-slot inline-flex size-[14px] shrink-0 items-center justify-center [&_svg]:size-full",
  medium:
    "comma-icon-slot inline-flex size-[14px] shrink-0 items-center justify-center [&_svg]:size-full",
  normal:
    "comma-icon-slot inline-flex size-4 shrink-0 items-center justify-center [&_svg]:size-full",
  large:
    "comma-icon-slot inline-flex size-4 shrink-0 items-center justify-center [&_svg]:size-full",
};
