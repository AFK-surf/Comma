// SFDELTA1 delta encoder, applier, and raw-package helpers for Comma's Pion desktop releases.
// Matches Invar's C99 applier (`packages/host/native/update_delta.h` in AFK-surf/invar) byte for byte.
//
// Format (little-endian):
//   "SFDELTA1"; u32 n_files, n × { u16 len; utf8 path }; u32 n_inflate (0); u64 old_size;
//   32 bytes old_sha256; u32 n_deflate (0); u64 made_size;
//   chunks { u32 raw_len (<= 1 MiB); u32 packed_len; raw deflate }, ended by { 0, 0 }.
//
// CLI:
//   node delta.mjs raw <archive.tar.gz|archive.zip> <out>
import { execFile, execFileSync, spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import {
  accessSync,
  constants as fsConstants,
  existsSync,
  mkdtempSync,
  readFileSync,
  renameSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { promisify } from "node:util";
import { crc32 as zlibCrc32, deflateRaw, deflateRawSync, gunzipSync, inflateRawSync } from "node:zlib";

const execFileAsync = promisify(execFile);
const deflateRawAsync = promisify(deflateRaw);

export const MAGIC = Buffer.from("SFDELTA1");
export const CHUNK = 1 << 20;
export const WINDOW = 256;
export const BLOCK = 256;
export const PREFIXED_FROM = 1 << 20;

const TWO32 = 4294967296;
const HASH = 0x01000193;
const PREFIXES = 1 << 24;
const WHOLE_ENOUGH = 1 / 8;
const END = Buffer.alloc(8);
const utf8 = new TextDecoder("utf-8", { fatal: true });

const sha256 = (b) => createHash("sha256").update(b).digest("hex");

// Fallback IEEE CRC-32 if running on Node < 22.2 without zlib.crc32.
let crcTable;
function crc32(buf) {
  if (typeof zlibCrc32 === "function") return zlibCrc32(buf) >>> 0;
  if (!crcTable) {
    crcTable = new Uint32Array(256);
    for (let i = 0; i < 256; i++) {
      let c = i;
      for (let k = 0; k < 8; k++) c = (c & 1) ? (0xedb88320 ^ (c >>> 1)) : (c >>> 1);
      crcTable[i] = c >>> 0;
    }
  }
  let c = 0xffffffff;
  for (let i = 0; i < buf.length; i++) c = crcTable[(c ^ buf[i]) & 0xff] ^ (c >>> 8);
  return (c ^ 0xffffffff) >>> 0;
}

// --- header & validation ---

export function checkPath(path) {
  const bad =
    path === "" ||
    path.startsWith("/") ||
    /^[A-Za-z]:/.test(path) ||
    path.includes("\\") ||
    path.includes("\0") ||
    path.split("/").some((part) => part === "" || part === "." || part === "..");
  if (bad) throw new Error(`the delta names a path an applier refuses: ${JSON.stringify(path)}`);
}

function putI64(b, at, v) {
  const hi = Math.floor(v / TWO32);
  b.writeUInt32LE(v - hi * TWO32, at);
  b.writeInt32LE(hi, at + 4);
}

export function encodeHeader(h) {
  const parts = [MAGIC];
  const u32 = (v) => {
    const b = Buffer.alloc(4);
    b.writeUInt32LE(v);
    parts.push(b);
  };
  const u64 = (v) => {
    const b = Buffer.alloc(8);
    putI64(b, 0, v);
    parts.push(b);
  };
  const ranges = (list) => {
    u32(list.length);
    for (const r of list) {
      u64(r.at);
      u64(r.len);
    }
  };
  u32(h.files.length);
  for (const f of h.files) {
    checkPath(f);
    const name = Buffer.from(f, "utf8");
    if (name.length > 0xffff) throw new Error(`a path too long for a delta: ${f}`);
    const len = Buffer.alloc(2);
    len.writeUInt16LE(name.length);
    parts.push(len, name);
  }
  ranges(h.inflate ?? []);
  u64(h.oldSize);
  parts.push(Buffer.from(h.oldSha256, "hex"));
  ranges(h.deflate ?? []);
  u64(h.madeSize);
  return Buffer.concat(parts);
}

export function parseHeader(d) {
  if (d.length < 8 || !d.subarray(0, 8).equals(MAGIC)) throw new Error("not a delta (bad magic)");
  let p = 8;
  const need = (n) => {
    if (p + n > d.length) throw new Error("the delta's header is cut short");
  };
  const u32 = () => {
    need(4);
    p += 4;
    return d.readUInt32LE(p - 4);
  };
  const u64 = () => {
    need(8);
    const hi = d.readUInt32LE(p + 4);
    if (hi > 0x1fffff) throw new Error("the delta's header has a number too large");
    p += 8;
    return hi * TWO32 + d.readUInt32LE(p - 8);
  };
  const ranges = (what) => {
    const list = [];
    for (let n = u32(), end = 0; n > 0; n--) {
      const r = { at: u64(), len: u64() };
      if (r.at < end) throw new Error(`the delta's ${what} ranges are not ascending`);
      end = r.at + r.len;
      list.push(r);
    }
    return list;
  };
  const files = [];
  for (let n = u32(); n > 0; n--) {
    need(2);
    const len = d.readUInt16LE(p);
    p += 2;
    need(len);
    let path;
    try {
      path = utf8.decode(d.subarray(p, p + len));
    } catch {
      throw new Error("the delta names a path that is not UTF-8");
    }
    checkPath(path);
    files.push(path);
    p += len;
  }
  const inflate = ranges("inflate");
  const oldSize = u64();
  need(32);
  const oldSha256 = d.toString("hex", p, p + 32);
  p += 32;
  const deflate = ranges("deflate");
  const madeSize = u64();
  if (files.length && inflate.length) throw new Error("the delta names both files and an apk's ranges");
  if (deflate.length && deflate[deflate.length - 1].at + deflate[deflate.length - 1].len > madeSize) {
    throw new Error("the delta's deflate ranges go past made_size");
  }
  return { files, inflate, oldSize, oldSha256, deflate, madeSize, payload: p };
}

// --- applying ---

function chunks(d, start) {
  let at = start;
  let buf = Buffer.alloc(0);
  let pos = 0;
  const next = () => {
    if (at + 8 > d.length) throw new Error("the delta has no end chunk");
    const raw = d.readUInt32LE(at);
    const packed = d.readUInt32LE(at + 4);
    at += 8;
    if (raw === 0) {
      if (packed !== 0 || at !== d.length) throw new Error("the delta goes on after its end chunk");
      return false;
    }
    if (raw > CHUNK) throw new Error(`a chunk of ${raw} bytes, more than ${CHUNK}`);
    if (at + packed > d.length) throw new Error("the delta has no end chunk (a chunk is cut short)");
    try {
      buf = inflateRawSync(d.subarray(at, at + packed), { maxOutputLength: raw });
    } catch {
      throw new Error("a chunk does not inflate to its raw_len");
    }
    if (buf.length !== raw) throw new Error("a chunk does not inflate to its raw_len");
    at += packed;
    pos = 0;
    return true;
  };
  return {
    take(max) {
      while (pos === buf.length) if (!next()) throw new Error("the delta's stream ends early");
      return Math.min(max, buf.length - pos);
    },
    get buf() {
      return buf;
    },
    get pos() {
      return pos;
    },
    skip(n) {
      pos += n;
    },
    end() {
      if (pos !== buf.length || next()) throw new Error("the delta's stream goes on past made_size");
    },
  };
}

export function apply(h, old, d, sink) {
  if (old.length !== h.oldSize) throw new Error(`old blob size ${old.length} != header ${h.oldSize}`);
  if (sha256(old) !== h.oldSha256) throw new Error("old blob SHA-256 does not match delta header");
  if (h.deflate.length !== 0) throw new Error("deflate ranges are not supported for desktop tree deltas");
  const r = chunks(d, h.payload ?? parseHeader(d).payload);
  const out = Buffer.allocUnsafe(CHUNK);
  const ctrl = Buffer.alloc(24);
  const oldsize = old.length;
  const made = h.madeSize;
  let fill = 0;
  let o = 0;
  let p = 0;
  const room = () => {
    if (fill === CHUNK) {
      sink(out);
      fill = 0;
    }
    return CHUNK - fill;
  };
  const i64 = (at) => {
    const hi = ctrl.readInt32LE(at + 4);
    if (hi > 0x1fffff || hi < -0x200000) throw new Error("a record's number is too large");
    return hi * TWO32 + ctrl.readUInt32LE(at);
  };
  while (o < made) {
    for (let got = 0; got < 24; ) {
      const k = r.take(24 - got);
      r.buf.copy(ctrl, got, r.pos, r.pos + k);
      r.skip(k);
      got += k;
    }
    const x = i64(0);
    const y = i64(8);
    const z = i64(16);
    if (x < 0 || y < 0) throw new Error("a record with a negative length");
    if (x > made - o || y > made - o - x) throw new Error("a record goes past made_size");
    for (let left = x; left > 0; ) {
      const k = r.take(Math.min(left, room()));
      const b = r.buf;
      const s = r.pos;
      if (p >= 0 && p + k <= oldsize) {
        for (let i = 0; i < k; i++) out[fill + i] = (b[s + i] + old[p + i]) & 0xff;
      } else {
        for (let i = 0; i < k; i++) {
          out[fill + i] = (b[s + i] + (p + i >= 0 && p + i < oldsize ? old[p + i] : 0)) & 0xff;
        }
      }
      r.skip(k);
      fill += k;
      p += k;
      left -= k;
    }
    for (let left = y; left > 0; ) {
      const k = r.take(Math.min(left, room()));
      r.buf.copy(out, fill, r.pos, r.pos + k);
      r.skip(k);
      fill += k;
      left -= k;
    }
    o += x + y;
    p += z;
  }
  r.end();
  if (fill) sink(out.subarray(0, fill));
}

// --- SA-IS suffix array & JS bsdiff fallback ---

const starting = new WeakMap();

function prefixStarts(sorted) {
  const m = sorted.length;
  const starts = new Int32Array(PREFIXES + 1);
  for (let r = 0; r + 2 < m; r++) starts[((sorted[r] << 16) | (sorted[r + 1] << 8) | sorted[r + 2]) + 1]++;
  if (m >= 2) starts[((sorted[m - 2] << 16) | (sorted[m - 1] << 8)) + 1]++;
  if (m >= 1) starts[(sorted[m - 1] << 16) + 1]++;
  starts[0] = 1;
  for (let p = 1; p <= PREFIXES; p++) starts[p] += starts[p - 1];
  return starts;
}

function sais(s, n, upper, sa) {
  if (n === 0) return;
  if (n === 1) {
    sa[0] = 0;
    return;
  }
  if (n === 2) {
    if (s[0] < s[1]) {
      sa[0] = 0;
      sa[1] = 1;
    } else {
      sa[0] = 1;
      sa[1] = 0;
    }
    return;
  }
  const t = new Uint32Array((n + 31) >>> 5);
  for (let i = n - 2, next = 0; i >= 0; i--) {
    const a = s[i];
    const b = s[i + 1];
    next = a < b ? 1 : a > b ? 0 : next;
    if (next) t[i >>> 5] |= 1 << (i & 31);
  }
  const S = (i) => (t[i >>> 5] >>> (i & 31)) & 1;
  const sumL = new Int32Array(upper + 2);
  const sumS = new Int32Array(upper + 2);
  for (let i = 0; i < n; i++) {
    if (!S(i)) sumS[s[i]]++;
    else sumL[s[i] + 1]++;
  }
  for (let c = 0; c <= upper; c++) {
    sumS[c] += sumL[c];
    if (c < upper) sumL[c + 1] += sumS[c];
  }
  const buf = new Int32Array(upper + 2);
  const induce = (lms, m) => {
    sa.fill(-1, 0, n);
    buf.set(sumS);
    for (let i = 0; i < m; i++) {
      const d = lms[i];
      sa[buf[s[d]]++] = d;
    }
    buf.set(sumL);
    sa[buf[s[n - 1]]++] = n - 1;
    for (let i = 0; i < n; i++) {
      const v = sa[i];
      if (v >= 1 && !S(v - 1)) sa[buf[s[v - 1]]++] = v - 1;
    }
    buf.set(sumL);
    for (let i = n - 1; i >= 0; i--) {
      const v = sa[i];
      if (v >= 1 && S(v - 1)) sa[--buf[s[v - 1] + 1]] = v - 1;
    }
  };
  const isLms = (i) => i > 0 && S(i) === 1 && S(i - 1) === 0;
  let m = 0;
  for (let i = 1; i < n; i++) if (isLms(i)) m++;
  const lms = new Int32Array(m);
  for (let i = 1, k = 0; i < n; i++) if (isLms(i)) lms[k++] = i;
  induce(lms, m);
  if (m === 0) return;
  const sorted = new Int32Array(m);
  for (let i = 0, k = 0; i < n; i++) if (isLms(sa[i])) sorted[k++] = sa[i];
  let top = 0;
  sa[sorted[0] >>> 1] = 0;
  for (let i = 1; i < m; i++) {
    const l = sorted[i - 1];
    const r = sorted[i];
    let same = false;
    for (let d = 0; ; d++) {
      if (l + d === n || r + d === n || s[l + d] !== s[r + d]) break;
      if (d > 0) {
        const el = isLms(l + d);
        const er = isLms(r + d);
        if (el || er) {
          same = el && er;
          break;
        }
      }
    }
    if (!same) top++;
    sa[r >>> 1] = top;
  }
  const names = new Int32Array(m);
  for (let i = 0; i < m; i++) names[i] = sa[lms[i] >>> 1];
  const order = new Int32Array(m);
  if (top + 1 === m) for (let i = 0; i < m; i++) order[names[i]] = i;
  else sais(names, m, top, order);
  for (let i = 0; i < m; i++) sorted[i] = lms[order[i]];
  induce(sorted, m);
}

export function suffixArray(blob) {
  const I = new Int32Array(blob.length + 1);
  I[0] = blob.length;
  sais(blob, blob.length, 255, I.subarray(1));
  if (blob.length >= PREFIXED_FROM) starting.set(I, prefixStarts(blob));
  return I;
}

function wholeFiles(old, files, made) {
  const W = WINDOW;
  const out = [];
  if (made.length < W) return out;
  const hash = (b, at) => {
    let h = 0;
    for (let i = 0; i < W; i++) h = (Math.imul(h, HASH) + b[at + i]) | 0;
    return h;
  };
  let top = 1;
  for (let i = 0; i < W; i++) top = Math.imul(top, HASH);
  const bits = new Uint32Array(1 << 17);
  const byHash = new Map();
  for (const f of files) {
    if (f.len < W) continue;
    const h = hash(old, f.at);
    bits[h >>> 15] |= 1 << ((h >>> 10) & 31);
    const list = byHash.get(h);
    if (list) list.push(f);
    else byHash.set(h, [f]);
  }
  if (byHash.size === 0) return out;
  for (const list of byHash.values()) list.sort((a, b) => b.len - a.len || a.at - b.at);
  const view = Buffer.from(made.buffer, made.byteOffset, made.length);
  const oldView = Buffer.from(old.buffer, old.byteOffset, old.length);
  let p = 0;
  let h = hash(made, 0);
  for (;;) {
    let found = null;
    if (bits[h >>> 15] & (1 << ((h >>> 10) & 31))) {
      const list = byHash.get(h);
      if (list) {
        for (const f of list) {
          if (p + f.len <= made.length && view.compare(oldView, f.at, f.at + f.len, p, p + f.len) === 0) {
            found = f;
            break;
          }
        }
      }
    }
    if (found) {
      out.push({ made: p, old: found.at, len: found.len });
      p += found.len;
      if (p + W > made.length) break;
      h = hash(made, p);
    } else {
      if (p + W >= made.length) break;
      h = (Math.imul(h, HASH) - Math.imul(made[p], top) + made[p + W]) | 0;
      p++;
    }
  }
  return out;
}

function sameBlocks(old, made, runs) {
  const B = BLOCK;
  const out = [];
  if (made.length < B || old.length < B) return runs;
  const hash = (b, at) => {
    let h = 0;
    for (let i = 0; i < B; i++) h = (Math.imul(h, HASH) + b[at + i]) | 0;
    return h;
  };
  let top = 1;
  for (let i = 0; i < B; i++) top = Math.imul(top, HASH);
  const bits = new Uint32Array(1 << 17);
  const first = new Map();
  for (let at = 0; at + B <= old.length; at += B) {
    let flat = true;
    for (let i = 1; i < B && flat; i++) flat = old[at + i] === old[at];
    if (flat) continue;
    const h = hash(old, at);
    if (first.has(h)) continue;
    first.set(h, at);
    bits[h >>> 15] |= 1 << ((h >>> 10) & 31);
  }
  const view = Buffer.from(made.buffer, made.byteOffset, made.length);
  const oldView = Buffer.from(old.buffer, old.byteOffset, old.length);
  const look = (from, to) => {
    let p = from;
    if (to - p < B) return;
    let h = hash(made, p);
    for (;;) {
      const o = bits[h >>> 15] & (1 << ((h >>> 10) & 31)) ? first.get(h) : undefined;
      if (o !== undefined && view.compare(oldView, o, o + B, p, p + B) === 0) {
        let back = 0;
        const most = Math.min(p - from, o);
        while (back < most && made[p - back - 1] === old[o - back - 1]) back++;
        let len = B;
        const ahead = Math.min(to - p, old.length - o);
        while (len < ahead && made[p + len] === old[o + len]) len++;
        out.push({ made: p - back, old: o - back, len: back + len });
        p += len;
        if (p + B > to) return;
        h = hash(made, p);
      } else {
        if (p + B >= to) return;
        h = (Math.imul(h, HASH) - Math.imul(made[p], top) + made[p + B]) | 0;
        p++;
      }
    }
  };
  let at = 0;
  for (const r of runs) {
    look(at, r.made);
    out.push(r);
    at = r.made + r.len;
  }
  look(at, made.length);
  return out;
}

function outside(size, runs) {
  const taken = runs.map((r) => [r.old, r.old + r.len]).sort((a, b) => a[0] - b[0] || a[1] - b[1]);
  const gaps = [];
  let o = 0;
  let m = 0;
  for (const [start, end] of [...taken, [size, size]]) {
    if (start > o) {
      gaps.push([o, start]);
      m += start - o;
    }
    o = Math.max(o, end);
  }
  return { gaps, m };
}

function sparseSuffixArray(old, runs) {
  const { gaps, m } = outside(old.length, runs);
  const reduced = new Uint8Array(m);
  const at = new Int32Array(m);
  let r = 0;
  for (const [start, end] of gaps) {
    reduced.set(old.subarray(start, end), r);
    for (let i = start; i < end; i++) at[r++] = i;
  }
  const I = new Int32Array(m + 1);
  I[0] = old.length;
  sais(reduced, m, 255, I.subarray(1));
  for (let i = 1; i <= m; i++) I[i] = at[I[i]];
  if (m >= PREFIXED_FROM) starting.set(I, prefixStarts(reduced));
  return I;
}

function chunker() {
  const parts = [];
  const buf = Buffer.allocUnsafe(CHUNK);
  const ctrl = Buffer.alloc(24);
  let fill = 0;
  const flush = () => {
    if (fill === 0) return;
    const packed = deflateRawSync(buf.subarray(0, fill), { level: 6 });
    const head = Buffer.alloc(8);
    head.writeUInt32LE(fill, 0);
    head.writeUInt32LE(packed.length, 4);
    parts.push(head, packed);
    fill = 0;
  };
  const extra = (from, at, n) => {
    for (let done = 0; done < n; ) {
      const k = Math.min(n - done, CHUNK - fill);
      buf.set(from.subarray(at + done, at + done + k), fill);
      fill += k;
      done += k;
      if (fill === CHUNK) flush();
    }
  };
  return {
    record(x, y, z) {
      putI64(ctrl, 0, x);
      putI64(ctrl, 8, y);
      putI64(ctrl, 16, z);
      extra(ctrl, 0, 24);
    },
    diff(made, s, old, o, n) {
      for (let done = 0; done < n; ) {
        const k = Math.min(n - done, CHUNK - fill);
        for (let i = 0; i < k; i++) buf[fill + i] = (made[s + done + i] - old[o + done + i]) & 0xff;
        fill += k;
        done += k;
        if (fill === CHUNK) flush();
      }
    },
    extra,
    end() {
      flush();
      return parts;
    },
  };
}

function bsdiff(old, made, I = suffixArray(old), known = []) {
  const oldsize = old.length;
  const newsize = made.length;
  const out = chunker();
  const starts = starting.get(I);
  let pos = 0;
  const matchlen = (o, s) => {
    const n = Math.min(oldsize - o, newsize - s);
    let i = 0;
    while (i < n && old[o + i] === made[s + i]) i++;
    return i;
  };
  const below = (o, s) => {
    const n = Math.min(oldsize - o, newsize - s);
    const quick = Math.min(n, 32);
    for (let i = 0; i < quick; i++) if (old[o + i] !== made[s + i]) return old[o + i] < made[s + i];
    return n > quick && old.compare(made, s + quick, s + n, o + quick, o + n) < 0;
  };
  let k = 0;
  const search = (scan) => {
    while (k < known.length && known[k].made + known[k].len <= scan) k++;
    const run = known[k];
    if (run && run.made <= scan) {
      pos = run.old + (scan - run.made);
      const n = run.made + run.len - scan;
      return n + matchlen(pos + n, scan + n);
    }
    let st = 0;
    let en = I.length - 1;
    if (starts && scan + 3 <= newsize) {
      const p = (made[scan] << 16) | (made[scan + 1] << 8) | made[scan + 2];
      st = starts[p] - 1;
      en = Math.min(starts[p + 1], I.length - 1);
    }
    while (en - st >= 2) {
      const x = st + ((en - st) >> 1);
      if (below(I[x], scan)) st = x;
      else en = x;
    }
    const x = matchlen(I[st], scan);
    const y = matchlen(I[en], scan);
    if (x > y) {
      pos = I[st];
      return x;
    }
    pos = I[en];
    return y;
  };
  const at = (i) => (i >= 0 && i < oldsize ? old[i] : -1);
  let scan = 0;
  let len = 0;
  let lastscan = 0;
  let lastpos = 0;
  let lastoffset = 0;
  while (scan < newsize) {
    let oldscore = 0;
    let scsc = (scan += len);
    for (; scan < newsize; scan++) {
      len = search(scan);
      for (; scsc < scan + len; scsc++) if (at(scsc + lastoffset) === made[scsc]) oldscore++;
      if ((len === oldscore && len !== 0) || len > oldscore + 8) break;
      if (at(scan + lastoffset) === made[scan]) oldscore--;
    }
    if (len === oldscore && scan !== newsize) continue;
    let s = 0;
    let Sf = 0;
    let lenf = 0;
    for (let i = 0; lastscan + i < scan && lastpos + i < oldsize; ) {
      if (old[lastpos + i] === made[lastscan + i]) s++;
      i++;
      if (s * 2 - i > Sf * 2 - lenf) {
        Sf = s;
        lenf = i;
      }
    }
    let lenb = 0;
    if (scan < newsize) {
      let Sb = 0;
      s = 0;
      for (let i = 1; scan >= lastscan + i && pos >= i; i++) {
        if (old[pos - i] === made[scan - i]) s++;
        if (s * 2 - i > Sb * 2 - lenb) {
          Sb = s;
          lenb = i;
        }
      }
    }
    if (lastscan + lenf > scan - lenb) {
      const overlap = lastscan + lenf - (scan - lenb);
      let Ss = 0;
      let lens = 0;
      s = 0;
      for (let i = 0; i < overlap; i++) {
        if (made[lastscan + lenf - overlap + i] === old[lastpos + lenf - overlap + i]) s++;
        if (made[scan - lenb + i] === old[pos - lenb + i]) s--;
        if (s > Ss) {
          Ss = s;
          lens = i + 1;
        }
      }
      lenf += lens - overlap;
      lenb -= lens;
    }
    const y = scan - lenb - (lastscan + lenf);
    out.record(lenf, y, pos - lenb - (lastpos + lenf));
    out.diff(made, lastscan, old, lastpos, lenf);
    out.extra(made, lastscan + lenf, y);
    lastscan = scan - lenb;
    lastpos = pos - lenb;
    lastoffset = pos - scan;
  }
  return out.end();
}

// --- native C accelerator (delta-fast.c) ---

const fastSource = fileURLToPath(new URL("./delta-fast.c", import.meta.url));
const nativeBins = new Map();
let nativeFailed = false;
export let lastMaker = null;

export function compilerFailure({ error, signal, status, stderr }) {
  if (status === 0) return null;
  if (error) return error.message;
  const reason = signal ? `cc signal=${signal} status=${status}` : `cc status=${status}`;
  const diagnostic = (stderr ?? "").split("\n").map((line) => line.trim())
    .find((line) => /(?:^|:\s*)(?:fatal\s+)?error(?:\s+[A-Z]+\d+)?:/i.test(line));
  return diagnostic ? `${reason}: ${diagnostic}` : reason;
}

export function ensureNativeDelta(cacheDir) {
  if (process.env.COMMA_DELTA_JS === "1") return null;
  const given = process.env.COMMA_DELTA_FAST_BIN;
  if (given) {
    try {
      accessSync(given, fsConstants.X_OK);
      return given;
    } catch {
      /* compile below */
    }
  }
  if (!existsSync(fastSource)) return null;
  const isWin = process.platform === "win32";
  const dir = cacheDir ?? tmpdir();
  if (nativeBins.has(dir)) return nativeBins.get(dir);
  const hash = sha256(readFileSync(fastSource)).slice(0, 16);
  const bin = join(dir, isWin ? `comma-delta-fast-${hash}.exe` : `comma-delta-fast-${hash}`);
  let found = bin;
  if (!existsSync(bin)) {
    const tmp = `${bin}.tmp.${process.pid}`;
    let r;
    if (isWin) {
      const compiler = process.env.CC || (existsSync("C:/Program Files/LLVM/bin/clang.exe") ? "C:/Program Files/LLVM/bin/clang.exe" : "clang");
      r = spawnSync(compiler, ["-O3", "-std=c11", "-DDELTA_NO_ZLIB", "-o", tmp, fastSource], { encoding: "utf8" });
    } else {
      const cc = (flags) => spawnSync("cc", ["-O3", "-std=c11", ...flags, "-o", tmp, fastSource], { encoding: "utf8" });
      r = cc(["-DDELTA_PTHREAD", "-pthread", "-lz"]);
      if (r.status !== 0) r = cc(["-DDELTA_PTHREAD", "-DDELTA_DLOPEN_ZLIB", "-pthread", "-ldl"]);
      if (r.status !== 0) r = cc(["-lz"]);
      if (r.status !== 0) r = cc(["-DDELTA_DLOPEN_ZLIB", "-ldl"]);
    }
    if (isWin && process.env.GITHUB_ACTIONS) {
      console.error(`delta: compiler status=${r.status} signal=${r.signal ?? "none"}`);
    }
    const why = compilerFailure(r);
    if (why === null) {
      try {
        renameSync(tmp, bin);
      } catch {
        // Another parallel process may have atomically placed the same content-addressed binary.
        rmSync(tmp, { force: true });
        if (!existsSync(bin)) found = null;
      }
    } else {
      rmSync(tmp, { force: true });
      console.error(`delta: delta-fast.c not compiled (${why}): falling back to JS`);
      found = null;
    }
  }
  nativeBins.set(dir, found);
  return found;
}

function packRawChunkFramesSync(raw) {
  const parts = [];
  for (let p = 0; p < raw.length; ) {
    if (p + 4 > raw.length) throw new Error("raw chunk frame cut short");
    const rawLen = raw.readUInt32LE(p);
    p += 4;
    if (rawLen === 0 || rawLen > CHUNK || p + rawLen > raw.length) throw new Error("invalid raw chunk frame");
    const packed = deflateRawSync(raw.subarray(p, p + rawLen), { level: 6 });
    const head = Buffer.alloc(8);
    head.writeUInt32LE(rawLen, 0);
    head.writeUInt32LE(packed.length, 4);
    parts.push(head, packed);
    p += rawLen;
  }
  return Buffer.concat(parts);
}

async function packRawChunkFramesAsync(raw) {
  const slices = [];
  for (let p = 0; p < raw.length; ) {
    if (p + 4 > raw.length) throw new Error("raw chunk frame cut short");
    const rawLen = raw.readUInt32LE(p);
    p += 4;
    if (rawLen === 0 || rawLen > CHUNK || p + rawLen > raw.length) throw new Error("invalid raw chunk frame");
    slices.push(raw.subarray(p, p + rawLen));
    p += rawLen;
  }
  const packedList = await Promise.all(slices.map((s) => deflateRawAsync(s, { level: 6 })));
  const parts = [];
  for (let i = 0; i < slices.length; i++) {
    const head = Buffer.alloc(8);
    head.writeUInt32LE(slices[i].length, 0);
    head.writeUInt32LE(packedList[i].length, 4);
    parts.push(head, packedList[i]);
  }
  return Buffer.concat(parts);
}

function prepNativeFiles(old, made, oldFiles, madeFile, verify) {
  const dir = mkdtempSync(join(tmpdir(), "comma-delta-fast-"));
  const list = oldFiles ?? [];
  const filesBin = Buffer.alloc(list.length * 8);
  list.forEach((f, i) => {
    filesBin.writeUInt32LE(f.at, i * 8);
    filesBin.writeUInt32LE(f.len, i * 8 + 4);
  });
  const oldPath = join(dir, "old");
  const filesPath = join(dir, "files");
  const outPath = join(dir, "out");
  let madePath = madeFile;
  writeFileSync(oldPath, old);
  writeFileSync(filesPath, filesBin);
  if (!madePath) {
    if (!made) throw new Error("made buffer or madeFile is required");
    madePath = join(dir, "made");
    writeFileSync(madePath, made);
  }
  const args =
    verify && process.platform !== "win32"
      ? ["--files", "--verify", oldPath, madePath, filesPath, outPath]
      : ["--files", oldPath, madePath, filesPath, outPath];
  return { dir, outPath, args };
}

function nativeChunksFiles(old, made, oldFiles, madeFile, verify = false) {
  const bin = ensureNativeDelta();
  if (!bin) return null;
  const { dir, outPath, args } = prepNativeFiles(old, made, oldFiles, madeFile, verify);
  try {
    execFileSync(bin, args, { stdio: ["ignore", "ignore", "pipe"] });
    const raw = readFileSync(outPath);
    return process.platform === "win32" ? { buf: packRawChunkFramesSync(raw), verified: false } : { buf: raw, verified: verify };
  } catch (e) {
    if (!nativeFailed) {
      const msg = e?.stderr?.toString().trim() || e?.message || String(e);
      console.error(`delta: delta-fast failed (${msg}): falling back to JS`);
    }
    nativeFailed = true;
    return null;
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

async function nativeChunksFilesAsync(old, made, oldFiles, madeFile, verify = false) {
  const bin = ensureNativeDelta();
  if (!bin) return null;
  const { dir, outPath, args } = prepNativeFiles(old, made, oldFiles, madeFile, verify);
  try {
    await execFileAsync(bin, args, { maxBuffer: 4 * 1024 * 1024 });
    const raw = readFileSync(outPath);
    return process.platform === "win32"
      ? { buf: await packRawChunkFramesAsync(raw), verified: false }
      : { buf: raw, verified: verify };
  } catch (e) {
    if (!nativeFailed) {
      const msg = e?.stderr?.toString().trim() || e?.message || String(e);
      console.error(`delta: delta-fast failed (${msg}): falling back to JS`);
    }
    nativeFailed = true;
    return null;
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

function expecting(want) {
  let o = 0;
  return {
    sink(b) {
      if (o + b.length > want.length || Buffer.compare(b, want.subarray(o, o + b.length)) !== 0) {
        throw new Error(`what the delta makes differs from the package at ${o}`);
      }
      o += b.length;
    },
    done() {
      if (o !== want.length) throw new Error(`the delta makes ${o} bytes, the package is ${want.length}`);
    },
  };
}

function makeDeltaJs(old, made, files, oldFiles, oldHash) {
  const head = encodeHeader({ files, inflate: [], oldSize: old.length, oldSha256: oldHash, deflate: [], madeSize: made.length });
  const runs = sameBlocks(old, made, oldFiles ? wholeFiles(old, oldFiles, made) : []);
  const covered = old.length - outside(old.length, runs).m;
  const body =
    covered > 0 && covered >= old.length * WHOLE_ENOUGH
      ? bsdiff(old, made, sparseSuffixArray(old, runs), runs)
      : bsdiff(old, made);
  return Buffer.concat([head, ...body, END]);
}

function verifyDeltaBuf(deltaBuf, files, old, oldHash, madeBuf, madeFile, madeSize, alreadyVerified) {
  const h = parseHeader(deltaBuf);
  if (h.files.join("\0") !== files.join("\0")) throw new Error("the delta's old files do not match");
  if (h.oldSize !== old.length || h.oldSha256 !== oldHash) throw new Error("the delta's old blob digest does not match");
  if (h.madeSize !== madeSize) throw new Error("the delta's made_size does not match");
  if (!alreadyVerified) {
    const target = madeBuf ?? readFileSync(madeFile);
    const want = expecting(target);
    apply(h, old, deltaBuf, want.sink);
    want.done();
  }
  return deltaBuf;
}

/**
 * Builds and self-verifies an SFDELTA1 delta from an installed file tree (`files`, `ranges`, `old`) to `madeBuf`
 * (or `madeFile` on disk), returning the verified delta Buffer.
 */
export function makeTreeDelta(files, ranges, old, madeBuf, madeFile) {
  const oldHash = sha256(old);
  const madeSize = madeBuf ? madeBuf.length : statSync(madeFile).size;
  const tryNative = old.length >= PREFIXED_FROM || process.env.COMMA_DELTA_FAST_FORCE === "1";
  const native = tryNative ? nativeChunksFiles(old, madeBuf ?? null, ranges, madeFile, true) : null;
  let deltaBuf;
  if (native) {
    lastMaker = "native";
    const head = encodeHeader({ files, inflate: [], oldSize: old.length, oldSha256: oldHash, deflate: [], madeSize });
    deltaBuf = Buffer.concat([head, native.buf, END]);
  } else {
    const target = madeBuf ?? readFileSync(madeFile);
    deltaBuf = makeDeltaJs(old, target, files, ranges, oldHash);
    lastMaker = "js";
  }
  return verifyDeltaBuf(deltaBuf, files, old, oldHash, madeBuf, madeFile, madeSize, Boolean(native?.verified));
}

/**
 * Async version of `makeTreeDelta`: runs native `delta-fast` without blocking the event loop so multiple release bases
 * can be diffed concurrently across CPU cores.
 */
export async function makeTreeDeltaAsync(files, ranges, old, madeBuf, madeFile) {
  const oldHash = sha256(old);
  const madeSize = madeBuf ? madeBuf.length : statSync(madeFile).size;
  const tryNative = old.length >= PREFIXED_FROM || process.env.COMMA_DELTA_FAST_FORCE === "1";
  const native = tryNative ? await nativeChunksFilesAsync(old, madeBuf ?? null, ranges, madeFile, true) : null;
  let deltaBuf;
  if (native) {
    lastMaker = "native";
    const head = encodeHeader({ files, inflate: [], oldSize: old.length, oldSha256: oldHash, deflate: [], madeSize });
    deltaBuf = Buffer.concat([head, native.buf, END]);
  } else {
    const target = madeBuf ?? readFileSync(madeFile);
    deltaBuf = makeDeltaJs(old, target, files, ranges, oldHash);
    lastMaker = "js";
  }
  return verifyDeltaBuf(deltaBuf, files, old, oldHash, madeBuf, madeFile, madeSize, Boolean(native?.verified));
}

// --- archive helpers: zip, storedZip, tar, installed-file extraction ---

function endRecord(zip) {
  let e = -1;
  for (let i = zip.length - 22; i >= 0 && i >= zip.length - 22 - 0xffff; i--) {
    if (zip.readUInt32LE(i) === 0x06054b50 && i + 22 + zip.readUInt16LE(i + 20) === zip.length) {
      e = i;
      break;
    }
  }
  if (e < 0) throw new Error("not a zip (no end of central directory)");
  if (e >= 20 && zip.readUInt32LE(e - 20) === 0x07064b50) throw new Error("a zip64 archive (not taken)");
  const count = zip.readUInt16LE(e + 10);
  const size = zip.readUInt32LE(e + 12);
  const offset = zip.readUInt32LE(e + 16);
  if (count === 0xffff || size === 0xffffffff || offset === 0xffffffff) throw new Error("a zip64 archive (not taken)");
  if (offset + size > e) throw new Error("the zip's central directory is out of place");
  return { e, count, size, offset };
}

function zip64Extra(zip, at, len) {
  for (let p = at; p + 4 <= at + len; p += 4 + zip.readUInt16LE(p + 2)) {
    if (zip.readUInt16LE(p) === 0x0001) return true;
  }
  return false;
}

export function storedZip(zip) {
  const { e, count, offset } = endRecord(zip);
  if (zip.readUInt16LE(e + 4) !== 0 || zip.readUInt16LE(e + 6) !== 0 || zip.readUInt16LE(e + 8) !== count) {
    throw new Error("a zip spanning disks (not taken)");
  }
  const parts = [];
  const central = [];
  let at = 0;
  for (let p = offset, i = 0; i < count; i++) {
    if (p + 46 > e || zip.readUInt32LE(p) !== 0x02014b50) throw new Error("the zip's central directory is broken");
    const flags = zip.readUInt16LE(p + 8);
    const method = zip.readUInt16LE(p + 10);
    const crc = zip.readUInt32LE(p + 16);
    const packed = zip.readUInt32LE(p + 20);
    const raw = zip.readUInt32LE(p + 24);
    const local = zip.readUInt32LE(p + 42);
    const nameLen = zip.readUInt16LE(p + 28);
    const extraLen = zip.readUInt16LE(p + 30);
    const size = 46 + nameLen + extraLen + zip.readUInt16LE(p + 32);
    if (p + size > e) throw new Error("the zip's central directory is broken");
    const name = zip.toString("utf8", p + 46, p + 46 + nameLen);
    if (flags & 0x41) throw new Error(`an encrypted zip entry (not taken): ${name}`);
    if (packed === 0xffffffff || raw === 0xffffffff || local === 0xffffffff || zip64Extra(zip, p + 46 + nameLen, extraLen)) {
      throw new Error(`a zip64 entry (not taken): ${name}`);
    }
    if (method !== 0 && method !== 8) throw new Error(`a zip entry packed by method ${method} (not taken): ${name}`);
    if (local + 30 > zip.length || zip.readUInt32LE(local) !== 0x04034b50) {
      throw new Error(`a zip entry's local header is missing: ${name}`);
    }
    const localNameLen = zip.readUInt16LE(local + 26);
    const localExtraLen = zip.readUInt16LE(local + 28);
    const head = 30 + localNameLen + localExtraLen;
    if (local + head > zip.length || zip64Extra(zip, local + 30 + localNameLen, localExtraLen)) {
      throw new Error(`a zip64 entry (not taken): ${name}`);
    }
    if (local + head + packed > zip.length) throw new Error(`a zip entry's data goes past the end: ${name}`);
    const body = zip.subarray(local + head, local + head + packed);
    let data = body;
    if (method === 8) {
      try {
        data = inflateRawSync(body, { maxOutputLength: Math.max(1, raw) });
      } catch {
        throw new Error(`a zip entry does not inflate: ${name}`);
      }
    }
    if (data.length !== raw || crc32(data) !== crc) {
      throw new Error(`a zip entry is not the size or CRC its zip says: ${name}`);
    }
    const lh = Buffer.from(zip.subarray(local, local + head));
    lh.writeUInt16LE(lh.readUInt16LE(6) & ~0x000e, 6);
    lh.writeUInt16LE(0, 8);
    lh.writeUInt32LE(crc, 14);
    lh.writeUInt32LE(raw, 18);
    lh.writeUInt32LE(raw, 22);
    const ch = Buffer.from(zip.subarray(p, p + size));
    ch.writeUInt16LE(flags & ~0x000e, 8);
    ch.writeUInt16LE(0, 10);
    ch.writeUInt32LE(raw, 20);
    ch.writeUInt32LE(at, 42);
    parts.push(lh, data);
    central.push(ch);
    at += head + raw;
    if (at > 0xfffffffe) throw new Error("the zip stored would need zip64 (not taken)");
    p += size;
  }
  const cd = Buffer.concat(central);
  const end = Buffer.from(zip.subarray(e));
  end.writeUInt32LE(cd.length, 12);
  end.writeUInt32LE(at, 16);
  return Buffer.concat([...parts, cd, end]);
}

export function zipFiles(zip) {
  const { e, count, offset } = endRecord(zip);
  const out = [];
  for (let p = offset, i = 0; i < count; i++) {
    if (p + 46 > e || zip.readUInt32LE(p) !== 0x02014b50) throw new Error("the zip's central directory is broken");
    const method = zip.readUInt16LE(p + 10);
    const packed = zip.readUInt32LE(p + 20);
    const raw = zip.readUInt32LE(p + 24);
    const nameLen = zip.readUInt16LE(p + 28);
    const local = zip.readUInt32LE(p + 42);
    const madeBy = zip.readUInt16LE(p + 4) >> 8;
    const name = zip.toString("utf8", p + 46, p + 46 + nameLen);
    const mode = madeBy === 3 ? zip.readUInt32LE(p + 38) >>> 16 : 0;
    const at = local + 30 + zip.readUInt16LE(local + 26) + zip.readUInt16LE(local + 28);
    out.push({
      name,
      mode,
      dir: name.endsWith("/"),
      data: () => {
        const body = zip.subarray(at, at + packed);
        if (method === 0) return Buffer.from(body);
        if (method === 8) return inflateRawSync(body, { maxOutputLength: Math.max(1, raw) });
        throw new Error(`${name}: packed by method ${method}`);
      },
    });
    p += 46 + nameLen + zip.readUInt16LE(p + 30) + zip.readUInt16LE(p + 32);
  }
  return out;
}

const isLink = (mode) => (mode & 0o170000) === 0o120000;

export function tarEntries(tar) {
  const out = [];
  let long = null;
  let longLink = null;
  let pax = {};
  const cstr = (b) => {
    const z = b.indexOf(0);
    return b.toString("utf8", 0, z < 0 ? b.length : z);
  };
  for (let p = 0; p + 512 <= tar.length; ) {
    const h = tar.subarray(p, p + 512);
    if (h.every((b) => b === 0)) break;
    const field = (at, n) => cstr(h.subarray(at, at + n));
    let size;
    if (h[124] & 0x80) {
      size = 0;
      for (let i = 125; i < 136; i++) size = size * 256 + h[i];
    } else {
      size = parseInt(field(124, 12).trim() || "0", 8);
    }
    const type = h[156] === 0 ? "0" : String.fromCharCode(h[156]);
    const data = tar.subarray(p + 512, p + 512 + size);
    p += 512 + Math.ceil(size / 512) * 512;
    if (type === "L") {
      long = cstr(data);
      continue;
    }
    if (type === "K") {
      longLink = cstr(data);
      continue;
    }
    if (type === "x") {
      pax = {};
      for (let q = 0; q < data.length; ) {
        const sp = data.indexOf(0x20, q);
        const len = parseInt(data.toString("utf8", q, sp), 10);
        if (!(len > 0)) break;
        const rec = data.toString("utf8", sp + 1, q + len - 1);
        const eq = rec.indexOf("=");
        pax[rec.slice(0, eq)] = rec.slice(eq + 1);
        q += len;
      }
      continue;
    }
    if (type === "g") continue;
    let name = field(0, 100);
    if (h.toString("latin1", 257, 263) === "ustar\0" && field(345, 155)) name = `${field(345, 155)}/${name}`;
    out.push({ name: pax.path ?? long ?? name, type, link: pax.linkpath ?? longLink ?? field(157, 100), data });
    long = null;
    longLink = null;
    pax = {};
  }
  return out;
}

const fineRel = (path) =>
  path !== "" &&
  !path.startsWith("/") &&
  !path.includes("\\") &&
  !path.includes("\0") &&
  !path.split("/").some((s) => s === "" || s === "." || s === ".." || s.startsWith("._"));

/**
 * Extracts the installed files of a Comma Pion desktop build from its base archive in bytewise sorted order,
 * matching the paths Invar's updater reads from the installed app folder on each platform:
 * - `win-x64`: portable `.zip` (`Comma-windows-x86_64/<rel>` -> `<rel>`, e.g. `Comma.exe`, `resources/build.json`, `resources/fonts/*`)
 * - `linux-x64`: release `.tar.gz` (`<top>/<rel>` -> `<rel>`, e.g. `comma_desktop`, `VERSION`, `install.sh`, `resources/*`)
 * - `mac-arm64`: release `.zip` (`<App>.app/<rel>` -> `<rel>`, regular non-symlink files inside the `.app` bundle)
 */
export function extractInstalled(platform, archivePath) {
  const map = new Map();
  if (platform === "mac-arm64") {
    const all = zipFiles(readFileSync(archivePath));
    const top = all.map((f) => /^([^/]+\.app)\//.exec(f.name)?.[1]).find(Boolean);
    if (!top) throw new Error(`no .app bundle found in ${archivePath}`);
    for (const f of all) {
      if (!f.name.startsWith(`${top}/`) || f.dir || isLink(f.mode)) continue;
      const rel = f.name.slice(top.length + 1);
      if (fineRel(rel)) map.set(rel, f.data());
    }
  } else if (platform === "win-x64") {
    const all = zipFiles(readFileSync(archivePath));
    const normalized = all.map((f) => ({ ...f, norm: f.name.replace(/\\/g, "/") }));
    const top = normalized.map((f) => /^([^/]+)\//.exec(f.norm)?.[1]).find(Boolean);
    if (!top) throw new Error(`no top-level folder found in ${archivePath}`);
    for (const f of normalized) {
      if (!f.norm.startsWith(`${top}/`) || f.dir || isLink(f.mode)) continue;
      const rel = f.norm.slice(top.length + 1);
      if (fineRel(rel)) map.set(rel, f.data());
    }
  } else if (platform === "linux-x64") {
    const entries = tarEntries(gunzipSync(readFileSync(archivePath)));
    const cleaned = entries.map((e) => ({ ...e, norm: e.name.replace(/^\.\//, "") }));
    const top = cleaned.find((e) => e.norm.includes("/"))?.norm.split("/")[0];
    if (!top) throw new Error(`no top-level folder found in ${archivePath}`);
    const byName = new Map(cleaned.map((e) => [e.norm.replace(/\/$/, ""), e]));
    for (const e of cleaned) {
      if (!e.norm.startsWith(`${top}/`)) continue;
      const rel = e.norm.slice(top.length + 1);
      if (!fineRel(rel)) continue;
      let target = e;
      for (let hops = 0; target && (target.type === "2" || target.type === "1") && hops < 8; hops++) {
        const ref = target.link.replace(/^\.\//, "");
        target = target.type === "2" ? byName.get(`${top}/${ref}`) : byName.get(ref);
      }
      if (target?.type === "0") map.set(rel, target.data);
    }
  } else {
    throw new Error(`unsupported platform: ${platform}`);
  }
  if (map.size === 0) throw new Error(`no installed files extracted from ${archivePath} (${platform})`);
  const files = [...map.keys()].sort((a, b) => Buffer.compare(Buffer.from(a), Buffer.from(b)));
  const data = files.map((f) => map.get(f));
  const ranges = [];
  for (let at = 0, i = 0; i < data.length; at += data[i].length, i++) {
    ranges.push({ at, len: data[i].length });
  }
  return { files, ranges, old: Buffer.concat(data) };
}

export function rawOf(archive) {
  if (/\.(tar\.gz|tgz)$/.test(archive)) return gunzipSync(readFileSync(archive));
  if (archive.endsWith(".zip")) return storedZip(readFileSync(archive));
  throw new Error(`unsupported archive for raw extraction (.tar.gz or .zip): ${archive}`);
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href) {
  const [cmd, src, out] = process.argv.slice(2);
  if (cmd !== "raw" || !src || !out) {
    console.error("usage: node delta.mjs raw <archive.tar.gz|archive.zip> <out>");
    process.exit(2);
  }
  writeFileSync(out, rawOf(src));
}
