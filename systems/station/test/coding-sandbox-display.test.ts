// Coding sandbox on-demand Xvfb display (:99): cold start leaves the display off across headless runs, and the first
// headed browser launch or Task screen view starts it once, concurrently and idempotently.
import assert from "node:assert/strict";
import { execFile, spawnSync } from "node:child_process";
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { test, type TestContext } from "node:test";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";
import { ensureSandboxDisplay, LinuxDesktop } from "../src/screens/linux-desktop.ts";
import { fakeX11Tools } from "./linux-screen-fakes.ts";

const run = promisify(execFile);
const HERE = dirname(fileURLToPath(import.meta.url));
const CODING_SANDBOX_DIR = resolve(HERE, "../../runtime-images/coding-sandbox");
const ENSURE_DISPLAY = join(CODING_SANDBOX_DIR, "comma-ensure-display");
const CHROMIUM_WRAPPER = join(CODING_SANDBOX_DIR, "comma-chromium");

function makeFakeDisplayEnv(t: TestContext, delayMs = 0) {
  const dir = mkdtempSync(join(tmpdir(), "comma-display-test-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const bin = join(dir, "bin");
  const x11Dir = join(dir, "x11-unix");
  const lockDir = join(dir, "lock");
  const x99Lock = join(dir, "X99-lock");
  const logFile = join(dir, "display.log");
  const systemdDir = join(dir, "no-systemd");
  const startsFile = join(dir, "xvfb-starts");
  const pidFile = join(dir, "xvfb.pid");
  const readyFile = join(dir, "xvfb.ready");
  mkdirSync(bin, { recursive: true });

  const xvfb = join(bin, "Xvfb");
  writeFileSync(
    xvfb,
    `#!${process.execPath}
const fs = require("node:fs");
const net = require("node:net");
const path = require("node:path");
const socket = path.join(process.env.COMMA_X11_UNIX_DIR, "X99");
fs.appendFileSync(process.env.TEST_STARTS_FILE, process.pid + "\\n");
fs.writeFileSync(process.env.COMMA_X99_LOCK, String(process.pid) + "\\n");
fs.writeFileSync(process.env.TEST_PID_FILE, String(process.pid));
const start = () => {
  try { fs.rmSync(socket, { force: true }); } catch {}
  const server = net.createServer();
  server.listen(socket, () => {
    fs.writeFileSync(process.env.TEST_READY_FILE, "1280 720\\n");
  });
  process.on("SIGTERM", () => server.close(() => process.exit(0)));
};
setTimeout(start, Number(process.env.TEST_DELAY_MS || "0"));
`,
  );
  chmodSync(xvfb, 0o755);

  const xdotool = join(bin, "xdotool");
  writeFileSync(
    xdotool,
    `#!/bin/sh
if [ "$1" = "getdisplaygeometry" ]; then
  [ -S "$COMMA_X11_UNIX_DIR/X99" ] && [ -r "$TEST_READY_FILE" ] || exit 1
  cat "$TEST_READY_FILE"
  exit 0
fi
exit 1
`,
  );
  chmodSync(xdotool, 0o755);

  const env: NodeJS.ProcessEnv = {
    ...process.env,
    PATH: `${bin}:${process.env.PATH ?? "/usr/bin:/bin"}`,
    DISPLAY: ":99",
    XDG_SESSION_TYPE: "x11",
    WAYLAND_DISPLAY: "",
    COMMA_X11_UNIX_DIR: x11Dir,
    COMMA_X99_LOCK: x99Lock,
    COMMA_DISPLAY_LOCK_DIR: lockDir,
    COMMA_DISPLAY_LOG: logFile,
    COMMA_SYSTEMD_DIR: systemdDir,
    COMMA_DISPLAY_WAIT_STEPS: "80",
    TEST_STARTS_FILE: startsFile,
    TEST_PID_FILE: pidFile,
    TEST_READY_FILE: readyFile,
    TEST_DELAY_MS: String(delayMs),
  };

  t.after(() => {
    try {
      const pid = Number(readFileSync(pidFile, "utf8").trim());
      if (Number.isInteger(pid) && pid > 0) process.kill(pid, "SIGTERM");
    } catch {}
  });

  return { dir, bin, x11Dir, lockDir, x99Lock, startsFile, pidFile, readyFile, env };
}

test("LinuxDesktop starts the sandbox display only when opened for X11, never at construction or on Wayland", async (t) => {
  const dir = mkdtempSync(join(tmpdir(), "comma-linux-desktop-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const fake = fakeX11Tools();
  t.after(() => fake.done());

  let ensured = 0;
  let displayUp = false;
  // Make xdotool fail until ensureDisplay runs, proving open() waits for ensureDisplay before inspecting :99.
  const wrappedBin = join(dir, "bin");
  mkdirSync(wrappedBin, { recursive: true });
  const xdotool = join(wrappedBin, "xdotool");
  writeFileSync(
    xdotool,
    `#!/bin/sh
if [ "$1" = "getdisplaygeometry" ] && [ ! -f "${join(dir, "display-up")}" ]; then
  exit 1
fi
exec "${join(fake.env.PATH!, "xdotool")}" "$@"
`,
  );
  chmodSync(xdotool, 0o755);

  let discovered: NodeJS.ProcessEnv = { XDG_SESSION_TYPE: "wayland", WAYLAND_DISPLAY: "wayland-0" };
  const envWithTools: NodeJS.ProcessEnv = { ...fake.env, PATH: `${wrappedBin}:${fake.env.PATH}` };

  const desktop = new LinuxDesktop({
    data: dir,
    env: {},
    discover: async () => discovered,
    ensureDisplay: async () => {
      ensured++;
      displayUp = true;
      writeFileSync(join(dir, "display-up"), "1");
    },
  });
  t.after(() => desktop.close());

  // Cold construction never triggers ensureDisplay.
  assert.equal(ensured, 0);

  // Wayland session skips ensureDisplay.
  await desktop.refresh(true);
  assert.equal(desktop.access().reason, "linuxWayland");
  assert.equal(ensured, 0);

  // Opening on an X11 coding sandbox ensures the display on demand and captures a frame.
  discovered = envWithTools;
  const view = await desktop.open({ maxWidth: 640, maxHeight: 400, codecs: ["jpeg"] });
  assert.equal(ensured, 1);
  assert.equal(displayUp, true);
  assert.deepEqual(desktop.size(), { width: 1280, height: 800 });
  const frame = await view.next();
  assert.ok(frame && frame.config?.codec === "jpeg");
  view.close();

  // Failure in ensureDisplay still surfaces a clean ScreenRefused error.
  const broken = new LinuxDesktop({
    data: dir,
    env: {},
    discover: async () => ({ PATH: wrappedBin, DISPLAY: ":99", XDG_SESSION_TYPE: "x11" }),
    ensureDisplay: async () => {
      throw new Error("display failed");
    },
  });
  t.after(() => broken.close());
  rmSync(join(dir, "display-up"), { force: true });
  await assert.rejects(broken.open({ maxWidth: 640, maxHeight: 400, codecs: ["jpeg"] }), { status: 503 });
});

test("comma-chromium skips display startup for headless runs and ensures display for headed runs", { skip: process.platform === "win32" }, async (t) => {
  const dir = mkdtempSync(join(tmpdir(), "comma-chromium-test-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const ensureLog = join(dir, "ensure.log");
  const argsLog = join(dir, "chromium.log");
  const fakeEnsure = join(dir, "ensure");
  const fakeChrome = join(dir, "chrome");
  writeFileSync(fakeEnsure, `#!/bin/sh\nprintf 'ensure\\n' >> "${ensureLog}"\n`);
  writeFileSync(fakeChrome, `#!/bin/sh\nprintf '%s\\n' "$@" > "${argsLog}"\n`);
  chmodSync(fakeEnsure, 0o755);
  chmodSync(fakeChrome, 0o755);

  const env = { ...process.env, COMMA_ENSURE_DISPLAY: fakeEnsure, COMMA_CHROMIUM_REAL: fakeChrome };
  await run(CHROMIUM_WRAPPER, ["--headless", "--dump-dom", "about:blank"], { env });
  await run(CHROMIUM_WRAPPER, ["--headless=new", "--no-sandbox"], { env });
  await run(CHROMIUM_WRAPPER, ["--version"], { env });
  assert.throws(() => readFileSync(ensureLog, "utf8"), { code: "ENOENT" });

  await run(CHROMIUM_WRAPPER, ["--window-size=1280,720", "https://example.com"], { env });
  assert.equal(readFileSync(ensureLog, "utf8"), "ensure\n");
  assert.equal(readFileSync(argsLog, "utf8"), "--window-size=1280,720\nhttps://example.com\n");
});

test("comma-ensure-display cleans stale locks, starts Xvfb once, releases the lock fd, and stays idempotent", { skip: process.platform !== "linux" }, async (t) => {
  const rig = makeFakeDisplayEnv(t);
  mkdirSync(rig.x11Dir, { recursive: true });
  writeFileSync(rig.x99Lock, "999999\n");
  writeFileSync(join(rig.x11Dir, "X99"), "stale");

  await run(ENSURE_DISPLAY, [], { env: rig.env });
  const startsAfterFirst = readFileSync(rig.startsFile, "utf8").trim().split("\n");
  assert.equal(startsAfterFirst.length, 1);

  // Background Xvfb must close the lock fd so subsequent flock calls do not block.
  const lockCheck = spawnSync("flock", ["-n", join(rig.lockDir, "ensure.lock"), "true"]);
  assert.equal(lockCheck.status, 0);

  // Second invocation hits the fast path and keeps the same Xvfb process.
  await run(ENSURE_DISPLAY, [], { env: rig.env });
  const startsAfterSecond = readFileSync(rig.startsFile, "utf8").trim().split("\n");
  assert.deepEqual(startsAfterSecond, startsAfterFirst);
});

test("comma-ensure-display serializes concurrent cold callers so Xvfb starts exactly once", { skip: process.platform !== "linux" }, async (t) => {
  const rig = makeFakeDisplayEnv(t, 150);
  await Promise.all(Array.from({ length: 5 }, () => run(ENSURE_DISPLAY, [], { env: rig.env })));
  const starts = readFileSync(rig.startsFile, "utf8").trim().split("\n");
  assert.equal(starts.length, 1);
  const geom = await run("xdotool", ["getdisplaygeometry"], { env: rig.env });
  assert.equal(geom.stdout.trim(), "1280 720");
});

test("comma-ensure-display starts comma-display.service via systemctl when systemd is active", { skip: process.platform !== "linux" }, async (t) => {
  const rig = makeFakeDisplayEnv(t);
  const systemdDir = join(rig.dir, "systemd-active");
  const systemctlLog = join(rig.dir, "systemctl.log");
  mkdirSync(systemdDir, { recursive: true });
  writeFileSync(
    join(rig.bin, "sudo"),
    `#!/bin/sh
if [ "$1" = "-n" ]; then shift; fi
if [ "$1" = "true" ]; then exit 0; fi
exec "$@"
`,
  );
  writeFileSync(
    join(rig.bin, "systemctl"),
    `#!/bin/sh
printf '%s\\n' "$*" >> "${systemctlLog}"
if [ "$1" = "start" ] && [ "$2" = "comma-display.service" ]; then
  mkdir -p "$COMMA_X11_UNIX_DIR"
  "${join(rig.bin, "Xvfb")}" :99 >/dev/null 2>&1 </dev/null &
  exit 0
fi
exit 1
`,
  );
  chmodSync(join(rig.bin, "sudo"), 0o755);
  chmodSync(join(rig.bin, "systemctl"), 0o755);

  await run(ENSURE_DISPLAY, [], { env: { ...rig.env, COMMA_SYSTEMD_DIR: systemdDir } });
  assert.equal(readFileSync(systemctlLog, "utf8"), "start comma-display.service\n");
  assert.equal(readFileSync(rig.startsFile, "utf8").trim().split("\n").length, 1);
});

test("ensureSandboxDisplay brings up the display on first LinuxDesktop view", { skip: process.platform !== "linux" }, async (t) => {
  const rig = makeFakeDisplayEnv(t);
  const fake = fakeX11Tools();
  t.after(() => fake.done());
  const data = join(rig.dir, "station-data");
  mkdirSync(data, { recursive: true });

  const env: NodeJS.ProcessEnv = {
    ...rig.env,
    PATH: `${rig.bin}:${fake.env.PATH}:${process.env.PATH ?? "/usr/bin:/bin"}`,
    FAKE_X11_LOG: fake.log,
    COMMA_ENSURE_DISPLAY: ENSURE_DISPLAY,
  };
  const desktop = new LinuxDesktop({
    data,
    env,
    discover: async (base) => base,
    ensureDisplay: ensureSandboxDisplay,
  });
  t.after(() => desktop.close());

  // Nothing started before a view opens.
  assert.throws(() => readFileSync(rig.startsFile, "utf8"), { code: "ENOENT" });

  const view = await desktop.open({ maxWidth: 640, maxHeight: 400, codecs: ["jpeg"] });
  assert.equal(readFileSync(rig.startsFile, "utf8").trim().split("\n").length, 1);
  const frame = await view.next();
  assert.ok(frame && frame.config?.codec === "jpeg");
  view.close();
});
