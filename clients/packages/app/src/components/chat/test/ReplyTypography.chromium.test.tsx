import "@comma/ui/styles.css";
import "@comma/app/styles.css";
import { cleanup, render } from "@comma/test-utils/render";
import { MarkdownStream } from "@comma/ui/components/markdown-stream";
import { afterEach, describe, expect, it } from "vitest";

afterEach(cleanup);

function reply(content: string, blockPresentation: "bubbles" | "document") {
  const { container } = render(
    <div className="comma-chat-thread" style={{ width: 600 }}>
      <MarkdownStream
        blockPresentation={blockPresentation}
        className="text-sm leading-5"
        content={content}
        final
        streamId={`typography-${blockPresentation}`}
      />
    </div>
  );
  return container;
}

/** Where the words `text` are drawn. */
function wordsRect(container: HTMLElement, text: string) {
  const walker = document.createTreeWalker(container, NodeFilter.SHOW_TEXT);
  while (walker.nextNode()) {
    if (walker.currentNode.textContent?.trim() !== text) continue;
    const range = document.createRange();
    range.selectNodeContents(walker.currentNode);
    return range.getBoundingClientRect();
  }
  throw new Error(`"${text}" is not drawn`);
}

const middle = (rect: DOMRect) => rect.left + rect.width / 2;

describe("reply typography", () => {
  for (const blockPresentation of ["bubbles", "document"] as const) {
    it.each([
      ["at the top level", "Before\n\n#### Title\n\nAfter"],
      ["in a list item", "- Before\n\n  #### Title\n\n  After"],
    ])(
      `keeps a heading closer to what it opens than to what it follows ${blockPresentation}, %s`,
      (_place, content) => {
        const container = reply(content, blockPresentation);
        const title = wordsRect(container, "Title");
        const over = title.top - wordsRect(container, "Before").bottom;
        const under = wordsRect(container, "After").top - title.bottom;
        expect(over - under).toBeGreaterThan(10);
      }
    );
  }

  it("keeps each table column to the side its Markdown names", () => {
    const container = reply(
      [
        "| Left | Middle | Right |",
        "| :-- | :-: | --: |",
        "| 1 | 2 | 3 |",
        "| wide words here | wide words there | wide words too |",
      ].join("\n"),
      "bubbles"
    );
    const at = (text: string) => wordsRect(container, text);
    expect(at("1").left).toBeCloseTo(at("Left").left, 0);
    expect(middle(at("2"))).toBeCloseTo(middle(at("Middle")), 0);
    expect(at("3").right).toBeCloseTo(at("Right").right, 0);
  });
});
