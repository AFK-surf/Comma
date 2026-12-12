import { uiClock } from "../clock";

export * from "../../../../shared/tokens/motion";

export function afterAnimations(
  element: Element,
  fallbackMs: number,
  done: () => void
): () => void {
  let cancelled = false;
  if (!element.ownerDocument.timeline || typeof element.getAnimations !== "function") {
    return uiClock.after(fallbackMs, done);
  }
  const wait = () => {
    if (cancelled) return;
    const running = element
      .getAnimations({ subtree: true })
      .filter(
        (animation) =>
          (animation.pending || animation.playState === "running") &&
          animation.effect?.getComputedTiming().endTime !== Infinity
      );
    if (running.length === 0) {
      done();
      return;
    }
    void Promise.allSettled(running.map((animation) => animation.finished)).then(wait);
  };
  wait();
  return () => {
    cancelled = true;
  };
}
