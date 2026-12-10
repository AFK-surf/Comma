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
      collapseNotch: () => events.push("collapse"),
      hideFileCard: () => events.push("hide"),
    });
    arbiter.setExplicit("airdrop", true);
    expect(arbiter.requestFileCard()).toBe("suppressed");
    arbiter.setExplicit("airdrop", false);
    expect(arbiter.requestFileCard()).toBe("show");
    arbiter.setExplicit("computer_use", true);
    expect(events).toEqual(["hide"]);
  });

  it("folds the Notch's proposal when lane F shows", () => {
    const events: string[] = [];
    const arbiter = new ActiveProposalArbiter({
      collapseNotch: () => events.push("collapse"),
      hideFileCard: () => events.push("hide"),
    });
    arbiter.setNotchProposalVisible(true);
    expect(arbiter.requestFileCard()).toBe("show");
    expect(events).toEqual(["collapse"]);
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
    governance.recordAccepted("app");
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
