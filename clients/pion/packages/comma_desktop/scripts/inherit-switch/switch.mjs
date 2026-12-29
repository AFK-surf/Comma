#!/usr/bin/env node
// Moves the Electron app's users of a channel (Windows staging/prod, or macOS staging) to the Pion build (an
// inheriting build that velopack-bridge.mjs packs as the Electron app's next Velopack release), puts them back, and
// feeds the switched build's own updater (Velopack on Windows; Invar's signed feed via publish-release.mjs on macOS).
// The Electron release of the channel runs by hand only and shares this workflow's concurrency group (Windows staging:
// windows-staging-feed; Windows prod: electron-release-production; macOS staging: electron-release-staging), so these
// feeds have one writer at a time.
//
//   node switch.mjs preflight --dir <release dir> --version 2.0.0-pion.<n> --sha256 <nupkg sha256> [--out <dir>]
//   node switch.mjs publish --dir <release dir> --version <v> --sha256 <s> --run <id> --public-base <url> [--wait-s <n>]
//   node switch.mjs withdraw --run <id of the publish>
//   node switch.mjs inherit-publish --dir <release dir> --version <v> --sha256 <s>
// Each takes --channel staging|prod (default staging) and --platform win-x64|mac-arm64 (default win-x64; mac-arm64
// supports staging only and also takes --invar-dir <dir> and --invar-sha256 <zip sha256> for preflight/publish and
// inherit-publish). channelConfig names each channel and platform's prefixes and files.
//
// publish: the three files the Electron feed's publish replaces (for staging releases.staging.json, RELEASES-staging,
// assets.staging.json) are kept as they are under <ops prefix>/<run>/before/; the inherit feed is published first
// (release-storage.mjs on Windows, publish-release.mjs on macOS), then release-storage.mjs publishes the transition package
// to the Electron feed; the feed and its Full are read back from the public address. If the Electron publish fails, or
// the public address serves another entry or package for this version, the kept files are put back (the feed last) and
// the run fails.
// withdraw: puts a publish run's kept files back, only while the feed still serves that run's package (target.json; a
// run already put back is left as it is). inherit-publish: a later version to the inherit prefix only.
// (macOS: the feed's signing key and pion-release as publish-release.mjs says; --public-base also for inherit-publish)
// The store: the aws CLI on PATH with INHERIT_S3_ENDPOINT, INHERIT_S3_BUCKET and the CLI's own credentials.
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { cpSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

import { feedNames, readRelease, signedRelease } from "../publish-release.mjs";

const CHANNELS = {
  staging: {
    platform: "win-x64",
    inheritKind: "velopack",
    oldPrefix: "comma/electron/staging/win32",
    inheritPrefix: "comma/pion/staging-inherit/win-x64",
    opsPrefix: "ops/inherit-switch",
    packageId: "surf.comma.desktop.staging",
    feed: "releases.staging.json",
    manifest: "assets.staging.json",
    releases: "RELEASES-staging",
    dmgPointer: "dmg.staging.txt",
    setupPointer: "setup.staging.txt",
    portableZip: "surf.comma.desktop.staging-staging-Portable.zip",
    // (the feed last when they are put back)
    replaced: ["assets.staging.json", "RELEASES-staging", "releases.staging.json"],
    publishCmd: "publish-staging",
    fileOf: (v) => `surf.comma.desktop.staging-${v}-staging-full.nupkg`,
  },
  prod: {
    platform: "win-x64",
    inheritKind: "velopack",
    oldPrefix: "comma/electron/prod/win32",
    inheritPrefix: "comma/pion/prod-inherit/win-x64",
    opsPrefix: "ops/inherit-switch-prod",
    packageId: "surf.comma.desktop",
    feed: "releases.prod.json",
    manifest: "assets.prod.json",
    releases: "RELEASES-prod",
    dmgPointer: "dmg.prod.txt",
    setupPointer: "setup.prod.txt",
    portableZip: "surf.comma.desktop-prod-Portable.zip",
    replaced: ["assets.prod.json", "RELEASES-prod", "releases.prod.json"],
    publishCmd: "publish-prod",
    fileOf: (v) => `surf.comma.desktop-${v}-prod-full.nupkg`,
  },
};

const MAC_CHANNELS = {
  staging: {
    platform: "mac-arm64",
    inheritKind: "invar",
    oldPrefix: "comma/electron/staging",
    inheritPrefix: "comma/pion/staging-inherit/mac-arm64",
    inheritBasePrefix: "comma/pion/staging-inherit",
    opsPrefix: "ops/inherit-switch-mac",
    packageId: "surf.comma.desktop.staging",
    feed: "releases.staging.json",
    manifest: "assets.staging.json",
    releases: "RELEASES-staging",
    dmgPointer: "dmg.staging.txt",
    setupPointer: "setup.staging.txt",
    portableZip: "surf.comma.desktop.staging-staging-Portable.zip",
    replaced: ["assets.staging.json", "RELEASES-staging", "releases.staging.json"],
    publishCmd: "publish-staging",
    fileOf: (v) => `surf.comma.desktop.staging-${v}-staging-full.nupkg`,
  },
};

/** A channel and platform's prefixes, files and publish command; any other combination stops. */
export function channelConfig(channel = "staging", platform = "win-x64") {
  if (platform === "win-x64") {
    if (!Object.hasOwn(CHANNELS, channel)) stop(`--channel is staging or prod, not ${channel}`);
    return CHANNELS[channel];
  }
  if (platform === "mac-arm64") {
    if (!Object.hasOwn(MAC_CHANNELS, channel)) stop(`--platform mac-arm64 supports staging only, not ${channel}`);
    return MAC_CHANNELS[channel];
  }
  stop(`--platform is win-x64 or mac-arm64, not ${platform}`);
}

export const OLD_PREFIX = CHANNELS.staging.oldPrefix;
export const INHERIT_PREFIX = CHANNELS.staging.inheritPrefix;
export const OPS_PREFIX = CHANNELS.staging.opsPrefix;
export const PACKAGE_ID = CHANNELS.staging.packageId;
export const REPLACED = CHANNELS.staging.replaced;
const { parseAssetManifest, parsePointer, parseReleaseFeed } = await import(new URL("../../../../../apps/electron/scripts/release-storage.mjs", import.meta.url).href);
const { mergeReleaseFeed } = await import(new URL("../../../../../apps/electron/scripts/release-feed.mjs", import.meta.url).href);
const here = dirname(fileURLToPath(import.meta.url));
const releaseStorage = resolve(here, "../../../../../apps/electron/scripts/release-storage.mjs");
const publishRelease = resolve(here, "../publish-release.mjs");

export class Stop extends Error {}
const stop = (why) => {
  throw new Stop(why);
};
const sha1 = (b) => createHash("sha1").update(b).digest("hex");
const sha256 = (b) => createHash("sha256").update(b).digest("hex");
const tracksActive = (cfg) => cfg.inheritKind === "invar";
const activeKey = (cfg) => `${cfg.opsPrefix}/active.json`;

function store() {
  const s = { endpoint: process.env.INHERIT_S3_ENDPOINT, bucket: process.env.INHERIT_S3_BUCKET };
  if (!s.endpoint || !s.bucket) stop("INHERIT_S3_ENDPOINT and INHERIT_S3_BUCKET are needed");
  return s;
}

function aws(s, args) {
  return spawnSync("aws", ["--endpoint-url", s.endpoint, ...args], { encoding: "buffer", maxBuffer: 2 * 1024 ** 3 });
}

/** An object's bytes, or null when the store says it is not there; anything else throws (the key only, no bucket). */
function get(s, key) {
  const r = aws(s, ["s3", "cp", `s3://${s.bucket}/${key}`, "-", "--only-show-errors"]);
  if (r.status === 0) return r.stdout;
  if (/\b(404|Not Found|NoSuchKey|does not exist)\b/.test(r.stderr.toString())) return null;
  throw new Error(`reading ${key} failed`);
}

function put(s, key, bytes) {
  const path = join(mkdtempSync(join(tmpdir(), "inherit-put-")), "object");
  writeFileSync(path, bytes);
  const type = key.endsWith(".json") ? "application/json" : "text/plain";
  if (aws(s, ["s3", "cp", path, `s3://${s.bucket}/${key}`, "--content-type", type, "--only-show-errors"]).status !== 0) throw new Error(`writing ${key} failed`);
  const back = get(s, key);
  if (!back || !back.equals(bytes)) stop(`${key} did not read back as written`);
}

function del(s, key) {
  if (aws(s, ["s3", "rm", `s3://${s.bucket}/${key}`, "--only-show-errors"]).status !== 0) throw new Error(`deleting ${key} failed`);
  if (get(s, key) !== null) stop(`${key} was not deleted`);
}

function readActive(s, cfg) {
  const raw = get(s, activeKey(cfg));
  if (!raw) return null;
  let parsed;
  try {
    parsed = JSON.parse(raw.toString("utf8"));
  } catch (e) {
    stop(`${activeKey(cfg)} is not valid JSON: ${e.message}`);
  }
  if (typeof parsed?.run !== "string" || !parsed.run || (parsed.state !== "switching" && parsed.state !== "active")) {
    stop(`${activeKey(cfg)} is invalid`);
  }
  return parsed;
}

function writeActive(s, cfg, state, { run, version, digest, size }) {
  put(s, activeKey(cfg), Buffer.from(JSON.stringify({ run, version, sha256: digest, size, state })));
}

function clearActive(s, cfg) {
  if (get(s, activeKey(cfg)) !== null) del(s, activeKey(cfg));
}

/** The feed's Full for `version` is this package: id, version, type, file name, size and SHA-256. */
export function entryIsThis(feed, version, digest, size, channel = "staging", platform = "win-x64") {
  const cfg = channelConfig(channel, platform);
  const e = (feed?.Assets ?? []).find((a) => a.Version === version && a.Type === "Full");
  if (!e) return null;
  return e.PackageId === cfg.packageId && e.FileName === cfg.fileOf(version) && e.Size === size && e.SHA256?.toLowerCase() === digest;
}

/** The Velopack release dir: the publisher's own checks of its local files (release-storage.mjs, as publish-staging reads
 *  them before its first upload), then this package as its feed's one Full, and no installer pointer or vpk portable. */
export function checkDir(dir, version, digest, channel = "staging", platform = "win-x64") {
  const cfg = channelConfig(channel, platform);
  if (!/^2\.0\.0-pion\.[1-9]\d*$/.test(version)) stop(`${version} is not a 2.0.0-pion.<n> version`);
  try {
    // (and every file the feed or the manifest names is in the dir, as stated: the publisher checks that only remotely,
    // after its upload)
    for (const a of parseReleaseFeed(join(dir, cfg.feed))) {
      const b = readFileSync(join(dir, a.fileName));
      if (b.length !== a.size || sha256(b) !== a.sha256.toLowerCase()) throw new Error(`${a.fileName} is not the size and SHA-256 the feed states`);
    }
    for (const n of parseAssetManifest(join(dir, cfg.manifest))) readFileSync(join(dir, n));
    parsePointer(join(dir, cfg.dmgPointer), { required: false, kind: "dmg" });
    parsePointer(join(dir, cfg.setupPointer), { required: false, kind: "setup" });
  } catch (e) {
    stop(`the publisher refuses the release dir: ${e.message}`);
  }
  let bytes;
  try {
    bytes = readFileSync(join(dir, cfg.fileOf(version)));
  } catch {
    stop(`the release dir holds no ${cfg.fileOf(version)} (a ${channel} package)`);
  }
  if (sha256(bytes) !== digest) stop(`${cfg.fileOf(version)} is not the package of SHA-256 ${digest}`);
  const expectedFile = cfg.fileOf(version);
  const expectedSha1 = sha1(bytes);
  const feed = JSON.parse(readFileSync(join(dir, cfg.feed), "utf8"));
  if ((feed.Assets ?? []).filter((a) => a.Type === "Full").length !== 1 || !entryIsThis(feed, version, digest, bytes.length, channel, platform)) stop("the release dir's feed does not list this package as its one Full");
  const manifest = JSON.parse(readFileSync(join(dir, cfg.manifest), "utf8"));
  if (!Array.isArray(manifest) || manifest.length === 0) stop(`${cfg.manifest} must be a non-empty array`);
  const manifestFull = manifest.filter((a) => typeof a?.Type === "string" && a.Type.toLowerCase() === "full");
  if (manifestFull.length !== 1 || manifestFull[0]?.RelativeFileName !== expectedFile) {
    stop(`${cfg.manifest} does not list ${expectedFile} as its one Full`);
  }
  let releasesRaw;
  try {
    releasesRaw = readFileSync(join(dir, cfg.releases), "utf8");
  } catch {
    stop(`the release dir holds no ${cfg.releases}`);
  }
  const releaseLines = releasesRaw.replace(/^\uFEFF/, "").replace(/(?:\r?\n)+$/, "").split(/\r?\n/);
  if (releaseLines.length === 0 || (releaseLines.length === 1 && releaseLines[0] === "")) {
    stop(`${cfg.releases} is empty`);
  }
  let hasExpectedRelease = false;
  for (const line of releaseLines) {
    const m = /^([0-9a-fA-F]{40})\s+(\S+)\s+(\d+)$/.exec(line);
    if (!m) stop(`${cfg.releases} has an invalid line: ${JSON.stringify(line)}`);
    const [, lineSha1, lineFile, lineSize] = m;
    if (lineFile === expectedFile) {
      if (lineSha1.toLowerCase() !== expectedSha1 || Number(lineSize) !== bytes.length) {
        stop(`${cfg.releases} entry for ${expectedFile} does not match its SHA-1 and size`);
      }
      hasExpectedRelease = true;
    }
  }
  if (!hasExpectedRelease) stop(`${cfg.releases} does not list ${expectedFile}`);
  for (const n of [cfg.setupPointer, cfg.dmgPointer, cfg.portableZip]) {
    try {
      readFileSync(join(dir, n));
      stop(`the release dir holds ${n}`);
    } catch (e) {
      if (e instanceof Stop) throw e;
    }
  }
  return bytes.length;
}

/** The Invar update dir (macOS inherit feed): build.json and the one archive it names, of this version and SHA-256, and
 *  nothing else (publish-release.mjs uploads every other file there). As the feed will say it. */
export function checkInvarDir(invarDir, version, invarDigest) {
  if (!invarDir) stop("--invar-dir is required for mac-arm64");
  if (!/^2\.0\.0-pion\.[1-9]\d*$/.test(version)) stop(`${version} is not a 2.0.0-pion.<n> version`);
  let release;
  try {
    release = readRelease(invarDir, "mac-arm64");
  } catch (e) {
    stop(`the invar dir holds no release: ${e.message}`);
  }
  if (release.version !== version) stop(`build.json version is ${release.version}, not ${version}`);
  const files = readdirSync(invarDir).sort();
  const expected = ["build.json", release.local].sort();
  if (files.length !== expected.length || files.some((f, i) => f !== expected[i])) {
    stop(`the invar dir must contain only ${expected.join(" and ")}, found ${files.join(", ")}`);
  }
  if (invarDigest && release.sha256 !== invarDigest.toLowerCase()) stop(`${release.local} is not the archive of SHA-256 ${invarDigest}`);
  return { version, versionCode: release.build, file: release.file, sha256: release.sha256, size: release.size };
}

/** The three Electron files as they are now; each must be there. */
function current(s, cfg) {
  return Object.fromEntries(
    cfg.replaced.map((n) => {
      const b = get(s, `${cfg.oldPrefix}/${n}`);
      if (!b) stop(`${cfg.oldPrefix}/${n} is not there`);
      return [n, b];
    }),
  );
}

/** The Velopack inherit feed lists no Full at or above `version` but this very package (a run that stopped after it):
 *  a fix already out is never taken out of it. */
function forwardOnly(s, version, digest, cfg) {
  const now = get(s, `${cfg.inheritPrefix}/${cfg.feed}`);
  const n = (v) => Number(/^2\.0\.0-pion\.(\d+)$/.exec(v)?.[1] ?? Infinity);
  for (const a of now ? JSON.parse(now.toString("utf8")).Assets ?? [] : []) {
    const same = a.Version === version && a.PackageId === cfg.packageId && a.SHA256?.toLowerCase() === digest;
    if (a.Type === "Full" && !same && n(a.Version) >= n(version)) stop(`${cfg.inheritPrefix} already lists ${a.Version}; forward only`);
  }
}

/** The Invar inherit feed offers no build newer than `invarFeed.versionCode`, and if it already offers that build it
 *  must be this exact archive (idempotent retry). alreadySame: under both names; one that is missing or does not verify
 *  is publish-release.mjs's to finish or refuse. */
function forwardOnlyInvar(s, invarFeed, cfg) {
  const raw = get(s, `${cfg.inheritPrefix}/release.json`);
  if (!raw) return { alreadySame: false };
  const pub = JSON.parse(raw.toString("utf8"));
  if (!Number.isSafeInteger(pub?.versionCode)) stop(`${cfg.inheritPrefix}/release.json has invalid versionCode`);
  if (pub.versionCode > invarFeed.versionCode) {
    stop(`${cfg.inheritPrefix} already offers build ${pub.versionCode}; forward only`);
  }
  if (pub.versionCode === invarFeed.versionCode) {
    const same = pub.file === invarFeed.file && pub.size === invarFeed.size && pub.sha256?.toLowerCase() === invarFeed.sha256;
    if (!same) stop(`${cfg.inheritPrefix} already offers build ${pub.versionCode} with a different archive`);
    return { alreadySame: Boolean(get(s, `${cfg.inheritPrefix}/${feedNames(cfg.platform).manifest}`)?.equals(raw)) };
  }
  return { alreadySame: false };
}

function invarEntryIsThis(feed, invarFeed) {
  return (
    feed?.version === invarFeed.version &&
    feed?.versionCode === invarFeed.versionCode &&
    feed?.file === invarFeed.file &&
    feed?.size === invarFeed.size &&
    feed?.sha256?.toLowerCase() === invarFeed.sha256
  );
}

/** Reads only: the release dir(s), an Electron feed that does not list this version yet (one switch per version: a switch
 *  already out is withdrawn by the run that published it; macOS also refuses switching over any active Pion Full), and
 *  the inherit feed forward only. */
export function preflight(s, dir, version, digest, channel = "staging", { platform = "win-x64", invarDir, invarDigest, mode = "publish" } = {}) {
  const cfg = channelConfig(channel, platform);
  let active = null;
  if (cfg.inheritKind === "invar") {
    if (!/^[0-9a-f]{64}$/.test(invarDigest ?? "")) stop("--invar-sha256 must be 64 lowercase hex");
    const invarFeed = checkInvarDir(invarDir, version, invarDigest);
    forwardOnlyInvar(s, invarFeed, cfg);
    if (mode === "inherit-publish") return null;
    active = readActive(s, cfg);
    if (active?.state === "switching") {
      stop(`unfinished switch run ${active.run} (state: switching) is still recorded in ${activeKey(cfg)}: withdraw run ${active.run} first`);
    }
  }
  checkDir(dir, version, digest, channel, platform);
  const now = current(s, cfg);
  const activeFeed = JSON.parse(now[cfg.feed].toString("utf8"));
  if (entryIsThis(activeFeed, version, digest, 0, channel, platform) !== null) stop(`${cfg.oldPrefix}/${cfg.feed} already lists ${version}: withdraw it by the run that published it`);
  if (cfg.inheritKind === "invar") {
    const activePion = (activeFeed?.Assets ?? []).find((a) => typeof a?.Type === "string" && a.Type.toLowerCase() === "full" && typeof a?.Version === "string" && a.Version.includes("-pion."))?.Version;
    if (activePion) stop(`${cfg.oldPrefix}/${cfg.feed} already serves Pion ${activePion}: use inherit-publish for updates or withdraw first`);
    if (active) {
      stop(`switch run ${active.run} (${active.version ?? "unknown"}) is still active in ${activeKey(cfg)}: use inherit-publish for updates or withdraw run ${active.run} first`);
    }
  }
  if (cfg.inheritKind !== "invar") forwardOnly(s, version, digest, cfg);
  return now;
}

function publishFeed(s, prefix, dir, cfg) {
  // (on a copy: the publish writes the merged feed into the dir it is given)
  const copy = mkdtempSync(join(tmpdir(), "inherit-release-"));
  try {
    cpSync(dir, copy, { recursive: true });
    const r = spawnSync(process.execPath, [releaseStorage, cfg.publishCmd, "--release-dir", copy, "--endpoint", s.endpoint, "--bucket", s.bucket, "--prefix", prefix, "--dmg", "none"], { stdio: "inherit" });
    if (r.status !== 0) throw new Error(`${cfg.publishCmd} to ${prefix} failed`);
  } finally {
    rmSync(copy, { recursive: true, force: true });
  }
}

function publishInvarFeed(s, invarDir, cfg, channel, publicBase) {
  if (!publicBase) stop("--public-base is required to publish the Invar feed");
  const args = [publishRelease, "--platform", cfg.platform, "--dir", invarDir, "--prefix", cfg.inheritBasePrefix, "--channel", `${channel}-inherit`, "--public-base", publicBase];
  const r = spawnSync(process.execPath, args, { stdio: "inherit", env: { ...process.env, PUBLISH_S3_ENDPOINT: s.endpoint, PUBLISH_S3_BUCKET: s.bucket } });
  if (r.status !== 0) throw new Error(`publish-release to ${cfg.inheritPrefix} failed`);
}

/** Exact bytes release-storage.mjs writes for the three replaced Electron metadata files. */
function expectedWrittenFiles(dir, before, cfg) {
  const localFeedRaw = readFileSync(join(dir, cfg.feed));
  let mergedFeedRaw = localFeedRaw;
  let remoteFeed = null;
  const tmp = mkdtempSync(join(tmpdir(), "inherit-merge-"));
  try {
    const remotePath = join(tmp, cfg.feed);
    writeFileSync(remotePath, before[cfg.feed]);
    parseReleaseFeed(remotePath);
    remoteFeed = JSON.parse(before[cfg.feed].toString("utf8"));
  } catch {
    remoteFeed = null;
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
  if (remoteFeed) {
    const { feed, added } = mergeReleaseFeed(JSON.parse(localFeedRaw.toString("utf8")), remoteFeed);
    if (added > 0) mergedFeedRaw = Buffer.from(JSON.stringify(feed));
  }
  return Object.fromEntries(cfg.replaced.map((n) => [n, n === cfg.feed ? mergedFeedRaw : readFileSync(join(dir, n))]));
}

/** The store's feed, secondary metadata, and Full on `prefix` match what this run published. */
function readBack(s, prefix, version, digest, size, channel, platform = "win-x64", expectedWritten = null) {
  const cfg = channelConfig(channel, platform);
  const feed = get(s, `${prefix}/${cfg.feed}`);
  const pkg = get(s, `${prefix}/${cfg.fileOf(version)}`);
  if (!feed || !entryIsThis(JSON.parse(feed.toString("utf8")), version, digest, size, channel, platform) || !pkg || sha256(pkg) !== digest) stop(`${prefix} does not serve this package`);
  if (expectedWritten) {
    for (const n of cfg.replaced) {
      const got = get(s, `${prefix}/${n}`);
      if (!got || !got.equals(expectedWritten[n])) stop(`${prefix}/${n} did not read back as written`);
    }
  }
}

function readBackInvar(s, invarFeed, cfg, channel) {
  const { manifest, kind } = feedNames(cfg.platform);
  const live = get(s, `${cfg.inheritPrefix}/${manifest}`);
  if (!live) stop(`${cfg.inheritPrefix}/${manifest} is not there`);
  try {
    signedRelease(live, [process.env.COMMA_UPDATE_PUBLIC_KEY], { kind, channel: `${channel}-inherit` });
  } catch (e) {
    stop(`${cfg.inheritPrefix}/${manifest}: ${e.message}`);
  }
  const feed = get(s, `${cfg.inheritPrefix}/release.json`);
  const pkg = get(s, `${cfg.inheritPrefix}/${invarFeed.file}`);
  if (!feed?.equals(live) || !invarEntryIsThis(JSON.parse(feed.toString("utf8")), invarFeed) || !pkg || sha256(pkg) !== invarFeed.sha256) {
    stop(`${cfg.inheritPrefix} does not serve this Invar release`);
  }
}

/** The public address: the feed's Full for this version and the package it names are this package (and for macOS inherit,
 *  the Invar release feed and archive match as well; one deadline for every read). ok, wrong, or unconfirmed. */
export async function verifyPublic(base, version, digest, size, { waitS = 900, everyS = 15, channel = "staging", platform = "win-x64", invarFeed } = {}) {
  const cfg = channelConfig(channel, platform);
  const deadline = Date.now() + waitS * 1000;
  const read = async (prefix, key) => {
    const res = await fetch(`${base.replace(/\/+$/, "")}/${prefix}/${key}`, { redirect: "manual", cache: "no-store", signal: AbortSignal.timeout(Math.max(1, deadline - Date.now())) });
    return res.status === 200 ? Buffer.from(await res.arrayBuffer()) : null;
  };
  for (;;) {
    try {
      const feed = await read(cfg.oldPrefix, cfg.feed);
      // (the version not listed yet: wait; listed, but with no Full that is this package: wrong)
      const parsed = feed ? JSON.parse(feed.toString("utf8")) : null;
      const listed = parsed && (parsed.Assets ?? []).some((a) => a.Version === version);
      const is = listed && entryIsThis(parsed, version, digest, size, channel, platform);
      if (listed && !is) return "wrong";
      if (is) {
        const pkg = await read(cfg.oldPrefix, cfg.fileOf(version));
        if (pkg && sha256(pkg) !== digest) return "wrong";
        if (pkg) {
          if (!invarFeed) return "ok";
          const pubInvarRaw = await read(cfg.inheritPrefix, feedNames(cfg.platform).manifest);
          if (pubInvarRaw) {
            const pubInvar = JSON.parse(pubInvarRaw.toString("utf8"));
            if (pubInvar.versionCode === invarFeed.versionCode && !invarEntryIsThis(pubInvar, invarFeed)) return "wrong";
            if (invarEntryIsThis(pubInvar, invarFeed)) {
              const zip = await read(cfg.inheritPrefix, invarFeed.file);
              if (zip) return sha256(zip) === invarFeed.sha256 ? "ok" : "wrong";
            }
          }
        }
      }
    } catch {
      // (unreadable now: not seen yet)
    }
    if (Date.now() >= deadline) return "unconfirmed";
    await new Promise((r) => setTimeout(r, Math.min(everyS * 1000, Math.max(0, deadline - Date.now()))));
  }
}

// (only the three files the publish replaces: never the installer pointer or the installer)
function putBack(s, files, cfg) {
  for (const n of cfg.replaced) put(s, `${cfg.oldPrefix}/${n}`, files[n]);
}

function safeRestore(s, run, before, expectedWritten, cfg, reason) {
  if (tracksActive(cfg)) {
    const active = readActive(s, cfg);
    if (!active || active.run !== run) {
      stop(
        `${reason}; refusing automatic restore because ${activeKey(cfg)} names ${active ? `run ${active.run} (${active.state})` : "no active run"}, not run ${run}; current files preserved`,
      );
    }
  }
  const now = Object.fromEntries(cfg.replaced.map((n) => [n, get(s, `${cfg.oldPrefix}/${n}`)]));
  const foreign = cfg.replaced.filter((n) => !now[n] || (!now[n].equals(before[n]) && !now[n].equals(expectedWritten[n])));
  if (foreign.length > 0) {
    stop(`${reason}; refusing automatic restore because ${foreign.join(", ")} on ${cfg.oldPrefix} matches neither run ${run}'s written nor before snapshot; current files preserved`);
  }
  putBack(s, before, cfg);
  if (tracksActive(cfg)) clearActive(s, cfg);
}

export async function publish(s, { dir, version, digest, run, publicBase, waitS, channel = "staging", platform = "win-x64", invarDir, invarDigest }) {
  const cfg = channelConfig(channel, platform);
  if (!/^[A-Za-z0-9._-]+$/.test(run ?? "")) stop("--run is the workflow run's id");
  if (
    get(s, `${cfg.opsPrefix}/${run}/before/${cfg.feed}`) ||
    get(s, `${cfg.opsPrefix}/${run}/target.json`) ||
    (tracksActive(cfg) && get(s, `${cfg.opsPrefix}/${run}/written/${cfg.feed}`))
  ) {
    stop(`run ${run} kept files already`);
  }
  const size = checkDir(dir, version, digest, channel, platform);
  const invarFeed = cfg.inheritKind === "invar" ? checkInvarDir(invarDir, version, invarDigest) : undefined;
  const before = preflight(s, dir, version, digest, channel, { platform, invarDir, invarDigest, mode: "publish" });
  const expectedWritten = expectedWrittenFiles(dir, before, cfg);
  const writtenHashes = Object.fromEntries(cfg.replaced.map((n) => [n, sha256(expectedWritten[n])]));
  // (write target.json before before/* so a failed target.json write never leaves a targetless before/* snapshot;
  // on macOS also keep written/* before any feed moves)
  put(
    s,
    `${cfg.opsPrefix}/${run}/target.json`,
    Buffer.from(JSON.stringify({ ...(tracksActive(cfg) ? { run } : {}), version, sha256: digest, size, written: writtenHashes })),
  );
  for (const n of cfg.replaced) put(s, `${cfg.opsPrefix}/${run}/before/${n}`, before[n]);
  if (tracksActive(cfg)) {
    for (const n of cfg.replaced) put(s, `${cfg.opsPrefix}/${run}/written/${n}`, expectedWritten[n]);
  }
  if (invarFeed) {
    publishInvarFeed(s, invarDir, cfg, channel, publicBase);
    readBackInvar(s, invarFeed, cfg, channel);
  } else {
    publishFeed(s, cfg.inheritPrefix, dir, cfg);
    readBack(s, cfg.inheritPrefix, version, digest, size, channel, platform);
  }
  if (tracksActive(cfg)) writeActive(s, cfg, "switching", { run, version, digest, size });
  try {
    publishFeed(s, cfg.oldPrefix, dir, cfg);
    readBack(s, cfg.oldPrefix, version, digest, size, channel, platform, expectedWritten);
    if (tracksActive(cfg)) writeActive(s, cfg, "active", { run, version, digest, size });
  } catch (e) {
    safeRestore(s, run, before, expectedWritten, cfg, e.message);
    stop(`${e.message}; the kept files are back`);
  }
  const seen = await verifyPublic(publicBase, version, digest, size, { waitS, channel, platform, invarFeed });
  if (seen === "wrong") {
    safeRestore(s, run, before, expectedWritten, cfg, "the public address serves another entry or package for this version");
    stop("the public address serves another entry or package for this version; the kept files are back");
  }
  if (seen === "unconfirmed") stop(`not seen at the public address within ${waitS}s; published, nothing put back`);
}

export function withdraw(s, run, channel = "staging", platform = "win-x64") {
  const cfg = channelConfig(channel, platform);
  if (tracksActive(cfg)) {
    if (!/^[A-Za-z0-9._-]+$/.test(run ?? "")) stop("--run is the workflow run's id");
    const files = Object.fromEntries(cfg.replaced.map((n) => [n, get(s, `${cfg.opsPrefix}/${run}/before/${n}`)]));
    for (const n of cfg.replaced) if (!files[n]) stop(`run ${run} kept no ${n}; nothing is put back`);
    const target = get(s, `${cfg.opsPrefix}/${run}/target.json`);
    if (!target) stop(`run ${run} has no target.json; nothing is put back`);
    let t;
    try {
      t = JSON.parse(target.toString("utf8"));
    } catch (e) {
      stop(`run ${run} has invalid target.json: ${e.message}; nothing is put back`);
    }
    if (t?.run !== run || typeof t?.version !== "string" || typeof t?.sha256 !== "string" || !Number.isSafeInteger(t?.size) || !t?.written || typeof t.written !== "object") {
      stop(`run ${run} has incomplete target.json; nothing is put back`);
    }
    const written = Object.fromEntries(cfg.replaced.map((n) => [n, get(s, `${cfg.opsPrefix}/${run}/written/${n}`)]));
    for (const n of cfg.replaced) {
      if (!written[n]) stop(`run ${run} kept no written/${n}; nothing is put back`);
      if (typeof t.written[n] !== "string" || sha256(written[n]) !== t.written[n]) {
        stop(`run ${run} written/${n} does not match target.json; nothing is put back`);
      }
    }
    const active = readActive(s, cfg);
    if (active && active.run !== run) {
      stop(`cannot withdraw run ${run}: current ${active.state} run is ${active.run}; nothing is put back`);
    }
    const now = Object.fromEntries(cfg.replaced.map((n) => [n, get(s, `${cfg.oldPrefix}/${n}`)]));
    const allBefore = cfg.replaced.every((n) => now[n]?.equals(files[n]));
    if (!active) {
      if (allBefore) return "already";
      stop(`cannot withdraw run ${run}: no active or switching run is recorded and ${cfg.oldPrefix} does not match run ${run}'s before snapshot; nothing is put back`);
    }
    if (active.version !== t.version || active.sha256 !== t.sha256 || active.size !== t.size) {
      stop(`cannot withdraw run ${run}: ${activeKey(cfg)} metadata does not match target.json; nothing is put back`);
    }
    const foreign = cfg.replaced.filter((n) => !now[n] || (!now[n].equals(files[n]) && !now[n].equals(written[n])));
    if (foreign.length > 0) {
      stop(`cannot withdraw run ${run}: ${foreign.join(", ")} on ${cfg.oldPrefix} matches neither written nor before snapshot; nothing is put back`);
    }
    if (allBefore) {
      clearActive(s, cfg);
      return "already";
    }
    putBack(s, files, cfg);
    clearActive(s, cfg);
    return "withdrawn";
  }
  const files = Object.fromEntries(cfg.replaced.map((n) => [n, get(s, `${cfg.opsPrefix}/${run}/before/${n}`)]));
  for (const n of cfg.replaced) if (!files[n]) stop(`run ${run} kept no ${n}; nothing is put back`);
  // (a run published before target.json was kept is put back as it always was)
  const target = get(s, `${cfg.opsPrefix}/${run}/target.json`);
  if (target) {
    const t = JSON.parse(target.toString("utf8"));
    const now = Object.fromEntries(cfg.replaced.map((n) => [n, get(s, `${cfg.oldPrefix}/${n}`)]));
    if (cfg.replaced.every((n) => now[n]?.equals(files[n]))) return "already";
    let live = null;
    try {
      live = JSON.parse(now[cfg.feed]?.toString("utf8") ?? "null");
    } catch {}
    const partial =
      Boolean(t.written) &&
      now[cfg.feed]?.equals(files[cfg.feed]) &&
      cfg.replaced.every((n) => n === cfg.feed || now[n]?.equals(files[n]) || (typeof t.written[n] === "string" && now[n] && sha256(now[n]) === t.written[n]));
    if (!partial && !entryIsThis(live, t.version, t.sha256, t.size, channel, platform)) stop(`cannot withdraw run ${run}: the feed does not serve ${t.version}; nothing is put back`);
  }
  putBack(s, files, cfg);
  return "withdrawn";
}

export function inheritPublish(s, { dir, version, digest, channel = "staging", platform = "win-x64", invarDir, invarDigest, publicBase = "" }) {
  const cfg = channelConfig(channel, platform);
  if (cfg.inheritKind === "invar") {
    if (!/^[0-9a-f]{64}$/.test(invarDigest ?? "")) stop("--invar-sha256 must be 64 lowercase hex");
    const invarFeed = checkInvarDir(invarDir, version, invarDigest);
    const { alreadySame } = forwardOnlyInvar(s, invarFeed, cfg);
    publishInvarFeed(s, invarDir, cfg, channel, publicBase);
    readBackInvar(s, invarFeed, cfg, channel);
    return alreadySame ? "already" : "published";
  }
  const size = checkDir(dir, version, digest, channel, platform);
  forwardOnly(s, version, digest, cfg);
  publishFeed(s, cfg.inheritPrefix, dir, cfg);
  readBack(s, cfg.inheritPrefix, version, digest, size, channel, platform);
  return "published";
}

const ALLOWED_FLAGS = {
  preflight: new Set(["channel", "platform", "mode", "dir", "version", "sha256", "invar-dir", "invar-sha256", "out"]),
  publish: new Set(["channel", "platform", "dir", "version", "sha256", "invar-dir", "invar-sha256", "run", "public-base", "wait-s"]),
  withdraw: new Set(["channel", "platform", "run"]),
  "inherit-publish": new Set(["channel", "platform", "dir", "version", "sha256", "invar-dir", "invar-sha256", "public-base"]),
};

function parseCliArgs(cmd, rest) {
  if (!Object.hasOwn(ALLOWED_FLAGS, cmd)) stop("usage: switch.mjs preflight|publish|withdraw|inherit-publish ... (see the head of this file)");
  const allowed = ALLOWED_FLAGS[cmd];
  const o = {};
  for (let i = 0; i < rest.length; i += 2) {
    const rawFlag = rest[i];
    const value = rest[i + 1];
    if (!rawFlag?.startsWith("--")) stop(`unexpected argument ${rawFlag ?? ""}`);
    const name = rawFlag.slice(2);
    if (!allowed.has(name)) stop(`unknown option --${name} for ${cmd}`);
    if (Object.hasOwn(o, name)) stop(`duplicate option --${name}`);
    if (value === undefined || value === "" || value.startsWith("--")) stop(`--${name} needs a value`);
    o[name] = value;
  }
  return o;
}

async function main() {
  const [cmd, ...rest] = process.argv.slice(2);
  const o = parseCliArgs(cmd, rest);
  const channel = o.channel ?? "staging";
  const platform = o.platform ?? "win-x64";
  const cfg = channelConfig(channel, platform);
  const invarDir = o["invar-dir"] ? resolve(o["invar-dir"]) : undefined;
  const invarDigest = o["invar-sha256"];
  if (cfg.inheritKind !== "invar" && (invarDir || invarDigest)) stop("--invar-dir and --invar-sha256 are for mac-arm64 only");
  const s = store();
  if (cmd === "preflight") {
    const mode = o.mode ?? "publish";
    if (mode !== "publish" && mode !== "inherit-publish") stop(`--mode is publish or inherit-publish, not ${mode}`);
    const dir = o.dir ? resolve(o.dir) : undefined;
    if (mode !== "inherit-publish" && !dir) stop("--dir is required");
    const now = preflight(s, dir, o.version, o.sha256, channel, { platform, invarDir, invarDigest, mode });
    if (o.out && now) for (const n of cfg.replaced) (mkdirSync(o.out, { recursive: true }), writeFileSync(join(o.out, n), now[n]));
  } else if (cmd === "publish") {
    if (!o.dir) stop("--dir is required");
    const waitS = o["wait-s"] === undefined ? 900 : Number(o["wait-s"]);
    if (!Number.isFinite(waitS) || waitS <= 0) stop(`--wait-s must be a positive number, not ${o["wait-s"]}`);
    await publish(s, { dir: resolve(o.dir), version: o.version, digest: o.sha256, run: o.run, publicBase: o["public-base"], waitS, channel, platform, invarDir, invarDigest });
  } else if (cmd === "withdraw") {
    console.log(JSON.stringify({ withdraw: withdraw(s, o.run, channel, platform) }));
  } else if (cmd === "inherit-publish") {
    const dir = o.dir ? resolve(o.dir) : undefined;
    if (cfg.inheritKind !== "invar" && !dir) stop("--dir is required");
    console.log(JSON.stringify({ inheritPublish: inheritPublish(s, { dir, version: o.version, digest: o.sha256, channel, platform, invarDir, invarDigest, publicBase: o["public-base"] ?? "" }) }));
  }
  console.log(JSON.stringify({ step: cmd, channel, platform, ok: true }));
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  main().catch((e) => {
    console.error(`switch: ${e instanceof Stop ? "stopped: " : ""}${e.message ?? e}`);
    process.exit(e instanceof Stop ? 2 : 1);
  });
}
