import "@comma/ui/styles.css";
import { cleanup, render } from "@comma/test-utils/render";
import {
  AiInput,
  createAiInputRichValue,
  type AiInputRichValue,
} from "@comma/ui/components/ai-input";
import { useState } from "react";
import { afterEach, describe, expect, it } from "vitest";
import { page, userEvent } from "vitest/browser";
import { modelMentionMenu } from "../modelMentionMenu";

afterEach(cleanup);

const group = modelMentionMenu(
  [
    {
      id: "gpt-6-sol",
      name: "GPT-6 Sol",
      vendor: "openai",
      efforts: ["low", "medium", "high", "xhigh"],
    },
    {
      id: "gpt-6-astra",
      name: "GPT-6 Astra",
      vendor: "openai",
      efforts: ["low", "medium", "high"],
    },
    {
      id: "claude-opus",
      name: "Claude Opus",
      vendor: "anthropic",
      efforts: ["low", "medium", "high"],
    },
    { id: "default-only", name: "Default only", vendor: "google", efforts: [] },
  ],
  {
    modelsGroupLabel: "Start a Task with",
    effortLabel: "Reasoning effort",
    defaultEffortLabel: "Default",
    noResultsLabel: "No results",
  }
);

function ModelMentionInput({ atWindowBottom = false }: { atWindowBottom?: boolean }) {
  const [value, setValue] = useState<AiInputRichValue>(() =>
    createAiInputRichValue([])
  );
  return (
    <div
      className={
        atWindowBottom
          ? "fixed bottom-0 left-0 flex items-end"
          : "flex min-h-96 items-end pb-xl"
      }
      style={{ width: 640 }}
    >
      <AiInput
        menuRegistrations={[
          { id: "mentions", trigger: "@", label: "Models", groups: [group] },
        ]}
        richValue={value}
        onRichValueChange={setValue}
      />
    </div>
  );
}

describe("ModelMentionMenu", () => {
  it("selects providers, efforts, default-only models, and search matches", async () => {
    await page.viewport(960, 720);
    render(<ModelMentionInput />);

    const editor = page.getByRole("textbox", { name: "AI prompt" });
    await userEvent.click(editor);
    await userEvent.type(editor, "@");
    await expect.element(page.getByRole("option", { name: "OpenAI" })).toBeVisible();
    await userEvent.keyboard("{Enter}");
    await expect.element(page.getByRole("option", { name: "GPT-6 Sol" })).toBeVisible();
    await userEvent.keyboard("{ArrowDown}{ArrowRight}");
    await expect
      .element(page.getByRole("combobox", { name: "GPT-6 Astra · Reasoning effort" }))
      .toHaveFocus();
    await userEvent.keyboard("{ArrowDown}{ArrowDown}{Enter}");
    await expect.element(editor).toHaveTextContent("GPT-6 Astra · medium");

    await userEvent.type(editor, " @");
    await userEvent.click(page.getByRole("option", { name: "Anthropic" }));
    await userEvent.hover(page.getByRole("option", { name: "Claude Opus" }));
    await userEvent.click(page.getByRole("option", { name: "high" }));
    await expect.element(editor).toHaveTextContent("Claude Opus · high");

    await userEvent.type(editor, " @");
    await userEvent.click(page.getByRole("option", { name: "Google" }));
    // A model with no efforts to choose is picked by its row.
    await userEvent.click(page.getByRole("option", { name: "Default only" }));
    await expect.element(editor).toHaveTextContent("Default only");

    // A search lists the models it finds: Enter takes the default effort.
    await userEvent.type(editor, " @opus");
    await expect
      .element(page.getByRole("option", { name: "Anthropic" }))
      .not.toBeInTheDocument();
    await userEvent.keyboard("{Enter}");
    await expect.element(editor).toHaveTextContent(/Claude Opus$/);
  });

  it("renders flush at the window bottom", async () => {
    await page.viewport(960, 720);
    render(<ModelMentionInput atWindowBottom />);
    await expect
      .element(page.getByRole("textbox", { name: "AI prompt" }))
      .toBeVisible();
  });
});
