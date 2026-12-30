import assert from "node:assert/strict";
import { createHash, generateKeyPairSync, sign } from "node:crypto";
import { spawnSync } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import {
  analyzeProcessSnapshots,
  resolveNonNodeEchoCommand,
  verifyEnrollment,
  checkCodeAct,
  assertExpectedCommit,
  assertInstalledPionSmoke,
  assertPhaseAPureStartup,
  assertPurePionPackageLayout,
  buildInstalledLauncherStationCmd,
  buildPwshExtractInvocation,
  buildPwshMonitorInvocation,
  buildSmokeChildEnv,
  createShadowPurePionArchive,
  DEFAULT_STAGING_FEED_URL,
  downloadAndVerifyPackage,
  evaluatePhaseARecheck,
  extractArchiveSafely,
  extractArchiveWithPwsh,
  extractAuthorizedBlackboxProcessStart,
  fetchFeedAsset,
  findLivePionRunChildren,
  isExpectedBlackboxProcessStartNode,
  isLauncherRunCommandLine,
  isNodeExecutableName,
  isPionRunCommandLine,
  isSnapshotDegraded,
  LEGACY_NODE_ARTIFACT_PATHS_WIN32,
  locateInstalledPackageLayout,
  parseCliArgs,
  parseFeedAsset,
  runPhaseAPureStartup,
  sha256File,
  validateLiveStationJson,
  verifyStagingArtifactSha256Sums,
} from "./verify-installed-pion-smoke.mjs";

const UNPACKED_DIR = "C:\\Temp\\smoke\\unpacked";
const LAUNCHER_PATH = `${UNPACKED_DIR}\\lib\\app\\resources\\native\\station\\mesh\\target\\release\\comma-station.exe`;
const PION_PATH = `${UNPACKED_DIR}\\lib\\app\\resources\\native\\station\\station\\comma-station-pion.exe`;
const PACKAGED_NODE_PATH = `${UNPACKED_DIR}\\lib\\app\\resources\\native\\station\\node\\node.exe`;
const PACKAGED_MAIN_JS_PATH = `${UNPACKED_DIR}\\lib\\app\\resources\\native\\station\\station\\main.js`;
const HOST_NODE_PATH = "C:\\hostedtoolcache\\node\\24.22.1\\x64\\node.exe";

const BLACKBOX_ECHO_SCRIPT = [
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

function makeZip(zipPath, entries) {
  const py = [
    "import json, sys, zipfile",
    "zip_path = sys.argv[1]",
    "entries = json.load(sys.stdin)",
    "with zipfile.ZipFile(zip_path, 'w') as zf:",
    "    for name, content in entries.items():",
    "        zf.writestr(name, content)",
  ].join("\n");
  const bin = process.platform === "win32" ? "python" : "python3";
  const res = spawnSync(bin, ["-I", "-c", py, zipPath], {
    input: JSON.stringify(entries),
    encoding: "utf8",
  });
  assert.equal(res.status, 0, res.stderr || res.stdout);
}

function makeGoodScoreboard(spawnedStations = [
  { profile: "desktop_instance", pid: 2001, command: `${LAUNCHER_PATH} run --app C:\\Temp\\smoke\\unpacked\\lib\\app\\resources\\native\\station` },
  { profile: "workload", pid: 2002, command: `${LAUNCHER_PATH} run --app C:\\Temp\\smoke\\unpacked\\lib\\app\\resources\\native\\station` },
  { profile: "scoped_readonly", pid: 2003, command: `${LAUNCHER_PATH} run --app C:\\Temp\\smoke\\unpacked\\lib\\app\\resources\\native\\station` },
  { profile: "auth_rejected", pid: 2004, command: `${LAUNCHER_PATH} run --app C:\\Temp\\smoke\\unpacked\\lib\\app\\resources\\native\\station` },
]) {
  return {
    station_engine: "pion",
    station_engine_verified: true,
    failed: 0,
    skipped: 0,
    declared_methods: ["stat", "read"],
    protocol_checks: { all_passed: true, failures: [] },
    spawned_stations: spawnedStations,
    methods: [
      { method: "stat", status: "passed" },
      { method: "read", status: "env_gated" },
      { method: "exec", status: "unsupported" },
    ],
  };
}

function makeCleanPhaseA() {
  const proof = analyzeProcessSnapshots(
    [
      {
        at: "2026-12-28T23:00:00.000Z",
        processes: [
          { pid: 1000, ppid: 500, name: "node.exe", executablePath: HOST_NODE_PATH, commandLine: "node verify.mjs" },
          { pid: 1500, ppid: 1000, name: "comma-station.exe", executablePath: LAUNCHER_PATH, commandLine: `"${LAUNCHER_PATH}" run --app "${UNPACKED_DIR}\\station" --port 0` },
          { pid: 1501, ppid: 1500, name: "comma-station-pion.exe", executablePath: PION_PATH, commandLine: `"${PION_PATH}" run --launcher-pipe p` },
        ],
      },
      {
        at: "2026-12-28T23:00:00.500Z",
        processes: [
          { pid: 1000, ppid: 500, name: "node.exe", executablePath: HOST_NODE_PATH, commandLine: "node verify.mjs" },
          { pid: 1500, ppid: 1000, name: "comma-station.exe", executablePath: LAUNCHER_PATH, commandLine: `"${LAUNCHER_PATH}" run --app "${UNPACKED_DIR}\\station" --port 0` },
          { pid: 1501, ppid: 1500, name: "comma-station-pion.exe", executablePath: PION_PATH, commandLine: `"${PION_PATH}" run --launcher-pipe p` },
        ],
      },
    ],
    {
      launcherPath: LAUNCHER_PATH,
      pionBinaryPath: PION_PATH,
      packagedNodePath: PACKAGED_NODE_PATH,
      packagedMainJsPath: PACKAGED_MAIN_JS_PATH,
      unpackedDir: UNPACKED_DIR,
      spawnedStations: [{ profile: "phase_a_idle", pid: 1500 }],
      postExitSnapshot: {
        at: "2026-12-28T23:00:01.000Z",
        processes: [
          { pid: 1000, ppid: 500, name: "node.exe", executablePath: HOST_NODE_PATH, commandLine: "node verify.mjs" },
        ],
      },
      allowBlackboxProcessStart: false,
      hostNodePath: HOST_NODE_PATH,
      monitorReady: true,
      monitorErrors: [],
      caseInsensitive: true,
    },
  );
  return {
    ok: true,
    version_banner_ok: true,
    version_banner: "comma-station-pion 0.1.0 roles:host,connector commands:run,status",
    launcher_pid: 1500,
    ready_pion_pid: 1501,
    recheck_pion_pid: 1501,
    same_pion_instance_after_recheck: true,
    station_json_consistent: true,
    station_json_ready: true,
    station_json: { ok: true, pid: 1500, startedAt: 1798500000000, version: "0.1.0" },
    station_json_reason: "",
    launcher_exited_early: false,
    live_after_recheck: true,
    circuit_breaker_tripped: false,
    process_proof: proof,
    errors: [],
  };
}

test("parseFeedAsset parses Velopack releases.staging.json and picks highest pion Full", () => {
  const shaOld = "a".repeat(64);
  const shaNew = "b".repeat(64);
  const asset = parseFeedAsset(
    {
      Assets: [
        {
          PackageId: "surf.comma.desktop.staging",
          Version: "2.0.0-pion.1120",
          Type: "Delta",
          FileName: "surf.comma.desktop.staging-2.0.0-pion.1120-staging-delta.nupkg",
          SHA256: shaOld,
          Size: 100,
        },
        {
          PackageId: "surf.comma.desktop.staging",
          Version: "2.0.0-pion.1119",
          Type: "Full",
          FileName: "surf.comma.desktop.staging-2.0.0-pion.1119-staging-full.nupkg",
          SHA256: shaOld,
          Size: 1000,
        },
        {
          PackageId: "surf.comma.desktop.staging",
          Version: "2.0.0-pion.1121",
          Type: "Full",
          FileName: "surf.comma.desktop.staging-2.0.0-pion.1121-staging-full.nupkg",
          SHA256: shaNew.toUpperCase(),
          Size: 2000,
        },
      ],
    },
    DEFAULT_STAGING_FEED_URL,
  );
  assert.equal(asset.feed_kind, "velopack");
  assert.equal(asset.version, "2.0.0-pion.1121");
  assert.equal(asset.sha256, shaNew);
  assert.equal(asset.size, 2000);
  assert.equal(
    asset.download_url,
    "https://cue-release.afk.surf/comma/pion/staging-inherit/win-x64/surf.comma.desktop.staging-2.0.0-pion.1121-staging-full.nupkg",
  );
});

test("parseFeedAsset rejects path traversal, invalid SHA-256, and non-archive release.json", () => {
  const sha = "c".repeat(64);
  assert.throws(
    () =>
      parseFeedAsset(
        {
          Assets: [
            {
              Version: "2.0.0-pion.1",
              Type: "Full",
              FileName: "../evil.nupkg",
              SHA256: sha,
              Size: 10,
            },
          ],
        },
        DEFAULT_STAGING_FEED_URL,
      ),
    /invalid FileName/,
  );
  assert.throws(
    () =>
      parseFeedAsset(
        {
          version: "0.1.1205",
          file: "Comma-Staging-1205-x64-win.exe",
          sha256: sha,
          size: 10,
        },
        "https://cue-release.afk.surf/comma/pion/staging/win-x64/release.json",
      ),
    /non-archive/,
  );
  const invarZip = parseFeedAsset(
    {
      version: "0.1.1205",
      file: "Comma-Staging-1205-x64-win.zip",
      sha256: sha,
      size: 1234,
    },
    "https://cue-release.afk.surf/comma/pion/staging/win-x64/release.json",
  );
  assert.equal(invarZip.feed_kind, "invar");
  assert.equal(
    invarZip.download_url,
    "https://cue-release.afk.surf/comma/pion/staging/win-x64/Comma-Staging-1205-x64-win.zip",
  );
});

test("fetchFeedAsset + downloadAndVerifyPackage verifies SHA-256 and rejects tampered bytes", async () => {
  const dir = mkdtempSync(join(tmpdir(), "installed-pion-http-"));
  const payload = Buffer.from("fake-nupkg-payload-bytes");
  const digest = createHash("sha256").update(payload).digest("hex");
  const server = createServer((req, res) => {
    if (req.url === "/releases.staging.json") {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(
        JSON.stringify({
          Assets: [
            {
              PackageId: "surf.comma.desktop.staging",
              Version: "2.0.0-pion.999",
              Type: "Full",
              FileName: "pkg.nupkg",
              SHA256: digest,
              Size: payload.length,
            },
          ],
        }),
      );
      return;
    }
    if (req.url === "/pkg.nupkg") {
      res.writeHead(200, { "Content-Type": "application/octet-stream" });
      res.end(payload);
      return;
    }
    res.writeHead(404).end();
  });
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
  try {
    const port = server.address().port;
    const feedUrl = `http://127.0.0.1:${port}/releases.staging.json`;
    const asset = await fetchFeedAsset(feedUrl);
    assert.equal(asset.version, "2.0.0-pion.999");
    const dest = join(dir, "pkg.nupkg");
    const dl = await downloadAndVerifyPackage(asset.download_url, dest, asset.sha256, asset.size);
    assert.equal(dl.sha256, digest);
    assert.equal(readFileSync(dest).toString(), payload.toString());

    await assert.rejects(
      downloadAndVerifyPackage(asset.download_url, join(dir, "bad.nupkg"), "0".repeat(64), asset.size),
      /SHA-256 mismatch/,
    );
  } finally {
    server.close();
    rmSync(dir, { recursive: true, force: true });
  }
});

test("extractArchiveSafely rejects Zip-Slip and locates real packaged Windows station layout", () => {
  const dir = mkdtempSync(join(tmpdir(), "installed-pion-pkg-"));
  try {
    const evilZip = join(dir, "evil.nupkg");
    makeZip(evilZip, { "lib/app/../../escape.txt": "boom" });
    assert.throws(() => extractArchiveSafely(evilZip, join(dir, "evil-out")), /unsafe archive path|extraction failed/);
    assert.equal(existsSync(join(dir, "escape.txt")), false);

    const goodZip = join(dir, "good.nupkg");
    const commit = "8ab84bd9130b8ac2deca57dfa92351525dc6e459";
    makeZip(goodZip, {
      "lib/app/comma-staging.exe": "app",
      "lib/app/resources/build.json": JSON.stringify({
        version: "2.0.0-pion.1121",
        versionCode: 1221,
        channel: "staging",
        identity: "inherit",
        posthogKey: "phc_secret_should_not_appear",
        buildSha: commit,
      }),
      "lib/app/resources/native/station/mesh/target/release/comma-station.exe": "launcher",
      "lib/app/resources/native/station/station/comma-station-pion.exe": "pion",
      "lib/app/resources/native/station/station/main.js": "node-entry",
      "lib/app/resources/native/station/node/node.exe": "node-bin",
      "lib/app/resources/native/station/station/comma-runner.exe": "runner",
    });

    const out = join(dir, "unpacked");
    extractArchiveSafely(goodZip, out);
    const layout = locateInstalledPackageLayout(out, { platform: "win32" });
    assert.equal(layout.build.commit, commit);
    assert.equal(layout.build.version, "2.0.0-pion.1121");
    assert.equal(layout.build.channel, "staging");
    assert.equal(layout.build.identity, "inherit");
    assert.equal("posthogKey" in layout.build, false);
    assert.match(layout.launcher_path.replace(/\\/g, "/"), /resources\/native\/station\/mesh\/target\/release\/comma-station\.exe$/);
    assert.match(layout.pion_binary_path.replace(/\\/g, "/"), /resources\/native\/station\/station\/comma-station-pion\.exe$/);
    assert.match(layout.packaged_runner_path.replace(/\\/g, "/"), /resources\/native\/station\/station\/comma-runner\.exe$/);

    const cmd = buildInstalledLauncherStationCmd(layout.launcher_path, layout.station_app_dir);
    assert.equal(cmd, `"${layout.launcher_path}" run --app "${layout.station_app_dir}"`);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("pwsh invocations pass parameters via env vars (never broken -Command $args) and work in real pwsh", () => {
  const monInv = buildPwshMonitorInvocation(175, "pwsh", {});
  assert.equal(monInv.args.length, 4);
  assert.equal(monInv.args[2], "-Command");
  assert.equal(monInv.env.COMMA_SMOKE_POLL_MS, "175");
  assert.equal(monInv.args[3].includes("$args"), false);
  assert.equal(monInv.args[3].includes("$env:COMMA_SMOKE_POLL_MS"), true);
  assert.throws(() => buildPwshMonitorInvocation(10), /integer >= 25/);

  const extInv = buildPwshExtractInvocation("/tmp/a.nupkg", "/tmp/out", "pwsh", {});
  assert.equal(extInv.args.length, 4);
  assert.equal(extInv.args[2], "-Command");
  assert.equal(extInv.env.COMMA_SMOKE_ARCHIVE, "/tmp/a.nupkg");
  assert.equal(extInv.env.COMMA_SMOKE_DEST, "/tmp/out");
  assert.equal(extInv.args[3].includes("$args"), false);
  assert.equal(extInv.args[3].includes("$env:COMMA_SMOKE_ARCHIVE"), true);

  // If pwsh is installed on this host, prove both env-var extraction and pollMs validation actually execute.
  const hasPwsh = spawnSync("pwsh", ["--version"], { encoding: "utf8" }).status === 0;
  if (hasPwsh) {
    const dir = mkdtempSync(join(tmpdir(), "installed-pion-pwsh-"));
    try {
      const zipPath = join(dir, "sample.nupkg");
      const outDir = join(dir, "out");
      makeZip(zipPath, {
        "lib/app/resources/a%20b.txt": "hello-pwsh-env",
        "lib/app/resources/build.json": '{"buildSha":"8ab84bd9130b8ac2deca57dfa92351525dc6e459"}',
      });
      extractArchiveWithPwsh(zipPath, outDir, "pwsh");
      assert.equal(readFileSync(join(outDir, "lib", "app", "resources", "a b.txt"), "utf8"), "hello-pwsh-env");

      // Zip-Slip refused by pwsh fallback too
      const evilZip = join(dir, "evil.nupkg");
      makeZip(evilZip, { "lib/app/../../escaped.txt": "nope" });
      assert.throws(() => extractArchiveWithPwsh(evilZip, join(dir, "evil-out"), "pwsh"), /unsafe archive path|extraction failed/);
      assert.equal(existsSync(join(dir, "escaped.txt")), false);

      // Verify COMMA_SMOKE_POLL_MS parsing in real pwsh (both valid and missing)
      const parseSnippet = monInv.args[3].split("$emit =")[0] + "\nWrite-Output \"POLL=$pollMs\"";
      const okPoll = spawnSync("pwsh", ["-NoProfile", "-NonInteractive", "-Command", parseSnippet], {
        env: { ...process.env, COMMA_SMOKE_POLL_MS: "175" },
        encoding: "utf8",
      });
      assert.equal(okPoll.status, 0, okPoll.stderr);
      assert.equal(okPoll.stdout.trim(), "POLL=175");

      const badPoll = spawnSync("pwsh", ["-NoProfile", "-NonInteractive", "-Command", parseSnippet], {
        env: { ...process.env, COMMA_SMOKE_POLL_MS: "" },
        encoding: "utf8",
      });
      assert.notEqual(badPoll.status, 0);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  }
});

test("Legacy echo classification never exempts a Node child from strict installed smoke", () => {
  const processStartProc = {
    pid: 4500,
    ppid: 3001,
    name: "node.exe",
    executablePath: HOST_NODE_PATH,
    commandLine: `"${HOST_NODE_PATH}" -e "${BLACKBOX_ECHO_SCRIPT}"`,
  };
  const arbitrarySystemNode = {
    pid: 4501,
    ppid: 3001,
    name: "node.exe",
    executablePath: HOST_NODE_PATH,
    commandLine: `"${HOST_NODE_PATH}" -e "console.log('unrelated')"`,
  };
  const packagedNodeRunningEcho = {
    pid: 4502,
    ppid: 3001,
    name: "node.exe",
    executablePath: PACKAGED_NODE_PATH,
    commandLine: `"${PACKAGED_NODE_PATH}" -e "${BLACKBOX_ECHO_SCRIPT}"`,
  };
  const hostNodeRunningMainJs = {
    pid: 4503,
    ppid: 3001,
    name: "node.exe",
    executablePath: HOST_NODE_PATH,
    commandLine: `"${HOST_NODE_PATH}" "${PACKAGED_MAIN_JS_PATH}" run`,
  };
  const otherNodeRunningEcho = {
    pid: 4504,
    ppid: 3001,
    name: "node.exe",
    executablePath: "C:\\other\\node.exe",
    commandLine: `"C:\\other\\node.exe" -e "${BLACKBOX_ECHO_SCRIPT}"`,
  };

  const baseOpts = {
    unpackedDir: UNPACKED_DIR,
    packagedNodePath: PACKAGED_NODE_PATH,
    packagedMainJsPath: PACKAGED_MAIN_JS_PATH,
    hostNodePath: HOST_NODE_PATH,
    authorizedProcessStartPid: 4500,
    desktopLauncherPid: 2001,
    rootLauncherPid: 2001,
    caseInsensitive: true,
  };

  assert.equal(isExpectedBlackboxProcessStartNode(processStartProc, { ...baseOpts, allowBlackboxProcessStart: false }), false);
  assert.equal(isExpectedBlackboxProcessStartNode(processStartProc, { ...baseOpts, allowBlackboxProcessStart: true }), true);
  // Exact PID & desktop_instance ownership enforcement: extra same-command PID or workload ownership MUST NOT be exempted
  assert.equal(isExpectedBlackboxProcessStartNode({ ...processStartProc, pid: 4599 }, { ...baseOpts, allowBlackboxProcessStart: true }), false);
  assert.equal(isExpectedBlackboxProcessStartNode(processStartProc, { ...baseOpts, allowBlackboxProcessStart: true, rootLauncherPid: 2002 }), false);
  assert.equal(isExpectedBlackboxProcessStartNode(processStartProc, { ...baseOpts, allowBlackboxProcessStart: true, authorizedProcessStartPid: null }), false);
  assert.equal(isExpectedBlackboxProcessStartNode(arbitrarySystemNode, { ...baseOpts, allowBlackboxProcessStart: true }), false);
  assert.equal(isExpectedBlackboxProcessStartNode(packagedNodeRunningEcho, { ...baseOpts, allowBlackboxProcessStart: true }), false);
  assert.equal(isExpectedBlackboxProcessStartNode(hostNodeRunningMainJs, { ...baseOpts, allowBlackboxProcessStart: true }), false);
  assert.equal(isExpectedBlackboxProcessStartNode(otherNodeRunningEcho, { ...baseOpts, allowBlackboxProcessStart: true }), false);

  const spawnedStations = [
    { profile: "desktop_instance", pid: 2001, command: `${LAUNCHER_PATH} run --app C:\\Temp\\smoke\\unpacked\\lib\\app\\resources\\native\\station` },
    { profile: "workload", pid: 2002, command: `${LAUNCHER_PATH} run --app C:\\Temp\\smoke\\unpacked\\lib\\app\\resources\\native\\station` },
  ];
  const sb = makeGoodScoreboard(spawnedStations);
  sb.declared_methods.push("process_start");
  sb.methods.push({
    method: "process_start",
    status: "passed",
    checks: [
      {
        name: "process_start_ok",
        ok: true,
        detail: JSON.stringify({ process_name: "bb-echo-proc", status: "running", pid: 4500 }),
      },
    ],
  });
  const extracted = extractAuthorizedBlackboxProcessStart(sb);
  assert.equal(extracted.authorizedPid, 4500);
  assert.equal(extracted.desktopLauncherPid, 2001);

  const cleanPostExit = {
    at: "2026-12-28T23:00:10.000Z",
    processes: [{ pid: 1000, ppid: 500, name: "node.exe", executablePath: HOST_NODE_PATH, commandLine: "node verify.mjs" }],
  };
  const makeSnap = (extraProcs) => [
    {
      at: "2026-12-28T23:00:00.000Z",
      processes: [
        { pid: 1000, ppid: 500, name: "node.exe", executablePath: HOST_NODE_PATH, commandLine: "node run.ts" },
        { pid: 2001, ppid: 1000, name: "comma-station.exe", executablePath: LAUNCHER_PATH, commandLine: `"${LAUNCHER_PATH}" run --app "${UNPACKED_DIR}"` },
        { pid: 3001, ppid: 2001, name: "comma-station-pion.exe", executablePath: PION_PATH, commandLine: `"${PION_PATH}" run --launcher-pipe p` },
        { pid: 2002, ppid: 1000, name: "comma-station.exe", executablePath: LAUNCHER_PATH, commandLine: `"${LAUNCHER_PATH}" run --app "${UNPACKED_DIR}"` },
        { pid: 3002, ppid: 2002, name: "comma-station-pion.exe", executablePath: PION_PATH, commandLine: `"${PION_PATH}" run --launcher-pipe p2` },
        ...extraProcs,
      ],
    },
  ];

  // Phase B: exact authorized process_start child under desktop_instance is exempted and explicitly counted
  const phaseBAllowed = analyzeProcessSnapshots(makeSnap([processStartProc]), {
    ...baseOpts,
    launcherPath: LAUNCHER_PATH,
    pionBinaryPath: PION_PATH,
    spawnedStations,
    postExitSnapshot: cleanPostExit,
    allowBlackboxProcessStart: true,
    authorizedProcessStartPid: extracted.authorizedPid,
    desktopLauncherPid: extracted.desktopLauncherPid,
  });
  assert.equal(phaseBAllowed.packaged_node_count, 0);
  assert.equal(phaseBAllowed.unauthorized_system_node_count, 0);
  assert.equal(phaseBAllowed.expected_blackbox_process_start_node_count, 1);
  assert.equal(phaseBAllowed.node_child_count, 0);
  assert.equal(
    assertInstalledPionSmoke({
      phaseA: makeCleanPhaseA(),
      scoreboard: sb,
      verifyScoreboardExitCode: 0,
      blackboxExitCode: 0,
      launcherPath: LAUNCHER_PATH,
      processProof: phaseBAllowed,
      caseInsensitive: true,
    }).ok,
    false,
  );

  const shell = { ...processStartProc, executablePath: "", commandLine: "" };
  const proof = analyzeProcessSnapshots(makeSnap([shell]), {
    ...baseOpts, launcherPath: LAUNCHER_PATH, pionBinaryPath: PION_PATH,
    spawnedStations, postExitSnapshot: cleanPostExit, allowBlackboxProcessStart: true,
  });
  assert.equal(proof.expected_blackbox_process_start_node_count, 0);
  assert.deepEqual(proof.unauthorized_system_node_processes.map(p => [p.pid, p.ppid, p.root_launcher_pid]),
    [[4500, 3001, 2001]]);
  // Phase B: extra same-command echo PID under workload OR extra PID under desktop_instance MUST FAIL
  const rogueWorkloadEcho = { ...processStartProc, pid: 4510, ppid: 3002 };
  const rogueDesktopExtraEcho = { ...processStartProc, pid: 4511, ppid: 3001 };
  for (const [label, rogueProc] of [
    ["workload_same_cmd_echo", rogueWorkloadEcho],
    ["desktop_extra_same_cmd_echo", rogueDesktopExtraEcho],
  ]) {
    const rogueProof = analyzeProcessSnapshots(makeSnap([processStartProc, rogueProc]), {
      ...baseOpts,
      launcherPath: LAUNCHER_PATH,
      pionBinaryPath: PION_PATH,
      spawnedStations,
      postExitSnapshot: cleanPostExit,
      allowBlackboxProcessStart: true,
      authorizedProcessStartPid: extracted.authorizedPid,
      desktopLauncherPid: extracted.desktopLauncherPid,
    });
    assert.equal(rogueProof.expected_blackbox_process_start_node_count, 1, label);
    assert.equal(rogueProof.unauthorized_system_node_count, 1, label);
    assert.equal(rogueProof.unauthorized_system_node_processes[0].pid, rogueProc.pid, label);
    assert.equal(
      assertInstalledPionSmoke({
        phaseA: makeCleanPhaseA(),
        scoreboard: sb,
        verifyScoreboardExitCode: 0,
        blackboxExitCode: 0,
        launcherPath: LAUNCHER_PATH,
        processProof: rogueProof,
        caseInsensitive: true,
      }).ok,
      false,
      `expected ${label} to fail closed`,
    );
  }

  // Phase A: even the exact process_start echo child is FORBIDDEN (system_node_count must be 0)
  const phaseAWithSysNode = analyzeProcessSnapshots(makeSnap([processStartProc]), {
    ...baseOpts,
    launcherPath: LAUNCHER_PATH,
    pionBinaryPath: PION_PATH,
    spawnedStations: [{ profile: "phase_a_idle", pid: 2001 }],
    postExitSnapshot: cleanPostExit,
    allowBlackboxProcessStart: false,
  });
  assert.equal(phaseAWithSysNode.system_node_count, 1);
  assert.equal(phaseAWithSysNode.unauthorized_system_node_count, 1);
  const paCheck = assertPhaseAPureStartup({ ...makeCleanPhaseA(), process_proof: phaseAWithSysNode });
  assert.equal(paCheck.ok, false);
  assert.match(paCheck.errors.join("\n"), /system_node_count must be 0/);

  // Phase B: arbitrary system node, packaged node, or host node running station/main.js all FAIL
  for (const [label, badProc] of [
    ["arbitrary_system_node", arbitrarySystemNode],
    ["packaged_node_echo", packagedNodeRunningEcho],
    ["host_node_main_js", hostNodeRunningMainJs],
  ]) {
    const proof = analyzeProcessSnapshots(makeSnap([badProc]), {
      ...baseOpts,
      launcherPath: LAUNCHER_PATH,
      pionBinaryPath: PION_PATH,
      spawnedStations,
      postExitSnapshot: cleanPostExit,
      allowBlackboxProcessStart: true,
    });
    const evalRes = assertInstalledPionSmoke({
      phaseA: makeCleanPhaseA(),
      scoreboard: sb,
      verifyScoreboardExitCode: 0,
      blackboxExitCode: 0,
      launcherPath: LAUNCHER_PATH,
      processProof: proof,
      caseInsensitive: true,
    });
    assert.equal(evalRes.ok, false, `expected ${label} to fail closed`);
  }

  // Phase B: exempted process_start child that leaks past postExitSnapshot MUST fail
  const leakedPostExit = {
    at: "2026-12-28T23:00:10.000Z",
    processes: [
      { pid: 1000, ppid: 500, name: "node.exe", executablePath: HOST_NODE_PATH, commandLine: "node verify.mjs" },
      processStartProc,
    ],
  };
  const leakedProof = analyzeProcessSnapshots(makeSnap([processStartProc]), {
    ...baseOpts,
    launcherPath: LAUNCHER_PATH,
    pionBinaryPath: PION_PATH,
    spawnedStations,
    postExitSnapshot: leakedPostExit,
    allowBlackboxProcessStart: true,
  });
  assert.equal(leakedProof.post_exit_leftover_count, 1);
});

test("P1-2: cross-frame parent-exit tracking catches surviving node.exe children after parent exits", () => {
  const cleanPostExit = {
    at: "2026-12-28T23:00:05.000Z",
    processes: [{ pid: 1000, ppid: 500, name: "node.exe", executablePath: HOST_NODE_PATH, commandLine: "node verify.mjs" }],
  };

  // Case 1: Frame 1 observes launcher 2001 -> cmd 3001; Frame 2 has BOTH 2001 & 3001 exited, leaving node 3002 (ppid=3001)
  const crossFrameGrandchild = analyzeProcessSnapshots(
    [
      {
        at: "2026-12-28T23:00:00.000Z",
        processes: [
          { pid: 2001, ppid: 1000, name: "comma-station.exe", executablePath: LAUNCHER_PATH, commandLine: `"${LAUNCHER_PATH}" run --app "${UNPACKED_DIR}"` },
          { pid: 3001, ppid: 2001, name: "cmd.exe", executablePath: "C:\\Windows\\System32\\cmd.exe", commandLine: "cmd /c wrapper" },
        ],
      },
      {
        at: "2026-12-28T23:00:01.000Z",
        processes: [
          // Both 2001 and 3001 are GONE; 3002 survives with ppid=3001!
          { pid: 3002, ppid: 3001, name: "node.exe", executablePath: HOST_NODE_PATH, commandLine: `"${HOST_NODE_PATH}" -e "setInterval(()=>{},1000)"` },
        ],
      },
    ],
    {
      launcherPath: LAUNCHER_PATH,
      pionBinaryPath: PION_PATH,
      packagedNodePath: PACKAGED_NODE_PATH,
      packagedMainJsPath: PACKAGED_MAIN_JS_PATH,
      unpackedDir: UNPACKED_DIR,
      spawnedLauncherPids: [2001],
      postExitSnapshot: cleanPostExit,
      allowBlackboxProcessStart: true,
      hostNodePath: HOST_NODE_PATH,
      caseInsensitive: true,
    },
  );
  assert.equal(crossFrameGrandchild.unauthorized_system_node_count, 1);
  assert.equal(crossFrameGrandchild.unauthorized_system_node_processes[0].pid, 3002);
  assert.equal(crossFrameGrandchild.unauthorized_system_node_processes[0].relation, "launcher_descendant_parent_exited");
  assert.equal(crossFrameGrandchild.unauthorized_system_node_processes[0].root_launcher_pid, 2001);

  // Case 2: Launcher 2001 exited BEFORE its direct child node.exe 3005 was sampled in Frame 2
  const crossFrameDirectChild = analyzeProcessSnapshots(
    [
      {
        at: "2026-12-28T23:00:00.000Z",
        processes: [
          { pid: 2001, ppid: 1000, name: "comma-station.exe", executablePath: LAUNCHER_PATH, commandLine: `"${LAUNCHER_PATH}" run --app "${UNPACKED_DIR}"` },
        ],
      },
      {
        at: "2026-12-28T23:00:01.000Z",
        processes: [
          { pid: 3005, ppid: 2001, name: "node.exe", executablePath: HOST_NODE_PATH, commandLine: `"${HOST_NODE_PATH}" script.js` },
        ],
      },
    ],
    {
      launcherPath: LAUNCHER_PATH,
      pionBinaryPath: PION_PATH,
      packagedNodePath: PACKAGED_NODE_PATH,
      packagedMainJsPath: PACKAGED_MAIN_JS_PATH,
      unpackedDir: UNPACKED_DIR,
      spawnedLauncherPids: [2001],
      postExitSnapshot: cleanPostExit,
      allowBlackboxProcessStart: true,
      hostNodePath: HOST_NODE_PATH,
      caseInsensitive: true,
    },
  );
  assert.equal(crossFrameDirectChild.unauthorized_system_node_count, 1);
  assert.equal(crossFrameDirectChild.unauthorized_system_node_processes[0].pid, 3005);
});

test("P1-2: monitor errors, sampling gaps, missing readiness, --version-only, empty frames, and missing per-launcher evidence all fail closed", () => {
  const sb4 = makeGoodScoreboard();
  const cleanPostExit = {
    at: "2026-12-28T23:00:10.000Z",
    processes: [{ pid: 1000, ppid: 500, name: "node.exe", executablePath: HOST_NODE_PATH, commandLine: "node verify.mjs" }],
  };
  const allFourRunningSnap = {
    at: "2026-12-28T23:00:01.000Z",
    processes: [
      { pid: 1000, ppid: 500, name: "node.exe", executablePath: HOST_NODE_PATH, commandLine: "node run.ts" },
      { pid: 2001, ppid: 1000, name: "comma-station.exe", executablePath: LAUNCHER_PATH, commandLine: `"${LAUNCHER_PATH}" run --app x` },
      { pid: 3001, ppid: 2001, name: "comma-station-pion.exe", executablePath: PION_PATH, commandLine: `"${PION_PATH}" run` },
      { pid: 2002, ppid: 1000, name: "comma-station.exe", executablePath: LAUNCHER_PATH, commandLine: `"${LAUNCHER_PATH}" run --app x` },
      { pid: 3002, ppid: 2002, name: "comma-station-pion.exe", executablePath: PION_PATH, commandLine: `"${PION_PATH}" run` },
      { pid: 2003, ppid: 1000, name: "comma-station.exe", executablePath: LAUNCHER_PATH, commandLine: `"${LAUNCHER_PATH}" run --app x` },
      { pid: 3003, ppid: 2003, name: "comma-station-pion.exe", executablePath: PION_PATH, commandLine: `"${PION_PATH}" run` },
      { pid: 2004, ppid: 1000, name: "comma-station.exe", executablePath: LAUNCHER_PATH, commandLine: `"${LAUNCHER_PATH}" run --app x` },
      { pid: 3004, ppid: 2004, name: "comma-station-pion.exe", executablePath: PION_PATH, commandLine: `"${PION_PATH}" run` },
    ],
  };

  // All 4 launchers observed running `run` + Pion children + non-empty post-exit -> PASS
  const fullProof = analyzeProcessSnapshots([allFourRunningSnap], {
    launcherPath: LAUNCHER_PATH,
    pionBinaryPath: PION_PATH,
    packagedNodePath: PACKAGED_NODE_PATH,
    packagedMainJsPath: PACKAGED_MAIN_JS_PATH,
    unpackedDir: UNPACKED_DIR,
    spawnedStations: sb4.spawned_stations,
    postExitSnapshot: cleanPostExit,
    allowBlackboxProcessStart: true,
    hostNodePath: HOST_NODE_PATH,
    monitorReady: true,
    monitorErrors: [],
    caseInsensitive: true,
  });
  assert.equal(
    assertInstalledPionSmoke({
      phaseA: makeCleanPhaseA(),
      scoreboard: sb4,
      verifyScoreboardExitCode: 0,
      blackboxExitCode: 0,
      launcherPath: LAUNCHER_PATH,
      processProof: fullProof,
      caseInsensitive: true,
    }).ok,
    true,
  );

  // 1. Only 1 `--version` launcher + empty post-exit frame -> MUST FAIL
  const versionOnlyProof = analyzeProcessSnapshots(
    [
      {
        at: "2026-12-28T23:00:01.000Z",
        processes: [
          { pid: 2001, ppid: 1000, name: "comma-station.exe", executablePath: LAUNCHER_PATH, commandLine: `"${LAUNCHER_PATH}" --version` },
        ],
      },
    ],
    {
      launcherPath: LAUNCHER_PATH,
      pionBinaryPath: PION_PATH,
      unpackedDir: UNPACKED_DIR,
      spawnedStations: sb4.spawned_stations,
      postExitSnapshot: { at: "2026-12-28T23:00:02.000Z", processes: [] },
      monitorReady: true,
      monitorErrors: [],
      caseInsensitive: true,
    },
  );
  const verOnlyEval = assertInstalledPionSmoke({
    phaseA: makeCleanPhaseA(),
    scoreboard: sb4,
    verifyScoreboardExitCode: 0,
    blackboxExitCode: 0,
    launcherPath: LAUNCHER_PATH,
    processProof: versionOnlyProof,
    caseInsensitive: true,
  });
  assert.equal(verOnlyEval.ok, false);
  assert.match(verOnlyEval.errors.join("\n"), /post-exit process snapshot was empty/);
  assert.match(verOnlyEval.errors.join("\n"), /never observed executing 'run'/);

  // 2. Missing 1 of 4 spawned launchers (only 3 observed) -> MUST FAIL
  const missingOneSnap = {
    at: "2026-12-28T23:00:01.000Z",
    processes: allFourRunningSnap.processes.filter((p) => p.pid !== 2004 && p.pid !== 3004),
  };
  const missingOneProof = analyzeProcessSnapshots([missingOneSnap], {
    launcherPath: LAUNCHER_PATH,
    pionBinaryPath: PION_PATH,
    unpackedDir: UNPACKED_DIR,
    spawnedStations: sb4.spawned_stations,
    postExitSnapshot: cleanPostExit,
    monitorReady: true,
    monitorErrors: [],
    caseInsensitive: true,
  });
  const missingOneEval = assertInstalledPionSmoke({
    phaseA: makeCleanPhaseA(),
    scoreboard: sb4,
    verifyScoreboardExitCode: 0,
    blackboxExitCode: 0,
    launcherPath: LAUNCHER_PATH,
    processProof: missingOneProof,
    caseInsensitive: true,
  });
  assert.equal(missingOneEval.ok, false);
  assert.match(missingOneEval.errors.join("\n"), /auth_rejected \(pid=2004\)/);

  // 3. Monitor error -> MUST FAIL
  const errProof = { ...fullProof, monitor_error_count: 1, monitor_errors: ["WMI call failed"] };
  const errEval = assertInstalledPionSmoke({
    phaseA: makeCleanPhaseA(),
    scoreboard: sb4,
    verifyScoreboardExitCode: 0,
    blackboxExitCode: 0,
    launcherPath: LAUNCHER_PATH,
    processProof: errProof,
    caseInsensitive: true,
  });
  assert.equal(errEval.ok, false);
  assert.match(errEval.errors.join("\n"), /process monitor reported 1 error/);

  // 4. Monitor not ready -> MUST FAIL
  const notReadyEval = assertInstalledPionSmoke({
    phaseA: makeCleanPhaseA(),
    scoreboard: sb4,
    verifyScoreboardExitCode: 0,
    blackboxExitCode: 0,
    launcherPath: LAUNCHER_PATH,
    processProof: { ...fullProof, monitor_ready: false },
    caseInsensitive: true,
  });
  assert.equal(notReadyEval.ok, false);
  assert.match(notReadyEval.errors.join("\n"), /readiness handshake/);

  // 5. Monitor sampling gap -> MUST FAIL
  const gapProof = analyzeProcessSnapshots(
    [
      allFourRunningSnap,
      { ...allFourRunningSnap, at: "2026-12-28T23:00:30.000Z" },
    ],
    {
      launcherPath: LAUNCHER_PATH,
      pionBinaryPath: PION_PATH,
      unpackedDir: UNPACKED_DIR,
      spawnedStations: sb4.spawned_stations,
      postExitSnapshot: cleanPostExit,
      monitorReady: true,
      monitorErrors: [],
      maxSamplingGapMs: 5000,
      caseInsensitive: true,
    },
  );
  assert.equal(gapProof.sampling_gap_count, 1);
  const gapEval = assertInstalledPionSmoke({
    phaseA: makeCleanPhaseA(),
    scoreboard: sb4,
    verifyScoreboardExitCode: 0,
    blackboxExitCode: 0,
    launcherPath: LAUNCHER_PATH,
    processProof: gapProof,
    caseInsensitive: true,
  });
  assert.equal(gapEval.ok, false);
  assert.match(gapEval.errors.join("\n"), /sampling gap/);

  // 6. Tail sampling stall (61s between last running snapshot and post-exit / monitor stop) -> MUST FAIL
  const tailStallProof = analyzeProcessSnapshots([allFourRunningSnap], {
    launcherPath: LAUNCHER_PATH,
    pionBinaryPath: PION_PATH,
    unpackedDir: UNPACKED_DIR,
    spawnedStations: sb4.spawned_stations,
    postExitSnapshot: {
      at: "2026-12-28T23:01:02.000Z", // 61s after 23:00:01Z!
      processes: [{ pid: 1000, ppid: 500, name: "node.exe", executablePath: HOST_NODE_PATH, commandLine: "node verify.mjs" }],
    },
    monitorStoppedAt: "2026-12-28T23:01:02.000Z",
    monitorReady: true,
    monitorErrors: [],
    maxSamplingGapMs: 15_000,
    caseInsensitive: true,
  });
  assert.ok(tailStallProof.sampling_gap_count >= 1);
  assert.equal(
    assertInstalledPionSmoke({
      phaseA: makeCleanPhaseA(),
      scoreboard: sb4,
      verifyScoreboardExitCode: 0,
      blackboxExitCode: 0,
      launcherPath: LAUNCHER_PATH,
      processProof: tailStallProof,
      caseInsensitive: true,
    }).ok,
    false,
  );

  // 7. Forced monitor termination (stalled monitor killed on stop) -> MUST FAIL
  const forcedStopProof = analyzeProcessSnapshots([allFourRunningSnap], {
    launcherPath: LAUNCHER_PATH,
    pionBinaryPath: PION_PATH,
    unpackedDir: UNPACKED_DIR,
    spawnedStations: sb4.spawned_stations,
    postExitSnapshot: cleanPostExit,
    monitorReady: true,
    monitorErrors: [],
    monitorForcedStop: true,
    caseInsensitive: true,
  });
  assert.equal(forcedStopProof.monitor_forced_stop, true);
  assert.ok(forcedStopProof.monitor_error_count >= 1);
  assert.equal(
    assertInstalledPionSmoke({
      phaseA: makeCleanPhaseA(),
      scoreboard: sb4,
      verifyScoreboardExitCode: 0,
      blackboxExitCode: 0,
      launcherPath: LAUNCHER_PATH,
      processProof: forcedStopProof,
      caseInsensitive: true,
    }).ok,
    false,
  );

  // 8. Phase B Pion child running only `--version` (never `run`) -> MUST FAIL
  const pionVersionOnlySnap = {
    at: "2026-12-28T23:00:01.000Z",
    processes: allFourRunningSnap.processes.map((p) =>
      p.pid === 3001 ? { ...p, commandLine: `"${PION_PATH}" --version` } : p,
    ),
  };
  const pionVerOnlyProof = analyzeProcessSnapshots([pionVersionOnlySnap], {
    launcherPath: LAUNCHER_PATH,
    pionBinaryPath: PION_PATH,
    unpackedDir: UNPACKED_DIR,
    spawnedStations: sb4.spawned_stations,
    postExitSnapshot: cleanPostExit,
    monitorReady: true,
    monitorErrors: [],
    caseInsensitive: true,
  });
  assert.deepEqual(pionVerOnlyProof.launcher_evidence.find((e) => e.pid === 2001).observed_pion_child_pids, []);
  assert.equal(
    assertInstalledPionSmoke({
      phaseA: makeCleanPhaseA(),
      scoreboard: sb4,
      verifyScoreboardExitCode: 0,
      blackboxExitCode: 0,
      launcherPath: LAUNCHER_PATH,
      processProof: pionVerOnlyProof,
      caseInsensitive: true,
    }).ok,
    false,
  );

  // 9. CIM-degraded snapshot without parent PID attribution -> MUST FAIL
  const cimDegradedSnap = {
    at: "2026-12-28T23:00:01.000Z",
    processes: allFourRunningSnap.processes.map((p) => ({ ...p, ppid: 0, parentPidKnown: false })),
  };
  assert.equal(isSnapshotDegraded(cimDegradedSnap), true);
  const degradedProof = analyzeProcessSnapshots([allFourRunningSnap, cimDegradedSnap], {
    launcherPath: LAUNCHER_PATH,
    pionBinaryPath: PION_PATH,
    unpackedDir: UNPACKED_DIR,
    spawnedStations: sb4.spawned_stations,
    postExitSnapshot: cleanPostExit,
    monitorReady: true,
    monitorErrors: [],
    caseInsensitive: true,
  });
  assert.equal(degradedProof.degraded_snapshot_count, 1);
  assert.equal(
    assertInstalledPionSmoke({
      phaseA: makeCleanPhaseA(),
      scoreboard: sb4,
      verifyScoreboardExitCode: 0,
      blackboxExitCode: 0,
      launcherPath: LAUNCHER_PATH,
      processProof: degradedProof,
      caseInsensitive: true,
    }).ok,
    false,
  );
});

test("v3 Phase A steady-state recheck enforces same live Pion run instance and rejects degraded/version-only frames", () => {
  const t0 = 1798500000000;
  const sj = { ok: true, pid: 1500, startedAt: t0 + 100, version: "0.1.0" };
  const readySnap = {
    at: "2026-12-28T23:00:00.000Z",
    processes: [
      { pid: 1000, ppid: 500, name: "node.exe", executablePath: HOST_NODE_PATH, commandLine: "node verify.mjs" },
      { pid: 1500, ppid: 1000, name: "comma-station.exe", executablePath: LAUNCHER_PATH, commandLine: `"${LAUNCHER_PATH}" run --app x` },
      { pid: 1501, ppid: 1500, name: "comma-station-pion.exe", executablePath: PION_PATH, commandLine: `"${PION_PATH}" run --launcher-pipe p`, creationDate: "2026-12-28T22:59:59.500Z" },
    ],
  };

  // Same launcher + same live Pion run instance + unchanged station.json -> PASS
  const okRecheck = evaluatePhaseARecheck({
    readySnapshot: readySnap,
    recheckSnapshot: { ...readySnap, at: "2026-12-28T23:00:00.500Z" },
    readyStationJson: sj,
    recheckStationJson: sj,
    launcherPid: 1500,
    launcherPath: LAUNCHER_PATH,
    pionBinaryPath: PION_PATH,
    caseInsensitive: true,
  });
  assert.equal(okRecheck.ok, true);
  assert.equal(okRecheck.ready_pion_pid, 1501);
  assert.equal(okRecheck.recheck_pion_pid, 1501);
  assert.equal(okRecheck.same_pion_instance_after_recheck, true);

  // Frame 2: launcher=1, Pion=0 (Pion crashed during launcher 1s backoff) -> MUST FAIL
  const frame2NoPion = {
    at: "2026-12-28T23:00:00.500Z",
    processes: readySnap.processes.filter((p) => p.pid !== 1501),
  };
  const crashRecheck = evaluatePhaseARecheck({
    readySnapshot: readySnap,
    recheckSnapshot: frame2NoPion,
    readyStationJson: sj,
    recheckStationJson: sj,
    launcherPid: 1500,
    launcherPath: LAUNCHER_PATH,
    pionBinaryPath: PION_PATH,
    caseInsensitive: true,
  });
  assert.equal(crashRecheck.ok, false);
  assert.equal(crashRecheck.same_pion_instance_after_recheck, false);

  // Frame 2: Pion restarted with different PID -> MUST FAIL
  const frame2RestartedPion = {
    at: "2026-12-28T23:00:00.500Z",
    processes: readySnap.processes.map((p) =>
      p.pid === 1501 ? { ...p, pid: 1509, creationDate: "2026-12-28T23:00:00.400Z" } : p,
    ),
  };
  const restartedRecheck = evaluatePhaseARecheck({
    readySnapshot: readySnap,
    recheckSnapshot: frame2RestartedPion,
    readyStationJson: sj,
    recheckStationJson: sj,
    launcherPid: 1500,
    launcherPath: LAUNCHER_PATH,
    pionBinaryPath: PION_PATH,
    caseInsensitive: true,
  });
  assert.equal(restartedRecheck.ok, false);
  assert.equal(restartedRecheck.same_pion_instance_after_recheck, false);

  // Only Pion --version probe (not `run`) -> MUST FAIL
  const versionOnlySnap = {
    ...readySnap,
    processes: readySnap.processes.map((p) =>
      p.pid === 1501 ? { ...p, commandLine: `"${PION_PATH}" --version` } : p,
    ),
  };
  assert.equal(
    evaluatePhaseARecheck({
      readySnapshot: versionOnlySnap,
      recheckSnapshot: versionOnlySnap,
      readyStationJson: sj,
      recheckStationJson: sj,
      launcherPid: 1500,
      launcherPath: LAUNCHER_PATH,
      pionBinaryPath: PION_PATH,
      caseInsensitive: true,
    }).ok,
    false,
  );

  // CIM-degraded recheck frame (ppid=0, parentPidKnown=false) -> MUST FAIL
  const degradedRecheck = evaluatePhaseARecheck({
    readySnapshot: readySnap,
    recheckSnapshot: {
      at: "2026-12-28T23:00:00.500Z",
      processes: readySnap.processes.map((p) => ({ ...p, ppid: 0, parentPidKnown: false })),
    },
    readyStationJson: sj,
    recheckStationJson: sj,
    launcherPid: 1500,
    launcherPath: LAUNCHER_PATH,
    pionBinaryPath: PION_PATH,
    caseInsensitive: true,
  });
  assert.equal(degradedRecheck.ok, false);
  assert.equal(degradedRecheck.degraded_snapshot, true);

  // Missing creationDate on ready frame only, recheck frame only, or BOTH frames -> MUST FAIL
  const stripCreated = (snap) => ({
    ...snap,
    processes: snap.processes.map((p) => (p.pid === 1501 ? { ...p, creationDate: "" } : p)),
  });
  const recheckHealthy = { ...readySnap, at: "2026-12-28T23:00:00.500Z" };
  for (const [label, rSnap, cSnap] of [
    ["ready missing creationDate", stripCreated(readySnap), recheckHealthy],
    ["recheck missing creationDate", readySnap, stripCreated(recheckHealthy)],
    ["both missing creationDate", stripCreated(readySnap), stripCreated(recheckHealthy)],
  ]) {
    const res = evaluatePhaseARecheck({
      readySnapshot: rSnap,
      recheckSnapshot: cSnap,
      readyStationJson: sj,
      recheckStationJson: sj,
      launcherPid: 1500,
      launcherPath: LAUNCHER_PATH,
      pionBinaryPath: PION_PATH,
      caseInsensitive: true,
    });
    assert.equal(res.ok, false, label);
    assert.equal(res.same_pion_instance_after_recheck, false, label);
    assert.match(res.reason, /creationDate/i, label);
  }

  // Prior degraded sync poll followed by healthy ready & recheck frames -> MUST FAIL (never swallowed)
  const priorDegradedRecheck = evaluatePhaseARecheck({
    readySnapshot: readySnap,
    recheckSnapshot: recheckHealthy,
    readyStationJson: sj,
    recheckStationJson: sj,
    launcherPid: 1500,
    launcherPath: LAUNCHER_PATH,
    pionBinaryPath: PION_PATH,
    priorSyncDegradedCount: 1,
    caseInsensitive: true,
  });
  assert.equal(priorDegradedRecheck.ok, false);
  assert.equal(priorDegradedRecheck.degraded_snapshot, true);
  assert.equal(priorDegradedRecheck.degraded_snapshot_count, 1);

  const extraDegradedProof = analyzeProcessSnapshots(
    [readySnap, recheckHealthy],
    {
      launcherPath: LAUNCHER_PATH,
      pionBinaryPath: PION_PATH,
      unpackedDir: UNPACKED_DIR,
      spawnedStations: [{ profile: "phase_a_idle", pid: 1500 }],
      postExitSnapshot: {
        at: "2026-12-28T23:00:01.000Z",
        processes: [{ pid: 1000, ppid: 500, name: "node.exe", executablePath: HOST_NODE_PATH, commandLine: "node verify.mjs" }],
      },
      monitorReady: true,
      monitorErrors: [],
      extraDegradedSnapshotCount: 1,
      caseInsensitive: true,
    },
  );
  assert.equal(extraDegradedProof.degraded_snapshot_count, 1);
  assert.equal(assertPhaseAPureStartup({ ...makeCleanPhaseA(), process_proof: extraDegradedProof }).ok, false);

  // assertPhaseAPureStartup rejects missing/mismatched same_pion_instance_after_recheck
  const cleanA = makeCleanPhaseA();
  assert.equal(assertPhaseAPureStartup({ ...cleanA, same_pion_instance_after_recheck: false }).ok, false);
  assert.equal(assertPhaseAPureStartup({ ...cleanA, recheck_pion_pid: 1599 }).ok, false);
  assert.equal(assertPhaseAPureStartup({ ...cleanA, station_json_consistent: false }).ok, false);
  assert.equal(isPionRunCommandLine(`"${PION_PATH}" run --launcher-pipe p`), true);
  assert.equal(isPionRunCommandLine(`"${PION_PATH}" --version`), false);
});

test("v4 runPhaseAPureStartup accumulates sync poll degraded frame even when later polls recover", async () => {
  if (process.platform === "win32") return;
  const tmp = mkdtempSync(join(tmpdir(), "comma-phasea-sync-deg-"));
  try {
    const stationRoot = join(tmp, "unpacked", "resources", "native", "station");
    const launcherDir = join(stationRoot, "mesh", "target", "release");
    const pionDir = join(stationRoot, "station");
    mkdirSync(launcherDir, { recursive: true });
    mkdirSync(pionDir, { recursive: true });
    const fakeLauncher = join(launcherDir, "comma-station");
    const fakePion = join(pionDir, "comma-station-pion");
    writeFileSync(
      fakePion,
      `#!${process.execPath}\nconsole.log("comma-station-pion 0.1.0 roles:workstation commands:run,status");\n`,
      "utf8",
    );
    writeFileSync(
      fakeLauncher,
      `#!${process.execPath}
const fs = require("node:fs");
const path = require("node:path");
const idx = process.argv.indexOf("--data");
const dataDir = process.argv[idx + 1];
fs.mkdirSync(path.join(dataDir, "run"), { recursive: true });
fs.writeFileSync(path.join(dataDir, "run", "station.json"), JSON.stringify({ pid: process.pid, startedAt: Date.now(), version: "0.1.0" }));
setInterval(() => {}, 1000);
`,
      "utf8",
    );
    chmodSync(fakePion, 0o755);
    chmodSync(fakeLauncher, 0o755);

    const layout = {
      launcher_path: fakeLauncher,
      pion_binary_path: fakePion,
      station_app_dir: stationRoot,
      packaged_node_path: join(stationRoot, "node", "node"),
      packaged_main_js_path: join(stationRoot, "station", "main.js"),
    };

    let launcherPidObserved = 0;
    let pollIdx = 0;
    const fakeMonitorFactory = () => ({
      ready: Promise.resolve({ pollMs: 100, initialProcessCount: 2 }),
      async stop() {
        const lid = launcherPidObserved || 99999;
        const nowIso = "2026-12-28T23:00:02.000Z";
        const healthy = {
          at: nowIso,
          processes: [
            { pid: process.pid, ppid: 1, name: "node", executablePath: process.execPath, commandLine: "node test" },
            { pid: lid, ppid: process.pid, name: "comma-station", executablePath: fakeLauncher, commandLine: `${fakeLauncher} run --app ${stationRoot}` },
            { pid: lid + 100000, ppid: lid, name: "comma-station-pion", executablePath: fakePion, commandLine: `${fakePion} run --launcher-pipe p`, creationDate: "2026-12-28T23:00:00.000Z" },
          ],
        };
        return {
          snapshots: [healthy, healthy],
          monitorErrors: [],
          monitorReady: true,
          monitorStoppedAt: nowIso,
          monitorForcedStop: false,
        };
      },
    });

    const takeSnapshot = () => {
      pollIdx += 1;
      const sjPath = join(tmp, "phase-a-data", "run", "station.json");
      if (existsSync(sjPath)) {
        try {
          launcherPidObserved = JSON.parse(readFileSync(sjPath, "utf8")).pid;
        } catch {}
      }
      const lid = launcherPidObserved || 99999;
      const nowIso = "2026-12-28T23:00:01.000Z";
      if (pollIdx === 1) {
        // Sync poll #1: CIM-degraded frame (no parent PID attribution)
        return {
          at: nowIso,
          cim_degraded: true,
          parent_pid_available: false,
          processes: [
            { pid: lid, ppid: 0, parentPidKnown: false, name: "comma-station", executablePath: fakeLauncher, commandLine: "" },
            { pid: lid + 100000, ppid: 0, parentPidKnown: false, name: "comma-station-pion", executablePath: fakePion, commandLine: "" },
          ],
        };
      }
      if (pollIdx <= 3) {
        // Sync poll #2 (ready) and #3 (recheck): recovered healthy frames with identical Pion PID + creationDate
        return {
          at: nowIso,
          processes: [
            { pid: process.pid, ppid: 1, name: "node", executablePath: process.execPath, commandLine: "node test" },
            { pid: lid, ppid: process.pid, name: "comma-station", executablePath: fakeLauncher, commandLine: `${fakeLauncher} run --app ${stationRoot}` },
            { pid: lid + 100000, ppid: lid, name: "comma-station-pion", executablePath: fakePion, commandLine: `${fakePion} run --launcher-pipe p`, creationDate: "2026-12-28T23:00:00.000Z" },
          ],
        };
      }
      // Post-exit snapshot: clean
      return {
        at: nowIso,
        processes: [{ pid: process.pid, ppid: 1, name: "node", executablePath: process.execPath, commandLine: "node test" }],
      };
    };

    const { phaseA } = await runPhaseAPureStartup({
      layout,
      unpackedDir: join(tmp, "unpacked"),
      workRoot: tmp,
      childEnv: { ...process.env },
      pollMs: 100,
      timeoutMs: 5000,
      holdMs: 250,
      takeSnapshot,
      monitorFactory: fakeMonitorFactory,
    });
    assert.equal(phaseA.station_json_ready, true);
    assert.equal(typeof phaseA.cold_start_version_ms, "number");
    assert.ok(phaseA.cold_start_version_ms >= 0);
    assert.equal(typeof phaseA.phase_a_ready_ms, "number");
    assert.ok(phaseA.phase_a_ready_ms >= 0);
    assert.equal(phaseA.ok, false);
    assert.equal(phaseA.live_after_recheck, false);
    assert.ok(phaseA.process_proof.degraded_snapshot_count >= 1);
    assert.match(phaseA.errors.join("\n"), /CIM-degraded/);
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
});

test("validateLiveStationJson and assertPhaseAPureStartup reject stale/dead instances and circuit breakers", () => {
  const t0 = 1798500000000;
  assert.equal(
    validateLiveStationJson({ pid: 1500, startedAt: t0 + 100, version: "0.1.0" }, { expectedPid: 1500, launchStartMs: t0, nowMs: t0 + 500 }).ok,
    true,
  );
  assert.equal(
    validateLiveStationJson({ pid: 9999, startedAt: t0 + 100, version: "0.1.0" }, { expectedPid: 1500, launchStartMs: t0, nowMs: t0 + 500 }).ok,
    false,
  );
  assert.equal(
    validateLiveStationJson({ pid: 1500, startedAt: t0 - 60_000, version: "0.1.0" }, { expectedPid: 1500, launchStartMs: t0, nowMs: t0 + 500 }).ok,
    false,
  );
  assert.equal(
    validateLiveStationJson({ pid: 1500, startedAt: t0 + 100, version: "" }, { expectedPid: 1500, launchStartMs: t0, nowMs: t0 + 500 }).ok,
    false,
  );

  const cleanA = makeCleanPhaseA();
  assert.equal(assertPhaseAPureStartup(cleanA).ok, true);
  assert.equal(assertPhaseAPureStartup({ ...cleanA, live_after_recheck: false }).ok, false);
  assert.equal(assertPhaseAPureStartup({ ...cleanA, circuit_breaker_tripped: true }).ok, false);
  assert.equal(assertPhaseAPureStartup({ ...cleanA, station_json_ready: false }).ok, false);
});

test("parseCliArgs, isLauncherRunCommandLine, and isNodeExecutableName handle edge cases", () => {
  const defaults = parseCliArgs([]);
  assert.equal(defaults.feedUrl, DEFAULT_STAGING_FEED_URL);
  assert.equal(defaults.pollMs, 150);
  const custom = parseCliArgs(["--feed-url", "https://example.com/feed.json", "--min-passed", "22", "--keep-tmp"]);
  assert.equal(custom.feedUrl, "https://example.com/feed.json");
  assert.equal(custom.minPassed, 22);
  assert.equal(custom.keepTmp, true);
  assert.throws(() => parseCliArgs(["--min-passed", "abc"]), /non-negative integer/);

  assert.equal(isLauncherRunCommandLine(`"${LAUNCHER_PATH}" run --app "${UNPACKED_DIR}" --port 0`), true);
  assert.equal(isLauncherRunCommandLine(`"${LAUNCHER_PATH}" --version`), false);
  assert.equal(isLauncherRunCommandLine(`"${LAUNCHER_PATH}" run -- --version`), true);
  assert.equal(isLauncherRunCommandLine(""), false);

  assert.equal(isNodeExecutableName("C:\\Program Files\\nodejs\\NODE.EXE"), true);
  assert.equal(isNodeExecutableName("/usr/local/bin/node"), true);
  assert.equal(isNodeExecutableName("C:\\app\\comma-station-pion.exe"), false);
});

test("re-checks known descendant PID when frame 1 had --version or empty commandLine and frame 2 becomes Pion run", () => {
  const cleanPostExit = {
    at: "2026-12-28T23:00:05.000Z",
    processes: [{ pid: 1000, ppid: 500, name: "node.exe", executablePath: HOST_NODE_PATH, commandLine: "node verify.mjs" }],
  };

  for (const [label, frame1Cmd] of [
    ["version_probe_then_run", `"${PION_PATH}" --version`],
    ["empty_cmdline_then_run", ""],
  ]) {
    const proof = analyzeProcessSnapshots(
      [
        {
          at: "2026-12-28T23:00:00.000Z",
          processes: [
            { pid: 1000, ppid: 500, name: "node.exe", executablePath: HOST_NODE_PATH, commandLine: "node run.ts" },
            { pid: 2001, ppid: 1000, name: "comma-station.exe", executablePath: LAUNCHER_PATH, commandLine: `"${LAUNCHER_PATH}" run --app "${UNPACKED_DIR}"` },
            { pid: 3100, ppid: 2001, name: "comma-station-pion.exe", executablePath: PION_PATH, commandLine: frame1Cmd },
          ],
        },
        {
          at: "2026-12-28T23:00:00.200Z",
          processes: [
            { pid: 1000, ppid: 500, name: "node.exe", executablePath: HOST_NODE_PATH, commandLine: "node run.ts" },
            { pid: 2001, ppid: 1000, name: "comma-station.exe", executablePath: LAUNCHER_PATH, commandLine: `"${LAUNCHER_PATH}" run --app "${UNPACKED_DIR}"` },
            { pid: 3100, ppid: 2001, name: "comma-station-pion.exe", executablePath: PION_PATH, commandLine: `"${PION_PATH}" run --launcher-pipe p` },
          ],
        },
      ],
      {
        launcherPath: LAUNCHER_PATH,
        pionBinaryPath: PION_PATH,
        packagedNodePath: PACKAGED_NODE_PATH,
        packagedMainJsPath: PACKAGED_MAIN_JS_PATH,
        unpackedDir: UNPACKED_DIR,
        spawnedStations: [{ profile: "workload", pid: 2001 }],
        postExitSnapshot: cleanPostExit,
        allowBlackboxProcessStart: false,
        hostNodePath: HOST_NODE_PATH,
        caseInsensitive: true,
      },
    );

    assert.deepEqual(proof.pion_child_pids_seen, [3100], label);
    assert.deepEqual(proof.pion_children_by_launcher["2001"], [3100], label);
    assert.deepEqual(proof.launcher_evidence.find((e) => e.pid === 2001).observed_pion_child_pids, [3100], label);
  }
});

test("re-attributes reused descendant PID across launchers to the current parent launcher", () => {
  const cleanPostExit = {
    at: "2026-12-28T23:00:05.000Z",
    processes: [{ pid: 1000, ppid: 500, name: "node.exe", executablePath: HOST_NODE_PATH, commandLine: "node verify.mjs" }],
  };

  const proof = analyzeProcessSnapshots(
    [
      {
        at: "2026-12-28T23:00:00.000Z",
        processes: [
          { pid: 1000, ppid: 500, name: "node.exe", executablePath: HOST_NODE_PATH, commandLine: "node run.ts" },
          { pid: 2001, ppid: 1000, name: "comma-station.exe", executablePath: LAUNCHER_PATH, commandLine: `"${LAUNCHER_PATH}" run --app "${UNPACKED_DIR}"` },
          { pid: 2002, ppid: 1000, name: "comma-station.exe", executablePath: LAUNCHER_PATH, commandLine: `"${LAUNCHER_PATH}" run --app "${UNPACKED_DIR}"` },
          // Frame 1: PID 3200 is a short-lived --version probe under launcher A (2001)
          { pid: 3200, ppid: 2001, name: "comma-station-pion.exe", executablePath: PION_PATH, commandLine: `"${PION_PATH}" --version` },
        ],
      },
      {
        at: "2026-12-28T23:00:00.200Z",
        processes: [
          { pid: 1000, ppid: 500, name: "node.exe", executablePath: HOST_NODE_PATH, commandLine: "node run.ts" },
          { pid: 2001, ppid: 1000, name: "comma-station.exe", executablePath: LAUNCHER_PATH, commandLine: `"${LAUNCHER_PATH}" run --app "${UNPACKED_DIR}"` },
          { pid: 2002, ppid: 1000, name: "comma-station.exe", executablePath: LAUNCHER_PATH, commandLine: `"${LAUNCHER_PATH}" run --app "${UNPACKED_DIR}"` },
          // Frame 2: PID 3200 is reused as the real Pion `run` child under launcher B (2002)
          { pid: 3200, ppid: 2002, name: "comma-station-pion.exe", executablePath: PION_PATH, commandLine: `"${PION_PATH}" run --launcher-pipe p2` },
        ],
      },
    ],
    {
      launcherPath: LAUNCHER_PATH,
      pionBinaryPath: PION_PATH,
      packagedNodePath: PACKAGED_NODE_PATH,
      packagedMainJsPath: PACKAGED_MAIN_JS_PATH,
      unpackedDir: UNPACKED_DIR,
      spawnedStations: [
        { profile: "desktop_instance", pid: 2001 },
        { profile: "workload", pid: 2002 },
      ],
      postExitSnapshot: cleanPostExit,
      allowBlackboxProcessStart: false,
      hostNodePath: HOST_NODE_PATH,
      caseInsensitive: true,
    },
  );

  assert.deepEqual(proof.pion_child_pids_seen, [3200]);
  assert.equal(proof.pion_children_by_launcher["2001"], undefined);
  assert.deepEqual(proof.pion_children_by_launcher["2002"], [3200]);
  assert.deepEqual(proof.launcher_evidence.find((e) => e.pid === 2001).observed_pion_child_pids, []);
  assert.deepEqual(proof.launcher_evidence.find((e) => e.pid === 2002).observed_pion_child_pids, [3200]);
});

test("installed echo responds to multiple lines without Node", () => {
  const { command, args } = resolveNonNodeEchoCommand();
  assert.doesNotMatch(command, /(?:^|[\\/])node(?:\.exe)?$/i);
  const child = spawnSync(command, args, { input: "one\ntwo\n", encoding: "utf8" });
  assert.equal(child.status, 0);
  assert.equal(child.stdout.replaceAll("\r", ""), "ready-line\necho:one\necho:two\n");
});

test("Phase C requires a station signature for the loopback origin", () => {
  const { privateKey, publicKey } = generateKeyPairSync("ed25519");
  const station = Buffer.from(publicKey.export({ format: "jwk" }).x, "base64url").toString("hex");
  const origin = "https://cloud.example";
  const message = Buffer.from(`stillfail-station-enroll-v1:${origin}:smoke:${station}`);
  const body = { station, token: "smoke", signature: sign(null, message, privateKey).toString("hex") };
  verifyEnrollment(body, origin, station);
  assert.throws(() => verifyEnrollment(body, origin + "5", station), /Invalid enrollment/);
});

test("Phase C checks both the client result and sandbox globals", () => {
  checkCodeAct('{"ok":true,"result":42}');
  assert.throws(() => checkCodeAct('{"ok":false,"result":42}'));
  checkCodeAct('{"type":"done","ok":true,"result":["undefined","undefined",42]}', true);
  assert.throws(() => checkCodeAct('{"type":"done","ok":true,"result":["object","undefined",42]}', true));
});

test("parseCliArgs and assertExpectedCommit validate --mode and --expected-commit", () => {
  const def = parseCliArgs([]);
  assert.equal(def.mode, "strict");
  assert.equal(def.expectedCommit, "");

  const modeDefault = parseCliArgs(["--mode", "default", "--expected-commit", "ABCDEF1234567"]);
  assert.equal(modeDefault.mode, "default");
  assert.equal(modeDefault.expectedCommit, "abcdef1234567");

  const modePure = parseCliArgs(["--mode=pure", "--expected-commit=8ab84bd9130b8ac2deca57dfa92351525dc6e459"]);
  assert.equal(modePure.mode, "pure");
  assert.equal(modePure.expectedCommit, "8ab84bd9130b8ac2deca57dfa92351525dc6e459");

  assert.throws(() => parseCliArgs(["--mode", "bogus"]), /--mode must be one of/);
  assert.throws(() => parseCliArgs(["--expected-commit="]), /non-empty value/);
  assert.throws(() => parseCliArgs(["--expected-commit", "   "]), /requires a value/);
  assert.throws(() => parseCliArgs(["--expected-commit", "123"]), /7\.\.40 hex/);
  assert.throws(() => parseCliArgs(["--expected-commit", "not-a-hex-sha"]), /7\.\.40 hex/);

  const fullCommit = "8ab84bd9130b8ac2deca57dfa92351525dc6e459";
  assert.equal(assertExpectedCommit(fullCommit, "").verified, false);
  assert.equal(assertExpectedCommit(fullCommit, fullCommit).verified, true);
  assert.equal(assertExpectedCommit(fullCommit, "8ab84bd9").verified, true);
  assert.throws(() => assertExpectedCommit(fullCommit, "deadbeef"), /commit mismatch/);
});

test("buildSmokeChildEnv enforces strict, default, and pure engine environment contracts", () => {
  const baseEnv = {
    PATH: "/usr/bin",
    COMMA_STATION_ENGINE: "node",
    COMMA_STATION_ENGINE_STRICT: "1",
    COMMA_STATION_PION: "/override/pion",
    COMMA_STATION_NODE: "/override/node",
    COMMA_DESKTOP_CHANNEL: "prod",
  };
  const layout = {
    build: { channel: "staging" },
    packaged_runner_path: "/pkg/station/comma-runner.exe",
  };

  const strictRes = buildSmokeChildEnv({ mode: "strict", baseEnv, layout });
  assert.equal(strictRes.childEnv.COMMA_STATION_ENGINE, "pion");
  assert.equal(strictRes.childEnv.COMMA_STATION_ENGINE_STRICT, "1");
  assert.equal(strictRes.childEnv.COMMA_STATION_PION, undefined);
  assert.equal(strictRes.childEnv.COMMA_STATION_NODE, undefined);
  assert.equal(strictRes.childEnv.COMMA_STATION_RUNNER, layout.packaged_runner_path);

  const defaultRes = buildSmokeChildEnv({ mode: "default", baseEnv, layout });
  assert.equal(defaultRes.childEnv.COMMA_STATION_ENGINE, undefined);
  assert.equal(defaultRes.childEnv.COMMA_STATION_ENGINE_STRICT, undefined);
  assert.equal(defaultRes.childEnv.COMMA_DESKTOP_CHANNEL, "staging");
  assert.equal(defaultRes.childEnv.COMMA_STATION_PION, undefined);
  assert.equal(defaultRes.childEnv.COMMA_STATION_NODE, undefined);

  const pureRes = buildSmokeChildEnv({ mode: "pure", baseEnv, layout });
  assert.equal(pureRes.childEnv.COMMA_STATION_ENGINE, undefined);
  assert.equal(pureRes.childEnv.COMMA_STATION_ENGINE_STRICT, undefined);
  assert.equal(pureRes.childEnv.COMMA_DESKTOP_CHANNEL, undefined);
  assert.equal(pureRes.childEnv.COMMA_STATION_PION, undefined);
  assert.equal(pureRes.childEnv.COMMA_STATION_NODE, undefined);

  // Mixed-case Windows environment keys must be scrubbed case-insensitively.
  const mixedCaseBase = {
    Path: "C:\\Windows\\System32",
    Comma_Station_Engine: "pion",
    COMMA_station_ENGINE_strict: "1",
    Comma_Station_Pion: "C:\\bad\\pion.exe",
    comma_station_node: "C:\\bad\\node.exe",
    Comma_Desktop_Channel: "prod",
  };
  const mixedDefault = buildSmokeChildEnv({ mode: "default", baseEnv: mixedCaseBase, layout });
  for (const k of Object.keys(mixedDefault.childEnv)) {
    const lower = k.toLowerCase();
    assert.notEqual(lower, "comma_station_engine");
    assert.notEqual(lower, "comma_station_engine_strict");
    assert.notEqual(lower, "comma_station_pion");
    assert.notEqual(lower, "comma_station_node");
  }
  assert.equal(mixedDefault.childEnv.Comma_Desktop_Channel, undefined);
  assert.equal(mixedDefault.childEnv.COMMA_DESKTOP_CHANNEL, "staging");

  const mixedPure = buildSmokeChildEnv({ mode: "pure", baseEnv: mixedCaseBase, layout });
  for (const k of Object.keys(mixedPure.childEnv)) {
    assert.equal(
      ["comma_station_engine", "comma_station_engine_strict", "comma_station_pion", "comma_station_node", "comma_desktop_channel"].includes(
        k.toLowerCase(),
      ),
      false,
    );
  }
});

test("assertPurePionPackageLayout rejects any of the 5 legacy Node artifacts and passes when all are absent", () => {
  const dir = mkdtempSync(join(tmpdir(), "pure-pion-layout-"));
  try {
    const stationDir = join(dir, "station-app");
    mkdirSync(join(stationDir, "node"), { recursive: true });
    mkdirSync(join(stationDir, "station", "read"), { recursive: true });

    const clean = assertPurePionPackageLayout(stationDir, { platform: "win32" });
    assert.equal(clean.ok, true);
    assert.deepEqual(clean.present_legacy_files, []);
    assert.deepEqual(clean.checked_legacy_files, [...LEGACY_NODE_ARTIFACT_PATHS_WIN32]);

    for (const rel of LEGACY_NODE_ARTIFACT_PATHS_WIN32) {
      const target = join(stationDir, ...rel.split("/"));
      writeFileSync(target, "legacy-payload", "utf8");
      const check = assertPurePionPackageLayout(stationDir, { platform: "win32" });
      assert.equal(check.ok, false, `expected ${rel} to fail pure layout check`);
      assert.deepEqual(check.present_legacy_files, [rel]);
      rmSync(target, { force: true });
    }

    // Path-drifted legacy artifact inside station/ or node/ must also fail closed.
    const driftedDir = join(stationDir, "station", "drifted");
    mkdirSync(driftedDir, { recursive: true });
    const driftedMain = join(driftedDir, "main.js");
    writeFileSync(driftedMain, "console.log('drifted');", "utf8");
    const driftedCheck = assertPurePionPackageLayout(stationDir, { platform: "win32" });
    assert.equal(driftedCheck.ok, false);
    assert.deepEqual(driftedCheck.present_legacy_files, ["station/drifted/main.js"]);
    rmSync(driftedMain, { force: true });
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("verifyStagingArtifactSha256Sums handles LF, CRLF, binary * prefix, and rejects missing/duplicate/mismatch/traversal", () => {
  const dir = mkdtempSync(join(tmpdir(), "staging-sha256sums-"));
  try {
    const unifiedDir = join(dir, "unified");
    const releaseDir = join(dir, "release");
    mkdirSync(unifiedDir, { recursive: true });
    mkdirSync(releaseDir, { recursive: true });
    const zipName = "Comma-Staging-1234-x64-win.zip";
    const zipPath = join(unifiedDir, zipName);
    const nupkgPath = join(releaseDir, "surf.comma.desktop.staging-2.0.0-pion.1234-staging-full.nupkg");
    writeFileSync(zipPath, "fake-unified-zip-bytes", "utf8");
    writeFileSync(nupkgPath, "fake-nupkg-bytes", "utf8");
    const zipSha = sha256File(zipPath);
    const nupkgSha = sha256File(nupkgPath);

    // 1. Standard LF
    writeFileSync(
      join(dir, "SHA256SUMS"),
      `${nupkgSha}  release/surf.comma.desktop.staging-2.0.0-pion.1234-staging-full.nupkg\n${zipSha}  unified/${zipName}\n`,
      "utf8",
    );
    const okLf = verifyStagingArtifactSha256Sums(dir);
    assert.equal(okLf.packagePath, zipPath);
    assert.equal(okLf.zipRel, `unified/${zipName}`);
    assert.equal(okLf.expectedSha256, zipSha);
    assert.equal(okLf.verifiedCount, 2);

    // 2. CRLF + binary '*' prefix
    writeFileSync(
      join(dir, "SHA256SUMS"),
      `${nupkgSha.toUpperCase()} *release/surf.comma.desktop.staging-2.0.0-pion.1234-staging-full.nupkg\r\n${zipSha.toUpperCase()} *unified/${zipName}\r\n`,
      "utf8",
    );
    const okCrlf = verifyStagingArtifactSha256Sums(dir);
    assert.equal(okCrlf.expectedSha256, zipSha);

    // 3. Missing unified zip line
    writeFileSync(
      join(dir, "SHA256SUMS"),
      `${nupkgSha}  release/surf.comma.desktop.staging-2.0.0-pion.1234-staging-full.nupkg\n`,
      "utf8",
    );
    assert.throws(() => verifyStagingArtifactSha256Sums(dir), /expected exactly 1 SHA256SUMS entry/);

    // 4. Duplicate unified zip line (exact + Windows case-insensitive)
    writeFileSync(
      join(dir, "SHA256SUMS"),
      `${zipSha}  unified/${zipName}\n${zipSha} *unified/${zipName}\n`,
      "utf8",
    );
    assert.throws(() => verifyStagingArtifactSha256Sums(dir), /duplicate SHA256SUMS entry/);

    writeFileSync(
      join(dir, "SHA256SUMS"),
      `${zipSha}  unified/${zipName}\n${zipSha}  UNIFIED/${zipName.toUpperCase()}\n`,
      "utf8",
    );
    assert.throws(
      () => verifyStagingArtifactSha256Sums(dir, { platform: "win32" }),
      /duplicate SHA256SUMS entry/,
    );

    // 5. Digest mismatch
    writeFileSync(
      join(dir, "SHA256SUMS"),
      `${"0".repeat(64)}  unified/${zipName}\n`,
      "utf8",
    );
    assert.throws(() => verifyStagingArtifactSha256Sums(dir), /digest mismatch/);

    // 6. Path traversal refused
    writeFileSync(
      join(dir, "SHA256SUMS"),
      `${zipSha}  ../escape.zip\n`,
      "utf8",
    );
    assert.throws(() => verifyStagingArtifactSha256Sums(dir), /unsafe path segment/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("createShadowPurePionArchive strips 5 legacy Node artifacts, repacks valid pure zip, and reports byte savings", () => {
  const dir = mkdtempSync(join(tmpdir(), "shadow-pure-pion-"));
  try {
    const srcZip = join(dir, "Comma-Staging-1234-x64-win.zip");
    const shadowZip = join(dir, "shadow-pure-pion.zip");
    const billPath = join(dir, "bill.json");
    const commit = "8ab84bd9130b8ac2deca57dfa92351525dc6e459";
    // Use high-entropy pseudo-random text so deflate compression reflects real size reduction.
    let seed = 0x12345678;
    const pseudoRandomText = (len) => {
      let s = "";
      for (let i = 0; i < len; i++) {
        seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
        s += String.fromCharCode(33 + (seed % 90));
      }
      return s;
    };
    const fakeNodeBytes = pseudoRandomText(65536);
    const fakeMeshBytes = pseudoRandomText(16384);
    const fakeMainJs = pseudoRandomText(8192);
    const fakeWorkerJs = pseudoRandomText(4096);
    const fakePkgJson = '{"type":"module"}\n';
    const expectedRemovedUncompressed =
      Buffer.byteLength(fakeNodeBytes) +
      Buffer.byteLength(fakeMeshBytes) +
      Buffer.byteLength(fakeMainJs) +
      Buffer.byteLength(fakeWorkerJs) +
      Buffer.byteLength(fakePkgJson);

    makeZip(srcZip, {
      "comma-staging.exe": "app-binary",
      "resources/build.json": JSON.stringify({
        version: "2.0.0-pion.1234",
        versionCode: 1334,
        channel: "staging",
        identity: "inherit",
        buildSha: commit,
      }),
      "resources/native/station/mesh/target/release/comma-station.exe": "launcher-bin",
      "resources/native/station/station/comma-station-pion.exe": "pion-bin",
      "resources/native/station/station/comma-runner.exe": "runner-bin",
      "resources/native/station/node/node.exe": fakeNodeBytes,
      "resources/native/station/station/mesh.node": fakeMeshBytes,
      "resources/native/station/station/main.js": fakeMainJs,
      "resources/native/station/station/read/worker.js": fakeWorkerJs,
      "resources/native/station/station/package.json": fakePkgJson,
    });

    const bill = createShadowPurePionArchive(srcZip, shadowZip, {
      platform: "win32",
      outBillPath: billPath,
      expectedSha256: sha256File(srcZip),
    });

    assert.throws(
      () =>
        createShadowPurePionArchive(srcZip, join(dir, "bad-sha.zip"), {
          platform: "win32",
          expectedSha256: "0".repeat(64),
        }),
      /source archive SHA-256 mismatch/,
    );

    // Drifted legacy artifact in unexpected location must fail closed rather than be silently ignored.
    const driftedSrcZip = join(dir, "drifted-src.zip");
    makeZip(driftedSrcZip, {
      "comma-staging.exe": "app-binary",
      "resources/build.json": JSON.stringify({
        version: "2.0.0-pion.1234",
        versionCode: 1334,
        channel: "staging",
        identity: "inherit",
        buildSha: commit,
      }),
      "resources/native/station/mesh/target/release/comma-station.exe": "launcher-bin",
      "resources/native/station/station/comma-station-pion.exe": "pion-bin",
      "resources/native/station/station/node.exe": "drifted-node",
    });
    assert.throws(
      () => createShadowPurePionArchive(driftedSrcZip, join(dir, "drifted-out.zip"), { platform: "win32" }),
      /still has legacy Node artifacts: station\/node\.exe/,
    );

    assert.equal(bill.pure_layout_verified, true);
    assert.equal(bill.build_commit, commit);
    assert.equal(bill.build_version, "2.0.0-pion.1234");
    assert.equal(bill.removed_count, 5);
    assert.deepEqual(bill.missing_legacy_files, []);
    assert.equal(bill.removed_uncompressed_bytes, expectedRemovedUncompressed);
    assert.ok(bill.original_bytes > bill.pure_bytes);
    assert.equal(bill.saved_bytes, bill.original_bytes - bill.pure_bytes);
    assert.ok(bill.saved_percent > 0);
    assert.equal(bill.shadow_sha256, sha256File(shadowZip));
    assert.equal(JSON.parse(readFileSync(billPath, "utf8")).shadow_sha256, bill.shadow_sha256);

    const unpackedShadow = join(dir, "unpacked-shadow");
    extractArchiveSafely(shadowZip, unpackedShadow);
    const layout = locateInstalledPackageLayout(unpackedShadow, { platform: "win32" });
    assert.equal(layout.build.commit, commit);
    assert.equal(assertPurePionPackageLayout(layout.station_app_dir, { platform: "win32" }).ok, true);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});
