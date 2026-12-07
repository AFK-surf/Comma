import "@comma/ui/styles.css";
import { cleanup, render } from "@comma/test-utils/render";
import { afterEach, expect, it } from "vitest";
import { page, userEvent } from "vitest/browser";
import { TaskArchiveMenu } from "../TaskArchiveMenu";

afterEach(cleanup);

async function untilPage(what: () => boolean) {
  while (!what())
    await new Promise<void>((resolve) => {
      const seen = new MutationObserver(() => {
        seen.disconnect();
        resolve();
      });
      seen.observe(document.body, {
        attributes: true,
        childList: true,
        subtree: true,
      });
    });
}

async function untilFocused(element: HTMLElement) {
  while (document.activeElement !== element)
    await new Promise<void>((resolve) =>
      document.addEventListener("focusin", () => resolve(), { once: true })
    );
}

// The button's ring and reveal ease in: settle its transitions, then read where they land.
function settled(element: HTMLElement) {
  for (const animation of element.getAnimations()) animation.finish();
  const style = getComputedStyle(element);
  return { boxShadow: style.boxShadow, opacity: style.opacity };
}

function TaskRow() {
  return (
    <div style={{ width: 320 }}>
      <TaskArchiveMenu
        openExternalAction={{ label: "Open in browser", run: () => undefined }}
        overlay="task-list-item"
      >
        <a href="#task">A Task</a>
      </TaskArchiveMenu>
    </div>
  );
}

it("a pointer-picked action leaves the Task's More button without a ring, hidden again", async () => {
  await page.viewport(640, 480);
  render(<TaskRow />);
  const trigger = document.querySelector<HTMLElement>("button[aria-haspopup]")!;

  await userEvent.click(trigger);
  await userEvent.click(page.getByRole("menuitem", { name: "Open in browser" }));
  await untilPage(() => document.querySelector('[role="menu"]') === null);
  await untilFocused(trigger);
  // Move the pointer off the row so only focus could keep the button shown.
  await userEvent.unhover(trigger);

  expect(trigger.hasAttribute("data-focus-visible")).toBe(false);
  expect(settled(trigger)).toEqual({ boxShadow: "none", opacity: "0" });
});

it("a keyboard-focused More button shows with its ring", async () => {
  await page.viewport(640, 480);
  render(<TaskRow />);
  const trigger = document.querySelector<HTMLElement>("button[aria-haspopup]")!;

  await userEvent.keyboard("{Tab}{Tab}");
  await untilPage(() => trigger.hasAttribute("data-focus-visible"));

  const shown = settled(trigger);
  expect(shown.boxShadow).toContain("0px 0px 0px 4px");
  expect(shown.opacity).toBe("1");
});
