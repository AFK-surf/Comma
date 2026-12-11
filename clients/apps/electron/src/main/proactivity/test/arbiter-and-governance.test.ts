import { describe, expect, it } from "vitest";

import {
  ActiveProposalArbiter,
  APP_COOLDOWN_MS,
  DAILY_SHOW_LIMIT,
  DISMISS_TTL_MS,
  MUTE_MS,
  ProactivityGovernance,
} from "../arbiter-and-governance";
import { testClock } from "./fakes";

describe("ActiveProposalArbiter", () => {
  it("lets an explicit surface suppress lane F before it shows, and hide one that shows", () => {
    const events: string[] = [];
    const arbiter = new ActiveProposalArbiter({
      hideFileCard: () => events.push("hide"),
    });
    arbiter.setExplicit("airdrop", true);
    expect(arbiter.requestFileCard()).toBe("suppressed");
    arbiter.setExplicit("airdrop", false);
    expect(arbiter.requestFileCard()).toBe("show");
    arbiter.setExplicit("computer_use", true);
    expect(events).toEqual(["hide"]);
  });

  it("takes lanes R and T's rows down when lane F shows", () => {
    const events: string[] = [];
    const arbiter = new ActiveProposalArbiter({
      hideFileCard: () => events.push("hide"),
    });
    arbiter.onProposalFloatPreempted(() => events.push("rows-down"));
    arbiter.setProposalFloatVisible(true);
    expect(arbiter.requestProposalFloat()).toBe("show");
    expect(arbiter.requestFileCard()).toBe("show");
    expect(events).toEqual(["rows-down"]);
    expect(arbiter.requestProposalFloat()).toBe("suppressed");
  });
});

describe("ProactivityGovernance", () => {
  const key = { authEpoch: 0, appBundleId: "app", peerHash: "p", canonicalPath: "/f" };

  it("keeps a dismissed file quiet for 24 h and the app for 30 min", async () => {
    const clock = testClock();
    const governance = new ProactivityGovernance(clock);
    governance.recordRejected(key, "App", { explicit: true });
    expect(governance.isDismissed(key)).toBe(true);
    expect(governance.showBlocked("app")).toBe("cooldown");
    await clock.advanceTo(clock.now() + APP_COOLDOWN_MS);
    expect(governance.showBlocked("app")).toBeNull();
    await clock.advanceTo(clock.now() + DISMISS_TTL_MS);
    expect(governance.isDismissed(key)).toBe(false);
  });

  it("mutes an app for 7 days after three rejections in a row, and an accept resets the count", async () => {
    const clock = testClock();
    const governance = new ProactivityGovernance(clock);
    governance.recordRejected(key, "App", { explicit: true });
    governance.recordRejected(key, "App", { explicit: true });
    governance.recordAccepted(key);
    governance.recordRejected(key, "App", { explicit: true });
    expect(governance.mutedApps()).toEqual([]);
    governance.recordRejected(key, "App", { explicit: true });
    governance.recordRejected(key, "App", { explicit: true });
    expect(governance.mutedApps()).toEqual([
      { bundleId: "app", appName: "App", mutedUntilMs: clock.now() + MUTE_MS },
    ]);
    expect(governance.unmute("app")).toBe(true);
    expect(governance.showBlocked("app")).toBeNull();
  });

  it("saves the budget under the local calendar day", async () => {
    const clock = testClock();
    await clock.advanceTo(new Date(2026, 11, 1, 9).getTime());
    expect(new ProactivityGovernance(clock).persisted().day).toBe("2026-12-01");
  });

  it("takes back the day's budget saved before the day key was fixed, on that same day only", async () => {
    const clock = testClock();
    await clock.advanceTo(new Date(2026, 11, 11, 9).getTime());
    // The old writer: a zero-based month, no padding, so 11 December 2026 was "2026-11-11".
    const old = { version: 1 as const, shownToday: 8, t1Today: 5, mutes: [] };
    const today = new ProactivityGovernance(clock);
    today.restore({ ...old, day: "2026-11-11" });
    expect(today.stats()).toMatchObject({ shownCount: 8, t1Calls: 5 });
    expect(today.showBlocked("com.apple.mail")).toBe("daily_limit");
    expect(today.persisted()).toMatchObject({
      version: 2,
      day: "2026-12-11",
      shownToday: 8,
    });
    // The old key of another day (10 December) counts nothing today.
    const yesterday = new ProactivityGovernance(clock);
    yesterday.restore({ ...old, day: "2026-11-10" });
    expect(yesterday.stats().shownCount).toBe(0);
  });

  it("caps cards per day and starts again the next day", async () => {
    const clock = testClock();
    const governance = new ProactivityGovernance(clock);
    for (let i = 0; i < DAILY_SHOW_LIMIT; i++) governance.recordShown();
    expect(governance.showBlocked("other")).toBe("daily_limit");
    await clock.advanceTo(clock.now() + 24 * 60 * 60 * 1000);
    expect(governance.showBlocked("other")).toBeNull();
    expect(governance.stats().shownCount).toBe(0);
  });
});
