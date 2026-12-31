import { useCommaLocale } from "@comma/i18n/react";
import type { ToastText } from "./types";

export function resolveToastText(text: ToastText) {
  return typeof text === "function" ? text() : text;
}

// Subscribe inside the mounted content. Language changes must never publish a
// new notification, reset its timer, or recreate a dismissed one.
export function useToastText(title: ToastText, description?: ToastText) {
  useCommaLocale();
  return {
    title: resolveToastText(title),
    description: description === undefined ? undefined : resolveToastText(description),
  };
}
