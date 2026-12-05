import "@comma/ui/styles.css";
import "@comma/app/styles.css";

import type { CommaSkill } from "@comma/core/api-schemas";
import { initializeCommaI18n } from "@comma/i18n";
import { cleanup, render } from "@comma/test-utils/render";
import { useState } from "react";
import { afterEach, beforeAll, expect, it } from "vitest";
import { page, userEvent } from "vitest/browser";
import { Composer } from "../Composer";
import { fixedDraftSource } from "../conversationDraft";

beforeAll(() => {
  initializeCommaI18n(["en"]);
});

afterEach(async () => {
  cleanup();
  await page.viewport(1280, 720);
});

const skills: CommaSkill[] = [
  {
    skill_id: "code-review",
    name: "Code Review",
    description: "Review pull requests and report defects.",
    location: "/.runtime/skills/code-review/SKILL.md",
    activation: "manual",
  },
];

function CompactClientComposer() {
  const [draft, setDraft] = useState("");
  const [sent, setSent] = useState<{
    draft: string;
    skills: { location: string }[];
  } | null>(null);
  return (
    <div style={{ padding: 64, width: 640 }}>
      <Composer
        draftSource={fixedDraftSource(draft)}
        onDraftChange={setDraft}
        onSend={(value, options) => {
          setSent({ draft: value, skills: options.skills });
          setDraft("");
        }}
        skills={skills}
        submitDisabled={false}
        variant="compact"
      />
      <output data-testid="draft">{draft}</output>
      <output data-testid="sent">
        {sent
          ? `${sent.draft}|${sent.skills.map((item) => item.location).join(",")}`
          : ""}
      </output>
    </div>
  );
}

it("types in the compact client composer under pure hover and hover-click on an inserted skill", async () => {
  await page.viewport(1200, 600);
  const { container } = render(<CompactClientComposer />);

  const editor = page.getByRole("textbox");
  await userEvent.click(editor);
  await userEvent.keyboard("/");
  await userEvent.click(page.getByRole("option", { name: /Code Review/ }));

  const token = container.querySelector<HTMLElement>("[data-ai-input-token]")!;
  expect(token).not.toBeNull();

  // Pure hover right after picking a skill from the menu with the mouse: typing works immediately.
  await userEvent.hover(token);
  await expect.element(page.getByRole("tooltip")).toHaveAttribute("data-state", "open");
  await userEvent.keyboard("abc");
  expect(container.querySelector('[data-testid="draft"]')?.textContent).toBe(
    "/code-review abc"
  );

  // Blur, hover over the skill pill in the 38px compact composer, and click to type.
  (document.activeElement as HTMLElement | null)?.blur();
  await userEvent.hover(token);
  await userEvent.click(token);
  expect(document.activeElement).toBe(editor.element());

  await userEvent.keyboard("{Shift>}{ArrowRight}{/Shift}{Backspace}");
  expect(container.querySelector('[data-testid="draft"]')?.textContent).toBe(
    "/code-review bc"
  );

  await userEvent.click(token);
  await userEvent.keyboard("fix ");
  expect(container.querySelector('[data-testid="draft"]')?.textContent).toBe(
    "/code-review fix bc"
  );

  await userEvent.keyboard("{Enter}");
  expect(container.querySelector('[data-testid="sent"]')?.textContent).toBe(
    "/code-review fix bc|/.runtime/skills/code-review/SKILL.md"
  );
});
