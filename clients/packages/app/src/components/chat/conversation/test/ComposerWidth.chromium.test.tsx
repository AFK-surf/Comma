import "@comma/ui/styles.css";
import "@comma/app/styles.css";

import type { ChatMessage, ConversationChannelState } from "@comma/core/chat";
import { messageMarkdown } from "@comma/core/markdown";
import { initializeCommaI18n } from "@comma/i18n";
import { cleanup, render } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { ChatPanelMessageItem } from "@comma/ui/components/chat-panel";
import { TaskChatPanel } from "@comma/ui/components/task-chat-panel";
import {
  Outlet,
  RouterProvider,
  createMemoryHistory,
  createRootRoute,
  createRoute,
  createRouter,
} from "@tanstack/react-router";
import type { ReactElement } from "react";
import { afterEach, beforeAll, expect, it, vi } from "vitest";
import { page } from "vitest/browser";
import { fixedDraftSource } from "../../composer/conversationDraft";
import { ConversationView, type ConversationViewActions } from "../ConversationView";

beforeAll(() => {
  initializeCommaI18n(["en"]);
});

afterEach(() => {
  cleanup();
  document.body.style.margin = "";
  document.body.replaceChildren();
});

function makeMessage(
  id: string,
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
    markdown: messageMarkdown(parts) as ChatMessage["markdown"],
    messageId: id,
    parts,
    refs: [],
    role,
    source: "server",
    status: "completed",
    text,
  };
}

const MESSAGES: ChatMessage[] = [
  makeMessage(
    "msg_1",
    "assistant",
    "Daily report summary.",
    Date.UTC(2026, 10, 28, 0, 5, 0)
  ),
  makeMessage(
    "msg_2",
    "user",
    "What date does this cover?",
    Date.UTC(2026, 10, 28, 15, 29, 0)
  ),
];

function makeState(): ConversationChannelState {
  return {
    activity: undefined,
    assistantDraft: undefined,
    awaitingReply: false,
    awaitingSince: undefined,
    awaitingTimedOut: false,
    connection: "live",
    conversation: {
      id: "cnv_width",
      group_id: "grp_1",
      kind: "agent_task",
      title: "Daily 8am report",
      status: "completed",
    },
    draft: "",
    draftAttachments: [],
    errorKind: undefined,
    lastBackoffMs: 0,
    messages: MESSAGES,
    pending: [],
    participantStatus: undefined,
    serverMessages: MESSAGES,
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

async function renderWithRouter(ui: ReactElement) {
  const core = createScriptedCore();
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

async function renderVariant(
  variant: "home" | "rail" | "route",
  width: number,
  height: number
) {
  document.body.style.margin = "0";
  await page.viewport(width, height);
  const view = await renderWithRouter(
    <div style={{ display: "flex", flexDirection: "column", height, width }}>
      <ConversationView
        actions={makeActions()}
        conversationId="cnv_width"
        draftSource={fixedDraftSource("")}
        groupId="grp_1"
        live
        state={makeState()}
        surfaceActive
        variant={variant}
        workspaceId="wsp_1"
      />
    </div>
  );
  const column = view.container.querySelector<HTMLElement>(".comma-chat-column")!;
  const frame = view.container.querySelector<HTMLElement>(
    ".comma-chat-composer-frame"
  )!;
  const composer = view.container.querySelector<HTMLElement>(".comma-chat-composer")!;
  const userBubble = view.container.querySelector<HTMLElement>(
    ".comma-chat-user-bubble"
  )!;
  return {
    column: column.getBoundingClientRect(),
    composer: composer.getBoundingClientRect(),
    frame: frame.getBoundingClientRect(),
    userBubble: userBubble.getBoundingClientRect(),
  };
}

it("caps and centers wide rail chat at 744px like router chat while keeping narrow rail full width", async () => {
  const wide = await renderVariant("rail", 1085, 700);
  expect(Math.round(wide.column.width)).toBe(744);
  expect(Math.round(wide.frame.width)).toBe(744);
  expect(Math.round(wide.composer.width)).toBe(712);
  expect(
    Math.abs((wide.frame.left + wide.frame.right) / 2 - 1085 / 2)
  ).toBeLessThanOrEqual(1);
  expect(Math.abs(wide.column.left - wide.frame.left)).toBeLessThanOrEqual(1);
  expect(Math.abs(wide.composer.left - (wide.frame.left + 32))).toBeLessThanOrEqual(1);
  expect(Math.abs(wide.composer.right - wide.frame.right)).toBeLessThanOrEqual(1);
  expect(Math.abs(wide.composer.right - wide.userBubble.right)).toBeLessThanOrEqual(1);
  cleanup();

  const narrow = await renderVariant("rail", 504, 700);
  expect(Math.round(narrow.column.width)).toBe(472);
  expect(Math.round(narrow.frame.width)).toBe(472);
  expect(Math.round(narrow.composer.width)).toBe(440);
  expect(Math.abs(narrow.composer.right - narrow.frame.right)).toBeLessThanOrEqual(1);
  expect(Math.abs(narrow.composer.right - narrow.userBubble.right)).toBeLessThanOrEqual(
    1
  );
});

it("aligns rail max-width with home router chat and full route conversations", async () => {
  const route = await renderVariant("route", 1200, 700);
  expect(Math.round(route.column.width)).toBe(744);
  expect(Math.round(route.frame.width)).toBe(744);
  expect(Math.round(route.composer.width)).toBe(712);
  expect(Math.abs(route.composer.right - route.frame.right)).toBeLessThanOrEqual(1);
  expect(Math.abs(route.composer.right - route.userBubble.right)).toBeLessThanOrEqual(
    1
  );
  cleanup();

  const home = await renderVariant("home", 1600, 700);
  expect(Math.round(home.column.width)).toBe(744);
  expect(Math.round(home.frame.width)).toBe(744);
  expect(Math.round(home.composer.width)).toBe(712);
  expect(Math.abs(home.composer.right - home.frame.right)).toBeLessThanOrEqual(1);
  expect(Math.abs(home.composer.right - home.userBubble.right)).toBeLessThanOrEqual(1);
});

async function renderTaskPanel(width: number) {
  document.body.style.margin = "0";
  await page.viewport(width, 600);
  const view = render(
    <div style={{ display: "flex", height: 600, width }}>
      <TaskChatPanel
        aiInputProps={{
          "aria-label": "Continue task",
          onSubmit: vi.fn(),
          placeholder: "Type / for commands, @ for context",
          value: "",
        }}
        className="w-full"
        onClose={vi.fn()}
        title="Daily 8am report"
      >
        <ChatPanelMessageItem
          message={{
            author: "Worker",
            content: "Summary message.",
            id: "t1",
            kind: "assistant",
          }}
          variant="task"
        />
        <ChatPanelMessageItem
          message={{
            author: "user@cue.surf",
            content: "What date does this cover?",
            id: "t2",
            kind: "user",
          }}
          variant="task"
        />
      </TaskChatPanel>
    </div>
  );
  const heading = view.container.querySelector<HTMLElement>("h2")!;
  const scrollContent = view.container
    .querySelector<HTMLElement>('[data-slot="scroll-area-content"]')!
    .getBoundingClientRect();
  const composer = view.container
    .querySelector<HTMLElement>('[data-testid="ai-input-shell"]')!
    .getBoundingClientRect();
  const userMessage = view.container
    .querySelector<HTMLElement>('[data-slot="chat-panel-message"][data-kind="user"]')!
    .getBoundingClientRect();
  const headingRect = heading.getBoundingClientRect();
  const headingPaddingLeft = Number.parseFloat(getComputedStyle(heading).paddingLeft);
  return {
    composer,
    headingTextLeft: headingRect.left + headingPaddingLeft,
    scrollContent,
    userMessage,
  };
}

it("caps and centers TaskChatPanel title, messages, and composer at 744px when wide and keeps narrow full width", async () => {
  const wide = await renderTaskPanel(960);
  // Scroll content has 24px horizontal padding on each side around the 744px column.
  expect(Math.round(wide.composer.width)).toBe(744);
  expect(
    Math.abs(wide.composer.left - (wide.scrollContent.left + 24))
  ).toBeLessThanOrEqual(1);
  expect(
    Math.abs(wide.composer.right - (wide.scrollContent.right - 24))
  ).toBeLessThanOrEqual(1);
  expect(Math.abs(wide.composer.right - wide.userMessage.right)).toBeLessThanOrEqual(1);
  expect(Math.abs(wide.headingTextLeft - wide.composer.left)).toBeLessThanOrEqual(1);
  expect(
    Math.abs((wide.composer.left + wide.composer.right) / 2 - 960 / 2)
  ).toBeLessThanOrEqual(1);
  cleanup();

  const narrow = await renderTaskPanel(500);
  expect(Math.round(narrow.composer.width)).toBe(451);
  expect(
    Math.abs(narrow.composer.right - narrow.userMessage.right)
  ).toBeLessThanOrEqual(1);
});
