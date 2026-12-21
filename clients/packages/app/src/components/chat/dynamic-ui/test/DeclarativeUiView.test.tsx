import { act, fireEvent, render, screen } from "@testing-library/react";
import { installUiClock } from "@comma/ui/clock";
import { createVirtualUiClock, type VirtualUiClock } from "@comma/ui/clock/virtual";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { DeclarativeUiPayload } from "@comma/chat-contract/dynamic-ui-view";
import { DeclarativeUiView } from "../DeclarativeUiView";

let clock: VirtualUiClock;
let restoreClock: () => void;

beforeEach(() => {
  clock = createVirtualUiClock();
  restoreClock = installUiClock(clock);
});

afterEach(() => restoreClock());

const bagels: DeclarativeUiPayload = {
  version: 4,
  state: { servings: 3, showTip: false },
  summary: "Bagel recipe",
  view: {
    type: "surface",
    title: "Bagel Scaler",
    children: [
      { type: "metric", label: "Bread flour", value: "{servings * 75}", unit: "g" },
      { type: "text", when: "showTip", text: "Boil 60s per side" },
      {
        type: "row",
        children: [
          {
            type: "button",
            label: "+1 bagel",
            action: { inc: "servings", by: 1, max: 12 },
          },
          { type: "button", label: "Toggle tip", action: { toggle: "showTip" } },
          {
            type: "button",
            label: "Order",
            variant: "primary",
            action: { request: "Buy flour for {servings} bagels" },
          },
        ],
      },
    ],
  },
};

function view(payload: DeclarativeUiPayload, savedStateJson?: string) {
  const handlers = {
    onSaveState: vi.fn(),
    onRequest: vi.fn(),
    onOpenLink: vi.fn(),
    onError: vi.fn(),
  };
  const result = render(
    <DeclarativeUiView
      payload={payload}
      locale="en"
      savedStateJson={savedStateJson}
      {...handlers}
    />
  );
  return { ...handlers, ...result };
}

describe("DeclarativeUiView (native React renderer)", () => {
  it("renders natively, evaluates expressions, updates state, and proposes requests", () => {
    const { onSaveState, onRequest, onError } = view(bagels);

    expect(screen.getByText("Bagel Scaler")).toBeTruthy();
    expect(screen.getByText("225")).toBeTruthy();
    expect(screen.queryByText("Boil 60s per side")).toBeNull();

    fireEvent.click(screen.getByRole("button", { name: "+1 bagel" }));
    expect(screen.getByText("300")).toBeTruthy();

    fireEvent.click(screen.getByRole("button", { name: "Toggle tip" }));
    expect(screen.getByText("Boil 60s per side")).toBeTruthy();

    fireEvent.click(screen.getByRole("button", { name: "Order" }));
    expect(onRequest).toHaveBeenCalledWith("Buy flour for 4 bagels");

    act(() => clock.advance(1000));
    expect(onSaveState).toHaveBeenLastCalledWith({ servings: 4, showTip: true });
    expect(onError).not.toHaveBeenCalled();
  });

  it("saves a burst of changes once, after they settle", () => {
    const { onSaveState } = view(bagels);
    const plus = screen.getByRole("button", { name: "+1 bagel" });
    for (let i = 0; i < 5; i++) fireEvent.click(plus);
    expect(onSaveState).not.toHaveBeenCalled();
    act(() => clock.advance(1000));
    expect(onSaveState).toHaveBeenCalledTimes(1);
    expect(onSaveState).toHaveBeenCalledWith({ servings: 8, showTip: false });
  });

  it("does not let the echo of an older save pull the view back", () => {
    const { onSaveState, rerender } = view(bagels);
    const plus = screen.getByRole("button", { name: "+1 bagel" });
    fireEvent.click(plus);
    act(() => clock.advance(1000));
    const older = JSON.stringify(onSaveState.mock.calls[0]![0]);
    fireEvent.click(plus);
    expect(screen.getByText("375")).toBeTruthy();
    // The store echoes the first save after the view moved on.
    rerender(
      <DeclarativeUiView
        payload={bagels}
        locale="en"
        savedStateJson={older}
        onSaveState={onSaveState}
        onRequest={vi.fn()}
        onOpenLink={vi.fn()}
        onError={vi.fn()}
      />
    );
    expect(screen.getByText("375")).toBeTruthy();
    // Another window's save is shown.
    rerender(
      <DeclarativeUiView
        payload={bagels}
        locale="en"
        savedStateJson={JSON.stringify({ servings: 10 })}
        onSaveState={onSaveState}
        onRequest={vi.fn()}
        onOpenLink={vi.fn()}
        onError={vi.fn()}
      />
    );
    expect(screen.getByText("750")).toBeTruthy();
  });

  it("renders state keys named like Object.prototype members", () => {
    // ui.create accepts these keys. Before the fix, reading one returned an
    // inherited function and the render threw, taking the whole app down.
    const payload: DeclarativeUiPayload = {
      version: 4,
      summary: "Edge keys",
      view: {
        type: "stack",
        children: [
          { type: "text", when: "constructor", text: "hidden" },
          { type: "text", when: "!toString", text: "shown" },
          { type: "toggle", bind: "valueOf", label: "Value of" },
          { type: "slider", bind: "hasOwnProperty", label: "Own", min: 0, max: 10 },
          { type: "button", label: "Flip", action: { toggle: "constructor" } },
        ],
      },
    };
    view(payload);
    expect(screen.queryByText("hidden")).toBeNull();
    expect(screen.getByText("shown")).toBeTruthy();
    fireEvent.click(screen.getByRole("button", { name: "Flip" }));
    expect(screen.getByText("hidden")).toBeTruthy();
  });

  it("draws the stepper, segmented, diff, range_bar and svg primitives", () => {
    const payload: DeclarativeUiPayload = {
      version: 4,
      summary: "Primitives",
      state: { n: 2, mode: "diff" },
      view: {
        type: "stack",
        children: [
          { type: "stepper", bind: "n", label: "Bagels", min: 1, max: 3 },
          { type: "metric", label: "Flour", value: "{n * 75}", unit: "g" },
          {
            type: "segmented",
            bind: "mode",
            options: [
              { value: "diff", label: "Diff" },
              { value: "new", label: "Revised" },
            ],
          },
          {
            type: "diff",
            when: "mode=diff",
            segments: [
              { kind: "same", text: "Ship on " },
              { kind: "del", text: "Friday" },
              { kind: "add", text: "Monday" },
            ],
          },
          { type: "text", when: "mode=new", text: "Ship on Monday" },
          {
            type: "range_bar",
            min: 0,
            max: 24,
            ranges: [{ label: "Tokyo", start: 9, end: 18 }],
            ticks: ["0", "12", "24"],
          },
          {
            type: "svg",
            viewBox: "0 0 100 50",
            ariaLabel: "Arc",
            shapes: [
              { type: "path", d: "M 0 50 Q 50 0 100 50" },
              { type: "path", d: "M0 0 url(javascript:alert(1))" },
              { type: "text", x: 50, y: 45, text: "Noon", anchor: "middle" },
            ],
          },
        ],
      },
    };
    const { container } = view(payload);
    expect(screen.getByText("150")).toBeTruthy();
    fireEvent.click(screen.getByRole("button", { name: "Bagels +" }));
    expect(screen.getByText("225")).toBeTruthy();
    expect(
      (screen.getByRole("button", { name: "Bagels +" }) as HTMLButtonElement).disabled
    ).toBe(true);
    expect(container.querySelector("del")?.textContent).toBe("Friday");
    expect(container.querySelector("ins")?.textContent).toBe("Monday");
    fireEvent.click(screen.getByText("Revised"));
    expect(container.querySelector("del")).toBeNull();
    expect(screen.getByText("Ship on Monday")).toBeTruthy();
    expect(screen.getByText("Tokyo")).toBeTruthy();
    const svg = screen.getByRole("img", { name: "Arc" });
    // The unsafe path is dropped, the safe shapes stay.
    expect(svg.querySelectorAll("path")).toHaveLength(1);
    expect(svg.querySelector("text")?.textContent).toBe("Noon");
  });

  it("renders all bar category labels with full tooltips and multi-digit y ticks", () => {
    const labels = [
      "Registration",
      "Workspace created",
      "Download click",
      "Website app click",
      "Desktop launch",
      "Task created",
      "Client opened",
    ];
    view({
      version: 4,
      summary: "Seven events",
      view: {
        type: "chart",
        chart: "bar",
        title: "Seven project-wide events · daily comparison",
        labels,
        series: [
          { name: "December 20", values: [25, 22, 10, 11, 20, 205, 72] },
          { name: "December 19", values: [19, 14, 9, 15, 32, 204, 225] },
        ],
      },
    });
    expect(screen.getAllByText("200").length).toBeGreaterThanOrEqual(1);
    expect(screen.getAllByText("100").length).toBeGreaterThanOrEqual(1);
    for (const label of labels) {
      expect(screen.getByTitle(label).textContent).toBe(label);
    }
  });

  it("samples dense line chart x labels and keeps the latest point visible", () => {
    const labels = Array.from({ length: 10 }, (_, i) => `Category Label ${i + 1}`);
    view({
      version: 4,
      summary: "Line trend",
      view: {
        type: "chart",
        chart: "line",
        labels,
        values: [10, 20, 30, 40, 50, 60, 70, 80, 90, 100],
      },
    });
    expect(screen.getByTitle("Category Label 10").textContent).toBe(
      "Category Label 10"
    );
    const shown = labels.filter((l) => screen.queryByTitle(l) !== null);
    expect(shown.length).toBeGreaterThan(0);
    expect(shown.length).toBeLessThanOrEqual(4);
  });
});
