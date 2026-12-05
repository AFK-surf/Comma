import "@comma/ui/styles.css";

import { cleanup, render } from "@comma/test-utils/render";
import { useState } from "react";
import { afterEach, expect, it } from "vitest";
import { page, userEvent } from "vitest/browser";
import {
  AiInput,
  createAiInputRichValue,
  type AiInputMenuRegistration,
  type AiInputRichValue,
} from "..";

afterEach(async () => {
  cleanup();
  await page.viewport(1280, 720);
});

const skillMenus: AiInputMenuRegistration[] = [
  {
    id: "skills",
    trigger: "/",
    label: "Skills",
    groups: [
      {
        id: "skills",
        items: [
          {
            id: "code-review",
            label: "Code Review",
            description: "Review pull requests and report defects.",
          },
        ],
      },
    ],
  },
];

function SkillComposer() {
  const [value, setValue] = useState<AiInputRichValue>(() =>
    createAiInputRichValue([])
  );
  const [submitted, setSubmitted] = useState("");
  return (
    <div style={{ padding: 64, width: 560 }}>
      <AiInput
        menuRegistrations={skillMenus}
        onRichSubmit={(next) => setSubmitted(next.plainText)}
        onRichValueChange={setValue}
        richValue={value}
        size="small"
      />
      <output data-testid="draft">{value.plainText}</output>
      <output data-testid="submitted">{submitted}</output>
    </div>
  );
}

it("types, selects text, and inspects token tooltips via Tab or hover", async () => {
  await page.viewport(1200, 600);
  const { container } = render(<SkillComposer />);

  const editor = page.getByRole("textbox");
  await userEvent.click(editor);
  await userEvent.keyboard("/cod{Enter}");

  const token = container.querySelector<HTMLElement>("[data-ai-input-token]")!;
  expect(token).not.toBeNull();

  // Pure hover without clicking keeps typing active at the caret.
  await userEvent.hover(token);
  await expect.element(page.getByRole("tooltip")).toHaveAttribute("data-state", "open");
  await userEvent.keyboard("abc");
  expect(container.querySelector('[data-testid="draft"]')?.textContent).toBe(
    "/code-review abc"
  );

  // Clicking the hovered skill pill keeps focus on the editor and places the caret after it.
  (document.activeElement as HTMLElement | null)?.blur();
  await userEvent.hover(token);
  await userEvent.click(token);
  expect(document.activeElement).toBe(editor.element());
  expect(token).toHaveAttribute("aria-pressed", "true");

  // Shift+ArrowRight extends selection over "a"; Backspace deletes "a", not the skill pill.
  await userEvent.keyboard("{Shift>}{ArrowRight}{/Shift}");
  expect(token).toHaveAttribute("aria-pressed", "false");
  await userEvent.keyboard("{Backspace}");
  expect(container.querySelector('[data-testid="draft"]')?.textContent).toBe(
    "/code-review bc"
  );

  // End moves the caret to the end of the line; Backspace deletes "c", not the skill pill.
  await userEvent.click(token);
  expect(token).toHaveAttribute("aria-pressed", "true");
  await userEvent.keyboard("{End}{Backspace}");
  expect(container.querySelector('[data-testid="draft"]')?.textContent).toBe(
    "/code-review b"
  );

  // Typing after clicking the skill pill inserts right after the skill and clears activeTokenId.
  await userEvent.click(token);
  await userEvent.keyboard("check ");
  expect(token).toHaveAttribute("aria-pressed", "false");
  expect(container.querySelector('[data-testid="draft"]')?.textContent).toBe(
    "/code-review check b"
  );
  await userEvent.keyboard("{Backspace}");
  expect(container.querySelector('[data-testid="draft"]')?.textContent).toBe(
    "/code-review checkb"
  );

  // Clicking the skill pill and pressing ArrowLeft moves the caret before it.
  await userEvent.click(token);
  await userEvent.keyboard("{ArrowLeft}Please ");
  expect(container.querySelector('[data-testid="draft"]')?.textContent).toBe(
    "Please /code-review checkb"
  );

  // Moving pointer away and pressing Tab from the editor focuses the skill pill and shows its tooltip;
  // typing while the pill is Tab-focused returns focus to the editor, inserts text natively, and preserves Undo.
  const modifier = navigator.platform.includes("Mac") ? "Meta" : "Control";
  await userEvent.hover(container.querySelector('[data-testid="draft"]')!);
  await userEvent.click(editor);
  await userEvent.keyboard("{Home}");
  await userEvent.tab();
  expect(document.activeElement).toBe(token);
  await expect.element(page.getByRole("tooltip")).toHaveAttribute("data-state", "open");
  await userEvent.keyboard("!");
  expect(document.activeElement).toBe(editor.element());
  expect(container.querySelector('[data-testid="draft"]')?.textContent).toBe(
    "Please /code-review !checkb"
  );
  await userEvent.keyboard(`{${modifier}>}z{/${modifier}}`);
  expect(container.querySelector('[data-testid="draft"]')?.textContent).toBe(
    "Please /code-review checkb"
  );

  // Navigating with End after Tab-focusing the skill pill returns focus to the editor and moves to the end.
  await userEvent.click(editor);
  await userEvent.keyboard("{Home}");
  await userEvent.tab();
  expect(document.activeElement).toBe(token);
  await userEvent.keyboard("{End}?");
  expect(document.activeElement).toBe(editor.element());
  expect(container.querySelector('[data-testid="draft"]')?.textContent).toBe(
    "Please /code-review checkb?"
  );

  // Select-all after clicking the skill pill deletes the entire draft instead of only the token.
  await userEvent.click(token);
  await userEvent.keyboard(`{${modifier}>}a{/${modifier}}{Backspace}`);
  expect(container.querySelector('[data-testid="draft"]')?.textContent).toBe("");
});
