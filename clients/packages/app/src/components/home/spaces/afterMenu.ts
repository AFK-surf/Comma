import { useCallback, useEffect, useRef } from "react";

/**
 * Does what was chosen in a menu once the menu is closed. Until then all but the
 * menu is out of reach of the keyboard, so a field shown by it cannot take focus.
 */
export function useAfterMenu(isOpen: boolean) {
  const chosen = useRef<() => void>(undefined);
  useEffect(() => {
    if (isOpen) return;
    const run = chosen.current;
    chosen.current = undefined;
    run?.();
  }, [isOpen]);
  return useCallback((run: () => void) => {
    chosen.current = run;
  }, []);
}
