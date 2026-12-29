#!/usr/bin/env node
// Injects a stapled Apple notarization ticket (`Contents/CodeResources`) into an existing macOS Velopack `.nupkg`
// without re-packing or re-signing, and updates Velopack's channel manifests (`releases.<channel>.json`,
// `assets.<channel>.json`, `RELEASES-<channel>`) to match the updated `.nupkg` SHA-1, SHA-256 and byte size.
//
//   node staple-nupkg.mjs --nupkg <file.nupkg> --ticket <App.app/Contents/CodeResources> \
//     --feed <releases.<ch>.json> --assets <assets.<ch>.json> --releases <RELEASES-<ch>> [--verify]
//
// Zero-repack ZIP surgery: every existing entry's local header, raw compressed payload, data descriptor, timestamps,
// and central-directory attributes (including Unix mode / symlink bits) are copied byte-for-byte untouched. Only
// `<appPrefix>Contents/CodeResources` (e.g. `lib/app/Contents/CodeResources` in vpk 1.2.0 macOS packages) is added or
// replaced. `[Content_Types].xml` only maps file extensions and does not declare extensionless files like
// `CodeResources`, so it stays untouched.
import { createHash } from "node:crypto";
import { readFileSync, renameSync, statSync, writeFileSync } from "node:fs";
import { basename } from "node:path";
import { pathToFileURL } from "node:url";
import { crc32, deflateRawSync, inflateRawSync } from "node:zlib";

const SIG_LOCAL = 0x04034b50;
const SIG_CENTRAL = 0x02014b50;
const SIG_EOCD = 0x06054b50;
const SIG_ZIP64_LOCATOR = 0x07064b50;
const UNIX_REGULAR_0644 = (0o100644 << 16) >>> 0;
const VPK_VERSION_MADE_BY = 0x0314; // Unix, ZIP 2.0 (matches vpk 1.2.0)
const VPK_VERSION_NEEDED = 20;
const FLAG_UTF8 = 0x0800;

function writeAtomic(filePath, content) {
  const tmp = `${filePath}.${process.pid}.tmp`;
  writeFileSync(tmp, content);
  renameSync(tmp, filePath);
}

function sha1Upper(buf) {
  return createHash("sha1").update(buf).digest("hex").toUpperCase();
}

function sha256Upper(buf) {
  return createHash("sha256").update(buf).digest("hex").toUpperCase();
}

function dosDateTime(date = new Date()) {
  const year = Math.max(1980, Math.min(2107, date.getFullYear()));
  const dosTime = ((date.getHours() & 0x1f) << 11) | ((date.getMinutes() & 0x3f) << 5) | ((date.getSeconds() >> 1) & 0x1f);
  const dosDate = (((year - 1980) & 0x7f) << 9) | (((date.getMonth() + 1) & 0x0f) << 5) | (date.getDate() & 0x1f);
  return { dosTime, dosDate };
}

/** Parses a standard (non-ZIP64) ZIP archive into ordered entries and EOCD metadata. */
export function parseZip(buf) {
  const minEocd = 22;
  if (buf.length < minEocd) throw new Error("not a valid ZIP archive: file too small");
  const searchStart = Math.max(0, buf.length - 65535 - minEocd);
  let eocdOff = -1;
  for (let i = buf.length - minEocd; i >= searchStart; i--) {
    if (buf.readUInt32LE(i) === SIG_EOCD) {
      const commentLen = buf.readUInt16LE(i + 20);
      if (i + minEocd + commentLen === buf.length) {
        eocdOff = i;
        break;
      }
    }
  }
  if (eocdOff < 0) throw new Error("not a valid ZIP archive: EOCD not found");
  if (eocdOff >= 20 && buf.readUInt32LE(eocdOff - 20) === SIG_ZIP64_LOCATOR) {
    throw new Error("ZIP64 archives are not supported");
  }
  const diskNumber = buf.readUInt16LE(eocdOff + 4);
  const cdDisk = buf.readUInt16LE(eocdOff + 6);
  const entryCount = buf.readUInt16LE(eocdOff + 10);
  const cdSize = buf.readUInt32LE(eocdOff + 12);
  const cdOffset = buf.readUInt32LE(eocdOff + 16);
  const commentLen = buf.readUInt16LE(eocdOff + 20);
  const comment = buf.subarray(eocdOff + 22, eocdOff + 22 + commentLen);
  if (diskNumber !== 0 || cdDisk !== 0) throw new Error("multi-disk ZIP archives are not supported");
  if (entryCount === 0xffff || cdSize === 0xffffffff || cdOffset === 0xffffffff) {
    throw new Error("ZIP64 archives are not supported");
  }
  if (cdOffset + cdSize > eocdOff) throw new Error("corrupt ZIP: central directory exceeds EOCD");

  const entries = [];
  let pos = cdOffset;
  for (let idx = 0; idx < entryCount; idx++) {
    if (pos + 46 > cdOffset + cdSize || buf.readUInt32LE(pos) !== SIG_CENTRAL) {
      throw new Error(`corrupt ZIP: invalid central directory header at entry ${idx}`);
    }
    const flags = buf.readUInt16LE(pos + 8);
    const method = buf.readUInt16LE(pos + 10);
    const compressedSize = buf.readUInt32LE(pos + 20);
    const uncompressedSize = buf.readUInt32LE(pos + 24);
    const nameLen = buf.readUInt16LE(pos + 28);
    const extraLen = buf.readUInt16LE(pos + 30);
    const cmtLen = buf.readUInt16LE(pos + 32);
    const externalAttr = buf.readUInt32LE(pos + 38);
    const localHeaderOffset = buf.readUInt32LE(pos + 42);
    const cdLen = 46 + nameLen + extraLen + cmtLen;
    if (pos + cdLen > cdOffset + cdSize) throw new Error(`corrupt ZIP: truncated central directory entry ${idx}`);
    const name = buf.subarray(pos + 46, pos + 46 + nameLen).toString("utf8");
    if (localHeaderOffset + 30 > cdOffset || buf.readUInt32LE(localHeaderOffset) !== SIG_LOCAL) {
      throw new Error(`corrupt ZIP: invalid local file header for ${name}`);
    }
    entries.push({
      name,
      flags,
      method,
      compressedSize,
      uncompressedSize,
      externalAttr,
      localHeaderOffset,
      cdRecord: buf.subarray(pos, pos + cdLen),
    });
    pos += cdLen;
  }
  if (pos !== cdOffset + cdSize) throw new Error("corrupt ZIP: central directory size mismatch");

  // Compute each entry's exact local slice using sorted local header offsets so data descriptors and
  // any local extra fields are preserved byte-for-byte.
  const byOffset = [...entries].sort((a, b) => a.localHeaderOffset - b.localHeaderOffset);
  for (let i = 0; i < byOffset.length; i++) {
    const cur = byOffset[i];
    const nextOffset = i + 1 < byOffset.length ? byOffset[i + 1].localHeaderOffset : cdOffset;
    if (nextOffset < cur.localHeaderOffset + 30) {
      throw new Error(`corrupt ZIP: overlapping local headers near ${cur.name}`);
    }
    cur.localSlice = buf.subarray(cur.localHeaderOffset, nextOffset);
  }
  const preambleEnd = byOffset.length > 0 ? byOffset[0].localHeaderOffset : cdOffset;
  return { preamble: buf.subarray(0, preambleEnd), entries, comment };
}

/** Reads the uncompressed payload of a single parsed ZIP entry. */
export function readZipEntry(entry) {
  const lh = entry.localSlice;
  const nameLen = lh.readUInt16LE(26);
  const extraLen = lh.readUInt16LE(28);
  const dataStart = 30 + nameLen + extraLen;
  const raw = lh.subarray(dataStart, dataStart + entry.compressedSize);
  if (entry.method === 0) return Buffer.from(raw);
  if (entry.method === 8) return inflateRawSync(raw);
  throw new Error(`unsupported compression method ${entry.method} for ${entry.name}`);
}

/** Validates that a Velopack macOS `.nupkg` holds `lib/app/Contents/Info.plist` (matching UpdateMac `bundle.rs`). */
export function findAppPrefix(entries) {
  const matches = entries.filter((e) => e.name === "lib/app/Contents/Info.plist");
  if (matches.length !== 1) {
    throw new Error(`expected exactly one lib/app/Contents/Info.plist entry, found ${matches.length}`);
  }
  return "lib/app/";
}

function buildEntryBuffers(name, data, mtime = new Date()) {
  const nameBuf = Buffer.from(name, "utf8");
  const compressed = deflateRawSync(data);
  const checksum = crc32(data) >>> 0;
  const { dosTime, dosDate } = dosDateTime(mtime);

  const localHeader = Buffer.alloc(30 + nameBuf.length);
  localHeader.writeUInt32LE(SIG_LOCAL, 0);
  localHeader.writeUInt16LE(VPK_VERSION_NEEDED, 4);
  localHeader.writeUInt16LE(FLAG_UTF8, 6);
  localHeader.writeUInt16LE(8, 8); // Deflate
  localHeader.writeUInt16LE(dosTime, 10);
  localHeader.writeUInt16LE(dosDate, 12);
  localHeader.writeUInt32LE(checksum, 14);
  localHeader.writeUInt32LE(compressed.length, 18);
  localHeader.writeUInt32LE(data.length, 22);
  localHeader.writeUInt16LE(nameBuf.length, 26);
  localHeader.writeUInt16LE(0, 28);
  nameBuf.copy(localHeader, 30);

  const cdHeader = Buffer.alloc(46 + nameBuf.length);
  cdHeader.writeUInt32LE(SIG_CENTRAL, 0);
  cdHeader.writeUInt16LE(VPK_VERSION_MADE_BY, 4);
  cdHeader.writeUInt16LE(VPK_VERSION_NEEDED, 6);
  cdHeader.writeUInt16LE(FLAG_UTF8, 8);
  cdHeader.writeUInt16LE(8, 10);
  cdHeader.writeUInt16LE(dosTime, 12);
  cdHeader.writeUInt16LE(dosDate, 14);
  cdHeader.writeUInt32LE(checksum, 16);
  cdHeader.writeUInt32LE(compressed.length, 20);
  cdHeader.writeUInt32LE(data.length, 24);
  cdHeader.writeUInt16LE(nameBuf.length, 28);
  cdHeader.writeUInt16LE(0, 30);
  cdHeader.writeUInt16LE(0, 32);
  cdHeader.writeUInt16LE(0, 34);
  cdHeader.writeUInt16LE(0, 36);
  cdHeader.writeUInt32LE(UNIX_REGULAR_0644, 38);
  cdHeader.writeUInt32LE(0, 42); // offset filled when assembling
  nameBuf.copy(cdHeader, 46);

  return { localSlice: Buffer.concat([localHeader, compressed]), cdRecord: cdHeader };
}

/** Returns `{ buffer, entryName }` with `<appPrefix>Contents/CodeResources` injected/replaced byte-cleanly. */
export function injectTicketIntoNupkgBuffer(nupkgBuf, ticketBuf, mtime = new Date()) {
  if (!Buffer.isBuffer(ticketBuf) || ticketBuf.length === 0) {
    throw new Error("ticket (Contents/CodeResources) must be non-empty");
  }
  const zip = parseZip(nupkgBuf);
  const appPrefix = findAppPrefix(zip.entries);
  const entryName = `${appPrefix}Contents/CodeResources`;

  const kept = zip.entries.filter((e) => e.name !== entryName);
  const added = buildEntryBuffers(entryName, ticketBuf, mtime);

  const localParts = [];
  const cdParts = [];
  let offset = 0;

  if (zip.preamble.length > 0) {
    localParts.push(zip.preamble);
    offset += zip.preamble.length;
  }

  // Emit kept entries in their original central-directory order, updating only localHeaderOffset.
  for (const e of kept) {
    const cdCopy = Buffer.from(e.cdRecord);
    cdCopy.writeUInt32LE(offset, 42);
    localParts.push(e.localSlice);
    cdParts.push(cdCopy);
    offset += e.localSlice.length;
  }

  added.cdRecord.writeUInt32LE(offset, 42);
  localParts.push(added.localSlice);
  cdParts.push(added.cdRecord);
  offset += added.localSlice.length;

  const totalEntries = kept.length + 1;
  if (totalEntries >= 0xffff || offset >= 0xffffffff) {
    throw new Error("updated archive exceeds standard 32-bit ZIP limits");
  }
  const cdBuf = Buffer.concat(cdParts);
  if (cdBuf.length >= 0xffffffff) {
    throw new Error("updated central directory exceeds standard 32-bit ZIP limits");
  }

  const eocd = Buffer.alloc(22 + zip.comment.length);
  eocd.writeUInt32LE(SIG_EOCD, 0);
  eocd.writeUInt16LE(0, 4);
  eocd.writeUInt16LE(0, 6);
  eocd.writeUInt16LE(totalEntries, 8);
  eocd.writeUInt16LE(totalEntries, 10);
  eocd.writeUInt32LE(cdBuf.length, 12);
  eocd.writeUInt32LE(offset, 16);
  eocd.writeUInt16LE(zip.comment.length, 20);
  zip.comment.copy(eocd, 22);

  return { buffer: Buffer.concat([...localParts, cdBuf, eocd]), entryName };
}

/** Updates `releases.<ch>.json`, `assets.<ch>.json` and `RELEASES-<ch>` for `nupkgFileName`. */
export function updateManifests({ nupkgFileName, sha1, sha256, size, feedPath, assetsPath, releasesPath }) {
  // 1. releases.<channel>.json
  const feed = JSON.parse(readFileSync(feedPath, "utf8"));
  if (!feed || !Array.isArray(feed.Assets)) throw new Error(`${feedPath}: missing Assets array`);
  const feedMatches = feed.Assets.filter((a) => a && a.FileName === nupkgFileName);
  if (feedMatches.length !== 1) {
    throw new Error(`${feedPath}: expected 1 entry for ${nupkgFileName}, found ${feedMatches.length}`);
  }
  feedMatches[0].SHA1 = sha1;
  feedMatches[0].SHA256 = sha256;
  feedMatches[0].Size = size;
  writeAtomic(feedPath, JSON.stringify(feed));

  // 2. assets.<channel>.json
  const assets = JSON.parse(readFileSync(assetsPath, "utf8"));
  if (!Array.isArray(assets)) throw new Error(`${assetsPath}: expected JSON array`);
  const assetMatches = assets.filter((a) => a && (a.RelativeFileName ?? a.FileName) === nupkgFileName);
  if (assetMatches.length !== 1) {
    throw new Error(`${assetsPath}: expected 1 entry for ${nupkgFileName}, found ${assetMatches.length}`);
  }
  if ("SHA1" in assetMatches[0]) assetMatches[0].SHA1 = sha1;
  if ("SHA256" in assetMatches[0]) assetMatches[0].SHA256 = sha256;
  if ("Size" in assetMatches[0]) assetMatches[0].Size = size;
  writeAtomic(assetsPath, JSON.stringify(assets, null, 2) + "\n");

  // 3. RELEASES-<channel>
  const rawReleases = readFileSync(releasesPath, "utf8");
  const hasBom = rawReleases.startsWith("\uFEFF");
  const body = hasBom ? rawReleases.slice(1) : rawReleases;
  const eol = body.includes("\r\n") ? "\r\n" : "\n";
  const trailingEol = body.endsWith("\r\n") || body.endsWith("\n");
  const lines = body.replace(/(?:\r?\n)+$/, "").split(/\r?\n/);
  let matched = 0;
  const updated = lines.map((line) => {
    const m = /^([0-9a-fA-F]{40})(\s+)(\S+)(\s+)(\d+)$/.exec(line);
    if (!m) throw new Error(`${releasesPath}: invalid line ${JSON.stringify(line)}`);
    if (m[3] === nupkgFileName) {
      matched++;
      return `${sha1}${m[2]}${nupkgFileName}${m[4]}${size}`;
    }
    return line;
  });
  if (matched !== 1) {
    throw new Error(`${releasesPath}: expected 1 line for ${nupkgFileName}, found ${matched}`);
  }
  writeAtomic(releasesPath, `${hasBom ? "\uFEFF" : ""}${updated.join(eol)}${trailingEol ? eol : ""}`);
}

/** Verifies `.nupkg` ticket entry (when `ticketPath` given) and all three manifests against `.nupkg` bytes. */
export function verifyStapledNupkg({ nupkgPath, ticketPath, feedPath, assetsPath, releasesPath }) {
  const nupkgBuf = readFileSync(nupkgPath);
  const nupkgFileName = basename(nupkgPath);
  const actualSha1 = sha1Upper(nupkgBuf);
  const actualSha256 = sha256Upper(nupkgBuf);
  const actualSize = nupkgBuf.length;

  const zip = parseZip(nupkgBuf);
  const appPrefix = findAppPrefix(zip.entries);
  const entryName = `${appPrefix}Contents/CodeResources`;
  const ticketEntries = zip.entries.filter((e) => e.name === entryName);
  if (ticketEntries.length !== 1) {
    throw new Error(`${nupkgPath}: expected 1 ${entryName} entry, found ${ticketEntries.length}`);
  }
  const embedded = readZipEntry(ticketEntries[0]);
  if (embedded.length === 0) throw new Error(`${nupkgPath}: ${entryName} is empty`);
  if (ticketPath) {
    const expected = readFileSync(ticketPath);
    if (!embedded.equals(expected)) {
      throw new Error(`${nupkgPath}: ${entryName} bytes do not match ${ticketPath}`);
    }
  }

  const feed = JSON.parse(readFileSync(feedPath, "utf8"));
  const feedMatches = (feed?.Assets ?? []).filter((a) => a && a.FileName === nupkgFileName);
  if (feedMatches.length !== 1) throw new Error(`${feedPath}: missing unique entry for ${nupkgFileName}`);
  const f = feedMatches[0];
  if (f.SHA1 !== actualSha1 || f.SHA256 !== actualSha256 || f.Size !== actualSize) {
    throw new Error(
      `${feedPath}: mismatch for ${nupkgFileName} (got SHA1=${f.SHA1} SHA256=${f.SHA256} Size=${f.Size}, ` +
        `actual SHA1=${actualSha1} SHA256=${actualSha256} Size=${actualSize})`,
    );
  }

  const assets = JSON.parse(readFileSync(assetsPath, "utf8"));
  if (!Array.isArray(assets)) throw new Error(`${assetsPath}: expected JSON array`);
  const assetMatches = assets.filter((a) => a && (a.RelativeFileName ?? a.FileName) === nupkgFileName);
  if (assetMatches.length !== 1) throw new Error(`${assetsPath}: missing unique entry for ${nupkgFileName}`);
  const a = assetMatches[0];
  if ("SHA1" in a && a.SHA1 !== actualSha1) throw new Error(`${assetsPath}: SHA1 mismatch`);
  if ("SHA256" in a && a.SHA256 !== actualSha256) throw new Error(`${assetsPath}: SHA256 mismatch`);
  if ("Size" in a && a.Size !== actualSize) throw new Error(`${assetsPath}: Size mismatch`);

  const rawReleases = readFileSync(releasesPath, "utf8").replace(/^\uFEFF/, "").replace(/(?:\r?\n)+$/, "");
  const lines = rawReleases.split(/\r?\n/);
  let matched = 0;
  for (const line of lines) {
    const m = /^([0-9a-fA-F]{40})\s+(\S+)\s+(\d+)$/.exec(line);
    if (!m) throw new Error(`${releasesPath}: invalid line ${JSON.stringify(line)}`);
    if (m[2] === nupkgFileName) {
      if (m[1] !== actualSha1 || Number(m[3]) !== actualSize) {
        throw new Error(`${releasesPath}: mismatch for ${nupkgFileName} (got ${m[1]} ${m[3]}, actual ${actualSha1} ${actualSize})`);
      }
      matched++;
    }
  }
  if (matched !== 1) throw new Error(`${releasesPath}: missing unique line for ${nupkgFileName}`);

  return { entryName, sha1: actualSha1, sha256: actualSha256, size: actualSize };
}

/** Injects `ticketPath` into `nupkgPath` in-place (atomically) and updates all three manifests. */
export function stapleNupkg({ nupkgPath, ticketPath, feedPath, assetsPath, releasesPath }) {
  const nupkgBuf = readFileSync(nupkgPath);
  const ticketBuf = readFileSync(ticketPath);
  const mtime = statSync(ticketPath).mtime;
  const { buffer, entryName } = injectTicketIntoNupkgBuffer(nupkgBuf, ticketBuf, mtime);
  writeAtomic(nupkgPath, buffer);
  const sha1 = sha1Upper(buffer);
  const sha256 = sha256Upper(buffer);
  const size = buffer.length;
  updateManifests({
    nupkgFileName: basename(nupkgPath),
    sha1,
    sha256,
    size,
    feedPath,
    assetsPath,
    releasesPath,
  });
  return { entryName, sha1, sha256, size };
}

function parseCli(argv) {
  const opts = { verify: false };
  const valueFlags = new Set(["--nupkg", "--ticket", "--feed", "--assets", "--releases"]);
  for (let i = 0; i < argv.length; i++) {
    const flag = argv[i];
    if (flag === "--verify") {
      opts.verify = true;
      continue;
    }
    if (!valueFlags.has(flag)) throw new Error(`unknown argument: ${flag}`);
    const val = argv[++i];
    if (!val || val.startsWith("--")) throw new Error(`${flag} requires a value`);
    opts[flag.slice(2)] = val;
  }
  for (const req of ["nupkg", "feed", "assets", "releases"]) {
    if (!opts[req]) throw new Error(`--${req} is required`);
  }
  if (!opts.verify && !opts.ticket) throw new Error("--ticket is required unless --verify is set");
  return opts;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  try {
    const opts = parseCli(process.argv.slice(2));
    const params = {
      nupkgPath: opts.nupkg,
      ticketPath: opts.ticket,
      feedPath: opts.feed,
      assetsPath: opts.assets,
      releasesPath: opts.releases,
    };
    const res = opts.verify ? verifyStapledNupkg(params) : stapleNupkg(params);
    const verb = opts.verify ? "verified" : "stapled";
    console.log(`staple-nupkg: ${verb} ${basename(opts.nupkg)} (${res.entryName}, ${res.size} bytes, SHA1=${res.sha1}, SHA256=${res.sha256})`);
  } catch (err) {
    console.error(`staple-nupkg: ${err.message}`);
    process.exit(1);
  }
}
