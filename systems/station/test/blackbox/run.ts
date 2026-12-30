// CLI entry point for the out-of-process 57-method Station black-box conformance harness.
// Usage:
//   node systems/station/test/blackbox/run.ts [--station-cmd "<cmd>"] [--process-echo-json <json>] [--out scoreboard.json] [--log run.log] [--only m1,m2] [--allow-unsupported] [--min-passed N] [--keep-tmp]
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import {
  FakeSalixServer,
  type FakeSalixConnection,
  type RecordedRpc,
  type RejectedRequest,
} from "./fake-salix.ts";
import {
  createArchiveImportReceipt,
  createLocalFileIndexFixture,
  createWorkspaceFixtures,
  startFakeMainMcp,
  startFakeMeetNative,
  startHttpFixture,
  startTcpFixture,
  startUdpFixture,
} from "./fixtures.ts";
import { DEFAULT_STATION_MAIN, launchStation, type LaunchedStation } from "./launcher.ts";
import {
  EXECUTION_ORDER,
  requiredProfilesForMethods,
  SCENARIOS,
  validateManifestAndScenarios,
  type CheckRecord,
  type Manifest,
  type MethodReport,
  type ScenarioContext,
} from "./scenarios.ts";
import {
  isExactMethodNotImplementedError,
  isExactScopedReadOnlyRefusalError,
  isNodeCommand,
} from "./verify-scoreboard.ts";

const HERE = dirname(fileURLToPath(import.meta.url));
const MANIFEST_PATH = join(HERE, "manifest.json");

type CliArgs = {
  stationCmd?: string;
  processEcho?: ScenarioContext["processEcho"];
  outPath?: string;
  logPath?: string;
  onlyRaw?: string;
  only?: Set<string>;
  allowUnsupported: boolean;
  minPassed?: number;
  keepTmp: boolean;
};

function parseCli(argv: string[]): CliArgs {
  const out: CliArgs = { allowUnsupported: false, keepTmp: false };
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i]!;
    if (arg === "--station-cmd") {
      out.stationCmd = argv[++i];
    } else if (arg.startsWith("--station-cmd=")) {
      out.stationCmd = arg.slice("--station-cmd=".length);
    } else if (arg === "--process-echo-json" || arg.startsWith("--process-echo-json=")) {
      const raw = arg === "--process-echo-json" ? argv[++i] : arg.slice("--process-echo-json=".length);
      const echo = JSON.parse(raw ?? "null");
      if (typeof echo?.command !== "string" || !echo.command.trim() ||
          !Array.isArray(echo.args) || !echo.args.every((v: unknown) => typeof v === "string")) {
        throw new Error("--process-echo-json requires a non-empty command and string[] args");
      }
      out.processEcho = { command: echo.command, args: echo.args };
    } else if (arg === "--out") {
      out.outPath = argv[++i];
    } else if (arg.startsWith("--out=")) {
      out.outPath = arg.slice("--out=".length);
    } else if (arg === "--log") {
      out.logPath = argv[++i];
    } else if (arg.startsWith("--log=")) {
      out.logPath = arg.slice("--log=".length);
    } else if (arg === "--only") {
      if (i + 1 >= argv.length) {
        throw new Error("--only requires a comma-separated list of method names");
      }
      const raw = argv[++i]!;
      out.onlyRaw = raw;
      out.only = new Set(raw.split(",").map((s) => s.trim()).filter(Boolean));
    } else if (arg.startsWith("--only=")) {
      const raw = arg.slice("--only=".length);
      out.onlyRaw = raw;
      out.only = new Set(raw.split(",").map((s) => s.trim()).filter(Boolean));
    } else if (arg === "--allow-unsupported") {
      out.allowUnsupported = true;
    } else if (arg === "--min-passed") {
      const next = argv[++i];
      if (!next || !/^\d+$/.test(next)) {
        throw new Error("--min-passed requires a non-negative integer");
      }
      out.minPassed = Number(next);
    } else if (arg.startsWith("--min-passed=")) {
      const val = arg.slice("--min-passed=".length);
      if (!/^\d+$/.test(val)) {
        throw new Error("--min-passed requires a non-negative integer");
      }
      out.minPassed = Number(val);
    } else if (arg === "--keep-tmp") {
      out.keepTmp = true;
    } else if (arg === "--help" || arg === "-h") {
      console.log(
        "Usage: node systems/station/test/blackbox/run.ts [--station-cmd '<cmd>'] [--process-echo-json <json>] [--out scoreboard.json] [--log run.log] [--only m1,m2] [--allow-unsupported] [--min-passed N] [--keep-tmp]",
      );
      process.exit(0);
    } else {
      throw new Error(`unknown argument: ${arg}`);
    }
  }
  return out;
}

/**
 * Methods whose black-box scenario intentionally calls the `scoped_readonly`
 * Station and asserts a `local_file_read` scope-gate refusal. Only these
 * methods may have a `local_file_read` refusal on `scoped_readonly` alongside
 * an exact `<method>: method not implemented` wire reply when classifying as
 * `unsupported`. Methods like `read_ref` MUST succeed on `scoped_readonly`
 * and are therefore excluded so an erroneous scope denial is always `failed`.
 */
export const SCOPED_REFUSAL_METHODS: ReadonlySet<string> = new Set([
  "exec",
  "write",
  "glob",
  "write_stream",
  "process_list",
  "station_mesh",
]);

/**
 * Independent capability / contract assertions evaluated from handshake
 * metadata rather than RPC replies; a failure in any of these checks must
 * never be masked by an unimplemented RPC reply.
 */
export const INDEPENDENT_CAPABILITY_CHECKS: ReadonlySet<string> = new Set([
  "screen_capability_matches_host_simctl",
  "live_control_capability_false_unsupported_platform",
]);

/**
 * Prerequisite or independent auxiliary RPC checks whose pass/fail contract
 * does not depend on the target method having executed. If the prerequisite
 * RPC returns a wire success frame (`ok: true`) yet this check fails (e.g.
 * `cloud_runtime_quiesce` returning `{ quiet: false }` or `{}`), the scenario
 * MUST fail closed and never be downgraded to `unsupported`.
 */
export const PREREQUISITE_RPC_CHECKS: Readonly<Record<string, string>> = {
  release_pre_quiesce_ok: "cloud_runtime_quiesce",
  device_access_read_allows_stat: "stat",
};

/**
 * Audited post-effect auxiliary checks whose expected outcome literally depends
 * on the target method having changed Station state (e.g. `exec` being blocked
 * only after `cloud_runtime_quiesce` parks the runtime). When the target method
 * itself is unimplemented, an `ok: true` reply on these post-effect calls is an
 * expected consequence of the missing target method rather than an auxiliary bug.
 */
export const POST_EFFECT_AUX_RPCS: Readonly<Record<string, ReadonlySet<string>>> = {
  cloud_runtime_quiesce: new Set(["exec"]),
  cloud_runtime_resume: new Set(["archive_export"]),
  cloud_runtime_release: new Set(["cloud_runtime_resume"]),
  "task.leave": new Set(["task.status"]),
  device_access: new Set(["exec"]),
  meeting_join: new Set(["meeting_session_status"]),
};

export const POST_EFFECT_AUX_CHECKS: Readonly<Record<string, ReadonlySet<string>>> = {
  cloud_runtime_quiesce: new Set(["quiesce_blocks_exec_while_parked"]),
  cloud_runtime_resume: new Set(["resume_enforces_unparked_archive_gate"]),
  cloud_runtime_release: new Set(["release_blocks_resume"]),
  "task.leave": new Set(["task_leave_verified_gone"]),
  device_access: new Set(["device_access_read_blocks_exec"]),
  meeting_join: new Set(["meeting_join_verified_live"]),
};

export type StationLifecycleHandle = {
  profile: string;
  pid: number;
  isStopping(): boolean;
  onExit(listener: (info: { code: number | null; signal: NodeJS.Signals | null }) => void): void;
};

export function attachStationExitWatcher(
  station: StationLifecycleHandle,
  server: Pick<FakeSalixServer, "abort" | "rejectedRequests">,
  unexpectedExits: string[],
  options: { allowExitAfterAuthRejection?: boolean } = {},
): void {
  station.onExit((info) => {
    if (station.isStopping()) return;
    if (options.allowExitAfterAuthRejection && server.rejectedRequests.length > 0) return;
    const reason = options.allowExitAfterAuthRejection
      ? `${station.profile} Station pid=${station.pid} exited before upgrade attempt (code=${info.code}, signal=${info.signal})`
      : `${station.profile} Station pid=${station.pid} exited unexpectedly (code=${info.code}, signal=${info.signal})`;
    unexpectedExits.push(reason);
    server.abort(reason);
  });
}

export function collectProtocolErrors(
  conns: readonly Pick<FakeSalixConnection, "protocolErrors">[],
  unexpectedExits: readonly string[],
): string[] {
  const seen = new Set<string>();
  const combined: string[] = [];
  for (const conn of conns) {
    for (const err of conn.protocolErrors) {
      if (!seen.has(err)) {
        seen.add(err);
        combined.push(err);
      }
    }
  }
  for (const exitErr of unexpectedExits) {
    if (!seen.has(exitErr)) {
      seen.add(exitErr);
      combined.push(exitErr);
    }
  }
  return combined;
}

export function evaluateProtocolChecks(input: {
  outOfProcessVerified: boolean;
  heartbeatOk: boolean;
  requireAuthReject: boolean;
  auth401Rejected: boolean;
  rejected: RejectedRequest | null;
  malformedFrames: number;
  protocolErrors: readonly string[];
  unexpectedExits: readonly string[];
  requireBinaryRx: boolean;
  requireBinaryTx: boolean;
  binRx: number;
  binTx: number;
}): { all_passed: boolean; failures: string[] } {
  const failures: string[] = [];
  if (!input.outOfProcessVerified) failures.push("out_of_process_verified=false");
  if (!input.heartbeatOk) failures.push("heartbeat_ok=false");
  if (input.requireAuthReject && !input.auth401Rejected) {
    failures.push(
      `auth_401_rejected=false (status=${input.rejected?.status ?? 0}, pathname=${input.rejected?.pathname ?? ""}, reason=${input.rejected?.reason ?? "not_run"})`,
    );
  }
  if (input.malformedFrames > 0) failures.push(`malformed_frames=${input.malformedFrames}`);
  if (input.unexpectedExits.length > 0) {
    failures.push(
      `unexpected_exits=${input.unexpectedExits.length} (${input.unexpectedExits.slice(0, 3).join("; ")})`,
    );
  }
  if (input.protocolErrors.length > 0) {
    failures.push(
      `protocol_errors=${input.protocolErrors.length} (${input.protocolErrors.slice(0, 3).join("; ")})`,
    );
  }
  if ((input.requireBinaryRx && input.binRx === 0) || (input.requireBinaryTx && input.binTx === 0)) {
    failures.push(
      `missing required 0x02 binary frames (rx=${input.binRx} required=${input.requireBinaryRx}, tx=${input.binTx} required=${input.requireBinaryTx})`,
    );
  }
  return { all_passed: failures.length === 0, failures };
}

export type ClassifiedMethodOutcome =
  | { status: "passed" | "env_gated"; contractVerified: boolean }
  | { status: "unsupported"; contractVerified: false; unsupportedReason: string }
  | { status: "failed"; contractVerified: false; error?: string };

function isExactNotImplDetailForAnyMethod(detail: string, methods: ReadonlySet<string>): boolean {
  const trimmed = detail.trim();
  const unwrapped =
    trimmed.startsWith('"') && trimmed.endsWith('"')
      ? (() => {
          try {
            const parsed: unknown = JSON.parse(trimmed);
            return typeof parsed === "string" ? parsed : trimmed;
          } catch {
            return trimmed;
          }
        })()
      : trimmed;
  for (const method of methods) {
    if (isExactMethodNotImplementedError(method, unwrapped)) return true;
  }
  return false;
}

export function classifyMethodOutcome(input: {
  methodName: string;
  outcomeStatus: "passed" | "env_gated" | "failed";
  outcomeError?: string;
  checks: readonly CheckRecord[];
  scenarioRpcs: readonly RecordedRpc[];
  newProtocolErrors: readonly string[];
}): ClassifiedMethodOutcome {
  const { methodName, outcomeStatus, outcomeError, checks, scenarioRpcs, newProtocolErrors } = input;
  const allChecksOk = checks.length > 0 && checks.every((c) => c.ok);

  // Any protocol error or closed/transport failure recorded during this scenario
  // MUST fail closed before checking whether the target method returned
  // "method not implemented" on another call or connection.
  if (newProtocolErrors.length > 0) {
    return {
      status: "failed",
      contractVerified: false,
      error: outcomeError ?? `protocol error during ${methodName}: ${newProtocolErrors[0]}`,
    };
  }
  const transportFault = scenarioRpcs.find((entry) => entry.source !== "wire");
  if (transportFault) {
    return {
      status: "failed",
      contractVerified: false,
      error:
        outcomeError ??
        `transport failure on ${transportFault.profile || "station"}.${transportFault.method} (${transportFault.source}): ${transportFault.error ?? "connection closed"}`,
    };
  }

  if (outcomeStatus !== "failed") {
    return { status: outcomeStatus, contractVerified: allChecksOk };
  }

  // Prerequisite / auxiliary RPCs (method !== methodName) that failed with
  // anything other than their own exact `<aux>: method not implemented` wire
  // reply (e.g. timeout or unexpected error) MUST fail closed instead of being
  // masked by an unimplemented reply for `methodName`.
  const auxFault = scenarioRpcs.find(
    (entry) =>
      entry.method !== methodName &&
      !entry.ok &&
      !isExactMethodNotImplementedError(entry.method, entry.error),
  );
  if (auxFault) {
    return {
      status: "failed",
      contractVerified: false,
      error:
        outcomeError ??
        `prerequisite RPC ${auxFault.profile || "station"}.${auxFault.method} failed: ${auxFault.error ?? "unknown error"}`,
    };
  }

  // Preserve independent capability/contract assertions even if the target
  // method RPC itself is not implemented.
  const failedIndependentCheck = checks.find(
    (c) => !c.ok && INDEPENDENT_CAPABILITY_CHECKS.has(c.name),
  );
  if (failedIndependentCheck) {
    return {
      status: "failed",
      contractVerified: false,
      error:
        outcomeError ??
        `independent contract check failed: ${failedIndependentCheck.name} (${failedIndependentCheck.detail})`,
    };
  }

  // Fail closed when any prerequisite / non-post-effect auxiliary RPC returned
  // a wire success frame (`ok: true`) yet a business check failed (e.g.
  // `cloud_runtime_quiesce` returning `{ quiet: false }` or `{}`).
  const succeededAuxMethods = new Set(
    scenarioRpcs
      .filter((entry) => entry.method !== methodName && entry.source === "wire" && entry.ok)
      .map((entry) => entry.method),
  );
  const notImplMethods = new Set(
    scenarioRpcs
      .filter(
        (entry) =>
          entry.source === "wire" &&
          !entry.ok &&
          isExactMethodNotImplementedError(entry.method, entry.error),
      )
      .map((entry) => entry.method),
  );
  for (const c of checks) {
    if (c.ok) continue;
    const prereqMethod = PREREQUISITE_RPC_CHECKS[c.name];
    if (prereqMethod && succeededAuxMethods.has(prereqMethod)) {
      return {
        status: "failed",
        contractVerified: false,
        error:
          outcomeError ??
          `prerequisite RPC ${prereqMethod} succeeded but check ${c.name} failed (${c.detail})`,
      };
    }
  }
  const postEffectAuxRpcs = POST_EFFECT_AUX_RPCS[methodName];
  const postEffectAuxChecks = POST_EFFECT_AUX_CHECKS[methodName];
  const nonPostEffectSucceededAux = [...succeededAuxMethods].filter(
    (auxMethod) => !postEffectAuxRpcs?.has(auxMethod),
  );
  if (nonPostEffectSucceededAux.length > 0) {
    const unexplainedFailure = checks.find(
      (c) =>
        !c.ok &&
        !postEffectAuxChecks?.has(c.name) &&
        !isExactNotImplDetailForAnyMethod(c.detail, notImplMethods),
    );
    if (unexplainedFailure) {
      return {
        status: "failed",
        contractVerified: false,
        error:
          outcomeError ??
          `auxiliary RPC (${nonPostEffectSucceededAux.join(", ")}) succeeded but check ${unexplainedFailure.name} failed (${unexplainedFailure.detail})`,
      };
    }
  }

  const targetReplies = scenarioRpcs.filter((entry) => entry.method === methodName);
  const exactNotImpl = targetReplies.find(
    (entry) =>
      entry.source === "wire" &&
      !entry.ok &&
      isExactMethodNotImplementedError(methodName, entry.error),
  );
  const allowScopedRefusal = SCOPED_REFUSAL_METHODS.has(methodName);
  const isExpectedScopedRefusal = (entry: RecordedRpc): boolean =>
    allowScopedRefusal &&
    entry.source === "wire" &&
    entry.profile === "scoped_readonly" &&
    !entry.ok &&
    isExactScopedReadOnlyRefusalError(methodName, entry.error);

  if (
    exactNotImpl &&
    targetReplies.every(
      (entry) =>
        entry.source === "wire" &&
        !entry.ok &&
        (isExactMethodNotImplementedError(methodName, entry.error) || isExpectedScopedRefusal(entry)),
    )
  ) {
    return {
      status: "unsupported",
      contractVerified: false,
      unsupportedReason: exactNotImpl.error!,
    };
  }

  return {
    status: "failed",
    contractVerified: false,
    ...(outcomeError ? { error: outcomeError } : {}),
  };
}

export type StationMetadataSnapshot = {
  profile: string;
  capabilities?: Record<string, unknown>;
};

export type DeclaredMetadataSummary = {
  station_engine: string | null;
  station_engine_verified: boolean;
  station_engine_error?: string;
  declared_methods?: string[];
  declared_methods_error?: string;
};

/**
 * Extracts and cross-checks `capabilities.engine` and `capabilities.implemented_methods`
 * across all connected Station profiles, and verifies that non-Node engines were launched
 * directly (never silently falling back to `node` / `node.exe`).
 */
export function extractDeclaredMetadata(
  profiles: readonly StationMetadataSnapshot[],
  spawned: readonly { profile: string; command: string }[],
): DeclaredMetadataSummary {
  const engines: Array<{ profile: string; engine: string | null }> = [];
  for (const p of profiles) {
    const rawEngine = p.capabilities?.engine;
    const engine = typeof rawEngine === "string" && rawEngine.trim().length > 0 ? rawEngine.trim() : null;
    engines.push({ profile: p.profile, engine });
  }

  let stationEngine: string | null = null;
  let stationEngineVerified = false;
  let stationEngineError: string | undefined;

  const nonNullEngines = engines.filter((e) => e.engine !== null);
  if (nonNullEngines.length > 0) {
    const distinct = new Set(engines.map((e) => e.engine));
    if (distinct.size === 1) {
      stationEngine = nonNullEngines[0]!.engine!;
      if (stationEngine !== "node") {
        const nodeFallback = spawned.find((s) => isNodeCommand(s.command));
        if (nodeFallback) {
          stationEngineVerified = false;
          stationEngineError = `engine=${stationEngine} but spawned ${nodeFallback.profile} command invokes node (${nodeFallback.command})`;
        } else if (spawned.length === 0) {
          stationEngineVerified = false;
          stationEngineError = `engine=${stationEngine} has no spawned stations recorded`;
        } else {
          stationEngineVerified = true;
        }
      } else {
        stationEngineVerified = spawned.length > 0;
      }
    } else {
      const detail = engines.map((e) => `${e.profile}=${e.engine ?? "<missing>"}`).join(", ");
      stationEngineError = `connected Station profiles disagree on capabilities.engine (${detail})`;
    }
  }

  const orderIndex = new Map<string, number>(EXECUTION_ORDER.map((m, idx) => [m, idx]));
  const profileMethodSets: Array<{ profile: string; methods: string[] }> = [];
  let declaredMethodsError: string | undefined;
  let anyProfileDeclared = false;

  for (const p of profiles) {
    if (!p.capabilities || !Object.prototype.hasOwnProperty.call(p.capabilities, "implemented_methods")) {
      continue;
    }
    anyProfileDeclared = true;
    const raw = p.capabilities.implemented_methods;
    if (!Array.isArray(raw)) {
      declaredMethodsError = `${p.profile} capabilities.implemented_methods must be an array`;
      continue;
    }
    const seen = new Set<string>();
    const normalized: string[] = [];
    for (const item of raw) {
      if (typeof item !== "string" || item.trim().length === 0) {
        declaredMethodsError = `${p.profile} capabilities.implemented_methods contains a non-string or empty entry`;
        continue;
      }
      const trimmed = item.trim();
      if (seen.has(trimmed)) {
        declaredMethodsError = `${p.profile} capabilities.implemented_methods contains duplicate method '${trimmed}'`;
        continue;
      }
      seen.add(trimmed);
      normalized.push(trimmed);
    }
    normalized.sort((a, b) => {
      const ia = orderIndex.get(a);
      const ib = orderIndex.get(b);
      if (ia !== undefined && ib !== undefined) return ia - ib;
      if (ia !== undefined) return -1;
      if (ib !== undefined) return 1;
      return a.localeCompare(b);
    });
    profileMethodSets.push({ profile: p.profile, methods: normalized });
  }

  let declaredMethods: string[] | undefined;
  if (anyProfileDeclared) {
    if (!declaredMethodsError && profileMethodSets.length !== profiles.length) {
      const missing = profiles
        .filter((p) => !profileMethodSets.some((entry) => entry.profile === p.profile))
        .map((p) => p.profile);
      declaredMethodsError = `profile(s) missing capabilities.implemented_methods: ${missing.join(", ")}`;
    }
    if (!declaredMethodsError && profileMethodSets.length > 1) {
      const first = profileMethodSets[0]!;
      for (const other of profileMethodSets.slice(1)) {
        if (
          other.methods.length !== first.methods.length ||
          other.methods.some((m, idx) => m !== first.methods[idx])
        ) {
          declaredMethodsError = `connected Station profiles disagree on capabilities.implemented_methods (${first.profile}=${first.methods.length}, ${other.profile}=${other.methods.length})`;
          break;
        }
      }
    }
    declaredMethods = profileMethodSets[0]?.methods ?? [];
  }

  return {
    station_engine: stationEngine,
    station_engine_verified: stationEngineVerified,
    ...(stationEngineError ? { station_engine_error: stationEngineError } : {}),
    ...(declaredMethods !== undefined ? { declared_methods: declaredMethods } : {}),
    ...(declaredMethodsError ? { declared_methods_error: declaredMethodsError } : {}),
  };
}

type Scoreboard = {
  schema_version: 1;
  baseline_commit: string;
  platform: NodeJS.Platform;
  arch: string;
  harness_pid: number;
  station_cmd: string;
  station_engine: string | null;
  station_engine_verified: boolean;
  station_engine_error?: string;
  declared_methods?: string[];
  declared_supported_count?: number;
  declared_runnable_count?: number;
  declared_methods_error?: string;
  spawned_stations: Array<{ profile: string; pid: number; command: string }>;
  protocol_checks: {
    out_of_process_verified: boolean;
    heartbeat_ok: boolean;
    auth_401_rejected: boolean;
    auth_rejection_status: number;
    auth_rejection_pathname: string;
    binary_frames_received: number;
    binary_frames_sent: number;
    text_frames_received: number;
    text_frames_sent: number;
    malformed_frames: number;
    protocol_errors: string[];
    unexpected_exits: string[];
    all_passed: boolean;
    failures: string[];
  };
  total: number;
  executed: number;
  passed: number;
  env_gated: number;
  unsupported: number;
  failed: number;
  skipped: number;
  contract_verified: number;
  passed_methods: string[];
  unsupported_methods: string[];
  failed_methods: string[];
  methods: MethodReport[];
};

async function main(): Promise<void> {
  const cli = parseCli(process.argv.slice(2));
  const manifest = JSON.parse(readFileSync(MANIFEST_PATH, "utf8")) as Manifest;
  validateManifestAndScenarios(manifest);

  // Strict `--only` validation before spawning any servers or child processes.
  if (cli.onlyRaw !== undefined) {
    const validMethods = new Set(manifest.methods.map((m) => m.method));
    if (!cli.only || cli.only.size === 0) {
      throw new Error(`--only matched 0 methods (raw=${JSON.stringify(cli.onlyRaw)})`);
    }
    const unknown = [...cli.only].filter((name) => !validMethods.has(name));
    if (unknown.length > 0) {
      throw new Error(`--only contains unknown method(s): ${unknown.join(", ")}`);
    }
  }

  const logLines: string[] = [];
  let logSeq = 0;
  const formatLine = (msg: string) => `[#${String(++logSeq).padStart(4, "0")}] ${msg}`;
  const log = (msg: string) => {
    const line = formatLine(msg);
    logLines.push(line);
    console.log(line);
  };
  const recordChildLog = (msg: string) => {
    const line = formatLine(msg);
    logLines.push(line);
    if (msg.startsWith("[cleanup]")) console.log(line);
  };

  const workRoot = mkdtempSync(join(tmpdir(), "comma-station-bb-root-"));
  const rootDir = join(workRoot, "workspace");
  const workloadStateRoot = join(workRoot, "workload-state");
  mkdirSync(rootDir, { recursive: true });
  mkdirSync(workloadStateRoot, { recursive: true, mode: 0o700 });

  const { largeBytes, artifactPath, artifactBytes } = createWorkspaceFixtures(rootDir);
  const archiveImportOp = "bb-import-receipt-1";
  createArchiveImportReceipt(workloadStateRoot, archiveImportOp);

  const desktopToken = "tok_desk_blackbox_00000001";
  const workloadToken = "tok_wl_blackbox_00000002";
  const scopedToken = "tok_ro_blackbox_00000003";
  const mainMcpToken = "tok_mcp_blackbox_00000004";

  const needed = requiredProfilesForMethods(cli.only);
  const salixDesktop = needed.desktop ? new FakeSalixServer({ token: desktopToken, profile: "desktop_instance" }) : null;
  const salixWorkload = needed.workload
    ? new FakeSalixServer({ token: workloadToken, profile: "workload", workload: true })
    : null;
  const salixScoped = needed.scoped ? new FakeSalixServer({ token: scopedToken, profile: "scoped_readonly" }) : null;
  const salixAuthReject = needed.authReject
    ? new FakeSalixServer({ token: "expected-other-token", profile: "auth_rejected", rejectWith401: true })
    : null;

  const httpFixture = await startHttpFixture();
  const udpFixture = await startUdpFixture();
  const tcpFixture = await startTcpFixture();
  const mainMcp = await startFakeMainMcp(mainMcpToken);
  const meetNative = await startFakeMeetNative();

  const launched: LaunchedStation[] = [];
  const unexpectedExits: string[] = [];

  try {
    const [urlDesktop, urlWorkload, urlScoped, urlAuthReject] = await Promise.all([
      salixDesktop ? salixDesktop.start() : Promise.resolve(""),
      salixWorkload ? salixWorkload.start() : Promise.resolve(""),
      salixScoped ? salixScoped.start() : Promise.resolve(""),
      salixAuthReject ? salixAuthReject.start() : Promise.resolve(""),
    ]);
    log(
      `Fake Salix servers ready: ${[
        urlDesktop ? `desktop=${urlDesktop}` : null,
        urlWorkload ? `workload=${urlWorkload}` : null,
        urlScoped ? `scoped=${urlScoped}` : null,
        urlAuthReject ? `authReject=${urlAuthReject}` : null,
      ]
        .filter(Boolean)
        .join(" ")}`,
    );

    const lfiDesktop = createLocalFileIndexFixture(join(workRoot, "lfi-desktop"), "usr_blackbox_lin");
    const lfiScoped = createLocalFileIndexFixture(join(workRoot, "lfi-scoped"), "usr_blackbox_lin");

    let desktopStation: LaunchedStation | null = null;
    if (salixDesktop) {
      desktopStation = launchStation({
        profile: "desktop_instance",
        serverUrl: urlDesktop,
        token: desktopToken,
        stationCmd: cli.stationCmd,
        rootDir,
        localFileIndexRoot: lfiDesktop.root,
        meetUrl: meetNative.url,
        clientControlUrl: mainMcp.url,
        clientControlToken: mainMcpToken,
        keepTmp: cli.keepTmp,
        onLog: recordChildLog,
      });
      launched.push(desktopStation);
      attachStationExitWatcher(desktopStation, salixDesktop, unexpectedExits);
    }

    let workloadStation: LaunchedStation | null = null;
    if (salixWorkload) {
      workloadStation = launchStation({
        profile: "workload",
        serverUrl: urlWorkload,
        token: workloadToken,
        stationCmd: cli.stationCmd,
        rootDir,
        stateRoot: workloadStateRoot,
        keepTmp: cli.keepTmp,
        onLog: recordChildLog,
      });
      launched.push(workloadStation);
      attachStationExitWatcher(workloadStation, salixWorkload, unexpectedExits);
    }

    let scopedStation: LaunchedStation | null = null;
    if (salixScoped) {
      scopedStation = launchStation({
        profile: "scoped_readonly",
        serverUrl: urlScoped,
        token: scopedToken,
        stationCmd: cli.stationCmd,
        rootDir,
        localFileIndexRoot: lfiScoped.root,
        keepTmp: cli.keepTmp,
        onLog: recordChildLog,
      });
      launched.push(scopedStation);
      attachStationExitWatcher(scopedStation, salixScoped, unexpectedExits);
    }

    let authRejectStation: LaunchedStation | null = null;
    if (salixAuthReject) {
      authRejectStation = launchStation({
        profile: "auth_rejected",
        serverUrl: urlAuthReject,
        token: "wrong-token",
        stationCmd: cli.stationCmd,
        rootDir,
        keepTmp: cli.keepTmp,
        onLog: recordChildLog,
      });
      launched.push(authRejectStation);
      attachStationExitWatcher(authRejectStation, salixAuthReject, unexpectedExits, {
        allowExitAfterAuthRejection: true,
      });
    }

    log(
      `Spawned out-of-process Stations (harness pid=${process.pid}): ${launched.map((s) => `${s.profile}=${s.pid}`).join(", ")}`,
    );

    const [desktopConn, workloadConn, scopedConn, rejected] = await Promise.all([
      salixDesktop ? salixDesktop.waitForConnection() : Promise.resolve<FakeSalixConnection | null>(null),
      salixWorkload ? salixWorkload.waitForConnection() : Promise.resolve<FakeSalixConnection | null>(null),
      salixScoped ? salixScoped.waitForConnection() : Promise.resolve<FakeSalixConnection | null>(null),
      salixAuthReject ? salixAuthReject.waitForRejection() : Promise.resolve<RejectedRequest | null>(null),
    ]);

    const [deskMeta, wlMeta, scMeta] = await Promise.all([
      desktopConn ? desktopConn.waitForMetadata() : Promise.resolve(null),
      workloadConn ? workloadConn.waitForMetadata() : Promise.resolve(null),
      scopedConn ? scopedConn.waitForMetadata() : Promise.resolve(null),
    ]);
    log(
      `Handshake complete: ${[
        deskMeta ? `desktop(caps=${Object.keys(deskMeta.capabilities ?? {}).length})` : null,
        wlMeta ? `workload(caps=${Object.keys(wlMeta.capabilities ?? {}).length})` : null,
        scMeta ? `scoped(scope=${String(scMeta.capabilities?.scope ?? "")})` : null,
        rejected ? `authReject=${rejected.status} ${rejected.pathname}` : null,
      ]
        .filter(Boolean)
        .join(", ")}`,
    );

    let heartbeatOk = true;
    try {
      if (desktopConn) await desktopConn.heartbeat();
      if (workloadConn) await workloadConn.heartbeat();
      log("Heartbeat roundtrip verified on active Station connection(s).");
    } catch (err) {
      heartbeatOk = false;
      log(`Heartbeat check failed: ${err instanceof Error ? err.message : String(err)}`);
    }

    // Auth-rejected station is done; stop it promptly.
    if (authRejectStation) {
      await authRejectStation.stop();
    }

    const unavailableConn = (profile: string): FakeSalixConnection =>
      new Proxy({} as FakeSalixConnection, {
        get() {
          throw new Error(`profile '${profile}' was not spawned for this --only subset`);
        },
      });

    const specByMethod = new Map(manifest.methods.map((m) => [m.method, m]));
    const ctx: ScenarioContext = {
      processEcho: cli.processEcho,
      desktop: desktopConn ?? unavailableConn("desktop_instance"),
      workload: workloadConn ?? unavailableConn("workload"),
      scoped: scopedConn ?? unavailableConn("scoped_readonly"),
      desktopCapabilities: (deskMeta?.capabilities ?? {}) as Record<string, unknown>,
      stationProgram: desktopStation?.program ?? "",
      rootDir,
      largeBytes,
      artifactPath,
      artifactBytes,
      httpFixture,
      udpFixture,
      tcpFixture,
      mainMcp,
      meetNative,
      lfiDesktop,
      lfiScoped,
      archiveImportOp,
      shared: {
        processName: "bb-echo-proc",
        stationIdentityId: "",
        quiesceToken: "bb-quiesce-token-1",
        meetingId: "bb-meeting-1",
        meetingToken: "mtok_blackbox_00000005",
        taskId: "bb-task-1",
        taskSession: "",
      },
    };

    const allConns = [desktopConn, workloadConn, scopedConn].filter(
      (c): c is FakeSalixConnection => c !== null,
    );

    const reports: MethodReport[] = [];
    let methodSeq = 0;
    for (const methodName of EXECUTION_ORDER) {
      const seq = ++methodSeq;
      const spec = specByMethod.get(methodName)!;
      if (cli.only && !cli.only.has(methodName)) {
        reports.push({
          method: methodName,
          group: spec.group,
          workload_only: spec.workload_only,
          binary_frames: spec.binary_frames,
          status: "skipped",
          executed: false,
          contract_verified: false,
          seq,
          checks: [],
        });
        continue;
      }

      const rpcStarts = allConns.map((c) => c.rpcLog.length);
      const protoErrStarts = allConns.map((c) => c.protocolErrors.length);
      const unexpectedExitStart = unexpectedExits.length;
      let report: MethodReport;
      try {
        const outcome = await SCENARIOS[methodName]!(ctx, spec);
        const scenarioRpcs = allConns.flatMap((c, idx) => c.rpcLog.slice(rpcStarts[idx]!));
        const newProtocolErrors = [
          ...allConns.flatMap((c, idx) => c.protocolErrors.slice(protoErrStarts[idx]!)),
          ...unexpectedExits.slice(unexpectedExitStart),
        ];
        const classified = classifyMethodOutcome({
          methodName,
          outcomeStatus: outcome.status,
          outcomeError: outcome.error,
          checks: outcome.checks,
          scenarioRpcs,
          newProtocolErrors,
        });
        if (classified.status === "unsupported") {
          report = {
            method: methodName,
            group: spec.group,
            workload_only: spec.workload_only,
            binary_frames: spec.binary_frames,
            status: "unsupported",
            executed: true,
            contract_verified: false,
            seq,
            checks: outcome.checks,
            unsupported_reason: classified.unsupportedReason,
          };
        } else {
          report = {
            method: methodName,
            group: spec.group,
            workload_only: spec.workload_only,
            binary_frames: spec.binary_frames,
            status: classified.status,
            executed: true,
            contract_verified: classified.contractVerified,
            seq,
            checks: outcome.checks,
            ...(outcome.env_gate_reason ? { env_gate_reason: outcome.env_gate_reason } : {}),
            ...(classified.status === "failed" && classified.error ? { error: classified.error } : {}),
          };
        }
      } catch (err) {
        report = {
          method: methodName,
          group: spec.group,
          workload_only: spec.workload_only,
          binary_frames: spec.binary_frames,
          status: "failed",
          executed: true,
          contract_verified: false,
          seq,
          checks: [],
          error: err instanceof Error ? err.message : String(err),
        };
      }
      reports.push(report);
      const tag = report.status.toUpperCase().padEnd(11);
      log(
        `[${tag}] ${report.method.padEnd(24)} (seq=${String(report.seq).padStart(2, "0")}) checks=${report.checks.filter((c) => c.ok).length}/${report.checks.length}${report.error ? ` ERROR=${report.error}` : report.unsupported_reason ? ` UNSUPPORTED=${report.unsupported_reason}` : report.env_gate_reason ? ` GATE=${report.env_gate_reason}` : ""}`,
      );
    }

    const binRx = allConns.reduce((sum, c) => sum + c.binaryFramesReceived, 0);
    const binTx = allConns.reduce((sum, c) => sum + c.binaryFramesSent, 0);
    const txtRx = allConns.reduce((sum, c) => sum + c.textFramesReceived, 0);
    const txtTx = allConns.reduce((sum, c) => sum + c.textFramesSent, 0);
    const malformedFrames = allConns.reduce((sum, c) => sum + c.malformedFramesReceived, 0);
    const protocolErrors = collectProtocolErrors(allConns, unexpectedExits);

    const outOfProcessVerified = launched.length > 0 && launched.every((s) => s.pid > 0 && s.pid !== process.pid);
    const auth401Rejected = rejected ? rejected.status === 401 && rejected.pathname === "/v1/connect" : false;
    const requireAuthReject = needed.authReject;
    const hasSupportedBinaryRxMethod = reports.some(
      (r) =>
        r.binary_frames &&
        r.executed &&
        r.status !== "unsupported" &&
        r.method !== "write_stream",
    );
    const hasSupportedBinaryTxMethod = reports.some(
      (r) =>
        r.binary_frames &&
        r.executed &&
        r.status !== "unsupported" &&
        (r.method === "write_stream" || r.method === "lan_tcp_dial"),
    );
    const requireBinaryRx = !cli.only && (!cli.allowUnsupported || hasSupportedBinaryRxMethod);
    const requireBinaryTx = !cli.only && (!cli.allowUnsupported || hasSupportedBinaryTxMethod);

    const protoEval = evaluateProtocolChecks({
      outOfProcessVerified,
      heartbeatOk,
      requireAuthReject,
      auth401Rejected,
      rejected,
      malformedFrames,
      protocolErrors,
      unexpectedExits,
      requireBinaryRx,
      requireBinaryTx,
      binRx,
      binTx,
    });
    const protocolFailures = protoEval.failures;

    const passedMethods = reports.filter((r) => r.status === "passed").map((r) => r.method);
    const unsupportedMethods = reports.filter((r) => r.status === "unsupported").map((r) => r.method);
    const failedMethods = reports.filter((r) => r.status === "failed").map((r) => r.method);
    const passed = passedMethods.length;
    const envGated = reports.filter((r) => r.status === "env_gated").length;
    const unsupported = unsupportedMethods.length;
    const failed = failedMethods.length;
    const skipped = reports.filter((r) => r.status === "skipped").length;
    const executed = reports.filter((r) => r.executed).length;
    const contractVerified = reports.filter((r) => r.contract_verified).length;

    const connectedProfiles: StationMetadataSnapshot[] = [];
    if (deskMeta) {
      connectedProfiles.push({
        profile: "desktop_instance",
        capabilities: (deskMeta.capabilities ?? {}) as Record<string, unknown>,
      });
    }
    if (wlMeta) {
      connectedProfiles.push({
        profile: "workload",
        capabilities: (wlMeta.capabilities ?? {}) as Record<string, unknown>,
      });
    }
    if (scMeta) {
      connectedProfiles.push({
        profile: "scoped_readonly",
        capabilities: (scMeta.capabilities ?? {}) as Record<string, unknown>,
      });
    }
    const spawnedStations = launched.map((s) => ({ profile: s.profile, pid: s.pid, command: s.commandDisplay }));
    const declaredMeta = extractDeclaredMetadata(connectedProfiles, spawnedStations);
    const reportByMethod = new Map(reports.map((r) => [r.method, r]));
    const declaredSupportedCount = declaredMeta.declared_methods?.length;
    const declaredRunnableCount = declaredMeta.declared_methods
      ? declaredMeta.declared_methods.filter((m) => reportByMethod.get(m)?.status !== "env_gated").length
      : undefined;

    const scoreboard: Scoreboard = {
      schema_version: 1,
      baseline_commit: manifest.baseline_commit,
      platform: process.platform,
      arch: process.arch,
      harness_pid: process.pid,
      station_cmd: cli.stationCmd ?? `${process.execPath} ${DEFAULT_STATION_MAIN}`,
      station_engine: declaredMeta.station_engine,
      station_engine_verified: declaredMeta.station_engine_verified,
      ...(declaredMeta.station_engine_error ? { station_engine_error: declaredMeta.station_engine_error } : {}),
      ...(declaredMeta.declared_methods !== undefined
        ? {
            declared_methods: declaredMeta.declared_methods,
            declared_supported_count: declaredSupportedCount,
            declared_runnable_count: declaredRunnableCount,
          }
        : {}),
      ...(declaredMeta.declared_methods_error ? { declared_methods_error: declaredMeta.declared_methods_error } : {}),
      spawned_stations: spawnedStations,
      protocol_checks: {
        out_of_process_verified: outOfProcessVerified,
        heartbeat_ok: heartbeatOk,
        auth_401_rejected: auth401Rejected,
        auth_rejection_status: rejected?.status ?? 0,
        auth_rejection_pathname: rejected?.pathname ?? "",
        binary_frames_received: binRx,
        binary_frames_sent: binTx,
        text_frames_received: txtRx,
        text_frames_sent: txtTx,
        malformed_frames: malformedFrames,
        protocol_errors: protocolErrors,
        unexpected_exits: unexpectedExits,
        all_passed: protoEval.all_passed,
        failures: protocolFailures,
      },
      total: manifest.total_methods,
      executed,
      passed,
      env_gated: envGated,
      unsupported,
      failed,
      skipped,
      contract_verified: contractVerified,
      passed_methods: passedMethods,
      unsupported_methods: unsupportedMethods,
      failed_methods: failedMethods,
      methods: reports,
    };

    const declaredLog =
      scoreboard.declared_supported_count !== undefined
        ? ` declared=${scoreboard.declared_supported_count}(runnable=${scoreboard.declared_runnable_count})`
        : "";
    log(
      `SCOREBOARD: engine=${scoreboard.station_engine ?? "unknown"}(verified=${scoreboard.station_engine_verified})${declaredLog} total=${scoreboard.total} executed=${scoreboard.executed} passed=${scoreboard.passed} env_gated=${scoreboard.env_gated} unsupported=${scoreboard.unsupported} failed=${scoreboard.failed} contract_verified=${scoreboard.contract_verified}/${scoreboard.total} binary_frames_rx=${binRx} binary_frames_tx=${binTx} protocol_ok=${scoreboard.protocol_checks.all_passed}`,
    );
    log(`PASSED_METHODS (${passedMethods.length}/${scoreboard.total}): ${passedMethods.join(", ") || "<none>"}`);
    if (protocolFailures.length > 0) {
      log(`PROTOCOL_FAILURES: ${protocolFailures.join(" | ")}`);
    }

    if (cli.outPath) {
      mkdirSync(dirname(cli.outPath), { recursive: true });
      writeFileSync(cli.outPath, `${JSON.stringify(scoreboard, null, 2)}\n`, "utf8");
      log(`Wrote scoreboard JSON to ${cli.outPath}`);
    }

    if (
      failed > 0 ||
      executed === 0 ||
      !scoreboard.protocol_checks.all_passed ||
      (!cli.allowUnsupported && unsupported > 0) ||
      (cli.minPassed !== undefined && passed < cli.minPassed)
    ) {
      process.exitCode = 1;
    }
  } finally {
    salixDesktop?.markExpectedClose();
    salixWorkload?.markExpectedClose();
    salixScoped?.markExpectedClose();
    salixAuthReject?.markExpectedClose();
    await Promise.all(launched.map((s) => s.stop().catch(() => {})));
    await Promise.all([
      salixDesktop?.close().catch(() => {}),
      salixWorkload?.close().catch(() => {}),
      salixScoped?.close().catch(() => {}),
      salixAuthReject?.close().catch(() => {}),
      httpFixture.close().catch(() => {}),
      udpFixture.close().catch(() => {}),
      tcpFixture.close().catch(() => {}),
      mainMcp.close().catch(() => {}),
      meetNative.close().catch(() => {}),
    ]);
    if (!cli.keepTmp) {
      rmSync(workRoot, { recursive: true, force: true, maxRetries: 5 });
    }
    if (cli.logPath) {
      mkdirSync(dirname(cli.logPath), { recursive: true });
      writeFileSync(cli.logPath, `${logLines.join("\n")}\n`, "utf8");
    }
  }
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main().catch((err) => {
    console.error(`ERROR: ${err instanceof Error ? err.message : String(err)}`);
    process.exitCode = 1;
  });
}
