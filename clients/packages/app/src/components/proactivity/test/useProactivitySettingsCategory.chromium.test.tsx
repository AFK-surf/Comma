import "@comma/app/styles.css";
import { CommaI18nProvider } from "@comma/i18n/react";
import { act, cleanup, render } from "@comma/test-utils/render";
import {
  createSettingsRegistry,
  SettingsDialog,
  type SettingsCategoryDefinition,
} from "@comma/ui/components/settings";
import { afterEach, expect, it } from "vitest";
import { page } from "vitest/browser";
import {
  defaultProactivitySettings,
  type LocalCliSettings,
  type ProactivityRuntimeSnapshot,
} from "../proactivitySettingsTypes";
import { useProactivitySettingsCategory } from "../useProactivitySettingsCategory";

// Settings › Proactive suggestions says what Comma reads, keeps and sends. Each of its
// descriptions is read whole, in a real layout, however long it runs in a language or at a width.

afterEach(cleanup);

const runtime: ProactivityRuntimeSnapshot = {
  sensorStatus: "running",
  accessibilityGranted: false,
  filesAndFoldersScope: "electron_main",
  screenRecordingRequested: false,
  mutedApps: [],
  allowlistedPasteApps: [
    { bundleId: "com.tinyspeck.slackmacgap", appName: "Slack", verified: true },
  ],
  todayStats: { shownCount: 2, dailyShowLimit: 8, t1Calls: 3, dailyT1Limit: 120 },
  authEpoch: 1,
};

// Every coding tool in a state of its own, and a remembered folder whose name is one long word:
// no hyphen or space to break at.
const localCli: LocalCliSettings = {
  deviceName: "Lin’s MacBook Pro",
  preferences: [
    { runtime: "claude", enabled: true, available: true, accountSource: "local_cli" },
    { runtime: "codex", enabled: false, available: true, accountSource: "local_cli" },
    { runtime: "cursor", enabled: false, available: false },
    { runtime: "dsh", enabled: true, available: true, accountSource: "workspace" },
    { runtime: "agy", enabled: true, available: true, accountSource: "local_cli" },
  ],
  onChange: () => undefined,
  choice: {
    runtime: "claude",
    targetDir:
      "/Users/lin/code/quarterlyrevenuereconciliationworkspaceforfinanceandoperations",
  },
  onChangeChoice: () => undefined,
  onClearChoice: () => undefined,
};

function Page({
  shown,
  runtimeOverride = runtime,
  localCliOverride = localCli,
}: {
  shown: (category: SettingsCategoryDefinition) => void;
  runtimeOverride?: ProactivityRuntimeSnapshot;
  localCliOverride?: LocalCliSettings;
}) {
  const category = useProactivitySettingsCategory({
    value: {
      ...defaultProactivitySettings,
      authorizedDocRoots: [
        "/Users/lin/Documents/Design",
        "/Users/lin/Desktop/Research",
      ],
      sensorEnabled: true,
      fileLocalMatchEnabled: true,
    },
    runtime: runtimeOverride,
    supported: true,
    onPickDocFolder: async () => null,
    onRequestAccessibility: () => undefined,
    onOpenDevices: () => undefined,
    onChange: () => undefined,
    localCli: localCliOverride,
  });
  shown(category);
  return (
    <SettingsDialog
      activeCategoryId={category.id}
      ariaLabel="Settings sections"
      closeLabel="Close settings"
      contentAriaLabel="Settings content"
      onClose={() => undefined}
      registry={createSettingsRegistry({
        groups: [{ id: "category", categories: [category] }],
      })}
      searchAriaLabel="Search settings"
      searchPlaceholder="Search"
    />
  );
}

/**
 * The layout the page chose once it measured itself. It mounts with two columns and takes
 * its layout from its own width in a ResizeObserver, a frame later: this waits for that
 * measurement (an observer made after the page's is told after it, in the same frame) and for
 * what it set to be drawn.
 */
async function settledLayout() {
  const settings = document.querySelector<HTMLElement>('[data-slot="settings-page"]')!;
  await act(
    () =>
      new Promise<void>((resolve) => {
        const observer = new ResizeObserver(() => {
          observer.disconnect();
          resolve();
        });
        observer.observe(settings);
      })
  );
  return settings.getAttribute("data-layout");
}

// Two columns, where a description shares its line with the row's control: at 1100pt, and at
// 735pt, the narrowest window that keeps them, where that line is shortest. Below it the page
// takes one column, whose descriptions are not cut.
it.each([
  ["en", 1100],
  ["en", 735],
  ["zh-CN", 1100],
  ["zh-CN", 735],
] as const)(
  "shows every description of the page whole, in %s at %ipt",
  async (locale, width) => {
    await page.viewport(width, 900);
    let category: SettingsCategoryDefinition | undefined;
    render(
      <CommaI18nProvider locale={locale} documentLanguage={false}>
        <Page shown={(shown) => (category = shown)} />
      </CommaI18nProvider>
    );
    expect(await settledLayout()).toBe("rail");
    await document.fonts.ready;
    const described = category!.sections
      .flatMap((section) => section.items)
      .filter((item) => item.description);
    // The coding tools and the remembered folder are read too.
    expect(described.map((item) => item.id)).toContain("proactivity.local-cli.folder");
    for (const item of described) {
      const row = document.querySelector<HTMLElement>(`[data-setting-id="${item.id}"]`);
      // The element that holds the description and nothing else, with all of its text drawn.
      const copy = [...(row?.querySelectorAll<HTMLElement>("p, output") ?? [])].find(
        (each) => each.textContent === item.description
      );
      expect(copy, item.id).toBeDefined();
      // Drawn, and none of it cut off below or beside what shows.
      expect(copy!.clientHeight, item.id).toBeGreaterThan(0);
      expect(copy!.scrollHeight, item.id).toBeLessThanOrEqual(copy!.clientHeight);
      expect(copy!.scrollWidth, item.id).toBeLessThanOrEqual(copy!.clientWidth);
    }
  }
);

it("renders the Devices titleAction without width collapse and hides optional sections when clear", async () => {
  await page.viewport(1100, 900);
  let category: SettingsCategoryDefinition | undefined;
  render(
    <CommaI18nProvider locale="zh-CN" documentLanguage={false}>
      <Page
        runtimeOverride={{ ...runtime, accessibilityGranted: true, mutedApps: [] }}
        shown={(shown) => (category = shown)}
      />
    </CommaI18nProvider>
  );
  expect(await settledLayout()).toBe("rail");
  await document.fonts.ready;

  // Granted accessibility and empty optional lists take zero rows.
  expect(
    document.querySelector('[data-setting-id="proactivity.permissions.accessibility"]')
  ).toBeNull();
  expect(
    document.querySelector('[data-setting-id^="proactivity.muted-apps"]')
  ).toBeNull();
  expect(
    document.querySelector('[data-setting-id^="proactivity.excluded-windows"]')
  ).toBeNull();

  // titleAction button is full width (no Tailwind v4 max-w-* collapse) and aligned.
  const devicesButton = [
    ...document.querySelectorAll<HTMLButtonElement>("button"),
  ].find((btn) => btn.textContent?.trim() === "前往设备");
  expect(devicesButton).toBeDefined();
  const rect = devicesButton!.getBoundingClientRect();
  expect(rect.width).toBeGreaterThanOrEqual(48);
  expect(rect.height).toBeGreaterThanOrEqual(24);
  expect(category?.sections.map((section) => section.id)).toEqual([
    "proactivity.files",
    "proactivity.local-cli",
    "proactivity.doc-folders",
    "proactivity.excluded-apps",
  ]);
});
