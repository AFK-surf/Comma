import { expect, test, type Page } from "@playwright/test";
import {
  waitForFiniteAnimations,
  waitForVisibleTransitions,
} from "../../../e2e/helpers/motion";

async function setupDisplayLockedAndVisibleTransitions(page: Page): Promise<void> {
  await page.setContent(`<!doctype html>
    <style>
      .hidden-box {
        content-visibility: hidden;
      }
      .fade {
        opacity: 1;
        transition: opacity 80ms linear;
      }
      .fade.dim {
        opacity: 0;
      }
    </style>
    <div id="hidden-host">
      <div id="hidden-target" class="fade">hidden</div>
    </div>
    <div id="visible-target" class="fade">visible</div>
  `);

  // Commit the initial rendered state before hiding the container.
  await expect(page.locator("#hidden-target")).toHaveCSS("opacity", "1");
  await expect(page.locator("#visible-target")).toHaveCSS("opacity", "1");

  const hiddenTransition = await page.evaluate(() => {
    const hiddenHost = document.getElementById("hidden-host")!;
    const hiddenTarget = document.getElementById("hidden-target")!;
    const visibleTarget = document.getElementById("visible-target")!;
    hiddenHost.classList.add("hidden-box");
    hiddenTarget.classList.add("dim");
    // Forced layout inside a content-visibility: hidden subtree causes Chromium
    // to create a CSSTransition whose finished promise never resolves.
    void hiddenTarget.getBoundingClientRect();
    visibleTarget.classList.add("dim");
    void visibleTarget.getBoundingClientRect();
    const animation = document
      .getAnimations()
      .find(
        (item) =>
          item instanceof CSSTransition &&
          item.effect instanceof KeyframeEffect &&
          item.effect.target === hiddenTarget
      );
    return animation ? { playState: animation.playState } : null;
  });
  expect(hiddenTransition).toEqual({ playState: "running" });
}

for (const [name, wait] of [
  ["waitForVisibleTransitions", waitForVisibleTransitions],
  ["waitForFiniteAnimations", waitForFiniteAnimations],
] as const) {
  test(`${name} skips hidden content-visibility transitions and settles visible ones`, async ({
    page,
    browserName,
  }) => {
    test.skip(
      browserName !== "chromium",
      "Reproduces Chromium's display-lock CSSTransition.finished hang"
    );
    await setupDisplayLockedAndVisibleTransitions(page);
    await wait(page);
    // Read opacity synchronously so Playwright does not auto-retry past an early return.
    const visibleOpacity = await page.evaluate(
      () => getComputedStyle(document.getElementById("visible-target")!).opacity
    );
    expect(visibleOpacity).toBe("0");
  });
}
