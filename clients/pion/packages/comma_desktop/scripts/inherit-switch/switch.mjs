#!/usr/bin/env node
// Moves the Electron app's Windows staging users to the Pion build (an inheriting build that velopack-bridge.mjs packs
// as the Electron app's next Velopack release), puts them back, and feeds the switched build's own updater. The
// Electron Windows staging release runs by hand only and shares this workflow's concurrency group, so these feeds have
// one writer at a time.
//
//   node switch.mjs preflight --dir <release dir> --version 2.0.0-pion.<n> --sha256 <nupkg sha256> [--out <dir>]
//   node switch.mjs publish --dir <release dir> --version <v> --sha256 <s> --run <id> --public-base <url> [--wait-s <n>]
//   node switch.mjs withdraw --run <id of the publish>
//   node switch.mjs inherit-publish --dir <release dir> --version <v> --sha256 <s>
//
// publish: the three files the Electron feed's publish replaces (releases.staging.json, RELEASES-staging,
// assets.staging.json) are kept as they are under ops/inherit-switch/<run>/before/; release-storage.mjs
// publish-staging, as the Electron release runs it, publishes to the inherit prefix, then to the Electron one; the feed
// and its Full are read back from the public address. If the Electron publish fails, or the public address serves
// another entry or package for this version, the kept files are put back (the feed last) and the run fails.
// withdraw: puts a publish run's kept files back. inherit-publish: a later version to the inherit prefix only.
// The store: the aws CLI on PATH with INHERIT_S3_ENDPOINT, INHERIT_S3_BUCKET and the CLI's own credentials.
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { cpSync, mkdirSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

export const OLD_PREFIX = "comma/electron/staging/win32";
export const INHERIT_PREFIX = "comma/pion/staging-inherit/win-x64";
export const OPS_PREFIX = "ops/inherit-switch";
export const PACKAGE_ID = "surf.comma.desktop.staging";
const FEED = "releases.staging.json";
// (the feed last when they are put back)
export const REPLACED = ["assets.staging.json", "RELEASES-staging", FEED];
const { parseAssetManifest, parsePointer, parseReleaseFeed } = await import(new URL("../../../../../apps/electron/scripts/release-storage.mjs", import.meta.url).href);
const releaseStorage = resolve(dirname(fileURLToPath(import.meta.url)), "../../../../../apps/electron/scripts/release-storage.mjs");

export class Stop extends Error {}
const stop = (why) => {
  throw new Stop(why);
};
const sha256 = (b) => createHash("sha256").update(b).digest("hex");
const fileOf = (version) => `${PACKAGE_ID}-${version}-staging-full.nupkg`;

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
export function entryIsThis(feed, version, digest, size) {
  const e = (feed?.Assets ?? []).find((a) => a.Version === version && a.Type === "Full");
  if (!e) return null;
  return e.PackageId === PACKAGE_ID && e.FileName === fileOf(version) && e.Size === size && e.SHA256?.toLowerCase() === digest;
}

/** The release dir: the publisher's own checks of its local files (release-storage.mjs, as publish-staging reads them
 *  before its first upload), then this package as its feed's one Full, and no installer pointer or vpk portable. */
export function checkDir(dir, version, digest) {
  if (!/^2\.0\.0-pion\.[1-9]\d*$/.test(version)) stop(`${version} is not a 2.0.0-pion.<n> version`);
  try {
    // (and every file the feed or the manifest names is in the dir, as stated: the publisher checks that only remotely,
    // after its upload)
    for (const a of parseReleaseFeed(join(dir, FEED))) {
      const b = readFileSync(join(dir, a.fileName));
      if (b.length !== a.size || sha256(b) !== a.sha256.toLowerCase()) throw new Error(`${a.fileName} is not the size and SHA-256 the feed states`);
    }
    for (const n of parseAssetManifest(join(dir, "assets.staging.json"))) readFileSync(join(dir, n));
    parsePointer(join(dir, "dmg.staging.txt"), { required: false, kind: "dmg" });
    parsePointer(join(dir, "setup.staging.txt"), { required: false, kind: "setup" });
  } catch (e) {
    stop(`the publisher refuses the release dir: ${e.message}`);
  }
  const bytes = readFileSync(join(dir, fileOf(version)));
  if (sha256(bytes) !== digest) stop(`${fileOf(version)} is not the package of SHA-256 ${digest}`);
  const feed = JSON.parse(readFileSync(join(dir, FEED), "utf8"));
  if ((feed.Assets ?? []).filter((a) => a.Type === "Full").length !== 1 || !entryIsThis(feed, version, digest, bytes.length)) stop("the release dir's feed does not list this package as its one Full");
  for (const n of ["setup.staging.txt", "dmg.staging.txt", `${PACKAGE_ID}-staging-Portable.zip`]) {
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
function current(s) {
  return Object.fromEntries(
    REPLACED.map((n) => {
      const b = get(s, `${OLD_PREFIX}/${n}`);
      if (!b) stop(`${OLD_PREFIX}/${n} is not there`);
      return [n, b];
    }),
  );
}

/** The inherit feed lists no Full at or above `version` but this very package (a run that stopped after it): a fix
 *  already out is never taken out of it. */
function forwardOnly(s, version, digest) {
  const now = get(s, `${INHERIT_PREFIX}/${FEED}`);
  const n = (v) => Number(/^2\.0\.0-pion\.(\d+)$/.exec(v)?.[1] ?? Infinity);
  for (const a of now ? JSON.parse(now.toString("utf8")).Assets ?? [] : []) {
    const same = a.Version === version && a.PackageId === PACKAGE_ID && a.SHA256?.toLowerCase() === digest;
    if (a.Type === "Full" && !same && n(a.Version) >= n(version)) stop(`${INHERIT_PREFIX} already lists ${a.Version}; forward only`);
  }
}

/** Reads only: the release dir, an Electron feed that does not list this version yet (one switch per version: a switch
 *  already out is withdrawn by the run that published it), and the inherit feed forward only. */
export function preflight(s, dir, version, digest) {
  checkDir(dir, version, digest);
  const now = current(s);
  if (entryIsThis(JSON.parse(now[FEED].toString("utf8")), version, digest, 0) !== null) stop(`${OLD_PREFIX}/${FEED} already lists ${version}: withdraw it by the run that published it`);
  forwardOnly(s, version, digest);
  return now;
}

function publishStaging(s, prefix, dir) {
  // (on a copy: publish-staging writes the merged feed into the dir it is given)
  const copy = mkdtempSync(join(tmpdir(), "inherit-release-"));
  cpSync(dir, copy, { recursive: true });
  const r = spawnSync(process.execPath, [releaseStorage, "publish-staging", "--release-dir", copy, "--endpoint", s.endpoint, "--bucket", s.bucket, "--prefix", prefix, "--dmg", "none"], { stdio: "inherit" });
  if (r.status !== 0) throw new Error(`publish-staging to ${prefix} failed`);
}

/** The store's feed and Full on `prefix` are this package. */
function readBack(s, prefix, version, digest, size) {
  const feed = get(s, `${prefix}/${FEED}`);
  const pkg = get(s, `${prefix}/${fileOf(version)}`);
  if (!feed || !entryIsThis(JSON.parse(feed.toString("utf8")), version, digest, size) || !pkg || sha256(pkg) !== digest) stop(`${prefix} does not serve this package`);
}

/** The public address: the feed's Full for this version and the package it names are this package (one deadline for
 *  every read). ok, wrong (another entry or package for this version), or unconfirmed (not seen in time). */
export async function verifyPublic(base, version, digest, size, { waitS = 900, everyS = 15 } = {}) {
  const deadline = Date.now() + waitS * 1000;
  const read = async (key) => {
    const res = await fetch(`${base.replace(/\/+$/, "")}/${OLD_PREFIX}/${key}`, { redirect: "manual", cache: "no-store", signal: AbortSignal.timeout(Math.max(1, deadline - Date.now())) });
    return res.status === 200 ? Buffer.from(await res.arrayBuffer()) : null;
  };
  for (;;) {
    try {
      const feed = await read(FEED);
      // (the version not listed yet: wait; listed, but with no Full that is this package: wrong)
      const listed = feed && (JSON.parse(feed.toString("utf8")).Assets ?? []).some((a) => a.Version === version);
      const is = listed && entryIsThis(JSON.parse(feed.toString("utf8")), version, digest, size);
      if (listed && !is) return "wrong";
      if (is) {
        const pkg = await read(fileOf(version));
        if (pkg) return sha256(pkg) === digest ? "ok" : "wrong";
      }
    } catch {
      // (unreadable now: not seen yet)
    }
    if (Date.now() >= deadline) return "unconfirmed";
    await new Promise((r) => setTimeout(r, Math.min(everyS * 1000, Math.max(0, deadline - Date.now()))));
  }
}

function putBack(s, files) {
  for (const n of REPLACED) put(s, `${OLD_PREFIX}/${n}`, files[n]);
}

export async function publish(s, { dir, version, digest, run, publicBase, waitS }) {
  if (!/^[A-Za-z0-9._-]+$/.test(run ?? "")) stop("--run is the workflow run's id");
  if (get(s, `${OPS_PREFIX}/${run}/before/${FEED}`)) stop(`run ${run} kept files already`);
  const size = checkDir(dir, version, digest);
  const before = preflight(s, dir, version, digest);
  for (const n of REPLACED) put(s, `${OPS_PREFIX}/${run}/before/${n}`, before[n]);
  publishStaging(s, INHERIT_PREFIX, dir);
  readBack(s, INHERIT_PREFIX, version, digest, size);
  try {
    publishStaging(s, OLD_PREFIX, dir);
    readBack(s, OLD_PREFIX, version, digest, size);
  } catch (e) {
    putBack(s, before);
    stop(`${e.message}; the kept files are back`);
  }
  const seen = await verifyPublic(publicBase, version, digest, size, { waitS });
  if (seen === "wrong") {
    putBack(s, before);
    stop("the public address serves another entry or package for this version; the kept files are back");
  }
  if (seen === "unconfirmed") stop(`not seen at the public address within ${waitS}s; published, nothing put back`);
}

export function withdraw(s, run) {
  const files = Object.fromEntries(REPLACED.map((n) => [n, get(s, `${OPS_PREFIX}/${run}/before/${n}`)]));
  for (const n of REPLACED) if (!files[n]) stop(`run ${run} kept no ${n}; nothing is put back`);
  putBack(s, files);
}

export function inheritPublish(s, { dir, version, digest }) {
  const size = checkDir(dir, version, digest);
  forwardOnly(s, version, digest);
  publishStaging(s, INHERIT_PREFIX, dir);
  readBack(s, INHERIT_PREFIX, version, digest, size);
}

async function main() {
  const [cmd, ...rest] = process.argv.slice(2);
  const o = {};
  for (let i = 0; i < rest.length; i += 2) o[rest[i]?.replace(/^--/, "")] = rest[i + 1];
  const s = store();
  if (cmd === "preflight") {
    const now = preflight(s, resolve(o.dir), o.version, o.sha256);
    if (o.out) for (const n of REPLACED) (mkdirSync(o.out, { recursive: true }), writeFileSync(join(o.out, n), now[n]));
  } else if (cmd === "publish") {
    await publish(s, { dir: resolve(o.dir), version: o.version, digest: o.sha256, run: o.run, publicBase: o["public-base"], waitS: Number(o["wait-s"] ?? 900) });
  } else if (cmd === "withdraw") {
    withdraw(s, o.run);
  } else if (cmd === "inherit-publish") {
    inheritPublish(s, { dir: resolve(o.dir), version: o.version, digest: o.sha256 });
  } else {
    stop("usage: switch.mjs preflight|publish|withdraw|inherit-publish ... (see the head of this file)");
  }
  console.log(JSON.stringify({ step: cmd, ok: true }));
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  main().catch((e) => {
    console.error(`switch: ${e instanceof Stop ? "stopped: " : ""}${e.message ?? e}`);
    process.exit(e instanceof Stop ? 2 : 1);
  });
}
