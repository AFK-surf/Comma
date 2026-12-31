import { execFile, spawn, type ChildProcess } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import { constants, createWriteStream } from "node:fs";
import {
  chmod,
  cp,
  lstat,
  mkdir,
  mkdtemp,
  open,
  type FileHandle,
  readdir,
  readFile,
  realpath,
  rename,
  rm,
  writeFile,
} from "node:fs/promises";
import { homedir } from "node:os";
import { basename, dirname, join } from "node:path";
import { Readable, Transform } from "node:stream";
import { pipeline } from "node:stream/promises";
import type { ReadableStream as WebReadableStream } from "node:stream/web";
import { promisify } from "node:util";
import {
  computeNodeStateSchema,
  type ComputeNodeConfigureInput,
  type ComputeNodeState,
} from "@comma/native-bridge";
import publishedHost from "../../../../../../../.github/agent-vmm-host.json";
import { getPublishedAssetUrl } from "../../../release-config";
import type { ComputeNodeProvider } from "../native/index";
import { clockSleep, realMainClock, type MainClock } from "../../clock";

import { carrierSocketPath } from "./carrier-socket";

export { carrierSocketPath } from "./carrier-socket";

const execFileAsync = promisify(execFile);

export const SANDBOX_MEMORY_BYTES = 4 * 1024 * 1024 * 1024; // 4 GiB
export const SANDBOX_CPUS = 4;
export const VMM_CUTOVER_MARKER = "vmm_cutover_v1";
export const LOCAL_SANDBOX_CONFIG_NAME = "local-sandbox.json";

const LEGACY_LAUNCHD_LABELS = [
  "com.afk-surf.agent-vmm-host",
  "com.afk-surf.agent-vmm-carrier",
] as const;

type CarrierExit = { code: number | null; signal: NodeJS.Signals | null };
type OnCarrierExit = (exit?: CarrierExit) => void;

export interface LocalSandboxCarrierHandle {
  readonly pid?: number;
  logSettled?(): Promise<void>;
  stop(): Promise<void>;
}

export interface LocalSandboxServiceOptions {
  dataDir: string;
  homeDir?: string;
  platform?: NodeJS.Platform;
  arch?: string;
  uid?: number;
  eligible?: boolean;
  bundledVmmDir?: string;
  runtimeBundleUrl?: string;
  runtimeBundleSha256?: string;
  onStateChanged?: (state: ComputeNodeState) => void;
  revealPath?: (path: string) => void;
  openPath?: (path: string) => Promise<string>;
  log?: (line: string) => void;
  clock?: MainClock;
  runCommand?: (
    file: string,
    args: readonly string[],
    timeoutMs: number
  ) => Promise<{ stdout: string; stderr: string }>;
  isPidAlive?: (pid: number) => boolean;
  sleep?: (ms: number) => Promise<void>;
  prepareRuntime?: (
    vmmDir: string,
    onProgress: (percent: number) => void
  ) => Promise<void>;
  spawnCarrier?: (
    binaryPath: string,
    args: readonly string[],
    onUnexpectedExit?: OnCarrierExit
  ) => Promise<LocalSandboxCarrierHandle>;
}

export function parseLaunchctlPid(output: string): number | undefined {
  for (const rawLine of output.split("\n")) {
    const line = rawLine.trim();
    if (!line.startsWith("pid = ")) continue;
    const rawPid = line.slice(6).trim();
    if (/^[1-9][0-9]*$/.test(rawPid)) {
      return Number.parseInt(rawPid, 10);
    }
  }
  return undefined;
}

export function buildCarrierArgs(vmmDir: string, uid?: number): string[] {
  return [
    "--memory-bytes",
    String(SANDBOX_MEMORY_BYTES),
    "--cpus",
    String(SANDBOX_CPUS),
    "--bundle",
    join(vmmDir, "bundle"),
    "--instance",
    join(vmmDir, "instance"),
    "--socket",
    carrierSocketPath(vmmDir, uid),
    "--serial-log",
    join(vmmDir, "serial.log"),
  ];
}

export async function isNonSymlinkEntry(
  path: string
): Promise<"file" | "dir" | "socket" | "symlink" | "none"> {
  try {
    const st = await lstat(path);
    if (st.isSymbolicLink()) return "symlink";
    if (st.isDirectory()) return "dir";
    if (st.isFile()) return "file";
    if (st.isSocket()) return "socket";
    return "none";
  } catch {
    return "none";
  }
}

export async function safeRemoveNonSymlink(path: string): Promise<void> {
  const kind = await isNonSymlinkEntry(path);
  if (kind === "file" || kind === "socket") {
    await rm(path, { force: true }).catch(() => undefined);
  } else if (kind === "dir") {
    await rm(path, { recursive: true, force: true }).catch(() => undefined);
  }
}

async function directorySizeBytes(root: string): Promise<number> {
  const st = await lstat(root).catch(() => undefined);
  if (st?.isFile()) {
    const { blocks } = st;
    // stat reports allocated space in 512-byte units. A sparse file can have zero blocks.
    return typeof blocks === "number" && Number.isFinite(blocks) && blocks >= 0
      ? blocks * 512
      : st.size;
  }
  if (!st?.isDirectory()) return 0;
  let total = 0;
  const entries = await readdir(root, { withFileTypes: true }).catch(() => []);
  for (const entry of entries) {
    if (entry.isDirectory() || entry.isFile()) {
      total += await directorySizeBytes(join(root, entry.name));
    }
  }
  return total;
}

async function writeFileAtomic(path: string, content: string): Promise<void> {
  const tmp = `${path}.tmp-${randomUUID()}`;
  try {
    await writeFile(tmp, content, { mode: 0o600, flag: "wx" });
    await rename(tmp, path);
  } finally {
    await rm(tmp, { force: true }).catch(() => undefined);
  }
}

function defaultIsPidAlive(pid: number): boolean {
  if (pid <= 0) return false;
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}

async function defaultSpawnCarrier(
  binaryPath: string,
  args: readonly string[],
  logPath: string,
  clock: MainClock,
  onUnexpectedExit?: OnCarrierExit
): Promise<LocalSandboxCarrierHandle> {
  const log = await open(
    logPath,
    constants.O_WRONLY |
      constants.O_CREAT |
      constants.O_NOFOLLOW |
      constants.O_NONBLOCK |
      constants.O_APPEND,
    0o600
  );
  try {
    const stat = await log.stat();
    if (!stat.isFile() || stat.nlink !== 1)
      throw new Error("Sandbox carrier log must be a private file");
    await log.chmod(0o600);
    await log.truncate();
    return await new Promise((resolve, reject) => {
      const child: ChildProcess = spawn(binaryPath, [...args], {
        stdio: ["ignore", log.fd, log.fd],
        detached: false,
      });
      let settled = false;
      let stopping = false;
      let cancelTrim: (() => void) | undefined;
      let exited = false;
      let trimming = Promise.resolve();
      const trimLater = () => {
        if (exited) return;
        // One file-size check for the managed child per second. Keep writing through the same inode.
        cancelTrim = clock.setTimer(1000, () => {
          trimming = trimCarrierLog(logPath).catch(() => undefined);
          void trimming.then(trimLater);
        });
      };
      child.on("error", (err) => {
        if (!settled) {
          settled = true;
          reject(err);
        }
      });
      child.once("exit", (code, signal) => {
        exited = true;
        cancelTrim?.();
        if (settled && !stopping) onUnexpectedExit?.({ code, signal });
      });
      child.once("spawn", () => {
        if (!settled) {
          settled = true;
          trimLater();
          resolve({
            logSettled: () => trimming,
            ...(child.pid === undefined ? {} : { pid: child.pid }),
            stop: () =>
              new Promise<void>((done, failed) => {
                stopping = true;
                if (child.exitCode !== null || child.signalCode !== null) {
                  done();
                  return;
                }
                let cancelDeadline: (() => void) | undefined;
                const onStopped = () => {
                  cancelKill();
                  cancelDeadline?.();
                  done();
                };
                const cancelKill = clock.setTimer(2000, () => {
                  child.kill("SIGKILL");
                  cancelDeadline = clock.setTimer(500, () => {
                    child.removeListener("exit", onStopped);
                    failed(new Error("Sandbox carrier did not exit"));
                  });
                });
                child.once("exit", onStopped);
                child.kill("SIGTERM");
              }),
          });
        }
      });
    });
  } finally {
    await log.close();
  }
}

function parseCarrierPid(text: string): number | undefined {
  const value = text.trim();
  if (!/^[1-9][0-9]{0,9}$/.test(value)) return undefined;
  const pid = Number(value);
  return pid <= 0x7fffffff ? pid : undefined;
}

async function readCarrierLogTail(log: FileHandle, size: number) {
  const tail = Buffer.alloc(Math.min(size, 8192));
  const { bytesRead } = await log.read(tail, 0, tail.length, size - tail.length);
  return tail.subarray(0, bytesRead);
}

async function trimCarrierLog(path: string) {
  const threshold = 1024 * 1024;
  if ((await lstat(path)).size <= threshold) return;
  const log = await open(
    path,
    constants.O_RDWR | constants.O_NOFOLLOW | constants.O_NONBLOCK | constants.O_APPEND
  );
  try {
    const stat = await log.stat();
    if (!stat.isFile() || stat.nlink !== 1 || stat.size <= threshold) return;
    const tail = await readCarrierLogTail(log, stat.size);
    await log.truncate();
    await log.writeFile(tail);
  } finally {
    await log.close();
  }
}

async function carrierExitReason(logPath: string, exit?: CarrierExit): Promise<string> {
  const status =
    exit?.code != null
      ? ` (exit ${exit.code})`
      : exit?.signal
        ? ` (${exit.signal})`
        : "";
  const fallback = `Local sandbox stopped unexpectedly${status}`;
  const log = await open(
    logPath,
    constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK
  ).catch(() => undefined);
  if (!log) return fallback;
  try {
    const stat = await log.stat();
    if (!stat.isFile()) return fallback;
    const tail = await readCarrierLogTail(log, stat.size);
    const lines = tail.toString("utf8").split("\n");
    for (const line of lines.toReversed()) {
      // Drop C0/C1 control characters and bidi formatting controls before showing diagnostics in the UI.
      const clean = Array.from(line)
        .filter((char) => {
          const code = char.charCodeAt(0);
          return (
            code >= 32 &&
            !(code >= 127 && code <= 159) &&
            !(code >= 0x202a && code <= 0x202e) &&
            !(code >= 0x2066 && code <= 0x2069)
          );
        })
        .join("")
        .trim()
        .slice(0, 240);
      if (
        !clean ||
        clean.startsWith("Usage:") ||
        clean.startsWith("For more information, try")
      )
        continue;
      return `${fallback}: ${clean}`;
    }
  } catch {
    // Diagnostics are best-effort.
  } finally {
    await log.close().catch(() => undefined);
  }
  return fallback;
}

class SandboxDownloadError extends Error {}

export class LocalSandboxService implements ComputeNodeProvider {
  private readonly dataDir: string;
  private readonly homeDir: string;
  private readonly vmmDir: string;
  private readonly socketPath: string;
  private readonly pidPath: string;
  private readonly carrierLogPath: string;
  private readonly platform: NodeJS.Platform;
  private readonly uid: number;
  private readonly eligible: boolean;
  private readonly bundledVmmDir: string | undefined;
  private readonly hasCustomUrl: boolean;
  private readonly runtimeReleaseId: string | undefined;
  private readonly runtimeBundleUrl: string | undefined;
  private readonly runtimeBundleSha256: string | undefined;
  private readonly runCmd: NonNullable<LocalSandboxServiceOptions["runCommand"]>;
  private readonly isPidAlive: (pid: number) => boolean;
  private readonly sleep: (ms: number) => Promise<void>;
  private readonly prepareRuntime: LocalSandboxServiceOptions["prepareRuntime"];
  private readonly spawnCarrier: NonNullable<
    LocalSandboxServiceOptions["spawnCarrier"]
  >;
  private readonly onStateChanged: ((state: ComputeNodeState) => void) | undefined;
  private readonly log: ((line: string) => void) | undefined;

  private revision = 1;
  private desiredEnabled = false;
  private disposed = false;
  private carrier: LocalSandboxCarrierHandle | undefined;
  private carrierMayOwnSocket = false;
  private snapshot: ComputeNodeState;
  private startupPromise: Promise<void> | undefined;
  private queue: Promise<void> = Promise.resolve();

  constructor(private readonly options: LocalSandboxServiceOptions) {
    this.dataDir = options.dataDir;
    this.homeDir = options.homeDir ?? homedir();
    this.vmmDir = join(this.dataDir, "vmm");
    this.platform = options.platform ?? process.platform;
    const arch = options.arch ?? process.arch;
    this.uid =
      options.uid ?? (typeof process.getuid === "function" ? process.getuid() : 0);
    this.socketPath = carrierSocketPath(this.vmmDir, this.uid);
    this.pidPath = join(this.vmmDir, "carrier.pid");
    this.carrierLogPath = join(this.vmmDir, "carrier.log");
    this.eligible =
      options.eligible ?? (this.platform === "darwin" && arch === "arm64");
    this.bundledVmmDir =
      options.bundledVmmDir ??
      (typeof process.resourcesPath === "string" && process.resourcesPath.length > 0
        ? join(process.resourcesPath, "vmm")
        : undefined);
    const envUrl =
      process.env.NODE_ENV === "test"
        ? undefined
        : process.env.COMMA_VMM_RUNTIME_URL?.trim() || undefined;
    const customUrl = options.runtimeBundleUrl?.trim() || envUrl;
    this.hasCustomUrl = Boolean(customUrl);
    const publishedUrl =
      process.env.NODE_ENV === "test"
        ? undefined
        : getPublishedAssetUrl(publishedHost.path) || undefined;
    this.runtimeBundleUrl = customUrl ?? publishedUrl;
    this.runtimeBundleSha256 = customUrl
      ? (options.runtimeBundleSha256 ?? process.env.COMMA_VMM_RUNTIME_SHA256)
          ?.trim()
          .toLowerCase()
      : publishedHost.sha256.toLowerCase();
    this.runtimeReleaseId = customUrl
      ? "custom:" +
        createHash("sha256")
          .update(customUrl + "\n" + (this.runtimeBundleSha256 ?? ""))
          .digest("hex")
      : publishedUrl
        ? publishedHost.release_id
        : undefined;
    this.onStateChanged = options.onStateChanged;
    this.log = options.log;
    this.runCmd =
      options.runCommand ??
      (async (file, args, timeoutMs) => {
        const res = await execFileAsync(file, [...args], { timeout: timeoutMs });
        return { stdout: res.stdout ?? "", stderr: res.stderr ?? "" };
      });
    const clock = options.clock ?? realMainClock;
    this.isPidAlive = options.isPidAlive ?? defaultIsPidAlive;
    this.sleep = options.sleep ?? ((ms) => clockSleep(clock, ms));
    this.prepareRuntime = options.prepareRuntime;
    this.spawnCarrier =
      options.spawnCarrier ??
      ((binaryPath, args, onUnexpectedExit) =>
        defaultSpawnCarrier(
          binaryPath,
          args,
          this.carrierLogPath,
          clock,
          onUnexpectedExit
        ));

    this.snapshot = computeNodeStateSchema.parse({
      status: "disabled",
      eligible: this.eligible,
      desiredEnabled: false,
      revision: this.revision,
    });
  }

  private enqueue<T>(fn: () => Promise<T>): Promise<T> {
    const next = this.queue.then(fn, fn);
    this.queue = next.then(
      () => undefined,
      () => undefined
    );
    return next;
  }

  start(): Promise<void> {
    if (!this.startupPromise) {
      this.startupPromise = this.enqueue(() =>
        this.runStartup().catch((err) => {
          this.log?.(`local sandbox startup failed: ${String(err)}`);
        })
      );
    }
    return this.startupPromise;
  }

  state(): ComputeNodeState {
    return structuredClone(this.snapshot);
  }

  async configure(input: ComputeNodeConfigureInput): Promise<ComputeNodeState> {
    await this.start();
    return this.enqueue(async () => {
      if (this.disposed || !this.eligible) return this.state();
      this.desiredEnabled = input.desiredEnabled;
      await this.writeConfigEnabled(this.desiredEnabled);
      if (this.desiredEnabled) {
        await this.ensureAndStartCarrier();
      } else {
        await this.stopCarrier();
        this.publish({
          status: "disabled",
          eligible: true,
          desiredEnabled: false,
        });
      }
      return this.state();
    });
  }

  async refresh(): Promise<ComputeNodeState> {
    await this.start();
    return this.enqueue(async () => {
      if (this.disposed) return this.state();
      await this.refreshObservations();
      return this.state();
    });
  }

  async openLogs(): Promise<void> {
    if (
      this.disposed ||
      !this.eligible ||
      (await isNonSymlinkEntry(this.vmmDir)) !== "dir"
    )
      return;
    const serialPath = join(this.vmmDir, "serial.log");
    const [carrier, serial] = await Promise.all([
      lstat(this.carrierLogPath).catch(() => undefined),
      lstat(serialPath).catch(() => undefined),
    ]);
    if (this.snapshot.status === "error" && carrier?.isFile() && carrier.size > 0) {
      this.options.revealPath?.(this.carrierLogPath);
    } else if (serial?.isFile() && serial.size > 0) {
      this.options.revealPath?.(serialPath);
    } else if (carrier?.isFile()) {
      this.options.revealPath?.(this.carrierLogPath);
    } else {
      await this.options.openPath?.(this.vmmDir);
    }
  }

  async clearCache(): Promise<ComputeNodeState> {
    await this.start();
    return this.enqueue(async () => {
      if (this.disposed) return this.state();
      await safeRemoveNonSymlink(join(this.vmmDir, "cache"));
      await safeRemoveNonSymlink(join(this.vmmDir, "instance", "cache"));
      await this.refreshObservations();
      return this.state();
    });
  }

  async retry(): Promise<ComputeNodeState> {
    await this.start();
    return this.enqueue(async () => {
      if (this.disposed || !this.eligible) return this.state();
      this.desiredEnabled = true;
      await this.writeConfigEnabled(true);
      await this.ensureAndStartCarrier();
      return this.state();
    });
  }

  async dispose(): Promise<void> {
    this.disposed = true;
    await this.enqueue(async () => {
      await this.stopCarrier();
    });
  }

  private publish(next: Omit<ComputeNodeState, "revision">): ComputeNodeState {
    this.revision += 1;
    this.snapshot = computeNodeStateSchema.parse({
      ...next,
      revision: this.revision,
    });
    this.onStateChanged?.(this.state());
    return this.snapshot;
  }

  private async runStartup(): Promise<void> {
    if (this.disposed) return;
    if (!this.eligible) {
      this.publish({
        status: "disabled",
        eligible: false,
        desiredEnabled: false,
      });
      return;
    }
    const markerPath = join(this.dataDir, VMM_CUTOVER_MARKER);
    const hasMarker = (await isNonSymlinkEntry(markerPath)) === "file";
    if (!hasMarker) {
      this.publish({
        status: "migrating",
        eligible: true,
        desiredEnabled: false,
      });
      // Phase 0: inherit from per-account intents merged with any existing config
      // (never read the retired root compute-node-intent.json).
      const existingEnabled = await this.readConfigEnabled();
      const inheritedFromAccounts = await this.readLegacyAccountsIntentEnabled();
      this.desiredEnabled = existingEnabled || inheritedFromAccounts;
      if (this.desiredEnabled) {
        await this.writeConfigEnabled(true);
      }
      // Phase 1: sudo-free silent cutover of legacy LaunchAgents and dirs.
      await this.runPhase1SilentCutover();
      // Write cutover marker BEFORE deleting legacy intent files so a crash mid-cutover
      // can re-read legacy intents cleanly without losing desiredEnabled.
      await mkdir(this.dataDir, { recursive: true });
      await writeFileAtomic(markerPath, "v1\n");
      await this.cleanupLegacyDataFiles();
    } else {
      this.desiredEnabled = await this.readConfigEnabled();
    }
    if (this.disposed) return;
    if (this.desiredEnabled) {
      await this.ensureAndStartCarrier();
    } else {
      this.publish({
        status: "disabled",
        eligible: true,
        desiredEnabled: false,
      });
    }
  }

  private async readLegacyAccountsIntentEnabled(): Promise<boolean> {
    let inherited = false;
    const accountsDir = join(this.dataDir, "compute-node-intent.json.accounts");
    if ((await isNonSymlinkEntry(accountsDir)) === "dir") {
      const names = await readdir(accountsDir).catch(() => []);
      for (const name of names) {
        if (!name.endsWith(".json")) continue;
        const text = await readFile(join(accountsDir, name), "utf8").catch(() => "");
        if (this.parseLegacyIntentEnabled(text)) {
          inherited = true;
        }
      }
    }
    return inherited;
  }

  private async cleanupLegacyDataFiles(): Promise<void> {
    const legacyPaths = [
      join(this.dataDir, "compute-node-intent.json"),
      join(this.dataDir, "compute-node-intent.json.accounts"),
      join(this.dataDir, "local-compute-disposals"),
      join(this.dataDir, ".prepare.sqlite"),
      join(this.dataDir, ".prepare.sqlite-wal"),
      join(this.dataDir, ".prepare.sqlite-shm"),
      join(this.dataDir, "comma.sqlite"),
      join(this.dataDir, "comma.sqlite-wal"),
      join(this.dataDir, "comma.sqlite-shm"),
      join(this.dataDir, "ComputeSqliteLocks"),
    ];
    for (const p of legacyPaths) {
      await safeRemoveNonSymlink(p);
    }
  }

  private async runPhase1SilentCutover(): Promise<void> {
    if (this.platform !== "darwin" || this.uid <= 0) return;
    const domain = `gui/${this.uid}`;
    for (const label of LEGACY_LAUNCHD_LABELS) {
      const target = `${domain}/${label}`;
      let pid: number | undefined;
      try {
        const res = await this.runCmd("/bin/launchctl", ["print", target], 5000);
        pid = parseLaunchctlPid(res.stdout);
      } catch {
        // Agent not loaded
      }
      await this.runCmd("/bin/launchctl", ["bootout", target], 5000).catch(
        () => undefined
      );
      if (pid && pid > 0) {
        let waited = 0;
        while (waited < 3000 && this.isPidAlive(pid)) {
          await this.sleep(50);
          waited += 50;
        }
      }
      await safeRemoveNonSymlink(
        join(this.homeDir, "Library", "LaunchAgents", `${label}.plist`)
      );
    }
    const legacyDirs = [
      join(this.homeDir, "Library", "Application Support", "Agent VMM Host"),
      join(this.homeDir, "Library", "Application Support", "AgentVMM"),
      join(this.homeDir, "Library", "Application Support", "Agent VMM Maintenance"),
      join(this.homeDir, "Library", "Logs", "AgentVMM"),
    ];
    for (const dir of legacyDirs) {
      await safeRemoveNonSymlink(dir);
    }
  }

  private async findBundledCarrier(): Promise<string | undefined> {
    if (this.hasCustomUrl || !this.bundledVmmDir) return undefined;
    if ((await isNonSymlinkEntry(join(this.bundledVmmDir, "bundle"))) !== "dir")
      return undefined;
    return this.resolveCarrierBinary(this.bundledVmmDir);
  }

  private async defaultPrepareRuntime(
    vmmDir: string,
    onProgress: (percent: number) => void,
    releaseId: string | undefined,
    bundledBin: string | undefined
  ): Promise<void> {
    if (bundledBin && this.bundledVmmDir) {
      const stage = await mkdtemp(join(vmmDir, ".runtime-stage-"));
      try {
        const bin = join(stage, "agent-vmm-carrier");
        const bundle = join(stage, "bundle");
        await cp(bundledBin, bin);
        await cp(join(this.bundledVmmDir, "bundle"), bundle, { recursive: true });
        await this.installRuntime(vmmDir, bin, bundle, releaseId);
        onProgress(100);
      } finally {
        await rm(stage, { recursive: true, force: true });
      }
      return;
    }
    if (!this.runtimeBundleUrl) {
      throw new Error(`Sandbox runtime image is not ready in ${vmmDir}`);
    }
    let parsedUrl: URL;
    try {
      parsedUrl = new URL(this.runtimeBundleUrl);
    } catch {
      throw new SandboxDownloadError("Invalid sandbox runtime URL");
    }
    if (parsedUrl.protocol !== "https:") {
      throw new SandboxDownloadError("Sandbox runtime URL must use HTTPS");
    }
    const stage = await mkdtemp(join(vmmDir, ".runtime-stage-" + process.pid + "-"));
    const archivePath = join(stage, "archive");
    const extracted = join(stage, "extracted");
    try {
      const digest = await this.downloadRuntime(parsedUrl, archivePath, onProgress);
      if (this.runtimeBundleSha256 && digest !== this.runtimeBundleSha256) {
        throw new Error("Sandbox runtime archive SHA-256 mismatch");
      }
      await mkdir(extracted, { mode: 0o700 });
      onProgress(92);
      if (parsedUrl.pathname.toLowerCase().endsWith(".zip")) {
        await this.runCmd("/usr/bin/ditto", ["-xk", archivePath, extracted], 120_000);
      } else {
        await this.runCmd(
          "/usr/bin/tar",
          ["-xzf", archivePath, "-C", extracted],
          120_000
        );
      }

      const app = join(extracted, "Agent VMM Host.app", "Contents");
      const appBin = join(app, "Helpers", "agent-vmm-carrier");
      const appGuest = join(app, "Resources", "Guest");
      const hasApp =
        (await isNonSymlinkEntry(appBin)) === "file" &&
        (await isNonSymlinkEntry(appGuest)) === "dir";
      const bin = hasApp ? appBin : await this.resolveCarrierBinary(extracted);
      const bundle = hasApp ? appGuest : join(extracted, "bundle");
      if (!bin || (await isNonSymlinkEntry(bundle)) !== "dir") {
        throw new Error("Sandbox runtime archive missing binary or bundle");
      }

      await this.installRuntime(vmmDir, bin, bundle, releaseId);
      onProgress(100);
    } finally {
      await rm(stage, { recursive: true, force: true });
    }
  }

  private async installRuntime(
    vmmDir: string,
    bin: string,
    bundle: string,
    releaseId: string | undefined
  ): Promise<void> {
    const marker = join(vmmDir, "runtime-release.json");
    const installedBundle = join(vmmDir, "bundle");
    await rm(marker, { force: true });
    await rm(installedBundle, { recursive: true, force: true });
    await rename(bundle, installedBundle);
    try {
      await rename(bin, join(vmmDir, "agent-vmm-carrier"));
    } catch (error) {
      await rm(installedBundle, { recursive: true, force: true });
      throw error;
    }
    if (releaseId) {
      await writeFileAtomic(marker, JSON.stringify({ release_id: releaseId }) + "\n");
    }
  }

  private async runtimeReleaseIsCurrent(
    releaseId: string | undefined
  ): Promise<boolean> {
    if (!releaseId) return true;
    try {
      const marker = await readFile(join(this.vmmDir, "runtime-release.json"), "utf8");
      return JSON.parse(marker)?.release_id === releaseId;
    } catch {
      return false;
    }
  }

  private async downloadRuntime(
    parsedUrl: URL,
    archivePath: string,
    onProgress: (percent: number) => void
  ): Promise<string> {
    try {
      const response = await fetch(parsedUrl.toString());
      if (!response.ok || !response.body) {
        throw new Error(`Failed to download sandbox runtime (${response.status})`);
      }
      const totalHeader = response.headers.get("content-length");
      const totalBytes = totalHeader ? Number.parseInt(totalHeader, 10) : 0;
      let received = 0;
      let lastReported = -1;
      const hash = createHash("sha256");
      const meter = new Transform({
        transform(chunk: Buffer, _encoding, callback) {
          if (chunk.byteLength > 0) {
            received += chunk.byteLength;
            hash.update(chunk);
            if (totalBytes > 0) {
              const pct = Math.min(90, Math.round((received / totalBytes) * 90));
              if (pct !== lastReported) {
                lastReported = pct;
                onProgress(pct);
              }
            }
          }
          callback(null, chunk);
        },
      });
      const writer = createWriteStream(archivePath, { mode: 0o600 });
      await pipeline(
        Readable.fromWeb(response.body as WebReadableStream<Uint8Array>),
        meter,
        writer
      );
      if (received <= 0) {
        throw new Error("Downloaded sandbox runtime archive is empty");
      }
      return hash.digest("hex");
    } catch (err) {
      throw new SandboxDownloadError(
        err instanceof Error ? err.message : "Failed to download sandbox runtime",
        { cause: err }
      );
    }
  }

  private async resolveCarrierBinary(vmmDir: string): Promise<string | undefined> {
    const direct = join(vmmDir, "agent-vmm-carrier");
    if ((await isNonSymlinkEntry(direct)) === "file") return direct;
    const nested = join(vmmDir, "bin", "agent-vmm-carrier");
    if ((await isNonSymlinkEntry(nested)) === "file") return nested;
    return undefined;
  }

  private fail(code: NonNullable<ComputeNodeState["errorCode"]>, detail: unknown) {
    if (this.disposed || !this.desiredEnabled) return;
    const reason = detail instanceof Error ? detail.message : String(detail);
    if (reason.length > 512) this.log?.(reason);
    const {
      usedBytes,
      runtimeBytes,
      stateBytes,
      cacheBytes,
      cpus,
      memoryBytes,
      imageCount,
    } = this.snapshot;
    this.publish({
      ...(code === "stopped_unexpectedly"
        ? {
            usedBytes,
            runtimeBytes,
            stateBytes,
            cacheBytes,
            cpus,
            memoryBytes,
            imageCount,
            runningSandboxes: 0,
          }
        : {}),
      status: "error",
      eligible: true,
      desiredEnabled: true,
      errorCode: code,
      errorReason: reason.slice(0, 512) || code,
    });
  }

  private async ensureAndStartCarrier(): Promise<void> {
    if (this.disposed || !this.desiredEnabled) return;
    if (this.carrier) {
      await this.publishReady(this.carrier);
      return;
    }
    let bin: string | undefined;
    try {
      await mkdir(this.vmmDir, { recursive: true, mode: 0o700 });
      if ((await isNonSymlinkEntry(this.vmmDir)) !== "dir") {
        throw new Error("Sandbox runtime must be a directory");
      }
      await chmod(this.vmmDir, 0o700);
      const instance = join(this.vmmDir, "instance");
      await mkdir(instance, { recursive: true, mode: 0o700 });
      if ((await isNonSymlinkEntry(instance)) !== "dir") {
        throw new Error("Sandbox instance must be a directory");
      }
      await chmod(instance, 0o700);
      bin = await this.resolveCarrierBinary(this.vmmDir);
      const bundleReady =
        (await isNonSymlinkEntry(join(this.vmmDir, "bundle"))) === "dir";
      const bundledBin = await this.findBundledCarrier();
      const releaseId = bundledBin
        ? "bundled:" + publishedHost.release_id
        : this.runtimeReleaseId;
      if (!bin || !bundleReady || !(await this.runtimeReleaseIsCurrent(releaseId))) {
        this.publish({
          status: "preparing",
          eligible: true,
          desiredEnabled: true,
          downloadPercent: 0,
        });
        const onProgress = (percent: number) => {
          if (this.disposed || !this.desiredEnabled) return;
          const clamped = Math.max(0, Math.min(100, Math.round(percent)));
          this.publish({
            status: "preparing",
            eligible: true,
            desiredEnabled: true,
            downloadPercent: clamped,
          });
        };
        if (this.prepareRuntime) {
          await this.prepareRuntime(this.vmmDir, onProgress);
        } else {
          await this.defaultPrepareRuntime(
            this.vmmDir,
            onProgress,
            releaseId,
            bundledBin
          );
        }
        if (this.disposed || !this.desiredEnabled) return;
        bin = await this.resolveCarrierBinary(this.vmmDir);
      }
      if (!bin) {
        this.fail("prepare_failed", "Local sandbox runtime binary is missing");
        return;
      }
    } catch (err) {
      this.fail(
        err instanceof SandboxDownloadError ? "download_failed" : "prepare_failed",
        err
      );
      return;
    }
    let handle: LocalSandboxCarrierHandle | undefined;
    let exited = false;
    let exit: CarrierExit | undefined;
    let ready = false;
    try {
      await this.prepareCarrierSocketDirectory();
      await this.clearStaleCarrier();
      if (this.disposed || !this.desiredEnabled) return;
      // A socket left in place by an unrelated PID cannot prove this child is ready or be removed at its exit.
      this.carrierMayOwnSocket = (await isNonSymlinkEntry(this.socketPath)) === "none";
      handle = await this.spawnCarrier(
        bin,
        buildCarrierArgs(this.vmmDir, this.uid),
        (status) => {
          exited = true;
          exit = status;
          if (ready) {
            void this.enqueue(async () => {
              if (this.carrier !== handle || this.disposed) return;
              await this.carrierExited("stopped_unexpectedly", exit);
              await this.refreshObservations();
            }).catch((err) =>
              this.log?.("local sandbox observation failed: " + String(err))
            );
          }
        }
      );
      this.carrier = handle;
      if (this.disposed || !this.desiredEnabled) {
        await this.stopCarrier();
        return;
      }
      if (handle.pid !== undefined && parseCarrierPid(String(handle.pid))) {
        await writeFileAtomic(this.pidPath, `${handle.pid}\n`);
      }
      // One bounded startup wait per desktop process. The exit callback also runs during observation.
      for (let waited = 0; waited < 2000; waited += 50) {
        if (exited || this.disposed) break;
        const kind = await isNonSymlinkEntry(this.socketPath);
        if (kind === "socket" && this.carrierMayOwnSocket) break;
        if (kind === "none") this.carrierMayOwnSocket = true;
        if (!exited) await this.sleep(50);
      }
      if (!exited && !this.disposed)
        ready = await this.publishReady(handle, () => !exited);
      if (exited && !this.disposed) await this.carrierExited("start_failed", exit);
    } catch (err) {
      if (handle && this.carrier === handle) {
        await this.stopCarrier().catch((error) => this.log?.(String(error)));
      }
      this.fail("start_failed", err);
    }
  }

  private async prepareCarrierSocketDirectory() {
    const dir = dirname(this.socketPath);
    if (dir === this.vmmDir) return;
    await mkdir(dir, { mode: 0o700 }).catch((error: NodeJS.ErrnoException) => {
      if (error.code !== "EEXIST") throw error;
    });
    const stat = await lstat(dir);
    if (
      !stat.isDirectory() ||
      stat.uid !== this.uid ||
      (stat.mode & 0o7777) !== 0o700
    ) {
      throw new Error(
        "Sandbox socket directory must be private and owned by this user"
      );
    }
  }

  private async findOrphanCarrierPids(): Promise<number[]> {
    const instanceDir = join(this.vmmDir, "instance");
    const lock = await lstat(join(instanceDir, "carrier.lock")).catch(() => undefined);
    if (!lock?.isFile()) return [];

    const canonicalDir = await realpath(instanceDir).catch(() => instanceDir);
    const result = await this.runCmd(
      "/bin/ps",
      ["-ww", "-u", String(this.uid), "-o", "pid=,args="],
      1000
    ).catch(() => undefined);
    const pids: number[] = [];
    for (const line of result?.stdout.split("\n") ?? []) {
      const row = /^\s*([0-9]+)[ \t]+(.+)$/.exec(line);
      if (!row) continue;
      const pid = parseCarrierPid(row[1] ?? "");
      // ps joins arguments with spaces. Match the full path, including inner spaces.
      const args = " " + row[2] + " ";
      if (
        pid !== undefined &&
        (args.includes(" --instance " + instanceDir + " ") ||
          args.includes(" --instance " + canonicalDir + " "))
      ) {
        pids.push(pid);
      }
    }
    return pids;
  }

  private async clearStaleCarrier() {
    const stat = await lstat(this.pidPath).catch(() => undefined);
    const privatePidFile =
      stat !== undefined && stat.isFile() && stat.uid === this.uid && stat.nlink === 1;
    const recordedPid =
      privatePidFile && stat.size <= 32
        ? parseCarrierPid(await readFile(this.pidPath, "utf8").catch(() => ""))
        : undefined;
    const candidates = new Set(recordedPid === undefined ? [] : [recordedPid]);
    for (const pid of await this.findOrphanCarrierPids()) candidates.add(pid);
    candidates.delete(process.pid);

    const isCarrier = async (checkedPid: number) => {
      if (!this.isPidAlive(checkedPid)) return false;
      const result = await this.runCmd(
        "/bin/ps",
        ["-p", String(checkedPid), "-o", "comm="],
        1000
      ).catch(() => undefined);
      return (
        result !== undefined && basename(result.stdout.trim()) === "agent-vmm-carrier"
      );
    };
    let removeSocket = false;
    for (const pid of candidates) {
      if (this.disposed || !this.desiredEnabled) return;
      if (pid === recordedPid && !this.isPidAlive(pid)) {
        removeSocket = true;
        continue;
      }
      if (!(await isCarrier(pid))) continue;
      for (const [signal, limit] of [
        ["-TERM", 2000],
        ["-KILL", 500],
      ] as const) {
        if (signal === "-KILL" && !(await isCarrier(pid))) break;
        if (this.disposed || !this.desiredEnabled) return;
        await this.runCmd("/bin/kill", [signal, String(pid)], 1000).catch(
          () => undefined
        );
        for (let waited = 0; waited < limit && this.isPidAlive(pid); waited += 50) {
          if (this.disposed || !this.desiredEnabled) return;
          await this.sleep(50);
        }
      }
      if (this.isPidAlive(pid))
        throw new Error("Previous sandbox carrier did not exit");
      removeSocket = true;
    }
    if (privatePidFile) await rm(this.pidPath, { force: true });
    if (removeSocket) await this.removeCarrierSocket();
  }

  private async removeCarrierSocket() {
    const dir = dirname(this.socketPath);
    if (dir !== this.vmmDir) {
      const stat = await lstat(dir).catch(() => undefined);
      if (
        !stat?.isDirectory() ||
        stat.uid !== this.uid ||
        (stat.mode & 0o7777) !== 0o700
      )
        return;
    }
    if ((await isNonSymlinkEntry(this.socketPath)) === "socket") {
      await rm(this.socketPath, { force: true }).catch(() => undefined);
    }
  }

  private async carrierExited(
    code: "start_failed" | "stopped_unexpectedly",
    exit?: CarrierExit
  ) {
    await this.carrier?.logSettled?.();
    this.carrier = undefined;
    await this.removeCarrierFiles();
    await trimCarrierLog(this.carrierLogPath).catch(() => undefined);
    this.fail(code, await carrierExitReason(this.carrierLogPath, exit));
  }

  private async removeCarrierFiles() {
    if ((await isNonSymlinkEntry(this.pidPath)) === "file") {
      await rm(this.pidPath, { force: true }).catch(() => undefined);
    }
    if (this.carrierMayOwnSocket) await this.removeCarrierSocket();
    this.carrierMayOwnSocket = false;
  }

  private async refreshObservations() {
    const snapshot = this.snapshot;
    if (snapshot.status !== "ready" && snapshot.status !== "error") return;
    const observations = await this.observe();
    if (this.snapshot === snapshot && !this.disposed) {
      this.publish({
        ...snapshot,
        ...observations,
        runningSandboxes:
          snapshot.errorCode === "stopped_unexpectedly"
            ? 0
            : observations.runningSandboxes,
      });
    }
  }

  private async observe() {
    const carrierPid = this.carrier?.pid;
    const [
      usedBytes,
      carrierBytes,
      bundleBytes,
      instanceBytes,
      poolBytes,
      cacheBytes,
      instanceCacheBytes,
      counts,
    ] = await Promise.all([
      directorySizeBytes(this.vmmDir),
      directorySizeBytes(join(this.vmmDir, "agent-vmm-carrier")),
      directorySizeBytes(join(this.vmmDir, "bundle")),
      directorySizeBytes(join(this.vmmDir, "instance")),
      directorySizeBytes(join(this.vmmDir, "pool")),
      directorySizeBytes(join(this.vmmDir, "cache")),
      directorySizeBytes(join(this.vmmDir, "instance", "cache")),
      this.readVmmCounts(),
    ]);
    return {
      usedBytes,
      runtimeBytes: carrierBytes + bundleBytes,
      stateBytes: Math.max(0, instanceBytes - instanceCacheBytes) + poolBytes,
      cacheBytes: cacheBytes + instanceCacheBytes,
      carrierPid,
      cpus: SANDBOX_CPUS,
      memoryBytes: SANDBOX_MEMORY_BYTES,
      ...counts,
    };
  }

  private async readVmmCounts() {
    const empty = { runningSandboxes: 0, imageCount: 0 };
    const pool = join(this.vmmDir, "pool");
    const db = join(pool, "vmm.sqlite");
    if (
      (await isNonSymlinkEntry(pool)) !== "dir" ||
      (await isNonSymlinkEntry(db)) !== "file"
    ) {
      return empty;
    }
    try {
      const { stdout } = await this.runCmd(
        "/usr/bin/sqlite3",
        [
          "-batch",
          "-init",
          "/dev/null",
          "-readonly",
          "-cmd",
          ".timeout 200",
          db,
          "SELECT (SELECT COUNT(*) FROM observations WHERE phase = 'running'), (SELECT COUNT(*) FROM installed_images);",
        ],
        2000
      );
      const match = /^(\d+)\|(\d+)$/.exec(stdout.trim());
      if (!match) return empty;
      const runningSandboxes = Number(match[1]);
      const imageCount = Number(match[2]);
      return Number.isSafeInteger(runningSandboxes) && Number.isSafeInteger(imageCount)
        ? { runningSandboxes, imageCount }
        : empty;
    } catch {
      return empty;
    }
  }

  private async publishReady(carrier: LocalSandboxCarrierHandle, alive = () => true) {
    const observations = await this.observe();
    if (this.carrier !== carrier || this.disposed || !alive()) return false;
    this.publish({
      status: "ready",
      eligible: true,
      desiredEnabled: true,
      ...observations,
    });
    return true;
  }

  private async stopCarrier(): Promise<void> {
    if (this.carrier) {
      const handle = this.carrier;
      await handle.stop();
      await handle.logSettled?.();
      await trimCarrierLog(this.carrierLogPath).catch(() => undefined);
      this.carrier = undefined;
      await this.removeCarrierFiles();
    }
  }

  private parseLegacyIntentEnabled(text: string): boolean {
    if (!text) return false;
    try {
      const parsed = JSON.parse(text) as Record<string, unknown>;
      return parsed.desiredEnabled === true || parsed.desired_enabled === true;
    } catch {
      return false;
    }
  }

  private async readConfigEnabled(): Promise<boolean> {
    const path = join(this.dataDir, LOCAL_SANDBOX_CONFIG_NAME);
    try {
      const parsed = JSON.parse(await readFile(path, "utf8")) as Record<
        string,
        unknown
      >;
      return parsed.enabled === true;
    } catch {
      return false;
    }
  }

  private async writeConfigEnabled(enabled: boolean): Promise<void> {
    await mkdir(this.dataDir, { recursive: true });
    const path = join(this.dataDir, LOCAL_SANDBOX_CONFIG_NAME);
    await writeFileAtomic(path, JSON.stringify({ enabled }) + "\n");
  }
}
