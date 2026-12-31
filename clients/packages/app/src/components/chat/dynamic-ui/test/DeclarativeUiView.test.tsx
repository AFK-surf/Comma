import { act, fireEvent, render, screen, within } from "@testing-library/react";
import { installUiClock } from "@comma/ui/clock";
import { createVirtualUiClock, type VirtualUiClock } from "@comma/ui/clock/virtual";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import {
  cirHasExplicitMedium,
  evaluateWhen,
  tileParts,
  type DeclarativeUiPayload,
  type ViewNode,
  type ViewSize,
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
    expect(onRequest).toHaveBeenCalledWith(
      "Buy flour for 4 bagels",
      expect.any(String)
    );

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
    const { rerender } = render(drawAt(labeling, "small"));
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
    const { rerender } = render(drawAt(payload, "small"));
    const meter = screen.getByRole("progressbar");
    expect(meter.getAttribute("aria-valuenow")).toBe("5");
    expect(meter.getAttribute("aria-valuemax")).toBe("8");
    rerender(drawAt({ ...payload, view: { ...bar, valueText: "5 of 8" } }, "small"));
    expect(screen.getByText("5 of 8")).toBeTruthy();
    expect(screen.queryByRole("progressbar")).toBeNull();
  });

  it("draws every shared widget at every size", () => {
    const onError = vi.fn();
    for (const [name, payload] of Object.entries({ ...widgets, ...chatWidgets }))
      for (const size of ["small", "large", "expanded", "chat"] as const) {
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
    expect(onRequest).toHaveBeenCalledWith(
      "Saved\nchoice: a\nsure: 3",
      expect.any(String)
    );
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
        "small"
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
          "small"
        )
      );
      expect(badContainer.querySelector("img")).toBeNull();
      unmountBad();
    }
  });

  it("contracts wide tables in Small tiles by column priority while keeping all columns at Medium/Large", () => {
    const latencyPayload: DeclarativeUiPayload = {
      version: 5,
      summary: "Service latency",
      view: {
        type: "surface",
        title: "Service latency",
        children: [
          {
            type: "table",
            columns: ["Service", "Owner", "p95", "Errors"],
            rows: [
              ["checkout-api", "Kai", "182 ms", "0.02%"],
              ["search", "Mia", "96 ms", "0.11%"],
            ],
          },
        ],
      },
    };

    const smallView = render(drawAt(latencyPayload, "small"));
    const smallHeaders = Array.from(smallView.container.querySelectorAll("th")).map(
      (th) => th.textContent
    );
    expect(smallHeaders).toEqual(["Service", "p95"]);
    expect(smallView.queryByText("Owner")).toBeNull();
    expect(smallView.queryByText("Errors")).toBeNull();
    expect(smallView.getByText("182 ms")).toBeTruthy();
    smallView.unmount();

    for (const wideSize of ["medium", "large"] as const) {
      const wideView = render(drawAt(latencyPayload, wideSize));
      const wideHeaders = Array.from(wideView.container.querySelectorAll("th")).map(
        (th) => th.textContent
      );
      expect(wideHeaders).toEqual(["Service", "Owner", "p95", "Errors"]);
      wideView.unmount();
    }

    // Without a numeric column, prefer the first status/toned/badge column over secondary text.
    const statusPayload: DeclarativeUiPayload = {
      version: 5,
      summary: "Rollout status",
      view: {
        type: "surface",
        title: "Rollout status",
        children: [
          {
            type: "table",
            columns: ["Service", "Owner", "Region", "Status"],
            rows: [
              ["checkout-api", "Kai", "us-east", { text: "Degraded", tone: "warning" }],
              ["search", "Mia", "eu-west", { text: "Healthy", tone: "success" }],
            ],
          },
        ],
      },
    };
    const statusSmall = render(drawAt(statusPayload, "small"));
    expect(
      Array.from(statusSmall.container.querySelectorAll("th")).map(
        (th) => th.textContent
      )
    ).toEqual(["Service", "Status"]);
    expect(statusSmall.getByText("Degraded")).toBeTruthy();
    statusSmall.unmount();

    // All-text fallback keeps primary + first secondary column.
    const textOnlyPayload: DeclarativeUiPayload = {
      version: 5,
      summary: "Roster",
      view: {
        type: "surface",
        title: "Roster",
        children: [
          {
            type: "table",
            columns: ["Name", "Role", "Team"],
            rows: [["Lin", "Lead", "Core"]],
          },
        ],
      },
    };
    const textSmall = render(drawAt(textOnlyPayload, "small"));
    expect(
      Array.from(textSmall.container.querySelectorAll("th")).map((th) => th.textContent)
    ).toEqual(["Name", "Role"]);
    textSmall.unmount();
  });

  it("keeps legacy v5 regular/large, unconditional, Match, and explicit-medium cards non-empty across Small/Medium/Large/Expanded", () => {
    // 1. Legacy v5 card with $size=regular and $size=large|expanded (no explicit medium) + observedAt
    const legacyStars: DeclarativeUiPayload = {
      version: 5,
      summary: "design-dna stars",
      view: {
        type: "surface",
        title: "design-dna stars",
        observedAt: "2026-12-30T02:54:00Z",
        children: [
          {
            type: "metric",
            label: "GitHub Stars",
            value: "1,248",
            delta: { value: "+42", direction: "up", good: true },
            when: "$size=regular",
          },
          {
            type: "chart",
            chart: "line",
            labels: ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"],
            values: [1180, 1192, 1205, 1218, 1226, 1235, 1248],
            when: "$size=regular",
          },
          {
            type: "grid",
            cols: 2,
            when: "$size=large|expanded",
            children: [
              {
                type: "metric",
                label: "Stars",
                value: "1,248",
                delta: { value: "+42", direction: "up", good: true },
              },
              { type: "metric", label: "Forks", value: "184" },
            ],
          },
          {
            type: "table",
            when: "$size=large|expanded",
            columns: ["Metric", "7d", "30d"],
            rows: [
              ["Stars", "+42", "+168"],
              ["Forks", "+6", "+21"],
            ],
          },
        ],
      },
    };
    for (const sz of ["small", "medium"] as const) {
      const v = render(drawAt(legacyStars, sz));
      expect(v.getByText("1,248")).toBeTruthy();
      expect(v.container.querySelector("figure")).toBeTruthy();
      expect(v.queryByText("Forks")).toBeNull();
      v.unmount();
    }
    for (const sz of ["large", "expanded"] as const) {
      const v = render(drawAt(legacyStars, sz));
      expect(v.getByText("1,248")).toBeTruthy();
      expect(v.getAllByText("Forks").length).toBeGreaterThanOrEqual(2);
      expect(v.getByText("+168")).toBeTruthy();
      v.unmount();
    }

    // 2. Legacy v5 single-branch card (no when) renders at every size
    const noWhen: DeclarativeUiPayload = {
      version: 5,
      summary: "Uptime",
      view: {
        type: "surface",
        title: "Uptime",
        children: [{ type: "metric", value: "99.98%", label: "30d SLA" }],
      },
    };
    for (const sz of ["small", "medium", "large", "expanded"] as const) {
      const v = render(drawAt(noWhen, sz));
      expect(v.getByText("99.98%")).toBeTruthy();
      v.unmount();
    }

    // 3. Legacy CIR Match with only { regular, large } falls back cleanly at Medium and Expanded
    const legacyMatch = {
      version: 6 as const,
      format: "cir/1" as const,
      summary: "Legacy Match",
      clock: "none" as const,
      consts: [1],
      data: {},
      state: {},
      exprs: [],
      handlers: [],
      nodes: [
        { type: "Surface" as const, props: { title: "Legacy Match" }, children: [1] },
        { type: "Match" as const, cases: { regular: 2, large: 3 } },
        { type: "Metric" as const, props: { label: "Compact", value: "42" } },
        { type: "Metric" as const, props: { label: "Full", value: "420" } },
      ],
      root: 0,
    };
    for (const [sz, want] of [
      ["small", "42"],
      ["medium", "42"],
      ["large", "420"],
      ["expanded", "420"],
    ] as const) {
      const v = render(drawAt(legacyMatch as unknown as DeclarativeUiPayload, sz));
      expect(v.getByText(want)).toBeTruthy();
      v.unmount();
    }

    // 4. Explicit medium branch (v5 $size=medium and CIR Match.cases.medium) strictly hits medium
    const explicitMediumV5: DeclarativeUiPayload = {
      version: 5,
      summary: "Explicit Medium",
      view: {
        type: "surface",
        title: "Explicit Medium",
        children: [
          { type: "text", text: "SMALL-ONLY", when: "$size=regular" },
          { type: "text", text: "MEDIUM-CUSTOM", when: "$size=medium" },
          { type: "text", text: "LARGE-ONLY", when: "$size=large|expanded" },
        ],
      },
    };
    const emMed = render(drawAt(explicitMediumV5, "medium"));
    expect(emMed.getByText("MEDIUM-CUSTOM")).toBeTruthy();
    expect(emMed.queryByText("SMALL-ONLY")).toBeNull();
    expect(emMed.queryByText("LARGE-ONLY")).toBeNull();
    emMed.unmount();

    const explicitMediumCir = {
      ...legacyMatch,
      nodes: [
        { type: "Surface" as const, props: { title: "Explicit CIR" }, children: [1] },
        { type: "Match" as const, cases: { regular: 2, medium: 3, large: 4 } },
        { type: "Text" as const, props: { text: "CIR-SMALL" } },
        { type: "Text" as const, props: { text: "CIR-MEDIUM" } },
        { type: "Text" as const, props: { text: "CIR-LARGE" } },
      ],
    };
    const ecMed = render(
      drawAt(explicitMediumCir as unknown as DeclarativeUiPayload, "medium")
    );
    expect(ecMed.getByText("CIR-MEDIUM")).toBeTruthy();
    expect(ecMed.queryByText("CIR-SMALL")).toBeNull();
    expect(ecMed.queryByText("CIR-LARGE")).toBeNull();
    ecMed.unmount();
  });

  it("PR 3C R2: reachable explicit-medium detection, Match->Stack expansion, empty-Chart guard, date vs numeric table parity, and viewTree defaults", () => {
    // 1. Reachable-subtree explicit-medium detection: inline when / ref / const vs orphan exprs
    const inlineMediumCir = {
      version: 6 as const,
      format: "cir/1" as const,
      summary: "Inline medium",
      clock: "none" as const,
      consts: ["medium"],
      data: {},
      state: {},
      exprs: [["eq", ["env", "size"], ["const", 0]]],
      handlers: [],
      nodes: [
        { type: "Surface" as const, props: { title: "Inline" }, children: [1, 2] },
        {
          type: "Text" as const,
          when: ["eq", ["env", "size"], "regular"],
          props: { text: "REG-BRANCH" },
        },
        {
          type: "Text" as const,
          when: ["eq", ["env", "size"], "medium"],
          props: { text: "MED-INLINE" },
        },
      ],
      root: 0,
    };
    expect(cirHasExplicitMedium(inlineMediumCir as never)).toBe(true);
    const inMed = render(
      drawAt(inlineMediumCir as unknown as DeclarativeUiPayload, "medium")
    );
    expect(inMed.getByText("MED-INLINE")).toBeTruthy();
    expect(inMed.queryByText("REG-BRANCH")).toBeNull();
    inMed.unmount();

    const refConstMediumCir = {
      ...inlineMediumCir,
      nodes: [
        { type: "Surface" as const, props: { title: "RefConst" }, children: [1, 2] },
        {
          type: "Text" as const,
          when: ["eq", ["env", "size"], "regular"],
          props: { text: "REG-ONLY" },
        },
        {
          type: "Text" as const,
          when: ["ref", 0],
          props: { text: "MED-REF-CONST" },
        },
      ],
    };
    expect(cirHasExplicitMedium(refConstMediumCir as never)).toBe(true);

    // Unreferenced orphan exprs entry comparing against "medium" MUST NOT poison a legacy card
    const orphanExprCir = {
      version: 6 as const,
      format: "cir/1" as const,
      summary: "Orphan expr",
      clock: "none" as const,
      consts: [1],
      data: {},
      state: {},
      exprs: [["eq", ["env", "size"], "medium"]],
      handlers: [],
      nodes: [
        { type: "Surface" as const, props: { title: "Orphan" }, children: [1] },
        {
          type: "Text" as const,
          when: ["eq", ["env", "size"], "regular"],
          props: { text: "LEGACY-VISIBLE" },
        },
      ],
      root: 0,
    };
    expect(cirHasExplicitMedium(orphanExprCir as never)).toBe(false);
    const orphMed = render(
      drawAt(orphanExprCir as unknown as DeclarativeUiPayload, "medium")
    );
    expect(orphMed.getByText("LEGACY-VISIBLE")).toBeTruthy();
    orphMed.unmount();

    // 2. Date + numeric 3-col table with placeholder ("—") selects numeric Latency (not Date) & keeps right-align
    const dateLatencyPayload: DeclarativeUiPayload = {
      version: 5,
      summary: "Deploys",
      view: {
        type: "surface",
        title: "Deploys",
        children: [
          {
            type: "table",
            columns: ["Service", "Date", "Latency", "Note"],
            rows: [
              ["api", "2026-12-30", "182 ms", "7/7 passed"],
              ["web", "2026-12-29", "—", "10:00-10:30"],
            ],
          },
        ],
      },
    };
    const dlSmall = render(drawAt(dateLatencyPayload, "small"));
    const headers = Array.from(dlSmall.container.querySelectorAll("th"));
    expect(headers.map((th) => th.textContent)).toEqual(["Service", "Latency"]);
    expect(headers[1]!.className).toContain("text-right");
    dlSmall.unmount();

    // 3. Empty Chart next to Metric does NOT trigger Medium 2-col split
    const emptyChartCir = {
      version: 6 as const,
      format: "cir/1" as const,
      summary: "Empty Chart",
      clock: "none" as const,
      consts: [1],
      data: {},
      state: {},
      exprs: [],
      handlers: [],
      nodes: [
        { type: "Surface" as const, props: { title: "Weight" }, children: [1, 2] },
        { type: "Metric" as const, props: { value: "71.4", unit: "kg" } },
        {
          type: "Chart" as const,
          props: { chart: "line", labels: [], values: [] },
        },
      ],
      root: 0,
    };
    const ecEmpty = render(
      drawAt(emptyChartCir as unknown as DeclarativeUiPayload, "medium")
    );
    expect(ecEmpty.getByText("71.4")).toBeTruthy();
    expect(ecEmpty.container.querySelector(".max-w-\\[48\\%\\]")).toBeNull();
    ecEmpty.unmount();

    // 4. viewTree.ts evaluateWhen & tileParts default hasExplicitMedium = false
    expect(evaluateWhen("$size=regular", {}, "medium")).toBe(true);
    expect(evaluateWhen("$size=regular", {}, "medium", true)).toBe(false);
    const stackedNodes: ViewNode[] = [
      {
        type: "stack",
        when: "$size=regular",
        children: [{ type: "metric", value: "42" }],
      },
      {
        type: "stack",
        when: "$size=large|expanded",
        children: [{ type: "metric", value: "420" }],
      },
    ];
    expect(tileParts(stackedNodes, "medium")).toEqual([
      { type: "metric", value: "42" },
    ]);
    expect(tileParts(stackedNodes, "medium", true)).toEqual(stackedNodes);
  });

  it("PR 3C R3: Large/Expanded focus stability, strict expr-slot scanning & ref deref, narrow Small table floor, U+202F numeric, and empty chart title", () => {
    // 1. P1-1: Large <-> Expanded preserves Input DOM identity & focus across Match, Match->Stack, and hidden siblings;
    // typing first char in Large when a preceding sibling toggles `when` does NOT unmount or blur Input.
    const focusMatchStackCir = {
      version: 6 as const,
      format: "cir/1" as const,
      summary: "Focus Match Stack",
      clock: "none" as const,
      consts: [""],
      data: {},
      state: { draft: { type: "string" as const, init: "", persist: true } },
      exprs: [
        ["neq", ["state", "draft"], ""],
        ["env", "event"],
      ],
      handlers: [[["set", "draft", 1]]],
      nodes: [
        { type: "Surface" as const, props: { title: "Notes" }, children: [1] },
        { type: "Match" as const, cases: { regular: 2, large: 2 } },
        { type: "Stack" as const, children: [3, 4] },
        {
          type: "Text" as const,
          when: 0,
          props: { text: "Draft non-empty" },
        },
        {
          type: "Input" as const,
          props: {
            label: "Note",
            placeholder: "Type note",
            value: { $expr: ["state", "draft"] },
          },
          onChange: 0,
        },
      ],
      root: 0,
    };

    const focusView = render(
      drawAt(focusMatchStackCir as unknown as DeclarativeUiPayload, "large")
    );
    const inputBefore = focusView.getByPlaceholderText("Type note") as HTMLInputElement;
    inputBefore.focus();
    expect(document.activeElement).toBe(inputBefore);

    // Type first character in Large -> preceding Text toggles from hidden to visible, Input stays mounted & focused
    fireEvent.change(inputBefore, { target: { value: "a" } });
    expect(focusView.getByText("Draft non-empty")).toBeTruthy();
    const inputAfterType = focusView.getByPlaceholderText(
      "Type note"
    ) as HTMLInputElement;
    expect(inputAfterType).toBe(inputBefore);
    expect(document.activeElement).toBe(inputBefore);

    // Resize Large -> Expanded -> Large: Input stays mounted & focused across Match -> Stack
    focusView.rerender(
      drawAt(focusMatchStackCir as unknown as DeclarativeUiPayload, "expanded")
    );
    expect(focusView.getByPlaceholderText("Type note")).toBe(inputBefore);
    expect(document.activeElement).toBe(inputBefore);
    focusView.rerender(
      drawAt(focusMatchStackCir as unknown as DeclarativeUiPayload, "large")
    );
    expect(focusView.getByPlaceholderText("Type note")).toBe(inputBefore);
    expect(document.activeElement).toBe(inputBefore);
    focusView.unmount();

    // Direct Surface children with hidden sibling before Input in Large
    const directSiblingCir = {
      ...focusMatchStackCir,
      nodes: [
        { type: "Surface" as const, props: { title: "Direct" }, children: [1, 2] },
        { type: "Text" as const, when: 0, props: { text: "Visible now" } },
        {
          type: "Input" as const,
          props: {
            label: "Direct note",
            placeholder: "Direct input",
            value: { $expr: ["state", "draft"] },
          },
          onChange: 0,
        },
      ],
    };
    const directView = render(
      drawAt(directSiblingCir as unknown as DeclarativeUiPayload, "large")
    );
    const directInput = directView.getByPlaceholderText(
      "Direct input"
    ) as HTMLInputElement;
    directInput.focus();
    fireEvent.change(directInput, { target: { value: "x" } });
    expect(directView.getByText("Visible now")).toBeTruthy();
    expect(directView.getByPlaceholderText("Direct input")).toBe(directInput);
    expect(document.activeElement).toBe(directInput);
    directView.rerender(
      drawAt(directSiblingCir as unknown as DeclarativeUiPayload, "expanded")
    );
    expect(directView.getByPlaceholderText("Direct input")).toBe(directInput);
    expect(document.activeElement).toBe(directInput);
    directView.unmount();

    // 2. P1-2: Never chase `["const", 0]` or bare numeric literals `["eq", 0, 0]` into orphan `exprs[0]`;
    // deref `["ref", id]` -> `["const", 0]` and `["ref", id]` -> `["env", "size"]` identically in scan & eval.
    const orphanWithConstZero = {
      version: 6 as const,
      format: "cir/1" as const,
      summary: "Const zero",
      clock: "none" as const,
      consts: ["regular"],
      data: {},
      state: {},
      exprs: [["eq", ["env", "size"], "medium"]],
      handlers: [],
      nodes: [
        { type: "Surface" as const, props: { title: "Const0" }, children: [1, 2] },
        {
          type: "Text" as const,
          when: ["eq", ["env", "size"], ["const", 0]],
          props: { text: "CONST-REG-VISIBLE" },
        },
        {
          type: "Text" as const,
          when: ["eq", 0, 0],
          props: { text: "NUM-ZERO-VISIBLE" },
        },
      ],
      root: 0,
    };
    expect(cirHasExplicitMedium(orphanWithConstZero as never)).toBe(false);
    const czView = render(
      drawAt(orphanWithConstZero as unknown as DeclarativeUiPayload, "medium")
    );
    expect(czView.getByText("CONST-REG-VISIBLE")).toBeTruthy();
    expect(czView.getByText("NUM-ZERO-VISIBLE")).toBeTruthy();
    czView.unmount();

    const refToConstMedium = {
      version: 6 as const,
      format: "cir/1" as const,
      summary: "Ref const medium",
      clock: "none" as const,
      consts: ["medium"],
      data: {},
      state: {},
      exprs: [["const", 0]],
      handlers: [],
      nodes: [
        { type: "Surface" as const, props: { title: "RefConstMed" }, children: [1, 2] },
        {
          type: "Text" as const,
          when: ["eq", ["env", "size"], "regular"],
          props: { text: "REG-HIDDEN" },
        },
        {
          type: "Text" as const,
          when: ["eq", ["env", "size"], ["ref", 0]],
          props: { text: "REF-CONST-MED" },
        },
      ],
      root: 0,
    };
    expect(cirHasExplicitMedium(refToConstMedium as never)).toBe(true);
    const rcmView = render(
      drawAt(refToConstMedium as unknown as DeclarativeUiPayload, "medium")
    );
    expect(rcmView.getByText("REF-CONST-MED")).toBeTruthy();
    expect(rcmView.queryByText("REG-HIDDEN")).toBeNull();
    rcmView.unmount();

    const refEnvSizeLegacy = {
      version: 6 as const,
      format: "cir/1" as const,
      summary: "Ref env size",
      clock: "none" as const,
      consts: ["regular"],
      data: {},
      state: {},
      exprs: [["env", "size"]],
      handlers: [],
      nodes: [
        { type: "Surface" as const, props: { title: "RefEnv" }, children: [1] },
        {
          type: "Text" as const,
          when: ["eq", ["ref", 0], ["const", 0]],
          props: { text: "REF-ENV-LEGACY-OK" },
        },
      ],
      root: 0,
    };
    expect(cirHasExplicitMedium(refEnvSizeLegacy as never)).toBe(false);
    const relView = render(
      drawAt(refEnvSizeLegacy as unknown as DeclarativeUiPayload, "medium")
    );
    expect(relView.getByText("REF-ENV-LEGACY-OK")).toBeTruthy();
    relView.unmount();

    // 3. P1-3: Narrow Small 2-col Grid removes hardcoded 40px secondary floor so col 0 keeps >= 28px
    const narrowGridTable: DeclarativeUiPayload = {
      version: 5,
      summary: "Narrow",
      view: {
        type: "surface",
        title: "Narrow",
        children: [
          {
            type: "grid",
            cols: 2,
            children: [
              {
                type: "table",
                columns: ["Svc", "p95"],
                rows: [["checkout-api", "1234567890 ms"]],
              },
              { type: "metric", value: "99%" },
            ],
          },
        ],
      },
    };
    const ngView = render(drawAt(narrowGridTable, "small"));
    const secHeadSpan = ngView.container.querySelector(
      "th:nth-child(2) > span"
    ) as HTMLElement | null;
    expect(secHeadSpan).toBeTruthy();
    expect(parseFloat(secHeadSpan!.style.maxWidth)).toBeLessThan(40);
    ngView.unmount();

    // 4. P2-1: U+202F narrow no-break space numeric parity (and tab rejected)
    const nbspTable: DeclarativeUiPayload = {
      version: 5,
      summary: "NBSP",
      view: {
        type: "surface",
        title: "NBSP",
        children: [
          {
            type: "table",
            columns: ["Svc", "BadTab", "Latency"],
            rows: [["api", "1\t200 ms", "1\u202F200 ms"]],
          },
        ],
      },
    };
    const nbspView = render(drawAt(nbspTable, "small"));
    expect(
      Array.from(nbspView.container.querySelectorAll("th")).map((th) => th.textContent)
    ).toEqual(["Svc", "Latency"]);
    nbspView.unmount();

    // 5. P2-2: Chart with empty evaluated title `""` uses 24px floor (not 54px)
    const emptyTitleChartCir = {
      version: 6 as const,
      format: "cir/1" as const,
      summary: "Empty title chart",
      clock: "none" as const,
      consts: [""],
      data: {},
      state: {},
      exprs: [["const", 0]],
      handlers: [],
      nodes: [
        { type: "Surface" as const, props: { title: "EmptyTitle" }, children: [1, 2] },
        { type: "Text" as const, props: { role: "label", text: "Trend" } },
        {
          type: "Chart" as const,
          props: {
            chart: "line",
            title: { $expr: 0 },
            labels: ["Mon", "Tue", "Wed"],
            values: [1, 2, 3],
          },
        },
      ],
      root: 0,
    };
    const etView = render(
      drawAt(emptyTitleChartCir as unknown as DeclarativeUiPayload, "small")
    );
    const fig = etView.container.querySelector("figure") as HTMLElement;
    expect(fig.style.minHeight).toBe("24px");
    // Group wrapper minHeight: SUB_LINE (18) + GAP_PX.xs (4) + 24 = 46px (not 76px)
    expect((fig.parentElement as HTMLElement).style.minHeight).toBe("46px");
    etView.unmount();
  });

  it("renders refresh action buttons only when onRefresh is wired and invokes onRefresh without drafting chat", async () => {
    const starter: DeclarativeUiPayload = {
      version: 5,
      summary: "GitHub starter",
      view: {
        type: "surface",
        title: "GitHub",
        children: [
          { type: "text", text: "Tap Update now" },
          {
            type: "button",
            label: "Update now",
            variant: "secondary",
            action: { refresh: true },
          },
        ],
      },
    };

    const onRequest = vi.fn();
    const onRefresh = vi.fn();

    // Without onRefresh (e.g. chat surface), refresh button is omitted
    const hiddenView = render(
      <DeclarativeUiView
        payload={starter}
        size="chat"
        locale="en"
        onSaveState={() => {}}
        onRequest={onRequest}
        onOpenLink={() => {}}
        onError={() => {}}
      />
    );
    expect(hiddenView.queryByRole("button", { name: "Update now" })).toBeNull();
    hiddenView.unmount();

    // With onRefresh (Home tile / expanded panel), clicking triggers onRefresh only
    const shownView = render(
      <DeclarativeUiView
        payload={starter}
        size="large"
        locale="en"
        onSaveState={() => {}}
        onRequest={onRequest}
        onOpenLink={() => {}}
        onError={() => {}}
        onRefresh={onRefresh}
      />
    );
    const btn = shownView.getByRole("button", { name: "Update now" });
    fireEvent.click(btn);
    expect(onRefresh).toHaveBeenCalledTimes(1);
    expect(onRequest).not.toHaveBeenCalled();
    shownView.unmount();
  });

  it("auto-folds narrow 4-col pure-Metric Grid to 2x2, caps Small Grids to 2 cols, and never applies text-ellipsis to figures", () => {
    const fourCol: DeclarativeUiPayload = {
      version: 5,
      summary: "Revenue Breakdown",
      view: {
        type: "surface",
        title: "Revenue Breakdown",
        children: [
          {
            type: "grid",
            cols: 4,
            children: [
              { type: "metric", label: "Gross", value: "$123,456.78" },
              { type: "metric", label: "ARR", value: "$1,234,567" },
              { type: "metric", label: "Refunds", value: "-$42,890" },
              { type: "metric", label: "Net MRR", value: "$98,765" },
            ],
          },
        ],
      },
    };

    const largeView = render(
      <DeclarativeUiView
        payload={fourCol}
        size="large"
        locale="en"
        onSaveState={() => {}}
        onRequest={() => {}}
        onOpenLink={() => {}}
        onError={() => {}}
      />
    );
    const gridEl = largeView.container.querySelector(
      "[style*='grid-template-columns']"
    ) as HTMLElement | null;
    expect(gridEl?.style.gridTemplateColumns).toBe("repeat(2, minmax(0, 1fr))");
    expect(largeView.getByText("$123,456.78")).toBeTruthy();
    expect(largeView.getByText("$1,234,567")).toBeTruthy();
    largeView.unmount();

    const smallView = render(
      <DeclarativeUiView
        payload={{
          version: 5,
          summary: "Daily Sales",
          view: {
            type: "surface",
            title: "Daily Sales",
            children: [
              {
                type: "grid",
                cols: 3,
                children: [
                  { type: "metric", label: "Orders", value: 12580 },
                  { type: "metric", label: "Revenue", value: 2280, unit: "$" },
                  { type: "metric", label: "Conv", value: "18.4%" },
                ],
              },
            ],
          },
        }}
        size="small"
        locale="en"
        onSaveState={() => {}}
        onRequest={() => {}}
        onOpenLink={() => {}}
        onError={() => {}}
      />
    );
    const smallGrid = smallView.container.querySelector(
      "[style*='grid-template-columns']"
    ) as HTMLElement | null;
    expect(smallGrid?.style.gridTemplateColumns).toBe("repeat(2, minmax(0, 1fr))");
    smallView.unmount();
  });

  it("computeVisibleBudget deterministically budgets groups, strips trailing dividers, and counts hidden items", async () => {
    const { computeVisibleBudget } = await import("../DeclarativeUiView");
    const plan = computeVisibleBudget(
      [60, 1, 90, 1, 90],
      [false, true, false, true, false],
      210,
      12,
      20
    );
    expect(plan.keptFlags).toEqual([true, true, true, false, false]);
    expect(plan.hiddenCount).toBe(1);
    const fitsAll = computeVisibleBudget(
      [60, 1, 80, 1],
      [false, true, false, true],
      260,
      12,
      20
    );
    expect(fitsAll.keptFlags).toEqual([true, true, true, false]);
    expect(fitsAll.hiddenCount).toBe(0);
  });
});
