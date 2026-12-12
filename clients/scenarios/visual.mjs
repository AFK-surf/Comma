#!/usr/bin/env node
// Wave 3-1 Fail-Closed L3 Visual ROI & Triptych Helper (<= 120L, zero npm deps).
import fs from "node:fs";
import zlib from "node:zlib";

const SIG = Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]);
const u32 = (n) => Buffer.from([n >>> 24, n >>> 16, n >>> 8, n]);
const crc32 = (buf) => {
  let c = 0xffffffff;
  for (const v of buf) {
    c ^= v;
    for (let k = 0; k < 8; k += 1) c = (c >>> 1) ^ (c & 1 ? 0xedb88320 : 0);
  }
  return (c ^ 0xffffffff) >>> 0;
};

function decodePng(file) {
  const b = fs.readFileSync(file);
  if (!b.subarray(0, 8).equals(SIG)) throw new Error(`Not a PNG: ${file}`);
  let [w, h, ct] = [0, 0, 6];
  const idats = [];
  for (let o = 8; o < b.length; o += 12 + b.readUInt32BE(o)) {
    const t = b.toString("ascii", o + 4, o + 8);
    const d = b.subarray(o + 8, o + 8 + b.readUInt32BE(o));
    if (t === "IHDR") [w, h, ct] = [d.readUInt32BE(0), d.readUInt32BE(4), d[9]];
    else if (t === "IDAT") idats.push(d);
    else if (t === "IEND") break;
  }
  const bpp = ct === 2 ? 3 : 4;
  const raw = zlib.inflateSync(Buffer.concat(idats));
  const st = w * bpp;
  const px = Buffer.alloc(w * h * 4, 255);
  const pv = Buffer.alloc(st);
  const cu = Buffer.alloc(st);
  for (let y = 0; y < h; y += 1) {
    const f = raw[y * (st + 1)];
    for (let i = 0; i < st; i += 1) {
      const a = i >= bpp ? cu[i - bpp] : 0;
      const ul = i >= bpp ? pv[i - bpp] : 0;
      const p = a + pv[i] - ul;
      const [pa, pb, pc] = [Math.abs(p - a), Math.abs(p - pv[i]), Math.abs(p - ul)];
      const paeth = pa <= pb && pa <= pc ? a : pb <= pc ? pv[i] : ul;
      cu[i] =
        (raw[y * (st + 1) + 1 + i] + ([0, a, pv[i], (a + pv[i]) >> 1, paeth][f] ?? 0)) &
        255;
    }
    for (let x = 0; x < w; x += 1)
      for (let c = 0; c < bpp; c += 1) px[(y * w + x) * 4 + c] = cu[x * bpp + c];
    cu.copy(pv);
  }
  return { w, h, px };
}

function encodePng(w, h, px) {
  const mk = (t, d) => {
    const tb = Buffer.from(t);
    return Buffer.concat([u32(d.length), tb, d, u32(crc32(Buffer.concat([tb, d])))]);
  };
  const ih = Buffer.concat([u32(w), u32(h), Buffer.from([8, 6, 0, 0, 0])]);
  const raw = Buffer.alloc(h * (1 + w * 4));
  for (let y = 0; y < h; y += 1)
    px.copy(raw, y * (1 + w * 4) + 1, y * w * 4, (y + 1) * w * 4);
  return Buffer.concat([
    SIG,
    mk("IHDR", ih),
    mk("IDAT", zlib.deflateSync(raw)),
    mk("IEND", Buffer.alloc(0)),
  ]);
}

const [cmd, aPath, bPath, ...rest] = process.argv.slice(2);
const [a, b] = [decodePng(aPath), decodePng(bPath)];
const opt = (k) => (rest.includes(k) ? rest[rest.indexOf(k) + 1] : "");
if (cmd === "roi") {
  const maxUlp = opt("--max-ulp") === "" ? 1 : Number(opt("--max-ulp"));
  const rp = (opt("--roi") || `0,0,${a.w},${a.h}`).split(",").map(Number);
  const [rx, ry, rw, rh] = rp;
  const inBounds =
    Number.isFinite(maxUlp) &&
    maxUlp >= 0 &&
    rp.length === 4 &&
    rp.every(Number.isInteger) &&
    rx >= 0 &&
    ry >= 0 &&
    rw > 0 &&
    rh > 0 &&
    rx + rw <= Math.min(a.w, b.w) &&
    ry + rh <= Math.min(a.h, b.h);
  let [maxDiff, changed, total] = [0, 0, 0];
  if (inBounds)
    for (let y = ry; y < ry + rh; y += 1)
      for (let x = rx; x < rx + rw; x += 1) {
        total += 1;
        const [ia, ib] = [(y * a.w + x) * 4, (y * b.w + x) * 4];
        let d = 0;
        for (let k = 0; k < 4; k += 1)
          d = Math.max(d, Math.abs(a.px[ia + k] - b.px[ib + k]));
        maxDiff = Math.max(maxDiff, d);
        if (d > maxUlp) changed += 1;
      }
  const ok = inBounds && total > 0 && a.w === b.w && a.h === b.h && !changed;
  console.log(JSON.stringify({ ok, inBounds, maxDiff, maxUlp, changed, total }));
  process.exit(ok ? 0 : 1);
} else if (cmd === "triptych") {
  const [w, h] = [Math.max(a.w, b.w), Math.max(a.h, b.h)];
  const out = Buffer.alloc(w * 3 * h * 4, 255);
  for (let y = 0; y < h; y += 1)
    for (let x = 0; x < w; x += 1)
      for (let c = 0; c < 4; c += 1) {
        const jv = x < a.w && y < a.h ? a.px[(y * a.w + x) * 4 + c] : 0;
        const pv = x < b.w && y < b.h ? b.px[(y * b.w + x) * 4 + c] : 0;
        const o = (y * w * 3 + x) * 4 + c;
        out[o] = jv;
        out[o + w * 4] = pv;
        out[o + w * 8] = c === 3 ? 255 : Math.min(255, Math.abs(jv - pv) * 4);
      }
  fs.writeFileSync(rest[0], encodePng(w * 3, h, out));
  console.log(JSON.stringify({ ok: true, out: rest[0], width: w * 3, height: h }));
}
