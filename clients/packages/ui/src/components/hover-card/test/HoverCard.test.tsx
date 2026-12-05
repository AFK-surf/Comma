import { createRef } from "react";
import { describe, expect, it, vi } from "vitest";
import { fireEvent, render, screen } from "@comma/test-utils/render";
import userEvent from "@testing-library/user-event";
import { setInteractionModality } from "react-aria/private/interactions/useFocusVisible";
import { spacing } from "../../../tokens/spacing";
import { OverlayBoundaryProvider } from "../../portal";
import { HoverCard } from "../HoverCard";

const rect = (left: number, top: number, width: number, height: number) =>
  DOMRect.fromRect({ height, width, x: left, y: top });

describe("HoverCard", () => {
  it.each([
    ["placed by React Aria's tooltip", false],
    ["kept inside a boundary", true],
  ])(
    "keeps presses in a card %s away from the trigger's ancestors",
    async (_, bounded) => {
      setInteractionModality("pointer");
      const user = userEvent.setup();
      const press = vi.fn();
      const boundary = createRef<HTMLDivElement>();
      render(
        <div
          onAuxClick={press}
          onClick={press}
          onContextMenu={press}
          onDoubleClick={press}
          onMouseDown={press}
          onPointerDown={press}
          ref={boundary}
          role="presentation"
        >
          <HoverCard
            boundaryRef={bounded ? boundary : undefined}
            content={<p>Preview</p>}
            delay={0}
          >
            <button type="button">Trigger</button>
          </HoverCard>
        </div>
      );
      await user.hover(screen.getByRole("button", { name: "Trigger" }));
      const card = await screen.findByRole("tooltip");
      for (const target of [card, screen.getByText("Preview")]) {
        fireEvent.pointerDown(target);
        fireEvent.mouseDown(target);
        fireEvent.click(target);
        fireEvent.doubleClick(target);
        fireEvent.contextMenu(target);
        fireEvent(target, new MouseEvent("auxclick", { bubbles: true, button: 1 }));
      }
      expect(press).not.toHaveBeenCalled();
    }
  );

  it("stays at its trigger when its content holds another hover card", async () => {
    setInteractionModality("pointer");
    const user = userEvent.setup();
    const boundary = createRef<HTMLDivElement>();
    const measure = vi
      .spyOn(Element.prototype, "getBoundingClientRect")
      .mockImplementation(function (this: Element) {
        if (this === boundary.current) return rect(0, 0, 1000, 1000);
        if (this.textContent === "Trigger") return rect(300, 400, 80, 20);
        if (this.textContent === "Nested chip") return rect(20, 30, 60, 20);
        return rect(0, 0, 320, 100);
      });
    try {
      render(
        <div ref={boundary}>
          <HoverCard
            boundaryRef={boundary}
            content={
              <HoverCard content={<p>Nested details</p>} pointerOnly>
                <span>Nested chip</span>
              </HoverCard>
            }
            delay={0}
          >
            <button type="button">Trigger</button>
          </HoverCard>
        </div>
      );
      await user.hover(screen.getByRole("button", { name: "Trigger" }));
      const card = await screen.findByRole("tooltip");
      expect(card.style.left).toBe("300px");
      expect(card.style.top).toBe(`${400 + 20 + spacing.md}px`);
    } finally {
      measure.mockRestore();
    }
  });

  it("inherits its collision boundary from OverlayBoundaryProvider without clamping width to zero before layout", async () => {
    setInteractionModality("pointer");
    const user = userEvent.setup();
    const boundary = createRef<HTMLDivElement>();
    const measure = vi
      .spyOn(Element.prototype, "getBoundingClientRect")
      .mockImplementation(function (this: Element) {
        if (this === boundary.current) return rect(0, 0, 520, 600);
        if (this.textContent === "Quoted chip") return rect(272, 300, 232, 64);
        return rect(0, 0, 320, 96);
      });
    const offsetWidth = vi
      .spyOn(HTMLElement.prototype, "offsetWidth", "get")
      .mockImplementation(function (this: HTMLElement) {
        return this.dataset.slot === "hover-card" ? 320 : 0;
      });
    const offsetHeight = vi
      .spyOn(HTMLElement.prototype, "offsetHeight", "get")
      .mockImplementation(function (this: HTMLElement) {
        return this.dataset.slot === "hover-card" ? 96 : 0;
      });
    try {
      render(
        <div ref={boundary}>
          <OverlayBoundaryProvider boundaryRef={boundary}>
            <HoverCard content={<p>Full quote</p>} delay={0} placement="top start">
              <button type="button">Quoted chip</button>
            </HoverCard>
          </OverlayBoundaryProvider>
        </div>
      );
      await user.hover(screen.getByRole("button", { name: "Quoted chip" }));
      const card = await screen.findByRole("tooltip");
      // Without a boundary the 320px card at left=272 would end at 592, past 520.
      // Bounded to 520px with React Aria's 12px container padding, it shifts left to 188.
      expect(card.dataset.bounded).toBe("true");
      expect(card.style.left).toBe("188px");
      expect(card.style.maxWidth).toBe("");
    } finally {
      measure.mockRestore();
      offsetWidth.mockRestore();
      offsetHeight.mockRestore();
    }
  });

  it("lets an explicit boundaryRef override OverlayBoundaryProvider and lets undefined clear it", async () => {
    setInteractionModality("pointer");
    const user = userEvent.setup();
    const outer = createRef<HTMLDivElement>();
    const inner = createRef<HTMLDivElement>();
    const measure = vi
      .spyOn(Element.prototype, "getBoundingClientRect")
      .mockImplementation(function (this: Element) {
        if (this === outer.current) return rect(0, 0, 900, 600);
        if (this === inner.current) return rect(0, 0, 420, 600);
        if (this.textContent === "Inner trigger") return rect(200, 300, 120, 40);
        if (this.textContent === "Modal trigger") return rect(600, 300, 120, 40);
        return rect(0, 0, 320, 96);
      });
    const offsetWidth = vi
      .spyOn(HTMLElement.prototype, "offsetWidth", "get")
      .mockImplementation(function (this: HTMLElement) {
        return this.dataset.slot === "hover-card" ? 320 : 0;
      });
    const offsetHeight = vi
      .spyOn(HTMLElement.prototype, "offsetHeight", "get")
      .mockImplementation(function (this: HTMLElement) {
        return this.dataset.slot === "hover-card" ? 96 : 0;
      });
    try {
      render(
        <div ref={outer}>
          <OverlayBoundaryProvider boundaryRef={outer}>
            <div ref={inner}>
              <HoverCard
                boundaryRef={inner}
                content={<p>Inner preview</p>}
                delay={0}
                placement="top start"
              >
                <button type="button">Inner trigger</button>
              </HoverCard>
            </div>
            <OverlayBoundaryProvider boundaryRef={undefined}>
              <HoverCard content={<p>Modal preview</p>} delay={0} placement="top start">
                <button type="button">Modal trigger</button>
              </HoverCard>
            </OverlayBoundaryProvider>
          </OverlayBoundaryProvider>
        </div>
      );

      await user.hover(screen.getByRole("button", { name: "Inner trigger" }));
      const innerCard = await screen.findByRole("tooltip");
      // Clamped inside inner (420 - 12 - 320 = 88), not outer (900).
      expect(innerCard.style.left).toBe("88px");

      await user.unhover(screen.getByRole("button", { name: "Inner trigger" }));
      await user.hover(screen.getByRole("button", { name: "Modal trigger" }));
      const modalCard = await screen.findByRole("tooltip");
      expect(modalCard.dataset.bounded).toBeUndefined();
    } finally {
      measure.mockRestore();
      offsetWidth.mockRestore();
      offsetHeight.mockRestore();
    }
  });
});
