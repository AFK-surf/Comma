import type { ReactNode } from "react";

/** A getter reads the current language while the notification is mounted. */
export type ToastText = string | (() => string);

export type ToastVariant = "single" | "description" | "action";

export type ToastIntent = "info" | "success" | "warning" | "error";

/**
 * A glyph that names what the toast is about, shown in place of the intent's
 * own. It keeps the intent's color, so an error still reads as an error.
 */
export type ToastGlyph = "gauge";

export interface ToastAction {
  label: ToastText;
  onPress?: () => void;
  hierarchy?: "secondary-gray" | "tertiary-gray";
}

export interface ToastProps {
  title: ToastText;
  description?: ToastText;
  variant?: ToastVariant;
  intent?: ToastIntent;
  icon?: ToastGlyph;
  /** In place of the status icon: whom the toast is about, as their 20px avatar. */
  leading?: ReactNode;
  onClose?: () => void;
  actions?: ToastAction[];
  className?: string;
  /** Stable hook for tests; rendered as `data-testid` on the toast shell. */
  testId?: string;
}
