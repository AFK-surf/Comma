import "@comma/ui/styles.css";
import "@comma/app/styles.css";
import type {
  DeclarativeUiPayload,
  ViewNode,
} from "@comma/chat-contract/dynamic-ui-view";
import { initializeCommaI18n } from "@comma/i18n";
import { CommaI18nProvider } from "@comma/i18n/react";
import { cleanup, render } from "@comma/test-utils/render";
import { afterEach, describe, expect, it } from "vitest";
import { page } from "vitest/browser";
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
