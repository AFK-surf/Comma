import "@comma/app/styles.css";
import { CommaI18nProvider } from "@comma/i18n/react";
import { cleanup, render } from "@comma/test-utils/render";
import { afterEach, describe, expect, it, vi } from "vitest";
import { page } from "vitest/browser";
import type { WidgetPosterPayload } from "../renderWidgetPosterCanvas";
import { WidgetShareImageDialog } from "../WidgetShareImageDialog";

const kpiPoster: WidgetPosterPayload = {
  id: "w-kpi-browser",
  kind: "declarative",
  title: "Tokyo Weather",
  size: "regular",
  spaceName: "Morning",
  theme: {
    mode: "light",
    points: [{ x: 0.68, y: 0.24 }],
    intensity: 0.42,
    grain: 0,
  },
  systemAppearance: "light",
  declarative: {
    payload: {
      version: 1,
      summary: "Tokyo Weather",
      view: {
        type: "surface",
        title: "Tokyo",
        badge: "Sunny",
        tone: "warning",
        children: [
          {
            type: "metric",
            label: "Temperature",
            value: 22,
            unit: "°C",
            delta: { value: "+3° vs yesterday", direction: "up", good: true },
          },
          {
            type: "progress",
            label: "Humidity",
            value: 46,
            max: 100,
            tone: "info",
          },
        ],
      },
    },
  },
};

afterEach(() => {
  cleanup();
});

describe("WidgetShareImageDialog (Chromium)", () => {
  it("renders a crisp non-tainted Canvas2D poster and exports PNG rapidly", async () => {
    await page.viewport(1024, 900);
    const { getByTestId } = render(
      <CommaI18nProvider locale="en">
        <WidgetShareImageDialog isOpen onClose={() => {}} poster={kpiPoster} />
      </CommaI18nProvider>
    );

    const dialog = getByTestId("widget-share-image-dialog");
    expect(dialog).toBeTruthy();

    const canvasEl = getByTestId("widget-share-image-canvas") as HTMLCanvasElement;
    expect(canvasEl.width).toBe(1320);
    expect(canvasEl.height).toBeGreaterThanOrEqual(1560);

    const rect = canvasEl.getBoundingClientRect();
    expect(rect.width).toBeGreaterThan(200);
    expect(rect.height).toBeGreaterThan(240);

    // Verify canvas is non-tainted and exports a valid PNG cleanly.
    const dataUrl = canvasEl.toDataURL("image/png");
    expect(dataUrl.startsWith("data:image/png;base64,")).toBe(true);
    expect(dataUrl.length).toBeGreaterThan(5000);

    expect(getByTestId("widget-share-copy-btn")).toBeTruthy();
    expect(getByTestId("widget-share-save-btn")).toBeTruthy();
    expect(getByTestId("widget-share-bg-bar")).toBeTruthy();

    // Switching presets updates the rendered poster and never triggers toBlob eagerly.
    const toBlobSpy = vi.spyOn(canvasEl, "toBlob");
    const initialPng = canvasEl.toDataURL("image/png");
    const inkBtn = getByTestId("widget-share-bg-ink");
    await inkBtn.click();
    const inkPng = canvasEl.toDataURL("image/png");
    expect(inkPng).not.toBe(initialPng);
    expect(inkBtn.getAttribute("data-selected")).toBe("true");
    expect(toBlobSpy).not.toHaveBeenCalled();

    // Restoring default Space swatch returns to original background.
    const spaceBtn = getByTestId("widget-share-bg-space");
    await spaceBtn.click();
    expect(spaceBtn.getAttribute("data-selected")).toBe("true");
    expect(canvasEl.toDataURL("image/png")).toBe(initialPng);
    expect(toBlobSpy).not.toHaveBeenCalled();
    toBlobSpy.mockRestore();

    // Same-frame color input + immediate Copy flushes pending rAF synchronously so exported pixels match new color.
    const colorInput = getByTestId("widget-share-bg-color-input") as HTMLInputElement;
    const beforeCustomPng = canvasEl.toDataURL("image/png");
    const nativeSetter = Object.getOwnPropertyDescriptor(
      HTMLInputElement.prototype,
      "value"
    )?.set;
    nativeSetter?.call(colorInput, "#0b1b4d");
    colorInput.dispatchEvent(new Event("input", { bubbles: true }));
    colorInput.dispatchEvent(new Event("change", { bubbles: true }));
    // Trigger Copy immediately before the next animation frame.
    const copyBtn = getByTestId("widget-share-copy-btn");
    await copyBtn.click();
    const afterImmediateCopyPng = canvasEl.toDataURL("image/png");
    expect(afterImmediateCopyPng).not.toBe(beforeCustomPng);
  });
});
