import "@comma/ui/styles.css";
import { cleanup, render } from "@comma/test-utils/render";
import { useState } from "react";
import { afterEach, describe, expect, it } from "vitest";
import { page, userEvent } from "vitest/browser";
import {
  AiInput,
  CubeIcon,
  createAiInputRichValue,
  type AiInputMenuRegistration,
  type AiInputRichValue,
} from "../../index";

afterEach(cleanup);

const menus: AiInputMenuRegistration[] = [
  {
    id: "skills",
    trigger: "/",
    label: "Skills",
    groups: [
      {
        id: "workspace-skills",
        label: "Skills",
        items: [
          {
            id: "image-gen",
            label: "image-gen",
            description: "Generate or edit images",
            icon: <CubeIcon />,
            descriptionPlacement: "inline",
          },
        ],
      },
    ],
  },
];

function ComposerHarness({ size }: { size?: "default" | "small" }) {
  const [value, setValue] = useState<AiInputRichValue>(() =>
    createAiInputRichValue([])
  );
  return (
    <div className="flex h-[320px] w-[640px] items-end p-xl">
      <AiInput
        menuRegistrations={menus}
        onAttachPress={() => {}}
        onRichValueChange={setValue}
        onVoicePress={() => {}}
        richValue={value}
        {...(size ? { size } : {})}
      />
    </div>
  );
}

describe("AiInput browser layout", () => {
  it("renders composer and opens slash skill menu in real browser layout", async () => {
    await page.viewport(800, 480);
    render(<ComposerHarness />);

    const editor = page.getByRole("textbox", { name: "AI prompt" });
    await expect.element(editor).toBeVisible();
    await userEvent.click(editor);
    await userEvent.type(editor, "/");
    await expect.element(page.getByRole("option", { name: /image-gen/ })).toBeVisible();
  });

  it("renders small size composer with positive dimensions", async () => {
    await page.viewport(800, 480);
    render(<ComposerHarness size="small" />);
    const editor = page.getByRole("textbox", { name: "AI prompt" });
    await expect.element(editor).toBeVisible();
    expect(editor.element().getBoundingClientRect().height).toBeGreaterThan(0);
  });
});
