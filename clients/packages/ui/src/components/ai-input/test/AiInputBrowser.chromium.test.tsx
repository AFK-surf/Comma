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

function firstTextRect(el: Element): DOMRect {
  const walker = document.createTreeWalker(el, NodeFilter.SHOW_TEXT);
  let node: Node | null;
  while ((node = walker.nextNode())) {
    if ((node.textContent ?? "").trim().length > 0) {
      const range = document.createRange();
      range.selectNodeContents(node);
      return range.getBoundingClientRect();
    }
  }
  return el.getBoundingClientRect();
}

const verticalCenter = (r: DOMRect) => (r.top + r.bottom) / 2;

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

  it("aligns slash command pills with surrounding prose in default and small composers without clipping or expanding compact layout", async () => {
    await page.viewport(800, 480);
    const gridSvg =
      '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16" fill="none"><rect x="2" y="2" width="12" height="12" rx="2" stroke="currentColor" stroke-width="1.5"/></svg>';

    for (const [size, label, prose] of [
      ["default", "新建小组件", "珠海天气"],
      ["small", "New widget", "Zhuhai weather"],
    ] as const) {
      const richValue = createAiInputRichValue([
        {
          type: "token",
          instanceId: `cmd-${size}`,
          menuId: "skills",
          itemId: "new-widget",
          trigger: "/",
          label,
          iconMarkup: gridSvg,
          variant: "command",
          plainText: "/new-widget",
        },
        { type: "text", text: ` ${prose} ` },
        {
          type: "token",
          instanceId: `mention-${size}`,
          menuId: "mentions",
          itemId: "model:alpha",
          trigger: "@",
          label: "Alpha",
          iconMarkup: gridSvg,
          variant: "default",
          plainText: "@alpha",
        },
      ]);
      const { container, unmount } = render(
        <div className="flex h-[240px] w-[640px] items-end p-xl">
          <AiInput
            menuRegistrations={menus}
            onAttachPress={() => {}}
            onRichValueChange={() => {}}
            onVoicePress={() => {}}
            richValue={richValue}
            size={size}
          />
        </div>
      );
      await document.fonts.ready;

      const editor = container.querySelector('[role="textbox"]') as HTMLElement;
      const cmdToken = container.querySelector(
        '[data-ai-input-token][data-variant="command"]'
      ) as HTMLElement;
      const mentionToken = container.querySelector(
        '[data-ai-input-token]:not([data-variant="command"])'
      ) as HTMLElement;
      const cmdIcon = cmdToken.querySelector(
        ".comma-ai-input-token-icon"
      ) as HTMLElement;
      const cmdLabel = cmdToken.querySelector(".truncate") as HTMLElement;

      const walker = document.createTreeWalker(editor, NodeFilter.SHOW_TEXT);
      let proseRect: DOMRect | null = null;
      let node: Node | null;
      while ((node = walker.nextNode())) {
        if ((node.textContent ?? "").includes(prose)) {
          const range = document.createRange();
          range.selectNodeContents(node);
          proseRect = range.getBoundingClientRect();
          break;
        }
      }
      expect(proseRect).not.toBeNull();

      const editorRect = editor.getBoundingClientRect();
      const cmdRect = cmdToken.getBoundingClientRect();
      const mentionRect = mentionToken.getBoundingClientRect();
      const iconRect = cmdIcon.getBoundingClientRect();
      const labelRect = firstTextRect(cmdLabel);

      // Command pill aligns vertically with both surrounding prose and default mention pills.
      expect(
        Math.abs(verticalCenter(cmdRect) - verticalCenter(proseRect!))
      ).toBeLessThanOrEqual(1);
      expect(
        Math.abs(verticalCenter(labelRect) - verticalCenter(proseRect!))
      ).toBeLessThanOrEqual(1);
      expect(
        Math.abs(verticalCenter(cmdRect) - verticalCenter(mentionRect))
      ).toBeLessThanOrEqual(1);
      expect(
        Math.abs(verticalCenter(iconRect) - verticalCenter(cmdRect))
      ).toBeLessThanOrEqual(1);

      // Pill fits inside the overflow-y-auto editor without top clipping or scroll overflow.
      expect(cmdRect.top).toBeGreaterThanOrEqual(editorRect.top - 0.5);
      expect(cmdRect.bottom).toBeLessThanOrEqual(editorRect.bottom + 0.5);
      expect(editor.scrollHeight).toBe(editor.clientHeight);

      // Bordered command pill keeps visible horizontal breathing room before following prose.
      expect(proseRect!.left - cmdRect.right).toBeGreaterThanOrEqual(5);

      // Compact single-line small composer stays at 36px instead of promoting to two rows.
      if (size === "small") {
        expect(Math.abs(editorRect.height - 36)).toBeLessThanOrEqual(0.5);
      }

      unmount();
    }

    // Mid-sentence and consecutive command pills keep balanced horizontal spacing without double gaps.
    const multiValue = createAiInputRichValue([
      { type: "text", text: "帮我 " },
      {
        type: "token",
        instanceId: "cmd-a",
        menuId: "skills",
        itemId: "computer-use",
        trigger: "/",
        label: "操控电脑",
        iconMarkup: gridSvg,
        variant: "command",
        plainText: "/computer-use",
      },
      { type: "text", text: " " },
      {
        type: "token",
        instanceId: "cmd-b",
        menuId: "skills",
        itemId: "new-widget",
        trigger: "/",
        label: "新建小组件",
        iconMarkup: gridSvg,
        variant: "command",
        plainText: "/new-widget",
      },
      { type: "text", text: " 珠海天气" },
    ]);
    const { container: multiContainer, unmount: unmountMulti } = render(
      <div className="flex h-[240px] w-[640px] items-end p-xl">
        <AiInput
          menuRegistrations={menus}
          onAttachPress={() => {}}
          onRichValueChange={() => {}}
          onVoicePress={() => {}}
          richValue={multiValue}
        />
      </div>
    );
    await document.fonts.ready;
    const multiEditor = multiContainer.querySelector('[role="textbox"]') as HTMLElement;
    const cmdTokens = Array.from(
      multiContainer.querySelectorAll('[data-ai-input-token][data-variant="command"]')
    ) as HTMLElement[];
    expect(cmdTokens).toHaveLength(2);
    const leadWalker = document.createTreeWalker(multiEditor, NodeFilter.SHOW_TEXT);
    let leadRect: DOMRect | null = null;
    let tailRect: DOMRect | null = null;
    let textNode: Node | null;
    while ((textNode = leadWalker.nextNode())) {
      const content = textNode.textContent ?? "";
      if (content.includes("帮我")) {
        const range = document.createRange();
        range.selectNodeContents(textNode);
        leadRect = range.getBoundingClientRect();
      } else if (content.includes("珠海天气")) {
        const range = document.createRange();
        range.selectNodeContents(textNode);
        tailRect = range.getBoundingClientRect();
      }
    }
    expect(leadRect).not.toBeNull();
    expect(tailRect).not.toBeNull();
    const firstCmdRect = cmdTokens[0]!.getBoundingClientRect();
    const secondCmdRect = cmdTokens[1]!.getBoundingClientRect();
    expect(firstCmdRect.left - leadRect!.right).toBeGreaterThanOrEqual(5);
    expect(secondCmdRect.left - firstCmdRect.right).toBeGreaterThanOrEqual(5);
    expect(secondCmdRect.left - firstCmdRect.right).toBeLessThanOrEqual(8);
    expect(tailRect!.left - secondCmdRect.right).toBeGreaterThanOrEqual(5);
    unmountMulti();
  });
});
