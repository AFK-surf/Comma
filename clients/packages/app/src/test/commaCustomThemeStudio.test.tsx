import { installUiClock } from "@comma/ui/clock";
import { createVirtualUiClock } from "@comma/ui/clock/virtual";
import { CommaI18nProvider } from "@comma/i18n/react";
import { initializeCommaI18n } from "@comma/i18n";
import {
  appPreferencesSchema,
  defaultCommaClientSettings,
  type AppPreferences,
  type AppPreferencesPatch,
} from "@comma/native-bridge";
import { act, cleanup, fireEvent, render, screen } from "@comma/test-utils/render";
import {
  createNativeStateBridgeMock,
  installNativeBridgeMock,
} from "@comma/test-utils/native-bridge";

import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import {
  CommaAppearanceProvider,
  defaultCommaAppearancePreferences,
} from "../components/commaAppearance";
import {
  CommaElectronClientSettingsProvider,
  CommaWebClientSettingsProvider,
  commaClientSettingsStorageKey,
} from "../components/commaClientSettings";
import {
  CustomThemeStudio,
  channelCenter,
  type IndicatorChannel,
} from "../components/commaCustomThemeStudio";

const padRect = {
  left: 0,
  top: 0,
  width: 200,
  height: 100,
  right: 200,
  bottom: 100,
  x: 0,
  y: 0,
  toJSON() {
    return this;
  },
} as DOMRect;

const defaults = defaultCommaAppearancePreferences;
const padName = "Hue, chroma, and lightness pad";
const separatedColor = {
  hue: 90,
  chroma: 0.08,
  lightness: 0.56,
} as const;

const renderStudio = (
  color: { hue: number; chroma: number; lightness: number } = {
    hue: defaults.customHue,
    chroma: defaults.customChroma,
    lightness: defaults.customLightness,
  }
) => {
  localStorage.setItem(
    commaClientSettingsStorageKey,
    JSON.stringify({
      ...structuredClone(defaultCommaClientSettings),
      appearance: {
        ...defaults,
        theme: "custom",
        customHue: color.hue,
        customChroma: color.chroma,
        customLightness: color.lightness,
      },
    })
  );
  render(
    <CommaWebClientSettingsProvider>
      <CommaAppearanceProvider>
        <CommaI18nProvider>
          <CustomThemeStudio />
        </CommaI18nProvider>
      </CommaAppearanceProvider>
    </CommaWebClientSettingsProvider>
  );
  const pad = screen.getByRole("group", { name: padName });
  pad.getBoundingClientRect = () => padRect;
  return pad;
};

const indicatorsByChannel = (pad: HTMLElement) =>
  Object.fromEntries(
    [...pad.querySelectorAll("[data-slot='studio-indicator']")].map((node) => [
      node.getAttribute("data-channel"),
      node,
    ])
  ) as Record<IndicatorChannel, HTMLElement>;

describe("CustomThemeStudio", () => {
  beforeEach(() => {
    initializeCommaI18n(["en"]);
    installNativeBridgeMock({ platform: "electron" });
    localStorage.clear();
  });

  afterEach(() => {
    localStorage.clear();
    delete document.documentElement.dataset.theme;
    delete document.documentElement.dataset.commaTheme;
  });

  it("announces keyboard mutations on each channel slider", () => {
    renderStudio();
    const hue = screen.getByRole("slider", { name: "Hue" });
    const chroma = screen.getByRole("slider", { name: "Chroma" });
    const lightness = screen.getByRole("slider", { name: "Lightness" });

    const hueNow = hue.getAttribute("aria-valuenow");
    fireEvent.keyDown(hue, { key: "ArrowRight" });
    expect(hue).not.toHaveAttribute("aria-valuenow", hueNow ?? "");

    fireEvent.keyDown(lightness, { key: "End" });
    expect(lightness).toHaveAttribute("aria-valuenow", "64");
    fireEvent.keyDown(lightness, { key: "Home" });
    expect(lightness).toHaveAttribute("aria-valuenow", "36");

    fireEvent.keyDown(chroma, { key: "Home" });
    expect(chroma).toHaveAttribute("aria-valuenow", "0");
  });

  it("settles an indicator to the same place at a moment whatever the frame rate before it", () => {
    // Hue is dragged past the pad's edge and let go at 400ms; at 600ms it is
    // still springing back.
    const hueAt600ms = (frameMs: number) => {
      const clock = createVirtualUiClock({ frameMs });
      const restore = installUiClock(clock);
      try {
        const pad = renderStudio(separatedColor);
        act(() => clock.advance(200));
        const rest = channelCenter(
          "hue",
          separatedColor.hue,
          separatedColor.chroma,
          separatedColor.lightness,
          200,
          100
        );
        fireEvent.pointerDown(pad, { clientX: rest.x, clientY: rest.y, pointerId: 1 });
        fireEvent.pointerMove(pad, { clientX: 290, clientY: 40, pointerId: 1 });
        act(() => clock.advance(200));
        fireEvent.pointerUp(pad, { clientX: 290, clientY: 40, pointerId: 1 });
        act(() => clock.advance(200));
        const transform = indicatorsByChannel(pad).hue.style.transform;
        cleanup();
        return transform;
      } finally {
        restore();
      }
    };
    const at60fps = hueAt600ms(1000 / 60);
    expect(hueAt600ms(100)).toBe(at60fps);
    // One frame after the release, at 600ms: straight to the moment.
    expect(hueAt600ms(200)).toBe(at60fps);
  });

  it("implements the complete bounded Hue slider keyboard range", () => {
    renderStudio({
      hue: 180,
      chroma: defaults.customChroma,
      lightness: defaults.customLightness,
    });
    const hue = screen.getByRole("slider", { name: "Hue" });

    expect(hue).toHaveAttribute("aria-valuemin", "0");
    expect(hue).toHaveAttribute("aria-valuemax", "360");
    expect(hue).toHaveAttribute("aria-valuenow", "180");

    fireEvent.keyDown(hue, { key: "ArrowUp" });
    expect(hue).toHaveAttribute("aria-valuenow", "181");
    fireEvent.keyDown(hue, { key: "ArrowDown" });
    expect(hue).toHaveAttribute("aria-valuenow", "180");
    fireEvent.keyDown(hue, { key: "ArrowRight" });
    expect(hue).toHaveAttribute("aria-valuenow", "181");
    fireEvent.keyDown(hue, { key: "ArrowLeft" });
    expect(hue).toHaveAttribute("aria-valuenow", "180");

    fireEvent.keyDown(hue, { key: "Home" });
    expect(hue).toHaveAttribute("aria-valuenow", "0");
    fireEvent.keyDown(hue, { key: "ArrowLeft" });
    expect(hue).toHaveAttribute("aria-valuenow", "0");
    fireEvent.keyDown(hue, { key: "ArrowDown" });
    expect(hue).toHaveAttribute("aria-valuenow", "0");
    fireEvent.keyDown(hue, { key: "End" });
    expect(hue).toHaveAttribute("aria-valuenow", "360");
    fireEvent.keyDown(hue, { key: "ArrowRight" });
    expect(hue).toHaveAttribute("aria-valuenow", "360");
    fireEvent.keyDown(hue, { key: "ArrowUp" });
    expect(hue).toHaveAttribute("aria-valuenow", "360");
  });

  it("announces a near-seam Hue as the supported upper endpoint", () => {
    renderStudio({
      hue: 359.6,
      chroma: defaults.customChroma,
      lightness: defaults.customLightness,
    });

    const hue = screen.getByRole("slider", { name: "Hue" });
    expect(hue).toHaveAttribute("aria-valuenow", "360");
    fireEvent.keyDown(hue, { key: "ArrowDown" });
    expect(hue).toHaveAttribute("aria-valuenow", "359");
  });
});

// Exercise the Electron settings owner with controlled save acknowledgments.
describe("CustomThemeStudio with asynchronous settings", () => {
  beforeEach(() => initializeCommaI18n(["en"]));

  afterEach(() => {
    Reflect.deleteProperty(globalThis, "commaNative");
    delete document.documentElement.dataset.theme;
    delete document.documentElement.dataset.commaTheme;
  });

  function renderElectronStudio() {
    let preferences = appPreferencesSchema.parse({
      launchAtLogin: false,
      showInDock: true,
      showInMenuBar: true,
      clientSettings: {
        ...structuredClone(defaultCommaClientSettings),
        appearance: {
          ...defaults,
          theme: "custom",
          customHue: separatedColor.hue,
          customChroma: separatedColor.chroma,
          customLightness: separatedColor.lightness,
        },
      },
    });
    const saves: Array<{
      patch: AppPreferencesPatch;
      resolve: (snapshot: AppPreferences) => void;
      reject: (error: Error) => void;
    }> = [];
    const update = vi.fn(
      (patch: AppPreferencesPatch) =>
        new Promise<AppPreferences>((resolve, reject) => {
          saves.push({ patch, resolve, reject });
        })
    );
    const state = createNativeStateBridgeMock(() => preferences);
    installNativeBridgeMock({
      platform: "electron",
      appPreferences: { state, update },
    });
    render(
      <CommaElectronClientSettingsProvider initialPreferences={preferences}>
        <CommaAppearanceProvider>
          <CommaI18nProvider>
            <CustomThemeStudio />
          </CommaI18nProvider>
        </CommaAppearanceProvider>
      </CommaElectronClientSettingsProvider>
    );
    const pad = screen.getByRole("group", { name: padName });
    pad.getBoundingClientRect = () => padRect;
    const hueSlider = screen.getByRole("slider", { name: "Hue" });
    const root = document.documentElement;
    const hue = () => hueSlider.getAttribute("aria-valuenow");
    const rootHue = () => root.style.getPropertyValue("--comma-theme-h");
    const beginDrag = () => {
      const rest = channelCenter("hue", 90, 0.08, 0.56, 200, 100);
      fireEvent.pointerDown(pad, {
        clientX: rest.x,
        clientY: rest.y,
        pointerId: 1,
      });
    };
    const move = (x: number) =>
      fireEvent.pointerMove(pad, { clientX: x, clientY: 40, pointerId: 1 });
    const release = () => fireEvent.pointerUp(pad, { pointerId: 1 });
    const accept = async (index: number) => {
      const save = saves[index]!;
      preferences = appPreferencesSchema.parse({
        ...preferences,
        revision: preferences.revision + 1,
        clientSettings: {
          ...preferences.clientSettings,
          appearance: {
            ...preferences.clientSettings!.appearance,
            ...save.patch.clientSettings?.appearance,
          },
        },
      });
      await act(async () => save.resolve(preferences));
    };
    const reject = async (index: number) => {
      await act(async () => saves[index]!.reject(new Error("Save failed")));
    };
    return { pad, hue, rootHue, beginDrag, move, release, accept, reject, update };
  }

  it("keeps the draft visible until Main accepts the released color", async () => {
    const studio = renderElectronStudio();
    studio.beginDrag();
    studio.move(150);
    expect(studio.hue()).toBe("270");
    expect(studio.rootHue()).toBe("90deg");
    expect(studio.update).not.toHaveBeenCalled();

    studio.release();
    expect(studio.update).toHaveBeenCalledTimes(1);
    expect(studio.hue()).toBe("270");
    expect(studio.rootHue()).toBe("90deg");

    await studio.accept(0);
    expect(studio.hue()).toBe("270");
    expect(studio.rootHue()).toBe("270deg");
  });

  it("restores the owner color after a failed save and permits another drag", async () => {
    const studio = renderElectronStudio();
    studio.beginDrag();
    studio.move(150);
    studio.release();
    expect(studio.hue()).toBe("270");

    await studio.reject(0);
    expect(studio.hue()).toBe("90");
    expect(studio.rootHue()).toBe("90deg");

    studio.beginDrag();
    studio.move(100);
    studio.release();
    await studio.accept(1);
    expect(studio.hue()).toBe("180");
    expect(studio.rootHue()).toBe("180deg");
    expect(studio.update).toHaveBeenCalledTimes(2);
  });

  it("does not clear a newer drag when the previous save settles", async () => {
    const studio = renderElectronStudio();
    studio.beginDrag();
    studio.move(150);
    studio.release();

    const rest = channelCenter("hue", 270, 0.08, 0.56, 200, 100);
    fireEvent.pointerDown(studio.pad, {
      clientX: rest.x,
      clientY: rest.y,
      pointerId: 1,
    });
    studio.move(100);
    expect(studio.hue()).toBe("180");
    await studio.accept(0);
    expect(studio.hue()).toBe("180");
    expect(studio.rootHue()).toBe("270deg");
    expect(studio.update).toHaveBeenCalledTimes(1);

    studio.release();
    expect(studio.hue()).toBe("180");
    await studio.accept(1);
    expect(studio.hue()).toBe("180");
    expect(studio.rootHue()).toBe("180deg");
    expect(studio.update).toHaveBeenCalledTimes(2);
  });
});
