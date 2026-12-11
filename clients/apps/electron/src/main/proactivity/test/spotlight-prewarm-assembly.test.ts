// Spotlight's warm-up as the app assembles it (`createMacProactivityService`: the real service, the real warm-up and
// its parsing), with only the machine's edge replaced: `mdfind` (scripted lines in its `-attr` format), the file
// system's `realpath` and `stat`, the sensor's socket and launch (the sensor speaks its real protocol), the card host's
// process and the ranker's endpoint.
import { homedir } from "node:os";
import { defaultProactivitySettings } from "@comma/native-bridge";
import { describe, expect, it } from "vitest";

import { createMacProactivityService } from "..";
import type { FileDecideRequest } from "../lane-f-engine";
import type { MdfindRunner } from "../spotlight-prewarm";
import { focus, testClock } from "./fakes";

const HOME = homedir();
const DAY = 86_400_000;

/** `2026-01-01 00:00:00 +0000`, as `mdfind -attr` prints a date. */
const mdDate = (ms: number) =>
  new Date(ms).toISOString().replace("T", " ").slice(0, 19) + " +0000";

function machine({ realpathMs = 0 }: { realpathMs?: number } = {}) {
  const clock = testClock();
  const requests: FileDecideRequest[] = [];
  /** Each `mdfind` channel 1 asked (one per batch), and the file it answers for the account signed in then. */
  const batches: string[] = [];
  let answer: string | string[] = "board review.key";
  const realpaths: string[] = [];
  let holdRealpath: Promise<void> | undefined;
  let token = "";
  let sensorSays: ((line: string) => void) | undefined;
  let sensorCloses: (() => void) | undefined;
  /** Whether `mdfind` keeps reading until it is stopped, and how many times it was stopped. */
  let indexOpen = false;
  let indexStops = 0;
  /** How long ago the index says the files were last used and last changed. */
  let indexDates = { usedAgo: 20 * DAY, changedAgo: 80 * DAY };
  /** What `stat` finds for a path now, where the test says: `null` is a file that is gone. */
  const stats = new Map<string, number | null>();
  const mdfind: MdfindRunner = async (args, onLine, signal) => {
    // Channel 1, the whole home folder; Downloads' channels find nothing here.
    if (args[args.indexOf("-onlyin") + 1] !== HOME) return;
    if (indexOpen) {
      batches.push("…");
      await new Promise<void>((resolve) =>
        signal.addEventListener("abort", () => {
          indexStops++;
          resolve();
        })
      );
      return;
    }
    const files = typeof answer === "string" ? [answer] : answer;
    batches.push(files.join(","));
    const now = clock.now();
    files.forEach((name, i) =>
      onLine(
        `${HOME}/Projects/${name}   kMDItemLastUsedDate = ${mdDate(now - indexDates.usedAgo + i * 1_000)}   kMDItemFSContentChangeDate = ${mdDate(now - indexDates.changedAgo)}`
      )
    );
  };
  const service = createMacProactivityService({
    clock,
    prepareHelperApp: async () => "/Applications/Comma Computer Use.app",
    cardHostPath: "/x/ProactiveFileCardHost",
    createThumbnail: async () => ({
      isEmpty: () => true,
      toPNG: () => Buffer.alloc(0),
    }),
    fileDecide: async (request) => {
      requests.push(request);
      return { need_bp: 9_000, pick: "c0", top1_bp: 9_000, margin_bp: 5_000 };
    },
    publish: () => {},
    machine: {
      openSensorListener: async (_parent, onConnection) => {
        onConnection({
          write: () => {},
          onLine: (listener) => (sensorSays = listener),
          onClose: (listener) => (sensorCloses = listener),
          close: () => {},
        });
        return { socketPath: "/sensor/s", close: async () => {} };
      },
      // The sensor is launched; it says hello only when the test says so.
      launchSensor: async (args) => {
        token = args.token;
      },
      spawnCardHost: () => ({
        write: () => {},
        onLine: (listener) => listener(JSON.stringify({ type: "ready" })),
        onExit: () => {},
        kill: () => {},
      }),
      watchFiles: () => Object.assign(() => {}, { reset: () => {} }),
      mdfind,
      realpath: async (path) => {
        realpaths.push(path);
        await holdRealpath;
        if (realpathMs > 0)
          await new Promise<void>((resolve) => clock.setTimer(realpathMs, resolve));
        return path;
      },
      statProbe: async (path) => {
        const found = stats.has(path) ? stats.get(path)! : clock.now() - 80 * DAY;
        return found === null ? null : { inodeKey: `1:${path}`, mtimeMs: found };
      },
    },
  });
  const settle = async () => {
    for (let i = 0; i < 30; i++) await clock.advanceTo(clock.now());
  };
  const say = (message: unknown) => sensorSays!(JSON.stringify(message));
  const environment = (locked: boolean, accessibilityGranted = true) =>
    say({
      type: "environment",
      locked,
      sessionActive: true,
      screenSharing: false,
      accessibilityGranted,
      computerUseActive: false,
    });
  return {
    clock,
    service,
    requests,
    batches,
    realpaths,
    settle,
    environment,
    answer: (name: string | string[]) => (answer = name),
    dates: (dates: typeof indexDates) => (indexDates = dates),
    /** `stat` now finds `path` changed at `mtimeMs`, or (null) not at all. */
    stat: (path: string, mtimeMs: number | null) => stats.set(path, mtimeMs),
    keepIndexOpen: () => (indexOpen = true),
    indexStops: () => indexStops,
    hold: (until: Promise<void> | undefined) => (holdRealpath = until),
    say,
    /** The sensor's hello alone: the Mac's state is not reported yet. */
    helloOnly: (accessibilityGranted = true) =>
      say({ type: "hello", token, protocol: 2, pid: 7, accessibilityGranted }),
    /** As a sensor starts on an unlocked Mac: its hello, then its first report of the Mac's state. */
    hello: () => {
      say({ type: "hello", token, protocol: 2, pid: 7, accessibilityGranted: true });
      environment(false);
    },
    /** The sensor's connection goes away. */
    closeSensor: () => sensorCloses?.(),
    async on(sessionId = "s1") {
      service.setAuthorization({ sessionId, workspaceId: "w1" });
      await service.setFeatureEnabled(true);
      await service.applySettings({
        ...defaultProactivitySettings,
        sensorEnabled: true,
        fileCloudRankEnabled: true,
      });
      await settle();
    },
    /** Types `text` in Slack and lets it settle; answers the ranker requests it made. */
    async type(text: string, focusChangeEpoch = 1) {
      say(focus(text, { focusChangeEpoch, elementHash: 100 + focusChangeEpoch }));
      await settle();
      await clock.advanceTo(clock.now() + 900);
      await settle();
    },
  };
}

const names = (request: FileDecideRequest | undefined) =>
  request?.candidates.map((candidate) => candidate.name) ?? [];

describe("Spotlight's warm-up in the app's assembly", () => {
  it("reads once the sensor says hello and reports the Mac, though the watchers started before, and the ranker gets the file", async () => {
    const m = machine();
    await m.on();
    // The watchers are up; nothing may enter the pool yet, so nothing is read.
    expect(m.batches).toEqual([]);
    m.hello();
    await m.settle();
    expect(m.batches).toEqual(["board review.key"]);
    await m.type("上个季度那份发你？");
    expect(m.requests).toHaveLength(1);
    expect(names(m.requests[0])).toEqual(["board review.key"]);
    expect(m.requests[0]!.candidates[0]).toMatchObject({ intent: "recent_doc" });
  });

  it("reads nothing on a locked Mac before or after the sensor reports it, and reads once it is unlocked", async () => {
    const m = machine();
    await m.on();
    // A sensor on a locked Mac says hello first and reports the lock after; the index would answer at once.
    m.helloOnly();
    await m.settle();
    expect(m.batches).toEqual([]);
    expect(m.service.recallPoolSnapshot).toEqual([]);
    m.environment(true);
    await m.settle();
    expect(m.batches).toEqual([]);
    expect(m.service.recallPoolSnapshot).toEqual([]);
    await m.type("上个季度那份发你？");
    expect(m.requests).toEqual([]);
    m.environment(false);
    await m.settle();
    expect(m.batches).toEqual(["board review.key"]);
    expect(m.service.recallPoolSnapshot).toHaveLength(1);
    await m.type("上个季度那份发你？", 2);
    expect(m.requests).toHaveLength(1);
    expect(names(m.requests[0])).toEqual(["board review.key"]);
  });

  it("reads nothing for a new sensor connection before it reports the Mac, whatever the last one reported", async () => {
    const m = machine();
    await m.on();
    // The first sensor reports an unlocked Mac but has no Accessibility: nothing is read.
    m.helloOnly(false);
    m.environment(false, false);
    await m.settle();
    expect(m.batches).toEqual([]);
    // It goes away; Main starts it again after its delay, and the new one, granted, says hello.
    m.closeSensor();
    await m.settle();
    await m.clock.advanceTo(m.clock.now() + 5_000);
    await m.settle();
    m.helloOnly(true);
    await m.clock.advanceTo(m.clock.now() + 60_000);
    await m.settle();
    expect(m.batches).toEqual([]);
    m.environment(false);
    await m.settle();
    expect(m.batches).toEqual(["board review.key"]);
  });

  it("keeps nothing of a frame and admits no copied file before the sensor reports the Mac", async () => {
    const m = machine();
    await m.on();
    m.helloOnly();
    await m.settle();
    const report = `${HOME}/Documents/Northstar report.pdf`;
    // Preview has a document open, the person types in Slack, and a file is copied: the Mac's state is not known.
    m.say(
      focus("", {
        bundleId: "com.apple.Preview",
        veto: "not_allowlisted",
        documentPath: report,
        focusChangeEpoch: 1,
      })
    );
    await m.settle();
    m.say(focus("差不多了，我发你？", { focusChangeEpoch: 2, elementHash: 102 }));
    await m.settle();
    expect(m.service.heldTextLength).toBe(0);
    m.say({
      type: "clipboard",
      changeCount: 2,
      filePaths: [`${HOME}/Downloads/copied.pdf`],
    });
    await m.settle();
    expect(m.service.localPoolSnapshot).toEqual([]);
    expect(m.service.recallPoolSnapshot).toEqual([]);
    // The report comes; the offer alone is asked about nothing: Preview's document is in no pool and no working set.
    m.answer([]);
    m.environment(false);
    await m.settle();
    await m.type("差不多了，我发你？", 3);
    expect(m.requests).toEqual([]);
    // The sensor samples the focus again after its report: Preview's document is now in front, and the offer asks.
    m.say(
      focus("", {
        bundleId: "com.apple.Preview",
        veto: "not_allowlisted",
        documentPath: report,
        focusChangeEpoch: 4,
      })
    );
    await m.settle();
    await m.type("差不多了，我发你？", 5);
    expect(m.service.heldTextLength).toBeGreaterThan(0);
    expect(names(m.requests[0])).toEqual(["Northstar report.pdf"]);
  });

  it("drops a batch caught by an account switch and reads once for the new account, with nothing else happening", async () => {
    const m = machine();
    await m.on("account-a");
    let release: (() => void) | undefined;
    m.hold(new Promise<void>((resolve) => (release = resolve)));
    m.hello();
    await m.settle();
    // Account A's batch waits on its file's realpath.
    expect(m.batches).toEqual(["board review.key"]);
    expect(m.realpaths).toHaveLength(1);
    m.answer("budget plan.xlsx");
    m.service.setAuthorization({ sessionId: "account-b", workspaceId: "w1" });
    await m.settle();
    // B may read now, but A's batch still holds the one place.
    expect(m.batches).toHaveLength(1);
    m.hold(undefined);
    release!();
    await m.settle();
    // A's batch ended: that alone starts exactly one batch for B.
    expect(m.batches).toEqual(["board review.key", "budget plan.xlsx"]);
    await m.clock.advanceTo(m.clock.now() + 60_000);
    await m.settle();
    expect(m.batches).toHaveLength(2);
    await m.type("上个季度那份发你？");
    expect(m.requests).toHaveLength(1);
    // A's late file never entered B's pool.
    expect(names(m.requests[0])).toEqual(["budget plan.xlsx"]);
  });

  it("admits a file read while the focus leaves a message box, with no second read", async () => {
    const m = machine();
    await m.on();
    let release: (() => void) | undefined;
    m.hold(new Promise<void>((resolve) => (release = resolve)));
    m.hello();
    await m.settle();
    expect(m.realpaths).toHaveLength(1);
    m.say(focus("", { focusChangeEpoch: 1, elementHash: 101 }));
    await m.settle();
    // The focus moves from the box to Preview while the file's link is followed: the policy still allows.
    m.say(
      focus("", {
        bundleId: "com.apple.Preview",
        veto: "not_allowlisted",
        focusChangeEpoch: 2,
      })
    );
    await m.settle();
    m.hold(undefined);
    release!();
    await m.settle();
    await m.clock.advanceTo(m.clock.now() + 60_000);
    await m.settle();
    expect(m.batches).toHaveLength(1);
    await m.type("上个季度那份发你？", 3);
    expect(names(m.requests[0])).toEqual(["board review.key"]);
  });

  it("admits every file it read, one at a time, with no deadline for the whole batch", async () => {
    // 100 files, each taking 29 ms to admit: 2.9 s in all, past the 2 s the reading of the index may take.
    const m = machine({ realpathMs: 29 });
    const files = Array.from({ length: 100 }, (_, i) => `doc-${i}.pdf`);
    m.answer(files);
    await m.on();
    m.hello();
    await m.settle();
    await m.clock.advanceTo(m.clock.now() + 100 * 29 + 1_000);
    await m.settle();
    expect(m.realpaths).toHaveLength(100);
    expect(m.service.recallPoolSnapshot).toHaveLength(100);
    expect(m.batches).toHaveLength(1);
  });

  it("follows no further link of a batch once the account changes, and admits none of it", async () => {
    const m = machine({ realpathMs: 29 });
    m.answer(Array.from({ length: 100 }, (_, i) => `doc-${i}.pdf`));
    await m.on("account-a");
    m.hello();
    await m.settle();
    await m.clock.advanceTo(m.clock.now() + 40 * 29 + 10);
    await m.settle();
    const followed = m.realpaths.length;
    expect(followed).toBeGreaterThan(30);
    expect(followed).toBeLessThan(100);
    // Account B's own read finds nothing, so whatever follows is A's batch.
    m.answer([]);
    m.service.setAuthorization({ sessionId: "account-b", workspaceId: "w1" });
    await m.settle();
    await m.clock.advanceTo(m.clock.now() + 100 * 29 + 1_000);
    await m.settle();
    expect(m.realpaths).toHaveLength(followed);
    expect(m.service.recallPoolSnapshot).toEqual([]);
    expect(m.batches).toHaveLength(2);
  });

  it("stops reading the index at once when suggestions are paused", async () => {
    const m = machine();
    m.keepIndexOpen();
    await m.on();
    m.hello();
    await m.settle();
    expect(m.batches).toEqual(["…"]);
    await m.service.setPaused({ paused: true });
    await m.settle();
    // Before the reading's own 2 s end: the clock has not moved.
    expect(m.indexStops()).toBe(1);
  });

  it("reads once more after a pause, and only once", async () => {
    const m = machine();
    await m.on();
    m.hello();
    await m.settle();
    expect(m.batches).toHaveLength(1);
    await m.service.setPaused({ paused: true });
    await m.settle();
    await m.service.setPaused({ paused: false });
    await m.settle();
    m.hello();
    await m.settle();
    await m.clock.advanceTo(m.clock.now() + 60_000);
    await m.settle();
    expect(m.batches).toHaveLength(2);
    await m.type("上个季度那份发你？");
    expect(names(m.requests[0])).toEqual(["board review.key"]);
  });
  it("asks nothing when the file the text names is gone at the probe, and another file only was in front", async () => {
    for (const gone of [true, false]) {
      const m = machine();
      m.answer("Northstar.pdf");
      await m.on();
      m.hello();
      await m.settle();
      expect(m.service.recallPoolSnapshot).toHaveLength(1);
      // Preview just had another image open; the index's Northstar.pdf is deleted before the person types.
      m.say(
        focus("", {
          bundleId: "com.apple.Preview",
          veto: "not_allowlisted",
          documentPath: `${HOME}/Documents/Other-image.png`,
          focusChangeEpoch: 1,
        })
      );
      await m.settle();
      if (gone) m.stat(`${HOME}/Projects/Northstar.pdf`, null);
      await m.type("Northstar", 2);
      if (gone) expect(m.requests, "gone").toEqual([]);
      else {
        expect(m.requests).toHaveLength(1);
        expect(names(m.requests[0])).toContain("Northstar.pdf");
      }
    }
  });

  it("forwards a prewarmed file with its probed modified_date to the ranker on a relative-time send offer", async () => {
    const m = machine();
    m.dates({ usedAgo: 20 * DAY, changedAgo: 7 * DAY });
    m.stat(`${HOME}/Projects/board review.key`, m.clock.now());
    await m.on();
    m.hello();
    await m.settle();
    expect(m.service.recallPoolSnapshot).toHaveLength(1);
    await m.type("上周那份发你？");
    expect(m.requests).toHaveLength(1);
    expect(names(m.requests[0])).toEqual(["board review.key"]);
    expect(m.requests[0]!.candidates[0]!.modified_date).toBe("2026-01-01");
  });
});
