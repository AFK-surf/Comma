import { describe, expect, it } from "vitest";
import type { UsageBreakdown } from "../src/usageApi";
import { entryName, seriesColor } from "../src/usageFormat";

const breakdown = (series: (string | null)[], keys: string[]): UsageBreakdown => ({
  by: "accounts",
  items: keys.map((key) => ({
    key,
    name: null,
    detail: null,
    href: null,
    cost: 1,
    calls: 1,
    unpriced_calls: 0,
    input: 1,
    output: 1,
    cache_read: 0,
    cache_write: 0,
  })),
  rest: null,
  since: null,
  series,
  daily: [],
});

describe("usage entry names", () => {
  it("tells usage nothing names from an entry whose name is gone", () => {
    expect(entryName("accounts", "", null)).toBe("Platform models");
    expect(entryName("accounts", "acc_removed", null)).toBe("Removed account");
    expect(entryName("conversations", "cnv_1", null)).toBe("Untitled conversation");
    expect(entryName("accounts", "acc_1", "Team key")).toBe("Team key");
  });

  it("colors an entry whose name is gone as its own part, and unnamed usage gray", () => {
    const parts = breakdown(["acc_removed", "", null], ["acc_removed", ""]);
    expect(seriesColor(parts, 0)).toBe(0);
    expect(seriesColor(parts, 1)).toBe("rest");
    expect(seriesColor(parts, 2)).toBe("rest");
  });
});
