// Computer Use: the app's helper daemon, reached over a private Unix socket with a per-process auth token. Actions map
// to daemon requests, responses to results; the helper launches as the application it prepares. Screenshots are
// temporary device files: bounded in size and count, expiring after fifteen minutes on the connector's clock.
import { randomBytes } from "node:crypto";
import { createConnection } from "node:net";
import { chmodSync, closeSync, lstatSync, mkdirSync, openSync, readFileSync, readdirSync, rmSync, statSync, writeSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, dirname, join } from "node:path";
import { Cause, Clock, Duration, Effect } from "effect";
import { killGroup, runBounded, spawnGroup } from "./child.ts";
import { runComputerUseCodeAct } from "./code-act.ts";
import { COMPUTER_USE_HELLO_MESSAGE, COMPUTER_USE_SOCKET_DIRECTORY_NAME } from "./computer-use-paths.ts";
import { pointToAskAvailable } from "./computer-use-point-to-ask.ts";
import { makeWindowsComputerUse, screenshotNotKept } from "./computer-use-windows.ts";
import { Mutex } from "./locks.ts";
import { platform } from "../platform/index.ts";
import type { DesktopScreenControl } from "../screens/helper.ts";

export type ComputerUseDesktopControl = Pick<DesktopScreenControl, "held" | "watchHold" | "touchAgent" | "endAgent">;

export const COMPUTER_USE_USER_TOOK_CONTROL_CODE = "user_took_control";
export const COMPUTER_USE_USER_TOOK_CONTROL_ERROR =
  "user_took_control: The user took control of the screen in Comma. Pause and wait for the user to return control before acting, then call get_app_state to refresh before continuing.";
const COMPUTER_USE_START_HELD_NOTE =
  "Note: the user is currently in Control of this screen in Comma. Pause and wait until they return control before calling get_app_state or acting.";
export const COMPUTER_USE_AUTO_STARTED_ACTIVE_NOTE =
  "A background Computer Use session was auto-started and remains active; retry get_app_state or call end when finished.";
/** Read-only/cleanup actions still permitted while a person holds Control in Comma. */
const HOLD_ALLOWED_ACTIONS = new Set([
  "end",
  "stop",
  "status",
  "permissions_status",
  "mode_help",
  "read_image",
  "list_apps",
  "list_applications",
  "list_windows",
]);
const SESSION_GONE_PATTERN = /no active session|stopped this Computer Use session from the notch|Session ended by user/i;
const NO_ACTIVE_SESSION_PATTERN = /^no active session\b/i;

export * from "./computer-use-paths.ts";

export const COMPUTER_USE_IMAGE_TTL_MS = 15 * 60_000;
export const COMPUTER_USE_IMAGE_MAX_BYTES = 5 * 1024 * 1024;
export const COMPUTER_USE_INLINE_IMAGE_MAX_BYTES = 512 * 1024;
export const COMPUTER_USE_IMAGE_BUDGET = 128 * 1024 * 1024;
export const COMPUTER_USE_IMAGE_MAX_COUNT = 128;
const RESPONSE_LINE_LIMIT = 64 * 1024 * 1024;
/** Actions whose only effect is the screenshot they return. */
const CAPTURE_ONLY_ACTIONS = new Set(["screenshot", "get_screenshot", "zoom"]);
/** Actions that read a window's state and change nothing. */
const STATE_READ_ACTIONS = new Set(["get_app_state"]);

export type ComputerUseConfig = { computerUseHelperApp: string; computerUseSocketPath: string; computerUseRuntimePath: string; env: Record<string, string | undefined> };

export type ComputerUseDaemonLease = {
  readonly authToken: () => string;
  readonly lock: Mutex;
  readonly shutdownIfLast: (stop: Effect.Effect<void>) => Effect.Effect<void>;
};

export type ComputerUseDaemons = {
  acquire: (socketPath: string) => ComputerUseDaemonLease;
};

/**
 * Coordinates Computer Use daemon ownership across connectors in one station process that share a socket path (multiple
 * desktop Workspace instances under the same app runtime): they present one auth token, serialize `ensureDaemon`, and
 * stop the daemon only when the last connector on that socket closes.
 */
export function makeComputerUseDaemons(): ComputerUseDaemons {
  const entries = new Map<string, { authToken: string; lock: Mutex; holders: Set<symbol> }>();
  return {
    acquire(socketPath) {
      const key = socketPath.trim();
      if (!key) return singleDaemonLease();
      let entry = entries.get(key);
      if (!entry) {
        entry = { authToken: "", lock: new Mutex(), holders: new Set() };
        entries.set(key, entry);
      }
      const holder = Symbol();
      entry.holders.add(holder);
      const shared = entry;
      return {
        authToken: () => (shared.authToken ||= randomBytes(32).toString("base64url")),
        lock: shared.lock,
        shutdownIfLast: (stop) =>
          shared.lock.with(
            Effect.gen(function* () {
              if (!shared.holders.delete(holder) || shared.holders.size > 0) return;
              yield* stop;
              shared.authToken = "";
              if (shared.holders.size === 0 && entries.get(key) === shared) entries.delete(key);
            }),
          ),
      };
    },
  };
}

function singleDaemonLease(): ComputerUseDaemonLease {
  let authToken = "";
  let released = false;
  const lock = new Mutex();
  return {
    authToken: () => (authToken ||= randomBytes(32).toString("base64url")),
    lock,
    shutdownIfLast: (stop) =>
      lock.with(
        Effect.gen(function* () {
          if (released) return;
          released = true;
          yield* stop;
        }),
      ),
  };
}

type Permissions = { accessibility: boolean; screenRecording: boolean };

/** A daemon response; `imageData` decoded from its base64. */
export type DaemonResponse = {
  ok?: boolean;
  error?: string;
  interrupted?: boolean;
  message?: string;
  text?: string;
  imageData?: Buffer;
  imageContentType?: string;
  imageWidth?: number;
  imageHeight?: number;
  permissions?: Permissions;
  active?: boolean;
  state?: string;
  instructions?: string;
  coordinate?: number[];
};

type DaemonRequest = { action?: Record<string, unknown>; control?: string; held?: boolean; display?: number; thinking?: string; session_id?: string; auth_token?: string };
type Result = Record<string, unknown>;

const darwin = platform.hasComputerUse;
const failure = (error: string): Result => ({ ok: false, error });
const isUserTookControlError = (message: string) =>
  message.startsWith(`${COMPUTER_USE_USER_TOOK_CONTROL_CODE}:`);
const userTookControl = (): Result => ({
  ok: false,
  error_code: COMPUTER_USE_USER_TOOK_CONTROL_CODE,
  error: COMPUTER_USE_USER_TOOK_CONTROL_ERROR,
});
const text = (value: unknown) => (typeof value === "string" ? value : "");
const isImageName = (name: string) => basename(name) === name && name.startsWith("capture-") && (name.endsWith(".png") || name.endsWith(".jpg"));

export const normalizeComputerUseAction = (action: string) => action.trim().replaceAll("-", "_");

export function computerUseHelperOpenArgs(helperApp: string, socketPath: string, runtimePath: string, authToken: string): string[] {
  const args = ["-n", "-g", "--env", `COMMA_COMPUTER_USE_SOCKET_PATH=${socketPath}`];
  if (runtimePath) args.push("--env", `COMMA_COMPUTER_USE_RUNTIME_PATH=${runtimePath}`);
  return [...args, "--env", `COMMA_COMPUTER_USE_AUTH_TOKEN=${authToken}`, helperApp];
}

export function makeComputerUse(
  cfg: ComputerUseConfig,
  fork: (effect: Effect.Effect<void>) => void,
  daemons?: ComputerUseDaemons,
  desktopControl?: ComputerUseDesktopControl,
  windowsOverride?: ReturnType<typeof makeWindowsComputerUse>,
) {
  let imagesScheduled = false;
  const images = new Mutex();
  const lease = daemons ? daemons.acquire(cfg.computerUseSocketPath) : singleDaemonLease();
  const connectorSessionId = randomBytes(12).toString("base64url");
  const ownedSessions = new Set<string>();
  const helpOwed = new Set<string>();
  const sessionPhysical = new Map<string, boolean>();
  const forgetSession = (id: string) => {
    ownedSessions.delete(id);
    helpOwed.delete(id);
    sessionPhysical.delete(id);
    desktopControl?.endAgent(id);
  };
  const env = Object.fromEntries(Object.entries(cfg.env).filter((e): e is [string, string] => e[1] !== undefined));
  const token = lease.authToken;
  const sessionKeyFor = (sessionId?: string) => (sessionId ?? "").trim() || connectorSessionId;

  const available = () => {
    if (!cfg.computerUseHelperApp) return false;
    if (windowsOverride) return true;
    if (platform.hasWindowsComputerUse) {
      try {
        return statSync(cfg.computerUseHelperApp).isFile();
      } catch {
        return false;
      }
    }
    if (!darwin) return false;
    try {
      return statSync(cfg.computerUseHelperApp).isDirectory();
    } catch {
      return false;
    }
  };

  /** One request on a fresh connection: notice lines lift the deadline, the final line answers. */
  const send = (action: string, request: DaemonRequest): Effect.Effect<{ response: DaemonResponse; raw: Record<string, unknown>; notices: string[] }, Error> =>
    Effect.gen(function* () {
      const timeout = action === "wait" ? null : action === "hello" || action === "shutdown" || action === "user-hold" ? Duration.seconds(2) : Duration.seconds(60);
      const deadline = timeout === null ? null : (yield* Clock.currentTimeMillis) + Duration.toMillis(timeout);
      const conn = yield* Effect.callback<ReturnType<typeof createConnection>, Error>((resume) => {
        const socket = createConnection({ path: cfg.computerUseSocketPath });
        socket.once("error", (error) => resume(Effect.fail(new Error(`connect computer_use daemon: ${error.message}`))));
        socket.once("connect", () => {
          socket.removeAllListeners("error");
          resume(Effect.succeed(socket));
        });
        return Effect.sync(() => void socket.destroy());
      }).pipe(
        Effect.timeoutOption(Duration.seconds(5)),
        Effect.flatMap((o) => (o._tag === "Some" ? Effect.succeed(o.value) : Effect.fail(new Error("connect computer_use daemon: i/o timeout")))),
      );
      const lines: Array<string | Error | null> = [];
      const waiters: Array<(line: string | Error | null) => void> = [];
      const push = (line: string | Error | null) => {
        const waiter = waiters.shift();
        if (waiter) waiter(line);
        else lines.push(line);
      };
      let buffer = "";
      conn.setEncoding("utf8");
      conn.on("data", (chunk: string) => {
        buffer += chunk;
        let newline = buffer.indexOf("\n");
        while (newline >= 0) {
          push(buffer.slice(0, newline));
          buffer = buffer.slice(newline + 1);
          newline = buffer.indexOf("\n");
        }
        if (buffer.length > RESPONSE_LINE_LIMIT) {
          push(new Error("read computer_use response: token too long"));
          conn.destroy();
        }
      });
      conn.on("end", () => push(buffer.trim() ? buffer : null));
      conn.on("close", () => push(null));
      conn.on("error", (error) => push(new Error(`read computer_use response: ${error.message}`)));
      const readLine = Effect.callback<string | Error | null>((done) => {
        if (lines.length) return done(Effect.succeed(lines.shift()!));
        waiters.push((line) => done(Effect.succeed(line)));
      });
      return yield* Effect.gen(function* () {
        const encoded = `${JSON.stringify({ ...request, auth_token: token() })}\n`;
        yield* Effect.callback<void, Error>((done) => void conn.write(encoded, (error) => done(error ? Effect.fail(new Error(`write computer_use request: ${error.message}`)) : Effect.void)));
        const notices: string[] = [];
        let until = deadline;
        while (true) {
          let line: string | Error | null;
          if (until === null) line = yield* readLine;
          else {
            const left = until - (yield* Clock.currentTimeMillis);
            const read = left > 0 ? yield* Effect.timeoutOption(readLine, Duration.millis(left)) : { _tag: "None" as const };
            if (read._tag === "None") return yield* Effect.fail(new Error("read computer_use response: i/o timeout"));
            line = read.value;
          }
          if (line instanceof Error) return yield* Effect.fail(line);
          if (line === null) return yield* Effect.fail(new Error("computer_use daemon closed without a final response"));
          const trimmed = line.trim();
          if (!trimmed) continue;
          let parsed: any;
          try {
            parsed = JSON.parse(trimmed);
          } catch (error) {
            return yield* Effect.fail(new Error(`decode computer_use response: ${(error as Error).message}`));
          }
          if (parsed && typeof parsed === "object" && typeof parsed.kind === "string" && parsed.kind) {
            if (parsed.kind === "notice" && text(parsed.message).trim()) {
              notices.push(parsed.message);
              until = null;
            } else if (parsed.kind === "final") {
              if (parsed.response === undefined || parsed.response === null) return yield* Effect.fail(new Error("computer_use daemon returned an empty final response"));
              return { ...decodeResponse(parsed.response), notices };
            }
            continue;
          }
          return { ...decodeResponse(parsed), notices };
        }
      }).pipe(Effect.ensuring(Effect.sync(() => void conn.destroy())));
    });

  const socketReady = send("hello", { control: "hello" }).pipe(
    Effect.map(({ response }) => response.ok === true && (response.message ?? "").trim() === COMPUTER_USE_HELLO_MESSAGE),
    Effect.orElseSucceed(() => false),
  );

  /** `open` for the application `--prepare-app` names. */
  const helperCommand = (authToken: string): Effect.Effect<{ command: string; args: string[] }, Error> =>
    Effect.gen(function* () {
      const executable = join(cfg.computerUseHelperApp, "Contents", "MacOS", "CommaComputerUseDaemon");
      const run = yield* runBounded(executable, ["--prepare-app"], { env, timeout: Duration.seconds(15), stdoutLimit: 64 * 1024 });
      if (run.timedOut || run.exit.error || run.exit.code !== 0) {
        const reason = run.timedOut ? "signal: killed" : run.exit.error ? run.exit.error.message : `exit status ${run.exit.code}`;
        return yield* Effect.fail(new Error(`prepare computer_use application: ${reason}: ${run.stderr.text().trim()}`));
      }
      const helperApp = run.stdout.toString("utf8").trim();
      if (!helperApp) return yield* Effect.fail(new Error("computer_use returned no application path"));
      return { command: "open", args: computerUseHelperOpenArgs(helperApp, cfg.computerUseSocketPath, cfg.computerUseRuntimePath, authToken) };
    });

  const prepareSocketPath = (path: string) => {
    if (!path.trim()) throw new Error("computer_use socket path is not configured");
    const dir = dirname(path);
    try {
      if (!statSync(dir).isDirectory()) throw new Error(`computer_use socket parent is not a directory: ${dir}`);
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error;
      mkdirSync(dir, { recursive: true, mode: 0o700 });
    }
    if (dir === join(tmpdir(), COMPUTER_USE_SOCKET_DIRECTORY_NAME)) {
      try {
        chmodSync(dir, 0o700);
      } catch {}
    }
  };

  const holdSyncLock = new Mutex();
  let daemonSyncedHeld = false;

  const syncDaemonRemoteHold = (explicit?: boolean): Effect.Effect<void> =>
    holdSyncLock.with(
      Effect.gen(function* () {
        if (!darwin || windows || !cfg.computerUseSocketPath.trim()) return;
        const desired = explicit ?? (desktopControl?.held() === true);
        if (!(yield* socketReady)) return;
        const sent = yield* Effect.exit(send("user-hold", { control: "user-hold", held: desired }));
        if (sent._tag === "Success") daemonSyncedHeld = desired;
      }),
    );

  const ensureDaemon: Effect.Effect<void, Error> = lease.lock.with(
    Effect.gen(function* () {
      if (!darwin) return yield* Effect.fail(new Error("computer_use is only supported on macOS"));
      if (!cfg.computerUseHelperApp) return yield* Effect.fail(new Error("computer_use helper app is not configured"));
      if (!available()) return yield* Effect.fail(new Error(`computer_use helper app was not found at ${cfg.computerUseHelperApp}`));
      if (yield* socketReady) return;
      daemonSyncedHeld = false;
      sessionPhysical.clear();
      yield* Effect.try({ try: () => prepareSocketPath(cfg.computerUseSocketPath), catch: (error) => error as Error });
      rmSync(cfg.computerUseSocketPath, { force: true });
      const { command, args } = yield* helperCommand(token());
      yield* Effect.acquireUseRelease(
        Effect.sync(() => spawnGroup(command, args, { env, stdout: "ignore", stderr: "ignore" })),
        ({ exited }) =>
          exited.pipe(
            Effect.flatMap((exit) =>
              exit.error || exit.code !== 0 ? Effect.fail(new Error(`launch computer_use helper: ${exit.error?.message ?? (exit.signal ? `signal: ${exit.signal}` : `exit status ${exit.code}`)}`)) : Effect.void,
            ),
          ),
        ({ child }) => Effect.sync(() => killGroup(child)),
      );
      const until = (yield* Clock.currentTimeMillis) + 15_000;
      while ((yield* Clock.currentTimeMillis) < until) {
        if (yield* socketReady) {
          if (desktopControl?.held()) yield* syncDaemonRemoteHold();
          return;
        }
        yield* Effect.sleep(Duration.millis(15));
      }
      return yield* Effect.fail(new Error("computer_use daemon did not become ready within 15s"));
    }),
  );

  const unwatchHold = desktopControl?.watchHold((held) => {
    if (darwin && !windows && (ownedSessions.size > 0 || held || daemonSyncedHeld)) {
      fork(syncDaemonRemoteHold());
    }
  });

  const releaseOwnedSessions: Effect.Effect<void> = Effect.gen(function* () {
    const toRelease = [...ownedSessions];
    ownedSessions.clear();
    helpOwed.clear();
    sessionPhysical.clear();
    for (const sessionId of toRelease) desktopControl?.endAgent(sessionId);
    if (windows || !darwin || !cfg.computerUseSocketPath.trim() || toRelease.length === 0) return;
    if (!(yield* socketReady)) return;
    for (const sessionId of toRelease) {
      yield* Effect.exit(send("end", { action: { end: {} }, session_id: sessionId }));
    }
  });

  const shutdown: Effect.Effect<void> = Effect.gen(function* () {
    unwatchHold?.();
    yield* releaseOwnedSessions;
    yield* lease.shutdownIfLast(
      Effect.gen(function* () {
        if (windows) return yield* windows.shutdown;
        if (!darwin || !cfg.computerUseSocketPath.trim()) return;
        if (!(yield* socketReady)) {
          rmSync(cfg.computerUseSocketPath, { force: true });
          return;
        }
        const sent = yield* Effect.exit(send("shutdown", { control: "shutdown" }));
        if (sent._tag === "Failure") return;
        rmSync(cfg.computerUseSocketPath, { force: true });
      }),
    );
  });

  // Screenshots.

  const imageDirectory: Effect.Effect<string, Error> = Effect.try({
    try: () => {
      if (!cfg.computerUseRuntimePath) throw new Error("computer_use temporary storage is not configured");
      const dir = join(cfg.computerUseRuntimePath, "screenshots");
      mkdirSync(dir, { recursive: true, mode: 0o700 });
      return dir;
    },
    catch: (error) => error as Error,
  });

  const expire = (path: string, delayMs: number) =>
    fork(
      Effect.sleep(Duration.millis(delayMs)).pipe(
        Effect.andThen(
          images.with(
            Effect.sync(() => {
              try {
                rmSync(path, { force: true });
              } catch {}
            }),
          ),
        ),
      ),
    );

  /** Scans the private screenshot directory (held under the images lock): expired files go, foreign ones fail it. */
  const sweep = (dir: string): Effect.Effect<{ size: number; count: number }, Error> =>
    Effect.gen(function* () {
      const now = yield* Clock.currentTimeMillis;
      return yield* Effect.try({
        try: () => {
          const entries = readdirSync(dir, { withFileTypes: true });
          if (entries.length > COMPUTER_USE_IMAGE_MAX_COUNT) throw new Error("computer_use screenshot storage is full");
          let size = 0;
          let count = 0;
          const pending: Array<[string, number]> = [];
          for (const entry of entries) {
            if (!isImageName(entry.name) || !entry.isFile()) throw new Error("unexpected file in computer_use screenshot storage");
            const path = join(dir, entry.name);
            const info = statSync(path);
            const remaining = info.mtimeMs + COMPUTER_USE_IMAGE_TTL_MS - now;
            if (remaining <= 0) rmSync(path);
            else {
              size += info.size;
              count++;
              if (!imagesScheduled) pending.push([path, remaining]);
            }
          }
          for (const [path, remaining] of pending) expire(path, remaining);
          imagesScheduled = true;
          return { size, count };
        },
        catch: (error) => error as Error,
      });
    });

  const storeImage = (response: DaemonResponse): Effect.Effect<Result, Error> =>
    images.with(
      Effect.gen(function* () {
        const data = response.imageData ?? Buffer.alloc(0);
        if (data.length > COMPUTER_USE_IMAGE_MAX_BYTES) return yield* Effect.fail(new Error("computer_use screenshot exceeds 5 MiB"));
        const mime = response.imageContentType ?? "";
        const ext = mime === "image/png" ? ".png" : mime === "image/jpeg" ? ".jpg" : null;
        if (!ext) return yield* Effect.fail(new Error("unsupported screenshot format"));
        const dir = yield* imageDirectory;
        const used = yield* sweep(dir);
        if (used.count >= COMPUTER_USE_IMAGE_MAX_COUNT || used.size + data.length > COMPUTER_USE_IMAGE_BUDGET) {
          return yield* Effect.fail(new Error("computer_use screenshot storage is full; retry after screenshots expire"));
        }
        const path = yield* Effect.try({
          try: () => {
            const path = join(dir, `capture-${randomBytes(8).toString("hex")}${ext}`);
            const fd = openSync(path, "wx", 0o600);
            try {
              writeSync(fd, data);
            } catch (error) {
              rmSync(path, { force: true });
              throw new Error(`save screenshot: ${(error as Error).message}`);
            } finally {
              closeSync(fd);
            }
            return path;
          },
          catch: (error) => error as Error,
        });
        expire(path, COMPUTER_USE_IMAGE_TTL_MS);
        return {
          ok: true,
          image_path: basename(path),
          image_content_type: mime,
          image_width: response.imageWidth ?? 0,
          image_height: response.imageHeight ?? 0,
          image_size_bytes: data.length,
          ...(data.length > 0 && data.length <= COMPUTER_USE_INLINE_IMAGE_MAX_BYTES ? { inline_image_base64: data.toString("base64") } : {}),
        };
      }),
    );

  // Windows uses Cua Driver and the desktop's Point to Ask pipe.
  const windows =
    windowsOverride ??
    (platform.hasWindowsComputerUse
      ? makeWindowsComputerUse({
          executable: cfg.computerUseHelperApp,
          home: join(cfg.computerUseRuntimePath || tmpdir(), "cua-driver"),
          cursorThemes: join(dirname(cfg.computerUseHelperApp), "cursor-themes"),
          env,
          storeImage,
          ...(desktopControl ? { isHeld: () => desktopControl.held(), watchHold: (listener) => desktopControl.watchHold(listener) } : {}),
        })
      : null);

  const readImage = (name: string): Effect.Effect<Result> =>
    images.with(
      Effect.gen(function* () {
        if (!isImageName(name)) return failure("invalid screenshot reference");
        const dir = yield* Effect.exit(imageDirectory);
        if (dir._tag === "Failure") return failure(errorText(dir.cause));
        const swept = yield* Effect.exit(sweep(dir.value));
        if (swept._tag === "Failure") return failure(errorText(swept.cause));
        const path = join(dir.value, name);
        try {
          const info = lstatSync(path);
          if (!info.isFile()) return failure("screenshot expired or unavailable");
          if (info.size > COMPUTER_USE_IMAGE_MAX_BYTES) return failure("screenshot exceeds 5 MiB");
        } catch {
          return failure("screenshot expired or unavailable");
        }
        try {
          const body = readFileSync(path);
          if (body.length > COMPUTER_USE_IMAGE_MAX_BYTES) return failure("screenshot exceeds 5 MiB");
          return { ok: true, image_base64: body.toString("base64") };
        } catch {
          return failure("screenshot unavailable");
        }
      }),
    );

  /** Runs an isolated JS Code-Act script against this connector's Computer Use session (macOS or Windows). */
  const runScript = (params: Record<string, unknown>): Effect.Effect<Result> =>
    Effect.tryPromise({
      try: async (signal) => {
        const args =
          params.args && typeof params.args === "object" && !Array.isArray(params.args)
            ? (params.args as Record<string, unknown>)
            : {};
        const code = typeof args.code === "string" ? args.code : "";
        const timeoutMs =
          typeof args.timeout_ms === "number"
            ? args.timeout_ms
            : typeof args.timeoutMs === "number"
              ? args.timeoutMs
              : undefined;
        if (!code.trim()) return failure("'code' is required for action=\"script\"");
        if (desktopControl?.held()) return userTookControl();
        const sessionId = text(params.session_id).trim();
        const sessionKey = sessionKeyFor(sessionId);
        // A script on the physical screen (phone or Quick CUA) auto-starts there too (scripts cannot call start).
        const physicalScreen = args.virtual_desktop === false;
        let scriptAutoStarted = false;
        const holdAbort = new AbortController();
        let abortedByHold = false;
        const onOuterAbort = () => holdAbort.abort(signal.reason);
        if (signal.aborted) holdAbort.abort(signal.reason);
        else signal.addEventListener("abort", onOuterAbort, { once: true });
        const stopWatchingHold = desktopControl?.watchHold((held) => {
          if (!held) return;
          abortedByHold = true;
          holdAbort.abort(new Error(COMPUTER_USE_USER_TOOK_CONTROL_ERROR));
        });
        try {
          const { outcome, state } = await runComputerUseCodeAct({
            os: windows ? "windows" : "macos",
            code,
            timeoutMs,
            signal: holdAbort.signal,
            invoke: async (subAction, subArgs, rpcSignal) => {
              const res = await Effect.runPromise(
                call({
                  ...(sessionId ? { session_id: sessionId } : {}),
                  ...(params.display !== undefined ? { display: params.display } : {}),
                  action: subAction,
                  args:
                    physicalScreen && subAction === "get_app_state"
                      ? { ...subArgs, virtual_desktop: false }
                      : subArgs,
                }),
                { signal: rpcSignal },
              );
              if (res.auto_started === true) scriptAutoStarted = true;
              return res;
            },
          });
          const scriptActiveAfterAutoStart = scriptAutoStarted && ownedSessions.has(sessionKey);
          if (scriptActiveAfterAutoStart && (abortedByHold || desktopControl?.held() || !outcome.ok)) {
            helpOwed.add(sessionKey);
          }
          const summary = JSON.stringify({
            ...outcome,
            ...(state.lastSnapshotId ? { last_snapshot_id: state.lastSnapshotId } : {}),
            ...(!outcome.ok && scriptActiveAfterAutoStart
              ? { auto_started: true, note: COMPUTER_USE_AUTO_STARTED_ACTIVE_NOTE }
              : {}),
          });
          if (abortedByHold || desktopControl?.held()) {
            return {
              ...userTookControl(),
              text: summary,
            };
          }
          if (!outcome.ok) {
            const error = outcome.error ?? "computer_use script failed";
            return {
              ok: false,
              ...(isUserTookControlError(error) ? { error_code: COMPUTER_USE_USER_TOOK_CONTROL_CODE } : {}),
              ...(scriptActiveAfterAutoStart ? { auto_started: true } : {}),
              error,
              text: summary,
            };
          }
          if (helpOwed.has(sessionKey)) scriptAutoStarted = true;
          if (scriptAutoStarted) helpOwed.delete(sessionKey);
          const autoStartExtra = scriptAutoStarted
            ? { auto_started: true, help: windows ? computerUseBackgroundHelp("windows") : computerUseHelp("background", sessionPhysical.get(sessionKey) === true) }
            : {};
          if (state.lastImageResult && typeof state.lastImageResult.image_path === "string") {
            return { ...state.lastImageResult, ok: true, text: summary, ...autoStartExtra };
          }
          return { ok: true, text: summary, ...autoStartExtra };
        } finally {
          stopWatchingHold?.();
          signal.removeEventListener("abort", onOuterAbort);
        }
      },
      catch: (err) => (err instanceof Error ? err : new Error(String(err))),
    }).pipe(Effect.catch((err) => Effect.succeed(failure(err.message))));

  /** The `computer_use` method: failures are results ({ ok: false, error }), as the agent reads them. */
  const call = (params: Record<string, unknown>): Effect.Effect<Result> =>
    Effect.gen(function* () {
      const action = text(params.action).trim();
      if (!action) return failure("'action' is required");
      const normalized = normalizeComputerUseAction(action);
      if (normalized === "read_image") return yield* readImage(text((params.args as Record<string, unknown> | undefined)?.path));
      if (normalized === "script") return yield* runScript(params);
      const selfTargetError = commaSelfTargetError(params.args);
      if (selfTargetError) return failure(selfTargetError);
      const isHoldProtected = normalized !== "start" && !HOLD_ALLOWED_ACTIONS.has(normalized);
      if (isHoldProtected && desktopControl?.held()) return userTookControl();
      const sessionKey = sessionKeyFor(text(params.session_id));
      const applyAutoStart = (result: Result, key: string, os: "macos" | "windows", autoStarted: boolean, allowHelp = true): Result => {
        if (result.ok === true && allowHelp && (autoStarted || helpOwed.has(key))) {
          helpOwed.delete(key);
          return { ...result, auto_started: true, help: os === "windows" ? computerUseBackgroundHelp("windows") : computerUseHelp("background", sessionPhysical.get(key) === true) };
        }
        if (!result.ok && autoStarted) {
          return {
            ...result,
            auto_started: true,
            ...(ownedSessions.has(key)
              ? { text: [text(result.text).trim(), COMPUTER_USE_AUTO_STARTED_ACTIVE_NOTE].filter(Boolean).join("\n\n") }
              : {}),
          };
        }
        return result;
      };
      if (windows) {
        if (normalized === "mode_help") return { ok: true, mode: "background", help: computerUseBackgroundHelp("windows") };
        const args = params.args && typeof params.args === "object" && !Array.isArray(params.args) ? (params.args as Record<string, unknown>) : {};
        const unsupported = windowsUnsupported(normalized, args);
        if (unsupported) return failure(unsupported);
        if (normalized !== "point_to_ask" && !available()) return failure(`computer_use helper was not found at ${cfg.computerUseHelperApp}`);
        let autoStarted = false;
        if (normalized === "get_app_state" && !windows.owns(sessionKey) && !desktopControl?.held()) {
          if (ownedSessions.delete(sessionKey)) desktopControl?.endAgent(sessionKey);
          helpOwed.delete(sessionKey);
          const started = yield* windows.call("start", { mode: "background" }, sessionKey);
          if (!started.ok) return started;
          ownedSessions.add(sessionKey);
          helpOwed.add(sessionKey);
          desktopControl?.touchAgent(sessionKey);
          if (desktopControl?.held()) return userTookControl();
          autoStarted = true;
        }
        const result = yield* windows.call(normalized, args, sessionKey, cfg.computerUseRuntimePath);
        if (isHoldProtected && desktopControl?.held()) return userTookControl();
        if (result.ok) {
          if (normalized === "start") {
            ownedSessions.add(sessionKey);
            helpOwed.delete(sessionKey);
            desktopControl?.touchAgent(sessionKey);
          } else if (normalized === "end" || normalized === "stop") {
            forgetSession(sessionKey);
          } else if (ownedSessions.has(sessionKey)) {
            desktopControl?.touchAgent(sessionKey);
          }
        } else if (typeof result.error === "string" && SESSION_GONE_PATTERN.test(result.error)) {
          forgetSession(sessionKey);
        }
        if (normalized === "start" && result.ok) {
          const heldNow = desktopControl?.held() === true;
          return {
            ...result,
            help: computerUseBackgroundHelp("windows"),
            ...(heldNow
              ? {
                  held_by_person: true,
                  text: [text(result.text).trim(), COMPUTER_USE_START_HELD_NOTE].filter(Boolean).join("\n\n"),
                }
              : {}),
          };
        }
        return applyAutoStart(result, sessionKey, "windows", autoStarted);
      }
      let request: DaemonRequest;
      if (normalized === "mode_help") {
        try {
          const rawArgs = (params.args ?? {}) as Record<string, unknown>;
          const mode = computerUseMode(rawArgs);
          const physicalScreen = optionalBool(rawArgs, "virtual_desktop") === false;
          return { ok: true, mode, help: computerUseHelp(mode, physicalScreen) };
        } catch (error) {
          return failure((error as Error).message);
        }
      }
      let requestAllowedHelp = helpOwed.has(sessionKey);
      try {
        request = buildDaemonRequest(normalized, params, connectorSessionId, !requestAllowedHelp);
      } catch (error) {
        return failure((error as Error).message);
      }
      const ready = yield* Effect.exit(ensureDaemon);
      if (ready._tag === "Failure") return failure(errorText(ready.cause));
      const heldBeforeSend = desktopControl?.held() === true;
      if ((normalized === "start" && heldBeforeSend) || daemonSyncedHeld !== heldBeforeSend) {
        yield* syncDaemonRemoteHold();
      }
      if (isHoldProtected && desktopControl?.held()) return userTookControl();
      const sent = yield* Effect.exit(send(normalized, request));
      if (sent._tag === "Failure") return failure(errorText(sent.cause));
      let { response, raw, notices } = sent.value;
      if (isHoldProtected && desktopControl?.held()) return userTookControl();
      let autoStarted = false;
      const macSessionKey = request.session_id || sessionKey;
      if (
        normalized === "get_app_state" &&
        !response.ok &&
        NO_ACTIVE_SESSION_PATTERN.test((text(response.error) || text(response.message)).trim())
      ) {
        if (request.session_id) forgetSession(request.session_id);
        if (!desktopControl?.held()) {
          const rawArgs = params.args && typeof params.args === "object" && !Array.isArray(params.args) ? (params.args as Record<string, unknown>) : {};
          const appName = text(rawArgs.app).trim();
          const title = text(rawArgs.title).trim();
          let startReq: DaemonRequest;
          try {
            const physicalAutoStart = optionalBool(rawArgs, "virtual_desktop") === false;
            const startArgs: Record<string, unknown> = {
              mode: "background",
              ...(!physicalAutoStart && appName ? { apps: [appName] } : {}),
              ...(title ? { title } : {}),
              ...(rawArgs.virtual_desktop !== undefined ? { virtual_desktop: rawArgs.virtual_desktop } : {}),
            };
            startReq = buildDaemonRequest("start", { ...params, args: startArgs }, connectorSessionId);
          } catch (error) {
            return failure((error as Error).message);
          }
          const autoStartPhysical = (startReq.action?.start as Record<string, unknown> | undefined)?.virtual_desktop === false;
          const heldBeforeStart = desktopControl?.held() === true;
          if (heldBeforeStart || daemonSyncedHeld !== heldBeforeStart) yield* syncDaemonRemoteHold();
          const started = yield* Effect.exit(send("start", startReq));
          if (started._tag === "Failure") return failure(errorText(started.cause));
          if (!started.value.response.ok) {
            return connectorResponse("start", startReq, started.value.response, started.value.raw, started.value.notices);
          }
          if (startReq.session_id) {
            ownedSessions.add(startReq.session_id);
            helpOwed.add(startReq.session_id);
            sessionPhysical.set(startReq.session_id, autoStartPhysical);
            desktopControl?.touchAgent(startReq.session_id);
          }
          if (desktopControl?.held()) return userTookControl();
          requestAllowedHelp = true;
          const retryRequest = buildDaemonRequest("get_app_state", params, connectorSessionId, false);
          const retried = yield* Effect.exit(send("get_app_state", retryRequest));
          if (retried._tag === "Failure") return applyAutoStart(failure(errorText(retried.cause)), macSessionKey, "macos", true);
          ({ response, raw, notices } = retried.value);
          autoStarted = true;
          if (isHoldProtected && desktopControl?.held()) return userTookControl();
        }
      }
      if (response.ok && request.session_id) {
        if (normalized === "start") {
          ownedSessions.add(request.session_id);
          helpOwed.delete(request.session_id);
          sessionPhysical.set(request.session_id, (request.action?.start as Record<string, unknown> | undefined)?.virtual_desktop === false);
          desktopControl?.touchAgent(request.session_id);
        } else if (normalized === "end" || normalized === "stop") {
          forgetSession(request.session_id);
        } else if (ownedSessions.has(request.session_id)) {
          desktopControl?.touchAgent(request.session_id);
        }
      } else if (!response.ok && request.session_id && SESSION_GONE_PATTERN.test(text(response.error) || text(response.message))) {
        forgetSession(request.session_id);
      }
      const sentNoHelp = !requestAllowedHelp && (request.action?.[normalized] as Record<string, unknown> | undefined)?.no_help === true;
      const withAutoStart = (result: Result): Result => applyAutoStart(result, macSessionKey, "macos", autoStarted, !sentNoHelp);
      if (response.ok && response.imageData && response.imageData.length > 0) {
        const stored = yield* Effect.exit(storeImage(response));
        // Background snapshots carry the window's accessibility tree beside its screenshot; the agent needs both from
        // the same call.
        const state = (response.text ?? "").trim();
        if (stored._tag === "Failure") {
          // A capture has nothing else to return. Any other action returns its state: an action that already ran must
          // not read as failed, or the agent would repeat it.
          if (CAPTURE_ONLY_ACTIONS.has(normalized)) return failure(errorText(stored.cause));
          const note = screenshotNotKept(errorText(stored.cause), !STATE_READ_ACTIONS.has(normalized));
          return withAutoStart({ ok: true, text: [state, note].filter(Boolean).join("\n\n") });
        }
        return withAutoStart(state ? { ...stored.value, text: state } : stored.value);
      }
      const rendered = connectorResponse(normalized, request, response, raw, notices);
      if (normalized === "start" && rendered.ok && desktopControl?.held()) {
        return {
          ...rendered,
          held_by_person: true,
          text: [text(rendered.text).trim(), COMPUTER_USE_START_HELD_NOTE].filter(Boolean).join("\n\n"),
        };
      }
      return withAutoStart(rendered);
    });

  /** Clears expired screenshots left by an earlier process. */
  const sweepAtStart: Effect.Effect<void> = Effect.suspend(() => {
    if (!cfg.computerUseRuntimePath) return Effect.void;
    const dir = join(cfg.computerUseRuntimePath, "screenshots");
    try {
      statSync(dir);
    } catch {
      return Effect.void;
    }
    return images.with(sweep(dir)).pipe(Effect.asVoid, Effect.ignore);
  });

  const toolAvailable = () => available() || (windows !== null && pointToAskAvailable(cfg.computerUseRuntimePath));
  return { available: toolAvailable, call, shutdown, helperCommand, storeImage, readImage, imageDirectory, sweepAtStart, ensureDaemon, authToken: token };
}

export type ComputerUse = ReturnType<typeof makeComputerUse>;

function errorText(cause: Cause.Cause<unknown>): string {
  const error = Cause.squash(cause);
  return error instanceof Error ? error.message : String(error);
}

function decodeResponse(value: unknown): { response: DaemonResponse; raw: Record<string, unknown> } {
  const raw = value && typeof value === "object" ? { ...(value as Record<string, unknown>) } : {};
  const response = raw as DaemonResponse & { imageData?: any };
  const decoded: DaemonResponse = { ...response, imageData: typeof raw.imageData === "string" ? Buffer.from(raw.imageData, "base64") : undefined };
  return { response: decoded, raw };
}

function permissionMap(permissions: Permissions | undefined): Permissions | null {
  return permissions ? { accessibility: !!permissions.accessibility, screenRecording: !!permissions.screenRecording } : null;
}

function connectorResponse(action: string, request: DaemonRequest, response: DaemonResponse, raw: Record<string, unknown>, notices: string[]): Result {
  const permissions = permissionMap(response.permissions);
  if (!response.ok) {
    let message = ((response.error ?? "").trim() ? response.error! : (response.message ?? "")).trim();
    if (!message && response.interrupted) message = "computer_use was interrupted";
    const finalError = message || "computer_use failed";
    const result: Result = {
      ok: false,
      ...(isUserTookControlError(finalError) ? { error_code: COMPUTER_USE_USER_TOOK_CONTROL_CODE } : {}),
      error: finalError,
      interrupted: !!response.interrupted,
    };
    if (permissions) result.permissions = permissions;
    return result;
  }
  const message = [...notices, ...((response.message ?? "").trim() ? [response.message!] : [])].join("\n\n");
  const startAction = request.action?.start as Record<string, unknown> | undefined;
  const mode = text(startAction?.mode);
  const result: Result =
    action === "start"
      ? { ok: true, message: message || "session started", mode, help: computerUseHelp(mode, startAction?.virtual_desktop === false), text: render(response, raw) }
      : { ok: true, text: render(response, raw) || message };
  if (permissions) result.permissions = permissions;
  return result;
}

function render(response: DaemonResponse, raw: Record<string, unknown>): string {
  const parts: string[] = [];
  if ((response.message ?? "").trim()) parts.push(response.message!.trim());
  const word = (granted: boolean) => (granted ? "granted" : "missing");
  if (response.permissions) parts.push(`Permissions\n  Accessibility: ${word(!!response.permissions.accessibility)}\n  Screen Recording: ${word(!!response.permissions.screenRecording)}`);
  if (response.active !== undefined || response.state) {
    const runtime: string[] = [];
    if (response.active !== undefined) runtime.push(`Active: ${response.active ? "yes" : "no"}`);
    if (response.state) runtime.push(`State: ${response.state}`);
    parts.push(`Runtime\n  ${runtime.join("\n  ")}`);
  }
  if ((response.coordinate ?? []).length >= 2) parts.push(`Cursor\n  Position: (${response.coordinate![0]}, ${response.coordinate![1]})`);
  if ((response.instructions ?? "").trim()) parts.push(`How to fix it\n  ${response.instructions!.trim().replaceAll("\n", "\n  ")}`);
  if ((response.text ?? "").trim()) parts.push(response.text!.trim());
  if (parts.length) return parts.join("\n\n");
  const { imageData: _image, ...rest } = raw;
  return JSON.stringify(rest, null, 2);
}

// Request building.

function intValue(value: unknown): number | null | "invalid" {
  if (value === undefined || value === null) return null;
  if (typeof value === "number") return Number.isInteger(value) ? value : "invalid";
  if (typeof value === "string") {
    if (!value.trim()) return null;
    return /^[+-]?\d+$/.test(value.trim()) ? Number.parseInt(value.trim(), 10) : "invalid";
  }
  return "invalid";
}

function requiredInt(args: Record<string, unknown>, key: string): number {
  if (!(key in args)) throw new Error(`'${key}' is required`);
  const value = intValue(args[key]);
  if (value === null || value === "invalid") throw new Error(`'${key}' must be an integer`);
  return value;
}

function optionalInt(args: Record<string, unknown>, key: string): number | null {
  const value = intValue(args[key]);
  if (value === "invalid") throw new Error(`'${key}' must be an integer`);
  return value;
}

function requiredFloat(args: Record<string, unknown>, key: string): number {
  if (!(key in args)) throw new Error(`'${key}' is required`);
  const value = args[key];
  if (typeof value === "number" && Number.isFinite(value)) return value;
  if (typeof value === "string" && value.trim() && Number.isFinite(Number(value.trim()))) return Number(value.trim());
  throw new Error(`'${key}' must be a number`);
}

function optionalFloat(args: Record<string, unknown>, key: string): number | null {
  if (!(key in args) || args[key] === undefined || args[key] === null) return null;
  const value = args[key];
  if (typeof value === "number") {
    if (Number.isFinite(value)) return value;
    throw new Error(`'${key}' must be a finite number`);
  }
  if (typeof value === "string") {
    const trimmed = value.trim();
    if (!trimmed) return null;
    const parsed = Number(trimmed);
    if (Number.isFinite(parsed)) return parsed;
  }
  throw new Error(`'${key}' must be a finite number`);
}

function requiredText(args: Record<string, unknown>, key: string): string {
  const value = text(args[key]).trim();
  if (!value) throw new Error(`'${key}' is required`);
  return value;
}

/** Start's mode. Background is the only mode: it reads the target window's accessibility tree and acts on its elements
 * without taking over the user's screen. */
function computerUseMode(args: Record<string, unknown>): "background" {
  const mode = text(args.mode).trim();
  if (mode === "" || mode === "background") return "background";
  throw new Error(`Computer Use runs in background mode only, got ${JSON.stringify(mode)}`);
}

/** Start's payload. The optional title names the task in the macOS notch; without one it shows the app being operated. */
function startPayload(args: Record<string, unknown>): Record<string, unknown> {
  const apps = Array.isArray(args.apps) ? args.apps.map((a) => text(a).trim()).filter(Boolean) : [];
  const title = text(args.title).replace(/\s+/g, " ").trim();
  const virtualDesktop = optionalBool(args, "virtual_desktop");
  return {
    apps,
    mode: computerUseMode(args),
    ...(title ? { title } : {}),
    ...(virtualDesktop === undefined ? {} : { virtual_desktop: virtualDesktop }),
  };
}

function optionalBool(args: Record<string, unknown>, key: string): boolean | undefined {
  if (!(key in args) || args[key] === undefined || args[key] === null) return undefined;
  if (typeof args[key] === "boolean") return args[key];
  if (typeof args[key] === "string") {
    const v = args[key].trim().toLowerCase();
    if (v === "true" || v === "1") return true;
    if (v === "false" || v === "0") return false;
  }
  throw new Error(`'${key}' must be a boolean`);
}

const MAX_BATCH_STEPS = 20;
const CLICK_BUTTONS = new Set(["left", "right", "middle"]);
const CLICK_MODIFIERS = new Set(["cmd", "command", "super", "meta", "shift", "opt", "option", "alt", "ctrl", "control"]);
const CLICK_ALIAS_DEFAULTS: Record<string, Record<string, unknown>> = {
  click: {}, left_click: {}, right_click: { button: "right" }, middle_click: { button: "middle" }, double_click: { clicks: 2 }, triple_click: { clicks: 3 },
};
const HOVER_ALIASES = new Set(["hover", "mouse_move", "move"]);
const SCROLL_DIRECTIONS = new Set(["up", "down", "left", "right"]);
const POINT_TO_ASK_OPS = new Set(["open", "hover", "select", "select_region", "submit", "state", "cancel"]);
const MAX_SCROLL_PAGES = 20;

export function pointToAskPayload(args: Record<string, unknown>): Record<string, unknown> {
  const op = normalizeComputerUseAction(requiredText(args, "op")).toLowerCase();
  if (!POINT_TO_ASK_OPS.has(op)) {
    throw new Error("'op' must be one of: open, hover, select, select_region, submit, state, cancel");
  }
  const out: Record<string, unknown> = { op };
  const snapshotId = text(args.snapshot_id).trim();
  if (snapshotId) out.snapshot_id = snapshotId;
  const elementIndex = optionalInt(args, "element_index");
  if (elementIndex !== null) {
    if (!snapshotId) throw new Error("'snapshot_id' is required when 'element_index' is provided");
    out.element_index = elementIndex;
  }
  const x = optionalFloat(args, "x");
  const y = optionalFloat(args, "y");
  if ((x === null) !== (y === null)) {
    throw new Error("'x' and 'y' must both be provided");
  }
  if (x !== null && y !== null) {
    out.x = x;
    out.y = y;
  }
  if (op === "hover" && elementIndex === null && (x === null || y === null)) {
    throw new Error("point_to_ask hover requires 'element_index' (with 'snapshot_id') or 'x' and 'y'");
  }
  if (op === "select_region") {
    if (x === null || y === null) throw new Error("point_to_ask select_region requires 'x' and 'y'");
    const w = requiredFloat(args, "w");
    const h = requiredFloat(args, "h");
    if (w <= 0 || h <= 0) throw new Error("point_to_ask select_region requires positive 'w' and 'h'");
    out.w = w;
    out.h = h;
  }
  if (op === "submit") {
    out.text = requiredText(args, "text");
  }
  return out;
}

function assignScroll(src: Record<string, unknown>, out: Record<string, unknown>) {
  const direction = text(src.direction).trim().toLowerCase();
  if (!SCROLL_DIRECTIONS.has(direction)) throw new Error("'direction' must be up, down, left, or right");
  out.direction = direction;
  const pages = optionalInt(src, "pages");
  if (pages !== null) {
    if (pages < 1 || pages > MAX_SCROLL_PAGES) throw new Error(`'pages' must be an integer from 1 to ${MAX_SCROLL_PAGES}`);
    out.pages = pages;
  }
}

function assignTarget(src: Record<string, unknown>, out: Record<string, unknown>) {
  if ("element_index" in src && src.element_index !== undefined && src.element_index !== null) {
    out.element_index = requiredInt(src, "element_index");
  } else {
    out.x = requiredInt(src, "x");
    out.y = requiredInt(src, "y");
  }
}

function assignClickExtras(src: Record<string, unknown>, out: Record<string, unknown>) {
  if (src.button !== undefined && src.button !== null) {
    const b = typeof src.button === "string" ? src.button.trim().toLowerCase() : "";
    if (!CLICK_BUTTONS.has(b)) throw new Error("'button' must be left, right, or middle");
    out.button = b;
  }
  const clicks = optionalInt(src, "clicks") ?? optionalInt(src, "count");
  if (clicks !== null) {
    if (clicks < 1 || clicks > 3) throw new Error("'clicks' must be 1, 2, or 3");
    out.clicks = clicks;
  }
  const raw = src.modifiers ?? src.modifier;
  if (raw !== undefined && raw !== null) {
    if (!Array.isArray(raw) && typeof raw !== "string") throw new Error("'modifiers' must be a string or array of strings");
    const mods = (Array.isArray(raw) ? raw : raw.split(",")).map((m) => {
      if (typeof m !== "string") throw new Error("'modifiers' must contain strings");
      return m.trim().toLowerCase();
    }).filter(Boolean);
    for (const m of mods) if (!CLICK_MODIFIERS.has(m)) throw new Error(`invalid modifier ${JSON.stringify(m)}`);
    if (mods.length) out.modifiers = mods;
  }
}

/** Windows drives Cua Driver, which clicks with the left button once and scrolls elements only. A request it cannot
 * carry out as asked fails here, before anything is sent, instead of turning into a plain left click. A batch is checked
 * whole before its first step runs. */
export function windowsUnsupported(action: string, args: Record<string, unknown>): string | null {
  const check = (op: string, step: Record<string, unknown>, where: string): string | null => {
    if (HOVER_ALIASES.has(op)) return `${where}hover is not supported on Windows`;
    if (op === "press_global_key") return `${where}press_global_key is not supported on Windows`;
    if (op === "point_to_ask" && where) return `${where}unsupported op "point_to_ask"`;
    if (op in CLICK_ALIAS_DEFAULTS) {
      if (op !== "click") return `${where}${op} is not supported on Windows; use click (a single left click)`;
      const extras: Record<string, unknown> = {};
      try {
        assignClickExtras(step, extras);
      } catch (error) {
        return `${where}${(error as Error).message}`;
      }
      if ((extras.button ?? "left") !== "left") return `${where}only left clicks are supported on Windows`;
      if ((extras.clicks ?? 1) !== 1) return `${where}double and triple clicks are not supported on Windows`;
      if (extras.modifiers) return `${where}clicks with modifiers are not supported on Windows`;
      return null;
    }
    if (op === "scroll") {
      if (step.element_index === undefined || step.element_index === null) return `${where}scroll needs element_index on Windows; scrolling at x/y is not supported`;
      try {
        assignScroll(step, {});
      } catch (error) {
        return `${where}${(error as Error).message}`;
      }
    }
    return null;
  };
  if (action !== "actions") return check(action, args, "");
  if (!Array.isArray(args.steps)) return null;
  for (const [index, raw] of args.steps.entries()) {
    if (!raw || typeof raw !== "object" || Array.isArray(raw)) continue;
    const step = raw as Record<string, unknown>;
    const reason = check(normalizeComputerUseAction(text(step.op ?? step.action)).toLowerCase(), step, `steps[${index}]: `);
    if (reason) return reason;
  }
  return null;
}

function validateBatchStep(raw: unknown, stepNumber: number): Record<string, unknown> {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) {
    throw new Error(`steps[${stepNumber - 1}] must be an object`);
  }
  const step = raw as Record<string, unknown>;
  const op = normalizeComputerUseAction(text(step.op ?? step.action));
  if (!op) throw new Error(`steps[${stepNumber - 1}] is missing 'op'`);
  const out: Record<string, unknown> = { op };
  if (op in CLICK_ALIAS_DEFAULTS) {
    out.op = "click";
    Object.assign(out, CLICK_ALIAS_DEFAULTS[op]);
    assignTarget(step, out);
    assignClickExtras(step, out);
    return out;
  }
  if (HOVER_ALIASES.has(op)) {
    out.op = "hover";
    assignTarget(step, out);
    return out;
  }
  switch (op) {
    case "type_text": {
      if (!text(step.text)) throw new Error(`steps[${stepNumber - 1}] (type_text): 'text' is required`);
      out.text = step.text;
      const idx = optionalInt(step, "element_index");
      if (idx !== null) out.element_index = idx;
      return out;
    }
    case "set_value":
      if (typeof step.value !== "string") throw new Error(`steps[${stepNumber - 1}] (set_value): 'value' is required`);
      out.element_index = requiredInt(step, "element_index");
      out.value = step.value;
      return out;
    case "press_key":
      out.key = requiredText(step, "key" in step ? "key" : "combo");
      return out;
    case "scroll":
      assignTarget(step, out);
      assignScroll(step, out);
      return out;
    case "perform_secondary_action":
      out.element_index = requiredInt(step, "element_index");
      out.action = requiredText(step, "action");
      return out;
    case "drag":
      for (const key of ["from_x", "from_y", "to_x", "to_y"]) out[key] = requiredInt(step, key);
      return out;
    case "wait": {
      const ms = optionalInt(step, "ms") ?? optionalInt(step, "milliseconds") ?? 200;
      out.ms = Math.max(0, Math.min(5000, ms));
      return out;
    }
    default:
      throw new Error(`steps[${stepNumber - 1}]: unsupported op ${JSON.stringify(op)}`);
  }
}

/** The background-mode actions, which act on a snapshot from get_app_state. click, scroll and drag exist in both modes;
 * a snapshot_id selects the background form. Null for a foreground action. */
function backgroundPayload(action: string, args: Record<string, unknown>, noHelp = false): Record<string, unknown> | null {
  const snapshotId = text(args.snapshot_id).trim();
  const screenshot = optionalBool(args, "screenshot");
  const full = optionalBool(args, "full");
  const outputFlags: Record<string, unknown> = {
    ...(screenshot === undefined ? {} : { screenshot }),
    ...(full === undefined ? {} : { full }),
    ...(noHelp ? { no_help: true } : {}),
  };
  if (action === "get_app_state") {
    const title = text(args.window_title).trim();
    return { app: requiredText(args, "app"), ...(title ? { window_title: title } : {}), ...outputFlags };
  }
  if (["type_text", "set_value", "press_key", "perform_secondary_action", "actions", "hover"].includes(action)) {
    if (!snapshotId) throw new Error("'snapshot_id' is required; call get_app_state first");
  } else if (!(action in CLICK_ALIAS_DEFAULTS || HOVER_ALIASES.has(action) || action === "scroll" || action === "drag") || !snapshotId) return null;
  const payload: Record<string, unknown> = { snapshot_id: snapshotId, ...outputFlags };
  const optional = (key: string) => {
    const value = optionalInt(args, key);
    if (value !== null) payload[key] = value;
  };
  if (action in CLICK_ALIAS_DEFAULTS) {
    assignTarget(args, payload);
    assignClickExtras(args, payload);
    return payload;
  }
  if (HOVER_ALIASES.has(action)) {
    assignTarget(args, payload);
    return payload;
  }
  switch (action) {
    case "actions": {
      if (!Array.isArray(args.steps) || args.steps.length === 0) throw new Error("'steps' must be a non-empty array");
      if (args.steps.length > MAX_BATCH_STEPS) throw new Error(`at most ${MAX_BATCH_STEPS} steps are allowed`);
      payload.steps = args.steps.map((step, index) => validateBatchStep(step, index + 1));
      break;
    }
    case "type_text":
      // Typed text and a field's value go as written: spaces and newlines are part of them.
      if (!text(args.text)) throw new Error("'text' is required");
      payload.text = args.text;
      optional("element_index");
      break;
    case "set_value":
      // An empty value clears the field.
      if (typeof args.value !== "string") throw new Error("'value' is required");
      Object.assign(payload, { element_index: requiredInt(args, "element_index"), value: args.value });
      break;
    case "press_key":
      payload.key = requiredText(args, "key");
      break;
    case "perform_secondary_action":
      Object.assign(payload, { element_index: requiredInt(args, "element_index"), action: requiredText(args, "action") });
      break;
    case "scroll":
      assignTarget(args, payload);
      assignScroll(args, payload);
      break;
    case "drag":
      for (const key of ["from_x", "from_y", "to_x", "to_y"]) payload[key] = requiredInt(args, key);
      break;
  }
  return payload;
}

function buildDaemonRequest(action: string, params: Record<string, unknown>, defaultSessionId?: string, noHelp = false): DaemonRequest {
  const args = params.args && typeof params.args === "object" && !Array.isArray(params.args) ? (params.args as Record<string, unknown>) : {};
  const request: DaemonRequest = {};
  const sessionId = text(params.session_id).trim() || (defaultSessionId ?? "").trim();
  for (const source of [args, params]) {
    if (!("display" in source)) continue;
    const display = intValue(source.display);
    if (display === "invalid") throw new Error("'display' must be an integer");
    if (display !== null) {
      request.display = display;
      break;
    }
  }
  const thinking = text(params.thinking).trim();
  if (thinking) request.thinking = thinking;
  const act = (name: string, payload: Record<string, unknown> = {}) => (request.action = { [name]: payload });
  const xy = () => ({ x: requiredInt(args, "x"), y: requiredInt(args, "y") });
  const withModifier = (payload: Record<string, unknown>) => {
    const modifier = text(args.modifier).trim();
    return modifier ? { ...payload, modifier } : payload;
  };
  const background = backgroundPayload(action, args, noHelp);
  if (background) {
    if (sessionId) request.session_id = sessionId;
    act(action, background);
    return request;
  }
  switch (action) {
    case "open_permission_flow":
      request.control = "open-permission-flow";
      break;
    case "start":
      act("start", startPayload(args));
      break;
    case "end":
    case "stop":
      act("end");
      break;
    case "status":
    case "permissions_status":
    case "list_windows":
    case "wait":
      act(action);
      break;
    case "list_applications":
    case "list_apps":
      act("list_applications");
      break;
    case "screenshot":
    case "get_screenshot":
      act("get_screenshot");
      break;
    case "screen_size":
    case "get_screen_size":
      act("get_screen_size");
      break;
    case "cursor_position":
    case "get_cursor_position":
      act("get_cursor_position");
      break;
    case "zoom":
      act("zoom", { x1: requiredInt(args, "x1"), y1: requiredInt(args, "y1"), x2: requiredInt(args, "x2"), y2: requiredInt(args, "y2") });
      break;
    case "click":
    case "left_click":
    case "right_click":
    case "middle_click":
      act(action === "click" ? "left_click" : action, withModifier(xy()));
      break;
    case "double_click":
    case "triple_click":
    case "mouse_move":
      act(action, xy());
      break;
    case "left_click_drag":
      act("left_click_drag", { from_x: requiredInt(args, "from_x"), from_y: requiredInt(args, "from_y"), to_x: requiredInt(args, "to_x"), to_y: requiredInt(args, "to_y") });
      break;
    case "left_mouse_down":
    case "left_mouse_up": {
      const payload: Record<string, unknown> = {};
      const x = optionalInt(args, "x");
      const y = optionalInt(args, "y");
      if (x !== null) payload.x = x;
      if (y !== null) payload.y = y;
      act(action, payload);
      break;
    }
    case "scroll": {
      const position = xy();
      const direction = requiredText(args, "direction");
      act("scroll", withModifier({ direction, ...position, amount: optionalInt(args, "amount") ?? 3 }));
      break;
    }
    case "key":
      act("key", { combo: requiredText(args, "combo") });
      break;
    case "press_global_key":
      act("press_global_key", { key: requiredText(args, "key") });
      break;
    case "point_to_ask":
      act("point_to_ask", pointToAskPayload(args));
      break;
    case "type":
    case "thinking":
      act(action, { text: requiredText(args, "text") });
      break;
    case "focus":
      act("focus", { app: requiredText(args, "app"), window: requiredText(args, "window") });
      break;
    case "hold_key":
      act("hold_key", { key: requiredText(args, "key"), duration: requiredFloat(args, "duration") });
      break;
    case "wait_action":
      act("wait_action", { duration: requiredFloat(args, "duration") });
      break;
    default:
      throw new Error(`unsupported computer_use action ${JSON.stringify(action)}`);
  }
  if (sessionId && request.action) request.session_id = sessionId;
  return request;
}

export function computerUseHelp(mode: string, physicalScreen = false): string {
  return computerUseBackgroundHelp("macos", physicalScreen);
}

export function computerUseBackgroundHelp(os: "macos" | "windows" = "macos", physicalScreen = false): string {
  if (os === "macos" && physicalScreen) {
    return `ComputerUse — Physical-screen mode (virtual_desktop: false)
Drives one macOS app window via its accessibility tree.
get_app_state(args.app) will launch and bring the target app to the foreground automatically; always target the app the user asked for.
Rules:
- Every get_app_state/action returns a fresh snapshot_id and bounded state (<app_state> or <app_state_diff>; pass args.full=true for full tree, args.screenshot=true for visuals).
- Reuse snapshot_id directly without re-calling get_app_state. Prefer element_index over x/y (use x/y screenshot pixels only when missing from the tree).
- On a stale-state error, call get_app_state and retry with the new snapshot_id.
- Prefer action="actions" (steps: [{op, ...}], up to 20 steps settled once) or action="script" (async JS with \`cua\`, \`log\`, \`sleep\`) to batch multi-step flows.
- On \`user_took_control\`, stop calling Computer Use immediately, tell the user you paused, and wait until they return control before calling get_app_state.
Actions (args.snapshot_id): get_app_state {app, window_title?, screenshot?, full?}, list_apps, click {element_index | x,y, button?, clicks?, modifiers?}, hover,
type_text {text, element_index?}, set_value {element_index, value}, press_key {key},
scroll {element_index | x,y, direction, pages?}, perform_secondary_action {element_index, action}, drag {from_x,from_y,to_x,to_y}, point_to_ask, end/stop.
Global shortcut (no snapshot_id, no snapshot returned): press_global_key {key} — sends a modified chord to the whole system / frontmost app (quit/lock/logout refused).
`;
  }
  const launchRule =
    os === "windows"
      ? 'Never activate or bring an already-running app to the foreground. Only when list_apps does not show the app, launch it via env.exec "Start-Process <App>".'
      : 'Pass target app names in start (args.apps) or get_app_state (args.app): on macOS, Computer Use launches installed apps silently in the background without stealing focus. NEVER bring an app to the foreground or steal focus (never run `open -a <App>` or AppleScript `activate`). Only if get_app_state cannot find an app outside standard Applications folders, launch it in the background with env.exec "open -g -a <App>" (always include `-g`), then call get_app_state.';
  const shortcut = os === "windows" ? '"ctrl+a"' : '"cmd+a"';
  const mac = os === "macos";
  const treeDesc = mac ? "bounded accessibility tree (pass args.full=true for full tree)" : "full accessibility tree";
  return `ComputerUse background mode

Background mode drives one native desktop app window through its accessibility tree. The user keeps their screen, pointer and keyboard; other apps are never touched. Never use Computer Use to open URLs, drive a web browser, or automate Comma itself — use direct APIs, the cloud browser, or Comma's in-app browser via env.exec (\`comma run\` / \`comma call in-app-browser\`). Pass action-specific inputs under args, and a short top-level thinking string with each action.

Rules:
- Work on one app at a time: the app named in get_app_state. Name the app the task is about; never act on whatever window happens to be in front.
- ${launchRule}
- Every get_app_state and every action returns a fresh snapshot_id and updated state (compact <app_state_diff> after actions, or budgeted <app_state>; pass args.full=true for full tree).
- Screenshots are captured on get_app_state, coordinate actions, and sparse trees automatically; element actions skip screenshots by default for speed — pass args.screenshot=true whenever you need to inspect visuals.
- Prefer action="actions" to batch sequential steps (up to 20 steps settled once at the end), or action="script" for loops/conditionals/multi-step extraction in one tool turn.
- Check that the state is the target app and window before acting. If it is not, call get_app_state for the target app again instead of acting.
- Prefer element_index from the latest state over x/y. Use x/y (screenshot pixels of the latest state) only for elements missing from the tree.
- A snapshot_id is valid until the UI changes. On a stale-state error, call get_app_state and retry with the new snapshot_id.
- If any call or script fails with \`user_took_control\` (the user took control in Comma), stop calling Computer Use actions immediately, tell the user you paused for them, and wait until they return control before calling get_app_state to refresh and continue.
- Decide what success looks like before acting, and confirm it from the returned tree/diff (for a switch or checkbox, its value) rather than from a screenshot alone.

Session:
- Only one Computer Use session can be active at a time. Calling get_app_state automatically starts a background session if none is active; if another task is using Computer Use, wait for it to finish instead of calling stop.
- start: optional — only needed to pre-launch multiple apps (args.apps? = [app names]) or set args.title? explicitly
- status or permissions-status: inspect permissions and session state (only needed if an action reports missing permissions)
- open-permission-flow: open CommaComputerUse's guided permission flow
- end or stop: end the session

Inspection:
- list_apps: running apps with their bundle ids
- get_app_state: args.app (name or bundle id), args.window_title?, args.screenshot? (default true) -> snapshot_id, ${treeDesc}, screenshot

Actions (each takes args.snapshot_id from the latest state; optional args.screenshot?: boolean, args.full?: boolean; returns the settled new state):
- actions: args.steps = [{op, ...}, ...] (1..20 sequential steps settled once at the end; ops: click, ${mac ? "hover, " : ""}type_text, set_value, press_key, scroll, perform_secondary_action, drag, wait {ms})
- script: args.code (async JS body), args.timeout_ms? (default 30000, max 110000) — isolated JS Code-Act runner with global \`cua\` (auto-tracks \`cua.lastSnapshotId\` / \`cua.lastText\`: \`listApps\`, \`getAppState\`, \`click\`, ${mac ? "\`hover\`, " : ""}\`typeText\`, \`setValue\`, \`pressKey\`, \`scroll\`, \`secondaryAction\`, \`drag\`, \`actions\`), \`log\`, \`sleep\`, \`help()\`; \`return <value>\` returns JSON.
${
  mac
    ? `- click: args.element_index, or args.x and args.y; optional args.button ("left"|"right"|"middle"), args.clicks (1..3), args.modifiers (["cmd","shift","opt","ctrl"])
- hover: args.element_index, or args.x and args.y (trigger tooltips/menus without clicking)`
    : "- click: args.element_index, or args.x and args.y (a single left click)"
}
- type_text: args.text, args.element_index? (defaults to the focused element)
- set_value: args.element_index, args.value
- press_key: args.key (e.g. ${shortcut}, "return")
${
  mac
    ? `- press_global_key: args.key, a chord with a modifier (e.g. "option+command+space"). It needs no snapshot_id and goes to the whole system as from the keyboard, so another app's global shortcut fires; with no such shortcut, the user's front app gets the keys. Quit, lock and log-out chords are refused.
- point_to_ask: args.op ("open"|"hover"|"select"|"select_region"|"submit"|"state"|"cancel"), optional snapshot_id + element_index or x/y (plus w/h for select_region), text for submit. Drives Comma's real Point to Ask overlay on the physical screen (virtual_desktop: false) without guessing global shortcuts: open -> hover (blue AX highlight) -> select -> submit.
`
    : "- point_to_ask: call separately with args.op (open, hover, select, select_region, submit, state, cancel). Without snapshot_id, use logical screen coordinates (DIP) as in state.bounds. With snapshot_id, use element_index or screenshot pixels (x/y). Include w/h in the same units for select_region and text for submit.\n"
}- scroll: ${mac ? "args.element_index or args.x and args.y" : "args.element_index"}, args.direction ("up"|"down"|"left"|"right"), args.pages? (1..${MAX_SCROLL_PAGES})
- perform_secondary_action: args.element_index, args.action (an action name listed on that element)
- drag: args.from_x, args.from_y, args.to_x, args.to_y
`;
}

const COMMA_SELF_TARGETS = new Set([
  "comma",
  "comma desktop",
  "comma staging",
  "comma beta",
  "comma dev",
  "comma canary",
  "surf.comma.desktop",
  "surf.comma.desktop.staging",
  "surf.comma.desktop.dev",
  "surf.cue.desktop",
  "surf.cue.desktop.staging",
  "surf.cue.desktop.dev",
  "surf.cue.comma",
]);

function isCommaSelfTarget(raw: unknown): boolean {
  if (typeof raw !== "string") return false;
  const trimmed = raw.trim().toLowerCase();
  const base = trimmed.split(/[\\/]/).pop() ?? trimmed;
  const normalized = base.replace(/\.(app|exe)$/, "");
  return COMMA_SELF_TARGETS.has(trimmed) || COMMA_SELF_TARGETS.has(normalized);
}

export function commaSelfTargetError(args: unknown): string | null {
  if (!args || typeof args !== "object" || Array.isArray(args)) return null;
  const record = args as Record<string, unknown>;
  const targets: unknown[] = [record.app];
  if (Array.isArray(record.apps)) targets.push(...record.apps);
  if (targets.some(isCommaSelfTarget)) {
    return (
      "computer_use_self_target: env.computer_use cannot automate Comma itself. " +
      "Use env.exec with `comma run` / `comma call in-app-browser` for web tasks in Comma's in-app browser, " +
      "or `comma call <module>` for Comma settings."
    );
  }
  return null;
}
