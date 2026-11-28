import "@comma/ui/styles.css";
import "@comma/app/styles.css";
import "@comma/test-utils/browser-commands";

import { renderCodeHighlightTokens } from "@comma/ui/components/markdown-stream/shikiHighlightTokens";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { cleanup, render } from "@comma/test-utils/render";
import { afterEach, expect, it } from "vitest";
import { commands, page, userEvent } from "vitest/browser";
import { Code, CodingRecordSections, forgetCodingRecords } from "../CodingSession";

const PageWorker = window.Worker;
afterEach(() => {
  cleanup();
  window.Worker = PageWorker;
  forgetCodingRecords();
});

it("scrolls a step's code sideways under a plain wheel", async () => {
  // Highlighting runs in the page, not in a worker this test's page would load.
  Reflect.deleteProperty(window, "Worker");
  const text = JSON.stringify(
    { done: "A line longer than the panel is wide. ".repeat(4) },
    null,
    2
  );
  // Shiki, its JSON grammar and the light theme load as modules, in real time, which the page's test clock does not
  // wait for: loaded first, the block's own highlight waits on nothing the clock cannot see.
  await renderCodeHighlightTokens(text, "json", "vitesse-light");
  render(
    <div style={{ width: 320 }}>
      <div className="comma-task-coding-detail" data-testid="detail">
        <Code lang="json" text={text} />
      </div>
    </div>
  );
  // Highlighting sets the line's width; the area measures it under the pointer.
  await expect
    .element(page.elementLocator(document.querySelector("pre")!))
    .toHaveAttribute("data-theme");
  await userEvent.hover(page.getByTestId("detail"));
  // The pointer has the area measure its overflow on its next frame, and only then take a plain wheel sideways.
  await expect
    .element(page.elementLocator(document.querySelector(".comma-scroll-area")!))
    .toHaveAttribute("data-has-overflow-x", "true");
  const viewport = document.querySelector(".comma-scroll-area__viewport")!;
  // The wheel reaches the page after the command returns; the area moves in its handler.
  const wheeled = new Promise((resolve) =>
    viewport.addEventListener("wheel", resolve, { once: true })
  );
  await commands.mouseWheel(0, 120);
  await wheeled;
  expect(viewport.scrollLeft).toBe(120);
});

it("aligns an expanded step detail with the step text, clear of the timeline hairline, and masks horizontal code overflow", async () => {
  Reflect.deleteProperty(window, "Worker");
  const script = `text(ALL_TOOLS.filter(x=>/chat_history|read_file/.test(x.name)).map(x=>x.name))\ntext(await tools.exec_command({cmd: "pnpm --dir clients test"}))`;
  const output = `Script completed\n[{"name":"mcp__comma_station__chat_history","description":"Read earlier messages"}]`;
  await renderCodeHighlightTokens(script, "javascript", "vitesse-light");
  await renderCodeHighlightTokens(output, "text", "vitesse-light");
  await page.viewport(420, 720);

  const core = createScriptedCore({
    calls: (name) => {
      if (name === "coding.history") {
        return {
          available: true,
          start: 0,
          total: 2,
          usage: null,
          items: [
            {
              kind: "received",
              id: "r1",
              text: "Check history panel layout",
              at: "2026-11-28T07:50:00.000Z",
            },
            {
              kind: "group",
              id: "g1",
              failures: 0,
              pending: 0,
              steps: [
                {
                  kind: "tool",
                  id: "s1",
                  tool: "exec",
                  hint: "text(ALL_TOOLS.filter(x=>/chat_history/.test(x.name)))",
                  body: { kind: "args", text: script },
                  result: output,
                  pending: false,
                  failed: false,
                  durationMs: 1300,
                },
                {
                  kind: "tool",
                  id: "s2",
                  tool: "Bash",
                  hint: "pnpm test",
                  body: { kind: "command", command: "pnpm test" },
                  result: null,
                  pending: false,
                  failed: false,
                  durationMs: 400,
                },
              ],
            },
          ],
        };
      }
      return null;
    },
  });

  render(
    core.wrap(
      <div style={{ width: 320, paddingInline: 12 }}>
        <CodingRecordSections
          coding={{ workspaceId: "w1", taskId: "cnv_layout" }}
          place={{
            kind: "sandbox",
            repo: {
              owner: "AFK-surf",
              name: "Cue",
              baseRef: "main",
              branch: "comma/fix",
            },
            state: "ready",
          }}
        />
      </div>
    )
  );

  const firstStep = page.getByTestId("task-panel-history-step").nth(0);
  await expect.element(firstStep).toBeVisible();
  await userEvent.click(firstStep.getByRole("button"));
  await expect.element(firstStep.getByText("Output", { exact: true })).toBeVisible();

  const detail = document.querySelector(".comma-task-coding-detail")!;
  const icon = document.querySelector(
    ".comma-task-coding-step .comma-task-activity-icon"
  )!;
  const stepText = document.querySelector(".comma-task-coding-step-text")!;
  const detailRect = detail.getBoundingClientRect();
  const iconRect = icon.getBoundingClientRect();
  const textRect = stepText.getBoundingClientRect();

  // Detail card sits to the right of the icon/hairline column, aligned with the step text.
  expect(detailRect.left).toBeGreaterThan(iconRect.right);
  expect(Math.abs(detailRect.left - textRect.left)).toBeLessThanOrEqual(1);

  // Non-JSON exec script highlights as JS instead of JSON (no bogus JSON parse errors).
  const codeBody = detail.querySelector(".markdown-stream-code-body")!;
  expect(codeBody.getAttribute("data-language")).toBe("js");

  // Overflowing code enables horizontal edge masking on its ScrollArea.
  const scrollArea = detail.querySelector(".comma-scroll-area")!;
  await expect
    .element(page.elementLocator(scrollArea))
    .toHaveAttribute("data-edge-mask", "true");
});
