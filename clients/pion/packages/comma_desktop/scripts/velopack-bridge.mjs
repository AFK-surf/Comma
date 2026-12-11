#!/usr/bin/env node
// Packs an inheriting build (package.sh --identity inherit, package-win.ps1 -Identity inherit) as the next release of
// the Electron app's Velopack package, so the installed Electron app's own updater replaces itself with it
// (clients/apps/electron/src/updates.ts). For local drills, and for the release package the Pion desktop workflow
// makes (comma-pion-desktop-staging.yml, identity inherit) that the release workflow publishes: it writes the package
// and Velopack's channel files (this version's entry alone) into --out, publishes nothing to an update feed, never
// submits the app or an installer for notarization, and has vpk ask for no update of itself (--skip-updates). A signed
// build is timestamped as codesign does (`--timestamp`: Apple's timestamp service is asked). vpk is the one on PATH.
//
//   node scripts/velopack-bridge.mjs --app <Comma Staging.app | program folder> --version <x.y.z[-suffix]> --out <dir>
//
// The channel and identity are build.json's, which the packaging scripts write from what the program says it was
// built as (`comma_desktop --build-identity`). The version must be newer than every Electron release on that channel.
// Paths are made absolute: Velopack deletes a package it cannot read.
// macOS signing, as the Electron app's scripts/pack-velopack.ts: with COMMA_MACOS_SIGN=1, COMMA_MACOS_SIGN_IDENTITY and
// COMMA_MACOS_KEYCHAIN, vpk signs its `UpdateMac` and the bundle after it adds them (a bundle signed before that no
// longer validates). scripts/velopack-bridge-matrix.sh runs this script with the real vpk every way it can be asked.
// Windows: the package names the channel's package id as the AppUserModelID for shortcuts (vpk --aumid, the manifest's
// shortcutAumid). It is the id an inheriting program gives its process: package-win.ps1 packs no other, and the program
// starts as no other (velopack.pion start_identity_ok). Each apply sets it on every shortcut to the install (Desktop,
// Start menu, pinned: Velopack's shortcuts.rs), so the shortcuts and the running window are one app on the taskbar.
// Without it vpk names `velopack.<packId>`, which is no process's.
import { execFileSync } from "node:child_process";
import { existsSync, readFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { vpkEnvironment } from "./velopack-bridge-env.mjs";

// The Electron app's package ids and names (clients/apps/electron/src/release-config.ts).
const ELECTRON = {
  staging: { packId: "surf.comma.desktop.staging", title: "Comma Staging", exe: "comma-staging" },
  prod: { packId: "surf.comma.desktop", title: "Comma", exe: "comma" },
};

function fail(why) {
  console.error(`velopack-bridge: ${why}`);
  process.exit(2);
}

// The command line, read once: each option once, with a value that is not itself an option; nothing else.
const OPTIONS = ["--app", "--version", "--out"];
const given = {};
for (let i = 2; i < process.argv.length; i += 2) {
  const name = process.argv[i];
  const value = process.argv[i + 1];
  if (!OPTIONS.includes(name)) fail(`unknown argument ${name} (usage: --app <app> --version <version> --out <dir>)`);
  if (name in given) fail(`${name} given twice`);
  if (value === undefined || value === "" || value.startsWith("--")) fail(`${name} needs a value`);
  given[name] = value;
}
for (const name of OPTIONS) if (!(name in given)) fail(`${name} is required`);
const app = resolve(given["--app"]);
const version = given["--version"];
const out = resolve(given["--out"]);
if (!/^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$/.test(version)) fail(`--version must be <major>.<minor>.<patch>[-<suffix>] (got ${version})`);

const mac = app.endsWith(".app");
const buildJson = mac ? join(app, "Contents", "Resources", "build.json") : join(app, "resources", "build.json");
if (!existsSync(buildJson)) fail(`no build.json in ${app}`);
const build = JSON.parse(readFileSync(buildJson, "utf8"));
if (build.identity !== "inherit") fail(`${app} is not an inheriting build (build.json identity: ${build.identity ?? "own"})`);
const electron = ELECTRON[build.channel] ?? fail(`unknown channel ${build.channel}`);
const mainExe = mac ? "comma_desktop" : `${electron.exe}.exe`;
if (!existsSync(mac ? join(app, "Contents", "MacOS", mainExe) : join(app, mainExe))) fail(`${mainExe} not found in ${app}`);

const signed = mac && process.env.COMMA_MACOS_SIGN === "1";
const args = [
  // (vpk asks NuGet for a newer vpk unless told not to)
  "--skip-updates",
  "pack",
  "--packId", electron.packId,
  "--packTitle", electron.title,
  "--packVersion", version,
  "--channel", build.channel,
  "--packDir", app,
  "--mainExe", mainExe,
  "--outputDir", out,
  // (the package that replaces the installed Electron app, no installer: neither Setup.exe nor .pkg)
  "--noInst", "true",
];
if (!mac) args.push("--aumid", electron.packId);
if (signed) {
  const identity = process.env.COMMA_MACOS_SIGN_IDENTITY;
  const keychain = process.env.COMMA_MACOS_KEYCHAIN;
  if (!identity || !keychain) fail("COMMA_MACOS_SIGN=1 needs COMMA_MACOS_SIGN_IDENTITY and COMMA_MACOS_KEYCHAIN");
  // (vpk takes only a file named .entitlements; the nested programs keep package.sh's signatures)
  const entitlements = join(dirname(fileURLToPath(import.meta.url)), "entitlements.mac.entitlements");
  args.push("--signAppIdentity", identity, "--signEntitlements", entitlements, "--signDisableDeep", "true", "--keychain", keychain);
}

// (vpk's environment: velopack-bridge-env.mjs; every choice is on the command line above)
const env = vpkEnvironment(process.env, process.platform);

console.log(`velopack-bridge: ${electron.packId} ${version} (${build.channel}) from ${app}`);
console.log(`velopack-bridge: vpk ${args.map((a) => (/[\s"]/.test(a) ? JSON.stringify(a) : a)).join(" ")}`);
console.log(`velopack-bridge: ${signed ? "signed" : "not signed"}, never notarized`);
execFileSync("vpk", args, { stdio: "inherit", env });
