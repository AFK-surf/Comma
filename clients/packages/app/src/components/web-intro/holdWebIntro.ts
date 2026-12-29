import { useLayoutEffect, useSyncExternalStore } from "react";

/** Who works now where the introduction card lies (WebIntroCard.tsx). */
const holds = new Set<symbol>();
const listeners = new Set<() => void>();
const tell = () => {
  for (const listener of listeners) listener();
};
const subscribe = (listener: () => void) => {
  listeners.add(listener);
  return () => void listeners.delete(listener);
};
const isHeld = () => holds.size > 0;

/** While `held`, the web's introduction stands aside; then it comes back where it was. */
export function useHoldWebIntro(held: boolean) {
  useLayoutEffect(() => {
    if (!held) return undefined;
    const hold = Symbol("web-intro");
    holds.add(hold);
    tell();
    return () => {
      holds.delete(hold);
      tell();
    };
  }, [held]);
}

export const useWebIntroHeld = () => useSyncExternalStore(subscribe, isHeld, isHeld);
