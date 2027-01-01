import { expect, test, type Page, useFixture } from "./support/page";
import { fixtureMount } from "./support/fixture";
import {
  stepUntilSettled,
  testClock,
  withVirtualTime,
  type VirtualTime,
} from "./support/virtual-time";
import { virtualFrameMs } from "../helpers/virtual-time";

useFixture(
  fixtureMount(new URL("./fixtures/markdown-stream/src/main.tsx", import.meta.url)),
  // The highlighter (its languages and themes), math and diagram renderers
  // load before the tests.
  {
    // Highlighting runs in the page, not a worker each page would load.
    pageInit: () => {
      Reflect.deleteProperty(window, "Worker");
    },
    warmUp: [
      async (page) => {
        await page.goto("http://fixture.test/");
        await setMarkdownScenario(page, "final");
        const product = page.getByTestId("conversation-markdown-fixture");
        await product.locator(".markdown-stream-code-body").scrollIntoViewIfNeeded();
        await expect(product.locator(".markdown-stream-mermaid-svg svg")).toBeVisible();
        await expect(
          product.locator(".markdown-stream-code-body .shiki .line > span").first()
        ).toBeVisible();
        await setMarkdownTheme(page, "Light mode");
        await setMarkdownTheme(page, "Dark mode");
        await setMarkdownContent(page, "```ts\nconst warm = 1\n```", true);
      },
    ],
  }
);
const fixtureUrl = "http://fixture.test/";

// The sent turn makes the route's transcript overflow by less than the latest turn's
// reserve. Whether the thread scrolls is decided as the
// message launches, from the layout it lands in; deciding it mid-flight, from the
// growing slot, added the reserve after landing and moved the message up a second time.
// The transcript is measured first, so the overflow is the same whatever height the
// fonts give it.
test("scrolling up during send still loads older history", async ({ page }) => {
  await page.goto(
    `${fixtureUrl}?extendedHistory&fixture=delayed-activity-outgoing-route-fixture`
  );
  const fixture = page.getByTestId("delayed-activity-outgoing-route-fixture");
  await fixture.evaluate((root) =>
    Object.assign((root as HTMLElement).style, {
      position: "fixed",
      top: "0",
      left: "0",
      margin: "0",
      height: "720px",
      width: "960px",
    })
  );
  await fixture.getByRole("textbox").fill("111");
  const thread = fixture.locator(".comma-chat-thread");
  const hidden = Number(await thread.getAttribute("data-comma-hidden-older-count"));
  expect(hidden).toBeGreaterThan(0);
  await fixture.getByRole("button", { name: "Send message", exact: true }).click();
  const flying = fixture.locator('[data-outgoing-presentation="flying"]');
  await expect(flying).toHaveCount(1);
  await fixture.evaluate((root) => {
    for (const animation of root.getAnimations({ subtree: true })) animation.pause();
  });
  const viewport = fixture.locator('[data-slot="scroll-area-viewport"]').first();
  await viewport.hover();
  const scrollDistance = await viewport.evaluate((element) => element.scrollHeight);
  await page.mouse.wheel(0, -scrollDistance);
  await expect
    .poll(async () =>
      Number(await thread.getAttribute("data-comma-hidden-older-count"))
    )
    .toBeLessThan(hidden);
  await expect(flying).toHaveCount(1);
});

test("a reader who scrolled up during a send stays there when a reply lands with the message", async ({
  page,
}) => {
  // The transcript first overflows while the sent message flies (its history
  // arrives then), so whether it scrolls is decided as the message lands. A
  // reply in that same render must not take a reader who left the tail back
  // to it (COMMA-269): it shows in the unseen pill.
  await page.goto(`${fixtureUrl}?fixture=outgoing-user-motion-fixture`);
  const fixture = page.getByTestId("outgoing-user-motion-fixture");
  await fixture.evaluate((root) =>
    Object.assign((root as HTMLElement).style, {
      position: "fixed",
      top: "0",
      left: "0",
      margin: "0",
      height: "480px",
      width: "960px",
    })
  );
  await page.evaluate(() => window.markdownStreamFixture!.setOutgoingUserText("111"));
  await expect(fixture.getByTestId("outgoing-user-composer")).toHaveAttribute(
    "data-empty",
    "false"
  );
  await page.evaluate(() => {
    window.markdownStreamFixture!.replyWhenOutgoingUserLands();
    window.markdownStreamFixture!.startOutgoingUser();
  });
  const flying = fixture.locator('[data-outgoing-presentation="flying"]');
  await expect(flying).toHaveCount(1);
  // The reader's steps below take no time of the flight.
  await fixture.evaluate((root) => {
    for (const animation of root.getAnimations({ subtree: true })) animation.pause();
  });
  await page.evaluate(() =>
    window.markdownStreamFixture!.setOutgoingHistoryEnabled(true)
  );
  const viewport = fixture.locator('[data-slot="scroll-area-viewport"]').first();
  const thread = fixture.locator(".comma-chat-thread");
  await expect(thread).toHaveAttribute("data-comma-hidden-older-count", "1");
  // The pointer stays over the transcript's margin: a row that scrolls under a
  // still pointer shows its actions at a moment the browser chooses.
  await viewport.hover({ position: { x: 40, y: 200 } });
  await page.mouse.wheel(
    0,
    -(await viewport.evaluate((element) => element.scrollHeight))
  );
  // Reaching the top mounts the older turn above it.
  await expect(thread).toHaveAttribute("data-comma-hidden-older-count", "0");
  // The frame after the mount settles where the older turn leaves the reader.
  await testClock().advanceFrames(2);
  await expect(flying).toHaveCount(1);
  const readTop = () => viewport.evaluate((element) => Math.round(element.scrollTop));
  const leftAt = await readTop();

  await fixture.evaluate((root) => {
    for (const animation of root.getAnimations({ subtree: true })) animation.play();
  });
  await expect(viewport.locator('[data-message-id="outgoing-user-reply"]')).toHaveCount(
    1
  );
  await expect(flying).toHaveCount(0);
  // Past the interaction settle, where a following thread goes back to its tail.
  await testClock().advance(1_400);

  expect(await readTop()).toBe(leftAt);
  await expect(fixture.locator(".comma-chat-new-pill")).toBeVisible();
});

test("a message opened at the tail unfolds downward from where the reader is", async ({
  page,
}) => {
  // The reader went to the tail (End), which pins following to the bottom.
  // Opening the clamped message above must not push its start up off screen.
  await page.goto(`${fixtureUrl}?fixture=outgoing-user-motion-fixture`);
  const fixture = page.getByTestId("outgoing-user-motion-fixture");
  await fixture.evaluate((root) =>
    Object.assign((root as HTMLElement).style, {
      position: "fixed",
      top: "0",
      left: "0",
      margin: "0",
      height: "640px",
      width: "960px",
    })
  );
  await page.evaluate((text) => {
    window.markdownStreamFixture!.setOutgoingUserText(text);
    window.markdownStreamFixture!.replyWhenOutgoingUserLands();
    window.markdownStreamFixture!.startOutgoingUser();
  }, tallOutgoingUserText);
  const viewport = fixture.locator('[data-slot="scroll-area-viewport"]').first();
  await expect(viewport.locator('[data-message-id="outgoing-user-reply"]')).toHaveCount(
    1
  );
  await expect(fixture.locator('[data-outgoing-presentation="flying"]')).toHaveCount(0);
  const bubble = viewport.locator(".comma-chat-user-bubble").last();
  await expect(bubble).toHaveAttribute("data-overflowing", "true");

  await viewport.focus();
  await page.keyboard.press("End");
  await testClock().advanceFrames(2);
  const readBubbleTop = () =>
    bubble.evaluate((element) => Math.round(element.getBoundingClientRect().top));
  const topBefore = await readBubbleTop();

  await bubble.getByRole("button", { name: "Show more" }).click();
  await expect(bubble).toHaveAttribute("data-expanded", "true");
  await testClock().advance(1_400);

  expect(await readBubbleTop()).toBe(topBefore);
  await expect(bubble.getByRole("button", { name: "Show less" })).toBeVisible();
});

test("history fills a resized viewport without a new message", async ({ page }) => {
  await page.goto(
    `${fixtureUrl}?extendedHistory&fixture=delayed-activity-outgoing-route-fixture`
  );
  const fixture = page.getByTestId("delayed-activity-outgoing-route-fixture");
  const thread = fixture.locator(".comma-chat-thread");
  await expect(thread.locator("article[data-message-id]").last()).toBeVisible();
  const hidden = Number(await thread.getAttribute("data-comma-hidden-older-count"));
  expect(hidden).toBeGreaterThan(0);
  await fixture.evaluate((root) => {
    (root as HTMLElement).style.height = "6000px";
  });
  await expect
    .poll(async () =>
      Number(await thread.getAttribute("data-comma-hidden-older-count"))
    )
    .toBeLessThan(hidden);
});

test("history fills a resized viewport after the outgoing flight ends", async ({
  page,
}) => {
  await page.goto(
    `${fixtureUrl}?extendedHistory&fixture=delayed-activity-outgoing-route-fixture`
  );
  const fixture = page.getByTestId("delayed-activity-outgoing-route-fixture");
  await fixture.evaluate((root) =>
    Object.assign((root as HTMLElement).style, {
      position: "fixed",
      top: "0",
      left: "0",
      margin: "0",
      height: "720px",
      width: "960px",
    })
  );
  await fixture.getByRole("textbox").fill("111");
  await fixture.getByRole("button", { name: "Send message", exact: true }).click();
  const flying = fixture.locator('[data-outgoing-presentation="flying"]');
  await expect(flying).toHaveCount(1);
  const thread = fixture.locator(".comma-chat-thread");
  const hidden = Number(await thread.getAttribute("data-comma-hidden-older-count"));
  expect(hidden).toBeGreaterThan(0);
  await fixture.evaluate((root) => {
    (root as HTMLElement).style.height = "6000px";
  });
  await expect(flying).toHaveCount(0);
  await expect
    .poll(async () =>
      Number(await thread.getAttribute("data-comma-hidden-older-count"))
    )
    .toBeLessThan(hidden);
});

test("conversation timestamps mark minute intervals above their first user message", async ({
  page,
}) => {
  await page.goto(`${fixtureUrl}?fixture=conversation-timestamp-fixture`);

  const fixture = page.getByTestId("conversation-timestamp-fixture");
  const column = fixture.locator(".comma-chat-column");
  const timestamps = fixture.locator(".comma-chat-conversation-timestamp");
  const firstTimestamp = fixture.getByTestId(
    "chat-conversation-time-timestamp-user-start"
  );

  await expect(timestamps).toHaveCount(2);
  await expect(firstTimestamp).toContainText(/^Today /);
  await expect(
    fixture.getByTestId("chat-conversation-time-timestamp-user-within")
  ).toHaveCount(0);

  const geometry = await fixture.evaluate((root) => {
    const columnElement = root.querySelector<HTMLElement>(".comma-chat-column");
    const firstUser = root.querySelector<HTMLElement>(
      '[data-message-id="timestamp-user-start"]'
    );
    const firstTime = root.querySelector<HTMLElement>(
      '[data-testid="chat-conversation-time-timestamp-user-start"]'
    );
    const secondUser = root.querySelector<HTMLElement>(
      '[data-message-id="timestamp-user-next"]'
    );
    const secondTime = root.querySelector<HTMLElement>(
      '[data-testid="chat-conversation-time-timestamp-user-next"]'
    );
    if (!columnElement || !firstUser || !firstTime || !secondUser || !secondTime) {
      throw new Error("Expected timestamp fixture geometry.");
    }

    const columnBox = columnElement.getBoundingClientRect();
    const firstTimeBox = firstTime.getBoundingClientRect();
    const turnStyles = getComputedStyle(firstUser.parentElement!);
    return {
      centerDelta: Math.abs(
        firstTimeBox.left +
          firstTimeBox.width / 2 -
          (columnBox.left + columnBox.width / 2)
      ),
      columnGap: turnStyles.columnGap,
      firstPrecedesUser: firstTime.nextElementSibling === firstUser,
      rowGap: turnStyles.rowGap,
      secondPrecedesUser: secondTime.nextElementSibling === secondUser,
      timestampToUser: Math.round(
        firstUser.getBoundingClientRect().top - firstTimeBox.bottom
      ),
    };
  });

  expect(geometry.centerDelta).toBeLessThanOrEqual(1);
  expect(geometry.columnGap).toBe("20px");
  expect(geometry.firstPrecedesUser).toBe(true);
  // The turn's rows share its own 8px rhythm; the timestamp labels the turn
  // rather than being one of its rows, so it keeps the wider 16px separation.
  expect(geometry.rowGap).toBe("8px");
  expect(geometry.timestampToUser).toBe(16);
  expect(geometry.secondPrecedesUser).toBe(true);
  await expect(firstTimestamp).toHaveCSS("text-align", "center");
  await expect(column).toBeVisible();
});

test("a sent user bubble keeps one morph owner and survives an immediate ACK", async ({
  page,
}) => {
  await page.goto(`${fixtureUrl}?fixture=outgoing-user-motion-fixture`);
  const fixture = page.getByTestId("outgoing-user-motion-fixture");
  await fixture.scrollIntoViewIfNeeded();

  const motion = await captureOutgoingUserMotion(page, "full");
  expect(motion.ackPreservedDestination).toBe(true);
  expect(motion.animationIdentityPreserved).toBe(true);
  expect(motion.observerBubbleIdentityPreserved).toBe(true);
  expect(motion.keyframeZeroOffset).toBe(0);
  expect(motion.observerAnimationCurrentTime).toBeLessThanOrEqual(1);
  expect(motion.destinationVisibleAfterFlight).toBe(true);
  expect(motion.maximumBubbleCount).toBe(1);
  expect(motion.maximumRenderedTextCopies).toBe(1);
  expect(motion.visibleBubbleIdentityPreserved).toBe(true);
  expect(motion.flightUsedTopLayer).toBe(true);
  expect(motion.popoverMode).toBe("manual");
  expect(motion.animationDurations).toHaveLength(1);
  expect(motion.animationDurations[0]).toBeGreaterThan(850);
  expect(motion.animationDurations[0]).toBeLessThan(950);
  // The shape travels and morphs; its material changes on the plane behind it.
  expect(motion.animatedProperties).toEqual(["clipPath", "transform"]);
  expect(motion.materialProperties).toEqual(["backgroundColor"]);
  expect(motion.filters).toEqual(["none"]);
  expect(motion.bubbleOverflow).toEqual(["visible", "visible"]);
  expect(motion.frames.length).toBeGreaterThan(4);

  const last = motion.frames.at(-1)!;
  const verticalTravel = motion.sourceSurface.bottom - motion.destinationFrame.bottom;
  const horizontalTravel = Math.abs(
    motion.destinationFrame.right - motion.sourceSurface.right
  );
  expect(verticalTravel).toBeGreaterThan(180);
  expect(horizontalTravel).toBeGreaterThan(10);
  expect(
    Math.abs(motion.keyframeZeroFrame.bottom - motion.sourceSurface.bottom)
  ).toBeLessThan(verticalTravel * 0.1);
  expect(
    Math.abs(motion.keyframeZeroFrame.right - motion.sourceSurface.right)
  ).toBeLessThan(8);
  expect(Math.abs(last.bubbleBottom - motion.destinationFrame.bottom)).toBeLessThan(1);
  expect(Math.abs(last.bubbleRight - motion.destinationFrame.right)).toBeLessThan(1);
  expect(motion.handoffEdgeDelta).toBeLessThanOrEqual(1);
  // Position and width rebound independently of the uniform whole-bubble pulse.
  expect(
    Math.min(...motion.frames.map((frame) => frame.bubbleBottom))
  ).toBeGreaterThanOrEqual(motion.destinationFrame.bottom - 8);
  expect(
    motion.frames.every(
      (frame) =>
        Math.abs(
          frame.bubbleHeight / frame.bubbleScale - motion.destinationFrame.height
        ) < 1
    )
  ).toBe(true);

  expect(motion.composerIdentityPreserved).toBe(true);
  expect(motion.composerReadyAfterSend).toBe(true);
  expect(motion.composerEmptyAfterSend).toBe(true);
  expect(motion.composerInputEnabledAfterSend).toBe(true);
  expect(Math.abs(motion.composerBefore.left - motion.composerAfter.left)).toBeLessThan(
    0.1
  );
  expect(Math.abs(motion.composerBefore.top - motion.composerAfter.top)).toBeLessThan(
    0.1
  );
  expect(
    Math.abs(motion.composerBefore.width - motion.composerAfter.width)
  ).toBeLessThan(0.1);
  expect(
    Math.abs(motion.composerBefore.height - motion.composerAfter.height)
  ).toBeLessThan(0.1);
});

test("long mixed-script user text stays inside its bubble throughout send and settlement", async ({
  page,
}) => {
  await page.goto(`${fixtureUrl}?fixture=outgoing-user-motion-fixture`);
  const fixture = page.getByTestId("outgoing-user-motion-fixture");
  await fixture.scrollIntoViewIfNeeded();
  await page.waitForFunction(() => Boolean(window.markdownStreamFixture));
  await page.evaluate((text) => {
    window.markdownStreamFixture?.setOutgoingUserText(text);
  }, longOutgoingUserText);

  const motion = await captureOutgoingUserMotion(page, "full");

  expect.soft(motion.maximumFlightCopyOverflowX).toBeLessThanOrEqual(1);
  expect.soft(motion.maximumFlightCopyOverflowY).toBeLessThanOrEqual(1);
  expect.soft(motion.settledCopyOverflowX).toBeLessThanOrEqual(1);
  expect.soft(motion.settledCopyOverflowY).toBeLessThanOrEqual(1);
  expect.soft(motion.settledTextOverflowLeft).toBeLessThanOrEqual(1);
  expect.soft(motion.settledTextOverflowRight).toBeLessThanOrEqual(1);
  expect.soft(motion.settledTextOverflowTop).toBeLessThanOrEqual(1);
  expect.soft(motion.settledTextOverflowBottom).toBeLessThanOrEqual(1);
  expect.soft(motion.settledBubbleOverflowLeft).toBeLessThanOrEqual(1);
  expect.soft(motion.settledBubbleOverflowRight).toBeLessThanOrEqual(1);
});

test("a delayed Participant status preserves the route anchor and 480px bubble handoff", async ({
  page,
}) => {
  test.setTimeout(30_000);
  await page.goto(`${fixtureUrl}?fixture=delayed-activity-outgoing-route-fixture`);
  await page
    .getByTestId("delayed-activity-outgoing-route-fixture")
    .scrollIntoViewIfNeeded();

  const capture = await captureDelayedOutgoingActivityHandoff(page);
  const violations: string[] = [];
  if (!capture.initialActivityAbsent) {
    violations.push("Activity existed before send");
  }
  if (!capture.preSendOverflowed || !capture.preSendAtBottom) {
    violations.push(
      `history was not overflowed and bottom-aligned before send (scrollTop=${capture.preSendScrollTop}, scrollHeight=${capture.preSendScrollHeight}, viewport=${capture.preSendViewportHeight})`
    );
  }
  if (capture.activityAppearedBefore800Ms) {
    violations.push("Activity appeared before the owning 800ms delay window");
  }
  if (!capture.activityAppeared) {
    violations.push("Activity never appeared");
  }
  if (
    capture.activityAppearedAtMs === null ||
    capture.activityAppearedAtMs < 800 ||
    capture.activityAppearedAtMs > 1_200
  ) {
    violations.push(
      `Activity delay ${capture.activityAppearedAtMs ?? "missing"}ms was outside 800–1200ms`
    );
  }
  if (capture.observedAfterActivityMs < 500) {
    violations.push(
      `only observed ${capture.observedAfterActivityMs}ms after Activity appeared`
    );
  }
  if (!capture.animationStarted || capture.animationEndedAtMs === null) {
    violations.push("the outgoing spring start/end was not observed");
  }
  if (!capture.bubbleIdentityPreserved) {
    violations.push("the user bubble DOM owner changed");
  }
  if (!capture.slotIdentityPreserved) {
    violations.push("the user bubble slot DOM owner changed");
  }
  if (!capture.turnAnchorIdentityPreserved) {
    violations.push("the user turn anchor DOM owner changed");
  }
  if (!capture.participantStatusAfterMessages) {
    violations.push("Participant status was not after the pending message");
  }
  if (
    capture.participantIds.some(
      (participantId) => participantId !== "delayed-activity-route-participant"
    )
  ) {
    violations.push("Participant status did not retain its exact participant id");
  }
  if (capture.maximumBubbleCount !== 1) {
    violations.push(`rendered ${capture.maximumBubbleCount} user bubbles`);
  }
  if (capture.collapsedBubbleHeight < 479 || capture.collapsedBubbleHeight > 481) {
    violations.push(
      `readable summary height was ${capture.collapsedBubbleHeight}px instead of 480px`
    );
  }
  // Compare the painted edges. Compositor translation can retarget a flight
  // without changing the layout origin captured at launch.
  const handoffDelta =
    capture.lastFlyingToSettledSampleDelta ?? Number.POSITIVE_INFINITY;
  if (handoffDelta > 1) {
    violations.push(`spring-to-settled handoff moved ${handoffDelta}px`);
  }
  if (capture.postAnimationTopRange > 1) {
    violations.push(`settled bubble top relocated ${capture.postAnimationTopRange}px`);
  }
  if (capture.postAnimationBottomRange > 1) {
    violations.push(
      `settled bubble bottom relocated ${capture.postAnimationBottomRange}px`
    );
  }
  if (capture.longestStationaryAwayMs > 100) {
    violations.push(
      `bubble stayed stationary away from its final rect for ${capture.longestStationaryAwayMs}ms`
    );
  }

  const diagnosticSummary = {
    ...capture,
    samples: `${capture.samples.length} frames attached as JSON`,
  };
  expect(
    violations,
    `route delayed Activity phase data:\n${JSON.stringify(diagnosticSummary, null, 2)}`
  ).toEqual([]);
});

test("a rapid normal send followed by tall text keeps one spring owner and one collapsed destination", async ({
  page,
}) => {
  await page.goto(`${fixtureUrl}?fixture=outgoing-user-motion-fixture`);
  await page.getByTestId("outgoing-user-motion-fixture").scrollIntoViewIfNeeded();

  const rapid = await captureRapidNormalThenCollapsedOutgoing(page);

  expect(rapid.firstBubbleIdentityPreserved).toBe(true);
  expect(rapid.firstAnimationIdentityPreserved).toBe(true);
  expect(rapid.firstDestinationVisibleAfterFlight).toBe(true);
  expect(rapid.secondArticleCount).toBe(1);
  expect(rapid.secondBubbleCount).toBe(1);
  expect(rapid.secondCollapsed).toBe(true);
  expect(rapid.secondCollapsedHeight).toBeGreaterThanOrEqual(479);
  expect(rapid.secondCollapsedHeight).toBeLessThanOrEqual(481);
  expect(rapid.secondTextLength).toBe(Array.from(tallOutgoingUserText).length);
  expect(rapid.maximumFlyingBubbleCount).toBe(2);
  expect(rapid.maximumBubbleMultiplicity).toBe(1);
  expect(rapid.maximumRenderedBubbleTextCharacters).toBe(
    Array.from(rapidNormalOutgoingUserText).length +
      Array.from(tallOutgoingUserText).length
  );
  expect(rapid.secondBubbleStarted).toBe(true);
  expect(rapid.secondBubbleMaximumHeight).toBeGreaterThanOrEqual(479);
  expect(rapid.secondBubbleMaximumHeight).toBeLessThanOrEqual(483);
  expect(rapid.secondBubbleMaximumKeyframeCount).toBeLessThanOrEqual(192);
  expect(rapid.secondDestinationIdentityPreserved).toBe(true);
  expect(
    rapid.agentFeedbackVisible,
    `feedback geometry samples: ${JSON.stringify(rapid.feedbackGeometrySamples)}`
  ).toBe(true);
  expect(rapid.feedbackReadinessFrames).toBeLessThanOrEqual(3);
});

test("a late send failure does not restart or jump the outgoing spring", async ({
  page,
}) => {
  await page.goto(`${fixtureUrl}?fixture=outgoing-user-motion-fixture`);
  await page.getByTestId("outgoing-user-motion-fixture").scrollIntoViewIfNeeded();

  const handoff = await captureFailedOutgoingHandoff(page);

  expect(handoff.failureRendered).toBe(true);
  expect(handoff.destinationIdentityPreserved).toBe(true);
  expect(handoff.articleIdentityPreserved).toBe(true);
  expect(handoff.bubbleIdentityPreserved).toBe(true);
  expect(handoff.animationIdentityPreserved).toBe(true);
  expect(handoff.animationTimesMonotonic).toBe(true);
  expect.soft(handoff.visibleBubbleIdentityPreserved).toBe(true);
  expect.soft(handoff.animationRestartCount).toBe(0);
  expect.soft(handoff.maximumBubbleCount).toBe(1);
  expect.soft(handoff.maximumRenderedTextCopies).toBe(1);
  expect.soft(handoff.failedDestinationGeometryDelta).toBeLessThanOrEqual(1);
  expect.soft(handoff.failureBoundaryJump).toBeLessThanOrEqual(8);
  expect.soft(handoff.maximumPostFailureFrameJump).toBeLessThanOrEqual(8);
  expect.soft(handoff.handoffEdgeDelta).toBeLessThanOrEqual(1);
});

test("ConversationView keeps its spring owner when a plain send Promise rejects", async ({
  page,
}) => {
  await page.goto(`${fixtureUrl}?fixture=conversation-view-rejected-send-fixture`);
  const fixture = page.getByTestId("conversation-view-rejected-send-fixture");
  await fixture.scrollIntoViewIfNeeded();

  const handoff = await captureConversationViewRejectedSendHandoff(page);

  expect(handoff.observerReadyBeforeReject).toBe(true);
  expect(handoff.preFailureSampleCount).toBeGreaterThan(1);
  expect(handoff.deferredRejectTriggered).toBe(true);
  expect(handoff.failureRendered).toBe(true);
  expect(handoff.failureAnimationTime).toBeGreaterThanOrEqual(150);
  expect(handoff.failureAnimationTime).toBeLessThanOrEqual(300);
  expect(handoff.bubbleFlyingAtFailure).toBe(true);
  expect(handoff.bubbleFramesAfterFailure).toBeGreaterThan(5);
  expect(handoff.animationIdentityPreserved).toBe(true);
  expect(handoff.animationTimesMonotonic).toBe(true);
  expect(handoff.animationRestartCount).toBe(0);
  expect(handoff.articleIdentityPreserved).toBe(true);
  expect(handoff.bubbleIdentityPreserved).toBe(true);
  expect(handoff.maximumBubbleCount).toBe(1);
  expect(handoff.maximumRenderedTextCopies).toBe(1);
  expect.soft(handoff.visibleBubbleIdentityPreserved).toBe(true);
  expect.soft(handoff.failedBubbleGeometryDelta).toBeLessThanOrEqual(1);
  expect
    .soft(handoff.failureBoundaryJump)
    .toBeLessThanOrEqual(handoff.maximumExpectedFailureBoundaryJump);
  expect(handoff.handoffReachedNaturalEnd).toBe(true);
  expect.soft(handoff.handoffEdgeDelta).toBeLessThanOrEqual(1);
});

test("a compact new turn follows the available scroll range as its draft grows", async ({
  page,
}) => {
  await page.goto(`${fixtureUrl}?fixture=conversation-turn-fixture`);
  const fixture = page.getByTestId("conversation-turn-fixture");
  const viewport = fixture.locator('[data-slot="scroll-area-viewport"]');
  const currentUser = fixture.locator('[data-message-id="turn-user"]');

  await setConversationStage(page, "sent");
  await expect(currentUser).toBeVisible();
  const turnTopInset = await fixture
    .locator(".comma-chat-thread")
    .evaluate((thread) =>
      Number.parseFloat(
        getComputedStyle(thread).getPropertyValue("--comma-chat-thread-top-inset")
      )
    );
  expect(turnTopInset).toBeGreaterThan(0);
  const latestTurn = fixture.getByTestId("chat-latest-turn");
  await expect(latestTurn).toHaveCSS("min-height", "200px");
  await expect(latestTurn).toHaveCSS("padding-bottom", "48px");
  await expect
    .poll(() =>
      viewport.evaluate((element) =>
        Math.abs(element.scrollHeight - element.clientHeight - element.scrollTop)
      )
    )
    .toBeLessThanOrEqual(1);
  const sentUserOffset = await verticalOffset(viewport, currentUser);
  // A short turn cannot reach the top without restoring the removed
  // viewport-sized blank reserve. Longer drafts can reach the top normally.
  expect(sentUserOffset).toBeGreaterThan(turnTopInset);

  await setConversationStage(page, "draft");
  const draft = fixture.getByTestId("chat-assistant-draft");
  await expect(draft).toContainText("Streaming reply is growing in place.");
  await draft.evaluate((element) => {
    element.setAttribute("data-assistant-surface-identity", "preserved");
    element
      .querySelector(".markdown-stream")
      ?.setAttribute("data-assistant-markdown-identity", "preserved");
  });
  await expect
    .poll(async () =>
      Math.abs((await verticalOffset(viewport, currentUser)) - sentUserOffset)
    )
    .toBeLessThanOrEqual(0.01);

  // The grown draft must catch up within 250 ms of page time: the blur queue
  // hurries a large backlog instead of revealing it at its usual pace. Count
  // page time on the virtual clock, frame by frame, so a busy machine cannot
  // stretch it.
  const streamedReveal = await withVirtualTime(async (time) => {
    await page.evaluate(() =>
      window.markdownStreamFixture?.setConversationStage("draft-grown")
    );
    const read = () =>
      page.evaluate(() => {
        const response = document.querySelector(
          '[data-testid="conversation-turn-fixture"] [data-testid="chat-assistant-draft"]'
        );
        return {
          activeGlyphs:
            response?.querySelectorAll(".markdown-stream-char-enter").length ?? -1,
          text: response?.textContent ?? "",
        };
      });
    let frames = 0;
    let reveal = await read();
    while (!reveal.text.includes("Draft growth complete.") && frames < 30) {
      await time.advanceFrames(1);
      frames += 1;
      reveal = await read();
    }
    const pageMs = frames * virtualFrameMs;
    // Timers the page set meanwhile fall due before real time returns; the
    // virtual clock drops what is still pending when it is released.
    await time.advance(1_000);
    return { ...reveal, pageMs };
  });
  expect(streamedReveal.text).toContain("Draft growth complete.");
  expect(streamedReveal.pageMs).toBeLessThan(250);
  expect(streamedReveal.activeGlyphs).toBeGreaterThanOrEqual(0);
  // The 32-character tail may look behind by at most 64 characters to avoid
  // splitting a word, so the animated DOM remains bounded at 96 glyphs.
  expect(streamedReveal.activeGlyphs).toBeLessThanOrEqual(96);
  await expect(draft).toContainText("Draft growth complete.");
  await expect(draft).toHaveAttribute("data-assistant-surface-identity", "preserved");
  await expect(draft.locator(".markdown-stream")).toHaveAttribute(
    "data-assistant-markdown-identity",
    "preserved"
  );
  await expect
    .poll(async () =>
      Math.abs((await verticalOffset(viewport, currentUser)) - turnTopInset)
    )
    .toBeLessThanOrEqual(1);

  const preservedResponse = fixture.locator(
    '[data-assistant-surface-identity="preserved"]'
  );
  await setConversationStage(page, "final");
  await expect(fixture.getByTestId("chat-assistant-draft")).toHaveCount(0);
  await expect(preservedResponse).toHaveAttribute("data-message-id", "turn-final");
  await expect(preservedResponse).toContainText("Canonical handoff complete.");
  await expect(preservedResponse.locator(".markdown-stream")).toHaveAttribute(
    "data-assistant-markdown-identity",
    "preserved"
  );

  await fixture.evaluate((element) => {
    element.style.height = "300px";
  });
  await expect
    .poll(async () =>
      Math.abs((await verticalOffset(viewport, currentUser)) - turnTopInset)
    )
    .toBeLessThanOrEqual(1);

  const firstWindowedUser = fixture.locator('[data-message-id="turn-history-user-1"]');
  const firstWindowedOffset = await viewport.evaluate((element) => {
    element.dispatchEvent(
      new WheelEvent("wheel", {
        bubbles: true,
        cancelable: true,
        deltaY: -120,
      })
    );
    element.scrollTop = 0;
    const anchor = document.querySelector<HTMLElement>(
      '[data-testid="conversation-turn-fixture"] [data-message-id="turn-history-user-1"]'
    );
    if (!anchor) throw new Error("The first windowed turn was unavailable.");
    const offset =
      anchor.getBoundingClientRect().top - element.getBoundingClientRect().top;
    element.dispatchEvent(new Event("scroll"));
    return offset;
  });
  await fixture.evaluate((element) => {
    element.style.height = "260px";
  });
  await expect(fixture.locator(".comma-chat-thread")).toHaveAttribute(
    "data-comma-hidden-older-count",
    "0"
  );
  await expect
    .poll(async () =>
      Math.abs(
        (await verticalOffset(viewport, firstWindowedUser)) - firstWindowedOffset
      )
    )
    .toBeLessThanOrEqual(1);
  expect(await viewport.evaluate((element) => element.scrollTop)).toBeGreaterThan(0);
});

test("a diagonal upward wheel leaves the latest turn without snapping back", async ({
  page,
}) => {
  await page.goto(`${fixtureUrl}?fixture=conversation-turn-fixture`);
  const fixture = page.getByTestId("conversation-turn-fixture");
  await fixture.scrollIntoViewIfNeeded();
  await setConversationStage(page, "sent");
  const viewport = fixture.locator('[data-slot="scroll-area-viewport"]');
  await expect
    .poll(() => viewport.evaluate((element) => element.scrollTop))
    .toBeGreaterThan(100);
  await expect
    .poll(() =>
      viewport.evaluate((element) =>
        Math.abs(element.scrollHeight - element.clientHeight - element.scrollTop)
      )
    )
    .toBeLessThanOrEqual(1);
  const before = await viewport.evaluate((element) => element.scrollTop);
  const bounds = (await viewport.boundingBox())!;
  await page.mouse.move(bounds.x + 10, bounds.y + bounds.height / 2);
  await page.mouse.wheel(80, -40);
  await expect
    .poll(() => viewport.evaluate((element) => element.scrollTop))
    .toBeLessThan(before - 20);
  // Following must remain suspended after the wheel settlement timeout.
  await page.waitForTimeout(1_100);
  expect(await viewport.evaluate((element) => element.scrollTop)).toBeLessThan(
    before - 20
  );
});

test("scrolling up after jumping to the latest reply uses its current position", async ({
  page,
}) => {
  await page.goto(`${fixtureUrl}?fixture=conversation-turn-fixture`);
  const fixture = page.getByTestId("conversation-turn-fixture");
  await fixture.scrollIntoViewIfNeeded();
  await setConversationStage(page, "draft-grown");
  await expect(fixture.getByTestId("chat-assistant-draft")).toContainText(
    "Draft growth complete."
  );
  const viewport = fixture.locator('[data-slot="scroll-area-viewport"]');
  await expect
    .poll(() => viewport.evaluate((element) => element.scrollTop))
    .toBeGreaterThan(100);

  // The browser scrolls the wheel itself, so this is driven with real input:
  // a synthetic WheelEvent moves nothing.
  const readScrollTop = () => viewport.evaluate((element) => element.scrollTop);
  const readMaxScrollTop = () =>
    viewport.evaluate((element) => element.scrollHeight - element.clientHeight);
  const bounds = (await viewport.boundingBox())!;
  await page.mouse.move(bounds.x + 10, bounds.y + bounds.height / 2);

  // Start reading history, then use the chat's own End handler to jump to the
  // reply.
  const startedAt = await readScrollTop();
  await page.mouse.wheel(0, -40);
  await expect.poll(readScrollTop).toBeLessThan(startedAt);
  await viewport.focus();
  await page.keyboard.press("End");
  await expect
    .poll(async () => Math.abs((await readMaxScrollTop()) - (await readScrollTop())))
    .toBeLessThanOrEqual(1);

  // The next wheel moves from where the jump left the reader, not from where
  // they were reading before it, and the position then holds.
  const before = await readScrollTop();
  await page.mouse.wheel(0, -40);
  await expect.poll(async () => before - (await readScrollTop())).toBeCloseTo(40, 0);
  await viewport.evaluate(() => testClock().advanceFrames(2));
  expect(before - (await readScrollTop())).toBeCloseTo(40, 0);
});

test("long code reveals one accessible control on hover or focus without covering its final line", async ({
  page,
}) => {
  await page.goto(`${fixtureUrl}?fixture=markdown-stream-layout-fixture`);
  const fixture = page.getByTestId("markdown-stream-layout-fixture");
  const code = Array.from(
    { length: 37 },
    (_, index) => `const highlightedLine${index} = ${index}`
  ).join("\n");

  await setMarkdownContent(page, `\`\`\`ts\n${code}\n\`\`\``, true);

  const codeBlock = fixture.locator(".markdown-stream-code-block");
  const codeBody = codeBlock.locator(".markdown-stream-code-body");
  await codeBody.scrollIntoViewIfNeeded();
  await expect(
    codeBody.locator(".code-block-render:not(.code-block-render-pending) .shiki")
  ).toBeVisible({
    timeout: 20_000,
  });
  await expect
    .poll(async () => {
      const allCodeRenders = codeBody.locator(".code-block-render");
      const total = await allCodeRenders.count();
      return (
        total > 0 &&
        (await codeBody
          .locator(".code-block-render:not(.code-block-render-pending)")
          .count()) === total
      );
    })
    .toBe(true);
  await expect(codeBody.locator(".markdown-stream-code-fade")).toBeVisible();
  expect(
    await codeBody.evaluate((element) => element.getBoundingClientRect().height)
  ).toBe(480);

  const expand = codeBody.getByRole("button", { name: "Expand (37 lines)" });
  await expect(expand).toHaveCSS("opacity", "0");
  await expect(expand).toHaveCSS("pointer-events", "none");

  await expand.focus();
  await expect(expand).toHaveCSS("opacity", "1");
  await expect(expand).toHaveCSS("pointer-events", "auto");
  await expand.evaluate((element) => (element as HTMLElement).blur());
  await page.mouse.move(1, 1);
  await expect(expand).toHaveCSS("opacity", "0");

  await codeBlock.hover({ position: { x: 8, y: 8 } });
  await expect(expand).toHaveCSS("opacity", "1");
  await expect(expand).toHaveCSS("pointer-events", "auto");
  await expand.click();

  await expect(codeBody.locator(".markdown-stream-code-fade")).toHaveCount(0);
  expect(
    await codeBody.evaluate((element) => element.getBoundingClientRect().height)
  ).toBeGreaterThan(480);

  const collapse = codeBody.getByRole("button", { name: "Collapse" });
  await expect(codeBody.locator(".markdown-stream-code-expand")).toHaveCount(1);
  await collapse.evaluate((element) => (element as HTMLElement).blur());
  await page.mouse.move(1, 1);
  await expect(collapse).toHaveCSS("opacity", "0");
  await codeBlock.hover({ position: { x: 8, y: 8 } });
  await expect(collapse).toHaveCSS("opacity", "1");

  const finalLine = codeBody
    .locator(".code-block-render:not(.code-block-render-pending) .shiki .line")
    .last();
  await expect(finalLine).toContainText("const highlightedLine36 = 36");
  const [collapseBox, finalLineBox, codeBodyBox, expectedBottomInset] =
    await Promise.all([
      collapse.boundingBox(),
      finalLine.boundingBox(),
      codeBody.boundingBox(),
      codeBody.evaluate((element) =>
        Number.parseFloat(getComputedStyle(element).getPropertyValue("--spacing-md"))
      ),
    ]);
  if (!collapseBox || !finalLineBox || !codeBodyBox) {
    throw new Error(
      "Expected the expanded code body, control, and final code line to be visible."
    );
  }
  expect(
    codeBodyBox.y + codeBodyBox.height - (collapseBox.y + collapseBox.height)
  ).toBeCloseTo(expectedBottomInset, 1);
  expect(collapseBox.y).toBeGreaterThanOrEqual(finalLineBox.y + finalLineBox.height);

  await collapse.click();
  await expect(codeBody.locator(".markdown-stream-code-fade")).toBeVisible();
  expect(
    await codeBody.evaluate((element) => element.getBoundingClientRect().height)
  ).toBe(480);
});

test("a wheel over highlighted code wider than its block scrolls the code sideways", async ({
  page,
}) => {
  await page.goto(`${fixtureUrl}?fixture=markdown-stream-layout-fixture`);
  const fixture = page.getByTestId("markdown-stream-layout-fixture");
  await setMarkdownContent(
    page,
    `\`\`\`ts\nexport const wide = "${"x".repeat(600)}";\n\`\`\``,
    true
  );

  const codeBody = fixture.locator(
    ".markdown-stream-code-block .markdown-stream-code-body"
  );
  await codeBody.scrollIntoViewIfNeeded();
  // Highlighting swaps the fallback for tokens inside a `pre` whose box never
  // changes, so the overflow it brings arrives without a resize to observe.
  await expect(
    codeBody.locator(".code-block-render:not(.code-block-render-pending) .shiki")
  ).toBeVisible({ timeout: 20_000 });
  const codeViewport = codeBody.locator(
    '[data-slot="scroll-area"][data-orientation="horizontal"] > [data-slot="scroll-area-viewport"]'
  );
  expect(
    await codeViewport.evaluate((element) => element.scrollWidth - element.clientWidth)
  ).toBeGreaterThan(200);

  await codeViewport.hover();
  await expect(
    codeBody.locator('[data-slot="scroll-area"][data-orientation="horizontal"]')
  ).toHaveAttribute("data-has-overflow-x", "true");
  await page.mouse.wheel(0, 120);
  await expect
    .poll(() => codeViewport.evaluate((element) => element.scrollLeft))
    .toBeGreaterThan(0);
});

async function setMarkdownScenario(
  page: Page,
  scenario: "intro" | "full" | "final" | "retarget-a" | "retarget-b"
) {
  await page.waitForFunction(() => Boolean(window.markdownStreamFixture));
  await page.evaluate((nextScenario) => {
    window.markdownStreamFixture?.setScenario(nextScenario);
  }, scenario);
}

async function setConversationStage(
  page: Page,
  stage: "history" | "sent" | "draft" | "draft-grown" | "final"
) {
  await page.waitForFunction(() => Boolean(window.markdownStreamFixture));
  await page.evaluate((nextStage) => {
    window.markdownStreamFixture?.setConversationStage(nextStage);
  }, stage);
}

async function captureFailedOutgoingHandoff(page: Page) {
  await page.waitForFunction(() => Boolean(window.markdownStreamFixture));
  return page.evaluate(async () => {
    const controller = window.markdownStreamFixture;
    const root = document.querySelector<HTMLElement>(
      "[data-testid='outgoing-user-motion-fixture']"
    );
    if (!controller || !root) {
      throw new Error("Outgoing user motion fixture was not ready.");
    }

    Object.assign(root.style, {
      background: "var(--color-bg-primary)",
      left: "32px",
      margin: "0",
      position: "fixed",
      top: "32px",
      width: "960px",
      zIndex: "100",
    });
    controller.resetOutgoingUser();
    await nextFrame(2);
    controller.startOutgoingUser();

    let destination: HTMLElement | null = null;
    let bubble: HTMLElement | null = null;
    let animation: Animation | null = null;
    for (let attempt = 0; attempt < 40; attempt += 1) {
      await nextFrame();
      destination = root.querySelector<HTMLElement>(
        '[data-message-id="outgoing-user-pending"]'
      );
      bubble =
        destination?.querySelector<HTMLElement>(
          '.comma-chat-user-bubble[data-outgoing-presentation="flying"]'
        ) ?? null;
      animation = bubble?.getAnimations()[0] ?? null;
      if (animation && bubble && destination) break;
    }
    if (!destination || !bubble || !animation) {
      throw new Error("The real outgoing user bubble did not start in Chromium.");
    }

    const destinationNode = destination;
    const bubbleNode = bubble;
    const initialAnimation = animation;
    // Frame zero is deliberately paused. Lock the clock when playback starts;
    // later ACKs and failures must preserve that clock and the same object.
    let initialStartTime = initialAnimation.startTime;
    const initialTargetFrame = targetRectFromFlightStyles(bubble);
    const duration = Number(initialAnimation.effect?.getTiming().duration);
    const failureAt = duration * 0.82;
    let lastCurrentTime = 0;
    for (let attempt = 0; attempt < 120; attempt += 1) {
      await nextFrame();
      const currentTime = Number(initialAnimation.currentTime ?? 0);
      lastCurrentTime = currentTime;
      if (currentTime >= failureAt) break;
    }
    if (lastCurrentTime < failureAt) {
      throw new Error("Outgoing spring settled before the failure injection point.");
    }

    const preFailureBubbleFrame = bubble.getBoundingClientRect();
    const positions: Array<{ bottom: number; failed: boolean; right: number }> = [
      {
        bottom: preFailureBubbleFrame.bottom,
        failed: false,
        right: preFailureBubbleFrame.right,
      },
    ];
    let failureRendered = false;
    let failedTargetFrame: ReturnType<typeof targetRectFromFlightStyles> | undefined;
    let animationIdentityPreserved = true;
    let animationTimesMonotonic = true;
    let articleIdentityPreserved = true;
    let bubbleIdentityPreserved = true;
    let previousAnimationTime = Number(initialAnimation.currentTime ?? 0);
    let lastFlyingFrame: DOMRect | undefined;
    let finalBubbleFrame: DOMRect | undefined;
    let maximumBubbleCount = 1;
    let maximumRenderedTextCopies = 1;
    controller.failOutgoingUser();

    for (let attempt = 0; attempt < 260; attempt += 1) {
      await nextFrame();
      const currentDestination = root.querySelector<HTMLElement>(
        '[data-message-id="outgoing-user-pending"]'
      );
      const currentBubble = currentDestination?.querySelector<HTMLElement>(
        ".comma-chat-user-bubble"
      );
      articleIdentityPreserved &&= currentDestination === destinationNode;
      bubbleIdentityPreserved &&= currentBubble === bubbleNode;
      const currentBubbles = [
        ...root.querySelectorAll<HTMLElement>(".comma-chat-user-bubble"),
      ];
      maximumBubbleCount = Math.max(maximumBubbleCount, currentBubbles.length);
      maximumRenderedTextCopies = Math.max(
        maximumRenderedTextCopies,
        currentBubbles.filter(
          (candidate) => candidate.textContent === bubbleNode.textContent
        ).length
      );
      const failedRow = currentDestination?.querySelector(
        "[data-testid='chat-failed-row']"
      );
      if (failedRow && !failureRendered && currentBubble) {
        failureRendered = true;
        failedTargetFrame =
          currentBubble.dataset.outgoingPresentation === "flying"
            ? targetRectFromFlightStyles(currentBubble)
            : plainRect(currentBubble.getBoundingClientRect());
      }

      if (currentBubble?.dataset.outgoingPresentation === "flying") {
        const currentAnimation = currentBubble.getAnimations()[0];
        initialStartTime ??= initialAnimation.startTime;
        animationIdentityPreserved &&=
          currentAnimation === initialAnimation &&
          initialAnimation.startTime === initialStartTime;
        const currentTime = Number(initialAnimation.currentTime ?? 0);
        animationTimesMonotonic &&= currentTime + 0.1 >= previousAnimationTime;
        previousAnimationTime = currentTime;
        lastFlyingFrame = currentBubble.getBoundingClientRect();
        positions.push({
          bottom: lastFlyingFrame.bottom,
          failed: Boolean(failedRow),
          right: lastFlyingFrame.right,
        });
        continue;
      }

      if (failureRendered && currentBubble) {
        finalBubbleFrame = currentBubble.getBoundingClientRect();
        positions.push({
          bottom: finalBubbleFrame.bottom,
          failed: true,
          right: finalBubbleFrame.right,
        });
        break;
      }
    }

    if (!lastFlyingFrame || !finalBubbleFrame) {
      throw new Error(
        "Failed outgoing spring did not complete its presentation handoff."
      );
    }

    const failureSampleIndex = positions.findIndex((position) => position.failed);
    const failureSample = positions[failureSampleIndex];
    const preFailureSample = positions[failureSampleIndex - 1];

    return {
      animationIdentityPreserved,
      animationRestartCount: animationIdentityPreserved ? 0 : 1,
      animationTimesMonotonic,
      articleIdentityPreserved,
      bubbleIdentityPreserved,
      destinationIdentityPreserved:
        root.querySelector('[data-message-id="outgoing-user-pending"]') ===
        destinationNode,
      failedDestinationGeometryDelta: failedTargetFrame
        ? frameDelta(initialTargetFrame, failedTargetFrame)
        : Number.POSITIVE_INFINITY,
      failureBoundaryJump:
        failureSample && preFailureSample
          ? Math.hypot(
              failureSample.right - preFailureSample.right,
              failureSample.bottom - preFailureSample.bottom
            )
          : Number.POSITIVE_INFINITY,
      failureRendered,
      handoffEdgeDelta: frameDelta(lastFlyingFrame, finalBubbleFrame),
      maximumBubbleCount,
      maximumPostFailureFrameJump: positions
        .filter((position) => position.failed)
        .slice(1)
        .reduce((maximum, frame, index) => {
          const failedPositions = positions.filter((position) => position.failed);
          const previous = failedPositions[index]!;
          return Math.max(
            maximum,
            Math.hypot(frame.right - previous.right, frame.bottom - previous.bottom)
          );
        }, 0),
      maximumRenderedTextCopies,
      visibleBubbleIdentityPreserved:
        root.querySelector(
          '[data-message-id="outgoing-user-pending"] .comma-chat-user-bubble'
        ) === bubbleNode,
    };

    // oxlint-disable-next-line unicorn/consistent-function-scoping -- serialized into the browser context.
    function plainRect(rect: DOMRect) {
      return {
        bottom: rect.bottom,
        height: rect.height,
        left: rect.left,
        right: rect.right,
        top: rect.top,
        width: rect.width,
      };
    }

    // oxlint-disable-next-line unicorn/consistent-function-scoping -- serialized into the browser context.
    function targetRectFromFlightStyles(element: HTMLElement) {
      const left = Number.parseFloat(element.style.left);
      const top = Number.parseFloat(element.style.top);
      const width = Number.parseFloat(element.style.width);
      const height = Number.parseFloat(element.style.height);
      return {
        bottom: top + height,
        height,
        left,
        right: left + width,
        top,
        width,
      };
    }

    // oxlint-disable-next-line unicorn/consistent-function-scoping -- serialized into the browser context.
    function frameDelta(
      first: Pick<DOMRect, "bottom" | "left" | "right" | "top">,
      second: Pick<DOMRect, "bottom" | "left" | "right" | "top">
    ) {
      return Math.max(
        Math.abs(first.bottom - second.bottom),
        Math.abs(first.left - second.left),
        Math.abs(first.right - second.right),
        Math.abs(first.top - second.top)
      );
    }

    // oxlint-disable-next-line unicorn/consistent-function-scoping -- serialized into the browser context.
    async function nextFrame(count = 1) {
      for (let index = 0; index < count; index += 1) {
        await testClock().advanceFrames(1);
      }
    }
  });
}

async function captureConversationViewRejectedSendHandoff(page: Page) {
  const fixture = page.getByTestId("conversation-view-rejected-send-fixture");
  const sendButton = fixture.getByRole("button", { name: "Send message" });
  await expect(sendButton).toBeEnabled();
  await page.waitForFunction(() => Boolean(window.conversationViewRejectedSendFixture));

  return fixture.evaluate(async (root) => {
    const messageSelector =
      '[data-message-id="pending:conversation-view-plain-rejection"]';
    const presentationReady = new Promise<{
      animation: Animation;
      article: HTMLElement;
      bubble: HTMLElement;
    }>((resolvePresentation, rejectPresentation) => {
      let resolved = false;
      const timeout = window.setTimeout(() => {
        observer.disconnect();
        rejectPresentation(
          new Error("Observer did not capture the rejected-send presentation.")
        );
      }, 2_000);
      const inspect = () => {
        if (resolved) return;
        const article = root.querySelector<HTMLElement>(messageSelector);
        const bubble = article?.querySelector<HTMLElement>(
          '.comma-chat-user-bubble[data-outgoing-presentation="flying"]'
        );
        const animation = bubble?.getAnimations()[0];
        if (!article || !bubble || !animation) return;
        resolved = true;
        window.clearTimeout(timeout);
        observer.disconnect();
        resolvePresentation({ animation, article, bubble });
      };
      const observer = new MutationObserver(inspect);
      observer.observe(root, {
        attributes: true,
        childList: true,
        subtree: true,
      });
      inspect();
    });
    const sendButtonElement = root.querySelector<HTMLButtonElement>(
      'button[aria-label="Send message"]'
    );
    if (!sendButtonElement) {
      throw new Error("ConversationView send button was not available.");
    }
    sendButtonElement.click();
    const { animation, article, bubble } = await stepUntilSettled(presentationReady);

    const articleNode = article;
    const bubbleNode = bubble;
    const animationNode = animation;
    const animationDuration = Number(animation.effect?.getTiming().duration);
    let initialStartTime = animation.startTime;
    let lastAnimationTime = Number(animation.currentTime ?? 0);
    const initialTargetFrame = targetRectFromFlightStyles(bubble);
    const shapeSamples: Array<{ bottom: number; failed: boolean; right: number }> = [];
    let failureRendered = false;
    let failureSampleIndex = -1;
    let failureAnimationTime = Number.POSITIVE_INFINITY;
    let failedTargetFrame: ReturnType<typeof targetRectFromFlightStyles> | undefined;
    let bubbleFlyingAtFailure = false;
    let bubbleFramesAfterFailure = 0;
    let animationIdentityPreserved = true;
    let animationTimesMonotonic = true;
    let animationRestartCount = 0;
    let articleIdentityPreserved = true;
    let bubbleIdentityPreserved = true;
    let lastFlyingFrame: DOMRect | undefined;
    let lastFlyingAnimationTime = 0;
    let finalBubbleFrame: DOMRect | undefined;
    let maximumBubbleCount = 1;
    let maximumRenderedTextCopies = 1;

    for (let attempt = 0; attempt < 60; attempt += 1) {
      await nextFrame();
      const currentArticle = root.querySelector<HTMLElement>(messageSelector);
      const currentBubble = currentArticle?.querySelector<HTMLElement>(
        ".comma-chat-user-bubble"
      );
      articleIdentityPreserved &&= currentArticle === articleNode;
      bubbleIdentityPreserved &&= currentBubble === bubbleNode;
      if (currentBubble?.dataset.outgoingPresentation !== "flying") {
        throw new Error("Outgoing spring ended before deferred failure was released.");
      }
      const currentAnimation = currentBubble.getAnimations()[0];
      if (currentAnimation && currentAnimation !== animationNode) {
        animationRestartCount += 1;
      }
      initialStartTime ??= animationNode.startTime;
      animationIdentityPreserved &&=
        currentAnimation === animationNode &&
        animationNode.startTime === initialStartTime;
      const currentTime = Number(animationNode.currentTime ?? 0);
      animationTimesMonotonic &&= currentTime + 0.1 >= lastAnimationTime;
      lastAnimationTime = currentTime;
      lastFlyingFrame = currentBubble.getBoundingClientRect();
      lastFlyingAnimationTime = currentTime;
      shapeSamples.push({
        bottom: lastFlyingFrame.bottom,
        failed: false,
        right: lastFlyingFrame.right,
      });
      if (currentTime >= 200 && shapeSamples.length >= 2) break;
    }
    const preFailureSampleCount = shapeSamples.length;
    if (lastFlyingAnimationTime < 200 || preFailureSampleCount < 2) {
      throw new Error("Deferred failure was not preceded by stable spring samples.");
    }
    const deferredRejectTriggered =
      window.conversationViewRejectedSendFixture?.reject() ?? false;
    if (!deferredRejectTriggered) {
      throw new Error("Deferred plain Promise rejection was not armed.");
    }

    // The fixture can publish Activity just after 1s while Chromium
    // samples requestAnimationFrame near 120Hz. Keep enough frames to observe
    // the full 520ms stability window after that publication.
    for (let attempt = 0; attempt < 210; attempt += 1) {
      await nextFrame();
      const currentArticle = root.querySelector<HTMLElement>(messageSelector);
      const currentBubble = currentArticle?.querySelector<HTMLElement>(
        ".comma-chat-user-bubble"
      );
      articleIdentityPreserved &&= currentArticle === articleNode;
      bubbleIdentityPreserved &&= currentBubble === bubbleNode;
      const currentBubbles = [
        ...root.querySelectorAll<HTMLElement>(".comma-chat-user-bubble"),
      ];
      maximumBubbleCount = Math.max(maximumBubbleCount, currentBubbles.length);
      maximumRenderedTextCopies = Math.max(
        maximumRenderedTextCopies,
        currentBubbles.filter(
          (candidate) => candidate.textContent === bubbleNode.textContent
        ).length
      );

      const currentlyFailed = Boolean(
        currentArticle?.querySelector("[data-testid='chat-failed-row']")
      );
      if (currentlyFailed && !failureRendered) {
        failureRendered = true;
        failureAnimationTime = Number(animationNode.currentTime ?? 0);
        bubbleFlyingAtFailure =
          currentBubble?.dataset.outgoingPresentation === "flying";
        if (currentBubble) {
          failedTargetFrame = bubbleFlyingAtFailure
            ? targetRectFromFlightStyles(currentBubble)
            : plainRect(currentBubble.getBoundingClientRect());
        }
      }

      if (currentBubble?.dataset.outgoingPresentation === "flying") {
        const currentAnimation = currentBubble.getAnimations()[0];
        if (currentAnimation && currentAnimation !== animationNode) {
          animationRestartCount += 1;
        }
        initialStartTime ??= animationNode.startTime;
        animationIdentityPreserved &&=
          currentAnimation === animationNode &&
          animationNode.startTime === initialStartTime;
        const currentTime = Number(animationNode.currentTime ?? 0);
        animationTimesMonotonic &&= currentTime + 0.1 >= lastAnimationTime;
        lastAnimationTime = currentTime;
        lastFlyingFrame = currentBubble.getBoundingClientRect();
        lastFlyingAnimationTime = currentTime;
        shapeSamples.push({
          bottom: lastFlyingFrame.bottom,
          failed: currentlyFailed,
          right: lastFlyingFrame.right,
        });
        if (currentlyFailed) {
          bubbleFramesAfterFailure += 1;
          if (failureSampleIndex < 0) {
            failureSampleIndex = shapeSamples.length - 1;
          }
        }
        continue;
      }

      if (!failureRendered) {
        throw new Error(
          "Plain Promise rejection ended the outgoing presentation before failure rendered."
        );
      }
      finalBubbleFrame = currentBubble?.getBoundingClientRect();
      break;
    }

    if (!lastFlyingFrame || !finalBubbleFrame || !failedTargetFrame) {
      throw new Error(
        "ConversationView rejected send did not complete its natural handoff."
      );
    }

    const recentPreFailureStart = Math.max(1, failureSampleIndex - 5);
    const recentPreFailureSteps = shapeSamples
      .slice(recentPreFailureStart, failureSampleIndex)
      .map((sample, index) => {
        const previous = shapeSamples[recentPreFailureStart + index - 1]!;
        return Math.hypot(
          sample.right - previous.right,
          sample.bottom - previous.bottom
        );
      });
    const failureSample = shapeSamples[failureSampleIndex];
    const preFailureSample = shapeSamples[failureSampleIndex - 1];
    const failureBoundaryJump =
      failureSample && preFailureSample
        ? Math.hypot(
            failureSample.right - preFailureSample.right,
            failureSample.bottom - preFailureSample.bottom
          )
        : Number.POSITIVE_INFINITY;
    const maximumExpectedFailureBoundaryJump = Math.max(
      12,
      Math.max(0, ...recentPreFailureSteps) * 1.75
    );

    return {
      animationIdentityPreserved,
      animationRestartCount,
      animationTimesMonotonic,
      articleIdentityPreserved,
      bubbleIdentityPreserved,
      bubbleFlyingAtFailure,
      bubbleFramesAfterFailure,
      deferredRejectTriggered,
      failedBubbleGeometryDelta: frameDelta(initialTargetFrame, failedTargetFrame),
      failureAnimationTime,
      failureBoundaryJump,
      failureRendered,
      handoffEdgeDelta: frameDelta(lastFlyingFrame, finalBubbleFrame),
      handoffReachedNaturalEnd:
        Number.isFinite(animationDuration) &&
        lastFlyingAnimationTime >= animationDuration - 34,
      maximumBubbleCount,
      maximumExpectedFailureBoundaryJump,
      maximumRenderedTextCopies,
      observerReadyBeforeReject: true,
      preFailureSampleCount,
      visibleBubbleIdentityPreserved:
        root.querySelector(`${messageSelector} .comma-chat-user-bubble`) === bubbleNode,
    };

    // oxlint-disable-next-line unicorn/consistent-function-scoping -- serialized into the browser context.
    function frameDelta(
      first: Pick<DOMRect, "bottom" | "left" | "right" | "top">,
      second: Pick<DOMRect, "bottom" | "left" | "right" | "top">
    ) {
      return Math.max(
        Math.abs(first.bottom - second.bottom),
        Math.abs(first.left - second.left),
        Math.abs(first.right - second.right),
        Math.abs(first.top - second.top)
      );
    }

    // oxlint-disable-next-line unicorn/consistent-function-scoping -- serialized into the browser context.
    function plainRect(rect: DOMRect) {
      return {
        bottom: rect.bottom,
        height: rect.height,
        left: rect.left,
        right: rect.right,
        top: rect.top,
        width: rect.width,
      };
    }

    // oxlint-disable-next-line unicorn/consistent-function-scoping -- serialized into the browser context.
    function targetRectFromFlightStyles(element: HTMLElement) {
      const left = Number.parseFloat(element.style.left);
      const top = Number.parseFloat(element.style.top);
      const width = Number.parseFloat(element.style.width);
      const height = Number.parseFloat(element.style.height);
      return {
        bottom: top + height,
        height,
        left,
        right: left + width,
        top,
        width,
      };
    }

    // oxlint-disable-next-line unicorn/consistent-function-scoping -- serialized into the browser context.
    async function nextFrame(count = 1) {
      for (let index = 0; index < count; index += 1) {
        await testClock().advanceFrames(1);
      }
    }
  });
}

/**
 * `time`: the page clock stands still between frames and the capture steps it
 * one frame at a time, so page time (`elapsedMs`) is the same on every run,
 * however busy the machine. Without it the capture waits for real frames.
 */
async function captureOutgoingUserMotion(
  page: Page,
  mode: "full" | "manual" | "system",
  time?: VirtualTime
) {
  await page.waitForFunction(() => Boolean(window.markdownStreamFixture));
  return page.evaluate(async (motionMode) => {
    const controller = window.markdownStreamFixture;
    const root = document.querySelector<HTMLElement>(
      "[data-testid='outgoing-user-motion-fixture']"
    );
    const composer = root?.querySelector<HTMLElement>(
      "[data-testid='outgoing-user-composer']"
    );
    const sourceSurface = root?.querySelector<HTMLElement>(
      "[data-testid='outgoing-user-composer-surface']"
    );
    if (!controller || !root || !composer || !sourceSurface) {
      throw new Error("Outgoing user motion fixture was not ready.");
    }

    // Keep this one fixture in a viewport-local coordinate space. The full
    // markdown harness is intentionally very tall, and document scroll
    // anchoring must not become an extra motion input for this component test.
    Object.assign(root.style, {
      background: "var(--color-bg-primary)",
      left: "32px",
      margin: "0",
      position: "fixed",
      top: "32px",
      width: "960px",
      zIndex: "100",
    });

    if (motionMode === "manual") {
      document.documentElement.setAttribute("data-comma-reduced-motion", "true");
    } else {
      document.documentElement.removeAttribute("data-comma-reduced-motion");
    }
    controller.resetOutgoingUser();
    await nextFrame(2);

    composer.dataset.fixtureIdentity = "preserved";
    const composerNode = composer;
    const composerBefore = plainRect(composer.getBoundingClientRect());
    const sourceSurfaceFrame = plainRect(sourceSurface.getBoundingClientRect());
    const captureStartedAt = performance.now();
    const presentationReady = new Promise<{
      animation: Animation;
      bubble: HTMLElement;
      destination: HTMLElement;
      keyframeZeroFrame: ReturnType<typeof plainRect>;
      keyframeZeroOffset: number;
      observerAnimationCurrentTime: number;
    }>((resolvePresentation, rejectPresentation) => {
      let resolved = false;
      const timeout = window.setTimeout(() => {
        observer.disconnect();
        rejectPresentation(
          new Error("MutationObserver did not capture the outgoing presentation.")
        );
      }, 2_000);
      const inspect = () => {
        if (resolved) return;
        const destination = root.querySelector<HTMLElement>(
          '[data-message-id="outgoing-user-pending"]'
        );
        const bubble = destination?.querySelector<HTMLElement>(
          '.comma-chat-user-bubble[data-outgoing-presentation="flying"]'
        );
        const animation = bubble?.getAnimations()[0];
        const effect = animation?.effect;
        if (
          !destination ||
          !bubble ||
          !animation ||
          !(effect instanceof KeyframeEffect)
        ) {
          return;
        }
        const keyframeZero = effect.getKeyframes()[0];
        if (!keyframeZero) return;
        const targetFrame =
          motionMode === "full"
            ? targetRectFromFlightStyles(bubble)
            : plainRect(bubble.getBoundingClientRect());
        const origin = getComputedStyle(bubble)
          .transformOrigin.split(" ")
          .map((value) => Number.parseFloat(value));
        const keyframeZeroFrame = rectAtTransform(
          targetFrame,
          String(keyframeZero.transform ?? "none"),
          origin[0] ?? targetFrame.width / 2,
          origin[1] ?? targetFrame.height / 2
        );
        resolved = true;
        window.clearTimeout(timeout);
        observer.disconnect();
        resolvePresentation({
          animation,
          bubble,
          destination,
          keyframeZeroFrame,
          keyframeZeroOffset: Number(keyframeZero.computedOffset),
          observerAnimationCurrentTime: Number(animation.currentTime ?? 0),
        });
      };
      const observer = new MutationObserver(inspect);
      observer.observe(root, {
        attributes: true,
        childList: true,
        subtree: true,
      });
      inspect();
    });
    controller.startOutgoingUser();
    const observedPresentation = await framesUntil(presentationReady);
    const { animation, bubble, destination } = observedPresentation;
    // Whether the flight played its animation to the end. Cancelling the
    // animation (settling early) rejects `finished` instead.
    let flightAnimationFinished = false;
    void animation.finished.then(
      () => {
        flightAnimationFinished = true;
      },
      () => undefined
    );

    destination.dataset.outgoingDestinationIdentity = "preserved";
    const destinationNode = destination;
    const bubbleNode = bubble;
    const animationNode = animation;
    let initialAnimationStartTime = animation.startTime;
    const destinationFrame =
      motionMode === "full"
        ? targetRectFromFlightStyles(bubble)
        : plainRect(bubble.getBoundingClientRect());
    const flightUsedTopLayer = motionMode === "full" && bubble.matches(":popover-open");
    const popoverMode = bubble.getAttribute("popover");
    const springSource = bubble.dataset.springSource ?? "";
    const bubbleOriginParts = getComputedStyle(bubble)
      .transformOrigin.split(" ")
      .map((value) => Number.parseFloat(value));
    const animations = [animation];
    const animationDurations = animations.map((currentAnimation) => {
      const duration = currentAnimation.effect?.getTiming().duration;
      return typeof duration === "number" ? duration : Number.NaN;
    });
    const ignoredKeyframeFields = new Set([
      "composite",
      "computedOffset",
      "easing",
      "offset",
    ]);
    const animatedProperties = new Set<string>();
    for (const currentAnimation of animations) {
      const effect = currentAnimation.effect;
      if (!(effect instanceof KeyframeEffect)) continue;
      for (const keyframe of effect.getKeyframes()) {
        for (const property of Object.keys(keyframe)) {
          if (!ignoredKeyframeFields.has(property)) {
            animatedProperties.add(property);
          }
        }
      }
    }
    // The material changes on its own plane behind the shape (the bubble's
    // ::before), so a translucent material never shows twice over the box.
    const materialProperties = new Set<string>();
    for (const currentAnimation of bubble.getAnimations({ subtree: true })) {
      const effect = currentAnimation.effect;
      if (!(effect instanceof KeyframeEffect) || effect.pseudoElement !== "::before") {
        continue;
      }
      for (const keyframe of effect.getKeyframes()) {
        for (const property of Object.keys(keyframe)) {
          if (!ignoredKeyframeFields.has(property)) materialProperties.add(property);
        }
      }
    }
    const bubbleStyles = getComputedStyle(bubble);
    const bubbleOverflow = [bubbleStyles.overflowX, bubbleStyles.overflowY];

    // ACK on the first observable animation frame. The pending and canonical
    // messages share clientRequestId, so their destination element must survive.
    controller.ackOutgoingUser();
    let canonicalDestination: HTMLElement | null = null;
    for (let attempt = 0; attempt < 10; attempt += 1) {
      await nextFrame();
      canonicalDestination = root.querySelector<HTMLElement>(
        '[data-message-id="outgoing-user-canonical"]'
      );
      if (canonicalDestination) break;
    }

    const frames: Array<{
      bubbleBottom: number;
      bubbleHeight: number;
      bubbleScale: number;
      bubbleRight: number;
      elapsedMs: number;
    }> = [];
    const filters = new Set<string>();
    let maximumBubbleCount = 0;
    let maximumRenderedTextCopies = 0;
    let maximumFlightCopyOverflowX = 0;
    let maximumFlightCopyOverflowY = 0;
    let animationIdentityPreserved = true;
    let animationTimeMonotonic = true;
    let previousAnimationTime = Number(animation.currentTime ?? 0);
    let lastFlyingFrame: ReturnType<typeof plainRect> | null = null;
    for (let attempt = 0; attempt < 160; attempt += 1) {
      const currentBubbles = root.querySelectorAll<HTMLElement>(
        ".comma-chat-user-bubble"
      );
      maximumBubbleCount = Math.max(maximumBubbleCount, currentBubbles.length);
      maximumRenderedTextCopies = Math.max(
        maximumRenderedTextCopies,
        [...currentBubbles].filter(
          (candidate) => candidate.textContent === bubbleNode.textContent
        ).length
      );
      const currentBubble = destinationNode.querySelector<HTMLElement>(
        ".comma-chat-user-bubble"
      );
      if (!currentBubble) {
        throw new Error("The outgoing message replaced its real bubble node.");
      }
      if (currentBubble.dataset.outgoingPresentation !== "flying") {
        if (frames.length > 0) break;
        await nextFrame();
        continue;
      }
      const currentAnimation = currentBubble.getAnimations()[0];
      initialAnimationStartTime ??= animationNode.startTime;
      animationIdentityPreserved &&=
        currentBubble === bubbleNode &&
        currentAnimation === animationNode &&
        animationNode.startTime === initialAnimationStartTime;
      const currentAnimationTime = Number(animationNode.currentTime ?? 0);
      animationTimeMonotonic &&= currentAnimationTime + 0.1 >= previousAnimationTime;
      previousAnimationTime = currentAnimationTime;
      const bubbleFrame = currentBubble.getBoundingClientRect();
      lastFlyingFrame = plainRect(bubbleFrame);
      filters.add(getComputedStyle(currentBubble).filter);
      maximumFlightCopyOverflowX = Math.max(
        maximumFlightCopyOverflowX,
        currentBubble.scrollWidth - currentBubble.clientWidth
      );
      maximumFlightCopyOverflowY = Math.max(
        maximumFlightCopyOverflowY,
        currentBubble.scrollHeight - currentBubble.clientHeight
      );
      frames.push({
        bubbleBottom: bubbleFrame.bottom,
        bubbleHeight: bubbleFrame.height,
        bubbleScale: new DOMMatrixReadOnly(getComputedStyle(currentBubble).transform).a,
        bubbleRight: bubbleFrame.right,
        elapsedMs: performance.now() - captureStartedAt,
      });
      await nextFrame();
    }

    const finalDestination = root.querySelector<HTMLElement>(
      '[data-message-id="outgoing-user-canonical"]'
    );
    const composerAfterNode = root.querySelector<HTMLElement>(
      "[data-testid='outgoing-user-composer']"
    );
    if (!finalDestination || !composerAfterNode) {
      throw new Error("Outgoing fixture did not settle to its canonical message.");
    }
    const settledBubble = finalDestination.querySelector<HTMLElement>(
      ".comma-chat-user-bubble"
    );
    if (!settledBubble) {
      throw new Error("Outgoing fixture lost its settled user bubble.");
    }
    const settledBubbleFrame = settledBubble.getBoundingClientRect();
    const fixtureFrame = root.getBoundingClientRect();
    const settledTextRange = document.createRange();
    settledTextRange.selectNodeContents(settledBubble);
    const settledTextFrame = settledTextRange.getBoundingClientRect();
    const composerAfter = plainRect(composerAfterNode.getBoundingClientRect());
    const composerInput = composerAfterNode.querySelector<HTMLInputElement>("input");
    if (!composerInput) {
      throw new Error("Reusable outgoing composer input disappeared.");
    }
    const result = {
      ackPreservedDestination:
        canonicalDestination === destinationNode &&
        destinationNode.dataset.outgoingDestinationIdentity === "preserved",
      animatedProperties: [...animatedProperties].toSorted(),
      animationDurations,
      animationIdentityPreserved,
      materialProperties: [...materialProperties].toSorted(),
      animationTimeMonotonic,
      bubbleOrigin: {
        x: bubbleOriginParts[0] ?? Number.NaN,
        y: bubbleOriginParts[1] ?? Number.NaN,
      },
      bubbleOverflow,
      composerAfter,
      composerBefore,
      composerEmptyAfterSend: composerAfterNode.dataset.empty === "true",
      composerIdentityPreserved:
        composerAfterNode === composerNode &&
        composerAfterNode.dataset.fixtureIdentity === "preserved",
      composerInputEnabledAfterSend: !composerInput.disabled,
      composerReadyAfterSend: composerAfterNode.dataset.ready === "true",
      destinationFrame,
      destinationVisibleAfterFlight:
        Number.parseFloat(getComputedStyle(finalDestination).opacity) === 1,
      // Page time from the send until the bubble settled: on the virtual
      // clock the same on every run.
      elapsedMs: performance.now() - captureStartedAt,
      filters: [...filters].toSorted(),
      // The bubble left its flight because the flight's animation finished.
      flightEndedWithAnimation:
        flightAnimationFinished && bubbleNode.dataset.outgoingPresentation !== "flying",
      finalDestinationFrame: plainRect(
        finalDestination
          .querySelector<HTMLElement>(".comma-chat-user-bubble")!
          .getBoundingClientRect()
      ),
      flightUsedTopLayer,
      frames,
      handoffEdgeDelta: lastFlyingFrame
        ? frameDelta(lastFlyingFrame, settledBubbleFrame)
        : Number.POSITIVE_INFINITY,
      maximumBubbleCount,
      maximumFlightCopyOverflowX,
      maximumFlightCopyOverflowY,
      maximumRenderedTextCopies,
      keyframeZeroFrame: observedPresentation.keyframeZeroFrame,
      keyframeZeroOffset: observedPresentation.keyframeZeroOffset,
      observerAnimationCurrentTime: observedPresentation.observerAnimationCurrentTime,
      observerBubbleIdentityPreserved: bubbleNode === settledBubble,
      popoverMode,
      sourceSurface: sourceSurfaceFrame,
      springSource,
      settledBubbleOverflowLeft: Math.max(
        0,
        fixtureFrame.left - settledBubbleFrame.left
      ),
      settledBubbleOverflowRight: Math.max(
        0,
        settledBubbleFrame.right - fixtureFrame.right
      ),
      settledCopyOverflowX: settledBubble.scrollWidth - settledBubble.clientWidth,
      settledCopyOverflowY: settledBubble.scrollHeight - settledBubble.clientHeight,
      settledTextOverflowBottom: Math.max(
        0,
        settledTextFrame.bottom - settledBubbleFrame.bottom
      ),
      settledTextOverflowLeft: Math.max(
        0,
        settledBubbleFrame.left - settledTextFrame.left
      ),
      settledTextOverflowRight: Math.max(
        0,
        settledTextFrame.right - settledBubbleFrame.right
      ),
      settledTextOverflowTop: Math.max(
        0,
        settledBubbleFrame.top - settledTextFrame.top
      ),
      visibleBubbleIdentityPreserved: settledBubble === bubbleNode,
    };
    document.documentElement.removeAttribute("data-comma-reduced-motion");
    return result;

    // oxlint-disable-next-line unicorn/consistent-function-scoping -- this helper must be serialized with page.evaluate.
    function plainRect(rect: DOMRect) {
      return {
        bottom: rect.bottom,
        height: rect.height,
        left: rect.left,
        right: rect.right,
        top: rect.top,
        width: rect.width,
      };
    }

    // oxlint-disable-next-line unicorn/consistent-function-scoping -- serialized into the browser context.
    function targetRectFromFlightStyles(element: HTMLElement) {
      const left = Number.parseFloat(element.style.left);
      const top = Number.parseFloat(element.style.top);
      const width = Number.parseFloat(element.style.width);
      const height = Number.parseFloat(element.style.height);
      return {
        bottom: top + height,
        height,
        left,
        right: left + width,
        top,
        width,
      };
    }

    // oxlint-disable-next-line unicorn/consistent-function-scoping -- serialized into the browser context.
    function rectAtTransform(
      target: ReturnType<typeof plainRect>,
      transform: string,
      originX: number,
      originY: number
    ) {
      const matrix =
        transform === "none"
          ? new DOMMatrixReadOnly()
          : new DOMMatrixReadOnly(transform);
      const corners = [
        [0, 0],
        [target.width, 0],
        [target.width, target.height],
        [0, target.height],
      ].map(([x = 0, y = 0]) => {
        const transformed = new DOMPoint(x - originX, y - originY).matrixTransform(
          matrix
        );
        return {
          x: target.left + originX + transformed.x,
          y: target.top + originY + transformed.y,
        };
      });
      const left = Math.min(...corners.map((corner) => corner.x));
      const right = Math.max(...corners.map((corner) => corner.x));
      const top = Math.min(...corners.map((corner) => corner.y));
      const bottom = Math.max(...corners.map((corner) => corner.y));
      return {
        bottom,
        height: bottom - top,
        left,
        right,
        top,
        width: right - left,
      };
    }

    // oxlint-disable-next-line unicorn/consistent-function-scoping -- serialized into the browser context.
    function frameDelta(
      first: ReturnType<typeof plainRect>,
      second: Pick<DOMRect, "bottom" | "left" | "right" | "top">
    ) {
      return Math.max(
        Math.abs(first.bottom - second.bottom),
        Math.abs(first.left - second.left),
        Math.abs(first.right - second.right),
        Math.abs(first.top - second.top)
      );
    }

    async function nextFrame(count = 1) {
      if (time) {
        await time.advanceFrames(count);
        return;
      }
      for (let index = 0; index < count; index += 1) {
        await testClock().advanceFrames(1);
      }
    }

    /** On the virtual clock, frames pass until `settled` settles (its own 2 s timeout included). */
    async function framesUntil<T>(settled: Promise<T>): Promise<T> {
      if (!time) return stepUntilSettled(settled);
      const state = { done: false };
      void settled.then(
        () => (state.done = true),
        () => (state.done = true)
      );
      for (let frame = 0; frame < 140; frame += 1) {
        if (state.done) break;
        await nextFrame();
      }
      return settled;
    }
  }, mode);
}

async function captureRapidNormalThenCollapsedOutgoing(page: Page) {
  await page.waitForFunction(() => Boolean(window.markdownStreamFixture));
  return page.evaluate(
    async ({ firstText, secondText }) => {
      const controller = window.markdownStreamFixture;
      const root = document.querySelector<HTMLElement>(
        "[data-testid='outgoing-user-motion-fixture']"
      );
      const viewport = root?.querySelector<HTMLElement>(
        "[data-slot='scroll-area-viewport']"
      );
      if (!controller || !root || !viewport) {
        throw new Error("Rapid outgoing fixture was not ready.");
      }
      const rapidFixtureRoot = root;

      Object.assign(root.style, {
        background: "var(--color-bg-primary)",
        height: "720px",
        left: "32px",
        margin: "0",
        position: "fixed",
        top: "32px",
        width: "960px",
        zIndex: "100",
      });
      controller.resetOutgoingUser();
      controller.setOutgoingUserText(firstText);
      await nextFrame(2);
      controller.startOutgoingUser();

      let firstArticle: HTMLElement | null = null;
      let firstBubble: HTMLElement | null = null;
      let firstAnimation: Animation | null = null;
      for (let attempt = 0; attempt < 60; attempt += 1) {
        await nextFrame();
        firstArticle = root.querySelector<HTMLElement>(
          '[data-message-id="outgoing-user-pending"]'
        );
        firstBubble =
          firstArticle?.querySelector<HTMLElement>(
            '.comma-chat-user-bubble[data-outgoing-presentation="flying"]'
          ) ?? null;
        firstAnimation = firstBubble?.getAnimations()[0] ?? null;
        if (firstArticle && firstBubble && firstAnimation) break;
      }
      if (!firstArticle || !firstBubble || !firstAnimation) {
        throw new Error("The first normal outgoing spring did not start.");
      }

      const firstArticleNode = firstArticle;
      const firstBubbleNode = firstBubble;
      const firstAnimationNode = firstAnimation;
      let firstAnimationStartTime = firstAnimation.startTime;
      firstBubble.dataset.rapidNormalIdentity = "preserved";

      controller.setOutgoingUserText(secondText);
      await nextFrame();
      controller.startOutgoingUser();

      let maximumFlyingBubbleCount = 0;
      let maximumBubbleMultiplicity = 0;
      let maximumRenderedBubbleTextCharacters = 0;
      let secondBubbleMaximumHeight = 0;
      let secondBubbleMaximumKeyframeCount = 0;
      let secondArticle: HTMLElement | null = null;
      let secondBubble: HTMLElement | null = null;
      let secondDisclosure: HTMLButtonElement | null = null;
      let secondAnimation: Animation | null = null;
      let firstAnimationIdentityPreserved = true;
      for (let attempt = 0; attempt < 120; attempt += 1) {
        await nextFrame();
        sampleBubbles();
        secondArticle = root.querySelector<HTMLElement>(
          '[data-message-id="outgoing-user-2-pending"]'
        );
        secondBubble =
          secondArticle?.querySelector<HTMLElement>(".comma-chat-user-bubble") ?? null;
        secondDisclosure =
          secondArticle?.querySelector<HTMLButtonElement>(
            "button[aria-expanded][aria-controls]"
          ) ?? null;
        secondAnimation = secondBubble?.getAnimations()[0] ?? null;
        if (secondArticle && secondBubble && secondDisclosure && secondAnimation) break;
      }
      if (!secondArticle || !secondBubble || !secondDisclosure || !secondAnimation) {
        throw new Error("The rapid tall outgoing destination did not collapse.");
      }
      const secondBubbleNode = secondBubble;
      const secondAnimationNode = secondAnimation;
      secondArticle.dataset.rapidTallIdentity = "preserved";

      for (let attempt = 0; attempt < 120; attempt += 1) {
        if (!root.querySelector('[data-outgoing-presentation="flying"]')) break;
        await nextFrame();
        sampleBubbles();
      }
      if (root.querySelector('[data-outgoing-presentation="flying"]')) {
        throw new Error("The rapid outgoing springs did not complete.");
      }

      const firstDestination = root.querySelector<HTMLElement>(
        '[data-message-id="outgoing-user-pending"]'
      );
      const controlsId = secondDisclosure.getAttribute("aria-controls");
      const secondContent = controlsId ? document.getElementById(controlsId) : null;
      const feedback = root.querySelector<HTMLElement>(
        "[data-testid='outgoing-agent-feedback']"
      );
      if (!firstDestination || !secondContent || !feedback) {
        throw new Error("Rapid outgoing destinations or feedback were not preserved.");
      }
      const feedbackGeometrySamples: Array<{
        feedbackBottom: number;
        feedbackTop: number;
        scrollHeight: number;
        scrollTop: number;
        viewportBottom: number;
        viewportTop: number;
        visible: boolean;
      }> = [];
      let consecutiveVisibleFeedbackFrames = 0;
      for (let attempt = 0; attempt < 4; attempt += 1) {
        const feedbackFrame = feedback.getBoundingClientRect();
        const viewportFrame = viewport.getBoundingClientRect();
        const visible =
          feedbackFrame.top >= viewportFrame.top - 1 &&
          feedbackFrame.bottom <= viewportFrame.bottom + 1;
        feedbackGeometrySamples.push({
          feedbackBottom: feedbackFrame.bottom,
          feedbackTop: feedbackFrame.top,
          scrollHeight: viewport.scrollHeight,
          scrollTop: viewport.scrollTop,
          viewportBottom: viewportFrame.bottom,
          viewportTop: viewportFrame.top,
          visible,
        });
        consecutiveVisibleFeedbackFrames = visible
          ? consecutiveVisibleFeedbackFrames + 1
          : 0;
        if (consecutiveVisibleFeedbackFrames >= 2) break;
        await nextFrame();
      }

      return {
        agentFeedbackVisible: consecutiveVisibleFeedbackFrames >= 2,
        feedbackGeometrySamples,
        feedbackReadinessFrames: feedbackGeometrySamples.length - 1,
        firstAnimationIdentityPreserved,
        firstDestinationVisibleAfterFlight:
          Number.parseFloat(getComputedStyle(firstDestination).opacity) === 1,
        firstBubbleIdentityPreserved:
          firstDestination === firstArticleNode &&
          firstDestination.querySelector(".comma-chat-user-bubble") ===
            firstBubbleNode &&
          firstBubbleNode.dataset.rapidNormalIdentity === "preserved",
        maximumBubbleMultiplicity,
        maximumFlyingBubbleCount,
        maximumRenderedBubbleTextCharacters,
        secondArticleCount: root.querySelectorAll(
          '[data-message-id="outgoing-user-2-pending"]'
        ).length,
        secondBubbleCount: secondArticle.querySelectorAll(".comma-chat-user-bubble")
          .length,
        secondCollapsed: secondDisclosure.getAttribute("aria-expanded") === "false",
        secondCollapsedHeight: secondBubble.getBoundingClientRect().height,
        secondDestinationIdentityPreserved:
          root.querySelector('[data-message-id="outgoing-user-2-pending"]') ===
            secondArticle &&
          secondArticle.dataset.rapidTallIdentity === "preserved" &&
          secondArticle.querySelector(".comma-chat-user-bubble") === secondBubbleNode,
        secondBubbleMaximumHeight,
        secondBubbleMaximumKeyframeCount,
        secondBubbleStarted:
          secondBubbleNode !== firstBubbleNode &&
          secondAnimationNode !== firstAnimationNode,
        secondTextLength: Array.from(secondContent.textContent ?? "").length,
      };

      function sampleBubbles() {
        const flyingBubbles = [
          ...rapidFixtureRoot.querySelectorAll<HTMLElement>(
            '.comma-chat-user-bubble[data-outgoing-presentation="flying"]'
          ),
        ];
        maximumFlyingBubbleCount = Math.max(
          maximumFlyingBubbleCount,
          flyingBubbles.length
        );
        const bubblesByArticle = new Map<Element, number>();
        for (const currentBubble of flyingBubbles) {
          const currentArticle = currentBubble.closest(".comma-chat-message-user");
          if (currentArticle) {
            bubblesByArticle.set(
              currentArticle,
              (bubblesByArticle.get(currentArticle) ?? 0) + 1
            );
          }
          if (currentBubble === firstBubbleNode) {
            firstAnimationStartTime ??= firstAnimationNode.startTime;
            firstAnimationIdentityPreserved &&=
              currentBubble.getAnimations()[0] === firstAnimationNode &&
              firstAnimationNode.startTime === firstAnimationStartTime;
          }
          if (currentBubble === secondBubble) {
            secondBubbleMaximumHeight = Math.max(
              secondBubbleMaximumHeight,
              currentBubble.getBoundingClientRect().height
            );
            for (const currentAnimation of currentBubble.getAnimations()) {
              const effect = currentAnimation.effect;
              if (!(effect instanceof KeyframeEffect)) continue;
              secondBubbleMaximumKeyframeCount = Math.max(
                secondBubbleMaximumKeyframeCount,
                effect.getKeyframes().length
              );
            }
          }
        }
        maximumBubbleMultiplicity = Math.max(
          maximumBubbleMultiplicity,
          0,
          ...bubblesByArticle.values()
        );
        maximumRenderedBubbleTextCharacters = Math.max(
          maximumRenderedBubbleTextCharacters,
          [
            ...rapidFixtureRoot.querySelectorAll<HTMLElement>(
              ".comma-chat-user-bubble-content"
            ),
          ].reduce(
            (total, content) => total + Array.from(content.textContent ?? "").length,
            0
          )
        );
      }

      // oxlint-disable-next-line unicorn/consistent-function-scoping -- serialized into the browser context.
      async function nextFrame(count = 1) {
        for (let index = 0; index < count; index += 1) {
          await testClock().advanceFrames(1);
        }
      }
    },
    {
      firstText: rapidNormalOutgoingUserText,
      secondText: tallOutgoingUserText,
    }
  );
}

async function captureDelayedOutgoingActivityHandoff(page: Page) {
  await page.waitForFunction(() =>
    Boolean(window.delayedOutgoingActivityFixture?.route)
  );
  // The page clock stands still between frames: the fixture's delayed status,
  // the flight and every frame of the handoff fall at the same page time on
  // every run, however busy the machine.
  return captureDelayedHandoffFrames(page, testClock());
}

function captureDelayedHandoffFrames(page: Page, time: VirtualTime) {
  return page.evaluate(async () => {
    type Frame = {
      activity: ReturnType<typeof frame> | null;
      animationCount: number;
      animationCurrentTime: number | null;
      animationDuration: number | null;
      bubble: ReturnType<typeof frame> | null;
      bubbleCount: number;
      bubbleFixedTarget: ReturnType<typeof frameFromValues> | null;
      bubblePresentation: string | null;
      bubbleTransform: string | null;
      elapsedMs: number;
      phase: string;
      participantId: string | null;
      sameBubble: boolean;
      sameSlot: boolean;
      sameTurnAnchor: boolean;
      scrollHeight: number;
      scrollTop: number;
      slot: ReturnType<typeof frame> | null;
      statusAfterMessage: boolean;
      turnAnchor: ReturnType<typeof frame> | null;
      turnKey: string | null;
      viewportClientHeight: number;
    };

    const fixtureController = window.delayedOutgoingActivityFixture?.route;
    const root = document.querySelector<HTMLElement>(
      "[data-testid='delayed-activity-outgoing-route-fixture']"
    );
    if (!fixtureController || !root) {
      throw new Error("Delayed route Activity fixture was not ready.");
    }
    const delayedRoot = root;
    Object.assign(delayedRoot.style, {
      background: "var(--color-bg-primary)",
      height: "720px",
      left: "32px",
      margin: "0",
      position: "fixed",
      top: "32px",
      width: "960px",
      zIndex: "100",
    });

    fixtureController.reset();
    await nextFrame(3);
    const viewport = delayedRoot.querySelector<HTMLElement>(
      "[data-slot='scroll-area-viewport']"
    );
    if (!viewport) {
      throw new Error("Delayed route ScrollArea was not ready.");
    }
    const scrollViewport = viewport;
    scrollViewport.scrollTop = Math.max(
      0,
      scrollViewport.scrollHeight - scrollViewport.clientHeight
    );
    await nextFrame(2);
    scrollViewport.scrollTop = Math.max(
      0,
      scrollViewport.scrollHeight - scrollViewport.clientHeight
    );
    await nextFrame();
    const preSendScrollTop = scrollViewport.scrollTop;
    const preSendScrollHeight = scrollViewport.scrollHeight;
    const preSendViewportHeight = scrollViewport.clientHeight;

    const samples: Frame[] = [];
    let sendStarted = false;
    let sendStartedAt = performance.now();
    let firstBubble: HTMLElement | null = null;
    let firstSlot: HTMLElement | null = null;
    let firstTurnAnchor: HTMLElement | null = null;
    let bubbleIdentityPreserved = true;
    let slotIdentityPreserved = true;
    let turnAnchorIdentityPreserved = true;
    let maximumBubbleCount = 0;
    let animationStarted = false;
    let animationEndedAtMs: number | null = null;
    let activityAppearedAtMs: number | null = null;
    let lastFlyingRect: ReturnType<typeof frame> | null = null;
    let lastFlyingAnimationCurrentTime: number | null = null;
    let lastFlyingAnimationDuration: number | null = null;
    let lastFlyingTransform: string | null = null;
    let fixedTargetRect: ReturnType<typeof frameFromValues> | null = null;
    let firstSettledRect: ReturnType<typeof frame> | null = null;

    sample("pre-send");
    fixtureController.start();
    sendStartedAt = performance.now();
    sendStarted = true;

    const samplingDeadline = performance.now() + 3_000;
    while (performance.now() < samplingDeadline) {
      await nextFrame();
      sample();
      const elapsedAfterActivity =
        activityAppearedAtMs === null
          ? 0
          : (samples.at(-1)?.elapsedMs ?? 0) - activityAppearedAtMs;
      if (activityAppearedAtMs !== null && elapsedAfterActivity >= 520) break;
    }

    const lastSample = samples.at(-1);
    if (!lastSample) {
      throw new Error("Delayed route Activity emitted no samples.");
    }
    const finalRect = lastSample.bubble;
    if (!finalRect) {
      throw new Error("Delayed route user bubble disappeared.");
    }
    const bubbleSamples = samples.filter(
      (sampledFrame): sampledFrame is Frame & { bubble: ReturnType<typeof frame> } =>
        sampledFrame.bubble !== null && sampledFrame.elapsedMs >= 0
    );
    const postAnimationSamples =
      animationEndedAtMs === null
        ? []
        : bubbleSamples.filter(
            (sampledFrame) => sampledFrame.elapsedMs >= animationEndedAtMs! - 1
          );
    const postAnimationTops = postAnimationSamples.map(
      (sampledFrame) => sampledFrame.bubble.top
    );
    const postAnimationBottoms = postAnimationSamples.map(
      (sampledFrame) => sampledFrame.bubble.bottom
    );
    let longestStationaryAwayMs = 0;
    let stationaryAnchor: (typeof bubbleSamples)[number] | null = null;
    for (const sampledFrame of bubbleSamples) {
      const distanceFromFinal = rectDelta(sampledFrame.bubble, finalRect);
      if (distanceFromFinal <= 1) {
        stationaryAnchor = null;
        continue;
      }
      if (
        !stationaryAnchor ||
        rectDelta(stationaryAnchor.bubble, sampledFrame.bubble) > 0.5
      ) {
        stationaryAnchor = sampledFrame;
        continue;
      }
      longestStationaryAwayMs = Math.max(
        longestStationaryAwayMs,
        sampledFrame.elapsedMs - stationaryAnchor.elapsedMs
      );
    }

    const phaseSummary = Object.fromEntries(
      [...new Set(samples.map((sampledFrame) => sampledFrame.phase))].map(
        (phaseName) => {
          const phaseSamples = samples.filter(
            (sampledFrame) => sampledFrame.phase === phaseName
          );
          const phaseBubbleSamples = phaseSamples.filter(
            (
              sampledFrame
            ): sampledFrame is Frame & { bubble: ReturnType<typeof frame> } =>
              sampledFrame.bubble !== null
          );
          return [
            phaseName,
            {
              bubbleBottomRange:
                phaseBubbleSamples.length === 0
                  ? 0
                  : range(
                      phaseBubbleSamples.map(
                        (sampledFrame) => sampledFrame.bubble.bottom
                      )
                    ),
              bubbleTopRange:
                phaseBubbleSamples.length === 0
                  ? 0
                  : range(
                      phaseBubbleSamples.map((sampledFrame) => sampledFrame.bubble.top)
                    ),
              firstElapsedMs: phaseSamples[0]?.elapsedMs ?? null,
              firstBubble: phaseBubbleSamples[0]?.bubble ?? null,
              firstFixedTarget:
                phaseSamples.find((sampledFrame) => sampledFrame.bubbleFixedTarget)
                  ?.bubbleFixedTarget ?? null,
              firstScrollHeight: phaseSamples[0]?.scrollHeight ?? null,
              firstScrollTop: phaseSamples[0]?.scrollTop ?? null,
              firstSlot: phaseSamples.find((sampledFrame) => sampledFrame.slot)?.slot,
              firstTurnAnchor: phaseSamples.find(
                (sampledFrame) => sampledFrame.turnAnchor
              )?.turnAnchor,
              lastBubble: phaseBubbleSamples.at(-1)?.bubble ?? null,
              lastFixedTarget:
                phaseSamples.findLast((sampledFrame) => sampledFrame.bubbleFixedTarget)
                  ?.bubbleFixedTarget ?? null,
              lastElapsedMs: phaseSamples.at(-1)?.elapsedMs ?? null,
              lastScrollHeight: phaseSamples.at(-1)?.scrollHeight ?? null,
              lastScrollTop: phaseSamples.at(-1)?.scrollTop ?? null,
              lastSlot: phaseSamples.findLast((sampledFrame) => sampledFrame.slot)
                ?.slot,
              lastTurnAnchor: phaseSamples.findLast(
                (sampledFrame) => sampledFrame.turnAnchor
              )?.turnAnchor,
              participantIds: [
                ...new Set(
                  phaseSamples.map((sampledFrame) => sampledFrame.participantId)
                ),
              ],
              samples: phaseSamples.length,
              scrollHeightRange: range(
                phaseSamples.map((sampledFrame) => sampledFrame.scrollHeight)
              ),
              scrollTopRange: range(
                phaseSamples.map((sampledFrame) => sampledFrame.scrollTop)
              ),
              slotTopRange: range(
                phaseSamples.flatMap((sampledFrame) =>
                  sampledFrame.slot ? [sampledFrame.slot.top] : []
                )
              ),
              turnAnchorTopRange: range(
                phaseSamples.flatMap((sampledFrame) =>
                  sampledFrame.turnAnchor ? [sampledFrame.turnAnchor.top] : []
                )
              ),
              viewportBlockSizes: [
                ...new Set(
                  phaseSamples.map((sampledFrame) => sampledFrame.viewportClientHeight)
                ),
              ],
            },
          ];
        }
      )
    );
    const activityOwnerSamples = samples.filter(
      (sampledFrame) => sampledFrame.activity !== null
    );

    return {
      activityAppeared: activityAppearedAtMs !== null,
      activityAppearedAtMs: rounded(activityAppearedAtMs),
      activityAppearedBefore800Ms: samples.some(
        (sampledFrame) =>
          sampledFrame.activity !== null &&
          sampledFrame.elapsedMs >= 0 &&
          sampledFrame.elapsedMs < 800
      ),
      participantStatusAfterMessages:
        activityOwnerSamples.length > 0 &&
        activityOwnerSamples.every((sampledFrame) => sampledFrame.statusAfterMessage),
      animationEndedAtMs: rounded(animationEndedAtMs),
      animationStarted,
      bubbleIdentityPreserved,
      collapsedBubbleHeight: rounded(finalRect.height) ?? 0,
      fixedTargetRect,
      handoffEdgeDelta:
        fixedTargetRect && firstSettledRect
          ? (rounded(rectDelta(fixedTargetRect, firstSettledRect)) ??
            Number.POSITIVE_INFINITY)
          : Number.POSITIVE_INFINITY,
      initialActivityAbsent: samples[0]?.activity === null,
      longestStationaryAwayMs: rounded(longestStationaryAwayMs) ?? 0,
      lastFlyingAnimationCurrentTime: rounded(lastFlyingAnimationCurrentTime),
      lastFlyingAnimationDuration: rounded(lastFlyingAnimationDuration),
      lastFlyingRemainingMs:
        lastFlyingAnimationCurrentTime === null || lastFlyingAnimationDuration === null
          ? null
          : (rounded(lastFlyingAnimationDuration - lastFlyingAnimationCurrentTime) ??
            null),
      lastFlyingToSettledSampleDelta:
        lastFlyingRect && firstSettledRect
          ? (rounded(rectDelta(lastFlyingRect, firstSettledRect)) ?? null)
          : null,
      lastFlyingTransform,
      maximumBubbleCount,
      observedAfterActivityMs:
        activityAppearedAtMs === null
          ? 0
          : (rounded(lastSample.elapsedMs - activityAppearedAtMs) ?? 0),
      phaseSummary,
      participantIds: [
        ...new Set(
          activityOwnerSamples.map((sampledFrame) => sampledFrame.participantId)
        ),
      ],
      postAnimationBottomRange: rounded(range(postAnimationBottoms)) ?? 0,
      postAnimationTopRange: rounded(range(postAnimationTops)) ?? 0,
      preSendAtBottom:
        Math.abs(preSendScrollHeight - preSendViewportHeight - preSendScrollTop) <= 1,
      preSendOverflowed: preSendScrollHeight > preSendViewportHeight + 1,
      preSendScrollHeight,
      preSendScrollTop: rounded(preSendScrollTop) ?? preSendScrollTop,
      preSendViewportHeight,
      samples,
      slotIdentityPreserved,
      turnAnchorIdentityPreserved,
    };

    function sample(forcedPhase?: string) {
      const elapsedMs = sendStarted ? performance.now() - sendStartedAt : -1;
      const article = delayedRoot.querySelector<HTMLElement>(
        "[data-message-id='delayed-activity-route-pending']"
      );
      const bubble = article?.querySelector<HTMLElement>(".comma-chat-user-bubble");
      const slot = article?.querySelector<HTMLElement>(".comma-chat-user-bubble-slot");
      const turnAnchor = article?.closest<HTMLElement>(
        "[data-chat-turn-anchor][data-turn-key]"
      );
      const activity = delayedRoot.querySelector<HTMLElement>(
        ".comma-chat-activity-slot[data-active='true']"
      );
      if (bubble && !firstBubble) firstBubble = bubble;
      if (slot && !firstSlot) firstSlot = slot;
      if (turnAnchor && !firstTurnAnchor) firstTurnAnchor = turnAnchor;
      if (bubble && firstBubble && bubble !== firstBubble) {
        bubbleIdentityPreserved = false;
      }
      if (slot && firstSlot && slot !== firstSlot) slotIdentityPreserved = false;
      if (turnAnchor && firstTurnAnchor && turnAnchor !== firstTurnAnchor) {
        turnAnchorIdentityPreserved = false;
      }
      const presentation = bubble?.dataset.outgoingPresentation ?? null;
      const currentAnimation = bubble?.getAnimations()[0];
      const animationDuration = currentAnimation
        ? Number(currentAnimation.effect?.getTiming().duration)
        : null;
      const fixedTarget = bubble ? flightTarget(bubble) : null;
      if (presentation === "flying") {
        animationStarted = true;
        if (bubble) {
          lastFlyingRect = frame(bubble);
          lastFlyingAnimationCurrentTime =
            typeof currentAnimation?.currentTime === "number"
              ? currentAnimation.currentTime
              : null;
          lastFlyingAnimationDuration = animationDuration;
          lastFlyingTransform = getComputedStyle(bubble).transform;
          fixedTargetRect ??= fixedTarget;
        }
      } else if (animationStarted && animationEndedAtMs === null && bubble) {
        animationEndedAtMs = elapsedMs;
        firstSettledRect = frame(bubble);
      }
      if (activity && activityAppearedAtMs === null) {
        activityAppearedAtMs = elapsedMs;
      }
      const bubbleCount =
        article?.querySelectorAll(":scope .comma-chat-user-bubble").length ?? 0;
      maximumBubbleCount = Math.max(maximumBubbleCount, bubbleCount);
      const phase =
        forcedPhase ??
        (!bubble
          ? "waiting-bubble"
          : presentation === "flying"
            ? activity
              ? "flying-with-activity"
              : "flying-before-activity"
            : activity
              ? "settled-with-activity"
              : animationStarted
                ? "settled-before-activity"
                : "destination-before-flight");
      samples.push({
        activity: activity ? frame(activity) : null,
        animationCount: bubble?.getAnimations().length ?? 0,
        animationCurrentTime:
          typeof currentAnimation?.currentTime === "number"
            ? currentAnimation.currentTime
            : null,
        animationDuration,
        bubble: bubble ? frame(bubble) : null,
        bubbleCount,
        bubbleFixedTarget: fixedTarget,
        bubblePresentation: presentation,
        bubbleTransform: bubble ? getComputedStyle(bubble).transform : null,
        elapsedMs: rounded(elapsedMs) ?? elapsedMs,
        phase,
        participantId: delayedRoot.dataset.participantId || null,
        sameBubble: !bubble || !firstBubble || bubble === firstBubble,
        sameSlot: !slot || !firstSlot || slot === firstSlot,
        sameTurnAnchor:
          !turnAnchor || !firstTurnAnchor || turnAnchor === firstTurnAnchor,
        scrollHeight: scrollViewport.scrollHeight,
        scrollTop: rounded(scrollViewport.scrollTop) ?? scrollViewport.scrollTop,
        slot: slot ? frame(slot) : null,
        statusAfterMessage:
          !activity ||
          !article ||
          Boolean(
            article.compareDocumentPosition(activity) & Node.DOCUMENT_POSITION_FOLLOWING
          ),
        turnAnchor: turnAnchor ? frame(turnAnchor) : null,
        turnKey: turnAnchor?.dataset.turnKey ?? null,
        viewportClientHeight: scrollViewport.clientHeight,
      });
    }

    // oxlint-disable-next-line unicorn/consistent-function-scoping -- serialized into the browser context.
    function frame(element: Element) {
      const rect = element.getBoundingClientRect();
      return {
        bottom: rounded(rect.bottom) ?? rect.bottom,
        height: rounded(rect.height) ?? rect.height,
        left: rounded(rect.left) ?? rect.left,
        right: rounded(rect.right) ?? rect.right,
        top: rounded(rect.top) ?? rect.top,
        width: rounded(rect.width) ?? rect.width,
      };
    }

    // oxlint-disable-next-line unicorn/consistent-function-scoping -- serialized into the browser context.
    function flightTarget(element: HTMLElement) {
      if (element.dataset.outgoingPresentation !== "flying") return null;
      const left = Number.parseFloat(element.style.left);
      const top = Number.parseFloat(element.style.top);
      const width = Number.parseFloat(element.style.width);
      const height = Number.parseFloat(element.style.height);
      return [left, top, width, height].every(Number.isFinite)
        ? frameFromValues(left, top, width, height)
        : null;
    }

    // oxlint-disable-next-line unicorn/consistent-function-scoping -- serialized into the browser context.
    function frameFromValues(left: number, top: number, width: number, height: number) {
      return {
        bottom: rounded(top + height) ?? top + height,
        height: rounded(height) ?? height,
        left: rounded(left) ?? left,
        right: rounded(left + width) ?? left + width,
        top: rounded(top) ?? top,
        width: rounded(width) ?? width,
      };
    }

    // oxlint-disable-next-line unicorn/consistent-function-scoping -- serialized into the browser context.
    function rectDelta(
      first: ReturnType<typeof frame>,
      second: ReturnType<typeof frame>
    ) {
      return Math.max(
        Math.abs(first.bottom - second.bottom),
        Math.abs(first.left - second.left),
        Math.abs(first.right - second.right),
        Math.abs(first.top - second.top)
      );
    }

    // oxlint-disable-next-line unicorn/consistent-function-scoping -- serialized into the browser context.
    function range(values: readonly number[]) {
      return values.length === 0 ? 0 : Math.max(...values) - Math.min(...values);
    }

    // oxlint-disable-next-line unicorn/consistent-function-scoping -- serialized into the browser context.
    function rounded(value: number | null) {
      return value === null ? null : Number(value.toFixed(2));
    }

    async function nextFrame(count = 1) {
      await time.advanceFrames(count);
    }
  });
}

const longOutgoingUserText = [
  "实现位置与序列帧验证：混合CJK内容必须在飞行、回摆和落位后始终留在同一个气泡内。",
  "/Users/zanwei.guo/.codex/worktrees/8bec/comma/clients/packages/app/src/components/chat/ConversationThread.tsx:1156/ThisSegmentHasNoNaturalBreakOpportunityAndMustStillRemainInsideTheBubbleContainer",
  "https://example.com/conversations/user-bubble-animation?continuity=ThisQueryValueHasNoNaturalBreakOpportunityAndMustNeverEscapeTheRenderedBubbleContainer",
].join("\n");

const rapidNormalOutgoingUserText = "First normal message keeps its spring owner.";

const tallOutgoingUserText = Array.from({ length: 400 }, () => "行").join("\n");

async function verticalOffset(
  viewport: ReturnType<Page["locator"]>,
  item: ReturnType<Page["locator"]>
) {
  const [viewportBox, itemBox] = await Promise.all([
    viewport.boundingBox(),
    item.boundingBox(),
  ]);
  if (!viewportBox || !itemBox) {
    throw new Error("Conversation turn geometry is unavailable.");
  }
  return itemBox.y - viewportBox.y;
}

async function setMarkdownContent(page: Page, content: string, final: boolean) {
  await page.waitForFunction(() => Boolean(window.markdownStreamFixture));
  await page.evaluate(
    ({ nextContent, nextFinal }) => {
      window.markdownStreamFixture?.setContent(nextContent, nextFinal);
    },
    { nextContent: content, nextFinal: final }
  );
}

async function setMarkdownTheme(page: Page, theme: "Dark mode" | "Light mode") {
  await page.waitForFunction(() => Boolean(window.markdownStreamFixture));
  await page.evaluate((nextTheme) => {
    window.markdownStreamFixture?.setTheme(nextTheme);
  }, theme);
}

test("the send failure and the model failure print the same notice card", async ({
  page,
}) => {
  await page.goto(`${fixtureUrl}?fixture=notice-parity-fixture`);
  await page.evaluate(() => document.fonts.ready);
  const fixture = page.getByTestId("notice-parity-fixture");
  // The send-failure row arrives on a 200ms translate. A rect read while that
  // transform is still a fraction of a pixel from rest carries the float
  // rounding into the height (43.99994 for 44), so the cards are read once it
  // has landed.
  await fixture
    .locator('[data-testid="chat-failed-row"]')
    .evaluate((row) =>
      stepUntilSettled(
        Promise.all(row.getAnimations().map((animation) => animation.finished))
      )
    );

  const readNoticeCard = (selector: string) =>
    fixture.locator(selector).evaluate((card) => {
      const style = getComputedStyle(card);
      const icon = card.querySelector<SVGElement>(".comma-chat-notice-card-icon");
      if (!icon) throw new Error("The notice card has no status icon.");
      const iconRect = icon.getBoundingClientRect();
      const cardRect = card.getBoundingClientRect();
      const actions = card.querySelector<HTMLElement>(
        ".comma-chat-notice-card-actions"
      );
      const copy = card.querySelector<HTMLElement>(".comma-chat-notice-card-copy");
      const actionsRect = actions?.getBoundingClientRect();
      const copyRect = copy?.getBoundingClientRect();
      return {
        actions:
          actions && actionsRect && copyRect
            ? {
                bottomInset: cardRect.bottom - actionsRect.bottom,
                copyGap: actionsRect.top - copyRect.bottom,
                firstActionInset:
                  (actions.querySelector("button")?.getBoundingClientRect().left ??
                    Number.NaN) - copyRect.left,
                labels: Array.from(actions.querySelectorAll("button"), (button) =>
                  button.textContent?.trim()
                ),
              }
            : null,
        frame: {
          alignItems: style.alignItems,
          background: style.backgroundColor,
          borderColor: style.borderTopColor,
          borderRadius: style.borderStartStartRadius,
          borderWidth: style.borderTopWidth,
          boxShadow: style.boxShadow,
          color: style.color,
          fontSize: style.fontSize,
          gap: style.columnGap,
          iconColor: getComputedStyle(icon).color,
          iconSize: `${iconRect.width}x${iconRect.height}`,
          letterSpacing: style.letterSpacing,
          lineHeight: style.lineHeight,
          minHeight: style.minHeight,
          overflow: style.overflow,
          paddingBlock: `${style.paddingBlockStart} ${style.paddingBlockEnd}`,
          paddingInline: `${style.paddingInlineStart} ${style.paddingInlineEnd}`,
          width: cardRect.width,
        },
        height: cardRect.height,
        iconToFirstLine: copyRect
          ? (iconRect.top + iconRect.bottom) / 2 -
            (copyRect.top + Number.parseFloat(style.lineHeight) / 2)
          : null,
        // How far the copy sits inside the card's padding box: never negative
        // when the card grows with its copy instead of clipping it.
        copyInset: copyRect
          ? {
              top:
                copyRect.top -
                (cardRect.top + Number.parseFloat(style.paddingBlockStart)),
              bottom:
                cardRect.bottom -
                Number.parseFloat(style.paddingBlockEnd) -
                copyRect.bottom,
            }
          : null,
      };
    });

  const sendFailure = await readNoticeCard('[data-testid="chat-failed-row"]');
  const modelFailure = await readNoticeCard(
    '.comma-ai-activity[data-status="failed"] .comma-ai-activity-summary-shell'
  );
  const activitySlot = fixture.getByTestId("participant-status-slot");

  // The frame stays shared even though the send failure now stacks an actions
  // row beneath its copy. The model failure keeps the 44px floor and grows
  // with its copy (its time and cause can wrap it) without clipping it.
  expect(modelFailure.frame).toEqual(sendFailure.frame);
  expect(modelFailure.height).toBeGreaterThanOrEqual(43.95);
  expect(modelFailure.copyInset?.top).toBeGreaterThanOrEqual(-0.05);
  expect(modelFailure.copyInset?.bottom).toBeGreaterThanOrEqual(-0.05);
  expect(sendFailure.height).toBeCloseTo(68, 1);
  expect(sendFailure.height).toBeGreaterThan(modelFailure.height);
  expect(modelFailure.actions).toBeNull();
  expect(sendFailure.actions).toMatchObject({ labels: ["Retry", "Discard"] });
  expect(sendFailure.actions?.copyGap).toBeCloseTo(2, 1);
  expect(sendFailure.actions?.bottomInset).toBeCloseTo(9, 1);
  // The icon centres on the copy's line instead of centring on the two rows, and
  // the leading Retry button starts where the copy does.
  expect(sendFailure.iconToFirstLine).toBeCloseTo(0, 1);
  expect(modelFailure.iconToFirstLine).toBeCloseTo(0, 1);
  expect(sendFailure.actions?.firstActionInset).toBeCloseTo(0, 1);

  // Avatars communicate active participants. Once the row becomes a failure
  // notice, the notice owns the full column and its slot owns the full card.
  await expect(fixture.locator(".comma-chat-activity-avatars")).toHaveCount(0);
  const singleLineGeometry = await activitySlot.evaluate((slot) => {
    const card = slot.querySelector<HTMLElement>(".comma-chat-notice-card");
    if (!card) throw new Error("The activity slot has no notice card.");
    const slotRect = slot.getBoundingClientRect();
    const cardRect = card.getBoundingClientRect();
    return {
      cardBottom: cardRect.bottom,
      cardHeight: cardRect.height,
      cardTop: cardRect.top,
      slotBottom: slotRect.bottom,
      slotHeight: slotRect.height,
      slotTop: slotRect.top,
    };
  });
  expect(singleLineGeometry.slotHeight).toBeCloseTo(modelFailure.height, 1);
  expect(singleLineGeometry.slotTop).toBeLessThanOrEqual(singleLineGeometry.cardTop);
  expect(singleLineGeometry.slotBottom).toBeGreaterThanOrEqual(
    singleLineGeometry.cardBottom
  );

  // A narrow conversation makes the model failure wrap. The error slot grows
  // with it instead of clipping or letting the card overlap the next row.
  await fixture.evaluate((element) => {
    element.style.width = "320px";
  });
  const wrappedGeometry = await activitySlot.evaluate((slot) => {
    const card = slot.querySelector<HTMLElement>(".comma-chat-notice-card");
    if (!card) throw new Error("The activity slot has no notice card.");
    const slotRect = slot.getBoundingClientRect();
    const cardRect = card.getBoundingClientRect();
    return {
      cardBottom: cardRect.bottom,
      cardHeight: cardRect.height,
      slotBottom: slotRect.bottom,
      slotHeight: slotRect.height,
    };
  });
  expect(wrappedGeometry.cardHeight).toBeGreaterThan(modelFailure.height);
  // Plain copy of several lines leaves the icon on the first one.
  const wrappedFailure = await readNoticeCard(
    '.comma-ai-activity[data-status="failed"] .comma-ai-activity-summary-shell'
  );
  expect(wrappedFailure.iconToFirstLine).toBeCloseTo(0, 1);
  expect(wrappedGeometry.slotHeight).toBeCloseTo(wrappedGeometry.cardHeight, 1);
  expect(wrappedGeometry.slotBottom).toBeGreaterThanOrEqual(wrappedGeometry.cardBottom);
});
