// Windows Live Control Named Pipe transport adapter.
// Shares the exact NDJSON `live.control` wire contract and session state machine in `live-control.ts`,
// strictly separated from Cua Driver (`cua-driver.exe` / `computer-use-windows.ts`).
import { randomBytes } from "node:crypto";
import type { ChildProcess } from "node:child_process";
import { statSync } from "node:fs";
import { createConnection, type Socket } from "node:net";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { Clock, Duration, Effect } from "effect";
import { killGroup, spawnGroup } from "./child.ts";
import {
  WINDOWS_LIVE_CONTROL_DRIVER_NAME,
  isWindowsNamedPipePath,
  windowsLiveControlPipePathForRuntime,
} from "./computer-use-paths.ts";
import { Mutex } from "./locks.ts";
import type { LiveControlTransport } from "./live-control.ts";
import { platform } from "../platform/index.ts";

const CUA_DRIVER_BASENAMES = new Set(["cua-driver.exe", "cua-driver-uia.exe", "cua-cursor-theme.exe"]);
const DAEMON_START_TIMEOUT_MS = 15_000;
const DAEMON_PROBE_INTERVAL_MS = 25;
const DAEMON_PROBE_CONNECT_MS = 250;

function pathBaseLower(filePath: string): string {
  const normalized = filePath.trim().replaceAll("\\", "/");
  const idx = normalized.lastIndexOf("/");
  return (idx >= 0 ? normalized.slice(idx + 1) : normalized).toLowerCase();
}

function isExistingFile(filePath: string): boolean {
  try {
    return statSync(filePath).isFile();
  } catch {
    return false;
  }
}

/** Rejects legacy Cua Driver executables so they can never be masqueraded as the Windows QCC daemon. */
export function isCuaDriverPath(filePath: string): boolean {
  return CUA_DRIVER_BASENAMES.has(pathBaseLower(filePath));
}

/** Normalizes a Windows Named Pipe endpoint key (Windows pipe names are case-insensitive). */
export function normalizeWindowsPipeEndpoint(pipePath: string): string {
  return pipePath.trim().toLowerCase();
}

export type WindowsLiveControlDaemonLease = {
  readonly authToken: () => string;
  readonly lock: Mutex;
  readonly getSpawned: () => { child: ChildProcess | null; exited: boolean };
  readonly setSpawned: (child: ChildProcess | null, exited: boolean) => void;
  readonly shutdownIfLast: (stop: Effect.Effect<void>) => Effect.Effect<void>;
};

export type WindowsLiveControlDaemons = {
  acquire: (pipePath: string) => WindowsLiveControlDaemonLease;
};

/**
 * Coordinates Windows QCC daemon ownership across multiple workspace connectors in one station process that share
 * a normalized Named Pipe endpoint: they share one startup lock, one `auth_token`, and refcounted daemon lifetime,
 * strictly separate from macOS/Windows Computer Use (`makeComputerUseDaemons`). Only the last holder stops the daemon.
 */
export function makeWindowsLiveControlDaemons(): WindowsLiveControlDaemons {
  const entries = new Map<
    string,
    { authToken: string; lock: Mutex; holders: Set<symbol>; spawned: ChildProcess | null; spawnedExited: boolean }
  >();
  return {
    acquire(pipePath) {
      const key = normalizeWindowsPipeEndpoint(pipePath);
      if (!key) return singleWindowsDaemonLease();
      let entry = entries.get(key);
      if (!entry) {
        entry = { authToken: "", lock: new Mutex(), holders: new Set(), spawned: null, spawnedExited: false };
        entries.set(key, entry);
      }
      const holder = Symbol();
      entry.holders.add(holder);
      const shared = entry;
      return {
        authToken: () => (shared.authToken ||= randomBytes(32).toString("hex")),
        lock: shared.lock,
        getSpawned: () => ({ child: shared.spawned, exited: shared.spawnedExited }),
        setSpawned: (child, exited) => {
          shared.spawned = child;
          shared.spawnedExited = exited;
        },
        shutdownIfLast: (stop) =>
          shared.lock.with(
            Effect.gen(function* () {
              if (!shared.holders.delete(holder) || shared.holders.size > 0) return;
              yield* stop;
              shared.spawned = null;
              shared.spawnedExited = true;
              shared.authToken = "";
              if (shared.holders.size === 0 && entries.get(key) === shared) entries.delete(key);
            }),
          ),
      };
    },
  };
}

function singleWindowsDaemonLease(): WindowsLiveControlDaemonLease {
  let authToken = "";
  let released = false;
  let spawned: ChildProcess | null = null;
  let spawnedExited = false;
  const lock = new Mutex();
  return {
    authToken: () => (authToken ||= randomBytes(32).toString("hex")),
    lock,
    getSpawned: () => ({ child: spawned, exited: spawnedExited }),
    setSpawned: (child, exited) => {
      spawned = child;
      spawnedExited = exited;
    },
    shutdownIfLast: (stop) =>
      lock.with(
        Effect.gen(function* () {
          if (released) return;
          released = true;
          yield* stop;
          spawned = null;
          spawnedExited = true;
          authToken = "";
        }),
      ),
  };
}

const defaultWindowsLiveControlDaemons = makeWindowsLiveControlDaemons();

export type WindowsLiveControlProbeOptions = {
  executablePath: string;
  /** Optional directory beside the Station JS code (for bundled release layout & deterministic tests). */
  stationDir?: string;
  env?: Record<string, string | undefined>;
  explicitDriver?: string;
  explicitPipe?: string;
  /** Optional synchronous liveness probe for an externally supervised Named Pipe endpoint. */
  probeExternalPipe?: (pipePath: string) => boolean;
  /** Override platform check in deterministic unit tests. */
  allowPlatform?: boolean;
  /** Override `platform.hasLiveControl` in deterministic unit tests. */
  hasLiveControl?: boolean;
};

/**
 * Resolves the Windows QCC daemon executable (`COMMA_QCC_DRIVER`, bundled `native/windows/comma-qcc-driver.exe`,
 * or `comma-qcc-driver.exe` beside the Station code). Never returns `cua-driver.exe`. If an explicit driver path
 * is configured but missing or invalid, fails closed (`null`).
 */
export function resolveWindowsLiveControlDriver(opts: WindowsLiveControlProbeOptions): string | null {
  const allowed = opts.allowPlatform ?? platform.liveControlTransport === "named_pipe";
  if (!allowed) return null;
  const explicit = (opts.explicitDriver ?? opts.env?.COMMA_QCC_DRIVER ?? "").trim();
  if (explicit) {
    if (isCuaDriverPath(explicit)) return null;
    return isExistingFile(explicit) ? explicit : null;
  }
  const candidates = [
    join(dirname(opts.executablePath), "native", "windows", WINDOWS_LIVE_CONTROL_DRIVER_NAME),
    ...(opts.stationDir
      ? [join(opts.stationDir, WINDOWS_LIVE_CONTROL_DRIVER_NAME)]
      : [
          fileURLToPath(new URL(`./${WINDOWS_LIVE_CONTROL_DRIVER_NAME}`, import.meta.url)),
          fileURLToPath(new URL(`../${WINDOWS_LIVE_CONTROL_DRIVER_NAME}`, import.meta.url)),
        ]),
  ];
  return candidates.find((p) => !isCuaDriverPath(p) && isExistingFile(p)) ?? null;
}

/**
 * Reports whether Windows Live Control is ready to advertise `live_control_tool: true`.
 * Ready ONLY when `hasLiveControl` is enabled AND either a dedicated QCC daemon binary (`COMMA_QCC_DRIVER` or bundled
 * `comma-qcc-driver.exe`) is installed, OR an explicit valid local QCC Named Pipe (`COMMA_QCC_PIPE`) is verified live
 * by an active listener probe. Never returns `true` from `COMMA_QCC_PIPE` syntax alone without an installed driver or
 * verified live listener, and always rejects invalid/remote pipe paths.
 */
export function windowsLiveControlReady(opts: WindowsLiveControlProbeOptions): boolean {
  if (!(opts.hasLiveControl ?? platform.hasLiveControl)) return false;
  const allowed = opts.allowPlatform ?? platform.liveControlTransport === "named_pipe";
  if (!allowed) return false;
  const explicitPipe = (opts.explicitPipe ?? opts.env?.COMMA_QCC_PIPE ?? "").trim();
  if (explicitPipe && !isWindowsNamedPipePath(explicitPipe)) return false;
  if (resolveWindowsLiveControlDriver(opts) !== null) return true;
  if (explicitPipe) return opts.probeExternalPipe ? opts.probeExternalPipe(explicitPipe) : false;
  return false;
}

export type WindowsLiveControlTransportOptions = {
  pipePath?: string;
  runtimeNamespace?: string;
  runtimeRoot?: string;
  userSid?: string;
  executablePath?: string;
  stationDir?: string;
  explicitDriver?: string;
  explicitPipe?: string;
  runtimePath?: string;
  env?: Record<string, string | undefined>;
  daemons?: WindowsLiveControlDaemons;
  authToken?: () => string;
  /** Optional synchronous liveness probe for an externally supervised Named Pipe endpoint. */
  probeExternalPipe?: (pipePath: string) => boolean;
  /** Custom pipe dialer (for deterministic cross-platform tests against a controlled local server). */
  connectPipe?: (pipePath: string) => Socket;
  /** Custom daemon startup hook (for tests or externally supervised daemons). */
  ensureDaemon?: Effect.Effect<void, Error>;
  /** Override platform checks in deterministic unit tests. */
  allowPlatform?: boolean;
  hasLiveControl?: boolean;
};

function sanitizeEnv(env: Record<string, string | undefined> | undefined): Record<string, string> {
  const out: Record<string, string> = {};
  if (!env) return out;
  for (const [k, v] of Object.entries(env)) {
    if (typeof v === "string") out[k] = v;
  }
  return out;
}

export function makeWindowsLiveControlTransport(opts: WindowsLiveControlTransportOptions): {
  transport: LiveControlTransport;
  available: () => boolean;
  shutdown: Effect.Effect<void>;
  pipePath: string;
  authToken: () => string;
} {
  const env = opts.env ?? {};
  const explicitPipe = (opts.explicitPipe ?? env.COMMA_QCC_PIPE ?? "").trim();
  const pipePath =
    (opts.pipePath ?? "").trim() ||
    explicitPipe ||
    windowsLiveControlPipePathForRuntime(opts.runtimeNamespace ?? "", opts.runtimeRoot ?? "", opts.userSid ?? "", env);

  const lease = (opts.daemons ?? defaultWindowsLiveControlDaemons).acquire(pipePath);
  const authToken = opts.authToken ?? lease.authToken;

  const probeOpts = (): WindowsLiveControlProbeOptions => ({
    executablePath: opts.executablePath ?? process.execPath,
    stationDir: opts.stationDir,
    env,
    explicitDriver: opts.explicitDriver,
    explicitPipe,
    probeExternalPipe: opts.probeExternalPipe,
    allowPlatform: opts.allowPlatform,
    hasLiveControl: opts.hasLiveControl,
  });

  const available = () => windowsLiveControlReady(probeOpts());

  const connect = (): Socket => {
    if (opts.connectPipe) return opts.connectPipe(pipePath);
    if (!isWindowsNamedPipePath(pipePath)) {
      throw new Error("invalid windows live-control named pipe path");
    }
    return createConnection({ path: pipePath });
  };

  const probePipe = Effect.callback<boolean>((resume) => {
    let socket: Socket;
    try {
      socket = connect();
    } catch {
      return resume(Effect.succeed(false));
    }
    let done = false;
    const finish = (ok: boolean) => {
      if (done) return;
      done = true;
      socket.destroy();
      resume(Effect.succeed(ok));
    };
    socket.once("connect", () => finish(true));
    socket.once("error", () => finish(false));
    return Effect.sync(() => {
      done = true;
      socket.destroy();
    });
  }).pipe(
    Effect.timeoutOption(Duration.millis(DAEMON_PROBE_CONNECT_MS)),
    Effect.map((o) => o._tag === "Some" && o.value),
  );

  const defaultEnsureDaemon: Effect.Effect<void, Error> = lease.lock.with(
    Effect.gen(function* () {
      if (!(opts.hasLiveControl ?? platform.hasLiveControl)) {
        return yield* Effect.fail(new Error("windows live_control is disabled on this platform"));
      }
      if (!opts.connectPipe && !isWindowsNamedPipePath(pipePath)) {
        return yield* Effect.fail(new Error("invalid windows live_control named pipe path"));
      }
      const driver = resolveWindowsLiveControlDriver(probeOpts());
      if (!driver) {
        // Without a local driver binary, succeed only if an explicit local pipe has a verified active listener.
        if (explicitPipe && isWindowsNamedPipePath(explicitPipe) && (yield* probePipe)) return;
        return yield* Effect.fail(
          new Error(
            explicitPipe && isWindowsNamedPipePath(explicitPipe)
              ? "windows live_control external pipe has no active listener"
              : "windows live_control daemon is not installed",
          ),
        );
      }
      if (yield* probePipe) return;
      const current = lease.getSpawned();
      if (current.child && !current.exited) {
        killGroup(current.child);
        lease.setSpawned(null, true);
      }
      const args = ["--pipe", pipePath, "--auth-token", authToken()];
      if (opts.runtimePath?.trim()) args.push("--runtime-dir", opts.runtimePath.trim());
      const launched = spawnGroup(driver, args, { env: sanitizeEnv(env), stdout: "ignore", stderr: "ignore" });
      lease.setSpawned(launched.child, false);
      launched.child.once("exit", () => {
        if (lease.getSpawned().child === launched.child) lease.setSpawned(null, true);
      });
      const until = (yield* Clock.currentTimeMillis) + DAEMON_START_TIMEOUT_MS;
      while ((yield* Clock.currentTimeMillis) < until) {
        if (yield* probePipe) return;
        if (lease.getSpawned().exited) {
          return yield* Effect.fail(new Error("windows live_control daemon exited before listening"));
        }
        yield* Effect.sleep(Duration.millis(DAEMON_PROBE_INTERVAL_MS));
      }
      killGroup(launched.child);
      if (lease.getSpawned().child === launched.child) lease.setSpawned(null, true);
      return yield* Effect.fail(new Error("windows live_control daemon did not become ready within 15s"));
    }),
  );

  const shutdown: Effect.Effect<void> = lease.shutdownIfLast(
    Effect.sync(() => {
      const current = lease.getSpawned();
      if (current.child) {
        killGroup(current.child);
        lease.setSpawned(null, true);
      }
    }),
  );

  const transport: LiveControlTransport = {
    kind: "named_pipe",
    endpoint: normalizeWindowsPipeEndpoint(pipePath),
    connect,
    ensureDaemon: opts.ensureDaemon ?? defaultEnsureDaemon,
    authToken,
  };

  return { transport, available, shutdown, pipePath, authToken };
}
