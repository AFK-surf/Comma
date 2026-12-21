import "@comma/ui/styles.css";
import "@comma/app/styles.css";
import type { DeclarativeUiPayload } from "@comma/chat-contract/dynamic-ui-view";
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
});
