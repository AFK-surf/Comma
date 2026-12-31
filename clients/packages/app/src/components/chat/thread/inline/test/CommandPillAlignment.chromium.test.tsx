import "@comma/ui/styles.css";
import "../../../../../chat-messages.css";
import { cleanup, render } from "@comma/test-utils/render";
import { afterEach, describe, expect, it } from "vitest";
import { page } from "vitest/browser";
import { CubeIcon, SquareGridCircleIcon } from "@comma/ui/components";
import { userMessageContentWithMentions } from "../MessageInlineElements";

afterEach(cleanup);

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

const verticalCenter = (rect: DOMRect) => (rect.top + rect.bottom) / 2;

describe("Command pill vertical alignment in user chat bubbles", () => {
  it("aligns Chinese, English, other-sender, and wrapped slash command pills with surrounding prose without inflating bubble height", async () => {
    await page.viewport(640, 560);
    const ctx = { groupId: "grp_1", workspaceId: "wsp_1" };
    const { container } = render(
      <div style={{ width: 560, display: "flex", flexDirection: "column", gap: 12 }}>
        <div className="comma-chat-user-bubble" data-testid="plain-zh">
          <div className="comma-chat-user-bubble-content">珠海天气</div>
        </div>
        <div className="comma-chat-user-bubble" data-testid="cmd-zh">
          <div className="comma-chat-user-bubble-content">
            <span
              className="comma-chat-user-mention comma-chat-user-mention--command"
              data-variant="command"
            >
              <span aria-hidden className="comma-chat-user-mention-icon">
                <SquareGridCircleIcon />
              </span>
              <span className="comma-chat-user-mention-label">新建小组件</span>
            </span>
            <span> 珠海天气</span>
          </div>
        </div>
        <div className="comma-chat-user-bubble" data-testid="cmd-en">
          <div className="comma-chat-user-bubble-content">
            {userMessageContentWithMentions("/new-widget Zhuhai weather", ctx)}
          </div>
        </div>
        <div className="comma-chat-message-other">
          <div className="comma-chat-user-bubble" data-testid="cmd-other">
            <div className="comma-chat-user-bubble-content">
              <span
                className="comma-chat-user-mention comma-chat-user-mention--command"
                data-variant="command"
              >
                <span aria-hidden className="comma-chat-user-mention-icon">
                  <SquareGridCircleIcon />
                </span>
                <span className="comma-chat-user-mention-label">新建小组件</span>
              </span>
              <span> 珠海天气</span>
            </div>
          </div>
        </div>
        <div
          className="comma-chat-user-bubble"
          data-testid="cmd-wrap"
          style={{ maxWidth: 320 }}
        >
          <div className="comma-chat-user-bubble-content">
            <span
              className="comma-chat-user-mention comma-chat-user-mention--command"
              data-variant="command"
            >
              <span aria-hidden className="comma-chat-user-mention-icon">
                <CubeIcon />
              </span>
              <span className="comma-chat-user-mention-label">操控电脑</span>
            </span>
            <span data-testid="wrap-prose-1"> 打开浏览器 看看 </span>
            <span
              className="comma-chat-user-mention comma-chat-user-mention--command"
              data-variant="command"
            >
              <span aria-hidden className="comma-chat-user-mention-icon">
                <SquareGridCircleIcon />
              </span>
              <span className="comma-chat-user-mention-label">新建小组件</span>
            </span>
            <span> 珠海天气和未来一周天气预报换行后的表现</span>
          </div>
        </div>
      </div>
    );
    await document.fonts.ready;

    const plainBubble = container.querySelector('[data-testid="plain-zh"]')!;
    const plainHeight = plainBubble.getBoundingClientRect().height;

    for (const id of ["cmd-zh", "cmd-en", "cmd-other"]) {
      const bubble = container.querySelector(`[data-testid="${id}"]`)!;
      const bubbleRect = bubble.getBoundingClientRect();
      const pill = bubble.querySelector(".comma-chat-user-mention--command")!;
      const icon = pill.querySelector(".comma-chat-user-mention-icon")!;
      const label = pill.querySelector(".comma-chat-user-mention-label")!;
      const spans = Array.from(
        bubble.querySelectorAll(".comma-chat-user-bubble-content > span")
      );
      const proseRect = firstTextRect(spans[spans.length - 1]!);
      const pillRect = pill.getBoundingClientRect();
      const iconRect = icon.getBoundingClientRect();
      const labelRect = firstTextRect(label);

      // Single-line command pill must not inflate bubble height beyond a plain text bubble.
      expect(Math.abs(bubbleRect.height - plainHeight)).toBeLessThanOrEqual(0.5);
      // Pill stays inside the bubble without clipping.
      expect(pillRect.top).toBeGreaterThanOrEqual(bubbleRect.top);
      expect(pillRect.bottom).toBeLessThanOrEqual(bubbleRect.bottom);
      // Icon is centered inside the pill, and pill + label stay aligned with prose.
      expect(
        Math.abs(verticalCenter(iconRect) - verticalCenter(pillRect))
      ).toBeLessThanOrEqual(1);
      expect(
        Math.abs(verticalCenter(labelRect) - verticalCenter(proseRect))
      ).toBeLessThanOrEqual(1);
      expect(
        Math.abs(verticalCenter(pillRect) - verticalCenter(proseRect))
      ).toBeLessThanOrEqual(1.5);
    }

    // Wrapped bubble: first command pill stays aligned with the adjacent text on line 1.
    const wrapBubble = container.querySelector('[data-testid="cmd-wrap"]')!;
    const wrapPill = wrapBubble.querySelector(".comma-chat-user-mention--command")!;
    const wrapProse = wrapBubble.querySelector('[data-testid="wrap-prose-1"]')!;
    expect(
      Math.abs(
        verticalCenter(wrapPill.getBoundingClientRect()) -
          verticalCenter(firstTextRect(wrapProse))
      )
    ).toBeLessThanOrEqual(1.5);
  });
});
