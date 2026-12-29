// Unit and end-to-end contract tests for black-box `--station-cmd`, `--only` profile
// selection, exact-PID teardown (zero orphans), and CI scoreboard verification.
// Uses strictly event-driven OS process/socket signals (zero JS timers or src/** imports).
import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { chmodSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { request as httpRequest } from "node:http";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { FakeSalixServer } from "./fake-salix.ts";
import {
  BLACKBOX_INSTANCE_ENV,
  buildCommand,
  DEFAULT_STATION_MAIN,
  matchesInstanceOwnership,
  splitCommand,
  type InstanceOwnershipContext,
} from "./launcher.ts";
import {
  isUnsupportedPlatformLiveControlCapabilityValid,
  requiredProfilesForMethods,
} from "./scenarios.ts";
import {
  attachStationExitWatcher,
  classifyMethodOutcome,
  collectProtocolErrors,
  evaluateProtocolChecks,
  extractDeclaredMetadata,
} from "./run.ts";
import {
  isExactMethodNotImplementedError,
  isExactScopedReadOnlyRefusalError,
  isNodeCommand,
  parseVerifyCliArgs,
  verifyScoreboard,
} from "./verify-scoreboard.ts";

const HERE = dirname(fileURLToPath(import.meta.url));
const RUN_TS = join(HERE, "run.ts");

function pidAlive(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    return (error as NodeJS.ErrnoException).code === "EPERM";
  }
}

function runNodeScript(
  args: string[],
  env: NodeJS.ProcessEnv,
): Promise<{ code: number | null; signal: NodeJS.Signals | null; stdout: string; stderr: string }> {
  return new Promise((resolve, reject) => {
    execFile(process.execPath, args, { env, encoding: "utf8", maxBuffer: 8 * 1024 * 1024 }, (err, stdout, stderr) => {
      if (!err) {
        resolve({ code: 0, signal: null, stdout, stderr });
        return;
      }
      const execErr = err as NodeJS.ErrnoException & { code?: number | string; signal?: NodeJS.Signals | null };
      if (typeof execErr.code === "number" || execErr.signal) {
        resolve({
          code: typeof execErr.code === "number" ? execErr.code : null,
          signal: execErr.signal ?? null,
          stdout,
          stderr,
        });
        return;
      }
      reject(err);
    });
  });
}

// Standalone non-Node RFC-6455 WebSocket stub imitating `comma-station-pion connect ...`.
// Implements connected handshake, metadata, heartbeat, and `stat` over loopback TCP,
// records its exact argv + PIDs, and spawns a detached child process to prove orphan cleanup.
const FAKE_PION_STATION_PY = `#!/usr/bin/env python3
import base64
import hashlib
import json
import os
import signal
import socket
import stat as stat_mod
import struct
import subprocess
import sys
from urllib.parse import urlparse

def parse_args(argv):
    opts = {}
    i = 0
    while i < len(argv):
        a = argv[i]
        if a.startswith("--") and i + 1 < len(argv):
            opts[a[2:]] = argv[i + 1]
            i += 2
        else:
            i += 1
    return opts

def recv_exact(sock, rx_buf, n):
    while len(rx_buf) < n:
        chunk = sock.recv(4096)
        if not chunk:
            raise EOFError("socket closed")
        rx_buf.extend(chunk)
    out = bytes(rx_buf[:n])
    del rx_buf[:n]
    return out

def send_ws_frame(sock, opcode, payload):
    mask = b"\\x13\\x37\\x42\\x99"
    length = len(payload)
    header = bytearray([0x80 | (opcode & 0x0F)])
    if length < 126:
        header.append(0x80 | length)
    elif length < 65536:
        header.append(0x80 | 126)
        header.extend(struct.pack("!H", length))
    else:
        header.append(0x80 | 127)
        header.extend(struct.pack("!Q", length))
    header.extend(mask)
    masked = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
    sock.sendall(bytes(header) + masked)

def recv_ws_frame(sock, rx_buf):
    b1, b2 = recv_exact(sock, rx_buf, 2)
    opcode = b1 & 0x0F
    masked = (b2 & 0x80) != 0
    length = b2 & 0x7F
    if length == 126:
        (length,) = struct.unpack("!H", recv_exact(sock, rx_buf, 2))
    elif length == 127:
        (length,) = struct.unpack("!Q", recv_exact(sock, rx_buf, 8))
    mask = recv_exact(sock, rx_buf, 4) if masked else None
    payload = recv_exact(sock, rx_buf, length)
    if mask is not None:
        payload = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
    return opcode, payload

def handle_stat(root_dir, params):
    rel = str(params.get("path", "."))
    target = os.path.normpath(os.path.join(root_dir, rel))
    try:
        st = os.stat(target)
    except FileNotFoundError:
        return None, f"ENOENT: no such file or directory, stat '{target}'"
    kind = "dir" if stat_mod.S_ISDIR(st.st_mode) else "file"
    return {
        "path": rel,
        "kind": kind,
        "size": st.st_size,
        "mode": oct(stat_mod.S_IMODE(st.st_mode)),
        "modified_at": int(st.st_mtime * 1000),
    }, None

def main():
    opts = parse_args(sys.argv[1:])
    # Spawn a detached child process (new session) that stays blocked without timers
    # so launcher.ts must reap it strictly via inherited instance env markers on stop().
    detached = subprocess.Popen(
        [sys.executable, "-c", "import signal; signal.pause()"],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
    )
    record_path = os.environ.get("BB_FAKE_PION_RECORD")
    if record_path:
        with open(record_path, "w", encoding="utf-8") as fh:
            json.dump(
                {
                    "argv": sys.argv,
                    "station_pid": os.getpid(),
                    "child_pid": detached.pid,
                    "instance_id": os.environ.get("COMMA_BLACKBOX_INSTANCE_ID", ""),
                },
                fh,
            )

    parsed = urlparse(opts["server"])
    host = parsed.hostname or "127.0.0.1"
    port = parsed.port or 80
    token = opts["token"]
    root_dir = opts["root"]

    sock = socket.create_connection((host, port))
    ws_key = base64.b64encode(b"fake-pion-ws-key").decode("ascii")
    req = (
        f"GET /v1/connect HTTP/1.1\\r\\n"
        f"Host: {host}:{port}\\r\\n"
        f"Upgrade: websocket\\r\\n"
        f"Connection: Upgrade\\r\\n"
        f"Sec-WebSocket-Key: {ws_key}\\r\\n"
        f"Sec-WebSocket-Version: 13\\r\\n"
        f"Authorization: Bearer {token}\\r\\n"
        f"\\r\\n"
    )
    sock.sendall(req.encode("utf-8"))

    resp = bytearray()
    while b"\\r\\n\\r\\n" not in resp:
        chunk = sock.recv(4096)
        if not chunk:
            raise RuntimeError("EOF during WS upgrade")
        resp.extend(chunk)
    head, leftover = bytes(resp).split(b"\\r\\n\\r\\n", 1)
    rx_buf = bytearray(leftover)
    status_line = head.split(b"\\r\\n", 1)[0].decode("latin1")
    if " 101 " not in status_line:
        raise RuntimeError(f"unexpected WS upgrade response: {status_line}")

    expected_accept = base64.b64encode(
        hashlib.sha1((ws_key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode("ascii")).digest()
    ).decode("ascii")
    if expected_accept.encode("ascii") not in head:
        raise RuntimeError("missing Sec-WebSocket-Accept")

    def on_term(_sig, _frame):
        try:
            sock.close()
        except Exception:
            pass
        sys.exit(0)

    signal.signal(signal.SIGTERM, on_term)

    # Read connected handshake then publish metadata
    opcode, payload = recv_ws_frame(sock, rx_buf)
    if opcode != 1:
        raise RuntimeError(f"expected text connected frame, got opcode={opcode}")
    msg = json.loads(payload.decode("utf-8"))
    if msg.get("type") != "connected":
        raise RuntimeError(f"expected connected frame, got {msg}")

    caps = {"scope": "full"}
    fake_engine = os.environ.get("BB_FAKE_PION_ENGINE")
    if fake_engine:
        caps["engine"] = fake_engine
    fake_declared = os.environ.get("BB_FAKE_PION_DECLARED_METHODS")
    if fake_declared is not None:
        caps["implemented_methods"] = [m for m in fake_declared.split(",") if m]
    send_ws_frame(sock, 1, json.dumps({"type": "metadata", "capabilities": caps}).encode("utf-8"))

    while True:
        try:
            opcode, payload = recv_ws_frame(sock, rx_buf)
        except EOFError:
            break
        if opcode == 8:
            break
        if opcode == 9:
            send_ws_frame(sock, 10, payload)
            continue
        if opcode != 1:
            continue
        frame = json.loads(payload.decode("utf-8"))
        ftype = frame.get("type")
        if ftype == "heartbeat":
            send_ws_frame(sock, 1, json.dumps({"type": "heartbeat"}).encode("utf-8"))
        elif ftype == "request" and frame.get("method") == "stat":
            res, err = handle_stat(root_dir, frame.get("params") or {})
            if err is not None:
                reply = {"id": frame.get("id"), "type": "error", "error": err}
            else:
                reply = {"id": frame.get("id"), "type": "response", "result": res}
            send_ws_frame(sock, 1, json.dumps(reply).encode("utf-8"))
        elif ftype == "request":
            req_method = frame.get("method")
            override_err = os.environ.get("BB_FAKE_PION_READ_ERROR") if req_method == "read" else None
            reply = {
                "id": frame.get("id"),
                "type": "error",
                "error": override_err if override_err else f"{req_method}: method not implemented",
            }
            send_ws_frame(sock, 1, json.dumps(reply).encode("utf-8"))

if __name__ == "__main__":
    main()
`;

test("splitCommand handles quotes, spaces in paths, empty quoted args, and rejects unclosed quotes", () => {
  assert.deepEqual(
    splitCommand(`"/opt/my dir/comma-station-pion" connect --label 'two words' --empty "" --server {server}`),
    ["/opt/my dir/comma-station-pion", "connect", "--label", "two words", "--empty", "", "--server", "{server}"],
  );
  assert.throws(() => splitCommand("   "), /must not be empty/);
  assert.throws(() => splitCommand(`"/unclosed/path --server {server}`), /unclosed quote/);
});

test("buildCommand substitutes all six placeholders and preserves spaces in vars", () => {
  const vars = {
    app: "/tmp/bb dir/app",
    data: "/tmp/bb dir/data",
    server: "https://salix.example.invalid/connect-base",
    token: "tok_abc_123",
    root: "/tmp/bb dir/workspace root",
    name: "bb-desktop_instance",
  };

  const withPlaceholders = buildCommand(
    `"/opt/pion bin/comma-station-pion" connect --server {server} --token={token} --root {root} --data-dir {data} --app-dir {app} --name '{name}'`,
    ["run", "--app", vars.app],
    vars,
  );
  assert.equal(withPlaceholders.program, "/opt/pion bin/comma-station-pion");
  assert.deepEqual(withPlaceholders.args, [
    "connect",
    "--server",
    vars.server,
    `--token=${vars.token}`,
    "--root",
    vars.root,
    "--data-dir",
    vars.data,
    "--app-dir",
    vars.app,
    "--name",
    vars.name,
  ]);

  const withoutPlaceholders = buildCommand(`"/opt/pion bin/comma-station-pion" --flag`, ["run", "--port", "0"], vars);
  assert.equal(withoutPlaceholders.program, "/opt/pion bin/comma-station-pion");
  assert.deepEqual(withoutPlaceholders.args, ["--flag", "run", "--port", "0"]);

  const fallbackDefault = buildCommand(undefined, ["run", "--port", "0"], vars);
  assert.equal(fallbackDefault.program, process.execPath);
  assert.deepEqual(fallbackDefault.args, [DEFAULT_STATION_MAIN, "run", "--port", "0"]);
});

test("requiredProfilesForMethods avoids spawning extraneous profiles in --only subset mode", () => {
  assert.deepEqual(requiredProfilesForMethods(undefined), {
    desktop: true,
    workload: true,
    scoped: true,
    authReject: true,
  });
  assert.deepEqual(requiredProfilesForMethods(new Set(["stat"])), {
    desktop: true,
    workload: false,
    scoped: false,
    authReject: false,
  });
  assert.deepEqual(requiredProfilesForMethods(new Set(["exec"])), {
    desktop: true,
    workload: false,
    scoped: true,
    authReject: false,
  });
  assert.deepEqual(requiredProfilesForMethods(new Set(["station_identity"])), {
    desktop: true,
    workload: true,
    scoped: false,
    authReject: false,
  });
});

test("run.ts --station-cmd with external non-Node binary and --only stat substitutes placeholders, spawns only desktop_instance, and leaves zero orphans", async () => {
  const work = mkdtempSync(join(tmpdir(), "comma-bb-ext-cmd-"));
  const binDir = join(work, "fake pion dir");
  const fakeBin = join(binDir, "comma-station-pion");
  const recordPath = join(work, "recorded-run.json");
  const scoreboardPath = join(work, "scoreboard.json");
  const logPath = join(work, "run.log");

  mkdirSync(binDir, { recursive: true });
  writeFileSync(fakeBin, FAKE_PION_STATION_PY, { encoding: "utf8", mode: 0o755 });
  chmodSync(fakeBin, 0o755);

  try {
    const stationCmd = `"${fakeBin}" connect --server {server} --token {token} --root {root} --data-dir {data} --app-dir {app} --name {name}`;
    const res = await runNodeScript(
      [RUN_TS, "--station-cmd", stationCmd, "--only", "stat", "--out", scoreboardPath, "--log", logPath],
      {
        ...process.env,
        BB_FAKE_PION_RECORD: recordPath,
      },
    );

    assert.equal(res.code, 0, `run.ts exited with ${String(res.code)}\nstdout:\n${res.stdout}\nstderr:\n${res.stderr}`);

    const scoreboard = JSON.parse(readFileSync(scoreboardPath, "utf8")) as {
      schema_version: number;
      total: number;
      executed: number;
      passed: number;
      failed: number;
      skipped: number;
      spawned_stations: Array<{ profile: string; pid: number; command: string }>;
      protocol_checks: {
        out_of_process_verified: boolean;
        heartbeat_ok: boolean;
        malformed_frames: number;
        protocol_errors: string[];
        all_passed: boolean;
      };
      methods: Array<{ method: string; status: string; executed: boolean }>;
    };

    assert.equal(scoreboard.schema_version, 1);
    assert.equal(scoreboard.total, 57);
    assert.equal(scoreboard.executed, 1);
    assert.equal(scoreboard.passed, 1);
    assert.equal(scoreboard.failed, 0);
    assert.equal(scoreboard.skipped, 56);
    assert.equal(scoreboard.protocol_checks.all_passed, true);
    assert.equal(scoreboard.protocol_checks.out_of_process_verified, true);
    assert.equal(scoreboard.protocol_checks.heartbeat_ok, true);
    assert.equal(scoreboard.protocol_checks.malformed_frames, 0);
    assert.deepEqual(scoreboard.protocol_checks.protocol_errors, []);

    // Must spawn ONLY desktop_instance (no workload, scoped_readonly, or auth_rejected).
    assert.equal(scoreboard.spawned_stations.length, 1);
    assert.equal(scoreboard.spawned_stations[0]!.profile, "desktop_instance");

    const statReport = scoreboard.methods.find((m) => m.method === "stat");
    assert.ok(statReport);
    assert.equal(statReport.status, "passed");
    assert.equal(statReport.executed, true);

    // Verify exact argv placeholder substitution received by the external binary.
    const recorded = JSON.parse(readFileSync(recordPath, "utf8")) as {
      argv: string[];
      station_pid: number;
      child_pid: number;
      instance_id: string;
    };
    assert.match(recorded.instance_id, /^comma-station-bb-desktop_instance-.+-\d+-\d+$/);
    assert.equal(recorded.argv[0], fakeBin);
    assert.equal(recorded.argv[1], "connect");
    const argMap = new Map<string, string>();
    for (let i = 2; i < recorded.argv.length - 1; i += 2) {
      argMap.set(recorded.argv[i]!, recorded.argv[i + 1]!);
    }
    assert.match(argMap.get("--server") ?? "", /^http:\/\/127\.0\.0\.1:\d+$/);
    assert.equal(argMap.get("--token"), "tok_desk_blackbox_00000001");
    assert.ok((argMap.get("--root") ?? "").endsWith("/workspace"));
    assert.ok((argMap.get("--data-dir") ?? "").endsWith("/data"));
    assert.ok((argMap.get("--app-dir") ?? "").endsWith("/app"));
    assert.equal(argMap.get("--name"), "bb-desktop_instance");
    for (const val of argMap.values()) {
      assert.equal(/\{(app|data|server|token|root|name)\}/.test(val), false, `unsubstituted placeholder in ${val}`);
    }

    // Verify exact-PID cleanup: neither the fake external binary nor its detached child remains alive.
    assert.equal(recorded.station_pid, scoreboard.spawned_stations[0]!.pid);
    assert.equal(pidAlive(recorded.station_pid), false, `station pid ${recorded.station_pid} leaked`);
    assert.equal(pidAlive(recorded.child_pid), false, `detached child pid ${recorded.child_pid} leaked`);
  } finally {
    rmSync(work, { recursive: true, force: true });
  }
});

test("matchesInstanceOwnership rejects bystander cmdlines containing workDir or dataDir and requires strict instance ownership", () => {
  const workDir = "/tmp/comma-station-bb-desktop_instance-AbC123";
  const ctx: InstanceOwnershipContext = {
    dataDir: `${workDir}/data`,
    homeDir: `${workDir}/home`,
    instanceId: "bb-desktop_instance-4242-00000000-0000-4000-8000-000000000001",
    stationPid: 50001,
    stationAlive: true,
    verifiedRunnerPids: new Set([50002]),
    recordedRunnerPids: new Set([50003]),
  };

  // Bystander processes whose cmdline mentions workDir, a prefix-colliding path
  // (`database.txt`), or even `data/debug.log` without instance env markers, parentage,
  // or recorded comma-runner identity: MUST NOT match.
  assert.equal(
    matchesInstanceOwnership(
      {
        pid: 60001,
        ppid: 1,
        cmdline: `cat ${workDir}/notes.txt`,
        envEntries: ["HOME=/home/other", "PATH=/usr/bin"],
        psEnvLine: `cat ${workDir}/notes.txt HOME=/home/other`,
      },
      ctx,
    ),
    false,
  );
  assert.equal(
    matchesInstanceOwnership(
      {
        pid: 60003,
        ppid: 2,
        cmdline: `cat ${workDir}/database.txt`,
        envEntries: ["HOME=/home/other", "PATH=/usr/bin"],
        psEnvLine: `cat ${workDir}/database.txt HOME=/home/other`,
      },
      ctx,
    ),
    false,
  );
  assert.equal(
    matchesInstanceOwnership(
      {
        pid: 60004,
        ppid: 2,
        cmdline: `tail -f ${workDir}/data/debug.log`,
        envEntries: ["HOME=/home/other", "PATH=/usr/bin"],
        psEnvLine: `tail -f ${workDir}/data/debug.log HOME=/home/other`,
      },
      ctx,
    ),
    false,
  );
  // Even if an unrelated PID happened to collide with a recorded runner PID, a non-comma-runner
  // executable referencing dataDir MUST NOT match.
  assert.equal(
    matchesInstanceOwnership(
      {
        pid: 50003,
        ppid: 2,
        cmdline: `cat ${ctx.dataDir}/debug.log`,
        argv0: "/usr/bin/cat",
        envEntries: ["HOME=/home/other"],
      },
      ctx,
    ),
    false,
  );
  // A recorded comma-runner PID whose cmdline only prefix-matches `database.txt` (not exact dataDir boundary) MUST NOT match.
  assert.equal(
    matchesInstanceOwnership(
      {
        pid: 50003,
        ppid: 1,
        cmdline: `/opt/bin/comma-runner --socket ${workDir}/database.txt`,
        argv0: "/opt/bin/comma-runner",
        envEntries: [],
      },
      ctx,
    ),
    false,
  );
  // Once Station has exited (stationAlive: false), ppid === stationPid must NOT match (guards against PID reuse).
  assert.equal(
    matchesInstanceOwnership(
      {
        pid: 60005,
        ppid: ctx.stationPid,
        cmdline: "reused-pid-child",
        envEntries: ["HOME=/home/other"],
      },
      { ...ctx, stationAlive: false },
    ),
    false,
  );
  // Partial env marker substring must not match either.
  assert.equal(
    matchesInstanceOwnership(
      {
        pid: 60002,
        ppid: 1,
        cmdline: `tail -f ${workDir}/something.log`,
        envEntries: [`${BLACKBOX_INSTANCE_ENV}=${ctx.instanceId}-other`, `HOME=${ctx.homeDir}-other`],
        psEnvLine: `tail -f ${workDir}/something.log ${BLACKBOX_INSTANCE_ENV}=${ctx.instanceId}-other`,
      },
      ctx,
    ),
    false,
  );
  // Invalid PIDs (<= 1 or current process) must never match even with matching env.
  assert.equal(
    matchesInstanceOwnership(
      {
        pid: 1,
        ppid: ctx.stationPid,
        cmdline: `comma-runner --data ${ctx.dataDir}`,
        envEntries: [`${BLACKBOX_INSTANCE_ENV}=${ctx.instanceId}`],
      },
      ctx,
    ),
    false,
  );
  assert.equal(
    matchesInstanceOwnership(
      {
        pid: process.pid,
        ppid: ctx.stationPid,
        cmdline: `comma-runner --data ${ctx.dataDir}`,
        envEntries: [`${BLACKBOX_INSTANCE_ENV}=${ctx.instanceId}`],
      },
      ctx,
    ),
    false,
  );

  // Positive ownership checks: exact env marker (Linux / macOS ps -E), exact HOME, live station child,
  // verified runner child, and env-stripped recorded comma-runner with exact dataDir boundary.
  assert.equal(
    matchesInstanceOwnership(
      {
        pid: 60010,
        ppid: 1,
        cmdline: "python3 -c signal.pause()",
        envEntries: [`${BLACKBOX_INSTANCE_ENV}=${ctx.instanceId}`],
      },
      ctx,
    ),
    true,
  );
  assert.equal(
    matchesInstanceOwnership(
      {
        pid: 60011,
        ppid: 1,
        cmdline: "python3 -c signal.pause()",
        envEntries: [`HOME=${ctx.homeDir}`],
      },
      ctx,
    ),
    true,
  );
  assert.equal(
    matchesInstanceOwnership(
      {
        pid: 60012,
        ppid: 1,
        cmdline: "python3 -c signal.pause()",
        psEnvLine: `python3 -c signal.pause() ${BLACKBOX_INSTANCE_ENV}=${ctx.instanceId} PATH=/usr/bin`,
      },
      ctx,
    ),
    true,
  );
  assert.equal(
    matchesInstanceOwnership(
      {
        pid: 60013,
        ppid: ctx.stationPid,
        cmdline: "helper-child",
      },
      ctx,
    ),
    true,
  );
  assert.equal(
    matchesInstanceOwnership(
      {
        pid: 60014,
        ppid: 50002,
        cmdline: "runner-agent-child",
      },
      ctx,
    ),
    true,
  );
  assert.equal(
    matchesInstanceOwnership(
      {
        pid: 50003,
        ppid: 1,
        cmdline: `/opt/bin/comma-runner --socket ${ctx.dataDir}/run/r.sock`,
        argv0: "/opt/bin/comma-runner",
        envEntries: [],
      },
      ctx,
    ),
    true,
  );
});

test("run.ts with malformed --station-cmd unclosed quote exits 1 and leaks zero temp directories", async () => {
  const isolatedTmp = mkdtempSync(join(tmpdir(), "comma-bb-badcmd-tmp-"));
  try {
    const res = await runNodeScript([RUN_TS, "--station-cmd", '"/bin/true', "--only", "stat"], {
      ...process.env,
      TMPDIR: isolatedTmp,
    });
    assert.equal(res.code, 1);
    assert.match(res.stderr, /unclosed quote/);
    assert.deepEqual(readdirSync(isolatedTmp), []);
  } finally {
    rmSync(isolatedTmp, { recursive: true, force: true });
  }
});

test("isUnsupportedPlatformLiveControlCapabilityValid requires explicit boolean false", () => {
  assert.equal(isUnsupportedPlatformLiveControlCapabilityValid(false), true);
  assert.equal(isUnsupportedPlatformLiveControlCapabilityValid(true), false);
  assert.equal(isUnsupportedPlatformLiveControlCapabilityValid(undefined), false);
  assert.equal(isUnsupportedPlatformLiveControlCapabilityValid(null), false);
  assert.equal(isUnsupportedPlatformLiveControlCapabilityValid("true"), false);
  assert.equal(isUnsupportedPlatformLiveControlCapabilityValid("false"), false);
  assert.equal(isUnsupportedPlatformLiveControlCapabilityValid(0), false);
});

test("verifyScoreboard passes valid 57-method scoreboard and rejects failed methods, contract_verified regressions, skipped methods, duplicate/empty names, failing inner checks, low passed count, or protocol errors", () => {
  const makeValid = () => ({
    schema_version: 1,
    total: 57,
    executed: 57,
    passed: 45,
    env_gated: 12,
    failed: 0,
    skipped: 0,
    contract_verified: 57,
    protocol_checks: {
      out_of_process_verified: true,
      heartbeat_ok: true,
      auth_401_rejected: true,
      malformed_frames: 0,
      protocol_errors: [] as string[],
      binary_frames_received: 10,
      binary_frames_sent: 3,
      all_passed: true,
      failures: [] as string[],
    },
    methods: [
      ...Array.from({ length: 45 }, (_, i) => ({
        method: `m_pass_${i}`,
        status: "passed",
        executed: true,
        contract_verified: true,
        checks: [{ name: `check_pass_${i}`, ok: true }],
      })),
      ...Array.from({ length: 12 }, (_, i) => ({
        method: `m_gate_${i}`,
        status: "env_gated",
        executed: true,
        contract_verified: true,
        checks: [{ name: `check_gate_${i}`, ok: true }],
      })),
    ],
  });

  assert.equal(verifyScoreboard(makeValid(), { minPassed: 40 }).ok, true);

  const withFailure = makeValid();
  withFailure.failed = 1;
  withFailure.passed = 44;
  withFailure.methods[0]!.status = "failed";
  const failRes = verifyScoreboard(withFailure, { minPassed: 40 });
  assert.equal(failRes.ok, false);
  assert.ok(failRes.errors.some((e) => e.includes("failed must be 0")));

  const topSkipped = makeValid();
  topSkipped.skipped = 1;
  const topSkippedRes = verifyScoreboard(topSkipped, { minPassed: 40 });
  assert.equal(topSkippedRes.ok, false);
  assert.ok(topSkippedRes.errors.some((e) => e.includes("skipped must be 0")));

  const missingContract = makeValid() as Record<string, unknown>;
  delete missingContract.contract_verified;
  const missingContractRes = verifyScoreboard(missingContract, { minPassed: 40 });
  assert.equal(missingContractRes.ok, false);
  assert.ok(missingContractRes.errors.some((e) => e.includes("contract_verified must be an integer equal to 57")));

  const contract56 = makeValid();
  contract56.contract_verified = 56;
  const contract56Res = verifyScoreboard(contract56, { minPassed: 40 });
  assert.equal(contract56Res.ok, false);
  assert.ok(contract56Res.errors.some((e) => e.includes("contract_verified must be an integer equal to 57")));

  const detailMismatch = makeValid();
  detailMismatch.methods[0]!.contract_verified = false;
  const detailMismatchRes = verifyScoreboard(detailMismatch, { minPassed: 40 });
  assert.equal(detailMismatchRes.ok, false);
  assert.ok(detailMismatchRes.errors.some((e) => e.includes("methods contract_verified count (56) disagrees")));
  assert.ok(detailMismatchRes.errors.some((e) => e.includes("methods contract_verified count must be 57")));

  const withSkipped = makeValid();
  withSkipped.passed = 44;
  withSkipped.methods[0]!.status = "skipped";
  const skippedRes = verifyScoreboard(withSkipped, { minPassed: 40 });
  assert.equal(skippedRes.ok, false);
  assert.ok(skippedRes.errors.some((e) => e.includes("passed (44) + env_gated (12) must equal 57")));

  const duplicateName = makeValid();
  duplicateName.methods[1]!.method = duplicateName.methods[0]!.method;
  const duplicateRes = verifyScoreboard(duplicateName, { minPassed: 40 });
  assert.equal(duplicateRes.ok, false);
  assert.ok(duplicateRes.errors.some((e) => e.includes("duplicate method name")));
  assert.ok(duplicateRes.errors.some((e) => e.includes("unique method count must be 57 (got 56)")));

  const emptyName = makeValid();
  emptyName.methods[0]!.method = "   ";
  const emptyNameRes = verifyScoreboard(emptyName, { minPassed: 40 });
  assert.equal(emptyNameRes.ok, false);
  assert.ok(emptyNameRes.errors.some((e) => e.includes("missing or empty method name")));

  const failingCheck = makeValid();
  failingCheck.methods[0]!.checks = [{ name: "inner_assertion", ok: false }];
  const failingCheckRes = verifyScoreboard(failingCheck, { minPassed: 40 });
  assert.equal(failingCheckRes.ok, false);
  assert.ok(failingCheckRes.errors.some((e) => e.includes("has failing check inner_assertion")));

  const tooStrictMin = verifyScoreboard(makeValid(), { minPassed: 50 });
  assert.equal(tooStrictMin.ok, false);
  assert.ok(tooStrictMin.errors.some((e) => e.includes("passed must be an integer >= 50")));

  const badProto = makeValid();
  badProto.protocol_checks.all_passed = false;
  badProto.protocol_checks.failures = ["heartbeat_ok=false"];
  badProto.protocol_checks.heartbeat_ok = false;
  const protoRes = verifyScoreboard(badProto, { minPassed: 40 });
  assert.equal(protoRes.ok, false);
  assert.ok(protoRes.errors.some((e) => e.includes("protocol_checks.all_passed")));
});

test("verifyScoreboard supports --allow-unsupported mode for partial Pion scoreboards while keeping strict default intact", () => {
  type PartialMethodEntry = {
    method: string;
    binary_frames: boolean;
    status: string;
    executed: boolean;
    contract_verified: boolean;
    unsupported_reason?: string;
    checks: Array<{ name: string; ok: boolean }>;
  };
  const makePartial = () => {
    const passed: PartialMethodEntry[] = Array.from({ length: 14 }, (_, i) => ({
      method: `m_pass_${i}`,
      binary_frames: false,
      status: "passed",
      executed: true,
      contract_verified: true,
      checks: [{ name: `check_pass_${i}`, ok: true }],
    }));
    const unsupported: PartialMethodEntry[] = Array.from({ length: 43 }, (_, i) => {
      const method = i === 0 ? "read_stream" : i === 1 ? "write_stream" : `m_unsup_${i}`;
      return {
        method,
        binary_frames: i === 0 || i === 1,
        status: "unsupported",
        executed: true,
        contract_verified: false,
        unsupported_reason: `${method}: method not implemented in Pion station`,
        checks: [{ name: `check_unsup_${i}`, ok: false }],
      };
    });
    const methods: PartialMethodEntry[] = [...passed, ...unsupported];
    return {
      schema_version: 1,
      total: 57,
      executed: 57,
      passed: 14,
      env_gated: 0,
      unsupported: 43,
      failed: 0,
      skipped: 0,
      contract_verified: 14,
      passed_methods: passed.map((m) => m.method),
      unsupported_methods: unsupported.map((m) => m.method),
      failed_methods: [] as string[],
      protocol_checks: {
        out_of_process_verified: true,
        heartbeat_ok: true,
        auth_401_rejected: true,
        malformed_frames: 0,
        protocol_errors: [] as string[],
        binary_frames_received: 0,
        binary_frames_sent: 0,
        all_passed: true,
        failures: [] as string[],
      },
      methods,
    };
  };

  // Strict default MUST reject unsupported methods and missing binary frames.
  const strictRes = verifyScoreboard(makePartial(), { minPassed: 8 });
  assert.equal(strictRes.ok, false);
  assert.ok(strictRes.errors.some((e) => e.includes("unsupported must be 0")));

  // Partial mode accepts valid 14/57 scoreboard with threshold 8.
  const partialRes = verifyScoreboard(makePartial(), { allowUnsupported: true, minPassed: 8 });
  assert.equal(partialRes.ok, true, partialRes.errors.join("; "));
  assert.equal(partialRes.summary.passed, 14);
  assert.equal(partialRes.summary.unsupported, 43);
  assert.equal(partialRes.summary.passed_methods.length, 14);

  // Rejects passed below minPassed.
  const belowMin = verifyScoreboard(makePartial(), { allowUnsupported: true, minPassed: 15 });
  assert.equal(belowMin.ok, false);
  assert.ok(belowMin.errors.some((e) => e.includes("passed must be an integer >= 15")));

  // Rejects real failures even in allowUnsupported mode.
  const withRealFail = makePartial();
  withRealFail.failed = 1;
  withRealFail.passed = 13;
  withRealFail.contract_verified = 13;
  withRealFail.methods[0]!.status = "failed";
  withRealFail.methods[0]!.contract_verified = false;
  withRealFail.passed_methods = withRealFail.passed_methods.slice(1);
  withRealFail.failed_methods = [withRealFail.methods[0]!.method];
  const realFailRes = verifyScoreboard(withRealFail, { allowUnsupported: true, minPassed: 8 });
  assert.equal(realFailRes.ok, false);
  assert.ok(realFailRes.errors.some((e) => e.includes("failed must be 0")));

  // Rejects unsupported entry missing unsupported_reason or claiming contract_verified=true.
  const badUnsup = makePartial();
  badUnsup.methods[14]!.unsupported_reason = "";
  badUnsup.methods[14]!.contract_verified = true;
  const badUnsupRes = verifyScoreboard(badUnsup, { allowUnsupported: true, minPassed: 8 });
  assert.equal(badUnsupRes.ok, false);
  assert.ok(badUnsupRes.errors.some((e) => e.includes("must include an exact")));
  assert.ok(badUnsupRes.errors.some((e) => e.includes("must have contract_verified=false")));

  // P1 #2 & #3 & v3 P1-1: Rejects disconnect/transport errors, wrong-method errors,
  // or arbitrary "in ..." adapter suffixes masquerading as unsupported_reason.
  for (const bogusReason of [
    "connection closed",
    "websocket closed (code=1006)",
    "other_method: method not implemented in Pion station",
    "read_stream: downstream helper method not implemented",
    "read_stream: method not implemented in storage adapter: request timed out",
  ]) {
    const forged = makePartial();
    forged.methods[14]!.unsupported_reason = bogusReason;
    const forgedRes = verifyScoreboard(forged, { allowUnsupported: true, minPassed: 14 });
    assert.equal(forgedRes.ok, false, `verifyScoreboard must reject unsupported_reason=${JSON.stringify(bogusReason)}`);
    assert.ok(
      forgedRes.errors.some((e) => e.includes("must include an exact")),
      `unexpected errors for ${bogusReason}: ${forgedRes.errors.join("; ")}`,
    );
  }

  // v3 P1-1 explicit counterexample for cloud_runtime_quiesce with arbitrary `in ...` suffix.
  const forgedQuiesce = makePartial();
  forgedQuiesce.methods[16]!.method = "cloud_runtime_quiesce";
  forgedQuiesce.methods[16]!.unsupported_reason =
    "cloud_runtime_quiesce: method not implemented in storage adapter: request timed out";
  forgedQuiesce.unsupported_methods[2] = "cloud_runtime_quiesce";
  const forgedQuiesceRes = verifyScoreboard(forgedQuiesce, { allowUnsupported: true, minPassed: 14 });
  assert.equal(forgedQuiesceRes.ok, false);
  assert.ok(forgedQuiesceRes.errors.some((e) => e.includes("must include an exact")));

  // v3 P1-2: verifyScoreboard rejects non-empty protocol_checks.unexpected_exits.
  const withUnexpectedExit = makePartial();
  (withUnexpectedExit.protocol_checks as Record<string, unknown>).unexpected_exits = [
    "desktop_instance Station pid=4242 exited unexpectedly (code=17, signal=null)",
  ];
  const unexpectedExitRes = verifyScoreboard(withUnexpectedExit, { allowUnsupported: true, minPassed: 14 });
  assert.equal(unexpectedExitRes.ok, false);
  assert.ok(unexpectedExitRes.errors.some((e) => e.includes("unexpected_exits must be empty")));

  // Rejects mismatched passed_methods list.
  const badList = makePartial();
  badList.passed_methods = [...badList.passed_methods.slice(0, -1), "wrong_name"];
  const badListRes = verifyScoreboard(badList, { allowUnsupported: true, minPassed: 8 });
  assert.equal(badListRes.ok, false);
  assert.ok(badListRes.errors.some((e) => e.includes("passed_methods disagrees")));

  // Once a binary read method becomes supported, binary_frames_received > 0 is enforced.
  const withReadStream = makePartial();
  withReadStream.passed = 15;
  withReadStream.unsupported = 42;
  withReadStream.contract_verified = 15;
  withReadStream.methods[14] = {
    method: "read_stream",
    binary_frames: true,
    status: "passed",
    executed: true,
    contract_verified: true,
    unsupported_reason: "",
    checks: [{ name: "read_stream_ok", ok: true }],
  };
  withReadStream.passed_methods.push("read_stream");
  withReadStream.unsupported_methods = withReadStream.unsupported_methods.filter((m) => m !== "read_stream");
  const missingRx = verifyScoreboard(withReadStream, { allowUnsupported: true, minPassed: 8 });
  assert.equal(missingRx.ok, false);
  assert.ok(missingRx.errors.some((e) => e.includes("binary_frames_received must be > 0")));
  withReadStream.protocol_checks.binary_frames_received = 2;
  assert.equal(verifyScoreboard(withReadStream, { allowUnsupported: true, minPassed: 8 }).ok, true);
});

test("run.ts classifies live 'method not implemented' wire replies as unsupported under --allow-unsupported and enforces strict failure by default", async () => {
  const work = mkdtempSync(join(tmpdir(), "comma-bb-unsup-"));
  const fakeBin = join(work, "comma-station-pion");
  const scoreboardPath = join(work, "scoreboard.json");
  writeFileSync(fakeBin, FAKE_PION_STATION_PY, { encoding: "utf8", mode: 0o755 });
  chmodSync(fakeBin, 0o755);

  try {
    const stationCmd = `"${fakeBin}" connect --server {server} --token {token} --root {root} --data-dir {data} --app-dir {app} --name {name}`;

    // Strict default (no --allow-unsupported): exits 1 when an unimplemented method is encountered.
    const strictRun = await runNodeScript(
      [RUN_TS, "--station-cmd", stationCmd, "--only", "stat,read", "--out", scoreboardPath],
      process.env,
    );
    assert.equal(strictRun.code, 1, `strict mode must fail when unsupported > 0\nstdout:\n${strictRun.stdout}`);

    // Scoreboard mode (--allow-unsupported --min-passed 1): exits 0 and classifies stat=passed, read=unsupported.
    const allowRun = await runNodeScript(
      [
        RUN_TS,
        "--station-cmd",
        stationCmd,
        "--only",
        "stat,read",
        "--allow-unsupported",
        "--min-passed",
        "1",
        "--out",
        scoreboardPath,
      ],
      process.env,
    );
    assert.equal(allowRun.code, 0, `allow-unsupported exited ${String(allowRun.code)}\nstdout:\n${allowRun.stdout}\nstderr:\n${allowRun.stderr}`);

    const sb = JSON.parse(readFileSync(scoreboardPath, "utf8")) as {
      passed: number;
      unsupported: number;
      failed: number;
      passed_methods: string[];
      unsupported_methods: string[];
      failed_methods: string[];
      methods: Array<{ method: string; status: string; unsupported_reason?: string }>;
    };
    assert.equal(sb.passed, 1);
    assert.equal(sb.unsupported, 1);
    assert.equal(sb.failed, 0);
    assert.deepEqual(sb.passed_methods, ["stat"]);
    assert.deepEqual(sb.unsupported_methods, ["read"]);
    assert.deepEqual(sb.failed_methods, []);
    const readEntry = sb.methods.find((m) => m.method === "read");
    assert.ok(readEntry);
    assert.equal(readEntry.status, "unsupported");
    assert.match(readEntry.unsupported_reason ?? "", /method not implemented/i);

    // Threshold enforcement via --min-passed.
    const lowMinRun = await runNodeScript(
      [
        RUN_TS,
        "--station-cmd",
        stationCmd,
        "--only",
        "stat,read",
        "--allow-unsupported",
        "--min-passed",
        "2",
      ],
      process.env,
    );
    assert.equal(lowMinRun.code, 1, "must fail when passed < --min-passed");

    // P1 #3 live counterexample: an error on `read` that contains the substring
    // "method not implemented" from another component must be classified as `failed`,
    // never downgraded to `unsupported`.
    const bogusErrRun = await runNodeScript(
      [
        RUN_TS,
        "--station-cmd",
        stationCmd,
        "--only",
        "stat,read",
        "--allow-unsupported",
        "--min-passed",
        "1",
        "--out",
        scoreboardPath,
      ],
      {
        ...process.env,
        BB_FAKE_PION_READ_ERROR: "read: helper subprocess reported method not implemented",
      },
    );
    assert.equal(bogusErrRun.code, 1, "incidental 'method not implemented' error must fail even under --allow-unsupported");
    const bogusSb = JSON.parse(readFileSync(scoreboardPath, "utf8")) as {
      passed: number;
      unsupported: number;
      failed: number;
      failed_methods: string[];
      unsupported_methods: string[];
    };
    assert.equal(bogusSb.passed, 1);
    assert.equal(bogusSb.unsupported, 0);
    assert.equal(bogusSb.failed, 1);
    assert.deepEqual(bogusSb.failed_methods, ["read"]);
    assert.deepEqual(bogusSb.unsupported_methods, []);
  } finally {
    rmSync(work, { recursive: true, force: true });
  }
});

test("classifyMethodOutcome fails closed on disconnects, prerequisite timeouts, wrong-method errors, disallowed scoped refusals, and failed independent capability checks", () => {
  // Exact matcher unit checks.
  assert.equal(isExactMethodNotImplementedError("read", "read: method not implemented"), true);
  assert.equal(isExactMethodNotImplementedError("read", "read: method not implemented in Pion station"), true);
  assert.equal(isExactMethodNotImplementedError("read", "other: method not implemented in Pion station"), false);
  assert.equal(isExactMethodNotImplementedError("read", "read: helper method not implemented"), false);
  assert.equal(
    isExactMethodNotImplementedError(
      "cloud_runtime_quiesce",
      "cloud_runtime_quiesce: method not implemented in storage adapter: request timed out",
    ),
    false,
  );
  assert.equal(isExactMethodNotImplementedError("read", "connection closed"), false);

  // Exact scoped local_file_read refusal matcher unit checks (v3 P1-1).
  assert.equal(
    isExactScopedReadOnlyRefusalError(
      "write_stream",
      'write_stream: method "write_stream" is not permitted for a local_file_read station',
    ),
    true,
  );
  assert.equal(
    isExactScopedReadOnlyRefusalError(
      "write_stream",
      'method "write_stream" is not permitted for a local_file_read station',
    ),
    true,
  );
  assert.equal(
    isExactScopedReadOnlyRefusalError(
      "write_stream",
      'write_stream: method "exec" is not permitted for a local_file_read station',
    ),
    false,
  );
  assert.equal(
    isExactScopedReadOnlyRefusalError(
      "write_stream",
      "write_stream: timed out loading local_file_read index",
    ),
    false,
  );
  assert.equal(
    isExactScopedReadOnlyRefusalError(
      "station_mesh",
      "station_mesh: timed out loading local_file_read index",
    ),
    false,
  );

  // P1 #2: Prerequisite quiesce disconnect before target method returns method not implemented -> MUST be failed.
  const preDisconnect = classifyMethodOutcome({
    methodName: "cloud_runtime_release",
    outcomeStatus: "failed",
    checks: [{ name: "release_pre_quiesce_ok", ok: false, detail: "connection closed" }],
    scenarioRpcs: [
      { id: "1", method: "cloud_runtime_release", profile: "desktop_instance", ok: false, source: "wire", error: "cloud_runtime_release: method not implemented in Pion station" },
      { id: "2", method: "cloud_runtime_quiesce", profile: "workload", ok: false, source: "closed", error: "connection closed" },
      { id: "3", method: "cloud_runtime_release", profile: "workload", ok: false, source: "closed", error: "connection closed" },
    ],
    newProtocolErrors: [],
  });
  assert.equal(preDisconnect.status, "failed");

  // P1 #2: Prerequisite quiesce timeout/unexpected error -> MUST be failed even if target returned exact not implemented.
  const preTimeout = classifyMethodOutcome({
    methodName: "cloud_runtime_release",
    outcomeStatus: "failed",
    checks: [{ name: "release_pre_quiesce_ok", ok: false, detail: "quiesce timed out" }],
    scenarioRpcs: [
      { id: "1", method: "cloud_runtime_release", profile: "desktop_instance", ok: false, source: "wire", error: "cloud_runtime_release: method not implemented in Pion station" },
      { id: "2", method: "cloud_runtime_quiesce", profile: "workload", ok: false, source: "wire", error: "quiesce timed out" },
      { id: "3", method: "cloud_runtime_release", profile: "workload", ok: false, source: "wire", error: "cloud_runtime_release: method not implemented in Pion station" },
    ],
    newProtocolErrors: [],
  });
  assert.equal(preTimeout.status, "failed");

  // P1 #2: Protocol error recorded during scenario -> MUST be failed.
  const protoErr = classifyMethodOutcome({
    methodName: "read",
    outcomeStatus: "failed",
    checks: [{ name: "read_ok", ok: false, detail: "bad frame" }],
    scenarioRpcs: [
      { id: "1", method: "read", profile: "desktop_instance", ok: false, source: "wire", error: "read: method not implemented in Pion station" },
    ],
    newProtocolErrors: ["malformed binary frame"],
  });
  assert.equal(protoErr.status, "failed");

  // P1 #3: `read` returning another component's `method not implemented` -> MUST be failed.
  const otherComp = classifyMethodOutcome({
    methodName: "read",
    outcomeStatus: "failed",
    checks: [{ name: "read_ok", ok: false, detail: "helper" }],
    scenarioRpcs: [
      { id: "1", method: "read", profile: "desktop_instance", ok: false, source: "wire", error: "other: method not implemented in Pion station" },
    ],
    newProtocolErrors: [],
  });
  assert.equal(otherComp.status, "failed");

  // P1 #3: `read_ref` refused with `local_file_read` on `scoped_readonly` -> MUST be failed (never whitelisted).
  const readRefScoped = classifyMethodOutcome({
    methodName: "read_ref",
    outcomeStatus: "failed",
    checks: [{ name: "read_ref_scoped_ok", ok: false, detail: "local_file_read" }],
    scenarioRpcs: [
      { id: "1", method: "read_ref", profile: "desktop_instance", ok: false, source: "wire", error: "read_ref: method not implemented in Pion station" },
      { id: "2", method: "read_ref", profile: "scoped_readonly", ok: false, source: "wire", error: "operation not allowed under scope local_file_read" },
    ],
    newProtocolErrors: [],
  });
  assert.equal(readRefScoped.status, "failed");

  // P1 #3: `screen` with failing independent capability check -> MUST be failed even if RPC is unimplemented.
  const screenCapMismatch = classifyMethodOutcome({
    methodName: "screen",
    outcomeStatus: "failed",
    checks: [
      { name: "screen_capability_matches_host_simctl", ok: false, detail: "screen_device_tool=true host_has_simctl=false" },
      { name: "screen_no_simulators_refusal", ok: false, detail: "screen: method not implemented in Pion station" },
    ],
    scenarioRpcs: [
      { id: "1", method: "screen", profile: "workload", ok: false, source: "wire", error: "screen: method not implemented in Pion station" },
      { id: "2", method: "screen", profile: "desktop_instance", ok: false, source: "wire", error: "screen: method not implemented in Pion station" },
    ],
    newProtocolErrors: [],
  });
  assert.equal(screenCapMismatch.status, "failed");

  // Positive case: `write_stream` with exact unimplemented on desktop + exact `local_file_read` refusal on scoped_readonly -> unsupported.
  const validScopedUnsup = classifyMethodOutcome({
    methodName: "write_stream",
    outcomeStatus: "failed",
    checks: [
      { name: "write_stream_bin_ok", ok: false, detail: "write_stream: method not implemented in Pion station" },
      {
        name: "write_stream_scoped_refused",
        ok: true,
        detail: 'write_stream: method "write_stream" is not permitted for a local_file_read station',
      },
    ],
    scenarioRpcs: [
      { id: "1", method: "write_stream", profile: "desktop_instance", ok: false, source: "wire", error: "write_stream: method not implemented in Pion station" },
      {
        id: "2",
        method: "write_stream",
        profile: "scoped_readonly",
        ok: false,
        source: "wire",
        error: 'write_stream: method "write_stream" is not permitted for a local_file_read station',
      },
    ],
    newProtocolErrors: [],
  });
  assert.equal(validScopedUnsup.status, "unsupported");
  assert.equal(validScopedUnsup.unsupportedReason, "write_stream: method not implemented in Pion station");

  // v3 P1-1 counterexample 1: `write_stream` scoped timeout mentioning `local_file_read` -> MUST be failed.
  const writeStreamScopedTimeout = classifyMethodOutcome({
    methodName: "write_stream",
    outcomeStatus: "failed",
    checks: [
      { name: "write_stream_binary_0x02_ok", ok: false, detail: "write_stream: method not implemented in Pion station" },
      { name: "write_stream_scoped_refused", ok: false, detail: "write_stream: timed out loading local_file_read index" },
    ],
    scenarioRpcs: [
      { id: "1", method: "write_stream", profile: "desktop_instance", ok: false, source: "wire", error: "write_stream: method not implemented in Pion station" },
      { id: "2", method: "write_stream", profile: "scoped_readonly", ok: false, source: "wire", error: "write_stream: timed out loading local_file_read index" },
    ],
    newProtocolErrors: [],
  });
  assert.equal(writeStreamScopedTimeout.status, "failed");

  // v3 P1-1 counterexample 2: `station_mesh` scoped timeout mentioning `local_file_read` -> MUST be failed.
  const stationMeshScopedTimeout = classifyMethodOutcome({
    methodName: "station_mesh",
    outcomeStatus: "failed",
    checks: [
      { name: "station_mesh_ok", ok: false, detail: "station_mesh: method not implemented in Pion station" },
      { name: "station_mesh_scoped_refused", ok: false, detail: "station_mesh: timed out loading local_file_read index" },
    ],
    scenarioRpcs: [
      { id: "1", method: "station_mesh", profile: "desktop_instance", ok: false, source: "wire", error: "station_mesh: method not implemented in Pion station" },
      { id: "2", method: "station_mesh", profile: "scoped_readonly", ok: false, source: "wire", error: "station_mesh: timed out loading local_file_read index" },
    ],
    newProtocolErrors: [],
  });
  assert.equal(stationMeshScopedTimeout.status, "failed");

  // v3 P1-3: Prerequisite `cloud_runtime_quiesce` returning wire `ok: true` with failing
  // business assertion MUST fail closed and never be masked by unimplemented `cloud_runtime_release`.
  // Case 1: `{ quiet: false }` (`ok: true`) -> MUST be failed.
  const prereqQuietFalse = classifyMethodOutcome({
    methodName: "cloud_runtime_release",
    outcomeStatus: "failed",
    checks: [
      { name: "release_non_workload_refused", ok: false, detail: "cloud_runtime_release: method not implemented in Pion station" },
      { name: "release_pre_quiesce_ok", ok: false, detail: JSON.stringify({ quiet: false }) },
      { name: "release_ok", ok: false, detail: JSON.stringify("cloud_runtime_release: method not implemented in Pion station") },
      { name: "release_blocks_resume", ok: false, detail: "cloud_runtime_resume: method not implemented in Pion station" },
    ],
    scenarioRpcs: [
      { id: "1", method: "cloud_runtime_release", profile: "desktop_instance", ok: false, source: "wire", error: "cloud_runtime_release: method not implemented in Pion station" },
      { id: "2", method: "cloud_runtime_quiesce", profile: "workload", ok: true, source: "wire" },
      { id: "3", method: "cloud_runtime_release", profile: "workload", ok: false, source: "wire", error: "cloud_runtime_release: method not implemented in Pion station" },
      { id: "4", method: "cloud_runtime_resume", profile: "workload", ok: false, source: "wire", error: "cloud_runtime_resume: method not implemented in Pion station" },
    ],
    newProtocolErrors: [],
  });
  assert.equal(prereqQuietFalse.status, "failed");

  // Case 2: `{}` (missing `quiet` field, `ok: true`) -> MUST be failed.
  const prereqMissingQuiet = classifyMethodOutcome({
    methodName: "cloud_runtime_release",
    outcomeStatus: "failed",
    checks: [
      { name: "release_non_workload_refused", ok: false, detail: "cloud_runtime_release: method not implemented in Pion station" },
      { name: "release_pre_quiesce_ok", ok: false, detail: JSON.stringify({}) },
      { name: "release_ok", ok: false, detail: JSON.stringify("cloud_runtime_release: method not implemented in Pion station") },
      { name: "release_blocks_resume", ok: false, detail: "cloud_runtime_resume: method not implemented in Pion station" },
    ],
    scenarioRpcs: [
      { id: "1", method: "cloud_runtime_release", profile: "desktop_instance", ok: false, source: "wire", error: "cloud_runtime_release: method not implemented in Pion station" },
      { id: "2", method: "cloud_runtime_quiesce", profile: "workload", ok: true, source: "wire" },
      { id: "3", method: "cloud_runtime_release", profile: "workload", ok: false, source: "wire", error: "cloud_runtime_release: method not implemented in Pion station" },
      { id: "4", method: "cloud_runtime_resume", profile: "workload", ok: false, source: "wire", error: "cloud_runtime_resume: method not implemented in Pion station" },
    ],
    newProtocolErrors: [],
  });
  assert.equal(prereqMissingQuiet.status, "failed");

  // Case 3 (positive): `{ quiet: true }` (`ok: true`, check passed) + target `cloud_runtime_release` unimplemented -> unsupported.
  const prereqQuietTrue = classifyMethodOutcome({
    methodName: "cloud_runtime_release",
    outcomeStatus: "failed",
    checks: [
      { name: "release_non_workload_refused", ok: false, detail: "cloud_runtime_release: method not implemented in Pion station" },
      { name: "release_pre_quiesce_ok", ok: true, detail: JSON.stringify({ quiet: true }) },
      { name: "release_ok", ok: false, detail: JSON.stringify("cloud_runtime_release: method not implemented in Pion station") },
      { name: "release_blocks_resume", ok: false, detail: "cloud_runtime_resume: method not implemented in Pion station" },
    ],
    scenarioRpcs: [
      { id: "1", method: "cloud_runtime_release", profile: "desktop_instance", ok: false, source: "wire", error: "cloud_runtime_release: method not implemented in Pion station" },
      { id: "2", method: "cloud_runtime_quiesce", profile: "workload", ok: true, source: "wire" },
      { id: "3", method: "cloud_runtime_release", profile: "workload", ok: false, source: "wire", error: "cloud_runtime_release: method not implemented in Pion station" },
      { id: "4", method: "cloud_runtime_resume", profile: "workload", ok: false, source: "wire", error: "cloud_runtime_resume: method not implemented in Pion station" },
    ],
    newProtocolErrors: [],
  });
  assert.equal(prereqQuietTrue.status, "unsupported");
  assert.equal(
    prereqQuietTrue.unsupportedReason,
    "cloud_runtime_release: method not implemented in Pion station",
  );
});

test("unexpected idle Station exit or WebSocket disconnect fails protocol checks while intentional stop and expected 401 exit do not", async () => {
  const server = new FakeSalixServer({ token: "tok_idle_exit_1", profile: "desktop_instance" });
  const authServer = new FakeSalixServer({
    token: "tok_expected_other",
    profile: "auth_rejected",
    rejectWith401: true,
  });

  try {
    const url = await server.start();
    const authUrl = await authServer.start();

    // Connect a real RFC 6455 client and keep it completely idle (0 in-flight RPCs).
    const connectRawWs = (
      targetUrl: string,
      token: string,
    ): Promise<{ close(): void; terminate(): void }> => {
      const parsed = new URL(targetUrl);
      const key = Buffer.from("0123456789abcdef").toString("base64");
      return new Promise((resolve, reject) => {
        const req = httpRequest({
          hostname: parsed.hostname,
          port: Number(parsed.port || 80),
          path: "/v1/connect",
          headers: {
            Connection: "Upgrade",
            Upgrade: "websocket",
            "Sec-WebSocket-Key": key,
            "Sec-WebSocket-Version": "13",
            Authorization: `Bearer ${token}`,
          },
        });
        req.once("upgrade", (_res, socket) => {
          socket.on("error", () => {});
          socket.resume();
          resolve({
            close: () => {
              if (socket.destroyed || !socket.writable) return;
              // Masked RFC 6455 close frame (1000 Normal Closure).
              const mask = Buffer.from([0x13, 0x37, 0x42, 0x99]);
              const payload = Buffer.from([0x03, 0xe8]);
              socket.write(
                Buffer.from([
                  0x88,
                  0x82,
                  mask[0]!,
                  mask[1]!,
                  mask[2]!,
                  mask[3]!,
                  payload[0]! ^ mask[0]!,
                  payload[1]! ^ mask[1]!,
                ]),
              );
              socket.end();
            },
            terminate: () => {
              socket.destroy();
            },
          });
        });
        req.once("response", (res) => {
          res.resume();
          reject(new Error(`unexpected HTTP ${res.statusCode ?? 0}`));
        });
        req.once("error", reject);
        req.end();
      });
    };
    const [ws, conn] = await Promise.all([connectRawWs(url, "tok_idle_exit_1"), server.waitForConnection()]);

    type ExitListener = (info: { code: number | null; signal: NodeJS.Signals | null }) => void;
    const exitListeners: ExitListener[] = [];
    let stopping = false;
    const unexpectedExits: string[] = [];
    attachStationExitWatcher(
      {
        profile: "desktop_instance",
        pid: 42424,
        isStopping: () => stopping,
        onExit: (fn) => {
          exitListeners.push(fn);
        },
      },
      server,
      unexpectedExits,
    );

    // Simulate desktop_instance crashing with code 17 while completely idle (0 pending RPCs).
    assert.equal(exitListeners.length, 1);
    const connClosed = new Promise<void>((resolve) => conn.ws.once("close", () => resolve()));
    exitListeners[0]!({ code: 17, signal: null });
    ws.terminate();
    await connClosed;

    assert.equal(unexpectedExits.length, 1);
    assert.match(unexpectedExits[0]!, /desktop_instance Station pid=42424 exited unexpectedly \(code=17, signal=null\)/);
    assert.ok(conn.protocolErrors.length >= 1, "idle connection abort must record protocol error");

    const combinedErrors = collectProtocolErrors([conn], unexpectedExits);
    assert.equal(combinedErrors.length, 1);
    const failedProto = evaluateProtocolChecks({
      outOfProcessVerified: true,
      heartbeatOk: true,
      requireAuthReject: false,
      auth401Rejected: false,
      rejected: null,
      malformedFrames: 0,
      protocolErrors: combinedErrors,
      unexpectedExits,
      requireBinaryRx: false,
      requireBinaryTx: false,
      binRx: 0,
      binTx: 0,
    });
    assert.equal(failedProto.all_passed, false);
    assert.ok(failedProto.failures.some((f) => f.includes("unexpected_exits=1")));
    assert.ok(failedProto.failures.some((f) => f.includes("protocol_errors=1")));

    // Intentional stop (isStopping() === true + markExpectedClose()) MUST NOT false-positive.
    const cleanServer = new FakeSalixServer({ token: "tok_clean_stop", profile: "workload" });
    try {
      const cleanUrl = await cleanServer.start();
      const [cleanWs, cleanConn] = await Promise.all([
        connectRawWs(cleanUrl, "tok_clean_stop"),
        cleanServer.waitForConnection(),
      ]);
      const cleanExitListeners: ExitListener[] = [];
      let cleanStopping = false;
      const cleanExits: string[] = [];
      attachStationExitWatcher(
        {
          profile: "workload",
          pid: 42425,
          isStopping: () => cleanStopping,
          onExit: (fn) => {
            cleanExitListeners.push(fn);
          },
        },
        cleanServer,
        cleanExits,
      );
      cleanStopping = true;
      cleanServer.markExpectedClose();
      const closedPromise = new Promise<void>((resolve) => cleanConn.ws.once("close", () => resolve()));
      cleanWs.close();
      await closedPromise;
      cleanExitListeners[0]!({ code: 0, signal: "SIGTERM" });

      assert.deepEqual(cleanExits, []);
      assert.deepEqual(cleanConn.protocolErrors, []);
      const cleanProto = evaluateProtocolChecks({
        outOfProcessVerified: true,
        heartbeatOk: true,
        requireAuthReject: false,
        auth401Rejected: false,
        rejected: null,
        malformedFrames: 0,
        protocolErrors: collectProtocolErrors([cleanConn], cleanExits),
        unexpectedExits: cleanExits,
        requireBinaryRx: false,
        requireBinaryTx: false,
        binRx: 0,
        binTx: 0,
      });
      assert.equal(cleanProto.all_passed, true);
    } finally {
      await cleanServer.close();
    }

    // Unsolicited idle WebSocket close (without process exit / abort) MUST also record a protocol error.
    const dropServer = new FakeSalixServer({ token: "tok_idle_drop", profile: "scoped_readonly" });
    try {
      const dropUrl = await dropServer.start();
      const [dropWs, dropConn] = await Promise.all([
        connectRawWs(dropUrl, "tok_idle_drop"),
        dropServer.waitForConnection(),
      ]);
      const closedPromise = new Promise<void>((resolve) => dropConn.ws.once("close", () => resolve()));
      dropWs.terminate();
      await closedPromise;
      assert.equal(dropConn.protocolErrors.length, 1);
      assert.match(dropConn.protocolErrors[0]!, /scoped_readonly connection closed unexpectedly/);
      const dropProto = evaluateProtocolChecks({
        outOfProcessVerified: true,
        heartbeatOk: true,
        requireAuthReject: false,
        auth401Rejected: false,
        rejected: null,
        malformedFrames: 0,
        protocolErrors: collectProtocolErrors([dropConn], []),
        unexpectedExits: [],
        requireBinaryRx: false,
        requireBinaryTx: false,
        binRx: 0,
        binTx: 0,
      });
      assert.equal(dropProto.all_passed, false);
    } finally {
      await dropServer.close();
    }

    // Expected 401 rejection followed by natural auth_rejected exit MUST NOT false-positive.
    const authExits: string[] = [];
    const authExitListeners: ExitListener[] = [];
    attachStationExitWatcher(
      {
        profile: "auth_rejected",
        pid: 42426,
        isStopping: () => false,
        onExit: (fn) => {
          authExitListeners.push(fn);
        },
      },
      authServer,
      authExits,
      { allowExitAfterAuthRejection: true },
    );
    const badWs = connectRawWs(authUrl, "wrong-token");
    badWs.catch(() => {});
    const rej = await authServer.waitForRejection();
    assert.equal(rej.status, 401);
    authExitListeners[0]!({ code: 1, signal: null });
    assert.deepEqual(authExits, []);
  } finally {
    await server.close();
    await authServer.close();
  }
});

test("extractDeclaredMetadata and isNodeCommand verify engine consistency, prevent Node fallback, and normalize declared_methods", () => {
  assert.equal(isNodeCommand("/usr/local/bin/node systems/station/src/main.ts run"), true);
  assert.equal(isNodeCommand('"C:\\Program Files\\nodejs\\node.exe" systems/station/src/main.ts'), true);
  assert.equal(isNodeCommand("C:\\Program Files\\nodejs\\node.exe systems/station/src/main.ts"), true);
  assert.equal(isNodeCommand("node.cmd --version"), true);
  assert.equal(isNodeCommand("/tmp/comma-station-pion run --port 0"), false);
  assert.equal(isNodeCommand("/tmp/comma-station-pion --data /tmp/node --port 0"), false);
  assert.equal(isNodeCommand("C:\\Temp\\comma-station-pion.exe run --data C:\\tmp\\node.exe"), false);
  assert.equal(isNodeCommand("C:/Users/runneradmin/AppData/Local/Temp/comma-station-pion.exe run"), false);

  // Consistent Pion profiles launched directly without Node fallback.
  const pionMeta = extractDeclaredMetadata(
    [
      { profile: "desktop_instance", capabilities: { engine: "pion", implemented_methods: ["read", "stat", "exec"] } },
      { profile: "workload", capabilities: { engine: "pion", implemented_methods: ["exec", "stat", "read"] } },
      { profile: "scoped_readonly", capabilities: { engine: "pion", implemented_methods: ["stat", "exec", "read"] } },
    ],
    [
      { profile: "desktop_instance", command: "C:/Temp/comma-station-pion.exe run --port 0" },
      { profile: "workload", command: "C:/Temp/comma-station-pion.exe run --port 0" },
      { profile: "scoped_readonly", command: "C:/Temp/comma-station-pion.exe run --port 0" },
    ],
  );
  assert.equal(pionMeta.station_engine, "pion");
  assert.equal(pionMeta.station_engine_verified, true);
  assert.equal(pionMeta.station_engine_error, undefined);
  assert.deepEqual(pionMeta.declared_methods, ["exec", "read", "stat"]);
  assert.equal(pionMeta.declared_methods_error, undefined);

  // Silent fallback to node.exe on any spawned profile must fail engine verification.
  const nodeFallback = extractDeclaredMetadata(
    [{ profile: "desktop_instance", capabilities: { engine: "pion", implemented_methods: ["stat"] } }],
    [{ profile: "desktop_instance", command: '"C:\\nodejs\\node.exe" systems/station/src/main.ts run' }],
  );
  assert.equal(nodeFallback.station_engine, "pion");
  assert.equal(nodeFallback.station_engine_verified, false);
  assert.match(nodeFallback.station_engine_error ?? "", /invokes node/);

  // Cross-profile engine mismatch or implemented_methods mismatch must surface errors.
  const engineMismatch = extractDeclaredMetadata(
    [
      { profile: "desktop_instance", capabilities: { engine: "pion", implemented_methods: ["stat"] } },
      { profile: "workload", capabilities: { engine: "node", implemented_methods: ["stat"] } },
    ],
    [{ profile: "desktop_instance", command: "/tmp/comma-station-pion run" }],
  );
  assert.equal(engineMismatch.station_engine, null);
  assert.equal(engineMismatch.station_engine_verified, false);
  assert.match(engineMismatch.station_engine_error ?? "", /disagree on capabilities\.engine/);

  const methodMismatch = extractDeclaredMetadata(
    [
      { profile: "desktop_instance", capabilities: { engine: "pion", implemented_methods: ["stat", "read"] } },
      { profile: "workload", capabilities: { engine: "pion", implemented_methods: ["stat"] } },
    ],
    [{ profile: "desktop_instance", command: "/tmp/comma-station-pion run" }],
  );
  assert.match(methodMismatch.declared_methods_error ?? "", /disagree on capabilities\.implemented_methods/);

  // Node / legacy stub omitting engine & implemented_methods remains backward compatible.
  const legacy = extractDeclaredMetadata(
    [{ profile: "desktop_instance", capabilities: { scope: "full" } }],
    [{ profile: "desktop_instance", command: "/usr/bin/node systems/station/src/main.ts run" }],
  );
  assert.equal(legacy.station_engine, null);
  assert.equal(legacy.station_engine_verified, false);
  assert.equal(legacy.declared_methods, undefined);
  assert.equal(legacy.declared_methods_error, undefined);
});

test("verifyScoreboard --match-declared, --min-passed auto, and --expect-engine enforce dynamic floor without manual wave bumps", () => {
  type DeclaredMethodEntry = {
    method: string;
    binary_frames: boolean;
    status: string;
    executed: boolean;
    contract_verified: boolean;
    env_gate_reason?: string;
    unsupported_reason?: string;
    checks: Array<{ name: string; ok: boolean }>;
  };

  const makeDeclaredScoreboard = (declaredCount: number, envGatedCount = 0) => {
    const passedCount = declaredCount - envGatedCount;
    const unsupportedCount = 57 - declaredCount;
    const passed: DeclaredMethodEntry[] = Array.from({ length: passedCount }, (_, i) => ({
      method: `m_decl_${i}`,
      binary_frames: false,
      status: "passed",
      executed: true,
      contract_verified: true,
      checks: [{ name: `check_decl_${i}`, ok: true }],
    }));
    const gated: DeclaredMethodEntry[] = Array.from({ length: envGatedCount }, (_, i) => ({
      method: `m_decl_gate_${i}`,
      binary_frames: false,
      status: "env_gated",
      executed: true,
      contract_verified: true,
      env_gate_reason: "requires macOS Spotlight",
      checks: [{ name: `check_gate_${i}`, ok: true }],
    }));
    const unsupported: DeclaredMethodEntry[] = Array.from({ length: unsupportedCount }, (_, i) => {
      const method = `m_unsup_${i}`;
      return {
        method,
        binary_frames: false,
        status: "unsupported",
        executed: true,
        contract_verified: false,
        unsupported_reason: `${method}: method not implemented in Pion station`,
        checks: [{ name: `check_unsup_${i}`, ok: false }],
      };
    });
    const declaredMethods = [...passed.map((m) => m.method), ...gated.map((m) => m.method)];
    return {
      schema_version: 1,
      station_engine: "pion",
      station_engine_verified: true,
      declared_methods: declaredMethods,
      declared_supported_count: declaredMethods.length,
      declared_runnable_count: passedCount,
      spawned_stations: [
        { profile: "desktop_instance", pid: 1001, command: "C:/Temp/comma-station-pion.exe run --port 0" },
        { profile: "workload", pid: 1002, command: "C:/Temp/comma-station-pion.exe run --port 0" },
      ],
      total: 57,
      executed: 57,
      passed: passedCount,
      env_gated: envGatedCount,
      unsupported: unsupportedCount,
      failed: 0,
      skipped: 0,
      contract_verified: declaredCount,
      passed_methods: passed.map((m) => m.method),
      unsupported_methods: unsupported.map((m) => m.method),
      failed_methods: [] as string[],
      protocol_checks: {
        out_of_process_verified: true,
        heartbeat_ok: true,
        auth_401_rejected: true,
        malformed_frames: 0,
        protocol_errors: [] as string[],
        unexpected_exits: [] as string[],
        binary_frames_received: 0,
        binary_frames_sent: 0,
        all_passed: true,
        failures: [] as string[],
      },
      methods: [...passed, ...gated, ...unsupported],
    };
  };

  // Current 18-method wave passes with floor guard 18 + matchDeclared + expectEngine pion.
  const wave18 = verifyScoreboard(makeDeclaredScoreboard(18), {
    allowUnsupported: true,
    matchDeclared: true,
    minPassed: 18,
    expectEngine: "pion",
  });
  assert.equal(wave18.ok, true, wave18.errors.join("; "));
  assert.equal(wave18.summary.declared_supported_count, 18);
  assert.equal(wave18.summary.declared_runnable_count, 18);

  // Future wave (e.g. S6 with 22 declared methods, 1 env_gated -> 21 runnable) passes automatically
  // with the SAME floor guard `--min-passed 18 --match-declared`.
  const wave22Gated = verifyScoreboard(makeDeclaredScoreboard(22, 1), {
    allowUnsupported: true,
    matchDeclared: true,
    minPassed: 18,
    expectEngine: "pion",
  });
  assert.equal(wave22Gated.ok, true, wave22Gated.errors.join("; "));

  // Regression in future wave: 22 declared, 21 pass (still >= 18!), 1 declared regresses to unsupported -> MUST FAIL!
  const regressed = makeDeclaredScoreboard(22);
  regressed.passed = 21;
  regressed.unsupported = 36;
  regressed.contract_verified = 21;
  regressed.methods[21]!.status = "unsupported";
  regressed.methods[21]!.contract_verified = false;
  regressed.methods[21]!.unsupported_reason = "m_decl_21: method not implemented in Pion station";
  regressed.passed_methods = regressed.passed_methods.slice(0, 21);
  regressed.unsupported_methods = ["m_decl_21", ...regressed.unsupported_methods];
  const regressedRes = verifyScoreboard(regressed, {
    allowUnsupported: true,
    matchDeclared: true,
    minPassed: 18,
    expectEngine: "pion",
  });
  assert.equal(regressedRes.ok, false);
  assert.ok(regressedRes.errors.some((e) => e.includes("declared method m_decl_21 regressed")));
  assert.ok(regressedRes.errors.some((e) => e.includes("passed (21) must be >= declared_runnable_count (22)")));

  // Declared env_gated method without env_gate_reason MUST FAIL.
  const badGate = makeDeclaredScoreboard(19, 1);
  badGate.methods[18]!.env_gate_reason = "";
  const badGateRes = verifyScoreboard(badGate, { allowUnsupported: true, matchDeclared: true, minPassed: 18 });
  assert.equal(badGateRes.ok, false);
  assert.ok(badGateRes.errors.some((e) => e.includes("must have contract_verified=true and a non-empty env_gate_reason")));

  // Shrinking declared_methods below --min-passed 18 floor guard MUST FAIL.
  const shrunkRes = verifyScoreboard(makeDeclaredScoreboard(10), {
    allowUnsupported: true,
    matchDeclared: true,
    minPassed: 18,
  });
  assert.equal(shrunkRes.ok, false);
  assert.ok(shrunkRes.errors.some((e) => e.includes("passed must be an integer >= 18")));
  assert.ok(shrunkRes.errors.some((e) => e.includes("declared_runnable_count (10) must be >= min_passed (18)")));

  // Under-reporting declared_methods (e.g. 18 methods pass, only 14 declared) MUST FAIL
  // both the bidirectional set check and the declared_runnable_count >= minPassed guard.
  const underDeclared14 = makeDeclaredScoreboard(18);
  underDeclared14.declared_methods = underDeclared14.declared_methods.slice(0, 14);
  underDeclared14.declared_supported_count = 14;
  underDeclared14.declared_runnable_count = 14;
  const underDeclared14Res = verifyScoreboard(underDeclared14, {
    allowUnsupported: true,
    matchDeclared: true,
    minPassed: 18,
    expectEngine: "pion",
  });
  assert.equal(underDeclared14Res.ok, false);
  assert.ok(
    underDeclared14Res.errors.some((e) => e.includes("declared_runnable_count (14) must be >= min_passed (18)")),
  );
  assert.ok(
    underDeclared14Res.errors.some((e) =>
      e.includes('method m_decl_14 has status="passed" but is missing from declared_methods'),
    ),
  );
  // Even under `--min-passed auto` (no explicit numeric floor), under-reporting MUST still fail.
  const underDeclared14AutoRes = verifyScoreboard(underDeclared14, {
    allowUnsupported: true,
    matchDeclared: true,
    expectEngine: "pion",
  });
  assert.equal(underDeclared14AutoRes.ok, false);
  assert.ok(
    underDeclared14AutoRes.errors.some((e) =>
      e.includes('method m_decl_14 has status="passed" but is missing from declared_methods'),
    ),
  );

  // Extreme under-reporting (18 methods pass, only 1 declared) MUST FAIL.
  const underDeclared1 = makeDeclaredScoreboard(18);
  underDeclared1.declared_methods = ["m_decl_0"];
  underDeclared1.declared_supported_count = 1;
  underDeclared1.declared_runnable_count = 1;
  const underDeclared1Res = verifyScoreboard(underDeclared1, {
    allowUnsupported: true,
    matchDeclared: true,
    minPassed: 18,
    expectEngine: "pion",
  });
  assert.equal(underDeclared1Res.ok, false);
  assert.ok(
    underDeclared1Res.errors.some((e) => e.includes("declared_runnable_count (1) must be >= min_passed (18)")),
  );
  assert.ok(
    underDeclared1Res.errors.some((e) =>
      e.includes('method m_decl_1 has status="passed" but is missing from declared_methods'),
    ),
  );

  // Undeclared env_gated method (with either empty or non-empty env_gate_reason) MUST FAIL.
  for (const gateReason of ["", "requires macOS Spotlight"]) {
    const undeclaredGate = makeDeclaredScoreboard(19, 1);
    undeclaredGate.declared_methods = undeclaredGate.declared_methods.filter((m) => m !== "m_decl_gate_0");
    undeclaredGate.declared_supported_count = 18;
    undeclaredGate.declared_runnable_count = 18;
    undeclaredGate.methods[18]!.env_gate_reason = gateReason;
    const undeclaredGateRes = verifyScoreboard(undeclaredGate, {
      allowUnsupported: true,
      matchDeclared: true,
      minPassed: 18,
      expectEngine: "pion",
    });
    assert.equal(undeclaredGateRes.ok, false, `must reject undeclared env_gated with reason=${JSON.stringify(gateReason)}`);
    assert.ok(
      undeclaredGateRes.errors.some((e) =>
        e.includes('method m_decl_gate_0 has status="env_gated" but is missing from declared_methods'),
      ),
    );
  }

  // Missing or empty declared_methods MUST FAIL when matchDeclared is enabled.
  const missingDeclared = makeDeclaredScoreboard(18) as Record<string, unknown>;
  delete missingDeclared.declared_methods;
  const missingRes = verifyScoreboard(missingDeclared, { allowUnsupported: true, matchDeclared: true });
  assert.equal(missingRes.ok, false);
  assert.ok(missingRes.errors.some((e) => e.includes("declared_methods must be a non-empty array")));

  // Engine mismatch or Node fallback MUST FAIL under --expect-engine pion.
  const wrongEngine = makeDeclaredScoreboard(18);
  wrongEngine.station_engine = "node";
  const wrongEngineRes = verifyScoreboard(wrongEngine, {
    allowUnsupported: true,
    matchDeclared: true,
    minPassed: 18,
    expectEngine: "pion",
  });
  assert.equal(wrongEngineRes.ok, false);
  assert.ok(wrongEngineRes.errors.some((e) => e.includes('station_engine must be "pion"')));

  const silentNodeFallback = makeDeclaredScoreboard(18);
  silentNodeFallback.spawned_stations[1]!.command = "C:\\Program Files\\nodejs\\node.exe systems/station/src/main.ts";
  const fallbackRes = verifyScoreboard(silentNodeFallback, {
    allowUnsupported: true,
    matchDeclared: true,
    minPassed: 18,
    expectEngine: "pion",
  });
  assert.equal(fallbackRes.ok, false);
  assert.ok(fallbackRes.errors.some((e) => e.includes("unexpectedly fell back to node")));

  // CLI argument parsing for --min-passed auto, --match-declared, and --expect-engine.
  const parsedAuto = parseVerifyCliArgs(["sb.json", "--allow-unsupported", "--min-passed", "auto", "--expect-engine=pion"]);
  assert.equal(parsedAuto.scoreboardPath, "sb.json");
  assert.deepEqual(parsedAuto.options, {
    allowUnsupported: true,
    matchDeclared: true,
    expectEngine: "pion",
  });
  const parsedHybrid = parseVerifyCliArgs([
    "sb.json",
    "--allow-unsupported",
    "--match-declared",
    "--min-passed",
    "18",
    "--expect-engine",
    "pion",
  ]);
  assert.deepEqual(parsedHybrid.options, {
    minPassed: 18,
    allowUnsupported: true,
    matchDeclared: true,
    expectEngine: "pion",
  });
  assert.throws(() => parseVerifyCliArgs(["sb.json", "--min-passed", "nope"]), /non-negative integer or 'auto'/);
  assert.throws(() => parseVerifyCliArgs(["sb.json", "--expect-engine", ""]), /non-empty engine name/);
});

test("run.ts records station_engine and declared_methods from live Station metadata handshake", async () => {
  const work = mkdtempSync(join(tmpdir(), "comma-bb-declared-live-"));
  const fakeBin = join(work, "comma-station-pion");
  const scoreboardPath = join(work, "scoreboard.json");
  writeFileSync(fakeBin, FAKE_PION_STATION_PY, { encoding: "utf8", mode: 0o755 });
  chmodSync(fakeBin, 0o755);

  try {
    const stationCmd = `"${fakeBin}" connect --server {server} --token {token} --root {root} --data-dir {data} --app-dir {app} --name {name}`;
    const res = await runNodeScript(
      [RUN_TS, "--station-cmd", stationCmd, "--only", "stat,read", "--allow-unsupported", "--out", scoreboardPath],
      {
        ...process.env,
        BB_FAKE_PION_ENGINE: "pion",
        BB_FAKE_PION_DECLARED_METHODS: "stat",
      },
    );
    assert.equal(res.code, 0, `run.ts exited ${String(res.code)}\nstdout:\n${res.stdout}\nstderr:\n${res.stderr}`);
    const sb = JSON.parse(readFileSync(scoreboardPath, "utf8")) as {
      station_engine: string | null;
      station_engine_verified: boolean;
      declared_methods: string[];
      declared_supported_count: number;
      declared_runnable_count: number;
    };
    assert.equal(sb.station_engine, "pion");
    assert.equal(sb.station_engine_verified, true);
    assert.deepEqual(sb.declared_methods, ["stat"]);
    assert.equal(sb.declared_supported_count, 1);
    assert.equal(sb.declared_runnable_count, 1);
  } finally {
    rmSync(work, { recursive: true, force: true });
  }
});
