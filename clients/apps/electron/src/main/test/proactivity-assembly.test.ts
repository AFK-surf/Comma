// Lanes T and R assembled as the app assembles them (`createElectronMainContext`, the production composition root),
// with only the machine's edge replaced: the server's `/v1/comma/proactive` (scripted behind Electron's `net.fetch`),
// the client core's topics (a signed-in personal workspace and its owner's automatic messages switch), the connector's
// device, the sensor's socket and launch (the sensor speaks its real protocol, decoded by Main's sensor session), the
// card host's process (its lines are the real bridge's), this computer's station's local admin interface (an
// in-memory HTTP station that keeps the switches, the remembered choice and the confirmations, and can hold an answer)
// and the preview window. Any wire between them that breaks fails this test.
import { duplexPair } from "node:stream";
import { createServer, type IncomingMessage, type ServerResponse } from "node:http";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it, vi } from "vitest";

const server = vi.hoisted(() => ({
  /** The server's answer to a `/v1/comma/proactive` request (method and path, the JSON body sent). */
  answer: undefined as
    | ((method: string, path: string, body: unknown) => unknown)
    | undefined,
  requests: [] as { method: string; path: string; body: unknown }[],
}));

vi.mock("electron", () => ({
  app: { getPath: () => tmpdir(), isPackaged: false },
  net: {
    fetch: async (url: string, init: RequestInit) => {
      const { pathname, search } = new URL(url);
      const body =
        init.body === undefined
          ? undefined
          : JSON.parse(new TextDecoder().decode(init.body as ArrayBuffer));
      server.requests.push({ method: init.method ?? "GET", path: pathname, body });
      const value = server.answer?.(init.method ?? "GET", `${pathname}${search}`, body);
      return value === undefined
        ? new Response(JSON.stringify({ error: "unscripted" }), { status: 404 })
        : new Response(JSON.stringify(value), {
            headers: { "content-type": "application/json" },
          });
    },
  },
  safeStorage: {
    decryptString: (buffer: Buffer) =>
      Buffer.from(buffer.toString("utf8"), "base64").toString("utf8"),
    encryptString: (plain: string) =>
      Buffer.from(Buffer.from(plain, "utf8").toString("base64"), "utf8"),
    isEncryptionAvailable: () => true,
  },
}));

// Agents' loopback control API listens on a port: not lanes T and R's, and no real socket here.
vi.mock("../modules/client-control", async (actual) => ({
  ...(await actual<typeof import("../modules/client-control")>()),
  ClientControlApiServer: {
    open: async () => ({ endpoint: "http://127.0.0.1:1", close: async () => {} }),
  },
}));

vi.mock("electron-log/main", () => ({
  default: { warn: vi.fn(), info: vi.fn(), error: vi.fn() },
}));

import {
  type NativeCommandResult,
  type ProactiveLocalRunState,
  proactivityClearLocalCliChoiceCapability,
  proactivityPickTargetDirectoryCapability,
  proactivityRefreshLocalRunCapability,
  proactivityRunOnThisMacCapability,
  proactivitySaveLocalCliChoiceCapability,
  proactivitySetLocalCliPreferenceCapability,
} from "@comma/native-bridge";
import {
  createElectronMainContext,
  registerNativeBridgeHandlersFromContext,
  type ElectronMainRuntimeDeps,
} from "../modules/electron-main.module";
import { ManualMainClock } from "../test-clock";
import * as docContext from "../proactivity/companion-context";
import { IDLE_PAUSE_MS } from "../proactivity/anchor-trigger";
import { ALLOWED_BROWSER_DOC_HOSTS } from "../proactivity/scope-and-veto";
import type { FileCardHostProcess } from "../proactivity/file-card-host-bridge";
import type { SensorLink } from "../proactivity/sensor-bridge";

const ISSUE = "https://github.com/acme/api/issues/7";
const WORKSPACE = "ws_personal";
const DEVICE = "dev_mac";
const OTHER_DEVICE = "dev_mac_2";
const SESSION = "assembly-session";
const STATION_CHOICE = "/local/proactive-cli/choice";
const frame = { x: 100, y: 80, width: 1200, height: 800 };

/** A station answer the test holds back. */
interface StationHold {
  arrived: ReturnType<typeof later<void>>;
  /** A write the station takes when it arrives, answering only later. */
  committed?: boolean;
  reply?: (refusal?: { status: number; value: unknown }) => void;
}

/** The station's key of a remembered choice: its account, workspace and device. */
function choiceKey(who: Record<string, unknown>) {
  return `${String(who.user_id)}|${String(who.workspace_id)}|${String(who.device_id)}`;
}

/** A promise the test settles by hand. */
function later<T>() {
  let resolve!: (value: T) => void;
  const promise = new Promise<T>((done) => (resolve = done));
  return { promise, resolve };
}

type Handler = (
  event: unknown,
  input?: unknown
) => Promise<NativeCommandResult<unknown>>;

const roots: string[] = [];
afterEach(() => {
  server.answer = undefined;
  server.requests.length = 0;
  for (const root of roots.splice(0)) rmSync(root, { force: true, recursive: true });
});

/**
 * The app on this test's machine edge. Its sensor reports an unlocked Mac right after its hello, as a sensor does;
 * with `reportMac: false` it says hello only, and the test reports the Mac (`environment`).
 */
async function assembled({ reportMac = true }: { reportMac?: boolean } = {}) {
  const root = mkdtempSync(join(tmpdir(), "comma-proactivity-assembly-"));
  roots.push(root);
  const clock = new ManualMainClock();
  const handlers = new Map<string, Handler>();

  // The sensor: a socket that is a pair of line queues, and a launch that connects, says hello with the token and
  // reports the Mac.
  const toSensor: Record<string, unknown>[] = [];
  let sensorSays: ((line: string) => void) | undefined;
  let accept: ((link: SensorLink) => void) | undefined;

  // The card host: the bridge's lines, and what the host says back.
  const toHost: Record<string, unknown>[] = [];
  let hostSays: ((line: string) => void) | undefined;

  // This computer's station's local admin interface, as the station keeps it: each runtime's switch, the
  // remembered choice of each (account, workspace, device), and the confirmations. A test can hold the next answer
  // to a route, and answer it later, as it wishes.
  const stationData = join(root, "station");
  mkdirSync(join(stationData, "run"), { recursive: true });
  writeFileSync(join(stationData, "run", "local-admin.address"), "/station/s\n");
  writeFileSync(join(stationData, "local-admin.token"), "station-token\n");
  const station = {
    asked: [] as { route: string; query: Record<string, string>; body: unknown }[],
    /** Each runtime's switch per (account, workspace, device): claude and dsh on, the rest off. */
    switches: new Map<string, boolean>(),
    choices: new Map<string, { runtime: string; target_dir: string }>(),
    confirmations: [] as { binding: Record<string, string> }[],
    /** Each (account, workspace, device)'s revision: one more with every grant or revoke. */
    revisions: new Map<string, number>(),
    held: new Map<string, StationHold[]>(),
    /** Holds the next request to `route` (`METHOD /path`) until the test answers it. */
    hold(route: string, options: { committed?: boolean } = {}) {
      const hold: StationHold = {
        arrived: later<void>(),
        ...(options.committed ? { committed: true } : {}),
      };
      station.held.set(route, [...(station.held.get(route) ?? []), hold]);
      return {
        /** The request reached the station. */
        arrived: hold.arrived.promise,
        /** Lets it into the station now (unless it was taken on arrival), and answers it. */
        answer: () => hold.reply?.(),
        /** Refuses it with the station's `code`; nothing of it is taken. */
        fail: (code: string) => hold.reply?.({ status: 409, value: { error: code } }),
      };
    },
  };
  const switchOn = (who: Record<string, unknown>, runtime: string) =>
    station.switches.get(`${choiceKey(who)}|${runtime}`) ??
    (runtime === "claude" || runtime === "dsh");
  /** The remembered choice while it holds: its runtime's switch on (the station's own rule). */
  const heldChoice = (who: Record<string, unknown>) => {
    const choice = station.choices.get(choiceKey(who));
    return choice && switchOn(who, choice.runtime) ? choice : null;
  };
  const stationState = (who: Record<string, unknown>) => ({
    preferences: ["claude", "codex", "cursor", "dsh"].map((runtime) => ({
      runtime,
      enabled: switchOn(who, runtime),
      available: true,
      account_source: runtime === "dsh" ? "local_cli" : "workspace",
      updated_at_ms: 1,
    })),
    choice: heldChoice(who),
    revision: station.revisions.get(choiceKey(who)) ?? 0,
  });
  /** The station's answer to a request, as `LocalCliConsent` and its local admin routes give it. */
  const stationAnswer = (
    route: string,
    query: Record<string, string>,
    body: unknown
  ): { status: number; value: unknown } => {
    const input = (body ?? query) as Record<string, unknown>;
    const who =
      (route === "POST /local/proactive-cli/confirmations"
        ? (input.binding as Record<string, unknown>)
        : input) ?? {};
    const refused = (error: string) => ({
      status: 409,
      value: { error, state: stationState(who) },
    });
    // A grant (a choice, a switch turned on) names the revision it was made against; every grant or revoke moves it.
    const revision = station.revisions.get(choiceKey(who)) ?? 0;
    const grant =
      route === `PUT ${STATION_CHOICE}` ||
      (route === "PUT /local/proactive-cli/preferences" && input.enabled === true);
    const revoke =
      route === `DELETE ${STATION_CHOICE}` ||
      (route === "PUT /local/proactive-cli/preferences" && input.enabled !== true);
    if (grant && input.revision !== revision) return refused("stale_write");
    if (grant || revoke) station.revisions.set(choiceKey(who), revision + 1);
    const ok = (value: Record<string, unknown>) => ({
      status: 200,
      value: { ...value, state: stationState(who) },
    });
    switch (route) {
      case "GET /local/proactive-cli/preferences":
        return ok({ preferences: stationState(who).preferences });
      case "PUT /local/proactive-cli/preferences":
        station.switches.set(
          `${choiceKey(who)}|${String(input.runtime)}`,
          input.enabled === true
        );
        return ok({
          runtime: input.runtime,
          enabled: input.enabled,
          available: true,
          account_source: null,
          updated_at_ms: 1,
        });
      case `GET ${STATION_CHOICE}`:
        return ok({ choice: heldChoice(who) });
      case `PUT ${STATION_CHOICE}`: {
        const choice = {
          runtime: String(input.runtime),
          target_dir: String(input.target_dir),
        };
        station.choices.set(choiceKey(who), choice);
        return ok({ choice });
      }
      case `DELETE ${STATION_CHOICE}`:
        station.choices.delete(choiceKey(who));
        return ok({ choice: null });
      case "POST /local/proactive-cli/confirmations": {
        const binding = input.binding as Record<string, string>;
        // A run with the remembered choice: only while the station holds that same one, in this same step.
        if (input.remembered === true) {
          const choice = heldChoice(who);
          if (
            !choice ||
            choice.runtime !== binding.runtime ||
            choice.target_dir !== binding.target_dir
          )
            return refused("confirmation_required");
        }
        station.confirmations.push({ binding });
        return ok({ ok: true });
      }
      default:
        return { status: 404, value: { error: "unknown" } };
    }
  };
  /** A request another app instance, or another scope, brings the station directly. */
  const direct = (route: string, body: Record<string, unknown>) =>
    stationAnswer(route, {}, body);
  const stationServer = createServer(
    (request: IncomingMessage, response: ServerResponse) => {
      const chunks: Buffer[] = [];
      request.on("data", (chunk: Buffer) => chunks.push(chunk));
      request.on("end", () => {
        const url = new URL(request.url ?? "/", "http://station");
        const route = `${request.method} ${url.pathname}`;
        const query = Object.fromEntries(url.searchParams);
        const text = Buffer.concat(chunks).toString("utf8");
        const body = text ? (JSON.parse(text) as unknown) : undefined;
        station.asked.push({ route, query, body });
        const reply = ({ status, value }: { status: number; value: unknown }) => {
          if (response.destroyed) return;
          response.writeHead(status, { "content-type": "application/json" });
          response.end(JSON.stringify(value));
        };
        const hold = station.held.get(route)?.shift();
        if (!hold) return reply(stationAnswer(route, query, body));
        // A read answers what the station held when asked; so does a write taken on arrival (`committed`).
        // Any other write reaches the station only when the test lets it in.
        const taken =
          request.method === "GET" || hold.committed
            ? stationAnswer(route, query, body)
            : undefined;
        hold.reply = (refusal) =>
          reply(refusal ?? taken ?? stationAnswer(route, query, body));
        hold.arrived.resolve();
      });
    }
  );

  // The connector's devices: this computer is a device of the workspace, until the test says otherwise.
  const devices = { current: DEVICE, revision: 1 };
  let scopesChanged: ((snapshot: unknown) => void) | undefined;
  const scopeSnapshot = () => ({
    revision: devices.revision,
    scopes: [
      {
        workspaceId: WORKSPACE,
        available: true,
        scope: "" as const,
        deviceId: devices.current,
      },
    ],
  });
  // The client core's topics, as the test changes them.
  const topics = new Map<string, ((value: unknown) => void)[]>();
  const folders: string[] = [];

  const previewWindow = { open: vi.fn(), close: vi.fn() };
  let previewClosed: (() => void) | undefined;
  const openTask = vi.fn();
  const app = await createElectronMainContext({
    appPreferencesFilePath: join(root, "app-preferences.json"),
    appPreferencesPlatform: {
      authorizeSystemNotifications: vi.fn(async () => true),
      getLaunchAtLogin: vi.fn(() => ({ enabled: false })),
      getSystemNotificationsStatus: vi.fn(() => "available" as const),
      setLaunchAtLogin: vi.fn((enabled: boolean) => ({ enabled })),
      setShowInDock: vi.fn(),
      setShowInMenuBar: vi.fn(),
    },
    appVersion: "0.0.1",
    authApiBaseUrl: "https://salix.test",
    clock,
    devServerUrl: undefined,
    getOperatingSystem: () => "macos",
    ipcMain: {
      handle: (channel: string, handler: unknown) =>
        handlers.set(channel, handler as Handler),
      removeHandler: (channel: string) => handlers.delete(channel),
      on: (channel: string, listener: unknown) =>
        handlers.set(channel, listener as Handler),
      removeAllListeners: (channel: string) => handlers.delete(channel),
    } as ElectronMainRuntimeDeps["ipcMain"],
    isDevelopment: false,
    localFileIndexRoot: join(root, "local-file-index"),
    notch: {
      close: vi.fn(async () => ({ type: "ack", payload: { method: "close" } })),
      hide: vi.fn(async () => ({ type: "ack", payload: { method: "hide" } })),
      open: vi.fn(async () => ({ type: "ack", payload: { method: "open" } })),
      preview: vi.fn(async () => ({ type: "ack", payload: { method: "preview" } })),
      pulse: vi.fn(async () => ({ type: "ack", payload: { method: "pulse" } })),
      setPresentation: vi.fn(),
      show: vi.fn(async () => ({ type: "ack", payload: { method: "show" } })),
      status: vi.fn(async () => ({ available: true, running: false })),
      stop: vi.fn(async () => ({ type: "ack", payload: { method: "stop" } })),
      toggle: vi.fn(async () => ({ type: "ack", payload: { method: "toggle" } })),
      update: vi.fn(async () => ({ type: "ack", payload: { method: "update" } })),
    },
    openExternalUrl: vi.fn(async () => undefined),
    resolveDownloadsDirectory: () => join(root, "downloads"),
    openDownloadedFilePath: vi.fn(async () => ""),
    revealDownloadedFilePath: vi.fn(),
    readClipboardImage: async () => null,
    readClipboardText: vi.fn(async () => ""),
    writeClipboardImage: vi.fn(async () => true),
    writeClipboardText: vi.fn(async () => {}),
    secureSessionFilePath: join(root, "secure-session.bin"),
    windowAppearance: { setResolvedTheme: vi.fn((theme) => theme) },
    startupSession: {
      audience: "https://salix.test",
      email: "ada@comma.test",
      expiresAtEpochSeconds: 4_102_444_800,
      sessionId: SESSION,
      token: "assembly-secret",
      // The seed's placeholder: the core names the real user when it starts.
      userId: "startup-placeholder",
    },
    stationData,
    connectLocalStation: () => {
      const [client, side] = duplexPair();
      stationServer.emit("connection", side);
      return client;
    },
    // The client core: a signed-in personal workspace whose owner has automatic messages on.
    createCoreHost: ({ session }) =>
      ({
        start() {
          const base = session.state();
          const generation = base.generation + 1;
          session.gate(
            {
              authority: base.authority,
              cleanup: base.cleanup,
              contractVersion: base.contractVersion,
              generation,
              phase: "signed_in" as const,
              principal: {
                displayName: "Ada",
                email: "ada@comma.test",
                userId: "user_ada",
              },
              revision: base.revision + 1,
              session: {
                audience: "https://salix.test",
                expiresAtEpochSeconds: 4_102_444_800,
                sessionId: SESSION,
              },
            },
            {
              audience: "https://salix.test",
              authorityInstanceId: base.authority.authorityInstanceId,
              generation,
              sessionId: SESSION,
            }
          );
        },
        close() {},
        driveChanged() {},
        setVoiceCall() {},
        setMeeting() {},
        voiceCallEvent() {},
        meetingEvent() {},
        onExit: () => () => {},
        attach: () => () => {},
        client() {
          return {
            onRejoin: () => () => {},
            subscribe(topic: { topic: string }, onValue: (value: unknown) => void) {
              topics.set(topic.topic, [...(topics.get(topic.topic) ?? []), onValue]);
              if (topic.topic === "workspace")
                onValue({
                  status: "ready",
                  workspace: { id: WORKSPACE, kind: "standard", name: "Ada" },
                });
              // The server's Proactivity flag is on for the account.
              if (topic.topic === "workspaces")
                onValue({
                  status: "ready",
                  workspaces: [
                    {
                      id: WORKSPACE,
                      groupId: "grp_home",
                      name: "Ada",
                      kind: "standard",
                    },
                  ],
                  proactivityEnabled: true,
                });
              if (topic.topic === "proactive")
                onValue({ kind: "ready", groupId: "grp_home", enabled: true });
              return () => {};
            },
            async call() {
              return {};
            },
          };
        },
      }) as unknown as ReturnType<
        NonNullable<ElectronMainRuntimeDeps["createCoreHost"]>
      >,
    // The connector: this computer is a device of the workspace.
    connectorRuntime: {
      close: async () => {},
      prewarm: () => {},
      recycle: () => {},
      scopeSnapshot,
      onScopeStateChanged: (listener: (snapshot: unknown) => void) => {
        scopesChanged = listener;
        return () => (scopesChanged = undefined);
      },
      scope: async () => {
        throw new Error("unused");
      },
      setScope: async () => {
        throw new Error("unused");
      },
      registrationTarget: async () => null,
    } as unknown as ElectronMainRuntimeDeps["connectorRuntime"],
    proactivity: {
      prepareHelperApp: async () => "/Applications/Comma Computer Use.app",
      cardHostPath: "/x/ProactiveFileCardHost",
      pickDocFolder: async () => "/",
      createThumbnail: async () => ({
        isEmpty: () => true,
        toPNG: () => Buffer.alloc(0),
      }),
      machine: {
        openSensorListener: async (_parent, onConnection) => {
          accept = onConnection;
          return { socketPath: "/sensor/s", close: async () => {} };
        },
        launchSensor: async ({ token }) => {
          accept?.({
            write: (line) => void toSensor.push(JSON.parse(line)),
            onLine: (listener) => (sensorSays = listener),
            onClose: () => {},
            close: () => {},
          });
          sensorSays?.(
            JSON.stringify({
              type: "hello",
              token,
              protocol: 2,
              pid: 7,
              accessibilityGranted: true,
            })
          );
          if (reportMac) environment();
        },
        spawnCardHost: (): FileCardHostProcess => ({
          write: (line) => void toHost.push(JSON.parse(line)),
          onLine: (listener) => {
            hostSays = listener;
            listener(JSON.stringify({ type: "ready" }));
          },
          onExit: () => {},
          kill: () => {},
        }),
        watchFiles: () => () => {},
      },
      proposals: {
        fallbackRect: () => ({ x: 0, y: 25, width: 1440, height: 875 }),
        chooseSavePath: async () => null,
        openExternal: async () => {},
        createPreviewWindow: (onClosed: () => void) => {
          previewClosed = onClosed;
          return previewWindow;
        },
        openTask,
        // The folder chooser: the next folder the test put here, or cancelled.
        chooseDirectory: async () => folders.shift() ?? null,
      },
    },
  });

  // The windows that call in: the main window (Settings) and the draft preview.
  const main = { sender: { id: 403 }, senderFrame: { url: "assets://./#/" } };
  const preview = {
    sender: { id: 410 },
    senderFrame: { url: "assets://./#/proactive-preview" },
  };
  for (const [id, role, webContentsId] of [
    ["win_main", "main-window", 403],
    ["win_proactive_preview", "proactive-preview-window", 410],
  ] as const)
    app.webContentsRegistry.registerWindow({
      id,
      role,
      window: { webContents: { id: webContentsId, send: () => {} } },
    });
  registerNativeBridgeHandlersFromContext(app);
  const invoke = async (channel: string, event: unknown, input?: unknown) => {
    const handler = handlers.get(channel);
    if (!handler) throw new Error(`No native handler for ${channel}.`);
    // A local run command goes in as a window sends it: through its leaf's own input schema first.
    const leaf = localRunLeaves.get(channel);
    const result = await handler(event, leaf ? leaf.input.parse(input) : input);
    if (!result.ok) throw new Error(`${channel}: ${JSON.stringify(result)}`);
    return result.value;
  };
  /** Lets what is on its way run (the clock does not move). */
  const settle = async () => {
    for (let i = 0; i < 20; i++) await clock.advanceTo(clock.now());
  };

  // Settings turns the sensor on; it starts, says hello and gets Main's configure.
  await invoke("comma:app-preferences:update", main, {
    clientSettings: { proactivity: { sensorEnabled: true } },
  });
  await settle();

  /** The sensor's report of the Mac: unlocked, signed in, not sharing the screen. */
  function environment() {
    sensorSays?.(
      JSON.stringify({
        type: "environment",
        locked: false,
        sessionActive: true,
        screenSharing: false,
        accessibilityGranted: true,
        computerUseActive: false,
      })
    );
  }
  /** The sensor's focus line as it encodes it: Safari in front on `url`, in window `windowId`, nothing read. */
  const focus = (windowId: number, url: string | null) =>
    sensorSays?.(
      JSON.stringify({
        type: "focus",
        seq: windowId,
        app: { bundleId: "com.apple.Safari", name: "Safari", pid: 9 },
        window: {
          windowId,
          title: "acme/api #7",
          frame,
          documentPath: null,
          // Vetoed (no composer in a browser): the sensor withholds the page's origin, never its anchor.
          pageOrigin: null,
          ...(url ? { anchorUrl: url } : {}),
          fullscreen: false,
        },
        element: null,
        cjkInputSource: false,
        focusChangeEpoch: windowId,
        elementHash: null,
        veto: "not_allowlisted",
      })
    );
  const shown = () =>
    toHost.filter((line) => line.type === "showProposals").at(-1) as
      | { items: Record<string, unknown>[] }
      | undefined;
  return {
    app,
    clock,
    invoke,
    settle,
    focus,
    environment,
    shown,
    hostSays: (message: unknown) => hostSays?.(JSON.stringify(message)),
    sensorLine: (message: unknown) => sensorSays?.(JSON.stringify(message)),
    toHost,
    toSensor,
    previewWindow,
    /** The person closes the preview window. */
    closePreview: () => previewClosed?.(),
    openTask,
    station: Object.assign(station, { direct }),
    folders,
    preview,
    main,
    /** The connector now names `deviceId` as this computer's device in the workspace. */
    moveDevice: (deviceId: string) => {
      devices.current = deviceId;
      devices.revision++;
      scopesChanged?.(scopeSnapshot());
    },
    /** The client core now says the app is in `workspaceId` (no device of this computer there). */
    moveWorkspace: (workspaceId: string) => {
      for (const onValue of topics.get("workspace") ?? [])
        onValue({
          status: "ready",
          workspace: {
            id: workspaceId,
            kind: "standard",
            name: workspaceId === WORKSPACE ? "Ada" : "Other",
          },
        });
    },
    /** The scope a window draws from Main's snapshot now: what its commands name. */
    origin: async () => {
      await settle();
      const scope = (
        (await invoke("comma:proactivity:local-run", main)) as ProactiveLocalRunState
      ).scope!;
      return {
        workspaceId: scope.workspaceId,
        deviceId: scope.deviceId,
        userId: scope.userId,
        scopeEpoch: scope.scopeEpoch,
      };
    },
    /** Main's local run snapshot, as a window reads it. */
    localRun: () =>
      invoke("comma:proactivity:local-run", main) as Promise<ProactiveLocalRunState>,
  };
}

/** The local run commands by channel: what a window sends them passes their leaf's input schema. */
const localRunLeaves = new Map<
  string,
  { input: { parse: (input: unknown) => unknown } }
>(
  [
    proactivityRefreshLocalRunCapability,
    proactivitySetLocalCliPreferenceCapability,
    proactivityPickTargetDirectoryCapability,
    proactivitySaveLocalCliChoiceCapability,
    proactivityClearLocalCliChoiceCapability,
    proactivityRunOnThisMacCapability,
  ].map((leaf) => [leaf.channel, leaf])
);

const proposalWire = (over: Record<string, unknown> = {}) => ({
  key: "mail-t",
  lane: "T",
  root_key: "rk1:0123456789abcdef0123456789abcdef",
  intent_epoch: "ie-1",
  title: "API returns 500 when an invoice has no line items",
  source_kind: "github",
  expires_at_ms: 4_102_444_800_000,
  ...over,
});

type Assembled = Awaited<ReturnType<typeof assembled>>;
type Origin = Awaited<ReturnType<Assembled["origin"]>>;
/** Settings' Save of `runtime` in `dir`, against the revision its window draws now. */
async function save(t: Assembled, origin: Origin, dir: string, runtime = "claude") {
  return t.invoke("comma:proactivity:save-local-cli-choice", t.main, {
    ...origin,
    runtime,
    targetDir: dir,
    revision: (await t.localRun()).revision,
  });
}

/** Settings remembers `runtime` in `dir`. */
async function remember(t: Assembled, origin: Origin, runtime: string, dir: string) {
  expect(await save(t, origin, dir, runtime)).toEqual({ ok: true });
}

/** The preview's run of draft-1 (rev 2) in `/Users/ada/src/api` with the remembered choice it shows. */
function rememberedRun(
  t: Assembled,
  origin: Origin,
  over: Record<string, unknown> = {}
) {
  return t.invoke("comma:proactivity:run-on-this-mac", t.preview, {
    ...origin,
    draftId: "draft-1",
    draftRev: 2,
    runtime: "claude",
    targetDir: "/Users/ada/src/api",
    mode: "remembered",
    ...over,
  });
}

/** The preview dialog's Run of draft-1, against the revision its window draws now. */
async function confirmedRun(
  t: Assembled,
  origin: Origin,
  over: Record<string, unknown> = {}
) {
  return rememberedRun(t, origin, {
    mode: "confirmed",
    revision: (await t.localRun()).revision,
    ...over,
  });
}

describe("lanes T and R, assembled", () => {
  it("saves a confirmed native selection and prevents re-adding it after removal", async () => {
    const t = await assembled();
    const path = "/Users/lin/Notes";
    const selection = vi
      .spyOn(docContext, "authorizedDocFolder")
      .mockResolvedValueOnce(path);
    const saveFolders = (authorizedDocRoots: string[]) =>
      t.invoke("comma:app-preferences:update", t.main, {
        clientSettings: { proactivity: { authorizedDocRoots } },
      });
    try {
      expect(
        await t.invoke("comma:proactivity:pick-authorized-doc-folder", t.main, {})
      ).toEqual({ path });
      await expect(saveFolders([path])).resolves.toMatchObject({
        clientSettings: { proactivity: { authorizedDocRoots: [path] } },
      });
      await saveFolders([]);
      await expect(saveFolders([path])).rejects.toThrow();
    } finally {
      selection.mockRestore();
      await t.app.close();
    }
  });

  it("refuses the disk root through the native picker and a direct preference patch", async () => {
    const t = await assembled();
    try {
      expect(
        await t.invoke("comma:proactivity:pick-authorized-doc-folder", t.main, {})
      ).toBeNull();
      await expect(
        t.invoke("comma:app-preferences:update", t.main, {
          clientSettings: { proactivity: { authorizedDocRoots: ["/"] } },
        })
      ).rejects.toThrow();
    } finally {
      await t.app.close();
    }
  });

  it("T: a GitHub issue left in Safari proposes a Task; Create Task makes it in the sandbox, and Open opens it", async () => {
    const t = await assembled({ reportMac: false });
    try {
      // Main told the sensor to name anchors in Safari and read only allowlisted browser document hosts (non-allowlisted sites remain unread).
      const configure = t.toSensor.find((line) => line.type === "configure") as
        | { browserBundleIds: string[]; allowedBrowserOriginHosts: string[] }
        | undefined;
      expect(configure?.browserBundleIds).toContain("com.apple.Safari");
      expect(configure?.allowedBrowserOriginHosts).toEqual([
        ...ALLOWED_BROWSER_DOC_HOSTS,
      ]);

      server.answer = (method, path) => {
        if (method === "POST" && path === "/v1/comma/proactive/anchor-trigger")
          return { ok: true, skipped_reason: null, proposal: proposalWire() };
        if (method === "POST" && path === "/v1/comma/proactive/proposals/mail-t/apply")
          return {
            ok: true,
            task_id: "task-1",
            conversation_id: "conv-1",
            group_id: "grp_home",
          };
        return undefined;
      };
      // As a sensor starts: a focus before its first report of the Mac is taken as on a locked Mac and proposes
      // nothing; after the report it samples the focus again.
      t.focus(1, ISSUE);
      t.focus(2, null);
      await t.settle();
      expect(server.requests.filter((r) => r.path.endsWith("/anchor-trigger"))).toEqual(
        []
      );
      t.environment();
      t.focus(1, ISSUE);
      t.focus(2, null);
      await t.settle();
      const trigger = server.requests.find((r) => r.path.endsWith("/anchor-trigger"));
      expect(trigger?.body).toMatchObject({
        workspace_id: WORKSPACE,
        anchor_type: "github",
        anchor_key: "github:acme/api/issues/7",
        device_id: DEVICE,
      });
      expect(t.shown()?.items).toMatchObject([
        { mailKey: "mail-t", lane: "T", primaryActionLabel: "Create Task" },
      ]);

      t.hostSays({
        type: "proposalAction",
        action: "apply",
        itemId: "mail-t#0",
        mailKey: "mail-t",
      });
      await t.settle();
      expect(server.requests.find((r) => r.path.endsWith("/apply"))?.body).toEqual({
        workspace_id: WORKSPACE,
        lane: "T",
        intent_epoch: "ie-1",
        mode: "task",
        target: { kind: "sandbox" },
      });
      expect(t.shown()?.items).toMatchObject([{ mailKey: "mail-t", state: "created" }]);

      t.hostSays({ type: "proposalAction", action: "open_task", itemId: "mail-t#0" });
      await t.settle();
      expect(t.openTask).toHaveBeenCalledExactlyOnceWith({
        workspaceId: WORKSPACE,
        groupId: "grp_home",
        conversationId: "conv-1",
      });
    } finally {
      await t.app.close();
    }
  });

  it("R: a pause at the issue shows its PRD draft; Preview opens the window on it, and its Convert to Task makes it in the sandbox", async () => {
    const t = await assembled();
    try {
      server.answer = (method, path) => {
        if (method === "POST" && path === "/v1/comma/proactive/proposals/claim")
          return {
            ok: true,
            skipped_reason: null,
            proposal: proposalWire({
              key: "mail-r",
              lane: "R",
              draft_id: "draft-1",
              draft_rev: 2,
              title: "API fix PRD",
            }),
          };
        if (
          method === "GET" &&
          path.startsWith("/v1/comma/proactive/drafts/draft-1/preview")
        )
          return {
            draft_id: "draft-1",
            draft_rev: 2,
            row_generation: 1,
            root_key: "rk1:0123456789abcdef0123456789abcdef",
            mail_key: "mail-r",
            intent_epoch: "ie-1",
            title: "API fix PRD",
            body_markdown: "# API fix\n",
            evidence_rev: "ev-1",
            valid_until_ms: t.clock.now() + 60_000,
            expires_at_ms: t.clock.now() + 86_400_000,
            snapshot_at_ms: t.clock.now(),
            stale_unverified: false,
            discussion_updated: false,
            contributing_sources: [],
          };
        if (method === "POST" && path === "/v1/comma/proactive/proposals/mail-r/apply")
          return {
            ok: true,
            task_id: "task-2",
            conversation_id: "conv-2",
            group_id: "grp_home",
          };
        return undefined;
      };
      t.focus(1, ISSUE);
      await t.clock.advanceTo(t.clock.now() + IDLE_PAUSE_MS);
      await t.settle();
      expect(t.shown()?.items).toMatchObject([
        {
          mailKey: "mail-r",
          lane: "R",
          draftId: "draft-1",
          primaryActionLabel: "Preview",
        },
      ]);

      t.hostSays({
        type: "proposalAction",
        action: "pop_out",
        itemId: "mail-r#2",
        mailKey: "mail-r",
      });
      await t.settle();
      expect(t.previewWindow.open).toHaveBeenCalled();
      const state = (await t.invoke("comma:proactivity:active-preview", t.preview)) as {
        status: string;
        draftId?: string;
        preview?: { bodyMarkdown: string };
      };
      expect(state).toMatchObject({
        status: "open",
        draftId: "draft-1",
        preview: { bodyMarkdown: "# API fix\n" },
      });

      expect(
        await t.invoke("comma:proactivity:apply-proposal", t.preview, {
          workspaceId: WORKSPACE,
          mailKey: "mail-r",
          lane: "R",
          draftId: "draft-1",
          draftRev: 2,
          intentEpoch: "ie-1",
          target: { kind: "sandbox" },
        })
      ).toMatchObject({ ok: true, conversationId: "conv-2" });
      expect(
        server.requests.find((r) => r.path.endsWith("/mail-r/apply"))?.body
      ).toEqual({
        workspace_id: WORKSPACE,
        lane: "R",
        draft_id: "draft-1",
        draft_rev: 2,
        intent_epoch: "ie-1",
        mode: "task",
        target: { kind: "sandbox" },
      });
      expect(t.openTask).toHaveBeenCalledExactlyOnceWith({
        workspaceId: WORKSPACE,
        groupId: "grp_home",
        conversationId: "conv-2",
      });
    } finally {
      await t.app.close();
    }
  });

  // Run on this Mac (REQ-GOV-05): every command names its origin; an answer that comes late rebuilds nothing.
  const API = "/Users/ada/src/api";

  /** The R draft opened in the preview window, as its row's Preview opens it. */
  async function previewOpen(t: Awaited<ReturnType<typeof assembled>>) {
    server.answer = (method, path) => {
      if (
        method === "GET" &&
        path.startsWith("/v1/comma/proactive/drafts/draft-1/preview")
      )
        return {
          draft_id: "draft-1",
          draft_rev: 2,
          row_generation: 1,
          root_key: "rk1:0123456789abcdef0123456789abcdef",
          mail_key: "mail-r",
          intent_epoch: "ie-1",
          title: "API fix PRD",
          body_markdown: "# API fix\n",
          evidence_rev: "ev-1",
          valid_until_ms: t.clock.now() + 60_000,
          expires_at_ms: t.clock.now() + 86_400_000,
          snapshot_at_ms: t.clock.now(),
          stale_unverified: false,
          discussion_updated: false,
          contributing_sources: [],
        };
      return undefined;
    };
    await t.invoke("comma:proactivity:preview-draft", t.preview, {
      workspaceId: WORKSPACE,
      draftId: "draft-1",
    });
    await t.settle();
  }

  const choicePuts = (t: Awaited<ReturnType<typeof assembled>>) =>
    t.station.asked
      .filter((asked) => asked.route === `PUT ${STATION_CHOICE}`)
      .map((asked) => asked.body as Record<string, string>);

  it("on this Mac: the snapshot is the current scope's; the folder goes to the window, and the dialog's Run remembers, confirms once and makes the Task here", async () => {
    const t = await assembled();
    try {
      const ORIGIN = await t.origin();
      await t.settle();
      expect(await t.localRun()).toMatchObject({
        scope: { workspaceId: WORKSPACE, deviceId: DEVICE, userId: "user_ada" },
        status: "ready",
        choice: null,
      });
      await previewOpen(t);
      server.answer = (method, path) =>
        method === "POST" && path === "/v1/comma/proactive/proposals/mail-r/apply"
          ? {
              ok: true,
              task_id: "task-3",
              conversation_id: "conv-3",
              group_id: "grp_home",
            }
          : undefined;
      t.folders.push(API);
      expect(
        await t.invoke("comma:proactivity:pick-target-directory", t.preview, ORIGIN)
      ).toEqual({ ok: true, targetDir: API });
      expect(await confirmedRun(t, ORIGIN, { runtime: "dsh" })).toEqual({ ok: true });
      expect(t.station.confirmations).toMatchObject([
        {
          binding: {
            user_id: "user_ada",
            workspace_id: WORKSPACE,
            device_id: DEVICE,
            runtime: "dsh",
            target_dir: API,
          },
        },
      ]);
      const apply = server.requests.find((r) => r.path.endsWith("/mail-r/apply"))
        ?.body as {
        target: Record<string, unknown>;
      };
      expect(apply.target).toMatchObject({
        kind: "station",
        device_id: DEVICE,
        runtime: "dsh",
        target_dir: API,
      });
      expect(apply.target.action_generation).toMatch(/^lcg_[0-9a-f]{32}$/);
      expect((await t.localRun()).choice).toEqual({ runtime: "dsh", targetDir: API });
    } finally {
      await t.app.close();
    }
  });

  it("R6–R9 · across workspaces: a Run whose save answers after the app moved to another workspace is dropped, confirms nothing and shows nothing", async () => {
    const t = await assembled();
    try {
      const ORIGIN = await t.origin();
      await previewOpen(t);
      const saving = t.station.hold(`PUT ${STATION_CHOICE}`);
      const submitted = confirmedRun(t, ORIGIN);
      await saving.arrived;
      t.moveWorkspace("ws_other");
      await t.settle();
      saving.answer();
      expect(await submitted).toEqual({ ok: false, errorCode: "aborted" });
      await t.settle();
      expect(t.station.confirmations).toEqual([]);
      expect(server.requests.filter((r) => r.path.endsWith("/apply"))).toEqual([]);
      // No device of this computer in the other workspace: no local run there.
      expect(await t.localRun()).toEqual({ scope: null });
    } finally {
      await t.app.close();
    }
  });

  it("R6–R9 · D1 → D2: a Settings save for D1 that fails after the connector named D2 writes nothing for D2", async () => {
    const t = await assembled();
    try {
      const ORIGIN = await t.origin();
      await t.settle();
      const saving = t.station.hold(`PUT ${STATION_CHOICE}`);
      const submitted = save(t, ORIGIN, "/sample/A");
      await saving.arrived;
      // Same account, same workspace: the connector now names D2 for this computer.
      t.moveDevice(OTHER_DEVICE);
      await t.settle();
      expect(await t.localRun()).toMatchObject({ scope: { deviceId: OTHER_DEVICE } });
      saving.fail("station_unavailable");
      expect(await submitted).toEqual({ ok: false, errorCode: "aborted" });
      await t.settle();
      // D1's entry cannot save on D2.
      expect(await save(t, ORIGIN, "/sample/A")).toEqual({
        ok: false,
        errorCode: "stale_workspace",
      });
      expect(choicePuts(t)).toEqual([
        expect.objectContaining({ device_id: DEVICE, target_dir: "/sample/A" }),
      ]);
    } finally {
      await t.app.close();
    }
  });

  it("R6–R9 · a Settings save the station refuses answers why, and remembers nothing", async () => {
    const t = await assembled();
    try {
      const ORIGIN = await t.origin();
      await t.settle();
      const refused = t.station.hold(`PUT ${STATION_CHOICE}`);
      const submitted = save(t, ORIGIN, "/sample/A");
      await refused.arrived;
      refused.fail("target_dir_missing");
      expect(await submitted).toEqual({ ok: false, errorCode: "target_dir_missing" });
      expect((await t.localRun()).choice).toBeNull();
    } finally {
      await t.app.close();
    }
  });

  it("R6–R9 · a remembered choice revoked: after Forget, the run the preview showed asks again and confirms nothing, and a read begun before brings nothing back", async () => {
    const t = await assembled();
    try {
      const ORIGIN = await t.origin();
      await t.settle();
      await remember(t, ORIGIN, "claude", API);
      expect((await t.localRun()).choice).toEqual({
        runtime: "claude",
        targetDir: API,
      });
      await previewOpen(t);

      // A read on its way (it saw the choice) while Settings forgets it.
      const reading = t.station.hold("GET /local/proactive-cli/preferences");
      const refreshed = t.invoke(
        "comma:proactivity:refresh-local-run",
        t.preview,
        ORIGIN
      );
      await reading.arrived;
      const forgot = t.invoke(
        "comma:proactivity:clear-local-cli-choice",
        t.main,
        ORIGIN
      );
      await t.settle();
      reading.answer();
      await refreshed;
      expect(await forgot).toEqual({ ok: true });
      await t.settle();
      expect((await t.localRun()).choice).toBeNull();

      // The preview still shows Claude in that folder; its Convert asks again, and nothing runs.
      expect(await rememberedRun(t, ORIGIN)).toEqual({
        ok: false,
        errorCode: "confirmation_required",
      });
      expect(t.station.confirmations).toEqual([]);
      expect(server.requests.filter((r) => r.path.endsWith("/apply"))).toEqual([]);
    } finally {
      await t.app.close();
    }
  });

  it("2b R1 #4 · a Save the station took whose answer comes late is followed by the Forget pressed meanwhile: the snapshot and the station are both empty", async () => {
    const t = await assembled();
    try {
      const ORIGIN = await t.origin();
      await t.settle();
      // The station takes the Save when it arrives; its answer is held.
      const saving = t.station.hold(`PUT ${STATION_CHOICE}`, { committed: true });
      const saved = save(t, ORIGIN, API);
      await saving.arrived;
      expect(t.station.choices.size).toBe(1);
      // Forget is pressed meanwhile: it reaches the station after the Save, in the order they were made.
      const forgot = t.invoke(
        "comma:proactivity:clear-local-cli-choice",
        t.main,
        ORIGIN
      );
      await t.settle();
      saving.answer();
      expect(await saved).toEqual({ ok: true });
      expect(await forgot).toEqual({ ok: true });
      await t.settle();
      expect((await t.localRun()).choice).toBeNull();
      expect(t.station.choices.size).toBe(0);
    } finally {
      await t.app.close();
    }
  });

  // Astra's PR 2b R2: the station alone holds the remembered choice, per account, workspace and device, and one
  // window's leaving and coming back does not end a write already sent. Each order below takes the station's writes
  // and their answers apart.

  /** The app leaves the workspace and comes back to it: another entry of the same scope. */
  async function reenter(t: Assembled) {
    t.moveWorkspace("ws_other");
    await t.settle();
    t.moveWorkspace(WORKSPACE);
    return t.origin();
  }

  /** What the station holds for this account, workspace and device. */
  const stationChoice = (t: Assembled) =>
    t.station.choices.get(`user_ada|${WORKSPACE}|${DEVICE}`) ?? null;

  const applies = () => server.requests.filter((r) => r.path.endsWith("/apply"));

  it("2b R2 · a Forget sent before leaving, which the station takes before this run's confirmation, stops the run: confirmation_required, no Task", async () => {
    const t = await assembled();
    try {
      const first = await t.origin();
      await remember(t, first, "claude", API);
      // Forget leaves this entry; the station has not taken it yet.
      const forgetting = t.station.hold(`DELETE ${STATION_CHOICE}`);
      const forgot = t.invoke(
        "comma:proactivity:clear-local-cli-choice",
        t.main,
        first
      );
      await forgetting.arrived;
      const again = await reenter(t);
      await previewOpen(t);
      // The new preview shows the choice and runs with it; its confirmation is taken when it arrives.
      const confirming = t.station.hold("POST /local/proactive-cli/confirmations", {
        committed: true,
      });
      const running = rememberedRun(t, again);
      await t.settle();
      // The old Forget reaches the station now, before any answer of this run's confirmation.
      forgetting.answer();
      await forgot;
      await t.settle();
      confirming.answer();
      expect(await running).toEqual({ ok: false, errorCode: "confirmation_required" });
      await t.settle();
      expect(applies()).toEqual([]);
      expect(stationChoice(t)).toBeNull();
      expect((await t.localRun()).choice).toBeNull();
    } finally {
      await t.app.close();
    }
  });

  it("2b R2 · a Save sent before leaving, which the station takes after the new Forget, never brings the folder back", async () => {
    const t = await assembled();
    try {
      const first = await t.origin();
      // The Save leaves this entry; the station has not taken it yet.
      const saving = t.station.hold(`PUT ${STATION_CHOICE}`);
      const saved = save(t, first, API);
      await saving.arrived;
      const again = await reenter(t);
      const forgot = t.invoke(
        "comma:proactivity:clear-local-cli-choice",
        t.main,
        again
      );
      await t.settle();
      // The old Save reaches the station only now.
      saving.answer();
      await saved;
      expect(await forgot).toEqual({ ok: true });
      await t.settle();
      expect(stationChoice(t)).toBeNull();
      expect((await t.localRun()).choice).toBeNull();
      await t.invoke("comma:proactivity:refresh-local-run", t.main, again);
      await t.settle();
      expect((await t.localRun()).choice).toBeNull();
    } finally {
      await t.app.close();
    }
  });

  it("2b R2 · a Save Main gave up on, which reaches the station after the Forget that followed it, is refused: empty before and after a read", async () => {
    const t = await assembled();
    try {
      const origin = await t.origin();
      const saving = t.station.hold(`PUT ${STATION_CHOICE}`);
      const saved = save(t, origin, API);
      await saving.arrived;
      // The station does not answer in time: Main gives the Save up.
      await t.clock.advanceTo(t.clock.now() + 3_000);
      await t.settle();
      expect(((await saved) as { ok: boolean }).ok).toBe(false);
      expect(
        await t.invoke("comma:proactivity:clear-local-cli-choice", t.main, origin)
      ).toEqual({ ok: true });
      // Any number of writes of other scopes, and another instance's Forget of this one, come between.
      for (let i = 0; i < 70; i++)
        t.station.direct(`DELETE ${STATION_CHOICE}`, {
          user_id: `user_${i}`,
          workspace_id: WORKSPACE,
          device_id: DEVICE,
        });
      t.station.direct(`DELETE ${STATION_CHOICE}`, {
        user_id: "user_ada",
        workspace_id: WORKSPACE,
        device_id: DEVICE,
      });
      // The given-up Save reaches the station only now.
      saving.answer();
      await t.settle();
      expect(stationChoice(t)).toBeNull();
      expect((await t.localRun()).choice).toBeNull();
      await t.invoke("comma:proactivity:refresh-local-run", t.main, origin);
      await t.settle();
      expect((await t.localRun()).choice).toBeNull();
    } finally {
      await t.app.close();
    }
  });

  it("2b R2 · a switch turned off and on again shows the remembered choice the station holds again, with no read", async () => {
    const t = await assembled();
    try {
      const origin = await t.origin();
      await remember(t, origin, "claude", API);
      for (const enabled of [false, true])
        expect(
          await t.invoke("comma:proactivity:set-local-cli-preference", t.main, {
            ...origin,
            runtime: "claude",
            enabled,
            // Turning on is a grant: it names the revision of the snapshot the switch is drawn in.
            ...(enabled ? { revision: (await t.localRun()).revision } : {}),
          })
        ).toEqual({ ok: true });
      await t.settle();
      expect(stationChoice(t)).toEqual({ runtime: "claude", target_dir: API });
      expect((await t.localRun()).choice).toEqual({
        runtime: "claude",
        targetDir: API,
      });
    } finally {
      await t.app.close();
    }
  });

  it("2b R2 · a Forget after the station recorded this run's confirmation leaves this run as it is: the next one asks", async () => {
    const t = await assembled();
    try {
      const origin = await t.origin();
      await remember(t, origin, "claude", API);
      await previewOpen(t);
      server.answer = (method, path) =>
        method === "POST" && path === "/v1/comma/proactive/proposals/mail-r/apply"
          ? {
              ok: true,
              task_id: "task-4",
              conversation_id: "conv-4",
              group_id: "grp_home",
            }
          : undefined;
      const confirming = t.station.hold("POST /local/proactive-cli/confirmations", {
        committed: true,
      });
      const running = rememberedRun(t, origin);
      await confirming.arrived;
      // Recorded; Forget is pressed before its answer reaches Main.
      const forgot = t.invoke(
        "comma:proactivity:clear-local-cli-choice",
        t.main,
        origin
      );
      await t.settle();
      confirming.answer();
      expect(await running).toEqual({ ok: true });
      expect(await forgot).toEqual({ ok: true });
      expect(applies()).toHaveLength(1);
      expect(stationChoice(t)).toBeNull();
      expect((await t.localRun()).choice).toBeNull();
    } finally {
      await t.app.close();
    }
  });

  // Astra's PR 2b R3: a request goes out only while what it stands for stands, at its turn and when it is handed to
  // the transport; a revoke always goes out; a grant names the revision of when the person made it.
  it("2b R3 · a Run whose preview closed before its Save's turn came sends no Save and remembers nothing", async () => {
    const t = await assembled();
    try {
      const origin = await t.origin();
      await previewOpen(t);
      // A read is ahead in the scope's queue.
      const reading = t.station.hold("GET /local/proactive-cli/preferences");
      const refreshed = t.invoke("comma:proactivity:refresh-local-run", t.main, origin);
      await reading.arrived;
      const ran = confirmedRun(t, origin);
      await t.settle();
      // The preview closes before the Save's turn.
      t.closePreview();
      await t.settle();
      reading.answer();
      await refreshed;
      expect(await ran).toEqual({ ok: false, errorCode: "aborted" });
      await t.settle();
      expect(choicePuts(t)).toEqual([]);
      expect(stationChoice(t)).toBeNull();
      expect(applies()).toEqual([]);
    } finally {
      await t.app.close();
    }
  });

  it("2b R3 · Settings' Forget and switch off pressed before Settings closed still go out, and hold", async () => {
    const t = await assembled();
    try {
      const origin = await t.origin();
      await remember(t, origin, "claude", API);
      const reading = t.station.hold("GET /local/proactive-cli/preferences");
      const refreshed = t.invoke("comma:proactivity:refresh-local-run", t.main, origin);
      await reading.arrived;
      const forgot = t.invoke(
        "comma:proactivity:clear-local-cli-choice",
        t.main,
        origin
      );
      const off = t.invoke("comma:proactivity:set-local-cli-preference", t.main, {
        ...origin,
        runtime: "claude",
        enabled: false,
      });
      await t.settle();
      t.app.webContentsRegistry.unregisterWindow("win_main");
      reading.answer();
      await refreshed;
      expect(await forgot).toEqual({ ok: true });
      expect(await off).toEqual({ ok: true });
      expect(stationChoice(t)).toBeNull();
      expect(t.station.switches.get(`user_ada|${WORKSPACE}|${DEVICE}|claude`)).toBe(
        false
      );
    } finally {
      await t.app.close();
    }
  });

  it('2b R3 · a switch\'s "on" Main gave up on, which reaches the station after its "off", is refused: it stays off', async () => {
    const t = await assembled();
    try {
      const origin = await t.origin();
      // Codex is off; Settings turns it on, and the station does not answer in time.
      const turning = t.station.hold("PUT /local/proactive-cli/preferences");
      const on = t.invoke("comma:proactivity:set-local-cli-preference", t.main, {
        ...origin,
        runtime: "codex",
        enabled: true,
        revision: (await t.localRun()).revision,
      });
      await turning.arrived;
      await t.clock.advanceTo(t.clock.now() + 3_000);
      await t.settle();
      expect(((await on) as { ok: boolean }).ok).toBe(false);
      // Off, though off already: it still moves the revision.
      expect(
        await t.invoke("comma:proactivity:set-local-cli-preference", t.main, {
          ...origin,
          runtime: "codex",
          enabled: false,
        })
      ).toEqual({ ok: true });
      // The given-up "on" reaches the station only now.
      turning.answer();
      await t.settle();
      expect(t.station.switches.get(`user_ada|${WORKSPACE}|${DEVICE}|codex`)).toBe(
        false
      );
      await t.invoke("comma:proactivity:refresh-local-run", t.main, origin);
      await t.settle();
      expect(
        (await t.localRun()).preferences?.find((p) => p.runtime === "codex")?.enabled
      ).toBe(false);
    } finally {
      await t.app.close();
    }
  });

  it("P1-2 · normal hideProposals followed by immediate hideProposals during exit animation forwards both to the native host", async () => {
    const t = await assembled();
    try {
      server.answer = (method, path) => {
        if (method === "POST" && path === "/v1/comma/proactive/anchor-trigger")
          return { ok: true, skipped_reason: null, proposal: proposalWire() };
        if (method === "POST" && path.endsWith("/dismiss")) return { ok: true };
        return undefined;
      };
      t.focus(1, ISSUE);
      t.focus(2, null);
      await t.settle();
      expect(t.toHost.some((m) => m.type === "showProposals")).toBe(true);

      // Dismiss the only row -> emits normal hideProposals (without immediate: true)
      t.hostSays({
        type: "proposalAction",
        action: "dismiss",
        itemId: "mail-t#0",
        mailKey: "mail-t",
      });
      await t.settle();
      const hidesAfterDismiss = t.toHost.filter((m) => m.type === "hideProposals");
      expect(hidesAfterDismiss).toHaveLength(1);
      expect(hidesAfterDismiss[0]).toEqual({ type: "hideProposals" });

      // Privacy veto (locked screen) during exit animation -> must forward hideProposals { immediate: true }!
      t.sensorLine({
        type: "environment",
        locked: true,
        sessionActive: false,
        screenSharing: false,
        accessibilityGranted: true,
        computerUseActive: false,
      });
      await t.settle();
      const hidesAfterVeto = t.toHost.filter((m) => m.type === "hideProposals");
      expect(hidesAfterVeto).toHaveLength(2);
      expect(hidesAfterVeto[1]).toEqual({ type: "hideProposals", immediate: true });
    } finally {
      await t.app.close();
    }
  });
});
