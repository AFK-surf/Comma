import { describe, expect, it } from "vitest";

import { watchFileIntents } from "../file-intent-watchers";
import type { HotFileSource } from "../hot-file-pool";
import { HOME, testClock } from "./fakes";

const noAnswer = () => undefined;

describe("watchFileIntents", () => {
  it("calls a file a finished download only after its browser partial file was seen", async () => {
    const clock = testClock();
    const names = new Map<string, (name: string) => void>();
    const seen: [string, HotFileSource][] = [];
    const stop = watchFileIntents(
      {
        homeDirectory: HOME,
        statProbe: async () => ({ inodeKey: "1:1", mtimeMs: 1 }),
        readScreenshotDirectory: async () => `${HOME}/Desktop`,
        watchDirectory: (directory, onName) => {
          names.set(directory, onName);
          return () => names.delete(directory);
        },
        now: () => clock.now(),
      },
      (path, source) => seen.push([path, source]),
      () => "stamp"
    );
    await clock.advanceTo(clock.now());
    const downloads = names.get(`${HOME}/Downloads`)!;
    downloads("report.pdf.crdownload");
    // The partial file is recorded once its stat answers.
    await clock.advanceTo(clock.now());
    downloads("report.pdf");
    downloads("synced.pdf");
    // An atomic save's temporary is no download.
    downloads("plan.pdf.tmp");
    downloads("plan.pdf");
    names.get(`${HOME}/Desktop`)!("Screenshot 2026-01-15 at 12.00.00.png");
    names.get(`${HOME}/Desktop`)!("截屏 2026-12-10 14.32.png");
    names.get(`${HOME}/Desktop`)!("Screenshotted notes.png");
    await clock.advanceTo(clock.now());
    expect(seen).toEqual([
      [`${HOME}/Downloads/report.pdf`, "download_complete"],
      [`${HOME}/Downloads/synced.pdf`, "user_dir_write"],
      [`${HOME}/Downloads/plan.pdf.tmp`, "user_dir_write"],
      [`${HOME}/Downloads/plan.pdf`, "user_dir_write"],
      [`${HOME}/Desktop/Screenshot 2026-01-15 at 12.00.00.png`, "screenshot"],
      [`${HOME}/Desktop/截屏 2026-12-10 14.32.png`, "screenshot"],
    ]);
    stop();
    expect(names.size).toBe(0);
  });

  it("watches only Downloads and the screenshot folder, the Desktop by default, as before", async () => {
    for (const [screenshots, expected] of [
      // macOS's default: no location set, so the Desktop.
      [null, `${HOME}/Desktop`],
      [`${HOME}/Pictures/Shots`, `${HOME}/Pictures/Shots`],
    ] as const) {
      const clock = testClock();
      const watched: string[] = [];
      const stop = watchFileIntents(
        {
          homeDirectory: HOME,
          statProbe: async () => ({ inodeKey: "1:1", mtimeMs: 1 }),
          readScreenshotDirectory: async () => screenshots,
          watchDirectory: (directory) => {
            watched.push(directory);
            return () => undefined;
          },
          now: () => clock.now(),
        },
        noAnswer,
        () => "stamp"
      );
      await clock.advanceTo(clock.now());
      expect(watched).toEqual([`${HOME}/Downloads`, expected]);
      stop();
    }
  });

  it("finishes a download into T0 only under the account it started under, and a screenshot is an image", async () => {
    const clock = testClock();
    const names = new Map<string, (name: string) => void>();
    const seen: [string, HotFileSource][] = [];
    let account = "a";
    watchFileIntents(
      {
        homeDirectory: HOME,
        statProbe: async () => ({ inodeKey: "1:1", mtimeMs: 1 }),
        readScreenshotDirectory: async () => `${HOME}/Desktop`,
        watchDirectory: (directory, onName) => {
          names.set(directory, onName);
          return () => names.delete(directory);
        },
        now: () => clock.now(),
      },
      (path, source) => seen.push([path, source]),
      () => account
    );
    await clock.advanceTo(clock.now());
    names.get(`${HOME}/Downloads`)!("deck.pdf.crdownload");
    await clock.advanceTo(clock.now());
    account = "b";
    names.get(`${HOME}/Downloads`)!("deck.pdf");
    names.get(`${HOME}/Desktop`)!("Screenshot notes.pdf");
    await clock.advanceTo(clock.now());
    expect(seen).toEqual([[`${HOME}/Downloads/deck.pdf`, "user_dir_write"]]);
  });

  it("never lets a partial file's disappearing record it again under a new account", async () => {
    const clock = testClock();
    const names = new Map<string, (name: string) => void>();
    const seen: [string, HotFileSource][] = [];
    const present = new Set([`${HOME}/Downloads/a.pdf.crdownload`]);
    let account = "a";
    watchFileIntents(
      {
        homeDirectory: HOME,
        statProbe: async (path) =>
          present.has(path) ? { inodeKey: "1:1", mtimeMs: 1 } : null,
        readScreenshotDirectory: async () => `${HOME}/Desktop`,
        watchDirectory: (directory, onName) => {
          names.set(directory, onName);
          return () => names.delete(directory);
        },
        now: () => clock.now(),
      },
      (path, source) => seen.push([path, source]),
      () => account
    );
    await clock.advanceTo(clock.now());
    const downloads = names.get(`${HOME}/Downloads`)!;
    downloads("a.pdf.crdownload");
    await clock.advanceTo(clock.now());
    account = "b";
    // The browser renames the partial file: it disappears (an event, but no file), then the final name appears.
    present.delete(`${HOME}/Downloads/a.pdf.crdownload`);
    present.add(`${HOME}/Downloads/a.pdf`);
    downloads("a.pdf.crdownload");
    await clock.advanceTo(clock.now());
    downloads("a.pdf");
    await clock.advanceTo(clock.now());
    expect(seen).toEqual([[`${HOME}/Downloads/a.pdf`, "user_dir_write"]]);
  });

  it("drops a partial file's late stat once its final name has come", async () => {
    const clock = testClock();
    const names = new Map<string, (name: string) => void>();
    const seen: [string, HotFileSource][] = [];
    let answerPartial: () => void = noAnswer;
    watchFileIntents(
      {
        homeDirectory: HOME,
        statProbe: (path) =>
          path.endsWith(".crdownload")
            ? new Promise((resolve) => {
                answerPartial = () => resolve({ inodeKey: "1:1", mtimeMs: 1 });
              })
            : Promise.resolve({ inodeKey: "1:2", mtimeMs: 1 }),
        readScreenshotDirectory: async () => `${HOME}/Desktop`,
        watchDirectory: (directory, onName) => {
          names.set(directory, onName);
          return () => names.delete(directory);
        },
        now: () => clock.now(),
      },
      (path, source) => seen.push([path, source]),
      () => "a"
    );
    await clock.advanceTo(clock.now());
    const downloads = names.get(`${HOME}/Downloads`)!;
    downloads("a.pdf.crdownload");
    // The final file arrives while the partial file's stat still hangs, then that stat answers late.
    downloads("a.pdf");
    await clock.advanceTo(clock.now());
    answerPartial();
    await clock.advanceTo(clock.now());
    // A later ordinary save of the same name is no download.
    downloads("a.pdf");
    await clock.advanceTo(clock.now());
    expect(seen).toEqual([
      [`${HOME}/Downloads/a.pdf`, "user_dir_write"],
      [`${HOME}/Downloads/a.pdf`, "user_dir_write"],
    ]);
  });

  it("finishes a download into T0 only as the same file its partial was", async () => {
    for (const [finalInode, expected] of [
      ["inode-a", "download_complete"],
      ["inode-b", "user_dir_write"],
    ] as const) {
      const clock = testClock();
      const names = new Map<string, (name: string) => void>();
      const seen: [string, HotFileSource][] = [];
      watchFileIntents(
        {
          homeDirectory: HOME,
          statProbe: async (path) => ({
            inodeKey: path.endsWith(".crdownload") ? "inode-a" : finalInode,
            mtimeMs: 1,
          }),
          readScreenshotDirectory: async () => `${HOME}/Desktop`,
          watchDirectory: (directory, onName) => {
            names.set(directory, onName);
            return () => names.delete(directory);
          },
          now: () => clock.now(),
        },
        (path, source) => seen.push([path, source]),
        () => "a"
      );
      await clock.advanceTo(clock.now());
      const downloads = names.get(`${HOME}/Downloads`)!;
      downloads("reused.pdf.crdownload");
      await clock.advanceTo(clock.now());
      // Renamed (same inode), or cancelled and replaced by another file of the same name (another inode).
      downloads("reused.pdf");
      await clock.advanceTo(clock.now());
      expect(seen).toEqual([[`${HOME}/Downloads/reused.pdf`, expected]]);
    }
  });

  it("keeps a Safari download a T1 candidate: its `.download` is a directory, never confirmed as a partial file", async () => {
    const clock = testClock();
    const names = new Map<string, (name: string) => void>();
    const seen: [string, HotFileSource][] = [];
    watchFileIntents(
      {
        homeDirectory: HOME,
        // The stat probe admits files only: Safari's bundle directory never answers.
        statProbe: async (path) =>
          path.endsWith(".download") ? null : { inodeKey: "1:2", mtimeMs: 1 },
        readScreenshotDirectory: async () => `${HOME}/Desktop`,
        watchDirectory: (directory, onName) => {
          names.set(directory, onName);
          return () => names.delete(directory);
        },
        now: () => clock.now(),
      },
      (path, source) => seen.push([path, source]),
      () => "a"
    );
    await clock.advanceTo(clock.now());
    const downloads = names.get(`${HOME}/Downloads`)!;
    downloads("sample.pdf.download");
    await clock.advanceTo(clock.now());
    downloads("sample.pdf");
    downloads("sample.pdf.download");
    await clock.advanceTo(clock.now());
    expect(seen).toEqual([[`${HOME}/Downloads/sample.pdf`, "user_dir_write"]]);
  });
});
