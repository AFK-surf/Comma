import { expect, type Locator, type Page } from "@playwright/test";

/**
 * Opens the floating bottom-right Router chat window if it is collapsed, waits
 * for its open morph transition to settle (so layout geometry and streaming
 * assertions never measure mid-scale frames), and returns the Content region.
 */
export async function openFloatingRouter(page: Page): Promise<Locator> {
  const win = page.getByTestId("floating-router-window");
  const isOpen = (await win.getAttribute("data-open").catch(() => null)) === "true";
  if (!isOpen) {
    const button = page.getByTestId("floating-router-button");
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
