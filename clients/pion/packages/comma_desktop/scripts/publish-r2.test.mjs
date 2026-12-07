// node --test clients/pion/packages/comma_desktop/scripts/publish-r2.test.mjs
import assert from "node:assert/strict";
import { createServer } from "node:http";
import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, test } from "node:test";
import { gzipSync } from "node:zlib";

import { feedText, makeFeed } from "./gen-update-feed.mjs";
import { publishPlatformRelease, signS3Request, uploadAssets } from "./publish-r2.mjs";

let server;
let baseUrl;
let dir;
let objects;
let requests;
let nextGetStatus;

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
    h[156] = "0".charCodeAt(0);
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

before(async () => {
  dir = await mkdtemp(join(tmpdir(), "comma-publish-r2-test-"));
  objects = new Map();
  requests = [];
  nextGetStatus = null;
  server = createServer(async (req, res) => {
    const chunks = [];
    for await (const c of req) chunks.push(c);
    const body = Buffer.concat(chunks);
    requests.push({ method: req.method, url: req.url, headers: { ...req.headers }, size: body.length });
    if (req.method === "GET") {
      if (nextGetStatus !== null) {
        const st = nextGetStatus;
        nextGetStatus = null;
        res.writeHead(st);
        res.end("injected error");
        return;
      }
      const hit = objects.get(req.url);
      if (!hit) {
        res.writeHead(404);
        res.end("NoSuchKey");
        return;
      }
      res.writeHead(200, { "content-type": hit.contentType });
      res.end(hit.body);
      return;
    }
    if (req.method === "PUT") {
      objects.set(req.url, {
        body,
        contentType: req.headers["content-type"] || "application/octet-stream",
        cacheControl: req.headers["cache-control"] || "",
      });
      res.writeHead(200);
      res.end();
      return;
    }
    res.writeHead(405);
    res.end();
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  const addr = server.address();
  baseUrl = `http://127.0.0.1:${addr.port}`;
});

after(async () => {
  server?.close();
  await rm(dir, { recursive: true, force: true });
});

test("signS3Request matches official AWS S3 SigV4 known-answer test vectors (GET and PUT with %24)", () => {
  // Official AWS S3 SigV4 Example 1: GET Object (docs.aws.amazon.com/AmazonS3/latest/API/sig-v4-header-based-auth.html)
  const getHeaders = signS3Request({
    method: "GET",
    url: "https://examplebucket.s3.amazonaws.com/test.txt",
    accessKeyId: "AKIAIOSFODNN7EXAMPLE",
    secretAccessKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
    region: "us-east-1",
    headers: { range: "bytes=0-9" },
    now: new Date("2013-05-24T00:00:00.000Z"),
  });
  assert.equal(
    getHeaders.authorization,
    "AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request, SignedHeaders=host;range;x-amz-content-sha256;x-amz-date, Signature=f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41",
  );

  // Official AWS S3 SigV4 Example 2: PUT Object with URL-encoded `$` (`test%24file.text`)
  const putHeaders = signS3Request({
    method: "PUT",
    url: "https://examplebucket.s3.amazonaws.com/test%24file.text",
    accessKeyId: "AKIAIOSFODNN7EXAMPLE",
    secretAccessKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
    region: "us-east-1",
    body: Buffer.from("Welcome to Amazon S3.", "utf8"),
    headers: { "date": "Fri, 24 May 2013 00:00:00 GMT", "x-amz-storage-class": "REDUCED_REDUNDANCY" },
    now: new Date("2013-05-24T00:00:00.000Z"),
  });
  assert.equal(
    putHeaders.authorization,
    "AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request, SignedHeaders=date;host;x-amz-content-sha256;x-amz-date;x-amz-storage-class, Signature=98ad721746da40c64f1a55b78f14c238d841ea1380cd77a1b5971af0ece108bd",
  );
});

test("publishPlatformRelease uploads assets excluding *.raw.exe and puts release.json strictly last", async () => {
  objects.clear();
  requests.length = 0;
  const dist = join(dir, "win-fresh");
  await mkdir(dist, { recursive: true });
  await writeFile(join(dist, "Comma-Staging-108-x64-win.exe"), Buffer.from("EXE-BYTES"));
  await writeFile(join(dist, "Comma-Staging-108-x64-win.zip"), Buffer.from("ZIP-BYTES"));
  await writeFile(join(dist, "Comma-Staging-108-x64-win.raw.exe"), Buffer.from("RAW-NEVER-UPLOAD"));
  await writeFile(join(dist, "release.json"), JSON.stringify({ version: "0.1.108", versionCode: 108, file: "Comma-Staging-108-x64-win.exe" }));

  const res = await publishPlatformRelease({
    endpoint: baseUrl,
    bucket: "cue-release",
    prefix: "comma/pion/staging",
    platform: "win-x64",
    distDir: dist,
    versionCode: 108,
    accessKeyId: "AKIA",
    secretAccessKey: "SECRET",
  });
  assert.equal(res.skipped, false);
  const puts = requests.filter((r) => r.method === "PUT").map((r) => r.url);
  assert.equal(puts.length, 3);
  assert.equal(puts[puts.length - 1], "/cue-release/comma/pion/staging/win-x64/release.json");
  assert.ok(!puts.some((u) => u.endsWith(".raw.exe")), "must never upload .raw.exe");
  const feedObj = objects.get("/cue-release/comma/pion/staging/win-x64/release.json");
  assert.equal(feedObj.contentType, "application/json");
  assert.equal(feedObj.cacheControl, "no-cache, max-age=0");
});

test("publishPlatformRelease generates deltas against published bases via CDN first and falls back to signed R2 GET", async () => {
  objects.clear();
  requests.length = 0;
  // Deterministic incompressible payload so gzip doesn't collapse the full archive smaller than the delta header.
  const shared = Buffer.allocUnsafe(24576);
  let x = 42;
  for (let i = 0; i < shared.length; i++) {
    x = (Math.imul(x, 1664525) + 1013904223) >>> 0;
    shared[i] = (x >>> 24) & 0xff;
  }
  const bin106 = Buffer.concat([Buffer.from("BIN-V106-"), shared]);
  const bin107 = Buffer.concat([Buffer.from("BIN-V107-"), shared]);
  const tar106 = makeTar([{ name: "comma-desktop-staging/comma_desktop", data: bin106 }]);
  const tar107 = makeTar([{ name: "comma-desktop-staging/comma_desktop", data: bin107 }]);
  const gz106 = gzipSync(tar106);
  const gz107 = gzipSync(tar107);

  // Publish v106 feed and archive on the R2 mock path; intentionally leave CDN path 404 to test R2 fallback.
  objects.set("/cue-release/comma/pion/staging/linux-x64/release.json", {
    body: Buffer.from(JSON.stringify({ version: "0.1.106", versionCode: 106, file: "comma-desktop-staging-106-x64-linux.tar.gz" })),
    contentType: "application/json",
  });
  objects.set("/cue-release/comma/pion/staging/linux-x64/comma-desktop-staging-106-x64-linux.tar.gz", {
    body: gz106,
    contentType: "application/gzip",
  });

  const dist = join(dir, "lin-delta");
  await mkdir(dist, { recursive: true });
  const gz107Path = join(dist, "comma-desktop-staging-107-x64-linux.tar.gz");
  const raw107Path = join(dir, "lin-107.tar");
  await writeFile(gz107Path, gz107);
  await writeFile(raw107Path, tar107);
  const feed107 = await makeFeed({ file: gz107Path, version: "0.1.107", versionCode: 107, raw: raw107Path });
  await writeFile(join(dist, "release.json"), feedText(feed107));

  const res = await publishPlatformRelease({
    endpoint: baseUrl,
    bucket: "cue-release",
    prefix: "comma/pion/staging",
    platform: "linux-x64",
    distDir: dist,
    versionCode: 107,
    accessKeyId: "AKIA",
    secretAccessKey: "SECRET",
    feedBase: `${baseUrl}/cdn-miss`,
  });
  assert.equal(res.skipped, false);
  // Verify CDN was tried first, then signed R2 GET succeeded, then delta + archive + release.json uploaded.
  const gets = requests.filter((r) => r.method === "GET").map((r) => r.url);
  assert.ok(gets.includes("/cdn-miss/comma/pion/staging/linux-x64/comma-desktop-staging-106-x64-linux.tar.gz"));
  assert.ok(gets.includes("/cue-release/comma/pion/staging/linux-x64/comma-desktop-staging-106-x64-linux.tar.gz"));
  const finalFeed = JSON.parse(objects.get("/cue-release/comma/pion/staging/linux-x64/release.json").body.toString("utf8"));
  assert.equal(finalFeed.versionCode, 107);
  assert.equal(finalFeed.deltas.length, 1);
  assert.equal(finalFeed.deltas[0].from, 106);
  assert.ok(objects.has(`/cue-release/comma/pion/staging/linux-x64/${finalFeed.deltas[0].file}`));
});

test("publishPlatformRelease skips when R2 already has a newer or equal versionCode and aborts on non-404 errors", async () => {
  objects.clear();
  requests.length = 0;
  objects.set("/cue-release/comma/pion/staging/linux-x64/release.json", {
    body: Buffer.from(JSON.stringify({ versionCode: 110 })),
    contentType: "application/json",
  });
  const dist = join(dir, "lin-old");
  await mkdir(dist, { recursive: true });
  await writeFile(join(dist, "release.json"), JSON.stringify({ versionCode: 108 }));

  const skipped = await publishPlatformRelease({
    endpoint: baseUrl,
    bucket: "cue-release",
    prefix: "comma/pion/staging",
    platform: "linux-x64",
    distDir: dist,
    versionCode: 108,
    accessKeyId: "AKIA",
    secretAccessKey: "SECRET",
  });
  assert.equal(skipped.skipped, true);
  assert.equal(requests.filter((r) => r.method === "PUT").length, 0);

  nextGetStatus = 403;
  await assert.rejects(
    () =>
      publishPlatformRelease({
        endpoint: baseUrl,
        bucket: "cue-release",
        prefix: "comma/pion/staging",
        platform: "linux-x64",
        distDir: dist,
        versionCode: 111,
        accessKeyId: "AKIA",
        secretAccessKey: "SECRET",
      }),
    /HTTP 403/,
  );

  const dmg = join(dist, "Comma-Staging-108-arm64-mac.dmg");
  await writeFile(dmg, Buffer.from("DMG-BYTES"));
  await uploadAssets({
    endpoint: baseUrl,
    bucket: "cue-release",
    prefix: "comma/pion/staging",
    platform: "mac-arm64",
    accessKeyId: "AKIA",
    secretAccessKey: "SECRET",
    files: [dmg],
  });
  assert.equal(
    objects.get("/cue-release/comma/pion/staging/mac-arm64/Comma-Staging-108-arm64-mac.dmg").contentType,
    "application/x-apple-diskimage",
  );
});
