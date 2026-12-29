// CI gate verifier for the 57-method Station black-box scoreboard JSON.
// Usage:
//   node systems/station/test/blackbox/verify-scoreboard.ts <scoreboard.json> [--min-passed <N|auto>] [--allow-unsupported] [--match-declared] [--expect-engine <engine>]
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";

export type ScoreboardVerificationOptions = {
  minPassed?: number;
  expectedTotal?: number;
  allowUnsupported?: boolean;
  matchDeclared?: boolean;
  expectEngine?: string;
};

export type ScoreboardVerificationResult = {
  ok: boolean;
  errors: string[];
  summary: {
    schema_version: unknown;
    station_engine: unknown;
    station_engine_verified: unknown;
    total: unknown;
    executed: unknown;
    passed: unknown;
    env_gated: unknown;
    unsupported: unknown;
    failed: unknown;
    contract_verified: unknown;
    declared_supported_count: unknown;
    declared_runnable_count: unknown;
    declared_methods: string[];
    passed_methods: string[];
    env_gated_methods: string[];
    unsupported_methods: string[];
    failed_methods: string[];
  };
};

function isRecord(value: unknown): value is Record<string, unknown> {
  return Boolean(value) && typeof value === "object" && !Array.isArray(value);
}

function sameStringList(a: unknown, expected: string[]): boolean {
  if (!Array.isArray(a) || a.length !== expected.length) return false;
  return a.every((v, i) => v === expected[i]);
}

/**
 * Extracts the executable basename from a command string (respecting quotes and
 * both `/` and `\` path separators) and returns true when it invokes Node.
 */
export function isNodeCommand(command: unknown): boolean {
  if (typeof command !== "string") return false;
  const trimmed = command.trim();
  if (!trimmed) return false;
  const isNodeBase = (rawPath: string): boolean => {
    const base = (rawPath.split(/[\\/]/).pop() ?? "").toLowerCase();
    return base === "node" || base === "node.exe" || base === "node.cmd";
  };
  const firstChar = trimmed[0];
  if (firstChar === '"' || firstChar === "'") {
    const endQuote = trimmed.indexOf(firstChar, 1);
    const quoted = endQuote > 1 ? trimmed.slice(1, endQuote) : trimmed.slice(1);
    return isNodeBase(quoted);
  }
  const firstToken = trimmed.split(/\s+/, 1)[0] ?? "";
  if (isNodeBase(firstToken)) return true;
  // Unquoted Windows executable path containing spaces (e.g. `C:\Program Files\nodejs\node.exe ...`):
  // match only the leading `.exe`/`.cmd` executable before any CLI flag.
  const beforeFlags = trimmed.split(/\s+-/, 1)[0] ?? trimmed;
  const winExeMatch = /^([A-Za-z]:[\\/][^"'\r\n]*?\.(?:exe|cmd))(?=\s|$)/i.exec(beforeFlags);
  if (winExeMatch && isNodeBase(winExeMatch[1]!)) return true;
  return false;
}

/**
 * Matches only the fixed known wire unimplemented errors bound to the exact
 * target method:
 *   - `"<method>: method not implemented in Pion station"` (`stat_method.pion:431`)
 *   - `"<method>: method not implemented"` (test stubs)
 * Strictly disallows arbitrary suffixes (e.g. `"in storage adapter: request timed out"`),
 * disconnect/transport errors, or other methods' errors.
 */
export function isExactMethodNotImplementedError(method: string, error: unknown): boolean {
  if (typeof error !== "string") return false;
  const trimmedMethod = method.trim();
  if (trimmedMethod.length === 0) return false;
  const trimmed = error.trim();
  return (
    trimmed === `${trimmedMethod}: method not implemented in Pion station` ||
    trimmed === `${trimmedMethod}: method not implemented`
  );
}

/**
 * Matches only the exact `local_file_read` scope-gate refusal shared by Node
 * (`systems/station/src/connector/connector.ts:674,743`) and Pion
 * (`systems/station/pion/packages/host_connects/src/scope_gate.pion:98`,
 * `stat_method.pion:314`):
 *   - `` `${method}: method "${method}" is not permitted for a local_file_read station` ``
 *   - `` `method "${method}" is not permitted for a local_file_read station` ``
 * Rejects wrong method names, extra suffixes, or incidental timeouts mentioning `local_file_read`.
 */
export function isExactScopedReadOnlyRefusalError(method: string, error: unknown): boolean {
  if (typeof error !== "string") return false;
  const trimmedMethod = method.trim();
  if (trimmedMethod.length === 0) return false;
  const trimmed = error.trim();
  const bare = `method "${trimmedMethod}" is not permitted for a local_file_read station`;
  return trimmed === `${trimmedMethod}: ${bare}` || trimmed === bare;
}

export function verifyScoreboard(
  raw: unknown,
  options: ScoreboardVerificationOptions = {},
): ScoreboardVerificationResult {
  const matchDeclared = options.matchDeclared ?? false;
  const minPassed = options.minPassed ?? (matchDeclared ? 0 : 40);
  const expectedTotal = options.expectedTotal ?? 57;
  const allowUnsupported = options.allowUnsupported ?? false;
  const expectEngine = options.expectEngine?.trim() || undefined;
  const errors: string[] = [];

  if (!isRecord(raw)) {
    return {
      ok: false,
      errors: ["scoreboard JSON root must be an object"],
      summary: {
        schema_version: undefined,
        station_engine: undefined,
        station_engine_verified: undefined,
        total: undefined,
        executed: undefined,
        passed: undefined,
        env_gated: undefined,
        unsupported: undefined,
        failed: undefined,
        contract_verified: undefined,
        declared_supported_count: undefined,
        declared_runnable_count: undefined,
        declared_methods: [],
        passed_methods: [],
        env_gated_methods: [],
        unsupported_methods: [],
        failed_methods: [],
      },
    };
  }

  if (raw.schema_version !== 1) {
    errors.push(`schema_version must be 1 (got ${JSON.stringify(raw.schema_version)})`);
  }
  if (raw.total !== expectedTotal) {
    errors.push(`total must be ${expectedTotal} (got ${JSON.stringify(raw.total)})`);
  }
  if (raw.executed !== expectedTotal) {
    errors.push(`executed must be ${expectedTotal} (got ${JSON.stringify(raw.executed)})`);
  }
  if (raw.failed !== 0) {
    errors.push(`failed must be 0 (got ${JSON.stringify(raw.failed)})`);
  }
  if (raw.skipped !== 0) {
    errors.push(`skipped must be 0 (got ${JSON.stringify(raw.skipped)})`);
  }
  if (typeof raw.passed !== "number" || !Number.isInteger(raw.passed) || raw.passed < minPassed) {
    errors.push(`passed must be an integer >= ${minPassed} (got ${JSON.stringify(raw.passed)})`);
  }

  const rawUnsupported = raw.unsupported === undefined ? 0 : raw.unsupported;
  if (typeof rawUnsupported !== "number" || !Number.isInteger(rawUnsupported) || rawUnsupported < 0) {
    errors.push(`unsupported must be a non-negative integer (got ${JSON.stringify(raw.unsupported)})`);
  } else if (!allowUnsupported && rawUnsupported !== 0) {
    errors.push(`unsupported must be 0 (got ${JSON.stringify(raw.unsupported)})`);
  }

  const methods = Array.isArray(raw.methods) ? raw.methods : null;
  const passedMethods: string[] = [];
  const envGatedMethods: string[] = [];
  const unsupportedMethods: string[] = [];
  const failedMethods: string[] = [];
  const declaredMethodsSummary: string[] = [];
  const methodByName = new Map<string, Record<string, unknown>>();
  let actualPassedCount = 0;
  let requireBinaryRx = !allowUnsupported;
  let requireBinaryTx = !allowUnsupported;

  if (!methods) {
    errors.push("methods must be an array");
  } else {
    if (methods.length !== expectedTotal) {
      errors.push(`methods.length must be ${expectedTotal} (got ${methods.length})`);
    }
    const seenMethods = new Set<string>();
    const duplicateMethods: string[] = [];
    let actualExecuted = 0;
    let actualPassed = 0;
    let actualEnvGated = 0;
    let actualUnsupported = 0;
    let actualFailed = 0;
    let actualContractVerified = 0;
    for (const entry of methods) {
      if (!isRecord(entry)) {
        errors.push("methods contains a non-object entry");
        continue;
      }
      const rawName = typeof entry.method === "string" ? entry.method.trim() : "";
      if (!rawName) {
        errors.push("methods contains an entry with missing or empty method name");
      } else if (seenMethods.has(rawName)) {
        duplicateMethods.push(rawName);
      } else {
        seenMethods.add(rawName);
        methodByName.set(rawName, entry);
      }
      const name = rawName || "<unknown>";
      if (entry.executed === true) actualExecuted++;
      if (entry.contract_verified === true) actualContractVerified++;
      if (entry.binary_frames === true && entry.executed === true && entry.status !== "unsupported") {
        if (name !== "write_stream") {
          requireBinaryRx = true;
        }
        if (name === "write_stream" || name === "lan_tcp_dial") {
          requireBinaryTx = true;
        }
      }

      if (entry.status === "passed") {
        actualPassed++;
        passedMethods.push(name);
      } else if (entry.status === "env_gated") {
        actualEnvGated++;
        envGatedMethods.push(name);
      } else if (entry.status === "unsupported") {
        actualUnsupported++;
        unsupportedMethods.push(name);
        if (!allowUnsupported) {
          errors.push(`method ${name} is unsupported (disallowed in strict mode)`);
        } else {
          if (entry.contract_verified !== false) {
            errors.push(`unsupported method ${name} must have contract_verified=false`);
          }
          if (!isExactMethodNotImplementedError(name, entry.unsupported_reason)) {
            errors.push(
              `unsupported method ${name} must include an exact "${name}: method not implemented..." unsupported_reason (got ${JSON.stringify(entry.unsupported_reason)})`,
            );
          }
        }
        continue;
      } else if (entry.status === "failed") {
        actualFailed++;
        failedMethods.push(name);
      }

      if (!Array.isArray(entry.checks) || entry.checks.length === 0) {
        errors.push(`method ${name} must include a non-empty checks array`);
      } else {
        for (const item of entry.checks) {
          if (!isRecord(item) || item.ok !== true) {
            const checkName = isRecord(item) && typeof item.name === "string" ? item.name : "<unnamed>";
            errors.push(`method ${name} has failing check ${checkName}`);
          }
        }
      }
    }
    if (duplicateMethods.length > 0) {
      errors.push(`methods contains duplicate method name(s): ${duplicateMethods.join(", ")}`);
    }
    if (seenMethods.size !== expectedTotal) {
      errors.push(`unique method count must be ${expectedTotal} (got ${seenMethods.size})`);
    }
    if (actualExecuted !== raw.executed) {
      errors.push(`methods executed count (${actualExecuted}) disagrees with scoreboard.executed (${JSON.stringify(raw.executed)})`);
    }
    if (actualPassed !== raw.passed) {
      errors.push(`methods passed count (${actualPassed}) disagrees with scoreboard.passed (${JSON.stringify(raw.passed)})`);
    }
    actualPassedCount = actualPassed;
    if (actualEnvGated !== raw.env_gated) {
      errors.push(`methods env_gated count (${actualEnvGated}) disagrees with scoreboard.env_gated (${JSON.stringify(raw.env_gated)})`);
    }
    if (actualUnsupported !== rawUnsupported) {
      errors.push(`methods unsupported count (${actualUnsupported}) disagrees with scoreboard.unsupported (${JSON.stringify(raw.unsupported)})`);
    }
    if (allowUnsupported) {
      if (actualPassed + actualEnvGated + actualUnsupported !== expectedTotal) {
        errors.push(
          `methods passed (${actualPassed}) + env_gated (${actualEnvGated}) + unsupported (${actualUnsupported}) must equal ${expectedTotal} (got ${actualPassed + actualEnvGated + actualUnsupported})`,
        );
      }
    } else if (actualPassed + actualEnvGated !== expectedTotal) {
      errors.push(
        `methods passed (${actualPassed}) + env_gated (${actualEnvGated}) must equal ${expectedTotal} (got ${actualPassed + actualEnvGated})`,
      );
    }
    const expectedContractVerified = allowUnsupported ? actualPassed + actualEnvGated : expectedTotal;
    if (
      typeof raw.contract_verified !== "number" ||
      !Number.isInteger(raw.contract_verified) ||
      raw.contract_verified !== expectedContractVerified
    ) {
      errors.push(`contract_verified must be an integer equal to ${expectedContractVerified} (got ${JSON.stringify(raw.contract_verified)})`);
    }
    if (actualContractVerified !== raw.contract_verified) {
      errors.push(
        `methods contract_verified count (${actualContractVerified}) disagrees with scoreboard.contract_verified (${JSON.stringify(raw.contract_verified)})`,
      );
    }
    if (actualContractVerified !== expectedContractVerified) {
      errors.push(`methods contract_verified count must be ${expectedContractVerified} (got ${actualContractVerified})`);
    }
    if (actualFailed !== 0) {
      errors.push(`methods contains ${actualFailed} failed entry/entries: ${failedMethods.join(", ")}`);
    }
    if (raw.passed_methods !== undefined && !sameStringList(raw.passed_methods, passedMethods)) {
      errors.push("passed_methods disagrees with methods status==='passed'");
    }
    if (raw.unsupported_methods !== undefined && !sameStringList(raw.unsupported_methods, unsupportedMethods)) {
      errors.push("unsupported_methods disagrees with methods status==='unsupported'");
    }
    if (raw.failed_methods !== undefined && !sameStringList(raw.failed_methods, failedMethods)) {
      errors.push("failed_methods disagrees with methods status==='failed'");
    }
  }

  if (typeof raw.declared_methods_error === "string" && raw.declared_methods_error.trim().length > 0) {
    errors.push(`declared_methods_error: ${raw.declared_methods_error}`);
  }
  if (Array.isArray(raw.declared_methods)) {
    for (const item of raw.declared_methods) {
      if (typeof item === "string" && item.trim().length > 0) {
        declaredMethodsSummary.push(item.trim());
      }
    }
  }

  if (matchDeclared) {
    if (!Array.isArray(raw.declared_methods) || raw.declared_methods.length === 0) {
      errors.push("declared_methods must be a non-empty array when --match-declared is enabled");
    } else {
      const seenDeclared = new Set<string>();
      const validDeclared: string[] = [];
      for (const item of raw.declared_methods) {
        if (typeof item !== "string" || item.trim().length === 0) {
          errors.push(`declared_methods contains invalid entry ${JSON.stringify(item)}`);
          continue;
        }
        const name = item.trim();
        if (seenDeclared.has(name)) {
          errors.push(`declared_methods contains duplicate method ${name}`);
          continue;
        }
        seenDeclared.add(name);
        validDeclared.push(name);
      }

      if (
        typeof raw.declared_supported_count !== "number" ||
        !Number.isInteger(raw.declared_supported_count) ||
        raw.declared_supported_count !== validDeclared.length
      ) {
        errors.push(
          `declared_supported_count must equal declared_methods.length (${validDeclared.length}, got ${JSON.stringify(raw.declared_supported_count)})`,
        );
      }

      let actualDeclaredRunnable = 0;
      for (const name of validDeclared) {
        const entry = methodByName.get(name);
        if (!entry) {
          errors.push(`declared method ${name} is missing from scoreboard.methods`);
          continue;
        }
        if (entry.status === "passed") {
          actualDeclaredRunnable++;
        } else if (entry.status === "env_gated") {
          const reason = typeof entry.env_gate_reason === "string" ? entry.env_gate_reason.trim() : "";
          if (entry.contract_verified !== true || reason.length === 0) {
            errors.push(
              `declared env_gated method ${name} must have contract_verified=true and a non-empty env_gate_reason`,
            );
          }
        } else {
          actualDeclaredRunnable++;
          errors.push(
            `declared method ${name} regressed to status=${JSON.stringify(entry.status)} (must be passed or contract-verified env_gated)`,
          );
        }
      }

      if (
        typeof raw.declared_runnable_count !== "number" ||
        !Number.isInteger(raw.declared_runnable_count) ||
        raw.declared_runnable_count !== actualDeclaredRunnable
      ) {
        errors.push(
          `declared_runnable_count must equal non-env_gated declared method count (${actualDeclaredRunnable}, got ${JSON.stringify(raw.declared_runnable_count)})`,
        );
      }
      if (actualDeclaredRunnable < minPassed) {
        errors.push(
          `declared_runnable_count (${actualDeclaredRunnable}) must be >= min_passed (${minPassed})`,
        );
      }
      if (actualPassedCount < actualDeclaredRunnable) {
        errors.push(
          `passed (${actualPassedCount}) must be >= declared_runnable_count (${actualDeclaredRunnable})`,
        );
      }
      for (const [name, entry] of methodByName.entries()) {
        if ((entry.status === "passed" || entry.status === "env_gated") && !seenDeclared.has(name)) {
          errors.push(
            `method ${name} has status=${JSON.stringify(entry.status)} but is missing from declared_methods`,
          );
        }
      }
    }
  }

  if (expectEngine) {
    if (typeof raw.station_engine_error === "string" && raw.station_engine_error.trim().length > 0) {
      errors.push(`station_engine_error: ${raw.station_engine_error}`);
    }
    if (raw.station_engine !== expectEngine) {
      errors.push(
        `station_engine must be ${JSON.stringify(expectEngine)} (got ${JSON.stringify(raw.station_engine)})`,
      );
    }
    if (raw.station_engine_verified !== true) {
      errors.push(
        `station_engine_verified must be true for --expect-engine ${expectEngine} (got ${JSON.stringify(raw.station_engine_verified)})`,
      );
    }
    const spawned = Array.isArray(raw.spawned_stations) ? raw.spawned_stations : null;
    if (!spawned || spawned.length === 0) {
      errors.push(`spawned_stations must be non-empty when --expect-engine ${expectEngine} is set`);
    } else if (expectEngine !== "node") {
      for (const entry of spawned) {
        if (!isRecord(entry) || typeof entry.command !== "string" || entry.command.trim().length === 0) {
          errors.push("spawned_stations contains an entry without a valid command");
          continue;
        }
        if (isNodeCommand(entry.command)) {
          errors.push(
            `spawned station ${String(entry.profile ?? "<unknown>")} unexpectedly fell back to node (${entry.command})`,
          );
        }
      }
    }
  }

  const pc = isRecord(raw.protocol_checks) ? raw.protocol_checks : null;
  if (!pc) {
    errors.push("protocol_checks must be an object");
  } else {
    if (pc.all_passed !== true) {
      errors.push(`protocol_checks.all_passed must be true (failures=${JSON.stringify(pc.failures)})`);
    }
    if (pc.out_of_process_verified !== true) {
      errors.push(`protocol_checks.out_of_process_verified must be true (got ${JSON.stringify(pc.out_of_process_verified)})`);
    }
    if (pc.heartbeat_ok !== true) {
      errors.push(`protocol_checks.heartbeat_ok must be true (got ${JSON.stringify(pc.heartbeat_ok)})`);
    }
    if (pc.auth_401_rejected !== true) {
      errors.push(`protocol_checks.auth_401_rejected must be true (got ${JSON.stringify(pc.auth_401_rejected)})`);
    }
    if (pc.malformed_frames !== 0) {
      errors.push(`protocol_checks.malformed_frames must be 0 (got ${JSON.stringify(pc.malformed_frames)})`);
    }
    if (!Array.isArray(pc.protocol_errors) || pc.protocol_errors.length !== 0) {
      errors.push(`protocol_checks.protocol_errors must be empty (got ${JSON.stringify(pc.protocol_errors)})`);
    }
    if (pc.unexpected_exits !== undefined || matchDeclared) {
      if (!Array.isArray(pc.unexpected_exits) || pc.unexpected_exits.length !== 0) {
        errors.push(`protocol_checks.unexpected_exits must be empty (got ${JSON.stringify(pc.unexpected_exits)})`);
      }
    }
    if (!Array.isArray(pc.failures) || pc.failures.length !== 0) {
      errors.push(`protocol_checks.failures must be empty (got ${JSON.stringify(pc.failures)})`);
    }
    if (requireBinaryRx) {
      if (typeof pc.binary_frames_received !== "number" || pc.binary_frames_received <= 0) {
        errors.push(`protocol_checks.binary_frames_received must be > 0 (got ${JSON.stringify(pc.binary_frames_received)})`);
      }
    }
    if (requireBinaryTx) {
      if (typeof pc.binary_frames_sent !== "number" || pc.binary_frames_sent <= 0) {
        errors.push(`protocol_checks.binary_frames_sent must be > 0 (got ${JSON.stringify(pc.binary_frames_sent)})`);
      }
    }
  }

  return {
    ok: errors.length === 0,
    errors,
    summary: {
      schema_version: raw.schema_version,
      station_engine: raw.station_engine,
      station_engine_verified: raw.station_engine_verified,
      total: raw.total,
      executed: raw.executed,
      passed: raw.passed,
      env_gated: raw.env_gated,
      unsupported: rawUnsupported,
      failed: raw.failed,
      contract_verified: raw.contract_verified,
      declared_supported_count: raw.declared_supported_count,
      declared_runnable_count: raw.declared_runnable_count,
      declared_methods: declaredMethodsSummary,
      passed_methods: passedMethods,
      env_gated_methods: envGatedMethods,
      unsupported_methods: unsupportedMethods,
      failed_methods: failedMethods,
    },
  };
}

export function parseVerifyCliArgs(argv: string[]): {
  scoreboardPath: string;
  options: ScoreboardVerificationOptions;
} {
  let scoreboardPath: string | undefined;
  let minPassed: number | undefined;
  let allowUnsupported = false;
  let matchDeclared = false;
  let expectEngine: string | undefined;

  const parseMinPassed = (val: string) => {
    if (val === "auto") {
      matchDeclared = true;
      return;
    }
    if (!/^\d+$/.test(val)) {
      throw new Error("--min-passed requires a non-negative integer or 'auto'");
    }
    minPassed = Number(val);
  };

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i]!;
    if (arg === "--min-passed") {
      const next = argv[++i];
      if (!next) {
        throw new Error("--min-passed requires a non-negative integer or 'auto'");
      }
      parseMinPassed(next);
    } else if (arg.startsWith("--min-passed=")) {
      parseMinPassed(arg.slice("--min-passed=".length));
    } else if (arg === "--allow-unsupported") {
      allowUnsupported = true;
    } else if (arg === "--match-declared") {
      matchDeclared = true;
    } else if (arg === "--expect-engine") {
      const next = argv[++i];
      if (!next || !next.trim()) {
        throw new Error("--expect-engine requires a non-empty engine name");
      }
      expectEngine = next.trim();
    } else if (arg.startsWith("--expect-engine=")) {
      const val = arg.slice("--expect-engine=".length).trim();
      if (!val) {
        throw new Error("--expect-engine requires a non-empty engine name");
      }
      expectEngine = val;
    } else if (!arg.startsWith("-") && !scoreboardPath) {
      scoreboardPath = arg;
    } else {
      throw new Error(`unknown argument: ${arg}`);
    }
  }
  if (!scoreboardPath) {
    throw new Error(
      "Usage: node systems/station/test/blackbox/verify-scoreboard.ts <scoreboard.json> [--min-passed <N|auto>] [--allow-unsupported] [--match-declared] [--expect-engine <engine>]",
    );
  }
  return {
    scoreboardPath,
    options: {
      ...(minPassed !== undefined ? { minPassed } : {}),
      allowUnsupported,
      matchDeclared,
      ...(expectEngine ? { expectEngine } : {}),
    },
  };
}

function main(argv: string[]): void {
  const { scoreboardPath, options } = parseVerifyCliArgs(argv);
  const parsed: unknown = JSON.parse(readFileSync(scoreboardPath, "utf8"));
  const result = verifyScoreboard(parsed, options);
  const enginePart =
    result.summary.station_engine !== undefined
      ? ` engine=${String(result.summary.station_engine)}(verified=${String(result.summary.station_engine_verified)})`
      : "";
  const declaredPart =
    result.summary.declared_supported_count !== undefined
      ? ` declared=${String(result.summary.declared_supported_count)}(runnable=${String(result.summary.declared_runnable_count)})`
      : "";
  console.log(
    `Black-box scoreboard: schema_version=${String(result.summary.schema_version)}${enginePart}${declaredPart} total=${String(result.summary.total)} executed=${String(result.summary.executed)} passed=${String(result.summary.passed)} env_gated=${String(result.summary.env_gated)} unsupported=${String(result.summary.unsupported)} failed=${String(result.summary.failed)} contract_verified=${String(result.summary.contract_verified)}`,
  );
  console.log(`passed methods (${result.summary.passed_methods.length}/${String(result.summary.total)}): ${result.summary.passed_methods.join(", ") || "<none>"}`);
  console.log(`env_gated methods (${result.summary.env_gated_methods.length}): ${result.summary.env_gated_methods.join(", ") || "<none>"}`);
  if (result.summary.unsupported_methods.length > 0) {
    console.log(`unsupported methods (${result.summary.unsupported_methods.length}): ${result.summary.unsupported_methods.join(", ")}`);
  }
  if (result.summary.failed_methods.length > 0) {
    console.error(`failed methods (${result.summary.failed_methods.length}): ${result.summary.failed_methods.join(", ")}`);
  }
  if (!result.ok) {
    for (const err of result.errors) {
      console.error(`FAIL: ${err}`);
    }
    process.exitCode = 1;
    return;
  }
  console.log("Black-box scoreboard gate passed.");
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    main(process.argv.slice(2));
  } catch (err) {
    console.error(`ERROR: ${err instanceof Error ? err.message : String(err)}`);
    process.exitCode = 1;
  }
}
