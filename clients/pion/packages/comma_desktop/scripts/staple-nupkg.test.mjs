import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import {
  chmodSync,
  copyFileSync,
  existsSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readlinkSync,
  rmSync,
  symlinkSync,
  unlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

import {
  injectTicketIntoNupkgBuffer,
  parseZip,
  readZipEntry,
  stapleNupkg,
  verifyStapledNupkg,
} from "./staple-nupkg.mjs";

const scriptsDir = dirname(fileURLToPath(import.meta.url));
const cliPath = join(scriptsDir, "staple-nupkg.mjs");

const sha1Upper = (b) => createHash("sha1").update(b).digest("hex").toUpperCase();
const sha256Upper = (b) => createHash("sha256").update(b).digest("hex").toUpperCase();

function writeNested(path, content) {
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, content);
}

/** Builds a realistic Velopack `.nupkg` fixture via Python zipfile (works identically on Linux/macOS/Windows). */
function buildNupkg(zipPath, entries) {
  const script = `
import json, sys, zipfile
out = sys.argv[1]
items = json.loads(sys.argv[2])
with zipfile.ZipFile(out, "w", compression=zipfile.ZIP_DEFLATED) as zf:
    for item in items:
        zi = zipfile.ZipInfo(item["name"], date_time=(2026, 12, 29, 4, 0, 0))
        zi.create_system = 3
        zi.flag_bits = 0x800
        zi.external_attr = item["mode"] << 16
        zf.writestr(zi, item["data"].encode("utf-8"), compress_type=zipfile.ZIP_DEFLATED)
`;
  const r = spawnSync("python3", ["-c", script, zipPath, JSON.stringify(entries)], { encoding: "utf8" });
  assert.equal(r.status, 0, r.stderr);
}

function makeFixture(root, { includeAssetHashes = false, nestedAppDir = false } = {}) {
  const nupkgName = "surf.comma.desktop.staging-2.0.0-pion.1140-staging-full.nupkg";
  const nupkgPath = join(root, nupkgName);
  const appPrefix = nestedAppDir ? "lib/app/Comma Staging.app/" : "lib/app/";

  buildNupkg(nupkgPath, [
    {
      name: "[Content_Types].xml",
      mode: 0o100644,
      data: '<?xml version="1.0" encoding="utf-8"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="plist" ContentType="application/octet" /></Types>',
    },
    {
      name: "surf.comma.desktop.staging.nuspec",
      mode: 0o100644,
      data: "<package><metadata><id>surf.comma.desktop.staging</id><version>2.0.0-pion.1140</version></metadata></package>",
    },
    { name: `${appPrefix}Contents/Info.plist`, mode: 0o100644, data: "<plist/>" },
    { name: `${appPrefix}Contents/MacOS/comma_desktop`, mode: 0o100755, data: "macho-placeholder" },
    { name: `${appPrefix}Contents/MacOS/sq.version.__symlink`, mode: 0o100644, data: "../Resources/sq.version" },
    { name: `${appPrefix}Contents/Resources/real-link`, mode: 0o120777, data: "target.txt" },
    { name: `${appPrefix}Contents/Resources/target.txt`, mode: 0o100644, data: "hello" },
    {
      name: `${appPrefix}Contents/Resources/native/Helper.app/Contents/Info.plist`,
      mode: 0o100644,
      data: "<plist>helper</plist>",
    },
    { name: `${appPrefix}Contents/_CodeSignature/CodeResources`, mode: 0o100644, data: "<plist>sig</plist>" },
    { name: "_rels/.rels", mode: 0o100644, data: "<Relationships/>" },
  ]);

  const origBytes = readFileSync(nupkgPath);
  const origSha1 = sha1Upper(origBytes);
  const origSha256 = sha256Upper(origBytes);
  const origSize = origBytes.length;

  const feedPath = join(root, "releases.staging.json");
  writeFileSync(
    feedPath,
    JSON.stringify({
      Assets: [
        {
          PackageId: "surf.comma.desktop.staging",
          Version: "2.0.0-pion.1140",
          Type: "Full",
          FileName: nupkgName,
          SHA1: origSha1,
          SHA256: origSha256,
          Size: origSize,
        },
      ],
    }),
  );

  const assetsPath = join(root, "assets.staging.json");
  const assetEntry = { RelativeFileName: nupkgName, Type: "Full" };
  if (includeAssetHashes) {
    assetEntry.SHA1 = origSha1;
    assetEntry.SHA256 = origSha256;
    assetEntry.Size = origSize;
  }
  writeFileSync(assetsPath, JSON.stringify([assetEntry], null, 2) + "\n");

  const releasesPath = join(root, "RELEASES-staging");
  writeFileSync(releasesPath, `\uFEFF${origSha1} ${nupkgName} ${origSize}`);

  const ticketPath = join(root, "CodeResources");
  const ticketBytes = Buffer.from("s8ch-stapled-notarization-ticket-bytes-v1\x00\x01\x02");
  writeFileSync(ticketPath, ticketBytes);

  return { nupkgName, nupkgPath, feedPath, assetsPath, releasesPath, ticketPath, ticketBytes, appPrefix };
}

test("staple-nupkg injects Contents/CodeResources, preserves all other entries & symlink attrs verbatim, and updates manifests", () => {
  const dir = mkdtempSync(join(tmpdir(), "staple-nupkg-test-"));
  try {
    const f = makeFixture(dir);
    const beforeZip = parseZip(readFileSync(f.nupkgPath));
    const beforeMap = new Map(beforeZip.entries.map((e) => [e.name, e]));

    const res = stapleNupkg({
      nupkgPath: f.nupkgPath,
      ticketPath: f.ticketPath,
      feedPath: f.feedPath,
      assetsPath: f.assetsPath,
      releasesPath: f.releasesPath,
    });
    assert.equal(res.entryName, "lib/app/Contents/CodeResources");

    const afterBuf = readFileSync(f.nupkgPath);
    const afterZip = parseZip(afterBuf);
    assert.equal(afterZip.entries.length, beforeZip.entries.length + 1);

    // Every pre-existing entry keeps its exact compressed local slice and externalAttr (including symlink mode 0o120777).
    for (const [name, orig] of beforeMap) {
      const next = afterZip.entries.find((e) => e.name === name);
      assert.ok(next, `missing preserved entry ${name}`);
      assert.equal(next.externalAttr, orig.externalAttr, `externalAttr changed for ${name}`);
      assert.ok(next.localSlice.equals(orig.localSlice), `raw local slice changed for ${name}`);
    }

    const injected = afterZip.entries.find((e) => e.name === "lib/app/Contents/CodeResources");
    assert.ok(injected);
    assert.equal(injected.externalAttr >>> 16, 0o100644);
    assert.ok(readZipEntry(injected).equals(f.ticketBytes));

    // Verify all three manifests match exact updated bytes.
    const expectedSha1 = sha1Upper(afterBuf);
    const expectedSha256 = sha256Upper(afterBuf);
    const expectedSize = afterBuf.length;
    assert.equal(res.sha1, expectedSha1);
    assert.equal(res.sha256, expectedSha256);
    assert.equal(res.size, expectedSize);

    const feed = JSON.parse(readFileSync(f.feedPath, "utf8"));
    assert.equal(feed.Assets[0].SHA1, expectedSha1);
    assert.equal(feed.Assets[0].SHA256, expectedSha256);
    assert.equal(feed.Assets[0].Size, expectedSize);

    const assets = JSON.parse(readFileSync(f.assetsPath, "utf8"));
    assert.deepEqual(assets, [{ RelativeFileName: f.nupkgName, Type: "Full" }]);

    const relRaw = readFileSync(f.releasesPath, "utf8");
    assert.ok(relRaw.startsWith("\uFEFF"), "preserves UTF-8 BOM in RELEASES-staging");
    assert.equal(relRaw, `\uFEFF${expectedSha1} ${f.nupkgName} ${expectedSize}`);

    // --verify succeeds.
    const verified = verifyStapledNupkg({
      nupkgPath: f.nupkgPath,
      ticketPath: f.ticketPath,
      feedPath: f.feedPath,
      assetsPath: f.assetsPath,
      releasesPath: f.releasesPath,
    });
    assert.equal(verified.sha256, expectedSha256);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("staple-nupkg updates optional SHA1/SHA256/Size in assets.json, rejects nested lib/app/*.app, and is idempotent on re-run", () => {
  const dir = mkdtempSync(join(tmpdir(), "staple-nupkg-opt-"));
  try {
    const nestedDir = join(dir, "nested");
    mkdirSync(nestedDir, { recursive: true });
    const nested = makeFixture(nestedDir, { nestedAppDir: true });
    assert.throws(
      () =>
        stapleNupkg({
          nupkgPath: nested.nupkgPath,
          ticketPath: nested.ticketPath,
          feedPath: nested.feedPath,
          assetsPath: nested.assetsPath,
          releasesPath: nested.releasesPath,
        }),
      /expected exactly one lib\/app\/Contents\/Info\.plist/,
    );

    const flatDir = join(dir, "flat");
    mkdirSync(flatDir, { recursive: true });
    const f = makeFixture(flatDir, { includeAssetHashes: true });
    const first = stapleNupkg({
      nupkgPath: f.nupkgPath,
      ticketPath: f.ticketPath,
      feedPath: f.feedPath,
      assetsPath: f.assetsPath,
      releasesPath: f.releasesPath,
    });
    assert.equal(first.entryName, "lib/app/Contents/CodeResources");

    const assets = JSON.parse(readFileSync(f.assetsPath, "utf8"));
    assert.equal(assets[0].SHA1, first.sha1);
    assert.equal(assets[0].SHA256, first.sha256);
    assert.equal(assets[0].Size, first.size);

    // Re-running with new ticket bytes replaces the entry without creating duplicates.
    const ticket2 = Buffer.from("updated-ticket-payload-v2");
    writeFileSync(f.ticketPath, ticket2);
    const second = stapleNupkg({
      nupkgPath: f.nupkgPath,
      ticketPath: f.ticketPath,
      feedPath: f.feedPath,
      assetsPath: f.assetsPath,
      releasesPath: f.releasesPath,
    });
    const zip = parseZip(readFileSync(f.nupkgPath));
    assert.equal(zip.entries.filter((e) => e.name === second.entryName).length, 1);
    assert.ok(readZipEntry(zip.entries.find((e) => e.name === second.entryName)).equals(ticket2));
    verifyStapledNupkg({
      nupkgPath: f.nupkgPath,
      ticketPath: f.ticketPath,
      feedPath: f.feedPath,
      assetsPath: f.assetsPath,
      releasesPath: f.releasesPath,
    });
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("staple-nupkg --verify rejects tampered manifest hashes and tampered ticket bytes", () => {
  const dir = mkdtempSync(join(tmpdir(), "staple-nupkg-neg-"));
  try {
    const f = makeFixture(dir, { includeAssetHashes: true });
    stapleNupkg({
      nupkgPath: f.nupkgPath,
      ticketPath: f.ticketPath,
      feedPath: f.feedPath,
      assetsPath: f.assetsPath,
      releasesPath: f.releasesPath,
    });

    // Tamper feed SHA256
    const feed = JSON.parse(readFileSync(f.feedPath, "utf8"));
    const goodSha256 = feed.Assets[0].SHA256;
    feed.Assets[0].SHA256 = "0".repeat(64);
    writeFileSync(f.feedPath, JSON.stringify(feed));
    assert.throws(
      () =>
        verifyStapledNupkg({
          nupkgPath: f.nupkgPath,
          ticketPath: f.ticketPath,
          feedPath: f.feedPath,
          assetsPath: f.assetsPath,
          releasesPath: f.releasesPath,
        }),
      /mismatch/,
    );
    feed.Assets[0].SHA256 = goodSha256;
    writeFileSync(f.feedPath, JSON.stringify(feed));

    // Tamper expected ticket file
    const otherTicket = join(dir, "other-ticket");
    writeFileSync(otherTicket, "different-ticket");
    assert.throws(
      () =>
        verifyStapledNupkg({
          nupkgPath: f.nupkgPath,
          ticketPath: otherTicket,
          feedPath: f.feedPath,
          assetsPath: f.assetsPath,
          releasesPath: f.releasesPath,
        }),
      /bytes do not match/,
    );

    // Reject empty ticket on inject
    assert.throws(() => injectTicketIntoNupkgBuffer(readFileSync(f.nupkgPath), Buffer.alloc(0)), /non-empty/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test(
  "staple-nupkg macOS E2E: real zip/ditto + ad-hoc codesign + real symlink + Velopack __symlink survive injection",
  { skip: process.platform !== "darwin" },
  () => {
    const dir = mkdtempSync(join(tmpdir(), "staple-nupkg-mac-e2e-"));
    try {
      // 1. Build a real ad-hoc signed .app bundle with both a real symlink and a Velopack sq.version symlink.
      const appDir = join(dir, "Comma Staging.app");
      mkdirSync(join(appDir, "Contents/MacOS"), { recursive: true });
      mkdirSync(join(appDir, "Contents/Resources"), { recursive: true });
      copyFileSync("/usr/bin/true", join(appDir, "Contents/MacOS/comma_desktop"));
      chmodSync(join(appDir, "Contents/MacOS/comma_desktop"), 0o755);
      writeFileSync(join(appDir, "Contents/Resources/sq.version"), "2.0.0-pion.1140\n");
      writeFileSync(join(appDir, "Contents/Resources/real-target.txt"), "hello-symlink\n");
      mkdirSync(join(appDir, "Contents/Resources/real-subdir"), { recursive: true });
      writeFileSync(join(appDir, "Contents/Resources/real-subdir/item.txt"), "inside-dir\n");
      symlinkSync("../Resources/sq.version", join(appDir, "Contents/MacOS/sq.version"));
      symlinkSync("real-target.txt", join(appDir, "Contents/Resources/real-link.txt"));
      symlinkSync("real-subdir", join(appDir, "Contents/Resources/dir-link"));
      writeFileSync(
        join(appDir, "Contents/Info.plist"),
        `<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>surf.comma.desktop.staging</string>
  <key>CFBundleExecutable</key><string>comma_desktop</string>
  <key>CFBundleName</key><string>Comma Staging</string>
</dict></plist>`,
      );
      const sign = spawnSync("codesign", ["--force", "--sign", "-", appDir], { encoding: "utf8" });
      assert.equal(sign.status, 0, sign.stderr);

      // 2. Pack into a realistic Velopack .nupkg using macOS `zip -ry` (preserving real symlinks),
      //    converting `sq.version` to Velopack's `sq.version.__symlink` marker just as vpk 1.2.0 does.
      const stage = join(dir, "nupkg-stage");
      mkdirSync(join(stage, "lib/app"), { recursive: true });
      const dittoCopy = spawnSync("ditto", [appDir, join(stage, "lib/app")], { encoding: "utf8" });
      assert.equal(dittoCopy.status, 0, dittoCopy.stderr);
      unlinkSync(join(stage, "lib/app/Contents/MacOS/sq.version"));
      writeFileSync(join(stage, "lib/app/Contents/MacOS/sq.version.__symlink"), "../Resources/sq.version");
      // Directory symlink encoded with trailing `/` as Velopack 1.2.0 EasyZip.cs writes it.
      unlinkSync(join(stage, "lib/app/Contents/Resources/dir-link"));
      writeFileSync(join(stage, "lib/app/Contents/Resources/dir-link.__symlink"), "real-subdir/");
      writeNested(
        join(stage, "[Content_Types].xml"),
        '<?xml version="1.0" encoding="utf-8"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="plist" ContentType="application/octet" /></Types>',
      );
      writeNested(
        join(stage, "surf.comma.desktop.staging.nuspec"),
        "<package><metadata><id>surf.comma.desktop.staging</id><version>2.0.0-pion.1140</version></metadata></package>",
      );

      const relDir = join(dir, "release");
      mkdirSync(relDir, { recursive: true });
      const nupkgName = "surf.comma.desktop.staging-2.0.0-pion.1140-staging-full.nupkg";
      const nupkgPath = join(relDir, nupkgName);
      const zipRes = spawnSync("zip", ["-r", "-y", "-q", nupkgPath, "."], { cwd: stage, encoding: "utf8" });
      assert.equal(zipRes.status, 0, zipRes.stderr);

      const origBytes = readFileSync(nupkgPath);
      const feedPath = join(relDir, "releases.staging.json");
      const assetsPath = join(relDir, "assets.staging.json");
      const releasesPath = join(relDir, "RELEASES-staging");
      writeFileSync(
        feedPath,
        JSON.stringify({
          Assets: [
            {
              PackageId: "surf.comma.desktop.staging",
              Version: "2.0.0-pion.1140",
              Type: "Full",
              FileName: nupkgName,
              SHA1: sha1Upper(origBytes),
              SHA256: sha256Upper(origBytes),
              Size: origBytes.length,
            },
          ],
        }),
      );
      writeFileSync(assetsPath, JSON.stringify([{ RelativeFileName: nupkgName, Type: "Full" }], null, 2) + "\n");
      writeFileSync(releasesPath, `\uFEFF${sha1Upper(origBytes)} ${nupkgName} ${origBytes.length}`);

      // 3. Simulate stapled ticket on POST_VPK_APP and run CLI staple + verify.
      const ticketPath = join(appDir, "Contents/CodeResources");
      const ticketBytes = Buffer.from("simulated-stapled-ticket-payload\x00\xff");
      writeFileSync(ticketPath, ticketBytes);

      const run = spawnSync(
        process.execPath,
        [cliPath, "--nupkg", nupkgPath, "--ticket", ticketPath, "--feed", feedPath, "--assets", assetsPath, "--releases", releasesPath],
        { encoding: "utf8" },
      );
      assert.equal(run.status, 0, run.stderr);

      const verifyCli = spawnSync(
        process.execPath,
        [cliPath, "--verify", "--nupkg", nupkgPath, "--ticket", ticketPath, "--feed", feedPath, "--assets", assetsPath, "--releases", releasesPath],
        { encoding: "utf8" },
      );
      assert.equal(verifyCli.status, 0, verifyCli.stderr);

      // 4. Unpack updated .nupkg with `ditto -x -k`, restore `.__symlink`, check real symlink & codesign!
      const unpacked = join(dir, "unpacked");
      mkdirSync(unpacked, { recursive: true });
      const dittoExtract = spawnSync("ditto", ["-x", "-k", nupkgPath, unpacked], { encoding: "utf8" });
      assert.equal(dittoExtract.status, 0, dittoExtract.stderr);

      const verifyApp = join(unpacked, "Comma Staging.app");
      const mv = spawnSync("mv", [join(unpacked, "lib/app"), verifyApp], { encoding: "utf8" });
      assert.equal(mv.status, 0, mv.stderr);

      // Real symlink preserved by ZIP external_attr + ditto
      const realLink = join(verifyApp, "Contents/Resources/real-link.txt");
      assert.ok(lstatSync(realLink).isSymbolicLink(), "real symlink inside .app must be preserved");
      assert.equal(readlinkSync(realLink), "real-target.txt");

      // Restore Velopack .__symlink markers (stripping a single trailing `/` on directory symlinks when len > 1,
      // matching action.yml and Velopack 1.2.0 bundle.rs).
      for (const rel of ["Contents/MacOS/sq.version.__symlink", "Contents/Resources/dir-link.__symlink"]) {
        const symMarker = join(verifyApp, rel);
        assert.ok(existsSync(symMarker), `missing ${rel}`);
        let symTarget = readFileSync(symMarker, "utf8");
        if (symTarget.length > 1 && symTarget.endsWith("/")) symTarget = symTarget.slice(0, -1);
        unlinkSync(symMarker);
        symlinkSync(symTarget, symMarker.slice(0, -".__symlink".length));
      }
      const dirLink = join(verifyApp, "Contents/Resources/dir-link");
      assert.ok(lstatSync(dirLink).isSymbolicLink(), "directory symlink must be restored");
      assert.equal(readlinkSync(dirLink), "real-subdir");

      // Ticket bytes match exactly
      assert.ok(readFileSync(join(verifyApp, "Contents/CodeResources")).equals(ticketBytes));

      // codesign --verify --deep --strict passes with zero re-signing!
      const cs = spawnSync("codesign", ["--verify", "--deep", "--strict", "--verbose=2", verifyApp], { encoding: "utf8" });
      assert.equal(cs.status, 0, cs.stderr);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  },
);
