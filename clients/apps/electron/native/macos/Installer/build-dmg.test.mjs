// node --test clients/apps/electron/native/macos/Installer/build-dmg.test.mjs
import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import {
  chmodSync,
  copyFileSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  readlinkSync,
  rmSync,
  statSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, describe, it } from "node:test";

const buildDmg = join(import.meta.dirname, "build-dmg.sh");

function run(command, args) {
  return execFileSync(command, args, { encoding: "utf8", stdio: "pipe" });
}

/** The system refuses to attach an image while it is busy with others, which a release job makes at the same time. */
function attach(dmg, volume) {
  const args = ["attach", "-nobrowse", "-readonly", "-mountpoint", volume, dmg];
  for (let attempt = 1; ; attempt++) {
    const result = spawnSync("hdiutil", args, { encoding: "utf8" });
    if (result.status === 0) return;
    if (attempt === 5 || !result.stderr.includes("temporarily unavailable")) {
      throw new Error(result.stderr);
    }
    // (a refused image can stay attached, without its volume)
    const images = run("hdiutil", ["info"]).split(/^=+$/m);
    const device = images
      .find((image) => image.includes(dmg))
      ?.match(/^\/dev\/disk\d+/m)?.[0];
    if (device) run("hdiutil", ["detach", "-force", device]);
    Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 1000);
  }
}

function makeApp(root, { id, version, name = "Comma" }) {
  const app = join(root, `${name}.app`);
  const contents = join(app, "Contents");
  mkdirSync(join(contents, "MacOS"), { recursive: true });
  mkdirSync(join(contents, "Resources"));
  copyFileSync("/usr/bin/true", join(contents, "MacOS/comma"));
  chmodSync(join(contents, "MacOS/comma"), 0o755);
  writeFileSync(join(contents, "Resources/version.txt"), version);
  symlinkSync("version.txt", join(contents, "Resources/current"));
  writeFileSync(
    join(contents, "Info.plist"),
    `<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>comma</string>
<key>CFBundleIdentifier</key><string>${id}</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>${version}</string>
</dict></plist>`
  );
  run("codesign", ["--force", "--sign", "-", app]);
  return app;
}

describe(
  "the macOS installer disk image",
  { skip: process.platform !== "darwin" },
  () => {
    const id = "test.comma.installer";
    let root;
    let volume;

    before(() => {
      root = mkdtempSync(join(tmpdir(), "comma-installer-test-"));
      volume = join(root, "volume");
      const dmg = join(root, "Comma.dmg");
      run("bash", [
        buildDmg,
        "--app",
        makeApp(root, { id, version: "1.10.0" }),
        "--channel",
        "prod",
        "--format",
        "ULFO",
        "--out",
        dmg,
      ]);
      attach(dmg, volume);
    });

    after(() => {
      if (existsSync(join(volume, "Comma.app"))) {
        run("hdiutil", ["detach", "-force", volume]);
      }
      rmSync(root, { recursive: true, force: true });
    });

    it("shows the app and the folder to drag it to", () => {
      assert.deepEqual(
        readdirSync(volume)
          .filter((name) => !name.startsWith("."))
          .toSorted(),
        ["Applications", "Comma.app"]
      );
      assert.equal(readlinkSync(join(volume, "Applications")), "/Applications");
      assert.ok(statSync(join(volume, ".DS_Store")).size > 0);
      assert.ok(statSync(join(volume, ".background/background.tiff")).size > 0);
    });

    it("packs the staging channel with its own window layout", () => {
      const stagingDmg = join(root, "Comma-Staging.dmg");
      const stagingVolume = join(root, "staging-volume");
      run("bash", [
        buildDmg,
        "--app",
        makeApp(root, {
          id: `${id}.staging`,
          version: "1.10.0",
          name: "Comma Staging",
        }),
        "--channel",
        "staging",
        "--format",
        "ULFO",
        "--out",
        stagingDmg,
      ]);
      attach(stagingDmg, stagingVolume);
      try {
        assert.deepEqual(
          readdirSync(stagingVolume)
            .filter((name) => !name.startsWith("."))
            .toSorted(),
          ["Applications", "Comma Staging.app"]
        );
        assert.equal(
          readlinkSync(join(stagingVolume, "Applications")),
          "/Applications"
        );
        assert.ok(statSync(join(stagingVolume, ".DS_Store")).size > 0);
        assert.ok(
          statSync(join(stagingVolume, ".background/background.tiff")).size > 0
        );
      } finally {
        run("hdiutil", ["detach", "-force", stagingVolume]);
      }
    });

    it("installs the app with its signature intact", () => {
      const installed = join(root, "installed/Comma.app");
      run("ditto", [join(volume, "Comma.app"), installed]);
      assert.equal(
        readFileSync(join(installed, "Contents/Resources/current"), "utf8"),
        "1.10.0"
      );
      run("codesign", ["--verify", "--deep", "--strict", installed]);
    });

    it("refuses an app the window has no place for", () => {
      const result = spawnSync("bash", [
        buildDmg,
        "--app",
        join(root, "Comma.app"),
        "--channel",
        "staging",
        "--format",
        "ULFO",
        "--out",
        join(root, "wrong.dmg"),
      ]);
      assert.equal(result.status, 2);
      assert.equal(existsSync(join(root, "wrong.dmg")), false);
    });
  }
);
