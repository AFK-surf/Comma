// The Drive daemon the Windows packages carry (synch.exe), for the drill's inheriting build: the pinned release archive
// the Electron app and the staging build take (clients/apps/electron/scripts/synch-release.ts), its SHA-256 checked,
// from the public release; retried, as GitHub's release downloads answer 5xx now and then.
//
//   node windows-drill/fetch-synch.mjs <out dir>     (prints the path of synch.exe)
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { copyFileSync, mkdirSync, mkdtempSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { synchReleaseArchive, synchReleaseBaseUrl } from "../../../../../apps/electron/scripts/synch-release.ts";

const out = resolve(process.argv[2] ?? "");
mkdirSync(out, { recursive: true });
const { archive, sha256 } = synchReleaseArchive("win32", "x64");
const url = `${synchReleaseBaseUrl}/${archive}`;
let bytes;
for (let attempt = 1; ; attempt++) {
  try {
    const res = await fetch(url, { redirect: "follow" });
    if (!res.ok) throw new Error(`HTTP ${res.status}`);
    bytes = Buffer.from(await res.arrayBuffer());
    break;
  } catch (e) {
    if (attempt >= 5) throw new Error(`fetching ${url}: ${e.message}`);
    console.error(`fetching ${url}: ${e.message}, again in ${attempt * 5} s`);
    await new Promise((r) => setTimeout(r, attempt * 5000));
  }
}
if (createHash("sha256").update(bytes).digest("hex") !== sha256) throw new Error(`${archive}: SHA-256 mismatch`);
const dir = mkdtempSync(join(tmpdir(), "drill-synch-"));
try {
  const file = join(dir, archive);
  writeFileSync(file, bytes);
  const tar = join(process.env.SystemRoot ?? "C:\\Windows", "System32", "tar.exe");
  const r = spawnSync(tar, ["-xf", file, "-C", dir], { stdio: "inherit" });
  if (r.status !== 0) throw new Error(`tar exited with ${r.status}`);
  const find = (d) => {
    for (const e of readdirSync(d, { withFileTypes: true })) {
      const p = join(d, e.name);
      if (e.isDirectory()) { const f = find(p); if (f) return f; }
      else if (e.name === "synch.exe") return p;
    }
  };
  const bin = find(dir);
  if (!bin) throw new Error(`${archive} has no synch.exe`);
  copyFileSync(bin, join(out, "synch.exe"));
  console.log(join(out, "synch.exe"));
} finally {
  rmSync(dir, { recursive: true, force: true });
}
