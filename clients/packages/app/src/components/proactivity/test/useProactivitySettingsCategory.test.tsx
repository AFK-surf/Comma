import { flush } from "@comma/test-utils/fake-clock";
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { render, screen, waitFor, within } from "@comma/test-utils/render";
import { testEpoch } from "@comma/test-utils/test-clock";
import userEvent from "@testing-library/user-event";
import { useState } from "react";
import { beforeEach, expect, it, vi } from "vitest";
import { SettingsCategory } from "../../../test/settingsHarness";
import {
  defaultProactivitySettings,
  type ProactivityRuntimeSnapshot,
  type ProactivitySettingsValue,
} from "../proactivitySettingsTypes";
import {
  useProactivitySettingsCategory,
  type ProactivitySettingsCategoryParams,
} from "../useProactivitySettingsCategory";

// Settings › Proactive suggestions renders what Main saved and reports, and
// every change hands Main the whole next value. Main's saving, the sensor and
// the desktop card are tested where they run.

const day = 24 * 60 * 60 * 1000;

const runtime = (
  patch: Partial<ProactivityRuntimeSnapshot> = {}
): ProactivityRuntimeSnapshot => ({
  sensorStatus: "off",
  accessibilityGranted: true,
  filesAndFoldersScope: "electron_main",
  screenRecordingRequested: false,
  mutedApps: [],
  allowlistedPasteApps: [],
  todayStats: { shownCount: 0, dailyShowLimit: 8, t1Calls: 0, dailyT1Limit: 120 },
  authEpoch: 1,
  ...patch,
});

type PageProps = Omit<ProactivitySettingsCategoryParams, "value" | "onChange"> & {
  initial?: ProactivitySettingsValue;
  saves: ProactivitySettingsValue[];
};

/** The category over settings that a save replaces, as Main's would. */
function Page({ initial = defaultProactivitySettings, saves, ...params }: PageProps) {
  const [value, setValue] = useState(initial);
  const category = useProactivitySettingsCategory({
    ...params,
    value,
    onChange: (next) => {
      saves.push(next);
      setValue(next);
    },
  });
  return <SettingsCategory category={category} />;
}

async function open(
  props: Omit<PageProps, "saves"> = { runtime: runtime(), supported: true }
) {
  const saves: ProactivitySettingsValue[] = [];
  const user = userEvent.setup();
  render(<Page saves={saves} {...props} />);
  await flush();
  return { saves, user };
}

const row = (id: string) =>
  document.querySelector<HTMLElement>(`[data-setting-id="${id}"]`)!;
const toggle = (id: string) => within(row(id)).getByRole("switch");
const preview = () =>
  document.querySelector<HTMLElement>('[data-slot="proactive-file-card-preview"]')!;

beforeEach(() => {
  installNativeBridgeMock({ platform: "electron" });
});

it("starts silent and saves each switch as the whole next value", async () => {
  const t = await open();

  expect(toggle("proactivity.files.sensor")).not.toBeChecked();
  // Matching and ranking wait for the suggestions they refine.
  expect(toggle("proactivity.files.local")).toBeDisabled();
  expect(toggle("proactivity.files.cloud")).toBeDisabled();

  // Turning suggestions on starts matching on this Mac, which sends nothing;
  // ranking with Comma stays off until it is chosen.
  await t.user.click(toggle("proactivity.files.sensor"));
  expect(toggle("proactivity.files.local")).toBeChecked();
  expect(toggle("proactivity.files.cloud")).not.toBeChecked();
  await t.user.click(toggle("proactivity.files.cloud"));
  await t.user.click(toggle("proactivity.files.local"));
  const on = { ...defaultProactivitySettings, sensorEnabled: true };
  expect(t.saves).toEqual([
    { ...on, fileLocalMatchEnabled: true },
    { ...on, fileLocalMatchEnabled: true, fileCloudRankEnabled: true },
    { ...on, fileCloudRankEnabled: true },
  ]);
});

it("pauses and resumes suggestions in one press, without changing a setting", async () => {
  const onSetPaused = vi.fn();
  const props = (pausedByUser: boolean) => ({
    initial: {
      ...defaultProactivitySettings,
      sensorEnabled: true,
      fileLocalMatchEnabled: true,
    },
    runtime: runtime({ sensorStatus: "running", pausedByUser }),
    supported: true,
    onSetPaused,
  });
  const t = await open(props(false));

  await t.user.click(
    within(row("proactivity.files.pause")).getByRole("button", { name: "Pause" })
  );
  expect(onSetPaused).toHaveBeenCalledExactlyOnceWith(true);
  expect(t.saves).toEqual([]);
});

it("shows a pause Main reports, offers Resume, and hides the pause while suggestions are off", async () => {
  const onSetPaused = vi.fn();
  const t = await open({
    initial: {
      ...defaultProactivitySettings,
      sensorEnabled: true,
      fileLocalMatchEnabled: true,
    },
    runtime: runtime({ sensorStatus: "running", pausedByUser: true }),
    supported: true,
    onSetPaused,
  });

  expect(row("proactivity.files.sensor")).toHaveTextContent("Paused");
  expect(row("proactivity.files.pause")).toHaveTextContent("Suggestions paused");
  await t.user.click(
    within(row("proactivity.files.pause")).getByRole("button", { name: "Resume" })
  );
  expect(onSetPaused).toHaveBeenCalledExactlyOnceWith(false);

  await t.user.click(toggle("proactivity.files.sensor"));
  expect(
    document.querySelector('[data-setting-id="proactivity.files.pause"]')
  ).toBeNull();
});

it("excludes an app the picker returns, keeps the list on a cancel, and removes it", async () => {
  const onPickApp = vi
    .fn<NonNullable<ProactivitySettingsCategoryParams["onPickApp"]>>()
    .mockResolvedValueOnce(null)
    .mockResolvedValueOnce({ bundleId: "com.tinyspeck.slackmacgap", appName: "Slack" });
  const t = await open({ runtime: runtime(), supported: true, onPickApp });
  expect(row("proactivity.excluded-apps.none")).toHaveTextContent("No excluded apps");
  expect(
    screen.getByText("Password managers and System Settings are always excluded.")
  ).toBeInTheDocument();

  // The picker answers after the click: wait for the button it held to come back.
  const addApp = screen.getByRole("button", { name: "Add app" });
  await t.user.click(addApp);
  await waitFor(() => expect(addApp).toBeEnabled());
  expect(t.saves).toEqual([]);

  await t.user.click(addApp);
  expect(
    await screen.findByRole("button", { name: "Remove Slack" })
  ).toBeInTheDocument();
  expect(t.saves).toEqual([
    {
      ...defaultProactivitySettings,
      blockedAppBundleIds: ["com.tinyspeck.slackmacgap"],
    },
  ]);

  await t.user.click(screen.getByRole("button", { name: "Remove Slack" }));
  expect(t.saves.at(-1)?.blockedAppBundleIds).toEqual([]);
  expect(row("proactivity.excluded-apps.none")).toBeInTheDocument();
});

it("excludes a window by what its title contains, once", async () => {
  const t = await open();
  expect(
    screen.getByText(
      "Browsers are always excluded. A window is also excluded when its title contains text you add, such as a group or project name."
    )
  ).toBeInTheDocument();

  await t.user.click(screen.getByRole("button", { name: "Add window" }));
  const dialog = within(
    await screen.findByRole("dialog", { name: "Exclude a window" })
  );
  const field = dialog.getByRole("textbox", { name: "Window title contains" });
  await t.user.type(field, "   ");
  expect(dialog.getByRole("button", { name: "Add" })).toBeDisabled();
  await t.user.type(field, "Project Falcon  {Enter}");
  await waitFor(() =>
    expect(screen.queryByRole("dialog", { name: "Exclude a window" })).toBeNull()
  );
  expect(t.saves).toEqual([
    { ...defaultProactivitySettings, blockedWindowPatterns: ["Project Falcon"] },
  ]);

  // The sensor matches without regard to case: the same text again changes nothing.
  await t.user.click(screen.getByRole("button", { name: "Add window" }));
  const again = within(await screen.findByRole("dialog", { name: "Exclude a window" }));
  await t.user.type(
    again.getByRole("textbox", { name: "Window title contains" }),
    "project falcon"
  );
  await t.user.click(again.getByRole("button", { name: "Add" }));
  expect(t.saves).toHaveLength(1);

  await t.user.click(screen.getByRole("button", { name: "Remove Project Falcon" }));
  expect(t.saves.at(-1)?.blockedWindowPatterns).toEqual([]);
});

it("lists muted apps by when they return and ends a mute", async () => {
  const onUnmuteApp = vi.fn();
  const t = await open({
    runtime: runtime({
      mutedApps: [
        {
          bundleId: "com.apple.MobileSMS",
          appName: "Messages",
          mutedUntilMs: testEpoch + 7 * day,
        },
        {
          bundleId: "ru.keepcoder.Telegram",
          appName: "Telegram",
          mutedUntilMs: testEpoch + 2 * day,
        },
      ],
    }),
    supported: true,
    onUnmuteApp,
  });

  expect(row("proactivity.muted-apps.ru.keepcoder.Telegram")).toHaveTextContent(
    "Muted until Jan 17"
  );
  expect(
    row("proactivity.muted-apps.ru.keepcoder.Telegram").compareDocumentPosition(
      row("proactivity.muted-apps.com.apple.MobileSMS")
    ) & Node.DOCUMENT_POSITION_FOLLOWING
  ).toBeTruthy();

  await t.user.click(screen.getByRole("button", { name: "Unmute Telegram" }));
  expect(onUnmuteApp).toHaveBeenCalledExactlyOnceWith("ru.keepcoder.Telegram");
});

it("reports the sensor, its permissions and today's use", async () => {
  const onRequestAccessibility = vi.fn();
  const t = await open({
    initial: {
      ...defaultProactivitySettings,
      sensorEnabled: true,
      fileCloudRankEnabled: true,
    },
    runtime: runtime({
      sensorStatus: "permission_required",
      accessibilityGranted: false,
      allowlistedPasteApps: [
        { bundleId: "com.tinyspeck.slackmacgap", appName: "Slack", verified: true },
        { bundleId: "com.tencent.xinWeChat", appName: "WeChat", verified: false },
        { bundleId: "com.apple.MobileSMS", appName: "Messages", verified: true },
      ],
      todayStats: { shownCount: 3, dailyShowLimit: 8, t1Calls: 14, dailyT1Limit: 120 },
    }),
    supported: true,
    onRequestAccessibility,
  });

  expect(row("proactivity.files.sensor")).toHaveTextContent("Needs Accessibility");
  // What leaves this Mac, and where it is kept, is said on the switch that sends it.
  expect(row("proactivity.files.cloud")).toHaveTextContent(
    "minus emails, phone numbers and keys, and the file names. Kept encrypted in your workspace. Never file contents."
  );
  expect(row("proactivity.files.sensor")).toHaveTextContent(
    "Other proactive reminders are set in Briefing."
  );
  expect(
    screen.getByText("Up to 8 suggestions a day, 3 so far today.")
  ).toBeInTheDocument();
  // Attach only where it was checked to leave the file unsent.
  expect(row("proactivity.files.attach")).toHaveTextContent(
    "In Slack and Messages, Attach adds the file to your unsent message and never sends it."
  );
  // Screen sharing is noticed only for some apps, and the page says so.
  expect(row("proactivity.files.screen-sharing")).toHaveTextContent(
    "Other apps may not be noticed, so pause suggestions before you share."
  );
  expect(row("proactivity.permissions.screen")).toHaveTextContent("Not needed");

  await t.user.click(
    within(row("proactivity.permissions.accessibility")).getByRole("button", {
      name: "Allow",
    })
  );
  expect(onRequestAccessibility).toHaveBeenCalledOnce();
});

it("previews a document or a screenshot and shows it on the desktop over the preview's box", async () => {
  const onPreviewOnDesktop = vi.fn();
  const t = await open({ runtime: runtime(), supported: true, onPreviewOnDesktop });

  expect(preview()).toHaveAttribute("data-kind", "file");
  // The page shows the very words Main sends for the sample.
  expect(preview()).toHaveTextContent("Downloaded just now");
  await t.user.click(within(preview()).getByRole("button", { name: "Image" }));
  expect(preview()).toHaveAttribute("data-kind", "image");
  await t.user.click(within(preview()).getByRole("button", { name: "Try on desktop" }));
  expect(onPreviewOnDesktop).toHaveBeenCalledExactlyOnceWith("image", {
    x: expect.any(Number),
    y: expect.any(Number),
    width: expect.any(Number),
    height: expect.any(Number),
  });
});

it("on the web, explains that it needs Comma for Mac and changes nothing", async () => {
  await open({ runtime: undefined, supported: false });

  expect(row("proactivity.files.sensor")).toHaveTextContent(
    "Available in Comma for Mac."
  );
  for (const id of [
    "proactivity.files.sensor",
    "proactivity.files.local",
    "proactivity.files.cloud",
  ]) {
    expect(toggle(id)).toBeDisabled();
  }
  expect(screen.getByRole("button", { name: "Add window" })).toBeDisabled();
  expect(screen.queryByRole("button", { name: "Add app" })).toBeNull();
  expect(
    within(preview()).queryByRole("button", { name: "Try on desktop" })
  ).toBeNull();
});
