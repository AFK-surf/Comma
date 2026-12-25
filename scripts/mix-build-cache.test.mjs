import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import {
  existsSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readlinkSync,
  rmSync,
  statSync,
  symlinkSync,
  utimesSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import test from "node:test";
import { mirror, prune, restore, save } from "./mix-build-cache.mjs";

const tool = join(import.meta.dirname, "mix-build-cache.mjs");
const run = (...args) => {
  const result = spawnSync(process.execPath, [tool, ...args], { encoding: "utf8" });
  assert.equal(result.status, 0, result.stderr);
  return result.stdout;
};

function put(path, content, mtimeSeconds) {
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, content);
  if (mtimeSeconds !== undefined) utimesSync(path, mtimeSeconds, mtimeSeconds);
}

// In whole milliseconds, as the cache keeps them.
const mtime = (path) => Math.floor(statSync(path).mtimeMs);

const FIRST_BUILD = 1_700_000_000_123;
const SECOND_BUILD = FIRST_BUILD + 60_000;

// One image build at the time `now`: COPY writes the sources with new mtimes
// into a fresh tree that holds the image's own build directory, then the build
// runs between restore and save.
function imageBuild(root, sources, compile, now = FIRST_BUILD) {
  const app = join(root, "app");
  const resources = join(root, "resources");
  rmSync(app, { recursive: true, force: true });
  rmSync(resources, { recursive: true, force: true });
  put(join(app, "_build/prod/lib/dep/ebin/dep.beam"), "dep", 1_000);
  put(join(app, "deps/dep/mix.exs"), "dep");
  mkdirSync(resources);
  // COPY's mtime, older than the restore.
  const copied = 1_500;
  for (const [path, content] of Object.entries(sources))
    put(join(root, path), content, copied);
  const cache = join(root, "cache/key");
  restore(cache, join(app, "_build"), [app, resources], now);
  compile(app);
  save(cache, join(app, "_build"));
  return app;
}

test("an unchanged source keeps the mtime of the build that compiled it", () => {
  const root = mkdtempSync(join(tmpdir(), "mix-build-cache-"));
  try {
    imageBuild(
      root,
      {
        "app/apps/a/lib/a.ex": "a1",
        "app/apps/b/lib/b.ex": "b1",
        "resources/catalog.json": "c1",
      },
      // Compiled in the millisecond of the restore, the closest a build can be.
      (app) =>
        put(join(app, "_build/prod/lib/a/ebin/a.beam"), "a1", (FIRST_BUILD + 0.5) / 1000)
    );
    assert.equal(
      mtime(join(root, "app/apps/a/lib/a.ex")),
      FIRST_BUILD,
      "a new source gets the restore time"
    );

    const second = imageBuild(
      root,
      {
        "app/apps/a/lib/a.ex": "a1",
        "app/apps/b/lib/b.ex": "b2",
        "app/apps/new/lib/new.ex": "n1",
        "resources/catalog.json": "c1",
      },
      (app) => {
        // The compiler sees the previous build and the source mtimes.
        assert.equal(
          readFileSync(join(app, "_build/prod/lib/a/ebin/a.beam"), "utf8"),
          "a1"
        );
        const beam = mtime(join(app, "_build/prod/lib/a/ebin/a.beam"));
        assert.equal(beam, FIRST_BUILD, "the build keeps its mtime");
        assert.equal(
          mtime(join(app, "apps/a/lib/a.ex")),
          FIRST_BUILD,
          "unchanged source is not stale"
        );
        assert.equal(
          mtime(join(app, "apps/b/lib/b.ex")),
          SECOND_BUILD,
          "changed source is stale"
        );
        assert.equal(
          mtime(join(app, "apps/new/lib/new.ex")),
          SECOND_BUILD,
          "new source is stale"
        );
      },
      SECOND_BUILD
    );
    assert.equal(mtime(join(second, "apps/a/lib/a.ex")), FIRST_BUILD);
    assert.equal(mtime(join(root, "resources/catalog.json")), FIRST_BUILD);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("a copy of a copy keeps every millisecond", () => {
  const root = mkdtempSync(join(tmpdir(), "mix-build-cache-"));
  try {
    const all = Array.from({ length: 1000 }, (_, i) => FIRST_BUILD + i);
    for (const ms of all) put(join(root, "a", `${ms}`), "", (ms + 0.5) / 1000);
    mirror(join(root, "a"), join(root, "b"));
    mirror(join(root, "b"), join(root, "c"));
    assert.deepEqual(
      all.map((ms) => mtime(join(root, "c", `${ms}`))),
      all
    );
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("restore makes the build directory the saved one, except the release", () => {
  const root = mkdtempSync(join(tmpdir(), "mix-build-cache-"));
  try {
    imageBuild(root, { "app/apps/a/lib/a.ex": "a1" }, (app) => {
      put(join(app, "_build/prod/lib/a/ebin/a.beam"), "a1", 2_000);
      put(join(app, "_build/prod/lib/a/ebin/old.beam"), "old");
      put(join(app, "_build/prod/lib/a/priv/nif.so"), "nif");
      symlinkSync("../../../../apps/a/priv", join(app, "_build/prod/lib/a/link"));
      put(join(app, "_build/prod/rel/comma/bin/comma"), "release");
      put(join(app, "_build/prod/rel/comma/lib/a-1/ebin/a.beam"), "a1");
    });
    const cache = join(root, "cache/key/build/prod");
    assert.equal(existsSync(join(cache, "rel")), false, "the release is not cached");
    assert.equal(mtime(join(cache, "lib/a/ebin/a.beam")), 2_000_000);

    imageBuild(root, { "app/apps/a/lib/a.ex": "a2" }, (app) => {
      const lib = join(app, "_build/prod/lib/a");
      assert.equal(readFileSync(join(lib, "ebin/old.beam"), "utf8"), "old");
      assert.equal(readlinkSync(join(lib, "link")), "../../../../apps/a/priv");
      assert.equal(mtime(join(lib, "ebin/a.beam")), 2_000_000);
      // The compiler removes a module and the release is written again.
      rmSync(join(lib, "ebin/old.beam"));
      put(join(app, "_build/prod/rel/comma/bin/comma"), "release 2");
    });
    assert.equal(existsSync(join(cache, "lib/a/ebin/old.beam")), false);
    assert.equal(existsSync(join(cache, "lib/dep/ebin/dep.beam")), true);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("a build that did not save leaves the next build without the cache", () => {
  const root = mkdtempSync(join(tmpdir(), "mix-build-cache-"));
  try {
    imageBuild(root, { "app/apps/a/lib/a.ex": "a1" }, (app) =>
      put(join(app, "_build/prod/lib/a/ebin/a.beam"), "a1")
    );
    const cache = join(root, "cache/key");
    const app = join(root, "app");
    // A failed build: restore ran, the build failed, save did not run.
    put(join(app, "apps/a/lib/a.ex"), "a-broken");
    run("restore", cache, join(app, "_build"), app);

    // A save interrupted after it removed the committed state.
    rmSync(join(cache, "sources.json"));
    rmSync(app, { recursive: true, force: true });
    put(join(app, "apps/a/lib/a.ex"), "a1", 1_000);
    put(join(app, "_build/prod/lib/dep/ebin/dep.beam"), "dep", 1_000);
    const out = run("restore", cache, join(app, "_build"), app);
    assert.match(out, /empty, 0 unchanged and 1 changed/);
    assert.equal(existsSync(join(app, "_build/prod/lib/a/ebin/a.beam")), false);
    assert.ok(mtime(join(app, "apps/a/lib/a.ex")) > 1_000_000);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("save without restore fails", () => {
  const root = mkdtempSync(join(tmpdir(), "mix-build-cache-"));
  try {
    mkdirSync(join(root, "build"));
    const result = spawnSync(
      process.execPath,
      [tool, "save", join(root, "cache"), join(root, "build")],
      {
        encoding: "utf8",
      }
    );
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /no restored source state/);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("prune keeps the current key and the most recently used others", () => {
  const root = mkdtempSync(join(tmpdir(), "mix-build-cache-"));
  try {
    for (const [name, seconds] of [
      ["old", 1_000],
      ["recent", 3_000],
      ["older", 2_000],
      ["current", 500],
    ]) {
      put(join(root, name, "file"), name);
      utimesSync(join(root, name), seconds, seconds);
    }
    prune(root, "current", 2);
    assert.deepEqual(
      ["current", "old", "older", "recent"].filter((name) =>
        existsSync(join(root, name))
      ),
      ["current", "recent"]
    );
    assert.ok(lstatSync(join(root, "current")).mtimeMs > 3_000_000);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("--apps caches umbrella apps and preserves fresh non-umbrella deps across config.exs edits", () => {
  const root = mkdtempSync(join(tmpdir(), "mix-build-cache-"));
  try {
    const cache = join(root, "cache/key");
    const app = join(root, "app");
    const appsDir = join(app, "apps");
    const configFile = join(app, "config/config.exs");
    const buildDir = join(app, "_build");

    // Build 1: umbrella app `alpha` (+ `beta` with custom `:app` name) and non-umbrella dep `mime`.
    put(join(appsDir, "alpha/mix.exs"), 'def project, do: [app: :alpha]');
    put(join(appsDir, "alpha/lib/alpha.ex"), "alpha1", 1_500);
    put(join(appsDir, "beta_dir/mix.exs"), 'def project, do: [app: :beta]');
    put(join(appsDir, "beta_dir/lib/beta.ex"), "beta1", 1_500);
    put(configFile, "config :mime, :types, %{a: 1}", 1_500);
    put(join(buildDir, "prod/lib/mime/ebin/Elixir.MIME.beam"), "mime-v1", 2_000);
    put(join(buildDir, "prod/lib/salix_verified_kernel/ebin/k.beam"), "vk-v1", 2_000);

    run("restore", "--apps", appsDir, cache, buildDir, join(app, "config"), appsDir);
    const alphaFirstMtime = mtime(join(appsDir, "alpha/lib/alpha.ex"));
    put(join(buildDir, "prod/lib/alpha/ebin/alpha.beam"), "alpha-beam-1", 2_500);
    put(join(buildDir, "prod/lib/beta/ebin/beta.beam"), "beta-beam-1", 2_500);
    put(join(buildDir, "prod/consolidated/Elixir.Inspect.beam"), "cons-1", 2_500);
    put(join(buildDir, "prod/.mix/compile.lock"), "lock-1", 2_500);
    run("save", "--apps", appsDir, cache, buildDir);

    assert.equal(existsSync(join(cache, "build/prod/lib/alpha/ebin/alpha.beam")), true);
    assert.equal(existsSync(join(cache, "build/prod/lib/beta/ebin/beta.beam")), true);
    assert.equal(existsSync(join(cache, "build/prod/consolidated/Elixir.Inspect.beam")), true);
    assert.equal(existsSync(join(cache, "build/prod/.mix/compile.lock")), true);
    assert.equal(existsSync(join(cache, "build/prod/lib/mime")), false);
    assert.equal(existsSync(join(cache, "build/prod/lib/salix_verified_kernel")), false);

    // Build 2: config.exs changes and the deps layer compiled a brand-new `mime` + `new_dep`,
    // while `alpha` and `beta` sources are unchanged.
    rmSync(buildDir, { recursive: true, force: true });
    put(join(appsDir, "alpha/lib/alpha.ex"), "alpha1", 1_600);
    put(join(appsDir, "beta_dir/lib/beta.ex"), "beta1", 1_600);
    put(configFile, "config :mime, :types, %{b: 2}", 1_600);
    put(join(buildDir, "prod/lib/mime/ebin/Elixir.MIME.beam"), "mime-v2", 3_000);
    put(join(buildDir, "prod/lib/salix_verified_kernel/ebin/k.beam"), "vk-v2", 3_000);
    put(join(buildDir, "prod/lib/new_dep/ebin/n.beam"), "new-dep", 3_000);

    const out = run(
      "restore",
      "--apps",
      appsDir,
      cache,
      buildDir,
      join(app, "config"),
      appsDir
    );
    assert.match(out, /restored, 4 unchanged and 1 changed/);

    // Fresh non-umbrella deps are preserved (neither overwritten nor deleted).
    assert.equal(
      readFileSync(join(buildDir, "prod/lib/mime/ebin/Elixir.MIME.beam"), "utf8"),
      "mime-v2"
    );
    assert.equal(
      readFileSync(
        join(buildDir, "prod/lib/salix_verified_kernel/ebin/k.beam"),
        "utf8"
      ),
      "vk-v2"
    );
    assert.equal(
      readFileSync(join(buildDir, "prod/lib/new_dep/ebin/n.beam"), "utf8"),
      "new-dep"
    );
    // Umbrella apps and consolidated/.mix are restored incrementally; unchanged source keeps old mtime.
    assert.equal(
      readFileSync(join(buildDir, "prod/lib/alpha/ebin/alpha.beam"), "utf8"),
      "alpha-beam-1"
    );
    assert.equal(
      readFileSync(join(buildDir, "prod/lib/beta/ebin/beta.beam"), "utf8"),
      "beta-beam-1"
    );
    assert.equal(
      readFileSync(join(buildDir, "prod/consolidated/Elixir.Inspect.beam"), "utf8"),
      "cons-1"
    );
    assert.equal(mtime(join(appsDir, "alpha/lib/alpha.ex")), alphaFirstMtime);
    assert.ok(mtime(configFile) > alphaFirstMtime, "changed config.exs is marked stale");
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});
