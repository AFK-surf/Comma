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
        readScreenshotName: async () => null,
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
          readScreenshotName: async () => null,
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
        readScreenshotName: async () => null,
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
        readScreenshotName: async () => null,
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
        readScreenshotName: async () => null,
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
          readScreenshotName: async () => null,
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
        readScreenshotName: async () => null,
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

  it("recognizes common macOS screenshot tool prefixes and custom screencapture name while rejecting non-images", async () => {
    const clock = testClock();
    const names = new Map<string, (name: string) => void>();
    const seen: [string, HotFileSource][] = [];
    const stop = watchFileIntents(
      {
        homeDirectory: HOME,
        statProbe: async () => ({ inodeKey: "1:1", mtimeMs: 1 }),
        readScreenshotDirectory: async () => `${HOME}/Desktop`,
        readScreenshotName: async () => "Snap[1]+",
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
    const desktop = names.get(`${HOME}/Desktop`)!;
    const nfdKorean = "스크린샷 2026-12-13.png".normalize("NFD");
    for (const file of [
      "CleanShot 2026-12-13 at 10.20.30.png",
      "微信截图_20261213102030.png",
      "企业微信截图_20261213.png",
      "PinShot_20261213.png",
      "Shottr-2026-12-13.png",
      "Xnip2026-12-13.png",
      "Snipaste_2026-12-13.png",
      "WeChat20261213.png",
      "WXWork_20261213.png",
      "Snap[1]+ 2026-12-13.png",
      nfdKorean,
      "CleanShot 2026-12-13.pdf",
      "Snap[1]+ notes.pdf",
      "Snap[1]+extra.png",
    ])
      desktop(file);
    await clock.advanceTo(clock.now());
    expect(seen).toEqual([
      [`${HOME}/Desktop/CleanShot 2026-12-13 at 10.20.30.png`, "screenshot"],
      [`${HOME}/Desktop/微信截图_20261213102030.png`, "screenshot"],
      [`${HOME}/Desktop/企业微信截图_20261213.png`, "screenshot"],
      [`${HOME}/Desktop/PinShot_20261213.png`, "screenshot"],
      [`${HOME}/Desktop/Shottr-2026-12-13.png`, "screenshot"],
      [`${HOME}/Desktop/Xnip2026-12-13.png`, "screenshot"],
      [`${HOME}/Desktop/Snipaste_2026-12-13.png`, "screenshot"],
      [`${HOME}/Desktop/WeChat20261213.png`, "screenshot"],
      [`${HOME}/Desktop/WXWork_20261213.png`, "screenshot"],
      [`${HOME}/Desktop/Snap[1]+ 2026-12-13.png`, "screenshot"],
      [`${HOME}/Desktop/${nfdKorean}`, "screenshot"],
    ]);
    stop();
  });

  it("waits for readScreenshotName before registering the screenshot directory watcher", async () => {
    const clock = testClock();
    const names = new Map<string, (name: string) => void>();
    const seen: [string, HotFileSource][] = [];
    let resolveName: (value: string | null) => void = noAnswer;
    const stop = watchFileIntents(
      {
        homeDirectory: HOME,
        statProbe: async () => ({ inodeKey: "1:1", mtimeMs: 1 }),
        readScreenshotDirectory: async () => `${HOME}/Desktop`,
        readScreenshotName: () =>
          new Promise((resolve) => {
            resolveName = resolve;
          }),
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
    expect(names.has(`${HOME}/Desktop`)).toBe(false);
    resolveName("MyCap");
    await clock.advanceTo(clock.now());
    names.get(`${HOME}/Desktop`)!("MyCap 2026-12-13.png");
    await clock.advanceTo(clock.now());
    expect(seen).toEqual([[`${HOME}/Desktop/MyCap 2026-12-13.png`, "screenshot"]]);
    stop();
  });

  it("matches additional screenshot tool prefixes without false-matching snippet files", async () => {
    const clock = testClock();
    const names = new Map<string, (name: string) => void>();
    const seen: [string, HotFileSource][] = [];
    const stop = watchFileIntents(
      {
        homeDirectory: HOME,
        statProbe: async () => ({ inodeKey: "1:1", mtimeMs: 1, size: 1024 }),
        readScreenshotDirectory: async () => `${HOME}/Desktop`,
        readScreenshotName: async () => null,
        watchDirectory: (directory, onName) => {
          names.set(directory, onName);
          return () => names.delete(directory);
        },
        now: () => clock.now(),
        setTimer: (ms, fn) => clock.setTimer(ms, fn),
      },
      (path, source) => seen.push([path, source]),
      () => "stamp"
    );
    await clock.advanceTo(clock.now());
    const desktop = names.get(`${HOME}/Desktop`)!;
    for (const file of [
      "Snip_2026.png",
      "iShot_2026.png",
      "PixPin_2026.png",
      "QQ截图2026.png",
      "飞书截图2026.png",
      "snippet.png",
      "snip.ts",
    ])
      desktop(file);
    await clock.advanceTo(clock.now());
    expect(seen).toEqual([
      [`${HOME}/Desktop/Snip_2026.png`, "screenshot"],
      [`${HOME}/Desktop/iShot_2026.png`, "screenshot"],
      [`${HOME}/Desktop/PixPin_2026.png`, "screenshot"],
      [`${HOME}/Desktop/QQ截图2026.png`, "screenshot"],
      [`${HOME}/Desktop/飞书截图2026.png`, "screenshot"],
    ]);
    stop();
  });

  it("retries a 0-byte screenshot once after 150 ms and cancels pending retries on stop", async () => {
    const clock = testClock();
    const names = new Map<string, (name: string) => void>();
    const seen: [string, HotFileSource][] = [];
    const sizes = new Map<string, number>([
      [`${HOME}/Desktop/Screenshot 2026-01-15.png`, 0],
      [`${HOME}/Desktop/Screenshot 2026-01-16.png`, 0],
      [`${HOME}/Desktop/Screenshot 2026-01-17.png`, 0],
    ]);
    const probes: string[] = [];
    const stop = watchFileIntents(
      {
        homeDirectory: HOME,
        statProbe: async (path) => {
          probes.push(path);
          return { inodeKey: "1:1", mtimeMs: 1, size: sizes.get(path) ?? 0 };
        },
        readScreenshotDirectory: async () => `${HOME}/Desktop`,
        readScreenshotName: async () => null,
        watchDirectory: (directory, onName) => {
          names.set(directory, onName);
          return () => names.delete(directory);
        },
        now: () => clock.now(),
        setTimer: (ms, fn) => clock.setTimer(ms, fn),
      },
      (path, source) => seen.push([path, source]),
      () => "stamp"
    );
    await clock.advanceTo(clock.now());
    const desktop = names.get(`${HOME}/Desktop`)!;
    // Case 1: 0 bytes on first stat, finishes writing before 150 ms retry.
    desktop("Screenshot 2026-01-15.png");
    // Case 2: stays 0 bytes on retry, dropped after 1 bounded retry.
    desktop("Screenshot 2026-01-16.png");
    await clock.advanceTo(clock.now());
    expect(seen).toEqual([]);
    sizes.set(`${HOME}/Desktop/Screenshot 2026-01-15.png`, 4096);
    await clock.advanceTo(clock.now() + 150);
    expect(seen).toEqual([[`${HOME}/Desktop/Screenshot 2026-01-15.png`, "screenshot"]]);
    // Case 3: stop() cancels pending retry timer before it fires.
    probes.length = 0;
    desktop("Screenshot 2026-01-17.png");
    await clock.advanceTo(clock.now());
    expect(probes).toEqual([`${HOME}/Desktop/Screenshot 2026-01-17.png`]);
    sizes.set(`${HOME}/Desktop/Screenshot 2026-01-17.png`, 4096);
    stop();
    await clock.advanceTo(clock.now() + 150);
    expect(probes).toEqual([`${HOME}/Desktop/Screenshot 2026-01-17.png`]);
    expect(seen).toEqual([[`${HOME}/Desktop/Screenshot 2026-01-15.png`, "screenshot"]]);
  });
});
