import { expect, type Locator, type Page } from "@playwright/test";

/**
 * Ensures Router Chat is visible and ready for interaction:
 * - On Home, Router Chat is embedded directly in the center column (no floating
 *   launcher), so this waits for its composer and returns the Content region.
 * - On other routes, opens the floating bottom-right Router window if collapsed,
 *   waits for its open transition to settle, and returns the Content region.
 */
export async function openFloatingRouter(page: Page): Promise<Locator> {
  const homeComposer = page
    .getByTestId("fp-router-hemisphere")
    .locator(".comma-chat-composer");
  const win = page.getByTestId("floating-router-window");
  const button = page.getByTestId("floating-router-button");
  await expect(homeComposer.or(button).or(win).first()).toBeVisible();
  if (await homeComposer.isVisible().catch(() => false)) {
    return page.getByRole("region", { name: "Content" });
  }
  const isOpen = (await win.getAttribute("data-open").catch(() => null)) === "true";
  if (!isOpen) {
    await expect(button).toBeVisible();
    await button.click();
  }
  await expect(win).toHaveAttribute("data-open", "true");
  await win.evaluate(async (element) => {
    // Flush style synchronously so newly started open CSS transitions are visible
    // to `getAnimations()` immediately after `data-open="true"`.
    void element.getBoundingClientRect();
    const animations = element
      .getAnimations()
      .filter((animation) => animation instanceof CSSTransition);
    await Promise.all(
      animations.map((animation) => animation.finished.catch(() => undefined))
    );
  });
  // The conversation mounts in a transition after the window frame paints.
  await expect(win.locator(".comma-chat-composer")).toBeVisible();
  return page.getByRole("region", { name: "Content" });
}
