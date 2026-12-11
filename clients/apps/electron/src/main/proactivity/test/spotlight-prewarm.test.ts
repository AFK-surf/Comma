import { describe, expect, it } from "vitest";

import {
  parseMdfindLine,
  PREWARM_DEADLINE_MS,
  PREWARM_MAX_FILES,
  prewarmRecentFiles,
  type MdfindRunner,
  type PrewarmedFile,
} from "../spotlight-prewarm";
import { HOME, testClock } from "./fakes";

describe("prewarmRecentFiles", () => {
  it("reads the three channels in order, once per file, and admits the oldest first", async () => {
    const clock = testClock();
    const calls: string[][] = [];
    const answers = [
      [
        `${HOME}/Downloads/Q4-Review.pdf   kMDItemLastUsedDate = 2026-12-11 00:31:16 +0000   kMDItemFSContentChangeDate = 2026-09-20 10:00:00 +0000`,
        `${HOME}/Desktop/budget.xlsx   kMDItemLastUsedDate = 2026-12-01 08:00:00 +0000   kMDItemFSContentChangeDate = (null)`,
        `${HOME}/Projects/no-date.pdf   kMDItemLastUsedDate = (null)   kMDItemFSContentChangeDate = (null)`,
      ],
      [
        `${HOME}/Downloads/plan.docx   kMDItemFSContentChangeDate = 2026-12-09 10:00:00 +0000`,
      ],
      [
        // Already found by an earlier channel.
        `${HOME}/Downloads/Q4-Review.pdf   kMDItemFSContentChangeDate = 2026-11-20 10:00:00 +0000`,
        `${HOME}/Downloads/contract.pdf   kMDItemFSContentChangeDate = 2026-11-15 10:00:00 +0000`,
      ],
    ];
    const run: MdfindRunner = async (args, onLine) => {
      calls.push(args);
      for (const line of answers[calls.length - 1] ?? []) onLine(line);
    };
    const admitted: PrewarmedFile[] = [];
    prewarmRecentFiles(
      { clock, homeDirectory: HOME, run, exists: () => true },
      (file) => {
        admitted.push(file);
      }
    );
    await clock.advanceTo(clock.now());
    expect(calls).toEqual([
      [
        "-attr",
        "kMDItemLastUsedDate",
        "-attr",
        "kMDItemFSContentChangeDate",
        "-onlyin",
        HOME,
        'kMDItemLastUsedDate >= $time.today(-30) && kMDItemContentTypeTree != "public.folder"',
      ],
      [
        "-attr",
        "kMDItemFSContentChangeDate",
        "-onlyin",
        `${HOME}/Downloads`,
        expect.stringMatching(/^kMDItemFSContentChangeDate >= \$time\.today\(-7\) && /),
      ],
      [
        "-attr",
        "kMDItemFSContentChangeDate",
        "-onlyin",
        `${HOME}/Downloads`,
        expect.stringMatching(
          /^kMDItemFSContentChangeDate >= \$time\.today\(-30\) && /
        ),
      ],
    ]);
    // Never a search inside a folder macOS asks the person for (it would wait on that question).
    for (const folder of [
      "Desktop",
      "Documents",
      "Library/Mobile Documents/com~apple~CloudDocs",
    ])
      expect(calls.flat()).not.toContain(`${HOME}/${folder}`);
    expect(admitted).toEqual([
      { path: `${HOME}/Projects/no-date.pdf` },
      {
        path: `${HOME}/Downloads/contract.pdf`,
        modifiedAtMs: Date.UTC(2026, 10, 15, 10),
      },
      { path: `${HOME}/Desktop/budget.xlsx`, openedAtMs: Date.UTC(2026, 11, 1, 8) },
      { path: `${HOME}/Downloads/plan.docx`, modifiedAtMs: Date.UTC(2026, 11, 9, 10) },
      // Opened lately, changed a quarter ago: the probe knows both.
      {
        path: `${HOME}/Downloads/Q4-Review.pdf`,
        openedAtMs: Date.UTC(2026, 11, 11, 0, 31, 16),
        modifiedAtMs: Date.UTC(2026, 8, 20, 10),
      },
    ]);
    // Without a Downloads folder only the first channel runs.
    const bare: string[][] = [];
    prewarmRecentFiles(
      {
        clock,
        homeDirectory: HOME,
        exists: () => false,
        run: async (args) => {
          bare.push(args);
        },
      },
      () => undefined
    );
    await clock.advanceTo(clock.now());
    expect(bare).toHaveLength(1);
  });

  it("counts only files the pool would take toward the 500", async () => {
    const clock = testClock();
    const admitted: string[] = [];
    prewarmRecentFiles(
      {
        clock,
        homeDirectory: HOME,
        tmpDirectories: ["/private/tmp/comma"],
        exists: () => true,
        run: async (args, onLine) => {
          if (args.includes("-onlyin") && args[args.indexOf("-onlyin") + 1] !== HOME)
            return;
          for (let i = 0; i < PREWARM_MAX_FILES; i++) {
            onLine(`${HOME}/node_modules/pkg/f${i}.pdf`);
            onLine(`${HOME}/.cache/f${i}.pdf`);
            onLine(`${HOME}/Library/Caches/f${i}.pdf`);
            onLine(`/private/tmp/comma/f${i}.pdf`);
            onLine(`${HOME}/Downloads/setup${i}.dmg`);
          }
          for (let i = 0; i < PREWARM_MAX_FILES + 10; i++)
            onLine(`${HOME}/Documents/f${i}.pdf`);
        },
      },
      (file) => {
        admitted.push(file.path);
      }
    );
    await clock.advanceTo(clock.now());
    expect(admitted).toHaveLength(PREWARM_MAX_FILES);
    expect(admitted.every((path) => path.startsWith(`${HOME}/Documents/`))).toBe(true);
  });

  it("stops at 500 files or 2 s, and when stopped admits nothing more", async () => {
    const clock = testClock();
    const admitted: string[] = [];
    let calls = 0;
    prewarmRecentFiles(
      {
        clock,
        homeDirectory: HOME,
        exists: () => true,
        run: async (_args, onLine) => {
          calls++;
          for (let i = 0; i < PREWARM_MAX_FILES + 50; i++)
            onLine(`${HOME}/Documents/f${i}.pdf`);
        },
      },
      (file) => {
        admitted.push(file.path);
      }
    );
    await clock.advanceTo(clock.now());
    expect(admitted).toHaveLength(PREWARM_MAX_FILES);
    expect(calls).toBe(1);

    const slow = testClock();
    let aborted = false;
    const later: string[] = [];
    const { stop } = prewarmRecentFiles(
      {
        clock: slow,
        homeDirectory: HOME,
        exists: () => true,
        run: (_args, onLine, signal) =>
          new Promise((resolve) => {
            onLine(`${HOME}/Documents/early.pdf`);
            signal.addEventListener("abort", () => {
              aborted = true;
              resolve();
            });
          }),
      },
      async (file) => {
        later.push(file.path);
        stop();
      }
    );
    await slow.advanceTo(slow.now() + PREWARM_DEADLINE_MS);
    await slow.advanceTo(slow.now());
    expect(aborted).toBe(true);
    // What was read before the deadline is admitted; after `stop` nothing else is.
    expect(later).toEqual([`${HOME}/Documents/early.pdf`]);
  });
});

describe("parseMdfindLine", () => {
  const both = ["kMDItemLastUsedDate", "kMDItemFSContentChangeDate"];

  it("reads a path and each of its dates, and refuses anything that is no absolute path", () => {
    // As `mdfind -attr kMDItemLastUsedDate -attr kMDItemFSContentChangeDate` prints it.
    expect(
      parseMdfindLine(
        "/Users/a/My File   x.pdf   kMDItemLastUsedDate = 2026-12-10 19:58:59 +0900   kMDItemFSContentChangeDate = 2026-09-01 08:00:00 +0000",
        both
      )
    ).toEqual({
      path: "/Users/a/My File   x.pdf",
      openedAtMs: Date.UTC(2026, 11, 10, 10, 58, 59),
      modifiedAtMs: Date.UTC(2026, 8, 1, 8),
    });
    expect(
      parseMdfindLine(
        "/Users/a/b.pdf   kMDItemLastUsedDate = (null)   kMDItemFSContentChangeDate = 2026-09-01 08:00:00 +0000",
        both
      )
    ).toEqual({ path: "/Users/a/b.pdf", modifiedAtMs: Date.UTC(2026, 8, 1, 8) });
    expect(parseMdfindLine("relative.pdf", both)).toBeNull();
    expect(
      parseMdfindLine("/Users/a/plain.pdf", ["kMDItemFSContentChangeDate"])
    ).toEqual({
      path: "/Users/a/plain.pdf",
    });
  });
});
