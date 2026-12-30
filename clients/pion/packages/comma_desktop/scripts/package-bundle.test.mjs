import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { chmodSync, copyFileSync, existsSync, mkdtempSync, mkdirSync, readdirSync, readFileSync, rmSync, statSync, symlinkSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

const scriptsDir = dirname(fileURLToPath(import.meta.url));
const checkScript = join(scriptsDir, "check-package-bundle.sh");
const packageScript = join(scriptsDir, "package.sh");

// (each entry of a .zip or .tar.gz as Python reads it: its name, mode, whether it is a link, and its text)
function archiveEntries(path) {
  const read = `
import json, stat, sys, tarfile, zipfile
p, out = sys.argv[1], []
if p.endswith(".zip"):
    with zipfile.ZipFile(p) as z:
        for i in z.infolist():
            if not i.is_dir():
                m = i.external_attr >> 16
                out.append(dict(name=i.filename, mode=m, link=stat.S_ISLNK(m), text=z.read(i).decode()))
else:
    with tarfile.open(p) as t:
        for i in t:
            if not i.isdir():
                out.append(dict(name=i.name, mode=i.mode, link=i.issym(), text=i.linkname if i.issym() else t.extractfile(i).read().decode()))
print(json.dumps(out))`;
  const r = spawnSync("python3", ["-c", read, path], { encoding: "utf8" });
  assert.equal(r.status, 0, r.stderr);
  return JSON.parse(r.stdout);
}

function makeWav({ channels = 2, rate = 48000, bits = 16, samples = 16 } = {}) {
  const bytesPerSample = bits / 8;
  const dataSize = samples * channels * bytesPerSample;
  const buf = Buffer.alloc(44 + dataSize);
  buf.write("RIFF", 0);
  buf.writeUInt32LE(36 + dataSize, 4);
  buf.write("WAVE", 8);
  buf.write("fmt ", 12);
  buf.writeUInt32LE(16, 16);
  buf.writeUInt16LE(1, 20);
  buf.writeUInt16LE(channels, 22);
  buf.writeUInt32LE(rate, 24);
  buf.writeUInt32LE(rate * channels * bytesPerSample, 28);
  buf.writeUInt16LE(channels * bytesPerSample, 32);
  buf.writeUInt16LE(bits, 34);
  buf.write("data", 36);
  buf.writeUInt32LE(dataSize, 40);
  return buf;
}

function writeFile(path, content, { exec = false } = {}) {
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, content);
  if (exec) chmodSync(path, 0o755);
}

function writeCommonResources(resDir) {
  writeFile(join(resDir, "fonts/InterVariable.ttf"), "ttf");
  writeFile(join(resDir, "fonts/GeistMono-Variable.ttf"), "ttf");
  writeFile(join(resDir, "fonts/LICENSE.txt"), "OFL");
  writeFile(join(resDir, "fonts/KaTeX-LICENSE.txt"), "OFL");
  writeFile(join(resDir, "build.json"), '{"version":"0.1.1","versionCode":1,"channel":"staging","feedBase":""}\n');
  const wav = makeWav();
  writeFile(join(resDir, "sounds/notification.wav"), wav);
  writeFile(join(resDir, "sounds/request.wav"), wav);
  writeFile(join(resDir, "sounds/onboarding-intro.wav"), wav);
  writeFile(join(resDir, "sounds/onboarding-click.wav"), wav);
}

function makeMacBundle(root, { full = false, badSleepGuardProg = false, helpers = true } = {}) {
  const app = join(root, "Comma Staging.app");
  const res = join(app, "Contents/Resources");
  writeFile(join(app, "Contents/MacOS/comma_desktop"), "#!/bin/sh\nexit 0\n", { exec: true });
  writeFile(join(res, "AppIcon.icns"), "icns");
  writeFile(
    join(app, "Contents/Info.plist"),
    `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>comma_desktop</string>
  <key>CFBundleIdentifier</key><string>surf.comma.desktop.pion.staging</string>
  <key>CFBundleShortVersionString</key><string>0.1.1</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>NSMicrophoneUsageDescription</key><string>mic</string>
  <key>NSCameraUsageDescription</key><string>cam</string>
  <key>NSCalendarsFullAccessUsageDescription</key><string>cal</string>
  <key>NSRemindersFullAccessUsageDescription</key><string>rem</string>
  <key>NSContactsUsageDescription</key><string>con</string>
  <key>NSAppleEventsUsageDescription</key><string>ae</string>
</dict></plist>\n`
  );
  writeCommonResources(res);
  writeFile(join(res, "native/darwin/arm64/MacAppsHost"), "#!/bin/sh\n", { exec: true });

  if (full) {
    writeFile(join(res, "mesh/target/release/comma-station"), "#!/bin/sh\n", { exec: true });
    writeFile(join(res, "node/bin/node"), "#!/bin/sh\n", { exec: true });
    writeFile(join(res, "station/main.js"), "export {};\n");
    writeFile(join(res, "native/darwin/arm64/synch"), "#!/bin/sh\n", { exec: true });
    writeFile(join(res, "native/macos/CommaSleepGuard"), "#!/bin/sh\n", { exec: true });
    if (helpers) {
      writeFile(join(res, "native/darwin/arm64/NotchHost"), "#!/bin/sh\n", { exec: true });
      writeFile(join(res, "native/darwin/arm64/ProactiveFileCardHost"), "#!/bin/sh\n", { exec: true });
      writeFile(join(res, "native/darwin/arm64/CommaComputerUseHelper.app/Contents/MacOS/CommaComputerUseDaemon"), "#!/bin/sh\n", { exec: true });
    }
    const prog = badSleepGuardProg
      ? "Contents/Resources/native/macos/MissingDaemon"
      : "Contents/Resources/native/macos/CommaSleepGuard";
    writeFile(
      join(app, "Contents/Library/LaunchDaemons/surf.comma.desktop.pion.staging.sleep-guard.plist"),
      `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>surf.comma.desktop.pion.staging.sleep-guard</string>
  <key>BundleProgram</key><string>${prog}</string>
</dict></plist>\n`
    );
  }
  return app;
}

function makeLinuxBundle(root, { full = false, includeNotch = false } = {}) {
  const pkg = join(root, "comma-desktop-staging");
  const res = join(pkg, "resources");
  writeFile(join(pkg, "comma_desktop"), "#!/bin/sh\nexit 0\n", { exec: true });
  writeFile(join(pkg, "install.sh"), "#!/bin/sh\nexit 0\n", { exec: true });
  writeFile(join(pkg, "VERSION"), "0.1.1\n");
  writeFile(join(res, "comma.png"), "png");
  writeCommonResources(res);
  if (full) {
    writeFile(join(res, "native/linux/x64/synch"), "#!/bin/sh\n", { exec: true });
    writeFile(join(res, "mesh/target/release/comma-station"), "#!/bin/sh\n", { exec: true });
    writeFile(join(res, "node/bin/node"), "#!/bin/sh\n", { exec: true });
    writeFile(join(res, "station/main.js"), "export {};\n");
  }
  if (includeNotch) {
    writeFile(join(res, "native/linux/x64/NotchHost"), "#!/bin/sh\n", { exec: true });
  }
  return pkg;
}

function makeWindowsBundle(
  root,
  { full = false, omitCuaCompanion = false, exe = "Comma.exe", channel = "staging", omitQccDriver = false, omitStationPion = false } = {}
) {
  const pkg = join(root, "Comma-windows-x86_64");
  const res = join(pkg, "resources");
  writeFile(join(pkg, exe), "MZ");
  writeCommonResources(res);
  if (channel !== "staging") {
    writeFile(join(res, "build.json"), `{"version":"0.1.1","versionCode":1,"channel":"${channel}","feedBase":""}\n`);
  }
  if (full) {
    writeFile(join(res, "mesh/target/release/comma-station.exe"), "MZ");
    writeFile(join(res, "node/node.exe"), "MZ");
    writeFile(join(res, "station/main.js"), "export {};\n");
    if (channel === "staging") {
      if (!omitQccDriver) writeFile(join(res, "station/comma-qcc-driver.exe"), "MZ");
      if (!omitStationPion) writeFile(join(res, "station/comma-station-pion.exe"), "MZ");
    }
    writeFile(join(res, "native/win32/x64/synch.exe"), "MZ");
    writeFile(join(res, "native/win32/x64/cua-driver.exe"), "MZ");
    if (!omitCuaCompanion) {
      writeFile(join(res, "native/win32/x64/cua-driver-uia.exe"), "MZ");
      writeFile(join(res, "native/win32/x64/cua-cursor-theme.exe"), "MZ");
      writeFile(join(res, "native/win32/x64/cursor-themes/comma.brand.cua-theme"), "cua-theme");
    }
  }
  return pkg;
}

// (an inheriting build laid out as the Electron app was, `layout: "electron"`; or with this package's own layout, or
// both, as a packing that went wrong would leave it)
function makeInheritingWindowsBundle(root, { layout = "electron", channel = "staging", omitQccDriver = false, omitStationPion = false } = {}) {
  const pkg = join(root, "Comma-windows-x86_64");
  const res = join(pkg, "resources");
  writeFile(join(pkg, channel === "prod" ? "comma.exe" : "comma-staging.exe"), "MZ");
  writeFile(join(pkg, "invar-updater.exe"), "MZ");
  writeCommonResources(res);
  writeFile(join(res, "build.json"), `{"version":"0.1.1","versionCode":1,"channel":"${channel}","feedBase":"","identity":"inherit"}\n`);
  writeFile(join(res, "native/win32/x64/synch.exe"), "MZ");
  if (layout === "electron" || layout === "both") {
    const st = join(res, "native/station");
    writeFile(join(st, "mesh/target/release/comma-station.exe"), "MZ");
    writeFile(join(st, "mesh/target/release/comma-station-w.exe"), "MZ");
    writeFile(join(st, "node/node.exe"), "MZ");
    writeFile(join(st, "station/comma-runner.exe"), "MZ");
    writeFile(join(st, "station/comma-desktop-screen.exe"), "MZ");
    if (channel === "staging") {
      if (!omitQccDriver) writeFile(join(st, "station/comma-qcc-driver.exe"), "MZ");
      if (!omitStationPion) writeFile(join(st, "station/comma-station-pion.exe"), "MZ");
    }
    writeFile(join(st, "station/main.js"), "export {};\n");
    writeFile(join(st, "station/mesh.node"), "\x7fELF");
    writeFile(join(st, "station/read/worker.js"), "export {};\n");
    writeFile(join(st, "station/package.json"), '{"type":"module"}\n');
    writeFile(join(st, "station/scrcpy-server"), "PK");
    writeFile(join(st, "station/skills/README.md"), "skills\n");
    const cua = join(res, "native/win32/x64/native/windows");
    for (const f of ["cua-driver.exe", "cua-driver-uia.exe", "cua-cursor-theme.exe"]) writeFile(join(cua, f), "MZ");
    writeFile(join(cua, "cursor-themes/comma.brand.cua-theme"), "cua-theme");
  }
  if (layout === "own" || layout === "both") {
    writeFile(join(res, "mesh/target/release/comma-station.exe"), "MZ");
    writeFile(join(res, "node/node.exe"), "MZ");
    writeFile(join(res, "station/main.js"), "export {};\n");
    writeFile(join(res, "native/win32/x64/cua-driver.exe"), "MZ");
  }
  return pkg;
}

test("check-package-bundle: an inheriting Windows build has each program at the Electron app's path, and at no other", () => {
  const root = mkdtempSync(join(tmpdir(), "comma-bundle-inherit-"));
  try {
    const electron = makeInheritingWindowsBundle(join(root, "electron"));
    const ok = runCheck([electron, "--arch", "x64", "--staging-full"]);
    assert.equal(ok.status, 0, ok.stderr);
    assert.match(ok.stdout, /OK \(windows:/);

    // (each of Station's runtime files the Electron app carried, taken away in turn, fails the check)
    for (const f of ["station/mesh.node", "station/read/worker.js", "station/package.json", "station/scrcpy-server", "node/node.exe", "mesh/target/release/comma-station.exe"]) {
      const pkg = makeInheritingWindowsBundle(join(root, `miss-${f.replaceAll("/", "-")}`));
      rmSync(join(pkg, "resources/native/station", f));
      const r = runCheck([pkg, "--arch", "x64", "--staging-full"]);
      assert.notEqual(r.status, 0, f);
      assert.ok(r.stderr.includes(`resources/native/station/${f} (the Electron app's path)`), r.stderr);
    }
    const noHelper = makeInheritingWindowsBundle(join(root, "miss-helper"));
    rmSync(join(noHelper, "invar-updater.exe"));
    assert.match(runCheck([noHelper, "--arch", "x64"]).stderr, /update helper missing/);
    const noSkills = makeInheritingWindowsBundle(join(root, "miss-skills"));
    rmSync(join(noSkills, "resources/native/station/station/skills"), { recursive: true });
    assert.notEqual(runCheck([noSkills, "--arch", "x64", "--staging-full"]).status, 0);

    const own = runCheck([makeInheritingWindowsBundle(join(root, "own"), { layout: "own" }), "--arch", "x64", "--staging-full"]);
    assert.notEqual(own.status, 0);
    assert.match(own.stderr, /resources\/native\/station\/node\/node\.exe \(the Electron app's path\)/);
    assert.match(own.stderr, /resources\/native\/win32\/x64\/native\/windows\/cua-driver\.exe \(the Electron app's path\)/);

    // (both: the programs are where they should be, and a second copy is where the one that runs could be)
    const both = runCheck([makeInheritingWindowsBundle(join(root, "both"), { layout: "both" }), "--arch", "x64"]);
    assert.notEqual(both.status, 0);
    for (const p of ["resources/mesh", "resources/node", "resources/station", "resources/native/win32/x64/cua-driver.exe"]) {
      assert.ok(both.stderr.includes(`inheriting build has ${p},`), both.stderr);
    }
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

function runCheck(args) {
  return spawnSync("bash", [checkScript, ...args], { encoding: "utf8" });
}

test("check-package-bundle: macOS default mode stays lightweight while --staging-full enforces daemons and the notch's and Proactivity's helpers", () => {
  const root = mkdtempSync(join(tmpdir(), "comma-bundle-mac-"));
  try {
    const light = makeMacBundle(join(root, "light"));
    assert.equal(runCheck([light, "--arch", "arm64"]).status, 0);

    const lightStrict = runCheck([light, "--arch", "arm64", "--staging-full"]);
    assert.notEqual(lightStrict.status, 0);
    assert.match(lightStrict.stderr, /comma-station launcher/);
    assert.match(lightStrict.stderr, /synch \(arm64\)/);
    assert.match(lightStrict.stderr, /CommaSleepGuard daemon/);

    const full = makeMacBundle(join(root, "full"), { full: true });
    assert.equal(runCheck([full, "--arch", "arm64", "--staging-full"]).status, 0);


    const badSg = makeMacBundle(join(root, "badsg"), { full: true, badSleepGuardProg: true });
    const badSgRes = runCheck([badSg, "--arch", "arm64", "--staging-full"]);
    assert.notEqual(badSgRes.status, 0);
    assert.match(badSgRes.stderr, /SleepGuard BundleProgram/);

    // (a Staging build without the notch's and Proactivity's helpers: no notch, and the sensor would never start)
    const noHelpers = makeMacBundle(join(root, "no-helpers"), { full: true, helpers: false });
    const noProactivityRes = runCheck([noHelpers, "--arch", "arm64", "--staging-full"]);
    assert.notEqual(noProactivityRes.status, 0);
    assert.match(noProactivityRes.stderr, /NotchHost \(arm64\)/);
    assert.match(noProactivityRes.stderr, /ProactiveFileCardHost \(arm64\)/);
    assert.match(noProactivityRes.stderr, /CommaComputerUseDaemon in CommaComputerUseHelper\.app \(arm64\)/);
    const notExec = makeMacBundle(join(root, "not-exec"), { full: true });
    chmodSync(join(notExec, "Contents/Resources/native/darwin/arm64/ProactiveFileCardHost"), 0o644);
    const notExecRes = runCheck([notExec, "--arch", "arm64", "--staging-full"]);
    assert.notEqual(notExecRes.status, 0);
    assert.match(notExecRes.stderr, /ProactiveFileCardHost \(arm64\)/);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("check-package-bundle: Linux and Windows --staging-full enforce bundled station and daemons", () => {
  const root = mkdtempSync(join(tmpdir(), "comma-bundle-linwin-"));
  try {
    const linLight = makeLinuxBundle(join(root, "lin-light"));
    assert.equal(runCheck([linLight, "--arch", "x64"]).status, 0);
    const linLightStrict = runCheck([linLight, "--arch", "x64", "--staging-full"]);
    assert.notEqual(linLightStrict.status, 0);
    assert.match(linLightStrict.stderr, /synch \(x64\)/);
    assert.match(linLightStrict.stderr, /comma-station launcher/);

    const linFull = makeLinuxBundle(join(root, "lin-full"), { full: true });
    assert.equal(runCheck([linFull, "--arch", "x64", "--staging-full"]).status, 0);

    const linNotch = makeLinuxBundle(join(root, "lin-notch"), { full: true, includeNotch: true });
    assert.notEqual(runCheck([linNotch, "--arch", "x64", "--staging-full"]).status, 0);

    const winLight = makeWindowsBundle(join(root, "win-light"));
    assert.equal(runCheck([winLight, "--arch", "x64"]).status, 0);
    const winLightStrict = runCheck([winLight, "--arch", "x64", "--staging-full"]);
    assert.notEqual(winLightStrict.status, 0);
    assert.match(winLightStrict.stderr, /synch\.exe/);
    assert.match(winLightStrict.stderr, /cua-driver\.exe/);

    const winFull = makeWindowsBundle(join(root, "win-full"), { full: true });
    assert.equal(runCheck([winFull, "--arch", "x64", "--staging-full"]).status, 0);

    // (an inheriting build's program has the Electron app's name: still a Windows folder, never a Linux one)
    for (const exe of ["comma-staging.exe", "comma.exe"]) {
      const winInherit = makeWindowsBundle(join(root, `win-${exe}`), { full: true, exe });
      const r = runCheck([winInherit, "--arch", "x64", "--staging-full"]);
      assert.equal(r.status, 0, r.stderr);
      assert.match(r.stdout, /OK \(windows:/);
    }

    const winMissingCua = makeWindowsBundle(join(root, "win-miss-cua"), { full: true, omitCuaCompanion: true });
    const winMissingCuaRes = runCheck([winMissingCua, "--arch", "x64", "--staging-full"]);
    assert.notEqual(winMissingCuaRes.status, 0);
    assert.match(winMissingCuaRes.stderr, /cua-driver-uia\.exe/);
    assert.match(winMissingCuaRes.stderr, /cua-cursor-theme\.exe/);
    assert.match(winMissingCuaRes.stderr, /comma\.brand\.cua-theme/);

    // Staging full requires both comma-qcc-driver.exe and comma-station-pion.exe (own and inherit), exact single copy.
    const winMissQcc = makeWindowsBundle(join(root, "win-miss-qcc"), { full: true, omitQccDriver: true });
    assert.match(runCheck([winMissQcc, "--arch", "x64", "--staging-full"]).stderr, /comma-qcc-driver\.exe/);
    const winMissPion = makeWindowsBundle(join(root, "win-miss-pion"), { full: true, omitStationPion: true });
    assert.match(runCheck([winMissPion, "--arch", "x64", "--staging-full"]).stderr, /comma-station-pion\.exe/);
    const inheritMissQcc = makeInheritingWindowsBundle(join(root, "win-inherit-miss-qcc"), { omitQccDriver: true });
    assert.match(runCheck([inheritMissQcc, "--arch", "x64", "--staging-full"]).stderr, /comma-qcc-driver\.exe/);
    const inheritMissPion = makeInheritingWindowsBundle(join(root, "win-inherit-miss-pion"), { omitStationPion: true });
    assert.match(runCheck([inheritMissPion, "--arch", "x64", "--staging-full"]).stderr, /comma-station-pion\.exe/);

    // Staging duplicate under node/native/windows/ must be rejected in both own and inherit layouts.
    const winDupOwn = makeWindowsBundle(join(root, "win-dup-own"), { full: true });
    writeFile(join(winDupOwn, "resources/node/native/windows/comma-qcc-driver.exe"), "MZ");
    assert.match(runCheck([winDupOwn, "--arch", "x64", "--staging-full"]).stderr, /must contain exactly one comma-qcc-driver\.exe/);
    const winDupInherit = makeInheritingWindowsBundle(join(root, "win-dup-inherit"));
    writeFile(join(winDupInherit, "resources/native/station/node/native/windows/COMMA-QCC-DRIVER.EXE"), "MZ");
    assert.match(runCheck([winDupInherit, "--arch", "x64", "--staging-full"]).stderr, /must contain exactly one comma-qcc-driver\.exe/);

    // Prod builds pass without staging-only binaries and fail if either leaks anywhere in tree (including node/native/windows/).
    const prodOwn = makeWindowsBundle(join(root, "win-prod-own"), { full: true, channel: "prod", exe: "Comma.exe" });
    assert.equal(runCheck([prodOwn, "--arch", "x64", "--staging-full"]).status, 0);
    writeFile(join(prodOwn, "resources/node/native/windows/comma-qcc-driver.exe"), "MZ");
    assert.match(runCheck([prodOwn, "--arch", "x64", "--staging-full"]).stderr, /prod Windows build must not ship.*comma-qcc-driver\.exe/);
    rmSync(join(prodOwn, "resources/node/native/windows/comma-qcc-driver.exe"));
    writeFile(join(prodOwn, "resources/bin/tools/COMMA-QCC-DRIVER.EXE"), "MZ");
    assert.match(runCheck([prodOwn, "--arch", "x64", "--staging-full"]).stderr, /prod Windows build must not ship.*comma-qcc-driver\.exe/);
    rmSync(join(prodOwn, "resources/bin/tools/COMMA-QCC-DRIVER.EXE"));
    writeFile(join(prodOwn, "resources/bin/tools/CoMmA-Station-pion.exe"), "MZ");
    assert.match(runCheck([prodOwn, "--arch", "x64"]).stderr, /prod Windows build must not ship.*comma-station-pion\.exe/);

    const prodInherit = makeInheritingWindowsBundle(join(root, "win-prod-inherit"), { channel: "prod" });
    assert.equal(runCheck([prodInherit, "--arch", "x64", "--staging-full"]).status, 0);
    writeFile(join(prodInherit, "resources/native/station/node/native/windows/COMMA-QCC-DRIVER.EXE"), "MZ");
    assert.match(runCheck([prodInherit, "--arch", "x64", "--staging-full"]).stderr, /prod Windows build must not ship.*comma-qcc-driver\.exe/);
    rmSync(join(prodInherit, "resources/native/station/node/native/windows/COMMA-QCC-DRIVER.EXE"));
    writeFile(join(prodInherit, "resources/native/station/station/comma-station-pion.exe"), "MZ");
    assert.match(runCheck([prodInherit, "--arch", "x64", "--staging-full"]).stderr, /prod Windows build must not ship.*comma-station-pion\.exe/);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

// A made helper app as package-computer-use-helper.sh lays it (its program the given executable).
function fakeComputerUseApp(root, exe) {
  const app = join(root, "CommaComputerUseHelper.app");
  writeFile(
    join(app, "Contents/Info.plist"),
    `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>CommaComputerUseDaemon</string>
  <key>CFBundleIdentifier</key><string>surf.comma.salix-connect.computer-use</string>
  <key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>\n`
  );
  const daemon = join(app, "Contents/MacOS/CommaComputerUseDaemon");
  mkdirSync(dirname(daemon), { recursive: true });
  copyFileSync(exe, daemon);
  chmodSync(daemon, 0o755);
  return app;
}

function findHostTrueBin() {
  for (const p of ["/usr/bin/true", "/bin/true"]) {
    if (existsSync(p)) return p;
  }
  return "";
}

test("package.sh --staging-full fails fast on missing daemons and succeeds with complete daemons", () => {
  if (process.platform !== "linux" && process.platform !== "darwin") return;
  const hostBin = findHostTrueBin();
  if (!hostBin) return;
  const root = mkdtempSync(join(tmpdir(), "comma-pkg-e2e-"));
  try {
    const fontDir = join(root, "fonts");
    writeFile(join(fontDir, "InterVariable.ttf"), "ttf");
    writeFile(join(fontDir, "GeistMono-Variable.ttf"), "ttf");
    const prebuilt = join(root, "comma_desktop");
    copyFileSync(hostBin, prebuilt);
    chmodSync(prebuilt, 0o755);

    const fakeFfmpeg = join(root, "ffmpeg");
    const wavB64 = makeWav().toString("base64");
    writeFile(
      fakeFfmpeg,
      `#!/bin/sh
out=""
for a in "$@"; do out="$a"; done
node -e 'require("fs").writeFileSync(process.argv[1], Buffer.from(process.argv[2], "base64"))' "$out" "${wavB64}"
`,
      { exec: true }
    );

    const baseEnv = {
      ...process.env,
      PIONC: "",
      COMMA_CHANNEL: "",
      FONT_DIR: fontDir,
      COMMA_FFMPEG: fakeFfmpeg,
      COMMA_STATION_BUNDLE: "",
      COMMA_STATION_BIN: "",
      COMMA_SYNCH_BIN: "",
      COMMA_OPENDROPKIT: "",
      COMMA_SLEEP_GUARD_DAEMON: "",
      COMMA_SLEEP_GUARD_PLIST: "",
      COMMA_SKYDIVE_HOST: "",
      APPLE_SIGN_IDENTITY: "",
      COMMA_MACOS_SIGN_IDENTITY: "",
      APPLE_NOTARY_PROFILE: "",
      COMMA_MACOS_NOTARY_PROFILE: "",
      COMMA_SKYDIVE_FETCH: "0",
    };

    const macArgs = [];
    if (process.platform === "darwin") {
      const macApps = join(root, "MacAppsHost");
      copyFileSync(hostBin, macApps);
      chmodSync(macApps, 0o755);
      const fileCard = join(root, "ProactiveFileCardHost");
      copyFileSync(hostBin, fileCard);
      chmodSync(fileCard, 0o755);
      const skydiveHost = join(root, "SkydiveHost");
      copyFileSync(hostBin, skydiveHost);
      chmodSync(skydiveHost, 0o755);
      writeFile(join(root, "THIRD_PARTY_NOTICES"), "Skydive third-party notices\n");
      baseEnv.COMMA_SKYDIVE_HOST = skydiveHost;
      macArgs.push("--mac-apps-host", macApps, "--notch-host", fileCard, "--file-card-host", fileCard, "--computer-use-app", fakeComputerUseApp(root, hostBin), "--notarize", "none");
    }

    // 1. Missing station bundle fails fast under --staging-full.
    const missStation = spawnSync(
      "bash",
      [packageScript, join(root, "out-miss-station"), "--prebuilt", prebuilt, "--staging-full", ...macArgs],
      { encoding: "utf8", env: baseEnv }
    );
    assert.notEqual(missStation.status, 0);
    assert.match(missStation.stderr, /COMMA_STATION_REQUIRED=1/);

    // 2. With station bundle but missing synch fails fast under --staging-full.
    const stationDir = join(root, "station-bundle");
    mkdirSync(join(stationDir, "mesh/target/release"), { recursive: true });
    mkdirSync(join(stationDir, "node/bin"), { recursive: true });
    mkdirSync(join(stationDir, "station"), { recursive: true });
    mkdirSync(join(stationDir, "bin"), { recursive: true });
    copyFileSync(hostBin, join(stationDir, "mesh/target/release/comma-station"));
    chmodSync(join(stationDir, "mesh/target/release/comma-station"), 0o755);
    copyFileSync(hostBin, join(stationDir, "node/bin/node"));
    chmodSync(join(stationDir, "node/bin/node"), 0o755);
    copyFileSync(hostBin, join(stationDir, "station/comma-runner"));
    chmodSync(join(stationDir, "station/comma-runner"), 0o755);
    writeFile(join(stationDir, "station/main.js"), "export {};\n");
    writeFile(join(stationDir, "bin/comma-station"), "#!/bin/sh\nexit 0\n", { exec: true });
    writeFile(join(stationDir, "VERSION"), "7295f04cca\n");

    const missSynch = spawnSync(
      "bash",
      [
        packageScript,
        join(root, "out-miss-synch"),
        "--prebuilt",
        prebuilt,
        "--station-bundle",
        stationDir,
        "--staging-full",
        ...macArgs,
      ],
      { encoding: "utf8", env: baseEnv }
    );
    assert.notEqual(missSynch.status, 0);
    assert.match(missSynch.stderr, /COMMA_SYNCH_REQUIRED=1/);

    // 3. Complete --staging-full bundle succeeds for both staging and prod channels (even when COMMA_CHANNEL is set in parent env).
    const synchBin = join(root, "synch");
    copyFileSync(hostBin, synchBin);
    chmodSync(synchBin, 0o755);
    const extraDaemonArgs = [];
    if (process.platform === "darwin") {
      const sg = join(root, "CommaSleepGuard");
      copyFileSync(hostBin, sg);
      chmodSync(sg, 0o755);
      extraDaemonArgs.push("--sleep-guard", sg);
    }
    for (const [channel, appName, plistName] of [
      ["staging", "Comma Staging.app", "surf.comma.desktop.pion.staging.sleep-guard.plist"],
      ["prod", "Comma.app", "surf.comma.desktop.pion.sleep-guard.plist"],
    ]) {
      const outDir = join(root, `out-full-${channel}`);
      const ok = spawnSync(
        "bash",
        [
          packageScript,
          outDir,
          "--channel",
          channel,
          "--prebuilt",
          prebuilt,
          "--station-bundle",
          stationDir,
          "--synch",
          synchBin,
          "--staging-full",
          ...macArgs,
          ...extraDaemonArgs,
        ],
        { encoding: "utf8", env: baseEnv }
      );
      assert.equal(ok.status, 0, `package.sh (${channel}) failed:\nstdout:\n${ok.stdout}\nstderr:\n${ok.stderr}`);
      assert.match(ok.stdout, /^synch \d+$/m);
      assert.match(ok.stdout, /^comma_station \d+$/m);
      if (process.platform === "darwin") {
        assert.match(ok.stdout, /^sleep_guard \d+$/m);
        const appDir = join(outDir, appName);
        assert.equal(existsSync(appDir), true, `expected ${appName}`);
        assert.equal(existsSync(join(appDir, "Contents/Library/LaunchDaemons", plistName)), true, `expected ${plistName}`);
        // Proactivity's helpers where the app looks for them, the sensor's app under this app's identity, signed whole
        const native = join(appDir, "Contents/Resources/native/darwin/arm64");
        assert.match(ok.stdout, /^notch_host \d+$/m);
        assert.match(ok.stdout, /^file_card_host \d+$/m);
        const cuApp = join(native, "CommaComputerUseHelper.app");
        const bundleId = channel === "staging" ? "surf.comma.desktop.pion.staging" : "surf.comma.desktop.pion";
        assert.equal(plistJson(join(cuApp, "Contents/Info.plist")).CFBundleIdentifier, `${bundleId}.computer-use`);
        const skydiveHost = join(native, "SkydiveHost");
        const skydiveNotices = join(native, "THIRD_PARTY_NOTICES");
        assert.equal(existsSync(skydiveNotices), true, `expected ${skydiveNotices}`);
        assert.equal(readFileSync(skydiveNotices, "utf8"), "Skydive third-party notices\n");
        for (const signed of [join(native, "NotchHost"), join(native, "ProactiveFileCardHost"), skydiveHost, cuApp, appDir]) {
          const v = spawnSync("codesign", ["--verify", "--deep", "--strict", signed], { encoding: "utf8" });
          assert.equal(v.status, 0, `${signed}: ${v.stderr}`);
        }
        const entitlements = spawnSync("codesign", ["-d", "--entitlements", "-", "--xml", skydiveHost], { encoding: "utf8" });
        assert.equal(entitlements.status, 0, entitlements.stderr);
        assert.match(entitlements.stdout, /<key>com\.apple\.security\.device\.audio-input<\/key>\s*<true\s*\/>/);
      }
    }
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

// The usage strings and Bonjour services in the Info.plist of the Electron app (`electron-forge package`, macOS arm64,
// clients/apps/electron at 6070c29aa0: forge.config.ts `extendInfo` over Electron's own plist): what macOS shows when
// it asks for a permission. The app that replaces it asks in the same words.
const ELECTRON_INFO_PLIST_USAGE = {
  NSAppleEventsUsageDescription: "When you turn on Messages, Mail, Notes, Music or System Control in Plugins, Comma's Agent can use that app for you.",
  NSAudioCaptureUsageDescription: "Comma records meeting audio playing on this Mac so it can transcribe and summarize it.",
  NSBluetoothAlwaysUsageDescription: "Comma uses Bluetooth to connect devices you choose in mini-apps, set up Comma devices, and sign in with a passkey from your phone.",
  NSBluetoothPeripheralUsageDescription: "This app needs access to Bluetooth",
  NSBonjourServices: ["_comma-nearby._tcp", "_airdrop._tcp"],
  NSCalendarsFullAccessUsageDescription: "When you turn on Calendar in Plugins, Comma's Agent can read and create events for you.",
  NSCameraUsageDescription: "Websites you allow can use your camera for video meetings.",
  NSContactsUsageDescription: "When you turn on Contacts in Plugins, Comma's Agent can look up people's phone numbers and email addresses for you.",
  NSDesktopFolderUsageDescription: "Comma's Agent reads and edits files on your Desktop when you ask it to work on them.",
  NSDocumentsFolderUsageDescription: "Comma's Agent reads and edits files in your Documents folder when you ask it to work on them.",
  NSDownloadsFolderUsageDescription: "Comma's Agent reads and edits files in your Downloads folder when you ask it to work on them.",
  NSLocalNetworkUsageDescription: "Comma finds people with Comma open on the same Wi-Fi when you add someone nearby, and receives their invites.",
  NSLocationUsageDescription: "Comma shares your location with an Agent when you allow its request.",
  NSLocationWhenInUseUsageDescription: "Comma shares your location with an Agent when you allow its request.",
  NSMicrophoneUsageDescription: "Comma uses your microphone for recording and for websites you allow, including meeting calls.",
  NSRemindersFullAccessUsageDescription: "When you turn on Reminders in Plugins, Comma's Agent can read and create reminders for you.",
  NSScreenCaptureUsageDescription: "Comma lists the apps playing audio so a recording can be scoped to one of them.",
};

// A stand-in comma_desktop that answers as the real one does where the packing asks it: Velopack's hooks (exit 0) and
// `--build-identity` (the identifier of the bundle it runs from, src/release.pion packed_identity_report).
function fakeMacProgram(root) {
  const src = join(root, "fake.c");
  writeFile(
    src,
    `#include <CoreFoundation/CoreFoundation.h>
#include <stdio.h>
#include <string.h>
int main(int argc, char **argv) {
  if (argc > 1 && strcmp(argv[1], "--build-identity") == 0) {
    char id[256] = "";
    CFBundleRef b = CFBundleGetMainBundle();
    CFStringRef s = b ? CFBundleGetIdentifier(b) : NULL;
    if (s) CFStringGetCString(s, id, sizeof id, kCFStringEncodingUTF8);
    printf("app_id=%s\\n", id);
  }
  return 0;
}
`
  );
  const exe = join(root, "comma_desktop");
  const cc = spawnSync("cc", ["-o", exe, src, "-framework", "CoreFoundation"], { encoding: "utf8" });
  return cc.status === 0 ? exe : "";
}

function plistJson(path) {
  return JSON.parse(spawnSync("plutil", ["-convert", "json", "-o", "-", path], { encoding: "utf8" }).stdout);
}

test("package.sh packs no malformed update key, whichever of the two it is", () => {
  if (process.platform !== "linux" && process.platform !== "darwin") return;
  const key = Buffer.alloc(32, 7).toString("base64");
  const root = mkdtempSync(join(tmpdir(), "comma-pkg-keys-"));
  const out = join(root, "out");
  const pack = (active, next) => spawnSync("bash", [packageScript, out, "--prebuilt", join(out, "no-such-program")], { encoding: "utf8", env: { ...process.env, COMMA_CHANNEL: "", COMMA_IDENTITY: "", COMMA_UPDATE_PUBLIC_KEY: active, COMMA_UPDATE_NEXT_PUBLIC_KEY: next } });
  try {
    for (const [active, next, name] of [["AA==", "", "COMMA_UPDATE_PUBLIC_KEY"], ["AA==", key, "COMMA_UPDATE_PUBLIC_KEY"], [key, "AA==", "COMMA_UPDATE_NEXT_PUBLIC_KEY"], [key, `${key}\n`, "COMMA_UPDATE_NEXT_PUBLIC_KEY"]]) {
      const r = pack(active, next);
      assert.equal(r.status, 1, r.stderr);
      assert.match(r.stderr, new RegExp(`${name} is no Ed25519 public key`));
    }
    assert.ok(!existsSync(out), "nothing made");
    assert.match(pack("", key).stderr, /COMMA_UPDATE_NEXT_PUBLIC_KEY without COMMA_UPDATE_PUBLIC_KEY/);
    assert.doesNotMatch(pack(key, key).stderr, /public key/i);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("package.sh --identity: build.json's identity is the program's, an inheriting build makes no installer, both ask in the Electron app's words", () => {
  const root = mkdtempSync(join(tmpdir(), "comma-pkg-identity-"));
  try {
    if (process.platform === "linux") {
      const r = spawnSync("bash", [packageScript, join(root, "out"), "--identity", "inherit", "--prebuilt", "/bin/true"], { encoding: "utf8" });
      assert.equal(r.status, 2, "no inheriting Linux build: the Electron app has none");
      assert.match(r.stderr, /macOS build/);
      return;
    }
    if (process.platform !== "darwin") return;
    const prebuilt = fakeMacProgram(root);
    if (!prebuilt) return;
    const fontDir = join(root, "fonts");
    writeFile(join(fontDir, "InterVariable.ttf"), "ttf");
    writeFile(join(fontDir, "GeistMono-Variable.ttf"), "ttf");
    const macApps = join(root, "MacAppsHost");
    copyFileSync(prebuilt, macApps);
    const fakeFfmpeg = join(root, "ffmpeg");
    writeFile(fakeFfmpeg, `#!/bin/sh\nout=""\nfor a in "$@"; do out="$a"; done\nnode -e 'require("fs").writeFileSync(process.argv[1], Buffer.from(process.argv[2], "base64"))' "$out" "${makeWav().toString("base64")}"\n`, { exec: true });
    const env = {
      ...process.env,
      PIONC: "",
      COMMA_CHANNEL: "",
      COMMA_IDENTITY: "",
      COMMA_FFMPEG: fakeFfmpeg,
      FONT_DIR: fontDir,
      COMMA_STATION_BUNDLE: "",
      COMMA_STATION_BIN: "",
      COMMA_SYNCH_BIN: "",
      COMMA_OPENDROPKIT: "",
      COMMA_SLEEP_GUARD_DAEMON: "",
      COMMA_SLEEP_GUARD_PLIST: "",
      COMMA_SKYDIVE_FETCH: "0",
      COMMA_SKYDIVE_HOST: "",
      APPLE_SIGN_IDENTITY: "",
      COMMA_MACOS_SIGN_IDENTITY: "",
      APPLE_NOTARY_PROFILE: "",
      COMMA_MACOS_NOTARY_PROFILE: "",
    };
    const out = join(root, "out");
    const fileCard = join(root, "ProactiveFileCardHost");
    copyFileSync(prebuilt, fileCard);
    const computerUse = fakeComputerUseApp(root, prebuilt);
    const pack = (identity, program = prebuilt) =>
      spawnSync("bash", [packageScript, out, "--identity", identity, "--prebuilt", program, "--mac-apps-host", macApps, "--notch-host", fileCard, "--file-card-host", fileCard, "--computer-use-app", computerUse, "--notarize", "none"], { encoding: "utf8", env });
    const app = join(out, "Comma Staging.app");
    const buildJson = () => JSON.parse(readFileSync(join(app, "Contents/Resources/build.json"), "utf8"));
    const delivered = () => readdirSync(out).filter((f) => /\.(dmg|zip|tar\.gz)$/.test(f));

    let r = pack("own");
    assert.equal(r.status, 0, r.stderr);
    assert.equal(buildJson().identity, "own");
    assert.equal(plistJson(join(app, "Contents/Info.plist")).CFBundleIdentifier, "surf.comma.desktop.pion.staging");
    assert.equal(delivered().length, 3, `the disk image, zip and tar: ${delivered()}`);
    const dmg = delivered().find((f) => f.endsWith(".dmg"));
    const info = spawnSync("hdiutil", ["imageinfo", join(out, dmg)], { encoding: "utf8" });
    assert.equal(info.status, 0, info.stderr);
    assert.match(info.stdout, /^Format: ULMO$/m, "the disk image is LZMA-compressed");

    // (in the same folder: none of the own build's files is left to be delivered with it)
    r = pack("inherit");
    assert.equal(r.status, 0, r.stderr);
    const plist = plistJson(join(app, "Contents/Info.plist"));
    assert.equal(plist.CFBundleIdentifier, "surf.comma.desktop.staging");
    // (the sensor's app as the Electron app's, so macOS keeps the Accessibility and Screen Recording it was given)
    const cuPlist = plistJson(join(app, "Contents/Resources/native/darwin/arm64/CommaComputerUseHelper.app/Contents/Info.plist"));
    assert.equal(cuPlist.CFBundleIdentifier, "surf.comma.desktop.staging.computer-use");
    assert.equal(buildJson().identity, "inherit");
    assert.deepEqual(delivered(), [], "no disk image, zip or tar of this build left beside the app");
    assert.match(r.stdout, new RegExp(`^app ${app.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}$`, "m"), "the app's path, said last");
    const usage = Object.fromEntries(Object.entries(plist).filter(([k]) => k.endsWith("UsageDescription") || k === "NSBonjourServices"));
    assert.deepEqual(usage, ELECTRON_INFO_PLIST_USAGE);

    // a program that does not say it is the Electron app's is not packed as it
    r = pack("inherit", "/usr/bin/true");
    assert.equal(r.status, 1);
    assert.match(r.stderr, /says it is ''/);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("check-mesh-probe: passes only for a mesh that started, bound an endpoint and closed cleanly", () => {
  if (process.platform === "win32") return;
  const root = mkdtempSync(join(tmpdir(), "comma-mesh-probe-"));
  try {
    const probe = join(scriptsDir, "check-mesh-probe.mjs");
    let made = 0;
    // (a stand-in app: what it says, and how it ends)
    const run = (said, code = 0) => {
      made += 1;
      const exe = join(root, `app-${made}`);
      writeFile(exe, `#!/bin/sh\necho '${said}'\nexit ${code}\n`, { exec: true });
      return spawnSync("node", [probe, exe], { encoding: "utf8" });
    };
    assert.equal(run('{"ok":true,"endpoint":"e"}').status, 0);
    const notOk = run('{"ok":false,"error":"unavailable"}');
    assert.notEqual(notOk.status, 0);
    assert.match(notOk.stderr, /dials\s+nothing/);
    assert.notEqual(run('{"ok":true}').status, 0);
    assert.notEqual(run("no json here").status, 0);
    // (the right answer, then a crash while the mesh closes: not a pass)
    const late = run('{"ok":true,"endpoint":"e"}', 17);
    assert.notEqual(late.status, 0);
    assert.match(late.stderr, /did not end cleanly/);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("archives keep package contents and modes across build paths, times and file order", () => {
  const root = mkdtempSync(join(tmpdir(), "comma-archives-"));
  const script = join(scriptsDir, "../../../../../systems/station/scripts/package-archive.py");
  try {
    const pack = (run, ext, native = false) => {
      const app = join(root, String(run), "Comma Staging.app");
      const out = join(root, String(run) + ext);
      for (const name of run % 2 ? ["a", "b"] : ["b", "a"]) {
        const path = join(app, name);
        writeFile(path, name, { exec: name === "a" });
        utimesSync(path, run, run * 100000000);
      }
      symlinkSync("a", join(app, "link"));
      writeFile(join(app, "manifest.json"), JSON.stringify(native ? { key: "abc", host: String(run), builtAt: run } : {}));
      const result = spawnSync("python3", [script, app, out, ...(native ? ["--native"] : [])], { encoding: "utf8" });
      assert.equal(result.status, 0, result.stderr);
      return out;
    };
    const zip = pack(1, ".zip");
    assert.deepEqual(readFileSync(zip), readFileSync(pack(2, ".zip")));
    const contents = (path) => archiveEntries(path).map((e) => [e.name.slice(e.name.indexOf("/") + 1), e.link, e.text]).sort();
    const wanted = [["a", false, "a"], ["b", false, "b"], ["link", true, "a"], ["manifest.json", false, "{}"]];
    assert.deepEqual(contents(zip), wanted);
    assert.ok(archiveEntries(zip).find((f) => f.name.endsWith("/a")).mode & 0o111);
    const tar = pack(3, ".tar.gz");
    assert.deepEqual(readFileSync(tar), readFileSync(pack(4, ".tar.gz")));
    assert.deepEqual(contents(tar), wanted);
    const native = pack(5, ".tar.gz", true);
    assert.deepEqual(readFileSync(native), readFileSync(pack(6, ".tar.gz", true)));
    const manifest = archiveEntries(native).find((e) => e.name === "manifest.json");
    assert.deepEqual(JSON.parse(manifest.text), { key: "abc" });
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("archives --mtime is deterministic per build and distinct across builds", () => {
  const root = mkdtempSync(join(tmpdir(), "comma-archives-mtime-"));
  const script = join(scriptsDir, "../../../../../systems/station/scripts/package-archive.py");
  const readFirstLocalDosTimeDate = (buf) => {
    assert.equal(buf.readUInt32LE(0), 0x04034b50, "zip local file header signature");
    return { modTime: buf.readUInt16LE(10), modDate: buf.readUInt16LE(12) };
  };
  try {
    const pack = (run, ext, mtime) => {
      const app = join(root, String(run), "Comma Staging.app");
      const out = join(root, `${run}${ext}`);
      for (const name of run % 2 ? ["Contents/Info.plist", "Contents/MacOS/app"] : ["Contents/MacOS/app", "Contents/Info.plist"]) {
        const path = join(app, name);
        writeFile(path, name, { exec: name.endsWith("/app") });
        utimesSync(path, run + 1000, (run + 1) * 100000000);
      }
      const args = [script, app, out, ...(mtime === undefined ? [] : ["--mtime", String(mtime)])];
      const result = spawnSync("python3", args, { encoding: "utf8" });
      return { result, out };
    };

    const mtime1152 = 1577836800 + 1152 * 2;
    const mtime1153 = 1577836800 + 1153 * 2;

    // Reproducible across build paths, filesystem mtimes, and file order for the same --mtime.
    const z1 = pack(1, ".zip", mtime1152);
    const z2 = pack(2, ".zip", mtime1152);
    assert.equal(z1.result.status, 0, z1.result.stderr);
    assert.equal(z2.result.status, 0, z2.result.stderr);
    assert.deepEqual(readFileSync(z1.out), readFileSync(z2.out));

    const t1 = pack(3, ".tar.gz", mtime1152);
    const t2 = pack(4, ".tar.gz", mtime1152);
    assert.equal(t1.result.status, 0, t1.result.stderr);
    assert.equal(t2.result.status, 0, t2.result.stderr);
    assert.deepEqual(readFileSync(t1.out), readFileSync(t2.out));

    // Distinct build codes produce distinct DOS timestamps (never DOS epoch 1980-01-01 = date 0x0021, time 0x0000).
    const zNext = pack(5, ".zip", mtime1153);
    assert.equal(zNext.result.status, 0, zNext.result.stderr);
    const d1152 = readFirstLocalDosTimeDate(readFileSync(z1.out));
    const d1153 = readFirstLocalDosTimeDate(readFileSync(zNext.out));
    assert.notDeepEqual(d1152, { modTime: 0, modDate: 0x0021 });
    assert.notDeepEqual(d1152, d1153);

    if (process.platform === "darwin") {
      const u1 = join(root, "u1152");
      const u2 = join(root, "u1153");
      mkdirSync(u1, { recursive: true });
      mkdirSync(u2, { recursive: true });
      assert.equal(spawnSync("ditto", ["-x", "-k", z1.out, u1], { encoding: "utf8" }).status, 0);
      assert.equal(spawnSync("ditto", ["-x", "-k", zNext.out, u2], { encoding: "utf8" }).status, 0);
      const st1 = statSync(join(u1, "Comma Staging.app"));
      const st2 = statSync(join(u2, "Comma Staging.app"));
      assert.equal(Math.round((st2.mtimeMs - st1.mtimeMs) / 1000), 2);
    }

    // Invalid / out-of-range --mtime values fail fast.
    for (const [ext, bad] of [
      [".zip", "-1"],
      [".zip", "not-a-number"],
      [".zip", "0"],
      [".zip", "5000000000"],
      [".tar.gz", "5000000000"],
    ]) {
      const r = pack(10, ext, bad);
      assert.notEqual(r.result.status, 0, `expected failure for ${ext} --mtime ${bad}`);
    }

    // package.sh macOS archive step must pass --mtime "$archive_mtime" derived from code.
    const pkgSh = readFileSync(packageScript, "utf8");
    assert.match(pkgSh, /archive_mtime=\$\(\(1577836800 \+ code \* 2\)\)/);
    assert.match(pkgSh, /python3 "\$archive" "\$app" "\$zip" --mtime "\$archive_mtime"/);
    assert.match(pkgSh, /python3 "\$archive" "\$app" "\$tgz" --mtime "\$archive_mtime"/);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("unified-win-archive.py: what Velopack puts in current\\, its own programs left out, and nothing without the update helper", () => {
  const root = mkdtempSync(join(tmpdir(), "comma-unified-win-"));
  try {
    const pack = (name, files) => {
      const path = join(root, name);
      const r = spawnSync("python3", ["-c", "import json,sys,zipfile\nz=zipfile.ZipFile(sys.argv[1],'w')\nfor n,t in json.loads(sys.argv[2]).items(): z.writestr(n,t)\nz.close()", path, JSON.stringify(files)]);
      assert.equal(r.status, 0, String(r.stderr));
      return path;
    };
    const app = {
      "surf.comma.desktop.staging.nuspec": "nuspec",
      "lib/app/comma-staging.exe": "program",
      "lib/app/comma-staging_ExecutionStub.exe": "stub",
      "lib/app/Squirrel.exe": "velopack",
      "lib/app/sq.version": "version",
      "lib/app/invar-updater.exe": "helper",
      "lib/app/resources/build.json": "{}",
    };
    const out = join(root, "Comma-Staging-109-x64-win.zip");
    const make = (nupkg) => spawnSync("python3", [join(scriptsDir, "unified-win-archive.py"), nupkg, "comma-staging.exe", out], { encoding: "utf8" });
    const r = make(pack("full.nupkg", app));
    assert.equal(r.status, 0, r.stderr);
    assert.deepEqual(
      Object.fromEntries(archiveEntries(out).map((e) => [e.name, e.text])),
      { "comma-staging.exe": "program", "invar-updater.exe": "helper", "resources/build.json": "{}", "sq.version": "version" },
    );
    const { "lib/app/invar-updater.exe": _, ...without } = app;
    const refused = make(pack("without.nupkg", without));
    assert.notEqual(refused.status, 0);
    assert.match(refused.stderr, /no invar-updater\.exe/);
    assert.notEqual(make(pack("unsafe.nupkg", { ...app, "lib/app/../../x": "x" })).status, 0);

    // Mixed ZIP_DEFLATED, ZIP_STORED, non-ASCII UTF-8 filenames, and data-descriptor (0x8) fallback.
    const mixedNupkg = join(root, "mixed.nupkg");
    const mixedOut = join(root, "mixed-out.zip");
    const buildMixed = spawnSync("python3", ["-c", `
import struct, sys, zlib, zipfile
nupkg_path = sys.argv[1]
with zipfile.ZipFile(nupkg_path, "w") as z:
    zi_def = zipfile.ZipInfo("lib/app/comma-staging.exe", (2026, 12, 30, 12, 0, 0))
    zi_def.compress_type = zipfile.ZIP_DEFLATED
    z.writestr(zi_def, b"deflated-exe-" * 2000)

    zi_sto = zipfile.ZipInfo("lib/app/sq.version", (2026, 12, 30, 12, 0, 0))
    zi_sto.compress_type = zipfile.ZIP_STORED
    z.writestr(zi_sto, b"2.0.0-pion.99")

    zi_upd = zipfile.ZipInfo("lib/app/invar-updater.exe", (2026, 12, 30, 12, 0, 0))
    zi_upd.compress_type = zipfile.ZIP_DEFLATED
    z.writestr(zi_upd, b"updater-body-" * 500)

    zi_utf8 = zipfile.ZipInfo("lib/app/resources/\\u4e2d\\u6587-\\u03b1.txt", (2026, 12, 30, 12, 0, 0))
    zi_utf8.compress_type = zipfile.ZIP_DEFLATED
    z.writestr(zi_utf8, "UTF-8 \\u5185\\u5bb9".encode("utf-8"))

    zi_empty = zipfile.ZipInfo("lib/app/resources/empty.bin", (2026, 12, 30, 12, 0, 0))
    zi_empty.compress_type = zipfile.ZIP_STORED
    z.writestr(zi_empty, b"")

    # Entry with data-descriptor flag (0x8) and zeroed local header sizes: forces fallback path.
    dd_name = b"lib/app/resources/build.json"
    dd_payload = b'{"channel":"staging","fallback":true}'
    dd_crc = zlib.crc32(dd_payload) & 0xFFFFFFFF
    co = zlib.compressobj(6, zlib.DEFLATED, -zlib.MAX_WBITS)
    dd_comp = co.compress(dd_payload) + co.flush()
    dd_offset = z.fp.tell()
    local_hdr = struct.pack("<4s5H3I2H", b"PK\\x03\\x04", 20, 0x8, zipfile.ZIP_DEFLATED, 0, 0, 0, 0, 0, len(dd_name), 0)
    z.fp.write(local_hdr + dd_name + dd_comp + struct.pack("<4s3I", b"PK\\x07\\x08", dd_crc, len(dd_comp), len(dd_payload)))
    zi_dd = zipfile.ZipInfo("lib/app/resources/build.json", (1980, 1, 1, 0, 0, 0))
    zi_dd.compress_type = zipfile.ZIP_DEFLATED
    zi_dd.flag_bits = 0x8
    zi_dd.CRC = dd_crc
    zi_dd.compress_size = len(dd_comp)
    zi_dd.file_size = len(dd_payload)
    zi_dd.header_offset = dd_offset
    z.filelist.append(zi_dd)
    z.NameToInfo[zi_dd.filename] = zi_dd
    z._didModify = True
    z.start_dir = z.fp.tell()
`, mixedNupkg], { encoding: "utf8" });
    assert.equal(buildMixed.status, 0, buildMixed.stderr);

    const runMixed = spawnSync("python3", [join(scriptsDir, "unified-win-archive.py"), mixedNupkg, "comma-staging.exe", mixedOut], { encoding: "utf8" });
    assert.equal(runMixed.status, 0, runMixed.stderr);

    // Verify integrity via Python testzip(), exact bytes vs source, compression types preserved, and UTF-8 flag.
    const verifyMixed = spawnSync("python3", ["-c", `
import sys, zipfile
src_p, out_p = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(src_p) as s, zipfile.ZipFile(out_p) as o:
    assert o.testzip() is None, "testzip failed"
    want = {e.filename[len("lib/app/"):]: (s.read(e), e.compress_type, e.flag_bits) for e in s.infolist() if e.filename.startswith("lib/app/")}
    got = {e.filename: (o.read(e), e.compress_type, e.flag_bits) for e in o.infolist()}
    assert set(got) == set(want), (sorted(got), sorted(want))
    for name in want:
        assert got[name][0] == want[name][0], f"content mismatch: {name}"
    assert got["sq.version"][1] == zipfile.ZIP_STORED
    assert got["resources/empty.bin"][1] == zipfile.ZIP_STORED
    assert got["comma-staging.exe"][1] == zipfile.ZIP_DEFLATED
    assert got["resources/build.json"][1] == zipfile.ZIP_DEFLATED
    assert (got["resources/build.json"][2] & 0x8) == 0
    assert (got["resources/\\u4e2d\\u6587-\\u03b1.txt"][2] & 0x800) == 0x800
`, mixedNupkg, mixedOut], { encoding: "utf8" });
    assert.equal(verifyMixed.status, 0, verifyMixed.stderr);

    if (spawnSync("unzip", ["-v"], { encoding: "utf8" }).status === 0) {
      const unzipTest = spawnSync("unzip", ["-t", mixedOut], { encoding: "utf8" });
      assert.equal(unzipTest.status, 0, unzipTest.stderr + unzipTest.stdout);
    }

    // Unsupported compress_type (ZIP_BZIP2) must gracefully fall back without corrupt output.
    const fallbackOut = join(root, "fallback-out.zip");
    const bzipNupkg = join(root, "bzip.nupkg");
    const makeBzip = spawnSync("python3", ["-c", `
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as z:
    for n, d, ct in [
        ("lib/app/comma-staging.exe", b"exe-data", zipfile.ZIP_DEFLATED),
        ("lib/app/sq.version", b"2.0.0", zipfile.ZIP_BZIP2),
        ("lib/app/invar-updater.exe", b"upd", zipfile.ZIP_DEFLATED),
        ("lib/app/resources/build.json", b"{}", zipfile.ZIP_DEFLATED),
    ]:
        zi = zipfile.ZipInfo(n, (2026, 12, 30, 12, 0, 0))
        zi.compress_type = ct
        z.writestr(zi, d)
`, bzipNupkg], { encoding: "utf8" });
    if (makeBzip.status === 0) {
      const runBzip = spawnSync("python3", [join(scriptsDir, "unified-win-archive.py"), bzipNupkg, "comma-staging.exe", fallbackOut], { encoding: "utf8" });
      assert.equal(runBzip.status, 0, runBzip.stderr);
      const checkBzip = spawnSync("python3", ["-c", `
import sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as o:
    assert o.testzip() is None
    assert o.read("sq.version") == b"2.0.0"
    assert o.getinfo("sq.version").compress_type == zipfile.ZIP_DEFLATED
`, fallbackOut], { encoding: "utf8" });
      assert.equal(checkBzip.status, 0, checkBzip.stderr);
    }

    // Mismatched local header CRC/size forces fallback rather than emitting a corrupt raw stream.
    const mismatchNupkg = join(root, "mismatch.nupkg");
    const mismatchOut = join(root, "mismatch-out.zip");
    const makeMismatch = spawnSync("python3", ["-c", `
import struct, sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as z:
    for n, d in [
        ("lib/app/comma-staging.exe", b"exe-data"),
        ("lib/app/sq.version", b"2.0.0"),
        ("lib/app/invar-updater.exe", b"upd"),
        ("lib/app/resources/build.json", b"{}"),
    ]:
        zi = zipfile.ZipInfo(n, (2026, 12, 30, 12, 0, 0))
        zi.compress_type = zipfile.ZIP_DEFLATED
        z.writestr(zi, d)
# Flip local header CRC field while keeping central-directory CRC valid: raw copy rejects and falls back.
data = bytearray(open(sys.argv[1], "rb").read())
assert data[:4] == b"PK\\x03\\x04"
data[14] ^= 0xFF
open(sys.argv[1], "wb").write(data)
`, mismatchNupkg], { encoding: "utf8" });
    assert.equal(makeMismatch.status, 0, makeMismatch.stderr);
    const runMismatch = spawnSync("python3", [join(scriptsDir, "unified-win-archive.py"), mismatchNupkg, "comma-staging.exe", mismatchOut], { encoding: "utf8" });
    assert.equal(runMismatch.status, 0, runMismatch.stderr);
    const checkMismatch = spawnSync("python3", ["-c", `
import sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as o:
    assert o.testzip() is None
    assert o.read("comma-staging.exe") == b"exe-data"
`, mismatchOut], { encoding: "utf8" });
    assert.equal(checkMismatch.status, 0, checkMismatch.stderr);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});
