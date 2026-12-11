import { act, render } from "@testing-library/react";
import { afterEach, describe, expect, it } from "vitest";
import {
  MarkdownDocumentRenderer,
  removeCustomComponents,
  setCustomComponents,
  type BaseNode,
  type NodeComponentProps,
} from "../MarkdownDocumentRenderer";

function ParagraphNode({ node }: NodeComponentProps<BaseNode>) {
  return <p>{node.raw}</p>;
}

function paragraphNodes(count: number): BaseNode[] {
  return Array.from({ length: count }, (_, index) => ({
    type: "paragraph",
    raw: `root ${index}`,
  }));
}

function isVisibleInViewport(el: Element, host: HTMLElement): boolean {
  const r = el.getBoundingClientRect();
  const h = host.getBoundingClientRect();
  return r.height > 0 && r.bottom > h.top && r.top < h.bottom;
}

describe("MarkdownDocumentRenderer virtualized scrolling (Chromium)", () => {
  const scopeId = "b04-chromium-scroll-test";

  afterEach(() => {
    removeCustomComponents(scopeId);
  });

  it("renders root 0 on initial paint, root 11 at true bottom, and root 0 again at top", () => {
    setCustomComponents(scopeId, { paragraph: ParagraphNode });
    const nodes = paragraphNodes(12);
    const { container } = render(
      <>
        <style>{`
          .b04-scroll-host {
            height: 200px;
            overflow-y: auto;
            border: 1px solid #ccc;
          }
          .b04-scroll-host .node-slot {
            margin-bottom: 12px;
          }
          .b04-scroll-host .node-slot p {
            margin: 0;
            height: 24px;
            line-height: 24px;
          }
        `}</style>
        <div className="b04-scroll-host" data-testid="b04-scroll-host">
          <MarkdownDocumentRenderer customId={scopeId} nodes={nodes} maxLiveNodes={4} />
        </div>
      </>
    );

    const host = container.querySelector<HTMLElement>(
      '[data-testid="b04-scroll-host"]'
    )!;
    const findParagraph = (label: string) =>
      [...container.querySelectorAll("p")].find((p) => p.textContent === label);

    // 1. Initial frame at scrollTop=0: root 0 must be mounted and visible in viewport.
    const initialFirst = findParagraph("root 0");
    expect(initialFirst).toBeDefined();
    expect(isVisibleInViewport(initialFirst!, host)).toBe(true);
    expect(container.querySelectorAll(".node-slot").length).toBeLessThanOrEqual(4);

    // 2. Scroll to real bottom (scrollHeight - clientHeight): root 11 must be mounted and visible.
    act(() => {
      host.scrollTop = host.scrollHeight - host.clientHeight;
      host.dispatchEvent(new Event("scroll"));
    });
    const last = findParagraph("root 11");
    expect(last).toBeDefined();
    expect(isVisibleInViewport(last!, host)).toBe(true);

    // 3. Scroll back to top: root 0 must be mounted and visible again.
    act(() => {
      host.scrollTop = 0;
      host.dispatchEvent(new Event("scroll"));
    });
    const restoredFirst = findParagraph("root 0");
    expect(restoredFirst).toBeDefined();
    expect(isVisibleInViewport(restoredFirst!, host)).toBe(true);
  });
});
