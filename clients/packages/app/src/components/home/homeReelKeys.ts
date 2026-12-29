import { isEditableTarget } from "@comma/ui/components/settings-shortcut";
import { useEffect, useRef } from "react";
import type { HomeReelAction } from "./HomeReel";

/** The keys of the card on screen, and the arrows to the ones beside it. */
export function useHomeReelKeys(
  open: boolean,
  actions: readonly HomeReelAction[],
  onStep: (by: -1 | 1) => void
) {
  // The keys act on what is on screen as it is drawn now.
  const latest = useRef({ actions, onStep });
  useEffect(() => {
    latest.current = { actions, onStep };
  });
  useEffect(() => {
    if (!open) return undefined;
    const act = (event: KeyboardEvent) => {
      if (event.metaKey || event.ctrlKey || event.altKey) return;
      if (event.defaultPrevented || isEditableTarget(event.target)) return;
      if (event.key === "ArrowRight" || event.key === "ArrowDown")
        latest.current.onStep(1);
      else if (event.key === "ArrowLeft" || event.key === "ArrowUp")
        latest.current.onStep(-1);
      else {
        const key = event.key.length === 1 ? event.key.toLowerCase() : event.key;
        const action = latest.current.actions.find(
          (candidate) =>
            !candidate.disabled &&
            (candidate.shortcut.length === 1
              ? candidate.shortcut.toLowerCase()
              : candidate.shortcut) === key
        );
        if (!action) return;
        action.onPress();
      }
      event.preventDefault();
    };
    window.addEventListener("keydown", act);
    return () => window.removeEventListener("keydown", act);
  }, [open]);
}
