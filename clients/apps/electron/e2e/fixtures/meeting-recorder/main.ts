import { realMainClock } from "../../../src/main/clock";
import { SitePermissionMenuWindow } from "../../../src/main/site-permission-menu-window";
// Test-only process composition. Real gateway, preload, owner and windows; audio
// hardware/Drive transport are explicit controllable boundaries, never dev data.
import {
  app,
  BrowserWindow,
  WebContentsView,
  screen,
  session,
  ipcMain,
  webContents,
} from "electron";
import {
  BrowserSitePermissions,
  type SitePermissionChoice,
  type SitePermissionPlatform,
} from "../../../src/main/modules/browser-sidebar/site-permissions";
import { compressionScenario, stereoCompressionScenario } from "./compression";
import {
  defaultCommaClientSettings,
  sitePermissionMenuChangedEvent,
  unavailableAudioCaptureState,
  type AudioCaptureState,
  type AudioCaptureStopResult,
} from "@comma/native-bridge";
import type { MeetingRecorderValue } from "@comma/core";
import { startFixtureCore } from "./core";
import { Effect } from "effect";
import { CoreChannelService } from "../../../src/main/modules/core";
import { MainCredentialGate } from "../../../src/main/modules/session/main-credential-gate";
import { MainNativeSessionAdmissionGuard } from "../../../src/main/modules/session/native-session-admission";
import { acceptVerified } from "../../../src/test-support/session-gate";
import { bindRecorderClientVisibility } from "../../../src/main/recorder-client-visibility";
import { MeetingRecorderWindow } from "../../../src/main/meeting-recorder-window";
import {
  NativeBrowserSidebarService,
  BROWSER_SIDEBAR_PARTITION,
  BROWSER_SIDEBAR_WEB_PREFERENCES,
  type BrowserSidebarOwnerWindowLike,
} from "../../../src/main/modules/browser-sidebar";
import { MeetingPresenceService } from "../../../src/main/modules/meeting-presence";
import { MeetingRecorderMain } from "../../../src/main/modules/meeting-recorder";
import {
  IpcGateway,
  NativeEventBus,
  WebContentsRegistry,
  createSenderPolicy,
  createRolePermissionPolicy,
} from "../../../src/main/modules/ipc";
import { NativeSurfaceService } from "../../../src/main/modules/surfaces";
import {
  registerGeneratedNativeMainBindings,
  type NativeCapabilityProviderMap,
} from "../../../src/main/generated/native-capability-main-artifacts";
import { createMainWindowOptions } from "../../../src/main/window-options";
import { configureManagedWindow } from "../../../src/main/managed-window";
import { installWindowSecurity } from "../../../src/main/security";
import {
  exitOnUncaughtMainException,
  reportMainShutdownOnExit,
} from "../../../src/main/e2e-shutdown-report";

// The fixture has no quit sequence of its own: Node's exit is its finished close.
reportMainShutdownOnExit(() => true);
exitOnUncaughtMainException();

app.commandLine.appendSwitch("use-fake-device-for-media-stream");
// Linux uses this flag to select Chromium's fake audio manager.
app.commandLine.appendSwitch("disable-audio-output");

/**
 * What one test's fixture app starts with. A launch takes it from the environment; `recorderFixture.reset` starts
 * another in the same Main, from nothing the last one left.
 */
export interface RecorderScene {
  /** A meeting is already in progress at the start. */
  baseline?: boolean;
  /** The recorder reminds instead of starting by itself. */
  reminder?: boolean;
  /** The recorder window stays hidden while it records. */
  hide?: boolean;
  /** A window's first core state arrives late, as a slow one would. */
  delayState?: boolean;
  /** The recorder window's document cannot load. */
  failWindow?: boolean;
  /** The browser's site menu is Comma's own native menu. */
  commaMenu?: boolean;
  /** The meeting Task's first finalize fails. */
  taskFailure?: boolean;
}

const sceneFromEnv = (): RecorderScene => ({
  baseline: process.env.COMMA_RECORDER_FIXTURE_BASELINE === "1",
  reminder: process.env.COMMA_RECORDER_FIXTURE_REMINDER === "1",
  hide: process.env.COMMA_RECORDER_FIXTURE_HIDE === "1",
  delayState: process.env.COMMA_RECORDER_FIXTURE_DELAY_STATE === "1",
  failWindow: process.env.COMMA_RECORDER_FIXTURE_FAIL_WINDOW === "1",
  commaMenu: process.env.COMMA_RECORDER_FIXTURE_COMMA_MENU === "1",
  taskFailure: process.env.COMMA_RECORDER_FIXTURE_TASK_FAILURE === "1",
});

const preferences = (scene: RecorderScene) => ({
  ...defaultCommaClientSettings,
  meetingStartRecording:
    scene.reminder || scene.baseline ? ("reminder" as const) : ("auto" as const),
  meetingHideRecorder: !!scene.hide,
});

// Playwright's `app.evaluate` reaches Main through the Node inspector, which may run it inside Main code that is
// running (a V8 interrupt), such as the client window's show and its visibility update. A seam that changes Main
// runs on Main's next turn instead, after what runs now, as presence, capture and window events do.
const onMainTurn = <A>(change: () => A | Promise<A>) =>
  new Promise<A>((resolve, reject) =>
    setImmediate(() => {
      try {
        resolve(change());
      } catch (error) {
        reject(error);
      }
    })
  );

// Process-wide: these watch every window and page of every scene.
const observers = new Set<() => void>();
const notifyObservers = () => {
  for (const observe of observers) observe();
};
const waitForCondition = <T>(read: () => T | undefined) => {
  const initial = read();
  if (initial !== undefined) return Promise.resolve(initial);
  return new Promise<T>((done) => {
    const observe = () => {
      const value = read();
      if (value === undefined) return;
      observers.delete(observe);
      done(value);
    };
    observers.add(observe);
    observe();
  });
};
app.on("web-contents-created", (_event, contents) => {
  contents.on("did-finish-load", notifyObservers);
  contents.on("did-navigate", notifyObservers);
  contents.on("did-stop-loading", notifyObservers);
  notifyObservers();
});
// The first paint of the current scene's recorder window.
let firstRecorderPaint: Promise<boolean> | undefined;
app.on("browser-window-created", (_event, window) => {
  // macOS can showInactive without a show event (also covered by the client
  // visibility fixture below). Observe the first native presentation command,
  // before invoking it, rather than waiting for an optional notification.
  for (const method of ["show", "showInactive", "hide"] as const) {
    const invoke = window[method].bind(window);
    window[method] = () => {
      if (
        (method === "show" || method === "showInactive") &&
        window.isAlwaysOnTop() &&
        !firstRecorderPaint
      ) {
        firstRecorderPaint = window.webContents.executeJavaScript(
          `!!document.querySelector('[data-slot="meeting-recorder"]') && getComputedStyle(document.body).backgroundColor === 'rgba(0, 0, 0, 0)'`
        );
      }
      invoke();
      notifyObservers();
    };
  }
  const setBounds = window.setBounds.bind(window);
  window.setBounds = (bounds, animate) => {
    setBounds(bounds, animate);
    notifyObservers();
  };
  const setSize = window.setSize.bind(window);
  window.setSize = (width, height, animate) => {
    setSize(width, height, animate);
    notifyObservers();
  };
  const setPosition = window.setPosition.bind(window);
  window.setPosition = (x, y, animate) => {
    setPosition(x, y, animate);
    notifyObservers();
  };
  for (const event of ["show", "hide", "resize", "resized", "move", "moved"] as const) {
    window.on(event as "show", notifyObservers);
  }
  notifyObservers();
});

const url = process.env.COMMA_RECORDER_FIXTURE_URL!;
const preload = process.env.COMMA_RECORDER_FIXTURE_PRELOAD!;
// A partition's protocol is handled once per process: every scene's sidebar serves the same Meet document.
let meetDocumentHandled = false;

/** Composes one scene's Main: its gateway, core, owner and windows. `close` ends all of them. */
async function startScene(scene: RecorderScene) {
  const registry = new WebContentsRegistry();
  const permissions = createRolePermissionPolicy({
    grantsByRole: {
      "site-permission-menu": ["site-permission-menu.control"],
      "main-window": ["core.open", "browser-sidebar.control"],
      "meeting-recorder-window": [
        "core.open",
        "meeting-recorder.window",
        "meeting-presence.read",
        "audio-capture.read",
      ],
    },
  });
  const bus = new NativeEventBus({ registry, permissionPolicy: permissions });
  const gateway = new IpcGateway({
    ipcMain,
    permissionPolicy: permissions,
    resolveCallerContext: (event) => registry.resolveCallerContext(event),
    senderPolicy: createSenderPolicy({
      isDevelopment: true,
      devOrigins: [new URL(url).origin],
    }),
  });
  const surfaces = new NativeSurfaceService({
    getNativeInfo: () => ({}) as never,
    getNotchStatus: () => ({}) as never,
  });
  const secure = (window: BrowserWindow) =>
    installWindowSecurity({
      webContents: window.webContents,
      allowedNavigationOrigins: [new URL(url).origin],
      logger: console,
    });
  const sitePermissionMenu = new SitePermissionMenuWindow({
    onStateChanged: (state) => bus.emit(sitePermissionMenuChangedEvent, state),
    preloadPath: preload,
    url,
    registry: () => registry,
    surfaces: () => surfaces,
    secure,
    logger: console,
  });
  const accessory = new MeetingRecorderWindow({
    preloadPath: preload,
    url: scene.failWindow ? "http://127.0.0.1:1/" : url,
    registry,
    surfaces,
    secure,
    logger: console,
  });
  const capture = {
    ...unavailableAudioCaptureState,
    available: true,
    status: "recording" as const,
    microphone: "on" as const,
    durationMs: 26000,
    level: 0.4,
    reason: undefined,
  };
  const meeting = {
    key: "zoom:fixture",
    name: "Zoom",
    bundleIdentifier: "us.zoom.xos",
    kind: "native" as const,
    processId: 42,
    since: 1,
    status: "active" as const,
  };
  let startedSource: import("@comma/native-bridge").AudioCaptureSource | undefined;
  let starts = 0,
    stops = 0;
  let finish!: (value: AudioCaptureStopResult) => void;
  // Explicit server boundary for the native Task/Toast regression: the meeting Task API as the core calls it.
  const taskEvents: string[] = [];
  let finalizeFailures = scene.taskFailure ? 1 : 0;
  const tasks = new Map<string, { version: number; phase: string }>();
  const receipt = (id: string, entry: Record<string, unknown>) => ({
    group_id: "fixture-group",
    task_id: "fixture-meeting-task",
    status: "active",
    meeting: { ...entry, occurrence_id: id, ...tasks.get(id)! },
  });
  const entries = new Map<string, Record<string, unknown>>();
  const api = ({
    method,
    path,
    body,
  }: {
    method: string;
    path: string;
    body: unknown;
  }) => {
    // The meeting Task goes to the account's active workspace (#6712), read from this list.
    if (method === "GET" && path === "/v1/comma/workspaces")
      return {
        status: 200,
        body: {
          data: [
            {
              id: "fixture-workspace",
              group_id: "fixture-group",
              name: "Fixture",
              status: "ready",
            },
          ],
        },
      };
    if (method === "POST" && path === "/v1/comma/me/bootstrap")
      return {
        status: 200,
        body: {
          status: "ready",
          workspace: {
            id: "fixture-workspace",
            group_id: "fixture-group",
            name: "Fixture",
          },
        },
      };
    const task =
      /^\/v1\/comma\/groups\/fixture-group\/meeting-tasks(?:\/([^/]+))?$/.exec(path);
    if (method === "POST" && task && !task[1]) {
      const entry = body as { occurrence_id: string };
      if (!taskEvents.length) taskEvents.push("entry");
      if (!tasks.has(entry.occurrence_id)) {
        tasks.set(entry.occurrence_id, { version: 0, phase: "awaiting_recording" });
        entries.set(entry.occurrence_id, entry);
      }
      return {
        status: 200,
        body: receipt(entry.occurrence_id, entries.get(entry.occurrence_id)!),
      };
    }
    if (method === "POST" && task?.[1]) {
      const id = decodeURIComponent(task[1]);
      const command = body as { action: string; version: number };
      taskEvents.push(command.action);
      if (command.action === "finalize" && finalizeFailures > 0) {
        finalizeFailures--;
        return { status: 403, body: { error: "forbidden" } };
      }
      tasks.set(id, {
        version: command.version,
        phase: command.action === "finalize" ? "saved" : command.action,
      });
      return { status: 200, body: receipt(id, entries.get(id)!) };
    }
    return { status: 404, body: { error: "not_found" } };
  };
  // Main's session admission, signed in as the core sees it: commands run only for its lease.
  const gate = new MainCredentialGate({
    authorityInstanceId: "recorder-fixture",
    trustedAudience: "https://recorder.example",
  });
  acceptVerified(gate, {
    audience: "https://recorder.example",
    email: "fixture@example.com",
    expiresAtEpochSeconds: 4_102_444_800,
    sessionId: "recorder-fixture",
    token: "test-only",
    userId: "test-user",
  });
  let captureState: AudioCaptureState = { ...capture, status: "idle" };
  // Main's real meeting parts; only the audio hardware and file stores are fixtures.
  const owner: MeetingRecorderMain = new MeetingRecorderMain({
    capture: {
      start: async (input) => {
        startedSource = input.source;
        // As before the core: the fixture shows its accessory for every start (hidden or not).
        await accessory.prepare();
        starts++;
        captureState = capture;
        notifyObservers();
        return capture;
      },
      stop: async (_input, afterSaved) => {
        stops++;
        notifyObservers();
        const result = await new Promise<AudioCaptureStopResult>((resolve) => {
          finish = resolve;
        });
        captureState = { ...capture, status: "idle" };
        if (result.status === "ready")
          await afterSaved?.(
            result.recording,
            undefined as never,
            "/fixture/Drive/recording/fixture.wav"
          );
        notifyObservers();
        return result;
      },
      pause: async () => (captureState = { ...capture, status: "paused" }),
      resume: async () => (captureState = capture),
      cancel: async () => (captureState = { ...capture, status: "idle" }),
      selectMicrophone: async () => captureState,
    },
    guard: new MainNativeSessionAdmissionGuard(gate),
    files: {
      snapshot: async () => ({
        localFileRef: `lfi1_${"a".repeat(43)}`,
        name: "fixture.wav",
        mediaType: "audio/wav",
        size: 800044,
      }),
      markBound: async () => true,
    },
    registrar: { register: async () => {} },
    write: async () => ({ status: "done" }) as never,
    preferences: () => {
      const settings = preferences(scene);
      return {
        meetingStartRecording: settings.meetingStartRecording,
        meetingHideRecorder: settings.meetingHideRecorder,
        meetingSmartSummary: settings.meetingSmartSummary,
      };
    },
    window: {
      layout: (input) => accessory.layout(input),
      drag: (input) => accessory.drag(input),
      setInteractive: (value) => accessory.setInteractive(value),
    },
  });
  let listener: ((event: import("@comma/core").MeetingEvent) => void) | undefined;
  const fixtureCore = startFixtureCore({
    api,
    meeting: {
      command: (op, input) =>
        Effect.promise(() => owner.command({ op, input } as never) as Promise<never>),
      listen: (next) => {
        listener = next;
      },
    },
  });
  owner.connect((event) => listener?.(event));
  for (const event of owner.events()) listener?.(event);
  fixtureCore.core.observeSession(gate.getSnapshot());
  const recorderState = () => fixtureCore.core.meeting!.value() as MeetingRecorderValue;
  // The recorder window follows the core's meeting recorder, as Main's does.
  fixtureCore.client.subscribe(
    { topic: "meetingRecorder" },
    (state) => {
      accessory.update(state as MeetingRecorderValue);
      notifyObservers();
    },
    () => undefined
  );
  const channels = new CoreChannelService({
    host: fixtureCore.channelHost as never,
    registry,
  });
  registerGeneratedNativeMainBindings({
    gateway,
    providers: {
      sitePermissionMenu,
      browserSidebar: {
        showPermissions: (input: { sessionId: string }) =>
          browser?.showPermissions(input) ?? { status: "unavailable" },
      },
      meetingRecorder: owner,
      // A window's channel to the core (delayed, as a slow first state would be).
      core: {
        open: async () => {
          if (scene.delayState)
            await new Promise((resolve) => setTimeout(resolve, 250));
          return channels.open();
        },
      },
      meetingPresence: { icon: async () => null },
      audioCapture: {
        microphones: async () => ({
          devices: [
            { id: "fixture-microphone", label: "Fixture microphone", isDefault: true },
          ],
        }),
      },
    } as unknown as NativeCapabilityProviderMap,
    sessionAdmissionGuard: { run: ({ handler }) => handler() },
  });
  const client = new BrowserWindow(
    createMainWindowOptions({
      preloadPath: preload,
      productName: "Recorder test client",
      windowId: "win_main",
      windowRole: "main-window",
    })
  );
  const visibilityTimeline: unknown[] = [];
  let visibilitySeq = 0;
  const nativeVisible = client.isVisible.bind(client);
  const recordVisibility = (trigger: string) => {
    visibilitySeq += 1;
    visibilityTimeline.push({
      trigger,
      at: visibilitySeq,
      visible: !client.isDestroyed() && nativeVisible(),
      minimized: !client.isDestroyed() && client.isMinimized(),
      destroyed: client.isDestroyed(),
    });
    if (visibilityTimeline.length > 50) visibilityTimeline.shift();
  };
  const nativeEvents: NodeJS.EventEmitter = client;
  for (const event of [
    "show",
    "hide",
    "minimize",
    "restore",
    "focus",
    "blur",
    "ready-to-show",
    "closed",
  ] as const) {
    nativeEvents.on(event, () => recordVisibility(`event:${event}`));
  }
  for (const method of ["show", "showInactive", "hide", "restore"] as const) {
    const invoke = client[method].bind(client);
    client[method] = () => {
      recordVisibility(`call:${method}`);
      invoke();
      recordVisibility(`return:${method}`);
    };
  }
  recordVisibility("bound");
  // CI changes native visibility without delivering show/hide events. Preserve
  // real native calls and paint, but reproduce that notification gap locally.
  const emit = client.emit.bind(client);
  client.emit = (event, ...args) =>
    event === "show" || event === "hide" ? false : emit(event, ...args);
  bindRecorderClientVisibility(client, (visible) => owner.setClientVisible(visible));
  await configureManagedWindow({
    browserWindow: client,
    id: "win_main",
    role: "main-window",
    route: "/",
    loadUrl: url,
    failureLabel: "recorder test client",
    logger: console,
    installWindowSecurity: () => secure(client),
    surfaces,
    webContentsRegistry: registry,
  });
  owner.presenceChanged(
    {
      available: true,
      revision: 1,
      meetings: scene.baseline ? [meeting] : [],
    },
    true
  );
  // Reuse the real sidebar, joined-page probe, presence owner and recorder owner.
  // Only Google's document and the audio hardware boundary are fixtures.
  let browser: NativeBrowserSidebarService | undefined;
  let prompt: { origin: string; media: string[] } | undefined;
  let respond: ((choice: SitePermissionChoice) => void) | undefined;
  let settings: Parameters<SitePermissionPlatform["settings"]>[0]["site"];
  const websitePermissions = new BrowserSitePermissions({
    prepare: (menuOwner) => {
      if (scene.commaMenu) void sitePermissionMenu.prepare(menuOwner);
    },
    prompt: async (input) => {
      prompt = { origin: input.origin, media: input.media };
      notifyObservers();
      return new Promise((resolve) => {
        respond = resolve;
        input.signal.addEventListener("abort", () => resolve("ask"), { once: true });
      });
    },
    settings: async (input) => {
      settings = input.site;
      notifyObservers();
      if (scene.commaMenu) return sitePermissionMenu.open(input);
      return undefined;
    },
    hasSystemAccess: () => true,
    ensureSystemAccess: async () => true,
    reportError: (_owner, message) =>
      console.error("Fixture website permission failed", message),
  });
  const browserPresence = new MeetingPresenceService({
    // No app on the machine holds a microphone: only the in-app browser's meetings count.
    loadNative: async () => ({
      applications: async () => [],
      watch: async () => {},
      microphones: () => [],
      available: () => true,
      onApplicationListChanged: () => () => {},
      onMicrophonesChanged: () => () => {},
      close: async () => {},
    }),
    // No polling: the fixture moves the meetings itself.
    clock: { ...realMainClock, setTimer: () => () => {} },
    readBrowserMeetings: async () => browser?.readMeetings() ?? [],
    onStateChanged: (state) => owner.presenceChanged(state),
  });
  const browserMeeting = async (action: "open" | "tick" | "close", tab = "meet") => {
    if (action === "open") {
      if (!browser) {
        if (!meetDocumentHandled) {
          meetDocumentHandled = true;
          session.fromPartition(BROWSER_SIDEBAR_PARTITION).protocol.handle(
            "https",
            () =>
              new Response(
                `<!doctype html><html><body>
        <button id="join" onclick="this.hidden=true;document.getElementById('leave').hidden=false">Join now</button>
        <button id="leave" hidden aria-label="Leave call" onclick="this.hidden=true;document.getElementById('join').hidden=false"><i>call_end</i></button>
        <button aria-label="Microphone unavailable">mic_off</button>
      </body></html>`,
                { headers: { "content-type": "text/html" } }
              )
          );
        }
        browser = new NativeBrowserSidebarService({
          sitePermissions: websitePermissions,
          createView: () =>
            new WebContentsView({ webPreferences: BROWSER_SIDEBAR_WEB_PREFERENCES }),
          getCallerWindowId: () => "win_main",
          resolveOwnerWindow: () => client as unknown as BrowserSidebarOwnerWindowLike,
          surfaces,
        });
      }
      const opened = await browser.open({
        sessionId: tab,
        url: `https://meet.google.com/${tab === "meet" ? "abc-defg-hij" : "klm-nopq-rst"}`,
        bounds: {
          x: Math.ceil(client.getContentBounds().width * 0.6),
          y: scene.commaMenu ? 40 : 0,
          width: Math.floor(client.getContentBounds().width * 0.4),
          height: client.getContentBounds().height - (scene.commaMenu ? 40 : 0),
        },
      });
      if (opened.reason) throw new Error(opened.reason);
      await browserPresence.start();
    } else if (action === "close") {
      await browser?.close({ sessionId: tab });
    }
    await browserPresence.refresh();
    return browserPresence.state();
  };
  const fixture = {
    websitePermissions: () => ({
      prompt,
      settings: settings && { origin: settings.origin, choices: settings.choices },
    }),
    respondWebsitePermission: (choice: SitePermissionChoice) =>
      onMainTurn(() => {
        respond?.(choice);
        respond = undefined;
        prompt = undefined;
      }),
    changeWebsitePermission: (choice: SitePermissionChoice) =>
      onMainTurn(() => settings?.change("camera", choice)),
    resetWebsitePermissions: () => onMainTurn(() => settings?.reset()),
    browserMeeting: (action: "open" | "tick" | "close", tab?: string) =>
      onMainTurn(() => browserMeeting(action, tab)),
    startedSource: () => startedSource,
    visibilityTimeline: () => visibilityTimeline,
    join: () =>
      onMainTurn(() =>
        owner.presenceChanged({ available: true, revision: 2, meetings: [meeting] })
      ),
    counts: () => ({ starts, stops }),
    taskEvents: () => taskEvents,
    taskTitles: () => [...entries.values()].map((entry) => entry.name),
    firstRecorderPaint: () => firstRecorderPaint,
    finish: () =>
      onMainTurn(() =>
        finish({
          status: "ready",
          recording: {
            channels: 1,
            durationMs: 26000,
            sampleRate: 16000,
            file: { name: "fixture.wav", size: 800044, mediaType: "audio/wav" },
            driveFile: { space: "comma-drive", path: "recording/fixture.wav" },
          },
        })
      ),
    // The core takes what Main told it on its next turn.
    state: async () => {
      await new Promise((resolve) => setImmediate(resolve));
      return recorderState();
    },
    waitForCounts: (expected: { starts?: number; stops?: number }) =>
      waitForCondition(() => {
        if (expected.starts !== undefined && starts !== expected.starts)
          return undefined;
        if (expected.stops !== undefined && stops !== expected.stops) return undefined;
        return { starts, stops };
      }),
    waitForFirstRecorderPaint: async () => {
      const paint = await waitForCondition(() => firstRecorderPaint);
      return paint;
    },
    waitForRecorderBounds: (expected: {
      approxHeight?: number;
      approxWidth?: number;
      maxHeight?: number;
      minHeight?: number;
      withinWorkArea?: boolean;
    }) =>
      waitForCondition(() => {
        const recorderWindow = BrowserWindow.getAllWindows().find((w) =>
          w.isAlwaysOnTop()
        );
        if (!recorderWindow) return undefined;
        const bounds = recorderWindow.getBounds();
        if (
          expected.approxWidth !== undefined &&
          Math.abs(bounds.width - expected.approxWidth) > 1
        ) {
          return undefined;
        }
        if (
          expected.approxHeight !== undefined &&
          Math.abs(bounds.height - expected.approxHeight) > 1
        ) {
          return undefined;
        }
        if (expected.minHeight !== undefined && bounds.height <= expected.minHeight) {
          return undefined;
        }
        if (expected.maxHeight !== undefined && bounds.height >= expected.maxHeight) {
          return undefined;
        }
        if (expected.withinWorkArea) {
          const area = screen.getDisplayMatching(bounds).workArea;
          if (
            bounds.x < area.x ||
            bounds.y < area.y ||
            bounds.x + bounds.width > area.x + area.width ||
            bounds.y + bounds.height > area.y + area.height
          ) {
            return undefined;
          }
        }
        return bounds;
      }),
    waitForRecorderVisible: (expected: boolean) =>
      waitForCondition(() => {
        const recorderWindow = BrowserWindow.getAllWindows().find((w) =>
          w.isAlwaysOnTop()
        );
        if (!recorderWindow) return undefined;
        return recorderWindow.isVisible() === expected
          ? recorderWindow.isVisible()
          : undefined;
      }),
    waitForState: (expected: {
      browserTabId?: string;
      clientVisible?: boolean;
      phase?: string;
    }) =>
      waitForCondition(() => {
        const current = recorderState();
        if (expected.phase !== undefined && current.phase !== expected.phase) {
          return undefined;
        }
        if (
          expected.clientVisible !== undefined &&
          current.clientVisible !== expected.clientVisible
        ) {
          return undefined;
        }
        if (
          expected.browserTabId !== undefined &&
          current.meeting?.browserTabId !== expected.browserTabId
        ) {
          return undefined;
        }
        return current;
      }),
    waitForWebContents: (match: {
      prefix?: string;
      requireLoaded?: boolean;
      suffix?: string;
    }) =>
      waitForCondition(() => {
        const found = webContents.getAllWebContents().some((contents) => {
          const currentUrl = contents.getURL();
          if (match.prefix !== undefined && !currentUrl.startsWith(match.prefix)) {
            return false;
          }
          if (match.suffix !== undefined && !currentUrl.endsWith(match.suffix)) {
            return false;
          }
          if (match.requireLoaded && contents.isLoading()) return false;
          return true;
        });
        return found ? true : undefined;
      }),
    waitForWebsitePermissions: (match: {
      hasPrompt?: boolean;
      hasSettings?: boolean;
    }) =>
      waitForCondition(() => {
        if (match.hasPrompt && !prompt) return undefined;
        if (match.hasSettings && !settings) return undefined;
        return {
          prompt,
          settings: settings && {
            origin: settings.origin,
            choices: settings.choices,
          },
        };
      }),
  };
  // What Main's quit ends, as it always has.
  const quit = () => {
    void browserPresence.close();
    void browser?.dispose();
    fixtureCore.core.close();
    accessory.close();
  };
  /** Ends the scene: every window and page it opened is gone, and its sessions keep no data of it. */
  const close = async () => {
    quit();
    await browser?.dispose();
    sitePermissionMenu.close();
    gateway.close();
    for (const window of BrowserWindow.getAllWindows()) window.destroy();
    for (const contents of webContents.getAllWebContents())
      if (!contents.isDestroyed()) contents.close();
    await Promise.all(
      webContents
        .getAllWebContents()
        .map(
          (contents) =>
            new Promise<void>((done) => contents.once("destroyed", () => done()))
        )
    );
    await Promise.all([
      session.defaultSession.clearStorageData(),
      session.fromPartition(BROWSER_SIDEBAR_PARTITION).clearStorageData(),
    ]);
  };
  return { fixture, quit, close };
}

let current: Awaited<ReturnType<typeof startScene>> | undefined;
// Electron's own default: the app quits when its last window closes, but not
// while a reset replaces one scene's windows with the next one's.
let replacing = false;
app.on("window-all-closed", () => {
  if (!replacing) app.quit();
});
async function start(scene: RecorderScene): Promise<void> {
  if (current) {
    const previous = current;
    current = undefined;
    replacing = true;
    try {
      await previous.close();
    } finally {
      replacing = false;
    }
    // What a test set on Main (its waiters, wrapped windows) ends with its scene.
    observers.clear();
    firstRecorderPaint = undefined;
    globalThis.commaSitePermissionMenuPresentationCallsForE2e = undefined;
    globalThis.commaSitePermissionMenuWaitersForE2e = undefined;
  }
  current = await startScene(scene);
  Object.assign(globalThis, {
    recorderFixture: {
      ...current.fixture,
      onMainTurn,
      compressionScenario,
      stereoCompressionScenario,
      reset: (next: RecorderScene) => onMainTurn(() => start(next)),
    },
  });
}

void app.whenReady().then(() => start(sceneFromEnv()));
app.on("before-quit", () => current?.quit());
