import { execFile, spawn, type ChildProcess } from "node:child_process";
import { createHash } from "node:crypto";
import { createWriteStream } from "node:fs";
import {
  chmod,
  cp,
  lstat,
  mkdir,
  readdir,
  readFile,
  rename,
  rm,
  writeFile,
} from "node:fs/promises";
import { homedir } from "node:os";
import { join } from "node:path";
import { Readable, Transform } from "node:stream";
import { pipeline } from "node:stream/promises";
import type { ReadableStream as WebReadableStream } from "node:stream/web";
import { promisify } from "node:util";
import {
  computeNodeStateSchema,
  type ComputeNodeConfigureInput,
  type ComputeNodeState,
} from "@comma/native-bridge";
import type { ComputeNodeProvider } from "../native/index";
import { clockSleep, realMainClock, type MainClock } from "../../clock";

const execFileAsync = promisify(execFile);

export const SANDBOX_MEMORY_BYTES = 4 * 1024 * 1024 * 1024; // 4 GiB
export const SANDBOX_CPUS = 4;
export const VMM_CUTOVER_MARKER = "vmm_cutover_v1";
export const LOCAL_SANDBOX_CONFIG_NAME = "local-sandbox.json";

const LEGACY_LAUNCHD_LABELS = [
  "com.afk-surf.agent-vmm-host",
  "com.afk-surf.agent-vmm-carrier",
] as const;

export interface LocalSandboxCarrierHandle {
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
    onUnexpectedExit?: () => void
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

export function buildCarrierArgs(vmmDir: string): string[] {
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
    join(vmmDir, "carrier.sock"),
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
  const kind = await isNonSymlinkEntry(root);
  if (kind === "file") {
    const st = await lstat(root).catch(() => undefined);
    return st?.size ?? 0;
  }
  if (kind !== "dir") return 0;
  let total = 0;
  const entries = await readdir(root, { withFileTypes: true }).catch(() => []);
  for (const entry of entries) {
    if (entry.isSymbolicLink()) continue;
    const child = join(root, entry.name);
    if (entry.isDirectory()) {
      total += await directorySizeBytes(child);
    } else if (entry.isFile()) {
      const st = await lstat(child).catch(() => undefined);
      total += st?.size ?? 0;
    }
  }
  return total;
}

async function writeFileAtomic(path: string, content: string): Promise<void> {
  const tmp = `${path}.tmp-${process.pid}`;
  await writeFile(tmp, content, { mode: 0o600 });
  await rename(tmp, path);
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

function defaultSpawnCarrier(
  binaryPath: string,
  args: readonly string[],
  clock: MainClock = realMainClock,
  onUnexpectedExit?: () => void
): Promise<LocalSandboxCarrierHandle> {
  return new Promise((resolve, reject) => {
    const child: ChildProcess = spawn(binaryPath, [...args], {
      stdio: "ignore",
      detached: false,
    });
    let settled = false;
    let stopping = false;
    child.once("error", (err) => {
      if (!settled) {
        settled = true;
        reject(err);
      }
    });
    child.once("exit", () => {
      if (settled && !stopping) {
        onUnexpectedExit?.();
      }
    });
    child.once("spawn", () => {
      if (!settled) {
        settled = true;
        resolve({
          stop: () =>
            new Promise<void>((done) => {
              stopping = true;
              if (child.exitCode !== null || child.killed) {
                done();
                return;
              }
              const cancelKill = clock.setTimer(2000, () => {
                try {
                  child.kill("SIGKILL");
                } catch {
                  // ignore
                }
                done();
              });
              child.once("exit", () => {
                cancelKill();
                done();
              });
              try {
                child.kill("SIGTERM");
              } catch {
                cancelKill();
                done();
              }
            }),
        });
      }
    });
  });
}

export class LocalSandboxService implements ComputeNodeProvider {
  private readonly dataDir: string;
  private readonly homeDir: string;
  private readonly vmmDir: string;
  private readonly platform: NodeJS.Platform;
  private readonly uid: number;
  private readonly eligible: boolean;
  private readonly bundledVmmDir: string | undefined;
  private readonly runtimeBundleUrl: string | undefined;
  private readonly runtimeBundleSha256: string | undefined;
  private readonly runCmd: NonNullable<LocalSandboxServiceOptions["runCommand"]>;
  private readonly isPidAlive: (pid: number) => boolean;
  private readonly sleep: (ms: number) => Promise<void>;
  private readonly prepareRuntime: NonNullable<
    LocalSandboxServiceOptions["prepareRuntime"]
  >;
  private readonly spawnCarrier: NonNullable<
    LocalSandboxServiceOptions["spawnCarrier"]
  >;
  private readonly onStateChanged: ((state: ComputeNodeState) => void) | undefined;
  private readonly log: ((line: string) => void) | undefined;

  private revision = 1;
  private desiredEnabled = false;
  private disposed = false;
  private carrier: LocalSandboxCarrierHandle | undefined;
  private snapshot: ComputeNodeState;
  private startupPromise: Promise<void> | undefined;
  private queue: Promise<void> = Promise.resolve();

  constructor(options: LocalSandboxServiceOptions) {
    this.dataDir = options.dataDir;
    this.homeDir = options.homeDir ?? homedir();
    this.vmmDir = join(this.dataDir, "vmm");
    this.platform = options.platform ?? process.platform;
    const arch = options.arch ?? process.arch;
    this.uid =
      options.uid ?? (typeof process.getuid === "function" ? process.getuid() : 0);
    this.eligible =
      options.eligible ?? (this.platform === "darwin" && arch === "arm64");
    this.bundledVmmDir =
      options.bundledVmmDir ??
      (typeof process.resourcesPath === "string" && process.resourcesPath.length > 0
        ? join(process.resourcesPath, "vmm")
        : undefined);
    this.runtimeBundleUrl =
      options.runtimeBundleUrl ?? process.env.COMMA_VMM_RUNTIME_URL?.trim();
    this.runtimeBundleSha256 =
      options.runtimeBundleSha256 ??
      process.env.COMMA_VMM_RUNTIME_SHA256?.trim().toLowerCase();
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
    this.prepareRuntime =
      options.prepareRuntime ??
      ((vmmDir, onProgress) => this.defaultPrepareRuntime(vmmDir, onProgress));
    this.spawnCarrier =
      options.spawnCarrier ??
      ((binaryPath, args, onUnexpectedExit) =>
        defaultSpawnCarrier(binaryPath, args, clock, onUnexpectedExit));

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
      if (this.snapshot.status === "ready") {
        const usedBytes = await directorySizeBytes(this.vmmDir);
        this.publish({
          status: "ready",
          eligible: this.eligible,
          desiredEnabled: this.desiredEnabled,
          usedBytes,
        });
      }
      return this.state();
    });
  }

  async clearCache(): Promise<ComputeNodeState> {
    await this.start();
    return this.enqueue(async () => {
      if (this.disposed) return this.state();
      await safeRemoveNonSymlink(join(this.vmmDir, "cache"));
      await safeRemoveNonSymlink(join(this.vmmDir, "instance", "cache"));
      if (this.snapshot.status === "ready") {
        const usedBytes = await directorySizeBytes(this.vmmDir);
        this.publish({
          status: "ready",
          eligible: this.eligible,
          desiredEnabled: this.desiredEnabled,
          usedBytes,
        });
      }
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

  private async defaultPrepareRuntime(
    vmmDir: string,
    onProgress: (percent: number) => void
  ): Promise<void> {
    const existingBin = await this.resolveCarrierBinary(vmmDir);
    const existingBundle = await isNonSymlinkEntry(join(vmmDir, "bundle"));
    if (existingBin && existingBundle === "dir") {
      onProgress(100);
      return;
    }
    if (this.bundledVmmDir) {
      const bundledBin = await this.resolveCarrierBinary(this.bundledVmmDir);
      const bundledBundle = await isNonSymlinkEntry(join(this.bundledVmmDir, "bundle"));
      if (bundledBin && bundledBundle === "dir") {
        await mkdir(vmmDir, { recursive: true });
        const dstBin = join(vmmDir, "agent-vmm-carrier");
        await cp(bundledBin, dstBin, { force: true });
        await chmod(dstBin, 0o755);
        await cp(join(this.bundledVmmDir, "bundle"), join(vmmDir, "bundle"), {
          recursive: true,
          force: true,
        });
        onProgress(100);
        return;
      }
    }
    if (!this.runtimeBundleUrl) {
      throw new Error(`Sandbox runtime image is not ready in ${vmmDir}`);
    }
    let parsedUrl: URL;
    try {
      parsedUrl = new URL(this.runtimeBundleUrl);
    } catch {
      throw new Error("Invalid sandbox runtime URL");
    }
    if (parsedUrl.protocol !== "https:") {
      throw new Error("Sandbox runtime URL must use HTTPS");
    }
    await mkdir(vmmDir, { recursive: true });
    const archivePath = join(vmmDir, `.runtime-${process.pid}.tar.gz`);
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
      if (this.runtimeBundleSha256) {
        const digest = hash.digest("hex").toLowerCase();
        if (digest !== this.runtimeBundleSha256) {
          throw new Error("Sandbox runtime archive SHA-256 mismatch");
        }
      }
      onProgress(92);
      await this.runCmd("/usr/bin/tar", ["-xzf", archivePath, "-C", vmmDir], 120_000);
      onProgress(100);
    } finally {
      await safeRemoveNonSymlink(archivePath);
    }
    const bin = await this.resolveCarrierBinary(vmmDir);
    const bundleKind = await isNonSymlinkEntry(join(vmmDir, "bundle"));
    if (!bin || bundleKind !== "dir") {
      throw new Error(`Sandbox runtime archive missing binary or bundle in ${vmmDir}`);
    }
  }

  private async resolveCarrierBinary(vmmDir: string): Promise<string | undefined> {
    const direct = join(vmmDir, "agent-vmm-carrier");
    if ((await isNonSymlinkEntry(direct)) === "file") return direct;
    const nested = join(vmmDir, "bin", "agent-vmm-carrier");
    if ((await isNonSymlinkEntry(nested)) === "file") return nested;
    return undefined;
  }

  private async ensureAndStartCarrier(): Promise<void> {
    if (this.disposed || !this.desiredEnabled) return;
    if (this.carrier) {
      const usedBytes = await directorySizeBytes(this.vmmDir);
      this.publish({
        status: "ready",
        eligible: true,
        desiredEnabled: true,
        usedBytes,
      });
      return;
    }
    await mkdir(join(this.vmmDir, "instance"), { recursive: true });
    let bin = await this.resolveCarrierBinary(this.vmmDir);
    const bundleReady =
      (await isNonSymlinkEntry(join(this.vmmDir, "bundle"))) === "dir";
    if (!bin || !bundleReady) {
      this.publish({
        status: "preparing",
        eligible: true,
        desiredEnabled: true,
        downloadPercent: 0,
      });
      try {
        await this.prepareRuntime(this.vmmDir, (percent) => {
          if (this.disposed || !this.desiredEnabled) return;
          const clamped = Math.max(0, Math.min(100, Math.round(percent)));
          this.publish({
            status: "preparing",
            eligible: true,
            desiredEnabled: true,
            downloadPercent: clamped,
          });
        });
      } catch (err) {
        if (this.disposed || !this.desiredEnabled) return;
        this.publish({
          status: "error",
          eligible: true,
          desiredEnabled: true,
          errorReason:
            err instanceof Error ? err.message : "Failed to prepare local sandbox",
        });
        return;
      }
      if (this.disposed || !this.desiredEnabled) return;
      bin = await this.resolveCarrierBinary(this.vmmDir);
    }
    if (!bin) {
      this.publish({
        status: "error",
        eligible: true,
        desiredEnabled: true,
        errorReason: "Local sandbox runtime binary is missing",
      });
      return;
    }
    try {
      const handle = await this.spawnCarrier(bin, buildCarrierArgs(this.vmmDir), () => {
        if (this.carrier === handle) {
          this.carrier = undefined;
          if (!this.disposed && this.desiredEnabled) {
            this.publish({
              status: "error",
              eligible: true,
              desiredEnabled: true,
              errorReason: "Local sandbox stopped unexpectedly",
            });
          }
        }
      });
      if (this.disposed || !this.desiredEnabled) {
        await handle.stop().catch(() => undefined);
        return;
      }
      this.carrier = handle;
      const usedBytes = await directorySizeBytes(this.vmmDir);
      this.publish({
        status: "ready",
        eligible: true,
        desiredEnabled: true,
        usedBytes,
      });
    } catch (err) {
      if (this.disposed || !this.desiredEnabled) return;
      this.publish({
        status: "error",
        eligible: true,
        desiredEnabled: true,
        errorReason:
          err instanceof Error ? err.message : "Failed to start local sandbox",
      });
    }
  }

  private async stopCarrier(): Promise<void> {
    if (this.carrier) {
      const handle = this.carrier;
      this.carrier = undefined;
      await handle.stop().catch(() => undefined);
    }
    await safeRemoveNonSymlink(join(this.vmmDir, "carrier.sock"));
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
