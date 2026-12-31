import userEvent from "@testing-library/user-event";
import { commaThemeLightnessMax, commaThemeLightnessMin } from "@comma/ui/tokens";
import {
  defaultCommaClientSettings,
  type CommaClientSettings,
} from "@comma/native-bridge";
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { act, render, screen, waitFor } from "@comma/test-utils/render";

import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import {
  CommaAppearanceProvider,
  CommaReducedMotionRootSync,
  defaultCommaAppearancePreferences,
  resolveCommaThemeSeed,
  useCommaAppearance,
  useCommaWindowTransparencyTarget,
} from "../components/commaAppearance";
import {
  CommaWebClientSettingsProvider,
  commaClientSettingsStorageKey,
} from "../components/commaClientSettings";
import { useShownSpaceTheme } from "../components/home/spaces/spaceWorn";
import {
  plainSpaceTheme,
  type SpaceThemeMode,
} from "../components/home/theme/spaceThemeMath";
import {
  legacyCommaAppearanceStorageKey,
  readLegacyCommaClientSettings,
} from "../components/readLegacyCommaClientSettings";

let systemThemeListener: ((event: MediaQueryListEvent) => void) | undefined;
let systemReducedMotionListener: ((event: MediaQueryListEvent) => void) | undefined;
let nativeBridge: ReturnType<typeof installNativeBridgeMock>;

const AppearanceProbe = () => {
  const appearance = useCommaAppearance();
  return (
    <>
      <output aria-label="appearance">
        {appearance.theme}:{appearance.resolvedTheme}:{appearance.fontSize}:
        {String(appearance.pointerCursors)}:{String(appearance.reducedMotion)}
      </output>
      <button onClick={() => appearance.setTheme("dark")} type="button">
        Dark
      </button>
      <button onClick={() => appearance.setTheme("default")} type="button">
        Theme Default
      </button>
      <button onClick={() => appearance.setTheme("light")} type="button">
        Soft Light
      </button>
      <button onClick={() => appearance.setTheme("signal-dark")} type="button">
        Signal Dark
      </button>
      <button onClick={() => appearance.setTheme("custom")} type="button">
        Custom
      </button>
      <button onClick={() => appearance.setCustomHue(120)} type="button">
        Hue 120
      </button>
      <button onClick={() => appearance.setCustomChroma(0.08)} type="button">
        Chroma 0.08
      </button>
      <button onClick={() => appearance.setCustomLightness(0.6)} type="button">
        Lightness 0.6
      </button>
      <button onClick={() => appearance.setCustomScheme("dark")} type="button">
        Custom dark
      </button>
      <button onClick={() => appearance.setCustomScheme("light")} type="button">
        Custom light
      </button>
      <button onClick={() => appearance.setFontSize("large")} type="button">
        Large
      </button>
      <button onClick={() => appearance.setFontSize("default")} type="button">
        Default
      </button>
      <button onClick={() => appearance.setPointerCursors(true)} type="button">
        Pointer on
      </button>
      <button onClick={() => appearance.setPointerCursors(false)} type="button">
        Pointer off
      </button>
      <button onClick={() => appearance.setReducedMotion(true)} type="button">
        Motion reduced
      </button>
      <button onClick={() => appearance.setReducedMotion(false)} type="button">
        Motion restored
      </button>
      <button onClick={() => appearance.setWindowTranslucency(false)} type="button">
        Opaque window
      </button>
      <button onClick={() => appearance.setWindowTransparency(80)} type="button">
        Transparency 80
      </button>
    </>
  );
};

const shownWindowTransparency = () =>
  screen
    .getByTestId("window-shell")
    .style.getPropertyValue("--comma-window-transparency");

/** The app shell: it shows the window transparency, and the slider previews there. */
const WindowShellProbe = () => {
  const { preview, ref } = useCommaWindowTransparencyTarget();
  return (
    <>
      <div data-testid="window-shell" ref={ref} />
      <button onClick={() => preview(37)} type="button">
        Preview 37
      </button>
    </>
  );
};

const SpaceThemeDriver = ({ mode }: { mode: SpaceThemeMode }) => {
  useShownSpaceTheme(true, { ...plainSpaceTheme, mode });
  return null;
};

const windowWithSpace = (mode?: SpaceThemeMode) => (
  <CommaWebClientSettingsProvider>
    <CommaAppearanceProvider>
      {mode && <SpaceThemeDriver mode={mode} />}
      <AppearanceProbe />
    </CommaAppearanceProvider>
  </CommaWebClientSettingsProvider>
);

const renderWithClientSettings = (children: React.ReactNode) =>
  render(<CommaWebClientSettingsProvider>{children}</CommaWebClientSettingsProvider>);

const readStoredClientSettings = () =>
  JSON.parse(
    localStorage.getItem(commaClientSettingsStorageKey)!
  ) as CommaClientSettings;

const writeClientSettings = (settings: CommaClientSettings) => {
  localStorage.setItem(commaClientSettingsStorageKey, JSON.stringify(settings));
};

describe("CommaAppearanceProvider", () => {
  beforeEach(() => {
    localStorage.clear();
    nativeBridge = installNativeBridgeMock({ platform: "electron" });
    systemThemeListener = undefined;
    systemReducedMotionListener = undefined;
    vi.stubGlobal(
      "matchMedia",
      vi.fn((query: string) => ({
        matches: false,
        media: query,
        onchange: null,
        addEventListener: vi.fn(
          (event: string, listener: (event: MediaQueryListEvent) => void) => {
            if (event !== "change") return;
            if (query === "(prefers-reduced-motion: reduce)") {
              systemReducedMotionListener = listener;
            } else {
              systemThemeListener = listener;
            }
          }
        ),
        removeEventListener: vi.fn(),
        addListener: vi.fn(),
        removeListener: vi.fn(),
        dispatchEvent: vi.fn(),
      }))
    );
  });

  afterEach(() => {
    localStorage.clear();
    delete document.documentElement.dataset.theme;
    delete document.documentElement.dataset.commaFontSize;
    delete document.documentElement.dataset.commaPointerCursors;
    delete document.documentElement.dataset.commaReducedMotion;
    vi.unstubAllGlobals();
    Reflect.deleteProperty(globalThis, "commaNative");
  });

  it("uses the saved theme in a read-only window without publishing native appearance", () => {
    writeClientSettings({
      ...defaultCommaClientSettings,
      appearance: { ...defaultCommaClientSettings.appearance, theme: "dark" },
    });
    renderWithClientSettings(
      <CommaAppearanceProvider syncNativeAppearance={false}>
        <AppearanceProbe />
      </CommaAppearanceProvider>
    );

    expect(document.documentElement.dataset.theme).toBe("Dark mode");
    expect(nativeBridge.appearance.setResolvedTheme).not.toHaveBeenCalled();
  });

  it("reads the old appearance key only as a migration source", async () => {
    localStorage.setItem(
      legacyCommaAppearanceStorageKey,
      JSON.stringify({
        theme: "dark",
        fontSize: "large",
        pointerCursors: true,
        reducedMotion: true,
      })
    );

    expect(readLegacyCommaClientSettings().appearance).toEqual({
      theme: "dark",
      fontFamily: null,
      fontSize: "large",
      pointerCursors: true,
      reducedMotion: true,
      customHue: 263,
      customChroma: defaultCommaAppearancePreferences.customChroma,
      customLightness: defaultCommaAppearancePreferences.customLightness,
      customScheme: "system",
      windowTranslucency: true,
      windowTransparency: 50,
    });

    renderWithClientSettings(
      <CommaAppearanceProvider>
        <AppearanceProbe />
      </CommaAppearanceProvider>
    );
    await waitFor(() =>
      expect(readStoredClientSettings().appearance.theme).toBe("dark")
    );
    expect(localStorage.getItem(legacyCommaAppearanceStorageKey)).not.toBeNull();
  });

  it("applies, persists, and restores font size, pointer cursors, and reduced motion preferences", async () => {
    const firstRender = renderWithClientSettings(
      <CommaAppearanceProvider>
        <AppearanceProbe />
      </CommaAppearanceProvider>
    );

    expect(screen.getByLabelText("appearance")).toHaveTextContent(
      "default:Light mode:default:false:false"
    );

    await userEvent.click(screen.getByRole("button", { name: "Large" }));
    await userEvent.click(screen.getByRole("button", { name: "Pointer on" }));
    await userEvent.click(screen.getByRole("button", { name: "Motion reduced" }));

    expect(document.documentElement.dataset.commaFontSize).toBe("large");
    expect(document.documentElement.dataset.commaPointerCursors).toBe("true");
    expect(document.documentElement.dataset.commaReducedMotion).toBe("true");

    firstRender.unmount();
    for (const attribute of [
      "data-theme",
      "data-comma-theme",
      "data-comma-font-size",
      "data-comma-pointer-cursors",
      "data-comma-reduced-motion",
    ]) {
      expect(document.documentElement).not.toHaveAttribute(attribute);
    }
    for (const property of ["--comma-theme-h", "--comma-theme-c", "--comma-theme-l"]) {
      expect(document.documentElement.style.getPropertyValue(property)).toBe("");
    }
    renderWithClientSettings(
      <CommaAppearanceProvider>
        <AppearanceProbe />
      </CommaAppearanceProvider>
    );
    expect(screen.getByLabelText("appearance")).toHaveTextContent(
      "default:Light mode:large:true:true"
    );

    await userEvent.click(screen.getByRole("button", { name: "Default" }));
    await userEvent.click(screen.getByRole("button", { name: "Pointer off" }));
    await userEvent.click(screen.getByRole("button", { name: "Motion restored" }));

    await waitFor(() =>
      expect(readStoredClientSettings().appearance).toEqual(
        defaultCommaAppearancePreferences
      )
    );
  });

  it("applies and persists the window ground's translucency, and shows its transparency on the shell", async () => {
    const view = renderWithClientSettings(
      <CommaAppearanceProvider>
        <AppearanceProbe />
        <WindowShellProbe />
      </CommaAppearanceProvider>
    );
    const root = document.documentElement;
    expect(root.dataset.commaWindowTranslucency).toBe("on");
    expect(shownWindowTransparency()).toBe("50%");

    // A preview shows until the saved value changes.
    await userEvent.click(screen.getByRole("button", { name: "Preview 37" }));
    expect(shownWindowTransparency()).toBe("37%");
    await userEvent.click(screen.getByRole("button", { name: "Transparency 80" }));
    await userEvent.click(screen.getByRole("button", { name: "Opaque window" }));

    expect(root.dataset.commaWindowTranslucency).toBe("off");
    expect(shownWindowTransparency()).toBe("80%");
    await waitFor(() =>
      expect(readStoredClientSettings().appearance).toMatchObject({
        windowTranslucency: false,
        windowTransparency: 80,
      })
    );

    view.unmount();
    expect(root).not.toHaveAttribute("data-comma-window-translucency");
  });

  it("publishes the effective system motion preference without persisting it", () => {
    renderWithClientSettings(
      <CommaAppearanceProvider>
        <AppearanceProbe />
      </CommaAppearanceProvider>
    );

    expect(document.documentElement.dataset.commaReducedMotion).toBeUndefined();

    act(() => {
      systemReducedMotionListener?.({ matches: true } as MediaQueryListEvent);
    });

    expect(document.documentElement.dataset.commaReducedMotion).toBe("true");
    expect(screen.getByLabelText("appearance")).toHaveTextContent(
      "default:Light mode:default:false:false"
    );
    expect(readStoredClientSettings().appearance.reducedMotion).toBe(false);

    act(() => {
      systemReducedMotionListener?.({ matches: false } as MediaQueryListEvent);
    });
    expect(document.documentElement.dataset.commaReducedMotion).toBeUndefined();
  });

  it("syncs only reduced motion for standalone renderers", () => {
    writeClientSettings({
      ...structuredClone(defaultCommaClientSettings),
      appearance: {
        ...defaultCommaAppearancePreferences,
        fontSize: "large",
        pointerCursors: true,
        reducedMotion: true,
        theme: "dark",
      },
    });

    renderWithClientSettings(
      <CommaReducedMotionRootSync>
        <div>Standalone renderer</div>
      </CommaReducedMotionRootSync>
    );

    expect(document.documentElement.dataset.commaReducedMotion).toBe("true");
    expect(document.documentElement.dataset.theme).toBeUndefined();
    expect(document.documentElement.dataset.commaFontSize).toBeUndefined();
    expect(document.documentElement.dataset.commaPointerCursors).toBeUndefined();
    expect(nativeBridge.appearance.setResolvedTheme).not.toHaveBeenCalled();

    writeClientSettings({
      ...structuredClone(defaultCommaClientSettings),
      appearance: {
        ...defaultCommaAppearancePreferences,
        fontSize: "large",
        pointerCursors: true,
        reducedMotion: false,
        theme: "dark",
      },
    });
    act(() => {
      window.dispatchEvent(
        new StorageEvent("storage", {
          key: commaClientSettingsStorageKey,
          newValue: localStorage.getItem(commaClientSettingsStorageKey),
        })
      );
    });
    expect(document.documentElement.dataset.commaReducedMotion).toBeUndefined();

    act(() => {
      systemReducedMotionListener?.({ matches: true } as MediaQueryListEvent);
    });
    expect(document.documentElement.dataset.commaReducedMotion).toBe("true");
  });

  it("maps legacy theme ids and resolves theme seed math cleanly", () => {
    for (const theme of ["magic-blue", "twilight", "ink", "classic-dark"] as const) {
      localStorage.setItem(
        legacyCommaAppearanceStorageKey,
        JSON.stringify({
          theme,
          fontSize: "default",
          pointerCursors: false,
          reducedMotion: false,
        })
      );
      expect(readLegacyCommaClientSettings().appearance.theme).toBe("dark");
    }

    for (const theme of ["system", "paper", "pure-light"] as const) {
      localStorage.setItem(
        legacyCommaAppearanceStorageKey,
        JSON.stringify({
          theme,
          fontSize: "default",
          pointerCursors: false,
          reducedMotion: false,
        })
      );
      expect(readLegacyCommaClientSettings().appearance.theme).toBe("default");
    }

    localStorage.setItem(
      legacyCommaAppearanceStorageKey,
      JSON.stringify({
        ...defaultCommaAppearancePreferences,
        theme: "custom",
        customLightness: 1,
      })
    );
    expect(readLegacyCommaClientSettings().appearance.customLightness).toBe(
      commaThemeLightnessMax
    );
    localStorage.setItem(
      legacyCommaAppearanceStorageKey,
      JSON.stringify({
        ...defaultCommaAppearancePreferences,
        theme: "custom",
        customLightness: 0,
      })
    );
    expect(readLegacyCommaClientSettings().appearance.customLightness).toBe(
      commaThemeLightnessMin
    );

    expect(resolveCommaThemeSeed("default", "Light mode", 120, 0.08).chroma).toBe(0);
    expect(
      resolveCommaThemeSeed("light", "Light mode", 120, 0.08).chroma
    ).toBeGreaterThan(0);
    expect(resolveCommaThemeSeed("custom", "Light mode", 120, 0.08)).toEqual({
      hueDeg: 120,
      chroma: 0.08,
      lightness: defaultCommaAppearancePreferences.customLightness,
    });
  });

  it("follows a Space theme until the window leaves the Space", () => {
    writeClientSettings({
      ...defaultCommaClientSettings,
      appearance: { ...defaultCommaClientSettings.appearance, theme: "light" },
    });

    const { rerender } = render(windowWithSpace("dark"));
    expect(document.documentElement.dataset.theme).toBe("Dark mode");

    rerender(windowWithSpace("light"));
    expect(document.documentElement.dataset.theme).toBe("Light mode");

    rerender(windowWithSpace("auto"));
    expect(document.documentElement.dataset.theme).toBe("Light mode");
    act(() => {
      systemThemeListener?.({ matches: true } as MediaQueryListEvent);
    });
    expect(document.documentElement.dataset.theme).toBe("Dark mode");

    rerender(windowWithSpace());
    expect(document.documentElement.dataset.theme).toBe("Light mode");
  });
});
