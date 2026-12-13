import { describe, expect, it } from "vitest";

import {
  createStatProbe,
  createThumbnailProbe,
  STAT_PROBE_TIMEOUT_MS,
  THUMBNAIL_MAX_SOURCE_BYTES,
  THUMBNAIL_TIMEOUT_MS,
  thumbnailSourceBytes,
} from "../file-probes";
import { testClock } from "./fakes";

function image(onPng: () => void) {
  return {
    isEmpty: () => false,
    toPNG: () => {
      onPng();
      return Buffer.from("png");
    },
  };
}

describe("createThumbnailProbe", () => {
  it("makes at most two at once, skips huge sources, and never encodes after its deadline", async () => {
    const clock = testClock();
    const encoded: string[] = [];
    const finish: (() => void)[] = [];
    const probe = createThumbnailProbe(
      clock,
      (path) =>
        new Promise((resolve) => {
          finish.push(() => resolve(image(() => encoded.push(path))));
        }),
      {
        sourceBytes: async (path) =>
          path.includes("huge") ? THUMBNAIL_MAX_SOURCE_BYTES + 1 : 10,
      }
    );
    const first = probe("/a.png");
    const second = probe("/b.png");
    expect(await probe("/c.png")).toBeNull();
    expect(await probe("/huge.png")).toBeNull();
    await clock.advanceTo(clock.now());
    // Past the 200 ms deadline the answer is null, and the late image is not encoded.
    await clock.advanceTo(clock.now() + THUMBNAIL_TIMEOUT_MS);
    expect(await first).toBeNull();
    expect(await second).toBeNull();
    for (const done of finish.splice(0)) done();
    await clock.advanceTo(clock.now());
    expect(encoded).toEqual([]);
    // Slots free again once the late work settled; a 100 ms Retina thumbnail succeeds within the 200 ms budget.
    const third = probe("/d.png");
    await clock.advanceTo(clock.now() + 100);
    for (const done of finish.splice(0)) done();
    expect(await third).toBe(Buffer.from("png").toString("base64"));
  });
});

describe("createStatProbe", () => {
  it("preserves optional byte size and enforces the 100 ms stat deadline", async () => {
    const clock = testClock();
    const probe = createStatProbe(clock, {
      readStat: (path) =>
        path.endsWith("slow.png")
          ? new Promise(() => undefined)
          : Promise.resolve({ inodeKey: "1:9", mtimeMs: 42, size: 4096 }),
    });
    expect(await probe("/fast.png")).toEqual({
      inodeKey: "1:9",
      mtimeMs: 42,
      size: 4096,
    });
    const slow = probe("/slow.png");
    await clock.advanceTo(clock.now() + STAT_PROBE_TIMEOUT_MS);
    expect(await slow).toBeNull();
  });
});

describe("thumbnailSourceBytes", () => {
  it("never lets a thumbnail read an iCloud file whose content is not on this Mac", () => {
    // Dataless: a size, and no disk blocks behind it.
    expect(thumbnailSourceBytes({ size: 2_000_000, blocks: 0 })).toBeGreaterThan(
      THUMBNAIL_MAX_SOURCE_BYTES
    );
    expect(thumbnailSourceBytes({ size: 2_000_000, blocks: 3_912 })).toBe(2_000_000);
    expect(thumbnailSourceBytes({ size: 0n, blocks: 0n })).toBe(0);
  });
});
