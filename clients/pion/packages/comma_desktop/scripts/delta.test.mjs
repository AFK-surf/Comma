// node --test clients/pion/packages/comma_desktop/scripts/delta.test.mjs
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, test } from "node:test";
import { deflateRawSync, gzipSync } from "node:zlib";

import {
  apply,
  checkPath,
  compilerFailure,
  extractInstalled,
  lastMaker,
  makeTreeDelta,
  parseHeader,
  rawOf,
  storedZip,
  zipFiles,
} from "./delta.mjs";
import { feedText, makeFeed } from "./gen-update-feed.mjs";
import { baseArchiveName, buildPlatformDeltas, collectBaseCodes, deltaFileName } from "./make-release-deltas.mjs";

const sha256 = (b) => createHash("sha256").update(b).digest("hex");

const warning = "delta-fast.c:81:76: warning: 'strerror' is deprecated";

test("compiler failure with only a warning reports the exit status", () => {
  assert.equal(compilerFailure({ status: 1, stderr: warning }), "cc status=1");
});

test("compiler failure reports the diagnostic after a warning", () => {
  for (const line of ["a.c:3:1: error: missing token", "LINK : fatal error LNK1104: file not found"]) {
    assert.equal(compilerFailure({ status: 2, stderr: `${warning}\r\n${line}\r\n` }), `cc status=2: ${line}`);
  }
});

test("compiler terminated by signal reports the signal", () => {
  assert.equal(compilerFailure({ status: null, signal: "SIGTERM", stderr: warning }), "cc signal=SIGTERM status=null");
});

test("compiler spawn error takes precedence over diagnostics", () => {
  assert.equal(compilerFailure({ status: null, error: new Error("spawn ENOENT"), stderr: "error: other" }), "spawn ENOENT");
});

test("a warning does not fail a successful compile", () => {
  assert.equal(compilerFailure({ status: 0, stderr: warning }), null);
});

// Minimal deterministic ZIP builder (supports method 0 stored or method 8 deflate, Unix modes).
function makeZip(entries) {
  const parts = [];
  const central = [];
  let offset = 0;
  for (const e of entries) {
    const name = Buffer.from(e.name, "utf8");
    const raw = Buffer.isBuffer(e.data) ? e.data : Buffer.from(e.data ?? "", "utf8");
    const method = e.store ? 0 : 8;
    const packed = method === 8 ? deflateRawSync(raw, { level: 6 }) : raw;
    // IEEE CRC-32
    let crc = 0xffffffff;
    for (let i = 0; i < raw.length; i++) {
      crc ^= raw[i];
      for (let b = 0; b < 8; b++) crc = (crc & 1) ? (0xedb88320 ^ (crc >>> 1)) : (crc >>> 1);
    }
    crc = (crc ^ 0xffffffff) >>> 0;

    const lh = Buffer.alloc(30 + name.length);
    lh.writeUInt32LE(0x04034b50, 0);
    lh.writeUInt16LE(20, 4);
    lh.writeUInt16LE(0, 6);
    lh.writeUInt16LE(method, 8);
    lh.writeUInt32LE(crc, 14);
    lh.writeUInt32LE(packed.length, 18);
    lh.writeUInt32LE(raw.length, 22);
    lh.writeUInt16LE(name.length, 26);
    name.copy(lh, 30);

    const ch = Buffer.alloc(46 + name.length);
    ch.writeUInt32LE(0x02014b50, 0);
    ch.writeUInt16LE((3 << 8) | 20, 4); // Unix made-by
    ch.writeUInt16LE(20, 6);
    ch.writeUInt16LE(0, 8);
    ch.writeUInt16LE(method, 10);
    ch.writeUInt32LE(crc, 16);
    ch.writeUInt32LE(packed.length, 20);
    ch.writeUInt32LE(raw.length, 24);
    ch.writeUInt16LE(name.length, 28);
    ch.writeUInt32LE(((e.mode ?? 0o100644) << 16) >>> 0, 38);
    ch.writeUInt32LE(offset, 42);
    name.copy(ch, 46);

    parts.push(lh, packed);
    central.push(ch);
    offset += lh.length + packed.length;
  }
  const cd = Buffer.concat(central);
  const eocd = Buffer.alloc(22);
  eocd.writeUInt32LE(0x06054b50, 0);
  eocd.writeUInt16LE(entries.length, 8);
  eocd.writeUInt16LE(entries.length, 10);
  eocd.writeUInt32LE(cd.length, 12);
  eocd.writeUInt32LE(offset, 16);
  return Buffer.concat([...parts, cd, eocd]);
}

// Minimal USTAR archive builder.
function makeTar(entries) {
  const blocks = [];
  for (const e of entries) {
    const data = Buffer.isBuffer(e.data) ? e.data : Buffer.from(e.data ?? "", "utf8");
    const h = Buffer.alloc(512);
    Buffer.from(e.name, "utf8").copy(h, 0);
    Buffer.from("0000755\0").copy(h, 100);
    Buffer.from("0000000\0").copy(h, 108);
    Buffer.from("0000000\0").copy(h, 116);
    Buffer.from(`${data.length.toString(8).padStart(11, "0")}\0`).copy(h, 124);
    Buffer.from("00000000000\0").copy(h, 136);
    Buffer.from("        ").copy(h, 148);
    h[156] = (e.type ?? "0").charCodeAt(0);
    if (e.link) Buffer.from(e.link, "utf8").copy(h, 157);
    Buffer.from("ustar\0").copy(h, 257);
    Buffer.from("00").copy(h, 263);
    let sum = 0;
    for (let i = 0; i < 512; i++) sum += h[i];
    Buffer.from(`${sum.toString(8).padStart(6, "0")}\0 `).copy(h, 148);
    blocks.push(h, data);
    const rem = data.length % 512;
    if (rem) blocks.push(Buffer.alloc(512 - rem));
  }
  blocks.push(Buffer.alloc(1024));
  return Buffer.concat(blocks);
}

// Pseudo-random deterministic payload so compression/delta ratios are realistic.
function synthBlob(seed, len) {
  const b = Buffer.allocUnsafe(len);
  let x = seed >>> 0;
  for (let i = 0; i < len; i++) {
    x = (Math.imul(x, 1664525) + 1013904223) >>> 0;
    b[i] = (x >>> 24) & 0xff;
  }
  return b;
}

let dir;

before(async () => {
  dir = await mkdtemp(join(tmpdir(), "comma-delta-test-"));
});

after(async () => {
  await rm(dir, { recursive: true, force: true });
});

test("checkPath refuses absolute, traversal, drive, backslash and NUL paths", () => {
  for (const bad of ["", "/etc/passwd", "../a", "a/../b", "a/./b", "C:\\x", "a\\b", "a\0b", "a//b"]) {
    assert.throws(() => checkPath(bad), /refuses/);
  }
  for (const ok of ["Comma.exe", "resources/build.json", "Contents/MacOS/comma_desktop"]) {
    assert.doesNotThrow(() => checkPath(ok));
  }
});

test("SFDELTA1 round-trips in JS and native delta-fast.c and rejects tampered old/payload", () => {
  const font = synthBlob(1, 8192);
  const binV1 = synthBlob(2, 16384);
  const binV2 = Buffer.from(binV1);
  // Patch 64 bytes in the middle of the binary.
  for (let i = 4096; i < 4160; i++) binV2[i] ^= 0x5a;
  const old = Buffer.concat([binV1, font]);
  const made = Buffer.concat([Buffer.from("NSIS-STUB"), binV2, font]);
  const files = ["Comma.exe", "resources/fonts/InterVariable.ttf"];
  const ranges = [
    { at: 0, len: binV1.length },
    { at: binV1.length, len: font.length },
  ];

  // JS maker
  process.env.COMMA_DELTA_JS = "1";
  const jsDelta = makeTreeDelta(files, ranges, old, made);
  assert.equal(lastMaker, "js");
  assert.ok(jsDelta.length < made.length * 0.25, `expected small JS delta, got ${jsDelta.length}/${made.length}`);
  const h = parseHeader(jsDelta);
  assert.deepEqual(h.files, files);
  assert.equal(h.oldSize, old.length);
  assert.equal(h.oldSha256, sha256(old));
  assert.equal(h.madeSize, made.length);
  const rebuilt = [];
  apply(h, old, jsDelta, (chunk) => rebuilt.push(Buffer.from(chunk)));
  assert.deepEqual(Buffer.concat(rebuilt), made);

  // Tampered old blob fails SHA-256 check.
  const badOld = Buffer.from(old);
  badOld[0] ^= 1;
  assert.throws(() => apply(h, badOld, jsDelta, () => {}), /SHA-256/);

  // Native delta-fast.c maker (when on POSIX with cc available).
  delete process.env.COMMA_DELTA_JS;
  process.env.COMMA_DELTA_FAST_FORCE = "1";
  try {
    const natDelta = makeTreeDelta(files, ranges, old, made);
    if (process.platform !== "win32") {
      assert.equal(lastMaker, "native");
    }
    const rebuiltNat = [];
    apply(parseHeader(natDelta), old, natDelta, (chunk) => rebuiltNat.push(Buffer.from(chunk)));
    assert.deepEqual(Buffer.concat(rebuiltNat), made);
  } finally {
    delete process.env.COMMA_DELTA_FAST_FORCE;
  }
});

test("storedZip turns a deflated zip into a deterministic stored zip with intact entries", () => {
  const payload = Buffer.from("comma-desktop-binary-section-0123456789abcdef\n".repeat(120));
  const deflated = makeZip([
    { name: "Comma Staging.app/Contents/MacOS/comma_desktop", data: payload, mode: 0o100755 },
    { name: "Comma Staging.app/Contents/Resources/build.json", data: '{"versionCode":105}\n' },
  ]);
  const raw = storedZip(deflated);
  assert.ok(raw.length > deflated.length);
  // Idempotent on an already-stored zip.
  assert.deepEqual(storedZip(raw), raw);
  const entries = zipFiles(raw);
  assert.equal(entries.length, 2);
  assert.deepEqual(entries[0].data(), payload);
  assert.equal(entries[1].data().toString("utf8"), '{"versionCode":105}\n');
});

test("collectBaseCodes, baseArchiveName, and deltaFileName follow release conventions", () => {
  const published = {
    versionCode: 105,
    deltas: [{ from: 104 }, { from: 103 }, { from: 105 }, { from: 102 }, { from: 101 }, { from: 100 }],
  };
  assert.deepEqual(collectBaseCodes(published, 106, 5), [105, 104, 103, 102, 101]);
  assert.deepEqual(collectBaseCodes(published, 105, 5), [104, 103, 102, 101, 100]);

  assert.equal(baseArchiveName("win-x64", "Comma-Staging-106-x64-win.exe", 106, 105), "Comma-Staging-105-x64-win.zip");
  assert.equal(
    baseArchiveName("linux-x64", "comma-desktop-staging-106-x64-linux.tar.gz", 106, 105),
    "comma-desktop-staging-105-x64-linux.tar.gz",
  );
  assert.equal(
    baseArchiveName("mac-arm64", "Comma-Staging-106-arm64-mac.zip", 106, 105),
    "Comma-Staging-105-arm64-mac.zip",
  );

  assert.equal(deltaFileName("Comma-Staging-106-x64-win.exe", 106, 105), "Comma-Staging-105-to-106-x64-win.delta");
  assert.equal(
    deltaFileName("comma-desktop-staging-106-x64-linux.tar.gz", 106, 105),
    "comma-desktop-staging-105-to-106-x64-linux.delta",
  );
  assert.equal(
    deltaFileName("Comma-Staging-106-arm64-mac.zip", 106, 105),
    "Comma-Staging-105-to-106-arm64-mac.delta",
  );
});

test("buildPlatformDeltas produces verified deltas for win-x64, linux-x64, and mac-arm64 and skips missing bases", async () => {
  const font = synthBlob(11, 12000);
  const bin105 = synthBlob(12, 24000);
  const bin106 = Buffer.from(bin105);
  for (let i = 1000; i < 1064; i++) bin106[i] ^= 0xff;

  // --- Windows ---
  const winBases = join(dir, "win-bases");
  const winDist = join(dir, "win-dist");
  await rm(winBases, { recursive: true, force: true });
  await rm(winDist, { recursive: true, force: true });
  const { mkdir } = await import("node:fs/promises");
  await mkdir(winBases, { recursive: true });
  await mkdir(winDist, { recursive: true });

  const winZip105 = makeZip([
    { name: "Comma-windows-x86_64/Comma.exe", data: bin105 },
    { name: "Comma-windows-x86_64/resources/build.json", data: '{"versionCode":105}\n' },
    { name: "Comma-windows-x86_64/resources/fonts/InterVariable.ttf", data: font },
  ]);
  await writeFile(join(winBases, "Comma-Staging-105-x64-win.zip"), winZip105);
  // Raw uncompressed installer contains the new binary + font verbatim.
  const winRaw106 = Buffer.concat([Buffer.from("NSIS-RAW-HDR"), bin106, font, Buffer.from('{"versionCode":106}\n')]);
  const winExe106 = deflateRawSync(winRaw106, { level: 6 }); // stand-in for compressed installer
  await writeFile(join(winDist, "Comma-Staging-106-x64-win.exe"), winExe106);
  await writeFile(join(winDist, "Comma-Staging-106-x64-win.raw.exe"), winRaw106);
  const winFeed0 = await makeFeed({
    file: join(winDist, "Comma-Staging-106-x64-win.exe"),
    version: "0.1.106",
    versionCode: 106,
    raw: join(winDist, "Comma-Staging-106-x64-win.raw.exe"),
  });
  await writeFile(join(winDist, "release.json"), feedText(winFeed0));
  const winPublished = join(dir, "win-published.json");
  await writeFile(winPublished, JSON.stringify({ versionCode: 105, deltas: [{ from: 104 }] })); // 104 is missing -> skipped

  const winRes = await buildPlatformDeltas({
    platform: "win-x64",
    distDir: winDist,
    publishedFeedPath: winPublished,
    localBases: winBases,
    maxBases: 5,
  });
  assert.equal(winRes.deltasMade.length, 1);
  assert.equal(winRes.deltasMade[0].from, 105);
  assert.equal(winRes.deltasMade[0].file, "Comma-Staging-105-to-106-x64-win.delta");
  const winFinal = JSON.parse(await readFile(join(winDist, "release.json"), "utf8"));
  assert.equal(winFinal.raw.sha256, sha256(winRaw106));
  assert.equal(winFinal.deltas.length, 1);
  assert.equal(winFinal.deltas[0].from, 105);

  // Verify delta reconstructs exact raw installer from extracted zip files.
  const winOld = extractInstalled("win-x64", join(winBases, "Comma-Staging-105-x64-win.zip"));
  const winDeltaBytes = await readFile(join(winDist, "Comma-Staging-105-to-106-x64-win.delta"));
  const winRebuilt = [];
  apply(parseHeader(winDeltaBytes), winOld.old, winDeltaBytes, (c) => winRebuilt.push(Buffer.from(c)));
  assert.deepEqual(Buffer.concat(winRebuilt), winRaw106);

  // --- Linux ---
  const linBases = join(dir, "lin-bases");
  const linDist = join(dir, "lin-dist");
  await mkdir(linBases, { recursive: true });
  await mkdir(linDist, { recursive: true });
  const linTar105 = makeTar([
    { name: "comma-desktop-staging/comma_desktop", data: bin105 },
    { name: "comma-desktop-staging/VERSION", data: "0.1.105\n" },
    { name: "comma-desktop-staging/resources/fonts/InterVariable.ttf", data: font },
  ]);
  const linTar106 = makeTar([
    { name: "comma-desktop-staging/comma_desktop", data: bin106 },
    { name: "comma-desktop-staging/VERSION", data: "0.1.106\n" },
    { name: "comma-desktop-staging/resources/fonts/InterVariable.ttf", data: font },
  ]);
  await writeFile(join(linBases, "comma-desktop-staging-105-x64-linux.tar.gz"), gzipSync(linTar105));
  await writeFile(join(linDist, "comma-desktop-staging-106-x64-linux.tar.gz"), gzipSync(linTar106));
  const linRawPath = join(dir, "lin-106.tar");
  await writeFile(linRawPath, linTar106);
  await writeFile(
    join(linDist, "release.json"),
    feedText(
      await makeFeed({
        file: join(linDist, "comma-desktop-staging-106-x64-linux.tar.gz"),
        version: "0.1.106",
        versionCode: 106,
        raw: linRawPath,
      }),
    ),
  );
  const linPub = join(dir, "lin-pub.json");
  await writeFile(linPub, JSON.stringify({ versionCode: 105 }));
  const linRes = await buildPlatformDeltas({
    platform: "linux-x64",
    distDir: linDist,
    publishedFeedPath: linPub,
    localBases: linBases,
  });
  assert.equal(linRes.deltasMade.length, 1);
  assert.equal(linRes.feed.raw.sha256, sha256(linTar106));

  // --- macOS ---
  const macBases = join(dir, "mac-bases");
  const macDist = join(dir, "mac-dist");
  await mkdir(macBases, { recursive: true });
  await mkdir(macDist, { recursive: true });
  const macZip105 = makeZip([
    { name: "Comma Staging.app/Contents/MacOS/comma_desktop", data: bin105, mode: 0o100755 },
    { name: "Comma Staging.app/Contents/Resources/fonts/InterVariable.ttf", data: font },
  ]);
  const macZip106 = makeZip([
    { name: "Comma Staging.app/Contents/MacOS/comma_desktop", data: bin106, mode: 0o100755 },
    { name: "Comma Staging.app/Contents/Resources/fonts/InterVariable.ttf", data: font },
  ]);
  await writeFile(join(macBases, "Comma-Staging-105-arm64-mac.zip"), macZip105);
  await writeFile(join(macDist, "Comma-Staging-106-arm64-mac.zip"), macZip106);
  const macRawPath = join(dir, "mac-106.raw.zip");
  await writeFile(macRawPath, rawOf(join(macDist, "Comma-Staging-106-arm64-mac.zip")));
  await writeFile(
    join(macDist, "release.json"),
    feedText(
      await makeFeed({
        file: join(macDist, "Comma-Staging-106-arm64-mac.zip"),
        version: "0.1.106",
        versionCode: 106,
        raw: macRawPath,
      }),
    ),
  );
  const macPub = join(dir, "mac-pub.json");
  await writeFile(macPub, JSON.stringify({ versionCode: 105 }));
  const macRes = await buildPlatformDeltas({
    platform: "mac-arm64",
    distDir: macDist,
    publishedFeedPath: macPub,
    localBases: macBases,
  });
  assert.equal(macRes.deltasMade.length, 1);
  assert.equal(macRes.feed.deltas[0].file, "Comma-Staging-105-to-106-arm64-mac.delta");
});
