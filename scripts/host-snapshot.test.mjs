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
if [ "$1" = -f ] && [ "$2" = "%i %m %z %N" ] && [ -f "$EVICT_ARCHIVE" ]; then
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

    const variants = "gradle-build-v1-variants-";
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

    const release = "gradle-build-v1-release-";
    const releaseBase = join(family, `${release}base.tar`);
    const releaseDelta = join(family, "deltas", `${release}base.tar`);
    await gradleJob("save", `${release}base`);
    rmSync(gradle, { recursive: true });
    await gradleJob("restore", `${release}next`, release);
    writeFileSync(join(gradle, newEntry), "release output");
    await gradleJob("save", `${release}next`);
    assert.equal(existsSync(releaseDelta), true);
    assert.equal(existsSync(join(family, `${release}next.tar`)), false);

    rmSync(gradle, { recursive: true });
    const releasePR = await gradleJob("restore", `${release}pr`, release, {
      GITHUB_REF: "refs/pull/1/merge",
    });
    assert.equal(releasePR.outputs["matched-key"], `${release}base`);
    assert.equal(readFileSync(join(gradle, newEntry), "utf8"), "release output");

    truncateSync(releaseBase, 1024 ** 3);
    utimesSync(releaseBase, new Date(0), new Date(0));
    await gradleJob("save", `${release}after-eviction`);
    assert.equal(existsSync(releaseBase), false);
    assert.equal(existsSync(releaseDelta), false);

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
