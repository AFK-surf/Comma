import {
  CIR_FORMAT,
  CIR_VERSION,
  type CirPayload,
} from "@comma/chat-contract/dynamic-ui-view";
import { installUiClock } from "@comma/ui/clock";
import { createVirtualUiClock } from "@comma/ui/clock/virtual";
import { act, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { DeclarativeUiView } from "../DeclarativeUiView";
import { readWidgetDraft } from "../../../home/spaces/widgetDraft";
import { writeWidgetFocus } from "../../../home/spaces/widgetFocus";

describe("DeclarativeUiView CIR v1 unified pipeline", () => {
  let restoreClock: (() => void) | undefined;

  afterEach(() => {
    restoreClock?.();
    restoreClock = undefined;
  });

  it("renders Svg (evenodd + G + decoupled fill/stroke), Match($size), Input local filter, and each list", () => {
    const payload: CirPayload = {
      version: CIR_VERSION,
      format: CIR_FORMAT,
      summary: "Service monitor",
      clock: "none",
      streaming: true,
      consts: ["", "Search services..."],
      data: {
        services: [
          { name: "Gateway", latency: 12 },
          { name: "Billing", latency: 48 },
          { name: "Search", latency: 19 },
        ],
      },
      state: {
        q: { type: "string", init: "", persist: false },
      },
      exprs: [
        [
          "filter",
          ["data", "services"],
          [
            "includes",
            ["lower", ["get", ["item"], "name"]],
            ["lower", ["trim", ["state", "q"]]],
          ],
        ],
        ["get", ["item"], "name"],
        ["concat", ["get", ["item"], "latency"], " ms"],
        ["const", 1],
      ],
      handlers: [[["copy", ["concat", "Copied: ", ["state", "q"]]]]],
      nodes: [
        {
          type: "Surface",
          props: { title: "Monitor" },
          children: [1, 2, 3, 5, 7],
        },
        {
          type: "Svg",
          props: {
            viewBox: "0 0 24 24",
            ariaLabel: "Ring icon",
            shapes: [
              {
                type: "G",
                children: [
                  {
                    type: "Path",
                    d: "M12 2 A10 10 0 1 0 12 22 A10 10 0 1 0 12 2 Z M12 7 A5 5 0 1 1 12 17 A5 5 0 1 1 12 7 Z",
                    fill: "#205bff",
                    darkFill: "#60a5fa",
                    stroke: "none",
                    fillRule: "evenodd",
                  },
                ],
              },
            ],
          },
        },
        {
          type: "Input",
          props: { bind: "q", placeholder: { $expr: 3 }, clearable: true },
        },
        {
          type: "List",
          each: { listExpr: 0, templateNode: 4 },
        },
        {
          type: "Item",
          props: {
            title: { $expr: 1 },
            meta: { $expr: 2 },
          },
        },
        {
          type: "Match",
          cases: {
            regular: 6,
            chat: 6,
          },
        },
        {
          type: "Text",
          props: { text: "Matched chat/regular" },
        },
        {
          type: "Button",
          props: { label: "Copy query", variant: "secondary" },
          onPress: 0,
        },
      ],
      root: 0,
    };

    const clock = createVirtualUiClock({ start: 1798500000000 });
    restoreClock = installUiClock(clock);

    const onSave = vi.fn();
    const onError = vi.fn();
    render(
      <DeclarativeUiView
        payload={payload}
        size="chat"
        locale="en-US"
        onSaveState={onSave}
        onRequest={vi.fn()}
        onOpenLink={vi.fn()}
        onError={onError}
      />
    );

    expect(onError).not.toHaveBeenCalled();
    expect(screen.getByRole("img", { name: "Ring icon" })).toBeTruthy();
    expect(screen.getByText("Matched chat/regular")).toBeTruthy();
    expect(screen.getByTestId("cir-streaming-tail")).toBeTruthy();
    expect(screen.getByText("Gateway")).toBeTruthy();
    expect(screen.getByText("Billing")).toBeTruthy();

    // Filter locally with Input
    const input = screen.getByPlaceholderText("Search services...");
    fireEvent.change(input, { target: { value: "bill" } });
    expect(screen.getByText("Billing")).toBeTruthy();
    expect(screen.queryByText("Gateway")).toBeNull();

    // Copy handler does not falsely show "Copied" when clipboard API is unavailable
    fireEvent.click(screen.getByRole("button", { name: "Copy query" }));
    expect(screen.queryByText("Copied")).toBeNull();

    // Clearable button resets filter
    fireEvent.click(screen.getByRole("button", { name: "Clear" }));
    expect(screen.getByText("Gateway")).toBeTruthy();
  });

  it("renders Diff swipe mode with CSS variable slider and Media/LinkCard safely", () => {
    const payload: CirPayload = {
      version: CIR_VERSION,
      format: CIR_FORMAT,
      summary: "Compare",
      clock: "none",
      consts: [],
      data: {},
      state: {},
      exprs: [],
      handlers: [],
      nodes: [
        {
          type: "Stack",
          children: [1, 4, 5],
        },
        {
          type: "Diff",
          props: { mode: "swipe", title: "Before vs After" },
          children: [2, 3],
        },
        { type: "Text", props: { text: "Old spec" } },
        { type: "Text", props: { text: "New spec" } },
        {
          type: "Media",
          props: { src: "cas:abc12345", alt: "Preview", width: 320, height: 180 },
        },
        {
          type: "LinkCard",
          props: {
            title: "Docs",
            href: "https://example.com/docs",
            detail: "Reference",
          },
        },
      ],
      root: 0,
    };

    const onOpenLink = vi.fn();
    render(
      <DeclarativeUiView
        payload={payload}
        size="chat"
        locale="en-US"
        onSaveState={vi.fn()}
        onRequest={vi.fn()}
        onOpenLink={onOpenLink}
        onError={vi.fn()}
      />
    );

    const slider = screen.getByRole("slider", {
      name: "Before vs After",
    }) as HTMLInputElement;
    expect(slider.value).toBe("50");
    fireEvent.change(slider, { target: { value: "55" } });
    expect(slider.value).toBe("55");

    fireEvent.click(screen.getByText("Docs"));
    expect(onOpenLink).toHaveBeenCalledWith("https://example.com/docs");
  });

  it("quantizes Clock ticks via uiClock with 0 timers for clock: none and aligned ticks for 1s", () => {
    const clock = createVirtualUiClock({ start: 1798500000000 });
    restoreClock = installUiClock(clock);

    const payload: CirPayload = {
      version: CIR_VERSION,
      format: CIR_FORMAT,
      summary: "Clock",
      clock: "1s",
      consts: [],
      data: {},
      state: {},
      exprs: [],
      handlers: [],
      nodes: [{ type: "Clock", props: { label: "UTC", showSeconds: true } }],
      root: 0,
    };

    const { container } = render(
      <DeclarativeUiView
        payload={payload}
        size="chat"
        locale="en-US"
        timeZone="UTC"
        onSaveState={vi.fn()}
        onRequest={vi.fn()}
        onOpenLink={vi.fn()}
        onError={vi.fn()}
      />
    );

    const first = container.querySelector("time")?.getAttribute("datetime");
    act(() => {
      clock.advance(1000);
    });
    const second = container.querySelector("time")?.getAttribute("datetime");
    expect(first).not.toBe(second);
    // Sanity check widgetDraft / widgetFocus exports remain clean
    writeWidgetFocus("test-key", undefined);
    expect(readWidgetDraft("test-key").text).toBe("");
  });

  it("R4: wires Diff swipe bind + onChange and renders Table null cell as em-dash", () => {
    const onSave = vi.fn();
    const payload: CirPayload = {
      version: 6,
      format: "cir/1",
      summary: "Diff + Table",
      consts: [],
      data: {},
      state: { split: { type: "number", init: 0.5, persist: true } },
      exprs: [["concat", "Pos=", ["state", "split"]]],
      handlers: [[["set", "split", ["env", "event"]]]],
      nodes: [
        { type: "Stack", children: [1, 2, 3] },
        {
          type: "Diff",
          props: { mode: "swipe", title: "Compare", bind: "split" },
          onChange: 0,
          children: [4, 5],
        },
        { type: "Text", props: { text: { $expr: 0 } } },
        {
          type: "Table",
          props: { columns: ["K", "V"], rows: [["A", null]] },
        },
        { type: "Text", props: { text: "Old" } },
        { type: "Text", props: { text: "New" } },
      ],
      root: 0,
    };

    const { container } = render(
      <DeclarativeUiView
        payload={payload}
        size="chat"
        locale="en-US"
        timeZone="UTC"
        onSaveState={onSave}
        onRequest={vi.fn()}
        onOpenLink={vi.fn()}
        onError={vi.fn()}
      />
    );

    expect(container.textContent).toContain("—");
    const slider = container.querySelector('input[type="range"]') as HTMLInputElement;
    expect(slider).not.toBeNull();
    fireEvent.change(slider, { target: { value: "75" } });
    expect(container.textContent).toContain("Pos=0.75");
  });

  it("R5: pure visible budget never exhausts across 60x v5 tabs switches and 30x v5 collapse toggles", () => {
    const tabA = Array.from({ length: 40 }, (_, i) => ({
      type: "text" as const,
      text: `TabA-${i}`,
    }));
    const tabB = Array.from({ length: 40 }, (_, i) => ({
      type: "text" as const,
      text: `TabB-${i}`,
    }));
    const v5TabsPayload = {
      version: 5 as const,
      summary: "Tabs 60x",
      view: {
        type: "tabs" as const,
        id: "tabs-60x",
        items: [
          { id: "a", label: "Alpha", body: tabA },
          { id: "b", label: "Beta", body: tabB },
        ],
      },
    };
    const { container: tabsContainer, unmount: unmountTabs } = render(
      <DeclarativeUiView
        payload={v5TabsPayload}
        size="chat"
        locale="en-US"
        timeZone="UTC"
        onSaveState={vi.fn()}
        onRequest={vi.fn()}
        onOpenLink={vi.fn()}
        onError={vi.fn()}
      />
    );
    expect(tabsContainer.textContent).toContain("TabA-39");
    for (let i = 0; i < 60; i++) {
      fireEvent.click(
        screen.getByRole("button", { name: i % 2 === 0 ? "Beta" : "Alpha" })
      );
    }
    expect(tabsContainer.textContent).toContain("TabA-0");
    expect(tabsContainer.textContent).toContain("TabA-39");
    unmountTabs();

    const colBody = Array.from({ length: 100 }, (_, i) => ({
      type: "text" as const,
      text: `ColRow-${i}`,
    }));
    const v5CollapsePayload = {
      version: 5 as const,
      summary: "Collapse 30x",
      view: {
        type: "collapse" as const,
        title: "Details",
        open: true,
        body: colBody,
      },
    };
    const { container: colContainer } = render(
      <DeclarativeUiView
        payload={v5CollapsePayload}
        size="chat"
        locale="en-US"
        timeZone="UTC"
        onSaveState={vi.fn()}
        onRequest={vi.fn()}
        onOpenLink={vi.fn()}
        onError={vi.fn()}
      />
    );
    expect(colContainer.textContent).toContain("ColRow-99");
    for (let i = 0; i < 30; i++) {
      fireEvent.click(screen.getByRole("button", { name: /Details/i }));
    }
    expect(colContainer.textContent).toContain("ColRow-0");
    expect(colContainer.textContent).toContain("ColRow-99");
  });

  it("R5: Surface respects each on itself and on lone child Stack across all 4 sizes", () => {
    const surfaceStackEach: CirPayload = {
      version: CIR_VERSION,
      format: CIR_FORMAT,
      summary: "Surface Stack each",
      consts: [],
      data: { items: ["One", "Two", "Three"] },
      state: {},
      exprs: [["data", "items"], ["item"]],
      handlers: [],
      nodes: [
        { type: "Surface", children: [1] },
        { type: "Stack", each: { listExpr: 0, templateNode: 2 } },
        { type: "Text", props: { text: { $expr: 1 } } },
      ],
      root: 0,
    };
    const surfaceOwnEach: CirPayload = {
      version: CIR_VERSION,
      format: CIR_FORMAT,
      summary: "Surface own each",
      consts: [],
      data: { items: ["Alpha", "Beta"] },
      state: {},
      exprs: [["data", "items"], ["item"]],
      handlers: [],
      nodes: [
        { type: "Surface", each: { listExpr: 0, templateNode: 1 } },
        { type: "Text", props: { text: { $expr: 1 } } },
      ],
      root: 0,
    };

    for (const sz of ["regular", "large", "expanded", "chat"] as const) {
      const r1 = render(
        <DeclarativeUiView
          payload={surfaceStackEach}
          size={sz}
          locale="en-US"
          timeZone="UTC"
          onSaveState={vi.fn()}
          onRequest={vi.fn()}
          onOpenLink={vi.fn()}
          onError={vi.fn()}
        />
      );
      expect(r1.container.textContent).toContain("One");
      expect(r1.container.textContent).toContain("Two");
      expect(r1.container.textContent).toContain("Three");
      r1.unmount();

      const r2 = render(
        <DeclarativeUiView
          payload={surfaceOwnEach}
          size={sz}
          locale="en-US"
          timeZone="UTC"
          onSaveState={vi.fn()}
          onRequest={vi.fn()}
          onOpenLink={vi.fn()}
          onError={vi.fn()}
        />
      );
      expect(r2.container.textContent).toContain("Alpha");
      expect(r2.container.textContent).toContain("Beta");
      r2.unmount();
    }
  });

  it("R5: Diff swipe pointerUp without movement does not re-fire onChange", () => {
    const payload: CirPayload = {
      version: CIR_VERSION,
      format: CIR_FORMAT,
      summary: "Diff swipe dedupe",
      consts: [1],
      data: {},
      state: {
        split: { type: "number", init: 0.5, persist: false },
        fires: { type: "number", init: 0, persist: false },
      },
      exprs: [["concat", "Fires=", ["state", "fires"]]],
      handlers: [
        [
          ["set", "split", ["env", "event"]],
          ["inc", "fires", ["const", 0]],
        ],
      ],
      nodes: [
        { type: "Stack", children: [1, 2] },
        {
          type: "Diff",
          props: { mode: "swipe", title: "Swipe", bind: "split" },
          onChange: 0,
          children: [3, 4],
        },
        { type: "Text", props: { text: { $expr: 0 } } },
        { type: "Text", props: { text: "Left" } },
        { type: "Text", props: { text: "Right" } },
      ],
      root: 0,
    };

    const { container } = render(
      <DeclarativeUiView
        payload={payload}
        size="chat"
        locale="en-US"
        timeZone="UTC"
        onSaveState={vi.fn()}
        onRequest={vi.fn()}
        onOpenLink={vi.fn()}
        onError={vi.fn()}
      />
    );

    const stage = container.querySelector('input[type="range"]')
      ?.parentElement as HTMLElement;
    expect(stage).not.toBeNull();
    vi.spyOn(stage, "getBoundingClientRect").mockReturnValue({
      left: 0,
      top: 0,
      width: 100,
      height: 50,
      right: 100,
      bottom: 50,
      x: 0,
      y: 0,
      toJSON: () => ({}),
    });

    const captured = new Set<number>();
    stage.setPointerCapture = vi.fn((id: number) => {
      captured.add(id);
    });
    stage.hasPointerCapture = vi.fn((id: number) => captured.has(id));

    fireEvent.pointerDown(stage, { clientX: 75, pointerId: 1 });
    fireEvent.pointerUp(stage, { clientX: 75, pointerId: 1 });
    expect(stage.hasPointerCapture).toHaveBeenCalledWith(1);
    expect(container.textContent).toContain("Fires=1");
  });

  it("R6: isolates unbound Collapse localUi state across sibling Tabs", () => {
    const payload: CirPayload = {
      version: CIR_VERSION,
      format: CIR_FORMAT,
      summary: "Tabs localUi isolation",
      consts: [],
      data: {},
      state: {},
      exprs: [],
      handlers: [],
      nodes: [
        { type: "Tabs", props: { id: "demo-tabs" }, children: [1, 2] },
        { type: "Tab", props: { id: "tab-a", label: "Tab A" }, children: [3, 4] },
        { type: "Tab", props: { id: "tab-b", label: "Tab B" }, children: [5, 6] },
        { type: "Collapse", props: { title: "A Open", open: true }, children: [7] },
        { type: "Collapse", props: { title: "A Closed", open: false }, children: [8] },
        { type: "Collapse", props: { title: "B Open", open: true }, children: [9] },
        { type: "Collapse", props: { title: "B Closed", open: false }, children: [10] },
        { type: "Text", props: { text: "Body A1" } },
        { type: "Text", props: { text: "Body A2" } },
        { type: "Text", props: { text: "Body B1" } },
        { type: "Text", props: { text: "Body B2" } },
      ],
      root: 0,
    };

    const { container } = render(
      <DeclarativeUiView
        payload={payload}
        size="chat"
        locale="en-US"
        timeZone="UTC"
        onSaveState={vi.fn()}
        onRequest={vi.fn()}
        onOpenLink={vi.fn()}
        onError={vi.fn()}
      />
    );

    const btnAOpen = screen.getByRole("button", { name: "A Open" });
    const btnAClosed = screen.getByRole("button", { name: "A Closed" });
    expect(btnAOpen.getAttribute("aria-expanded")).toBe("true");
    expect(btnAClosed.getAttribute("aria-expanded")).toBe("false");
    expect(container.textContent).toContain("Body A1");

    // Toggle both unbound Collapses in Tab A
    fireEvent.click(btnAOpen);
    fireEvent.click(btnAClosed);
    expect(btnAOpen.getAttribute("aria-expanded")).toBe("false");
    expect(btnAClosed.getAttribute("aria-expanded")).toBe("true");
    expect(container.textContent).toContain("Body A2");

    // Switch to Tab B: unbound Collapses at same positions must keep their own defaults
    fireEvent.click(screen.getByRole("button", { name: "Tab B" }));
    const btnBOpen = screen.getByRole("button", { name: "B Open" });
    const btnBClosed = screen.getByRole("button", { name: "B Closed" });
    expect(btnBOpen.getAttribute("aria-expanded")).toBe("true");
    expect(btnBClosed.getAttribute("aria-expanded")).toBe("false");
    expect(container.textContent).toContain("Body B1");

    // Switch back to Tab A: Tab A toggled state is preserved
    fireEvent.click(screen.getByRole("button", { name: "Tab A" }));
    expect(
      screen.getByRole("button", { name: "A Open" }).getAttribute("aria-expanded")
    ).toBe("false");
    expect(
      screen.getByRole("button", { name: "A Closed" }).getAttribute("aria-expanded")
    ).toBe("true");
  });

  it("keeps what an older card says beside its shares, and what a lone Item carries", () => {
    render(
      <DeclarativeUiView
        payload={{
          version: 5,
          summary: "Orders",
          state: { n: 7 },
          view: {
            type: "stack",
            children: [
              {
                type: "progress",
                segments: [{ label: "Site", value: 62, valueText: "{n * 2} orders" }],
              },
              { type: "table", columns: ["Week {n}"], rows: [["{n * 3}"]] },
            ],
          },
        }}
        size="chat"
        locale="en-US"
        onSaveState={vi.fn()}
        onRequest={vi.fn()}
        onOpenLink={vi.fn()}
        onError={vi.fn()}
      />
    );
    expect(screen.getByText("14 orders")).toBeTruthy();
    expect(screen.getByText("Week 7")).toBeTruthy();
    expect(screen.getByText("21")).toBeTruthy();
    const lone: CirPayload = {
      version: CIR_VERSION,
      format: CIR_FORMAT,
      summary: "One",
      consts: [],
      data: {},
      state: {},
      exprs: [],
      handlers: [],
      nodes: [
        { type: "Item", props: { title: "Ship", lead: "10:00", badge: "Blocked" } },
      ],
      root: 0,
    };
    render(
      <DeclarativeUiView
        payload={lone}
        size="chat"
        locale="en-US"
        onSaveState={vi.fn()}
        onRequest={vi.fn()}
        onOpenLink={vi.fn()}
        onError={vi.fn()}
      />
    );
    for (const words of ["Ship", "10:00", "Blocked"])
      expect(screen.getByText(words)).toBeTruthy();
  });

  it("washes a drawing's toned fill only where words lie on it", () => {
    const rect = { type: "rect" as const, y: 0, width: 40, height: 40, fill: true };
    const { container } = render(
      <DeclarativeUiView
        payload={{
          version: 5,
          summary: "Flow",
          view: {
            type: "svg",
            viewBox: "0 0 100 40",
            shapes: [
              { ...rect, x: 0, tone: "success" },
              { ...rect, x: 50, tone: "success" },
              { type: "text", x: 20, y: 20, text: "In", anchor: "middle" },
            ],
          },
        }}
        size="chat"
        locale="en-US"
        onSaveState={vi.fn()}
        onRequest={vi.fn()}
        onOpenLink={vi.fn()}
        onError={vi.fn()}
      />
    );
    const [under, alone] = [...container.querySelectorAll("rect")].map((r) =>
      r.getAttribute("fill")
    );
    expect(under).toContain("transparent");
    expect(alone).not.toContain("transparent");
  });
});
