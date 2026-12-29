import { uiClock, type CancelUiTimer } from "@comma/ui/clock";
import { useSyncExternalStore } from "react";

const minute = 60_000;

/** One clock for all who show a time: they turn together, on one timer. */
const listeners = new Set<() => void>();
let now: number | undefined;
let cancel: CancelUiTimer | undefined;

const wait = () => {
  cancel = uiClock.after(minute - (uiClock.now() % minute), () => {
    now = uiClock.now();
    wait();
    for (const listener of listeners) listener();
  });
};
const subscribe = (listener: () => void) => {
  listeners.add(listener);
  if (listeners.size === 1) wait();
  return () => {
    listeners.delete(listener);
    if (listeners.size > 0) return;
    cancel?.();
    cancel = undefined;
  };
};
/** The minute told last; with nobody to tell, the one it is. */
const read = () => {
  const { size } = listeners;
  const time = uiClock.now();
  if (
    now === undefined ||
    (size === 0 && Math.floor(time / minute) !== Math.floor(now / minute))
  )
    now = time;
  return now;
};

/** The time, told again as each minute turns. */
export const useMinute = (): number => useSyncExternalStore(subscribe, read, read);
