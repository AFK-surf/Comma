// Table-driven black-box conformance scenarios for all 57 Station remote methods.
// Strictly zero imports from systems/station/src/**; all interactions go over real
// WebSocket/HTTP/UDP/TCP loopback sockets to an out-of-process Station binary.
import { createHash } from "node:crypto";
import { existsSync, readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import type { FakeSalixConnection } from "./fake-salix.ts";
import type {
  FakeMainMcpFixture,
  FakeMeetNativeFixture,
  LocalFileIndexFixture,
  LocalHttpFixture,
  LocalTcpFixture,
  LocalUdpFixture,
} from "./fixtures.ts";
import { isExactScopedReadOnlyRefusalError } from "./verify-scoreboard.ts";

export type ManifestMethod = {
  method: string;
  group: string;
  workload_only: boolean;
  profile: string;
  binary_frames: boolean;
  input_shape: Record<string, unknown>;
  preconditions: string[];
  expected_ok: Record<string, unknown>;
  expected_errors: Array<{ case: string; match: string }>;
  env_gate: { platform: string; reason: string } | null;
};

export type Manifest = {
  schema_version: number;
  baseline_commit: string;
  source_reference: string;
  total_methods: number;
  workload_only_count: number;
  methods: ManifestMethod[];
};

export type CheckRecord = {
  name: string;
  ok: boolean;
  detail: string;
};

export type MethodStatus = "passed" | "env_gated" | "unsupported" | "failed" | "skipped";

export type MethodReport = {
  method: string;
  group: string;
  workload_only: boolean;
  binary_frames: boolean;
  status: MethodStatus;
  executed: boolean;
  contract_verified: boolean;
  seq: number;
  checks: CheckRecord[];
  env_gate_reason?: string;
  unsupported_reason?: string;
  error?: string;
};

export type ScenarioContext = {
  processEcho?: { command: string; args: string[] };
  desktop: FakeSalixConnection;
  workload: FakeSalixConnection;
  scoped: FakeSalixConnection;
  desktopCapabilities: Record<string, unknown>;
  stationProgram: string;
  rootDir: string;
  largeBytes: Buffer;
  artifactPath: string;
  artifactBytes: Buffer;
  httpFixture: LocalHttpFixture;
  udpFixture: LocalUdpFixture;
  tcpFixture: LocalTcpFixture;
  mainMcp: FakeMainMcpFixture;
  meetNative: FakeMeetNativeFixture;
  lfiDesktop: LocalFileIndexFixture;
  lfiScoped: LocalFileIndexFixture;
  archiveImportOp: string;
  shared: {
    processName: string;
    stationIdentityId: string;
    quiesceToken: string;
    meetingId: string;
    meetingToken: string;
    taskId: string;
    taskSession: string;
  };
};

type ScenarioOutcome = {
  status: "passed" | "env_gated" | "failed";
  checks: CheckRecord[];
  env_gate_reason?: string;
  error?: string;
};

type ScenarioFn = (ctx: ScenarioContext, spec: ManifestMethod) => Promise<ScenarioOutcome>;

function check(checks: CheckRecord[], name: string, cond: boolean, detail: string): void {
  checks.push({ name, ok: cond, detail });
}

function finalize(
  checks: CheckRecord[],
  envGateReason?: string,
): ScenarioOutcome {
  const failed = checks.filter((c) => !c.ok);
  if (failed.length > 0) {
    return {
      status: "failed",
      checks,
      error: failed.map((f) => `${f.name}: ${f.detail}`).join("; "),
    };
  }
  if (envGateReason) {
    return {
      status: "env_gated",
      checks,
      env_gate_reason: envGateReason,
    };
  }
  return { status: "passed", checks };
}

function asObj(v: unknown): Record<string, unknown> {
  return v && typeof v === "object" && !Array.isArray(v) ? (v as Record<string, unknown>) : {};
}

function isStringArrayRecord(v: unknown): v is Record<string, string[]> {
  if (!v || typeof v !== "object" || Array.isArray(v)) return false;
  for (const val of Object.values(v as Record<string, unknown>)) {
    if (!Array.isArray(val) || !val.every((item) => typeof item === "string")) return false;
  }
  return true;
}

function hasHeaderValue(headers: Record<string, string[]>, keyLower: string, expected: string): boolean {
  return Object.entries(headers).some(([k, vals]) => k.toLowerCase() === keyLower && vals.includes(expected));
}

function safeJsonParse(raw: unknown): Record<string, unknown> | null {
  if (typeof raw !== "string") return null;
  try {
    const parsed: unknown = JSON.parse(raw);
    return parsed && typeof parsed === "object" && !Array.isArray(parsed)
      ? (parsed as Record<string, unknown>)
      : null;
  } catch {
    return null;
  }
}

const CORESIMULATOR_SIMCTL_PATH =
  "/Library/Developer/PrivateFrameworks/CoreSimulator.framework/Versions/A/Resources/bin/simctl";

function hostHasSimctl(): boolean {
  return process.platform === "darwin" && existsSync(CORESIMULATOR_SIMCTL_PATH);
}

function hostHasMacComputerUseHelper(stationProgram: string): boolean {
  if (process.platform !== "darwin") return false;
  const envHelper = process.env.SALIX_COMPUTER_USE_HELPER_APP?.trim();
  if (envHelper && existsSync(envHelper)) return true;
  const helperName = process.env.COMMA_COMPUTER_USE_HELPER_APP_NAME ?? "Comma Computer Use.app";
  const candidates = [
    join(dirname(stationProgram), "native", "macos", helperName),
    join(dirname(process.execPath), "native", "macos", helperName),
  ];
  return candidates.some((p) => existsSync(p));
}

export const SCENARIOS: Record<string, ScenarioFn> = {
  // ── 1. Exec & File System (11) ──────────────────────────────────────────────
  async exec(ctx) {
    const checks: CheckRecord[] = [];
    const okRes = await ctx.desktop.call("exec", { command: "printf 'blackbox-ok:%s' \"$BB_ENV\"", env: { BB_ENV: "42" } });
    const okData = okRes.ok ? asObj(okRes.result) : {};
    check(checks, "exec_ok", okRes.ok && okData.exit_code === 0 && okData.stdout === "blackbox-ok:42" && okData.status === "completed", JSON.stringify(okRes.ok ? okData : okRes.error));

    const errMissing = await ctx.desktop.call("exec", {});
    check(checks, "exec_missing_command", !errMissing.ok && errMissing.error.includes("'command' is required"), errMissing.ok ? "unexpected ok" : errMissing.error);

    const errShell = await ctx.desktop.call("exec", { command: "echo hi", shell: "zsh" });
    check(checks, "exec_bad_shell", !errShell.ok && errShell.error.includes("'shell' is sh or powershell"), errShell.ok ? "unexpected ok" : errShell.error);

    const errScoped = await ctx.scoped.call("exec", { command: "echo hi" });
    check(checks, "exec_scoped_refused", !errScoped.ok && isExactScopedReadOnlyRefusalError("exec", errScoped.error), errScoped.ok ? "unexpected ok" : errScoped.error);

    return finalize(checks);
  },

  async read(ctx) {
    const checks: CheckRecord[] = [];
    const r = await ctx.desktop.call("read", { path: "hello.txt", offset: 1, limit: 1 });
    const d = r.ok ? asObj(r.result) : {};
    check(checks, "read_slice_ok", r.ok && d.content === "line2-needle-beta\n" && d.truncated === false, JSON.stringify(r.ok ? d : r.error));

    const err = await ctx.desktop.call("read", { path: "does-not-exist-bb.txt" });
    check(checks, "read_enoent", !err.ok && err.error.includes("ENOENT"), err.ok ? "unexpected ok" : err.error);
    return finalize(checks);
  },

  async write(ctx) {
    const checks: CheckRecord[] = [];
    const w1 = await ctx.desktop.call("write", { path: "written/bb.txt", content: "part1-" });
    const d1 = w1.ok ? asObj(w1.result) : {};
    check(checks, "write_overwrite_ok", w1.ok && d1.size === 6, JSON.stringify(w1.ok ? d1 : w1.error));

    const w2 = await ctx.desktop.call("write", { path: "written/bb.txt", content: "part2", mode: "append" });
    const d2 = w2.ok ? asObj(w2.result) : {};
    check(checks, "write_append_ok", w2.ok && d2.size === 5, JSON.stringify(w2.ok ? d2 : w2.error));

    const content = readFileSync(join(ctx.rootDir, "written", "bb.txt"), "utf8");
    check(checks, "write_disk_verify", content === "part1-part2", `disk=${JSON.stringify(content)}`);

    const scopedErr = await ctx.scoped.call("write", { path: "blocked.txt", content: "x" });
    check(checks, "write_scoped_refused", !scopedErr.ok && isExactScopedReadOnlyRefusalError("write", scopedErr.error), scopedErr.ok ? "unexpected ok" : scopedErr.error);
    return finalize(checks);
  },

  async delete(ctx) {
    const checks: CheckRecord[] = [];
    const delFile = await ctx.desktop.call("delete", { path: "to-delete.txt" });
    check(checks, "delete_file_ok", delFile.ok && asObj(delFile.result).deleted === true, JSON.stringify(delFile.ok ? delFile.result : delFile.error));

    const delDir = await ctx.desktop.call("delete", { path: "dir-to-delete", recursive: true });
    check(checks, "delete_dir_recursive_ok", delDir.ok && asObj(delDir.result).deleted === true, JSON.stringify(delDir.ok ? delDir.result : delDir.error));

    const delMissing = await ctx.desktop.call("delete", { path: "already-gone.txt" });
    check(checks, "delete_enoent", !delMissing.ok && delMissing.error.includes("ENOENT"), delMissing.ok ? "unexpected ok" : delMissing.error);
    return finalize(checks);
  },

  async stat(ctx) {
    const checks: CheckRecord[] = [];
    const stFile = await ctx.desktop.call("stat", { path: "hello.txt" });
    const dFile = stFile.ok ? asObj(stFile.result) : {};
    check(checks, "stat_file_ok", stFile.ok && dFile.kind === "file" && typeof dFile.size === "number" && typeof dFile.mode === "string", JSON.stringify(stFile.ok ? dFile : stFile.error));

    const stDir = await ctx.desktop.call("stat", { path: "sub" });
    const dDir = stDir.ok ? asObj(stDir.result) : {};
    check(checks, "stat_dir_ok", stDir.ok && dDir.kind === "dir", JSON.stringify(stDir.ok ? dDir : stDir.error));

    const err = await ctx.desktop.call("stat", { path: "no-such-stat.txt" });
    check(checks, "stat_enoent", !err.ok && err.error.includes("ENOENT"), err.ok ? "unexpected ok" : err.error);
    return finalize(checks);
  },

  async list(ctx) {
    const checks: CheckRecord[] = [];
    const res = await ctx.desktop.call("list", { path: "." });
    const entries = res.ok && Array.isArray(asObj(res.result).entries) ? (asObj(res.result).entries as Array<Record<string, unknown>>) : [];
    const names = entries.map((e) => String(e.name));
    check(checks, "list_root_ok", res.ok && names.includes("hello.txt") && names.includes("sub"), `names=${names.join(",")}`);

    const err = await ctx.desktop.call("list", { path: "missing-dir-bb" });
    check(checks, "list_enoent", !err.ok && err.error.includes("ENOENT"), err.ok ? "unexpected ok" : err.error);
    return finalize(checks);
  },

  async glob(ctx) {
    const checks: CheckRecord[] = [];
    const res = await ctx.desktop.call("glob", { path: ".", pattern: "*.txt" });
    const matches = res.ok && Array.isArray(asObj(res.result).matches) ? (asObj(res.result).matches as string[]) : [];
    check(checks, "glob_txt_ok", res.ok && matches.includes("/hello.txt") && matches.includes("/sub/nested.txt"), `matches=${matches.join(",")}`);

    const errScoped = await ctx.scoped.call("glob", { path: ".", pattern: "*.txt" });
    check(checks, "glob_scoped_refused", !errScoped.ok && isExactScopedReadOnlyRefusalError("glob", errScoped.error), errScoped.ok ? "unexpected ok" : errScoped.error);
    return finalize(checks);
  },

  async grep(ctx) {
    const checks: CheckRecord[] = [];
    const res = await ctx.desktop.call("grep", { path: ".", pattern: "needle", glob: "*.txt" });
    const matches = res.ok && Array.isArray(asObj(res.result).matches) ? (asObj(res.result).matches as Array<Record<string, unknown>>) : [];
    check(
      checks,
      "grep_matches_ok",
      res.ok && matches.length >= 2 && matches.some((m) => m.path === "/hello.txt" && m.line === 2),
      JSON.stringify(matches),
    );

    const err = await ctx.desktop.call("grep", { path: ".", pattern: "[unclosed" });
    check(checks, "grep_invalid_regex", !err.ok && err.error.toLowerCase().includes("regular expression"), err.ok ? "unexpected ok" : err.error);
    return finalize(checks);
  },

  async find_files(ctx, spec) {
    const checks: CheckRecord[] = [];
    const res = await ctx.desktop.call("find_files", { query: "hello", kind: "document", limit: 5 });
    const d = res.ok ? asObj(res.result) : {};
    if (process.platform === "darwin") {
      check(checks, "find_files_darwin_ok", res.ok && d.ok === true && d.source === "spotlight", JSON.stringify(res.ok ? d : res.error));
    } else {
      check(checks, "find_files_linux_unsupported_fallback", res.ok && d.ok === true && d.source === "unsupported" && Array.isArray(d.files), JSON.stringify(res.ok ? d : res.error));
    }

    const errKind = await ctx.desktop.call("find_files", { kind: "bogus" });
    check(checks, "find_files_bad_kind", !errKind.ok && errKind.error.includes("kind must be one of"), errKind.ok ? "unexpected ok" : errKind.error);

    const errLimit = await ctx.desktop.call("find_files", { limit: 99 });
    check(checks, "find_files_bad_limit", !errLimit.ok && errLimit.error.includes("limit must be an integer"), errLimit.ok ? "unexpected ok" : errLimit.error);

    return finalize(checks, process.platform === "darwin" ? undefined : spec.env_gate?.reason);
  },

  async read_stream(ctx) {
    const checks: CheckRecord[] = [];
    const multi = await ctx.desktop.callReadStream("read_stream", { path: "large.bin" });
    const okBytes = multi.ok && multi.bytes.equals(ctx.largeBytes);
    check(
      checks,
      "read_stream_multichunk_binary_0x02",
      okBytes && multi.chunks >= 2 && multi.binaryChunks >= 2 && multi.eofSeen && asObj(multi.result).size === ctx.largeBytes.length,
      `ok=${multi.ok} len=${multi.bytes.length}/${ctx.largeBytes.length} chunks=${multi.chunks} binaryChunks=${multi.binaryChunks} eof=${multi.eofSeen} err=${multi.error ?? ""}`,
    );

    const empty = await ctx.desktop.callReadStream("read_stream", { path: "empty.txt" });
    check(checks, "read_stream_empty_ok", empty.ok && empty.bytes.length === 0 && asObj(empty.result).size === 0, `ok=${empty.ok} len=${empty.bytes.length} err=${empty.error ?? ""}`);

    const missing = await ctx.desktop.callReadStream("read_stream", { path: "no-such-stream.bin" });
    check(checks, "read_stream_enoent", !missing.ok && (missing.error ?? "").includes("ENOENT"), missing.error ?? "unexpected ok");
    return finalize(checks);
  },

  async write_stream(ctx) {
    const checks: CheckRecord[] = [];
    const chunkA = Buffer.from("binary-stream-chunk-1\n");
    const chunkB = Buffer.alloc(70 * 1024, 0x5a);
    const expected = Buffer.concat([chunkA, chunkB]);

    const binRes = await ctx.desktop.callWriteStream({ path: "streamed/bin.dat" }, [chunkA, chunkB], { binary: true });
    const binReadyStatus = binRes.readyReply.ok ? asObj(binRes.readyReply.result).status : undefined;
    const onDisk = binRes.ok ? readFileSync(join(ctx.rootDir, "streamed", "bin.dat")) : Buffer.alloc(0);
    check(
      checks,
      "write_stream_binary_0x02_ok",
      binRes.ok &&
        binReadyStatus === "ready" &&
        binRes.acks.includes(1) &&
        binRes.doneMessage?.stream?.channel === "done" &&
        binRes.doneMessage?.stream?.eof === true &&
        binRes.doneSize === expected.length &&
        onDisk.equals(expected),
      `ok=${binRes.ok} ready=${JSON.stringify(binReadyStatus)} acks=${JSON.stringify(binRes.acks)} doneEof=${String(binRes.doneMessage?.stream?.eof)} doneSize=${String(binRes.doneSize)}/${expected.length} diskLen=${onDisk.length} err=${binRes.error ?? ""}`,
    );

    const jsonPayload = Buffer.from("json-b64-ok");
    const jsonRes = await ctx.desktop.callWriteStream({ path: "streamed/text.dat" }, [jsonPayload], { binary: false });
    const jsonReadyStatus = jsonRes.readyReply.ok ? asObj(jsonRes.readyReply.result).status : undefined;
    const onDisk2 = jsonRes.ok ? readFileSync(join(ctx.rootDir, "streamed", "text.dat"), "utf8") : "";
    check(
      checks,
      "write_stream_json_b64_ok",
      jsonRes.ok &&
        jsonReadyStatus === "ready" &&
        jsonRes.doneMessage?.stream?.channel === "done" &&
        jsonRes.doneMessage?.stream?.eof === true &&
        jsonRes.doneSize === jsonPayload.length &&
        onDisk2 === "json-b64-ok",
      `ok=${jsonRes.ok} ready=${JSON.stringify(jsonReadyStatus)} doneEof=${String(jsonRes.doneMessage?.stream?.eof)} doneSize=${String(jsonRes.doneSize)}/${jsonPayload.length} disk=${onDisk2} err=${jsonRes.error ?? ""}`,
    );

    const scopedErr = await ctx.scoped.call("write_stream", { path: "streamed/blocked.dat" });
    check(checks, "write_stream_scoped_refused", !scopedErr.ok && isExactScopedReadOnlyRefusalError("write_stream", scopedErr.error), scopedErr.ok ? "unexpected ok" : scopedErr.error);
    return finalize(checks);
  },

  // ── 2. Managed Processes (5) ────────────────────────────────────────────────
  async process_start(ctx) {
    const checks: CheckRecord[] = [];
    const name = ctx.shared.processName;
    // By default, use the host Node runtime instead of `/bin/sh` so managed-process parity runs
    // identically across Linux, macOS, and Windows without POSIX shell path assumptions.
    const echoScript = [
      'process.stdout.write("ready-line\\n");',
      'let buf = "";',
      'process.stdin.setEncoding("utf8");',
      'process.stdin.on("data", (chunk) => {',
      '  buf += chunk;',
      '  const lines = buf.split(/\\r?\\n/);',
      '  buf = lines.pop() ?? "";',
      '  for (const line of lines) process.stdout.write("echo:" + line + "\\n");',
      '});',
      'process.stdin.resume();',
    ].join(" ");
    const start = await ctx.desktop.call("process_start", {
      process_name: name,
      command: ctx.processEcho?.command ?? process.execPath,
      args: ctx.processEcho?.args ?? ["-e", echoScript],
      working_dir: "granted",
      enforce_root: true,
      root_grants: ["granted"],
    });
    const d = start.ok ? asObj(start.result) : {};
    check(checks, "process_start_ok", start.ok && d.process_name === name && d.status === "running" && typeof d.pid === "number", JSON.stringify(start.ok ? d : start.error));

    const dup = await ctx.desktop.call("process_start", {
      process_name: name,
      command: ctx.processEcho?.command ?? process.execPath,
      args: ctx.processEcho?.args ?? ["-e", "process.stdin.resume()"],
    });
    check(checks, "process_start_duplicate_refused", !dup.ok && dup.error.includes("already running"), dup.ok ? "unexpected ok" : dup.error);

    const outside = await ctx.desktop.call("process_start", {
      process_name: "bb-outside-grant",
      command: ctx.processEcho?.command ?? process.execPath,
      args: ctx.processEcho?.args ?? ["-e", 'process.stdout.write("no\\n")'],
      working_dir: "sub",
      enforce_root: true,
      root_grants: ["granted"],
    });
    check(checks, "process_start_root_grant_enforced", !outside.ok && outside.error.includes("outside root_grants"), outside.ok ? "unexpected ok" : outside.error);
    return finalize(checks);
  },

  async process_list(ctx) {
    const checks: CheckRecord[] = [];
    const res = await ctx.desktop.call("process_list", {});
    const list = res.ok && Array.isArray(asObj(res.result).processes) ? (asObj(res.result).processes as Array<Record<string, unknown>>) : [];
    check(checks, "process_list_contains_started", res.ok && list.some((p) => p.process_name === ctx.shared.processName && p.status === "running"), JSON.stringify(list));

    const errScoped = await ctx.scoped.call("process_list", {});
    check(checks, "process_list_scoped_refused", !errScoped.ok && isExactScopedReadOnlyRefusalError("process_list", errScoped.error), errScoped.ok ? "unexpected ok" : errScoped.error);
    return finalize(checks);
  },

  async process_write(ctx) {
    const checks: CheckRecord[] = [];
    const w = await ctx.desktop.call("process_write", {
      process_name: ctx.shared.processName,
      data: "ping-stdin",
      append_newline: true,
    });
    check(checks, "process_write_ok", w.ok && asObj(w.result).bytes_written === 11, JSON.stringify(w.ok ? w.result : w.error));

    const err = await ctx.desktop.call("process_write", { process_name: "no-such-proc", data: "x" });
    check(checks, "process_write_not_found", !err.ok && err.error.includes("not found"), err.ok ? "unexpected ok" : err.error);
    return finalize(checks);
  },

  async process_tail(ctx) {
    const checks: CheckRecord[] = [];
    let combined = "";
    let offset = 0;
    for (let attempt = 0; attempt < 4; attempt++) {
      const t = await ctx.desktop.call("process_tail", {
        process_name: ctx.shared.processName,
        stream: "stdout",
        from_offset: offset,
        wait_seconds: 2,
      });
      if (!t.ok) break;
      const d = asObj(t.result);
      combined += String(d.data ?? "");
      offset = typeof d.next_offset === "number" ? d.next_offset : offset;
      if (combined.includes("echo:ping-stdin")) break;
    }
    check(checks, "process_tail_received_echo", combined.includes("ready-line") && combined.includes("echo:ping-stdin"), JSON.stringify(combined));

    const badStream = await ctx.desktop.call("process_tail", { process_name: ctx.shared.processName, stream: "stdlog" });
    check(checks, "process_tail_bad_stream", !badStream.ok && badStream.error.includes("stdout or stderr"), badStream.ok ? "unexpected ok" : badStream.error);
    return finalize(checks);
  },

  async process_stop(ctx) {
    const checks: CheckRecord[] = [];
    const stop = await ctx.desktop.call("process_stop", { process_name: ctx.shared.processName });
    const d = stop.ok ? asObj(stop.result) : {};
    check(checks, "process_stop_ok", stop.ok && (d.status === "exited" || d.status === "failed"), JSON.stringify(stop.ok ? d : stop.error));

    const err = await ctx.desktop.call("process_stop", { process_name: "missing-proc-bb" });
    check(checks, "process_stop_not_found", !err.ok && err.error.includes("not found"), err.ok ? "unexpected ok" : err.error);
    return finalize(checks);
  },

  // ── 3. Network & LAN Gateway (5) ────────────────────────────────────────────
  async http_request(ctx) {
    const checks: CheckRecord[] = [];
    const reqUrl = `${ctx.httpFixture.url}/echo`;
    const reqBody = JSON.stringify({ hello: "http" });
    const res = await ctx.desktop.call("http_request", {
      method: "POST",
      url: reqUrl,
      headers: { "x-test-echo": "bb-http" },
      body: reqBody,
    });
    const d = res.ok ? asObj(res.result) : {};
    const body = safeJsonParse(d.body);
    const headersOk = isStringArrayRecord(d.headers) && hasHeaderValue(d.headers, "x-blackbox-fixture", "ok");
    const bodyBytesOk =
      typeof d.body === "string" &&
      typeof d.body_bytes === "number" &&
      d.body_bytes === Buffer.byteLength(d.body, "utf8");
    check(
      checks,
      "http_request_post_ok",
      res.ok &&
        d.status === 200 &&
        d.method === "POST" &&
        d.final_url === reqUrl &&
        d.truncated === false &&
        bodyBytesOk &&
        headersOk &&
        body !== null &&
        body.method === "POST" &&
        body.url === "/echo" &&
        body.header_echo === "bb-http" &&
        body.body === reqBody,
      JSON.stringify(res.ok ? d : res.error),
    );

    const badMethod = await ctx.desktop.call("http_request", { method: "TRACE", url: reqUrl });
    check(checks, "http_request_bad_method", !badMethod.ok && badMethod.error.includes("unsupported HTTP method"), badMethod.ok ? "unexpected ok" : badMethod.error);
    return finalize(checks);
  },

  async lan_http_request(ctx) {
    const checks: CheckRecord[] = [];
    const reqUrl = `${ctx.httpFixture.url}/lan-check`;
    const res = await ctx.desktop.call("lan_http_request", {
      method: "GET",
      url: reqUrl,
    });
    const d = res.ok ? asObj(res.result) : {};
    const body = safeJsonParse(d.body);
    const headersOk = isStringArrayRecord(d.headers) && hasHeaderValue(d.headers, "x-blackbox-fixture", "ok");
    const bodyBytesOk =
      typeof d.body === "string" &&
      typeof d.body_bytes === "number" &&
      d.body_bytes === Buffer.byteLength(d.body, "utf8");
    check(
      checks,
      "lan_http_loopback_ok",
      res.ok &&
        d.status === 200 &&
        d.method === "GET" &&
        d.final_url === reqUrl &&
        d.truncated === false &&
        bodyBytesOk &&
        headersOk &&
        body !== null &&
        body.method === "GET" &&
        body.url === "/lan-check" &&
        body.body === "",
      JSON.stringify(res.ok ? d : res.error),
    );

    const pub = await ctx.desktop.call("lan_http_request", { method: "GET", url: "http://8.8.8.8/" });
    check(checks, "lan_http_public_ip_blocked", !pub.ok && pub.error.includes("local network"), pub.ok ? "unexpected ok" : pub.error);
    return finalize(checks);
  },

  async udp_request(ctx) {
    const checks: CheckRecord[] = [];
    const payload = Buffer.from("bb-udp-hello").toString("base64");
    const res = await ctx.desktop.call("udp_request", {
      host: ctx.udpFixture.host,
      port: ctx.udpFixture.port,
      payload_b64: payload,
      timeout_ms: 2000,
      max_responses: 1,
    });
    const responses = res.ok && Array.isArray(asObj(res.result).responses) ? (asObj(res.result).responses as Array<Record<string, unknown>>) : [];
    const decoded = responses[0]?.payload_b64 ? Buffer.from(String(responses[0].payload_b64), "base64").toString("utf8") : "";
    check(checks, "udp_request_echo_ok", res.ok && decoded === "udp-echo:bb-udp-hello", JSON.stringify(res.ok ? res.result : res.error));

    const badB64 = await ctx.desktop.call("udp_request", { host: "127.0.0.1", port: ctx.udpFixture.port, payload_b64: "not valid!!" });
    check(checks, "udp_request_bad_b64", !badB64.ok && badB64.error.includes("base64"), badB64.ok ? "unexpected ok" : badB64.error);

    const nonLan = await ctx.desktop.call("udp_request", { host: "8.8.8.8", port: ctx.udpFixture.port, payload_b64: payload });
    check(checks, "udp_request_public_ip_blocked", !nonLan.ok && nonLan.error.includes("local network"), nonLan.ok ? "unexpected ok" : nonLan.error);
    return finalize(checks);
  },

  async lan_script(ctx) {
    const checks: CheckRecord[] = [];
    const res = await ctx.desktop.call("lan_script", {
      source: `var r = lan.http({ method: 'GET', url: args.url }); return { status: r.status, tag: args.tag };`,
      args: { tag: "quickjs", url: `${ctx.httpFixture.url}/from-script` },
      allowed_hosts: ["127.0.0.1"],
    });
    const d = res.ok ? asObj(res.result) : {};
    const inner = asObj(d.result);
    check(
      checks,
      "lan_script_quickjs_http_ok",
      res.ok && inner.status === 200 && inner.tag === "quickjs" && Array.isArray(d.logs),
      JSON.stringify(res.ok ? d : res.error),
    );

    const blockedHost = await ctx.desktop.call("lan_script", {
      source: `return lan.http({ method: 'GET', url: 'http://127.0.0.2:9/' });`,
      allowed_hosts: ["127.0.0.1"],
    });
    const bh = blockedHost.ok ? asObj(blockedHost.result) : {};
    check(
      checks,
      "lan_script_allowed_hosts_enforced",
      blockedHost.ok && typeof bh.error === "string" && bh.error.includes("secrets reach only"),
      JSON.stringify(blockedHost.ok ? bh : blockedHost.error),
    );

    const missing = await ctx.desktop.call("lan_script", {});
    check(checks, "lan_script_missing_source", !missing.ok && missing.error.includes("'source' is required"), missing.ok ? "unexpected ok" : missing.error);
    return finalize(checks);
  },

  async lan_tcp_dial(ctx) {
    const checks: CheckRecord[] = [];
    const opened = await ctx.desktop.openTcpTunnel({ host: ctx.tcpFixture.host, port: ctx.tcpFixture.port });
    if (!opened.ok) {
      check(checks, "lan_tcp_dial_open", false, opened.error);
    } else {
      const { tunnel } = opened;
      const cr = tunnel.connectedReply;
      check(
        checks,
        "lan_tcp_dial_connected",
        cr.status === "connected" &&
          typeof cr.remote_address === "string" &&
          cr.remote_address.length > 0 &&
          typeof cr.window === "number" &&
          cr.window > 0 &&
          typeof cr.max_frame === "number" &&
          cr.max_frame > 0,
        JSON.stringify(cr),
      );
      const payload = Buffer.from("tunnel-payload");
      try {
        await tunnel.sendData(payload, { binary: true });
        const [echoed, peerAck] = await Promise.all([
          tunnel.waitForData("tcp-echo:tunnel-payload".length),
          tunnel.waitForPeerAck(payload.length),
        ]);
        check(
          checks,
          "lan_tcp_dial_tcp_ack_ok",
          peerAck === payload.length && tunnel.getProtocolErrors().length === 0,
          `peerAck=${peerAck}/${payload.length} errors=${JSON.stringify(tunnel.getProtocolErrors())}`,
        );
        check(
          checks,
          "lan_tcp_dial_bidirectional_echo",
          echoed.toString("utf8") === "tcp-echo:tunnel-payload" && tunnel.getBinaryFramesReceived() >= 1,
          `echo=${echoed.toString("utf8")} binFrames=${tunnel.getBinaryFramesReceived()}`,
        );
      } catch (err) {
        check(
          checks,
          "lan_tcp_dial_tcp_ack_and_echo",
          false,
          err instanceof Error ? err.message : String(err),
        );
      } finally {
        await tunnel.close();
      }
    }

    const invalidPort = 65_536;
    const badPort = await ctx.desktop.call("lan_tcp_dial", { host: "127.0.0.1", port: invalidPort });
    check(checks, "lan_tcp_dial_bad_port", !badPort.ok && badPort.error.includes("between 1 and 65535"), badPort.ok ? "unexpected ok" : badPort.error);
    return finalize(checks);
  },

  // ── 4. Screen / Computer Use / Mobile (5) ───────────────────────────────────
  async computer_use(ctx, spec) {
    const checks: CheckRecord[] = [];
    const help = await ctx.desktop.call("computer_use", { action: "mode_help" });
    const hd = help.ok ? asObj(help.result) : {};
    check(checks, "computer_use_mode_help_ok", help.ok && hd.ok === true && typeof hd.help === "string" && hd.help.length > 0, JSON.stringify(help.ok ? { ok: hd.ok, mode: hd.mode } : help.error));

    const daemonAction = await ctx.desktop.call("computer_use", { action: "status" });
    const sd = daemonAction.ok ? asObj(daemonAction.result) : {};
    const hasHelper = hostHasMacComputerUseHelper(ctx.stationProgram);
    if (!hasHelper) {
      check(
        checks,
        "computer_use_missing_helper_refusal",
        daemonAction.ok && sd.ok === false && typeof sd.error === "string" && sd.error.length > 0,
        JSON.stringify(daemonAction.ok ? sd : daemonAction.error),
      );
      return finalize(checks, spec.env_gate?.reason);
    }
    check(
      checks,
      "computer_use_status_ok",
      daemonAction.ok && sd.ok === true,
      JSON.stringify(daemonAction.ok ? sd : daemonAction.error),
    );
    return finalize(checks);
  },

  async live_control(ctx, spec) {
    const checks: CheckRecord[] = [];
    const bad = await ctx.desktop.call("live_control", { op: "open" });
    const bd = bad.ok ? asObj(bad.result) : {};
    check(
      checks,
      "live_control_invalid_params",
      bad.ok &&
        bd.ok === false &&
        bd.type === "error" &&
        bd.code === "invalid_params" &&
        typeof bd.message === "string" &&
        bd.message.includes("session_id"),
      JSON.stringify(bad.ok ? bd : bad.error),
    );

    const openRes = await ctx.desktop.call("live_control", { op: "open", session_id: "bb-lc-1" });
    const ud = openRes.ok ? asObj(openRes.result) : {};
    const liveControlCap = ctx.desktopCapabilities.live_control_tool;
    const advertisedLiveControl = liveControlCap === true;

    if (process.platform !== "darwin" && process.platform !== "win32") {
      check(
        checks,
        "live_control_capability_false_unsupported_platform",
        isUnsupportedPlatformLiveControlCapabilityValid(liveControlCap),
        `live_control_tool=${JSON.stringify(liveControlCap)}`,
      );
      check(
        checks,
        "live_control_unsupported_platform",
        openRes.ok &&
          ud.ok === false &&
          ud.type === "error" &&
          ud.code === "unsupported_platform" &&
          typeof ud.message === "string" &&
          ud.message.length > 0,
        JSON.stringify(openRes.ok ? ud : openRes.error),
      );
      return finalize(checks, spec.env_gate?.reason);
    }

    const hasHelper = hostHasMacComputerUseHelper(ctx.stationProgram);
    if (!hasHelper && !advertisedLiveControl) {
      check(
        checks,
        "live_control_missing_helper_refusal",
        openRes.ok &&
          ud.ok === false &&
          ud.type === "error" &&
          ud.code === "transport_error" &&
          typeof ud.message === "string" &&
          ud.message.includes("could not start the live-control daemon"),
        JSON.stringify(openRes.ok ? ud : openRes.error),
      );
      return finalize(
        checks,
        "macOS live-control helper app not installed on this host; invalid_params and missing-daemon error contract verified live",
      );
    }

    check(
      checks,
      "live_control_open_ack_ok",
      openRes.ok && ud.ok === true && ud.type === "ack",
      JSON.stringify(openRes.ok ? ud : openRes.error),
    );
    if (openRes.ok && ud.ok === true) {
      const closeRes = await ctx.desktop.call("live_control", { op: "close", session_id: "bb-lc-1" });
      const cd = closeRes.ok ? asObj(closeRes.result) : {};
      check(
        checks,
        "live_control_close_ack_ok",
        closeRes.ok && cd.ok === true && cd.type === "ack",
        JSON.stringify(closeRes.ok ? cd : closeRes.error),
      );
    }
    return finalize(checks);
  },

  async android(ctx, spec) {
    const checks: CheckRecord[] = [];
    const st = await ctx.desktop.call("android", { action: "status" });
    const sd = st.ok ? asObj(st.result) : {};
    check(
      checks,
      "android_device_status_ok",
      st.ok && sd.ok === true && sd.mode === "device" && Array.isArray(sd.devices),
      JSON.stringify(st.ok ? sd : st.error),
    );

    const badLease = await ctx.desktop.call("android", { action: "tap", lease_id: "nonexistent-lease", x: 10, y: 10 });
    const bd = badLease.ok ? asObj(badLease.result) : {};
    check(
      checks,
      "android_unknown_lease_refused",
      badLease.ok &&
        bd.ok === false &&
        bd.error_code === "android_lease_unknown" &&
        typeof bd.error === "string" &&
        bd.error.length > 0,
      JSON.stringify(badLease.ok ? bd : badLease.error),
    );

    const nonDev = await ctx.workload.call("android", { action: "status" });
    check(checks, "android_non_device_refused", !nonDev.ok && nonDev.error.includes("offers no Android devices"), nonDev.ok ? "unexpected ok" : nonDev.error);
    return finalize(checks, spec.env_gate?.reason);
  },

  async screen_links(ctx) {
    const checks: CheckRecord[] = [];
    const res = await ctx.desktop.call("screen_links", {});
    const d = res.ok ? asObj(res.result) : {};
    check(
      checks,
      "screen_links_device_ok",
      res.ok && d.device_id === ctx.desktop.identity.device_id && Array.isArray(d.screens) && Array.isArray(d.bootable_simulators) && Array.isArray(d.startable_avds),
      JSON.stringify(res.ok ? d : res.error),
    );

    const nonDev = await ctx.workload.call("screen_links", {});
    check(checks, "screen_links_non_device_refused", !nonDev.ok && nonDev.error.includes("not a computer's own"), nonDev.ok ? "unexpected ok" : nonDev.error);
    return finalize(checks);
  },

  async screen(ctx, spec) {
    const checks: CheckRecord[] = [];
    const hasSimctl = hostHasSimctl();
    const advertisedScreen = ctx.desktopCapabilities.screen_device_tool === true;
    check(
      checks,
      "screen_capability_matches_host_simctl",
      advertisedScreen === hasSimctl,
      `screen_device_tool=${String(ctx.desktopCapabilities.screen_device_tool)} host_has_simctl=${String(hasSimctl)}`,
    );

    const nonDev = await ctx.workload.call("screen", { action: "status" });
    check(
      checks,
      "screen_non_device_refused",
      !nonDev.ok && nonDev.error.includes("this computer offers no simulators"),
      nonDev.ok ? "unexpected ok" : nonDev.error,
    );

    const res = await ctx.desktop.call("screen", { action: "status" });
    if (!hasSimctl) {
      check(
        checks,
        "screen_no_simulators_refusal",
        !res.ok && res.error.includes("this computer offers no simulators"),
        res.ok ? JSON.stringify(res.result) : res.error,
      );
      const gateReason =
        process.platform === "darwin"
          ? "macOS host lacks Xcode CoreSimulator simctl; capability advertisement and deterministic refusal verified live"
          : (spec.env_gate?.reason ?? "iOS Simulator control requires macOS with Xcode simctl");
      return finalize(checks, gateReason);
    }

    const d = res.ok ? asObj(res.result) : {};
    const devices = Array.isArray(d.devices) ? d.devices : null;
    check(
      checks,
      "screen_simctl_status_ok",
      res.ok && d.ok === true && devices !== null,
      JSON.stringify(res.ok ? d : res.error),
    );

    const badLease = await ctx.desktop.call("screen", { action: "tap", lease_id: "nonexistent-screen-lease", x: 10, y: 10 });
    const bd = badLease.ok ? asObj(badLease.result) : {};
    check(
      checks,
      "screen_unknown_lease_refused",
      badLease.ok && bd.ok === false && bd.error_code === "screen_lease_unknown" && typeof bd.error === "string" && bd.error.length > 0,
      JSON.stringify(badLease.ok ? bd : badLease.error),
    );

    if (devices && devices.length === 0) {
      return finalize(checks, "Xcode simctl is present but no booted iOS Simulators are running; status and invalid-lease contracts verified live");
    }
    return finalize(checks);
  },

  // ── 5. Workload Lifecycle & Durable Archive (6, Workload-only) ──────────────
  async cloud_runtime_quiesce(ctx) {
    const checks: CheckRecord[] = [];
    const nonWl = await ctx.desktop.call("cloud_runtime_quiesce", { token: "t1" });
    check(checks, "quiesce_non_workload_refused", !nonWl.ok && nonWl.error.includes("not a managed runtime station"), nonWl.ok ? "unexpected ok" : nonWl.error);

    const badTok = await ctx.workload.call("cloud_runtime_quiesce", { token: "" });
    check(checks, "quiesce_missing_token_refused", !badTok.ok && badTok.error.includes("invalid idle request"), badTok.ok ? "unexpected ok" : badTok.error);

    const q1 = await ctx.workload.call("cloud_runtime_quiesce", { token: ctx.shared.quiesceToken, timeout_ms: 30_000 });
    const d1 = q1.ok ? asObj(q1.result) : {};
    check(checks, "quiesce_first_ok", q1.ok && d1.quiet === true && d1.continued === false, JSON.stringify(q1.ok ? d1 : q1.error));

    const q2 = await ctx.workload.call("cloud_runtime_quiesce", { token: ctx.shared.quiesceToken, timeout_ms: 30_000 });
    const d2 = q2.ok ? asObj(q2.result) : {};
    check(checks, "quiesce_continue_ok", q2.ok && d2.quiet === true && d2.continued === true, JSON.stringify(q2.ok ? d2 : q2.error));

    const blockedExec = await ctx.workload.call("exec", { command: "echo should-block" });
    check(checks, "quiesce_blocks_exec_while_parked", !blockedExec.ok && blockedExec.error.includes("cloud runtime is idle"), blockedExec.ok ? "unexpected ok" : blockedExec.error);
    return finalize(checks);
  },

  async archive_export(ctx, spec) {
    const checks: CheckRecord[] = [];
    const nonWl = await ctx.desktop.call("archive_export", { operation: "op-1", transfers: [] });
    check(checks, "archive_export_non_workload_refused", !nonWl.ok && nonWl.error.includes("not a managed runtime station"), nonWl.ok ? "unexpected ok" : nonWl.error);

    // Workload is currently quiesced from cloud_runtime_quiesce above:
    const badOp = await ctx.workload.call("archive_export", { operation: "bad/op!", transfers: [] });
    check(checks, "archive_export_bad_operation", !badOp.ok && badOp.error.includes("invalid archive operation"), badOp.ok ? "unexpected ok" : badOp.error);

    const localUrl = await ctx.workload.call("archive_export", {
      operation: "bb-op-local",
      transfers: [{ put_url: `${ctx.httpFixture.url}/part0?sig=1`, get_url: `${ctx.httpFixture.url}/part0?sig=1` }],
    });
    check(checks, "archive_export_non_r2_url_rejected", !localUrl.ok && localUrl.error.includes("invalid signed archive upload URL"), localUrl.ok ? "unexpected ok" : localUrl.error);
    return finalize(checks, spec.env_gate?.reason);
  },

  async archive_status(ctx) {
    const checks: CheckRecord[] = [];
    const nonWl = await ctx.desktop.call("archive_status", { operation: ctx.archiveImportOp, kind: "import" });
    check(checks, "archive_status_non_workload_refused", !nonWl.ok && nonWl.error.includes("not a managed runtime station"), nonWl.ok ? "unexpected ok" : nonWl.error);

    const imp = await ctx.workload.call("archive_status", { operation: ctx.archiveImportOp, kind: "import" });
    const d = imp.ok ? asObj(imp.result) : {};
    check(checks, "archive_status_import_receipt_ok", imp.ok && d.operation === ctx.archiveImportOp && d.phase === "restored" && d.bytes === 4096, JSON.stringify(imp.ok ? d : imp.error));

    const missing = await ctx.workload.call("archive_status", { operation: "nonexistent-op" });
    check(checks, "archive_status_missing_export", !missing.ok && missing.error.includes("archive export unavailable"), missing.ok ? "unexpected ok" : missing.error);
    return finalize(checks);
  },

  async archive_cancel(ctx) {
    const checks: CheckRecord[] = [];
    const nonWl = await ctx.desktop.call("archive_cancel", { operation: "bb-cancel-op" });
    check(checks, "archive_cancel_non_workload_refused", !nonWl.ok && nonWl.error.includes("not a managed runtime station"), nonWl.ok ? "unexpected ok" : nonWl.error);

    const res = await ctx.workload.call("archive_cancel", { operation: "bb-cancel-op" });
    const d = res.ok ? asObj(res.result) : {};
    check(checks, "archive_cancel_ok", res.ok && d.operation === "bb-cancel-op" && d.phase === "cancelled", JSON.stringify(res.ok ? d : res.error));
    return finalize(checks);
  },

  async cloud_runtime_resume(ctx) {
    const checks: CheckRecord[] = [];
    const nonWl = await ctx.desktop.call("cloud_runtime_resume", { token: ctx.shared.quiesceToken });
    check(checks, "resume_non_workload_refused", !nonWl.ok && nonWl.error.includes("not a managed runtime station"), nonWl.ok ? "unexpected ok" : nonWl.error);

    const wrong = await ctx.workload.call("cloud_runtime_resume", { token: "wrong-token" });
    check(checks, "resume_wrong_token_refused", !wrong.ok && wrong.error.includes("runtime is not quiet"), wrong.ok ? "unexpected ok" : wrong.error);

    const ok = await ctx.workload.call("cloud_runtime_resume", { token: ctx.shared.quiesceToken });
    check(checks, "resume_ok", ok.ok && asObj(ok.result).resumed === true, JSON.stringify(ok.ok ? ok.result : ok.error));

    // Confirm unparked: archive_export now fails with quiescence error, and exec succeeds again!
    const unparkedArchive = await ctx.workload.call("archive_export", {
      operation: "bb-op-unparked",
      transfers: [{ put_url: "https://bucket.r2.cloudflarestorage.com/p0?sig=1", get_url: "https://bucket.r2.cloudflarestorage.com/p0?sig=1" }],
    });
    check(checks, "resume_enforces_unparked_archive_gate", !unparkedArchive.ok && unparkedArchive.error.includes("requires quiescence"), unparkedArchive.ok ? "unexpected ok" : unparkedArchive.error);
    return finalize(checks);
  },

  async cloud_runtime_release(ctx) {
    const checks: CheckRecord[] = [];
    const nonWl = await ctx.desktop.call("cloud_runtime_release", { token: "t1" });
    check(checks, "release_non_workload_refused", !nonWl.ok && nonWl.error.includes("not a managed runtime station"), nonWl.ok ? "unexpected ok" : nonWl.error);

    const tok = "bb-release-tok";
    const q = await ctx.workload.call("cloud_runtime_quiesce", { token: tok, timeout_ms: 30_000 });
    check(checks, "release_pre_quiesce_ok", q.ok && asObj(q.result).quiet === true, JSON.stringify(q.ok ? q.result : q.error));

    const rel = await ctx.workload.call("cloud_runtime_release", { token: tok });
    check(checks, "release_ok", rel.ok && asObj(rel.result).released === true, JSON.stringify(rel.ok ? rel.result : rel.error));

    const resumeAfterRelease = await ctx.workload.call("cloud_runtime_resume", { token: tok });
    check(checks, "release_blocks_resume", !resumeAfterRelease.ok && resumeAfterRelease.error.includes("runtime is not quiet"), resumeAfterRelease.ok ? "unexpected ok" : resumeAfterRelease.error);
    return finalize(checks);
  },

  // ── 6. Station Placement / Profiles / Mesh (4) ──────────────────────────────
  async station_profiles(ctx) {
    const checks: CheckRecord[] = [];
    const sampleProfile = [
      {
        id: "sh-blackbox0001",
        version: 1,
        name: "Blackbox Codex",
        profile: {
          name: "Blackbox Codex",
          runtime: "codex",
          models: ["gpt-5"],
          env: { OPENAI_API_KEY: "sk-blackbox-test-key" },
        },
      },
    ];
    const desk = await ctx.desktop.call("station_profiles", { profiles: sampleProfile });
    check(checks, "station_profiles_desktop_ok", desk.ok && asObj(desk.result).received === true, JSON.stringify(desk.ok ? desk.result : desk.error));

    const bad = await ctx.desktop.call("station_profiles", { profiles: "not-an-array" });
    check(checks, "station_profiles_invalid_rejected", !bad.ok && bad.error.includes("must be a list"), bad.ok ? "unexpected ok" : bad.error);
    return finalize(checks);
  },

  async station_identity(ctx) {
    const checks: CheckRecord[] = [];
    const nonWl = await ctx.desktop.call("station_identity", {});
    check(checks, "station_identity_non_workload_refused", !nonWl.ok && nonWl.error.includes("not a managed runtime station"), nonWl.ok ? "unexpected ok" : nonWl.error);

    const res = await ctx.workload.call("station_identity", {});
    const d = res.ok ? asObj(res.result) : {};
    const stationId = typeof d.station === "string" ? d.station : "";
    ctx.shared.stationIdentityId = stationId;
    check(checks, "station_identity_workload_ok", res.ok && /^[0-9a-f]{64}$/.test(stationId) && typeof d.version === "string", JSON.stringify(res.ok ? d : res.error));
    return finalize(checks);
  },

  async station_place(ctx) {
    const checks: CheckRecord[] = [];
    const nonWl = await ctx.desktop.call("station_place", { station: "x", origin: "http://127.0.0.1", workspace: "ws-1" });
    check(checks, "station_place_non_workload_refused", !nonWl.ok && nonWl.error.includes("not a managed runtime station"), nonWl.ok ? "unexpected ok" : nonWl.error);

    const bad = await ctx.workload.call("station_place", {
      station: "0".repeat(64),
      origin: "https://example.invalid",
      workspace: "ws-blackbox",
    });
    check(checks, "station_place_wrong_id_refused", !bad.ok && bad.error.includes("names another station"), bad.ok ? "unexpected ok" : bad.error);

    const ok = await ctx.workload.call("station_place", {
      station: ctx.shared.stationIdentityId,
      origin: "https://example.invalid",
      workspace: "ws-blackbox",
    });
    check(checks, "station_place_ok", ok.ok && asObj(ok.result).placed === true, JSON.stringify(ok.ok ? ok.result : ok.error));
    return finalize(checks);
  },

  async station_mesh(ctx) {
    const checks: CheckRecord[] = [];
    const res = await ctx.desktop.call("station_mesh", { seq: 1, mesh: null });
    check(checks, "station_mesh_ok", res.ok && asObj(res.result).ok === true, JSON.stringify(res.ok ? res.result : res.error));

    const scopedErr = await ctx.scoped.call("station_mesh", { seq: 1, mesh: null });
    check(checks, "station_mesh_scoped_refused", !scopedErr.ok && isExactScopedReadOnlyRefusalError("station_mesh", scopedErr.error), scopedErr.ok ? "unexpected ok" : scopedErr.error);
    return finalize(checks);
  },

  // ── 7. Tasks (11) ───────────────────────────────────────────────────────────
  async "task.invite"(ctx) {
    const checks: CheckRecord[] = [];
    const inv = await ctx.desktop.call("task.invite", {
      task: ctx.shared.taskId,
      answered: 10,
      start: {
        requester: "lin@example.com",
        runtime: "codex",
        model: "gpt-5",
        title: "Blackbox Conformance Task",
      },
    });
    const d = inv.ok ? asObj(inv.result) : {};
    if (inv.ok && typeof d.session === "string") ctx.shared.taskSession = d.session;
    check(checks, "task_invite_ok", inv.ok && typeof d.session === "string" && d.slot === "lead" && typeof d.thread === "string", JSON.stringify(inv.ok ? d : inv.error));

    const noTask = await ctx.desktop.call("task.invite", { start: { requester: "lin@example.com" } });
    check(checks, "task_invite_missing_task", !noTask.ok && noTask.error.includes("task is required"), noTask.ok ? "unexpected ok" : noTask.error);

    const noPrimary = await ctx.desktop.call("task.invite", { task: "task-uninvited-join", join: true, slot: "helper", start: { requester: "lin@example.com" } });
    check(checks, "task_invite_join_no_primary", !noPrimary.ok && noPrimary.error.includes("no_active_primary"), noPrimary.ok ? "unexpected ok" : noPrimary.error);
    return finalize(checks);
  },

  async "task.put"(ctx) {
    const checks: CheckRecord[] = [];
    // seq=1 <= answered=10 so message is stored in SQLite without spawning an external LLM turn.
    const put = await ctx.desktop.call("task.put", {
      task: ctx.shared.taskId,
      through: 1,
      answered: 10,
      messages: [
        {
          seq: 1,
          text: "hello from blackbox harness",
          author: { kind: "person", id: "usr_blackbox_lin", email: "lin@example.com" },
        },
      ],
    });
    const d = put.ok ? asObj(put.result) : {};
    check(
      checks,
      "task_put_ok",
      put.ok && d.through === 1 && Array.isArray(d.present_slots) && d.present_slots.length >= 1,
      JSON.stringify(put.ok ? d : put.error),
    );

    const unk = await ctx.desktop.call("task.put", { task: "task-unknown-bb", through: 1, messages: [] });
    const ud = unk.ok ? asObj(unk.result) : {};
    check(checks, "task_put_unknown_task", unk.ok && ud.unknown === true && ud.gone === true, JSON.stringify(unk.ok ? ud : unk.error));
    return finalize(checks);
  },

  async "task.status"(ctx) {
    const checks: CheckRecord[] = [];
    const st = await ctx.desktop.call("task.status", { task: ctx.shared.taskId, all: true });
    const d = st.ok ? asObj(st.result) : {};
    check(checks, "task_status_active_ok", st.ok && d.state === "idle" && Array.isArray(d.slots) && d.slots.length >= 1, JSON.stringify(st.ok ? d : st.error));

    const gone = await ctx.desktop.call("task.status", { task: "task-unknown-bb" });
    check(checks, "task_status_gone_ok", gone.ok && asObj(gone.result).state === "gone", JSON.stringify(gone.ok ? gone.result : gone.error));
    return finalize(checks);
  },

  async "task.history"(ctx) {
    const checks: CheckRecord[] = [];
    const hist = await ctx.desktop.call("task.history", { task: ctx.shared.taskId });
    const d = hist.ok ? asObj(hist.result) : {};
    check(checks, "task_history_ok", hist.ok && d.start === 0 && typeof d.total === "number" && Array.isArray(d.entries), JSON.stringify(hist.ok ? d : hist.error));
    return finalize(checks);
  },

  async "task.diff"(ctx, spec) {
    const checks: CheckRecord[] = [];
    const res = await ctx.desktop.call("task.diff", { task: ctx.shared.taskId, uncommitted: true });
    check(checks, "task_diff_non_coding_refused", !res.ok && res.error.includes("no coding session takes part in this task here"), res.ok ? "unexpected ok" : res.error);
    return finalize(checks, spec.env_gate?.reason);
  },

  async "task.pull_request"(ctx, spec) {
    const checks: CheckRecord[] = [];
    const res = await ctx.desktop.call("task.pull_request", { task: ctx.shared.taskId, title: "Test" });
    check(checks, "task_pull_request_non_coding_refused", !res.ok && res.error.includes("no coding session takes part in this task here"), res.ok ? "unexpected ok" : res.error);
    return finalize(checks, spec.env_gate?.reason);
  },

  async "task.leave"(ctx) {
    const checks: CheckRecord[] = [];
    const lv = await ctx.desktop.call("task.leave", { task: ctx.shared.taskId });
    check(checks, "task_leave_ok", lv.ok, JSON.stringify(lv.ok ? lv.result : lv.error));

    const after = await ctx.desktop.call("task.status", { task: ctx.shared.taskId });
    check(checks, "task_leave_verified_gone", after.ok && asObj(after.result).state === "gone", JSON.stringify(after.ok ? after.result : after.error));

    const bad = await ctx.desktop.call("task.leave", {});
    check(checks, "task_leave_missing_task", !bad.ok && bad.error.includes("task is required"), bad.ok ? "unexpected ok" : bad.error);
    return finalize(checks);
  },

  async "task.login_answer"(ctx, spec) {
    const checks: CheckRecord[] = [];
    const res = await ctx.desktop.call("task.login_answer", { login: "nonexistent-login", cancel: true });
    check(checks, "task_login_answer_no_such_login", res.ok && asObj(res.result).error === "no_such_login", JSON.stringify(res.ok ? res.result : res.error));
    return finalize(checks, spec.env_gate?.reason);
  },

  async "task.read"(ctx, spec) {
    const checks: CheckRecord[] = [];
    const res = await ctx.desktop.call("task.read", { task: "CHAT/nonexistent.000001" });
    check(checks, "task_read_unknown_refused", !res.ok && res.error.includes("no Task"), res.ok ? "unexpected ok" : res.error);
    return finalize(checks, spec.env_gate?.reason);
  },

  async "task.say"(ctx, spec) {
    const checks: CheckRecord[] = [];
    const res = await ctx.desktop.call("task.say", { task: "CHAT/nonexistent.000001", text: "hi", key: "k1" });
    check(checks, "task_say_unknown_refused", !res.ok && res.error.includes("no Task"), res.ok ? "unexpected ok" : res.error);
    return finalize(checks, spec.env_gate?.reason);
  },

  async "task.posted_file"(ctx, spec) {
    const checks: CheckRecord[] = [];
    const res = await ctx.desktop.call("task.posted_file", { task: ctx.shared.taskId, key: "missing-key", index: 0, offset: 0 });
    check(checks, "task_posted_file_no_such_post", res.ok && asObj(res.result).missing === "no such post", JSON.stringify(res.ok ? res.result : res.error));
    return finalize(checks, spec.env_gate?.reason);
  },

  // ── 8. Device & Client Controls (3) ─────────────────────────────────────────
  async device_access(ctx) {
    const checks: CheckRecord[] = [];
    const toRead = await ctx.desktop.call("device_access", { access: "read" });
    const dr = toRead.ok ? asObj(toRead.result) : {};
    check(checks, "device_access_set_read_ok", toRead.ok && dr.access === "read" && dr.allows_operations === false, JSON.stringify(toRead.ok ? dr : toRead.error));

    const execBlocked = await ctx.desktop.call("exec", { command: "echo blocked" });
    check(checks, "device_access_read_blocks_exec", !execBlocked.ok && isExactScopedReadOnlyRefusalError("exec", execBlocked.error), execBlocked.ok ? "unexpected ok" : execBlocked.error);

    const readAllowed = await ctx.desktop.call("stat", { path: "hello.txt" });
    check(checks, "device_access_read_allows_stat", readAllowed.ok, JSON.stringify(readAllowed.ok ? readAllowed.result : readAllowed.error));

    const toFull = await ctx.desktop.call("device_access", { access: "full" });
    const df = toFull.ok ? asObj(toFull.result) : {};
    check(checks, "device_access_restore_full_ok", toFull.ok && df.access === "full" && df.allows_operations === true, JSON.stringify(toFull.ok ? df : toFull.error));

    const nonDev = await ctx.workload.call("device_access", { access: "read" });
    check(checks, "device_access_non_device_refused", !nonDev.ok && nonDev.error.includes("--device"), nonDev.ok ? "unexpected ok" : nonDev.error);
    return finalize(checks);
  },

  async account_source(ctx) {
    const checks: CheckRecord[] = [];
    const ok = await ctx.desktop.call("account_source", { runtime: "codex", source: "local", by: "lin@example.com" });
    const d = ok.ok ? asObj(ok.result) : {};
    check(checks, "account_source_local_ok", ok.ok && d.workspace === "ws-blackbox" && d.runtime === "codex" && d.source === "local" && typeof d.signed_in === "boolean", JSON.stringify(ok.ok ? d : ok.error));

    const badSrc = await ctx.desktop.call("account_source", { runtime: "codex", source: "workspace", by: "lin@example.com" });
    check(checks, "account_source_non_local_refused", !badSrc.ok && badSrc.error.includes("only the local sign-in"), badSrc.ok ? "unexpected ok" : badSrc.error);

    const badRt = await ctx.desktop.call("account_source", { runtime: "not-a-runtime", source: "local" });
    check(checks, "account_source_unknown_runtime", !badRt.ok && badRt.error.includes("unknown runtime"), badRt.ok ? "unexpected ok" : badRt.error);
    return finalize(checks);
  },

  async client_mcp(ctx) {
    const checks: CheckRecord[] = [];
    const ok = await ctx.desktop.call("client_mcp", {
      server: "mac-apps",
      message: { jsonrpc: "2.0", id: 7, method: "tools/list", params: {} },
    });
    const msg = ok.ok ? asObj(asObj(ok.result).message) : {};
    const inner = asObj(msg.result);
    check(
      checks,
      "client_mcp_proxy_ok",
      ok.ok && msg.id === 7 && inner.server === "mac-apps" && ctx.mainMcp.requests.length >= 1,
      JSON.stringify(ok.ok ? ok.result : ok.error),
    );

    const badSrv = await ctx.desktop.call("client_mcp", { server: "unknown-srv", message: { jsonrpc: "2.0", id: 1 } });
    check(checks, "client_mcp_unknown_server", !badSrv.ok && badSrv.error.includes("not served by this device"), badSrv.ok ? "unexpected ok" : badSrv.error);

    const badMsg = await ctx.desktop.call("client_mcp", { server: "mac-apps", message: "not-an-object" });
    check(checks, "client_mcp_non_object_message", !badMsg.ok && badMsg.error.includes("JSON-RPC object"), badMsg.ok ? "unexpected ok" : badMsg.error);
    return finalize(checks);
  },

  // ── 9. Runtime Probe (1) ────────────────────────────────────────────────────
  async runtime_probe(ctx) {
    const checks: CheckRecord[] = [];
    const beforeMeta = ctx.desktop.metadataFrames.length;
    const ok = await ctx.desktop.call("runtime_probe", {});
    const d = ok.ok ? asObj(ok.result) : {};
    check(checks, "runtime_probe_ok", ok.ok && Array.isArray(d.runtimes) && ctx.desktop.metadataFrames.length > beforeMeta, JSON.stringify(ok.ok ? { count: (d.runtimes as unknown[])?.length } : ok.error));

    const partial = await ctx.desktop.call("runtime_probe", { provider: "codex" });
    check(checks, "runtime_probe_requires_pair", !partial.ok && partial.error.includes("must be provided together"), partial.ok ? "unexpected ok" : partial.error);

    const bad = await ctx.desktop.call("runtime_probe", { provider: "nonexistent-provider" });
    check(checks, "runtime_probe_unsupported_provider", !bad.ok && bad.error.includes("unsupported runtime provider"), bad.ok ? "unexpected ok" : bad.error);
    return finalize(checks);
  },

  // ── 10. Meeting Runtime (5) ─────────────────────────────────────────────────
  async meeting_session_status(ctx) {
    const checks: CheckRecord[] = [];
    const before = await ctx.desktop.call("meeting_session_status", { meeting_id: ctx.shared.meetingId });
    const bd = before.ok ? asObj(before.result) : {};
    check(checks, "meeting_status_none_ok", before.ok && bd.status === "none" && bd.join_idempotent === true, JSON.stringify(before.ok ? bd : before.error));

    const unconf = await ctx.workload.call("meeting_session_status", { meeting_id: ctx.shared.meetingId });
    const ud = unconf.ok ? asObj(unconf.result) : {};
    check(checks, "meeting_status_unconfigured_ok", unconf.ok && ud.status === "unavailable" && ud.reason === "not_configured", JSON.stringify(unconf.ok ? ud : unconf.error));

    const missing = await ctx.desktop.call("meeting_session_status", {});
    check(checks, "meeting_status_missing_id", !missing.ok && missing.error.includes("meeting_id is required"), missing.ok ? "unexpected ok" : missing.error);
    return finalize(checks);
  },

  async meeting_join(ctx) {
    const checks: CheckRecord[] = [];
    const join = await ctx.desktop.call("meeting_join", {
      meeting_id: ctx.shared.meetingId,
      meet_url: "https://meet.example.invalid/bb-room",
      runtime_token: ctx.shared.meetingToken,
    });
    const d = join.ok ? asObj(join.result) : {};
    check(checks, "meeting_join_ok", join.ok && d.accepted === true && typeof d.session === "string", JSON.stringify(join.ok ? d : join.error));

    const live = await ctx.desktop.call("meeting_session_status", { meeting_id: ctx.shared.meetingId });
    check(checks, "meeting_join_verified_live", live.ok && asObj(live.result).status === "live", JSON.stringify(live.ok ? live.result : live.error));

    const bad = await ctx.desktop.call("meeting_join", { meeting_id: "m-no-url" });
    check(checks, "meeting_join_missing_url", !bad.ok && bad.error.includes("meet_url is required"), bad.ok ? "unexpected ok" : bad.error);
    return finalize(checks);
  },

  async meeting_send_chat(ctx) {
    const checks: CheckRecord[] = [];
    const sent = await ctx.desktop.call("meeting_send_chat", {
      meeting_id: ctx.shared.meetingId,
      message_id: "msg-bb-1",
      text: "hello meeting from blackbox",
    });
    check(checks, "meeting_send_chat_ok", sent.ok && asObj(sent.result).sent === true, JSON.stringify(sent.ok ? sent.result : sent.error));

    const unknown = await ctx.desktop.call("meeting_send_chat", {
      meeting_id: "meeting-unknown",
      message_id: "msg-2",
      text: "hi",
    });
    check(checks, "meeting_send_chat_unknown_session", !unknown.ok && unknown.error.includes("no active meetnative session"), unknown.ok ? "unexpected ok" : unknown.error);
    return finalize(checks);
  },

  async meeting_artifact_read(ctx) {
    const checks: CheckRecord[] = [];
    let streamedOk = false;
    let streamedDetail = "callback did not trigger meeting_runtime_event";

    // Intercept Station's outbound `meeting_runtime_event` callback and call `meeting_artifact_read`
    // while the opaque capability ref is live!
    ctx.desktop.setOutboundHandler("meeting_runtime_event", async (_method, params) => {
      const event = asObj(params.event);
      const artifacts = Array.isArray(event.artifacts) ? (event.artifacts as Array<Record<string, unknown>>) : [];
      const first = artifacts[0] ?? {};
      const sourceRef = String(first.source_ref ?? "");
      const sourceSize = Number(first.source_size ?? -1);
      if (!sourceRef || sourceSize !== ctx.artifactBytes.length) {
        streamedDetail = `unexpected artifact authorization: ${JSON.stringify(first)}`;
        return { accepted: true };
      }
      const readRes = await ctx.desktop.callReadStream("meeting_artifact_read", {
        meeting_id: ctx.shared.meetingId,
        source_ref: sourceRef,
        expected_size: sourceSize,
        max_bytes: sourceSize,
      });
      streamedOk =
        readRes.ok &&
        readRes.bytes.equals(ctx.artifactBytes) &&
        readRes.chunks >= 2 &&
        readRes.binaryChunks >= 2 &&
        asObj(readRes.result).size === ctx.artifactBytes.length;
      streamedDetail = `ok=${readRes.ok} len=${readRes.bytes.length}/${ctx.artifactBytes.length} chunks=${readRes.chunks} binChunks=${readRes.binaryChunks} err=${readRes.error ?? ""}`;
      return { accepted: true };
    });

    const callbackUrl = ctx.meetNative.getCallbackUrl(ctx.shared.meetingId);
    if (callbackUrl) {
      const cbRes = await ctx.meetNative.emitArtifactEvent(
        ctx.shared.meetingId,
        ctx.shared.meetingToken,
        ctx.artifactPath,
      );
      check(checks, "meeting_callback_accepted_202", cbRes.status === 202, `status=${cbRes.status} body=${JSON.stringify(cbRes.body)}`);
      check(checks, "meeting_artifact_read_0x02_stream_ok", streamedOk, streamedDetail);
    } else {
      check(checks, "meeting_callback_accepted_202", false, `no callbackUrl registered for meeting ${ctx.shared.meetingId}`);
      check(checks, "meeting_artifact_read_0x02_stream_ok", false, streamedDetail);
    }

    const badRef = await ctx.desktop.call("meeting_artifact_read", {
      meeting_id: ctx.shared.meetingId,
      source_ref: "mart_expired_or_unknown",
      expected_size: 10,
      max_bytes: 10,
    });
    check(checks, "meeting_artifact_read_unknown_ref", !badRef.ok && badRef.error.includes("unknown or expired meeting artifact reference"), badRef.ok ? "unexpected ok" : badRef.error);
    return finalize(checks);
  },

  async meeting_leave(ctx) {
    const checks: CheckRecord[] = [];
    const lv = await ctx.desktop.call("meeting_leave", { meeting_id: ctx.shared.meetingId });
    check(checks, "meeting_leave_ok", lv.ok, JSON.stringify(lv.ok ? lv.result : lv.error));

    const lvAgain = await ctx.desktop.call("meeting_leave", { meeting_id: ctx.shared.meetingId });
    check(checks, "meeting_leave_second_refused", !lvAgain.ok && lvAgain.error.includes("no active meetnative session"), lvAgain.ok ? "unexpected ok" : lvAgain.error);
    return finalize(checks);
  },

  // ── 11. Local File Index (1) ────────────────────────────────────────────────
  async read_ref(ctx) {
    const checks: CheckRecord[] = [];
    const buildParams = (conn: FakeSalixConnection, lfi: LocalFileIndexFixture) => ({
      local_file_ref: lfi.ref,
      owner_user_id: conn.identity.owner_user_id,
      stable_device_id: conn.identity.device_id,
      connector_run_id: conn.identity.connector_run_id,
      connection_generation: conn.identity.connection_generation,
      canonical_message_id: "msg_bb_lfi_1",
      expected_max_bytes: lfi.bytes.length,
      stream_lease_ms: 60_000,
    });

    const desk = await ctx.desktop.callReadStream("read_ref", buildParams(ctx.desktop, ctx.lfiDesktop));
    const deskSha = createHash("sha256").update(desk.bytes).digest("hex");
    check(
      checks,
      "read_ref_desktop_0x02_binary_ok",
      desk.ok && deskSha === ctx.lfiDesktop.sha256 && desk.chunks >= 2 && desk.binaryChunks >= 2 && asObj(desk.result).size === ctx.lfiDesktop.bytes.length,
      `ok=${desk.ok} len=${desk.bytes.length}/${ctx.lfiDesktop.bytes.length} binChunks=${desk.binaryChunks} err=${desk.error ?? ""}`,
    );

    const scoped = await ctx.scoped.callReadStream("read_ref", buildParams(ctx.scoped, ctx.lfiScoped));
    const scopedSha = createHash("sha256").update(scoped.bytes).digest("hex");
    check(
      checks,
      "read_ref_scoped_readonly_permitted",
      scoped.ok && scopedSha === ctx.lfiScoped.sha256 && scoped.binaryChunks >= 2,
      `ok=${scoped.ok} len=${scoped.bytes.length}/${ctx.lfiScoped.bytes.length} err=${scoped.error ?? ""}`,
    );

    const badRef = await ctx.desktop.call("read_ref", {
      ...buildParams(ctx.desktop, ctx.lfiDesktop),
      local_file_ref: "lfi1_bad",
    });
    check(checks, "read_ref_invalid_ref_rejected", !badRef.ok && badRef.error.includes("local attachment request rejected"), badRef.ok ? "unexpected ok" : badRef.error);

    const badGen = await ctx.desktop.call("read_ref", {
      ...buildParams(ctx.desktop, ctx.lfiDesktop),
      connection_generation: ctx.desktop.identity.connection_generation + 99,
    });
    check(checks, "read_ref_stale_generation_unavailable", !badGen.ok && badGen.error.includes("local attachment unavailable"), badGen.ok ? "unexpected ok" : badGen.error);
    return finalize(checks);
  },
};

/**
 * Deterministic execution order for all 57 methods so stateful lifecycles
 * (process_start -> write/tail -> stop, quiesce -> archive -> resume -> release,
 * station_identity -> place, station_profiles -> task.invite -> put/status/history -> leave,
 * meeting_status -> join -> chat/artifact_read -> leave) execute cleanly in order.
 */
export const EXECUTION_ORDER: readonly string[] = [
  // Exec & FS (11)
  "exec",
  "read",
  "write",
  "delete",
  "stat",
  "list",
  "glob",
  "grep",
  "find_files",
  "read_stream",
  "write_stream",
  // Managed processes (5)
  "process_start",
  "process_list",
  "process_write",
  "process_tail",
  "process_stop",
  // Network & LAN gateway (5)
  "http_request",
  "lan_http_request",
  "udp_request",
  "lan_script",
  "lan_tcp_dial",
  // Screen / Computer Use / Mobile (5)
  "computer_use",
  "live_control",
  "android",
  "screen_links",
  "screen",
  // Station placement / profiles / mesh (4) — run station_profiles before task.invite, identity before place
  "station_profiles",
  "station_identity",
  "station_place",
  "station_mesh",
  // Tasks (11)
  "task.invite",
  "task.put",
  "task.status",
  "task.history",
  "task.diff",
  "task.pull_request",
  "task.leave",
  "task.login_answer",
  "task.read",
  "task.say",
  "task.posted_file",
  // Device & client controls (3)
  "device_access",
  "account_source",
  "client_mcp",
  // Runtime probe (1)
  "runtime_probe",
  // Meeting runtime (5)
  "meeting_session_status",
  "meeting_join",
  "meeting_send_chat",
  "meeting_artifact_read",
  "meeting_leave",
  // Local file index (1)
  "read_ref",
  // Workload lifecycle & durable archive (6) — run release VERY LAST because release permanently parks workload!
  "cloud_runtime_quiesce",
  "archive_export",
  "archive_status",
  "archive_cancel",
  "cloud_runtime_resume",
  "cloud_runtime_release",
];

const WORKLOAD_PROFILE_METHODS: ReadonlySet<string> = new Set([
  "android",
  "screen_links",
  "screen",
  "cloud_runtime_quiesce",
  "archive_export",
  "archive_status",
  "archive_cancel",
  "cloud_runtime_resume",
  "cloud_runtime_release",
  "station_identity",
  "station_place",
  "device_access",
  "meeting_session_status",
]);

const SCOPED_PROFILE_METHODS: ReadonlySet<string> = new Set([
  "exec",
  "write",
  "glob",
  "write_stream",
  "process_list",
  "station_mesh",
  "read_ref",
]);

export type RequiredProfiles = {
  desktop: boolean;
  workload: boolean;
  scoped: boolean;
  authReject: boolean;
};

/**
 * Determines the minimal set of Station profiles needed for a run.
 * Full-suite runs (`only === undefined`) spawn all 4 profiles (`desktop_instance`,
 * `workload`, `scoped_readonly`, `auth_rejected`). Subset runs (`--only ...`) spawn
 * only the profiles actually exercised by the selected methods.
 */
export function requiredProfilesForMethods(only?: ReadonlySet<string>): RequiredProfiles {
  if (!only) {
    return { desktop: true, workload: true, scoped: true, authReject: true };
  }
  let workload = false;
  let scoped = false;
  for (const method of only) {
    if (WORKLOAD_PROFILE_METHODS.has(method)) workload = true;
    if (SCOPED_PROFILE_METHODS.has(method)) scoped = true;
  }
  return {
    desktop: only.size > 0,
    workload,
    scoped,
    authReject: false,
  };
}

export function isUnsupportedPlatformLiveControlCapabilityValid(value: unknown): boolean {
  return typeof value === "boolean" && !value;
}

export function validateManifestAndScenarios(manifest: Manifest): void {
  if (manifest.total_methods !== 57 || manifest.methods.length !== 57) {
    throw new Error(`manifest must contain exactly 57 methods (got ${manifest.methods.length})`);
  }
  const manifestSet = new Set(manifest.methods.map((m) => m.method));
  if (manifestSet.size !== 57) {
    throw new Error("manifest contains duplicate method keys");
  }
  const scenarioSet = new Set(Object.keys(SCENARIOS));
  const orderSet = new Set(EXECUTION_ORDER);
  for (const name of manifestSet) {
    if (!scenarioSet.has(name)) throw new Error(`missing scenario for manifest method: ${name}`);
    if (!orderSet.has(name)) throw new Error(`missing EXECUTION_ORDER entry for manifest method: ${name}`);
  }
  if (scenarioSet.size !== 57 || orderSet.size !== 57) {
    throw new Error(`scenario/order mismatch: scenarios=${scenarioSet.size} order=${orderSet.size}`);
  }
  const workloadOnlyCount = manifest.methods.filter((m) => m.workload_only).length;
  if (workloadOnlyCount !== 8) {
    throw new Error(`expected 8 workload_only methods, got ${workloadOnlyCount}`);
  }
}
