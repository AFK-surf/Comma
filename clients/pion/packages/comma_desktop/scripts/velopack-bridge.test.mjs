import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { vpkEnvironment } from "./velopack-bridge-env.mjs";

const scriptsDir = dirname(fileURLToPath(import.meta.url));
const bridge = join(scriptsDir, "velopack-bridge.mjs");

// A scratch directory with a `vpk` on PATH that only records the arguments it was given.
function scratch() {
  // (real path: on macOS the temporary folder is behind a symbolic link, and the bridge resolves against its cwd)
  const dir = realpathSync(mkdtempSync(join(tmpdir(), "velopack-bridge-")));
  const bin = join(dir, "bin");
  mkdirSync(bin);
  const record = join(dir, "vpk-args.json");
  writeFileSync(
    join(bin, "vpk"),
    `#!/usr/bin/env node\nrequire("fs").writeFileSync(${JSON.stringify(record)}, JSON.stringify(process.argv.slice(2)));\n` +
      `require("fs").writeFileSync(${JSON.stringify(record + ".env")}, JSON.stringify(Object.keys(process.env)));\n`
  );
  chmodSync(join(bin, "vpk"), 0o755);
  return { dir, bin, record };
}

function file(path, content) {
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, content);
}

function macApp(root, identity) {
  const app = join(root, "Comma Staging.app");
  file(join(app, "Contents/MacOS/comma_desktop"), "");
  file(join(app, "Contents/Resources/build.json"), JSON.stringify({ version: "1.1.0", versionCode: 3, channel: "staging", feedBase: "", ...(identity ? { identity } : {}) }));
  return app;
}

// A Windows program folder of an inheriting build (package-win.ps1 -Identity inherit) on `channel`.
function winApp(root, channel) {
  const app = join(root, "program");
  file(join(app, channel === "prod" ? "comma.exe" : "comma-staging.exe"), "");
  file(join(app, "resources/build.json"), JSON.stringify({ version: "2.0.0-pion.1", versionCode: 1, channel, feedBase: "", identity: "inherit" }));
  return app;
}

function run(s, args, env = {}) {
  const r = spawnSync(process.execPath, [bridge, ...args], {
    cwd: s.dir,
    env: { PATH: `${s.bin}:${process.env.PATH}`, ...env },
    encoding: "utf8",
  });
  const vpk = existsSync(s.record) ? JSON.parse(readFileSync(s.record, "utf8")) : null;
  const vpkEnv = existsSync(s.record + ".env") ? JSON.parse(readFileSync(s.record + ".env", "utf8")) : null;
  return { status: r.status, stderr: r.stderr, vpk, vpkEnv };
}

function value(args, name) {
  const at = args.indexOf(name);
  return at >= 0 ? args[at + 1] : undefined;
}

// What vpk is never handed: a command or option that sends a release anywhere, or anything of notarizing.
// (vpk's own options are proved by running the real vpk: velopack-bridge-matrix.sh.)
function assertLocalOnly(args) {
  assert.ok(args.includes("pack"));
  for (const a of args) assert.ok(!/^(upload|publish|deploy)$|^--(publish|upload|token|url|repoUrl|bucket|endpoint|notar)/i.test(a), `no upload: ${a}`);
}

test("velopack-bridge: a build of its own identity is refused, and vpk is never run", () => {
  const s = scratch();
  try {
    for (const identity of [undefined, "own"]) {
      const app = macApp(join(s.dir, identity ?? "none"), identity);
      const r = run(s, ["--app", app, "--version", "1.1.0", "--out", "out"]);
      assert.equal(r.status, 2);
      assert.match(r.stderr, /not an inheriting build/);
      assert.equal(r.vpk, null);
    }
  } finally {
    rmSync(s.dir, { recursive: true, force: true });
  }
});

test("velopack-bridge: the command line is read strictly, before vpk runs", () => {
  const s = scratch();
  try {
    macApp(s.dir, "inherit");
    const signing = { COMMA_MACOS_SIGN: "1", COMMA_MACOS_SIGN_IDENTITY: "ABCDEF", COMMA_MACOS_KEYCHAIN: "/k.keychain" };
    for (const args of [
      // (an option as another's value: the review's `--out --notarize`)
      ["--app", "Comma Staging.app", "--version", "1.1.0", "--out", "--notarize"],
      ["--app", "Comma Staging.app", "--version", "1.1.0", "--out"],
      ["--app", "Comma Staging.app", "--version", "1.1.0", "--out", ""],
      ["--app", "Comma Staging.app", "--version", "1.1.0", "--out", "out", "--notarize"],
      ["--app", "Comma Staging.app", "--version", "1.1.0", "--out", "out", "--out", "out2"],
      ["--app", "Comma Staging.app", "--out", "out"],
      ["--app", "Comma Staging.app", "--version", "--out", "out"],
    ]) {
      const r = run(s, args, signing);
      assert.equal(r.status, 2, args.join(" "));
      assert.equal(r.vpk, null, `vpk not run: ${args.join(" ")}`);
    }
  } finally {
    rmSync(s.dir, { recursive: true, force: true });
  }
});

test("velopack-bridge: relative paths are handed on absolute, nothing is published or notarized, and no VPK_ reaches vpk", () => {
  const s = scratch();
  try {
    macApp(s.dir, "inherit");
    const signing = { COMMA_MACOS_SIGN: "1", COMMA_MACOS_SIGN_IDENTITY: "ABCDEF", COMMA_MACOS_KEYCHAIN: "/k.keychain" };
    const r = run(s, ["--app", "Comma Staging.app", "--version", "1.1.0-pion.1", "--out", "out"], {
      ...signing,
      // (vpk reads any option it is not given from VPK_<OPTION>: none of the caller's reaches it)
      VPK_NOTARY_PROFILE: "from-the-shell",
      VPK_NO_INST: "false",
      VPK_CHANNEL: "prod",
      // (the .NET host's own: kept, per architecture too)
      DOTNET_ROOT_ARM64: "/opt/dotnet",
    });
    assert.equal(r.status, 0, r.stderr);
    assertLocalOnly(r.vpk);
    assert.ok(r.vpk.includes("--skip-updates"), "vpk asks for no update of itself");
    assert.ok(r.vpk.includes(join(s.dir, "Comma Staging.app")), "the app's absolute path");
    assert.ok(r.vpk.includes(join(s.dir, "out")), "the output's absolute path");
    assert.ok(!r.vpk.includes("Comma Staging.app") && !r.vpk.includes("out"), "no relative path");
    assert.deepEqual(r.vpkEnv.filter((k) => k.startsWith("VPK_")), [], "no VPK_ variable");
    assert.ok(r.vpkEnv.includes("DOTNET_ROOT_ARM64"), "the .NET host finds .NET");
  } finally {
    rmSync(s.dir, { recursive: true, force: true });
  }
});

test("velopack-bridge: a Windows package names the channel's own AppUserModelID for its shortcuts; a Mac package none", () => {
  const s = scratch();
  try {
    // (the id the program gives its process: Velopack's default, velopack.<packId>, is no process's, and a shortcut
    // with it is a second taskbar button beside the running window)
    for (const [channel, id, exe] of [["staging", "surf.comma.desktop.staging", "comma-staging.exe"], ["prod", "surf.comma.desktop", "comma.exe"]]) {
      const r = run(s, ["--app", winApp(join(s.dir, channel), channel), "--version", "2.0.0-pion.1", "--out", `out-${channel}`]);
      assert.equal(r.status, 0, r.stderr);
      assert.equal(value(r.vpk, "--aumid"), id);
      assert.equal(value(r.vpk, "--packId"), id);
      assert.equal(value(r.vpk, "--mainExe"), exe);
    }
    const mac = run(s, ["--app", macApp(join(s.dir, "mac"), "inherit"), "--version", "2.0.0-pion.1", "--out", "out-mac"]);
    assert.equal(mac.status, 0, mac.stderr);
    assert.ok(!mac.vpk.includes("--aumid"), "no --aumid on a Mac package");
  } finally {
    rmSync(s.dir, { recursive: true, force: true });
  }
});

test("velopack-bridge: vpk's environment drops every VPK_ and keeps what runs it, by name without case on Windows", () => {
  const env = {
    Path: "C:\\Windows",
    dotnet_root_x64: "C:\\dotnet",
    DOTNET_ROOT: "/usr/share/dotnet",
    SystemRoot: "C:\\Windows",
    VPK_NOTARY_PROFILE: "from-the-shell",
    vpk_sign_app_identity: "from-the-shell",
    Vpk_Channel: "prod",
    COMMA_MACOS_SIGN_IDENTITY: "not for vpk",
  };
  assert.deepEqual(vpkEnvironment(env, "win32"), {
    Path: "C:\\Windows",
    dotnet_root_x64: "C:\\dotnet",
    DOTNET_ROOT: "/usr/share/dotnet",
    SystemRoot: "C:\\Windows",
  });
  // (elsewhere names have case: `Path` and a lower-case root are not the variables the system and .NET read)
  assert.deepEqual(vpkEnvironment(env, "darwin"), { DOTNET_ROOT: "/usr/share/dotnet" });
  assert.deepEqual(vpkEnvironment({ PATH: "/usr/bin", HOME: "/Users/lin", DOTNET_ROOT_ARM64: "/opt/dotnet", VPK_KEYCHAIN: "/k" }, "darwin"), {
    PATH: "/usr/bin",
    HOME: "/Users/lin",
    DOTNET_ROOT_ARM64: "/opt/dotnet",
  });
});
