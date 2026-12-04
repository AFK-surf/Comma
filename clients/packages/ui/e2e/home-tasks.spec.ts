import { expect, test, type Page } from "@playwright/test";
import { installVirtualTime } from "../../../e2e/helpers/virtual-time";

const story = "/iframe.html?id=app-components-home-tasks--default&viewMode=story";

/** Whether a running card is gliding on its settle motion. */
function runningCardGliding() {
  return [
    ...document.querySelectorAll(
      '[data-group="in_progress"] [data-slot="task-card-reorder-item"]'
    ),
  ].some((slot) =>
    slot.firstElementChild
      ?.getAnimations()
      .some((animation) => animation.playState === "running")
  );
}

/**
 * How far the pixels along each running progress line's edges stray from the
 * card ground under it, in the largest channel difference. The glyphs are left
 * out: only the line's top and bottom edge rows past its words, and its right
 * edge column, are read.
 */
async function progressLineEdgeInk(page: Page): Promise<number[]> {
  const shot = (await page.screenshot()).toString("base64");
  return page.evaluate(async (png) => {
    const image = new Image();
    image.src = `data:image/png;base64,${png}`;
    await image.decode();
    const canvas = new OffscreenCanvas(image.width, image.height);
    const context = canvas.getContext("2d")!;
    context.drawImage(image, 0, 0);
    const { data } = context.getImageData(0, 0, image.width, image.height);
    const scale = image.width / window.innerWidth;
    const pixel = (x: number, y: number) => {
      const index = (y * image.width + x) * 4;
      return [data[index]!, data[index + 1]!, data[index + 2]!];
    };
    return [...document.querySelectorAll<HTMLElement>(".comma-shiny-text")].map(
      (line) => {
        const box = line.getBoundingClientRect();
        const words = document.createRange();
        words.selectNodeContents(line);
        const textRight = words.getBoundingClientRect().right;
        const ground = pixel(
          Math.round((textRight + 8) * scale),
          Math.round((box.bottom + 5) * scale)
        );
        let ink = 0;
        const read = (x: number, y: number) => {
          const [r, g, b] = pixel(x, y);
          ink = Math.max(
            ink,
            Math.abs(r! - ground[0]!),
            Math.abs(g! - ground[1]!),
            Math.abs(b! - ground[2]!)
          );
        };
        const right = Math.floor(box.right * scale);
        for (const edge of [box.top * scale, box.bottom * scale])
          for (let y = Math.floor(edge) - 1; y <= Math.floor(edge) + 1; y++)
            for (let x = Math.ceil((textRight + 4) * scale); x <= right - 2; x++)
              read(x, y);
        for (let x = right - 1; x <= right + 1; x++)
          for (let y = Math.ceil(box.top * scale) + 1; y < box.bottom * scale - 1; y++)
            read(x, y);
        return ink;
      }
    );
  }, shot);
}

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

test.describe("at 125% display scaling", () => {
  // A whole CSS pixel is not a whole device pixel here, so a card on a
  // transform sits between device pixels.
  test.use({ deviceScaleFactor: 1.25 });

  test("a moving card draws its progress line without a hairline along the edges", async ({
    page,
  }) => {
    const time = await installVirtualTime(page);
    await page.goto(story);

    const running = page.locator(
      '[data-testid="home-tasks-group"][data-group="in_progress"]'
    );
    const cards = running.getByTestId("home-task-card");
    await expect(cards).toHaveCount(2);
    await page.evaluate(async () => {
      await document.fonts.ready;
    });
    // The story's play function clicks a review card. Its pointer events run on
    // the test clock and would end a drag that starts before they are done.
    await time.advanceUntil(
      () =>
        document.activeElement?.getAttribute("aria-label") ===
        "Start on refraction UI library"
    );
    await time.advanceFrames(10);
    for (const ink of await progressLineEdgeInk(page)) expect(ink).toBeLessThan(16);

    const first = await cards.nth(0).boundingBox();
    const second = await cards.nth(1).boundingBox();
    if (!first || !second) throw new Error("cards are not laid out");

    // Carry the second card over the first card's middle: the first card makes
    // room, and the held card leans by fractions of a pixel as the hand drifts.
    const grabX = second.x + 60;
    await page.mouse.move(grabX, second.y + second.height / 2);
    await page.mouse.down();
    for (const drift of [1, 2, 3, 5, 8]) {
      await page.mouse.move(grabX + drift, first.y + first.height / 2 + drift, {
        steps: 4,
      });
      await time.advanceUntil(() => {
        const [made, held] = document.querySelectorAll<HTMLElement>(
          '[data-group="in_progress"] [data-slot="task-card-reorder-item"]'
        );
        const room = made?.firstElementChild;
        return (
          held?.dataset.dragging === "true" &&
          room &&
          getComputedStyle(room).transform !== "none" &&
          room.getAnimations().length === 0
        );
      });
      for (const ink of await progressLineEdgeInk(page)) expect(ink).toBeLessThan(16);
    }

    // Dropped, both cards glide into their slots from where they were drawn.
    await page.mouse.up();
    await time.advanceUntil(runningCardGliding);
    while (await page.evaluate(runningCardGliding)) {
      for (const ink of await progressLineEdgeInk(page)) expect(ink).toBeLessThan(16);
      await time.advanceFrames(1);
    }
  });
});
