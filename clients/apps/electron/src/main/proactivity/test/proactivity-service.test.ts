import {
  defaultProactivitySettings,
  offProactivityState,
  type ProactivitySettings,
  type ProactivityState,
} from "@comma/native-bridge";
import { describe, expect, it, vi } from "vitest";
import * as context from "../companion-context";

import sensorConfigureFixture from "./fixtures/sensor-configure.json";

import { ProactiveProposalsService } from "../tr-orchestrator";
import { FakeProactiveApi } from "./proactive-fakes";
import { createSlackResolver } from "../proactive-api";
import {
  ActiveProposalArbiter,
  type PersistedGovernance,
} from "../arbiter-and-governance";
import type { FileCardHostEvent, FileCardShow } from "../file-card-host-bridge";
import {
  T1_BUDGET_MS,
  type FileDecideRequest,
  type FileDecideResponse,
} from "../lane-f-engine";
import type { PrewarmedFile } from "../spotlight-prewarm";
import { proactivityLabels } from "../labels";
import {
  cardFitsText,
  gatedProactivityProvider,
  ProactivityService,
  SENSOR_STABLE_MS,
  REPEAT_SHOW_FREE_MS,
  SHOWN_RECEIPT_TIMEOUT_MS,
  type ProactivityServiceDeps,
  type SensorHandle,
  configureMessage,
} from "../proactivity-service";
import { BROWSER_BUNDLE_IDS, STABLE_TEXT_CJK_MS } from "../scope-and-veto";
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
const SURE: FileDecideResponse = {
  need_bp: 9_000,
  pick: "c0",
  top1_bp: 9_000,
  margin_bp: 5_000,
};

function setup({
  authorizedDocRoots,
  pickDocFolder,
  autoShown = true,
  feature = true,
  fileDecide,
  resolveSlack,
  stored,
  skipInitialAuth,
  realpath,
  load,
  holdStop,
  watchFiles,
  prewarmFiles,
  statProbe,
  thumbnail,
  monotonic,
  ocrText,
  onRequest,
}: {
  authorizedDocRoots?: ProactivityServiceDeps["authorizedDocRoots"];
  pickDocFolder?: ProactivityServiceDeps["pickDocFolder"];
  /** Makes each sensor stop wait for this promise. */
  holdStop?: () => Promise<void>;
  /** One inode for every path unless given. */
  statProbe?: ProactivityServiceDeps["statProbe"];
  thumbnail?: ProactivityServiceDeps["thumbnail"];
  monotonic?: () => number;
  ocrText?: (path: string) => string | null;
  onRequest?: (message: MainToSensor) => unknown;
  /** The directory watchers (none unless given). */
  watchFiles?: ProactivityServiceDeps["watchFiles"];
  /** Spotlight's warm-up (none unless given). */
  prewarmFiles?: ProactivityServiceDeps["prewarmFiles"];
  /** Overrides the governance file's read (to hold it open). */
  load?: () => Promise<unknown>;
  realpath?: (path: string) => Promise<string | null>;
  /** The fake host confirms every card on screen at once. */
  autoShown?: boolean;
  /** The server's Proactivity flag for the account (on unless a test turns it off). */
  feature?: boolean;
  fileDecide?: ProactivityServiceDeps["fileDecide"];
  resolveSlack?: ProactivityServiceDeps["resolveSlack"];
  stored?: PersistedGovernance;
  skipInitialAuth?: boolean;
} = {}) {
  const clock = testClock();
  const serviceClock = monotonic
    ? {
        now: () => clock.now(),
        monotonicNowMs: monotonic,
        setTimer: (ms: number, run: () => void) => clock.setTimer(ms, run),
      }
    : clock;
  const sent: MainToSensor[] = [];
  const ocrCalls: { requestId: string; path: string }[] = [];
  const diagLogs: {
    event: string;
    fields: Record<string, string | number | boolean | null>;
  }[] = [];
  const host: string[] = [];
  const shown: Omit<FileCardShow, "type">[] = [];
  const thumbnailUpdates: { cardId: string; png: string }[] = [];
  let prewarms = 0;
  const states: ProactivityState[] = [];
  const saved: PersistedGovernance[] = [];
  const decideCalls: FileDecideRequest[] = [];
  let events: SensorEvents | undefined;
  let hostEvent: ((event: FileCardHostEvent) => void) | undefined;
  let started = 0;
  let stopped = 0;
  let hosts = 0;
  let accessibilityOpened = 0;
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
        if (onRequest) return onRequest(message) as never;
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
    clock: serviceClock,
    resolveSlack,
    homeDirectory: HOME,
    ...(pickDocFolder ? { pickDocFolder } : {}),
    createSensor: (sensorEvents) => {
      events = sensorEvents;
      return makeSensor();
    },
    createCardHost: (onEvent) => {
      hosts++;
      hostEvent = onEvent;
      return {
        show: (card) => {
          shown.push(card);
          host.push(`show:${card.cardId}`);
          if (autoShown) onEvent({ type: "shown", cardId: card.cardId });
        },
        updateMode: (cardId) => host.push(`update:${cardId}`),
        updateThumbnail: (cardId, png) => {
          thumbnailUpdates.push({ cardId, png });
          host.push(`thumb:${cardId}`);
        },
        prewarm: () => {
          prewarms++;
        },
        reposition: (cardId, rect, placement) =>
          host.push(
            `reposition:${cardId}:${rect.height}${placement ? `:inside:${placement.avoidRect?.height ?? "none"}` : ""}`
          ),
        hide: (cardId, options) =>
          host.push(`hide:${cardId}${options?.immediate ? ":immediate" : ""}`),
        showProposals: () => host.push("show-proposals"),
        repositionProposals: (rect, windowNumber) =>
          host.push(
            `reposition-proposals:${windowNumber}:${rect.x},${rect.y},${rect.width},${rect.height}`
          ),
        hideProposals: () => host.push("hide-proposals"),
        ocrImage: (requestId, path) => {
          ocrCalls.push({ requestId, path });
          if (ocrText) {
            const text = ocrText(path);
            queueMicrotask(() => onEvent({ type: "ocrResult", requestId, text }));
          }
        },
        quit: () => host.push("quit"),
      };
    },
    statProbe: statProbe ?? (async () => ({ inodeKey: "1:2", mtimeMs: 5 })),
    spotlight: async () => ({ paths: [], truncated: false }),
    thumbnail: thumbnail ?? (async () => "iVBORw0KGgo="),
    sampleThumbnail: () => "c2FtcGxl",
    logDiag: (event, fields) => diagLogs.push({ event, fields }),
    ...(authorizedDocRoots ? { authorizedDocRoots } : {}),
    ...(realpath ? { realpath } : {}),
    ...(watchFiles ? { watchFiles } : {}),
    ...(prewarmFiles ? { prewarmFiles } : {}),
    ...(fileDecide
      ? {
          fileDecide: async (request: FileDecideRequest, signal: AbortSignal) => {
            decideCalls.push(request);
            return fileDecide(request, signal);
          },
        }
      : {}),
    governanceStore: {
      load: load ?? (async () => stored),
      save: (state) => saved.push(state),
    },
    openAccessibilityPermission: async () => {
      accessibilityOpened++;
      return true;
    },
    publish: (state) => states.push(state),
  });
  if (!skipInitialAuth) {
    service.setAuthorization({ sessionId: "s1", workspaceId: "w1" });
  }
  void service.setFeatureEnabled(feature);
  const on: ProactivitySettings = {
    ...defaultProactivitySettings,
    sensorEnabled: true,
  };
  return {
    clock,
    service,
    sent,
    ocrCalls,
    diagLogs,
    host,
    shown,
    thumbnailUpdates,
    prewarms: () => prewarms,
    states,
    saved,
    decideCalls,
    started: () => started,
    stopped: () => stopped,
    hosts: () => hosts,
    accessibilityOpened: () => accessibilityOpened,
    events: () => events!,
    hostSays: (event: FileCardHostEvent) => hostEvent!(event),
    act: (
      cardId: string,
      action:
        | "attach"
        | "copy"
        | "drag_started"
        | "drag_completed"
        | "drag_cancelled"
        | "dismiss"
    ) => hostEvent!({ type: "action", cardId, action }),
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
  if (value.window?.anchorUrl?.startsWith("https://app.slack.com/client/"))
    await t.clock.advanceTo(t.clock.now());
  await t.clock.advanceTo(t.clock.now() + settleMs);
  await t.clock.advanceTo(t.clock.now());
}

async function copied(t: T, path: string, changeCount = 5) {
  t.events().clipboard({ type: "clipboard", changeCount, filePaths: [path] });
  await t.clock.advanceTo(t.clock.now());
}

/** Apple Mail's message body: a WebKit web area, with where its text is. */
function mailBody(text: string, textHeight: number) {
  return focus(text, {
    bundleId: "com.apple.mail",
    appName: "Mail",
    title: "New Message",
    role: "AXWebArea",
    // Apple Mail's body runs past its window's right edge (the window is 1200pt wide here).
    frame: { x: 600, y: 330, width: 640, height: 384 },
    textBounds: { x: 164, y: 344, width: 200, height: textHeight },
  });
}

async function withScreenshot(t: T, settings?: ProactivitySettings) {
  await t.enable(settings);
  await copied(t, SHOT);
}

const THREAD = "https://team.slack.com/archives/C123456/p1700000000123456";
const WEB =
  "https://app.slack.com/client/T123456/C123456/thread/C123456-1700000000.123456";
const VISIBLE = { team: "T123456", host: "team", channel: "C123456" };
const ISSUE = "https://github.com/acme/api/issues/7";
function discussion(
  bundleId: string,
  text: string,
  url: string | null = null
): SensorFocus {
  const browser = BROWSER_BUNDLE_IDS.includes(bundleId);
  const sample = browser
    ? focus("", { bundleId, veto: "not_allowlisted", elementHash: null })
    : focus(text, { bundleId });
  return {
    ...sample,
    window: { ...sample.window!, anchorUrl: browser ? url : null },
    element: browser ? null : sample.element,
  };
}

const browserPage = (url: string | null) => discussion("com.google.Chrome", "", url);
const nativeReply = (text: string) => discussion("com.tinyspeck.slackmacgap", text);

async function withDiscussion(
  fileDecide: NonNullable<ProactivityServiceDeps["fileDecide"]> = async () => SURE,
  resolveSlack: ProactivityServiceDeps["resolveSlack"] = async () => VISIBLE
) {
  const t = setup({ fileDecide, resolveSlack });
  await t.enable({ ...t.on, fileCloudRankEnabled: true });
  await copied(t, HOME + "/Downloads/budget.pdf");
  // No fresh file and no lexical cue. The thread alone admits these decisions.
  await t.clock.advanceTo(t.clock.now() + 181_000);
  return t;
}

describe("Lane F thread references", () => {
  it("keeps copy_then_switch while resolving Slack and shares one history and cooldown with archives", async () => {
    const result = Promise.withResolvers<typeof VISIBLE>();
    const lookup = vi.fn(() => result.promise);
    const t = await withDiscussion(async () => null, lookup);
    const fake = new FakeProactiveApi();
    const proposals = new ProactiveProposalsService({
      clock: t.clock,
      api: fake.api,
      overlay: { setProposalOverlay: vi.fn() },
      arbiter: new ActiveProposalArbiter({ hideFileCard: vi.fn() }),
      deviceId: () => "mac",
      userId: () => "owner",
      publishPreview: vi.fn(),
      fallbackRect: () => ({ x: 0, y: 0, width: 1000, height: 800 }),
      chooseSavePath: async () => null,
      openExternal: async () => undefined,
      station: {
        state: vi.fn(),
        setPreference: vi.fn(),
        setChoice: vi.fn(),
        clearChoice: vi.fn(),
        recordConfirmation: vi.fn(),
      },
    });
    proposals.setAuthorization({ sessionId: "s1", workspaceId: "w1" });
    proposals.setFeatureEnabled(true);
    proposals.sensorRunning(true);
    proposals.setEligibility({ soleMemberPersonal: true, automaticMessages: true });
    t.service.setAnchorObserver(proposals);
    await type(t, browserPage(ISSUE));
    t.events().clipboard({ type: "clipboard", changeCount: 35, filePaths: [] });
    await type(t, browserPage(WEB));
    const triggers = () => fake.called("anchorTrigger").map((call) => call.args[0]);
    expect(triggers()).toMatchObject([
      { anchor_key: "github:acme/api/issues/7", breakpoint_kind: "copy_then_switch" },
    ]);
    result.resolve(VISIBLE);
    await t.clock.advanceTo(t.clock.now());
    await t.clock.advanceTo(t.clock.now() + 250);
    const reply = THREAD.replace(
      "p1700000000123456",
      "p1700000000999999?thread_ts=1700000000.123456"
    );
    for (const url of [THREAD, reply, WEB]) {
      await type(t, browserPage(null));
      await type(t, browserPage(url));
    }
    await type(t, browserPage(ISSUE + "8"));
    await type(t, browserPage(null));
    const key = "slack:team/C123456/1700000000.123456";
    expect(lookup).toHaveBeenCalledTimes(1);
    expect(triggers()).toMatchObject([
      {},
      { anchor_key: key },
      {
        companion_anchors: expect.arrayContaining([
          { anchor_type: "slack", anchor_key: key },
        ]),
      },
    ]);
    expect(t.decideCalls.filter((c) => c.anchor?.key === key)).toHaveLength(1);
  });

  it("ranks an archive directly even after a denied web lookup", async () => {
    const lookup = vi.fn(async () => "denied" as const);
    const t = await withDiscussion(async () => null, lookup);
    await type(t, browserPage(WEB));
    await type(t, browserPage(THREAD));
    expect(lookup).toHaveBeenCalledTimes(1);
    expect(t.decideCalls).toMatchObject([
      { anchor: { key: "slack:team/C123456/1700000000.123456" } },
    ]);
  });

  it("discards a revoked lookup when the new session is resolving the same channel", async () => {
    const old = Promise.withResolvers<typeof VISIBLE>();
    const current = Promise.withResolvers<typeof VISIBLE>();
    const lookup = vi
      .fn(() => current.promise)
      .mockImplementationOnce(() => old.promise);
    const t = await withDiscussion(undefined, lookup);
    const seen: string[] = [];
    t.service.setAnchorObserver({
      focus: ({ url }) => {
        if (url) seen.push(url);
      },
      privacyVeto: vi.fn(),
      clipboard: vi.fn(),
      sensorRunning: vi.fn(),
    });
    await type(t, browserPage(WEB));
    t.service.setAuthorization({ sessionId: "s2", workspaceId: "w1" });
    await type(t, browserPage(WEB));
    expect(lookup).toHaveBeenCalledTimes(2);
    old.resolve(VISIBLE);
    await t.clock.advanceTo(t.clock.now());
    expect(seen).toEqual([]);
    current.resolve({ ...VISIBLE, host: "current" });
    await t.clock.advanceTo(t.clock.now());
    expect(seen).toEqual([THREAD.replace("team.", "current.")]);
  });

  it("coalesces Slack lookup and ignores an answer after a window change but caches the channel", async () => {
    for (const change of ["other app", "same channel in another window"]) {
      const result = Promise.withResolvers<typeof VISIBLE>();
      const lookup = vi.fn(() => result.promise);
      const t = await withDiscussion(undefined, lookup);
      const seen: string[] = [];
      t.service.setAnchorObserver({
        focus: ({ url }) => {
          if (url) seen.push(url);
        },
        privacyVeto: () => undefined,
        clipboard: () => undefined,
        sensorRunning: () => undefined,
      });
      await type(t, browserPage(WEB));
      await type(t, browserPage(WEB));
      expect(lookup).toHaveBeenCalledTimes(1);
      if (change === "other app") await type(t, focus("", { windowId: 43 }));
      else {
        const next = browserPage(WEB);
        await type(t, { ...next, window: { ...next.window!, windowId: 43 } });
      }
      result.resolve(VISIBLE);
      await t.clock.advanceTo(t.clock.now());
      await t.clock.advanceTo(t.clock.now() + 500);
      expect(seen).toEqual([]);
      expect(t.decideCalls).toEqual([]);
      expect(t.shown).toEqual([]);
      await type(t, browserPage(WEB));
      expect(lookup).toHaveBeenCalledTimes(1);
      expect(seen).toEqual([THREAD]);
    }
  });

  it("only ranks the latest Slack channel when lookups resolve in reverse order", async () => {
    const first = Promise.withResolvers<typeof VISIBLE>();
    const second = Promise.withResolvers<typeof VISIBLE>();
    const t = await withDiscussion(
      async () => null,
      (_, __, channel) => (channel === VISIBLE.channel ? first.promise : second.promise)
    );
    await type(t, browserPage(WEB));
    await type(t, browserPage(WEB.replaceAll(VISIBLE.channel, "C999999")));
    second.resolve({ ...VISIBLE, channel: "C999999" });
    await t.clock.advanceTo(t.clock.now());
    first.resolve(VISIBLE);
    await t.clock.advanceTo(t.clock.now() + 500);
    expect(t.decideCalls).toMatchObject([
      { anchor: { key: "slack:team/C999999/1700000000.123456" } },
    ]);
  });

  it("evicts the least recently used channel when the lookup cache is full", async () => {
    const lookup = vi.fn(async () => "denied" as const);
    const t = await withDiscussion(undefined, lookup);
    const visit = (n: number) =>
      type(t, browserPage(WEB.replaceAll(VISIBLE.channel, "C" + (100000 + n))), 0);
    for (let i = 0; i < 512; i++) await visit(i);
    await visit(0);
    await visit(512);
    await visit(0);
    expect(lookup).toHaveBeenCalledTimes(513);
    await visit(1);
    expect(lookup).toHaveBeenCalledTimes(514);
  });

  it("retries only on focus after one minute for refusals or thirty seconds for transient failures", async () => {
    for (const status of [403, 503, 0]) {
      const send = vi
        .fn(async () => Response.json(VISIBLE))
        .mockImplementationOnce(() =>
          status
            ? Promise.resolve(Response.json({}, { status }))
            : Promise.withResolvers<Response>().promise
        );
      const lookup = createSlackResolver({
        lease: () => ({
          authorityInstanceId: "a",
          audience: "comma-api",
          sessionId: "s1",
          generation: 1,
        }),
        send,
      });
      const t = await withDiscussion(undefined, lookup);
      const retryAt =
        t.clock.now() + (status === 403 ? 60_000 : status === 503 ? 30_000 : 33_000);
      await type(t, browserPage(WEB));
      await t.clock.advanceTo(retryAt - 1);
      await type(t, browserPage(WEB), 0);
      expect(t.decideCalls).toEqual([]);
      expect(t.shown).toEqual([]);
      await t.clock.advanceTo(retryAt);
      expect(send).toHaveBeenCalledTimes(1);
      await type(t, browserPage(WEB));
      expect(send).toHaveBeenCalledTimes(2);
      expect(t.decideCalls).toMatchObject([
        { anchor: { key: "slack:team/C123456/1700000000.123456" } },
      ]);
    }
  });

  it("does not rank or show a card for a short native reply without an anchor", async () => {
    const t = await withDiscussion();
    for (const text of ["", "好", ""]) await type(t, nativeReply(text));
    expect(t.decideCalls).toEqual([]);
    expect(t.shown).toEqual([]);
  });

  it.each([
    [THREAD, "slack:team/C123456/1700000000.123456"],
    [ISSUE, "github:acme/api/issues/7"],
    ["https://team.feishu.cn/messenger/chat/oc_ab", "feishu:oc_ab"],
    ["https://team.larksuite.com/messenger/thread/omt_abc", "lark:omt_abc"],
    ["https://linear.app/team/issue/API-2", "linear:team/API-2"],
    ["https://mail.google.com/mail/u/0/#inbox/abcdefgh", "gmail:abcdefgh"],
    ["https://outlook.live.com/mail/id/abcdefgh%3D", "outlook:abcdefgh="],
  ])(
    "uses the window alone for %s and follows it until a private focus",
    async (url, key) => {
      const t = await withDiscussion();
      const page = browserPage(url);
      await type(t, page);
      expect(t.decideCalls).toMatchObject([
        { input_text: "", anchor: { type: key.split(":")[0], key } },
      ]);
      expect(t.shown).toMatchObject([
        {
          actionMode: "copy_or_drag",
          anchorRect: page.window!.frame,
          placement: { kind: "inside", avoidRect: null },
          targetWindowNumber: 42,
        },
      ]);
      page.window!.frame = { ...page.window!.frame!, height: 660 };
      await type(t, page);
      expect(t.decideCalls).toHaveLength(1);
      expect(t.host.at(-1)).toContain(":660:inside");
      t.events().focus(focus("", { veto: "secure_field" }));
      expect(t.host.at(-1)).toBe("hide:" + t.shown[0]!.cardId + ":immediate");
    }
  );

  it("never accesses the browser field even when the sensor supplies one", async () => {
    const t = await withDiscussion();
    const page = browserPage(ISSUE);
    const element = focus("private").element!;
    const read = vi.fn(() => "private");
    Object.defineProperty(element, "value", { get: read });
    await type(t, { ...page, element });
    expect(read).not.toHaveBeenCalled();
    expect(t.decideCalls).toMatchObject([{ input_text: "" }]);
    t.events().focus(focus("", { windowId: 43 }));
    expect(t.host.at(-1)).toBe("hide:" + t.shown[0]!.cardId + ":immediate");
  });

  it("cancels on a same-title tab change or privacy veto and drops late answers", async () => {
    const signals: AbortSignal[] = [];
    const answer = Promise.withResolvers<FileDecideResponse>();
    const t = await withDiscussion(async (_, signal) => {
      signals.push(signal);
      return answer.promise;
    });
    await type(t, browserPage(ISSUE));
    const page = browserPage(THREAD);
    t.events().focus(page);
    expect(signals[0]?.aborted).toBe(true);
    await type(t, page);
    expect(signals[1]?.aborted).toBe(false);
    t.events().focus({ ...browserPage(null), veto: "blocked_window" });
    expect(signals[1]?.aborted).toBe(true);
    answer.resolve(SURE);
    await t.clock.advanceTo(t.clock.now());
    expect(t.shown).toEqual([]);
  });

  it("withdraws a thread card when ranking stops even if local matching stays on", async () => {
    const t = await withDiscussion();
    await type(t, browserPage(ISSUE));
    expect(t.shown).toHaveLength(1);
    await t.service.applySettings({
      ...t.on,
      fileCloudRankEnabled: false,
      fileLocalMatchEnabled: true,
    });
    expect(t.host.at(-1)).toBe("hide:" + t.shown[0]!.cardId + ":immediate");
  });

  it("aborts on a window switch before the server answers", async () => {
    const answer = Promise.withResolvers<FileDecideResponse>();
    const signals: AbortSignal[] = [];
    const t = await withDiscussion(async (_, signal) => {
      signals.push(signal);
      return answer.promise;
    });
    await type(t, browserPage(THREAD));
    t.events().focus(focus("", { windowId: 43 }));
    expect(signals[0]?.aborted).toBe(true);
    answer.resolve(SURE);
    await t.clock.advanceTo(t.clock.now());
    expect(t.shown).toEqual([]);
  });

  it("shows at the latest window bounds if the tab moves during ranking", async () => {
    const answer = Promise.withResolvers<FileDecideResponse>();
    const t = await withDiscussion(() => answer.promise);
    const page = browserPage(ISSUE);
    await type(t, page);
    const frame = { x: 320, y: 150, width: 1200, height: 850 };
    t.events().focus({ ...page, window: { ...page.window!, frame } });
    answer.resolve(SURE);
    await t.clock.advanceTo(t.clock.now());
    expect(t.shown[0]?.anchorRect).toEqual(frame);
    expect(t.decideCalls).toHaveLength(1);
  });

  it("shares two calls per rolling 15 minutes across visits and skips focus jitter for 10 seconds", async () => {
    const t = await withDiscussion(async () => null);
    const page = browserPage(ISSUE);
    await type(t, page);
    const first = t.clock.now();
    const refocus = async (epoch: number, elapsed: number) => {
      await t.clock.advanceTo(first + elapsed - 250);
      await type(t, { ...page, focusChangeEpoch: epoch });
    };
    expect(t.decideCalls).toHaveLength(1);
    await type(t, browserPage(THREAD));
    await refocus(2, 9_750);
    expect(t.decideCalls).toHaveLength(2);
    await refocus(3, 10_000);
    expect(t.decideCalls).toHaveLength(3);
    await refocus(4, 15 * 60_000 - 250);
    expect(t.decideCalls).toHaveLength(3);
    await refocus(5, 15 * 60_000);
    expect(t.decideCalls).toHaveLength(4);
    expect(t.shown).toEqual([]);
  });

  it("keeps short, private, refused and cloud-disabled cases local", async () => {
    const t = await withDiscussion();
    await copied(t, SHOT, 6);
    await type(t, focus("好"));
    for (const url of [
      null,
      THREAD + "?thread_ts=1234567890123.123456",
      "https://team.slack.com/archives/C" + "A".repeat(245) + "/p1700000000123456",
      "https://linear.app/team/issue/ABCDEFGHIJK-1",
      "https://linear.app/team/issue/A-1234567890",
      "https://www.notion.so/" + "a".repeat(32),
      "https://drive.google.com/file/d/abcdefghijklmnopqrst/view",
      "https://github.com/acme/api/actions/runs/7",
    ]) {
      await type(t, browserPage(url));
    }
    const page = browserPage(ISSUE);
    await type(t, { ...page, window: { ...page.window!, frame: null } });
    await type(t, {
      ...page,
      veto: "unknown_privacy",
      window: { ...page.window!, title: "Incognito", anchorUrl: null },
    });
    await type(t, focus("", { veto: "secure_field" }));
    await type(t, nativeReply("x".repeat(501)));
    await type(t, nativeReply("算了"));
    await type(t, nativeReply("不发了"));
    await t.service.applySettings({ ...t.on, fileCloudRankEnabled: false });
    await type(t, page);
    await type(t, nativeReply(""));
    expect(t.decideCalls).toEqual([]);
    expect(t.shown).toEqual([]);
  });
});

describe("ProactivityService", () => {
  it("only returns a picked directory while the feature stays enabled", async () => {
    const pickDocFolder = vi.fn(async () => HOME + "/Notes");
    const t = setup({ pickDocFolder, feature: false });
    const app = gatedProactivityProvider(t.service);
    expect(await app.pickAuthorizedDocFolder({})).toBeNull();
    expect(pickDocFolder).not.toHaveBeenCalled();
    await t.service.setFeatureEnabled(true);
    expect(await app.pickAuthorizedDocFolder({})).toEqual({ path: HOME + "/Notes" });
    const stale = app.pickAuthorizedDocFolder({});
    await t.service.setFeatureEnabled(false);
    expect(await stale).toBeNull();
  });

  it("aborts an excerpt immediately when Settings removes its folder", async () => {
    const t = setup();
    let source: context.DocSource | undefined;
    t.service.setAnchorObserver({
      setDocSource: (next) => {
        source = next;
      },
      focus: noRelease,
      privacyVeto: noRelease,
      clipboard: noRelease,
      sensorRunning: noRelease,
    });
    await t.enable({ ...t.on, authorizedDocRoots: [HOME + "/Notes"] });
    const pending = Promise.withResolvers<context.LocalDoc[]>();
    const collect = vi
      .spyOn(context, "collectAuthorizedLocalDocs")
      .mockReturnValue(pending.promise);
    try {
      const read = source!(new AbortController().signal);
      const [, roots, , signal] = collect.mock.calls[0]!;
      expect(roots()).toEqual([HOME + "/Notes"]);
      const removed = t.service.applySettings({ ...t.on, authorizedDocRoots: [] });
      expect(signal.aborted).toBe(true);
      expect(roots()).toEqual([]);
      pending.resolve([{ name: "stale.md", excerpt: "old" }]);
      expect(await read).toEqual([]);
      await removed;
      expect(await source!(new AbortController().signal)).toEqual([]);
      expect(collect).toHaveBeenCalledTimes(1);
    } finally {
      collect.mockRestore();
    }
  });

  it("offers only direct Lane F admissions to the doc source and rechecks consent", async () => {
    const root = HOME + "/Documents";
    let roots: string[] = [];
    const t = setup({
      authorizedDocRoots: () => roots,
      realpath: async (path) => path.replace("link.md", "destination.md"),
    });
    const listener: { source?: context.DocSource | undefined } = {};
    t.service.setAnchorObserver({
      setDocSource: (source) => {
        listener.source = source;
      },
      focus: noRelease,
      privacyVeto: noRelease,
      clipboard: noRelease,
      sensorRunning: noRelease,
    });
    await t.enable();
    await copied(t, root + "/link.md");
    await copied(t, root + "/build/ignored.md", 6);
    await copied(t, root + "/direct.md", 7);
    const collect = vi
      .spyOn(context, "collectAuthorizedLocalDocs")
      .mockResolvedValue([]);
    try {
      const read = listener.source!;
      const signal = new AbortController().signal;
      await read(signal);
      expect(collect).not.toHaveBeenCalled();
      roots = [root];
      await read(signal);
      expect(collect.mock.calls[0]![0].map((file) => file.path)).toEqual([
        root + "/direct.md",
      ]);
      const liveRoots = collect.mock.calls[0]![1];
      expect(liveRoots()).toEqual([root]);
      roots = [];
      expect(liveRoots()).toEqual([]);
      roots = [root];
      t.service.setAnchorObserver(undefined);
      expect(listener.source).toBeUndefined();
      expect(liveRoots()).toEqual([]);
    } finally {
      collect.mockRestore();
    }
  });

  it("runs nothing while the server's Proactivity flag is off, whatever Settings say, and stops at once when it goes off", async () => {
    const t = setup({ feature: false });
    await t.service.applySettings(t.on);
    expect(t.started()).toBe(0);
    expect(t.hosts()).toBe(0);
    expect(t.states.at(-1)).toEqual(offProactivityState);

    // Turned on, the person's own switch decides as before.
    await t.service.setFeatureEnabled(true);
    expect(t.started()).toBe(1);
    await t.service.previewFileCard({ variant: "file", allowAutoPaste: false });
    expect(t.hosts()).toBe(1);

    await t.service.setFeatureEnabled(false);
    expect(t.stopped()).toBe(1);
    expect(t.host).toContain("quit");
    expect(t.states.at(-1)).toEqual(offProactivityState);
  });

  it("refuses every app action while the flag is off, so turning it on finds the same mutes and switches", async () => {
    const t = setup({
      feature: false,
      stored: {
        version: 1,
        day: "2000-01-01",
        shownToday: 0,
        t1Today: 0,
      },
    });
    await t.clock.advanceTo(t.clock.now());
    await t.service.applySettings(t.on);
    const app = gatedProactivityProvider(t.service);

    expect(await app.setPaused({ paused: true })).toEqual({
      ok: false,
      pausedByUser: false,
    });
    expect(await app.resetCooldowns({})).toEqual({ ok: false });
    expect(
      await app.previewFileCard({ variant: "file", allowAutoPaste: false })
    ).toEqual({ shown: false });
    expect(await app.openAccessibilityPermission({})).toEqual({ opened: false });
    expect(await app.pickExcludedApp({})).toBeNull();
    expect(await app.pickAuthorizedDocFolder({})).toBeNull();
    expect(await app.state()).toEqual(offProactivityState);
    expect(t.hosts()).toBe(0);
    expect(t.accessibilityOpened()).toBe(0);

    await t.service.setFeatureEnabled(true);
    expect(t.started()).toBe(1);
    expect(await app.state()).toMatchObject({
      pausedByUser: false,
    });
  });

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
    t.events().focus(focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”"));
    await t.clock.advanceTo(t.clock.now() + 249);
    expect(t.shown).toEqual([]);
    await type(t, focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”"));
    expect(t.shown).toHaveLength(1);
    expect(t.shown[0]).toMatchObject({
      fileName: "Screenshot 2026-01-15 at 12.00.00.png",
      fileKind: "image",
      thumbnailPngBase64: null,
      actionMode: "attach",
      primaryActionLabel: "Attach",
      anchorRect: { x: 300, y: 700, width: 800, height: 40 },
      targetWindowNumber: 42,
    });
    expect(t.thumbnailUpdates).toEqual([
      { cardId: t.shown[0]!.cardId, png: "iVBORw0KGgo=" },
    ]);
    expect(t.states.at(-1)?.todayStats.shownCount).toBe(1);
  });

  it("takes the card away at once, with no animation, when its moment goes", async () => {
    for (const leave of [
      (t: T) =>
        t
          .events()
          .focus(
            focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”", { windowId: 43 })
          ),
      (t: T) => t.events().focus(focus("")),
      // Another input of the same window and title.
      (t: T) =>
        t
          .events()
          .focus(
            focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”", { elementHash: 9009 })
          ),
      (t: T) =>
        t.events().focus(
          focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”", {
            focusChangeEpoch: 2,
          })
        ),
      (t: T) => t.events().environment({ ...CALM, locked: true }),
      (t: T) => t.events().environment({ ...CALM, computerUseActive: true }),
      (t: T) => t.service.setExplicitSurface("airdrop", true),
      (t: T) =>
        void t.service.applySettings({
          ...t.on,
          fileLocalMatchEnabled: false,
          fileCloudRankEnabled: false,
        }),
      (t: T) =>
        void t.service.applySettings({
          ...t.on,
          blockedAppBundleIds: ["com.tinyspeck.slackmacgap"],
        }),
      (t: T) => t.service.setAuthorization({ sessionId: "s2", workspaceId: "w1" }),
      // The same box shrinks below a composer's size.
      (t: T) =>
        t.events().focus(
          focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”", {
            frame: { x: 300, y: 700, width: 800, height: 10 },
          })
        ),
      (t: T) => t.events().environment({ ...CALM, accessibilityGranted: false }),
      // The text now names a file the card is not.
      (t: T) => t.events().focus(focus("发你 notes.pdf")),
    ]) {
      const t = setup();
      await withScreenshot(t);
      await type(t, focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”"));
      const cardId = t.shown[0]!.cardId;
      leave(t);
      // No time passes: the hide goes out on the same event.
      expect(t.host.at(-1)).toBe(`hide:${cardId}:immediate`);
    }
  });

  it("takes the card away at once when the words take the wish back", async () => {
    const t = setup();
    await withScreenshot(t);
    await type(t, focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”"));
    t.events().focus(focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”，算了"));
    expect(t.host.at(-1)).toBe(`hide:${t.shown[0]!.cardId}:immediate`);
  });

  it("never reads on for a password field, a composing IME or a signed-out account", async () => {
    const t = setup();
    await withScreenshot(t);
    await type(t, focus("", { veto: "secure_field" }));
    await type(t, focus("jie tu", { markedTextLength: 6 }));
    t.service.setAuthorization({ sessionId: undefined, workspaceId: undefined });
    await copied(t, `${HOME}/Desktop/Screenshot 2.png`, 6);
    await type(t, focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”"));
    expect(t.shown).toEqual([]);
  });

  it("keeps no document of a privacy-vetoed focus and nothing from an excluded site", async () => {
    const t = setup();
    await t.enable({ ...t.on, blockedWindowPatterns: ["payroll.example"] });
    const vetoed = focus("", { veto: "secure_field" });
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

  it("takes any app's open document into the working set and offers it to the ranker with when it was in front", async () => {
    const t = setup({ fileDecide: async () => ({ ...SURE }) });
    await t.enable({
      ...t.on,
      fileCloudRankEnabled: true,
      blockedAppBundleIds: ["com.example.Excluded"],
    });
    // Preview is no composer: its window's document still counts, unless the person excluded the app.
    t.events().focus(
      focus("", {
        bundleId: "com.apple.Preview",
        veto: "not_allowlisted",
        documentPath: `${HOME}/Documents/方案-v3.pdf`,
      })
    );
    t.events().focus(
      focus("", {
        bundleId: "com.example.Excluded",
        veto: "not_allowlisted",
        documentPath: `${HOME}/Documents/payroll.pdf`,
      })
    );
    await t.clock.advanceTo(t.clock.now());
    await t.clock.advanceTo(t.clock.now() + 90_000);
    await type(t, focus("差不多了，我发你？"));
    expect(t.decideCalls).toHaveLength(1);
    expect(t.decideCalls[0]!.candidates).toMatchObject([
      { name: "方案-v3.pdf", intent: "document", front_ago_sec: 90 },
    ]);
    // The card is the ranker's: no local answer is made of an offer without a file named.
    expect(t.shown).toHaveLength(1);
  });

  it("puts a message box's own window document in the local pool: with a copied file of its stem, the ranker decides", async () => {
    // The replay's `composer-document-and-copied-file` (lane-f-generalization.jsonl), on the service.
    const t = setup({ fileDecide: async () => ({ ...SURE }) });
    await t.enable({ ...t.on, fileCloudRankEnabled: true });
    await copied(t, `${HOME}/Downloads/Northstar-report.pdf`, 5);
    await t.clock.advanceTo(t.clock.now() + 170_000);
    const box = { documentPath: `${HOME}/Downloads/Northstar-notes.pdf` };
    t.events().focus(focus("", box));
    await t.clock.advanceTo(t.clock.now() + 30_000);
    await type(t, focus("Please send Northstar file", box));
    expect(
      t.decideCalls.map((call) => call.candidates.map((c) => c.name).toSorted())
    ).toEqual([["Northstar-notes.pdf", "Northstar-report.pdf"]]);
    expect(t.service.telemetry.funnelSnapshot()).toMatchObject({
      t0_selected: 0,
      t1_shown: 1,
    });
  });

  it("asks the ranker nothing about a text with a refusal of the list, whatever follows, and reads the next text again", async () => {
    const setupWithDocument = async () => {
      const t = setup({ fileDecide: async () => ({ ...SURE }) });
      await t.enable({ ...t.on, fileCloudRankEnabled: true });
      t.events().focus(
        focus("", {
          bundleId: "com.apple.Preview",
          veto: "not_allowlisted",
          documentPath: `${HOME}/Documents/Northstar.pdf`,
        })
      );
      await t.clock.advanceTo(t.clock.now());
      return t;
    };
    for (const text of [
      "Please do not send Northstar. The attachment is confidential.",
      "Do not send Northstar, nor share it.",
      // A send already done, then a new one offered in the same text.
      "刚才发你的那个改了，再发一版",
    ]) {
      const t = await setupWithDocument();
      await type(t, focus(text));
      expect(t.decideCalls, text).toHaveLength(0);
    }
    // The next text, an offer alone, is asked about.
    const t = await setupWithDocument();
    await type(t, focus("Do not send Northstar, nor share it."));
    expect(t.decideCalls).toHaveLength(0);
    await type(t, focus("Please send Northstar"));
    expect(t.decideCalls).toHaveLength(1);
  });

  it("reads no image an app had open in a folder macOS asks about; elsewhere the card has its thumbnail", async () => {
    for (const [folder, thumbnail] of [
      ["Documents", null],
      ["Desktop", null],
      ["Library/Mobile Documents/com~apple~CloudDocs", null],
      ["Pictures", "iVBORw0KGgo="],
      ["Projects/site", "iVBORw0KGgo="],
    ] as const) {
      const t = setup({ fileDecide: async () => ({ ...SURE }) });
      await t.enable({ ...t.on, fileCloudRankEnabled: true });
      t.events().focus(
        focus("", {
          bundleId: "com.apple.Preview",
          veto: "not_allowlisted",
          documentPath: `${HOME}/${folder}/架构图.png`,
        })
      );
      await t.clock.advanceTo(t.clock.now());
      await type(t, focus("差不多了，我发你？"));
      expect(t.shown, folder).toHaveLength(1);
      expect(t.shown[0], folder).toMatchObject({
        fileName: "架构图.png",
        thumbnailPngBase64: null,
      });
      expect(t.thumbnailUpdates, folder).toEqual(
        thumbnail ? [{ cardId: t.shown[0]!.cardId, png: thumbnail }] : []
      );
    }
  });

  it("never lets a source only the ranker reads change the pool the local answer reads", async () => {
    // One run per sequence: the same downloads, copies and composer documents, with and without any interleaving of
    // other apps' documents and Spotlight's record (deterministic).
    // mulberry32: every bit of it varies, so each kind of event comes up.
    let seed = 7;
    const random = (below: number) => {
      seed = (seed + 0x6d2b79f5) | 0;
      let t = Math.imul(seed ^ (seed >>> 15), 1 | seed);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return ((t ^ (t >>> 14)) >>> 0) % below;
    };
    const run = async (events: string[]) => {
      let onFile:
        | Parameters<NonNullable<ProactivityServiceDeps["watchFiles"]>>[0]
        | undefined;
      let stamp: (() => unknown) | undefined;
      let prewarmed: ((file: PrewarmedFile) => Promise<void>) | undefined;
      const t = setup({
        watchFiles: (listener, take) => {
          onFile = listener;
          stamp = take;
          return Object.assign(() => undefined, { reset: () => undefined });
        },
        prewarmFiles: (admit) => {
          prewarmed = admit;
          return { stop: () => undefined, done: new Promise<void>(() => undefined) };
        },
      });
      await t.enable({ ...t.on, fileCloudRankEnabled: true });
      for (const event of events) {
        const [kind, name] = event.split(":") as [string, string];
        if (kind === "download")
          await onFile!(
            `${HOME}/Downloads/${name}`,
            "download_complete",
            stamp!() as never
          );
        if (kind === "copy")
          await copied(t, `${HOME}/Downloads/${name}`, 5 + events.indexOf(event));
        if (kind === "composer")
          t.events().focus({
            ...focus("", { elementHash: 70 + events.indexOf(event) }),
            window: { ...focus("").window!, documentPath: `${HOME}/Documents/${name}` },
          });
        if (kind === "preview")
          t.events().focus(
            focus("", {
              bundleId: "com.apple.Preview",
              veto: "not_allowlisted",
              documentPath: `${HOME}/Documents/${name}`,
            })
          );
        if (kind === "spotlight")
          await prewarmed!({
            path: `${HOME}/Projects/${name}`,
            openedAtMs: t.clock.now() - 86_400_000,
          });
        await t.clock.advanceTo(t.clock.now() + 1_000);
      }
      return t.service.localPoolSnapshot;
    };
    for (let round = 0; round < 12; round++) {
      const names = ["budget.xlsx", "plan.pdf", "deck.pptx", "notes.txt", "Q4.numbers"];
      const local = Array.from(
        { length: 2 + random(4) },
        () =>
          `${["download", "copy", "composer"][random(3)]}:${names[random(names.length)]}`
      );
      const mixed = local.flatMap((event) =>
        random(2) === 0
          ? [event]
          : [
              `${["preview", "spotlight"][random(2)]}:${names[random(names.length)]}`,
              event,
            ]
      );
      expect(await run(mixed), mixed.join(" ")).toEqual(await run(local));
    }
  });

  it("offers only the file a text names by any known extension, from the ranker's own pool too", async () => {
    const t = setup({
      fileDecide: async () => ({ ...SURE, pick: "none" }),
      statProbe: async (path) => ({ inodeKey: `1:${path}`, mtimeMs: 5 }),
    });
    await t.enable({ ...t.on, fileCloudRankEnabled: true });
    const preview = (name: string, elementHash: number) =>
      t.events().focus(
        focus("", {
          bundleId: "com.apple.Preview",
          veto: "not_allowlisted",
          documentPath: `${HOME}/Pictures/${name}`,
          elementHash,
        })
      );
    // Only the ranker's pool holds these, and neither is “sunset.bmp”: no card and no request.
    preview("sunset.bmp.bmp", 80);
    preview("unrelated.bmp", 81);
    await t.clock.advanceTo(t.clock.now() + 1_000);
    await type(t, focus("Please send “sunset.bmp”"));
    await type(t, focus("Can you attach sunset.bmp file"));
    expect(t.shown).toEqual([]);
    expect(t.decideCalls).toEqual([]);
    // With the named file there too, the ranker gets it alone. (Preview comes to the front from the message box, which
    // ends the box's moment: its document still enters the ranker's pool.)
    preview("sunset.bmp", 82);
    await t.clock.advanceTo(t.clock.now() + 1_000);
    await type(t, focus("Could you attach sunset.bmp file"));
    expect(
      t.decideCalls.map((request) => request.candidates.map((c) => c.name))
    ).toEqual([["sunset.bmp"]]);
  });

  it("keeps a ranked card through spacing and punctuation only, and judges any other edit again", async () => {
    const t = setup({ fileDecide: async () => ({ ...SURE }) });
    await t.enable({ ...t.on, fileCloudRankEnabled: true });
    await copied(t, `${HOME}/Downloads/预算.xlsx`, 5);
    await t.clock.advanceTo(t.clock.now() + 130_000);
    await type(t, focus("把预算发给你"));
    expect(t.shown).toHaveLength(1);
    const cardId = t.shown[0]!.cardId;
    t.events().focus(focus("把预算发给你。 "));
    expect(t.host).not.toContain(`hide:${cardId}:immediate`);
    // An added clause that puts the send off takes the card away at once, and its settled text asks nothing.
    t.events().focus(focus("把预算发给你，等审批通过以后"));
    expect(t.host.at(-1)).toBe(`hide:${cardId}:immediate`);
    await t.clock.advanceTo(t.clock.now() + 600);
    expect(t.decideCalls).toHaveLength(1);
    expect(t.shown).toHaveLength(1);
    // A cleared box takes a card away and asks nothing either.
    await type(t, focus("把预算发给你", { focusChangeEpoch: 2 }));
    expect(t.shown).toHaveLength(2);
    t.events().focus(focus("", { focusChangeEpoch: 2 }));
    expect(t.host.at(-1)).toBe(`hide:${t.shown[1]!.cardId}:immediate`);
    await t.clock.advanceTo(t.clock.now() + 600);
    expect(t.decideCalls).toHaveLength(2);
  });

  it("lets the ranker see a named file only it reads, never as a local answer", async () => {
    for (const text of ["Please send Northstar", "Please send Northstar.pdf"]) {
      const t = setup({ fileDecide: async () => ({ ...SURE }) });
      await t.enable({ ...t.on, fileCloudRankEnabled: true });
      t.events().focus(
        focus("", {
          bundleId: "com.apple.Preview",
          veto: "not_allowlisted",
          documentPath: `${HOME}/Documents/Northstar.pdf`,
        })
      );
      await t.clock.advanceTo(t.clock.now());
      await type(t, focus(text));
      expect(t.decideCalls, text).toHaveLength(1);
      expect(
        t.decideCalls[0]!.candidates.map((c) => c.name),
        text
      ).toEqual(["Northstar.pdf"]);
      // The card is the ranker's answer: a local answer asks no ranker.
      expect(t.shown, text).toHaveLength(1);
    }
    // In both pools, the named file is answered locally as before.
    const t = setup({ fileDecide: async () => ({ ...SURE }) });
    await t.enable({ ...t.on, fileCloudRankEnabled: true });
    await copied(t, `${HOME}/Documents/Northstar.pdf`, 5);
    t.events().focus(
      focus("", {
        bundleId: "com.apple.Preview",
        veto: "not_allowlisted",
        documentPath: `${HOME}/Documents/Northstar.pdf`,
      })
    );
    await t.clock.advanceTo(t.clock.now());
    await type(t, focus("Please send Northstar.pdf"));
    expect(t.shown).toHaveLength(1);
    expect(t.decideCalls).toEqual([]);
  });

  it("keeps a ranked card through spacing and punctuation, never through a changed symbol", async () => {
    const t = setup({ fileDecide: async () => ({ ...SURE }) });
    await t.enable({ ...t.on, fileCloudRankEnabled: true });
    t.events().focus(
      focus("", {
        bundleId: "com.apple.Preview",
        veto: "not_allowlisted",
        documentPath: `${HOME}/Documents/Northstar.pdf`,
      })
    );
    await t.clock.advanceTo(t.clock.now());
    await type(t, focus("Send Northstar €50"));
    expect(t.shown).toHaveLength(1);
    expect(t.decideCalls).toHaveLength(1);
    const cardId = t.shown[0]!.cardId;
    t.events().focus(focus("Send  Northstar, €50."));
    await t.clock.advanceTo(t.clock.now() + 600);
    expect(t.host).not.toContain(`hide:${cardId}:immediate`);
    expect(t.decideCalls).toHaveLength(1);
    // A currency is no typesetting: the card goes and the text is judged again.
    t.events().focus(focus("Send  Northstar, $50."));
    expect(t.host.at(-1)).toBe(`hide:${cardId}:immediate`);
    await t.clock.advanceTo(t.clock.now() + 600);
    expect(t.decideCalls).toHaveLength(2);
  });

  it("follows a link before it admits a file, so a link into a hidden folder stays out", async () => {
    const t = setup({
      realpath: async (path) =>
        path.endsWith("Screenshot 1.png") ? `${HOME}/.ssh/key.png` : path,
    });
    await t.enable();
    await copied(t, `${HOME}/Desktop/Screenshot 1.png`);
    await type(t, focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”"));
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
    await t.service.applySettings({
      ...t.on,
      fileLocalMatchEnabled: false,
      fileCloudRankEnabled: false,
    });
    answer({ need_bp: 9_000, pick: "c0", top1_bp: 9_000, margin_bp: 5_000 });
    await t.clock.advanceTo(t.clock.now());
    expect(t.shown).toEqual([]);
  });

  it("charges the same file shown again in the same window within a minute only once", async () => {
    const t = setup();
    await withScreenshot(t);
    await type(t, focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”"));
    expect(t.states.at(-1)?.todayStats.shownCount).toBe(1);
    // A one-off failed read withdraws the card; the same words show it again.
    t.events().focus(
      focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”", { veto: "unknown_privacy" })
    );
    await type(t, focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”"));
    expect(t.shown).toHaveLength(2);
    expect(t.states.at(-1)?.todayStats.shownCount).toBe(1);
    // Past the minute it is a new interruption.
    t.events().focus(
      focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”", { veto: "unknown_privacy" })
    );
    await t.clock.advanceTo(t.clock.now() + REPEAT_SHOW_FREE_MS);
    await type(t, focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”"));
    expect(t.shown).toHaveLength(3);
    expect(t.states.at(-1)?.todayStats.shownCount).toBe(2);
    // Another window is another interruption at once.
    t.events().focus(
      focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”", { veto: "unknown_privacy" })
    );
    await type(
      t,
      focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”", { windowId: 90 })
    );
    expect(t.states.at(-1)?.todayStats.shownCount).toBe(3);
  });

  it("takes the card away as soon as the sensor says the focus moved, before the new field is read", async () => {
    const t = setup();
    await withScreenshot(t);
    await type(t, focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”"));
    const cardId = t.shown[0]!.cardId;
    // Mail's body on a new paragraph: the same element, no move, so no message and the card stays.
    t.events().focusMoved?.({ type: "focus_moved", focusChangeEpoch: 1 });
    expect(t.host.at(-1)).not.toBe(`hide:${cardId}:immediate`);
    // Another field: gone at once, with no focus frame of the new field yet.
    t.events().focusMoved?.({ type: "focus_moved", focusChangeEpoch: 2 });
    expect(t.host.at(-1)).toBe(`hide:${cardId}:immediate`);
  });

  it("charges each window's card once a minute, however the person moves between them", async () => {
    const t = setup();
    await withScreenshot(t);
    // Window 42, then 77, then 42 again within the minute: two interruptions, not three.
    for (const windowId of [42, 77, 42]) {
      t.events().focus(
        focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”", {
          veto: "unknown_privacy",
        })
      );
      await type(
        t,
        focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”", { windowId })
      );
    }
    expect(t.shown).toHaveLength(3);
    expect(t.states.at(-1)?.todayStats.shownCount).toBe(2);
  });

  it("counts a card only once the host has it on screen, and lets an unconfirmed one go", async () => {
    const t = setup({ autoShown: false });
    await withScreenshot(t);
    await type(t, focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”"));
    const cardId = t.shown[0]!.cardId;
    expect(t.states.at(-1)?.todayStats.shownCount).toBe(0);
    await t.clock.advanceTo(t.clock.now() + SHOWN_RECEIPT_TIMEOUT_MS);
    expect(t.host.at(-1)).toBe(`hide:${cardId}:immediate`);
    expect(t.states.at(-1)?.todayStats.shownCount).toBe(0);

    const u = setup({ autoShown: false });
    await withScreenshot(u);
    await type(u, focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”"));
    u.hostSays({
      type: "skipped",
      cardId: u.shown[0]!.cardId,
      reason: "anchor_offscreen",
    });
    // The card the host skipped holds nothing up: the next moment may show again.
    await type(
      u,
      focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”", { windowId: 80 })
    );
    expect(u.shown).toHaveLength(2);
    u.hostSays({ type: "shown", cardId: u.shown[1]!.cardId });
    expect(u.states.at(-1)?.todayStats.shownCount).toBe(1);
  });

  it("copies through the sensor and counts it as accepted; a dismissal cools the app down", async () => {
    const t = setup();
    await withScreenshot(t);
    await type(t, focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”"));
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
    await type(u, focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”"));
    u.act(u.shown[0]!.cardId, "dismiss");
    await copied(u, `${HOME}/Desktop/Screenshot 2.png`, 6);
    await type(
      u,
      focus("再发 “Screenshot 2026-01-15 at 12.00.00.png” 给你", { windowId: 50 })
    );
    expect(u.shown).toHaveLength(1);
  });

  it("pausing stops the sensor and every card until resumed", async () => {
    const t = setup();
    await withScreenshot(t);
    await type(t, focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”"));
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

  it("restarts sensor with exponential backoff (5s..300s) across close, launch failure, and start error, resets after 30s stable, and cancels on disable", async () => {
    const t = setup();
    await t.enable();
    const expectedDelays = [
      5_000, 10_000, 20_000, 40_000, 80_000, 160_000, 300_000, 300_000,
    ];
    for (let i = 0; i < expectedDelays.length; i++) {
      const before = t.started();
      t.events().hello(TOKEN_HELLO);
      t.events().closed();
      await t.clock.advanceTo(t.clock.now() + expectedDelays[i]! - 1);
      expect(t.started()).toBe(before);
      await t.clock.advanceTo(t.clock.now() + 1);
      await t.clock.advanceTo(t.clock.now());
      expect(t.started()).toBe(before + 1);
    }

    // Staying up for SENSOR_STABLE_MS resets backoff back to 5s.
    t.events().hello(TOKEN_HELLO);
    await t.clock.advanceTo(t.clock.now() + SENSOR_STABLE_MS);
    const afterStable = t.started();
    t.events().closed();
    await t.clock.advanceTo(t.clock.now() + 5_000);
    await t.clock.advanceTo(t.clock.now());
    expect(t.started()).toBe(afterStable + 1);

    // Disabling cancels a pending restart timer.
    const beforeDisable = t.started();
    t.events().closed();
    await t.service.applySettings({ ...t.on, sensorEnabled: false });
    await t.clock.advanceTo(t.clock.now() + 300_000);
    expect(t.started()).toBe(beforeDisable);

    // Launch failure callback and sensor.start() rejection both recover via the same backoff path.
    let failLaunch = true;
    let rejectStart = false;
    let starts = 0;
    const clock = testClock();
    const service = new ProactivityService({
      clock,
      homeDirectory: HOME,
      createSensor: (_events, onFailed) => ({
        session: undefined,
        start: async () => {
          starts++;
          if (failLaunch) {
            failLaunch = false;
            rejectStart = true;
            onFailed("hello_timeout");
            return;
          }
          if (rejectStart) {
            rejectStart = false;
            throw new Error("spawn EACCES");
          }
        },
        stop: async () => undefined,
      }),
      createCardHost: () => ({
        show: () => undefined,
        reposition: () => undefined,
        updateMode: () => undefined,
        hide: () => undefined,
        showProposals: () => undefined,
        repositionProposals: () => undefined,
        hideProposals: () => undefined,
        ocrImage: () => undefined,
        quit: () => undefined,
      }),
      statProbe: async () => null,
      spotlight: async () => ({ paths: [], truncated: false }),
      fileDecide: async () => null,
      thumbnail: async () => null,
      openAccessibilityPermission: async () => true,
      publish: () => undefined,
    });
    service.setAuthorization({ sessionId: "s", workspaceId: "w" });
    await service.setFeatureEnabled(true);
    await service.applySettings(t.on);
    expect(starts).toBe(1);
    await clock.advanceTo(clock.now() + 5_000);
    await clock.advanceTo(clock.now());
    expect(starts).toBe(2);
    await clock.advanceTo(clock.now() + 10_000);
    await clock.advanceTo(clock.now());
    expect(starts).toBe(3);
  });

  it("retries evaluation when sensor disconnects during debounce and reconnects with the same focus and text", async () => {
    const t = setup();
    await withScreenshot(t);
    const sameFocus = focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”");

    // Start typing (arms debounce) and disconnect before debounce settles.
    t.events().focus(sameFocus);
    t.events().closed();
    await t.clock.advanceTo(t.clock.now() + 5_000);
    await t.clock.advanceTo(t.clock.now());
    expect(t.shown).toHaveLength(0);

    // Reconnect and deliver the exact same focus + text: must evaluate and show once.
    t.events().hello(TOKEN_HELLO);
    t.events().environment(CALM);
    await type(t, sameFocus);
    expect(t.shown).toHaveLength(1);

    // Once completed and dismissed, a later disconnect + reconnect with the same focusChangeEpoch stays deduped.
    t.act(t.shown[0]!.cardId, "dismiss");
    t.events().closed();
    await t.clock.advanceTo(t.clock.now() + 5_000);
    await t.clock.advanceTo(t.clock.now());
    t.events().hello(TOKEN_HELLO);
    t.events().environment(CALM);
    await type(t, sameFocus);
    expect(t.shown).toHaveLength(1);

    // Paired check on an abstained frame: same focusChangeEpoch stays deduped after reconnect,
    // while focusChangeEpoch reset to 0 by a restarted sensor is treated as a new focus identity.
    const u = setup({
      fileDecide: async () => ({
        need_bp: 0,
        pick: "none",
        top1_bp: 0,
        margin_bp: 0,
      }),
    });
    await withScreenshot(u, { ...u.on, fileCloudRankEnabled: true });
    await u.clock.advanceTo(u.clock.now() + 130_000);
    const t1Focus = focus("把刚刚那份报告发你", { focusChangeEpoch: 1 });
    await type(u, t1Focus);
    expect(u.decideCalls).toHaveLength(1);

    u.events().closed();
    await u.clock.advanceTo(u.clock.now() + 5_000);
    await u.clock.advanceTo(u.clock.now());
    u.events().hello(TOKEN_HELLO);
    u.events().environment(CALM);
    await type(u, t1Focus);
    expect(u.decideCalls).toHaveLength(1);

    u.events().closed();
    await u.clock.advanceTo(u.clock.now() + 5_000);
    await u.clock.advanceTo(u.clock.now());
    u.events().hello(TOKEN_HELLO);
    u.events().environment(CALM);
    await type(u, focus("把刚刚那份报告发你", { focusChangeEpoch: 0 }));
    expect(u.decideCalls).toHaveLength(2);
  });

  it("forgets dismissals with the account and keeps device budgets across restarts", async () => {
    const t = setup();
    await withScreenshot(t);
    await type(t, focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”"));
    t.act(t.shown[0]!.cardId, "dismiss");
    t.service.setAuthorization({ sessionId: "s2", workspaceId: "w1" });
    expect(t.saved.at(-1)).toMatchObject({ version: 2, shownToday: 1 });
    expect(JSON.stringify(t.saved)).not.toContain("Screenshot");

    const day = t.saved.at(-1)!.day;
    const u = setup({
      stored: {
        version: 2,
        day,
        shownToday: 8,
        t1Today: 3,
      },
    });
    await u.clock.advanceTo(u.clock.now());
    expect(await u.service.state()).toMatchObject({
      todayStats: { shownCount: 8, t1Calls: 3 },
    });
    await withScreenshot(u);
    await type(u, focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”"));
    expect(u.shown).toEqual([]);
  });

  it("puts Settings' preview in place of a suggestion and hides it 8 s after it shows", async () => {
    const t = setup();
    await withScreenshot(t);
    await type(t, focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”"));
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
    expect(proactivityLabels("en").attach).toBe("Attach");
    expect(proactivityLabels("zh-CN").attach).toBe("添加附件");
    expect(proactivityLabels("en").copy).toBe("Copy file");
    expect(proactivityLabels("zh-CN").copy).toBe("复制文件");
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
    await type(t, focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”"));
    const cardId = t.shown[0]!.cardId;
    expect(t.shown[0]).toMatchObject({
      autoDismissMs: 10_000,
      dismissLabel: "Dismiss",
    });
    t.events().focus(
      focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”\n给你看", {
        frame: { x: 300, y: 676, width: 800, height: 64 },
      })
    );
    expect(t.host.at(-1)).toBe(`reposition:${cardId}:64`);
    expect(t.host.filter((entry) => entry.startsWith("hide:"))).toEqual([]);
    expect(t.states.at(-1)?.todayStats.shownCount).toBe(1);
  });

  it("puts a mail body's card inside the body, clear of its text, never over the toolbar above it", async () => {
    const t = setup();
    await withScreenshot(t);
    await type(t, mailBody("发你 “Screenshot 2026-01-15 at 12.00.00.png”", 14));
    const card = t.shown[0]!;
    expect(card.actionMode).toBe("copy_or_drag");
    expect(card.placement).toEqual({
      kind: "inside",
      avoidRect: { x: 164, y: 344, width: 200, height: 14 },
    });
    // The inset is taken from the part of the body inside its window.
    expect(card.anchorRect).toEqual({ x: 600, y: 330, width: 600, height: 384 });
    // A new line: the body is the same, its text is taller, so the card is placed again against it.
    t.events().focus(mailBody("发你 “Screenshot 2026-01-15 at 12.00.00.png”\n", 31));
    expect(t.host.at(-1)).toBe(`reposition:${card.cardId}:384:inside:31`);
    expect(t.host.filter((entry) => entry.startsWith("hide:"))).toEqual([]);

    // A chat composer keeps the card on its outer corner.
    const u = setup();
    await withScreenshot(u);
    await type(u, focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”"));
    expect(u.shown[0]!.placement).toBeUndefined();
  });

  it("does not count a card that timed out untouched as a rejection", async () => {
    const t = setup();
    await withScreenshot(t);
    for (let i = 0; i < 3; i++) {
      await type(
        t,
        focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”", { windowId: 100 + i })
      );
      const card = t.shown.at(-1)!;
      t.hostSays({ type: "closed", cardId: card.cardId, reason: "timeout" });
    }
    expect(t.shown).toHaveLength(3);
    await type(
      t,
      focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”", { windowId: 200 })
    );
    expect(t.shown).toHaveLength(4);
  });

  it("does not offer a file again in the window it was just put in, but does in another draft", async () => {
    const t = setup();
    await t.enable();
    await copied(t, `${HOME}/Downloads/red.pdf`, 5);
    await type(t, focus("Please attach red.pdf"));
    const red = t.shown[0]!;
    t.hostSays({ type: "shown", cardId: red.cardId });
    t.act(red.cardId, "copy");
    await t.clock.advanceTo(t.clock.now());
    expect(t.host.at(-1)).toBe(`hide:${red.cardId}`);
    // Pasting it changes the text, which still names the file.
    await type(t, focus("Please attach red.pdf "));
    expect(t.shown).toHaveLength(1);
    // Another new draft has the same title (no subject yet) but is another window.
    await type(t, focus("Please attach red.pdf", { windowId: 50 }));
    expect(t.shown).toHaveLength(2);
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

  it("keeps nothing of a vetoed frame's text, including single-line browser fields", async () => {
    const t = setup();
    await withScreenshot(t);
    t.events().focus(focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”"));
    expect(t.service.heldTextLength).toBeGreaterThan(0);
    t.events().focus({
      ...focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”", {
        bundleId: "com.apple.QuickTimePlayerX",
      }),
      window: { ...focus("").window!, fullscreen: true },
    });
    expect(t.service.heldTextLength).toBe(0);
    await type(
      t,
      focus("send the screenshot", {
        bundleId: "com.google.Chrome",
        role: "AXTextField",
        title: "Inbox - Gmail",
        frame: { x: 300, y: 600, width: 800, height: 80 },
      })
    );
    expect(t.service.heldTextLength).toBe(0);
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
    await type(t, focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”"));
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
    await type(u, focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”"));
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
    await type(t, focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”"));
    expect(t.shown).toEqual([]);
    // Written by the version before the day key was fixed: a zero-based month, no padding.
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
    expect((await t.service.state()).todayStats.shownCount).toBe(8);
    // The next card of the same day is refused for the budget.
    await type(t, focus("我把截图发你。", { windowId: 50 }));
    expect(t.shown).toEqual([]);
    expect(
      t.service.telemetry.records().some((record) => record.reason === "daily_limit")
    ).toBe(true);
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
      // Within the ranker's T1 budget.
      await t.clock.advanceTo(t.clock.now() + 100);
    }
    expect(t.decideCalls).toHaveLength(1);
    answer({ need_bp: 9_000, pick: "c0", top1_bp: 9_000, margin_bp: 5_000 });
    await t.clock.advanceTo(t.clock.now());
    expect(t.shown).toHaveLength(1);
    // It shows at the box's latest frame.
    expect(t.shown[0]!.anchorRect?.width).toBe(840);
    t.act(t.shown[0]!.cardId, "dismiss");
    await t.clock.advanceTo(t.clock.now() + 1_000);
    expect(t.shown).toHaveLength(1);
    // No second decision was ever started for the same text.
    expect(t.decideCalls).toHaveLength(1);
  });

  it("takes the card away when the text grows past 500 characters, or the sensor sends a focus it cannot read", async () => {
    const t = setup();
    await withScreenshot(t);
    await type(t, focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”"));
    t.events().focus(focus(`我把截图发你 ${"啊".repeat(520)}`));
    expect(t.host.at(-1)).toBe(`hide:${t.shown[0]!.cardId}:immediate`);

    const u = setup();
    await withScreenshot(u);
    await type(u, focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”"));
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
      await type(t, focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”"));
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
    expect(cardFitsText("Final Report.pdf", "Please attach Final“Q4”Report.pdf")).toBe(
      false
    );
    expect(cardFitsText("Report.pdf", "Please attach Final“Q4”Report.pdf")).toBe(false);
    expect(
      cardFitsText(
        "to lin@example.com",
        "Send to lin@example.com the file “report.pdf”"
      )
    ).toBe(false);
    expect(cardFitsText(" report.pdf", "Please attach “ report.pdf”")).toBe(true);
    expect(cardFitsText("report.pdf", "Please attach “ report.pdf”")).toBe(false);
    expect(cardFitsText("报告.pdf", "请发“报告.pdf”给我")).toBe(true);
    expect(cardFitsText("report.pdf", "发你 report.pdf，谢谢")).toBe(true);
    expect(cardFitsText("report.pdf", "Please attach report.pdf or budget.pdf")).toBe(
      false
    );
    expect(cardFitsText("report.pdf", "Here's report.pdf")).toBe(true);
    expect(cardFitsText("report.pdf", "https://example.org/O'Brien?report.pdf")).toBe(
      false
    );
  });

  it("keeps a local card only for its own format", () => {
    expect(cardFitsText("deck.pdf", "发你 PPT 文件")).toBe(false);
    expect(cardFitsText("chart.png", "发你 PDF 文件")).toBe(false);
    expect(cardFitsText("deck.pptx", "发你 ppt 文件")).toBe(false);
    expect(cardFitsText("deck.ppt", "发你 .pptx 文件")).toBe(false);
    expect(cardFitsText("minutes.pdf", "请把 .bmp 文件发给我")).toBe(false);
    // A name written by any known extension leaves only that file's card.
    expect(cardFitsText("unrelated.bmp", "Please attach sunset.bmp file")).toBe(false);
    expect(cardFitsText("sunset.bmp", "Please attach sunset.bmp file")).toBe(true);
    expect(cardFitsText("sunset.bmp.bmp", "Please send “sunset.bmp”")).toBe(false);
    expect(cardFitsText("sunset.bmp", "Please send “sunset.bmp”")).toBe(true);
  });

  it("counts a settled refusal and a moment without evidence, and sends nothing for them", async () => {
    const t = setup({ fileDecide: async () => null });
    await t.enable({ ...t.on, fileCloudRankEnabled: true });
    await copied(t, `${HOME}/Downloads/red.pdf`, 5);
    await t.clock.advanceTo(t.clock.now() + 600_000);
    await type(t, focus("上个季度业绩不错"));
    await type(t, focus("不要发 PDF", { focusChangeEpoch: 2 }));
    expect(t.decideCalls).toHaveLength(0);
    expect(t.service.telemetry.funnelSnapshot()).toMatchObject({
      hard_refusal: 1,
      decided: 1,
      no_evidence: 1,
    });
    // A text that settles after the policy stopped lane F is not counted.
    t.events().focus(focus("不要发 PDF", { focusChangeEpoch: 4 }));
    t.events().environment({ ...CALM, locked: true });
    await t.clock.advanceTo(t.clock.now() + 250);
    expect(t.service.telemetry.funnelSnapshot().hard_refusal).toBe(1);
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

  it("tells lanes T and R of a privacy veto instead of a focus, and never hands them a vetoed window's anchor", async () => {
    const t = setup();
    const seen: string[] = [];
    t.service.setAnchorObserver({
      focus: (observation) => seen.push(`focus ${observation.url ?? "-"}`),
      privacyVeto: () => seen.push("privacy"),
      clipboard: () => undefined,
      sensorRunning: () => undefined,
    });
    t.service.setAuthorization({ sessionId: "session-1", workspaceId: "ws-1" });
    await t.enable();
    t.events().focus(browserPage(ISSUE));
    const secure = focus("", { veto: "secure_field" });
    t.events().focus(secure);
    t.events().environment({ ...CALM, locked: true });
    expect(seen).toEqual([`focus ${ISSUE}`, "privacy", "privacy"]);
  });

  it("shows lanes R and T's rows in the card host, hands on their actions, and says when the host took them away", async () => {
    const t = setup();
    const heard: string[] = [];
    t.service.setProposalListener({
      action: (event) => heard.push(`action ${event.action}`),
      closed: (event) => heard.push(`closed ${event.itemId} ${event.reason}`),
      held: (event) =>
        heard.push(`held ${event.items.map((item) => item.itemId).join(",")}`),
      lost: () => heard.push("lost"),
    });
    await t.enable();
    t.service.showProposals({
      items: [],
      anchorRect: { x: 0, y: 0, width: 10, height: 10 },
      targetWindowNumber: 7,
      appearance: "system",
    });
    expect(t.host.at(-1)).toBe("show-proposals");
    t.hostSays({ type: "proposalAction", action: "apply", itemId: "t-1#0" });
    t.hostSays({
      type: "proposalsHeld",
      items: [{ itemId: "t-1#0", remainingMs: 4_000 }],
    });
    t.hostSays({ type: "proposalClosed", itemId: "t-2#0", reason: "timeout" });
    t.hostSays({ type: "exited" });
    expect(heard).toEqual([
      "action apply",
      "held t-1#0",
      "closed t-2#0 timeout",
      "lost",
    ]);
    // Gone already: nothing to take down.
    t.service.hideProposals();
    expect(t.host.at(-1)).toBe("show-proposals");
  });

  it("the flag going off takes lanes R and T's rows down at once, with the card host", async () => {
    const t = setup();
    await t.enable();
    t.service.showProposals({
      items: [],
      anchorRect: { x: 0, y: 0, width: 10, height: 10 },
      targetWindowNumber: 7,
      appearance: "system",
    });
    await t.service.setFeatureEnabled(false);
    expect(t.host.slice(-2)).toEqual(["hide-proposals", "quit"]);
  });

  it("the rows follow their window as it is dragged or resized: geometry only, while they are up", async () => {
    const t = setup();
    await t.enable();
    const rows = {
      items: [],
      anchorRect: { x: 0, y: 0, width: 800, height: 600 },
      targetWindowNumber: 7,
      appearance: "system" as const,
    };
    t.service.showProposals(rows);
    expect(t.sent.at(-1)).toEqual({ type: "track_window", windowId: 7 });
    const moved = { x: 40, y: 10, width: 800, height: 600 };
    t.events().windowGeometry!({ type: "window_geometry", windowId: 7, frame: moved });
    t.events().windowGeometry!({ type: "window_geometry", windowId: 7, frame: moved });
    t.events().windowGeometry!({ type: "window_geometry", windowId: 9, frame: moved });
    t.events().windowGeometry!({ type: "window_geometry", windowId: 7, frame: null });
    const resized = { x: 40, y: 10, width: 1000, height: 640 };
    t.events().windowGeometry!({
      type: "window_geometry",
      windowId: 7,
      frame: resized,
    });
    expect(t.host.filter((line) => line.startsWith("reposition-proposals"))).toEqual([
      "reposition-proposals:7:40,10,800,600",
      "reposition-proposals:7:40,10,1000,640",
    ]);
    // Content was written once; following never writes it again.
    expect(t.host.filter((line) => line === "show-proposals")).toHaveLength(1);
    t.service.hideProposals();
    expect(t.sent.at(-1)).toEqual({ type: "untrack_window" });
    t.events().windowGeometry!({ type: "window_geometry", windowId: 7, frame: moved });
    expect(
      t.host.filter((line) => line.startsWith("reposition-proposals"))
    ).toHaveLength(2);
  });

  it("shows an already-arrived T1 card without thumbnail when monotonic time passes T1_BUDGET_MS and focus is unchanged", async () => {
    let mono = 1_000;
    let thumbCalled = 0;
    const t = setup({
      monotonic: () => mono,
      fileDecide: async () => {
        mono += T1_BUDGET_MS + 1;
        return {
          need_bp: 9_000,
          pick: "c0",
          top1_bp: 9_500,
          margin_bp: 4_000,
        };
      },
      thumbnail: async () => {
        thumbCalled++;
        return "iVBORw0KGgo=";
      },
    });
    await t.enable({ ...t.on, fileCloudRankEnabled: true });
    await copied(t, SHOT);
    await t.clock.advanceTo(t.clock.now() + 130_000);
    await type(t, focus("发你刚才的截图"));
    expect(t.decideCalls).toHaveLength(1);
    expect(t.shown).toHaveLength(1);
    expect(t.shown[0]!.thumbnailPngBase64).toBeNull();
    expect(thumbCalled).toBe(1);
  });

  it("hides an on-screen T1 card immediately when punctuation removal turns text into a hard refusal, and blocks 严禁发送", async () => {
    const t = setup({
      fileDecide: async () => ({
        need_bp: 9_000,
        pick: "c0",
        top1_bp: 9_500,
        margin_bp: 4_000,
      }),
    });
    await t.enable({ ...t.on, fileCloudRankEnabled: true });
    await copied(t, `${HOME}/Downloads/report.pdf`, 5);

    // 严禁发送 -> 0 requests, 0 cards.
    await type(t, focus("严禁发送这个文件"));
    await type(t, focus("严禁发送 “report.pdf”", { focusChangeEpoch: 2 }));
    expect(t.decideCalls).toHaveLength(0);
    expect(t.shown).toHaveLength(0);

    // T1 card shown for "不要，发这个文件", then comma removed -> "不要发这个文件" (same substance!) -> must hide immediately.
    await type(t, focus("不要，发这个文件", { focusChangeEpoch: 3 }));
    expect(t.shown).toHaveLength(1);
    const cardId = t.shown[0]!.cardId;
    t.events().focus(focus("不要发这个文件", { focusChangeEpoch: 3 }));
    expect(t.host.at(-1)).toBe(`hide:${cardId}:immediate`);
  });

  it("gives cold-start CardHost the full SHOWN_RECEIPT_TIMEOUT_MS after T1 passes T1_BUDGET_MS check", async () => {
    let mono = 1_000;
    const t = setup({
      autoShown: false,
      monotonic: () => mono,
      fileDecide: async () => {
        mono += T1_BUDGET_MS - 20;
        return {
          need_bp: 9_000,
          pick: "c0",
          top1_bp: 9_500,
          margin_bp: 4_000,
        };
      },
    });
    await t.enable({ ...t.on, fileCloudRankEnabled: true });
    await copied(t, `${HOME}/Downloads/report.pdf`, 5);
    await type(t, focus("发你报告"));
    expect(t.shown).toHaveLength(1);
    const cardId = t.shown[0]!.cardId;

    // 20 ms left on T1_BUDGET_MS, but CardHost cold start takes 150 ms (< SHOWN_RECEIPT_TIMEOUT_MS):
    // must NOT kill the card at 25 ms; must accept shown receipt at 150 ms and record shownCount = 1.
    mono += 150;
    await t.clock.advanceTo(t.clock.now() + 150);
    expect(t.host.some((entry) => entry.startsWith(`hide:${cardId}`))).toBe(false);
    t.hostSays({ type: "shown", cardId });
    expect(t.host.some((entry) => entry.startsWith(`hide:${cardId}`))).toBe(false);
    expect(t.states.at(-1)?.todayStats.shownCount).toBe(1);

    // If host skips a later card, host_skipped logs the specific reason.
    await type(t, focus("发你报告2", { focusChangeEpoch: 2 }));
    const card2 = t.shown.at(-1)!.cardId;
    t.hostSays({ type: "skipped", cardId: card2, reason: "occluded" });
    expect(t.diagLogs).toContainEqual({
      event: "host_skipped",
      fields: { reason: "occluded" },
    });
  });

  it("exposes privacy-safe live diagnostics in state() and clears them on authorization change", async () => {
    const t = setup({ fileDecide: async () => SURE });
    await t.enable({ ...t.on, fileCloudRankEnabled: true });
    await copied(t, `${HOME}/Downloads/report.pdf`, 5);
    await type(t, focus("发你报告"));

    const state = await t.service.state();
    expect(state.diagnostics).toEqual({
      lastFocusBundleId: "com.tinyspeck.slackmacgap",
      lastFocusRole: "AXTextArea",
      lastFocusVeto: null,
      lastFocusEligible: true,
      poolT0Count: 1,
      poolTotalCount: 1,
      lastEvalDecision: "show",
      lastEvalReason: "T0-A",
      lastEvalAtMs: expect.any(Number),
    });

    t.service.authorizationChanged();
    const afterReset = await t.service.state();
    expect(afterReset.diagnostics).toEqual({
      lastFocusBundleId: null,
      lastFocusRole: null,
      lastFocusVeto: null,
      lastFocusEligible: false,
      poolT0Count: 0,
      poolTotalCount: 0,
      lastEvalDecision: null,
      lastEvalReason: null,
      lastEvalAtMs: null,
    });
  });

  it("logs no_window_id diagnostic and places cards inside tall AXTextArea editors", async () => {
    const t = setup({ fileDecide: async () => SURE });
    await t.enable({ ...t.on, fileCloudRankEnabled: true });
    await copied(t, `${HOME}/Downloads/report.pdf`, 5);

    const noWid = focus("发你报告");
    noWid.window = { ...noWid.window!, windowId: null };
    await type(t, noWid);
    const diagState = await t.service.state();
    expect(diagState.diagnostics).toMatchObject({
      lastFocusEligible: true,
      lastEvalDecision: "abstain",
      lastEvalReason: "no_window_id",
    });

    const textBounds = { x: 280, y: 120, width: 400, height: 180 };
    const notesFocus = focus("发你 report.pdf", {
      bundleId: "com.apple.Notes",
      role: "AXTextArea",
      frame: { x: 260, y: 86, width: 700, height: 680 },
    });
    notesFocus.element = { ...notesFocus.element!, textBounds };
    notesFocus.window = {
      ...notesFocus.window!,
      windowId: 88,
      frame: { x: 0, y: 38, width: 1000, height: 800 },
    };
    await type(t, notesFocus);
    expect(t.shown).toHaveLength(1);
    expect(t.shown[0]?.placement).toEqual({ kind: "inside", avoidRect: textBounds });

    const tallChat = focus("发你 report.pdf", {
      bundleId: "com.tinyspeck.slackmacgap",
      role: "AXTextArea",
      frame: { x: 260, y: 200, width: 700, height: 280 },
    });
    tallChat.window = { ...tallChat.window!, windowId: 89 };
    await type(t, tallChat);
    expect(t.shown).toHaveLength(2);
    expect(t.shown[1]?.placement).toBeUndefined();
  });

  it("retries desktop T1 immediately without cooldown when continued typing aborts an in-flight call", async () => {
    let calls = 0;
    const t = setup({
      fileDecide: (_req, signal) => {
        calls++;
        if (calls === 1) {
          return new Promise<FileDecideResponse | null>((resolve) => {
            signal?.addEventListener("abort", () => resolve(null), { once: true });
          });
        }
        return Promise.resolve(SURE);
      },
    });
    await t.enable({ ...t.on, fileCloudRankEnabled: true });
    await copied(t, `${HOME}/Downloads/report.pdf`, 5);
    await t.clock.advanceTo(t.clock.now() + 130_000);

    const first = focus("发你报");
    first.cjkInputSource = true;
    await type(t, first, STABLE_TEXT_CJK_MS);
    expect(calls).toBe(1);
    expect(t.shown).toHaveLength(0);

    // Non-benign continued typing (clause break) aborts the first in-flight T1 call; after STABLE_TEXT_CJK_MS it retries immediately and shows.
    const second = focus("发你报，看看");
    second.cjkInputSource = true;
    await type(t, second, STABLE_TEXT_CJK_MS);
    expect(calls).toBe(2);
    expect(t.shown).toHaveLength(1);
  });

  it("admits clipboard screenshots via ProactiveFileCardHost OCR and enforces privacy gates", async () => {
    const clipPath = "/var/folders/xx/comma-clip-shots-77/clip-7.png";
    const t = setup({
      ocrText: () => "Build failed: ECONNREFUSED token sk-live-abcdef1234567890",
      fileDecide: async () => SURE,
    });
    await t.enable({ ...t.on, fileCloudRankEnabled: true });

    // Blocked bundle or private title clipboard screenshots are dropped completely.
    t.events().clipboardScreenshot?.({
      type: "clipboard_screenshot",
      path: "/var/folders/xx/comma-clip-shots-77/blocked-1.png",
      changeCount: 5,
      bundleId: "com.apple.Passwords",
      appName: "Passwords",
      windowTitle: "Vault",
    });
    t.events().clipboardScreenshot?.({
      type: "clipboard_screenshot",
      path: "/var/folders/xx/comma-clip-shots-77/blocked-2.png",
      changeCount: 6,
      bundleId: "com.google.Chrome",
      appName: "Chrome",
      windowTitle: "Secret - Incognito",
    });
    await Promise.resolve();
    expect(t.ocrCalls).toHaveLength(0);

    // Legitimate clipboard screenshot enters pool and triggers host OCR (not sensor).
    t.events().clipboardScreenshot?.({
      type: "clipboard_screenshot",
      path: clipPath,
      changeCount: 7,
      bundleId: "com.apple.Terminal",
      appName: "Terminal",
      windowTitle: "prod-deploy",
    });
    await Promise.resolve();
    await Promise.resolve();
    await Promise.resolve();
    expect(t.ocrCalls.some((c) => c.path === clipPath)).toBe(true);
    expect(t.sent.some((m) => (m as { type: string }).type === "ocr_image")).toBe(
      false
    );

    // Advance past 3 min freshness so T1 admission depends on OCR context token overlap.
    await t.clock.advanceTo(t.clock.now() + 10 * 60 * 1000);
    await type(t, focus("遇到 ECONNREFUSED 帮我看下"));
    expect(t.decideCalls).toHaveLength(1);
    const candidate = t.decideCalls[0]!.candidates.find((c) => c.name === "clip-7.png");
    expect(candidate?.context).toContain("Terminal - prod-deploy");
    expect(candidate?.context).toContain("ECONNREFUSED");
    expect(candidate?.context).toContain("[secret]");
    expect(candidate?.context).not.toContain("sk-live-abcdef1234567890");
  });

  it("never triggers OCR for desktop screenshots under vetoed or missing focus, and drops stale ocrResult after auth change", async () => {
    let fireFile:
      | ((path: string, source: "screenshot", stamp: unknown) => void)
      | undefined;
    let takeStamp: (() => unknown) | undefined;
    const t = setup({
      fileDecide: async () => SURE,
      watchFiles: (onFile, stamp) => {
        fireFile = onFile as typeof fireFile;
        takeStamp = stamp;
        return () => undefined;
      },
    });
    await t.enable({ ...t.on, fileCloudRankEnabled: true });

    // No focus yet -> no OCR.
    fireFile!(`${HOME}/Desktop/shot-no-focus.png`, "screenshot", takeStamp!());
    await Promise.resolve();
    expect(t.ocrCalls).toHaveLength(0);

    // Vetoed focus (1Password / private window) -> no OCR.
    t.events().focus(
      focus("", { bundleId: "com.1password.1password", veto: "blocked_app" })
    );
    fireFile!(`${HOME}/Desktop/shot-1p.png`, "screenshot", takeStamp!());
    await Promise.resolve();
    expect(t.ocrCalls).toHaveLength(0);

    // Eligible focus -> triggers OCR, but auth change drops in-flight ocrResult.
    t.events().focus(focus("hello", { bundleId: "com.tinyspeck.slackmacgap" }));
    fireFile!(`${HOME}/Desktop/shot-ok.png`, "screenshot", takeStamp!());
    await Promise.resolve();
    expect(t.ocrCalls).toHaveLength(1);
    const reqId = t.ocrCalls[0]!.requestId;
    t.service.authorizationChanged();
    t.hostSays({ type: "ocrResult", requestId: reqId, text: "ECONNREFUSED" });
    await t.clock.advanceTo(t.clock.now() + 10 * 60 * 1000);
    await type(t, focus("遇到 ECONNREFUSED 怎么修"));
    expect(t.decideCalls).toHaveLength(0);
  });

  it("forwards non-vetoed Apple Notes localWriting to anchorObserver and withholds it under privacy veto", async () => {
    const seen: unknown[] = [];
    let vetoes = 0;
    const t = setup();
    t.service.setAnchorObserver({
      focus: (obs) => seen.push(obs),
      privacyVeto: () => {
        vetoes++;
      },
      clipboard: () => undefined,
      sensorRunning: () => undefined,
    });
    await t.enable();

    t.events().focus(
      focus("想做一个新需求 PRD 方案，先梳理核心流程", {
        bundleId: "com.apple.Notes",
        role: "AXWebArea",
        title: "Product Notes",
      })
    );
    expect(seen.at(-1)).toMatchObject({
      localWriting: {
        bundleId: "com.apple.Notes",
        title: "Product Notes",
        text: "想做一个新需求 PRD 方案，先梳理核心流程",
      },
    });

    // Fullscreen Apple Notes is allowed and still forwards localWriting.
    t.events().focus({
      ...focus("想做一个新需求 PRD 方案，先梳理核心流程", {
        bundleId: "com.apple.Notes",
        role: "AXWebArea",
        title: "Product Notes",
      }),
      window: {
        ...focus("", { bundleId: "com.apple.Notes", title: "Product Notes" }).window!,
        fullscreen: true,
      },
    });
    expect(vetoes).toBe(0);
    expect(seen.at(-1)).toMatchObject({
      localWriting: {
        bundleId: "com.apple.Notes",
        title: "Product Notes",
      },
    });

    // Privacy veto (e.g. private window) still withholds localWriting.
    t.events().focus(
      focus("想做一个新需求 PRD 方案，先梳理核心流程", {
        bundleId: "com.apple.Notes",
        role: "AXWebArea",
        title: "Private Window",
      })
    );
    expect(vetoes).toBe(1);
  });

  it("keeps in-flight screenshot admission across focus eligibility loss so switching to a chat still ranks it in T1", async () => {
    const clipPath = "/var/folders/xx/comma-clip-shots-77/clip-9.png";
    const blockedPath = "/var/folders/xx/comma-clip-shots-77/clip-10.png";
    const resolvers = new Map<string, (value: string | null) => void>();
    const t = setup({
      fileDecide: async () => SURE,
      realpath: (path) =>
        path === clipPath || path === blockedPath
          ? new Promise((resolve) => {
              resolvers.set(path, resolve);
            })
          : Promise.resolve(path),
    });
    await t.enable({ ...t.on, fileCloudRankEnabled: true });

    // Start in an eligible composer, take a screenshot (realpath pending), then leave the composer (wasEligible -> !eligible).
    t.events().focus(focus("draft", { bundleId: "com.tinyspeck.slackmacgap" }));
    t.events().clipboardScreenshot?.({
      type: "clipboard_screenshot",
      path: clipPath,
      changeCount: 9,
      bundleId: "com.apple.Terminal",
      appName: "Terminal",
      windowTitle: "build",
    });
    t.events().focus(
      focus("", { bundleId: "com.apple.finder", veto: "not_allowlisted", windowId: 88 })
    );
    resolvers.get(clipPath)!(clipPath);
    await t.clock.advanceTo(t.clock.now());

    // Switching into a chat window and asking about the screenshot shows it immediately via L0 (0 RTT).
    await type(
      t,
      focus("给你看看刚才的截图", { bundleId: "com.tencent.xinWeChat", windowId: 99 })
    );
    expect(t.shown).toHaveLength(1);
    expect(t.shown[0]!.fileName).toBe("clip-9.png");

    // Privacy/environment changes while realpath is pending still drop the admission.
    t.events().clipboardScreenshot?.({
      type: "clipboard_screenshot",
      path: blockedPath,
      changeCount: 10,
      bundleId: "com.apple.Terminal",
      appName: "Terminal",
      windowTitle: "build",
    });
    t.events().environment({ ...CALM, locked: true });
    resolvers.get(blockedPath)!(blockedPath);
    await t.clock.advanceTo(t.clock.now());
    expect(
      t.service.localPoolSnapshot.some((line) => line.includes("clip-10.png"))
    ).toBe(false);
  });

  it("rejects container-temp clipboard file URLs so screenshots admit once and blocked apps never leak", async () => {
    const containerTemp = `${HOME}/Library/Containers/com.tencent.xinWeChat/Data/Temp/shot.png`;
    const clipOk = "/var/folders/xx/comma-clip-shots-77/clip-11.png";
    const clipBlocked = "/var/folders/xx/comma-clip-shots-77/clip-12.png";
    const t = setup();
    await t.enable({ ...t.on, fileCloudRankEnabled: true });

    // Blocked app: clipboard_screenshot is rejected by screenshotBlocked and container-temp clipboard URL is rejected by hotFileRejection.
    t.events().clipboard({
      type: "clipboard",
      changeCount: 12,
      filePaths: [containerTemp],
    });
    t.events().clipboardScreenshot?.({
      type: "clipboard_screenshot",
      path: clipBlocked,
      changeCount: 12,
      bundleId: "com.apple.Passwords",
      appName: "Passwords",
      windowTitle: "Vault",
    });
    await t.clock.advanceTo(t.clock.now());
    expect(t.service.localPoolSnapshot).toEqual([]);

    // Normal app: same changeCount admits only the single screenshot candidate, not a duplicate clipboard_file_url.
    t.events().clipboard({
      type: "clipboard",
      changeCount: 13,
      filePaths: [containerTemp],
    });
    t.events().clipboardScreenshot?.({
      type: "clipboard_screenshot",
      path: clipOk,
      changeCount: 13,
      bundleId: "com.apple.Terminal",
      appName: "Terminal",
      windowTitle: "build",
    });
    await t.clock.advanceTo(t.clock.now());
    expect(t.service.localPoolSnapshot).toEqual([`${clipOk} screenshot T0`]);
  });

  it("emits deduplicated status-only diagnostic logs with zero user text, titles, paths, OCR, or URLs", async () => {
    const secretText = "sending you the screenshot for SECRET_DRAFT_BODY_991 please";
    const secretTitle = "CONFIDENTIAL_WINDOW_TITLE_882";
    const secretFile = "SECRET_REPORT_773.png";
    const secretPath = `/var/folders/xx/comma-clip-shots-77/${secretFile}`;
    const secretOcr = "PRIVATE_OCR_PAYLOAD_664";
    const secretOrigin = "https://secret-corp.example.com";
    const t = setup({
      fileDecide: async () => SURE,
      ocrText: () => secretOcr,
    });
    await t.enable({ ...t.on, fileCloudRankEnabled: true });

    // Admitted + blocked screenshot admissions emit status-only admit logs.
    t.events().clipboardScreenshot?.({
      type: "clipboard_screenshot",
      path: secretPath,
      changeCount: 1,
      bundleId: "com.apple.Passwords",
      appName: "Passwords",
      windowTitle: secretTitle,
    });
    t.events().clipboardScreenshot?.({
      type: "clipboard_screenshot",
      path: secretPath,
      changeCount: 2,
      bundleId: "com.apple.Terminal",
      appName: "Terminal",
      windowTitle: secretTitle,
    });
    await t.clock.advanceTo(t.clock.now());

    // Repeated keystrokes with the same (bundleId, role, veto, eligible) emit only one focus log.
    t.events().focus(
      focus("send", {
        bundleId: "com.tinyspeck.slackmacgap",
        title: secretTitle,
        pageOrigin: secretOrigin,
      })
    );
    await type(
      t,
      focus(secretText, {
        bundleId: "com.tinyspeck.slackmacgap",
        title: secretTitle,
        pageOrigin: secretOrigin,
      })
    );
    // Transitioning to a vetoed focus emits a second focus log.
    t.events().focus(
      focus("", {
        bundleId: "com.apple.finder",
        veto: "not_allowlisted",
        title: secretTitle,
      })
    );

    const focusLogs = t.diagLogs.filter((l) => l.event === "focus");
    const admitLogs = t.diagLogs.filter((l) => l.event === "admit");
    const evalLogs = t.diagLogs.filter((l) => l.event === "evaluate");
    expect(focusLogs).toHaveLength(2);
    expect(focusLogs[0]!.fields).toMatchObject({
      bundleId: "com.tinyspeck.slackmacgap",
      role: "AXTextArea",
      veto: null,
      eligible: true,
    });
    expect(focusLogs[1]!.fields).toMatchObject({
      bundleId: "com.apple.finder",
      veto: "not_allowlisted",
      eligible: false,
    });
    expect(
      admitLogs.some(
        (l) => l.fields.admitted === false && l.fields.reason === "privacy_blocked"
      )
    ).toBe(true);
    expect(
      admitLogs.some((l) => l.fields.admitted === true && l.fields.reason === "ok")
    ).toBe(true);
    expect(
      evalLogs.some(
        (l) => l.fields.decision === "show" && l.fields.viaOrReason === "T0-A"
      )
    ).toBe(true);

    const serialized = JSON.stringify(t.diagLogs);
    for (const sensitive of [
      secretText,
      secretTitle,
      secretFile,
      secretPath,
      secretOcr,
      secretOrigin,
    ]) {
      expect(serialized).not.toContain(sensitive);
    }
  });

  it("hides and accepts immediately on Apply post, restores after settle, and keeps changeCount synced for a second Apply", async () => {
    let pasteboardCount = 5;
    let currentFocus = focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”");
    const pasteExpectedCounts: number[] = [];
    const t = setup({
      onRequest: (message) => {
        if (message.type === "sample") return currentFocus;
        if (message.type === "paste_file") {
          pasteExpectedCounts.push(message.expectedChangeCount);
          if (message.expectedChangeCount !== pasteboardCount) {
            return {
              type: "paste_result",
              requestId: message.requestId,
              status: "rejected",
              reason: "clipboard_changed",
              snapshotId: null,
              writtenChangeCount: null,
              changeCount: pasteboardCount,
            };
          }
          pasteboardCount += 1;
          return {
            type: "paste_result",
            requestId: message.requestId,
            status: "posted",
            reason: null,
            snapshotId: `s-${pasteboardCount}`,
            writtenChangeCount: pasteboardCount,
            changeCount: pasteboardCount,
          };
        }
        if (message.type === "restore_clipboard") {
          pasteboardCount += 1;
          return {
            type: "restore_result",
            requestId: message.requestId,
            restored: true,
            changeCount: pasteboardCount,
          };
        }
        return null;
      },
    });
    const secondShot = `${HOME}/Desktop/Screenshot 2026-01-15 at 12.05.00.png`;
    await t.enable();
    await copied(t, secondShot, 4);
    await copied(t, SHOT, 5);
    await type(t, currentFocus);
    const first = t.shown[0]!;
    expect(first.actionMode).toBe("attach");

    // Click Apply: card hides immediately on paste_file "posted" (0 ms elapsed), before the 1.5 s settle window.
    t.act(first.cardId, "attach");
    await t.clock.advanceTo(t.clock.now());
    expect(t.host).toContain(`hide:${first.cardId}`);
    expect(t.sent.some((m) => m.type === "restore_clipboard")).toBe(false);

    // Mid-window typing / attachment insertion must not interfere with the pending clipboard restore.
    currentFocus = focus("发你 “Screenshot 2026-01-15 at 12.00.00.png” 好了");
    t.events().focus(currentFocus);
    for (let step = 0; step < 8; step++) await t.clock.advanceTo(t.clock.now() + 250);
    expect(t.sent.filter((m) => m.type === "restore_clipboard")).toHaveLength(1);
    expect(pasteboardCount).toBe(7);

    // Second Apply with NO external clipboard event uses the synced restored changeCount (7) and posts cleanly.
    currentFocus = focus("发你 “Screenshot 2026-01-15 at 12.05.00.png”");
    await type(t, currentFocus);
    const second = t.shown.at(-1)!;
    expect(second.fileName).toBe("Screenshot 2026-01-15 at 12.05.00.png");
    t.act(second.cardId, "attach");
    await t.clock.advanceTo(t.clock.now());
    expect(pasteExpectedCounts).toEqual([5, 7]);
    expect(t.host).toContain(`hide:${second.cardId}`);
    expect(t.host.some((entry) => entry.startsWith(`update:${second.cardId}`))).toBe(
      false
    );
  });

  it("syncs clipboard changeCount on empty internal-restore events without admitting files or re-evaluating", async () => {
    let pasteboardCount = 7;
    let decideCalls = 0;
    const pasteExpectedCounts: number[] = [];
    const currentFocus = focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”");
    const t = setup({
      fileDecide: async () => {
        decideCalls += 1;
        return { need_bp: 2_000, pick: "", top1_bp: 2_000, margin_bp: 0 };
      },
      onRequest: (message) => {
        if (message.type === "sample") return currentFocus;
        if (message.type === "paste_file") {
          pasteExpectedCounts.push(message.expectedChangeCount);
          if (message.expectedChangeCount !== pasteboardCount) {
            return {
              type: "paste_result",
              requestId: message.requestId,
              status: "rejected",
              reason: "clipboard_changed",
              snapshotId: null,
              writtenChangeCount: null,
              changeCount: pasteboardCount,
            };
          }
          pasteboardCount += 1;
          return {
            type: "paste_result",
            requestId: message.requestId,
            status: "posted",
            reason: null,
            snapshotId: `s-${pasteboardCount}`,
            writtenChangeCount: pasteboardCount,
            changeCount: pasteboardCount,
          };
        }
        return null;
      },
    });
    await t.enable({ ...t.on, fileCloudRankEnabled: true });
    await copied(t, SHOT, 5);
    await type(t, focus("发你看看"), STABLE_TEXT_CJK_MS);
    const admitsBefore = t.diagLogs.filter((l) => l.event === "admit").length;
    const decidesBefore = decideCalls;

    // Sensor reports internal fill-back clipboard restore via count-sync-only event (empty filePaths).
    t.events().clipboard({ type: "clipboard", changeCount: 7, filePaths: [] });
    await t.clock.advanceTo(t.clock.now() + STABLE_TEXT_CJK_MS);
    expect(t.diagLogs.filter((l) => l.event === "admit")).toHaveLength(admitsBefore);
    expect(decideCalls).toBe(decidesBefore);

    // Subsequent Apply uses synced changeCount 7 and succeeds without degrading to copy_or_drag.
    await type(t, currentFocus);
    const card = t.shown.at(-1)!;
    expect(card.actionMode).toBe("attach");
    t.act(card.cardId, "attach");
    await t.clock.advanceTo(t.clock.now());
    expect(pasteExpectedCounts).toEqual([7]);
    expect(t.host).toContain(`hide:${card.cardId}`);
    expect(t.host.some((entry) => entry.startsWith(`update:${card.cardId}`))).toBe(
      false
    );
  });

  it("re-evaluates on fresh T0 screenshot within 15 s of typing", async () => {
    let decideCalls = 0;
    const t = setup({
      fileDecide: async (request) => {
        decideCalls++;
        return request.candidates.length > 0 ? SURE : null;
      },
    });
    await t.enable();
    // User types first while pool is empty -> initial eval abstains.
    await type(t, focus("看看我刚截的图"));
    expect(t.shown).toHaveLength(0);
    expect(decideCalls).toBe(0);

    // 200 ms later a T0 screenshot arrives -> guarded re-evaluation shows card.
    await t.clock.advanceTo(t.clock.now() + 200);
    await copied(t, SHOT, 1);
    await t.clock.advanceTo(t.clock.now() + STABLE_TEXT_CJK_MS);
    expect(t.shown).toHaveLength(1);
    expect(t.shown[0]!.fileName).toBe("Screenshot 2026-01-15 at 12.00.00.png");
  });

  it("skips fresh T0 re-evaluation for stale drafts older than 15 s (without dismissal)", async () => {
    let decideCalls = 0;
    const t = setup({
      fileDecide: async (request) => {
        decideCalls++;
        return request.candidates.length > 0 ? SURE : null;
      },
    });
    await t.enable();
    await type(t, focus("看看我刚截的图"));
    expect(t.shown).toHaveLength(0);
    expect(decideCalls).toBe(0);

    // Draft ages past 15 s -> admitting a fresh T0 screenshot does not re-evaluate.
    await t.clock.advanceTo(t.clock.now() + 16_000);
    await copied(t, SHOT, 1);
    await t.clock.advanceTo(t.clock.now() + STABLE_TEXT_CJK_MS);
    expect(decideCalls).toBe(0);
    expect(t.shown).toHaveLength(0);
  });

  it("does not re-evaluate when an already-T0 file is re-observed via ax_document", async () => {
    let decideCalls = 0;
    const t = setup({
      fileDecide: async () => {
        decideCalls++;
        return { need_bp: 2_000, pick: "", top1_bp: 2_000, margin_bp: 0 };
      },
    });
    await t.enable({ ...t.on, fileCloudRankEnabled: true });
    await copied(t, SHOT, 1);
    await t.clock.advanceTo(t.clock.now() + 130_000);
    await type(t, focus("看看我刚截的图"), STABLE_TEXT_CJK_MS);
    expect(decideCalls).toBe(1);

    // Same file re-observed via ax_document (T1 source) on a subsequent focus frame -> no re-eval.
    const sameFocus = focus("看看我刚截的图");
    t.events().focus({
      ...sameFocus,
      window: { ...sameFocus.window!, documentPath: SHOT },
    });
    await t.clock.advanceTo(t.clock.now() + STABLE_TEXT_CJK_MS);
    expect(decideCalls).toBe(1);
  });

  it("does not re-show a second card on late evidence after the same draft moment already showed one", async () => {
    let decideCalls = 0;
    const t = setup({
      fileDecide: async () => {
        decideCalls++;
        return SURE;
      },
    });
    await t.enable({ ...t.on, fileCloudRankEnabled: true });
    await copied(t, SHOT, 1);
    await t.clock.advanceTo(t.clock.now() + 130_000);
    await type(t, focus("看看我刚截的图"), STABLE_TEXT_CJK_MS);
    expect(t.shown).toHaveLength(1);
    expect(decideCalls).toBe(1);

    // Card auto-hides on timeout (user did not edit text); fresh T0 within 15 s must not pop a second card.
    t.hostSays({ type: "closed", cardId: t.shown[0]!.cardId, reason: "timeout" });
    await t.clock.advanceTo(t.clock.now() + 200);
    await copied(t, `${HOME}/Desktop/Screenshot 2026-01-15 at 12.05.00.png`, 2);
    await t.clock.advanceTo(t.clock.now() + STABLE_TEXT_CJK_MS);
    expect(decideCalls).toBe(1);
    expect(t.shown).toHaveLength(1);
  });

  it("re-evaluates on fresh T0 evidence after a card is skipped or misses its shown receipt", async () => {
    let decideCalls = 0;
    const t = setup({
      autoShown: false,
      fileDecide: async () => {
        decideCalls++;
        return SURE;
      },
    });
    await t.enable({ ...t.on, fileCloudRankEnabled: true });
    await copied(t, SHOT, 1);
    await copied(t, `${HOME}/Desktop/Screenshot 2026-01-15 at 12.01.00.png`, 2);
    await type(t, focus("看看我刚截的图"), STABLE_TEXT_CJK_MS);
    expect(t.shown).toHaveLength(1);
    expect(decideCalls).toBe(1);

    // CardHost skips the card (occluded) before any shown receipt -> moment was not shown.
    t.hostSays({ type: "skipped", cardId: t.shown[0]!.cardId, reason: "occluded" });
    await t.clock.advanceTo(t.clock.now() + 200);
    await copied(t, `${HOME}/Desktop/Screenshot 2026-01-15 at 12.05.00.png`, 3);
    await t.clock.advanceTo(t.clock.now() + STABLE_TEXT_CJK_MS);
    expect(decideCalls).toBe(2);
    expect(t.shown).toHaveLength(2);

    // Second card misses its shown receipt (no_receipt timeout) -> still allowed to re-evaluate.
    await t.clock.advanceTo(t.clock.now() + SHOWN_RECEIPT_TIMEOUT_MS + 1);
    await copied(t, `${HOME}/Desktop/Screenshot 2026-01-15 at 12.06.00.png`, 4);
    await t.clock.advanceTo(t.clock.now() + STABLE_TEXT_CJK_MS);
    expect(decideCalls).toBe(3);
    expect(t.shown).toHaveLength(3);

    // Once a shown receipt arrives and the card closes, fresh T0 for the same moment must not re-show.
    t.hostSays({ type: "shown", cardId: t.shown[2]!.cardId });
    t.hostSays({ type: "closed", cardId: t.shown[2]!.cardId, reason: "timeout" });
    await t.clock.advanceTo(t.clock.now() + 200);
    await copied(t, `${HOME}/Desktop/Screenshot 2026-01-15 at 12.07.00.png`, 5);
    await t.clock.advanceTo(t.clock.now() + STABLE_TEXT_CJK_MS);
    expect(decideCalls).toBe(3);
    expect(t.shown).toHaveLength(3);
  });

  it("re-evaluates when late Vision OCR context arrives for a recent draft", async () => {
    const t = setup({
      fileDecide: async (request) => {
        const hasOcr = request.candidates.some((c) => c.context?.includes("季度营收"));
        return hasOcr
          ? SURE
          : { need_bp: 2_000, pick: "", top1_bp: 2_000, margin_bp: 0 };
      },
    });
    await t.enable({ ...t.on, fileCloudRankEnabled: true });
    await copied(t, `${HOME}/Downloads/other.pdf`, 9);
    t.events().clipboardScreenshot?.({
      type: "clipboard_screenshot",
      path: "/var/folders/xx/comma-clip-shots-77/clip-1.png",
      changeCount: 1,
      bundleId: "com.apple.Terminal",
      appName: "Terminal",
      windowTitle: "report",
    });
    await Promise.resolve();
    await Promise.resolve();
    await Promise.resolve();
    await type(t, focus("发你刚截的营收表"), STABLE_TEXT_CJK_MS);
    expect(t.shown).toHaveLength(0);

    // OCR arrives after the initial evaluation abstained -> updates context and triggers re-eval.
    const ocrReq = t.ocrCalls[0]!;
    expect(ocrReq).toBeDefined();
    t.hostSays({
      type: "ocrResult",
      requestId: ocrReq.requestId,
      text: "季度营收 Q3 报表",
    });
    await t.clock.advanceTo(t.clock.now() + STABLE_TEXT_CJK_MS);
    expect(t.shown).toHaveLength(1);
    expect(t.shown[0]!.fileName).toBe("clip-1.png");
  });

  it("rescues OCR arriving during an in-flight T1 evaluation and skips re-eval if first round showed or draft changed", async () => {
    // Case 1: OCR arrives while first T1 eval (without OCR context) is in flight -> first eval abstains -> re-evaluates once with OCR context and shows card.
    let resolveFirst!: (v: typeof SURE) => void;
    let calls = 0;
    const t = setup({
      fileDecide: (req) => {
        calls += 1;
        if (calls === 1) {
          return new Promise((r) => {
            resolveFirst = r;
          });
        }
        return Promise.resolve(
          req.candidates.some((c) => c.context?.includes("季度营收"))
            ? SURE
            : { need_bp: 2_000, pick: "", top1_bp: 2_000, margin_bp: 0 }
        );
      },
    });
    await t.enable({ ...t.on, fileCloudRankEnabled: true });
    await copied(t, `${HOME}/Downloads/other.pdf`, 9);
    t.events().clipboardScreenshot?.({
      type: "clipboard_screenshot",
      path: "/var/folders/xx/comma-clip-shots-77/clip-2.png",
      changeCount: 1,
      bundleId: "com.apple.Terminal",
      appName: "Terminal",
      windowTitle: "report",
    });
    await Promise.resolve();
    await Promise.resolve();
    await Promise.resolve();
    await type(t, focus("发你刚截的营收表"), STABLE_TEXT_CJK_MS);
    expect(calls).toBe(1);
    expect(t.shown).toHaveLength(0);

    // OCR lands while first T1 evaluation is still in flight.
    const ocrReq = t.ocrCalls[0]!;
    expect(ocrReq).toBeDefined();
    t.hostSays({
      type: "ocrResult",
      requestId: ocrReq.requestId,
      text: "季度营收 Q4 报表",
    });
    // First T1 finishes with abstain -> should schedule one re-evaluation with OCR context.
    resolveFirst({ need_bp: 2_000, pick: "", top1_bp: 2_000, margin_bp: 0 });
    await t.clock.advanceTo(t.clock.now());
    await t.clock.advanceTo(t.clock.now() + STABLE_TEXT_CJK_MS);
    await t.clock.advanceTo(t.clock.now());
    expect(calls).toBe(2);
    expect(t.shown).toHaveLength(1);
    expect(t.shown[0]!.fileName).toBe("clip-2.png");

    // Case 2: First eval already showed a card -> no extra re-evaluation.
    let resolveShown!: (v: typeof SURE) => void;
    let calls2 = 0;
    const t2 = setup({
      fileDecide: () => {
        calls2 += 1;
        return new Promise((r) => {
          resolveShown = r;
        });
      },
    });
    await t2.enable({ ...t2.on, fileCloudRankEnabled: true });
    await copied(t2, `${HOME}/Downloads/other.pdf`, 9);
    t2.events().clipboardScreenshot?.({
      type: "clipboard_screenshot",
      path: "/var/folders/xx/comma-clip-shots-77/clip-3.png",
      changeCount: 1,
      bundleId: "com.apple.Terminal",
      appName: "Terminal",
      windowTitle: "report",
    });
    await Promise.resolve();
    await Promise.resolve();
    await Promise.resolve();
    await type(t2, focus("发你刚截的营收表"), STABLE_TEXT_CJK_MS);
    t2.hostSays({
      type: "ocrResult",
      requestId: t2.ocrCalls[0]!.requestId,
      text: "季度营收 Q4 报表",
    });
    resolveShown(SURE);
    await t2.clock.advanceTo(t2.clock.now());
    await t2.clock.advanceTo(t2.clock.now() + STABLE_TEXT_CJK_MS);
    await t2.clock.advanceTo(t2.clock.now());
    expect(calls2).toBe(1);
    expect(t2.shown).toHaveLength(1);

    // Case 3: Draft changes before first eval finishes -> pending OCR re-eval is dropped for the old draft.
    let resolveDraftChanged!: (v: typeof SURE) => void;
    let calls3 = 0;
    const t3 = setup({
      fileDecide: () => {
        calls3 += 1;
        if (calls3 === 1) {
          return new Promise((r) => {
            resolveDraftChanged = r;
          });
        }
        return Promise.resolve({
          need_bp: 2_000,
          pick: "",
          top1_bp: 2_000,
          margin_bp: 0,
        });
      },
    });
    await t3.enable({ ...t3.on, fileCloudRankEnabled: true });
    await copied(t3, `${HOME}/Downloads/other.pdf`, 9);
    t3.events().clipboardScreenshot?.({
      type: "clipboard_screenshot",
      path: "/var/folders/xx/comma-clip-shots-77/clip-4.png",
      changeCount: 1,
      bundleId: "com.apple.Terminal",
      appName: "Terminal",
      windowTitle: "report",
    });
    await Promise.resolve();
    await Promise.resolve();
    await Promise.resolve();
    await type(t3, focus("发你刚截的营收表"), STABLE_TEXT_CJK_MS);
    t3.hostSays({
      type: "ocrResult",
      requestId: t3.ocrCalls[0]!.requestId,
      text: "季度营收 Q4 报表",
    });
    // User clears the draft before first eval resolves -> pending OCR re-eval is dropped for the old draft.
    t3.events().focus(focus(""));
    resolveDraftChanged({ need_bp: 2_000, pick: "", top1_bp: 2_000, margin_bp: 0 });
    await t3.clock.advanceTo(t3.clock.now());
    await t3.clock.advanceTo(t3.clock.now() + STABLE_TEXT_CJK_MS);
    await t3.clock.advanceTo(t3.clock.now());
    expect(calls3).toBe(1);
    expect(t3.shown).toHaveLength(0);
  });

  it("caps thumbnail wait at remaining T1 budget (falling back to null) and keeps thumbnail when budget permits", async () => {
    // Case 1: T1 returns at T1_BUDGET_MS - 50 and thumbnail takes 100 ms -> dispatches at +50 ms (4500 ms) with null thumbnail.
    const tTight = setup({
      fileDecide: async () => {
        await new Promise<void>((resolve) =>
          tTight.clock.setTimer(T1_BUDGET_MS - 50, resolve)
        );
        return SURE;
      },
      thumbnail: async () => {
        await new Promise<void>((resolve) => tTight.clock.setTimer(100, resolve));
        return "thumb-base64";
      },
    });
    await tTight.enable();
    await copied(tTight, SHOT, 1);
    await tTight.clock.advanceTo(tTight.clock.now() + 130_000);
    tTight.events().focus(focus("看看我刚截的图"));
    await tTight.clock.advanceTo(tTight.clock.now() + STABLE_TEXT_CJK_MS);
    await tTight.clock.advanceTo(tTight.clock.now() + T1_BUDGET_MS - 50);
    await tTight.clock.advanceTo(tTight.clock.now() + 50);
    expect(tTight.shown).toHaveLength(1);
    expect(tTight.shown[0]!.thumbnailPngBase64).toBeNull();

    // Case 2: Card shows at 0 ms with thumbnailPngBase64: null and receives updateThumbnail asynchronously after 100 ms.
    const tRoomy = setup({
      fileDecide: async () => {
        await new Promise<void>((resolve) =>
          tRoomy.clock.setTimer(T1_BUDGET_MS - 500, resolve)
        );
        return SURE;
      },
      thumbnail: async () => {
        await new Promise<void>((resolve) => tRoomy.clock.setTimer(100, resolve));
        return "thumb-base64";
      },
    });
    await tRoomy.enable();
    await copied(tRoomy, SHOT, 1);
    await tRoomy.clock.advanceTo(tRoomy.clock.now() + 130_000);
    tRoomy.events().focus(focus("看看我刚截的图"));
    await tRoomy.clock.advanceTo(tRoomy.clock.now() + 250);
    await tRoomy.clock.advanceTo(tRoomy.clock.now() + T1_BUDGET_MS - 500);
    expect(tRoomy.shown).toHaveLength(1);
    expect(tRoomy.shown[0]!.thumbnailPngBase64).toBeNull();
    expect(tRoomy.thumbnailUpdates).toEqual([]);
    await tRoomy.clock.advanceTo(tRoomy.clock.now() + 100);
    expect(tRoomy.thumbnailUpdates).toEqual([
      { cardId: tRoomy.shown[0]!.cardId, png: "thumb-base64" },
    ]);
  });

  it("logs hard_refusal in eval diagnostics when a draft contains a refusal", async () => {
    const t = setup();
    await t.enable();
    await type(t, focus("严禁发送这个文件"), STABLE_TEXT_CJK_MS);
    const evalLogs = t.diagLogs.filter((l) => l.event === "evaluate");
    expect(
      evalLogs.some(
        (l) =>
          l.fields.decision === "abstain" && l.fields.viaOrReason === "hard_refusal"
      )
    ).toBe(true);
    const state = await t.service.state();
    expect(state.diagnostics?.lastEvalDecision).toBe("abstain");
    expect(state.diagnostics?.lastEvalReason).toBe("hard_refusal");
  });

  it("pauses on Chinese IME composing for the same target without hiding card or killing in-flight T1, and hides on window switch or privacy veto", async () => {
    let resolveT1!: (v: typeof SURE) => void;
    let t1Aborted = false;
    const t = setup({
      fileDecide: async (_req, signal) => {
        signal.addEventListener("abort", () => {
          t1Aborted = true;
        });
        return new Promise((resolve) => {
          resolveT1 = resolve;
        });
      },
    });
    await t.enable({ ...t.on, fileCloudRankEnabled: true });
    await copied(t, SHOT, 1);
    await t.clock.advanceTo(t.clock.now() + 130_000);

    // 1. Chrome AXTextArea: start T1 in flight, then send continuous IME composing frames.
    const chromeOpts = { bundleId: "com.google.Chrome", appName: "Chrome", cjk: true };
    t.events().focus(focus("看看我刚截的图", chromeOpts));
    await t.clock.advanceTo(t.clock.now() + STABLE_TEXT_CJK_MS);
    expect(t.decideCalls).toHaveLength(1);
    const imeFrame = focus("", {
      ...chromeOpts,
      veto: "ime_composing",
      markedTextLength: 3,
    });
    t.events().focus(imeFrame);
    t.events().focus({
      ...imeFrame,
      element: { ...imeFrame.element!, markedTextLength: 5 },
    });
    expect(t1Aborted).toBe(false);

    // T1 finishes while IME is still composing: deferred, not shown over candidate window.
    resolveT1(SURE);
    await t.clock.advanceTo(t.clock.now());
    expect(t.shown).toHaveLength(0);

    // Ending IME on the same instance with unchanged text + full debounce commits deferred card with 0 duplicate T1 calls.
    t.events().focus(focus("看看我刚截的图", chromeOpts));
    await t.clock.advanceTo(t.clock.now() + STABLE_TEXT_CJK_MS);
    expect(t.shown).toHaveLength(1);
    expect(t.decideCalls).toHaveLength(1);

    // Re-entering IME on Chrome AXTextArea keeps card alive; copy is blocked, drag_started does not hide, drag_completed is accepted.
    t.events().focus(imeFrame);
    expect(t.host.filter((h) => h.startsWith("hide:"))).toHaveLength(0);
    t.act(t.shown[0]!.cardId, "copy");
    expect(t.host.filter((h) => h.startsWith("hide:"))).toHaveLength(0);
    t.act(t.shown[0]!.cardId, "drag_started");
    expect(t.host.filter((h) => h.startsWith("hide:"))).toHaveLength(0);
    t.act(t.shown[0]!.cardId, "drag_completed");
    expect(t.host.filter((h) => h.startsWith("hide:"))).toHaveLength(1);

    // Fresh evidence during IME after shownMoment already showed must NOT re-trigger on IME cancel.
    t.events().focus(imeFrame);
    await copied(t, `${HOME}/Desktop/Screenshot 2026-01-15 at 12.01.00.png`, 2);
    t.events().focus(focus("看看我刚截的图", chromeOpts));
    await t.clock.advanceTo(t.clock.now() + STABLE_TEXT_CJK_MS);
    expect(t.decideCalls).toHaveLength(1);

    // Re-entering IME after cancel, then committing new text discards old state and runs a fresh evaluation.
    await t.clock.advanceTo(t.clock.now() + 130_000);
    t.events().focus(imeFrame);
    t.events().focus(focus("把刚才那张图发给你", chromeOpts));
    await t.clock.advanceTo(t.clock.now() + STABLE_TEXT_CJK_MS);
    expect(t.decideCalls).toHaveLength(2);
    resolveT1(SURE);
    await t.clock.advanceTo(t.clock.now());
    expect(t.shown).toHaveLength(2);

    // Screen share while card is visible in IME hides card and clears IME state cleanly.
    t.events().focus(imeFrame);
    t.events().environment({ ...CALM, screenSharing: true });
    expect(t.host.filter((h) => h.startsWith("hide:"))).toHaveLength(2);

    // Fresh evidence during IME past 15s (16s) must NOT re-trigger on IME cancel.
    const tStale = setup({ fileDecide: async () => null });
    await tStale.enable({ ...tStale.on, fileCloudRankEnabled: true });
    await type(tStale, focus("看看我刚截的图", chromeOpts), STABLE_TEXT_CJK_MS);
    await tStale.clock.advanceTo(tStale.clock.now() + 16_000);
    tStale.events().focus(imeFrame);
    await copied(tStale, SHOT, 3);
    tStale.events().focus(focus("看看我刚截的图", chromeOpts));
    await tStale.clock.advanceTo(tStale.clock.now() + STABLE_TEXT_CJK_MS);
    expect(tStale.decideCalls).toHaveLength(0);

    // R3-BB1: Slack resolves mid-debounce (50ms) and post-debounce (500ms) -> 1 anchored file-decide, 1 card each.
    for (const resolveAfterMs of [50, 500]) {
      let resolveSlack!: (v: typeof VISIBLE) => void;
      const tSlack = await withDiscussion(
        async () => SURE,
        () =>
          new Promise((r) => {
            resolveSlack = r;
          })
      );
      const url =
        "https://app.slack.com/client/T123456/C123456/thread/C123456-1700000000.000100";
      const base = focus("就先这么办吧", chromeOpts);
      tSlack.events().focus({ ...base, window: { ...base.window!, anchorUrl: url } });
      await tSlack.clock.advanceTo(tSlack.clock.now() + resolveAfterMs);
      resolveSlack(VISIBLE);
      await tSlack.clock.advanceTo(tSlack.clock.now());
      await tSlack.clock.advanceTo(tSlack.clock.now() + STABLE_TEXT_CJK_MS + 50);
      expect(tSlack.decideCalls).toHaveLength(1);
      expect(tSlack.decideCalls[0]!.anchor?.type).toBe("slack");
      expect(tSlack.shown).toHaveLength(1);
    }

    // R3-BB2: shown card -> IME -> Slack resolves -> 10s closed(timeout) -> cancel IME -> no second file-decide.
    let resolveR3!: (v: typeof VISIBLE) => void;
    const tR3 = setup({
      fileDecide: async () => SURE,
      resolveSlack: () =>
        new Promise((r) => {
          resolveR3 = r;
        }),
    });
    await tR3.enable({ ...tR3.on, fileCloudRankEnabled: true });
    await copied(tR3, SHOT, 1);
    await tR3.clock.advanceTo(tR3.clock.now() + 130_000);
    const urlR3 =
      "https://app.slack.com/client/T123456/C123456/thread/C123456-1700000000.000100";
    const fR3 = focus("看看我刚截的图", chromeOpts);
    const fR3Slack = { ...fR3, window: { ...fR3.window!, anchorUrl: urlR3 } };
    await type(tR3, fR3Slack, STABLE_TEXT_CJK_MS);
    expect(tR3.decideCalls).toHaveLength(1);
    expect(tR3.shown).toHaveLength(1);
    const fR3Ime = focus("", {
      ...chromeOpts,
      veto: "ime_composing",
      markedTextLength: 2,
    });
    tR3.events().focus({ ...fR3Ime, window: { ...fR3Ime.window!, anchorUrl: urlR3 } });
    resolveR3(VISIBLE);
    await tR3.clock.advanceTo(tR3.clock.now() + 10_000);
    tR3.hostSays({ type: "closed", cardId: tR3.shown[0]!.cardId, reason: "timeout" });
    tR3.events().focus(fR3Slack);
    await tR3.clock.advanceTo(tR3.clock.now() + STABLE_TEXT_CJK_MS);
    expect(tR3.decideCalls).toHaveLength(1);
    expect(tR3.shown).toHaveLength(1);
  });

  it("decouples Slack web thread resolution from local T0-A matching, keeps identity stable when Slack resolves during IME, and isolates unresolved threads A->B", async () => {
    const observedUrls: (string | null)[] = [];
    const anchorObserver = {
      acceptsAnchors: true,
      focus: (obs: { url: string | null }) => observedUrls.push(obs.url),
      clipboard: () => undefined,
      privacyVeto: () => undefined,
      sensorRunning: () => undefined,
    };
    const slackA =
      "https://app.slack.com/client/T123456/C123456/thread/C123456-1700000000.000100";
    const slackB =
      "https://app.slack.com/client/T123456/C123456/thread/C123456-1700000000.000200";
    const slackFocus = (url: string, extra: Parameters<typeof focus>[1] = {}) => {
      const f = focus(`发你 "${SHOT.split("/").pop()}"`, {
        bundleId: "com.google.Chrome",
        appName: "Chrome",
        ...extra,
      });
      return { ...f, window: { ...f.window!, anchorUrl: url } };
    };

    // Pending lookup: T0-A triggers locally, T/R receives url: null; resolving Slack during IME keeps card & IME intact; A->B hides A's card.
    let resolveSlackFn!: (v: { team: string; host: string; channel: string }) => void;
    const tPending = setup({
      resolveSlack: () =>
        new Promise((resolve) => {
          resolveSlackFn = resolve;
        }),
    });
    tPending.service.setAnchorObserver(anchorObserver);
    await withScreenshot(tPending);
    await type(tPending, slackFocus(slackA));
    expect(tPending.shown).toHaveLength(1);
    expect(observedUrls.at(-1)).toBeNull();
    // Enter IME on thread A, then resolve Slack A: card must stay alive (same stable trackerKey).
    tPending
      .events()
      .focus(slackFocus(slackA, { veto: "ime_composing", markedTextLength: 2 }));
    resolveSlackFn({ team: "T123456", host: "acme", channel: "C123456" });
    await tPending.clock.advanceTo(tPending.clock.now());
    expect(tPending.host.filter((h) => h.startsWith("hide:"))).toHaveLength(0);
    // Switching to thread B in same window hides A's card.
    tPending.events().focus(slackFocus(slackB));
    expect(tPending.host.filter((h) => h.startsWith("hide:"))).toHaveLength(1);

    // Denied lookup and missing resolver also allow local T0-A.
    const tDenied = setup({ resolveSlack: async () => "denied" as const });
    await withScreenshot(tDenied);
    await type(tDenied, slackFocus(slackA));
    expect(tDenied.shown).toHaveLength(1);

    const tNoResolver = setup({ resolveSlack: undefined });
    await withScreenshot(tNoResolver);
    await type(tNoResolver, slackFocus(slackA));
    expect(tNoResolver.shown).toHaveLength(1);
  });

  it("counts t1_shown only on unoccluded shown receipt, records host_skipped, allowlists skipped_reason without PII, and handles ok:true with skipped_reason:null", async () => {
    // 1. host_skipped does not increment t1_shown
    const tSkip = setup({ fileDecide: async () => SURE, autoShown: false });
    await tSkip.enable({ ...tSkip.on, fileCloudRankEnabled: true });
    await copied(tSkip, SHOT, 1);
    await tSkip.clock.advanceTo(tSkip.clock.now() + 130_000);
    await type(tSkip, focus("看看我刚截的图"), STABLE_TEXT_CJK_MS);
    expect(tSkip.shown).toHaveLength(1);
    expect(tSkip.service.telemetry.funnelSnapshot()).toMatchObject({
      t1_selected: 1,
      t1_shown: 0,
      host_skipped: 0,
    });
    tSkip.hostSays({
      type: "skipped",
      cardId: tSkip.shown[0]!.cardId,
      reason: "occluded",
    });
    expect(tSkip.service.telemetry.funnelSnapshot()).toMatchObject({
      t1_selected: 1,
      t1_shown: 0,
      host_skipped: 1,
    });

    // 2. no_receipt counts host_skipped and leaves t1_shown at 0
    const tReceipt = setup({ fileDecide: async () => SURE, autoShown: false });
    await tReceipt.enable({ ...tReceipt.on, fileCloudRankEnabled: true });
    await copied(tReceipt, SHOT, 1);
    await tReceipt.clock.advanceTo(tReceipt.clock.now() + 130_000);
    await type(tReceipt, focus("看看我刚截的图"), STABLE_TEXT_CJK_MS);
    await tReceipt.clock.advanceTo(tReceipt.clock.now() + 2_000);
    expect(tReceipt.service.telemetry.funnelSnapshot()).toMatchObject({
      t1_selected: 1,
      t1_shown: 0,
      host_skipped: 1,
    });

    // 3. Server { ok: false, skipped_reason } preserves allowlisted code and maps non-allowlisted digits to unknown
    const tServerSkip = setup({
      fileDecide: async () => ({
        ok: false as const,
        skipped_reason: "budget_exhausted",
      }),
    });
    await tServerSkip.enable({ ...tServerSkip.on, fileCloudRankEnabled: true });
    await copied(tServerSkip, SHOT, 1);
    await tServerSkip.clock.advanceTo(tServerSkip.clock.now() + 130_000);
    await type(tServerSkip, focus("看看我刚截的图"), STABLE_TEXT_CJK_MS);
    expect(tServerSkip.service.telemetry.funnelSnapshot()).toMatchObject({
      t1_skipped: 1,
      t1_no_answer: 0,
      t1_shown: 0,
    });
    expect((await tServerSkip.service.state()).diagnostics?.lastEvalReason).toBe(
      "t1_skipped:budget_exhausted"
    );

    const tDigits = setup({
      fileDecide: async () => ({
        ok: false as const,
        skipped_reason: "2025550142",
      }),
    });
    await tDigits.enable({ ...tDigits.on, fileCloudRankEnabled: true });
    await copied(tDigits, SHOT, 1);
    await tDigits.clock.advanceTo(tDigits.clock.now() + 130_000);
    await type(tDigits, focus("看看我刚截的图"), STABLE_TEXT_CJK_MS);
    expect((await tDigits.service.state()).diagnostics?.lastEvalReason).toBe(
      "t1_skipped:unknown"
    );

    // 4. { ok: true, ..., skipped_reason: null } is treated as a normal ranking answer, not a skip
    const tOkWithNullSkip = setup({
      fileDecide: async () =>
        ({ ...SURE, ok: true as const, skipped_reason: null }) as never,
    });
    await tOkWithNullSkip.enable({ ...tOkWithNullSkip.on, fileCloudRankEnabled: true });
    await copied(tOkWithNullSkip, SHOT, 1);
    await tOkWithNullSkip.clock.advanceTo(tOkWithNullSkip.clock.now() + 130_000);
    await type(tOkWithNullSkip, focus("看看我刚截的图"), STABLE_TEXT_CJK_MS);
    expect(tOkWithNullSkip.shown).toHaveLength(1);
    expect(tOkWithNullSkip.service.telemetry.funnelSnapshot().t1_shown).toBe(1);
  });

  it("revokes fresh-evidence eligibility on policy invalidation or focusMoved, and queues Slack-resolved reeval behind in-flight unanchored T1 after IME cancel", async () => {
    // R4-BB1a: browserPage(THREAD) -> no_evidence -> block Chrome in settings -> copy screenshot -> 0 requests, 0 cards
    const tBlocked = setup({ fileDecide: async () => SURE });
    await tBlocked.enable({ ...tBlocked.on, fileCloudRankEnabled: true });
    await type(tBlocked, browserPage(THREAD), 500);
    expect(tBlocked.decideCalls).toHaveLength(0);
    await tBlocked.service.applySettings({
      ...tBlocked.on,
      fileCloudRankEnabled: true,
      blockedAppBundleIds: ["com.google.Chrome"],
    });
    await copied(tBlocked, SHOT, 1);
    await tBlocked.clock.advanceTo(tBlocked.clock.now() + 500);
    expect(tBlocked.decideCalls).toHaveLength(0);
    expect(tBlocked.shown).toHaveLength(0);

    // R4-BB1b: browserPage(THREAD) -> no_evidence -> focusMoved(2) -> copy screenshot -> 0 requests, 0 cards
    const tMoved = setup({ fileDecide: async () => SURE });
    await tMoved.enable({ ...tMoved.on, fileCloudRankEnabled: true });
    await type(tMoved, browserPage(THREAD), 500);
    expect(tMoved.decideCalls).toHaveLength(0);
    tMoved.events().focusMoved?.({ type: "focus_moved", focusChangeEpoch: 2 });
    await copied(tMoved, SHOT, 1);
    await tMoved.clock.advanceTo(tMoved.clock.now() + 500);
    expect(tMoved.decideCalls).toHaveLength(0);
    expect(tMoved.shown).toHaveLength(0);

    // R4-BB1c: Chrome editable composer in IME -> block Chrome -> copy screenshot & cancel IME -> 0 requests
    const chromeOpts = { bundleId: "com.google.Chrome", appName: "Chrome" };
    const tBlockedIme = setup({ fileDecide: async () => SURE });
    await tBlockedIme.enable({ ...tBlockedIme.on, fileCloudRankEnabled: true });
    tBlockedIme.events().focus(focus("看看我刚截的图", chromeOpts));
    tBlockedIme
      .events()
      .focus(focus("", { ...chromeOpts, veto: "ime_composing", markedTextLength: 2 }));
    await tBlockedIme.service.applySettings({
      ...tBlockedIme.on,
      fileCloudRankEnabled: true,
      blockedAppBundleIds: ["com.google.Chrome"],
    });
    await copied(tBlockedIme, SHOT, 1);
    await tBlockedIme.clock.advanceTo(tBlockedIme.clock.now() + 500);
    expect(tBlockedIme.decideCalls).toHaveLength(0);
    expect(tBlockedIme.shown).toHaveLength(0);
    tBlockedIme.events().focus(focus("看看我刚截的图", chromeOpts));
    await tBlockedIme.clock.advanceTo(tBlockedIme.clock.now() + STABLE_TEXT_CJK_MS);
    expect(tBlockedIme.decideCalls).toHaveLength(0);
    expect(tBlockedIme.shown).toHaveLength(0);

    // R4-BB2: pending Chrome Slack unanchored T1 in flight -> IME -> Slack resolves -> cancel IME (10ms) ->
    // first T1 returns low-score none (20ms) -> 2nd anchored file-decide fires and shows 1 card.
    let resolveSlack!: (v: { team: string; host: string; channel: string }) => void;
    let resolveFirstT1!: (v: {
      need_bp: number;
      pick: string;
      top1_bp: number;
      margin_bp: number;
    }) => void;
    let decideCount = 0;
    const tQueue = setup({
      resolveSlack: () =>
        new Promise((resolve) => {
          resolveSlack = resolve;
        }),
      fileDecide: async () => {
        decideCount++;
        if (decideCount === 1)
          return new Promise((resolve) => {
            resolveFirstT1 = resolve;
          });
        return SURE;
      },
    });
    await tQueue.enable({ ...tQueue.on, fileCloudRankEnabled: true });
    await copied(tQueue, SHOT, 1);
    await tQueue.clock.advanceTo(tQueue.clock.now() + 130_000);
    const slackUrl =
      "https://app.slack.com/client/T123456/C123456/thread/C123456-1700000000.000100";
    const fBase = focus("看看我刚截的图", chromeOpts);
    const fSlack = { ...fBase, window: { ...fBase.window!, anchorUrl: slackUrl } };
    tQueue.events().focus(fSlack);
    await tQueue.clock.advanceTo(tQueue.clock.now() + STABLE_TEXT_CJK_MS);
    expect(tQueue.decideCalls).toHaveLength(1);
    expect(tQueue.decideCalls[0]!.anchor).toBeUndefined();
    const fIme = focus("", {
      ...chromeOpts,
      veto: "ime_composing",
      markedTextLength: 2,
    });
    tQueue
      .events()
      .focus({ ...fIme, window: { ...fIme.window!, anchorUrl: slackUrl } });
    resolveSlack(VISIBLE);
    await tQueue.clock.advanceTo(tQueue.clock.now() + 10);
    // Cancel IME back to original text while first unanchored T1 is still in flight
    tQueue.events().focus(fSlack);
    await tQueue.clock.advanceTo(tQueue.clock.now() + 20);
    // First unanchored T1 returns low score -> queued reeval fires 2nd anchored T1
    resolveFirstT1({ need_bp: 1000, pick: "none", top1_bp: 1000, margin_bp: 0 });
    await tQueue.clock.advanceTo(tQueue.clock.now());
    await tQueue.clock.advanceTo(tQueue.clock.now() + STABLE_TEXT_CJK_MS);
    expect(tQueue.decideCalls).toHaveLength(2);
    expect(tQueue.decideCalls[1]!.anchor).toBeDefined();
    expect(tQueue.shown).toHaveLength(1);
  });

  it("keeps unnamed L0 and T1 cards and in-flight T1 alive on benign appends, withdraws on clause/refusal/filename, backfills thumbnail async, and prewarms on demand", async () => {
    // 1. Prewarm only on fresh T0 or send/file cue; never when idle, paused, locked, or private window.
    const pw = setup();
    await pw.enable();
    expect(pw.prewarms()).toBe(0);
    pw.events().focus(focus("发你截图", { title: "Private Browsing" }));
    expect(pw.prewarms()).toBe(0);
    pw.events().focus(focus("hello world"));
    expect(pw.prewarms()).toBe(0);
    pw.events().focus(focus("发你这个"));
    expect(pw.prewarms()).toBe(1);
    await copied(pw, SHOT, 10);
    expect(pw.prewarms()).toBe(2);

    // 2. Unnamed L0 card stays on benign append, hides immediately on clause break, refusal, new filename, or media conflict.
    const l0 = setup();
    await l0.enable();
    await copied(l0, SHOT, 1);
    await type(l0, focus("发你截图"));
    expect(l0.shown).toHaveLength(1);
    const l0Id = l0.shown[0]!.cardId;
    l0.events().focus(focus("发你截图看看"));
    expect(l0.host).not.toContain(`hide:${l0Id}:immediate`);
    l0.events().focus(focus("发你截图看看 report.pdf"));
    expect(l0.host.at(-1)).toBe(`hide:${l0Id}:immediate`);

    // 2b. Unnamed L0 screenshot card hides on benign append introducing a non-image doc noun ("看看这个" -> "看看这个的合同"),
    //     and an in-flight L0 screenshot verify blocks commit when that append arrives before verify finishes.
    type WatchArgs = Parameters<NonNullable<ProactivityServiceDeps["watchFiles"]>>;
    let fireL0c!: WatchArgs[0];
    let stampL0c!: WatchArgs[1];
    const l0c = setup({
      watchFiles: (onFile, stamp) => {
        fireL0c = onFile;
        stampL0c = stamp;
        return () => undefined;
      },
    });
    await l0c.enable();
    fireL0c(SHOT, "screenshot", stampL0c());
    await type(l0c, focus("给你看这个文件"));
    expect(l0c.shown).toHaveLength(1);
    l0c.events().focus(focus("给你看这个文件的合同"));
    expect(l0c.host.at(-1)).toBe(`hide:${l0c.shown[0]!.cardId}:immediate`);

    // R6: generic EN "I'll send the file" on PNG hides immediately on benign append " as a PDF" / " (PDF)".
    for (const suffix of [" as a PDF", " (PDF)"]) {
      const r6 = setup();
      await r6.enable();
      await copied(r6, SHOT, 1);
      await type(r6, focus("I'll send the file"));
      expect(r6.shown).toHaveLength(1);
      r6.events().focus(focus(`I'll send the file${suffix}`));
      expect(r6.host.at(-1)).toBe(`hide:${r6.shown[0]!.cardId}:immediate`);
    }

    let fireL0f!: WatchArgs[0];
    let stampL0f!: WatchArgs[1];
    let resolveStat!: (
      v: Awaited<ReturnType<ProactivityServiceDeps["statProbe"]>>
    ) => void;
    const l0f = setup({
      watchFiles: (onFile, stamp) => {
        fireL0f = onFile;
        stampL0f = stamp;
        return () => undefined;
      },
      statProbe: () =>
        new Promise((r) => {
          resolveStat = r;
        }),
    });
    await l0f.enable();
    fireL0f(SHOT, "screenshot", stampL0f());
    await type(l0f, focus("给你看这个文件"));
    l0f.events().focus(focus("给你看这个文件的合同"));
    resolveStat({ inodeKey: "1:1", mtimeMs: l0f.clock.now(), size: 100 });
    await l0f.clock.advanceTo(l0f.clock.now());
    expect(l0f.shown).toHaveLength(0);

    // 3. In-flight T1 survives benign append (updates focusAtShow), but blocks commit if clause/refusal arrives;
    //    async thumbnail drops when cardId becomes stale.
    let resolveT1!: (v: FileDecideResponse) => void;
    let resolveThumb!: (v: string | null) => void;
    const t1 = setup({
      fileDecide: () =>
        new Promise((r) => {
          resolveT1 = r;
        }),
      thumbnail: () =>
        new Promise((r) => {
          resolveThumb = r;
        }),
    });
    await t1.enable({ ...t1.on, fileCloudRankEnabled: true });
    await copied(t1, SHOT, 1);
    await t1.clock.advanceTo(t1.clock.now() + 130_000);
    await type(t1, focus("发你报价单"));
    expect(t1.decideCalls).toHaveLength(1);
    t1.events().focus(focus("发你报价单看看"));
    resolveT1(SURE);
    await t1.clock.advanceTo(t1.clock.now());
    expect(t1.shown).toHaveLength(1);
    expect(t1.shown[0]!.thumbnailPngBase64).toBeNull();
    // Hide card before async thumbnail returns -> stale cardId update must not be sent.
    t1.events().focus(focus("发你报价单看看算了"));
    expect(t1.host.at(-1)).toBe(`hide:${t1.shown[0]!.cardId}:immediate`);
    resolveThumb("late-thumb");
    await t1.clock.advanceTo(t1.clock.now());
    expect(t1.thumbnailUpdates).toEqual([]);

    // 4. R1-BB2/BB4/BB5/BB6 regressions:
    //    - stepwise backspace hides card ("发你刚截的图" -> "发你刚截的图看看" -> "发你刚截的图看");
    //    - focusAtShow binds to latest so post-show append <= 12 cps from latest (> 12 from evalStart) stays;
    //    - IME composing + 2nd T0 blocks deferredImeShow;
    //    - in-flight L0 media conflict triggers 1 cloud T1 re-eval on updated text;
    //    - dynamic pageOrigin exclusion hides card and drops late thumbnail; privacy-vetoed focus never prewarms.
    const stepT = setup();
    await stepT.enable();
    await copied(stepT, SHOT, 1);
    await type(stepT, focus("发你截图"));
    const stepId = stepT.shown[0]!.cardId;
    stepT.events().focus(focus("发你截图看看"));
    expect(stepT.host).not.toContain(`hide:${stepId}:immediate`);
    stepT.events().focus(focus("发你截图看"));
    expect(stepT.host.at(-1)).toBe(`hide:${stepId}:immediate`);

    let resolveLatestT1!: (v: FileDecideResponse) => void;
    const latestT = setup({
      fileDecide: () =>
        new Promise((r) => {
          resolveLatestT1 = r;
        }),
    });
    await latestT.enable({ ...latestT.on, fileCloudRankEnabled: true });
    await copied(latestT, SHOT, 1);
    await latestT.clock.advanceTo(latestT.clock.now() + 130_000);
    await type(latestT, focus("发你报价单"));
    latestT.events().focus(focus("发你报价单看看这个吧")); // +5 cps during in-flight
    resolveLatestT1(SURE);
    await latestT.clock.advanceTo(latestT.clock.now());
    const latestId = latestT.shown[0]!.cardId;
    // +9 cps from latest (total +14 > 12 from evalStartText) must stay because focusAtShow is latest.
    latestT.events().focus(focus("发你报价单看看这个吧谢谢啦真的麻烦你了"));
    expect(latestT.host).not.toContain(`hide:${latestId}:immediate`);

    let fireIme!: WatchArgs[0];
    let stampIme!: WatchArgs[1];
    const imeT = setup({
      watchFiles: (onFile, stamp) => {
        fireIme = onFile;
        stampIme = stamp;
        return () => undefined;
      },
    });
    await imeT.enable();
    fireIme(SHOT, "screenshot", stampIme());
    imeT
      .events()
      .focus(focus("发你截图", { veto: "ime_composing", markedTextLength: 1 }));
    await type(imeT, focus("发你截图"));
    expect(imeT.shown).toHaveLength(1);
    // Start a fresh L0 while entering IME, admit 2nd T0 during IME -> deferredImeShow must not commit,
    // and falling through after failed deferredImeShow triggers cloud T1 re-evaluation (R2-BB1).
    let imeStatCalls = 0;
    const imeT2 = setup({
      fileDecide: async () => SURE,
      statProbe: () => {
        imeStatCalls += 1;
        if (imeStatCalls === 1)
          return new Promise((r) => {
            resolveStat = r;
          });
        return Promise.resolve({
          inodeKey: "2:2",
          mtimeMs: imeT2.clock.now(),
          size: 100,
        });
      },
    });
    await imeT2.enable({ ...imeT2.on, fileCloudRankEnabled: true });
    await copied(imeT2, SHOT, 1);
    await type(imeT2, focus("给你看这个文件"));
    imeT2
      .events()
      .focus(focus("给你看这个文件", { veto: "ime_composing", markedTextLength: 1 }));
    resolveStat({ inodeKey: "1:1", mtimeMs: imeT2.clock.now(), size: 100 });
    await imeT2.clock.advanceTo(imeT2.clock.now());
    await copied(imeT2, `${HOME}/Desktop/shot2.png`, 2);
    imeT2.events().focus(focus("给你看这个文件"));
    expect(imeT2.shown).toHaveLength(0);
    await imeT2.clock.advanceTo(imeT2.clock.now() + STABLE_TEXT_CJK_MS);
    expect(imeT2.decideCalls).toHaveLength(1);

    // R2-BB2: disabling fileLocalMatchEnabled hides visible T0-A card immediately and drops late thumbnail.
    let resolveLocalOffThumb!: (v: string | null) => void;
    const localOff = setup({
      thumbnail: () =>
        new Promise((r) => {
          resolveLocalOffThumb = r;
        }),
    });
    await localOff.enable();
    await copied(localOff, SHOT, 1);
    await type(localOff, focus("发你截图"));
    expect(localOff.shown).toHaveLength(1);
    await localOff.service.applySettings({
      ...localOff.on,
      fileLocalMatchEnabled: false,
    });
    expect(localOff.host.at(-1)).toBe(`hide:${localOff.shown[0]!.cardId}:immediate`);
    resolveLocalOffThumb("late-local-off");
    await localOff.clock.advanceTo(localOff.clock.now());
    expect(localOff.thumbnailUpdates).toEqual([]);

    // R2-BB5: removing space ("send it" -> "sendit") breaks strong cue -> hides L0 card immediately.
    const cueBreak = setup();
    await cueBreak.enable();
    await copied(cueBreak, SHOT, 1);
    await type(cueBreak, focus("attaching this screenshot"));
    expect(cueBreak.shown).toHaveLength(1);
    cueBreak.events().focus(focus("attachingthis screenshot"));
    expect(cueBreak.host.at(-1)).toBe(`hide:${cueBreak.shown[0]!.cardId}:immediate`);

    // R2-BB3: Chrome title=Inbox + blocked pageOrigin -> watchFiles screenshot triggers 0 prewarms and 0 OCR calls.
    let firePriv!: WatchArgs[0];
    let stampPriv!: WatchArgs[1];
    const privOrigin = setup({
      watchFiles: (onFile, stamp) => {
        firePriv = onFile;
        stampPriv = stamp;
        return () => undefined;
      },
    });
    await privOrigin.enable({
      ...privOrigin.on,
      blockedWindowPatterns: ["secret.example.com"],
    });
    privOrigin.events().focus(
      focus("发你截图", {
        bundleId: "com.google.Chrome",
        title: "Inbox",
        pageOrigin: "https://secret.example.com",
      })
    );
    firePriv(SHOT, "screenshot", stampPriv());
    await privOrigin.clock.advanceTo(privOrigin.clock.now());
    expect(privOrigin.prewarms()).toBe(0);
    expect(privOrigin.ocrCalls).toHaveLength(0);

    // R3-BB1 ①: blocked_window takes stamp + delivers screenshot -> switch to normal chat "发你截图":
    //           0 OCR, 0 prewarms (on screenshot), not admitted, no T0-A card shown.
    const r3a = setup({
      watchFiles: (onFile, stamp) => {
        firePriv = onFile;
        stampPriv = stamp;
        return () => undefined;
      },
    });
    await r3a.enable();
    r3a.events().focus(focus("secret", { veto: "blocked_window" }));
    firePriv(SHOT, "screenshot", stampPriv());
    await r3a.clock.advanceTo(r3a.clock.now());
    expect(r3a.prewarms()).toBe(0);
    expect(r3a.ocrCalls).toHaveLength(0);
    await type(r3a, focus("发你截图"));
    expect(r3a.shown).toHaveLength(0);

    // R3-BB1 ②: stamp taken before entering excluded window -> enter excluded window (bumps admissionEpoch) ->
    //           switch back to normal chat -> deliver screenshot with stale stamp -> 0 OCR, not admitted, no T0-A.
    const r3b = setup({
      watchFiles: (onFile, stamp) => {
        firePriv = onFile;
        stampPriv = stamp;
        return () => undefined;
      },
    });
    await r3b.enable();
    const staleStamp = stampPriv();
    r3b.events().focus(focus("secret", { veto: "blocked_window" }));
    r3b.events().focus(focus("hello"));
    firePriv(SHOT, "screenshot", staleStamp);
    await r3b.clock.advanceTo(r3b.clock.now());
    expect(r3b.prewarms()).toBe(0);
    expect(r3b.ocrCalls).toHaveLength(0);
    await type(r3b, focus("发你截图"));
    expect(r3b.shown).toHaveLength(0);

    // R3-SCB: "看看这个" -> "看看这个的合同" -> enter IME -> stat resolves -> exit IME -> triggers cloud T1 & shows card.
    let r3ImeStats = 0;
    const r3Ime = setup({
      watchFiles: (onFile, stamp) => {
        firePriv = onFile;
        stampPriv = stamp;
        return () => undefined;
      },
      statProbe: () => {
        r3ImeStats += 1;
        if (r3ImeStats === 1)
          return new Promise((r) => {
            resolveStat = r;
          });
        return Promise.resolve({
          inodeKey: "1:1",
          mtimeMs: r3Ime.clock.now(),
          size: 100,
        });
      },
      fileDecide: async () => SURE,
    });
    await r3Ime.enable({ ...r3Ime.on, fileCloudRankEnabled: true });
    firePriv(SHOT, "screenshot", stampPriv());
    await type(r3Ime, focus("看看这个"));
    r3Ime.events().focus(focus("看看这个的合同"));
    r3Ime
      .events()
      .focus(focus("看看这个的合同", { veto: "ime_composing", markedTextLength: 1 }));
    resolveStat({ inodeKey: "1:1", mtimeMs: r3Ime.clock.now(), size: 100 });
    await r3Ime.clock.advanceTo(r3Ime.clock.now());
    r3Ime.events().focus(focus("看看这个的合同"));
    await r3Ime.clock.advanceTo(r3Ime.clock.now() + STABLE_TEXT_CJK_MS);
    expect(r3Ime.decideCalls).toHaveLength(1);
    expect(r3Ime.shown).toHaveLength(1);

    // R4: Spotlight prewarm deferred while in blocked_window resumes once privacy focus ends.
    let prewarmRuns = 0;
    let firstAdmit!: Parameters<NonNullable<ProactivityServiceDeps["prewarmFiles"]>>[0];
    let finishFirst!: () => void;
    const r4 = setup({
      fileDecide: async () => SURE,
      prewarmFiles: (admit) => {
        prewarmRuns += 1;
        if (prewarmRuns === 1) {
          firstAdmit = admit;
          return {
            stop: () => undefined,
            done: new Promise<void>((r) => {
              finishFirst = r;
            }),
          };
        }
        const done = admit({
          path: `${HOME}/Projects/plan.pdf`,
        }).then(() => undefined);
        return { stop: () => undefined, done };
      },
    });
    await r4.enable({ ...r4.on, fileCloudRankEnabled: true });
    expect(prewarmRuns).toBe(1);
    r4.events().focus(focus("secret", { veto: "blocked_window" }));
    await firstAdmit({ path: `${HOME}/Projects/plan.pdf` });
    finishFirst();
    await r4.clock.advanceTo(r4.clock.now());
    expect(prewarmRuns).toBe(1);
    expect(r4.service.recallPoolSnapshot).toHaveLength(0);
    r4.events().focus(focus("hello"));
    await r4.clock.advanceTo(r4.clock.now());
    expect(prewarmRuns).toBe(2);
    expect(r4.service.recallPoolSnapshot).toEqual([
      `${HOME}/Projects/plan.pdf spotlight_recent`,
    ]);
    expect(r4.service.localPoolSnapshot).toHaveLength(0);
    await type(r4, focus("发你计划"));
    expect(r4.decideCalls).toHaveLength(1);
    expect(r4.shown).toHaveLength(1);
    expect(r4.shown[0]!.fileName).toBe("plan.pdf");

    // R1-BB5: in-flight L0 blocked by benign-append media conflict schedules 1 cloud T1 re-eval on updated text.
    let statCalls = 0;
    const reevalT = setup({
      watchFiles: (onFile, stamp) => {
        fireL0f = onFile;
        stampL0f = stamp;
        return () => undefined;
      },
      statProbe: () => {
        statCalls += 1;
        if (statCalls === 1)
          return new Promise((r) => {
            resolveStat = r;
          });
        return Promise.resolve({
          inodeKey: "1:1",
          mtimeMs: reevalT.clock.now(),
          size: 100,
        });
      },
      fileDecide: async () => SURE,
    });
    await reevalT.enable({ ...reevalT.on, fileCloudRankEnabled: true });
    fireL0f(SHOT, "screenshot", stampL0f());
    await type(reevalT, focus("给你看这个文件"));
    reevalT.events().focus(focus("给你看这个文件的合同"));
    resolveStat({ inodeKey: "1:1", mtimeMs: reevalT.clock.now(), size: 100 });
    await reevalT.clock.advanceTo(reevalT.clock.now());
    await reevalT.clock.advanceTo(reevalT.clock.now() + STABLE_TEXT_CJK_MS);
    expect(reevalT.decideCalls).toHaveLength(1);
    expect(reevalT.decideCalls[0]!.input_text).toBe("给你看这个文件的合同");

    // R1-BB6: dynamic pageOrigin exclusion hides visible card & drops late thumbnail; privacy focus never prewarms.
    let resolveOrigThumb!: (v: string | null) => void;
    const origT = setup({
      thumbnail: () =>
        new Promise((r) => {
          resolveOrigThumb = r;
        }),
    });
    await origT.enable();
    await copied(origT, SHOT, 1);
    await type(
      origT,
      focus("发你截图", {
        bundleId: "com.google.Chrome",
        title: "Work Chat",
        pageOrigin: "https://secret.example.com",
      })
    );
    expect(origT.shown).toHaveLength(1);
    await origT.service.applySettings({
      ...origT.on,
      blockedWindowPatterns: ["secret.example.com"],
    });
    expect(origT.host.at(-1)).toBe(`hide:${origT.shown[0]!.cardId}:immediate`);
    resolveOrigThumb("late-origin-thumb");
    await origT.clock.advanceTo(origT.clock.now());
    expect(origT.thumbnailUpdates).toEqual([]);
    const prewarmBefore = origT.prewarms();
    origT.events().focus(focus("发你", { title: "Private Browsing" }));
    await copied(origT, `${HOME}/Desktop/shot3.png`, 2);
    expect(origT.prewarms()).toBe(prewarmBefore);
  });

  it("counts drag acceptance only on drag_completed, defers live-card hide for non-privacy cross-app drag, fails closed on privacy/closed, and logs zero-PII funnel_summary", async () => {
    const t = setup();
    await withScreenshot(t);
    await type(t, focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”"));
    const first = t.shown[0]!;
    t.act(first.cardId, "drag_started");
    expect(t.host.filter((h) => h.startsWith("hide:"))).toHaveLength(0);
    expect(
      t.service.telemetry.records().filter((r) => r.outcome === "accepted")
    ).toHaveLength(0);
    // Non-privacy focus move while dragging sends non-immediate hide once, survives 2nd frame geometry jitter (BB-2),
    // blocks copy/attach/dismiss during leaving (BB-3), and accepts on drag_completed.
    t.events().focus(focus("other", { bundleId: "com.apple.TextEdit", windowId: 99 }));
    const hidesAfterFirstMove = t.host.filter((h) => h.startsWith("hide:")).length;
    expect(t.host.at(-1)).toBe(`hide:${first.cardId}`);
    t.events().focus(
      focus("other", {
        bundleId: "com.apple.TextEdit",
        windowId: 99,
        frame: { x: 301, y: 500, width: 400, height: 40 },
      })
    );
    expect(t.host.filter((h) => h.startsWith("hide:"))).toHaveLength(
      hidesAfterFirstMove
    );
    t.act(first.cardId, "copy");
    t.act(first.cardId, "dismiss");
    expect(t.sent.filter((m) => m.type === "copy_file")).toHaveLength(0);
    expect(
      t.service.telemetry.records().filter((r) => r.outcome === "accepted")
    ).toHaveLength(0);
    // Drop succeeds -> drag_completed matches live card and counts accepted.
    t.act(first.cardId, "drag_completed");
    expect(
      t.service.telemetry.records().filter((r) => r.outcome === "accepted")
    ).toHaveLength(1);

    // Stopping emits zero-PII funnel_summary with t0_exact_selected and latency fields.
    await t.service.setPaused({ paused: true });
    const summaryLogs = t.diagLogs.filter((l) => l.event === "funnel_summary");
    expect(summaryLogs).toHaveLength(1);
    expect(summaryLogs[0]!.fields).toMatchObject({
      t0_selected: 1,
      t0_exact_selected: 1,
      t0_l0_selected: 0,
    });

    // BB-1: adding current focused target app to blockedAppBundleIds mid-drag hides immediately and rejects drag_completed.
    const bb1 = setup();
    await withScreenshot(bb1);
    await type(bb1, focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”"));
    const bb1Card = bb1.shown[0]!;
    bb1.act(bb1Card.cardId, "drag_started");
    bb1
      .events()
      .focus(focus("other", { bundleId: "com.apple.TextEdit", windowId: 199 }));
    await bb1.service.applySettings({
      ...bb1.on,
      blockedAppBundleIds: ["com.apple.TextEdit"],
    });
    expect(bb1.host.at(-1)).toBe(`hide:${bb1Card.cardId}:immediate`);
    bb1.act(bb1Card.cardId, "drag_completed");
    expect(
      bb1.service.telemetry.records().filter((r) => r.outcome === "accepted")
    ).toHaveLength(0);

    // BB-2: same-window non-privacy veto=no_focus across two frames (window.frame.x 0->1) preserves drag and accepts once.
    const bb2 = setup();
    await withScreenshot(bb2);
    await type(bb2, focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”"));
    const bb2Card = bb2.shown[0]!;
    bb2.act(bb2Card.cardId, "drag_started");
    const nf0 = {
      ...focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”"),
      veto: "no_focus" as const,
      window: {
        windowId: 42,
        title: "Slack",
        documentPath: null,
        pageOrigin: null,
        anchorUrl: null,
        fullscreen: false,
        frame: { x: 0, y: 0, width: 1200, height: 800 },
      },
      element: null,
    };
    bb2.events().focus(nf0);
    const bb2Hides = bb2.host.filter((h) => h.startsWith("hide:")).length;
    expect(bb2.host.at(-1)).toBe(`hide:${bb2Card.cardId}`);
    bb2.events().focus({
      ...nf0,
      window: { ...nf0.window, frame: { ...nf0.window.frame, x: 1 } },
    });
    expect(bb2.host.filter((h) => h.startsWith("hide:"))).toHaveLength(bb2Hides);
    bb2.act(bb2Card.cardId, "drag_completed");
    expect(
      bb2.service.telemetry.records().filter((r) => r.outcome === "accepted")
    ).toHaveLength(1);

    // BB-3: out-of-order drag_completed in idle state is ignored.
    const idleT = setup();
    await withScreenshot(idleT);
    await type(idleT, focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”"));
    idleT.act(idleT.shown[0]!.cardId, "drag_completed");
    expect(
      idleT.service.telemetry.records().filter((r) => r.outcome === "accepted")
    ).toHaveLength(0);

    // BB-5: hard_refusal + two never-resolving T1 calls -> close() synchronously flushes 1 complete funnel_summary with 0 duplicates.
    const bb5 = setup({ fileDecide: () => new Promise(() => {}) });
    await bb5.enable({ ...bb5.on, fileCloudRankEnabled: true });
    await copied(bb5, `${HOME}/Desktop/a.png`, 1);
    await copied(bb5, `${HOME}/Desktop/b.png`, 2);
    await type(bb5, focus("不要发了"));
    expect(bb5.service.telemetry.funnelSnapshot().hard_refusal).toBe(1);
    await bb5.clock.advanceTo(bb5.clock.now() + 299_000);
    await type(bb5, focus("把那张图发给你", { windowId: 53 }));
    await type(bb5, focus("把那张图发给你", { windowId: 54 }));
    expect(bb5.decideCalls).toHaveLength(2);
    await bb5.service.close();
    const bb5Summaries = bb5.diagLogs.filter((l) => l.event === "funnel_summary");
    expect(bb5Summaries).toHaveLength(1);
    expect(bb5Summaries[0]!.fields).toMatchObject({
      hard_refusal: 1,
      decided: 2,
      t1_sent: 2,
      abstained_other: 2,
    });
    await bb5.clock.advanceTo(bb5.clock.now() + 5_000);
    await Promise.resolve();
    expect(bb5.diagLogs.filter((l) => l.event === "funnel_summary")).toHaveLength(1);

    // Fail-closed: privacy veto forgets card immediately so late drag_completed is ignored.
    const u = setup();
    await withScreenshot(u);
    await type(u, focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”"));
    const second = u.shown[0]!;
    u.act(second.cardId, "drag_started");
    u.events().focus(focus("other", { title: "Private Browsing", windowId: 100 }));
    expect(u.host.at(-1)).toBe(`hide:${second.cardId}:immediate`);
    u.act(second.cardId, "drag_completed");
    expect(
      u.service.telemetry.records().filter((r) => r.outcome === "accepted")
    ).toHaveLength(0);

    // Fail-closed: cancelled drag emits drag_cancelled + closed -> forgets card so late drag_completed is ignored.
    const v = setup();
    await withScreenshot(v);
    await type(v, focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”"));
    const third = v.shown[0]!;
    v.act(third.cardId, "drag_started");
    v.events().focus(focus("other", { bundleId: "com.apple.TextEdit", windowId: 101 }));
    v.act(third.cardId, "drag_cancelled");
    v.hostSays({ type: "closed", cardId: third.cardId, reason: "hidden" });
    v.act(third.cardId, "drag_completed");
    expect(
      v.service.telemetry.records().filter((r) => r.outcome === "accepted")
    ).toHaveLength(0);

    // Same-app drag_started -> drag_cancelled resets dragging so subsequent intent_changed hides immediately.
    const w = setup();
    await withScreenshot(w);
    await type(w, focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”"));
    const fourth = w.shown[0]!;
    w.act(fourth.cardId, "drag_started");
    w.act(fourth.cardId, "drag_cancelled");
    expect(w.host.filter((h) => h.startsWith("hide:"))).toHaveLength(0);
    w.events().focus(focus("不要发了"));
    expect(w.host.at(-1)).toBe(`hide:${fourth.cardId}:immediate`);

    // Preview card ignores drag_started and drag_cancelled, and hides on drag_completed.
    await v.service.previewFileCard({ variant: "file", allowAutoPaste: false });
    const previewId = v.shown.at(-1)!.cardId;
    const hidesBefore = v.host.filter((h) => h.startsWith(`hide:${previewId}`)).length;
    v.act(previewId, "drag_started");
    v.act(previewId, "drag_cancelled");
    expect(v.host.filter((h) => h.startsWith(`hide:${previewId}`)).length).toBe(
      hidesBefore
    );
    v.act(previewId, "drag_completed");
    expect(v.host.at(-1)).toBe(`hide:${previewId}`);
  });
});

describe("the sensor's configuration, as the Swift sensor reads it", () => {
  it("is the configure line the sensor's contract test decodes (allowAllApps blacklist mode)", () => {
    // `ProactivitySensorTests.mainsConfigureAllowsNonBlockedAppsAndBrowserTextAreas` decodes this same file.
    expect(configureMessage(defaultProactivitySettings)).toEqual(
      sensorConfigureFixture
    );
    expect(sensorConfigureFixture.allowAllApps).toBe(true);
    expect(sensorConfigureFixture.browserBundleIds).toEqual(
      expect.arrayContaining(["com.apple.Safari", "com.google.Chrome"])
    );
    expect(sensorConfigureFixture.webAreaComposerBundleIds).toEqual(
      expect.arrayContaining(["com.apple.mail", "com.apple.Notes"])
    );
  });
});

describe("staging parity: owner-scoped pause/site-mute persistence and readonly AXWebArea isolation", () => {
  it("persists and restores owner-scoped mutedSiteHosts and pausedUntilMs (capped at 24h), clears on owner switch, and gates Lane F", async () => {
    const t = setup();
    await t.enable();
    t.service.setAuthorization({ sessionId: "sess-a", workspaceId: "ws-a" });
    t.service.addMutedSiteHost("acme.feishu.cn");
    t.service.pauseForMs(30 * 60 * 1000);

    expect(t.service.isSiteMuted("acme.feishu.cn")).toBe(true);
    expect(t.service.isSiteMuted("beta.feishu.cn")).toBe(false);
    expect(t.service.isTimedPaused()).toBe(true);
    const stored = t.saved.at(-1);
    expect(stored?.ownerKey).toBeTruthy();
    expect(stored?.mutedSiteHosts).toEqual(["acme.feishu.cn"]);
    expect(stored?.pausedUntilMs).toBeGreaterThan(t.clock.now());

    // Restore on a fresh service for the same owner (with >24h persisted pause capped at 24h)
    const t2 = setup({
      skipInitialAuth: true,
      stored: {
        ...stored!,
        pausedUntilMs: t.clock.now() + 72 * 60 * 60 * 1000,
      },
    });
    await t2.enable();
    // Deferred until complete owner identity arrives
    expect(t2.service.isSiteMuted("acme.feishu.cn")).toBe(false);
    t2.service.setAuthorization({ sessionId: "sess-a", workspaceId: "ws-a" });
    expect(t2.service.isSiteMuted("acme.feishu.cn")).toBe(true);
    expect(t2.service.isTimedPaused()).toBe(true);
    // Advance 24h + 1ms -> capped timed pause expires automatically
    await t2.clock.advanceTo(t2.clock.now() + 24 * 60 * 60 * 1000 + 1);
    expect(t2.service.isTimedPaused()).toBe(false);

    // Real owner switch clears muted sites and persists
    t2.service.setAuthorization({ sessionId: "sess-b", workspaceId: "ws-b" });
    expect(t2.service.isSiteMuted("acme.feishu.cn")).toBe(false);
    expect(t2.saved.at(-1)?.mutedSiteHosts).toBeUndefined();
  });

  it("isolates readonly AXWebArea text from Lane F while forwarding readonlyWebArea to AnchorObserver and notifying focusMoved", async () => {
    const t = setup();
    await withScreenshot(t);
    const observed: Array<
      Parameters<
        NonNullable<Parameters<ProactivityService["setAnchorObserver"]>[0]>["focus"]
      >[0]
    > = [];
    const movedEpochs: number[] = [];
    t.service.setAnchorObserver({
      focus: (obs) => observed.push(obs),
      focusMoved: (epoch) => movedEpochs.push(epoch),
      privacyVeto: () => undefined,
      clipboard: () => undefined,
      sensorRunning: () => undefined,
    });

    const raw = focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”", {
      bundleId: "com.google.Chrome",
      title: "Q4 Spec",
      pageOrigin: "https://acme.feishu.cn",
      role: "AXWebArea",
    });
    const readonlyFocus: SensorFocus = {
      ...raw,
      window: { ...raw.window!, anchorUrl: "https://acme.feishu.cn/docx/doxcn123" },
      element: { ...raw.element!, editable: false },
    };
    t.events().focus(readonlyFocus);
    await t.clock.advanceTo(t.clock.now() + 1_000);
    // Lane F must NEVER read or trigger on readonly AXWebArea text
    expect(t.service.heldTextLength).toBe(0);
    expect(t.shown).toHaveLength(0);
    // AnchorObserver receives readonlyWebArea: true
    expect(observed.at(-1)?.localWriting?.readonlyWebArea).toBe(true);
    expect(observed.at(-1)?.localWriting?.text).toContain("Screenshot");

    t.events().focusMoved?.({ type: "focus_moved", focusChangeEpoch: 7 });
    expect(movedEpochs).toEqual([7]);
  });

  it("preserves pending persisted owner preferences across pre-signin governance saves and stops Lane F on optimistic onPendingSiteMute", async () => {
    const t0 = setup();
    await t0.enable();
    t0.service.setAuthorization({ sessionId: "sess-a", workspaceId: "ws-a" });
    t0.service.addMutedSiteHost("acme.feishu.cn");
    t0.service.pauseForMs(30 * 60 * 1000);
    const persisted = t0.saved.at(-1)!;

    // Fresh service with no auth yet: trigger a pre-signin save (e.g. pause/day rollover)
    const tPre = setup({
      skipInitialAuth: true,
      stored: persisted,
    });
    await tPre.enable();
    // Force a save before sign-in via pauseForMs(0) no-op? Use recordDismissed/governance save via setAuthorization(null) + another day or pause
    // Advancing clock + triggering a governance save via day rollover or pause:
    tPre.service.pauseForMs(5 * 60 * 1000);
    const savedBeforeAuth = tPre.saved.at(-1);
    expect(savedBeforeAuth?.ownerKey).toBe(persisted.ownerKey);
    expect(savedBeforeAuth?.mutedSiteHosts).toEqual(["acme.feishu.cn"]);
    expect(savedBeforeAuth?.pausedUntilMs).toBeGreaterThan(tPre.clock.now());

    // Optimistic site mute immediately hides an active Lane F card on that host
    const tLaneF = setup();
    await withScreenshot(tLaneF);
    await type(
      tLaneF,
      focus("发你 “Screenshot 2026-01-15 at 12.00.00.png”", {
        bundleId: "com.google.Chrome",
        title: "Q4 Spec",
        pageOrigin: "https://acme.feishu.cn",
      })
    );
    expect(tLaneF.shown.length).toBeGreaterThanOrEqual(1);
    const hidesBefore = tLaneF.host.filter((m) => m.startsWith("hide:")).length;
    tLaneF.service.onPendingSiteMute("acme.feishu.cn");
    const hidesAfter = tLaneF.host.filter((m) => m.startsWith("hide:")).length;
    expect(hidesAfter).toBeGreaterThan(hidesBefore);
  });
});
