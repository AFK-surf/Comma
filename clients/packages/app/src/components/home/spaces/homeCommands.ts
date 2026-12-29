import type { useCommaMessages } from "@comma/i18n/react";
import { setSidebarFolded } from "../../shell/sidebarPreferences";

/** What the left side does that is also asked for from elsewhere, by name. */
export const homeCommands = [
  "new-space",
  "new-widget",
  "edit-layout",
  "space-theme",
] as const;
export type HomeCommand = (typeof homeCommands)[number];

export const homeCommandTitle = (
  command: HomeCommand,
  messages: Pick<
    ReturnType<typeof useCommaMessages>,
    "home_space_new" | "home_widget_new" | "home_space_edit" | "home_space_theme_open"
  >,
  options?: { locale: "en" }
): string =>
  ({
    "new-space": messages.home_space_new,
    "new-widget": messages.home_widget_new,
    "edit-layout": messages.home_space_edit,
    "space-theme": messages.home_space_theme_open,
  })[command](undefined, options);

const listeners = new Set<(command: HomeCommand) => void>();
/** Asked for while Home is not there yet, kept until it is. */
let waiting: HomeCommand | undefined;

/** Does it on Home's left side, unfolded first, now or as soon as Home is there. */
export function requestHomeCommand(command: HomeCommand) {
  setSidebarFolded("home", false);
  if (listeners.size === 0) waiting = command;
  for (const listener of listeners) listener(command);
}

export function subscribeHomeCommand(listener: (command: HomeCommand) => void) {
  listeners.add(listener);
  if (waiting) {
    const command = waiting;
    waiting = undefined;
    listener(command);
  }
  return () => void listeners.delete(listener);
}
