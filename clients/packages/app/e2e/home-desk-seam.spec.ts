import { expect, test } from "@playwright/test";
import { installBrowserTestSession } from "../../../e2e/helpers/browser-auth";
import { startChatSmokeStub } from "../../../e2e/p0/chat-stub";

// The Home desk's decision deck is Home's trailing rail. Its seam folds it to
// the route's right edge, where Router Chat's column then sits in the centre of
// Home, and brings it back from there.
test("the Home deck folds from its seam and Router Chat centres", async ({ page }) => {
  const stub = await startChatSmokeStub({
    extraInlineTasks: [
      { id: "cnv_desk_seam_task", status: "in_progress", title: "Desk seam task" },
    ],
    includeTaskInInbox: true,
    taskStatus: "in_progress",
  });
  try {
    await page.setViewportSize({ width: 1440, height: 900 });
    await installBrowserTestSession(page, {
      apiBaseUrl: stub.baseUrl,
      email: "home-desk-seam@comma.local",
      token: "comma_sess_home_desk_seam",
    });
    await page.goto("/");
    const desk = page.getByTestId("home-first-principles");
    const deck = desk.getByTestId("home-tasks-rail");
    const handle = desk.getByTestId("home-tasks-rail-handle");
    await expect(deck).toHaveAttribute("data-folded", "false");
    await expect(handle).toHaveAttribute("aria-expanded", "true");

    // The fold spring marks the rail while it moves.
    const settled = () => expect(deck).not.toHaveAttribute("data-fold-moving");
    const geometry = () =>
      page.evaluate(() => {
        const [home, rail, seam, chat] = [
          ".comma-fp-desk",
          ".comma-fp-desk .comma-home-tasks-rail",
          ".comma-fp-desk .comma-home-tasks-rail-handle",
          ".comma-fp-chat-body .comma-chat-column",
        ].map((selector) => document.querySelector(selector)!.getBoundingClientRect());
        return {
          deckLeft: Math.round(rail!.left),
          seamLeft: Math.round(seam!.left),
          seamFromEdge: Math.round(home!.right - seam!.right),
          chatRight: Math.round(chat!.right),
          chatGapLeft: Math.round(chat!.left - home!.left),
          chatGapRight: Math.round(home!.right - chat!.right),
        };
      });

    // Open: Router Chat leads, the seam sits between it and the deck.
    const open = await geometry();
    expect(open.chatRight).toBeLessThanOrEqual(open.seamLeft);
    expect(open.seamLeft).toBeLessThanOrEqual(open.deckLeft);

    await handle.click();
    await expect(deck).toHaveAttribute("data-folded", "true");
    await expect(handle).toHaveAttribute("aria-expanded", "false");
    await settled();
    const folded = await geometry();
    expect(folded.seamFromEdge).toBeLessThanOrEqual(32);
    expect(Math.abs(folded.chatGapLeft - folded.chatGapRight)).toBeLessThanOrEqual(1);

    await handle.click();
    await expect(deck).toHaveAttribute("data-folded", "false");
    await settled();
    expect((await geometry()).seamLeft).toBe(open.seamLeft);
  } finally {
    await stub.close();
  }
});

// Entering the deck shows the seam's bar as a short hint. A press in the deck
// ends it there and then: the bar does not stay beside what the reader is
// using until its timer runs out.
test("a press in the deck ends the seam's entry hint", async ({ page }) => {
  const stub = await startChatSmokeStub();
  try {
    await page.setViewportSize({ width: 1440, height: 900 });
    await installBrowserTestSession(page, {
      apiBaseUrl: stub.baseUrl,
      email: "home-desk-hint@comma.local",
      token: "comma_sess_home_desk_hint",
    });
    await page.goto("/");
    const desk = page.getByTestId("home-first-principles");
    const deck = desk.getByTestId("home-tasks-rail");
    const handle = desk.getByTestId("home-tasks-rail-handle");
    const title = deck.getByRole("heading", { name: "To decide" });
    await expect(title).toBeVisible();
    // The hint's own timer must not be what hides it.
    await page.clock.install({ time: new Date("2026-12-03T00:00:00Z") });
    await page.clock.pauseAt(new Date("2026-12-03T00:01:00Z"));

    await page.mouse.move(20, 450);
    await expect(handle).not.toHaveAttribute("data-region-hint", "true");
    await deck.hover({ position: { x: 40, y: 120 } });
    await expect(handle).toHaveAttribute("data-region-hint", "true");
    await title.click();
    await expect(handle).toHaveAttribute("data-region-hint", "false");
    await page.clock.resume();
  } finally {
    await stub.close();
  }
});
