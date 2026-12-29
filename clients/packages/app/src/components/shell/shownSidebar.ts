import { useSyncExternalStore } from "react";

/** The sidebar of the page the window shows, for the window bar's button. */
export interface ShownSidebar {
  /** The sidebar's element id. */
  controls: string;
  /** What the sidebar holds, by name. */
  label: string;
  shown: boolean;
  /** The canvas needs all the room there is: the sidebar has nothing to come back into. */
  crowded: boolean;
  toggle: () => void;
}

let current: ShownSidebar | null = null;
const listeners = new Set<() => void>();

function set(next: ShownSidebar | null) {
  if (current === next) return;
  current = next;
  for (const listener of listeners) listener();
}

export const publishShownSidebar = (sidebar: ShownSidebar) => set(sidebar);

/** The page leaves; the page that takes its place may have published its own already. */
export function retractShownSidebar(controls: string) {
  if (current?.controls === controls) set(null);
}

/** Folds the shown page's sidebar or brings it back, where there is one and room for it. */
export function toggleShownSidebar() {
  if (current && !current.crowded) current.toggle();
}

export const readShownSidebar = () => current;

/** Hears of another sidebar, and of each change of the one there is. */
export function subscribeShownSidebar(listener: () => void) {
  listeners.add(listener);
  return () => void listeners.delete(listener);
}

/** Null on a page that has no sidebar. */
export const useShownSidebar = () =>
  useSyncExternalStore(subscribeShownSidebar, readShownSidebar, () => null);
