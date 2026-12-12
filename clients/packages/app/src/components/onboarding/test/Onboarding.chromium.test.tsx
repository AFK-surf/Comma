import "@comma/ui/styles.css";
import "@comma/app/styles.css";
import { initializeCommaI18n } from "@comma/i18n";
import { CommaI18nProvider } from "@comma/i18n/react";
import { defaultOpenCommaShortcut } from "@comma/native-bridge";
import { cleanup, render } from "@comma/test-utils/render";
import { afterEach, describe, expect, it } from "vitest";
import { page, userEvent } from "vitest/browser";
import { OnboardingOverlay } from "../OnboardingOverlay";
import type { OnboardingStart } from "../onboardingSetup";
import { PermissionsPanel } from "../permissions/PermissionsPanel";
import type { OnboardingPluginList } from "../useOnboardingPlugins";

afterEach(cleanup);

const locale = initializeCommaI18n(["en"]);

const readyPlugins: OnboardingPluginList = {
  status: "ready",
  rows: [
    {
      brand: "google",
      id: "google",
      name: "Google Workspace",
      summary: "Workspace",
      connection: "idle",
    },
    {
      brand: "github",
      id: "github",
      name: "GitHub",
      summary: "Repositories",
      connection: "connected",
    },
    {
      brand: "notion",
      id: "notion",
      name: "Notion",
      summary: "Pages",
      connection: "connecting",
    },
  ],
};

interface OnboardingScenarioOptions {
  dark?: boolean;
  locale?: "en" | "zh-CN";
  mac?: boolean;
  macRefused?: boolean;
  plugins?: OnboardingPluginList;
  presentation?: "overlay" | "window";
  reducedMotion?: boolean;
  saveFails?: boolean;
  shortcuts?: boolean;
}

function renderOnboarding(start: OnboardingStart, options?: OnboardingScenarioOptions) {
  const activeLocale = options?.locale ?? locale;
  return render(
    <CommaI18nProvider locale={activeLocale}>
      <OnboardingOverlay
        initialResults={{
          apps: { item: "apps", connected: ["GitHub"] },
          name: { item: "name", name: "Atlas", named: true },
        }}
        initialStage={start}
        onComplete={() => undefined}
        onConnectPlugin={() => undefined}
        onExited={() => undefined}
        onSaveRouterName={() =>
          options?.saveFails
            ? Promise.reject(new Error("Save failed"))
            : Promise.resolve()
        }
        openShortcut={options?.shortcuts ? defaultOpenCommaShortcut : undefined}
        plugins={options?.plugins ?? readyPlugins}
        presentation={options?.presentation ?? "overlay"}
        renderPermissions={
          options?.mac
            ? (slot) => (
                <PermissionsPanel
                  assistantName={slot.assistantName}
                  onAdvance={slot.onAdvance}
                  onAllow={() => undefined}
                  onOpenSettings={() => undefined}
                  rows={[
                    {
                      id: "accessibility",
                      action: "done",
                      failed: false,
                      waiting: false,
                    },
                    {
                      id: "screenRecording",
                      action: options.macRefused ? "idle" : "pending",
                      failed: false,
                      waiting: !options.macRefused,
                    },
                    {
                      id: "notifications",
                      action: options.macRefused ? "settings" : "idle",
                      failed: false,
                      waiting: false,
                    },
                  ]}
                />
              )
            : undefined
        }
        routerName={activeLocale === "zh-CN" ? "小逗" : "Atlas"}
        workspace={{ status: "ready", workspaceId: "wsp_test" }}
      />
    </CommaI18nProvider>
  );
}

describe("OnboardingOverlay", () => {
  it.each([
    ["intro", "intro", {}],
    ["intro (zh-CN)", "intro", { locale: "zh-CN" as const, mac: true }],
    ["greeting", "greeting", { mac: true }],
    ["apps", "apps", {}],
    ["apps (load failed)", "apps", { plugins: { status: "unavailable" as const } }],
    ["apps (loading)", "apps", { plugins: { status: "loading" as const } }],
    ["apps (dark)", "apps", { dark: true }],
    ["after-apps", "after-apps", {}],
    ["name", "name", {}],
    ["name (save failed)", "name", { saveFails: true }],
    ["after-name", "after-name", { mac: true }],
    ["permissions", "permissions", { mac: true }],
    ["permissions (refused)", "permissions", { mac: true, macRefused: true }],
    ["after-permissions", "after-permissions", { mac: true }],
    [
      "shortcut",
      "shortcut",
      { mac: true, presentation: "window" as const, shortcuts: true },
    ],
    [
      "shortcut (reduced motion)",
      "shortcut",
      {
        mac: true,
        presentation: "window" as const,
        reducedMotion: true,
        shortcuts: true,
      },
    ],
    ["welcome", "welcome", { presentation: "window" as const }],
  ] as const)(
    "renders stage %s in real browser layout",
    async (_label, stage, options) => {
      await page.viewport(1280, 800);
      const root = document.documentElement;
      const isZh = "locale" in options && options.locale === "zh-CN";
      const isReduced = "reducedMotion" in options && options.reducedMotion;
      const isDark = "dark" in options && options.dark;

      if (isZh) initializeCommaI18n(["zh-CN"]);
      if (isReduced) root.setAttribute("data-comma-reduced-motion", "true");
      if (isDark) {
        root.classList.add("dark");
        root.setAttribute("data-theme", "Dark mode");
      }

      try {
        renderOnboarding(stage, options);
        const dialog = page.getByRole("dialog");
        await expect.element(dialog).toBeVisible();
        expect(dialog.element().getBoundingClientRect().width).toBeGreaterThan(0);
        if ("saveFails" in options && options.saveFails) {
          await userEvent.click(page.getByRole("button", { name: "Nova" }));
          await userEvent.click(page.getByRole("button", { name: "Continue" }));
          await expect
            .element(page.getByText("Couldn’t save the name. Try again."))
            .toBeVisible();
        }
      } finally {
        if (isZh) initializeCommaI18n(["en"]);
        if (isReduced) root.removeAttribute("data-comma-reduced-motion");
        if (isDark) {
          root.classList.remove("dark");
          root.setAttribute("data-theme", "Light mode");
        }
      }
    }
  );
});
