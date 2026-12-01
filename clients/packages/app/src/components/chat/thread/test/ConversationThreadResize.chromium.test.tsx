import "@comma/ui/styles.css";
import "@comma/app/styles.css";
import "@comma/test-utils/browser-commands";

import type { ChatMessage } from "@comma/core/chat";
import { decodeUserMessage } from "@comma/core/chat";
import { messageMarkdown } from "@comma/core/markdown";
import { initializeCommaI18n } from "@comma/i18n";
import { cleanup, render } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { afterEach, beforeAll, expect, it } from "vitest";
import { page, userEvent } from "vitest/browser";
import { ConversationThread } from "../ConversationThread";

beforeAll(() => {
  initializeCommaI18n(["en"]);
});

afterEach(() => {
  cleanup();
  document.body.replaceChildren();
});

function message(
  messageId: string,
  role: "user" | "assistant",
  text: string,
  createdAt: number
): ChatMessage {
  const parts: ChatMessage["parts"] = [{ kind: "markdown", text }];
  return {
    attachments: [],
    blocksKey: undefined,
    clientRequestId: undefined,
    createdAt,
    createdBy: undefined,
    delivery: "sent",
    error: undefined,
    messageId,
    parts,
    refs: [],
    role,
    source: "server",
    status: "completed",
    text,
    ...(role === "user"
      ? { display: decodeUserMessage(text) }
      : { markdown: messageMarkdown(parts) as ChatMessage["markdown"] }),
  };
}

const turns = () =>
  Array.from({ length: 10 }, (_, index) => index + 1).flatMap((n) => {
    const at = Date.UTC(2026, 9, 1) + n * 3_600_000;
    const answerText =
      n === 10
        ? Array.from(
            { length: 10 },
            (_, paragraph) =>
              `Paragraph ${paragraph + 1} of the latest Router reply. It has enough words to wrap across extra lines whenever the desktop window narrows.`
          ).join("\n\n")
        : `Reply ${n}: Here is a concise response with enough words to wrap onto two or three lines in the Router Chat column.`;
    return [
      message(
        `u${n}`,
        "user",
        `Turn ${n} prompt asking about Router Chat stability when resizing the window.`,
        at
      ),
      message(`a${n}`, "assistant", answerText, at + 1_000),
    ];
  });

const viewport = () =>
  document.querySelector<HTMLElement>('[data-slot="scroll-area-viewport"]')!;
const scrollArea = () =>
  document.querySelector<HTMLElement>('[data-slot="scroll-area"]')!;
const distanceFromBottom = (vp: HTMLElement) =>
  Math.max(0, vp.scrollHeight - vp.clientHeight - vp.scrollTop);

function waitForViewportSize<T>(
  vp: HTMLElement,
  width: number,
  height: number,
  sample?: () => T
) {
  return new Promise<T>((resolve) => {
    const observer = new ResizeObserver(() => {
      if (vp.clientWidth === width && vp.clientHeight === height) {
        observer.disconnect();
        resolve((sample ? sample() : undefined) as T);
      }
    });
    observer.observe(vp);
  });
}

it("keeps Router Chat pinned to the bottom during active window height and width resizes", async () => {
  await page.viewport(960, 720);
  const core = createScriptedCore();
  render(
    core.wrap(
      <div
        className="comma-chat-route flex min-h-0 min-w-0 flex-col"
        data-variant="home"
        style={{ height: "100vh", width: "100vw" }}
      >
        <ConversationThread
          conversationId="cnv_router_resize"
          conversationKind="user_chat"
          defaultAssistantActorRole="router"
          groupId="grp_router_resize"
          live
          messages={turns()}
          onDiscard={() => undefined}
          onRetry={() => undefined}
          workspaceId="ws_router_resize"
        />
      </div>
    )
  );

  await expect
    .element(page.getByText("Paragraph 10 of the latest Router reply."))
    .toBeVisible();
  const vp = viewport();
  const root = page.elementLocator(scrollArea());
  vp.focus();
  await userEvent.keyboard("{End}");
  await expect.element(root).toHaveAttribute("data-scroll-y-end", "true");
  expect(distanceFromBottom(vp)).toBeLessThanOrEqual(1);

  // Shrink height and verify the bottom stays pinned on the resize frame
  // itself, before paint (even when ResizeObserver fires before window.resize).
  const shrunkHeight = waitForViewportSize(vp, 960, 520, () => ({
    distBottom: distanceFromBottom(vp),
  }));
  await page.viewport(960, 520);
  const heightFrame = await shrunkHeight;
  expect(heightFrame.distBottom).toBeLessThanOrEqual(1);
  expect(distanceFromBottom(vp)).toBeLessThanOrEqual(1);

  // Enter the active window-resize window and narrow width so messages rewrap
  // taller before the 120ms settle timer elapses.
  window.dispatchEvent(new Event("resize"));
  expect(scrollArea().dataset.windowResizing).toBe("true");
  const heightBeforeWrap = vp.scrollHeight;
  const narrowedWidth = waitForViewportSize(vp, 440, 520, () => ({
    distBottom: distanceFromBottom(vp),
    scrollHeight: vp.scrollHeight,
    windowResizing: scrollArea().dataset.windowResizing,
  }));
  await page.viewport(440, 520);
  const widthFrame = await narrowedWidth;
  expect(widthFrame.scrollHeight).toBeGreaterThan(heightBeforeWrap);
  expect(widthFrame.windowResizing).toBe("true");
  expect(widthFrame.distBottom).toBeLessThanOrEqual(1);
  expect(distanceFromBottom(vp)).toBeLessThanOrEqual(1);
});

it("keeps the visible Router Chat message anchored when resizing width while scrolled up", async () => {
  await page.viewport(960, 720);
  const core = createScriptedCore();
  render(
    core.wrap(
      <div
        className="comma-chat-route flex min-h-0 min-w-0 flex-col"
        data-variant="home"
        style={{ height: "100vh", width: "100vw" }}
      >
        <ConversationThread
          conversationId="cnv_router_away"
          conversationKind="user_chat"
          defaultAssistantActorRole="router"
          groupId="grp_router_away"
          live
          messages={turns()}
          onDiscard={() => undefined}
          onRetry={() => undefined}
          workspaceId="ws_router_away"
        />
      </div>
    )
  );

  await expect
    .element(page.getByText("Paragraph 10 of the latest Router reply."))
    .toBeVisible();
  const vp = viewport();
  vp.focus();
  await userEvent.keyboard("{PageUp}");
  vp.scrollTop = 420;
  vp.dispatchEvent(new Event("scroll", { bubbles: true }));
  // Wait for ScrollArea's metrics commit to enter away mode before sampling.
  await expect
    .element(page.getByRole("button", { name: "Back to bottom" }))
    .toBeVisible();
  vp.dispatchEvent(new Event("scrollend"));

  const vpTop = vp.getBoundingClientRect().top;
  const anchor = Array.from(
    vp.querySelectorAll<HTMLElement>("article[data-message-id]")
  ).find((candidate) => candidate.getBoundingClientRect().top >= vpTop - 1)!;
  expect(anchor).toBeTruthy();
  const offsetBefore = anchor.getBoundingClientRect().top - vpTop;

  const narrowed = waitForViewportSize(
    vp,
    440,
    720,
    () => anchor.getBoundingClientRect().top - vp.getBoundingClientRect().top
  );
  await page.viewport(440, 720);
  const offsetNarrowedFrame = await narrowed;
  expect(Math.abs(offsetNarrowedFrame - offsetBefore)).toBeLessThanOrEqual(2);
  expect(
    Math.abs(
      anchor.getBoundingClientRect().top - vp.getBoundingClientRect().top - offsetBefore
    )
  ).toBeLessThanOrEqual(2);

  const widened = waitForViewportSize(
    vp,
    960,
    720,
    () => anchor.getBoundingClientRect().top - vp.getBoundingClientRect().top
  );
  await page.viewport(960, 720);
  const offsetWidenedFrame = await widened;
  expect(Math.abs(offsetWidenedFrame - offsetBefore)).toBeLessThanOrEqual(2);
  expect(
    Math.abs(
      anchor.getBoundingClientRect().top - vp.getBoundingClientRect().top - offsetBefore
    )
  ).toBeLessThanOrEqual(2);
});
