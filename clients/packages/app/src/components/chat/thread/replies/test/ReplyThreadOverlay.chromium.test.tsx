import "@comma/ui/styles.css";
import "@comma/app/styles.css";

import type { ChatQuestionPart } from "@comma/chat-contract";
import type { ChatMessage } from "@comma/core/chat";
import { messageMarkdown } from "@comma/core/markdown";
import { initializeCommaI18n } from "@comma/i18n";
import { cleanup, render } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { afterEach, beforeAll, expect, it, vi } from "vitest";
import { page } from "vitest/browser";
import { ConversationThread } from "../../ConversationThread";

beforeAll(() => {
  initializeCommaI18n(["en"]);
});

afterEach(() => {
  cleanup();
  document.body.replaceChildren();
});

const SAMPLE_MARKDOWN = [
  "Done, opened PR [#5821](https://github.com/AFK-surf/Cue/pull/5821) on `fix/chat-dock-active-sections` (`d4d6f7ba0`).",
  "### Changes",
  "- `ChatTaskPanel.tsx`: remove the segmented filter bar and split `In progress` / `Loops` sections.",
  "- `styles.css` & `en.json` / `zh-CN.json`: remove unused filter rules and add section labels.",
  "- Add regression tests in `ChatTaskPanel.test.tsx` and `ChatTaskPanel.chromium.test.tsx`.",
  "### Before / After",
  "1. 1 in-progress + 1 Loop (light theme)",
  "2. Same scenario in dark mode",
  "3. Mixed multi-item list",
  "Checks passed across unit, browser, foundation, and typecheck suites.",
].join("\n\n");

function assistantMessage(): ChatMessage {
  const question: ChatQuestionPart = {
    allowOther: true,
    choices: [
      { id: "revise", label: "Needs changes", description: "Tell me what to adjust" },
      {
        id: "merge",
        label: "Looks good",
        description: "Squash merge PR #5821 once CI is green",
        recommended: true,
      },
    ],
    independent: true,
    kind: "question",
    messageId: "msg_a1",
    multiSelect: false,
    prompt: "Confirm whether the updated Running & Loops layout is ready to merge",
    state: { status: "open" },
  };
  const parts: ChatMessage["parts"] = [
    { kind: "markdown", text: SAMPLE_MARKDOWN },
    question,
  ];
  return {
    attachments: [],
    blocksKey: undefined,
    clientRequestId: undefined,
    createdAt: Date.UTC(2026, 10, 28, 10, 0, 0),
    createdBy: undefined,
    delivery: "sent",
    error: undefined,
    markdown: messageMarkdown(parts) as ChatMessage["markdown"],
    messageId: "msg_a1",
    parts,
    refs: [],
    role: "assistant",
    source: "server",
    status: "completed",
    text: SAMPLE_MARKDOWN,
  };
}

it("applies bubble chrome, inline code fill, and Markdown block spacing inside the reply thread overlay", async () => {
  await page.viewport(820, 820);
  const core = createScriptedCore();
  const messages = [assistantMessage()];

  const view = render(
    core.wrap(
      <div
        style={{
          background: "var(--color-main-panel-bg)",
          display: "flex",
          flexDirection: "column",
          height: 820,
          width: 820,
        }}
      >
        <ConversationThread
          groupId="grp_1"
          messages={messages}
          onDiscard={vi.fn()}
          onExitReplyThread={vi.fn()}
          onRetry={vi.fn()}
          replyThread={{
            progress: { index: 2, total: 2 },
            rootId: "msg_a1",
            targetId: undefined,
          }}
          workspaceId="wsp_1"
        />
      </div>
    )
  );

  const overlay = view.container.querySelector<HTMLElement>(
    ".comma-chat-reply-thread"
  )!;
  expect(overlay).not.toBeNull();

  await Promise.all(
    overlay.getAnimations({ subtree: true }).map((animation) => animation.finished)
  );

  const bubble = overlay.querySelector<HTMLElement>(".markdown-stream-bubble")!;
  expect(bubble).not.toBeNull();
  const bubbleStyle = getComputedStyle(bubble);
  expect(bubbleStyle.backgroundColor).not.toBe("rgba(0, 0, 0, 0)");
  expect(Number.parseFloat(bubbleStyle.paddingTop)).toBeGreaterThanOrEqual(10);
  expect(Number.parseFloat(bubbleStyle.paddingLeft)).toBeGreaterThanOrEqual(12);
  expect(Number.parseFloat(bubbleStyle.borderTopLeftRadius)).toBeGreaterThanOrEqual(16);

  const inlineCode = bubble.querySelector<HTMLElement>(".markdown-stream-inline-code")!;
  expect(inlineCode).not.toBeNull();
  expect(getComputedStyle(inlineCode).backgroundColor).not.toBe(
    bubbleStyle.backgroundColor
  );

  const blocks = [
    ...bubble.querySelectorAll<HTMLElement>(".markdown-stream-bubble-block"),
  ];
  expect(blocks.map((block) => block.dataset.nodeType)).toEqual([
    "paragraph",
    "heading",
    "list",
    "heading",
    "list",
    "paragraph",
  ]);
  expect(Number.parseFloat(getComputedStyle(blocks[1]!).marginTop)).toBe(20);
  expect(Number.parseFloat(getComputedStyle(blocks[2]!).marginTop)).toBe(12);
  expect(Number.parseFloat(getComputedStyle(blocks[3]!).marginTop)).toBe(20);
  expect(Number.parseFloat(getComputedStyle(blocks[4]!).marginTop)).toBe(12);
  expect(Number.parseFloat(getComputedStyle(blocks[5]!).marginTop)).toBe(12);
});
