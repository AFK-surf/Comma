import { describe, expect, it } from "vitest";

import {
  WORKING_SET_MAX_ENTRIES,
  WORKING_SET_RETENTION_MS,
  WorkingSet,
} from "../working-set";
import { HOME, testClock } from "./fakes";

describe("WorkingSet", () => {
  it("keeps when each document was last in front, tells a switch back from staying, and forgets on clear", async () => {
    const clock = testClock();
    const set = new WorkingSet(clock);
    const plan = { kind: "file", key: `${HOME}/Documents/plan.pdf` } as const;
    set.observeFront(plan, "com.apple.Preview");
    await clock.advanceTo(clock.now() + 30_000);
    // Still in front: no switch.
    set.observeFront(plan);
    set.observeFront({ kind: "anchor", key: "https://github.com/acme/api/issues/12" });
    await clock.advanceTo(clock.now() + 60_000);
    set.observeFront(plan);
    set.noteClipboard(plan.key);
    expect(set.frontAgoMs(plan.key)).toBe(0);
    const [latest] = set.recent(10 * 60_000);
    expect(latest).toMatchObject({
      resource: plan,
      appBundleId: "com.apple.Preview",
      switches: 1,
      links: [
        { strength: "weak", reason: "front" },
        { strength: "weak", reason: "switch" },
        { strength: "weak", reason: "clipboard" },
      ],
    });
    expect(set.frontAgoMs(`${HOME}/Documents/other.pdf`)).toBeNull();
    set.clear();
    expect(set.size).toBe(0);
    expect(set.frontAgoMs(plan.key)).toBeNull();
  });

  it("stays within its bounds: entries, key size and a day", async () => {
    const clock = testClock();
    const set = new WorkingSet(clock);
    for (let i = 0; i < WORKING_SET_MAX_ENTRIES + 10; i++)
      set.observeFront({ kind: "file", key: `${HOME}/f${i}.pdf` });
    expect(set.size).toBe(WORKING_SET_MAX_ENTRIES);
    expect(set.frontAgoMs(`${HOME}/f0.pdf`)).toBeNull();
    set.observeFront({ kind: "file", key: `${HOME}/${"x".repeat(2_000)}.pdf` });
    expect(set.size).toBe(WORKING_SET_MAX_ENTRIES);
    await clock.advanceTo(clock.now() + WORKING_SET_RETENTION_MS + 1);
    expect(set.frontAgoMs(`${HOME}/f300.pdf`)).toBeNull();
    set.observeFront({ kind: "file", key: `${HOME}/new.pdf` });
    expect(set.size).toBe(1);
  });
});
