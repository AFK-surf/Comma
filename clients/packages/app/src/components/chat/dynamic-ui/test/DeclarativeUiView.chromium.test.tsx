import "@comma/ui/styles.css";
import "@comma/app/styles.css";
import type {
  DeclarativeUiPayload,
  ViewNode,
} from "@comma/chat-contract/dynamic-ui-view";
import { initializeCommaI18n } from "@comma/i18n";
import { CommaI18nProvider } from "@comma/i18n/react";
import { cleanup, render } from "@comma/test-utils/render";
import type { CSSProperties } from "react";
import { afterEach, describe, expect, it } from "vitest";
import { page, userEvent } from "vitest/browser";
import homeWidgets from "../../../../../../../shared/home-widgets.json";
import { DeclarativeUiView } from "../DeclarativeUiView";

afterEach(cleanup);

const locale = initializeCommaI18n(["en"]);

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
        ["regular", 154, 154],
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
    const drawn = (size: "regular" | "large", width: number) =>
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
    const { container } = drawn("regular", 154);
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
      ["regular", 154, gauge],
      ["chat", 400, gauge],
      ["large", 320, small],
    ] as const) {
      const { container, unmount } = render(
        <CommaI18nProvider locale={locale}>
          <div
            style={{ display: "flex", width, height: size === "regular" ? 154 : 320 }}
          >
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
            size="regular"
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
});
