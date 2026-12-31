import { act } from "react";
import "@comma/ui/styles.css";
import "@comma/app/styles.css";
import type {
  CirPayload,
  DeclarativeUiPayload,
  ViewNode,
} from "@comma/chat-contract/dynamic-ui-view";
import { initializeCommaI18n } from "@comma/i18n";
import { CommaI18nProvider } from "@comma/i18n/react";
import { cleanup, render } from "@comma/test-utils/render";
import { uiClock } from "@comma/ui/clock";
import type { CSSProperties } from "react";
import { afterEach, describe, expect, it } from "vitest";
import { page, userEvent } from "vitest/browser";
import homeWidgets from "../../../../../../../shared/home-widgets.json";
import { DeclarativeUiView } from "../DeclarativeUiView";

afterEach(cleanup);

const nextFrame = () => new Promise<void>((resolve) => uiClock.frame(() => resolve()));

const waitUntil = async (pred: () => boolean, maxFrames = 90): Promise<void> => {
  for (let i = 0; i < maxFrames && !pred(); i++) {
    await act(nextFrame);
  }
};

const locale = initializeCommaI18n(["en"]);

const makeCir = (nodes: unknown[]) =>
  ({
    version: 6,
    format: "cir/1",
    summary: "s",
    clock: "none",
    consts: [1],
    data: {},
    state: {},
    exprs: [],
    handlers: [],
    nodes,
    root: 0,
  }) as never;

const headed = (children: number[]) => ({
  type: "Surface",
  props: { title: "Head" },
  children,
});
const rowOf = (title: string, props: object = {}) => ({
  type: "Item",
  props: { title, ...props },
});
const leftOf = (title: string) =>
  page.getByText(title, { exact: true }).element().getBoundingClientRect().left;

const makeItems = (n: number, sub: (i: number) => boolean) =>
  Array.from({ length: n }, (_, i) => ({
    type: "Item",
    props: {
      title: `R${i + 1}`,
      ...(sub(i) ? { subtitle: `s${i + 1}` } : {}),
    },
  }));

const idRange = (a: number, n: number) => Array.from({ length: n }, (_, i) => a + i);

const metric = (label: string) => ({
  type: "Metric",
  props: { label, value: 1, caption: "c" },
});

function renderChart(payload: DeclarativeUiPayload, widthPx = 520) {
  return render(
    <CommaI18nProvider locale={locale}>
      <div style={{ width: `${widthPx}px` }}>
        <DeclarativeUiView
          payload={payload}
          locale="en"
          onSaveState={() => {}}
          onRequest={() => {}}
          onOpenLink={() => {}}
          onError={() => {}}
        />
      </div>
    </CommaI18nProvider>
  );
}

function trafficTable(name: string): ViewNode {
  return {
    type: "table",
    columns: [name, "Visitors", "Pageviews"],
    rows: [
      ["/a-long-enough-page-path", 48, 71],
      ["/pricing", 12, 19],
    ],
  };
}

/** The height of an element's words as laid out, however many lines they take. */
function inkHeight(el: HTMLElement) {
  const range = document.createRange();
  range.selectNodeContents(el);
  return range.getBoundingClientRect().height;
}

describe("DeclarativeUiView chart axis layout (real browser)", () => {
  it("keeps multi-digit y ticks on one line and prevents overlap across 7 bar labels", async () => {
    await page.viewport(640, 500);
    const labels = [
      "Registration",
      "Workspace created",
      "Download click",
      "Website app click",
      "Desktop launch",
      "Task created",
      "Client opened",
    ];
    const { container } = renderChart({
      version: 4,
      summary: "Seven events",
      view: {
        type: "surface",
        children: [
          {
            type: "chart",
            chart: "bar",
            title: "Seven project-wide events · daily comparison",
            labels,
            series: [
              { name: "December 20", values: [25, 22, 10, 11, 20, 205, 72] },
              { name: "December 19", values: [19, 14, 9, 15, 32, 204, 225] },
            ],
          },
        ],
      },
    });

    // Visible y-axis ticks "200" and "100" must stay single-line (not wrapped into 20/0).
    for (const tickText of ["200", "100", "0"]) {
      const visible = [...container.querySelectorAll<HTMLElement>("span")].find(
        (el) =>
          el.textContent === tickText &&
          el.getAttribute("aria-hidden") !== "true" &&
          el.getBoundingClientRect().height > 0
      );
      expect(visible).toBeDefined();
      const rect = visible!.getBoundingClientRect();
      expect(rect.height).toBeLessThan(20);
      expect(rect.width).toBeGreaterThan(5);
    }

    // All 7 bar x-axis labels must be ordered left-to-right with zero horizontal overlap.
    const rects = labels.map((label) => {
      const el = container.querySelector<HTMLElement>(`span[title="${label}"]`);
      expect(el).not.toBeNull();
      return el!.getBoundingClientRect();
    });
    for (let i = 0; i < rects.length - 1; i++) {
      expect(rects[i]!.right).toBeLessThanOrEqual(rects[i + 1]!.left + 0.5);
    }
    // Single-word "Registration" stays on one line (ellipsized rather than breaking mid-word).
    expect(rects[0]!.height).toBeLessThan(20);
  });

  it("wraps spaceless CJK bar labels cleanly without overlap", async () => {
    await page.viewport(640, 500);
    const labels = [
      "注册完成",
      "工作区创建",
      "下载点击",
      "官网应用点击",
      "桌面端启动",
      "任务创建",
      "客户端打开",
    ];
    const { container } = renderChart(
      {
        version: 4,
        summary: "七项事件",
        view: {
          type: "surface",
          children: [
            {
              type: "chart",
              chart: "bar",
              labels,
              values: [25, 22, 10, 11, 20, 205, 72],
            },
          ],
        },
      },
      440
    );
    const rects = labels.map((label) => {
      const el = container.querySelector<HTMLElement>(`span[title="${label}"]`);
      expect(el).not.toBeNull();
      return el!.getBoundingClientRect();
    });
    for (let i = 0; i < rects.length - 1; i++) {
      expect(rects[i]!.right).toBeLessThanOrEqual(rects[i + 1]!.left + 0.5);
    }
  });

  it("keeps line chart highlighted latest label readable and wraps multi-series legend at 320px", async () => {
    await page.viewport(360, 500);
    const { container } = renderChart(
      {
        version: 4,
        summary: "Line chart",
        view: {
          type: "surface",
          children: [
            {
              type: "chart",
              chart: "line",
              labels: ["Dec 15", "Dec 16", "Dec 17", "Dec 18", "Dec 19", "Dec 20"],
              series: [
                { name: "Series Alpha", values: [10, 14, 13, 18, 22, 25] },
                { name: "Series Beta", values: [8, 12, 11, 15, 19, 21] },
                { name: "Series Gamma", values: [6, 9, 10, 12, 14, 16] },
              ],
            },
          ],
        },
      },
      320
    );
    const lastLabel = container.querySelector<HTMLElement>('span[title="Dec 20"]');
    expect(lastLabel).not.toBeNull();
    // Highlighted latest point "Dec 20" must not be squeezed to a single glyph.
    expect(lastLabel!.getBoundingClientRect().width).toBeGreaterThan(30);
    // All legend items stay inside the 320px card bounds.
    const cardRight = container.firstElementChild!.getBoundingClientRect().right;
    for (const name of ["Series Alpha", "Series Beta", "Series Gamma"]) {
      const item = [...container.querySelectorAll<HTMLElement>("span")].find(
        (el) => el.textContent === name
      );
      expect(item).toBeDefined();
      expect(item!.getBoundingClientRect().right).toBeLessThanOrEqual(cardRight + 1);
    }
  });

  it("keeps the latest figure and table heads whole inside a message that wraps anywhere", async () => {
    await page.viewport(640, 700);
    const { container } = renderChart(
      {
        version: 4,
        summary: "Traffic",
        view: {
          type: "surface",
          children: [
            {
              type: "chart",
              chart: "line",
              labels: ["12/22", "12/23", "12/24"],
              series: [
                { name: "Visitors", values: [158, 179, 110] },
                { name: "Pageviews", values: [283, 275, 169] },
              ],
            },
            {
              type: "grid",
              cols: 2,
              children: [trafficTable("Source"), trafficTable("Page")],
            },
          ],
        },
      },
      440
    );
    // A chat message's words break anywhere; the card inherits that.
    container.style.overflowWrap = "anywhere";
    const mark = [...container.querySelectorAll<HTMLElement>("span")].find(
      (el) => el.textContent === "110"
    );
    expect(mark).toBeDefined();
    expect(inkHeight(mark!)).toBeLessThan(24);
    // The line falls into its last point: the figure stands under it, off the line.
    const point = [
      ...container.querySelectorAll<HTMLElement>("span[aria-hidden]"),
    ].find((el) => el.style.left !== "" && el.style.top === mark!.style.top);
    expect(point).toBeDefined();
    const dot = point!.getBoundingClientRect();
    expect(mark!.getBoundingClientRect().top).toBeGreaterThanOrEqual(
      dot.top + dot.height / 2 - 0.5
    );
    const heads = [...container.querySelectorAll<HTMLElement>("th")];
    expect(heads).toHaveLength(6);
    for (const head of heads) expect(inkHeight(head)).toBeLessThan(24);
  });
});

describe("DeclarativeUiView in a Home tile (real browser)", () => {
  it("keeps each widget inside its tile and drops a row it has no room for whole", async () => {
    await page.viewport(640, 500);
    let dropped = 0;
    const waiting = { type: "metric", value: 12, unit: "waiting" };
    const rows = Array.from({ length: 12 }, (_, i) => ({ title: `Row ${i + 1}` }));
    const widgets = {
      ...homeWidgets,
      crowded: {
        version: 5,
        view: {
          type: "surface",
          title: "Queue",
          children: [waiting, { type: "list", items: rows }],
        },
      },
      short: {
        version: 5,
        view: { type: "surface", title: "Queue", children: [waiting] },
      },
    };
    const heights: Record<string, number> = {};
    for (const [name, payload] of Object.entries(widgets))
      for (const [size, width, height] of [
        ["small", 154, 154],
        ["large", 320, 320],
      ] as const) {
        const { container, unmount } = render(
          <CommaI18nProvider locale={locale}>
            <div
              style={{
                display: "flex",
                flexDirection: "column",
                width,
                minHeight: 154,
                maxHeight: height,
              }}
            >
              <DeclarativeUiView
                payload={payload as unknown as DeclarativeUiPayload}
                size={size}
                locale="en"
                onSaveState={() => {}}
                onRequest={() => {}}
                onOpenLink={() => {}}
                onError={() => {}}
              />
            </div>
          </CommaI18nProvider>
        );
        const tile = container.querySelector("section")!.getBoundingClientRect();
        expect(tile.width, `${name} ${size}`).toBe(width);
        expect(tile.height, `${name} ${size}`).toBeGreaterThanOrEqual(154);
        expect(tile.height, `${name} ${size}`).toBeLessThanOrEqual(height);
        if (size === "large") heights[name] = tile.height;
        for (const row of container.querySelectorAll("li")) {
          const box = row.getBoundingClientRect();
          const list = row.parentElement!.getBoundingClientRect();
          if (box.left >= list.right - 0.5) {
            dropped++;
            continue;
          }
          expect(box.bottom, `${name} ${size}: ${row.textContent}`).toBeLessThanOrEqual(
            Math.min(list.bottom, tile.bottom) + 0.5
          );
        }
        // Only a list gives way: a figure or a chart of these samples always shows.
        expect(
          [...container.querySelectorAll("[inert]:not(li)")].map(
            (el) => el.textContent
          ),
          `${name} ${size}`
        ).toEqual([]);
        for (const button of container.querySelectorAll("button"))
          if (!button.closest("li"))
            expect(
              button.getBoundingClientRect().bottom,
              `${name} ${size}: ${button.textContent}`
            ).toBeLessThanOrEqual(tile.bottom);
        unmount();
      }
    expect(dropped).toBeGreaterThan(0);
    // The full row is as tall as what it holds, from one cell to two.
    expect(heights.short).toBe(154);
    expect(heights.crowded).toBe(320);
  });

  it("keeps a row's title and time whole in the square, whoever comes to it", async () => {
    await page.viewport(400, 400);
    const rows = [
      { title: "产品晨会", lead: "09:30–10:00", people: ["Lin", "Kai", "Maya"] },
      { title: "Review", lead: "2:00 PM" },
    ];
    const drawn = (size: "small" | "large", width: number) =>
      render(
        <CommaI18nProvider locale={locale}>
          <div style={{ display: "flex", width, height: 154 }}>
            <DeclarativeUiView
              payload={{
                version: 5,
                summary: "Today",
                view: {
                  type: "surface",
                  title: "Today",
                  children: [{ type: "list", marker: "bar", items: rows }],
                },
              }}
              locale="en"
              size={size}
              onSaveState={() => {}}
              onRequest={() => {}}
              onOpenLink={() => {}}
              onError={() => {}}
            />
          </div>
        </CommaI18nProvider>
      );
    const large = drawn("large", 320);
    expect(large.container.textContent).toContain("09:30–10:00");
    expect(large.container.textContent).toContain("LKM");
    large.unmount();
    const { container } = drawn("small", 154);
    const tile = container.querySelector("section")!.getBoundingClientRect();
    for (const words of ["产品晨会", "09:30", "Review", "2:00 PM"]) {
      const said = [...container.querySelectorAll<HTMLElement>("li span")].find(
        (el) => el.textContent === words && el.childElementCount === 0
      );
      expect(said, words).toBeDefined();
      const range = document.createRange();
      range.selectNodeContents(said!);
      const box = said!.getBoundingClientRect();
      expect(range.getBoundingClientRect().height, words).toBeLessThan(24);
      expect(said!.scrollWidth, words).toBeLessThanOrEqual(Math.ceil(box.width));
      expect(box.right, words).toBeLessThanOrEqual(tile.right);
      expect(box.bottom, words).toBeLessThanOrEqual(tile.bottom);
    }
  });

  it("sets a gauge's ends clear of its tips, wherever it is drawn", async () => {
    await page.viewport(640, 500);
    const gauge: ViewNode = {
      type: "gauge",
      value: 11,
      min: 4,
      max: 12,
      valueText: "11°",
      label: "Clouds",
      ends: ["4°", "12°"],
    };
    const small: ViewNode = {
      type: "grid",
      cols: 3,
      children: [1, 2, 3].map(() => ({ type: "inset", children: [gauge] })),
    };
    for (const [size, width, child] of [
      ["small", 154, gauge],
      ["chat", 400, gauge],
      ["large", 320, small],
    ] as const) {
      const { container, unmount } = render(
        <CommaI18nProvider locale={locale}>
          <div style={{ display: "flex", width, height: size === "small" ? 154 : 320 }}>
            <DeclarativeUiView
              payload={{
                version: 5,
                summary: "Tokyo",
                view: { type: "surface", title: "Tokyo", children: [child] },
              }}
              locale="en"
              size={size}
              onSaveState={() => {}}
              onRequest={() => {}}
              onOpenLink={() => {}}
              onError={() => {}}
            />
          </div>
        </CommaI18nProvider>
      );
      const track = container.querySelector<SVGPathElement>(
        "svg[viewBox] path[stroke]"
      )!;
      const svg = track.ownerSVGElement!;
      const at = track.getPointAtLength(0);
      const tips =
        svg.getBoundingClientRect().top +
        at.y +
        Number(svg.getAttribute("stroke-width")) / 2;
      const ends = [...container.querySelectorAll("span")].filter(
        (el) => el.textContent === "4°"
      );
      expect(ends.length, size).toBeGreaterThan(0);
      expect(ends[0]!.getBoundingClientRect().top, size).toBeGreaterThanOrEqual(
        tips - 0.5
      );
      expect(ends[0]!.closest("[inert]"), size).toBeNull();
      unmount();
    }
  });

  it("drops the last parts of a stack that fills the tile, none cut across", async () => {
    await page.viewport(640, 500);
    const lines = Array.from({ length: 9 }, (_, i) => `Line ${i + 1}`);
    const { container } = render(
      <CommaI18nProvider locale={locale}>
        <div
          style={{ display: "flex", flexDirection: "column", width: 154, height: 154 }}
        >
          <DeclarativeUiView
            payload={{
              version: 5,
              summary: "Lines",
              view: {
                type: "surface",
                title: "Lines",
                children: [
                  {
                    type: "stack",
                    children: lines.map((text) => ({ type: "text", text })),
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
        </div>
      </CommaI18nProvider>
    );
    const tile = container.querySelector("section")!.getBoundingClientRect();
    const seen = lines.filter((text) => {
      const line = page.getByText(text, { exact: true }).query();
      if (!line) return false;
      const box = line.getBoundingClientRect();
      return !line.closest("[inert]") && box.top < tile.bottom && box.left < tile.right;
    });
    expect(seen.length).toBeGreaterThan(1);
    expect(seen).toEqual(lines.slice(0, seen.length));
    expect(seen.length).toBeLessThan(lines.length);
    for (const text of seen)
      expect(
        page.getByText(text, { exact: true }).element().getBoundingClientRect().bottom,
        text
      ).toBeLessThanOrEqual(tile.bottom);
  });

  it("draws in the colour of the region it stands in, and in ink where that has none", async () => {
    await page.viewport(640, 500);
    const fillIn = (hue: number, themed: boolean, tone?: "success") => {
      const { container, unmount } = render(
        <CommaI18nProvider locale={locale}>
          <div
            style={
              {
                "--comma-theme-h": `${hue}deg`,
                "--comma-theme-c": "0.015",
              } as CSSProperties
            }
          >
            <DeclarativeUiView
              payload={{
                version: 5,
                summary: "Release",
                view: {
                  type: "surface",
                  title: "Release",
                  children: [
                    { type: "progress", value: 40, ...(tone ? { tone } : {}) },
                  ],
                },
              }}
              size="large"
              themed={themed}
              locale="en"
              onSaveState={() => {}}
              onRequest={() => {}}
              onOpenLink={() => {}}
              onError={() => {}}
            />
          </div>
        </CommaI18nProvider>
      );
      const card = getComputedStyle(container.querySelector("section")!);
      const bar = container.querySelector('[role="progressbar"] > *')!;
      const drawn = {
        fill: getComputedStyle(bar).backgroundColor,
        ground: `${card.backgroundColor} ${card.backgroundImage}`,
      };
      unmount();
      return drawn;
    };
    const [green, purple, plain] = [
      fillIn(150, true),
      fillIn(300, true),
      fillIn(150, false),
    ];
    expect(green.fill).toMatch(/^oklch\(0\.55 0\.13 150\)$/);
    expect(purple.fill).toMatch(/^oklch\(0\.55 0\.13 300\)$/);
    expect(plain.fill).not.toMatch(/ 150\)$/);
    // A tone says something of its own: the region does not repaint it.
    expect(fillIn(150, true, "success").fill).toBe(fillIn(300, false, "success").fill);
    // The ground is the card's own, whatever is drawn on it.
    expect(green.ground).toBe(fillIn(150, false, "success").ground);
    expect(green.ground).toContain("none");
  });

  it("leaves no control to press or reach by Tab where a tile had no room for it", async () => {
    await page.viewport(640, 500);
    const expand = { expand: true } as const;
    const views: Record<string, ViewNode[]> = {
      part: [
        { type: "button", label: "Shown", action: expand },
        { type: "metric", label: "One", value: 1 },
        { type: "metric", label: "Two", value: 2 },
        { type: "metric", label: "Three", value: 3 },
        { type: "button", label: "Hidden", action: expand },
      ],
      row: [
        {
          type: "list",
          items: Array.from({ length: 12 }, (_, i) => ({
            title: i === 0 ? "Shown" : i === 11 ? "Hidden" : `Row ${i}`,
            action: expand,
          })),
        },
      ],
    };
    for (const [name, children] of Object.entries(views)) {
      const { container, unmount } = render(
        <CommaI18nProvider locale={locale}>
          <div style={{ display: "flex", flexDirection: "column", height: 154 }}>
            <DeclarativeUiView
              payload={{
                version: 5,
                summary: "s",
                view: { type: "surface", title: "Queue", children },
              }}
              size="large"
              locale="en"
              onSaveState={() => {}}
              onRequest={() => {}}
              onOpenLink={() => {}}
              onError={() => {}}
              onExpand={() => {}}
            />
          </div>
        </CommaI18nProvider>
      );
      const tile = container.querySelector("section")!;
      const place = tile.getBoundingClientRect().left;
      const reached: string[] = [];
      for (let i = 0; i < 16; i++) {
        await userEvent.tab();
        const at = document.activeElement;
        if (at && container.contains(at)) reached.push(at.textContent!);
      }
      expect(reached, name).toContain("Shown");
      expect(reached, name).not.toContain("Hidden");
      for (const held of [tile, ...tile.querySelectorAll("*")])
        expect([held.scrollLeft, held.scrollTop], name).toEqual([0, 0]);
      expect(tile.getBoundingClientRect().left, name).toBe(place);
      unmount();
    }
  });

  it("paginates Large tile lists and tables by measured height with zero dropped rows and paginator inside viewport", async () => {
    await page.viewport(640, 700);

    const listCases: Array<[string, unknown, number]> = [
      [
        "large metric+12 subs",
        makeCir([
          { type: "Surface", props: { title: "T" }, children: [1, 2] },
          metric("M"),
          { type: "List", children: idRange(3, 12) },
          ...makeItems(12, () => true),
        ]),
        12,
      ],
      [
        "large metric+12 mixed",
        makeCir([
          { type: "Surface", props: { title: "T" }, children: [1, 2] },
          metric("M"),
          { type: "List", children: idRange(3, 12) },
          ...makeItems(12, (i) => i >= 4),
        ]),
        12,
      ],
      [
        "large metric+8 plain",
        makeCir([
          { type: "Surface", props: { title: "T" }, children: [1, 2] },
          metric("M"),
          { type: "List", children: idRange(3, 8) },
          ...makeItems(8, () => false),
        ]),
        8,
      ],
      [
        "large tabs+12 subs",
        makeCir([
          { type: "Surface", props: { title: "T" }, children: [1] },
          { type: "Tabs", props: { active: "a" }, children: [2, 3] },
          { type: "Tab", props: { id: "a", label: "A" }, children: [4] },
          { type: "Tab", props: { id: "b", label: "B" }, children: [] },
          { type: "List", children: idRange(5, 12) },
          ...makeItems(12, () => true),
        ]),
        12,
      ],
      [
        "large inset+12 subs",
        makeCir([
          { type: "Surface", props: { title: "T" }, children: [1] },
          { type: "Inset", children: [2] },
          { type: "List", children: idRange(3, 12) },
          ...makeItems(12, () => true),
        ]),
        12,
      ],
    ];

    for (const [name, payload, total] of listCases) {
      const { container, unmount } = render(
        <CommaI18nProvider locale={locale}>
          <div
            style={{
              display: "flex",
              flexDirection: "column",
              width: 320,
              height: 320,
            }}
          >
            <DeclarativeUiView
              payload={payload as never}
              size="large"
              locale="en"
              onSaveState={() => {}}
              onRequest={() => {}}
              onOpenLink={() => {}}
              onError={() => {}}
              onExpand={() => {}}
            />
          </div>
        </CommaI18nProvider>
      );
      expect(container.querySelector("[data-card-paginator]")).not.toBeNull();
      const tile = container.querySelector("section")!.getBoundingClientRect();
      const seenTitles = new Set<string>();
      for (let guard = 0; guard < 12; guard++) {
        const nav = container.querySelector("[data-card-paginator]");
        expect(nav, `${name} must paginate`).not.toBeNull();
        const nb = nav!.getBoundingClientRect();
        expect(nb.bottom, `${name} paginator inside tile`).toBeLessThanOrEqual(
          tile.bottom + 1
        );
        for (const li of container.querySelectorAll("li")) {
          const b = li.getBoundingClientRect();
          expect(b.bottom, `${name} row inside tile`).toBeLessThanOrEqual(
            tile.bottom + 1
          );
          const m = /R\d+/.exec(li.textContent ?? "");
          if (m) seenTitles.add(m[0]);
        }
        const nextBtn = container.querySelector<HTMLButtonElement>(
          '[aria-label="Next page"]'
        );
        if (!nextBtn || nextBtn.disabled) break;
        const prevPage = container.querySelector("[data-card-paginator]")?.textContent;
        act(() => {
          nextBtn.click();
        });
        expect(container.querySelector("[data-card-paginator]")?.textContent).not.toBe(
          prevPage
        );
      }
      for (let i = 1; i <= total; i++) {
        expect(seenTitles.has(`R${i}`), `${name} must reach R${i}`).toBe(true);
      }
      unmount();
    }

    // Large Metric + 9-row Table paginates with paginator inside 320px tile and zero dropped rows
    {
      const payload = makeCir([
        { type: "Surface", props: { title: "T" }, children: [1, 2] },
        metric("M"),
        {
          type: "Table",
          props: {
            columns: ["A", "B"],
            rows: idRange(0, 9).map((i) => [`a${i}`, i]),
          },
        },
      ]);
      const { container, unmount } = render(
        <CommaI18nProvider locale={locale}>
          <div
            style={{
              display: "flex",
              flexDirection: "column",
              width: 320,
              height: 320,
            }}
          >
            <DeclarativeUiView
              payload={payload as never}
              size="large"
              locale="en"
              onSaveState={() => {}}
              onRequest={() => {}}
              onOpenLink={() => {}}
              onError={() => {}}
              onExpand={() => {}}
            />
          </div>
        </CommaI18nProvider>
      );
      expect(container.querySelector("[data-card-paginator]")).not.toBeNull();
      const tile = container.querySelector("section")!.getBoundingClientRect();
      const seen = new Set<string>();
      for (let guard = 0; guard < 12; guard++) {
        const nav = container.querySelector("[data-card-paginator]");
        expect(nav, "metric+table9 paginator").not.toBeNull();
        expect(nav!.getBoundingClientRect().bottom).toBeLessThanOrEqual(
          tile.bottom + 1
        );
        for (const tr of container.querySelectorAll("tbody tr")) {
          const m = /a\d+/.exec(tr.querySelector("td")?.textContent ?? "");
          if (m) seen.add(m[0]);
        }
        const nextBtn = container.querySelector<HTMLButtonElement>(
          '[aria-label="Next page"]'
        );
        if (!nextBtn || nextBtn.disabled) break;
        const prevPage = container.querySelector("[data-card-paginator]")?.textContent;
        act(() => {
          nextBtn.click();
        });
        expect(container.querySelector("[data-card-paginator]")?.textContent).not.toBe(
          prevPage
        );
      }
      for (let i = 0; i < 9; i++) expect(seen.has(`a${i}`)).toBe(true);
      unmount();
    }

    // 154x154 Regular Table never renders a paginator; Expanded 13-row List never paginates
    {
      const regPayload = makeCir([
        { type: "Surface", props: { title: "T" }, children: [1] },
        {
          type: "Table",
          props: {
            columns: ["A", "B"],
            rows: idRange(0, 5).map((i) => [`a${i}`, i]),
          },
        },
      ]);
      const { container, unmount } = render(
        <CommaI18nProvider locale={locale}>
          <div
            style={{
              display: "flex",
              flexDirection: "column",
              width: 154,
              height: 154,
            }}
          >
            <DeclarativeUiView
              payload={regPayload as never}
              size="small"
              locale="en"
              onSaveState={() => {}}
              onRequest={() => {}}
              onOpenLink={() => {}}
              onError={() => {}}
              onExpand={() => {}}
            />
          </div>
        </CommaI18nProvider>
      );
      expect(container.querySelector("section")).not.toBeNull();
      expect(container.querySelector("[data-card-paginator]")).toBeNull();
      unmount();

      const expPayload = makeCir([
        { type: "Surface", props: { title: "T" }, children: [1] },
        { type: "List", children: idRange(2, 13) },
        ...makeItems(13, () => false),
      ]);
      const exp = render(
        <CommaI18nProvider locale={locale}>
          <div style={{ display: "flex", flexDirection: "column", width: 440 }}>
            <DeclarativeUiView
              payload={expPayload as never}
              size="expanded"
              locale="en"
              onSaveState={() => {}}
              onRequest={() => {}}
              onOpenLink={() => {}}
              onError={() => {}}
              onExpand={() => {}}
            />
          </div>
        </CommaI18nProvider>
      );
      expect(exp.container.querySelectorAll("li")).toHaveLength(13);
      expect(exp.container.querySelector("[data-card-paginator]")).toBeNull();
      exp.unmount();
    }

    // 8 long tabs with last active scrolls into view on a single line
    {
      const nodes: unknown[] = [
        { type: "Surface", props: { title: "T" }, children: [1] },
        { type: "Tabs", props: { active: "t7" }, children: idRange(2, 8) },
      ];
      for (const k of idRange(0, 8)) {
        nodes.push({
          type: "Tab",
          props: { id: `t${k}`, label: `Category ${k}` },
          children: [],
        });
      }
      const { container, unmount } = render(
        <CommaI18nProvider locale={locale}>
          <div
            style={{
              display: "flex",
              flexDirection: "column",
              width: 320,
              height: 320,
            }}
          >
            <DeclarativeUiView
              payload={makeCir(nodes)}
              size="large"
              locale="en"
              onSaveState={() => {}}
              onRequest={() => {}}
              onOpenLink={() => {}}
              onError={() => {}}
              onExpand={() => {}}
            />
          </div>
        </CommaI18nProvider>
      );
      const sc = container.querySelector<HTMLElement>("[data-segmented-scroll]");
      expect(sc).not.toBeNull();
      expect(sc!.scrollLeft).toBeGreaterThan(0);
      const scroller = container.querySelector<HTMLElement>("[data-segmented-scroll]")!;
      const activeBtn = scroller.querySelector<HTMLElement>('[aria-pressed="true"]')!;
      expect(scroller.scrollLeft).toBeGreaterThan(0);
      expect(activeBtn.getBoundingClientRect().right).toBeLessThanOrEqual(
        scroller.getBoundingClientRect().right + 2
      );
      unmount();
    }

    // R3: shrinking tile (400px -> 300px) & dynamic Collapse expansion above list keeps paginator inside tile and hit-testable
    {
      const payload = makeCir([
        { type: "Surface", props: { title: "Shrink" }, children: [1, 2] },
        {
          type: "Collapse",
          props: { title: "Details", open: false },
          children: [3],
        },
        { type: "List", children: idRange(4, 10) },
        { type: "Metric", props: { label: "Extra", value: 42, caption: "cap" } },
        ...makeItems(10, () => false),
      ]);
      const { container, rerender, unmount } = render(
        <CommaI18nProvider locale={locale}>
          <div
            style={{
              display: "flex",
              flexDirection: "column",
              width: 320,
              height: 400,
            }}
          >
            <DeclarativeUiView
              payload={payload as never}
              size="large"
              locale="en"
              onSaveState={() => {}}
              onRequest={() => {}}
              onOpenLink={() => {}}
              onError={() => {}}
              onExpand={() => {}}
            />
          </div>
        </CommaI18nProvider>
      );
      expect(container.querySelector("[data-card-paginator]")).not.toBeNull();

      // Shrink outer tile from 400px -> 300px and expand the Collapse above the list
      rerender(
        <CommaI18nProvider locale={locale}>
          <div
            style={{
              display: "flex",
              flexDirection: "column",
              width: 320,
              height: 300,
            }}
          >
            <DeclarativeUiView
              payload={payload as never}
              size="large"
              locale="en"
              onSaveState={() => {}}
              onRequest={() => {}}
              onOpenLink={() => {}}
              onError={() => {}}
              onExpand={() => {}}
            />
          </div>
        </CommaI18nProvider>
      );
      const collapseBtn = container.querySelector<HTMLButtonElement>(
        'button[aria-expanded="false"]'
      )!;
      expect(collapseBtn).not.toBeNull();
      act(() => {
        collapseBtn.click();
      });
      const tileRect = container.querySelector("section")!.getBoundingClientRect();
      const nav = container.querySelector("[data-card-paginator]")!;
      expect(nav).not.toBeNull();
      expect(nav.getBoundingClientRect().bottom).toBeLessThanOrEqual(
        tileRect.bottom + 1
      );
      const nextBtn = container.querySelector<HTMLButtonElement>(
        '[aria-label="Next page"]'
      )!;
      const nb = nextBtn.getBoundingClientRect();
      const hit = document.elementFromPoint(
        nb.left + nb.width / 2,
        nb.top + nb.height / 2
      );
      expect(hit !== null && nextBtn.contains(hit)).toBe(true);
      unmount();
    }

    // R3: 8-row long-title <Table> in 320x320 Large tile truncates single-line, zero overflow, zero dropped rows
    {
      const payload = makeCir([
        { type: "Surface", props: { title: "Long Table" }, children: [1] },
        {
          type: "Table",
          props: {
            columns: ["Long Task Name Column", "Status"],
            rows: idRange(0, 8).map((i) => [
              `r${i} — Extremely long title that would otherwise wrap across three lines inside a 320px tile`,
              "Active",
            ]),
          },
        },
      ]);
      const { container, unmount } = render(
        <CommaI18nProvider locale={locale}>
          <div
            style={{
              display: "flex",
              flexDirection: "column",
              width: 320,
              height: 320,
            }}
          >
            <DeclarativeUiView
              payload={payload as never}
              size="large"
              locale="en"
              onSaveState={() => {}}
              onRequest={() => {}}
              onOpenLink={() => {}}
              onError={() => {}}
              onExpand={() => {}}
            />
          </div>
        </CommaI18nProvider>
      );
      const tileRect = container.querySelector("section")!.getBoundingClientRect();
      const seen = new Set<string>();
      for (let guard = 0; guard < 10; guard++) {
        const nav = container.querySelector("[data-card-paginator]");
        expect(nav).not.toBeNull();
        expect(nav!.getBoundingClientRect().bottom).toBeLessThanOrEqual(
          tileRect.bottom + 1
        );
        for (const tr of container.querySelectorAll("tbody tr")) {
          const td = tr.querySelector("td")!;
          // Single-line truncated cell height (no multi-line wrap)
          expect(td.getBoundingClientRect().height).toBeLessThanOrEqual(34);
          const m = /^r\d+/.exec(td.textContent ?? "");
          if (m) seen.add(m[0]);
        }
        const nextBtn = container.querySelector<HTMLButtonElement>(
          '[aria-label="Next page"]'
        );
        if (!nextBtn || nextBtn.disabled) break;
        act(() => {
          nextBtn.click();
        });
      }
      for (let i = 0; i < 8; i++) expect(seen.has(`r${i}`)).toBe(true);
      unmount();
    }

    // R4: mixed multi-block tiles (3+12, 12+3, 4-row Table+12-row List, 1+5 with 0 DOM mutations) never crush siblings to 0px
    {
      const makeListNodes = (prefix: string, count: number, startIdx: number) => [
        { type: "List", children: idRange(startIdx + 1, count) },
        ...idRange(0, count).map((i) => ({
          type: "Item",
          props: { title: `${prefix}${i}` },
        })),
      ];

      // 3-row + 12-row and 12-row + 3-row
      for (const [firstCount, secondCount] of [
        [3, 12],
        [12, 3],
      ] as const) {
        const listAStart = 1;
        const listBStart = 1 + 1 + firstCount;
        const payload = makeCir([
          {
            type: "Surface",
            props: { title: `Mixed ${firstCount}+${secondCount}` },
            children: [listAStart, listBStart],
          },
          ...makeListNodes("A", firstCount, listAStart),
          ...makeListNodes("B", secondCount, listBStart),
        ]);
        const { container, unmount } = render(
          <CommaI18nProvider locale={locale}>
            <div
              style={{
                display: "flex",
                flexDirection: "column",
                width: 320,
                height: 320,
              }}
            >
              <DeclarativeUiView
                payload={payload as never}
                size="large"
                locale="en"
                onSaveState={() => {}}
                onRequest={() => {}}
                onOpenLink={() => {}}
                onError={() => {}}
                onExpand={() => {}}
              />
            </div>
          </CommaI18nProvider>
        );
        const tileRect = container.querySelector("section")!.getBoundingClientRect();
        const uls = [...container.querySelectorAll("ul")];
        expect(uls).toHaveLength(2);
        for (const ul of uls) {
          expect(ul.getBoundingClientRect().height).toBeGreaterThan(24);
          expect(ul.querySelectorAll("li").length).toBeGreaterThanOrEqual(1);
        }
        for (const nav of container.querySelectorAll("[data-card-paginator]")) {
          expect(nav.getBoundingClientRect().bottom).toBeLessThanOrEqual(
            tileRect.bottom + 1
          );
        }
        unmount();
      }

      // 4-row Table + 12-row List
      {
        const payload = makeCir([
          { type: "Surface", props: { title: "Table+List" }, children: [1, 2] },
          {
            type: "Table",
            props: {
              columns: ["Item", "Val"],
              rows: idRange(0, 4).map((i) => [`T${i}`, `${i}`]),
            },
          },
          ...makeListNodes("L", 12, 2),
        ]);
        const { container, unmount } = render(
          <CommaI18nProvider locale={locale}>
            <div
              style={{
                display: "flex",
                flexDirection: "column",
                width: 320,
                height: 320,
              }}
            >
              <DeclarativeUiView
                payload={payload as never}
                size="large"
                locale="en"
                onSaveState={() => {}}
                onRequest={() => {}}
                onOpenLink={() => {}}
                onError={() => {}}
                onExpand={() => {}}
              />
            </div>
          </CommaI18nProvider>
        );
        const tileRect = container.querySelector("section")!.getBoundingClientRect();
        const table = container.querySelector("table")!;
        const ul = container.querySelector("ul")!;
        expect(table.getBoundingClientRect().height).toBeGreaterThan(40);
        expect(ul.getBoundingClientRect().height).toBeGreaterThan(24);
        for (const nav of container.querySelectorAll("[data-card-paginator]")) {
          expect(nav.getBoundingClientRect().bottom).toBeLessThanOrEqual(
            tileRect.bottom + 1
          );
        }
        unmount();
      }

      // 1-row + 5-row at boundary height: both visible, 0 extra DOM mutations after initial render
      {
        const payload = makeCir([
          { type: "Surface", props: { title: "Boundary 1+5" }, children: [1, 3] },
          ...makeListNodes("S", 1, 1),
          ...makeListNodes("M", 5, 3),
        ]);
        const { container, unmount } = render(
          <CommaI18nProvider locale={locale}>
            <div
              style={{
                display: "flex",
                flexDirection: "column",
                width: 320,
                height: 220,
              }}
            >
              <DeclarativeUiView
                payload={payload as never}
                size="large"
                locale="en"
                onSaveState={() => {}}
                onRequest={() => {}}
                onOpenLink={() => {}}
                onError={() => {}}
                onExpand={() => {}}
              />
            </div>
          </CommaI18nProvider>
        );
        // Let initial ResizeObserver pass settle, then observe >= 3 frames for zero oscillation
        await act(nextFrame);
        let mutations = 0;
        const obs = new MutationObserver((records) => {
          mutations += records.length;
        });
        obs.observe(container, {
          childList: true,
          subtree: true,
          attributes: true,
        });
        await act(nextFrame);
        await act(nextFrame);
        await act(nextFrame);
        obs.disconnect();
        expect(mutations).toBe(0);
        const uls = [...container.querySelectorAll("ul")];
        expect(uls).toHaveLength(2);
        for (const ul of uls) {
          expect(ul.getBoundingClientRect().height).toBeGreaterThan(24);
        }
        unmount();
      }

      // Dynamically adding a Metric above a 12-row List keeps paginator inside tile and clickable
      {
        const makeWithMetric = (showMetric: boolean) =>
          makeCir(
            showMetric
              ? [
                  {
                    type: "Surface",
                    props: { title: "Metric+List" },
                    children: [1, 2],
                  },
                  {
                    type: "Metric",
                    props: { label: "Open PRs", value: 12 },
                  },
                  ...makeListNodes("P", 12, 2),
                ]
              : [
                  {
                    type: "Surface",
                    props: { title: "Metric+List" },
                    children: [1],
                  },
                  ...makeListNodes("P", 12, 1),
                ]
          );
        const { container, rerender, unmount } = render(
          <CommaI18nProvider locale={locale}>
            <div
              style={{
                display: "flex",
                flexDirection: "column",
                width: 320,
                height: 320,
              }}
            >
              <DeclarativeUiView
                payload={makeWithMetric(false) as never}
                size="large"
                locale="en"
                onSaveState={() => {}}
                onRequest={() => {}}
                onOpenLink={() => {}}
                onError={() => {}}
                onExpand={() => {}}
              />
            </div>
          </CommaI18nProvider>
        );
        rerender(
          <CommaI18nProvider locale={locale}>
            <div
              style={{
                display: "flex",
                flexDirection: "column",
                width: 320,
                height: 320,
              }}
            >
              <DeclarativeUiView
                payload={makeWithMetric(true) as never}
                size="large"
                locale="en"
                onSaveState={() => {}}
                onRequest={() => {}}
                onOpenLink={() => {}}
                onError={() => {}}
                onExpand={() => {}}
              />
            </div>
          </CommaI18nProvider>
        );
        const tileRect = container.querySelector("section")!.getBoundingClientRect();
        const nav = container.querySelector("[data-card-paginator]")!;
        expect(nav).not.toBeNull();
        expect(nav.getBoundingClientRect().bottom).toBeLessThanOrEqual(
          tileRect.bottom + 1
        );
        const nextBtn = container.querySelector<HTMLButtonElement>(
          '[aria-label="Next page"]'
        )!;
        const nb = nextBtn.getBoundingClientRect();
        const hit = document.elementFromPoint(
          nb.left + nb.width / 2,
          nb.top + nb.height / 2
        );
        expect(hit !== null && nextBtn.contains(hit)).toBe(true);
        unmount();
      }

      // Regular 1x1 <Table> with insufficient room for 1 body row renders fit=0 (0 tbody rows, no half-clipped row)
      {
        const payload = makeCir([
          { type: "Surface", props: { title: "Tight" }, children: [1, 2] },
          { type: "Metric", props: { label: "Count", value: 42 } },
          {
            type: "Table",
            props: {
              columns: ["K", "V"],
              rows: [
                ["Row 0", "1"],
                ["Row 1", "2"],
              ],
            },
          },
        ]);
        const { container, unmount } = render(
          <CommaI18nProvider locale={locale}>
            <div
              style={{
                display: "flex",
                flexDirection: "column",
                width: 154,
                height: 154,
              }}
            >
              <DeclarativeUiView
                payload={payload as never}
                size="small"
                locale="en"
                onSaveState={() => {}}
                onRequest={() => {}}
                onOpenLink={() => {}}
                onError={() => {}}
                onExpand={() => {}}
              />
            </div>
          </CommaI18nProvider>
        );
        expect(container.querySelectorAll("tbody tr").length).toBe(0);
        unmount();
      }

      // R5: Mixed-layout pagination regression matrix (1/2/3-row Table & 2/3-row List x 5/8/12/20-row List + Metric siblings)
      {
        const checkMixedTile = async (
          label: string,
          payload: unknown,
          prefixA: string,
          countA: number,
          prefixB: string,
          countB: number
        ) => {
          const { container, unmount } = render(
            <CommaI18nProvider locale={locale}>
              <div
                style={{
                  display: "flex",
                  flexDirection: "column",
                  width: 320,
                  height: 320,
                }}
              >
                <DeclarativeUiView
                  payload={payload as never}
                  size="large"
                  locale="en"
                  onSaveState={() => {}}
                  onRequest={() => {}}
                  onOpenLink={() => {}}
                  onError={() => {}}
                  onExpand={() => {}}
                />
              </div>
            </CommaI18nProvider>
          );
          await act(nextFrame);
          const tileRect = container.querySelector("section")!.getBoundingClientRect();
          const seenA = new Set<number>();
          const seenB = new Set<number>();

          const recordAndVerify = () => {
            const navs = [...container.querySelectorAll("[data-card-paginator]")];
            for (const nav of navs) {
              const nr = nav.getBoundingClientRect();
              expect(
                nr.bottom,
                `${label}: paginator bottom inside tile`
              ).toBeLessThanOrEqual(tileRect.bottom + 1);
            }
            const rowEls = [
              ...container.querySelectorAll("li"),
              ...container.querySelectorAll("tbody tr"),
            ];
            for (const row of rowEls) {
              const rr = row.getBoundingClientRect();
              const text =
                row.tagName === "TR"
                  ? (row.querySelector("td")?.textContent ?? "")
                  : (row.textContent ?? "");
              const mA = new RegExp(`\\b${prefixA}(\\d+)\\b`).exec(text);
              if (mA) seenA.add(Number(mA[1]));
              const mB = new RegExp(`\\b${prefixB}(\\d+)\\b`).exec(text);
              if (mB) seenB.add(Number(mB[1]));
              for (const nav of navs) {
                const nr = nav.getBoundingClientRect();
                const overlapsY = rr.top < nr.bottom - 1 && rr.bottom > nr.top + 1;
                expect(
                  overlapsY,
                  `${label}: row "${text.trim()}" overlaps paginator`
                ).toBe(false);
              }
            }
          };

          recordAndVerify();
          const navCount = container.querySelectorAll("[data-card-paginator]").length;
          for (let navIdx = 0; navIdx < navCount; navIdx++) {
            for (let step = 0; step < 25; step++) {
              const navs = container.querySelectorAll("[data-card-paginator]");
              const nav = navs[navIdx];
              if (!nav) break;
              const nextBtn = nav.querySelector<HTMLButtonElement>(
                '[aria-label="Next page"]'
              );
              if (!nextBtn || nextBtn.disabled) break;
              act(() => {
                nextBtn.click();
              });
              recordAndVerify();
            }
          }

          for (let i = 0; i < countA; i++) {
            expect(
              seenA.has(i),
              `${label}: ${prefixA}${i} visible or reachable via pagination`
            ).toBe(true);
          }
          for (let i = 0; i < countB; i++) {
            expect(
              seenB.has(i),
              `${label}: ${prefixB}${i} visible or reachable via pagination`
            ).toBe(true);
          }
          unmount();
        };

        for (const tRows of [1, 2, 3]) {
          const tableNode = {
            type: "Table",
            props: {
              columns: ["Name", "Val"],
              rows: idRange(0, tRows).map((i) => [`TR${i}`, `#${i}`]),
            },
          };
          await checkMixedTile(
            `Table(${tRows})+List(12)`,
            makeCir([
              { type: "Surface", props: { title: "TL" }, children: [1, 2] },
              tableNode,
              ...makeListNodes("LR", 12, 2),
            ]),
            "TR",
            tRows,
            "LR",
            12
          );
          const tableIdx = 1 + 1 + 12;
          await checkMixedTile(
            `List(12)+Table(${tRows})`,
            makeCir([
              {
                type: "Surface",
                props: { title: "LT" },
                children: [1, tableIdx],
              },
              ...makeListNodes("LR", 12, 1),
              tableNode,
            ]),
            "LR",
            12,
            "TR",
            tRows
          );
        }

        for (const [a, b] of [
          [2, 5],
          [2, 8],
          [2, 12],
          [3, 20],
          [12, 2],
          [20, 3],
        ] as const) {
          const secondIdx = 1 + 1 + a;
          await checkMixedTile(
            `List(${a})+List(${b})`,
            makeCir([
              {
                type: "Surface",
                props: { title: "LL" },
                children: [1, secondIdx],
              },
              ...makeListNodes("LA", a, 1),
              ...makeListNodes("LB", b, secondIdx),
            ]),
            "LA",
            a,
            "LB",
            b
          );
        }

        // Metric + mixed siblings
        await checkMixedTile(
          "Metric+Table(2)+List(12)",
          makeCir([
            { type: "Surface", props: { title: "MTL" }, children: [1, 2, 3] },
            { type: "Metric", props: { label: "KPI", value: 99 } },
            {
              type: "Table",
              props: {
                columns: ["Name", "Val"],
                rows: [
                  ["MT0", "#0"],
                  ["MT1", "#1"],
                ],
              },
            },
            ...makeListNodes("ML", 12, 3),
          ]),
          "MT",
          2,
          "ML",
          12
        );
        await checkMixedTile(
          "Metric+List(2)+List(8)",
          makeCir([
            { type: "Surface", props: { title: "MLL" }, children: [1, 2, 5] },
            { type: "Metric", props: { label: "KPI", value: 99 } },
            ...makeListNodes("MA", 2, 2),
            ...makeListNodes("MB", 8, 5),
          ]),
          "MA",
          2,
          "MB",
          8
        );

        // R6: 5 tight single-table cases where header drops first so paginator + rows stay inside 320px
        const makeTable = (prefix: string, n: number) => ({
          type: "Table",
          props: {
            columns: ["Name", "Val"],
            rows: idRange(0, n).map((i) => [`${prefix}${i}`, `#${i}`]),
          },
        });
        await checkMixedTile(
          "R6: 1Metric(cap)+2Text+Table(9)",
          makeCir([
            { type: "Surface", props: { title: "T" }, children: [1, 2, 3, 4] },
            {
              type: "Metric",
              props: { label: "M", value: 42, caption: "cap" },
            },
            { type: "Text", props: { text: "First summary line of text." } },
            { type: "Text", props: { text: "Second summary line of text." } },
            makeTable("R1T", 9),
          ]),
          "R1T",
          9,
          "UNUSED",
          0
        );
        await checkMixedTile(
          "R6: 2Metrics+1Text+Table(9)",
          makeCir([
            { type: "Surface", props: { title: "T" }, children: [1, 2, 3, 4] },
            { type: "Metric", props: { label: "M1", value: 1 } },
            { type: "Metric", props: { label: "M2", value: 2 } },
            { type: "Text", props: { text: "Context line above table." } },
            makeTable("R2T", 9),
          ]),
          "R2T",
          9,
          "UNUSED",
          0
        );
        await checkMixedTile(
          "R6: 2x2Metrics(cap)+Table(9)",
          makeCir([
            { type: "Surface", props: { title: "T" }, children: [1, 6] },
            { type: "Grid", props: { columns: 2 }, children: [2, 3, 4, 5] },
            { type: "Metric", props: { label: "A", value: 1, caption: "c" } },
            { type: "Metric", props: { label: "B", value: 2, caption: "c" } },
            { type: "Metric", props: { label: "C", value: 3, caption: "c" } },
            { type: "Metric", props: { label: "D", value: 4, caption: "c" } },
            makeTable("R3T", 9),
          ]),
          "R3T",
          9,
          "UNUSED",
          0
        );
        await checkMixedTile(
          "R6: 2Metrics(cap)+Table(9)",
          makeCir([
            { type: "Surface", props: { title: "T" }, children: [1, 2, 3] },
            { type: "Metric", props: { label: "M", value: 1, caption: "c" } },
            { type: "Metric", props: { label: "N", value: 2, caption: "c" } },
            makeTable("R4T", 9),
          ]),
          "R4T",
          9,
          "UNUSED",
          0
        );
        await checkMixedTile(
          "R6: 2Metrics(cap)+Table(2)",
          makeCir([
            { type: "Surface", props: { title: "T" }, children: [1, 2, 3] },
            { type: "Metric", props: { label: "M", value: 1, caption: "c" } },
            { type: "Metric", props: { label: "N", value: 2, caption: "c" } },
            makeTable("R5T", 2),
          ]),
          "R5T",
          2,
          "UNUSED",
          0
        );
      }
    }
  });

  it("starts rows on one line whatever leads them, and gives room to a drawing, never between the parts (R9)", async () => {
    await page.viewport(640, 700);
    const drawn = (
      payload: unknown,
      size: "small" | "medium" | "large",
      w: number,
      h: number
    ) =>
      render(
        <CommaI18nProvider locale={locale}>
          <div
            style={{ display: "flex", flexDirection: "column", width: w, height: h }}
          >
            <DeclarativeUiView
              payload={payload as never}
              size={size}
              locale="en"
              onSaveState={() => {}}
              onRequest={() => {}}
              onOpenLink={() => {}}
              onError={() => {}}
            />
          </div>
        </CommaI18nProvider>
      );
    // An icon, a face, a dot and nothing at all lead four rows.
    const leads = drawn(
      makeCir([
        headed([1]),
        { type: "List", children: idRange(2, 4) },
        rowOf("One", { icon: "git-pr" }),
        rowOf("Two", { people: ["Mia Chen"] }),
        rowOf("Three", { tone: "info" }),
        rowOf("Four"),
      ]),
      "large",
      320,
      320
    );
    for (const title of ["Two", "Three", "Four"])
      expect(Math.abs(leftOf(title) - leftOf("One")), title).toBeLessThanOrEqual(0.5);
    leads.unmount();

    // The plot takes what the figure leaves.
    const chart = drawn(
      makeCir([
        headed([1, 2]),
        metric("Load"),
        {
          type: "Chart",
          props: { chart: "line", labels: ["Mon", "Tue", "Wed"], values: [1, 3, 2] },
        },
      ]),
      "large",
      320,
      320
    );
    const tile = chart.container.querySelector("section")!.getBoundingClientRect();
    const named = page.getByText("Wed", { exact: true }).element();
    expect(
      Math.abs(named.getBoundingClientRect().bottom - (tile.bottom - 16))
    ).toBeLessThanOrEqual(1);
    chart.unmount();

    // The pages of a list of uneven rows are turned at one place.
    const paged = drawn(
      makeCir([
        headed([1]),
        { type: "List", children: idRange(2, 14) },
        ...makeItems(14, (i) => i % 3 === 0),
      ]),
      "large",
      320,
      320
    );
    const next = () =>
      paged.container.querySelector<HTMLButtonElement>('[aria-label="Next page"]')!;
    const foot = next().getBoundingClientRect().bottom;
    expect(foot).toBeLessThanOrEqual(320 - 15);
    act(() => next().click());
    expect(Math.abs(next().getBoundingClientRect().bottom - foot)).toBeLessThanOrEqual(
      0.5
    );
    paged.unmount();

    // A figure is never cut for its unit's sake.
    const wells = drawn(
      makeCir([
        headed([1]),
        { type: "Grid", props: { cols: 2 }, children: [2, 3] },
        { type: "Inset", children: [4] },
        { type: "Inset", children: [5] },
        { type: "Metric", props: { label: "A", value: 2140, unit: "users" } },
        { type: "Metric", props: { label: "B", value: 1873, unit: "users" } },
      ]),
      "small",
      154,
      154
    );
    const figure = page.getByText("2,140", { exact: true }).element();
    const holder = figure.parentElement!;
    expect(holder.scrollWidth).toBeLessThanOrEqual(Math.ceil(holder.clientWidth) + 1);
    wells.unmount();
  });

  it("shows edge-fade scroll chevrons only on overflowing sides of single-line Tabs and scrolls on click (R8)", async () => {
    await page.viewport(640, 500);

    // 1. Short tabs that fit within 320px: neither chevron renders
    {
      const payload = makeCir([
        { type: "Surface", props: { title: "Short Tabs" }, children: [1] },
        { type: "Tabs", props: { active: "a" }, children: [2, 3] },
        { type: "Tab", props: { id: "a", label: "Overview" }, children: [] },
        { type: "Tab", props: { id: "b", label: "Logs" }, children: [] },
      ]);
      const { container, unmount } = render(
        <CommaI18nProvider locale={locale}>
          <div style={{ display: "flex", flexDirection: "column", width: 320 }}>
            <DeclarativeUiView
              payload={payload as never}
              size="large"
              locale="en"
              onSaveState={() => {}}
              onRequest={() => {}}
              onOpenLink={() => {}}
              onError={() => {}}
              onExpand={() => {}}
            />
          </div>
        </CommaI18nProvider>
      );
      await act(nextFrame);
      expect(container.querySelector("[data-segmented-scroll-prev]")).toBeNull();
      expect(container.querySelector("[data-segmented-scroll-next]")).toBeNull();
      unmount();
    }

    // 2. Overflowing tabs in 260px: leftmost -> only right; click right -> scrolls & shows left;
    //    rightmost -> only left; click left back -> right reappears
    {
      const labels = [
        "All",
        "API Gateway",
        "Worker Pool",
        "Queue",
        "Search Index",
        "Billing",
        "Storage",
      ];
      const nodes: unknown[] = [
        { type: "Surface", props: { title: "Services" }, children: [1] },
        {
          type: "Tabs",
          props: { active: "t0" },
          children: idRange(2, labels.length),
        },
        ...labels.map((label, i) => ({
          type: "Tab",
          props: { id: `t${i}`, label },
          children: [],
        })),
      ];
      const { container, unmount } = render(
        <CommaI18nProvider locale={locale}>
          <div style={{ display: "flex", flexDirection: "column", width: 260 }}>
            <DeclarativeUiView
              payload={makeCir(nodes)}
              size="large"
              locale="en"
              onSaveState={() => {}}
              onRequest={() => {}}
              onOpenLink={() => {}}
              onError={() => {}}
              onExpand={() => {}}
            />
          </div>
        </CommaI18nProvider>
      );
      await act(nextFrame);
      const scroller = container.querySelector<HTMLElement>("[data-segmented-scroll]")!;
      expect(scroller).not.toBeNull();
      expect(scroller.scrollWidth).toBeGreaterThan(scroller.clientWidth + 4);

      // Leftmost: only right chevron visible & hit-testable
      expect(container.querySelector("[data-segmented-scroll-prev]")).toBeNull();
      const nextBtn = container.querySelector<HTMLButtonElement>(
        "[data-segmented-scroll-next]"
      );
      expect(nextBtn).not.toBeNull();
      const nb = nextBtn!.getBoundingClientRect();
      const hit = document.elementFromPoint(
        nb.left + nb.width / 2,
        nb.top + nb.height / 2
      );
      expect(hit !== null && nextBtn!.contains(hit)).toBe(true);

      // Click right chevron -> scrolls forward & reveals left chevron
      act(() => {
        nextBtn!.click();
      });
      await waitUntil(
        () =>
          scroller.scrollLeft > 10 &&
          container.querySelector("[data-segmented-scroll-prev]") !== null
      );
      expect(scroller.scrollLeft).toBeGreaterThan(10);
      expect(container.querySelector("[data-segmented-scroll-prev]")).not.toBeNull();

      // Advance until rightmost: right chevron disappears, left chevron stays
      for (let step = 0; step < 8; step++) {
        const btn = container.querySelector<HTMLButtonElement>(
          "[data-segmented-scroll-next]"
        );
        if (!btn) break;
        const prevLeft = scroller.scrollLeft;
        act(() => {
          btn.click();
        });
        await waitUntil(
          () =>
            scroller.scrollLeft > prevLeft + 5 ||
            container.querySelector("[data-segmented-scroll-next]") === null
        );
      }
      expect(container.querySelector("[data-segmented-scroll-next]")).toBeNull();
      const prevBtn = container.querySelector<HTMLButtonElement>(
        "[data-segmented-scroll-prev]"
      );
      expect(prevBtn).not.toBeNull();

      // Click left chevron -> scrolls back & right chevron reappears
      const atRight = scroller.scrollLeft;
      act(() => {
        prevBtn!.click();
      });
      await waitUntil(
        () =>
          scroller.scrollLeft < atRight - 5 &&
          container.querySelector("[data-segmented-scroll-next]") !== null
      );
      expect(scroller.scrollLeft).toBeLessThan(atRight - 5);
      expect(container.querySelector("[data-segmented-scroll-next]")).not.toBeNull();

      unmount();
    }
  });

  it("lays Medium Metric+Chart side-by-side, hides Small overflowing heading+chart groups whole, and contracts Small wide tables (PR 3C)", async () => {
    await page.viewport(640, 700);
    const drawn = (
      payload: unknown,
      size: "small" | "medium" | "large",
      w: number,
      h: number
    ) =>
      render(
        <CommaI18nProvider locale={locale}>
          <div
            style={{ display: "flex", flexDirection: "column", width: w, height: h }}
          >
            <DeclarativeUiView
              payload={payload as never}
              size={size}
              locale="en"
              onSaveState={() => {}}
              onRequest={() => {}}
              onOpenLink={() => {}}
              onError={() => {}}
            />
          </div>
        </CommaI18nProvider>
      );

    // 1. Medium Metric + Line Chart -> side-by-side (left metric, right full chart)
    const weightPayload = makeCir([
      { type: "Surface", props: { title: "Weight" }, children: [1, 2] },
      {
        type: "Metric",
        props: {
          value: "71.4",
          unit: "kg",
          delta: { value: "0.6 kg", direction: "down", good: true },
        },
      },
      {
        type: "Chart",
        props: {
          chart: "line",
          labels: ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"],
          values: [72.0, 71.8, 71.9, 71.6, 71.6, 71.5, 71.4],
        },
      },
    ]);
    const weightMed = drawn(weightPayload, "medium", 320, 154);
    await act(nextFrame);
    const tileRect = weightMed.container
      .querySelector("section")!
      .getBoundingClientRect();
    const valEl = page.getByText("71.4", { exact: true }).element() as HTMLElement;
    const monEl = page.getByText("Mon", { exact: true }).element() as HTMLElement;
    const sunEl = page.getByText("Sun", { exact: true }).element() as HTMLElement;
    const figEl = weightMed.container.querySelector("figure")!;
    expect(figEl.closest("[inert]")).toBeNull();
    expect(getComputedStyle(figEl).visibility).toBe("visible");
    const valRect = valEl.getBoundingClientRect();
    const figRect = figEl.getBoundingClientRect();
    const monRect = monEl.getBoundingClientRect();
    const sunRect = sunEl.getBoundingClientRect();
    expect(figRect.left).toBeGreaterThanOrEqual(valRect.right - 1);
    expect(figRect.width).toBeGreaterThan(100);
    expect(figRect.height).toBeGreaterThan(60);
    expect(monRect.bottom).toBeLessThanOrEqual(tileRect.bottom - 14);
    expect(sunRect.right).toBeLessThanOrEqual(tileRect.right - 14);
    weightMed.unmount();

    // 1b. Medium Metric + Gauge -> side-by-side without clipping
    const gaugeMed = drawn(
      makeCir([
        { type: "Surface", props: { title: "Battery" }, children: [1, 2] },
        {
          type: "Metric",
          props: { label: "Range", value: "318", unit: "km", caption: "Full at 18:40" },
        },
        {
          type: "Gauge",
          props: { value: 72, max: 100, valueText: "72%", label: "Charge" },
        },
      ]),
      "medium",
      320,
      154
    );
    await act(nextFrame);
    const gTile = gaugeMed.container.querySelector("section")!.getBoundingClientRect();
    const gMetric = page
      .getByText("318", { exact: true })
      .element()
      .getBoundingClientRect();
    const gPct = page
      .getByText("72%", { exact: true })
      .element()
      .getBoundingClientRect();
    expect(gPct.left).toBeGreaterThan(gMetric.right);
    expect(gPct.bottom).toBeLessThanOrEqual(gTile.bottom - 14);
    gaugeMed.unmount();

    // 1c. Small Weight (Metric + title-less line chart) still fits vertically with chart visible
    const weightSmall = drawn(weightPayload, "small", 154, 154);
    await act(nextFrame);
    const wsFig = weightSmall.container.querySelector("figure")!;
    expect(wsFig.closest("[inert]")).toBeNull();
    expect(getComputedStyle(wsFig).visibility).toBe("visible");
    weightSmall.unmount();

    // 2a. Small Traffic-style Tabs([Grid, Chart(title="Visitors by day")]) hides overflowing titled chart whole
    const trafficSmall = drawn(
      makeCir([
        { type: "Surface", props: { title: "Traffic" }, children: [1] },
        { type: "Tabs", props: { active: "overview" }, children: [2, 3] },
        { type: "Tab", props: { id: "overview", label: "Overview" }, children: [4, 7] },
        { type: "Tab", props: { id: "pages", label: "Pages" }, children: [8] },
        { type: "Grid", props: { cols: 2 }, children: [5, 6] },
        { type: "Metric", props: { label: "Visitors", value: 48210 } },
        { type: "Metric", props: { label: "Bounce", value: "38%" } },
        {
          type: "Chart",
          props: {
            chart: "bar",
            title: "Visitors by day",
            labels: ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"],
            values: [4100, 4800, 4400, 6200, 5600, 3200, 2900],
          },
        },
        { type: "List", children: [9, 10] },
        rowOf("/pricing", { meta: "12k" }),
        rowOf("/docs", { meta: "9k" }),
      ]),
      "small",
      154,
      154
    );
    await act(nextFrame);
    const visitorsEl = page
      .getByText("48,210", { exact: true })
      .element() as HTMLElement;
    expect(visitorsEl.closest("[inert]")).toBeNull();
    expect(getComputedStyle(visitorsEl).visibility).toBe("visible");
    const slicedTitle = page
      .getByText("Visitors by day", { exact: true })
      .element() as HTMLElement;
    expect(slicedTitle.closest("[inert]")).not.toBeNull();
    expect(getComputedStyle(slicedTitle).visibility).toBe("hidden");
    trafficSmall.unmount();

    // 2b. Small standalone [Metric, Text(role="label"), Chart] hides heading and chart as one group
    const groupedSmall = drawn(
      makeCir([
        { type: "Surface", props: { title: "Daily Load" }, children: [1, 2, 3] },
        { type: "Metric", props: { label: "Avg", value: "64%" } },
        { type: "Text", props: { role: "label", text: "Hourly trend" } },
        {
          type: "Chart",
          props: {
            chart: "bar",
            labels: ["1", "2", "3", "4"],
            values: [20, 40, 60, 50],
          },
        },
      ]),
      "small",
      154,
      154
    );
    await act(nextFrame);
    const avgEl = page.getByText("64%", { exact: true }).element() as HTMLElement;
    expect(avgEl.closest("[inert]")).toBeNull();
    const headEl = page.getByText("Hourly trend", { exact: true }).query();
    if (headEl) {
      expect(headEl.closest("[inert]")).not.toBeNull();
      expect(getComputedStyle(headEl).visibility).toBe("hidden");
    } else {
      expect(headEl).toBeNull();
    }
    groupedSmall.unmount();

    // 3. Small 4-column table contracts to Service + p95 with zero right-edge clipping of numeric values
    const latencyPayload = makeCir([
      { type: "Surface", props: { title: "Service latency" }, children: [1] },
      {
        type: "Table",
        props: {
          columns: ["Service", "Owner", "p95", "Errors"],
          rows: [
            ["checkout-api", "Kai", "182 ms", "0.02%"],
            ["search", "Mia", "96 ms", "0.11%"],
            ["billing-worker", "Lin", "1,204 ms", "1.8%"],
          ],
        },
      },
    ]);
    const latSmall = drawn(latencyPayload, "small", 154, 154);
    await act(nextFrame);
    const lsTile = latSmall.container.querySelector("section")!.getBoundingClientRect();
    const thTexts = Array.from(latSmall.container.querySelectorAll("th")).map(
      (th) => th.textContent
    );
    expect(thTexts).toEqual(["Service", "p95"]);
    const p95Val = page.getByText("182 ms", { exact: true }).element() as HTMLElement;
    const p95Rect = p95Val.getBoundingClientRect();
    expect(p95Rect.right).toBeLessThanOrEqual(lsTile.right - 14);
    expect(p95Val.scrollWidth).toBeLessThanOrEqual(Math.ceil(p95Val.clientWidth) + 1);
    const scroller = latSmall.container.querySelector("table")!.parentElement!;
    expect(scroller.scrollWidth).toBeLessThanOrEqual(
      Math.ceil(scroller.clientWidth) + 1
    );
    latSmall.unmount();

    // 4 & 5. Legacy v5 regular/large card (design-dna stars shape) stays non-empty at Medium (side-by-side, no footer)
    // and keeps its Sparkline visible in Small across 150px, 154px (Home grid), and 158px (Reply dock).
    const legacyStarsV5 = {
      version: 5 as const,
      summary: "design-dna stars",
      view: {
        type: "surface" as const,
        title: "design-dna stars",
        observedAt: "2026-12-30T02:54:00Z",
        children: [
          {
            type: "metric" as const,
            label: "GitHub Stars",
            value: "1,248",
            delta: { value: "+42", direction: "up" as const, good: true },
            when: "$size=regular",
          },
          {
            type: "chart" as const,
            chart: "line" as const,
            labels: ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"],
            values: [1180, 1192, 1205, 1218, 1226, 1235, 1248],
            when: "$size=regular",
          },
          {
            type: "grid" as const,
            cols: 2,
            when: "$size=large|expanded",
            children: [
              {
                type: "metric" as const,
                label: "Stars",
                value: "1,248",
                delta: { value: "+42", direction: "up" as const, good: true },
              },
              { type: "metric" as const, label: "Forks", value: "184" },
            ],
          },
          {
            type: "table" as const,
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
    for (const h of [150, 154, 158]) {
      const starsSmall = drawn(legacyStarsV5 as unknown as CirPayload, "small", 154, h);
      await act(nextFrame);
      const fig = starsSmall.container.querySelector("figure")!;
      expect(fig, `small height ${h}`).toBeTruthy();
      expect(fig.closest("[inert]"), `small height ${h} not inert`).toBeNull();
      expect(getComputedStyle(fig).visibility).toBe("visible");
      expect(fig.getBoundingClientRect().height).toBeGreaterThanOrEqual(20);
      starsSmall.unmount();
    }

    const starsMed = drawn(legacyStarsV5 as unknown as CirPayload, "medium", 320, 154);
    await act(nextFrame);
    const smVal = page.getByText("1,248", { exact: true }).element() as HTMLElement;
    const smFig = starsMed.container.querySelector("figure")!;
    expect(smVal.closest("[inert]")).toBeNull();
    expect(smFig.closest("[inert]")).toBeNull();
    expect(smFig.getBoundingClientRect().left).toBeGreaterThanOrEqual(
      smVal.getBoundingClientRect().right - 2
    );
    expect(starsMed.container.querySelector("footer")).toBeNull();
    starsMed.unmount();

    // 6. R2: Surface -> Match -> Stack -> [Metric, Chart] expands cleanly in Medium (side-by-side) & Small (150/154/158px)
    const matchStackCir = makeCir([
      { type: "Surface", props: { title: "Weight" }, children: [1] },
      { type: "Match", cases: { regular: 2, large: 2 } },
      { type: "Stack", children: [3, 4] },
      {
        type: "Metric",
        props: {
          label: "Current",
          value: "71.4",
          unit: "kg",
          delta: { value: "0.6 kg", direction: "down", good: true },
        },
      },
      {
        type: "Chart",
        props: {
          chart: "line",
          labels: ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"],
          values: [72.0, 71.8, 71.9, 71.6, 71.6, 71.5, 71.4],
        },
      },
    ]);
    const msMed = drawn(matchStackCir, "medium", 320, 154);
    await act(nextFrame);
    const msVal = page.getByText("71.4", { exact: true }).element() as HTMLElement;
    const msFig = msMed.container.querySelector("figure")!;
    expect(msFig).toBeTruthy();
    expect(msFig.closest("[inert]")).toBeNull();
    expect(msFig.getBoundingClientRect().left).toBeGreaterThanOrEqual(
      msVal.getBoundingClientRect().right - 2
    );
    msMed.unmount();

    for (const h of [150, 154, 158]) {
      const msSm = drawn(matchStackCir, "small", 154, h);
      await act(nextFrame);
      const fig = msSm.container.querySelector("figure")!;
      expect(fig, `Match->Stack small ${h}px`).toBeTruthy();
      expect(fig.closest("[inert]"), `Match->Stack small ${h}px visible`).toBeNull();
      expect(fig.getBoundingClientRect().height).toBeGreaterThanOrEqual(24);
      msSm.unmount();
    }

    // 7. R2: Small 2-col table prevents col 0 collapsing to 0px (both plain-text 50/50 and long numeric cap)
    const plainTwoCol = makeCir([
      { type: "Surface", props: { title: "Owners" }, children: [1] },
      {
        type: "Table",
        props: {
          columns: ["Service", "Description"],
          rows: [
            ["checkout-gateway-service", "Handles global card settlement retries"],
            ["search-index-pipeline", "Streams embeddings to regional clusters"],
          ],
        },
      },
    ]);
    const ptSm = drawn(plainTwoCol, "small", 154, 154);
    await act(nextFrame);
    const ptCells = Array.from(
      ptSm.container.querySelectorAll("tbody tr:first-child td")
    );
    expect(ptCells.length).toBe(2);
    expect(ptCells[0]!.getBoundingClientRect().width).toBeGreaterThanOrEqual(40);
    expect(ptCells[1]!.getBoundingClientRect().width).toBeGreaterThanOrEqual(40);
    ptSm.unmount();

    const longNumTwoCol = makeCir([
      { type: "Surface", props: { title: "Counters" }, children: [1] },
      {
        type: "Table",
        props: {
          columns: ["Service", "Throughput"],
          rows: [["checkout-api", "12345678901234567890 ms"]],
        },
      },
    ]);
    const lnSm = drawn(longNumTwoCol, "small", 154, 154);
    await act(nextFrame);
    const lnCells = Array.from(
      lnSm.container.querySelectorAll("tbody tr:first-child td")
    );
    expect(lnCells.length).toBe(2);
    expect(lnCells[0]!.getBoundingClientRect().width).toBeGreaterThanOrEqual(28);
    const lnScroller = lnSm.container.querySelector("table")!.parentElement!;
    expect(lnScroller.scrollWidth).toBeLessThanOrEqual(
      Math.ceil(lnScroller.clientWidth) + 1
    );
    lnSm.unmount();

    // 8. R3: Narrow Small 2-col Grid table keeps col 0 >= 28px (no hardcoded 40px secondary floor)
    const narrowGridCir = makeCir([
      { type: "Surface", props: { title: "Narrow" }, children: [1] },
      { type: "Grid", props: { cols: 2 }, children: [2, 3] },
      {
        type: "Table",
        props: {
          columns: ["Svc", "p95"],
          rows: [["checkout-api", "1234567890 ms"]],
        },
      },
      { type: "Metric", props: { value: "99%" } },
    ]);
    const ngSm = drawn(narrowGridCir, "small", 154, 154);
    await act(nextFrame);
    const ngCells = Array.from(
      ngSm.container.querySelectorAll("tbody tr:first-child td")
    );
    expect(ngCells.length).toBe(2);
    expect(ngCells[0]!.getBoundingClientRect().width).toBeGreaterThanOrEqual(28);
    ngSm.unmount();

    // 9. R3: Large <-> Expanded and first-keystroke sibling `when` toggle preserve Input DOM identity & focus
    const focusCir = {
      version: 6,
      format: "cir/1",
      summary: "Focus",
      clock: "none",
      consts: [""],
      data: {},
      state: { draft: { type: "string", init: "", persist: true } },
      exprs: [
        ["neq", ["state", "draft"], ""],
        ["env", "event"],
      ],
      handlers: [[["set", "draft", 1]]],
      nodes: [
        { type: "Surface", props: { title: "Notes" }, children: [1] },
        { type: "Match", cases: { regular: 2, large: 2 } },
        { type: "Stack", children: [3, 4] },
        { type: "Text", when: 0, props: { text: "Draft active" } },
        {
          type: "Input",
          props: {
            label: "Note",
            placeholder: "Type here",
            value: { $expr: ["state", "draft"] },
          },
          onChange: 0,
        },
      ],
      root: 0,
    } as never;
    const focusRender = render(
      <CommaI18nProvider locale={locale}>
        <div style={{ display: "flex", width: 320, height: 320 }}>
          <DeclarativeUiView
            payload={focusCir}
            size="large"
            locale="en"
            onSaveState={() => {}}
            onRequest={() => {}}
            onOpenLink={() => {}}
            onError={() => {}}
          />
        </div>
      </CommaI18nProvider>
    );
    await act(nextFrame);
    const inputEl = focusRender.container.querySelector("input") as HTMLInputElement;
    expect(inputEl).toBeTruthy();
    inputEl.focus();
    expect(document.activeElement).toBe(inputEl);
    await userEvent.type(inputEl, "a");
    await act(nextFrame);
    expect(focusRender.container.textContent).toContain("Draft active");
    expect(focusRender.container.querySelector("input")).toBe(inputEl);
    expect(document.activeElement).toBe(inputEl);
    focusRender.rerender(
      <CommaI18nProvider locale={locale}>
        <div style={{ display: "flex", width: 440 }}>
          <DeclarativeUiView
            payload={focusCir}
            size="expanded"
            locale="en"
            onSaveState={() => {}}
            onRequest={() => {}}
            onOpenLink={() => {}}
            onError={() => {}}
          />
        </div>
      </CommaI18nProvider>
    );
    await act(nextFrame);
    expect(focusRender.container.querySelector("input")).toBe(inputEl);
    expect(document.activeElement).toBe(inputEl);
    focusRender.unmount();
  });

  it("aligns marker=bar rails across sibling Lists and keeps lead-less Lists at 0px (Weekday plan)", async () => {
    const weekdayCir = makeCir([
      { type: "Surface", props: { title: "Weekday plan" }, children: [1, 2, 3, 4] },
      {
        type: "List",
        props: {
          marker: "bar",
          items: [
            {
              lead: "Tue Dec 29",
              title: "AFK All-Hands",
              subtitle: "11:00–11:30 · Past",
            },
            {
              lead: "Wed Dec 30",
              title: "Technical Design Meeting",
              subtitle: "11:00–12:00",
            },
            {
              lead: "Thu Dec 31",
              title: "Cue Team's Stand-up",
              subtitle: "11:00–11:30 · New Year's Eve",
            },
            {
              lead: "Fri Jan 1",
              title: "Stand-up RSVP",
              subtitle: "11:00–11:30 · Confirm",
              tone: "warning",
            },
            { lead: "Mon Jan 4", title: "Monday Sync", subtitle: "11:00–11:30" },
            { lead: "Tue Jan 5", title: "Tuesday Review", subtitle: "11:00–11:30" },
          ],
        },
      },
      { type: "Text", props: { text: "Suggestions · Not booked", role: "heading" } },
      {
        type: "List",
        props: {
          marker: "bar",
          items: [
            {
              lead: "09:00–10:30",
              title: "Optional morning focus",
              subtitle: "Dec 30–31 and Jan 4–5",
            },
            {
              lead: "10:45–11:00",
              title: "Prepare for the meeting",
              subtitle: "Bring a design question",
            },
            {
              lead: "After meeting",
              title: "Leave 10 minutes for notes",
              subtitle: "Until 12:10",
            },
            {
              title: "Mixed row without lead",
              subtitle: "Still aligns on the same rail",
            },
          ],
        },
      },
      {
        type: "List",
        props: {
          marker: "bar",
          items: [
            { title: "Leadless list item", subtitle: "No lead column allocated" },
          ],
        },
      },
    ]);

    const { container } = render(
      <CommaI18nProvider locale={locale}>
        <div style={{ width: "440px" }}>
          <DeclarativeUiView
            payload={weekdayCir}
            size="expanded"
            locale="en"
            onSaveState={() => {}}
            onRequest={() => {}}
            onOpenLink={() => {}}
            onError={() => {}}
          />
        </div>
      </CommaI18nProvider>
    );
    await act(nextFrame);

    const lists = Array.from(container.querySelectorAll("ul"));
    expect(lists.length).toBe(3);

    // Lists 0 and 1 share one alignment scope; every bar across all rows must share the exact same left x (< 0.5px).
    const alignedBars = [
      ...Array.from(lists[0]!.querySelectorAll("[data-cir-bar]")),
      ...Array.from(lists[1]!.querySelectorAll("[data-cir-bar]")),
    ];
    expect(alignedBars.length).toBe(10);
    const barLefts = alignedBars.map((el) => el.getBoundingClientRect().left);
    const minLeft = Math.min(...barLefts);
    const maxLeft = Math.max(...barLefts);
    expect(maxLeft - minLeft).toBeLessThan(0.5);

    // List 2 has no leads at all: 0px lead slot overhead, bar sits flush left compared to Lists 0 & 1.
    expect(lists[2]!.querySelectorAll("[data-cir-lead-slot]").length).toBe(0);
    const leadlessBar = lists[2]!.querySelector("[data-cir-bar]");
    expect(leadlessBar).toBeTruthy();
    expect(leadlessBar!.getBoundingClientRect().left).toBeLessThan(minLeft - 30);
  });

  it("handles Tabs + dynamic each + CJK + Emoji ZWJ without over-inflating lead width", async () => {
    const cir = {
      version: 6,
      format: "cir/1",
      summary: "Tabs & Emoji",
      clock: "none",
      consts: [],
      data: {
        rows: [
          { lead: "👨‍👩‍👧‍👦", title: "Family emoji ZWJ" },
          { lead: "上午十点", title: "CJK label" },
        ],
      },
      state: {},
      exprs: [
        ["data", "rows"],
        ["get", ["item"], "lead"],
        ["get", ["item"], "title"],
      ],
      handlers: [],
      nodes: [
        { type: "Surface", props: { title: "Dynamic Tabs" }, children: [1] },
        { type: "Tabs", props: { id: "t" }, children: [2, 3] },
        { type: "Tab", props: { id: "a", label: "Tab A" }, children: [4] },
        { type: "Tab", props: { id: "b", label: "Tab B" }, children: [5] },
        {
          type: "List",
          props: { marker: "bar" },
          each: { listExpr: 0, templateNode: 6 },
        },
        {
          type: "List",
          props: {
            marker: "bar",
            items: [{ lead: "09:00–10:30", title: "Tab B item" }],
          },
        },
        {
          type: "Item",
          props: {
            lead: { $expr: 1 },
            title: { $expr: 2 },
          },
        },
      ],
      root: 0,
    } as never;

    const { container } = render(
      <CommaI18nProvider locale={locale}>
        <div style={{ width: "440px" }}>
          <DeclarativeUiView
            payload={cir}
            size="expanded"
            locale="en"
            onSaveState={() => {}}
            onRequest={() => {}}
            onOpenLink={() => {}}
            onError={() => {}}
          />
        </div>
      </CommaI18nProvider>
    );
    await act(nextFrame);

    const barTabA = container.querySelector("[data-cir-bar]")!;
    const leadSlotTabA = container.querySelector("[data-cir-lead-slot]")!;
    const leftTabA = barTabA.getBoundingClientRect().left;
    const widthTabA = leadSlotTabA.getBoundingClientRect().width;
    // Emoji ZWJ is 1 grapheme, Tab B's "09:00–10:30" is ~70px; must not blow up to 80px+ from ZWJ codepoints.
    expect(widthTabA).toBeGreaterThanOrEqual(40);
    expect(widthTabA).toBeLessThan(82);

    // Switching to Tab B keeps the bar left coordinate identical (no jump across tabs).
    await userEvent.click(page.getByRole("button", { name: "Tab B" }));
    await act(nextFrame);
    const leftTabB = container
      .querySelector("[data-cir-bar]")!
      .getBoundingClientRect().left;
    expect(Math.abs(leftTabB - leftTabA)).toBeLessThan(0.5);
  });

  it("isolates narrow Grid column scopes and caps lead width by container ratio", async () => {
    const cir = makeCir([
      { type: "Surface", props: { title: "Grid Scope" }, children: [1, 2] },
      {
        type: "List",
        props: {
          marker: "bar",
          items: [{ lead: "After meeting", title: "Outer wide lead" }],
        },
      },
      { type: "Grid", props: { cols: 2 }, children: [3, 4] },
      {
        type: "List",
        props: {
          marker: "bar",
          items: [{ lead: "10:00", title: "Left grid item title" }],
        },
      },
      {
        type: "List",
        props: {
          marker: "bar",
          items: [
            { lead: "Super extremely long lead label", title: "Right grid item title" },
          ],
        },
      },
    ]);

    const { container } = render(
      <CommaI18nProvider locale={locale}>
        <div style={{ width: "440px" }}>
          <DeclarativeUiView
            payload={cir}
            size="expanded"
            locale="en"
            onSaveState={() => {}}
            onRequest={() => {}}
            onOpenLink={() => {}}
            onError={() => {}}
          />
        </div>
      </CommaI18nProvider>
    );
    await act(nextFrame);

    const lists = Array.from(container.querySelectorAll("ul"));
    expect(lists.length).toBe(3);
    const outerSlotW = lists[0]!
      .querySelector("[data-cir-lead-slot]")!
      .getBoundingClientRect().width;
    const leftGridSlotW = lists[1]!
      .querySelector("[data-cir-lead-slot]")!
      .getBoundingClientRect().width;
    const rightGridSlotW = lists[2]!
      .querySelector("[data-cir-lead-slot]")!
      .getBoundingClientRect().width;

    // Left grid column has short "10:00" and must NOT inherit outer "After meeting" width.
    expect(leftGridSlotW).toBeLessThan(outerSlotW);
    // Right grid column caps to <= 32% of half-width (~62px), leaving plenty of room for the title.
    expect(rightGridSlotW).toBeLessThanOrEqual(72);
    const rightTitleRect = page
      .getByText("Right grid item title", { exact: true })
      .element()
      .getBoundingClientRect();
    expect(rightTitleRect.width).toBeGreaterThan(60);
  });

  it("skips collapsed Collapse leads until expanded at runtime", async () => {
    const cir = makeCir([
      { type: "Surface", props: { title: "Collapse Scope" }, children: [1, 2] },
      {
        type: "List",
        props: {
          marker: "bar",
          items: [{ lead: "9:00", title: "Outer short" }],
        },
      },
      {
        type: "Collapse",
        props: { title: "More schedule", open: false },
        children: [3],
      },
      {
        type: "List",
        props: {
          marker: "bar",
          items: [{ lead: "After meeting", title: "Inner wide" }],
        },
      },
    ]);

    const { container } = render(
      <CommaI18nProvider locale={locale}>
        <div style={{ width: "440px" }}>
          <DeclarativeUiView
            payload={cir}
            size="expanded"
            locale="en"
            onSaveState={() => {}}
            onRequest={() => {}}
            onOpenLink={() => {}}
            onError={() => {}}
          />
        </div>
      </CommaI18nProvider>
    );
    await act(nextFrame);

    const beforeSlotW = container
      .querySelector("[data-cir-lead-slot]")!
      .getBoundingClientRect().width;
    expect(beforeSlotW).toBeLessThan(55);

    // Click to expand Collapse: inner wide lead joins the scope and both lists align.
    await userEvent.click(page.getByRole("button", { name: /More schedule/i }));
    await act(nextFrame);
    for (const anim of container.getAnimations({ subtree: true })) {
      anim.finish();
    }
    await act(nextFrame);

    const bars = Array.from(container.querySelectorAll("[data-cir-bar]"));
    expect(bars.length).toBe(2);
    const afterSlotW = container
      .querySelector("[data-cir-lead-slot]")!
      .getBoundingClientRect().width;
    expect(afterSlotW).toBeGreaterThan(beforeSlotW + 15);
    expect(
      Math.abs(
        bars[0]!.getBoundingClientRect().left - bars[1]!.getBoundingClientRect().left
      )
    ).toBeLessThan(0.5);
  });

  it("keeps bar.left stable with zero drift across paginated list pages", async () => {
    const cir = makeCir([
      { type: "Surface", props: { title: "Paginated" }, children: [1] },
      {
        type: "List",
        props: {
          marker: "bar",
          items: [
            { lead: "9:00", title: "Row 1" },
            { lead: "9:15", title: "Row 2" },
            { lead: "9:30", title: "Row 3" },
            { lead: "9:45", title: "Row 4" },
            { lead: "10:00", title: "Row 5" },
            { lead: "After meeting", title: "Row 6 on page 2" },
          ],
        },
      },
    ]);

    const { container } = render(
      <CommaI18nProvider locale={locale}>
        <div style={{ width: "440px" }}>
          <DeclarativeUiView
            payload={cir}
            size="chat"
            locale="en"
            onSaveState={() => {}}
            onRequest={() => {}}
            onOpenLink={() => {}}
            onError={() => {}}
          />
        </div>
      </CommaI18nProvider>
    );
    await act(nextFrame);

    const page1BarLeft = container
      .querySelector("[data-cir-bar]")!
      .getBoundingClientRect().left;
    await userEvent.click(page.getByRole("button", { name: "Next page" }));
    await act(nextFrame);
    const page2BarLeft = container
      .querySelector("[data-cir-bar]")!
      .getBoundingClientRect().left;
    expect(Math.abs(page2BarLeft - page1BarLeft)).toBeLessThan(0.5);
  });

  it("enforces Small 3-row scan cap, spanStart, and single-line ellipsis", async () => {
    const cir = makeCir([
      { type: "Surface", props: { title: "Small Tile" }, children: [1] },
      {
        type: "List",
        props: {
          marker: "bar",
          items: [
            { lead: "09:00–10:30", title: "Row 1" },
            { lead: "10:45–11:00", title: "Row 2" },
            { lead: "11:15–12:00", title: "Row 3" },
            { lead: "Very long fourth row lead", title: "Row 4 clipped" },
          ],
        },
      },
    ]);

    const { container } = render(
      <CommaI18nProvider locale={locale}>
        <div style={{ display: "flex", width: "172px", height: "172px" }}>
          <DeclarativeUiView
            payload={cir}
            size="small"
            locale="en"
            onSaveState={() => {}}
            onRequest={() => {}}
            onOpenLink={() => {}}
            onError={() => {}}
          />
        </div>
      </CommaI18nProvider>
    );
    await act(nextFrame);

    // spanStart reduces "09:00–10:30" to "09:00" and 4th row is ignored in Small scan (<= 45px, not 72px).
    const slot = container.querySelector("[data-cir-lead-slot]")!;
    expect(slot.textContent).toBe("09:00");
    expect(slot.getBoundingClientRect().width).toBeLessThan(55);
  });

  it("caps Row each columns by expanded visible count and filters hidden Tab.when cleanly", async () => {
    const cir = {
      version: 6 as const,
      format: "cir/1" as const,
      summary: "RowEachAndHiddenTab",
      clock: "none" as const,
      consts: [],
      data: {
        cols: [
          { lead: "Super extremely wide dynamic column lead A", title: "Col A" },
          { lead: "Super extremely wide dynamic column lead B", title: "Col B" },
          { lead: "Super extremely wide dynamic column lead C", title: "Col C" },
        ],
      },
      state: {},
      exprs: [
        ["data", "cols"],
        ["get", ["item"], "lead"],
        ["get", ["item"], "title"],
        ["lit", false],
      ],
      handlers: [],
      nodes: [
        {
          type: "Surface",
          props: { title: "Row Each Scope" },
          children: [1, 4],
        },
        {
          type: "Row",
          props: { wrap: false },
          each: { listExpr: 0, templateNode: 2 },
        },
        { type: "List", props: { marker: "bar" }, children: [3] },
        { type: "Item", props: { lead: { $expr: 1 }, title: { $expr: 2 } } },
        { type: "Tabs", props: { id: "ht" }, children: [5, 6] },
        {
          type: "Tab",
          when: 3,
          props: { id: "hidden", label: "Hidden Tab" },
          children: [7],
        },
        {
          type: "Tab",
          props: { id: "shown", label: "Shown Tab" },
          children: [8, 9],
        },
        {
          type: "List",
          props: {
            marker: "bar",
            items: [{ lead: "Hidden wide lead", title: "Hidden row" }],
          },
        },
        {
          type: "List",
          props: { marker: "bar", items: [{ lead: "9:00", title: "Shown short" }] },
        },
        {
          type: "Collapse",
          props: { title: "Extra", open: false },
          children: [10],
        },
        {
          type: "List",
          props: {
            marker: "bar",
            items: [{ lead: "After meeting", title: "Shown expanded" }],
          },
        },
      ],
      root: 0,
    } as unknown as CirPayload;

    const { container } = render(
      <CommaI18nProvider locale={locale}>
        <div style={{ width: "440px" }}>
          <DeclarativeUiView
            payload={cir}
            size="chat"
            locale="en"
            onSaveState={() => {}}
            onRequest={() => {}}
            onOpenLink={() => {}}
            onError={() => {}}
          />
        </div>
      </CommaI18nProvider>
    );
    await act(nextFrame);

    // 1. Row each expanded to 3 columns -> childRoom ~114px -> ratio cap ~36 -> clamped to 40px (not 96px).
    const allSlots = Array.from(container.querySelectorAll("[data-cir-lead-slot]"));
    const rowSlotW = allSlots[0]!.getBoundingClientRect().width;
    expect(rowSlotW).toBeLessThanOrEqual(45);

    // 2. Hidden Tab must not render in tab bar; Shown Tab's Collapse must align when opened.
    expect(container.textContent).not.toContain("Hidden Tab");
    expect(container.textContent).toContain("Shown Tab");
    const tabSlotBefore = allSlots[3]!.getBoundingClientRect().width;
    await userEvent.click(page.getByRole("button", { name: /Extra/i }));
    await act(nextFrame);
    const tabSlotsAfter = Array.from(
      container.querySelectorAll("[role='tabpanel'] [data-cir-lead-slot]")
    );
    expect(tabSlotsAfter.length).toBe(2);
    expect(tabSlotsAfter[0]!.getBoundingClientRect().width).toBeGreaterThan(
      tabSlotBefore + 15
    );
    expect(
      Math.abs(
        tabSlotsAfter[0]!.getBoundingClientRect().width -
          tabSlotsAfter[1]!.getBoundingClientRect().width
      )
    ).toBeLessThan(0.5);
  });

  it("aligns Small tile unwrapped Stack Collapse localUi path with scope scan", async () => {
    const cir = makeCir([
      { type: "Surface", props: { title: "Small Stack" }, children: [1] },
      { type: "Stack", children: [2, 3] },
      {
        type: "List",
        props: { marker: "bar", items: [{ lead: "9:00", title: "Top" }] },
      },
      { type: "Collapse", props: { title: "More", open: false }, children: [4] },
      {
        type: "List",
        props: { marker: "bar", items: [{ lead: "After meeting", title: "Inside" }] },
      },
    ]);

    const { container } = render(
      <CommaI18nProvider locale={locale}>
        <div style={{ display: "flex", width: "172px", height: "260px" }}>
          <DeclarativeUiView
            payload={cir}
            size="small"
            locale="en"
            onSaveState={() => {}}
            onRequest={() => {}}
            onOpenLink={() => {}}
            onError={() => {}}
          />
        </div>
      </CommaI18nProvider>
    );
    await act(nextFrame);

    const beforeW = container
      .querySelector("[data-cir-lead-slot]")!
      .getBoundingClientRect().width;
    await userEvent.click(page.getByRole("button", { name: /More/i }));
    await act(nextFrame);
    const afterSlots = Array.from(container.querySelectorAll("[data-cir-lead-slot]"));
    expect(afterSlots.length).toBe(2);
    expect(afterSlots[0]!.getBoundingClientRect().width).toBeGreaterThan(beforeW + 10);
  });
});

function makeSalesPayload(orders: string): DeclarativeUiPayload {
  return {
    version: 5,
    summary: "Sales",
    view: {
      type: "surface",
      title: "Sales",
      children: [
        {
          type: "grid",
          cols: 2,
          children: [
            { type: "metric", label: "Orders", value: orders },
            { type: "metric", label: "Revenue", value: "$2,280" },
          ],
        },
      ],
    },
  };
}

function ProdWidgetHost({
  width,
  maxHeight,
  height,
  children,
}: {
  width: number;
  maxHeight?: number;
  height?: number;
  children: React.ReactNode;
}) {
  return (
    <div
      className="comma-widget-body"
      data-widget-body=""
      style={{
        display: "flex",
        flexDirection: "column",
        width,
        ...(maxHeight !== undefined ? { maxHeight } : {}),
        ...(height !== undefined ? { height } : {}),
      }}
    >
      <div className="comma-widget-content flex min-h-0 flex-1 flex-col">
        <div className="comma-chat-widget flex min-h-0 flex-1 flex-col">{children}</div>
      </div>
    </div>
  );
}

describe("DeclarativeUiView tile height budget, Stage 4 metric fit, and Grid rolling lock (real browser)", () => {
  it("unmounts overflowing groups deterministically with zero dead whitespace and aligned more button", async () => {
    await page.viewport(480, 420);
    let expanded = 0;
    const agendaPayload: DeclarativeUiPayload = {
      version: 5,
      summary: "Today Agenda",
      view: {
        type: "surface",
        title: "Today Agenda",
        children: [
          {
            type: "grid",
            cols: 4,
            children: [
              { type: "metric", label: "Due", value: 4 },
              { type: "metric", label: "Meetings", value: 3 },
              { type: "metric", label: "Done", value: 7 },
              { type: "metric", label: "Blocked", value: 1 },
            ],
          },
          { type: "divider" },
          { type: "text", role: "label", text: "Priority Tasks" },
          {
            type: "list",
            items: [
              { title: "Finalize Q3 API spec", meta: "10:00" },
              { title: "Review PR from lin@example.com", meta: "11:30" },
            ],
          },
          { type: "divider" },
          { type: "text", role: "label", text: "Upcoming Meetings" },
          {
            type: "list",
            items: [
              { title: "Weekly Design Review", lead: "14:30" },
              { title: "Backend Sync", lead: "16:00" },
            ],
          },
        ],
      },
    };
    const { container } = render(
      <CommaI18nProvider locale={locale}>
        <div
          style={{
            display: "flex",
            flexDirection: "column",
            width: 320,
            maxHeight: 220,
          }}
        >
          <DeclarativeUiView
            payload={agendaPayload}
            size="large"
            locale="en"
            onExpand={() => {
              expanded += 1;
            }}
            onSaveState={() => {}}
            onRequest={() => {}}
            onOpenLink={() => {}}
            onError={() => {}}
          />
        </div>
      </CommaI18nProvider>
    );
    await act(nextFrame);
    await act(nextFrame);

    // Overflowing second section must be unmounted (zero inert dead whitespace) and replaced by a more button.
    expect(container.querySelector("[inert]")).toBeNull();
    expect(container.textContent).not.toContain("Upcoming Meetings");
    const moreBtn = page
      .getByRole("button", { name: /more/i })
      .element() as HTMLButtonElement;
    expect(moreBtn).toBeTruthy();
    const dueEl = page.getByText("Due", { exact: true }).element();
    // Button text ink left edge aligns with body left edge (button has -ml-sm + px-sm).
    const moreRange = document.createRange();
    moreRange.selectNodeContents(moreBtn);
    expect(
      Math.abs(
        moreRange.getBoundingClientRect().left - dueEl.getBoundingClientRect().left
      )
    ).toBeLessThanOrEqual(1.5);
    await userEvent.click(moreBtn);
    expect(expanded).toBe(1);
  });

  it("folds 4-col ultra-long metric grid down to 1 column and shrinks proportionally without clipping", async () => {
    await page.viewport(480, 420);
    const ultraPayload: DeclarativeUiPayload = {
      version: 5,
      summary: "Treasury",
      view: {
        type: "surface",
        title: "Treasury",
        children: [
          {
            type: "grid",
            cols: 4,
            children: [
              { type: "metric", label: "Total Assets", value: "$1,234,567,890,123.45" },
              { type: "metric", label: "Liquid Cash", value: "$987,654,321.00" },
            ],
          },
        ],
      },
    };
    const { container } = render(
      <CommaI18nProvider locale={locale}>
        <div
          style={{
            display: "flex",
            flexDirection: "column",
            width: 240,
            maxHeight: 260,
          }}
        >
          <DeclarativeUiView
            payload={ultraPayload}
            size="large"
            locale="en"
            onSaveState={() => {}}
            onRequest={() => {}}
            onOpenLink={() => {}}
            onError={() => {}}
          />
        </div>
      </CommaI18nProvider>
    );
    await act(nextFrame);
    await act(nextFrame);

    const gridEl = container.querySelector(
      "[style*='grid-template-columns']"
    ) as HTMLElement;
    expect(gridEl.style.gridTemplateColumns).toMatch(
      /^repeat\(1, minmax\(0(px)?, 1fr\)\)$/
    );
    const longEl = page.getByText("$1,234,567,890,123.45").element() as HTMLElement;
    const cellRect = gridEl.getBoundingClientRect();
    expect(longEl.getBoundingClientRect().width).toBeLessThanOrEqual(
      cellRect.width + 1
    );
  });

  it("keeps sibling metrics in the same Grid at identical font size across refresh", async () => {
    await page.viewport(480, 420);
    const view = render(
      <CommaI18nProvider locale={locale}>
        <div style={{ display: "flex", flexDirection: "column", width: 260 }}>
          <DeclarativeUiView
            payload={makeSalesPayload("$12,580")}
            size="large"
            locale="en"
            onSaveState={() => {}}
            onRequest={() => {}}
            onOpenLink={() => {}}
            onError={() => {}}
          />
        </div>
      </CommaI18nProvider>
    );
    await act(nextFrame);
    view.rerender(
      <CommaI18nProvider locale={locale}>
        <div style={{ display: "flex", flexDirection: "column", width: 260 }}>
          <DeclarativeUiView
            payload={makeSalesPayload("$980")}
            size="large"
            locale="en"
            onSaveState={() => {}}
            onRequest={() => {}}
            onOpenLink={() => {}}
            onError={() => {}}
          />
        </div>
      </CommaI18nProvider>
    );
    await act(nextFrame);
    const metricVals = Array.from(
      view.container.querySelectorAll<HTMLElement>("span[aria-label]")
    );
    expect(metricVals.length).toBe(2);
    expect(getComputedStyle(metricVals[0]!).fontSize).toBe(
      getComputedStyle(metricVals[1]!).fontSize
    );
  });

  it("activates computeVisibleBudget through 4-layer prod .comma-widget-body DOM for Large/Medium Today Agenda and 5-group Large", async () => {
    await page.viewport(480, 520);
    const agendaPayload: DeclarativeUiPayload = {
      version: 5,
      summary: "Today Agenda",
      view: {
        type: "surface",
        title: "Today Agenda",
        children: [
          {
            type: "grid",
            cols: 4,
            children: [
              { type: "metric", label: "Due", value: 4 },
              { type: "metric", label: "Meetings", value: 3 },
              { type: "metric", label: "Done", value: 7 },
              { type: "metric", label: "Blocked", value: 1 },
            ],
          },
          { type: "divider" },
          {
            type: "inset",
            children: [
              {
                type: "text",
                role: "caption",
                text: "Focus window 14:00-16:00 · 2 tasks due",
              },
            ],
          },
          { type: "text", role: "label", text: "Priority Tasks" },
          {
            type: "list",
            items: [
              {
                title: "Finalize Q3 API spec",
                subtitle: "Design review",
                meta: "10:00",
              },
              {
                title: "Review PR from lin@example.com",
                subtitle: "CI checks",
                meta: "11:30",
              },
            ],
          },
          { type: "divider" },
          { type: "text", role: "label", text: "Upcoming Meetings" },
          {
            type: "list",
            items: [
              { title: "Weekly Design Review", lead: "14:30" },
              { title: "Backend Sync", lead: "16:00" },
            ],
          },
        ],
      },
    };
    for (const cfg of [
      { size: "large" as const, maxHeight: 320 },
      { size: "medium" as const, maxHeight: 154 },
    ]) {
      const { container, unmount } = render(
        <CommaI18nProvider locale={locale}>
          <ProdWidgetHost width={320} maxHeight={cfg.maxHeight}>
            <DeclarativeUiView
              payload={agendaPayload}
              size={cfg.size}
              locale="en"
              onExpand={() => {}}
              onSaveState={() => {}}
              onRequest={() => {}}
              onOpenLink={() => {}}
              onError={() => {}}
            />
          </ProdWidgetHost>
        </CommaI18nProvider>
      );
      await act(nextFrame);
      await act(nextFrame);
      expect(container.querySelector("[inert]")).toBeNull();
      expect(container.textContent).toMatch(/\d+ more/);
      if (cfg.size === "large") {
        expect(container.textContent).toContain("Finalize Q3 API spec");
        const clipRect = container
          .querySelector<HTMLElement>(".comma-widget-body")!
          .getBoundingClientRect();
        const blocks = Array.from(
          container.querySelectorAll<HTMLElement>("section > div > *, ul > li")
        ).filter((el) => {
          const r = el.getBoundingClientRect();
          return (
            r.width > 0.5 &&
            r.height > 0.5 &&
            getComputedStyle(el).visibility !== "hidden"
          );
        });
        const topBlocks = blocks.filter((el) => !el.matches("ul > li"));
        for (let i = 0; i < topBlocks.length; i++) {
          const a = topBlocks[i]!.getBoundingClientRect();
          expect(a.bottom).toBeLessThanOrEqual(clipRect.bottom + 1);
          for (let j = i + 1; j < topBlocks.length; j++) {
            const b = topBlocks[j]!.getBoundingClientRect();
            const overlapX = a.left < b.right - 1 && b.left < a.right - 1;
            const overlapY = a.top < b.bottom - 1 && b.top < a.bottom - 1;
            expect(overlapX && overlapY).toBe(false);
          }
        }
      }
      if (container.textContent?.includes("Upcoming Meetings")) {
        expect(container.textContent).toContain("Weekly Design Review");
      }
      unmount();
    }

    const fiveGroupsPayload: DeclarativeUiPayload = {
      version: 5,
      summary: "Five Sections",
      view: {
        type: "surface",
        title: "Five Sections",
        children: [
          { type: "text", role: "label", text: "Section 1" },
          { type: "list", items: [{ title: "S1 Row 1" }, { title: "S1 Row 2" }] },
          { type: "text", role: "label", text: "Section 2" },
          { type: "list", items: [{ title: "S2 Row 1" }, { title: "S2 Row 2" }] },
          { type: "text", role: "label", text: "Section 3" },
          { type: "list", items: [{ title: "S3 Row 1" }, { title: "S3 Row 2" }] },
          { type: "text", role: "label", text: "Section 4" },
          { type: "list", items: [{ title: "S4 Row 1" }, { title: "S4 Row 2" }] },
          { type: "text", role: "label", text: "Section 5" },
          { type: "list", items: [{ title: "S5 Row 1" }, { title: "S5 Row 2" }] },
        ],
      },
    };
    const fiveView = render(
      <CommaI18nProvider locale={locale}>
        <ProdWidgetHost width={320} maxHeight={260}>
          <DeclarativeUiView
            payload={fiveGroupsPayload}
            size="large"
            locale="en"
            onExpand={() => {}}
            onSaveState={() => {}}
            onRequest={() => {}}
            onOpenLink={() => {}}
            onError={() => {}}
          />
        </ProdWidgetHost>
      </CommaI18nProvider>
    );
    await act(nextFrame);
    await act(nextFrame);
    expect(fiveView.container.querySelector("[inert]")).toBeNull();
    expect(fiveView.container.textContent).toMatch(/\d+ more/);
    expect(fiveView.container.textContent).not.toContain("Section 5");
    fiveView.unmount();
  });

  it("preserves Stack.each and Row.each items under 4-layer prod DOM budget", async () => {
    await page.viewport(480, 420);
    const eachCir = {
      version: 6,
      format: "cir/1",
      summary: "Each Test",
      clock: "none",
      consts: [],
      data: {
        stackItems: ["Stack A", "Stack B", "Stack C"],
        rowItems: ["Pill 1", "Pill 2", "Pill 3"],
      },
      state: {},
      exprs: [["data", "stackItems"], ["item"], ["data", "rowItems"]],
      handlers: [],
      nodes: [
        { type: "Surface", props: { title: "Each Card" }, children: [1, 2] },
        { type: "Stack", props: { gap: "xs" }, each: { listExpr: 0, templateNode: 3 } },
        { type: "Row", props: { gap: "xs" }, each: { listExpr: 2, templateNode: 4 } },
        { type: "Text", props: { text: { $expr: 1 } } },
        { type: "Badge", props: { label: { $expr: 1 } } },
      ],
      root: 0,
    } as never;
    const { container } = render(
      <CommaI18nProvider locale={locale}>
        <ProdWidgetHost width={320} maxHeight={320}>
          <DeclarativeUiView
            payload={eachCir}
            size="large"
            locale="en"
            onSaveState={() => {}}
            onRequest={() => {}}
            onOpenLink={() => {}}
            onError={() => {}}
          />
        </ProdWidgetHost>
      </CommaI18nProvider>
    );
    await act(nextFrame);
    await act(nextFrame);
    for (const label of [
      "Stack A",
      "Stack B",
      "Stack C",
      "Pill 1",
      "Pill 2",
      "Pill 3",
    ]) {
      expect(container.textContent).toContain(label);
    }
  });

  it("reports cropped rows as N more in Medium 8-row List under 4-layer prod DOM (zero silent drop)", async () => {
    await page.viewport(480, 420);
    const eightRowPayload: DeclarativeUiPayload = {
      version: 5,
      summary: "Medium List",
      view: {
        type: "surface",
        title: "Medium List",
        children: [
          {
            type: "list",
            items: Array.from({ length: 8 }, (_, i) => ({
              title: `Queue Item ${i + 1}`,
            })),
          },
        ],
      },
    };
    const { container } = render(
      <CommaI18nProvider locale={locale}>
        <ProdWidgetHost width={320} maxHeight={154} height={154}>
          <DeclarativeUiView
            payload={eightRowPayload}
            size="medium"
            locale="en"
            onExpand={() => {}}
            onSaveState={() => {}}
            onRequest={() => {}}
            onOpenLink={() => {}}
            onError={() => {}}
          />
        </ProdWidgetHost>
      </CommaI18nProvider>
    );
    await act(nextFrame);
    await act(nextFrame);
    expect(container.textContent).toContain("Queue Item 1");
    expect(container.textContent).toMatch(/\d+ more/);
  });

  it("reports cropped rows as N more in Medium 8-row Table under 4-layer prod DOM (zero silent drop)", async () => {
    await page.viewport(480, 420);
    const table8Payload: DeclarativeUiPayload = {
      version: 5,
      summary: "Jobs Table",
      view: {
        type: "surface",
        title: "Jobs",
        children: [
          {
            type: "table",
            columns: ["Job", "Status"],
            rows: Array.from({ length: 8 }, (_, i) => [`Build ${i + 1}`, "ok"]),
          },
        ],
      },
    };
    const { container } = render(
      <CommaI18nProvider locale={locale}>
        <ProdWidgetHost width={320} maxHeight={154} height={154}>
          <DeclarativeUiView
            payload={table8Payload}
            size="medium"
            locale="en"
            onExpand={() => {}}
            onSaveState={() => {}}
            onRequest={() => {}}
            onOpenLink={() => {}}
            onError={() => {}}
          />
        </ProdWidgetHost>
      </CommaI18nProvider>
    );
    await act(nextFrame);
    await act(nextFrame);
    expect(container.textContent).toContain("Build 1");
    expect(container.textContent).toMatch(/\d+ more/);
  });

  it("shows N more when Medium 1-line body text + 3-item Stack each overflows under 4-layer prod DOM", async () => {
    await page.viewport(480, 420);
    const overflowEachCir = {
      version: 6,
      format: "cir/1",
      summary: "Release Notes",
      clock: "none",
      consts: [],
      data: {
        notes: [
          "First release highlight covering desktop layout fixes and metric scaling",
          "Second release highlight covering table pagination and compact tiles",
          "Third release highlight covering keyboard focus and dark mode contrast",
        ],
      },
      state: {},
      exprs: [["data", "notes"], ["item"]],
      handlers: [],
      nodes: [
        {
          type: "Surface",
          props: { title: "Release Notes" },
          children: [1, 2, 3],
        },
        {
          type: "Text",
          props: { text: "Summary of this week's client improvements" },
        },
        {
          type: "Stack",
          props: { gap: "xs" },
          each: { listExpr: 0, templateNode: 4 },
        },
        {
          type: "Text",
          props: {
            role: "caption",
            text: "Footer note that should not silently vanish",
          },
        },
        { type: "Text", props: { text: { $expr: 1 } } },
      ],
      root: 0,
    } as never;
    const { container } = render(
      <CommaI18nProvider locale={locale}>
        <ProdWidgetHost width={320} maxHeight={154} height={154}>
          <DeclarativeUiView
            payload={overflowEachCir}
            size="medium"
            locale="en"
            onExpand={() => {}}
            onSaveState={() => {}}
            onRequest={() => {}}
            onOpenLink={() => {}}
            onError={() => {}}
          />
        </ProdWidgetHost>
      </CommaI18nProvider>
    );
    await act(nextFrame);
    await act(nextFrame);
    expect(container.textContent).toContain("Summary of this week");
    expect(container.textContent).toMatch(/\d+ more/);
    expect(container.textContent).not.toContain(
      "Footer note that should not silently vanish"
    );
  });

  it("fits Small (154x154) 4-metric and 3-metric Grids with visible unclipped N more", async () => {
    await page.viewport(480, 420);
    const cases: Array<{
      name: string;
      cols: 1 | 2 | 3 | 4;
      metrics: Array<{ label: string; value: number }>;
    }> = [
      {
        name: "4 metrics",
        cols: 4,
        metrics: [
          { label: "Due", value: 4 },
          { label: "Meetings", value: 3 },
          { label: "Done", value: 7 },
          { label: "Blocked", value: 1 },
        ],
      },
      {
        name: "3 metrics",
        cols: 3,
        metrics: [
          { label: "Due", value: 4 },
          { label: "Meetings", value: 3 },
          { label: "Done", value: 7 },
        ],
      },
    ];
    for (const tc of cases) {
      const payload: DeclarativeUiPayload = {
        version: 5,
        summary: `Today ${tc.name}`,
        view: {
          type: "surface",
          title: "Today",
          children: [
            {
              type: "grid",
              cols: tc.cols,
              children: tc.metrics.map((m) => ({
                type: "metric",
                label: m.label,
                value: m.value,
              })),
            },
            { type: "divider" },
            {
              type: "inset",
              children: [
                { type: "text", role: "caption", text: "Starting soon · 14:30" },
              ],
            },
            { type: "text", role: "label", text: "GitHub" },
            {
              type: "list",
              items: [{ title: "PR #9801 · Home tile fit", meta: "open" }],
            },
          ],
        },
      };
      const { container, unmount } = render(
        <CommaI18nProvider locale={locale}>
          <ProdWidgetHost width={154} maxHeight={154} height={154}>
            <DeclarativeUiView
              payload={payload}
              size="small"
              locale="en"
              onExpand={() => {}}
              onSaveState={() => {}}
              onRequest={() => {}}
              onOpenLink={() => {}}
              onError={() => {}}
            />
          </ProdWidgetHost>
        </CommaI18nProvider>
      );
      await act(nextFrame);
      await act(nextFrame);
      const clipRect = container
        .querySelector<HTMLElement>(".comma-widget-body")!
        .getBoundingClientRect();
      const figures = Array.from(
        container.querySelectorAll<HTMLElement>("span[aria-label]")
      );
      expect(figures.length).toBe(tc.metrics.length);
      for (const fig of figures) {
        const r = fig.getBoundingClientRect();
        expect(getComputedStyle(fig).visibility).not.toBe("hidden");
        expect(parseFloat(getComputedStyle(fig).fontSize)).toBeLessThanOrEqual(20);
        expect(r.bottom).toBeLessThanOrEqual(clipRect.bottom + 0.5);
      }
      const moreEl = Array.from(
        container.querySelectorAll<HTMLElement>("button, span")
      ).find((el) => /^\d+ more$/.test(el.textContent?.trim() ?? ""));
      expect(moreEl).toBeTruthy();
      expect(getComputedStyle(moreEl!).visibility).not.toBe("hidden");
      expect(moreEl!.getBoundingClientRect().bottom).toBeLessThanOrEqual(
        clipRect.bottom + 0.5
      );
      unmount();
    }
  });

  it("shows GITHUB heading and at least one PR row with zero overlap in Mafuzhen-style Today Large (320x320)", async () => {
    await page.viewport(480, 520);
    const todayLargePayload: DeclarativeUiPayload = {
      version: 5,
      summary: "Today",
      view: {
        type: "surface",
        title: "Today",
        children: [
          {
            type: "grid",
            cols: 4,
            children: [
              { type: "metric", label: "Due", value: 4 },
              { type: "metric", label: "Meetings", value: 3 },
              { type: "metric", label: "Done", value: 7 },
              { type: "metric", label: "Blocked", value: 1 },
            ],
          },
          {
            type: "inset",
            children: [
              {
                type: "text",
                role: "caption",
                text: "Starting soon · Design review in 15m",
              },
            ],
          },
          { type: "text", role: "label", text: "GITHUB" },
          {
            type: "list",
            items: [
              {
                title: "PR #9801 · Home tile fit",
                subtitle: "AFK-surf/Cue · checks green",
                meta: "10m",
              },
              {
                title: "PR #9812 · Preserve delegated identity",
                subtitle: "AFK-surf/Cue · review requested",
                meta: "25m",
              },
            ],
          },
          { type: "text", role: "label", text: "STATION" },
          {
            type: "list",
            items: [
              { title: "tokyo-mac-studio-0", subtitle: "Metal GPU ready", meta: "ok" },
              { title: "pvg-office-1", subtitle: "Linux builder", meta: "ok" },
            ],
          },
        ],
      },
    };
    const { container, unmount } = render(
      <CommaI18nProvider locale={locale}>
        <ProdWidgetHost width={320} maxHeight={320} height={320}>
          <DeclarativeUiView
            payload={todayLargePayload}
            size="large"
            locale="en"
            onExpand={() => {}}
            onSaveState={() => {}}
            onRequest={() => {}}
            onOpenLink={() => {}}
            onError={() => {}}
          />
        </ProdWidgetHost>
      </CommaI18nProvider>
    );
    await act(nextFrame);
    await act(nextFrame);
    const clipRect = container
      .querySelector<HTMLElement>(".comma-widget-body")!
      .getBoundingClientRect();
    expect(container.textContent).toContain("GITHUB");
    expect(container.textContent).toContain("PR #9801 · Home tile fit");
    const moreEl = Array.from(
      container.querySelectorAll<HTMLElement>("button, span")
    ).find((el) => /^\d+ more$/.test(el.textContent?.trim() ?? ""));
    expect(moreEl).toBeTruthy();
    expect(getComputedStyle(moreEl!).visibility).not.toBe("hidden");
    expect(moreEl!.getBoundingClientRect().bottom).toBeLessThanOrEqual(
      clipRect.bottom + 0.5
    );
    const bodyChildren = Array.from(
      container.querySelectorAll<HTMLElement>("section > div > *")
    ).filter((el) => {
      const r = el.getBoundingClientRect();
      return (
        r.width > 0.5 && r.height > 0.5 && getComputedStyle(el).visibility !== "hidden"
      );
    });
    for (let i = 0; i < bodyChildren.length; i++) {
      const a = bodyChildren[i]!.getBoundingClientRect();
      expect(a.bottom).toBeLessThanOrEqual(clipRect.bottom + 1);
      for (let j = i + 1; j < bodyChildren.length; j++) {
        const b = bodyChildren[j]!.getBoundingClientRect();
        const overlapX = a.left < b.right - 1 && b.left < a.right - 1;
        const overlapY = a.top < b.bottom - 1 && b.top < a.bottom - 1;
        expect(overlapX && overlapY).toBe(false);
      }
    }
    unmount();
  });

  it("sweeps Large heights 280..380 (step 6px) across 4 mixed layouts with zero text clipping, zero orphan headings, and zero silent drops", async () => {
    const heights: number[] = [];
    for (let h = 280; h <= 380; h += 6) heights.push(h);
    if (heights[heights.length - 1] !== 380) heights.push(380);

    const scenarios: Array<{
      name: string;
      payload: DeclarativeUiPayload;
      headings: Array<{ title: string; rowPrefix: string }>;
      allRowPrefixes: Array<{ prefix: string; count: number }>;
    }> = [
      {
        name: "Today Agenda (dual Stack[label, List])",
        payload: {
          version: 5,
          summary: "Today Agenda",
          view: {
            type: "surface",
            title: "Today Agenda",
            icon: "calendar",
            source: "Calendar & Tasks",
            children: [
              {
                type: "grid",
                cols: 4,
                children: [
                  { type: "metric", label: "Due", value: 4 },
                  { type: "metric", label: "Meetings", value: 3 },
                  { type: "metric", label: "Done", value: 7 },
                  { type: "metric", label: "Blocked", value: 1 },
                ],
              },
              { type: "divider" },
              {
                type: "inset",
                children: [
                  {
                    type: "text",
                    role: "caption",
                    text: "Focus window 14:00-16:00 · 2 tasks due before 18:00",
                  },
                ],
              },
              {
                type: "stack",
                gap: "xs",
                children: [
                  { type: "text", role: "label", text: "UPCOMING MEETINGS" },
                  {
                    type: "list",
                    items: [
                      { title: "M0 Weekly Design Review", meta: "10:30" },
                      { title: "M1 Backend API Sync", meta: "13:00" },
                      { title: "M2 Sprint Planning", meta: "15:30" },
                    ],
                  },
                ],
              },
              {
                type: "stack",
                gap: "xs",
                children: [
                  { type: "text", role: "label", text: "PRIORITY TASKS" },
                  {
                    type: "list",
                    items: [
                      { title: "T0 Finalize Q3 API spec", meta: "Due 17:00" },
                      { title: "T1 Review PR #9821", meta: "Due 18:00" },
                      { title: "T2 Ship Home tile fix", meta: "Today" },
                      { title: "T3 Update release notes", meta: "Tomorrow" },
                    ],
                  },
                ],
              },
            ],
          },
        },
        headings: [
          { title: "UPCOMING MEETINGS", rowPrefix: "M0" },
          { title: "PRIORITY TASKS", rowPrefix: "T0" },
        ],
        allRowPrefixes: [
          { prefix: "M", count: 3 },
          { prefix: "T", count: 4 },
        ],
      },
      {
        name: "List(2) + List(8)",
        payload: {
          version: 5,
          summary: "Dual Lists",
          view: {
            type: "surface",
            title: "Dual Lists",
            children: [
              { type: "text", role: "label", text: "SHORT LIST" },
              {
                type: "list",
                items: [{ title: "S0 Short row zero" }, { title: "S1 Short row one" }],
              },
              { type: "text", role: "label", text: "LONG LIST" },
              {
                type: "list",
                items: Array.from({ length: 8 }, (_, i) => ({
                  title: `L${i} Long row item ${i}`,
                })),
              },
            ],
          },
        },
        headings: [
          { title: "SHORT LIST", rowPrefix: "S0" },
          { title: "LONG LIST", rowPrefix: "L0" },
        ],
        allRowPrefixes: [
          { prefix: "S", count: 2 },
          { prefix: "L", count: 8 },
        ],
      },
      {
        name: "Today (4 metrics + Inset + 2 subtitle lists)",
        payload: {
          version: 5,
          summary: "Today",
          view: {
            type: "surface",
            title: "Today",
            icon: "calendar",
            source: "Apr 15",
            children: [
              {
                type: "grid",
                cols: 4,
                children: [
                  { type: "metric", label: "Events", value: 3 },
                  { type: "metric", label: "Open PRs", value: 4 },
                  { type: "metric", label: "Review", value: 2 },
                  { type: "metric", label: "Alerts", value: 1 },
                ],
              },
              {
                type: "inset",
                children: [
                  {
                    type: "text",
                    role: "caption",
                    text: "Next up: Design review in 25m · Room 4B",
                  },
                ],
              },
              { type: "text", role: "label", text: "CALENDAR" },
              {
                type: "list",
                items: [
                  {
                    title: "C0 Design review",
                    subtitle: "10:00 - 11:00 · Room 4B",
                  },
                  {
                    title: "C1 Infra sync",
                    subtitle: "14:00 - 14:30 · Meet",
                  },
                ],
              },
              { type: "text", role: "label", text: "GITHUB" },
              {
                type: "list",
                items: [
                  {
                    title: "G0 PR #9821 Home tile fit",
                    subtitle: "AFK-surf/Cue · CI running",
                  },
                  {
                    title: "G1 PR #9815 Pion grid cap",
                    subtitle: "AFK-surf/Cue · Approved",
                  },
                  {
                    title: "G2 PR #9801 Surface budget",
                    subtitle: "AFK-surf/Cue · Merged",
                  },
                ],
              },
            ],
          },
        },
        headings: [
          { title: "CALENDAR", rowPrefix: "C0" },
          { title: "GITHUB", rowPrefix: "G0" },
        ],
        allRowPrefixes: [
          { prefix: "C", count: 2 },
          { prefix: "G", count: 3 },
        ],
      },
      {
        name: "Table(6) + List(5)",
        payload: {
          version: 5,
          summary: "Table and List",
          view: {
            type: "surface",
            title: "Table and List",
            children: [
              { type: "text", role: "label", text: "METRICS TABLE" },
              {
                type: "table",
                columns: ["Service", "P99"],
                rows: Array.from({ length: 6 }, (_, i) => [
                  `TB${i} Service ${i}`,
                  `${12 + i}ms`,
                ]),
              },
              { type: "text", role: "label", text: "RECENT ALERTS" },
              {
                type: "list",
                items: Array.from({ length: 5 }, (_, i) => ({
                  title: `AL${i} Alert notice ${i}`,
                })),
              },
            ],
          },
        },
        headings: [
          { title: "METRICS TABLE", rowPrefix: "TB0" },
          { title: "RECENT ALERTS", rowPrefix: "AL0" },
        ],
        allRowPrefixes: [
          { prefix: "TB", count: 6 },
          { prefix: "AL", count: 5 },
        ],
      },
    ];

    for (const sc of scenarios) {
      for (const h of heights) {
        const { container, unmount } = render(
          <CommaI18nProvider locale={locale}>
            <div className="flex flex-col" style={{ width: 320, height: h }}>
              <div className="comma-widget-body flex min-h-0 flex-1 flex-col overflow-hidden">
                <div className="relative flex min-h-0 flex-1 flex-col">
                  <div className="flex min-h-0 flex-1 flex-col">
                    <DeclarativeUiView
                      payload={sc.payload}
                      size="large"
                      locale="en"
                      onSaveState={() => {}}
                      onRequest={() => {}}
                      onOpenLink={() => {}}
                      onError={() => {}}
                    />
                  </div>
                </div>
              </div>
            </div>
          </CommaI18nProvider>
        );
        await act(async () => {
          await nextFrame();
          await nextFrame();
          await nextFrame();
        });

        const clipEl = container.querySelector<HTMLElement>(".comma-widget-body")!;
        const clipRect = clipEl.getBoundingClientRect();
        const isVisibleInClip = (el: HTMLElement) => {
          const style = getComputedStyle(el);
          if (
            style.visibility === "hidden" ||
            style.display === "none" ||
            style.opacity === "0"
          ) {
            return false;
          }
          const r = el.getBoundingClientRect();
          return (
            r.width > 0.5 &&
            r.height > 0.5 &&
            r.top < clipRect.bottom &&
            r.bottom > clipRect.top
          );
        };
        const ctx = `${sc.name} @ h=${h}`;

        // 1. Real text/row-level rect check: zero half-clipped text, rows, paginators, or N more buttons
        const textLeaves = Array.from(
          clipEl.querySelectorAll<HTMLElement>(
            "li, tr, p, span, button, [data-card-paginator]"
          )
        ).filter((el) => {
          if (!el.textContent?.trim()) return false;
          const style = getComputedStyle(el);
          if (
            style.visibility === "hidden" ||
            style.display === "none" ||
            style.opacity === "0"
          ) {
            return false;
          }
          const r = el.getBoundingClientRect();
          return r.width > 0.5 && r.height > 0.5;
        });

        for (const el of textLeaves) {
          const r = el.getBoundingClientRect();
          expect(
            r.bottom,
            `${ctx}: element "${el.textContent?.trim().slice(0, 40)}" clipped at bottom (${r.bottom.toFixed(1)} > ${clipRect.bottom.toFixed(1)})`
          ).toBeLessThanOrEqual(clipRect.bottom + 1.0);
          expect(
            r.top,
            `${ctx}: element "${el.textContent?.trim().slice(0, 40)}" clipped at top`
          ).toBeGreaterThanOrEqual(clipRect.top - 1.0);
        }

        // 2. Zero orphan headings: any visible section heading must have its first row visible
        const visibleText = textLeaves
          .filter((el) => isVisibleInClip(el))
          .map((el) => el.textContent ?? "")
          .join("\n");
        for (const hd of sc.headings) {
          if (visibleText.includes(hd.title)) {
            expect(
              visibleText.includes(hd.rowPrefix),
              `${ctx}: orphan heading "${hd.title}" without row "${hd.rowPrefix}"`
            ).toBe(true);
          }
        }

        // 3. Zero silent drops (per-list): if K lists/tables are incomplete, must have >= K visible paginators or visible N more
        let incompleteLists = 0;
        for (const { prefix, count } of sc.allRowPrefixes) {
          let missing = false;
          for (let i = 0; i < count; i++) {
            if (!visibleText.includes(`${prefix}${i}`)) {
              missing = true;
              break;
            }
          }
          if (missing) incompleteLists += 1;
        }
        if (incompleteLists > 0) {
          const visiblePaginators = Array.from(
            clipEl.querySelectorAll<HTMLElement>("span, div")
          ).filter(
            (el) =>
              el.children.length === 0 &&
              /^\d+\s*\/\s*\d+$/.test((el.textContent ?? "").trim()) &&
              isVisibleInClip(el)
          ).length;
          const hasMore = Array.from(
            clipEl.querySelectorAll<HTMLElement>("button, span")
          ).some((el) => /\d+ more/.test(el.textContent ?? "") && isVisibleInClip(el));
          expect(
            visiblePaginators >= incompleteLists || hasMore,
            `${ctx}: silent row drop (incompleteLists=${incompleteLists}, visiblePaginators=${visiblePaginators}, hasMore=${hasMore})`
          ).toBe(true);
        }

        unmount();
      }
    }
  });

  it("sweeps production square w===h 280..380 and critical wrap/paginator boundaries with per-list zero silent drop", async () => {
    const agendaTop = [
      {
        type: "grid" as const,
        cols: 4 as const,
        children: [
          { type: "metric" as const, label: "Due", value: 4 },
          { type: "metric" as const, label: "Meetings", value: 3 },
          { type: "metric" as const, label: "Done", value: 7 },
          { type: "metric" as const, label: "Blocked", value: 1 },
        ],
      },
      { type: "divider" as const },
      {
        type: "inset" as const,
        children: [
          {
            type: "text" as const,
            role: "caption" as const,
            text: "Focus window 14:00-16:00 · 2 tasks due before 18:00",
          },
        ],
      },
    ];
    const agendaLists = [
      {
        type: "stack" as const,
        gap: "xs" as const,
        children: [
          {
            type: "text" as const,
            role: "label" as const,
            text: "Priority Tasks",
          },
          {
            type: "list" as const,
            items: [
              { title: "P0 Finalize Q3 API spec", meta: "10:00" },
              { title: "P1 Review PR from lin@example.com", meta: "11:30" },
              { title: "P2 Sync design tokens", meta: "14:00" },
              { title: "P3 Ship staging checklist", meta: "17:00" },
            ],
          },
        ],
      },
      { type: "divider" as const },
      {
        type: "stack" as const,
        gap: "xs" as const,
        children: [
          {
            type: "text" as const,
            role: "label" as const,
            text: "Upcoming Meetings",
          },
          {
            type: "list" as const,
            items: [
              { title: "M0 Weekly Design Review", lead: "14:30", meta: "30m" },
              { title: "M1 Backend Sync with Alex", lead: "16:00", meta: "45m" },
              { title: "M2 Release Readiness", lead: "17:30", meta: "30m" },
            ],
          },
        ],
      },
    ];

    const agendaSquare: DeclarativeUiPayload = {
      version: 5,
      summary: "Today Agenda",
      view: {
        type: "surface",
        title: "Today Agenda",
        children: [...agendaTop, ...agendaLists],
      },
    };

    const agendaWithCaption: DeclarativeUiPayload = {
      version: 5,
      summary: "Today Agenda",
      view: {
        type: "surface",
        title: "Today Agenda",
        children: [
          ...agendaTop,
          {
            type: "text",
            role: "caption",
            text: "Synced 2m ago from calendar",
          },
          ...agendaLists,
        ],
      },
    };

    const table6List5: DeclarativeUiPayload = {
      version: 5,
      summary: "Ops + Tasks",
      view: {
        type: "surface",
        title: "Ops + Tasks",
        children: [
          {
            type: "stack",
            gap: "xs",
            children: [
              { type: "text", role: "label", text: "SERVICES" },
              {
                type: "table",
                columns: ["Service", "P99"],
                rows: Array.from({ length: 6 }, (_, i) => [
                  `T${i} svc-${i}`,
                  `${12 + i * 5}ms`,
                ]),
              },
            ],
          },
          {
            type: "stack",
            gap: "xs",
            children: [
              { type: "text", role: "label", text: "ACTIONS" },
              {
                type: "list",
                items: Array.from({ length: 5 }, (_, i) => ({
                  title: `A${i} action-${i}`,
                })),
              },
            ],
          },
        ],
      },
    };

    const list2List8: DeclarativeUiPayload = {
      version: 5,
      summary: "Short + Long",
      view: {
        type: "surface",
        title: "Short + Long",
        children: [
          {
            type: "stack",
            gap: "xs",
            children: [
              { type: "text", role: "label", text: "SHORT" },
              {
                type: "list",
                items: [{ title: "SH0 Alpha" }, { title: "SH1 Beta" }],
              },
            ],
          },
          {
            type: "stack",
            gap: "xs",
            children: [
              { type: "text", role: "label", text: "LONG" },
              {
                type: "list",
                items: Array.from({ length: 8 }, (_, i) => ({
                  title: `LG${i} Long item ${i}`,
                })),
              },
            ],
          },
        ],
      },
    };

    const oneStack2Lists: DeclarativeUiPayload = {
      version: 5,
      summary: "Single Stack 2 Lists",
      view: {
        type: "surface",
        title: "Single Stack 2 Lists",
        children: [
          {
            type: "stack",
            children: [
              {
                type: "list",
                items: [
                  { title: "U0 Upper zero" },
                  { title: "U1 Upper one" },
                  { title: "U2 Upper two" },
                ],
              },
              {
                type: "list",
                items: [
                  { title: "D0 Lower zero" },
                  { title: "D1 Lower one" },
                  { title: "D2 Lower two" },
                  { title: "D3 Lower three" },
                ],
              },
            ],
          },
        ],
      },
    };

    const squarePoints = [
      280, 286, 292, 298, 304, 310, 316, 322, 328, 334, 340, 346, 347, 348, 349, 350,
      351, 352, 358, 364, 370, 376, 380,
    ];

    const runs: Array<{
      name: string;
      payload: DeclarativeUiPayload;
      dims: Array<[number, number]>;
      headings: Array<{ title: string; rowPrefix: string }>;
      allRowPrefixes: Array<{ prefix: string; count: number }>;
    }> = [
      {
        name: "Today Agenda square + w=320",
        payload: agendaSquare,
        dims: [[320, 280], ...squarePoints.map((s): [number, number] => [s, s])],
        headings: [
          { title: "Priority Tasks", rowPrefix: "P0" },
          { title: "Upcoming Meetings", rowPrefix: "M0" },
        ],
        allRowPrefixes: [
          { prefix: "P", count: 4 },
          { prefix: "M", count: 3 },
        ],
      },
      {
        name: "Today Agenda + caption",
        payload: agendaWithCaption,
        dims: [
          [320, 307],
          [320, 308],
          [320, 309],
          [320, 310],
        ],
        headings: [
          { title: "Priority Tasks", rowPrefix: "P0" },
          { title: "Upcoming Meetings", rowPrefix: "M0" },
        ],
        allRowPrefixes: [
          { prefix: "P", count: 4 },
          { prefix: "M", count: 3 },
        ],
      },
      {
        name: "Table(6)+List(5) boundaries",
        payload: table6List5,
        dims: [
          [320, 292],
          [320, 293],
          [320, 294],
          [320, 295],
          [320, 296],
          [320, 297],
        ],
        headings: [
          { title: "SERVICES", rowPrefix: "T0" },
          { title: "ACTIONS", rowPrefix: "A0" },
        ],
        allRowPrefixes: [
          { prefix: "T", count: 6 },
          { prefix: "A", count: 5 },
        ],
      },
      {
        name: "List(2)+List(8) square",
        payload: list2List8,
        dims: [280, 298, 316, 334, 352, 370, 380].map((s): [number, number] => [s, s]),
        headings: [
          { title: "SHORT", rowPrefix: "SH0" },
          { title: "LONG", rowPrefix: "LG0" },
        ],
        allRowPrefixes: [
          { prefix: "SH", count: 2 },
          { prefix: "LG", count: 8 },
        ],
      },
      {
        name: "onestack2lists",
        payload: oneStack2Lists,
        dims: [
          [301, 301],
          [280, 280],
          [320, 320],
          [352, 352],
        ],
        headings: [],
        allRowPrefixes: [
          { prefix: "U", count: 3 },
          { prefix: "D", count: 4 },
        ],
      },
    ];

    for (const sc of runs) {
      for (const [w, h] of sc.dims) {
        const ctx = `${sc.name} @ ${w}x${h}`;
        const { container, unmount } = render(
          <CommaI18nProvider locale={locale}>
            <div style={{ width: w }}>
              <div
                style={{
                  position: "relative",
                  minHeight: 154,
                  maxHeight: h,
                  overflow: "hidden",
                  display: "flex",
                  flexDirection: "column",
                }}
              >
                <div
                  className="comma-widget-body"
                  style={{
                    flex: "1 1 auto",
                    minHeight: 0,
                    display: "flex",
                    flexDirection: "column",
                  }}
                >
                  <DeclarativeUiView
                    payload={sc.payload}
                    size="large"
                    locale="en"
                    onSaveState={() => {}}
                    onRequest={() => {}}
                    onOpenLink={() => {}}
                    onError={() => {}}
                  />
                </div>
              </div>
            </div>
          </CommaI18nProvider>
        );
        await act(async () => {
          await nextFrame();
          await nextFrame();
          await nextFrame();
        });
        const clipEl = container.querySelector<HTMLElement>(".comma-widget-body")!;

        const clipRect = clipEl.getBoundingClientRect();
        const isVisibleInClip = (el: HTMLElement) => {
          const style = getComputedStyle(el);
          if (
            style.visibility === "hidden" ||
            style.display === "none" ||
            style.opacity === "0"
          ) {
            return false;
          }
          if (el.closest("[inert]")) return false;
          const r = el.getBoundingClientRect();
          return (
            r.width > 0.5 &&
            r.height > 0.5 &&
            r.top < clipRect.bottom &&
            r.bottom > clipRect.top
          );
        };

        const textLeaves = Array.from(
          clipEl.querySelectorAll<HTMLElement>("p, span, button, td, th")
        ).filter((el) => el.children.length === 0 && el.textContent?.trim());

        for (const el of textLeaves) {
          if (!isVisibleInClip(el)) continue;
          const r = el.getBoundingClientRect();
          expect(
            r.bottom,
            `${ctx}: clipped bottom "${el.textContent?.trim().slice(0, 40)}"`
          ).toBeLessThanOrEqual(clipRect.bottom + 1.0);
          expect(
            r.top,
            `${ctx}: clipped top "${el.textContent?.trim().slice(0, 40)}"`
          ).toBeGreaterThanOrEqual(clipRect.top - 1.0);
        }

        const visibleText = textLeaves
          .filter((el) => isVisibleInClip(el))
          .map((el) => el.textContent ?? "")
          .join("\n");
        for (const hd of sc.headings) {
          if (visibleText.includes(hd.title)) {
            expect(
              visibleText.includes(hd.rowPrefix),
              `${ctx}: orphan heading "${hd.title}"`
            ).toBe(true);
          }
        }

        let incompleteLists = 0;
        for (const { prefix, count } of sc.allRowPrefixes) {
          let missing = false;
          for (let i = 0; i < count; i++) {
            if (!visibleText.includes(`${prefix}${i}`)) {
              missing = true;
              break;
            }
          }
          if (missing) incompleteLists += 1;
        }
        if (incompleteLists > 0) {
          const visiblePaginators = Array.from(
            clipEl.querySelectorAll<HTMLElement>("span, div")
          ).filter(
            (el) =>
              el.children.length === 0 &&
              /^\d+\s*\/\s*\d+$/.test((el.textContent ?? "").trim()) &&
              isVisibleInClip(el)
          ).length;
          const hasMore = Array.from(
            clipEl.querySelectorAll<HTMLElement>("button, span")
          ).some((el) => /\d+ more/.test(el.textContent ?? "") && isVisibleInClip(el));
          expect(
            visiblePaginators >= incompleteLists || hasMore,
            `${ctx}: silent row drop (incompleteLists=${incompleteLists}, visiblePaginators=${visiblePaginators}, hasMore=${hasMore})`
          ).toBe(true);
        }
        unmount();
      }
    }
  });
});
