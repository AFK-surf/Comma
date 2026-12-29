import { useSyncExternalStore } from "react";
import type { HomeWidgetRecord } from "./homeLayoutModel";

/**
 * What a composer writes in place of a message: a new widget, or words on one
 * that stands on Home. Home's left side and the composer beside it share it by
 * the layout's key; a composer elsewhere has a key of its own.
 */
export type WidgetFocus =
  | {
      readonly kind: "new";
      /** Asked for in the message being written: what it says goes along. */
      readonly takes?: boolean | undefined;
    }
  | {
      readonly kind: "reply";
      readonly title: string;
      readonly widget: Pick<HomeWidgetRecord, "id" | "kind" | "spaceId">;
    };

function keyed<Value>() {
  const values = new Map<string, Value>();
  const listeners = new Set<() => void>();
  const subscribe = (listener: () => void) => {
    listeners.add(listener);
    return () => void listeners.delete(listener);
  };
  return {
    write(key: string, value: Value | undefined) {
      if (values.get(key) === value) return;
      if (value === undefined) values.delete(key);
      else values.set(key, value);
      for (const listener of listeners) listener();
    },
    use(key: string) {
      const read = () => values.get(key);
      return useSyncExternalStore(subscribe, read, read);
    },
  };
}

const focuses = keyed<WidgetFocus>();
export const writeWidgetFocus = focuses.write;
export const useWidgetFocus = focuses.use;

/** The place over the composer where Home's left side draws what is written about. */
const docks = keyed<HTMLElement>();
export const writeWidgetDock = docks.write;
export const useWidgetDock = docks.use;
