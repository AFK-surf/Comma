import { CommaI18nProvider } from "@comma/i18n/react";
import { flush } from "@comma/test-utils/fake-clock";
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { render, screen, waitFor, within } from "@comma/test-utils/render";
import { testEpoch } from "@comma/test-utils/test-clock";
import userEvent from "@testing-library/user-event";
import { useState } from "react";
import { beforeEach, expect, it, vi } from "vitest";
import { SettingsCategory } from "../../../test/settingsHarness";
import { DeviceLocalCliSection } from "../../devices/useDeviceSettingsCategory";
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

  // Turning suggestions on enables both local matching and cloud ranking by default;
  // the person can still toggle cloud ranking off at any time for local-only mode.
  await t.user.click(toggle("proactivity.files.sensor"));
  expect(toggle("proactivity.files.local")).toBeChecked();
  expect(toggle("proactivity.files.cloud")).toBeChecked();
  await t.user.click(toggle("proactivity.files.cloud"));
  expect(toggle("proactivity.files.cloud")).not.toBeChecked();
  await t.user.click(toggle("proactivity.files.local"));
  const on = { ...defaultProactivitySettings, sensorEnabled: true };
  expect(t.saves).toEqual([
    { ...on, fileLocalMatchEnabled: true, fileCloudRankEnabled: true },
    { ...on, fileLocalMatchEnabled: true, fileCloudRankEnabled: false },
    { ...on, fileLocalMatchEnabled: false, fileCloudRankEnabled: false },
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

it("adds a draft folder once, honors cancellation and removes it", async () => {
  const path = "/Users/lin/Notes";
  const onPickDocFolder = vi
    .fn()
    .mockResolvedValueOnce(null)
    .mockResolvedValue({ path });
  const t = await open({ runtime: runtime(), supported: true, onPickDocFolder });
  const add = screen.getByRole("button", { name: "Add folder" });
  expect(screen.getByText("No folders added")).toBeInTheDocument();
  await t.user.click(add);
  await waitFor(() => expect(add).toBeEnabled());
  expect(t.saves).toHaveLength(0);
  await t.user.click(add);
  await waitFor(() => expect(add).toBeEnabled());
  await t.user.click(add);
  await waitFor(() => expect(add).toBeEnabled());
  expect(t.saves.map((v) => v.authorizedDocRoots)).toEqual([[path]]);
  await t.user.click(screen.getByRole("button", { name: "Remove ~/Notes" }));
  expect(t.saves.at(-1)?.authorizedDocRoots).toEqual([]);
});

it("stops adding draft folders at sixteen but still allows removal", async () => {
  const roots = Array.from({ length: 16 }, (_, i) => "/Users/lin/Notes" + i);
  const t = await open({
    runtime: runtime(),
    supported: true,
    initial: { ...defaultProactivitySettings, authorizedDocRoots: roots },
    onPickDocFolder: async () => null,
  });
  const add = screen.getByRole("button", { name: "Add folder" });
  expect(add).toBeDisabled();
  await t.user.click(screen.getByRole("button", { name: "Remove ~/Notes0" }));
  expect(add).toBeEnabled();
});

it("excludes a window by what its title contains, once", async () => {
  const t = await open();
  expect(
    screen.getByText(
      "In browsers, only multiline text boxes are read—address bars, search fields, password fields, and single-line inputs are always skipped. Private windows and any windows or sites listed here are always excluded."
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
        { bundleId: "com.electron.lark", appName: "Feishu", verified: true },
        { bundleId: "com.bytedance.macos.feishu", appName: "Feishu", verified: true },
        { bundleId: "com.larksuite.larkApp", appName: "Lark", verified: true },
        { bundleId: "com.larksuite.macos.lark", appName: "Lark", verified: true },
      ],
      todayStats: { shownCount: 3, dailyShowLimit: 8, t1Calls: 14, dailyT1Limit: 120 },
    }),
    supported: true,
    onRequestAccessibility,
  });

  expect(row("proactivity.files.sensor")).toHaveTextContent("Needs Accessibility");
  // What leaves this Mac, and where it is kept, is said on the switch that sends it.
  expect(row("proactivity.files.cloud")).toHaveTextContent(
    "sends Comma your typing (no emails, phone numbers or keys) and the files’ names and dates. Kept encrypted in your workspace. Never file contents."
  );
  expect(row("proactivity.files.sensor")).toHaveTextContent(
    "Offers a file you recently downloaded, captured, copied, saved or had open beside the input box in supported apps."
  );
  expect(
    screen.getByText("Up to 8 suggestions a day, 3 so far today.")
  ).toBeInTheDocument();
  // Apply only where it was checked to leave the file unsent, with duplicate app names collapsed.
  expect(row("proactivity.files.attach")).toHaveTextContent(
    "In Slack, Messages, Feishu, and Lark, Apply inserts the file into your unsent message and never sends it."
  );
  // Screen sharing is noticed only for some apps, and the page says so.
  expect(row("proactivity.files.screen-sharing")).toHaveTextContent(
    "Other apps may not be noticed, so pause suggestions before you share."
  );
  expect(row("proactivity.permissions.screen")).toHaveTextContent(
    "No permission needed"
  );
  // Every read of Spotlight is said on its own row, whole: the 30-day record and a file named as
  // you type.
  expect(row("proactivity.permissions.recent-files")).toHaveTextContent(
    "Spotlight" +
      "Asks Spotlight for files you used or changed in the last 30 days, and for a file you name as you type. Names and dates only, never contents." +
      "No permission needed"
  );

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
  expect(
    document.querySelector('[data-setting-id^="proactivity.local-cli."]')
  ).toBeNull();
});

it("keeps every coding tool on this Mac off until it is turned on, one switch per tool (in Devices → This Mac)", async () => {
  const onChange = vi.fn();
  const user = userEvent.setup();
  render(
    <DeviceLocalCliSection
      localCli={{
        deviceName: "Lin’s MacBook Pro",
        preferences: [
          { runtime: "claude", enabled: false, updatedAtMs: testEpoch },
          { runtime: "codex", enabled: false, updatedAtMs: testEpoch },
          { runtime: "cursor", enabled: true, updatedAtMs: testEpoch },
          { runtime: "dsh", enabled: false, updatedAtMs: testEpoch },
          { runtime: "agy", enabled: false, updatedAtMs: testEpoch },
        ],
        onChange,
      }}
    />
  );

  expect(row("proactivity.local-cli.claude")).toHaveTextContent("Claude Code");
  expect(row("proactivity.local-cli.dsh")).toHaveTextContent("DeepSeek");
  expect(row("proactivity.local-cli.agy")).toHaveTextContent("Antigravity");
  expect(toggle("proactivity.local-cli.claude")).not.toBeChecked();
  expect(toggle("proactivity.local-cli.codex")).not.toBeChecked();
  expect(toggle("proactivity.local-cli.cursor")).toBeChecked();
  expect(toggle("proactivity.local-cli.dsh")).not.toBeChecked();
  expect(toggle("proactivity.local-cli.agy")).not.toBeChecked();
  // What turning one on allows, said where the switches are: a run once confirmed on
  // this Mac, never started in the background, per account and Mac.
  expect(
    screen.getByText(/Turn on the tools that may run Tasks on Lin’s MacBook Pro\./)
  ).toHaveTextContent("Comma never starts one in the background or on its own.");

  await user.click(toggle("proactivity.local-cli.codex"));
  await user.click(toggle("proactivity.local-cli.cursor"));
  expect(onChange.mock.calls).toEqual([
    ["codex", true],
    ["cursor", false],
  ]);
});

it("in Chinese, sets the Mac's name apart from the rule's words only where Han meets Latin", async () => {
  const view = render(
    <CommaI18nProvider locale="zh-CN">
      <DeviceLocalCliSection
        localCli={{
          deviceName: "陈琳的 MacBook Pro",
          preferences: [],
          onChange: vi.fn(),
        }}
      />
    </CommaI18nProvider>
  );
  await flush();
  expect(
    screen.getByText(/^开启的工具可以在陈琳的 MacBook Pro 上运行任务。/)
  ).toBeInTheDocument();
  view.rerender(
    <CommaI18nProvider locale="zh-CN">
      <DeviceLocalCliSection
        localCli={{
          deviceName: "Lin’s MacBook Pro",
          preferences: [],
          onChange: vi.fn(),
        }}
      />
    </CommaI18nProvider>
  );
  await flush();
  expect(
    screen.getByText(/^开启的工具可以在 Lin’s MacBook Pro 上运行任务。/)
  ).toBeInTheDocument();
});

it("draws a switch pressed and not answered as pressed and waiting, and one whose save failed as Main has it", async () => {
  render(
    <DeviceLocalCliSection
      localCli={{
        deviceName: "Lin’s MacBook Pro",
        preferences: [
          { runtime: "claude", enabled: false },
          { runtime: "codex", enabled: false },
        ],
        onChange: vi.fn(),
        // The page's notes of what it sent, for the scope Main is in.
        wanted: { claude: true },
        failed: "codex",
      }}
    />
  );
  expect(toggle("proactivity.local-cli.claude")).toBeChecked();
  expect(toggle("proactivity.local-cli.claude")).toBeDisabled();
  expect(toggle("proactivity.local-cli.codex")).not.toBeChecked();
  expect(toggle("proactivity.local-cli.codex")).toBeEnabled();
  expect(row("proactivity.local-cli.codex")).toHaveTextContent(
    "Couldn’t save this change. Try again."
  );
  // The rule stays where it is.
  expect(
    screen.getByText(/Comma never starts one in the background or on its own/)
  ).toBeInTheDocument();
});

it("waits for the coding tools while they load", async () => {
  const onOpenDevices = vi.fn();
  const t = await open({
    runtime: runtime(),
    supported: true,
    onOpenDevices,
    localCli: { preferences: undefined, onChange: vi.fn() },
  });
  for (const tool of ["claude", "codex", "cursor", "dsh", "agy"])
    expect(
      document.querySelector(`[data-setting-id="proactivity.local-cli.${tool}"]`)
    ).toBeNull();
  const choiceTrigger = within(row("proactivity.local-cli.choice")).getByRole(
    "button",
    {
      name: /Default tool/i,
    }
  );
  expect(choiceTrigger).toBeDisabled();
  expect(choiceTrigger).toHaveTextContent("Loading…");
  await t.user.click(
    within(row("proactivity.local-cli.manage")).getByRole("button", {
      name: "Open Devices",
    })
  );
  expect(onOpenDevices).toHaveBeenCalledOnce();
});

it("says whose account each coding tool runs on, and greys one this Mac cannot run", async () => {
  const onChange = vi.fn();
  const user = userEvent.setup();
  render(
    <DeviceLocalCliSection
      localCli={{
        preferences: [
          {
            runtime: "claude",
            enabled: true,
            available: true,
            accountSource: "local_cli",
          },
          {
            runtime: "cursor",
            enabled: false,
            available: true,
            accountSource: "workspace",
          },
          // Not set up here: off, it cannot be turned on; on, it can still be turned off.
          { runtime: "dsh", enabled: false, available: false },
          { runtime: "codex", enabled: true, available: false },
        ],
        onChange,
      }}
    />
  );

  expect(row("proactivity.local-cli.claude")).toHaveTextContent(
    "Uses your Claude Code sign-in and quota on this Mac."
  );
  expect(row("proactivity.local-cli.cursor")).toHaveTextContent(
    "Uses the Workspace’s account and quota."
  );
  expect(row("proactivity.local-cli.dsh")).toHaveTextContent("Not set up on this Mac.");
  expect(toggle("proactivity.local-cli.dsh")).toBeDisabled();
  expect(row("proactivity.local-cli.codex")).toHaveTextContent(
    "Not set up on this Mac."
  );
  await user.click(toggle("proactivity.local-cli.codex"));
  expect(onChange.mock.calls).toEqual([["codex", false]]);
});

it("shows the remembered default tool dropdown and folder row, and changes or forgets them", async () => {
  const onChooseTool = vi.fn();
  const onChangeChoice = vi.fn();
  const onClearChoice = vi.fn();
  const preferences = [
    { runtime: "claude" as const, enabled: true },
    { runtime: "agy" as const, enabled: true },
  ];
  const t = await open({
    runtime: runtime(),
    supported: true,
    localCli: {
      preferences,
      onChange: vi.fn(),
      choice: { runtime: "claude", targetDir: "/Users/lin/code/acme-web" },
      onChooseTool,
      onChangeChoice,
      onClearChoice,
    },
  });
  const choice = within(row("proactivity.local-cli.choice"));
  const trigger = choice.getByRole("button", { name: /Default tool/i });
  expect(trigger).toHaveTextContent("Claude Code");
  const folder = within(row("proactivity.local-cli.folder"));
  expect(folder.getByText("~/code/acme-web")).toBeInTheDocument();
  await t.user.click(folder.getByRole("button", { name: "Change folder" }));
  expect(onChangeChoice).toHaveBeenCalledOnce();

  await t.user.click(trigger);
  await t.user.click(screen.getByRole("option", { name: "Antigravity" }));
  expect(onChooseTool).toHaveBeenCalledExactlyOnceWith("agy");

  await t.user.click(trigger);
  await t.user.click(screen.getByRole("option", { name: "Ask on the next run" }));
  expect(onClearChoice).toHaveBeenCalledOnce();
});

it("before the first run, shows Ask on the next run and hides Folder", async () => {
  const onClearChoice = vi.fn();
  const t = await open({
    runtime: runtime(),
    supported: true,
    localCli: {
      preferences: [],
      onChange: vi.fn(),
      choice: null,
      onClearChoice,
    },
  });
  const choice = within(row("proactivity.local-cli.choice"));
  expect(
    choice.getByText(
      "The tool and folder you confirm on the next run become the default."
    )
  ).toBeInTheDocument();
  const trigger = choice.getByRole("button", { name: /Default tool/i });
  expect(trigger).toHaveTextContent("Ask on the next run");
  expect(trigger).toBeEnabled();
  await t.user.click(trigger);
  await t.user.click(screen.getByRole("option", { name: "Ask on the next run" }));
  expect(onClearChoice).toHaveBeenCalledOnce();
  expect(
    document.querySelector('[data-setting-id="proactivity.local-cli.folder"]')
  ).toBeNull();
  // No draft in memory: that section takes no room.
  expect(
    document.querySelector('[data-setting-id^="proactivity.ready-drafts"]')
  ).toBeNull();
});

it("lists drafts still in memory, each opening its preview", async () => {
  const onOpenDraft = vi.fn();
  const t = await open({
    runtime: runtime(),
    supported: true,
    readyDrafts: [
      {
        draftId: "draft_1",
        draftRev: 2,
        title: "Q4 Review PRD",
        expiresAtMs: testEpoch + day,
      },
    ],
    onOpenDraft,
  });
  const draft = within(row("proactivity.ready-drafts.draft_1"));
  expect(draft.getByText("Q4 Review PRD")).toBeInTheDocument();
  await t.user.click(draft.getByRole("button", { name: "View Q4 Review PRD" }));
  expect(onOpenDraft).toHaveBeenCalledExactlyOnceWith("draft_1");
});
