import { commands } from "vitest/browser";
import * as fixtures from "../p0/chat-stub-records";
import { expect, test, type Page } from "./support/page";
import { pageWindow, testClock } from "./support/virtual-time";
import { useWebApp } from "./support/web-app";

type Step =
  | { op: "act"; kind: string; target: string; value: string }
  | { op: "deliver"; event: string }
  | { op: "step_frames"; count: number }
  | { op: "settle"; maxFrames: number }
  | { op: "check"; id: string; nodes: string[] };

const files = import.meta.glob("../../scenarios/*/*.json", {
  eager: true,
  import: "default",
});
const specs = Object.values(files) as {
  id: string;
  env: { viewport: [number, number]; dpr: number; theme: string };
  fixture: {
    mode: keyof typeof routes;
    assistantDraft?: string;
    assistantReply?: string;
  };
  reducedMotionCheck: boolean;
  steps: Step[];
}[];

const { chatSmokeWorkspace: workspace, chatSmokeTaskConversation: task } = fixtures;
const taskPath = `/tasks/${workspace.id}/${task.group_id}/${task.id}`;
const send = `POST /v1/comma/groups/${workspace.group_id}/conversations/${fixtures.chatSmokeWorkspaceChat.id}/messages`;
const routes = {
  home_empty: ["/", "home.headline"],
  home_stream: ["/", "composer.input"],
  home_inline_task: ["/tasks?view=board", "task.chip"],
  home_settled_task: ["/inbox", "task.row"],
  task_agent_browser: [taskPath, "browser.open"],
} as const;
const surfaces: Record<string, string> = {
  "/": "home",
  "/inbox": "inbox",
  "/tasks": "tasks",
  [taskPath]: "tasks",
};

function nodes(page: Page, reply: string) {
  const content = page.getByRole("region", { name: "Content" });
  const browser = page.getByRole("region", { name: "Cloud browser" });
  return {
    "home.headline": page.locator('[data-testid="chat-empty"] h2'),
    "sidebar.panel": page.getByTestId("chat-sidebar"),
    "shell.sidebar_toggle": page.getByTestId("chat-sidebar-toggle"),
    "composer.input": content.getByRole("textbox", { name: "AI prompt", exact: true }),
    "composer.send": content.getByRole("button", { name: "Send", exact: true }),
    "chat.draft": content.getByTestId("chat-assistant-draft"),
    "chat.reply": content.getByText(reply, { exact: true }),
    "chat.replyBubble": content.locator(".markdown-stream-bubble").filter({
      has: content.getByText(reply, { exact: true }),
    }),
    "task.chip": page.getByTestId("task-card-together"),
    "hover.card": page.locator('[data-slot="hover-card"]:has(ul)'),
    "task.row": page.getByText(task.title, { exact: true }),
    "task.archive_menu": page.getByRole("menuitem", { name: "Archive task" }),
    "browser.open": page
      .getByTestId("task-panel-popover")
      .getByTestId("task-panel-browser-button"),
    "browser.panel": browser,
    "browser.canvas": browser.locator("canvas"),
    "browser.take_control": browser.getByRole("button", { name: "Take control" }),
    "browser.return": browser.getByRole("button", { name: "Return to agent" }),
  };
}

type Nodes = Record<string, ReturnType<Page["locator"]>>;

async function rect(node: Nodes[string]) {
  const box = await node.boundingBox();
  if (!box) return { x: 0, y: 0, w: 0, h: 0, visible: false };
  const { x, y, width: w, height: h } = box;
  const visible = await node.evaluate((el) =>
    el.checkVisibility({ opacityProperty: true, visibilityProperty: true })
  );
  return { x, y, w, h, visible: visible && w > 0 && h > 0 };
}

// Keep the action and L0 locators intact. Compare the same painted bubble in
// both phases, and the editable content box that Invar exposes as TextField.
async function measuredRect(ui: Nodes, name: string) {
  const node = ui[name]!;
  if (name === "chat.draft") return rect(node.locator(".markdown-stream-bubble"));
  if (name === "chat.reply") return rect(ui["chat.replyBubble"]!);
  const box = await rect(node);
  if (name !== "composer.input" || !box.visible) return box;
  const { left, top, right, bottom } = await node.evaluate((el) => {
    const css = getComputedStyle(el);
    return {
      left: parseFloat(css.paddingLeft),
      top: parseFloat(css.paddingTop),
      right: parseFloat(css.paddingRight),
      bottom: parseFloat(css.paddingBottom),
    };
  });
  return {
    ...box,
    x: box.x + left,
    y: box.y + top,
    w: box.w - left - right,
    h: box.h - top - bottom,
  };
}

const alpha = (color: string) =>
  Number(/(?:rgba\([^)]*,|\/)\s*([\d.]+)\)/.exec(color)?.[1] ?? 1);

function focusRing() {
  const w = pageWindow();
  const focused = w.document.querySelector(":focus-visible");
  if (!focused) return { focusRingVisible: false, ringWidth: 0, ringAlpha: 0 };
  const css = w.getComputedStyle(focused);
  const pattern = /(\w+\([^)]*\))(?:\s+-?[\d.]+px){3}\s+([\d.]+)px/g;
  const rings = Array.from(css.boxShadow.matchAll(pattern), ([, color, width]) => ({
    width: Number(width),
    alpha: alpha(color!),
  }));
  if (!["none", "hidden"].includes(css.outlineStyle))
    rings.push({ width: parseFloat(css.outlineWidth), alpha: alpha(css.outlineColor) });
  const ring = rings
    .filter((r) => r.alpha > 0)
    .toSorted((a, b) => b.width - a.width)[0];
  const ringWidth = ring?.width ?? 0;
  const ringAlpha = (ring?.alpha ?? 0) * Number(css.opacity);
  return { focusRingVisible: ringWidth >= 1 && ringAlpha > 0.05, ringWidth, ringAlpha };
}

type Action = Extract<Step, { op: "act" }>;
async function act(page: Page, ui: Nodes, { kind, target, value }: Action) {
  if (kind === "key") return page.keyboard.press(value);
  const archive = target === "task.archive_trigger";
  const { x, y, w, h, visible } = await rect(ui[archive ? "task.row" : target]!);
  if (!visible) throw new Error(`Action target is hidden: ${target}`);
  if (kind === "hover") return page.mouse.move(x + w / 2, y + h / 2);
  await page.mouse.click(x + w / 2, y + h / 2, { button: archive ? "right" : "left" });
  if (kind === "type") await page.keyboard.insertText(value);
}

async function reducedMotionFrames(page: Page, ui: Nodes, restX: number) {
  await page.emulateMedia({ reducedMotion: "reduce" });
  const clock = testClock();
  const { x, y, w, h } = await rect(ui["shell.sidebar_toggle"]!);
  await page.mouse.move(x + w / 2, y + h / 2);
  const surface = ui["sidebar.panel"]!.locator(".comma-chat-sidebar-surface");
  const edge = pageWindow().innerWidth;
  let frames = 0;
  for (const open of [true, false]) {
    await page.mouse.down({});
    const before = clock.elapsed();
    await page.mouse.up({});
    const headline = await rect(ui["home.headline"]!);
    const panel = await surface.boundingBox();
    const shifted = Math.abs(headline.x - restX) > 1;
    if (!panel || !headline.visible || shifted !== open) return null;
    if (open ? panel.x + panel.width > edge : panel.x < edge) return null;
    frames = Math.max(frames, (clock.elapsed() - before) / 16);
  }
  return frames;
}

const runs: unknown[] = [];
test.afterAll(() =>
  commands.writeScenarioReport(JSON.stringify({ engine: "js", scenarios: runs }))
);
const app = useWebApp(
  (name) => {
    const { fixture } = specs.find(({ id }) => id === name)!;
    const { mode } = fixture;
    const together = ["u-ann", "u-bo", "u-cy", "u-da"];
    return {
      ...fixture,
      holdStreamingReplyStart: mode === "home_stream",
      streamAssistantReply: mode === "home_stream",
      taskStatus: mode === "home_settled_task" ? task.status : "active",
      includeTaskInInbox: mode === "home_inline_task" || mode === "home_settled_task",
      taskConversationExtras: { together, together_count: together.length },
    };
  },
  { routes: "agent-browser" }
);

for (const { id, env, fixture, steps, reducedMotionCheck } of specs) {
  test.describe(id, () => {
    const [width, height] = env.viewport;
    test.use({ viewport: { width, height }, deviceScaleFactor: env.dpr });
    test(id, async ({ page }) => {
      const stub = app.stub();
      const { mode, assistantReply = "" } = fixture;
      if (mode === "task_agent_browser") {
        const participant_id = await stub.call("browserParticipant");
        await stub.call("setTaskParticipants", [], {
          participant_id,
          actor_id: "agent-browser-e2e",
          name: "Browser worker",
        });
        const frame = document.createElement("canvas").toDataURL("image/jpeg");
        await stub.call("setBrowserFrame", frame.split(",")[1]);
        await stub.call("setBrowserActive", true);
      }
      await page.emulateMedia({ colorScheme: env.theme });
      const [path, ready] = routes[mode];
      await app.open(page, `/#${path}`);
      const ui: Nodes = nodes(page, assistantReply);
      const clock = testClock();
      if (mode === "task_agent_browser") {
        await clock.advanceFrames(20);
        const toggle = page.getByTestId("task-panel-toggle");
        if (await toggle.isVisible()) {
          await toggle.click();
          await clock.advanceFrames(2);
        }
        await expect(ui[ready]!).toBeVisible();
      } else {
        await expect(ui[ready]!).toBeVisible();
        await clock.advanceFrames(20);
      }
      if (mode === "home_inline_task") {
        // React Aria first needs to see the pointer move inside the page.
        const chip = await rect(ui["task.chip"]!);
        await page.mouse.move(chip.x + chip.w / 2, chip.y + chip.h * 2);
        await clock.advanceFrames(1);
      }
      const start = clock.elapsed();
      const rest = await rect(ui["home.headline"]!);
      const checkpoints = [];
      for (const step of steps) {
        if (step.op === "act") {
          const before = clock.elapsed();
          await act(page, ui, step);
          const left = 80 - (clock.elapsed() - before);
          if (left < 0) throw new Error(`Action exceeded five frames: ${step.target}`);
          await clock.advance(left);
        } else if (step.op === "deliver") {
          const call = {
            stream_start: "startStreamingReply",
            stream_complete: "completeStreamingReply",
          }[step.event];
          if (!call) throw new Error(`Unknown event: ${step.event}`);
          await stub.call(call);
        } else if (step.op === "step_frames" || step.op === "settle") {
          await clock.advanceFrames(step.op === "settle" ? step.maxFrames : step.count);
        } else {
          const { document, location } = pageWindow();
          const hash = location.hash.slice(1).split("?")[0] || "/";
          const route = surfaces[hash] ?? hash;
          const l1: Record<string, unknown> = {};
          for (const name of step.nodes)
            l1[name] =
              name === "focused.active" ? focusRing() : await measuredRect(ui, name);
          const toggle = ui["shell.sidebar_toggle"]!;
          const expanded = await toggle.getAttribute("aria-expanded");
          type BrowserState = { inputs: { type: string }[] };
          const { inputs } = (await stub.call("browserState")) as BrowserState;
          const requests = (await stub.call("requests")) as string[];
          const headline = await rect(ui["home.headline"]!);
          const active = document.activeElement;
          const t_ms = clock.elapsed() - start;
          const l0 = {
            route,
            sidebarOpen: expanded === "true",
            headlineRestored: rest.visible && Math.abs(headline.x - rest.x) <= 1,
            sendRequests: requests.filter((r) => r === send).length,
            replyCount: assistantReply ? await ui["chat.reply"]!.count() : 0,
            draftVisible: await ui["chat.draft"]!.isVisible(),
            focusActive: active !== null && active !== document.body,
            hoverCardVisible: await ui["hover.card"]!.isVisible(),
            menuOpen: await ui["task.archive_menu"]!.isVisible(),
            sidebarConversationOpen: !!document.querySelector(
              '[data-testid^="chat-sidebar-conversation-"]'
            ),
            browserInputs: inputs.filter(({ type }) => type === "mousePressed").length,
            browserControlling: await ui["browser.return"]!.isVisible(),
          };
          const l2: Record<string, number | null> = { framesRecorded: t_ms / 16 };
          if (reducedMotionCheck && step.id === "settled")
            l2.reducedMotionFrames = await reducedMotionFrames(page, ui, rest.x);
          checkpoints.push({ id: step.id, t_ms, l0, l1, l2 });
        }
      }
      runs.push({ id, engine: "js", checkpoints });
    });
  });
}
