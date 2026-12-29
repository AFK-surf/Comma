// Out-of-process Station binary spawner supporting swappable `--station-cmd`.
// Guarantees isolated temp dirs, exact-PID shutdown (including detached `comma-runner`
// daemons owned by this instance's `dataDir`; never pkill/killall), and full stdio capture.
// Uses strictly event-driven OS process/socket signals (zero JS timers or suppressions).
import { execFile, execFileSync, spawn, type ChildProcess } from "node:child_process";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  unlinkSync,
  writeFileSync,
} from "node:fs";
import { createConnection } from "node:net";
import { tmpdir } from "node:os";
import { basename, dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const HERE = dirname(fileURLToPath(import.meta.url));
export const DEFAULT_STATION_MAIN = resolve(HERE, "../../src/main.ts");

export type StationProfileKind =
  | "desktop_instance"
  | "workload"
  | "scoped_readonly"
  | "auth_rejected";

export type LaunchOptions = {
  profile: StationProfileKind;
  serverUrl: string;
  token: string;
  stationCmd?: string;
  rootDir: string;
  localFileIndexRoot?: string;
  meetUrl?: string;
  clientControlUrl?: string;
  clientControlToken?: string;
  stateRoot?: string;
  name?: string;
  keepTmp?: boolean;
  onLog?: (line: string) => void;
};

export type ExitInfo = { code: number | null; signal: NodeJS.Signals | null };

export type LaunchedStation = {
  profile: StationProfileKind;
  pid: number;
  program: string;
  commandDisplay: string;
  dataDir: string;
  appDir: string;
  rootDir: string;
  stateRoot: string;
  stdout: string[];
  stderr: string[];
  isStopping(): boolean;
  onExit(listener: (info: ExitInfo) => void): void;
  waitForExit(): Promise<ExitInfo>;
  stop(): Promise<void>;
};

/** Splits a shell-like `--station-cmd` string into argv tokens (respects single/double quotes). */
export function splitCommand(cmd: string): string[] {
  const args: string[] = [];
  let cur = "";
  let hasToken = false;
  let quote: "'" | '"' | null = null;
  for (let i = 0; i < cmd.length; i++) {
    const ch = cmd[i]!;
    if (quote) {
      if (ch === quote) quote = null;
      else cur += ch;
      continue;
    }
    if (ch === "'" || ch === '"') {
      quote = ch;
      hasToken = true;
    } else if (/\s/.test(ch)) {
      if (hasToken) {
        args.push(cur);
        cur = "";
        hasToken = false;
      }
    } else {
      cur += ch;
      hasToken = true;
    }
  }
  if (quote !== null) throw new Error("--station-cmd has an unclosed quote");
  if (hasToken) args.push(cur);
  if (args.length === 0) throw new Error("--station-cmd must not be empty");
  return args;
}

export function buildCommand(
  stationCmd: string | undefined,
  runArgs: string[],
  vars: Record<string, string>,
): { program: string; args: string[]; display: string } {
  if (!stationCmd || !stationCmd.trim()) {
    const args = [DEFAULT_STATION_MAIN, ...runArgs];
    return {
      program: process.execPath,
      args,
      display: [process.execPath, ...args].join(" "),
    };
  }
  const tokens = splitCommand(stationCmd.trim());
  const hasPlaceholder = tokens.some((t) => /\{(app|data|server|token|root|name)\}/.test(t));
  if (hasPlaceholder) {
    const substituted = tokens.map((t) =>
      t.replace(/\{(app|data|server|token|root|name)\}/g, (_m, k: string) => vars[k] ?? ""),
    );
    return {
      program: substituted[0]!,
      args: substituted.slice(1),
      display: substituted.join(" "),
    };
  }
  const args = [...tokens.slice(1), ...runArgs];
  return {
    program: tokens[0]!,
    args,
    display: [tokens[0]!, ...args].join(" "),
  };
}

function isValidTargetPid(pid: number): boolean {
  return Number.isInteger(pid) && pid > 1 && pid !== process.pid;
}

function pidAlive(pid: number): boolean {
  if (!isValidTargetPid(pid)) return false;
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    return (error as NodeJS.ErrnoException).code === "EPERM";
  }
}

function readProcessCmdline(pid: number): string | null {
  if (!isValidTargetPid(pid) || process.platform === "win32") return null;
  if (process.platform === "linux") {
    try {
      const raw = readFileSync(`/proc/${pid}/cmdline`, "utf8");
      const text = raw.replace(/\0+/g, " ").trim();
      return text.length > 0 ? text : null;
    } catch {
      return null;
    }
  }
  try {
    const out = execFileSync("ps", ["-p", String(pid), "-o", "command="], {
      encoding: "utf8",
      stdio: ["ignore", "pipe", "ignore"],
    }).trim();
    return out.length > 0 ? out : null;
  } catch {
    return null;
  }
}

function readProcessParentPid(pid: number): number | null {
  if (!isValidTargetPid(pid) || process.platform === "win32") return null;
  if (process.platform === "linux") {
    try {
      const stat = readFileSync(`/proc/${pid}/stat`, "utf8");
      const closeIdx = stat.lastIndexOf(")");
      if (closeIdx < 0) return null;
      const fields = stat.slice(closeIdx + 1).trim().split(/\s+/);
      const ppid = Number(fields[1]);
      return Number.isInteger(ppid) && ppid > 0 ? ppid : null;
    } catch {
      return null;
    }
  }
  try {
    const out = execFileSync("ps", ["-p", String(pid), "-o", "ppid="], {
      encoding: "utf8",
      stdio: ["ignore", "pipe", "ignore"],
    }).trim();
    const ppid = Number(out);
    return Number.isInteger(ppid) && ppid > 0 ? ppid : null;
  } catch {
    return null;
  }
}

export const BLACKBOX_INSTANCE_ENV = "COMMA_BLACKBOX_INSTANCE_ID";
let nextInstanceSeq = 0;

export type InstanceOwnershipContext = {
  dataDir: string;
  homeDir: string;
  instanceId: string;
  stationPid: number;
  stationAlive: boolean;
  verifiedRunnerPids: ReadonlySet<number>;
  recordedRunnerPids: ReadonlySet<number>;
};

export type ProcessSnapshot = {
  pid: number;
  ppid: number | null;
  cmdline: string | null;
  argv0?: string | null;
  envEntries?: readonly string[] | null;
  psEnvLine?: string | null;
};

function hasPsEnvToken(line: string, key: string, value: string): boolean {
  const target = `${key}=${value}`;
  let idx = line.indexOf(target);
  while (idx !== -1) {
    const beforeOk = idx === 0 || /\s/.test(line[idx - 1]!);
    const afterIdx = idx + target.length;
    const afterOk = afterIdx === line.length || /\s/.test(line[afterIdx]!);
    if (beforeOk && afterOk) return true;
    idx = line.indexOf(target, idx + 1);
  }
  return false;
}

function isCommaRunnerExecutable(cmdline: string, argv0?: string | null): boolean {
  const rawExe = argv0 && argv0.trim().length > 0 ? argv0.trim() : (cmdline.trim().split(/\s+/)[0] ?? "");
  if (!rawExe) return false;
  const exe = basename(rawExe);
  return exe === "comma-runner" || exe === "comma-runner.exe";
}

function hasExactDataDirBoundary(cmdline: string, dataDir: string): boolean {
  let idx = cmdline.indexOf(dataDir);
  while (idx !== -1) {
    const beforeOk =
      idx === 0 ||
      /\s/.test(cmdline[idx - 1]!) ||
      cmdline[idx - 1] === "=" ||
      cmdline[idx - 1] === '"' ||
      cmdline[idx - 1] === "'";
    const afterIdx = idx + dataDir.length;
    const afterOk =
      afterIdx === cmdline.length ||
      cmdline[afterIdx] === "/" ||
      cmdline[afterIdx] === "\\" ||
      /\s/.test(cmdline[afterIdx]!) ||
      cmdline[afterIdx] === '"' ||
      cmdline[afterIdx] === "'";
    if (beforeOk && afterOk) return true;
    idx = cmdline.indexOf(dataDir, idx + 1);
  }
  return false;
}

/**
 * Pure ownership predicate for deciding whether a process belongs to a specific black-box
 * Station instance. Never matches arbitrary processes merely because `cmdline` mentions
 * `workDir` or `dataDir`. Requires:
 * - exact per-instance environment marker (`COMMA_BLACKBOX_INSTANCE_ID` or `HOME`), OR
 * - direct parentage from a verified `comma-runner` record PID (or from a still-live Station PID), OR
 * - for an env-stripped recorded runner PID only, an explicit `comma-runner` executable whose
 *   arguments reference `dataDir` at an exact path boundary.
 */
export function matchesInstanceOwnership(
  proc: ProcessSnapshot,
  ctx: InstanceOwnershipContext,
): boolean {
  if (!isValidTargetPid(proc.pid)) return false;
  if (proc.envEntries) {
    const idEntry = `${BLACKBOX_INSTANCE_ENV}=${ctx.instanceId}`;
    const homeEntry = `HOME=${ctx.homeDir}`;
    if (proc.envEntries.includes(idEntry) || proc.envEntries.includes(homeEntry)) {
      return true;
    }
  }
  if (proc.psEnvLine) {
    if (
      hasPsEnvToken(proc.psEnvLine, BLACKBOX_INSTANCE_ENV, ctx.instanceId) ||
      hasPsEnvToken(proc.psEnvLine, "HOME", ctx.homeDir)
    ) {
      return true;
    }
  }
  if (proc.ppid !== null) {
    if (ctx.verifiedRunnerPids.has(proc.ppid)) {
      return true;
    }
    if (ctx.stationAlive && proc.ppid === ctx.stationPid) {
      return true;
    }
  }
  if (
    ctx.recordedRunnerPids.has(proc.pid) &&
    proc.cmdline &&
    isCommaRunnerExecutable(proc.cmdline, proc.argv0) &&
    hasExactDataDirBoundary(proc.cmdline, ctx.dataDir)
  ) {
    return true;
  }
  return false;
}

function readProcessArgv0(pid: number): string | null {
  if (process.platform !== "linux" || !isValidTargetPid(pid)) return null;
  try {
    const raw = readFileSync(`/proc/${pid}/cmdline`, "utf8");
    const first = raw.split("\0")[0]?.trim() ?? "";
    return first.length > 0 ? first : null;
  } catch {
    return null;
  }
}

function readProcessEnvEntries(pid: number): string[] | null {
  if (process.platform !== "linux" || !isValidTargetPid(pid)) return null;
  try {
    return readFileSync(`/proc/${pid}/environ`, "utf8").split("\0");
  } catch {
    return null;
  }
}

function readProcessPsEnvLine(pid: number): string | null {
  if (process.platform === "linux" || process.platform === "win32" || !isValidTargetPid(pid)) return null;
  try {
    const out = execFileSync("ps", ["-p", String(pid), "-wwE", "-o", "command="], {
      encoding: "utf8",
      stdio: ["ignore", "pipe", "ignore"],
    }).trim();
    return out.length > 0 ? out : null;
  } catch {
    return null;
  }
}

function verifyStationStillAlive(
  stationPid: number,
  stationNotExited: boolean,
  instanceId: string,
  homeDir: string,
): boolean {
  if (!stationNotExited || !pidAlive(stationPid)) return false;
  if (process.platform === "win32") return true;
  if (process.platform === "linux") {
    const envEntries = readProcessEnvEntries(stationPid);
    if (!envEntries) return false;
    return (
      envEntries.includes(`${BLACKBOX_INSTANCE_ENV}=${instanceId}`) ||
      envEntries.includes(`HOME=${homeDir}`)
    );
  }
  const psEnvLine = readProcessPsEnvLine(stationPid);
  if (!psEnvLine) return false;
  return (
    hasPsEnvToken(psEnvLine, BLACKBOX_INSTANCE_ENV, instanceId) ||
    hasPsEnvToken(psEnvLine, "HOME", homeDir)
  );
}

function processBelongsToInstance(pid: number, ctx: InstanceOwnershipContext): boolean {
  if (!isValidTargetPid(pid)) return false;
  const ppid = readProcessParentPid(pid);
  const envEntries = readProcessEnvEntries(pid);
  const psEnvLine = readProcessPsEnvLine(pid);
  const needsCmdline = ctx.recordedRunnerPids.has(pid);
  const cmdline = needsCmdline ? readProcessCmdline(pid) : null;
  const argv0 = needsCmdline ? readProcessArgv0(pid) : null;
  return matchesInstanceOwnership({ pid, ppid, cmdline, argv0, envEntries, psEnvLine }, ctx);
}

function discoverPidsForInstance(ctx: InstanceOwnershipContext): number[] {
  const found: number[] = [];
  if (process.platform === "win32") return found;
  if (process.platform === "linux") {
    let entries: string[];
    try {
      entries = readdirSync("/proc");
    } catch {
      return found;
    }
    for (const entry of entries) {
      if (!/^\d+$/.test(entry)) continue;
      const pid = Number(entry);
      if (!isValidTargetPid(pid)) continue;
      const envEntries = readProcessEnvEntries(pid);
      const ppid = readProcessParentPid(pid);
      if (matchesInstanceOwnership({ pid, ppid, cmdline: null, envEntries }, ctx)) {
        found.push(pid);
        continue;
      }
      if (ctx.recordedRunnerPids.has(pid)) {
        const cmdline = readProcessCmdline(pid);
        const argv0 = readProcessArgv0(pid);
        if (matchesInstanceOwnership({ pid, ppid, cmdline, argv0, envEntries }, ctx)) {
          found.push(pid);
        }
      }
    }
    return found;
  }
  const envByPid = new Map<number, string>();
  try {
    const envOut = execFileSync("ps", ["-axwwE", "-o", "pid=,command="], {
      encoding: "utf8",
      stdio: ["ignore", "pipe", "ignore"],
    });
    for (const rawLine of envOut.split("\n")) {
      const line = rawLine.trim();
      if (!line) continue;
      const match = /^(\d+)\s+(.*)$/.exec(line);
      if (!match) continue;
      envByPid.set(Number(match[1]), match[2]!);
    }
  } catch {}
  try {
    const out = execFileSync("ps", ["-axww", "-o", "pid=,ppid=,command="], {
      encoding: "utf8",
      stdio: ["ignore", "pipe", "ignore"],
    });
    for (const rawLine of out.split("\n")) {
      const line = rawLine.trim();
      if (!line) continue;
      const match = /^(\d+)\s+(\d+)\s+(.*)$/.exec(line);
      if (!match) continue;
      const pid = Number(match[1]);
      const ppid = Number(match[2]);
      const cmdline = match[3]!;
      const psEnvLine = envByPid.get(pid) ?? null;
      if (matchesInstanceOwnership({ pid, ppid, cmdline, psEnvLine }, ctx)) {
        found.push(pid);
      }
    }
  } catch {}
  return found;
}

function requestRunnerSocketShutdown(socketPath: string): Promise<void> {
  return new Promise((resolve) => {
    let settled = false;
    const finish = () => {
      if (settled) return;
      settled = true;
      resolve();
    };
    const sock = createConnection({ path: socketPath });
    // Drain any reply frames (e.g., error when agent already exited) so Node's
    // paused stream never blocks the 'end'/'close' transition.
    sock.resume();
    sock.once("error", finish);
    sock.once("close", finish);
    sock.once("connect", () => {
      try {
        sock.write('{"op":"signal","signal":"TERM","group":true}\n{"op":"done"}\n{"op":"leave"}\n');
        sock.end();
      } catch {
        try {
          sock.destroy();
        } catch {}
        finish();
      }
    });
  });
}

function queryLivePids(pids: number[]): Promise<number[]> {
  const valid = pids.filter(isValidTargetPid);
  if (valid.length === 0) return Promise.resolve([]);
  if (process.platform === "win32") {
    return new Promise((resolve) => {
      execFile("tasklist", ["/FO", "CSV", "/NH"], { encoding: "utf8" }, (err, stdout) => {
        if (err && !(stdout ?? "").trim()) {
          resolve(valid.filter(pidAlive));
          return;
        }
        const seen = new Set<number>();
        for (const rawLine of (stdout ?? "").split(/\r?\n/)) {
          const match = /^"[^"]*","(\d+)"/.exec(rawLine.trim());
          if (match) {
            const n = Number(match[1]);
            if (Number.isInteger(n) && n > 1) seen.add(n);
          }
        }
        resolve(valid.filter((pid) => seen.has(pid) && pidAlive(pid)));
      });
    });
  }
  return new Promise((resolve) => {
    execFile("ps", ["-p", valid.join(","), "-o", "pid="], { encoding: "utf8" }, (err, stdout) => {
      if (err && !(stdout ?? "").trim()) {
        resolve(valid.filter(pidAlive));
        return;
      }
      const seen = new Set<number>();
      for (const token of (stdout ?? "").split(/\s+/)) {
        const n = Number(token);
        if (Number.isInteger(n) && n > 1) seen.add(n);
      }
      resolve(valid.filter((pid) => seen.has(pid) && pidAlive(pid)));
    });
  });
}

async function waitForPidsToExit(pids: number[], maxRounds: number): Promise<number[]> {
  let alive = pids.filter(pidAlive);
  for (let round = 0; round < maxRounds && alive.length > 0; round++) {
    alive = await queryLivePids(alive);
  }
  return alive;
}

type RunnerRecord = {
  id: string;
  runnerPid: number | null;
  agentPid: number | null;
  socketPath: string | null;
};

function collectJsonFilesRecursive(dir: string, out: string[]): void {
  if (!existsSync(dir)) return;
  let entries;
  try {
    entries = readdirSync(dir, { withFileTypes: true });
  } catch {
    return;
  }
  for (const entry of entries) {
    const full = join(dir, entry.name);
    if (entry.isDirectory()) {
      collectJsonFilesRecursive(full, out);
    } else if (entry.isFile() && entry.name.endsWith(".json")) {
      out.push(full);
    }
  }
}

function readRunnerRecords(dataDir: string): RunnerRecord[] {
  const runDir = join(dataDir, "run");
  const jsonFiles: string[] = [];
  collectJsonFilesRecursive(runDir, jsonFiles);
  const records: RunnerRecord[] = [];
  for (const filePath of jsonFiles) {
    try {
      const parsed = JSON.parse(readFileSync(filePath, "utf8")) as Record<string, unknown>;
      const runnerPid = typeof parsed.runner === "number" && isValidTargetPid(parsed.runner) ? parsed.runner : null;
      const agentPid = typeof parsed.pid === "number" && isValidTargetPid(parsed.pid) ? parsed.pid : null;
      const socketPath = typeof parsed.socket === "string" && parsed.socket.trim() ? parsed.socket.trim() : null;
      if (runnerPid === null && agentPid === null && socketPath === null) continue;
      const id = typeof parsed.id === "string" ? parsed.id : filePath;
      records.push({ id, runnerPid, agentPid, socketPath });
    } catch {}
  }
  return records;
}

/**
 * Reaps any detached `comma-runner` daemons (and instance-owned children) spawned under this
 * Station instance before its temp directory is deleted. Every signaled PID is strictly
 * verified (`pid > 1`, `pid !== process.pid`, live instance env marker, verified parentage, or
 * env-stripped recorded `comma-runner` with exact `dataDir` path boundary); never uses
 * `pkill -f`, `killall`, broad `workDir`/`dataDir` cmdline matching, or pid <= 0.
 */
async function cleanupRunners(
  dataDir: string,
  homeDir: string,
  instanceId: string,
  stationPid: number,
  stationAlive: boolean,
  onLog?: (line: string) => void,
): Promise<void> {
  const records = readRunnerRecords(dataDir);
  const verifiedRunnerPids = new Set<number>();
  const recordedRunnerPids = new Set<number>(
    records.flatMap((rec) => (rec.runnerPid !== null ? [rec.runnerPid] : [])),
  );
  const ownershipCtx: InstanceOwnershipContext = {
    dataDir,
    homeDir,
    instanceId,
    stationPid,
    stationAlive: verifyStationStillAlive(stationPid, stationAlive, instanceId, homeDir),
    verifiedRunnerPids,
    recordedRunnerPids,
  };

  // Step 1: Gracefully shut down each verified runner over its control socket so it
  // signals its own agent group, unlinks its socket, and exits cleanly.
  for (const rec of records) {
    if (rec.runnerPid !== null && processBelongsToInstance(rec.runnerPid, ownershipCtx)) {
      verifiedRunnerPids.add(rec.runnerPid);
    }
    if (rec.socketPath && existsSync(rec.socketPath)) {
      if (rec.runnerPid === null || verifiedRunnerPids.has(rec.runnerPid)) {
        onLog?.(`[cleanup] requesting graceful shutdown for runner ${rec.id} via socket ${rec.socketPath}`);
        await requestRunnerSocketShutdown(rec.socketPath);
      }
    }
  }

  // Step 2: Belt-and-suspenders exact-PID verification and SIGTERM -> SIGKILL escalation
  // for any runner or instance-owned child that is still alive after socket shutdown.
  // Never add arbitrary discovered PIDs into `verifiedRunnerPids`, so SIGKILL re-verification
  // always checks live instance ownership rather than trusting an earlier scan.
  const targetPids = new Set<number>();
  for (const rec of records) {
    if (rec.runnerPid !== null && processBelongsToInstance(rec.runnerPid, ownershipCtx)) {
      verifiedRunnerPids.add(rec.runnerPid);
      targetPids.add(rec.runnerPid);
    }
    if (rec.agentPid !== null && processBelongsToInstance(rec.agentPid, ownershipCtx)) {
      targetPids.add(rec.agentPid);
    }
  }
  for (const pid of discoverPidsForInstance(ownershipCtx)) {
    targetPids.add(pid);
  }

  const toTerm = [...targetPids].filter((pid) => isValidTargetPid(pid) && pidAlive(pid));
  if (toTerm.length > 0) {
    for (const pid of toTerm) {
      onLog?.(`[cleanup] sending SIGTERM to verified runner/child pid=${pid} (dataDir=${dataDir})`);
      try {
        process.kill(pid, "SIGTERM");
      } catch {}
    }
    const stillAlive = await waitForPidsToExit(toTerm, 80);
    if (stillAlive.length > 0) {
      ownershipCtx.stationAlive = verifyStationStillAlive(stationPid, stationAlive, instanceId, homeDir);
      const toKill: number[] = [];
      for (const pid of stillAlive) {
        // Re-verify live ownership right before SIGKILL to guard against PID reuse.
        if (processBelongsToInstance(pid, ownershipCtx)) {
          onLog?.(`[cleanup] escalating SIGKILL to verified runner/child pid=${pid} (dataDir=${dataDir})`);
          try {
            process.kill(pid, "SIGKILL");
            toKill.push(pid);
          } catch {}
        }
      }
      if (toKill.length > 0) {
        await waitForPidsToExit(toKill, 40);
      }
    }
  }

  // Remove any leftover runner Unix socket files recorded under this instance's run directory.
  for (const rec of records) {
    if (rec.socketPath && /comma-runner-/.test(rec.socketPath) && existsSync(rec.socketPath)) {
      try {
        unlinkSync(rec.socketPath);
      } catch {}
    }
  }
}

export function launchStation(options: LaunchOptions): LaunchedStation {
  const workDir = mkdtempSync(join(tmpdir(), `comma-station-bb-${options.profile}-`));
  const appDir = join(workDir, "app");
  const dataDir = join(workDir, "data");
  const stateRoot = options.stateRoot ?? join(workDir, "state");
  const homeDir = join(workDir, "home");

  const stationName = options.name ?? `bb-${options.profile}`;
  const instanceId = `${basename(workDir)}-${process.pid}-${++nextInstanceSeq}`;
  let program: string;
  let args: string[];
  let display: string;
  let child: ChildProcess;
  try {
    mkdirSync(appDir, { recursive: true, mode: 0o700 });
    mkdirSync(dataDir, { recursive: true, mode: 0o700 });
    mkdirSync(stateRoot, { recursive: true, mode: 0o700 });
    mkdirSync(homeDir, { recursive: true, mode: 0o700 });

    const env: Record<string, string | undefined> = {
      ...process.env,
      HOME: homeDir,
      [BLACKBOX_INSTANCE_ENV]: instanceId,
      // Isolate from any desktop/host station env variables
      SALIX_SERVER: undefined,
      SALIX_CONNECTOR_TOKEN: undefined,
      SALIX_WORKLOAD_CREDENTIAL: undefined,
      SALIX_CONNECTOR_CONFIG: undefined,
      SALIX_CONNECTOR_SCOPE: undefined,
      SALIX_LOCAL_FILE_INDEX: undefined,
      SALIX_MEET_URL: undefined,
      SALIX_MEET_CALLBACK_HOST: undefined,
      SALIX_MEET_CALLBACK_PORT: undefined,
      COMMA_STATION_CONFIG: undefined,
      EMBER_CONFIG: undefined,
    };

    let connectorFlags: string[] = [];
    let needLifelineFd = false;

    if (options.profile === "desktop_instance") {
      const instancesDir = join(dataDir, "connector", "instances");
      mkdirSync(instancesDir, { recursive: true, mode: 0o700 });
      const instanceFile = {
        comma: {
          workspace_id: "ws-blackbox",
          workspace_name: "Blackbox Workspace",
        },
        connector: {
          device: true,
          mesh: true,
          workspace_id: "ws-blackbox",
          device_state_root: stateRoot,
          server: options.serverUrl,
          connector_token: options.token,
          name: stationName,
          root: options.rootDir,
          reconnect: false,
        },
        electron: {
          ...(options.localFileIndexRoot ? { local_file_index_root: options.localFileIndexRoot } : {}),
          env: {
            ...(options.clientControlUrl ? { COMMA_CLIENT_CONTROL_URL: options.clientControlUrl } : {}),
            ...(options.clientControlToken ? { COMMA_CLIENT_CONTROL_TOKEN: options.clientControlToken } : {}),
          },
        },
      };
      writeFileSync(join(instancesDir, "bb-desktop.json"), JSON.stringify(instanceFile, null, 2), { mode: 0o600 });
      if (options.meetUrl) {
        env.SALIX_MEET_URL = options.meetUrl;
      }
    } else if (options.profile === "workload") {
      env.SALIX_WORKLOAD_CREDENTIAL = options.token;
      connectorFlags = [
        "--server",
        options.serverUrl,
        "--root",
        options.rootDir,
        "--state-root",
        stateRoot,
        "--name",
        stationName,
        "--reconnect=false",
      ];
    } else if (options.profile === "scoped_readonly") {
      const runNonce = "b1ac4b00000000000000000000000001";
      const shutdownFile = join(workDir, "shutdown.json");
      needLifelineFd = true;
      connectorFlags = [
        "--server",
        options.serverUrl,
        "--connector-token",
        options.token,
        "--root",
        options.rootDir,
        "--name",
        stationName,
        "--scope",
        "local_file_read",
        "--local-file-index",
        options.localFileIndexRoot ?? "",
        "--run-nonce",
        runNonce,
        "--shutdown-request-file",
        shutdownFile,
        "--parent-lifeline-fd",
        "3",
        "--reconnect=false",
      ];
    } else if (options.profile === "auth_rejected") {
      connectorFlags = [
        "--server",
        options.serverUrl,
        "--connector-token",
        options.token,
        "--root",
        options.rootDir,
        "--name",
        stationName,
        "--reconnect=false",
      ];
    }

    const runArgs = [
      "run",
      "--app",
      appDir,
      "--port",
      "0",
      "--data",
      dataDir,
      ...(connectorFlags.length > 0 ? ["--", ...connectorFlags] : []),
    ];

    ({ program, args, display } = buildCommand(options.stationCmd, runArgs, {
      app: appDir,
      data: dataDir,
      server: options.serverUrl,
      token: options.token,
      root: options.rootDir,
      name: stationName,
    }));

    child = spawn(program, args, {
      env,
      stdio: needLifelineFd ? ["ignore", "pipe", "pipe", "pipe"] : ["ignore", "pipe", "pipe"],
    });

    child.once("error", (err) => {
      options.onLog?.(`[station:${options.profile}:spawn-error] ${err.message}`);
    });

    if (!child.pid) {
      throw new Error(`failed to spawn Station process (${display})`);
    }
  } catch (err) {
    if (!options.keepTmp) {
      rmSync(workDir, { recursive: true, force: true, maxRetries: 5 });
    }
    throw err;
  }
  const pid = child.pid;
  const stdout: string[] = [];
  const stderr: string[] = [];

  const recordLines = (target: string[], prefix: string) => (chunk: Buffer) => {
    const text = chunk.toString("utf8");
    for (const rawLine of text.split("\n")) {
      const line = rawLine.replace(/\r$/, "");
      if (!line) continue;
      if (target.length < 400) target.push(line);
      options.onLog?.(`[station:${options.profile}:pid=${pid}:${prefix}] ${line}`);
    }
  };

  child.stdout?.on("data", recordLines(stdout, "out"));
  child.stderr?.on("data", recordLines(stderr, "err"));

  let exited = false;
  let exitInfo: ExitInfo | null = null;
  const exitWaiters: Array<(info: ExitInfo) => void> = [];
  const exitListeners: Array<(info: ExitInfo) => void> = [];
  child.once("exit", (code, signal) => {
    exited = true;
    exitInfo = { code, signal };
    for (const w of exitWaiters.splice(0)) w(exitInfo);
    for (const listener of exitListeners.splice(0)) listener(exitInfo);
  });

  const waitForExit = (): Promise<ExitInfo> => {
    if (exitInfo) return Promise.resolve(exitInfo);
    return new Promise((resolve) => {
      exitWaiters.push(resolve);
    });
  };

  const onExit = (listener: (info: ExitInfo) => void): void => {
    if (exitInfo) {
      listener(exitInfo);
      return;
    }
    exitListeners.push(listener);
  };

  let stopped = false;
  const stop = async (): Promise<void> => {
    if (stopped) return;
    stopped = true;
    try {
      // Close lifeline fd 3 if open
      const lifeline = child.stdio[3];
      if (lifeline && "end" in lifeline && typeof lifeline.end === "function") {
        lifeline.end();
      }
    } catch {}
    if (!exited) {
      try {
        process.kill(pid, "SIGTERM");
      } catch {}
      await Promise.race([
        waitForExit(),
        waitForPidsToExit([pid], 120),
      ]);
      if (!exited) {
        try {
          process.kill(pid, "SIGKILL");
        } catch {}
        await Promise.race([
          waitForExit(),
          waitForPidsToExit([pid], 40),
        ]);
      }
    }
    // Always reap any detached runners or instance-owned children BEFORE deleting workDir.
    await cleanupRunners(dataDir, homeDir, instanceId, pid, !exited, options.onLog);
    if (!options.keepTmp) {
      rmSync(workDir, { recursive: true, force: true, maxRetries: 5 });
    }
  };

  return {
    profile: options.profile,
    pid,
    program,
    commandDisplay: display,
    dataDir,
    appDir,
    rootDir: options.rootDir,
    stateRoot,
    stdout,
    stderr,
    isStopping: () => stopped,
    onExit,
    waitForExit,
    stop,
  };
}
