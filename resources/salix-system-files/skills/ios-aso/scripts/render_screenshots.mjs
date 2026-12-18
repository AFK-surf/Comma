#!/usr/bin/env node
// Render App Store screenshot sets (one PNG per screen, locale and device)
// from a JSON manifest.
//
//   node render_screenshots.mjs <manifest.json> [--out <dir>] [--renderer auto|playwright|builtin]
//   node render_screenshots.mjs --list-devices
//
// Renderers:
//   playwright  Chromium through an installed `playwright` or `playwright-core`
//               package: real fonts for every script (CJK, Arabic, emoji).
//   builtin     Pure Node.js (zlib only): gradient, framed screenshot and a
//               bitmap font for ASCII text. Other characters are skipped with
//               a warning. Needs no browser and no network.
//   auto        playwright when it launches, else builtin (default).
//
// Every PNG is 8-bit RGB without an alpha channel at the exact device size,
// as App Store Connect requires. The report is one JSON object on stdout.
// Exit code 0 when every file was written, 1 on manifest or render errors.

import { realpathSync } from "node:fs";
import { mkdir, readFile, writeFile } from "node:fs/promises";
import { createRequire } from "node:module";
import { dirname, extname, join, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { deflateSync, inflateSync } from "node:zlib";

export const DEVICES = {
  "iphone-6.9": { width: 1320, height: 2868, label: 'iPhone 6.9"' },
  "iphone-6.5": { width: 1284, height: 2778, label: 'iPhone 6.5"' },
  "ipad-13": { width: 2064, height: 2752, label: 'iPad 13"' },
};

const DEFAULT_STYLE = {
  background: { from: "#101828", to: "#1D4ED8", angle: 180 },
  text_color: "#FFFFFF",
  subtitle_color: "#D0D5DD",
  frame_color: "#0B0B0F",
  font_family:
    '-apple-system, "SF Pro Display", "PingFang SC", "Hiragino Sans", "Noto Sans CJK SC", "Noto Sans", "Helvetica Neue", Arial, sans-serif',
};

// ---------------------------------------------------------------- PNG codec

const CRC_TABLE = (() => {
  const table = new Uint32Array(256);
  for (let n = 0; n < 256; n++) {
    let c = n;
    for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    table[n] = c >>> 0;
  }
  return table;
})();

function crc32(buffers) {
  let c = 0xffffffff;
  for (const buf of buffers) {
    for (let i = 0; i < buf.length; i++) c = CRC_TABLE[(c ^ buf[i]) & 0xff] ^ (c >>> 8);
  }
  return (c ^ 0xffffffff) >>> 0;
}

function chunk(type, data) {
  const head = Buffer.alloc(8);
  head.writeUInt32BE(data.length, 0);
  head.write(type, 4, "ascii");
  const tail = Buffer.alloc(4);
  tail.writeUInt32BE(crc32([head.subarray(4), data]), 0);
  return Buffer.concat([head, data, tail]);
}

const PNG_SIGNATURE = Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]);

/** Encode 8-bit RGB pixels (width * height * 3 bytes) as a PNG without alpha. */
export function encodeRgbPng(width, height, rgb) {
  if (rgb.length !== width * height * 3) throw new Error("RGB buffer size mismatch");
  const stride = width * 3;
  const raw = Buffer.alloc((stride + 1) * height);
  for (let y = 0; y < height; y++) {
    const row = y * (stride + 1);
    raw[row] = 2; // "up" filter: smooth gradients compress well
    const src = y * stride;
    for (let x = 0; x < stride; x++) {
      const up = y > 0 ? rgb[src - stride + x] : 0;
      raw[row + 1 + x] = (rgb[src + x] - up) & 0xff;
    }
  }
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(width, 0);
  ihdr.writeUInt32BE(height, 4);
  ihdr[8] = 8; // bit depth
  ihdr[9] = 2; // color type: truecolor, no alpha
  return Buffer.concat([
    PNG_SIGNATURE,
    chunk("IHDR", ihdr),
    chunk("IDAT", deflateSync(raw, { level: 6 })),
    chunk("IEND", Buffer.alloc(0)),
  ]);
}

/** Decode a non-interlaced PNG into { width, height, colorType, rgba }. */
export function decodePng(buffer) {
  const buf = Buffer.from(buffer);
  if (buf.length < 8 || !buf.subarray(0, 8).equals(PNG_SIGNATURE)) throw new Error("not a PNG file");
  let offset = 8;
  let header;
  let palette;
  let transparency;
  const idat = [];
  while (offset + 8 <= buf.length) {
    const length = buf.readUInt32BE(offset);
    const type = buf.toString("ascii", offset + 4, offset + 8);
    const data = buf.subarray(offset + 8, offset + 8 + length);
    offset += 12 + length;
    if (type === "IHDR") {
      header = {
        width: data.readUInt32BE(0),
        height: data.readUInt32BE(4),
        bitDepth: data[8],
        colorType: data[9],
        interlace: data[12],
      };
    } else if (type === "PLTE") palette = data;
    else if (type === "tRNS") transparency = data;
    else if (type === "IDAT") idat.push(data);
    else if (type === "IEND") break;
  }
  if (!header) throw new Error("PNG has no IHDR");
  const { width, height, bitDepth, colorType, interlace } = header;
  if (interlace) throw new Error("interlaced PNG is not supported; re-save it without interlacing");
  const channels = { 0: 1, 2: 3, 3: 1, 4: 2, 6: 4 }[colorType];
  if (!channels || ![1, 2, 4, 8, 16].includes(bitDepth)) throw new Error("unsupported PNG format");
  const bitsPerPixel = channels * bitDepth;
  const bpp = Math.max(1, bitsPerPixel >> 3);
  const stride = Math.ceil((width * bitsPerPixel) / 8);
  const raw = inflateSync(Buffer.concat(idat));
  const pixels = Buffer.alloc(stride * height);
  for (let y = 0; y < height; y++) {
    const filter = raw[y * (stride + 1)];
    const line = raw.subarray(y * (stride + 1) + 1, (y + 1) * (stride + 1));
    const out = y * stride;
    for (let x = 0; x < stride; x++) {
      const a = x >= bpp ? pixels[out + x - bpp] : 0;
      const b = y > 0 ? pixels[out - stride + x] : 0;
      const c = x >= bpp && y > 0 ? pixels[out - stride + x - bpp] : 0;
      let value = line[x];
      if (filter === 1) value += a;
      else if (filter === 2) value += b;
      else if (filter === 3) value += (a + b) >> 1;
      else if (filter === 4) {
        const p = a + b - c;
        const pa = Math.abs(p - a);
        const pb = Math.abs(p - b);
        const pc = Math.abs(p - c);
        value += pa <= pb && pa <= pc ? a : pb <= pc ? b : c;
      } else if (filter !== 0) throw new Error(`bad PNG filter ${filter}`);
      pixels[out + x] = value & 0xff;
    }
  }
  const rgba = new Uint8Array(width * height * 4);
  const sample = (row, index) => {
    if (bitDepth === 8) return pixels[row + index];
    if (bitDepth === 16) return pixels[row + index * 2];
    const bitOffset = index * bitDepth;
    const byte = pixels[row + (bitOffset >> 3)];
    return (byte >> (8 - bitDepth - (bitOffset & 7))) & ((1 << bitDepth) - 1);
  };
  const scale = bitDepth < 8 ? 255 / ((1 << bitDepth) - 1) : 1;
  for (let y = 0; y < height; y++) {
    const row = y * stride;
    for (let x = 0; x < width; x++) {
      const o = (y * width + x) * 4;
      if (colorType === 3) {
        const i = sample(row, x);
        rgba[o] = palette[i * 3];
        rgba[o + 1] = palette[i * 3 + 1];
        rgba[o + 2] = palette[i * 3 + 2];
        rgba[o + 3] = transparency && i < transparency.length ? transparency[i] : 255;
      } else if (colorType === 0 || colorType === 4) {
        const g = Math.round(sample(row, x * channels) * scale);
        rgba[o] = rgba[o + 1] = rgba[o + 2] = g;
        rgba[o + 3] = colorType === 4 ? sample(row, x * channels + 1) : 255;
      } else {
        rgba[o] = sample(row, x * channels);
        rgba[o + 1] = sample(row, x * channels + 1);
        rgba[o + 2] = sample(row, x * channels + 2);
        rgba[o + 3] = colorType === 6 ? sample(row, x * channels + 3) : 255;
      }
    }
  }
  return { width, height, colorType, rgba };
}

/** Composite RGBA pixels over an opaque color and return RGB pixels. */
export function flattenRgba(rgba, background = [255, 255, 255]) {
  const rgb = new Uint8Array((rgba.length / 4) * 3);
  for (let i = 0, j = 0; i < rgba.length; i += 4, j += 3) {
    const a = rgba[i + 3] / 255;
    rgb[j] = Math.round(rgba[i] * a + background[0] * (1 - a));
    rgb[j + 1] = Math.round(rgba[i + 1] * a + background[1] * (1 - a));
    rgb[j + 2] = Math.round(rgba[i + 2] * a + background[2] * (1 - a));
  }
  return rgb;
}

// ----------------------------------------------------------- bitmap font

// 5x8 column-major glyphs for ASCII 0x20..0x7E (bit 0 is the top row).
const FONT = [
  "0000000000", "00005f0000", "0007000700", "147f147f14", "242a7f2a12", "2313086462",
  "3649552250", "0005030000", "001c224100", "0041221c00", "082a1c2a08", "08083e0808",
  "0050300000", "0808080808", "0060600000", "2010080402", "3e5149453e", "00427f4000",
  "4261514946", "2141454b31", "1814127f10", "2745454539", "3c4a494930", "0171090503",
  "3649494936", "064949291e", "0036360000", "0056360000", "0008142241", "1414141414",
  "4122140800", "0201510906", "324979413e", "7e1111117e", "7f49494936", "3e41414122",
  "7f4141221c", "7f49494941", "7f09090101", "3e41415132", "7f0808087f", "00417f4100",
  "2040413f01", "7f08142241", "7f40404040", "7f0204027f", "7f0408107f", "3e4141413e",
  "7f09090906", "3e4151215e", "7f09192946", "4649494931", "01017f0101", "3f4040403f",
  "1f2040201f", "7f2018207f", "6314081463", "0304780403", "6151494543", "00007f4141",
  "0204081020", "41417f0000", "0402010204", "4040404040", "0001020400", "2054545478",
  "7f48444438", "3844444420", "384444487f", "3854545418", "087e090102", "18a4a4a4fc",
  "7f08040478", "00447d4000", "4080847d00", "007f102844", "00417f4000", "7c04180478",
  "7c08040478", "3844444438", "fc24242418", "18242424fc", "7c08040408", "4854545420",
  "043f444020", "3c4040207c", "1c2040201c", "3c4030403c", "4428102844", "1ca0a0a0fc",
  "4464544c44", "0008364100", "00007f0000", "0041360800", "0201020402",
].map((hex) => Array.from({ length: 5 }, (_, i) => parseInt(hex.slice(i * 2, i * 2 + 2), 16)));

function glyph(ch) {
  const code = ch.codePointAt(0);
  return code >= 0x20 && code <= 0x7e ? FONT[code - 0x20] : null;
}

function wrapWords(text, maxChars) {
  const lines = [];
  for (const paragraph of String(text).split("\n")) {
    let line = "";
    for (const word of paragraph.split(/\s+/).filter(Boolean)) {
      let rest = word;
      while (rest.length > maxChars) {
        if (line) {
          lines.push(line);
          line = "";
        }
        lines.push(rest.slice(0, maxChars));
        rest = rest.slice(maxChars);
      }
      const next = line ? `${line} ${rest}` : rest;
      if (next.length > maxChars) {
        lines.push(line);
        line = rest;
      } else line = next;
    }
    if (line) lines.push(line);
  }
  return lines;
}

// ---------------------------------------------------------- builtin raster

export function parseColor(value) {
  const match = /^#?([0-9a-f]{3}|[0-9a-f]{6})$/i.exec(String(value ?? "").trim());
  if (!match) throw new Error(`invalid color ${JSON.stringify(value)}; use #RRGGBB`);
  let hex = match[1];
  if (hex.length === 3) hex = [...hex].map((c) => c + c).join("");
  return [0, 2, 4].map((i) => parseInt(hex.slice(i, i + 2), 16));
}

function normalizeBackground(background) {
  if (typeof background === "string") {
    const color = parseColor(background);
    return { from: color, to: color, angle: 180 };
  }
  if (background && typeof background === "object") {
    return {
      from: parseColor(background.from),
      to: parseColor(background.to ?? background.from),
      angle: Number.isFinite(background.angle) ? background.angle : 180,
    };
  }
  throw new Error("background must be a color or {from, to, angle}");
}

class Canvas {
  constructor(width, height) {
    this.width = width;
    this.height = height;
    this.rgb = new Uint8Array(width * height * 3);
  }

  fillGradient({ from, to, angle }) {
    // CSS angle convention: 180deg runs from top to bottom.
    const rad = (angle * Math.PI) / 180;
    const dx = Math.sin(rad);
    const dy = -Math.cos(rad);
    const half = (Math.abs(this.width * dx) + Math.abs(this.height * dy)) / 2 || 1;
    const { width, height, rgb } = this;
    for (let y = 0; y < height; y++) {
      for (let x = 0; x < width; x++) {
        const t = Math.min(1, Math.max(0, ((x - width / 2) * dx + (y - height / 2) * dy) / (2 * half) + 0.5));
        const o = (y * width + x) * 3;
        rgb[o] = from[0] + (to[0] - from[0]) * t;
        rgb[o + 1] = from[1] + (to[1] - from[1]) * t;
        rgb[o + 2] = from[2] + (to[2] - from[2]) * t;
      }
    }
  }

  blend(x, y, color, alpha) {
    if (x < 0 || y < 0 || x >= this.width || y >= this.height || alpha <= 0) return;
    const o = (y * this.width + x) * 3;
    const a = Math.min(1, alpha);
    this.rgb[o] = this.rgb[o] * (1 - a) + color[0] * a;
    this.rgb[o + 1] = this.rgb[o + 1] * (1 - a) + color[1] * a;
    this.rgb[o + 2] = this.rgb[o + 2] * (1 - a) + color[2] * a;
  }

  // Coverage (0..1) of pixel (x, y) inside a rounded rectangle.
  static roundedCoverage(x, y, rect) {
    const { left, top, right, bottom, radius } = rect;
    const px = x + 0.5;
    const py = y + 0.5;
    if (px < left || px > right || py < top || py > bottom) return 0;
    const cx = Math.min(Math.max(px, left + radius), right - radius);
    const cy = Math.min(Math.max(py, top + radius), bottom - radius);
    const d = Math.hypot(px - cx, py - cy);
    return Math.min(1, Math.max(0, radius - d + 0.5));
  }

  fillRounded(rect, color, alpha = 1) {
    for (let y = Math.floor(rect.top); y < Math.ceil(rect.bottom); y++) {
      for (let x = Math.floor(rect.left); x < Math.ceil(rect.right); x++) {
        this.blend(x, y, color, alpha * Canvas.roundedCoverage(x, y, rect));
      }
    }
  }

  drawImageCover(image, rect) {
    const w = rect.right - rect.left;
    const h = rect.bottom - rect.top;
    const scale = Math.max(w / image.width, h / image.height);
    const sx0 = (image.width - w / scale) / 2;
    const sy0 = (image.height - h / scale) / 2;
    const { rgba } = image;
    const px = (ix, iy, c) => rgba[(iy * image.width + ix) * 4 + c];
    for (let y = Math.floor(rect.top); y < Math.ceil(rect.bottom); y++) {
      for (let x = Math.floor(rect.left); x < Math.ceil(rect.right); x++) {
        const coverage = Canvas.roundedCoverage(x, y, rect);
        if (coverage <= 0) continue;
        const fx = Math.min(image.width - 1, Math.max(0, sx0 + (x + 0.5 - rect.left) / scale - 0.5));
        const fy = Math.min(image.height - 1, Math.max(0, sy0 + (y + 0.5 - rect.top) / scale - 0.5));
        const x0 = Math.floor(fx);
        const y0 = Math.floor(fy);
        const x1 = Math.min(image.width - 1, x0 + 1);
        const y1 = Math.min(image.height - 1, y0 + 1);
        const tx = fx - x0;
        const ty = fy - y0;
        const color = [0, 1, 2, 3].map(
          (c) =>
            (px(x0, y0, c) * (1 - tx) + px(x1, y0, c) * tx) * (1 - ty) +
            (px(x0, y1, c) * (1 - tx) + px(x1, y1, c) * tx) * ty,
        );
        this.blend(x, y, color, coverage * (color[3] / 255));
      }
    }
  }

  drawText(lines, { top, scale, color, lineGap }) {
    let y = top;
    for (const line of lines) {
      const advance = 6 * scale;
      const width = line.length * advance - scale;
      let x = Math.round((this.width - width) / 2);
      for (const ch of line) {
        const columns = glyph(ch);
        if (columns) {
          columns.forEach((bits, col) => {
            for (let row = 0; row < 8; row++) {
              if (!((bits >> row) & 1)) continue;
              for (let dy = 0; dy < scale; dy++) {
                for (let dx = 0; dx < scale; dx++) {
                  this.blend(x + col * scale + dx, y + row * scale + dy, color, 1);
                }
              }
            }
          });
        }
        x += advance;
      }
      y += 8 * scale + lineGap;
    }
    return y;
  }
}

function frameRect(width, height, top, image) {
  const pad = Math.round(width * 0.07);
  const maxWidth = width * 0.78;
  const maxHeight = height - top - pad;
  const aspect = image ? image.height / image.width : height / width;
  let frameWidth = maxWidth;
  let frameHeight = frameWidth * aspect;
  if (frameHeight > maxHeight) {
    frameHeight = maxHeight;
    frameWidth = frameHeight / aspect;
  }
  const left = (width - frameWidth) / 2;
  return { left, top, right: left + frameWidth, bottom: top + frameHeight, radius: frameWidth * 0.08 };
}

/** Render one screenshot with the builtin rasterizer; returns RGB pixels and warnings. */
export function renderBuiltin(job) {
  const { width, height, style, title, subtitle, image } = job;
  const warnings = [];
  const canvas = new Canvas(width, height);
  canvas.fillGradient(normalizeBackground(style.background));
  const unsupported = [...new Set([...`${title}${subtitle ?? ""}`].filter((ch) => !/\s/.test(ch) && !glyph(ch)))];
  if (unsupported.length) {
    warnings.push({
      code: "glyphs_skipped",
      message: `The builtin bitmap font cannot draw ${unsupported.slice(0, 8).join("")}; install Playwright for this locale.`,
    });
  }
  const scale = Math.max(2, Math.floor(width / 110));
  const subScale = Math.max(2, Math.round(scale * 0.55));
  const usable = width * 0.86;
  let y = Math.round(height * 0.06);
  y = canvas.drawText(wrapWords(title, Math.floor(usable / (6 * scale))).slice(0, 3), {
    top: y, scale, color: parseColor(style.text_color), lineGap: Math.round(scale * 2.5),
  });
  if (subtitle) {
    y += Math.round(scale * 2);
    y = canvas.drawText(wrapWords(subtitle, Math.floor(usable / (6 * subScale))).slice(0, 3), {
      top: y, scale: subScale, color: parseColor(style.subtitle_color), lineGap: Math.round(subScale * 2.5),
    });
  }
  const outer = frameRect(width, height, y + Math.round(height * 0.04), image);
  const bezel = Math.max(4, Math.round((outer.right - outer.left) * 0.025));
  canvas.fillRounded(outer, parseColor(style.frame_color));
  const inner = {
    left: outer.left + bezel,
    top: outer.top + bezel,
    right: outer.right - bezel,
    bottom: outer.bottom - bezel,
    radius: Math.max(0, outer.radius - bezel),
  };
  if (image) canvas.drawImageCover(image, inner);
  else canvas.fillRounded(inner, [255, 255, 255], 0.14);
  return { rgb: canvas.rgb, warnings };
}

// -------------------------------------------------------- playwright path

function escapeHtml(text) {
  return String(text ?? "").replace(/[&<>"']/g, (c) => `&#${c.charCodeAt(0)};`);
}

function cssBackground(background) {
  if (typeof background === "string") return parseColor(background) && background;
  const { from, to, angle } = background;
  parseColor(from);
  parseColor(to ?? from);
  return `linear-gradient(${Number.isFinite(angle) ? angle : 180}deg, ${from}, ${to ?? from})`;
}

/** Build the HTML page Chromium renders for one screenshot. */
export function buildHtml(job) {
  const { width, height, style, title, subtitle, imageDataUrl, locale } = job;
  const rtl = /^(ar|he|fa|ur)(-|$)/.test(locale ?? "");
  const titleSize = Math.round(width * 0.075);
  const pad = Math.round(width * 0.07);
  const shot = imageDataUrl
    ? `<img src="${imageDataUrl}" alt="">`
    : `<div class="placeholder"></div>`;
  return `<!doctype html><html lang="${escapeHtml(locale)}" dir="${rtl ? "rtl" : "ltr"}"><head><meta charset="utf-8">
<style>
*{margin:0;padding:0;box-sizing:border-box}
html,body{width:${width}px;height:${height}px;overflow:hidden}
body{background:${cssBackground(style.background)};font-family:${style.font_family};display:flex;flex-direction:column;align-items:center;padding:${Math.round(height * 0.06)}px ${pad}px ${pad}px;text-align:center}
h1{color:${style.text_color};font-size:${titleSize}px;line-height:1.12;font-weight:800;letter-spacing:-0.01em}
p{color:${style.subtitle_color};font-size:${Math.round(titleSize * 0.48)}px;line-height:1.3;margin-top:${Math.round(titleSize * 0.35)}px;font-weight:500}
.frame{margin-top:${Math.round(height * 0.04)}px;width:78%;flex:1 1 auto;min-height:0;display:flex;justify-content:center;align-items:flex-start}
.bezel{background:${style.frame_color};padding:${Math.round(width * 0.02)}px;border-radius:${Math.round(width * 0.07)}px;max-height:100%;display:flex}
img,.placeholder{display:block;max-width:100%;max-height:100%;border-radius:${Math.round(width * 0.05)}px;object-fit:cover}
.placeholder{width:${Math.round(width * 0.74)}px;aspect-ratio:${width}/${height};background:rgba(255,255,255,.14)}
</style></head><body><h1>${escapeHtml(title)}</h1>${subtitle ? `<p>${escapeHtml(subtitle)}</p>` : ""}
<div class="frame"><div class="bezel">${shot}</div></div></body></html>`;
}

/** Load Playwright's chromium from the script's or the working directory's node_modules. */
export async function loadChromium() {
  const requireFrom = [import.meta.url, pathToFileURL(join(process.cwd(), "noop.js")).href];
  for (const base of requireFrom) {
    const require = createRequire(base);
    for (const name of ["playwright", "playwright-core"]) {
      try {
        const mod = await import(pathToFileURL(require.resolve(name)).href);
        const chromium = mod.chromium ?? mod.default?.chromium;
        if (chromium) return chromium;
      } catch {
        // try the next candidate
      }
    }
  }
  return null;
}

/** Render one screenshot in Chromium; returns opaque RGB pixels of the exact size. */
export async function renderWithBrowser(browser, job) {
  const page = await browser.newPage({ viewport: { width: job.width, height: job.height }, deviceScaleFactor: 1 });
  try {
    await page.setContent(buildHtml(job), { waitUntil: "load" });
    await page.evaluate(() => document.fonts?.ready);
    const png = await page.screenshot({ type: "png", fullPage: false });
    const decoded = decodePng(png);
    if (decoded.width !== job.width || decoded.height !== job.height) {
      throw new Error(`browser produced ${decoded.width}x${decoded.height}, expected ${job.width}x${job.height}`);
    }
    return flattenRgba(decoded.rgba, normalizeBackground(job.style.background).from);
  } finally {
    await page.close();
  }
}

// ----------------------------------------------------------------- driver

function localeEntries(screen) {
  return screen.text && typeof screen.text === "object" ? screen.text : {};
}

function pickPerLocale(value, locale) {
  if (value == null || typeof value === "string") return value ?? null;
  return value[locale] ?? value.default ?? null;
}

function slug(text) {
  return String(text).toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-|-$/g, "") || "screen";
}

/** Expand a manifest into render jobs; returns { jobs, errors }. */
export function planJobs(manifest, baseDir, outDir) {
  const errors = [];
  const devices = manifest.devices ?? ["iphone-6.9"];
  const screens = Array.isArray(manifest.screens) ? manifest.screens : [];
  if (!screens.length) errors.push({ code: "no_screens", message: "manifest.screens must list at least one screen" });
  const locales = manifest.locales ?? [...new Set(screens.flatMap((s) => Object.keys(localeEntries(s))))];
  if (screens.length > 0 && locales.length === 0) {
    errors.push({ code: "no_locales", message: "manifest has no locales or localized screen text to render" });
  }
  const style = { ...DEFAULT_STYLE, ...(manifest.style ?? {}) };
  const jobs = [];
  for (const device of devices) {
    const preset = DEVICES[device];
    if (!preset) {
      errors.push({ code: "unknown_device", message: `unknown device ${device}; use ${Object.keys(DEVICES).join(", ")}` });
      continue;
    }
    const landscape = manifest.orientation === "landscape";
    const width = landscape ? preset.height : preset.width;
    const height = landscape ? preset.width : preset.height;
    screens.forEach((screen, index) => {
      const id = slug(screen.id ?? `screen-${index + 1}`);
      for (const locale of locales) {
        const text = localeEntries(screen)[locale];
        if (!text?.title) {
          errors.push({ code: "missing_title", message: `screen ${id} has no title for ${locale}` });
          continue;
        }
        const screenshot = pickPerLocale(screen.screenshot, locale);
        const screenStyle = { ...style, ...(screen.background ? { background: screen.background } : {}) };
        jobs.push({
          device, locale, screen: id, width, height, style: screenStyle,
          title: text.title, subtitle: text.subtitle ?? "",
          screenshotPath: screenshot ? resolve(baseDir, screenshot) : null,
          output: join(outDir, locale, device, `${String(index + 1).padStart(2, "0")}-${id}.png`),
        });
      }
    });
  }
  for (const job of jobs) {
    try {
      normalizeBackground(job.style.background);
      ["text_color", "subtitle_color", "frame_color"].forEach((k) => parseColor(job.style[k]));
    } catch (error) {
      errors.push({ code: "invalid_style", message: error.message });
      break;
    }
  }
  if (jobs.length === 0 && errors.length === 0) {
    errors.push({
      code: "no_jobs",
      message: "manifest produced 0 screenshots to render (check devices, screens, and localized text)",
    });
  }
  return { jobs, errors };
}

const IMAGE_TYPES = { ".png": "image/png", ".jpg": "image/jpeg", ".jpeg": "image/jpeg", ".webp": "image/webp" };

/** Render every job of a manifest. `chromium` may be injected (tests); null forces builtin. */
export async function render(manifest, { baseDir = process.cwd(), outDir, renderer, chromium } = {}) {
  const mode = renderer ?? manifest.renderer ?? "auto";
  const out = resolve(baseDir, outDir ?? manifest.output_dir ?? "screenshots");
  const { jobs, errors } = planJobs(manifest, baseDir, out);
  const warnings = [];
  const files = [];
  if (!["auto", "playwright", "builtin"].includes(mode)) {
    errors.push({ code: "invalid_renderer", message: `renderer must be auto, playwright or builtin` });
  }
  if (errors.length) return { ok: false, renderer: null, files, warnings, errors };

  let browser = null;
  if (mode !== "builtin") {
    const engine = chromium === undefined ? await loadChromium() : chromium;
    try {
      if (!engine) throw new Error("playwright is not installed");
      browser = await engine.launch({
        headless: true,
        executablePath: process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE || undefined,
      });
    } catch (error) {
      if (mode === "playwright") {
        return { ok: false, renderer: null, files, warnings, errors: [{ code: "playwright_unavailable", message: error.message }] };
      }
      warnings.push({ code: "builtin_fallback", message: `Chromium unavailable (${error.message.split("\n")[0]}); used the builtin renderer with a bitmap font.` });
    }
  }

  const images = new Map();
  try {
    for (const job of jobs) {
      let image = null;
      let imageDataUrl = null;
      if (job.screenshotPath) {
        const type = IMAGE_TYPES[extname(job.screenshotPath).toLowerCase()];
        try {
          if (!images.has(job.screenshotPath)) images.set(job.screenshotPath, await readFile(job.screenshotPath));
        } catch (error) {
          errors.push({ code: "screenshot_unreadable", message: `${job.screenshotPath}: ${error.code ?? error.message}` });
          continue;
        }
        const bytes = images.get(job.screenshotPath);
        if (browser) imageDataUrl = `data:${type ?? "image/png"};base64,${bytes.toString("base64")}`;
        else if (type === "image/png") {
          try {
            image = decodePng(bytes);
          } catch (error) {
            errors.push({ code: "screenshot_unreadable", message: `${job.screenshotPath}: ${error.message}` });
            continue;
          }
        } else {
          warnings.push({ code: "screenshot_skipped", message: `${job.screenshotPath}: the builtin renderer reads PNG only` });
        }
      }
      let rgb;
      try {
        if (browser) rgb = await renderWithBrowser(browser, { ...job, imageDataUrl });
        else {
          const result = renderBuiltin({ ...job, image });
          rgb = result.rgb;
          for (const w of result.warnings) warnings.push({ ...w, locale: job.locale, screen: job.screen });
        }
      } catch (error) {
        errors.push({ code: "render_failed", message: `${job.locale}/${job.device}/${job.screen}: ${error.message}` });
        continue;
      }
      await mkdir(dirname(job.output), { recursive: true });
      await writeFile(job.output, encodeRgbPng(job.width, job.height, rgb));
      files.push({ path: job.output, locale: job.locale, device: job.device, screen: job.screen, width: job.width, height: job.height });
    }
  } finally {
    if (browser) await browser.close();
  }
  const seen = new Set();
  const uniqueWarnings = warnings.filter((w) => {
    const key = `${w.code}|${w.message}`;
    return seen.has(key) ? false : seen.add(key);
  });
  return { ok: errors.length === 0, renderer: browser ? "playwright" : "builtin", files, warnings: uniqueWarnings, errors };
}

async function main(argv) {
  if (argv.includes("--list-devices")) {
    console.log(JSON.stringify(DEVICES, null, 2));
    return 0;
  }
  const args = { positional: [] };
  for (let i = 0; i < argv.length; i++) {
    if (argv[i] === "--out") args.out = argv[++i];
    else if (argv[i] === "--renderer") args.renderer = argv[++i];
    else args.positional.push(argv[i]);
  }
  if (args.positional.length !== 1) {
    console.error("usage: render_screenshots.mjs <manifest.json> [--out <dir>] [--renderer auto|playwright|builtin]");
    return 2;
  }
  const manifestPath = resolve(args.positional[0]);
  let manifest;
  try {
    manifest = JSON.parse(await readFile(manifestPath, "utf8"));
  } catch (error) {
    console.log(JSON.stringify({ ok: false, errors: [{ code: "manifest_unreadable", message: error.message }] }, null, 2));
    return 1;
  }
  const report = await render(manifest, {
    baseDir: dirname(manifestPath),
    outDir: args.out ? resolve(args.out) : undefined,
    renderer: args.renderer,
  });
  console.log(JSON.stringify(report, null, 2));
  return report.ok ? 0 : 1;
}

function isMainModule() {
  if (!process.argv[1]) return false;
  try {
    return realpathSync(fileURLToPath(import.meta.url)) === realpathSync(process.argv[1]);
  } catch {
    return resolve(process.argv[1]) === fileURLToPath(import.meta.url);
  }
}

if (isMainModule()) {
  process.exitCode = await main(process.argv.slice(2));
}
