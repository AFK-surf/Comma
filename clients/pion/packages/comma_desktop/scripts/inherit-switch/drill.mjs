#!/usr/bin/env node
// switch.mjs's drills against a local S3-compatible server (local-store.sh starts moto on 127.0.0.1) through the aws
// CLI, with release-storage.mjs publish-staging as the Electron release runs it. Each case gets a fresh bucket holding
// the live-shaped Electron feed (fixture.mjs) and an empty inherit prefix; its public address is a loopback server
// reading that bucket. Stand-in keys only: nothing here can reach a real feed.
//
//   node drill.mjs --endpoint http://127.0.0.1:<port> [--only <case prefix>]
import assert from "node:assert/strict";
import { execFile, spawnSync } from "node:child_process";
import { createServer } from "node:http";
import { createHash, randomBytes } from "node:crypto";
import { mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

import { storeObjects } from "./fixture.mjs";
import { INHERIT_PREFIX, OLD_PREFIX, OPS_PREFIX, PACKAGE_ID, REPLACED, Stop, inheritPublish, publish, withdraw } from "./switch.mjs";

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
const work = mkdtempSync(join(tmpdir(), "inherit-switch-drill-"));
const sha256 = (b) => createHash("sha256").update(b).digest("hex");
const awsRun = (argv) => spawnSync("aws", ["--endpoint-url", endpoint, ...argv], { encoding: "buffer" });

async function freshBucket() {
  const bucket = `drill-${randomBytes(4).toString("hex")}`;
  assert.equal(awsRun(["s3api", "create-bucket", "--bucket", bucket]).status, 0, "create bucket");
  const s = { endpoint, bucket };
  for (const [key, bytes] of storeObjects()) put(s, key, bytes);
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
const keys = (s, prefix) => {
  const r = awsRun(["s3api", "list-objects-v2", "--bucket", s.bucket, "--prefix", prefix, "--output", "json"]);
  return (JSON.parse(r.stdout.toString() || "{}").Contents ?? []).map((o) => o.Key).sort();
};
const feedOf = (s, prefix) => JSON.parse(get(s, `${prefix}/releases.staging.json`).toString("utf8")).Assets;
const snapshot = (s) => Object.fromEntries([...REPLACED, "setup.staging.txt"].map((n) => [n, sha256(get(s, `${OLD_PREFIX}/${n}`) ?? Buffer.alloc(0))]));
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
      // (the version listed only as a Delta; or a Delta of the version beside its Full)
      if (bytes && (mode === "deltaonly" || mode === "plusdelta") && key.endsWith("releases.staging.json")) {
        const feed = JSON.parse(bytes.toString("utf8"));
        const full = feed.Assets.find((a) => /-pion\./.test(a.Version) && a.Type === "Full");
        if (mode === "deltaonly") full.Type = "Delta";
        else feed.Assets.push({ ...full, Type: "Delta", FileName: full.FileName.replace("-full", "-delta") });
        bytes = Buffer.from(JSON.stringify(feed));
      }
      // (the feed's entry for the version the same in every field but its package id: another app's)
      if (bytes && mode === "otherid" && key.endsWith("releases.staging.json")) {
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
function releaseDir(version, salt = "") {
  const dir = mkdtempSync(join(work, "release-"));
  const file = `${PACKAGE_ID}-${version}-staging-full.nupkg`;
  const bytes = Buffer.from(`stand-in Pion package ${version}${salt}\n`);
  writeFileSync(join(dir, file), bytes);
  const entry = { PackageId: PACKAGE_ID, Version: version, Type: "Full", FileName: file, SHA1: createHash("sha1").update(bytes).digest("hex").toUpperCase(), SHA256: sha256(bytes).toUpperCase(), Size: bytes.length };
  writeFileSync(join(dir, "releases.staging.json"), JSON.stringify({ Assets: [entry] }));
  writeFileSync(join(dir, "assets.staging.json"), JSON.stringify([{ RelativeFileName: file, Type: "Full" }]));
  writeFileSync(join(dir, "RELEASES-staging"), `﻿${entry.SHA1} ${file} ${bytes.length}`);
  return { dir, digest: sha256(bytes), file };
}
const V1 = "2.0.0-pion.3";
const V2 = "2.0.0-pion.4";
const run = () => `drill-${randomBytes(3).toString("hex")}`;
const S = (s) => ({ endpoint, bucket: s.bucket });
const fast = (s, extra = {}) => ({ publicBase: publicBase(s), waitS: 60, run: run(), ...extra });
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
