import assert from "node:assert/strict";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { gzipSync } from "node:zlib";
import {
  SKYDIVE_RELEASE_ARCHIVES,
  SKYDIVE_RELEASE_BASE_URL,
  extractVerifiedSkydiveArchive,
  fetchSkydiveRelease,
  resolveSkydiveBaseUrl,
  sha256Buffer,
  validateArchiveEntryPath,
} from "./fetch-skydive-release.mjs";

function tarHeader(name, size, typeflag = "0") {
  const header = Buffer.alloc(512, 0);
  header.write(name, 0, Math.min(Buffer.byteLength(name), 100), "utf8");
  header.write("0000755\0", 100, 8, "ascii");
  header.write("0000000\0", 108, 8, "ascii");
  header.write("0000000\0", 116, 8, "ascii");
  header.write(`${size.toString(8).padStart(11, "0")}\0`, 124, 12, "ascii");
  header.write("00000000000\0", 136, 12, "ascii");
  header.fill(0x20, 148, 156);
  header.write(typeflag, 156, 1, "ascii");
  header.write("ustar\0", 257, 6, "ascii");
  header.write("00", 263, 2, "ascii");
  let sum = 0;
  for (let i = 0; i < 512; i++) sum += header[i];
  header.write(`${sum.toString(8).padStart(6, "0")}\0 `, 148, 8, "ascii");
  return header;
}

function makeTarGz(entries) {
  const chunks = [];
  for (const { name, content = Buffer.alloc(0), typeflag = "0" } of entries) {
    const data = Buffer.isBuffer(content) ? content : Buffer.from(content);
    chunks.push(tarHeader(name, typeflag === "0" ? data.length : 0, typeflag));
    if (typeflag === "0" && data.length > 0) {
      chunks.push(data);
      const pad = (512 - (data.length % 512)) % 512;
      if (pad > 0) chunks.push(Buffer.alloc(pad, 0));
    }
  }
  chunks.push(Buffer.alloc(1024, 0));
  return gzipSync(Buffer.concat(chunks));
}

function crc32(buf) {
  let c = 0xffffffff;
  for (let i = 0; i < buf.length; i++) {
    c ^= buf[i];
    for (let j = 0; j < 8; j++) {
      c = (c >>> 1) ^ (c & 1 ? 0xedb88320 : 0);
    }
  }
  return (c ^ 0xffffffff) >>> 0;
}

function makeZip(entries) {
  const locals = [];
  const centrals = [];
  let offset = 0;
  for (const { name, content = Buffer.alloc(0), externalAttr = 0 } of entries) {
    const nameBuf = Buffer.from(name, "utf8");
    const data = Buffer.isBuffer(content) ? content : Buffer.from(content);
    const crc = crc32(data);
    const local = Buffer.alloc(30 + nameBuf.length);
    local.writeUInt32LE(0x04034b50, 0);
    local.writeUInt16LE(20, 4);
    local.writeUInt32LE(crc, 14);
    local.writeUInt32LE(data.length, 18);
    local.writeUInt32LE(data.length, 22);
    local.writeUInt16LE(nameBuf.length, 26);
    nameBuf.copy(local, 30);
    locals.push(local, data);

    const central = Buffer.alloc(46 + nameBuf.length);
    central.writeUInt32LE(0x02014b50, 0);
    central.writeUInt16LE(20, 4);
    central.writeUInt16LE(20, 6);
    central.writeUInt32LE(crc, 16);
    central.writeUInt32LE(data.length, 20);
    central.writeUInt32LE(data.length, 24);
    central.writeUInt16LE(nameBuf.length, 28);
    central.writeUInt32LE(externalAttr, 38);
    central.writeUInt32LE(offset, 42);
    nameBuf.copy(central, 46);
    centrals.push(central);
    offset += local.length + data.length;
  }
  const cdBuf = Buffer.concat(centrals);
  const eocd = Buffer.alloc(22);
  eocd.writeUInt32LE(0x06054b50, 0);
  eocd.writeUInt16LE(entries.length, 8);
  eocd.writeUInt16LE(entries.length, 10);
  eocd.writeUInt32LE(cdBuf.length, 12);
  eocd.writeUInt32LE(offset, 16);
  return Buffer.concat([...locals, cdBuf, eocd]);
}

test("base URL defaults to monoid.garden public release and honors SKYDIVE_RELEASE_BASE_URL", () => {
  assert.equal(
    resolveSkydiveBaseUrl({}),
    "https://monoid.garden/s3/afk-ai/skydive-releases/v0.1.0"
  );
  assert.equal(resolveSkydiveBaseUrl({}), SKYDIVE_RELEASE_BASE_URL);
  assert.equal(
    resolveSkydiveBaseUrl({
      SKYDIVE_RELEASE_BASE_URL: "https://mirror.example.invalid/skydive/v0.1.0///",
    }),
    "https://mirror.example.invalid/skydive/v0.1.0"
  );
  assert.equal(
    resolveSkydiveBaseUrl({ SKYDIVE_RELEASE_BASE_URL: "  " }),
    SKYDIVE_RELEASE_BASE_URL
  );
});

test("rejects unsafe archive paths", () => {
  for (const bad of [
    "../SkydiveHost",
    "dir/../../evil",
    "/abs/SkydiveHost",
    "a\\b",
    "C:/x",
    "a/b\0c",
  ]) {
    assert.throws(() => validateArchiveEntryPath(bad), /Unsafe Skydive archive entry/);
  }
  assert.equal(
    validateArchiveEntryPath("skydive-v0.1.0-linux-x64/SkydiveHost"),
    "skydive-v0.1.0-linux-x64/SkydiveHost"
  );
});

test("rejects SHA-256 mismatch fail-closed and deletes corrupt cache file", async () => {
  const root = mkdtempSync(join(tmpdir(), "skydive-fetch-sha-"));
  try {
    const cacheDir = join(root, "cache");
    const outDir = join(root, "out");
    mkdirSync(cacheDir, { recursive: true });
    const spec = SKYDIVE_RELEASE_ARCHIVES["linux/x64"];
    const badPath = join(cacheDir, spec.archive);
    writeFileSync(badPath, "corrupted-bytes");
    await assert.rejects(
      () =>
        fetchSkydiveRelease({
          platform: "linux",
          arch: "x64",
          outDir,
          cacheDir,
          allowNetwork: false,
        }),
      /SHA-256 mismatch/
    );
    assert.equal(existsSync(badPath), false);
    assert.equal(existsSync(join(outDir, spec.host)), false);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("rejects missing required binary and path traversal inside tar.gz and zip", () => {
  const root = mkdtempSync(join(tmpdir(), "skydive-fetch-archive-"));
  try {
    const missingTar = makeTarGz([{ name: "pkg/SkydiveHost", content: "host" }]);
    const missingTarPath = join(root, "missing.tar.gz");
    writeFileSync(missingTarPath, missingTar);
    assert.throws(
      () =>
        extractVerifiedSkydiveArchive(
          missingTarPath,
          {
            archive: "missing.tar.gz",
            sha256: sha256Buffer(missingTar),
            host: "SkydiveHost",
            rtc: "libskydive_rtc.so",
            format: "tar.gz",
          },
          join(root, "out1")
        ),
      /missing required file libskydive_rtc\.so/
    );

    const traversalTar = makeTarGz([
      { name: "../SkydiveHost", content: "evil" },
      { name: "libskydive_rtc.so", content: "rtc" },
    ]);
    const traversalTarPath = join(root, "trav.tar.gz");
    writeFileSync(traversalTarPath, traversalTar);
    assert.throws(
      () =>
        extractVerifiedSkydiveArchive(
          traversalTarPath,
          {
            archive: "trav.tar.gz",
            sha256: sha256Buffer(traversalTar),
            host: "SkydiveHost",
            rtc: "libskydive_rtc.so",
            format: "tar.gz",
          },
          join(root, "out2")
        ),
      /Unsafe Skydive archive entry/
    );

    const symlinkTar = makeTarGz([
      { name: "SkydiveHost", typeflag: "2" },
      { name: "libskydive_rtc.so", content: "rtc" },
    ]);
    const symlinkTarPath = join(root, "sym.tar.gz");
    writeFileSync(symlinkTarPath, symlinkTar);
    assert.throws(
      () =>
        extractVerifiedSkydiveArchive(
          symlinkTarPath,
          {
            archive: "sym.tar.gz",
            sha256: sha256Buffer(symlinkTar),
            host: "SkydiveHost",
            rtc: "libskydive_rtc.so",
            format: "tar.gz",
          },
          join(root, "out3")
        ),
      /Unsafe Skydive tar entry type/
    );

    const traversalZip = makeZip([
      { name: "../SkydiveHost.exe", content: "evil" },
      { name: "skydive_rtc.dll", content: "rtc" },
    ]);
    const traversalZipPath = join(root, "trav.zip");
    writeFileSync(traversalZipPath, traversalZip);
    assert.throws(
      () =>
        extractVerifiedSkydiveArchive(
          traversalZipPath,
          {
            archive: "trav.zip",
            sha256: sha256Buffer(traversalZip),
            host: "SkydiveHost.exe",
            rtc: "skydive_rtc.dll",
            format: "zip",
          },
          join(root, "out4")
        ),
      /Unsafe Skydive archive entry/
    );

    const symlinkZip = makeZip([
      {
        name: "SkydiveHost.exe",
        content: "target",
        externalAttr: (0o120777 << 16) >>> 0,
      },
      { name: "skydive_rtc.dll", content: "rtc" },
    ]);
    const symlinkZipPath = join(root, "sym.zip");
    writeFileSync(symlinkZipPath, symlinkZip);
    assert.throws(
      () =>
        extractVerifiedSkydiveArchive(
          symlinkZipPath,
          {
            archive: "sym.zip",
            sha256: sha256Buffer(symlinkZip),
            host: "SkydiveHost.exe",
            rtc: "skydive_rtc.dll",
            format: "zip",
          },
          join(root, "out5")
        ),
      /symlink/
    );
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("supports offline local overrides and verified cache reuse without network", async () => {
  const root = mkdtempSync(join(tmpdir(), "skydive-fetch-ok-"));
  try {
    const localHost = join(root, "local-host");
    const localRtc = join(root, "local-rtc");
    writeFileSync(localHost, "host-bin");
    writeFileSync(localRtc, "rtc-lib");

    const overrideOut = join(root, "override-out");
    const overrideResult = await fetchSkydiveRelease({
      platform: "linux",
      arch: "x64",
      outDir: overrideOut,
      hostOverride: localHost,
      rtcOverride: localRtc,
      allowNetwork: false,
    });
    assert.equal(overrideResult.source, "override");
    assert.equal(readFileSync(overrideResult.hostPath, "utf8"), "host-bin");
    assert.equal(readFileSync(overrideResult.rtcPath, "utf8"), "rtc-lib");

    const tarBytes = makeTarGz([
      { name: "skydive-v0.1.0-linux-x64/SkydiveHost", content: "cached-host" },
      { name: "skydive-v0.1.0-linux-x64/libskydive_rtc.so", content: "cached-rtc" },
    ]);
    const spec = {
      archive: "fixture.tar.gz",
      sha256: sha256Buffer(tarBytes),
      host: "SkydiveHost",
      rtc: "libskydive_rtc.so",
      format: "tar.gz",
    };
    const cacheDir = join(root, "cache");
    mkdirSync(cacheDir, { recursive: true });
    writeFileSync(join(cacheDir, spec.archive), tarBytes);
    const cacheOut = join(root, "cache-out");
    const cacheResult = await fetchSkydiveRelease({
      platform: "linux",
      arch: "x64",
      outDir: cacheOut,
      cacheDir,
      releaseSpec: spec,
      env: {},
      allowNetwork: false,
    });
    assert.equal(cacheResult.source, "cache");
    assert.equal(readFileSync(cacheResult.hostPath, "utf8"), "cached-host");
    assert.equal(readFileSync(cacheResult.rtcPath, "utf8"), "cached-rtc");

    // Verify anonymous download uses public base URL without Authorization header.
    const calls = [];
    const dlOut = join(root, "dl-out");
    const dlCache = join(root, "dl-cache");
    const mockFetch = async (url, init = {}) => {
      calls.push({ url, auth: init.headers?.Authorization });
      if (url === `${SKYDIVE_RELEASE_BASE_URL}/${spec.archive}`) {
        return new Response(tarBytes, { status: 200 });
      }
      return new Response("not found", { status: 404 });
    };
    const dlResult = await fetchSkydiveRelease({
      platform: "linux",
      arch: "x64",
      outDir: dlOut,
      cacheDir: dlCache,
      releaseSpec: spec,
      env: {},
      fetch: mockFetch,
    });
    assert.equal(dlResult.source, "download");
    assert.equal(calls.length, 1);
    assert.equal(calls[0].url, `${SKYDIVE_RELEASE_BASE_URL}/${spec.archive}`);
    assert.equal(calls[0].auth, undefined);

    // Verify SKYDIVE_RELEASE_BASE_URL override works with fail-closed SHA-256 check.
    const mirrorCalls = [];
    const mirrorResult = await fetchSkydiveRelease({
      platform: "linux",
      arch: "x64",
      outDir: join(root, "mirror-out"),
      cacheDir: join(root, "mirror-cache"),
      releaseSpec: spec,
      env: { SKYDIVE_RELEASE_BASE_URL: "https://mirror.example.invalid/skydive/" },
      fetch: async (url, init = {}) => {
        mirrorCalls.push({ url, auth: init.headers?.Authorization });
        return new Response(tarBytes, { status: 200 });
      },
    });
    assert.equal(mirrorResult.source, "download");
    assert.equal(
      mirrorCalls[0].url,
      `https://mirror.example.invalid/skydive/${spec.archive}`
    );
    assert.equal(mirrorCalls[0].auth, undefined);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});
