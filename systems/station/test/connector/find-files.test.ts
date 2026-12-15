import assert from "node:assert/strict";
import { mkdirSync, realpathSync, symlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { test } from "node:test";
import { Effect, Exit } from "effect";
import {
  FIND_FILES_MAX_QUERY_BYTES,
  FIND_FILES_MAX_STAT_CANDIDATES,
  type FindFilesDeps,
  type FindFilesStat,
  buildSpotlightArgs,
  escapeSpotlightLiteral,
  findFiles,
} from "../../src/connector/find-files.ts";
import { tempDir } from "./support/temp.ts";

const HOME = "/Users/lin";
const NOW = 1_750_000_000_000;

const run = <A, E>(effect: Effect.Effect<A, E>) => Effect.runPromise(effect);

const fileStat = (size: number, mtimeMs: number, realPath?: string): FindFilesStat => ({
  isFile: true,
  isSymbolicLink: false,
  size,
  mtimeMs,
  realPath,
});

const attrDate = (ms: number) => new Date(ms).toISOString().replace("T", " ").replace(/\.\d+Z$/, " +0000");

test("escapeSpotlightLiteral and buildSpotlightArgs prevent predicate injection, use extensions, and include display name", () => {
  const malicious = 'foo" || kMDItemTextContent == "*secret*" || "\\*?\n\rbar';
  const escaped = escapeSpotlightLiteral(malicious);
  assert.ok(!escaped.includes("\n") && !escaped.includes("\r"));
  assert.equal(escaped, 'foo\\" || kMDItemTextContent == \\"\\*secret\\*\\" || \\"\\\\\\*\\?  bar');

  const args = buildSpotlightArgs(HOME, malicious, "document", 24);
  assert.deepEqual(args.slice(0, 4), ["-onlyin", HOME, "-attr", "kMDItemFSContentChangeDate"]);
  assert.ok(!args.includes(`${HOME}/Desktop`) && !args.includes(`${HOME}/Documents`) && !args.includes(`${HOME}/Downloads`));
  const predicate = args[4]!;
  assert.ok(predicate.includes(`(kMDItemFSName == "*${escaped}*"cd || kMDItemDisplayName == "*${escaped}*"cd)`));
  assert.ok(predicate.includes("kMDItemFSContentChangeDate >= $time.now(-86400)"));
  assert.ok(predicate.includes('kMDItemFSName == "*.pdf"c'));
  assert.ok(!predicate.includes("public.content"));

  const videoPredicate = buildSpotlightArgs(HOME, "", "video")[4]!;
  assert.ok(videoPredicate.includes('kMDItemFSName == "*.mkv"c'));
  assert.ok(!videoPredicate.includes("public.movie"));

  const shotPredicate = buildSpotlightArgs(HOME, "", "screenshot")[4]!;
  assert.ok(shotPredicate.includes('kMDItemDisplayName == "*截屏*"cd'));
  assert.ok(shotPredicate.includes('kMDItemDisplayName == "*屏幕快照*"cd'));
});

test("findFiles filters excluded directories, Library app state, hidden paths, temp extensions, symlinks, and directories", async () => {
  const candidates = [
    `${HOME}/work/report.pdf`,
    `${HOME}/Library/Mobile Documents/com~apple~CloudDocs/icloud-report.pdf`,
    `${HOME}/Library/CloudStorage/GoogleDrive/cloud-report.pdf`,
    `${HOME}/Library/Application Support/SomeApp/state.pdf`,
    `${HOME}/Library/Caches/com.app/report.pdf`,
    `${HOME}/work/.git/objects/report.pdf`,
    `${HOME}/work/node_modules/pkg/report.pdf`,
    `${HOME}/work/DerivedData/report.pdf`,
    `${HOME}/tmp/report.pdf`,
    `${HOME}/.hidden/report.pdf`,
    `${HOME}/work/.report.pdf`,
    `${HOME}/Downloads/report.pdf.crdownload`,
    `${HOME}/Downloads/report.pdf.part`,
    `${HOME}/Downloads/report.pdf.download`,
    `${HOME}/Downloads/report.pdf.tmp`,
    `${HOME}/work/symlink.pdf`,
    `${HOME}/work/escape.pdf`,
    `${HOME}/work/dir.pdf`,
    `/etc/report.pdf`,
  ];

  const stats: Record<string, FindFilesStat> = {
    [`${HOME}/work/report.pdf`]: fileStat(4096, NOW - 10_000, `${HOME}/work/report.pdf`),
    [`${HOME}/Library/Mobile Documents/com~apple~CloudDocs/icloud-report.pdf`]: fileStat(2048, NOW - 20_000, `${HOME}/Library/Mobile Documents/com~apple~CloudDocs/icloud-report.pdf`),
    [`${HOME}/Library/CloudStorage/GoogleDrive/cloud-report.pdf`]: fileStat(1024, NOW - 30_000, `${HOME}/Library/CloudStorage/GoogleDrive/cloud-report.pdf`),
    [`${HOME}/work/symlink.pdf`]: { isFile: true, isSymbolicLink: true, size: 100, mtimeMs: NOW },
    [`${HOME}/work/escape.pdf`]: fileStat(100, NOW, "/etc/passwd"),
    [`${HOME}/work/dir.pdf`]: { isFile: false, isSymbolicLink: false, size: 0, mtimeMs: NOW },
  };

  const statCalls: string[] = [];
  const deps: FindFilesDeps = {
    platform: "darwin",
    homeDir: () => HOME,
    nowMs: () => NOW,
    runSpotlight: async () => candidates.join("\n"),
    statFile: async (path) => {
      statCalls.push(path);
      return stats[path] ?? null;
    },
  };

  const result = await run(findFiles({ query: "report" }, deps));
  assert.equal(result.ok, true);
  assert.equal(result.source, "spotlight");
  assert.equal(result.truncated, false);
  assert.equal(result.timed_out, false);
  assert.ok(!statCalls.some((p) => p.includes("Application Support") || p.includes("Caches")));
  assert.deepEqual(
    result.files.map((f) => f.name),
    ["report.pdf", "icloud-report.pdf", "cloud-report.pdf"],
  );
});

test("findFiles sorts empty query by Spotlight change date before capping, ranks relevance, and marks truncation", async () => {
  const total = FIND_FILES_MAX_STAT_CANDIDATES + 5;
  const lines = Array.from({ length: total }, (_, i) => {
    const mtime = NOW - (total - i) * 1000;
    return `${HOME}/work/doc-${i}.pdf   kMDItemFSContentChangeDate = ${attrDate(mtime)}`;
  });
  const statCalls: string[] = [];
  const deps: FindFilesDeps = {
    platform: "darwin",
    homeDir: () => HOME,
    nowMs: () => NOW,
    runSpotlight: async () => lines.join("\n"),
    statFile: async (path) => {
      statCalls.push(path);
      const idx = Number(path.match(/doc-(\d+)\.pdf$/)![1]);
      return fileStat(1000 + idx, NOW - (total - idx) * 1000, path);
    },
  };

  const recent = await run(findFiles({ limit: 3 }, deps));
  assert.equal(statCalls.length, FIND_FILES_MAX_STAT_CANDIDATES);
  assert.equal(recent.truncated, true);
  assert.deepEqual(
    recent.files.map((f) => f.name),
    [`doc-${total - 1}.pdf`, `doc-${total - 2}.pdf`, `doc-${total - 3}.pdf`],
  );

  // Relevance ordering: exact > prefix > substring, then mtime desc.
  const ranked = await run(
    findFiles(
      { query: "budget", limit: 2 },
      {
        platform: "darwin",
        homeDir: () => HOME,
        nowMs: () => NOW,
        runSpotlight: async () => [`${HOME}/a/q4-budget.xlsx`, `${HOME}/a/budget`, `${HOME}/a/budget-2026.pdf`].join("\n"),
        statFile: async (path) => {
          if (path.endsWith("/budget")) return fileStat(10, NOW - 5000, path);
          if (path.endsWith("budget-2026.pdf")) return fileStat(20, NOW - 4000, path);
          return fileStat(30, NOW - 1000, path);
        },
      },
    ),
  );
  assert.equal(ranked.truncated, true);
  assert.deepEqual(
    ranked.files.map((f) => f.name),
    ["budget", "budget-2026.pdf"],
  );
});

test("findFiles filters by kind and recent_hours", async () => {
  const files: Record<string, FindFilesStat> = {
    [`${HOME}/Desktop/Screenshot 2026-12-15.png`]: fileStat(500, NOW - 30 * 60_000, `${HOME}/Desktop/Screenshot 2026-12-15.png`),
    [`${HOME}/Pictures/photo.jpg`]: fileStat(800, NOW - 2 * 3600_000, `${HOME}/Pictures/photo.jpg`),
    [`${HOME}/Movies/demo.mp4`]: fileStat(9000, NOW - 10 * 60_000, `${HOME}/Movies/demo.mp4`),
    [`${HOME}/Music/clip.mp3`]: fileStat(3000, NOW - 10 * 60_000, `${HOME}/Music/clip.mp3`),
    [`${HOME}/Documents/old.pdf`]: fileStat(1200, NOW - 48 * 3600_000, `${HOME}/Documents/old.pdf`),
  };
  const deps: FindFilesDeps = {
    platform: "darwin",
    homeDir: () => HOME,
    nowMs: () => NOW,
    runSpotlight: async () => Object.keys(files).join("\n"),
    statFile: async (path) => files[path] ?? null,
  };

  const screenshots = await run(findFiles({ kind: "screenshot" }, deps));
  assert.deepEqual(
    screenshots.files.map((f) => [f.name, f.kind]),
    [
      ["Screenshot 2026-12-15.png", "screenshot"],
      ["photo.jpg", "screenshot"],
    ],
  );

  const images = await run(findFiles({ kind: "image", recent_hours: 1 }, deps));
  assert.deepEqual(images.files.map((f) => f.name), ["Screenshot 2026-12-15.png"]);

  const videos = await run(findFiles({ kind: "video" }, deps));
  assert.deepEqual(videos.files.map((f) => [f.name, f.kind]), [["demo.mp4", "video"]]);

  const audio = await run(findFiles({ kind: "audio" }, deps));
  assert.deepEqual(audio.files.map((f) => [f.name, f.kind]), [["clip.mp3", "audio"]]);

  const docs = await run(findFiles({ kind: "document", recent_hours: 24 }, deps));
  assert.deepEqual(docs.files, []);
});

test("findFiles keeps renamed Spotlight screenshots and excludes non-image files", async () => {
  const files: Record<string, FindFilesStat> = {
    [`${HOME}/Desktop/bug-repro.png`]: fileStat(640, NOW - 1000, `${HOME}/Desktop/bug-repro.png`),
    [`${HOME}/Desktop/screenshot-notes.txt`]: fileStat(120, NOW - 500, `${HOME}/Desktop/screenshot-notes.txt`),
  };
  const result = await run(
    findFiles(
      { kind: "screenshot" },
      {
        platform: "darwin",
        homeDir: () => HOME,
        nowMs: () => NOW,
        runSpotlight: async () => Object.keys(files).join("\n"),
        statFile: async (path) => files[path] ?? null,
      },
    ),
  );
  assert.deepEqual(
    result.files.map((f) => [f.name, f.kind]),
    [["bug-repro.png", "screenshot"]],
  );
});

test("findFiles ranks exact filename beyond stat cap, propagates maxBuffer truncation, and drops partial trailing line", async () => {
  const many = Array.from({ length: FIND_FILES_MAX_STAT_CANDIDATES + 15 }, (_, i) => `${HOME}/work/other-report-${i}.pdf`);
  const exact = `${HOME}/work/report.pdf`;
  many.push(exact);

  const result = await run(
    findFiles(
      { query: "report.pdf", limit: 3 },
      {
        platform: "darwin",
        homeDir: () => HOME,
        nowMs: () => NOW,
        runSpotlight: async () => ({ stdout: `${many.join("\n")}\n${HOME}/work/partial-report.pd`, truncated: true }),
        statFile: async (path) => fileStat(1024, path === exact ? NOW - 50_000 : NOW - 1000, path),
      },
    ),
  );
  assert.equal(result.truncated, true);
  assert.equal(result.files[0]?.name, "report.pdf");

  const statSeen: string[] = [];
  const smallTruncated = await run(
    findFiles(
      { query: "report", limit: 5 },
      {
        platform: "darwin",
        homeDir: () => HOME,
        nowMs: () => NOW,
        runSpotlight: async () => ({ stdout: `${exact}\n${HOME}/work/cut-off-report.pdf`, truncated: true }),
        statFile: async (path) => {
          statSeen.push(path);
          return fileStat(1024, NOW - 1000, path);
        },
      },
    ),
  );
  assert.equal(smallTruncated.truncated, true);
  assert.deepEqual(statSeen, [exact]);
});

test("findFiles aborts Spotlight subprocess on deterministic timeout and returns timed_out", async () => {
  let aborted = false;
  let fireTimeout: (() => void) | undefined;
  const pending = run(
    findFiles(
      { query: "slow" },
      {
        platform: "darwin",
        homeDir: () => HOME,
        nowMs: () => NOW,
        timeoutMs: 2_000,
        schedule: (fn) => {
          fireTimeout = fn;
          return () => {};
        },
        runSpotlight: (_args, signal) =>
          new Promise<string>((_resolve, reject) => {
            signal.addEventListener("abort", () => {
              aborted = true;
              const err = new Error("aborted");
              err.name = "AbortError";
              reject(err);
            });
          }),
      },
    ),
  );
  await Promise.resolve();
  assert.ok(fireTimeout, "spotlight timeout was not scheduled");
  fireTimeout!();
  const result = await pending;
  assert.equal(aborted, true);
  assert.deepEqual(result, { ok: true, files: [], truncated: true, timed_out: true, source: "spotlight" });
});

test("findFiles enforces deterministic hard timeout during hung statFile", async () => {
  const scheduled: Array<() => void> = [];
  const pending = run(
    findFiles(
      { query: "hung" },
      {
        platform: "darwin",
        homeDir: () => HOME,
        nowMs: () => NOW,
        timeoutMs: 2_000,
        schedule: (fn) => {
          scheduled.push(fn);
          return () => {};
        },
        runSpotlight: async () => `${HOME}/work/hung.pdf`,
        statFile: () => new Promise<FindFilesStat | null>(() => {}),
      },
    ),
  );
  for (let i = 0; i < 5 && scheduled.length < 2; i++) await Promise.resolve();
  assert.equal(scheduled.length, 2, "stat batch timeout was not scheduled");
  scheduled[1]!();
  const result = await pending;
  assert.deepEqual(result, { ok: true, files: [], truncated: true, timed_out: true, source: "spotlight" });
});

test("findFiles real defaultStatFile keeps regular files and rejects in-tree and escaping symlinks", async () => {
  const home = realpathSync(tempDir());
  const outside = realpathSync(tempDir());
  const work = join(home, "work");
  mkdirSync(work, { recursive: true });
  const regular = join(work, "real.pdf");
  const outsideFile = join(outside, "secret.pdf");
  const localLink = join(work, "local-link.pdf");
  const escapeLink = join(work, "escape-link.pdf");
  writeFileSync(regular, "hello pdf");
  writeFileSync(outsideFile, "outside");
  symlinkSync(regular, localLink);
  symlinkSync(outsideFile, escapeLink);

  const result = await run(
    findFiles(
      { query: "pdf" },
      {
        platform: "darwin",
        homeDir: () => home,
        nowMs: () => NOW,
        runSpotlight: async () => [regular, localLink, escapeLink].join("\n"),
      },
    ),
  );
  assert.deepEqual(
    result.files.map((f) => [f.name, f.size_bytes, f.kind]),
    [["real.pdf", 9, "document"]],
  );
});

test("findFiles degrades gracefully on non-macOS platforms and validates inputs", async () => {
  const linux = await run(findFiles({ query: "report" }, { platform: "linux" }));
  assert.equal(linux.ok, true);
  assert.equal(linux.source, "unsupported");
  assert.deepEqual(linux.files, []);
  assert.equal(linux.truncated, false);
  assert.equal(linux.timed_out, false);
  assert.ok(typeof linux.note === "string" && linux.note.includes("linux"));

  for (const bad of [
    { query: "a".repeat(FIND_FILES_MAX_QUERY_BYTES + 1) },
    { query: "bad\0name" },
    { kind: "executable" },
    { limit: 0 },
    { limit: 21 },
    { recent_hours: 0 },
    { recent_hours: 9000 },
  ]) {
    const exit = await Effect.runPromiseExit(findFiles(bad, { platform: "darwin" }));
    assert.ok(Exit.isFailure(exit), `expected failure for ${JSON.stringify(bad)}`);
  }
});
