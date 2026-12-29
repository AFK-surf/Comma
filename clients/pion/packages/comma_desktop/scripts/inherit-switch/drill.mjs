#!/usr/bin/env node
// switch.mjs's drills against a local S3-compatible server (local-store.sh starts moto on 127.0.0.1) through the aws
// CLI, with release-storage.mjs publish-staging (or publish-prod) as the Electron release runs it. Each case gets a fresh
// bucket holding the live-shaped Electron feed of its channel (fixture.mjs) and an empty inherit prefix; its public
// address is a loopback server reading that bucket. The staging cases first, then the prod ones (`prod:`). Stand-in keys
// only: nothing here can reach a real feed.
//
// The macOS cases sign their feed with the real pion-release and a key made here.
//
//   PION_RELEASE=<pion-release> node drill.mjs --endpoint http://127.0.0.1:<port> [--only <case prefix>]
import assert from "node:assert/strict";
import { execFile, spawnSync } from "node:child_process";
import { createServer } from "node:http";
import { createHash, generateKeyPairSync, randomBytes } from "node:crypto";
import { mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

import { storeObjects } from "./fixture.mjs";
import { INHERIT_PREFIX, OLD_PREFIX, OPS_PREFIX, REPLACED, Stop, channelConfig, checkDir, checkInvarDir, inheritPublish, publish, withdraw } from "./switch.mjs";

const here = dirname(fileURLToPath(import.meta.url));
const args = Object.fromEntries(process.argv.slice(2).reduce((a, v, i, all) => (i % 2 ? a : [...a, [v.slice(2), all[i + 1]]]), []));
const endpoint = args.endpoint;
if (!endpoint || !/^http:\/\/127\.0\.0\.1:\d+$/.test(endpoint)) throw new Error("usage: drill.mjs --endpoint http://127.0.0.1:<port>");
Object.assign(process.env, {
  AWS_ACCESS_KEY_ID: "drill",
  AWS_SECRET_ACCESS_KEY: "drill",
  AWS_DEFAULT_REGION: "us-east-1",
  AWS_CONFIG_FILE: "/dev/null",
  AWS_SHARED_CREDENTIALS_FILE: "/dev/null",
  AWS_EC2_METADATA_DISABLED: "true",
  AWS_PAGER: "",
  INHERIT_S3_ENDPOINT: endpoint,
});
if (!process.env.PION_RELEASE) throw new Error("PION_RELEASE: the pion-release program (.github/scripts/build-pion-release.sh)");
const signing = generateKeyPairSync("ed25519").privateKey.export({ format: "jwk" });
process.env.PION_RELEASE_ED25519_SEED = Buffer.from(signing.d, "base64url").toString("base64");
process.env.COMMA_UPDATE_PUBLIC_KEY = Buffer.from(signing.x, "base64url").toString("base64");
const work = mkdtempSync(join(tmpdir(), "inherit-switch-drill-"));
const sha256 = (b) => createHash("sha256").update(b).digest("hex");
const awsRun = (argv) => spawnSync("aws", ["--endpoint-url", endpoint, ...argv], { encoding: "buffer" });

async function freshBucket(channel = "staging", platform = "win-x64") {
  const bucket = `drill-${randomBytes(4).toString("hex")}`;
  assert.equal(awsRun(["s3api", "create-bucket", "--bucket", bucket]).status, 0, "create bucket");
  const s = { endpoint, bucket };
  for (const [key, bytes] of storeObjects(channel, platform)) put(s, key, bytes);
  await publicServer(s);
  return s;
}
function put(s, key, bytes) {
  const f = join(work, `o-${randomBytes(4).toString("hex")}`);
  writeFileSync(f, bytes);
  const type = key.endsWith(".json") ? "application/json" : "text/plain";
  assert.equal(awsRun(["s3", "cp", f, `s3://${s.bucket}/${key}`, "--content-type", type, "--only-show-errors"]).status, 0, `put ${key}`);
}
function get(s, key) {
  const r = awsRun(["s3", "cp", `s3://${s.bucket}/${key}`, "-", "--only-show-errors"]);
  return r.status === 0 ? r.stdout : null;
}
function rm(s, key) {
  assert.equal(awsRun(["s3", "rm", `s3://${s.bucket}/${key}`, "--only-show-errors"]).status, 0, `rm ${key}`);
}
const keys = (s, prefix) => {
  const r = awsRun(["s3api", "list-objects-v2", "--bucket", s.bucket, "--prefix", prefix, "--output", "json"]);
  return (JSON.parse(r.stdout.toString() || "{}").Contents ?? []).map((o) => o.Key).sort();
};
const feedOf = (s, prefix, channel = "staging", platform = "win-x64") => JSON.parse(get(s, `${prefix}/${channelConfig(channel, platform).feed}`).toString("utf8")).Assets;
const snapshot = (s, channel = "staging", platform = "win-x64") => {
  const cfg = channelConfig(channel, platform);
  const pointer = platform === "mac-arm64" ? cfg.dmgPointer : cfg.setupPointer;
  return Object.fromEntries([...cfg.replaced, pointer].map((n) => [n, sha256(get(s, `${cfg.oldPrefix}/${n}`) ?? Buffer.alloc(0))]));
};
const FEED_KEY = /releases\.(staging|prod)\.json$/;
// (the public address: a loopback server answering GET of a key with the bucket's bytes, or 404, as the read route does)
const servers = [];
const bases = new Map();
// (how a bucket's public address answers: as the bucket, with another package's bytes for a .nupkg, or not before
// a minute has passed)
const modes = new Map();
async function publicServer(s) {
  const server = createServer((req, res) => {
    const key = decodeURIComponent(req.url.slice(1));
    const mode = modes.get(s.bucket) ?? "ok";
    const answer = () => {
      let bytes = req.method === "GET" ? get(s, key) : null;
      if (bytes && mode === "wrong" && key.endsWith(".nupkg")) bytes = Buffer.from("another package of another length\n");
      if (bytes && mode === "wrongzip" && key.endsWith(".zip")) bytes = Buffer.from("corrupted zip\n");
      // (the version listed only as a Delta; or a Delta of the version beside its Full)
      if (bytes && (mode === "deltaonly" || mode === "plusdelta") && FEED_KEY.test(key)) {
        const feed = JSON.parse(bytes.toString("utf8"));
        const full = feed.Assets.find((a) => /-pion\./.test(a.Version) && a.Type === "Full");
        if (mode === "deltaonly") full.Type = "Delta";
        else feed.Assets.push({ ...full, Type: "Delta", FileName: full.FileName.replace("-full", "-delta") });
        bytes = Buffer.from(JSON.stringify(feed));
      }
      // (the feed's entry for the version the same in every field but its package id: another app's)
      if (bytes && mode === "otherid" && FEED_KEY.test(key)) {
        const feed = JSON.parse(bytes.toString("utf8"));
        for (const a of feed.Assets) if (/-pion\./.test(a.Version)) a.PackageId = "surf.comma.desktop.other";
        bytes = Buffer.from(JSON.stringify(feed));
      }
      res.writeHead(bytes ? 200 : 404, { "content-type": "application/octet-stream" });
      res.end(bytes ?? undefined);
    };
    if (mode === "slow") setTimeout(answer, 60_000);
    else answer();
  });
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
  servers.push(server);
  bases.set(s.bucket, `http://127.0.0.1:${server.address().port}`);
}
const publicBase = (s) => bases.get(s.bucket);

/** A release dir as velopack-bridge.mjs writes one for `version`: the Full, the single-version feed and its files. */
function releaseDir(version, salt = "", channel = "staging") {
  const cfg = channelConfig(channel);
  const dir = mkdtempSync(join(work, "release-"));
  const file = cfg.fileOf(version);
  const bytes = Buffer.from(`stand-in Pion package ${version}${salt}\n`);
  writeFileSync(join(dir, file), bytes);
  const entry = { PackageId: cfg.packageId, Version: version, Type: "Full", FileName: file, SHA1: createHash("sha1").update(bytes).digest("hex").toUpperCase(), SHA256: sha256(bytes).toUpperCase(), Size: bytes.length };
  writeFileSync(join(dir, cfg.feed), JSON.stringify({ Assets: [entry] }));
  writeFileSync(join(dir, cfg.manifest), JSON.stringify([{ RelativeFileName: file, Type: "Full" }]));
  writeFileSync(join(dir, cfg.releases), `﻿${entry.SHA1} ${file} ${bytes.length}`);
  return { dir, digest: sha256(bytes), file };
}
function invarDir(version, versionCode, salt = "") {
  const dir = mkdtempSync(join(work, "invar-"));
  const file = `Comma-Staging-${versionCode}-arm64-mac.zip`;
  const zipPath = join(dir, file);
  const r = spawnSync(
    "python3",
    [
      "-c",
      "import sys, zipfile; z = zipfile.ZipFile(sys.argv[1], 'w', zipfile.ZIP_STORED); z.writestr('Comma Staging.app/Contents/Info.plist', sys.argv[2]); z.writestr('Comma Staging.app/Contents/Resources/build.json', sys.argv[3]); z.close()",
      zipPath,
      `stand-in macOS zip ${version} build ${versionCode}${salt}\n`,
      JSON.stringify({ updateKeys: { active: process.env.COMMA_UPDATE_PUBLIC_KEY } }),
    ],
    { encoding: "utf8" },
  );
  assert.equal(r.status, 0, `make stand-in zip: ${r.stderr}`);
  const bytes = readFileSync(zipPath);
  const digest = sha256(bytes);
  writeFileSync(join(dir, "build.json"), JSON.stringify({ version, build: versionCode, file }, null, 2) + "\n");
  return { dir, file: `macos-arm64-${versionCode}-${file}`, digest, bytes };
}
const MAC = channelConfig("staging", "mac-arm64");
const V1 = "2.0.0-pion.3";
const V2 = "2.0.0-pion.4";
const run = () => `drill-${randomBytes(3).toString("hex")}`;
const S = (s) => ({ endpoint, bucket: s.bucket });
const fast = (s, extra = {}) => ({ publicBase: publicBase(s), waitS: 60, run: run(), ...extra });
const P = { channel: "prod" };
const PROD = channelConfig("prod");
// (the switch's command line as the workflow runs it; asynchronously, so the public server answers meanwhile)
const cli = (s, argv) =>
  new Promise((done) => {
    execFile(process.execPath, [join(here, "switch.mjs"), ...argv], { env: { ...process.env, INHERIT_S3_BUCKET: s.bucket }, maxBuffer: 64 * 1024 * 1024 }, (e, stdout, stderr) => done({ status: e ? e.code : 0, stdout, stderr }));
  });
// (a macOS publish: by the command line, as switch.mjs's own process waits for publish-release.mjs, which reads the
// public server of this one)
const macPublish = async (s, r, inv, version, { run: id = run(), waitS = 60 } = {}) => {
  const res = await cli(s, ["publish", "--platform", "mac-arm64", "--dir", r.dir, "--version", version, "--sha256", r.digest, "--invar-dir", inv.dir, "--invar-sha256", inv.digest, "--run", id, "--public-base", publicBase(s), "--wait-s", String(waitS)]);
  if (res.status !== 0) throw new Error(res.stderr);
};
const nothingWritten = (s, was) => {
  assert.deepEqual(keys(s, ""), was, "nothing written");
};

const CASES = {
  async "publish: the inherit feed first, then the Electron feed; before kept; the public address shows the package"() {
    const s = await freshBucket();
    const before = snapshot(s);
    const r = releaseDir(V1);
    const id = run();
    // (the command line as the workflow runs it; asynchronously, so the public server answers meanwhile)
    const out = await new Promise((done) => {
      execFile(process.execPath, [join(here, "switch.mjs"), "publish", "--dir", r.dir, "--version", V1, "--sha256", r.digest, "--run", id, "--public-base", publicBase(s), "--wait-s", "60"], { env: { ...process.env, INHERIT_S3_BUCKET: s.bucket }, maxBuffer: 64 * 1024 * 1024 }, (e, stdout, stderr) => done({ status: e ? e.code : 0, stderr }));
    });
    assert.equal(out.status, 0, out.stderr);
    const old = feedOf(s, OLD_PREFIX);
    assert.equal(old.filter((a) => a.Type === "Full").map((a) => a.Version).join(), V1, "the Electron feed's one Full is the transition package");
    assert.ok(old.some((a) => a.Type === "Delta"), "the Electron deltas kept, as on every Electron release");
    assert.deepEqual(feedOf(s, INHERIT_PREFIX).map((a) => a.Version), [V1]);
    assert.equal(snapshot(s)["setup.staging.txt"], before["setup.staging.txt"], "the installer pointer untouched");
    for (const n of REPLACED) assert.equal(sha256(get(s, `${OPS_PREFIX}/${id}/before/${n}`)), before[n], `before/${n} kept as it was`);
    assert.equal(JSON.parse(readFileSync(join(r.dir, "releases.staging.json"), "utf8")).Assets.length, 1, "the release dir as the package made it");
    return { s, id, before, r };
  },

  async "withdraw: the kept files put back byte for byte; the inherit feed stays"() {
    const { s, id, before } = await CASES["publish: the inherit feed first, then the Electron feed; before kept; the public address shows the package"]();
    const inherit = get(s, `${INHERIT_PREFIX}/releases.staging.json`);
    withdraw(S(s), id);
    const now = snapshot(s);
    for (const n of REPLACED) assert.equal(now[n], before[n], n);
    assert.ok(get(s, `${INHERIT_PREFIX}/releases.staging.json`).equals(inherit), "switched machines keep their feed");
  },

  async "inherit-publish: a later version to the inherit feed only, forward only"() {
    const { s } = await CASES["publish: the inherit feed first, then the Electron feed; before kept; the public address shows the package"]();
    const old = snapshot(s);
    const r2 = releaseDir(V2);
    inheritPublish(S(s), { dir: r2.dir, version: V2, digest: r2.digest });
    assert.deepEqual(feedOf(s, INHERIT_PREFIX).filter((a) => a.Type === "Full").map((a) => a.Version), [V2]);
    assert.deepEqual(snapshot(s), old, "the Electron prefix untouched");
    const r1 = releaseDir(V1, " again");
    assert.throws(() => inheritPublish(S(s), { dir: r1.dir, version: V1, digest: r1.digest }), Stop, "never back");
  },

  async "no 1: a release dir that fails the preflight writes nothing"() {
    const s = await freshBucket();
    const was = keys(s, "");
    const r = releaseDir(V1);
    await assert.rejects(publish(S(s), { dir: r.dir, version: V1, digest: "0".repeat(64), ...fast(s) }), Stop, "another digest");
    await assert.rejects(publish(S(s), { dir: r.dir, version: V2, digest: r.digest, ...fast(s) }), "another version");
    writeFileSync(join(r.dir, "setup.staging.txt"), "Comma-x-Setup.exe\n");
    await assert.rejects(publish(S(s), { dir: r.dir, version: V1, digest: r.digest, ...fast(s) }), /setup\.staging\.txt/);
    nothingWritten(s, was);
  },

  async "no 2: a withdraw of a run that kept nothing puts nothing back"() {
    const s = await freshBucket();
    const before = snapshot(s);
    assert.throws(() => withdraw(S(s), "never-ran"), (e) => e instanceof Stop && /kept no/.test(e.message));
    assert.deepEqual(snapshot(s), before);
  },

  async "no 3: the public address serving another package: restored, the run fails; not answering in time: unconfirmed, left published"() {
    const s = await freshBucket();
    const before = snapshot(s);
    modes.set(s.bucket, "wrong");
    const r = releaseDir(V1);
    await assert.rejects(publish(S(s), { dir: r.dir, version: V1, digest: r.digest, ...fast(s, { waitS: 30 }) }), /another entry or package; the kept files are back|another entry or package for this version/);
    const now = snapshot(s);
    for (const n of REPLACED) assert.equal(now[n], before[n], `${n} put back`);
    const s2 = await freshBucket();
    modes.set(s2.bucket, "slow");
    await assert.rejects(publish(S(s2), { dir: r.dir, version: V1, digest: r.digest, ...fast(s2, { waitS: 5 }) }), /not seen at the public address within 5s/);
    assert.equal(feedOf(s2, OLD_PREFIX).filter((a) => a.Type === "Full").map((a) => a.Version).join(), V1, "left published");
  },

  async "no 5: a switch while the inherit feed lists a later fix is refused before any write"() {
    const s = await freshBucket();
    const r2 = releaseDir(V2);
    inheritPublish(S(s), { dir: r2.dir, version: V2, digest: r2.digest });
    const was = keys(s, "");
    const r1 = releaseDir(V1);
    await assert.rejects(publish(S(s), { dir: r1.dir, version: V1, digest: r1.digest, ...fast(s) }), /forward only/);
    nothingWritten(s, was);
  },

  async "no 6: other bytes under the package's name on the inherit prefix: replaced by this package and read back before the Electron prefix moves"() {
    const s = await freshBucket();
    const r = releaseDir(V1);
    put(s, `${INHERIT_PREFIX}/${r.file}`, Buffer.from(readFileSync(join(r.dir, r.file)).toString().replace(/./, "X")));
    await publish(S(s), { dir: r.dir, version: V1, digest: r.digest, ...fast(s) });
    assert.equal(sha256(get(s, `${INHERIT_PREFIX}/${r.file}`)), r.digest, "the inherit Full is this package");
  },

  async "R1: the same version published twice: the second run is refused before any write, the first run withdraws"() {
    const { s, id, before } = await CASES["publish: the inherit feed first, then the Electron feed; before kept; the public address shows the package"]();
    const r = releaseDir(V1);
    const was = keys(s, "");
    await assert.rejects(publish(S(s), { dir: r.dir, version: V1, digest: sha256(readFileSync(join(r.dir, r.file))), ...fast(s) }), /already lists .*withdraw it by the run that published it/);
    nothingWritten(s, was);
    withdraw(S(s), id);
    const now = snapshot(s);
    for (const n of REPLACED) assert.equal(now[n], before[n], n);
  },

  async "R2: a release dir the publisher refuses locally is refused by the preflight before any write"() {
    const s = await freshBucket();
    const was = keys(s, "");
    const a = releaseDir(V1);
    writeFileSync(join(a.dir, "assets.staging.json"), "{}");
    await assert.rejects(publish(S(s), { dir: a.dir, version: V1, digest: a.digest, ...fast(s) }), /the publisher refuses/);
    const b = releaseDir(V1);
    const feed = JSON.parse(readFileSync(join(b.dir, "releases.staging.json"), "utf8"));
    feed.Assets[0].SHA1 = "not a sha1";
    writeFileSync(join(b.dir, "releases.staging.json"), JSON.stringify(feed));
    await assert.rejects(publish(S(s), { dir: b.dir, version: V1, digest: b.digest, ...fast(s) }), /the publisher refuses/);
    nothingWritten(s, was);
  },

  async "R3: a public entry that differs only in its package id is the wrong package: restored"() {
    const s = await freshBucket();
    const before = snapshot(s);
    modes.set(s.bucket, "otherid");
    const r = releaseDir(V1);
    await assert.rejects(publish(S(s), { dir: r.dir, version: V1, digest: r.digest, ...fast(s, { waitS: 30 }) }), /another entry or package/);
    const now = snapshot(s);
    for (const n of REPLACED) assert.equal(now[n], before[n], `${n} put back`);
  },

  async "R4: a manifest naming a file the release dir does not hold is refused by the preflight before any write"() {
    const s = await freshBucket();
    const was = keys(s, "");
    const r = releaseDir(V1);
    writeFileSync(join(r.dir, "assets.staging.json"), JSON.stringify([{ RelativeFileName: r.file, Type: "Full" }, { RelativeFileName: "missing-Portable.zip", Type: "Portable" }]));
    await assert.rejects(publish(S(s), { dir: r.dir, version: V1, digest: r.digest, ...fast(s) }), /the publisher refuses|ENOENT|missing-Portable/);
    nothingWritten(s, was);
  },

  async "R5: the public feed lists the version only as a Delta: restored; a Delta beside the right Full: published"() {
    const s = await freshBucket();
    const before = snapshot(s);
    modes.set(s.bucket, "deltaonly");
    const r = releaseDir(V1);
    await assert.rejects(publish(S(s), { dir: r.dir, version: V1, digest: r.digest, ...fast(s, { waitS: 30 }) }), /another entry or package/);
    const now = snapshot(s);
    for (const n of REPLACED) assert.equal(now[n], before[n], `${n} put back`);
    const s2 = await freshBucket();
    modes.set(s2.bucket, "plusdelta");
    await publish(S(s2), { dir: r.dir, version: V1, digest: r.digest, ...fast(s2, { waitS: 30 }) });
  },

  async "prod: preflight reads only and hands out the three production files as they are"() {
    const s = await freshBucket("prod");
    const was = keys(s, "");
    const r = releaseDir(V1, "", "prod");
    const out = mkdtempSync(join(work, "now-"));
    const res = await cli(s, ["preflight", "--channel", "prod", "--dir", r.dir, "--version", V1, "--sha256", r.digest, "--out", out]);
    assert.equal(res.status, 0, res.stderr);
    for (const n of PROD.replaced) assert.ok(readFileSync(join(out, n)).equals(get(s, `${PROD.oldPrefix}/${n}`)), `${n} as it is`);
    nothingWritten(s, was);
  },

  async "prod: publish to the prod inherit feed, then the Electron prod feed; the public address shows the package; the installer untouched"() {
    const s = await freshBucket("prod");
    const before = snapshot(s, "prod");
    const installer = get(s, `${PROD.oldPrefix}/Comma-1.0.24-Setup.exe`);
    const r = releaseDir(V1, "", "prod");
    const id = run();
    const res = await cli(s, ["publish", "--channel", "prod", "--dir", r.dir, "--version", V1, "--sha256", r.digest, "--run", id, "--public-base", publicBase(s), "--wait-s", "60"]);
    assert.equal(res.status, 0, res.stderr);
    const old = feedOf(s, PROD.oldPrefix, "prod");
    assert.equal(old.filter((a) => a.Type === "Full").map((a) => a.Version).join(), V1, "the Electron prod feed's one Full is the transition package");
    assert.ok(old.some((a) => a.Type === "Delta" && a.Version === "1.0.24"), "the Electron prod deltas kept");
    assert.deepEqual(feedOf(s, PROD.inheritPrefix, "prod").map((a) => a.Version), [V1]);
    assert.equal(snapshot(s, "prod")["setup.prod.txt"], before["setup.prod.txt"], "the installer pointer untouched");
    assert.ok(get(s, `${PROD.oldPrefix}/Comma-1.0.24-Setup.exe`).equals(installer), "the installer untouched");
    for (const n of PROD.replaced) assert.equal(sha256(get(s, `${PROD.opsPrefix}/${id}/before/${n}`)), before[n], `before/${n} kept as it was`);
    assert.deepEqual(keys(s, "comma/electron/staging/"), [], "no staging key written");
    assert.deepEqual(keys(s, `${OPS_PREFIX}/`), [], "nothing under the staging ops prefix");
    return { s, id, before, installer };
  },

  async "prod: withdraw puts the three production files back byte for byte; the installer and the inherit feed stay"() {
    const { s, id, before, installer } = await CASES["prod: publish to the prod inherit feed, then the Electron prod feed; the public address shows the package; the installer untouched"]();
    const inherit = get(s, `${PROD.inheritPrefix}/${PROD.feed}`);
    const res = await cli(s, ["withdraw", "--channel", "prod", "--run", id]);
    assert.equal(res.status, 0, res.stderr);
    assert.deepEqual(snapshot(s, "prod"), before);
    assert.ok(get(s, `${PROD.oldPrefix}/Comma-1.0.24-Setup.exe`).equals(installer), "the installer untouched");
    assert.ok(get(s, `${PROD.inheritPrefix}/${PROD.feed}`).equals(inherit), "switched machines keep their feed");
    // (a staging withdraw of the prod run finds nothing kept: the channels' ops prefixes are apart)
    assert.throws(() => withdraw(S(s), id), (e) => e instanceof Stop && /kept no/.test(e.message));
  },

  async "prod: a withdraw of an older run after a later publish is refused and leaves the later release; a second withdraw is a no-op"() {
    const s = await freshBucket("prod");
    const before = snapshot(s, "prod");
    const a = releaseDir(V1, "", "prod");
    const runA = run();
    await publish(S(s), { dir: a.dir, version: V1, digest: a.digest, ...fast(s, { run: runA }), ...P });
    assert.equal(withdraw(S(s), runA, "prod"), "withdrawn");
    assert.deepEqual(snapshot(s, "prod"), before, "A put back");
    assert.equal(withdraw(S(s), runA, "prod"), "already", "withdrawing A again changes nothing");
    assert.deepEqual(snapshot(s, "prod"), before);
    const b = releaseDir(V2, "", "prod");
    await publish(S(s), { dir: b.dir, version: V2, digest: b.digest, ...fast(s), ...P });
    const withB = snapshot(s, "prod");
    const was = keys(s, "");
    assert.throws(() => withdraw(S(s), runA, "prod"), (e) => e instanceof Stop && /cannot withdraw run .* does not serve 2\.0\.0-pion\.3/.test(e.message));
    const res = await cli(s, ["withdraw", "--channel", "prod", "--run", runA]);
    assert.equal(res.status, 2, "stopped");
    assert.deepEqual(snapshot(s, "prod"), withB, "B's feed and files as they were");
    assert.equal(feedOf(s, PROD.oldPrefix, "prod").filter((x) => x.Type === "Full").map((x) => x.Version).join(), V2, "B still served");
    nothingWritten(s, was);
  },

  async "prod: inherit-publish a later version to the prod inherit feed only, forward only"() {
    const { s } = await CASES["prod: publish to the prod inherit feed, then the Electron prod feed; the public address shows the package; the installer untouched"]();
    const old = snapshot(s, "prod");
    const r2 = releaseDir(V2, "", "prod");
    inheritPublish(S(s), { dir: r2.dir, version: V2, digest: r2.digest, ...P });
    assert.deepEqual(feedOf(s, PROD.inheritPrefix, "prod").filter((a) => a.Type === "Full").map((a) => a.Version), [V2]);
    assert.deepEqual(snapshot(s, "prod"), old, "the Electron prod prefix untouched");
    const r1 = releaseDir(V1, " again", "prod");
    assert.throws(() => inheritPublish(S(s), { dir: r1.dir, version: V1, digest: r1.digest, ...P }), Stop, "never back");
  },

  async "prod: the public address serving another package: the production files put back, the run fails"() {
    const s = await freshBucket("prod");
    const before = snapshot(s, "prod");
    modes.set(s.bucket, "wrong");
    const r = releaseDir(V1, "", "prod");
    await assert.rejects(publish(S(s), { dir: r.dir, version: V1, digest: r.digest, ...fast(s, { waitS: 30 }), ...P }), /another entry or package for this version/);
    assert.deepEqual(snapshot(s, "prod"), before);
  },

  async "prod: a staging package with --channel prod, or a prod package with staging, is refused before any write"() {
    const s = await freshBucket("prod");
    const was = keys(s, "");
    const st = releaseDir(V1);
    assert.throws(() => checkDir(st.dir, V1, st.digest, "prod"), (e) => e instanceof Stop && /the publisher refuses/.test(e.message));
    await assert.rejects(publish(S(s), { dir: st.dir, version: V1, digest: st.digest, ...fast(s), ...P }), Stop);
    const res = await cli(s, ["publish", "--channel", "prod", "--dir", st.dir, "--version", V1, "--sha256", st.digest, "--run", run(), "--public-base", publicBase(s), "--wait-s", "5"]);
    assert.equal(res.status, 2, "stopped");
    // (a staging package's feed renamed to the prod one still names the staging package id and file)
    writeFileSync(join(st.dir, PROD.feed), readFileSync(join(st.dir, "releases.staging.json")));
    writeFileSync(join(st.dir, PROD.manifest), readFileSync(join(st.dir, "assets.staging.json")));
    assert.throws(() => checkDir(st.dir, V1, st.digest, "prod"), Stop);
    const pr = releaseDir(V1, "", "prod");
    assert.throws(() => checkDir(pr.dir, V1, pr.digest, "staging"), Stop);
    assert.throws(() => channelConfig("production"), Stop);
    nothingWritten(s, was);
  },

  async "mac: preflight reads only and returns the three macOS staging files as they are"() {
    const s = await freshBucket("staging", "mac-arm64");
    const was = keys(s, "");
    const r = releaseDir(V1);
    const inv = invarDir(V1, 201);
    const out = mkdtempSync(join(work, "mac-now-"));
    const res = await cli(s, ["preflight", "--platform", "mac-arm64", "--dir", r.dir, "--version", V1, "--sha256", r.digest, "--invar-dir", inv.dir, "--invar-sha256", inv.digest, "--out", out]);
    assert.equal(res.status, 0, res.stderr);
    for (const n of MAC.replaced) assert.ok(readFileSync(join(out, n)).equals(get(s, `${MAC.oldPrefix}/${n}`)), `${n} as it is`);
    nothingWritten(s, was);
  },

  async "mac: publish writes Invar feed first, then Electron staging feed; dmg.staging.txt untouched; ops isolated"() {
    const s = await freshBucket("staging", "mac-arm64");
    const before = snapshot(s, "staging", "mac-arm64");
    const r = releaseDir(V1);
    const inv = invarDir(V1, 201);
    const id = run();
    const res = await cli(s, ["publish", "--platform", "mac-arm64", "--dir", r.dir, "--version", V1, "--sha256", r.digest, "--invar-dir", inv.dir, "--invar-sha256", inv.digest, "--run", id, "--public-base", publicBase(s), "--wait-s", "60"]);
    assert.equal(res.status, 0, res.stderr);
    const old = feedOf(s, MAC.oldPrefix, "staging", "mac-arm64");
    assert.equal(old.filter((a) => a.Type === "Full").map((a) => a.Version).join(), V1, "the Electron macOS feed's one Full is the transition package");
    assert.ok(old.some((a) => a.Type === "Delta"), "the Electron macOS deltas kept");
    const pubInvar = JSON.parse(get(s, `${MAC.inheritPrefix}/release.json`).toString("utf8"));
    assert.equal(pubInvar.versionCode, 201);
    assert.equal(pubInvar.sha256, inv.digest);
    assert.equal(sha256(get(s, `${MAC.inheritPrefix}/${inv.file}`)), inv.digest);
    assert.equal(snapshot(s, "staging", "mac-arm64")["dmg.staging.txt"], before["dmg.staging.txt"], "dmg pointer untouched");
    for (const n of MAC.replaced) assert.equal(sha256(get(s, `${MAC.opsPrefix}/${id}/before/${n}`)), before[n], `before/${n} kept`);
    assert.deepEqual(keys(s, `${OPS_PREFIX}/`), [], "Windows ops prefix untouched");
    assert.deepEqual(keys(s, `${OLD_PREFIX}/`), [], "Windows Electron prefix untouched");
    return { s, id, before, inv };
  },

  async "mac: withdraw restores Electron staging files byte for byte; Invar feed stays; Windows withdraw isolated"() {
    const { s, id, before } = await CASES["mac: publish writes Invar feed first, then Electron staging feed; dmg.staging.txt untouched; ops isolated"]();
    const invarRaw = get(s, `${MAC.inheritPrefix}/release.json`);
    assert.throws(() => withdraw(S(s), id, "staging", "win-x64"), (e) => e instanceof Stop && /kept no/.test(e.message));
    const res = await cli(s, ["withdraw", "--platform", "mac-arm64", "--run", id]);
    assert.equal(res.status, 0, res.stderr);
    assert.deepEqual(snapshot(s, "staging", "mac-arm64"), before);
    assert.ok(get(s, `${MAC.inheritPrefix}/release.json`).equals(invarRaw), "switched Macs keep their Invar feed");
    assert.equal(withdraw(S(s), id, "staging", "mac-arm64"), "already");
  },

  async "mac: inherit-publish updates Invar feed forward-only and leaves Electron staging untouched"() {
    const { s } = await CASES["mac: publish writes Invar feed first, then Electron staging feed; dmg.staging.txt untouched; ops isolated"]();
    const old = snapshot(s, "staging", "mac-arm64");
    const inv2 = invarDir(V2, 202);
    const res = await cli(s, ["inherit-publish", "--platform", "mac-arm64", "--version", V2, "--invar-dir", inv2.dir, "--invar-sha256", inv2.digest, "--public-base", publicBase(s)]);
    assert.equal(res.status, 0, res.stderr);
    const pubInvar = JSON.parse(get(s, `${MAC.inheritPrefix}/release.json`).toString("utf8"));
    assert.equal(pubInvar.versionCode, 202);
    assert.equal(pubInvar.sha256, inv2.digest);
    assert.deepEqual(snapshot(s, "staging", "mac-arm64"), old, "Electron staging prefix untouched");
    const inv1 = invarDir(V1, 201, " tamper");
    const back = await cli(s, ["inherit-publish", "--platform", "mac-arm64", "--version", V1, "--invar-dir", inv1.dir, "--invar-sha256", inv1.digest]);
    assert.equal(back.status, 2, "older build refused");
  },

  async "mac: a rerun whose signed manifest is gone publishes it again; one that does not verify stops the switch"() {
    const s = await freshBucket("staging", "mac-arm64");
    const inv = invarDir(V1, 201);
    const again = () => cli(s, ["inherit-publish", "--platform", "mac-arm64", "--version", V1, "--invar-dir", inv.dir, "--invar-sha256", inv.digest, "--public-base", publicBase(s)]);
    const [latest, legacy] = ["latest-macos-arm64.json", "release.json"].map((n) => `${MAC.inheritPrefix}/${n}`);
    const said = (res) => JSON.parse(res.stdout.split("\n").find((l) => l.includes("inheritPublish"))).inheritPublish;
    const first = await again();
    assert.equal(first.status, 0, first.stderr);
    const second = await again();
    assert.deepEqual([second.status, said(second)], [0, "already"], second.stderr);
    rm(s, latest);
    const healed = await again();
    assert.deepEqual([healed.status, said(healed)], [0, "published"], healed.stderr);
    assert.ok(get(s, latest).equals(get(s, legacy)), "the manifest under both names");
    const forged = JSON.parse(get(s, latest).toString("utf8"));
    forged.signed.signature = Buffer.alloc(64, 1).toString("base64");
    put(s, latest, Buffer.from(JSON.stringify(forged)));
    const [was, before] = [get(s, legacy), snapshot(s, "staging", "mac-arm64")];
    assert.notEqual((await again()).status, 0, "a rerun is refused");
    await assert.rejects(macPublish(s, releaseDir(V1), inv, V1), /not signed by this feed's key/);
    assert.ok(get(s, legacy).equals(was), "release.json as it was");
    assert.deepEqual(snapshot(s, "staging", "mac-arm64"), before, "the Electron feed as it was");
  },

  async "mac: public address serving wrong nupkg restores Electron staging feed"() {
    const s = await freshBucket("staging", "mac-arm64");
    const before = snapshot(s, "staging", "mac-arm64");
    modes.set(s.bucket, "wrong");
    const r = releaseDir(V1);
    const inv = invarDir(V1, 201);
    await assert.rejects(
      macPublish(s, r, inv, V1, { waitS: 30 }),
      /another entry or package for this version/,
    );
    assert.deepEqual(snapshot(s, "staging", "mac-arm64"), before);
  },

  async "mac: stray files in invar dir or unsupported mac prod channel stop before any write"() {
    const s = await freshBucket("staging", "mac-arm64");
    const was = keys(s, "");
    const inv = invarDir(V1, 201);
    writeFileSync(join(inv.dir, "Comma-Staging-201-arm64-mac.dmg"), "stray dmg");
    assert.throws(() => checkInvarDir(inv.dir, V1, inv.digest), Stop);
    assert.throws(() => channelConfig("prod", "mac-arm64"), Stop);
    assert.throws(() => channelConfig("staging", "linux-x64"), Stop);
    nothingWritten(s, was);
  },

  async "mac: second publish over active Pion staging feed is refused before any write"() {
    const { s } = await CASES["mac: publish writes Invar feed first, then Electron staging feed; dmg.staging.txt untouched; ops isolated"]();
    const was = keys(s, "");
    const r2 = releaseDir(V2);
    const inv2 = invarDir(V2, 202);
    await assert.rejects(
      macPublish(s, r2, inv2, V2),
      /already serves Pion/,
    );
    nothingWritten(s, was);
  },

  async "mac: withdraw recovers a half-written feed matching written hashes and refuses third-party bytes"() {
    const { s, id, before } = await CASES["mac: publish writes Invar feed first, then Electron staging feed; dmg.staging.txt untouched; ops isolated"]();
    const oldFeed = get(s, `${MAC.opsPrefix}/${id}/before/${MAC.feed}`);
    const oldReleases = get(s, `${MAC.opsPrefix}/${id}/before/${MAC.releases}`);
    const writtenAssets = get(s, `${MAC.opsPrefix}/${id}/written/${MAC.manifest}`);
    const activeObj = JSON.parse(get(s, `${MAC.opsPrefix}/active.json`).toString("utf8"));
    // Simulate a crash after secondary metadata upload (assets updated, RELEASES and activation feed still Electron).
    put(s, `${MAC.opsPrefix}/active.json`, Buffer.from(JSON.stringify({ ...activeObj, state: "switching" })));
    put(s, `${MAC.oldPrefix}/${MAC.feed}`, oldFeed);
    put(s, `${MAC.oldPrefix}/${MAC.releases}`, oldReleases);
    // Unexpected third-party bytes in secondary metadata must be refused even while active.json names this run.
    put(s, `${MAC.oldPrefix}/${MAC.manifest}`, Buffer.from("[]\n"));
    assert.throws(() => withdraw(S(s), id, "staging", "mac-arm64"), /matches neither written nor before/);
    assert.equal(get(s, `${MAC.oldPrefix}/${MAC.manifest}`).toString("utf8"), "[]\n", "third-party assets preserved");
    // Restore the half-written assets from this run; withdraw recovers all three files and clears active.json.
    put(s, `${MAC.oldPrefix}/${MAC.manifest}`, writtenAssets);
    assert.equal(withdraw(S(s), id, "staging", "mac-arm64"), "withdrawn");
    assert.deepEqual(snapshot(s, "staging", "mac-arm64"), before);
    assert.equal(get(s, `${MAC.opsPrefix}/active.json`), null, "active.json cleared after withdraw");
    // Unexpected bytes after active.json is cleared must also be refused.
    put(s, `${MAC.oldPrefix}/${MAC.manifest}`, Buffer.from("[]\n"));
    assert.throws(() => withdraw(S(s), id, "staging", "mac-arm64"), /no active or switching run/);
    assert.equal(get(s, `${MAC.oldPrefix}/${MAC.manifest}`).toString("utf8"), "[]\n", "third-party assets still preserved");
  },

  async "mac: stale withdraw after same-package republish is refused and preserves newer run"() {
    const s = await freshBucket("staging", "mac-arm64");
    const before10 = snapshot(s, "staging", "mac-arm64");
    const r = releaseDir(V1);
    const inv = invarDir(V1, 201);
    const run201 = "201";
    const run202 = "202";
    await macPublish(s, r, inv, V1, { run: run201 });
    assert.equal(withdraw(S(s), run201, "staging", "mac-arm64"), "withdrawn");
    assert.deepEqual(snapshot(s, "staging", "mac-arm64"), before10);
    assert.equal(get(s, `${MAC.opsPrefix}/active.json`), null);
    // Advance Electron macOS staging feed to .11 (distinct metadata & Full package).
    const e11Version = "1.0.27-staging.7604";
    const e11File = `Comma-${e11Version}-full.nupkg`;
    const e11Bytes = Buffer.from("stand-in Electron .11 package\n");
    const e11Entry = {
      PackageId: MAC.packageId,
      Version: e11Version,
      Type: "Full",
      FileName: e11File,
      SHA1: createHash("sha1").update(e11Bytes).digest("hex").toUpperCase(),
      SHA256: sha256(e11Bytes).toUpperCase(),
      Size: e11Bytes.length,
    };
    const prevAssets = JSON.parse(get(s, `${MAC.oldPrefix}/${MAC.feed}`).toString("utf8")).Assets.filter((a) => a.Type !== "Full");
    put(s, `${MAC.oldPrefix}/${e11File}`, e11Bytes);
    put(s, `${MAC.oldPrefix}/${MAC.manifest}`, Buffer.from(JSON.stringify([{ RelativeFileName: e11File, Type: "Full" }])));
    put(s, `${MAC.oldPrefix}/${MAC.releases}`, Buffer.from(`${e11Entry.SHA1} ${e11File} ${e11Bytes.length}`));
    put(s, `${MAC.oldPrefix}/${MAC.feed}`, Buffer.from(JSON.stringify({ Assets: [e11Entry, ...prevAssets] })));
    const before11 = snapshot(s, "staging", "mac-arm64");
    assert.notDeepEqual(before11, before10, "Electron feed moved from .10 to .11");
    // Stale run 201 cannot overwrite Electron .11 when no switch is active.
    assert.throws(() => withdraw(S(s), run201, "staging", "mac-arm64"), /no active or switching run/);
    assert.deepEqual(snapshot(s, "staging", "mac-arm64"), before11, "Electron .11 untouched");
    // Republish the exact same Pion package & Invar zip under run 202.
    await macPublish(s, r, inv, V1, { run: run202 });
    const with202 = snapshot(s, "staging", "mac-arm64");
    const active202 = get(s, `${MAC.opsPrefix}/active.json`);
    assert.equal(JSON.parse(active202.toString("utf8")).run, run202);
    // Stale run 201 must be refused and leave run 202 completely intact.
    assert.throws(() => withdraw(S(s), run201, "staging", "mac-arm64"), /current active run is 202/);
    const cliRes = await cli(s, ["withdraw", "--platform", "mac-arm64", "--run", run201]);
    assert.equal(cliRes.status, 2, `expected exit 2, got ${cliRes.status}: ${cliRes.stderr}`);
    assert.deepEqual(snapshot(s, "staging", "mac-arm64"), with202, "run 202 files intact");
    assert.ok(get(s, `${MAC.opsPrefix}/active.json`).equals(active202), "active.json still names 202");
    // Withdrawing run 202 restores Electron .11 (not .10).
    assert.equal(withdraw(S(s), run202, "staging", "mac-arm64"), "withdrawn");
    assert.deepEqual(snapshot(s, "staging", "mac-arm64"), before11, "restored to .11");
    assert.equal(get(s, `${MAC.opsPrefix}/active.json`), null);
  },

  async "mac: withdraw refuses third-party secondary file over written feed and refuses missing target.json or written snapshot"() {
    const { s, id, before } = await CASES["mac: publish writes Invar feed first, then Electron staging feed; dmg.staging.txt untouched; ops isolated"]();
    const writtenAssets = get(s, `${MAC.opsPrefix}/${id}/written/${MAC.manifest}`);
    const writtenReleases = get(s, `${MAC.opsPrefix}/${id}/written/${MAC.releases}`);
    const targetRaw = get(s, `${MAC.opsPrefix}/${id}/target.json`);
    // Main activation feed still serves written, but assets.staging.json is replaced with third-party content.
    const thirdPartyAssets = Buffer.from('[{"RelativeFileName":"third-party.nupkg","Type":"Full"}]\n');
    put(s, `${MAC.oldPrefix}/${MAC.manifest}`, thirdPartyAssets);
    assert.throws(() => withdraw(S(s), id, "staging", "mac-arm64"), /assets\.staging\.json.*matches neither written nor before/);
    assert.ok(get(s, `${MAC.oldPrefix}/${MAC.manifest}`).equals(thirdPartyAssets), "third-party assets preserved");
    assert.ok(get(s, `${MAC.opsPrefix}/active.json`), "active.json untouched");
    // Same check when RELEASES-staging is replaced with third-party content while main feed is still written.
    put(s, `${MAC.oldPrefix}/${MAC.manifest}`, writtenAssets);
    const thirdPartyReleases = Buffer.from("0".repeat(40) + " third-party.nupkg 99\n");
    put(s, `${MAC.oldPrefix}/${MAC.releases}`, thirdPartyReleases);
    assert.throws(() => withdraw(S(s), id, "staging", "mac-arm64"), /RELEASES-staging.*matches neither written nor before/);
    assert.ok(get(s, `${MAC.oldPrefix}/${MAC.releases}`).equals(thirdPartyReleases), "third-party RELEASES preserved");
    put(s, `${MAC.oldPrefix}/${MAC.releases}`, writtenReleases);
    // Missing written/* snapshot must refuse withdraw.
    rm(s, `${MAC.opsPrefix}/${id}/written/${MAC.manifest}`);
    assert.throws(() => withdraw(S(s), id, "staging", "mac-arm64"), /kept no written\/assets\.staging\.json/);
    put(s, `${MAC.opsPrefix}/${id}/written/${MAC.manifest}`, writtenAssets);
    // Missing target.json must refuse withdraw even when before/* and written/* exist.
    rm(s, `${MAC.opsPrefix}/${id}/target.json`);
    assert.throws(() => withdraw(S(s), id, "staging", "mac-arm64"), /has no target\.json/);
    put(s, `${MAC.opsPrefix}/${id}/target.json`, targetRaw);
    // Once metadata and live files are intact again, withdraw succeeds cleanly.
    assert.equal(withdraw(S(s), id, "staging", "mac-arm64"), "withdrawn");
    assert.deepEqual(snapshot(s, "staging", "mac-arm64"), before);
  },

  async "mac: half-written switch blocks new publish naming unfinished run, withdraws with retry after interruption, then allows new publish"() {
    const s = await freshBucket("staging", "mac-arm64");
    const before = snapshot(s, "staging", "mac-arm64");
    const r = releaseDir(V1);
    const inv = invarDir(V1, 201);
    const run203 = "203";
    const run204 = "204";
    await macPublish(s, r, inv, V1, { run: run203 });
    const oldAssets = get(s, `${MAC.opsPrefix}/${run203}/before/${MAC.manifest}`);
    const oldReleases = get(s, `${MAC.opsPrefix}/${run203}/before/${MAC.releases}`);
    const oldFeed = get(s, `${MAC.opsPrefix}/${run203}/before/${MAC.feed}`);
    const writtenAssets = get(s, `${MAC.opsPrefix}/${run203}/written/${MAC.manifest}`);
    const writtenReleases = get(s, `${MAC.opsPrefix}/${run203}/written/${MAC.releases}`);
    const activeSwitching = Buffer.from(JSON.stringify({ ...JSON.parse(get(s, `${MAC.opsPrefix}/active.json`).toString("utf8")), state: "switching" }));

    // Case A: interrupted after writing only 1 secondary file (assets).
    put(s, `${MAC.opsPrefix}/active.json`, activeSwitching);
    put(s, `${MAC.oldPrefix}/${MAC.manifest}`, writtenAssets);
    put(s, `${MAC.oldPrefix}/${MAC.releases}`, oldReleases);
    put(s, `${MAC.oldPrefix}/${MAC.feed}`, oldFeed);
    const keysA = keys(s, "");
    await assert.rejects(
      macPublish(s, r, inv, V1, { run: run204 }),
      /unfinished switch run 203 \(state: switching\).*withdraw run 203 first/,
    );
    nothingWritten(s, keysA);

    // Case B: interrupted after writing 2 secondary files (assets + RELEASES).
    put(s, `${MAC.oldPrefix}/${MAC.releases}`, writtenReleases);
    const keysB = keys(s, "");
    await assert.rejects(
      macPublish(s, r, inv, V1, { run: run204 }),
      /unfinished switch run 203 \(state: switching\).*withdraw run 203 first/,
    );
    nothingWritten(s, keysB);

    // Simulate interrupted withdraw (assets already put back, RELEASES still written, active.json still switching), then retry withdraw.
    put(s, `${MAC.oldPrefix}/${MAC.manifest}`, oldAssets);
    assert.equal(withdraw(S(s), run203, "staging", "mac-arm64"), "withdrawn");
    assert.deepEqual(snapshot(s, "staging", "mac-arm64"), before);
    assert.equal(get(s, `${MAC.opsPrefix}/active.json`), null);

    // Simulate withdraw interrupted right after restoring all 3 files before clearing active.json, then retry withdraw.
    put(s, `${MAC.opsPrefix}/active.json`, activeSwitching);
    await assert.rejects(
      macPublish(s, r, inv, V1, { run: run204 }),
      /unfinished switch run 203/,
    );
    assert.equal(withdraw(S(s), run203, "staging", "mac-arm64"), "already");
    assert.equal(get(s, `${MAC.opsPrefix}/active.json`), null, "retry cleared stale active.json");
    assert.deepEqual(snapshot(s, "staging", "mac-arm64"), before);

    // Now run 204 publishes cleanly and can be withdrawn cleanly.
    await macPublish(s, r, inv, V1, { run: run204 });
    assert.equal(JSON.parse(get(s, `${MAC.opsPrefix}/active.json`).toString("utf8")).run, run204);
    assert.equal(withdraw(S(s), run204, "staging", "mac-arm64"), "withdrawn");
    assert.deepEqual(snapshot(s, "staging", "mac-arm64"), before);
  },

  async "mac: CLI rejects unknown, duplicate, missing-value, and cross-platform invar flags"() {
    const s = await freshBucket("staging", "mac-arm64");
    const was = keys(s, "");
    const r = releaseDir(V1);
    const inv = invarDir(V1, 201);
    const bad = [
      ["preflight", "--platfrom", "mac-arm64", "--dir", r.dir, "--version", V1, "--sha256", r.digest],
      ["preflight", "--platform", "mac-arm64", "--platform", "win-x64", "--dir", r.dir, "--version", V1, "--sha256", r.digest, "--invar-dir", inv.dir, "--invar-sha256", inv.digest],
      ["preflight", "--platform", "mac-arm64", "--dir", r.dir, "--version", V1, "--sha256", r.digest, "--invar-dir", inv.dir, "--invar-sha256"],
      ["preflight", "--platform", "win-x64", "--dir", r.dir, "--version", V1, "--sha256", r.digest, "--invar-dir", inv.dir],
      ["preflight", "--platform", "mac-arm64", "--dir", r.dir, "--version", V1, "--sha256", r.digest, "--invar-dir", inv.dir],
    ];
    for (const argv of bad) {
      const res = await cli(s, argv);
      assert.equal(res.status, 2, `expected exit 2 for ${argv.join(" ")}, got ${res.status}: ${res.stderr}`);
    }
    nothingWritten(s, was);
  },

  async "mac: public address serving wrong invar zip restores Electron staging feed"() {
    const s = await freshBucket("staging", "mac-arm64");
    const before = snapshot(s, "staging", "mac-arm64");
    modes.set(s.bucket, "wrongzip");
    const r = releaseDir(V1);
    const inv = invarDir(V1, 201);
    await assert.rejects(
      macPublish(s, r, inv, V1, { waitS: 30 }),
      /another entry or package for this version/,
    );
    assert.deepEqual(snapshot(s, "staging", "mac-arm64"), before);
  },
};

let failed = 0;
console.log(JSON.stringify({ drill: "inherit-switch", endpoint }));
for (const [name, fn] of Object.entries(CASES)) {
  if (args.only && !name.startsWith(args.only)) continue;
  const t = Date.now();
  try {
    await fn();
    console.log(JSON.stringify({ case: name, ok: true, ms: Date.now() - t }));
  } catch (e) {
    failed += 1;
    console.log(JSON.stringify({ case: name, ok: false, ms: Date.now() - t, error: String(e.message ?? e).slice(0, 500) }));
  }
}
for (const server of servers) server.close();
process.exit(failed ? 1 : 0);
