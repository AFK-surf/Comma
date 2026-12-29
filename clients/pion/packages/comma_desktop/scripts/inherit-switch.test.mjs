import assert from "node:assert/strict";
import { execFile, spawnSync } from "node:child_process";
import { createHash, generateKeyPairSync, sign } from "node:crypto";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

import { storeObjects } from "./inherit-switch/fixture.mjs";
import { Stop, channelConfig, checkDir } from "./inherit-switch/switch.mjs";
import { keyId } from "./publish-release.mjs";

const here = dirname(fileURLToPath(import.meta.url));
const repoRoot = resolve(here, "../../../../..");
const switchScript = join(here, "inherit-switch/switch.mjs");
const workflowPath = join(repoRoot, ".github/workflows/comma-pion-macos-inherit-release.yml");
const sha1 = (b) => createHash("sha1").update(b).digest("hex").toUpperCase();
const sha256 = (b) => createHash("sha256").update(b).digest("hex");

const signing = generateKeyPairSync("ed25519").privateKey;
const PUBLIC_KEY = Buffer.from(signing.export({ format: "jwk" }).x, "base64url").toString("base64");
/** The macOS inherit feed's signed manifest of `feed` (makeInvarDir's). */
function signedManifest(feed) {
  const { versionCode: build, ...rest } = feed;
  const payload = Buffer.from(JSON.stringify({ kind: "comma-desktop-macos-arm64", channel: "staging-inherit", build, ...rest }));
  return JSON.stringify({ ...feed, signed: { key: keyId(PUBLIC_KEY), release: payload.toString("base64"), signature: sign(null, payload, signing).toString("base64") } });
}

function makeReleaseDir(root, version = "2.0.0-pion.3", channel = "staging", platform = "mac-arm64") {
  const cfg = channelConfig(channel, platform);
  const dir = mkdtempSync(join(root, "rel-"));
  const file = cfg.fileOf(version);
  const bytes = Buffer.from(`stand-in package ${version} ${channel} ${platform}\n`);
  const digest = sha256(bytes);
  const s1 = sha1(bytes);
  writeFileSync(join(dir, file), bytes);
  const entry = {
    PackageId: cfg.packageId,
    Version: version,
    Type: "Full",
    FileName: file,
    SHA1: s1,
    SHA256: digest.toUpperCase(),
    Size: bytes.length,
  };
  writeFileSync(join(dir, cfg.feed), JSON.stringify({ Assets: [entry] }));
  writeFileSync(join(dir, cfg.manifest), JSON.stringify([{ RelativeFileName: file, Type: "Full" }]));
  writeFileSync(join(dir, cfg.releases), `\uFEFF${s1} ${file} ${bytes.length}`);
  return { dir, file, bytes, digest, sha1: s1 };
}

function makeInvarDir(root, version = "2.0.0-pion.3", versionCode = 201) {
  const dir = mkdtempSync(join(root, "inv-"));
  const file = `Comma-Staging-${versionCode}-arm64-mac.zip`;
  const zipPath = join(dir, file);
  const r = spawnSync(
    "python3",
    [
      "-c",
      "import sys, zipfile; z = zipfile.ZipFile(sys.argv[1], 'w', zipfile.ZIP_STORED); z.writestr('Comma Staging.app/Contents/Info.plist', sys.argv[2]); z.writestr('Comma Staging.app/Contents/Resources/build.json', sys.argv[3]); z.close()",
      zipPath,
      `stand-in invar ${version} ${versionCode}\n`,
      JSON.stringify({ updateKeys: { active: PUBLIC_KEY } }),
    ],
    { encoding: "utf8" },
  );
  assert.equal(r.status, 0, r.stderr);
  const bytes = readFileSync(zipPath);
  const digest = sha256(bytes);
  writeFileSync(
    join(dir, "build.json"),
    JSON.stringify({ version, build: versionCode, file }, null, 2) + "\n",
  );
  // (as the feed serves it: publish-release.mjs)
  const published = `macos-arm64-${versionCode}-${file}`;
  const feed = { version, versionCode, file: published, sha256: digest, size: bytes.length };
  return { dir, file: published, bytes, digest, feed };
}

function makeFakeAws(root, storeDir) {
  const binDir = join(root, "bin");
  mkdirSync(binDir, { recursive: true });
  const shim = join(binDir, "aws");
  writeFileSync(
    shim,
    `#!${process.execPath}
import { cpSync, existsSync, mkdirSync, readdirSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { dirname, join, relative } from "node:path";

const root = process.env.FAKE_S3_DIR;
const dropKey = process.env.FAKE_AWS_DROP_KEY || "";
const failPutKey = process.env.FAKE_AWS_FAIL_PUT_KEY || "";
const tamperKey = process.env.FAKE_AWS_TAMPER_KEY || "";
const tamperOnKey = process.env.FAKE_AWS_TAMPER_ON_KEY || "";
const tamperBody = process.env.FAKE_AWS_TAMPER_BODY || "";

// Strip leading --endpoint-url <url>
const args = process.argv.slice(2);
while (args[0] === "--endpoint-url") args.splice(0, 2);

const parseS3 = (uri) => {
  const m = /^s3:\\/\\/([^/]+)\\/?(.*)$/.exec(uri);
  if (!m) throw new Error("bad s3 uri: " + uri);
  return { bucket: m[1], key: m[2].replace(/\\/+$/, "") };
};
const objPath = ({ bucket, key }) => join(root, bucket, key);
const putFile = (target, bytes) => {
  if (failPutKey && target.key === failPutKey) {
    process.stderr.write("injected PUT failure for " + target.key + "\\n");
    process.exit(1);
  }
  if (dropKey && target.key === dropKey) {
    if (tamperOnKey === target.key && tamperKey) {
      const tp = objPath({ bucket: target.bucket, key: tamperKey });
      mkdirSync(dirname(tp), { recursive: true });
      writeFileSync(tp, tamperBody);
    }
    return;
  }
  const p = objPath(target);
  mkdirSync(dirname(p), { recursive: true });
  writeFileSync(p, bytes);
  if (tamperOnKey === target.key && tamperKey) {
    const tp = objPath({ bucket: target.bucket, key: tamperKey });
    mkdirSync(dirname(tp), { recursive: true });
    writeFileSync(tp, tamperBody);
  }
};

if (args[0] === "s3" && args[1] === "cp") {
  const src = args[2];
  const dst = args[3];
  if (src.startsWith("s3://") && dst === "-") {
    const p = objPath(parseS3(src));
    if (!existsSync(p)) {
      process.stderr.write("fatal error: An error occurred (404) when calling the HeadObject operation: Not Found\\n");
      process.exit(1);
    }
    writeFileSync(1, readFileSync(p));
    process.exit(0);
  }
  if (src.startsWith("s3://")) {
    const p = objPath(parseS3(src));
    if (!existsSync(p)) {
      process.stderr.write("fatal error: An error occurred (404) when calling the HeadObject operation: Not Found\\n");
      process.exit(1);
    }
    mkdirSync(dirname(dst), { recursive: true });
    cpSync(p, dst);
    process.exit(0);
  }
  if (dst.startsWith("s3://")) {
    putFile(parseS3(dst), readFileSync(src));
    process.exit(0);
  }
}

if (args[0] === "s3" && args[1] === "rm") {
  const p = objPath(parseS3(args[2]));
  rmSync(p, { force: true });
  process.exit(0);
}

if (args[0] === "s3" && args[1] === "sync") {
  const srcDir = args[2];
  const dst = parseS3(args[3]);
  const excludes = new Set();
  for (let i = 4; i < args.length; i += 1) {
    if (args[i] === "--exclude" && args[i + 1]) excludes.add(args[++i]);
  }
  const walk = (d) => {
    for (const name of readdirSync(d)) {
      const full = join(d, name);
      if (statSync(full).isDirectory()) walk(full);
      else {
        const rel = relative(srcDir, full);
        if (excludes.has(name) || excludes.has(rel)) continue;
        putFile({ bucket: dst.bucket, key: dst.key ? dst.key + "/" + rel : rel }, readFileSync(full));
      }
    }
  };
  walk(srcDir);
  process.exit(0);
}

if (args[0] === "s3api" && args[1] === "head-object") {
  let bucket = "";
  let key = "";
  for (let i = 2; i < args.length; i += 1) {
    if (args[i] === "--bucket") bucket = args[++i];
    else if (args[i] === "--key") key = args[++i];
  }
  const p = objPath({ bucket, key });
  if (!existsSync(p)) {
    process.stderr.write("An error occurred (404) when calling the HeadObject operation: Not Found\\n");
    process.exit(254);
  }
  const st = statSync(p);
  process.stdout.write(JSON.stringify({ ContentLength: st.size }) + "\\n");
  process.exit(0);
}

if (args[0] === "s3api" && args[1] === "list-objects-v2") {
  let bucket = "";
  let prefix = "";
  for (let i = 2; i < args.length; i += 1) {
    if (args[i] === "--bucket") bucket = args[++i];
    else if (args[i] === "--prefix") prefix = args[++i];
  }
  const base = join(root, bucket);
  const out = [];
  if (existsSync(base)) {
    const walk = (d) => {
      for (const name of readdirSync(d)) {
        const full = join(d, name);
        if (statSync(full).isDirectory()) walk(full);
        else {
          const k = relative(base, full);
          if (k.startsWith(prefix)) out.push({ Key: k, Size: statSync(full).size });
        }
      }
    };
    walk(base);
  }
  process.stdout.write(JSON.stringify({ Contents: out }) + "\\n");
  process.exit(0);
}

process.stderr.write("fake-aws unsupported: " + JSON.stringify(args) + "\\n");
process.exit(2);
`,
  );
  chmodSync(shim, 0o755);
  return { binDir, storeDir };
}

function seedFakeBucket(storeDir, bucket, channel = "staging", platform = "mac-arm64") {
  for (const [key, bytes] of storeObjects(channel, platform)) {
    const p = join(storeDir, bucket, key);
    mkdirSync(dirname(p), { recursive: true });
    writeFileSync(p, bytes);
  }
}

function snapshotFakeBucket(storeDir, bucket) {
  const base = join(storeDir, bucket);
  const out = {};
  const walk = (d, prefix = "") => {
    for (const name of readdirSync(d).sort()) {
      const full = join(d, name);
      const rel = prefix ? `${prefix}/${name}` : name;
      if (statSync(full).isDirectory()) walk(full, rel);
      else out[rel] = sha256(readFileSync(full));
    }
  };
  if (existsSync(base)) walk(base);
  return out;
}

function execSwitch(argv, { binDir, storeDir, bucket, extraEnv = {} }) {
  return new Promise((done) => {
    execFile(
      process.execPath,
      [switchScript, ...argv],
      {
        env: {
          ...process.env,
          PATH: `${binDir}:${process.env.PATH}`,
          FAKE_S3_DIR: storeDir,
          INHERIT_S3_ENDPOINT: "http://127.0.0.1:9",
          INHERIT_S3_BUCKET: bucket,
          AWS_ACCESS_KEY_ID: "fake",
          AWS_SECRET_ACCESS_KEY: "fake",
          AWS_DEFAULT_REGION: "us-east-1",
          ...extraEnv,
        },
        maxBuffer: 16 * 1024 * 1024,
      },
      (err, stdout, stderr) => done({ status: err ? err.code : 0, stdout, stderr }),
    );
  });
}

async function runSwitchWithFakeAws(
  root,
  { dropKey = "", failPutKey = "", tamperKey = "", tamperOnKey = "", tamperBody = "", onPublicGet = null, feeds = (manifest) => ({ "latest-macos-arm64.json": manifest, "release.json": manifest }) } = {},
) {
  const storeDir = mkdtempSync(join(root, "fake-s3-"));
  const bucket = "fake-bucket";
  seedFakeBucket(storeDir, bucket, "staging", "mac-arm64");
  const { binDir } = makeFakeAws(root, storeDir);
  const rel = makeReleaseDir(root, "2.0.0-pion.3", "staging", "mac-arm64");
  const inv = makeInvarDir(root);
  // Pre-seed the Invar release (`feeds`: its manifests by name) so publish-release.mjs finds it out already, and exercise
  // release-storage.mjs + fake-aws fault injection on the Electron staging metadata writes.
  const macCfg = channelConfig("staging", "mac-arm64");
  mkdirSync(join(storeDir, bucket, macCfg.inheritPrefix), { recursive: true });
  for (const [name, text] of Object.entries(feeds(signedManifest(inv.feed)))) writeFileSync(join(storeDir, bucket, macCfg.inheritPrefix, name), text);
  writeFileSync(join(storeDir, bucket, macCfg.inheritPrefix, inv.file), inv.bytes);

  const server = createServer((req, res) => {
    const key = decodeURIComponent(req.url.slice(1));
    const p = join(storeDir, bucket, key);
    if (req.method === "GET" && onPublicGet) {
      const custom = onPublicGet({ key, storeDir, bucket, path: p });
      if (custom !== undefined) {
        res.writeHead(custom === null ? 404 : 200, { "content-type": "application/octet-stream" });
        res.end(custom ?? undefined);
        return;
      }
    }
    if (req.method === "GET" && existsSync(p)) {
      res.writeHead(200, { "content-type": "application/octet-stream" });
      res.end(readFileSync(p));
      return;
    }
    res.writeHead(404);
    res.end();
  });
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
  const publicBase = `http://127.0.0.1:${server.address().port}`;

  try {
    const result = await execSwitch(
      [
        "publish",
        "--channel",
        "staging",
        "--platform",
        "mac-arm64",
        "--dir",
        rel.dir,
        "--version",
        "2.0.0-pion.3",
        "--sha256",
        rel.digest,
        "--invar-dir",
        inv.dir,
        "--invar-sha256",
        inv.digest,
        "--run",
        "301",
        "--public-base",
        publicBase,
        "--wait-s",
        "10",
      ],
      {
        binDir,
        storeDir,
        bucket,
        extraEnv: {
          // (no pion-release: a run that would publish the Invar feed fails there)
          PION_RELEASE: join(root, "no-pion-release"),
          PION_RELEASE_ED25519_SEED: "seed",
          COMMA_UPDATE_PUBLIC_KEY: PUBLIC_KEY,
          FAKE_AWS_DROP_KEY: dropKey,
          FAKE_AWS_FAIL_PUT_KEY: failPutKey,
          FAKE_AWS_TAMPER_KEY: tamperKey,
          FAKE_AWS_TAMPER_ON_KEY: tamperOnKey,
          FAKE_AWS_TAMPER_BODY: tamperBody,
        },
      },
    );
    return { result, storeDir, bucket };
  } finally {
    server.close();
  }
}

/** Minimal recursive-descent evaluator for GitHub Actions boolean expressions (&&, ||, !, ==, !=, (), '', inputs.*). */
function evalGithubExpr(expr, ctx) {
  const tokens = [];
  let i = 0;
  while (i < expr.length) {
    if (/\s/.test(expr[i])) {
      i += 1;
      continue;
    }
    if (expr.startsWith("&&", i) || expr.startsWith("||", i) || expr.startsWith("==", i) || expr.startsWith("!=", i)) {
      tokens.push({ type: "op", value: expr.slice(i, i + 2) });
      i += 2;
      continue;
    }
    if (expr[i] === "(" || expr[i] === ")" || expr[i] === "!") {
      tokens.push({ type: expr[i], value: expr[i] });
      i += 1;
      continue;
    }
    if (expr[i] === "'") {
      i += 1;
      let str = "";
      while (i < expr.length) {
        if (expr[i] === "'" && expr[i + 1] === "'") {
          str += "'";
          i += 2;
        } else if (expr[i] === "'") {
          i += 1;
          break;
        } else {
          str += expr[i++];
        }
      }
      tokens.push({ type: "str", value: str });
      continue;
    }
    const m = /^[A-Za-z_][A-Za-z0-9_.-]*/.exec(expr.slice(i));
    if (!m) throw new Error(`unexpected token in expression at ${i}: ${expr.slice(i)}`);
    tokens.push({ type: "ident", value: m[0] });
    i += m[0].length;
  }
  let pos = 0;
  const peek = () => tokens[pos];
  const consume = () => tokens[pos++];
  const parseOr = () => {
    let left = parseAnd();
    while (peek()?.type === "op" && peek().value === "||") {
      consume();
      const right = parseAnd();
      left = Boolean(left) || Boolean(right);
    }
    return left;
  };
  const parseAnd = () => {
    let left = parseEq();
    while (peek()?.type === "op" && peek().value === "&&") {
      consume();
      const right = parseEq();
      left = Boolean(left) && Boolean(right);
    }
    return left;
  };
  const parseEq = () => {
    let left = parseUnary();
    while (peek()?.type === "op" && (peek().value === "==" || peek().value === "!=")) {
      const op = consume().value;
      const right = parseUnary();
      const eq = String(left) === String(right);
      left = op === "==" ? eq : !eq;
    }
    return left;
  };
  const parseUnary = () => {
    if (peek()?.type === "!") {
      consume();
      return !Boolean(parseUnary());
    }
    return parsePrimary();
  };
  const parsePrimary = () => {
    const t = consume();
    if (!t) throw new Error("unexpected end of expression");
    if (t.type === "(") {
      const v = parseOr();
      if (consume()?.type !== ")") throw new Error("missing closing paren");
      return v;
    }
    if (t.type === "str") return t.value;
    if (t.type === "ident") {
      if (t.value === "true") return true;
      if (t.value === "false") return false;
      let cur = ctx;
      for (const part of t.value.split(".")) cur = cur?.[part];
      return cur ?? "";
    }
    throw new Error(`unexpected token: ${JSON.stringify(t)}`);
  };
  const out = Boolean(parseOr());
  if (pos !== tokens.length) throw new Error(`trailing tokens in expression: ${JSON.stringify(tokens.slice(pos))}`);
  return out;
}

test("checkDir rejects empty assets manifest, missing expected Full, and invalid RELEASES lines", () => {
  const root = mkdtempSync(join(tmpdir(), "inherit-checkdir-"));
  try {
    const cfg = channelConfig("staging", "mac-arm64");
    const ok = makeReleaseDir(root);
    assert.equal(checkDir(ok.dir, "2.0.0-pion.3", ok.digest, "staging", "mac-arm64"), ok.bytes.length);

    // Empty assets array
    const emptyAssets = makeReleaseDir(root);
    writeFileSync(join(emptyAssets.dir, cfg.manifest), "[]\n");
    assert.throws(
      () => checkDir(emptyAssets.dir, "2.0.0-pion.3", emptyAssets.digest, "staging", "mac-arm64"),
      (e) => e instanceof Stop && /non-empty array/.test(e.message),
    );

    // Assets array without expected Full entry
    const deltaOnlyAssets = makeReleaseDir(root);
    writeFileSync(
      join(deltaOnlyAssets.dir, cfg.manifest),
      JSON.stringify([{ RelativeFileName: deltaOnlyAssets.file, Type: "Delta" }]),
    );
    assert.throws(
      () => checkDir(deltaOnlyAssets.dir, "2.0.0-pion.3", deltaOnlyAssets.digest, "staging", "mac-arm64"),
      (e) => e instanceof Stop && /does not list .* as its one Full/.test(e.message),
    );

    // Missing RELEASES file
    const missingRel = makeReleaseDir(root);
    rmSync(join(missingRel.dir, cfg.releases));
    assert.throws(
      () => checkDir(missingRel.dir, "2.0.0-pion.3", missingRel.digest, "staging", "mac-arm64"),
      (e) => e instanceof Stop && /holds no RELEASES-staging/.test(e.message),
    );

    // Empty RELEASES file
    const emptyRel = makeReleaseDir(root);
    writeFileSync(join(emptyRel.dir, cfg.releases), "\uFEFF\n");
    assert.throws(
      () => checkDir(emptyRel.dir, "2.0.0-pion.3", emptyRel.digest, "staging", "mac-arm64"),
      (e) => e instanceof Stop && /RELEASES-staging is empty/.test(e.message),
    );

    // Malformed RELEASES line
    const badRel = makeReleaseDir(root);
    writeFileSync(join(badRel.dir, cfg.releases), "not-a-sha1 broken-line\n");
    assert.throws(
      () => checkDir(badRel.dir, "2.0.0-pion.3", badRel.digest, "staging", "mac-arm64"),
      (e) => e instanceof Stop && /invalid line/.test(e.message),
    );

    // Wrong SHA-1 in RELEASES line
    const wrongSha1 = makeReleaseDir(root);
    writeFileSync(join(wrongSha1.dir, cfg.releases), `${"0".repeat(40)} ${wrongSha1.file} ${wrongSha1.bytes.length}\n`);
    assert.throws(
      () => checkDir(wrongSha1.dir, "2.0.0-pion.3", wrongSha1.digest, "staging", "mac-arm64"),
      (e) => e instanceof Stop && /does not match its SHA-1 and size/.test(e.message),
    );

    // RELEASES listing only another file
    const otherFileRel = makeReleaseDir(root);
    writeFileSync(join(otherFileRel.dir, cfg.releases), `${otherFileRel.sha1} other-full.nupkg ${otherFileRel.bytes.length}\n`);
    assert.throws(
      () => checkDir(otherFileRel.dir, "2.0.0-pion.3", otherFileRel.digest, "staging", "mac-arm64"),
      (e) => e instanceof Stop && /does not list/.test(e.message),
    );
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("macOS: release.json and the zip alone never let a rerun through: the signed manifest must be there and verify", async () => {
  const root = mkdtempSync(join(tmpdir(), "inherit-switch-test-"));
  const macCfg = channelConfig("staging", "mac-arm64");
  const forged = (manifest) => {
    const m = JSON.parse(manifest);
    const signature = Buffer.from(m.signed.signature, "base64");
    signature[0] ^= 1;
    return JSON.stringify({ ...m, signed: { ...m.signed, signature: signature.toString("base64") } });
  };
  const outer = (manifest) => JSON.stringify({ ...JSON.parse(manifest), versionCode: 200 });
  try {
    for (const [feeds, why] of [
      [(m) => ({ "release.json": m }), /pion-release failed/],
      [(m) => ({ "release.json": m, "latest-macos-arm64.json": forged(m) }), /not signed by this feed's key/],
      [(m) => ({ "release.json": m, "latest-macos-arm64.json": outer(m) }), /another release than the one it has signed/],
    ]) {
      const { result, storeDir, bucket } = await runSwitchWithFakeAws(root, { feeds });
      assert.notEqual(result.status, 0, "the run fails");
      assert.match(result.stderr, why);
      const before = Object.fromEntries(storeObjects("staging", "mac-arm64"));
      for (const n of macCfg.replaced) {
        const key = `${macCfg.oldPrefix}/${n}`;
        assert.ok(readFileSync(join(storeDir, bucket, key)).equals(Buffer.from(before[key])), `${n} of the Electron feed as it was`);
      }
    }
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("publish detects dropped assets.staging.json upload via post-write read-back, restores before, and clears active.json", async () => {
  const root = mkdtempSync(join(tmpdir(), "inherit-drop-assets-"));
  try {
    const cfg = channelConfig("staging", "mac-arm64");
    const expectedBefore = new Map(storeObjects("staging", "mac-arm64"));
    const { result, storeDir, bucket } = await runSwitchWithFakeAws(root, {
      dropKey: `${cfg.oldPrefix}/${cfg.manifest}`,
    });
    assert.equal(result.status, 2, `expected exit 2, got ${result.status}: ${result.stderr}`);
    assert.match(result.stderr, /assets\.staging\.json did not read back as written/);
    for (const n of cfg.replaced) {
      const actual = readFileSync(join(storeDir, bucket, `${cfg.oldPrefix}/${n}`));
      assert.ok(actual.equals(expectedBefore.get(`${cfg.oldPrefix}/${n}`)), `${n} restored`);
    }
    assert.equal(existsSync(join(storeDir, bucket, `${cfg.opsPrefix}/active.json`)), false, "active.json cleared");
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("publish detects dropped RELEASES-staging upload via post-write read-back, restores before, and clears active.json", async () => {
  const root = mkdtempSync(join(tmpdir(), "inherit-drop-releases-"));
  try {
    const cfg = channelConfig("staging", "mac-arm64");
    const expectedBefore = new Map(storeObjects("staging", "mac-arm64"));
    const { result, storeDir, bucket } = await runSwitchWithFakeAws(root, {
      dropKey: `${cfg.oldPrefix}/${cfg.releases}`,
    });
    assert.equal(result.status, 2, `expected exit 2, got ${result.status}: ${result.stderr}`);
    assert.match(result.stderr, /RELEASES-staging did not read back as written/);
    for (const n of cfg.replaced) {
      const actual = readFileSync(join(storeDir, bucket, `${cfg.oldPrefix}/${n}`));
      assert.ok(actual.equals(expectedBefore.get(`${cfg.oldPrefix}/${n}`)), `${n} restored`);
    }
    assert.equal(existsSync(join(storeDir, bucket, `${cfg.opsPrefix}/active.json`)), false, "active.json cleared");
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("publish refuses automatic restore and preserves unknown third-party bytes when read-back fails", async () => {
  const root = mkdtempSync(join(tmpdir(), "inherit-foreign-restore-"));
  try {
    const cfg = channelConfig("staging", "mac-arm64");
    const thirdParty = '[{"RelativeFileName":"unknown.nupkg","Type":"Full"}]\n';
    const { result, storeDir, bucket } = await runSwitchWithFakeAws(root, {
      dropKey: `${cfg.oldPrefix}/${cfg.feed}`,
      tamperOnKey: `${cfg.oldPrefix}/${cfg.feed}`,
      tamperKey: `${cfg.oldPrefix}/${cfg.manifest}`,
      tamperBody: thirdParty,
    });
    assert.equal(result.status, 2, `expected exit 2, got ${result.status}: ${result.stderr}`);
    assert.match(result.stderr, /refusing automatic restore/);
    assert.equal(readFileSync(join(storeDir, bucket, `${cfg.oldPrefix}/${cfg.manifest}`), "utf8"), thirdParty);
    const active = JSON.parse(readFileSync(join(storeDir, bucket, `${cfg.opsPrefix}/active.json`), "utf8"));
    assert.equal(active.run, "301");
    assert.equal(active.state, "switching");
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("publish refuses automatic restore when active.json.run changed to another run before verifyPublic fails", async () => {
  const root = mkdtempSync(join(tmpdir(), "inherit-active-changed-"));
  try {
    const cfg = channelConfig("staging", "mac-arm64");
    const expectedBefore = new Map(storeObjects("staging", "mac-arm64"));
    const otherActive = JSON.stringify({
      run: "998",
      version: "2.0.0-pion.9",
      sha256: "b".repeat(64),
      size: 99,
      state: "active",
    });
    const { result, storeDir, bucket } = await runSwitchWithFakeAws(root, {
      onPublicGet({ key, storeDir: dir, bucket: b }) {
        if (key.endsWith(".nupkg")) {
          writeFileSync(join(dir, b, `${cfg.opsPrefix}/active.json`), otherActive);
          return Buffer.from("corrupted public nupkg\n");
        }
        return undefined;
      },
    });
    assert.equal(result.status, 2, `expected exit 2, got ${result.status}: ${result.stderr}`);
    assert.match(result.stderr, /refusing automatic restore.*run 998/);
    // Live files must remain published (not rolled back over run 998) and active.json must stay 998.
    const liveFeed = readFileSync(join(storeDir, bucket, `${cfg.oldPrefix}/${cfg.feed}`));
    assert.equal(liveFeed.equals(expectedBefore.get(`${cfg.oldPrefix}/${cfg.feed}`)), false, "live feed not overwritten back to before");
    const active = JSON.parse(readFileSync(join(storeDir, bucket, `${cfg.opsPrefix}/active.json`), "utf8"));
    assert.equal(active.run, "998");
    assert.equal(active.state, "active");
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("Windows staging and prod write target.json before before/* so a failed target.json PUT cannot leave a targetless withdrawable run", async () => {
  for (const channel of ["staging", "prod"]) {
    const root = mkdtempSync(join(tmpdir(), `inherit-win-target-order-${channel}-`));
    const storeDir = mkdtempSync(join(root, "fake-s3-"));
    const bucket = `fake-win-${channel}`;
    const cfg = channelConfig(channel, "win-x64");
    seedFakeBucket(storeDir, bucket, channel, "win-x64");
    const { binDir } = makeFakeAws(root, storeDir);
    const beforeSnap = snapshotFakeBucket(storeDir, bucket);
    const expectedBefore = new Map(storeObjects(channel, "win-x64"));

    const server = createServer((req, res) => {
      const key = decodeURIComponent(req.url.slice(1));
      const p = join(storeDir, bucket, key);
      if (req.method === "GET" && existsSync(p)) {
        res.writeHead(200, { "content-type": "application/octet-stream" });
        res.end(readFileSync(p));
        return;
      }
      res.writeHead(404);
      res.end();
    });
    await new Promise((r) => server.listen(0, "127.0.0.1", r));
    const publicBase = `http://127.0.0.1:${server.address().port}`;

    try {
      // 1. Run 301 fails while writing target.json -> must leave zero before/* and Electron untouched.
      const rel301 = makeReleaseDir(root, "2.0.0-pion.3", channel, "win-x64");
      const fail301 = await execSwitch(
        [
          "publish",
          "--channel",
          channel,
          "--platform",
          "win-x64",
          "--dir",
          rel301.dir,
          "--version",
          "2.0.0-pion.3",
          "--sha256",
          rel301.digest,
          "--run",
          "301",
          "--public-base",
          publicBase,
          "--wait-s",
          "10",
        ],
        {
          binDir,
          storeDir,
          bucket,
          extraEnv: { FAKE_AWS_FAIL_PUT_KEY: `${cfg.opsPrefix}/301/target.json` },
        },
      );
      assert.notEqual(fail301.status, 0, `${channel}: run 301 must fail when target.json PUT fails`);
      assert.equal(existsSync(join(storeDir, bucket, `${cfg.opsPrefix}/301/target.json`)), false, `${channel}: no target.json`);
      assert.equal(existsSync(join(storeDir, bucket, `${cfg.opsPrefix}/301/before`)), false, `${channel}: zero before/* left behind`);
      assert.deepEqual(snapshotFakeBucket(storeDir, bucket), beforeSnap, `${channel}: bucket untouched after failed target.json`);

      // 2. Run 302 publishes 2.0.0-pion.4 cleanly.
      const rel302 = makeReleaseDir(root, "2.0.0-pion.4", channel, "win-x64");
      const ok302 = await execSwitch(
        [
          "publish",
          "--channel",
          channel,
          "--platform",
          "win-x64",
          "--dir",
          rel302.dir,
          "--version",
          "2.0.0-pion.4",
          "--sha256",
          rel302.digest,
          "--run",
          "302",
          "--public-base",
          publicBase,
          "--wait-s",
          "10",
        ],
        { binDir, storeDir, bucket },
      );
      assert.equal(ok302.status, 0, `${channel}: run 302 publish failed: ${ok302.stderr}`);
      const after302Snap = snapshotFakeBucket(storeDir, bucket);

      // 3. Stale withdraw of failed run 301 must exit 2 with zero writes and leave 302 intact.
      const badWithdraw301 = await execSwitch(
        ["withdraw", "--channel", channel, "--platform", "win-x64", "--run", "301"],
        { binDir, storeDir, bucket },
      );
      assert.equal(badWithdraw301.status, 2, `${channel}: withdraw 301 must exit 2, got ${badWithdraw301.status}: ${badWithdraw301.stderr}`);
      assert.match(badWithdraw301.stderr, /kept no/);
      assert.deepEqual(snapshotFakeBucket(storeDir, bucket), after302Snap, `${channel}: withdraw 301 wrote nothing and kept 302 intact`);

      // 4. Withdrawing run 302 restores the original Electron files byte-for-byte.
      const okWithdraw302 = await execSwitch(
        ["withdraw", "--channel", channel, "--platform", "win-x64", "--run", "302"],
        { binDir, storeDir, bucket },
      );
      assert.equal(okWithdraw302.status, 0, `${channel}: withdraw 302 failed: ${okWithdraw302.stderr}`);
      for (const n of cfg.replaced) {
        const actual = readFileSync(join(storeDir, bucket, `${cfg.oldPrefix}/${n}`));
        assert.ok(actual.equals(expectedBefore.get(`${cfg.oldPrefix}/${n}`)), `${channel}: ${n} restored to original Electron`);
      }
    } finally {
      server.close();
      rmSync(root, { recursive: true, force: true });
    }
  }
});

test("comma-pion-macos-inherit-release.yml binds confirm to withdraw_run on withdraw and version on publish/inherit-publish", () => {
  const parsed = spawnSync(
    "python3",
    [
      "-c",
      `import json, subprocess, sys
path = sys.argv[1]
try:
    import yaml
    doc = yaml.safe_load(open(path))
except ImportError:
    raw = subprocess.check_output(["ruby", "-ryaml", "-rjson", "-e", "puts JSON.generate(YAML.load_file(ARGV[0]))", path], text=True)
    doc = json.loads(raw)
on = doc.get(True, doc.get("on", doc.get("true")))
inputs = on["workflow_dispatch"]["inputs"]
check_steps = doc["jobs"]["check"]["steps"]
inputs_step = next(s for s in check_steps if s.get("name") == "Inputs")
print(json.dumps({
  "version_required": inputs["version"].get("required"),
  "inputs_run": inputs_step["run"],
  "release_if": doc["jobs"]["release"]["if"],
}))`,
      workflowPath,
    ],
    { encoding: "utf8" },
  );
  assert.equal(parsed.status, 0, parsed.stderr);
  const wf = JSON.parse(parsed.stdout);
  assert.equal(wf.version_required, false, "version must not be required for withdraw");

  const hex = "a".repeat(64);
  const evalInputs = (env) =>
    spawnSync("bash", ["-c", wf.inputs_run], {
      env: {
        PATH: process.env.PATH,
        ACTION: "",
        VERSION: "",
        SHA: "",
        INVAR_SHA: "",
        RUN: "",
        WITHDRAW_RUN: "",
        LIVE: "false",
        CONFIRM: "",
        ...env,
      },
      encoding: "utf8",
    });

  // 9-case truth table evaluated against both the workflow's release.if boolean expression and the check Inputs shell gate.
  const matrix = [
    {
      name: "withdraw live confirm==withdraw_run",
      inputs: { live: true, action: "withdraw", version: "", withdraw_run: "123456", confirm: "123456" },
      env: { ACTION: "withdraw", WITHDRAW_RUN: "123456", LIVE: "true", CONFIRM: "123456" },
      expectRelease: true,
      expectCheck: 0,
    },
    {
      name: "withdraw live arbitrary confirm==version rejected",
      inputs: { live: true, action: "withdraw", version: "anything", withdraw_run: "123456", confirm: "anything" },
      env: { ACTION: "withdraw", VERSION: "anything", WITHDRAW_RUN: "123456", LIVE: "true", CONFIRM: "anything" },
      expectRelease: false,
      expectCheck: 1,
    },
    {
      name: "withdraw live empty confirm rejected",
      inputs: { live: true, action: "withdraw", version: "", withdraw_run: "123456", confirm: "" },
      env: { ACTION: "withdraw", WITHDRAW_RUN: "123456", LIVE: "true", CONFIRM: "" },
      expectRelease: false,
      expectCheck: 1,
    },
    {
      name: "withdraw live empty confirm and empty withdraw_run rejected",
      inputs: { live: true, action: "withdraw", version: "", withdraw_run: "", confirm: "" },
      env: { ACTION: "withdraw", WITHDRAW_RUN: "", LIVE: "true", CONFIRM: "" },
      expectRelease: false,
      expectCheck: 1,
    },
    {
      name: "withdraw dry-run skips release and passes check without version",
      inputs: { live: false, action: "withdraw", version: "", withdraw_run: "123456", confirm: "123456" },
      env: { ACTION: "withdraw", WITHDRAW_RUN: "123456", LIVE: "false", CONFIRM: "" },
      expectRelease: false,
      expectCheck: 0,
    },
    {
      name: "publish live confirm==version allowed",
      inputs: { live: true, action: "publish", version: "2.0.0-pion.3", withdraw_run: "", confirm: "2.0.0-pion.3" },
      env: { ACTION: "publish", VERSION: "2.0.0-pion.3", SHA: hex, INVAR_SHA: hex, RUN: "99", LIVE: "true", CONFIRM: "2.0.0-pion.3" },
      expectRelease: true,
      expectCheck: 0,
    },
    {
      name: "publish live confirm!=version rejected",
      inputs: { live: true, action: "publish", version: "2.0.0-pion.3", withdraw_run: "99", confirm: "99" },
      env: { ACTION: "publish", VERSION: "2.0.0-pion.3", SHA: hex, INVAR_SHA: hex, RUN: "99", LIVE: "true", CONFIRM: "99" },
      expectRelease: false,
      expectCheck: 1,
    },
    {
      name: "inherit-publish live confirm==version allowed",
      inputs: { live: true, action: "inherit-publish", version: "2.0.0-pion.4", withdraw_run: "", confirm: "2.0.0-pion.4" },
      env: { ACTION: "inherit-publish", VERSION: "2.0.0-pion.4", INVAR_SHA: hex, RUN: "99", LIVE: "true", CONFIRM: "2.0.0-pion.4" },
      expectRelease: true,
      expectCheck: 0,
    },
    {
      name: "inherit-publish live empty confirm rejected",
      inputs: { live: true, action: "inherit-publish", version: "2.0.0-pion.4", withdraw_run: "", confirm: "" },
      env: { ACTION: "inherit-publish", VERSION: "2.0.0-pion.4", INVAR_SHA: hex, RUN: "99", LIVE: "true", CONFIRM: "" },
      expectRelease: false,
      expectCheck: 1,
    },
  ];

  for (const row of matrix) {
    assert.equal(
      evalGithubExpr(wf.release_if, { inputs: row.inputs }),
      row.expectRelease,
      `release.if mismatch for ${row.name}`,
    );
    assert.equal(evalInputs(row.env).status, row.expectCheck, `check Inputs mismatch for ${row.name}`);
  }
  // Also confirm non-numeric withdraw_run is rejected by the check shell gate.
  assert.equal(evalInputs({ ACTION: "withdraw", WITHDRAW_RUN: "abc", LIVE: "true", CONFIRM: "abc" }).status, 1);
});

test("comma-pion-macos-inherit-release gates on macOS arm64 (and optional Pion CI of this commit), not unrelated Windows failure", () => {
  const parsed = spawnSync(
    "python3",
    [
      "-c",
      `import json, subprocess, sys
path = sys.argv[1]
try:
    import yaml
    doc = yaml.safe_load(open(path))
except ImportError:
    raw = subprocess.check_output(["ruby", "-ryaml", "-rjson", "-e", "puts JSON.generate(YAML.load_file(ARGV[0]))", path], text=True)
    doc = json.loads(raw)
steps = doc["jobs"]["check"]["steps"]
step = next(s for s in steps if s.get("name") == "Take the package artifact of the main run and check its SHA-256")
print(json.dumps({"run": step["run"]}))`,
      workflowPath,
    ],
    { encoding: "utf8" },
  );
  assert.equal(parsed.status, 0, parsed.stderr);
  const { run: stepRun } = JSON.parse(parsed.stdout);

  const root = mkdtempSync(join(tmpdir(), "inherit-wf-gate-"));
  try {
    const bin = join(root, "bin");
    mkdirSync(bin);
    const work = join(root, "work");
    mkdirSync(work);

    const nupkgName = "surf.comma.desktop.staging-2.0.0-pion.42-staging-full.nupkg";
    const invarName = "Comma-Staging-142-arm64-mac.zip";
    const nupkgBytes = Buffer.from("nupkg-bytes");
    const invarBytes = Buffer.from("invar-bytes");
    const nupkgSha = sha256(nupkgBytes);
    const invarSha = sha256(invarBytes);
    const sums = `${nupkgSha}  release/${nupkgName}\n${invarSha}  invar/${invarName}\n`;

    // Stub `gh` to serve synthetic run metadata and populate `artifact/` on `gh run download`.
    const ghStub = join(bin, "gh");
    writeFileSync(
      ghStub,
      `#!${process.execPath}
import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
const args = process.argv.slice(2);
if (args[0] === "api") {
  console.log("777");
} else if (args[0] === "run" && args[1] === "view") {
  console.log(process.env.FAKE_RUN_META);
} else if (args[0] === "run" && args[1] === "download") {
  const d = args[args.indexOf("-D") + 1];
  mkdirSync(join(d, "release"), { recursive: true });
  mkdirSync(join(d, "invar"), { recursive: true });
  writeFileSync(join(d, "release", ${JSON.stringify(nupkgName)}), ${JSON.stringify(nupkgBytes.toString())});
  writeFileSync(join(d, "invar", ${JSON.stringify(invarName)}), ${JSON.stringify(invarBytes.toString())});
  writeFileSync(join(d, "invar", "build.json"), JSON.stringify({ file: ${JSON.stringify(invarName)} }));
  writeFileSync(join(d, "SHA256SUMS"), ${JSON.stringify(sums)});
} else {
  process.exit(2);
}
`,
    );
    chmodSync(ghStub, 0o755);

    const runCase = (meta, action = "publish") => {
      const caseDir = mkdtempSync(join(work, "case-"));
      const summary = join(caseDir, "summary.md");
      writeFileSync(summary, "");
      return spawnSync("bash", ["-c", stepRun], {
        cwd: caseDir,
        env: {
          PATH: `${bin}:${process.env.PATH}`,
          GITHUB_REPOSITORY: "AFK-surf/Cue",
          GITHUB_STEP_SUMMARY: summary,
          ARTIFACT: "comma-pion-staging-mac-arm64-inherit",
          ACTION: action,
          RUN: "999",
          VERSION: "2.0.0-pion.42",
          SHA: nupkgSha,
          INVAR_SHA: invarSha,
          FAKE_RUN_META: JSON.stringify(meta),
        },
        encoding: "utf8",
      });
    };

    const base = { workflowDatabaseId: 777, headBranch: "main", headSha: "deadbeef", event: "push" };

    // 1. push run: Windows failed, but macOS arm64 + Pion CI of this commit succeeded -> ALLOWED (publish & inherit-publish).
    for (const action of ["publish", "inherit-publish"]) {
      assert.equal(
        runCase(
          {
            ...base,
            conclusion: "failure",
            jobs: [
              { name: "Pion CI of this commit", status: "completed", conclusion: "success" },
              { name: "Windows x86_64", status: "completed", conclusion: "failure" },
              { name: "macOS arm64", status: "completed", conclusion: "success" },
            ],
          },
          action,
        ).status,
        0,
      );
    }

    // 2. workflow_dispatch run: Pion CI of this commit is completed/skipped, macOS arm64 succeeded -> ALLOWED (publish & inherit-publish).
    for (const action of ["publish", "inherit-publish"]) {
      assert.equal(
        runCase(
          {
            ...base,
            event: "workflow_dispatch",
            conclusion: "failure",
            jobs: [
              { name: "Pion CI of this commit", status: "completed", conclusion: "skipped" },
              { name: "Windows x86_64", status: "completed", conclusion: "failure" },
              { name: "macOS arm64", status: "completed", conclusion: "success" },
            ],
          },
          action,
        ).status,
        0,
      );
    }

    // 3. push run with Pion CI of this commit skipped -> REJECTED.
    assert.notEqual(
      runCase({
        ...base,
        conclusion: "success",
        jobs: [
          { name: "Pion CI of this commit", status: "completed", conclusion: "skipped" },
          { name: "macOS arm64", status: "completed", conclusion: "success" },
        ],
      }).status,
      0,
    );

    // 4. workflow_dispatch with Pion CI of this commit failed -> REJECTED.
    assert.notEqual(
      runCase({
        ...base,
        event: "workflow_dispatch",
        conclusion: "failure",
        jobs: [
          { name: "Pion CI of this commit", status: "completed", conclusion: "failure" },
          { name: "macOS arm64", status: "completed", conclusion: "success" },
        ],
      }).status,
      0,
    );

    // 5. macOS arm64 skipped -> REJECTED.
    assert.notEqual(
      runCase({
        ...base,
        event: "workflow_dispatch",
        conclusion: "success",
        jobs: [
          { name: "Pion CI of this commit", status: "completed", conclusion: "skipped" },
          { name: "macOS arm64", status: "completed", conclusion: "skipped" },
        ],
      }).status,
      0,
    );

    // 6. macOS arm64 failed -> REJECTED.
    assert.notEqual(
      runCase({
        ...base,
        conclusion: "failure",
        jobs: [
          { name: "Pion CI of this commit", status: "completed", conclusion: "success" },
          { name: "macOS arm64", status: "completed", conclusion: "failure" },
        ],
      }).status,
      0,
    );

    // 7. macOS arm64 still in_progress -> REJECTED.
    assert.notEqual(
      runCase({
        ...base,
        conclusion: null,
        jobs: [
          { name: "Pion CI of this commit", status: "completed", conclusion: "success" },
          { name: "macOS arm64", status: "in_progress", conclusion: null },
        ],
      }).status,
      0,
    );

    // 8. macOS arm64 absent -> REJECTED.
    assert.notEqual(
      runCase({
        ...base,
        conclusion: "success",
        jobs: [{ name: "Pion CI of this commit", status: "completed", conclusion: "success" }],
      }).status,
      0,
    );

    // 9. Unsupported event (e.g. pull_request) -> REJECTED.
    assert.notEqual(
      runCase({
        ...base,
        event: "pull_request",
        conclusion: "success",
        jobs: [
          { name: "Pion CI of this commit", status: "completed", conclusion: "success" },
          { name: "macOS arm64", status: "completed", conclusion: "success" },
        ],
      }).status,
      0,
    );
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});
