#!/usr/bin/env node
// Publishes one platform's release to its signed feed on R2 with AFK-surf/pion-native's `pion-release`, which signs the
// manifest, uploads the archive and writes `latest-<os>-<arch>.json` last. What is here is only what that program leaves
// to its caller: which release is live (no manifest there: the first one, `--initial`), a rerun of a release already
// out, and `release.json`, the name builds before the signed feed ask for: a copy of the same manifest, written after it.
//
//   node publish-release.mjs --platform mac-arm64|win-x64|linux-x64 --dir <dir> --prefix comma/pion/staging
//     --channel staging --public-base https://...
//
// <dir> holds build.json (`{"version", "build", "file"}`, scripts/release-build.mjs) and the archive it names; any other
// file there (a .dmg, an installer) is uploaded under its own name before the feed moves. --prefix is without the
// platform's folder; --channel is the signed channel (src/release.pion `feed_channel`).
//
// Environment, all of it needed (a part of it is an error that names what is missing, never a release left unsigned):
//   PION_RELEASE                    the pion-release program
//   PION_RELEASE_ED25519_SEED       the signing seed, base64
//   COMMA_UPDATE_PUBLIC_KEY         its public key, base64: the one the build pins (build.json updateKeys.active)
//   PUBLISH_S3_ENDPOINT, PUBLISH_S3_BUCKET, AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY
// Nothing is written when the build in a .zip archive does not pin that key (as active or next): it would refuse every
// manifest of the feed. An installer or a .tar.gz is not opened.
// COMMA_UPDATE_PREVIOUS_PUBLIC_KEY  (a key's rotation only: the key that signed the live manifest)
import { spawnSync } from "node:child_process";
import { createHash, createPublicKey, verify } from "node:crypto";
import { mkdtempSync, readdirSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, join, resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { inflateRawSync } from "node:zlib";

// (src/release.pion `platform_slug`, `feed_platform`)
const PLATFORMS = { "mac-arm64": ["macos", "arm64"], "win-x64": ["windows", "x64"], "linux-x64": ["linux", "x64"] };
const NEEDED = ["PION_RELEASE", "PION_RELEASE_ED25519_SEED", "COMMA_UPDATE_PUBLIC_KEY", "PUBLISH_S3_ENDPOINT", "PUBLISH_S3_BUCKET", "AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY"];
const SAFE_NAME = /^[A-Za-z0-9][A-Za-z0-9._-]*$/;
const sha256 = (b) => createHash("sha256").update(b).digest("hex");

/** The names of one platform's feed: pion-release's `<os>` and `<arch>`, its manifest and the signed `kind`. */
export function feedNames(platform) {
  if (!Object.hasOwn(PLATFORMS, platform)) throw new Error(`--platform is ${Object.keys(PLATFORMS).join(", ")}, not ${platform}`);
  const [os, arch] = PLATFORMS[platform];
  return { os, arch, manifest: `latest-${os}-${arch}.json`, kind: `comma-desktop-${os}-${arch}` };
}

const BUILD_FILE = /^(?:resources|[^/]+\.app\/Contents\/Resources)\/build\.json$/;

/** The app's own build.json in a .zip archive (its bytes); throws where there is not exactly one. */
export function packedBuild(zip) {
  const end = zip.lastIndexOf(Buffer.from("504b0506", "hex"));
  if (end < 0) throw new Error("the archive is no zip file");
  const found = [];
  let at = zip.readUInt32LE(end + 16);
  for (let left = zip.readUInt16LE(end + 10); left > 0; left--) {
    if (zip.readUInt32LE(at) !== 0x02014b50) throw new Error("the archive's directory is damaged");
    const nameEnd = at + 46 + zip.readUInt16LE(at + 28);
    if (BUILD_FILE.test(zip.toString("utf8", at + 46, nameEnd))) {
      const local = zip.readUInt32LE(at + 42);
      const start = local + 30 + zip.readUInt16LE(local + 26) + zip.readUInt16LE(local + 28);
      const data = zip.subarray(start, start + zip.readUInt32LE(at + 20));
      found.push(zip.readUInt16LE(at + 10) === 0 ? data : inflateRawSync(data));
    }
    at = nameEnd + zip.readUInt16LE(at + 30) + zip.readUInt16LE(at + 32);
  }
  if (found.length !== 1) throw new Error(`the archive has ${found.length} build.json of the app, not one`);
  return JSON.parse(found[0].toString("utf8"));
}

// (32 bytes in canonical base64; package.sh and package-win.ps1 hold the keys they pack to the same words)
const UPDATE_KEY = /^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw048]=$/;

/** The build in the .zip archive pins `key`, so it can take what this feed offers after it; else it throws. Every key it
 *  pins must be one: the app refuses all manifests over a single malformed key. */
export function checkPinned(zip, key) {
  const { active, next = "" } = packedBuild(zip).updateKeys ?? {};
  if (typeof active !== "string" || !active) throw new Error("the packed build pins no update key (build.json updateKeys.active)");
  for (const [name, value] of Object.entries({ active, next })) {
    if (value !== "" && !(typeof value === "string" && UPDATE_KEY.test(value))) throw new Error(`the packed build's updateKeys.${name} is no Ed25519 public key (32 bytes in base64)`);
  }
  if (active !== key && next !== key) throw new Error("the packed build does not pin COMMA_UPDATE_PUBLIC_KEY, neither as active nor as next");
}

/** The release in `dir`: its build.json and the archive, which goes out as `<os>-<arch>-<build>-<file>`. */
export function readRelease(dir, platform) {
  const { os, arch } = feedNames(platform);
  const { version, build, file } = JSON.parse(readFileSync(join(dir, "build.json"), "utf8"));
  if (typeof version !== "string" || !version) throw new Error("build.json has no version");
  if (!Number.isSafeInteger(build) || build <= 0 || build > 2147483647) throw new Error(`build.json's build is ${JSON.stringify(build)}`);
  if (typeof file !== "string" || !SAFE_NAME.test(file)) throw new Error(`build.json's file is ${JSON.stringify(file)}`);
  const bytes = readFileSync(join(dir, file));
  return { version, build, local: file, file: `${os}-${arch}-${build}-${file}`, sha256: sha256(bytes), size: bytes.length };
}

const LIVE_RETRY_DELAYS_MS = [500, 1500];
const defaultSleep = (ms) => new Promise((r) => setTimeout(r, ms));
const formatFetchError = (err) => {
  const cause = err?.cause?.code ?? err?.cause?.message;
  const message = err?.message ?? String(err);
  return cause && cause !== message ? `${message} (${cause})` : message;
};

/** GET `url`: its bytes, or null when the server says 404. Retries transient network errors, 429 and 5xx up to 3 attempts. */
export async function getLive(url, { fetchFn = fetch, sleepFn = defaultSleep, delaysMs = LIVE_RETRY_DELAYS_MS } = {}) {
  const attempts = delaysMs.length + 1;
  for (let i = 0; i < attempts; i++) {
    let res, body;
    try {
      res = await fetchFn(url, { headers: { "User-Agent": "comma-release/1.0", "Cache-Control": "no-cache" }, signal: AbortSignal.timeout(30_000) });
      body = Buffer.from(await res.arrayBuffer());
    } catch (err) {
      if (i < delaysMs.length) {
        await sleepFn(delaysMs[i]);
        continue;
      }
      throw new Error(formatFetchError(err), { cause: err });
    }
    if (res.status === 404) return null;
    if (res.status === 200) return body;
    const retryable = res.status === 429 || (res.status >= 500 && res.status <= 599);
    if (retryable && i < delaysMs.length) {
      await sleepFn(delaysMs[i]);
      continue;
    }
    throw new Error(`GET ${url} answered ${res.status}: ${body.subarray(0, 160).toString("utf8")}`);
  }
}

/** A raw Ed25519 public key's id in a manifest (updater's `compute_key_id`): its SHA-256's first 16 hex digits. */
export function keyId(key) {
  if (!UPDATE_KEY.test(key)) throw new Error("an update public key is 32 bytes in base64");
  return sha256(Buffer.from(key, "base64")).slice(0, 16);
}

const sameRelease = (a, b) => ["version", "build", "file", "size", "sha256"].every((name) => a[name] === b[name]);

/** The signed release of a manifest, by any of `keys` (raw Ed25519 public keys, base64), for this feed; else it
 *  throws. It takes nothing the app refuses: the envelope names the key, and the fields around it are the signed ones. */
export function signedRelease(text, keys, { kind, channel }) {
  const outer = JSON.parse(text);
  const { key: id, release, signature } = outer.signed ?? {};
  if (typeof id !== "string" || typeof release !== "string" || typeof signature !== "string") throw new Error("the live manifest is not signed");
  const key = keys.find((k) => keyId(k) === id);
  const payload = Buffer.from(release, "base64");
  const der = Buffer.concat([Buffer.from("302a300506032b6570032100", "hex"), Buffer.from(key ?? "", "base64")]);
  if (!key || !verify(null, payload, createPublicKey({ key: der, format: "der", type: "spki" }), Buffer.from(signature, "base64"))) {
    throw new Error("the live manifest is not signed by this feed's key");
  }
  const signed = JSON.parse(payload.toString("utf8"));
  if (signed.kind !== kind || signed.channel !== channel) throw new Error(`the live manifest is ${signed.kind} on ${signed.channel}, not ${kind} on ${channel}`);
  if (!sameRelease({ ...outer, build: outer.versionCode }, signed) || (outer.channel ?? channel) !== channel) {
    throw new Error("the live manifest says another release than the one it has signed");
  }
  return signed;
}

function upload(env, path, key, args = []) {
  const r = spawnSync("aws", ["--endpoint-url", env.PUBLISH_S3_ENDPOINT, "s3", "cp", path, `s3://${env.PUBLISH_S3_BUCKET}/${key}`, "--only-show-errors", ...args], { stdio: ["ignore", "inherit", "inherit"], env });
  if (r.status !== 0) throw new Error(`uploading ${key} failed`);
}

/** "published", "already" (this very release is live) or "newer" (the feed is ahead of it: nothing written). */
export async function publishRelease({ platform, dir, prefix, channel, publicBase, env = process.env }) {
  const missing = NEEDED.filter((name) => !env[name]);
  if (missing.length > 0) throw new Error(`the signed feed is not configured: ${missing.join(", ")} missing`);
  const names = feedNames(platform);
  const release = readRelease(dir, platform);
  if (release.local.endsWith(".zip")) checkPinned(readFileSync(join(dir, release.local)), env.COMMA_UPDATE_PUBLIC_KEY);
  const folder = `${prefix.replace(/^\/+|\/+$/g, "")}/${platform}`;
  const base = `${publicBase.replace(/\/+$/, "")}/${folder}`;
  const keys = [env.COMMA_UPDATE_PUBLIC_KEY, env.COMMA_UPDATE_PREVIOUS_PUBLIC_KEY].filter(Boolean);
  const live = await getLive(`${base}/${names.manifest}`);
  const legacy = await getLive(`${base}/release.json`);
  let result = "published";
  let liveKeyIsOld = false;
  if (live) {
    const now = signedRelease(live, keys, { kind: names.kind, channel });
    if (now.build > release.build) return "newer";
    if (now.build === release.build) {
      if (!sameRelease(now, release)) {
        throw new Error(`build ${release.build} is already out as another archive (${now.file}, SHA-256 ${now.sha256}); a release never changes`);
      }
      result = "already";
    }
    liveKeyIsOld = JSON.parse(live).signed.key !== keyId(env.COMMA_UPDATE_PUBLIC_KEY);
  } else if (legacy) {
    // (the first signed release of a feed that has an unsigned one: that one's build is still the least to pass. The same
    // release under the old name alone gets its signed manifest)
    const before = JSON.parse(legacy.toString("utf8"));
    if (!Number.isSafeInteger(before.versionCode)) throw new Error(`${base}/release.json has no valid versionCode`);
    if (before.versionCode > release.build) return "newer";
    if (before.versionCode === release.build && !sameRelease({ ...before, build: before.versionCode }, release)) {
      throw new Error(`build ${release.build} is already out as another archive in release.json; a release never changes`);
    }
  }

  const tmp = mkdtempSync(join(tmpdir(), "comma-release-"));
  try {
    if (result === "published") {
      for (const name of readdirSync(dir)) {
        if (name === "build.json" || name === release.local) continue;
        if (!SAFE_NAME.test(name) || !statSync(join(dir, name)).isFile()) throw new Error(`${name} in ${dir} is no release file`);
        upload(env, join(dir, name), `${folder}/${name}`);
      }
      const config = join(tmp, "release.json");
      writeFileSync(config, JSON.stringify({
        backend: "s3", endpoint: env.PUBLISH_S3_ENDPOINT, region: "auto", bucket: env.PUBLISH_S3_BUCKET, prefix: folder,
        public_base: base, kind: names.kind, channel, ...(env.PUBLISH_S3_ENDPOINT.startsWith("http://127.0.0.1:") ? { allow_http: true } : {}),
      }));
      const args = ["publish", config, names.os, names.arch, join(dir, "build.json"), "--archive", join(dir, release.local), "--expected-pubkey", env.COMMA_UPDATE_PUBLIC_KEY];
      if (platform === "mac-arm64") args.push("--delta-mode", "mac-zip", "--delta-deadline-sec", "90");
      if (!live) args.push("--initial");
      const prevKey = (env.COMMA_UPDATE_PREVIOUS_PUBLIC_KEY ?? "").trim();
      // macOS delta history can still be signed by the previous key after latest has switched keys.
      const macHistoryMayUsePrevKey = platform === "mac-arm64" && Boolean(live) &&
        UPDATE_KEY.test(prevKey) && prevKey !== env.COMMA_UPDATE_PUBLIC_KEY.trim();
      if (liveKeyIsOld || macHistoryMayUsePrevKey) args.push("--prev-pubkey", prevKey);
      const r = spawnSync(env.PION_RELEASE, args, { stdio: "inherit", env });
      if (r.error || r.status !== 0) throw new Error(`pion-release failed (${r.error?.message ?? `exit ${r.status}`})`);
    }
    // (also on a rerun: the run before may have ended between the two names)
    const manifest = await getLive(`${base}/${names.manifest}`);
    if (!manifest) throw new Error(`${base}/${names.manifest} is not there after its publish`);
    const out = signedRelease(manifest, keys.slice(0, 1), { kind: names.kind, channel });
    if (!sameRelease(out, release)) throw new Error(`${base}/${names.manifest} serves build ${out.build} (${out.file}), not ${release.build} (${release.file})`);
    if (!legacy?.equals(manifest)) {
      const copy = join(tmp, "legacy.json");
      writeFileSync(copy, manifest);
      upload(env, copy, `${folder}/release.json`, ["--content-type", "application/json", "--cache-control", "no-cache, max-age=0"]);
    }
    return result;
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
}

export function parseArgs(argv) {
  const flags = { "--platform": "platform", "--dir": "dir", "--prefix": "prefix", "--channel": "channel", "--public-base": "publicBase" };
  const out = {};
  for (let i = 0; i < argv.length; i += 2) {
    if (!Object.hasOwn(flags, argv[i])) throw new Error(`unknown argument ${argv[i]}`);
    if (!argv[i + 1]) throw new Error(`${argv[i]} needs a value`);
    out[flags[argv[i]]] = argv[i + 1];
  }
  for (const [flag, name] of Object.entries(flags)) if (!out[name]) throw new Error(`${flag} is required`);
  return { ...out, dir: resolve(out.dir) };
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href) {
  try {
    const args = parseArgs(process.argv.slice(2));
    const result = await publishRelease(args);
    if (result === "newer") console.log(`::warning::${args.platform}: the feed already offers a newer build; nothing is published`);
    // (the last line: the workflows move a Velopack feed only after "published" or "already")
    console.log(JSON.stringify({ platform: args.platform, publish: result }));
  } catch (e) {
    console.error(`${basename(process.argv[1])}: ${e.message}`);
    process.exit(1);
  }
}
