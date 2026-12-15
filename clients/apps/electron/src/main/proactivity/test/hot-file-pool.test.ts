import { describe, expect, it } from "vitest";

import {
  HOT_POOL_MAX_AGE_MS,
  HOT_POOL_MAX_CONTEXT_BYTES,
  HotFilePool,
} from "../hot-file-pool";
import { HOME, testClock } from "./fakes";

function pool(options: { maxEntries?: number; maxBytes?: number } = {}) {
  const clock = testClock();
  return { clock, pool: new HotFilePool({ clock, homeDirectory: HOME, ...options }) };
}

describe("HotFilePool", () => {
  it("refuses build output, caches, hidden files, temporaries and unfinished downloads", () => {
    const { pool: hot } = pool();
    expect(
      hot.admit({ path: `${HOME}/app/node_modules/x/a.pdf`, source: "user_dir_write" })
    ).toBe("excluded_directory");
    expect(
      hot.admit({ path: `${HOME}/Library/Caches/a.png`, source: "screenshot" })
    ).toBe("excluded_directory");
    expect(
      hot.admit({ path: `${HOME}/repo/.git/a.txt`, source: "user_dir_write" })
    ).toBe("excluded_directory");
    expect(hot.admit({ path: "/tmp/a.png", source: "clipboard_file_url" })).toBe(
      "excluded_directory"
    );
    expect(
      hot.admit({ path: `${HOME}/.config/a.png`, source: "clipboard_file_url" })
    ).toBe("hidden");
    expect(
      hot.admit({
        path: `${HOME}/Downloads/deck.pdf.crdownload`,
        source: "download_complete",
      })
    ).toBe("partial_or_installer");
    expect(
      hot.admit({ path: `${HOME}/Downloads/App.dmg`, source: "download_complete" })
    ).toBe("partial_or_installer");
    expect(
      hot.admit({ path: `${HOME}/${"a".repeat(200)}.pdf`, source: "download_complete" })
    ).toBe("too_long");
    expect(hot.size).toBe(0);
  });

  it("never lets a weak source make a file T0, and a later T0 event does", () => {
    const { pool: hot } = pool();
    const path = `${HOME}/Documents/plan.pdf`;
    expect(hot.admit({ path, source: "user_dir_write" })).toMatchObject({
      tier: "T1",
      t0SeenMs: null,
    });
    expect(hot.admit({ path, source: "ax_document" })).toMatchObject({
      tier: "T1",
      t0SeenMs: null,
    });
    expect(hot.admit({ path, source: "clipboard_file_url" })).toMatchObject({
      tier: "T0",
    });
  });

  it("drops the least recently seen entries past its entry and byte budgets", () => {
    const { pool: hot } = pool({ maxEntries: 3 });
    for (const name of ["a", "b", "c"])
      hot.admit({ path: `${HOME}/Downloads/${name}.pdf`, source: "download_complete" });
    hot.admit({ path: `${HOME}/Downloads/a.pdf`, source: "download_complete" });
    hot.admit({ path: `${HOME}/Downloads/d.pdf`, source: "download_complete" });
    expect(hot.entries().map((entry) => entry.fileName)).toEqual([
      "d.pdf",
      "a.pdf",
      "c.pdf",
    ]);

    const { pool: small } = pool({ maxBytes: 600 });
    for (const name of ["a", "b", "c", "d"])
      small.admit({
        path: `${HOME}/Downloads/${name}.pdf`,
        source: "download_complete",
      });
    expect(small.bytes).toBeLessThanOrEqual(600);
    expect(small.entries()[0]?.fileName).toBe("d.pdf");
  });

  it("forgets entries after 14 days and on clear", async () => {
    const { clock, pool: hot } = pool();
    hot.admit({ path: `${HOME}/Downloads/old.pdf`, source: "download_complete" });
    await clock.advanceTo(clock.now() + HOT_POOL_MAX_AGE_MS + 1);
    hot.admit({ path: `${HOME}/Downloads/new.pdf`, source: "download_complete" });
    expect(hot.entries().map((entry) => entry.fileName)).toEqual(["new.pdf"]);
    hot.clear();
    expect(hot.size).toBe(0);
    expect(hot.bytes).toBe(0);
  });

  it("clips context to 160 UTF-8 bytes, evicts on budget overflow, and narrows allowedTempDir", () => {
    const { pool: hot } = pool({ maxBytes: 480 });
    const clipDir = "/var/folders/ab/comma-clip-shots-1";
    const clipPath = `${clipDir}/clip-1.png`;
    expect(hot.admit({ path: clipPath, source: "screenshot" })).toBe(
      "excluded_directory"
    );
    expect(
      hot.admit({
        path: "/tmp/other.png",
        source: "screenshot",
        allowedTempDir: clipDir,
      })
    ).toBe("excluded_directory");
    expect(
      hot.admit({
        path: `${clipDir}/sub/clip-1.png`,
        source: "screenshot",
        allowedTempDir: clipDir,
      })
    ).toBe("excluded_directory");
    const entry = hot.admit({
      path: clipPath,
      source: "screenshot",
      allowedTempDir: clipDir,
    });
    expect(typeof entry).toBe("object");
    const baseBytes = hot.bytes;
    const longContext = "报错".repeat(100);
    expect(hot.setContext(clipPath, longContext)).toBe(true);
    const updated = hot.get(clipPath)!;
    expect(Buffer.byteLength(updated.context!, "utf8")).toBeLessThanOrEqual(
      HOT_POOL_MAX_CONTEXT_BYTES
    );
    expect(hot.bytes).toBe(baseBytes + Buffer.byteLength(updated.context!, "utf8"));
    expect(hot.setContext(`${HOME}/missing.png`, "hello")).toBe(false);

    // Tight budget: setContext evicts oldest entry when adding context pushes bytes over maxBytes.
    const { pool: tight } = pool({ maxBytes: 560 });
    const oldPath = `${HOME}/Downloads/old.pdf`;
    const newPath = `${HOME}/Downloads/new.png`;
    tight.admit({ path: oldPath, source: "download_complete" });
    tight.admit({ path: newPath, source: "screenshot" });
    expect(tight.size).toBe(2);
    expect(tight.setContext(newPath, "x".repeat(160))).toBe(true);
    expect(tight.bytes).toBeLessThanOrEqual(560);
    expect(tight.get(oldPath)).toBeUndefined();
    expect(tight.get(newPath)?.context).toHaveLength(160);
  });

  it("caps ephemeral clipboard screenshots at 8 entries and evicts the oldest first", () => {
    const { pool: hot } = pool();
    const clipDir = "/tmp/comma-clip-shots-cap";
    for (let i = 1; i <= 12; i++) {
      const res = hot.admit({
        path: `${clipDir}/shot-${i}.png`,
        source: "screenshot",
        allowedTempDir: clipDir,
      });
      expect(typeof res).toBe("object");
    }
    expect(hot.size).toBe(8);
    for (let i = 1; i <= 4; i++)
      expect(hot.get(`${clipDir}/shot-${i}.png`)).toBeUndefined();
    for (let i = 5; i <= 12; i++)
      expect(hot.get(`${clipDir}/shot-${i}.png`)).toBeDefined();
  });
});
