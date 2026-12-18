#!/usr/bin/env node
// Moves the Electron app's Windows users of a channel (staging, or prod) to the Pion build (an inheriting build that
// velopack-bridge.mjs packs as the Electron app's next Velopack release), puts them back, and feeds the switched build's
// own updater. The Electron Windows release of the channel runs by hand only and shares this workflow's concurrency
// group (staging: windows-staging-feed; prod: electron-release-production), so these feeds have one writer at a time.
//
//   node switch.mjs preflight --dir <release dir> --version 2.0.0-pion.<n> --sha256 <nupkg sha256> [--out <dir>]
//   node switch.mjs publish --dir <release dir> --version <v> --sha256 <s> --run <id> --public-base <url> [--wait-s <n>]
//   node switch.mjs withdraw --run <id of the publish>
//   node switch.mjs inherit-publish --dir <release dir> --version <v> --sha256 <s>
// Each takes --channel staging|prod (default staging); channelConfig names each channel's prefixes and files.
//
// publish: the three files the Electron feed's publish replaces (for staging releases.staging.json, RELEASES-staging,
// assets.staging.json) are kept as they are under <ops prefix>/<run>/before/; release-storage.mjs publish-staging (or
// publish-prod), as the Electron release runs it, publishes to the inherit prefix, then to the Electron one; the feed
// and its Full are read back from the public address. If the Electron publish fails, or the public address serves
// another entry or package for this version, the kept files are put back (the feed last) and the run fails.
// withdraw: puts a publish run's kept files back, only while the feed still serves that run's package (target.json; a
// run already put back is left as it is). inherit-publish: a later version to the inherit prefix only.
// The store: the aws CLI on PATH with INHERIT_S3_ENDPOINT, INHERIT_S3_BUCKET and the CLI's own credentials.
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { cpSync, mkdirSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const CHANNELS = {
  staging: {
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

/** A channel's prefixes, files and publish command: staging (the default) or prod; any other channel stops. */
export function channelConfig(channel = "staging") {
  if (!Object.hasOwn(CHANNELS, channel)) stop(`--channel is staging or prod, not ${channel}`);
  return CHANNELS[channel];
}

export const OLD_PREFIX = CHANNELS.staging.oldPrefix;
export const INHERIT_PREFIX = CHANNELS.staging.inheritPrefix;
export const OPS_PREFIX = CHANNELS.staging.opsPrefix;
export const PACKAGE_ID = CHANNELS.staging.packageId;
export const REPLACED = CHANNELS.staging.replaced;
const { parseAssetManifest, parsePointer, parseReleaseFeed } = await import(new URL("../../../../../apps/electron/scripts/release-storage.mjs", import.meta.url).href);
const releaseStorage = resolve(dirname(fileURLToPath(import.meta.url)), "../../../../../apps/electron/scripts/release-storage.mjs");

export class Stop extends Error {}
const stop = (why) => {
  throw new Stop(why);
};
const sha256 = (b) => createHash("sha256").update(b).digest("hex");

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

/** The feed's Full for `version` is this package: id, version, type, file name, size and SHA-256. */
export function entryIsThis(feed, version, digest, size, channel = "staging") {
  const cfg = channelConfig(channel);
  const e = (feed?.Assets ?? []).find((a) => a.Version === version && a.Type === "Full");
  if (!e) return null;
  return e.PackageId === cfg.packageId && e.FileName === cfg.fileOf(version) && e.Size === size && e.SHA256?.toLowerCase() === digest;
}

/** The release dir: the publisher's own checks of its local files (release-storage.mjs, as publish-staging reads them
 *  before its first upload), then this package as its feed's one Full, and no installer pointer or vpk portable. */
export function checkDir(dir, version, digest, channel = "staging") {
  const cfg = channelConfig(channel);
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
  const feed = JSON.parse(readFileSync(join(dir, cfg.feed), "utf8"));
  if ((feed.Assets ?? []).filter((a) => a.Type === "Full").length !== 1 || !entryIsThis(feed, version, digest, bytes.length, channel)) stop("the release dir's feed does not list this package as its one Full");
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

/** The inherit feed lists no Full at or above `version` but this very package (a run that stopped after it): a fix
 *  already out is never taken out of it. */
function forwardOnly(s, version, digest, cfg) {
  const now = get(s, `${cfg.inheritPrefix}/${cfg.feed}`);
  const n = (v) => Number(/^2\.0\.0-pion\.(\d+)$/.exec(v)?.[1] ?? Infinity);
  for (const a of now ? JSON.parse(now.toString("utf8")).Assets ?? [] : []) {
    const same = a.Version === version && a.PackageId === cfg.packageId && a.SHA256?.toLowerCase() === digest;
    if (a.Type === "Full" && !same && n(a.Version) >= n(version)) stop(`${cfg.inheritPrefix} already lists ${a.Version}; forward only`);
  }
}

/** Reads only: the release dir, an Electron feed that does not list this version yet (one switch per version: a switch
 *  already out is withdrawn by the run that published it), and the inherit feed forward only. */
export function preflight(s, dir, version, digest, channel = "staging") {
  const cfg = channelConfig(channel);
  checkDir(dir, version, digest, channel);
  const now = current(s, cfg);
  if (entryIsThis(JSON.parse(now[cfg.feed].toString("utf8")), version, digest, 0, channel) !== null) stop(`${cfg.oldPrefix}/${cfg.feed} already lists ${version}: withdraw it by the run that published it`);
  forwardOnly(s, version, digest, cfg);
  return now;
}

function publishFeed(s, prefix, dir, cfg) {
  // (on a copy: the publish writes the merged feed into the dir it is given)
  const copy = mkdtempSync(join(tmpdir(), "inherit-release-"));
  cpSync(dir, copy, { recursive: true });
  const r = spawnSync(process.execPath, [releaseStorage, cfg.publishCmd, "--release-dir", copy, "--endpoint", s.endpoint, "--bucket", s.bucket, "--prefix", prefix, "--dmg", "none"], { stdio: "inherit" });
  if (r.status !== 0) throw new Error(`${cfg.publishCmd} to ${prefix} failed`);
}

/** The store's feed and Full on `prefix` are this package. */
function readBack(s, prefix, version, digest, size, channel) {
  const cfg = channelConfig(channel);
  const feed = get(s, `${prefix}/${cfg.feed}`);
  const pkg = get(s, `${prefix}/${cfg.fileOf(version)}`);
  if (!feed || !entryIsThis(JSON.parse(feed.toString("utf8")), version, digest, size, channel) || !pkg || sha256(pkg) !== digest) stop(`${prefix} does not serve this package`);
}

/** The public address: the feed's Full for this version and the package it names are this package (one deadline for
 *  every read). ok, wrong (another entry or package for this version), or unconfirmed (not seen in time). */
export async function verifyPublic(base, version, digest, size, { waitS = 900, everyS = 15, channel = "staging" } = {}) {
  const cfg = channelConfig(channel);
  const deadline = Date.now() + waitS * 1000;
  const read = async (key) => {
    const res = await fetch(`${base.replace(/\/+$/, "")}/${cfg.oldPrefix}/${key}`, { redirect: "manual", cache: "no-store", signal: AbortSignal.timeout(Math.max(1, deadline - Date.now())) });
    return res.status === 200 ? Buffer.from(await res.arrayBuffer()) : null;
  };
  for (;;) {
    try {
      const feed = await read(cfg.feed);
      // (the version not listed yet: wait; listed, but with no Full that is this package: wrong)
      const listed = feed && (JSON.parse(feed.toString("utf8")).Assets ?? []).some((a) => a.Version === version);
      const is = listed && entryIsThis(JSON.parse(feed.toString("utf8")), version, digest, size, channel);
      if (listed && !is) return "wrong";
      if (is) {
        const pkg = await read(cfg.fileOf(version));
        if (pkg) return sha256(pkg) === digest ? "ok" : "wrong";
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

export async function publish(s, { dir, version, digest, run, publicBase, waitS, channel = "staging" }) {
  const cfg = channelConfig(channel);
  if (!/^[A-Za-z0-9._-]+$/.test(run ?? "")) stop("--run is the workflow run's id");
  if (get(s, `${cfg.opsPrefix}/${run}/before/${cfg.feed}`)) stop(`run ${run} kept files already`);
  const size = checkDir(dir, version, digest, channel);
  const before = preflight(s, dir, version, digest, channel);
  // (what this run publishes, before the kept files: a withdraw of it puts them back only over this very package)
  put(s, `${cfg.opsPrefix}/${run}/target.json`, Buffer.from(JSON.stringify({ version, sha256: digest, size })));
  for (const n of cfg.replaced) put(s, `${cfg.opsPrefix}/${run}/before/${n}`, before[n]);
  publishFeed(s, cfg.inheritPrefix, dir, cfg);
  readBack(s, cfg.inheritPrefix, version, digest, size, channel);
  try {
    publishFeed(s, cfg.oldPrefix, dir, cfg);
    readBack(s, cfg.oldPrefix, version, digest, size, channel);
  } catch (e) {
    putBack(s, before, cfg);
    stop(`${e.message}; the kept files are back`);
  }
  const seen = await verifyPublic(publicBase, version, digest, size, { waitS, channel });
  if (seen === "wrong") {
    putBack(s, before, cfg);
    stop("the public address serves another entry or package for this version; the kept files are back");
  }
  if (seen === "unconfirmed") stop(`not seen at the public address within ${waitS}s; published, nothing put back`);
}

export function withdraw(s, run, channel = "staging") {
  const cfg = channelConfig(channel);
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
    if (!entryIsThis(live, t.version, t.sha256, t.size, channel)) stop(`cannot withdraw run ${run}: the feed does not serve ${t.version}; nothing is put back`);
  }
  putBack(s, files, cfg);
  return "withdrawn";
}

export function inheritPublish(s, { dir, version, digest, channel = "staging" }) {
  const cfg = channelConfig(channel);
  const size = checkDir(dir, version, digest, channel);
  forwardOnly(s, version, digest, cfg);
  publishFeed(s, cfg.inheritPrefix, dir, cfg);
  readBack(s, cfg.inheritPrefix, version, digest, size, channel);
}

async function main() {
  const [cmd, ...rest] = process.argv.slice(2);
  const o = {};
  for (let i = 0; i < rest.length; i += 2) o[rest[i]?.replace(/^--/, "")] = rest[i + 1];
  const channel = o.channel ?? "staging";
  const cfg = channelConfig(channel);
  const s = store();
  if (cmd === "preflight") {
    const now = preflight(s, resolve(o.dir), o.version, o.sha256, channel);
    if (o.out) for (const n of cfg.replaced) (mkdirSync(o.out, { recursive: true }), writeFileSync(join(o.out, n), now[n]));
  } else if (cmd === "publish") {
    await publish(s, { dir: resolve(o.dir), version: o.version, digest: o.sha256, run: o.run, publicBase: o["public-base"], waitS: Number(o["wait-s"] ?? 900), channel });
  } else if (cmd === "withdraw") {
    console.log(JSON.stringify({ withdraw: withdraw(s, o.run, channel) }));
  } else if (cmd === "inherit-publish") {
    inheritPublish(s, { dir: resolve(o.dir), version: o.version, digest: o.sha256, channel });
  } else {
    stop("usage: switch.mjs preflight|publish|withdraw|inherit-publish ... (see the head of this file)");
  }
  console.log(JSON.stringify({ step: cmd, channel, ok: true }));
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  main().catch((e) => {
    console.error(`switch: ${e instanceof Stop ? "stopped: " : ""}${e.message ?? e}`);
    process.exit(e instanceof Stop ? 2 : 1);
  });
}
