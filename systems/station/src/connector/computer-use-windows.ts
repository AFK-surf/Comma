// Point to Ask uses the desktop's local named pipe. Other Windows actions use Cua Driver (trycua/cua, MIT), which the desktop app carries as native/windows/cua-driver.exe,
// reached over MCP on its stdio. It reads a window through UI Automation and acts on its elements without bringing the
// app to the front where Windows allows it. The agent sees the same background-mode actions as on macOS: a
// get_app_state snapshot names the window, and actions address its elements by index and return the new state.
// Windows takes input sent to a window behind others from fewer apps than macOS does: when the driver reports that a
// background delivery failed, the action is sent once more in the foreground (the window comes to the front for it
// and the driver gives the front back), and the result says so.
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StdioClientTransport } from "@modelcontextprotocol/sdk/client/stdio.js";
import { Effect } from "effect";
import { wall } from "../ops/fibers.ts";
import { sendPointToAsk } from "./computer-use-point-to-ask.ts";
import { commaSelfTargetError, pointToAskPayload, type DaemonResponse } from "./computer-use.ts";

type Result = Record<string, unknown>;
type Args = Record<string, unknown>;

const WINDOWS_SESSION_IDLE_TIMEOUT_MS = 15 * 60_000;
const WINDOWS_USER_TOOK_CONTROL_ERROR =
  "user_took_control: The user took control of the screen in Comma. Pause and wait for the user to return control before acting, then call get_app_state to refresh before continuing.";

class WindowsUserTookControlError extends Error {
  readonly code = "user_took_control";
  constructor() {
    super(WINDOWS_USER_TOOK_CONTROL_ERROR);
  }
}

/** What a snapshot remembers: the window it read and its elements, by the index the agent sees. */
type Frame = { x: number; y: number; w: number; h: number };
type Snapshot = {
  id: string; pid: number; windowId: number; captureId?: string; treeMarkdown: string; elements: Map<number, Element>;
  screen?: { x: number; y: number; scaleX: number; scaleY: number };
};
type Element = { token: string; actions: string[]; frame?: Frame; screenFrame?: Frame };

// Cua Driver reports UIA frame in screen pixels. Only screenshot_frame and screenshot x/y need a transform.
function screenshotToScreen(s: Args): Snapshot["screen"] {
  const b = s.window_bounds as Args | undefined;
  const w = s.screenshot_width, h = s.screenshot_height;
  const positive = (v: unknown): v is number => typeof v === "number" && Number.isFinite(v) && v > 0;
  if (!b || !Number.isFinite(b.x) || !Number.isFinite(b.y) ||
      !positive(b.width) || !positive(b.height) || !positive(w) || !positive(h)) return;
  return { x: Number(b.x), y: Number(b.y), scaleX: b.width / w, scaleY: b.height / h };
}

function usableFrame(f?: Frame): f is Frame {
  return !!f && [f.x, f.y, f.w, f.h].every(Number.isFinite) && f.w > 0 && f.h > 0;
}

// The model's image limits (aligned with server SalixMedia.ImageInput 1536 px cap): the driver scales the screenshot to fit.
const MAX_IMAGE_DIMENSION = 1536;
const SNAPSHOTS_KEPT = 32;
const SPARSE_TREE_ELEMENT_THRESHOLD = 3;
const MAX_BATCH_STEPS = 20;
// The agent cursor in the brand blue (clients/apps/electron/native/windows/cua-driver).
const CURSOR_THEME = "comma.brand";

/**
 * The note a state carries when its screenshot was not stored (here and in computer-use.ts). After an action, the
 * action already ran and must not be repeated; a state read alone changed nothing.
 */
export const screenshotNotKept = (reason: string, acted: boolean) =>
  acted
    ? `The action completed, but its screenshot was not kept (${reason}). Do not repeat the action; check its effect in the accessibility tree or capture again later.`
    : `The state was read, but its screenshot was not kept (${reason}). Use the accessibility tree, or capture again later.`;

export type WindowsComputerUseDeps = {
  /** The driver's executable. */
  executable: string;
  /** Where the driver keeps its state (CUA_DRIVER_RS_HOME). */
  home: string;
  /** The cursor themes shipped beside the driver (CUA_DRIVER_CURSOR_THEME_DIR), with Comma's own. */
  cursorThemes: string;
  env: Record<string, string>;
  /** Stores a screenshot as a temporary device image (computer-use.ts). */
  storeImage(response: DaemonResponse): Effect.Effect<Result, Error>;
  /** Whether a person currently holds desktop Control in Comma. */
  isHeld?(): boolean;
  /** Notified on desktop hold transitions (`false <-> true`). */
  watchHold?(listener: (held: boolean) => void): () => void;
  /** Clock for fail-open idle session expiry (default `wall.now`). */
  nowMs?(): number;
  /** Idle lease expiry window (default 15 minutes, matching macOS SessionRegistry). */
  idleTimeoutMs?: number;
  /** The desktop transport, replaceable by a local test endpoint. */
  connectPointToAsk?: (path: string) => import("node:net").Socket;
  /** Timer for cancellable batch waits and Point to Ask calls (default `wall.after`). */
  after?(ms: number, f: () => void): () => void;
};

/** A connected driver: one tool call at a time. */
export type DriverConnection = {
  callTool(name: string, args: Args): Promise<{ structured: Result; image?: { data: string; mimeType: string }; text: string; isError: boolean }>;
  close(): Promise<void>;
};

/** Starts the driver and connects to its MCP server. */
export async function connectDriver(deps: Pick<WindowsComputerUseDeps, "executable" | "home" | "cursorThemes" | "env">): Promise<DriverConnection> {
  const transport = new StdioClientTransport({
    command: deps.executable,
    args: ["mcp"],
    env: {
      ...deps.env,
      CUA_DRIVER_RS_HOME: deps.home,
      CUA_DRIVER_CURSOR_THEME_DIR: deps.cursorThemes,
      // The desktop app ships a pinned driver: no telemetry, no update checks of its own.
      CUA_DRIVER_RS_TELEMETRY_ENABLED: "false",
      CUA_DRIVER_RS_UPDATE_CHECK: "0",
    },
    stderr: "ignore",
  });
  const client = new Client({ name: "comma-station", version: "1" });
  await client.connect(transport);
  return {
    async callTool(name, args) {
      const result = (await client.callTool({ name, arguments: args })) as {
        content?: Array<{ type: string; text?: string; data?: string; mimeType?: string }>;
        structuredContent?: Result;
        isError?: boolean;
      };
      const content = result.content ?? [];
      const image = content.find((item) => item.type === "image" && item.data);
      const text = content
        .filter((item) => item.type === "text")
        .map((item) => item.text ?? "")
        .join("\n");
      return {
        structured: result.structuredContent ?? {},
        ...(image ? { image: { data: image.data!, mimeType: image.mimeType ?? "image/png" } } : {}),
        text,
        isError: result.isError === true,
      };
    },
    close: () => client.close(),
  };
}

export function makeWindowsComputerUse(deps: WindowsComputerUseDeps, connect: () => Promise<DriverConnection> = () => connectDriver(deps)) {
  let driver: Promise<DriverConnection> | undefined;
  const snapshots = new Map<string, Snapshot>();
  let sequence = 0;
  const nowMs = deps.nowMs ?? wall.now;
  const idleTimeoutMs = deps.idleTimeoutMs ?? WINDOWS_SESSION_IDLE_TIMEOUT_MS;
  const after = deps.after ?? wall.after;
  let activeSessionId: string | null = null;
  let lastActivityAt: number | null = null;
  const cancelWaits = new Set<() => void>();
  const pendingBridge = new Set<AbortController>();
  const clearSnapshots = (reason = new Error("Computer Use session ended")) => {
    snapshots.clear();
    for (const pending of pendingBridge) pending.abort(reason);
  };

  const assertNotHeld = () => {
    if (deps.isHeld?.()) throw new WindowsUserTookControlError();
  };

  const expireIfIdle = () => {
    if (activeSessionId === null || idleTimeoutMs <= 0 || lastActivityAt === null) return;
    if (nowMs() - lastActivityAt < idleTimeoutMs) return;
    activeSessionId = null;
    lastActivityAt = null;
    clearSnapshots();
  };

  const normalizeSession = (sessionId?: string): string | null => {
    const trimmed = (sessionId ?? "").trim();
    return trimmed ? trimmed : null;
  };

  const ensureSessionOwner = (caller: string | null, verb: string) => {
    expireIfIdle();
    if (activeSessionId !== null && caller !== null && activeSessionId !== caller) {
      throw new Error(`Computer Use is currently used by another session; cannot ${verb} its session`);
    }
    if (activeSessionId !== null) lastActivityAt = nowMs();
  };

  const unwatchHold = deps.watchHold?.((held) => {
    if (!held) return;
    clearSnapshots(new WindowsUserTookControlError());
    for (const cancel of [...cancelWaits]) cancel();
  });

  const waitUnlessHeld = (ms: number): Promise<void> => {
    if (ms <= 0) return Promise.resolve();
    assertNotHeld();
    return new Promise((resolve, reject) => {
      let done = false;
      const finish = (err?: Error) => {
        if (done) return;
        done = true;
        cancelWaits.delete(onHold);
        unarm();
        if (err) reject(err);
        else resolve();
      };
      const onHold = () => finish(new WindowsUserTookControlError());
      cancelWaits.add(onHold);
      const unarm = after(ms, () => finish(deps.isHeld?.() ? new WindowsUserTookControlError() : undefined));
    });
  };

  const connection = () => (driver ??= connect().catch((error) => ((driver = undefined), Promise.reject(error))));

  const tool = async (name: string, args: Args) => {
    const result = await (await connection()).callTool(name, args);
    if (result.isError) throw new Error(errorText(result));
    return result;
  };

  /** Reads one window: its elements become a snapshot, its screenshot a device image (when enabled). `acted`: after an action. */
  const state = async (
    pid: number,
    windowId: number,
    acted: boolean,
    opts: { screenshot?: boolean; preferScreenshot?: boolean; full?: boolean; previous?: Snapshot } = {},
  ): Promise<Result> => {
    const initialScreenshot = opts.screenshot ?? (opts.preferScreenshot ?? !acted);
    let read = await tool("get_window_state", {
      pid,
      window_id: windowId,
      tree_format: "both",
      include_screenshot: initialScreenshot,
      ...(initialScreenshot ? { max_image_dimension: MAX_IMAGE_DIMENSION } : {}),
    });
    let s = read.structured;
    const rawElements = Array.isArray(s.elements) ? (s.elements as Args[]) : [];
    // Sparse/empty UIA tree (canvas, game, custom renderer): auto-fallback to screenshot unless caller disabled it.
    if (!initialScreenshot && opts.screenshot !== false && rawElements.length <= SPARSE_TREE_ELEMENT_THRESHOLD) {
      read = await tool("get_window_state", {
        pid,
        window_id: windowId,
        tree_format: "both",
        include_screenshot: true,
        max_image_dimension: MAX_IMAGE_DIMENSION,
      });
      s = read.structured;
    }
    const elements = new Map<number, Element>();
    for (const item of Array.isArray(s.elements) ? (s.elements as Args[]) : []) {
      if (typeof item.element_index !== "number" || typeof item.element_token !== "string") continue;
      const frame = item.screenshot_frame as Element["frame"] | undefined;
      const actions = Array.isArray(item.actions) ? item.actions.filter((action): action is string => typeof action === "string") : [];
      elements.set(item.element_index, { token: item.element_token, actions, frame, screenFrame: item.frame as Frame | undefined });
    }
    const id = `w${++sequence}`;
    const treeMarkdown = String(s.tree_markdown ?? "").trimEnd();
    const inheritedCaptureId =
      typeof s.capture_id === "string"
        ? s.capture_id
        : opts.previous && opts.previous.pid === pid && opts.previous.windowId === windowId
          ? opts.previous.captureId
          : undefined;
    snapshots.set(id, { id, pid, windowId, ...(inheritedCaptureId ? { captureId: inheritedCaptureId } : {}), treeMarkdown, elements, screen: screenshotToScreen(s) });
    for (const old of snapshots.keys()) if (snapshots.size > SNAPSHOTS_KEPT) snapshots.delete(old);
    const diff =
      !opts.full && opts.previous && opts.previous.pid === pid && opts.previous.windowId === windowId
        ? formatTreeDiff(opts.previous.treeMarkdown, treeMarkdown)
        : null;
    const lines = [
      `Computer Use state (Snapshot: ${id})`,
      `Window: "${String(s.window_title ?? "")}", App: ${String(s.app_name ?? "")} (pid ${pid}).`,
      ...(diff !== null
        ? [`<app_state_diff base="${opts.previous!.id}">`, diff, "</app_state_diff>"]
        : ["<app_state>", treeMarkdown, "</app_state>"]),
    ];
    assertNotHeld();
    if (read.image) {
      const width = Number(s.screenshot_width) || undefined;
      const height = Number(s.screenshot_height) || undefined;
      if (width && height) lines.push(`ScreenshotSize: ${width}x${height}`);
      let stored: Result;
      try {
        stored = await Effect.runPromise(
          deps.storeImage({
            ok: true,
            imageData: Buffer.from(read.image.data, "base64"),
            imageContentType: read.image.mimeType,
            ...(width ? { imageWidth: width } : {}),
            ...(height ? { imageHeight: height } : {}),
          }),
        );
      } catch (error) {
        // A state after an action that already ran must not report that action as failed.
        return { ok: true, text: [...lines, "", screenshotNotKept((error as Error).message, acted)].join("\n") };
      }
      return { ...stored, text: lines.join("\n") };
    }
    return { ok: true, text: lines.join("\n") };
  };

  const snapshotOf = (args: Args): Snapshot => {
    const id = text(args.snapshot_id);
    if (!id) throw new Error("'snapshot_id' is required; call get_app_state first");
    const snapshot = snapshots.get(id);
    if (!snapshot) throw new Error(`snapshot ${id} is no longer known; call get_app_state again`);
    return snapshot;
  };

  const elementOf = (snapshot: Snapshot, args: Args, required: boolean): Element | undefined => {
    if (args.element_index === undefined || args.element_index === null || args.element_index === "") {
      if (required) throw new Error("'element_index' is required");
      return undefined;
    }
    const index = Number(args.element_index);
    const element = snapshot.elements.get(index);
    if (!element) throw new Error(`element ${index} is not in that snapshot; call get_app_state again`);
    return element;
  };

  const bridgeRequest = (args: Args): Args => {
    const payload = pointToAskPayload(args);
    const { snapshot_id, element_index, ...request } = payload;
    const { op } = request;
    if (!snapshot_id || (op !== "hover" && op !== "select" && op !== "select_region")) return request;
    const snapshot = snapshotOf(payload);
    if (!Number.isInteger(snapshot.windowId) || snapshot.windowId <= 0 || snapshot.windowId > 0xffffffff) {
      throw new Error("Invalid snapshot window; call get_app_state again");
    }
    request.expectedWindowId = snapshot.windowId;
    if (op !== "select_region" && element_index != null) {
      const element = elementOf(snapshot, payload, true)!;
      const screen = element.screenFrame;
      if (usableFrame(screen)) return { ...request, coordinateSpace: "physical", x: screen.x + screen.w / 2, y: screen.y + screen.h / 2 };
      if (!usableFrame(element.frame)) throw new Error(`element ${element_index} has no usable frame; call get_app_state again`);
      request.x = element.frame.x + element.frame.w / 2;
      request.y = element.frame.y + element.frame.h / 2;
    }
    if (request.x == null) return request;
    const screen = snapshot.screen;
    if (!screen) throw new Error("Snapshot has no screenshot geometry; call get_app_state with screenshot=true");
    request.coordinateSpace = "physical";
    request.x = screen.x + Number(request.x) * screen.scaleX;
    request.y = screen.y + Number(request.y) * screen.scaleY;
    if (op === "select_region") {
      request.w = Math.max(1, Number(request.w) * screen.scaleX);
      request.h = Math.max(1, Number(request.h) * screen.scaleY);
    }
    return request;
  };

  const target = (snapshot: Snapshot) => ({ pid: snapshot.pid, window_id: snapshot.windowId });

  const deliver = async (name: string, args: Args, delivery: "auto" | "foreground" | "none" = "auto"): Promise<boolean> => {
    assertNotHeld();
    let foreground = delivery === "foreground";
    if (delivery === "none") await tool(name, args);
    else if (foreground) await tool(name, { ...args, delivery_mode: "foreground" });
    else if (escalatesToForeground((await tool(name, { ...args, delivery_mode: "background" })).structured)) {
      assertNotHeld();
      await tool(name, { ...args, delivery_mode: "foreground" });
      foreground = true;
    }
    return foreground;
  };

  /**
   * One action on a snapshot's window, then that window's new state. An action that can be delivered either way goes
   * to the window in the background first, and in the foreground only when the driver says the background failed.
   */
  const act = async (
    snapshot: Snapshot,
    name: string,
    args: Args,
    delivery: "auto" | "foreground" | "none" = "auto",
    stateOpts: { screenshot?: boolean; preferScreenshot?: boolean; full?: boolean } = {},
  ) => {
    assertNotHeld();
    const foreground = await deliver(name, args, delivery);
    assertNotHeld();
    const next = await state(snapshot.pid, snapshot.windowId, true, { ...stateOpts, previous: snapshot });
    assertNotHeld();
    return foreground
      ? { ...next, text: `The app did not take this in the background; it was sent in the foreground (the window came to the front for it).\n${String(next.text)}` }
      : next;
  };

  const stateOptions = (args: Args, preferScreenshot: boolean) => ({
    ...(typeof args.screenshot === "boolean" ? { screenshot: args.screenshot } : {}),
    ...(typeof args.full === "boolean" ? { full: args.full } : {}),
    preferScreenshot,
  });

  const getAppState = async (args: Args) => {
    const wanted = text(args.app).trim().toLowerCase();
    if (!wanted) throw new Error("'app' is required");
    const apps = ((await tool("list_apps", {})).structured.apps as Args[] | undefined) ?? [];
    const app = apps.find((entry) => appMatches(entry, wanted));
    if (!app || typeof app.pid !== "number") throw new Error(`app ${JSON.stringify(text(args.app))} is not running; list_apps names the running apps`);
    const selfTargetError = commaSelfTargetError({
      app: app.name,
      apps: [app.bundle_id, app.launch_path, app.exe, app.process_name, app.path, app.executable],
    });
    if (selfTargetError) throw new Error(selfTargetError);
    const listed = ((await tool("list_windows", { pid: app.pid })).structured.windows as Args[] | undefined) ?? [];
    const title = text(args.window_title).trim().toLowerCase();
    const windows = listed.filter((window) => window.minimized !== true && window.is_on_screen !== false);
    const window =
      (title ? windows.find((entry) => text(entry.title).toLowerCase().includes(title)) : undefined) ??
      (title ? undefined : [...windows].sort((a, b) => Number(a.z_index ?? 0) - Number(b.z_index ?? 0))[0]);
    if (!window || typeof window.window_id !== "number")
      throw new Error(title ? `no window of ${text(app.name)} is titled ${JSON.stringify(text(args.window_title))}` : `${text(app.name)} has no open window`);
    return state(app.pid, window.window_id, false, { ...stateOptions(args, true), full: true });
  };

  const runBatchStep = async (snapshot: Snapshot, step: Args): Promise<{ foreground: boolean; usedCoordinates: boolean }> => {
    const op = text(step.op ?? step.action).trim().replaceAll("-", "_").toLowerCase();
    if (!op) throw new Error("step is missing 'op'");
    switch (op) {
      case "click": {
        const element = elementOf(snapshot, step, false);
        if (element) {
          const expand = clickAction(element);
          if (!expand.action) return { foreground: await deliver("click", { ...target(snapshot), element_token: element.token }), usedCoordinates: false };
          const fg = await deliver("click", { ...target(snapshot), element_token: element.token, ...expand }).catch(() =>
            deliver("click", { ...target(snapshot), element_token: element.token }, "foreground"),
          );
          return { foreground: fg, usedCoordinates: false };
        }
        return { foreground: await deliver("click", { ...target(snapshot), ...point(step, "x", "y"), ...capture(snapshot) }), usedCoordinates: true };
      }
      case "perform_secondary_action": {
        const element = elementOf(snapshot, step, true)!;
        return { foreground: await deliver("click", { ...target(snapshot), element_token: element.token, action: required(step, "action") }), usedCoordinates: false };
      }
      case "type_text": {
        const element = elementOf(snapshot, step, false);
        return {
          foreground: await deliver("type_text", { ...target(snapshot), text: required(step, "text"), ...(element ? { element_token: element.token } : {}) }),
          usedCoordinates: false,
        };
      }
      case "set_value": {
        const element = elementOf(snapshot, step, true)!;
        return { foreground: await deliver("set_value", { element_token: element.token, value: text(step.value) }, "none"), usedCoordinates: false };
      }
      case "press_key": {
        const keys = windowsKeys(required(step, "key"));
        const fg =
          keys.length > 1
            ? await deliver("hotkey", { ...target(snapshot), keys })
            : await deliver("press_key", { ...target(snapshot), key: keys[0] });
        return { foreground: fg, usedCoordinates: false };
      }
      case "scroll": {
        const element = elementOf(snapshot, step, true)!;
        const at = element.frame ? { x: element.frame.x + element.frame.w / 2, y: element.frame.y + element.frame.h / 2 } : {};
        const pages = Number(step.pages) > 0 ? Number(step.pages) : 1;
        return {
          foreground: await deliver("scroll", { ...target(snapshot), ...at, direction: required(step, "direction"), by: "page", amount: pages }),
          usedCoordinates: false,
        };
      }
      case "drag":
        return {
          foreground: await deliver("drag", { target: { kind: "window", ...target(snapshot) }, ...point(step, "from_x", "from_y"), ...point(step, "to_x", "to_y") }),
          usedCoordinates: true,
        };
      case "wait": {
        const ms = Math.max(0, Math.min(5000, Number(step.ms ?? step.milliseconds ?? 200) || 0));
        if (ms > 0) await waitUnlessHeld(ms);
        return { foreground: false, usedCoordinates: false };
      }
      default:
        throw new Error(`unsupported batch op ${JSON.stringify(op)} on Windows`);
    }
  };

  const listApps = async (): Promise<Result> => {
    const apps = ((await tool("list_apps", {})).structured.apps as Args[] | undefined) ?? [];
    const lines = apps.filter((app) => app.running !== false).map((app) => `${text(app.name)} — pid ${String(app.pid)}${app.active ? " [active]" : ""}`);
    return { ok: true, text: lines.join("\n") };
  };

  const run = async (action: string, args: Args, signal: AbortSignal, sessionId?: string, runtimeDir = ""): Promise<Result> => {
    const caller = normalizeSession(sessionId);
    switch (action) {
      case "start": {
        if (text(args.mode) === "foreground") throw new Error("Windows runs computer use in background mode only");
        expireIfIdle();
        if (activeSessionId !== null) {
          if (caller !== null && activeSessionId === caller) {
            throw new Error("session already active in mode=background; call `stop` first");
          }
          if (caller !== null) {
            throw new Error("Computer Use is busy with another session; wait for it to finish before starting a new session");
          }
        }
        clearSnapshots();
        // The connection's own session, which every action's cursor is drawn for.
        await tool("start_session", { cursor_theme: { theme_id: CURSOR_THEME } });
        if (caller !== null) {
          activeSessionId = caller;
          lastActivityAt = nowMs();
        }
        return { ok: true, message: "session started", mode: "background" };
      }
      case "end":
      case "stop": {
        expireIfIdle();
        if (activeSessionId !== null && caller !== null && activeSessionId !== caller) {
          throw new Error("Computer Use is currently used by another session; cannot stop its session");
        }
        if (activeSessionId === null && caller !== null) {
          return { ok: true, text: "no active session" };
        }
        activeSessionId = null;
        lastActivityAt = null;
        clearSnapshots();
        if (driver) await tool("end_session", {}).catch(() => undefined);
        return { ok: true, text: "session stopped" };
      }
      case "status":
      case "permissions_status":
        return { ok: true, text: "Windows needs no permission grants for computer use." };
      case "list_apps":
      case "list_applications":
        return listApps();
      case "point_to_ask": {
        ensureSessionOwner(caller, "perform actions on");
        assertNotHeld();
        const request = bridgeRequest(args);
        const pending = new AbortController();
        pendingBridge.add(pending);
        try {
          const abort = AbortSignal.any([signal, pending.signal]);
          const reply = await sendPointToAsk(runtimeDir, request, abort, after, deps.connectPointToAsk);
          abort.throwIfAborted();
          assertNotHeld();
          return reply;
        } finally {
          pendingBridge.delete(pending);
        }
      }
      case "get_app_state":
        ensureSessionOwner(caller, "perform actions on");
        assertNotHeld();
        return getAppState(args);
      case "actions": {
        ensureSessionOwner(caller, "perform actions on");
        assertNotHeld();
        const snapshot = snapshotOf(args);
        if (!Array.isArray(args.steps) || args.steps.length === 0) throw new Error("'steps' must be a non-empty array");
        if (args.steps.length > MAX_BATCH_STEPS) throw new Error(`at most ${MAX_BATCH_STEPS} steps are allowed`);
        let completed = 0;
        let anyForeground = false;
        let anyCoordinates = false;
        for (let i = 0; i < args.steps.length; i++) {
          assertNotHeld();
          const raw = args.steps[i];
          if (!raw || typeof raw !== "object" || Array.isArray(raw)) throw new Error(`steps[${i}] must be an object`);
          try {
            const stepResult = await runBatchStep(snapshot, raw as Args);
            anyForeground ||= stepResult.foreground;
            anyCoordinates ||= stepResult.usedCoordinates;
            completed++;
          } catch (error) {
            if (error instanceof WindowsUserTookControlError || deps.isHeld?.()) throw new WindowsUserTookControlError();
            if (completed === 0) throw error;
            const settled = await state(snapshot.pid, snapshot.windowId, true, { ...stateOptions(args, anyCoordinates), previous: snapshot });
            const op = text((raw as Args).op ?? (raw as Args).action) || "step";
            const prefix = `Batch stopped at step ${i + 1}/${args.steps.length} (${op}): ${error instanceof Error ? error.message : String(error)}\nCompleted ${completed}/${args.steps.length} steps.`;
            return { ...settled, text: `${prefix}\n${String(settled.text)}` };
          }
        }
        assertNotHeld();
        const settled = await state(snapshot.pid, snapshot.windowId, true, { ...stateOptions(args, anyCoordinates), previous: snapshot });
        assertNotHeld();
        const prefix = [
          `Completed ${completed}/${args.steps.length} steps.`,
          ...(anyForeground ? ["One or more steps were sent in the foreground because the app did not accept them in the background."] : []),
        ].join("\n");
        return { ...settled, text: `${prefix}\n${String(settled.text)}` };
      }
      case "click": {
        ensureSessionOwner(caller, "perform actions on");
        assertNotHeld();
        const snapshot = snapshotOf(args);
        const element = elementOf(snapshot, args, false);
        if (element) {
          const opts = stateOptions(args, false);
          const expand = clickAction(element);
          if (!expand.action) return act(snapshot, "click", { ...target(snapshot), element_token: element.token }, "auto", opts);
          // Some menus list ExpandCollapse and refuse it (a Win32 menu bar's). A click sent behind other windows does
          // not open those, and the driver cannot tell: they get a real click in the foreground.
          return act(snapshot, "click", { ...target(snapshot), element_token: element.token, ...expand }, "auto", opts).catch((error) => {
            if (error instanceof WindowsUserTookControlError || deps.isHeld?.()) throw new WindowsUserTookControlError();
            return act(snapshot, "click", { ...target(snapshot), element_token: element.token }, "foreground", opts);
          });
        }
        return act(snapshot, "click", { ...target(snapshot), ...point(args, "x", "y"), ...capture(snapshot) }, "auto", stateOptions(args, true));
      }
      case "perform_secondary_action": {
        ensureSessionOwner(caller, "perform actions on");
        assertNotHeld();
        const snapshot = snapshotOf(args);
        const element = elementOf(snapshot, args, true)!;
        return act(snapshot, "click", { ...target(snapshot), element_token: element.token, action: required(args, "action") }, "auto", stateOptions(args, false));
      }
      case "type_text": {
        ensureSessionOwner(caller, "perform actions on");
        assertNotHeld();
        const snapshot = snapshotOf(args);
        const element = elementOf(snapshot, args, false);
        return act(
          snapshot,
          "type_text",
          { ...target(snapshot), text: required(args, "text"), ...(element ? { element_token: element.token } : {}) },
          "auto",
          stateOptions(args, false),
        );
      }
      case "set_value": {
        ensureSessionOwner(caller, "perform actions on");
        assertNotHeld();
        const snapshot = snapshotOf(args);
        const element = elementOf(snapshot, args, true)!;
        return act(snapshot, "set_value", { element_token: element.token, value: text(args.value) }, "none", stateOptions(args, false));
      }
      case "press_key": {
        ensureSessionOwner(caller, "perform actions on");
        assertNotHeld();
        const snapshot = snapshotOf(args);
        const keys = windowsKeys(required(args, "key"));
        const opts = stateOptions(args, false);
        return keys.length > 1
          ? act(snapshot, "hotkey", { ...target(snapshot), keys }, "auto", opts)
          : act(snapshot, "press_key", { ...target(snapshot), key: keys[0] }, "auto", opts);
      }
      case "scroll": {
        ensureSessionOwner(caller, "perform actions on");
        assertNotHeld();
        const snapshot = snapshotOf(args);
        const element = elementOf(snapshot, args, true)!;
        const at = element.frame ? { x: element.frame.x + element.frame.w / 2, y: element.frame.y + element.frame.h / 2 } : {};
        const pages = Number(args.pages) > 0 ? Number(args.pages) : 1;
        return act(snapshot, "scroll", { ...target(snapshot), ...at, direction: required(args, "direction"), by: "page", amount: pages }, "auto", stateOptions(args, false));
      }
      case "drag": {
        ensureSessionOwner(caller, "perform actions on");
        assertNotHeld();
        const snapshot = snapshotOf(args);
        return act(
          snapshot,
          "drag",
          { target: { kind: "window", ...target(snapshot) }, ...point(args, "from_x", "from_y"), ...point(args, "to_x", "to_y") },
          "auto",
          stateOptions(args, true),
        );
      }
      default:
        throw new Error(`unsupported computer_use action ${JSON.stringify(action)} on Windows`);
    }
  };

  /** The `computer_use` method on Windows: failures are results ({ ok: false, error }), as the agent reads them. */
  const call = (action: string, args: Args, sessionId?: string, runtimeDir?: string): Effect.Effect<Result> =>
    Effect.promise((signal) =>
      run(action, args, signal, sessionId, runtimeDir).catch((error: unknown) =>
        error instanceof WindowsUserTookControlError
          ? { ok: false, error_code: error.code, error: error.message }
          : { ok: false, error: error instanceof Error ? error.message : String(error) },
      ),
    );

  const shutdown = Effect.promise(async () => {
    unwatchHold?.();
    for (const cancel of [...cancelWaits]) cancel();
    const open = driver;
    driver = undefined;
    activeSessionId = null;
    lastActivityAt = null;
    clearSnapshots();
    if (open) await (await open.catch(() => undefined))?.close().catch(() => undefined);
  });

  const owns = (sessionId?: string): boolean => {
    expireIfIdle();
    const caller = normalizeSession(sessionId);
    return activeSessionId !== null && caller !== null && activeSessionId === caller;
  };

  return { call, shutdown, owns };
}

const text = (value: unknown) => (typeof value === "string" ? value : typeof value === "number" ? String(value) : "");

function required(args: Args, key: string): string {
  const value = text(args[key]);
  if (!value.trim()) throw new Error(`'${key}' is required`);
  return value;
}

function point(args: Args, xKey: string, yKey: string) {
  const x = Number(args[xKey]);
  const y = Number(args[yKey]);
  if (!Number.isFinite(x) || !Number.isFinite(y)) throw new Error(`'${xKey}' and '${yKey}' are required`);
  return { [xKey]: x, [yKey]: y };
}

/** Whether the driver says this delivery failed in the background and the foreground would take it. */
function escalatesToForeground(result: Result): boolean {
  const escalation = result.escalation;
  return Boolean(escalation && typeof escalation === "object" && (escalation as Args).target === "foreground");
}

/** An element without UI Automation's Invoke opens through ExpandCollapse when it has one (a menu, a drop-down). */
function clickAction(element: Element): { action?: "expand" } {
  return !element.actions.includes("invoke") && element.actions.includes("expand") ? { action: "expand" } : {};
}

function capture(snapshot: Snapshot) {
  return snapshot.captureId ? { capture_id: snapshot.captureId } : {};
}

/** An app by its name, its executable or its path, as list_apps reports them. */
function appMatches(app: Args, wanted: string): boolean {
  const names = [text(app.name), text(app.bundle_id), text(app.launch_path)].map((name) => name.toLowerCase());
  const base = (name: string) => name.split(/[\\/]/).pop()!.replace(/\.exe$/, "");
  return names.some((name) => name && (name === wanted || base(name) === wanted.replace(/\.exe$/, "")));
}

/** A key combination as the driver names keys: "cmd" and "command" are Windows' Ctrl, "option" its Alt. */
export function windowsKeys(combo: string): string[] {
  const aliases: Record<string, string> = { cmd: "ctrl", command: "ctrl", control: "ctrl", option: "alt", return: "enter", esc: "escape" };
  return combo
    .split("+")
    .map((key) => key.trim().toLowerCase())
    .filter(Boolean)
    .map((key) => aliases[key] ?? key);
}

function formatTreeDiff(previous: string, current: string): string | null {
  const prevLines = previous ? previous.split("\n") : [];
  const currLines = current ? current.split("\n") : [];
  if (currLines.length <= 15) return null;
  const prevCounts = new Map<string, number>();
  for (const line of prevLines) prevCounts.set(line, (prevCounts.get(line) ?? 0) + 1);
  const diff: string[] = [];
  let unchanged = 0;
  for (const line of currLines) {
    const remaining = prevCounts.get(line) ?? 0;
    if (remaining > 0) {
      prevCounts.set(line, remaining - 1);
      unchanged++;
    } else {
      diff.push(`+ ${line}`);
    }
  }
  const currCounts = new Map<string, number>();
  for (const line of currLines) currCounts.set(line, (currCounts.get(line) ?? 0) + 1);
  for (const line of prevLines) {
    const remaining = currCounts.get(line) ?? 0;
    if (remaining > 0) currCounts.set(line, remaining - 1);
    else diff.push(`- ${line}`);
  }
  if (diff.length >= Math.max(10, Math.floor(currLines.length * 0.6))) return null;
  return diff.length === 0 ? `(${unchanged} lines unchanged)` : `(${unchanged} lines unchanged)\n${diff.join("\n")}`;
}

function errorText(result: { structured: Result; text: string }): string {
  const error = result.structured.error;
  if (error && typeof error === "object" && typeof (error as Args).message === "string") return (error as Args).message as string;
  if (typeof error === "string") return error;
  return result.text.trim() || "computer_use failed";
}
