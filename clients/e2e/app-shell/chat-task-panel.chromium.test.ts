import { expect, test, type Locator } from "./support/page";
import { waitForSettledMotion } from "./support/motion";
import type { WebAppStubOptions } from "./fixtures/web-app/stub";
import {
  stepUntil,
  stepUntilAnimationsFinish,
  testClock,
} from "./support/virtual-time";
import { useWebApp } from "./support/web-app";
import { chatSmokeTaskLoop } from "../p0/chat-stub-records";

// The Tasks panel and inline Tasks, on the web app as one world
// (./support/web-app): the app, its client core's worker and the chat stub
// server move on the test's time. Each test starts the stub with its own
// options.

// The chat stub's task (e2e/p0/chat-stub.ts, chatSmokeTaskConversation): the
// stub itself runs in its own process, not in this page.
const smokeTaskId = "cnv_public_task_smoke";
const taskTitle = "冒烟任务";

const taskFleet = [
  { id: "cnv_task_fleet_1", status: "in_progress", title: "整理季度 OKR 草稿" },
  { id: "cnv_task_fleet_2", status: "needs_review", title: "翻译产品发布公告" },
  {
    id: "cnv_task_fleet_3",
    status: "in_progress",
    title: "汇总本周用户反馈并归类到对应模块，标注优先级和负责人，输出跟进清单",
  },
  { id: "cnv_task_fleet_4", status: "needs_review", title: "生成周报摘要" },
  { id: "cnv_task_fleet_5", status: "in_progress", title: "排查构建缓存问题" },
  // Ended Tasks: they never dock.
  { id: "cnv_task_fleet_6", status: "completed", title: "归档上周会议纪要" },
  { id: "cnv_task_fleet_7", status: "cancelled", title: "预订周五晚餐" },
] as const;

// The second task of "inline tasks reuse independent sidebar tabs…".
const secondTask = {
  id: "cnv_second_task",
  status: "needs_review",
  title: "Second task",
};

// Quick Chat reaches Home as the person's words. A later Router reply can
// name a Task, just as it can after a typed request.
const quickChatWords = "Book a table for four tonight";
const quickChatMessage = {
  actor_type: "user",
  content: [{ type: "text", text: quickChatWords }],
  created_at: 1_720_000_001,
  kind: "message",
  message_id: "msg-quick-chat",
  metadata: { source: "group_router", message_type: "quick_chat" },
} as const;
const quickChatRouterReply = {
  actor_type: "agent",
  content: [
    { type: "text", text: "I created a task to book the table." },
    {
      type: "conversation_ref",
      conversation_id: smokeTaskId,
      kind: "agent_task",
      presentation: "inline",
    },
  ],
  created_at: 1_720_000_002,
  kind: "message",
  message_id: "msg-quick-chat-router",
} as const;

// A reply long enough that the transcript scrolls whatever the run adds.
const longPriorReply = Array.from(
  { length: 40 },
  (_, index) => `第 ${index + 1} 段：这是一段较长的回复，用来把历史撑过一个视口。`
).join("\n\n");

const stubs: Record<string, WebAppStubOptions["stub"]> = {
  "Quick Chat shows the person's words before a Router reply creates a Task card": {
    taskStatus: "in_progress",
    workspaceTranscript: [],
  },
  "a stored Quick Chat message still opens the Task it names": {
    taskStatus: "in_progress",
    workspaceTranscript: [
      {
        ...quickChatMessage,
        content: [quickChatMessage.content[0], quickChatRouterReply.content[1]],
      },
    ],
  },
  "agent-created task docks above the composer, reveals its turn, and opens its chat": {
    assistantReply: "我已经创建了任务",
    inlineTaskReference: true,
    taskStatus: "in_progress",
  },
  "archive sits with a settled task's reveal actions": {
    assistantReply: "我已经创建了任务",
    inlineTaskReference: true,
    taskStatus: "ready_for_review",
  },
  "a revealed task turn releases the bounded window after handoff": {
    assistantReply: "我已经创建了任务",
    inlineTaskReference: true,
    laterChatTurns: 8,
    taskStatus: "in_progress",
  },
  "six tasks keep creation order and scroll inside the panel": {
    assistantReply: "我已经创建了任务",
    extraInlineTasks: taskFleet,
    inlineTaskReference: true,
    taskStatus: "in_progress",
  },
  "a revealed turn holds while the run keeps working": {
    assistantReply: "我已经创建了任务",
    inlineTaskReference: true,
    keepThinkingAfterReply: true,
    laterChatTurns: 60,
    taskStatus: "in_progress",
  },
  "focus returning to a chip the run has scrolled past leaves the reader at the tail": {
    assistantReply: "我已经创建了任务",
    inlineTaskReference: true,
    keepThinkingAfterReply: true,
    priorAssistantReply: longPriorReply,
    priorUserMessage: "先讲讲背景",
    taskStatus: "in_progress",
    thinkingChunk: "正在整理这一步的结果。".repeat(4),
  },
  "Home task row stays mounted and does not reveal again across Inbox refresh: settled":
    {
      includeTaskInInbox: true,
      inlineTaskReference: true,
      taskStatus: "ready_for_review",
    },
  "Home task row stays mounted and does not reveal again across Inbox refresh: in-flight":
    {
      includeTaskInInbox: true,
      inlineTaskReference: true,
      taskStatus: "ready_for_review",
    },
  "Home task row stays mounted and does not reveal again across Inbox refresh: reduced-motion":
    {
      includeTaskInInbox: true,
      inlineTaskReference: true,
      taskStatus: "ready_for_review",
    },
  "archived inline tasks remain visible and inert, and task previews stay outside the browser sidebar":
    {
      assistantReply: "[Open docs](https://example.com/docs)",
      inlineTaskReference: true,
      includeTaskInInbox: true,
      taskConversationExtras: { labels: ["lbl_work"], origin: "comma" },
      taskLabels: [{ id: "lbl_work", name: "Work", color: "blue" }],
      taskStatus: "completed",
    },
  "a Loop Task's inline hover card stays at its chip": {
    inlineTaskReference: true,
    taskLoop: chatSmokeTaskLoop,
    taskStatus: "active",
  },
  "inline tasks reuse independent sidebar tabs and route explicit opens to task details":
    {
      inlineTaskReference: true,
      extraInlineTasks: [secondTask],
      additionalTaskRefs: [
        {
          ...secondTask,
          browserLink: { label: "Docs", url: "https://example.com/docs" },
        },
      ],
      taskStatus: "completed",
      taskTranscript: [
        {
          message_id: "task-sidebar-reply",
          actor_type: "agent",
          agent_id: "actor_worker",
          role_label: "worker",
          kind: "message",
          created_at: 1720000010,
          content: [{ type: "text", text: "The task result is ready." }],
        },
      ],
    },
};

/**
 * Moves page time a frame at a time until `check` passes on what `read` gives
 * (as Playwright's `expect.poll` waits), then checks it once more so a
 * failure reports the value.
 */
async function eventually<T>(read: () => T | Promise<T>, check: (value: T) => void) {
  await stepUntil(async () => {
    try {
      check(await read());
      return true;
    } catch {
      return false;
    }
  });
  check(await read());
}

const app = useWebApp(
  (name) => {
    const stub = stubs[name];
    if (!stub) throw new Error(`No chat stub for "${name}"`);
    return stub;
  },
  { records: true }
);

async function waitForFloatingRouterTransition(page: Parameters<typeof app.open>[0]) {
  // Let Chromium commit the new data-open/data-expanded styles so all morph
  // transitions (including delayed stage opacity/transform) exist before
  // fast-forwarding them deterministically to rest.
  await testClock().advanceFrames(2);
  await page.evaluate(() => {
    const shell = document.querySelector<HTMLElement>(
      '[data-testid="floating-router-window"]'
    );
    if (!shell) return;
    void shell.getBoundingClientRect();
    const targets = [
      shell,
      document.querySelector<HTMLElement>(".comma-router-trigger-host"),
    ];
    for (const target of targets) {
      if (!target) continue;
      for (const animation of target.getAnimations()) {
        if (animation.effect?.getComputedTiming().iterations !== Infinity) {
          animation.finish();
        }
      }
    }
  });
  await testClock().advanceFrames(1);
}

async function openFloatingRouter(page: Parameters<typeof app.open>[0]) {
  await page.getByTestId("floating-router-button").click();
  await expect(page.getByTestId("floating-router-window")).toHaveAttribute(
    "data-open",
    "true"
  );
  await waitForFloatingRouterTransition(page);
  // The conversation mounts in a transition after the window frame paints.
  await expect(
    page.getByTestId("floating-router-window").locator(".comma-chat-composer")
  ).toBeVisible();
}

test("inline tasks reuse independent sidebar tabs and route explicit opens to task details", async ({
  page,
}) => {
  await app.open(page);
  await openFloatingRouter(page);
  const main = page.locator('.comma-chat-route[data-variant="home"]');
  await main.getByRole("textbox", { name: "AI prompt" }).fill("Create tasks");
  await main.getByRole("button", { name: "Send", exact: true }).click();
  const first = main.getByTestId(`chat-inline-task-${smokeTaskId}`);
  const second = main.getByTestId(`chat-inline-task-${secondTask.id}`);
  const routerGroup = main.locator('[data-actor-role="router"]');
  await expect(routerGroup).toHaveCount(2);
  // Home replies omit the redundant Router label and avatar.
  await expect(routerGroup.first()).toHaveAttribute(
    "data-router-identity-hidden",
    "true"
  );
  await expect(routerGroup.last()).toHaveAttribute(
    "data-router-identity-hidden",
    "true"
  );
  await expect(routerGroup.locator(".comma-chat-assistant-source-label")).toHaveCount(
    0
  );
  await expect(routerGroup.locator(".comma-chat-assistant-router-mark")).toHaveCount(0);
  await first.click();
  const sidebar = page.getByTestId("chat-sidebar");
  await expect(sidebar.getByRole("tab", { name: taskTitle })).toBeVisible();
  await expect(sidebar.locator(".markdown-stream-bubble").first()).toBeVisible();
  await eventually(
    async () => {
      const bubble = await sidebar
        .locator(".markdown-stream-bubble")
        .first()
        .boundingBox();
      const input = await sidebar.locator(".comma-chat-composer").boundingBox();
      return Math.abs(bubble!.x - input!.x);
    },
    (value) => expect(value).toBeLessThanOrEqual(1)
  );
  // The sidebar is still opening: the thread narrows under the pointer.
  await stepUntilAnimationsFinish();
  await second.click();
  await expect(sidebar.getByRole("tab", { name: secondTask.title })).toBeVisible();
  await expect(sidebar.getByRole("tab", { name: taskTitle })).toBeVisible();
  await first.click();
  await expect(sidebar.getByRole("tab", { name: taskTitle })).toHaveAttribute(
    "aria-selected",
    "true"
  );
  await expect(sidebar.getByRole("tab", { name: taskTitle })).toHaveCount(1);
  await expect(
    sidebar
      .getByRole("tab", { name: taskTitle })
      .locator('[data-task-status="completed"]')
  ).toBeVisible();
  await sidebar.getByRole("tab", { name: secondTask.title }).hover();
  await sidebar.getByRole("button", { name: "Close Second task" }).click();
  await expect(sidebar.getByRole("tab", { name: secondTask.title })).toHaveCount(0);

  await first.click({ button: "right" });
  await expect(
    page.getByRole("menuitem", { name: "Open in sidebar", exact: true })
  ).toBeVisible();
  await page.getByRole("menuitem", { name: "Open task", exact: true }).click();
  const taskPath = `/tasks/${"ws-smoke"}/${"grp-smoke"}/${smokeTaskId}`;
  await expect(page).toHaveURL(new RegExp(`#${taskPath}$`));
  await page.goBack();
  await first.click({ modifiers: ["Meta"] });
  await expect(page).toHaveURL(new RegExp(`#${taskPath}$`));
  // Home returns with the chip wherever the layout puts it. A pointer left on
  // it would open its hover card on return, in an order against the core's
  // replies that the browser's hover timing decides.
  await page.mouse.move(0, 0);
  await page.goBack();
  await first.click();
  await sidebar.getByRole("button", { name: "Open task", exact: true }).click();
  await expect(page).toHaveURL(new RegExp(`#${taskPath}$`));
});

test("a Loop Task's inline hover card stays at its chip", async ({ page }) => {
  await app.open(page);
  await openFloatingRouter(page);
  // Expand the floating window so the inline chip sits away from the right
  // viewport edge and its hover card aligns directly with the chip rather than
  // clamping against the window boundary.
  await page.getByTestId("floating-router-expand").click();
  await waitForFloatingRouterTransition(page);
  const main = page.locator('.comma-chat-route[data-variant="home"]');
  await main.getByRole("textbox", { name: "AI prompt" }).fill("Create tasks");
  await main.getByRole("button", { name: "Send", exact: true }).click();
  const chip = main.getByTestId(`chat-inline-task-${smokeTaskId}`);
  await expect(chip).toBeVisible();
  await stepUntilAnimationsFinish();
  await chip.hover();
  const card = page.locator('[data-slot="hover-card"]');
  await expect(card).toBeVisible();
  await expect(card.locator('[data-chip="schedule"]')).toBeVisible();
  await eventually(
    async () => {
      const [cardBox, chipBox] = await Promise.all([
        card.boundingBox(),
        chip.boundingBox(),
      ]);
      return Math.abs(cardBox!.x - chipBox!.x);
    },
    (distance) => expect(distance).toBeLessThanOrEqual(1)
  );
});

test("archived inline tasks remain visible and inert, and task previews stay outside the browser sidebar", async ({
  page,
}) => {
  await app.open(page);
  await openFloatingRouter(page);
  const main = page.locator('.comma-chat-route[data-variant="home"]');
  await main
    .getByRole("textbox", { name: "AI prompt" })
    .fill(`Check [${taskTitle}](comma:task/${smokeTaskId})`);
  await main.getByRole("button", { name: "Send", exact: true }).click();
  await main.getByRole("link", { name: "Open docs" }).click();
  const sidebar = page.getByTestId("chat-sidebar");
  await expect(sidebar).toBeVisible();
  const external = sidebar
    .getByRole("form", { name: "Browser navigation" })
    .getByRole("button", { name: "Open in default browser", exact: true });
  await external.hover();
  await expect(
    page.getByRole("tooltip", { name: "Open in default browser" })
  ).toBeVisible();
  const popupPromise = page.waitForEvent("popup");
  await external.click();
  const popup = await popupPromise;
  await expect(popup).toHaveURL("https://example.com/docs");
  await popup.close();

  const userTask = main
    .locator('[data-slot="chat-user-output"]')
    .getByTestId(`chat-inline-task-${smokeTaskId}`);
  // The card draws its chips from the Task record while its preview fails.
  await app.stub().call("setTaskPreviewsFailing", true);
  await userTask.hover();
  const card = page.locator('[data-slot="hover-card"]');
  await expect(card).toBeVisible();
  await expect(card.getByTestId("task-card-label")).toHaveText("Work");
  await expect(card.getByTestId("task-card-platform")).toHaveText("Comma");
  await app.stub().call("setTaskPreviewsFailing", false);

  await eventually(
    async () => {
      const [preview, boundary, side] = await Promise.all([
        card.boundingBox(),
        main.boundingBox(),
        sidebar.boundingBox(),
      ]);
      return Boolean(
        preview &&
        boundary &&
        side &&
        preview.x >= boundary.x &&
        preview.x + preview.width <= Math.min(boundary.x + boundary.width, side.x) + 1
      );
    },
    (inside) => expect(inside).toBe(true)
  );
  await userTask.click({ button: "right" });
  await page.getByRole("menuitem", { name: "Archive task", exact: true }).click();
  const references = main.getByTestId(`chat-inline-task-${smokeTaskId}`);
  await expect(references).toHaveCount(2);
  for (const reference of await references.all()) {
    await expect(reference).toHaveAttribute("data-status", "archived");
    await expect(reference).toHaveAttribute("aria-disabled", "true");
    await expect(reference).toContainText(taskTitle);
    await expect(reference.locator("svg")).toHaveCount(1);
    await reference.click({ force: true });
    await reference.click({ button: "right", force: true });
    await expect(page.getByRole("menu")).toHaveCount(0);
  }
  await expect(page).not.toHaveURL(/#\/tasks\//);
});

test("agent-created task docks above the composer, reveals its turn, and opens its chat", async ({
  page,
}) => {
  await app.open(page);
  await openFloatingRouter(page);

  const content = page.getByRole("region", { name: "Content" });
  const composer = content.locator(".comma-chat-composer");
  await composer.getByRole("textbox", { name: "AI prompt" }).fill("请完成冒烟任务");
  await composer.getByRole("button", { name: "Send" }).click();

  const panel = content.getByTestId("chat-task-panel");
  await expect(panel).toBeVisible();
  const toggle = panel.getByTestId("chat-task-panel-toggle");
  await expect(toggle).toContainText("1 running");
  await expect(toggle).toHaveAttribute("aria-expanded", "false");

  for (const width of [1280, 800, 500]) {
    await page.setViewportSize({ width, height: 800 });
    await eventually(
      async () => {
        const bubble = await content
          .locator(".markdown-stream-bubble")
          .first()
          .boundingBox();
        const input = await composer.boundingBox();
        const tasks = await panel.boundingBox();
        return Math.max(
          Math.abs(bubble!.x - input!.x),
          Math.abs(bubble!.x - tasks!.x),
          Math.abs(tasks!.x + tasks!.width - input!.x - input!.width)
        );
      },
      (value) => expect(value).toBeLessThanOrEqual(1)
    );
  }

  // The panel docks above the input, inside the composer frame.
  expect(
    await page.evaluate(() => {
      const dockedPanel = document.querySelector(".comma-chat-task-panel");
      const composerShell = document.querySelector(".comma-chat-composer-shell");
      return dockedPanel && composerShell
        ? Boolean(
            dockedPanel.compareDocumentPosition(composerShell) &
            Node.DOCUMENT_POSITION_FOLLOWING
          )
        : false;
    })
  ).toBe(true);

  // Holding the Active Tasks pill must not shrink its hit target or text.
  await toggle.hover();
  await waitForSettledMotion(page.locator("body"));
  const beforePress = await toggle.boundingBox();
  await page.mouse.down();
  await waitForSettledMotion(toggle);
  const duringPress = await toggle.boundingBox();
  expect(duringPress!.width).toBeCloseTo(beforePress!.width, 1);
  expect(duringPress!.height).toBeCloseTo(beforePress!.height, 1);
  await page.mouse.up();
  await expect(toggle).toHaveAttribute("aria-expanded", "true");
  const item = panel.getByTestId(`chat-task-item-${smokeTaskId}`);
  await expect(item).toContainText(taskTitle);
  await expect(item).toContainText("In progress");

  await toggle.focus();
  await page.keyboard.press("Enter");
  await expect(toggle).toHaveAttribute("aria-expanded", "false");
  await expect(item).toHaveCount(0);
  await page.keyboard.press("Enter");
  await expect(toggle).toHaveAttribute("aria-expanded", "true");
  await expect(item).toBeVisible();

  // The row's text actions live under the pointer.
  const reveal = item.getByRole("button", { name: /^Reveal in chat:/ });
  await expect(reveal).toHaveText("Reveal in Chat");
  expect(await reveal.evaluate((element) => getComputedStyle(element).opacity)).toBe(
    "0"
  );
  await item.hover();
  await eventually(
    async () => reveal.evaluate((element) => getComputedStyle(element).opacity),
    (value) => expect(value).toBe("1")
  );

  await reveal.click();
  await expect(
    content.locator('[data-message-id="msg-assistant-smoke"]')
  ).toBeInViewport();
  await expect(toggle).toHaveAttribute("aria-expanded", "false");

  // Anywhere else on the row — here its leading inset, outside every
  // control's own box — opens the Task's chat beside this one, the way the
  // Task's chip in the transcript does. It is navigation: the row stays, and
  // this chat stays as it was.
  await toggle.click();
  const sidebarChat = page.getByTestId(`chat-sidebar-conversation-${smokeTaskId}`);
  const replyThread = content.getByRole("region", { name: "Reply thread" });
  await expect(sidebarChat).toHaveCount(0);
  await expect(replyThread).toHaveCount(0);
  await item.click({ position: { x: 2, y: 2 } });
  await expect(sidebarChat).toBeVisible();
  await expect(item).toBeVisible();
  await expect(replyThread).toHaveCount(0);
});

test("Quick Chat shows the person's words before a Router reply creates a Task card", async ({
  page,
}) => {
  await app.open(page);
  await openFloatingRouter(page);

  const content = page.getByRole("region", { name: "Content" });
  // The chat's next read brings the spoken words, without creating a Task.
  await eventually(
    async () => (await app.stub().call("initialChatSnapshotServed")) as boolean,
    (served) => expect(served).toBe(true)
  );
  await app.stub().call("publishWorkspaceChatMessage", quickChatMessage);
  const spoken = content.locator(
    '[data-slot="chat-user-output"][data-message-id="msg-quick-chat"]'
  );
  await expect(spoken.locator(".comma-chat-user-bubble")).toHaveText(quickChatWords);
  await expect(content.getByTestId("chat-task-card-" + smokeTaskId)).toHaveCount(0);
  await expect(content.getByTestId("chat-task-panel")).toHaveCount(0);

  await app.stub().call("publishWorkspaceChatMessage", quickChatRouterReply);
  const reply = content.locator('[data-message-id="msg-quick-chat-router"]');
  const card = reply.getByTestId(`chat-task-card-${smokeTaskId}`);
  await expect(card).toContainText(taskTitle);
  await expect(spoken.getByTestId(`chat-task-card-${smokeTaskId}`)).toHaveCount(0);

  // The person's words stay on the right; the Router's Task card sits on
  // the transcript's left edge, in the Router's own reply.
  await waitForSettledMotion(reply);
  const [messageBox, wordsBox, cardBox] = await Promise.all([
    spoken.boundingBox(),
    spoken.locator(".comma-chat-user-bubble").boundingBox(),
    card.boundingBox(),
  ]);
  expect(messageBox).not.toBeNull();
  expect(wordsBox).not.toBeNull();
  expect(cardBox).not.toBeNull();
  expect(Math.abs(cardBox!.x - messageBox!.x)).toBeLessThanOrEqual(1);
  expect(
    Math.abs(wordsBox!.x + wordsBox!.width - messageBox!.x - messageBox!.width)
  ).toBeLessThanOrEqual(1);
  expect(cardBox!.y).toBeGreaterThanOrEqual(wordsBox!.y + wordsBox!.height);

  const panel = content.getByTestId("chat-task-panel");
  await panel.getByTestId("chat-task-panel-toggle").click();
  const item = panel.getByTestId(`chat-task-item-${smokeTaskId}`);
  await expect(item).toContainText("In progress");
  await item.hover();
  await panel.getByTestId(`chat-task-reveal-${smokeTaskId}`).click();
  await expect(reply).toBeInViewport();
  await expect(reply.locator(".comma-chat-assistant-response-body")).toHaveAttribute(
    "data-reveal-highlight",
    "true"
  );

  const sidebarChat = page.getByTestId(`chat-sidebar-conversation-${smokeTaskId}`);
  await expect(sidebarChat).toHaveCount(0);
  await card.click();
  await expect(sidebarChat).toBeVisible();
});

test("a stored Quick Chat message still opens the Task it names", async ({ page }) => {
  await app.open(page);
  await openFloatingRouter(page);
  const spoken = page.locator(
    '[data-slot="chat-user-output"][data-message-id="msg-quick-chat"]'
  );
  await expect(spoken.locator(".comma-chat-user-bubble")).toHaveText(quickChatWords);
  const card = spoken.getByTestId(`chat-task-card-${smokeTaskId}`);
  await expect(card).toContainText(taskTitle);
  await card.click();
  await expect(
    page.getByTestId(`chat-sidebar-conversation-${smokeTaskId}`)
  ).toBeVisible();
});

test("archive sits with a settled task's reveal actions", async ({ page }) => {
  await app.open(page);
  await openFloatingRouter(page);

  const content = page.getByRole("region", { name: "Content" });
  const composer = content.locator(".comma-chat-composer");
  await composer.getByRole("textbox", { name: "AI prompt" }).fill("创建可归档任务");
  await composer.getByRole("button", { name: "Send" }).click();

  const panel = content.getByTestId("chat-task-panel");
  const item = panel.getByTestId(`chat-task-item-${smokeTaskId}`);
  const archive = item.getByRole("button", {
    name: "Archive task",
    exact: true,
  });
  const dismiss = item.locator(".comma-chat-task-item-dismiss");
  const reveal = item.locator(".comma-chat-task-item-reveal");
  const toggleSidebar = page
    .getByTestId("comma-window-bar")
    .getByRole("button", { name: "New tab" });

  // Open the Task, Dismiss, Reveal in Chat, Archive — one hover cluster.
  await expect(item.getByRole("button")).toHaveCount(4);
  await expect(archive).toHaveCount(1);
  await item.hover();
  await expect(archive).toBeVisible();
  await eventually(
    async () => reveal.evaluate((element) => getComputedStyle(element).opacity),
    (value) => expect(value).toBe("1")
  );

  await archive.hover();
  await waitForSettledMotion(archive);
  await eventually(
    async () => dismiss.evaluate((element) => getComputedStyle(element).opacity),
    (value) => expect(value).toBe("1")
  );
  await eventually(
    async () => reveal.evaluate((element) => getComputedStyle(element).opacity),
    (value) => expect(value).toBe("1")
  );

  await toggleSidebar.hover();
  await waitForSettledMotion(toggleSidebar);
  const toggleSidebarHover = await readIconHoverSurface(toggleSidebar);
  expect(toggleSidebarHover).toMatchObject({ height: 28, width: 28 });
  await archive.hover();
  await waitForSettledMotion(archive);
  const archiveHover = await readIconHoverSurface(archive);
  expect(archiveHover.backgroundColor).toBe(toggleSidebarHover.backgroundColor);
  expect(archiveHover.borderRadius).toBe(toggleSidebarHover.borderRadius);
  expect(archiveHover.color).toBe(toggleSidebarHover.color);
  expect(archiveHover).toMatchObject({
    height: 20,
    width: 20,
    paddingBottom: "2px",
    paddingLeft: "2px",
    paddingRight: "2px",
    paddingTop: "2px",
  });

  for (const action of [dismiss, reveal]) {
    const radius = await action.evaluate((element) => {
      const style = getComputedStyle(element);
      return {
        actual: style.borderRadius,
        expected: style.getPropertyValue("--radius-full").trim(),
      };
    });
    expect(radius.actual).toBe(radius.expected);
  }

  const revealBox = await reveal.boundingBox();
  const archiveBox = await archive.boundingBox();
  expect(revealBox).not.toBeNull();
  expect(archiveBox).not.toBeNull();
  expect(revealBox!.x + revealBox!.width).toBeLessThanOrEqual(archiveBox!.x);

  await archive.click();
  await expect(
    page.getByRole("menuitem", { name: "Archive task", exact: true })
  ).toBeVisible();
  // Opening the clustered menu must not open, reveal, or dismiss the row.
  await expect(item).toBeVisible();
  await expect(
    page.getByTestId(`chat-sidebar-conversation-${smokeTaskId}`)
  ).toHaveCount(0);
});

for (const arrivalMode of ["settled", "in-flight", "reduced-motion"] as const) {
  test(`Home task row stays mounted and does not reveal again across Inbox refresh: ${arrivalMode}`, async ({
    page,
  }) => {
    await page.emulateMedia({
      reducedMotion: arrivalMode === "reduced-motion" ? "reduce" : "no-preference",
    });
    await app.open(page);
    await page.evaluate(
      ({ taskId, pause }) => {
        const probe = {
          count: 0,
          duration: "",
          animation: undefined as Animation | undefined,
        };
        document.addEventListener(
          "animationstart",
          (event) => {
            if (
              event.animationName !== "comma-chat-task-item-reveal" ||
              !(event.target instanceof HTMLElement) ||
              event.target.dataset["testid"] !== `chat-task-item-${taskId}`
            )
              return;
            probe.count++;
            probe.duration = getComputedStyle(event.target).animationDuration;
            if (pause && probe.count === 1) {
              const animation = event.target
                .getAnimations()
                .find(
                  (candidate) =>
                    candidate instanceof CSSAnimation &&
                    candidate.animationName === event.animationName
                );
              if (!animation) throw new Error("Task reveal animation not found");
              animation.pause();
              probe.animation = animation;
            }
          },
          true
        );
        Reflect.set(window, "__commaTaskRevealProbe", probe);
      },
      { taskId: smokeTaskId, pause: arrivalMode === "in-flight" }
    );
    await openFloatingRouter(page);
    const home = page.locator('.comma-chat-route[data-variant="home"]');
    await home.getByRole("textbox", { name: "AI prompt" }).fill("创建可归档任务");
    await home.getByRole("button", { name: "Send" }).click();
    const panel = home.getByTestId("chat-task-panel");
    const item = panel.getByTestId(`chat-task-item-${smokeTaskId}`);
    const archive = panel.locator('[aria-label="Archive task"]');
    await expect(item).toBeVisible();
    await expect(archive).toHaveCount(1);
    await eventually(
      () => page.evaluate(() => Reflect.get(window, "__commaTaskRevealProbe").count),
      (value) => expect(value).toBe(1)
    );
    if (arrivalMode === "in-flight") {
      await expect(item).toHaveAttribute("data-arriving", "true");
      expect(
        await page.evaluate(() => {
          const animation = Reflect.get(window, "__commaTaskRevealProbe")
            .animation as Animation;
          return (
            animation.playState === "paused" &&
            Number(animation.currentTime) <
              Number(animation.effect!.getTiming().duration)
          );
        })
      ).toBe(true);
    } else {
      await expect(item).not.toHaveAttribute("data-arriving");
    }
    if (arrivalMode === "reduced-motion") {
      expect(
        await page.evaluate(
          () => matchMedia("(prefers-reduced-motion: reduce)").matches
        )
      ).toBe(true);
      expect(
        await page.evaluate(
          () => Reflect.get(window, "__commaTaskRevealProbe").duration
        )
      ).toBe("0s");
    }
    const originalItem = await item.elementHandle();
    expect(originalItem).not.toBeNull();
    const ownerReads = (await app
      .stub()
      .call("conversationListRequestCount")) as number;
    await page.getByTestId("floating-router-close").click();
    await waitForFloatingRouterTransition(page);
    await page.getByRole("link", { name: "Tasks", exact: true }).click();
    await expect(page.locator('[data-slot="task-view-action"]')).toHaveAttribute(
      "data-current-view",
      "inbox"
    );
    // The list changes while Split view shows it: the client core reads it again.
    await app.stub().call("invalidateTaskList");
    await eventually(
      async () => (await app.stub().call("conversationListRequestCount")) as number,
      (value) => expect(value).toBeGreaterThan(ownerReads)
    );
    // Current owner facts keep the archive control available during revalidation.
    await expect(archive).toHaveCount(1);
    expect(await originalItem!.evaluate((element) => element.isConnected)).toBe(true);
    if (arrivalMode === "in-flight") {
      // Resume the browser's real CSS animation while the Router window is hidden.
      // No synthetic animation events stand in for completion or cancellation.
      await expect(item).toHaveAttribute("data-arriving", "true");
      await page.evaluate(() =>
        (Reflect.get(window, "__commaTaskRevealProbe").animation as Animation).play()
      );
    }
    await expect(item).not.toHaveAttribute("data-arriving");
    await page.getByRole("link", { name: "Home", exact: true }).click();
    await openFloatingRouter(page);
    await expect(item).toBeVisible();
    await expect(archive).toHaveCount(1);
    expect(
      await item.evaluate((element, original) => element === original, originalItem)
    ).toBe(true);
    await waitForSettledMotion(item);
    expect(
      await page.evaluate(() => Reflect.get(window, "__commaTaskRevealProbe").count)
    ).toBe(1);
  });
}

test("a revealed task turn releases the bounded window after handoff", async ({
  page,
}) => {
  await app.open(page);
  await openFloatingRouter(page);

  const content = page.getByRole("region", { name: "Content" });
  const composer = content.locator(".comma-chat-composer");
  await composer.getByRole("textbox", { name: "AI prompt" }).fill("创建任务");
  await composer.getByRole("button", { name: "Send" }).click();

  const thread = content.locator(".comma-home-chat .comma-chat-thread");
  const firstTurn = content.locator('[data-message-id="msg-user-smoke"]');
  await expect(firstTurn).toHaveCount(0);
  await expect(thread).toHaveAttribute("data-comma-turn-window-start", /^[1-9]\d*$/);

  await content.getByTestId("chat-task-panel-toggle").click();
  await content.getByTestId(`chat-task-reveal-${smokeTaskId}`).click();
  await expect(thread).toHaveAttribute("data-comma-turn-window-start", "0");
  await expect(firstTurn).toBeInViewport();

  const viewport = content.locator(
    '.comma-home-chat [data-slot="scroll-area-viewport"]'
  );
  await viewport.evaluate((element) => {
    element.scrollTop = element.scrollHeight;
    element.dispatchEvent(new Event("scroll", { bubbles: true }));
  });
  await eventually(
    () =>
      viewport.evaluate(
        (element) => element.scrollHeight - element.clientHeight - element.scrollTop
      ),
    (value) => expect(value).toBeLessThanOrEqual(1)
  );

  await composer.getByRole("textbox", { name: "AI prompt" }).fill("继续");
  await composer.getByRole("button", { name: "Send" }).click();

  await expect(thread).toHaveAttribute("data-comma-turn-window-start", "1");
  await expect(firstTurn).toHaveCount(0);
  await expect(thread.locator("[data-chat-turn-anchor='true']")).toHaveCount(9);
});

test("six tasks keep creation order and scroll inside the panel", async ({ page }) => {
  await app.open(page);
  await openFloatingRouter(page);

  const content = page.getByRole("region", { name: "Content" });
  const composer = content.locator(".comma-chat-composer");
  await composer.getByRole("textbox", { name: "AI prompt" }).fill("请安排这些任务");
  await composer.getByRole("button", { name: "Send" }).click();

  const panel = content.getByTestId("chat-task-panel");
  await expect(panel).toBeVisible();

  // Needs-review tasks split into the left focus strip (+1 for the second);
  // running tasks split into the right active pill (4 running).
  const focus = panel.getByTestId("chat-dock-attention-focus");
  await expect(focus).toContainText(taskFleet[1].title);
  await expect(panel.getByTestId("chat-dock-attention-toggle")).toContainText("+1");
  await expect(panel.getByTestId("chat-task-panel-toggle")).toContainText("4 running");

  // Open the attention popover: both Needs Review tasks keep creation order.
  await panel.getByTestId("chat-dock-attention-toggle").click();
  await expect(panel.locator(".comma-chat-task-item")).toHaveCount(2);
  await expect(panel.getByTestId("chat-task-item-cnv_task_fleet_2")).toContainText(
    "Needs Review"
  );
  await expect(panel.getByTestId("chat-task-item-cnv_task_fleet_4")).toContainText(
    "Needs Review"
  );
  // A done or cancelled Task never docks.
  await expect(panel.getByTestId("chat-task-item-cnv_task_fleet_6")).toHaveCount(0);
  await expect(panel.getByTestId("chat-task-item-cnv_task_fleet_7")).toHaveCount(0);

  const settledItem = panel.getByTestId("chat-task-item-cnv_task_fleet_2");
  await expect(settledItem.getByRole("button")).toHaveCount(3);
  await settledItem.getByRole("button", { name: /^Open task:/ }).focus();
  await page.keyboard.press("Tab");
  await expect(settledItem.getByRole("button", { name: /^Dismiss:/ })).toBeFocused();
  await page.keyboard.press("Tab");
  await expect(
    settledItem.getByRole("button", { name: /^Reveal in chat:/ })
  ).toBeFocused();

  // Hovering a settled row reveals actions without shifting or truncating the title.
  const settledTitle = settledItem.locator(".comma-chat-task-item-title");
  const titleFits = () =>
    settledTitle.evaluate((title) => ({
      shown: title.clientWidth,
      truncated: title.scrollWidth > title.clientWidth,
    }));
  const atRest = await titleFits();
  expect(atRest.truncated).toBe(false);
  await settledItem.hover();
  await expect(settledItem.getByRole("button", { name: /^Dismiss:/ })).toBeVisible();
  expect(await titleFits()).toEqual(atRest);
  await page.mouse.move(0, 0);

  // Revealing a settled row acknowledges and clears it; the sole remaining
  // Needs Review task promotes directly into the single-task focus strip.
  await panel.getByTestId("chat-task-reveal-cnv_task_fleet_4").click();
  await expect(panel.getByTestId("chat-task-item-cnv_task_fleet_4")).toHaveCount(0);
  await panel.getByTestId("chat-task-item-cnv_task_fleet_2").hover();
  await panel.getByTestId("chat-task-dismiss-cnv_task_fleet_2").click();
  await expect(panel.getByTestId("chat-task-item-cnv_task_fleet_2")).toHaveCount(0);

  // Switching to the active pill shows the four running tasks in creation order.
  await panel.getByTestId("chat-task-panel-toggle").click();
  await expect(panel.locator(".comma-chat-task-item")).toHaveCount(4);
  const runningTitles = panel.locator(".comma-chat-task-item-title");
  await expect(runningTitles.first()).toHaveText(taskTitle);
  await expect(runningTitles.nth(1)).toHaveText(taskFleet[0].title);
  await expect(runningTitles.last()).toHaveText(taskFleet[4].title);

  const runningItem = panel.getByTestId("chat-task-item-cnv_task_fleet_5");
  await expect(runningItem.getByRole("button")).toHaveCount(2);
  await expect(panel.getByTestId("chat-task-dismiss-cnv_task_fleet_5")).toHaveCount(0);
  await panel.getByTestId("chat-task-reveal-cnv_task_fleet_5").click();
  await expect(panel.getByTestId("chat-dock-active-popover")).toHaveCount(0);
  await panel.getByTestId("chat-task-panel-toggle").click();
  await expect(panel.getByTestId("chat-task-item-cnv_task_fleet_5")).toBeVisible();
});

// packages/app/e2e/chat-task-panel.spec.ts: "a revealed turn holds while the
// run keeps working".
test("a revealed turn holds while the run keeps working", async ({ page }) => {
  // Reveal is the reader leaving the tail on purpose. A run that is still
  // working must not read that as "following" and pull them back down to its
  // thinking indicator a second later (COMMA-269); its next message belongs in
  // the unseen pill, and the reader decides when to go back.
  await app.open(page);
  await openFloatingRouter(page);

  const content = page.getByRole("region", { name: "Content" });
  const composer = content.locator(".comma-chat-composer");
  await composer.getByRole("textbox", { name: "AI prompt" }).fill("请完成冒烟任务");
  await composer.getByRole("button", { name: "Send" }).click();

  await content.getByTestId("chat-task-panel-toggle").click();
  const item = content.getByTestId(`chat-task-item-${smokeTaskId}`);
  await expect(item).toContainText("In progress");

  const announcing = content.locator('[data-message-id="msg-assistant-smoke"]');
  const viewport = content.locator(
    '.comma-home-chat [data-slot="scroll-area-viewport"]'
  );
  const readTop = () => viewport.evaluate((element) => Math.round(element.scrollTop));

  await content.getByTestId(`chat-task-reveal-${smokeTaskId}`).click();
  await expect(announcing).toBeInViewport();
  const revealedTop = await readTop();

  // The run lands its next message while the reader is reading history. It
  // must announce itself rather than take the scrollport.
  await app.stub().call("commitThinkingReply");
  await expect(
    content.locator('[data-message-id="msg-assistant-thinking-1"]')
  ).toHaveCount(1);
  // Past the interaction settle, which is where a "following" thread
  // reconciles itself back onto the newest turn.
  await testClock().advance(1_400);

  await expect(announcing).toBeInViewport();
  expect(Math.abs((await readTop()) - revealedTop)).toBeLessThanOrEqual(2);
  const pill = content.locator(".comma-chat-new-pill");
  await expect(pill).toBeVisible();

  // Pressing it is how the reader asks for the tail back.
  await pill.click();
  await eventually(
    () =>
      viewport.evaluate(
        (element) => element.scrollHeight - element.clientHeight - element.scrollTop
      ),
    (value) => expect(value).toBeLessThanOrEqual(1)
  );
  await expect(pill).toHaveCount(0);
});

test("focus returning to a chip the run has scrolled past leaves the reader at the tail", async ({
  page,
}) => {
  // Focus comes back to a transcript element without the reader moving it:
  // the app window regains focus and Chromium fires focusin on the active
  // element again, an overlay or a media preview returns focus to its
  // trigger. The run has long scrolled that element away. That is not the
  // reader going back to it: the thread stays at the tail, and the next
  // message lands in view instead of in the unseen pill. Focus the reader
  // moved by keyboard still takes the thread with it.
  await app.open(page);
  // Give the expanded floating Router window (which has its own header and
  // sits above the bottom-right launcher) enough height and width that the
  // committed reply fits in one viewport alongside the open task sidebar.
  await page.setViewportSize({ width: 1440, height: 1000 });
  await openFloatingRouter(page);
  await page.getByTestId("floating-router-expand").click();
  await waitForFloatingRouterTransition(page);

  const content = page.getByRole("region", { name: "Content" });
  // The pressed chip opens the Task beside the chat, with a composer of its own.
  const composer = content.locator(".comma-home-chat .comma-chat-composer");
  const prompt = composer.getByRole("textbox", { name: "AI prompt" });
  await prompt.fill("请完成冒烟任务");
  await composer.getByRole("button", { name: "Send" }).click();
  await expect(content.getByTestId("chat-task-panel-toggle")).toContainText(
    "1 running"
  );

  const viewport = content.locator(
    '.comma-home-chat [data-slot="scroll-area-viewport"]'
  );
  const chip = content
    .locator('[data-message-id="msg-assistant-smoke"]')
    .getByTestId(`chat-inline-task-${smokeTaskId}`);
  const pill = content.locator(".comma-chat-new-pill");
  const distanceFromBottom = () =>
    viewport.evaluate(
      (element) => element.scrollHeight - element.clientHeight - element.scrollTop
    );
  const chipIsActive = () =>
    chip.evaluate((element) => element === element.ownerDocument.activeElement);
  const chipAboveViewport = async () => {
    const [box, view] = await Promise.all([chip.boundingBox(), viewport.boundingBox()]);
    return box !== null && view !== null && box.y + box.height < view.y;
  };

  // The reader pressed the chip: it opens the Task beside the chat and keeps
  // the focus. The thread holds the turn's top while the run's thinking
  // grows under it; once more than a viewport of it lies below the chip,
  // the reader reads on to the tail with the wheel, and the thread follows
  // the tail from there, with the chip scrolled away above.
  await chip.focus();
  await chip.press("Enter");
  await testClock().advance(100);
  expect(await chipIsActive(), "the pressed chip keeps the focus").toBe(true);
  const chipBottom = async () => {
    const [box, view] = await Promise.all([chip.boundingBox(), viewport.boundingBox()]);
    return box!.y + box!.height - view!.y;
  };
  // Larger thinking chunks fill the viewport in fewer stream updates. Use a
  // fixed time so the recorded server steps stay aligned across font metrics.
  await testClock().advance(5_500);
  expect(
    (await distanceFromBottom()) - (await chipBottom()),
    "more than a viewport of thinking lies below the chip"
  ).toBeGreaterThan(0);
  const view = (await viewport.boundingBox())!;
  await page.mouse.move(view.x + view.width / 2, view.y + view.height / 2);
  await page.mouse.wheel(0, 10_000);
  await testClock().advance(500);
  expect(await distanceFromBottom(), "the reader is at the tail").toBeLessThanOrEqual(
    1
  );
  expect(await chipAboveViewport(), "the run scrolled the chip away").toBe(true);
  expect(
    await chipIsActive(),
    "the chip keeps the focus while the run scrolls on"
  ).toBe(true);

  // The window regains focus: Chromium fires focus on the active element again.
  await chip.evaluate((element) => {
    element.blur();
    element.focus({ preventScroll: true });
  });
  await testClock().advance(300);
  const returned = {
    chipAbove: await chipAboveViewport(),
    distanceFromBottom: await distanceFromBottom(),
  };
  expect(returned.chipAbove, `after focus returned: ${JSON.stringify(returned)}`).toBe(
    true
  );
  expect(returned.distanceFromBottom).toBeLessThanOrEqual(1);

  await app.stub().call("commitThinkingReply");
  await expect(
    content.locator('[data-message-id="msg-assistant-thinking-1"]')
  ).toHaveCount(1);
  await testClock().advance(1_400);
  await expect(pill).toHaveCount(0);
  expect(await distanceFromBottom()).toBeLessThanOrEqual(1);

  // The run's next thinking grows past the chip again. Shift+Tab from the
  // composer walks back into the transcript and lands on the chip: the reader
  // moved there, so the thread shows it and parks, and the next message is
  // announced in the pill.
  await testClock().advance(3_000);
  expect(
    await chipAboveViewport(),
    "the run's next thinking scrolled the chip away"
  ).toBe(true);
  await prompt.click();
  for (let presses = 0; presses < 24 && !(await chipIsActive()); presses += 1) {
    await page.keyboard.press("Shift+Tab");
  }
  expect(await chipIsActive(), "Shift+Tab reached the chip").toBe(true);
  await expect(chip).toBeInViewport();
  await app.stub().call("commitThinkingReply");
  await expect(
    content.locator('[data-message-id="msg-assistant-thinking-2"]')
  ).toHaveCount(1);
  await testClock().advance(2_000);
  await expect(chip).toBeInViewport();
  await expect(pill).toBeVisible();
});

const readIconHoverSurface = (control: Locator) =>
  control.evaluate((element) => {
    const icon = element.querySelector("svg")?.getBoundingClientRect();
    const style = getComputedStyle(element);
    const bounds = element.getBoundingClientRect();
    return {
      backgroundColor: style.backgroundColor,
      borderRadius: style.borderRadius,
      color: style.color,
      height: Math.round(bounds.height),
      iconHeight: icon ? Math.round(icon.height) : null,
      iconWidth: icon ? Math.round(icon.width) : null,
      paddingBottom: style.paddingBottom,
      paddingLeft: style.paddingLeft,
      paddingRight: style.paddingRight,
      paddingTop: style.paddingTop,
      width: Math.round(bounds.width),
    };
  });
