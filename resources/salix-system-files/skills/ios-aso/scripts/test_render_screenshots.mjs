import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { mkdtemp, readFile, rm, symlink, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, test } from "node:test";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";
import { deflateSync } from "node:zlib";

import { DEVICES, decodePng, render } from "./render_screenshots.mjs";

const SCRIPT = fileURLToPath(new URL("./render_screenshots.mjs", import.meta.url));
let dir;

before(async () => {
  dir = await mkdtemp(join(tmpdir(), "aso-shots-"));
});
after(async () => {
  await rm(dir, { recursive: true, force: true });
});

// An RGBA PNG (color type 6) of one color, as a device capture or a browser writes it.
function rgbaPng(width, height, [r, g, b, a]) {
  const raw = Buffer.alloc((width * 4 + 1) * height);
  for (let y = 0; y < height; y++) {
    for (let x = 0; x < width; x++) raw.set([r, g, b, a], y * (width * 4 + 1) + 1 + x * 4);
  }
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(width, 0);
  ihdr.writeUInt32BE(height, 4);
  ihdr[8] = 8;
  ihdr[9] = 6;
  const chunk = (type, data) => {
    const out = Buffer.alloc(12 + data.length);
    out.writeUInt32BE(data.length, 0);
    out.write(type, 4, "ascii");
    data.copy(out, 8);
    out.writeUInt32BE(crc(Buffer.concat([Buffer.from(type), data])), 8 + data.length);
    return out;
  };
  return Buffer.concat([Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]), chunk("IHDR", ihdr), chunk("IDAT", deflateSync(raw)), chunk("IEND", Buffer.alloc(0))]);
}

function crc(buf) {
  let c = ~0;
  for (const byte of buf) {
    c ^= byte;
    for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
  }
  return ~c >>> 0;
}

function pixel(decoded, x, y) {
  const o = (y * decoded.width + x) * 4;
  return Array.from(decoded.rgba.subarray(o, o + 4));
}

test("builtin renderer writes exact-size RGB PNGs per locale and device with the screenshot framed", async () => {
  await writeFile(join(dir, "raw.png"), rgbaPng(40, 80, [220, 20, 60, 255]));
  const manifest = {
    devices: ["iphone-6.9", "ipad-13"],
    style: { background: { from: "#000000", to: "#0000FF", angle: 180 } },
    screens: [{
      id: "Home Screen",
      screenshot: "raw.png",
      text: { "en-US": { title: "Plan your day", subtitle: "In one chat" }, "es-MX": { title: "Planea tu dia" } },
    }],
  };
  const report = await render(manifest, { baseDir: dir, outDir: "out", renderer: "builtin" });
  assert.equal(report.ok, true, JSON.stringify(report.errors));
  assert.equal(report.renderer, "builtin");
  assert.deepEqual(
    report.files.map((f) => f.path.slice(dir.length + 1)).sort(),
    [
      "out/en-US/ipad-13/01-home-screen.png",
      "out/en-US/iphone-6.9/01-home-screen.png",
      "out/es-MX/ipad-13/01-home-screen.png",
      "out/es-MX/iphone-6.9/01-home-screen.png",
    ],
  );
  for (const file of report.files) {
    const bytes = await readFile(file.path);
    const decoded = decodePng(bytes);
    assert.equal(decoded.colorType, 2, "no alpha channel");
    assert.deepEqual([decoded.width, decoded.height], [DEVICES[file.device].width, DEVICES[file.device].height]);
  }
  const phone = decodePng(await readFile(join(dir, "out/en-US/iphone-6.9/01-home-screen.png")));
  assert.deepEqual(pixel(phone, 2, 2), [0, 0, 0, 255], "gradient starts at the top color");
  assert.deepEqual(pixel(phone, 2, phone.height - 1).slice(0, 2), [0, 0]);
  assert.ok(pixel(phone, 2, phone.height - 1)[2] > 240, "gradient ends at the bottom color");
  assert.deepEqual(pixel(phone, 660, 2000), [220, 20, 60, 255], "screenshot drawn inside the frame");
});

test("text the bitmap font cannot draw is reported, and the file is still written", async () => {
  const report = await render(
    { devices: ["iphone-6.5"], screens: [{ id: "a", text: { "zh-Hans": { title: "每天的 AI 队友" } } }] },
    { baseDir: dir, outDir: "cjk", renderer: "builtin" },
  );
  assert.equal(report.ok, true);
  assert.equal(report.files.length, 1);
  assert.equal(report.warnings[0].code, "glyphs_skipped");
  assert.match(report.warnings[0].message, /每/);
});

test("manifest errors fail without writing files", async () => {
  const report = await render(
    {
      devices: ["iphone-5.5", "iphone-6.9"],
      screens: [{ id: "a", text: { "en-US": { subtitle: "no title" } } }],
    },
    { baseDir: dir, outDir: "bad", renderer: "builtin" },
  );
  assert.equal(report.ok, false);
  assert.deepEqual(report.errors.map((e) => e.code).sort(), ["missing_title", "unknown_device"]);
  const missing = await render(
    { screens: [{ id: "a", screenshot: "nope.png", text: { "en-US": { title: "T" } } }] },
    { baseDir: dir, outDir: "bad", renderer: "builtin" },
  );
  assert.deepEqual(missing.errors.map((e) => e.code), ["screenshot_unreadable"]);
  assert.equal(missing.files.length, 0);
});

function fakeChromium({ width, height, rgba }) {
  const pages = [];
  return {
    pages,
    async launch() {
      return {
        async newPage(options) {
          const page = {
            options,
            async setContent(html) {
              page.html = html;
            },
            async evaluate() {},
            async screenshot() {
              return rgbaPng(width ?? options.viewport.width, height ?? options.viewport.height, rgba);
            },
            async close() {},
          };
          pages.push(page);
          return page;
        },
        async close() {},
      };
    },
  };
}

test("browser captures are flattened to opaque RGB at the device size", async () => {
  await writeFile(join(dir, "shot.png"), rgbaPng(4, 4, [1, 2, 3, 255]));
  const chromium = fakeChromium({ rgba: [255, 255, 255, 0] });
  const report = await render(
    {
      devices: ["iphone-6.5"],
      style: { background: "#102030" },
      screens: [{ id: "a", screenshot: "shot.png", text: { "ar-SA": { title: "<b>مرحبا</b>" } } }],
    },
    { baseDir: dir, outDir: "pw", chromium },
  );
  assert.equal(report.ok, true, JSON.stringify(report.errors));
  assert.equal(report.renderer, "playwright");
  const decoded = decodePng(await readFile(report.files[0].path));
  assert.equal(decoded.colorType, 2);
  assert.deepEqual([decoded.width, decoded.height], [1284, 2778]);
  assert.deepEqual(pixel(decoded, 10, 10), [16, 32, 48, 255], "transparent pixels take the background");
  const { html, options } = chromium.pages[0];
  assert.deepEqual(options.viewport, { width: 1284, height: 2778 });
  assert.match(html, /dir="rtl"/);
  assert.match(html, /&#60;b&#62;مرحبا/);
  assert.match(html, /src="data:image\/png;base64,/);
});

test("a browser capture of the wrong size is an error, and auto falls back without a browser", async () => {
  const wrong = await render(
    { devices: ["ipad-13"], screens: [{ id: "a", text: { "en-US": { title: "T" } } }] },
    { baseDir: dir, outDir: "wrong", chromium: fakeChromium({ width: 1032, height: 1376, rgba: [0, 0, 0, 255] }) },
  );
  assert.equal(wrong.ok, false);
  assert.equal(wrong.errors[0].code, "render_failed");

  const fallback = await render(
    { devices: ["ipad-13"], screens: [{ id: "a", text: { "en-US": { title: "T" } } }] },
    { baseDir: dir, outDir: "fallback", chromium: null },
  );
  assert.equal(fallback.ok, true);
  assert.equal(fallback.renderer, "builtin");
  assert.equal(fallback.warnings[0].code, "builtin_fallback");

  const required = await render(
    { screens: [{ id: "a", text: { "en-US": { title: "T" } } }] },
    { baseDir: dir, outDir: "required", renderer: "playwright", chromium: null },
  );
  assert.equal(required.errors[0].code, "playwright_unavailable");
});

test("CLI prints a JSON report and exits non-zero on errors", async () => {
  const run = promisify(execFile);
  const manifest = join(dir, "cli.json");
  await writeFile(manifest, JSON.stringify({ renderer: "builtin", screens: [{ id: "a", text: { "en-US": { title: "Hi" } } }] }));
  const { stdout } = await run(process.execPath, [SCRIPT, manifest, "--out", join(dir, "cli-out")]);
  const report = JSON.parse(stdout);
  assert.equal(report.ok, true);
  assert.equal(report.files[0].device, "iphone-6.9");

  await writeFile(manifest, JSON.stringify({ screens: [] }));
  await assert.rejects(run(process.execPath, [SCRIPT, manifest]), (error) => error.code === 1);
});

test("zero planned jobs (empty locales) fails with non-zero exit instead of silent empty success", async () => {
  const report = await render(
    { devices: ["iphone-6.9"], screens: [{ id: "home" }] },
    { baseDir: dir, outDir: "empty-locales", renderer: "builtin" },
  );
  assert.equal(report.ok, false);
  assert.equal(report.files.length, 0);
  assert.ok(report.errors.length > 0);

  const run = promisify(execFile);
  const manifest = join(dir, "empty-locales.json");
  await writeFile(manifest, JSON.stringify({ renderer: "builtin", screens: [{ id: "home" }] }));
  await assert.rejects(
    run(process.execPath, [SCRIPT, manifest, "--out", join(dir, "empty-locales-out")]),
    (error) => error.code === 1,
  );
});

test("CLI runs when invoked through a symlink path", async () => {
  const run = promisify(execFile);
  const linkPath = join(dir, "render_link.mjs");
  await symlink(SCRIPT, linkPath);
  const { stdout } = await run(process.execPath, [linkPath, "--list-devices"]);
  const devices = JSON.parse(stdout);
  assert.ok(devices["iphone-6.9"]);
});
