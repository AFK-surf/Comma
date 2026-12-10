import {
  defaultProactivitySettings,
  type ProactivitySettings,
  type ProactivityState,
} from "@comma/native-bridge";
import { describe, expect, it } from "vitest";

import type { PersistedGovernance } from "../arbiter-and-governance";
import type { FileCardHostEvent, FileCardShow } from "../file-card-host-bridge";
import type { FileDecideRequest, FileDecideResponse } from "../lane-f-engine";
import { proactivityLabels } from "../proactivity-labels";
import {
  cardFitsText,
  ProactivityService,
  SENSOR_STABLE_MS,
  SHOWN_RECEIPT_TIMEOUT_MS,
  type SensorHandle,
} from "../proactivity-service";
import { UNREADABLE_FOCUS, type SensorEvents } from "../sensor-bridge";
import type { MainToSensor, SensorFocus } from "../sensor-protocol";
import { focus, HOME, testClock } from "./fakes";

const TOKEN_HELLO = {
  type: "hello" as const,
  token: "t".repeat(43),
  protocol: 2 as const,
  pid: 77,
  accessibilityGranted: true,
};
const CALM = {
  type: "environment" as const,
  locked: false,
  sessionActive: true,
  screenSharing: false,
  accessibilityGranted: true,
  computerUseActive: false,
};
const ignoreAnswer = (_value: FileDecideResponse | null) => undefined;
const noRelease = () => undefined;
const ignoreLink = (_path: string | null) => undefined;
const ignoreLoad = (_state: unknown) => undefined;
const SHOT = `${HOME}/Desktop/Screenshot 2026-01-15 at 12.00.00.png`;

function setup({
  autoShown = true,
  fileDecide,
  stored,
  realpath,
  load,
  holdStop,
}: {
  /** Makes each sensor stop wait for this promise. */
  holdStop?: () => Promise<void>;
  /** Overrides the governance file's read (to hold it open). */
  load?: () => Promise<unknown>;
  realpath?: (path: string) => Promise<string | null>;
  /** The fake host confirms every card on screen at once. */
  autoShown?: boolean;
  fileDecide?: (request: FileDecideRequest) => Promise<FileDecideResponse | null>;
  stored?: PersistedGovernance;
} = {}) {
  const clock = testClock();
  const sent: MainToSensor[] = [];
  const host: string[] = [];
  const shown: Omit<FileCardShow, "type">[] = [];
  const states: ProactivityState[] = [];
  const saved: PersistedGovernance[] = [];
  const decideCalls: FileDecideRequest[] = [];
  let events: SensorEvents | undefined;
  let hostEvent: ((event: FileCardHostEvent) => void) | undefined;
  let started = 0;
  let stopped = 0;
  const makeSensor = (): SensorHandle => ({
    start: async () => {
      started++;
    },
    stop: async () => {
      stopped++;
      await holdStop?.();
    },
    session: {
      send: (message) => {
        sent.push(message);
      },
      request: async (build) => {
        const message = build("r1");
        sent.push(message);
        if (message.type === "copy_file")
          return {
            type: "copy_result",
            requestId: "r1",
            ok: true,
            changeCount: 9,
          } as never;
        return null;
      },
    },
  });
  const service = new ProactivityService({
    clock,
    homeDirectory: HOME,
    createSensor: (sensorEvents) => {
      events = sensorEvents;
      return makeSensor();
    },
    createCardHost: (onEvent) => {
      hostEvent = onEvent;
      return {
        show: (card) => {
          shown.push(card);
          host.push(`show:${card.cardId}`);
          if (autoShown) onEvent({ type: "shown", cardId: card.cardId });
        },
        updateMode: (cardId) => host.push(`update:${cardId}`),
        reposition: (cardId, rect) => host.push(`reposition:${cardId}:${rect.height}`),
        hide: (cardId, options) =>
          host.push(`hide:${cardId}${options?.immediate ? ":immediate" : ""}`),
        quit: () => host.push("quit"),
      };
    },
    statProbe: async () => ({ inodeKey: "1:2", mtimeMs: 5 }),
    spotlight: async () => [],
    thumbnail: async () => "iVBORw0KGgo=",
    sampleThumbnail: () => "c2FtcGxl",
    ...(realpath ? { realpath } : {}),
    ...(fileDecide
      ? {
          fileDecide: async (request: FileDecideRequest) => {
            decideCalls.push(request);
            return fileDecide(request);
          },
        }
      : {}),
    governanceStore: {
      load: load ?? (async () => stored),
      save: (state) => saved.push(state),
    },
    openAccessibilityPermission: async () => true,
    collapseNotch: () => host.push("collapse-notch"),
    publish: (state) => states.push(state),
  });
  service.setAuthorization({ sessionId: "s1", workspaceId: "w1" });
  const on: ProactivitySettings = {
    ...defaultProactivitySettings,
    sensorEnabled: true,
  };
  return {
    clock,
    service,
    sent,
    host,
    shown,
    states,
    saved,
    decideCalls,
    started: () => started,
    stopped: () => stopped,
    events: () => events!,
    hostSays: (event: FileCardHostEvent) => hostEvent!(event),
    act: (cardId: string, action: "attach" | "copy" | "drag_started" | "dismiss") =>
      hostEvent!({ type: "action", cardId, action }),
    async enable(settings: ProactivitySettings = on) {
      await service.applySettings(settings);
      events!.hello(TOKEN_HELLO);
      events!.environment(CALM);
      events!.clipboard({ type: "clipboard", changeCount: 4, filePaths: [] });
    },
    on,
  };
}
type T = ReturnType<typeof setup>;

/** Sends `value` and lets it settle (250 ms). */
async function type(t: T, value: SensorFocus, settleMs = 250) {
  t.events().focus(value);
  await t.clock.advanceTo(t.clock.now() + settleMs);
  await t.clock.advanceTo(t.clock.now());
}

async function copied(t: T, path: string, changeCount = 5) {
  t.events().clipboard({ type: "clipboard", changeCount, filePaths: [path] });
  await t.clock.advanceTo(t.clock.now());
}

async function withScreenshot(t: T, settings?: ProactivitySettings) {
  await t.enable(settings);
  await copied(t, SHOT);
}

describe("ProactivityService", () => {
  it("starts nothing while off, and starts the sensor configured default-deny when turned on", async () => {
    const t = setup();
    await t.service.applySettings(defaultProactivitySettings);
    expect(t.started()).toBe(0);
    await t.enable();
    expect(t.started()).toBe(1);
    const configure = t.sent.find((message) => message.type === "configure");
    expect(configure).toMatchObject({ type: "configure", blockedBundleIds: [] });
    expect(
      configure && "allowedBundleIds" in configure && configure.allowedBundleIds
    ).toContain("com.tinyspeck.slackmacgap");
    expect(t.states.at(-1)).toMatchObject({
      sensorStatus: "running",
      accessibilityGranted: true,
      filesAndFoldersScope: "electron_main",
      screenRecordingRequested: false,
      pausedByUser: false,
    });
  });

  it("shows the just-copied screenshot beside the box once the text settles", async () => {
    const t = setup();
    await withScreenshot(t);
    t.events().focus(focus("我把截图发你"));
    await t.clock.advanceTo(t.clock.now() + 249);
    expect(t.shown).toEqual([]);
    await type(t, focus("我把截图发你"));
    expect(t.shown).toHaveLength(1);
    expect(t.shown[0]).toMatchObject({
      fileName: "Screenshot 2026-01-15 at 12.00.00.png",
      fileKind: "image",
      thumbnailPngBase64: "iVBORw0KGgo=",
      actionMode: "copy_or_drag",
      anchorRect: { x: 300, y: 700, width: 800, height: 40 },
      targetWindowNumber: 42,
    });
    expect(t.states.at(-1)?.todayStats.shownCount).toBe(1);
  });

  it("takes the card away at once, with no animation, when its moment goes", async () => {
    for (const leave of [
      (t: T) => t.events().focus(focus("我把截图发你", { windowId: 43 })),
      (t: T) => t.events().focus(focus("")),
      // Another input of the same window and title.
      (t: T) => t.events().focus(focus("我把截图发你", { elementHash: 9009 })),
      (t: T) => t.events().focus(focus("我把截图发你", { focusChangeEpoch: 2 })),
      (t: T) => t.events().environment({ ...CALM, locked: true }),
      (t: T) => t.events().environment({ ...CALM, computerUseActive: true }),
      (t: T) => t.service.setExplicitSurface("airdrop", true),
      (t: T) => void t.service.applySettings({ ...t.on, fileLocalMatchEnabled: false }),
      (t: T) =>
        void t.service.applySettings({
          ...t.on,
          blockedAppBundleIds: ["com.tinyspeck.slackmacgap"],
        }),
      (t: T) => t.service.setAuthorization({ sessionId: "s2", workspaceId: "w1" }),
      // The same box shrinks below a composer's size.
      (t: T) =>
        t
          .events()
          .focus(
            focus("我把截图发你", { frame: { x: 300, y: 700, width: 800, height: 10 } })
          ),
      (t: T) => t.events().environment({ ...CALM, accessibilityGranted: false }),
      // The text now names a file the card is not.
      (t: T) => t.events().focus(focus("我把截图发你 notes.pdf")),
    ]) {
      const t = setup();
      await withScreenshot(t);
      await type(t, focus("我把截图发你"));
      const cardId = t.shown[0]!.cardId;
      leave(t);
      // No time passes: the hide goes out on the same event.
      expect(t.host.at(-1)).toBe(`hide:${cardId}:immediate`);
    }
  });

  it("takes the card away at once when the words take the wish back", async () => {
    const t = setup();
    await withScreenshot(t);
    await type(t, focus("我把截图发你"));
    t.events().focus(focus("我把截图发你，算了"));
    expect(t.host.at(-1)).toBe(`hide:${t.shown[0]!.cardId}:immediate`);
  });

  it("never reads on for a password field, a composing IME or a signed-out account", async () => {
    const t = setup();
    await withScreenshot(t);
    await type(t, focus("", { veto: "secure_field" }));
    await type(t, focus("jie tu", { markedTextLength: 6 }));
    t.service.setAuthorization({ sessionId: undefined, workspaceId: undefined });
    await copied(t, `${HOME}/Desktop/Screenshot 2.png`, 6);
    await type(t, focus("我把截图发你"));
    expect(t.shown).toEqual([]);
  });

  it("keeps no document of a vetoed focus and nothing from an excluded site", async () => {
    const t = setup();
    await t.enable({ ...t.on, blockedWindowPatterns: ["payroll.example"] });
    const vetoed = focus("", { veto: "not_allowlisted" });
    t.events().focus({
      ...vetoed,
      window: { ...vetoed.window!, documentPath: `${HOME}/Documents/secret plan.pdf` },
    });
    await t.clock.advanceTo(t.clock.now());
    await type(t, focus("send secret plan.pdf"));
    expect(t.shown).toEqual([]);
    // The site exclusion holds even when the title does not name the site.
    await copied(t, SHOT);
    await type(
      t,
      focus("send the screenshot", {
        bundleId: "com.google.Chrome",
        title: "Inbox - Gmail",
        pageOrigin: "https://payroll.example",
        frame: { x: 300, y: 600, width: 800, height: 80 },
      })
    );
    expect(t.shown).toEqual([]);
  });

  it("follows a link before it admits a file, so a link into a hidden folder stays out", async () => {
    const t = setup({
      realpath: async (path) =>
        path.endsWith("Screenshot 1.png") ? `${HOME}/.ssh/key.png` : path,
    });
    await t.enable();
    await copied(t, `${HOME}/Desktop/Screenshot 1.png`);
    await type(t, focus("我把截图发你"));
    expect(t.shown).toEqual([]);
  });

  it("keeps a long text the box already held on this Mac", async () => {
    const answer = { need_bp: 9_000, pick: "c0", top1_bp: 9_000, margin_bp: 5_000 };
    const t = setup({ fileDecide: async () => answer });
    await t.enable({
      ...t.on,
      fileLocalMatchEnabled: false,
      fileCloudRankEnabled: true,
    });
    await copied(t, `${HOME}/Documents/budget.xlsx`);
    t.events().focus(
      focus(`${"x".repeat(240)} send the budget file`, { windowId: 70 })
    );
    await t.clock.advanceTo(t.clock.now() + 250);
    await t.clock.advanceTo(t.clock.now());
    expect(t.decideCalls).toEqual([]);
    // The same request typed in a fresh box does go to the ranker.
    await type(t, focus("send the budget file", { windowId: 71 }));
    expect(t.decideCalls).toHaveLength(1);
  });

  it("sends and shows nothing when the cloud switch goes off while a decision runs", async () => {
    let answer: (value: FileDecideResponse | null) => void = ignoreAnswer;
    const t = setup({
      fileDecide: () =>
        new Promise((resolve) => {
          answer = resolve;
        }),
    });
    await t.enable({
      ...t.on,
      fileLocalMatchEnabled: false,
      fileCloudRankEnabled: true,
    });
    await copied(t, `${HOME}/Documents/budget.xlsx`);
    await copied(t, `${HOME}/Documents/budget-2024.xlsx`, 6);
    await type(t, focus("send the budget file"));
    expect(t.decideCalls).toHaveLength(1);
    await t.service.applySettings({ ...t.on, fileLocalMatchEnabled: false });
    answer({ need_bp: 9_000, pick: "c0", top1_bp: 9_000, margin_bp: 5_000 });
    await t.clock.advanceTo(t.clock.now());
    expect(t.shown).toEqual([]);
  });

  it("counts a card only once the host has it on screen, and lets an unconfirmed one go", async () => {
    const t = setup({ autoShown: false });
    await withScreenshot(t);
    await type(t, focus("我把截图发你"));
    const cardId = t.shown[0]!.cardId;
    expect(t.states.at(-1)?.todayStats.shownCount).toBe(0);
    await t.clock.advanceTo(t.clock.now() + SHOWN_RECEIPT_TIMEOUT_MS);
    expect(t.host.at(-1)).toBe(`hide:${cardId}:immediate`);
    expect(t.states.at(-1)?.todayStats.shownCount).toBe(0);

    const u = setup({ autoShown: false });
    await withScreenshot(u);
    await type(u, focus("我把截图发你"));
    u.hostSays({
      type: "skipped",
      cardId: u.shown[0]!.cardId,
      reason: "anchor_offscreen",
    });
    // The card the host skipped holds nothing up: the next moment may show again.
    await type(u, focus("我把截图发你", { windowId: 80 }));
    expect(u.shown).toHaveLength(2);
    u.hostSays({ type: "shown", cardId: u.shown[1]!.cardId });
    expect(u.states.at(-1)?.todayStats.shownCount).toBe(1);
  });

  it("copies through the sensor and counts it as accepted; a dismissal cools the app down", async () => {
    const t = setup();
    await withScreenshot(t);
    await type(t, focus("我把截图发你"));
    const first = t.shown[0]!;
    t.act(first.cardId, "copy");
    await t.clock.advanceTo(t.clock.now());
    expect(t.sent).toContainEqual({
      type: "copy_file",
      requestId: "r1",
      path: first.filePath,
    });
    expect(t.host.at(-1)).toBe(`hide:${first.cardId}`);

    const u = setup();
    await withScreenshot(u);
    await type(u, focus("我把截图发你"));
    u.act(u.shown[0]!.cardId, "dismiss");
    await copied(u, `${HOME}/Desktop/Screenshot 2.png`, 6);
    await type(u, focus("再发一张截图给你", { windowId: 50 }));
    expect(u.shown).toHaveLength(1);
  });

  it("pausing stops the sensor and every card until resumed", async () => {
    const t = setup();
    await withScreenshot(t);
    await type(t, focus("我把截图发你"));
    const cardId = t.shown[0]!.cardId;
    expect(await t.service.setPaused({ paused: true })).toEqual({
      ok: true,
      pausedByUser: true,
    });
    expect(t.host).toContain(`hide:${cardId}:immediate`);
    expect(t.stopped()).toBe(1);
    expect(t.states.at(-1)).toMatchObject({ pausedByUser: true, sensorStatus: "off" });
    // Settings saved while paused do not start it again.
    await t.service.applySettings({ ...t.on, fileCloudRankEnabled: true });
    expect(t.started()).toBe(1);
    await t.service.setPaused({ paused: false });
    expect(t.started()).toBe(2);
  });

  it("restarts a sensor that dies at once only a few times", async () => {
    const t = setup();
    await t.enable();
    for (let i = 0; i < 5; i++) {
      t.events().hello(TOKEN_HELLO);
      t.events().closed();
      await t.clock.advanceTo(t.clock.now() + 5_000);
      await t.clock.advanceTo(t.clock.now());
    }
    // 1 start, then at most 3 restarts: a hello alone does not clear the count.
    expect(t.started()).toBe(4);
    expect(t.states.at(-1)?.sensorStatus).toBe("error");

    const u = setup();
    await u.enable();
    u.events().closed();
    await u.clock.advanceTo(u.clock.now() + 5_000);
    u.events().hello(TOKEN_HELLO);
    await u.clock.advanceTo(u.clock.now() + SENSOR_STABLE_MS);
    for (let i = 0; i < 3; i++) {
      u.events().closed();
      await u.clock.advanceTo(u.clock.now() + 5_000);
      u.events().hello(TOKEN_HELLO);
      await u.clock.advanceTo(u.clock.now() + SENSOR_STABLE_MS);
    }
    // Each restart that stayed up 30 s cleared the count.
    expect(u.started()).toBe(5);
  });

  it("forgets dismissals with the account and keeps device budgets across restarts", async () => {
    const t = setup();
    await withScreenshot(t);
    await type(t, focus("我把截图发你"));
    t.act(t.shown[0]!.cardId, "dismiss");
    t.service.setAuthorization({ sessionId: "s2", workspaceId: "w1" });
    expect(t.saved.at(-1)).toMatchObject({ version: 1, shownToday: 1 });
    expect(JSON.stringify(t.saved)).not.toContain("Screenshot");

    const day = t.saved.at(-1)!.day;
    const u = setup({
      stored: {
        version: 1,
        day,
        shownToday: 8,
        t1Today: 3,
        mutes: [{ bundleId: "com.apple.mail", mutedUntilMs: t.clock.now() + 60_000 }],
      },
    });
    await u.clock.advanceTo(u.clock.now());
    expect(await u.service.state()).toMatchObject({
      todayStats: { shownCount: 8, t1Calls: 3 },
      mutedApps: [{ bundleId: "com.apple.mail" }],
    });
    await withScreenshot(u);
    await type(u, focus("我把截图发你"));
    expect(u.shown).toEqual([]);
  });

  it("puts Settings' preview in place of a suggestion and hides it 8 s after it shows", async () => {
    const t = setup();
    await withScreenshot(t);
    await type(t, focus("我把截图发你"));
    const suggestion = t.shown[0]!.cardId;
    expect(
      await t.service.previewFileCard({ variant: "image", allowAutoPaste: true })
    ).toEqual({
      shown: true,
    });
    expect(t.host).toContain(`hide:${suggestion}:immediate`);
    const preview = t.shown[1]!;
    expect(preview).toMatchObject({
      fileKind: "image",
      actionMode: "attach",
      filePath: "",
      preview: true,
    });
    expect(preview).toMatchObject({
      autoDismissMs: 8_000,
      thumbnailPngBase64: "c2FtcGxl",
      reason: "Screenshot just taken",
      anchorRect: { x: 480, y: 360, width: 480, height: 36 },
    });
    // The page's preview box, when given, is where the desktop card goes.
    const box = { x: 1900, y: 400, width: 420, height: 40 };
    await t.service.previewFileCard({
      variant: "file",
      allowAutoPaste: false,
      anchorRect: box,
    });
    expect(t.shown[2]).toMatchObject({
      anchorRect: box,
      fileName: "Q4 Review.pdf",
      reason: "Downloaded just now",
    });
    expect(proactivityLabels("en").reason("T0-A", "ax_document", 0)).toBe(
      "Open document"
    );
    expect(proactivityLabels("zh-CN").reason("T0-A", "ax_document", 0)).toBe(
      "已打开的文稿"
    );
    expect(proactivityLabels("zh-CN").sampleFileName).toBe("Q4 复盘.pdf");
  });

  it("moves the card with a box that grows, without hiding it or counting it again", async () => {
    const t = setup();
    await withScreenshot(t);
    await type(t, focus("我把截图发你"));
    const cardId = t.shown[0]!.cardId;
    expect(t.shown[0]).toMatchObject({
      autoDismissMs: 10_000,
      dismissLabel: "Dismiss",
    });
    t.events().focus(
      focus("我把截图发你\n给你看", {
        frame: { x: 300, y: 676, width: 800, height: 64 },
      })
    );
    expect(t.host.at(-1)).toBe(`reposition:${cardId}:64`);
    expect(t.host.filter((entry) => entry.startsWith("hide:"))).toEqual([]);
    expect(t.states.at(-1)?.todayStats.shownCount).toBe(1);
  });

  it("does not count a card that timed out untouched as a rejection", async () => {
    const t = setup();
    await withScreenshot(t);
    for (let i = 0; i < 3; i++) {
      await type(t, focus("我把截图发你", { windowId: 100 + i }));
      const card = t.shown.at(-1)!;
      t.hostSays({ type: "closed", cardId: card.cardId, reason: "timeout" });
    }
    expect(t.shown).toHaveLength(3);
    expect((await t.service.state()).mutedApps).toEqual([]);
    await type(t, focus("我把截图发你", { windowId: 200 }));
    expect(t.shown).toHaveLength(4);
  });

  it("swaps the card when the same box now names another file, and shows nothing when it is missing", async () => {
    const t = setup();
    await t.enable();
    await copied(t, `${HOME}/Downloads/red.pdf`, 5);
    await copied(t, `${HOME}/Downloads/blue.pdf`, 6);
    await type(t, focus("Please attach red.pdf"));
    const red = t.shown[0]!;
    expect(red.fileName).toBe("red.pdf");
    t.events().focus(focus("Please attach blue.pdf"));
    expect(t.host.at(-1)).toBe(`hide:${red.cardId}:immediate`);
    await t.clock.advanceTo(t.clock.now() + 250);
    await t.clock.advanceTo(t.clock.now());
    expect(t.shown.at(-1)?.fileName).toBe("blue.pdf");

    const u = setup();
    await u.enable();
    await copied(u, `${HOME}/Downloads/red.pdf`, 5);
    await type(u, focus("Please attach red.pdf"));
    u.events().focus(focus("Please attach blue.pdf"));
    expect(u.host.at(-1)).toBe(`hide:${u.shown[0]!.cardId}:immediate`);
    await u.clock.advanceTo(u.clock.now() + 250);
    await u.clock.advanceTo(u.clock.now());
    expect(u.shown).toHaveLength(1);
  });

  it("keeps nothing of a vetoed frame's text, and a browser page without an origin stays silent", async () => {
    const t = setup();
    await withScreenshot(t);
    t.events().focus(focus("我把截图发你"));
    expect(t.service.heldTextLength).toBeGreaterThan(0);
    t.events().focus({
      ...focus("我把截图发你"),
      window: { ...focus("").window!, fullscreen: true },
    });
    expect(t.service.heldTextLength).toBe(0);
    await type(
      t,
      focus("send the screenshot", {
        bundleId: "com.google.Chrome",
        title: "Inbox - Gmail",
        frame: { x: 300, y: 600, width: 800, height: 80 },
      })
    );
    expect(t.shown).toEqual([]);
  });

  it("neither sends nor shows when the box shrinks or Accessibility goes while the ranker answers", async () => {
    for (const change of [
      (t: T) =>
        t.events().focus(
          focus("send the budget file", {
            frame: { x: 300, y: 700, width: 800, height: 10 },
          })
        ),
      (t: T) => t.events().environment({ ...CALM, accessibilityGranted: false }),
    ]) {
      let answer: (value: FileDecideResponse | null) => void = ignoreAnswer;
      const t = setup({
        fileDecide: () =>
          new Promise((resolve) => {
            answer = resolve;
          }),
      });
      await t.enable({
        ...t.on,
        fileLocalMatchEnabled: false,
        fileCloudRankEnabled: true,
      });
      await copied(t, `${HOME}/Documents/budget.xlsx`);
      await copied(t, `${HOME}/Documents/budget-2024.xlsx`, 6);
      await type(t, focus("send the budget file"));
      expect(t.decideCalls).toHaveLength(1);
      change(t);
      answer({ need_bp: 9_000, pick: "c0", top1_bp: 9_000, margin_bp: 5_000 });
      await t.clock.advanceTo(t.clock.now());
      expect(t.shown).toEqual([]);
    }
  });

  it("admits no file that arrives while locked, nor one that arrived before an account switch", async () => {
    const t = setup();
    await t.enable();
    t.events().environment({ ...CALM, locked: true });
    await copied(t, SHOT);
    t.events().environment(CALM);
    await type(t, focus("我把截图发你"));
    expect(t.shown).toEqual([]);

    let resolveLink: (path: string | null) => void = ignoreLink;
    const u = setup({
      realpath: (path) =>
        path === SHOT
          ? new Promise((resolve) => {
              resolveLink = resolve;
            })
          : Promise.resolve(path),
    });
    await u.enable();
    u.events().clipboard({ type: "clipboard", changeCount: 5, filePaths: [SHOT] });
    u.service.setAuthorization({ sessionId: "s1", workspaceId: "w2" });
    resolveLink(SHOT);
    await u.clock.advanceTo(u.clock.now());
    await type(u, focus("我把截图发你"));
    expect(u.shown).toEqual([]);
  });

  it("decides nothing before the saved daily budget is read", async () => {
    let finishLoad: (state: unknown) => void = ignoreLoad;
    const t = setup({
      load: () =>
        new Promise((resolve) => {
          finishLoad = resolve;
        }),
    });
    await withScreenshot(t);
    await type(t, focus("我把截图发你"));
    expect(t.shown).toEqual([]);
    const day = new Date(t.clock.now());
    finishLoad({
      version: 1,
      day: `${day.getFullYear()}-${day.getMonth()}-${day.getDate()}`,
      shownToday: 8,
      t1Today: 0,
      mutes: [],
    });
    await t.clock.advanceTo(t.clock.now());
    expect(t.shown).toEqual([]);
  });

  it("runs one decision at a time: a box that only moves keeps it, and a dismissed file never comes back", async () => {
    let answer: (value: FileDecideResponse | null) => void = ignoreAnswer;
    const t = setup({
      fileDecide: () =>
        new Promise((resolve) => {
          answer = resolve;
        }),
    });
    await t.enable({
      ...t.on,
      fileLocalMatchEnabled: false,
      fileCloudRankEnabled: true,
    });
    await copied(t, `${HOME}/Documents/budget.pdf`);
    await copied(t, `${HOME}/Documents/budget-2024.pdf`, 6);
    await type(t, focus("send the budget file"));
    expect(t.decideCalls).toHaveLength(1);
    // The box widens twice while the ranker thinks: no second decision starts.
    for (const width of [820, 840]) {
      t.events().focus(
        focus("send the budget file", { frame: { x: 300, y: 700, width, height: 40 } })
      );
      // Within the ranker's 500 ms budget.
      await t.clock.advanceTo(t.clock.now() + 100);
    }
    expect(t.decideCalls).toHaveLength(1);
    answer({ need_bp: 9_000, pick: "c0", top1_bp: 9_000, margin_bp: 5_000 });
    await t.clock.advanceTo(t.clock.now());
    expect(t.shown).toHaveLength(1);
    // It shows at the box's latest frame.
    expect(t.shown[0]!.anchorRect.width).toBe(840);
    t.act(t.shown[0]!.cardId, "dismiss");
    await t.clock.advanceTo(t.clock.now() + 1_000);
    expect(t.shown).toHaveLength(1);
    // No second decision was ever started for the same text.
    expect(t.decideCalls).toHaveLength(1);
  });

  it("takes the card away when the text grows past 500 characters, or the sensor sends a focus it cannot read", async () => {
    const t = setup();
    await withScreenshot(t);
    await type(t, focus("我把截图发你"));
    t.events().focus(focus(`我把截图发你 ${"啊".repeat(520)}`));
    expect(t.host.at(-1)).toBe(`hide:${t.shown[0]!.cardId}:immediate`);

    const u = setup();
    await withScreenshot(u);
    await type(u, focus("我把截图发你"));
    u.events().focus(UNREADABLE_FOCUS);
    expect(u.host.at(-1)).toBe(`hide:${u.shown[0]!.cardId}:immediate`);
  });

  it("stops a running sensor when the exclusions no longer fit it whole, and starts it again when they do", async () => {
    for (const blockedWindowPatterns of [
      // 129 patterns, 128 of them blank: over the limit before any trimming.
      ["payroll", ...Array<string>(128).fill(" ")],
      // 128 valid patterns whose configure line is over 64 KiB.
      Array.from({ length: 128 }, (_, i) => `${i}${"财务报表".repeat(60)}`),
    ]) {
      const t = setup();
      await withScreenshot(t);
      await type(t, focus("我把截图发你"));
      const cardId = t.shown[0]!.cardId;
      await t.service.applySettings({ ...t.on, blockedWindowPatterns });
      expect(t.stopped()).toBe(1);
      expect(t.host).toContain(`hide:${cardId}:immediate`);
      expect(t.states.at(-1)?.sensorStatus).toBe("error");
      expect(t.sent.filter((message) => message.type === "configure")).toHaveLength(1);
      await t.service.applySettings(t.on);
      expect(t.started()).toBe(2);
    }
  });

  it("never starts the sensor through a pause and resume while the exclusions do not fit", async () => {
    const t = setup();
    await t.enable();
    const tooBig = Array.from(
      { length: 128 },
      (_, i) => `${i}${"财务报表".repeat(60)}`
    );
    await t.service.applySettings({ ...t.on, blockedWindowPatterns: tooBig });
    const starts = t.started();
    const configures = t.sent.filter((message) => message.type === "configure").length;
    await t.service.setPaused({ paused: true });
    await t.service.setPaused({ paused: false });
    expect(t.started()).toBe(starts);
    expect(t.states.at(-1)?.sensorStatus).toBe("error");
    expect(t.sent.filter((message) => message.type === "configure")).toHaveLength(
      configures
    );
  });

  it("lets only the latest lifecycle change set the status, even when an older stop finishes later", async () => {
    let release: () => void = noRelease;
    const t = setup({
      holdStop: () =>
        new Promise((resolve) => {
          release = resolve;
        }),
    });
    await t.enable();
    const tooBig = Array.from(
      { length: 128 },
      (_, i) => `${i}${"财务报表".repeat(60)}`
    );
    const pending = t.service.applySettings({ ...t.on, blockedWindowPatterns: tooBig });
    await t.service.applySettings({
      ...t.on,
      blockedWindowPatterns: tooBig,
      sensorEnabled: false,
    });
    release();
    await pending;
    expect(t.states.at(-1)?.sensorStatus).toBe("off");
    expect((await t.service.state()).sensorStatus).toBe("off");
  });

  it("keeps a card only for a file the text names with proven bounds", () => {
    expect(cardFitsText("Budget.pdf", "Please attach Final Q4 Budget.pdf")).toBe(false);
    expect(cardFitsText("Work.pdf", "Please attach Statement of Work.pdf")).toBe(false);
    expect(cardFitsText("Notes.pdf", "Please attach Quarterly Review Notes.pdf")).toBe(
      false
    );
    expect(cardFitsText("Notes.pdf", "Please attach Notes.pdf")).toBe(true);
    expect(cardFitsText("Galaxy.pdf", "Please attach Guide to the Galaxy.pdf")).toBe(
      false
    );
    expect(cardFitsText("logo.ai.zip", "Please attach “logo.ai”")).toBe(false);
    expect(cardFitsText("blue.pdf", "Please attach 项目blue.pdf")).toBe(false);
    expect(cardFitsText("Work.pdf", "Please attach Work.pdf")).toBe(true);
    expect(cardFitsText("logo.ai", "Please attach “logo.ai”")).toBe(true);
    expect(cardFitsText("blue.pdf", "Please attach blue.pdf")).toBe(true);
    expect(
      cardFitsText("Final Q4 Budget.pdf", "Please attach “Final Q4 Budget.pdf”")
    ).toBe(true);
    expect(cardFitsText("red.pdf", "Please do not attach red.pdf")).toBe(false);
    expect(cardFitsText("red.pdf", "Please don’t attach red.pdf")).toBe(false);
    expect(cardFitsText("red.pdf", "Please do not open red.pdf")).toBe(false);
    expect(cardFitsText("red.pdf", "不要把 red.pdf 发给我")).toBe(false);
    expect(cardFitsText("red.pdf", "Please attach “blue.pdf”, not “red.pdf”")).toBe(
      false
    );
  });

  it("abstains on negated or mixed-exclusion file requests (incl. typographic apostrophes) and withdraws immediately", async () => {
    const t = setup();
    await t.enable();
    await copied(t, `${HOME}/Downloads/red.pdf`, 5);

    // Direct negation (ASCII + curly U+2019 apostrophe, open verb, Chinese 把 construction) must abstain.
    await type(t, focus("Please do not attach red.pdf"));
    expect(t.shown).toHaveLength(0);

    await type(t, focus("Please don’t attach red.pdf", { focusChangeEpoch: 2 }));
    expect(t.shown).toHaveLength(0);

    await type(t, focus("Please dont attach red.pdf", { focusChangeEpoch: 7 }));
    expect(t.shown).toHaveLength(0);

    await type(t, focus("Please do not open red.pdf", { focusChangeEpoch: 3 }));
    expect(t.shown).toHaveLength(0);

    await type(t, focus("不要把 red.pdf 发给我", { focusChangeEpoch: 4 }));
    expect(t.shown).toHaveLength(0);

    await type(t, focus("不能把 red.pdf 发给我", { focusChangeEpoch: 8 }));
    expect(t.shown).toHaveLength(0);

    await type(t, focus("不能发 red.pdf", { focusChangeEpoch: 9 }));
    expect(t.shown).toHaveLength(0);

    // Mixed positive + exclusion must abstain rather than offering excluded file.
    await type(
      t,
      focus("Please attach “blue.pdf”, not “red.pdf”", { focusChangeEpoch: 5 })
    );
    expect(t.shown).toHaveLength(0);

    // Shown card withdraws immediately (0 ms orderOut) when text switches to typographic curly or apostrophe-free negation.
    await type(t, focus("Please attach red.pdf", { focusChangeEpoch: 6 }));
    expect(t.shown).toHaveLength(1);
    const cardId = t.shown[0]!.cardId;

    t.events().focus(focus("Please don’t attach red.pdf", { focusChangeEpoch: 6 }));
    expect(t.host.at(-1)).toBe(`hide:${cardId}:immediate`);

    await type(t, focus("Please attach red.pdf", { focusChangeEpoch: 10 }));
    expect(t.shown).toHaveLength(2);
    const cardIdDont = t.shown[1]!.cardId;
    t.events().focus(focus("Please dont attach red.pdf", { focusChangeEpoch: 10 }));
    expect(t.host.at(-1)).toBe(`hide:${cardIdDont}:immediate`);

    // Chinese affirmative vs modal negation ("不能把...") & PRD example both withdraw immediately.
    const u = setup();
    await u.enable();
    await copied(u, `${HOME}/Downloads/red.pdf`, 5);
    await type(u, focus("请把 red.pdf 发给我"));
    expect(u.shown).toHaveLength(1);
    const cardId2 = u.shown[0]!.cardId;

    u.events().focus(focus("不能把 red.pdf 发给我"));
    expect(u.host.at(-1)).toBe(`hide:${cardId2}:immediate`);

    await type(u, focus("发你 red.pdf", { focusChangeEpoch: 2 }));
    expect(u.shown).toHaveLength(2);
    const cardId3 = u.shown[1]!.cardId;
    u.events().focus(focus("不要发 PDF", { focusChangeEpoch: 2 }));
    expect(u.host.at(-1)).toBe(`hide:${cardId3}:immediate`);
  });

  it("records unoccluded refresh receipt latency separately and leaves f_t0_stable_to_frame empty", async () => {
    const t = setup({ autoShown: false });
    await t.enable();
    await copied(t, `${HOME}/Downloads/red.pdf`, 5);

    await type(t, focus("Please attach red.pdf"));
    expect(t.shown).toHaveLength(1);
    const cardId = t.shown[0]!.cardId;

    await t.clock.advanceTo(t.clock.now() + 12);
    t.hostSays({ type: "shown", cardId });
    expect((await t.service.state()).todayStats.shownCount).toBe(1);
    expect(
      t.service.telemetry.percentiles("f_t0_stable_to_unoccluded_receipt")?.count
    ).toBe(1);
    expect(t.service.telemetry.percentiles("f_t0_stable_to_frame")).toBeNull();
  });

  it("charges zero daily budget and records zero receipt/frame latency when an occluded panel is skipped", async () => {
    const t = setup({ autoShown: false });
    await t.enable();
    await copied(t, `${HOME}/Downloads/red.pdf`, 5);

    await type(t, focus("Please attach red.pdf"));
    expect(t.shown).toHaveLength(1);
    const cardId = t.shown[0]!.cardId;

    t.hostSays({ type: "skipped", cardId, reason: "occluded" });
    expect((await t.service.state()).todayStats.shownCount).toBe(0);
    expect(
      t.service.telemetry.percentiles("f_t0_stable_to_unoccluded_receipt")
    ).toBeNull();
    expect(t.service.telemetry.percentiles("f_t0_stable_to_frame")).toBeNull();
  });
});
