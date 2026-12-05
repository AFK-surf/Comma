import "@comma/ui/styles.css";
import "@comma/app/styles.css";

import type { ChatMessage, ConversationChannelState } from "@comma/core/chat";
import { initializeCommaI18n } from "@comma/i18n";
import { cleanup, render } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import {
  Outlet,
  RouterProvider,
  createMemoryHistory,
  createRootRoute,
  createRoute,
  createRouter,
} from "@tanstack/react-router";
import type { ReactElement } from "react";
import { afterEach, beforeAll, describe, expect, it, vi } from "vitest";
import { page, userEvent } from "vitest/browser";
import { fixedDraftSource } from "../../../../composer/conversationDraft";
import {
  ConversationView,
  type ConversationViewActions,
} from "../../../../conversation/ConversationView";

beforeAll(() => {
  initializeCommaI18n(["en"]);
});

afterEach(() => {
  cleanup();
  document.body.style.margin = "";
  document.body.replaceChildren();
});

const QUOTE =
  "Open the form in the side browser, confirm the policy option, and continue submitting the next step.";

function makeState(messages: ChatMessage[]): ConversationChannelState {
  return {
    activity: undefined,
    assistantDraft: undefined,
    awaitingReply: false,
    awaitingSince: undefined,
    awaitingTimedOut: false,
    connection: "live",
    conversation: {
      id: "cnv_quote_hover",
      group_id: "grp_1",
      kind: "user_chat",
      title: "Home",
      status: "active",
    },
    draft: "",
    draftAttachments: [],
    errorKind: undefined,
    lastBackoffMs: 0,
    messages,
    pending: [],
    participantStatus: undefined,
    serverMessages: messages,
    status: "ready",
    syncWarning: undefined,
  };
}

function makeActions(): ConversationViewActions {
  return {
    attachFiles: vi.fn(),
    discard: vi.fn(),
    refresh: vi.fn(),
    removeAttachment: vi.fn(),
    retry: vi.fn(),
    retryAttachment: vi.fn(),
    send: vi.fn(),
    setDraft: vi.fn(),
  };
}

function finishCardMotion(card: Element) {
  for (const animation of card.getAnimations()) {
    if (animation.effect?.getComputedTiming().iterations !== Infinity) {
      animation.finish();
    }
  }
}

async function renderBesideSidebar(
  routeWidth: number,
  messages: ChatMessage[],
  sidebarWidth = 340
) {
  document.body.style.margin = "0";
  await page.viewport(routeWidth + sidebarWidth, 640);
  const core = createScriptedCore();
  const ui: ReactElement = (
    <div style={{ display: "flex", width: routeWidth + sidebarWidth, height: 640 }}>
      <div
        className="comma-route-outlet relative flex min-h-0 min-w-0"
        style={{ width: routeWidth, flex: `0 0 ${routeWidth}px` }}
      >
        <ConversationView
          actions={makeActions()}
          conversationId="cnv_quote_hover"
          draftSource={fixedDraftSource("")}
          groupId="grp_1"
          live
          state={makeState(messages)}
          surfaceActive
          variant="home"
          workspaceId="wsp_1"
        />
      </div>
      <div
        data-testid="mock-browser-sidebar"
        style={{ width: sidebarWidth, flex: `0 0 ${sidebarWidth}px` }}
      />
    </div>
  );
  const rootRoute = createRootRoute({ component: Outlet });
  const indexRoute = createRoute({
    getParentRoute: () => rootRoute,
    path: "/",
    component: () => ui,
  });
  const router = createRouter({
    routeTree: rootRoute.addChildren([indexRoute]),
    history: createMemoryHistory({ initialEntries: ["/"] }),
  });
  await router.load();
  return render(core.wrap(<RouterProvider router={router} />));
}

describe("user message quote and attached-text hover cards", () => {
  it("aligns own quote and attached-text hover cards to the right edge and keeps them clear of a right sidebar", async () => {
    const view = await renderBesideSidebar(520, [
      {
        actorRole: "router",
        attachments: [],
        blocksKey: undefined,
        clientRequestId: undefined,
        createdAt: Date.UTC(2026, 11, 5, 9, 59, 0),
        createdBy: undefined,
        delivery: "sent",
        error: undefined,
        markdown: undefined,
        messageId: "msg_assistant_lead",
        parts: [{ kind: "markdown", text: QUOTE }],
        refs: [],
        role: "assistant",
        source: "server",
        status: "completed",
        text: QUOTE,
      },
      {
        actorRole: undefined,
        attachments: [],
        blocksKey: undefined,
        clientRequestId: undefined,
        createdAt: Date.UTC(2026, 11, 5, 10, 0, 0),
        createdBy: "current",
        delivery: "sent",
        display: {
          body: "Go ahead",
          files: [],
          quotes: [QUOTE],
          texts: [
            {
              source: "Linear",
              text: "COMMA-42\nFollow up on the hover card boundary fix",
            },
          ],
        },
        error: undefined,
        markdown: undefined,
        messageId: "msg_user_own",
        parts: [{ kind: "markdown", text: "Go ahead" }],
        refs: [],
        role: "user",
        source: "server",
        status: "completed",
        text: "Go ahead",
      },
    ]);

    const routeRect = view.container
      .querySelector(".comma-chat-route")!
      .getBoundingClientRect();
    const sidebarRect = view.container
      .querySelector('[data-testid="mock-browser-sidebar"]')!
      .getBoundingClientRect();

    const quoteButton = view.container.querySelector<HTMLButtonElement>(
      '[data-testid="chat-message-quote"] button'
    )!;
    await userEvent.hover(quoteButton);
    const quoteCard = page.getByRole("tooltip");
    await expect.element(quoteCard).toBeVisible();
    finishCardMotion(quoteCard.element());

    const quoteRect = quoteButton.getBoundingClientRect();
    const quoteCardRect = quoteCard.element().getBoundingClientRect();
    expect(quoteCard.element().dataset.bounded).toBe("true");
    expect(quoteCard.element().dataset.align).toBe("end");
    expect(Math.abs(quoteCardRect.right - quoteRect.right)).toBeLessThanOrEqual(1);
    expect(quoteCardRect.left).toBeGreaterThanOrEqual(routeRect.left);
    expect(quoteCardRect.right).toBeLessThanOrEqual(
      Math.min(routeRect.right, sidebarRect.left)
    );

    const sidebar = view.container.querySelector<HTMLElement>(
      '[data-testid="mock-browser-sidebar"]'
    )!;
    await userEvent.hover(sidebar);
    await expect.element(quoteCard).not.toBeInTheDocument();

    const attachedButton = view.container.querySelector<HTMLButtonElement>(
      '[data-testid="chat-attached-text-msg_user_own-0"]'
    )!;
    await userEvent.hover(attachedButton);
    const attachedCard = page.getByRole("tooltip");
    await expect.element(attachedCard).toBeVisible();
    finishCardMotion(attachedCard.element());

    const attachedRect = attachedButton.getBoundingClientRect();
    const attachedCardRect = attachedCard.element().getBoundingClientRect();
    expect(attachedCard.element().dataset.align).toBe("end");
    expect(Math.abs(attachedCardRect.right - attachedRect.right)).toBeLessThanOrEqual(
      1
    );
    expect(attachedCardRect.right).toBeLessThanOrEqual(
      Math.min(routeRect.right, sidebarRect.left)
    );
  });

  it("clamps a quote hover card inside a narrow chat column and keeps another writer's quote start-aligned", async () => {
    const view = await renderBesideSidebar(320, [
      {
        actorRole: undefined,
        attachments: [],
        authorName: "Lin",
        blocksKey: undefined,
        clientRequestId: undefined,
        createdAt: Date.UTC(2026, 11, 5, 10, 1, 0),
        createdBy: "usr_other",
        delivery: "sent",
        display: {
          body: "Take a look",
          files: [],
          quotes: [QUOTE],
          texts: [],
        },
        error: undefined,
        markdown: undefined,
        messageId: "msg_user_other",
        parts: [{ kind: "markdown", text: "Take a look" }],
        refs: [],
        role: "user",
        source: "server",
        status: "completed",
        text: "Take a look",
      },
    ]);

    const routeRect = view.container
      .querySelector(".comma-chat-route")!
      .getBoundingClientRect();
    const quoteButton = view.container.querySelector<HTMLButtonElement>(
      '[data-testid="chat-message-quote"] button'
    )!;
    await userEvent.hover(quoteButton);
    const card = page.getByRole("tooltip");
    await expect.element(card).toBeVisible();
    finishCardMotion(card.element());

    const cardRect = card.element().getBoundingClientRect();
    expect(card.element().dataset.bounded).toBe("true");
    expect(card.element().dataset.align).toBeUndefined();
    expect(cardRect.width).toBeLessThanOrEqual(routeRect.width - 24 + 1);
    expect(cardRect.left).toBeGreaterThanOrEqual(routeRect.left);
    expect(cardRect.right).toBeLessThanOrEqual(routeRect.right);
  });
});
