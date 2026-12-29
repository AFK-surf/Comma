import { act, fireEvent, render, screen, within } from "@testing-library/react";
import { installUiClock } from "@comma/ui/clock";
import { createVirtualUiClock, type VirtualUiClock } from "@comma/ui/clock/virtual";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type {
  DeclarativeUiPayload,
  ViewSize,
} from "@comma/chat-contract/dynamic-ui-view";
import chatWidgets from "../../../../../../../shared/chat-widgets.json";
import homeWidgets from "../../../../../../../shared/home-widgets.json";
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

const widgets = homeWidgets as unknown as Record<string, DeclarativeUiPayload>;
const drawAt = (
  payload: DeclarativeUiPayload,
  size: ViewSize,
  props: Partial<Parameters<typeof DeclarativeUiView>[0]> = {}
) => (
  <DeclarativeUiView
    payload={payload}
    locale="en"
    size={size}
    onSaveState={vi.fn()}
    onRequest={vi.fn()}
    onOpenLink={vi.fn()}
    onError={vi.fn()}
    {...props}
  />
);

// (viewRuntime.test.tsx holds the phone's frame to these)
const faces = [
  ["Lin", "L", "rgb(14, 147, 132)"],
  ["Mei Chen", "MC", "rgb(14, 147, 132)"],
  ["左 小明", "左", "rgb(238, 70, 188)"],
  ["🙂 Sam", "🙂S", "rgb(97, 114, 243)"],
  ["élodie b", "ÉB", "rgb(246, 61, 104)"],
] as const;

/** One stepper under `title`: two versions of one widget. */
const stepperNamed = (title: string): DeclarativeUiPayload => ({
  version: 5,
  state: { sure: 1 },
  summary: "s",
  view: {
    type: "surface",
    title,
    children: [{ type: "stepper", bind: "sure", label: "Sure", min: 1, max: 5 }],
  },
});

/** The answers of the shared blind test shown as chosen. */
const pressed = () =>
  ["A is better", "B is better", "Tie"].filter(
    (name) =>
      screen.getByRole("button", { name }).getAttribute("aria-pressed") === "true"
  );

describe("DeclarativeUiView in a Home tile", () => {
  it("lays one widget out for each size", () => {
    const labeling = widgets["blind-labeling"]!;
    const { rerender } = render(drawAt(labeling, "regular"));
    expect(screen.getByText("34")).toBeTruthy();
    expect(screen.getByText("of 120")).toBeTruthy();
    expect(screen.queryByRole("button")).toBeNull();

    rerender(drawAt(labeling, "large"));
    expect(screen.getByText("34 of 120 labeled")).toBeTruthy();
    expect(screen.getByText("21 wins")).toBeTruthy();
    expect(screen.queryByRole("button", { name: "B is better" })).toBeNull();

    rerender(drawAt(labeling, "expanded"));
    expect(screen.queryByText("21 wins")).toBeNull();
    expect(screen.getByRole("button", { name: "B is better" })).toBeTruthy();
  });

  it("numbers the steps that show and says a sentence under its label", () => {
    render(
      drawAt(
        {
          version: 5,
          summary: "s",
          view: {
            type: "list",
            marker: "number",
            items: [
              { title: "Whisk" },
              { title: "Never", when: "$size=large" },
              { title: "Fry" },
            ],
          },
        },
        "chat"
      )
    );
    expect(screen.getAllByRole("listitem").map((li) => li.textContent)).toEqual([
      "1Whisk",
      "2Fry",
    ]);
  });

  it("says how far a bar is where no words stand over it", () => {
    const bar = { type: "progress", value: 5, max: 8, steps: 8 } as const;
    const payload = { version: 5, summary: "s", view: bar };
    const { rerender } = render(drawAt(payload, "regular"));
    const meter = screen.getByRole("progressbar");
    expect(meter.getAttribute("aria-valuenow")).toBe("5");
    expect(meter.getAttribute("aria-valuemax")).toBe("8");
    rerender(drawAt({ ...payload, view: { ...bar, valueText: "5 of 8" } }, "regular"));
    expect(screen.getByText("5 of 8")).toBeTruthy();
    expect(screen.queryByRole("progressbar")).toBeNull();
  });

  it("draws every shared widget at every size", () => {
    const onError = vi.fn();
    for (const [name, payload] of Object.entries({ ...widgets, ...chatWidgets }))
      for (const size of ["regular", "large", "expanded", "chat"] as const) {
        const { container, unmount } = render(
          drawAt(payload as DeclarativeUiPayload, size, { onError })
        );
        expect(container.textContent, `${name} at ${size}`).toContain(
          (payload.view as { title: string }).title
        );
        unmount();
      }
    expect(onError).not.toHaveBeenCalled();
  });

  it("opens the workspace from a tile and sends the whole state from it", () => {
    const payload: DeclarativeUiPayload = {
      version: 5,
      state: { choice: "a", sure: 3 },
      summary: "s",
      view: {
        type: "surface",
        children: [
          { type: "button", label: "Open", action: { expand: true } },
          { type: "button", label: "Send", action: { request: "Saved\n{$state}" } },
        ],
      },
    };
    const onExpand = vi.fn();
    const onRequest = vi.fn();
    const { rerender } = render(drawAt(payload, "large", { onExpand, onRequest }));
    fireEvent.click(screen.getByRole("button", { name: "Open" }));
    expect(onExpand).toHaveBeenCalledOnce();

    rerender(drawAt(payload, "expanded", { onExpand, onRequest }));
    expect(screen.queryByRole("button", { name: "Open" })).toBeNull();
    fireEvent.click(screen.getByRole("button", { name: "Send" }));
    expect(onRequest).toHaveBeenCalledWith("Saved\nchoice: a\nsure: 3");
  });

  it("shows no choice as made until the person makes one", () => {
    const answers = widgets["blind-labeling"]!;
    render(drawAt(answers, "expanded"));
    expect(pressed()).toEqual([]);
    fireEvent.click(screen.getByRole("button", { name: "Tie" }));
    expect(pressed()).toEqual(["Tie"]);
    // The next pair is a question not answered yet.
    fireEvent.click(screen.getByRole("button", { name: "Next pair" }));
    expect(pressed()).toEqual([]);
  });

  it("keeps answers and focus when the size or the version changes", () => {
    const { rerender } = render(drawAt(stepperNamed("First"), "large"));
    const plus = screen.getAllByRole("button").at(-1)!;
    plus.focus();
    fireEvent.click(plus);
    expect(screen.getByText("2")).toBeTruthy();

    rerender(drawAt(stepperNamed("Second"), "large"));
    expect(screen.getByText("Second")).toBeTruthy();
    expect(screen.getByText("2")).toBeTruthy();
    expect(document.activeElement).toBe(plus);

    rerender(drawAt(stepperNamed("Second"), "expanded"));
    expect(screen.getByText("2")).toBeTruthy();
    expect(document.activeElement).toBe(plus);
  });

  it("draws where a thing stands, its people and its service, each read out", () => {
    render(
      drawAt(
        {
          version: 5,
          summary: "s",
          view: {
            type: "surface",
            title: "Release",
            status: "active",
            people: ["Mei", "Sam"],
            children: [
              {
                type: "list",
                items: [
                  { title: "Signed", status: "done" },
                  {
                    title: "Icons",
                    icon: "figma",
                    status: "failed",
                    people: ["Lin", "Mei", "Sam", "Ana"],
                  },
                  { title: "Notes", people: ["Lin Chen"] },
                ],
              },
            ],
          },
        },
        "expanded"
      )
    );
    const [signed, icons, notes] = screen.getAllByRole("listitem");
    expect(screen.getByRole("img", { name: "In progress" })).toBeTruthy();
    expect(screen.getByRole("img", { name: "Mei, Sam" })).toBeTruthy();
    expect(within(signed!).getByRole("img", { name: "Done" })).toBeTruthy();
    expect(within(icons!).getByRole("img", { name: "Failed" })).toBeTruthy();
    expect(
      within(icons!).getByRole("img", { name: "Lin, Mei, Sam, Ana" })
    ).toBeTruthy();
    expect(icons!.textContent).toBe("IconsLM+2");
    expect(notes!.textContent).toBe("LCNotes");
  });

  it("gives a person the same face as every other client", () => {
    for (const [name, initials, tint] of faces) {
      const { container, unmount } = render(
        drawAt(
          {
            version: 5,
            summary: "s",
            view: { type: "list", items: [{ title: "Row", people: [name] }] },
          },
          "chat"
        )
      );
      const face = container.querySelector<HTMLElement>("li [style]")!;
      expect(face.textContent, name).toBe(initials);
      expect(face.style.backgroundColor, name).toBe(tint);
      unmount();
    }
  });

  it("lays a grid out by the parts its state shows", () => {
    render(
      drawAt(
        {
          version: 5,
          state: { on: false },
          summary: "s",
          view: {
            type: "surface",
            children: [
              {
                type: "grid",
                cols: 2,
                children: [
                  { type: "metric", label: "First", value: "41" },
                  {
                    type: "metric",
                    label: "Long",
                    value: "1,234,567,890,123",
                    when: "on",
                  },
                ],
              },
              { type: "button", label: "Show", action: { toggle: "on" } },
            ],
          },
        },
        "expanded"
      )
    );
    const alone = screen.getByText("41").className;
    fireEvent.click(screen.getByRole("button", { name: "Show" }));
    expect(screen.getByText("41").className).not.toBe(alone);
  });

  it("says how long ago a row was, a time ahead as a date, and presses a row", () => {
    const at = (ms: number) => new Date(clock.now() + ms).toISOString();
    const onOpenLink = vi.fn();
    render(
      drawAt(
        {
          version: 5,
          summary: "s",
          view: {
            type: "list",
            items: [
              { title: "Past", at: at(-2 * 3_600_000) },
              { title: "Ahead", at: at(2 * 86_400_000) },
              { title: "Page", action: { openUrl: "https://example.com/" } },
            ],
          },
        },
        "large",
        { onOpenLink }
      )
    );
    const [past, ahead] = screen.getAllByRole("listitem");
    expect(past!.textContent).toBe("Past2h");
    expect(ahead!.textContent).not.toMatch(/\d+[mhd]$/);
    fireEvent.click(screen.getByRole("button", { name: "Page" }));
    expect(onOpenLink).toHaveBeenCalledWith("https://example.com/");
  });

  it("renders validated https App Logo left of tile title with graceful error fallback and rejects private URLs", () => {
    const logoUrl =
      "https://is1-ssl.mzstatic.com/image/thumb/Purple211/v4/aa/bb/cc/AppIcon.png" as const;
    const { container, unmount } = render(
      drawAt(
        {
          version: 5,
          summary: "App Store",
          view: {
            type: "surface",
            title: "App Store",
            icon: logoUrl,
            children: [{ type: "metric", value: "42" }],
          },
        },
        "regular"
      )
    );
    const header = container.querySelector("header")!;
    const img = header.querySelector("img")!;
    const heading = header.querySelector("h3")!;
    expect(img).toBeTruthy();
    expect(img.getAttribute("src")).toBe(logoUrl);
    expect(img.getAttribute("referrerpolicy")).toBe("no-referrer");
    expect(img.getAttribute("decoding")).toBe("async");
    // Logo appears before title in DOM order ([logo] TITLE)
    expect(
      img.compareDocumentPosition(heading) & Node.DOCUMENT_POSITION_FOLLOWING
    ).toBeTruthy();

    // Error event falls back gracefully without removing the fixed-size icon slot
    fireEvent.error(img);
    expect(header.querySelector("img")).toBeNull();
    expect(header.querySelector('[data-widget-icon-url="fallback"]')).toBeTruthy();
    unmount();

    // Private, trailing-dot, non-4-part IPv4, and backslash URLs are rejected
    for (const badIcon of [
      "https://127.0.0.1/logo.png",
      "https://localhost./logo.png",
      "https://foo.local./logo.png",
      "https://127.1/logo.png",
      "https://0177.0.0.1/logo.png",
      "https://0x7f.0.0.1/logo.png",
      "https://example.com\\@127.0.0.1/logo.png",
    ] as const) {
      const { container: badContainer, unmount: unmountBad } = render(
        drawAt(
          {
            version: 5,
            summary: "Bad",
            view: {
              type: "surface",
              title: "Bad",
              icon: badIcon,
              children: [{ type: "text", text: "ok" }],
            },
          },
          "regular"
        )
      );
      expect(badContainer.querySelector("img")).toBeNull();
      unmountBad();
    }
  });
});
