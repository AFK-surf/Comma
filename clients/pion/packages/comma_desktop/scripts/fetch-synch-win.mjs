import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdtempSync, readdirSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { synchReleaseArchive, synchReleaseBaseUrl } from "../../../../apps/electron/scripts/synch-release.ts";

const { archive, sha256 } = synchReleaseArchive("win32", "x64");
const res = await fetch(`${synchReleaseBaseUrl}/${archive}`, { redirect: "follow", signal: AbortSignal.timeout(30000) });
if (!res.ok) throw new Error(`Fetching ${archive} failed: HTTP ${res.status}`);
const bytes = Buffer.from(await res.arrayBuffer());
if (createHash("sha256").update(bytes).digest("hex") !== sha256) throw new Error(`${archive}: SHA-256 mismatch`);
const dir = mkdtempSync(join(process.argv[2], "synch-"));
try {
  writeFileSync(join(dir, archive), bytes);
  const tar = join(process.env.SystemRoot ?? "C:\\Windows", "System32", "tar.exe");
  const r = spawnSync(tar, ["-xf", join(dir, archive), "-C", dir], { stdio: "inherit" });
  if (r.status !== 0) throw new Error(`tar extract failed (${r.status})`);
  const bin = find(dir);
  if (!bin) throw new Error(`${archive} does not contain synch.exe`);
  renameSync(bin, process.argv[3]);
} finally {
  rmSync(dir, { recursive: true, force: true });
}

function find(folder) {
  for (const entry of readdirSync(folder, { withFileTypes: true })) {
    const path = join(folder, entry.name);
    if (entry.isDirectory()) {
      const bin = find(path);
      if (bin) return bin;
    } else if (entry.name === "synch.exe") {
      return path;
    }
  }
}
