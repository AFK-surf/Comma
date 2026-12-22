import { expect, type Locator, type Page } from "@playwright/test";

/** Wait for finite UI motion without waiting on a loading shimmer or caret. */
export async function waitForSettledMotion(locator: Locator): Promise<void> {
  await expect(locator).toBeVisible();
  // Let mount-time entry styles start their transitions before checking them.
  await locator.evaluate(
    () =>
      new Promise<void>((resolve) =>
        requestAnimationFrame(() => requestAnimationFrame(() => resolve()))
      )
  );
  await expect
    .poll(() =>
      locator.evaluate(
        (element) =>
          element
            .getAnimations({ subtree: true })
            .filter(
              (animation) =>
                (animation.pending || animation.playState === "running") &&
                animation.effect?.getComputedTiming().iterations !== Infinity
            ).length
      )
    )
    .toBe(0);
}

/**
 * Waits for active finite animations or CSS transitions while skipping targets
 * that are detached or display-locked inside `content-visibility: hidden`
 * (or `[data-comma-surface-paused="true"]`).
 *
 * When style changes inside a `content-visibility: hidden` subtree are flushed
 * by a forced layout query (such as Playwright's visibility checks), Chromium
 * creates `CSSTransition` instances in `document.getAnimations()` without
 * firing `transitionrun`/`transitionend`, and their `finished` promise never
 * resolves even after `currentTime > duration` and `playState === "finished"`.
 */
async function waitForActiveAnimations(
  page: Page,
  transitionsOnly: boolean
): Promise<void> {
  await page.evaluate(async (onlyTransitions) => {
    void document.documentElement.offsetHeight;
    const active = document.getAnimations().filter((animation) => {
      if (onlyTransitions && !(animation instanceof CSSTransition)) return false;
      if (animation.playState !== "running") return false;
      const effect = animation.effect;
      if (!(effect instanceof KeyframeEffect)) return false;
      if (effect.getComputedTiming().iterations === Infinity) return false;
      const target = effect.target;
      if (!target || !target.isConnected) return false;
      // Check the pause attribute before reading computed styles so paused
      // surfaces do not recalculate styles in display-locked subtrees.
      for (let current: Element | null = target; current; ) {
        if (current.getAttribute("data-comma-surface-paused") === "true") {
          return false;
        }
        if (current.parentElement) {
          current = current.parentElement;
        } else {
          const root = current.getRootNode();
          current = root instanceof ShadowRoot ? root.host : null;
        }
      }
      for (let current: Element | null = target; current; ) {
        if (getComputedStyle(current).contentVisibility === "hidden") {
          return false;
        }
        if (current.parentElement) {
          current = current.parentElement;
        } else {
          const root = current.getRootNode();
          current = root instanceof ShadowRoot ? root.host : null;
        }
      }
      return true;
    });
    await Promise.allSettled(active.map((animation) => animation.finished));
  }, transitionsOnly);
}

/**
 * Waits, on no timer, for the finite animations and transitions running now
 * to finish: the ones the last change started. Reading layout first starts
 * the transitions it asked for. Animations that start later (a shimmer's next
 * sweep) are not waited for; a page that keeps starting them never settles.
 * Detached targets and display-locked `content-visibility: hidden` subtrees
 * are skipped because Chromium never resolves their `finished` promises.
 */
export async function waitForFiniteAnimations(page: Page): Promise<void> {
  await waitForActiveAnimations(page, false);
}

/**
 * Waits, on no timer, for currently running CSS transitions on connected,
 * non-display-locked elements to settle. Transitions inside
 * `content-visibility: hidden` or `[data-comma-surface-paused="true"]`
 * subtrees are skipped because Chromium never resolves their `finished`
 * promises.
 */
export async function waitForVisibleTransitions(page: Page): Promise<void> {
  await waitForActiveAnimations(page, true);
}
