import { expect, test } from "@playwright/test";
import { installBrowserTestSession } from "../../../e2e/helpers/browser-auth";
import { startChatSmokeStub } from "../../../e2e/p0/chat-stub";
import { chatSmokeTaskConversation } from "../../../e2e/p0/chat-stub-records";

const reply = "The pricing page now leads with the yearly plan.";

// A needs_review Task docks in Router Chat's bar above the composer (not in the
// right-hand decision deck) and opens in the chat sidebar beside Home, leaving
// the deck in place and the open-page button free to click.
test("a review Task docks above Home's composer and opens in the chat sidebar beside the deck", async ({
  page,
}) => {
  const stub = await startChatSmokeStub({
    includeTaskInInbox: true,
    taskAssistantMessages: [reply],
    taskStatus: "ready_for_review",
  });
  try {
    await page.setViewportSize({ width: 1440, height: 900 });
    await installBrowserTestSession(page, {
      apiBaseUrl: stub.baseUrl,
      email: "home-desk-sidebar@comma.local",
      token: "comma_sess_home_desk_sidebar",
    });
    await page.goto("/");
    const desk = page.getByTestId("home-first-principles");
    const dock = desk.getByTestId("chat-task-panel");
    const reviewItem = dock.getByTestId(
      `chat-task-item-${chatSmokeTaskConversation.id}`
    );
    await expect(reviewItem).toBeVisible();
    await expect(desk.locator('[data-testid^="fp-card-task:"]')).toHaveCount(0);

    await reviewItem
      .getByRole("button", { name: `Open task: ${chatSmokeTaskConversation.title}` })
      .click();

    const sidebar = page.getByTestId("chat-sidebar");
    await expect(sidebar.getByText(reply, { exact: true })).toBeVisible();
    await expect(sidebar.getByTestId("task-review-banner")).toHaveCount(0);
    const openPage = sidebar.getByTestId("chat-open-page");
    await expect(openPage).toBeVisible();
    // The deck did not give way to the Task.
    await expect(desk.getByTestId("fp-deck-hemisphere")).toBeVisible();

    // Wait for the sidebar transition to settle, then verify nothing covers openPage.
    await openPage.click({ trial: true });
    const reachable = await openPage.evaluate((element) => {
      const rect = element.getBoundingClientRect();
      const hit = document.elementFromPoint(
        rect.left + rect.width / 2,
        rect.top + rect.height / 2
      );
      return element === hit || element.contains(hit);
    });
    expect(reachable).toBe(true);
  } finally {
    await stub.close();
  }
});
