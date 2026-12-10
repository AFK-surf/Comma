import { describe, expect, it } from "vitest";

import { HOT_POOL_MAX_AGE_MS, HotFilePool } from "../hot-file-pool";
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
});
