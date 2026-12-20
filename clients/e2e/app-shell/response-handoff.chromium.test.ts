import type { ChatMessage, ConversationChannelState } from "@comma/core/chat";
import { fixtureMount } from "./support/fixture";
import { waitForSettledMotion } from "./support/motion";
import { expect, test, type Page, useFixture } from "./support/page";
import { stepUntilSettled } from "./support/virtual-time";

// The real ConversationView and its Thread, on the test clock.
useFixture(
  fixtureMount(new URL("./fixtures/response-handoff/src/main.tsx", import.meta.url)),
  {
    // Highlighting runs in the page, not a worker each page would load.
    pageInit: () => {
      Reflect.deleteProperty(window, "Worker");
    },
    // The highlighter's languages and themes load before the tests.
    warmUp: [
      async (page) => {
        await openSurface(page);
        const code =
          "```ts\nconst a = 1\n```\n\n```js\nconst b = 2\n```\n\n```\nplain\n```";
        for (const colorScheme of ["light", "dark"] as const) {
          await page.emulateMedia({ colorScheme });
          await show(page, {
            messages: [message(`warm-${colorScheme}`, "assistant", code)],
          });
          await expect(page.locator(".shiki .line > span").first()).toBeVisible();
        }
      },
    ],
  }
);
const fixtureUrl = "http://fixture.test/";

test("channel activity preserves the normal thinking position with and without history", async ({
  page,
}) => {
  for (const history of [false, true]) {
    await openSurface(page);
    const messages = history
      ? [message("existing-question", "user", "Please check my schedule")]
      : [];
    await show(page, {
      messages,
      participantStatus: {
        conversationId: "handoff",
        participantId: "router",
        state: "active",
        status: "is thinking...",
        updatedAt: 1,
      },
    });
    const slot = page.getByTestId("participant-status-slot");
    await expect(slot).toBeInViewport({ ratio: 1 });
    if (!history) {
      const empty = page.getByTestId("chat-empty");
      await expect(empty).toBeInViewport({ ratio: 1 });
      const emptyBounds = await empty.boundingBox();
      const statusBounds = await slot.boundingBox();
      expect(statusBounds!.y).toBeGreaterThanOrEqual(
        emptyBounds!.y + emptyBounds!.height
      );
    }
    const normalPosition = await slot.boundingBox();
    for (const workingProvider of ["wechat", "telegram", "signal"] as const) {
      await show(page, {
        messages,
        participantStatus: {
          conversationId: "handoff",
          participantId: "router",
          state: "active",
          status: "is thinking...",
          updatedAt: 2,
          workingProvider,
        },
      });
      await expect(
        slot.locator(`[data-working-provider="${workingProvider}"]`)
      ).toBeInViewport({ ratio: 1 });
      const channelPosition = await slot.boundingBox();
      expect(channelPosition!.x).toBeCloseTo(normalPosition!.x, 0);
      expect(channelPosition!.y).toBeCloseTo(normalPosition!.y, 0);
      await page.waitForTimeout(800);
    }
  }
});

test("Salix slash commands insert editable text and send only on confirmation", async ({
  page,
}) => {
  await openSurface(page);
  const editor = page.getByRole("textbox");
  await editor.fill("/");
  for (const command of ["status", "compact", "help", "ls", "cat"]) {
    await expect(
      page.getByRole("option", { name: new RegExp(`^/${command}\\b`) })
    ).toBeVisible();
  }
  const statusRow = page.getByRole("option", { name: /^\/status\b/ });
  await waitForSettledMotion(page.locator(".comma-ai-input-menu"));
  const spacing = await statusRow.evaluate((row) => {
    const [label, description] = Array.from(row.children);
    const style = getComputedStyle(row);
    return {
      gap:
        description!.getBoundingClientRect().left -
        label!.getBoundingClientRect().right,
      token: Number.parseFloat(style.getPropertyValue("--spacing-xs")),
    };
  });
  expect(spacing.token).toBe(4);
  expect(spacing.gap).toBeCloseTo(spacing.token, 1);
  await editor.fill("/status");
  await expect(
    page.getByRole("option", { name: "/status", exact: false })
  ).toBeVisible();
  await editor.press("Enter");
  await expect(editor).toHaveText("<salix-command>status</salix-command>");
  expect(
    await page.evaluate(
      () => (window as unknown as { lastSentText?: string }).lastSentText
    )
  ).toBeUndefined();
  await editor.press("Enter");
  await expect
    .poll(() =>
      page.evaluate(() => (window as unknown as { lastSentText?: string }).lastSentText)
    )
    .toBe("<salix-command>status</salix-command>");
  await expect(
    page.locator('[data-message-id="sent-0"] .comma-chat-user-bubble')
  ).toHaveText("/status");

  await editor.fill("/cat");
  await page.getByRole("option", { name: "/cat", exact: false }).click();
  await expect(editor).toHaveText("<salix-command>cat /path/to/file</salix-command>");
  await expect(editor.locator("[data-ai-input-token]")).toHaveCount(0);
  await editor.fill("<salix-command>cat /notes.md</salix-command>");
  await expect(editor).toHaveText("<salix-command>cat /notes.md</salix-command>");
});

test("Salix sent commands display like skills after history reload", async ({
  page,
}) => {
  await openSurface(page);
  await show(page, {
    messages: [
      message("saved-command", "user", "<salix-command>compact</salix-command>"),
    ],
  });
  const bubble = page.locator(
    '[data-message-id="saved-command"] .comma-chat-user-bubble'
  );
  await expect(bubble).toHaveText("/compact");
});

test("Salix slash commands are not advertised in Task conversations", async ({
  page,
}) => {
  await openSurface(page);
  await show(page, {
    conversation: {
      id: "task-slash",
      group_id: "group",
      kind: "agent_task",
      title: "Task",
      status: "active",
      updated_at: 1,
    },
  });
  await page.getByRole("textbox").fill("/status");
  await expect(page.getByRole("listbox")).toBeVisible();
  await expect(page.getByRole("option", { name: "/status", exact: false })).toHaveCount(
    0
  );
});

const user = message("user-1", "user", "Please explain how the reply should appear.");
const owner = {
  conversationId: "handoff",
  participantId: "router",
  state: "active" as const,
  status: "is thinking...",
  updatedAt: 1,
};
const draft = {
  conversationId: "handoff",
  draftId: "draft-1",
  responseKey: "response-1",
  sourceMessageIds: [user.messageId],
  status: "streaming" as const,
  text: "",
};

for (const historySize of [0, 40]) {
  test(`route: sending while participants think preserves the existing bottom reserve (${historySize} history pairs)`, async ({
    page,
  }) => {
    await openSurface(page);
    await page.emulateMedia({ reducedMotion: "no-preference" });
    await show(page, {
      messages: [
        ...Array.from({ length: historySize }, (_, index) => [
          message(`older-user-${index}`, "user", `Earlier question ${index}`),
          message(
            `older-reply-${index}`,
            "assistant",
            `Earlier answer ${index}. `.repeat(8)
          ),
        ]).flat(),
        message("context", "assistant", "Previous context. ".repeat(100)),
        user,
      ],
      participantStatuses: [
        owner,
        { ...owner, participantId: "worker", actorRole: "worker", name: "Worker" },
      ],
    });
    const composer = page.locator(".comma-chat-composer");
    for (let attempt = 0; attempt < 2; attempt++) {
      await composer.getByRole("textbox").fill("A message while thinking.");
      const probe = await page.evaluateHandle(() => {
        const samples: {
          minimum: number;
          padding: number;
          tailHeight: number;
          previousY: number;
          destinationY: number | undefined;
        }[] = [];
        let frame = 0;
        const sample = () => {
          const turn = document.querySelector<HTMLElement>(
            '.comma-chat-turn-shell[data-chat-latest-turn="true"]'
          );
          if (turn) {
            const style = getComputedStyle(turn);
            samples.push({
              destinationY: Number.parseFloat(
                turn.querySelector<HTMLElement>('[data-outgoing-presentation="flying"]')
                  ?.style.top ?? "NaN"
              ),
              minimum: parseFloat(style.minHeight),
              padding: parseFloat(style.paddingBottom),
              tailHeight:
                turn.closest(".comma-chat-column")!.getBoundingClientRect().bottom -
                document
                  .querySelector('article[data-message-id="user-1"]')!
                  .getBoundingClientRect().top,
              previousY: document
                .querySelector('article[data-message-id="user-1"]')!
                .getBoundingClientRect().top,
            });
          }
          frame = requestAnimationFrame(sample);
        };
        sample();
        return {
          async finish() {
            await new Promise((resolve) => setTimeout(resolve, 1200));
            cancelAnimationFrame(frame);
            return samples;
          },
        };
      });
      await composer.getByRole("button", { name: /Send/ }).click();
      const samples = await stepUntilSettled(
        probe.evaluate((capture) => capture.finish())
      );
      expect(samples.length).toBeGreaterThan(5);
      const destinations = samples.flatMap((sample) =>
        !Number.isFinite(sample.destinationY) ? [] : [sample.destinationY!]
      );
      expect(destinations.length).toBeGreaterThan(5);
      const landed = await page
        .locator(
          '.comma-chat-turn-shell[data-chat-latest-turn="true"] .comma-chat-user-bubble-slot'
        )
        .last()
        .boundingBox();
      expect(
        Math.abs(destinations.at(-1)! - landed!.y),
        "the fixed flight endpoint matches the final layout without a second push"
      ).toBeLessThan(1);
      expect(
        Math.max(...destinations) - Math.min(...destinations),
        "the landing position stays fixed throughout the flight"
      ).toBeLessThan(1);
      // The anchor's scroll eases out as the column's glide: the previous
      // message only climbs, and never jumps back down mid-flight.
      for (let index = 1; index < samples.length; index++) {
        expect(
          samples[index]!.previousY - samples[index - 1]!.previousY,
          "the previous message does not move back down"
        ).toBeLessThan(1);
      }
      expect(
        Math.max(
          ...samples.map((sample) => Math.abs(sample.previousY - samples[0]!.previousY))
        )
      ).toBeLessThan(250);
      expect(
        Math.min(...samples.map((sample) => sample.tailHeight))
      ).toBeGreaterThanOrEqual(samples[0]!.tailHeight - 1);
      expect(
        samples.every((sample) => sample.minimum === 0 || sample.minimum >= 199),
        "the latest turn's reserve is laid out at once, never animated"
      ).toBe(true);
      await expect(page.getByTestId("participant-status-slot")).toHaveAttribute(
        "data-active",
        "true"
      );
    }
  });
}

test("route: a visible reply target aligns to the top inset without flashing or trimming history", async ({
  page,
}) => {
  await openSurface(page);
  await show(page, { messages: replyNavigationMessages(false) });
  await page.evaluate(() => document.fonts.ready.then(() => undefined));
  const target = page.locator('article[data-message-id="navigation-B"]');
  const preview = page.locator('[data-reply-preview-target="navigation-B"]');
  await expect(preview).toBeInViewport();
  await expect(target).toBeInViewport({ ratio: 1 });
  const observation = await observeReplyNavigation(page, "navigation-B");
  await preview.click();
  await expect(target).toBeFocused();
  const samples = await stepUntilSettled(
    observation.evaluate((capture) => capture.finish())
  );
  const remainingScroll = await page
    .getByRole("log")
    .evaluate((node) => node.scrollHeight - node.clientHeight - node.scrollTop);
  expect(
    Math.min(Math.abs(samples.at(-1)!.topInsetOffset), Math.abs(remainingScroll))
  ).toBeLessThan(2);
  expect(new Set(samples.map((sample) => sample.firstMessage)).size).toBe(1);
  expect(samples.every((sample) => !sample.highlighted)).toBe(true);
  await expect(target).toHaveCSS("outline-style", "none");
});

test("route: an offscreen reply target scrolls smoothly to the reading area and stays there", async ({
  page,
}) => {
  await openSurface(page);
  await show(page, { messages: replyNavigationMessages(true) });
  const target = page.locator('article[data-message-id="navigation-B"]');
  const preview = page.locator('[data-reply-preview-target="navigation-B"]');
  const viewport = page.getByRole("log");
  await viewport.hover();
  await page.mouse.wheel(0, 10000);
  await expect(preview).toBeInViewport();
  await expect(target).not.toBeInViewport();
  const observation = await observeReplyNavigation(page, "navigation-B");
  await preview.click();
  await expect(target).toBeFocused();
  const samples = await stepUntilSettled(
    observation.evaluate((capture) => capture.finish())
  );
  const first = samples[0]!;
  const last = samples.at(-1)!;
  expect(Math.abs(last.topInsetOffset)).toBeLessThan(2);
  expect(new Set(samples.map((sample) => sample.firstMessage)).size).toBe(1);
  const intermediates = samples.filter(
    (sample) => sample.y > first.y + 2 && sample.y < last.y - 2
  );
  expect(new Set(intermediates.map((sample) => sample.y)).size).toBeGreaterThan(2);
  expect(samples.slice(-8).every((sample) => Math.abs(sample.y - last.y) < 1)).toBe(
    true
  );
  await expect(target).toBeInViewport({ ratio: 1 });
});

test("route: reply navigation respects reduced motion and holds position when a reply arrives", async ({
  page,
}) => {
  await page.emulateMedia({ reducedMotion: "reduce" });
  await openSurface(page);
  const messages = replyNavigationMessages(true);
  await show(page, { messages });
  const target = page.locator('article[data-message-id="navigation-B"]');
  const preview = page.locator('[data-reply-preview-target="navigation-B"]');
  // The thread has rendered the messages before the key reaches it.
  await expect(page.locator('article[data-message-id="navigation-D"]')).toBeAttached();
  await page.getByRole("log").press("End");
  await expect(preview).toBeInViewport();
  const observation = await observeReplyNavigation(page, "navigation-B");
  await preview.click();
  const samples = await stepUntilSettled(
    observation.evaluate((capture) => capture.finish())
  );
  const last = samples.at(-1)!;
  expect(Math.abs(last.topInsetOffset)).toBeLessThan(2);
  expect(
    new Set(samples.map((sample) => Math.round(sample.y))).size
  ).toBeLessThanOrEqual(2);
  const settled = await observeReplyNavigation(page, "navigation-B");
  await show(page, {
    messages: [
      ...messages,
      message("navigation-new-reply", "assistant", "New update. ".repeat(80)),
    ],
  });
  await expect(page.locator('[data-message-id="navigation-new-reply"]')).toHaveCount(1);
  const afterReply = await stepUntilSettled(
    settled.evaluate((capture) => capture.finish())
  );
  expect(afterReply.every((sample) => Math.abs(sample.y - last.y) < 1)).toBe(true);
  await expect(target).toBeFocused();
});

for (const reducedMotion of [false, true]) {
  test(`route: a reply near the mounted history boundary gains enough context for its top inset (${reducedMotion ? "reduced" : "smooth"})`, async ({
    page,
  }) => {
    await page.emulateMedia({
      reducedMotion: reducedMotion ? "reduce" : "no-preference",
    });
    await openSurface(page);
    const messages = Array.from({ length: 20 }, (_, index) => [
      message(`boundary-user-${index}`, "user", `Question ${index}`),
      message(
        `boundary-reply-${index}`,
        "assistant",
        index >= 16 ? "Later context. ".repeat(150) : "A short answer."
      ),
    ]).flat();
    messages.push(
      {
        ...message("boundary-line", "assistant", "Reply to the first message."),
        replyToMessageId: "boundary-user-14",
        threadRootMessageId: "boundary-user-14",
      },
      {
        ...message("boundary-preview", "assistant", "Reply to the second message."),
        replyToMessageId: "boundary-user-15",
        threadRootMessageId: "boundary-user-15",
      }
    );
    await show(page, { messages });
    // The thread has rendered the messages before the key reaches it.
    await expect(
      page.locator(`article[data-message-id="${messages.at(-1)!.messageId}"]`)
    ).toBeAttached();
    await page.getByRole("log").press("End");
    const target = page.locator('article[data-message-id="boundary-user-15"]');
    await expect(target).toHaveCount(1);
    await expect(target).not.toBeInViewport();
    const observation = await observeReplyNavigation(page, "boundary-user-15");
    await page.locator('[data-reply-preview-target="boundary-user-15"]').click();
    const samples = await stepUntilSettled(
      observation.evaluate((capture) => capture.finish())
    );
    expect(Math.abs(samples.at(-1)!.topInsetOffset)).toBeLessThan(2);
    await expect(target).toBeFocused();
  });
}

test("route: a wheel gesture interrupts reply navigation and another click can resume", async ({
  page,
}) => {
  await openSurface(page);
  await show(page, { messages: replyNavigationMessages(true) });
  const preview = page.locator('[data-reply-preview-target="navigation-B"]');
  const viewport = page.getByRole("log");
  await viewport.hover();
  await page.mouse.wheel(0, 10000);
  await expect(preview).toBeInViewport();
  const startTop = await viewport.evaluate((node) => node.scrollTop);
  await preview.click();
  await expect
    .poll(() => viewport.evaluate((node) => node.scrollTop))
    .toBeLessThan(startTop - 3);
  await page.mouse.wheel(0, 120);
  const observation = await observeReplyNavigation(page, "navigation-B");
  const samples = await stepUntilSettled(
    observation.evaluate((capture) => capture.finish())
  );
  const last = samples.at(-1)!;
  expect(Math.abs(last.topInsetOffset)).toBeGreaterThan(40);
  // The browser scrolls this wheel itself, so the tick can carry the tail,
  // and the clicked preview, back under the resting pointer, where hovering
  // lights the chain again. Rest the pointer off the transcript: only the
  // cancelled reveal can clear the highlight the click started.
  await page.locator(".comma-chat-composer").getByRole("textbox").hover();
  await expect(page.locator("[data-reply-chain-state]")).toHaveCount(0);
  expect(samples.slice(-8).every((sample) => Math.abs(sample.y - last.y) < 1)).toBe(
    true
  );
  await preview.click();
  const resumed = await observeReplyNavigation(page, "navigation-B");
  const arrival = await stepUntilSettled(
    resumed.evaluate((capture) => capture.finish())
  );
  expect(Math.abs(arrival.at(-1)!.topInsetOffset)).toBeLessThan(2);
});

test("route: a tall reply target lands at its beginning without focus bouncing", async ({
  page,
}) => {
  await openSurface(page);
  const messages = replyNavigationMessages(false).slice(0, -3);
  messages.push(
    message("navigation-B", "assistant", "Long source message. ".repeat(300)),
    {
      ...message("navigation-C", "assistant", "Reply to the user."),
      replyToMessageId: "navigation-A",
      threadRootMessageId: "navigation-A",
    },
    {
      ...message("navigation-D", "assistant", "Reply to the long message."),
      replyToMessageId: "navigation-B",
      threadRootMessageId: "navigation-B",
    }
  );
  await show(page, { messages });
  const target = page.locator('article[data-message-id="navigation-B"]');
  const preview = page.locator('[data-reply-preview-target="navigation-B"]');
  // Jump to the tail via End (like the other reply-navigation tests above) so a
  // synthetic 10,000 px wheel gesture at maxScrollTop cannot leave trailing
  // macOS compositor scroll deltas to abort the virtual smooth scroll.
  await expect(page.locator('article[data-message-id="navigation-D"]')).toBeAttached();
  await page.getByRole("log").press("End");
  await expect(preview).toBeInViewport();
  await preview.click();
  const observation = await observeReplyNavigation(page, "navigation-B");
  const samples = await stepUntilSettled(
    observation.evaluate((capture) => capture.finish())
  );
  const last = samples.at(-1)!;
  expect(samples.slice(-8).every((sample) => Math.abs(sample.y - last.y) < 1)).toBe(
    true
  );
  await expect(target).toBeFocused();
  const inset = await target.evaluate(
    (node) =>
      node.querySelector(".comma-chat-assistant-response-body")!.getBoundingClientRect()
        .top - node.closest('[role="log"]')!.getBoundingClientRect().top
  );
  expect(inset).toBeGreaterThanOrEqual(23);
  expect(inset).toBeLessThanOrEqual(25);
});

test("route: replies connect messages, quote crossings, and group each sender", async ({
  page,
}) => {
  await openSurface(page);
  const a = message("reply-A", "user", "Review the proposed design.");
  const secondUser = message("reply-A2", "user", "Also check the contrast.");
  const b = {
    ...message(
      "reply-B",
      "assistant",
      "I have a layout suggestion for the messages and input spacing."
    ),
    actorId: "worker-a",
    actorRole: "worker" as const,
  };
  const c = {
    ...message("reply-C", "assistant", "I will review the design."),
    actorId: "router",
    actorRole: "router" as const,
    replyToMessageId: a.messageId,
    threadRootMessageId: a.messageId,
  };
  const d = {
    ...message("reply-D", "assistant", "The layout is ready."),
    actorId: "worker-a",
    actorRole: "worker" as const,
    replyToMessageId: b.messageId,
    threadRootMessageId: b.messageId,
  };
  const e = { ...d, messageId: "reply-E", text: "The spacing is consistent too." };
  const f = {
    ...b,
    messageId: "reply-F",
    actorId: "worker-b",
    text: "I checked keyboard navigation.",
  };
  // When only right-side user bubbles sit between a user prompt and a Router
  // reply, the left column is clear and the bracket line connects them directly.
  await show(page, { messages: [a, secondUser, c] });
  await expect(page.locator('[data-reply-source="reply-C"]')).toHaveCount(1);
  for (const width of [760, 800]) {
    await page.setViewportSize({ width, height: 720 });
    await expect
      .poll(() =>
        page.locator('[data-reply-source="reply-C"]').evaluate((element) => {
          const path = element as unknown as SVGPathElement;
          const svg = path.ownerSVGElement!;
          const bubble = svg
            .parentElement!.querySelector(
              '[data-message-id="reply-A"] .comma-chat-user-bubble'
            )!
            .getBoundingClientRect();
          const reply = svg.parentElement!.querySelector(
            '[data-message-id="reply-C"]'
          )!;
          const replyBubble = reply
            .querySelector(".markdown-stream-bubble")!
            .getBoundingClientRect();
          const origin = svg.getBoundingClientRect();
          const start = path.getPointAtLength(0);
          const end = path.getPointAtLength(path.getTotalLength());
          const beforeEnd = path.getPointAtLength(path.getTotalLength() - 6);
          const lineBounds = path.getBBox();
          // The bracket marks the user's message height and stops above
          // the Router reply's first bubble.
          return Math.max(
            Math.abs(origin.x + start.x - replyBubble.x - 37),
            Math.abs(origin.y + start.y - bubble.y - bubble.height / 2),
            Math.abs(origin.x + end.x - replyBubble.x - 13),
            Math.abs(origin.y + end.y - replyBubble.y + 8),
            Math.abs(beforeEnd.x - end.x),
            Math.abs(origin.x + lineBounds.x - replyBubble.x - 13),
            Math.max(0, lineBounds.width - 32)
          );
        })
      )
      .toBeLessThan(1);
  }

  // Once an unrelated left-side assistant message sits between reply-A and
  // reply-C, both reply-C and the crossing reply-D fall back to quoted previews
  // instead of cutting through intervening bubbles.
  await show(page, { messages: [a, secondUser, b, c, d, e, f] });
  const row = (id: string) => page.locator(`article[data-message-id="${id}"]`);
  await expect(page.locator('[data-reply-preview-target="reply-A"]')).toContainText(
    a.text
  );
  const preview = page.locator('[data-reply-preview-target="reply-B"]');
  await expect(preview).toContainText(b.text);
  await expect(
    row(d.messageId).locator(":scope > .comma-chat-assistant-source-avatar")
  ).toHaveCount(0);
  await expect(
    row(d.messageId).locator(".comma-chat-assistant-source-label")
  ).toHaveCount(1);
  await expect(
    row(e.messageId).locator(".comma-chat-assistant-source-label")
  ).toHaveCount(0);
  await expect(
    row(e.messageId).locator(":scope > .comma-chat-assistant-source-avatar")
  ).toHaveCount(1);
  await expect(
    row(f.messageId).locator(".comma-chat-assistant-source-label")
  ).toHaveCount(1);
  await expect(
    row(f.messageId).locator(":scope > .comma-chat-assistant-source-avatar")
  ).toHaveCount(1);
  await expect(preview.locator(".comma-chat-reply-preview-avatar")).toHaveCount(0);
  const avatar = await row(e.messageId)
    .locator(":scope > .comma-chat-assistant-source-avatar")
    .boundingBox();
  const bubble = await row(e.messageId)
    .locator(".markdown-stream-bubble")
    .boundingBox();
  expect(
    Math.abs(avatar!.y + avatar!.height - bubble!.y - bubble!.height)
  ).toBeLessThan(1);
  await row(d.messageId).hover();
  const copy = await row(d.messageId)
    .getByRole("button", { name: "Copy reply" })
    .boundingBox();
  const shortBubble = await row(d.messageId)
    .locator(".markdown-stream-bubble")
    .boundingBox();
  expect(copy!.x - shortBubble!.x - shortBubble!.width).toBeGreaterThanOrEqual(0);
  expect(copy!.x - shortBubble!.x - shortBubble!.width).toBeLessThanOrEqual(13);
  await preview.click();
  await expect(row(b.messageId)).toBeFocused();
  // The target is already visible: move keyboard position without flashing.
  await expect(row(b.messageId).locator("[data-reveal-highlight]")).toHaveCount(0);

  // A target outside the mounted window must remain navigable without
  // inventing a link to the closest visible user turn.
  const history = Array.from({ length: 24 }, (_, i) => [
    message(`history-user-${i}`, "user", `Question ${i}`),
    { ...b, messageId: `history-reply-${i}`, text: `Answer ${i}. `.repeat(20) },
  ]).flat();
  const tail = {
    ...c,
    messageId: "history-tail",
    replyToMessageId: history[1]!.messageId,
    threadRootMessageId: history[1]!.messageId,
  };
  await show(page, { messages: [...history, tail] });
  await expect(row(history[1]!.messageId)).toHaveCount(0);
  await page.locator(`[data-reply-preview-target="${history[1]!.messageId}"]`).click();
  await expect(row(history[1]!.messageId)).toBeFocused();
  await expect(row(history[1]!.messageId)).toBeInViewport();
});

test("route: sent long filename attachments align with the user bubble without overflow", async ({
  page,
}) => {
  await openSurface(page);
  const recordingName =
    "comma-recording-2026-09-08T13-12-38-785-50c17926-0b27-4f0d-9500-411c2317034e.wav";
  for (const names of [
    [recordingName],
    [recordingName, `second-${recordingName}`, "notes.txt"],
  ]) {
    await show(page, {
      messages: [
        {
          ...message("user-attachment", "user", "What was said?"),
          attachments: names.map((fileName) => ({
            blockType: "file",
            fileName,
            title: fileName,
          })),
        },
      ],
    });
    const article = page.locator(
      '.comma-chat-message-user[data-message-id="user-attachment"]'
    );
    await expect(article.locator(".comma-chat-attachment-pill")).toHaveCount(
      names.length
    );
    await expect
      .poll(() =>
        article.evaluate((element) => {
          const bounds = element.getBoundingClientRect();
          const bubble = element
            .querySelector(".comma-chat-user-bubble")!
            .getBoundingClientRect();
          const rowRights = new Map<number, number>();
          let overflow = 0;
          for (const pill of element.querySelectorAll(".comma-chat-attachment-pill")) {
            const rect = pill.getBoundingClientRect();
            overflow = Math.max(
              overflow,
              bounds.left - rect.left,
              rect.right - bounds.right
            );
            const row = Math.round(rect.top);
            rowRights.set(row, Math.max(rowRights.get(row) ?? -Infinity, rect.right));
          }
          return Math.max(
            overflow,
            ...Array.from(rowRights.values(), (right) => Math.abs(right - bubble.right))
          );
        })
      )
      .toBeLessThanOrEqual(1);
  }
});

test("route: a first reply keeps working feedback until the owner stops", async ({
  page,
}) => {
  await openSurface(page);
  await page.emulateMedia({ reducedMotion: "no-preference" });
  const first = message("assistant-first", "assistant", "I will check the code now.");
  const base = { messages: [user, first], participantStatus: owner };
  await show(page, base);
  const body = page.locator('[data-message-id="assistant-first"]');
  const slot = page.getByTestId("participant-status-slot");
  await expect(body).toBeVisible();
  await expect(slot).toBeVisible();
  await expect(slot).toHaveAttribute("data-active", "true");
  await expect(slot).toContainText("Working");
  await expect(slot.locator(".comma-chat-activity-avatars")).toHaveCount(0);
  await expect(
    slot.locator(".comma-chat-thinking-bubble [data-slot='comma-logo-animation']")
  ).toHaveCount(1);
  const thinking = slot.locator(".comma-chat-thinking-bubble");
  await expect(thinking).toHaveCSS("height", "40px");
  await expect
    .poll(() =>
      thinking.evaluate((node) => getComputedStyle(node, "::before").animationName)
    )
    .toBe("comma-chat-thinking-breathe");
  await page.emulateMedia({ reducedMotion: "reduce" });
  await expect
    .poll(() =>
      thinking.evaluate((node) => getComputedStyle(node, "::before").animationName)
    )
    .toBe("none");
  await page.emulateMedia({ reducedMotion: "no-preference" });

  expect((await slot.boundingBox())!.y).toBeGreaterThanOrEqual(
    (await body.boundingBox())!.y + (await body.boundingBox())!.height
  );
  await expect(slot.locator('[data-slot="comma-logo-animation"]')).toHaveCount(1);

  // A replacement snapshot can have no source-bound Activity after reply.
  await show(page, { ...base, participantStatus: { ...owner, updatedAt: 2 } });
  await expect(slot).toBeVisible();
  // A later background Loop wake belongs to the Agent, not this chat reply.
  await show(page, {
    ...base,
    participantStatus: { ...owner, loopWake: true, updatedAt: 3 },
  });
  await expect(slot).toHaveAttribute("data-active", "false");
  await expect(body).toBeVisible();
  await show(page, { ...base, participantStatus: { ...owner, updatedAt: 4 } });
  await expect(slot).toBeVisible();
  await show(page, {
    ...base,
    assistantDraft: { ...draft, draftId: "draft-next", text: "The result is" },
  });
  await expect(page.getByTestId("chat-assistant-draft")).toBeVisible();
  await expect(slot).toBeHidden();
  await expect(body).toBeVisible();

  await show(page, {
    messages: [
      ...base.messages,
      message("assistant-final", "assistant", "The code is correct."),
    ],
    participantStatus: { ...owner, state: "stopped", updatedAt: 5 },
  });
  await expect(page.locator('[data-message-id="assistant-final"]')).toBeVisible();
  await expect(slot).toBeHidden();
  await expect(body).toBeVisible();
});

for (const first of [
  "First readable sentence.",
  "## First heading",
  "```js\nconst ready = true;\n```\n",
]) {
  test(`route: first ${first.startsWith("```") ? "code" : first.startsWith("#") ? "heading" : "text"} replaces waiting without a completion jump`, async ({
    page,
  }, info) => {
    await openSurface(page);
    const base = { messages: [user], participantStatus: owner };
    await show(page, { ...base, awaitingReply: true, locallyAwaitingReply: true });
    const slot = page.getByTestId("participant-status-slot");
    await expect(slot).toHaveAttribute("data-active", "true");
    const initialMark = await slot
      .locator('[data-slot="comma-logo-animation"]')
      .elementHandle();
    const waitingTop = await rowTop(slot, false);
    await show(page, { ...base, assistantDraft: draft });
    await expect(page.getByTestId("chat-assistant-draft")).toHaveCount(0);
    expect(
      await slot
        .locator('[data-slot="comma-logo-animation"]')
        .evaluate((e, before) => e === before, initialMark)
    ).toBe(true);
    await page.waitForTimeout(350);
    await show(page, { ...base, assistantDraft: { ...draft, text: first } });
    const body = page.getByTestId("chat-assistant-draft");
    await expect(body).toBeVisible();
    await expect(slot).toBeHidden();
    expect(await rowTop(body, false)).toBe(waitingTop);
    const initialCodeWeight = first.startsWith("```")
      ? await body
          .locator("pre")
          .evaluate((element) => getComputedStyle(element).fontWeight)
      : null;
    const initialCodeFont = first.startsWith("```")
      ? await body
          .locator("pre > code")
          .evaluate((element) => getComputedStyle(element).fontFamily)
      : null;
    const observer = await observeBody(body);
    await page.waitForTimeout(400);
    await show(page, {
      ...base,
      assistantDraft: { ...draft, text: first, status: "completed" },
      participantStatus: { ...owner, state: "stopped" },
    });
    await page.waitForTimeout(200);
    const final = message("assistant-1", "assistant", first);
    await show(page, {
      messages: [user, final],
      participantStatus: { ...owner, state: "stopped" },
    });
    await expect(page.locator('[data-message-id="assistant-1"]')).toBeVisible();
    await show(page, {
      messages: [user, final],
      participantStatus: { ...owner, state: "stopped", updatedAt: 99 },
      awaitingReply: true,
      locallyAwaitingReply: true,
    });
    await page.waitForTimeout(350);
    await expect(slot).toBeHidden();
    if (initialCodeFont !== null) {
      await expect(page.locator('[data-message-id="assistant-1"] pre')).toHaveAttribute(
        "data-theme",
        /.+/
      );
      expect(
        await page
          .locator('[data-message-id="assistant-1"] pre > code')
          .evaluate((element) => getComputedStyle(element).fontFamily)
      ).toBe(initialCodeFont);
    }
    if (initialCodeWeight !== null) {
      await expect(page.locator('[data-message-id="assistant-1"] pre')).toHaveAttribute(
        "data-theme",
        /.+/
      );
      expect(
        await page
          .locator('[data-message-id="assistant-1"] pre')
          .evaluate((element) => getComputedStyle(element).fontWeight)
      ).toBe(initialCodeWeight);
    }
    const observed = await observer.evaluate((p) => p.stop());
    await info.attach("body-continuity", {
      body: JSON.stringify(observed),
      contentType: "application/json",
    });
    if (observed.maxMovement !== 0) {
      console.warn("Body continuity geometry", JSON.stringify(observed));
    }
    expect(observed).toMatchObject({
      maxMovement: 0,
      hidden: 0,
      remounted: 0,
      transforms: [],
      activeStatus: 0,
    });
    await observer.dispose();
  });
}

for (const phase of ["waiting", "after-reply", "task-participants"] as const) {
  test(`route: thinking container ${phase} holds brief gaps and always reserves its height`, async ({
    page,
  }) => {
    await page.emulateMedia({ reducedMotion: "no-preference" });
    await openSurface(page);
    const messages =
      phase === "after-reply"
        ? [user, message("settled-reply", "assistant", "A completed response.")]
        : [user];
    const status = (active: boolean) =>
      show(page, {
        messages,
        ...(phase === "task-participants"
          ? {
              // A Worker on another maker's model shows its own disc.
              taskRun: { place: { kind: "cloud_vm" }, vendor: "anthropic" },
              participantStatuses: active
                ? [
                    owner,
                    {
                      ...owner,
                      participantId: "worker",
                      actorRole: "worker",
                      name: "Worker",
                    },
                  ]
                : [],
            }
          : { participantStatus: active ? owner : undefined }),
      });
    await status(true);
    const slot = page.getByTestId("participant-status-slot");
    await expect(slot).toHaveCSS("height", "40px");
    // The status shows before it pauses: a gap holds only what was shown.
    await expect(slot).toHaveAttribute("data-active", "true");
    if (phase === "task-participants") {
      await expect(
        slot.locator(".comma-chat-activity-avatars .comma-chat-activity-avatar")
      ).toHaveCount(2);
      await expect(slot.locator(".comma-chat-thinking-logo")).toHaveCount(0);
      const avatars = await slot.locator(".comma-chat-activity-avatars").boundingBox();
      const bubble = await slot.locator(".comma-chat-thinking-bubble").boundingBox();
      expect(bubble!.x).toBeGreaterThan(avatars!.x + avatars!.width);
    }
    await status(false);
    await expect(slot).toHaveAttribute("data-active", "true");
    await status(true);
    await expect(slot).toHaveCSS("height", "40px");
    const sample = () =>
      stepUntilSettled(
        slot.evaluate(async (node) => {
          const values: number[] = [];
          const start = performance.now();
          while (performance.now() - start < 450) {
            values.push(node.getBoundingClientRect().height);
            await new Promise(requestAnimationFrame);
          }
          return values;
        })
      );
    await status(false);
    const collapse = await sample();
    expect(new Set(collapse)).toEqual(new Set([40]));
    await expect(slot).toBeHidden();
    await expect(slot).toHaveCSS("transition-duration", "0s");
    await status(true);
    const expand = await sample();
    expect(new Set(expand)).toEqual(new Set([40]));
    await expect(slot).toBeVisible();
  });
}

test("route: reply drawing starts with streaming text and survives completion", async ({
  page,
}) => {
  await page.emulateMedia({ reducedMotion: "no-preference" });
  await openSurface(page);
  await show(page, { messages: [user], assistantDraft: draft });
  await expect(page.locator(".comma-chat-reply-lines path")).toHaveCount(0);
  await show(page, {
    messages: [user],
    assistantDraft: { ...draft, text: "First words" },
  });
  const line = page.locator(`path[data-reply-source="${draft.draftId}"]`);
  await expect(line).toHaveAttribute("data-reply-draw-visible", "true");
  const original = await line.elementHandle();
  const offset = await line.evaluate((node) =>
    Number.parseFloat(getComputedStyle(node).strokeDashoffset)
  );
  expect(offset).toBeGreaterThan(0);
  await show(page, {
    messages: [user],
    assistantDraft: { ...draft, text: "First words and more streamed words." },
  });
  expect(await line.evaluate((node, before) => node === before, original)).toBe(true);
  const final = {
    ...message("stream-final", "assistant", "First words and more streamed words."),
    replyToMessageId: user.messageId,
    threadRootMessageId: user.messageId,
  };
  await show(page, { messages: [user, final] });
  const completed = page.locator('path[data-reply-source="stream-final"]');
  expect(await completed.evaluate((node, before) => node === before, original)).toBe(
    true
  );
});

test("route: notices follow visible content and a new turn gets fresh waiting", async ({
  page,
}) => {
  await openSurface(page);
  const final = message("assistant-1", "assistant", "The readable answer stays here.");
  const base = { messages: [user, final] };
  await show(page, base);
  const body = page.locator('[data-message-id="assistant-1"]');
  await expect(body).toBeVisible();
  await expect(body).toHaveCSS("transform", /^(none|matrix\(1, 0, 0, 1, 0, 0\))$/);
  const position = await rowTop(body, false);
  await show(page, {
    ...base,
    // The longest issue copy, so the notice wraps.
    participantStatus: {
      ...owner,
      issue: "input_round_budget_parked",
      state: "error",
      status:
        "The request could not finish. Please review the received answer before continuing. ".repeat(
          3
        ),
    },
  });
  const slot = page.getByTestId("participant-status-slot");
  await expect(slot).toHaveAttribute("data-state", "error");
  await expect(slot.getByRole("alert")).toContainText("too many steps");
  await expect(slot).not.toContainText("could not finish");
  expect((await slot.boundingBox())!.y).toBeGreaterThanOrEqual(
    (await body.boundingBox())!.y + (await body.boundingBox())!.height
  );
  expect(await rowTop(body, false)).toBe(position);
  await show(page, { ...base, awaitingReply: true, awaitingTimedOut: true });
  await expect(slot).toHaveAttribute("data-state", "waiting");
  expect(await rowTop(body, false)).toBe(position);
  expect((await slot.boundingBox())!.y).toBeGreaterThanOrEqual(
    (await body.boundingBox())!.y + (await body.boundingBox())!.height
  );
  await show(page, {
    messages: [...base.messages, message("user-2", "user", "Continue in a new turn.")],
    awaitingReply: true,
    locallyAwaitingReply: true,
  });
  await expect(
    page.getByTestId("chat-current-turn").getByTestId("participant-status-slot")
  ).toHaveAttribute("data-active", "true");
  await expect(
    page.getByTestId("chat-current-turn").getByText("Thinking", { exact: true })
  ).toBeVisible();
});

for (const reducedMotion of ["no-preference", "reduce"] as const)
  test(`route: completion preserves a reader's long-reply scroll position (${reducedMotion})`, async ({
    page,
  }) => {
    await page.emulateMedia({ reducedMotion });
    await openSurface(page);
    const text = Array.from(
      { length: 45 },
      (_, i) =>
        `Paragraph ${i + 1}. The reader is inspecting this completed part of the reply.`
    ).join("\n\n");
    await show(page, {
      messages: [user],
      assistantDraft: { ...draft, text },
      participantStatus: owner,
    });
    const body = page.getByTestId("chat-assistant-draft");
    await expect(body).toContainText("Paragraph 45.");
    const viewport = page.locator('[data-slot="scroll-area-viewport"]').first();
    await viewport.hover();
    await page.mouse.wheel(0, 800);
    await page.waitForTimeout(150);
    await page.mouse.wheel(0, -250);
    await page.waitForTimeout(200);
    const before = await viewport.evaluate((e) => e.scrollTop);
    expect(before).toBeGreaterThan(0);
    const y = (await body.boundingBox())!.y;
    await show(page, {
      messages: [user, message("assistant-1", "assistant", text)],
      participantStatus: { ...owner, state: "stopped" },
    });
    await page.waitForTimeout(300);
    expect(await viewport.evaluate((e) => e.scrollTop)).toBe(before);
    expect(
      (await page.locator('[data-message-id="assistant-1"]').boundingBox())!.y
    ).toBe(y);
  });

function replyNavigationMessages(longReply: boolean) {
  const preceding = Array.from({ length: 8 }, (_, index) => [
    message(`navigation-history-user-${index}`, "user", `Earlier question ${index}`),
    message(
      `navigation-history-reply-${index}`,
      "assistant",
      "Earlier context. ".repeat(30)
    ),
  ]).flat();
  return [
    ...preceding,
    message("navigation-A", "user", "Check my PRs."),
    message("navigation-B", "user", "Check my Slack messages."),
    {
      ...message(
        "navigation-C",
        "assistant",
        longReply ? "Review details. ".repeat(500) : "Which repository?"
      ),
      replyToMessageId: "navigation-A",
      threadRootMessageId: "navigation-A",
    },
    {
      ...message("navigation-D", "assistant", "Which Slack channel?"),
      replyToMessageId: "navigation-B",
      threadRootMessageId: "navigation-B",
    },
  ];
}

async function observeReplyNavigation(page: Page, messageId: string) {
  return page.evaluateHandle((id) => {
    const viewport = document.querySelector<HTMLElement>('[role="log"]')!;
    const target = viewport.querySelector<HTMLElement>(
      `article[data-message-id="${id}"]`
    )!;
    const samples: Array<{
      y: number;
      topInsetOffset: number;
      firstMessage: string | undefined;
      highlighted: boolean;
    }> = [];
    let frame = 0;
    const sample = () => {
      const box = target.getBoundingClientRect();
      const view = viewport.getBoundingClientRect();
      samples.push({
        y: box.y,
        topInsetOffset: box.y - view.y - 24,
        firstMessage: viewport.querySelector<HTMLElement>("article[data-message-id]")
          ?.dataset.messageId,
        highlighted:
          target.hasAttribute("data-reveal-highlight") ||
          !!target.querySelector("[data-reveal-highlight]"),
      });
      frame = requestAnimationFrame(sample);
    };
    sample();
    return {
      async finish() {
        // Cover native smooth scrolling plus late focus/layout reconciliation.
        await new Promise((resolve) => setTimeout(resolve, 1100));
        cancelAnimationFrame(frame);
        return samples;
      },
    };
  }, messageId);
}

test("a cold conversation keeps loading local to its history until data arrives", async ({
  page,
}) => {
  await openSurface(page);
  await page.evaluate(() => {
    (
      window as unknown as {
        setHandoffState: (state: Partial<ConversationChannelState>) => void;
      }
    ).setHandoffState({ conversation: undefined, status: "loading" });
  });
  await expect(page.getByTestId("chat-title-loading")).toBeVisible();
  await expect(page.getByRole("heading", { name: "Chat", exact: true })).toHaveCount(0);
  const loading = page.getByRole("status", { name: "Loading…", exact: true });
  await expect(loading).toHaveAttribute("aria-busy", "true");
  await expect(loading.locator('[data-slot="comma-logo-animation"]')).toBeVisible();
  await expect(page.getByText("Loading…", { exact: true })).toHaveCount(0);
  await show(page, {});
  await expect(page.getByRole("heading", { name: "Reply handoff" })).toBeVisible();
  await expect(page.getByTestId("chat-title-loading")).toHaveCount(0);
  await expect(loading).toHaveCount(0);
});

async function rowTop(row: ReturnType<Page["locator"]>, relativeToTurn: boolean) {
  return row.evaluate(
    (node, relative) =>
      node.getBoundingClientRect().y -
      (relative ? node.closest(".comma-chat-turn")!.getBoundingClientRect().y : 0),
    relativeToTurn
  );
}

async function openSurface(page: Page, profile = false) {
  await page.setViewportSize({ width: 800, height: 720 });
  await page.goto(`${fixtureUrl}${profile ? "?profile=1" : ""}`);
  await expect
    .poll(() =>
      page.evaluate(
        () =>
          typeof (window as unknown as { setHandoffState?: unknown }).setHandoffState
      )
    )
    .toBe("function");
}
async function show(page: Page, state: Partial<ConversationChannelState>) {
  await page.evaluate(
    (serialized) =>
      (
        window as unknown as { setHandoffState: (next: unknown) => void }
      ).setHandoffState(JSON.parse(serialized)),
    JSON.stringify(state)
  );
}
function message(messageId: string, role: string, text: string): ChatMessage {
  return {
    messageId,
    role,
    text,
    parts: [{ kind: "markdown", text }],
    attachments: [],
    blocksKey: undefined,
    refs: [],
    clientRequestId: undefined,
    createdAt: 1,
    createdBy: undefined,
    delivery: "sent",
    error: undefined,
    source: "server",
    status: "completed",
  };
}
async function observeBody(body: ReturnType<Page["locator"]>) {
  return body.evaluateHandle((article) => {
    const top = () => article.getBoundingClientRect().y;
    const startY = top();
    let raf = 0,
      samples = 0,
      maxMovement = 0,
      hidden = 0,
      remounted = 0,
      activeStatus = 0,
      minOpacity = 1;
    const transforms = new Set<string>();
    const geometryChanges: Array<Record<string, unknown>> = [];
    let lastTop: number | undefined;
    const sample = () => {
      samples++;
      if (!article.isConnected) remounted++;
      const box = article.getBoundingClientRect();
      const currentTop = top();
      if (currentTop !== lastTop && geometryChanges.length < 16) {
        const turn = article.closest(".comma-chat-turn");
        const viewport = article.closest('[data-slot="scroll-area-viewport"]');
        const code = article.querySelector(".markdown-stream-code-block");
        geometryChanges.push({
          sample: samples,
          article: box.toJSON(),
          turn: turn?.getBoundingClientRect().toJSON(),
          viewport: viewport?.getBoundingClientRect().toJSON(),
          scrollTop: viewport?.scrollTop,
          scrollHeight: viewport?.scrollHeight,
          code: code?.getBoundingClientRect().toJSON(),
          fonts: document.fonts.status,
          codeElements: Array.from(
            article.querySelectorAll(
              ".code-block-content, .code-block-render, pre, pre code, pre .line, pre .markdown-stream-char-slot"
            )
          )
            .slice(0, 12)
            .map((element) => {
              const style = getComputedStyle(element);
              return {
                tag: element.tagName,
                className: element.className,
                box: element.getBoundingClientRect().toJSON(),
                font: style.font,
                fontFamily: style.fontFamily,
                fontSize: style.fontSize,
                fontWeight: style.fontWeight,
                fontStyle: style.fontStyle,
                lineHeight: style.lineHeight,
                display: style.display,
                overflow: style.overflow,
                padding: style.padding,
                border: style.border,
                verticalAlign: style.verticalAlign,
              };
            }),
        });
        lastTop = currentTop;
      }
      maxMovement = Math.max(maxMovement, Math.abs(currentTop - startY));
      const style = getComputedStyle(article);
      if (!box.height || style.opacity === "0") hidden++;
      minOpacity = Math.min(minOpacity, Number(style.opacity));
      if (style.transform !== "none") transforms.add(style.transform);
      if (
        article
          .closest('[data-testid="chat-current-turn"]')
          ?.querySelector('[data-testid="participant-status-slot"][data-active="true"]')
      )
        activeStatus++;
    };
    const tick = () => {
      sample();
      raf = requestAnimationFrame(tick);
    };
    tick();
    return {
      stop() {
        cancelAnimationFrame(raf);
        sample();
        return {
          samples,
          maxMovement,
          hidden,
          remounted,
          activeStatus,
          minOpacity,
          transforms: [...transforms],
          geometryChanges,
        };
      },
    };
  });
}
