import { expect, test } from "@playwright/test";

const story = "/iframe.html?id=app-components-home-tasks--default&viewMode=story";

test("the board shows every group at once and a header folds its own group", async ({
  page,
}) => {
  await page.goto(story);

  const groups = page.getByTestId("home-tasks-group");
  await expect(groups).toHaveCount(4);
  const running = page.locator(
    '[data-testid="home-tasks-group"][data-group="in_progress"]'
  );
  const review = page.locator(
    '[data-testid="home-tasks-group"][data-group="needs_review"]'
  );
  await expect(running.getByTestId("home-task-card")).toHaveCount(2);
  await expect(review.getByTestId("home-task-card")).toHaveCount(2);

  const header = running.getByRole("button", { expanded: true });
  await header.click();
  await expect(running.getByRole("button", { expanded: false })).toBeVisible();
  await expect(running.getByTestId("home-task-card")).toHaveCount(0);
  await expect(review.getByTestId("home-task-card")).toHaveCount(2);

  await running.getByRole("button", { expanded: false }).click();
  await expect(running.getByTestId("home-task-card")).toHaveCount(2);
});

test("home board cards reorder by drag with the same well and settle", async ({
  page,
}) => {
  await page.goto(story);

  const running = page.locator(
    '[data-testid="home-tasks-group"][data-group="in_progress"]'
  );
  const cards = running.getByTestId("home-task-card");
  await expect(cards).toHaveCount(2);
  await expect(cards.first()).toContainText(
    "Summarizing recent OpenAI's update and create a HTML"
  );

  const first = await cards.nth(0).boundingBox();
  const second = await cards.nth(1).boundingBox();
  if (!first || !second) throw new Error("cards are not laid out");

  // Drag the first card past the second card's middle.
  await page.mouse.move(first.x + 60, first.y + 20);
  await page.mouse.down();
  await page.mouse.move(first.x + 60, second.y + second.height / 2 + 24, {
    steps: 10,
  });

  // Same gesture grammar as the board: the origin paints itself as the well
  // and the neighbour slides over it.
  const slots = running.locator('[data-slot="task-card-reorder-item"]');
  await expect(slots.nth(0)).toHaveAttribute("data-dragging", "true");
  await expect(slots.nth(0)).toHaveClass(/bg-quaternary/);
  await expect(slots.nth(1).locator(":scope > div")).not.toHaveCSS("transform", "none");

  await page.mouse.up();
  await expect(cards.first()).toContainText("Implement UI library to Comma repo");
  await expect(cards.nth(1)).toContainText(
    "Summarizing recent OpenAI's update and create a HTML"
  );
});
