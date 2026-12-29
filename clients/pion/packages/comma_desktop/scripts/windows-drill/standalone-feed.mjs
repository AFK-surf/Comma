#!/usr/bin/env node
// Makes an installed build take a feed that restart-standalone.ps1 serves: a throwaway Ed25519 key, pinned in the
// installed build.json, and that feed's release.json signed by it. The private key is never written.
//   node standalone-feed.mjs <installed build.json> <release.json> <signed channel>
import { generateKeyPairSync, sign } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

import { feedNames, keyId } from "../publish-release.mjs";

const read = (path) => JSON.parse(readFileSync(path, "utf8").replace(/^\uFEFF/, ""));

export function signFeed(buildFile, manifestFile, channel) {
  const { privateKey } = generateKeyPairSync("ed25519");
  const key = Buffer.from(privateKey.export({ format: "jwk" }).x, "base64url").toString("base64");
  const { version, versionCode, file, sha256, size } = read(manifestFile);
  const payload = Buffer.from(JSON.stringify({ kind: feedNames("win-x64").kind, channel, version, build: versionCode, file, sha256, size }));
  const signed = { key: keyId(key), release: payload.toString("base64"), signature: sign(null, payload, privateKey).toString("base64") };
  writeFileSync(manifestFile, JSON.stringify({ version, versionCode, file, sha256, size, signed }));
  writeFileSync(buildFile, `${JSON.stringify({ ...read(buildFile), updateKeys: { active: key } }, null, 2)}\n`);
  return key;
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href) {
  if (process.argv.length !== 5) throw new Error("usage: standalone-feed.mjs <installed build.json> <release.json> <signed channel>");
  console.log(`pinned and signed by the throwaway key ${keyId(signFeed(...process.argv.slice(2)))}`);
}
