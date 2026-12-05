// node --test clients/pion/packages/comma_desktop/scripts/gen-update-feed.test.mjs
import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, test } from "node:test";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";

import { feedText, makeFeed, parseArgs } from "./gen-update-feed.mjs";

const script = fileURLToPath(new URL("./gen-update-feed.mjs", import.meta.url));
let dir;

before(async () => {
  dir = await mkdtemp(join(tmpdir(), "gen-update-feed-"));
  await writeFile(join(dir, "comma-desktop-staging-57-x64-linux.tar.gz"), "abc");
  await writeFile(join(dir, "comma-desktop-staging-56-to-57-x64-linux.delta"), "delta");
  await writeFile(join(dir, "empty.tar.gz"), "");
  await writeFile(join(dir, "bad name.zip"), "x");
});

after(async () => {
  await rm(dir, { recursive: true, force: true });
});

test("the feed names the release file beside it, with its SHA-256 and size", async () => {
  const feed = await makeFeed({
    file: join(dir, "comma-desktop-staging-57-x64-linux.tar.gz"),
    version: "0.1.57",
    versionCode: "57",
  });
  assert.equal(
    feedText(feed),
    `{
  "version": "0.1.57",
  "versionCode": 57,
  "file": "comma-desktop-staging-57-x64-linux.tar.gz",
  "sha256": "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
  "size": 3
}
`,
  );
});

test("a delta from an older build is listed with its own digest", async () => {
  const args = parseArgs([
    "--file",
    join(dir, "comma-desktop-staging-57-x64-linux.tar.gz"),
    "--version",
    "0.1.57",
    "--version-code",
    "57",
    "--delta",
    `56=${join(dir, "comma-desktop-staging-56-to-57-x64-linux.delta")}`,
  ]);
  const feed = await makeFeed(args);
  assert.deepEqual(feed.deltas, [
    {
      from: 56,
      file: "comma-desktop-staging-56-to-57-x64-linux.delta",
      sha256: "4f4a9410ffcdf895c4adb880659e9b5c0dd1f23a30790684340b3eaacb045398",
      size: 5,
    },
  ]);
});

test("what Invar's parser refuses is refused here first", async () => {
  const file = join(dir, "comma-desktop-staging-57-x64-linux.tar.gz");
  const delta = join(dir, "comma-desktop-staging-56-to-57-x64-linux.delta");
  await assert.rejects(makeFeed({ file, version: "", versionCode: 57 }), /--version/);
  await assert.rejects(makeFeed({ file, version: "0.1.57<x>", versionCode: 57 }), /--version/);
  await assert.rejects(makeFeed({ file, version: "0.1", versionCode: 57 }), /--version/);
  await assert.rejects(makeFeed({ file, version: "0.1.57", versionCode: "0" }), /--version-code/);
  await assert.rejects(makeFeed({ file, version: "0.1.57", versionCode: "2147483648" }), /--version-code/);
  await assert.rejects(makeFeed({ file: join(dir, "empty.tar.gz"), version: "0.1.57", versionCode: 57 }), /empty/);
  await assert.rejects(makeFeed({ file: join(dir, "bad name.zip"), version: "0.1.57", versionCode: 57 }), /name/);
  await assert.rejects(
    makeFeed({ file, version: "0.1.57", versionCode: 57, deltas: [{ from: "57", file: delta }] }),
    /older build/,
  );
  await assert.rejects(
    makeFeed({ file, version: "0.1.57", versionCode: 57, deltas: [{ from: "56", file: delta }, { from: "56", file: delta }] }),
    /two deltas/,
  );
});

test("the command line writes the feed to --out", async () => {
  const out = join(dir, "release.json");
  await promisify(execFile)(process.execPath, [
    script,
    "--file",
    join(dir, "comma-desktop-staging-57-x64-linux.tar.gz"),
    "--version",
    "0.1.57",
    "--version-code",
    "57",
    "--out",
    out,
  ]);
  const feed = JSON.parse(await readFile(out, "utf8"));
  assert.equal(feed.versionCode, 57);
  assert.equal(feed.file, "comma-desktop-staging-57-x64-linux.tar.gz");
});
