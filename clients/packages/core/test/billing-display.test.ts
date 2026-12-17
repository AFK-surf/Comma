import { describe, expect, it } from "vitest";
import { formatDisplayCredits } from "../src/billing.ts";

// The vectors every client shares (Pion, iOS, Android hold the same list).
const vectors: Array<[number, string]> = [
  [0, "0"],
  [1, "<1"],
  [420, "<1"],
  [999, "<1"],
  [1_000, "1"],
  [1_999, "1"],
  [59_636_846, "59,636"],
  [2_000_000, "2,000"],
  [5_000_000, "5,000"],
  [20_000_000, "20,000"],
  [80_000_000, "80,000"],
  [1_234_567_890, "1,234,567"],
];

describe("display credits", () => {
  it.each(vectors)("words %d raw micro-credits as %s", (raw, shown) => {
    expect(formatDisplayCredits(raw, "en-US")).toBe(shown);
  });

  it("words a spent or negative balance as nothing", () => {
    expect(formatDisplayCredits(-5_000, "en-US")).toBe("0");
  });

  it("groups in full in every locale, never compact", () => {
    expect(formatDisplayCredits(80_000_000, "zh-CN")).toBe("80,000");
    expect(formatDisplayCredits(80_000_000, "de-DE")).toBe("80.000");
    // A locale that leaves four digits ungrouped by default still groups them.
    expect(formatDisplayCredits(2_000_000, "es-ES")).toBe("2.000");
  });
});
