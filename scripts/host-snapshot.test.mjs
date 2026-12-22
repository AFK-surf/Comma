import { test } from "node:test";
import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { promisify } from "node:util";
import {
  existsSync,
  mkdtempSync,
  mkdirSync,
  writeFileSync,
  readdirSync,
  readFileSync,
  rmSync,
  realpathSync,
  statSync,
  truncateSync,
  utimesSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

const run = promisify(execFile);
const script = fileURLToPath(
  new URL("../.github/actions/host-snapshot/host-snapshot.sh", import.meta.url),
);

test("the guests of a host share snapshots through its store", async () => {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "host snapshot-")));
  try {
    const shared = join(root, "cache");
    const store = join(shared, "comma-snapshots");
    mkdirSync(store, { recursive: true });
    const job = async (name, inputs) => {
      const home = join(root, name, "home");
      const temp = join(root, name, "temp");
      for (const dir of [home, temp]) mkdirSync(dir, { recursive: true });
      const output = join(temp, "output");
      writeFileSync(output, "");
      const { stdout } = await run("bash", [script], {
        env: {
          ...process.env,
          RUNNER_OS: "macOS",
          SYNCH_CACHE_SHARED_DIRECTORY: shared,
          RUNNER_TEMP: temp,
          GITHUB_WORKSPACE: join(root, name),
          GITHUB_OUTPUT: output,
          HOME: home,
          RESTORE_KEYS: "",
          ...inputs,
        },
      });
      const outputs = Object.fromEntries(
        readFileSync(output, "utf8")
          .trim()
          .split("\n")
          .map((line) => line.split("=")),
      );
      return { stdout, outputs };
    };
    const node = { FAMILY: "node", KEY: "node-24", PATHS: "tools/node" };
    const binary = join(root, "runner", node.PATHS);
    mkdirSync(join(binary, ".."), { recursive: true });
    writeFileSync(binary, "host");
    await job("runner", { ...node, MODE: "save" });
    writeFileSync(binary, "peer");
    const hit = await job("runner", { ...node, MODE: "restore", PEER_NODE_KEY: node.KEY });
    assert.equal(hit.outputs["cache-hit"], "true");
    assert.equal(readFileSync(binary, "utf8"), "peer");
    await job("runner", { ...node, MODE: "restore", PEER_NODE_KEY: "node-23" });
    assert.equal(readFileSync(binary, "utf8"), "host");
    const freshNode = { ...node, KEY: "node-25" };
    await job("runner", { ...freshNode, MODE: "save", PEER_NODE_KEY: freshNode.KEY });
    const miss = await job("runner", { ...freshNode, MODE: "restore", PEER_NODE_KEY: "" });
    assert.equal(miss.outputs["cache-hit"], "false");

    const macos = "clients/apps/electron/dist/native/macos";
    const files = [
      "CommaMenuBarHost.app/Contents/MacOS/CommaMenuBarHost",
      "comma-file-applications.node",
      "comma-font-families.node",
    ];
    const native = {
      FAMILY: "e2e-macos-native",
      KEY: "e2e-macos-native-v1-a",
      PATHS: files.map((file) => join(macos, file.split("/")[0])).join("\n"),
    };
    const dir = join(root, "native", macos);
    mkdirSync(join(dir, files[0], ".."), { recursive: true });
    for (const file of files) {
      writeFileSync(join(dir, file), file, { mode: 0o755 });
    }
    await job("native", { ...native, MODE: "save" });
    rmSync(dir, { recursive: true });
    await job("native", { ...native, MODE: "restore", KEY: "e2e-macos-native-v1-b" });
    assert.ok(!existsSync(dir));
    await job("native", { ...native, MODE: "restore" });
    for (const file of files) {
      assert.equal(readFileSync(join(dir, file), "utf8"), file);
    }
    assert.ok(statSync(join(dir, files[0])).mode & 0o100);

    const helperFamily = "electron-build-macos-helpers";
    const stage = join(root, "staged files");
    const guest = join(root, "new guest");
    const helpers = {
      FAMILY: helperFamily,
      KEY: "a".repeat(64),
      PATHS: "native\ndigest",
      MODE: "save",
      SNAPSHOT_ROOT: stage,
    };
    mkdirSync(join(stage, "native"), { recursive: true });
    mkdirSync(guest);
    writeFileSync(join(stage, "native", "helper"), "binary", { mode: 0o755 });
    const restore = () => job("reader", {
      ...helpers, MODE: "restore", SNAPSHOT_ROOT: guest,
    });
    await job("writer", helpers);
    assert.equal((await restore()).outputs["cache-hit"], "false");
    writeFileSync(join(stage, "digest"), "digest");
    const writers = await Promise.all(["one", "two"].map(name => job(name, helpers)));
    for (const writer of writers) assert.match(writer.stdout, /saved/);
    assert.equal((await restore()).outputs["cache-hit"], "true");
    assert.equal(readFileSync(join(guest, "native", "helper"), "utf8"), "binary");
    assert.ok(statSync(join(guest, "native", "helper")).mode & 0o100);
    const archive = join(store, `${(await run("uname", ["-s"])).stdout.trim()}-${(await run("uname", ["-m"])).stdout.trim()}`, helperFamily, helpers.KEY + ".tar");
    assert.equal(statSync(archive).mode & 0o777, 0o644);
    const legacy = join(root, "legacy");
    mkdirSync(legacy);
    await run("tar", ["-xf", archive, "-C", legacy]);
    assert.equal(readFileSync(join(legacy, "digest"), "utf8"), "digest");
    writeFileSync(join(legacy, "digest"), "legacy");
    await run("tar", ["-cf", archive, "-C", legacy, "native", "digest"]);
    const previous = readFileSync(archive);
    writeFileSync(join(legacy, "dd"), "#!/bin/sh\ncat >/dev/null\nexit 1\n", { mode: 0o755 });
    const failed = await job("writer", { ...helpers, PATH: legacy + ":" + process.env.PATH });
    assert.match(failed.stdout, /could not save/);
    assert.deepEqual(readdirSync(join(archive, "..")), [helpers.KEY + ".tar"]);
    assert.deepEqual(readFileSync(archive), previous);
    assert.equal((await restore()).outputs["cache-hit"], "true");
    assert.equal(readFileSync(join(guest, "digest"), "utf8"), "legacy");
    for (const PATHS of ["native/../digest", "/digest"]) {
      const invalid = await job("reader", {
        ...helpers, MODE: "restore", SNAPSHOT_ROOT: guest, PATHS,
      });
      assert.equal(invalid.outputs["cache-hit"], "false");
    }
    writeFileSync(archive, "bad tar");
    assert.equal((await restore()).outputs["cache-hit"], "false");
    await job("repair", helpers);
    assert.equal((await restore()).outputs["cache-hit"], "true");

    const sdk = join(root, "sdk");
    const save = async (key, content) => {
      mkdirSync(sdk, { recursive: true });
      writeFileSync(join(sdk, "tools"), content);
      return job("save", { MODE: "save", FAMILY: "sdk", KEY: key, PATHS: sdk });
    };
    assert.match((await save("sdk-v1-a", "a")).stdout, /saved sdk-v1-a/);
    assert.match(
      (await save("sdk-v1-a", "a")).stdout,
      /the store already has sdk-v1-a/,
    );

    // Another guest misses its exact key and takes the prefix's newest snapshot.
    rmSync(sdk, { recursive: true });
    const restored = await job("guest", {
      MODE: "restore",
      FAMILY: "sdk",
      KEY: "sdk-v1-b",
      RESTORE_KEYS: "sdk-v1-",
      PATHS: sdk,
    });
    assert.equal(restored.outputs["cache-hit"], "false");
    assert.equal(restored.outputs["matched-key"], "sdk-v1-a");
    assert.equal(readFileSync(join(sdk, "tools"), "utf8"), "a");
    const exact = await job("guest", {
      MODE: "restore",
      FAMILY: "sdk",
      KEY: "sdk-v1-a",
      PATHS: sdk,
    });
    assert.equal(exact.outputs["cache-hit"], "true");

    // Over the size limit, the least recently used snapshots go first.
    writeFileSync(join(store, "max-gb"), "0\n");
    assert.match(
      (await save("sdk-v1-b", "b")).stdout,
      /removed \S+sdk-v1-a\.tar[\s\S]*removed \S+sdk-v1-b\.tar/,
    );

    writeFileSync(join(store, "max-gb"), "100\n");
    const gradle = join(root, "build-cache-1");
    const originalEntry = "a".repeat(32);
    const newEntry = "b".repeat(32);
    mkdirSync(gradle);
    writeFileSync(join(gradle, originalEntry), "cached output");
    const gradleJob = (mode, key, restoreKeys = "", extraEnv = {}) =>
      job("gradle", {
        MODE: mode,
        FAMILY: "gradle-build",
        GITHUB_REF: "refs/heads/main",
        KEY: key,
        PATHS: gradle,
        RESTORE_KEYS: restoreKeys,
        ...extraEnv,
      });
    assert.match(
      (await gradleJob("save", "gradle-old")).stdout,
      /saved gradle-old/,
    );
    rmSync(gradle, { recursive: true });
    assert.equal(
      (await gradleJob("restore", "gradle-new", "gradle-old")).outputs[
        "matched-key"
      ],
      "gradle-old",
    );

    const platform = readdirSync(store, { withFileTypes: true }).find((entry) =>
      entry.isDirectory(),
    ).name;
    const family = join(store, platform, "gradle-build");

    // Gradle's bookkeeping changes on a hit. Only new or changed task output
    // needs a new archive.
    writeFileSync(join(gradle, "gc.properties"), "");
    writeFileSync(join(gradle, "build-cache-1.lock"), "updated lock");
    assert.match(
      (await gradleJob("save", "gradle-new")).stdout,
      /retained gradle-old/,
    );

    assert.equal(existsSync(join(family, "gradle-new.tar")), false);

    writeFileSync(join(gradle, newEntry), "new output");
    assert.match(
      (await gradleJob("save", "gradle-new")).stdout,
      /new or changed 1 of 2 entries \(10 of 23 bytes\)[\s\S]*saved gradle-new/,
    );
    rmSync(gradle, { recursive: true });
    await gradleJob("restore", "gradle-new");
    assert.equal(readFileSync(join(gradle, newEntry), "utf8"), "new output");

    // The prior archive can be evicted while Gradle runs.
    await gradleJob("restore", "gradle-evicted", "gradle-new");
    rmSync(join(family, "gradle-new.tar"));
    assert.match(
      (await gradleJob("save", "gradle-evicted")).stdout,
      /saved gradle-evicted/,
    );

    const wrappers = join(root, "wrappers");
    mkdirSync(wrappers);
    writeFileSync(
      join(wrappers, "touch"),
      `#!/bin/sh
for path in "$@"; do
  if [ "$path" = "$EVICT_ARCHIVE" ]; then
    mv "$path" "$path.evicted" || exit $?
  fi
done
exec /usr/bin/touch "$@"
`,
      { mode: 0o755 },
    );
    writeFileSync(
      join(wrappers, "stat"),
      `#!/bin/sh
/usr/bin/stat "$@" || exit $?
if { { [ "$1" = -f ] && [ "$2" = "%i %m %z %N" ]; } || { [ "$1" = -c ] && [ "$2" = "%i %Y %s %n" ]; }; } && [ -f "$EVICT_ARCHIVE" ]; then
  rm "$EVICT_ARCHIVE"
fi
`,
      { mode: 0o755 },
    );
    const evictDuring = (name) => ({
      PATH: `${wrappers}:${process.env.PATH}`,
      EVICT_ARCHIVE: join(family, `${name}.tar`),
    });

    rmSync(gradle, { recursive: true });
    const restoredBeforeEviction = await gradleJob(
      "restore",
      "gradle-evicted-on-restore",
      "gradle-evicted",
      evictDuring("gradle-evicted"),
    );
    assert.equal(
      restoredBeforeEviction.outputs["matched-key"],
      "gradle-evicted",
      restoredBeforeEviction.stdout,
    );
    assert.equal(readFileSync(join(gradle, newEntry), "utf8"), "new output");
    assert.equal(existsSync(join(family, "gradle-evicted.tar")), false);
    assert.match(
      (await gradleJob("save", "gradle-evicted-on-restore")).stdout,
      /saved gradle-evicted-on-restore/,
    );

    await gradleJob(
      "restore",
      "gradle-evicted-on-save",
      "gradle-evicted-on-restore",
    );
    assert.match(
      (
        await gradleJob(
          "save",
          "gradle-evicted-on-save",
          "",
          evictDuring("gradle-evicted-on-restore"),
        )
      ).stdout,
      /saved gradle-evicted-on-save/,
    );

    const variants = "gradle-build-v2-variants-";
    const base = `${variants}base`;
    const delta = join(family, "deltas", `${base}.tar`);
    rmSync(gradle, { recursive: true });
    mkdirSync(gradle);
    writeFileSync(join(gradle, originalEntry), "base output");
    assert.match((await gradleJob("save", base)).stdout, /saved .*variants-base/);

    rmSync(gradle, { recursive: true });
    await gradleJob("restore", `${variants}first`, variants);
    writeFileSync(join(gradle, newEntry), "delta output");
    assert.match(
      (await gradleJob("save", `${variants}first`)).stdout,
      /saved delta for .*variants-base/,
    );
    assert.equal(existsSync(delta), true);
    assert.equal(existsSync(join(family, `${variants}first.tar`)), false);

    rmSync(gradle, { recursive: true });
    const pullRequestRestore = await gradleJob("restore", `${variants}pr`, variants, {
      GITHUB_REF: "refs/pull/1/merge",
    });
    assert.match(pullRequestRestore.stdout, /applied delta for .*variants-base/);
    assert.equal(readFileSync(join(gradle, originalEntry), "utf8"), "base output");
    assert.equal(readFileSync(join(gradle, newEntry), "utf8"), "delta output");

    rmSync(gradle, { recursive: true });
    await gradleJob("restore", `${variants}second`, variants);
    writeFileSync(join(gradle, originalEntry), "updated base output");
    assert.match(
      (await gradleJob("save", `${variants}second`)).stdout,
      /saved delta for .*variants-base/,
    );
    rmSync(gradle, { recursive: true });
    await gradleJob("restore", `${variants}removed`, variants);
    assert.equal(readFileSync(join(gradle, originalEntry), "utf8"), "updated base output");
    assert.equal(readFileSync(join(gradle, newEntry), "utf8"), "delta output");
    rmSync(delta);
    assert.match(
      (await gradleJob("save", `${variants}removed`)).stdout,
      /saved delta for .*variants-base/,
    );
    rmSync(join(gradle, originalEntry));
    assert.match(
      (await gradleJob("save", `${variants}removed`)).stdout,
      /saved .*variants-removed/,
    );
    const compacted = join(family, `${variants}removed.tar`);
    assert.equal(existsSync(compacted), true);

    rmSync(gradle, { recursive: true });
    await gradleJob("restore", `${variants}lost-base`, `${variants}removed`);
    rmSync(compacted);
    assert.match(
      (await gradleJob("save", `${variants}lost-base`)).stdout,
      /saved .*variants-lost-base/,
    );

    const brokenBase = `${variants}broken-base`;
    const brokenBaseFile = join(family, `${brokenBase}.tar`);
    const brokenDelta = join(family, "deltas", `${brokenBase}.tar`);
    rmSync(gradle, { recursive: true });
    mkdirSync(gradle);
    writeFileSync(join(gradle, originalEntry), "complete base output");
    await gradleJob("save", brokenBase);
    rmSync(gradle, { recursive: true });
    await gradleJob("restore", `${variants}big-delta`, brokenBase);
    writeFileSync(join(gradle, newEntry), Buffer.alloc(128 * 1024, 0x5a));
    await gradleJob("save", `${variants}big-delta`);
    truncateSync(brokenDelta, statSync(brokenDelta).size - 48 * 1024);

    rmSync(gradle, { recursive: true });
    const repaired = `${variants}after-broken-delta`;
    const brokenRestore = await gradleJob("restore", repaired, brokenBase);
    assert.match(brokenRestore.stdout, /could not apply delta/);
    assert.equal(brokenRestore.outputs["cache-hit"], "false");
    assert.equal(readFileSync(join(gradle, originalEntry), "utf8"), "complete base output");
    assert.equal(existsSync(join(gradle, newEntry)), false);
    assert.match((await gradleJob("save", repaired)).stdout, /saved .*after-broken-delta/);
    rmSync(gradle, { recursive: true });
    const fresh = await job("fresh-gradle-guest", {
      MODE: "restore",
      FAMILY: "gradle-build",
      KEY: repaired,
      PATHS: gradle,
    });
    assert.equal(fresh.outputs["cache-hit"], "true");
    assert.equal(readFileSync(join(gradle, originalEntry), "utf8"), "complete base output");
    assert.equal(existsSync(join(gradle, newEntry)), false);

    // The base alone takes up the budget. Evicting it frees the paired delta too.
    truncateSync(brokenBaseFile, 1024 ** 3);
    utimesSync(brokenBaseFile, new Date(0), new Date(0));
    writeFileSync(join(store, "max-gb"), "1\n");
    await gradleJob("save", `${variants}after-eviction`);
    assert.equal(existsSync(brokenBaseFile), false);
    assert.equal(existsSync(brokenDelta), false);

    // The release shard keeps a delta as the variants shard does.
    for (const prefix of ["gradle-build-v2-release-"]) {
      const prefixBase = join(family, `${prefix}base.tar`);
      const prefixDelta = join(family, "deltas", `${prefix}base.tar`);
      await gradleJob("save", `${prefix}base`);
      rmSync(gradle, { recursive: true });
      await gradleJob("restore", `${prefix}next`, prefix);
      writeFileSync(join(gradle, newEntry), `${prefix} output`);
      assert.match(
        (await gradleJob("save", `${prefix}next`)).stdout,
        new RegExp(`saved delta for ${prefix}base`),
      );
      assert.equal(existsSync(prefixDelta), true);
      assert.equal(existsSync(join(family, `${prefix}next.tar`)), false);

      rmSync(gradle, { recursive: true });
      const pullRequest = await gradleJob("restore", `${prefix}pr`, prefix, {
        GITHUB_REF: "refs/pull/1/merge",
      });
      assert.equal(pullRequest.outputs["matched-key"], `${prefix}base`);
      assert.equal(readFileSync(join(gradle, newEntry), "utf8"), `${prefix} output`);

      truncateSync(prefixBase, 1024 ** 3);
      utimesSync(prefixBase, new Date(0), new Date(0));
      await gradleJob("save", `${prefix}after-eviction`);
      assert.equal(existsSync(prefixBase), false);
      assert.equal(existsSync(prefixDelta), false);
    }

    // A v2 save removes the v1 snapshots and deltas of its own shard only.
    const v1 = (name) => join(family, `gradle-build-v1-${name}.tar`);
    const v1Delta = (name) => join(family, "deltas", `gradle-build-v1-${name}.tar`);
    for (const name of ["release-7-1", "unit-test-7-1", "lint-7-1"]) {
      writeFileSync(v1(name), "v1 snapshot");
    }
    writeFileSync(v1Delta("release-7-1"), "v1 delta");
    assert.match(
      (await gradleJob("save", "gradle-build-v2-unit-test-8-1")).stdout,
      /removed .*gradle-build-v1-unit-test-7-1\.tar/,
    );
    assert.equal(existsSync(v1("unit-test-7-1")), false);
    assert.equal(existsSync(v1("release-7-1")), true);
    assert.equal(existsSync(v1Delta("release-7-1")), true);
    await gradleJob("save", "gradle-build-v2-release-8-1");
    assert.equal(existsSync(v1("release-7-1")), false);
    assert.equal(existsSync(v1Delta("release-7-1")), false);
    assert.equal(existsSync(v1("lint-7-1")), true);

    // Without the store, nothing is restored or saved.
    rmSync(store, { recursive: true });
    const none = await job("guest", {
      MODE: "restore",
      FAMILY: "sdk",
      KEY: "sdk-v1-a",
      PATHS: sdk,
    });
    assert.match(none.stdout, /no snapshot store on this runner/);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("native checks reuse only complete matching SwiftPM builds from main pushes", async (t) => {
  const cwd = realpathSync(mkdtempSync(join(tmpdir(), "swift builds-")));
  t.after(() => rmSync(cwd, { recursive: true, force: true }));
  const helper = "systems/station/computer-use/native/macos/ComputerUseHost";
  const apps = "clients/apps/electron/native/macos/MacAppsHost";
  const vendor = "systems/station/vendor/serve-sim";
  const store = join(cwd, "comma-snapshots");
  mkdirSync(store);
  for (const tool of ["xcodebuild", "sw_vers", "xcrun"]) {
    writeFileSync(join(cwd, tool), '#!/bin/sh\necho "$0 $*"\n', { mode: 0o755 });
  }
  writeFileSync(join(cwd, "swift"), '#!/bin/sh\necho "$SWIFT_VERSION"\n', { mode: 0o755 });
  await run("git", ["init", "-q"], { cwd });
  const inputs = [
    helper + "/Package.swift",
    helper + "/Sources/main.swift",
    vendor + "/Sources/Sim.swift",
    apps + "/Package.resolved",
    apps + "/Info.plist",
  ];
  const track = async (file, data) => {
    mkdirSync(join(cwd, file, ".."), { recursive: true });
    writeFileSync(join(cwd, file), data);
    await run("git", ["add", file], { cwd });
  };
  for (const file of inputs) await track(file, "original");
  const snapshot = (mode, family, env = {}) =>
    run("bash", [join(script, "..", "computer-use.sh"), mode, family], {
      cwd,
      env: {
        ...process.env,
        PATH: cwd + ":" + process.env.PATH,
        RUNNER_OS: "macOS",
        RUNNER_TEMP: cwd,
        SYNCH_CACHE_SHARED_DIRECTORY: cwd,
        GITHUB_REF: "refs/heads/main",
        GITHUB_EVENT_NAME: "push",
        SWIFT_VERSION: "6.2",
        ...env,
      },
    });
  for (const [family, pkg] of [["computer-use-host", helper], ["mac-apps-host", apps]]) {
    const build = join(cwd, pkg, ".build");
    const output = join(build, "compiled");
    const restore = (env) => snapshot("restore", family, env);
    await restore();
    assert.ok(!existsSync(build));
    mkdirSync(build);
    writeFileSync(output, "product");
    for (const env of [
      { GITHUB_REF: "refs/heads/garden-mq/1", GITHUB_EVENT_NAME: "workflow_dispatch" },
      { GITHUB_REF: "refs/heads/feature" },
      { GITHUB_EVENT_NAME: "pull_request" },
      { GITHUB_EVENT_NAME: "workflow_dispatch" },
    ]) {
      await snapshot("save", family, env);
      assert.ok(!readdirSync(store, { recursive: true }).includes(family));
    }
    await snapshot("save", family);
    rmSync(build, { recursive: true });
    await restore({ GITHUB_REF: "refs/heads/garden-mq/1", GITHUB_EVENT_NAME: "workflow_dispatch" });
    assert.equal(readFileSync(output, "utf8"), "product");
    writeFileSync(output, "changed after hit");
    await snapshot("save", family);
    rmSync(build, { recursive: true });
    await restore({ SWIFT_VERSION: "6.3" });
    assert.ok(!existsSync(build));
    for (const file of inputs.filter((file) => file.startsWith(apps) === (pkg === apps))) {
      await track(file, "changed");
      await restore();
      assert.ok(!existsSync(build), file);
      await track(file, "original");
    }
    await restore();
    assert.equal(readFileSync(output, "utf8"), "product");
  }
});
