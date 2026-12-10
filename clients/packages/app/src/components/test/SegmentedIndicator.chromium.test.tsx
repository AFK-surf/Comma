import "@comma/app/styles.css";
import { act, cleanup, render } from "@comma/test-utils/render";
import {
  ButtonGroup,
  SegmentedIndicator,
  useSegmentedIndicator,
} from "@comma/ui/components/Button";
import { useState } from "react";
import { afterEach, describe, expect, it } from "vitest";
import { userEvent } from "vitest/browser";
import { panelTabButton } from "../panelTabButton";

afterEach(cleanup);

function getIndicator(root: HTMLElement): HTMLElement {
  const indicator = root.querySelector<HTMLElement>(
    '[data-slot="segmented-indicator"]'
  );
  if (!indicator) {
    throw new Error("Expected segmented indicator element");
  }
  return indicator;
}

function roundedRect(el: Element) {
  const b = el.getBoundingClientRect();
  return {
    h: Math.round(b.height * 10) / 10,
    l: Math.round(b.left * 10) / 10,
    t: Math.round(b.top * 10) / 10,
    w: Math.round(b.width * 10) / 10,
  };
}

function finishAnimations(el: HTMLElement) {
  for (const animation of el.getAnimations()) {
    animation.finish();
  }
}

function SegmentedButtonGroupFixture() {
  const [value, setValue] = useState("all");
  return (
    <ButtonGroup
      aria-label="Filter"
      items={[
        { id: "all", label: "All" },
        { id: "collab", label: "Collaborations" },
        { id: "req", label: "Requests" },
      ]}
      onChange={setValue}
      size="sm"
      value={value}
      variant="segmented"
    />
  );
}

function SiblingShiftFixture({ uploadLabel }: { uploadLabel: string }) {
  const { containerRef, indicatorRef, ready } =
    useSegmentedIndicator<HTMLDivElement>("download");
  return (
    <div className="flex w-[400px] items-center justify-between gap-md">
      <div
        className="comma-segmented-track flex min-w-0 flex-1 items-center gap-xs"
        data-segmented-ready={ready ? "true" : undefined}
        ref={containerRef}
      >
        <SegmentedIndicator
          className="rounded-md bg-quaternary"
          indicatorRef={indicatorRef}
        />
        <button
          aria-pressed={false}
          className={panelTabButton(false, ready)}
          type="button"
        >
          {uploadLabel}
        </button>
        <button
          aria-pressed={true}
          className={panelTabButton(true, ready)}
          type="button"
        >
          Downloads 0/0
        </button>
      </div>
    </div>
  );
}

function TaskFiltersFixture() {
  const [filter, setFilter] = useState("all");
  const { containerRef, indicatorRef, ready } =
    useSegmentedIndicator<HTMLFieldSetElement>(filter);
  return (
    <fieldset
      aria-label="Task filters"
      className="comma-segmented-track comma-embedded-task-filters"
      data-segmented-ready={ready ? "true" : undefined}
      ref={containerRef}
    >
      <SegmentedIndicator
        className="rounded-md bg-brand-primary"
        indicatorRef={indicatorRef}
      />
      {["all", "running", "done"].map((bucket) => (
        <button
          aria-pressed={filter === bucket}
          className={panelTabButton(filter === bucket, ready)}
          key={bucket}
          onClick={() => setFilter(bucket)}
          type="button"
        >
          {bucket}
        </button>
      ))}
    </fieldset>
  );
}

function MermaidModeFixture() {
  const [mode, setMode] = useState<"preview" | "source">("preview");
  const { containerRef, indicatorRef, ready } =
    useSegmentedIndicator<HTMLFieldSetElement>(mode);
  return (
    <div className="markdown-stream">
      <fieldset
        aria-label="Mermaid mode"
        className="comma-segmented-track m-0 flex items-center gap-md border-0 p-0"
        data-segmented-ready={ready ? "true" : undefined}
        ref={containerRef}
      >
        <SegmentedIndicator
          className="rounded-xs bg-[var(--color-markdown-bg-inline-code)]"
          indicatorRef={indicatorRef}
        />
        {(["preview", "source"] as const).map((item) => (
          <button
            aria-pressed={mode === item}
            className={
              mode === item
                ? "markdown-stream-control markdown-stream-control-active inline-flex h-3xl items-center rounded-xs px-md text-xs font-medium"
                : "markdown-stream-control markdown-stream-control-inactive inline-flex h-3xl items-center rounded-xs px-md text-xs font-medium"
            }
            key={item}
            onClick={() => setMode(item)}
            type="button"
          >
            {item}
          </button>
        ))}
      </fieldset>
    </div>
  );
}

function expectRectAligned(actual: Element, expected: Element) {
  const a = roundedRect(actual);
  const b = roundedRect(expected);
  expect(Math.abs(a.l - b.l)).toBeLessThanOrEqual(0.5);
  expect(Math.abs(a.t - b.t)).toBeLessThanOrEqual(0.5);
  expect(Math.abs(a.w - b.w)).toBeLessThanOrEqual(0.5);
  expect(Math.abs(a.h - b.h)).toBeLessThanOrEqual(0.5);
}

describe("SegmentedIndicator browser behavior", () => {
  it("slides ButtonGroup indicator onto the newly selected button", async () => {
    const { container } = render(<SegmentedButtonGroupFixture />);
    const indicator = getIndicator(container);
    const buttons = container.querySelectorAll("button");

    expect(indicator.dataset.ready).toBe("true");
    expectRectAligned(indicator, buttons[0]!);

    await userEvent.click(buttons[2]!);
    expect(indicator.getAnimations().length).toBeGreaterThan(0);
    finishAnimations(indicator);
    expectRectAligned(indicator, buttons[2]!);
  });

  it("realigns immediately when a preceding sibling label grows without changing selection", () => {
    const { container, rerender } = render(
      <SiblingShiftFixture uploadLabel="Uploads 9/10" />
    );
    const indicator = getIndicator(container);
    const activeButton = container.querySelectorAll("button")[1]!;

    const initialLeft = roundedRect(activeButton).l;
    expectRectAligned(indicator, activeButton);

    rerender(<SiblingShiftFixture uploadLabel="Uploads 100/100" />);
    finishAnimations(indicator);

    const shiftedRect = roundedRect(activeButton);
    expect(shiftedRect.l).toBeGreaterThan(initialLeft);
    expectRectAligned(indicator, activeButton);
  });

  it("keeps task panel filter buttons transparent over the brand-colored indicator", async () => {
    const { container } = render(<TaskFiltersFixture />);
    const indicator = getIndicator(container);
    const buttons = container.querySelectorAll("button");
    finishAnimations(buttons[0]!);

    expect(indicator.dataset.ready).toBe("true");
    expect(getComputedStyle(buttons[0]!).backgroundColor).toBe("rgba(0, 0, 0, 0)");
    expect(getComputedStyle(indicator).backgroundColor).not.toBe("rgba(0, 0, 0, 0)");

    await userEvent.click(buttons[2]!);
    finishAnimations(indicator);
    finishAnimations(buttons[2]!);
    expect(getComputedStyle(buttons[2]!).backgroundColor).toBe("rgba(0, 0, 0, 0)");
    expectRectAligned(indicator, buttons[2]!);
  });

  it("keeps Mermaid mode buttons transparent over the sliding indicator", async () => {
    const { container } = render(<MermaidModeFixture />);
    const indicator = getIndicator(container);
    const buttons = container.querySelectorAll("button");
    finishAnimations(buttons[0]!);

    expect(indicator.dataset.ready).toBe("true");
    expect(getComputedStyle(buttons[0]!).backgroundColor).toBe("rgba(0, 0, 0, 0)");
    expect(getComputedStyle(indicator).backgroundColor).not.toBe("rgba(0, 0, 0, 0)");

    await userEvent.click(buttons[1]!);
    finishAnimations(indicator);
    finishAnimations(buttons[1]!);
    expect(getComputedStyle(buttons[1]!).backgroundColor).toBe("rgba(0, 0, 0, 0)");
    expectRectAligned(indicator, buttons[1]!);
  });

  it("keeps indicator aligned to resting button geometry when clicked under active press scale", async () => {
    const { container } = render(<SegmentedButtonGroupFixture />);
    const indicator = getIndicator(container);
    const buttons = container.querySelectorAll("button");
    const collabButton = buttons[1]!;

    // Trigger the real global press-scale CSS rule (`scale: var(--button-press-scale)`).
    collabButton.setAttribute("data-pressed", "true");
    finishAnimations(collabButton);
    const activeScale = Number.parseFloat(getComputedStyle(collabButton).scale);
    expect(activeScale).toBeGreaterThan(0);
    expect(activeScale).toBeLessThan(1);

    // Click while still press-scaled, then release press and settle both animations.
    act(() => {
      collabButton.click();
    });
    expect(collabButton.getAttribute("aria-pressed")).toBe("true");
    collabButton.removeAttribute("data-pressed");
    finishAnimations(collabButton);
    finishAnimations(indicator);

    expectRectAligned(indicator, collabButton);
  });

  it("keeps uncontrolled ButtonGroup selection and indicator when removing the first item", () => {
    const { container, rerender } = render(
      <ButtonGroup
        aria-label="Dynamic"
        items={[
          { id: "all", label: "All" },
          { id: "collab", label: "Collaborations" },
          { id: "req", label: "Requests" },
        ]}
        size="sm"
        variant="segmented"
      />
    );
    const indicator = getIndicator(container);
    expect(indicator.dataset.ready).toBe("true");

    rerender(
      <ButtonGroup
        aria-label="Dynamic"
        items={[
          { id: "collab", label: "Collaborations" },
          { id: "req", label: "Requests" },
        ]}
        size="sm"
        variant="segmented"
      />
    );
    const buttons = container.querySelectorAll("button");
    expect(Array.from(buttons, (b) => b.getAttribute("aria-pressed"))).toEqual([
      "true",
      "false",
    ]);
    finishAnimations(indicator);
    expect(indicator.dataset.ready).toBe("true");
    expectRectAligned(indicator, buttons[0]!);
  });
});
