import { expect, test, useFixture } from "./support/page";
import { fixtureMount } from "./support/fixture";
import { stepUntilSettled } from "./support/virtual-time";

useFixture(
  fixtureMount(new URL("./fixtures/ai-activity/src/main.tsx", import.meta.url))
);
const fixtureUrl = "http://fixture.test/";

test("AI activity keeps keyboard focus visible and collapsed details inert", async ({
  page,
}) => {
  await page.goto(fixtureUrl);
  await page.waitForFunction(() => Boolean(window.aiActivityFixture));

  const fixture = page.getByTestId("ai-activity-fixture");
  const activity = fixture.locator('[data-slot="ai-activity"]').first();
  const disclosure = activity.getByRole("button", { name: "Thinking" });
  const text = activity.locator(".comma-ai-activity-text");
  const panelShell = activity.locator(".comma-ai-activity-panel-shell");
  const summaryShell = activity.locator(".comma-ai-activity-summary-shell");

  await expect(disclosure).toBeVisible();
  await expect(text.locator(".comma-ai-activity-text-layer")).toHaveCount(1);
  const shimmer = text.locator('[data-shimmer="true"]');
  await expect(shimmer).toHaveText("Thinking");
  const initialShimmerTime = await shimmer.evaluate((element) => {
    const animation = element
      .getAnimations({ subtree: true })
      .find((candidate) => candidate.effect instanceof KeyframeEffect);
    return {
      currentTime: Number(animation?.currentTime ?? 0),
      playState: animation?.playState,
    };
  });
  expect(initialShimmerTime.playState).toBe("running");
  // Observe animation progress instead of assuming a frame paints within 50 ms.
  await expect
    .poll(() =>
      shimmer.evaluate((element) =>
        Number(
          element
            .getAnimations({ subtree: true })
            .find((candidate) => candidate.effect instanceof KeyframeEffect)
            ?.currentTime ?? 0
        )
      )
    )
    .toBeGreaterThan(initialShimmerTime.currentTime);
  await expect(panelShell).toHaveAttribute("inert", "");

  await page.keyboard.press("Tab");
  await expect(disclosure).toBeFocused();
  await expect(disclosure).toHaveAttribute("data-focus-visible", "true");
  await expect
    .poll(() => summaryShell.evaluate((element) => getComputedStyle(element).boxShadow))
    .not.toBe("none");

  await page.keyboard.press("Enter");
  await expect(disclosure).toHaveAttribute("aria-expanded", "true");
  await expect(panelShell).not.toHaveAttribute("inert", "");

  await page.keyboard.press("Tab");
  const worker = activity.getByRole("button", { name: "Worker, working" });
  await expect(worker).toBeFocused();
  await expect(page.getByRole("tooltip")).toContainText(
    "Compress 1.mp4 and report back."
  );

  await page.evaluate(() => window.aiActivityFixture?.finish());

  const completedDisclosure = fixture.getByRole("button", {
    name: "Worked for 17 seconds",
  });
  await expect(completedDisclosure).toHaveAttribute("aria-expanded", "false");
  await expect(completedDisclosure).toBeFocused();
  await expect(panelShell).toHaveAttribute("inert", "");
  await expect
    .poll(() =>
      panelShell
        .locator(".collapse-content-wrapper")
        .evaluate((element) => getComputedStyle(element).filter)
    )
    .toBe("none");
  await expect(
    fixture.getByRole("heading", { name: "Compression complete" })
  ).toBeVisible();
  await expect(fixture.locator("code")).toHaveText("1-compressed.mp4");
  const fontSizes = await fixture.evaluate((element) => ({
    activity: getComputedStyle(element.querySelector(".comma-ai-activity")!).fontSize,
    markdown: getComputedStyle(element.querySelector(".markdown-renderer")!).fontSize,
  }));
  expect(fontSizes.activity).toBe(fontSizes.markdown);

  await page.keyboard.press("Tab");
  await expect(page.getByTestId("after-activity")).toBeFocused();
});

test("AI activity reveals Thought history downward from the summary edge", async ({
  page,
}) => {
  await page.goto(fixtureUrl);
  await page.waitForFunction(() => Boolean(window.aiActivityFixture));
  await page.evaluate(() => document.fonts.ready);

  const activity = page.getByTestId("origin-activity");
  const disclosure = activity.getByRole("button", {
    name: "Thought for 7 seconds",
  });

  const samples = await disclosure.evaluate(async (triggerElement) => {
    if (!(triggerElement instanceof HTMLElement)) {
      throw new Error("Thought disclosure is not an HTML element.");
    }
    const activityRoot = triggerElement.closest<HTMLElement>(
      '[data-slot="ai-activity"]'
    );
    const summary = activityRoot?.querySelector<HTMLElement>(
      ".comma-ai-activity-summary-shell"
    );
    const shell = activityRoot?.querySelector<HTMLElement>(
      ".comma-ai-activity-panel-shell"
    );
    const wrapper = activityRoot?.querySelector<HTMLElement>(
      ".collapse-content-wrapper"
    );
    const content = activityRoot?.querySelector<HTMLElement>(".collapse-content");
    const firstRow = activityRoot?.querySelector<HTMLElement>(
      ".comma-ai-activity-event"
    );
    if (!activityRoot || !summary || !shell || !wrapper || !content || !firstRow) {
      throw new Error("Thought disclosure geometry is unavailable.");
    }

    const frames: Array<{
      contentClipPath: string;
      contentFilter: string;
      contentLeft: number;
      contentTop: number;
      contentTransform: string;
      contentWidth: number;
      firstRowBottom: number;
      firstRowTop: number;
      shellBottom: number;
      shellClipPath: string;
      shellHeight: number;
      shellOverflow: string;
      shellTop: number;
      summaryBottom: number;
      wrapperClipPath: string;
      wrapperFilter: string;
      wrapperOpacity: number;
      wrapperTransform: string;
    }> = [];
    const recordFrame = () => {
      const summaryRect = summary.getBoundingClientRect();
      const shellRect = shell.getBoundingClientRect();
      const contentRect = content.getBoundingClientRect();
      const firstRowRect = firstRow.getBoundingClientRect();
      const wrapperStyle = getComputedStyle(wrapper);
      const contentStyle = getComputedStyle(content);
      const shellStyle = getComputedStyle(shell);
      frames.push({
        contentClipPath: contentStyle.clipPath,
        contentFilter: contentStyle.filter,
        contentLeft: contentRect.left,
        contentTop: contentRect.top,
        contentTransform: contentStyle.transform,
        contentWidth: contentRect.width,
        firstRowBottom: firstRowRect.bottom,
        firstRowTop: firstRowRect.top,
        shellBottom: shellRect.bottom,
        shellClipPath: shellStyle.clipPath,
        shellHeight: shellRect.height,
        shellOverflow: shellStyle.overflow,
        shellTop: shellRect.top,
        summaryBottom: summaryRect.bottom,
        wrapperClipPath: wrapperStyle.clipPath,
        wrapperFilter: wrapperStyle.filter,
        wrapperOpacity: Number.parseFloat(wrapperStyle.opacity),
        wrapperTransform: wrapperStyle.transform,
      });
    };

    recordFrame();
    triggerElement.click();
    const startedAt = performance.now();
    await stepUntilSettled(
      new Promise<void>((resolveFrames) => {
        const sampleFrame = () => {
          recordFrame();
          if (performance.now() - startedAt >= 320) {
            resolveFrames();
            return;
          }
          requestAnimationFrame(sampleFrame);
        };
        requestAnimationFrame(sampleFrame);
      })
    );
    return frames;
  });

  expect(samples.length).toBeGreaterThan(2);
  const initial = samples[0]!;
  const final = samples.at(-1)!;
  expect(final.shellHeight).toBeGreaterThan(initial.shellHeight);

  for (const [index, sample] of samples.entries()) {
    expect(sample.shellTop, `shell top at frame ${index}`).toBeCloseTo(
      initial.shellTop,
      1
    );
    expect(sample.summaryBottom, `summary bottom at frame ${index}`).toBeCloseTo(
      initial.summaryBottom,
      1
    );
    expect(sample.shellTop, `summary edge at frame ${index}`).toBeCloseTo(
      sample.summaryBottom,
      1
    );
    expect(sample.contentTop, `content top at frame ${index}`).toBeCloseTo(
      initial.contentTop,
      1
    );
    expect(sample.contentLeft, `content left at frame ${index}`).toBeCloseTo(
      initial.contentLeft,
      1
    );
    expect(sample.contentWidth, `content width at frame ${index}`).toBeCloseTo(
      initial.contentWidth,
      1
    );
    expect(sample.wrapperOpacity, `wrapper opacity at frame ${index}`).toBe(1);
    expect(sample.wrapperTransform, `wrapper transform at frame ${index}`).toBe("none");
    expect(sample.wrapperFilter, `wrapper filter at frame ${index}`).toBe("none");
    expect(sample.wrapperClipPath, `wrapper clip path at frame ${index}`).toBe("none");
    expect(sample.contentTransform, `content transform at frame ${index}`).toBe("none");
    expect(sample.contentFilter, `content filter at frame ${index}`).toBe("none");
    expect(sample.contentClipPath, `content clip path at frame ${index}`).toBe("none");
    expect(sample.shellClipPath, `shell clip path at frame ${index}`).toBe("none");
    expect(sample.shellOverflow, `shell overflow at frame ${index}`).toBe("clip");
    if (index > 0) {
      expect(
        sample.shellBottom,
        `shell bottom must move downward at frame ${index}`
      ).toBeGreaterThanOrEqual(samples[index - 1]!.shellBottom - 0.1);
    }

    const visibleFirstRowHeight = Math.max(
      0,
      Math.min(sample.shellBottom, sample.firstRowBottom) -
        Math.max(sample.shellTop, sample.firstRowTop)
    );
    if (visibleFirstRowHeight > 0) {
      expect(
        Math.max(sample.shellTop, sample.firstRowTop),
        `first visible row starts at its block-start at frame ${index}`
      ).toBeCloseTo(sample.firstRowTop, 1);
    }
  }

  await expect(disclosure).toHaveAttribute("aria-expanded", "true");
});

test("AI activity shows eight history rows before scrolling", async ({ page }) => {
  await page.goto(fixtureUrl);

  const history = page.getByTestId("long-history");
  const viewport = history.locator('[data-slot="scroll-area-viewport"]');
  const rows = history.locator(".comma-ai-activity-event");

  await expect(rows).toHaveCount(9);
  await expect(viewport).toBeVisible();

  for (const rootFontSize of [14.4, 16, 17.6]) {
    await page.evaluate((fontSize) => {
      document.documentElement.style.fontSize = `${fontSize}px`;
    }, rootFontSize);

    const geometry = await viewport.evaluate((element) => {
      const firstRow = element.querySelector<HTMLElement>(".comma-ai-activity-event");
      const list = element.querySelector<HTMLElement>(".comma-ai-activity-events");
      const listStyles = getComputedStyle(list!);

      return {
        clientHeight: element.clientHeight,
        expectedHeight:
          Number.parseFloat(getComputedStyle(firstRow!).lineHeight) * 8 +
          Number.parseFloat(listStyles.rowGap) * 7,
        scrollHeight: element.scrollHeight,
      };
    });

    expect(geometry.clientHeight).toBeCloseTo(geometry.expectedHeight, 0);
    expect(geometry.scrollHeight).toBeGreaterThan(geometry.clientHeight);
  }
});

// This screenshot comparison uses the macOS glyph rasterizer.
test("failed activity card wears the chat notice frame at every copy length", async ({
  page,
}) => {
  await page.goto(fixtureUrl);
  await page.waitForFunction(() => Boolean(window.aiActivityFixture));
  await page.evaluate(() => document.fonts.ready);

  const readCard = (testId: string) =>
    page
      .getByTestId(testId)
      .locator(".comma-ai-activity-summary-shell")
      .evaluate((shell) => {
        const column = shell.closest<HTMLElement>(
          '[data-testid="failed-card-fixture"]'
        );
        const icon = shell.querySelector<SVGElement>(".comma-chat-notice-card-icon");
        const copy = shell.querySelector<HTMLElement>(":scope > span");
        if (!column || !icon || !copy) {
          throw new Error("Failed card geometry is unavailable.");
        }
        const style = getComputedStyle(shell);
        const shellRect = shell.getBoundingClientRect();
        const iconRect = icon.getBoundingClientRect();
        const copyRect = copy.getBoundingClientRect();
        return {
          borderRadius: style.borderStartStartRadius,
          columnWidth: column.getBoundingClientRect().width,
          copyLines: Math.round(copyRect.height / Number.parseFloat(style.lineHeight)),
          height: shellRect.height,
          // Positive when the icon sits below the centre of the copy's first line.
          iconToFirstLine:
            (iconRect.top + iconRect.bottom) / 2 -
            (copyRect.top + Number.parseFloat(style.lineHeight) / 2),
          // Positive when the copy sits below the card's own centre line.
          copyCentreOffset:
            (copyRect.top + copyRect.bottom) / 2 -
            (shellRect.top + shellRect.bottom) / 2,
          iconCopyInlineGap: copyRect.left - iconRect.right,
          iconSize: iconRect.height,
          itemGap: Number.parseFloat(style.columnGap),
          width: shellRect.width,
        };
      });

  // Short copy: the card is the notice frame the send-failure row wears — the
  // full column at the 44px single-line height, not a chip around the words.
  const short = await readCard("failed-short-activity");
  expect(short.copyLines).toBe(1);
  expect(short.height).toBeCloseTo(44, 1);
  expect(short.width).toBeCloseTo(short.columnWidth, 1);
  expect(short.borderRadius).toBe("12px");
  expect(short.iconSize).toBeCloseTo(16, 1);
  expect(short.iconToFirstLine).toBeCloseTo(0, 1);
  expect(short.copyCentreOffset).toBeCloseTo(0, 1);
  expect(short.itemGap).toBeCloseTo(12, 1);

  // Copy that still fits the 744px chat column keeps the card identical: the
  // frame is set by the row, never by how much the activity had to say.
  const medium = await readCard("failed-medium-activity");
  expect(medium.columnWidth).toBeCloseTo(744, 1);
  expect(medium.copyLines).toBe(1);
  expect(medium.height).toBeCloseTo(short.height, 1);
  expect(medium.width).toBeCloseTo(medium.columnWidth, 1);

  // Only copy wider than the column wraps, and it wraps inside the card: the
  // card grows in height and still never exceeds the column.
  const oversized = await readCard("failed-oversized-activity");
  expect(oversized.copyLines).toBeGreaterThan(1);
  expect(oversized.width).toBeCloseTo(oversized.columnWidth, 1);
  expect(oversized.height).toBeGreaterThan(short.height);
  // The icon keeps its gap and stays on the copy's first line, as it does in the
  // send-failure row. If the shell itself wrapped, the copy would drop below
  // the icon and both invariants would fail.
  expect(oversized.iconCopyInlineGap).toBeCloseTo(oversized.itemGap, 1);
  expect(oversized.iconToFirstLine).toBeCloseTo(0, 1);
  expect(oversized.copyCentreOffset).toBeCloseTo(0, 1);
});
