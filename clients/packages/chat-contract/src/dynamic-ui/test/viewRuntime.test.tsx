import { afterEach, describe, expect, it, vi } from "vitest";
import chatWidgets from "../../../../../shared/chat-widgets.json";
import homeWidgets from "../../../../../shared/home-widgets.json";
import { cardIconDefaults } from "../cardIconDefaults";
import { cardEngine } from "../cards";
import { dynamicUiLevel } from "../level";
import { runtimeBootstrap } from "../runtime";
import { viewDrawing } from "../viewDraw";
import { viewLogos } from "../viewLogos";

// The frame runtime draws every declarative view on iOS and Android
// (PhoneDynamicUIView.swift, DynamicUiSheet.kt). These tests start it in this
// page as a host does, with a view payload, and read what it draws.

type Sent = { type: string; reason?: string; value?: unknown };

const disposers: Array<() => void> = [];

afterEach(() => {
  while (disposers.length) disposers.pop()?.();
  document.body.replaceChildren();
});

const start = (
  view: Record<string, unknown>,
  options: {
    state?: Record<string, unknown>;
    copy?: Record<string, string>;
    picture?: boolean;
    program?: { html: string; script: string };
  } = {}
) => {
  const sent: Sent[] = [];
  const dispose = runtimeBootstrap("", cardEngine, dynamicUiLevel, viewDrawing);
  disposers.push(dispose);
  const port = Object.assign(new EventTarget(), {
    postMessage: (message: Sent) => sent.push(message),
    start: () => {},
  });
  const init = new Event("message");
  Object.defineProperties(init, {
    source: { value: window },
    ports: { value: [port] },
    data: {
      value: {
        type: "comma-ui:init",
        payload: {
          version: 4,
          view,
          state: options.state ?? {},
          summary: "s",
          ...options.program,
        },
        state: {},
        theme: { scheme: "light" },
        locale: "en-US",
        timeZone: "UTC",
        copy: options.copy ?? {},
        icons: cardIconDefaults,
        logos: viewLogos,
        ...(options.picture ? { picture: true } : {}),
      },
    },
  });
  window.dispatchEvent(init);
  return { port, sent, root: document.querySelector(".wc-root")!, dispose };
};

const dispatchCancelableLinkEvents = () => {
  const link = document.createElement("a");
  link.href = "https://mail.example.com/1";
  link.textContent = "Mail";
  document.body.append(link);
  const click = new MouseEvent("click", { bubbles: true, cancelable: true });
  link.dispatchEvent(click);
  const contextmenu = new MouseEvent("contextmenu", {
    bubbles: true,
    cancelable: true,
  });
  link.dispatchEvent(contextmenu);
  return {
    clickPrevented: click.defaultPrevented,
    contextmenuPrevented: contextmenu.defaultPrevented,
  };
};

describe("the frame runtime's declarative views", () => {
  it("labels each table cell with its column for the phone's stacked rows", () => {
    // Under 420 px the header row is hidden and each cell shows its column
    // from data-comma-label: without it a phone showed no column names.
    const { sent, root } = start({
      type: "table",
      columns: ["Store", "Price"],
      rows: [
        ["Shibuya", "$12.50"],
        [{ text: "Ginza", badge: "New", tone: "success" }, "$14.00"],
      ],
    });
    expect(sent.find((m) => m.type === "error")).toBeUndefined();
    const cells = [...root.querySelectorAll("td")];
    expect(cells.map((c) => c.dataset.commaLabel)).toEqual([
      "Store",
      "Price",
      "Store",
      "Price",
    ]);
    // A column of figures lines up on the right; a cell keeps its badge and tone.
    expect(cells[1]!.style.textAlign).toBe("right");
    expect(cells[2]!.querySelector(".badge")?.textContent).toBe("New");
    expect(cells[2]!.querySelector(".success")?.textContent).toBe("Ginza");
  });

  it("shows a surface's observation time and its badge in its tone", () => {
    const { root } = start({
      type: "surface",
      title: "Rates",
      badge: "Live",
      tone: "warning",
      source: "ECB",
      observedAt: "2026-12-19T09:30:00Z",
      children: [{ type: "text", text: "Hi" }],
    });
    expect(root.querySelector("time")?.textContent).toContain("Dec 19");
    expect(root.querySelector(".badge.warning")?.textContent).toBe("Live");
  });

  it("draws a chart from a floor under values close together, its title and unit", () => {
    const { root } = start({
      type: "chart",
      chart: "bar",
      title: "Speed by km",
      unit: "km/h",
      labels: ["1", "2", "3", "4", "5"],
      values: [11.9, 12.1, 12.2, 12, 12.8],
    });
    expect(root.querySelector("figcaption")?.textContent).toContain("Speed by km");
    expect(root.querySelector("figcaption")?.textContent).toContain("km/h");
    const heights = [...root.querySelectorAll<HTMLElement>(".dv-bar")].map((bar) =>
      Number(/max\(([\d.]+)%/.exec(bar.style.height)?.[1])
    );
    // From nought the five bars stood as equal blocks; the least is now under
    // half the most's height, and only the peak is solid.
    expect(heights[0]! * 2).toBeLessThan(heights[4]!);
    expect(root.querySelectorAll(".dv-bar:not(.dv-bar-quiet)")).toHaveLength(1);
  });

  it("draws every shared card, each drawing with the words that say it", () => {
    for (const [name, card] of Object.entries({ ...chatWidgets, ...homeWidgets })) {
      const { sent, root, dispose } = start(card.view, {
        state: "state" in card ? card.state : {},
      });
      expect(
        sent.find((m) => m.type === "error"),
        name
      ).toBeUndefined();
      expect(root.textContent, name).toContain(card.view.title);
      dispose();
      document.body.replaceChildren();
    }
  });

  it("says a gauge's value and a metric's figure anew when their state changes", () => {
    const { root } = start(
      {
        type: "surface",
        children: [
          { type: "gauge", value: "{done}", max: 120, label: "of 120" },
          { type: "metric", label: "Paid", value: "{done * 1000}", unit: "$" },
          {
            type: "progress",
            value: "{done}",
            max: 120,
            steps: 4,
            valueText: "{done}",
          },
          { type: "button", label: "Add", action: { inc: "done", by: 30 } },
        ],
      },
      { state: { done: 30 } }
    );
    expect(root.textContent).toContain("25%");
    expect(root.textContent).toContain("$30000");
    [...root.querySelectorAll("button")].at(-1)!.click();
    expect(root.textContent).toContain("50%");
    expect(root.textContent).toContain("$60000");
    expect(root.textContent).not.toContain("25%");
  });

  it("sets a chart's degrees on its figures, not beside its title", () => {
    const { root } = start({
      type: "chart",
      chart: "line",
      unit: "°",
      labels: ["15:00", "18:00", "21:00"],
      values: [12, 9, 6],
    });
    expect(root.querySelector("figcaption")).toBeNull();
    expect(root.querySelector("figure")?.textContent).toContain("6°");
  });

  it("sets a chart's money and thousands as they are read", () => {
    const { root } = start({
      type: "chart",
      chart: "line",
      labels: ["1", "2", "3"],
      unit: "$",
      values: [1000, 90000, 156278],
    });
    expect(root.textContent).toContain("$156,278");
    expect(root.textContent).toContain("$100,000");
    // (the sign stands on every figure, so no unit stands alone)
    expect(root.querySelector("figcaption")).toBeNull();
  });

  it("tells a host that keeps a picture when the drawing has settled, and no other host", async () => {
    const view = { type: "text", text: "Hi" };
    const live = start(view);
    const pictured = start(view, { picture: true });
    await vi.waitFor(() =>
      expect(pictured.sent.map((m) => m.type)).toEqual(["height", "ready", "settled"])
    );
    expect(live.sent.map((m) => m.type)).toEqual(["height", "ready"]);
  });

  it("runs no program for a picture", () => {
    const program = { html: "<p>Timer</p>", script: "run()" };
    const { sent } = start({}, { picture: true, program });
    expect(sent).toEqual([{ type: "error", reason: "UI has no picture" }]);
  });

  it("marks only a line's latest point", () => {
    const { root } = start({
      type: "chart",
      chart: "line",
      labels: ["a", "b", "c"],
      values: [1, 3, 2],
    });
    expect(root.querySelectorAll("svg.dv-line path")).toHaveLength(2);
    expect(root.querySelectorAll(".dv-dot")).toHaveLength(1);
    expect(root.querySelector(".dv-mark")?.textContent).toBe("2");
  });

  it("reads a hyphen in {expr} as minus and keeps no hyphenated state key", () => {
    const { root } = start(
      { type: "text", text: "{a-b} and {a_b}" },
      { state: { a: 5, b: 2, "a-b": 9, a_b: 7 } }
    );
    expect(root.textContent).toBe("3 and 7");
  });

  it("keeps a timeline's ticks on its rules and draws no label column without labels", () => {
    const { root } = start({
      type: "range_bar",
      min: 0,
      max: 24,
      ticks: ["00", "12", "24"],
      ranges: [{ start: 9, end: 18 }],
    });
    expect(root.querySelector(".dv-lanes.dv-unlabelled")).not.toBeNull();
    const rules = [...root.querySelectorAll<HTMLElement>(".dv-rule")].map(
      (r) => r.style.left
    );
    const ticks = [...root.querySelectorAll<HTMLElement>(".dv-ticks > small")].map(
      (t) => t.style.left
    );
    expect(ticks).toEqual(rules);
  });

  it("shows the diff legend in the host's words", () => {
    const { root, port } = start(
      {
        type: "diff",
        segments: [
          { kind: "del", text: "a" },
          { kind: "add", text: "b" },
        ],
      },
      { copy: { diffRemoved: "删除", diffAdded: "新增" } }
    );
    const legend = root.querySelector(".dv-legend")!;
    expect(legend.textContent).toBe("删除新增");
    port.dispatchEvent(
      new MessageEvent("message", {
        data: {
          type: "locale",
          locale: "en",
          copy: { diffRemoved: "Removed", diffAdded: "Added" },
        },
      })
    );
    expect(legend.textContent).toBe("RemovedAdded");
  });

  it("fails a view whose drawing grows past the node budget", () => {
    // Each svg node counts once in the view's 500, but draws its shapes:
    // 90 drawings of 64 shapes would be thousands of elements.
    const svg = {
      type: "svg",
      viewBox: "0 0 10 10",
      shapes: Array.from({ length: 64 }, () => ({
        type: "circle",
        cx: 1,
        cy: 1,
        r: 1,
      })),
    };
    const { sent, root } = start({
      type: "stack",
      children: Array.from({ length: 90 }, () => svg),
    });
    expect(sent.find((m) => m.type === "error")?.reason).toBe(
      "UI tree exceeds its node budget"
    );
    expect(root?.childElementCount ?? 0).toBe(0);
  });

  it("renders all bar category labels with tooltips and multi-digit y ticks", () => {
    const labels = [
      "Registration",
      "Workspace created",
      "Download click",
      "Website app click",
      "Desktop launch",
      "Task created",
      "Client opened",
    ];
    const { sent, root } = start({
      type: "chart",
      chart: "bar",
      title: "Seven project-wide events · daily comparison",
      labels,
      series: [
        { name: "December 20", values: [25, 22, 10, 11, 20, 205, 72] },
        { name: "December 19", values: [19, 14, 9, 15, 32, 204, 225] },
      ],
    });
    expect(sent.find((m) => m.type === "error")).toBeUndefined();
    expect(root.textContent).toContain("200");
    expect(root.textContent).toContain("100");
    const titled = [...root.querySelectorAll<HTMLElement>("span[title]")].map(
      (el) => el.title
    );
    expect(titled).toEqual(labels);
  });

  it("samples dense line chart x labels and keeps the latest point labelled", () => {
    const labels = Array.from({ length: 10 }, (_, i) => `Category Label ${i + 1}`);
    const { root } = start({
      type: "chart",
      chart: "line",
      labels,
      values: [10, 20, 30, 40, 50, 60, 70, 80, 90, 100],
    });
    const titled = [...root.querySelectorAll<HTMLElement>("span[title]")].map(
      (el) => el.title
    );
    expect(titled).toContain("Category Label 10");
    expect(titled.length).toBeGreaterThan(0);
    expect(titled.length).toBeLessThanOrEqual(4);
  });

  it("draws a Home widget as a chat message shows it, its rows pressable", () => {
    const { sent, root } = start(
      {
        type: "surface",
        icon: "github",
        title: "Invar",
        children: [
          { type: "text", text: "Tile only", when: "$size=regular" },
          { type: "text", text: "Updated 16 min ago", emphasis: ["16 min ago"] },
          {
            type: "inset",
            when: "$size!=regular|large",
            children: [
              {
                type: "list",
                items: [
                  { title: "Fix margins", tone: "success", meta: "1d" },
                  { title: "Large tile row", when: "$size=large" },
                  { title: "Ask about it", action: { request: "Explain\n{$state}" } },
                ],
              },
            ],
          },
          { type: "button", label: "Open", action: { expand: true } },
        ],
      },
      { state: { branch: "main" } }
    );
    expect(root.textContent).toContain("Updated 16 min ago");
    expect(root.querySelector("strong")!.textContent).toBe("16 min ago");
    const shown = (text: string) =>
      [...root.querySelectorAll("*")].some(
        (node) => node.textContent === text && !node.closest("[hidden]")
      );
    const rows = [...root.querySelectorAll("li")]
      .filter((li) => !li.hidden)
      .map((li) => li.textContent);
    expect(rows).toEqual(["Fix margins1d", "Ask about it"]);
    expect(shown("Tile only")).toBe(false);
    expect(shown("Open")).toBe(false);
    root.querySelector<HTMLButtonElement>("li button")!.click();
    expect(sent.find((message) => message.type === "request")).toMatchObject({
      value: "Explain\nbranch: main",
    });
  });

  it("draws where a thing stands, its people and its service, each read out", () => {
    const { root } = start({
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
    });
    const said = [...root.querySelectorAll('[role="img"]')].map((node) =>
      node.getAttribute("aria-label")
    );
    expect(said).toEqual([
      "In progress",
      "Mei, Sam",
      "Done",
      "Lin, Mei, Sam, Ana",
      "Failed",
      "Lin Chen",
    ]);
    const [, icons, notes] = root.querySelectorAll("li");
    expect(icons!.querySelector("svg")).not.toBeNull();
    expect(icons!.textContent).toBe("IconsLM+2");
    expect(notes!.textContent).toBe("LCNotes");
  });

  it("gives a person the same face as every other client", () => {
    // (DeclarativeUiView.test.tsx holds the same ones)
    for (const [name, initials, tint] of [
      ["Lin", "L", "teal-600"],
      ["Mei Chen", "MC", "teal-600"],
      ["左 小明", "左", "pink-500"],
      ["🙂 Sam", "🙂S", "indigo-500"],
      ["élodie b", "ÉB", "rose-500"],
    ] as const) {
      const { root, dispose } = start({
        type: "list",
        items: [{ title: "Row", people: [name] }],
      });
      const face = root.querySelector<HTMLElement>("li [style]")!;
      expect(face.textContent, name).toBe(initials);
      expect(face.getAttribute("style"), name).toContain(`--color-${tint})`);
      dispose();
      document.body.replaceChildren();
    }
  });

  it("lays a grid out by the parts its state shows", () => {
    const { root } = start(
      {
        type: "surface",
        children: [
          {
            type: "grid",
            cols: 2,
            children: [
              { type: "metric", label: "First", value: "41" },
              { type: "metric", label: "Long", value: "1,234,567,890,123", when: "on" },
            ],
          },
          { type: "button", label: "Show", action: { toggle: "on" } },
        ],
      },
      { state: { on: false } }
    );
    const size = () =>
      [...root.querySelectorAll<HTMLElement>("*")].find(
        (node) => node.textContent === "41" && node.dataset.type
      )?.dataset.type;
    const alone = size();
    expect(alone).toBeTruthy();
    root.querySelector("button")!.click();
    expect(size()).not.toBe(alone);
  });

  it("shows no choice as made while its key is empty", () => {
    const { root } = start(
      {
        type: "segmented",
        bind: "choice",
        options: [
          { value: "a", label: "A" },
          { value: "b", label: "B" },
        ],
      },
      { state: { choice: "" } }
    );
    const checked = () =>
      [...root.querySelectorAll('[role="radio"][aria-checked="true"]')].map(
        (option) => option.textContent
      );
    expect(checked()).toEqual([]);
    root.querySelectorAll<HTMLButtonElement>('[role="radio"]')[1]!.click();
    expect(checked()).toEqual(["B"]);
  });

  it("reports a newer runtime requirement before validating future payload fields", () => {
    const sent: Sent[] = [];
    disposers.push(runtimeBootstrap("", cardEngine, dynamicUiLevel, viewDrawing));
    const port = {
      postMessage: (message: Sent) => sent.push(message),
      addEventListener: () => {},
      start: () => {},
    };
    const init = new Event("message");
    Object.defineProperties(init, {
      source: { value: window },
      ports: { value: [port] },
      data: {
        value: {
          type: "comma-ui:init",
          payload: {
            version: dynamicUiLevel + 1,
            futureTree: { type: "x" },
            summary: "s",
          },
          state: {},
          theme: { scheme: "light" },
          locale: "en-US",
          timeZone: "UTC",
          copy: {},
        },
      },
    });
    window.dispatchEvent(init);
    expect(sent.find((m) => m.type === "error")?.reason).toBe(
      "UI needs a newer runtime"
    );
  });

  it("stops intercepting document link clicks and context menus after dispose", () => {
    const { sent, dispose } = start({ type: "text", text: "Hi" });
    expect(sent.find((m) => m.type === "error")).toBeUndefined();
    expect(dispatchCancelableLinkEvents()).toEqual({
      clickPrevented: true,
      contextmenuPrevented: true,
    });
    dispose();
    expect(sent.find((m) => m.type === "error")).toBeUndefined();
    expect(dispatchCancelableLinkEvents()).toEqual({
      clickPrevented: false,
      contextmenuPrevented: false,
    });
  });

  it("stops intercepting document link clicks and context menus after version-gate stop", () => {
    const sent: Sent[] = [];
    disposers.push(runtimeBootstrap("", cardEngine, dynamicUiLevel, viewDrawing));
    const port = {
      postMessage: (message: Sent) => sent.push(message),
      addEventListener: () => {},
      start: () => {},
    };
    const init = new Event("message");
    Object.defineProperties(init, {
      source: { value: window },
      ports: { value: [port] },
      data: {
        value: {
          type: "comma-ui:init",
          payload: {
            version: dynamicUiLevel + 1,
            futureTree: { type: "x" },
            summary: "s",
          },
          state: {},
          theme: { scheme: "light" },
          locale: "en-US",
          timeZone: "UTC",
          copy: {},
        },
      },
    });
    window.dispatchEvent(init);
    expect(sent.find((m) => m.type === "error")?.reason).toBe(
      "UI needs a newer runtime"
    );
    expect(dispatchCancelableLinkEvents()).toEqual({
      clickPrevented: false,
      contextmenuPrevented: false,
    });
  });
});
