// node --test clients/pion/packages/comma_desktop/scripts/publish-release.test.mjs
// The feed is a loopback server over a folder; `aws` and `pion-release` are stand-ins that write into it (the real
// pion-release has its own tests, and inherit-switch/drill.mjs runs it against an S3 server).
import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { generateKeyPairSync, sign } from "node:crypto";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { after, before, beforeEach, test } from "node:test";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";
import { deflateRawSync } from "node:zlib";

import { getLive, keyId, publishRelease, readRelease } from "./publish-release.mjs";

const makeKey = () => {
  const { privateKey } = generateKeyPairSync("ed25519");
  const jwk = privateKey.export({ format: "jwk" });
  return { privateKey, pub: Buffer.from(jwk.x, "base64url").toString("base64"), pem: privateKey.export({ format: "pem", type: "pkcs8" }) };
};
const KEY = makeKey();
const OLD_KEY = makeKey();
const FOLDER = "comma/pion/staging/win-x64";
let root, store, server, base, agents, answer, env;

const at = (name) => join(store, FOLDER, name);
const calls = () => (existsSync(join(root, "calls")) ? readFileSync(join(root, "calls"), "utf8").trim().split("\n").map((l) => JSON.parse(l)) : []);
const put = (name, bytes) => (mkdirSync(dirname(at(name)), { recursive: true }), writeFileSync(at(name), bytes));

function manifest(release, { key = KEY, kind = "comma-desktop-windows-x64", channel = "staging" } = {}) {
  const { version, build, file, sha256, size } = release;
  const payload = Buffer.from(JSON.stringify({ kind, channel, version, build, file, sha256, size }));
  return JSON.stringify({ version, versionCode: build, file, sha256, size, signed: { key: keyId(key.pub), release: payload.toString("base64"), signature: sign(null, payload, key.privateKey).toString("base64") } });
}
// (a .zip of these entries, each deflated; no checksums, which publish-release.mjs does not read)
function zip(entries) {
  const files = [];
  const directory = [];
  let at = 0;
  for (const [name, text] of Object.entries(entries)) {
    const data = deflateRawSync(text);
    const head = Buffer.alloc(30);
    head.writeUInt32LE(0x04034b50, 0);
    head.writeUInt16LE(8, 8);
    head.writeUInt16LE(name.length, 26);
    const listed = Buffer.alloc(46);
    listed.writeUInt32LE(0x02014b50, 0);
    listed.writeUInt16LE(8, 10);
    listed.writeUInt32LE(data.length, 20);
    listed.writeUInt16LE(name.length, 28);
    listed.writeUInt32LE(at, 42);
    files.push(head, Buffer.from(name), data);
    directory.push(listed, Buffer.from(name));
    at += 30 + name.length + data.length;
  }
  const end = Buffer.alloc(22);
  end.writeUInt32LE(0x06054b50, 0);
  end.writeUInt16LE(Object.keys(entries).length, 10);
  end.writeUInt32LE(at, 16);
  return Buffer.concat([...files, ...directory, end]);
}
const packed = (text, updateKeys = { active: KEY.pub }) => zip({ "Comma.exe": text, "resources/build.json": JSON.stringify({ updateKeys }) });
function release(build, body = packed(`program ${build}`)) {
  const dir = mkdtempSync(join(root, "dist-"));
  const file = `Comma-Staging-${build}-x64-win.zip`;
  writeFileSync(join(dir, file), body);
  writeFileSync(join(dir, "build.json"), JSON.stringify({ version: `0.1.${build}`, build, file }));
  return { dir, ...readRelease(dir, "win-x64") };
}
const publish = (r, extra = {}) => publishRelease({ platform: "win-x64", dir: r.dir, prefix: "comma/pion/staging", channel: "staging", publicBase: base, env: { ...env, ...extra } });
const program = (name, body) => {
  writeFileSync(join(root, name), `#!${process.execPath}\n${body}`);
  chmodSync(join(root, name), 0o755);
};

before(async () => {
  root = mkdtempSync(join(tmpdir(), "comma-publish-release-"));
  writeFileSync(join(root, "package.json"), '{"type":"module"}');
  program("aws", `
import { appendFileSync, cpSync, mkdirSync } from "node:fs";
import { dirname, join } from "node:path";
const [from, to] = process.argv.slice(process.argv.indexOf("cp") + 1);
const path = join(process.env.STORE, to.replace("s3://bucket/", ""));
mkdirSync(dirname(path), { recursive: true });
cpSync(from, path);
appendFileSync(process.env.CALLS, JSON.stringify(["aws", to.split("/").pop()]) + "\\n");
`);
  program("pion-release", `
import { appendFileSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { createHash, sign } from "node:crypto";
import { join } from "node:path";
const [, config, os, arch, build, ...rest] = process.argv.slice(2);
appendFileSync(process.env.CALLS, JSON.stringify(["pion-release", os, arch, ...rest.filter((a, i) => rest[i - 1] !== "--archive")]) + "\\n");
if (process.env.PION_RELEASE_FAILS) process.exit(1);
const c = JSON.parse(readFileSync(config)), b = JSON.parse(readFileSync(build));
const bytes = readFileSync(rest[rest.indexOf("--archive") + 1]);
const r = { version: b.version, build: b.build, file: [os, arch, b.build, b.file].join("-"), sha256: createHash("sha256").update(bytes).digest("hex"), size: bytes.length };
const payload = Buffer.from(JSON.stringify({ kind: c.kind, channel: c.channel, ...r }));
const dir = join(process.env.STORE, c.prefix);
mkdirSync(dir, { recursive: true });
writeFileSync(join(dir, r.file), bytes);
writeFileSync(join(dir, "latest-" + os + "-" + arch + ".json"), process.env.TEST_MANIFEST || JSON.stringify({ version: r.version, versionCode: r.build, file: r.file, sha256: r.sha256, size: r.size, signed: { key: process.env.TEST_KEY_ID, release: payload.toString("base64"), signature: sign(null, payload, process.env.TEST_PEM).toString("base64") } }));
`);
  server = createServer((req, res) => {
    agents.push(req.headers["user-agent"]);
    if (answer) return res.writeHead(answer.status).end(answer.body);
    const path = join(store, decodeURIComponent(req.url));
    return existsSync(path) ? res.writeHead(200).end(readFileSync(path)) : res.writeHead(404).end("no such object");
  });
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
  base = `http://127.0.0.1:${server.address().port}`;
});
after(() => {
  server.close();
  rmSync(root, { recursive: true, force: true });
});
beforeEach(() => {
  rmSync(join(root, "calls"), { force: true });
  store = mkdtempSync(join(root, "store-"));
  agents = [];
  answer = null;
  env = {
    PATH: `${root}:${process.env.PATH}`, STORE: store, CALLS: join(root, "calls"), TEST_PEM: KEY.pem, TEST_KEY_ID: keyId(KEY.pub),
    PION_RELEASE: join(root, "pion-release"), PION_RELEASE_ED25519_SEED: "seed", COMMA_UPDATE_PUBLIC_KEY: KEY.pub,
    PUBLISH_S3_ENDPOINT: base, PUBLISH_S3_BUCKET: "bucket", AWS_ACCESS_KEY_ID: "a", AWS_SECRET_ACCESS_KEY: "b",
  };
});

test("a feed with no manifest gets its first release, and release.json after it with the same bytes", async () => {
  const r = release(101);
  writeFileSync(join(r.dir, "Comma-Staging.dmg"), "installer");
  assert.equal(await publish(r), "published");
  const ran = calls();
  assert.deepEqual(ran.map((c) => (c[0] === "aws" ? c[1] : c[0])), ["Comma-Staging.dmg", "pion-release", "release.json"], "the old name last");
  assert.ok(ran[1].includes("--initial"));
  assert.deepEqual(readFileSync(at("release.json")), readFileSync(at("latest-windows-x64.json")));
  assert.ok(agents.length > 0 && agents.every((a) => a === "comma-release/1.0"), agents.join());
});

test("a later release is no first one", async () => {
  await publish(release(101));
  assert.equal(await publish(release(102)), "published");
  assert.ok(!calls().filter((c) => c[0] === "pion-release")[1].includes("--initial"));
  assert.equal(JSON.parse(readFileSync(at("release.json"))).versionCode, 102);
});

test("the same release again publishes nothing, but finishes an old name left behind", async () => {
  const r = release(101);
  await publish(r);
  put("release.json", '{"versionCode":100}');
  assert.equal(await publish(r), "already");
  assert.equal(calls().filter((c) => c[0] === "pion-release").length, 1);
  assert.deepEqual(readFileSync(at("release.json")), readFileSync(at("latest-windows-x64.json")));
  const count = calls().length;
  assert.equal(await publish(r), "already");
  assert.equal(calls().length, count, "nothing left to write");
});

test("the same build with another archive fails, whatever wrote it", async () => {
  await publish(release(101));
  const was = readFileSync(at("latest-windows-x64.json"));
  await assert.rejects(publish(release(101, packed("other bytes"))), /already out as another archive/);
  assert.deepEqual(readFileSync(at("latest-windows-x64.json")), was);
});

test("a live manifest this feed's key did not sign, or signed for another feed, stops the release", async () => {
  const live = { ...release(100) };
  const tampered = JSON.parse(manifest(live));
  tampered.signed.release = Buffer.from(Buffer.from(tampered.signed.release, "base64").toString().replace('"build":100', '"build":101')).toString("base64");
  for (const [text, why] of [
    [manifest(live, { key: OLD_KEY }), /not signed by this feed's key/],
    [JSON.stringify(tampered), /not signed by this feed's key/],
    ['{"version":"0.1.100","versionCode":100}', /is not signed/],
    [manifest(live, { kind: "comma-desktop-macos-arm64" }), /comma-desktop-macos-arm64/],
    [manifest(live, { channel: "prod" }), /on prod/],
  ]) {
    put("latest-windows-x64.json", text);
    await assert.rejects(publish(release(101)), why);
  }
  assert.deepEqual(calls(), [], "nothing written");
});

test("a build that does not pin the feed's key is not published; one that pins it as next is", async () => {
  for (const [body, why] of [
    [zip({ "Comma.exe": "x", "resources/build.json": "{}" }), /pins no update key/],
    [packed("x", { active: "", next: KEY.pub }), /pins no update key/],
    [packed("x", { active: KEY.pub, next: "AA==" }), /updateKeys\.next is no Ed25519 public key/],
    [packed("x", { active: KEY.pub, next: 1 }), /updateKeys\.next is no Ed25519 public key/],
    [packed("x", { active: "AA==", next: KEY.pub }), /updateKeys\.active is no Ed25519 public key/],
    [packed("x", { active: OLD_KEY.pub }), /does not pin COMMA_UPDATE_PUBLIC_KEY/],
    [zip({ "Comma.exe": "x" }), /has 0 build\.json/],
    ["no zip", /no zip file/],
  ]) {
    await assert.rejects(publish(release(101, body)), why);
  }
  assert.deepEqual([calls(), agents], [[], []], "nothing asked or written");
  assert.equal(await publish(release(101, packed("x", { active: OLD_KEY.pub, next: KEY.pub }))), "published");
  assert.equal(await publish(release(101, packed("x", { active: OLD_KEY.pub, next: KEY.pub }))), "already");
  const mac = zip({ "Comma Staging.app/Contents/Resources/build.json": JSON.stringify({ updateKeys: { active: KEY.pub } }) });
  assert.equal(await publish(release(102, mac)), "published");
});

test("a manifest the app would refuse is taken neither on a rerun nor after a publish", async () => {
  const r = release(101);
  const good = JSON.parse(manifest(r));
  const others = { version: "0.1.999", versionCode: 999, file: "other.zip", sha256: "0".repeat(64), size: 1, channel: "prod" };
  const cases = [
    ...Object.entries(others).map(([name, value]) => [{ ...good, [name]: value }, /another release than the one it has signed/]),
    [{ ...good, size: undefined }, /another release than the one it has signed/],
    [{ ...good, signed: { ...good.signed, key: "k" } }, /not signed by this feed's key/],
    [{ ...good, signed: { ...good.signed, key: keyId(OLD_KEY.pub) } }, /not signed by this feed's key/],
    [{ ...good, signed: { ...good.signed, key: undefined } }, /is not signed/],
  ];
  for (const [bad, why] of cases) {
    put("latest-windows-x64.json", JSON.stringify(bad));
    await assert.rejects(publish(r), why);
    rmSync(at("latest-windows-x64.json"));
    await assert.rejects(publish(r, { TEST_MANIFEST: JSON.stringify(bad) }), why);
    assert.ok(!existsSync(at("release.json")), "the old name is not written");
    rmSync(at("latest-windows-x64.json"));
  }
});

test("a release under the old name alone gets its signed manifest; another archive there stops", async () => {
  const r = release(101);
  await publish(r);
  rmSync(at("latest-windows-x64.json"));
  await assert.rejects(publish(release(101, packed("other bytes"))), /already out as another archive/);
  assert.ok(!existsSync(at("latest-windows-x64.json")));
  assert.equal(await publish(r), "published");
  assert.deepEqual(readFileSync(at("release.json")), readFileSync(at("latest-windows-x64.json")));
});

test("an answer that is neither a manifest nor 404 is said with its address, status and start", async () => {
  answer = { status: 403, body: `denied ${"x".repeat(400)}` };
  await assert.rejects(publish(release(101)), (e) => {
    assert.equal(e.message, `GET ${base}/${FOLDER}/latest-windows-x64.json answered 403: denied ${"x".repeat(153)}`);
    return true;
  });
  assert.deepEqual(calls(), []);
});

test("a feed that is ahead stays as it is, an unsigned one before the first signed release too", async () => {
  put("release.json", '{"versionCode":102}');
  assert.equal(await publish(release(101)), "newer");
  assert.deepEqual(calls(), []);
  assert.equal(await publish(release(103)), "published");
  assert.equal(await publish(release(101)), "newer");
});

test("the command's last line says what became of the release, as the workflows read it", async () => {
  const script = join(dirname(fileURLToPath(import.meta.url)), "publish-release.mjs");
  const run = async (r) => {
    const { stdout } = await promisify(execFile)(process.execPath, [script, "--platform", "win-x64", "--dir", r.dir, "--prefix", "comma/pion/staging", "--channel", "staging", "--public-base", base], { env });
    return JSON.parse(stdout.trimEnd().split("\n").at(-1));
  };
  const r = release(102);
  assert.deepEqual(await run(r), { platform: "win-x64", publish: "published" });
  assert.deepEqual(await run(r), { platform: "win-x64", publish: "already" });
  assert.deepEqual(await run(release(101)), { platform: "win-x64", publish: "newer" });
});

test("a part of the configuration missing is an error that names it", async () => {
  for (const name of ["PION_RELEASE_ED25519_SEED", "COMMA_UPDATE_PUBLIC_KEY", "PION_RELEASE", "AWS_SECRET_ACCESS_KEY"]) {
    await assert.rejects(publish(release(101), { [name]: "" }), new RegExp(`${name} missing`));
  }
  assert.deepEqual(calls(), []);
});

test("a new key takes over a feed its named predecessor signed", async () => {
  put("latest-windows-x64.json", manifest(release(100), { key: OLD_KEY }));
  assert.equal(await publish(release(101), { COMMA_UPDATE_PREVIOUS_PUBLIC_KEY: OLD_KEY.pub }), "published");
  assert.ok(calls().find((c) => c[0] === "pion-release").includes(OLD_KEY.pub));
  assert.equal(await publish(release(102), { COMMA_UPDATE_PREVIOUS_PUBLIC_KEY: OLD_KEY.pub }), "published");
  assert.ok(!calls().filter((c) => c[0] === "pion-release")[1].includes("--prev-pubkey"), "once the new key signs the live one, no longer");
});

test("a pion-release that fails leaves the old name alone", async () => {
  await assert.rejects(publish(release(101), { PION_RELEASE_FAILS: "1" }), /pion-release failed/);
  assert.ok(!existsSync(at("release.json")));
});

function makeFor(platform, build, file, body) {
  const dir = mkdtempSync(join(root, "dist-"));
  writeFileSync(join(dir, file), body);
  writeFileSync(join(dir, "build.json"), JSON.stringify({ version: `0.1.${build}`, build, file }));
  return { dir, ...readRelease(dir, platform) };
}
const macZip = (text) => zip({ "Comma Staging.app/Contents/Resources/build.json": JSON.stringify({ updateKeys: { active: KEY.pub } }), "Comma Staging.app/Contents/MacOS/Comma": text });
const run = (platform, r) => publishRelease({ platform, dir: r.dir, prefix: "comma/pion/staging", channel: "staging", publicBase: base, env });

test("mac-arm64 enables mac-zip deltas on initial and subsequent publishes, while win-x64 and linux-x64 do not", async () => {
  assert.equal(await run("mac-arm64", makeFor("mac-arm64", 101, "Comma-Staging-101-arm64-mac.zip", macZip("v1"))), "published");
  assert.equal(await run("mac-arm64", makeFor("mac-arm64", 102, "Comma-Staging-102-arm64-mac.zip", macZip("v2"))), "published");
  assert.equal(await run("win-x64", release(101)), "published");
  assert.equal(await run("linux-x64", makeFor("linux-x64", 101, "Comma-Staging-101-x64-linux.tar.gz", "tarball")), "published");

  const ran = calls().filter((c) => c[0] === "pion-release");
  assert.equal(ran.length, 4);
  const [macInit, macNext, win, linux] = ran;
  for (const call of [macInit, macNext]) {
    const idx = call.indexOf("--delta-mode");
    assert.ok(idx > 0, `expected --delta-mode in ${JSON.stringify(call)}`);
    assert.deepEqual(call.slice(idx, idx + 4), ["--delta-mode", "mac-zip", "--delta-deadline-sec", "90"]);
  }
  assert.ok(macInit.includes("--initial"));
  assert.ok(!macNext.includes("--initial"));
  assert.ok(!win.includes("--delta-mode"), `unexpected --delta-mode for win-x64: ${JSON.stringify(win)}`);
  assert.ok(!linux.includes("--delta-mode"), `unexpected --delta-mode for linux-x64: ${JSON.stringify(linux)}`);
});

test("mac-arm64 can still verify history with the previous key after latest has switched keys", async () => {
  const macRelease = (build) => makeFor("mac-arm64", build, `Comma-Staging-${build}-arm64-mac.zip`, macZip(`program ${build}`));
  env.COMMA_UPDATE_PREVIOUS_PUBLIC_KEY = OLD_KEY.pub;
  await run("mac-arm64", macRelease(101));
  await run("mac-arm64", macRelease(102));
  delete env.COMMA_UPDATE_PREVIOUS_PUBLIC_KEY;
  await run("mac-arm64", macRelease(103));
  await publish(release(101));
  await publish(release(102), { COMMA_UPDATE_PREVIOUS_PUBLIC_KEY: OLD_KEY.pub });

  const [macInitial, macWithPrevious, macWithoutPrevious, , winWithPrevious] = calls().filter((c) => c[0] === "pion-release");
  assert.ok(macInitial.includes("--initial"));
  assert.ok(!macInitial.includes("--prev-pubkey"));
  const prevIndex = macWithPrevious.indexOf("--prev-pubkey");
  assert.ok(prevIndex > 0);
  assert.equal(macWithPrevious[prevIndex + 1], OLD_KEY.pub);
  assert.ok(!macWithoutPrevious.includes("--prev-pubkey"));
  assert.ok(!winWithPrevious.includes("--prev-pubkey"));
});

test("getLive retries transient fetch failed, 429 and 5xx errors and succeeds", async () => {
  const sleeps = [];
  const sleepFn = async (ms) => { sleeps.push(ms); };
  let n = 0;
  const responses = [
    () => { throw new TypeError("fetch failed", { cause: Object.assign(new Error("connect ECONNRESET"), { code: "ECONNRESET" }) }); },
    () => new Response("slow down", { status: 429 }),
    () => new Response("ok-body", { status: 200 }),
  ];
  const body = await getLive("https://example.invalid/latest.json", { fetchFn: async () => responses[n++](), sleepFn });
  assert.equal(body.toString("utf8"), "ok-body");
  assert.equal(n, 3);
  assert.deepEqual(sleeps, [500, 1500]);

  const sleeps5xx = [];
  let m = 0;
  const body5xx = await getLive("https://example.invalid/latest.json", {
    fetchFn: async () => (++m === 1 ? new Response("bad gateway", { status: 502 }) : new Response("recovered", { status: 200 })),
    sleepFn: async (ms) => { sleeps5xx.push(ms); },
  });
  assert.equal(body5xx.toString("utf8"), "recovered");
  assert.equal(m, 2);
  assert.deepEqual(sleeps5xx, [500]);
});

test("getLive does not retry 400, 403 or 404", async () => {
  for (const status of [400, 403]) {
    let calls = 0;
    const sleeps = [];
    await assert.rejects(
      getLive("https://example.invalid/latest.json", {
        fetchFn: async () => { calls++; return new Response("denied", { status }); },
        sleepFn: async (ms) => { sleeps.push(ms); },
      }),
      new RegExp(`answered ${status}: denied`),
    );
    assert.equal(calls, 1);
    assert.deepEqual(sleeps, []);
  }
  let calls404 = 0;
  const sleeps404 = [];
  const res404 = await getLive("https://example.invalid/missing.json", {
    fetchFn: async () => { calls404++; return new Response("nope", { status: 404 }); },
    sleepFn: async (ms) => { sleeps404.push(ms); },
  });
  assert.equal(res404, null);
  assert.equal(calls404, 1);
  assert.deepEqual(sleeps404, []);
});

test("getLive reports error cause after exhausting retries", async () => {
  for (const [cause, expected] of [
    [Object.assign(new Error("connect ECONNRESET"), { code: "ECONNRESET" }), "fetch failed (ECONNRESET)"],
    [new Error("socket hang up"), "fetch failed (socket hang up)"],
  ]) {
    let calls = 0;
    const sleeps = [];
    await assert.rejects(
      getLive("https://example.invalid/latest.json", {
        fetchFn: async () => { calls++; throw new TypeError("fetch failed", { cause }); },
        sleepFn: async (ms) => { sleeps.push(ms); },
      }),
      (e) => {
        assert.equal(e.message, expected);
        return true;
      },
    );
    assert.equal(calls, 3);
    assert.deepEqual(sleeps, [500, 1500]);
  }
});
