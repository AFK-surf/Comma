import assert from "node:assert/strict";
import { createHash, generateKeyPairSync, sign } from "node:crypto";
import { spawn, spawnSync } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import {
  analyzePosixProcessSnapshots,
  analyzeWinJobSummary,
  resolveNonNodeEchoCommand,
  startWinJobMonitor,
  verifyEnrollment,
  checkCodeAct,
  assertExpectedCommit,
  assertInstalledPionSmoke,
  assertPhaseAPureStartup,
  assertPurePionPackageLayout,
  buildInstalledLauncherStationCmd,
  buildPwshExtractInvocation,
  buildSmokeChildEnv,
  createShadowPurePionArchive,
  DEFAULT_STAGING_FEED_URL,
  downloadAndVerifyPackage,
  extractArchiveSafely,
  extractArchiveWithPwsh,
  fetchFeedAsset,
  isLauncherRunCommandLine,
  isNodeExecutableName,
  isPionRunCommandLine,
  LEGACY_NODE_ARTIFACT_PATHS_WIN32,
  locateInstalledPackageLayout,
  parseCliArgs,
  parseFeedAsset,
  prepareWindowsCoreUpgrade,
  runPhaseAPureStartup,
  sha256File,
  validateLiveStationJson,
  verifyStagingArtifactSha256Sums,
  WIN_JOB_MONITOR_SCRIPT,
} from "./verify-installed-pion-smoke.mjs";
import {
  assertJwtRenewalCausality,
  assertNegativeControlRegistration,
  assertPhase1RenewalEventOrder,
  assertRelayRegistration,
  buildHostMainEnv,
  findBoundUdpAddrs,
  findDescendantNodeProcesses,
  isHostPidAliveOs,
  isNodeProcessRow,
  probeNegativeControlUdpAbsence,
  runCorePionE2e,
  startHostProcessMonitor,
} from "./run-core-pion-e2e.mjs";

const UNPACKED_DIR = "C:\\Temp\\smoke\\unpacked";
const LAUNCHER_PATH = `${UNPACKED_DIR}\\lib\\app\\resources\\native\\station\\mesh\\target\\release\\comma-station.exe`;
const PION_PATH = `${UNPACKED_DIR}\\lib\\app\\resources\\native\\station\\station\\comma-station-pion.exe`;
const PACKAGED_NODE_PATH = `${UNPACKED_DIR}\\lib\\app\\resources\\native\\station\\node\\node.exe`;
const HOST_NODE_PATH = "C:\\hostedtoolcache\\node\\24.22.1\\x64\\node.exe";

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

function makeCleanJobSummary({
  launcherPids = [2001, 2002, 2003, 2004],
  pionPids = [3001, 3002, 3003, 3004],
  parentByPid = null,
  nodeProcesses = [],
  directSpawnCount = 1,
  iocpNewCount = 25,
  totalProcesses = null,
  iocpExitCount = 24,
  activeZeroCount = 1,
  zeroSeenAfterLastNew = true,
  activeProcesses = 0,
  unresolved = [],
  assignErrors = [],
  iocpErrors = [],
  extraPidsByPath = {},
} = {}) {
  const parents =
    parentByPid ??
    Object.fromEntries(pionPids.map((pp, i) => [String(pp), launcherPids[i % launcherPids.length]]));
  const pidsByPath = { [LAUNCHER_PATH]: [...launcherPids], [PION_PATH]: [...pionPids], ...extraPidsByPath };
  const distinctExec = { "comma-station.exe": launcherPids.length, "comma-station-pion.exe": pionPids.length };
  let nodeExeCount = 0;
  for (const np of nodeProcesses) {
    if (np?.image_path && Number.isInteger(np?.pid) && np.pid > 0) {
      pidsByPath[np.image_path] = [...new Set([...(pidsByPath[np.image_path] ?? []), np.pid])];
      const base = (np.image_path.split(/[\\/]/).pop() ?? "").toLowerCase();
      if (base === "node.exe" || base === "node") nodeExeCount += 1;
    }
  }
  if (nodeExeCount > 0) distinctExec["node.exe"] = nodeExeCount;
  const directEvents = nodeProcesses
    .filter((np) => np?.is_direct_spawn === true)
    .map((np) => ({ pid: np.pid, is_direct_spawn: true, label: np.label ?? "", effective_image_path: np.image_path ?? "" }));
  return {
    type: "summary",
    kernel_accounting: {
      total_processes: totalProcesses ?? iocpNewCount,
      active_processes: activeProcesses,
      total_terminated_processes: 0,
    },
    direct_spawn_count: directSpawnCount,
    iocp_new_process_count: iocpNewCount,
    iocp_exit_process_count: iocpExitCount,
    iocp_abnormal_exit_count: 0,
    iocp_active_process_zero_count: activeZeroCount,
    zero_seen_after_last_new: zeroSeenAfterLastNew,
    unresolved_image_pids: unresolved,
    distinct_executables: distinctExec,
    pids_by_path: pidsByPath,
    parent_by_pid: parents,
    node_processes_seen: nodeProcesses,
    assign_errors: assignErrors,
    iocp_errors: iocpErrors,
    events: directEvents,
  };
}

function makeCleanPhaseA() {
  const proof = analyzeWinJobSummary(
    makeCleanJobSummary({ launcherPids: [1500], pionPids: [1501], iocpNewCount: 2, iocpExitCount: 2 }),
    {
      launcherPath: LAUNCHER_PATH,
      pionBinaryPath: PION_PATH,
      packagedNodePath: PACKAGED_NODE_PATH,
      unpackedDir: UNPACKED_DIR,
      spawnedStations: [{ profile: "phase_a_idle", pid: 1500 }],
      allowedDirectNodePid: null,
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

test("pwsh extract invocation passes parameters via env vars (never broken -Command $args) and refuses Zip-Slip", () => {
  const extInv = buildPwshExtractInvocation("/tmp/a.nupkg", "/tmp/out", "pwsh", {});
  assert.equal(extInv.args.length, 4);
  assert.equal(extInv.args[2], "-Command");
  assert.equal(extInv.env.COMMA_SMOKE_ARCHIVE, "/tmp/a.nupkg");
  assert.equal(extInv.env.COMMA_SMOKE_DEST, "/tmp/out");
  assert.equal(extInv.args[3].includes("$args"), false);
  assert.equal(extInv.args[3].includes("$env:COMMA_SMOKE_ARCHIVE"), true);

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

      const evilZip = join(dir, "evil.nupkg");
      makeZip(evilZip, { "lib/app/../../escaped.txt": "nope" });
      assert.throws(() => extractArchiveWithPwsh(evilZip, join(dir, "evil-out"), "pwsh"), /unsafe archive path|extraction failed/);
      assert.equal(existsSync(join(dir, "escaped.txt")), false);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  }
});

test("analyzeWinJobSummary: Phase B allows only the exact direct harness node.exe PID and accepts asymmetric iocp_exit < iocp_new when kernel ActiveProcesses=0 + ACTIVE_PROCESS_ZERO", () => {
  const sb = makeGoodScoreboard();
  // Reproduce Track 6 Run 52992533131 legitimate asymmetry (iocp_exit=24 vs iocp_new=25).
  const summary = makeCleanJobSummary({
    iocpNewCount: 25,
    iocpExitCount: 24,
    activeZeroCount: 1,
    activeProcesses: 0,
    nodeProcesses: [{ pid: 9001, image_path: HOST_NODE_PATH, is_direct_spawn: true, label: "blackbox-harness" }],
  });
  const proof = analyzeWinJobSummary(summary, {
    launcherPath: LAUNCHER_PATH,
    pionBinaryPath: PION_PATH,
    packagedNodePath: PACKAGED_NODE_PATH,
    unpackedDir: UNPACKED_DIR,
    spawnedStations: sb.spawned_stations,
    allowedDirectNodePid: 9001,
    allowedDirectNodeLabel: "blackbox-harness",
  });
  assert.equal(proof.monitor_mode, "win32_job_object");
  assert.equal(proof.kernel_zero_verified, true);
  assert.equal(proof.post_exit_leftover_count, 0);
  assert.equal(proof.packaged_node_count, 0);
  assert.equal(proof.unauthorized_system_node_count, 0);
  assert.equal(proof.system_node_count, 0);
  assert.equal(proof.allowed_harness_node_pid, 9001);
  assert.equal(proof.unresolved_image_pid_count, 0);
  const evalRes = assertInstalledPionSmoke({
    phaseA: makeCleanPhaseA(),
    scoreboard: sb,
    verifyScoreboardExitCode: 0,
    blackboxExitCode: 0,
    launcherPath: LAUNCHER_PATH,
    processProof: proof,
    caseInsensitive: true,
  });
  assert.equal(evalRes.ok, true, evalRes.errors.join("; "));
});

test("analyzeWinJobSummary: strictly rejects packaged node.exe, any descendant node.exe in Phase B, and any node.exe in Phase A/C", () => {
  const sb = makeGoodScoreboard();
  const baseOpts = {
    launcherPath: LAUNCHER_PATH,
    pionBinaryPath: PION_PATH,
    packagedNodePath: PACKAGED_NODE_PATH,
    unpackedDir: UNPACKED_DIR,
    spawnedStations: sb.spawned_stations,
    allowedDirectNodePid: 9001,
    allowedDirectNodeLabel: "blackbox-harness",
  };

  // 1. Packaged node.exe fails even if PID matches allowedDirectNodePid.
  const pkgProof = analyzeWinJobSummary(
    makeCleanJobSummary({
      nodeProcesses: [{ pid: 9001, image_path: PACKAGED_NODE_PATH, is_direct_spawn: true, label: "blackbox-harness" }],
    }),
    baseOpts,
  );
  assert.equal(pkgProof.packaged_node_count, 1);
  assert.equal(pkgProof.allowed_harness_node_pid, null);
  assert.equal(
    assertInstalledPionSmoke({ phaseA: makeCleanPhaseA(), scoreboard: sb, verifyScoreboardExitCode: 0, blackboxExitCode: 0, launcherPath: LAUNCHER_PATH, processProof: pkgProof, caseInsensitive: true }).ok,
    false,
  );

  // 2. Descendant node.exe in Phase B fails even when harness root is allowed.
  const descProof = analyzeWinJobSummary(
    makeCleanJobSummary({
      nodeProcesses: [
        { pid: 9001, image_path: HOST_NODE_PATH, is_direct_spawn: true, label: "blackbox-harness" },
        { pid: 9555, image_path: HOST_NODE_PATH, is_direct_spawn: false, label: "" },
      ],
    }),
    baseOpts,
  );
  assert.equal(descProof.allowed_harness_node_pid, 9001);
  assert.equal(descProof.unauthorized_system_node_count, 1);
  assert.equal(descProof.system_node_count, 1);
  assert.equal(
    assertInstalledPionSmoke({ phaseA: makeCleanPhaseA(), scoreboard: sb, verifyScoreboardExitCode: 0, blackboxExitCode: 0, launcherPath: LAUNCHER_PATH, processProof: descProof, caseInsensitive: true }).ok,
    false,
  );

  // 3. Phase A / C (allowedDirectNodePid = null) rejects ANY node.exe.
  const phaseAProof = analyzeWinJobSummary(
    makeCleanJobSummary({
      launcherPids: [1500],
      pionPids: [1501],
      nodeProcesses: [{ pid: 9001, image_path: HOST_NODE_PATH, is_direct_spawn: true, label: "phase-a" }],
    }),
    { ...baseOpts, spawnedStations: [{ profile: "phase_a_idle", pid: 1500 }], allowedDirectNodePid: null },
  );
  assert.equal(phaseAProof.unauthorized_system_node_count, 1);
  assert.equal(assertPhaseAPureStartup({ ...makeCleanPhaseA(), process_proof: phaseAProof }).ok, false);
});

test("analyzeWinJobSummary: fail-closed on P1-1/P1-2/P1-4 regressions (dropped IOCP NEW, schema mismatch, missing zero_seen_after_last_new, unreported node in pids_by_path, per-launcher PPID attribution, --version launcher spoofing)", () => {
  const sb = makeGoodScoreboard();
  const goodHarness = [{ pid: 9001, image_path: HOST_NODE_PATH, is_direct_spawn: true, label: "blackbox-harness" }];
  const baseOpts = {
    launcherPath: LAUNCHER_PATH,
    pionBinaryPath: PION_PATH,
    packagedNodePath: PACKAGED_NODE_PATH,
    unpackedDir: UNPACKED_DIR,
    spawnedStations: sb.spawned_stations,
    expectedDirectSpawnCount: 1,
    allowedDirectNodePid: 9001,
    allowedDirectNodeLabel: "blackbox-harness",
  };
  const evalProof = (proof, scoreboard = sb) =>
    assertInstalledPionSmoke({
      phaseA: makeCleanPhaseA(),
      scoreboard,
      verifyScoreboardExitCode: 0,
      blackboxExitCode: 0,
      launcherPath: LAUNCHER_PATH,
      processProof: proof,
      caseInsensitive: true,
    });

  // 1. P1-1: IOCP NEW_PROCESS count != kernel TotalProcesses -> fail-closed
  const droppedNew = analyzeWinJobSummary(
    makeCleanJobSummary({ iocpNewCount: 24, totalProcesses: 25, nodeProcesses: goodHarness }),
    baseOpts,
  );
  assert.equal(droppedNew.kernel_zero_verified, false);
  assert.equal(evalProof(droppedNew).ok, false);

  // 2. P1-2: zero_seen_after_last_new === false (even if activeZeroCount >= 1 from earlier) -> fail-closed
  const staleZero = analyzeWinJobSummary(
    makeCleanJobSummary({ activeZeroCount: 2, zeroSeenAfterLastNew: false, nodeProcesses: goodHarness }),
    baseOpts,
  );
  assert.equal(staleZero.kernel_zero_verified, false);
  assert.equal(evalProof(staleZero).ok, false);

  // 3. P1-2: Phase B with 0 node_processes_seen (harness omitted) -> fail-closed
  const missingHarness = analyzeWinJobSummary(makeCleanJobSummary({ nodeProcesses: [] }), baseOpts);
  assert.equal(evalProof(missingHarness).ok, false);

  // 4. P1-2: node.exe present in pids_by_path but omitted from node_processes_seen -> fail-closed
  const omittedNode = analyzeWinJobSummary(
    makeCleanJobSummary({ nodeProcesses: goodHarness, extraPidsByPath: { [HOST_NODE_PATH]: [9001, 9999] } }),
    baseOpts,
  );
  assert.equal(evalProof(omittedNode).ok, false);

  // 5. P1-2: direct_spawn_count mismatch -> fail-closed
  const badDirectCount = analyzeWinJobSummary(
    makeCleanJobSummary({ directSpawnCount: 2, nodeProcesses: goodHarness }),
    baseOpts,
  );
  assert.equal(evalProof(badDirectCount).ok, false);

  // 6. P1-2: missing required schema fields -> fail-closed
  const badSchema = makeCleanJobSummary({ nodeProcesses: goodHarness });
  delete badSchema.unresolved_image_pids;
  assert.equal(evalProof(analyzeWinJobSummary(badSchema, baseOpts)).ok, false);

  // 7. P1-4: per-launcher PPID attribution rejects a launcher that spawned 0 Pion children (even when other launchers spawned Pion)
  const orphanLauncherProof = analyzeWinJobSummary(
    makeCleanJobSummary({
      nodeProcesses: goodHarness,
      parentByPid: { "3001": 2001, "3002": 2002, "3003": 2003, "3004": 2001 },
    }),
    baseOpts,
  );
  assert.deepEqual(orphanLauncherProof.launcher_evidence.find((e) => e.pid === 2004).observed_pion_child_pids, []);
  assert.deepEqual(orphanLauncherProof.launcher_evidence.find((e) => e.pid === 2001).observed_pion_child_pids, [3001, 3004]);
  assert.equal(evalProof(orphanLauncherProof).ok, false);

  // 8. P1-4: --version launcher command in scoreboard.spawned_stations is rejected as non-run
  const spoofedSb = makeGoodScoreboard([
    ...sb.spawned_stations.slice(0, 3),
    { profile: "auth_rejected", pid: 2004, command: `${LAUNCHER_PATH} --version` },
  ]);
  const spoofedProof = analyzeWinJobSummary(makeCleanJobSummary({ nodeProcesses: goodHarness }), {
    ...baseOpts,
    spawnedStations: spoofedSb.spawned_stations,
  });
  assert.equal(spoofedProof.launcher_evidence.find((e) => e.pid === 2004).observed_run, false);
  assert.equal(evalProof(spoofedProof, spoofedSb).ok, false);

  // 9. unresolved_image_pids, ActiveProcesses > 0, IOCP errors, null summary -> fail-closed
  assert.equal(evalProof(analyzeWinJobSummary(makeCleanJobSummary({ unresolved: [{ pid: 7777 }], nodeProcesses: goodHarness }), baseOpts)).ok, false);
  assert.equal(evalProof(analyzeWinJobSummary(makeCleanJobSummary({ activeProcesses: 1, nodeProcesses: goodHarness }), baseOpts)).ok, false);
  assert.equal(evalProof(analyzeWinJobSummary(makeCleanJobSummary({ iocpErrors: ["GetQueuedCompletionStatus failed"], nodeProcesses: goodHarness }), baseOpts)).ok, false);
  assert.equal(evalProof(analyzeWinJobSummary(null, { ...baseOpts, monitorReady: false })).ok, false);

  // 10. R3 P1-3/P1-4: requireHarnessNode with null PID, non-array pids_by_path value, path contradiction, and totalProcesses < expectedDirectSpawnCount -> fail-closed
  assert.equal(
    evalProof(analyzeWinJobSummary(makeCleanJobSummary({ nodeProcesses: [] }), { ...baseOpts, requireHarnessNode: true, allowedDirectNodePid: null })).ok,
    false,
  );
  const badPathMap = makeCleanJobSummary({ nodeProcesses: goodHarness });
  badPathMap.pids_by_path[HOST_NODE_PATH] = "not-an-array";
  assert.equal(evalProof(analyzeWinJobSummary(badPathMap, baseOpts)).ok, false);
  const contradictPath = makeCleanJobSummary({ nodeProcesses: goodHarness });
  contradictPath.pids_by_path[HOST_NODE_PATH] = [9002];
  assert.equal(evalProof(analyzeWinJobSummary(contradictPath, baseOpts)).ok, false);
  const lowTotal = analyzeWinJobSummary(
    makeCleanJobSummary({ directSpawnCount: 5, iocpNewCount: 3, totalProcesses: 3, nodeProcesses: goodHarness }),
    { ...baseOpts, expectedDirectSpawnCount: 5 },
  );
  assert.equal(evalProof(lowTotal).ok, false);

  // 11. R4 P1-2: empty events for direct spawns, distinct_executables node mismatch, and non-node basename (x.exe) spoofing -> fail-closed
  const emptyEvents = makeCleanJobSummary({ nodeProcesses: goodHarness });
  emptyEvents.events = [];
  assert.equal(evalProof(analyzeWinJobSummary(emptyEvents, { ...baseOpts, expectedDirectPids: [9001] })).ok, false);
  const badDistinct = makeCleanJobSummary({ nodeProcesses: goodHarness });
  badDistinct.distinct_executables["node.exe"] = 2;
  assert.equal(evalProof(analyzeWinJobSummary(badDistinct, baseOpts)).ok, false);
  const spoofExe = makeCleanJobSummary({
    nodeProcesses: [{ pid: 9001, image_path: "C:\\tools\\x.exe", is_direct_spawn: true, label: "blackbox-harness" }],
  });
  assert.equal(evalProof(analyzeWinJobSummary(spoofExe, { ...baseOpts, requireHarnessNode: true })).ok, false);
});

test("runPhaseAPureStartup with injected Job Object monitor includes --version in Job, verifies launcher+Pion at recheck, and fails on launcher exit or ActiveProcesses<2", async () => {
  const dir = mkdtempSync(join(tmpdir(), "phase-a-job-mock-"));
  try {
    const fakePion = join(dir, "comma-station-pion");
    writeFileSync(fakePion, "#!/bin/sh\necho 'comma-station-pion 0.1.0 roles:host commands:run,status'\n", { mode: 0o755 });
    const fakeLauncher = join(dir, "comma-station");
    writeFileSync(fakeLauncher, "#!/bin/sh\nexit 0\n", { mode: 0o755 });
    const layout = {
      launcher_path: fakeLauncher,
      pion_binary_path: fakePion,
      packaged_node_path: join(dir, "node", "node.exe"),
      packaged_main_js_path: join(dir, "station", "main.js"),
      station_app_dir: dir,
    };

    const runScenario = async ({
      recheckPionTs = 10.5,
      recheckLauncherLive = true,
      recheckLauncherHandleLive = true,
      recheckActiveProcesses = 2,
      unresolved = [],
    } = {}) => {
      const workRoot = mkdtempSync(join(dir, "run-"));
      let snapCalls = 0;
      const spawnedLabels = [];
      const factory = () => ({
        ready: Promise.resolve({ pid: 500 }),
        async spawn(req) {
          spawnedLabels.push(req.label);
          if (req.capture && req.label === "phase-a-version") {
            return {
              type: "run_result",
              pid: 1499,
              exit_code: 0,
              stdout: "comma-station-pion 0.1.0 roles:host commands:run,status\n",
              stderr: "",
            };
          }
          const dataIdx = req.args.indexOf("--data");
          const dataDir = req.args[dataIdx + 1];
          mkdirSync(join(dataDir, "run"), { recursive: true });
          writeFileSync(
            join(dataDir, "run", "station.json"),
            JSON.stringify({ pid: 1500, startedAt: 1798500000000, version: "0.1.0" }),
          );
          return { type: "spawned", pid: 1500 };
        },
        async liveSnapshot() {
          snapCalls += 1;
          const isRecheck = snapCalls >= 2;
          const live = [];
          if (!isRecheck || recheckLauncherLive) {
            live.push({ pid: 1500, ppid: 500, ts_ms: 1.0, image_path: fakeLauncher });
          }
          live.push({ pid: 1501, ppid: 1500, ts_ms: isRecheck ? recheckPionTs : 10.5, image_path: fakePion });
          return {
            type: "live_snapshot",
            live_processes: live,
            live_direct_pids: !isRecheck || recheckLauncherHandleLive ? [1500] : [],
            kernel_accounting: {
              total_processes: 3,
              active_processes: isRecheck ? recheckActiveProcesses : 2,
              total_terminated_processes: 0,
            },
            errors: [],
          };
        },
        async terminate(pid) {
          return { type: "terminated", pid, exit_code: 0 };
        },
        async finish() {
          return {
            monitorReady: true,
            monitorErrors: [],
            summary: {
              type: "summary",
              kernel_accounting: { total_processes: 3, active_processes: 0, total_terminated_processes: 0 },
              direct_spawn_count: 2,
              iocp_new_process_count: 3,
              iocp_exit_process_count: 3,
              iocp_abnormal_exit_count: 0,
              iocp_active_process_zero_count: 2,
              zero_seen_after_last_new: true,
              unresolved_image_pids: unresolved,
              distinct_executables: {},
              pids_by_path: { [fakeLauncher]: [1500], [fakePion]: [1499, 1501] },
              parent_by_pid: { "1499": 500, "1500": 500, "1501": 1500 },
              node_processes_seen: [],
              assign_errors: [],
              iocp_errors: [],
              events: [
                { pid: 1499, ppid: 500, ts_ms: 0.5, is_direct_spawn: true, label: "phase-a-version", effective_image_path: fakePion },
                { pid: 1500, ppid: 500, ts_ms: 1.0, is_direct_spawn: true, label: "phase-a-launcher", effective_image_path: fakeLauncher },
              ],
            },
          };
        },
      });
      const res = await runPhaseAPureStartup({
        layout,
        unpackedDir: dir,
        workRoot,
        childEnv: process.env,
        holdMs: 250,
        timeoutMs: 5000,
        now: () => 1798500000000,
        useJobObject: true,
        jobMonitorFactory: factory,
      });
      return { ...res, spawnedLabels };
    };

    const okRes = await runScenario();
    assert.equal(okRes.phaseA.ok, true, okRes.phaseA.errors.join("; "));
    assert.deepEqual(okRes.spawnedLabels, ["phase-a-version", "phase-a-launcher"]);
    assert.equal(okRes.phaseA.ready_pion_pid, 1501);
    assert.equal(okRes.phaseA.recheck_pion_pid, 1501);

    // P1-5 / P2-1: launcher exited or direct handle dead before recheck -> fail
    const launcherGone = await runScenario({ recheckLauncherLive: false });
    assert.equal(launcherGone.phaseA.ok, false);
    assert.equal(launcherGone.phaseA.live_after_recheck, false);
    const launcherHandleDead = await runScenario({ recheckLauncherHandleLive: false });
    assert.equal(launcherHandleDead.phaseA.ok, false);
    assert.equal(launcherHandleDead.phaseA.live_after_recheck, false);

    // P1-5: ActiveProcesses < 2 at recheck -> fail
    const lowActive = await runScenario({ recheckActiveProcesses: 1 });
    assert.equal(lowActive.phaseA.ok, false);

    // Pion restarted during hold -> fail
    const restartedRes = await runScenario({ recheckPionTs: 99.9 });
    assert.equal(restartedRes.phaseA.ok, false);
    assert.equal(restartedRes.phaseA.same_pion_instance_after_recheck, false);

    // Unresolved PID -> fail
    const unresolvedRes = await runScenario({ unresolved: [{ pid: 1502, ts_ms: 20, open_error: 5, query_error: 0 }] });
    assert.equal(unresolvedRes.phaseA.ok, false);
    assert.equal(unresolvedRes.phaseA.process_proof.unresolved_image_pid_count, 1);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("analyzePosixProcessSnapshots lightweight fallback inspects postExitSnapshot for late child Node (P2-1)", () => {
  const clean = analyzePosixProcessSnapshots(
    [
      {
        at: "2026-12-31T00:00:00.000Z",
        processes: [
          { pid: 100, ppid: 1, name: "comma-station", executablePath: "/app/comma-station", commandLine: "/app/comma-station run" },
          { pid: 101, ppid: 100, name: "comma-station-pion", executablePath: "/app/comma-station-pion", commandLine: "/app/comma-station-pion run" },
        ],
      },
      {
        at: "2026-12-31T00:00:01.000Z",
        processes: [
          { pid: 100, ppid: 1, name: "comma-station", executablePath: "/app/comma-station", commandLine: "/app/comma-station run" },
          { pid: 101, ppid: 100, name: "comma-station-pion", executablePath: "/app/comma-station-pion", commandLine: "/app/comma-station-pion run" },
        ],
      },
    ],
    {
      launcherPath: "/app/comma-station",
      pionBinaryPath: "/app/comma-station-pion",
      unpackedDir: "/app",
      spawnedStations: [{ profile: "phase_a_idle", pid: 100 }],
      postExitSnapshot: { at: "2026-12-31T00:00:02.000Z", processes: [{ pid: 1, ppid: 0, name: "init", executablePath: "/sbin/init", commandLine: "/sbin/init" }] },
    },
  );
  assert.equal(clean.monitor_mode, "posix_ps");
  assert.equal(clean.packaged_node_count, 0);
  assert.equal(clean.unauthorized_system_node_count, 0);
  assert.equal(clean.post_exit_leftover_count, 0);
  assert.deepEqual(clean.pion_child_pids_seen, [101]);

  // P2-1: late child node appearing only in postExitSnapshot is caught.
  const lateNode = analyzePosixProcessSnapshots(
    [
      {
        at: "2026-12-31T00:00:00.000Z",
        processes: [
          { pid: 100, ppid: 1, name: "comma-station", executablePath: "/app/comma-station", commandLine: "/app/comma-station run" },
        ],
      },
    ],
    {
      launcherPath: "/app/comma-station",
      pionBinaryPath: "/app/comma-station-pion",
      unpackedDir: "/app",
      spawnedStations: [{ profile: "phase_a_idle", pid: 100 }],
      postExitSnapshot: {
        at: "2026-12-31T00:00:02.000Z",
        processes: [
          { pid: 102, ppid: 100, name: "node", executablePath: "/usr/bin/node", commandLine: "/usr/bin/node -e 1" },
        ],
      },
    },
  );
  assert.equal(lateNode.unauthorized_system_node_count, 1);
  assert.equal(lateNode.post_exit_leftover_count, 1);
});

test("startWinJobMonitor rejects pending requests immediately on protocol mismatch or unexpected exit (P1-2/P1-3)", async () => {
  const dir = mkdtempSync(join(tmpdir(), "win-job-rpc-"));
  try {
    const fakeScript = join(dir, "fake-mon.py");
    writeFileSync(
      fakeScript,
      [
        "import json, sys",
        "print(json.dumps({'type': 'ready', 'pid': 1234}), flush=True)",
        "for line in sys.stdin:",
        "    req = json.loads(line)",
        "    if req.get('cmd') == 'live_snapshot':",
        "        print(json.dumps({'type': 'wrong_type', 'id': req['id']}), flush=True)",
        "    elif req.get('cmd') == 'terminate':",
        "        sys.exit(2)",
      ].join("\n"),
    );
    const mon = startWinJobMonitor({ pythonBin: process.platform === "win32" ? "python" : "python3", scriptPath: fakeScript, readyTimeoutMs: 5000 });
    await mon.ready;
    await assert.rejects(() => mon.liveSnapshot(), /protocol mismatch/);
    await assert.rejects(() => mon.terminate(999), /exited unexpectedly|stdout closed/);
    const done = await mon.finish(100);
    assert.equal(done.summary, null);
    assert.ok(done.monitorErrors.length >= 2);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("win-job-monitor.py calls IsProcessInJob(ProcessHandle, JobHandle, &Result) in Win32 argument order and rejects out-of-job PIDs", () => {
  const py = process.platform === "win32" ? "python" : "python3";
  const script = [
    "import ctypes, importlib.util, sys, threading",
    "spec = importlib.util.spec_from_file_location('wjm', sys.argv[1])",
    "mod = importlib.util.module_from_spec(spec)",
    "spec.loader.exec_module(mod)",
    "calls = []",
    "class FakeK32:",
    "    def OpenProcess(self, access, inherit, pid): return 0xAAAA",
    "    def IsProcessInJob(self, proc_h, job_h, out_ptr):",
    "        calls.append((proc_h, job_h))",
    "        out_ptr._obj.value = 1 if len(calls) == 1 else 0",
    "        return 1",
    "    def QueryFullProcessImageNameW(self, h, flags, buf, sz):",
    "        buf.value = 'C:\\\\app\\\\comma-station-pion.exe'",
    "        return 1",
    "    def CloseHandle(self, h): return 1",
    "class FakeNtdll:",
    "    def NtQueryInformationProcess(self, h, cls, pbi_ptr, sz, ret):",
    "        pbi_ptr._obj.InheritedFromUniqueProcessId = 2001",
    "        return 0",
    "mod.k32 = FakeK32()",
    "mod.ntdll = FakeNtdll()",
    "m = object.__new__(mod.JobMonitor)",
    "m.job = 0xBBBB",
    "m.lock = threading.Lock()",
    "m.iocp_errors = []",
    "path1, ppid1, oerr1, qerr1, injob1 = m._query_job_proc(3001)",
    "assert calls[0] == (0xAAAA, 0xBBBB), f'wrong arg order: {calls[0]}'",
    "assert path1 == 'C:\\\\app\\\\comma-station-pion.exe' and ppid1 == 2001 and injob1 is True and not m.iocp_errors",
    "path2, ppid2, oerr2, qerr2, injob2 = m._query_job_proc(3002)",
    "assert calls[1] == (0xAAAA, 0xBBBB)",
    "assert path2 == '' and injob2 is False and qerr2 == -2",
  ].join("\n");
  const res = spawnSync(py, ["-I", "-c", script, WIN_JOB_MONITOR_SCRIPT], { encoding: "utf8" });
  assert.equal(res.status, 0, res.stderr || res.stdout);
});

test("win-job-monitor.py never backfills direct_image_path onto an earlier unresolved same-PID event and reports terminate_pid timeout", () => {
  const py = process.platform === "win32" ? "python" : "python3";
  const script = [
    "import importlib.util, subprocess, sys, threading",
    "spec = importlib.util.spec_from_file_location('wjm', sys.argv[1])",
    "mod = importlib.util.module_from_spec(spec)",
    "spec.loader.exec_module(mod)",
    "class FakeK32:",
    "    def PostQueuedCompletionStatus(self, *a): return 1",
    "    def CloseHandle(self, *a): return 1",
    "class FakeThread:",
    "    def join(self, timeout=None): pass",
    "    def is_alive(self): return False",
    "class StuckProc:",
    "    returncode = None",
    "    def poll(self): return None",
    "    def wait(self, timeout=None): raise subprocess.TimeoutExpired('x', timeout)",
    "mod.k32 = FakeK32()",
    "mod.kill_tree = lambda pid, proc=None: ''",
    "m = object.__new__(mod.JobMonitor)",
    "m.lock = threading.Lock()",
    "m.zero_event = threading.Event(); m.zero_event.set()",
    "m.job = 1; m.port = 2; m.thread = FakeThread()",
    "m.query_accounting = lambda: ({'total_processes': 2, 'active_processes': 0, 'total_terminated_processes': 0}, 0)",
    "m.direct_spawn_total = 1; m.exit_count = 2; m.abnormal_exit_count = 0; m.active_zero_count = 1; m.zero_seen_after_last_new = True",
    "m.iocp_errors = []; m.assign_errors = []; m.live_procs = {4444: StuckProc()}",
    "m.direct_spawns_by_pid = {7000: [{'exe': 'C:\\\\a.exe', 'direct_image_path': 'C:\\\\a.exe', 'direct_ppid': 1, 'label': 'd', 'ts_ms': 100.0}]}",
    "m.new_events = [",
    "    {'pid': 7000, 'ppid': 0, 'ts_ms': 10.0, 'image_path': '', 'open_error': 5, 'query_error': 0, 'in_job': False},",
    "    {'pid': 7000, 'ppid': 1, 'ts_ms': 100.5, 'image_path': 'C:\\\\a.exe', 'open_error': 0, 'query_error': 0, 'in_job': True},",
    "]",
    "m.terminate_pid(4444)",
    "assert any('timed out' in e for e in m.iocp_errors), m.iocp_errors",
    "res = m.finish(drain_ms=10)",
    "assert 'direct_events' not in res",
    "assert len(res['unresolved_image_pids']) == 1 and res['unresolved_image_pids'][0]['pid'] == 7000",
    "direct_rows = [e for e in res['events'] if e['is_direct_spawn']]",
    "assert len(direct_rows) == 1 and direct_rows[0]['ts_ms'] == 100.5",
  ].join("\n");
  const res = spawnSync(py, ["-I", "-c", script, WIN_JOB_MONITOR_SCRIPT], { encoding: "utf8" });
  assert.equal(res.status, 0, res.stderr || res.stdout);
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

test("run-core-pion-e2e: buildHostMainEnv strips all 5 override env vars case-insensitively across POSIX and Windows", () => {
  const requiredFive = [
    "COMMA_STATION_MESH_EXPERIMENTAL",
    "STILLFAIL_ENGINE",
    "COMMA_STATION_ENGINE",
    "COMMA_STATION_PION",
    "COMMA_STATION_ENGINE_STRICT",
  ];
  const dirtyPosix = {
    PATH: "/usr/bin",
    COMMA_STATION_MESH_EXPERIMENTAL: "1",
    STILLFAIL_ENGINE: "node",
    COMMA_STATION_ENGINE: "node",
    COMMA_STATION_PION: "1",
    COMMA_STATION_ENGINE_STRICT: "1",
  };
  const cleanPosix = buildHostMainEnv({
    baseEnv: dirtyPosix,
    fakeClaudeBin: "/tmp/fake-claude.sh",
    homeDir: "/tmp/home",
    platform: "linux",
  });
  for (const key of requiredFive) {
    assert.equal(key in cleanPosix, false, `${key} must be stripped`);
  }
  assert.equal(cleanPosix.COMMA_STATION_TEST_CLAUDE_BIN, "/tmp/fake-claude.sh");
  assert.equal(cleanPosix.HOME, "/tmp/home");

  // Windows mixed-case variants must also be scrubbed completely.
  const dirtyWinMixed = {
    Path: "C:\\Windows\\System32",
    comma_station_mesh_experimental: "0",
    Stillfail_Engine: "node",
    Comma_Station_Engine: "node",
    Comma_Station_Pion: "0",
    comma_station_engine_strict: "1",
    Comma_Station_Engine_Override: "node",
  };
  const cleanWin = buildHostMainEnv({
    baseEnv: dirtyWinMixed,
    fakeClaudeBin: "C:\\tmp\\fake-claude.cmd",
    homeDir: "C:\\tmp\\home",
    platform: "win32",
  });
  assert.equal("Comma_Station_Engine_Override" in cleanWin, false);
  for (const k of Object.keys(cleanWin)) {
    assert.equal(requiredFive.includes(k.toUpperCase()), false, `mixed-case ${k} must be stripped`);
  }

  const neg = buildHostMainEnv({
    baseEnv: dirtyWinMixed,
    fakeClaudeBin: "C:\\tmp\\fake-claude.cmd",
    homeDir: "C:\\tmp\\home",
    platform: "win32",
    extraEnv: { COMMA_STATION_MESH_EXPERIMENTAL: "0" },
  });
  assert.equal(neg.COMMA_STATION_MESH_EXPERIMENTAL, "0");
  assert.equal("comma_station_mesh_experimental" in neg, false);
  assert.equal("Stillfail_Engine" in neg, false);
  assert.equal("Comma_Station_Engine" in neg, false);
  assert.equal("Comma_Station_Pion" in neg, false);
  assert.equal("comma_station_engine_strict" in neg, false);
  assert.equal(neg.USERPROFILE, "C:\\tmp\\home");
  assert.ok(neg.APPDATA.endsWith("Roaming"));
  assert.ok(neg.LOCALAPPDATA.endsWith("Local"));
});

test("run-core-pion-e2e: assertRelayRegistration and assertNegativeControlRegistration enforce strict mesh semantics", () => {
  assert.doesNotThrow(() =>
    assertRelayRegistration({ mesh: true, sigOk: true }, "phase 1"),
  );
  for (const badMesh of [undefined, false, "true", 1, 0, null]) {
    assert.throws(
      () => assertRelayRegistration({ mesh: badMesh, sigOk: true }, "phase 1"),
      /expected true/,
      `mesh=${JSON.stringify(badMesh)} must fail positive gate`,
    );
  }
  assert.throws(
    () => assertRelayRegistration({ mesh: true, sigOk: false }, "phase 1"),
    /signature verification failed/,
  );

  // Negative control accepts ONLY strictly omitted mesh (undefined) with valid signature.
  assert.doesNotThrow(() =>
    assertNegativeControlRegistration({ mesh: undefined, sigOk: true }),
  );
  for (const badNegMesh of [true, "true", false, 0, null]) {
    assert.throws(
      () => assertNegativeControlRegistration({ mesh: badNegMesh, sigOk: true }),
      /omitted \(undefined\)/,
      `negative control must reject mesh=${JSON.stringify(badNegMesh)}`,
    );
  }
  assert.throws(
    () => assertNegativeControlRegistration({ mesh: undefined, sigOk: false }),
    /valid signed relay_register/,
  );
});

test("run-core-pion-e2e: assertJwtRenewalCausality enforces 1->2 same-device post-expiry renewal with credential_expired evidence", () => {
  assert.doesNotThrow(() =>
    assertJwtRenewalCausality({
      initialCount: 1,
      renewedCount: 2,
      cred1: { device: "dev-a", iat: 1000, exp: 1004, ttl: 4 },
      cred2: { device: "dev-a", iat: 1005, exp: 4605, ttl: 3600 },
      credentialExpiredObserved: true,
    }),
  );
  assert.throws(
    () =>
      assertJwtRenewalCausality({
        initialCount: 2,
        renewedCount: 2,
        cred1: { device: "dev-a", iat: 1000, exp: 1004, ttl: 4 },
        cred2: { device: "dev-a", iat: 1005, exp: 4605, ttl: 3600 },
        credentialExpiredObserved: true,
      }),
    /expected exactly 1 credential/,
  );
  assert.throws(
    () =>
      assertJwtRenewalCausality({
        initialCount: 1,
        renewedCount: 3,
        cred1: { device: "dev-a", iat: 1000, exp: 1004, ttl: 4 },
        cred2: { device: "dev-a", iat: 1005, exp: 4605, ttl: 3600 },
        credentialExpiredObserved: true,
      }),
    /expected exactly 2 credentials/,
  );
  assert.throws(
    () =>
      assertJwtRenewalCausality({
        initialCount: 1,
        renewedCount: 2,
        cred1: { device: "dev-a", iat: 1000, exp: 1004, ttl: 60 },
        cred2: { device: "dev-a", iat: 1005, exp: 4605, ttl: 3600 },
        credentialExpiredObserved: true,
      }),
    /TTL=4s/,
  );
  assert.throws(
    () =>
      assertJwtRenewalCausality({
        initialCount: 1,
        renewedCount: 2,
        cred1: { device: "dev-a", iat: 1000, exp: 1004, ttl: 4 },
        cred2: { device: "dev-a", iat: 1005, exp: 4605, ttl: 3600 },
        credentialExpiredObserved: false,
      }),
    /credential_expired/,
  );
  assert.throws(
    () =>
      assertJwtRenewalCausality({
        initialCount: 1,
        renewedCount: 2,
        cred1: { device: "dev-a", iat: 1000, exp: 1004, ttl: 4 },
        cred2: { device: "dev-a", iat: 1003, exp: 4603, ttl: 3600 },
        credentialExpiredObserved: true,
      }),
    /before initial JWT expired/,
  );
  assert.throws(
    () =>
      assertJwtRenewalCausality({
        initialCount: 1,
        renewedCount: 2,
        cred1: { device: "dev-a", iat: 1000, exp: 1004, ttl: 4 },
        cred2: { device: "dev-b", iat: 1005, exp: 4605, ttl: 3600 },
        credentialExpiredObserved: true,
      }),
    /device mismatch/,
  );
});

test("run-core-pion-e2e: process monitor detects Linux Node 24 MainThread via /proc exe (even with empty cmdline0) and fails closed on errors", () => {
  assert.equal(isNodeProcessRow({ name: "MainThread", exe: "/usr/local/bin/node", cmdline0: "" }), true);
  assert.equal(isNodeProcessRow({ name: "python3", exe: "/usr/bin/python3", cmdline0: "python3" }), false);

  const rows = [
    { pid: 100, ppid: 1, name: "comma-station-pion", exe: "/tmp/comma-station-pion", cmdline0: "/tmp/comma-station-pion" },
    { pid: 200, ppid: 100, name: "sh", exe: "/bin/sh", cmdline0: "/bin/sh" },
    { pid: 300, ppid: 200, name: "MainThread", exe: "/usr/local/bin/node", cmdline0: "" },
    { pid: 400, ppid: 1, name: "MainThread", exe: "/usr/local/bin/node", cmdline0: "" },
  ];
  assert.deepEqual(findDescendantNodeProcesses(100, rows), ["300:MainThread(node)"]);
  assert.deepEqual(
    findDescendantNodeProcesses(
      100,
      rows.filter((r) => r.pid !== 300),
    ),
    [],
  );
  // Empty snapshot must fail closed.
  assert.throws(() => findDescendantNodeProcesses(100, []), /fail-closed/);

  // Continuous monitor records snapshot errors instead of silently treating them as zero Node.
  const errMon = startHostProcessMonitor(100, {
    pollMs: 5000,
    snapshotFn() {
      throw new Error("simulated CIM failure");
    },
  });
  const res = errMon.stop();
  assert.equal(res.snapshots_taken, 0);
  assert.ok(res.monitor_errors.length >= 1);
  assert.match(res.monitor_errors[0], /simulated CIM failure/);
});

test("run-core-pion-e2e: assertJwtRenewalCausality and assertPhase1RenewalEventOrder reject out-of-order credential_expired streams", () => {
  const validOrder = ["first_read_ok", "credential_expired", "renewed_read_ok"];
  assert.doesNotThrow(() => assertPhase1RenewalEventOrder(validOrder));
  assert.doesNotThrow(() =>
    assertJwtRenewalCausality({
      initialCount: 1,
      renewedCount: 2,
      cred1: { device: "dev-a", iat: 1000, exp: 1004, ttl: 4 },
      cred2: { device: "dev-a", iat: 1005, exp: 4605, ttl: 3600 },
      credentialExpiredObserved: true,
      eventOrder: validOrder,
    }),
  );
  // Both out-of-order renewal event streams must fail closed.
  for (const badOrder of [
    ["first_read_ok", "renewed_read_ok", "credential_expired"],
    ["credential_expired", "first_read_ok", "renewed_read_ok"],
  ]) {
    assert.throws(() => assertPhase1RenewalEventOrder(badOrder), /event order invalid/);
    assert.throws(
      () =>
        assertJwtRenewalCausality({
          initialCount: 1,
          renewedCount: 2,
          cred1: { device: "dev-a", iat: 1000, exp: 1004, ttl: 4 },
          cred2: { device: "dev-a", iat: 1005, exp: 4605, ttl: 3600 },
          credentialExpiredObserved: true,
          eventOrder: badOrder,
        }),
      /event order invalid/,
    );
  }
});

test("run-core-pion-e2e: findBoundUdpAddrs fails closed on collection errors, truncated/corrupt rows, and parses empty & valid tables", async () => {
  // Linux /proc read failure must throw instead of silently returning [].
  await assert.rejects(
    () =>
      findBoundUdpAddrs(4242, {
        platform: "linux",
        async readdir() {
          throw new Error("EACCES");
        },
      }),
    /failed to read \/proc\/4242\/fd/,
  );
  await assert.rejects(
    () =>
      findBoundUdpAddrs(4242, {
        platform: "linux",
        readdir: async () => [],
        async readFile() {
          throw new Error("EIO");
        },
      }),
    /failed to read \/proc\/4242\/net\/udp/,
  );

  // Linux valid empty udp + udp6 tables return []; udp6 ENOENT is allowed, non-ENOENT throws.
  const linuxHeader = "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode ref pointer drops\n";
  assert.deepEqual(
    await findBoundUdpAddrs(4242, {
      platform: "linux",
      readdir: async () => [],
      readFile: async () => linuxHeader,
    }),
    [],
  );
  assert.deepEqual(
    await findBoundUdpAddrs(4242, {
      platform: "linux",
      readdir: async () => [],
      readFile: async (p) => {
        if (p.endsWith("/udp6")) {
          const err = new Error("missing udp6");
          err.code = "ENOENT";
          throw err;
        }
        return linuxHeader;
      },
    }),
    [],
  );
  await assert.rejects(
    () =>
      findBoundUdpAddrs(4242, {
        platform: "linux",
        readdir: async () => [],
        readFile: async (p) => {
          if (p.endsWith("/udp6")) {
            const err = new Error("permission denied");
            err.code = "EACCES";
            throw err;
          }
          return linuxHeader;
        },
      }),
    /failed to read \/proc\/4242\/net\/udp6/,
  );

  // Linux valid non-empty v4 + v6 tables matching target socket inodes return actual bound ports.
  const linuxV4Port = 41000 + 301;
  const linuxV6Port = 41000 + 302;
  const linuxV4PortHex = linuxV4Port.toString(16).toUpperCase().padStart(4, "0");
  const linuxV6PortHex = linuxV6Port.toString(16).toUpperCase().padStart(4, "0");
  const linuxV4Row = `   0: 0100007F:${linuxV4PortHex} 00000000:0000 07 00000000:00000000 00:00000000 00000000  1000        0 50001 2 00000000cbc49ad6 0\n`;
  const linuxV6Row = `   0: 00000000000000000000000001000000:${linuxV6PortHex} 00000000000000000000000000000000:0000 07 00000000:00000000 00:00000000 00000000  1000        0 50002 2 00000000f99a1513 0\n`;
  assert.deepEqual(
    await findBoundUdpAddrs(4242, {
      platform: "linux",
      readdir: async () => ["3", "4"],
      readlink: async (p) => (p.endsWith("/3") ? "socket:[50001]" : "socket:[50002]"),
      readFile: async (p) => (p.endsWith("/udp6") ? `${linuxHeader}${linuxV6Row}` : `${linuxHeader}${linuxV4Row}`),
    }),
    [`127.0.0.1:${linuxV4Port}`, `[::1]:${linuxV6Port}`],
  );

  // Linux truncated v4/v6 rows (including missing UID shifting ref=2 into inode col and truncation at inode) must fail closed.
  await assert.rejects(
    () =>
      findBoundUdpAddrs(4242, {
        platform: "linux",
        readdir: async () => [],
        readFile: async () =>
          `${linuxHeader}   0: 0100007F:${linuxV4PortHex} 00000000:0000 07 00000000:00000000 00:00000000 00000000        0 50001 2 00000000cbc49ad6 0\n`,
      }),
    /malformed \/proc\/4242\/net\/udp row/,
  );
  await assert.rejects(
    () =>
      findBoundUdpAddrs(4242, {
        platform: "linux",
        readdir: async () => [],
        readFile: async () =>
          `${linuxHeader}   0: 0100007F:${linuxV4PortHex} 00000000:0000 07 00000000:00000000 00:00000000 00000000  1000        0 50001\n`,
      }),
    /malformed \/proc\/4242\/net\/udp row/,
  );
  await assert.rejects(
    () =>
      findBoundUdpAddrs(4242, {
        platform: "linux",
        readdir: async () => [],
        readFile: async (p) =>
          p.endsWith("/udp6")
            ? `${linuxHeader}   0: 00000000000000000000000001000000:${linuxV6PortHex} truncated\n`
            : linuxHeader,
      }),
    /malformed \/proc\/4242\/net\/udp6 row/,
  );

  // Windows netstat failure, missing PID header (including bare "Active Connections"), or unparseable output must throw fail-closed.
  await assert.rejects(
    () =>
      findBoundUdpAddrs(999, {
        platform: "win32",
        execCmd: async () => ({ status: 1, stdout: "", stderr: "access denied", error: null }),
      }),
    /netstat -ano -p UDP failed/,
  );
  for (const badHeader of ["garbage output without header", "Active Connections\r\n"]) {
    await assert.rejects(
      () =>
        findBoundUdpAddrs(999, {
          platform: "win32",
          execCmd: async () => ({ status: 0, stdout: badHeader, stderr: "", error: null }),
        }),
      /unparseable output without PID header/,
    );
  }

  // Windows valid empty table (header only) returns [].
  const winHeader = "Active Connections\r\n  Proto  Local Address  Foreign Address  State  PID\r\n";
  assert.deepEqual(
    await findBoundUdpAddrs(999, {
      platform: "win32",
      execCmd: async () => ({ status: 0, stdout: winHeader, stderr: "", error: null }),
    }),
    [],
  );

  // Windows localized Chinese header (`活动连接` + `协议 ... PID`) skips headers and parses valid UDP rows.
  const winZhHeader = "活动连接\r\n  协议  本地地址  外部地址  状态  PID\r\n";
  const zhPort = 41000 + 231;
  assert.deepEqual(
    await findBoundUdpAddrs(999, {
      platform: "win32",
      execCmd: async (_cmd, args) => ({
        status: 0,
        stdout: args.includes("UDP") ? `${winZhHeader}  UDP    127.0.0.1:${zhPort}  *:*  999\r\n` : winZhHeader,
        stderr: "",
        error: null,
      }),
    }),
    [`127.0.0.1:${zhPort}`],
  );

  // Windows corrupt local/IPv6 addresses (`127.0.0.1:broken`, `[:::1]:<port>`, `[a:b]:2`) and missing PID must throw fail-closed.
  const badIpv6Port = 42000;
  for (const badRow of [
    "  UDP 127.0.0.1:broken *:* 123\r\n",
    `  UDP [:::1]:${badIpv6Port} *:* 123\r\n`,
    "  UDP [a:b]:2 *:* 123\r\n",
  ]) {
    await assert.rejects(
      () =>
        findBoundUdpAddrs(999, {
          platform: "win32",
          execCmd: async () => ({ status: 0, stdout: `${winHeader}${badRow}`, stderr: "", error: null }),
        }),
      /malformed Windows netstat -ano -p UDP local address/,
    );
  }
  const samplePort = 41000 + 230;
  await assert.rejects(
    () =>
      findBoundUdpAddrs(999, {
        platform: "win32",
        execCmd: async () => ({
          status: 0,
          stdout: `${winHeader}  UDP 127.0.0.1:${samplePort} *:*\r\n`,
          stderr: "",
          error: null,
        }),
      }),
    /malformed Windows netstat -ano -p UDP row/,
  );

  // Windows UDP + UDPv6 parsing catches IPv4, compressed IPv6, and expanded IPv6 loopback/wildcard (`[0:0:0:0:0:0:0:1]`, `[0:0:0:0:0:0:0:0]`).
  const v4Port = 41000 + 234;
  const v6Port = 41000 + 235;
  const v6ExpandedPort = 41000 + 236;
  const v6WildPort = 41000 + 237;
  const addrs = await findBoundUdpAddrs(999, {
    platform: "win32",
    execCmd: async (_cmd, args) => {
      if (args.includes("UDP")) {
        return {
          status: 0,
          stdout: `${winHeader}  UDP    127.0.0.1:${v4Port}  *:*  999\r\n`,
          stderr: "",
          error: null,
        };
      }
      return {
        status: 0,
        stdout:
          `${winHeader}` +
          `  UDP    [::1]:${v6Port}  *:*  999\r\n` +
          `  UDP    [0:0:0:0:0:0:0:1]:${v6ExpandedPort}  *:*  999\r\n` +
          `  UDP    [0:0:0:0:0:0:0:0]:${v6WildPort}  *:*  999\r\n`,
        stderr: "",
        error: null,
      };
    },
  });
  assert.deepEqual(addrs, [
    `127.0.0.1:${v4Port}`,
    `[::1]:${v6Port}`,
    `[::1]:${v6ExpandedPort}`,
    `[::1]:${v6WildPort}`,
  ]);
});

test("run-core-pion-e2e: Stage E async probe fails closed on deterministic mid-probe exit, exit-event-only, round-2 UDP, Linux zombie, and truncated Windows tasklist CSV", async () => {
  // 1. Deterministic real-child exit during async UDP probe via stdin EOF barrier (no sleep race).
  const py = process.platform === "win32" ? "python" : "python3";
  const barrierChild = spawn(py, ["-I", "-c", "import sys; sys.stdin.read(1)"], {
    stdio: ["pipe", "ignore", "ignore"],
    windowsHide: true,
  });
  const barrierExited = new Promise((res) => {
    barrierChild.once("exit", (code, signal) => res({ code, signal }));
  });
  try {
    await assert.rejects(
      () =>
        probeNegativeControlUdpAbsence({
          hostProc: { child: barrierChild, pid: barrierChild.pid, exited: barrierExited },
          probeDelaysMs: [0],
          sleepFn: async () => {},
          checkOsAlive: async (_pid, { child }) =>
            child.exitCode === null && child.signalCode === null
              ? { alive: true, state: "S" }
              : { alive: false, reason: "child exited" },
          findUdpAddrs: async () => {
            barrierChild.stdin.end();
            await barrierExited;
            return [];
          },
        }),
      /exited during UDP absence probe round 1|not alive during UDP absence probe round 1/,
    );
  } finally {
    barrierChild.stdin.end();
    await barrierExited;
  }

  // 2. Deterministic exit-event-only test (catches removing child.once("exit", onExit) even if exitCode/OS check stay mocked alive).
  let exitHandler = null;
  const eventOnlyChild = {
    exitCode: null,
    signalCode: null,
    once(ev, fn) {
      if (ev === "exit") exitHandler = fn;
    },
    off(ev, fn) {
      if (ev === "exit" && exitHandler === fn) exitHandler = null;
    },
  };
  await assert.rejects(
    () =>
      probeNegativeControlUdpAbsence({
        hostProc: { child: eventOnlyChild, pid: 5556 },
        probeDelaysMs: [0],
        sleepFn: async () => {},
        checkOsAlive: async () => ({ alive: true, state: "S" }),
        findUdpAddrs: async () => {
          exitHandler?.(0, null);
          return [];
        },
      }),
    /exited during UDP absence probe round 1/,
  );

  // 3. Round 1 clean ([]) -> Round 2 binds UDP socket -> must fail closed.
  const round2Port = 41000 + 299;
  let roundCall = 0;
  const aliveChild = { exitCode: null, signalCode: null, once() {}, off() {} };
  await assert.rejects(
    () =>
      probeNegativeControlUdpAbsence({
        hostProc: { child: aliveChild, pid: 5557 },
        probeDelaysMs: [0, 0],
        sleepFn: async () => {},
        checkOsAlive: async () => ({ alive: true, state: "S" }),
        findUdpAddrs: async () => {
          roundCall += 1;
          return roundCall === 1 ? [] : [`127.0.0.1:${round2Port}`];
        },
      }),
    /bound direct mesh UDP socket\(s\) on probe round 2/,
  );

  // 4. Linux zombie ('Z') state in /proc/<pid>/stat must fail closed.
  const zombieRes = await isHostPidAliveOs(5555, {
    platform: "linux",
    readFile: async () => "5555 (comma-station (pion)) Z 1 5555 5555 0 -1 0 0 0 0 0\n",
  });
  assert.equal(zombieRes.alive, false);
  assert.match(zombieRes.reason, /state=Z/);

  await assert.rejects(
    () =>
      probeNegativeControlUdpAbsence({
        hostProc: { child: aliveChild, pid: 5555 },
        probeDelaysMs: [0],
        sleepFn: async () => {},
        findUdpAddrs: async () => [],
        checkOsAlive: (pid, opts) =>
          isHostPidAliveOs(pid, {
            ...opts,
            platform: "linux",
            readFile: async () => "5555 (comma-station) Z 1 5555 5555 0 -1 0 0 0 0 0\n",
          }),
      }),
    /not alive before UDP absence probe round 1.*state=Z/,
  );

  // 5. Windows tasklist requires complete 5-column CSV (truncated `"host.exe","999",` is treated as dead).
  const truncWin = await isHostPidAliveOs(999, {
    platform: "win32",
    execCmd: async () => ({ status: 0, stdout: '"host.exe","999",\r\n', stderr: "", error: null }),
  });
  assert.equal(truncWin.alive, false);
  const fullWin = await isHostPidAliveOs(999, {
    platform: "win32",
    execCmd: async () => ({
      status: 0,
      stdout: '"comma-station-pion.exe","999","Console","1","12,345 K"\r\n',
      stderr: "",
      error: null,
    }),
  });
  assert.equal(fullWin.alive, true);
});

function makeCoreUpgradeZip(dir, changes = {}) {
  const path = join(dir, "staging.zip");
  makeZip(path, {
    "resources/build.json": JSON.stringify({ buildSha: "a".repeat(40) }),
    "resources/mesh/target/release/comma-station.exe": "launcher",
    "resources/station/comma-station-pion.exe": "host",
    "resources/node/node.exe": "node",
    "resources/station/main.js": "main",
    "resources/station/mesh.node": "mesh",
    "resources/station/read/worker.js": "worker",
    "resources/station/package.json": "{}",
    ...changes,
  });
  return path;
}

test("Windows upgrade rejects a package from a different commit", (t) => {
  const dir = mkdtempSync(join(tmpdir(), "core-upgrade-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  assert.throws(() => prepareWindowsCoreUpgrade(makeCoreUpgradeZip(dir), dir, "b".repeat(40)), /commit mismatch/);
});

test("Windows upgrade rejects missing inputs and unexpected Node copies", (t) => {
  const dir = mkdtempSync(join(tmpdir(), "core-upgrade-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const incomplete = makeCoreUpgradeZip(dir, { "resources/station/read/worker.js": undefined });
  assert.throws(() => prepareWindowsCoreUpgrade(incomplete, dir), /Missing legacy file: station\/read\/worker.js/);
  const extra = makeCoreUpgradeZip(dir, { "other/NODE.EXE": "node" });
  assert.throws(() => prepareWindowsCoreUpgrade(extra, mkdtempSync(join(dir, "extra-"))), /Unexpected bundled node.exe/);
});

test("run-core-pion-e2e: reject malformed --phase2-host options", async () => {
  for (const args of [["--phase2-host"], ["--phase2-host", ""], ["--wrong", "path"], ["--phase2-host", "a", "b"]]) {
    await assert.rejects(runCorePionE2e(["host", "client", "logs", "120", ...args]), /usage:.*--phase2-host/);
  }
});

test("run-core-pion-e2e: runCorePionE2e orchestration entrypoint enforces positive/restart/negative gates and exact renewal event ordering", async () => {
  const dir = mkdtempSync(join(tmpdir(), "core-pion-orch-"));
  const ep = "a".repeat(64);
  const udpPort = 42000 + 77;
  const makeOverrides = ({ reg1, reg2, negReg, emitPhase1Lines = null, launches = [] }) => {
    const regs = [reg1, reg2, negReg];
    let issuedCreds = [];
    let spawnCount = 0;
    return {
      checkHostVersion: () => ({ status: 0, stdout: "comma-station-pion 0.1.0\n", stderr: "", error: null }),
      makeFakeClaudeWrapper: (binDir) => join(binDir, "fake-claude.sh"),
      writeStationFixtures: () => {},
      sleepFn: async () => {},
      startMockSalixWs: async () => {
        const registrations = [];
        return {
          url: "ws://127.0.0.1:0",
          registrations,
          async waitForRegistration(afterCount) {
            const next = regs[afterCount];
            registrations.push(next);
            return next;
          },
          async close() {},
        };
      },
      startMockCommaApi: async () => {
        issuedCreds = [];
        return {
          url: "http://127.0.0.1:0",
          issued: issuedCreds,
          async close() {},
        };
      },
      spawnHostMain: (options) => {
        launches.push(options);
        spawnCount += 1;
        const pid = 7000 + spawnCount;
        const child = { pid, exitCode: null, signalCode: null, once() {}, off() {} };
        return {
          child,
          pid,
          exited: new Promise(() => {}),
          async stop() {
            child.exitCode = 0;
            return { code: 0, signal: null };
          },
        };
      },
      startHostProcessMonitor: () => ({
        sampleNow() {},
        stop() {
          return { snapshots_taken: 2, node_hits: [], monitor_errors: [] };
        },
      }),
      waitForUdpAddr: async () => `127.0.0.1:${udpPort}`,
      findBoundUdpAddrs: async () => [],
      isHostPidAliveOs: async () => ({ alive: true, state: "S" }),
      runClientPhase: async ({ env, onLine }) => {
        if (env.COMMA_E2E_PHASE === "1") {
          if (emitPhase1Lines) {
            emitPhase1Lines(issuedCreds, onLine);
          } else {
            issuedCreds.push({ idx: 0, device: "dev-1", iat: 1000, exp: 1004, ttl: 4 });
            onLine?.("E2E_STAGE=phase1_initial_profiles_ok");
            onLine?.("E2E_STAGE=phase1_credential_expired_observed req_id=12 code=credential_expired msg=expired");
            issuedCreds.push({ idx: 1, device: "dev-1", iat: 1005, exp: 4605, ttl: 3600 });
            onLine?.("E2E_STAGE=phase1_renewed_profiles_ok");
          }
          return { code: 0, signal: null, stdout: `E2E_CONV=station:${ep}:t1\n` };
        }
        return { code: 0, signal: null, stdout: "phase 2: all held\n" };
      },
    };
  };

  try {
    const goodReg1 = { gen: 1, endpointId: ep, mesh: true, sigOk: true };
    const goodReg2 = { gen: 2, endpointId: ep, mesh: true, sigOk: true };
    const goodNeg = { gen: 3, endpointId: ep, mesh: undefined, sigOk: true };

    // Control: valid positive + restart + negative registrations pass the real orchestrator.
    const okReport = await runCorePionE2e(
      ["/fake/host", "/fake/client", join(dir, "logs-ok"), "120"],
      makeOverrides({ reg1: goodReg1, reg2: goodReg2, negReg: goodNeg }),
    );
    assert.equal(okReport.ok, true);
    assert.equal(okReport.negative_control.ok, true);
    assert.equal(okReport.upgrade_drill, null);

    const { legacy, pure } = prepareWindowsCoreUpgrade(makeCoreUpgradeZip(dir), dir, "aaaaaaa");
    for (const rel of LEGACY_NODE_ARTIFACT_PATHS_WIN32) {
      assert.equal(existsSync(join(legacy.station_app_dir, rel)), true);
      assert.equal(existsSync(join(pure.station_app_dir, rel)), false);
    }
    const logs = join(dir, "logs-upgrade");
    const args = [legacy.pion_binary_path, "/fake/client", logs, "120", "--phase2-host", pure.pion_binary_path];
    const launches = [];
    const regs = { reg1: goodReg1, reg2: goodReg2, negReg: goodNeg };
    const readDrill = () => JSON.parse(readFileSync(join(logs, "core-pion-e2e-report.json"), "utf8")).upgrade_drill;
    await runCorePionE2e(args, makeOverrides({ ...regs, launches }));
    assert.deepEqual(launches.map((l) => l.hostBin), [legacy.pion_binary_path, pure.pion_binary_path, pure.pion_binary_path]);
    assert.deepEqual(launches.map((l) => l.appDir), [legacy.station_app_dir, pure.station_app_dir, pure.station_app_dir]);
    assert.equal(launches[0].dataDir, launches[1].dataDir);
    assert.notEqual(launches[1].dataDir, launches[2].dataDir);
    assert.deepEqual(launches.map((l) => l.extraEnv), [undefined, undefined, { COMMA_STATION_MESH_EXPERIMENTAL: "0" }]);
    assert.deepEqual(readDrill(), {
      entrypoint: "direct host_main (same build, shared --data)",
      phase1_host_path: legacy.pion_binary_path,
      phase2_host_path: pure.pion_binary_path,
      legacy_5_present_phase1: true,
      legacy_5_stripped_phase2: true,
      handover_ok: true,
    });

    const changed = { ...goodReg2, endpointId: "b".repeat(64) };
    await assert.rejects(runCorePionE2e(args, makeOverrides({ ...regs, reg2: changed })), /endpoint_id changed/);
    assert.equal(readDrill().handover_ok, false);
    writeFileSync(join(pure.station_app_dir, "station", "main.js"), "unexpected");
    await assert.rejects(runCorePionE2e(args, makeOverrides(regs)), /Phase 2 contains legacy files/);
    assert.equal(readDrill().legacy_5_stripped_phase2, false);
    assert.equal(readDrill().handover_ok, false);
    writeFileSync(pure.pion_binary_path, "different host");
    await assert.rejects(runCorePionE2e(args, makeOverrides(regs)), /host binaries differ/);

    // Bad positive registration (phase 1 mesh !== true) must fail in Stage A.
    await assert.rejects(
      () =>
        runCorePionE2e(
          ["/fake/host", "/fake/client", join(dir, "logs-bad-pos1"), "120"],
          makeOverrides({ reg1: { ...goodReg1, mesh: false }, reg2: goodReg2, negReg: goodNeg }),
        ),
      /phase 1 relay_register mesh flag was false, expected true/,
    );

    // Bad post-restart registration (phase 2 mesh !== true) must fail in Stage C.
    await assert.rejects(
      () =>
        runCorePionE2e(
          ["/fake/host", "/fake/client", join(dir, "logs-bad-pos2"), "120"],
          makeOverrides({ reg1: goodReg1, reg2: { ...goodReg2, mesh: false }, negReg: goodNeg }),
        ),
      /phase 2 relay_register mesh flag was false, expected true/,
    );

    // Both out-of-order credential_expired streams (with initialCount=1, renewedCount=2) must fail via orchestrator.
    await assert.rejects(
      () =>
        runCorePionE2e(
          ["/fake/host", "/fake/client", join(dir, "logs-order-1"), "120"],
          makeOverrides({
            reg1: goodReg1,
            reg2: goodReg2,
            negReg: goodNeg,
            emitPhase1Lines(issuedCreds, onLine) {
              issuedCreds.push({ idx: 0, device: "dev-1", iat: 1000, exp: 1004, ttl: 4 });
              onLine?.("E2E_STAGE=phase1_initial_profiles_ok");
              issuedCreds.push({ idx: 1, device: "dev-1", iat: 1005, exp: 4605, ttl: 3600 });
              onLine?.("E2E_STAGE=phase1_renewed_profiles_ok");
              onLine?.("E2E_STAGE=phase1_credential_expired_observed req_id=12 code=credential_expired msg=expired");
            },
          }),
        ),
      /event order invalid/,
    );
    await assert.rejects(
      () =>
        runCorePionE2e(
          ["/fake/host", "/fake/client", join(dir, "logs-order-2"), "120"],
          makeOverrides({
            reg1: goodReg1,
            reg2: goodReg2,
            negReg: goodNeg,
            emitPhase1Lines(issuedCreds, onLine) {
              onLine?.("E2E_STAGE=phase1_credential_expired_observed req_id=12 code=credential_expired msg=expired");
              issuedCreds.push({ idx: 0, device: "dev-1", iat: 1000, exp: 1004, ttl: 4 });
              onLine?.("E2E_STAGE=phase1_initial_profiles_ok");
              issuedCreds.push({ idx: 1, device: "dev-1", iat: 1005, exp: 4605, ttl: 3600 });
              onLine?.("E2E_STAGE=phase1_renewed_profiles_ok");
            },
          }),
        ),
      /event order invalid/,
    );

    // Prefix-spoofed event name (`phase1_credential_expired_observed_missing`) must NOT count as credential_expired.
    await assert.rejects(
      () =>
        runCorePionE2e(
          ["/fake/host", "/fake/client", join(dir, "logs-spoof-ev"), "120"],
          makeOverrides({
            reg1: goodReg1,
            reg2: goodReg2,
            negReg: goodNeg,
            emitPhase1Lines(issuedCreds, onLine) {
              issuedCreds.push({ idx: 0, device: "dev-1", iat: 1000, exp: 1004, ttl: 4 });
              onLine?.("E2E_STAGE=phase1_initial_profiles_ok");
              onLine?.("E2E_STAGE=phase1_credential_expired_observed_missing req_id=12 code=credential_expired msg=expired");
              issuedCreds.push({ idx: 1, device: "dev-1", iat: 1005, exp: 4605, ttl: 3600 });
              onLine?.("E2E_STAGE=phase1_renewed_profiles_ok");
            },
          }),
        ),
      /event order invalid/,
    );

    // Bad negative control registration (mesh: false instead of omitted undefined) must fail in Stage E.
    await assert.rejects(
      () =>
        runCorePionE2e(
          ["/fake/host", "/fake/client", join(dir, "logs-bad-neg-false"), "120"],
          makeOverrides({ reg1: goodReg1, reg2: goodReg2, negReg: { ...goodNeg, mesh: false } }),
        ),
      /negative control expected relay_register\.params\.mesh to be omitted \(undefined\), got false/,
    );

    // Bad negative control registration (mesh: true) must also fail in Stage E.
    await assert.rejects(
      () =>
        runCorePionE2e(
          ["/fake/host", "/fake/client", join(dir, "logs-bad-neg-true"), "120"],
          makeOverrides({ reg1: goodReg1, reg2: goodReg2, negReg: { ...goodNeg, mesh: true } }),
        ),
      /negative control expected relay_register\.params\.mesh to be omitted \(undefined\), got true/,
    );
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});
