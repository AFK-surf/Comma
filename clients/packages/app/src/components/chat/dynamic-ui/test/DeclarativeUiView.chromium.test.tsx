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
      const line = page.getByText(text, { exact: true }).element();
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
    const headEl = page
      .getByText("Hourly trend", { exact: true })
      .element() as HTMLElement;
    expect(headEl.closest("[inert]")).not.toBeNull();
    expect(getComputedStyle(headEl).visibility).toBe("hidden");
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
