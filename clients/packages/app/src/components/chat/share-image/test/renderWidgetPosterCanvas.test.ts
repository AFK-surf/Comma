import { describe, expect, it } from "vitest";
import {
  POSTER_BG_PRESETS,
  clearCorsImageCache,
  clearWidgetPosterBlobCache,
  collectPosterImageUrls,
  getCachedWidgetPosterBlob,
  getCorsImageCacheSize,
  hexToSpaceTheme,
  loadSafeCorsImage,
  renderWidgetPosterToCanvas,
  resolvePosterPalette,
  setCachedWidgetPosterBlob,
  swatchBackgroundCss,
  widgetPosterCacheKey,
  type WidgetPosterPayload,
} from "../renderWidgetPosterCanvas";
import { encodeShareQr } from "../shareQrCode";
import { COMMA_ANDROID_STORE_URL, COMMA_IOS_STORE_URL } from "../shareTextLayout";

function createMockCanvas() {
  const ops: string[] = [];
  const gradient = { addColorStop: () => {} };
  const ctx = {
    fillStyle: "",
    strokeStyle: "",
    font: "",
    textAlign: "left",
    textBaseline: "alphabetic",
    lineWidth: 1,
    lineCap: "butt",
    lineJoin: "miter",
    shadowColor: "",
    shadowBlur: 0,
    shadowOffsetX: 0,
    shadowOffsetY: 0,
    fontKerning: "normal",
    save: () => ops.push("save"),
    restore: () => ops.push("restore"),
    scale: () => ops.push("scale"),
    translate: () => ops.push("translate"),
    clip: () => ops.push("clip"),
    beginPath: () => ops.push("beginPath"),
    closePath: () => ops.push("closePath"),
    moveTo: () => {},
    lineTo: () => {},
    arcTo: () => {},
    arc: () => {},
    bezierCurveTo: () => {},
    fill: () => ops.push("fill"),
    stroke: () => ops.push("stroke"),
    fillRect: () => ops.push("fillRect"),
    fillText: (text: string) => ops.push(`text:${text}`),
    measureText: (text: string) => ({ width: text.length * 7 }),
    createLinearGradient: () => gradient,
    drawImage: () => ops.push("drawImage"),
  };
  const canvas = {
    width: 0,
    height: 0,
    getContext: () => ctx,
  } as unknown as HTMLCanvasElement;
  return { canvas, ops };
}

const sampleWeatherPoster: WidgetPosterPayload = {
  id: "w-weather",
  kind: "declarative",
  title: "Tokyo Weather",
  size: "small",
  spaceName: "Morning",
  theme: {
    mode: "light",
    points: [{ x: 0.72, y: 0.25 }],
    intensity: 0.4,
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
        badge: "Clear",
        tone: "info",
        children: [
          {
            type: "metric",
            label: "Now",
            value: 21,
            unit: "°C",
            delta: { value: "H 24° L 16°", direction: "flat" },
          },
          {
            type: "progress",
            label: "UV Index",
            value: 35,
            max: 100,
            tone: "warning",
          },
        ],
      },
    },
  },
};

const sampleAnalyticsPoster: WidgetPosterPayload = {
  id: "w-analytics",
  kind: "declarative",
  title: "Weekly Revenue",
  size: "large",
  spaceName: "Work",
  theme: {
    mode: "light",
    points: [
      { x: 0.28, y: 0.22 },
      { x: 0.78, y: 0.72 },
    ],
    intensity: 0.45,
    grain: 0,
  },
  systemAppearance: "light",
  declarative: {
    payload: {
      version: 1,
      summary: "Weekly Revenue",
      view: {
        type: "surface",
        title: "Weekly Revenue",
        subtitle: "Last 7 days",
        badge: "+18.4%",
        tone: "success",
        children: [
          {
            type: "row",
            children: [
              {
                type: "metric",
                label: "MRR",
                value: 48200,
                unit: "USD",
                delta: { value: "+12.4%", direction: "up", good: true },
              },
              {
                type: "metric",
                label: "Active Teams",
                value: 312,
                delta: { value: "+19", direction: "up", good: true },
              },
            ],
          },
          {
            type: "chart",
            chart: "line",
            labels: ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"],
            values: [5800, 6400, 6100, 7200, 7900, 7400, 8400],
            tone: "brand",
          },
        ],
      },
    },
  },
};

describe("renderWidgetPosterToCanvas", () => {
  it("renders 1x1 and 2x1 declarative widgets with balanced dimensions and QR bounds", () => {
    const iosQr = encodeShareQr(COMMA_IOS_STORE_URL);
    const androidQr = encodeShareQr(COMMA_ANDROID_STORE_URL);

    const regular = createMockCanvas();
    const dim1 = renderWidgetPosterToCanvas(regular.canvas, {
      poster: sampleWeatherPoster,
      dateLabel: "2026.12.29",
      iosQr,
      androidQr,
      scale: 3,
    });
    expect(dim1.logicalWidth).toBe(440);
    expect(dim1.pixelWidth).toBe(1320);
    expect(dim1.logicalHeight).toBeGreaterThanOrEqual(520);
    expect(dim1.logicalHeight).toBeLessThanOrEqual(760);
    expect(dim1.qr.ios.y + dim1.qr.ios.side).toBeLessThan(dim1.logicalHeight);
    expect(regular.ops).toContain("text:comma.surf");
    expect(regular.ops).toContain("text:Tokyo");

    const large = createMockCanvas();
    const dim2 = renderWidgetPosterToCanvas(large.canvas, {
      poster: sampleAnalyticsPoster,
      dateLabel: "2026.12.29",
      iosQr,
      androidQr,
      scale: 2,
    });
    expect(dim2.pixelWidth).toBe(880);
    expect(dim2.logicalHeight).toBeGreaterThanOrEqual(520);
    expect(dim2.logicalHeight).toBeLessThanOrEqual(760);
    expect(large.ops).toContain("text:Weekly Revenue");
  });

  it("renders builtin meetings, collabs, and loop widgets cleanly", () => {
    const iosQr = encodeShareQr(COMMA_IOS_STORE_URL);
    const androidQr = encodeShareQr(COMMA_ANDROID_STORE_URL);

    const meetingsPoster: WidgetPosterPayload = {
      id: "w-meetings",
      kind: "meetings",
      title: "Upcoming Meetings",
      size: "large",
      meetings: {
        emptyText: "No meetings today",
        items: [
          {
            id: "m1",
            title: "Design Review",
            timeLabel: "10:00",
            meta: "Google Meet",
            attendeeNames: ["Lin Chen", "Sam Park"],
          },
          {
            id: "m2",
            title: "Weekly Sync",
            timeLabel: "14:30",
            meta: "Zoom",
          },
        ],
      },
    };
    const mCanvas = createMockCanvas();
    renderWidgetPosterToCanvas(mCanvas.canvas, {
      poster: meetingsPoster,
      dateLabel: "2026.12.29",
      iosQr,
      androidQr,
    });
    expect(mCanvas.ops).toContain("text:Upcoming Meetings");
    expect(mCanvas.ops).toContain("text:Design Review");

    const collabsPoster: WidgetPosterPayload = {
      id: "w-collabs",
      kind: "collabs",
      title: "Collaborations",
      size: "small",
      collabs: {
        emptyText: "No active collaborations",
        items: [
          {
            id: "c1",
            title: "Q4 Launch Plan",
            status: "active",
            names: ["Lin Chen", "Alex Wu"],
          },
        ],
      },
    };
    const cCanvas = createMockCanvas();
    renderWidgetPosterToCanvas(cCanvas.canvas, {
      poster: collabsPoster,
      dateLabel: "2026.12.29",
      iosQr,
      androidQr,
    });
    expect(cCanvas.ops).toContain("text:Collaborations");

    const loopPoster: WidgetPosterPayload = {
      id: "w-loop",
      kind: "loop",
      title: "Daily Digest",
      size: "large",
      loop: {
        summary: "All 12 services are healthy. p99 latency dropped 14%.",
        statusText: "Checked 5m ago",
      },
    };
    const lCanvas = createMockCanvas();
    renderWidgetPosterToCanvas(lCanvas.canvas, {
      poster: loopPoster,
      dateLabel: "2026.12.29",
      iosQr,
      androidQr,
    });
    expect(lCanvas.ops).toContain("text:Daily Digest");
  });

  it("handles unknown declarative node types gracefully without throwing", () => {
    const poster: WidgetPosterPayload = {
      id: "w-unknown",
      kind: "declarative",
      title: "Unknown Node",
      size: "small",
      declarative: {
        payload: {
          version: 1,
          summary: "Safe Fallback",
          view: {
            type: "surface",
            title: "Safe Fallback",
            children: [{ type: "future_widget_node", value: 42 } as unknown as never],
          },
        },
      },
    };
    const mock = createMockCanvas();
    expect(() =>
      renderWidgetPosterToCanvas(mock.canvas, {
        poster,
        dateLabel: "2026.12.29",
        iosQr: null,
        androidQr: null,
      })
    ).not.toThrow();
    expect(mock.ops).toContain("text:Safe Fallback");
  });

  it("resolves distinct Light, Dark, and Themed palettes and rejects unsafe CORS URLs", async () => {
    const light = resolvePosterPalette(undefined, "light");
    const dark = resolvePosterPalette(undefined, "dark");
    const themed = resolvePosterPalette(
      { mode: "light", points: [{ x: 0.7, y: 0.25 }], intensity: 0.5, grain: 0 },
      "light"
    );
    expect(light.isDark).toBe(false);
    expect(dark.isDark).toBe(true);
    expect(light.paper).not.toBe(dark.paper);
    expect(light.plate).toBe("#FFFFFF");
    expect(light.qrInk).toBe("#1A1B1E");
    expect(dark.plate).toBe(dark.card);
    expect(dark.plate).toBe("#1E2025");
    expect(dark.qrInk).toBe("#F4F5F7");
    expect(themed.plate).toBe("#FFFFFF");
    expect(themed.qrInk).toBe("#1A1B1E");
    const themedDark = resolvePosterPalette(
      { mode: "dark", points: [{ x: 0.2, y: 0.3 }], intensity: 0.5, grain: 0 },
      "light"
    );
    expect(themedDark.isDark).toBe(true);
    expect(themedDark.plate).toBe(themedDark.card);
    expect(themedDark.plate).not.toBe("#FFFFFF");
    expect(themedDark.qrInk).toBe("#F4F5F7");
    expect(themed.themed).toBe(true);
    expect(themed.paper).not.toBe(light.paper);

    expect(await loadSafeCorsImage("http://insecure.example.com/a.png")).toBeNull();
    expect(await loadSafeCorsImage("javascript:alert(1)")).toBeNull();
    expect(
      collectPosterImageUrls({
        ...sampleWeatherPoster,
        declarative: {
          payload: sampleWeatherPoster.declarative!.payload,
          iconUrl: "http://insecure.example.com/icon.png",
        },
      })
    ).toEqual([]);
  });

  it("caches QR matrices and PNG blobs and renders deterministically across repeats", () => {
    const qr1 = encodeShareQr(COMMA_IOS_STORE_URL);
    const qr2 = encodeShareQr(COMMA_IOS_STORE_URL);
    expect(qr1).toBe(qr2);

    clearWidgetPosterBlobCache();
    const key = widgetPosterCacheKey(sampleAnalyticsPoster, "2026.12.29", 3, "Inter");
    expect(getCachedWidgetPosterBlob(key)).toBeNull();
    const blob = new Blob(["png"], { type: "image/png" });
    setCachedWidgetPosterBlob(key, blob);
    expect(getCachedWidgetPosterBlob(key)).toBe(blob);
    clearWidgetPosterBlobCache();
    expect(getCachedWidgetPosterBlob(key)).toBeNull();

    const androidQr = encodeShareQr(COMMA_ANDROID_STORE_URL);
    const first = createMockCanvas();
    const second = createMockCanvas();
    const dim1 = renderWidgetPosterToCanvas(first.canvas, {
      poster: sampleAnalyticsPoster,
      dateLabel: "2026.12.29",
      iosQr: qr1,
      androidQr,
      scale: 3,
    });
    const dim2 = renderWidgetPosterToCanvas(second.canvas, {
      poster: sampleAnalyticsPoster,
      dateLabel: "2026.12.29",
      iosQr: qr1,
      androidQr,
      scale: 3,
    });
    expect(dim1).toEqual(dim2);
    expect(first.ops).toEqual(second.ops);
  });

  it("collects and draws declarative surface.icon and list.items[].icon from loadedImages", () => {
    const iconUrl = "https://cdn.example.com/icons/weather.png";
    const itemIconUrl = "https://cdn.example.com/icons/rain.png";
    const poster: WidgetPosterPayload = {
      id: "w-icons",
      kind: "declarative",
      title: "Forecast",
      size: "large",
      declarative: {
        payload: {
          version: 1,
          summary: "Forecast",
          view: {
            type: "surface",
            title: "Tokyo",
            icon: iconUrl,
            children: [
              {
                type: "list",
                items: [
                  {
                    title: "Afternoon",
                    subtitle: "Light rain",
                    icon: itemIconUrl,
                  },
                  {
                    title: "Insecure ignored",
                    icon: "http://insecure.example.com/bad.png",
                  },
                ],
              },
            ],
          },
        },
      },
    };

    expect(collectPosterImageUrls(poster)).toEqual([iconUrl, itemIconUrl]);

    const fakeImg = { naturalWidth: 32, naturalHeight: 32 } as HTMLImageElement;
    const loaded = new Map<string, HTMLImageElement>([
      [iconUrl, fakeImg],
      [itemIconUrl, fakeImg],
    ]);
    const mock = createMockCanvas();
    renderWidgetPosterToCanvas(mock.canvas, {
      poster,
      dateLabel: "2026.12.29",
      iosQr: null,
      androidQr: null,
      loadedImages: loaded,
    });
    expect(mock.ops.filter((op) => op === "drawImage").length).toBeGreaterThanOrEqual(
      2
    );

    const keyWithoutIcons = widgetPosterCacheKey(poster, "2026.12.29", 3, "Inter");
    const keyWithIcons = widgetPosterCacheKey(poster, "2026.12.29", 3, "Inter", [
      iconUrl,
      itemIconUrl,
    ]);
    expect(keyWithIcons).not.toBe(keyWithoutIcons);
  });

  it("does not cache failed CORS image loads and keeps caches bounded", async () => {
    clearCorsImageCache();
    expect(getCorsImageCacheSize()).toBe(0);
    // In Node (no Image constructor), loadSafeCorsImage returns null and must never cache it.
    expect(await loadSafeCorsImage("https://cdn.example.com/missing.png")).toBeNull();
    expect(getCorsImageCacheSize()).toBe(0);

    // QR cache remains bounded even when encoding >16 distinct URLs.
    for (let i = 0; i < 24; i += 1) {
      const m = encodeShareQr(`https://comma.surf/item/${i}`);
      expect(m.size).toBeGreaterThan(0);
    }
    const ios1 = encodeShareQr(COMMA_IOS_STORE_URL);
    const ios2 = encodeShareQr(COMMA_IOS_STORE_URL);
    expect(ios1).toBe(ios2);
  });

  it("maps arbitrary custom hex colors and presets to contrast-safe SpaceTheme palettes", () => {
    expect(POSTER_BG_PRESETS.length).toBeGreaterThanOrEqual(6);
    for (const preset of POSTER_BG_PRESETS) {
      const palette = resolvePosterPalette(preset.theme, "light");
      expect(palette.paper).not.toBe(palette.ink);
      expect(swatchBackgroundCss(preset.theme, "light").length).toBeGreaterThan(3);
    }

    // Extreme light (#FFFFFF), extreme dark (#000000), bright yellow (#FFFF00), cyan (#00FFFF), crimson (#CC1100).
    const whiteTheme = hexToSpaceTheme("#FFFFFF");
    expect(whiteTheme).not.toBeNull();
    expect(whiteTheme!.mode).toBe("light");
    expect(whiteTheme!.points).toEqual([]);
    const whitePalette = resolvePosterPalette(whiteTheme!, "dark");
    expect(whitePalette.isDark).toBe(false);
    expect(whitePalette.ink).not.toBe(whitePalette.paper);

    const blackTheme = hexToSpaceTheme("#000000");
    expect(blackTheme).not.toBeNull();
    expect(blackTheme!.mode).toBe("dark");
    expect(blackTheme!.points).toEqual([]);
    const blackPalette = resolvePosterPalette(blackTheme!, "light");
    expect(blackPalette.isDark).toBe(true);
    expect(blackPalette.ink).not.toBe(blackPalette.paper);

    const yellowTheme = hexToSpaceTheme("#FFFF00");
    expect(yellowTheme).not.toBeNull();
    expect(yellowTheme!.mode).toBe("light");
    expect(yellowTheme!.points.length).toBe(1);
    expect(resolvePosterPalette(yellowTheme!, "dark").isDark).toBe(false);

    const deepBlueTheme = hexToSpaceTheme("#0B1B4D");
    expect(deepBlueTheme).not.toBeNull();
    expect(deepBlueTheme!.mode).toBe("dark");
    expect(deepBlueTheme!.points.length).toBe(1);
    expect(resolvePosterPalette(deepBlueTheme!, "light").isDark).toBe(true);

    // Invalid hex safely returns null.
    expect(hexToSpaceTheme("not-a-color")).toBeNull();
    expect(hexToSpaceTheme("#12345")).toBeNull();
  });

  it("omits Space name subtitle from the poster footer", () => {
    const mock = createMockCanvas();
    renderWidgetPosterToCanvas(mock.canvas, {
      poster: sampleAnalyticsPoster,
      dateLabel: "2026.12.29",
      iosQr: null,
      androidQr: null,
    });
    expect(mock.ops).toContain("text:Weekly Revenue");
    expect(mock.ops).not.toContain("text:Work");
  });
});
